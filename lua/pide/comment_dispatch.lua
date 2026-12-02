--- Cross-file batch comment dispatch, turn reply ingestion, and dual-path queue rollback.
local comment_protocol = require("pide.comment_protocol")
local comment_store = require("pide.comment_store")
local comments = require("pide.comments")
local tabline = require("pide.tabline")
local thread = require("pide.thread")
local util = require("pide.util")
local views = require("pide.views")
local workspace = require("pide.workspace")

local M = {}

M.pending_text = comment_protocol.pending_text
M.build_dedupe_key = comment_protocol.build_dedupe_key
M.format_batch_prompt = comment_protocol.format_batch_prompt
M.parse_comment_replies = comment_protocol.parse_comment_replies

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

local function resolve_sendable_batch(ws, opts)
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
      return nil, "duplicate_queue_item"
    end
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
      return nil, "no sendable comments"
    end
  end
  return sendable, nil
end

local function resolve_target_thread(ws, opts)
  if opts.create_new_thread then
    return thread.create({ ws_id = ws.id })
  end
  if opts.target_thread_id then
    local target = thread.get(opts.target_thread_id)
    if not target then
      return nil, "unknown thread: " .. tostring(opts.target_thread_id)
    end
    if target.ws_id ~= ws.id then
      return nil, "target thread belongs to a different workspace"
    end
    return target, nil
  end
  local active_id = views.active_thread_id()
  local active_th = active_id and thread.get(active_id) or nil
  if active_th and active_th.ws_id == ws.id then
    return active_th, nil
  end
  local ws_threads = thread.list(ws.id)
  if ws_threads[1] then
    return ws_threads[1], nil
  end
  return thread.create({ ws_id = ws.id })
end

local function build_dispatch_records(sendable)
  local ids = {}
  local dispatches = {}
  for _, c in ipairs(sendable) do
    local is_follow_up = c.persisted == "sent"
    table.insert(ids, c.id)
    table.insert(dispatches, {
      id = c.id,
      ws_id = c.workspace_id,
      mode = is_follow_up and "follow_up" or "initial",
      prev_text = comment_protocol.pending_text(c),
      prev_confirmation = c.confirmation,
      prev_target_thread_id = c.target_thread_id,
      prev_target_label = c.target_label,
    })
  end
  return ids, dispatches
end

local function rollback_marked(marked, batch_id)
  for j = #marked, 1, -1 do
    local prev_d = marked[j]
    clear_in_flight(prev_d.ws_id, prev_d.id, batch_id)
    comments.rollback_dispatch(prev_d)
  end
end

local function commit_sent_batch(sendable, dispatches, target, batch_id)
  local initial_status = target.status == "running" and "queued" or "processing"
  local marked = {}
  -- Pre-commit sent state before thread.send so fast turns finishing during call_sync("prompt")
  -- never race comments.mark_sent; roll back atomically if a later mark or thread.send fails.
  for idx, c in ipairs(sendable) do
    local updated, mark_err = comments.mark_sent(c.id, {
      ws_id = c.workspace_id,
      target_thread_id = target.id,
      target_label = target.title,
      await_reply = true,
    }, c.workspace_id)
    if not updated then
      rollback_marked(marked, batch_id)
      return nil, mark_err
    end
    set_in_flight(c.workspace_id, c.id, initial_status, target.id, batch_id)
    table.insert(marked, dispatches[idx])
  end
  return marked, nil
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
    local parsed = comment_protocol.parse_comment_replies(turn_info.text or "", eligible, {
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
        mode = d.mode or "initial",
        prev_text = d.prev_text,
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
  comments.set_inflight_checker(M.runtime_status)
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
  if comment_store.is_workspace_read_only(ws.id) then
    warn("Workspace is read-only")
    return nil, "read_only"
  end

  local sendable, batch_err = resolve_sendable_batch(ws, opts)
  if not sendable then
    warn(
      batch_err == "duplicate_queue_item" and "Duplicate comment batch already queued"
        or "No sendable comments selected"
    )
    return nil, batch_err
  end

  local target, target_err = resolve_target_thread(ws, opts)
  if not target then
    warn("Failed to resolve target Thread: " .. tostring(target_err))
    return nil, target_err or "no target thread"
  end

  local dedupe_key = comment_protocol.build_dedupe_key(target.id, sendable)
  if thread.has_dedupe_key(target.id, dedupe_key) then
    warn("Duplicate comment batch already queued")
    return nil, "duplicate_queue_item"
  end

  local ids, dispatches = build_dispatch_records(sendable)
  local prompt_text = comment_protocol.format_batch_prompt(sendable, target)

  -- Mark hidden targets unviewed so background completion becomes unread without stealing focus.
  if not views.is_thread_visible(target.id) then
    thread.set_viewed(target.id, false)
  end

  batch_seq = batch_seq + 1
  local batch_id = batch_seq
  local marked, mark_err = commit_sent_batch(sendable, dispatches, target, batch_id)
  if not marked then
    warn("Failed to mark comment sent: " .. tostring(mark_err))
    return nil, mark_err
  end

  local res, send_err = thread.send(target.id, {
    text = prompt_text,
    refs = ids,
    dedupe_key = dedupe_key,
    comment_ids = ids,
    comment_dispatches = dispatches,
  }, { steer = opts.steer == true })

  if not res or res.deduplicated then
    rollback_marked(marked, batch_id)
    emit_status_change({ type = "rolled_back", thread_id = target.id, comment_ids = ids })
    local err_code = send_err or "duplicate_queue_item"
    warn(
      err_code == "duplicate_queue_item" and "Duplicate comment batch already queued"
        or ("Comment send failed: " .. tostring(err_code))
    )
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
  comments.set_inflight_checker(nil)
  enabled = false
  relocate_hook = nil
  in_flight = {}
  batch_seq = 0
  status_listeners = {}
end

return M
