--- D27 `run <-> child Thread` adoption, run-to-thread status mapping, and D9 rollback.
local subagents = require("pide.subagents")
local thread_fork = require("pide.thread.fork")
local thread_run_binding = require("pide.thread.run_binding")
local thread_store = require("pide.thread.store")
local transcript = require("pide.thread.transcript")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local RUN_STATUS_TO_THREAD_STATUS = {
  queued = "idle",
  running = "running",
  budget_summarizing = "running",
  completed = "unread",
  budget_exhausted = "unread",
  failed = "failed",
  cancelled = "interrupted",
}

local ACTIVE_RUN_STATUSES = {
  queued = true,
  running = true,
  budget_summarizing = true,
}

local TERMINAL_RUN_STATUSES = {
  completed = true,
  budget_exhausted = true,
  failed = true,
  cancelled = true,
}

local adopted_unsubs = {}

local function cleanup_subscription(run_id)
  local unsub = adopted_unsubs[run_id]
  if unsub then
    adopted_unsubs[run_id] = nil
    pcall(unsub)
  end
end

local function rollback_run(run_id, reason)
  cleanup_subscription(run_id)
  thread_run_binding.unbind(run_id)
  pcall(subagents.set_child_thread_id, run_id, nil)
  pcall(subagents.stop, run_id, {
    status = "failed",
    reason = "adopt_failed: " .. tostring(reason),
  })
end

local function messages_changed(prev, next_msgs)
  if #prev ~= #next_msgs then
    return true
  end
  for i = 1, #next_msgs do
    local a, b = prev[i], next_msgs[i]
    if a.entry_id ~= b.entry_id or a.role ~= b.role or a.text ~= b.text then
      return true
    end
  end
  return false
end

---@param th table
---@param hooks? table
---@param opts? { session_file?: string, persist?: boolean, emit?: boolean }
---@return boolean changed
function M.sync_transcript(th, hooks, opts)
  opts = opts or {}
  if type(th) ~= "table" then
    return false
  end
  local run = th.run_id and subagents.get(th.run_id) or nil
  local session_file = util.non_empty(opts.session_file)
    or (run and util.non_empty(run.session_file))
    or util.non_empty(th.session_file)
  if not session_file then
    return false
  end
  if not util.non_empty(th.session_file) then
    th.session_file = session_file
  end

  local entries = thread_fork.get_history_entries({
    ws_id = th.ws_id,
    session_file = session_file,
    messages = {},
  })
  if #entries == 0 or not messages_changed(th.messages or {}, entries) then
    return false
  end

  th.messages = entries
  for i = #entries, 1, -1 do
    local eid = entries[i] and entries[i].entry_id
    if type(eid) == "string" and eid ~= "" then
      th.leaf_entry_id = eid
      break
    end
  end

  if hooks and type(hooks.runtime_for) == "function" then
    local rt = hooks.runtime_for(th)
    if rt and type(rt.seen_entries) == "table" then
      transcript.seed_seen(rt.seen_entries, th.messages, th.session_file)
    end
  end
  if
    opts.persist ~= false
    and not thread_store.is_workspace_read_only(th.ws_id)
    and hooks
    and type(hooks.persist_workspace) == "function"
  then
    hooks.persist_workspace(th.ws_id)
  end
  if opts.emit ~= false and hooks and type(hooks.emit_event) == "function" then
    hooks.emit_event({ type = "transcript_updated", thread_id = th.id })
  end
  return true
end

