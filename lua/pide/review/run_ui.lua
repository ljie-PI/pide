--- Floating Reviewer launcher, Rework picker, and Incremental Re-review picker UI.
local config = require("pide.config")
local review_fix_loop = require("pide.review.fix_loop")
local review_refs = require("pide.review.refs")
local review_requirement = require("pide.review.requirement")
local review_reviewer = require("pide.review.reviewer")
local review_run = require("pide.review.run")
local review_scope_ui = require("pide.review.scope_ui")
local run_store = require("pide.review.run_store")
local thread = require("pide.thread")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local trim_non_empty = run_store.trim_non_empty
local active_editor = nil

local function short_sha(sha)
  local s = trim_non_empty(sha)
  return s and s:sub(1, 7) or "-"
end

local function format_line_range(range)
  if type(range) ~= "table" then
    return "1"
  end
  local s = math.max(1, math.floor(tonumber(range.start_line) or 1))
  local e = math.max(s, math.floor(tonumber(range.end_line) or s))
  return e > s and string.format("%d-%d", s, e) or tostring(s)
end

local function format_scope_endpoints(scope)
  if type(scope) ~= "table" then
    return "(unresolved)"
  end
  local head_label = scope.head_ref and short_sha(scope.head_ref) or "worktree"
  local range = string.format("%s..%s", short_sha(scope.base_ref), head_label)
  if trim_non_empty(scope.label) and scope.label ~= range then
    return string.format("%s (%s)", scope.label, range)
  end
  return string.format("%s %s", tostring(scope.kind or "uncommitted"), range)
end

local function format_workspace_label(ws_spec, source_ws)
  if type(ws_spec) ~= "table" or ws_spec.mode == "worktree" then
    local target_id = type(ws_spec) == "table" and trim_non_empty(ws_spec.ws_id) or nil
    if target_id and target_id ~= source_ws.id then
      local target = workspace.get(target_id)
      if target then
        return string.format("worktree: %s (%s)", target.name, target.branch or "HEAD")
      end
      return "worktree: " .. target_id
    end
    return "worktree (isolated)"
  end
  return string.format("current (%s)", source_ws.name)
end

local function format_thread_label(tid, fallback)
  local id = trim_non_empty(tid)
  if not id then
    return fallback or "(none)"
  end
  local th = thread.get(id)
  if not th then
    return id .. " (unavailable)"
  end
  return string.format("%s (%s)", review_requirement.truncate_utf8(th.title or th.id, 30), th.id)
end

local function format_axes_label(axes, resolution)
  if type(resolution) == "table" and resolution.degraded then
    return "Standards only (degraded; no requirement found)"
  end
  local std = axes == nil or axes.standards ~= false
  local spec = axes == nil or axes.spec ~= false
  if std and spec then
    return "Standards + Spec"
  elseif std then
    return "Standards only"
  elseif spec then
    return "Spec only"
  end
  return "none (invalid)"
end

local function format_completion_notice(outcome)
  if type(outcome) ~= "table" then
    return nil
  end
  local rev_id = tostring(outcome.review_run_id or "review")
  if outcome.status ~= "completed" then
    return string.format(
      "Reviewer %s (%s): %s",
      tostring(outcome.status or "failed"),
      rev_id,
      tostring(outcome.error or "unknown error")
    )
  end
  local cov = type(outcome.coverage) == "table" and outcome.coverage or {}
  local covered = tonumber(cov.covered_files) or 0
  local total = tonumber(cov.total_files) or 0
  local omitted = tonumber(cov.omitted_count) or #(cov.omitted_files or {})
  local cov_text = cov.partial_coverage
      and string.format("partial %d/%d files (%d omitted)", covered, total, omitted)
    or string.format("full %d/%d files", covered, total)
  local finding_count = type(outcome.findings) == "table" and #outcome.findings or 0
  local verdict = tostring(outcome.verdict or (finding_count > 0 and "findings_found" or "pass"))
  local dock_hint = finding_count > 0 and " · Press <leader>aR to inspect in Comment Dock."
    or " · Press <leader>aR for Comment Dock."
  return string.format(
    "Reviewer completed (%s): %s (%d finding(s), coverage %s)%s",
    rev_id,
    verdict,
    finding_count,
    cov_text,
    dock_hint
  )
end

local function wrap_on_complete(user_cb, silent)
  return function(outcome)
    if not silent then
      local msg = format_completion_notice(outcome)
      if msg then
        local level = (outcome.status == "completed" and not outcome.partial_coverage)
            and vim.log.levels.INFO
          or vim.log.levels.WARN
        util.notify(msg, level)
      end
    end
    if type(user_cb) == "function" then
      user_cb(outcome)
    end
  end
end

local function resolve_initial_scope_spec(ws, opts, ctx)
  if opts.scope ~= nil then
    if type(opts.scope) == "string" then
      local parsed, parse_err = review_scope_ui.parse_review_args(opts.scope)
      if not parsed then
        return nil, parse_err
      end
      if not parsed.scope then
        return nil, "invalid review scope: " .. opts.scope
      end
      return parsed.scope, nil
    end
    return vim.deepcopy(opts.scope), nil
  end
  local diff_snap = type(ctx) == "table" and ctx.current_diff or nil
  if
    type(diff_snap) == "table"
    and diff_snap.ws_id == ws.id
    and type(diff_snap.scope) == "table"
  then
    return vim.deepcopy(diff_snap.scope), nil
  end
  return { kind = "uncommitted" }, nil
end

local function same_ws_thread(ws, tid)
  local id = trim_non_empty(tid)
  if not id then
    return nil
  end
  local th = thread.get(id)
  if not th or th.ws_id ~= ws.id then
    return nil
  end
  return th
end

local function resolve_writable_workspace(opts, label)
  local ws, ws_err = run_store.resolve_workspace(opts.ws_id)
  if not ws then
    if not opts.silent then
      util.notify(label .. ": " .. tostring(ws_err), vim.log.levels.WARN)
    end
    return nil, ws_err
  end
  if workspace.is_read_only(ws) then
    if not opts.silent then
      util.notify(label .. ": workspace is read-only", vim.log.levels.WARN)
    end
    return nil, "workspace is read-only"
  end
  return ws, nil
