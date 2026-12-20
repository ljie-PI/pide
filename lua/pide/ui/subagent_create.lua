--- PideTaskPackage builder, source context enrichment, and unified subagent creation float.
local floats = require("pide.ui.floats")
local list = require("pide.ui.list")
local subagent_source = require("pide.ui.subagent_source")
local subagents = require("pide.subagents")
local tabline = require("pide.ui.tabline")
local thread = require("pide.thread")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local VALID_ROLES = {
  worker = true,
  reviewer = true,
}

local VALID_CONTEXT_MODES = {
  fresh = true,
  fork = true,
  compact = true,
}

local CONTEXT_MODE_ORDER = { "fresh", "fork", "compact" }

local VALID_WORKSPACE_MODES = {
  worktree = true,
  current = true,
}

local VALID_ATTACHMENT_KINDS = {
  comment = true,
  plan = true,
  artifact = true,
  decision = true,
  thread_branch = true,
}

local VALID_THINKING = {}
for _, level in ipairs(thread.THINKING_LEVELS) do
  VALID_THINKING[level] = true
end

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
    if not VALID_ATTACHMENT_KINDS[item.kind] then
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

local function normalize_workspace_spec(value)
  if value == nil then
    return { mode = "worktree" }, nil
  end
  if type(value) == "string" then
    local mode = vim.trim(value)
    if not VALID_WORKSPACE_MODES[mode] then
      return nil, "invalid workspace mode: " .. tostring(value)
    end
    return { mode = mode }, nil
  end
  if type(value) ~= "table" then
    return nil, "workspace must be a table"
  end
  local mode = value.mode == nil and "worktree" or value.mode
  if type(mode) ~= "string" or not VALID_WORKSPACE_MODES[mode] then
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

---@param input table
---@return PideTaskPackage|nil, string|nil
function M.build_task_package(input)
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
  if type(role) ~= "string" or not VALID_ROLES[role] then
    return nil, "invalid role: " .. tostring(role)
  end

  local instructions, inst_err = normalize_optional_string(input.instructions, "instructions", true)
  if inst_err then
    return nil, inst_err
  end

  local context_mode = input.context_mode == nil and "fresh" or input.context_mode
  if type(context_mode) ~= "string" or not VALID_CONTEXT_MODES[context_mode] then
    return nil, "invalid context_mode: " .. tostring(context_mode)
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

  local ws_spec, ws_err = normalize_workspace_spec(input.workspace)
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
  if thinking and not VALID_THINKING[thinking] then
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

  local pkg = {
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
    workspace = ws_spec,
    isolation_policy = isolation_policy,
    tools = tools,
    skills = skills,
    model = model,
    thinking = thinking,
    foreground = foreground,
    dedupe_key = dedupe_key,
  }
  subagent_source.enrich_task_package(pkg)
  return pkg, nil
end

local function parse_csv_list(text)
  local out = {}
  local seen = {}
  for token in tostring(text or ""):gmatch("[^,]+") do
    local item = vim.trim(token)
    if item ~= "" and not seen[item] then
      seen[item] = true
      table.insert(out, item)
    end
  end
  return #out > 0 and out or nil
end

local function split_model_spec(model)
  if type(model) ~= "string" or model == "" then
    return nil, nil
  end
  local slash = model:find("/", 1, true)
  if slash then
    return model:sub(1, slash - 1), model:sub(slash + 1)
  end
  return nil, model
end

local function derive_title(pkg)
  local prefix = pkg.role == "reviewer" and "Reviewer: " or "Subagent: "
  local summary = util.truncate_display_width(pkg.goal, 40)
  return prefix .. (summary ~= "" and summary or pkg.role)
end

