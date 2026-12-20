--- Async per-workspace Git status cache with coalescing and staleness guards.
local process = require("pide.process")
local util = require("pide.util")

local M = {}

---@alias PideGitCacheState "unknown"|"ready"|"stale"

---@class PideWorkspaceGitStatus
---@field branch string|nil
---@field base_ref string|nil
---@field ahead integer
---@field behind integer
---@field dirty boolean
---@field staged integer
---@field unstaged integer
---@field untracked integer
---@field sampled_at integer|nil
---@field stale boolean
---@field error string|nil
---@field status PideGitCacheState

---@class PideGitRunResult
---@field ok boolean
---@field code integer
---@field stdout string
---@field stderr string
---@field error string|nil

---@alias PideGitAsyncCallback fun(res: PideGitRunResult)
---@alias PideGitAsyncRunner fun(cwd: string, args: string[], cb: PideGitAsyncCallback): fun()?

local entries = {}
local gen_seq = 0
---@type PideGitAsyncRunner|nil
local custom_runner = nil
---@type (fun(ws_id: string): table|nil)|nil
local get_workspace_fn = nil
---@type (fun(ev: table))|nil
local emit_event_fn = nil

---@return integer
local function next_gen()
  gen_seq = gen_seq + 1
  return gen_seq
end

---@param opts { get_workspace?: fun(ws_id: string): table|nil, emit?: fun(ev: table) }
function M.configure(opts)
  opts = opts or {}
  get_workspace_fn = opts.get_workspace
  emit_event_fn = opts.emit
end

---@param fn PideGitAsyncRunner|nil
function M.set_runner(fn)
  assert(fn == nil or type(fn) == "function", "git status runner must be a function or nil")
  custom_runner = fn
end

---@param ws table
---@return PideWorkspaceGitStatus
local function make_unknown_snapshot(ws)
  return {
    branch = ws.branch,
    base_ref = ws.base_name or ws.base_ref,
    ahead = 0,
    behind = 0,
    dirty = false,
    staged = 0,
    unstaged = 0,
    untracked = 0,
    sampled_at = nil,
    stale = false,
    error = nil,
    status = "unknown",
  }
end

---@param st PideWorkspaceGitStatus|nil
---@return PideWorkspaceGitStatus|nil
local function copy_snapshot(st)
  if not st then
    return nil
  end
  return {
    branch = st.branch,
    base_ref = st.base_ref,
    ahead = st.ahead,
    behind = st.behind,
    dirty = st.dirty,
    staged = st.staged,
    unstaged = st.unstaged,
    untracked = st.untracked,
    sampled_at = st.sampled_at,
    stale = st.stale,
    error = st.error,
    status = st.status,
  }
end

---@param a PideWorkspaceGitStatus|nil
---@param b PideWorkspaceGitStatus|nil
---@return boolean
local function status_changed(a, b)
  if (a == nil) ~= (b == nil) then
    return true
  end
  if a == nil then
    return false
  end
  return a.status ~= b.status
    or a.branch ~= b.branch
    or a.base_ref ~= b.base_ref
    or a.ahead ~= b.ahead
    or a.behind ~= b.behind
    or a.dirty ~= b.dirty
    or a.staged ~= b.staged
    or a.unstaged ~= b.unstaged
    or a.untracked ~= b.untracked
    or a.stale ~= b.stale
    or a.error ~= b.error
end

---@param h any
local function cancel_handle(h)
  if type(h) == "function" then
    pcall(h)
  end
end

---@param job table|nil
local function cancel_job(job)
  if not job then
    return
  end
  job.cancelled = true
  job.finished = true
  local cancel = job.cancel
  job.cancel = nil
  cancel_handle(cancel)
end

---@param raw any
---@return PideGitRunResult
local function normalize_git_result(raw)
  if type(raw) ~= "table" then
    return {
      ok = false,
      code = -1,
      stdout = "",
      stderr = "",
      error = tostring(raw or "git runner returned invalid result"),
    }
  end
  local code = tonumber(raw.code)
  local ok = raw.ok
  if ok == nil then
    ok = code == 0
  else
    ok = ok == true
  end
  if code == nil then
    code = ok and 0 or 1
  end
  local stdout = type(raw.stdout) == "string" and raw.stdout or ""
  local stderr = type(raw.stderr) == "string" and raw.stderr or ""
  local err = util.non_empty(raw.error)
  if not ok and not err then
    err = util.non_empty(vim.trim(stderr))
      or util.non_empty(vim.trim(stdout))
      or ("git exited with code " .. tostring(code))
  end
  return {
    ok = ok,
    code = code,
    stdout = stdout,
    stderr = stderr,
    error = err,
  }
