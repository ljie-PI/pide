--- Thread lifecycle, Pi RPC orchestration, busy/progress status, and recovery (ADR-0001/0002).
local agent = require("pide.agent")
local buffer_guard = require("pide.buffer_guard")
local pide = require("pide")
local process = require("pide.process")
local thread_queue = require("pide.thread_queue")
local transcript = require("pide.transcript")
local workspace = require("pide.workspace")

local M = {}

local THREADS_FILE = "threads.json"
local INTERACTIVE_UI_METHODS = {
  confirm = true,
  select = true,
  input = true,
  editor = true,
}

local threads = {}
local thread_order = {}
local runtimes = {}
local thread_seq = 0
local running_count = 0
local event_listeners = {}
local turn_complete_listeners = {}
local comment_rollback_listeners = {}
local wired_stores = {}
local provider_wired = false

local function runtime_for(thread_id)
  local rt = runtimes[thread_id]
  if not rt then
    rt = {
      client = nil,
      seen_entries = {},
      stream_text = "",
      stream_thinking = "",
      last_usage = nil,
      active_turn = nil,
      abort_settled = true,
      progress_id = nil,
      reconciling = false,
      viewed = true,
    }
    runtimes[thread_id] = rt
  end
  return rt
end

local function adjust_busy(delta)
  running_count = math.max(0, running_count + delta)
  if vim.fn.exists("+busy") == 1 then
    vim.o.busy = math.max(0, vim.o.busy + delta)
  end
end

local function emit_progress(th, rt, status, message)
  local ok, id = pcall(vim.api.nvim_echo, { { message } }, false, {
    id = rt.progress_id,
    kind = "progress",
    source = "pide",
    status = status,
    title = th.title,
  })
  if ok and id then
    rt.progress_id = (status == "running") and id or nil
  end
end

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

local function is_workspace_read_only(ws_id)
  local ws = workspace.get(ws_id)
  return not ws or not ws.store or ws.store.read_only or ws.store.closed
end

local function serialize_thread(th)
  local rt = runtimes[th.id]
  local proc_meta = nil
  if rt and rt.client and rt.client:is_alive() then
    proc_meta = rt.client:process_meta()
  end
  return {
    id = th.id,
    ws_id = th.ws_id,
    project_id = th.project_id,
    title = th.title,
    status = th.status,
    parent_id = th.parent_id,
    parent_ids = th.parent_ids,
    fork_entry_id = th.fork_entry_id,
    entry_lineage = th.entry_lineage,
    origin = th.origin,
    provider = th.provider,
    model = th.model,
    thinking = th.thinking,
    messages = th.messages,
    queue = th.queue,
    composer_draft = th.composer_draft,
    composer_refs = th.composer_refs,
    plan = th.plan,
    backend_session_id = th.backend_session_id,
    session_file = th.session_file,
    leaf_entry_id = th.leaf_entry_id,
    running_process = proc_meta,
  }
end

local function persist_workspace(ws_id, sync)
  if is_workspace_read_only(ws_id) then
    return
  end
  local ws = workspace.get(ws_id)
  local payload = { threads = {} }
  for _, id in ipairs(thread_order) do
    local th = threads[id]
    if th and th.ws_id == ws_id then
      table.insert(payload.threads, serialize_thread(th))
    end
  end
  if sync == false then
    ws.store:write_json_debounced(THREADS_FILE, payload, 50)
  else
    ws.store:write_json(THREADS_FILE, payload, { sync = true })
  end
end

local function wire_workspace_hooks(ws)
  if not provider_wired then
    provider_wired = true
    workspace.set_thread_status_provider(function(ws_id)
      local out = {}
      for _, id in ipairs(thread_order) do
        local th = threads[id]
        if
          th
          and th.ws_id == ws_id
          and (th.status == "running" or th.status == "needs_input" or th.status == "unread")
        then
          table.insert(out, { id = th.id, title = th.title, status = th.status })
        end
      end
      return out
    end)
  end

  if ws and ws.store and not ws.store.read_only and not wired_stores[ws.store] then
    wired_stores[ws.store] = true
    local ws_id = ws.id
    ws.store:on_before_close(function()
      persist_workspace(ws_id, true)
    end)
  end
