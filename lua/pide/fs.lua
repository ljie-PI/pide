--- Low-level POSIX file reading and atomic write primitives (ADR-0002).
local util = require("pide.util")

local M = {}

local uv = vim.uv
local FILE_MODE_PRIVATE = tonumber("600", 8)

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
  local fd, open_err = uv.fs_open(path, "w", FILE_MODE_PRIVATE)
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

---@param target_path string
---@param content string
---@param sync boolean
---@return boolean, string|nil
function M.write_file_atomic(target_path, content, sync)
  local dir = vim.fn.fnamemodify(target_path, ":h")
  local tmp_path = string.format("%s.tmp.%s", target_path, util.unique_token())

  local ok_stage, stage_err = M.write_staged_file(tmp_path, content, sync)
  if not ok_stage then
    return false, stage_err
  end

  local ok_ren, ren_err = uv.fs_rename(tmp_path, target_path)
  if not ok_ren then
    uv.fs_unlink(tmp_path)
    return false, ren_err
  end

  if sync then
    M.fsync_dir(dir)
  end

  return true, nil
end

return M
