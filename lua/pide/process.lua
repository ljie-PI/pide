--- Cross-platform child-process layer: spawn/stop, liveness probing, and
--- Windows .cmd/.bat shim resolution.
local M = {}

local uv = vim.uv

local function is_windows()
  return vim.fn.has("win32") == 1
end

local function is_linux()
  return vim.fn.has("linux") == 1
end

local function is_dead_linux_state(state)
  return state == "Z" or state == "X" or state == "x"
end

local function read_linux_proc_stat(pid)
  local path = string.format("/proc/%d/stat", pid)
  local f = io.open(path, "r")
  if not f then
    return nil
  end
  local raw = f:read("*a")
  f:close()
  if type(raw) ~= "string" or raw == "" then
    return nil
  end
  -- Field 2 (comm) is wrapped in parentheses and may contain spaces or ')'.
  local after = raw:match(".*%)%s*(.+)")
  if not after then
    return nil
  end
  local fields = {}
  for tok in after:gmatch("%S+") do
    fields[#fields + 1] = tok
    if #fields >= 20 then
      break
    end
  end
  if #fields < 20 then
    return nil
  end
  return {
    state = fields[1],
    pgrp = tonumber(fields[3]),
    starttime = fields[20],
  }
end

local PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
local win_ffi_cache = nil

local WIN_FFI_CDEFS = {
  [[
    typedef struct {
      uint32_t dwLowDateTime;
      uint32_t dwHighDateTime;
    } pide_win_filetime_t;
  ]],
  [[
    void* __stdcall OpenProcess(
      uint32_t dwDesiredAccess,
      int32_t bInheritHandle,
      uint32_t dwProcessId
    );
  ]],
  [[
    int32_t __stdcall GetProcessTimes(
      void* hProcess,
      pide_win_filetime_t* lpCreationTime,
      pide_win_filetime_t* lpExitTime,
      pide_win_filetime_t* lpKernelTime,
      pide_win_filetime_t* lpUserTime
    );
  ]],
  [[
    int32_t __stdcall CloseHandle(void* hObject);
  ]],
}

local function get_win_ffi()
  if win_ffi_cache ~= nil then
    return win_ffi_cache or nil
  end
  local ok, state = pcall(function()
    local ffi = require("ffi")
    for _, decl in ipairs(WIN_FFI_CDEFS) do
      pcall(ffi.cdef, decl)
    end
    return {
      ffi = ffi,
      kernel32 = ffi.load("kernel32"),
      shift32 = ffi.cast("uint64_t", 4294967296),
    }
  end)
  win_ffi_cache = ok and state or false
  return win_ffi_cache or nil
end

local function read_windows_start_token_ffi(w, pid)
  local ok_open, handle = pcall(function()
    return w.kernel32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid)
  end)
  if not ok_open then
    return false, nil
  end
  if handle == nil then
    return true, nil
  end
  local ok_times, times_res, creation = pcall(function()
    local c = w.ffi.new("pide_win_filetime_t[1]")
    local e = w.ffi.new("pide_win_filetime_t[1]")
    local k = w.ffi.new("pide_win_filetime_t[1]")
    local u = w.ffi.new("pide_win_filetime_t[1]")
    local res = w.kernel32.GetProcessTimes(handle, c, e, k, u)
    return res, c
  end)
  pcall(function()
    w.kernel32.CloseHandle(handle)
  end)
  if not ok_times then
    return false, nil
  end
  if times_res ~= 0 then
    local ok_conv, digits = pcall(function()
      local ft = w.ffi.cast("uint64_t", creation[0].dwHighDateTime) * w.shift32
        + w.ffi.cast("uint64_t", creation[0].dwLowDateTime)
      return (tostring(ft):gsub("ULL$", ""))
    end)
    if not ok_conv then
      return false, nil
    end
    if digits:match("^%d+$") then
      return true, "win:" .. digits
    end
  end
  return true, nil
end

