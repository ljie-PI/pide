--- Editable main-area Plan view (`pide://plan/<thread_id>`) over `view_stack`.
local floats = require("pide.ui.floats")
local list = require("pide.ui.list")
local panel = require("pide.ui.panel")
local plan_dispatch = require("pide.ui.plan_dispatch")
local tabline = require("pide.ui.tabline")
local thread = require("pide.thread")
local util = require("pide.util")
local view_stack = require("pide.ui.view_stack")
local views = require("pide.ui.views")
local workspace = require("pide.workspace")

local M = {}

local EDITABLE_STATUSES = { "pending", "in_progress", "done", "dropped" }
local EMPTY_PLAN_HINT =
  "  (no plan yet — press g to set goal, a to add item, A to add loose item)"

local open_views = {}
local listeners_bound = false
local listener_disposables = util.new_disposables()

local function is_view_visible(st)
  return st ~= nil
    and st.frame ~= nil
    and st.frame.win ~= nil
    and st.frame.buf ~= nil
    and vim.api.nvim_win_is_valid(st.frame.win)
    and vim.api.nvim_buf_is_valid(st.frame.buf)
    and vim.api.nvim_win_get_buf(st.frame.win) == st.frame.buf
end

local function build_winbar(th, plan)
  local tid = th and th.id or ""
  local title = th and (th.title or th.id) or ""
  local rev = plan and plan.revision or 0
  local keys_hint = "g goal · a/A add · e edit · c done · x status · b deps"
    .. " · m move · d del · s/S subagent · q back"
  return string.format(
    " pide://plan/%s · %s · rev=%d · %s ",
    util.escape_statusline(tid),
    util.escape_statusline(title),
    rev,
    keys_hint
  )
end

