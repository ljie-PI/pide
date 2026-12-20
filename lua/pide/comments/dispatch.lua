--- Cross-file batch comment dispatch and turn reply ingestion.
local comment_origin = require("pide.comments.origin")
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
    for _, entry in ipairs(comment_ids) do
      local c = nil
      if type(entry) == "string" then
        c = comment_state.get(entry, ws_id)
      elseif type(entry) == "table" and type(entry.id) == "string" then
        if entry.source_origin ~= nil then
          c = comment_state.get_by_origin(entry.source_origin, entry.id)
        elseif entry.ws_id ~= nil then
          c = comment_state.get(entry.id, entry.ws_id)
        elseif entry.workspace_id ~= nil then
          c = comment_state.get(entry.id, entry.workspace_id)
        else
          c = comment_state.get(entry.id, ws_id)
        end
      end
      if c then
        local origin = comment_origin.origin_of_comment(c)
        local key = comment_origin.comment_key(origin, c.id)
          or (tostring(c.workspace_id or ws_id) .. "\0" .. c.id)
        if not seen[key] then
          seen[key] = true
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

  local pre_refs = {}
  local ids_by_ws = {}
  for _, c in ipairs(sendable) do
    local origin = comment_origin.origin_of_comment(c, ws)
    table.insert(pre_refs, { id = c.id, ws_id = c.workspace_id, origin = origin })
    local bucket = ids_by_ws[c.workspace_id]
    if not bucket then
      bucket = {}
      ids_by_ws[c.workspace_id] = bucket
    end
    table.insert(bucket, c.id)
  end
  -- Recompute line ranges and anchor state before every send.
  for c_ws_id, c_ids in pairs(ids_by_ws) do
    comment_relocate.relocate_workspace(c_ws_id, c_ids, { sync = true })
  end
  local refreshed = {}
  for _, ref in ipairs(pre_refs) do
    local c = ref.origin and comment_state.get_by_origin(ref.origin, ref.id)
      or comment_state.get(ref.id, ref.ws_id)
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

-- Mark sent only after the RPC succeeded: a failed send leaves the comments in
-- draft (resendable). Fast turns can finish during the synchronous send, so
-- replies are ingested from the turn's own comment ids regardless of the
-- persisted flag.
local function finalize_sent_batch(sendable, target, queued)
  local target_origin = workspace.origin_of(target.ws_id)
  for _, c in ipairs(sendable) do
    local source_origin = comment_origin.origin_of_comment(c)
    local lookup = source_origin or c.workspace_id
    comment_state.mark_sent(c.id, {
      ws_id = c.workspace_id,
      source_origin = source_origin,
      target_thread_id = target.id,
      target_label = target.title,
      target_origin = target_origin,
      await_reply = true,
      review_closure = false,
    }, lookup)
    if queued then
      comment_state.mark_queued(c.id, lookup)
    end
  end
end

local function handle_turn_complete(th, turn_info)
  if type(turn_info) ~= "table" then
    return
  end
  local refs = comment_protocol.parse_turn_comment_refs(turn_info, th and th.ws_id)
  if #refs == 0 then
    return
  end

  local verified = {}
  local verified_ids = {}
  for _, ref in ipairs(refs) do
    if not ref.origin_unverified and ref.source_origin then
      local source_ws = workspace.resolve_origin(ref.source_origin, { allow_archived = true })
      if source_ws then
        comment_state.clear_runtime_flags(ref.id, ref.source_origin)
        table.insert(verified, ref)
        table.insert(verified_ids, ref.id)
      end
    end
  end

  if #verified == 0 then
    return
  end

  if turn_info.stop_reason == "error" or turn_info.stop_reason == "aborted" then
    status_emitter.emit({ type = "cleared", thread_id = th.id, comment_ids = verified_ids })
    return
  end

  local candidates = {}
  local origin_count_by_id = {}
  for _, ref in ipairs(verified) do
    local c = comment_state.get_by_origin(ref.source_origin, ref.id)
    -- Never modify comments that were already Resolved or dismissed before the turn finished.
    if c and c.persisted ~= "dismissed" and c.confirmation ~= "resolved" then
      table.insert(candidates, ref)
      local bucket = origin_count_by_id[ref.id]
      if not bucket then
        bucket = {}
        origin_count_by_id[ref.id] = bucket
      end
      local ok = comment_origin.origin_key(ref.source_origin)
      if ok and not bucket[ok] then
        bucket[ok] = true
        bucket._n = (bucket._n or 0) + 1
      end
    end
  end

  -- Refuse write-back if one reply contains colliding [C-N] tags across origins.
  local eligible = {}
  local eligible_ids = {}
  for _, ref in ipairs(candidates) do
    local counts = origin_count_by_id[ref.id]
    if counts and counts._n == 1 then
      table.insert(eligible, ref)
      table.insert(eligible_ids, ref.id)
    end
  end

  if #eligible > 0 then
    local parsed = comment_protocol.parse_comment_replies(turn_info.text or "", eligible_ids, {
      thread_label = th.title,
      thread_id = th.id,
    })
    local turn_ref = th.id .. ":" .. tostring(turn_info.entry_id or th.leaf_entry_id or "")
    local now = os.time()
    for _, ref in ipairs(eligible) do
      comment_state.record_agent_reply(ref.id, {
        text = parsed[ref.id],
        turn_ref = turn_ref,
        ts = now,
      }, ref.source_origin)
    end
  end

  status_emitter.emit({ type = "replied", thread_id = th.id, comment_ids = eligible_ids })
end

