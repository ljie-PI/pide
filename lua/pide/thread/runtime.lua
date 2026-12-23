--- Per-thread Pi RPC runtime, ephemeral runner, event state machine, and abort fencing.
local agent = require("pide.transport_pi")
local config = require("pide.config")
local thread_attachments = require("pide.thread.attachments")
local thread_pi_subagents = require("pide.thread.pi_subagents")
local thread_queue = require("pide.thread.queue")
local thread_queue_ops = require("pide.thread.queue_ops")
local thread_restore = require("pide.thread.restore")
local thread_store = require("pide.thread.store")
local thread_ui_requests = require("pide.thread.ui_requests")
local thread_usage = require("pide.thread.usage")
local transcript = require("pide.thread.transcript")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local uv = vim.uv

local DEFAULT_EPHEMERAL_TIMEOUT_MS = 15000
local DEFAULT_PROMPT_ACK_MS = 150

local runtimes = {}
local running_count = 0

local function adjust_busy(delta)
  running_count = math.max(0, running_count + delta)
  if vim.fn.exists("+busy") == 1 then
    vim.o.busy = math.max(0, vim.o.busy + delta)
  end
end

local Runtime = {}
Runtime.__index = Runtime

---@param th table
---@param hooks? table
---@return table
function M.for_thread(th, hooks)
  local rt = runtimes[th.id]
  if not rt then
    rt = setmetatable({
      thread = th,
      hooks = hooks,
      client = nil,
      client_unsub = nil,
      client_expects_settled = false,
      seen_entries = {},
      stream_text = "",
      stream_thinking = "",
      last_usage = nil,
      last_stop_reason = nil,
      model_input = nil,
      queue_modes = { steering = nil, follow_up = nil },
      active_turn = nil,
      turn_had_tool_calls = false,
      in_flight_prompt = nil,
      in_flight_prompt_text = nil,
      in_flight_prompt_meta = nil,
      in_flight_system_ids = nil,
      tracker = nil,
      run_gen = 0,
      pi_streaming = false,
      ignoring_aborted_turn = false,
      ignoring_expects_settled = false,
      abort_settled = true,
      reconciling = false,
      reconcile_pending = false,
      reconcile_waiters = {},
      next_reconcile_waiters = {},
      progress_id = nil,
      viewed = true,
    }, Runtime)
    runtimes[th.id] = rt
  elseif hooks then
    rt.hooks = hooks
  end
  return rt
end

---@param thread_id string
---@return table|nil
function M.get(thread_id)
  return runtimes[thread_id]
end

function Runtime:emit_progress(status, message)
  local ok, id = pcall(vim.api.nvim_echo, { { message } }, false, {
    id = self.progress_id,
    kind = "progress",
    source = "pide",
    status = status,
    title = self.thread.title,
  })
  if ok and id then
    self.progress_id = (status == "running") and id or nil
  end
end

---@param next_status string
function Runtime:set_status(next_status)
  local th = self.thread
  local prev = th.status
  if prev == next_status then
    return
  end
  th.status = next_status
  if prev ~= "running" and next_status == "running" then
    adjust_busy(1)
    self:emit_progress("running", "running")
  elseif prev == "running" and next_status ~= "running" then
    adjust_busy(-1)
    local prog_status = next_status == "failed" and "failed"
      or next_status == "interrupted" and "cancel"
      or "success"
    self:emit_progress(prog_status, next_status)
  end
  self.hooks.on_event({
    type = "status_changed",
    thread_id = th.id,
    old_status = prev,
    status = next_status,
  })
  pcall(vim.api.nvim_exec_autocmds, "User", {
    pattern = "PideThreadStatus",
    data = { thread_id = th.id, old_status = prev, status = next_status },
  })
  self.hooks.on_persist(th.ws_id)
end

local function normalize_queue_mode(val)
  if val == "one-at-a-time" or val == "all" then
    return val
  end
  return nil
end

---@param state table|nil
function Runtime:sync_state_fields(state)
  if type(state) ~= "table" then
    return
  end
  local th = self.thread
  th.backend_session_id = state.sessionId or th.backend_session_id
  th.session_file = state.sessionFile or th.session_file
  if type(state.model) == "table" then
    th.model = state.model.id or th.model
    th.provider = state.model.provider or th.provider
    self.model_input = type(state.model.input) == "table" and vim.deepcopy(state.model.input) or nil
  end
  if type(state.thinkingLevel) == "string" then
    th.thinking = state.thinkingLevel
  end
  local next_steering = normalize_queue_mode(state.steeringMode)
  local next_follow_up = normalize_queue_mode(state.followUpMode)
  local prev = self.queue_modes or {}
  if prev.steering ~= next_steering or prev.follow_up ~= next_follow_up then
    self.queue_modes = {
      steering = next_steering,
      follow_up = next_follow_up,
    }
    if self.hooks and type(self.hooks.on_event) == "function" then
      self.hooks.on_event({
        type = "queue_modes_changed",
        thread_id = th.id,
        steering = next_steering or "unknown",
        follow_up = next_follow_up or "unknown",
      })
    end
  end
end

function Runtime:refresh_workspace_files(rel_path)
  local ws = workspace.get(self.thread.ws_id)
  if not ws then
    return
  end
  if type(rel_path) == "string" and rel_path ~= "" then
    local target = util.resolve_path(ws.root, rel_path)
    workspace.refresh_external_changes({ target })
  else
    workspace.refresh_external_changes(ws.root)
  end
end

local function flush_waiters(waiters)
  for _, cb in ipairs(waiters) do
    pcall(cb)
  end
end

