--- Right-hand Comment Dock (`pide://comments`) with multi-line highlight and batch dispatch.
local comment_dispatch = require("pide.comments.dispatch")
local comment_dock_format = require("pide.comments.dock_format")
local comment_float = require("pide.comments.float")
local comment_state = require("pide.comments.state")
local comment_subagent = require("pide.comments.subagent")
local thread = require("pide.thread")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local DOCK_WIDTH = 42
local NS = vim.api.nvim_create_namespace("pide_comment_dock")
local HL_SELECTED = "PideCommentSelected"

M.NS = NS
M.HL_SELECTED = HL_SELECTED

local docks = {}
local dock_augroup = nil
local listeners_bound = false
local listener_disposables = util.new_disposables()

---@param fn fun(ev: { open: boolean, tab: integer })
---@return fun() unsubscribe
function M.on_toggle(fn)
  return ui.panel.on_toggle("comments", fn)
end

local function ensure_highlight()
  vim.api.nvim_set_hl(0, HL_SELECTED, { default = true, link = "Visual" })
end

local function resolve_ws_id(tab)
  local cur_tab = vim.api.nvim_get_current_tabpage()
  if tab and tab ~= cur_tab then
    for _, ws in ipairs(workspace.list()) do
      if ws.tabpage == tab then
        return ws.id
      end
    end
  end
  local active = ui.active_ws_id()
  if active and workspace.get(active) then
    return active
  end
  local ws = workspace.current()
  return ws and ws.id or nil
end

local function resolve_active_thread_for_ws(ws_id)
  if not ws_id then
    return nil
  end
  local active_id = ui.active_thread_id()
  local active_th = active_id and thread.get(active_id) or nil
  if active_th and active_th.ws_id == ws_id then
    return active_th
  end
  return thread.list(ws_id)[1]
end

local function resolve_target_label(st, ws_id)
  if st.target_mode == "new" then
    return "+ New Thread"
  end
  if st.target_mode == "thread" and st.target_thread_id then
    local th = thread.get(st.target_thread_id)
    if th and (not ws_id or th.ws_id == ws_id) then
      return th.title
    end
    -- Place `(removed)` first so narrow dock truncation keeps the removed status visible.
    return string.format("(removed) %s", st.target_thread_id)
  end
  local active = resolve_active_thread_for_ws(ws_id)
  if active then
    return "Active: " .. active.title
  end
  return "Active Thread"
end

local function apply_entry_highlight(st)
  if not st.buf or not vim.api.nvim_buf_is_valid(st.buf) then
    return
  end
  ensure_highlight()
  vim.api.nvim_buf_clear_namespace(st.buf, NS, 0, -1)
  local entry = st.entries[st.selected_idx]
  if not entry then
    return
  end
  ui.list.highlight_range(st.buf, NS, entry.start_row, entry.end_row, HL_SELECTED)
  if st.win and vim.api.nvim_win_is_valid(st.win) then
    pcall(vim.api.nvim_win_set_cursor, st.win, { entry.start_row, 0 })
  end
end

