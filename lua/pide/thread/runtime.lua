--- Per-thread Pi RPC runtime, ephemeral runner, event state machine, and abort fencing.
local agent = require("pide.transport_pi")
local config = require("pide.config")
local system_delivery = require("pide.thread.system_delivery")
local thread_attachments = require("pide.thread.attachments")
local thread_pi_subagents = require("pide.thread.pi_subagents")
local thread_plan = require("pide.thread.plan")
local thread_queue = require("pide.thread.queue")
local thread_store = require("pide.thread.store")
local thread_ui_requests = require("pide.thread.ui_requests")
local thread_usage = require("pide.thread.usage")
local transcript = require("pide.thread.transcript")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local uv = vim.uv

local DEFAULT_EPHEMERAL_TIMEOUT_MS = 15000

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
      seen_entries = {},
      stream_text = "",
      stream_thinking = "",
      last_usage = nil,
      last_stop_reason = nil,
      model_input = nil,
      active_turn = nil,
      in_flight_prompt_text = nil,
      in_flight_system_ids = nil,
      run_gen = 0,
      pi_streaming = false,
      ignoring_aborted_turn = false,
      abort_settled = true,
      reconciling = false,
      reconcile_waiters = {},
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
end

function Runtime:refresh_workspace_files(rel_path)
  local ws = workspace.get(self.thread.ws_id)
  if not ws then
    return
  end
  if type(rel_path) == "string" and rel_path ~= "" then
    local target = util.is_abs_path(rel_path) and rel_path or (ws.root .. "/" .. rel_path)
    workspace.refresh_external_changes({ target })
  else
    workspace.refresh_external_changes(ws.root)
  end
end

function Runtime:reconcile_async(on_done)
  if not self.client or not self.client:is_alive() then
    if on_done then
      on_done()
    end
    return
  end
  if on_done then
    table.insert(self.reconcile_waiters, on_done)
  end
  -- Serialize overlapping turn_end/agent_end reconciliations into one in-flight get_entries RPC.
  if self.reconciling then
    return
  end
  self.reconciling = true
  local th = self.thread
  self.client:get_entries(th.leaf_entry_id, function(ok, data)
    self.reconciling = false
    if ok and type(data) == "table" then
      transcript.apply_entries(th, self.seen_entries, data.entries, data.leafId)
      thread_pi_subagents.observe_entries(th.id, data.entries, self.hooks.on_event)
      self.hooks.on_persist(th.ws_id)
    end
    local waiters = self.reconcile_waiters
    self.reconcile_waiters = {}
    for _, cb in ipairs(waiters) do
      pcall(cb)
    end
  end)
end

