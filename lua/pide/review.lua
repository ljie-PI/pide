--- `:PideReview` uncommitted Diff controller, file navigation, and Comment Dock integration.
local comment_dock = require("pide.comment_dock")
local nav = require("pide.nav")
local review_diff = require("pide.review_diff")
local review_session = require("pide.review_session")
local tab_session = require("pide.tab_session")
local tabline = require("pide.tabline")
local util = require("pide.util")
local view_stack = require("pide.view_stack")
local views = require("pide.views")
local workspace = require("pide.workspace")

local M = {}

local REVIEW_TAB_ID = "review"

local active_reviews = {}
local saved_diffopt = nil
local review_augroup = nil
local tab_closed_unsub = nil
local dock_toggle_unsub = nil
local nav_toggle_unsub = nil
local refresh_unsub = nil

M.NARROW_THRESHOLD = review_session.NARROW_THRESHOLD
M.plan_layout = review_session.plan_layout
M.set_columns_override = review_session.set_columns_override
M.column_count = review_session.column_count
M.format_winbar = review_session.format_winbar
M.get_narrow_diff_extmarks = review_diff.get_narrow_diff_extmarks
M.compute_narrow_markers = review_diff.compute_narrow_markers

local function is_valid_win_in_tab(win, tab)
  return win ~= nil and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) == tab
end

local function has_visible_review()
  for _, session in pairs(active_reviews) do
    if not session:is_suspended() then
      return true
    end
  end
  return false
end

local function restore_diffopt_if_idle()
  if not has_visible_review() and saved_diffopt ~= nil then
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

