--- Public subagents orchestration facade (L1 rank 15; depends only on L0, workspace, background).
---
--- Provider coexistence & D10 tool-naming avoidance constraint:
--- Main threads keep user extensions intact (including `pi-subagents`). If pide
--- ever exposes agent-facing dispatch tools to Pi, their names MUST avoid
--- `subagent*`, `contact_supervisor`, `structured_output`, and `bg_wait`, because
--- duplicate tool names collide with `pi-subagents` and cause Pi to refuse startup.
local autonomy = require("pide.subagents.autonomy")
local budget = require("pide.subagents.budget")
local config = require("pide.config")
local detect = require("pide.subagents.detect")
local limits = require("pide.subagents.limits")
local native = require("pide.subagents.native")
local provider = require("pide.subagents.provider")
local registry = require("pide.subagents.registry")
local runs = require("pide.subagents.runs")
local task_pkg = require("pide.subagents.task_package")
local util = require("pide.util")
local workspace = require("pide.workspace")
local workspace_select = require("pide.subagents.workspace_select")

local M = {}

M.RESERVED_EXTERNAL_TOOL_PATTERNS = vim.deepcopy(detect.RESERVED_EXTERNAL_TOOL_PATTERNS)

local settings = nil
local flush_emitter = util.new_emitter()
local leave_augroup = nil
local leave_autocmd_id = nil
local workspace_open_unsub = nil
local wired_stores = setmetatable({}, { __mode = "k" })
local flush_in_progress = false
local flushed_in_tick = false
local flush_generation = 0

local function current_settings()
  return settings or config.get().subagents
end

local function flush_state()
  if flush_in_progress or flushed_in_tick then
    return
  end
  flush_in_progress = true
  flushed_in_tick = true
  local gen = flush_generation
  local active = registry.active_runs()
  pcall(flush_emitter.emit, active)
  for _, ws in ipairs(workspace.list()) do
    if not workspace.is_read_only(ws) then
      pcall(ws.store.flush, ws.store)
    end
  end
  flush_in_progress = false
  vim.schedule(function()
    if gen == flush_generation then
      flushed_in_tick = false
    end
  end)
end

local function handle_leave()
  -- Persist latest state first without stopping detached runs (D31 / B0-1).
  pcall(flush_state)
  local notice = M.format_leave_notice()
  if notice then
    pcall(util.notify, notice, vim.log.levels.WARN)
    pcall(vim.api.nvim_echo, { { notice, "WarningMsg" } }, true, {})
  end
end

local function wire_workspace_close_hook(ws)
  if workspace.is_read_only(ws) or wired_stores[ws.store] then
    return
  end
  local store_ref = ws.store
  wired_stores[store_ref] = store_ref:on_before_close(function()
    if not wired_stores[store_ref] then
      return
    end
    wired_stores[store_ref] = nil
    if not leave_autocmd_id then
      return
    end
    pcall(flush_state)
  end)
end

local function ensure_leave_hooks()
  for _, ws in ipairs(workspace.list()) do
    wire_workspace_close_hook(ws)
  end
  if not workspace_open_unsub then
    workspace_open_unsub = workspace.on_open(wire_workspace_close_hook)
  end
  if leave_autocmd_id then
    return
  end
  leave_augroup = vim.api.nvim_create_augroup("PideSubagentsLeave", { clear = true })
  leave_autocmd_id = vim.api.nvim_create_autocmd("VimLeavePre", {
    group = leave_augroup,
    callback = function()
      -- One unhandled throw in VimLeavePre cancels later handlers and VimLeave.
      pcall(handle_leave)
    end,
  })
end

local function clear_leave_hooks()
  if workspace_open_unsub then
    local unsub = workspace_open_unsub
    workspace_open_unsub = nil
    pcall(unsub)
  end
  if leave_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, leave_augroup)
    leave_augroup = nil
  end
  leave_autocmd_id = nil
  flush_generation = flush_generation + 1
  flush_in_progress = false
  flushed_in_tick = false
end

