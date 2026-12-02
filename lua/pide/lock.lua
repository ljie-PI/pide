--- POSIX single-writer lockfile and network-filesystem detection (ADR-0002, ADR-0005).
local util = require("pide.util")

local M = {}

local uv = vim.uv

local FILE_MODE_PRIVATE = tonumber("600", 8)
local NETWORK_FS_TYPES = {
  nfs = true,
  nfs4 = true,
  cifs = true,
  smb = true,
  smb2 = true,
  smb3 = true,
  smbfs = true,
  sshfs = true,
  ["fuse.sshfs"] = true,
  afpfs = true,
  webdav = true,
  davfs = true,
  ["9p"] = true,
  ceph = true,
  lustre = true,
  glusterfs = true,
  gpfs = true,
  ncpfs = true,
  ocfs2 = true,
  gfs2 = true,
}

local nonce_seq = 0

local function next_nonce()
  nonce_seq = nonce_seq + 1
  return string.format("%d-%d-%d", vim.fn.getpid(), uv.hrtime(), nonce_seq)
end

local function fsync_dir(dir)
  local fd = uv.fs_open(dir, "r", 0)
  if not fd then
    return
  end
  pcall(uv.fs_fsync, fd)
  uv.fs_close(fd)
end

local function detect_fs_from_proc_mounts(real_path)
  local raw = util.read_file("/proc/self/mounts")
  if not raw or raw == "" then
    return nil
  end
  local best_len = -1
  local best_type = nil
  for line in raw:gmatch("[^\r\n]+") do
    local _, mp, fstype = line:match("^(%S+)%s+(%S+)%s+(%S+)")
    if mp and fstype then
      mp = mp:gsub("\\040", " ")
      -- >= ensures later overmounts (e.g. nfs mounted over autofs at the same path) win.
      if util.is_path_within(real_path, mp) and #mp >= best_len then
        best_len = #mp
        best_type = fstype:lower()
      end
    end
  end
  return best_type
end

local function parse_mount_line(line)
  local mp, fstype = line:match("^.+ on (.+) type (%S+) %(")
  if mp and fstype then
    return mp, fstype:lower()
  end
  local mac_mp, opts = line:match("^.+ on (.+) %(([^)]+)%)$")
  if mac_mp and opts then
    local mac_type = vim.trim(opts:match("^([^,%s]+)") or ""):lower()
    if mac_type ~= "" then
      return mac_mp, mac_type
    end
  end
  return nil, nil
end

local function detect_fs_from_mount_cmd(real_path)
  local res = vim.system({ "mount" }, { text = true, env = { LC_ALL = "C" } }):wait()
  if res.code ~= 0 then
    return nil
  end
  local best_len = -1
  local best_type = nil
  for line in (res.stdout or ""):gmatch("[^\r\n]+") do
    local mp, fstype = parse_mount_line(line)
    if mp and fstype and util.is_path_within(real_path, mp) and #mp >= best_len then
      best_len = #mp
      best_type = fstype
    end
  end
  return best_type
end

---@param path string
---@return string|nil
function M.detect_fs_type(path)
  local real_path = util.normalize_path(path)
  return detect_fs_from_proc_mounts(real_path) or detect_fs_from_mount_cmd(real_path)
end

---@param fstype string|nil
---@return boolean
function M.is_network_fs_type(fstype)
  return type(fstype) == "string" and NETWORK_FS_TYPES[fstype:lower()] == true
end

local function read_process_info(pid)
  local res = vim
    .system({ "ps", "-o", "pgid=,stat=,lstart=", "-p", tostring(pid) }, {
      text = true,
      env = { LC_ALL = "C" },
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
  local info = read_process_info(pid) or {}
  return {
    pid = pid,
    pgid = info.pgid or pid,
    start_time = info.start_time or "unknown",
    host = uv.os_gethostname() or "unknown",
    nonce = next_nonce(),
  }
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
  local raw = util.read_file(lock_path)
  if not raw or vim.trim(raw) == "" then
    return nil
  end
  local ok, decoded = pcall(vim.json.decode, raw)
  if not ok or type(decoded) ~= "table" then
    return nil
  end
  return decoded
end

local function try_create_lock_file(lock_path, payload)
  local encoded = vim.json.encode(payload)
  local staging = string.format("%s.stage.%s", lock_path, payload.nonce)
  local fd, open_err = uv.fs_open(staging, "w", FILE_MODE_PRIVATE)
  if not fd then
    return false, open_err
  end
  local ok_w, w_err = uv.fs_write(fd, encoded, 0)
  if ok_w then
    pcall(uv.fs_fsync, fd)
  end
  uv.fs_close(fd)
  if not ok_w then
    uv.fs_unlink(staging)
    return false, w_err
  end

  -- Hard-link guarantees readers never observe a half-written lockfile.
  local ok_link, link_err, link_name = uv.fs_link(staging, lock_path)
  uv.fs_unlink(staging)
  if ok_link then
    fsync_dir(vim.fn.fnamemodify(lock_path, ":h"))
    return true, nil
  end
  return false, link_name or link_err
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
  local state = classify_lock(existing, payload.host)
  if state == "stale" then
    uv.fs_unlink(reclaim_path)
    return try_create_lock_file(reclaim_path, payload)
  end
  return false
end

local function release_lock_if_owned(path, nonce)
  local on_disk = read_lock_file(path)
  if on_disk and on_disk.nonce == nonce then
    uv.fs_unlink(path)
  end
end

local function reclaim_stale_lock(lock_path, expected_nonce, payload)
  local reclaim_guard = lock_path .. ".reclaim"
  local guard_payload = vim.tbl_extend("force", payload, { nonce = next_nonce() })
  if not acquire_reclaim_guard(reclaim_guard, guard_payload) then
    return false, read_lock_file(lock_path), "workspace lock is being reclaimed by another instance"
  end

  local ok_lock, lock_err
  local ok_step = pcall(function()
    local current = read_lock_file(lock_path)
    if
      current
      and current.nonce == expected_nonce
      and classify_lock(current, payload.host) == "stale"
    then
      uv.fs_unlink(lock_path)
      ok_lock, lock_err = try_create_lock_file(lock_path, payload)
    else
      ok_lock = false
      lock_err = "replaced"
    end
  end)
  release_lock_if_owned(reclaim_guard, guard_payload.nonce)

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
  local payload = current_payload()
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
    release_lock_if_owned(lock_path, payload.nonce)
  end
end

return M
