--- Native `"pide"` subagent provider backed by L0 Pi RPC sessions.
local agent = require("pide.transport_pi")
local budget = require("pide.subagents.budget")
local config = require("pide.config")
local process = require("pide.process")
local registry = require("pide.subagents.registry")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local DEFAULT_TIMEOUT_MS = 5000
local DEFAULT_STOP_OPTS = { grace_ms = 50, term_ms = 100 }
local EXCLUDED_SUBAGENT_TOOLS = {
  "subagent*",
  "contact_supervisor",
  "structured_output",
  "bg_wait",
}

local handles = {}
local pending_stops = {}

local function normalize_string_list(list)
  local out = {}
  local seen = {}
  if type(list) ~= "table" then
    return out
  end
  for _, item in ipairs(list) do
    local trimmed = type(item) == "string" and vim.trim(item) or ""
    if trimmed ~= "" and not seen[trimmed] then
      seen[trimmed] = true
      table.insert(out, trimmed)
    end
  end
  return out
end

local function merge_unique(...)
  local out = {}
  local seen = {}
  for i = 1, select("#", ...) do
    local list = select(i, ...)
    for _, item in ipairs(normalize_string_list(list)) do
      if not seen[item] then
        seen[item] = true
        table.insert(out, item)
      end
    end
  end
  return out
end

local function merge_stop_opts(stop_opts)
  if type(stop_opts) ~= "table" then
    return DEFAULT_STOP_OPTS
  end
  return {
    grace_ms = stop_opts.grace_ms or DEFAULT_STOP_OPTS.grace_ms,
    term_ms = stop_opts.term_ms or DEFAULT_STOP_OPTS.term_ms,
    wait_ms = stop_opts.wait_ms,
  }
end

local function add_evidence(handle, item)
  if type(item) ~= "string" then
    return
  end
  local trimmed = vim.trim(item)
  if trimmed == "" or handle.evidence_seen[trimmed] then
    return
  end
  handle.evidence_seen[trimmed] = true
  table.insert(handle.evidence, trimmed)
end

local function extract_assistant_text(message, fallback_chunks)
  local parts = {}
  local content = type(message) == "table" and message.content or nil
  if type(content) == "string" then
    return content
  end
  if type(content) == "table" then
    for _, block in ipairs(content) do
      if type(block) == "table" and block.type == "text" and type(block.text) == "string" then
        table.insert(parts, block.text)
      end
    end
  end
  if #parts > 0 then
    return table.concat(parts, "\n")
  end
  return table.concat(fallback_chunks or {})
end

local function build_initial_prompt(task_package)
  local parts = {}
  local goal = util.non_empty(task_package.goal)
  if goal then
    table.insert(parts, goal)
  end
  local completion = util.non_empty(task_package.completion)
  if completion then
    table.insert(parts, "Completion criteria:\n" .. completion)
  end
  local instructions = util.non_empty(task_package.instructions)
  if instructions then
    table.insert(parts, "Instructions:\n" .. instructions)
  end
  local comment_block = util.non_empty(task_package.comment_block)
  if comment_block then
    table.insert(parts, comment_block)
  end
  if #parts == 0 then
    return nil, "task_package requires goal, completion, instructions, or comment_block"
  end
  return table.concat(parts, "\n\n"), nil
end

local function build_isolation_opts(task_package, opts, settings)
  local extensions =
    normalize_string_list(opts.extensions or task_package.extensions or settings.extensions)
  local base_excluded = #extensions > 0 and EXCLUDED_SUBAGENT_TOOLS or nil
  local merged_excluded = merge_unique(base_excluded, settings.exclude_tools, opts.exclude_tools)
  local exclude_tools = #merged_excluded > 0 and merged_excluded or nil

  local tools = normalize_string_list(task_package.tools or opts.tools or settings.tools)
  return {
    no_extensions = true,
    extensions = #extensions > 0 and extensions or nil,
    exclude_tools = exclude_tools,
    tools = #tools > 0 and tools or nil,
  }
end

