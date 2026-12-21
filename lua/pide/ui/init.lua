--- Public UI facade orchestrating tabs, dual-buffer Thread views, docks, view stack, and floats.
local buffers = require("pide.ui.buffers")
local list = require("pide.ui.list")
local panel = require("pide.ui.panel")
local citations = require("pide.ui.citations")
local composer_context = require("pide.ui.composer_context")
local extension_ui = require("pide.ui.extension_ui")
local floats = require("pide.ui.floats")
local nav = require("pide.ui.nav")
local plan_dispatch = require("pide.ui.plan_dispatch")
local plan_view = require("pide.ui.plan_view")
local selection_ask = require("pide.ui.selection_ask")
local send_keys = require("pide.ui.send_keys")
local shelf = require("pide.ui.shelf")
local subagent_create = require("pide.ui.subagent_create")
local tab_session = require("pide.ui.tab_session")
local tabline = require("pide.ui.tabline")
local thread_actions = require("pide.ui.thread_actions")
local thread_manage = require("pide.ui.thread_manage")
local thread_tree = require("pide.ui.thread_tree")
local ui_actions = require("pide.ui.actions")
local ui_attachments = require("pide.ui.attachments")
local view_stack = require("pide.ui.view_stack")
local views = require("pide.ui.views")

local M = {}

thread_actions.set_open_plan(plan_view.open)
thread_actions.set_open_subagent(function(opts)
  return M.open_subagent_create(opts)
end)
thread_actions.set_save_extension_editor(extension_ui.save_active_editor)
thread_manage.set_nav_resolver(nav.focused_selected_thread_id)
thread_tree.set_open_subagent(function(opts)
  return M.open_subagent_create(opts)
end)
extension_ui.configure({
  is_thread_visible = views.is_thread_visible,
  current_thread_windows = views.current_thread_windows,
  active_thread_id = views.active_thread_id,
  resolve_active_thread = tabline.resolve_active_thread,
  refresh_winbars = views.refresh_winbars,
  on_before_tab_switch = tabline.on_before_switch,
  on_after_tab_switch = tabline.on_after_switch,
  get_buffers = buffers.get_buffers,
  composer_text = buffers.composer_text,
  set_composer_text = buffers.set_composer_text,
})
views.set_extension_hooks({
  status_segment = extension_ui.status_segment,
  title_suffix = extension_ui.title_suffix,
  on_before_close_overlays = extension_ui.dismiss_local_dialogs,
})
tabline.set_extension_hooks({
  title_suffix = extension_ui.title_suffix,
})
buffers.set_extension_hooks({
  sync_widgets = extension_ui.sync_widgets,
})

function M.enable()
  tabline.enable()
  extension_ui.enable()
end

function M.reset()
  extension_ui.reset()
  ui_actions.reset()
  plan_view.reset()
  thread_tree.reset()
  view_stack.reset()
  shelf.reset()
  nav.reset()
  floats.reset()
  views.reset()
  tabline.reset()
  thread_actions.reset()
  buffers.reset()
  tab_session.reset()
end

M.configure_actions = ui_actions.configure
M.on_tab_closed = tab_session.on_tab_closed
M.prune_invalid_tabs = tab_session.prune_invalid_tabs
M.parse_uri = tab_session.parse_uri
M._render_tabline = tabline.render
M.format_workspace_status = tabline.format_workspace_status
M._click_tab = tabline._click_tab
M._click_thread_chip = tabline._click_thread_chip

-- Statusline `%@` click handlers receive `(minwid, clicks, button, mods)`; discard them.
function M._click_more_menu()
  return ui_actions.invoke("open_more_menu")
end

function M._click_model_picker()
  return ui_actions.invoke("open_model_picker")
end

function M._click_queue_shelf()
  return shelf.toggle()
end

function M._click_shelf_page(arg)
  local page = arg == 2 and "background" or "queue"
  return shelf.switch_page(page)
end

function M._click_comments()
  return ui_actions.invoke("toggle_comments")
end

function M._click_attachments()
  return M.open_image_picker()
end

function M._click_composer_refs()
  return M.open_composer_context_manage()
end

function M._click_extension_ui()
  return extension_ui.open_pending_ui_request()
end

function M._click_pr_status()
  return ui_actions.invoke("open_pr_status")
end

local function copy_tab_entry(entry)
  if type(entry) ~= "table" then
    return nil
  end
  local snap = {}
  for k, v in pairs(entry) do
    if type(v) ~= "function" then
      snap[k] = type(v) == "table" and vim.deepcopy(v) or v
    end
  end
  return snap
end

local function copy_panel_snapshot(st)
  if type(st) ~= "table" then
    return nil
  end
  return {
    win = st.win,
    buf = st.buf,
    page = st.page,
  }
end

M.open_thread = tabline.open_thread
M.fork_and_open = tabline.fork_and_open
M.activate_tab = tabline.activate_tab