local function read_windows_start_token(pid)
  local w = get_win_ffi()
  if w then
    local ffi_ok, token = read_windows_start_token_ffi(w, pid)
    if ffi_ok then
      return token, true
    end
  end

  local ps = vim.fn.exepath("powershell.exe")
  if ps == "" then
    ps = vim.fn.exepath("pwsh")
  end
  if ps == "" then
    ps = "powershell.exe"
  end
  local ok, res = pcall(function()
    local script =
      string.format("(Get-Process -Id %d -ErrorAction Stop).StartTime.ToFileTimeUtc()", pid)
    return vim
      .system({
        ps,
        "-NoProfile",
        "-NonInteractive",
        "-Command",
        script,
      }, { text = true })
      :wait(5000)
  end)
  if ok and res and res.code == 0 then
    local trimmed = vim.trim(res.stdout or "")
    if trimmed:match("^%d+$") then
      return "win:" .. trimmed, true
    end
  end
  return nil, true
end

---@return string
function M.hostname()
  return uv.os_gethostname() or "unknown"
end

---@param n any
---@return boolean
function M.is_positive_int(n)
  return type(n) == "number" and n > 0 and math.floor(n) == n
end

---Classify a `uv.kill(pid, 0)` probe result. `ok` means the target is alive;
---EPERM/EACCES mean the target exists but may not be signaled, which still
---counts as alive so a locked workspace is never mistaken for stale.
---@param ok boolean|nil
---@param err_name string|nil
---@return boolean alive
function M.classify_probe(ok, err_name)
  if ok then
    return true
  end
  return err_name == "EPERM" or err_name == "EACCES"
end

---@param pid integer
---@return boolean
function M.is_pid_alive(pid)
  if not M.is_positive_int(pid) then
    return false
  end
  local ok, _, err_name = uv.kill(pid, 0)
  return M.classify_probe(ok, err_name)
end

---@param pid integer
---@return boolean
function M.probe_pid(pid)
  if not M.is_pid_alive(pid) then
    return false
  end
  if is_linux() then
    local stat = read_linux_proc_stat(pid)
    if stat and is_dead_linux_state(stat.state) then
      return false
    end
  end
  return true
end

local function read_posix_ps_identity(pid)
  local ok, res = pcall(function()
    local cmd = { "ps", "-o", "state=,pgid=,lstart=", "-p", tostring(pid) }
    return vim.system(cmd, { text = true, env = { LC_ALL = "C" } }):wait(1000)
  end)
  if not ok or type(res) ~= "table" or res.code ~= 0 then
    return nil
  end
  local line = vim.trim(res.stdout or "")
  if line == "" then
    return nil
  end
  local state, pgid_str, lstart = line:match("^(%S+)%s+(%d+)%s+(.+)$")
  if not state or not lstart then
    return nil
  end
  local pgid = tonumber(pgid_str)
  local trimmed_lstart = vim.trim(lstart)
  return {
    zombie = state:sub(1, 1) == "Z",
    pgid = M.is_positive_int(pgid) and pgid or nil,
    start_token = trimmed_lstart ~= "" and ("posix-lstart:" .. trimmed_lstart) or nil,
  }
end

---@param pid integer
---@return { zombie: boolean, pgid: integer|nil, start_token: string|nil }|nil
function M.read_proc_identity(pid)
  if not M.is_positive_int(pid) then
    return nil
  end
  if is_windows() then
    if not M.is_pid_alive(pid) then
      return nil
    end
    local token = read_windows_start_token(pid)
    if not token then
      return nil
    end
    return {
      zombie = false,
      pgid = nil,
      start_token = token,
    }
  end
  if is_linux() then
    local stat = read_linux_proc_stat(pid)
    if not stat then
      return nil
    end
    local token = (type(stat.starttime) == "string" and stat.starttime:match("^%d+$"))
        and ("linux-proc-stat:" .. stat.starttime)
      or nil
    return {
      zombie = is_dead_linux_state(stat.state),
      pgid = M.is_positive_int(stat.pgrp) and stat.pgrp or nil,
      start_token = token,
    }
  end
  if not M.is_pid_alive(pid) then
    return nil
  end
  return read_posix_ps_identity(pid)
end

---@param pid integer
---@return integer|nil
function M.read_pgid(pid)
  if not M.is_positive_int(pid) or is_windows() then
    return nil
  end
  local ident = M.read_proc_identity(pid)
  if not ident or ident.zombie then
    return nil
  end
  return ident.pgid
end

