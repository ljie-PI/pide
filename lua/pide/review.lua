--- `:PideReview` uncommitted Diff controller, file navigation, and Comment Dock integration.
local comment_dock = require("pide.comment_dock")
local comment_store = require("pide.comment_store")
local nav = require("pide.nav")
local review_layout = require("pide.review_layout")
local tabline = require("pide.tabline")
local util = require("pide.util")
local view_stack = require("pide.view_stack")
local workspace = require("pide.workspace")

local M = {}

local REVIEW_TAB_ID = "review"

local active_reviews = {}
local saved_diffopt = nil
local resize_augroup = nil
local dock_toggle_unsub = nil

local function is_valid_win_in_tab(win, tab)
  return win ~= nil and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) == tab
end

local function restore_diffopt_if_idle()
  if next(active_reviews) == nil and saved_diffopt ~= nil then
    vim.o.diffopt = saved_diffopt
    saved_diffopt = nil
  end
end

local function find_file_index(files, target_path)
  if type(target_path) ~= "string" or target_path == "" then
    return nil
  end
  for idx, entry in ipairs(files) do
    if entry.path == target_path then
      return idx
    end
  end
  return nil
end

local function bind_readonly_keys(tab)
  return function(buf)
    -- Only read-only Base / deleted scratch buffers bind local keys; editable Modified buffers
    -- stay completely clean so native Vim operators (`c/C/r/s/gd/gt/gq/gw`) are never overridden.
    local map_opts = { buffer = buf, silent = true, nowait = true }
    vim.keymap.set("n", "q", function()
      M.close(tab)
    end, vim.tbl_extend("force", map_opts, { desc = "Close PideReview" }))
    vim.keymap.set("n", "<Tab>", function()
      M.toggle_side(tab)
    end, vim.tbl_extend("force", map_opts, { desc = "Switch Base / Modified side" }))
    vim.keymap.set("n", "]f", function()
      M.next_file(tab)
    end, vim.tbl_extend("force", map_opts, { desc = "Next changed file" }))
    vim.keymap.set("n", "[f", function()
      M.prev_file(tab)
    end, vim.tbl_extend("force", map_opts, { desc = "Previous changed file" }))
  end
end

local function render_review(st, opts)
  opts = opts or {}
  local ws = workspace.get(st.ws_id)
  if not ws then
    return nil, "workspace no longer active"
  end
  return review_layout.apply_layout(st, ws, {
    focus_side = opts.focus_side,
    line = opts.line,
    bind_readonly_keys = bind_readonly_keys(st.tab),
    preserve_panel_focus = opts.preserve_panel_focus,
  }),
    nil
end

local function ensure_hooks()
  if not resize_augroup then
    resize_augroup = vim.api.nvim_create_augroup("PideReview", { clear = true })
    vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
      group = resize_augroup,
      callback = function()
        M.sync_layout(vim.api.nvim_get_current_tabpage())
      end,
    })
    vim.api.nvim_create_autocmd("TabClosed", {
      group = resize_augroup,
      callback = function()
        for tab, st in pairs(active_reviews) do
          if not vim.api.nvim_tabpage_is_valid(tab) then
            active_reviews[tab] = nil
            review_layout.teardown(st)
          end
        end
        restore_diffopt_if_idle()
      end,
    })
  end

  comment_dock.set_review_opener(function(c)
    return M.open_for_comment(c)
  end)

  if not dock_toggle_unsub then
    dock_toggle_unsub = comment_dock.on_toggle(function(ev)
      if ev and ev.tab then
        M.sync_layout(ev.tab, { preserve_panel_focus = ev.open == true })
      end
    end)
  end
end

local function restore_dock_state(tab, want_open)
  local focus_win = vim.api.nvim_get_current_win()
  local cur_dock = comment_dock.current()
  if want_open and not cur_dock then
    comment_dock.open()
    if is_valid_win_in_tab(focus_win, tab) then
      pcall(vim.api.nvim_set_current_win, focus_win)
    end
  elseif not want_open and cur_dock then
    comment_dock.close(tab, { restore_focus = false })
    if is_valid_win_in_tab(focus_win, tab) then
      pcall(vim.api.nvim_set_current_win, focus_win)
    end
  end