local function resolve_model_opts(task_package, opts)
  local model = util.non_empty(task_package.model) or util.non_empty(opts.model)
  local model_provider = util.non_empty(task_package.model_provider)
    or util.non_empty(opts.model_provider)
  if model then
    if model:find("/", 1, true) then
      return model, nil
    end
    return model, model_provider
  end
  local agent_cfg = config.get().agent
  return util.non_empty(agent_cfg.model), util.non_empty(agent_cfg.provider)
end

local function resolve_workspaces(task_package, opts)
  local exec_id = opts.execution_workspace_id
    or (type(task_package.workspace) == "table" and task_package.workspace.ws_id)
    or opts.source_workspace_id
  local exec_ws
  if exec_id then
    exec_ws = workspace.get(exec_id)
    if not exec_ws then
      return nil, nil, "unknown execution workspace: " .. tostring(exec_id)
    end
  else
    exec_ws = workspace.current()
    if not exec_ws then
      return nil, nil, "no active workspace"
    end
  end

  local source_id = opts.source_workspace_id or exec_ws.id
  if source_id ~= exec_ws.id and not workspace.get(source_id) then
    return nil, nil, "unknown source workspace: " .. tostring(source_id)
  end

  if workspace.is_read_only(exec_ws) then
    return nil, nil, "read_only"
  end

  return exec_ws, source_id, nil
end

local function schedule_client_stop(client)
  if not client or not client:is_alive() then
    return
  end
  pending_stops[client] = true
  vim.schedule(function()
    pending_stops[client] = nil
    if client:is_alive() then
      pcall(client.stop, client, DEFAULT_STOP_OPTS)
    end
  end)
end

local function finalize_run(run, handle, status, reason, opts, before_emit)
  if handle.terminal then
    return
  end
  handle.terminal = true
  handles[run.run_id] = nil

  if handle.budget_monitor then
    handle.budget_monitor:dispose()
    handle.budget_monitor = nil
  end

  if handle.unsub then
    local unsub = handle.unsub
    handle.unsub = nil
    pcall(unsub)
  end

  local ok_tr = registry.transition(run, status, {
    reason = reason,
    partial = opts and opts.partial or nil,
  })
  if not ok_tr then
    return
  end

  run.result = {
    summary = handle.last_assistant_text,
    evidence = vim.deepcopy(handle.evidence),
  }

  if before_emit then
    before_emit()
  end

  registry.emit_status(run, reason)
  registry.emit_result(run)
end

local function finalize_and_stop(run, handle, status, reason, stop_opts)
  finalize_run(run, handle, status, reason, nil, function()
    if handle.client and handle.client:is_alive() then
      pending_stops[handle.client] = nil
      pcall(handle.client.stop, handle.client, merge_stop_opts(stop_opts))
    end
  end)
end

local function finalize_abort_and_stop(run, handle, status, reason, opts)
  finalize_run(run, handle, status, reason, opts, function()
    if handle.client and handle.client:is_alive() then
      pending_stops[handle.client] = nil
      pcall(handle.client.abort, handle.client)
      pcall(handle.client.stop, handle.client, merge_stop_opts(opts and opts.stop_opts))
    end
  end)
end

local function finalize_deferred(run, handle, status, reason, opts)
  finalize_run(run, handle, status, reason, opts, function()
    if handle.rpc_in_flight == 0 then
      schedule_client_stop(handle.client)
    end
  end)
end

local function call_client_sync(handle, method, timeout_ms, ...)
  handle.rpc_in_flight = handle.rpc_in_flight + 1
  local ok, err = handle.client:call_sync(method, timeout_ms, ...)
  handle.rpc_in_flight = handle.rpc_in_flight - 1
  if
    handle.rpc_in_flight == 0
    and handle.terminal
    and handle.client
    and handle.client:is_alive()
  then
    schedule_client_stop(handle.client)
  end
  return ok, err
end

local function finalize_agent_end(run, handle)
  if handle.stop_requested then
    finalize_deferred(run, handle, "cancelled", handle.stop_reason or "stopped")
  elseif handle.failed_error then
    finalize_deferred(run, handle, "failed", handle.failed_error)
  elseif handle.aborted then
    finalize_deferred(run, handle, "cancelled", "interrupted")
  else
    finalize_deferred(run, handle, "completed", nil)
  end
end

