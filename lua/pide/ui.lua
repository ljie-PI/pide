--- Public UI facade orchestrating tabs, dual-buffer Thread views, docks, view stack, and floats.
local buffers = require("pide.buffers")
local floats = require("pide.floats")
local nav = require("pide.nav")
local selection_ask = require("pide.selection_ask")
local send_keys = require("pide.send_keys")
local tab_session = require("pide.tab_session")
local tabline = require("pide.tabline")
local thread_actions = require("pide.thread_actions")
local thread_tree = require("pide.thread_tree")
local ui_actions = require("pide.ui_actions")
local view_stack = require("pide.view_stack")
local views = require("pide.views")

local M = {}

function M.enable()
  tabline.enable()
end

function M.reset()
  ui_actions.reset()
  thread_tree.reset()
  view_stack.reset()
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
M._render_tabline = tabline.render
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
  return nav.toggle_queue_shelf()
end

function M._click_comments()
  return ui_actions.invoke("toggle_comments")
end

M.open_thread = tabline.open_thread
M.fork_and_open = tabline.fork_and_open
M.activate_tab = tabline.activate_tab
M.cycle_tab = tabline.cycle_tab
M.active_ws_id = tabline.active_ws_id
M.resolve_active_thread = tabline.resolve_active_thread
M.register_diff_tab = tabline.register_diff_tab
M.set_active_diff_tab = tabline.set_active_diff_tab
M.set_active_tab_index = tabline.set_active_index
M.on_after_tab_switch = tabline.on_after_switch

M.active_thread_id = views.active_thread_id
M.is_thread_visible = views.is_thread_visible
M.refresh_winbars = views.refresh_winbars
M.sync_composer = buffers.sync_composer_from_thread
M.send_command = thread_actions.send_command
M.open_selection_ask = selection_ask.open
M.open_thread_tree = thread_tree.open
M.toggle_thread_tree = thread_tree.toggle

M.toggle_nav = nav.toggle_nav
M.close_nav = nav.close_nav
M.is_nav_open = nav.is_nav_open
M.on_nav_toggle = nav.on_toggle
M.toggle_queue_shelf = nav.toggle_queue_shelf
M.push_view = view_stack.push_view
M.pop_view = view_stack.pop_view
M.drop_view_frame = view_stack.drop_frame
M.top_view = view_stack.top

M.floats = {
  open = floats.open,
  open_anchored = floats.open_anchored,
  open_picker = floats.open_picker,
  open_input = floats.open_input,
  close_overlays = views.close_floating_overlays,
  leave_insert = floats.leave_insert,
}

M.send_keys = {
  resolve = send_keys.resolve,
  resolve_or_default = send_keys.resolve_or_default,
  is_banned = send_keys.is_banned,
  format_hint = send_keys.format_hint,
  bind_composer = send_keys.bind_composer,
  parse_command_args = send_keys.parse_command_args,
}

return M
