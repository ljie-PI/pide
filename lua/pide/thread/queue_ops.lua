--- Serialized per-client Pi queue mutations, evidence-based reconciliation, and per-item replay.
local agent = require("pide.transport_pi")
local queue_reconcile = require("pide.thread.queue_reconcile")
local system_delivery = require("pide.thread.system_delivery")
local thread_attachments = require("pide.thread.attachments")
local thread_queue = require("pide.thread.queue")
local util = require("pide.util")

local M = {}

local DEFAULT_CLEAR_TIMEOUT_MS = 1000
local DEFAULT_REPLAY_TIMEOUT_MS = 1000
local DEFAULT_ACK_TIMEOUT_MS = 150
local CONSUMPTION_SETTLE_WAIT_MS = 30

local sessions_by_client = {}
local active_client_by_thread = {}

---@class PideClearQueueResult
---@field ok boolean
---@field status "cleared"|"rejected"|"unknown"
---@field removed? { steering: string[], follow_up: string[] }
---@field has_evidence? boolean
---@field error? string
---@field message? string

local function ensure_session(th, client)
  if not client or type(client.id) ~= "string" then
    return nil
  end
  local s = sessions_by_client[client.id]
  if not s then
    s = {
      client = client,
      client_id = client.id,
      thread_id = th.id,
      mutation_epoch = 0,
      order_seq = 0,
      op_in_flight = nil,
      active_op = nil,
      records = {},
      last_queue_snapshot = nil,
      terminated = false,
      last_clear_status = nil,
      last_clear_error = nil,
    }
    sessions_by_client[client.id] = s
  end
  return s
end

local function get_session(th, rt)
  local client = rt and rt.client or nil
  if not client then
    return nil
  end
  return ensure_session(th, client)
end

local function build_record(item, client_id, order)
  return {
    id = item.id,
    delivery_id = item.delivery_id,
    client_id = client_id,
    lane = item.lane,
    order = order,
    wire_text = item.wire_text,
    phase = item.phase or "queued",
    reason = item.unknown_reason or item.error or item.terminated_reason,
  }
end

local function sync_record(session, item, phase, reason)
  if not session or type(item) ~= "table" or not item.id then
    return
  end
  local rec = session.records[item.id]
  if not rec then
    rec = build_record(item, session.client_id, item.order or 0)
    session.records[item.id] = rec
  end
  rec.lane = item.lane
  if item.order ~= nil then
    rec.order = item.order
  end
  rec.wire_text = item.wire_text
  if phase ~= nil then
    item.phase = phase
    rec.phase = phase
  end
  if reason ~= nil then
    rec.reason = reason
  end
end

local function emit_event(hooks, ev)
  if hooks and type(hooks.on_event) == "function" then
    pcall(hooks.on_event, ev)
  end
end

local function append_errors(dst, src)
  for _, e in ipairs(src or {}) do
    if type(e) == "string" and e ~= "" then
      table.insert(dst, e)
    end
  end
end

---@param th table
---@param item table|nil
---@param lane string|nil
---@param outcome string
---@param opts? table
---@param hooks? table
---@return string[]
function M.emit_delivery_outcome(th, item, lane, outcome, opts, hooks)
  opts = opts or {}
  local payload = {
    type = "delivery_outcome",
    thread_id = th.id,
    client_id = opts.client_id or (item and item.client_id) or nil,
    delivery_id = opts.delivery_id or (item and item.delivery_id) or nil,
    item_id = opts.item_id or (item and item.id) or nil,
    lane = lane or (item and item.lane) or "prompt",
    outcome = outcome,
    disposition = opts.disposition,
    reason = opts.reason,
    dedupe_key = opts.dedupe_key or (item and item.dedupe_key) or nil,
    refs = item and vim.deepcopy(item.refs or {}) or (opts.refs and vim.deepcopy(opts.refs) or {}),
    comment_ids = item and vim.deepcopy(item.comment_ids or {})
      or (opts.comment_ids and vim.deepcopy(opts.comment_ids) or {}),
    comment_dispatches = item and vim.deepcopy(item.comment_dispatches or {})
      or (opts.comment_dispatches and vim.deepcopy(opts.comment_dispatches) or {}),
    metadata = item and type(item.metadata) == "table" and vim.deepcopy(item.metadata)
      or (type(opts.metadata) == "table" and vim.deepcopy(opts.metadata) or nil),
  }
  local errs = {}
  if hooks and type(hooks.on_delivery_outcome) == "function" then
    local ok, err = pcall(hooks.on_delivery_outcome, th, payload)
    if not ok then
      table.insert(errs, tostring(err))
    elseif type(err) == "table" then
      append_errors(errs, err)
    end
  end
  emit_event(hooks, payload)
  return errs
end