end

local function resolve_initial_thread(ws, opts)
  if opts.thread_id ~= nil then
    local th = same_ws_thread(ws, opts.thread_id)
    if not th then
      local raw = trim_non_empty(opts.thread_id) and thread.get(opts.thread_id) or nil
      if raw then
        return nil, "thread belongs to a different workspace: " .. tostring(opts.thread_id)
      end
      return nil, "unknown thread: " .. tostring(opts.thread_id)
    end
    return th, nil
  end

  local active_th = same_ws_thread(ws, ui.active_thread_id())
  if active_th then
    return active_th, nil
  end

  local ws_threads = thread.list(ws.id)
  if #ws_threads == 0 then
    return nil, "no_thread_in_workspace"
  end

  return nil, nil
end

local function open_no_thread_prompt(ws, opts, ctx)
  local items = {
    { header = true, label = string.format("Workspace %s has no Threads yet", ws.name) },
    { action = "cancel", label = "Cancel" },
    { action = "create", label = string.format("Create new Thread in %s", ws.name) },
  }
  local picker = ui.floats.open_picker({
    title = "Reviewer · Select or Create Thread",
    footer = "j/k move · Enter confirm · Esc cancel",
    items = items,
    on_select = function(item)
      if item.action == "create" then
        local created, err = thread.create({ ws_id = ws.id })
        if not created then
          if not opts.silent then
            util.notify("Create Thread failed: " .. tostring(err), vim.log.levels.WARN)
          end
          return
        end
        local next_opts = vim.tbl_extend("force", {}, opts, {
          ws_id = ws.id,
          thread_id = created.id,
        })
        M.open_reviewer_launcher(next_opts, ctx)
      elseif type(opts.on_cancel) == "function" then
        opts.on_cancel()
      end
    end,
    on_cancel = opts.on_cancel,
  })
  picker.mode = "no_thread_prompt"
  return picker, nil
end

local function normalize_initial_workspace_spec(ws, opts)
  if type(opts.workspace) == "table" then
    return vim.deepcopy(opts.workspace)
  end
  local exec_id = trim_non_empty(opts.execution_workspace_id)
  if exec_id then
    return {
      mode = exec_id == ws.id and "current" or "worktree",
      ws_id = exec_id,
    }
  end
  return { mode = "worktree", ws_id = nil }
end