local function attach_client_events(run, handle, exec_root)
  handle.unsub = handle.client:subscribe({
    on_event = function(ev)
      if handle.terminal or type(ev) ~= "table" then
        return
      end
      if ev.aborted == true then
        handle.aborted = true
      end
      if ev.type == "message_start" then
        if type(ev.message) == "table" then
          if ev.message.role == "assistant" then
            handle.stream_text = {}
          elseif handle.budget_monitor then
            handle.budget_monitor:on_message(ev.message)
          end
        end
      elseif ev.type == "message_update" then
        local ame = ev.assistantMessageEvent
        if type(ame) == "table" and ame.type == "text_delta" and type(ame.delta) == "string" then
          table.insert(handle.stream_text, ame.delta)
        end
      elseif ev.type == "tool_execution_start" then
        if handle.budget_monitor and handle.budget_monitor:on_tool_execution_start() then
          return
        end
        if type(ev.args) == "table" then
          add_evidence(handle, ev.args.path)
        end
      elseif ev.type == "tool_execution_end" then
        if type(ev.result) == "table" then
          add_evidence(handle, ev.result.path)
        end
      elseif ev.type == "message_end" then
        if type(ev.message) == "table" then
          if ev.message.role == "assistant" then
            local text = extract_assistant_text(ev.message, handle.stream_text)
            if text ~= "" then
              handle.last_assistant_text = text
              for _, cite in ipairs(workspace.extract_citations(text, exec_root)) do
                add_evidence(handle, cite.label or cite.path)
              end
            end
            if ev.message.stopReason == "error" then
              handle.failed_error = util.non_empty(ev.message.errorMessage) or "assistant error"
            elseif ev.message.stopReason == "aborted" then
              handle.aborted = true
            end
          elseif handle.budget_monitor then
            handle.budget_monitor:on_message(ev.message)
          end
        end
      elseif ev.type == "turn_end" then
        if handle.budget_monitor then
          handle.budget_monitor:on_turn_end()
        end
      elseif ev.type == "aborted" then
        handle.aborted = true
      elseif ev.type == "error" then
        handle.failed_error = util.non_empty(ev.error) or util.non_empty(ev.message) or "pi error"
        finalize_deferred(run, handle, "failed", handle.failed_error)
      elseif ev.type == "agent_end" then
        if handle.stop_requested or handle.failed_error or handle.aborted then
          finalize_agent_end(run, handle)
        elseif handle.budget_monitor and handle.budget_monitor:on_agent_end() then
          return
        else
          finalize_agent_end(run, handle)
        end
      end
    end,
    on_error = function(msg)
      handle.last_transport_error = tostring(msg)
    end,
    on_exit = function(res)
      if handle.terminal then
        return
      end
      if handle.stop_requested then
        finalize_run(run, handle, "cancelled", handle.stop_reason or "stopped")
      else
        local reason = handle.failed_error
          or handle.last_transport_error
          or string.format("agent exited (code=%s)", tostring(res and res.code))
        finalize_run(run, handle, "failed", reason)
      end
    end,
  })
end

local function resolve_active_handle(run_id)
  local run = registry.get(run_id)
  if not run then
    return nil, nil, "unknown run: " .. tostring(run_id)
  end
  if not registry.is_active_status(run.status) then
    return nil, nil, "run is not active"
  end
  local handle = handles[run.run_id]
  if not handle or not handle.client or not handle.client:is_alive() then
    return nil, nil, "run process is not alive"
  end
  return run, handle, nil
end

---@return table
function M.capabilities()
  return {
    provider = "pide",
    available = true,
    core = {
      spawn = true,
      status = true,
      stop = true,
      result = true,
      steer = true,
      capabilities = true,
      budget_limits = true,
      dedupe_key = true,
    },
    optional = {
      interrupt = true,
      resume = false,
      context_modes = { "fresh" },
      worktree = false,
      tool_whitelist = true,
      fan_out = false,
    },
  }
end

