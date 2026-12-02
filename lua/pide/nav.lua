--- Left Thread navigation (`<leader>al`) and bottom Queue Shelf (`<leader>aq`) panels.
local buffers = require("pide.buffers")
local tabline = require("pide.tabline")
local thread = require("pide.thread")
local util = require("pide.util")
local views = require("pide.views")
local workspace = require("pide.workspace")

local M = {}

local NAV_WIDTH = 32
local SHELF_HEIGHT = 6

local STATUS_LABELS = {
  running = "Running",
  idle = "Idle",
  unread = "Unread",
  needs_input = "Needs input",
  interrupted = "Interrupted",
  failed = "Failed",
}

local nav_by_tab = {}
local shelf_by_tab = {}
local panel_augroup = nil
local thread_event_unsub = nil

local function is_valid_win_in_tab(win, tab)
  return win ~= nil and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) == tab
end

local function write_readonly(buf, lines)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
end

local function create_panel_buf(name)
  local existing = vim.fn.bufnr("^" .. vim.fn.escape(name, "\\.*[]^$~") .. "$")
  local buf
  if existing ~= -1 and vim.api.nvim_buf_is_valid(existing) then
    buf = existing
  else
    buf = vim.api.nvim_create_buf(false, true)
    pcall(vim.api.nvim_buf_set_name, buf, name)
  end
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].buflisted = false
  vim.bo[buf].modifiable = false
  return buf
end

