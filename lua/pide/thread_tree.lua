--- Minimal read-only Thread Tree view (`<leader>at`, `pide://tree/<id>`) over `view_stack`.
local tabline = require("pide.tabline")
local thread = require("pide.thread")
local thread_actions = require("pide.thread_actions")
local thread_fork = require("pide.thread_fork")
local ui_actions = require("pide.ui_actions")
local util = require("pide.util")
local view_stack = require("pide.view_stack")
local workspace = require("pide.workspace")

local M = {}

local MAX_HISTORY_ENTRIES = 20
local MAX_SNIPPET_LEN = 64

local open_trees = {}
local thread_event_unsub = nil

local function snippet(text, max_len)
  local clean = vim.trim((tostring(text or "")):gsub("%s+", " "))
  if clean == "" then
    return "(empty)"
  end
  local limit = max_len or MAX_SNIPPET_LEN
  if #clean > limit then
    return clean:sub(1, limit - 3) .. "..."
  end
  return clean
end

local function last_message_by_role(th, role)
  local msgs = th.messages or {}
  for i = #msgs, 1, -1 do
    if msgs[i] and msgs[i].role == role then
      return msgs[i]
    end
  end
  return nil
end

local function format_model(th)
  local model = th.model or "pi"
  if th.provider and th.provider ~= "" then
    model = th.provider .. "/" .. model
  end
  if th.thinking and th.thinking ~= "" then
    model = model .. " (" .. th.thinking .. ")"
  end
  return model
end

local function project_threads(ws)
  local out = {}
  for _, th in ipairs(thread.list()) do
    local same_project = ws.project_id and th.project_id == ws.project_id
    if same_project or th.ws_id == ws.id then
      table.insert(out, th)
    end
  end
  return out
end

local function format_thread_line(prefix, th, is_current)
  local marker = is_current and "★" or "●"
  local msg_count = #(th.messages or {})
  local origin = th.origin or "new"
  local parent_info = ""
  if th.parent_id then
    parent_info = " · parent:" .. th.parent_id
    if th.fork_entry_id then
      parent_info = parent_info .. "@" .. th.fork_entry_id
    end
  end
  local suffix = is_current and "  (current)" or ""
  return string.format(
    "%s%s %s [%s] · %d msgs · origin:%s%s%s",
    prefix,
    marker,
    th.title,
    th.status or "idle",
    msg_count,
    origin,
    parent_info,
    suffix
  )
end

local function append_preview_lines(lines, indent, node)
  if node.kind == "thread" then
    local th = node.thread
    local last_user = last_message_by_role(th, "user")
    local last_asst = last_message_by_role(th, "assistant")
    table.insert(
      lines,
      string.format(
        "%s[preview] status: %s · origin: %s · model: %s",
        indent,
        th.status or "idle",
        th.origin or "new",
        format_model(th)
      )
    )
    table.insert(
      lines,
      string.format(
        "%s[preview] parent_id: %s · fork_entry_id: %s",
        indent,
        th.parent_id or "(root)",
        th.fork_entry_id or "(none)"
      )
    )
    table.insert(
      lines,
      string.format(
        "%s[preview] last user: %s",
        indent,
        last_user and snippet(last_user.text, 72) or "(none)"
      )
    )
    table.insert(
      lines,
      string.format(
        "%s[preview] last assistant: %s",
        indent,
        last_asst and snippet(last_asst.text, 72) or "(none)"
      )
    )
    return
  end

  local msg = node.message
  table.insert(
    lines,
    string.format(
      "%s[preview] historical #%d (%s) · entry_id: %s · thread: %s",
      indent,
      node.msg_index,
      msg.role or "message",
      msg.entry_id or "(none)",
      node.thread_id
    )
  )
  table.insert(lines, string.format("%s[preview] %s", indent, snippet(msg.text, 80)))
end

local function build_forest(scoped)
  local by_id = {}
  local children_by_parent = {}
  for _, th in ipairs(scoped) do
    by_id[th.id] = th
  end

  local roots = {}
  for _, th in ipairs(scoped) do
    if th.parent_id and by_id[th.parent_id] then
      children_by_parent[th.parent_id] = children_by_parent[th.parent_id] or {}
      table.insert(children_by_parent[th.parent_id], th)
    else
      table.insert(roots, th)
    end
  end
  return roots, children_by_parent