end

---@param cwd string
---@param args string[]
---@param on_done fun(res: PideGitRunResult)
---@return fun()|nil
local function default_git_runner(cwd, args, on_done)
  local cmd = { "git", "--no-optional-locks", "-C", cwd }
  for _, arg in ipairs(args) do
    table.insert(cmd, tostring(arg))
  end
  local plan, resolve_err = process.resolve_command(cmd)
  if not plan then
    vim.schedule(function()
      on_done({
        ok = false,
        code = 127,
        stdout = "",
        stderr = "",
        error = resolve_err or "git executable not found",
      })
    end)
    return nil
  end

  local stdout_chunks = {}
  local stderr_chunks = {}
  local exited = false

  local handle, spawn_err = process.spawn(plan, {
    stdin = false,
    text = true,
    stdout = function(_, data)
      if type(data) == "string" and data ~= "" then
        table.insert(stdout_chunks, data)
      end
    end,
    stderr = function(_, data)
      if type(data) == "string" and data ~= "" then
        table.insert(stderr_chunks, data)
      end
    end,
    on_exit = function(res)
      if exited then
        return
      end
      exited = true
      local code = (res and tonumber(res.code)) or -1
      on_done({
        ok = code == 0,
        code = code,
        stdout = table.concat(stdout_chunks),
        stderr = table.concat(stderr_chunks),
      })
    end,
  })
  if not handle then
    vim.schedule(function()
      on_done({
        ok = false,
        code = -1,
        stdout = "",
        stderr = "",
        error = spawn_err or "failed to spawn git",
      })
    end)
    return nil
  end

  return function()
    if not exited then
      exited = true
      pcall(process.stop, handle, { grace_ms = 0, term_ms = 100, wait_ms = 500 })
    end
  end
end

---@param porcelain_out string
---@return table
local function parse_porcelain_v2(porcelain_out)
  local branch = nil
  local unborn = false
  local upstream = nil
  local upstream_ahead = nil
  local upstream_behind = nil
  local staged = 0
  local unstaged = 0
  local untracked = 0

  for line in (porcelain_out or ""):gmatch("[^\r\n]+") do
    if vim.startswith(line, "# ") then
      local oid = line:match("^# branch%.oid%s+(.+)$")
      if oid then
        unborn = vim.trim(oid) == "(initial)"
      else
        local head = line:match("^# branch%.head%s+(.+)$")
        if head then
          local trimmed = vim.trim(head)
          branch = trimmed == "(detached)" and "HEAD" or trimmed
        else
          local up = line:match("^# branch%.upstream%s+(.+)$")
          if up then
            upstream = util.non_empty(vim.trim(up))
          else
            local a_str, b_str = line:match("^# branch%.ab%s+%+(%d+)%s+%-(%d+)$")
            if a_str and b_str then
              upstream_ahead = tonumber(a_str)
              upstream_behind = tonumber(b_str)
            end
          end
        end
      end
    elseif vim.startswith(line, "? ") then
      untracked = untracked + 1
    elseif
      vim.startswith(line, "1 ")
      or vim.startswith(line, "2 ")
      or vim.startswith(line, "u ")
    then
      if #line >= 4 then
        local x = line:sub(3, 3)
        local y = line:sub(4, 4)
        if x ~= "." and x ~= " " then
          staged = staged + 1
        end
        if y ~= "." and y ~= " " then
          unstaged = unstaged + 1
        end
      end
    end
  end

  return {
    branch = branch,
    unborn = unborn,
    upstream = upstream,
    upstream_ahead = upstream_ahead,
    upstream_behind = upstream_behind,
    staged = staged,
    unstaged = unstaged,
    untracked = untracked,
    dirty = (staged + unstaged + untracked) > 0,
  }
end

---@param ws_id string
---@return table|nil
local function live_workspace(ws_id)
  if type(get_workspace_fn) ~= "function" then
    return nil
  end
  return get_workspace_fn(ws_id)
end

---@param ws table
---@return boolean
local function is_workspace_open(ws)
  return type(ws) == "table"
    and not ws.archived
    and type(ws.root) == "string"
    and ws.root ~= ""
    and ws.store ~= nil
    and ws.store.closed ~= true
end