local function active_session(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local session = active_reviews[tab]
  if session and not session:is_suspended() and session:is_primary_valid() then
    return session
  end
  return nil
end

local function render_review(session, opts)
  opts = opts or {}
  local ws = workspace.get(session:ws_id())
  if not ws then
    return nil, "workspace no longer active"
  end
  return session:render(ws, {
    focus_side = opts.focus_side,
    line = opts.line,
    col = opts.col,
    bind_readonly_keys = bind_readonly_keys(session:tab()),
    preserve_panel_focus = opts.preserve_panel_focus,
    preserve_focus = opts.preserve_focus,
  }),
    nil
end

local function target_overlaps_workspace(target, ws)
  if type(target) == "string" then
    local real_target = util.normalize_path(target)
    return util.is_normalized_path_within(ws.root, real_target)
      or util.is_normalized_path_within(real_target, ws.root)
  end
  if type(target) == "table" then
    for _, path in ipairs(target) do
      if type(path) == "string" and workspace.relative_path(ws.root, path) ~= nil then
        return true
      end
    end
  end
  return false
end

local function refresh_review_files(session, ws, requested_rel)
  local base_ref = session:update_base_ref(workspace.resolve_base_ref(ws.root))
  local prev_path = session:current_file_path()
  local discovered = review_diff.discover_changes(ws, {
    file = requested_rel,
    base_ref = base_ref,
  })
  if not discovered and prev_path then
    discovered = review_diff.discover_changes(ws, {
      file = prev_path,
      base_ref = base_ref,
    })
  end
  if not discovered then
    return false
  end

  session:apply_file_list(discovered.files, requested_rel)
  return true
end

local function handle_external_refresh(target)
  local cur_tab = vim.api.nvim_get_current_tabpage()
  for tab, session in pairs(active_reviews) do
    if
      not session:is_suspended()
      and not session:is_in_sync()
      and vim.api.nvim_tabpage_is_valid(tab)
      and session:is_primary_valid()
    then
      local ws = workspace.get(session:ws_id())
      if ws and target_overlaps_workspace(target, ws) then
        if tab ~= cur_tab then
          -- Defer background-tab review re-render until TabEnter so focus never jumps tabs.
          session:mark_needs_refresh(true)
        elseif refresh_review_files(session, ws, nil) then
          session:mark_needs_refresh(false)
          render_review(session, { focus_side = session:narrow_side(), preserve_focus = true })
        end
      end
    end
  end
end

local function handle_manual_win_close(session, closed_win)
  local tab = session:tab()
  if active_reviews[tab] == session then
    active_reviews[tab] = nil
  end
  view_stack.drop_frame(tab, session:frame())
  session:teardown({ closing_win = closed_win })
  restore_diffopt_if_idle()
  pcall(vim.cmd, "redrawtabline")
end

local function prune_closed_tabs()
  tab_session.prune_invalid_tabs(active_reviews, function(_, session)
    session:teardown()
  end)
  restore_diffopt_if_idle()
end

local function bind_listeners()
  comment_dock.set_review_opener(function(c)
    return M.open_for_comment(c)
  end)

  if tab_closed_unsub then
    tab_closed_unsub()
  end
  tab_closed_unsub = tab_session.on_tab_closed(prune_closed_tabs)

  if dock_toggle_unsub then
    dock_toggle_unsub()
  end
  dock_toggle_unsub = comment_dock.on_toggle(function(ev)
    if ev and ev.tab then
      M.sync_layout(ev.tab, { preserve_panel_focus = ev.open == true })
    end
  end)

  if nav_toggle_unsub then
    nav_toggle_unsub()
  end
  nav_toggle_unsub = nav.on_toggle(function(ev)
    if ev and ev.kind == "nav" and ev.open == true and ev.tab then
      M.sync_layout(ev.tab)
    end
  end)

  if refresh_unsub then
    refresh_unsub()
  end
  refresh_unsub = workspace.on_buffer_refresh(function(target)
    handle_external_refresh(target)
  end)
end

local function ensure_hooks()
  if not review_augroup then
    review_augroup = vim.api.nvim_create_augroup("PideReview", { clear = true })
    vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
      group = review_augroup,
      callback = function()
        M.sync_layout(vim.api.nvim_get_current_tabpage())
      end,
    })
    vim.api.nvim_create_autocmd("WinClosed", {
      group = review_augroup,
      callback = function(ev)
        local closed_win = tonumber(ev.match)
        if not closed_win then
          return
        end
        for _, session in pairs(active_reviews) do
          if
            not session:is_in_sync()
            and not session:is_suspended()
            and session:owns_window(closed_win)
          then
            handle_manual_win_close(session, closed_win)
            return
          end
        end
      end,
    })
    vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
      group = review_augroup,
      callback = function(ev)
        for tab, session in pairs(active_reviews) do
          if
            not session:is_in_sync()
            and not session:is_suspended()
            and session:is_narrow_modified_buf(ev.buf)
            and vim.api.nvim_tabpage_is_valid(tab)
          then
            local ws = workspace.get(session:ws_id())
            if ws then
              session:refresh_narrow_markers(ws)
            end
          end
        end
      end,
    })
    vim.api.nvim_create_autocmd("TabEnter", {
      group = review_augroup,
      callback = function()
        local tab = vim.api.nvim_get_current_tabpage()
        local session = active_reviews[tab]
        if
          session
          and session:needs_refresh()
          and not session:is_suspended()
          and not session:is_in_sync()
          and session:is_primary_valid()
        then
          session:mark_needs_refresh(false)
          local ws = workspace.get(session:ws_id())
          if ws and refresh_review_files(session, ws, nil) then
            render_review(session, { focus_side = session:narrow_side(), preserve_focus = true })
          end
        end
      end,
    })
  end

  if not tab_closed_unsub or not dock_toggle_unsub or not nav_toggle_unsub or not refresh_unsub then
    bind_listeners()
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

local function resolve_target_workspace(opts)
  if opts.ws_id then
    local ws = workspace.get(opts.ws_id)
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
    return ws, nil
  end
  local ws = workspace.current()
  if not ws then
    if not opts.silent then
      util.notify("No active workspace for :PideReview", vim.log.levels.WARN)
    end
    return nil, "no active workspace"
  end
  return ws, nil
end

local function pin_file_base_ref(session, ws, base_ref)
  if base_ref then
    session:pin_current_base_ref(workspace.resolve_base_ref(ws.root, base_ref))
  end
end

