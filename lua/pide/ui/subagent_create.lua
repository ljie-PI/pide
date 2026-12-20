--- Unified subagent creation float (input, capability-driven pickers, and conflict choices).
local floats = require("pide.ui.floats")
local list = require("pide.ui.list")
local subagent_form = require("pide.ui.subagent_form")
local subagent_source = require("pide.ui.subagent_source")
local subagents = require("pide.subagents")
local tabline = require("pide.ui.tabline")
local thread = require("pide.thread")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

---@param input table
---@param opts? table
---@return PideTaskPackage|nil, string|nil
function M.build_task_package(input, opts)
  local pkg, err = subagents.build_task_package(input, opts)
  if not pkg then
    return nil, err
  end
  subagent_source.enrich_task_package(pkg)
  return pkg, nil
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
      worktree_ok = subagent_form.supports_worktree(provider_name),
      supported_context_modes = subagent_form.supported_context_modes(provider_name),
      is_fanout = is_fanout,
      fanout_entries = fanout_entries,
      allow_fanout = type(opts.build_fanout) == "function",
    }
  end

  local initial_modes = subagent_form.supported_context_modes(provider_name)
  local state = subagent_form.build_initial_state(
    opts,
    parent_thread_id,
    parent_th,
    fanout_entries,
    initial_modes
  )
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

  local lines, row_to_key, key_to_row, selectable =
    subagent_form.build_form_lines(state, build_form_ctx())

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
    lines, row_to_key, key_to_row, selectable =
      subagent_form.build_form_lines(state, build_form_ctx())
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
    local supported = subagent_form.supported_context_modes(provider_name)
    local items = {}
    for _, mode in ipairs(supported) do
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
    local worktree_ok = subagent_form.supports_worktree(provider_name)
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

    local items = {}
    for idx, item_pkg in ipairs(packages) do
      local meta = type(item_metas) == "table" and item_metas[idx] or nil
      table.insert(items, {
        task_package = item_pkg,
        title = meta and util.non_empty(meta.title) or nil,
        fork_entry_id = item_pkg.fork_entry_id,
        entry_lineage = opts.entry_lineage,
        meta = meta,
      })
    end

    local batch, batch_err = thread.spawn_subagent_fanout(items, {
      spawn_opts = spawn_opts,
      parent_thread_id = parent_thread_id,
      source_workspace_id = source_ws.id,
      entry_lineage = opts.entry_lineage,
    })
    if not batch then
      local err_msg = type(batch_err) == "table" and batch_err[1] and tostring(batch_err[1].error)
        or tostring(batch_err or "spawn_fanout_failed")
      util.notify("Spawn fan-out failed: " .. err_msg, vim.log.levels.WARN)
      return nil, batch_err or err_msg
    end

    if batch.count == 0 then
      local first_err = batch.errors[1] and batch.errors[1].error or "adopt_failed"
      util.notify("Adopt fan-out subagents failed: " .. tostring(first_err), vim.log.levels.WARN)
      return nil, first_err
    end

    handle.close({ restore_focus = true })

    if pkg.foreground then
      tabline.open_thread(batch.threads[1].id)
    else
      util.notify(
        string.format("Started %d fan-out subagent(s) in background", #batch.threads),
        vim.log.levels.INFO
      )
    end

    local result = {
      mode = "fanout",
      run = batch.runs[1],
      runs = batch.runs,
      thread = batch.threads[1],
      threads = batch.threads,
      items = batch.spawned,
      task_package = pkg,
      task_packages = packages,
      errors = #batch.errors > 0 and batch.errors or nil,
    }
    if type(opts.on_spawn) == "function" then
      opts.on_spawn(result)
    end
    return result, nil
  end

  local submit_single

  local function open_conflict_picker(conflict)
    floats.open_picker({
      title = "Workspace Input Conflict",
      footer = "j/k move · Enter choose · Esc cancel",
      items = subagent_form.build_conflict_picker_items(conflict, source_ws),
      on_select = function(item)
        if item.kind == "continue_in_execution" then
          submit_single({
            workspace_conflict_resolution = "continue_in_execution",
            interactive = false,
          })
        elseif item.kind == "share_source" then
          dirty_fields.workspace = true
          state.workspace = {
            mode = "current",
            ws_id = source_ws.id,
            base_ref = state.workspace and state.workspace.base_ref or nil,
          }
          render("workspace")
          submit_single({ interactive = false })
        end
      end,
    })
  end

  submit_single = function(submit_opts)
    submit_opts = type(submit_opts) == "table" and submit_opts or {}

    local pkg, pkg_err = M.build_task_package(state, {
      enforce_capabilities = true,
      provider = provider_name,
    })
    if not pkg then
      render()
      util.notify("Invalid subagent task: " .. tostring(pkg_err), vim.log.levels.WARN)
      return nil, pkg_err
    end

    local worktree_ok = subagent_form.supports_worktree(provider_name)
    local exec_ws_id, ws_notice =
      subagent_form.resolve_execution_workspace(pkg, opts, source_ws, worktree_ok)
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
    if submit_opts.workspace_conflict_resolution ~= nil then
      spawn_opts.workspace_conflict_resolution = submit_opts.workspace_conflict_resolution
    end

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
      if meta and type(meta.spawn_opts) == "table" then
        spawn_opts = vim.tbl_extend("force", spawn_opts, meta.spawn_opts)
      end
    end

    local effective_entry = pkg.fork_entry_id or pkg.source_entry_id or pkg.source_branch_leaf_id
    local same_prefill = pkg.source_thread_id == initial_source_thread_id
      and effective_entry == initial_effective_entry
    local effective_lineage
    if type(opts.entry_lineage) == "table" and #opts.entry_lineage > 0 and same_prefill then
      effective_lineage = vim.deepcopy(opts.entry_lineage)
    else
      local lineage_tid = pkg.source_thread_id or (pkg.fork_entry_id and parent_thread_id or nil)
      effective_lineage = subagent_form.build_source_lineage(lineage_tid, effective_entry)
    end
    local adopt_fork_entry = nil
    if pkg.fork_entry_id then
      adopt_fork_entry = pkg.fork_entry_id
    elseif pkg.source_thread_id ~= nil and pkg.source_thread_id == parent_thread_id then
      adopt_fork_entry = effective_entry
    end

    local launched, launch_err = thread.spawn_subagent(pkg, {
      spawn_opts = spawn_opts,
      parent_thread_id = parent_thread_id,
      fork_entry_id = adopt_fork_entry,
      entry_lineage = effective_lineage,
      title = util.non_empty(opts.title)
        or (combined_meta and util.non_empty(combined_meta.title))
        or nil,
    })
    if not launched then
      if subagent_form.is_workspace_conflict(launch_err) then
        if submit_opts.interactive ~= false and handle.is_open() then
          open_conflict_picker(launch_err)
        end
        return nil, launch_err
      end
      util.notify("Spawn subagent failed: " .. tostring(launch_err), vim.log.levels.WARN)
      return nil, launch_err
    end

    local run = launched.run
    local child = launched.thread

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
    local worktree_ok = subagent_form.supports_worktree(provider_name)
    local items = {}
    for _, entry in ipairs(fanout_entries) do
      local merged =
        subagent_form.build_fanout_task_input(entry.task, state, dirty_fields, parent_thread_id)
      local pkg, pkg_err = M.build_task_package(merged, {
        enforce_capabilities = true,
        provider = provider_name,
      })
      if not pkg then
        render()
        util.notify("Invalid subagent task: " .. tostring(pkg_err), vim.log.levels.WARN)
        return nil, pkg_err
      end
      table.insert(items, {
        task_package = pkg,
        title = util.non_empty(entry.title),
        fork_entry_id = pkg.fork_entry_id,
        entry_lineage = entry.entry_lineage or opts.entry_lineage,
        meta = entry.meta,
      })
    end

    if state.workspace.mode == "worktree" and not worktree_ok then
      util.notify(
        string.format(
          "Worktree isolation unavailable; running in current workspace %s",
          source_ws.name
        ),
        vim.log.levels.WARN
      )
      for _, item in ipairs(items) do
        local pkg = item.task_package
        pkg.workspace = {
          mode = "current",
          ws_id = source_ws.id,
          base_ref = pkg.workspace and pkg.workspace.base_ref or nil,
        }
      end
    elseif state.workspace.mode == "current" then
      for _, item in ipairs(items) do
        item.task_package.workspace.ws_id = util.non_empty(item.task_package.workspace.ws_id)
          or source_ws.id
      end
    end

    local batch_spawn_opts = vim.tbl_extend("force", {}, opts.spawn_opts or {}, {
      parent_thread_id = parent_thread_id,
      source_workspace_id = source_ws.id,
    })

    local batch, batch_err = thread.spawn_subagent_fanout(items, {
      spawn_opts = batch_spawn_opts,
      parent_thread_id = parent_thread_id,
      source_workspace_id = source_ws.id,
      entry_lineage = opts.entry_lineage,
    })
    if not batch then
      util.notify("Spawn subagents failed: " .. tostring(batch_err), vim.log.levels.WARN)
      return nil, batch_err
    end

    handle.close({ restore_focus = true })

    local result = {
      spawned = batch.spawned,
      errors = batch.errors,
      count = batch.count,
    }
    if type(opts.on_spawn) == "function" then
      local hook_res = opts.on_spawn(result)
      if type(hook_res) == "table" then
        result = hook_res
      end
    elseif opts.silent_notify ~= true then
      if #batch.spawned > 0 and #batch.errors == 0 then
        util.notify(
          string.format("Started %d subagent(s) in parallel", #batch.spawned),
          vim.log.levels.INFO
        )
      elseif #batch.spawned > 0 then
        util.notify(
          string.format("Started %d subagent(s) (%d failed)", #batch.spawned, #batch.errors),
          vim.log.levels.WARN
        )
      elseif #batch.errors > 0 then
        util.notify(
          string.format("Subagent fan-out failed (%d error(s))", #batch.errors),
          vim.log.levels.WARN
        )
      end
    end

    local final_count = type(result.count) == "number" and result.count or #batch.spawned
    local final_errors = type(result.errors) == "table" and result.errors or batch.errors
    if final_count == 0 and #final_errors > 0 then
      return result, final_errors[1].error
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
      local supported = subagent_form.supported_context_modes(provider_name)
      if toggle_only then
        dirty_fields.context_mode = true
        state.context_mode = subagent_form.next_in_cycle(supported, state.context_mode)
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
        state.tools = subagent_form.parse_csv_list(text)
      end)
    end,
    skills = function()
      local cur = state.skills and table.concat(state.skills, ", ") or ""
      edit_text_field("skills", "Skills (comma-separated)", cur, function(text)
        state.skills = subagent_form.parse_csv_list(text)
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
  vim.keymap.set("n", "<C-CR>", function()
    submit()
  end, map_opts)
  vim.keymap.set("n", "<C-x><CR>", function()
    submit()
  end, map_opts)
  vim.keymap.set("n", "<C-s>", function()
    submit()
  end, map_opts)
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
    if key == "workspace" then
      local ws_spec, err = subagent_form.normalize_workspace_spec(value)
      if not ws_spec then
        return false, err
      end
      dirty_fields[key] = true
      state.workspace = ws_spec
    elseif key == "context_mode" then
      local ok_mode, mode_err = subagent_form.validate_context_mode(value, provider_name)
      if not ok_mode then
        return false, mode_err
      end
      dirty_fields[key] = true
      state.context_mode = value
      if state.context_mode ~= "fork" then
        state.fork_entry_id = nil
      end
    elseif key == "source_thread_id" then
      dirty_fields[key] = true
      local next_tid = util.non_empty(value)
      if next_tid ~= state.source_thread_id then
        state.source_branch_leaf_id = nil
        state.source_entry_id = nil
      end
      state.source_thread_id = next_tid
    elseif key == "source_branch_leaf_id" or key == "source_entry_id" then
      dirty_fields[key] = true
      state[key] = util.non_empty(value)
    elseif key == "tools" or key == "skills" then
      dirty_fields[key] = true
      state[key] = type(value) == "string" and subagent_form.parse_csv_list(value)
        or (type(value) == "table" and vim.deepcopy(value) or nil)
    else
      dirty_fields[key] = true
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
  local entries, entries_err = subagent_form.normalize_fanout_entries(opts.task_packages)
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
