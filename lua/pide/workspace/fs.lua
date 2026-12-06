--- Low-level file reading and atomic write primitives.
local util = require("pide.util")

local M = {}

local uv = vim.uv
local FILE_MODE_PRIVATE = tonumber("600", 8)

-- Windows can transiently fail a rename onto a target with open handles:
-- EPERM maps to ERROR_ACCESS_DENIED, EBUSY to ERROR_SHARING_VIOLATION /
-- ERROR_LOCK_VIOLATION.
local RETRYABLE_RENAME_ERRORS = { EPERM = true, EBUSY = true }
local RENAME_BACKOFF_MS = { 10, 30, 90 }

---@param path string
---@return string|nil, string|nil
function M.read_file(path)
  local f, err = io.open(path, "rb")
  if not f then
    return nil, err
  end
  local data = f:read("*a")
  f:close()
  return data, nil
end

---@param path string
---@param content string
---@param sync boolean
---@return boolean, string|nil
local function write_staged_file(path, content, sync)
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

---Rename with short backoff retries while the target is held by another
---handle (Windows open-handle semantics); other errors surface immediately.
---@param from string
---@param to string
---@param opts? { rename?: fun(from: string, to: string): boolean|nil, string|nil, string|nil }
---@return boolean|nil, string|nil
local function rename_with_retry(from, to, opts)
  local rename = opts and opts.rename or uv.fs_rename
  local ok, err, err_name = rename(from, to)
  for _, backoff_ms in ipairs(RENAME_BACKOFF_MS) do
    if ok or not RETRYABLE_RENAME_ERRORS[err_name] then
      return ok, err
    end
    vim.wait(backoff_ms)
    ok, err, err_name = rename(from, to)
  end
  return ok, err
end

---@param target_path string
---@param content string
---@param sync boolean
---@param opts? { rename?: fun(from: string, to: string): boolean|nil, string|nil, string|nil }
---@return boolean, string|nil
function M.write_file_atomic(target_path, content, sync, opts)
  local tmp_path = string.format("%s.tmp.%s", target_path, util.unique_token())

  local ok_stage, stage_err = write_staged_file(tmp_path, content, sync)
  if not ok_stage then
    return false, stage_err
  end

  local ok_ren, ren_err = rename_with_retry(tmp_path, target_path, opts)
  if not ok_ren then
    uv.fs_unlink(tmp_path)
    return false, ren_err
  end

  return true, nil
end

return M
