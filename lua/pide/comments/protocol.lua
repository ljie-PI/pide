--- Pure `[C-<id>]` batch prompt assembly, dedupe hashing, and UTF-8-safe reply parsing.
local comment_format = require("pide.comments.format")
local comment_origin = require("pide.comments.origin")
local util = require("pide.util")

local M = {}

M.pending_text = comment_origin.pending_text
M.split_batches_by_origin = comment_origin.split_batches_by_origin

local FALLBACK_MAX_WIDTH = 160
local PRIOR_CONTEXT_MAX_WIDTH = 180

-- Keep multi-byte UTF-8 punctuation out of Lua `[...]` byte classes so replies starting with
-- `→`, `✓`, `•`, or `…` never lose their leading `0xE2` byte.
local UTF8_SEPARATORS = {
  "–",
  "—",
  "：",
}

---@class PideTurnCommentRef
---@field id string
---@field source_origin PideWorkspaceOrigin|nil
---@field origin_unverified boolean|nil
---@field dispatch table|nil

--- Single validation point for the references a turn carries, deduplicated jointly by
--- `(source_origin, id)` so same-ID comments across origins never overwrite each other.
---@param turn_info table
---@param fallback_ws_or_origin? table|string|nil
---@return PideTurnCommentRef[]
function M.parse_turn_comment_refs(turn_info, fallback_ws_or_origin)
  local refs = {}
  local seen = {}
  local dispatched_ids = {}
  if type(turn_info) ~= "table" then
    return refs
  end

  local raw_dispatches = type(turn_info.comment_dispatches) == "table"
      and turn_info.comment_dispatches
    or {}
  for idx, d in ipairs(raw_dispatches) do
    if type(d) == "table" and type(d.id) == "string" and d.id ~= "" then
      dispatched_ids[d.id] = true
      local origin, origin_err = comment_origin.resolve_dispatch_origin(d, fallback_ws_or_origin)
      local key = origin and comment_origin.comment_key(origin, d.id)
        or ("__unverified__:" .. tostring(idx) .. "\0" .. d.id)
      if not seen[key] then
        seen[key] = true
        table.insert(refs, {
          id = d.id,
          source_origin = origin,
          origin_unverified = origin_err ~= nil or nil,
          dispatch = d,
        })
      end
    end
  end

  local fb_origin = comment_origin.normalize_origin(fallback_ws_or_origin)
  local raw_ids = type(turn_info.comment_ids) == "table" and turn_info.comment_ids or {}
  for idx, cid in ipairs(raw_ids) do
    if type(cid) == "string" and cid ~= "" and not dispatched_ids[cid] then
      local key = fb_origin and comment_origin.comment_key(fb_origin, cid)
        or ("__bare_unverified__:" .. tostring(idx) .. "\0" .. cid)
      if not seen[key] then
        seen[key] = true
        table.insert(refs, {
          id = cid,
          source_origin = fb_origin,
          origin_unverified = fb_origin == nil or nil,
          dispatch = nil,
        })
      end
    end
  end

  return refs
end

---@param target_thread_id string
---@param comment_list PideComment[]
---@return string
function M.build_dedupe_key(target_thread_id, comment_list)
  local entries = {}
  for _, c in ipairs(comment_list or {}) do
    local origin = comment_origin.origin_of_comment(c)
    local origin_tag = comment_origin.origin_key(origin) or tostring(c.workspace_id or "")
    local payload = table.concat({
      origin_tag,
      c.file or "",
      tostring(c.range and c.range.start_line or 0),
      tostring(c.range and c.range.end_line or 0),
      c.side or "modified",
      c.persisted or "",
      M.pending_text(c),
    }, "|")
    table.insert(entries, {
      sort_key = origin_tag .. "\0" .. tostring(c.id or ""),
      id = c.id,
      digest = vim.fn.sha256(payload):sub(1, 16),
    })
  end
  table.sort(entries, function(a, b)
    return a.sort_key < b.sort_key
  end)
  local parts = {}
  for _, item in ipairs(entries) do
    table.insert(parts, item.id .. "=" .. item.digest)
  end
  return "comments:" .. tostring(target_thread_id) .. ":" .. table.concat(parts, ",")
