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

local function hostname()
  return uv.os_gethostname() or "unknown"
end

local function make_result(handle, owner, reason)
  return { handle = handle, owner = owner, reason = reason }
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
    host = hostname(),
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

local function inspect_live_process(pid)
  if not is_process_alive(pid) then
    return nil, true
  end
  local proc = read_process_info(pid)
  if not proc then
    return nil, not is_process_alive(pid)
  end
  -- Zombies respond to kill(0) as alive on POSIX (ADR-0002).
  if proc.stat:find("Z", 1, true) then
    return nil, true
  end
  return proc, false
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

  local proc, dead_or_zombie = inspect_live_process(lock_data.pid)
  if dead_or_zombie then
    return "stale"
  end
  if not proc then
    return "alive"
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
  local staging = string.format("%s.stage.%d.%s", target_path, payload.pid, payload.nonce)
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
      return slot_path
    end
    if err ~= "EEXIST" then
      return nil
    end

    local existing = read_lock_file(slot_path)
    if classify_lock(existing, payload.host) ~= "stale" then
      return nil
    end
  end
  return nil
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

local function reclaim_stale_lock(pide_dir, expected_nonce, payload)
  local lock_path = lock_path_for(pide_dir)
  local slot_path = claim_reclaim_slot(pide_dir, expected_nonce, payload)
  if not slot_path then
    return make_result(
      nil,
      read_lock_file(lock_path),
      "workspace lock is being reclaimed by another instance"
    )
  end

  local ok_lock, lock_err = false, "replaced"
  local ok_step, step_err = pcall(function()
    local current = read_lock_file(lock_path)
    if
      current
      and current.nonce == expected_nonce
      and classify_lock(current, payload.host) == "stale"
    then
      -- Exclusively own this stale nonce via slot_path, so unlinking lock_path cannot race.
      uv.fs_unlink(lock_path)
      ok_lock, lock_err = try_create_lock_file(lock_path, payload)
    end
  end)

  if ok_step and ok_lock then
    uv.fs_unlink(slot_path)
    return make_result(new_handle(lock_path, payload), nil, nil)
  end
  -- Leave the write-once slot file in place on failure so no contender can reuse this generation;
  -- sweep_stale_artifacts cleans it once its owner exits.
  local owner = read_lock_file(lock_path)
  local reason = ok_step and tostring(lock_err) or tostring(step_err)
  return make_result(nil, owner, string.format("lock contention (%s)", reason))
end

local function is_transient_artifact_name(name)
  return name:match("^" .. LOCK_FILENAME .. "%.stage%.") ~= nil
    or name:match("^" .. LOCK_FILENAME .. "%.reclaim%.") ~= nil
end

local function probe_lock(lock_path)
  if not uv.fs_stat(lock_path) then
    return "absent", nil, nil
  end
  local existing = read_lock_file(lock_path)
  local state = classify_lock(existing, hostname())
  if state == "stale" then
    return "stale", existing, nil
  end
  return state, existing, format_reason(state, existing)
end

---@param pide_dir string
---@return { handle: table|nil, owner: table|nil, reason: string|nil }
function M.acquire(pide_dir)
  local lock_path = lock_path_for(pide_dir)

  -- Probe before mkdir or staging so a second instance never mutates disk when locked.
  local probe_state, existing_owner, probe_reason = probe_lock(lock_path)
  if probe_state ~= "absent" and probe_state ~= "stale" then
    return make_result(nil, existing_owner, probe_reason)
  end

  local payload, payload_err = current_payload()
  if not payload then
    return make_result(nil, nil, payload_err)
  end

  vim.fn.mkdir(pide_dir, "p")

  if probe_state == "stale" then
    return reclaim_stale_lock(pide_dir, existing_owner.nonce, payload)
  end

  local ok, err = try_create_lock_file(lock_path, payload)
  if ok then
    return make_result(new_handle(lock_path, payload), nil, nil)
  end
  if err ~= "EEXIST" then
    return make_result(nil, nil, string.format("failed to create lockfile: %s", tostring(err)))
  end

  local state, existing, reason = probe_lock(lock_path)
  if state ~= "stale" then
    return make_result(nil, existing, reason)
  end

  return reclaim_stale_lock(pide_dir, existing.nonce, payload)
end

local function is_truncated_dead_stage(name)
  local stage_pid = tonumber(name:match("%.stage%.(%d+)%."))
  if not stage_pid then
    return false
  end
  local _, dead_or_zombie = inspect_live_process(stage_pid)
  return dead_or_zombie
end

---@param pide_dir string
function M.sweep_stale_artifacts(pide_dir)
  local host = hostname()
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
      if
        (data and classify_lock(data, host) == "stale")
        or (not data and is_truncated_dead_stage(name))
      then
        uv.fs_unlink(full)
      end
    end
  end
end

return M
