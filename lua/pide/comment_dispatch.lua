--- Cross-file batch comment dispatch, `[C-<id>]` reply parsing, and dual-path queue rollback.
local comments = require("pide.comments")
local tabline = require("pide.tabline")
local thread = require("pide.thread")
local util = require("pide.util")
local views = require("pide.views")
local workspace = require("pide.workspace")

local M = {}

local FALLBACK_MAX_WIDTH = 160

local relocate_hook = nil
local in_flight = {}
local batch_seq = 0
local status_listeners = {}
local enabled = false
local unsub_turn = nil
local unsub_rollback = nil
local unsub_thread_event = nil
local unsub_comment = nil

local function emit_status_change(ev)
  for _, fn in ipairs(vim.list_slice(status_listeners)) do
    pcall(fn, ev)
  end
end

local function set_in_flight(ws_id, comment_id, status, thread_id, batch_id)
  if not ws_id or not comment_id then
    return
  end
  local ws_map = in_flight[ws_id]
  if not ws_map then
    ws_map = {}
    in_flight[ws_id] = ws_map
  end
  ws_map[comment_id] = {
    status = status,
    thread_id = thread_id,
    batch_id = batch_id,
  }
end

local function clear_in_flight(ws_id, comment_id, expected_batch_id)
  if not ws_id or not comment_id then
    return false
  end
  local ws_map = in_flight[ws_id]
  local entry = ws_map and ws_map[comment_id] or nil
  if not entry then
    return false
  end
  if expected_batch_id ~= nil and entry.batch_id ~= expected_batch_id then
    return false
  end
  ws_map[comment_id] = nil
  if next(ws_map) == nil then
    in_flight[ws_id] = nil
  end
  return true
end

local function find_in_flight(ws_id, comment_id)
  if ws_id ~= nil then
    local ws_map = in_flight[ws_id]
    return ws_map and ws_map[comment_id] or nil
  end
  local c = comments.get(comment_id)
  if c then
    local ws_map = in_flight[c.workspace_id]
    return ws_map and ws_map[comment_id] or nil
  end
  for _, ws_map in pairs(in_flight) do
    if ws_map[comment_id] then
      return ws_map[comment_id]
    end
  end
  return nil
end

local function is_thread_visible(thread_id)
  local win_info = views.current_thread_windows()
  if win_info and win_info.thread_id == thread_id then
    return true
  end
  local tname = "pide://thread/" .. thread_id
  local cname = "pide://composer/" .. thread_id
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_is_valid(win) then
      local name = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win))
      if name == tname or name == cname then
        return true
      end
    end
  end
  return false
end

local function truncate_text(raw, max_width)
  local collapsed = vim.trim((raw or ""):gsub("[\r\n\t]+", " "):gsub("%s+", " "))
  if collapsed == "" then
    return ""
  end
  if vim.fn.strdisplaywidth(collapsed) <= max_width then
    return collapsed
  end
  local budget = math.max(1, max_width - 3)
  local total_chars = vim.fn.strchars(collapsed)
  local lo, hi = 0, total_chars
  while lo < hi do
    local mid = math.ceil((lo + hi) / 2)
    local candidate = vim.fn.strcharpart(collapsed, 0, mid)
    if vim.fn.strdisplaywidth(candidate) <= budget then
      lo = mid
    else
      hi = mid - 1
    end
  end
  return vim.trim(vim.fn.strcharpart(collapsed, 0, lo)) .. "..."
end

local function format_range(range)
  if range.start_line == range.end_line then
    return "L" .. tostring(range.start_line)
  end
  return string.format("L%d-%d", range.start_line, range.end_line)
end

---@param fn (fun(ws_id: string, comment_ids: string[]))|nil
function M.set_relocate_hook(fn)
  relocate_hook = fn
end

---@param ws_id string|nil
---@param comment_id string
---@return "queued"|"processing"|nil
function M.runtime_status(ws_id, comment_id)
  local entry = find_in_flight(ws_id, comment_id)
  return entry and entry.status or nil
end

---@param fn fun(ev: table)
---@return fun() unsubscribe
function M.on_status_change(fn)
  table.insert(status_listeners, fn)
  return function()
    for i = #status_listeners, 1, -1 do
      if status_listeners[i] == fn then
        table.remove(status_listeners, i)
      end
    end
  end
end

---@param c PideComment
---@return string
function M.pending_text(c)
  if c.persisted == "draft" then
    local first = type(c.messages) == "table" and c.messages[1] or nil
    return first and vim.trim(first.text or "") or ""
  end
  if c.persisted == "sent" and type(c.draft_follow_up) == "string" then
    return vim.trim(c.draft_follow_up)
  end
  return ""