---@param task_package table
---@param opts? table
---@param ctx? table
---@return table|nil, string|nil
function M.spawn(task_package, opts, ctx)
  if type(task_package) ~= "table" then
    return nil, "task_package must be a table"
  end
  opts = opts or {}
  ctx = ctx or {}
  local settings = ctx.settings or config.get().subagents

  local prompt_text, prompt_err = build_initial_prompt(task_package)
  if not prompt_text then
    return nil, prompt_err
  end

  local exec_ws, source_ws_id, ws_err = resolve_workspaces(task_package, opts)
  if not exec_ws then
    return nil, ws_err
  end

  local budget_cfg, budget_err = budget.resolve(opts, settings)
  if not budget_cfg then
    return nil, budget_err
  end

  local isolation = build_isolation_opts(task_package, opts, settings)
  local model, model_provider = resolve_model_opts(task_package, opts)
  local thinking = util.non_empty(task_package.thinking)
    or util.non_empty(opts.thinking)
    or util.non_empty(config.get().agent.thinking)
  local timeout_ms = opts.timeout_ms or DEFAULT_TIMEOUT_MS

  -- Flat peer layout with thread sessions under `<ws>/.pide/sessions`.
  local session_dir = exec_ws.root .. "/.pide/sessions"

  local client, spawn_err = agent.spawn({
    command = opts.command or config.get().agent.command,
    cwd = exec_ws.root,
    session_dir = session_dir,
    session_file = opts.session_file,
    fork_session = opts.fork_session,
    leave_policy = opts.leave_policy or "detach",
    provider = model_provider,
    model = model,
    thinking = thinking,
    no_extensions = isolation.no_extensions,
    extensions = isolation.extensions,
    exclude_tools = isolation.exclude_tools,
    tools = isolation.tools,
  })
  if not client then
    return nil, spawn_err
  end

  local state, state_err = client:call_sync("get_state", timeout_ms)
  if not state then
    pcall(client.stop, client, DEFAULT_STOP_OPTS)
    return nil, state_err
  end

  -- Capture usage baseline immediately after client readiness, before the initial prompt runs.
  local stats, stats_err = client:call_sync("get_session_stats", timeout_ms)
  if not stats then
    pcall(client.stop, client, DEFAULT_STOP_OPTS)
    return nil, "failed to capture baseline session stats: " .. tostring(stats_err)
  end

  budget_cfg.baseline = budget.capture_baseline(stats)
  local now = os.time()
  local run = {
    run_id = util.non_empty(opts.run_id) or ("run-" .. util.unique_token()),
    provider = "pide",
    role = util.non_empty(task_package.role) or "worker",
    status = "queued",
    partial = nil,
    reason = nil,
    parent_thread_id = opts.parent_thread_id,
    child_thread_id = nil,
    source_workspace_id = source_ws_id,
    execution_workspace_id = exec_ws.id,
    depth = tonumber(opts.depth) or 1,
    parent_run_id = opts.parent_run_id,
    session_file = state.sessionFile or client.session_file or stats.sessionFile,
    pid = client.pid,
    pgid = client.pgid,
    host = process.hostname(),
    start_token = util.unique_token(),
    budget = budget_cfg,
    dedupe_key = task_package.dedupe_key or opts.dedupe_key,
    result = nil,
    created_at = now,
    updated_at = now,
    ended_at = nil,
  }
  if ctx.fallback_notice then
    run.fallback_notice = ctx.fallback_notice
    run.requested_provider = ctx.requested_provider
  end

  local handle = {
    run_id = run.run_id,
    client = client,
    unsub = nil,
    budget_monitor = nil,
    stream_text = {},
    last_assistant_text = nil,
    evidence = {},
    evidence_seen = {},
    stop_requested = false,
    stop_reason = nil,
    aborted = false,
    failed_error = nil,
    last_transport_error = nil,
    rpc_in_flight = 0,
    terminal = false,
  }
  handle.budget_monitor = budget.new_monitor(run, {
    get_session_stats = function(cb)
      if handle.terminal or not handle.client or not handle.client:is_alive() then
        cb(false, nil)
        return
      end
      handle.client:get_session_stats(cb)
    end,
    steer = function(text, cb)
      if handle.terminal or not handle.client or not handle.client:is_alive() then
        cb(false, nil, "run process is not alive")
        return
      end
      handle.client:steer(text, cb)
    end,
    on_enter_summarizing = function(limit_name)
      if handle.terminal then
        return
      end
      local ok_tr = registry.transition(run, "budget_summarizing", { reason = limit_name })
      if ok_tr then
        registry.emit_status(run, limit_name)
      end
    end,
    on_exhausted = function(reason, abort_needed)
      if abort_needed then
        finalize_abort_and_stop(run, handle, "budget_exhausted", reason, { partial = true })
      else
        finalize_deferred(run, handle, "budget_exhausted", reason, { partial = true })
      end
    end,
    on_deferred_agent_end = function()
      if handle.terminal then
        return
      end
      finalize_agent_end(run, handle)
    end,
  })
  handles[run.run_id] = handle
  registry.put(run)
  attach_client_events(run, handle, exec_ws.root)

  -- Transition to running before prompt RPC so fast completions emit running -> completed in order.
  registry.transition(run, "running")
  handle.budget_monitor:start()
  registry.emit_status(run)

  local ok_prompt, rpc_err = call_client_sync(handle, "prompt", timeout_ms, prompt_text)
  if not ok_prompt then
    finalize_and_stop(run, handle, "failed", tostring(rpc_err))
    return nil, rpc_err
  end

  return run, nil
