--- Cross-file batch comment dispatch, unified delivery tracking, and multi-turn reply ingestion.
local comment_delivery = require("pide.comments.delivery")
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

local function handle_turn_complete(th, turn_info)
  if type(turn_info) ~= "table" then
    return
  end

  local delivery_ids = type(turn_info.delivery_ids) == "table" and turn_info.delivery_ids or {}
  for _, did in ipairs(delivery_ids) do
    local b = comment_delivery.get(did)
    if b and b.state == "submitting" then
      comment_delivery.buffer_event(b, {
        kind = "turn_complete",
        th = th,
        turn_info = vim.deepcopy(turn_info),
      })
      return
    end
  end

  local active_batches = {}
  local any_tracked = false
  for _, did in ipairs(delivery_ids) do
    local b = comment_delivery.get(did)
    if b then
      any_tracked = true
      if comment_delivery.is_active(b) then
        table.insert(active_batches, b)
      end
    end
  end

  -- Intermediate tool progress turns stay in Thread transcript and keep processing active.
  if turn_info.has_tool_calls == true and turn_info.stop_reason ~= "aborted" then
    return
  end

  if #active_batches > 0 then
    if turn_info.stop_reason == "error" then
      return
    end
    if turn_info.stop_reason == "aborted" then
      local cleared_ids = {}
      for _, b in ipairs(active_batches) do
        b.state = "aborted"
        for _, cid in ipairs(comment_delivery.clear_batch_items(b, "aborted", th.id)) do
          table.insert(cleared_ids, cid)
        end
      end
      if #cleared_ids > 0 then
        status_emitter.emit({
          type = "cleared",
          reason = "aborted",
          thread_id = th.id,
          delivery_id = #active_batches == 1 and active_batches[1].delivery_id or nil,
          comment_ids = cleared_ids,
        })
      end
      return
    end

    local entries = {}
    local cleared_ids = {}
    for _, b in ipairs(active_batches) do
      for _, item in ipairs(b.items) do
        if not item.archived and not item.rolled_back and item.source_origin then
          local source_ws = workspace.resolve_origin(item.source_origin, { allow_archived = true })
          if source_ws then
            comment_state.clear_runtime_flags(item.id, item.source_origin)
            table.insert(cleared_ids, item.id)
            table.insert(entries, {
              item = item,
              id = item.id,
              source_origin = item.source_origin,
              delivery_id = b.delivery_id,
            })
          end
        end
      end
    end

    local is_unambiguous = (#active_batches == 1)
      and (#delivery_ids <= 1)
      and (turn_info.ambiguous ~= true)
    local replied_ids, unverified_ids =
      comment_delivery.apply_replies(th, turn_info, entries, is_unambiguous)

    for _, b in ipairs(active_batches) do
      comment_delivery.update_completion_state(b)
    end

    comment_delivery.emit_reply_status(status_emitter, {
      thread_id = th.id,
      delivery_id = #active_batches == 1 and active_batches[1].delivery_id or nil,
      replied_ids = replied_ids,
      unverified_ids = unverified_ids,
      cleared_ids = cleared_ids,
    })
    return
  end

  -- Already-settled tracked deliveries must never fall through to fallback refs and re-archive.
  if any_tracked then
    return
  end

  local refs = comment_protocol.parse_turn_comment_refs(turn_info, th and th.ws_id)
  if #refs == 0 then
    return
  end

  local verified_entries = {}
  local verified_ids = {}
  for _, ref in ipairs(refs) do
    if not ref.origin_unverified and ref.source_origin then
      local source_ws = workspace.resolve_origin(ref.source_origin, { allow_archived = true })
      if source_ws then
        comment_state.clear_runtime_flags(ref.id, ref.source_origin)
        table.insert(verified_ids, ref.id)
        table.insert(verified_entries, {
          id = ref.id,
          source_origin = ref.source_origin,
          delivery_id = #delivery_ids == 1 and delivery_ids[1] or nil,
        })
      end
    end
  end

  if #verified_entries == 0 then
    return
  end

  if turn_info.stop_reason == "error" or turn_info.stop_reason == "aborted" then
    status_emitter.emit({ type = "cleared", thread_id = th.id, comment_ids = verified_ids })
    return
  end

  local is_unambiguous = (turn_info.ambiguous ~= true) and (#delivery_ids <= 1)
  local replied_ids, unverified_ids =
    comment_delivery.apply_replies(th, turn_info, verified_entries, is_unambiguous)

  comment_delivery.emit_reply_status(status_emitter, {
    thread_id = th.id,
    replied_ids = replied_ids,
    unverified_ids = unverified_ids,
    cleared_ids = verified_ids,
  })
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
        local key = comment_origin.comment_key(ref.source_origin, ref.id)
        if key and th and th.id then
          comment_delivery.mark_item_rolled_back(th.id, key)
        end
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

local function handle_delivery_outcome(th, ev)
  if type(ev) ~= "table" or type(ev.delivery_id) ~= "string" then
    return
  end
  local batch = comment_delivery.get(ev.delivery_id)
  if not batch then
    return
  end
  if batch.state == "submitting" then
    comment_delivery.buffer_event(batch, {
      kind = "delivery_outcome",
      th = th,
      ev = vim.deepcopy(ev),
    })
    return
  end

  local outcome = ev.outcome
  local thread_id = (th and th.id) or ev.thread_id or batch.thread_id
  if outcome == "consumed" then
    if batch.state == "queued" then
      batch.state = "processing"
      local ids = comment_delivery.mark_batch_processing(batch, thread_id)
      if #ids > 0 then
        status_emitter.emit({
          type = "processing",
          thread_id = thread_id,
          delivery_id = batch.delivery_id,
          comment_ids = ids,
        })
      end
    end
  elseif outcome == "preempted" then
    if comment_delivery.is_active(batch) then
      batch.state = "unverified"
      local ids = comment_delivery.clear_batch_items(batch, "preempted", thread_id)
      if #ids > 0 then
        status_emitter.emit({
          type = "unverified",
          reason = ev.reason or "preempted",
          thread_id = thread_id,
          delivery_id = batch.delivery_id,
          comment_ids = ids,
        })
      end
    end
  elseif outcome == "handled" then
    if comment_delivery.is_active(batch) then
      batch.state = "handled"
      local ids = comment_delivery.clear_batch_items(batch, nil, thread_id)
      if #ids > 0 then
        status_emitter.emit({
          type = "cleared",
          reason = "handled",
          thread_id = thread_id,
          delivery_id = batch.delivery_id,
          comment_ids = ids,
        })
      end
    end
  elseif outcome == "terminated" then
    if comment_delivery.is_active(batch) then
      batch.state = "unverified"
      local ids = comment_delivery.clear_batch_items(batch, "aborted", thread_id)
      if #ids > 0 then
        status_emitter.emit({
          type = "unverified",
          reason = ev.reason or "terminated",
          thread_id = thread_id,
          delivery_id = batch.delivery_id,
          comment_ids = ids,
        })
      end
    end
  elseif
    outcome == "withdrawn"
    or outcome == "drained"
    or outcome == "rejected"
    or outcome == "replay_failed"
  then
    batch.state = "rolled_back"
  end
end

local function handle_thread_event(ev)
  if type(ev) ~= "table" then
    return
  end
  if ev.type == "queue_changed" and type(ev.consumed_comment_ids) == "table" then
    if ev.consumed_delivery_id and comment_delivery.get(ev.consumed_delivery_id) then
      return
    end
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
  elseif ev.type == "aborted" and ev.thread_id then
    for _, b in ipairs(comment_delivery.batches_for_thread(ev.thread_id)) do
      if b.state == "submitting" then
        comment_delivery.buffer_event(b, { kind = "thread_event", ev = vim.deepcopy(ev) })
      elseif b.state == "processing" then
        b.state = "aborted"
        local ids = comment_delivery.clear_batch_items(b, "aborted", ev.thread_id)
        if #ids > 0 then
          status_emitter.emit({
            type = "cleared",
            reason = "aborted",
            thread_id = ev.thread_id,
            delivery_id = b.delivery_id,
            comment_ids = ids,
          })
        end
      end
    end
  elseif ev.type == "agent_settled" and ev.thread_id then
    for _, did in ipairs(ev.unsettled_delivery_ids or {}) do
      local b = comment_delivery.get(did)
      if b and b.thread_id == ev.thread_id then
        if b.state == "submitting" then
          comment_delivery.buffer_event(b, { kind = "thread_event", ev = vim.deepcopy(ev) })
        elseif comment_delivery.is_active(b) then
          local reason = ev.error and "error" or (ev.aborted and "aborted" or "ambiguous")
          b.state = ev.aborted and "aborted" or "unverified"
          local ids = comment_delivery.clear_batch_items(b, reason, ev.thread_id)
          if #ids > 0 then
            status_emitter.emit({
              type = "unverified",
              reason = reason,
              thread_id = ev.thread_id,
              delivery_id = b.delivery_id,
              comment_ids = ids,
            })
          end
        end
      end
    end
  elseif ev.type == "status_changed" and ev.status ~= "running" and ev.status ~= "needs_input" then
    local cleared_ids = {}
    local seen_cleared = {}
    local has_submitting = false
    for _, b in ipairs(comment_delivery.batches_for_thread(ev.thread_id)) do
      if b.state == "submitting" then
        has_submitting = true
        comment_delivery.buffer_event(b, { kind = "thread_event", ev = vim.deepcopy(ev) })
      elseif b.state == "processing" then
        local reason = ev.status == "failed" and "error" or "aborted"
        b.state = (ev.status == "failed" or ev.status == "interrupted") and "aborted"
          or "unverified"
        for _, cid in ipairs(comment_delivery.clear_batch_items(b, reason, ev.thread_id)) do
          if not seen_cleared[cid] then
            seen_cleared[cid] = true
            table.insert(cleared_ids, cid)
          end
        end
      end
    end
    if not has_submitting then
      for _, cid in ipairs(comment_state.clear_thread_processing(ev.thread_id)) do
        if not seen_cleared[cid] then
          seen_cleared[cid] = true
          table.insert(cleared_ids, cid)
        end
      end
    end
    if #cleared_ids > 0 then
      status_emitter.emit({
        type = "cleared",
        thread_id = ev.thread_id,
        comment_ids = cleared_ids,
      })
    end
  end
end

local function flush_buffered_events(batch)
  local events = comment_delivery.take_buffered_events(batch)
  if not events then
    return
  end
  for _, rec in ipairs(events) do
    if rec.kind == "delivery_outcome" then
      handle_delivery_outcome(rec.th, rec.ev)
    elseif rec.kind == "turn_complete" then
      handle_turn_complete(rec.th, rec.turn_info)
    elseif rec.kind == "thread_event" then
      handle_thread_event(rec.ev)
    end
  end
end

function M.enable()
  listener_disposables.dispose()
  listener_disposables.add({
    thread.on_turn_complete(handle_turn_complete),
    thread.on_comment_rollback(handle_comment_rollback),
    thread.on_delivery_outcome(handle_delivery_outcome),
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

  if not opts.target_thread_id and not opts.create_new_thread then
    for _, c in ipairs(sendable) do
      if c.target_thread_id and not thread.get(c.target_thread_id) then
        local msg = string.format(
          "comment %s targets removed thread %s; explicitly select a new target thread",
          c.id,
          c.target_thread_id
        )
        warn(msg)
        return nil, msg
      end
    end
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
    local delivery_id = "d-" .. util.unique_token()
    local tracked = comment_delivery.create_batch(delivery_id, target.id, item.batch)

    local res, send_err = thread.send(target.id, {
      delivery_id = delivery_id,
      text = item.prompt_text,
      refs = item.ids,
      dedupe_key = item.dedupe_key,
      comment_ids = item.ids,
      comment_dispatches = item.dispatches,
    }, { steer = opts.steer == true })

    if not res or res.deduplicated then
      comment_delivery.drop(delivery_id)
      local err_code = send_err or "duplicate_queue_item"
      warn(
        err_code == "duplicate_queue_item" and "Duplicate comment batch already queued"
          or ("Comment send failed: " .. tostring(err_code))
      )
      return nil, err_code
    end

    local effective_delivery_id = util.non_empty(res.delivery_id) or delivery_id
    if effective_delivery_id ~= delivery_id then
      comment_delivery.rekey(delivery_id, effective_delivery_id)
    end

    local is_handled = res.disposition == "handled"
    local is_queued = res.queued == true
    local rt_status = is_handled and false or (is_queued and "queued" or "processing")
    tracked.state = is_handled and "handled" or (is_queued and "queued" or "processing")

    comment_delivery.transition_batch_sent(tracked, target, rt_status)
    flush_buffered_events(tracked)

    if tracked.state == "queued" or tracked.state == "processing" or tracked.state == "handled" then
      local final_status = tracked.state == "queued" and "queued"
        or (tracked.state == "handled" and "cleared" or "processing")
      status_emitter.emit({
        type = final_status,
        thread_id = target.id,
        delivery_id = tracked.delivery_id,
        comment_ids = comment_delivery.comment_ids(tracked),
      })
    end

    if res.delivery_id and res.accepted ~= true then
      thread.watch_delivery(target.id, res.delivery_id, {
        queued = is_queued,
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
      queued = is_queued,
      lane = res.lane,
      delivery_id = tracked.delivery_id,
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
    delivery_id = sent_batches[#sent_batches].delivery_id,
    accepted = last_res.accepted == true,
    dedupe_key = last_dedupe,
    batches = #sent_batches > 1 and sent_batches or nil,
  },
    nil
end

function M.reset()
  listener_disposables.dispose()
  enabled = false
  comment_delivery.reset()
  status_emitter.clear()
end

return M