local function finish_queued_run(run, to_status, reason)
  if run.status ~= "queued" then
    return false
  end
  local ok = registry.finalize_terminal(run, to_status, { reason = reason })
  if ok then
    runs.persist_run(run)
  end
  return ok
end

local function build_spawn_only_runner(selection, task_package, opts, ctx, check)
  if type(task_package) ~= "table" then
    return nil, nil, "task_package must be a table"
  end

  local source_ws_id = opts.source_workspace_id
  if not source_ws_id then
    local cur = workspace.current()
    source_ws_id = cur and cur.id or nil
  end
  local exec_ws_id = opts.execution_workspace_id
    or (type(task_package.workspace) == "table" and task_package.workspace.ws_id)
    or source_ws_id

  local now = os.time()
  local run = {
    run_id = util.non_empty(opts.run_id) or ("run-" .. util.unique_token()),
    provider = selection.name,
    role = util.non_empty(task_package.role) or "worker",
    status = "queued",
    partial = nil,
    reason = nil,
    parent_thread_id = opts.parent_thread_id,
    child_thread_id = nil,
    source_workspace_id = source_ws_id,
    execution_workspace_id = exec_ws_id,
    depth = check.depth,
    parent_run_id = check.parent_run_id or opts.parent_run_id,
    session_file = opts.session_file,
    pid = nil,
    pgid = nil,
    dedupe_key = task_package.dedupe_key or opts.dedupe_key,
    result = nil,
    created_at = now,
    updated_at = now,
    ended_at = nil,
  }
  if selection.fallback_notice then
    run.fallback_notice = selection.fallback_notice
    run.requested_provider = selection.requested
  end

  local spawn_opts = vim.tbl_extend("force", {}, opts, {
    run_id = run.run_id,
  })

  local function start_fn(is_queued)
    if is_queued and run.status ~= "queued" then
      return nil, "run is no longer queued"
    end
    local emitted_ids = {}
    local unsub = registry.on_event(function(ev)
      if type(ev) == "table" and ev.type == "run_status" and ev.run_id then
        emitted_ids[ev.run_id] = true
      end
    end)
    local started, spawn_err = selection.impl.spawn(task_package, spawn_opts, ctx)
    unsub()
    if not started then
      if is_queued then
        finish_queued_run(run, "failed", tostring(spawn_err or "spawn_failed"))
      end
      return nil, spawn_err
    end

    started.run_id = started.run_id or run.run_id
    started.provider = started.provider or selection.name
    if is_queued and run.status ~= "queued" then
      pcall(selection.impl.stop, started.run_id, { reason = run.reason or "stopped" })
      return nil, "run cancelled before start"
    end
    if started ~= run then
      for k, v in pairs(started) do
        run[k] = v
      end
    end
    registry.put(started)
    if not emitted_ids[started.run_id] and started.status and started.status ~= "queued" then
      registry.emit_status(started)
    end
    return started, nil
  end

  return run, start_fn, nil
end

local function prepare_spawn(selection, task_package, opts, ctx, check)
  if type(selection.impl.prepare) == "function" then
    return selection.impl.prepare(task_package, opts, ctx)
  end
  return build_spawn_only_runner(selection, task_package, opts, ctx, check)
end

local function resolve_run_provider(run_id)
  local run = registry.get(run_id)
  if not run then
    return nil, nil, "unknown run: " .. tostring(run_id)
  end
  local impl, err = provider.get(run.provider)
  if not impl then
    return run, nil, "bound provider unavailable: " .. tostring(err)
  end
  return run, impl, nil
end

---@param opts? table
---@return table
function M.setup(opts)
  local base = vim.deepcopy(config.get().subagents)
  if type(opts) == "table" then
    settings = vim.tbl_deep_extend("force", base, opts)
  else
    settings = base
  end
  ensure_leave_hooks()
  limits.set_settings_getter(current_settings)
  return vim.deepcopy(settings)
end

---@param input table
---@param opts? table
---@return PideTaskPackage|nil, string|nil
function M.build_task_package(input, opts)
  local build_opts = type(opts) == "table" and vim.tbl_extend("force", {}, opts) or {}
  if build_opts.settings == nil then
    build_opts.settings = current_settings()
  end
  if
    (build_opts.enforce_capabilities == true or build_opts.provider ~= nil)
    and build_opts.capabilities == nil
  then
    build_opts.capabilities = M.effective_capabilities(build_opts.provider)
  end
  return task_pkg.build(input, build_opts)
