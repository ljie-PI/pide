--- Pure PideTaskPackage builder and unified subagent creation float.
local floats = require("pide.ui.floats")
local list = require("pide.ui.list")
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

  return {
    goal = goal,
    completion = completion,
    role = role,
    instructions = instructions,
    context_mode = context_mode,
    fork_entry_id = fork_entry_id,
    source_thread_id = source_thread_id,
    comment_ids = comment_ids,
    comment_block = comment_block,
    attachments = attachments,
    workspace = ws_spec,
    tools = tools,
    skills = skills,
    model = model,
    thinking = thinking,
    foreground = foreground,
    dedupe_key = dedupe_key,
  },
    nil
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
  local default_exec_ws_id = form_ctx and util.non_empty(form_ctx.default_exec_ws_id) or nil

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

local function build_initial_state(opts, parent_thread_id)
  local prefill = type(opts.task) == "table" and opts.task or {}
  local ws_spec = normalize_workspace_spec(prefill.workspace) or { mode = "worktree" }
  local context_mode = VALID_CONTEXT_MODES[prefill.context_mode] and prefill.context_mode or "fresh"

  return {
    goal = type(prefill.goal) == "string" and prefill.goal or "",
    completion = util.non_empty(prefill.completion),
    role = VALID_ROLES[prefill.role] and prefill.role or "worker",
    instructions = util.non_empty(prefill.instructions),
    context_mode = context_mode,
    fork_entry_id = context_mode == "fork" and util.non_empty(prefill.fork_entry_id) or nil,
    source_thread_id = util.non_empty(prefill.source_thread_id) or parent_thread_id,
    comment_ids = type(prefill.comment_ids) == "table" and vim.deepcopy(prefill.comment_ids) or {},
    comment_block = util.non_empty(prefill.comment_block),
    attachments = type(prefill.attachments) == "table" and vim.deepcopy(prefill.attachments) or {},
    workspace = ws_spec,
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

local function build_form_lines(state, form_ctx)
  local lines = {}
  local row_to_key = {}
  local key_to_row = {}
  local selectable = {}

  for _, field in ipairs(FORM_FIELDS) do
    local visible = not field.conditional
      or state.context_mode == "fork"
      or state.fork_entry_id ~= nil
    if visible then
      table.insert(
        lines,
        string.format("  %-13s %s", field.label .. ":", field.format(state, form_ctx))
      )
      local row = #lines
      row_to_key[row] = field.key
      key_to_row[field.key] = row
      table.insert(selectable, row)
    end
  end

  local context_notes = {}
  if #(state.comment_ids or {}) > 0 then
    table.insert(context_notes, string.format("comments=%d", #state.comment_ids))
  end
  if #(state.attachments or {}) > 0 then
    table.insert(context_notes, string.format("attachments=%d", #state.attachments))
  end
  if util.non_empty(state.source_thread_id) then
    table.insert(context_notes, "source=" .. state.source_thread_id)
  end
  if #context_notes > 0 then
    table.insert(lines, "")
    table.insert(lines, "  Context: " .. table.concat(context_notes, " · "))
  end

  table.insert(lines, "")
  table.insert(lines, "  [ Spawn Subagent ]")
  local submit_row = #lines
  row_to_key[submit_row] = "__submit"
  key_to_row.__submit = submit_row
  table.insert(selectable, submit_row)

  return lines, row_to_key, key_to_row, selectable
end

---@class PideSubagentCreateOpts
---@field task? table
---@field parent_thread_id? string
---@field source_workspace_id? string
---@field execution_workspace_id? string
---@field entry_lineage? string[]
---@field title? string
---@field spawn_opts? table
---@field on_spawn? fun(res: table)
---@field on_cancel? fun()

---@param opts? PideSubagentCreateOpts
---@return table|nil, string|nil
function M.open(opts)
  opts = opts or {}

  local parent_thread_id = util.non_empty(opts.parent_thread_id)
  if not parent_thread_id then
    local active_th = tabline.resolve_active_thread()
    parent_thread_id = active_th and active_th.id or nil
  end
  local parent_th = parent_thread_id and thread.get(parent_thread_id) or nil

  local source_ws = (opts.source_workspace_id and workspace.get(opts.source_workspace_id))
    or (parent_th and workspace.get(parent_th.ws_id))
    or workspace.current()
  if not source_ws then
    util.notify("No active workspace for subagent creation", vim.log.levels.WARN)
    return nil, "no active workspace"
  end

  local provider_name = opts.spawn_opts and opts.spawn_opts.provider or nil
  local function build_form_ctx()
    return {
      source_ws = source_ws,
      default_exec_ws_id = util.non_empty(opts.execution_workspace_id),
      worktree_ok = supports_worktree(provider_name),
    }
  end

  local state = build_initial_state(opts, parent_thread_id)
  local lines, row_to_key, key_to_row, selectable = build_form_lines(state, build_form_ctx())

  local handle = floats.open({
    relative = "editor",
    lines = lines,
    width = 72,
    height = math.min(20, math.max(12, #lines + 1)),
    title = "Create Subagent Task",
    footer = "j/k move · Enter/e edit · Space toggle · <C-CR>/<C-x><CR> spawn · Esc cancel",
    focus = true,
    modifiable = false,
  })
  handle.field_rows = key_to_row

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

  if selectable[1] then
    pcall(vim.api.nvim_win_set_cursor, handle.win, { selectable[1], 0 })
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
          state.model = nil
          render("model")
        elseif item.kind == "custom" then
          edit_text_field("model", "Subagent Model (provider/id or id)", state.model, function(val)
            state.model = util.non_empty(val)
          end)
        else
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
        state.context_mode = item.value
        if state.context_mode ~= "fork" then
          state.fork_entry_id = nil
        end
        render("context_mode")
      end,
    })
  end

  local function open_workspace_picker()
    local worktree_ok = supports_worktree(provider_name)
    local default_distinct_ws_id = util.non_empty(opts.execution_workspace_id)
    if default_distinct_ws_id == source_ws.id then
      default_distinct_ws_id = nil
    end
    local effective_ws_id = util.non_empty(state.workspace.ws_id)
      or (state.workspace.mode == "worktree" and default_distinct_ws_id or nil)

    local items = {}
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
    floats.open_picker({
      title = "Subagent Workspace",
      items = items,
      on_select = function(item)
        state.workspace = {
          mode = item.mode,
          ws_id = item.ws_id,
          base_ref = state.workspace and state.workspace.base_ref or nil,
        }
        render("workspace")
      end,
    })
  end

  local function submit()
    local pkg, pkg_err = M.build_task_package(state)
    if not pkg then
      util.notify("Invalid subagent task: " .. tostring(pkg_err), vim.log.levels.WARN)
      return nil, pkg_err
    end

    local exec_ws_id, ws_notice =
      resolve_execution_workspace(pkg, opts, source_ws, supports_worktree(provider_name))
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

    local run, spawn_err = subagents.spawn(pkg, spawn_opts)
    if not run then
      util.notify("Spawn subagent failed: " .. tostring(spawn_err), vim.log.levels.WARN)
      return nil, spawn_err
    end

    local model_provider, model_id = split_model_spec(pkg.model)
    local child, adopt_err = thread.adopt_run(run.run_id, {
      parent_thread_id = parent_thread_id,
      fork_entry_id = pkg.fork_entry_id,
      entry_lineage = opts.entry_lineage,
      title = util.non_empty(opts.title) or derive_title(pkg),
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
      run = run,
      thread = child,
      task_package = pkg,
    }
    if type(opts.on_spawn) == "function" then
      opts.on_spawn(result)
    end
    return result, nil
  end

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
      state.role = state.role == "worker" and "reviewer" or "worker"
      render("role")
    end,
    context_mode = function(toggle_only)
      if toggle_only then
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
    workspace = function(toggle_only)
      if toggle_only then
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

  function handle.set_field(key, value)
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

return M
