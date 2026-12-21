--- Per-Tabpage special view stack (`push_view`/`pop_view`) preserving exact code/Thread state.
local nav = require("pide.ui.nav")
local panel = require("pide.ui.panel")
local shelf = require("pide.ui.shelf")
local tab_session = require("pide.ui.tab_session")
local tabline = require("pide.ui.tabline")
local util = require("pide.util")
local views = require("pide.ui.views")
local workspace = require("pide.workspace")

local M = {}

local stacks = {}
local discarded_by_tab = {}
local buf_seq = 0
local listeners_bound = false
local listener_disposables = util.new_disposables()
local in_transition = false

local function with_transition(fn)
  local prev = in_transition
  in_transition = true
  local ok, err = pcall(fn)
  in_transition = prev
  return ok, err
end

local function ensure_stack(tab)
  local st = stacks[tab]
  if not st then
    st = {}
    stacks[tab] = st
  end
  return st
end

local function teardown_frame(frame, tab, opts)
  opts = opts or {}
  if vim.api.nvim_tabpage_is_valid(tab) and util.is_valid_win_in_tab(frame.win, tab) then
    if opts.clear_win_opts ~= false then
      util.clear_panel_window_opts(frame.win)
    else
      vim.wo[frame.win].winfixbuf = false
    end
  end
  if type(frame.on_pop) == "function" then
    pcall(frame.on_pop, frame, opts.reason or "pop")
  end
  if opts.delete_buf then
    util.safe_delete_buf(frame.buf)
  end
end

local function count_non_dock_wins(tab)
  local count = 0
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.api.nvim_win_get_config(win).relative == "" and not vim.w[win].pide_panel then
      count = count + 1
    end
  end
  return count
end

local function cleanup_discarded_frame(tab)
  local pending = discarded_by_tab[tab]
  if not pending then
    return
  end
  discarded_by_tab[tab] = nil
  if not vim.api.nvim_tabpage_is_valid(tab) then
    return
  end
  if not pending.buf or not vim.api.nvim_buf_is_valid(pending.buf) then
    return
  end

  if
    util.is_valid_win_in_tab(pending.win, tab)
    and vim.api.nvim_win_get_buf(pending.win) == pending.buf
  then
    local snap = pending.snapshot
    if snap and snap.kind == "file" and snap.bufnr and vim.api.nvim_buf_is_valid(snap.bufnr) then
      vim.wo[pending.win].winfixbuf = false
      vim.api.nvim_win_set_buf(pending.win, snap.bufnr)
      panel.restore_win_opts(pending.win, snap.win_opts)
      if type(snap.view) == "table" then
        vim.api.nvim_win_call(pending.win, function()
          pcall(vim.fn.winrestview, snap.view)
        end)
      end
    elseif count_non_dock_wins(tab) > 1 then
      pcall(vim.api.nvim_win_close, pending.win, true)
    end
  end

  util.safe_delete_buf(pending.buf)
end

