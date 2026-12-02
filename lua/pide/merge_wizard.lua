--- Three-step keyboard Handoff Merge wizard (`<leader>am`, `pide://merge`) over `view_stack`.
local floats = require("pide.floats")
local merge = require("pide.merge")
local merge_summary = require("pide.merge_summary")
local pide = require("pide")
local send_keys = require("pide.send_keys")
local tabline = require("pide.tabline")
local thread = require("pide.thread")
local util = require("pide.util")
local view_stack = require("pide.view_stack")
local workspace = require("pide.workspace")

local M = {}

M.BANNER =
  "Context-only Handoff Merge: merges Thread context only — never merges or moves source code."

local THINKING_LEVELS = { "off", "minimal", "low", "medium", "high", "xhigh" }

local open_wizards = {}
local active_editor = nil

local function is_wizard_visible(st)
  return st.frame ~= nil
    and st.frame.win ~= nil
    and st.frame.buf ~= nil
    and vim.api.nvim_win_is_valid(st.frame.win)
    and vim.api.nvim_buf_is_valid(st.frame.buf)
    and vim.api.nvim_win_get_buf(st.frame.win) == st.frame.buf
end

local function close_child_floats(st)
  if st.editor and st.editor.is_open() then
    st.editor.close({ restore_focus = false })
  end
  st.editor = nil
  if st.picker and st.picker.is_open() then
    st.picker.close({ restore_focus = false })
  end
  st.picker = nil
end

local function format_model_label(provider, model)
  if type(model) ~= "string" or model == "" then
    return "(default)"
  end
  if type(provider) == "string" and provider ~= "" then
    return provider .. "/" .. model
  end
  return model
end

local function step_winbar(step)
  if step == 1 then
    return " pide://merge · [1 Select Sources]  2 Target & Config  3 Summary & Confirm"
      .. " · Space toggle · Enter next · q back "
  end
  if step == 2 then
    return " pide://merge · 1 Select Sources  [2 Target & Config]  3 Summary & Confirm"
      .. " · w target · M model · T thinking · b back · Enter next · q cancel "
  end
  return " pide://merge · 1 Select Sources  2 Target & Config  [3 Summary & Confirm]"
    .. " · e edit · b back · Enter create · q cancel "
end

local function step_header_lines(step)
  local bar
  if step == 1 then
    bar = "[1 Select Sources] -> 2 Target & Config -> 3 Summary & Confirm"
  elseif step == 2 then
    bar = "1 Select Sources -> [2 Target & Config] -> 3 Summary & Confirm"
  else
    bar = "1 Select Sources -> 2 Target & Config -> [3 Summary & Confirm]"
  end
  return {
    "Handoff Merge · " .. bar,
    "! " .. M.BANNER,
    string.rep("─", 78),
  }
end

local function selected_source_ids(st)
  local ids = {}
  local seen = {}
  for _, th in ipairs(merge.project_threads(st.project_id)) do
    if st.selected[th.id] and not seen[th.id] then
      seen[th.id] = true
      table.insert(ids, th.id)
    end
  end
  return ids
end

local function build_step1_lines(st)
  local lines = step_header_lines(1)
  st.sources = merge.project_threads(st.project_id)
  st.row_to_thread = {}
  st.selectable_rows = {}

  local count = 0
  for _, th in ipairs(st.sources) do
    if st.selected[th.id] then
      count = count + 1
    end
  end

  table.insert(
    lines,
    string.format(
      "Step 1 · Select at least 2 source Threads in this Project (%d selected):",
      count
    )
  )
  table.insert(lines, "")

  if #st.sources == 0 then
    table.insert(lines, "  (no Threads available in current Project)")
  else
    for _, th in ipairs(st.sources) do
      local ws = workspace.get(th.ws_id)
      local ws_label = ws and string.format("%s · %s", ws.name, ws.branch or "HEAD")
        or tostring(th.ws_id)
      local mark = st.selected[th.id] and "[x]" or "[ ]"
      local row = #lines + 1
      table.insert(
        lines,
        string.format(
          "  %s %s  [%s]  (%s, origin:%s, %d msgs)",
          mark,
          th.title or th.id,
          ws_label,
          th.status or "idle",
          th.origin or "new",
          #(th.messages or {})
        )
      )
      st.row_to_thread[row] = th.id
      table.insert(st.selectable_rows, row)
    end
  end

  table.insert(lines, "")
  if st.notice then
    table.insert(lines, "WARNING: " .. st.notice)
    table.insert(lines, "")
  end
  table.insert(lines, "Keys: j/k move · Space toggle · Enter next step · q/Esc cancel")
  return lines
