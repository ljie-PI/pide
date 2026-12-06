--- Left Thread navigation (`<leader>al`) and bottom Queue Shelf (`<leader>aq`) dock panels.
local buffers = require("pide.ui.buffers")
local panel = require("pide.ui.panel")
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

local panel_augroup = nil
local listeners_bound = false
local listener_disposables = util.new_disposables()

---@param fn fun(ev: { kind: "nav"|"shelf", open: boolean, tab: integer })
---@return fun() unsubscribe
function M.on_toggle(fn)
  local unsub_nav = panel.on_toggle("nav", fn)
  local unsub_shelf = panel.on_toggle("shelf", fn)
  return function()
    unsub_nav()
    unsub_shelf()
  end
end

local function write_readonly_and_clamp(st, lines, rows)
  if not st.buf or not vim.api.nvim_buf_is_valid(st.buf) then
    return
  end
  st.rows = rows
  util.write_readonly_lines(st.buf, lines)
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

local function refresh_open_panels()
  local cur_tab = vim.api.nvim_get_current_tabpage()
  for tab, st in pairs(panel.tab_states("nav")) do
    if vim.api.nvim_tabpage_is_valid(tab) and util.is_valid_win_in_tab(st.win, tab) then
      render_nav(st)
    end
  end
  -- Shelf content depends on the current Tabpage's active Thread; refresh current tab only.
  local shelf_st = panel.tab_states("shelf")[cur_tab]
  if shelf_st and util.is_valid_win_in_tab(shelf_st.win, cur_tab) then
    render_shelf(shelf_st)
  end
end

local function prune_closed_tabs()
  for _, kind in ipairs({ "nav", "shelf" }) do
    tab_session.prune_invalid_tabs(panel.tab_states(kind), function(_, st)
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
  if not listeners_bound then
    listener_disposables.add({
      tab_session.on_tab_closed(prune_closed_tabs),
      thread.on_event(function(ev)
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
      end),
      tabline.on_after_switch(function()
        vim.schedule(refresh_open_panels)
      end),
    })
    listeners_bound = true
  end
end

panel.register("nav", {
  name = function(tab)
    return tab_session.make_uri("nav", tab)
  end,
  split_cmd = string.format("topleft %dvsplit", NAV_WIDTH),
  fix_dim = "winfixwidth",
  winbar = " Threads ",
  refresh_winbars = function(tab)
    views.refresh_winbars(tab)
  end,
  render = render_nav,
  move = function(st, delta)
    move_row(st.win, st.rows, delta)
  end,
  bind = function(st, tab)
    panel.bind_buf_keys(st.buf, {
      {
        "<CR>",
        function()
          local row = vim.api.nvim_win_get_cursor(st.win)[1]
          local tid = st.rows[row]
          if not tid then
            return
          end
          panel.close("nav", { tab = tab, restore_focus = true })
          tabline.open_thread(tid)
        end,
      },
    })
  end,
})

panel.register("shelf", {
  name = function(tab)
    return tab_session.make_uri("queue", tab)
  end,
  split_cmd = string.format("botright %dsplit", SHELF_HEIGHT),
  fix_dim = "winfixheight",
  winbar = " Queue Shelf ",
  render = render_shelf,
  move = function(st, delta)
    move_row(st.win, st.rows, delta)
  end,
  bind = function(st, _)
    panel.bind_buf_keys(st.buf, {
      {
        "r",
        function()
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
        end,
      },
    })
  end,
})

---@return table|nil
function M.open_nav()
  ensure_hooks()
  return panel.open("nav")
end

---@param tabpage? integer
---@return boolean
function M.close_nav(tabpage)
  return panel.close("nav", { tab = tabpage, restore_focus = true })
end

---@return table|nil
function M.toggle_nav()
  ensure_hooks()
  return panel.toggle("nav")
end

---@return table|nil
function M.open_queue_shelf()
  ensure_hooks()
  return panel.open("shelf")
end

---@param tabpage? integer
---@return boolean
function M.close_queue_shelf(tabpage)
  return panel.close("shelf", { tab = tabpage, restore_focus = true })
end

---@return table|nil
function M.toggle_queue_shelf()
  ensure_hooks()
  return panel.toggle("shelf")
end

---@param tabpage? integer
---@return table|nil
function M.current_nav(tabpage)
  return panel.current("nav", tabpage)
end

---@param tabpage? integer
---@return boolean
function M.is_nav_open(tabpage)
  return M.current_nav(tabpage) ~= nil
end

---@param tabpage? integer
---@return table|nil
function M.current_queue_shelf(tabpage)
  return panel.current("shelf", tabpage)
end

function M.reset()
  listener_disposables.dispose()
  listeners_bound = false
  if panel_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, panel_augroup)
    panel_augroup = nil
  end
  panel.reset("nav")
  panel.reset("shelf")
end

return M