end

---@param run_id string|nil
---@return string|nil
function M.status(run_id)
  local run = registry.get(run_id)
  return run and run.status or nil
end

---@param run_id string|nil
---@param text string|nil
---@return boolean, string|nil
function M.steer(run_id, text)
  if type(text) ~= "string" or vim.trim(text) == "" then
    return false, "steer text must be a non-empty string"
  end
  local run, handle, err = resolve_active_handle(run_id)
  if not handle then
    return false, err
  end
  if run.status == "budget_summarizing" then
    return false, "run is summarizing due to budget limit"
  end
  local ok, rpc_err = call_client_sync(handle, "steer", DEFAULT_TIMEOUT_MS, text)
  if not ok then
    return false, rpc_err
  end
  return true, nil
end

---@param run_id string|nil
---@return boolean, string|nil
function M.interrupt(run_id)
  local _, handle, err = resolve_active_handle(run_id)
  if not handle then
    return false, err
  end
  local ok, rpc_err = call_client_sync(handle, "abort", DEFAULT_TIMEOUT_MS)
  if not ok then
    return false, rpc_err
  end
  return true, nil
end

---@param run_id string|nil
---@param opts? table
---@return boolean, string|nil
function M.stop(run_id, opts)
  opts = opts or {}
  local run = registry.get(run_id)
  if not run then
    return false, "unknown run: " .. tostring(run_id)
  end
  if not registry.is_active_status(run.status) then
    return false, "run is not active"
  end
  local handle = handles[run.run_id]
  if not handle then
    local reason = opts.reason or "stopped"
    registry.transition(run, "cancelled", { reason = reason })
    registry.emit_status(run, reason)
    registry.emit_result(run)
    return true, nil
  end
  handle.stop_requested = true
  handle.stop_reason = opts.reason or "stopped"
  finalize_and_stop(run, handle, "cancelled", handle.stop_reason, opts)
  return true, nil
end

---@param run_id string|nil
---@return table|nil
function M.result(run_id)
  local run = registry.get(run_id)
  if not run or not run.result then
    return nil
  end
  return {
    summary = run.result.summary,
    evidence = vim.deepcopy(run.result.evidence or {}),
    partial = run.partial,
  }
end

function M.reset()
  for _, handle in pairs(handles) do
    if handle.budget_monitor then
      handle.budget_monitor:dispose()
      handle.budget_monitor = nil
    end
    if handle.unsub then
      pcall(handle.unsub)
    end
    if handle.client and handle.client:is_alive() then
      pcall(handle.client.stop, handle.client, DEFAULT_STOP_OPTS)
    end
  end
  handles = {}
  budget.reset()

  local to_stop = {}
  for client in pairs(pending_stops) do
    table.insert(to_stop, client)
  end
  pending_stops = {}
  for _, client in ipairs(to_stop) do
    if client:is_alive() then
      pcall(client.stop, client, DEFAULT_STOP_OPTS)
    end
  end
end

return M