local function build_entry_lineage(opts, parent_thread)
  if type(opts.entry_lineage) == "table" then
    return vim.deepcopy(opts.entry_lineage)
  end
  local fork_entry_id = util.non_empty(opts.fork_entry_id)
  if not fork_entry_id then
    return {}
  end
  local lineage = {}
  if parent_thread and type(parent_thread.entry_lineage) == "table" then
    for _, eid in ipairs(parent_thread.entry_lineage) do
      table.insert(lineage, eid)
    end
  end
  if lineage[#lineage] ~= fork_entry_id then
    table.insert(lineage, fork_entry_id)
  end
  return lineage
end

local function build_controller(run_id)
  local function handle_respond_ui(reply, opts)
    local req_key = type(opts) == "table" and opts.request_key or opts
    return subagents.respond_ui(run_id, reply, req_key)
  end
  return {
    steer = function(payload)
      local text = type(payload) == "table" and payload.text or payload
      return subagents.steer(run_id, text)
    end,
    interrupt = function()
      return subagents.interrupt(run_id)
    end,
    abort = function()
      return subagents.interrupt(run_id)
    end,
    stop = function()
      return subagents.stop(run_id)
    end,
    respond_ui = handle_respond_ui,
    extension_ui_response = handle_respond_ui,
  }
end

---@param run_status string|nil
---@return string|nil
function M.map_run_status(run_status)
  return RUN_STATUS_TO_THREAD_STATUS[run_status]
end

local RESTORED_RUN_STATUS_TO_THREAD_STATUS = {
  completed = "idle",
  cancelled = "interrupted",
  failed = "failed",
  budget_exhausted = "failed",
}

---@param th table|nil
---@return boolean
function M.is_subagent_thread(th)
  return type(th) == "table" and (th.run_id ~= nil or th.origin == "subagent")
end

---@param th table
---@param hooks? table
---@param opts? { raw_messages?: table[], raw_leaf_entry_id?: string|nil, read_only?: boolean }
function M.reconcile_restored_thread(th, hooks, opts)
  opts = opts or {}
  local synced = M.sync_transcript(th, hooks, {
    session_file = th.session_file,
    persist = false,
    emit = false,
  })
  if not synced and opts.raw_messages ~= nil then
    local rt = hooks and type(hooks.runtime_for) == "function" and hooks.runtime_for(th) or nil
    if rt then
      transcript.load_fallback_messages(th, rt.seen_entries, opts.raw_messages)
    end
    th.leaf_entry_id = opts.raw_leaf_entry_id
  end

  local ws_read_only = opts.read_only == true or thread_store.is_workspace_read_only(th.ws_id)
  local run_id = util.non_empty(th.run_id)
  local run = run_id and subagents.get(run_id) or nil
  local run_child_id = run and util.non_empty(run.child_thread_id) or nil

  th.read_only = true
  th.recovery_notice = nil

  if not run or run_child_id ~= th.id then
    th.status = "failed"
    th.recovered_state = "incomplete"
    if run and not run_child_id and not ws_read_only then
      subagents.mark_incomplete(run.run_id, "incomplete_after_restart")
    end
    return
  end

  if run.recovered_state == "detached_running" then
    th.status = "running"
    th.recovered_state = "detached_running"
    th.recovery_notice = string.format(
      "Detached subagent run %s is still running (read-only transcript; press X to stop).",
      run.run_id
    )
    return
  end

  if run.recovered_state == "incomplete" then
    th.status = "failed"
    th.recovered_state = "incomplete"
    return
  end

  local mapped = RESTORED_RUN_STATUS_TO_THREAD_STATUS[run.status]
  if mapped then
    th.status = mapped
    th.recovered_state = run.recovered_state
  else
    th.status = "failed"
    th.recovered_state = "incomplete"
  end
end

---@class PideAdoptRunOpts
---@field parent_thread_id? string
---@field fork_entry_id? string
---@field entry_lineage? string[]
---@field title? string
---@field execution_workspace_id? string
---@field provider? string
---@field model? string
---@field thinking? string

---@param run_id string
---@param opts? PideAdoptRunOpts
---@param hooks table
---@return table|nil, string|nil
function M.adopt_run(run_id, opts, hooks)
  opts = opts or {}
  if type(run_id) ~= "string" or run_id == "" then
    return nil, "invalid run_id"
  end

  local existing_tid = thread_run_binding.by_run(run_id)
  if existing_tid then
    return nil, "run already adopted: " .. run_id
  end

  local run = subagents.get(run_id)
  if not run then
    rollback_run(run_id, "unknown_run")
    return nil, "unknown run: " .. run_id
  end

  if util.non_empty(run.child_thread_id) then
    return nil, "run already adopted: " .. run_id
  end

  local exec_ws_id = opts.execution_workspace_id
  if exec_ws_id == nil then
    exec_ws_id = run.execution_workspace_id
  end
  local ws, ws_err = workspace.resolve(exec_ws_id, { writable = true })
  if not ws then
    rollback_run(run_id, ws_err == "read_only" and "read_only" or "unknown_workspace")
    return nil, ws_err
  end

  local parent_id = util.non_empty(opts.parent_thread_id) or util.non_empty(run.parent_thread_id)
  local parent_thread = parent_id and hooks.get_thread(parent_id) or nil
  local fork_entry_id = util.non_empty(opts.fork_entry_id)
  local lineage = build_entry_lineage(opts, parent_thread)
  local title = util.non_empty(opts.title)
    or string.format("Subagent (%s)", util.non_empty(run.role) or "worker")
  local initial_status = M.map_run_status(run.status) or "idle"
  local is_active = ACTIVE_RUN_STATUSES[run.status] == true
  local initial_pending_ui = is_active and subagents.pending_ui_request(run_id) or nil
  local has_pending_ui = type(initial_pending_ui) == "table"
  if has_pending_ui then
    initial_status = "needs_input"
  end

  local bind_err = nil
  local created_id = nil
  local ok_reg, th_or_err, reg_err = pcall(hooks.register_thread, ws, {
    title = title,
    origin = "subagent",
    run_id = run_id,
    parent_id = parent_id,
    fork_entry_id = fork_entry_id,
    entry_lineage = lineage,
    session_file = run.session_file,
    provider = util.non_empty(opts.provider),
    model = util.non_empty(opts.model),
    thinking = util.non_empty(opts.thinking),
  }, function(th, rt)
    created_id = th.id
    if is_active then
      local bound, err = thread_run_binding.bind(run_id, th.id, {
        controller = build_controller(run_id),
      })
      if not bound then
        bind_err = err or "bind_failed"
        error(bind_err, 0)
      end

      adopted_unsubs[run_id] = subagents.on_event(function(ev)
        if type(ev) ~= "table" or ev.run_id ~= run_id then
          return
        end
        local cur_th = hooks.get_thread(th.id)
        if ev.type == "run_needs_confirmation" then
          if cur_th then
            local head = subagents.pending_ui_request(run_id)
            cur_th.pending_ui_request = head and vim.deepcopy(head) or vim.deepcopy(ev.request)
            hooks.runtime_for(cur_th):set_status("needs_input")
            if type(hooks.emit_event) == "function" then
              hooks.emit_event({
                type = "needs_input",
                thread_id = cur_th.id,
                request = vim.deepcopy(ev.request),
                request_id = ev.request_id
                  or (type(ev.request) == "table" and ev.request.id or nil),
                request_key = ev.request_key
                  or (type(ev.request) == "table" and ev.request.request_key or nil),
                client_id = ev.client_id,
                run_id = run_id,
                reason = ev.reason,
                pending_count = ev.pending_count,
              })
            end
          end
          return
        elseif ev.type == "run_confirmation_resolved" then
          if cur_th then
            local next_head = subagents.pending_ui_request(run_id)
            cur_th.pending_ui_request = next_head and vim.deepcopy(next_head) or nil
            if type(hooks.emit_event) == "function" then
              hooks.emit_event({
                type = "ui_request_resolved",
                thread_id = cur_th.id,
                run_id = run_id,
                request_id = ev.request_id,
                request_key = ev.request_key,
                client_id = ev.client_id,
                method = ev.method,
                reply = ev.reply and vim.deepcopy(ev.reply) or nil,
                reason = ev.reason,
                remaining = ev.remaining,
              })
            end
            if
              cur_th.pending_ui_request == nil
              and cur_th.status == "needs_input"
              and ev.terminal ~= true
              and not TERMINAL_RUN_STATUSES[ev.reason]
            then
              hooks.runtime_for(cur_th):set_status("running")
            end
          end
          return
        elseif ev.type == "run_notification" then
          if cur_th and type(hooks.emit_event) == "function" then
            hooks.emit_event({
              type = "extension_ui_notification",
              thread_id = cur_th.id,
              method = ev.method,
              request = vim.deepcopy(ev.request),
              request_id = ev.request_id or (type(ev.request) == "table" and ev.request.id or nil),
              request_key = ev.request_key,
              client_id = ev.client_id,
              run_id = run_id,
            })
          end
          return
        elseif ev.type == "run_autonomous_decision" then
          if cur_th and type(hooks.emit_event) == "function" then
            hooks.emit_event({
              type = "autonomous_decision",
              thread_id = cur_th.id,
              decision = vim.deepcopy(ev.decision),
              run_id = run_id,
            })
          end
          return
        elseif ev.type ~= "run_status" then
          return
        end

        local mapped = M.map_run_status(ev.status)
        local is_terminal = TERMINAL_RUN_STATUSES[ev.status] == true
        if cur_th then
          local synced = false
          if is_terminal then
            cur_th.pending_ui_request = nil
            synced = M.sync_transcript(cur_th, hooks, { persist = false, emit = false })
          end
          if mapped then
            local cur_rt = hooks.runtime_for(cur_th)
            cur_rt:set_status(mapped)
          end
          if (mapped or synced) and not thread_store.is_workspace_read_only(cur_th.ws_id) then
            hooks.persist_workspace(cur_th.ws_id)
          end
          if synced and type(hooks.emit_event) == "function" then
            hooks.emit_event({ type = "transcript_updated", thread_id = cur_th.id })
          end
        end
        if is_terminal then
          cleanup_subscription(run_id)
          thread_run_binding.unbind(run_id)
        end
      end)
    end

    local ok_child, child_err = subagents.set_child_thread_id(run_id, th.id)
    if not ok_child then
      bind_err = child_err or "set_child_thread_id_failed"
      error(bind_err, 0)
    end
    if has_pending_ui then
      th.pending_ui_request = vim.deepcopy(initial_pending_ui)
    end
    M.sync_transcript(th, hooks, {
      session_file = run.session_file,
      persist = false,
      emit = false,
    })
    if initial_status ~= "idle" then
      rt:set_status(initial_status)
    end
  end)

  if not ok_reg or not th_or_err then
    if created_id then
      hooks.remove_thread(created_id)
    end
    local reason = bind_err or (not ok_reg and tostring(th_or_err) or tostring(reg_err))
    rollback_run(run_id, reason)
    return nil, reason
  end

  return th_or_err, nil
end

local function split_model_spec(model)
  if type(model) ~= "string" or model == "" then
    return nil, nil
  end
  local slash = model:find("/", 1, true)
  if slash then
    return model:sub(1, slash - 1), model:sub(slash + 1)
  end
  return nil, model
end

local function derive_task_title(pkg)
  local role = type(pkg) == "table" and util.non_empty(pkg.role) or "worker"
  local prefix = role == "reviewer" and "Reviewer: " or "Subagent: "
  local goal = type(pkg) == "table" and util.non_empty(pkg.goal) or nil
  local summary = goal and util.truncate_display_width(goal, 40) or ""
  return prefix .. (summary ~= "" and summary or role)
end

---@param task_package table
---@param opts? table
---@param hooks table
---@return table|nil, table|string|nil
function M.spawn_and_adopt(task_package, opts, hooks)
  opts = opts or {}
  local spawn_opts =
    vim.tbl_extend("force", {}, type(opts.spawn_opts) == "table" and opts.spawn_opts or {})
  if opts.parent_thread_id ~= nil and spawn_opts.parent_thread_id == nil then
    spawn_opts.parent_thread_id = opts.parent_thread_id
  end
  if opts.source_workspace_id ~= nil and spawn_opts.source_workspace_id == nil then
    spawn_opts.source_workspace_id = opts.source_workspace_id
  end
  if opts.execution_workspace_id ~= nil and spawn_opts.execution_workspace_id == nil then
    spawn_opts.execution_workspace_id = opts.execution_workspace_id
  end

  local run, spawn_err = subagents.spawn(task_package, spawn_opts)
  if not run then
    return nil, spawn_err
  end

  local model_provider, model_id = split_model_spec(task_package and task_package.model or nil)
  local adopt_opts = {
    parent_thread_id = opts.parent_thread_id or spawn_opts.parent_thread_id,
    fork_entry_id = opts.fork_entry_id,
    entry_lineage = opts.entry_lineage,
    title = util.non_empty(opts.title) or derive_task_title(task_package),
    execution_workspace_id = run.execution_workspace_id,
    provider = util.non_empty(opts.provider) or model_provider,
    model = util.non_empty(opts.model) or model_id,
    thinking = util.non_empty(opts.thinking)
      or (type(task_package) == "table" and util.non_empty(task_package.thinking) or nil),
  }

  local child, adopt_err = M.adopt_run(run.run_id, adopt_opts, hooks)
  if not child then
    return nil, adopt_err
  end

  return {
    run = run,
    thread = child,
    task_package = task_package,
  }, nil
end

---@param items table[]
---@param opts? table
---@param hooks table
---@return table|nil, table|string|nil
function M.spawn_fanout_and_adopt(items, opts, hooks)
  opts = opts or {}
  if type(items) ~= "table" or #items == 0 then
    return nil, "task_packages must be a non-empty list"
  end

  local normalized_items = {}
  local packages = {}
  for idx, item in ipairs(items) do
    if type(item) ~= "table" then
      return nil, string.format("items[%d] must be a table", idx)
    end
    local pkg = type(item.task_package) == "table" and item.task_package or item
    table.insert(normalized_items, {
      task_package = pkg,
      title = item.title,
      fork_entry_id = item.fork_entry_id,
      entry_lineage = item.entry_lineage,
      meta = item.meta,
    })
    table.insert(packages, pkg)
  end

  local spawn_opts =
    vim.tbl_extend("force", {}, type(opts.spawn_opts) == "table" and opts.spawn_opts or {})
  if opts.parent_thread_id ~= nil and spawn_opts.parent_thread_id == nil then
    spawn_opts.parent_thread_id = opts.parent_thread_id
  end
  if opts.source_workspace_id ~= nil and spawn_opts.source_workspace_id == nil then
    spawn_opts.source_workspace_id = opts.source_workspace_id
  end

  local runs, spawn_errs = subagents.spawn_fanout(packages, spawn_opts)
  if not runs then
    return nil, spawn_errs
  end

  local failed_by_idx = {}
  if type(spawn_errs) == "table" then
    for _, e in ipairs(spawn_errs) do
      if type(e) == "table" and type(e.index) == "number" then
        failed_by_idx[e.index] = e.error
      end
    end
  end

  local spawned = {}
  local adopted_runs = {}
  local adopted_threads = {}
  local errors = {}
  local run_cursor = 1
  local parent_thread_id = opts.parent_thread_id or spawn_opts.parent_thread_id

  for idx, entry in ipairs(normalized_items) do
    local pkg = entry.task_package
    if failed_by_idx[idx] ~= nil then
      table.insert(errors, {
        index = idx,
        meta = entry.meta,
        error = failed_by_idx[idx],
      })
    else
      local run = runs[run_cursor]
      run_cursor = run_cursor + 1
      if not run then
        table.insert(errors, {
          index = idx,
          meta = entry.meta,
          error = "missing spawned run",
        })
      else
        local model_provider, model_id = split_model_spec(pkg.model)
        local child, adopt_err = M.adopt_run(run.run_id, {
          parent_thread_id = parent_thread_id,
          fork_entry_id = entry.fork_entry_id or pkg.fork_entry_id,
          entry_lineage = entry.entry_lineage or opts.entry_lineage,
          title = util.non_empty(entry.title) or derive_task_title(pkg),
          execution_workspace_id = run.execution_workspace_id,
          provider = model_provider,
          model = model_id,
          thinking = pkg.thinking,
        }, hooks)
        if not child then
          table.insert(errors, {
            index = idx,
            run_id = run.run_id,
            meta = entry.meta,
            error = adopt_err,
          })
        else
          table.insert(adopted_runs, run)
          table.insert(adopted_threads, child)
          table.insert(spawned, {
            index = idx,
            run = run,
            thread = child,
            task_package = pkg,
            meta = entry.meta,
          })
        end
      end
    end
  end

  return {
    spawned = spawned,
    runs = adopted_runs,
    threads = adopted_threads,
    errors = errors,
    count = #spawned,
  },
    nil
end

function M.reset()
  local ids = {}
  for run_id in pairs(adopted_unsubs) do
    table.insert(ids, run_id)
  end
  for _, run_id in ipairs(ids) do
    cleanup_subscription(run_id)
  end
  adopted_unsubs = {}
end

return M