end

---@class PideReviewOpenOpts
---@field file? string
---@field side? "base"|"modified"
---@field line? integer
---@field base_ref? string
---@field ws_id? string
---@field silent? boolean

---@param opts? PideReviewOpenOpts
---@return table|nil, string|nil
function M.open(opts)
  opts = opts or {}
  ensure_hooks()

  local ws
  if opts.ws_id then
    ws = workspace.get(opts.ws_id)
    if not ws then
      return nil, "unknown workspace: " .. tostring(opts.ws_id)
    end
    local cur_ws = workspace.current()
    if not cur_ws or cur_ws.id ~= ws.id then
      local switched, switch_err = workspace.switch(ws.id)
      if not switched then
        return nil, switch_err
      end
    end
  else
    ws = workspace.current()
  end
  if not ws then
    if not opts.silent then
      util.notify("No active workspace for :PideReview", vim.log.levels.WARN)
    end
    return nil, "no active workspace"
  end

  local tab = vim.api.nvim_get_current_tabpage()
  local requested_rel = opts.file and comment_store.relative_path(ws.root, opts.file) or nil
  local existing = active_reviews[tab]
  if existing and not is_valid_win_in_tab(existing.primary_win, tab) then
    active_reviews[tab] = nil
    review_layout.teardown(existing)
    restore_diffopt_if_idle()
    existing = nil
  end

  if existing and existing.ws_id == ws.id and view_stack.top(tab) == existing.frame then
    local discovered =
      review_layout.discover_changes(ws, { file = requested_rel, base_ref = existing.base_ref })
    if discovered then
      local prev_path = existing.files[existing.file_idx] and existing.files[existing.file_idx].path
      existing.files = discovered.files
      local target_idx = find_file_index(existing.files, requested_rel)
        or find_file_index(existing.files, prev_path)
        or 1
      if target_idx ~= existing.file_idx then
        review_layout.untag_modified_bufs(existing)
      end
      existing.file_idx = target_idx
    end
    local cur_entry = existing.files[existing.file_idx]
    if cur_entry and opts.base_ref then
      local resolved = comment_store.resolve_base_ref(ws.root, opts.base_ref)
      if resolved then
        existing.file_base_refs[cur_entry.path] = resolved
      end
    end
    local target_side = opts.side or existing.narrow_side or "modified"
    render_review(existing, { focus_side = target_side, line = opts.line })
    tabline.set_active_diff_tab(ws.id, REVIEW_TAB_ID)
    return existing, nil
  end

  local discovered, disc_err = review_layout.discover_changes(ws, { file = requested_rel })
  if not discovered then
    if not opts.silent then
      util.notify("PideReview: " .. tostring(disc_err), vim.log.levels.INFO)
    end
    return nil, disc_err
  end

  if saved_diffopt == nil then
    saved_diffopt = vim.o.diffopt
  end

  local pre_dock_open = comment_dock.current() ~= nil
  local initial_idx = find_file_index(discovered.files, requested_rel) or 1
  local initial_side = opts.side or "modified"

  local st
  local frame = view_stack.push_view({
    kind = "review",
    name = "pide://diff/review",
    winbar = " Review (Diff) ",
    on_pop = function()
      if st then
        if active_reviews[tab] == st then
          active_reviews[tab] = nil
        end
        review_layout.teardown(st)
      end
      restore_diffopt_if_idle()
    end,
    after_pop = function(popped)
      restore_dock_state(tab, pre_dock_open)
      if popped.snapshot and popped.snapshot.active_tab_idx then
        tabline.set_active_index(popped.snapshot.ws_id, popped.snapshot.active_tab_idx)
      end
    end,
  })
  -- Keep placeholder buffer alive while `frame.win` swaps to live Base/Modified diff buffers.
  vim.bo[frame.buf].bufhidden = "hide"

  -- Close Left Nav while in Review so Wide layout strictly obeys max 3 columns; view_stack
  -- already snapshotted `nav_open` and restores it automatically on `pop_view`.
  if nav.current_nav() then
    nav.close_nav(tab)
  end

  st = {
    tab = tab,
    ws_id = ws.id,
    base_ref = discovered.base_ref,
    file_base_refs = {},
    files = discovered.files,
    file_idx = initial_idx,
    narrow_side = initial_side,
    layout = nil,
    primary_win = frame.win,
    base_win = nil,
    mod_win = nil,
    base_buf = nil,
    mod_buf = nil,
    frame = frame,
    pre_dock_open = pre_dock_open,
    base_cache = {},
    tagged_mod_bufs = {},
    scratch_bufs = {},
    in_sync = false,
  }

  local cur_entry = st.files[st.file_idx]
  if cur_entry and opts.base_ref then
    local resolved = comment_store.resolve_base_ref(ws.root, opts.base_ref)
    if resolved then
      st.file_base_refs[cur_entry.path] = resolved
    end
  end

  active_reviews[tab] = st

  tabline.register_diff_tab({
    id = REVIEW_TAB_ID,
    label = "Review (Diff)",
    ws_id = ws.id,
    open = function()
      M.open({ ws_id = ws.id })
    end,
  })
  tabline.set_active_diff_tab(ws.id, REVIEW_TAB_ID)

  render_review(st, { focus_side = initial_side, line = opts.line })
  return st, nil
