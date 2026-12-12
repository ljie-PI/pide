--- Left Thread navigation (`<leader>al`) dock panel.
local list = require("pide.ui.list")
local panel = require("pide.ui.panel")
local tab_session = require("pide.ui.tab_session")
local tabline = require("pide.ui.tabline")
local thread = require("pide.thread")
local util = require("pide.util")
local views = require("pide.ui.views")
local workspace = require("pide.workspace")

local M = {}

local NAV_WIDTH = 32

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

---@param fn fun(ev: { kind: "nav", open: boolean, tab: integer })
---@return fun() unsubscribe
function M.on_toggle(fn)
  return panel.on_toggle("nav", fn)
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

local function refresh_open_panels()
  for tab, st in pairs(panel.tab_states("nav")) do
    if vim.api.nvim_tabpage_is_valid(tab) and util.is_valid_win_in_tab(st.win, tab) then
      render_nav(st)
    end
  end
end

local function prune_closed_tabs()
  tab_session.prune_invalid_tabs(panel.tab_states("nav"), function(_, st)
    if st and st.buf and vim.api.nvim_buf_is_valid(st.buf) and #vim.fn.win_findbuf(st.buf) == 0 then
      pcall(vim.api.nvim_buf_delete, st.buf, { force = true })
    end
  end)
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
    list.move_cursor(st.win, list.sorted_keys(st.rows), delta)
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
      {
        "X",
        function()
          local row = vim.api.nvim_win_get_cursor(st.win)[1]
          local tid = st.rows[row]
          if not tid then
            util.notify("No Thread selected", vim.log.levels.INFO)
            return
          end
          thread.stop_bound_run(tid)
          render_nav(st)
        end,
        desc = "Stop subagent run for selected Thread",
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

function M.reset()
  listener_disposables.dispose()
  listeners_bound = false
  if panel_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, panel_augroup)
    panel_augroup = nil
  end
  panel.reset("nav")
end

return M
