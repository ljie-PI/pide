--- Right-hand Comment Dock (`pide://comments`) with multi-line highlight and batch dispatch.
local buffer_guard = require("pide.buffer_guard")
local comment_dispatch = require("pide.comment_dispatch")
local comment_float = require("pide.comment_float")
local comment_format = require("pide.comment_format")
local comments = require("pide.comments")
local floats = require("pide.floats")
local tabline = require("pide.tabline")
local thread = require("pide.thread")
local util = require("pide.util")
local views = require("pide.views")
local workspace = require("pide.workspace")

local M = {}

local DOCK_WIDTH = 42
local NS = vim.api.nvim_create_namespace("pide_comment_dock")
local HL_SELECTED = "PideCommentSelected"

M.NS = NS
M.HL_SELECTED = HL_SELECTED

local docks = {}
local dock_augroup = nil
local comment_unsub = nil
local dispatch_unsub = nil
local thread_unsub = nil
local tab_unsub = nil

local function ensure_highlight()
  vim.api.nvim_set_hl(0, HL_SELECTED, { default = true, link = "Visual" })
end

local function is_valid_win_in_tab(win, tab)
  return win ~= nil and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) == tab
end

local function truncate_single_line(raw, max_cols)
  local collapsed = vim.trim((raw or ""):gsub("[\r\n\t]+", " "):gsub("%s+", " "))
  if collapsed == "" then
    return ""
  end
  local limit = math.max(8, max_cols or 24)
  if vim.fn.strdisplaywidth(collapsed) <= limit then
    return collapsed
  end
  local budget = math.max(1, limit - 3)
  local total = vim.fn.strchars(collapsed)
  local lo, hi = 0, total
  while lo < hi do
    local mid = math.ceil((lo + hi) / 2)
    if vim.fn.strdisplaywidth(vim.fn.strcharpart(collapsed, 0, mid)) <= budget then
      lo = mid
    else
      hi = mid - 1
    end
  end
  return vim.trim(vim.fn.strcharpart(collapsed, 0, lo)) .. "..."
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
  local active = tabline.active_ws_id()
  if active and workspace.get(active) then
    return active
  end
  local ws = workspace.current()
  return ws and ws.id or nil
end

local function derive_status_badge(c, rt_status)
  if c.persisted == "draft" then
    return "Draft"
  end
  if c.confirmation == "resolved" then
    return "Resolved"
  end
  if rt_status == "queued" then
    return "Queued"
  end
  if rt_status == "processing" then
    return "Processing"
  end
  if type(c.draft_follow_up) == "string" and vim.trim(c.draft_follow_up) ~= "" then
    return "Follow-up"
  end
  return "Pending"
end

