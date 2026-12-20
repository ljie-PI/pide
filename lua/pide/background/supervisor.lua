--- Background command process supervision, persistence wiring, recovery, and events.
local config = require("pide.config")
local logs = require("pide.background.logs")
local process = require("pide.process")
local store = require("pide.background.store")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local uv = vim.uv

local LOG_CAP_POLL_MS = 100
local DETACHED_POLL_MS_POSIX = 100
local DETACHED_POLL_MS_WINDOWS = 750

local ACTIVE_STATUSES = {
  running = true,
  detached_running = true,
}

local tasks_by_id = {}
local task_order = {}
local live_entries = {}
local detached_timers = {}
local loaded_stores = setmetatable({}, { __mode = "k" })
local events = util.new_emitter()
local flush_emitter = util.new_emitter()
local settings = nil
local leave_augroup = nil
local leave_autocmd_id = nil
local flush_in_progress = false
local flushed_in_tick = false
local flush_generation = 0

local function is_positive_int(v)
  return type(v) == "number" and v >= 1 and math.floor(v) == v and v ~= math.huge
end

local function is_active_status(status)
  return ACTIVE_STATUSES[status] == true
end

local function current_settings()
  return settings or config.get().background
end

local function clone_task(task)
  return vim.deepcopy(task)
end

local function tasks_for_workspace(ws_id)
  local out = {}
  for _, id in ipairs(task_order) do
    local task = tasks_by_id[id]
    if task and task.ws_id == ws_id then
      table.insert(out, task)
    end
  end
  return out
end

local function persist_workspace_by_id(ws_id)
  local ws = workspace.get(ws_id)
  if not ws or workspace.is_read_only(ws) then
    return false, "read_only"
  end
  return store.save_workspace(ws, tasks_for_workspace(ws_id))
end

local function on_store_before_close(ws_id)
  if not leave_autocmd_id then
    return
  end
  persist_workspace_by_id(ws_id)
end

local function close_timer(timer)
  if timer then
    pcall(timer.stop, timer)
    if not timer:is_closing() then
      pcall(timer.close, timer)
    end
  end
end

local function stop_timer(live)
  if live and live.timer then
    local timer = live.timer
    live.timer = nil
    close_timer(timer)
  end
end

local function stop_detached_timer(task_id)
  local timer = detached_timers[task_id]
  if timer then
    detached_timers[task_id] = nil
    close_timer(timer)
  end
end

local function stop_all_timers()
  for _, live in pairs(live_entries) do
    stop_timer(live)
  end
  for task_id, _ in pairs(detached_timers) do
    stop_detached_timer(task_id)
  end
end

local function flush_state()
  if flush_in_progress or flushed_in_tick then
    return
  end
  flush_in_progress = true
  flushed_in_tick = true
  local gen = flush_generation
  local active = M.active_tasks()
  pcall(flush_emitter.emit, active)
  for _, ws in ipairs(workspace.list()) do
    if not workspace.is_read_only(ws) then
      pcall(persist_workspace_by_id, ws.id)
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
  -- Persist state and stop polling timers without killing detached background processes (D31).
  pcall(stop_all_timers)
  pcall(flush_state)
  local notice = M.format_leave_notice()
  if notice then
    pcall(util.notify, notice, vim.log.levels.WARN)
    pcall(vim.api.nvim_echo, { { notice, "WarningMsg" } }, true, {})
  end
end

local function ensure_hooks()
  if not leave_autocmd_id then
    leave_augroup = vim.api.nvim_create_augroup("PideBackgroundLeave", { clear = true })
    leave_autocmd_id = vim.api.nvim_create_autocmd("VimLeavePre", {
      group = leave_augroup,
      callback = function()
        -- One unhandled throw in VimLeavePre cancels later handlers and VimLeave.
        pcall(handle_leave)
      end,
    })
  end
end