function Runtime:start_reconcile(client)
  if self.client ~= client or not client or not client:is_alive() then
    self.reconciling = false
    self.reconcile_pending = false
    local waiters = self.reconcile_waiters
    local next_waiters = self.next_reconcile_waiters
    self.reconcile_waiters = {}
    self.next_reconcile_waiters = {}
    flush_waiters(waiters)
    flush_waiters(next_waiters)
    return
  end
  self.reconciling = true
  local th = self.thread
  client:get_entries(th.leaf_entry_id, function(ok, data)
    if self.client ~= client then
      return
    end
    if ok and type(data) == "table" then
      transcript.apply_entries(th, self.seen_entries, data.entries, data.leafId)
      thread_restore.clear_history_unverified(th)
      thread_pi_subagents.observe_entries(th.id, data.entries, self.hooks.on_event)
      self.hooks.on_persist(th.ws_id)
    end
    local waiters = self.reconcile_waiters
    self.reconcile_waiters = {}
    if self.reconcile_pending then
      self.reconcile_pending = false
      self.reconcile_waiters = self.next_reconcile_waiters
      self.next_reconcile_waiters = {}
      flush_waiters(waiters)
      if self.client == client then
        self:start_reconcile(client)
      end
      return
    end
    self.reconciling = false
    flush_waiters(waiters)
  end)
end

function Runtime:reconcile_async(on_done)
  local client = self.client
  if not client or not client:is_alive() then
    if on_done then
      on_done()
    end
    return
  end
  -- Queue a trailing get_entries when another turn or settlement arrives mid-reconcile
  -- so callbacks never settle against a stale earlier snapshot.
  if self.reconciling then
    self.reconcile_pending = true
    if on_done then
      table.insert(self.next_reconcile_waiters, on_done)
    end
    return
  end
  if on_done then
    table.insert(self.reconcile_waiters, on_done)
  end
  self:start_reconcile(client)
end

local TOOL_STOP_REASONS = {
  toolUse = true,
  tool_use = true,
  tool_calls = true,
}

local function assistant_message_has_tool_calls(msg)
  if type(msg) ~= "table" then
    return false
  end
  if type(msg.stopReason) == "string" and TOOL_STOP_REASONS[msg.stopReason] then
    return true
  end
  if type(msg.content) == "table" then
    for _, block in ipairs(msg.content) do
      if type(block) == "table" and (block.type == "toolCall" or block.type == "tool_use") then
        return true
      end
    end
  end
  return false
end

local function new_active_turn()
  return {
    has_assistant_turn = false,
    ambiguous = false,
    delivery_ids = {},
    deliveries = {},
    comment_ids = {},
    comment_dispatches = {},
  }
end

local function append_active_turn(rt, delivery_id, lane, comment_ids, comment_dispatches)
  if not rt.active_turn then
    rt.active_turn = new_active_turn()
  end
  local at = rt.active_turn
  if type(delivery_id) == "string" and delivery_id ~= "" then
    table.insert(at.delivery_ids, delivery_id)
    table.insert(at.deliveries, {
      delivery_id = delivery_id,
      lane = lane or "prompt",
      comment_ids = vim.deepcopy(comment_ids or {}),
      comment_dispatches = vim.deepcopy(comment_dispatches or {}),
    })
  end
  for _, cid in ipairs(comment_ids or {}) do
    table.insert(at.comment_ids, cid)
  end
  for _, d in ipairs(comment_dispatches or {}) do
    table.insert(at.comment_dispatches, d)
  end
end

local function preempt_active_turn(rt, reason)
  local at = rt.active_turn
  if not at then
    return
  end
  rt.active_turn = nil
  local th = rt.thread
  local client_id = rt.client and rt.client.id or nil
  for _, entry in ipairs(at.deliveries or {}) do
    thread_queue_ops.emit_delivery_outcome(th, nil, entry.lane, "preempted", {
      client_id = client_id,
      delivery_id = entry.delivery_id,
      reason = reason,
      comment_ids = entry.comment_ids,
      comment_dispatches = entry.comment_dispatches,
    }, rt.hooks)
  end
end