local function render_dock(st)
  if not st.buf or not vim.api.nvim_buf_is_valid(st.buf) then
    return
  end
  local ws_id = resolve_ws_id(st.tab)
  local width = (st.win and vim.api.nvim_win_is_valid(st.win))
      and vim.api.nvim_win_get_width(st.win)
    or DOCK_WIDTH
  local prev_id = st.entries[st.selected_idx] and st.entries[st.selected_idx].id or nil
  local list = ws_id and comment_state.list(ws_id, { include_dismissed = false }) or {}

  local lines, entries = comment_dock_format.render({
    comments = list,
    target_label = resolve_target_label(st, ws_id),
    width = width,
    is_sendable = comment_state.is_sendable,
    runtime_status = comment_state.runtime_status,
    review_badge = comment_state.get_review_badge_formatter(),
  })

  st.entries = entries
  if #entries == 0 then
    st.selected_idx = 0
  else
    local restored_idx = nil
    if prev_id then
      for i, item in ipairs(entries) do
        if item.id == prev_id then
          restored_idx = i
          break
        end
      end
    end
    st.selected_idx = restored_idx
      or math.max(1, math.min(st.selected_idx > 0 and st.selected_idx or 1, #entries))
  end

  util.write_readonly_lines(st.buf, lines)

  apply_entry_highlight(st)
end

local function refresh_open_docks()
  for tab, st in pairs(docks) do
    if vim.api.nvim_tabpage_is_valid(tab) and util.is_valid_win_in_tab(st.win, tab) then
      render_dock(st)
    end
  end
end

local function bind_hooks()
  ensure_highlight()
  dock_augroup = vim.api.nvim_create_augroup("PideCommentDock", { clear = true })
  vim.api.nvim_create_autocmd("TabClosed", {
    group = dock_augroup,
    callback = function()
      for tab in pairs(docks) do
        if not vim.api.nvim_tabpage_is_valid(tab) then
          docks[tab] = nil
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd("TabEnter", {
    group = dock_augroup,
    callback = function()
      vim.schedule(refresh_open_docks)
    end,
  })
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = dock_augroup,
    callback = ensure_highlight,
  })

  listener_disposables.dispose()
  listener_disposables.add({
    comment_state.on_change(function()
      refresh_open_docks()
      ui.refresh_winbars()
    end),
    comment_dispatch.on_status_change(function()
      refresh_open_docks()
    end),
    comment_subagent.on_status_change(function()
      refresh_open_docks()
    end),
    thread.on_event(function(ev)
      if
        ev
        and (
          ev.type == "status_changed"
          or ev.type == "thread_created"
          or ev.type == "thread_renamed"
          or ev.type == "thread_deleted"
        )
      then
        vim.schedule(refresh_open_docks)
      end
    end),
    ui.on_after_tab_switch(function()
      vim.schedule(refresh_open_docks)
    end),
  })
  listeners_bound = true
end

local function ensure_hooks()
  if not dock_augroup or not listeners_bound then
    bind_hooks()
  end
end

local function sync_selection_from_cursor(st)
  if not st.win or not vim.api.nvim_win_is_valid(st.win) or #st.entries == 0 then
    return
  end
  local cur_row = vim.api.nvim_win_get_cursor(st.win)[1]
  for idx, entry in ipairs(st.entries) do
    if cur_row >= entry.start_row and cur_row <= entry.end_row then
      st.selected_idx = idx
      return
    end
  end
end

local function focused_comment(st)
  sync_selection_from_cursor(st)
  local entry = st.entries[st.selected_idx]
  if not entry then
    return nil
  end
  return comment_state.get(entry.id, entry.ws_id)
end

local function move_selection(st, delta)
  if #st.entries == 0 then
    return
  end
  st.selected_idx = ui.list.clamp_index(#st.entries, st.selected_idx, delta)
  apply_entry_highlight(st)
end

local function open_target_picker(st)
  local ws_id = resolve_ws_id(st.tab)
  local active_th = resolve_active_thread_for_ws(ws_id)
  local active_suffix = active_th and (" (" .. active_th.title .. ")") or " (auto-create)"
  local items = {
    {
      kind = "active",
      label = "Active Thread" .. active_suffix .. (st.target_mode == "active" and " *" or ""),
    },
  }

  local ws_threads = ws_id and thread.list(ws_id) or {}
  if #ws_threads > 0 then
    table.insert(items, { header = true, label = "Existing Threads" })
    for _, th in ipairs(ws_threads) do
      local mark = (st.target_mode == "thread" and st.target_thread_id == th.id) and " *" or ""
      table.insert(items, {
        kind = "thread",
        thread_id = th.id,
        label = string.format("%s (%s)%s", th.title, th.status or "idle", mark),
      })
    end
  end

  table.insert(items, { header = true, label = "New Target" })
  table.insert(items, {
    kind = "new",
    label = "+ New independent Thread" .. (st.target_mode == "new" and " *" or ""),
  })

  return ui.floats.open_picker({
    title = "Comment Send Target",
    footer = "j/k move · Enter select · Esc close",
    items = items,
    on_select = function(item)
      st.target_mode = item.kind
      st.target_thread_id = item.kind == "thread" and item.thread_id or nil
      render_dock(st)
    end,
  })
end

local function dispatch_from_dock(st, steer)
  local ws_id = resolve_ws_id(st.tab)
  local opts = {
    ws_id = ws_id,
    steer = steer == true,
  }
  if st.target_mode == "new" then
    opts.create_new_thread = true
  elseif st.target_mode == "thread" and st.target_thread_id then
    opts.target_thread_id = st.target_thread_id
  end
  comment_dispatch.send_comments(opts)
  render_dock(st)
end

local function action_toggle_select(st)
  local c = focused_comment(st)
  if not c then
    return
  end
  if not comment_state.is_sendable(c) then
    util.notify("Only draft or follow-up comments can be selected", vim.log.levels.INFO)
    return
  end
  comment_state.toggle_selected(c.id, c.workspace_id)
end

local function action_edit_comment(st)
  local c = focused_comment(st)
  if not c then
    return
  end
  if c.confirmation == "resolved" then
    util.notify(comment_dock_format.RESOLVED_NOTICE, vim.log.levels.INFO)
    return
  end
  local rt_status = comment_state.inflight_status(c)
  if rt_status then
    util.notify(
      string.format("Comment is %s; wait for reply or withdraw from Queue Shelf", rt_status),
      vim.log.levels.WARN
    )
    return
  end
  comment_float.open_editor({
    comment_id = c.id,
    ws_id = c.workspace_id,
    origin_win = st.win,
  })
end

local function action_dispatch_subagent(st)
  local ws_id = resolve_ws_id(st.tab)
  if not ws_id then
    util.notify("No active workspace", vim.log.levels.WARN)
    return
  end
  local selected = comment_state.list(ws_id, { include_dismissed = false, selected = true })
  local sendable = {}
  for _, c in ipairs(selected) do
    if comment_state.is_sendable(c) then
      table.insert(sendable, c)
    end
  end

  local focused = focused_comment(st)
  local single_matches_focused = #sendable == 0
    or (#sendable == 1 and focused ~= nil and sendable[1].id == focused.id)
  if focused and single_matches_focused then
    local dispatcher = comment_state.get_review_dispatcher()
    if type(dispatcher) == "function" then
      local handle, err = dispatcher(focused)
      if handle or err then
        return handle, err
      end
    end
  end

  local sendable_count = #sendable
  if sendable_count == 0 then
    util.notify("No sendable comments selected", vim.log.levels.WARN)
    return
  end

  local active_th = resolve_active_thread_for_ws(ws_id)
  local parent_thread_id = active_th and active_th.id or nil
  local items = {
    {
      mode = "combined",
      label = string.format(
        "Combined task — merge %d comment(s) into 1 subagent",
        sendable_count
      ),
    },
    {
      mode = "fanout",
      label = string.format(
        "Fan-out per comment — spawn %d independent subagent(s)",
        sendable_count
      ),
    },
  }
  return ui.floats.open_picker({
    title = "Subagent Dispatch Mode",
    footer = "j/k move · Enter select · Esc close",
    items = items,
    on_select = function(item)
      comment_subagent.dispatch_subagent(ws_id, nil, {
        mode = item.mode,
        interactive = true,
        parent_thread_id = parent_thread_id,
      })
    end,
  })
end

local function action_open_comment(st)
  local c = focused_comment(st)
  if not c then
    return
  end
  local ws = workspace.get(c.workspace_id)
  if not ws then
    return
  end
  local needs_review = c.side == "base" or c.target_ref ~= nil
  if type(c.review_closure) == "table" and c.review_closure.cross_workspace == true then
    local closure = comment_subagent.get_review_closure(c.workspace_id, c.id)
    local has_exec_jump = closure ~= nil
      and closure.primary_jump == "execution_file"
      and type(closure.jump_targets) == "table"
      and closure.jump_targets.execution_file ~= nil
    if has_exec_jump or not needs_review then
      local jumped = comment_subagent.jump_to_execution_worktree(c.workspace_id, c.id)
      if jumped and jumped.win and vim.api.nvim_win_is_valid(jumped.win) then
        comment_float.open_view(c.id, { ws_id = c.workspace_id, origin_win = jumped.win })
      end
      return
    end
    if closure and closure.notice then
      util.notify(closure.notice.summary .. " — " .. closure.notice.hint, vim.log.levels.WARN)
    end
  end
  local review_opener = comment_state.get_review_opener()
  if type(review_opener) == "function" then
    local handled, open_err = review_opener(c, ws)
    if type(handled) == "table" and handled.win and vim.api.nvim_win_is_valid(handled.win) then
      comment_float.open_view(c.id, { ws_id = c.workspace_id, origin_win = handled.win })
      return
    end
    if handled == true then
      return
    end
    if needs_review then
      util.notify("Failed to open review diff: " .. tostring(open_err), vim.log.levels.WARN)
      return
    end
  elseif needs_review then
    local msg = c.side == "base" and "Review opener not configured; cannot open Base diff"
      or "Review opener not configured; cannot open ref diff"
    util.notify(msg, vim.log.levels.WARN)
    return
  end
  local opened, err = workspace.open_file_safely(ws.root .. "/" .. c.file, c.range.start_line)
  if not opened then
    util.notify("Failed to open source file: " .. tostring(err), vim.log.levels.WARN)
    return
  end
  if c.source_type == "plan" then
    vim.b[opened.buf].pide_source_type = "plan"
    vim.b[opened.buf].pide_ws_id = ws.id
  end
  comment_float.open_view(c.id, { ws_id = c.workspace_id, origin_win = opened.win })
end

local function action_open_thread(st)
  local c = focused_comment(st)
  if not c then
    return
  end
  if type(c.review_closure) == "table" and util.non_empty(c.review_closure.child_thread_id) then
    comment_subagent.jump_to_subagent_thread(c.workspace_id, c.id)
    return
  end
  if not c.target_thread_id then
    util.notify("Comment has no target Thread yet", vim.log.levels.INFO)
    return
  end
  local _, err = ui.open_thread(c.target_thread_id)
  if err then
    util.notify("Failed to open thread: " .. tostring(err), vim.log.levels.WARN)
  end
end

local function action_resolve_comment(st)
  local c = focused_comment(st)
  if not c then
    return
  end
  local updated, err = comment_state.set_resolved(c.id, c.workspace_id)
  if not updated then
    util.notify("Resolve failed: " .. tostring(err), vim.log.levels.WARN)
  end
end

local function action_reopen_comment(st)
  local c = focused_comment(st)
  if not c then
    return
  end
  local updated, err = comment_state.reopen(c.id, c.workspace_id)
  if not updated then
    util.notify("Reopen failed: " .. tostring(err), vim.log.levels.WARN)
  end
end

local function action_dismiss_comment(st)
  local c = focused_comment(st)
  if not c then
    return
  end
  local cur_float = comment_float.current()
  if cur_float and cur_float.comment_id == c.id then
    comment_float.close({ restore_focus = false })
  end
  local updated, err = comment_state.dismiss(c.id, c.workspace_id)
  if not updated then
    util.notify("Dismiss failed: " .. tostring(err), vim.log.levels.WARN)
  end
end

local DOCK_KEYMAPS = {
  {
    "<Down>",
    function(st)
      move_selection(st, 1)
    end,
  },
  {
    "<Up>",
    function(st)
      move_selection(st, -1)
    end,
  },
  { "<Space>", action_toggle_select },
  { "e", action_edit_comment },
  { "T", open_target_picker },
  {
    "s",
    function(st)
      dispatch_from_dock(st, false)
    end,
  },
  {
    "S",
    function(st)
      dispatch_from_dock(st, true)
    end,
  },
  { "a", action_dispatch_subagent },
  { "<CR>", action_open_comment },
  { "t", action_open_thread },
  { "r", action_resolve_comment },
  { "R", action_reopen_comment },
  { "d", action_dismiss_comment },
}

local function dock_buf_name(tab)
  local base_name = "pide://comments"
  local base_used_elsewhere = false
  for other_tab, other_st in pairs(docks) do
    if other_tab ~= tab and other_st.buf and vim.api.nvim_buf_is_valid(other_st.buf) then
      if vim.api.nvim_buf_get_name(other_st.buf) == base_name then
        base_used_elsewhere = true
        break
      end
    end
  end

  return base_used_elsewhere and (base_name .. "/" .. tostring(tab)) or base_name
end

local function bind_dock_keys(st)
  local keys = {}
  for _, binding in ipairs(DOCK_KEYMAPS) do
    local lhs, handler = binding[1], binding[2]
    keys[#keys + 1] = {
      lhs,
      function()
        handler(st)
      end,
    }
  end
  ui.bind_buf_keys(st.buf, keys)
end

function M.enable()
  bind_hooks()
end

---@return table|nil
function M.open()
  ensure_hooks()
  local tab = vim.api.nvim_get_current_tabpage()
  local st = ui.panel.open("comments")
  if st then
    docks[tab] = st
  end
  return st
end

---@param tabpage? integer
---@param opts? { restore_focus?: boolean }
---@return boolean
function M.close(tabpage, opts)
  opts = opts or {}
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  return ui.panel.close("comments", { tab = tab, restore_focus = opts.restore_focus })
end

---@return table|nil
function M.toggle()
  local tab = vim.api.nvim_get_current_tabpage()
  if ui.panel.current("comments", tab) then
    M.close(tab)
    return nil
  end
  return M.open()
end

---@param tabpage? integer
---@return table|nil
function M.current(tabpage)
  return ui.panel.current("comments", tabpage)
end

function M.refresh()
  refresh_open_docks()
end

---@param th table|nil
---@return string
function M.winbar_segment(th)
  local ws_id = (th and th.ws_id) or resolve_ws_id()
  local count = ws_id and #comment_state.list(ws_id, { include_dismissed = false }) or 0
  return string.format("%%0@v:lua.require'pide.comments'._click_toggle@Comments(%d)%%X", count)
end

-- Statusline `%@` click handlers receive `(minwid, clicks, button, mods)`; discard them.
function M._click_toggle()
  M.toggle()
end

function M.reset()
  listener_disposables.dispose()
  listeners_bound = false
  if dock_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, dock_augroup)
    dock_augroup = nil
  end
  ui.panel.reset("comments")
  docks = {}
end

ui.panel.register("comments", {
  name = dock_buf_name,
  split_cmd = string.format("botright %dvsplit", DOCK_WIDTH),
  fix_dim = "winfixwidth",
  winbar = " Comments ",
  -- Multi-line extmark line_hl_group highlights the full record instead of single-line cursorline.
  cursorline = false,
  signcolumn = "no",
  bufhidden = "hide",
  refresh_winbars = function(tab)
    ui.refresh_winbars(tab)
  end,
  render = render_dock,
  move = move_selection,
  create_state = function(args)
    local prev = args.prev
    return {
      tab = args.tab,
      win = args.win,
      buf = args.buf,
      origin_win = args.origin_win,
      entries = {},
      selected_idx = 1,
      target_mode = (prev and prev.target_mode) or "active",
      target_thread_id = prev and prev.target_thread_id or nil,
    }
  end,
  bind = function(st, _)
    bind_dock_keys(st)
  end,
})

return M