end

local function set_status(th, next_status)
  local prev = th.status
  if prev == next_status then
    return
  end
  local rt = runtime_for(th.id)
  th.status = next_status
  if prev ~= "running" and next_status == "running" then
    adjust_busy(1)
    emit_progress(th, rt, "running", "running")
  elseif prev == "running" and next_status ~= "running" then
    adjust_busy(-1)
    local prog_status = next_status == "failed" and "failed"
      or next_status == "interrupted" and "cancel"
      or "success"
    emit_progress(th, rt, prog_status, next_status)
  end
  emit_event({
    type = "status_changed",
    thread_id = th.id,
    old_status = prev,
    status = next_status,
  })
  pcall(vim.api.nvim_exec_autocmds, "User", {
    pattern = "PideThreadStatus",
    data = { thread_id = th.id, old_status = prev, status = next_status },
  })
  persist_workspace(th.ws_id, true)
end

local function refresh_workspace_files(th, rel_path)
  local ws = workspace.get(th.ws_id)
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

local function reconcile_after_turn(th, rt, on_done)
  if not rt.client or not rt.client:is_alive() then
    if on_done then
      on_done()
    end
    return
  end
  -- Reconcile from Pi `get_entries` so live turns get `(session_file, entry_id)` keys (ADR-0001).
  rt.reconciling = true
  rt.client:get_entries(th.leaf_entry_id, function(ok, data)
    rt.reconciling = false
    if ok and type(data) == "table" then
      transcript.apply_entries(th, rt.seen_entries, data.entries, data.leafId)
      persist_workspace(th.ws_id, true)
    end
    if on_done then
      on_done()
    end
  end)
end

