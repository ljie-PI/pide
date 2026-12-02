--- Low-level POSIX filesystem I/O and mount-table network-FS probing (ADR-0002, ADR-0005).
local util = require("pide.util")

local M = {}

local uv = vim.uv

M.FILE_MODE_PRIVATE = tonumber("600", 8)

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

---@param path string
---@return string|nil, string|nil
function M.read_file(path)
  local f, err = io.open(path, "rb")
  if not f then
    return nil, err
  end
  -- Read via stdio rather than stat.size so zero-size virtual files (e.g. /proc/self/mounts) work.
  local data = f:read("*a")
  f:close()
  return data, nil
end

---@param dir string
function M.fsync_dir(dir)
  local fd = uv.fs_open(dir, "r", 0)
  if not fd then
    return
  end
  pcall(uv.fs_fsync, fd)
  uv.fs_close(fd)
end

---@param path string
---@param content string
---@param sync boolean
---@return boolean, string|nil
function M.write_staged_file(path, content, sync)
  local fd, open_err = uv.fs_open(path, "w", M.FILE_MODE_PRIVATE)
  if not fd then
    return false, open_err
  end

  local ok_write, write_err = uv.fs_write(fd, content, 0)
  if not ok_write then
    uv.fs_close(fd)
    uv.fs_unlink(path)
    return false, write_err
  end

  if sync then
    local ok_sync, sync_err = uv.fs_fsync(fd)
    if not ok_sync then
      uv.fs_close(fd)
      uv.fs_unlink(path)
      return false, sync_err
    end
  end

  uv.fs_close(fd)
  return true, nil
end

local function find_mount_type(real_path, text, parse_line)
  if not text or text == "" then
    return nil
  end
  local best_len = -1
  local best_type = nil
  for line in text:gmatch("[^\r\n]+") do
    local mp, fstype = parse_line(line)
    -- >= ensures later overmounts (e.g. nfs mounted over autofs at the same path) win.
    if mp and fstype and util.is_path_within(real_path, mp) and #mp >= best_len then
      best_len = #mp
      best_type = fstype
    end
  end
  return best_type
end

local function parse_proc_mount_line(line)
  local _, mp, fstype = line:match("^(%S+)%s+(%S+)%s+(%S+)")
  if not mp or not fstype then
    return nil, nil
  end
  return mp:gsub("\\040", " "), fstype:lower()
end

local function parse_mount_cmd_line(line)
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

---@param path string
---@return string|nil
function M.detect_type(path)
  local real_path = util.normalize_path(path)
  local from_proc =
    find_mount_type(real_path, M.read_file("/proc/self/mounts"), parse_proc_mount_line)
  if from_proc then
    return from_proc
  end
  local res = vim.system({ "mount" }, { text = true, env = { LC_ALL = "C" } }):wait()
  if res.code ~= 0 then
    return nil
  end
  return find_mount_type(real_path, res.stdout, parse_mount_cmd_line)
end

---@param fstype string|nil
---@return boolean
function M.is_network_type(fstype)
  return type(fstype) == "string" and NETWORK_FS_TYPES[fstype:lower()] == true
end

return M