local function record_pending_reconcile(th, op_name, item_ids, persist_err, listener_errs)
  th.pending_reconcile = th.pending_reconcile or {}
  local rec = {
    op = op_name,
    item_ids = vim.deepcopy(item_ids or {}),
    persist_error = persist_err,
    listener_errors = (listener_errs and #listener_errs > 0) and vim.deepcopy(listener_errs) or nil,
    ts = os.time(),
  }
  table.insert(th.pending_reconcile, rec)
  return rec
end

---@param th table
---@param op_name string
---@param item_ids string[]
---@param listener_errs string[]|nil
---@param hooks? table
---@return boolean pending, string|nil persist_err, string[]|nil listener_errors
function M.persist_and_track(th, op_name, item_ids, listener_errs, hooks)
  local has_listener_errs = type(listener_errs) == "table" and #listener_errs > 0
  local rec = nil
  if has_listener_errs then
    rec = record_pending_reconcile(th, op_name, item_ids, nil, listener_errs)
  end

  local persist_err = nil
  if hooks and type(hooks.on_persist) == "function" then
    local ok_call, ok_save, save_err = pcall(hooks.on_persist, th.ws_id)
    if not ok_call then
      persist_err = tostring(ok_save)
    elseif ok_save == false then
      persist_err = tostring(save_err or "persist failed")
    end
  end

  if persist_err ~= nil then
    if rec then
      rec.persist_error = persist_err
    else
      rec = record_pending_reconcile(th, op_name, item_ids, persist_err, nil)
    end
  end

  if rec then
    emit_event(hooks, {
      type = "reconcile_pending",
      thread_id = th.id,
      record = vim.deepcopy(rec),
    })
    return true, persist_err, has_listener_errs and listener_errs or nil
  end
  return false, nil, nil
end

local function collect_active_by_lane(th, client_id)
  local out = { steering = {}, follow_up = {} }
  for _, lane in ipairs({ "steering", "follow_up" }) do
    for _, item in ipairs(th.queue[lane] or {}) do
      if thread_queue.is_active_for_client(item, client_id) then
        table.insert(out[lane], item)
      end
    end
  end
  return out
end

local function rejected_clear_result(err)
  return {
    ok = false,
    status = "rejected",
    error = err,
    message = err,
  }
end

local function summarize_consumed(rec_lanes)
  local out = {}
  for _, lane in ipairs({ "steering", "follow_up" }) do
    for _, item in ipairs(rec_lanes[lane].consumed) do
      table.insert(out, {
        id = item.id,
        delivery_id = item.delivery_id,
        lane = lane,
      })
    end
  end
  return out
end

local function classify_clear_queue_error(client, err)
  local msg = tostring(err or "unknown error")
  if agent.is_transport_error(msg) or not client or not client:is_alive() then
    return "unknown", msg
  end
  return "rejected", msg
end

---@param client table|nil
---@param opts? { timeout_ms?: integer, require_client?: boolean }
---@return PideClearQueueResult
function M.clear_remote_queue(client, opts)
  opts = opts or {}
  if not client or not client:is_alive() then
    if opts.require_client then
      local raw_err = "agent process is not running"
      return {
        ok = false,
        status = "unknown",
        error = raw_err,
        message = "remote clear_queue outcome unknown: " .. raw_err,
      }
    end
    return {
      ok = true,
      status = "cleared",
      removed = { steering = {}, follow_up = {} },
      has_evidence = true,
    }
  end
  local data, err = client:call_sync("clear_queue", opts.timeout_ms or DEFAULT_CLEAR_TIMEOUT_MS)
  if data then
    local removed = nil
    local has_evidence = false
    if
      type(data) == "table"
      and (type(data.steering) == "table" or type(data.followUp) == "table")
    then
      removed = {
        steering = type(data.steering) == "table" and data.steering or {},
        follow_up = type(data.followUp) == "table" and data.followUp or {},
      }
      has_evidence = true
    end
    return {
      ok = true,
      status = "cleared",
      removed = removed,
      has_evidence = has_evidence,
    }
  end
  local status, raw_err = classify_clear_queue_error(client, err)
  local message = status == "rejected" and ("remote clear_queue rejected: " .. raw_err)
    or ("remote clear_queue outcome unknown: " .. raw_err)
  return {
    ok = false,
    status = status,
    error = raw_err,
    message = message,
  }
end

local function begin_op(session, op_name)
  if session then
    if session.op_in_flight ~= nil then
      return false, "queue mutation already in progress: " .. tostring(session.op_in_flight)
    end
    session.op_in_flight = op_name
    session.active_op = {
      name = op_name,
      consumed_ids = {},
      queue_updates = {},
      pre_op_snapshot = session.last_queue_snapshot and vim.deepcopy(session.last_queue_snapshot)
        or nil,
    }
  end
  return true, nil
end

local function end_op(session)
  if session then
    session.op_in_flight = nil
    session.active_op = nil
  end
end

local function clear_or_fail(client, session, opts)
  local clear_res = M.clear_remote_queue(client, opts)
  if not clear_res.ok then
    if session then
      session.last_clear_status = clear_res.status
      session.last_clear_error = clear_res.error
    end
    end_op(session)
    return nil, clear_res
  end
  if session then
    session.last_clear_status = clear_res.status
    session.last_clear_error = nil
  end
  return clear_res, nil
end

local function encode_item_images(item)
  if type(item.attachments) ~= "table" or #item.attachments == 0 then
    return nil, nil
  end
  local images, err = thread_attachments.build_images_payload(item.attachments)
  if not images then
    return nil, err or "failed to encode image attachments"
  end
  return #images > 0 and images or nil, nil
end

local function send_lane_sync(client, lane, wire_text, images, timeout_ms)
  local method = lane == "steering" and "steer" or "follow_up"
  local done = false
  local out_ok, out_data, out_err = false, nil, "rpc timeout"
  local req_id, write_err = client[method](client, wire_text, images, function(ok, data, rpc_err)
    out_ok = ok
    out_data = data
    out_err = rpc_err
    done = true
  end)
  if not req_id then
    return false, nil, write_err or "rpc write failed"
  end
  local _, wait_reason = vim.wait(timeout_ms or DEFAULT_REPLAY_TIMEOUT_MS, function()
    return done or not client:is_alive()
  end, 5)
  if not done then
    if wait_reason == -2 then
      return false, nil, "rpc cancelled"
    end
    if not client:is_alive() then
      return false, nil, "agent process is not running"
    end
    return false, nil, "rpc timeout"
  end
  if not out_ok then
    return false, out_data, out_err or (lane .. " rejected")
  end
  return true, out_data, nil
end

local function build_excluded_system_ids(th, rt, replay_id_set)
  local excluded = {}
  for _, id in ipairs(rt and rt.in_flight_system_ids or {}) do
    if type(id) == "string" and id ~= "" then
      excluded[id] = true
    end
  end
  for _, lane in ipairs({ "steering", "follow_up" }) do
    for _, item in ipairs(th.queue[lane] or {}) do
      if not thread_queue.is_historical(item) and not replay_id_set[item.id] then
        for _, sid in ipairs(item.folded_system_ids or {}) do
          if type(sid) == "string" and sid ~= "" then
            excluded[sid] = true
          end
        end
      end
    end
  end
  return excluded
end

local function record_failed_replay_item(
  th,
  session,
  lane,
  item,
  reason,
  is_new,
  report,
  failed_items,
  listener_errs,
  hooks,
  fail_opts
)
  fail_opts = fail_opts or {}
  local outcome = is_new and "rejected" or "replay_failed"
  thread_queue.remove_item(th, lane, item.id)
  item.folded_system_ids = nil
  item.error = reason
  sync_record(session, item, outcome, reason)
  if not is_new then
    table.insert(failed_items, item)
  end
  table.insert(report.failed, {
    id = item.id,
    delivery_id = item.delivery_id,
    lane = lane,
    reason = reason,
  })
  if fail_opts.notify_attachment and not is_new then
    util.notify(
      "Queued prompt rolled back (attachment unavailable): " .. tostring(reason),
      vim.log.levels.WARN
    )
  end
  if is_new or fail_opts.emit_rejected then
    emit_event(hooks, {
      type = "prompt_rejected",
      thread_id = th.id,
      delivery_id = item.delivery_id,
      lane = lane,
      error = reason,
    })
  end
  append_errors(
    listener_errs,
    M.emit_delivery_outcome(th, item, lane, outcome, { reason = reason }, hooks)
  )
end

local function replay_single_item(
  th,
  rt,
  client,
  session,
  lane,
  item,
  excluded,
  report,
  failed_items,
  listener_errs,
  hooks,
  opts
)
  if not thread_queue.is_active_for_client(item, client.id) then
    return
  end
  local is_new = opts.new_item_id ~= nil and item.id == opts.new_item_id
  local images, img_err = encode_item_images(item)
  if img_err then
    record_failed_replay_item(
      th,
      session,
      lane,
      item,
      img_err,
      is_new,
      report,
      failed_items,
      listener_errs,
      hooks,
      { notify_attachment = true }
    )
    return
  end

  local built = thread_queue.build_outbound_payload(th, item.text, {
    excluded_system_ids = excluded,
    frozen_snapshot = item.frozen_snapshot,
  })
  local ok_send, data, rpc_err =
    send_lane_sync(client, lane, built.wire_text, images, opts.replay_timeout_ms)
  if ok_send then
    local disp = agent.prompt_disposition(data)
    if disp == "handled" then
      thread_queue.remove_item(th, lane, item.id)
      item.folded_system_ids = nil
      item.accepted = true
      item.disposition = "handled"
      sync_record(session, item, "handled", nil)
      table.insert(report.handled, {
        id = item.id,
        delivery_id = item.delivery_id,
        lane = lane,
        disposition = "handled",
      })
      emit_event(hooks, {
        type = "prompt_accepted",
        thread_id = th.id,
        delivery_id = item.delivery_id,
        lane = lane,
        disposition = "handled",
      })
      append_errors(
        listener_errs,
        M.emit_delivery_outcome(th, item, lane, "handled", { disposition = "handled" }, hooks)
      )
      return
    end

    item.wire_text = built.wire_text
    item.folded_system_ids = built.folded_system_ids
    item.accepted = true
    item.disposition = disp or "queued"
    item.unknown_reason = nil
    item.error = nil
    if built.folded_system_ids then
      for _, sid in ipairs(built.folded_system_ids) do
        excluded[sid] = true
      end
    end
    sync_record(session, item, "queued", nil)
    table.insert(report.confirmed, {
      id = item.id,
      delivery_id = item.delivery_id,
      lane = lane,
      disposition = item.disposition,
    })
    if is_new then
      if disp == "started" or disp == "queued" then
        rt.client_expects_settled = true
        if rt.tracker then
          rt.tracker:mark_expects_agent_settled()
        end
      end
      emit_event(hooks, {
        type = "prompt_accepted",
        thread_id = th.id,
        delivery_id = item.delivery_id,
        lane = lane,
        disposition = item.disposition,
      })
    end
    append_errors(
      listener_errs,
      M.emit_delivery_outcome(
        th,
        item,
        lane,
        is_new and "accepted" or "replay_confirmed",
        { disposition = item.disposition },
        hooks
      )
    )
    return
  end

  local raw_err = tostring(rpc_err or (lane .. " replay failed"))
  local is_unknown = agent.is_transport_error(raw_err) or not client:is_alive()
  if is_unknown then
    item.wire_text = built.wire_text
    item.folded_system_ids = built.folded_system_ids
    item.accepted = false
    item.unknown_reason = raw_err
    if built.folded_system_ids then
      for _, sid in ipairs(built.folded_system_ids) do
        excluded[sid] = true
      end
    end
    sync_record(session, item, "unknown", raw_err)
    table.insert(report.unknown, {
      id = item.id,
      delivery_id = item.delivery_id,
      lane = lane,
      reason = raw_err,
    })
    append_errors(
      listener_errs,
      M.emit_delivery_outcome(th, item, lane, "unknown", { reason = raw_err }, hooks)
    )
    return
  end

  record_failed_replay_item(
    th,
    session,
    lane,
    item,
    raw_err,
    is_new,
    report,
    failed_items,
    listener_errs,
    hooks,
    { emit_rejected = true }
  )
end

---@param th table
---@param rt table|nil
---@param replay_by_lane { steering: table[], follow_up: table[] }
---@param hooks table
---@param opts? table
---@return table report, string[] listener_errs
local function replay_confirmed_items(th, rt, replay_by_lane, hooks, opts)
  opts = opts or {}
  local report = {
    confirmed = {},
    handled = {},
    failed = {},
    unknown = {},
    failed_items = {},
  }
  local listener_errs = {}

  local client = rt and rt.client or nil
  local client_id = client and client.id or nil
  local filtered_by_lane = { steering = {}, follow_up = {} }
  local replay_id_set = {}
  local total_to_replay = 0
  for _, lane in ipairs({ "steering", "follow_up" }) do
    for _, item in ipairs(replay_by_lane[lane] or {}) do
      if thread_queue.is_active_for_client(item, client_id) then
        table.insert(filtered_by_lane[lane], item)
        replay_id_set[item.id] = true
        total_to_replay = total_to_replay + 1
      end
    end
  end
  if total_to_replay == 0 then
    return report, listener_errs
  end

  local session = get_session(th, rt)
  local can_replay = not opts.rollback_only
    and rt ~= nil
    and (th.status == "running" or th.status == "needs_input")
    and rt.pi_streaming == true
    and client ~= nil
    and client:is_alive()

  local failed_items = {}
  if not can_replay then
    local reason = opts.rollback_reason
      or (
        (not client or not client:is_alive()) and "agent process is not running"
        or "client is no longer streaming"
      )
    for _, lane in ipairs({ "steering", "follow_up" }) do
      for _, item in ipairs(filtered_by_lane[lane]) do
        local is_new = opts.new_item_id ~= nil and item.id == opts.new_item_id
        record_failed_replay_item(
          th,
          session,
          lane,
          item,
          reason,
          is_new,
          report,
          failed_items,
          listener_errs,
          hooks
        )
      end
    end
  else
    local excluded = build_excluded_system_ids(th, rt, replay_id_set)
    for _, lane in ipairs({ "steering", "follow_up" }) do
      for _, item in ipairs(filtered_by_lane[lane]) do
        replay_single_item(
          th,
          rt,
          client,
          session,
          lane,
          item,
          excluded,
          report,
          failed_items,
          listener_errs,
          hooks,
          opts
        )
      end
    end
  end

  if #failed_items > 0 then
    local rb = thread_queue.rollback_items(th, failed_items, {
      refill_draft = true,
      rollback_business = true,
      emit_rollback = hooks and hooks.on_comment_rollback,
    })
    if rb.listener_error then
      table.insert(listener_errs, rb.listener_error)
    end
    report.failed_items = failed_items
  end

  return report, listener_errs
end

local function mark_unconfirmed_entries_unknown(th, session, rec_lanes, skip_id, report, hooks)
  local listener_errs = {}
  for _, lane in ipairs({ "steering", "follow_up" }) do
    local lane_rec = rec_lanes[lane]
    for _, list in ipairs({ lane_rec.unknown, lane_rec.not_removed }) do
      for _, entry in ipairs(list) do
        local item = entry.item
        if item.id ~= skip_id then
          item.unknown_reason = entry.reason
          sync_record(session, item, "unknown", entry.reason)
          table.insert(report.unknown, {
            id = item.id,
            delivery_id = item.delivery_id,
            lane = lane,
            reason = entry.reason,
          })
          append_errors(
            listener_errs,
            M.emit_delivery_outcome(th, item, lane, "unknown", { reason = entry.reason }, hooks)
          )
        end
      end
    end
  end
  return listener_errs
end

---@param th table
---@param client table
---@param hooks? table
function M.attach_client(th, client, hooks)
  if not th or not client then
    return
  end
  local prev_id = active_client_by_thread[th.id]
  if prev_id and prev_id ~= client.id then
    local prev = sessions_by_client[prev_id]
    if prev and not prev.terminated then
      M.terminate_client(th, prev.client, "client_switched", hooks)
    end
  end
  -- Never mount historical or prior-process items onto a new client connection.
  local marked = thread_queue.mark_items_historical(th, {
    exclude_client_id = client.id,
    phase = "terminated",
    reason = "client_switched",
  })
  local listener_errs = {}
  local marked_ids = {}
  for _, item in ipairs(marked) do
    table.insert(marked_ids, item.id)
    append_errors(
      listener_errs,
      M.emit_delivery_outcome(
        th,
        item,
        item.lane,
        "terminated",
        { reason = "client_switched" },
        hooks
      )
    )
  end
  if #listener_errs > 0 then
    M.persist_and_track(th, "client_switched", marked_ids, listener_errs, hooks)
  end
  active_client_by_thread[th.id] = client.id
  ensure_session(th, client)
end

---@param th table
---@param client table|nil
---@param reason? string
---@param hooks? table
function M.terminate_client(th, client, reason, hooks)
  if not th or not client or type(client.id) ~= "string" then
    return
  end
  local s = sessions_by_client[client.id]
  if s and s.terminated then
    return
  end
  local term_reason = reason or "client_exited"
  if s then
    s.terminated = true
  end
  local marked = thread_queue.mark_items_historical(th, {
    client_id = client.id,
    phase = "terminated",
    reason = term_reason,
  })
  local listener_errs = {}
  local marked_ids = {}
  for _, item in ipairs(marked) do
    table.insert(marked_ids, item.id)
    if s then
      sync_record(s, item, item.phase, item.unknown_reason or term_reason)
    end
    append_errors(
      listener_errs,
      M.emit_delivery_outcome(th, item, item.lane, "terminated", { reason = term_reason }, hooks)
    )
  end
  if #listener_errs > 0 then
    M.persist_and_track(th, "client_terminated", marked_ids, listener_errs, hooks)
  end
  if active_client_by_thread[th.id] == client.id then
    active_client_by_thread[th.id] = nil
  end
end

---@param th table
---@param rt table|nil
---@param ev table
function M.observe_queue_update(th, rt, ev)
  local session = get_session(th, rt)
  if not session or type(ev) ~= "table" then
    return
  end
  local snap = {
    steering = type(ev.steering) == "table" and vim.deepcopy(ev.steering) or {},
    followUp = type(ev.followUp) == "table" and vim.deepcopy(ev.followUp) or {},
  }
  session.last_queue_snapshot = snap
  if session.active_op then
    table.insert(session.active_op.queue_updates, snap)
  end
end

--- Observe user `message_end` and advance system delivery only on actual consumption.
---@param th table
---@param rt table
---@param text string
---@param hooks? table
---@return { kind: "prompt"|"queued"|"unmatched", item?: table, confirmed_system: integer }
function M.observe_user_message(th, rt, text, hooks)
  if rt.in_flight_prompt_text ~= nil and rt.in_flight_prompt_text == text then
    local folded_ids = rt.in_flight_system_ids
    local prompt_meta = rt.in_flight_prompt_meta
    rt.in_flight_prompt_text = nil
    rt.in_flight_system_ids = nil
    rt.in_flight_prompt_meta = nil
    local confirmed = system_delivery.confirm_delivered(th, folded_ids)
    local listener_errs = M.emit_delivery_outcome(th, nil, "prompt", "consumed", {
      client_id = rt.client and rt.client.id or nil,
      delivery_id = prompt_meta and prompt_meta.delivery_id or nil,
      dedupe_key = prompt_meta and prompt_meta.dedupe_key or nil,
      refs = prompt_meta and prompt_meta.refs or nil,
      comment_ids = prompt_meta and prompt_meta.comment_ids or nil,
      comment_dispatches = prompt_meta and prompt_meta.comment_dispatches or nil,
      metadata = prompt_meta and prompt_meta.metadata or nil,
    }, hooks)
    if confirmed > 0 or #listener_errs > 0 then
      local ids = prompt_meta and prompt_meta.delivery_id and { prompt_meta.delivery_id } or {}
      M.persist_and_track(th, "prompt_consumed", ids, listener_errs, hooks)
    end
    return {
      kind = "prompt",
      delivery_id = prompt_meta and prompt_meta.delivery_id or nil,
      confirmed_system = confirmed,
    }
  end

  local client_id = rt.client and rt.client.id or nil
  local consumed = thread_queue.pop_matching(th, text, { client_id = client_id })
  if not consumed then
    return { kind = "unmatched", confirmed_system = 0 }
  end

  local session = get_session(th, rt)
  if session then
    session.mutation_epoch = session.mutation_epoch + 1
    sync_record(session, consumed, "consumed", nil)
    if session.active_op then
      session.active_op.consumed_ids[consumed.id] = consumed
    end
  else
    consumed.phase = "consumed"
  end

  local confirmed = 0
  if consumed.wire_text == text then
    confirmed = system_delivery.confirm_delivered(th, consumed.folded_system_ids)
  end

  local listener_errs = M.emit_delivery_outcome(th, consumed, consumed.lane, "consumed", {}, hooks)
  M.persist_and_track(th, "queue_consumed", { consumed.id }, listener_errs, hooks)
  return { kind = "queued", item = consumed, confirmed_system = confirmed }
end

---@param th table
---@param rt table
---@param lane "steering"|"follow_up"
---@param payload table
---@param opts? table
---@param hooks table
---@return table|nil, string|nil
function M.send_queued(th, rt, lane, payload, opts, hooks)
  opts = opts or {}
  local client = rt and rt.client or nil
  local session = get_session(th, rt)

  local images, prep_err = thread_attachments.prepare_send(payload.attachments, rt.model_input)
  if prep_err then
    return nil, prep_err
  end

  local ok_lock, lock_err = begin_op(session, "send")
  if not ok_lock then
    return nil, lock_err
  end

  local should_resync = lane == "steering"
    and not system_delivery.is_slash_command(payload.text)
    and thread_queue.lane_has_folded_system(th, "follow_up")
    and client ~= nil
    and client:is_alive()

  local resync_removed = nil
  if should_resync then
    local pre_active = collect_active_by_lane(th, client.id)
    local ok_disambig = queue_reconcile.check_preflight_ambiguity(pre_active, nil, nil)
    if not ok_disambig then
      -- Cannot clear-and-replay ambiguous follow_up items; send steer without resync.
      should_resync = false
    else
      local clear_res, clear_err = clear_or_fail(client, session, {
        require_client = true,
        timeout_ms = opts.timeout_ms,
      })
      if not clear_res then
        return nil, clear_err.message
      end
      resync_removed = queue_reconcile.reconcile_both_lanes(
        pre_active,
        session and session.active_op and session.active_op.consumed_ids or {},
        clear_res
      )
    end
  end

  local excluded = not should_resync
      and thread_queue.collect_mounted_system_ids(th, rt.in_flight_system_ids)
    or nil
  local delivery_id = util.non_empty(payload.delivery_id) or ("d-" .. util.unique_token())
  local order = 0
  if session then
    session.order_seq = session.order_seq + 1
    order = session.order_seq
    session.mutation_epoch = session.mutation_epoch + 1
  end

  local item = thread_queue.enqueue(th, lane, payload, {
    delivery_id = delivery_id,
    client_id = client and client.id or nil,
    order = order,
    phase = "submitting",
    excluded_system_ids = excluded,
    skip_system_fold = should_resync,
  })
  if session then
    session.records[item.id] = build_record(item, session.client_id, order)
  end

  local accepted_fired = false
  local function fire_accepted()
    if accepted_fired then
      return
    end
    accepted_fired = true
    if type(opts.on_accepted) == "function" then
      pcall(opts.on_accepted)
    end
  end

  if should_resync and resync_removed then
    local replay_by_lane = {
      steering = {},
      follow_up = {},
    }
    for _, kept in ipairs(resync_removed.steering.confirmed_removed) do
      table.insert(replay_by_lane.steering, kept)
    end
    table.insert(replay_by_lane.steering, item)
    for _, kept in ipairs(resync_removed.follow_up.confirmed_removed) do
      table.insert(replay_by_lane.follow_up, kept)
    end

    local report, listener_errs = replay_confirmed_items(th, rt, replay_by_lane, hooks, {
      replay_timeout_ms = opts.timeout_ms,
      new_item_id = item.id,
    })
    append_errors(
      listener_errs,
      mark_unconfirmed_entries_unknown(th, session, resync_removed, nil, report, hooks)
    )
    end_op(session)

    if item.phase == "queued" or item.phase == "handled" then
      fire_accepted()
    end

    local pending_rec, persist_err, l_errs =
      M.persist_and_track(th, "send_resync", { item.id }, listener_errs, hooks)
    emit_event(hooks, { type = "queue_changed", thread_id = th.id })

    if item.phase == "rejected" or item.phase == "replay_failed" then
      return nil, item.error or (lane .. " rejected")
    end
    if item.phase == "handled" then
      return {
        queued = false,
        lane = lane,
        item = item,
        delivery_id = delivery_id,
        submitted = true,
        accepted = true,
        status = "handled",
        disposition = "handled",
        frozen_snapshot = item.frozen_snapshot,
        context_summary = item.context_summary,
        reconciliation = report,
        pending_reconcile = pending_rec or nil,
        persist_error = persist_err,
        listener_errors = l_errs,
      },
        nil
    end
    local is_unknown = item.phase == "unknown"
    return {
      queued = true,
      lane = lane,
      item = item,
      delivery_id = delivery_id,
      submitted = true,
      accepted = not is_unknown,
      status = is_unknown and "unknown" or "queued",
      disposition = item.disposition or (not is_unknown and "queued" or nil),
      reason = is_unknown and item.unknown_reason or nil,
      frozen_snapshot = item.frozen_snapshot,
      context_summary = item.context_summary,
      reconciliation = report,
      pending_reconcile = pending_rec or nil,
      persist_error = persist_err,
      listener_errors = l_errs,
    },
      nil
  end

  local q_delivery = {
    state = "submitted",
    disposition = nil,
    error = nil,
    returned = false,
    pending_reconcile = nil,
    persist_error = nil,
    listener_errors = nil,
  }
  local listener_errs = {}

  if client and client:is_alive() then
    local send_client = client
    local send_gen = rt.run_gen
    local wire = item.wire_text or item.text
    local send_fn = lane == "steering" and send_client.steer or send_client.follow_up
    local req_id, write_err = send_fn(send_client, wire, images, function(ok, data, rpc_err)
      if rt.client ~= send_client or rt.run_gen ~= send_gen then
        return
      end
      if not ok then
        q_delivery.state = "rejected"
        q_delivery.error = rpc_err or (lane .. " rejected")
        local removed = thread_queue.remove_item(th, lane, item.id)
        item.error = q_delivery.error
        sync_record(session, item, "rejected", q_delivery.error)
        local cb_errs = {}
        if
          removed
          and q_delivery.returned
          and type(removed.comment_dispatches) == "table"
          and #removed.comment_dispatches > 0
          and hooks
          and type(hooks.on_comment_rollback) == "function"
        then
          local ok_rb, rb_err = pcall(hooks.on_comment_rollback, th, removed.comment_dispatches)
          if not ok_rb then
            table.insert(cb_errs, tostring(rb_err))
          elseif type(rb_err) == "table" and #rb_err > 0 then
            append_errors(cb_errs, rb_err)
          end
        end
        emit_event(hooks, {
          type = "prompt_rejected",
          thread_id = th.id,
          delivery_id = delivery_id,
          lane = lane,
          error = q_delivery.error,
        })
        append_errors(
          cb_errs,
          M.emit_delivery_outcome(th, item, lane, "rejected", { reason = q_delivery.error }, hooks)
        )
        if removed or #cb_errs > 0 then
          M.persist_and_track(th, "send_rejected", { item.id }, cb_errs, hooks)
        end
        if removed then
          emit_event(hooks, { type = "queue_changed", thread_id = th.id })
        end
        return
      end

      local disp = agent.prompt_disposition(data)
      q_delivery.disposition = disp or "queued"
      if disp == "handled" then
        q_delivery.state = "handled"
        item.accepted = true
        item.disposition = "handled"
        item.folded_system_ids = nil
        sync_record(session, item, "handled", nil)
        local removed = thread_queue.remove_item(th, lane, item.id)
        fire_accepted()
        emit_event(hooks, {
          type = "prompt_accepted",
          thread_id = th.id,
          delivery_id = delivery_id,
          lane = lane,
          disposition = "handled",
        })
        local cb_errs =
          M.emit_delivery_outcome(th, item, lane, "handled", { disposition = "handled" }, hooks)
        if removed or #cb_errs > 0 then
          local p_rec, p_err, l_errs =
            M.persist_and_track(th, "send_handled", { item.id }, cb_errs, hooks)
          q_delivery.pending_reconcile = p_rec or nil
          q_delivery.persist_error = p_err
          q_delivery.listener_errors = l_errs
        end
        if removed then
          emit_event(hooks, { type = "queue_changed", thread_id = th.id })
        end
        return
      end

      q_delivery.state = "accepted"
      item.accepted = true
      item.disposition = q_delivery.disposition
      sync_record(session, item, "queued", nil)
      fire_accepted()
      if disp == "started" or disp == "queued" then
        rt.client_expects_settled = true
        if rt.tracker then
          rt.tracker:mark_expects_agent_settled()
        end
      end
      emit_event(hooks, {
        type = "prompt_accepted",
        thread_id = th.id,
        delivery_id = delivery_id,
        lane = lane,
        disposition = q_delivery.disposition,
      })
      local cb_errs = M.emit_delivery_outcome(
        th,
        item,
        lane,
        "accepted",
        { disposition = q_delivery.disposition },
        hooks
      )
      if q_delivery.returned then
        if #cb_errs > 0 then
          M.persist_and_track(th, "send_accepted", { item.id }, cb_errs, hooks)
        end
      else
        append_errors(listener_errs, cb_errs)
      end
    end)

    if not req_id then
      thread_queue.remove_item(th, lane, item.id)
      sync_record(session, item, "rejected", write_err)
      end_op(session)
      return nil, write_err
    end

    local ack_ms = tonumber(opts.ack_timeout_ms) or DEFAULT_ACK_TIMEOUT_MS
    if ack_ms > 0 and q_delivery.state == "submitted" then
      vim.wait(ack_ms, function()
        return q_delivery.state ~= "submitted" or rt.run_gen ~= send_gen or rt.client ~= send_client
      end, 5)
    end
  else
    sync_record(session, item, "queued", nil)
    fire_accepted()
  end

  q_delivery.returned = true
  end_op(session)

  if q_delivery.state == "rejected" then
    return nil, q_delivery.error
  end
  if q_delivery.state == "handled" then
    return {
      queued = false,
      lane = lane,
      item = item,
      delivery_id = delivery_id,
      submitted = true,
      accepted = true,
      status = "handled",
      disposition = "handled",
      frozen_snapshot = item.frozen_snapshot,
      context_summary = item.context_summary,
      pending_reconcile = q_delivery.pending_reconcile,
      persist_error = q_delivery.persist_error,
      listener_errors = q_delivery.listener_errors,
    },
      nil
  end

  local pending_rec, persist_err, l_errs =
    M.persist_and_track(th, "send", { item.id }, listener_errs, hooks)
  emit_event(hooks, { type = "queue_changed", thread_id = th.id })
  local accepted = q_delivery.state == "accepted"
  return {
    queued = true,
    lane = lane,
    item = item,
    delivery_id = delivery_id,
    submitted = true,
    accepted = accepted,
    status = accepted and "queued" or "submitted",
    disposition = q_delivery.disposition,
    frozen_snapshot = item.frozen_snapshot,
    context_summary = item.context_summary,
    pending_reconcile = pending_rec or nil,
    persist_error = persist_err,
    listener_errors = l_errs,
  },
    nil
end

local function settle_dropped_not_removed(
  snapshot_by_lane,
  consumed_ids,
  clear_res,
  op_updates,
  pre_op_snapshot,
  rec_lanes,
  only_lane,
  only_id
)
  local waiting_ids = {}
  local lanes = only_lane and { only_lane } or { "steering", "follow_up" }
  for _, l in ipairs(lanes) do
    for _, entry in ipairs(rec_lanes[l].not_removed or {}) do
      local item = entry.item
      if
        item
        and (only_id == nil or item.id == only_id)
        and queue_reconcile.was_dropped_before_clear(
          op_updates,
          l,
          item.wire_text or item.text,
          pre_op_snapshot
        )
      then
        table.insert(waiting_ids, item.id)
      end
    end
  end
  if #waiting_ids == 0 then
    return rec_lanes
  end
  vim.wait(CONSUMPTION_SETTLE_WAIT_MS, function()
    for _, id in ipairs(waiting_ids) do
      if consumed_ids[id] == nil then
        return false
      end
    end
    return true
  end, 5)
  local any_consumed = false
  for _, id in ipairs(waiting_ids) do
    if consumed_ids[id] ~= nil then
      any_consumed = true
      break
    end
  end
  if any_consumed then
    return queue_reconcile.reconcile_both_lanes(snapshot_by_lane, consumed_ids, clear_res)
  end
  return rec_lanes
end

local function collect_remaining_active(th, client_id)
  local ids = {}
  local items = {}
  for _, lane in ipairs({ "steering", "follow_up" }) do
    for _, item in ipairs(th.queue[lane] or {}) do
      if thread_queue.is_active_for_client(item, client_id) then
        table.insert(ids, item.id)
        table.insert(items, {
          id = item.id,
          delivery_id = item.delivery_id,
          lane = lane,
          phase = item.phase,
          reason = item.unknown_reason or item.error,
        })
      end
    end
  end
  return ids, items
end

local function find_report_entry(list, item_id)
  for _, entry in ipairs(list or {}) do
    if entry.id == item_id then
      return entry
    end
  end
  return nil
end

local function reconcile_single_target_clear(
  th,
  rt,
  session,
  lane,
  target,
  snapshot_by_lane,
  opts,
  hooks,
  op_name
)
  local client = rt and rt.client or nil
  local target_id = target.id
  local active_stream = (th.status == "running" or th.status == "needs_input") and rt.pi_streaming
  local active_op = session and session.active_op or nil
  local consumed_ids = active_op and active_op.consumed_ids or {}
  local op_updates = active_op and active_op.queue_updates or {}
  local pre_op_snapshot = active_op and active_op.pre_op_snapshot or nil

  local clear_res, clear_err = clear_or_fail(client, session, {
    require_client = active_stream,
    timeout_ms = opts.timeout_ms,
  })
  if not clear_res then
    return nil, clear_err.message
  end

  local rec_lanes = queue_reconcile.reconcile_both_lanes(snapshot_by_lane, consumed_ids, clear_res)
  rec_lanes = settle_dropped_not_removed(
    snapshot_by_lane,
    consumed_ids,
    clear_res,
    op_updates,
    pre_op_snapshot,
    rec_lanes,
    lane,
    target_id
  )
  local target_entry = rec_lanes[lane].by_id[target_id]

  local replay_by_lane = { steering = {}, follow_up = {} }
  for _, l in ipairs({ "steering", "follow_up" }) do
    for _, item in ipairs(rec_lanes[l].confirmed_removed) do
      if item.id ~= target_id then
        table.insert(replay_by_lane[l], item)
      end
    end
  end

  local consumed_list = summarize_consumed(rec_lanes)

  if not target_entry or target_entry.status == "consumed" then
    local report, listener_errs = replay_confirmed_items(th, rt, replay_by_lane, hooks, opts)
    report.consumed = consumed_list
    append_errors(
      listener_errs,
      mark_unconfirmed_entries_unknown(th, session, rec_lanes, target_id, report, hooks)
    )
    end_op(session)
    M.persist_and_track(th, op_name .. "_consumed", { target_id }, listener_errs, hooks)
    emit_event(hooks, { type = "queue_changed", thread_id = th.id })
    return nil, "queue item already consumed: " .. tostring(target_id), { reconciliation = report }
  end

  if target_entry.status ~= "confirmed_removed" then
    local reason = target_entry.reason or "target not confirmed removed by clear_queue"
    target.unknown_reason = reason
    sync_record(session, target, "unknown", reason)
    local report, listener_errs = replay_confirmed_items(th, rt, replay_by_lane, hooks, opts)
    report.consumed = consumed_list
    table.insert(report.unknown, {
      id = target.id,
      delivery_id = target.delivery_id,
      lane = lane,
      reason = reason,
    })
    append_errors(
      listener_errs,
      M.emit_delivery_outcome(th, target, lane, "unknown", { reason = reason }, hooks)
    )
    append_errors(
      listener_errs,
      mark_unconfirmed_entries_unknown(th, session, rec_lanes, target_id, report, hooks)
    )
    end_op(session)
    M.persist_and_track(th, op_name .. "_unknown", { target_id }, listener_errs, hooks)
    emit_event(hooks, { type = "queue_changed", thread_id = th.id })
    return nil, op_name .. " outcome unknown: " .. reason, { reconciliation = report }
  end

  return {
    rec_lanes = rec_lanes,
    replay_by_lane = replay_by_lane,
    consumed_list = consumed_list,
  },
    nil
end

local function reconcile_and_drain_active(th, rt, session, snapshot_by_lane, opts, hooks)
  local client = rt and rt.client or nil
  local client_id = client and client.id or nil
  local active_op = session and session.active_op or nil
  local consumed_ids = active_op and active_op.consumed_ids or {}
  local op_updates = active_op and active_op.queue_updates or {}
  local pre_op_snapshot = active_op and active_op.pre_op_snapshot or nil
  local needs_remote_clear = opts.require_client == true or (client ~= nil and client:is_alive())

  local confirmed_ids = {}
  local report = {
    confirmed = {},
    handled = {},
    failed = {},
    unknown = {},
    consumed = {},
  }
  local listener_errs = {}

  if needs_remote_clear then
    local clear_res, clear_err = clear_or_fail(client, session, {
      require_client = opts.require_client == true,
      timeout_ms = opts.timeout_ms,
    })
    if not clear_res then
      return nil, clear_err
    end

    local rec_lanes =
      queue_reconcile.reconcile_both_lanes(snapshot_by_lane, consumed_ids, clear_res)
    rec_lanes = settle_dropped_not_removed(
      snapshot_by_lane,
      consumed_ids,
      clear_res,
      op_updates,
      pre_op_snapshot,
      rec_lanes,
      nil,
      nil
    )
    for _, lane in ipairs({ "steering", "follow_up" }) do
      for _, item in ipairs(rec_lanes[lane].confirmed_removed) do
        confirmed_ids[item.id] = true
        table.insert(report.confirmed, {
          id = item.id,
          delivery_id = item.delivery_id,
          lane = lane,
        })
      end
    end
    report.consumed = summarize_consumed(rec_lanes)
    append_errors(
      listener_errs,
      mark_unconfirmed_entries_unknown(th, session, rec_lanes, nil, report, hooks)
    )
  else
    for _, lane in ipairs({ "steering", "follow_up" }) do
      for _, item in ipairs(snapshot_by_lane[lane]) do
        if item.phase == "unknown" then
          local reason = util.non_empty(item.unknown_reason) or "item delivery state is unknown"
          table.insert(report.unknown, {
            id = item.id,
            delivery_id = item.delivery_id,
            lane = lane,
            reason = reason,
          })
        else
          confirmed_ids[item.id] = true
          table.insert(report.confirmed, {
            id = item.id,
            delivery_id = item.delivery_id,
            lane = lane,
          })
        end
      end
    end
  end

  local drained = thread_queue.drain_user_queues(th, {
    item_ids = confirmed_ids,
    client_id = client_id,
  })
  if session and #drained > 0 then
    session.mutation_epoch = session.mutation_epoch + 1
  end
  for _, item in ipairs(drained) do
    sync_record(session, item, "drained", nil)
  end
  end_op(session)

  local rolled = thread_queue.rollback_items(th, drained, {
    refill_draft = opts.refill_draft,
    rollback_business = opts.rollback_business,
    emit_rollback = hooks and hooks.on_comment_rollback,
  })
  if rolled.listener_error then
    table.insert(listener_errs, rolled.listener_error)
  end
  local drained_ids = {}
  for _, item in ipairs(drained) do
    table.insert(drained_ids, item.id)
    append_errors(listener_errs, M.emit_delivery_outcome(th, item, item.lane, "drained", {}, hooks))
  end

  local pending_rec, persist_err, l_errs = false, nil, nil
  if #drained > 0 or #report.unknown > 0 or #listener_errs > 0 then
    pending_rec, persist_err, l_errs =
      M.persist_and_track(th, opts.op_name or "drain", drained_ids, listener_errs, hooks)
  end
  if #drained > 0 or #report.unknown > 0 then
    emit_event(hooks, { type = "queue_changed", thread_id = th.id })
  end

  return {
    drained = drained,
    drained_ids = drained_ids,
    rolled = rolled,
    report = report,
    pending_reconcile = pending_rec or nil,
    persist_error = persist_err,
    listener_errors = l_errs,
  },
    nil
end

local function withdraw_or_remove(th, rt, lane, index_or_id, opts, hooks, mode)
  opts = opts or {}
  local is_remove = mode == "remove"
  local op_name = is_remove and "remove" or "withdraw"
  local refill_draft
  local rollback_business
  if is_remove then
    refill_draft = false
    rollback_business = true
  else
    refill_draft = opts.refill_draft
    rollback_business = opts.rollback_business
  end
  local outcome_opts = is_remove and { reason = "removed" } or {}
  local ok_status = is_remove and "removed" or "withdrawn"

  local client = rt and rt.client or nil
  local client_id = client and client.id or nil
  local session = get_session(th, rt)

  -- Resolve numeric row indices to stable IDs before any yielding RPC.
  local target, _, find_err = thread_queue.find_item(th, lane, index_or_id, {
    active_only = true,
    client_id = client_id,
    action = op_name,
  })
  if not target then
    return nil, find_err
  end
  local target_id = target.id

  local active_stream = (th.status == "running" or th.status == "needs_input") and rt.pi_streaming
  local needs_remote_clear = active_stream or (client ~= nil and client:is_alive())

  local snapshot_by_lane = collect_active_by_lane(th, client_id)
  if needs_remote_clear then
    local ok_disambig, ambig_err =
      queue_reconcile.check_preflight_ambiguity(snapshot_by_lane, lane, target_id)
    if not ok_disambig then
      return nil, ambig_err
    end
  elseif target.phase == "unknown" then
    local reason = util.non_empty(target.unknown_reason) or "item delivery state is unknown"
    return nil, op_name .. " outcome unknown: " .. reason
  end

  local ok_lock, lock_err = begin_op(session, op_name)
  if not ok_lock then
    return nil, lock_err
  end

  if not needs_remote_clear then
    local removed, rem_err = thread_queue.remove_item(th, lane, target_id, {
      active_only = true,
      client_id = client_id,
      action = op_name,
    })
    end_op(session)
    if not removed then
      return nil, rem_err
    end
    sync_record(session, removed, "withdrawn", outcome_opts.reason)
    local rolled = thread_queue.rollback_items(th, { removed }, {
      refill_draft = refill_draft,
      rollback_business = rollback_business,
      emit_rollback = hooks and hooks.on_comment_rollback,
    })
    local listener_errs = {}
    if rolled.listener_error then
      table.insert(listener_errs, rolled.listener_error)
    end
    append_errors(
      listener_errs,
      M.emit_delivery_outcome(th, removed, lane, "withdrawn", outcome_opts, hooks)
    )
    local pending_rec, persist_err, l_errs =
      M.persist_and_track(th, op_name, { target_id }, listener_errs, hooks)
    rolled.item = removed
    rolled.id = removed.id
    rolled.delivery_id = removed.delivery_id
    rolled.lane = lane
    rolled.status = ok_status
    rolled.pending_reconcile = pending_rec or nil
    rolled.persist_error = persist_err
    rolled.listener_errors = l_errs
    emit_event(hooks, { type = "queue_changed", thread_id = th.id })
    return rolled, nil
  end

  local cleared, clear_err, clear_detail = reconcile_single_target_clear(
    th,
    rt,
    session,
    lane,
    target,
    snapshot_by_lane,
    opts,
    hooks,
    op_name
  )
  if not cleared then
    return nil, clear_err, clear_detail
  end
  local rec_lanes = cleared.rec_lanes
  local replay_by_lane = cleared.replay_by_lane
  local consumed_list = cleared.consumed_list

  local removed, rem_err = thread_queue.remove_item(th, lane, target_id, {
    active_only = true,
    client_id = client_id,
    action = op_name,
  })
  if not removed then
    local report, listener_errs = replay_confirmed_items(th, rt, replay_by_lane, hooks, opts)
    report.consumed = consumed_list
    end_op(session)
    M.persist_and_track(th, op_name .. "_missing", { target_id }, listener_errs, hooks)
    emit_event(hooks, { type = "queue_changed", thread_id = th.id })
    return nil, rem_err, { reconciliation = report }
  end

  if session then
    session.mutation_epoch = session.mutation_epoch + 1
  end
  sync_record(session, removed, "withdrawn", outcome_opts.reason)

  local report, listener_errs = replay_confirmed_items(th, rt, replay_by_lane, hooks, opts)
  report.consumed = consumed_list
  append_errors(
    listener_errs,
    mark_unconfirmed_entries_unknown(th, session, rec_lanes, target_id, report, hooks)
  )
  end_op(session)

  local rolled = thread_queue.rollback_items(th, { removed }, {
    refill_draft = refill_draft,
    rollback_business = rollback_business,
    emit_rollback = hooks and hooks.on_comment_rollback,
  })
  if rolled.listener_error then
    table.insert(listener_errs, rolled.listener_error)
  end
  append_errors(
    listener_errs,
    M.emit_delivery_outcome(th, removed, lane, "withdrawn", outcome_opts, hooks)
  )

  local touched_ids = { target_id }
  for _, entry in ipairs(report.failed) do
    table.insert(touched_ids, entry.id)
  end
  local pending_rec, persist_err, l_errs =
    M.persist_and_track(th, op_name, touched_ids, listener_errs, hooks)

  rolled.item = removed
  rolled.id = removed.id
  rolled.delivery_id = removed.delivery_id
  rolled.lane = lane
  rolled.status = (#report.failed > 0 or #report.unknown > 0) and "partial" or ok_status
  rolled.reconciliation = {
    confirmed = report.confirmed,
    handled = report.handled,
    failed = report.failed,
    unknown = report.unknown,
    consumed = report.consumed,
  }
  rolled.pending_reconcile = pending_rec or nil
  rolled.persist_error = persist_err
  rolled.listener_errors = l_errs

  emit_event(hooks, { type = "queue_changed", thread_id = th.id })
  return rolled, nil
end

---@param th table
---@param rt table
---@param lane "steering"|"follow_up"
---@param index_or_id integer|string
---@param opts? table
---@param hooks table
---@return table|nil, string|nil, table|nil
function M.withdraw(th, rt, lane, index_or_id, opts, hooks)
  return withdraw_or_remove(th, rt, lane, index_or_id, opts, hooks, "withdraw")
end

---@param th table
---@param rt table
---@param lane "steering"|"follow_up"
---@param index_or_id integer|string
---@param opts? table
---@param hooks table
---@return table|nil, string|nil, table|nil
function M.remove(th, rt, lane, index_or_id, opts, hooks)
  return withdraw_or_remove(th, rt, lane, index_or_id, opts, hooks, "remove")
end

--- Clear remote queue and drain confirmed-removed user items without touching `queue.system`.
---@param th table
---@param rt table
---@param opts? table
---@param hooks table
---@return table|nil rolled, PideClearQueueResult|nil clear_err
function M.drain(th, rt, opts, hooks)
  opts = opts or {}
  local client = rt and rt.client or nil
  local client_id = client and client.id or nil
  local session = get_session(th, rt)

  local ok_lock, lock_err = begin_op(session, "drain")
  if not ok_lock then
    return nil, rejected_clear_result(lock_err)
  end

  local snapshot_by_lane = collect_active_by_lane(th, client_id)
  local res, clear_err = reconcile_and_drain_active(th, rt, session, snapshot_by_lane, {
    op_name = "drain",
    require_client = opts.require_client == true,
    timeout_ms = opts.timeout_ms,
    refill_draft = opts.refill_draft,
    rollback_business = opts.rollback_business,
  }, hooks)
  if not res then
    return nil, clear_err
  end

  local rolled = res.rolled
  rolled.reconciliation = res.report
  rolled.pending_reconcile = res.pending_reconcile
  rolled.persist_error = res.persist_error
  rolled.listener_errors = res.listener_errors
  return rolled, nil
end

--- Clear all confirmed-withdrawn live user items across both user lanes without refilling draft.
---@param th table
---@param rt table
---@param opts? table
---@param hooks table
---@return table|nil result, string|nil err, table|nil detail
function M.clear_user_queue(th, rt, opts, hooks)
  opts = opts or {}
  local refill_draft = opts.refill_draft == true
  local rollback_business = opts.rollback_business ~= false
  local client = rt and rt.client or nil
  local client_id = client and client.id or nil
  local session = get_session(th, rt)

  local snapshot_by_lane = collect_active_by_lane(th, client_id)
  local total_active = #snapshot_by_lane.steering + #snapshot_by_lane.follow_up
  if total_active == 0 then
    return {
      ok = true,
      partial = false,
      status = "cleared",
      count = 0,
      removed_count = 0,
      removed_ids = {},
      removed_items = {},
      delivery_ids = {},
      comment_ids = {},
      comment_dispatches = {},
      rework_ids = {},
      attachments = {},
      remaining_ids = {},
      remaining_items = {},
      unknown_ids = {},
      unknown_items = {},
      consumed_ids = {},
      consumed_items = {},
      refilled_draft = false,
      rolled_back_business = false,
      reconciliation = {
        confirmed = {},
        handled = {},
        failed = {},
        unknown = {},
        consumed = {},
      },
    },
      nil
  end

  local active_stream = (th.status == "running" or th.status == "needs_input") and rt.pi_streaming

  local ok_lock, lock_err = begin_op(session, "clear_user_queue")
  if not ok_lock then
    return nil, lock_err
  end

  local res, clear_err = reconcile_and_drain_active(th, rt, session, snapshot_by_lane, {
    op_name = "clear_user_queue",
    require_client = active_stream,
    timeout_ms = opts.timeout_ms,
    refill_draft = refill_draft,
    rollback_business = rollback_business,
  }, hooks)
  if not res then
    local rem_ids, rem_items = collect_remaining_active(th, client_id)
    return nil,
      clear_err.message,
      {
        ok = false,
        partial = false,
        status = clear_err.status,
        count = 0,
        removed_count = 0,
        removed_ids = {},
        removed_items = {},
        delivery_ids = {},
        comment_ids = {},
        comment_dispatches = {},
        rework_ids = {},
        remaining_ids = rem_ids,
        remaining_items = rem_items,
        unknown_ids = {},
        unknown_items = {},
        consumed_ids = {},
        consumed_items = {},
        error = clear_err.message,
      }
  end

  local drained = res.drained
  local rolled = res.rolled
  local report = res.report
  local removed_ids = res.drained_ids
  local delivery_ids = {}
  local rework_ids = {}
  local seen_rework = {}
  for _, item in ipairs(drained) do
    if util.non_empty(item.delivery_id) then
      table.insert(delivery_ids, item.delivery_id)
    end
    local rid = type(item.rework) == "table" and util.non_empty(item.rework.review_run_id) or nil
    if rid and not seen_rework[rid] then
      seen_rework[rid] = true
      table.insert(rework_ids, rid)
    end
  end

  local remaining_ids, remaining_items = collect_remaining_active(th, client_id)
  local unknown_ids = {}
  for _, entry in ipairs(report.unknown) do
    table.insert(unknown_ids, entry.id)
  end
  local consumed_id_list = {}
  for _, entry in ipairs(report.consumed) do
    table.insert(consumed_id_list, entry.id)
  end

  local has_remaining = #remaining_ids > 0 or #unknown_ids > 0
  local status
  if #drained == 0 and has_remaining then
    status = "unknown"
  elseif has_remaining then
    status = "partial"
  elseif #drained == 0 and #consumed_id_list > 0 then
    status = "consumed"
  else
    status = "cleared"
  end

  local result = {
    ok = not has_remaining,
    partial = status == "partial",
    status = status,
    count = #drained,
    removed_count = #drained,
    removed_ids = removed_ids,
    removed_items = drained,
    delivery_ids = delivery_ids,
    comment_ids = rolled.comment_ids or {},
    comment_dispatches = rolled.comment_dispatches or {},
    rework_ids = rework_ids,
    attachments = rolled.attachments or {},
    remaining_ids = remaining_ids,
    remaining_items = remaining_items,
    unknown_ids = unknown_ids,
    unknown_items = report.unknown,
    consumed_ids = consumed_id_list,
    consumed_items = report.consumed,
    refilled_draft = rolled.refilled_draft == true,
    rolled_back_business = rolled.rolled_back_business == true,
    reconciliation = report,
    pending_reconcile = res.pending_reconcile,
    persist_error = res.persist_error,
    listener_errors = res.listener_errors,
  }

  if status == "unknown" then
    local reason = report.unknown[1] and report.unknown[1].reason
      or "items not confirmed removed by clear_queue"
    return nil,
      string.format(
        "clear_user_queue outcome unknown (%s): %s",
        table.concat(remaining_ids, ", "),
        reason
      ),
      result
  end

  return result, nil
end

--- Move a live user item to the end of the opposite user lane, recomputing system folds.
---@param th table
---@param rt table
---@param from_lane "steering"|"follow_up"
---@param index_or_id integer|string
---@param opts? table
---@param hooks table
---@return table|nil result, string|nil err, table|nil detail
function M.reroute(th, rt, from_lane, index_or_id, opts, hooks)
  opts = opts or {}
  if from_lane ~= "steering" and from_lane ~= "follow_up" then
    return nil, "cannot reroute from lane: " .. tostring(from_lane)
  end
  local to_lane = from_lane == "steering" and "follow_up" or "steering"

  local client = rt and rt.client or nil
  local client_id = client and client.id or nil
  local session = get_session(th, rt)

  local target, _, find_err = thread_queue.find_item(th, from_lane, index_or_id, {
    active_only = true,
    client_id = client_id,
    action = "reroute",
  })
  if not target then
    return nil, find_err
  end
  local target_id = target.id

  local active_stream = (th.status == "running" or th.status == "needs_input") and rt.pi_streaming
  local needs_remote_clear = active_stream or (client ~= nil and client:is_alive())

  local snapshot_by_lane = collect_active_by_lane(th, client_id)
  if needs_remote_clear then
    if not (active_stream and client ~= nil and client:is_alive()) then
      return nil, "cannot reroute queued item while client is not streaming"
    end
    local ok_disambig, ambig_err =
      queue_reconcile.check_preflight_ambiguity(snapshot_by_lane, from_lane, target_id)
    if not ok_disambig then
      return nil, ambig_err
    end
  elseif target.phase == "unknown" then
    local reason = util.non_empty(target.unknown_reason) or "item delivery state is unknown"
    return nil, "reroute outcome unknown: " .. reason
  end

  local ok_lock, lock_err = begin_op(session, "reroute")
  if not ok_lock then
    return nil, lock_err
  end

  if not needs_remote_clear then
    local moved, move_err = thread_queue.move_item(th, from_lane, to_lane, target_id, {
      active_only = true,
      client_id = client_id,
      action = "reroute",
    })
    if not moved then
      end_op(session)
      return nil, move_err
    end
    thread_queue.recompute_local_system_folds(th, rt and rt.in_flight_system_ids)
    if session then
      session.order_seq = session.order_seq + 1
      moved.order = session.order_seq
      session.mutation_epoch = session.mutation_epoch + 1
      sync_record(session, moved, moved.phase or "queued", nil)
    end
    end_op(session)
    local pending_rec, persist_err, l_errs = M.persist_and_track(
      th,
      "reroute",
      { target_id },
      {},
      hooks
    )
    emit_event(hooks, {
      type = "queue_changed",
      thread_id = th.id,
      item_id = moved.id,
      from_lane = from_lane,
      to_lane = to_lane,
    })
    return {
      ok = true,
      status = "rerouted",
      item = moved,
      id = moved.id,
      delivery_id = moved.delivery_id,
      from_lane = from_lane,
      to_lane = to_lane,
      pending_reconcile = pending_rec or nil,
      persist_error = persist_err,
      listener_errors = l_errs,
    },
      nil
  end

  local cleared, clear_err, clear_detail = reconcile_single_target_clear(
    th,
    rt,
    session,
    from_lane,
    target,
    snapshot_by_lane,
    opts,
    hooks,
    "reroute"
  )
  if not cleared then
    return nil, clear_err, clear_detail
  end
  local rec_lanes = cleared.rec_lanes
  local other_replay_by_lane = cleared.replay_by_lane
  local consumed_list = cleared.consumed_list

  local moved, move_err = thread_queue.move_item(th, from_lane, to_lane, target_id, {
    active_only = true,
    client_id = client_id,
    action = "reroute",
  })
  if not moved then
    local report, listener_errs = replay_confirmed_items(th, rt, other_replay_by_lane, hooks, opts)
    report.consumed = consumed_list
    end_op(session)
    M.persist_and_track(th, "reroute_missing", { target_id }, listener_errs, hooks)
    emit_event(hooks, { type = "queue_changed", thread_id = th.id })
    return nil, move_err, { reconciliation = report }
  end

  if session then
    session.order_seq = session.order_seq + 1
    moved.order = session.order_seq
    session.mutation_epoch = session.mutation_epoch + 1
    sync_record(session, moved, "queued", nil)
  end

  table.insert(other_replay_by_lane[to_lane], moved)
  local report, listener_errs = replay_confirmed_items(th, rt, other_replay_by_lane, hooks, opts)
  report.consumed = consumed_list
  append_errors(
    listener_errs,
    mark_unconfirmed_entries_unknown(th, session, rec_lanes, target_id, report, hooks)
  )
  end_op(session)

  local touched_ids = { target_id }
  for _, entry in ipairs(report.failed) do
    if entry.id ~= target_id then
      table.insert(touched_ids, entry.id)
    end
  end
  local pending_rec, persist_err, l_errs =
    M.persist_and_track(th, "reroute", touched_ids, listener_errs, hooks)

  local reconciliation = {
    confirmed = report.confirmed,
    handled = report.handled,
    failed = report.failed,
    unknown = report.unknown,
    consumed = report.consumed,
  }
  local target_unknown = find_report_entry(report.unknown, target_id)
  local target_failed = find_report_entry(report.failed, target_id)
  local target_handled = find_report_entry(report.handled, target_id)
  local has_issues = #report.failed > 0 or #report.unknown > 0

  local result = {
    ok = not has_issues,
    status = target_unknown and "unknown"
      or target_failed and "failed"
      or target_handled and "handled"
      or (has_issues and "partial" or "rerouted"),
    item = moved,
    id = moved.id,
    delivery_id = moved.delivery_id,
    from_lane = from_lane,
    to_lane = to_lane,
    disposition = target_handled and "handled" or moved.disposition,
    reconciliation = reconciliation,
    pending_reconcile = pending_rec or nil,
    persist_error = persist_err,
    listener_errors = l_errs,
  }

  emit_event(hooks, {
    type = "queue_changed",
    thread_id = th.id,
    item_id = moved.id,
    from_lane = from_lane,
    to_lane = to_lane,
  })

  if target_unknown then
    return nil,
      string.format("reroute outcome unknown (%s): %s", target_id, tostring(target_unknown.reason)),
      result
  end
  if target_failed then
    return nil,
      string.format("reroute failed (%s): %s", target_id, tostring(target_failed.reason)),
      result
  end
  return result, nil
end

--- Clear and selectively replay active user items to refresh Plan snapshot / system folds.
---@param th table
---@param rt table|nil
---@param opts? table
---@param hooks table
---@return table|nil report, PideClearQueueResult|nil clear_err
function M.resync(th, rt, opts, hooks)
  opts = opts or {}
  local client = rt and rt.client or nil
  if not client or not client:is_alive() then
    return {
      confirmed = {},
      handled = {},
      failed = {},
      unknown = {},
      consumed = {},
      failed_items = {},
    },
      nil
  end

  local session = get_session(th, rt)
  local active_by_lane = collect_active_by_lane(th, client.id)
  if #active_by_lane.steering == 0 and #active_by_lane.follow_up == 0 then
    return {
      confirmed = {},
      handled = {},
      failed = {},
      unknown = {},
      consumed = {},
      failed_items = {},
    },
      nil
  end

  local ok_disambig, ambig_err = queue_reconcile.check_preflight_ambiguity(active_by_lane, nil, nil)
  if not ok_disambig then
    return nil, rejected_clear_result(ambig_err)
  end

  local ok_lock, lock_err = begin_op(session, "resync")
  if not ok_lock then
    if opts.ignore_if_in_flight then
      return nil, nil
    end
    return nil, rejected_clear_result(lock_err)
  end

  local consumed_ids = session and session.active_op and session.active_op.consumed_ids or {}
  local clear_res, clear_err = clear_or_fail(client, session, { timeout_ms = opts.timeout_ms })
  if not clear_res then
    return nil, clear_err
  end

  local rec_lanes = queue_reconcile.reconcile_both_lanes(active_by_lane, consumed_ids, clear_res)
  local replay_by_lane = {
    steering = rec_lanes.steering.confirmed_removed,
    follow_up = rec_lanes.follow_up.confirmed_removed,
  }
  local report, listener_errs = replay_confirmed_items(th, rt, replay_by_lane, hooks, opts)
  report.consumed = summarize_consumed(rec_lanes)
  append_errors(
    listener_errs,
    mark_unconfirmed_entries_unknown(th, session, rec_lanes, nil, report, hooks)
  )
  end_op(session)

  if
    opts.persist
    or #report.failed > 0
    or #report.unknown > 0
    or #report.handled > 0
    or #listener_errs > 0
  then
    local touched = {}
    for _, entry in ipairs(report.failed) do
      table.insert(touched, entry.id)
    end
    local pending_rec, persist_err, l_errs =
      M.persist_and_track(th, "resync", touched, listener_errs, hooks)
    report.pending_reconcile = pending_rec or nil
    report.persist_error = persist_err
    report.listener_errors = l_errs
  end
  if #report.failed > 0 or #report.unknown > 0 or #report.handled > 0 then
    emit_event(hooks, { type = "queue_changed", thread_id = th.id })
  end
  return report, nil
end

--- Clear remote queue before a `needs_input` override and capture confirmed-removed items.
---@param th table
---@param rt table
---@param opts? { timeout_ms?: integer }
---@param hooks table
---@return table|nil confirmed_by_lane, PideClearQueueResult|nil clear_err
function M.clear_for_override(th, rt, opts, hooks)
  opts = opts or {}
  local client = rt and rt.client or nil
  if not client or not client:is_alive() then
    return { client_id = nil, steering = {}, follow_up = {} }, nil
  end
  local session = get_session(th, rt)
  local active_by_lane = collect_active_by_lane(th, client.id)
  if #active_by_lane.steering == 0 and #active_by_lane.follow_up == 0 then
    return { client_id = client.id, steering = {}, follow_up = {} }, nil
  end
  local ok_disambig, ambig_err = queue_reconcile.check_preflight_ambiguity(active_by_lane, nil, nil)
  if not ok_disambig then
    return nil, rejected_clear_result(ambig_err)
  end
  local ok_lock, lock_err = begin_op(session, "override_clear")
  if not ok_lock then
    return nil, rejected_clear_result(lock_err)
  end
  local consumed_ids = session and session.active_op and session.active_op.consumed_ids or {}
  local clear_res, clear_err = clear_or_fail(client, session, {
    require_client = true,
    timeout_ms = opts.timeout_ms,
  })
  if not clear_res then
    return nil, clear_err
  end
  local rec_lanes = queue_reconcile.reconcile_both_lanes(active_by_lane, consumed_ids, clear_res)
  local report = { unknown = {} }
  local listener_errs = mark_unconfirmed_entries_unknown(th, session, rec_lanes, nil, report, hooks)
  for _, lane in ipairs({ "steering", "follow_up" }) do
    for _, item in ipairs(rec_lanes[lane].confirmed_removed) do
      local built = thread_queue.build_outbound_payload(th, item.text, {
        skip_system_fold = true,
        frozen_snapshot = item.frozen_snapshot,
      })
      item.folded_system_ids = nil
      item.wire_text = built.wire_text
    end
  end
  end_op(session)
  if #report.unknown > 0 or #listener_errs > 0 then
    M.persist_and_track(th, "override_clear", {}, listener_errs, hooks)
  end
  return {
    client_id = client.id,
    steering = rec_lanes.steering.confirmed_removed,
    follow_up = rec_lanes.follow_up.confirmed_removed,
  },
    nil
end

--- Replay previously confirmed-removed items after a `needs_input` override prompt starts.
---@param th table
---@param rt table
---@param confirmed_by_lane { client_id?: string|nil, steering: table[], follow_up: table[] }
---@param opts? { replay_timeout_ms?: integer, rollback_only?: boolean, rollback_reason?: string }
---@param hooks table
---@return table report
function M.replay_after_override(th, rt, confirmed_by_lane, opts, hooks)
  local client = rt and rt.client or nil
  if
    confirmed_by_lane.client_id ~= nil
    and (not client or client.id ~= confirmed_by_lane.client_id)
  then
    return { confirmed = {}, handled = {}, failed = {}, unknown = {} }
  end
  local session = get_session(th, rt)
  local ok_lock, lock_err = begin_op(session, "override_replay")
  if not ok_lock then
    return { confirmed = {}, handled = {}, failed = {}, unknown = {}, error = lock_err }
  end
  local report, listener_errs = replay_confirmed_items(th, rt, confirmed_by_lane, hooks, opts)
  end_op(session)
  local touched = {}
  for _, entry in ipairs(report.failed) do
    table.insert(touched, entry.id)
  end
  local pending_rec, persist_err, l_errs =
    M.persist_and_track(th, "override_replay", touched, listener_errs, hooks)
  report.pending_reconcile = pending_rec or nil
  report.persist_error = persist_err
  report.listener_errors = l_errs
  if #report.failed > 0 or #report.unknown > 0 or #report.handled > 0 then
    emit_event(hooks, { type = "queue_changed", thread_id = th.id })
  end
  return report
end

--- Return read-only diagnostic snapshot of current client queue records and pending reconcile.
---@param th table
---@param rt table|nil
---@return table
function M.get_state(th, rt)
  local session = get_session(th, rt)
  local records = {}
  if session then
    for _, rec in pairs(session.records) do
      table.insert(records, {
        id = rec.id,
        delivery_id = rec.delivery_id,
        client_id = rec.client_id,
        lane = rec.lane,
        order = rec.order,
        phase = rec.phase,
        reason = rec.reason,
        wire_text = rec.wire_text,
      })
    end
    table.sort(records, function(a, b)
      return (a.order or 0) < (b.order or 0)
    end)
  end
  return {
    client_id = session and session.client_id or nil,
    terminated = session and session.terminated or false,
    op_in_flight = session and session.op_in_flight or nil,
    mutation_epoch = session and session.mutation_epoch or 0,
    last_clear_status = session and session.last_clear_status or nil,
    last_clear_error = session and session.last_clear_error or nil,
    last_queue_snapshot = session and session.last_queue_snapshot and vim.deepcopy(
      session.last_queue_snapshot
    ) or nil,
    records = records,
    pending_reconcile = type(th.pending_reconcile) == "table" and vim.deepcopy(
      th.pending_reconcile
    ) or {},
  }
end

---@param thread_id string
function M.drop_thread(thread_id)
  if type(thread_id) ~= "string" then
    return
  end
  active_client_by_thread[thread_id] = nil
  for cid, s in pairs(sessions_by_client) do
    if s.thread_id == thread_id then
      sessions_by_client[cid] = nil
    end
  end
end

function M.reset()
  sessions_by_client = {}
  active_client_by_thread = {}
end

return M
