--- PideTaskPackage schema normalization and provider capability validation.
local provider = require("pide.subagents.provider")
local util = require("pide.util")

local M = {}

M.VALID_ROLES = {
  worker = true,
  reviewer = true,
}

M.VALID_CONTEXT_MODES = {
  fresh = true,
  fork = true,
  compact = true,
}

M.VALID_WORKSPACE_MODES = {
  worktree = true,
  current = true,
}

M.VALID_ATTACHMENT_KINDS = {
  comment = true,
  plan = true,
  artifact = true,
  decision = true,
  thread_branch = true,
}

M.VALID_THINKING = {
  off = true,
  minimal = true,
  low = true,
  medium = true,
  high = true,
  xhigh = true,
  max = true,
}

local function normalize_optional_string(value, field_name, preserve_whitespace)
  if value == nil then
    return nil, nil
  end
  if type(value) ~= "string" then
    return nil, field_name .. " must be a string"
  end
  local trimmed = vim.trim(value)
  if trimmed == "" then
    return nil, nil
  end
  return preserve_whitespace and value or trimmed, nil
end

local function normalize_string_list(value, field_name, empty_as_nil)
  if value == nil then
    if empty_as_nil then
      return nil, nil
    end
    return {}, nil
  end
  if type(value) ~= "table" or not vim.islist(value) then
    return nil, field_name .. " must be a list of strings"
  end
  local out = {}
  local seen = {}
  for i, item in ipairs(value) do
    if type(item) ~= "string" then
      return nil, string.format("%s[%d] must be a string", field_name, i)
    end
    local trimmed = vim.trim(item)
    if trimmed == "" then
      return nil, string.format("%s[%d] must be a non-empty string", field_name, i)
    end
    if not seen[trimmed] then
      seen[trimmed] = true
      table.insert(out, trimmed)
    end
  end
  if empty_as_nil and #out == 0 then
    return nil, nil
  end
  return out, nil
end

local function normalize_attachments(value)
  if value == nil then
    return {}, nil
  end
  if type(value) ~= "table" or not vim.islist(value) then
    return nil, "attachments must be a list"
  end
  local out = {}
  for i, item in ipairs(value) do
    if type(item) ~= "table" then
      return nil, string.format("attachments[%d] must be a table", i)
    end
    if not M.VALID_ATTACHMENT_KINDS[item.kind] then
      return nil, string.format("invalid attachment kind: %s", tostring(item.kind))
    end
    local id, id_err = normalize_optional_string(item.id, string.format("attachments[%d].id", i))
    if id_err then
      return nil, id_err
    end
    local path, path_err =
      normalize_optional_string(item.path, string.format("attachments[%d].path", i))
    if path_err then
      return nil, path_err
    end
    local revision, rev_err =
      normalize_optional_string(item.revision, string.format("attachments[%d].revision", i))
    if rev_err then
      return nil, rev_err
    end
    local note, note_err =
      normalize_optional_string(item.note, string.format("attachments[%d].note", i))
    if note_err then
      return nil, note_err
    end
    table.insert(out, {
      kind = item.kind,
      id = id,
      path = path,
      revision = revision,
      note = note,
    })
  end
  return out, nil
end

---@param value any
---@return table|nil, string|nil
function M.normalize_workspace_spec(value)
  if value == nil then
    return { mode = "worktree" }, nil
  end
  if type(value) == "string" then
    local mode = vim.trim(value)
    if not M.VALID_WORKSPACE_MODES[mode] then
      return nil, "invalid workspace mode: " .. tostring(value)
    end
    return { mode = mode }, nil
  end
  if type(value) ~= "table" then
    return nil, "workspace must be a table"
  end
  local mode = value.mode == nil and "worktree" or value.mode
  if type(mode) ~= "string" or not M.VALID_WORKSPACE_MODES[mode] then
    return nil, "invalid workspace mode: " .. tostring(mode)
  end
  local ws_id, ws_err = normalize_optional_string(value.ws_id, "workspace.ws_id")
  if ws_err then
    return nil, ws_err
  end
  local base_ref, ref_err = normalize_optional_string(value.base_ref, "workspace.base_ref")
  if ref_err then
    return nil, ref_err
  end
  return {
    mode = mode,
    ws_id = ws_id,
    base_ref = base_ref,
  }, nil
end

---@param caps table|nil
---@return string[]
function M.supported_context_modes_from_caps(caps)
  local raw = type(caps) == "table"
      and type(caps.optional) == "table"
      and type(caps.optional.context_modes) == "table"
      and caps.optional.context_modes
    or nil
  local out = {}
  local seen = {}
  if raw then
    for _, mode in ipairs(raw) do
      if type(mode) == "string" and M.VALID_CONTEXT_MODES[mode] and not seen[mode] then
        seen[mode] = true
        table.insert(out, mode)
      end
    end
  end
  if #out == 0 then
    return { "fresh" }
  end
  return out
end

---@param context_mode any
---@param caps table|nil
---@return boolean, string|nil, string[]
function M.validate_context_mode(context_mode, caps)
  local supported = M.supported_context_modes_from_caps(caps)
  if type(context_mode) == "string" and vim.tbl_contains(supported, context_mode) then
    return true, nil, supported
  end
  return false,
    string.format(
      "unsupported context_mode: %s (supported: %s)",
      tostring(context_mode),
      table.concat(supported, ", ")
    ),
    supported
end

