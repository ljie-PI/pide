--- Atomic `.pide/` workspace persistence and Git local exclude management.
local fs = require("pide.workspace.fs")
local lock = require("pide.workspace.lock")
local util = require("pide.util")

local M = {}

local uv = vim.uv

local SUBDIRS = { "artifacts", "plans", "sessions" }
local EXCLUDE_ENTRY = ".pide/"
local SWEEP_RULES = {
  { subdir = nil, target_pattern = "^.+%.json$" },
  { subdir = "artifacts", target_pattern = "^.+%.json$" },
  { subdir = "plans", target_pattern = "^.+%.md$" },
  { subdir = "sessions", target_pattern = "^.+%.jsonl$" },
}

local active_stores = {}
local leave_autocmd_id = nil

local function sweep_dir_tmp_files(dir, target_pattern)
  local handle = uv.fs_scandir(dir)
  if not handle then
    return
  end
  while true do
    local name, kind = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if kind == nil or kind == "file" then
      local target_name, pid = fs.parse_atomic_tmp_name(name)
      if
        target_name
        and pid
        and target_name:match(target_pattern)
        and lock.is_pid_confirmed_dead(pid)
      then
        local full = dir .. "/" .. name
        local lstat = uv.fs_lstat(full)
        if lstat and lstat.type == "file" then
          uv.fs_unlink(full)
        end
      end
    end
  end
end

local function sweep_tmp_files(pide_dir)
  for _, rule in ipairs(SWEEP_RULES) do
    local dir = rule.subdir and (pide_dir .. "/" .. rule.subdir) or pide_dir
    sweep_dir_tmp_files(dir, rule.target_pattern)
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
      -- One unhandled throw in VimLeavePre cancels later handlers and VimLeave.
      pcall(function()
        for _, store in pairs(active_stores) do
          pcall(store.close, store)
        end
      end)
    end,
  })
end

---@param root string
---@param common_dir? string
---@return boolean, string|nil, string|nil
function M.ensure_git_exclude(root, common_dir)
  local exclude_path
  if util.non_empty(common_dir) then
    local resolved_common = util.resolve_path(root, common_dir)
    if resolved_common then
      exclude_path = resolved_common .. "/info/exclude"
    end
  else
    local stdout, err = util.run_git(root, { "rev-parse", "--git-path", "info/exclude" })
    if not stdout then
      return false, err, "not_git"
    end
    exclude_path = util.resolve_path(root, stdout)
  end
  if not exclude_path then
    return false, "empty info/exclude path", "write_failed"
  end

  vim.fn.mkdir(vim.fn.fnamemodify(exclude_path, ":h"), "p")

  local existing = ""
  local stat, stat_err, stat_code = uv.fs_stat(exclude_path)
  if stat then
    if stat.type ~= "file" then
      return false,
        string.format("cannot read %s: not a regular file (%s)", exclude_path, tostring(stat.type)),
        "read_failed"
    end
    local content, read_err = fs.read_file(exclude_path)
    if not content then
      return false, read_err, "read_failed"
    end
    existing = content
    for line in existing:gmatch("[^\r\n]+") do
      local trimmed = vim.trim(line)
      if trimmed == EXCLUDE_ENTRY or trimmed == ".pide" then
        return true, nil, nil
      end
    end
  elseif stat_code ~= "ENOENT" then
    return false, tostring(stat_err), "read_failed"
  elseif uv.fs_lstat(exclude_path) ~= nil then
    return false, string.format("unreadable path %s: broken symlink", exclude_path), "read_failed"
  end

  local prefix = existing
  if prefix ~= "" and not vim.endswith(prefix, "\n") then
    prefix = prefix .. "\n"
  end

  local ok_write, write_err =
    fs.write_file_atomic(exclude_path, prefix .. EXCLUDE_ENTRY .. "\n", true)
  if not ok_write then
    return false, write_err, "write_failed"
  end
  return true, nil, nil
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
  store._write_gen[rel_path] = (store._write_gen[rel_path] or 0) + 1
  if not entry then
    return nil
  end
  store._pending_writes[rel_path] = nil
  pcall(entry.timer.stop, entry.timer)
  if not entry.timer:is_closing() then
    pcall(entry.timer.close, entry.timer)
  end
  return entry
end

