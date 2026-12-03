--- Thread lifecycle, run control, unified queue rollback, and workspace recovery (ADR-0001/0002).
local agent = require("pide.agent")
local config = require("pide.config")
local process = require("pide.process")
local thread_fork = require("pide.thread_fork")
local thread_queue = require("pide.thread_queue")
local thread_runtime = require("pide.thread_runtime")
local thread_store = require("pide.thread_store")
local transcript = require("pide.transcript")
local transcript_format = require("pide.transcript_format")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local uv = vim.uv

local DEFAULT_EPHEMERAL_TIMEOUT_MS = 15000

M.THINKING_LEVELS = { "off", "minimal", "low", "medium", "high", "xhigh" }
M.PHASE1_HISTORY_FORK_ERR = thread_fork.PHASE1_HISTORY_FORK_ERR
M.resolve_fork_entry_id = thread_fork.resolve_fork_entry_id
M.transcript_format = {
  render_thread_lines = transcript_format.render_thread_lines,
  format_assistant_block = transcript_format.format_assistant_block,
  format_live_tools = transcript_format.format_live_tools,
  summarize_tool_result = transcript_format.summarize_tool_result,
}

local function non_empty(val)
  return type(val) == "string" and val ~= "" and val or nil
end

local threads = {}
local thread_order = {}
local thread_seq = 0
local event_listeners = {}
local turn_complete_listeners = {}
local comment_rollback_listeners = {}
local provider_wired = false

local function emit_event(ev)
  for _, fn in ipairs(event_listeners) do
    pcall(fn, ev)
  end
end

local function emit_turn_complete(th, turn_info)
  for _, fn in ipairs(turn_complete_listeners) do
    pcall(fn, th, turn_info)
  end
end

local function threads_in_workspace(ws_id)
  local list = {}
  for _, id in ipairs(thread_order) do
    local th = threads[id]
    if th and th.ws_id == ws_id then
      table.insert(list, th)
    end
  end
  return list
end

local function process_meta_for(th)
  local rt = thread_runtime.get(th.id)
  if rt and rt.client and rt.client:is_alive() then
    return rt.client:process_meta()
  end
  return nil
end

local function persist_workspace(ws_id)
  thread_store.save_workspace(ws_id, threads_in_workspace(ws_id), process_meta_for)
end

local runtime_hooks = {
  on_event = emit_event,
  on_turn_complete = emit_turn_complete,
  on_persist = persist_workspace,
}

local function runtime_for(th)
  return thread_runtime.for_thread(th, runtime_hooks)
end

local function wire_workspace_hooks(ws)
  if not provider_wired then
    provider_wired = true
    workspace.set_thread_status_provider(function(ws_id)
      local out = {}
      for _, th in ipairs(threads_in_workspace(ws_id)) do
        if th.status == "running" or th.status == "needs_input" or th.status == "unread" then
          table.insert(out, { id = th.id, title = th.title, status = th.status })
        end
      end
      return out
    end)
  end
  thread_store.wire_close_hook(ws, persist_workspace)
end

local function require_writable_thread(thread_id)
  local th = threads[thread_id]
  if not th then
    return nil, nil, "unknown thread: " .. tostring(thread_id)
  end
  if thread_store.is_workspace_read_only(th.ws_id) then
    return nil, nil, "read_only"
  end
  return th, runtime_for(th), nil
end

local function rollback_queued_items(th, items)
  local result = thread_queue.rollback_items(th, items, comment_rollback_listeners)
  if result.count > 0 then
    persist_workspace(th.ws_id)
  end
  return result
end

local function stop_and_drain(th, rt)
  th.pending_ui_request = nil
  rt:abort(true)
  local drained = thread_queue.drain_user_queues(th)
  local rolled = rollback_queued_items(th, drained)
  rt:set_status("idle")
  if #drained > 0 then
    emit_event({ type = "queue_changed", thread_id = th.id })
  end
  emit_event({ type = "aborted", thread_id = th.id })
  return rolled
end

