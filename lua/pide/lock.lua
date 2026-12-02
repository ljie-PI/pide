--- POSIX single-writer lockfile protocol with stale-lock recovery (ADR-0002).
local fs = require("pide.fs")
local util = require("pide.util")

local M = {}

local uv = vim.uv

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

local function read_lock_file(lock_path)
  local raw = fs.read_file(lock_path)
  if not raw or vim.trim(raw) == "" then
    return nil
  end
  local ok, decoded = pcall(vim.json.decode, raw)
  if not ok or type(decoded) ~= "table" then
    return nil
  end
  return decoded
end

local function artifact_path(lock_path, kind, token)
  return string.format("%s.%s.%s", lock_path, kind, token)
end

local function is_transient_artifact_name(name)
  return name == "lock.reclaim"
    or name:match("^lock%.stage%.") ~= nil
    or name:match("^lock%.grave%.") ~= nil
    or name:match("^lock%.reclaim%.stage%.") ~= nil
    or name:match("^lock%.reclaim%.grave%.") ~= nil
end

local function try_create_lock_file(lock_path, payload)
  local encoded = vim.json.encode(payload)
  local staging = artifact_path(lock_path, "stage", payload.nonce)
  local ok_w, w_err = fs.write_staged_file(staging, encoded, true)
  if not ok_w then
    return false, w_err
  end

  -- Hard-link guarantees readers never observe a half-written lockfile.
  local ok_link, link_err, link_name = uv.fs_link(staging, lock_path)
  uv.fs_unlink(staging)
  if ok_link then
    fs.fsync_dir(vim.fn.fnamemodify(lock_path, ":h"))
    return true, nil
  end
  return false, link_name or link_err
end

-- Uses hard-link restore on nonce mismatch so a third process's new lock is never overwritten.
local function remove_matching_lock(path, expected_nonce)
  local graveyard = artifact_path(path, "grave", util.unique_token())
  if not uv.fs_rename(path, graveyard) then
    return false
  end
  local moved = read_lock_file(graveyard)
  if moved and moved.nonce == expected_nonce then
    uv.fs_unlink(graveyard)
    return true
  end
  pcall(uv.fs_link, graveyard, path)
  uv.fs_unlink(graveyard)
  return false
end

local function acquire_reclaim_guard(reclaim_path, payload)
  local ok, err = try_create_lock_file(reclaim_path, payload)
  if ok then
    return true
  end
  if err ~= "EEXIST" then
    return false
  end

  -- Recover if a previous reclaimer died via SIGKILL while holding lock.reclaim.
  local existing = read_lock_file(reclaim_path)
  if classify_lock(existing, payload.host) ~= "stale" then
    return false
  end
  if not remove_matching_lock(reclaim_path, existing.nonce) then
    return false
  end
  return try_create_lock_file(reclaim_path, payload)
end

local function reclaim_stale_lock(lock_path, expected_nonce, payload)
  local reclaim_guard = lock_path .. ".reclaim"
  local guard_payload = vim.tbl_extend("force", payload, { nonce = util.unique_token() })
  if not acquire_reclaim_guard(reclaim_guard, guard_payload) then
    return false, read_lock_file(lock_path), "workspace lock is being reclaimed by another instance"
  end

  local ok_lock, lock_err = false, "replaced"
  local ok_step = pcall(function()
    local current = read_lock_file(lock_path)
    if
      current
      and current.nonce == expected_nonce
      and classify_lock(current, payload.host) == "stale"
      and remove_matching_lock(lock_path, expected_nonce)
    then
      ok_lock, lock_err = try_create_lock_file(lock_path, payload)
    end
  end)
  remove_matching_lock(reclaim_guard, guard_payload.nonce)

  if ok_step and ok_lock then
    return true, payload, nil
  end
  local owner = read_lock_file(lock_path)
  return false, owner, string.format("lock contention (%s)", tostring(lock_err))
end

---@param lock_path string
---@return "absent"|"stale"|"alive"|"foreign"|"corrupt", table|nil, string|nil
function M.probe(lock_path)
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

---@param lock_path string
---@return boolean, table|nil, string|nil
function M.acquire(lock_path)
  local payload, payload_err = current_payload()
  if not payload then
    return false, nil, payload_err
  end
  local ok, err = try_create_lock_file(lock_path, payload)
  if ok then
    return true, payload, nil
  end

  if err ~= "EEXIST" then
    return false, nil, string.format("failed to create lockfile: %s", tostring(err))
  end

  local state, existing, reason = M.probe(lock_path)
  if state ~= "stale" then
    return false, existing, reason
  end

  return reclaim_stale_lock(lock_path, existing.nonce, payload)
end

---@param lock_path string
---@param payload table|nil
function M.release(lock_path, payload)
  if payload and payload.nonce then
    remove_matching_lock(lock_path, payload.nonce)
  end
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
        remove_matching_lock(full, data.nonce)
      end
    end
  end
end

return M