---@param pid integer
---@return string|nil token, boolean supported
function M.read_os_start_token(pid)
  if not M.is_positive_int(pid) then
    return nil, false
  end
  if is_windows() then
    return read_windows_start_token(pid)
  end
  local ident = M.read_proc_identity(pid)
  if not ident or ident.zombie then
    return nil, true
  end
  return ident.start_token, true
end

---@param pid integer|nil
---@return string
function M.capture_start_token(pid)
  if M.is_positive_int(pid) then
    local token = M.read_os_start_token(pid)
    if token then
      return token
    end
    return string.format("spawn:%d:%s", pid, tostring(uv.hrtime()))
  end
  return string.format("spawn:0:%s", tostring(uv.hrtime()))
end

local function is_group_alive(pgid)
  if not M.is_positive_int(pgid) then
    return false
  end
  local ok, _, err_name = uv.kill(-pgid, 0)
  return M.classify_probe(ok, err_name)
end

local function signal_group(pgid, sig)
  if M.is_positive_int(pgid) then
    pcall(uv.kill, -pgid, sig)
  end
end

---Verify that a persisted OS process identity still belongs to the same live
---process. Returns `true` when verified alive, `false` when dead or PID-reused,
---and `nil` when verification cannot be performed (fail-closed).
---@param identity { pid?: integer, pgid?: integer, host?: string, start_token?: string }
---@return boolean|nil alive, string|nil reason
function M.is_process_identity_alive(identity)
  if type(identity) ~= "table" or not M.is_positive_int(identity.pid) then
    return false, "invalid_pid"
  end
  if type(identity.host) ~= "string" or identity.host == "" then
    return nil, "missing_host"
  end
  if identity.host ~= M.hostname() then
    return nil, "host_mismatch"
  end
  if not M.is_pid_alive(identity.pid) then
    return false, "not_running"
  end
  local live = M.read_proc_identity(identity.pid)
  if not live then
    if not M.is_pid_alive(identity.pid) then
      return false, "not_running"
    end
    return nil, "identity_unverifiable"
  end
  if live.zombie then
    return false, "zombie"
  end
  if type(identity.start_token) ~= "string" or identity.start_token == "" then
    return nil, "missing_start_token"
  end
  if type(live.start_token) ~= "string" or live.start_token == "" then
    return nil, "identity_unverifiable"
  end
  if live.start_token ~= identity.start_token then
    return false, "pid_reuse_mismatch"
  end
  if not is_windows() then
    if not M.is_positive_int(identity.pgid) or not M.is_positive_int(live.pgid) then
      return nil, "missing_pgid"
    end
    if live.pgid ~= identity.pgid then
      return false, "pgid_mismatch"
    end
  end
  return true, nil
end

-- cmd.exe has no reliable escape for `%` on the command line; expansion risk is
-- accepted. `!` is only special under delayed expansion, which is off by default
-- and never enabled by our invocation, so it stays literal without escaping.
local CMD_METACHARS = "[%(%)%^%<%>%&%|]"

local function quote_cmd_element(el)
  if #el == 0 or el:find('[%s"]') then
    return '"' .. el .. '"'
  end
  return (el:gsub(CMD_METACHARS, "^%0"))
end