local function clear_hooks()
  if leave_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, leave_augroup)
    leave_augroup = nil
  end
  leave_autocmd_id = nil
  flush_generation = flush_generation + 1
  flush_in_progress = false
  flushed_in_tick = false
end

local function build_command_plan(command)
  if type(command) == "string" then
    local trimmed = vim.trim(command)
    if trimmed == "" then
      return nil, nil, "command must be non-empty"
    end
    if util.is_windows() then
      local plan = {
        argv = { "cmd.exe", "/d", "/s", "/c", '"' .. command .. '"' },
        verbatim = true,
        display = command,
      }
      return plan, { "cmd.exe", "/d", "/s", "/c", command }, nil
    end
    local plan = {
      argv = { "sh", "-c", command },
      verbatim = false,
      display = command,
    }
    return plan, { "sh", "-c", command }, nil
  end

  if type(command) == "table" and vim.islist(command) and #command > 0 then
    for i, part in ipairs(command) do
      if type(part) ~= "string" then
        return nil, nil, string.format("command[%d] must be a string", i)
      end
    end
    if vim.trim(command[1]) == "" then
      return nil, nil, "command[1] must be non-empty"
    end
    local plan, err = process.resolve_command(command)
    if not plan then
      return nil, nil, err
    end
    return plan, vim.deepcopy(command), nil
  end

  return nil, nil, "command must be a non-empty string or string list"
end

local function build_result_summary(task, abs_log_path)
  local parts = {
    string.format("reason: %s", tostring(task.reason or "")),
    string.format("command: %s", table.concat(task.command or {}, " ")),
  }
  local tail = logs.summarize_tail(abs_log_path, 512, 8)
  if tail and tail ~= "" then
    table.insert(parts, "output:\n" .. tail)
  end
  return table.concat(parts, "\n")
end

local function emit_result(task, abs_log_path)
  local summary = build_result_summary(task, abs_log_path)
  local evidence = util.non_empty(task.log_path) and { task.log_path } or {}
  events.emit({
    type = "background_result",
    task_id = task.task_id,
    ws_id = task.ws_id,
    thread_id = task.thread_id,
    parent_thread_id = task.parent_thread_id,
    status = task.status,
    exit_code = task.exit_code,
    signal = task.signal,
    reason = task.reason,
    log_path = task.log_path,
    evidence = evidence,
    summary = summary,
    dedupe_key = task.dedupe_key or ("background_result:" .. task.task_id),
  })
end

local function finalize_task(task, status, exit_info)
  if not task or tasks_by_id[task.task_id] ~= task or not is_active_status(task.status) then
    return false
  end

  local live = live_entries[task.task_id]
  if live then
    stop_timer(live)
    live_entries[task.task_id] = nil
  end
  stop_detached_timer(task.task_id)

  local abs_log_path = logs.abs_path(task.workspace_root, task.log_path)
  local ws = workspace.get(task.ws_id)
  if ws and not workspace.is_read_only(ws) then
    local truncated = logs.enforce_cap(abs_log_path, task.log_cap_bytes)
    if truncated then
      task.log_truncated = true
    end
  end

  exit_info = exit_info or {}
  task.status = status
  if exit_info.code ~= nil then
    task.exit_code = exit_info.code
  end
  if exit_info.signal ~= nil then
    task.signal = exit_info.signal
  end
  if exit_info.recovered ~= nil then
    task.recovered = exit_info.recovered == true
  end
  task.ended_at = os.time()

  persist_workspace_by_id(task.ws_id)
  emit_result(task, abs_log_path)
  return true
end

local function has_verifiable_local_identity(task)
  if not is_positive_int(task.pid) then
    return false
  end
  if type(task.host) ~= "string" or task.host == "" or task.host ~= process.hostname() then
    return false
  end
  if type(task.start_token) ~= "string" or task.start_token == "" then
    return false
  end
  if not util.is_windows() and not is_positive_int(task.pgid) then
    return false
  end
  return true
end