local function handle_comment_rollback(th, dispatches)
  if type(dispatches) ~= "table" or #dispatches == 0 then
    return
  end
  local refs =
    comment_protocol.parse_turn_comment_refs({ comment_dispatches = dispatches }, th and th.ws_id)
  local rolled_ids = {}
  for _, ref in ipairs(refs) do
    if not ref.origin_unverified and ref.source_origin and type(ref.dispatch) == "table" then
      local d = ref.dispatch
      local rolled = comment_state.rollback_dispatch({
        id = ref.id,
        source_origin = ref.source_origin,
        mode = d.mode or "initial",
        prev_text = d.prev_text,
        prev_persisted = d.prev_persisted,
        prev_confirmation = d.prev_confirmation,
        prev_target_thread_id = d.prev_target_thread_id,
        prev_target_label = d.prev_target_label,
        prev_target_origin = d.prev_target_origin,
        prev_review_closure = d.prev_review_closure,
      })
      if rolled then
        table.insert(rolled_ids, ref.id)
      end
    end
  end
  if #rolled_ids > 0 then
    status_emitter.emit({
      type = "rolled_back",
      thread_id = th and th.id,
      comment_ids = rolled_ids,
    })
  end
end

local function handle_thread_event(ev)
  if type(ev) ~= "table" then
    return
  end
  if ev.type == "queue_changed" and type(ev.consumed_comment_ids) == "table" then
    local th = ev.thread_id and thread.get(ev.thread_id) or nil
    if
      comment_state.mark_thread_queued_processing(
        ev.thread_id,
        ev.consumed_comment_ids,
        ev.consumed_comment_dispatches,
        th and th.ws_id or nil
      )
    then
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

  local batches = comment_origin.split_batches_by_origin(sendable, ws)

  local prepared = {}
  for _, batch in ipairs(batches) do
    local dedupe_key = comment_protocol.build_dedupe_key(target.id, batch)
    if thread.has_dedupe_key(target.id, dedupe_key) then
      warn("Duplicate comment batch already queued")
      return nil, "duplicate_queue_item"
    end
    local ids, dispatches = comment_origin.build_dispatch_records(batch)
    table.insert(prepared, {
      batch = batch,
      ids = ids,
      dispatches = dispatches,
      dedupe_key = dedupe_key,
      prompt_text = comment_protocol.format_batch_prompt(batch, target),
    })
  end

  -- Mark hidden targets unviewed so background completion becomes unread without stealing focus.
  if not ui.is_thread_visible(target.id) then
    thread.set_viewed(target.id, false)
  end

  local all_ids = {}
  local all_dispatches = {}
  local sent_batches = {}
  local last_res = nil
  local last_dedupe = nil

  for _, item in ipairs(prepared) do
    local res, send_err = thread.send(target.id, {
      text = item.prompt_text,
      refs = item.ids,
      dedupe_key = item.dedupe_key,
      comment_ids = item.ids,
      comment_dispatches = item.dispatches,
    }, { steer = opts.steer == true })

    if not res or res.deduplicated then
      local err_code = send_err or "duplicate_queue_item"
      warn(
        err_code == "duplicate_queue_item" and "Duplicate comment batch already queued"
          or ("Comment send failed: " .. tostring(err_code))
      )
      return nil, err_code
    end

    finalize_sent_batch(item.batch, target, res.queued == true)
    if res.disposition == "handled" then
      for _, c in ipairs(item.batch) do
        comment_state.clear_runtime_flags(
          c.id,
          comment_origin.origin_of_comment(c) or c.workspace_id
        )
      end
    end
    local final_status = res.queued and "queued"
      or (res.disposition == "handled" and "cleared" or "processing")
    status_emitter.emit({
      type = final_status,
      thread_id = target.id,
      comment_ids = item.ids,
    })

    if res.delivery_id and res.accepted ~= true then
      thread.watch_delivery(target.id, res.delivery_id, {
        queued = res.queued == true,
        on_rejected = function(ev)
          warn("Comment send failed: " .. tostring(ev.error or "prompt rejected"))
        end,
      })
    end

    for _, cid in ipairs(item.ids) do
      table.insert(all_ids, cid)
    end
    for _, d in ipairs(item.dispatches) do
      table.insert(all_dispatches, d)
    end
    table.insert(sent_batches, {
      comment_ids = item.ids,
      dispatches = item.dispatches,
      queued = res.queued == true,
      lane = res.lane,
      delivery_id = res.delivery_id,
      accepted = res.accepted == true,
      dedupe_key = item.dedupe_key,
    })
    last_res = res
    last_dedupe = item.dedupe_key
  end

  if should_notify then
    local mode_label
    if last_res.disposition == "handled" then
      mode_label = "handled"
    elseif last_res.accepted == false then
      mode_label = "submitted"
    elseif last_res.queued then
      mode_label = last_res.lane == "steering" and "queued (steer)" or "queued"
    else
      mode_label = "running"
    end
    util.notify(
      string.format("Sent %d comment(s) to %s (%s)", #all_ids, target.title, mode_label),
      vim.log.levels.INFO
    )
  end

  return {
    thread = target,
    comment_ids = all_ids,
    dispatches = all_dispatches,
    queued = last_res.queued == true,
    lane = last_res.lane,
    delivery_id = last_res.delivery_id,
    accepted = last_res.accepted == true,
    dedupe_key = last_dedupe,
    batches = #sent_batches > 1 and sent_batches or nil,
  },
    nil
end

function M.reset()
  listener_disposables.dispose()
  enabled = false
  status_emitter.clear()
end

return M