end

---@param comment_list PideComment[]
---@param target_thread table|nil
---@return string
function M.format_batch_prompt(comment_list, target_thread)
  local tag_list = {}
  for _, c in ipairs(comment_list) do
    table.insert(tag_list, "[" .. c.id .. "]")
  end

  local header_fmt = "Please address the following %d comment(s) and reply using one "
    .. "[C-<id>] section per comment (%s):"
  local out = {
    string.format(header_fmt, #comment_list, table.concat(tag_list, ", ")),
    "",
  }

  for idx, c in ipairs(comment_list) do
    local is_follow_up = c.persisted == "sent"
    local same_thread = is_follow_up and target_thread and c.target_thread_id == target_thread.id
    local kind_tag = is_follow_up and "follow-up" or "comment"
    local side_desc
    if c.side == "base" or (c.source_type == "diff" and c.base_ref) then
      side_desc =
        string.format("%s (base_ref: %s)", c.side or "modified", tostring(c.base_ref or "unknown"))
    else
      side_desc = c.side or "modified"
    end
    local anchor_desc = c.anchor == "outdated" and "outdated (!outdated)"
      or (c.anchor or "anchored")
    local quote = (c.anchor == "outdated" and c.snapshot and c.snapshot.quote) or c.quote or ""
    local pending = M.pending_text(c)

    table.insert(
      out,
      string.format(
        "[%s] (%s · %s) %s:L%s",
        c.id,
        kind_tag,
        c.source_type or "file",
        c.file or "",
        comment_format.format_range(c.range)
      )
    )
    local meta_line = string.format("Side: %s | Anchor: %s", side_desc, anchor_desc)
    if c.source_type == "plan" and type(c.doc_hash) == "string" and c.doc_hash ~= "" then
      meta_line = meta_line .. " | DocHash: " .. c.doc_hash
    end
    table.insert(out, meta_line)
    if quote ~= "" then
      table.insert(out, "Quote:")
      for _, qline in ipairs(vim.split(quote, "\n", { plain = true })) do
        table.insert(out, "  > " .. qline)
      end
    end

    if c.origin == "pr_review" and type(c.remote) == "table" then
      local r = c.remote
      local author = r.author and ("@" .. r.author) or "unknown"
      local thread_state = r.thread_resolved == true and "resolved"
        or (r.thread_resolved == false and "unresolved" or "unknown")
      table.insert(
        out,
        string.format(
          "PR Review Source: %s#%d by %s (thread: %s)",
          tostring(r.repo or ""),
          tonumber(r.pr_number) or 0,
          author,
          thread_state
        )
      )
      local link = r.url or r.pr_url
      if type(link) == "string" and link ~= "" then
        table.insert(out, "Remote URL: " .. link)
      end
      if type(r.body) == "string" and vim.trim(r.body) ~= "" then
        table.insert(out, "Remote Comment:")
        for _, rline in ipairs(vim.split(r.body, "\n", { plain = true })) do
          table.insert(out, "  > " .. rline)
        end
      end
    end

    -- Follow-ups targeting the original Thread omit prior messages[] already in that Thread,
    -- except reviewer findings whose initial agent message originated in a separate reviewer run.
    local include_prior = is_follow_up and (not same_thread or c.origin == "reviewer")
    if include_prior and type(c.messages) == "table" and #c.messages > 0 then
      table.insert(out, "Prior context:")
      for _, msg in ipairs(c.messages) do
        local who = msg.role == "agent" and "Agent" or "User"
        table.insert(
          out,
          string.format(
            "  %s: %s",
            who,
            util.truncate_display_width(msg.text, PRIOR_CONTEXT_MAX_WIDTH)
          )
        )
      end
    end

    table.insert(out, (is_follow_up and "Follow-up: " or "Comment: ") .. pending)
    if idx < #comment_list then
      table.insert(out, "")
    end
  end

  return table.concat(out, "\n")
end

local function strip_leading_separators(text)
  local s = text:gsub("^[%*_`]+", "")
  local changed = true
  while changed do
    changed = false
    local after_ascii = s:gsub("^%s*[:%-]+%s*", "")
    if after_ascii ~= s then
      s = after_ascii
      changed = true
    else
      local trimmed = s:gsub("^%s+", "")
      for _, sep in ipairs(UTF8_SEPARATORS) do
        if vim.startswith(trimmed, sep) then
          s = trimmed:sub(#sep + 1)
          changed = true
          break
        end
      end
    end
  end
  return s:gsub("^%s+", "")
end

local function match_section_header(line)
  local trimmed = line:match("^%s*(.-)%s*$")
  local stripped =
    trimmed:gsub("^#+%s*", ""):gsub("^[-*]%s+", ""):gsub("^%d+%.%s+", ""):gsub("^[%*_`]+", "")
  local id, rest = stripped:match("^%[(C%-%d+)%](.*)$")
  if not id then
    return nil, nil
  end
  return id, strip_leading_separators(rest)
end

local function trim_section_lines(lines)
  local first, last = 1, #lines
  while first <= last and vim.trim(lines[first]) == "" do
    first = first + 1
  end
  while last >= first and vim.trim(lines[last]) == "" do
    last = last - 1
  end
  if first > last then
    return ""
  end
  local out = {}
  for i = first, last do
    table.insert(out, lines[i])
  end
  return table.concat(out, "\n")
end

---@class PideCommentReplyParseMeta
---@field untagged boolean
---@field duplicate_ids table<string, boolean>

---@param reply_text string|nil
---@param expected_ids string[]
---@param fallback_opts? { thread_label?: string, thread_id?: string }
---@return table<string, string|nil>, table<string, boolean>, PideCommentReplyParseMeta
function M.parse_comment_replies(reply_text, expected_ids, fallback_opts)
  local expected_set = {}
  for _, cid in ipairs(expected_ids or {}) do
    expected_set[cid] = true
  end

  local sections = {}
  local tag_counts = {}
  local duplicate_ids = {}
  local any_tag_seen = false
  local current_id = nil
  local normalized = (reply_text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")

  for _, line in ipairs(vim.split(normalized, "\n", { plain = true })) do
    local tag_id, rest = match_section_header(line)
    if tag_id then
      any_tag_seen = true
      if expected_set[tag_id] then
        tag_counts[tag_id] = (tag_counts[tag_id] or 0) + 1
        if tag_counts[tag_id] > 1 then
          duplicate_ids[tag_id] = true
          sections[tag_id] = nil
          current_id = nil
        else
          current_id = tag_id
          sections[current_id] = {}
          if rest ~= "" then
            table.insert(sections[current_id], rest)
          end
        end
      else
        -- Unknown [C-N] tag still closes the previous expected section without leaking text.
        current_id = nil
      end
    elseif current_id then
      table.insert(sections[current_id], line)
    end
  end

  local summary = util.truncate_display_width(reply_text or "", FALLBACK_MAX_WIDTH)
  if summary == "" then
    summary = "Agent completed turn"
  end
  local link_label = fallback_opts and (fallback_opts.thread_label or fallback_opts.thread_id)
    or nil
  local fallback = link_label and string.format("%s [%s]", summary, link_label) or summary

  local result = {}
  local matched = {}
  for _, cid in ipairs(expected_ids or {}) do
    if not any_tag_seen then
      result[cid] = fallback
      matched[cid] = false
    else
      local body = (not duplicate_ids[cid] and sections[cid]) and trim_section_lines(sections[cid])
        or ""
      if body ~= "" then
        result[cid] = body
        matched[cid] = true
      else
        result[cid] = nil
        matched[cid] = false
      end
    end
  end

  return result, matched, {
    untagged = not any_tag_seen,
    duplicate_ids = duplicate_ids,
  }
end

return M
