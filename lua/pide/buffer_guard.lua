--- External-write refresh and dirty `[+]` buffer protection shared across workspaces and review.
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
  local fd = uv.fs_open(path, "r", 0)
  local hash = nil
  if fd then
    local bytes = uv.fs_read(fd, st.size or 0, 0)
    uv.fs_close(fd)
    if bytes then
      hash = vim.fn.sha256(bytes)
    end
  end
  return {
    exists = true,
    sec = st.mtime and st.mtime.sec or 0,
    nsec = st.mtime and st.mtime.nsec or 0,
    size = st.size or 0,
    hash = hash,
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

local function record_buf_snapshot(buf)
  if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then
    return
  end
  if vim.bo[buf].buftype ~= "" then
    return
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" then
    return
  end
  disk_snapshots[buf] = read_disk_snapshot(util.normalize_path(name))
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
      return real_path == root or vim.startswith(real_path, root .. "/")
    end,
      false
  end
  if type(target) == "table" then
    local path_set = {}
    for _, p in ipairs(target) do
      path_set[util.normalize_path(p)] = true
    end
    return function(real_path)
      return path_set[real_path] == true
    end, true
  end
  return function()
    return false
  end, false
end

--- Lazily attach buffer snapshot autocmds so external writes can be detected accurately.
function M.attach()
  if augroup_id then
    return
  end
  augroup_id = vim.api.nvim_create_augroup("PideBufferGuard", { clear = true })
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    record_buf_snapshot(buf)
  end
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

--- Refresh clean buffers changed externally and preserve dirty `[+]` buffers with a warning.
---@param target string|string[] Workspace root path or explicit list of changed file paths
---@param opts? { silent?: boolean }
---@return { refreshed: table[], conflicts: table[] }
function M.refresh_external_changes(target, opts)
  opts = opts or {}
  M.attach()

  local matches_target, is_explicit_paths = build_target_matcher(target)
  local refreshed = {}
  local conflicts = {}

  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) then
      local name = vim.api.nvim_buf_get_name(buf)
      if vim.bo[buf].buftype == "" and name ~= "" then
        local real_path = util.normalize_path(name)
        if matches_target(real_path) then
          local curr = read_disk_snapshot(real_path)
          local prev = disk_snapshots[buf]

          if vim.bo[buf].modified then
            local changed = (prev ~= nil and snapshot_changed(prev, curr))
              or (prev == nil and is_explicit_paths)
            if changed then
              table.insert(conflicts, { buf = buf, path = real_path })
            end
          elseif curr.exists then
            local before_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
            local before_tick = vim.api.nvim_buf_get_changedtick(buf)
            -- Only run checktime on unmodified buffers to avoid interactive W12 prompts.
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

            disk_snapshots[buf] = curr
            if not lines_equal(before_lines, after_lines) then
              table.insert(refreshed, { buf = buf, path = real_path })
            end
          end
        end
      end
    end
  end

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
