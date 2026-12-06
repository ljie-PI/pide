--- Cross-platform single-writer lockfile protocol: atomic exclusive create
--- plus PID liveness probing.
local fs = require("pide.workspace.fs")
local process = require("pide.process")
local util = require("pide.util")

local M = {}

local uv = vim.uv
local LOCK_FILENAME = "lock"
local LOCK_MODE = tonumber("600", 8)
local MAX_ACQUIRE_ATTEMPTS = 3
local CORRUPT_LOCK_GRACE_S = 5
local CORRUPT_LOCK_RETRY_WAIT_MS = 50

local function lock_path_for(pide_dir)
  return pide_dir .. "/" .. LOCK_FILENAME
end

local function make_result(handle, owner, reason)
  return { handle = handle, owner = owner, reason = reason }
end

local function current_payload()
  return {
    pid = vim.fn.getpid(),
    host = process.hostname(),
    nonce = util.unique_token(),
  }
end

---@param lock_data table|nil
---@param current_host string
---@return "stale"|"alive"|"foreign"|"corrupt"
local function classify_lock(lock_data, current_host)
  if
    type(lock_data) ~= "table"
    or not process.is_positive_int(lock_data.pid)
    or type(lock_data.host) ~= "string"
    or lock_data.host == ""
    or type(lock_data.nonce) ~= "string"
    or lock_data.nonce == ""
  then
    return "corrupt"
  end

  if lock_data.host ~= current_host then
    return "foreign"
  end

  return process.is_pid_alive(lock_data.pid) and "alive" or "stale"
end

local function format_reason(state, lock_data)
  if state == "alive" then
    return string.format("workspace locked by active pid %d", lock_data.pid)
  end
  if state == "foreign" then
    return string.format("workspace locked by host %s", lock_data.host)
  end
  return "workspace lockfile is corrupt or unreadable"
end

local function read_lock_file(path)
  local raw = fs.read_file(path)
  if not raw or vim.trim(raw) == "" then
    return nil
  end
  local ok, decoded = pcall(vim.json.decode, raw)
  if not ok or type(decoded) ~= "table" then
    return nil
  end
  return decoded
end

local function probe_lock(lock_path)
  if not uv.fs_stat(lock_path) then
    return "absent", nil, nil
  end
  local existing = read_lock_file(lock_path)
  local state = classify_lock(existing, process.hostname())
  if state == "stale" then
    return "stale", existing, nil
  end
  return state, existing, format_reason(state, existing)
end

--- A corrupt lockfile younger than the grace window may be another contender's
--- in-flight write, so it is never stolen; older ones are crash leftovers.
---@param lock_path string
---@return boolean
local function is_recent(lock_path)
  local stat = uv.fs_stat(lock_path)
  return stat ~= nil and (os.time() - stat.mtime.sec) < CORRUPT_LOCK_GRACE_S
end

local function write_exclusive(fd, encoded)
  local ok_write, write_err = uv.fs_write(fd, encoded, 0)
  local ok_sync, sync_err = uv.fs_fsync(fd)
  uv.fs_close(fd)
  if not ok_write then
    return false, write_err
  end
  if not ok_sync then
    return false, sync_err
  end
  return true, nil
end

local LockHandle = {}
LockHandle.__index = LockHandle

function LockHandle:release()
  if self.released then
    return
  end
  self.released = true
  local on_disk = read_lock_file(self.path)
  if on_disk and on_disk.nonce == self.payload.nonce then
    uv.fs_unlink(self.path)
  end
end

local function new_handle(lock_path, payload)
  return setmetatable({ path = lock_path, payload = payload, released = false }, LockHandle)
end

---@param pide_dir string
---@return { handle: table|nil, owner: table|nil, reason: string|nil }
function M.acquire(pide_dir)
  local lock_path = lock_path_for(pide_dir)
  local payload = current_payload()
  local encoded = vim.json.encode(payload)

  vim.fn.mkdir(pide_dir, "p")

  for _ = 1, MAX_ACQUIRE_ATTEMPTS do
    local fd, open_msg, open_err = uv.fs_open(lock_path, "wx", LOCK_MODE)
    if fd then
      local ok_write, write_err = write_exclusive(fd, encoded)
      if ok_write then
        return make_result(new_handle(lock_path, payload), nil, nil)
      end
      -- The exclusive create already owns the path, so dropping the partial file is safe.
      uv.fs_unlink(lock_path)
      return make_result(
        nil,
        nil,
        string.format("failed to create lockfile: %s", tostring(write_err))
      )
    end
    if open_err ~= "EEXIST" then
      return make_result(
        nil,
        nil,
        string.format("failed to create lockfile: %s", tostring(open_msg))
      )
    end

    local state, owner, reason = probe_lock(lock_path)
    if state == "alive" or state == "foreign" then
      return make_result(nil, owner, reason)
    end
    if state == "stale" then
      -- ENOENT is ignored: a racing contender already removed the stale lock.
      uv.fs_unlink(lock_path)
    elseif state == "corrupt" and not is_recent(lock_path) then
      uv.fs_unlink(lock_path)
    elseif state == "corrupt" then
      vim.wait(CORRUPT_LOCK_RETRY_WAIT_MS)
    end
  end

  return make_result(nil, nil, "lock contention")
end

return M