---@param input table
---@param opts? table
---@return PideTaskPackage|nil, string|nil
function M.build(input, opts)
  opts = opts or {}
  if type(input) ~= "table" then
    return nil, "task input must be a table"
  end

  local goal, goal_err = normalize_optional_string(input.goal, "goal")
  if goal_err then
    return nil, goal_err
  end
  if not goal then
    return nil, "goal is required"
  end

  local completion, comp_err = normalize_optional_string(input.completion, "completion")
  if comp_err then
    return nil, comp_err
  end

  local role = input.role == nil and "worker" or input.role
  if type(role) ~= "string" or not M.VALID_ROLES[role] then
    return nil, "invalid role: " .. tostring(role)
  end

  local instructions, inst_err = normalize_optional_string(input.instructions, "instructions", true)
  if inst_err then
    return nil, inst_err
  end

  local context_mode = input.context_mode == nil and "fresh" or input.context_mode
  if type(context_mode) ~= "string" or not M.VALID_CONTEXT_MODES[context_mode] then
    return nil, "invalid context_mode: " .. tostring(context_mode)
  end

  if opts.enforce_capabilities == true or opts.provider ~= nil or opts.capabilities ~= nil then
    local caps = type(opts.capabilities) == "table" and opts.capabilities
      or provider.effective_capabilities(opts.provider, opts.settings)
    local ok_mode, mode_err = M.validate_context_mode(context_mode, caps)
    if not ok_mode then
      return nil, mode_err
    end
  end

  local fork_entry_id, fork_err = normalize_optional_string(input.fork_entry_id, "fork_entry_id")
  if fork_err then
    return nil, fork_err
  end
  if context_mode == "fork" and not fork_entry_id then
    return nil, "fork_entry_id is required when context_mode is fork"
  end
  if context_mode ~= "fork" then
    fork_entry_id = nil
  end

  local source_thread_id, src_err =
    normalize_optional_string(input.source_thread_id, "source_thread_id")
  if src_err then
    return nil, src_err
  end

  local source_branch_leaf_id, sbl_err =
    normalize_optional_string(input.source_branch_leaf_id, "source_branch_leaf_id")
  if sbl_err then
    return nil, sbl_err
  end

  local source_entry_id, sei_err =
    normalize_optional_string(input.source_entry_id, "source_entry_id")
  if sei_err then
    return nil, sei_err
  end

  if input.source_ref ~= nil and type(input.source_ref) ~= "table" then
    return nil, "source_ref must be a table"
  end
  local source_ref = type(input.source_ref) == "table" and vim.deepcopy(input.source_ref) or nil

  local comment_ids, cids_err = normalize_string_list(input.comment_ids, "comment_ids", false)
  if cids_err then
    return nil, cids_err
  end

  local comment_block, cblk_err =
    normalize_optional_string(input.comment_block, "comment_block", true)
  if cblk_err then
    return nil, cblk_err
  end

  local attachments, att_err = normalize_attachments(input.attachments)
  if att_err then
    return nil, att_err
  end

  local raw_target_files = input.target_files ~= nil and input.target_files or input.files
  local target_files, tf_err = normalize_string_list(raw_target_files, "target_files", true)
  if tf_err then
    return nil, tf_err
  end

  local ws_spec, ws_err = M.normalize_workspace_spec(input.workspace)
  if ws_err then
    return nil, ws_err
  end

  local tools, tools_err = normalize_string_list(input.tools, "tools", true)
  if tools_err then
    return nil, tools_err
  end

  local skills, skills_err = normalize_string_list(input.skills, "skills", true)
  if skills_err then
    return nil, skills_err
  end

  local model, model_err = normalize_optional_string(input.model, "model")
  if model_err then
    return nil, model_err
  end

  local thinking, think_err = normalize_optional_string(input.thinking, "thinking")
  if think_err then
    return nil, think_err
  end
  if thinking and not M.VALID_THINKING[thinking] then
    return nil, "invalid thinking level: " .. tostring(thinking)
  end

  if input.foreground ~= nil and type(input.foreground) ~= "boolean" then
    return nil, "foreground must be a boolean"
  end
  local foreground = input.foreground == true

  local dedupe_key, dk_err = normalize_optional_string(input.dedupe_key, "dedupe_key")
  if dk_err then
    return nil, dk_err
  end

  local isolation_policy = nil
  if input.isolation_policy ~= nil then
    if type(input.isolation_policy) ~= "table" then
      return nil, "isolation_policy must be a table"
    end
    isolation_policy = vim.deepcopy(input.isolation_policy)
  end

  return {
    goal = goal,
    completion = completion,
    role = role,
    instructions = instructions,
    context_mode = context_mode,
    fork_entry_id = fork_entry_id,
    source_thread_id = source_thread_id,
    source_branch_leaf_id = source_branch_leaf_id,
    source_entry_id = source_entry_id,
    source_ref = source_ref,
    comment_ids = comment_ids,
    comment_block = comment_block,
    attachments = attachments,
    target_files = target_files,
    workspace = ws_spec,
    isolation_policy = isolation_policy,
    tools = tools,
    skills = skills,
    model = model,
    thinking = thinking,
    foreground = foreground,
    dedupe_key = dedupe_key,
  },
    nil
end

---@param task_package table|nil
---@return boolean
function M.has_prompt_content(task_package)
  if type(task_package) ~= "table" then
    return false
  end
  return util.non_empty(task_package.goal) ~= nil
    or util.non_empty(task_package.completion) ~= nil
    or util.non_empty(task_package.instructions) ~= nil
    or util.non_empty(task_package.comment_block) ~= nil
end

return M