local function register_thread(ws, spec, before_emit)
  wire_workspace_hooks(ws)

  thread_seq = thread_seq + 1
  -- Use a unique token so threads from separate workspaces/sessions never collide on restore.
  local id = spec.id or ("t-" .. util.unique_token())
  local th = thread_store.build_thread(
    ws,
    vim.tbl_extend("force", spec, {
      id = id,
      title = spec.title or ("Thread #" .. tostring(thread_seq)),
    })
  )

  threads[id] = th
  table.insert(thread_order, id)
  local rt = runtime_for(th)
  transcript.seed_seen(rt.seen_entries, th.messages, th.session_file)
  if type(before_emit) == "function" then
    before_emit(th, rt)
  end
  persist_workspace(ws.id)
  emit_event({ type = "thread_created", thread_id = th.id })
  return th
end

---@param opts? table
---@return table|nil, string|nil
function M.create(opts)
  opts = opts or {}
  local ws = opts.ws_id and workspace.get(opts.ws_id) or workspace.current()
  if not ws then
    return nil, "no active workspace available"
  end
  if thread_store.is_workspace_read_only(ws.id) then
    return nil, "read_only"
  end

  local cfg = config.get().agent or {}
  local opt_model = non_empty(opts.model)
  local opt_provider = non_empty(opts.provider)
  local model = opt_model or non_empty(cfg.model)
  -- Keep (provider, model) paired: an explicit model never inherits a mismatched default provider.
  local provider
  if opt_model ~= nil then
    provider = opt_provider
  else
    provider = opt_provider or non_empty(cfg.provider)
  end
  local thinking = non_empty(opts.thinking) or non_empty(cfg.thinking)

  local th = register_thread(ws, {
    id = opts.id,
    title = opts.title,
    parent_id = opts.parent_id,
    parent_ids = opts.parent_ids,
    fork_entry_id = opts.fork_entry_id,
    entry_lineage = opts.entry_lineage,
    origin = opts.origin,
    strategy = opts.strategy,
    source_refs = opts.source_refs,
    included_summary = opts.included_summary,
    excluded_notes = opts.excluded_notes,
    unresolved_conflicts = opts.unresolved_conflicts,
    assumptions = opts.assumptions,
    evidence_links = opts.evidence_links,
    target_workspace_id = opts.target_workspace_id,
    handoff_context = opts.handoff_context,
    handoff_injected = opts.handoff_injected,
    provider = provider,
    model = model,
    thinking = thinking,
    messages = opts.messages,
    composer_draft = opts.composer_draft,
    composer_refs = opts.composer_refs,
    plan = opts.plan,
    backend_session_id = opts.backend_session_id,
    session_file = opts.session_file,
    leaf_entry_id = opts.leaf_entry_id,
  })
  return th, nil
end

---@param thread_id string
---@param opts? table
---@return table|nil, string|nil
function M.fork(thread_id, opts)
  local source = threads[thread_id]
  if not source then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  local rt = thread_runtime.get(thread_id)
  local source_running = source.status == "running"
    or source.status == "needs_input"
    or (rt ~= nil and (rt.pi_streaming == true or rt.reconciling == true))
  return thread_fork.execute(source, opts, {
    register_thread = register_thread,
    source_running = source_running,
  })
end

---@param thread_id string
---@param input string|table
---@param opts? { steer?: boolean, mode?: "follow_up"|"steer" }
---@return table|nil, string|nil
function M.send(thread_id, input, opts)
  opts = opts or {}
  local th, rt, err = require_writable_thread(thread_id)
  if not th then
    return nil, err
  end

  local payload = thread_queue.normalize_input(input)
  if vim.trim(payload.text) == "" then
    return nil, "empty prompt"
  end
  if thread_queue.has_dedupe_key(th, payload.dedupe_key) then
    return nil, "duplicate_queue_item"
  end

  if th.status == "needs_input" then
    th.pending_ui_request = nil
    rt:abort(false)
    rt:set_status("idle")
  end

  -- If agent_end already made Pi idle while get_entries reconciliation finishes, wait and prompt.
  if th.status == "running" and not rt.pi_streaming then
    rt:wait_for_reconcile()
    if th.status == "running" and not rt.pi_streaming then
      rt:set_status("idle")
    end
  end

  if th.status == "running" and rt.pi_streaming then
    local lane = (opts.steer or opts.mode == "steer") and "steering" or "follow_up"
    local item = thread_queue.enqueue(th, lane, payload)
    if rt.client and rt.client:is_alive() then
      if lane == "steering" then
        rt.client:steer(item.text)
      else
        rt.client:follow_up(item.text)
      end
    end
    persist_workspace(th.ws_id)
    emit_event({ type = "queue_changed", thread_id = th.id })
    return { queued = true, lane = lane, item = item }, nil
  end

  -- Idle/unread/interrupted/failed: always use `prompt`, never idle `steer`/`follow_up` (ADR-0001).
  local ok_p, p_err = rt:start_prompt(payload)
  if not ok_p then
    return nil, p_err
  end
  return { queued = false, immediate = true }, nil
