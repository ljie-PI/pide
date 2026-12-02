--- Same-project Handoff Merge validation, target Workspace orchestration, and thread creation.
local merge_summary = require("pide.merge_summary")
local pide = require("pide")
local tabline = require("pide.tabline")
local thread = require("pide.thread")
local thread_store = require("pide.thread_store")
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
  if thread_store.is_workspace_read_only(target_ws.id) then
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

local function normalize_validation(sources_or_validation)
  if
    type(sources_or_validation) == "table"
    and type(sources_or_validation.sources) == "table"
    and type(sources_or_validation.project_id) == "string"
  then
    return sources_or_validation, nil
  end
  if type(sources_or_validation) ~= "table" then
    return nil, M.MIN_SOURCES_ERR
  end
  local ids = {}
  for _, item in ipairs(sources_or_validation) do
    if type(item) == "table" and type(item.id) == "string" then
      table.insert(ids, item.id)
    elseif type(item) == "string" then
      table.insert(ids, item)
    end
  end
  return M.validate_sources(ids)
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
---@return boolean, string|nil
function M.validate_target(sources_or_validation, opts)
  opts = opts or {}
  local validation, val_err = normalize_validation(sources_or_validation)
  if not validation then
    return false, val_err
  end
  if opts.target_ws_id ~= nil then
    local _, err = validate_existing_target(opts.target_ws_id, validation.project_id)
    return err == nil, err
  end
  if type(opts.create_managed) == "table" then
    local source_root, root_err = resolve_managed_source_root(validation, opts.create_managed)
    if not source_root then
      return false, root_err
    end
    local base_ref = opts.create_managed.base_ref
    if type(base_ref) == "string" and vim.trim(base_ref) ~= "" then
      local sha, sha_err =
        util.run_git(source_root, { "rev-parse", "--verify", base_ref .. "^{commit}" })
      if not sha then
        return false, string.format("invalid base_ref %q: %s", base_ref, tostring(sha_err))
      end
    end
    return true, nil
  end
  if validation.same_workspace then
    local _, err = validate_existing_target(validation.shared_ws_id, validation.project_id)
    return err == nil, err
  end
  return false, M.TARGET_REQUIRED_ERR
end

---@param sources_or_validation table
---@param opts? { target_ws_id?: string, create_managed?: table }
---@return table|nil, string|nil
function M.resolve_target_workspace(sources_or_validation, opts)
  opts = opts or {}
  local validation, val_err = normalize_validation(sources_or_validation)
  if not validation then
    return nil, val_err
  end

  if opts.target_ws_id ~= nil then
    return validate_existing_target(opts.target_ws_id, validation.project_id)
  end

  if type(opts.create_managed) == "table" then
    local cm = opts.create_managed
    local source_root, root_err = resolve_managed_source_root(validation, cm)
    if not source_root then
      return nil, root_err
    end
    local created, create_err = workspace.create_managed({
      source_root = source_root,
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
    if created.project_id ~= validation.project_id then
      return nil, M.CROSS_PROJECT_ERR
    end
    if thread_store.is_workspace_read_only(created.id) then
      return nil, M.READ_ONLY_ERR
    end
    return created, nil
  end

  if validation.same_workspace then
    return validate_existing_target(validation.shared_ws_id, validation.project_id)
  end

  return nil, M.TARGET_REQUIRED_ERR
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

local function resolve_model_config(sources, opts)
  local first = sources[1] or {}
  local cfg = pide.config.agent or {}
  local model = opts.model or cfg.model or first.model
  local provider
  if opts.model ~= nil then
    provider = opts.provider
  else
    provider = opts.provider or cfg.provider or first.provider
  end
  local thinking = opts.thinking or cfg.thinking or first.thinking
  return provider, model, thinking
end

---@class PideMergeOpts
---@field source_ids string[]
---@field target_ws_id? string
---@field create_managed? table
---@field title? string
---@field provider? string
---@field model? string
---@field thinking? string
---@field summary_text? string
---@field summary_metadata? table
---@field skip_pi_summary? boolean
---@field summary_timeout_ms? integer
---@field summary_command? string|string[]
---@field open_tab? boolean

---@param opts PideMergeOpts
---@return table|nil, string|nil, table|nil
function M.merge_threads(opts)
  opts = opts or {}
  local validation, val_err = M.validate_sources(opts.source_ids, {
    target_ws_id = opts.target_ws_id,
  })
  if not validation then
    return nil, val_err, nil
  end

  -- Validate target choice, project boundary, and writability before spawning Pi or worktrees.
  local ok_target, target_err = M.validate_target(validation, opts)
  if not ok_target then
    return nil, target_err, nil
  end

  local provider, model, thinking = resolve_model_config(validation.sources, opts)
  local bundle = merge_summary.collect_bundle(validation.sources)

  local summary_res
  local final_summary_text
  local metadata
  if type(opts.summary_text) == "string" and vim.trim(opts.summary_text) ~= "" then
    final_summary_text = vim.trim(opts.summary_text)
    metadata = opts.summary_metadata and vim.deepcopy(opts.summary_metadata)
      or merge_summary.build_template_summary(bundle)
    metadata.included_summary = final_summary_text
    summary_res = {
      text = final_summary_text,
      source = "edited",
      fallback = false,
      fallback_reason = nil,
      metadata = metadata,
    }
  else
    local first_ws = workspace.get(validation.sources[1].ws_id)
    summary_res = merge_summary.generate_summary(bundle, {
      provider = provider,
      model = model,
      thinking = thinking,
      timeout_ms = opts.summary_timeout_ms,
      command = opts.summary_command,
      skip_pi = opts.skip_pi_summary == true,
      cwd = first_ws and first_ws.root or nil,
    })
    final_summary_text = summary_res.text
    metadata = summary_res.metadata
  end

  local target_ws, res_err = M.resolve_target_workspace(validation, opts)
  if not target_ws then
    return nil, res_err, nil
  end

  -- Strictly handoff strategy: never fabricate a shared history prefix (`fork_entry_id = nil`).
  local child, create_err = thread.create({
    ws_id = target_ws.id,
    title = opts.title or default_merge_title(validation.sources),
    origin = "merge",
    strategy = "handoff",
    parent_id = nil,
    parent_ids = vim.deepcopy(validation.source_ids),
    fork_entry_id = nil,
    entry_lineage = {},
    source_refs = metadata.source_refs,
    included_summary = final_summary_text,
    excluded_notes = metadata.excluded_notes,
    unresolved_conflicts = metadata.unresolved_conflicts,
    assumptions = metadata.assumptions,
    evidence_links = metadata.evidence_links,
    target_workspace_id = target_ws.id,
    handoff_context = final_summary_text,
    handoff_injected = false,
    provider = provider,
    model = model,
    thinking = thinking,
    messages = {},
  })
  if not child then
    return nil, create_err, nil
  end

  if opts.open_tab ~= false then
    local cur_ws = workspace.current()
    if not cur_ws or cur_ws.id ~= target_ws.id then
      local switched, switch_err = workspace.switch(target_ws.id)
      if not switched then
        return child, switch_err, { target_workspace = target_ws, summary = summary_res }
      end
    end
    local _, open_err = tabline.open_thread(child.id)
    if open_err then
      return child, open_err, { target_workspace = target_ws, summary = summary_res }
    end
  end

  return child,
    nil,
    {
      target_workspace = target_ws,
      summary = summary_res,
      bundle = bundle,
    }
end

return M