local function start_detached_watcher(task)
  local task_id = task.task_id
  if detached_timers[task_id] or not has_verifiable_local_identity(task) then
    return
  end
  local abs_log_path = logs.abs_path(task.workspace_root, task.log_path)
  local poll_ms = util.is_windows() and DETACHED_POLL_MS_WINDOWS or DETACHED_POLL_MS_POSIX
  local timer = uv.new_timer()
  local checking = false
  detached_timers[task_id] = timer
  timer:start(
    poll_ms,
    poll_ms,
    vim.schedule_wrap(function()
      if checking then
        return
      end
      if tasks_by_id[task_id] ~= task or task.status ~= "detached_running" then
        stop_detached_timer(task_id)
        return
      end
      checking = true
      local ok = pcall(function()
        local ws = workspace.get(task.ws_id)
        if ws and not workspace.is_read_only(ws) then
          local truncated = logs.enforce_cap(abs_log_path, task.log_cap_bytes)
          if truncated then
            task.log_truncated = true
          end
        end
        local alive = process.is_process_identity_alive({
          pid = task.pid,
          pgid = task.pgid,
          host = task.host,
          start_token = task.start_token,
        })
        if alive == false then
          finalize_task(task, "exited", { recovered = true })
        end
      end)
      checking = false
      if not ok then
        stop_detached_timer(task_id)
      end
    end)
  )
  timer:unref()
end

local function register_task(task)
  if not tasks_by_id[task.task_id] then
    table.insert(task_order, task.task_id)
  end
  tasks_by_id[task.task_id] = task
end

local function unregister_task(task_id)
  tasks_by_id[task_id] = nil
  for i = #task_order, 1, -1 do
    if task_order[i] == task_id then
      table.remove(task_order, i)
      break
    end
  end
end

---@param opts? table
---@return table
function M.setup(opts)
  local base = vim.deepcopy(config.get().background)
  if type(opts) == "table" then
    settings = vim.tbl_deep_extend("force", base, opts)
  else
    settings = base
  end
  ensure_hooks()
  return vim.deepcopy(current_settings())
end