---Build the single command string handed to `cmd.exe /d /s /c` for a .cmd/.bat
---shim. `/S` strips exactly the first and last quote of the command line, so
---wrapping the inner line in one extra outer quote pair preserves every inner
---quote.
---@param path string absolute .cmd/.bat path
---@param args string[]
---@return string
function M.build_cmd_shim(path, args)
  local parts = { '"' .. path .. '"' }
  for _, arg in ipairs(args) do
    parts[#parts + 1] = quote_cmd_element(arg)
  end
  return '"' .. table.concat(parts, " ") .. '"'
end

local function is_shim_path(path)
  local lower = path:lower()
  return vim.endswith(lower, ".cmd") or vim.endswith(lower, ".bat")
end

---@class PideSpawnPlan
---@field argv string[] final argv for the spawner
---@field verbatim boolean true for cmd.exe .cmd/.bat shims (uv.spawn verbatim)
---@field display string final command line, for health reporting

---Resolve an agent command into a spawn plan. POSIX and Windows `.exe` spawn
---via `vim.system`; Windows `.cmd`/`.bat` shims are wrapped in a verbatim
---`cmd.exe /d /s /c` command line, because libuv quotes argv MSVC-style and
---cmd.exe does not accept that quoting, and `vim.system` cannot disable it.
---@param cmd string[]
---@param opts? { exepath?: fun(name: string): string }
---@return PideSpawnPlan|nil, string|nil
function M.resolve_command(cmd, opts)
  opts = opts or {}
  local exepath = opts.exepath or vim.fn.exepath
  local name = type(cmd) == "table" and cmd[1] or nil
  if type(name) ~= "string" or name == "" then
    return nil, string.format("agent executable not found: %s", tostring(name))
  end

  local exe = exepath(name)
  -- Windows PATHEXT may resolve the bare name to a .cmd/.bat shim directly.
  local shim_path = is_shim_path(exe) and exe or ""
  -- The .cmd/.bat fallback is not Windows-gated so the shim branch stays
  -- testable on POSIX CI through the injectable exepath.
  if shim_path == "" then
    for _, ext in ipairs({ ".cmd", ".bat" }) do
      local candidate = exepath(name .. ext)
      if candidate ~= "" then
        shim_path = candidate
        break
      end
    end
  end
  if shim_path ~= "" then
    local shim = M.build_cmd_shim(shim_path, vim.list_slice(cmd, 2))
    local argv = { "cmd.exe", "/d", "/s", "/c", shim }
    return { argv = argv, verbatim = true, display = table.concat(argv, " ") }, nil
  end
  if exe == "" then
    return nil, string.format("agent executable not found: %s", tostring(name))
  end

  local args = vim.list_slice(cmd, 2)
  local display = exe
  if #args > 0 then
    display = display .. " " .. table.concat(args, " ")
  end
  return { argv = vim.list_slice(cmd, 1), verbatim = false, display = display }, nil
end

local function new_handle()
  return {
    sys = nil,
    pid = nil,
    pgid = nil,
    host = M.hostname(),
    exited = false,
    exit_code = nil,
    exit_signal = nil,
  }
end

local function spawn_system(plan, opts)
  opts = opts or {}
  local handle = new_handle()

  local sys_opts = {
    cwd = opts.cwd,
    env = opts.env,
    -- POSIX detaches so Pi survives a Neovim crash; on Windows a detached child
    -- would escape libuv's Job Object and outlive Neovim as an orphan tree.
    detach = not is_windows(),
    stdin = opts.stdin ~= false,
    stdout = opts.stdout,
    stderr = opts.stderr,
    text = opts.text == true,
  }

  local ok, sys_or_err = pcall(vim.system, plan.argv, sys_opts, function(res)
    handle.exited = true
    handle.exit_code = res.code
    handle.exit_signal = res.signal
    if opts.on_exit then
      vim.schedule(function()
        opts.on_exit(res)
      end)
    end
  end)
  if not ok or not sys_or_err then
    return nil, tostring(sys_or_err)
  end

  handle.sys = sys_or_err
  handle.pid = sys_or_err.pid
  -- A detached child becomes its own session/group leader, so pgid == pid
  -- without consulting ps.
  handle.pgid = handle.pid
  -- On Windows each signal is TerminateProcess; POSIX stops use group signals.
  handle.kill = function(_, sig)
    pcall(handle.sys.kill, handle.sys, sig)
  end
  return handle, nil
end

-- Minimal vim.SystemObj-compatible surface (write/wait/pid) over uv.spawn so
-- cmd.exe verbatim plans need no special handling in transport_pi.
local VerbatimSys = {}
VerbatimSys.__index = VerbatimSys

function VerbatimSys:write(data)
  local stdin = self._stdin
  if not stdin then
    error("stdin has not been opened on this object")
  end
  if data == nil then
    self._stdin = nil
    stdin:shutdown(function()
      if not stdin:is_closing() then
        stdin:close()
      end
    end)
    return
  end
  stdin:write(data)
end

function VerbatimSys:wait(timeout)
  vim.wait(timeout or math.huge, function()
    return self._handle.exited
  end, 10)
end

local function build_spawn_env(env)
  if not env then
    return nil
  end
  -- Match vim.system: extend the current environment, uv.spawn would replace it.
  local merged = vim.tbl_extend("force", vim.fn.environ(), env)
  local renv = {}
  for k, v in pairs(merged) do
    renv[#renv + 1] = tostring(k) .. "=" .. tostring(v)
  end
  return renv
end

local function close_pipe(pipe)
  if pipe and not pipe:is_closing() then
    pipe:close()
  end
end

local function spawn_verbatim(plan, opts)
  opts = opts or {}
  local handle = new_handle()

  local stdin_pipe = opts.stdin ~= false and uv.new_pipe(false) or nil
  local stdout_pipe = type(opts.stdout) == "function" and uv.new_pipe(false) or nil
  local stderr_pipe = type(opts.stderr) == "function" and uv.new_pipe(false) or nil
  local proc_handle = nil

  local function forward(pipe, cb)
    pipe:read_start(function(err, data)
      cb(err, data)
      if err or data == nil then
        pipe:read_stop()
        pipe:close()
      end
    end)
  end

  local function on_exit(code, signal)
    handle.exited = true
    handle.exit_code = code
    handle.exit_signal = signal
    close_pipe(stdin_pipe)
    -- libuv closes the Job Object eagerly on child exit; descendants escape it
    -- because of SILENT_BREAKAWAY_OK, so active stop kills the tree separately.
    if proc_handle and not proc_handle:is_closing() then
      proc_handle:close()
    end
    if opts.on_exit then
      vim.schedule(function()
        opts.on_exit({ code = code, signal = signal })
      end)
    end
  end

  local proc, spawn_pid = uv.spawn("cmd.exe", {
    args = vim.list_slice(plan.argv, 2),
    -- verbatim keeps luv from MSVC-quoting the shim string, which cmd.exe
    -- would misread. No detach: the child must stay in the Job Object.
    verbatim = true,
    hide = true,
    stdio = { stdin_pipe, stdout_pipe, stderr_pipe },
    cwd = opts.cwd,
    env = build_spawn_env(opts.env),
  }, on_exit)
  if not proc then
    close_pipe(stdin_pipe)
    close_pipe(stdout_pipe)
    close_pipe(stderr_pipe)
    return nil, tostring(spawn_pid)
  end
  proc_handle = proc
  handle.pid = spawn_pid

  if stdout_pipe then
    forward(stdout_pipe, opts.stdout)
  end
  if stderr_pipe then
    forward(stderr_pipe, opts.stderr)
  end

  handle.kill = function(_, sig)
    pcall(uv.kill, handle.pid, sig)
  end
  handle.sys = setmetatable({
    pid = handle.pid,
    _stdin = stdin_pipe,
    _handle = handle,
  }, VerbatimSys)
  return handle, nil
end

---@param plan PideSpawnPlan
---@param opts? table
---@return table|nil handle, string|nil err
function M.spawn(plan, opts)
  if plan.verbatim then
    return spawn_verbatim(plan, opts)
  end
  return spawn_system(plan, opts)
end

local LOG_FILE_MODE = tonumber("644", 8)

---@class PideRedirectedSpawnOpts
---@field log_path string
---@field cwd? string
---@field env? table<string, string>
---@field detached? boolean
---@field on_exit? fun(res: { code: integer, signal: integer })

---Spawn a process with stdout and stderr redirected directly to a log file fd
---(no Neovim stdio pipes) so POSIX detached children survive Neovim exit/crash.
---@param plan PideSpawnPlan
---@param opts PideRedirectedSpawnOpts
---@return table|nil handle, string|nil err
function M.spawn_redirected(plan, opts)
  opts = opts or {}
  if type(plan) ~= "table" or type(plan.argv) ~= "table" or type(plan.argv[1]) ~= "string" then
    return nil, "invalid spawn plan"
  end
  if type(opts.log_path) ~= "string" or opts.log_path == "" then
    return nil, "log_path is required"
  end

  vim.fn.mkdir(vim.fn.fnamemodify(opts.log_path, ":h"), "p")
  local log_fd, log_err = uv.fs_open(opts.log_path, "a", LOG_FILE_MODE)
  if not log_fd then
    return nil, string.format("failed to open log file %s: %s", opts.log_path, tostring(log_err))
  end
  local null_path = is_windows() and "NUL" or "/dev/null"
  local null_fd = uv.fs_open(null_path, "r", 0)

  local handle = new_handle()
  handle.redirected = true
  local detached = opts.detached
  if detached == nil then
    detached = not is_windows()
  end
  handle.detached = detached == true
  local proc_handle = nil

  local function on_exit(code, signal)
    handle.exited = true
    handle.exit_code = code
    handle.exit_signal = signal
    if proc_handle and not proc_handle:is_closing() then
      proc_handle:close()
    end
    if opts.on_exit then
      vim.schedule(function()
        opts.on_exit({ code = code, signal = signal })
      end)
    end
  end

  local proc, spawn_pid = uv.spawn(plan.argv[1], {
    args = vim.list_slice(plan.argv, 2),
    cwd = opts.cwd,
    env = build_spawn_env(opts.env),
    detached = handle.detached,
    verbatim = plan.verbatim == true,
    hide = true,
    stdio = { null_fd, log_fd, log_fd },
  }, on_exit)

  if null_fd then
    pcall(uv.fs_close, null_fd)
  end
  pcall(uv.fs_close, log_fd)

  if not proc then
    return nil, tostring(spawn_pid)
  end

  proc_handle = proc
  -- Unref detached children so Neovim can exit cleanly without blocking on them.
  if handle.detached then
    proc:unref()
  end

  handle.pid = spawn_pid
  handle.pgid = (not is_windows() and handle.detached) and spawn_pid or nil
  local ident = M.read_proc_identity(spawn_pid)
  if ident then
    handle.start_token = ident.start_token
    if not is_windows() and handle.detached and M.is_positive_int(ident.pgid) then
      handle.pgid = ident.pgid
    end
  end

  handle.kill = function(_, sig)
    if not is_windows() and M.is_positive_int(handle.pgid) then
      signal_group(handle.pgid, sig)
    else
      pcall(uv.kill, handle.pid, sig)
    end
  end
  handle.sys = setmetatable({
    pid = handle.pid,
    _stdin = nil,
    _handle = handle,
  }, VerbatimSys)
  return handle, nil
end

local function stop_posix(handle, grace_ms, term_ms, wait_ms)
  local pgid = handle.pgid or handle.pid
  local function group_done()
    return handle.exited and not is_group_alive(pgid)
  end

  if not handle.redirected then
    -- Close stdin first so Pi can abort and exit cleanly.
    pcall(handle.sys.write, handle.sys, nil)
  end

  local ready = handle.redirected and group_done() or vim.wait(grace_ms, group_done, 10)
  if not ready then
    signal_group(pgid, "sigterm")
    if not vim.wait(term_ms, group_done, 10) then
      signal_group(pgid, "sigkill")
      vim.wait(200, function()
        return not is_group_alive(pgid)
      end, 10)
    end
  end

  -- wait() runs last so inherited grandchild stdout pipes cannot stall shutdown.
  pcall(handle.sys.wait, handle.sys, wait_ms)
  handle.exited = true
end

-- libuv's Job Object uses JOB_OBJECT_LIMIT_SILENT_BREAKAWAY_OK: only the direct
-- child joins it, so grandchildren (the Node process behind a cmd.exe shim, MCP
-- children) escape handle:kill(). taskkill /T walks the parent-child links, so
-- it must run while the direct child still exists.
local function kill_windows_tree(pid)
  if not M.is_positive_int(pid) then
    return
  end
  pcall(function()
    local cmd = { "taskkill", "/T", "/F", "/PID", tostring(pid) }
    vim.system(cmd, { text = true }):wait(2000)
  end)
end

local function stop_windows(handle, _grace_ms, term_ms, wait_ms)
  local function exited()
    return handle.exited
  end

  kill_windows_tree(handle.pid)
  pcall(handle.sys.write, handle.sys, nil)

  if not vim.wait(term_ms, exited, 10) then
    handle:kill("sigkill")
  end

  pcall(handle.sys.wait, handle.sys, wait_ms)
  handle.exited = true
end

---@param handle table
---@param opts? { grace_ms?: integer, term_ms?: integer, wait_ms?: integer }
function M.stop(handle, opts)
  if not handle or not handle.sys then
    return
  end
  opts = opts or {}
  local grace_ms = opts.grace_ms or 250
  local term_ms = opts.term_ms or 300
  local wait_ms = opts.wait_ms or 500
  if is_windows() then
    stop_windows(handle, grace_ms, term_ms, wait_ms)
  else
    stop_posix(handle, grace_ms, term_ms, wait_ms)
  end
end

---@param pid integer
---@param pgid? integer
---@param opts? { term_ms?: integer, kill_ms?: integer }
---@return boolean terminated
function M.terminate_pid(pid, pgid, opts)
  if not M.is_positive_int(pid) or pid == vim.fn.getpid() then
    return false
  end
  if not M.probe_pid(pid) then
    return true
  end

  opts = opts or {}
  local term_ms = opts.term_ms or 250
  local kill_ms = opts.kill_ms or 300

  if is_windows() then
    kill_windows_tree(pid)
    if not vim.wait(term_ms, function()
      return not M.probe_pid(pid)
    end, 10) then
      pcall(uv.kill, pid, "sigkill")
      vim.wait(kill_ms, function()
        return not M.probe_pid(pid)
      end, 10)
    end
    return not M.probe_pid(pid)
  end

  -- Only signal a process group when the live process is verified as its own detached group leader.
  local live_pgid = M.read_pgid(pid)
  local self_pgid = M.read_pgid(vim.fn.getpid())
  local use_group = M.is_positive_int(pgid)
    and pgid == pid
    and live_pgid == pgid
    and pgid ~= vim.fn.getpid()
    and pgid ~= self_pgid
  local function signal_target(sig)
    if use_group then
      local ok = pcall(uv.kill, -pgid, sig)
      if not ok then
        pcall(uv.kill, pid, sig)
      end
    else
      pcall(uv.kill, pid, sig)
    end
  end

  signal_target("sigterm")
  if not vim.wait(term_ms, function()
    return not M.probe_pid(pid)
  end, 10) then
    signal_target("sigkill")
    vim.wait(kill_ms, function()
      return not M.probe_pid(pid)
    end, 10)
  end
  return not M.probe_pid(pid)
end

---Precisely stop a detached process after verifying its OS process identity.
---Fails closed without signaling on host mismatch, missing start_token, or PID reuse.
---@param identity { pid?: integer, pgid?: integer, host?: string, start_token?: string }
---@param opts? { term_ms?: integer, kill_ms?: integer }
---@return boolean stopped, string|nil err
function M.stop_detached(identity, opts)
  opts = opts or {}
  local alive, reason = M.is_process_identity_alive(identity)
  if alive ~= true then
    return false, reason or "not_running"
  end
  if identity.pid == vim.fn.getpid() then
    return false, "cannot_stop_self"
  end

  local term_ms = opts.term_ms or 400
  local kill_ms = opts.kill_ms or 300

  if is_windows() then
    local function stopped()
      return not M.is_pid_alive(identity.pid)
    end
    kill_windows_tree(identity.pid)
    if not vim.wait(term_ms, stopped, 10) then
      pcall(uv.kill, identity.pid, "sigkill")
      vim.wait(kill_ms, stopped, 10)
    end
    if M.is_pid_alive(identity.pid) then
      return false, "stop_failed"
    end
  else
    local pgid = M.is_positive_int(identity.pgid) and identity.pgid or identity.pid
    local self_pgid = M.read_pgid(vim.fn.getpid())
    local use_group = pgid ~= vim.fn.getpid() and pgid ~= self_pgid
    local function stopped()
      return not M.probe_pid(identity.pid) and (not use_group or not is_group_alive(pgid))
    end
    if use_group then
      signal_group(pgid, "sigterm")
    end
    pcall(uv.kill, identity.pid, "sigterm")
    if not vim.wait(term_ms, stopped, 10) then
      if use_group then
        signal_group(pgid, "sigkill")
      end
      pcall(uv.kill, identity.pid, "sigkill")
      vim.wait(kill_ms, stopped, 10)
    end
    if not stopped() then
      if M.is_process_identity_alive(identity) == true then
        return false, "stop_failed"
      end
    end
  end

  return true, nil
end

return M
