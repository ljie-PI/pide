--- Cross-file batch comment dispatch and turn reply ingestion.
local comment_protocol = require("pide.comments.protocol")
local comment_relocate = require("pide.comments.relocate")
local comment_state = require("pide.comments.state")
local thread = require("pide.thread")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

M.runtime_status = comment_state.runtime_status

local status_emitter = util.new_emitter()
local enabled = false
local listener_disposables = util.new_disposables()

---@param fn fun(ev: table)
---@return fun() unsubscribe
function M.on_status_change(fn)
  return status_emitter.on(fn)
end

local function resolve_workspace(ws_id)
  if ws_id ~= nil then
    return workspace.resolve(ws_id, { writable = true })
  end
  local active_id = ui.active_ws_id()
  if active_id and workspace.get(active_id) then
    return workspace.resolve(active_id, { writable = true })
  end
  return workspace.resolve(nil, { writable = true })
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

local function all_explicit_queued(candidates, target_thread_id)
  if #candidates == 0 then
    return false
  end
  local queued_count = 0
  for _, c in ipairs(candidates) do
    if c.persisted ~= "dismissed" and c.confirmation ~= "resolved" then
      local still_queued = c.queued
        and (not target_thread_id or c.target_thread_id == target_thread_id)
      if not still_queued then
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
      and all_explicit_queued(candidates, opts.target_thread_id)
    then
      return nil, "duplicate_queue_item"
    end
    return nil, "no sendable comments"
  end

  local pre_ids = {}
  for _, c in ipairs(sendable) do
    table.insert(pre_ids, c.id)
  end
  -- Recompute line ranges and anchor state before every send.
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
  local active_id = ui.active_thread_id()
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
      prev_review_closure = type(c.review_closure) == "table" and vim.deepcopy(c.review_closure)
        or nil,
    })
  end
  return ids, dispatches
end

-- Mark sent only after the RPC succeeded: a failed send leaves the comments in
-- draft (resendable). Fast turns can finish during the synchronous send, so
-- replies are ingested from the turn's own comment ids regardless of the
-- persisted flag.
local function finalize_sent_batch(sendable, target, queued)
  for _, c in ipairs(sendable) do
    comment_state.mark_sent(c.id, {
      ws_id = c.workspace_id,
      target_thread_id = target.id,
      target_label = target.title,
      await_reply = true,
      review_closure = false,
    }, c.workspace_id)
    if queued then
      comment_state.mark_queued(c.id, c.workspace_id)
    end
  end
end

local function handle_turn_complete(th, turn_info)
  if type(turn_info) ~= "table" then
    return
  end
  local ids, ws_by_id = comment_protocol.parse_turn_comment_ids(turn_info, th.ws_id)
  if #ids == 0 then
    return
  end

  for _, cid in ipairs(ids) do
    comment_state.clear_runtime_flags(cid, ws_by_id[cid])
  end

  if turn_info.stop_reason == "error" or turn_info.stop_reason == "aborted" then
    status_emitter.emit({ type = "cleared", thread_id = th.id, comment_ids = ids })
    return
  end

  local eligible = {}
  for _, cid in ipairs(ids) do
    local c = comment_state.get(cid, ws_by_id[cid])
    -- Never modify comments that were already Resolved or dismissed before the turn finished.
    if c and c.persisted ~= "dismissed" and c.confirmation ~= "resolved" then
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

  status_emitter.emit({ type = "replied", thread_id = th.id, comment_ids = eligible })
end

local function handle_comment_rollback(th, dispatches)
  if type(dispatches) ~= "table" or #dispatches == 0 then
    return
  end
  local ids, ws_by_id, dispatches_by_id =
    comment_protocol.parse_turn_comment_ids({ comment_dispatches = dispatches }, th and th.ws_id)
  local rolled_ids = {}
  for _, cid in ipairs(ids) do
    local d = dispatches_by_id[cid]
    comment_state.rollback_dispatch({
      id = cid,
      ws_id = ws_by_id[cid],
      mode = d.mode or "initial",
      prev_text = d.prev_text,
      prev_confirmation = d.prev_confirmation,
      prev_target_thread_id = d.prev_target_thread_id,
      prev_target_label = d.prev_target_label,
      prev_review_closure = d.prev_review_closure,
    })
    table.insert(rolled_ids, cid)
  end
  status_emitter.emit({ type = "rolled_back", thread_id = th and th.id, comment_ids = rolled_ids })
end

local function handle_thread_event(ev)
  if type(ev) ~= "table" then
    return
  end
  if ev.type == "queue_changed" and type(ev.consumed_comment_ids) == "table" then
    if comment_state.mark_thread_queued_processing(ev.thread_id, ev.consumed_comment_ids) then
      status_emitter.emit({
        type = "processing",
        thread_id = ev.thread_id,
        comment_ids = ev.consumed_comment_ids,
      })
    end
  elseif ev.type == "status_changed" and ev.status ~= "running" and ev.status ~= "needs_input" then
    local cleared = comment_state.clear_thread_processing(ev.thread_id)
    if #cleared > 0 then
      status_emitter.emit({ type = "cleared", thread_id = ev.thread_id, comment_ids = cleared })
    end
  end
end

function M.enable()
  listener_disposables.dispose()
  listener_disposables.add({
    thread.on_turn_complete(handle_turn_complete),
    thread.on_comment_rollback(handle_comment_rollback),
    thread.on_event(handle_thread_event),
  })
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

  local ws, ws_err = resolve_workspace(opts.ws_id)
  if not ws then
    if ws_err == "read_only" then
      warn("Workspace is read-only")
    else
      warn(ws_err == "no active workspace" and "No active workspace" or tostring(ws_err))
    end
    return nil, ws_err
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
  if not ui.is_thread_visible(target.id) then
    thread.set_viewed(target.id, false)
  end

  local res, send_err = thread.send(target.id, {
    text = prompt_text,
    refs = ids,
    dedupe_key = dedupe_key,
    comment_ids = ids,
    comment_dispatches = dispatches,
  }, { steer = opts.steer == true })

  if not res or res.deduplicated then
    local err_code = send_err or "duplicate_queue_item"
    warn(
      err_code == "duplicate_queue_item" and "Duplicate comment batch already queued"
        or ("Comment send failed: " .. tostring(err_code))
    )
    return nil, err_code
  end

  finalize_sent_batch(sendable, target, res.queued == true)
  if res.disposition == "handled" then
    for _, cid in ipairs(ids) do
      comment_state.clear_runtime_flags(cid, ws.id)
    end
  end
  local final_status = res.queued and "queued"
    or (res.disposition == "handled" and "cleared" or "processing")
  status_emitter.emit({
    type = final_status,
    thread_id = target.id,
    comment_ids = ids,
  })

  if res.delivery_id and res.accepted ~= true then
    thread.watch_delivery(target.id, res.delivery_id, {
      queued = res.queued == true,
      on_rejected = function(ev)
        warn("Comment send failed: " .. tostring(ev.error or "prompt rejected"))
      end,
    })
  end

  if should_notify then
    local mode_label
    if res.disposition == "handled" then
      mode_label = "handled"
    elseif res.accepted == false then
      mode_label = "submitted"
    elseif res.queued then
      mode_label = res.lane == "steering" and "queued (steer)" or "queued"
    else
      mode_label = "running"
    end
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
    delivery_id = res.delivery_id,
    accepted = res.accepted == true,
    dedupe_key = dedupe_key,
  },
    nil
end

function M.reset()
  listener_disposables.dispose()
  enabled = false
  status_emitter.clear()
end

return M