---@param opts table
---@return table|nil, string|nil
function M.start(opts)
  if type(opts) ~= "table" then
    return nil, "opts must be a table"
  end

  local ws, ws_err = workspace.resolve(opts.ws_id, { writable = true })
  if not ws then
    return nil, ws_err
  end

  local ok_idx, idx_err = store.check_writable(ws)
  if not ok_idx then
    return nil, idx_err
  end

  local reason = type(opts.reason) == "string" and vim.trim(opts.reason) or ""
  if reason == "" then
    return nil, "reason is required"
  end

  local plan, stored_cmd, cmd_err = build_command_plan(opts.command)
  if not plan then
    return nil, cmd_err
  end

  local cwd = util.non_empty(opts.cwd) and util.normalize_path(opts.cwd) or ws.root
  if vim.fn.isdirectory(cwd) ~= 1 then
    return nil, "invalid cwd: " .. tostring(cwd)
  end

  local cap_bytes = opts.log_cap_bytes
  if cap_bytes == nil then
    cap_bytes = current_settings().log_cap_bytes
  elseif not is_positive_int(cap_bytes) then
    return nil, "log_cap_bytes must be a positive integer"
  end

  local task_id = util.non_empty(opts.task_id) or ("bg-" .. util.unique_token())
  if tasks_by_id[task_id] then
    return nil, "duplicate task_id: " .. tostring(task_id)
  end

  local rel_log_path, abs_log_path, log_err = logs.ensure_log_file(ws, task_id)
  if not rel_log_path then
    return nil, log_err
  end

  ensure_hooks()
  store.wire_close_hook(ws, on_store_before_close)

  local thread_id = util.non_empty(opts.parent_thread_id) or util.non_empty(opts.thread_id)
  local task = {
    task_id = task_id,
    ws_id = ws.id,
    workspace_root = ws.root,
    thread_id = thread_id,
    parent_thread_id = thread_id,
    command = stored_cmd,
    cwd = cwd,
    reason = reason,
    status = "running",
    pid = nil,
    pgid = nil,
    host = process.hostname(),
    start_token = nil,
    exit_code = nil,
    signal = nil,
    log_path = rel_log_path,
    log_cap_bytes = cap_bytes,
    log_truncated = false,
    started_at = os.time(),
    ended_at = nil,
    dedupe_key = util.non_empty(opts.dedupe_key),
    recovered = false,
  }

  local live = {
    handle = nil,
    timer = nil,
    stop_requested = false,
  }

  local handle, spawn_err = process.spawn_redirected(plan, {
    log_path = abs_log_path,
    cwd = cwd,
    env = type(opts.env) == "table" and opts.env or nil,
    on_exit = function(res)
      if tasks_by_id[task_id] ~= task then
        return
      end
      local status
      if live.stop_requested then
        status = "stopped"
      elseif res.code == 0 and (res.signal == nil or res.signal == 0) then
        status = "completed"
      else
        status = "failed"
      end
      finalize_task(task, status, res)
    end,
  })
  if not handle then
    pcall(uv.fs_unlink, abs_log_path)
    return nil, spawn_err
  end

  live.handle = handle
  task.pid = handle.pid
  task.pgid = handle.pgid
  task.host = handle.host
  task.start_token = handle.start_token

  register_task(task)
  live_entries[task_id] = live

  local ok_save, save_err = persist_workspace_by_id(ws.id)
  if not ok_save then
    live.stop_requested = true
    live_entries[task_id] = nil
    unregister_task(task_id)
    pcall(process.stop, handle, { grace_ms = 0, term_ms = 200, wait_ms = 200 })
    pcall(uv.fs_unlink, abs_log_path)
    return nil, save_err
  end

  local timer = uv.new_timer()
  live.timer = timer
  timer:start(
    LOG_CAP_POLL_MS,
    LOG_CAP_POLL_MS,
    vim.schedule_wrap(function()
      if tasks_by_id[task_id] ~= task or not is_active_status(task.status) then
        stop_timer(live)
        return
      end
      local current_ws = workspace.get(task.ws_id)
      if current_ws and not workspace.is_read_only(current_ws) then
        local truncated = logs.enforce_cap(abs_log_path, cap_bytes)
        if truncated then
          task.log_truncated = true
        end
      end
    end)
  )
  timer:unref()

  events.emit({
    type = "background_started",
    task_id = task.task_id,
    ws_id = task.ws_id,
    thread_id = task.thread_id,
    parent_thread_id = task.parent_thread_id,
    status = task.status,
    reason = task.reason,
    log_path = task.log_path,
  })

  return clone_task(task), nil
end

---@param ws_id? string
---@return table[]
function M.list(ws_id)
  local out = {}
  for _, id in ipairs(task_order) do
    local task = tasks_by_id[id]
    if task and (ws_id == nil or task.ws_id == ws_id) then
      table.insert(out, clone_task(task))
    end
  end
  return out
end

---@param ws_id? string
---@return table[]
function M.active_tasks(ws_id)
  local out = {}
  for _, id in ipairs(task_order) do
    local task = tasks_by_id[id]
    if task and is_active_status(task.status) and (ws_id == nil or task.ws_id == ws_id) then
      table.insert(out, clone_task(task))
    end
  end
  return out
end

---@param task_id string|nil
---@return table|nil
function M.get(task_id)
  if type(task_id) ~= "string" or task_id == "" then
    return nil
  end
  local task = tasks_by_id[task_id]
  return task and clone_task(task) or nil
end