end

---@param target_thread_id string
---@param comment_list PideComment[]
---@return string
function M.build_dedupe_key(target_thread_id, comment_list)
  local entries = {}
  for _, c in ipairs(comment_list or {}) do
    local payload = table.concat({
      c.file or "",
      tostring(c.range and c.range.start_line or 0),
      tostring(c.range and c.range.end_line or 0),
      c.side or "modified",
      c.persisted or "",
      M.pending_text(c),
    }, "|")
    table.insert(entries, {
      id = c.id,
      digest = vim.fn.sha256(payload):sub(1, 16),
    })
  end
  table.sort(entries, function(a, b)
    return a.id < b.id
  end)
  local parts = {}
  for _, item in ipairs(entries) do
    table.insert(parts, item.id .. "=" .. item.digest)
  end
  return "comments:" .. tostring(target_thread_id) .. ":" .. table.concat(parts, ",")
end

---@param comment_list PideComment[]
---@param target_thread table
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
    local side_desc = c.side == "base"
        and string.format("base (base_ref: %s)", tostring(c.base_ref or "unknown"))
      or (c.side or "modified")
    local anchor_desc = c.anchor == "outdated" and "outdated (!outdated)"
      or (c.anchor or "anchored")
    local quote = (c.anchor == "outdated" and c.snapshot and c.snapshot.quote) or c.quote or ""
    local pending = M.pending_text(c)

    table.insert(
      out,
      string.format(
        "[%s] (%s · %s) %s:%s",
        c.id,
        kind_tag,
        c.source_type or "file",
        c.file or "",
        format_range(c.range)
      )
    )
    table.insert(out, string.format("Side: %s | Anchor: %s", side_desc, anchor_desc))
    if quote ~= "" then
      table.insert(out, "Quote:")
      for _, qline in ipairs(vim.split(quote, "\n", { plain = true })) do
        table.insert(out, "  > " .. qline)
      end
    end

    -- Follow-ups targeting the original Thread omit prior messages[] already in that Thread.
    if is_follow_up and not same_thread and type(c.messages) == "table" and #c.messages > 0 then
      table.insert(out, "Prior context:")
      for _, msg in ipairs(c.messages) do
        local who = msg.role == "agent" and "Agent" or "User"
        table.insert(out, string.format("  %s: %s", who, truncate_text(msg.text, 180)))
      end
    end

    table.insert(out, (is_follow_up and "Follow-up: " or "Comment: ") .. pending)
    if idx < #comment_list then
      table.insert(out, "")
    end
  end

  return table.concat(out, "\n")
end

local function match_section_header(line)
  local trimmed = line:match("^%s*(.-)%s*$")
  local stripped =
    trimmed:gsub("^#+%s*", ""):gsub("^[-*]%s+", ""):gsub("^%d+%.%s+", ""):gsub("^[%*_`]+", "")
  local id, rest = stripped:match("^%[(C%-%d+)%](.*)$")
  if not id then
    return nil, nil
  end
  rest = rest:gsub("^[%*_`]+", ""):gsub("^%s*[:%-–—]%s*", ""):gsub("^%s+", "")
  return id, rest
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

