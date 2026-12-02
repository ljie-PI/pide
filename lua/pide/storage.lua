--- Atomic `.pide/` workspace persistence and single-writer lockfile management (ADR-0002/0005).
local util = require("pide.util")

local M = {}

local uv = vim.uv

local FILE_MODE_PRIVATE = tonumber("600", 8)
local SUBDIRS = { "artifacts", "plans", "sessions" }
local EXCLUDE_ENTRY = ".pide/"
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

local active_stores = {}
local tmp_seq = 0
local leave_autocmd_id = nil

local function next_nonce()
  tmp_seq = tmp_seq + 1
  return string.format("%d-%d-%d", vim.fn.getpid(), uv.hrtime(), tmp_seq)
end

local function fsync_dir(dir)
  local fd = uv.fs_open(dir, "r", 0)
  if not fd then
    return
  end
  pcall(uv.fs_fsync, fd)
  uv.fs_close(fd)
end

local function write_file_atomic(target_path, content, sync)
  local dir = vim.fn.fnamemodify(target_path, ":h")
  local tmp_path = string.format("%s.tmp.%s", target_path, next_nonce())

  local fd, open_err = uv.fs_open(tmp_path, "w", FILE_MODE_PRIVATE)
  if not fd then
    return false, open_err
  end

  local ok_write, write_err = uv.fs_write(fd, content, 0)
  if not ok_write then
    uv.fs_close(fd)
    uv.fs_unlink(tmp_path)
    return false, write_err
  end

  if sync then
    local ok_sync, sync_err = uv.fs_fsync(fd)
    if not ok_sync then
      uv.fs_close(fd)
      uv.fs_unlink(tmp_path)
      return false, sync_err
    end
  end

  uv.fs_close(fd)

  local ok_ren, ren_err = uv.fs_rename(tmp_path, target_path)
  if not ok_ren then
    uv.fs_unlink(tmp_path)
    return false, ren_err
  end

  if sync then
    fsync_dir(dir)
  end

  return true, nil
end

local function read_file(path)
  local fd, open_err = uv.fs_open(path, "r", 0)
  if not fd then
    return nil, open_err
  end
  local stat, stat_err = uv.fs_fstat(fd)
  if not stat then
    uv.fs_close(fd)
    return nil, stat_err
  end
  local data, read_err = uv.fs_read(fd, stat.size, 0)
  uv.fs_close(fd)
  if not data then
    return nil, read_err
  end
  return data, nil
end

local function match_mount_prefix(path, mount_point)
  if mount_point == "/" then
    return true
  end
  return path == mount_point or vim.startswith(path, mount_point .. "/")
end

local function detect_fs_from_proc_mounts(real_path)
  local raw = read_file("/proc/self/mounts")
  if not raw then
    return nil
  end
  local best_len = -1
  local best_type = nil
  for line in raw:gmatch("[^\r\n]+") do
    local _, mp, fstype = line:match("^(%S+)%s+(%S+)%s+(%S+)")
    if mp and fstype then
      mp = mp:gsub("\\040", " ")
      if match_mount_prefix(real_path, mp) and #mp > best_len then
        best_len = #mp
        best_type = fstype:lower()
      end
    end
  end
  return best_type
end

local function detect_fs_from_mount_cmd(real_path)
  local res = vim.system({ "mount" }, { text = true, env = { LC_ALL = "C" } }):wait()
  if res.code ~= 0 then
    return nil
  end
  local best_len = -1
  local best_type = nil
  for line in (res.stdout or ""):gmatch("[^\r\n]+") do
    local mp, opts = line:match("^.+ on (.+) %(([^)]+)%)$")
    if mp and opts then
      local fstype = vim.trim(opts:match("^([^,%s]+)") or ""):lower()
      if fstype ~= "" and match_mount_prefix(real_path, mp) and #mp > best_len then
        best_len = #mp
        best_type = fstype
      end
    end
  end
  return best_type
end

--- Detect the filesystem type backing `path` (used to enforce ADR-0005 network-FS read-only mode).
---@param path string
---@return string|nil
function M.detect_fs_type(path)
  local real_path = util.normalize_path(path)
  return detect_fs_from_proc_mounts(real_path) or detect_fs_from_mount_cmd(real_path)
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

local function current_lock_payload()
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
    -- Process disappeared between kill(0) and ps, or ps failed transiently; re-probe kill(0).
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