local function finish_turn(th, rt)
  local turn_meta = rt.active_turn or {}
  local final_text = rt.stream_text
  local usage = rt.last_usage
  rt.active_turn = nil
  rt.stream_text = ""
  rt.stream_thinking = ""
  rt.last_usage = nil

  reconcile_after_turn(th, rt, function()
    local last_msg = th.messages[#th.messages]
    if final_text == "" and last_msg and last_msg.role == "assistant" then
      final_text = last_msg.text
    end
    emit_turn_complete(th, {
      text = final_text,
      entry_id = last_msg and last_msg.entry_id or th.leaf_entry_id,
      usage = usage,
      comment_ids = turn_meta.comment_ids,
      comment_dispatches = turn_meta.comment_dispatches,
    })
  end)
end

local function handle_message_event(th, rt, ev)
  if ev.type == "message_update" and type(ev.assistantMessageEvent) == "table" then
    local sub = ev.assistantMessageEvent
    if sub.type == "text_delta" and type(sub.delta) == "string" then
      rt.stream_text = rt.stream_text .. sub.delta
      emit_event({ type = "text_delta", thread_id = th.id, delta = sub.delta })
    elseif sub.type == "thinking_delta" and type(sub.delta) == "string" then
      rt.stream_thinking = rt.stream_thinking .. sub.delta
      emit_event({ type = "thinking_delta", thread_id = th.id, delta = sub.delta })
    end
  elseif ev.type == "message_end" and type(ev.message) == "table" then
    local role = ev.message.role
    local text = transcript.extract_text(ev.message.content)
    if role == "user" then
      local consumed = thread_queue.pop_matching(th, text)
      if consumed then
        rt.active_turn = {
          comment_ids = consumed.comment_ids,
          comment_dispatches = consumed.comment_dispatches,
        }
        persist_workspace(th.ws_id, true)
      end
    elseif role == "assistant" then
      if text ~= "" then
        rt.stream_text = text
      end
      rt.last_usage = ev.message.usage
      emit_event({
        type = "message_end",
        thread_id = th.id,
        role = "assistant",
        text = rt.stream_text,
        usage = ev.message.usage,
      })
    end
  end
end

local function handle_agent_event(th, ev)
  local rt = runtime_for(th.id)
  local ev_type = ev.type

  if ev_type == "agent_start" then
    rt.stream_text = ""
    rt.stream_thinking = ""
    rt.last_usage = nil
    if th.status ~= "running" then
      set_status(th, "running")
    end
    emit_event({ type = "agent_start", thread_id = th.id })
  elseif ev_type == "message_update" or ev_type == "message_end" then
    handle_message_event(th, rt, ev)
  elseif ev_type == "turn_end" then
    finish_turn(th, rt)
  elseif ev_type == "tool_execution_start" then
    emit_event({
      type = "tool_execution_start",
      thread_id = th.id,
      tool_name = ev.toolName,
      args = ev.args,
    })
  elseif ev_type == "tool_execution_end" then
    local path = type(ev.result) == "table" and ev.result.path or nil
    refresh_workspace_files(th, path)
    emit_event({
      type = "tool_execution_end",
      thread_id = th.id,
      tool_name = ev.toolName,
      result = ev.result,
      is_error = ev.isError == true,
    })
  elseif ev_type == "extension_ui_request" and INTERACTIVE_UI_METHODS[ev.method] then
    th.pending_ui_request = ev
    set_status(th, "needs_input")
    emit_event({ type = "needs_input", thread_id = th.id, request = ev })
  elseif ev_type == "aborted" then
    th.pending_ui_request = nil
    rt.abort_settled = true
    emit_event({ type = "aborted", thread_id = th.id })
  elseif ev_type == "agent_end" then
    th.pending_ui_request = nil
    rt.abort_settled = true
    reconcile_after_turn(th, rt, function()
      if th.status == "running" then
        set_status(th, rt.viewed and "idle" or "unread")
      end
      emit_event({ type = "agent_end", thread_id = th.id })
    end)
  elseif ev_type == "error" then
    th.pending_ui_request = nil
    set_status(th, "failed")
    emit_event({ type = "error", thread_id = th.id, error = ev.error or ev.message })
  end
end

local function sync_state_fields(th, state)
  if type(state) ~= "table" then
    return
  end
  if state.sessionId then
    th.backend_session_id = state.sessionId
  end
  if state.sessionFile then
    th.session_file = state.sessionFile
  end
  if type(state.model) == "table" then
    th.model = state.model.id or th.model
    th.provider = state.model.provider or th.provider
  end
  if type(state.thinkingLevel) == "string" then
    th.thinking = state.thinkingLevel
  end
end

local function ensure_client(th, opts)
  opts = opts or {}
  local ws = workspace.get(th.ws_id)
  if not ws then
    return nil, "unknown workspace: " .. tostring(th.ws_id)
  end
  if ws.store and ws.store.read_only then
    return nil, "read_only"
  end

  local rt = runtime_for(th.id)
  if rt.client and rt.client:is_alive() then
    return rt.client, nil
  end

  local client, err
  client, err = agent.spawn({
    command = opts.command or pide.config.agent.command,
    cwd = ws.root,
    session_dir = ws.root .. "/.pide/sessions",
    session_file = th.session_file,
    provider = th.provider,
    model = th.model,
    thinking = th.thinking,
    on_event = function(ev)
      handle_agent_event(th, ev)
    end,
    on_error = function(msg)
      emit_event({ type = "transport_error", thread_id = th.id, message = msg })
    end,
    on_exit = function(res)
      if rt.client == client then
        rt.client = nil
      end
      if th.status == "running" then
        set_status(th, res.code == 0 and "interrupted" or "failed")
      end
    end,
  })
  if not client then
    return nil, err
  end

  rt.client = client
  local state, st_err = client:call_sync("get_state", opts.timeout_ms or 5000)
  if not state then
    client:stop()
    rt.client = nil
    return nil, st_err
  end
  sync_state_fields(th, state)
  persist_workspace(th.ws_id, true)
  return client, nil
end

local function abort_client(th, rt, clear_pi_queue)
  local client = rt.client
  if not client or not client:is_alive() then
    return
  end
  local was_active = th.status == "running" or th.status == "needs_input"
  if clear_pi_queue then
    client:call_sync("clear_queue", 1000)
  end
  rt.abort_settled = not was_active
  client:call_sync("abort", 1000)
  if was_active then
    -- Wait for the aborted turn's trailing event so a following prompt cannot race it.
    vim.wait(500, function()
      return rt.abort_settled
    end, 10)
  end
end

local function build_thread(ws, spec)
  local queue_in = spec.queue or {}
  return {
    id = spec.id,
    ws_id = ws.id,
    project_id = spec.project_id or ws.project_id,
    title = spec.title or spec.id,
    status = spec.status or "idle",
    parent_id = spec.parent_id,
    parent_ids = spec.parent_ids,
    fork_entry_id = spec.fork_entry_id,
    entry_lineage = spec.entry_lineage or {},
    origin = spec.origin or "new",
    provider = spec.provider,
    model = spec.model,
    thinking = spec.thinking,
    messages = spec.messages and vim.deepcopy(spec.messages) or {},
    queue = {
      steering = queue_in.steering and vim.deepcopy(queue_in.steering) or {},
      follow_up = queue_in.follow_up and vim.deepcopy(queue_in.follow_up) or {},
      system = queue_in.system and vim.deepcopy(queue_in.system) or {},
    },
    composer_draft = spec.composer_draft or "",
    composer_refs = spec.composer_refs and vim.deepcopy(spec.composer_refs) or {},
    plan = spec.plan,
    backend_session_id = spec.backend_session_id,
    session_file = spec.session_file,
    leaf_entry_id = spec.leaf_entry_id,
    pending_ui_request = nil,
    tbuf = nil,
    cbuf = nil,
  }
end

local function stop_and_drain(th)
  local rt = runtime_for(th.id)
  th.pending_ui_request = nil
  abort_client(th, rt, true)
  local drained = thread_queue.drain_user_queues(th)
  local rolled = M.rollback_queued_items(th, drained)
  set_status(th, "idle")
  return rolled
end

---@param th table
---@param items table[]
---@return { count: integer, comment_ids: string[], comment_dispatches: table[] }
function M.rollback_queued_items(th, items)
  local result = thread_queue.rollback_items(th, items, comment_rollback_listeners)
  if result.count > 0 then
    persist_workspace(th.ws_id, true)
  end
  return result
end

---@param opts? table
---@return table|nil, string|nil
function M.create(opts)
  opts = opts or {}
  local ws = opts.ws_id and workspace.get(opts.ws_id) or workspace.current()
  if not ws then
    return nil, "no active workspace available"
  end

  wire_workspace_hooks(ws)

  thread_seq = thread_seq + 1
  local id = opts.id or ("t" .. tostring(thread_seq))
  local th = build_thread(ws, {
    id = id,
    title = opts.title or ("Thread #" .. tostring(thread_seq)),
    parent_id = opts.parent_id,
    parent_ids = opts.parent_ids,
    fork_entry_id = opts.fork_entry_id,
    entry_lineage = opts.entry_lineage,
    origin = opts.origin,
    provider = opts.provider or pide.config.agent.provider,
    model = opts.model or pide.config.agent.model,
    thinking = opts.thinking or pide.config.agent.thinking,
    messages = opts.messages,
    composer_draft = opts.composer_draft,
    composer_refs = opts.composer_refs,
    plan = opts.plan,
    backend_session_id = opts.backend_session_id,
    session_file = opts.session_file,
    leaf_entry_id = opts.leaf_entry_id,
  })

  threads[id] = th
  table.insert(thread_order, id)
  local rt = runtime_for(id)
  transcript.seed_seen(rt.seen_entries, th.messages, th.session_file)
  persist_workspace(ws.id, true)
  return th, nil
end

---@param thread_id string
---@param input string|table
---@param opts? { steer?: boolean, mode?: "follow_up"|"steer" }
---@return table|nil, string|nil
function M.send(thread_id, input, opts)
  opts = opts or {}
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  if is_workspace_read_only(th.ws_id) then
    return nil, "read_only"
  end

  local payload = thread_queue.normalize_input(input)
  if vim.trim(payload.text) == "" then
    return nil, "empty prompt"
  end
  if thread_queue.has_dedupe_key(th, payload.dedupe_key) then
    return nil, "duplicate_queue_item"
  end

  local rt = runtime_for(th.id)

  if th.status == "needs_input" then
    th.pending_ui_request = nil
    abort_client(th, rt, false)
    set_status(th, "idle")
  end

  if th.status == "running" then
    local lane = (opts.steer or opts.mode == "steer") and "steering" or "follow_up"
    local item = thread_queue.enqueue(th, lane, payload)
    if rt.client and rt.client:is_alive() then
      if lane == "steering" then
        rt.client:steer(item.text)
      else
        rt.client:follow_up(item.text)
      end
    end
    persist_workspace(th.ws_id, true)
    return { queued = true, lane = lane, item = item }, nil
  end

  -- Idle/unread/interrupted/failed: always use `prompt`, never idle `steer`/`follow_up` (ADR-0001).
  local client, err = ensure_client(th)
  if not client then
    set_status(th, "failed")
    return nil, err
  end

  rt.active_turn = {
    comment_ids = payload.comment_ids,
    comment_dispatches = payload.comment_dispatches,
  }
  set_status(th, "running")

  local ok_p, p_err = client:call_sync("prompt", 5000, payload.text)
  if not ok_p then
    rt.active_turn = nil
    set_status(th, "failed")
    return nil, p_err
  end
  return { queued = false, immediate = true }, nil
end

---@param thread_id string
---@param lane "steering"|"follow_up"
---@param index_or_id integer|string
---@return table|nil, string|nil
function M.withdraw_queue_item(thread_id, lane, index_or_id)
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  local removed, err = thread_queue.remove_item(th, lane, index_or_id)
  if not removed then
    return nil, err
  end
  local rt = runtime_for(th.id)
  if th.status == "running" and rt.client and rt.client:is_alive() then
    thread_queue.resync_client(th, rt.client)
  end
  return M.rollback_queued_items(th, { removed }), nil
end

---@param thread_id string
---@return table|nil, string|nil
function M.stop(thread_id)
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  return stop_and_drain(th), nil
end

---@param thread_id string
---@param new_input string|table
---@return table|nil, string|nil
function M.interrupt(thread_id, new_input)
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  if is_workspace_read_only(th.ws_id) then
    return nil, "read_only"
  end
  -- Pi has no native interrupt; drain queues, abort active run, then re-prompt (ADR-0001).
  local rolled = stop_and_drain(th)
  local sent, send_err = M.send(thread_id, new_input)
  if not sent then
    return nil, send_err
  end
  return { rolled = rolled, sent = sent }, nil
end

---@param thread_id string
---@return table|nil, string|nil
function M.compact(thread_id)
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  if is_workspace_read_only(th.ws_id) then
    return nil, "read_only"
  end

  local rt = runtime_for(th.id)
  -- Compact aborts active turns without draining Pi queues; clear & rollback first (ADR-0001).
  if rt.client and rt.client:is_alive() then
    rt.client:call_sync("clear_queue", 1000)
  end
  local drained = thread_queue.drain_user_queues(th)
  local rolled = M.rollback_queued_items(th, drained)

  -- Preserve lazy backend_session_id materialization on empty threads.
  if not th.backend_session_id and not th.session_file then
    return { rolled = rolled, compacted = false }, nil
  end

  local client, err = ensure_client(th)
  if not client then
    return nil, err
  end
  local ok_c, c_err = client:call_sync("compact", 5000)
  if not ok_c then
    return nil, c_err
  end
  if th.status == "running" then
    set_status(th, "idle")
  end
  persist_workspace(th.ws_id, true)
  return { rolled = rolled, compacted = true }, nil
end

local function update_config_field(thread_id, rpc_method, rpc_args, offline_apply)
  local th = threads[thread_id]
  if not th then
    return false, "unknown thread: " .. tostring(thread_id)
  end
  if is_workspace_read_only(th.ws_id) then
    return false, "read_only"
  end
  local rt = runtime_for(th.id)
  if rt.client and rt.client:is_alive() then
    local state, err = rt.client:call_sync(rpc_method, 3000, unpack(rpc_args))
    if not state then
      return false, err
    end
    sync_state_fields(th, state)
  else
    offline_apply(th)
  end
  persist_workspace(th.ws_id, true)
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

---@param thread_id string
---@param opts? { full?: boolean }
---@return boolean, string|nil
function M.reconcile(thread_id, opts)
  local th = threads[thread_id]
  if not th then
    return false, "unknown thread: " .. tostring(thread_id)
  end
  if not th.backend_session_id and not th.session_file then
    return true, nil
  end
  local client, err = ensure_client(th)
  if not client then
    return false, err
  end
  local rt = runtime_for(th.id)
  local ok, rec_err = transcript.reconcile_client(th, rt.seen_entries, client, opts)
  if not ok then
    return false, rec_err
  end
  persist_workspace(th.ws_id, true)
  return true, nil
end

---@param ws table
---@return table[], string|nil
function M.restore_workspace(ws)
  if not ws or not ws.store then
    return {}, "invalid workspace"
  end
  wire_workspace_hooks(ws)

  local saved, read_err = ws.store:read_json(THREADS_FILE, { threads = {} })
  if not saved then
    return {}, read_err
  end

  local read_only = ws.store.read_only
  local restored = {}

  for _, raw in ipairs(saved.threads or {}) do
    if type(raw) == "table" and type(raw.id) == "string" then
      -- Never kill live processes or spawn Pi in read-only instances (ADR-0001/0002).
      if not read_only and raw.running_process then
        process.kill_verified_orphan(raw.running_process)
      end

      local num = tonumber(raw.id:match("^t(%d+)$"))
      if num and num > thread_seq then
        thread_seq = num
      end

      local was_running = raw.status == "running"
      local th = build_thread(
        ws,
        vim.tbl_extend("force", raw, {
          status = (not read_only and was_running) and "interrupted" or (raw.status or "idle"),
          messages = {},
        })
      )
      th.leaf_entry_id = nil

      threads[th.id] = th
      table.insert(thread_order, th.id)
      local rt = runtime_for(th.id)

      local reconciled = false
      if not read_only and (th.backend_session_id or th.session_file) then
        reconciled = M.reconcile(th.id, { full = true })
      end
      if not reconciled then
        th.messages = raw.messages and vim.deepcopy(raw.messages) or {}
        transcript.seed_seen(rt.seen_entries, th.messages, th.session_file)
      end

      -- Hanging user turns restore as interrupted and are never auto-resent (ADR-0001).
      if not read_only and (was_running or transcript.has_hanging_user_turn(th)) then
        th.status = "interrupted"
      end

      table.insert(restored, th)
    end
  end

  if not read_only then
    persist_workspace(ws.id, true)
  end
  buffer_guard.refresh_external_changes(ws.root)
  return restored, nil
end

---@param thread_id string
function M.detach_ui(thread_id)
  local th = threads[thread_id]
  if not th then
    return
  end
  th.tbuf = nil
  th.cbuf = nil
  runtime_for(thread_id).viewed = false
end

---@param thread_id string
function M.mark_read(thread_id)
  local th = threads[thread_id]
  if not th then
    return
  end
  runtime_for(thread_id).viewed = true
  if th.status == "unread" then
    set_status(th, "idle")
  end
end

---@param thread_id string
---@return table|nil
function M.get_client(thread_id)
  local rt = runtimes[thread_id]
  return rt and rt.client or nil
end

---@param thread_id string
---@return table|nil
function M.get(thread_id)
  return threads[thread_id]
end

---@param ws_id? string
---@return table[]
function M.list(ws_id)
  local out = {}
  for _, id in ipairs(thread_order) do
    local th = threads[id]
    if th and (not ws_id or th.ws_id == ws_id) then
      table.insert(out, th)
    end
  end
  return out
end

---@param fn fun(ev: table)
function M.on_event(fn)
  table.insert(event_listeners, fn)
end

---@param fn fun(th: table, turn_info: table)
function M.on_turn_complete(fn)
  table.insert(turn_complete_listeners, fn)
end

---@param fn fun(th: table, comment_dispatches: table[])
function M.on_comment_rollback(fn)
  table.insert(comment_rollback_listeners, fn)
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
  threads = {}
  thread_order = {}
  runtimes = {}
  thread_seq = 0
  running_count = 0
  event_listeners = {}
  turn_complete_listeners = {}
  comment_rollback_listeners = {}
  wired_stores = {}
  provider_wired = false
  thread_queue.reset()
end

return M