end

---@param thread_id string
---@param lane "steering"|"follow_up"
---@param index_or_id integer|string
---@return table|nil, string|nil
function M.withdraw_queue_item(thread_id, lane, index_or_id)
  local th, rt, err = require_writable_thread(thread_id)
  if not th then
    return nil, err
  end
  local removed, rem_err = thread_queue.remove_item(th, lane, index_or_id)
  if not removed then
    return nil, rem_err
  end
  if th.status == "running" and rt.pi_streaming and rt.client and rt.client:is_alive() then
    thread_queue.resync_client(th, rt)
  end
  local rolled = rollback_queued_items(th, { removed })
  emit_event({ type = "queue_changed", thread_id = th.id })
  return rolled, nil
end

---@param thread_id string
---@return table|nil, string|nil
function M.stop(thread_id)
  local th, rt, err = require_writable_thread(thread_id)
  if not th then
    return nil, err
  end
  return stop_and_drain(th, rt), nil
end

---@param thread_id string
---@param new_input string|table
---@return table|nil, string|nil
function M.interrupt(thread_id, new_input)
  local th, rt, err = require_writable_thread(thread_id)
  if not th then
    return nil, err
  end
  -- Pi has no native interrupt; drain queues, abort active run, then re-prompt (ADR-0001).
  local rolled = stop_and_drain(th, rt)
  local sent, send_err = M.send(thread_id, new_input)
  if not sent then
    return nil, send_err
  end
  return { rolled = rolled, sent = sent }, nil
end

---@param thread_id string
---@return table|nil, string|nil
function M.compact(thread_id)
  local th, rt, err = require_writable_thread(thread_id)
  if not th then
    return nil, err
  end

  th.pending_ui_request = nil
  -- Compact aborts active turns without draining Pi queues; clear & rollback first (ADR-0001).
  if rt.client and rt.client:is_alive() then
    rt.client:call_sync("clear_queue", 1000)
  end
  local drained = thread_queue.drain_user_queues(th)
  local rolled = rollback_queued_items(th, drained)
  if #drained > 0 then
    emit_event({ type = "queue_changed", thread_id = th.id })
  end

  -- Preserve lazy backend_session_id materialization on empty threads.
  if not th.backend_session_id and not th.session_file then
    return { rolled = rolled, compacted = false }, nil
  end

  local ok_c, c_err = rt:compact()
  if not ok_c then
    return nil, c_err
  end
  persist_workspace(th.ws_id)
  return { rolled = rolled, compacted = true }, nil
end

local function update_config_field(thread_id, rpc_method, rpc_args, offline_apply)
  local th, rt, err = require_writable_thread(thread_id)
  if not th then
    return false, err
  end
  if rt.client and rt.client:is_alive() then
    local state, rpc_err = rt.client:call_sync(rpc_method, 3000, unpack(rpc_args))
    if not state then
      return false, rpc_err
    end
    rt:sync_state_fields(state)
  else
    offline_apply(th)
  end
  persist_workspace(th.ws_id)
  return true, nil
end

---@param thread_id string
---@param provider string
---@param model_id string
---@return boolean, string|nil
function M.set_model(thread_id, provider, model_id)
  return update_config_field(thread_id, "set_model", { provider, model_id }, function(th)
    th.provider = provider
    th.model = model_id
  end)
end

---@param thread_id string
---@param level string
---@return boolean, string|nil
function M.set_thinking(thread_id, level)
  return update_config_field(thread_id, "set_thinking_level", { level }, function(th)
    th.thinking = level
  end)
end

local DEFAULT_MODELS = {
  { provider = "anthropic", id = "claude-sonnet-4-5" },
  { provider = "anthropic", id = "claude-opus-4-5" },
  { provider = "openai", id = "gpt-5.2" },
  { provider = "google", id = "gemini-2.5-pro" },
}