function Runtime:finish_turn()
  if self.ignoring_aborted_turn then
    return
  end
  local th = self.thread
  local gen = self.run_gen
  local client = self.client
  local stop_reason = self.last_stop_reason
  local had_tool_calls = self.turn_had_tool_calls == true
  local is_transient_error = stop_reason == "error"
  local is_aborted = stop_reason == "aborted"
  local active = self.active_turn
  if active then
    active.has_assistant_turn = true
  end
  local turn_meta = active and vim.deepcopy(active) or {}
  local final_text = self.stream_text
  local usage = self.last_usage
  -- Keep delivery attribution alive across intermediate tool-call turns and transient errors.
  if not is_transient_error and (is_aborted or not had_tool_calls) then
    self.active_turn = nil
  end
  self.turn_had_tool_calls = false
  self.stream_text = ""
  self.stream_thinking = ""
  self.last_usage = nil
  self.last_stop_reason = nil

  self:reconcile_async(function()
    if self.run_gen ~= gen or self.client ~= client then
      return
    end
    if is_transient_error then
      return
    end
    local last_msg = th.messages[#th.messages]
    if final_text == "" and last_msg and last_msg.role == "assistant" then
      final_text = last_msg.text
    end
    local delivery_ids = turn_meta.delivery_ids or {}
    self.hooks.on_turn_complete(th, {
      text = final_text,
      entry_id = last_msg and last_msg.entry_id or th.leaf_entry_id,
      usage = usage,
      stop_reason = stop_reason,
      has_tool_calls = had_tool_calls,
      delivery_ids = delivery_ids,
      ambiguous = turn_meta.ambiguous == true or #delivery_ids > 1,
      comment_ids = turn_meta.comment_ids,
      comment_dispatches = turn_meta.comment_dispatches,
    })
  end)

  if client and client:is_alive() then
    thread_usage.refresh_async(th, client, self.hooks.on_event, function()
      return self.run_gen == gen and self.client == client
    end)
  end
end

function Runtime:handle_message_event(ev)
  local th = self.thread
  if ev.type == "message_update" and type(ev.assistantMessageEvent) == "table" then
    local sub = ev.assistantMessageEvent
    if sub.type == "text_delta" and type(sub.delta) == "string" then
      self.stream_text = self.stream_text .. sub.delta
      self.hooks.on_event({ type = "text_delta", thread_id = th.id, delta = sub.delta })
    elseif sub.type == "thinking_delta" and type(sub.delta) == "string" then
      self.stream_thinking = self.stream_thinking .. sub.delta
      self.hooks.on_event({ type = "thinking_delta", thread_id = th.id, delta = sub.delta })
    end
  elseif ev.type == "message_end" and type(ev.message) == "table" then
    local role = ev.message.role
    local text = transcript.extract_text(ev.message.content)
    if role == "user" then
      local obs = thread_queue_ops.observe_user_message(th, self, text, self.hooks)
      if obs.kind == "prompt" then
        if obs.confirmed_system > 0 then
          self.hooks.on_event({ type = "queue_changed", thread_id = th.id })
        end
      elseif obs.kind == "queued" and obs.item then
        local consumed = obs.item
        if self.active_turn and self.active_turn.has_assistant_turn then
          preempt_active_turn(self, "preempted_by_" .. tostring(consumed.lane or "queue"))
        end
        append_active_turn(
          self,
          consumed.delivery_id,
          consumed.lane,
          consumed.comment_ids,
          consumed.comment_dispatches
        )
        self.hooks.on_event({
          type = "queue_changed",
          thread_id = th.id,
          consumed_item_id = consumed.id,
          consumed_delivery_id = consumed.delivery_id,
          consumed_comment_ids = consumed.comment_ids,
          consumed_comment_dispatches = consumed.comment_dispatches,
        })
      elseif obs.kind == "unmatched" then
        if self.active_turn and self.active_turn.has_assistant_turn then
          preempt_active_turn(self, "preempted_by_unmatched_user_message")
        elseif self.active_turn then
          self.active_turn.ambiguous = true
        end
      end
    elseif role == "assistant" then
      if assistant_message_has_tool_calls(ev.message) then
        self.turn_had_tool_calls = true
      end
      if text ~= "" then
        self.stream_text = text
      end
      self.last_usage = ev.message.usage
      self.last_stop_reason = ev.message.stopReason
      self.hooks.on_event({
        type = "message_end",
        thread_id = th.id,
        role = "assistant",
        text = self.stream_text,
        usage = ev.message.usage,
        stop_reason = ev.message.stopReason,
      })
    elseif role == "toolResult" then
      self.turn_had_tool_calls = true
    end
  end
end

function Runtime:settle_run(outcome, client)
  local th = self.thread
  local unsettled_delivery_ids = self.active_turn and vim.deepcopy(self.active_turn.delivery_ids)
    or nil
  thread_ui_requests.clear_thread(th, self, outcome.aborted and "aborted" or "settled")
  self.pi_streaming = false
  self.turn_had_tool_calls = false
  self.in_flight_prompt = nil
  self.in_flight_prompt_text = nil
  self.in_flight_prompt_meta = nil
  self.in_flight_system_ids = nil
  self.active_turn = nil

  local gen = self.run_gen
  self:reconcile_async(function()
    self.abort_settled = true
    if self.run_gen ~= gen or (client ~= nil and self.client ~= client) then
      return
    end
    self.hooks.on_event({
      type = "agent_settled",
      thread_id = th.id,
      aborted = outcome.aborted == true,
      error = outcome.error,
      unsettled_delivery_ids = unsettled_delivery_ids,
    })
    if outcome.error ~= nil then
      self:set_status("failed")
      self.hooks.on_event({
        type = "error",
        thread_id = th.id,
        error = outcome.error,
      })
    elseif th.status == "running" or th.status == "needs_input" then
      local next_st = outcome.aborted and "idle" or (self.viewed and "idle" or "unread")
      self:set_status(next_st)
    end
    self.hooks.on_event({
      type = "agent_end",
      thread_id = th.id,
      aborted = outcome.aborted == true,
    })
  end)
end

function Runtime:handle_event(ev, client)
  if type(ev) ~= "table" then
    return
  end
  if client ~= nil and self.client ~= client then
    return
  end

  local th = self.thread
  local ev_type = ev.type

  if ev_type == "agent_settled" then
    self.client_expects_settled = true
  end

  if self.ignoring_aborted_turn then
    if
      ev_type == "agent_settled" or (ev_type == "agent_end" and not self.ignoring_expects_settled)
    then
      self.ignoring_aborted_turn = false
      self.ignoring_expects_settled = false
      self.abort_settled = true
    end
    return
  end

  if
    th.status == "needs_input"
    and (
      ev_type == "message_update"
      or ev_type == "message_end"
      or ev_type == "turn_end"
      or ev_type == "tool_execution_start"
    )
  then
    thread_ui_requests.clear_thread(th, self, "resumed")
    self:set_status("running")
    if self.hooks.on_needs_input_resumed then
      self.hooks.on_needs_input_resumed(th, self)
    end
  end

  if ev_type == "agent_start" then
    if not self.tracker or self.tracker.settled then
      self.tracker = agent.new_settlement_tracker({
        expects_agent_settled = self.client_expects_settled,
        active = true,
      })
    end
    self.tracker:observe(ev)
    self.pi_streaming = true
    self.turn_had_tool_calls = false
    self.stream_text = ""
    self.stream_thinking = ""
    self.last_usage = nil
    self.last_stop_reason = nil
    if th.status ~= "running" then
      self:set_status("running")
    end
    self.hooks.on_event({ type = "agent_start", thread_id = th.id })
    return
  end

  if ev_type == "extension_ui_request" then
    thread_ui_requests.handle_event(self, ev, client)
    return
  end

  if ev_type == "turn_start" then
    self.turn_had_tool_calls = false
    self.stream_text = ""
    self.stream_thinking = ""
    self.last_usage = nil
    self.last_stop_reason = nil
  elseif ev_type == "message_update" or ev_type == "message_end" then
    self:handle_message_event(ev)
  elseif ev_type == "turn_end" then
    self:finish_turn()
    self.hooks.on_event({ type = "turn_end", thread_id = th.id })
  elseif ev_type == "tool_execution_start" then
    self.turn_had_tool_calls = true
    local is_ext = thread_pi_subagents.observe_tool_event(th.id, ev, self.hooks.on_event)
    self.hooks.on_event({
      type = "tool_execution_start",
      thread_id = th.id,
      tool_call_id = ev.toolCallId or ev.tool_call_id,
      tool_name = ev.toolName,
      args = ev.args,
      external_delegation = is_ext or nil,
    })
  elseif ev_type == "tool_execution_end" then
    self.turn_had_tool_calls = true
    local path = type(ev.result) == "table" and ev.result.path or nil
    self:refresh_workspace_files(path)
    self.hooks.on_event({
      type = "tool_execution_end",
      thread_id = th.id,
      tool_call_id = ev.toolCallId or ev.tool_call_id,
      tool_name = ev.toolName,
      result = ev.result,
      is_error = ev.isError == true,
      external_delegation = thread_pi_subagents.is_external_delegation_tool(ev.toolName) or nil,
    })
  elseif ev_type == "aborted" then
    thread_ui_requests.clear_thread(th, self, "aborted")
    self.pi_streaming = false
    self.turn_had_tool_calls = false
    self.in_flight_prompt = nil
    self.in_flight_prompt_text = nil
    self.in_flight_prompt_meta = nil
    self.in_flight_system_ids = nil
    self.active_turn = nil
    self.hooks.on_event({ type = "aborted", thread_id = th.id })
  elseif ev_type == "auto_retry_start" or ev_type == "auto_retry_end" then
    self.hooks.on_event(vim.tbl_extend("force", {}, ev, { thread_id = th.id }))
  elseif ev_type == "compaction_start" or ev_type == "compaction_end" then
    self.hooks.on_event(vim.tbl_extend("force", {}, ev, { thread_id = th.id }))
  elseif ev_type == "queue_update" then
    thread_queue_ops.observe_queue_update(th, self, ev)
    self.hooks.on_event(vim.tbl_extend("force", {}, ev, { thread_id = th.id }))
  end

  if not self.tracker then
    if
      ev_type == "error"
      and (th.status == "running" or th.status == "needs_input" or self.pi_streaming)
    then
      local err_msg = util.non_empty(ev.error) or util.non_empty(ev.message) or "pi error"
      self:settle_run({ settled = true, aborted = false, error = err_msg }, client)
    end
    return
  end

  local obs = self.tracker:observe(ev)
  if obs.settled then
    self:settle_run(obs, client)
  end
end

function Runtime:detach_client()
  local had_client = self.client ~= nil
  if self.client_unsub then
    local unsub = self.client_unsub
    self.client_unsub = nil
    pcall(unsub)
  end
  if had_client then
    thread_ui_requests.clear_thread(self.thread, self, "restart")
  end
  self.client = nil
  self.client_expects_settled = false
  self.turn_had_tool_calls = false
  self.queue_modes = { steering = nil, follow_up = nil }
  self.in_flight_prompt = nil
  self.in_flight_prompt_meta = nil
  self.reconciling = false
  self.reconcile_pending = false
  self.reconcile_waiters = {}
  self.next_reconcile_waiters = {}
end

---@param client table
function Runtime:attach_client(client)
  if self.client == client and self.client_unsub then
    return
  end
  self:detach_client()
  local th = self.thread
  self.client = client
  thread_queue_ops.attach_client(th, client, self.hooks)
  self.client_unsub = client:subscribe({
    on_event = function(ev)
      if self.client ~= client then
        return
      end
      self:handle_event(ev, client)
    end,
    on_error = function(msg)
      if self.client ~= client then
        return
      end
      self.hooks.on_event({ type = "transport_error", thread_id = th.id, message = msg })
    end,
    on_exit = function(res)
      if self.client ~= client then
        return
      end
      if self.tracker then
        self.tracker:mark_settled()
      end
      thread_queue_ops.terminate_client(th, client, "client_exited", self.hooks)
      thread_ui_requests.clear_thread(th, self, "exit")
      self:detach_client()
      self.pi_streaming = false
      self.turn_had_tool_calls = false
      self.in_flight_prompt_text = nil
      self.in_flight_prompt_meta = nil
      self.in_flight_system_ids = nil
      self.active_turn = nil
      self.ignoring_aborted_turn = false
      self.ignoring_expects_settled = false
      self.abort_settled = true
      if th.status == "running" or th.status == "needs_input" then
        self:set_status(res.code == 0 and "interrupted" or "failed")
      end
      if self.hooks and type(self.hooks.on_client_exit) == "function" then
        self.hooks.on_client_exit(th, res)
      end
    end,
  })
end

---@param opts? table
---@return table|nil, string|nil
function Runtime:ensure_client(opts)
  opts = opts or {}
  local th = self.thread
  local ws = workspace.get(th.ws_id)
  if not ws then
    return nil, "unknown workspace: " .. tostring(th.ws_id)
  end
  if thread_store.is_workspace_read_only(th.ws_id) or th.read_only then
    return nil, "read_only"
  end
  if self.client and self.client:is_alive() then
    return self.client, nil
  end

  local client, err = agent.spawn({
    command = opts.command or config.get().agent.command,
    cwd = ws.root,
    session_dir = ws.root .. "/.pide/sessions",
    session_file = th.session_file,
    session_id = th.backend_session_id,
    provider = th.provider,
    model = th.model,
    thinking = th.thinking,
  })
  if not client then
    return nil, err
  end

  self:attach_client(client)
  local state, st_err = client:call_sync("get_state", opts.timeout_ms or 5000)
  if not state then
    self:detach_client()
    client:stop()
    return nil, st_err
  end
  self:sync_state_fields(state)
  thread_pi_subagents.probe_client(th, ws.root, client, function()
    return self.client == client
  end, self.hooks.on_event)
  if opts.persist ~= false then
    self.hooks.on_persist(th.ws_id)
  end
  return client, nil
end

function Runtime:wait_for_reconcile()
  if self.reconciling then
    vim.wait(1000, function()
      return not self.reconciling
    end, 10)
  end
end

---@param payload table
---@param opts? table
---@return table|nil, string|nil
function Runtime:start_prompt(payload, opts)
  opts = opts or {}
  local client, client_err = self:ensure_client()
  if not client then
    self:set_status("failed")
    return nil, client_err
  end

  local images, att_err = thread_attachments.prepare_send(payload.attachments, self.model_input)
  if att_err then
    return nil, att_err
  end

  local th = self.thread
  local built = thread_queue.build_outbound_payload(th, payload.text, {
    include_handoff = true,
    frozen_snapshot = payload.frozen_snapshot,
  })
  local injecting_handoff = built.handoff_text ~= nil
  local prompt_text = built.wire_text
  local folded_system_ids = built.folded_system_ids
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

  self.run_gen = self.run_gen + 1
  local gen = self.run_gen
  self.pi_streaming = true
  self.turn_had_tool_calls = false
  self.ignoring_aborted_turn = false
  self.ignoring_expects_settled = false
  self.in_flight_prompt_text = prompt_text
  self.in_flight_system_ids = folded_system_ids
  local delivery_id = util.non_empty(payload.delivery_id) or ("d-" .. util.unique_token())
  self.active_turn = nil
  append_active_turn(self, delivery_id, "prompt", payload.comment_ids, payload.comment_dispatches)
  self.tracker = agent.new_settlement_tracker({
    expects_agent_settled = self.client_expects_settled,
    active = true,
  })

  local delivery = {
    id = delivery_id,
    client = client,
    gen = gen,
    state = "submitted",
    disposition = nil,
    error = nil,
    returned = false,
    injecting_handoff = injecting_handoff,
    comment_ids = vim.deepcopy(payload.comment_ids or {}),
    comment_dispatches = vim.deepcopy(payload.comment_dispatches or {}),
    refs = vim.deepcopy(payload.refs or {}),
    dedupe_key = payload.dedupe_key,
    metadata = type(payload.metadata) == "table" and vim.deepcopy(payload.metadata) or nil,
  }
  self.in_flight_prompt_meta = {
    delivery_id = delivery.id,
    dedupe_key = delivery.dedupe_key,
    refs = delivery.refs,
    comment_ids = delivery.comment_ids,
    comment_dispatches = delivery.comment_dispatches,
    metadata = delivery.metadata,
  }
  self.in_flight_prompt = delivery
  self:set_status("running")

  local function emit_prompt_outcome(outcome, extra)
    extra = extra or {}
    return thread_queue_ops.emit_delivery_outcome(th, nil, "prompt", outcome, {
      client_id = client.id,
      delivery_id = delivery.id,
      disposition = extra.disposition,
      reason = extra.reason,
      dedupe_key = delivery.dedupe_key,
      refs = delivery.refs,
      comment_ids = delivery.comment_ids,
      comment_dispatches = delivery.comment_dispatches,
      metadata = delivery.metadata,
    }, self.hooks)
  end

  local req_id, write_err = client:prompt(prompt_text, images, function(ok, data, rpc_err)
    if self.client ~= client or self.run_gen ~= gen or self.in_flight_prompt ~= delivery then
      return
    end
    if not ok then
      delivery.state = "rejected"
      delivery.error = rpc_err or "prompt failed"
      self.pi_streaming = false
      self.turn_had_tool_calls = false
      self.in_flight_prompt = nil
      self.in_flight_prompt_text = nil
      self.in_flight_prompt_meta = nil
      self.in_flight_system_ids = nil
      self.active_turn = nil
      if self.tracker then
        self.tracker:mark_settled()
      end
      thread_ui_requests.clear_thread(th, self, "prompt_rejected")
      local cb_errs = {}
      if
        delivery.returned
        and type(delivery.comment_dispatches) == "table"
        and #delivery.comment_dispatches > 0
        and type(self.hooks.on_comment_rollback) == "function"
      then
        local ok_rb, rb_err = pcall(self.hooks.on_comment_rollback, th, delivery.comment_dispatches)
        if not ok_rb then
          table.insert(cb_errs, tostring(rb_err))
        elseif type(rb_err) == "table" and #rb_err > 0 then
          for _, e in ipairs(rb_err) do
            table.insert(cb_errs, tostring(e))
          end
        end
      end
      self.hooks.on_event({
        type = "prompt_rejected",
        thread_id = th.id,
        delivery_id = delivery.id,
        error = delivery.error,
      })
      for _, e in ipairs(emit_prompt_outcome("rejected", { reason = delivery.error })) do
        table.insert(cb_errs, e)
      end
      if #cb_errs > 0 then
        thread_queue_ops.persist_and_track(
          th,
          "prompt_rejected",
          { delivery.id },
          cb_errs,
          self.hooks
        )
      end
      self:set_status("failed")
      self.hooks.on_event({
        type = "error",
        thread_id = th.id,
        delivery_id = delivery.id,
        error = delivery.error,
      })
      return
    end

    local disp = agent.prompt_disposition(data)
    delivery.disposition = disp or "started"
    if disp == "handled" then
      delivery.state = "handled"
      self.pi_streaming = false
      self.turn_had_tool_calls = false
      self.in_flight_prompt = nil
      self.in_flight_prompt_text = nil
      self.in_flight_prompt_meta = nil
      self.in_flight_system_ids = nil
      self.active_turn = nil
      if self.tracker then
        self.tracker:mark_settled()
      end
      thread_ui_requests.clear_thread(th, self, "handled")
      fire_accepted()
      self.hooks.on_event({
        type = "prompt_accepted",
        thread_id = th.id,
        delivery_id = delivery.id,
        disposition = "handled",
      })
      local out_errs = emit_prompt_outcome("handled", { disposition = "handled" })
      if #out_errs > 0 then
        thread_queue_ops.persist_and_track(
          th,
          "prompt_handled",
          { delivery.id },
          out_errs,
          self.hooks
        )
      end
      if th.status == "running" or th.status == "needs_input" then
        self:set_status("idle")
      end
      return
    end

    delivery.state = "accepted"
    self.in_flight_prompt = nil
    fire_accepted()
    if disp == "started" or disp == "queued" then
      self.client_expects_settled = true
      if self.tracker then
        self.tracker:mark_expects_agent_settled()
      end
    end
    self.hooks.on_event({
      type = "prompt_accepted",
      thread_id = th.id,
      delivery_id = delivery.id,
      disposition = delivery.disposition,
    })
    local out_errs = emit_prompt_outcome("accepted", { disposition = delivery.disposition })
    if delivery.injecting_handoff then
      th.handoff_injected = true
      thread_queue_ops.persist_and_track(
        th,
        "prompt_accepted",
        { delivery.id },
        out_errs,
        self.hooks
      )
    elseif #out_errs > 0 then
      thread_queue_ops.persist_and_track(
        th,
        "prompt_accepted",
        { delivery.id },
        out_errs,
        self.hooks
      )
    end
  end)

  if not req_id then
    self.pi_streaming = false
    self.turn_had_tool_calls = false
    self.in_flight_prompt = nil
    self.in_flight_prompt_text = nil
    self.in_flight_prompt_meta = nil
    self.in_flight_system_ids = nil
    self.active_turn = nil
    if self.tracker then
      self.tracker:mark_settled()
    end
    self:set_status("failed")
    return nil, write_err
  end

  local ack_ms = tonumber(opts.ack_timeout_ms) or DEFAULT_PROMPT_ACK_MS
  if ack_ms > 0 and delivery.state == "submitted" then
    vim.wait(ack_ms, function()
      return delivery.state ~= "submitted"
        or self.run_gen ~= gen
        or self.client ~= client
        or th.status == "needs_input"
        or thread_ui_requests.has_pending(th, self)
    end, 5)
  end
  delivery.returned = true

  if delivery.state == "rejected" then
    return nil, delivery.error
  end
  if delivery.state == "handled" then
    return {
      queued = false,
      immediate = true,
      delivery_id = delivery.id,
      submitted = true,
      accepted = true,
      status = "handled",
      disposition = "handled",
      frozen_snapshot = payload.frozen_snapshot,
      context_summary = built.context_summary,
    },
      nil
  end
  if delivery.state == "accepted" then
    local is_queued = delivery.disposition == "queued"
    return {
      queued = is_queued,
      immediate = not is_queued,
      delivery_id = delivery.id,
      submitted = true,
      accepted = true,
      status = is_queued and "queued" or "accepted",
      disposition = delivery.disposition,
      frozen_snapshot = payload.frozen_snapshot,
      context_summary = built.context_summary,
    },
      nil
  end

  local awaiting = th.status == "needs_input" or thread_ui_requests.has_pending(th, self)
  return {
    queued = false,
    immediate = true,
    delivery_id = delivery.id,
    submitted = true,
    accepted = false,
    status = awaiting and "awaiting_input" or "submitted",
    awaiting_input = awaiting or nil,
    frozen_snapshot = payload.frozen_snapshot,
    context_summary = built.context_summary,
  },
    nil
end

---@param clear_pi_queue boolean
---@param opts? { cancel_pending_ui?: boolean, cancel_reason?: string }
---@return PideClearQueueResult
function Runtime:abort(clear_pi_queue, opts)
  opts = opts or {}
  local th = self.thread
  local client = self.client
  local was_active = th.status == "running" or th.status == "needs_input"
  local expects_settled = self.tracker ~= nil and self.tracker.expects_agent_settled == true
  local clear_res = clear_pi_queue
      and thread_queue_ops.clear_remote_queue(client, {
        require_client = (was_active or self.pi_streaming) and client ~= nil,
      })
    or { ok = true, status = "cleared" }
  if not client or not client:is_alive() then
    thread_ui_requests.clear_thread(th, self, opts.cancel_reason or "aborted")
    return clear_res
  end
  self.run_gen = self.run_gen + 1
  self.pi_streaming = false
  self.turn_had_tool_calls = false
  self.in_flight_prompt = nil
  self.in_flight_prompt_text = nil
  self.in_flight_prompt_meta = nil
  self.in_flight_system_ids = nil
  self.active_turn = nil
  if self.tracker then
    self.tracker:mark_settled()
  end
  self.ignoring_aborted_turn = was_active
  self.ignoring_expects_settled = was_active and expects_settled
  self.abort_settled = not was_active

  local abort_done = false
  client:abort(function()
    abort_done = true
  end)
  -- Send cancel replies after abort so dialogs without an AbortSignal unblock cleanly.
  thread_ui_requests.clear_thread(th, self, opts.cancel_reason or "aborted", {
    cancel_remote = opts.cancel_pending_ui == true,
  })
  vim.wait(1000, function()
    return abort_done
  end, 10)
  if was_active then
    -- Wait for the aborted turn's trailing settlement so a following prompt cannot race it.
    vim.wait(500, function()
      return self.abort_settled
    end, 10)
  end
  self.ignoring_aborted_turn = false
  self.ignoring_expects_settled = false
  return clear_res
end

---@return boolean, string|nil
function Runtime:compact()
  local th = self.thread
  local client, client_err = self:ensure_client()
  if not client then
    return false, client_err
  end
  if th.status == "running" or th.status == "needs_input" then
    -- Abort and settle the active run before compact so failed compact never leaks busy/running.
    self:abort(false, { cancel_pending_ui = true, cancel_reason = "compact" })
    self:set_status("idle")
  end
  local ok_c, c_err = client:call_sync("compact", 5000)
  if not ok_c then
    return false, c_err
  end
  thread_usage.refresh_sync(th, client, self.hooks.on_event, 3000)
  return true, nil
end

---@class PideEphemeralOpts
---@field prompt string
---@field cwd? string
---@field provider? string
---@field model? string
---@field thinking? string
---@field timeout_ms? integer
---@field command? string|string[]

---@class PideEphemeralResult
---@field ok boolean
---@field text? string
---@field reason? "spawn_error"|"rpc_error"|"exit_error"|"empty_output"|"timeout"|"cancelled"
---@field error? string
---@field cancelled? boolean
---@field handled? boolean

local function ephemeral_cancelled()
  return { ok = false, reason = "cancelled", cancelled = true, error = "cancelled" }
end

local function ephemeral_timeout()
  return { ok = false, reason = "timeout", error = "timeout" }
end

local function create_ephemeral_collector()
  local collector = {
    done = false,
    handled = false,
    stream_text = "",
    final_text = "",
    event_err = nil,
    event_reason = nil,
    prompt_err = nil,
    exited = false,
    exit_code = nil,
    tracker = agent.new_settlement_tracker({ active = true }),
  }

  function collector.on_event(ev)
    if type(ev) ~= "table" or collector.done then
      return
    end
    if ev.type == "agent_start" then
      collector.stream_text = ""
    elseif ev.type == "message_update" and type(ev.assistantMessageEvent) == "table" then
      local sub = ev.assistantMessageEvent
      if sub.type == "text_delta" and type(sub.delta) == "string" then
        collector.stream_text = collector.stream_text .. sub.delta
      end
    elseif ev.type == "message_end" and type(ev.message) == "table" then
      if ev.message.role == "assistant" and ev.message.stopReason ~= "error" then
        local text = transcript.extract_text(ev.message.content)
        if text ~= "" then
          collector.final_text = text
        end
      end
    end

    local obs = collector.tracker:observe(ev)
    if obs.settled then
      if obs.error ~= nil then
        collector.event_err = obs.error
        collector.event_reason = "rpc_error"
      elseif obs.aborted then
        collector.event_err = "aborted"
        collector.event_reason = "cancelled"
      end
      collector.done = true
    end
  end

  function collector.on_exit(res)
    collector.exited = true
    collector.exit_code = res and res.code or nil
    if not collector.done then
      collector.tracker:mark_settled()
      collector.event_err = collector.event_err
        or string.format("agent exited (code=%s)", tostring(collector.exit_code))
      collector.event_reason = collector.event_reason or "exit_error"
      collector.done = true
    end
  end

  return collector
end

local function is_exit_rpc_error(rpc_err, exited)
  if rpc_err == nil then
    return exited
  end
  if type(rpc_err) ~= "string" then
    return false
  end
  return rpc_err == "agent process is not running"
    or rpc_err == "client stopped"
    or rpc_err:match("^agent exited") ~= nil
end

local function map_rpc_failure(collector, rpc_err, fallback_label)
  if rpc_err == "rpc cancelled" then
    return ephemeral_cancelled()
  end
  if rpc_err == "rpc timeout" then
    return ephemeral_timeout()
  end
  local is_exit = is_exit_rpc_error(rpc_err, collector.exited)
  return {
    ok = false,
    reason = is_exit and "exit_error" or "rpc_error",
    error = (is_exit and collector.event_err) or rpc_err or fallback_label,
  }
end

local function call_with_budget(client, method, remaining_ms, ...)
  local rem = remaining_ms()
  if rem <= 0 then
    return nil, "rpc timeout"
  end
  return client:call_sync(method, rem, ...)
end

local function run_ephemeral_turn(client, collector, prompt, target, remaining_ms)
  local state, st_err = call_with_budget(client, "get_state", remaining_ms)
  if not state then
    return map_rpc_failure(collector, st_err, "get_state failed")
  end

  if type(state) == "table" and target.provider and target.model then
    local cur_model = type(state.model) == "table" and state.model or {}
    if cur_model.provider ~= target.provider or cur_model.id ~= target.model then
      local m_ok, m_err =
        call_with_budget(client, "set_model", remaining_ms, target.provider, target.model)
      if not m_ok then
        return map_rpc_failure(collector, m_err, "set_model failed")
      end
    end
  end

  if type(state) == "table" and target.thinking and state.thinkingLevel ~= target.thinking then
    local t_ok, t_err =
      call_with_budget(client, "set_thinking_level", remaining_ms, target.thinking)
    if not t_ok then
      return map_rpc_failure(collector, t_err, "set_thinking_level failed")
    end
  end

  if remaining_ms() <= 0 then
    return ephemeral_timeout()
  end
  local req_id, write_err = client:prompt(prompt, function(ok, data, rpc_err)
    if collector.done then
      return
    end
    if not ok then
      collector.prompt_err = rpc_err or "prompt failed"
      collector.tracker:mark_settled()
      collector.done = true
      return
    end
    local disp = agent.prompt_disposition(data)
    if disp == "handled" then
      collector.handled = true
      collector.tracker:mark_settled()
      collector.done = true
    elseif disp == "started" or disp == "queued" then
      collector.tracker:mark_expects_agent_settled()
    end
  end)
  if not req_id then
    return map_rpc_failure(collector, write_err, "prompt failed")
  end

  local ok_wait, wait_reason = true, nil
  if not collector.done then
    local rem = remaining_ms()
    if rem <= 0 then
      return ephemeral_timeout()
    end
    ok_wait, wait_reason = vim.wait(rem, function()
      return collector.done
    end, 15)
  end

  if wait_reason == -2 then
    return ephemeral_cancelled()
  end
  if not collector.done or not ok_wait then
    return ephemeral_timeout()
  end
  if collector.prompt_err then
    return map_rpc_failure(collector, collector.prompt_err, "prompt failed")
  end
  if collector.event_err then
    if collector.event_reason == "cancelled" then
      return ephemeral_cancelled()
    end
    return {
      ok = false,
      reason = collector.event_reason or (collector.exited and "exit_error" or "rpc_error"),
      error = collector.event_err,
    }
  end
  if collector.handled then
    return { ok = true, text = "", handled = true }
  end

  local reply =
    vim.trim(collector.final_text ~= "" and collector.final_text or collector.stream_text)
  if reply == "" then
    return { ok = false, reason = "empty_output", error = "empty response" }
  end

  return { ok = true, text = reply }
end

---@param opts PideEphemeralOpts
---@return PideEphemeralResult
function M.run_ephemeral(opts)
  opts = opts or {}
  local prompt = type(opts.prompt) == "string" and opts.prompt or ""
  local cwd = util.non_empty(opts.cwd) or vim.fn.getcwd()
  local provider = util.non_empty(opts.provider)
  local model = util.non_empty(opts.model)
  local thinking = util.non_empty(opts.thinking)
  local raw_timeout = tonumber(opts.timeout_ms)
  local timeout_ms = raw_timeout ~= nil and math.max(0, raw_timeout) or DEFAULT_EPHEMERAL_TIMEOUT_MS
  local deadline = uv.now() + timeout_ms
  local function remaining_ms()
    return math.max(0, deadline - uv.now())
  end

  local collector = create_ephemeral_collector()
  local raw_cmd = opts.command or (config.get().agent and config.get().agent.command) or { "pi" }
  local cmd = config.normalize_command(raw_cmd)
  -- Always run session-less and tool-less so ephemeral calls never persist under `.pide/`.
  local client, spawn_err = agent.spawn({
    command = cmd,
    cwd = cwd,
    no_session = true,
    no_tools = true,
    provider = provider,
    model = model,
    thinking = thinking,
    on_event = collector.on_event,
    on_exit = collector.on_exit,
  })
  if not client then
    return {
      ok = false,
      reason = "spawn_error",
      error = spawn_err or "failed to spawn Pi",
    }
  end

  local ok_run, result_or_err = pcall(run_ephemeral_turn, client, collector, prompt, {
    provider = provider,
    model = model,
    thinking = thinking,
  }, remaining_ms)

  pcall(client.stop, client, { grace_ms = 50, term_ms = 100 })

  if not ok_run then
    return {
      ok = false,
      reason = collector.exited and "exit_error" or "rpc_error",
      error = tostring(result_or_err or "ephemeral run failed"),
    }
  end
  return result_or_err
end

---@param thread_id string
---@param opts? { stop_idle_client?: boolean }
function M.drop(thread_id, opts)
  thread_ui_requests.drop_thread(thread_id)
  local rt = runtimes[thread_id]
  if rt then
    local client = rt.client
    rt:detach_client()
    runtimes[thread_id] = nil
    if opts and opts.stop_idle_client and client then
      pcall(client.stop, client, { grace_ms = 50, term_ms = 100 })
    end
  end
end

function M.reset()
  thread_ui_requests.reset()
  for _, rt in pairs(runtimes) do
    local client = rt.client
    rt:detach_client()
    if client then
      pcall(client.stop, client, { grace_ms = 50, term_ms = 100 })
    end
  end
  if running_count > 0 then
    adjust_busy(-running_count)
  end
  runtimes = {}
  running_count = 0
end

return M