local function nearest_item_row(rows_by_line, prev_row)
  local rows = list.sorted_keys(rows_by_line)
  if #rows == 0 then
    return nil
  end
  if prev_row then
    for _, row in ipairs(rows) do
      if row >= prev_row then
        return row
      end
    end
    return rows[#rows]
  end
  return rows[1]
end

local function render_state(st, focus_id)
  if not st or not st.frame or not vim.api.nvim_buf_is_valid(st.frame.buf) then
    return
  end
  local th = thread.get(st.thread_id)
  if not th then
    return
  end
  local plan = thread.get_plan(st.thread_id)
  local visible = is_view_visible(st)
  local prev_row = visible and vim.api.nvim_win_get_cursor(st.frame.win)[1] or nil
  local prev_entry = prev_row and st.rows_by_line[prev_row] or nil
  local wanted_id = focus_id or (prev_entry and prev_entry.id) or nil

  local lines, meta = thread.transcript_format.format_plan_lines(plan, {
    detailed = true,
    title = th.title or th.id,
    empty_hint = EMPTY_PLAN_HINT,
  })
  st.rows_by_line = meta.rows_by_line
  st.row_by_id = meta.row_by_id
  st.revision = plan and plan.revision or 0

  util.write_readonly_lines(st.frame.buf, lines)

  local winbar = build_winbar(th, plan)
  if st.frame.win_opts then
    st.frame.win_opts.winbar = winbar
  end
  if visible then
    vim.wo[st.frame.win].winbar = winbar
    local target_row = (wanted_id and st.row_by_id[wanted_id])
      or nearest_item_row(st.rows_by_line, prev_row)
    if target_row then
      pcall(vim.api.nvim_win_set_cursor, st.frame.win, { target_row, 0 })
    end
  end
end

local function refresh_for_thread(thread_id)
  for tab, st in pairs(open_views) do
    if
      vim.api.nvim_tabpage_is_valid(tab)
      and st.frame
      and vim.api.nvim_buf_is_valid(st.frame.buf)
    then
      if not thread_id or st.thread_id == thread_id then
        render_state(st)
      end
    else
      open_views[tab] = nil
    end
  end
end

local function ensure_live_refresh()
  if listeners_bound then
    return
  end
  listener_disposables.add(thread.on_event(function(ev)
    if not ev then
      return
    end
    if ev.type == "plan_changed" or ev.type == "thread_renamed" then
      local function refresh()
        refresh_for_thread(ev.thread_id)
      end
      if vim.in_fast_event() then
        vim.schedule(refresh)
      else
        refresh()
      end
    elseif ev.type == "thread_deleted" then
      local function close_deleted()
        local doomed = {}
        for tab, st in pairs(open_views) do
          if st.thread_id == ev.thread_id then
            open_views[tab] = nil
            table.insert(doomed, { tab = tab, frame = st.frame })
          end
        end
        for _, item in ipairs(doomed) do
          if vim.api.nvim_tabpage_is_valid(item.tab) and item.frame then
            if view_stack.top(item.tab) == item.frame then
              view_stack.pop_view(item.tab)
            else
              view_stack.drop_frame(item.tab, item.frame)
            end
          end
        end
      end
      if vim.in_fast_event() then
        vim.schedule(close_deleted)
      else
        close_deleted()
      end
    end
  end))
  listeners_bound = true
end

local function focused_entry(st)
  if not is_view_visible(st) then
    return nil
  end
  local row = vim.api.nvim_win_get_cursor(st.frame.win)[1]
  return st.rows_by_line[row]
end

local function move_selection(st, delta)
  if not is_view_visible(st) then
    return
  end
  list.move_cursor(st.frame.win, list.sorted_keys(st.rows_by_line), delta)
end

local function check_writable(st)
  local th = thread.get(st.thread_id)
  if not th then
    util.notify("Unknown Thread: " .. tostring(st.thread_id), vim.log.levels.WARN)
    return nil
  end
  if workspace.is_read_only(th.ws_id) then
    util.notify("Workspace is read-only", vim.log.levels.WARN)
    return nil
  end
  return th
end

local function parse_title_and_completion(text)
  local raw_title, raw_completion = text:match("^(.-)|(.*)$")
  if raw_title then
    local title = vim.trim(raw_title)
    local completion = vim.trim(raw_completion)
    return title, completion ~= "" and completion or nil
  end
  return vim.trim(text), nil
end

local function parse_blocked_by(text)
  local out = {}
  local seen = {}
  for token in tostring(text or ""):gmatch("[^,]+") do
    local id = vim.trim(token)
    if id ~= "" and not seen[id] then
      seen[id] = true
      table.insert(out, id)
    end
  end
  return out
end

local function apply_plan_mutation(st, expected_rev, mutate_fn, fallback_focus_id)
  if not check_writable(st) then
    return nil, "read_only"
  end
  local cur_plan = thread.get_plan(st.thread_id)
  local draft = cur_plan and vim.deepcopy(cur_plan) or thread.new_plan({})
  local next_focus, mut_err = mutate_fn(draft)
  if mut_err then
    util.notify("Plan update failed: " .. tostring(mut_err), vim.log.levels.WARN)
    return nil, mut_err
  end
  local saved, err = thread.set_plan(st.thread_id, draft, {
    expected_revision = expected_rev,
    source = "ui",
  })
  if not saved then
    util.notify("Plan update failed: " .. tostring(err), vim.log.levels.WARN)
    return nil, err
  end
  render_state(st, next_focus or fallback_focus_id)
  return saved, nil
end

local function current_revision(st)
  local cur_plan = thread.get_plan(st.thread_id)
  return cur_plan and cur_plan.revision or 0
end

local function edit_goal(st)
  if not check_writable(st) then
    return
  end
  local cur_plan = thread.get_plan(st.thread_id)
  local expected_rev = cur_plan and cur_plan.revision or 0
  floats.open_input({
    relative = "editor",
    title = "Edit Plan Goal",
    initial = cur_plan and cur_plan.goal or "",
    allow_empty = true,
    on_submit = function(text)
      apply_plan_mutation(st, expected_rev, function(draft)
        draft.goal = text
        return nil, nil
      end)
    end,
  })
end

local function add_item(st, loose)
  if not check_writable(st) then
    return
  end
  local expected_rev = current_revision(st)
  floats.open_input({
    relative = "editor",
    title = loose and "Add Loose Item (title | completion)" or "Add Plan Item (title | completion)",
    on_submit = function(text)
      local title, completion = parse_title_and_completion(text)
      if title == "" then
        util.notify("Plan item title cannot be empty", vim.log.levels.WARN)
        return
      end
      apply_plan_mutation(st, expected_rev, function(draft)
        local id = thread.next_plan_item_id(draft, { loose = loose == true })
        local bucket = loose and draft.loose or draft.items
        table.insert(bucket, {
          id = id,
          title = title,
          completion = completion,
          status = "pending",
          blocked_by = {},
          run_id = nil,
          thread_id = nil,
          steps = {},
        })
        return id, nil
      end)
    end,
  })
end

local function require_selected_item(st)
  if not check_writable(st) then
    return nil, nil
  end
  local entry = focused_entry(st)
  if not entry then
    util.notify("No plan item selected", vim.log.levels.WARN)
    return nil, nil
  end
  return entry, current_revision(st)
end

local function mutate_selected_item(st, fn, opts)
  opts = opts or {}
  local entry = opts.entry
  local expected_rev = opts.expected_rev
  if not entry then
    entry, expected_rev = require_selected_item(st)
    if not entry then
      return nil, "no_selection"
    end
  elseif expected_rev == nil then
    expected_rev = current_revision(st)
  end
  return apply_plan_mutation(st, expected_rev, function(draft)
    local item, bucket, idx = thread.find_plan_item(draft, entry.id)
    if not item or not bucket or not idx then
      return nil, "plan item not found: " .. entry.id
    end
    local mut_err = fn(draft, item, bucket, idx)
    if mut_err then
      return nil, mut_err
    end
    return entry.id, nil
  end, entry.id)
end

local function edit_item(st)
  local entry, expected_rev = require_selected_item(st)
  if not entry then
    return
  end
  local cur_item = entry.item
  local initial = cur_item.title or ""
  if type(cur_item.completion) == "string" and vim.trim(cur_item.completion) ~= "" then
    initial = initial .. " | " .. cur_item.completion
  end
  floats.open_input({
    relative = "editor",
    title = string.format("Edit Item [%s] (title | completion)", entry.id),
    initial = initial,
    on_submit = function(text)
      local title, completion = parse_title_and_completion(text)
      if title == "" then
        util.notify("Plan item title cannot be empty", vim.log.levels.WARN)
        return
      end
      mutate_selected_item(st, function(_, target)
        target.title = title
        target.completion = completion
      end, { entry = entry, expected_rev = expected_rev })
    end,
  })
end

local function edit_completion(st)
  local entry, expected_rev = require_selected_item(st)
  if not entry then
    return
  end
  floats.open_input({
    relative = "editor",
    title = string.format("Edit Completion [%s]", entry.id),
    initial = entry.item.completion or "",
    allow_empty = true,
    on_submit = function(text)
      mutate_selected_item(st, function(_, target)
        target.completion = text ~= "" and text or nil
      end, { entry = entry, expected_rev = expected_rev })
    end,
  })
end

local function edit_status(st)
  local entry, expected_rev = require_selected_item(st)
  if not entry then
    return
  end
  local items = {}
  for _, status in ipairs(EDITABLE_STATUSES) do
    local mark = thread.PLAN_STATUS_MARKS[status] or " "
    local active = status == entry.item.status and " *" or ""
    table.insert(items, {
      id = status,
      label = string.format("[%s] %s%s", mark, status, active),
    })
  end
  floats.open_picker({
    title = string.format("Set Status [%s]", entry.id),
    footer = "j/k move · Enter apply · Esc close",
    items = items,
    on_select = function(choice)
      mutate_selected_item(st, function(_, target)
        target.status = choice.id
      end, { entry = entry, expected_rev = expected_rev })
    end,
  })
end

local function edit_blocked_by(st)
  local entry, expected_rev = require_selected_item(st)
  if not entry then
    return
  end
  local initial = table.concat(entry.item.blocked_by or {}, ", ")
  floats.open_input({
    relative = "editor",
    title = string.format("Edit blocked_by [%s] (comma-separated IDs)", entry.id),
    initial = initial,
    allow_empty = true,
    on_submit = function(text)
      local deps = parse_blocked_by(text)
      mutate_selected_item(st, function(_, target)
        target.blocked_by = deps
      end, { entry = entry, expected_rev = expected_rev })
    end,
  })
end

local function move_item_bucket(st)
  mutate_selected_item(st, function(draft, _, bucket, idx)
    local src = bucket == "items" and draft.items or draft.loose
    local dst = bucket == "items" and draft.loose or draft.items
    table.insert(dst, table.remove(src, idx))
  end)
end

local function prune_dependency(items_list, removed_id)
  for _, item in ipairs(items_list or {}) do
    if type(item.blocked_by) == "table" and #item.blocked_by > 0 then
      local kept = {}
      for _, dep_id in ipairs(item.blocked_by) do
        if dep_id ~= removed_id then
          table.insert(kept, dep_id)
        end
      end
      item.blocked_by = kept
    end
  end
end

local function remove_item(st)
  mutate_selected_item(st, function(draft, item, bucket, idx)
    local src = bucket == "items" and draft.items or draft.loose
    table.remove(src, idx)
    prune_dependency(draft.items, item.id)
    prune_dependency(draft.loose, item.id)
  end)
end

local function dispatch_selected_item(st)
  local entry = require_selected_item(st)
  if not entry then
    return
  end
  plan_dispatch.open_item(st.thread_id, entry.id)
end

local function dispatch_unblocked_items(st)
  if not check_writable(st) then
    return
  end
  plan_dispatch.dispatch_unblocked(st.thread_id)
end

local function bind_plan_keys(st, tab)
  local function back()
    view_stack.pop_view(tab)
  end
  panel.bind_buf_keys(st.frame.buf, {
    {
      "j",
      function()
        move_selection(st, 1)
      end,
      desc = "Next plan item",
    },
    {
      "<Down>",
      function()
        move_selection(st, 1)
      end,
      desc = "Next plan item",
    },
    {
      "k",
      function()
        move_selection(st, -1)
      end,
      desc = "Previous plan item",
    },
    {
      "<Up>",
      function()
        move_selection(st, -1)
      end,
      desc = "Previous plan item",
    },
    {
      "g",
      function()
        edit_goal(st)
      end,
      desc = "Edit plan goal",
    },
    {
      "a",
      function()
        add_item(st, false)
      end,
      desc = "Add structured plan item",
    },
    {
      "A",
      function()
        add_item(st, true)
      end,
      desc = "Add loose plan item",
    },
    {
      "e",
      function()
        edit_item(st)
      end,
      desc = "Edit selected plan item",
    },
    {
      "c",
      function()
        edit_completion(st)
      end,
      desc = "Edit selected item completion",
    },
    {
      "x",
      function()
        edit_status(st)
      end,
      desc = "Set selected item status",
    },
    {
      "b",
      function()
        edit_blocked_by(st)
      end,
      desc = "Edit selected item blocked_by",
    },
    {
      "m",
      function()
        move_item_bucket(st)
      end,
      desc = "Move item between items and loose",
    },
    {
      "d",
      function()
        remove_item(st)
      end,
      desc = "Remove selected plan item",
    },
    {
      "s",
      function()
        dispatch_selected_item(st)
      end,
      desc = "Dispatch selected plan item to subagent",
    },
    {
      "S",
      function()
        dispatch_unblocked_items(st)
      end,
      desc = "Dispatch all unblocked plan items in parallel",
    },
    { "q", back, desc = "Back to previous view" },
    { "<Esc>", back, desc = "Back to previous view" },
  })
end

---@param opts? { thread_id?: string }
---@return table|nil, string|nil
function M.open(opts)
  opts = opts or {}
  local th = tabline.resolve_active_thread({ thread_id = opts.thread_id })
  if not th then
    util.notify("No active Thread for Plan view", vim.log.levels.WARN)
    return nil, "no active thread"
  end

  local tab = vim.api.nvim_get_current_tabpage()
  local existing = open_views[tab]
  local top = view_stack.top(tab)
  if existing and top == existing.frame and is_view_visible(existing) then
    existing.thread_id = th.id
    render_state(existing)
    vim.api.nvim_set_current_win(existing.frame.win)
    return existing, nil
  end

  ensure_live_refresh()

  local st = {
    thread_id = th.id,
    revision = 0,
    rows_by_line = {},
    row_by_id = {},
    frame = nil,
  }

  local plan = thread.get_plan(th.id)
  st.frame = view_stack.push_view({
    kind = "plan",
    name = "pide://plan/" .. th.id,
    filetype = "markdown",
    winbar = build_winbar(th, plan),
    cursorline = true,
    number = false,
    wrap = false,
    on_pop = function()
      if open_views[tab] == st then
        open_views[tab] = nil
      end
    end,
  })
  open_views[tab] = st
  render_state(st)
  bind_plan_keys(st, tab)
  return st, nil
end

---@param opts? { thread_id?: string }
---@return table|nil, string|nil
function M.toggle(opts)
  opts = opts or {}
  local tab = vim.api.nvim_get_current_tabpage()
  local existing = open_views[tab]
  local top = view_stack.top(tab)
  if
    existing
    and top == existing.frame
    and is_view_visible(existing)
    and (not opts.thread_id or existing.thread_id == opts.thread_id)
  then
    view_stack.pop_view(tab)
    return nil, nil
  end
  return M.open(opts)
end

---@param tab? integer
---@return table|nil
function M.current(tab)
  local t = tab or vim.api.nvim_get_current_tabpage()
  local st = open_views[t]
  if is_view_visible(st) then
    return st
  end
  return nil
end

local function tag_plan_buffer(buf, ws, thread_id)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  vim.b[buf].pide_source_type = "plan"
  vim.b[buf].pide_ws_id = ws.id
  if thread_id then
    vim.b[buf].pide_plan_thread_id = thread_id
  end
  if vim.bo[buf].filetype == "" then
    vim.bo[buf].filetype = "markdown"
  end
end

local function is_plan_doc_rel_path(rel)
  if type(rel) ~= "string" or rel:match("^%.pide/plans/.+%.md$") == nil then
    return false
  end
  for seg in rel:gmatch("[^/]+") do
    if seg == ".." or seg == "." then
      return false
    end
  end
  return true
end

local function load_plan_doc_buffer(ws, abs_path, thread_id)
  local real_path = util.normalize_path(abs_path)
  local rel_path = workspace.relative_path(ws.root, real_path)
  if not is_plan_doc_rel_path(rel_path) then
    return nil,
      "plan doc path must stay inside .pide/plans/*.md: " .. tostring(rel_path or abs_path)
  end
  if vim.fn.filereadable(real_path) == 0 then
    return nil, "plan doc not found: " .. real_path
  end

  local cur_ws = workspace.current()
  if not cur_ws or cur_ws.id ~= ws.id then
    local switched, switch_err = workspace.switch(ws.id)
    if not switched then
      return nil, switch_err
    end
  end

  local opened
  if views.current_thread_windows() ~= nil or view_stack.depth() > 0 then
    local buf = vim.fn.bufadd(real_path)
    vim.fn.bufload(buf)
    tag_plan_buffer(buf, ws, thread_id)
    local idx = tabline.register_file_tab(ws.id, buf)
    if idx then
      tabline.activate_tab(idx, ws.id)
    else
      views.show_file(buf)
    end
    workspace.refresh_external_changes({ real_path }, { silent = true })
    opened = { win = vim.api.nvim_get_current_win(), buf = buf }
  else
    local res, err = workspace.open_file_safely(real_path)
    if not res then
      return nil, err
    end
    tag_plan_buffer(res.buf, ws, thread_id)
    tabline.register_file_tab(ws.id, res.buf)
    opened = res
  end

  return {
    win = opened.win,
    buf = opened.buf,
    path = real_path,
    rel_path = rel_path,
    thread_id = thread_id,
  },
    nil
end

local function collect_plan_doc_candidates(ws, active_th)
  local threads_by_path = {}
  for _, th in ipairs(thread.list(ws.id)) do
    local p = thread.plan_doc_path(th.id)
    if p then
      threads_by_path[util.normalize_path(p)] = th
    end
  end

  local plans_dir = ws.root .. "/.pide/plans"
  local files = vim.fn.isdirectory(plans_dir) == 1
      and vim.fn.globpath(plans_dir, "*.md", false, true)
    or {}
  table.sort(files)

  local candidates = {}
  for _, path in ipairs(files) do
    local norm = util.normalize_path(path)
    local th = threads_by_path[norm]
    local rel = workspace.relative_path(ws.root, norm) or vim.fn.fnamemodify(norm, ":t")
    local is_active = active_th ~= nil and th ~= nil and th.id == active_th.id
    local label = th
        and string.format("%s (%s)%s", th.title or th.id, rel, is_active and " *" or "")
      or rel
    table.insert(candidates, {
      path = norm,
      rel_path = rel,
      thread_id = th and th.id or nil,
      is_active = is_active,
      label = label,
    })
  end

  table.sort(candidates, function(a, b)
    if a.is_active ~= b.is_active then
      return a.is_active
    end
    return a.rel_path < b.rel_path
  end)
  return candidates
end

---@param opts? { thread_id?: string, path?: string }
---@return table|nil, string|nil
function M.open_review(opts)
  opts = opts or {}
  local ws = workspace.current()

  if type(opts.path) == "string" and vim.trim(opts.path) ~= "" then
    local target_ws = ws or workspace.find_workspace_for_path(opts.path)
    if not target_ws then
      util.notify("No active workspace for Plan review", vim.log.levels.WARN)
      return nil, "no active workspace"
    end
    local abs = util.resolve_path(target_ws.root, opts.path)
    local res, err = load_plan_doc_buffer(target_ws, abs, opts.thread_id)
    if not res then
      util.notify("Open Plan doc failed: " .. tostring(err), vim.log.levels.WARN)
    end
    return res, err
  end

  if type(opts.thread_id) == "string" and vim.trim(opts.thread_id) ~= "" then
    local arg = vim.trim(opts.thread_id)
    local th = thread.get(arg)
    if th then
      local target_ws = workspace.get(th.ws_id) or ws
      if not target_ws then
        util.notify("No workspace found for Thread: " .. arg, vim.log.levels.WARN)
        return nil, "unknown workspace"
      end
      if th.plan ~= nil and not workspace.is_read_only(target_ws.id) then
        thread.sync_plan_doc(th.id)
      end
      local abs_path = thread.plan_doc_path(th.id)
      if not abs_path or vim.fn.filereadable(abs_path) == 0 then
        util.notify("No plan doc found for Thread: " .. (th.title or th.id), vim.log.levels.WARN)
        return nil, "no plan doc"
      end
      local res, err = load_plan_doc_buffer(target_ws, abs_path, th.id)
      if not res then
        util.notify("Open Plan doc failed: " .. tostring(err), vim.log.levels.WARN)
      end
      return res, err
    end
    if ws then
      local fallback = arg:match("%.md$") and arg or (arg .. ".md")
      local candidate = ws.root .. "/.pide/plans/" .. fallback
      if vim.fn.filereadable(candidate) == 1 then
        local res, err = load_plan_doc_buffer(ws, candidate, nil)
        if not res then
          util.notify("Open Plan doc failed: " .. tostring(err), vim.log.levels.WARN)
        end
        return res, err
      end
    end
    util.notify("Unknown Thread or Plan doc: " .. arg, vim.log.levels.WARN)
    return nil, "unknown thread: " .. arg
  end

  if not ws then
    util.notify("No active workspace for Plan review", vim.log.levels.WARN)
    return nil, "no active workspace"
  end

  local active_th = tabline.resolve_active_thread()
  if
    active_th
    and active_th.ws_id == ws.id
    and active_th.plan ~= nil
    and not workspace.is_read_only(ws.id)
  then
    thread.sync_plan_doc(active_th.id)
  end

  local candidates = collect_plan_doc_candidates(ws, active_th)
  if #candidates == 0 then
    util.notify("No plan doc found in workspace (.pide/plans/)", vim.log.levels.WARN)
    return nil, "no plan doc"
  end

  if #candidates == 1 then
    local only = candidates[1]
    local res, err = load_plan_doc_buffer(ws, only.path, only.thread_id)
    if not res then
      util.notify("Open Plan doc failed: " .. tostring(err), vim.log.levels.WARN)
    end
    return res, err
  end

  return floats.open_picker({
    title = "Open Plan Doc for Review",
    footer = "j/k move · Enter open · Esc close",
    items = candidates,
    on_select = function(choice)
      local res, err = load_plan_doc_buffer(ws, choice.path, choice.thread_id)
      if not res then
        util.notify("Open Plan doc failed: " .. tostring(err), vim.log.levels.WARN)
      end
    end,
  }),
    nil
end

function M.reset()
  listener_disposables.dispose()
  listeners_bound = false
  open_views = {}
end

return M
