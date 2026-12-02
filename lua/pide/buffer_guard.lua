--- External-write refresh and dirty `[+]` buffer protection shared across workspaces and review.
local fs = require("pide.fs")
local util = require("pide.util")

local M = {}

local uv = vim.uv

local disk_snapshots = {}
local augroup_id = nil
local new_file_augroup_id = nil

local function read_disk_snapshot(path)
  local st = uv.fs_stat(path)
  if not st or st.type ~= "file" then
    return { exists = false }
  end
  local bytes = fs.read_file(path)
  return {
    exists = true,
    sec = st.mtime and st.mtime.sec or 0,
    nsec = st.mtime and st.mtime.nsec or 0,
    size = st.size or 0,
    hash = bytes and vim.fn.sha256(bytes) or nil,
  }
end

local function snapshot_changed(prev, curr)
  if prev.exists ~= curr.exists then
    return true
  end
  if not prev.exists then
    return false
  end
  if prev.hash and curr.hash then
    return prev.hash ~= curr.hash
  end
  return prev.sec ~= curr.sec or prev.nsec ~= curr.nsec or prev.size ~= curr.size
end

local function buffer_file_path(buf)
  if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then
    return nil
  end
  if vim.bo[buf].buftype ~= "" then
    return nil
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" then
    return nil
  end
  return util.normalize_path(name)
end

local function record_buf_snapshot(buf)
  local real_path = buffer_file_path(buf)
  if real_path then
    disk_snapshots[buf] = read_disk_snapshot(real_path)
  end
end

local function lines_equal(a, b)
  if #a ~= #b then
    return false
  end
  for i = 1, #a do
    if a[i] ~= b[i] then
      return false
    end
  end
  return true
end

local function build_target_matcher(target)
  if type(target) == "string" then
    local root = util.normalize_path(target)
    return function(real_path)
      return util.is_normalized_path_within(real_path, root)
    end
  end
  if type(target) == "table" then
    local path_set = {}
    for _, p in ipairs(target) do
      path_set[util.normalize_path(p)] = true
    end
    return function(real_path)
      return path_set[real_path] == true
    end
  end
  return function()
    return false
  end
end

local function run_scoped_checktime(buf, on_changed)
  local grp = vim.api.nvim_create_augroup("PideBufferGuardChecktime", { clear = true })
  vim.api.nvim_create_autocmd("FileChangedShell", {
    group = grp,
    buffer = buf,
    callback = on_changed,
  })
  pcall(vim.cmd, "silent! checktime " .. buf)
  pcall(vim.api.nvim_del_augroup_by_id, grp)
end

local function refresh_clean_buffer(buf, real_path, prev_snapshot, curr_snapshot)
  if prev_snapshot and not snapshot_changed(prev_snapshot, curr_snapshot) then
    return false
  end
  local before_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local after_lines

  -- BufNewFile triggers a blocking W13 prompt on :checktime; reload directly with :edit! instead.
  if vim.b[buf].pide_unwritten_new then
    vim.api.nvim_buf_call(buf, function()
      vim.cmd("silent! edit!")
    end)
    after_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  else
    local before_tick = vim.api.nvim_buf_get_changedtick(buf)

    -- Scoped FileChangedShell forces non-interactive reload even when 'autoread' is disabled.
    run_scoped_checktime(buf, function()
      vim.v.fcs_choice = "reload"
    end)

    after_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local after_tick = vim.api.nvim_buf_get_changedtick(buf)

    -- Fallback when an external write lands inside the same filesystem mtime tick.
    if after_tick == before_tick then
      local ok_disk, disk_lines = pcall(vim.fn.readfile, real_path)
      if ok_disk and not lines_equal(before_lines, disk_lines) then
        vim.api.nvim_buf_call(buf, function()
          vim.cmd("silent! edit!")
        end)
        after_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      end
    end
  end

  disk_snapshots[buf] = curr_snapshot
  return not lines_equal(before_lines, after_lines)
end

local function detect_unattached_dirty_conflict(buf, curr)
  -- BufNewFile triggers a blocking W13 prompt on :checktime; check disk existence directly instead.
  if vim.b[buf].pide_unwritten_new then
    return curr.exists
  end
  local changed = false
  run_scoped_checktime(buf, function()
    changed = true
    vim.v.fcs_choice = ""
  end)
  return changed
end

function M.track_new_files()
  if new_file_augroup_id then
    return
  end
  new_file_augroup_id = vim.api.nvim_create_augroup("PideBufferGuardNewFile", { clear = true })
  vim.api.nvim_create_autocmd("BufNewFile", {
    group = new_file_augroup_id,
    callback = function(ev)
      vim.b[ev.buf].pide_unwritten_new = true
    end,
  })
  vim.api.nvim_create_autocmd({ "BufReadPost", "BufWritePost" }, {
    group = new_file_augroup_id,
    callback = function(ev)
      vim.b[ev.buf].pide_unwritten_new = nil
    end,
  })
end

function M.attach()
  M.track_new_files()
  if augroup_id then
    return
  end
  augroup_id = vim.api.nvim_create_augroup("PideBufferGuard", { clear = true })
  vim.api.nvim_create_autocmd({ "BufReadPost", "BufWritePost", "BufNewFile" }, {
    group = augroup_id,
    callback = function(ev)
      record_buf_snapshot(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = augroup_id,
    callback = function(ev)
      disk_snapshots[ev.buf] = nil
    end,
  })
end

---@param target string|string[]
---@param opts? { silent?: boolean }
---@return { refreshed: table[], conflicts: table[] }
function M.refresh_external_changes(target, opts)
  opts = opts or {}
  local matches_target = build_target_matcher(target)
  local refreshed = {}
  local conflicts = {}

  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local real_path = buffer_file_path(buf)
    if real_path and matches_target(real_path) then
      local curr = read_disk_snapshot(real_path)
      local prev = disk_snapshots[buf]

      if vim.bo[buf].modified then
        local changed
        if prev ~= nil then
          changed = snapshot_changed(prev, curr)
        else
          changed = detect_unattached_dirty_conflict(buf, curr)
        end
        if changed then
          table.insert(conflicts, { buf = buf, path = real_path })
        end
        disk_snapshots[buf] = curr
      elseif curr.exists and refresh_clean_buffer(buf, real_path, prev, curr) then
        table.insert(refreshed, { buf = buf, path = real_path })
      end
    end
  end

  M.attach()

  if #conflicts > 0 and not opts.silent then
    local names = {}
    for _, item in ipairs(conflicts) do
      table.insert(names, vim.fn.fnamemodify(item.path, ":t"))
    end
    util.notify(
      string.format(
        "External change with unsaved [+] edits (%s); kept buffer intact. Diff/save or :e!.",
        table.concat(names, ", ")
      ),
      vim.log.levels.WARN
    )
  end

  return {
    refreshed = refreshed,
    conflicts = conflicts,
  }
end

function M.reset()
  if augroup_id then
    pcall(vim.api.nvim_del_augroup_by_id, augroup_id)
    augroup_id = nil
  end
  if new_file_augroup_id then
    pcall(vim.api.nvim_del_augroup_by_id, new_file_augroup_id)
    new_file_augroup_id = nil
  end
  disk_snapshots = {}
end

return M