end

local function collect_history_entries(th)
  local entries = {}
  local msgs = th.messages or {}
  -- Earlier messages before the current leaf render as inspectable Phase-2 history nodes.
  local hist_end = #msgs - 1
  local hist_start = math.max(1, hist_end - MAX_HISTORY_ENTRIES + 1)
  if hist_start > 1 then
    table.insert(entries, { truncated = hist_start - 1 })
  end
  for idx = hist_start, hist_end do
    table.insert(entries, { msg_index = idx, message = msgs[idx] })
  end
  return entries
end

local function append_history_nodes(ctx, th, hist_entries, child_indent, total_children)
  local child_pos = 0
  for _, h in ipairs(hist_entries) do
    child_pos = child_pos + 1
    local is_last = child_pos == total_children
    local branch = child_indent .. (is_last and "└─ " or "├─ ")
    local next_indent = child_indent .. (is_last and "   " or "│  ")
    if h.truncated then
      table.insert(ctx.lines, string.format("%s… (%d earlier entries)", branch, h.truncated))
    else
      local hkey = string.format("history:%s:%d", th.id, h.msg_index)
      local eid_tag = h.message.entry_id and (" (" .. h.message.entry_id .. ")") or ""
      local hnode = {
        key = hkey,
        kind = "history",
        thread_id = th.id,
        msg_index = h.msg_index,
        entry_id = h.message.entry_id,
        is_current = false,
        message = h.message,
        thread = th,
      }
      local hrow = #ctx.lines + 1
      table.insert(
        ctx.lines,
        string.format(
          "%s○ [history] #%d %s: %s%s [Phase 2]",
          branch,
          h.msg_index,
          h.message.role or "message",
          snippet(h.message.text, 48),
          eid_tag
        )
      )
      ctx.nodes_by_row[hrow] = hnode
      ctx.row_by_key[hkey] = hrow
      if ctx.preview_key == hkey then
        append_preview_lines(ctx.lines, next_indent, hnode)
      end
    end
  end
  return child_pos
end

local function append_thread_subtree(ctx, th, prefix, child_indent)
  if ctx.visited[th.id] then
    return
  end
  ctx.visited[th.id] = true

  local is_current = th.id == ctx.active_id
  local key = "thread:" .. th.id
  local node = {
    key = key,
    kind = "thread",
    thread_id = th.id,
    entry_id = thread_fork.resolve_fork_entry_id(th),
    is_current = is_current,
    thread = th,
  }
  local row = #ctx.lines + 1
  table.insert(ctx.lines, format_thread_line(prefix, th, is_current))
  ctx.nodes_by_row[row] = node
  ctx.row_by_key[key] = row

  local child_threads = ctx.children_by_parent[th.id] or {}
  local hist_entries = is_current and collect_history_entries(th) or {}
  local total_children = #hist_entries + #child_threads

  if ctx.preview_key == key then
    local preview_indent = child_indent .. (total_children > 0 and "│  " or "   ")
    append_preview_lines(ctx.lines, preview_indent, node)
  end

  local child_pos = append_history_nodes(ctx, th, hist_entries, child_indent, total_children)
  for _, child in ipairs(child_threads) do
    child_pos = child_pos + 1
    local is_last = child_pos == total_children
    local branch = child_indent .. (is_last and "└─ " or "├─ ")
    local next_indent = child_indent .. (is_last and "   " or "│  ")
    append_thread_subtree(ctx, child, branch, next_indent)
  end
end

local function build_tree_lines(ws, active_id, preview_key)
  local scoped = project_threads(ws)
  local ctx = {
    lines = {
      string.format(
        "Thread Tree · %s  (★ current node · Phase 1: current-node fork only)",
        ws.name or ws.id
      ),
      string.rep("─", 74),
    },
    nodes_by_row = {},
    row_by_key = {},
    active_id = active_id,
    preview_key = preview_key,
    children_by_parent = {},
    visited = {},
  }

  if #scoped == 0 then
    table.insert(ctx.lines, "  (no threads in workspace)")
    return ctx.lines, ctx.nodes_by_row, ctx.row_by_key
  end

  local roots, children_by_parent = build_forest(scoped)
  ctx.children_by_parent = children_by_parent

  for _, root in ipairs(roots) do
    append_thread_subtree(ctx, root, "", "")
  end
  for _, th in ipairs(scoped) do
    if not ctx.visited[th.id] then
      append_thread_subtree(ctx, th, "", "")
    end
  end

  return ctx.lines, ctx.nodes_by_row, ctx.row_by_key
