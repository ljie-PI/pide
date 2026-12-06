--- External-write refresh and dirty `[+]` buffer protection shared across workspaces and review.
local util = require("pide.util")

local M = {}

local uv = vim.uv

local new_file_augroup_id = nil
local refresh_emitter = util.new_emitter()

---@param fn fun(target: string|string[], result: { refreshed: table[], conflicts: table[] })
---@return fun() unsubscribe
function M.on_refresh(fn)
  return refresh_emitter.on(fn)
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

local function file_exists(real_path)
  local st = uv.fs_stat(real_path)
  return st ~= nil and st.type == "file"
end

local function build_target_matcher(target)
  if type(target) == "string" then
    local root = util.normalize_path(target)
    return function(real_path)
      return util.is_normalized_path_within(real_path, root)
    end
  end
  if type(target) == "table" then
    local is_win = util.is_windows()
    local path_set = {}
    local function key(p)
      return is_win and p:lower() or p
    end
    for _, p in ipairs(target) do
      path_set[key(util.normalize_path(p))] = true
    end
    return function(real_path)
      return path_set[key(real_path)] == true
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

local function reload_buffer_via_edit(buf)
  vim.api.nvim_buf_call(buf, function()
    vim.cmd("silent! edit!")
  end)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function refresh_clean_buffer(buf)
  local before_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)

  -- BufNewFile triggers a blocking W13 prompt on :checktime; reload directly with :edit! instead.
  if vim.b[buf].pide_unwritten_new then
    local after_lines = reload_buffer_via_edit(buf)
    return not vim.deep_equal(before_lines, after_lines)
  end

  local before_tick = vim.api.nvim_buf_get_changedtick(buf)

  -- Scoped FileChangedShell forces non-interactive reload even when 'autoread' is disabled.
  run_scoped_checktime(buf, function()
    vim.v.fcs_choice = "reload"
  end)

  if vim.api.nvim_buf_get_changedtick(buf) ~= before_tick then
    return true
  end
  local after_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  return not vim.deep_equal(before_lines, after_lines)
end

local function detect_unattached_dirty_conflict(buf, real_path)
  -- BufNewFile triggers a blocking W13 prompt on :checktime; check disk existence directly instead.
  if vim.b[buf].pide_unwritten_new then
    return file_exists(real_path)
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
      if vim.bo[buf].modified then
        if detect_unattached_dirty_conflict(buf, real_path) then
          table.insert(conflicts, { buf = buf, path = real_path })
        end
      elseif file_exists(real_path) and refresh_clean_buffer(buf) then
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

  local result = {
    refreshed = refreshed,
    conflicts = conflicts,
  }
  refresh_emitter.emit(target, result)
  return result
end

local function jump_to_line(win, buf, line)
  if line and line > 0 then
    local max_line = vim.api.nvim_buf_line_count(buf)
    vim.api.nvim_win_set_cursor(win, { math.min(line, max_line), 0 })
  end
end

local function is_panel_win(win)
  return vim.w[win].pide_panel == true or vim.wo[win].winfixbuf
end

local function is_clean_edit_win(win)
  if vim.api.nvim_win_get_config(win).relative ~= "" then
    return false
  end
  local buf = vim.api.nvim_win_get_buf(win)
  return not is_panel_win(win) and vim.bo[buf].buftype == "" and not vim.bo[buf].modified
end

local function find_clean_edit_win(tabpage)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tabpage)) do
    if is_clean_edit_win(win) then
      return win
    end
  end
  return nil
end

local function find_non_panel_win(tabpage)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tabpage)) do
    if vim.api.nvim_win_get_config(win).relative == "" and not is_panel_win(win) then
      return win
    end
  end
  return nil
end

---@param path string
---@param line? integer
---@return { win: integer, buf: integer }|nil, string|nil
function M.open_file_safely(path, line)
  if type(path) ~= "string" or path == "" then
    return nil, "empty file path"
  end
  local real_path = util.normalize_path(path)
  local cur_tab = vim.api.nvim_get_current_tabpage()

  -- Reuse an existing window displaying the target file without reloading unsaved edits.
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(cur_tab)) do
    if vim.api.nvim_win_get_config(win).relative == "" and not is_panel_win(win) then
      local buf = vim.api.nvim_win_get_buf(win)
      local name = vim.api.nvim_buf_get_name(buf)
      if name ~= "" and util.path_eq(util.normalize_path(name), real_path) then
        vim.api.nvim_set_current_win(win)
        jump_to_line(win, buf, line)
        return { win = win, buf = buf }, nil
      end
    end
  end

  local cur_win = vim.api.nvim_get_current_win()
  local created_split = false
  if not is_clean_edit_win(cur_win) then
    local clean_win = find_clean_edit_win(cur_tab)
    if clean_win then
      vim.api.nvim_set_current_win(clean_win)
    else
      -- Split inside the main editing area when possible so side docks stay intact
      -- while never overwriting a [+] dirty buffer or winfixbuf plugin panel.
      local anchor_win = (
        not is_panel_win(cur_win) and vim.api.nvim_win_get_config(cur_win).relative == ""
      )
          and cur_win
        or find_non_panel_win(cur_tab)
      if anchor_win then
        vim.api.nvim_set_current_win(anchor_win)
        vim.cmd("aboveleft split")
      else
        vim.cmd("topleft split")
      end
      created_split = true
    end
  end

  local target_win = vim.api.nvim_get_current_win()
  if created_split then
    util.clear_panel_window_opts(target_win)
  end

  vim.cmd("edit " .. vim.fn.fnameescape(real_path))
  target_win = vim.api.nvim_get_current_win()
  local target_buf = vim.api.nvim_get_current_buf()
  jump_to_line(target_win, target_buf, line)
  return { win = target_win, buf = target_buf }, nil
end

function M.reset()
  if new_file_augroup_id then
    pcall(vim.api.nvim_del_augroup_by_id, new_file_augroup_id)
    new_file_augroup_id = nil
  end
  refresh_emitter.clear()
end

return M
