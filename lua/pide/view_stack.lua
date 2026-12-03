--- Per-Tabpage special view stack (`push_view`/`pop_view`) preserving exact code/Thread state.
local nav = require("pide.nav")
local tabline = require("pide.tabline")
local util = require("pide.util")
local views = require("pide.views")
local workspace = require("pide.workspace")

local M = {}

local stacks = {}
local discarded_by_tab = {}
local buf_seq = 0
local stack_augroup = nil
local before_switch_unsub = nil
local after_switch_unsub = nil
local in_transition = false

local function is_valid_win_in_tab(win, tab)
  return win ~= nil and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) == tab
end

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

local function capture_win_opts(win)
  return {
    winbar = vim.wo[win].winbar,
    number = vim.wo[win].number,
    relativenumber = vim.wo[win].relativenumber,
    cursorline = vim.wo[win].cursorline,
    wrap = vim.wo[win].wrap,
    foldmethod = vim.wo[win].foldmethod,
    foldenable = vim.wo[win].foldenable,
    winfixbuf = vim.wo[win].winfixbuf,
    winfixheight = vim.wo[win].winfixheight,
    winfixwidth = vim.wo[win].winfixwidth,
  }
end

local function restore_win_opts(win, opts)
  if not opts or not vim.api.nvim_win_is_valid(win) then
    return
  end
  vim.wo[win].winfixbuf = false
  vim.wo[win].winfixheight = opts.winfixheight
  vim.wo[win].winfixwidth = opts.winfixwidth
  vim.wo[win].winbar = opts.winbar
  vim.wo[win].number = opts.number
  vim.wo[win].relativenumber = opts.relativenumber
  vim.wo[win].cursorline = opts.cursorline
  vim.wo[win].wrap = opts.wrap
  vim.wo[win].foldmethod = opts.foldmethod
  vim.wo[win].foldenable = opts.foldenable
  vim.wo[win].winfixbuf = opts.winfixbuf
end

