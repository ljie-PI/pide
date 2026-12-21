--- Pure Comment Dock header, multi-line item rendering, and entry-span computation.
local comment_format = require("pide.comments.format")
local util = require("pide.util")

local M = {}

M.RESOLVED_NOTICE = comment_format.RESOLVED_NOTICE

---@param c PideComment
---@param rt_status "queued"|"processing"|nil
---@return string
function M.derive_status_badge(c, rt_status)
  if c.persisted == "draft" then
    return "Draft"
  end
  if c.confirmation == "resolved" then
    return "Resolved"
  end
  if rt_status == "queued" then
    return "Queued"
  end
  if rt_status == "processing" then
    return "Processing"
  end
  if type(c.draft_follow_up) == "string" and vim.trim(c.draft_follow_up) ~= "" then
    return "Follow-up"
  end
  return "Pending"
end

local function latest_role_text(messages, role)
  for i = #(messages or {}), 1, -1 do
    local msg = messages[i]
    if msg and msg.role == role and type(msg.text) == "string" and vim.trim(msg.text) ~= "" then
      return msg.text
    end
  end
  return nil
end

local function format_entry_line1(c, badge, sendable, width)
  local checkbox = sendable and (c.selected and "[x] " or "[ ] ") or "    "
  local side_prefix = c.side == "base" and "Base" or "Mod"
  -- Never render Comment IDs or inline action buttons in Dock rows.
  local prefix = string.format(
    " %s[%s] %s:L%s",
    checkbox,
    badge,
    side_prefix,
    comment_format.format_range(c.range)
  )
  local turns = (#(c.messages or {}) >= 2) and string.format(" · %d turns", #c.messages) or ""
  local anchor_tag = c.anchor == "outdated" and " · !outdated"
    or (c.anchor == "moved" and " · moved" or "")
  local suffix = turns .. anchor_tag

  local file_name = c.file or ""
  if file_name == "" then
    return prefix .. suffix
  end

  -- Reserve fixed prefix and trailing tags first so `· N turns` and `!outdated` are never clipped.
  local remaining = width - vim.fn.strdisplaywidth(prefix) - vim.fn.strdisplaywidth(suffix) - 1
  if vim.fn.strdisplaywidth(file_name) <= remaining then
    return prefix .. " " .. file_name .. suffix
  end
  if remaining < 4 then
    return prefix .. suffix
  end
  return prefix .. " " .. util.truncate_display_width(file_name, remaining) .. suffix
end

---@class PideDockRenderOpts
---@field comments PideComment[]
---@field target_label string
---@field width integer
---@field is_sendable fun(c: PideComment): boolean
---@field runtime_status fun(ws_id: string|nil, comment_id: string): ("queued"|"processing"|nil)
---@field review_badge? fun(c: PideComment): string|nil

---@class PideDockEntrySpan
---@field id string
---@field ws_id string
---@field start_row integer
---@field end_row integer

---@param opts PideDockRenderOpts
---@return string[] lines, PideDockEntrySpan[] entry_spans
function M.render(opts)
  local list = opts.comments or {}
  local width = math.max(20, opts.width or 42)
  local is_sendable = opts.is_sendable
  local runtime_status = opts.runtime_status
  local review_badge = type(opts.review_badge) == "function" and opts.review_badge or nil

  local selected_count = 0
  for _, c in ipairs(list) do
    if is_sendable(c) and c.selected then
      selected_count = selected_count + 1
    end
  end

  local target_label =
    util.truncate_display_width(opts.target_label or "Active Thread", math.max(8, width - 21))
  local send_line = selected_count > 0
      and string.format(" Selected: %d  (s send · S steer · a subagent)", selected_count)
    or " Selected: 0  (send disabled · Space)"

  local lines = {
    string.format(" Target: %s  (T switch)", target_label),
    send_line,
    string.rep("─", math.max(20, width - 2)),
  }
  local entry_spans = {}

  if #list == 0 then
    table.insert(lines, "  (no comments)")
    return lines, entry_spans
  end

  for idx, c in ipairs(list) do
    local rt_status = runtime_status(c.workspace_id, c.id)
    local badge = M.derive_status_badge(c, rt_status)
    local sendable = is_sendable(c)
    local start_row = #lines + 1

    table.insert(lines, format_entry_line1(c, badge, sendable, width))

    local raw_quote = (c.anchor == "outdated" and c.snapshot and c.snapshot.quote) or c.quote or ""
    local quote_excerpt = util.truncate_display_width(raw_quote, math.max(8, width - 8))
    table.insert(lines, string.format('     "%s"', quote_excerpt))

    local is_pr_review = c.origin == "pr_review" and type(c.remote) == "table"
    if is_pr_review then
      local author = c.remote.author and ("@" .. c.remote.author) or "reviewer"
      local pr_tag = c.remote.pr_number and ("PR #" .. tostring(c.remote.pr_number)) or "PR"
      local pr_prefix = string.format("     %s %s: ", pr_tag, author)
      table.insert(
        lines,
        pr_prefix
          .. util.truncate_display_width(
            c.remote.body or "",
            math.max(8, width - vim.fn.strdisplaywidth(pr_prefix))
          )
      )
    end

    local agent_text = latest_role_text(c.messages, "agent")
    if type(c.draft_follow_up) == "string" and vim.trim(c.draft_follow_up) ~= "" then
      table.insert(
        lines,
        "     Follow-up: "
          .. util.truncate_display_width(c.draft_follow_up, math.max(8, width - 17))
      )
    else
      local user_text = latest_role_text(c.messages, "user")
      if user_text ~= nil or (not agent_text and not is_pr_review) then
        table.insert(
          lines,
          "     User: " .. util.truncate_display_width(user_text or "", math.max(8, width - 12))
        )
      end
    end

    if agent_text then
      table.insert(
        lines,
        "     Agent: " .. util.truncate_display_width(agent_text, math.max(8, width - 13))
      )
    end

    if
      c.confirmation ~= "resolved"
      and type(c.reply_notice) == "table"
      and type(c.reply_notice.text) == "string"
      and vim.trim(c.reply_notice.text) ~= ""
    then
      table.insert(
        lines,
        "     ! Unverified: "
          .. util.truncate_display_width(c.reply_notice.text, math.max(8, width - 19))
      )
    end

    if review_badge then
      local badge_text = review_badge(c)
      if type(badge_text) == "string" and vim.trim(badge_text) ~= "" then
        table.insert(
          lines,
          "     Subagent: " .. util.truncate_display_width(badge_text, math.max(8, width - 16))
        )
      end
    end

    if type(c.review_closure) == "table" and c.review_closure.cross_workspace == true then
      local wt_label = c.review_closure.execution_workspace_name
        or c.review_closure.execution_branch
        or c.review_closure.execution_workspace_id
      table.insert(
        lines,
        "     ! Worktree: "
          .. util.truncate_display_width(
            string.format("%s (<CR> code · t thread)", tostring(wt_label)),
            math.max(8, width - 18)
          )
      )
    end

    table.insert(entry_spans, {
      id = c.id,
      ws_id = c.workspace_id,
      start_row = start_row,
      end_row = #lines,
    })

    if idx < #list then
      table.insert(lines, "")
    end
  end

  return lines, entry_spans
end

return M