end

---@param tabpage? integer
---@return table|nil
function M.current(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local st = active_reviews[tab]
  if st and is_valid_win_in_tab(st.primary_win, tab) then
    return st
  end
  return nil
end

---@param tabpage? integer
---@return boolean
function M.close(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local st = active_reviews[tab]
  if not st then
    return false
  end
  if view_stack.top(tab) == st.frame then
    view_stack.pop_view(tab)
    return true
  end
  active_reviews[tab] = nil
  review_layout.teardown(st)
  restore_dock_state(tab, st.pre_dock_open)
  restore_diffopt_if_idle()
  return true
end

---@param rel_path string
---@param tabpage? integer
---@return boolean
function M.select_file(rel_path, tabpage)
  local st = M.current(tabpage)
  if not st then
    return false
  end
  local ws = workspace.get(st.ws_id)
  local rel = (ws and comment_store.relative_path(ws.root, rel_path)) or rel_path
  local idx = find_file_index(st.files, rel)
  if not idx then
    return false
  end
  if idx ~= st.file_idx then
    review_layout.untag_modified_bufs(st)
    st.file_idx = idx
  end
  render_review(st, { focus_side = st.narrow_side })
  return true
end

local function step_file(delta, tabpage)
  local st = M.current(tabpage)
  if not st or #st.files == 0 then
    return false
  end
  local next_idx = ((st.file_idx - 1 + delta) % #st.files) + 1
  if next_idx ~= st.file_idx then
    review_layout.untag_modified_bufs(st)
    st.file_idx = next_idx
  end
  render_review(st, { focus_side = st.narrow_side })
  return true
end

---@param tabpage? integer
---@return boolean
function M.next_file(tabpage)
  return step_file(1, tabpage)
end

---@param tabpage? integer
---@return boolean
function M.prev_file(tabpage)
  return step_file(-1, tabpage)
end

---@param side "base"|"modified"
---@param line? integer
---@param tabpage? integer
---@return { win: integer, buf: integer }|nil
function M.focus_side(side, line, tabpage)
  local st = M.current(tabpage)
  if not st then
    return nil
  end
  local target_side = side == "base" and "base" or "modified"
  st.narrow_side = target_side
  local res = render_review(st, { focus_side = target_side, line = line })
  return res
end

---@param tabpage? integer
---@return "base"|"modified"|nil
function M.toggle_side(tabpage)
  local st = M.current(tabpage)
  if not st then
    return nil
  end
  if st.layout == "wide" then
    local cur = vim.api.nvim_get_current_win()
    local next_side = (cur == st.base_win) and "modified" or "base"
    st.narrow_side = next_side
    local target_win = next_side == "base" and st.base_win or st.mod_win
    if is_valid_win_in_tab(target_win, st.tab) then
      vim.api.nvim_set_current_win(target_win)
    end
    return next_side
  end

  local next_side = st.narrow_side == "base" and "modified" or "base"
  st.narrow_side = next_side
  render_review(st, { focus_side = next_side })
  return next_side
end

---@param tabpage? integer
---@param opts? { preserve_panel_focus?: boolean }
function M.sync_layout(tabpage, opts)
  opts = opts or {}
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local st = active_reviews[tab]
  if not st or st.in_sync or not is_valid_win_in_tab(st.primary_win, tab) then
    return
  end
  local want_layout = review_layout.is_narrow(tab) and "narrow" or "wide"
  if want_layout == st.layout then
    local entry = st.files[st.file_idx]
    if entry then
      local base_ref = st.file_base_refs[entry.path] or st.base_ref
      if st.layout == "narrow" and is_valid_win_in_tab(st.primary_win, tab) then
        vim.wo[st.primary_win].winbar = review_layout.format_winbar({
          mode = "narrow",
          side = st.narrow_side,
          file = entry.path,
          idx = st.file_idx,
          total = #st.files,
          base_ref = base_ref,
          width = vim.api.nvim_win_get_width(st.primary_win),
        })
      elseif st.layout == "wide" then
        if is_valid_win_in_tab(st.base_win, tab) then
          vim.wo[st.base_win].winbar = review_layout.format_winbar({
            mode = "wide",
            side = "base",
            file = entry.path,
            idx = st.file_idx,
            total = #st.files,
            base_ref = base_ref,
            width = vim.api.nvim_win_get_width(st.base_win),
          })
        end
        if is_valid_win_in_tab(st.mod_win, tab) then
          vim.wo[st.mod_win].winbar = review_layout.format_winbar({
            mode = "wide",
            side = "modified",
            file = entry.path,
            idx = st.file_idx,
            total = #st.files,
            base_ref = base_ref,
            width = vim.api.nvim_win_get_width(st.mod_win),
          })
        end
      end
    end
    return
  end

  local cur_win = vim.api.nvim_get_current_win()
  local focus_side = st.narrow_side
  if st.layout == "wide" then
    if cur_win == st.base_win then
      focus_side = "base"
    elseif cur_win == st.mod_win then
      focus_side = "modified"
    end
  end
  render_review(st, {
    focus_side = focus_side,
    preserve_panel_focus = opts.preserve_panel_focus == true,
  })
end

---@param c PideComment
---@return { win: integer, buf: integer }|nil, string|nil
function M.open_for_comment(c)
  if type(c) ~= "table" then
    return nil, "invalid comment"
  end

  local cur_review = M.current()
  if c.side ~= "base" and not cur_review then
    return nil, nil
  end

  local line = c.range and c.range.start_line or 1
  local st, err = M.open({
    ws_id = c.workspace_id,
    file = c.file,
    side = c.side,
    line = line,
    base_ref = c.side == "base" and c.base_ref or nil,
    silent = true,
  })
  if not st then
    return nil, err
  end

  local target_win = c.side == "base" and st.base_win or st.mod_win
  local target_buf = c.side == "base" and st.base_buf or st.mod_buf
  if not is_valid_win_in_tab(target_win, st.tab) or not vim.api.nvim_buf_is_valid(target_buf) then
    return nil, "review target window unavailable"
  end
  return { win = target_win, buf = target_buf }, nil
end

-- Statusline `%@` click handlers receive `(minwid, clicks, button, mods)`; discard them.
function M._toggle_side()
  M.toggle_side()
end

function M._next_file()
  M.next_file()
end

function M._prev_file()
  M.prev_file()
end

function M._close()
  M.close()
end

function M.enable()
  ensure_hooks()
end

function M.reset()
  if dock_toggle_unsub then
    dock_toggle_unsub()
    dock_toggle_unsub = nil
  end
  if resize_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, resize_augroup)
    resize_augroup = nil
  end
  comment_dock.set_review_opener(nil)

  for tab, st in pairs(active_reviews) do
    active_reviews[tab] = nil
    review_layout.teardown(st)
  end
  active_reviews = {}
  review_layout.set_columns_override(nil)
  restore_diffopt_if_idle()
end

return M