---@param ws_id? string
---@return integer|nil, table|nil
function M.active_tab(ws_id)
  local idx, entry = tabline.active_tab(ws_id)
  return idx, copy_tab_entry(entry)
end

---@param ws_id? string
---@return table[]
function M.list_tabs(ws_id)
  local out = {}
  for _, entry in ipairs(tabline.list_tabs(ws_id)) do
    table.insert(out, copy_tab_entry(entry))
  end
  return out
end

M.cycle_tab = tabline.cycle_tab
M.active_ws_id = tabline.active_ws_id
M.resolve_active_thread = tabline.resolve_active_thread
M.register_file_tab = tabline.register_file_tab
M.register_diff_tab = tabline.register_diff_tab
M.set_active_diff_tab = tabline.set_active_diff_tab
M.set_active_tab_index = tabline.set_active_index
M.on_before_tab_switch = tabline.on_before_switch
M.on_after_tab_switch = tabline.on_after_switch

M.active_thread_id = views.active_thread_id
M.current_thread_windows = views.current_thread_windows
M.is_thread_visible = views.is_thread_visible
M.refresh_winbars = views.refresh_winbars
M.sync_composer = buffers.sync_composer_from_thread
M.send_command = thread_actions.send_command
M.open_pending_ui_request = extension_ui.open_pending_ui_request
M.save_active_extension_editor = extension_ui.save_active_editor
M.extension_status_segment = extension_ui.status_segment

---@param path string
---@param opts? { thread_id?: string }
---@return table|nil, string|nil
function M.attach_image(path, opts)
  opts = opts or {}
  local th = tabline.resolve_active_thread({ thread_id = opts.thread_id })
  if not th then
    return nil, "no active Pide Thread"
  end
  return ui_attachments.attach(th.id, path)
end

---@param thread_id? string
---@return table|nil, string|nil
function M.open_image_picker(thread_id)
  local th = tabline.resolve_active_thread({ thread_id = thread_id })
  return ui_attachments.open_picker(th and th.id or nil)
end

---@param thread_id? string
---@return table|nil, string|nil
function M.open_composer_context_file(thread_id)
  local th = tabline.resolve_active_thread({ thread_id = thread_id })
  return composer_context.open_file_picker(th and th.id or nil)
end

---@param thread_id? string
---@return table|nil, string|nil
function M.open_composer_context_buffer(thread_id)
  local th = tabline.resolve_active_thread({ thread_id = thread_id })
  return composer_context.open_buffer_picker(th and th.id or nil)
end

---@param thread_id? string
---@return table|nil, string|nil
function M.open_composer_context_diagnostics(thread_id)
  local th = tabline.resolve_active_thread({ thread_id = thread_id })
  return composer_context.open_diagnostics_picker(th and th.id or nil)
end

---@param thread_id? string
---@return table|nil, string|nil
function M.open_composer_context_git_diff(thread_id)
  local th = tabline.resolve_active_thread({ thread_id = thread_id })
  return composer_context.open_git_diff_picker(th and th.id or nil)
end

---@param thread_id? string
---@return table|nil, string|nil
function M.open_composer_context_manage(thread_id)
  local th = tabline.resolve_active_thread({ thread_id = thread_id })
  return composer_context.open_manage_picker(th and th.id or nil)
end

M.composer_context = {
  scan_workspace_files = composer_context.scan_workspace_files,
  collect_normal_buffers = composer_context.collect_normal_buffers,
  collect_diagnostics = composer_context.collect_diagnostics,
  collect_live_updates = composer_context.collect_live_updates,
  add_file = composer_context.add_file,
  add_buffer = composer_context.add_buffer,
  add_diagnostics = composer_context.add_diagnostics,
  add_git_diff = composer_context.add_git_diff,
  open_file_picker = composer_context.open_file_picker,
  open_buffer_picker = composer_context.open_buffer_picker,
  open_diagnostics_picker = composer_context.open_diagnostics_picker,
  open_git_diff_picker = composer_context.open_git_diff_picker,
  open_manage_picker = composer_context.open_manage_picker,
  open_message_context_preview = composer_context.open_message_context_preview,
}

M.extract_citations = citations.extract
M.open_selection_ask = selection_ask.open
M.capture_selection_ref = selection_ask.capture_ref
M.build_task_package = subagent_create.build_task_package
M.open_subagent_create = subagent_create.open
M.open_subagent_fanout = subagent_create.open_fanout
M.open_split_skill = thread_actions.open_split_skill
M.open_thread_tree = thread_tree.open
M.toggle_thread_tree = thread_tree.toggle
M.open_plan_view = plan_view.open
M.toggle_plan_view = plan_view.toggle
M.open_plan_review = plan_view.open_review
M.build_plan_item_create_opts = plan_dispatch.build_create_opts
M.build_plan_fanout_opts = plan_dispatch.build_fanout_opts
M.open_plan_item_dispatch = plan_dispatch.open_item
M.dispatch_unblocked_plan_steps = plan_dispatch.dispatch_unblocked

