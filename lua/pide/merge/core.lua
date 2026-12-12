--- Core Merge validation, target Workspace planning, preview, and landing delegation.
local config = require("pide.config")
local merge_compare = require("pide.merge.wizard_compare")
local merge_execute = require("pide.merge.execute")
local merge_format = require("pide.merge.format")
local merge_lineage = require("pide.merge.lineage")
local merge_sources = require("pide.merge.sources")
local synthesizer = require("pide.merge.synthesizer")
local thread = require("pide.thread")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

M.MIN_SOURCES_ERR = "Merge requires at least 2 source Threads; use Fork for a single Thread"
M.CROSS_PROJECT_ERR = "Cross-project Merge is not supported"
M.TARGET_REQUIRED_ERR = "Cross-workspace Merge requires selecting an existing target Workspace"
  .. " or creating a new Managed Workspace"
M.READ_ONLY_ERR = "read_only"

local function thread_project_id(th)
  local ws = workspace.get(th.ws_id)
  return (ws and ws.project_id) or th.project_id
end

---@param project_id string
---@return table[]
function M.project_workspaces(project_id)
  local out = {}
  if type(project_id) ~= "string" or project_id == "" then
    return out
  end
  for _, ws in ipairs(workspace.list()) do
    if ws.project_id == project_id then
      table.insert(out, ws)
    end
  end
  return out
end

---@param project_id string
---@return table[]
function M.project_threads(project_id)
  local out = {}
  if type(project_id) ~= "string" or project_id == "" then
    return out
  end
  for _, th in ipairs(thread.list()) do
    if thread_project_id(th) == project_id then
      table.insert(out, th)
    end
  end
  return out
end

local function validate_existing_target(target_ws_id, project_id)
  local target_ws = workspace.get(target_ws_id)
  if not target_ws then
    return nil, "unknown target workspace: " .. tostring(target_ws_id)
  end
  if target_ws.project_id ~= project_id then
    return nil, M.CROSS_PROJECT_ERR
  end
  if workspace.is_read_only(target_ws) then
    return nil, M.READ_ONLY_ERR
  end
  return target_ws, nil
end

local function resolve_managed_source_root(validation, cm)
  if type(cm.source_root) == "string" and cm.source_root ~= "" then
    local pid, err = workspace.project_id(cm.source_root)
    if not pid then
      return nil, err or "invalid managed workspace source_root"
    end
    if pid ~= validation.project_id then
      return nil, M.CROSS_PROJECT_ERR
    end
    return cm.source_root, nil
  end

  local project_wss = M.project_workspaces(validation.project_id)
  for _, ws in ipairs(project_wss) do
    if ws.kind == "default" then
      return ws.root, nil
    end
  end
  if project_wss[1] then
    return project_wss[1].root, nil
  end
  local first_ws = validation.sources[1] and workspace.get(validation.sources[1].ws_id) or nil
  if first_ws then
    return first_ws.root, nil
  end
  return nil, "unable to determine source repository root for Managed Workspace"
end

---@param source_ids string[]
---@param opts? { target_ws_id?: string }
---@return table|nil, string|nil
function M.validate_sources(source_ids, opts)
  opts = opts or {}
  if type(source_ids) ~= "table" then
    return nil, M.MIN_SOURCES_ERR
  end

  local sources = {}
  local deduped_ids = {}
  local seen_ids = {}
  for _, raw_id in ipairs(source_ids) do
    if type(raw_id) == "string" and raw_id ~= "" and not seen_ids[raw_id] then
      seen_ids[raw_id] = true
      local th = thread.get(raw_id)
      if not th then
        return nil, "unknown thread: " .. raw_id
      end
      table.insert(sources, th)
      table.insert(deduped_ids, raw_id)
    end
  end

  if #sources < 2 then
    return nil, M.MIN_SOURCES_ERR
  end

  local project_id = nil
  local ws_ids = {}
  local seen_ws = {}
  for _, th in ipairs(sources) do
    local pid = thread_project_id(th)
    if type(pid) ~= "string" or pid == "" then
      return nil, "source thread has no project_id: " .. th.id
    end
    if project_id == nil then
      project_id = pid
    elseif pid ~= project_id then
      return nil, M.CROSS_PROJECT_ERR
    end
    if not seen_ws[th.ws_id] then
      seen_ws[th.ws_id] = true
      table.insert(ws_ids, th.ws_id)
    end
  end

  if opts.target_ws_id ~= nil then
    local _, target_err = validate_existing_target(opts.target_ws_id, project_id)
    if target_err then
      return nil, target_err
    end
  end

  return {
    sources = sources,
    source_ids = deduped_ids,
    project_id = project_id,
    ws_ids = ws_ids,
    same_workspace = #ws_ids == 1,
    shared_ws_id = #ws_ids == 1 and ws_ids[1] or nil,
  },
    nil