---@param task_id string|nil
---@param opts? { offset?: integer, max_bytes?: integer, tail_lines?: integer }
---@return table|nil, string|nil
function M.output(task_id, opts)
  if type(task_id) ~= "string" or task_id == "" then
    return nil, "unknown task: " .. tostring(task_id)
  end
  local task = tasks_by_id[task_id]
  if not task then
    return nil, "unknown task: " .. tostring(task_id)
  end

  local abs_path = logs.abs_path(task.workspace_root, task.log_path)
  local ws = workspace.get(task.ws_id)
  if ws and not workspace.is_read_only(ws) then
    local truncated = logs.enforce_cap(abs_path, task.log_cap_bytes)
    if truncated then
      task.log_truncated = true
    end
  end

  local read_res, read_err = logs.read_output(abs_path, opts, task.log_cap_bytes)
  if not read_res then
    return nil, read_err
  end

  return {
    task_id = task.task_id,
    ws_id = task.ws_id,
    reason = task.reason,
    status = task.status,
    exit_code = task.exit_code,
    signal = task.signal,
    log_path = task.log_path,
    text = read_res.text,
    offset = read_res.offset,
    next_offset = read_res.next_offset,
    size = read_res.size,
    truncated = read_res.truncated or task.log_truncated == true,
  },
    nil
end

---@param task_id string|nil
---@param opts? { grace_ms?: integer, term_ms?: integer, wait_ms?: integer, kill_ms?: integer }
---@return boolean, string|nil
function M.stop(task_id, opts)
  if type(task_id) ~= "string" or task_id == "" then
    return false, "unknown task: " .. tostring(task_id)
  end
  local task = tasks_by_id[task_id]
  if not task then
    return false, "unknown task: " .. tostring(task_id)
  end

  local ws = workspace.get(task.ws_id)
  if workspace.is_read_only(ws) then
    return false, "read_only"
  end
  if not is_active_status(task.status) then
    return false, "task_not_running"
  end

  local live = live_entries[task_id]
  if live then
    live.stop_requested = true
    stop_timer(live)
    process.stop(live.handle, opts)
    finalize_task(task, "stopped", {
      code = live.handle.exit_code,
      signal = live.handle.exit_signal,
    })
    return true, nil
  end

  stop_detached_timer(task_id)
  local stopped, stop_err = process.stop_detached({
    pid = task.pid,
    pgid = task.pgid,
    host = task.host,
    start_token = task.start_token,
  }, opts)
  if not stopped then
    if stop_err == "not_running" or stop_err == "zombie" then
      finalize_task(task, "exited", { recovered = true })
      return false, "task_not_running"
    end
    if task.status == "detached_running" then
      start_detached_watcher(task)
    end
    return false, stop_err
  end

  finalize_task(task, "stopped", {})
  return true, nil
end

---@param opts? table
---@return integer
function M.stop_all(opts)
  opts = opts or {}
  local count = 0
  for _, task in ipairs(M.active_tasks(opts.ws_id)) do
    if M.stop(task.task_id, opts) then
      count = count + 1
    end
  end
  return count
end

M.index_state = store.index_state