end

local function sorted_rows(nodes_by_row)
  local rows = {}
  for r in pairs(nodes_by_row) do
    table.insert(rows, r)
  end
  table.sort(rows)
  return rows
end

local function is_tree_win_visible(st)
  return st.frame ~= nil
    and st.frame.win ~= nil
    and st.frame.buf ~= nil
    and vim.api.nvim_win_is_valid(st.frame.win)
    and vim.api.nvim_buf_is_valid(st.frame.buf)
    and vim.api.nvim_win_get_buf(st.frame.win) == st.frame.buf
end

local function render_state(st, focus_key)
  if not st.frame or not vim.api.nvim_buf_is_valid(st.frame.buf) then
    return
  end
  local ws = workspace.get(st.ws_id) or workspace.current()
  if not ws then
    return
  end
  local visible = is_tree_win_visible(st)
  local prev_row = visible and vim.api.nvim_win_get_cursor(st.frame.win)[1] or nil
  local prev_node = prev_row and st.nodes_by_row[prev_row] or nil
  local wanted_key = focus_key
    or (prev_node and prev_node.key)
    or ("thread:" .. tostring(st.active_id))

  local lines, nodes_by_row, row_by_key = build_tree_lines(ws, st.active_id, st.preview_key)
  st.nodes_by_row = nodes_by_row
  st.row_by_key = row_by_key

  vim.bo[st.frame.buf].modifiable = true
  vim.api.nvim_buf_set_lines(st.frame.buf, 0, -1, false, lines)
  vim.bo[st.frame.buf].modifiable = false
  vim.bo[st.frame.buf].modified = false

  if visible then
    local target_row = row_by_key[wanted_key] or sorted_rows(nodes_by_row)[1]
    if target_row then
      pcall(vim.api.nvim_win_set_cursor, st.frame.win, { target_row, 0 })
    end
  end
end