end

local function format_target_line(st)
  if st.validation and st.validation.same_workspace then
    local ws = workspace.get(st.validation.shared_ws_id)
    local label = ws and string.format("%s [%s]", ws.name, ws.branch or "HEAD")
      or tostring(st.validation.shared_ws_id)
    return string.format("Target Workspace: %s (auto — same workspace)", label)
  end
  if st.target_mode == "existing" and st.target_ws_id then
    local ws = workspace.get(st.target_ws_id)
    local label = ws and string.format("%s [%s]", ws.name, ws.branch or "HEAD")
      or tostring(st.target_ws_id)
    return string.format("Target Workspace: %s (existing workspace)", label)
  end
  if st.target_mode == "managed" and st.managed_spec then
    local base_ref = (st.managed_spec.base_ref and st.managed_spec.base_ref ~= "")
        and st.managed_spec.base_ref
      or "HEAD"
    return string.format(
      "Target Workspace: [New Managed Workspace] name=%s · base_ref=%s",
      tostring(st.managed_spec.name),
      base_ref
    )
  end
  return "Target Workspace: <select with w>  (required for cross-workspace Merge)"
end

local function build_step2_lines(st)
  local lines = step_header_lines(2)
  local sources = st.validation and st.validation.sources or {}
  table.insert(lines, string.format("Step 2 · Target Workspace & Config (%d sources):", #sources))
  for _, th in ipairs(sources) do
    local ws = workspace.get(th.ws_id)
    local ws_label = ws and string.format("%s · %s", ws.name, ws.branch or "HEAD")
      or tostring(th.ws_id)
    table.insert(lines, string.format("  - %s  [%s]", th.title or th.id, ws_label))
  end

  table.insert(lines, "")
  table.insert(lines, "Strategy: Handoff — no fabricated shared history prefix")
  table.insert(lines, format_target_line(st))
  table.insert(lines, "Model (M): " .. format_model_label(st.provider, st.model))
  table.insert(lines, "Thinking (T): " .. tostring(st.thinking or "(default)"))
  table.insert(lines, "")
  if st.notice then
    table.insert(lines, "WARNING: " .. st.notice)
    table.insert(lines, "")
  end
  table.insert(
    lines,
    "Keys: w target workspace · M model · T thinking · b/<BS> back"
      .. " · Enter generate summary · q cancel"
  )
  return lines
end

local function format_summary_source_label(st)
  local res = st.summary_result
  if st.summary_edited then
    local base = (res and res.fallback) and "Template fallback" or "Pi"
    return "Edited (from " .. base .. ")"
  end
  if res and res.source == "pi" then
    return "Pi"
  end
  if res and res.fallback then
    return "Template fallback (" .. tostring(res.fallback_reason or "unavailable") .. ")"
  end
  return "Template"
end

local function build_step3_lines(st)
  local lines = step_header_lines(3)
  table.insert(lines, "Step 3 · Summary Preview, Edit & Confirm:")
  table.insert(lines, format_target_line(st))
  table.insert(
    lines,
    string.format(
      "Model: %s · Thinking: %s · Strategy: handoff",
      format_model_label(st.provider, st.model),
      tostring(st.thinking or "(default)")
    )
  )
  table.insert(lines, "Source: " .. format_summary_source_label(st))
  table.insert(lines, "Result Thread opens as `idle` (no automatic Agent turn).")
  table.insert(lines, string.rep("─", 78))

  for _, line in ipairs(vim.split(st.summary_text or "", "\n", { plain = true })) do
    table.insert(lines, line)
  end

  table.insert(lines, string.rep("─", 78))
  if st.notice then
    table.insert(lines, "WARNING: " .. st.notice)
  end
  table.insert(
    lines,
    "Keys: e edit summary · b/<BS> back · Enter create idle Thread · q/Esc cancel"
  )
  return lines
end

local function render_state(st, focus_thread_id)
  if not st.frame or not vim.api.nvim_buf_is_valid(st.frame.buf) then
    return
  end
  local visible = is_wizard_visible(st)
  local prev_row = visible and vim.api.nvim_win_get_cursor(st.frame.win)[1] or nil
  local prev_tid = (st.step == 1 and prev_row) and st.row_to_thread[prev_row] or nil
  local wanted_tid = focus_thread_id or prev_tid

  local lines
  if st.step == 1 then
    lines = build_step1_lines(st)
  elseif st.step == 2 then
    lines = build_step2_lines(st)
  else
    lines = build_step3_lines(st)
  end

  st.frame.win_opts.winbar = step_winbar(st.step)
  if visible then
    vim.wo[st.frame.win].winbar = st.frame.win_opts.winbar
  end

  vim.bo[st.frame.buf].modifiable = true
  vim.api.nvim_buf_set_lines(st.frame.buf, 0, -1, false, lines)
  vim.bo[st.frame.buf].modifiable = false
  vim.bo[st.frame.buf].modified = false

  if visible then
    if st.step == 1 then
      local target_row = st.selectable_rows[1]
      if wanted_tid then
        for row, tid in pairs(st.row_to_thread) do
          if tid == wanted_tid then
            target_row = row
            break
          end
        end
      end
      if target_row then
        pcall(vim.api.nvim_win_set_cursor, st.frame.win, { target_row, 0 })
      end
    else
      pcall(vim.api.nvim_win_set_cursor, st.frame.win, { 1, 0 })
    end
  end
end

local function move_step1(st, delta)
  if not is_wizard_visible(st) or #st.selectable_rows == 0 then
    return
  end
  local cur = vim.api.nvim_win_get_cursor(st.frame.win)[1]
  local idx = 1
  for i, r in ipairs(st.selectable_rows) do
    if r == cur then
      idx = i
      break
    elseif r > cur then
      local target = delta > 0 and r or st.selectable_rows[math.max(1, i - 1)]
      vim.api.nvim_win_set_cursor(st.frame.win, { target, 0 })
      return
    end
  end
  local next_idx = ((idx - 1 + delta) % #st.selectable_rows) + 1
  vim.api.nvim_win_set_cursor(st.frame.win, { st.selectable_rows[next_idx], 0 })
end

local function move_cursor_line(st, delta)
  if not is_wizard_visible(st) then
    return
  end
  local count = vim.api.nvim_buf_line_count(st.frame.buf)
  local cur = vim.api.nvim_win_get_cursor(st.frame.win)[1]
  local next_row = math.max(1, math.min(count, cur + delta))
  vim.api.nvim_win_set_cursor(st.frame.win, { next_row, 0 })
end

local function init_default_model_config(st)
  local first = st.validation and st.validation.sources[1] or {}
  local cfg = pide.config.agent or {}
  if st.model == nil then
    st.model = cfg.model or first.model
    st.provider = cfg.provider or first.provider
  end
  if st.thinking == nil then
    st.thinking = cfg.thinking or first.thinking
  end
end

local function advance_from_step1(st)
  local ids = selected_source_ids(st)
  local validation, err = merge.validate_sources(ids)
  if not validation then
    st.notice = err
    util.notify(tostring(err), vim.log.levels.WARN)
    render_state(st)
    return
  end
  st.validation = validation
  st.notice = nil
  if validation.same_workspace then
    st.target_mode = "auto"
    st.target_ws_id = validation.shared_ws_id
    st.managed_spec = nil
  else
    st.target_mode = nil
    st.target_ws_id = nil
    st.managed_spec = nil
  end
  init_default_model_config(st)
  st.step = 2
  render_state(st)
end

local function prompt_managed_workspace(st)
  st.picker = floats.open_input({
    relative = "editor",
    title = "New Managed Workspace · Name",
    footer = "Enter confirm · Esc cancel",
    on_submit = function(name)
      st.picker = floats.open_input({
        relative = "editor",
        title = "New Managed Workspace · Base Ref",
        initial = "HEAD",
        footer = "Enter confirm (default HEAD) · Esc cancel",
        on_submit = function(base_ref)
          st.picker = nil
          st.target_mode = "managed"
          st.target_ws_id = nil
          st.managed_spec = {
            name = name,
            base_ref = base_ref,
            worktree_base = st.opts.worktree_base,
            silent = st.opts.silent,
          }
          st.notice = nil
          render_state(st)
        end,
        on_cancel = function()
          st.picker = nil
        end,
      })
    end,
    on_cancel = function()
      st.picker = nil
    end,
  })
end

local function pick_target_workspace(st)
  if st.step ~= 2 or not st.validation then
    return
  end
  if st.validation.same_workspace then
    util.notify("All selected sources share one Workspace (auto-reused)", vim.log.levels.INFO)
    return
  end

  local items = { { header = true, label = "Same-Project Workspaces" } }
  for _, ws in ipairs(merge.project_workspaces(st.project_id)) do
    local active = (st.target_mode == "existing" and st.target_ws_id == ws.id) and " *" or ""
    table.insert(items, {
      kind = "existing",
      ws_id = ws.id,
      label = string.format("%s [%s]%s", ws.name, ws.branch or "HEAD", active),
    })
  end
  table.insert(items, { header = true, label = "New Isolated Worktree" })
  table.insert(items, {
    kind = "managed",
    label = "Create new Managed Workspace...",
  })

  st.picker = floats.open_picker({
    title = "Select Target Workspace",
    footer = "j/k move · Enter select · Esc cancel",
    items = items,
    on_select = function(item)
      st.picker = nil
      if item.kind == "existing" then
        st.target_mode = "existing"
        st.target_ws_id = item.ws_id
        st.managed_spec = nil
        st.notice = nil
        render_state(st)
      elseif item.kind == "managed" then
        prompt_managed_workspace(st)
      end
    end,
    on_cancel = function()
      st.picker = nil
    end,
  })
end

local function pick_model(st)
  if st.step ~= 2 or not st.validation then
    return
  end
  local first_id = st.validation.sources[1] and st.validation.sources[1].id or nil
  local items = { { header = true, label = "Model for Merged Thread" } }
  for _, m in ipairs(thread.available_models(first_id)) do
    local active = (m.id == st.model) and " *" or ""
    local prov = m.provider ~= "" and (m.provider .. "/") or ""
    table.insert(items, {
      provider = m.provider,
      model = m.id,
      label = prov .. m.id .. active,
    })
  end

  st.picker = floats.open_picker({
    title = "Handoff Merge · Model",
    footer = "j/k move · Enter apply · Esc cancel",
    items = items,
    on_select = function(item)
      st.picker = nil
      st.provider = item.provider
      st.model = item.model
      render_state(st)
    end,
    on_cancel = function()
      st.picker = nil
    end,
  })
end

local function pick_thinking(st)
  if st.step ~= 2 or not st.validation then
    return
  end
  local items = { { header = true, label = "Thinking Level" } }
  for _, level in ipairs(THINKING_LEVELS) do
    local active = (level == st.thinking) and " *" or ""
    table.insert(items, {
      level = level,
      label = "thinking: " .. level .. active,
    })
  end

  st.picker = floats.open_picker({
    title = "Handoff Merge · Thinking Level",
    footer = "j/k move · Enter apply · Esc cancel",
    items = items,
    on_select = function(item)
      st.picker = nil
      st.thinking = item.level
      render_state(st)
    end,
    on_cancel = function()
      st.picker = nil
    end,
  })
end

local function has_valid_target_choice(st)
  if not st.validation then
    return false
  end
  if st.validation.same_workspace then
    return true
  end
  if
    st.target_mode == "existing"
    and type(st.target_ws_id) == "string"
    and st.target_ws_id ~= ""
  then
    return true
  end
  if
    st.target_mode == "managed"
    and type(st.managed_spec) == "table"
    and type(st.managed_spec.name) == "string"
    and vim.trim(st.managed_spec.name) ~= ""
  then
    return true
  end
  return false
end

local function advance_from_step2(st)
  if not has_valid_target_choice(st) then
    st.notice = merge.TARGET_REQUIRED_ERR
    util.notify(merge.TARGET_REQUIRED_ERR, vim.log.levels.WARN)
    render_state(st)
    return
  end

  local target_opts = {}
  if st.target_mode == "existing" then
    target_opts.target_ws_id = st.target_ws_id
  elseif st.target_mode == "managed" then
    target_opts.create_managed = st.managed_spec
  end
  local ok_target, target_err = merge.validate_target(st.validation, target_opts)
  if not ok_target then
    st.notice = tostring(target_err)
    util.notify(st.notice, vim.log.levels.WARN)
    render_state(st)
    return
  end

  local bundle = merge_summary.collect_bundle(st.validation.sources)
  local first_ws = workspace.get(st.validation.sources[1].ws_id)
  local res = merge_summary.generate_summary(bundle, {
    provider = st.provider,
    model = st.model,
    thinking = st.thinking,
    timeout_ms = st.opts.summary_timeout_ms,
    command = st.opts.summary_command,
    skip_pi = st.opts.skip_pi_summary == true,
    cwd = first_ws and first_ws.root or nil,
  })

  st.bundle = bundle
  st.summary_result = res
  st.summary_text = res.text
  st.summary_edited = false
  st.notice = nil
  if res.fallback then
    util.notify(
      "Pi summary unavailable (" .. tostring(res.fallback_reason) .. "); using structured template",
      vim.log.levels.INFO
    )
  end
  st.step = 3
  render_state(st)
end

local function open_summary_editor(st)
  if st.step ~= 3 then
    return
  end
  if st.editor and st.editor.is_open() then
    vim.api.nvim_set_current_win(st.editor.win)
    return
  end

  local resolved_keys = send_keys.resolve_or_default(pide.config.keys)
  local footer = string.format("%s save · Esc cancel", send_keys.format_hint(resolved_keys))
  local lines = vim.split(st.summary_text or "", "\n", { plain = true })

  local session
  local handle = floats.open({
    relative = "editor",
    lines = lines,
    width = math.min(96, math.max(56, vim.o.columns - 10)),
    height = math.min(24, math.max(10, vim.o.lines - 8)),
    title = "Edit Handoff Summary",
    footer = footer,
    filetype = "markdown",
    focus = true,
    modifiable = true,
    on_close = function()
      floats.leave_insert()
      if st.editor == session then
        st.editor = nil
      end
      if active_editor == session then
        active_editor = nil
      end
    end,
  })
  vim.wo[handle.win].wrap = true
  vim.wo[handle.win].linebreak = true

  local function save()
    if not handle.is_open() then
      return false
    end
    local raw = vim.api.nvim_buf_get_lines(handle.buf, 0, -1, false)
    local text = vim.trim(table.concat(raw, "\n"))
    if text == "" then
      util.notify("Handoff summary cannot be empty", vim.log.levels.WARN)
      return false
    end
    floats.leave_insert()
    handle.close({ restore_focus = true })
    st.summary_text = text
    st.summary_edited = true
    st.notice = nil
    render_state(st)
    return true
  end

  local function cancel()
    floats.leave_insert()
    handle.close({ restore_focus = true })
  end

  -- ADR-0004: bind default send key + unconditional fallback; insert <CR> stays a native newline.
  local _, key_err = send_keys.bind_composer(handle.buf, pide.config.keys, save)
  if key_err then
    util.notify(key_err .. " (using safe defaults)", vim.log.levels.WARN)
  end
  vim.keymap.set("n", "<Esc>", cancel, { buffer = handle.buf, silent = true, nowait = true })

  session = {
    win = handle.win,
    buf = handle.buf,
    save = save,
    cancel = cancel,
    is_open = handle.is_open,
    close = handle.close,
  }
  st.editor = session
  active_editor = session
end

local function confirm_step3(st)
  if st.step ~= 3 or not st.validation then
    return
  end
  local merge_opts = {
    source_ids = st.validation.source_ids,
    provider = st.provider,
    model = st.model,
    thinking = st.thinking,
    summary_text = st.summary_text,
    summary_metadata = st.summary_result and st.summary_result.metadata or nil,
    open_tab = false,
  }
  if st.target_mode == "existing" then
    merge_opts.target_ws_id = st.target_ws_id
  elseif st.target_mode == "managed" then
    merge_opts.create_managed = st.managed_spec
  end

  local child, err = merge.merge_threads(merge_opts)
  if not child then
    st.notice = "Merge failed: " .. tostring(err)
    util.notify(st.notice, vim.log.levels.WARN)
    render_state(st)
    return
  end

  st.created_thread = child
  -- Pop wizard before switching workspace/opening tab so the originating Tabpage restores cleanly.
  view_stack.pop_view(st.tab)

  local cur_ws = workspace.current()
  if not cur_ws or cur_ws.id ~= child.ws_id then
    workspace.switch(child.ws_id)
  end
  tabline.open_thread(child.id)
end

local function bind_wizard_keys(st)
  local map_opts = { buffer = st.frame.buf, silent = true, nowait = true }

  local function down()
    if st.step == 1 then
      move_step1(st, 1)
    else
      move_cursor_line(st, 1)
    end
  end
  local function up()
    if st.step == 1 then
      move_step1(st, -1)
    else
      move_cursor_line(st, -1)
    end
  end
  vim.keymap.set("n", "j", down, vim.tbl_extend("force", map_opts, { desc = "Next row" }))
  vim.keymap.set("n", "<Down>", down, vim.tbl_extend("force", map_opts, { desc = "Next row" }))
  vim.keymap.set("n", "k", up, vim.tbl_extend("force", map_opts, { desc = "Previous row" }))
  vim.keymap.set("n", "<Up>", up, vim.tbl_extend("force", map_opts, { desc = "Previous row" }))

  vim.keymap.set("n", "<Space>", function()
    if st.step ~= 1 or not is_wizard_visible(st) then
      return
    end
    local row = vim.api.nvim_win_get_cursor(st.frame.win)[1]
    local tid = st.row_to_thread[row]
    if not tid then
      return
    end
    st.selected[tid] = not st.selected[tid] or nil
    st.notice = nil
    render_state(st, tid)
  end, vim.tbl_extend("force", map_opts, { desc = "Toggle source Thread selection" }))

  vim.keymap.set("n", "<CR>", function()
    if st.step == 1 then
      advance_from_step1(st)
    elseif st.step == 2 then
      advance_from_step2(st)
    else
      confirm_step3(st)
    end
  end, vim.tbl_extend("force", map_opts, { desc = "Advance or confirm Handoff Merge" }))

  vim.keymap.set("n", "w", function()
    pick_target_workspace(st)
  end, vim.tbl_extend("force", map_opts, { desc = "Select target Workspace" }))

  vim.keymap.set("n", "M", function()
    pick_model(st)
  end, vim.tbl_extend("force", map_opts, { desc = "Select Model" }))

  vim.keymap.set("n", "T", function()
    pick_thinking(st)
  end, vim.tbl_extend("force", map_opts, { desc = "Select Thinking level" }))

  vim.keymap.set("n", "e", function()
    open_summary_editor(st)
  end, vim.tbl_extend("force", map_opts, { desc = "Edit Handoff summary" }))

  local function step_back()
    if st.step == 2 then
      st.step = 1
      st.notice = nil
      render_state(st)
    elseif st.step == 3 then
      st.step = 2
      st.notice = nil
      render_state(st)
    end
  end
  vim.keymap.set("n", "b", step_back, vim.tbl_extend("force", map_opts, { desc = "Previous step" }))
  vim.keymap.set(
    "n",
    "<BS>",
    step_back,
    vim.tbl_extend("force", map_opts, { desc = "Previous step" })
  )

  local function cancel_wizard()
    view_stack.pop_view(st.tab)
  end
  vim.keymap.set(
    "n",
    "q",
    cancel_wizard,
    vim.tbl_extend("force", map_opts, { desc = "Cancel Handoff Merge" })
  )
  vim.keymap.set(
    "n",
    "<Esc>",
    cancel_wizard,
    vim.tbl_extend("force", map_opts, { desc = "Cancel Handoff Merge" })
  )
end

---@return boolean
function M.save_active_editor()
  if not active_editor or not active_editor.is_open() then
    return false
  end
  local cur_win = vim.api.nvim_get_current_win()
  local cur_buf = vim.api.nvim_get_current_buf()
  if cur_win ~= active_editor.win and cur_buf ~= active_editor.buf then
    return false
  end
  active_editor.save()
  return true
end

---@param opts? table
---@return table|nil, string|nil
function M.open(opts)
  opts = opts or {}
  local ws = workspace.current()
  if not ws then
    util.notify("No active workspace for Handoff Merge", vim.log.levels.WARN)
    return nil, "no active workspace"
  end
  if type(ws.project_id) ~= "string" or ws.project_id == "" then
    util.notify("Active workspace has no Project identity", vim.log.levels.WARN)
    return nil, "workspace has no project_id"
  end

  local tab = vim.api.nvim_get_current_tabpage()
  local existing = open_wizards[tab]
  local top = view_stack.top(tab)
  if existing and top == existing.frame and is_wizard_visible(existing) then
    render_state(existing)
    vim.api.nvim_set_current_win(existing.frame.win)
    return existing, nil
  end

  local selected = {}
  for _, tid in ipairs(opts.preselect_ids or {}) do
    selected[tid] = true
  end

  local st = {
    tab = tab,
    project_id = ws.project_id,
    step = 1,
    selected = selected,
    sources = {},
    row_to_thread = {},
    selectable_rows = {},
    validation = nil,
    target_mode = nil,
    target_ws_id = nil,
    managed_spec = nil,
    provider = nil,
    model = nil,
    thinking = nil,
    bundle = nil,
    summary_result = nil,
    summary_text = "",
    summary_edited = false,
    notice = nil,
    frame = nil,
    editor = nil,
    picker = nil,
    created_thread = nil,
    opts = opts,
  }

  st.frame = view_stack.push_view({
    kind = "merge_wizard",
    name = "pide://merge",
    winbar = step_winbar(1),
    cursorline = true,
    number = false,
    wrap = true,
    modifiable = false,
    on_pop = function()
      close_child_floats(st)
      if open_wizards[tab] == st then
        open_wizards[tab] = nil
      end
    end,
  })
  open_wizards[tab] = st
  render_state(st)
  bind_wizard_keys(st)
  return st, nil
end

---@param tabpage? integer
---@return table|nil
function M.current(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local st = open_wizards[tab]
  if st and st.frame and vim.api.nvim_buf_is_valid(st.frame.buf) then
    return st
  end
  return nil
end

function M.reset()
  for _, st in pairs(open_wizards) do
    close_child_floats(st)
  end
  open_wizards = {}
  active_editor = nil
end

return M