---@param thread_id string
---@return { provider: string, id: string }[]
function M.available_models(thread_id)
  local th = threads[thread_id]
  local choices = {}
  local seen = {}
  local function add_model(provider, id)
    if type(id) ~= "string" or id == "" then
      return
    end
    local prov = type(provider) == "string" and provider or ""
    local key = prov .. "/" .. id
    if not seen[key] then
      seen[key] = true
      table.insert(choices, { provider = prov, id = id })
    end
  end

  local rt = th and thread_runtime.get(thread_id) or nil
  if rt and rt.client and rt.client:is_alive() then
    local data = rt.client:call_sync("get_available_models", 1500)
    if type(data) == "table" and type(data.models) == "table" then
      for _, m in ipairs(data.models) do
        if type(m) == "table" then
          add_model(m.provider, m.id or m.name)
        end
      end
    end
  end

  if #choices == 0 then
    local configured = config.get().agent and config.get().agent.models or nil
    for _, m in ipairs(type(configured) == "table" and configured or DEFAULT_MODELS) do
      if type(m) == "table" then
        add_model(m.provider, m.id)
      end
    end
  end
  if th and th.model then
    add_model(th.provider, th.model)
  end
  return choices
end

---@param thread_id string
---@param opts? { full?: boolean }
---@return boolean, string|nil
function M.reconcile(thread_id, opts)
  local th, rt, err = require_writable_thread(thread_id)
  if not th then
    return false, err
  end
  if not th.backend_session_id and not th.session_file then
    return true, nil
  end
  local client, client_err = rt:ensure_client()
  if not client then
    return false, client_err
  end
  local ok, rec_err = transcript.reconcile_client(th, rt.seen_entries, client, opts)
  if not ok then
    return false, rec_err
  end
  persist_workspace(th.ws_id)
  return true, nil
end

---@param ws table
---@return table[], string|nil
function M.restore_workspace(ws)
  local saved, read_err = thread_store.load_workspace(ws)
  if not saved then
    return {}, read_err
  end
  wire_workspace_hooks(ws)

  local read_only = thread_store.is_workspace_read_only(ws.id)
  local restored = {}

  for _, raw in ipairs(saved.threads or {}) do
    if type(raw) == "table" and type(raw.id) == "string" then
      -- Never kill live processes or spawn Pi in read-only instances (ADR-0001/0002).
      if not read_only and raw.running_process then
        process.kill_verified_orphan(raw.running_process)
      end

      local restored_id = raw.id
      if threads[restored_id] then
        if threads[restored_id].ws_id == ws.id then
          table.insert(restored, threads[restored_id])
          goto continue
        end
        -- Avoid cross-workspace ID collision when two workspaces persisted identical legacy IDs.
        restored_id = string.format("%s-%s", raw.id, util.unique_token())
      end

      local was_active = raw.status == "running" or raw.status == "needs_input"
      local th = thread_store.build_thread(
        ws,
        vim.tbl_extend("force", raw, {
          id = restored_id,
          status = (not read_only and was_active) and "interrupted" or (raw.status or "idle"),
          messages = {},
        })
      )
      th.leaf_entry_id = nil

      threads[th.id] = th
      table.insert(thread_order, th.id)
      local rt = runtime_for(th)

      local reconciled = false
      if not read_only and (th.backend_session_id or th.session_file) then
        reconciled = M.reconcile(th.id, { full = true })
      end
      if not reconciled then
        transcript.load_fallback_messages(th, rt.seen_entries, raw.messages)
        th.leaf_entry_id = raw.leaf_entry_id
      end

      -- Hanging user turns restore as interrupted and are never auto-resent (ADR-0001).
      if not read_only and (was_active or transcript.has_hanging_user_turn(th)) then
        th.status = "interrupted"
      end

      table.insert(restored, th)
      ::continue::
    end
  end

  if not read_only then
    persist_workspace(ws.id)
  end
  workspace.refresh_external_changes(ws.root)
  return restored, nil
end

---@param thread_id string
---@param draft string
function M.update_draft(thread_id, draft)
  local th = threads[thread_id]
  if not th or thread_store.is_workspace_read_only(th.ws_id) then
    return
  end
  th.composer_draft = draft
  thread_store.save_workspace_debounced(th.ws_id, threads_in_workspace(th.ws_id), process_meta_for)