end

---@param sources_or_validation table
---@param opts? { target_ws_id?: string, create_managed?: table }
---@return table|nil, string|nil
function M.plan_target(sources_or_validation, opts)
  opts = opts or {}
  local validation = sources_or_validation
  local val_err = nil
  if
    type(validation) ~= "table"
    or type(validation.sources) ~= "table"
    or type(validation.project_id) ~= "string"
  then
    if type(validation) == "table" then
      local has_source_ref = false
      for _, item in ipairs(validation) do
        if type(item) == "table" and type(item.thread_id) == "string" then
          has_source_ref = true
          break
        end
      end
      if has_source_ref then
        validation, val_err = merge_sources.validate_source_refs(validation)
      else
        local ids = {}
        for _, item in ipairs(validation) do
          if type(item) == "table" and type(item.id) == "string" then
            table.insert(ids, item.id)
          elseif type(item) == "string" then
            table.insert(ids, item)
          end
        end
        validation, val_err = M.validate_sources(ids)
      end
    else
      validation, val_err = M.validate_sources(validation)
    end
  end
  if not validation then
    return nil, val_err
  end

  if opts.target_ws_id ~= nil then
    local ws, err = validate_existing_target(opts.target_ws_id, validation.project_id)
    if not ws then
      return nil, err
    end
    return { mode = "existing", validation = validation, workspace = ws }, nil
  end

  if type(opts.create_managed) == "table" then
    local cm = opts.create_managed
    local source_root, root_err = resolve_managed_source_root(validation, cm)
    if not source_root then
      return nil, root_err
    end
    local base_ref = util.non_empty(type(cm.base_ref) == "string" and vim.trim(cm.base_ref) or nil)
    if base_ref then
      local sha, sha_err = workspace.resolve_commit_sha(source_root, base_ref)
      if not sha then
        return nil, sha_err
      end
    end
    return {
      mode = "managed",
      validation = validation,
      source_root = source_root,
      spec = cm,
      project_id = validation.project_id,
    },
      nil
  end

  if validation.same_workspace then
    local ws, err = validate_existing_target(validation.shared_ws_id, validation.project_id)
    if not ws then
      return nil, err
    end
    return { mode = "existing", validation = validation, workspace = ws }, nil
  end

  return nil, M.TARGET_REQUIRED_ERR
end

local function materialize_target(plan)
  if plan.mode == "existing" then
    return plan.workspace, nil
  end
  local cm = plan.spec
  local created, create_err = workspace.create_managed({
    source_root = plan.source_root,
    name = cm.name,
    branch = cm.branch,
    base_ref = cm.base_ref,
    worktree_base = cm.worktree_base,
    path = cm.path,
    silent = cm.silent,
  })
  if not created then
    return nil, create_err
  end
  if created.project_id ~= plan.project_id then
    return nil, M.CROSS_PROJECT_ERR
  end
  if workspace.is_read_only(created) then
    return nil, M.READ_ONLY_ERR
  end
  return created, nil
end

---@param sources_or_validation table
---@param opts? { target_ws_id?: string, create_managed?: table }
---@return boolean, string|nil
function M.validate_target(sources_or_validation, opts)
  local plan, err = M.plan_target(sources_or_validation, opts)
  return plan ~= nil, err
end

---@param sources_or_validation table
---@param opts? { target_ws_id?: string, create_managed?: table }
---@return table|nil, string|nil
function M.resolve_target_workspace(sources_or_validation, opts)
  local plan, err = M.plan_target(sources_or_validation, opts)
  if not plan then
    return nil, err
  end
  return materialize_target(plan)
end

