--- External-write refresh and dirty `[+]` buffer protection shared across workspaces and review.
local fs = require("pide.fs")
local util = require("pide.util")

local M = {}

local uv = vim.uv

local disk_snapshots = {}
local augroup_id = nil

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
      return util.is_path_within(real_path, root)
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

local function refresh_clean_buffer(buf, real_path, curr_snapshot)
  local before_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local before_tick = vim.api.nvim_buf_get_changedtick(buf)
  vim.cmd("silent! checktime " .. buf)
  local after_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local after_tick = vim.api.nvim_buf_get_changedtick(buf)

  -- Fallback when autoread is off or an edit lands inside the same mtime tick.
  if after_tick == before_tick then
    local ok_disk, disk_lines = pcall(vim.fn.readfile, real_path)
    if ok_disk and not lines_equal(before_lines, disk_lines) then
      vim.api.nvim_buf_call(buf, function()
        vim.cmd("silent! edit!")
      end)
      after_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    end
  end

  disk_snapshots[buf] = curr_snapshot
  return not lines_equal(before_lines, after_lines)
end

local function probe_native_disk_change(buf)
  local changed = false
  local grp = vim.api.nvim_create_augroup("PideBufferGuardProbe", { clear = true })
  vim.api.nvim_create_autocmd("FileChangedShell", {
    group = grp,
    buffer = buf,
    callback = function()
      changed = true
      -- Empty fcs_choice suppresses interactive W12 prompts and keeps the dirty buffer intact.
      vim.v.fcs_choice = ""
    end,
  })
  -- Capture output so W13 (BufNewFile created externally) is also detected without stray stderr.
  local ok_exec, exec_res = pcall(vim.api.nvim_exec2, "checktime " .. buf, { output = true })
  vim.api.nvim_del_augroup_by_id(grp)
  if ok_exec and type(exec_res) == "table" and (exec_res.output or ""):find("W13:", 1, true) then
    changed = true
  end
  return changed
end

local function ensure_autocmds()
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

local function snapshot_untracked_clean_buffers()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    -- Skip dirty buffers so pre-attach external edits still trigger FileChangedShell.
    if not disk_snapshots[buf] and vim.api.nvim_buf_is_valid(buf) and not vim.bo[buf].modified then
      record_buf_snapshot(buf)
    end
  end
end

function M.attach()
  ensure_autocmds()
  snapshot_untracked_clean_buffers()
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
          changed = probe_native_disk_change(buf)
        end
        if changed then
          table.insert(conflicts, { buf = buf, path = real_path })
        end
        -- Record observed disk state so unchanged files do not repeat stale warnings.
        disk_snapshots[buf] = curr
      elseif curr.exists and refresh_clean_buffer(buf, real_path, curr) then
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
  disk_snapshots = {}
end

return M
