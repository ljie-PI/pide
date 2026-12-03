--- Per-thread Pi RPC runtime, event state machine, busy/Progress reporting, and abort fencing.
local agent = require("pide.agent")
local buffer_guard = require("pide.buffer_guard")
local config = require("pide.config")
local thread_queue = require("pide.thread_queue")
local thread_store = require("pide.thread_store")
local transcript = require("pide.transcript")
local workspace = require("pide.workspace")

local M = {}

local INTERACTIVE_UI_METHODS = {
  confirm = true,
  select = true,
  input = true,
  editor = true,
}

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
      seen_entries = {},
      stream_text = "",
      stream_thinking = "",
      last_usage = nil,
      last_stop_reason = nil,
      active_turn = nil,
      in_flight_prompt_text = nil,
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
    local target = vim.startswith(rel_path, "/") and rel_path or (ws.root .. "/" .. rel_path)
    buffer_guard.refresh_external_changes({ target })
  else
    buffer_guard.refresh_external_changes(ws.root)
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
        self.in_flight_prompt_text = nil
      else
        local consumed = thread_queue.pop_matching(th, text)
        if consumed then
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
    self.hooks.on_event({
      type = "tool_execution_start",
      thread_id = th.id,
      tool_call_id = ev.toolCallId,
      tool_name = ev.toolName,
      args = ev.args,
    })
  elseif ev_type == "tool_execution_end" then
    local path = type(ev.result) == "table" and ev.result.path or nil
    self:refresh_workspace_files(path)
    self.hooks.on_event({
      type = "tool_execution_end",
      thread_id = th.id,
      tool_call_id = ev.toolCallId,
      tool_name = ev.toolName,
      result = ev.result,
      is_error = ev.isError == true,
    })
  elseif ev_type == "extension_ui_request" and INTERACTIVE_UI_METHODS[ev.method] then
    th.pending_ui_request = ev
    self:set_status("needs_input")
    self.hooks.on_event({ type = "needs_input", thread_id = th.id, request = ev })
  elseif ev_type == "aborted" then
    th.pending_ui_request = nil
    self.pi_streaming = false
    self.hooks.on_event({ type = "aborted", thread_id = th.id })
  elseif ev_type == "agent_end" then
    th.pending_ui_request = nil
    -- Pi is already idle on agent_end; prevent concurrent send() from issuing idle steer/follow_up.
    self.pi_streaming = false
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
      if th.status == "running" then
        local next_st = was_aborted and "idle" or (self.viewed and "idle" or "unread")
        self:set_status(next_st)
      end
      self.hooks.on_event({ type = "agent_end", thread_id = th.id })
    end)
  elseif ev_type == "error" then
    th.pending_ui_request = nil
    self.pi_streaming = false
    self:set_status("failed")
    self.hooks.on_event({ type = "error", thread_id = th.id, error = ev.error or ev.message })
  end
end

---@param client table
function Runtime:attach_client(client)
  local th = self.thread
  self.client = client
  client.on_event = function(ev)
    self:handle_event(ev)
  end
  client.on_error = function(msg)
    self.hooks.on_event({ type = "transport_error", thread_id = th.id, message = msg })
  end
  client.on_exit = function(res)
    if self.client == client then
      self.client = nil
    end
    self.pi_streaming = false
    self.abort_settled = true
    th.pending_ui_request = nil
    if th.status == "running" or th.status == "needs_input" then
      self:set_status(res.code == 0 and "interrupted" or "failed")
    end
  end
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
  if thread_store.is_workspace_read_only(th.ws_id) then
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
    client:stop()
    self.client = nil
    return nil, st_err
  end
  self:sync_state_fields(state)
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

  local th = self.thread
  local prompt_text = payload.text
  local injecting_handoff = type(th.handoff_context) == "string"
    and vim.trim(th.handoff_context) ~= ""
    and th.handoff_injected ~= true
  if injecting_handoff then
    prompt_text = th.handoff_context .. "\n\n---\n\n" .. payload.text
  end

  self.run_gen = self.run_gen + 1
  self.pi_streaming = true
  self.ignoring_aborted_turn = false
  self.in_flight_prompt_text = prompt_text
  self.active_turn = {
    comment_ids = payload.comment_ids,
    comment_dispatches = payload.comment_dispatches,
  }
  self:set_status("running")

  local ok_p, p_err = client:call_sync("prompt", 5000, prompt_text)
  if not ok_p then
    self.pi_streaming = false
    self.in_flight_prompt_text = nil
    self.active_turn = nil
    self:set_status("failed")
    return false, p_err
  end
  if injecting_handoff then
    th.handoff_injected = true
    self.hooks.on_persist(th.ws_id)
  end
  return true, nil
end

---@param clear_pi_queue boolean
function Runtime:abort(clear_pi_queue)
  local th = self.thread
  local client = self.client
  if not client or not client:is_alive() then
    return
  end
  local was_active = th.status == "running" or th.status == "needs_input"
  if clear_pi_queue then
    client:call_sync("clear_queue", 1000)
  end
  self.run_gen = self.run_gen + 1
  self.pi_streaming = false
  self.in_flight_prompt_text = nil
  self.active_turn = nil
  self.ignoring_aborted_turn = was_active
  self.abort_settled = not was_active
  client:call_sync("abort", 1000)
  if was_active then
    -- Wait for the aborted turn's trailing agent_end so a following prompt cannot race it.
    vim.wait(500, function()
      return self.abort_settled
    end, 10)
    self.ignoring_aborted_turn = false
  end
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
  return true, nil
end

function M.reset()
  for _, rt in pairs(runtimes) do
    if rt.client then
      pcall(rt.client.stop, rt.client, { grace_ms = 50, term_ms = 100 })
    end
  end
  if running_count > 0 then
    adjust_busy(-running_count)
  end
  runtimes = {}
  running_count = 0
end

return M