end

---@param thread_id string
---@return table|nil, string|nil
function M.withdraw_head_queue_item(thread_id)
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  local lane = #th.queue.steering > 0 and "steering" or (#th.queue.follow_up > 0 and "follow_up")
  if not lane then
    return nil, "queue empty"
  end
  return M.withdraw_queue_item(thread_id, lane, 1)
end

---@param thread_id string
---@return integer
function M.user_queue_count(thread_id)
  local th = threads[thread_id]
  if not th then
    return 0
  end
  return #th.queue.steering + #th.queue.follow_up
end

---@class PideEphemeralOpts
---@field prompt string
---@field cwd string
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

---@param opts PideEphemeralOpts
---@return PideEphemeralResult
function M.run_ephemeral(opts)
  opts = opts or {}
  local prompt = type(opts.prompt) == "string" and opts.prompt or ""
  local cwd = non_empty(opts.cwd) or vim.fn.getcwd()
  local provider = non_empty(opts.provider)
  local model = non_empty(opts.model)
  local thinking = non_empty(opts.thinking)
  local raw_timeout = tonumber(opts.timeout_ms)
  local timeout_ms = raw_timeout ~= nil and math.max(0, raw_timeout) or DEFAULT_EPHEMERAL_TIMEOUT_MS
  local deadline = uv.now() + timeout_ms
  local function remaining_ms()
    return math.max(0, deadline - uv.now())
  end

  local done = false
  local stream_text = ""
  local final_text = ""
  local event_err = nil
  local event_reason = nil
  local exited = false
  local exit_code = nil

  local cmd = config.normalize_command(opts.command or config.get().agent.command)
  -- Always run session-less and tool-less so ephemeral calls never persist under `.pide/`.
  local client, spawn_err = agent.spawn({
    command = cmd,
    cwd = cwd,
    no_session = true,
    no_tools = true,
    provider = provider,
    model = model,
    thinking = thinking,
    on_event = function(ev)
      if type(ev) ~= "table" then
        return
      end
      if ev.type == "message_update" and type(ev.assistantMessageEvent) == "table" then
        local sub = ev.assistantMessageEvent
        if sub.type == "text_delta" and type(sub.delta) == "string" then
          stream_text = stream_text .. sub.delta
        end
      elseif ev.type == "message_end" and type(ev.message) == "table" then
        if ev.message.role == "assistant" then
          if ev.message.stopReason == "error" then
            event_err = ev.message.errorMessage or "assistant error"
            event_reason = "rpc_error"
            done = true
          else
            local text = transcript.extract_text(ev.message.content)
            if text ~= "" then
              final_text = text
            end
          end
        end
      elseif ev.type == "agent_end" then
        done = true
      elseif ev.type == "error" then
        event_err = ev.error or ev.message or "pi error"
        event_reason = "rpc_error"
        done = true
      end
    end,
    on_exit = function(res)
      exited = true
      exit_code = res and res.code or nil
      if not done then
        event_err = event_err or string.format("agent exited (code=%s)", tostring(exit_code))
        event_reason = event_reason or "exit_error"
        done = true
      end
    end,
  })

  if not client then
    return {
      ok = false,
      reason = "spawn_error",
      error = spawn_err or "failed to spawn Pi",
    }
  end

  local function map_rpc_failure(rpc_err, fallback_label)
    if rpc_err == "rpc cancelled" then
      return ephemeral_cancelled()
    end
    if rpc_err == "rpc timeout" then
      return ephemeral_timeout()
    end
    local is_exit = (
      type(rpc_err) == "string"
      and (rpc_err == "agent process is not running" or rpc_err:match("^agent exited") ~= nil)
    ) or (exited and exit_code ~= 0)
    return {
      ok = false,
      reason = is_exit and "exit_error" or "rpc_error",
      error = (is_exit and event_err) or rpc_err or fallback_label,
    }
  end

  local ok_run, result_or_err = pcall(function()
    local rem = remaining_ms()
    if rem <= 0 then
      return ephemeral_timeout()
    end

    local state, st_err = client:call_sync("get_state", rem)
    if not state then
      return map_rpc_failure(st_err, "get_state failed")
    end

    if type(state) == "table" and provider and model then
      local cur_model = type(state.model) == "table" and state.model or {}
      if cur_model.provider ~= provider or cur_model.id ~= model then
        rem = remaining_ms()
        if rem <= 0 then
          return ephemeral_timeout()
        end
        local m_ok, m_err = client:call_sync("set_model", rem, provider, model)
        if not m_ok then
          return map_rpc_failure(m_err, "set_model failed")
        end
      end
    end

    if type(state) == "table" and thinking and state.thinkingLevel ~= thinking then
      rem = remaining_ms()
      if rem <= 0 then
        return ephemeral_timeout()
      end
      local t_ok, t_err = client:call_sync("set_thinking_level", rem, thinking)
      if not t_ok then
        return map_rpc_failure(t_err, "set_thinking_level failed")
      end
    end

    rem = remaining_ms()
    if rem <= 0 then
      return ephemeral_timeout()
    end

    local ok_p, p_err = client:call_sync("prompt", rem, prompt)
    if not ok_p then
      return map_rpc_failure(p_err, "prompt failed")
    end

    local ok_wait, wait_reason = true, nil
    if not done then
      rem = remaining_ms()
      if rem <= 0 then
        return ephemeral_timeout()
      end
      ok_wait, wait_reason = vim.wait(rem, function()
        return done
      end, 15)
    end

    if wait_reason == -2 then
      return ephemeral_cancelled()
    end
    if not done or not ok_wait then
      return ephemeral_timeout()
    end
    if event_err then
      return {
        ok = false,
        reason = event_reason or (exited and "exit_error" or "rpc_error"),
        error = event_err,
      }
    end

    local reply = vim.trim(final_text ~= "" and final_text or stream_text)
    if reply == "" then
      return { ok = false, reason = "empty_output", error = "empty response" }
    end

    return { ok = true, text = reply }
  end)

  pcall(client.stop, client, { grace_ms = 50, term_ms = 100 })

  if not ok_run then
    return {
      ok = false,
      reason = exited and "exit_error" or "rpc_error",
      error = tostring(result_or_err or "ephemeral run failed"),
    }
  end
  return result_or_err
