--- Public facade and lifecycle orchestrator for the `[C-<id>]` comments domain.
local comment_anchors = require("pide.comments.anchors")
local comment_dispatch = require("pide.comments.dispatch")
local comment_dock = require("pide.comments.dock")
local comment_fanout = require("pide.comments.fanout")
local comment_float = require("pide.comments.float")
local comment_relocate = require("pide.comments.relocate")
local comment_state = require("pide.comments.state")
local comment_subagent = require("pide.comments.subagent")
local protocol = require("pide.comments.protocol")

local M = {}

M.protocol = {
  build_dedupe_key = protocol.build_dedupe_key,
  format_batch_prompt = protocol.format_batch_prompt,
  parse_comment_replies = protocol.parse_comment_replies,
  parse_turn_comment_refs = protocol.parse_turn_comment_refs,
  split_batches_by_origin = protocol.split_batches_by_origin,
}

M.fanout = {
  WORKSPACE_MODES = comment_fanout.WORKSPACE_MODES,
  ISOLATION_REASONS = comment_fanout.ISOLATION_REASONS,
  normalize_relative_path = comment_fanout.normalize_relative_path,
  resolve_workspaces = comment_fanout.resolve_workspaces,
  map_comment = comment_fanout.map_comment,
  evaluate_isolation_policy = comment_fanout.evaluate_isolation_policy,
  build_review_closure = comment_fanout.build_review_closure,
}

M.configure = comment_state.configure
M.relative_path = comment_state.relative_path
M.copy_range = comment_state.copy_range

M.inflight_status = comment_state.inflight_status
M.runtime_status = comment_state.runtime_status
M.is_sendable = comment_state.is_sendable
M.create_comment = comment_state.create_comment
M.create_reviewer_finding = comment_state.create_reviewer_finding
M.import_pr_review_comment = comment_state.import_pr_review_comment
M.find_by_remote = comment_state.find_by_remote
M.edit_draft = comment_state.edit_draft
M.set_follow_up = comment_state.set_follow_up
M.append_message = comment_state.append_message
M.toggle_selected = comment_state.toggle_selected
M.record_agent_reply = comment_state.record_agent_reply
M.rollback_dispatch = comment_state.rollback_dispatch
M.mark_sent = comment_state.mark_sent
M.set_resolved = comment_state.set_resolved
M.reopen = comment_state.reopen
M.dismiss = comment_state.dismiss
M.batch_update_relocations = comment_state.batch_update_relocations
M.update_relocation = comment_state.update_relocation
M.get = comment_state.get
M.get_by_origin = comment_state.get_by_origin
M.list = comment_state.list
M.find_at_line = comment_state.find_at_line
M.restore_workspace = comment_state.restore_workspace
M.index_state = comment_state.index_state
M.on_change = comment_state.on_change

M.send_comments = comment_dispatch.send_comments
M.on_status_change = comment_dispatch.on_status_change

M.dispatch_subagent = comment_subagent.dispatch_subagent
M.get_review_closure = comment_subagent.get_review_closure
M.jump_to_subagent_thread = comment_subagent.jump_to_subagent_thread
M.jump_to_execution_worktree = comment_subagent.jump_to_execution_worktree
M.on_subagent_status_change = comment_subagent.on_status_change

M.relocate_comment = comment_relocate.relocate_comment
M.relocate_file = comment_relocate.relocate_file
M.relocate_workspace = comment_relocate.relocate_workspace
M.relocate_comments = comment_relocate.relocate_workspace

M.refresh_anchors = comment_anchors.refresh_buffer
M.refresh_all_anchors = comment_anchors.refresh_all
M.get_anchor_extmarks = comment_anchors.get_extmarks

M.open_at_cursor = comment_float.open_at_cursor
M.open_view = comment_float.open_view
M.open_editor = comment_float.open_editor
M.close_float = comment_float.close
M.current_float = comment_float.current
M.save_active_editor = comment_float.save_active

M.open_dock = comment_dock.open
M.close_dock = comment_dock.close
M.toggle_dock = comment_dock.toggle
M.current_dock = comment_dock.current
M.refresh_dock = comment_dock.refresh
M.on_dock_toggle = comment_dock.on_toggle
M.winbar_segment = comment_dock.winbar_segment
M._click_toggle = comment_dock._click_toggle

---@param tab? integer
---@return boolean
function M.is_dock_open(tab)
  return comment_dock.current(tab) ~= nil
end

function M.enable()
  comment_anchors.enable()
  comment_relocate.enable()
  comment_dispatch.enable()
  comment_subagent.enable()
  comment_dock.enable()
end

function M.reset()
  comment_float.reset()
  comment_dock.reset()
  comment_subagent.reset()
  comment_dispatch.reset()
  comment_relocate.reset()
  comment_anchors.reset()
  comment_state.reset()
end

return M
