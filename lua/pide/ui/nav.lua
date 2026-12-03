--- Left Thread navigation (`<leader>al`) and bottom Queue Shelf (`<leader>aq`) dock panels.
local buffers = require("pide.ui.buffers")
local tab_session = require("pide.ui.tab_session")
local tabline = require("pide.ui.tabline")
local thread = require("pide.thread")
local util = require("pide.util")
local views = require("pide.ui.views")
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

local panels = {
  nav = {},
  shelf = {},
}
local panel_augroup = nil
local tab_closed_unsub = nil
local thread_event_unsub = nil
local tab_after_unsub = nil
local toggle_listeners = {}

local function emit_toggle(ev)
  for _, fn in ipairs(vim.list_slice(toggle_listeners)) do
    pcall(fn, ev)
  end
end

---@param fn fun(ev: { kind: "nav"|"shelf", open: boolean, tab: integer })
---@return fun() unsubscribe
function M.on_toggle(fn)
  table.insert(toggle_listeners, fn)
  return function()
    for i = #toggle_listeners, 1, -1 do
      if toggle_listeners[i] == fn then
        table.remove(toggle_listeners, i)
      end
    end
  end
end

local function is_valid_win_in_tab(win, tab)
  return win ~= nil and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) == tab
end

local function write_readonly_and_clamp(st, lines, rows)
  if not st.buf or not vim.api.nvim_buf_is_valid(st.buf) then
    return
  end
  st.rows = rows
  vim.bo[st.buf].modifiable = true
  vim.api.nvim_buf_set_lines(st.buf, 0, -1, false, lines)
  vim.bo[st.buf].modifiable = false
  vim.bo[st.buf].modified = false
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
  write_readonly_and_clamp(st, lines, rows)
end

local function render_shelf(st)
  local th = tabline.resolve_active_thread()
  st.thread_id = th and th.id or nil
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
  write_readonly_and_clamp(st, lines, rows)
end

local SPECS

local function refresh_open_panels()
  local cur_tab = vim.api.nvim_get_current_tabpage()
  for tab, st in pairs(panels.nav) do
    if vim.api.nvim_tabpage_is_valid(tab) and is_valid_win_in_tab(st.win, tab) then
      render_nav(st)
    end
  end
  -- Shelf content depends on the current Tabpage's active Thread; refresh current tab only.
  local shelf_st = panels.shelf[cur_tab]
  if shelf_st and is_valid_win_in_tab(shelf_st.win, cur_tab) then
    render_shelf(shelf_st)
  end
end

local function prune_closed_tabs()
  for _, map in pairs(panels) do
    tab_session.prune_invalid_tabs(map, function(_, st)
      if
        st
        and st.buf
        and vim.api.nvim_buf_is_valid(st.buf)
        and #vim.fn.win_findbuf(st.buf) == 0
      then
        pcall(vim.api.nvim_buf_delete, st.buf, { force = true })
      end
    end)
  end
end

local function ensure_hooks()
  if not panel_augroup then
    panel_augroup = vim.api.nvim_create_augroup("PideNavPanels", { clear = true })
    vim.api.nvim_create_autocmd("TabEnter", {
      group = panel_augroup,
      callback = function()
        vim.schedule(refresh_open_panels)
      end,
    })
  end
  if not tab_closed_unsub then
    tab_closed_unsub = tab_session.on_tab_closed(prune_closed_tabs)
  end
  if not thread_event_unsub then
    thread_event_unsub = thread.on_event(function(ev)
      if
        ev
        and (
          ev.type == "status_changed"
          or ev.type == "queue_changed"
          or ev.type == "thread_created"
        )
      then
        vim.schedule(refresh_open_panels)
      end
    end)
  end
  if not tab_after_unsub then
    tab_after_unsub = tabline.on_after_switch(function()
      vim.schedule(refresh_open_panels)
    end)
  end
end

local function close_panel(kind, tabpage, restore_focus)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local st = panels[kind][tab]
  if not st then
    return false
  end
  local origin = st.origin_win
  local was_open = is_valid_win_in_tab(st.win, tab)
  if was_open and #vim.api.nvim_tabpage_list_wins(tab) > 1 then
    pcall(vim.api.nvim_win_close, st.win, true)
  end
  st.win = nil
  if restore_focus ~= false and origin and is_valid_win_in_tab(origin, tab) then
    pcall(vim.api.nvim_set_current_win, origin)
  end
  if SPECS[kind].refresh_winbars then
    views.refresh_winbars(tab)
  end
  if was_open then
    emit_toggle({ kind = kind, open = false, tab = tab })
  end
  return true
end