end

---@param thread_id string
---@param viewed boolean
---@return boolean, string|nil
function M.set_viewed(thread_id, viewed)
  local th = threads[thread_id]
  if not th then
    return false, "unknown thread: " .. tostring(thread_id)
  end
  local rt = runtime_for(th)
  if not viewed then
    rt.viewed = false
    return true, nil
  end
  rt.viewed = true
  if th.status == "unread" then
    if thread_store.is_workspace_read_only(th.ws_id) then
      return false, "read_only"
    end
    rt:set_status("idle")
  end
  return true, nil
end

---@param thread_id string
---@return table|nil
function M.get(thread_id)
  return threads[thread_id]
end

---@param ws_id? string
---@return table[]
function M.list(ws_id)
  if ws_id then
    return threads_in_workspace(ws_id)
  end
  local out = {}
  for _, id in ipairs(thread_order) do
    if threads[id] then
      table.insert(out, threads[id])
    end
  end
  return out
end

---@param thread_id string
---@param key string|nil
---@return boolean
function M.has_dedupe_key(thread_id, key)
  local th = threads[thread_id]
  if not th then
    return false
  end
  return thread_queue.has_dedupe_key(th, key)
end

local function register_listener(list, fn)
  table.insert(list, fn)
  return function()
    for i = #list, 1, -1 do
      if list[i] == fn then
        table.remove(list, i)
        break
      end
    end
  end
end

---@param fn fun(ev: table)
---@return fun() unsubscribe
function M.on_event(fn)
  return register_listener(event_listeners, fn)
end

---@param fn fun(th: table, turn_info: table)
---@return fun() unsubscribe
function M.on_turn_complete(fn)
  return register_listener(turn_complete_listeners, fn)
end

---@param fn fun(th: table, comment_dispatches: table[])
---@return fun() unsubscribe
function M.on_comment_rollback(fn)
  return register_listener(comment_rollback_listeners, fn)
end

function M.reset()
  thread_runtime.reset()
  agent.stop_all({ grace_ms = 50, term_ms = 100 })
  thread_store.reset()
  thread_queue.reset()
  threads = {}
  thread_order = {}
  thread_seq = 0
  event_listeners = {}
  turn_complete_listeners = {}
  comment_rollback_listeners = {}
  provider_wired = false
end

return M