local function format_lock_reason(state, lock_data)
  if state == "alive" then
    return string.format("workspace locked by active pid %d", lock_data.pid)
  end
  if state == "foreign" then
    return string.format("workspace locked by host %s", lock_data.host)
  end
  return "workspace lockfile is corrupt or unreadable"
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

local function read_lock_file(lock_path)
  local raw = read_file(lock_path)
  if not raw or vim.trim(raw) == "" then
    return nil
  end
  local ok, decoded = pcall(vim.json.decode, raw)
  if not ok or type(decoded) ~= "table" then
    return nil
  end
  return decoded
end

local function reclaim_stale_lock(lock_path, expected_nonce, payload)
  local reclaim_guard = lock_path .. ".reclaim"
  local guard_fd = uv.fs_open(reclaim_guard, "wx", FILE_MODE_PRIVATE)
  if not guard_fd then
    return false, read_lock_file(lock_path), "workspace lock is being reclaimed by another instance"
  end
  uv.fs_close(guard_fd)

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
  uv.fs_unlink(reclaim_guard)

  if ok_step and ok_lock then
    return true, payload, nil
  end
  local owner = read_lock_file(lock_path)
  return false, owner, string.format("lock contention (%s)", tostring(lock_err))
end

local function acquire_lock(lock_path, payload)
  local ok, err = try_create_lock_file(lock_path, payload)
  if ok then
    return true, payload, nil
  end

  if err ~= "EEXIST" then
    return false, nil, string.format("failed to create lockfile: %s", tostring(err))
  end

  local existing = read_lock_file(lock_path)
  local state = classify_lock(existing, payload.host)
  if state ~= "stale" then
    return false, existing, format_lock_reason(state, existing)
  end

  return reclaim_stale_lock(lock_path, existing.nonce, payload)
end

local function is_temp_artifact(name)
  return vim.endswith(name, ".tmp")
    or name:find("%.tmp%.") ~= nil
    or vim.startswith(name, "lock.stage.")
    or name == "lock.reclaim"
    or vim.startswith(name, "lock.reclaim.")
end

local function sweep_tmp_files(dir)
  local handle = uv.fs_scandir(dir)
  if not handle then
    return
  end
  while true do
    local name, kind = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    local full = dir .. "/" .. name
    if kind == "directory" then
      sweep_tmp_files(full)
    elseif kind == "file" and is_temp_artifact(name) then
      uv.fs_unlink(full)
    end
  end
end

local function ensure_leave_autocmd()
  if leave_autocmd_id then
    return
  end
  local group = vim.api.nvim_create_augroup("PideStorageLeave", { clear = true })
  leave_autocmd_id = vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      -- One unhandled throw in VimLeavePre cancels later handlers and VimLeave (ADR-0002).
      pcall(function()
        for _, store in pairs(active_stores) do
          pcall(store.close, store)
        end
      end)
    end,
  })
end

--- Idempotently add `.pide/` to Git's local `info/exclude` for both main repos and worktrees.
---@param root string
---@return boolean, string|nil
function M.ensure_git_exclude(root)
  local stdout, err = util.run_git(root, { "rev-parse", "--git-path", "info/exclude" })
  if not stdout then
    return false, err
  end

  local exclude_path = util.resolve_path(root, stdout)
  if not exclude_path then
    return false, "empty info/exclude path"
  end

  vim.fn.mkdir(vim.fn.fnamemodify(exclude_path, ":h"), "p")

  local existing = ""
  if vim.fn.filereadable(exclude_path) == 1 then
    existing = read_file(exclude_path) or ""
    for line in existing:gmatch("[^\r\n]+") do
      local trimmed = vim.trim(line)
      if trimmed == EXCLUDE_ENTRY or trimmed == ".pide" then
        return true, nil
      end
    end
  end

  local prefix = existing
  if prefix ~= "" and not vim.endswith(prefix, "\n") then
    prefix = prefix .. "\n"
  end

  return write_file_atomic(exclude_path, prefix .. EXCLUDE_ENTRY .. "\n", true)
end

local Store = {}
Store.__index = Store

