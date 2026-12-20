--- Cross-platform single-writer lockfile protocol: atomic exclusive create,
--- PID liveness probing, and mutex-guarded stale-lock reclamation.
local process = require("pide.process")
local util = require("pide.util")

local M = {}

local uv = vim.uv
local LOCK_FILENAME = "lock"
local RECLAIM_FILENAME = "lock.reclaim"
local LOCK_MODE = tonumber("600", 8)
local MAX_PID = 0x7fffffff
local MAX_ACQUIRE_ATTEMPTS = 3
local CORRUPT_LOCK_GRACE_S = 5
local CORRUPT_LOCK_RETRY_WAIT_MS = 50
local RECLAIM_RETRY_ATTEMPTS = 4
local RECLAIM_RETRY_WAIT_MS = 25
local RETRYABLE_UNLINK_ERRORS = { EPERM = true, EACCES = true, EBUSY = true }
local UNLINK_BACKOFF_MS = { 10, 25, 50 }

local function lock_path_for(pide_dir)
  return pide_dir .. "/" .. LOCK_FILENAME
end

local function reclaim_path_for(pide_dir)
  return pide_dir .. "/" .. RECLAIM_FILENAME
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

local function unlink_with_retry(path)
  local ok, err, err_name = uv.fs_unlink(path)
  for _, backoff_ms in ipairs(UNLINK_BACKOFF_MS) do
    if ok or err_name == "ENOENT" or not RETRYABLE_UNLINK_ERRORS[err_name] then
      return ok, err, err_name
    end
    vim.wait(backoff_ms)
    ok, err, err_name = uv.fs_unlink(path)
  end
  return ok, err, err_name
end

---@param pid integer
---@return "alive"|"stale"|"unknown"
local function probe_pid_liveness(pid)
  if not process.is_positive_int(pid) or pid > MAX_PID then
    return "unknown"
  end
  local ok, _, err_name = uv.kill(pid, 0)
  if process.classify_probe(ok, err_name) then
    return "alive"
  end
  if err_name == "ESRCH" then
    return "stale"
  end
  return "unknown"
end

---@param pid integer
---@return boolean
function M.is_pid_confirmed_dead(pid)
  return probe_pid_liveness(pid) == "stale"
end

---@param lock_data table|nil
---@param current_host string
---@return "stale"|"alive"|"foreign"|"corrupt"|"unknown"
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

  return probe_pid_liveness(lock_data.pid)
end

local function format_reason(state, lock_data)
  if state == "alive" then
    return string.format("workspace locked by active pid %d", lock_data.pid)
  end
  if state == "foreign" then
    return string.format("workspace locked by host %s", lock_data.host)
  end
  if state == "unknown" then
    return string.format(
      "workspace lock owner pid %s cannot be verified as dead; opened read-only",
      tostring(lock_data and lock_data.pid or "unknown")
    )
  end
  return "workspace lockfile is corrupt or unreadable"
end

local function format_reclaim_held_reason(reclaim_path, reclaim_owner)
  local owner_desc = "another process"
  if type(reclaim_owner) == "table" then
    local parts = {}
    if process.is_positive_int(reclaim_owner.pid) then
      table.insert(parts, string.format("pid %d", reclaim_owner.pid))
    end
    if type(reclaim_owner.host) == "string" and reclaim_owner.host ~= "" then
      table.insert(parts, string.format("host %s", reclaim_owner.host))
    end
    if #parts > 0 then
      owner_desc = table.concat(parts, " on ")
    end
  end
  return string.format(
    "workspace lock reclamation is held by %s; opened read-only. "
      .. "If no live Neovim owns this workspace, inspect and remove %s",
    owner_desc,
    reclaim_path
  )
end