local function latest_role_text(messages, role)
  for i = #(messages or {}), 1, -1 do
    local msg = messages[i]
    if msg and msg.role == role and type(msg.text) == "string" and vim.trim(msg.text) ~= "" then
      return msg.text
    end
  end
  return nil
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
    st.target_mode = "active"
    st.target_thread_id = nil
  end
  local active = tabline.resolve_active_thread()
  if active and (not ws_id or active.ws_id == ws_id) then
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
  for row = entry.start_row, entry.end_row do
    vim.api.nvim_buf_set_extmark(st.buf, NS, row - 1, 0, {
      line_hl_group = HL_SELECTED,
      priority = 60,
    })
  end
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

  local list = ws_id and comments.list(ws_id, { include_dismissed = false }) or {}
  local selected_count = 0
  for _, c in ipairs(list) do
    if comments.is_sendable(c) and c.selected then
      selected_count = selected_count + 1
    end
  end

  local target_label =
    truncate_single_line(resolve_target_label(st, ws_id), math.max(12, width - 21))
  local send_line = selected_count > 0
      and string.format(" Selected: %d  (s send · S steer)", selected_count)
    or " Selected: 0  (send disabled · Space)"

  local lines = {
    string.format(" Target: %s  (T switch)", target_label),
    send_line,
    string.rep("─", math.max(20, width - 2)),
  }
  local entries = {}

  if #list == 0 then
    table.insert(lines, "  (no comments)")
  else
    for idx, c in ipairs(list) do
      local rt_status = comment_dispatch.runtime_status(c.workspace_id, c.id)
      local badge = derive_status_badge(c, rt_status)
      local checkbox = comments.is_sendable(c) and (c.selected and "[x] " or "[ ] ") or "    "
      local side_prefix = c.side == "base" and "Base" or "Mod"
      local loc =
        string.format("%s:L%s %s", side_prefix, comment_format.format_range(c.range), c.file)
      local turns = (#(c.messages or {}) >= 2) and string.format(" · %d turns", #c.messages) or ""
      local anchor_tag = c.anchor == "outdated" and " · !outdated"
        or (c.anchor == "moved" and " · moved" or "")

      local start_row = #lines + 1
      -- Never render Comment IDs or inline action buttons in Dock rows.
      local body1 = truncate_single_line(
        string.format("[%s] %s%s%s", badge, loc, turns, anchor_tag),
        math.max(10, width - 6)
      )
      table.insert(lines, " " .. checkbox .. body1)

      local raw_quote = (c.anchor == "outdated" and c.snapshot and c.snapshot.quote)
        or c.quote
        or ""
      local quote_excerpt = truncate_single_line(raw_quote, math.max(10, width - 8))
      table.insert(lines, string.format('     "%s"', quote_excerpt))

      if type(c.draft_follow_up) == "string" and vim.trim(c.draft_follow_up) ~= "" then
        table.insert(
          lines,
          "     Follow-up: " .. truncate_single_line(c.draft_follow_up, math.max(10, width - 17))
        )
      else
        local user_text = latest_role_text(c.messages, "user") or ""
        table.insert(
          lines,
          "     User: " .. truncate_single_line(user_text, math.max(10, width - 12))
        )
      end

      local agent_text = latest_role_text(c.messages, "agent")
      if agent_text then
        table.insert(
          lines,
          "     Agent: " .. truncate_single_line(agent_text, math.max(10, width - 13))
        )
      end

      local end_row = #lines
      table.insert(entries, {
        id = c.id,
        ws_id = c.workspace_id,
        start_row = start_row,
        end_row = end_row,
      })

      if idx < #list then
        table.insert(lines, "")
      end
    end
  end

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

  vim.bo[st.buf].modifiable = true
  vim.api.nvim_buf_set_lines(st.buf, 0, -1, false, lines)
  vim.bo[st.buf].modifiable = false
  vim.bo[st.buf].modified = false

  apply_entry_highlight(st)
end

local function refresh_open_docks()
  for tab, st in pairs(docks) do
    if vim.api.nvim_tabpage_is_valid(tab) and is_valid_win_in_tab(st.win, tab) then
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

  if comment_unsub then
    comment_unsub()
  end
  comment_unsub = comments.on_change(function()
    refresh_open_docks()
    views.refresh_winbars()
  end)

  if dispatch_unsub then
    dispatch_unsub()
  end
  dispatch_unsub = comment_dispatch.on_status_change(function()
    refresh_open_docks()
  end)

  if thread_unsub then
    thread_unsub()
  end
  thread_unsub = thread.on_event(function(ev)
    if ev and (ev.type == "status_changed" or ev.type == "thread_created") then
      vim.schedule(refresh_open_docks)
    end
  end)

  if tab_unsub then
    tab_unsub()
  end
  tab_unsub = tabline.on_after_switch(function()
    vim.schedule(refresh_open_docks)
  end)
end

local function ensure_hooks()
  if
    not dock_augroup
    or not comment_unsub
    or not dispatch_unsub
    or not thread_unsub
    or not tab_unsub
  then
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
  return comments.get(entry.id, entry.ws_id)
end

local function move_selection(st, delta)
  if #st.entries == 0 then
    return
  end
  local next_idx =
    math.max(1, math.min(#st.entries, (st.selected_idx > 0 and st.selected_idx or 1) + delta))
  st.selected_idx = next_idx
  apply_entry_highlight(st)
end

local function open_target_picker(st)
  local ws_id = resolve_ws_id(st.tab)
  local active_th = tabline.resolve_active_thread()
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

  return floats.open_picker({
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

local function create_dock_buf(tab)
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

  local name = base_used_elsewhere and (base_name .. "/" .. tostring(tab)) or base_name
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

local function bind_dock_keys(st)
  local map_opts = { buffer = st.buf, silent = true, nowait = true }

  vim.keymap.set("n", "j", function()
    move_selection(st, 1)
  end, map_opts)
  vim.keymap.set("n", "<Down>", function()
    move_selection(st, 1)
  end, map_opts)
  vim.keymap.set("n", "k", function()
    move_selection(st, -1)
  end, map_opts)
  vim.keymap.set("n", "<Up>", function()
    move_selection(st, -1)
  end, map_opts)

  vim.keymap.set("n", "<Space>", function()
    local c = focused_comment(st)
    if not c then
      return
    end
    if not comments.is_sendable(c) then
      util.notify("Only draft or follow-up comments can be selected", vim.log.levels.INFO)
      return
    end
    comments.toggle_selected(c.id, c.workspace_id)
  end, map_opts)

  vim.keymap.set("n", "e", function()
    local c = focused_comment(st)
    if not c then
      return
    end
    if c.confirmation == "resolved" then
      util.notify(comment_format.RESOLVED_NOTICE, vim.log.levels.INFO)
      return
    end
    local rt_status = comment_dispatch.runtime_status(c.workspace_id, c.id)
    if rt_status == "queued" or rt_status == "processing" then
      util.notify(
        string.format("Comment is %s; wait for reply or withdraw from Queue Shelf", rt_status),
        vim.log.levels.INFO
      )
      return
    end
    comment_float.open_editor({
      comment_id = c.id,
      ws_id = c.workspace_id,
      origin_win = st.win,
    })
  end, map_opts)

  vim.keymap.set("n", "T", function()
    open_target_picker(st)
  end, map_opts)

  vim.keymap.set("n", "s", function()
    dispatch_from_dock(st, false)
  end, map_opts)

  vim.keymap.set("n", "S", function()
    dispatch_from_dock(st, true)
  end, map_opts)

  vim.keymap.set("n", "<CR>", function()
    local c = focused_comment(st)
    if not c then
      return
    end
    local ws = workspace.get(c.workspace_id)
    if not ws then
      return
    end
    local opened, err = buffer_guard.open_file_safely(ws.root .. "/" .. c.file, c.range.start_line)
    if not opened then
      util.notify("Failed to open source file: " .. tostring(err), vim.log.levels.WARN)
      return
    end
    comment_float.open_view(c.id, { ws_id = c.workspace_id, origin_win = opened.win })
  end, map_opts)

  vim.keymap.set("n", "t", function()
    local c = focused_comment(st)
    if not c then
      return
    end
    local _, err = tabline.open_thread(c.target_thread_id)
    if err then
      util.notify("Failed to open thread: " .. tostring(err), vim.log.levels.WARN)
    end
  end, map_opts)

  vim.keymap.set("n", "r", function()
    local c = focused_comment(st)
    if not c then
      return
    end
    local rt_status = comment_dispatch.runtime_status(c.workspace_id, c.id)
    if rt_status == "queued" or rt_status == "processing" then
      util.notify("Wait for reply or withdraw before resolving", vim.log.levels.INFO)
      return
    end
    local updated, err = comments.set_resolved(c.id, c.workspace_id)
    if not updated then
      util.notify("Resolve failed: " .. tostring(err), vim.log.levels.WARN)
    end
  end, map_opts)

  vim.keymap.set("n", "R", function()
    local c = focused_comment(st)
    if not c then
      return
    end
    local updated, err = comments.reopen(c.id, c.workspace_id)
    if not updated then
      util.notify("Reopen failed: " .. tostring(err), vim.log.levels.WARN)
    end
  end, map_opts)

  vim.keymap.set("n", "d", function()
    local c = focused_comment(st)
    if not c then
      return
    end
    local cur_float = comment_float.current()
    if cur_float and cur_float.comment_id == c.id then
      comment_float.close({ restore_focus = false })
    end
    local updated, err = comments.dismiss(c.id, c.workspace_id)
    if not updated then
      util.notify("Dismiss failed: " .. tostring(err), vim.log.levels.WARN)
    end
  end, map_opts)

  local function close_self()
    M.close(st.tab)
  end
  vim.keymap.set("n", "q", close_self, map_opts)
  vim.keymap.set("n", "<Esc>", close_self, map_opts)
end

function M.enable()
  bind_hooks()
end

---@return table|nil
function M.open()
  ensure_hooks()
  local tab = vim.api.nvim_get_current_tabpage()
  local st = docks[tab]
  if st and is_valid_win_in_tab(st.win, tab) then
    render_dock(st)
    vim.api.nvim_set_current_win(st.win)
    return st
  end

  local origin_win = vim.api.nvim_get_current_win()
  local buf = create_dock_buf(tab)
  vim.cmd(string.format("botright %dvsplit", DOCK_WIDTH))
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, buf)
  vim.w[win].pide_panel = true
  vim.wo[win].winfixbuf = true
  vim.wo[win].winfixwidth = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  -- Multi-line extmark line_hl_group highlights the full record instead of single-line cursorline.
  vim.wo[win].cursorline = false
  vim.wo[win].wrap = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].winbar = " Comments "

  st = {
    tab = tab,
    win = win,
    buf = buf,
    origin_win = origin_win,
    entries = {},
    selected_idx = 1,
    target_mode = (st and st.target_mode) or "active",
    target_thread_id = st and st.target_thread_id or nil,
  }
  docks[tab] = st
  bind_dock_keys(st)
  render_dock(st)
  views.refresh_winbars(tab)
  return st
end

---@param tabpage? integer
---@param opts? { restore_focus?: boolean }
---@return boolean
function M.close(tabpage, opts)
  opts = opts or {}
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local st = docks[tab]
  if not st then
    return false
  end
  local origin = st.origin_win
  if is_valid_win_in_tab(st.win, tab) and #vim.api.nvim_tabpage_list_wins(tab) > 1 then
    pcall(vim.api.nvim_win_close, st.win, true)
  end
  st.win = nil
  if opts.restore_focus ~= false and origin and is_valid_win_in_tab(origin, tab) then
    pcall(vim.api.nvim_set_current_win, origin)
  end
  views.refresh_winbars(tab)
  return true
end

---@return table|nil
function M.toggle()
  local tab = vim.api.nvim_get_current_tabpage()
  local st = docks[tab]
  if st and is_valid_win_in_tab(st.win, tab) then
    M.close(tab)
    return nil
  end
  return M.open()
end

---@return table|nil
function M.current()
  local tab = vim.api.nvim_get_current_tabpage()
  local st = docks[tab]
  if st and is_valid_win_in_tab(st.win, tab) then
    return st
  end
  return nil
end

function M.refresh()
  refresh_open_docks()
end

---@param th table|nil
---@return string
function M.winbar_segment(th)
  local ws_id = (th and th.ws_id) or resolve_ws_id()
  local count = ws_id and #comments.list(ws_id, { include_dismissed = false }) or 0
  return string.format("%%0@v:lua.require'pide.comment_dock'._click_toggle@Comments(%d)%%X", count)
end

-- Statusline `%@` click handlers receive `(minwid, clicks, button, mods)`; discard them.
function M._click_toggle()
  M.toggle()
end

function M.reset()
  if comment_unsub then
    comment_unsub()
    comment_unsub = nil
  end
  if dispatch_unsub then
    dispatch_unsub()
    dispatch_unsub = nil
  end
  if thread_unsub then
    thread_unsub()
    thread_unsub = nil
  end
  if tab_unsub then
    tab_unsub()
    tab_unsub = nil
  end
  if dock_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, dock_augroup)
    dock_augroup = nil
  end
  for tab, st in pairs(docks) do
    M.close(tab, { restore_focus = false })
    if st.buf and vim.api.nvim_buf_is_valid(st.buf) then
      pcall(vim.api.nvim_buf_delete, st.buf, { force = true })
    end
  end
  docks = {}
end

return M