local function move_row(win, row_map, delta)
  if not vim.api.nvim_win_is_valid(win) then
    return
  end
  local rows = {}
  for r in pairs(row_map) do
    table.insert(rows, r)
  end
  table.sort(rows)
  if #rows == 0 then
    return
  end
  local cur = vim.api.nvim_win_get_cursor(win)[1]
  local idx = 1
  for i, r in ipairs(rows) do
    if r == cur then
      idx = i
      break
    elseif r > cur then
      vim.api.nvim_win_set_cursor(win, { delta > 0 and r or rows[math.max(1, i - 1)], 0 })
      return
    end
  end
  local next_idx = ((idx - 1 + delta) % #rows) + 1
  vim.api.nvim_win_set_cursor(win, { rows[next_idx], 0 })
end

local function resolve_active_thread_id()
  local tid = views.active_thread_id()
  if tid and thread.get(tid) then
    return tid
  end
  local ws_id = tabline.active_ws_id()
  local list = ws_id and thread.list(ws_id) or {}
  return list[1] and list[1].id or nil
end

local function render_nav(st)
  local lines = { "Threads", string.rep("─", NAV_WIDTH - 2) }
  local rows = {}
  local all_threads = thread.list()
  if #all_threads == 0 then
    table.insert(lines, "  (no threads)")
  else
    for _, th in ipairs(all_threads) do
      local ws = workspace.get(th.ws_id)
      local ws_name = ws and ws.name or th.ws_id
      local status = STATUS_LABELS[th.status] or tostring(th.status or "Idle")
      local row_nr = #lines + 1
      table.insert(lines, string.format(" [%s] %s · %s", status, th.title, ws_name))
      rows[row_nr] = th.id
    end
  end
  st.rows = rows
  write_readonly(st.buf, lines)
  if st.win and vim.api.nvim_win_is_valid(st.win) then
    local cur = vim.api.nvim_win_get_cursor(st.win)[1]
    if not rows[cur] then
      local first_row = nil
      for r in pairs(rows) do
        if not first_row or r < first_row then
          first_row = r
        end
      end
      if first_row then
        pcall(vim.api.nvim_win_set_cursor, st.win, { first_row, 0 })
      end
    end
  end
end

local function render_shelf(st)
  local tid = resolve_active_thread_id()
  st.thread_id = tid
  local th = tid and thread.get(tid) or nil
  local header = th and ("Queue · " .. th.title) or "Queue · (no active thread)"
  local lines = { header .. "  (r withdraw · q close)", string.rep("─", 48) }
  local rows = {}

  if th then
    for _, item in ipairs(th.queue.steering or {}) do
      local row_nr = #lines + 1
      local preview = (item.text or ""):gsub("\n", " ")
      table.insert(lines, string.format(" [steer] %s", preview))
      rows[row_nr] = { lane = "steering", id = item.id }
    end
    for _, item in ipairs(th.queue.follow_up or {}) do
      local row_nr = #lines + 1
      local preview = (item.text or ""):gsub("\n", " ")
      table.insert(lines, string.format(" [follow-up] %s", preview))
      rows[row_nr] = { lane = "follow_up", id = item.id }
    end
  end

  if next(rows) == nil then
    table.insert(lines, "  (queue empty)")
  end
  st.rows = rows
  write_readonly(st.buf, lines)
  if st.win and vim.api.nvim_win_is_valid(st.win) then
    local cur = vim.api.nvim_win_get_cursor(st.win)[1]
    if not rows[cur] then
      local first_row = nil
      for r in pairs(rows) do
        if not first_row or r < first_row then
          first_row = r
        end
      end
      if first_row then
        pcall(vim.api.nvim_win_set_cursor, st.win, { first_row, 0 })
      end
    end
  end
end

local function refresh_open_panels()
  for tab, st in pairs(nav_by_tab) do
    if vim.api.nvim_tabpage_is_valid(tab) and is_valid_win_in_tab(st.win, tab) then
      render_nav(st)
    end
  end
  for tab, st in pairs(shelf_by_tab) do
    if vim.api.nvim_tabpage_is_valid(tab) and is_valid_win_in_tab(st.win, tab) then
      render_shelf(st)
    end
  end
end

local function ensure_hooks()
  if not panel_augroup then
    panel_augroup = vim.api.nvim_create_augroup("PideNavPanels", { clear = true })
    vim.api.nvim_create_autocmd("TabClosed", {
      group = panel_augroup,
      callback = function()
        for tab in pairs(nav_by_tab) do
          if not vim.api.nvim_tabpage_is_valid(tab) then
            nav_by_tab[tab] = nil
          end
        end
        for tab in pairs(shelf_by_tab) do
          if not vim.api.nvim_tabpage_is_valid(tab) then
            shelf_by_tab[tab] = nil
          end
        end
      end,
    })
  end
  if not thread_event_unsub then
    thread_event_unsub = thread.on_event(function(ev)
      if ev and (ev.type == "status_changed" or ev.type == "queue_changed") then
        vim.schedule(refresh_open_panels)
      end
    end)
  end
end

local function close_panel(map, tabpage, restore_focus)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local st = map[tab]
  if not st then
    return false
  end
  local origin = st.origin_win
  if is_valid_win_in_tab(st.win, tab) then
    if #vim.api.nvim_tabpage_list_wins(tab) > 1 then
      pcall(vim.api.nvim_win_close, st.win, true)
    end
  end
  st.win = nil
  if restore_focus ~= false and origin and is_valid_win_in_tab(origin, tab) then
    pcall(vim.api.nvim_set_current_win, origin)
  end
  return true
end

---@return table|nil
function M.open_nav()
  ensure_hooks()
  local tab = vim.api.nvim_get_current_tabpage()
  local st = nav_by_tab[tab]
  if st and is_valid_win_in_tab(st.win, tab) then
    render_nav(st)
    vim.api.nvim_set_current_win(st.win)
    return st
  end

  local origin_win = vim.api.nvim_get_current_win()
  local buf = create_panel_buf("pide://nav/" .. tostring(tab))
  vim.cmd(string.format("topleft %dvsplit", NAV_WIDTH))
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, buf)
  vim.wo[win].winfixbuf = true
  vim.wo[win].winfixwidth = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].cursorline = true
  vim.wo[win].wrap = false
  vim.wo[win].winbar = " Threads "

  st = { win = win, buf = buf, origin_win = origin_win, rows = {} }
  nav_by_tab[tab] = st
  render_nav(st)

  local map_opts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set("n", "j", function()
    move_row(st.win, st.rows, 1)
  end, map_opts)
  vim.keymap.set("n", "k", function()
    move_row(st.win, st.rows, -1)
  end, map_opts)
  vim.keymap.set("n", "<CR>", function()
    local row = vim.api.nvim_win_get_cursor(st.win)[1]
    local tid = st.rows[row]
    if not tid then
      return
    end
    close_panel(nav_by_tab, tab, true)
    tabline.open_thread(tid)
  end, map_opts)
  vim.keymap.set("n", "q", function()
    M.close_nav(tab)
  end, map_opts)
  vim.keymap.set("n", "<Esc>", function()
    M.close_nav(tab)
  end, map_opts)

  return st
end