---@param ws table
---@return table[], string|nil
function M.restore_workspace(ws)
  if type(ws) ~= "table" or not ws.store then
    return {}, "invalid workspace"
  end

  local cached = loaded_stores[ws.store]
  if cached then
    if not cached.ok then
      return {}, cached.err
    end
    local existing_list = {}
    for _, task in ipairs(tasks_for_workspace(ws.id)) do
      table.insert(existing_list, clone_task(task))
    end
    return existing_list, nil
  end

  store.wire_close_hook(ws, on_store_before_close)

  local saved, read_err = store.load_workspace(ws)
  if not saved then
    loaded_stores[ws.store] = { ok = false, err = read_err }
    return {}, read_err
  end

  local read_only = workspace.is_read_only(ws)
  local dirty = false
  local restored = {}

  for _, task in ipairs(saved) do
    local existing = tasks_by_id[task.task_id]
    if existing and (live_entries[task.task_id] or existing.ws_id == ws.id) then
      if existing.status == "detached_running" and not live_entries[existing.task_id] then
        start_detached_watcher(existing)
      end
      table.insert(restored, clone_task(existing))
    else
      if task.log_cap_bytes == nil then
        task.log_cap_bytes = current_settings().log_cap_bytes
      end
      if is_active_status(task.status) then
        local alive = process.is_process_identity_alive({
          pid = task.pid,
          pgid = task.pgid,
          host = task.host,
          start_token = task.start_token,
        })
        if alive == true or alive == nil then
          if task.status ~= "detached_running" then
            task.status = "detached_running"
            dirty = true
          end
          task.recovered = true
        else
          if task.exit_code == 0 and (task.signal == nil or task.signal == 0) then
            task.status = "completed"
          elseif task.exit_code ~= nil then
            task.status = "failed"
          else
            task.status = "exited"
          end
          task.recovered = true
          task.ended_at = task.ended_at or os.time()
          if not read_only then
            local abs_path = logs.abs_path(ws.root, task.log_path)
            local truncated = logs.enforce_cap(abs_path, task.log_cap_bytes)
            if truncated then
              task.log_truncated = true
            end
          end
          dirty = true
        end
      end

      register_task(task)
      if task.status == "detached_running" then
        start_detached_watcher(task)
      end
      table.insert(restored, clone_task(task))
    end
  end

  if dirty and not read_only then
    store.save_workspace(ws, tasks_for_workspace(ws.id))
  end

  loaded_stores[ws.store] = { ok = true, err = nil }
  return restored, nil
end

---@param fn fun(ev: table)
---@return fun() unsubscribe
function M.on_event(fn)
  return events.on(fn)
end

---@param fn fun(active_tasks: table[])
---@return fun() unsubscribe
function M.on_flush(fn)
  assert(type(fn) == "function", "background.on_flush expects a function")
  ensure_hooks()
  return flush_emitter.on(fn)
end

local function format_command(cmd)
  if type(cmd) == "table" then
    local joined = table.concat(cmd, " ")
    return joined ~= "" and joined or "(none)"
  end
  if type(cmd) == "string" and cmd ~= "" then
    return cmd
  end
  return "(none)"
end

---@param tasks? table[]
---@return string|nil
function M.format_leave_notice(tasks)
  local active = tasks or M.active_tasks()
  if type(active) ~= "table" or #active == 0 then
    return nil
  end
  local win = util.is_windows()
  local header = win
      and string.format(
        "pide.nvim exiting with %d active background command(s)"
          .. " (Windows Job Object will terminate them on exit):",
        #active
      )
    or string.format(
      "pide.nvim exiting with %d active background command(s)"
        .. " (detached on POSIX; not stopped by VimLeavePre):",
      #active
    )
  local lines = { header }
  for _, task in ipairs(active) do
    table.insert(
      lines,
      string.format(
        "  - %s [command=%s, status=%s, workspace=%s, reason=%s, log=%s]",
        tostring(task.task_id),
        format_command(task.command),
        tostring(task.status or "unknown"),
        tostring(task.ws_id or "(none)"),
        tostring(task.reason or ""),
        tostring(task.log_path or "(none)")
      )
    )
  end
  local note
  if win then
    note = "Note: Windows background commands run inside libuv's Job Object and terminate on"
      .. " host exit; restart reconciles .pide/background.json and marks them exited."
  else
    note = "Note: POSIX file-redirected background commands continue running after exit;"
      .. " restart reconciles .pide/background.json and exposes them as detached_running."
  end
  table.insert(lines, note)
  return table.concat(lines, "\n")
end

function M.reset()
  clear_hooks()
  flush_emitter.clear()
  stop_all_timers()
  for task_id, live in pairs(live_entries) do
    live.stop_requested = true
    stop_timer(live)
    pcall(process.stop, live.handle, { grace_ms = 0, term_ms = 150, wait_ms = 200 })
    live_entries[task_id] = nil
  end
  store.reset()
  tasks_by_id = {}
  task_order = {}
  live_entries = {}
  detached_timers = {}
  loaded_stores = setmetatable({}, { __mode = "k" })
  events.clear()
  settings = nil
end

return M
