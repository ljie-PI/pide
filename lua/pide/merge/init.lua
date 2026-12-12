--- Public Merge facade orchestrating core workflow, lineage analysis, source refs, and wizard UI.
local merge_compare = require("pide.merge.wizard_compare")
local merge_core = require("pide.merge.core")
local merge_execute = require("pide.merge.execute")
local merge_handoff = require("pide.merge.handoff")
local merge_lineage = require("pide.merge.lineage")
local merge_sources = require("pide.merge.sources")
local merge_wizard = require("pide.merge.wizard")

local M = {}

M.MIN_SOURCES_ERR = merge_core.MIN_SOURCES_ERR
M.CROSS_PROJECT_ERR = merge_core.CROSS_PROJECT_ERR
M.TARGET_REQUIRED_ERR = merge_core.TARGET_REQUIRED_ERR
M.READ_ONLY_ERR = merge_core.READ_ONLY_ERR
M.ATTACHMENT_KINDS = merge_sources.ATTACHMENT_KINDS

M.project_workspaces = merge_core.project_workspaces
M.project_threads = merge_core.project_threads
M.validate_sources = merge_core.validate_sources
M.source_ref_key = merge_sources.source_key
M.validate_attachment = merge_sources.validate_attachment
M.normalize_source_ref = merge_sources.normalize_source_ref
M.normalize_source_refs = merge_sources.normalize_source_refs
M.validate_source_refs = merge_sources.validate_source_refs
M.parse_session_lineage = merge_lineage.parse_session
M.list_session_branches = merge_lineage.list_branch_leaves
M.trace_session_path = merge_lineage.trace_path
M.compute_lineage_lcp = merge_lineage.compute_lcp
M.group_lineage_sources = merge_lineage.group_sources
M.analyze_lineage = merge_lineage.analyze_lineage
M.build_comparison = merge_compare.build_comparison
M.plan_target = merge_core.plan_target
M.validate_target = merge_core.validate_target
M.resolve_target_workspace = merge_core.resolve_target_workspace
M.default_model_config = merge_core.default_model_config
M.open_merged_thread = merge_core.open_merged_thread
M.prepare_preview = merge_core.prepare_preview
M.build_merge_record = merge_execute.build_merge_record
M.merge_threads = merge_core.merge_threads
M.HANDOFF_ARTIFACT_PATH = merge_handoff.HANDOFF_ARTIFACT_PATH
M.SIDE_WORKSPACE_DENIED = merge_handoff.SIDE_WORKSPACE_DENIED
M.build_handoff_package = merge_handoff.build_handoff_package
M.format_handoff_context = merge_handoff.format_handoff_context
M.parse_side_workspace_request = merge_handoff.parse_side_workspace_request
M.handoff_to_worktree = merge_handoff.handoff_to_worktree
M.request_side_workspace = merge_handoff.request_side_workspace

M.WIZARD_BANNER = merge_wizard.BANNER
M.open_wizard = merge_wizard.open
M.current_wizard = merge_wizard.current
M.save_active_editor = merge_wizard.save_active_editor
M.reset_wizard = merge_wizard.reset
M.enable = merge_handoff.enable

function M.reset()
  merge_handoff.reset()
  merge_wizard.reset()
end

return M