local function read_lock_snapshot(path)
  local fd, open_err, open_code = uv.fs_open(path, "r", 0)
  if not fd then
    if open_code == "ENOENT" then
      return "absent", nil, nil, nil
    end
    return "error", nil, nil, open_err
  end

  local stat, stat_err = uv.fs_fstat(fd)
  if not stat then
    uv.fs_close(fd)
    return "error", nil, nil, stat_err
  end
  if stat.type ~= "file" then
    uv.fs_close(fd)
    return "error", nil, nil, string.format("not a regular file (%s)", tostring(stat.type))
  end
  if type(stat.size) ~= "number" or stat.size < 0 then
    uv.fs_close(fd)
    return "error", nil, nil, "invalid file size"
  end

  local raw = ""
  if stat.size > 0 then
    local read_err
    raw, read_err = uv.fs_read(fd, stat.size, 0)
    if raw == nil then
      uv.fs_close(fd)
      return "error", nil, nil, read_err
    end
  end

  uv.fs_close(fd)
  return "ok", raw, stat, nil
end

local function decode_lock_payload(raw)
  if not raw or vim.trim(raw) == "" then
    return nil
  end
  local ok, decoded = pcall(vim.json.decode, raw)
  if not ok or type(decoded) ~= "table" then
    return nil
  end
  return decoded
end

local function read_lock_file(path)
  local status, raw = read_lock_snapshot(path)
  if status ~= "ok" then
    return nil
  end
  return decode_lock_payload(raw)
end

--- A corrupt lockfile younger than the grace window may be another contender's
--- in-flight write, so it is never stolen; older ones are crash leftovers.
---@param stat table|nil
---@return boolean
local function is_recent_stat(stat)
  if type(stat) ~= "table" or type(stat.mtime) ~= "table" or type(stat.mtime.sec) ~= "number" then
    return true
  end
  return (os.time() - stat.mtime.sec) < CORRUPT_LOCK_GRACE_S
end

local function probe_lock(lock_path)
  local status, raw, stat, read_err = read_lock_snapshot(lock_path)
  if status == "absent" then
    return "absent", nil, nil, false
  end
  if status ~= "ok" then
    return "unknown",
      nil,
      string.format("workspace lockfile cannot be read (%s); opened read-only", tostring(read_err)),
      true
  end

  local existing = decode_lock_payload(raw)
  local state = classify_lock(existing, process.hostname())
  local recent = is_recent_stat(stat)
  if state == "stale" then
    return "stale", existing, nil, recent
  end
  return state, existing, format_reason(state, existing), recent
end

local function is_blocking_state(state)
  return state == "alive" or state == "foreign" or state == "unknown"
end

local function is_reclaimable(state, recent)
  return state == "stale" or (state == "corrupt" and not recent)
end

local function write_payload(fd, encoded)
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

---@param path string
---@param encoded string
---@param label string
---@return "created"|"exists"|"error", string|nil
local function create_exclusive_file(path, encoded, label)
  local fd, open_msg, err_name = uv.fs_open(path, "wx", LOCK_MODE)
  if fd then
    local ok_write, write_err = write_payload(fd, encoded)
    if ok_write then
      return "created", nil
    end
    -- The exclusive create already owns the path, so dropping the partial file is safe.
    unlink_with_retry(path)
    return "error", string.format("failed to create %s: %s", label, tostring(write_err))
  end
  if err_name == "EEXIST" then
    return "exists", nil
  end
  return "error", string.format("failed to create %s: %s", label, tostring(open_msg))
end

local function release_owned_file(path, expected_nonce)
  local on_disk = read_lock_file(path)
  if on_disk and on_disk.nonce == expected_nonce then
    unlink_with_retry(path)
  end
end

local LockHandle = {}
LockHandle.__index = LockHandle

function LockHandle:release()
  if self.released then
    return
  end
  self.released = true
  release_owned_file(self.path, self.payload.nonce)
end

local function new_handle(lock_path, payload)
  return setmetatable({ path = lock_path, payload = payload, released = false }, LockHandle)
end

