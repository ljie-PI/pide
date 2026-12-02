--- Per-Tabpage special view stack (`push_view`/`pop_view`) preserving exact code/Thread state.
local nav = require("pide.nav")
local tabline = require("pide.tabline")
local views = require("pide.views")
local workspace = require("pide.workspace")

local M = {}

local stacks = {}
local stack_augroup = nil
local before_switch_unsub = nil
local in_transition = false

local function is_valid_win_in_tab(win, tab)
  return win ~= nil and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) == tab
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

local function discard_tab_stack(tab)
  local stack = stacks[tab]
  if not stack or #stack == 0 then
    return
  end
  stacks[tab] = nil
  for i = #stack, 1, -1 do
    local frame = stack[i]
    if is_valid_win_in_tab(frame.win, tab) then
      vim.wo[frame.win].winfixbuf = false
      vim.w[frame.win].pide_special_view = nil
    end
    if type(frame.on_pop) == "function" then
      pcall(frame.on_pop, frame)
    end
    -- Top frame's buffer has bufhidden=wipe and clears on tab switch; wipe buried ones now.
    if i < #stack and frame.buf and vim.api.nvim_buf_is_valid(frame.buf) then
      pcall(vim.api.nvim_buf_delete, frame.buf, { force = true })
    end
  end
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
end

local function create_scratch_buffer(opts)
  if opts.name and opts.name ~= "" then
    local existing = vim.fn.bufnr("^" .. vim.fn.escape(opts.name, "\\.*[]^$~") .. "$")
    if existing ~= -1 and vim.api.nvim_buf_is_valid(existing) then
      pcall(vim.api.nvim_buf_delete, existing, { force = true })
    end
  end
  local buf = vim.api.nvim_create_buf(false, true)
  if opts.name and opts.name ~= "" then
    pcall(vim.api.nvim_buf_set_name, buf, opts.name)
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
  vim.w[win].pide_special_view = true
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
---@field on_pop? fun(frame: table)

---@param opts? PideViewPushOpts
---@return table frame
function M.push_view(opts)
  opts = opts or {}
  ensure_hooks()
  views.close_floating_overlays()

  local tab = vim.api.nvim_get_current_tabpage()
  local stack = ensure_stack(tab)
  local ws = workspace.current()
  local ws_id = ws and ws.id or tabline.active_ws_id()
  local active_tab_idx = tabline.active_tab(ws_id)
  local cur_win = vim.api.nvim_get_current_win()
  local cur_nav = nav.current_nav()
  local cur_shelf = nav.current_queue_shelf()
  local prev_focused_dock = (cur_nav and cur_nav.win == cur_win) and "nav"
    or ((cur_shelf and cur_shelf.win == cur_win) and "shelf" or nil)

  local snapshot = {
    ws_id = ws_id,
    active_tab_idx = active_tab_idx,
    nav_open = cur_nav ~= nil,
    shelf_open = cur_shelf ~= nil,
    prev_focused_dock = prev_focused_dock,
  }
  local target_win

  local top = stack[#stack]
  if top and is_valid_win_in_tab(top.win, tab) and vim.api.nvim_buf_is_valid(top.buf) then
    top.saved_view = vim.api.nvim_win_call(top.win, vim.fn.winsaveview)
    -- Keep buried special-view buffers alive until uncovered again.
    vim.bo[top.buf].bufhidden = "hide"
    snapshot.kind = "stacked"
    snapshot.prev_frame = top
    target_win = top.win
  else
    local tw = views.current_thread_windows()
    if tw then
      snapshot.kind = "thread"
      snapshot.thread_id = tw.thread_id
      snapshot.thread_view = views.capture_thread_view_state()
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

  local buf = create_scratch_buffer(opts)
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
    on_pop = opts.on_pop,
  }
  table.insert(stack, frame)
  return frame
end

local function restore_docks(snap)
  if snap.nav_open and not nav.current_nav() then
    nav.open_nav()
  end
  if snap.shelf_open and not nav.current_queue_shelf() then
    nav.open_queue_shelf()
  end
  if snap.prev_focused_dock == "nav" then
    local st = nav.current_nav()
    if st and vim.api.nvim_win_is_valid(st.win) then
      vim.api.nvim_set_current_win(st.win)
    end
  elseif snap.prev_focused_dock == "shelf" then
    local st = nav.current_queue_shelf()
    if st and vim.api.nvim_win_is_valid(st.win) then
      vim.api.nvim_set_current_win(st.win)
    end
  end
end

---@param tabpage? integer
---@param opts? { restore?: boolean }
---@return boolean, string|nil
function M.pop_view(tabpage, opts)
  opts = opts or {}
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local stack = stacks[tab]
  if not stack or #stack == 0 then
    return false, "view stack empty"
  end

  local frame = table.remove(stack)
  if #stack == 0 then
    stacks[tab] = nil
  end

  if is_valid_win_in_tab(frame.win, tab) then
    vim.wo[frame.win].winfixbuf = false
    vim.w[frame.win].pide_special_view = nil
  end

  if type(frame.on_pop) == "function" then
    pcall(frame.on_pop, frame)
  end

  local snap = frame.snapshot
  if opts.restore ~= false and vim.api.nvim_tabpage_is_valid(tab) then
    local prev_tab = vim.api.nvim_get_current_tabpage()
    local switched_tab = false
    if tab ~= prev_tab then
      pcall(vim.api.nvim_set_current_tabpage, tab)
      switched_tab = true
    end

    in_transition = true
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
      vim.bo[prev.buf].bufhidden = "wipe"
      prev.win = target_win
      apply_special_win_opts(target_win, prev.win_opts)
      vim.api.nvim_set_current_win(target_win)
      if type(prev.saved_view) == "table" then
        vim.api.nvim_win_call(target_win, function()
          pcall(vim.fn.winrestview, prev.saved_view)
        end)
      end
    elseif snap.kind == "thread" then
      local shown = snap.thread_id and views.show_thread(snap.thread_id, snap.thread_view) or nil
      if not shown and snap.active_tab_idx then
        tabline.activate_tab(snap.active_tab_idx, snap.ws_id)
      end
      restore_docks(snap)
    elseif snap.kind == "file" then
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
      end
      restore_docks(snap)
    end
    in_transition = false
    pcall(vim.cmd, "redrawtabline")

    if switched_tab and vim.api.nvim_tabpage_is_valid(prev_tab) then
      pcall(vim.api.nvim_set_current_tabpage, prev_tab)
    end
  end

  if frame.buf and vim.api.nvim_buf_is_valid(frame.buf) then
    pcall(vim.api.nvim_buf_delete, frame.buf, { force = true })
  end
  return true, nil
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
  if stack_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, stack_augroup)
    stack_augroup = nil
  end
  for tab, stack in pairs(stacks) do
    for i = #stack, 1, -1 do
      local frame = stack[i]
      if vim.api.nvim_tabpage_is_valid(tab) and is_valid_win_in_tab(frame.win, tab) then
        vim.wo[frame.win].winfixbuf = false
        vim.w[frame.win].pide_special_view = nil
      end
      if type(frame.on_pop) == "function" then
        pcall(frame.on_pop, frame)
      end
      if frame.buf and vim.api.nvim_buf_is_valid(frame.buf) then
        pcall(vim.api.nvim_buf_delete, frame.buf, { force = true })
      end
    end
  end
  stacks = {}
  in_transition = false
end

return M