local function open_panel(kind)
  ensure_hooks()
  local spec = SPECS[kind]
  local tab = vim.api.nvim_get_current_tabpage()
  local st = panels[kind][tab]
  if st and is_valid_win_in_tab(st.win, tab) then
    spec.render(st)
    vim.api.nvim_set_current_win(st.win)
    return st
  end

  local origin_win = vim.api.nvim_get_current_win()
  local buf = create_panel_buf(tab_session.make_uri(spec.uri_kind, tab))
  vim.cmd(spec.split_cmd)
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, buf)
  vim.w[win].pide_panel = true
  vim.wo[win].winfixbuf = true
  vim.wo[win][spec.fix_dim] = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].cursorline = true
  vim.wo[win].wrap = false
  vim.wo[win].winbar = spec.winbar

  st = { win = win, buf = buf, origin_win = origin_win, rows = {}, thread_id = nil }
  panels[kind][tab] = st
  spec.render(st)

  local map_opts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set("n", "j", function()
    move_row(st.win, st.rows, 1)
  end, map_opts)
  vim.keymap.set("n", "k", function()
    move_row(st.win, st.rows, -1)
  end, map_opts)
  vim.keymap.set("n", "q", function()
    close_panel(kind, tab, true)
  end, map_opts)
  vim.keymap.set("n", "<Esc>", function()
    close_panel(kind, tab, true)
  end, map_opts)
  spec.bind(st, tab, map_opts)

  if spec.refresh_winbars then
    views.refresh_winbars(tab)
  end
  emit_toggle({ kind = kind, open = true, tab = tab })
  return st
end

local function toggle_panel(kind)
  local tab = vim.api.nvim_get_current_tabpage()
  local st = panels[kind][tab]
  if st and is_valid_win_in_tab(st.win, tab) then
    close_panel(kind, tab, true)
    return nil
  end
  return open_panel(kind)
end

local function current_panel(kind, tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local st = panels[kind][tab]
  if st and is_valid_win_in_tab(st.win, tab) then
    return st
  end
  return nil
end

SPECS = {
  nav = {
    uri_kind = "nav",
    split_cmd = string.format("topleft %dvsplit", NAV_WIDTH),
    fix_dim = "winfixwidth",
    winbar = " Threads ",
    refresh_winbars = true,
    render = render_nav,
    bind = function(st, tab, map_opts)
      vim.keymap.set("n", "<CR>", function()
        local row = vim.api.nvim_win_get_cursor(st.win)[1]
        local tid = st.rows[row]
        if not tid then
          return
        end
        close_panel("nav", tab, true)
        tabline.open_thread(tid)
      end, map_opts)
    end,
  },
  shelf = {
    uri_kind = "queue",
    split_cmd = string.format("botright %dsplit", SHELF_HEIGHT),
    fix_dim = "winfixheight",
    winbar = " Queue Shelf ",
    refresh_winbars = false,
    render = render_shelf,
    bind = function(st, _, map_opts)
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
    end,
  },
}

---@return table|nil
function M.open_nav()
  return open_panel("nav")
end

---@param tabpage? integer
---@return boolean
function M.close_nav(tabpage)
  return close_panel("nav", tabpage, true)
end

---@return table|nil
function M.toggle_nav()
  return toggle_panel("nav")
end

---@return table|nil
function M.open_queue_shelf()
  return open_panel("shelf")
end

---@param tabpage? integer
---@return boolean
function M.close_queue_shelf(tabpage)
  return close_panel("shelf", tabpage, true)
end

---@return table|nil
function M.toggle_queue_shelf()
  return toggle_panel("shelf")
end

---@param tabpage? integer
---@return table|nil
function M.current_nav(tabpage)
  return current_panel("nav", tabpage)
end

---@param tabpage? integer
---@return boolean
function M.is_nav_open(tabpage)
  return M.current_nav(tabpage) ~= nil
end

---@param tabpage? integer
---@return table|nil
function M.current_queue_shelf(tabpage)
  return current_panel("shelf", tabpage)
end

function M.reset()
  toggle_listeners = {}
  if tab_closed_unsub then
    tab_closed_unsub()
    tab_closed_unsub = nil
  end
  if thread_event_unsub then
    thread_event_unsub()
    thread_event_unsub = nil
  end
  if tab_after_unsub then
    tab_after_unsub()
    tab_after_unsub = nil
  end
  if panel_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, panel_augroup)
    panel_augroup = nil
  end
  for kind, map in pairs(panels) do
    for tab, st in pairs(map) do
      close_panel(kind, tab, false)
      if st.buf and vim.api.nvim_buf_is_valid(st.buf) then
        pcall(vim.api.nvim_buf_delete, st.buf, { force = true })
      end
    end
    panels[kind] = {}
  end
end

return M
