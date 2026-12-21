--- Left Thread navigation (`<leader>aL`) dock with live `/` filter, rename (`R`), and delete (`D`).
local floats = require("pide.ui.floats")
local list = require("pide.ui.list")
local panel = require("pide.ui.panel")
local tab_session = require("pide.ui.tab_session")
local tabline = require("pide.ui.tabline")
local thread = require("pide.thread")
local thread_manage = require("pide.ui.thread_manage")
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

local function matches_filter(th, needle)
  if needle == "" then
    return true
  end
  local title = tostring(th.title or ""):lower()
  if title:find(needle, 1, true) then
    return true
  end
  local ws = workspace.get(th.ws_id)
  local ws_name = tostring((ws and ws.name) or th.ws_id or ""):lower()
  if ws_name:find(needle, 1, true) then
    return true
  end
  local raw_status = tostring(th.status or "idle"):lower()
  if raw_status:find(needle, 1, true) then
    return true
  end
  local label = tostring(STATUS_LABELS[th.status] or th.status or "Idle"):lower()
  return label:find(needle, 1, true) ~= nil
end

local function close_search_handle(st)
  if st and st.search_handle then
    local handle = st.search_handle
    st.search_handle = nil
    if handle.is_open() then
      pcall(handle.close, { restore_focus = false })
    end
  end
end

