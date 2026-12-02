--- Mount-table probing for network-filesystem read-only enforcement (ADR-0005).
local fs = require("pide.fs")
local util = require("pide.util")

local M = {}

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

local uv = vim.uv

local function path_within_normalized(real_path, norm_mp)
  if norm_mp == "/" then
    return vim.startswith(real_path, "/")
  end
  return real_path == norm_mp or vim.startswith(real_path, norm_mp .. "/")
end

local function normalize_mountpoint(mp)
  if #mp > 1 and vim.endswith(mp, "/") then
    mp = mp:sub(1, -2)
  end
  -- Avoid calling fs_realpath on arbitrary unrelated mounts (which can stall on dead NFS mounts);
  -- only resolve symlinks (e.g. macOS /var -> /private/var) when lstat reports a link.
  local lst = uv.fs_lstat(mp)
  if lst and lst.type == "link" then
    return uv.fs_realpath(mp) or mp
  end
  return mp
end

local function find_mount_type(real_path, text, parse_line)
  if not text or text == "" then
    return nil
  end
  local best_len = -1
  local best_type = nil
  for line in text:gmatch("[^\r\n]+") do
    local mp, fstype = parse_line(line)
    if mp and fstype then
      local norm_mp = normalize_mountpoint(mp)
      -- >= ensures later overmounts (e.g. nfs mounted over autofs at the same path) win.
      if path_within_normalized(real_path, norm_mp) and #norm_mp >= best_len then
        best_len = #norm_mp
        best_type = fstype
      end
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
    find_mount_type(real_path, fs.read_file("/proc/self/mounts"), parse_proc_mount_line)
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