local function move_selection(st, delta)
  if not is_tree_win_visible(st) then
    return
  end
  local rows = sorted_rows(st.nodes_by_row)
  if #rows == 0 then
    return
  end
  local cur = vim.api.nvim_win_get_cursor(st.frame.win)[1]
  local idx = 1
  for i, r in ipairs(rows) do
    if r == cur then
      idx = i
      break
    elseif r > cur then
      vim.api.nvim_win_set_cursor(st.frame.win, { delta > 0 and r or rows[math.max(1, i - 1)], 0 })
      return
    end
  end
  local next_idx = ((idx - 1 + delta) % #rows) + 1
  vim.api.nvim_win_set_cursor(st.frame.win, { rows[next_idx], 0 })
end

local function focused_node(st)
  if not is_tree_win_visible(st) then
    return nil
  end
  local row = vim.api.nvim_win_get_cursor(st.frame.win)[1]
  return st.nodes_by_row[row]
end

local function refresh_open_trees()
  for tab, st in pairs(open_trees) do
    if
      vim.api.nvim_tabpage_is_valid(tab)
      and st.frame
      and vim.api.nvim_buf_is_valid(st.frame.buf)
    then
      render_state(st)
    else
      open_trees[tab] = nil
    end
  end
end

local function ensure_live_refresh()
  if thread_event_unsub then
    return
  end
  thread_event_unsub = thread.on_event(function(ev)
    if ev and (ev.type == "status_changed" or ev.type == "thread_created") then
      vim.schedule(refresh_open_trees)
    end
  end)
end

local function bind_tree_keys(st, tab)
  local map_opts = { buffer = st.frame.buf, silent = true, nowait = true }
  -- Never bind `s` (Phase 2 Skill split is out of scope for Phase 1).
  vim.keymap.set("n", "j", function()
    move_selection(st, 1)
  end, vim.tbl_extend("force", map_opts, { desc = "Next tree node" }))
  vim.keymap.set("n", "<Down>", function()
    move_selection(st, 1)
  end, vim.tbl_extend("force", map_opts, { desc = "Next tree node" }))
  vim.keymap.set("n", "k", function()
    move_selection(st, -1)
  end, vim.tbl_extend("force", map_opts, { desc = "Previous tree node" }))
  vim.keymap.set("n", "<Up>", function()
    move_selection(st, -1)
  end, vim.tbl_extend("force", map_opts, { desc = "Previous tree node" }))

  vim.keymap.set("n", "p", function()
    local node = focused_node(st)
    if not node then
      return
    end
    if st.preview_key == node.key then
      st.preview_key = nil
    else
      st.preview_key = node.key
    end
    render_state(st, node.key)
  end, vim.tbl_extend("force", map_opts, { desc = "Toggle node summary preview" }))

  vim.keymap.set("n", "f", function()
    local node = focused_node(st)
    if not node then
      util.notify("No Thread node selected", vim.log.levels.WARN)
      return
    end
    if not node.is_current then
      util.notify(thread_fork.PHASE1_HISTORY_FORK_ERR, vim.log.levels.WARN)
      return
    end
    thread_actions.fork_and_open(node.thread_id)
  end, vim.tbl_extend("force", map_opts, { desc = "Fork from current node" }))

  vim.keymap.set("n", "m", function()
    ui_actions.invoke("open_merge")
  end, vim.tbl_extend("force", map_opts, { desc = "Open Handoff Merge" }))

  local function back()
    view_stack.pop_view(tab)
  end
  vim.keymap.set(
    "n",
    "q",
    back,
    vim.tbl_extend("force", map_opts, { desc = "Back to previous view" })
  )
  vim.keymap.set(
    "n",
    "<Esc>",
    back,
    vim.tbl_extend("force", map_opts, { desc = "Back to previous view" })
  )
end

---@param opts? { thread_id?: string }
---@return table|nil, string|nil
function M.open(opts)
  opts = opts or {}
  local ws = workspace.current()
  if not ws then
    util.notify("No active workspace for Thread Tree", vim.log.levels.WARN)
    return nil, "no active workspace"
  end

  local tab = vim.api.nvim_get_current_tabpage()
  local active_th = tabline.resolve_active_thread({ thread_id = opts.thread_id })
  local active_id = active_th and active_th.id or nil
  local tree_id = active_id or ws.id

  local existing = open_trees[tab]
  local top = view_stack.top(tab)
  if existing and top == existing.frame and is_tree_win_visible(existing) then
    existing.ws_id = ws.id
    existing.active_id = active_id
    render_state(existing, active_id and ("thread:" .. active_id) or nil)
    vim.api.nvim_set_current_win(existing.frame.win)
    return existing, nil
  end

  ensure_live_refresh()

  local st = {
    ws_id = ws.id,
    active_id = active_id,
    preview_key = nil,
    nodes_by_row = {},
    row_by_key = {},
    frame = nil,
  }

  local buf_name = "pide://tree/" .. tree_id
  local winbar = string.format(
    " pide://tree/%s · j/k move · p preview · f fork · m merge · q back ",
    util.escape_statusline(tree_id)
  )
  st.frame = view_stack.push_view({
    kind = "thread_tree",
    name = buf_name,
    winbar = winbar,
    cursorline = true,
    number = false,
    wrap = false,
    on_pop = function()
      if open_trees[tab] == st then
        open_trees[tab] = nil
      end
    end,
  })
  open_trees[tab] = st
  render_state(st, active_id and ("thread:" .. active_id) or nil)
  bind_tree_keys(st, tab)
  return st, nil
end

---@param opts? { thread_id?: string }
---@return table|nil, string|nil
function M.toggle(opts)
  local tab = vim.api.nvim_get_current_tabpage()
  local existing = open_trees[tab]
  if existing and view_stack.top(tab) == existing.frame then
    view_stack.pop_view(tab)
    return nil, nil
  end
  return M.open(opts)
end

---@param tabpage? integer
---@return table|nil
function M.current(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local st = open_trees[tab]
  if st and st.frame and vim.api.nvim_buf_is_valid(st.frame.buf) then
    return st
  end
  return nil
end

function M.reset()
  if thread_event_unsub then
    thread_event_unsub()
    thread_event_unsub = nil
  end
  open_trees = {}
end

return M