local function uncover_suspended_review(tab, existing)
  while
    existing:is_suspended()
    and view_stack.top(tab)
    and view_stack.top(tab) ~= existing:frame()
  do
    view_stack.pop_view(tab)
  end
end

local function suspend_for_stack(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local session = active_reviews[tab]
  if not session or session:is_suspended() then
    return nil
  end
  local saved = session:suspend()
  restore_diffopt_if_idle()
  return saved
end

local function resume_from_stack(session, saved, win)
  local tab = session and session:tab() or nil
  if not session or active_reviews[tab] ~= session then
    return false
  end
  local ws = workspace.get(session:ws_id())
  if not ws or not is_valid_win_in_tab(win, tab) then
    active_reviews[tab] = nil
    session:teardown()
    restore_diffopt_if_idle()
    return false
  end

  session:begin_resume(win, saved and saved.side or nil)
  if saved_diffopt == nil then
    saved_diffopt = vim.o.diffopt
  end

  refresh_review_files(session, ws, saved and saved.file or nil)
  render_review(session, {
    focus_side = session:narrow_side(),
    line = saved and saved.line or nil,
    col = saved and saved.col or nil,
  })
  tabline.set_active_diff_tab(session:ws_id(), REVIEW_TAB_ID)
  return true
end

---@param tabpage? integer
---@return integer
function M.effective_code_width(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  return review_session.effective_code_width(tab, active_reviews[tab])
end

---@class PideReviewOpenOpts
---@field file? string
---@field side? "base"|"modified"
---@field line? integer
---@field base_ref? string
---@field ws_id? string
---@field silent? boolean

---@param opts? PideReviewOpenOpts
---@return PideReviewSnapshot|nil, string|nil
function M.open(opts)
  opts = opts or {}
  ensure_hooks()

  local ws, ws_err = resolve_target_workspace(opts)
  if not ws then
    return nil, ws_err
  end

  local tab = vim.api.nvim_get_current_tabpage()
  local requested_rel = opts.file and workspace.relative_path(ws.root, opts.file) or nil
  local existing = active_reviews[tab]
  if existing and existing:is_suspended() and existing:ws_id() == ws.id then
    uncover_suspended_review(tab, existing)
    existing = active_reviews[tab]
  end
  if existing and not existing:is_primary_valid() then
    active_reviews[tab] = nil
    existing:teardown()
    restore_diffopt_if_idle()
    existing = nil
  end

  if existing and existing:ws_id() == ws.id and view_stack.top(tab) == existing:frame() then
    refresh_review_files(existing, ws, requested_rel)
    pin_file_base_ref(existing, ws, opts.base_ref)
    local target_side = opts.side or existing:narrow_side() or "modified"
    render_review(existing, { focus_side = target_side, line = opts.line })
    tabline.set_active_diff_tab(ws.id, REVIEW_TAB_ID)
    return existing:snapshot(), nil
  end

  local discovered, disc_err = review_diff.discover_changes(ws, { file = requested_rel })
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

  local session
  local frame = view_stack.push_view({
    kind = "review",
    name = "pide://diff/review",
    winbar = " Review (Diff) ",
    on_suspend = function()
      if session then
        return suspend_for_stack(tab)
      end
    end,
    on_resume = function(saved, target_win)
      if session then
        resume_from_stack(session, saved, target_win)
      end
    end,
    on_pop = function()
      if session then
        if active_reviews[tab] == session then
          active_reviews[tab] = nil
        end
        session:teardown()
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

  session = review_session.new({
    tab = tab,
    ws_id = ws.id,
    base_ref = discovered.base_ref,
    files = discovered.files,
    file_idx = initial_idx,
    narrow_side = initial_side,
    primary_win = frame.win,
    frame = frame,
    pre_dock_open = pre_dock_open,
  })

  pin_file_base_ref(session, ws, opts.base_ref)
  active_reviews[tab] = session

  tabline.register_diff_tab({
    id = REVIEW_TAB_ID,
    label = "Review (Diff)",
    ws_id = ws.id,
    open = function()
      M.open({ ws_id = ws.id })
    end,
  })
  tabline.set_active_diff_tab(ws.id, REVIEW_TAB_ID)

  render_review(session, { focus_side = initial_side, line = opts.line })
  return session:snapshot(), nil
end

---@param tabpage? integer
---@return PideReviewSnapshot|nil
function M.current(tabpage)
  local session = active_session(tabpage)
  return session and session:snapshot() or nil
end

---@param tabpage? integer
---@return boolean
function M.close(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local session = active_reviews[tab]
  if not session then
    return false
  end
  views.close_floating_overlays()
  if view_stack.top(tab) == session:frame() then
    view_stack.pop_view(tab)
    return true
  end
  active_reviews[tab] = nil
  view_stack.drop_frame(tab, session:frame())
  session:teardown()
  restore_dock_state(tab, session:pre_dock_open())
  restore_diffopt_if_idle()
  return true
end

---@param rel_path string
---@param tabpage? integer
---@return boolean
function M.select_file(rel_path, tabpage)
  local session = active_session(tabpage)
  if not session then
    return false
  end
  views.close_floating_overlays()
  local ws = workspace.get(session:ws_id())
  local rel = (ws and workspace.relative_path(ws.root, rel_path)) or rel_path
  if not session:select_file(rel) then
    return false
  end
  render_review(session, { focus_side = session:narrow_side() })
  return true
end

local function step_file(delta, tabpage)
  local session = active_session(tabpage)
  if not session or not session:step_file(delta) then
    return false
  end
  views.close_floating_overlays()
  render_review(session, { focus_side = session:narrow_side() })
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
  local session = active_session(tabpage)
  if not session then
    return nil
  end
  views.close_floating_overlays()
  local ws = workspace.get(session:ws_id())
  if not ws then
    return nil
  end
  return session:focus_side(ws, side, line, bind_readonly_keys(session:tab()))
end

---@param tabpage? integer
---@return "base"|"modified"|nil
function M.toggle_side(tabpage)
  local session = active_session(tabpage)
  if not session then
    return nil
  end
  views.close_floating_overlays()
  local ws = workspace.get(session:ws_id())
  if not ws then
    return nil
  end
  return session:toggle_side(ws, bind_readonly_keys(session:tab()))
end

---@param tabpage? integer
---@param opts? { preserve_panel_focus?: boolean }
function M.sync_layout(tabpage, opts)
  opts = opts or {}
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local session = active_reviews[tab]
  if
    not session
    or session:is_in_sync()
    or session:is_suspended()
    or not session:is_primary_valid()
  then
    return
  end
  local ws = workspace.get(session:ws_id())
  if not ws then
    return
  end
  session:sync_layout(ws, {
    bind_readonly_keys = bind_readonly_keys(tab),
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
  local snap, err = M.open({
    ws_id = c.workspace_id,
    file = c.file,
    side = c.side,
    line = line,
    base_ref = c.side == "base" and c.base_ref or nil,
    silent = true,
  })
  if not snap then
    return nil, err
  end

  local target_win = c.side == "base" and snap.base_win or snap.mod_win
  local target_buf = c.side == "base" and snap.base_buf or snap.mod_buf
  if not is_valid_win_in_tab(target_win, snap.tab) or not vim.api.nvim_buf_is_valid(target_buf) then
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
  bind_listeners()
end

function M.reset()
  if tab_closed_unsub then
    tab_closed_unsub()
    tab_closed_unsub = nil
  end
  if dock_toggle_unsub then
    dock_toggle_unsub()
    dock_toggle_unsub = nil
  end
  if nav_toggle_unsub then
    nav_toggle_unsub()
    nav_toggle_unsub = nil
  end
  if refresh_unsub then
    refresh_unsub()
    refresh_unsub = nil
  end
  if review_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, review_augroup)
    review_augroup = nil
  end
  comment_dock.set_review_opener(nil)

  for tab, session in pairs(active_reviews) do
    active_reviews[tab] = nil
    session:teardown()
  end
  active_reviews = {}
  review_session.set_columns_override(nil)
  restore_diffopt_if_idle()
end

return M
