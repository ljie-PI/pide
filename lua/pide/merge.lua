--- Public Handoff Merge facade orchestrating core workflow, format contract, and wizard UI.
local merge_core = require("pide.merge_core")
local merge_format = require("pide.merge_format")
local merge_wizard = require("pide.merge_wizard")

local M = {}

M.MIN_SOURCES_ERR = merge_core.MIN_SOURCES_ERR
M.CROSS_PROJECT_ERR = merge_core.CROSS_PROJECT_ERR
M.TARGET_REQUIRED_ERR = merge_core.TARGET_REQUIRED_ERR
M.READ_ONLY_ERR = merge_core.READ_ONLY_ERR

M.project_workspaces = merge_core.project_workspaces
M.project_threads = merge_core.project_threads
M.validate_sources = merge_core.validate_sources
M.plan_target = merge_core.plan_target
M.validate_target = merge_core.validate_target
M.resolve_target_workspace = merge_core.resolve_target_workspace
M.default_model_config = merge_core.default_model_config
M.open_merged_thread = merge_core.open_merged_thread
M.prepare_preview = merge_core.prepare_preview
M.merge_threads = merge_core.merge_threads

M.SECTIONS = merge_format.SECTIONS
M.has_required_sections = merge_format.has_required_sections

M.WIZARD_BANNER = merge_wizard.BANNER
M.open_wizard = merge_wizard.open
M.current_wizard = merge_wizard.current
M.save_active_editor = merge_wizard.save_active_editor
M.reset_wizard = merge_wizard.reset
M.reset = merge_wizard.reset

return M