---@param tab? integer
---@return table|nil
function M.current_plan_view(tab)
  local st = plan_view.current(tab)
  if not st then
    return nil
  end
  return {
    thread_id = st.thread_id,
    revision = st.revision,
    frame = st.frame and {
      win = st.frame.win,
      buf = st.frame.buf,
      kind = st.frame.kind,
    } or nil,
    row_by_id = st.row_by_id and vim.deepcopy(st.row_by_id) or nil,
    rows_by_line = st.rows_by_line and vim.deepcopy(st.rows_by_line) or nil,
  }
end

---@param tab? integer
---@return table|nil
function M.current_thread_tree(tab)
  local st = thread_tree.current(tab)
  if not st then
    return nil
  end
  return {
    frame = st.frame and {
      win = st.frame.win,
      buf = st.frame.buf,
      kind = st.frame.kind,
    } or nil,
    row_by_key = st.row_by_key and vim.deepcopy(st.row_by_key) or nil,
    nodes_by_row = st.nodes_by_row and vim.deepcopy(st.nodes_by_row) or nil,
  }
end

M.open_nav = nav.open_nav
M.toggle_nav = nav.toggle_nav
M.close_nav = nav.close_nav
M.open_thread_search = nav.open_search
M.selected_nav_thread_id = nav.selected_thread_id
M.rename_thread = thread_manage.rename_thread
M.delete_thread = thread_manage.delete_thread

---@param tab? integer
---@return table|nil
function M.current_nav(tab)
  return copy_panel_snapshot(nav.current_nav(tab))
end

M.is_nav_open = nav.is_nav_open

---@param fn fun(ev: { kind: "nav"|"shelf", open: boolean, tab: integer })
---@return fun() unsubscribe
function M.on_nav_toggle(fn)
  local unsub_nav = nav.on_toggle(fn)
  local unsub_shelf = shelf.on_toggle(fn)
  return function()
    unsub_nav()
    unsub_shelf()
  end
end

---@param opts? { page?: "queue"|"background" }
---@return table|nil, string|nil
function M.open_queue_shelf(opts)
  local st, err = shelf.open(opts or { page = "queue" })
  if not st then
    return nil, err
  end
  return copy_panel_snapshot(st), nil
end

---@return table|nil
function M.open_background_shelf()
  return copy_panel_snapshot(shelf.open_background())
end

M.close_queue_shelf = shelf.close

---@param opts? { page?: "queue"|"background" }
---@return table|nil, string|nil
function M.toggle_queue_shelf(opts)
  local st, err = shelf.toggle(opts)
  if not st then
    return nil, err
  end
  return copy_panel_snapshot(st), nil
end

---@param page? "queue"|"background"
---@param tab? integer
---@return table|nil, string|nil
function M.switch_shelf_page(page, tab)
  local st, err = shelf.switch_page(page, tab)
  if not st then
    return nil, err
  end
  return copy_panel_snapshot(st), nil
end

---@param tab? integer
---@return table|nil
function M.current_queue_shelf(tab)
  return copy_panel_snapshot(shelf.current(tab))
end

M.current_shelf = M.current_queue_shelf
M.current_shelf_page = shelf.current_page
M.push_view = view_stack.push_view
M.pop_view = view_stack.pop_view
M.drop_view_frame = view_stack.drop_frame
M.top_view = view_stack.top
M.view_stack_depth = view_stack.depth

M.buffers = {
  get_buffers = buffers.get_buffers,
  get_stats = buffers.get_stats,
  on_ts_degraded = buffers.on_ts_degraded,
  composer_text = buffers.composer_text,
  set_composer_text = buffers.set_composer_text,
  prepend_history = buffers.prepend_history,
  append_stream_delta = buffers.append_stream_delta,
}

M.floats = {
  open = floats.open,
  open_anchored = floats.open_anchored,
  open_picker = floats.open_picker,
  open_input = floats.open_input,
  close_overlays = views.close_floating_overlays,
  leave_insert = floats.leave_insert,
  active_floats = floats.active_floats,
}

M.send_keys = {
  resolve = send_keys.resolve,
  resolve_or_default = send_keys.resolve_or_default,
  format_hint = send_keys.format_hint,
  bind_composer = send_keys.bind_composer,
  parse_command_args = send_keys.parse_command_args,
}

M.create_scratch_buf = panel.create_scratch_buf
M.bind_buf_keys = panel.bind_buf_keys

M.panel = {
  register = panel.register,
  open = panel.open,
  close = panel.close,
  toggle = panel.toggle,
  current = panel.current,
  reset = panel.reset,
  on_toggle = panel.on_toggle,
}

M.list = {
  move_cursor = list.move_cursor,
  move_cursor_line = list.move_cursor_line,
  clamp_index = list.clamp_index,
  render_readonly = list.render_readonly,
  highlight_range = list.highlight_range,
  sorted_keys = list.sorted_keys,
}

return M