end

---@param task_package table
---@param opts? table
---@return table|nil, table|string|nil
function M.spawn(task_package, opts)
  opts = opts or {}
  local cfg = current_settings()
  ensure_leave_hooks()

  local check, limit_err = limits.check_spawn(opts, cfg)
  if not check then
    return nil, limit_err
  end

  local _, budget_err = budget.resolve(opts, cfg)
  if budget_err then
    return nil, budget_err
  end

  local selection, sel_err = provider.select(opts, cfg)
  if not selection then
    return nil, sel_err
  end

  local ctx = {
    settings = cfg,
    depth = check.depth,
    parent_run_id = check.parent_run_id,
    fallback_notice = selection.fallback_notice,
    requested_provider = selection.requested,
  }

  local run, start_fn, prep_err = prepare_spawn(selection, task_package, opts, ctx, check)
  if not run then
    return nil, prep_err
  end

  limits.record_spawn(check.parent_thread_id, run.run_id)

  if limits.has_queued() or not limits.has_slot(cfg) then
    local ok_persist, perr = runs.persist_run(run)
    if not ok_persist then
      limits.remove_queued(run.run_id)
      registry.remove(run.run_id)
      limits.rollback_spawn(check.parent_thread_id, run.run_id)
      return nil, perr
    end
    registry.put(run)
    limits.enqueue(run, function()
      return start_fn(true)
    end, current_settings)
    registry.emit_status(run)
    if limits.has_slot(cfg) then
      limits.schedule_drain()
    end
    return run, nil
  end

  limits.mark_starting(run.run_id)
  local started, start_err = start_fn(false)
  limits.unmark_starting(run.run_id)
  if not started then
    limits.rollback_spawn(check.parent_thread_id, run.run_id)
    if limits.has_queued() and limits.has_slot(cfg) then
      limits.schedule_drain()
    end
    return nil, start_err
  end
  return started, nil
end