local function render_nav(st)
  local query = type(st.filter) == "string" and vim.trim(st.filter) or ""
  local needle = query:lower()
  local all_threads = thread.list()
  local visible = {}
  for _, th in ipairs(all_threads) do
    if matches_filter(th, needle) then
      table.insert(visible, th)
    end
  end

  local header = query ~= ""
      and string.format("Threads [/%s] (%d/%d)", query, #visible, #all_threads)
    or "Threads  (/ filter · R rename · D delete)"
  local lines = { header, string.rep("─", NAV_WIDTH - 2) }
  local rows = {}
  if #all_threads == 0 then
    table.insert(lines, "  (no threads)")
  elseif #visible == 0 then
    table.insert(lines, "  (no matching threads)")
  else
    for _, th in ipairs(visible) do
      local ws = workspace.get(th.ws_id)
      local ws_name = ws and ws.name or th.ws_id
      local settled_tag = (ws and ws.settled) and " [settled]" or ""
      local status = STATUS_LABELS[th.status] or tostring(th.status or "Idle")
      local row_nr = #lines + 1
      table.insert(lines, string.format(" [%s] %s · %s%s", status, th.title, ws_name, settled_tag))
      rows[row_nr] = th.id
    end
  end
  if list.render_readonly(st.buf, st.win, lines, rows) then
    st.rows = rows
  end
end

local function selected_row_thread_id(st)
  if not st or not st.win or not vim.api.nvim_win_is_valid(st.win) then
    return nil
  end
  local row = vim.api.nvim_win_get_cursor(st.win)[1]
  return st.rows and st.rows[row] or nil
end

local function open_filter_input(st)
  if not st or not util.is_valid_win_in_tab(st.win, st.tab) then
    return nil
  end
  close_search_handle(st)

  local width = math.max(24, math.min(vim.o.columns - 4, math.max(NAV_WIDTH, 36)))
  local handle
  handle = floats.open({
    relative = "win",
    win = st.win,
    row = 0,
    col = 0,
    width = width,
    height = 1,
    title = "Search Threads (/)",
    footer = "type to filter · Enter keep · Esc clear",
    lines = { st.filter or "" },
    focus = true,
    modifiable = true,
    on_close = function()
      floats.leave_insert()
      if st.search_handle == handle then
        st.search_handle = nil
      end
    end,
  })
  st.search_handle = handle

  local function sync_from_buf()
    if not handle.is_open() or not util.is_valid_win_in_tab(st.win, st.tab) then
      return
    end
    local line = vim.api.nvim_buf_get_lines(handle.buf, 0, 1, false)[1] or ""
    st.filter = line
    render_nav(st)
  end

  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    buffer = handle.buf,
    callback = sync_from_buf,
  })

  local function finish_filter(next_filter)
    if not handle.is_open() then
      return
    end
    st.filter = next_filter
    floats.leave_insert()
    handle.close({ restore_focus = false })
    if util.is_valid_win_in_tab(st.win, st.tab) then
      render_nav(st)
      vim.api.nvim_set_current_win(st.win)
    end
  end

  local function apply_and_close()
    if not handle.is_open() then
      return
    end
    local line = vim.api.nvim_buf_get_lines(handle.buf, 0, 1, false)[1] or ""
    finish_filter(line)
  end

  local function clear_and_close()
    finish_filter("")
  end

  local map_opts = { buffer = handle.buf, silent = true, nowait = true }
  vim.keymap.set({ "n", "i" }, "<CR>", apply_and_close, map_opts)
  vim.keymap.set({ "n", "i" }, "<Esc>", clear_and_close, map_opts)

  vim.cmd("startinsert!")
  handle.submit = apply_and_close
  handle.cancel = clear_and_close
  return handle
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
    close_search_handle(st)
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
        if not ev then
          return
        end
        if ev.type == "thread_renamed" or ev.type == "thread_deleted" then
          if vim.in_fast_event() then
            vim.schedule(refresh_open_panels)
          else
            refresh_open_panels()
          end
        elseif
          ev.type == "status_changed"
          or ev.type == "queue_changed"
          or ev.type == "thread_created"
        then
          vim.schedule(refresh_open_panels)
        end
      end),
      tabline.on_after_switch(function()
        vim.schedule(refresh_open_panels)
      end),
      workspace.on_event(function(ev)
        if
          ev
          and (
            ev.type == "workspace_settled"
            or ev.type == "workspace_reactivated"
            or ev.type == "workspace_renamed"
          )
        then
          vim.schedule(refresh_open_panels)
        end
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
  create_state = function(args)
    return {
      tab = args.tab,
      win = args.win,
      buf = args.buf,
      origin_win = args.origin_win,
      rows = {},
      filter = "",
      search_handle = nil,
    }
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
          local tid = selected_row_thread_id(st)
          if not tid then
            return
          end
          close_search_handle(st)
          panel.close("nav", { tab = tab, restore_focus = true })
          tabline.open_thread(tid)
        end,
      },
      {
        "/",
        function()
          open_filter_input(st)
        end,
        desc = "Filter Threads by title, workspace, or status",
      },
      {
        "q",
        function()
          M.close_nav(tab)
        end,
        desc = "Close Thread Nav",
      },
      {
        "<Esc>",
        function()
          if type(st.filter) == "string" and st.filter ~= "" then
            st.filter = ""
            render_nav(st)
            return
          end
          close_search_handle(st)
          panel.close("nav", { tab = tab, restore_focus = true })
        end,
        desc = "Clear Thread filter or close Nav",
      },
      {
        "R",
        function()
          local tid = selected_row_thread_id(st)
          if not tid then
            util.notify("No Thread selected", vim.log.levels.INFO)
            return
          end
          thread_manage.rename_thread({ thread_id = tid })
        end,
        desc = "Rename selected Thread",
      },
      {
        "D",
        function()
          local tid = selected_row_thread_id(st)
          if not tid then
            util.notify("No Thread selected", vim.log.levels.INFO)
            return
          end
          thread_manage.delete_thread({ thread_id = tid })
        end,
        desc = "Remove selected idle Thread from list",
      },
      {
        "X",
        function()
          local tid = selected_row_thread_id(st)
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

---@param query? string
---@return table|nil
function M.open_search(query)
  local st = M.open_nav()
  if not st then
    return nil
  end
  local trimmed = type(query) == "string" and vim.trim(query) or ""
  if trimmed ~= "" then
    st.filter = trimmed
    render_nav(st)
    if util.is_valid_win_in_tab(st.win, st.tab) then
      vim.api.nvim_set_current_win(st.win)
    end
    return st
  end
  return open_filter_input(st)
end

---@param tabpage? integer
---@return string|nil
function M.selected_thread_id(tabpage)
  return selected_row_thread_id(panel.current("nav", tabpage))
end

---@return string|nil
function M.focused_selected_thread_id()
  local st = panel.current("nav")
  if not st or vim.api.nvim_get_current_win() ~= st.win then
    return nil
  end
  return selected_row_thread_id(st)
end

---@param tabpage? integer
---@return boolean
function M.close_nav(tabpage)
  local st = panel.current("nav", tabpage)
  if st then
    close_search_handle(st)
  end
  return panel.close("nav", { tab = tabpage, restore_focus = true })
end

---@return table|nil
function M.toggle_nav()
  ensure_hooks()
  local st = panel.current("nav")
  if st then
    close_search_handle(st)
  end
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
  for _, st in pairs(panel.tab_states("nav")) do
    close_search_handle(st)
  end
  panel.reset("nav")
end

return M
