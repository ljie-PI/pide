--- Atomic `.pide/` workspace persistence and Git local exclude management (ADR-0002).
local fs = require("pide.fs")
local lock = require("pide.lock")
local util = require("pide.util")

local M = {}

local uv = vim.uv

local SUBDIRS = { "artifacts", "plans", "sessions" }
local EXCLUDE_ENTRY = ".pide/"

local active_stores = {}
local leave_autocmd_id = nil

local function write_file_atomic(target_path, content, sync)
  local dir = vim.fn.fnamemodify(target_path, ":h")
  local tmp_path = string.format("%s.tmp.%s", target_path, util.unique_token())

  local ok_stage, stage_err = fs.write_staged_file(tmp_path, content, sync)
  if not ok_stage then
    return false, stage_err
  end

  local ok_ren, ren_err = uv.fs_rename(tmp_path, target_path)
  if not ok_ren then
    uv.fs_unlink(tmp_path)
    return false, ren_err
  end

  if sync then
    fs.fsync_dir(dir)
  end

  return true, nil
end

local function is_storage_tmp(name)
  return vim.endswith(name, ".tmp") or name:find("%.tmp%.") ~= nil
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
    elseif kind == "file" and is_storage_tmp(name) then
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
    existing = fs.read_file(exclude_path) or ""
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

local function check_writable(store)
  if store.closed then
    return false, "closed"
  end
  if store.read_only then
    return false, "read_only"
  end
  return true, nil
end

local function cancel_pending(store, rel_path)
  local entry = store._pending_writes[rel_path]
  if not entry then
    return nil
  end
  store._pending_writes[rel_path] = nil
  entry.timer:stop()
  entry.timer:close()
  return entry
end

---@param rel_path string
---@param default any
---@return any, string|nil
function Store:read_json(rel_path, default)
  local full_path = self.pide_dir .. "/" .. rel_path
  if vim.fn.filereadable(full_path) == 0 then
    return default, nil
  end
  local raw, read_err = fs.read_file(full_path)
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
  local writable, err = check_writable(self)
  if not writable then
    return false, err
  end
  cancel_pending(self, rel_path)
  local ok_enc, encoded = pcall(vim.json.encode, value)
  if not ok_enc then
    return false, encoded
  end
  local full_path = self.pide_dir .. "/" .. rel_path
  vim.fn.mkdir(vim.fn.fnamemodify(full_path, ":h"), "p")
  local sync = not opts or opts.sync ~= false
  return write_file_atomic(full_path, encoded .. "\n", sync)
end

---@param rel_path string
---@param value any
---@param delay_ms? integer
---@return boolean, string|nil
function Store:write_json_debounced(rel_path, value, delay_ms)
  local writable, err = check_writable(self)
  if not writable then
    return false, err
  end
  local delay = delay_ms or 50
  local entry = self._pending_writes[rel_path]
  if not entry then
    entry = { timer = uv.new_timer(), value = value }
    self._pending_writes[rel_path] = entry
  else
    entry.value = value
    entry.timer:stop()
  end

  entry.timer:start(
    delay,
    0,
    vim.schedule_wrap(function()
      if self._pending_writes[rel_path] ~= entry then
        return
      end
      cancel_pending(self, rel_path)
      if not self.closed and not self.read_only then
        -- Debounced streaming writes omit fsync to avoid ~10ms APFS stalls (ADR-0002).
        self:write_json(rel_path, entry.value, { sync = false })
      end
    end)
  )
  return true, nil
end

---@param fn fun(store: table)
function Store:on_before_close(fn)
  table.insert(self._before_close, fn)
end

function Store:flush()
  if self.closed or self.read_only then
    return
  end
  for _, rel_path in ipairs(vim.tbl_keys(self._pending_writes)) do
    local entry = cancel_pending(self, rel_path)
    if entry then
      self:write_json(rel_path, entry.value, { sync = true })
    end
  end
end

function Store:close()
  if self.closed then
    return
  end
  for _, hook in ipairs(self._before_close) do
    pcall(hook, self)
  end
  self:flush()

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
    _pending_writes = {},
    _before_close = {},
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

local function detect_network_fs_path(real_root, pide_dir)
  local candidates = { real_root }
  if uv.fs_stat(pide_dir) then
    table.insert(candidates, pide_dir)
  end
  local sessions_dir = pide_dir .. "/sessions"
  if uv.fs_stat(sessions_dir) then
    table.insert(candidates, sessions_dir)
  end
  for _, candidate in ipairs(candidates) do
    local fs_type = fs.detect_type(candidate)
    if fs.is_network_type(fs_type) then
      return fs_type, candidate
    end
  end
  return nil, nil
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

  local net_fs, net_path = detect_network_fs_path(real_root, pide_dir)
  if net_fs then
    return open_read_only(
      real_root,
      nil,
      string.format("network filesystem (%s at %s) is unsupported for writes", net_fs, net_path),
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
  local exclude_ok, exclude_err = M.ensure_git_exclude(real_root)
  if
    not exclude_ok
    and not opts.silent
    and util.run_git(real_root, { "rev-parse", "--git-dir" })
  then
    util.notify(
      string.format("failed to add .pide/ to git info/exclude: %s", tostring(exclude_err)),
      vim.log.levels.WARN
    )
  end
  sweep_tmp_files(pide_dir)
  lock.sweep_stale_artifacts(pide_dir)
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
