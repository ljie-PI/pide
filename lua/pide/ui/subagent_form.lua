--- Subagent creation form state, capability helpers, field formatting, and conflict choices.
local subagent_source = require("pide.ui.subagent_source")
local subagents = require("pide.subagents")
local thread = require("pide.thread")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local VALID_ROLES = {
  worker = true,
  reviewer = true,
}

---@param provider_name? string
---@return string[]
function M.supported_context_modes(provider_name)
  return subagents.supported_context_modes(provider_name)
end

---@param mode any
---@param provider_name? string
---@return boolean, string|nil, string[]
function M.validate_context_mode(mode, provider_name)
  return subagents.validate_context_mode(mode, provider_name)
end

---@param provider_name? string
---@return boolean
function M.supports_worktree(provider_name)
  local caps = subagents.effective_capabilities(provider_name)
  return type(caps) == "table" and type(caps.optional) == "table" and caps.optional.worktree == true
end

---@param err any
---@return boolean
function M.is_workspace_conflict(err)
  return type(err) == "table" and err.code == "workspace_input_conflict"
end

---@param value any
---@return table|nil, string|nil
function M.normalize_workspace_spec(value)
  return subagents.normalize_workspace_spec(value)
end

---@param text any
---@return string[]|nil
function M.parse_csv_list(text)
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

---@param source_thread_id string|nil
---@param effective_entry string|nil
---@return table[]
function M.build_source_lineage(source_thread_id, effective_entry)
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

---@param items string[]
---@param current string
---@return string
function M.next_in_cycle(items, current)
  for idx, val in ipairs(items) do
    if val == current then
      return items[(idx % #items) + 1]
    end
  end
  return items[1]
end

---@param pkg table
---@param opts table
---@param source_ws table
---@param worktree_ok boolean
---@return string|nil, string|nil
function M.resolve_execution_workspace(pkg, opts, source_ws, worktree_ok)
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

---@param ws_spec table|nil
---@param form_ctx table|nil
---@return string
function M.format_workspace_value(ws_spec, form_ctx)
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

---@param task_packages any
---@return table[]|nil, string|nil
function M.normalize_fanout_entries(task_packages)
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

---@param opts table
---@param parent_thread_id string|nil
---@param parent_th table|nil
---@param fanout_entries table[]|nil
---@param supported_modes string[]
---@return table
function M.build_initial_state(opts, parent_thread_id, parent_th, fanout_entries, supported_modes)
  local prefill = type(opts.task) == "table" and opts.task or {}
  local first_task = fanout_entries and fanout_entries[1] and fanout_entries[1].task or {}
  local raw_ws = prefill.workspace ~= nil and prefill.workspace or first_task.workspace
  local ws_spec = M.normalize_workspace_spec(raw_ws) or { mode = "worktree" }
  local raw_ctx = prefill.context_mode ~= nil and prefill.context_mode or first_task.context_mode
  local allowed = (type(supported_modes) == "table" and #supported_modes > 0) and supported_modes
    or { "fresh" }
  local context_mode = (type(raw_ctx) == "string" and vim.tbl_contains(allowed, raw_ctx))
      and raw_ctx
    or allowed[1]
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

  local raw_targets = prefill.target_files ~= nil and prefill.target_files or prefill.files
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
    target_files = type(raw_targets) == "table" and vim.deepcopy(raw_targets) or nil,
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
    format = function(state, form_ctx)
      local supported = form_ctx and form_ctx.supported_context_modes or { "fresh" }
      if not vim.tbl_contains(supported, state.context_mode) then
        return string.format(
          "%s (unsupported; supported: %s)",
          tostring(state.context_mode),
          table.concat(supported, ", ")
        )
      end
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
      return M.format_workspace_value(state.workspace, form_ctx)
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

---@param state table
---@param form_ctx table
---@return string[], table<integer, string>, table<string, integer>, integer[]
function M.build_form_lines(state, form_ctx)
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

---@param entry_task table
---@param state table
---@param dirty_fields table
---@param parent_thread_id string|nil
---@return table
function M.build_fanout_task_input(entry_task, state, dirty_fields, parent_thread_id)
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

---@param conflict table
---@param source_ws table|nil
---@return table[]
function M.build_conflict_picker_items(conflict, source_ws)
  local exec_ws = conflict.execution_workspace_id and workspace.get(conflict.execution_workspace_id)
    or nil
  local exec_label = (exec_ws and util.non_empty(exec_ws.name))
    or conflict.execution_workspace_id
    or conflict.execution_root
    or "execution workspace"
  local source_label = (source_ws and util.non_empty(source_ws.name))
    or conflict.source_workspace_id
    or conflict.source_root
    or "source workspace"

  local items = {
    { header = true, label = conflict.reason or "Workspace input conflict" },
  }
  if util.non_empty(conflict.source_root) then
    table.insert(items, { header = true, label = "Source (A): " .. conflict.source_root })
  end
  if util.non_empty(conflict.execution_root) then
    table.insert(items, { header = true, label = "Execution (B): " .. conflict.execution_root })
  end
  if type(conflict.files) == "table" and #conflict.files > 0 then
    table.insert(items, { header = true, label = "Files: " .. table.concat(conflict.files, ", ") })
  end
  table.insert(items, {
    kind = "continue_in_execution",
    label = string.format("Continue in execution workspace (%s)", exec_label),
  })
  table.insert(items, {
    kind = "share_source",
    label = string.format("Explicitly share source workspace (%s)", source_label),
  })
  table.insert(items, {
    kind = "cancel",
    label = "Cancel (keep form open)",
  })
  return items
end

return M