---@param full_path string
---@param rel_path string
---@return "missing"|"exists"|"error", string|nil
local function stat_json_path(full_path, rel_path)
  local stat, stat_err, stat_code = uv.fs_stat(full_path)
  if not stat then
    if stat_code == "ENOENT" then
      local lstat = uv.fs_lstat(full_path)
      if not lstat then
        return "missing", nil
      end
      return "error", string.format("unreadable path %s: broken symlink", rel_path)
    end
    return "error", string.format("failed to stat %s: %s", rel_path, tostring(stat_err))
  end
  if stat.type ~= "file" then
    return "error",
      string.format("cannot read %s: not a regular file (%s)", rel_path, tostring(stat.type))
  end
  return "exists", nil
end

---@param full_path string
---@param rel_path string
---@param default any
---@return any, string|nil, "missing"|"ok"|"read_error"|"corrupt"
local function read_json_at(full_path, rel_path, default)
  local state, stat_err = stat_json_path(full_path, rel_path)
  if state == "missing" then
    return default, nil, "missing"
  end
  if state == "error" then
    return nil, stat_err, "read_error"
  end
  local raw, read_err = fs.read_file(full_path)
  if not raw then
    return nil, string.format("failed to read %s: %s", rel_path, tostring(read_err)), "read_error"
  end
  local ok, decoded = pcall(vim.json.decode, raw)
  if not ok then
    return nil, string.format("corrupt json in %s: %s", rel_path, tostring(decoded)), "corrupt"
  end
  return decoded, nil, "ok"
end

---@param rel_path string
---@return "missing"|"exists"|"error", string|nil
function Store:file_status(rel_path)
  return stat_json_path(self.pide_dir .. "/" .. rel_path, rel_path)
end

---@param rel_path string
---@param default any
---@return any, string|nil, "missing"|"ok"|"read_error"|"corrupt"
function Store:read_json(rel_path, default)
  return read_json_at(self.pide_dir .. "/" .. rel_path, rel_path, default)
end

---@param rel_path string
---@param content string
---@param opts? { sync?: boolean }
---@return boolean, string|nil
function Store:write_text(rel_path, content, opts)
  local writable, err = check_writable(self)
  if not writable then
    return false, err
  end
  cancel_pending(self, rel_path)
  local full_path = self.pide_dir .. "/" .. rel_path
  vim.fn.mkdir(vim.fn.fnamemodify(full_path, ":h"), "p")
  local sync = not opts or opts.sync ~= false
  return fs.write_file_atomic(full_path, content, sync)
end

---@param rel_path string
---@param value any
---@param opts? { sync?: boolean }
---@return boolean, string|nil
function Store:write_json(rel_path, value, opts)
  local ok_enc, encoded = pcall(vim.json.encode, value)
  if not ok_enc then
    return false, encoded
  end
  return self:write_text(rel_path, encoded .. "\n", opts)
end

local function report_async_write_error(store, entry, rel_path, write_err)
  if type(entry.on_error) == "function" then
    pcall(entry.on_error, write_err, rel_path)
  else
    util.notify(
      string.format("failed to save %s in %s: %s", rel_path, store.root, tostring(write_err)),
      vim.log.levels.WARN
    )
  end
end

---@param rel_path string
---@param value any
---@param delay_ms? integer
---@param opts? { on_error?: fun(err: string, rel_path: string) }
---@return boolean, string|nil
function Store:write_json_debounced(rel_path, value, delay_ms, opts)
  local writable, err = check_writable(self)
  if not writable then
    return false, err
  end
  local delay = delay_ms or 50
  local on_error = type(opts) == "table" and opts.on_error or nil
  local gen = (self._write_gen[rel_path] or 0) + 1
  self._write_gen[rel_path] = gen
  local entry = self._pending_writes[rel_path]
  if not entry then
    entry = { timer = uv.new_timer(), value = value, on_error = on_error }
    self._pending_writes[rel_path] = entry
  else
    entry.value = value
    entry.on_error = on_error
    entry.timer:stop()
  end

  entry.timer:start(
    delay,
    0,
    vim.schedule_wrap(function()
      if self._pending_writes[rel_path] ~= entry or self._write_gen[rel_path] ~= gen then
        return
      end
      cancel_pending(self, rel_path)
      if self.closed or self.read_only then
        return
      end
      -- Debounced streaming writes omit fsync to avoid ~10ms APFS stalls.
      local ok_write, write_err = self:write_json(rel_path, entry.value, { sync = false })
      if not ok_write then
        report_async_write_error(self, entry, rel_path, write_err)
      end
    end)
  )
  return true, nil