local function teardown_frame(frame, tab, opts)
  opts = opts or {}
  if vim.api.nvim_tabpage_is_valid(tab) and is_valid_win_in_tab(frame.win, tab) then
    if opts.clear_win_opts ~= false then
      util.clear_panel_window_opts(frame.win)
    else
      vim.wo[frame.win].winfixbuf = false
    end
  end
  if type(frame.on_pop) == "function" then
    pcall(frame.on_pop, frame, opts.reason or "pop")
  end
  if opts.delete_buf and frame.buf and vim.api.nvim_buf_is_valid(frame.buf) then
    pcall(vim.api.nvim_buf_delete, frame.buf, { force = true })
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
    is_valid_win_in_tab(pending.win, tab)
    and vim.api.nvim_win_get_buf(pending.win) == pending.buf
  then
    local snap = pending.snapshot
    if snap and snap.kind == "file" and snap.bufnr and vim.api.nvim_buf_is_valid(snap.bufnr) then
      vim.wo[pending.win].winfixbuf = false
      vim.api.nvim_win_set_buf(pending.win, snap.bufnr)
      restore_win_opts(pending.win, snap.win_opts)
      if type(snap.view) == "table" then
        vim.api.nvim_win_call(pending.win, function()
          pcall(vim.fn.winrestview, snap.view)
        end)
      end
    elseif count_non_dock_wins(tab) > 1 then
      pcall(vim.api.nvim_win_close, pending.win, true)
    end
  end

  if pending.buf and vim.api.nvim_buf_is_valid(pending.buf) then
    pcall(vim.api.nvim_buf_delete, pending.buf, { force = true })
  end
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
  if not stack_augroup then
    stack_augroup = vim.api.nvim_create_augroup("PideViewStack", { clear = true })
    vim.api.nvim_create_autocmd("TabClosed", {
      group = stack_augroup,
      callback = function()
        for tab in pairs(stacks) do
          if not vim.api.nvim_tabpage_is_valid(tab) then
            stacks[tab] = nil
          end
        end
        for tab in pairs(discarded_by_tab) do
          if not vim.api.nvim_tabpage_is_valid(tab) then
            discarded_by_tab[tab] = nil
          end
        end
      end,
    })
  end
  if not before_switch_unsub then
    before_switch_unsub = tabline.on_before_switch(function()
      if in_transition then
        return
      end
      discard_tab_stack(vim.api.nvim_get_current_tabpage())
    end)
  end
  if not after_switch_unsub then
    after_switch_unsub = tabline.on_after_switch(function()
      if in_transition then
        return
      end
      cleanup_discarded_frame(vim.api.nvim_get_current_tabpage())
    end)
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
  local buf = vim.api.nvim_create_buf(false, true)
  if opts.name and opts.name ~= "" then
    pcall(vim.api.nvim_buf_set_name, buf, unique_tab_buf_name(opts.name, tab))
  end
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].buflisted = false
  if opts.filetype then
    vim.bo[buf].filetype = opts.filetype
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, opts.lines or { "" })
  vim.bo[buf].modifiable = opts.modifiable == true
  vim.bo[buf].modified = false
  return buf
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
    shelf_open = nav.current_queue_shelf() ~= nil,
  }
  local target_win

  local top = stack[#stack]
  if top and is_valid_win_in_tab(top.win, tab) and vim.api.nvim_buf_is_valid(top.buf) then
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
    target_win = is_valid_win_in_tab(top.win, tab) and top.win or views.acquire_main_window()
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
      snapshot.win_opts = capture_win_opts(target_win)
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

  if snap.shelf_open and not nav.current_queue_shelf() then
    nav.open_queue_shelf()
  elseif not snap.shelf_open and nav.current_queue_shelf() then
    nav.close_queue_shelf(tab)
  end

  -- Always return focus to the restored main window so re-opened docks never steal it.
  if is_valid_win_in_tab(focus_win, tab) then
    vim.api.nvim_set_current_win(focus_win)
  end
end

local function restore_snapshot(frame, tab)
  local snap = frame.snapshot
  local target_win = is_valid_win_in_tab(frame.win, tab) and frame.win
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
      tabline.activate_tab(snap.active_tab_idx, snap.ws_id)
    end
    restore_docks(snap, tab, vim.api.nvim_get_current_win())
    return
  end

  if snap.kind == "file" then
    local focus_win = target_win
    if snap.bufnr and vim.api.nvim_buf_is_valid(snap.bufnr) then
      vim.wo[target_win].winfixbuf = false
      vim.api.nvim_win_set_buf(target_win, snap.bufnr)
      restore_win_opts(target_win, snap.win_opts)
      vim.api.nvim_set_current_win(target_win)
      if type(snap.view) == "table" then
        vim.api.nvim_win_call(target_win, function()
          pcall(vim.fn.winrestview, snap.view)
        end)
      end
    elseif snap.active_tab_idx then
      tabline.activate_tab(snap.active_tab_idx, snap.ws_id)
      focus_win = vim.api.nvim_get_current_win()
    end
    restore_docks(snap, tab, focus_win)
  end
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

  if frame.buf and vim.api.nvim_buf_is_valid(frame.buf) then
    pcall(vim.api.nvim_buf_delete, frame.buf, { force = true })
  end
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
      table.remove(stack, i)
      if #stack == 0 then
        stacks[tab] = nil
      end
      if target_frame.buf and vim.api.nvim_buf_is_valid(target_frame.buf) then
        pcall(vim.api.nvim_buf_delete, target_frame.buf, { force = true })
      end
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
  if before_switch_unsub then
    before_switch_unsub()
    before_switch_unsub = nil
  end
  if after_switch_unsub then
    after_switch_unsub()
    after_switch_unsub = nil
  end
  if stack_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, stack_augroup)
    stack_augroup = nil
  end
  for tab, stack in pairs(stacks) do
    for i = #stack, 1, -1 do
      teardown_frame(stack[i], tab, { clear_win_opts = true, delete_buf = true, reason = "reset" })
    end
  end
  for _, pending in pairs(discarded_by_tab) do
    if pending.buf and vim.api.nvim_buf_is_valid(pending.buf) then
      pcall(vim.api.nvim_buf_delete, pending.buf, { force = true })
    end
  end
  stacks = {}
  discarded_by_tab = {}
  buf_seq = 0
  in_transition = false
end

return M