function Runtime:finish_turn()
  if self.ignoring_aborted_turn then
    return
  end
  local th = self.thread
  local gen = self.run_gen
  local client = self.client
  local turn_meta = self.active_turn or {}
  local final_text = self.stream_text
  local usage = self.last_usage
  local stop_reason = self.last_stop_reason
  self.active_turn = nil
  self.stream_text = ""
  self.stream_thinking = ""
  self.last_usage = nil
  self.last_stop_reason = nil

  self:reconcile_async(function()
    if self.run_gen ~= gen then
      return
    end
    local last_msg = th.messages[#th.messages]
    if final_text == "" and last_msg and last_msg.role == "assistant" then
      final_text = last_msg.text
    end
    self.hooks.on_turn_complete(th, {
      text = final_text,
      entry_id = last_msg and last_msg.entry_id or th.leaf_entry_id,
      usage = usage,
      stop_reason = stop_reason,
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
      -- Match the unqueued initial prompt first so an identical queued item is not dropped early.
      if self.in_flight_prompt_text ~= nil and self.in_flight_prompt_text == text then
        local folded_ids = self.in_flight_system_ids
        self.in_flight_prompt_text = nil
        self.in_flight_system_ids = nil
        if system_delivery.confirm_delivered(th, folded_ids) > 0 then
          self.hooks.on_persist(th.ws_id)
          self.hooks.on_event({ type = "queue_changed", thread_id = th.id })
        end
      else
        local consumed = thread_queue.pop_matching(th, text)
        if consumed then
          if consumed.wire_text == text then
            system_delivery.confirm_delivered(th, consumed.folded_system_ids)
          end
          self.active_turn = {
            comment_ids = consumed.comment_ids,
            comment_dispatches = consumed.comment_dispatches,
          }
          self.hooks.on_persist(th.ws_id)
          self.hooks.on_event({
            type = "queue_changed",
            thread_id = th.id,
            consumed_comment_ids = consumed.comment_ids,
          })
        end
      end
    elseif role == "assistant" then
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
      if ev.message.stopReason == "error" then
        th.pending_ui_request = nil
        self:set_status("failed")
        self.hooks.on_event({
          type = "error",
          thread_id = th.id,
          error = ev.message.errorMessage or "assistant error",
        })
      end
    end
  end
end

function Runtime:handle_event(ev)
  local th = self.thread
  local ev_type = ev.type

  if
    th.status == "needs_input"
    and (
      ev_type == "message_update"
      or ev_type == "message_end"
      or ev_type == "turn_end"
      or ev_type == "tool_execution_start"
    )
  then
    th.pending_ui_request = nil
    self:set_status("running")
    if self.hooks.on_needs_input_resumed then
      self.hooks.on_needs_input_resumed(th, self)
    end
  end

  if ev_type == "agent_start" then
    self.pi_streaming = true
    self.stream_text = ""
    self.stream_thinking = ""
    self.last_usage = nil
    self.last_stop_reason = nil
    if th.status ~= "running" then
      self:set_status("running")
    end
    self.hooks.on_event({ type = "agent_start", thread_id = th.id })
  elseif ev_type == "message_update" or ev_type == "message_end" then
    self:handle_message_event(ev)
  elseif ev_type == "turn_end" then
    self:finish_turn()
    self.hooks.on_event({ type = "turn_end", thread_id = th.id })
  elseif ev_type == "tool_execution_start" then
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
  elseif ev_type == "extension_ui_request" then
    thread_ui_requests.handle_event(self, ev)
  elseif ev_type == "aborted" then
    th.pending_ui_request = nil
    self.pi_streaming = false
    self.in_flight_prompt_text = nil
    self.in_flight_system_ids = nil
    self.hooks.on_event({ type = "aborted", thread_id = th.id })
  elseif ev_type == "agent_end" then
    th.pending_ui_request = nil
    -- Pi is already idle on agent_end; prevent concurrent send() from issuing idle steer/follow_up.
    self.pi_streaming = false
    self.in_flight_prompt_text = nil
    self.in_flight_system_ids = nil
    if self.ignoring_aborted_turn then
      self.ignoring_aborted_turn = false
      self.abort_settled = true
      return
    end
    local gen = self.run_gen
    local was_aborted = ev.aborted == true or self.last_stop_reason == "aborted"
    self:reconcile_async(function()
      self.abort_settled = true
      if self.run_gen ~= gen then
        return
      end
      if th.status == "running" or th.status == "needs_input" then
        local next_st = was_aborted and "idle" or (self.viewed and "idle" or "unread")
        self:set_status(next_st)
      end
      self.hooks.on_event({ type = "agent_end", thread_id = th.id })
    end)
  elseif ev_type == "error" then
    th.pending_ui_request = nil
    self.pi_streaming = false
    self.in_flight_prompt_text = nil
    self.in_flight_system_ids = nil
    self:set_status("failed")
    self.hooks.on_event({ type = "error", thread_id = th.id, error = ev.error or ev.message })
  end
end

function Runtime:detach_client()
  if self.client_unsub then
    local unsub = self.client_unsub
    self.client_unsub = nil
    pcall(unsub)
  end
  self.client = nil
end

---@param client table
function Runtime:attach_client(client)
  if self.client == client and self.client_unsub then
    return
  end
  self:detach_client()
  local th = self.thread
  self.client = client
  self.client_unsub = client:subscribe({
    on_event = function(ev)
      self:handle_event(ev)
    end,
    on_error = function(msg)
      self.hooks.on_event({ type = "transport_error", thread_id = th.id, message = msg })
    end,
    on_exit = function(res)
      if self.client == client then
        self:detach_client()
      end
      self.pi_streaming = false
      self.in_flight_prompt_text = nil
      self.in_flight_system_ids = nil
      self.abort_settled = true
      th.pending_ui_request = nil
      if th.status == "running" or th.status == "needs_input" then
        self:set_status(res.code == 0 and "interrupted" or "failed")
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
  self.hooks.on_persist(th.ws_id)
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
---@return boolean, string|nil
function Runtime:start_prompt(payload)
  local client, client_err = self:ensure_client()
  if not client then
    self:set_status("failed")
    return false, client_err
  end

  local images, att_err = thread_attachments.prepare_send(payload.attachments, self.model_input)
  if att_err then
    return false, att_err
  end

  local th = self.thread
  local base_text = thread_plan.attach_snapshot(th.plan, payload.text)
  local injecting_handoff = type(th.handoff_context) == "string"
    and vim.trim(th.handoff_context) ~= ""
    and th.handoff_injected ~= true
  if injecting_handoff then
    base_text = th.handoff_context .. "\n\n---\n\n" .. base_text
  end
  local prompt_text, folded_system_ids =
    system_delivery.fold_message(th, payload.text, base_text, nil)

  self.run_gen = self.run_gen + 1
  self.pi_streaming = true
  self.ignoring_aborted_turn = false
  self.in_flight_prompt_text = prompt_text
  self.in_flight_system_ids = folded_system_ids
  self.active_turn = {
    comment_ids = payload.comment_ids,
    comment_dispatches = payload.comment_dispatches,
  }
  self:set_status("running")

  local ok_p, p_err = client:call_sync("prompt", 5000, prompt_text, images)
  if not ok_p then
    self.pi_streaming = false
    self.in_flight_prompt_text = nil
    self.in_flight_system_ids = nil
    self.active_turn = nil
    self:set_status("failed")
    return false, p_err
  end
  if type(ok_p) == "table" and ok_p.disposition == "handled" then
    self.pi_streaming = false
    self.in_flight_prompt_text = nil
    self.in_flight_system_ids = nil
    self.active_turn = nil
    self:set_status("idle")
    return true, nil
  end
  if injecting_handoff then
    th.handoff_injected = true
    self.hooks.on_persist(th.ws_id)
  end
  return true, nil
end

---@param clear_pi_queue boolean
---@return PideClearQueueResult
function Runtime:abort(clear_pi_queue)
  local th = self.thread
  local client = self.client
  local was_active = th.status == "running" or th.status == "needs_input"
  local clear_res = clear_pi_queue
      and thread_queue.clear_remote_queue(client, {
        require_client = (was_active or self.pi_streaming) and client ~= nil,
      })
    or { ok = true, status = "cleared" }
  if not client or not client:is_alive() then
    return clear_res
  end
  self.run_gen = self.run_gen + 1
  self.pi_streaming = false
  self.in_flight_prompt_text = nil
  self.in_flight_system_ids = nil
  self.active_turn = nil
  self.ignoring_aborted_turn = was_active
  self.abort_settled = not was_active
  client:call_sync("abort", 1000)
  if was_active then
    -- Wait for the aborted turn's trailing agent_end so a following prompt cannot race it.
    vim.wait(500, function()
      return self.abort_settled
    end, 10)
  end
  self.ignoring_aborted_turn = false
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
    self:abort(false)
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

local function ephemeral_cancelled()
  return { ok = false, reason = "cancelled", cancelled = true, error = "cancelled" }
end

local function ephemeral_timeout()
  return { ok = false, reason = "timeout", error = "timeout" }
end

local function create_ephemeral_collector()
  local collector = {
    done = false,
    stream_text = "",
    final_text = "",
    event_err = nil,
    event_reason = nil,
    exited = false,
    exit_code = nil,
  }

  function collector.on_event(ev)
    if type(ev) ~= "table" then
      return
    end
    if ev.type == "message_update" and type(ev.assistantMessageEvent) == "table" then
      local sub = ev.assistantMessageEvent
      if sub.type == "text_delta" and type(sub.delta) == "string" then
        collector.stream_text = collector.stream_text .. sub.delta
      end
    elseif ev.type == "message_end" and type(ev.message) == "table" then
      if ev.message.role == "assistant" then
        if ev.message.stopReason == "error" then
          collector.event_err = ev.message.errorMessage or "assistant error"
          collector.event_reason = "rpc_error"
          collector.done = true
        else
          local text = transcript.extract_text(ev.message.content)
          if text ~= "" then
            collector.final_text = text
          end
        end
      end
    elseif ev.type == "agent_end" then
      collector.done = true
    elseif ev.type == "error" then
      collector.event_err = ev.error or ev.message or "pi error"
      collector.event_reason = "rpc_error"
      collector.done = true
    end
  end

  function collector.on_exit(res)
    collector.exited = true
    collector.exit_code = res and res.code or nil
    if not collector.done then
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

  local ok_p, p_err = call_with_budget(client, "prompt", remaining_ms, prompt)
  if not ok_p then
    return map_rpc_failure(collector, p_err, "prompt failed")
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
  if collector.event_err then
    return {
      ok = false,
      reason = collector.event_reason or (collector.exited and "exit_error" or "rpc_error"),
      error = collector.event_err,
    }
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
function M.drop(thread_id)
  local rt = runtimes[thread_id]
  if rt then
    rt:detach_client()
    runtimes[thread_id] = nil
  end
end

function M.reset()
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