end

---@param rel_path? string
function Store:cancel_pending(rel_path)
  if rel_path ~= nil then
    cancel_pending(self, rel_path)
    return
  end
  for _, path in ipairs(vim.tbl_keys(self._pending_writes)) do
    cancel_pending(self, path)
  end
end

---@param fn fun(store: table)
---@return fun() unsubscribe
function Store:on_before_close(fn)
  local entry = { fn = fn, active = true }
  table.insert(self._before_close, entry)
  return function()
    entry.active = false
    for i = #self._before_close, 1, -1 do
      if self._before_close[i] == entry then
        table.remove(self._before_close, i)
        break
      end
    end
  end
end

---@param rel_path? string
---@return boolean, string|nil
function Store:flush(rel_path)
  if self.closed or self.read_only then
    return false, self.closed and "closed" or "read_only"
  end
  local paths = rel_path ~= nil and { rel_path } or vim.tbl_keys(self._pending_writes)
  local ok_all = true
  local last_err = nil
  for _, path in ipairs(paths) do
    local entry = cancel_pending(self, path)
    if entry then
      local ok_write, write_err = self:write_json(path, entry.value, { sync = true })
      if not ok_write then
        ok_all = false
        last_err = write_err
        report_async_write_error(self, entry, path, write_err)
      end
    end
  end
  return ok_all, last_err
end

function Store:close()
  if self.closed then
    return
  end
  local hooks = {}
  for _, entry in ipairs(self._before_close) do
    if entry.active then
      table.insert(hooks, entry)
    end
  end
  self._before_close = {}
  for _, entry in ipairs(hooks) do
    if entry.active then
      pcall(entry.fn, self)
    end
  end
  pcall(self.flush, self)
  self:cancel_pending()

  self.closed = true
  active_stores[self.pide_dir] = nil

  if self._lock_handle then
    self._lock_handle:release()
    self._lock_handle = nil
  end
end

local function make_store(real_root, state)
  local pide_dir = real_root .. "/.pide"
  local store = setmetatable({
    root = real_root,
    pide_dir = pide_dir,
    read_only = state.read_only,
    lock_owner = state.lock_owner,
    lock_reason = state.lock_reason,
    closed = false,
    _lock_handle = state.lock_handle,
    _pending_writes = {},
    _write_gen = {},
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

---@class PideStorageOpenOpts
---@field silent? boolean
---@field common_dir? string
---@field on_before_reclaim? fun(info: table)
---@field on_reclaim_acquired? fun(info: table)

---@param root string
---@param opts? PideStorageOpenOpts
---@return table
function M.open(root, opts)
  opts = opts or {}
  local real_root = util.normalize_path(root)
  local pide_dir = real_root .. "/.pide"

  if active_stores[pide_dir] and not active_stores[pide_dir].closed then
    return active_stores[pide_dir]
  end

  local acquired = lock.acquire(pide_dir, {
    on_before_reclaim = opts.on_before_reclaim,
    on_reclaim_acquired = opts.on_reclaim_acquired,
  })
  if not acquired.handle then
    return open_read_only(real_root, acquired.owner, acquired.reason, opts.silent)
  end

  for _, sub in ipairs(SUBDIRS) do
    vim.fn.mkdir(pide_dir .. "/" .. sub, "p")
  end
  local exclude_ok, exclude_err, exclude_code = M.ensure_git_exclude(real_root, opts.common_dir)
  if not exclude_ok and exclude_code ~= "not_git" and not opts.silent then
    util.notify(
      string.format("failed to add .pide/ to git info/exclude: %s", tostring(exclude_err)),
      vim.log.levels.WARN
    )
  end
  sweep_tmp_files(pide_dir)
  ensure_leave_autocmd()

  return make_store(real_root, {
    read_only = false,
    lock_handle = acquired.handle,
  })
end

---@param root string
---@param rel_path string
---@param default any
---@return any, string|nil, "missing"|"ok"|"read_error"|"corrupt"
function M.peek_json(root, rel_path, default)
  local full_path = util.normalize_path(root) .. "/.pide/" .. rel_path
  return read_json_at(full_path, rel_path, default)
end

function M.close_all()
  for _, store in pairs(active_stores) do
    store:close()
  end
  active_stores = {}
end

return M
