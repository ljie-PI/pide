--- Atomic `.pide/` workspace persistence and single-writer lockfile management (ADR-0002).
local M = {}

local uv = vim.uv

local SUBDIRS = { "artifacts", "plans", "sessions" }
local EXCLUDE_ENTRY = ".pide/"

local active_stores = {}
local tmp_seq = 0
local leave_autocmd_id = nil

local function notify_warn(msg)
  vim.notify(msg, vim.log.levels.WARN, { title = "pide.nvim" })
end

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

  local fd, open_err = uv.fs_open(tmp_path, "w", 384)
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
    start_time = info.start_time or "",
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

---@param lock_data table|nil
---@return "stale"|"alive"|"foreign"|"corrupt"
local function classify_lock(lock_data, current_host)
  if
    type(lock_data) ~= "table"
    or type(lock_data.pid) ~= "number"
    or type(lock_data.host) ~= "string"
    or type(lock_data.nonce) ~= "string"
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

  if type(lock_data.pgid) == "number" and proc.pgid ~= lock_data.pgid then
    return "stale"
  end

  if
    type(lock_data.start_time) == "string"
    and lock_data.start_time ~= ""
    and proc.start_time ~= lock_data.start_time
  then
    return "stale"
  end

  return "alive"
end

local function try_create_lock_file(lock_path, payload)
  local encoded = vim.json.encode(payload)
  local staging = string.format("%s.stage.%s", lock_path, payload.nonce)
  local fd, open_err = uv.fs_open(staging, "w", 384)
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

local function acquire_lock(lock_path)
  local payload = current_lock_payload()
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
    local reason = state == "alive"
        and string.format("workspace locked by active pid %d", existing.pid)
      or state == "foreign" and string.format("workspace locked by host %s", existing.host)
      or "workspace lockfile is corrupt or unreadable"
    return false, existing, reason
  end

  -- Re-check nonce before removing stale lock to avoid racing another instance's new lock.
  local stale_tmp = string.format("%s.reclaim.%s", lock_path, payload.nonce)
  local moved = uv.fs_rename(lock_path, stale_tmp)
  if moved then
    local moved_data = read_lock_file(stale_tmp)
    if moved_data and existing and moved_data.nonce ~= existing.nonce then
      -- Another instance replaced the lock right before rename; restore best-effort and back off.
      uv.fs_rename(stale_tmp, lock_path)
      return false, moved_data, "workspace lock reclaimed by another instance"
    end
    uv.fs_unlink(stale_tmp)
  end

  local retry_ok, retry_err = try_create_lock_file(lock_path, payload)
  if retry_ok then
    return true, payload, nil
  end

  return false,
    read_lock_file(lock_path),
    string.format("lock contention (%s)", tostring(retry_err))
end

local function sweep_tmp_files(pide_dir)
  local handle = uv.fs_scandir(pide_dir)
  if not handle then
    return
  end
  while true do
    local name, kind = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if kind == "file" and name:find("%.tmp%.") then
      uv.fs_unlink(pide_dir .. "/" .. name)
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
  local res = vim
    .system({ "git", "-C", root, "rev-parse", "--git-path", "info/exclude" }, { text = true })
    :wait()
  if res.code ~= 0 then
    return false, vim.trim(res.stderr or "not a git repository")
  end

  local exclude_rel = vim.trim(res.stdout or "")
  if exclude_rel == "" then
    return false, "empty info/exclude path"
  end

  -- `git rev-parse --git-path` returns a relative path at repo root and absolute in worktrees.
  local exclude_path = vim.startswith(exclude_rel, "/") and exclude_rel
    or (root .. "/" .. exclude_rel)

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

--- Open or initialize a workspace's `.pide/` store with single-writer locking.
---@param root string
---@param opts? { silent?: boolean }
---@return table|nil, string|nil
function M.open(root, opts)
  opts = opts or {}
  local real_root = uv.fs_realpath(root) or root
  local pide_dir = real_root .. "/.pide"

  if active_stores[pide_dir] and not active_stores[pide_dir].closed then
    return active_stores[pide_dir], nil
  end

  vim.fn.mkdir(pide_dir, "p")
  for _, sub in ipairs(SUBDIRS) do
    vim.fn.mkdir(pide_dir .. "/" .. sub, "p")
  end

  M.ensure_git_exclude(real_root)

  local lock_path = pide_dir .. "/lock"
  local locked, payload_or_owner, lock_reason = acquire_lock(lock_path)

  local store = setmetatable({
    root = real_root,
    pide_dir = pide_dir,
    lock_path = lock_path,
    read_only = not locked,
    lock_payload = locked and payload_or_owner or nil,
    lock_owner = (not locked) and payload_or_owner or nil,
    lock_reason = lock_reason,
    closed = false,
  }, Store)

  if locked then
    sweep_tmp_files(pide_dir)
    ensure_leave_autocmd()
  elseif not opts.silent then
    notify_warn(
      string.format("pide.nvim opened %s in read-only mode: %s", real_root, tostring(lock_reason))
    )
  end

  active_stores[pide_dir] = store
  return store, nil
end

--- Test helper for inspecting process classification or clearing in-process handles.
function M._close_all()
  for _, store in pairs(active_stores) do
    store:close()
  end
  active_stores = {}
end

return M
