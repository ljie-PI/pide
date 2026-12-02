--- Atomic `.pide/` workspace persistence and Git local exclude management (ADR-0002).
local lock = require("pide.lock")
local util = require("pide.util")

local M = {}

local uv = vim.uv

local FILE_MODE_PRIVATE = tonumber("600", 8)
local SUBDIRS = { "artifacts", "plans", "sessions" }
local EXCLUDE_ENTRY = ".pide/"

local active_stores = {}
local tmp_seq = 0
local leave_autocmd_id = nil

local function next_tmp_suffix()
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
  local tmp_path = string.format("%s.tmp.%s", target_path, next_tmp_suffix())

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

local function is_temp_artifact(name)
  return vim.endswith(name, ".tmp")
    or name:find("%.tmp%.") ~= nil
    or vim.startswith(name, "lock.stage.")
    or name == "lock.reclaim"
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
    existing = util.read_file(exclude_path) or ""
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
  local raw, read_err = util.read_file(full_path)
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

  if not self.read_only then
    lock.release(self.lock_path, self.lock_payload)
  end
end

local function make_store(real_root, state)
  local pide_dir = real_root .. "/.pide"
  local store = setmetatable({
    root = real_root,
    pide_dir = pide_dir,
    lock_path = pide_dir .. "/lock",
    read_only = state.read_only,
    lock_payload = state.lock_payload,
    lock_owner = state.lock_owner,
    lock_reason = state.lock_reason,
    closed = false,
  }, Store)
  active_stores[pide_dir] = store
  return store
end

local function open_read_only(real_root, owner, reason, silent)
  if not silent then
    util.notify(
      string.format("pide.nvim opened %s in read-only mode: %s", real_root, tostring(reason)),
      vim.log.levels.WARN
    )
  end
  return make_store(real_root, {
    read_only = true,
    lock_owner = owner,
    lock_reason = reason,
  })
end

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

  local fs_type = lock.detect_fs_type(real_root)
  if lock.is_network_fs_type(fs_type) then
    return open_read_only(
      real_root,
      nil,
      string.format("network filesystem (%s) is unsupported for writes", fs_type),
      opts.silent
    ),
      nil
  end

  -- Probe any existing lock before mutating directories or Git exclude files.
  local probe_state, existing_owner, probe_reason = lock.probe(lock_path)
  if probe_state ~= "absent" and probe_state ~= "stale" then
    return open_read_only(real_root, existing_owner, probe_reason, opts.silent), nil
  end

  vim.fn.mkdir(pide_dir, "p")

  local locked, payload_or_owner, lock_reason = lock.acquire(lock_path)
  if not locked then
    return open_read_only(real_root, payload_or_owner, lock_reason, opts.silent), nil
  end

  for _, sub in ipairs(SUBDIRS) do
    vim.fn.mkdir(pide_dir .. "/" .. sub, "p")
  end
  M.ensure_git_exclude(real_root)
  sweep_tmp_files(pide_dir)
  ensure_leave_autocmd()

  return make_store(real_root, {
    read_only = false,
    lock_payload = payload_or_owner,
  }),
    nil
end

function M.close_all()
  for _, store in pairs(active_stores) do
    store:close()
  end
  active_stores = {}
end

return M