---@param reply_text string|nil
---@param expected_ids string[]
---@param fallback_opts? { thread_label?: string, thread_id?: string }
---@return table<string, string>, table<string, boolean>
function M.parse_comment_replies(reply_text, expected_ids, fallback_opts)
  local expected_set = {}
  for _, cid in ipairs(expected_ids or {}) do
    expected_set[cid] = true
  end

  local sections = {}
  local current_id = nil
  local normalized = (reply_text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")

  for _, line in ipairs(vim.split(normalized, "\n", { plain = true })) do
    local tag_id, rest = match_section_header(line)
    if tag_id then
      if expected_set[tag_id] then
        current_id = tag_id
        sections[current_id] = sections[current_id] or {}
        if rest ~= "" then
          table.insert(sections[current_id], rest)
        end
      else
        -- Unknown [C-N] tag still closes the previous expected section without leaking text.
        current_id = nil
      end
    elseif current_id then
      table.insert(sections[current_id], line)
    end
  end

  local summary = truncate_text(reply_text or "", FALLBACK_MAX_WIDTH)
  if summary == "" then
    summary = "Agent completed turn"
  end
  local link_label = fallback_opts and (fallback_opts.thread_label or fallback_opts.thread_id)
    or nil
  local fallback = link_label and string.format("%s [%s]", summary, link_label) or summary

  local result = {}
  local matched = {}
  for _, cid in ipairs(expected_ids or {}) do
    local body = sections[cid] and trim_section_lines(sections[cid]) or ""
    if body ~= "" then
      result[cid] = body
      matched[cid] = true
    else
      result[cid] = fallback
      matched[cid] = false
    end
  end
  return result, matched
end

local function resolve_workspace(ws_id)
  if ws_id then
    return workspace.get(ws_id)
  end
  local active_id = tabline.active_ws_id()
  if active_id then
    local active_ws = workspace.get(active_id)
    if active_ws then
      return active_ws
    end
  end
  return workspace.current()
end

local function collect_candidates(ws_id, comment_ids)
  if type(comment_ids) == "table" then
    local seen = {}
    local list = {}
    for _, cid in ipairs(comment_ids) do
      if type(cid) == "string" and not seen[cid] then
        seen[cid] = true
        local c = comments.get(cid, ws_id)
        if c then
          table.insert(list, c)
        end
      end
    end
    return list
  end
  return comments.list(ws_id, { include_dismissed = false, selected = true })
end

local function all_explicit_queued(ws_id, candidates, target_thread_id)
  if #candidates == 0 then
    return false
  end
  local queued_count = 0
  for _, c in ipairs(candidates) do
    if c.persisted ~= "dismissed" and c.confirmation ~= "resolved" then
      local entry = find_in_flight(ws_id, c.id)
      if
        not entry
        or entry.status ~= "queued"
        or (target_thread_id and entry.thread_id ~= target_thread_id)
      then
        return false
      end
      queued_count = queued_count + 1
    end
  end
  return queued_count > 0
end

local function handle_turn_complete(th, turn_info)
  if type(turn_info) ~= "table" then
    return
  end
  local raw_dispatches = type(turn_info.comment_dispatches) == "table"
      and turn_info.comment_dispatches
    or {}
  local raw_ids = type(turn_info.comment_ids) == "table" and turn_info.comment_ids or {}

  local ids = {}
  local ws_by_id = {}
  local seen = {}
  for _, d in ipairs(raw_dispatches) do
    if type(d) == "table" and type(d.id) == "string" and not seen[d.id] then
      seen[d.id] = true
      table.insert(ids, d.id)
      ws_by_id[d.id] = d.ws_id or th.ws_id
    end
  end
  for _, cid in ipairs(raw_ids) do
    if type(cid) == "string" and not seen[cid] then
      seen[cid] = true
      table.insert(ids, cid)
      ws_by_id[cid] = th.ws_id
    end
  end
  if #ids == 0 then
    return
  end

  for _, cid in ipairs(ids) do
    clear_in_flight(ws_by_id[cid], cid)
  end

  if turn_info.stop_reason == "error" or turn_info.stop_reason == "aborted" then
    emit_status_change({ type = "cleared", thread_id = th.id, comment_ids = ids })
    return
  end

  local eligible = {}
  for _, cid in ipairs(ids) do
    local c = comments.get(cid, ws_by_id[cid])
    -- Never modify comments that were already Resolved or dismissed before the turn finished.
    if c and c.persisted == "sent" and c.confirmation ~= "resolved" then
      table.insert(eligible, cid)
    end
  end

  if #eligible > 0 then
    local parsed = M.parse_comment_replies(turn_info.text or "", eligible, {
      thread_label = th.title,
      thread_id = th.id,
    })
    local turn_ref = th.id .. ":" .. tostring(turn_info.entry_id or th.leaf_entry_id or "")
    local now = os.time()
    for _, cid in ipairs(eligible) do
      comments.record_agent_reply(cid, {
        text = parsed[cid],
        turn_ref = turn_ref,
        ts = now,
      }, ws_by_id[cid])
    end
  end

  emit_status_change({ type = "replied", thread_id = th.id, comment_ids = eligible })
end

local function handle_comment_rollback(th, dispatches)
  if type(dispatches) ~= "table" or #dispatches == 0 then
    return
  end
  local rolled_ids = {}
  for _, d in ipairs(dispatches) do
    if type(d) == "table" and type(d.id) == "string" then
      local ws_id = d.ws_id or (th and th.ws_id)
      clear_in_flight(ws_id, d.id)
      comments.rollback_dispatch({
        id = d.id,
        ws_id = ws_id,
        mode = d.mode or (d.is_follow_up and "follow_up" or "initial"),
        is_follow_up = d.is_follow_up,
        prev_text = d.prev_text or d.text,
        prev_confirmation = d.prev_confirmation,
        prev_target_thread_id = d.prev_target_thread_id,
        prev_target_label = d.prev_target_label,
      })
      table.insert(rolled_ids, d.id)
    end
  end
  emit_status_change({ type = "rolled_back", thread_id = th and th.id, comment_ids = rolled_ids })
end

local function handle_thread_event(ev)
  if type(ev) ~= "table" then
    return
  end
  if ev.type == "queue_changed" and type(ev.consumed_comment_ids) == "table" then
    local changed = false
    for _, cid in ipairs(ev.consumed_comment_ids) do
      for _, ws_map in pairs(in_flight) do
        local entry = ws_map[cid]
        if entry and entry.thread_id == ev.thread_id and entry.status == "queued" then
          entry.status = "processing"
          changed = true
        end
      end
    end
    if changed then
      emit_status_change({
        type = "processing",
        thread_id = ev.thread_id,
        comment_ids = ev.consumed_comment_ids,
      })
    end
  elseif ev.type == "status_changed" and ev.status ~= "running" and ev.status ~= "needs_input" then
    local cleared = {}
    for ws_id, ws_map in pairs(in_flight) do
      for cid, entry in pairs(ws_map) do
        if entry.thread_id == ev.thread_id and entry.status == "processing" then
          clear_in_flight(ws_id, cid)
          table.insert(cleared, cid)
        end
      end
    end
    if #cleared > 0 then
      emit_status_change({ type = "cleared", thread_id = ev.thread_id, comment_ids = cleared })
    end
  end
end

function M.enable()
  if unsub_turn then
    unsub_turn()
  end
  if unsub_rollback then
    unsub_rollback()
  end
  if unsub_thread_event then
    unsub_thread_event()
  end
  if unsub_comment then
    unsub_comment()
  end
  unsub_turn = thread.on_turn_complete(handle_turn_complete)
  unsub_rollback = thread.on_comment_rollback(handle_comment_rollback)
  unsub_thread_event = thread.on_event(handle_thread_event)
  unsub_comment = comments.on_change(function(ev)
    if ev and ev.comment and (ev.type == "dismissed" or ev.type == "resolved") then
      if clear_in_flight(ev.ws_id, ev.comment.id) then
        emit_status_change({ type = "cleared", comment_ids = { ev.comment.id } })
      end
    end
  end)
  enabled = true
end

---@class PideSendCommentsOpts
---@field ws_id? string
---@field comment_ids? string[]
---@field target_thread_id? string
---@field create_new_thread? boolean
---@field steer? boolean
---@field notify? boolean

---@param opts? PideSendCommentsOpts
---@return table|nil, string|nil
function M.send_comments(opts)
  opts = opts or {}
  if not enabled then
    M.enable()
  end

  local should_notify = opts.notify ~= false
  local function warn(msg)
    if should_notify then
      util.notify(msg, vim.log.levels.WARN)
    end
  end

  local ws = resolve_workspace(opts.ws_id)
  if not ws then
    warn("No active workspace")
    return nil, "no active workspace"
  end
  if ws.read_only or not ws.store or ws.store.read_only then
    warn("Workspace is read-only")
    return nil, "read_only"
  end

  local candidates = collect_candidates(ws.id, opts.comment_ids)
  local sendable = {}
  for _, c in ipairs(candidates) do
    if comments.is_sendable(c) then
      table.insert(sendable, c)
    end
  end

  if #sendable == 0 then
    if
      type(opts.comment_ids) == "table"
      and all_explicit_queued(ws.id, candidates, opts.target_thread_id)
    then
      warn("Duplicate comment batch already queued")
      return nil, "duplicate_queue_item"
    end
    warn("No sendable comments selected")
    return nil, "no sendable comments"
  end

  if type(relocate_hook) == "function" then
    local pre_ids = {}
    for _, c in ipairs(sendable) do
      table.insert(pre_ids, c.id)
    end
    pcall(relocate_hook, ws.id, pre_ids)
    local refreshed = {}
    for _, cid in ipairs(pre_ids) do
      local c = comments.get(cid, ws.id)
      if c and comments.is_sendable(c) then
        table.insert(refreshed, c)
      end
    end
    sendable = refreshed
    if #sendable == 0 then
      warn("No sendable comments selected")
      return nil, "no sendable comments"
    end
  end

  local target, target_err
  if opts.create_new_thread then
    target, target_err = thread.create({ ws_id = ws.id })
  elseif opts.target_thread_id then
    target = thread.get(opts.target_thread_id)
    if not target then
      target_err = "unknown thread: " .. tostring(opts.target_thread_id)
    end
  else
    target, target_err = tabline.resolve_active_thread({ create = true })
  end
  if not target then
    warn("Failed to resolve target Thread: " .. tostring(target_err))
    return nil, target_err or "no target thread"
  end

  local dedupe_key = M.build_dedupe_key(target.id, sendable)
  if thread.has_dedupe_key(target.id, dedupe_key) then
    warn("Duplicate comment batch already queued")
    return nil, "duplicate_queue_item"
  end

  local ids = {}
  local dispatches = {}
  for _, c in ipairs(sendable) do
    local pending = M.pending_text(c)
    local is_follow_up = c.persisted == "sent"
    table.insert(ids, c.id)
    table.insert(dispatches, {
      id = c.id,
      ws_id = c.workspace_id,
      mode = is_follow_up and "follow_up" or "initial",
      is_follow_up = is_follow_up,
      prev_text = pending,
      text = pending,
      prev_confirmation = c.confirmation,
      prev_target_thread_id = c.target_thread_id,
      prev_target_label = c.target_label,
      prev_persisted = c.persisted,
    })
  end

  local prompt_text = M.format_batch_prompt(sendable, target)

  -- Mark hidden targets unviewed so background completion becomes unread without stealing focus.
  if not is_thread_visible(target.id) then
    thread.set_viewed(target.id, false)
  end

  batch_seq = batch_seq + 1
  local batch_id = batch_seq
  local initial_status = target.status == "running" and "queued" or "processing"

  -- Pre-commit sent state before thread.send so fast turns finishing during call_sync("prompt")
  -- never race comments.mark_sent; roll back atomically if thread.send fails or deduplicates.
  local marked = {}
  for idx, c in ipairs(sendable) do
    local updated, mark_err = comments.mark_sent(c.id, {
      ws_id = c.workspace_id,
      target_thread_id = target.id,
      target_label = target.title,
      await_reply = true,
    }, c.workspace_id)
    if not updated then
      for j = #marked, 1, -1 do
        local prev_d = marked[j]
        clear_in_flight(prev_d.ws_id, prev_d.id, batch_id)
        comments.rollback_dispatch(prev_d)
      end
      warn("Failed to mark comment sent: " .. tostring(mark_err))
      return nil, mark_err
    end
    set_in_flight(c.workspace_id, c.id, initial_status, target.id, batch_id)
    table.insert(marked, dispatches[idx])
  end

  local res, send_err = thread.send(target.id, {
    text = prompt_text,
    refs = ids,
    dedupe_key = dedupe_key,
    comment_ids = ids,
    comment_dispatches = dispatches,
  }, { steer = opts.steer == true })

  if not res or res.deduplicated then
    for j = #marked, 1, -1 do
      local prev_d = marked[j]
      clear_in_flight(prev_d.ws_id, prev_d.id, batch_id)
      comments.rollback_dispatch(prev_d)
    end
    emit_status_change({ type = "rolled_back", thread_id = target.id, comment_ids = ids })
    local err_code = send_err or "duplicate_queue_item"
    if err_code == "duplicate_queue_item" then
      warn("Duplicate comment batch already queued")
    else
      warn("Comment send failed: " .. tostring(err_code))
    end
    return nil, err_code
  end

  local final_status = res.queued and "queued" or "processing"
  for _, d in ipairs(dispatches) do
    local ws_map = in_flight[d.ws_id]
    local entry = ws_map and ws_map[d.id] or nil
    if entry and entry.batch_id == batch_id then
      entry.status = final_status
    end
  end
  emit_status_change({
    type = final_status,
    thread_id = target.id,
    comment_ids = ids,
  })

  if should_notify then
    local mode_label = res.queued and (res.lane == "steering" and "queued (steer)" or "queued")
      or "running"
    util.notify(
      string.format("Sent %d comment(s) to %s (%s)", #ids, target.title, mode_label),
      vim.log.levels.INFO
    )
  end

  return {
    thread = target,
    comment_ids = ids,
    dispatches = dispatches,
    queued = res.queued == true,
    lane = res.lane,
    dedupe_key = dedupe_key,
  },
    nil
end

function M.reset()
  if unsub_turn then
    unsub_turn()
    unsub_turn = nil
  end
  if unsub_rollback then
    unsub_rollback()
    unsub_rollback = nil
  end
  if unsub_thread_event then
    unsub_thread_event()
    unsub_thread_event = nil
  end
  if unsub_comment then
    unsub_comment()
    unsub_comment = nil
  end
  enabled = false
  relocate_hook = nil
  in_flight = {}
  batch_seq = 0
  status_listeners = {}
end

return M
