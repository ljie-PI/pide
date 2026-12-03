--- Cross-file batch comment dispatch, turn reply ingestion, and dual-path queue rollback.
local comment_protocol = require("pide.comments.protocol")
local comment_relocate = require("pide.comments.relocate")
local comment_state = require("pide.comments.state")
local tabline = require("pide.tabline")
local thread = require("pide.thread")
local util = require("pide.util")
local views = require("pide.views")
local workspace = require("pide.workspace")

local M = {}

M.runtime_status = comment_state.runtime_status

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
        local c = comment_state.get(cid, ws_id)
        if c then
          table.insert(list, c)
        end
      end
    end
    return list
  end
  return comment_state.list(ws_id, { include_dismissed = false, selected = true })
end

local function all_explicit_queued(ws_id, candidates, target_thread_id)
  if #candidates == 0 then
    return false
  end
  local queued_count = 0
  for _, c in ipairs(candidates) do
    if c.persisted ~= "dismissed" and c.confirmation ~= "resolved" then
      local entry = comment_state.get_in_flight(ws_id, c.id)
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
    if comment_state.is_sendable(c) then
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

  local pre_ids = {}
  for _, c in ipairs(sendable) do
    table.insert(pre_ids, c.id)
  end
  -- ADR-0003: recompute line ranges and anchor state before every send.
  comment_relocate.relocate_workspace(ws.id, pre_ids, { sync = true })
  local refreshed = {}
  for _, cid in ipairs(pre_ids) do
    local c = comment_state.get(cid, ws.id)
    if c and comment_state.is_sendable(c) then
      table.insert(refreshed, c)
    end
  end
  sendable = refreshed
  if #sendable == 0 then
    return nil, "no sendable comments"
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
    comment_state.clear_in_flight(prev_d.ws_id, prev_d.id, batch_id)
    comment_state.rollback_dispatch(prev_d)
  end
end

local function commit_sent_batch(sendable, dispatches, target, batch_id)
  local initial_status = target.status == "running" and "queued" or "processing"
  local marked = {}
  -- Pre-commit sent state before thread.send so fast turns finishing during call_sync("prompt")
  -- never race comment_state.mark_sent; roll back atomically if a later mark or thread.send fails.
  for idx, c in ipairs(sendable) do
    local updated, mark_err = comment_state.mark_sent(c.id, {
      ws_id = c.workspace_id,
      target_thread_id = target.id,
      target_label = target.title,
      await_reply = true,
    }, c.workspace_id)
    if not updated then
      rollback_marked(marked, batch_id)
      return nil, mark_err
    end
    comment_state.set_in_flight(c.workspace_id, c.id, initial_status, target.id, batch_id)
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
    comment_state.clear_in_flight(ws_by_id[cid], cid)
  end

  if turn_info.stop_reason == "error" or turn_info.stop_reason == "aborted" then
    emit_status_change({ type = "cleared", thread_id = th.id, comment_ids = ids })
    return
  end

  local eligible = {}
  for _, cid in ipairs(ids) do
    local c = comment_state.get(cid, ws_by_id[cid])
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
      comment_state.record_agent_reply(cid, {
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
      comment_state.clear_in_flight(ws_id, d.id)
      comment_state.rollback_dispatch({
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
    if comment_state.mark_thread_queued_processing(ev.thread_id, ev.consumed_comment_ids) then
      emit_status_change({
        type = "processing",
        thread_id = ev.thread_id,
        comment_ids = ev.consumed_comment_ids,
      })
    end
  elseif ev.type == "status_changed" and ev.status ~= "running" and ev.status ~= "needs_input" then
    local cleared = comment_state.clear_thread_processing(ev.thread_id)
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
  unsub_comment = comment_state.on_change(function(ev)
    if ev and ev.comment and (ev.type == "dismissed" or ev.type == "resolved") then
      if comment_state.clear_in_flight(ev.ws_id, ev.comment.id) then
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
  if workspace.is_read_only(ws) then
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
    comment_state.update_in_flight_status(d.ws_id, d.id, batch_id, final_status)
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
  comment_state.clear_all_in_flight()
  enabled = false
  batch_seq = 0
  status_listeners = {}
end

return M