---@param job table
---@param result_branch string|nil
---@return boolean
local function is_job_valid(job, result_branch)
  if job.cancelled then
    return false
  end
  local ws = live_workspace(job.ws_id)
  if not ws or ws ~= job.ws or not is_workspace_open(ws) then
    return false
  end
  if not util.path_eq(util.normalize_path(ws.root), job.root) then
    return false
  end
  local entry = entries[job.ws_id]
  if not entry or entry.gen ~= job.gen then
    return false
  end
  if job.expected_branch ~= nil and ws.branch ~= nil and ws.branch ~= job.expected_branch then
    if result_branch == nil or result_branch ~= ws.branch then
      return false
    end
  end
  return true
end

---@param ws table
---@return table
local function ensure_entry(ws)
  local norm_root = util.normalize_path(ws.root)
  local existing = entries[ws.id]
  if existing then
    if existing.ws == ws and util.path_eq(existing.root, norm_root) then
      return existing
    end
    existing.gen = next_gen()
    cancel_job(existing.in_flight)
    existing.in_flight = nil
    existing.pending = false
  end
  local created = {
    ws = ws,
    root = norm_root,
    gen = next_gen(),
    in_flight = nil,
    pending = false,
    snapshot = nil,
  }
  entries[ws.id] = created
  return created
end

local start_job

---@param entry table|nil
---@param ws_id string
local function flush_trailing(entry, ws_id)
  if not entry or not entry.pending then
    return
  end
  entry.pending = false
  local ws = live_workspace(ws_id)
  if ws and ws == entry.ws and is_workspace_open(ws) then
    start_job(ws, entry)
  end
end

---@param job table
---@param ok boolean
---@param payload table|string
local function complete_job(job, ok, payload)
  if job.finished or job.cancelled then
    return
  end
  job.finished = true
  job.cancel = nil

  local entry = entries[job.ws_id]
  local was_current = entry ~= nil and entry.in_flight == job
  if was_current then
    entry.in_flight = nil
  end

  local result_branch = (ok and type(payload) == "table") and payload.branch or nil
  if not is_job_valid(job, result_branch) then
    if was_current then
      flush_trailing(entry, job.ws_id)
    end
    return
  end

  local ws = live_workspace(job.ws_id)
  local prev = entry.snapshot or make_unknown_snapshot(ws)
  local next_snap

  if ok then
    ws.branch = payload.branch
    next_snap = {
      branch = payload.branch,
      base_ref = payload.base_ref,
      ahead = payload.ahead,
      behind = payload.behind,
      dirty = payload.dirty,
      staged = payload.staged,
      unstaged = payload.unstaged,
      untracked = payload.untracked,
      sampled_at = os.time(),
      stale = false,
      error = nil,
      status = "ready",
    }
  else
    next_snap = copy_snapshot(prev)
    next_snap.stale = true
    next_snap.error = tostring(payload or "git status failed")
    next_snap.status = "stale"
  end

  local changed = status_changed(entry.snapshot, next_snap)
  entry.snapshot = next_snap

  if changed and type(emit_event_fn) == "function" then
    emit_event_fn({
      type = "workspace_status_changed",
      ws_id = ws.id,
      status = copy_snapshot(next_snap),
    })
  end

  if was_current then
    flush_trailing(entry, job.ws_id)
  end
end

---@param job table
---@param args string[]
---@param on_step fun(res: PideGitRunResult)
local function run_step(job, args, on_step)
  local runner = custom_runner or default_git_runner
  local step_done = false
  local ok_call, handle_or_err = pcall(runner, job.root, args, function(raw)
    if step_done then
      return
    end
    step_done = true
    if job.finished or job.cancelled then
      return
    end
    job.cancel = nil
    on_step(normalize_git_result(raw))
  end)
  if not ok_call then
    complete_job(job, false, tostring(handle_or_err))
    return
  end
  if job.cancelled then
    cancel_handle(handle_or_err)
    return
  end
  if step_done or job.finished then
    return
  end
  job.cancel = handle_or_err
end

---@param job table
---@param parsed table
---@param branch string
---@param ref string
---@param cb fun(ok: boolean, ahead: integer, behind: integer)
local function query_compare_ref(job, parsed, branch, ref, cb)
  if parsed.unborn then
    run_step(job, { "rev-parse", "--verify", ref .. "^{commit}" }, function(ver_res)
      if not is_job_valid(job, branch) then
        complete_job(job, false, "stale")
        return
      end
      cb(ver_res.ok, 0, 0)
    end)
    return
  end
  run_step(
    job,
    { "rev-list", "--left-right", "--count", ref .. "^{commit}...HEAD" },
    function(count_res)
      if not is_job_valid(job, branch) then
        complete_job(job, false, "stale")
        return
      end
      if not count_res.ok then
        cb(false, 0, 0)
        return
      end
      local b_str, a_str = count_res.stdout:match("(%d+)%s+(%d+)")
      cb(true, tonumber(a_str) or 0, tonumber(b_str) or 0)
    end
  )
