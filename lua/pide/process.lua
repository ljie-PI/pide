--- Cross-platform child-process layer: spawn/stop, liveness probing, and
--- Windows .cmd/.bat shim resolution.
local M = {}

local uv = vim.uv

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
---@return { pgid: integer, stat: string, start_time: string }|nil
function M.read_info(pid)
  if not M.is_positive_int(pid) then
    return nil
  end
  -- Pin TZ=UTC + LC_ALL=C so lstart strings match across different session timezones and DST.
  local res = vim
    .system({ "ps", "-o", "pgid=,stat=,lstart=", "-p", tostring(pid) }, {
      text = true,
      env = { LC_ALL = "C", TZ = "UTC" },
    })
    :wait()
  if res.code ~= 0 then
    return nil
  end
  local line = vim.trim(res.stdout or "")
  if line == "" then
    return nil
  end
  local pgid_str, stat_str, start_str = line:match("^(%d+)%s+(%S+)%s+(.+)$")
  if not pgid_str then
    return nil
  end
  return {
    pgid = tonumber(pgid_str),
    stat = stat_str,
    start_time = vim.trim(start_str),
  }
end

---@param pid integer
---@return { pgid: integer, stat: string, start_time: string }|nil, boolean dead_or_zombie
function M.inspect_live(pid)
  if not M.is_pid_alive(pid) then
    return nil, true
  end
  local info = M.read_info(pid)
  if not info then
    return nil, not M.is_pid_alive(pid)
  end
  -- Zombies respond to kill(0) as alive on POSIX.
  if info.stat:find("Z", 1, true) then
    return nil, true
  end
  return info, false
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

local function is_windows()
  return vim.fn.has("win32") == 1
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
    -- Closing the uv process handle releases libuv's Job Object, whose
    -- KILL_ON_JOB_CLOSE flag takes any surviving grandchildren down with it.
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

local function stop_posix(handle, grace_ms, term_ms, wait_ms)
  local pgid = handle.pgid or handle.pid
  local function group_done()
    return handle.exited and not is_group_alive(pgid)
  end

  -- Close stdin first so Pi can abort and exit cleanly.
  pcall(handle.sys.write, handle.sys, nil)

  if not vim.wait(grace_ms, group_done, 10) then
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

local function stop_windows(handle, grace_ms, term_ms, wait_ms)
  local function exited()
    return handle.exited
  end

  -- Close stdin first so Pi can abort and exit cleanly.
  pcall(handle.sys.write, handle.sys, nil)

  if not vim.wait(grace_ms, exited, 10) then
    handle:kill("sigterm")
    if not vim.wait(term_ms, exited, 10) then
      handle:kill("sigkill")
    end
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

return M