local function build_source_lineage(source_thread_id, effective_entry)
  local src_th = source_thread_id and thread.get(source_thread_id) or nil
  local lineage = (src_th and type(src_th.entry_lineage) == "table")
      and vim.deepcopy(src_th.entry_lineage)
    or {}
  if effective_entry then
    local last = lineage[#lineage]
    local dup = type(last) == "table"
      and last.thread_id == source_thread_id
      and last.entry_id == effective_entry
    if not dup then
      table.insert(lineage, {
        thread_id = source_thread_id,
        entry_id = effective_entry,
      })
    end
  end
  return lineage
end

local function next_in_cycle(items, current)
  for idx, val in ipairs(items) do
    if val == current then
      return items[(idx % #items) + 1]
    end
  end
  return items[1]
end

local function supports_worktree(provider_name)
  local caps = subagents.capabilities(provider_name)
  return type(caps) == "table" and type(caps.optional) == "table" and caps.optional.worktree == true
end

local function resolve_execution_workspace(pkg, opts, source_ws, worktree_ok)
  local ws_spec = type(pkg.workspace) == "table" and pkg.workspace or { mode = "worktree" }
  if ws_spec.mode == "current" then
    return util.non_empty(ws_spec.ws_id) or source_ws.id, nil
  end

  local explicit_ws_id = util.non_empty(ws_spec.ws_id)
    or util.non_empty(opts.execution_workspace_id)
  if explicit_ws_id and explicit_ws_id ~= source_ws.id then
    return explicit_ws_id, nil
  end

  if worktree_ok then
    return nil, nil
  end

  return source_ws.id,
    string.format("Worktree isolation unavailable; running in current workspace %s", source_ws.name)
end

local function format_workspace_value(ws_spec, form_ctx)
  local mode = type(ws_spec) == "table" and ws_spec.mode or "worktree"
  local ws_id = type(ws_spec) == "table" and util.non_empty(ws_spec.ws_id) or nil
  local base_ref = type(ws_spec) == "table" and util.non_empty(ws_spec.base_ref) or nil
  local source_ws = form_ctx and form_ctx.source_ws or nil
  local worktree_ok = form_ctx and form_ctx.worktree_ok == true
  local is_fanout = form_ctx and form_ctx.is_fanout == true
  local default_exec_ws_id = form_ctx and util.non_empty(form_ctx.default_exec_ws_id) or nil

  if is_fanout and mode == "worktree" then
    if not worktree_ok then
      local label = source_ws and ("current (" .. source_ws.name .. "; worktree unavailable)")
        or "current (worktree unavailable)"
      if base_ref then
        return string.format("%s [base=%s]", label, base_ref)
      end
      return label
    end
    if base_ref then
      return string.format("worktree (isolated per task, base=%s)", base_ref)
    end
    return "worktree (isolated per task)"
  end

  local candidate_ws_id = ws_id or (mode == "worktree" and default_exec_ws_id or nil)
  local distinct_ws_id = (candidate_ws_id and (not source_ws or candidate_ws_id ~= source_ws.id))
      and candidate_ws_id
    or nil

  if mode == "worktree" and not distinct_ws_id and not worktree_ok then
    local label = source_ws and ("current (" .. source_ws.name .. "; worktree unavailable)")
      or "current (worktree unavailable)"
    if base_ref then
      return string.format("%s [base=%s]", label, base_ref)
    end
    return label
  end

  local extras = {}
  local target_ws_id = distinct_ws_id or ws_id
  if target_ws_id then
    local target = workspace.get(target_ws_id)
    table.insert(extras, target and target.name or target_ws_id)
  end
  if base_ref then
    table.insert(extras, "base=" .. base_ref)
  end
  if #extras > 0 then
    return string.format("%s (%s)", mode, table.concat(extras, ", "))
  end
  return mode
end

local function normalize_fanout_entries(task_packages)
  if type(task_packages) ~= "table" or not vim.islist(task_packages) or #task_packages == 0 then
    return nil, "task_packages must be a non-empty list"
  end
  local entries = {}
  for idx, raw in ipairs(task_packages) do
    if type(raw) ~= "table" then
      return nil, string.format("task_packages[%d] must be a table", idx)
    end
    local is_wrapper = type(raw.task) == "table"
    local task = is_wrapper and vim.deepcopy(raw.task) or vim.deepcopy(raw)
    local goal = util.non_empty(task.goal)
    if not goal then
      return nil, string.format("task_packages[%d].goal is required", idx)
    end
    local title = is_wrapper and util.non_empty(raw.title) or nil
    local label = (is_wrapper and util.non_empty(raw.label)) or title or goal
    table.insert(entries, {
      task = task,
      title = title,
      label = label,
      entry_lineage = is_wrapper and type(raw.entry_lineage) == "table" and vim.deepcopy(
        raw.entry_lineage
      ) or nil,
      meta = is_wrapper and raw.meta ~= nil and vim.deepcopy(raw.meta) or nil,
    })
  end
  return entries, nil
end

local function build_initial_state(opts, parent_thread_id, parent_th, fanout_entries)
  local prefill = type(opts.task) == "table" and opts.task or {}
  local first_task = fanout_entries and fanout_entries[1] and fanout_entries[1].task or {}
  local raw_ws = prefill.workspace ~= nil and prefill.workspace or first_task.workspace
  local ws_spec = normalize_workspace_spec(raw_ws) or { mode = "worktree" }
  local raw_ctx = prefill.context_mode ~= nil and prefill.context_mode or first_task.context_mode
  local context_mode = VALID_CONTEXT_MODES[raw_ctx] and raw_ctx or "fresh"
  local raw_role = prefill.role ~= nil and prefill.role or first_task.role
  local role = VALID_ROLES[raw_role] and raw_role or "worker"
  local raw_fork = prefill.fork_entry_id ~= nil and prefill.fork_entry_id
    or first_task.fork_entry_id
  local source_thread_id = util.non_empty(prefill.source_thread_id)
    or util.non_empty(opts.source_thread_id)
    or parent_thread_id
  local source_branch_leaf_id = util.non_empty(prefill.source_branch_leaf_id)
    or util.non_empty(opts.source_branch_leaf_id)
  local source_entry_id = util.non_empty(prefill.source_entry_id)
    or util.non_empty(opts.source_entry_id)
  local dispatch_mode = opts.dispatch_mode == "fanout" and "fanout"
    or (opts.dispatch_mode == "combined" and "combined" or nil)

  if fanout_entries then
    return {
      role = role,
      context_mode = context_mode,
      fork_entry_id = context_mode == "fork" and util.non_empty(raw_fork) or nil,
      source_thread_id = source_thread_id,
      workspace = ws_spec,
      tools = type(prefill.tools) == "table" and vim.deepcopy(prefill.tools) or nil,
      skills = type(prefill.skills) == "table" and vim.deepcopy(prefill.skills) or nil,
      model = util.non_empty(prefill.model),
      thinking = util.non_empty(prefill.thinking),
      instructions = util.non_empty(prefill.instructions),
      foreground = false,
    }
  end

  local goal = type(prefill.goal) == "string" and prefill.goal or ""
  if opts.split_skill == true then
    if vim.trim(goal) == "" and parent_th and util.non_empty(parent_th.composer_draft) then
      goal = vim.trim(parent_th.composer_draft)
    end
    if not source_entry_id and parent_th and source_thread_id == parent_th.id then
      source_entry_id = thread.resolve_fork_entry_id(parent_th)
    end
  end

  return {
    dispatch_mode = dispatch_mode,
    goal = goal,
    completion = util.non_empty(prefill.completion),
    role = role,
    instructions = util.non_empty(prefill.instructions),
    context_mode = context_mode,
    fork_entry_id = context_mode == "fork" and util.non_empty(raw_fork) or nil,
    source_thread_id = source_thread_id,
    source_branch_leaf_id = source_branch_leaf_id,
    source_entry_id = source_entry_id,
    comment_ids = type(prefill.comment_ids) == "table" and vim.deepcopy(prefill.comment_ids) or {},
    comment_block = util.non_empty(prefill.comment_block),
    attachments = type(prefill.attachments) == "table" and vim.deepcopy(prefill.attachments) or {},
    workspace = ws_spec,
    isolation_policy = type(prefill.isolation_policy) == "table" and vim.deepcopy(
      prefill.isolation_policy
    ) or nil,
    tools = type(prefill.tools) == "table" and vim.deepcopy(prefill.tools) or nil,
    skills = type(prefill.skills) == "table" and vim.deepcopy(prefill.skills) or nil,
    model = util.non_empty(prefill.model),
    thinking = util.non_empty(prefill.thinking),
    foreground = prefill.foreground == true,
    dedupe_key = util.non_empty(prefill.dedupe_key),
  }
end

local FORM_FIELDS = {
  {
    key = "dispatch_mode",
    label = "Dispatch",
    visible = function(state, form_ctx)
      return (form_ctx and form_ctx.allow_fanout == true) or state.dispatch_mode ~= nil
    end,
    format = function(state)
      if state.dispatch_mode == "fanout" then
        return "fanout (1 subagent per comment)"
      end
      return "combined (1 subagent for batch)"
    end,
  },
  {
    key = "goal",
    label = "Goal",
    format = function(state)
      return vim.trim(state.goal or "") ~= "" and util.truncate_display_width(state.goal, 48)
        or "(required)"
    end,
  },
  {
    key = "completion",
    label = "Completion",
    format = function(state)
      return state.completion and util.truncate_display_width(state.completion, 48) or "(optional)"
    end,
  },
  {
    key = "foreground",
    label = "Delivery",
    format = function(state)
      return state.foreground and "foreground (open child thread)" or "background (queue.system)"
    end,
  },
  {
    key = "model",
    label = "Model",
    format = function(state)
      return state.model or "(default)"
    end,
  },
  {
    key = "thinking",
    label = "Thinking",
    format = function(state)
      return state.thinking or "(default)"
    end,
  },
  {
    key = "role",
    label = "Role",
    format = function(state)
      return state.role
    end,
  },
  {
    key = "context_mode",
    label = "Context",
    format = function(state)
      return state.context_mode
    end,
  },
  {
    key = "fork_entry_id",
    label = "Fork Entry",
    conditional = true,
    format = function(state)
      return state.fork_entry_id or "(required for fork)"
    end,
  },
  {
    key = "source_thread_id",
    label = "Source Thread",
    format = function(state, form_ctx)
      return subagent_source.format_source_thread_value(
        state.source_thread_id,
        form_ctx and form_ctx.parent_thread_id or nil
      )
    end,
  },
  {
    key = "source_branch",
    label = "Source Branch",
    conditional = true,
    format = function(state)
      return subagent_source.format_source_branch_value(
        state.source_thread_id,
        state.source_branch_leaf_id,
        state.source_entry_id
      )
    end,
  },
  {
    key = "workspace",
    label = "Workspace",
    format = function(state, form_ctx)
      return format_workspace_value(state.workspace, form_ctx)
    end,
  },
  {
    key = "tools",
    label = "Tools",
    format = function(state)
      return state.tools and #state.tools > 0 and table.concat(state.tools, ", ") or "(default)"
    end,
  },
  {
    key = "skills",
    label = "Skills",
    format = function(state)
      return state.skills and #state.skills > 0 and table.concat(state.skills, ", ") or "(none)"
    end,
  },
  {
    key = "instructions",
    label = "Instructions",
    format = function(state)
      return state.instructions and util.truncate_display_width(state.instructions, 48)
        or "(optional)"
    end,
  },
}

local FANOUT_FIELD_KEYS = {
  role = true,
  context_mode = true,
  fork_entry_id = true,
  model = true,
  thinking = true,
  workspace = true,
  tools = true,
  skills = true,
  instructions = true,
}

local FANOUT_FORM_FIELDS = {}
for _, field in ipairs(FORM_FIELDS) do
  if FANOUT_FIELD_KEYS[field.key] then
    table.insert(FANOUT_FORM_FIELDS, field)
  end
end

local function build_form_lines(state, form_ctx)
  local lines = {}
  local row_to_key = {}
  local key_to_row = {}
  local selectable = {}
  local is_fanout = form_ctx and form_ctx.is_fanout == true
  local fields = is_fanout and FANOUT_FORM_FIELDS or FORM_FIELDS

  for _, field in ipairs(fields) do
    local visible
    if type(field.visible) == "function" then
      visible = field.visible(state, form_ctx)
    elseif field.key == "fork_entry_id" then
      visible = state.context_mode == "fork" or state.fork_entry_id ~= nil
    elseif field.key == "source_branch" then
      visible = util.non_empty(state.source_thread_id) ~= nil
        and thread.get(state.source_thread_id) ~= nil
    else
      visible = not field.conditional
    end
    if visible then
      table.insert(
        lines,
        string.format("  %-14s %s", field.label .. ":", field.format(state, form_ctx))
      )
      local row = #lines
      row_to_key[row] = field.key
      key_to_row[field.key] = row
      table.insert(selectable, row)
    end
  end

  if is_fanout then
    local entries = form_ctx.fanout_entries or {}
    table.insert(lines, "")
    table.insert(lines, string.format("  Tasks (%d):", #entries))
    for idx, entry in ipairs(entries) do
      table.insert(
        lines,
        string.format("    %d. %s", idx, util.truncate_display_width(entry.label, 58))
      )
    end
    table.insert(lines, "")
    table.insert(
      lines,
      string.format("  [ Spawn %d Subagent%s ]", #entries, #entries == 1 and "" or "s")
    )
  else
    local context_notes = {}
    if #(state.comment_ids or {}) > 0 then
      table.insert(context_notes, string.format("comments=%d", #state.comment_ids))
    end
    if #(state.attachments or {}) > 0 then
      table.insert(context_notes, string.format("attachments=%d", #state.attachments))
    end
    if util.non_empty(state.source_thread_id) then
      local src_ref = subagent_source.extract_source_ref(state.source_thread_id, {
        branch_leaf_id = state.source_branch_leaf_id,
        entry_id = state.source_entry_id,
      })
      if src_ref and src_ref.is_merged then
        table.insert(
          context_notes,
          string.format(
            "merged(%d sources, %d conflicts)",
            #(src_ref.parent_ids or {}),
            #(src_ref.unresolved_conflicts or {})
          )
        )
      else
        local src_label = "source=" .. state.source_thread_id
        if util.non_empty(state.source_entry_id) then
          src_label = src_label .. "@" .. state.source_entry_id
        elseif util.non_empty(state.source_branch_leaf_id) then
          src_label = src_label .. "#" .. state.source_branch_leaf_id
        end
        table.insert(context_notes, src_label)
      end
    end
    if #context_notes > 0 then
      table.insert(lines, "")
      table.insert(lines, "  Context: " .. table.concat(context_notes, " · "))
    end

    table.insert(lines, "")
    table.insert(lines, "  [ Spawn Subagent ]")
  end

  local submit_row = #lines
  row_to_key[submit_row] = "__submit"
  key_to_row.__submit = submit_row
  table.insert(selectable, submit_row)

  return lines, row_to_key, key_to_row, selectable
end

local function build_fanout_task_input(entry_task, state, dirty_fields, parent_thread_id)
  local merged = vim.deepcopy(entry_task)
  merged.role = state.role
  merged.context_mode = state.context_mode
  merged.fork_entry_id = state.context_mode == "fork" and state.fork_entry_id or nil
  merged.workspace = vim.deepcopy(state.workspace)
  merged.foreground = false
  merged.source_thread_id = util.non_empty(merged.source_thread_id) or parent_thread_id

  for _, key in ipairs({ "model", "thinking" }) do
    if dirty_fields[key] or state[key] ~= nil then
      merged[key] = state[key]
    end
  end
  for _, key in ipairs({ "tools", "skills" }) do
    if dirty_fields[key] or state[key] ~= nil then
      merged[key] = state[key] and vim.deepcopy(state[key]) or nil
    end
  end

  local extra = util.non_empty(state.instructions)
  if extra then
    local base = util.non_empty(merged.instructions)
    merged.instructions = base and (base .. "\n\n" .. extra) or extra
  end
  return merged
end

---@alias PideSubagentPrepareFn fun(pkg: table, ctx: table): (table|nil, table|nil, string|nil)
---@alias PideSubagentFanoutFn fun(pkg: table, ctx: table): (table[]|nil, table[]|nil, string|nil)

---@class PideSubagentCreateOpts
---@field task? table
---@field task_packages? table[]
---@field dispatch_mode? "combined"|"fanout"
---@field prepare_combined? PideSubagentPrepareFn
---@field build_fanout? PideSubagentFanoutFn
---@field parent_thread_id? string
---@field source_workspace_id? string
---@field execution_workspace_id? string
---@field source_thread_id? string
---@field source_branch_leaf_id? string
---@field source_entry_id? string
---@field split_skill? boolean
---@field entry_lineage? table[]|string[]
---@field title? string
---@field float_title? string
---@field source? table
---@field spawn_opts? table
---@field silent_notify? boolean
---@field on_spawn? fun(res: table): table|nil
---@field on_cancel? fun()

local function open_form(opts, fanout_entries)
  local is_fanout = fanout_entries ~= nil

  local parent_thread_id = util.non_empty(opts.parent_thread_id)
  if not parent_thread_id then
    local active_th = tabline.resolve_active_thread()
    parent_thread_id = active_th and active_th.id or nil
  end
  local parent_th = parent_thread_id and thread.get(parent_thread_id) or nil
  local opt_source_tid = util.non_empty(opts.source_thread_id)
    or (type(opts.task) == "table" and util.non_empty(opts.task.source_thread_id) or nil)
  local opt_source_th = opt_source_tid and thread.get(opt_source_tid) or nil

  local source_ws, source_err
  if opts.source_workspace_id ~= nil then
    source_ws, source_err = workspace.resolve(opts.source_workspace_id)
    if not source_ws then
      util.notify(
        "Invalid source workspace for subagent creation: " .. tostring(source_err),
        vim.log.levels.WARN
      )
      return nil, source_err
    end
  else
    source_ws = (parent_th and workspace.get(parent_th.ws_id))
      or (opt_source_th and workspace.get(opt_source_th.ws_id))
      or workspace.current()
    if not source_ws then
      util.notify("No active workspace for subagent creation", vim.log.levels.WARN)
      return nil, "no active workspace"
    end
  end

  local provider_name = opts.spawn_opts and opts.spawn_opts.provider or nil
  local function build_form_ctx()
    return {
      source_ws = source_ws,
      parent_thread_id = parent_thread_id,
      default_exec_ws_id = util.non_empty(opts.execution_workspace_id),
      worktree_ok = supports_worktree(provider_name),
      is_fanout = is_fanout,
      fanout_entries = fanout_entries,
      allow_fanout = type(opts.build_fanout) == "function",
    }
  end

  local state = build_initial_state(opts, parent_thread_id, parent_th, fanout_entries)
  local initial_source_thread_id = state.source_thread_id
  local initial_src_ref = (not is_fanout and initial_source_thread_id)
      and subagent_source.extract_source_ref(initial_source_thread_id, {
        branch_leaf_id = state.source_branch_leaf_id,
        entry_id = state.source_entry_id,
      })
    or nil
  local initial_effective_entry = state.fork_entry_id
    or state.source_entry_id
    or state.source_branch_leaf_id
    or (initial_src_ref and initial_src_ref.branch_leaf_id or nil)
  local dirty_fields = {}
  if is_fanout and type(opts.task) == "table" then
    for _, key in ipairs({ "model", "thinking", "tools", "skills" }) do
      if opts.task[key] ~= nil then
        dirty_fields[key] = true
      end
    end
  end

  local lines, row_to_key, key_to_row, selectable = build_form_lines(state, build_form_ctx())

  local float_title = util.non_empty(opts.float_title)
    or (
      is_fanout and string.format("Create Subagent Fan-Out (%d tasks)", #fanout_entries)
      or (
        opts.split_skill == true and "Split Skill · Create Subagent Task" or "Create Subagent Task"
      )
    )
  local footer = is_fanout
      and "j/k move · Enter edit/spawn · Space toggle · <C-CR>/<C-x><CR> spawn · Esc cancel"
    or "j/k move · Enter/e edit · Space toggle · <C-CR>/<C-x><CR> spawn · Esc cancel"

  local handle = floats.open({
    relative = "editor",
    lines = lines,
    width = 76,
    height = math.min(is_fanout and 26 or 24, math.max(14, #lines + 1)),
    title = float_title,
    footer = footer,
    focus = true,
    modifiable = false,
  })
  handle.mode = is_fanout and "fanout" or "single"
  handle.field_rows = key_to_row
  handle.source = type(opts.source) == "table" and vim.deepcopy(opts.source) or nil

  local function render(focus_key)
    if not handle.is_open() then
      return
    end
    local prev_row = vim.api.nvim_win_get_cursor(handle.win)[1]
    local prev_key = focus_key or row_to_key[prev_row]
    lines, row_to_key, key_to_row, selectable = build_form_lines(state, build_form_ctx())
    handle.field_rows = key_to_row
    util.write_readonly_lines(handle.buf, lines)
    local target_row = (prev_key and key_to_row[prev_key]) or selectable[1] or 1
    pcall(vim.api.nvim_win_set_cursor, handle.win, { target_row, 0 })
  end

  local initial_row = is_fanout and key_to_row.__submit or selectable[1]
  if initial_row then
    pcall(vim.api.nvim_win_set_cursor, handle.win, { initial_row, 0 })
  end

  local function edit_text_field(key, title, initial, on_value, allow_empty)
    floats.open_input({
      relative = "editor",
      title = title,
      initial = initial or "",
      width = 64,
      height = 3,
      allow_empty = allow_empty ~= false,
      on_submit = function(text)
        dirty_fields[key] = true
        on_value(text)
        render(key)
      end,
    })
  end

  local function open_model_picker()
    local items = {
      { kind = "default", label = "(default)" },
      { kind = "custom", label = "Custom model..." },
    }
    for _, m in ipairs(thread.available_models(parent_thread_id)) do
      local spec = m.provider ~= "" and (m.provider .. "/" .. m.id) or m.id
      local active = (state.model == spec or state.model == m.id) and " *" or ""
      table.insert(items, {
        kind = "model",
        value = spec,
        label = spec .. active,
      })
    end
    floats.open_picker({
      title = "Subagent Model",
      items = items,
      on_select = function(item)
        if item.kind == "default" then
          dirty_fields.model = true
          state.model = nil
          render("model")
        elseif item.kind == "custom" then
          edit_text_field("model", "Subagent Model (provider/id or id)", state.model, function(val)
            state.model = util.non_empty(val)
          end)
        else
          dirty_fields.model = true
          state.model = item.value
          render("model")
        end
      end,
    })
  end

  local function open_thinking_picker()
    local items = {
      { kind = "default", label = "(default)" },
    }
    for _, level in ipairs(thread.get_available_thinking_levels(parent_thread_id)) do
      local active = state.thinking == level and " *" or ""
      table.insert(items, {
        kind = "thinking",
        value = level,
        label = level .. active,
      })
    end
    floats.open_picker({
      title = "Subagent Thinking Level",
      items = items,
      on_select = function(item)
        dirty_fields.thinking = true
        state.thinking = item.kind == "thinking" and item.value or nil
        render("thinking")
      end,
    })
  end

  local function open_context_mode_picker()
    local items = {}
    for _, mode in ipairs(CONTEXT_MODE_ORDER) do
      local active = state.context_mode == mode and " *" or ""
      table.insert(items, { value = mode, label = mode .. active })
    end
    floats.open_picker({
      title = "Subagent Context Mode",
      items = items,
      on_select = function(item)
        dirty_fields.context_mode = true
        state.context_mode = item.value
        if state.context_mode ~= "fork" then
          state.fork_entry_id = nil
        end
        render("context_mode")
      end,
    })
  end

  local function open_source_thread_picker()
    local items = {
      {
        kind = "none",
        thread_id = nil,
        label = "(none)" .. (state.source_thread_id == nil and " *" or ""),
      },
    }
    for _, th in ipairs(subagent_source.project_threads(source_ws)) do
      local branches = thread.list_branches(th.id) or {}
      local tags = {}
      if th.id == parent_thread_id then
        table.insert(tags, "parent")
      end
      if subagent_source.is_merged_thread(th) then
        table.insert(tags, "merged")
      end
      if #branches > 1 then
        table.insert(tags, string.format("%d branches", #branches))
      end
      table.insert(tags, th.status or "idle")
      local active = state.source_thread_id == th.id and " *" or ""
      table.insert(items, {
        kind = "thread",
        thread_id = th.id,
        label = string.format(
          "%s (%s) [%s]%s",
          util.truncate_display_width(th.title or th.id, 30),
          th.id,
          table.concat(tags, ", "),
          active
        ),
      })
    end
    floats.open_picker({
      title = "Subagent Source Thread",
      items = items,
      on_select = function(item)
        local prev = state.source_thread_id
        state.source_thread_id = item.kind == "thread" and item.thread_id or nil
        if state.source_thread_id ~= prev then
          state.source_branch_leaf_id = nil
          state.source_entry_id = nil
        end
        render("source_thread_id")
      end,
    })
  end

  local function open_source_branch_picker()
    local tid = util.non_empty(state.source_thread_id)
    local src_th = tid and thread.get(tid) or nil
    if not src_th then
      return
    end
    local items = {
      {
        kind = "default",
        label = "(active leaf / full context)"
          .. (state.source_branch_leaf_id == nil and state.source_entry_id == nil and " *" or ""),
      },
    }

    local branches = thread.list_branches(tid) or {}
    if #branches > 0 then
      table.insert(items, { header = true, label = "Branches" })
      for _, b in ipairs(branches) do
        local lbl = b.label and (" [" .. b.label .. "]") or ""
        local act = b.is_active and " (active)" or ""
        local sel = (state.source_branch_leaf_id == b.entry_id and state.source_entry_id == nil)
            and " *"
          or ""
        table.insert(items, {
          kind = "branch",
          entry_id = b.entry_id,
          label = string.format(
            "branch %s · %d msgs%s%s: %s%s",
            tostring(b.entry_id or "?"),
            b.depth or 0,
            lbl,
            act,
            subagent_source.compact_text(b.text, 32),
            sel
          ),
        })
      end
    end

    local entries = thread.get_history_entries(tid, {
      branch_leaf_id = state.source_branch_leaf_id,
    }) or {}
    local entry_items = {}
    for idx, msg in ipairs(entries) do
      if util.non_empty(msg.entry_id) then
        local lbl = msg.label and (" [" .. msg.label .. "]") or ""
        local sel = state.source_entry_id == msg.entry_id and " *" or ""
        table.insert(entry_items, {
          kind = "entry",
          entry_id = msg.entry_id,
          label = string.format(
            "#%d %s (%s)%s: %s%s",
            idx,
            msg.role or "message",
            msg.entry_id,
            lbl,
            subagent_source.compact_text(msg.text, 32),
            sel
          ),
        })
      end
    end
    if #entry_items > 0 then
      table.insert(items, { header = true, label = "History Cutoff Entry" })
      for _, it in ipairs(entry_items) do
        table.insert(items, it)
      end
    end

    floats.open_picker({
      title = "Subagent Source Branch / Cutoff",
      items = items,
      on_select = function(item)
        if item.kind == "default" then
          state.source_branch_leaf_id = nil
          state.source_entry_id = nil
        elseif item.kind == "branch" then
          state.source_branch_leaf_id = item.entry_id
          state.source_entry_id = nil
        elseif item.kind == "entry" then
          state.source_entry_id = item.entry_id
        end
        render("source_branch")
      end,
    })
  end

  local function open_workspace_picker()
    local worktree_ok = supports_worktree(provider_name)
    local items = {}
    if is_fanout then
      if worktree_ok then
        table.insert(items, {
          mode = "worktree",
          ws_id = nil,
          label = "worktree (isolated per task)"
            .. (state.workspace.mode == "worktree" and " *" or ""),
        })
      end
      local current_active = state.workspace.mode == "current" or not worktree_ok
      table.insert(items, {
        mode = "current",
        ws_id = source_ws.id,
        label = "current (" .. source_ws.name .. ")" .. (current_active and " *" or ""),
      })
    else
      local default_distinct_ws_id = util.non_empty(opts.execution_workspace_id)
      if default_distinct_ws_id == source_ws.id then
        default_distinct_ws_id = nil
      end
      local effective_ws_id = util.non_empty(state.workspace.ws_id)
        or (state.workspace.mode == "worktree" and default_distinct_ws_id or nil)

      if worktree_ok then
        table.insert(items, {
          mode = "worktree",
          ws_id = nil,
          label = "worktree (isolated)"
            .. (state.workspace.mode == "worktree" and not effective_ws_id and " *" or ""),
        })
      end
      local current_active = state.workspace.mode == "current"
        or (not worktree_ok and not effective_ws_id)
      table.insert(items, {
        mode = "current",
        ws_id = source_ws.id,
        label = "current (" .. source_ws.name .. ")" .. (current_active and " *" or ""),
      })
      for _, ws in ipairs(workspace.list()) do
        if ws.id ~= source_ws.id and ws.project_id == source_ws.project_id then
          local active = effective_ws_id == ws.id and " *" or ""
          table.insert(items, {
            mode = "worktree",
            ws_id = ws.id,
            label = string.format("worktree: %s (%s)%s", ws.name, ws.branch or "HEAD", active),
          })
        end
      end
    end
    floats.open_picker({
      title = "Subagent Workspace",
      items = items,
      on_select = function(item)
        dirty_fields.workspace = true
        state.workspace = {
          mode = item.mode,
          ws_id = item.ws_id,
          base_ref = state.workspace and state.workspace.base_ref or nil,
        }
        render("workspace")
      end,
    })
  end

  local function submit_built_fanout(pkg, spawn_opts, submit_ctx)
    local packages, item_metas, build_err = opts.build_fanout(pkg, submit_ctx)
    if not packages or #packages == 0 then
      util.notify("Build fan-out subagents failed: " .. tostring(build_err), vim.log.levels.WARN)
      return nil, build_err or "no fan-out task packages"
    end

    local runs, spawn_errs = subagents.spawn_fanout(packages, spawn_opts)
    if not runs or #runs == 0 then
      local err_msg = type(spawn_errs) == "table"
          and spawn_errs[1]
          and tostring(spawn_errs[1].error)
        or tostring(spawn_errs or "spawn_fanout_failed")
      util.notify("Spawn fan-out failed: " .. err_msg, vim.log.levels.WARN)
      return nil, err_msg
    end

    local failed_indices = {}
    local all_errors = {}
    if type(spawn_errs) == "table" then
      for _, e in ipairs(spawn_errs) do
        if type(e) == "table" and e.index then
          failed_indices[e.index] = true
          table.insert(all_errors, e)
        end
      end
    end

    local adopted_runs = {}
    local adopted_threads = {}
    local adopted_items = {}
    local run_cursor = 0
    for idx, item_pkg in ipairs(packages) do
      if not failed_indices[idx] then
        run_cursor = run_cursor + 1
        local run = runs[run_cursor]
        local meta = type(item_metas) == "table" and item_metas[idx] or nil
        if run then
          local model_provider, model_id = split_model_spec(item_pkg.model)
          local child, adopt_err = thread.adopt_run(run.run_id, {
            parent_thread_id = parent_thread_id,
            fork_entry_id = item_pkg.fork_entry_id,
            entry_lineage = opts.entry_lineage,
            title = (meta and util.non_empty(meta.title)) or derive_title(item_pkg),
            execution_workspace_id = run.execution_workspace_id,
            provider = model_provider,
            model = model_id,
            thinking = item_pkg.thinking,
          })
          if child then
            table.insert(adopted_runs, run)
            table.insert(adopted_threads, child)
            table.insert(adopted_items, {
              run = run,
              thread = child,
              task_package = item_pkg,
              meta = meta,
            })
          else
            table.insert(all_errors, {
              index = idx,
              run_id = run.run_id,
              error = adopt_err or "adopt_failed",
            })
          end
        end
      end
    end

    if #adopted_threads == 0 then
      local err_msg = all_errors[1] and tostring(all_errors[1].error) or "adopt_failed"
      util.notify("Adopt fan-out subagents failed: " .. err_msg, vim.log.levels.WARN)
      return nil, err_msg
    end

    handle.close({ restore_focus = true })

    if pkg.foreground then
      tabline.open_thread(adopted_threads[1].id)
    else
      util.notify(
        string.format("Started %d fan-out subagent(s) in background", #adopted_threads),
        vim.log.levels.INFO
      )
    end

    local result = {
      mode = "fanout",
      run = adopted_runs[1],
      runs = adopted_runs,
      thread = adopted_threads[1],
      threads = adopted_threads,
      items = adopted_items,
      task_package = pkg,
      task_packages = packages,
      errors = #all_errors > 0 and all_errors or nil,
    }
    if type(opts.on_spawn) == "function" then
      opts.on_spawn(result)
    end
    return result, nil
  end

  local function submit_single()
    local pkg, pkg_err = M.build_task_package(state)
    if not pkg then
      util.notify("Invalid subagent task: " .. tostring(pkg_err), vim.log.levels.WARN)
      return nil, pkg_err
    end

    local worktree_ok = supports_worktree(provider_name)
    local exec_ws_id, ws_notice = resolve_execution_workspace(pkg, opts, source_ws, worktree_ok)
    if ws_notice then
      util.notify(ws_notice, vim.log.levels.WARN)
      pkg.workspace = {
        mode = "current",
        ws_id = source_ws.id,
        base_ref = pkg.workspace and pkg.workspace.base_ref or nil,
      }
    end

    local spawn_opts = vim.tbl_extend("force", {}, opts.spawn_opts or {}, {
      parent_thread_id = parent_thread_id,
      source_workspace_id = source_ws.id,
    })
    spawn_opts.execution_workspace_id = exec_ws_id

    local submit_ctx = {
      source_ws = source_ws,
      parent_thread_id = parent_thread_id,
      execution_workspace_id = exec_ws_id,
      worktree_ok = worktree_ok,
    }

    if state.dispatch_mode == "fanout" and type(opts.build_fanout) == "function" then
      return submit_built_fanout(pkg, spawn_opts, submit_ctx)
    end

    local combined_meta = nil
    if type(opts.prepare_combined) == "function" then
      local prepared_pkg, meta, prep_err = opts.prepare_combined(pkg, submit_ctx)
      if not prepared_pkg then
        util.notify("Prepare subagent task failed: " .. tostring(prep_err), vim.log.levels.WARN)
        return nil, prep_err
      end
      pkg = prepared_pkg
      combined_meta = meta
    end

    local run, spawn_err = subagents.spawn(pkg, spawn_opts)
    if not run then
      util.notify("Spawn subagent failed: " .. tostring(spawn_err), vim.log.levels.WARN)
      return nil, spawn_err
    end

    local model_provider, model_id = split_model_spec(pkg.model)
    local effective_entry = pkg.fork_entry_id or pkg.source_entry_id or pkg.source_branch_leaf_id
    local same_prefill = pkg.source_thread_id == initial_source_thread_id
      and effective_entry == initial_effective_entry
    local effective_lineage
    if type(opts.entry_lineage) == "table" and #opts.entry_lineage > 0 and same_prefill then
      effective_lineage = vim.deepcopy(opts.entry_lineage)
    else
      local lineage_tid = pkg.source_thread_id or (pkg.fork_entry_id and parent_thread_id or nil)
      effective_lineage = build_source_lineage(lineage_tid, effective_entry)
    end
    local adopt_fork_entry = nil
    if pkg.fork_entry_id then
      adopt_fork_entry = pkg.fork_entry_id
    elseif pkg.source_thread_id ~= nil and pkg.source_thread_id == parent_thread_id then
      adopt_fork_entry = effective_entry
    end
    local child, adopt_err = thread.adopt_run(run.run_id, {
      parent_thread_id = parent_thread_id,
      fork_entry_id = adopt_fork_entry,
      entry_lineage = effective_lineage,
      title = util.non_empty(opts.title)
        or (combined_meta and util.non_empty(combined_meta.title))
        or derive_title(pkg),
      execution_workspace_id = run.execution_workspace_id,
      provider = model_provider,
      model = model_id,
      thinking = pkg.thinking,
    })
    if not child then
      util.notify("Adopt subagent failed: " .. tostring(adopt_err), vim.log.levels.WARN)
      return nil, adopt_err
    end

    -- Restore origin focus before opening foreground thread so tabline captures the prior view.
    handle.close({ restore_focus = true })

    if pkg.foreground then
      tabline.open_thread(child.id)
    else
      util.notify("Subagent started in background: " .. child.title, vim.log.levels.INFO)
    end

    local result = {
      mode = "combined",
      run = run,
      runs = { run },
      thread = child,
      threads = { child },
      task_package = pkg,
      task_packages = { pkg },
      meta = combined_meta,
    }
    if type(opts.on_spawn) == "function" then
      opts.on_spawn(result)
    end
    return result, nil
  end

  local function submit_fanout()
    local worktree_ok = supports_worktree(provider_name)
    local packages = {}
    for _, entry in ipairs(fanout_entries) do
      local merged = build_fanout_task_input(entry.task, state, dirty_fields, parent_thread_id)
      local pkg, pkg_err = M.build_task_package(merged)
      if not pkg then
        util.notify("Invalid subagent task: " .. tostring(pkg_err), vim.log.levels.WARN)
        return nil, pkg_err
      end
      table.insert(packages, pkg)
    end

    if state.workspace.mode == "worktree" and not worktree_ok then
      util.notify(
        string.format(
          "Worktree isolation unavailable; running in current workspace %s",
          source_ws.name
        ),
        vim.log.levels.WARN
      )
      for _, pkg in ipairs(packages) do
        pkg.workspace = {
          mode = "current",
          ws_id = source_ws.id,
          base_ref = pkg.workspace and pkg.workspace.base_ref or nil,
        }
      end
    elseif state.workspace.mode == "current" then
      for _, pkg in ipairs(packages) do
        pkg.workspace.ws_id = util.non_empty(pkg.workspace.ws_id) or source_ws.id
      end
    end

    local batch_spawn_opts = vim.tbl_extend("force", {}, opts.spawn_opts or {}, {
      parent_thread_id = parent_thread_id,
      source_workspace_id = source_ws.id,
    })

    local runs, spawn_errs = subagents.spawn_fanout(packages, batch_spawn_opts)
    if not runs then
      util.notify("Spawn subagents failed: " .. tostring(spawn_errs), vim.log.levels.WARN)
      return nil, tostring(spawn_errs)
    end

    local failed_by_idx = {}
    if type(spawn_errs) == "table" then
      for _, e in ipairs(spawn_errs) do
        if type(e) == "table" and type(e.index) == "number" then
          failed_by_idx[e.index] = e.error
        end
      end
    end

    local spawned = {}
    local errors = {}
    local run_cursor = 1

    for idx, entry in ipairs(fanout_entries) do
      local pkg = packages[idx]
      if failed_by_idx[idx] ~= nil then
        table.insert(errors, {
          index = idx,
          meta = entry.meta,
          error = failed_by_idx[idx],
        })
      else
        local run = runs[run_cursor]
        run_cursor = run_cursor + 1
        if not run then
          table.insert(errors, {
            index = idx,
            meta = entry.meta,
            error = "missing spawned run",
          })
        else
          local model_provider, model_id = split_model_spec(pkg.model)
          local child, adopt_err = thread.adopt_run(run.run_id, {
            parent_thread_id = parent_thread_id,
            fork_entry_id = pkg.fork_entry_id,
            entry_lineage = entry.entry_lineage or opts.entry_lineage,
            title = util.non_empty(entry.title) or derive_title(pkg),
            execution_workspace_id = run.execution_workspace_id,
            provider = model_provider,
            model = model_id,
            thinking = pkg.thinking,
          })
          if not child then
            table.insert(errors, {
              index = idx,
              run_id = run.run_id,
              meta = entry.meta,
              error = adopt_err,
            })
          else
            table.insert(spawned, {
              index = idx,
              run = run,
              thread = child,
              task_package = pkg,
              meta = entry.meta,
            })
          end
        end
      end
    end

    handle.close({ restore_focus = true })

    local result = {
      spawned = spawned,
      errors = errors,
      count = #spawned,
    }
    if type(opts.on_spawn) == "function" then
      local hook_res = opts.on_spawn(result)
      if type(hook_res) == "table" then
        result = hook_res
      end
    elseif opts.silent_notify ~= true then
      if #spawned > 0 and #errors == 0 then
        util.notify(
          string.format("Started %d subagent(s) in parallel", #spawned),
          vim.log.levels.INFO
        )
      elseif #spawned > 0 then
        util.notify(
          string.format("Started %d subagent(s) (%d failed)", #spawned, #errors),
          vim.log.levels.WARN
        )
      elseif #errors > 0 then
        util.notify(
          string.format("Subagent fan-out failed (%d error(s))", #errors),
          vim.log.levels.WARN
        )
      end
    end

    local final_count = type(result.count) == "number" and result.count or #spawned
    local final_errors = type(result.errors) == "table" and result.errors or errors
    if final_count == 0 and #final_errors > 0 then
      return result, tostring(final_errors[1].error)
    end
    return result, nil
  end

  local submit = is_fanout and submit_fanout or submit_single

  local function cancel()
    handle.close({ restore_focus = true })
    if type(opts.on_cancel) == "function" then
      opts.on_cancel()
    end
  end

  local field_editors = {
    __submit = function()
      return submit()
    end,
    dispatch_mode = function()
      if type(opts.build_fanout) ~= "function" then
        return
      end
      state.dispatch_mode = state.dispatch_mode == "fanout" and "combined" or "fanout"
      render("dispatch_mode")
    end,
    goal = function()
      edit_text_field("goal", "Subagent Goal (required)", state.goal, function(text)
        state.goal = text
      end)
    end,
    completion = function()
      edit_text_field("completion", "Completion Criteria", state.completion, function(text)
        state.completion = util.non_empty(text)
      end)
    end,
    foreground = function()
      state.foreground = not state.foreground
      render("foreground")
    end,
    model = open_model_picker,
    thinking = open_thinking_picker,
    role = function()
      dirty_fields.role = true
      state.role = state.role == "worker" and "reviewer" or "worker"
      render("role")
    end,
    context_mode = function(toggle_only)
      if toggle_only then
        dirty_fields.context_mode = true
        state.context_mode = next_in_cycle(CONTEXT_MODE_ORDER, state.context_mode)
        if state.context_mode ~= "fork" then
          state.fork_entry_id = nil
        end
        render("context_mode")
      else
        open_context_mode_picker()
      end
    end,
    fork_entry_id = function()
      edit_text_field("fork_entry_id", "Fork Entry ID", state.fork_entry_id, function(text)
        state.fork_entry_id = util.non_empty(text)
      end)
    end,
    source_thread_id = open_source_thread_picker,
    source_branch = open_source_branch_picker,
    workspace = function(toggle_only)
      if toggle_only then
        dirty_fields.workspace = true
        local next_mode = state.workspace.mode == "worktree" and "current" or "worktree"
        state.workspace = {
          mode = next_mode,
          ws_id = next_mode == "current" and source_ws.id or nil,
          base_ref = state.workspace.base_ref,
        }
        render("workspace")
      else
        open_workspace_picker()
      end
    end,
    tools = function()
      local cur = state.tools and table.concat(state.tools, ", ") or ""
      edit_text_field("tools", "Allowed Tools (comma-separated)", cur, function(text)
        state.tools = parse_csv_list(text)
      end)
    end,
    skills = function()
      local cur = state.skills and table.concat(state.skills, ", ") or ""
      edit_text_field("skills", "Skills (comma-separated)", cur, function(text)
        state.skills = parse_csv_list(text)
      end)
    end,
    instructions = function()
      edit_text_field("instructions", "Instructions", state.instructions, function(text)
        state.instructions = util.non_empty(text)
      end)
    end,
  }

  local function edit_field(key, toggle_only)
    local editor = key and field_editors[key] or nil
    if editor then
      return editor(toggle_only)
    end
  end

  local function current_key()
    if not handle.is_open() then
      return nil
    end
    local row = vim.api.nvim_win_get_cursor(handle.win)[1]
    return row_to_key[row]
  end

  local map_opts = { buffer = handle.buf, silent = true, nowait = true }
  vim.keymap.set("n", "j", function()
    list.move_cursor(handle.win, selectable, 1)
  end, map_opts)
  vim.keymap.set("n", "k", function()
    list.move_cursor(handle.win, selectable, -1)
  end, map_opts)
  vim.keymap.set("n", "<Down>", function()
    list.move_cursor(handle.win, selectable, 1)
  end, map_opts)
  vim.keymap.set("n", "<Up>", function()
    list.move_cursor(handle.win, selectable, -1)
  end, map_opts)
  vim.keymap.set("n", "<CR>", function()
    edit_field(current_key(), false)
  end, map_opts)
  vim.keymap.set("n", "e", function()
    edit_field(current_key(), false)
  end, map_opts)
  vim.keymap.set("n", "<Space>", function()
    edit_field(current_key(), true)
  end, map_opts)
  vim.keymap.set("n", "<C-CR>", submit, map_opts)
  vim.keymap.set("n", "<C-x><CR>", submit, map_opts)
  vim.keymap.set("n", "<C-s>", submit, map_opts)
  vim.keymap.set("n", "<Esc>", cancel, map_opts)
  vim.keymap.set("n", "q", cancel, map_opts)

  function handle.get_state()
    return vim.deepcopy(state)
  end

  if is_fanout then
    function handle.get_tasks()
      return vim.deepcopy(fanout_entries)
    end
  end

  function handle.set_field(key, value)
    dirty_fields[key] = true
    if key == "workspace" then
      local ws_spec, err = normalize_workspace_spec(value)
      if not ws_spec then
        return false, err
      end
      state.workspace = ws_spec
    elseif key == "context_mode" then
      state.context_mode = value
      if state.context_mode ~= "fork" then
        state.fork_entry_id = nil
      end
    elseif key == "source_thread_id" then
      local next_tid = util.non_empty(value)
      if next_tid ~= state.source_thread_id then
        state.source_branch_leaf_id = nil
        state.source_entry_id = nil
      end
      state.source_thread_id = next_tid
    elseif key == "source_branch_leaf_id" or key == "source_entry_id" then
      state[key] = util.non_empty(value)
    elseif key == "tools" or key == "skills" then
      state[key] = type(value) == "string" and parse_csv_list(value)
        or (type(value) == "table" and vim.deepcopy(value) or nil)
    else
      state[key] = type(value) == "table" and vim.deepcopy(value) or value
    end
    render(key)
    return true, nil
  end

  function handle.edit_current()
    return edit_field(current_key(), false)
  end

  handle.submit = submit
  handle.cancel = cancel
  return handle, nil
end

---@param opts? PideSubagentCreateOpts
---@return table|nil, string|nil
function M.open_fanout(opts)
  opts = opts or {}
  local entries, entries_err = normalize_fanout_entries(opts.task_packages)
  if not entries then
    util.notify("Invalid subagent fan-out tasks: " .. tostring(entries_err), vim.log.levels.WARN)
    return nil, entries_err
  end
  return open_form(opts, entries)
end

---@param opts? PideSubagentCreateOpts
---@return table|nil, string|nil
function M.open(opts)
  opts = opts or {}
  if opts.task_packages ~= nil then
    return M.open_fanout(opts)
  end
  return open_form(opts, nil)
end

return M