---@param rel_path string
---@param default any
---@return any, string|nil
function Store:read_json(rel_path, default)
  local full_path = self.pide_dir .. "/" .. rel_path
  if vim.fn.filereadable(full_path) == 0 then
    return default, nil
  end
  local raw, read_err = read_file(full_path)
  if not raw then
    return nil, read_err
  end
  local ok, decoded = pcall(vim.json.decode, raw)
  if not ok then
    return nil, string.format("corrupt json in %s: %s", rel_path, tostring(decoded))
  end
  return decoded, nil
end

---@param rel_path string
---@param value any
---@param opts? { sync?: boolean }
---@return boolean, string|nil
function Store:write_json(rel_path, value, opts)
  if self.read_only then
    return false, "read_only"
  end
  local ok_enc, encoded = pcall(vim.json.encode, value)
  if not ok_enc then
    return false, encoded
  end
  local full_path = self.pide_dir .. "/" .. rel_path
  vim.fn.mkdir(vim.fn.fnamemodify(full_path, ":h"), "p")
  local sync = not opts or opts.sync ~= false
  return write_file_atomic(full_path, encoded .. "\n", sync)
end

function Store:close()
  if self.closed then
    return
  end
  self.closed = true
  active_stores[self.pide_dir] = nil

  if not self.read_only and self.lock_payload then
    local on_disk = read_lock_file(self.lock_path)
    if on_disk and on_disk.nonce == self.lock_payload.nonce then
      uv.fs_unlink(self.lock_path)
    end
  end
end

local function make_read_only_store(real_root, pide_dir, lock_path, owner, reason, silent)
  local store = setmetatable({
    root = real_root,
    pide_dir = pide_dir,
    lock_path = lock_path,
    read_only = true,
    lock_payload = nil,
    lock_owner = owner,
    lock_reason = reason,
    closed = false,
  }, Store)
  if not silent then
    util.notify(
      string.format("pide.nvim opened %s in read-only mode: %s", real_root, tostring(reason)),
      vim.log.levels.WARN
    )
  end
  active_stores[pide_dir] = store
  return store
end

--- Open or initialize a workspace's `.pide/` store with single-writer locking.
---@param root string
---@param opts? { silent?: boolean }
---@return table|nil, string|nil
function M.open(root, opts)
  opts = opts or {}
  local real_root = util.normalize_path(root)
  local pide_dir = real_root .. "/.pide"
  local lock_path = pide_dir .. "/lock"

  if active_stores[pide_dir] and not active_stores[pide_dir].closed then
    return active_stores[pide_dir], nil
  end

  local fs_type = M.detect_fs_type(real_root)
  if fs_type and NETWORK_FS_TYPES[fs_type] then
    return make_read_only_store(
      real_root,
      pide_dir,
      lock_path,
      nil,
      string.format("network filesystem (%s) is unsupported for writes", fs_type),
      opts.silent
    ),
      nil
  end

  local payload = current_lock_payload()

  -- Probe any existing lock before mutating directories or Git exclude files.
  if uv.fs_stat(lock_path) then
    local existing = read_lock_file(lock_path)
    local existing_state = classify_lock(existing, payload.host)
    if existing_state ~= "stale" then
      return make_read_only_store(
        real_root,
        pide_dir,
        lock_path,
        existing,
        format_lock_reason(existing_state, existing),
        opts.silent
      ),
        nil
    end
  end

  vim.fn.mkdir(pide_dir, "p")

  local locked, payload_or_owner, lock_reason = acquire_lock(lock_path, payload)
  if not locked then
    return make_read_only_store(
      real_root,
      pide_dir,
      lock_path,
      payload_or_owner,
      lock_reason,
      opts.silent
    ),
      nil
  end

  for _, sub in ipairs(SUBDIRS) do
    vim.fn.mkdir(pide_dir .. "/" .. sub, "p")
  end
  M.ensure_git_exclude(real_root)
  sweep_tmp_files(pide_dir)
  ensure_leave_autocmd()

  local store = setmetatable({
    root = real_root,
    pide_dir = pide_dir,
    lock_path = lock_path,
    read_only = false,
    lock_payload = payload_or_owner,
    lock_owner = nil,
    lock_reason = nil,
    closed = false,
  }, Store)
  active_stores[pide_dir] = store
  return store, nil
end

--- Close and release all stores currently held by this Neovim process.
function M.close_all()
  for _, store in pairs(active_stores) do
    store:close()
  end
  active_stores = {}
end

return M