end

---@param job table
---@param parsed table
---@param branch string
---@param on_resolved fun(compare_ref: string|nil, ahead: integer, behind: integer)
local function resolve_compare_ref(job, parsed, branch, on_resolved)
  local has_valid_upstream = parsed.upstream ~= nil
    and parsed.upstream_ahead ~= nil
    and parsed.upstream_behind ~= nil

  local function fallback_upstream_or_base_ref()
    if has_valid_upstream then
      on_resolved(parsed.upstream, parsed.upstream_ahead, parsed.upstream_behind)
      return
    end
    if job.base_ref then
      query_compare_ref(job, parsed, branch, job.base_ref, function(ok, ahead, behind)
        if ok then
          on_resolved(job.base_ref, ahead, behind)
        else
          on_resolved(nil, 0, 0)
        end
      end)
      return
    end
    on_resolved(nil, 0, 0)
  end

  if job.base_name then
    if has_valid_upstream and job.base_name == parsed.upstream then
      on_resolved(job.base_name, parsed.upstream_ahead, parsed.upstream_behind)
      return
    end
    query_compare_ref(job, parsed, branch, job.base_name, function(ok, ahead, behind)
      if ok then
        on_resolved(job.base_name, ahead, behind)
      else
        fallback_upstream_or_base_ref()
      end
    end)
    return
  end

  fallback_upstream_or_base_ref()
end

---@param ws table
---@param entry table
start_job = function(ws, entry)
  entry.gen = next_gen()
  local job = {
    ws_id = ws.id,
    ws = ws,
    root = util.normalize_path(ws.root),
    expected_branch = ws.branch,
    base_name = util.non_empty(vim.trim(ws.base_name or "")),
    base_ref = util.non_empty(vim.trim(ws.base_ref or "")),
    gen = entry.gen,
    cancel = nil,
    cancelled = false,
    finished = false,
  }
  entry.in_flight = job

  run_step(job, { "status", "--porcelain=v2", "--branch" }, function(status_res)
    if not status_res.ok then
      complete_job(job, false, status_res.error or "git status failed")
      return
    end

    local parsed = parse_porcelain_v2(status_res.stdout)
    local branch = parsed.branch or job.expected_branch or "HEAD"
    if not is_job_valid(job, branch) then
      complete_job(job, false, "stale")
      return
    end

    resolve_compare_ref(job, parsed, branch, function(compare_ref, ahead, behind)
      complete_job(job, true, {
        branch = branch,
        base_ref = compare_ref,
        ahead = ahead,
        behind = behind,
        dirty = parsed.dirty,
        staged = parsed.staged,
        unstaged = parsed.unstaged,
        untracked = parsed.untracked,
      })
    end)
  end)
end

---Pure cache-only read. Never spawns a process or triggers a refresh.
---@param ws table
---@return PideWorkspaceGitStatus
function M.get_cached(ws)
  local entry = entries[ws.id]
  if entry and entry.ws == ws and entry.snapshot then
    if util.path_eq(entry.root, util.normalize_path(ws.root)) then
      return copy_snapshot(entry.snapshot)
    end
  end
  return make_unknown_snapshot(ws)
end

---@param ws table
---@param opts? { force?: boolean }
---@return boolean, string|nil
function M.refresh_async(ws, opts)
  opts = opts or {}
  if not is_workspace_open(ws) then
    return false, "workspace is not open"
  end
  local entry = ensure_entry(ws)

  if entry.in_flight then
    if opts.force then
      local old = entry.in_flight
      entry.in_flight = nil
      cancel_job(old)
      start_job(ws, entry)
      return true, nil
    end
    entry.pending = true
    return true, nil
  end

  start_job(ws, entry)
  return true, nil
end

---@param ws_id string
function M.clear(ws_id)
  local entry = entries[ws_id]
  if not entry then
    return
  end
  entry.gen = next_gen()
  entries[ws_id] = nil
  local old = entry.in_flight
  entry.in_flight = nil
  entry.pending = false
  cancel_job(old)
end

function M.reset()
  for ws_id in pairs(entries) do
    M.clear(ws_id)
  end
  entries = {}
  custom_runner = nil
end

return M