local function build_launcher_lines(state, ws)
  local lines = {}
  local row_to_key = {}
  local key_to_row = {}
  local selectable = {}

  local function add_line(text, key)
    table.insert(lines, text)
    local row = #lines
    if key then
      row_to_key[row] = key
      key_to_row[key] = row
      table.insert(selectable, row)
    end
  end

  local res = state.resolution
  local scope_label = state.scope_err and ("ERROR: " .. tostring(state.scope_err))
    or format_scope_endpoints(state.resolved_scope)
  local target_label = state.target_thread_id
      and format_thread_label(state.target_thread_id, "(same as host)")
    or "(same as host Thread)"
  local axes_label = format_axes_label(state.axes, res)

  local req_label
  if state.resolution_err then
    req_label = "BLOCKED: " .. tostring(state.resolution_err)
  elseif res then
    if res.source == "standards_only" then
      req_label = "Standards only (no requirement found)"
    elseif res.source == "disabled" then
      req_label = "(Spec disabled)"
    else
      local ref_part = res.requirement and res.requirement.ref or ""
      local rev_part = (res.requirement and res.requirement.revision)
          and (" @" .. res.requirement.revision)
        or ""
      local sum = res.summary and (" · " .. review_requirement.truncate_utf8(res.summary, 40))
        or ""
      req_label = string.format("[%s] %s%s%s", tostring(res.source), ref_part, rev_part, sum)
    end
  else
    req_label = "(unresolved)"
  end

  add_line(string.format("── Reviewer Confirmation · %s ──", ws.name))
  add_line("  Diff Scope:      " .. scope_label, "scope")
  add_line("  Execution Tree:  " .. format_workspace_label(state.workspace, ws), "workspace")
  add_line(
    "  Host Thread:     " .. format_thread_label(state.thread_id, "(select or create Thread)"),
    "thread_id"
  )
  add_line("  Rework Target:   " .. target_label, "target_thread_id")
  add_line("  Axes:            " .. axes_label, "axes")
  add_line("  Requirement:     " .. req_label, "requirement")
  add_line("  Model:           " .. (trim_non_empty(state.model) or "(default)"), "model")
  add_line("  Thinking:        " .. (trim_non_empty(state.thinking) or "(default)"), "thinking")

  if res and trim_non_empty(res.requirement_text) then
    add_line("── Requirement Preview ──")
    local preview_lines = util.split_lines(res.requirement_text)
    local shown = math.min(#preview_lines, 6)
    for i = 1, shown do
      add_line("    " .. review_requirement.truncate_utf8(preview_lines[i], 68))
    end
    if #preview_lines > shown then
      add_line(string.format("    ... (%d more line(s))", #preview_lines - shown))
    end
  elseif res and res.degraded and res.notice then
    add_line("  Notice: " .. res.notice)
  end

  if state.submit_err then
    add_line("  ! " .. tostring(state.submit_err))
  end

  add_line("")
  local missing_thread = not trim_non_empty(state.thread_id)
  local blocked = missing_thread or state.scope_err ~= nil or state.resolution_err ~= nil
  local submit_label
  if missing_thread then
    submit_label = "  [ Blocked — select or create a host Thread before launch ]"
  elseif blocked then
    submit_label = "  [ Blocked — fix scope or requirement before launch ]"
  else
    submit_label = "  [ Confirm & Launch Reviewer ]"
  end
  add_line(submit_label, "__submit")

  return lines, row_to_key, key_to_row, selectable
end

local function register_active_editor(handle)
  if active_editor and active_editor ~= handle then
    if type(active_editor.is_open) ~= "function" or active_editor.is_open() then
      active_editor.close({ restore_focus = false })
    end
  end
  active_editor = handle
end

local function clear_active_editor(handle)
  if active_editor == handle then
    active_editor = nil
  end
end

local function open_confirmation_float(spec)
  local lines, row_to_key, key_to_row, selectable = spec.build_lines()
  local send_hint = ui.send_keys.format_hint(ui.send_keys.resolve_or_default(config.get().keys))
  local handle
  handle = ui.floats.open({
    relative = "editor",
    lines = lines,
    width = spec.width or 76,
    height = math.min(spec.max_height, math.max(spec.min_height, #lines + 1)),
    title = spec.title,
    footer = spec.footer_prefix .. " · " .. send_hint .. " · Esc cancel",
    focus = true,
    modifiable = false,
    on_close = function()
      clear_active_editor(handle)
    end,
  })
  handle.mode = spec.mode
  handle.field_rows = key_to_row
  register_active_editor(handle)

  local function render(focus_key)
    if not handle.is_open() then
      return
    end
    local prev_row = vim.api.nvim_win_get_cursor(handle.win)[1]
    local prev_key = focus_key or row_to_key[prev_row]
    lines, row_to_key, key_to_row, selectable = spec.build_lines()
    handle.field_rows = key_to_row
    util.write_readonly_lines(handle.buf, lines)
    local target_row = (prev_key and key_to_row[prev_key]) or key_to_row.__submit or selectable[1]
    if target_row then
      pcall(vim.api.nvim_win_set_cursor, handle.win, { target_row, 0 })
    end
  end

  local initial_row = (spec.initial_focus_key and key_to_row[spec.initial_focus_key])
    or key_to_row.__submit
    or selectable[1]
  if initial_row then
    pcall(vim.api.nvim_win_set_cursor, handle.win, { initial_row, 0 })
  end

  local function current_key()
    if not handle.is_open() then
      return nil
    end
    local row = vim.api.nvim_win_get_cursor(handle.win)[1]
    return row_to_key[row]
  end

  local function cancel()
    handle.close({ restore_focus = true })
    if type(spec.on_cancel) == "function" then
      spec.on_cancel()
    end
  end

  local _, key_err = ui.send_keys.bind_composer(handle.buf, config.get().keys, function()
    if type(handle.submit) == "function" then
      handle.submit()
    end
  end)
  if key_err and not spec.silent then
    util.notify(key_err .. " (using safe defaults)", vim.log.levels.WARN)
  end

  local map_opts = { buffer = handle.buf, silent = true, nowait = true }
  vim.keymap.set("n", "j", function()
    ui.list.move_cursor(handle.win, selectable, 1)
  end, map_opts)
  vim.keymap.set("n", "k", function()
    ui.list.move_cursor(handle.win, selectable, -1)
  end, map_opts)
  vim.keymap.set("n", "<Down>", function()
    ui.list.move_cursor(handle.win, selectable, 1)
  end, map_opts)
  vim.keymap.set("n", "<Up>", function()
    ui.list.move_cursor(handle.win, selectable, -1)
  end, map_opts)
  vim.keymap.set("n", "<CR>", function()
    local k = current_key()
    if k then
      spec.on_activate(k, false)
    end
  end, map_opts)
  vim.keymap.set("n", "e", function()
    local k = current_key()
    if k then
      if type(spec.on_edit) == "function" then
        spec.on_edit(k)
      else
        spec.on_activate(k, false)
      end
    end
  end, map_opts)
  if spec.bind_space then
    vim.keymap.set("n", "<Space>", function()
      local k = current_key()
      if k then
        spec.on_activate(k, true)
      end
    end, map_opts)
  end
  vim.keymap.set("n", "<Esc>", cancel, map_opts)
  vim.keymap.set("n", "q", cancel, map_opts)

  handle.cancel = cancel
  return handle, render
end

local function open_launcher_thread_picker(lctx, field_key, allow_same_as_host)
  local ws, state, opts = lctx.ws, lctx.state, lctx.opts
  local items = {}
  if allow_same_as_host then
    table.insert(items, {
      kind = "same",
      label = "(same as host Thread)" .. (state.target_thread_id == nil and " *" or ""),
    })
  end
  for _, th in ipairs(thread.list(ws.id)) do
    local active = state[field_key] == th.id and " *" or ""
    table.insert(items, {
      kind = "thread",
      thread_id = th.id,
      label = string.format(
        "%s (%s) [%s]%s",
        review_requirement.truncate_utf8(th.title or th.id, 32),
        th.id,
        tostring(th.status or "idle"),
        active
      ),
    })
  end
  if not allow_same_as_host then
    table.insert(items, { kind = "create", label = "+ Create new Thread in " .. ws.name })
  end
  ui.floats.open_picker({
    title = allow_same_as_host and "Rework Target Thread" or "Host Thread",
    items = items,
    on_select = function(item)
      if item.kind == "same" then
        state.target_thread_id = nil
      elseif item.kind == "create" then
        local created, err = thread.create({ ws_id = ws.id })
        if not created then
          if not opts.silent then
            util.notify("Create Thread failed: " .. tostring(err), vim.log.levels.WARN)
          end
          return
        end
        state.thread_id = created.id
      elseif item.kind == "thread" then
        state[field_key] = item.thread_id
      end
      lctx.recompute()
      lctx.render(field_key)
    end,
  })
end

local function open_launcher_workspace_picker(lctx)
  local ws, state = lctx.ws, lctx.state
  local items = {
    {
      mode = "worktree",
      ws_id = nil,
      label = "worktree (isolated)"
        .. ((state.workspace.mode == "worktree" and not state.workspace.ws_id) and " *" or ""),
    },
    {
      mode = "current",
      ws_id = ws.id,
      label = string.format(
        "current (%s)%s",
        ws.name,
        state.workspace.mode == "current" and " *" or ""
      ),
    },
  }
  for _, other in ipairs(workspace.list()) do
    if other.id ~= ws.id and other.project_id == ws.project_id then
      local active = state.workspace.ws_id == other.id and " *" or ""
      table.insert(items, {
        mode = "worktree",
        ws_id = other.id,
        label = string.format("worktree: %s (%s)%s", other.name, other.branch or "HEAD", active),
      })
    end
  end
  ui.floats.open_picker({
    title = "Reviewer Execution Worktree",
    items = items,
    on_select = function(item)
      state.workspace = { mode = item.mode, ws_id = item.ws_id }
      state.submit_err = nil
      lctx.render("workspace")
    end,
  })
end

local function open_launcher_requirement_editor(lctx)
  local state = lctx.state
  local items = {
    { kind = "input", label = "Enter / edit requirement text..." },
    { kind = "auto", label = "Auto-discover from selected Thread / Workspace" },
    { kind = "skip", label = "Skip requirement discovery (Standards only)" },
  }
  ui.floats.open_picker({
    title = "Requirement Source",
    items = items,
    on_select = function(item)
      if item.kind == "auto" then
        state.requirement = nil
        state.requirement_text = nil
        lctx.recompute()
        lctx.render("requirement")
      elseif item.kind == "skip" then
        state.requirement = false
        state.requirement_text = nil
        lctx.recompute()
        lctx.render("requirement")
      elseif item.kind == "input" then
        local initial = trim_non_empty(state.requirement_text)
          or (state.resolution and trim_non_empty(state.resolution.requirement_text))
          or ""
        ui.floats.open_input({
          relative = "editor",
          title = "Requirement Text (Spec Axis)",
          initial = initial,
          width = 68,
          height = 5,
          allow_empty = true,
          on_submit = function(text)
            local trimmed = trim_non_empty(text)
            state.requirement = nil
            state.requirement_text = trimmed
            lctx.recompute()
            lctx.render("requirement")
          end,
        })
      end
    end,
  })
end

local function open_launcher_model_picker(lctx)
  local state = lctx.state
  local items = {
    { kind = "default", label = "(default)" },
    { kind = "custom", label = "Custom model..." },
  }
  for _, m in ipairs(thread.available_models(state.thread_id)) do
    local spec = m.provider ~= "" and (m.provider .. "/" .. m.id) or m.id
    local active = (state.model == spec or state.model == m.id) and " *" or ""
    table.insert(items, { kind = "model", value = spec, label = spec .. active })
  end
  ui.floats.open_picker({
    title = "Reviewer Model",
    items = items,
    on_select = function(item)
      if item.kind == "default" then
        state.model = nil
        lctx.render("model")
      elseif item.kind == "custom" then
        ui.floats.open_input({
          relative = "editor",
          title = "Reviewer Model (provider/id or id)",
          initial = state.model or "",
          allow_empty = true,
          on_submit = function(val)
            state.model = trim_non_empty(val)
            lctx.render("model")
          end,
        })
      else
        state.model = item.value
        lctx.render("model")
      end
    end,
  })
end

local function open_launcher_thinking_picker(lctx)
  local state = lctx.state
  local items = { { kind = "default", label = "(default)" } }
  for _, level in ipairs(thread.get_available_thinking_levels(state.thread_id)) do
    local active = state.thinking == level and " *" or ""
    table.insert(items, { kind = "thinking", value = level, label = level .. active })
  end
  ui.floats.open_picker({
    title = "Reviewer Thinking Level",
    items = items,
    on_select = function(item)
      state.thinking = item.kind == "thinking" and item.value or nil
      lctx.render("thinking")
    end,
  })
end

local function cycle_launcher_axes(lctx)
  local state = lctx.state
  local std = state.axes.standards ~= false
  local spec = state.axes.spec ~= false
  if std and spec then
    state.axes = { standards = true, spec = false }
  elseif std and not spec then
    state.axes = { standards = false, spec = true }
  else
    state.axes = { standards = true, spec = true }
  end
  lctx.recompute()
  lctx.render("axes")
end

local function submit_reviewer_launcher(lctx)
  local ws, state, opts, handle = lctx.ws, lctx.state, lctx.opts, lctx.handle
  if workspace.is_read_only(ws) then
    state.submit_err = "workspace is read-only"
    lctx.render("__submit")
    if not opts.silent then
      util.notify("Reviewer launch blocked: workspace is read-only", vim.log.levels.WARN)
    end
    return nil, state.submit_err
  end

  if not trim_non_empty(state.thread_id) then
    state.submit_err = "host Thread is required — select or create a Thread in workspace "
      .. ws.name
    lctx.render("thread_id")
    if not opts.silent then
      util.notify("Reviewer launch blocked: " .. state.submit_err, vim.log.levels.WARN)
    end
    return nil, state.submit_err
  end
  if not same_ws_thread(ws, state.thread_id) then
    state.submit_err = "selected host Thread is unavailable in workspace " .. ws.name
    lctx.render("thread_id")
    if not opts.silent then
      util.notify("Reviewer launch blocked: " .. state.submit_err, vim.log.levels.WARN)
    end
    return nil, state.submit_err
  end
  if state.target_thread_id and not same_ws_thread(ws, state.target_thread_id) then
    state.submit_err = "selected rework target Thread is unavailable in workspace " .. ws.name
    lctx.render("target_thread_id")
    if not opts.silent then
      util.notify("Reviewer launch blocked: " .. state.submit_err, vim.log.levels.WARN)
    end
    return nil, state.submit_err
  end

  -- Re-verify scope, requirement, frozen snapshot, and worktree right before launch.
  lctx.recompute()
  if state.scope_err then
    state.submit_err = state.scope_err
    lctx.render("scope")
    if not opts.silent then
      util.notify("Reviewer launch blocked: " .. tostring(state.scope_err), vim.log.levels.WARN)
    end
    return nil, state.scope_err
  end
  if state.resolution_err or not state.resolution then
    state.submit_err = state.resolution_err or "invalid requirement resolution"
    lctx.render("requirement")
    if not opts.silent then
      util.notify("Reviewer launch blocked: " .. tostring(state.submit_err), vim.log.levels.WARN)
    end
    return nil, state.submit_err
  end

  local frozen_scope, frozen_err = review_refs.resolve_frozen_scope(ws.root, state.scope_spec, {
    include_unsaved_buffers = state.include_unsaved_buffers,
  })
  if not frozen_scope then
    state.submit_err = frozen_err
    lctx.render("scope")
    if not opts.silent then
      util.notify("Reviewer launch blocked: " .. tostring(frozen_err), vim.log.levels.WARN)
    end
    return nil, frozen_err
  end

  local exec_ws_id = type(state.workspace) == "table" and trim_non_empty(state.workspace.ws_id)
    or nil
  local exec_ok, exec_err = review_reviewer.validate_execution_workspace(ws, frozen_scope, {
    workspace = state.workspace,
    execution_workspace_id = exec_ws_id,
  })
  if not exec_ok then
    state.submit_err = exec_err
    lctx.render("workspace")
    if not opts.silent then
      util.notify("Reviewer launch blocked: " .. tostring(exec_err), vim.log.levels.WARN)
    end
    return nil, exec_err
  end

  local started, start_err = review_reviewer.start_reviewer_run({
    ws_id = ws.id,
    thread_id = state.thread_id,
    target_thread_id = state.target_thread_id,
    axes = state.axes,
    requirement = state.requirement,
    requirement_text = state.requirement_text,
    scope = state.scope_spec,
    snapshot_sha = frozen_scope.snapshot_sha,
    include_unsaved_buffers = state.include_unsaved_buffers,
    workspace = state.workspace,
    execution_workspace_id = exec_ws_id,
    model = state.model,
    thinking = state.thinking,
    tools = opts.tools,
    skills = opts.skills,
    foreground = opts.foreground,
    provider = opts.provider,
    budget = opts.budget,
    command = opts.command,
    timeout_ms = opts.timeout_ms,
    adopt = opts.adopt,
    silent = opts.silent,
    on_complete = wrap_on_complete(opts.on_complete, opts.silent),
  })
  if not started then
    state.submit_err = start_err
    lctx.render("__submit")
    if not opts.silent then
      util.notify("Reviewer launch failed: " .. tostring(start_err), vim.log.levels.WARN)
    end
    return nil, start_err
  end

  handle.close({ restore_focus = true })
  if not opts.silent then
    local cov = started.coverage or {}
    local cov_part = cov.partial_coverage
        and string.format("partial %d/%d", cov.covered_files or 0, cov.total_files or 0)
      or string.format("%d/%d files", cov.covered_files or 0, cov.total_files or 0)
    util.notify(
      string.format(
        "Started Reviewer %s (%s, %s)",
        started.review_run.review_run_id,
        format_scope_endpoints(state.resolved_scope),
        cov_part
      ),
      vim.log.levels.INFO
    )
  end
  if type(opts.on_launch) == "function" then
    opts.on_launch(started)
  end
  return started, nil
end

---@param opts? table
---@param ctx? { current_diff?: PideReviewSnapshot|nil }
---@return table|nil, string|nil
function M.open_reviewer_launcher(opts, ctx)
  opts = opts or {}
  local ws, ws_err = resolve_writable_workspace(opts, "Reviewer launcher")
  if not ws then
    return nil, ws_err
  end

  local scope_spec, scope_parse_err = resolve_initial_scope_spec(ws, opts, ctx)
  if not scope_spec then
    if not opts.silent then
      util.notify("Reviewer launcher: " .. tostring(scope_parse_err), vim.log.levels.WARN)
    end
    return nil, scope_parse_err
  end

  local resolved_scope, scope_err = review_refs.resolve_scope(ws.root, scope_spec)
  if not resolved_scope then
    if not opts.silent then
      util.notify("Reviewer launcher: " .. tostring(scope_err), vim.log.levels.WARN)
    end
    return nil, scope_err
  end

  local host_th, th_err = resolve_initial_thread(ws, opts)
  if th_err then
    if th_err == "no_thread_in_workspace" then
      return open_no_thread_prompt(ws, opts, ctx)
    end
    if not opts.silent then
      util.notify("Reviewer launcher: " .. tostring(th_err), vim.log.levels.WARN)
    end
    return nil, th_err
  end

  local target_tid = nil
  if opts.target_thread_id ~= nil and opts.target_thread_id ~= false then
    local target_th = same_ws_thread(ws, opts.target_thread_id)
    if not target_th then
      local msg = "target_thread_id must belong to workspace " .. ws.name
      if not opts.silent then
        util.notify("Reviewer launcher: " .. msg, vim.log.levels.WARN)
      end
      return nil, msg
    end
    target_tid = target_th.id
  end

  local init_axes, axes_err = run_store.validate_axes(opts.axes)
  if not init_axes then
    if not opts.silent then
      util.notify("Reviewer launcher: " .. tostring(axes_err), vim.log.levels.WARN)
    end
    return nil, axes_err
  end

  local state = {
    ws_id = ws.id,
    scope_spec = scope_spec,
    resolved_scope = resolved_scope,
    scope_err = nil,
    workspace = normalize_initial_workspace_spec(ws, opts),
    thread_id = host_th and host_th.id or nil,
    target_thread_id = target_tid,
    axes = init_axes,
    requirement = opts.requirement,
    requirement_text = opts.requirement_text,
    model = trim_non_empty(opts.model) or (host_th and trim_non_empty(host_th.model)) or nil,
    thinking = trim_non_empty(opts.thinking)
      or (host_th and trim_non_empty(host_th.thinking))
      or nil,
    include_unsaved_buffers = opts.include_unsaved_buffers == true,
    resolution = nil,
    resolution_err = nil,
    submit_err = nil,
  }

  local function recompute_preview()
    local resolved, s_err = review_refs.resolve_scope(ws.root, state.scope_spec)
    state.resolved_scope = resolved
    state.scope_err = s_err

    local res, r_err = review_requirement.resolve_requirement_fallback({
      ws = ws,
      ws_id = ws.id,
      thread_id = state.thread_id or false,
      target_thread_id = state.target_thread_id,
      axes = state.axes,
      requirement = state.requirement,
      requirement_text = state.requirement_text,
    })
    state.resolution = res
    state.resolution_err = r_err
    state.submit_err = nil
  end

  recompute_preview()

  local lctx = {
    ws = ws,
    state = state,
    opts = opts,
    recompute = recompute_preview,
  }

  local field_handlers = {
    __submit = function()
      return submit_reviewer_launcher(lctx)
    end,
    scope = function()
      review_scope_ui.open_scope_picker(ws, {
        silent = opts.silent,
        on_select = function(next_scope)
          state.scope_spec = next_scope
          recompute_preview()
          lctx.render("scope")
        end,
      }, function() end)
    end,
    workspace = function(toggle_only)
      if toggle_only then
        local next_mode = state.workspace.mode == "worktree" and "current" or "worktree"
        state.workspace = {
          mode = next_mode,
          ws_id = next_mode == "current" and ws.id or nil,
        }
        state.submit_err = nil
        lctx.render("workspace")
      else
        open_launcher_workspace_picker(lctx)
      end
    end,
    thread_id = function()
      open_launcher_thread_picker(lctx, "thread_id", false)
    end,
    target_thread_id = function()
      open_launcher_thread_picker(lctx, "target_thread_id", true)
    end,
    axes = function()
      cycle_launcher_axes(lctx)
    end,
    requirement = function()
      open_launcher_requirement_editor(lctx)
    end,
    model = function()
      open_launcher_model_picker(lctx)
    end,
    thinking = function()
      open_launcher_thinking_picker(lctx)
    end,
  }

  local handle, render = open_confirmation_float({
    mode = "reviewer_launcher",
    title = "Reviewer Launcher · Confirm Scope & Requirement",
    footer_prefix = "j/k move · Enter edit/launch · Space toggle",
    min_height = 14,
    max_height = 26,
    silent = opts.silent,
    initial_focus_key = state.thread_id and "__submit" or "thread_id",
    bind_space = true,
    build_lines = function()
      return build_launcher_lines(state, ws)
    end,
    on_activate = function(k, toggle_only)
      if field_handlers[k] then
        field_handlers[k](toggle_only)
      end
    end,
    on_cancel = opts.on_cancel,
  })
  lctx.handle = handle
  lctx.render = render

  function handle.get_state()
    return vim.deepcopy(state)
  end

  function handle.set_field(key, value)
    if key == "scope" then
      state.scope_spec = vim.deepcopy(value)
    elseif key == "workspace" then
      state.workspace = vim.deepcopy(value)
    elseif key == "axes" then
      state.axes = vim.deepcopy(value)
    else
      state[key] = type(value) == "table" and vim.deepcopy(value) or value
    end
    recompute_preview()
    render(key)
    return true
  end

  function handle.refresh()
    recompute_preview()
    render()
  end

  function handle.submit()
    return submit_reviewer_launcher(lctx)
  end

  return handle, nil
end

local function list_runs_newest_first(ws_id)
  local runs = review_run.list_review_runs(ws_id)
  local out = {}
  for i = #runs, 1, -1 do
    table.insert(out, runs[i])
  end
  return out
end

local function open_rework_findings_picker(ws, rev_run, opts)
  local open_findings, run_rev, list_err =
    review_fix_loop.list_dispatchable_findings(ws.id, rev_run.review_run_id, opts)
  if not open_findings then
    if not opts.silent then
      util.notify("Rework failed: " .. tostring(list_err), vim.log.levels.WARN)
    end
    return nil, list_err
  end
  if #open_findings == 0 then
    local msg = "no dispatchable open findings for " .. rev_run.review_run_id
    if not opts.silent then
      util.notify("Rework: " .. msg, vim.log.levels.INFO)
    end
    return nil, msg
  end

  local all_ids = {}
  for _, f in ipairs(open_findings) do
    table.insert(all_ids, f.finding_id)
  end

  local rev_label = short_sha(run_rev)
  local items = {
    {
      header = true,
      label = string.format(
        "%s · rev:%s · %d open finding(s)",
        rev_run.review_run_id,
        rev_label,
        #open_findings
      ),
    },
    {
      kind = "all_auto",
      finding_ids = all_ids,
      mode = opts.mode or "auto",
      label = string.format("Route all %d open finding(s) (Follow-up / auto)", #open_findings),
    },
    {
      kind = "all_subagent",
      finding_ids = all_ids,
      mode = "subagent",
      label = string.format("Route all %d open finding(s) -> New Subagent", #open_findings),
    },
    { header = true, label = "Individual Open Findings" },
  }

  for _, f in ipairs(open_findings) do
    table.insert(items, {
      kind = "single",
      finding_ids = { f.finding_id },
      mode = opts.mode or "auto",
      finding = f,
      label = string.format(
        "[%s] %s:%s · %s (rev:%s)",
        tostring(f.severity),
        tostring(f.file),
        format_line_range(f.range),
        review_requirement.truncate_utf8(f.summary or "", 40),
        short_sha(f.revision or run_rev)
      ),
    })
  end

  return ui.floats.open_picker({
    title = "Rework Findings · " .. rev_run.review_run_id,
    footer = "j/k move · Enter route rework · Esc close",
    items = items,
    width = 76,
    on_select = function(item)
      local res, err = review_fix_loop.route_rework(ws.id, rev_run.review_run_id, {
        finding_ids = item.finding_ids,
        revision = run_rev,
        mode = item.mode,
        thread_id = opts.thread_id,
        target_thread_id = opts.target_thread_id,
        parent_thread_id = opts.parent_thread_id,
        workspace = opts.workspace,
        execution_workspace_id = opts.execution_workspace_id,
        instructions = opts.instructions,
        model = opts.model,
        thinking = opts.thinking,
        foreground = opts.foreground,
        provider = opts.provider,
        budget = opts.budget,
        command = opts.command,
        timeout_ms = opts.timeout_ms,
        silent = opts.silent,
      })
      if not res then
        if not opts.silent then
          util.notify("Rework failed: " .. tostring(err), vim.log.levels.WARN)
        end
        if type(opts.on_error) == "function" then
          opts.on_error(err)
        end
        return
      end
      if not opts.silent then
        util.notify(
          string.format(
            "Routed %d finding(s) from %s via %s -> %s",
            #res.finding_ids,
            rev_run.review_run_id,
            tostring(res.route),
            tostring(res.thread_id or res.run_id or "")
          ),
          vim.log.levels.INFO
        )
      end
      if type(opts.on_rework) == "function" then
        opts.on_rework(res)
      end
    end,
    on_cancel = opts.on_cancel,
  }),
    nil
end

---@param opts? table
---@return table|nil, string|nil
function M.open_rework_picker(opts)
  opts = opts or {}
  local ws, ws_err = resolve_writable_workspace(opts, "Rework picker")
  if not ws then
    return nil, ws_err
  end

  if trim_non_empty(opts.review_run_id) then
    local rev_run = review_run.get_review_run(opts.review_run_id, ws.id)
    if not rev_run then
      local msg = "unknown review run: " .. tostring(opts.review_run_id)
      if not opts.silent then
        util.notify("Rework picker: " .. msg, vim.log.levels.WARN)
      end
      return nil, msg
    end
    return open_rework_findings_picker(ws, rev_run, opts)
  end

  local runs = list_runs_newest_first(ws.id)
  if #runs == 0 then
    local msg = "no review runs"
    if not opts.silent then
      util.notify("No historical ReviewRuns in workspace " .. ws.name, vim.log.levels.INFO)
    end
    return nil, msg
  end

  local items = {}
  for _, run in ipairs(runs) do
    local open_findings, run_rev =
      review_fix_loop.list_dispatchable_findings(ws.id, run.review_run_id)
    if open_findings and #open_findings > 0 then
      table.insert(items, {
        review_run = run,
        review_run_id = run.review_run_id,
        open_count = #open_findings,
        revision = run_rev,
        label = string.format(
          "%s · rev:%s · %d open finding(s) [%s]",
          run.review_run_id,
          short_sha(run_rev),
          #open_findings,
          tostring(run.status)
        ),
      })
    end
  end

  if #items == 0 then
    local msg = "no open findings"
    if not opts.silent then
      util.notify(
        "No ReviewRuns with dispatchable open findings in " .. ws.name,
        vim.log.levels.INFO
      )
    end
    return nil, msg
  end

  return ui.floats.open_picker({
    title = "Select ReviewRun for Rework",
    footer = "j/k move · Enter inspect open findings · Esc close",
    items = items,
    width = 76,
    on_select = function(item)
      open_rework_findings_picker(ws, item.review_run, opts)
    end,
    on_cancel = opts.on_cancel,
  }),
    nil
end

local function build_rereview_lines(state, ws, prior_run, inc_scope, open_count, total_count)
  local lines = {}
  local row_to_key = {}
  local key_to_row = {}
  local selectable = {}

  local function add_line(text, key)
    table.insert(lines, text)
    local row = #lines
    if key then
      row_to_key[row] = key
      key_to_row[key] = row
      table.insert(selectable, row)
    end
  end

  local diff = review_requirement.diff_requirements(
    prior_run.requirement,
    prior_run.requirement_text,
    state.requirement,
    state.requirement_text
  )
  local req_tag = diff.changed and "[switched] " or "[reused] "
  local req_display
  if type(state.requirement) == "table" then
    req_display = string.format(
      "%s%s:%s%s",
      req_tag,
      tostring(state.requirement.kind),
      tostring(state.requirement.ref),
      state.requirement.revision and (" @" .. state.requirement.revision) or ""
    )
  elseif trim_non_empty(state.requirement_text) then
    req_display = req_tag .. review_requirement.truncate_utf8(state.requirement_text, 48)
  else
    req_display = "(Standards only)"
  end

  add_line(
    string.format(
      "── Incremental Re-Review · %s (%s) ──",
      prior_run.review_run_id,
      ws.name
    )
  )
  add_line(
    string.format(
      "  Incremental Scope: %s..%s (%d file(s), uncommitted=%s)",
      short_sha(inc_scope.base_ref),
      short_sha(inc_scope.head_ref),
      #(inc_scope.changed_files or {}),
      tostring(inc_scope.has_uncommitted == true)
    )
  )
  add_line(string.format("  Prior Findings:    %d open / %d total", open_count, total_count))
  add_line("  Axes:              " .. format_axes_label(state.axes, nil))
  add_line("  Requirement:       " .. req_display, "requirement")

  if diff.changed then
    add_line("── Requirement Change ──")
    for _, l in ipairs(diff.lines) do
      add_line("  " .. l)
    end
  end

  if state.submit_err then
    add_line("  ! " .. tostring(state.submit_err))
  end

  add_line("")
  add_line("  [ Confirm & Start Incremental Re-Review ]", "__submit")
  return lines, row_to_key, key_to_row, selectable
end

local function open_rereview_requirement_picker(ws, prior_run, state, render)
  local items = {
    { kind = "keep", label = "Keep prior verified requirement" },
    { kind = "refresh", label = "Refresh from current Thread Plan / fallback" },
    { kind = "custom", label = "Enter custom requirement text..." },
  }
  ui.floats.open_picker({
    title = "Re-Review Requirement",
    items = items,
    on_select = function(item)
      if item.kind == "keep" then
        state.axes = vim.deepcopy(prior_run.axes)
        state.requirement = vim.deepcopy(prior_run.requirement)
        state.requirement_text = prior_run.requirement_text
        render("requirement")
      elseif item.kind == "refresh" then
        local resolved, r_err = review_requirement.resolve_requirement_fallback({
          ws = ws,
          ws_id = ws.id,
          thread_id = prior_run.thread_id,
          target_thread_id = prior_run.target_thread_id,
          axes = { standards = true, spec = true },
        })
        if not resolved then
          state.submit_err = r_err
          render("requirement")
          return
        end
        state.axes = resolved.axes
        state.requirement = resolved.requirement
        state.requirement_text = resolved.requirement_text
        state.submit_err = nil
        render("requirement")
      elseif item.kind == "custom" then
        ui.floats.open_input({
          relative = "editor",
          title = "New Requirement Text for Re-Review",
          initial = state.requirement_text or "",
          width = 68,
          height = 5,
          allow_empty = false,
          on_submit = function(text)
            local resolved = review_requirement.resolve_requirement_fallback({
              ws = ws,
              ws_id = ws.id,
              axes = { standards = state.axes.standards ~= false, spec = true },
              requirement_text = text,
            })
            if resolved then
              state.axes = resolved.axes
              state.requirement = resolved.requirement
              state.requirement_text = resolved.requirement_text
              state.submit_err = nil
            end
            render("requirement")
          end,
        })
      end
    end,
  })
end

local function submit_rereview_confirm(ws, prior_run, state, opts, handle, render)
  local call_opts = vim.tbl_extend("force", {}, opts, {
    axes = state.axes,
    on_complete = wrap_on_complete(opts.on_complete, opts.silent),
  })
  call_opts.requirement = state.requirement
  call_opts.requirement_text = state.requirement_text
  local started, err =
    review_fix_loop.start_incremental_rereview(ws.id, prior_run.review_run_id, call_opts)
  if not started then
    state.submit_err = err
    render("__submit")
    if not opts.silent then
      util.notify("Incremental re-review failed: " .. tostring(err), vim.log.levels.WARN)
    end
    if type(opts.on_error) == "function" then
      opts.on_error(err)
    end
    return nil, err
  end

  handle.close({ restore_focus = true })
  if not opts.silent then
    util.notify(
      string.format(
        "Started incremental re-review %s (parent %s)",
        started.review_run.review_run_id,
        prior_run.review_run_id
      ),
      vim.log.levels.INFO
    )
  end
  if type(opts.on_rereview) == "function" then
    opts.on_rereview(started)
  end
  return started, nil
end

local function open_rereview_confirm(ws, prior_run, opts)
  local inc_scope, scope_err =
    review_fix_loop.compute_incremental_scope(ws.id, prior_run.review_run_id, opts)
  if not inc_scope then
    if not opts.silent then
      util.notify("Incremental re-review failed: " .. tostring(scope_err), vim.log.levels.WARN)
    end
    return nil, scope_err
  end

  local all_findings = review_run.list_findings(prior_run.review_run_id, ws.id)
  local open_findings = review_fix_loop.list_dispatchable_findings(ws.id, prior_run.review_run_id)
    or {}

  local state = {
    axes = vim.deepcopy(opts.axes ~= nil and opts.axes or prior_run.axes),
    requirement = vim.deepcopy(
      opts.requirement ~= nil and opts.requirement or prior_run.requirement
    ),
    requirement_text = opts.requirement_text ~= nil and opts.requirement_text
      or prior_run.requirement_text,
    submit_err = nil,
  }

  local handle, render
  handle, render = open_confirmation_float({
    mode = "rereview_confirm",
    title = "Incremental Re-Review · " .. prior_run.review_run_id,
    footer_prefix = "j/k move · Enter switch/confirm",
    min_height = 12,
    max_height = 24,
    silent = opts.silent,
    build_lines = function()
      return build_rereview_lines(state, ws, prior_run, inc_scope, #open_findings, #all_findings)
    end,
    on_activate = function(k)
      if k == "requirement" then
        open_rereview_requirement_picker(ws, prior_run, state, render)
      elseif k == "__submit" then
        submit_rereview_confirm(ws, prior_run, state, opts, handle, render)
      end
    end,
    on_edit = function(k)
      if k == "requirement" then
        open_rereview_requirement_picker(ws, prior_run, state, render)
      end
    end,
    on_cancel = opts.on_cancel,
  })

  function handle.get_state()
    return vim.deepcopy(state)
  end

  function handle.set_requirement(req, req_text, axes)
    if axes ~= nil then
      state.axes = vim.deepcopy(axes)
    end
    state.requirement = vim.deepcopy(req)
    state.requirement_text = req_text
    state.submit_err = nil
    render("requirement")
  end

  function handle.submit()
    return submit_rereview_confirm(ws, prior_run, state, opts, handle, render)
  end

  return handle, nil
end

---@param opts? table
---@return table|nil, string|nil
function M.open_rereview_picker(opts)
  opts = opts or {}
  local ws, ws_err = resolve_writable_workspace(opts, "Re-review picker")
  if not ws then
    return nil, ws_err
  end

  if trim_non_empty(opts.review_run_id) then
    local prior = review_run.get_review_run(opts.review_run_id, ws.id)
    if not prior then
      local msg = "unknown review run: " .. tostring(opts.review_run_id)
      if not opts.silent then
        util.notify("Re-review picker: " .. msg, vim.log.levels.WARN)
      end
      return nil, msg
    end
    return open_rereview_confirm(ws, prior, opts)
  end

  local runs = list_runs_newest_first(ws.id)
  local items = {}
  for _, run in ipairs(runs) do
    local rev = run_store.run_revision(run)
    if rev then
      local findings = review_run.list_findings(run.review_run_id, ws.id)
      local req_part = type(run.requirement) == "table"
          and (tostring(run.requirement.kind) .. ":" .. review_requirement.truncate_utf8(
            run.requirement.ref,
            24
          ))
        or "Standards only"
      table.insert(items, {
        review_run = run,
        review_run_id = run.review_run_id,
        revision = rev,
        label = string.format(
          "%s · rev:%s · %s · %d finding(s) [%s]",
          run.review_run_id,
          short_sha(rev),
          req_part,
          #findings,
          tostring(run.status)
        ),
      })
    end
  end

  if #items == 0 then
    local msg = "no review runs"
    if not opts.silent then
      util.notify(
        "No historical ReviewRuns available for re-review in " .. ws.name,
        vim.log.levels.INFO
      )
    end
    return nil, msg
  end

  return ui.floats.open_picker({
    title = "Select ReviewRun for Incremental Re-Review",
    footer = "j/k move · Enter confirm incremental re-review · Esc close",
    items = items,
    width = 76,
    on_select = function(item)
      open_rereview_confirm(ws, item.review_run, opts)
    end,
    on_cancel = opts.on_cancel,
  }),
    nil
end

---@return table|nil
function M.current_launcher()
  if active_editor and active_editor.is_open() then
    return active_editor
  end
  active_editor = nil
  return nil
end

---@return boolean
function M.save_active_editor()
  local cur = M.current_launcher()
  if not cur then
    return false
  end
  if vim.api.nvim_get_current_buf() ~= cur.buf then
    return false
  end
  cur.submit()
  return true
end

function M.reset()
  if active_editor then
    active_editor.close({ restore_focus = false })
    active_editor = nil
  end
end

return M
