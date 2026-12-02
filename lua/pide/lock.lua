--- POSIX single-writer lockfile protocol with race-free stale-lock recovery (ADR-0002).
local fs = require("pide.fs")
local util = require("pide.util")

local M = {}

local uv = vim.uv
local LOCK_FILENAME = "lock"
local MAX_RECLAIM_GENERATIONS = 32

local function lock_path_for(pide_dir)
  return pide_dir .. "/" .. LOCK_FILENAME
end

local function read_process_info(pid)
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

local function current_payload()
  local pid = vim.fn.getpid()
  local info = read_process_info(pid)
  if not info or info.start_time == "" then
    return nil, "unable to inspect current process identity via ps"
  end
  return {
    pid = pid,
    pgid = info.pgid,
    start_time = info.start_time,
    host = uv.os_gethostname() or "unknown",
    nonce = util.unique_token(),
  },
    nil
end

local function is_process_alive(pid)
  local ok, _, err_name = uv.kill(pid, 0)
  if ok then
    return true
  end
  return err_name == "EPERM"
end

local function is_positive_int(n)
  return type(n) == "number" and n > 0 and math.floor(n) == n
end

---@param lock_data table|nil
---@param current_host string
---@return "stale"|"alive"|"foreign"|"corrupt"
local function classify_lock(lock_data, current_host)
  if
    type(lock_data) ~= "table"
    or not is_positive_int(lock_data.pid)
    or not is_positive_int(lock_data.pgid)
    or type(lock_data.start_time) ~= "string"
    or lock_data.start_time == ""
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

  if not is_process_alive(lock_data.pid) then
    return "stale"
  end

  local proc = read_process_info(lock_data.pid)
  if not proc then
    return is_process_alive(lock_data.pid) and "alive" or "stale"
  end

  -- Zombies respond to kill(0) as alive on POSIX (ADR-0002).
  if proc.stat:find("Z", 1, true) then
    return "stale"
  end

  if proc.pgid ~= lock_data.pgid or proc.start_time ~= lock_data.start_time then
    return "stale"
  end

  return "alive"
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

local function try_create_lock_file(target_path, payload)
  local encoded = vim.json.encode(payload)
  local staging = string.format("%s.stage.%s", target_path, payload.nonce)
  local ok_w, w_err = fs.write_staged_file(staging, encoded, true)
  if not ok_w then
    return false, w_err
  end

  -- Hard-link guarantees readers never observe a half-written lockfile.
  local ok_link, link_err, link_name = uv.fs_link(staging, target_path)
  uv.fs_unlink(staging)
  if ok_link then
    fs.fsync_dir(vim.fn.fnamemodify(target_path, ":h"))
    return true, nil
  end
  return false, link_name or link_err
end

-- Uses write-once generational claim files (`lock.reclaim.<stale_nonce>.<gen>`) so a live
-- reclaimer's guard is never renamed or displaced by a racing process.
local function claim_reclaim_slot(pide_dir, stale_nonce, payload)
  local prefix = string.format("%s/%s.reclaim.%s", pide_dir, LOCK_FILENAME, stale_nonce)
  for gen = 1, MAX_RECLAIM_GENERATIONS do
    local slot_path = string.format("%s.%d", prefix, gen)
    local slot_payload = vim.tbl_extend("force", payload, { nonce = util.unique_token() })
    local ok, err = try_create_lock_file(slot_path, slot_payload)
    if ok then
      return slot_path, slot_payload
    end
    if err ~= "EEXIST" then
      return nil, nil
    end

    local existing = read_lock_file(slot_path)
    if classify_lock(existing, payload.host) ~= "stale" then
      return nil, nil
    end
  end
  return nil, nil
end

local function reclaim_stale_lock(pide_dir, expected_nonce, payload)
  local lock_path = lock_path_for(pide_dir)
  local slot_path = claim_reclaim_slot(pide_dir, expected_nonce, payload)
  if not slot_path then
    return false, read_lock_file(lock_path), "workspace lock is being reclaimed by another instance"
  end

  local ok_lock, lock_err = false, "replaced"
  local ok_step = pcall(function()
    local current = read_lock_file(lock_path)
    if
      current
      and current.nonce == expected_nonce
      and classify_lock(current, payload.host) == "stale"
    then
      -- Single winner for expected_nonce: unlink only the proven-stale lock, then atomic link.
      uv.fs_unlink(lock_path)
      ok_lock, lock_err = try_create_lock_file(lock_path, payload)
    end
  end)

  if ok_step and ok_lock then
    uv.fs_unlink(slot_path)
    return true, payload, nil
  end
  local owner = read_lock_file(lock_path)
  return false, owner, string.format("lock contention (%s)", tostring(lock_err))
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

local function is_transient_artifact_name(name)
  return name:match("^" .. LOCK_FILENAME .. "%.stage%.") ~= nil
    or name:match("^" .. LOCK_FILENAME .. "%.reclaim%.") ~= nil
end

---@param pide_dir string
---@return "absent"|"stale"|"alive"|"foreign"|"corrupt", table|nil, string|nil
function M.probe(pide_dir)
  local lock_path = lock_path_for(pide_dir)
  if not uv.fs_stat(lock_path) then
    return "absent", nil, nil
  end
  local existing = read_lock_file(lock_path)
  local host = uv.os_gethostname() or "unknown"
  local state = classify_lock(existing, host)
  if state == "stale" then
    return "stale", existing, nil
  end
  return state, existing, format_reason(state, existing)
end

---@param pide_dir string
---@return { handle: table|nil, owner: table|nil, reason: string|nil }
function M.acquire(pide_dir)
  local lock_path = lock_path_for(pide_dir)
  local payload, payload_err = current_payload()
  if not payload then
    return { handle = nil, owner = nil, reason = payload_err }
  end

  local ok, err = try_create_lock_file(lock_path, payload)
  if ok then
    return {
      handle = setmetatable({ path = lock_path, payload = payload, released = false }, LockHandle),
      owner = nil,
      reason = nil,
    }
  end

  if err ~= "EEXIST" then
    return {
      handle = nil,
      owner = nil,
      reason = string.format("failed to create lockfile: %s", tostring(err)),
    }
  end

  local state, existing, reason = M.probe(pide_dir)
  if state ~= "stale" then
    return { handle = nil, owner = existing, reason = reason }
  end

  local reclaimed, reclaimed_or_owner, reclaim_err =
    reclaim_stale_lock(pide_dir, existing.nonce, payload)
  if reclaimed then
    return {
      handle = setmetatable(
        { path = lock_path, payload = reclaimed_or_owner, released = false },
        LockHandle
      ),
      owner = nil,
      reason = nil,
    }
  end
  return { handle = nil, owner = reclaimed_or_owner, reason = reclaim_err }
end

---@param pide_dir string
function M.sweep_stale_artifacts(pide_dir)
  local host = uv.os_gethostname() or "unknown"
  local handle = uv.fs_scandir(pide_dir)
  if not handle then
    return
  end
  while true do
    local name, kind = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if kind == "file" and is_transient_artifact_name(name) then
      local full = pide_dir .. "/" .. name
      local data = read_lock_file(full)
      -- Never remove a contender's in-flight lock artifact; only sweep provably stale ones.
      if data and classify_lock(data, host) == "stale" then
        uv.fs_unlink(full)
      end
    end
  end
end

return M