local function try_open_reclaim_mutex(reclaim_path, lock_path, payload, encoded)
  for attempt = 1, RECLAIM_RETRY_ATTEMPTS do
    local status, err = create_exclusive_file(reclaim_path, encoded, "reclaim lockfile")
    if status == "created" then
      return { acquired = true, nonce = payload.nonce }
    end
    if status == "error" then
      return { acquired = false, result = make_result(nil, nil, err) }
    end

    local lock_state, lock_owner, lock_reason = probe_lock(lock_path)
    if is_blocking_state(lock_state) then
      return { acquired = false, result = make_result(nil, lock_owner, lock_reason) }
    end

    if attempt < RECLAIM_RETRY_ATTEMPTS then
      vim.wait(RECLAIM_RETRY_WAIT_MS)
    end
  end

  local reclaim_owner = read_lock_file(reclaim_path)
  local _, lock_owner = probe_lock(lock_path)
  return {
    acquired = false,
    result = make_result(
      nil,
      reclaim_owner or lock_owner,
      format_reclaim_held_reason(reclaim_path, reclaim_owner)
    ),
  }
end

local function reclaim_and_acquire(lock_path, reclaim_path, payload, encoded, opts)
  local reclaim_payload = current_payload()
  local reclaim_encoded = vim.json.encode(reclaim_payload)
  local mutex = try_open_reclaim_mutex(reclaim_path, lock_path, reclaim_payload, reclaim_encoded)
  if not mutex.acquired then
    return { result = mutex.result }
  end

  local ok, outcome = pcall(function()
    if type(opts.on_reclaim_acquired) == "function" then
      opts.on_reclaim_acquired({
        lock_path = lock_path,
        reclaim_path = reclaim_path,
      })
    end

    local state, owner, reason, recent = probe_lock(lock_path)
    if is_blocking_state(state) then
      return { result = make_result(nil, owner, reason) }
    end
    if state == "corrupt" and recent then
      return { wait_corrupt = true }
    end
    if state ~= "absent" then
      local unlinked, unlink_err, unlink_code = unlink_with_retry(lock_path)
      if not unlinked and unlink_code ~= "ENOENT" then
        return {
          result = make_result(
            nil,
            owner,
            string.format("failed to remove stale lockfile: %s", tostring(unlink_err))
          ),
        }
      end
    end

    local status, err = create_exclusive_file(lock_path, encoded, "lockfile")
    if status == "created" then
      return { result = make_result(new_handle(lock_path, payload), nil, nil) }
    end
    if status == "exists" then
      return {}
    end
    return { result = make_result(nil, nil, err) }
  end)

  release_owned_file(reclaim_path, mutex.nonce)
  if not ok then
    error(outcome, 0)
  end
  return outcome
end

---@param pide_dir string
---@param opts? { on_before_reclaim?: fun(info: table), on_reclaim_acquired?: fun(info: table) }
---@return { handle: table|nil, owner: table|nil, reason: string|nil }
function M.acquire(pide_dir, opts)
  opts = opts or {}
  local lock_path = lock_path_for(pide_dir)
  local reclaim_path = reclaim_path_for(pide_dir)
  local payload = current_payload()
  local encoded = vim.json.encode(payload)

  vim.fn.mkdir(pide_dir, "p")

  for _ = 1, MAX_ACQUIRE_ATTEMPTS do
    local status, err = create_exclusive_file(lock_path, encoded, "lockfile")
    if status == "created" then
      return make_result(new_handle(lock_path, payload), nil, nil)
    end
    if status == "error" then
      return make_result(nil, nil, err)
    end

    local state, owner, reason, recent = probe_lock(lock_path)
    if is_blocking_state(state) then
      return make_result(nil, owner, reason)
    end
    if is_reclaimable(state, recent) then
      if type(opts.on_before_reclaim) == "function" then
        opts.on_before_reclaim({
          lock_path = lock_path,
          reclaim_path = reclaim_path,
          state = state,
          owner = owner,
        })
      end
      local outcome = reclaim_and_acquire(lock_path, reclaim_path, payload, encoded, opts)
      if outcome.result then
        return outcome.result
      end
      if outcome.wait_corrupt then
        vim.wait(CORRUPT_LOCK_RETRY_WAIT_MS)
      end
    elseif state == "corrupt" then
      vim.wait(CORRUPT_LOCK_RETRY_WAIT_MS)
    end
  end

  return make_result(nil, nil, "lock contention")
end

return M