local function default_merge_title(sources)
  local parts = {}
  for i = 1, math.min(2, #sources) do
    table.insert(parts, sources[i].title or sources[i].id)
  end
  local suffix = #sources > 2 and string.format(" +%d", #sources - 2) or ""
  local raw = "Merge: " .. table.concat(parts, " + ") .. suffix
  if #raw > 56 then
    return raw:sub(1, 53) .. "..."
  end
  return raw
end

--- Resolve `(provider, model, thinking)` keeping `(provider, model)` strictly paired as one unit.
---@param sources table[]
---@param opts? { provider?: string, model?: string, thinking?: string }
---@return { provider: string|nil, model: string|nil, thinking: string|nil }
function M.default_model_config(sources, opts)
  opts = opts or {}
  local first = (type(sources) == "table" and sources[1]) or {}
  local cfg = config.get().agent or {}

  local opt_model = util.non_empty(opts.model)
  local opt_provider = util.non_empty(opts.provider)
  local cfg_model = util.non_empty(cfg.model)
  local cfg_provider = util.non_empty(cfg.provider)
  local first_model = util.non_empty(first.model)
  local first_provider = util.non_empty(first.provider)

  local provider, model
  if opt_model then
    model = opt_model
    provider = opt_provider
  elseif cfg_model then
    model = cfg_model
    provider = opt_provider or cfg_provider
  elseif first_model then
    model = first_model
    provider = opt_provider or first_provider
  else
    model = nil
    provider = opt_provider or cfg_provider or first_provider
  end

  local thinking = util.non_empty(opts.thinking)
    or util.non_empty(cfg.thinking)
    or util.non_empty(first.thinking)
  return {
    provider = provider,
    model = model,
    thinking = thinking,
  }
end

---@param child table
---@return boolean, string|nil
function M.open_merged_thread(child)
  local cur_ws = workspace.current()
  if not cur_ws or cur_ws.id ~= child.ws_id then
    local switched, switch_err = workspace.switch(child.ws_id)
    if not switched then
      return false, switch_err
    end
  end
  local _, open_err = ui.open_thread(child.id)
  if open_err then
    return false, open_err
  end
  return true, nil
end

---@class PideMergePreviewOpts
---@field source_ids? string[]
---@field source_refs? table[]
---@field validation? table
---@field lineage_analysis? table
---@field comparison? table
---@field target_ws_id? string
---@field create_managed? table
---@field provider? string
---@field model? string
---@field thinking? string
---@field skip_pi_summary? boolean
---@field summary_timeout_ms? integer
---@field summary_command? string|string[]
---@field silent? boolean

local function resolve_lineage_analysis(validation, opts)
  if type(opts.lineage_analysis) == "table" then
    return opts.lineage_analysis, nil
  end
  local input = validation.source_refs and validation or validation.source_ids
  return merge_lineage.analyze_lineage(input)
end

---@param opts PideMergePreviewOpts
---@return table|nil, string|nil
function M.prepare_preview(opts)
  opts = opts or {}
  local plan, target_err =
    M.plan_target(opts.validation or opts.source_refs or opts.source_ids, opts)
  if not plan then
    return nil, target_err
  end

  local validation = plan.validation
  local model_cfg = M.default_model_config(validation.sources, opts)
  local lineage_analysis, lineage_err = resolve_lineage_analysis(validation, opts)
  if not lineage_analysis then
    return nil, lineage_err
  end
  validation = lineage_analysis.validation or validation
  local comparison = opts.comparison or merge_compare.build_comparison(lineage_analysis)
  local bundle = merge_format.collect_bundle(validation.sources, {
    lineage_analysis = lineage_analysis,
    comparison = comparison,
  })
  local first_ws = workspace.get(validation.sources[1].ws_id)
  local summary = synthesizer.generate_summary(bundle, {
    provider = model_cfg.provider,
    model = model_cfg.model,
    thinking = model_cfg.thinking,
    timeout_ms = opts.summary_timeout_ms,
    command = opts.summary_command,
    skip_pi = opts.skip_pi_summary == true,
    cwd = first_ws and first_ws.root or nil,
  })

  if summary.fallback and not opts.silent then
    util.notify(
      "Merge summary fell back to template: " .. tostring(summary.fallback_reason),
      vim.log.levels.INFO
    )
  end

  return {
    plan = plan,
    validation = validation,
    lineage_analysis = lineage_analysis,
    comparison = comparison,
    bundle = bundle,
    summary = summary,
    provider = model_cfg.provider,
    model = model_cfg.model,
    thinking = model_cfg.thinking,
  },
    nil
end

---@class PideMergeOpts
---@field source_ids? string[]
---@field source_refs? table[]
---@field validation? table
---@field lineage_analysis? table
---@field comparison? table
---@field target_ws_id? string
---@field create_managed? table
---@field title? string
---@field backend? string
---@field landing_mode? "physical_fork"|"fresh_handoff"
---@field assumptions? string[]
---@field excluded_items? table[]
---@field provider? string
---@field model? string
---@field thinking? string
---@field summary_text? string
---@field summary_metadata? table
---@field bundle? table
---@field skip_pi_summary? boolean
---@field summary_timeout_ms? integer
---@field summary_command? string|string[]
---@field silent? boolean
---@field before_open? fun(child: table)
---@field open_tab? boolean

---@param opts PideMergeOpts
---@return table|nil, string|nil, table|nil
function M.merge_threads(opts)
  opts = opts or {}
  local plan, validation, lineage_analysis, comparison, bundle, summary_res
  local final_summary_text, metadata, provider, model, thinking

  if type(opts.summary_text) == "string" and vim.trim(opts.summary_text) ~= "" then
    local target_err, lineage_err
    plan, target_err = M.plan_target(opts.validation or opts.source_refs or opts.source_ids, opts)
    if not plan then
      return nil, target_err, nil
    end
    validation = plan.validation
    local model_cfg = M.default_model_config(validation.sources, opts)
    provider, model, thinking = model_cfg.provider, model_cfg.model, model_cfg.thinking
    lineage_analysis, lineage_err = resolve_lineage_analysis(validation, opts)
    if not lineage_analysis then
      return nil, lineage_err, nil
    end
    validation = lineage_analysis.validation or validation
    comparison = opts.comparison or merge_compare.build_comparison(lineage_analysis)
    bundle = opts.bundle
      or merge_format.collect_bundle(validation.sources, {
        lineage_analysis = lineage_analysis,
        comparison = comparison,
      })
    final_summary_text = vim.trim(opts.summary_text)
    metadata = opts.summary_metadata and vim.deepcopy(opts.summary_metadata)
      or merge_format.build_template_summary(bundle)
    metadata.included_summary = final_summary_text
    summary_res = {
      text = final_summary_text,
      source = "edited",
      fallback = false,
      fallback_reason = nil,
      metadata = metadata,
    }
  else
    local preview, preview_err = M.prepare_preview(opts)
    if not preview then
      return nil, preview_err, nil
    end
    plan = preview.plan
    validation = preview.validation
    lineage_analysis = preview.lineage_analysis
    comparison = preview.comparison
    bundle = preview.bundle
    summary_res = preview.summary
    final_summary_text = summary_res.text
    metadata = summary_res.metadata
    provider, model, thinking = preview.provider, preview.model, preview.thinking
  end

  local target_ws, res_err = materialize_target(plan)
  if not target_ws then
    return nil, res_err, nil
  end

  local child, exec_err, merge_record = merge_execute.execute({
    analysis = lineage_analysis,
    validation = validation,
    comparison = comparison,
    bundle = bundle,
    target_ws = target_ws,
    title = opts.title or default_merge_title(validation.sources),
    summary_text = final_summary_text,
    summary_res = summary_res,
    source_refs = metadata.source_refs,
    backend = opts.backend,
    landing_mode = opts.landing_mode,
    assumptions = opts.assumptions,
    excluded_items = opts.excluded_items,
    provider = provider,
    model = model,
    thinking = thinking,
  })
  if not child then
    return nil, exec_err, nil
  end

  if type(opts.before_open) == "function" then
    opts.before_open(child)
  end

  if opts.open_tab ~= false then
    local ok_open, open_err = M.open_merged_thread(child)
    if not ok_open then
      return child,
        open_err,
        {
          target_workspace = target_ws,
          summary = summary_res,
          bundle = bundle,
          merge_record = merge_record,
        }
    end
  end

  return child,
    nil,
    {
      target_workspace = target_ws,
      summary = summary_res,
      bundle = bundle,
      merge_record = merge_record,
    }
end

return M