---@param task_packages table[]
---@param opts? table
---@return table[]|nil, table|string|nil
function M.spawn_fanout(task_packages, opts)
  if type(task_packages) ~= "table" or #task_packages == 0 then
    return nil, "task_packages must be a non-empty list"
  end
  for idx, pkg in ipairs(task_packages) do
    if type(pkg) ~= "table" then
      return nil, string.format("task_packages[%d] must be a table", idx)
    end
  end

  opts = opts or {}
  local cfg = current_settings()
  ensure_leave_hooks()

  local check, limit_err = limits.check_spawn(opts, cfg, { count = #task_packages })
  if not check then
    return nil, limit_err
  end

  local _, budget_err = budget.resolve(opts, cfg)
  if budget_err then
    return nil, budget_err
  end

  local source_ws, src_err = workspace_select.resolve_source_workspace(opts)
  if not source_ws then
    return nil, src_err
  end
  if workspace.is_read_only(source_ws) then
    return nil, "read_only"
  end

  local caps = M.effective_capabilities(opts.provider)
  for idx, pkg in ipairs(task_packages) do
    if not task_pkg.has_prompt_content(pkg) then
      return nil,
        string.format(
          "task_packages[%d] requires goal, completion, instructions, or comment_block",
          idx
        )
    end
    local mode = pkg.context_mode == nil and "fresh" or pkg.context_mode
    local ok_mode, mode_err = task_pkg.validate_context_mode(mode, caps)
    if not ok_mode then
      return nil, mode_err
    end
  end

  local spawned = {}
  local errors = {}
  for idx, pkg in ipairs(task_packages) do
    local run_opts = vim.tbl_extend("force", {}, opts)
    run_opts.source_workspace_id = source_ws.id
    run_opts.run_id = nil

    local run_pkg = pkg
    local task_ws = type(pkg.workspace) == "table" and pkg.workspace or {}
    local requested_mode = util.non_empty(task_ws.mode) or workspace_select.WORKSPACE_MODES.WORKTREE
    if requested_mode == workspace_select.WORKSPACE_MODES.WORKTREE then
      run_opts.execution_workspace_id = nil
      if type(pkg.workspace) == "table" and pkg.workspace.ws_id ~= nil then
        run_pkg = vim.tbl_extend("force", {}, pkg)
        run_pkg.workspace = vim.tbl_extend("force", {}, pkg.workspace)
        run_pkg.workspace.ws_id = nil
      end
    end

    local run, err = M.spawn(run_pkg, run_opts)
    if run then
      table.insert(spawned, run)
    else
      table.insert(errors, { index = idx, error = err })
    end
  end

  if #errors > 0 then
    return spawned, errors
  end
  return spawned, nil
end

---@param run_id string|nil
---@return table|nil
function M.get(run_id)
  return registry.get(run_id)
end

---@param run_id string|nil
---@param thread_id string|nil
---@return boolean, string|nil
function M.set_child_thread_id(run_id, thread_id)
  local existing = registry.get(run_id)
  local prev_child_id = existing and existing.child_thread_id or nil
  local prev_updated_at = existing and existing.updated_at or nil
  local ok, err = registry.set_child_thread_id(run_id, thread_id)
  if not ok then
    return false, err
  end
  local run = registry.get(run_id)
  if run then
    local ok_persist, perr = runs.persist_run(run)
    if not ok_persist then
      registry.set_child_thread_id(run_id, prev_child_id)
      run.updated_at = prev_updated_at
      return false, perr
    end
  end
  return true, nil
end

---@param run_id string|nil
---@param reason? string
---@return boolean, string|nil
function M.mark_incomplete(run_id, reason)
  return runs.mark_incomplete(run_id, reason, {
    is_live_run = native.has_live_handle,
  })
end

---@param run_id string|nil
---@return boolean, string|nil
function M.mark_orphaned(run_id)
  local existing = registry.get(run_id)
  local prev_orphaned = existing and existing.orphaned
  local prev_updated_at = existing and existing.updated_at or nil
  local ok, err = registry.mark_orphaned(run_id)
  if not ok then
    return false, err
  end
  local run = registry.get(run_id)
  if run then
    local ok_persist, perr = runs.persist_run(run)
    if not ok_persist then
      run.orphaned = prev_orphaned
      run.updated_at = prev_updated_at
      return false, perr
    end
  end
  return true, nil
end

---@param ws_id? string
---@return table[]
function M.list(ws_id)
  return registry.list(ws_id)
end

---@param ws_id? string
---@return table[]
function M.active_runs(ws_id)
  return registry.active_runs(ws_id)
end

---@param run_id string|nil
---@return boolean
function M.is_live_run(run_id)
  local run = registry.get(run_id)
  if not run then
    return false
  end
  if limits.is_queued(run.run_id) then
    return true
  end
  if run.provider == "pide" then
    return native.has_live_handle(run.run_id)
  end
  local impl = provider.get(run.provider)
  if impl and type(impl.has_live_handle) == "function" then
    return impl.has_live_handle(run.run_id) == true
  end
  return registry.is_active_status(run.status)
    and run.recovered_state ~= "detached_running"
    and run.recovered_state ~= "incomplete"
    and run.read_only ~= true
end

---@param run_id string|nil
---@return string|nil
function M.status(run_id)
  local run, impl = resolve_run_provider(run_id)
  if not run then
    return nil
  end
  if run.status == "queued" then
    return run.status
  end
  if impl then
    return impl.status(run.run_id) or run.status
  end
  return run.status
end

---@param run_id string|nil
---@param text string|nil
---@return boolean, string|nil
function M.steer(run_id, text)
  local run, impl, err = resolve_run_provider(run_id)
  if not impl then
    return false, err
  end
  return impl.steer(run.run_id, text)
end

---@param run_id string|nil
---@return table|nil
function M.pending_ui_request(run_id)
  local run, impl = resolve_run_provider(run_id)
  if not run then
    return nil
  end
  if impl and type(impl.pending_ui_request) == "function" then
    return impl.pending_ui_request(run.run_id)
  end
  return run.pending_ui_request
end

---@param run_id string|nil
---@param reply { value?: string, confirmed?: boolean, cancelled?: boolean }
---@param request_key? string|table
---@return boolean, string|nil
function M.respond_ui(run_id, reply, request_key)
  local run, impl, err = resolve_run_provider(run_id)
  if not impl then
    return false, err
  end
  if type(impl.respond_ui) ~= "function" then
    return false, "respond_ui_not_supported"
  end
  return impl.respond_ui(run.run_id, reply, request_key)
end

---@param req table|string|nil
---@return table
function M.classify_ui_request(req)
  return autonomy.classify_request(req)
end

---@param req table|nil
---@return table
function M.evaluate_ui_request(req)
  return autonomy.evaluate_request(req)
end

---@param req table|nil
---@return boolean, string|nil
function M.is_high_risk_ui_request(req)
  return autonomy.is_high_risk(req)
end

---@param run_id string|nil
---@return boolean, string|nil
function M.interrupt(run_id)
  local run, impl, err = resolve_run_provider(run_id)
  if not impl then
    return false, err
  end
  if type(impl.interrupt) ~= "function" then
    return false, "interrupt_not_supported"
  end
  return impl.interrupt(run.run_id)
end

local STOP_TERMINAL_STATUSES = {
  cancelled = true,
  failed = true,
}

---@param run_id string|nil
---@param opts? table
---@return boolean, string|nil
function M.stop(run_id, opts)
  opts = opts or {}
  local target_status = opts.status == nil and "cancelled" or opts.status
  if not STOP_TERMINAL_STATUSES[target_status] then
    return false, "invalid stop status: " .. tostring(opts.status)
  end
  local run, impl, err = resolve_run_provider(run_id)
  if not impl then
    return false, err
  end
  if limits.remove_queued(run.run_id) then
    return finish_queued_run(run, target_status, opts.reason or "stopped"), nil
  end
  return impl.stop(run.run_id, opts)
end

local function stop_runs(run_list, opts)
  local count = 0
  for _, run in ipairs(run_list) do
    if M.stop(run.run_id, opts) then
      count = count + 1
    end
  end
  return count
end

---@param opts? table
---@return integer
function M.stop_all(opts)
  opts = opts or {}
  local active = registry.active_runs(opts.ws_id)
  local queued = {}
  local running = {}
  for _, run in ipairs(active) do
    if run.status == "queued" then
      table.insert(queued, run)
    else
      table.insert(running, run)
    end
  end

  -- Cancel queued runs first so stopping running runs cannot promote them.
  return stop_runs(queued, opts) + stop_runs(running, opts)
end

---@param run_id string|nil
---@return table|nil, string|nil
function M.resume(run_id)
  local run, impl, err = resolve_run_provider(run_id)
  if not impl then
    return nil, err
  end
  if type(impl.resume) ~= "function" then
    return nil, "resume_not_supported"
  end
  return impl.resume(run.run_id)
end

---@param run_id string|nil
---@return table|nil
function M.result(run_id)
  local run, impl = resolve_run_provider(run_id)
  if not run then
    return nil
  end
  if impl then
    local res = impl.result(run.run_id)
    if res ~= nil then
      return res
    end
  end
  return run.result and vim.deepcopy(run.result) or nil
end

---@param provider_name? string
---@return table
function M.capabilities(provider_name)
  return provider.capabilities(provider_name, current_settings())
end

---@param provider_name? string
---@return table
function M.effective_capabilities(provider_name)
  local caps = M.capabilities(provider_name)
  if
    type(caps) == "table"
    and caps.available == false
    and util.non_empty(caps.fallback_provider)
  then
    local fb = M.capabilities(caps.fallback_provider)
    if type(fb) == "table" then
      fb = vim.deepcopy(fb)
      fb.requested_provider = caps.provider
      fb.fallback = true
      fb.fallback_notice = caps.fallback_notice
      return fb
    end
  end
  return caps
end

---@param provider_name? string
---@return string[]
function M.supported_context_modes(provider_name)
  return task_pkg.supported_context_modes_from_caps(M.effective_capabilities(provider_name))
end

---@param context_mode any
---@param provider_name? string
---@return boolean, string|nil, string[]
function M.validate_context_mode(context_mode, provider_name)
  return task_pkg.validate_context_mode(context_mode, M.effective_capabilities(provider_name))
end

---@param value any
---@return table|nil, string|nil
function M.normalize_workspace_spec(value)
  return task_pkg.normalize_workspace_spec(value)
end

---@param opts? table
---@return PidePiSubagentsDetection
function M.detect_pi_subagents(opts)
  return detect.detect(opts)
end

---@param tool_name any
---@return boolean
function M.is_external_delegation_tool(tool_name)
  return detect.is_external_delegation_tool(tool_name)
end

---@param ws table|string
---@return table[], string|nil
function M.restore_workspace(ws)
  local resolved = type(ws) == "string" and workspace.get(ws) or ws
  if type(resolved) == "table" then
    wire_workspace_close_hook(resolved)
  end
  return runs.restore_workspace(ws, {
    is_live_run = native.has_live_handle,
  })
end

---@param ws_or_id table|string|nil
---@return string|nil
function M.load_error(ws_or_id)
  return runs.load_error(ws_or_id)
end

---@param ws_id? string
function M.flush(ws_id)
  runs.flush(ws_id)
end

---@param record table|nil
---@return PideRunProcessProbe
function M.probe_run_process(record)
  return runs.probe_run_process(record)
end

---@param fn fun(ev: table)
---@return fun() unsubscribe
function M.on_event(fn)
  return registry.on_event(fn)
end

---@param fn fun(active_runs: table[])
---@return fun() unsubscribe
function M.on_flush(fn)
  assert(type(fn) == "function", "subagents.on_flush expects a function")
  ensure_leave_hooks()
  return flush_emitter.on(fn)
end

---@param run_list? table[]
---@return string|nil
function M.format_leave_notice(run_list)
  local active = run_list or registry.active_runs()
  if type(active) ~= "table" or #active == 0 then
    return nil
  end
  local lines = {
    string.format(
      "pide.nvim exiting with %d active subagent run(s) (detached; not stopped by VimLeavePre):",
      #active
    ),
  }
  for _, run in ipairs(active) do
    table.insert(
      lines,
      string.format(
        "  - %s [role=%s, status=%s, workspace=%s, session=%s]",
        tostring(run.run_id),
        tostring(run.role or "worker"),
        tostring(run.status or "unknown"),
        tostring(run.execution_workspace_id or "(none)"),
        tostring(run.session_file or "(pending)")
      )
    )
  end
  table.insert(
    lines,
    "Note: Pi RPC subagents terminate when stdio closes; restart reconciles .pide/ state"
      .. " and restores them as read-only incomplete history (no auto-rerun)."
  )
  return table.concat(lines, "\n")
end

local function flush_and_cancel_runs_index(store_ref)
  if not store_ref then
    return
  end
  if not store_ref.closed and not store_ref.read_only then
    pcall(store_ref.flush, store_ref, runs.RUNS_INDEX_FILE)
  end
  pcall(store_ref.cancel_pending, store_ref, runs.RUNS_INDEX_FILE)
end

function M.reset()
  M.stop_all()
  local seen_stores = {}
  for store_ref, unsub in pairs(wired_stores) do
    seen_stores[store_ref] = true
    flush_and_cancel_runs_index(store_ref)
    if type(unsub) == "function" then
      pcall(unsub)
    end
  end
  for _, list in ipairs({ workspace.list(), workspace.list_archived() }) do
    for _, ws in ipairs(list) do
      local store_ref = ws and ws.store
      if store_ref and not seen_stores[store_ref] then
        seen_stores[store_ref] = true
        flush_and_cancel_runs_index(store_ref)
      end
    end
  end
  wired_stores = setmetatable({}, { __mode = "k" })
  clear_leave_hooks()
  flush_emitter.clear()
  limits.reset()
  native.reset()
  budget.reset()
  provider.reset()
  runs.reset()
  registry.reset()
  workspace_select.reset()
  settings = nil
end

return M