---@param tabpage? integer
---@return boolean
function M.close_nav(tabpage)
  return close_panel(nav_by_tab, tabpage, true)
end

---@return table|nil
function M.toggle_nav()
  local tab = vim.api.nvim_get_current_tabpage()
  local st = nav_by_tab[tab]
  if st and is_valid_win_in_tab(st.win, tab) then
    M.close_nav(tab)
    return nil
  end
  return M.open_nav()
end

---@return table|nil
function M.open_queue_shelf()
  ensure_hooks()
  local tab = vim.api.nvim_get_current_tabpage()
  local st = shelf_by_tab[tab]
  if st and is_valid_win_in_tab(st.win, tab) then
    render_shelf(st)
    vim.api.nvim_set_current_win(st.win)
    return st
  end

  local origin_win = vim.api.nvim_get_current_win()
  local buf = create_panel_buf("pide://queue/" .. tostring(tab))
  vim.cmd(string.format("botright %dsplit", SHELF_HEIGHT))
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, buf)
  vim.wo[win].winfixbuf = true
  vim.wo[win].winfixheight = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].cursorline = true
  vim.wo[win].wrap = false
  vim.wo[win].winbar = " Queue Shelf "

  st = { win = win, buf = buf, origin_win = origin_win, rows = {}, thread_id = nil }
  shelf_by_tab[tab] = st
  render_shelf(st)

  local map_opts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set("n", "j", function()
    move_row(st.win, st.rows, 1)
  end, map_opts)
  vim.keymap.set("n", "k", function()
    move_row(st.win, st.rows, -1)
  end, map_opts)
  vim.keymap.set("n", "r", function()
    local row = vim.api.nvim_win_get_cursor(st.win)[1]
    local target = st.rows[row]
    if not target or not st.thread_id then
      util.notify("No queued item selected", vim.log.levels.INFO)
      return
    end
    local rolled, err = thread.withdraw_queue_item(st.thread_id, target.lane, target.id)
    if not rolled then
      util.notify("Withdraw failed: " .. tostring(err), vim.log.levels.WARN)
      return
    end
    buffers.sync_composer_from_thread(st.thread_id)
    render_shelf(st)
    views.refresh_winbars()
  end, map_opts)
  vim.keymap.set("n", "q", function()
    M.close_queue_shelf(tab)
  end, map_opts)
  vim.keymap.set("n", "<Esc>", function()
    M.close_queue_shelf(tab)
  end, map_opts)

  return st
end

---@param tabpage? integer
---@return boolean
function M.close_queue_shelf(tabpage)
  return close_panel(shelf_by_tab, tabpage, true)
end

---@return table|nil
function M.toggle_queue_shelf()
  local tab = vim.api.nvim_get_current_tabpage()
  local st = shelf_by_tab[tab]
  if st and is_valid_win_in_tab(st.win, tab) then
    M.close_queue_shelf(tab)
    return nil
  end
  return M.open_queue_shelf()
end

function M._toggle_queue_shelf()
  M.toggle_queue_shelf()
end

---@return table|nil
function M.current_nav()
  local tab = vim.api.nvim_get_current_tabpage()
  local st = nav_by_tab[tab]
  if st and is_valid_win_in_tab(st.win, tab) then
    return st
  end
  return nil
end

---@return table|nil
function M.current_queue_shelf()
  local tab = vim.api.nvim_get_current_tabpage()
  local st = shelf_by_tab[tab]
  if st and is_valid_win_in_tab(st.win, tab) then
    return st
  end
  return nil
end

function M.reset()
  if thread_event_unsub then
    thread_event_unsub()
    thread_event_unsub = nil
  end
  if panel_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, panel_augroup)
    panel_augroup = nil
  end
  for tab, st in pairs(nav_by_tab) do
    close_panel(nav_by_tab, tab, false)
    if st.buf and vim.api.nvim_buf_is_valid(st.buf) then
      pcall(vim.api.nvim_buf_delete, st.buf, { force = true })
    end
  end
  for tab, st in pairs(shelf_by_tab) do
    close_panel(shelf_by_tab, tab, false)
    if st.buf and vim.api.nvim_buf_is_valid(st.buf) then
      pcall(vim.api.nvim_buf_delete, st.buf, { force = true })
    end
  end
  nav_by_tab = {}
  shelf_by_tab = {}
end

return M