local function discard_tab_stack(tab)
  local stack = stacks[tab]
  if not stack or #stack == 0 then
    return
  end
  stacks[tab] = nil
  local top = stack[#stack]
  local base_snap = stack[1].snapshot
  for i = #stack, 1, -1 do
    -- Top frame's buffer clears on tab switch (or after_switch when an external split wins focus).
    teardown_frame(
      stack[i],
      tab,
      { clear_win_opts = true, delete_buf = i < #stack, reason = "discard" }
    )
  end
  discarded_by_tab[tab] = {
    win = top.win,
    buf = top.buf,
    snapshot = base_snap,
  }
  vim.schedule(function()
    cleanup_discarded_frame(tab)
  end)
end

local function ensure_hooks()
  if not listeners_bound then
    listener_disposables.add({
      tab_session.on_tab_closed(function()
        tab_session.prune_invalid_tabs(stacks)
        tab_session.prune_invalid_tabs(discarded_by_tab)
      end),
      tabline.on_before_switch(function()
        if in_transition then
          return
        end
        discard_tab_stack(vim.api.nvim_get_current_tabpage())
      end),
      tabline.on_after_switch(function()
        if in_transition then
          return
        end
        cleanup_discarded_frame(vim.api.nvim_get_current_tabpage())
      end),
    })
    listeners_bound = true
  end
end

local function unique_tab_buf_name(base_name, tab)
  local candidate = string.format("%s/tab-%d", base_name, tab)
  if vim.fn.bufnr("^" .. vim.fn.escape(candidate, "\\.*[]^$~") .. "$") == -1 then
    return candidate
  end
  repeat
    buf_seq = buf_seq + 1
    candidate = string.format("%s/tab-%d-%d", base_name, tab, buf_seq)
  until vim.fn.bufnr("^" .. vim.fn.escape(candidate, "\\.*[]^$~") .. "$") == -1
  return candidate
end

local function create_scratch_buffer(opts, tab)
  return panel.create_scratch_buf({
    name = opts.name and opts.name ~= "" and unique_tab_buf_name(opts.name, tab) or nil,
    filetype = opts.filetype,
    lines = opts.lines or { "" },
    modifiable = opts.modifiable == true,
    reset_modified = true,
  })
end

local function apply_special_win_opts(win, frame_opts)
  vim.wo[win].winfixbuf = true
  vim.wo[win].winfixheight = false
  vim.wo[win].winfixwidth = false
  vim.wo[win].cursorline = frame_opts.cursorline
  vim.wo[win].number = frame_opts.number
  vim.wo[win].relativenumber = false
  vim.wo[win].wrap = frame_opts.wrap
  vim.wo[win].winbar = frame_opts.winbar
end

---@class PideViewPushOpts
---@field kind? string
---@field name? string
---@field lines? string[]
---@field winbar? string
---@field filetype? string
---@field cursorline? boolean
---@field number? boolean
---@field wrap? boolean
---@field modifiable? boolean
---@field on_suspend? fun(frame: table): any
---@field on_resume? fun(saved: any, win: integer, frame: table)
---@field on_pop? fun(frame: table, reason?: string)
---@field after_pop? fun(frame: table)

---@param opts? PideViewPushOpts
---@return table frame
function M.push_view(opts)
  opts = opts or {}
  ensure_hooks()
  views.close_floating_overlays()

  local tab = vim.api.nvim_get_current_tabpage()
  cleanup_discarded_frame(tab)

  local stack = ensure_stack(tab)
  local ws = workspace.current()
  local ws_id = ws and ws.id or tabline.active_ws_id()
  local active_tab_idx, active_tab_entry = tabline.active_tab(ws_id)

  local snapshot = {
    ws_id = ws_id,
    active_tab_idx = active_tab_idx,
    nav_open = nav.current_nav() ~= nil,
    shelf_open = shelf.current() ~= nil,
    shelf_page = shelf.current_page(),
  }
  local target_win

  local top = stack[#stack]
  if top and util.is_valid_win_in_tab(top.win, tab) and vim.api.nvim_buf_is_valid(top.buf) then
    if type(top.on_suspend) == "function" then
      local ok_s, suspended_state = pcall(top.on_suspend, top)
      top.suspended_state = ok_s and suspended_state or nil
    else
      top.saved_view = vim.api.nvim_win_call(top.win, vim.fn.winsaveview)
    end
    -- Keep buried special-view buffers alive until uncovered again.
    vim.bo[top.buf].bufhidden = "hide"
    snapshot.kind = "stacked"
    snapshot.prev_frame = top
    target_win = util.is_valid_win_in_tab(top.win, tab) and top.win or views.acquire_main_window()
  else
    local tw = views.current_thread_windows()
    local thread_view = views.capture_thread_view_state()
    local is_thread_tab = active_tab_entry ~= nil and active_tab_entry.kind == "thread"
    local thread_id = (tw and tw.thread_id)
      or (is_thread_tab and active_tab_entry.thread_id)
      or (thread_view and views.active_thread_id())
      or nil

    if thread_id then
      snapshot.kind = "thread"
      snapshot.thread_id = thread_id
      snapshot.thread_view = thread_view
      target_win = views.acquire_main_window()
    else
      target_win = views.acquire_main_window()
      snapshot.kind = "file"
      snapshot.win = target_win
      snapshot.bufnr = vim.api.nvim_win_get_buf(target_win)
      snapshot.view = vim.api.nvim_win_call(target_win, vim.fn.winsaveview)
      snapshot.win_opts = panel.capture_win_opts(target_win)
    end
  end

  local buf = create_scratch_buffer(opts, tab)
  if vim.wo[target_win].winfixbuf then
    vim.wo[target_win].winfixbuf = false
  end
  vim.api.nvim_win_set_buf(target_win, buf)

  local frame_win_opts = {
    winbar = opts.winbar or "",
    cursorline = opts.cursorline ~= false,
    number = opts.number == true,
    wrap = opts.wrap == true,
  }
  apply_special_win_opts(target_win, frame_win_opts)
  vim.api.nvim_set_current_win(target_win)

  local frame = {
    kind = opts.kind,
    name = opts.name,
    tabpage = tab,
    win = target_win,
    buf = buf,
    snapshot = snapshot,
    win_opts = frame_win_opts,
    on_suspend = opts.on_suspend,
    on_resume = opts.on_resume,
    on_pop = opts.on_pop,
    after_pop = opts.after_pop,
  }
  table.insert(stack, frame)
  return frame
end

local function restore_docks(snap, tab, focus_win)
  if snap.nav_open and not nav.current_nav() then
    nav.open_nav()
  elseif not snap.nav_open and nav.current_nav() then
    nav.close_nav(tab)
  end

  if snap.shelf_open and not shelf.current() then
    shelf.open({ page = snap.shelf_page })
  elseif not snap.shelf_open and shelf.current() then
    shelf.close(tab)
  elseif snap.shelf_open and snap.shelf_page and shelf.current_page(tab) ~= snap.shelf_page then
    shelf.switch_page(snap.shelf_page, tab)
  end

  -- Always return focus to the restored main window so re-opened docks never steal it.
  if util.is_valid_win_in_tab(focus_win, tab) then
    vim.api.nvim_set_current_win(focus_win)
  end
end

local function switch_off_buf(buf, preferred_win, tab)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local fallback_buf = nil
  local function ensure_fallback()
    if not fallback_buf or not vim.api.nvim_buf_is_valid(fallback_buf) then
      fallback_buf = vim.api.nvim_create_buf(true, false)
    end
    return fallback_buf
  end
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if vim.api.nvim_win_is_valid(win) then
      util.clear_panel_window_opts(win)
      vim.api.nvim_win_set_buf(win, ensure_fallback())
    end
  end
  if
    preferred_win
    and tab
    and util.is_valid_win_in_tab(preferred_win, tab)
    and vim.api.nvim_win_get_buf(preferred_win) == buf
  then
    util.clear_panel_window_opts(preferred_win)
    vim.api.nvim_win_set_buf(preferred_win, ensure_fallback())
  end
end

local function activate_fallback_tab(ws_id, tried_idx)
  if not ws_id then
    return false
  end
  local cur_idx = tabline.active_tab(ws_id)
  if cur_idx and cur_idx ~= tried_idx then
    if tabline.activate_tab(cur_idx, ws_id) ~= nil then
      return true
    end
  end
  local tab_list = tabline.list_tabs(ws_id)
  for idx = 1, #tab_list do
    if idx ~= tried_idx and idx ~= cur_idx then
      if tabline.activate_tab(idx, ws_id) ~= nil then
        return true
      end
    end
  end
  return false
end

local function restore_snapshot(frame, tab)
  local snap = frame.snapshot
  local target_win = util.is_valid_win_in_tab(frame.win, tab) and frame.win
    or views.acquire_main_window()

  if
    snap.kind == "stacked"
    and snap.prev_frame
    and vim.api.nvim_buf_is_valid(snap.prev_frame.buf)
  then
    local prev = snap.prev_frame
    vim.wo[target_win].winfixbuf = false
    vim.api.nvim_win_set_buf(target_win, prev.buf)
    prev.win = target_win
    if type(prev.on_resume) == "function" then
      -- Keep placeholder hidden while `on_resume` re-applies live multi-window view (e.g. Diff).
      vim.bo[prev.buf].bufhidden = "hide"
      restore_docks(snap, tab, target_win)
      local saved = prev.suspended_state
      prev.suspended_state = nil
      pcall(prev.on_resume, saved, target_win, prev)
      return
    end
    vim.bo[prev.buf].bufhidden = "wipe"
    apply_special_win_opts(target_win, prev.win_opts)
    vim.api.nvim_set_current_win(target_win)
    if type(prev.saved_view) == "table" then
      vim.api.nvim_win_call(target_win, function()
        pcall(vim.fn.winrestview, prev.saved_view)
      end)
    end
    restore_docks(snap, tab, target_win)
    return
  end

  if snap.kind == "thread" then
    local tab_list = snap.ws_id and tabline.list_tabs(snap.ws_id) or {}
    local tab_entry = snap.active_tab_idx and tab_list[snap.active_tab_idx] or nil
    local restored = false
    if tab_entry and tab_entry.kind == "thread" and tab_entry.thread_id == snap.thread_id then
      if snap.thread_view then
        tab_entry.view = snap.thread_view
      end
      restored = tabline.activate_tab(snap.active_tab_idx, snap.ws_id) ~= nil
    end
    if not restored and snap.thread_id then
      restored = views.show_thread(snap.thread_id, snap.thread_view) ~= nil
    end
    if not restored and snap.active_tab_idx then
      restored = tabline.activate_tab(snap.active_tab_idx, snap.ws_id) ~= nil
    end
    if not restored then
      restored = activate_fallback_tab(snap.ws_id, snap.active_tab_idx)
    end
    if not restored then
      switch_off_buf(frame.buf, target_win, tab)
      if util.is_valid_win_in_tab(target_win, tab) then
        vim.api.nvim_set_current_win(target_win)
      end
    end
    restore_docks(snap, tab, vim.api.nvim_get_current_win())
    return
  end

  if snap.kind == "file" then
    local focus_win = target_win
    local restored = false
    if snap.bufnr and vim.api.nvim_buf_is_valid(snap.bufnr) then
      vim.wo[target_win].winfixbuf = false
      vim.api.nvim_win_set_buf(target_win, snap.bufnr)
      panel.restore_win_opts(target_win, snap.win_opts)
      vim.api.nvim_set_current_win(target_win)
      if type(snap.view) == "table" then
        vim.api.nvim_win_call(target_win, function()
          pcall(vim.fn.winrestview, snap.view)
        end)
      end
      restored = true
    elseif snap.active_tab_idx then
      restored = tabline.activate_tab(snap.active_tab_idx, snap.ws_id) ~= nil
      focus_win = vim.api.nvim_get_current_win()
    end
    if not restored then
      if activate_fallback_tab(snap.ws_id, snap.active_tab_idx) then
        focus_win = vim.api.nvim_get_current_win()
      else
        switch_off_buf(frame.buf, target_win, tab)
        if util.is_valid_win_in_tab(target_win, tab) then
          vim.api.nvim_set_current_win(target_win)
          focus_win = target_win
        end
      end
    end
    restore_docks(snap, tab, focus_win)
    return
  end

  if not activate_fallback_tab(snap.ws_id, snap.active_tab_idx) then
    switch_off_buf(frame.buf, target_win, tab)
    if util.is_valid_win_in_tab(target_win, tab) then
      vim.api.nvim_set_current_win(target_win)
    end
  end
  restore_docks(snap, tab, vim.api.nvim_get_current_win())
end

---@param tabpage? integer
---@return boolean, string|nil
function M.pop_view(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local stack = stacks[tab]
  if not stack or #stack == 0 then
    return false, "view stack empty"
  end

  local frame = table.remove(stack)
  if #stack == 0 then
    stacks[tab] = nil
  end

  if not vim.api.nvim_tabpage_is_valid(tab) then
    teardown_frame(frame, tab, { clear_win_opts = false, delete_buf = true })
    return true, nil
  end

  local prev_tab = vim.api.nvim_get_current_tabpage()
  local switched_tab = false
  if tab ~= prev_tab then
    local ok_tab, tab_err = pcall(vim.api.nvim_set_current_tabpage, tab)
    if not ok_tab then
      teardown_frame(frame, tab, { clear_win_opts = true, delete_buf = true })
      return false, tostring(tab_err)
    end
    switched_tab = true
  end

  teardown_frame(frame, tab, { clear_win_opts = true, delete_buf = false, reason = "pop" })
  local ok_trans, trans_err = with_transition(function()
    restore_snapshot(frame, tab)
    if type(frame.after_pop) == "function" then
      pcall(frame.after_pop, frame)
    end
    pcall(vim.cmd, "redrawtabline")
  end)

  if switched_tab and vim.api.nvim_tabpage_is_valid(prev_tab) then
    pcall(vim.api.nvim_set_current_tabpage, prev_tab)
  end

  util.safe_delete_buf(frame.buf)
  if not ok_trans then
    return false, tostring(trans_err)
  end
  return true, nil
end

---@param tabpage integer|nil
---@param target_frame table|nil
---@return boolean
function M.drop_frame(tabpage, target_frame)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local stack = stacks[tab]
  if not stack or not target_frame then
    return false
  end
  for i = #stack, 1, -1 do
    if stack[i] == target_frame then
      if i == #stack then
        return M.pop_view(tab)
      end
      table.remove(stack, i)
      local above = stack[i]
      if
        above
        and above.snapshot
        and above.snapshot.kind == "stacked"
        and above.snapshot.prev_frame == target_frame
      then
        above.snapshot = target_frame.snapshot
      end
      if #stack == 0 then
        stacks[tab] = nil
      end
      switch_off_buf(target_frame.buf, nil, tab)
      if type(target_frame.on_pop) == "function" then
        pcall(target_frame.on_pop, target_frame, "drop")
      end
      util.safe_delete_buf(target_frame.buf)
      return true
    end
  end
  return false
end

---@param tabpage? integer
---@return table|nil
function M.top(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local stack = stacks[tab]
  return stack and stack[#stack] or nil
end

---@param tabpage? integer
---@return integer
function M.depth(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local stack = stacks[tab]
  return stack and #stack or 0
end

function M.reset()
  listener_disposables.dispose()
  listeners_bound = false
  for tab, stack in pairs(stacks) do
    for i = #stack, 1, -1 do
      teardown_frame(stack[i], tab, { clear_win_opts = true, delete_buf = true, reason = "reset" })
    end
  end
  for _, pending in pairs(discarded_by_tab) do
    util.safe_delete_buf(pending.buf)
  end
  stacks = {}
  discarded_by_tab = {}
  buf_seq = 0
  in_transition = false
end

return M
