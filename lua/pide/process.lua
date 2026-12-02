--- POSIX process-group inspection, detached spawn, and group-kill lifecycle (ADR-0002).
local M = {}

local uv = vim.uv

---@return string
function M.hostname()
  return uv.os_gethostname() or "unknown"
end

---@param pid integer
---@return boolean
function M.is_alive(pid)
  if type(pid) ~= "number" or pid <= 0 or math.floor(pid) ~= pid then
    return false
  end
  local ok, _, err_name = uv.kill(pid, 0)
  if ok then
    return true
  end
  return err_name == "EPERM"
end

---@param pid integer
---@return { pgid: integer, stat: string, start_time: string }|nil
function M.read_info(pid)
  if type(pid) ~= "number" or pid <= 0 or math.floor(pid) ~= pid then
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
  if not M.is_alive(pid) then
    return nil, true
  end
  local info = M.read_info(pid)
  if not info then
    return nil, not M.is_alive(pid)
  end
  -- Zombies respond to kill(0) as alive on POSIX (ADR-0002).
  if info.stat:find("Z", 1, true) then
    return nil, true
  end
  return info, false
end

local function is_group_alive(pgid)
  if type(pgid) ~= "number" or pgid <= 0 then
    return false
  end
  local ok, _, err_name = uv.kill(-pgid, 0)
  if ok then
    return true
  end
  return err_name == "EPERM"
end

local function signal_group(pgid, sig)
  if type(pgid) == "number" and pgid > 0 then
    pcall(uv.kill, -pgid, sig)
  end
end

---@param cmd string[]
---@param opts? table
---@return table|nil, string|nil
function M.spawn_detached(cmd, opts)
  opts = opts or {}
  local handle = {
    sys = nil,
    pid = nil,
    pgid = nil,
    start_time = nil,
    host = M.hostname(),
    exited = false,
    exit_code = nil,
    exit_signal = nil,
  }

  local sys_opts = {
    cwd = opts.cwd,
    env = opts.env,
    detach = true,
    stdin = opts.stdin ~= false,
    stdout = opts.stdout,
    stderr = opts.stderr,
    text = opts.text == true,
  }

  local ok, sys_or_err = pcall(vim.system, cmd, sys_opts, function(res)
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
  local info = handle.pid and M.read_info(handle.pid) or nil
  handle.pgid = (info and info.pgid) or handle.pid
  handle.start_time = info and info.start_time or ""
  return handle, nil
end

-- Close stdin, then group SIGTERM -> SIGKILL, then wait() last (ADR-0002).
---@param handle table
---@param opts? { grace_ms?: integer, term_ms?: integer, wait_ms?: integer }
function M.stop_group(handle, opts)
  if not handle or not handle.sys then
    return
  end
  opts = opts or {}
  local grace_ms = opts.grace_ms or 250
  local term_ms = opts.term_ms or 300
  local wait_ms = opts.wait_ms or 500
  local pgid = handle.pgid or handle.pid

  -- Close stdin first so Pi can abort and exit cleanly (ADR-0001).
  pcall(handle.sys.write, handle.sys, nil)

  local exited_gracefully = vim.wait(grace_ms, function()
    return handle.exited and not is_group_alive(pgid)
  end, 10)

  if not exited_gracefully then
    signal_group(pgid, "sigterm")
    local exited_term = vim.wait(term_ms, function()
      return handle.exited and not is_group_alive(pgid)
    end, 10)
    if not exited_term then
      signal_group(pgid, "sigkill")
      vim.wait(200, function()
        return not is_group_alive(pgid)
      end, 10)
    end
  end

  -- wait() runs last so inherited grandchild stdout pipes cannot stall shutdown (ADR-0002).
  pcall(handle.sys.wait, handle.sys, wait_ms)
  handle.exited = true
end

--- Verify persisted orphan identity (host, pid, pgid, start_time) before group-killing (ADR-0002).
---@param meta { pid?: integer, pgid?: integer, start_time?: string, host?: string }|nil
---@return boolean killed
function M.kill_verified_orphan(meta)
  if type(meta) ~= "table" or meta.host ~= M.hostname() then
    return false
  end
  if
    type(meta.pid) ~= "number"
    or meta.pid <= 0
    or type(meta.pgid) ~= "number"
    or meta.pgid <= 0
  then
    return false
  end
  if type(meta.start_time) ~= "string" or meta.start_time == "" then
    return false
  end

  local info, dead_or_zombie = M.inspect_live(meta.pid)
  if dead_or_zombie or not info then
    return false
  end
  if info.pgid ~= meta.pgid or info.start_time ~= meta.start_time then
    return false
  end

  signal_group(meta.pgid, "sigterm")
  local gone = vim.wait(300, function()
    return not is_group_alive(meta.pgid)
  end, 10)
  if not gone then
    signal_group(meta.pgid, "sigkill")
    vim.wait(200, function()
      return not is_group_alive(meta.pgid)
    end, 10)
  end
  return true
end

return M
