--- Three-step keyboard Handoff Merge wizard (`<leader>am`, `pide://merge`) over `view_stack`.
local config = require("pide.config")
local floats = require("pide.floats")
local merge_core = require("pide.merge_core")
local merge_wizard_format = require("pide.merge_wizard_format")
local send_keys = require("pide.send_keys")
local thread = require("pide.thread")
local util = require("pide.util")
local view_stack = require("pide.view_stack")
local workspace = require("pide.workspace")

local M = {}

M.BANNER = merge_wizard_format.BANNER

local open_wizards = {}
local active_editor = nil
local STEPS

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

local function selected_source_ids(st)
  local ids = {}
  local seen = {}
  for _, th in ipairs(merge_core.project_threads(st.project_id)) do
    if st.selected[th.id] and not seen[th.id] then
      seen[th.id] = true
      table.insert(ids, th.id)
    end
  end
  return ids
end

local function build_target_opts(st)
  local target_opts = {}
  if st.target_mode == "existing" then
    target_opts.target_ws_id = st.target_ws_id
  elseif st.target_mode == "managed" then
    target_opts.create_managed = st.managed_spec
  end
  return target_opts
end

local function render_state(st, focus_thread_id)
  if not st.frame or not vim.api.nvim_buf_is_valid(st.frame.buf) then
    return
  end
  local step_def = STEPS[st.step]
  local visible = is_wizard_visible(st)
  local prev_row = visible and vim.api.nvim_win_get_cursor(st.frame.win)[1] or nil
  local wanted_tid = focus_thread_id
    or (step_def.capture_focus and step_def.capture_focus(st, prev_row))

  if step_def.prepare_render then
    step_def.prepare_render(st)
  end
  local rendered = merge_wizard_format.render_step(st.step, st)
  st.row_to_thread = rendered.row_to_thread
  st.selectable_rows = rendered.selectable_rows

  st.frame.win_opts.winbar = rendered.winbar
  if visible then
    vim.wo[st.frame.win].winbar = rendered.winbar
  end

  vim.bo[st.frame.buf].modifiable = true
  vim.api.nvim_buf_set_lines(st.frame.buf, 0, -1, false, rendered.lines)
  vim.bo[st.frame.buf].modifiable = false
  vim.bo[st.frame.buf].modified = false

  if visible and step_def.focus_cursor then
    step_def.focus_cursor(st, wanted_tid)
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

local function focus_step1_cursor(st, wanted_tid)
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
end

local function focus_top_cursor(st)
  pcall(vim.api.nvim_win_set_cursor, st.frame.win, { 1, 0 })
end

local function toggle_step1_selection(st)
  if not is_wizard_visible(st) then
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
end

local function advance_from_step1(st)
  local validation, err = merge_core.validate_sources(selected_source_ids(st))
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

  local defaults = merge_core.default_model_config(validation.sources)
  if not st.model_overridden then
    st.provider = defaults.provider
    st.model = defaults.model
  end
  if not st.thinking_overridden then
    st.thinking = defaults.thinking
  end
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
        allow_empty = true,
        footer = "Enter confirm (default HEAD) · Esc cancel",
        on_submit = function(base_ref)
          st.picker = nil
          local effective_ref = vim.trim(base_ref or "")
          if effective_ref == "" then
            effective_ref = "HEAD"
          end
          st.target_mode = "managed"
          st.target_ws_id = nil
          st.managed_spec = {
            name = name,
            base_ref = effective_ref,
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
  if not st.validation then
    return
  end
  if st.validation.same_workspace then
    util.notify("All selected sources share one Workspace (auto-reused)", vim.log.levels.INFO)
    return
  end

  local items = { { header = true, label = "Same-Project Workspaces" } }
  for _, ws in ipairs(merge_core.project_workspaces(st.project_id)) do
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
  if not st.validation then
    return
  end
  local first_id = st.validation.sources[1] and st.validation.sources[1].id or nil
  local items = { { header = true, label = "Model for Merged Thread" } }
  for _, m in ipairs(thread.available_models(first_id)) do
    local active = (m.id == st.model) and " *" or ""
    local prov = m.provider ~= "" and (m.provider .. "/") or ""
    table.insert(items, {
      provider = m.provider ~= "" and m.provider or nil,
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
      st.model_overridden = true
      render_state(st)
    end,
    on_cancel = function()
      st.picker = nil
    end,
  })
end

local function pick_thinking(st)
  if not st.validation then
    return
  end
  local items = { { header = true, label = "Thinking Level" } }
  for _, level in ipairs(thread.THINKING_LEVELS) do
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
      st.thinking_overridden = true
      render_state(st)
    end,
    on_cancel = function()
      st.picker = nil
    end,
  })
end

local function advance_from_step2(st)
  local target_opts = build_target_opts(st)
  local preview, err = merge_core.prepare_preview(vim.tbl_extend("force", target_opts, {
    validation = st.validation,
    provider = st.provider,
    model = st.model,
    thinking = st.thinking,
    summary_timeout_ms = st.opts.summary_timeout_ms,
    summary_command = st.opts.summary_command,
    skip_pi_summary = st.opts.skip_pi_summary == true,
    silent = st.opts.silent,
  }))
  if not preview then
    st.notice = tostring(err)
    util.notify(st.notice, vim.log.levels.WARN)
    render_state(st)
    return
  end

  st.bundle = preview.bundle
  st.summary_result = preview.summary
  st.summary_text = preview.summary.text
  st.summary_edited = false
  st.notice = nil
  st.step = 3
  render_state(st)
end

local function open_summary_editor(st)
  if st.editor and st.editor.is_open() then
    vim.api.nvim_set_current_win(st.editor.win)
    return
  end

  local resolved_keys = send_keys.resolve_or_default(config.get().keys)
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
  local _, key_err = send_keys.bind_composer(handle.buf, config.get().keys, save)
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
  if not st.validation then
    return
  end
  local merge_opts = vim.tbl_extend("force", build_target_opts(st), {
    source_ids = st.validation.source_ids,
    validation = st.validation,
    bundle = st.bundle,
    provider = st.provider,
    model = st.model,
    thinking = st.thinking,
    summary_text = st.summary_text,
    summary_metadata = st.summary_result and st.summary_result.metadata or nil,
    before_open = function(child)
      st.created_thread = child
      -- Pop wizard before switching workspace so the originating Tabpage restores cleanly.
      view_stack.pop_view(st.tab)
    end,
  })

  local child, err = merge_core.merge_threads(merge_opts)
  if not child then
    st.notice = "Merge failed: " .. tostring(err)
    util.notify(st.notice, vim.log.levels.WARN)
    render_state(st)
  elseif err then
    util.notify("Merge opened with warning: " .. tostring(err), vim.log.levels.WARN)
  end
end

STEPS = {
  [1] = {
    prev_step = nil,
    prepare_render = function(st)
      st.sources = merge_core.project_threads(st.project_id)
    end,
    capture_focus = function(st, prev_row)
      return prev_row and st.row_to_thread[prev_row] or nil
    end,
    focus_cursor = focus_step1_cursor,
    move = move_step1,
    confirm = advance_from_step1,
    actions = {
      toggle = toggle_step1_selection,
    },
  },
  [2] = {
    prev_step = 1,
    focus_cursor = focus_top_cursor,
    move = move_cursor_line,
    confirm = advance_from_step2,
    actions = {
      pick_target = pick_target_workspace,
      pick_model = pick_model,
      pick_thinking = pick_thinking,
    },
  },
  [3] = {
    prev_step = 2,
    focus_cursor = focus_top_cursor,
    move = move_cursor_line,
    confirm = confirm_step3,
    actions = {
      edit_summary = open_summary_editor,
    },
  },
}

local function run_step_action(st, action_name)
  local step_def = STEPS[st.step]
  local fn = step_def and step_def.actions and step_def.actions[action_name]
  if fn then
    fn(st)
  end
end

local ACTION_KEYS = {
  { "<Space>", "toggle", "Toggle source Thread selection" },
  { "w", "pick_target", "Select target Workspace" },
  { "M", "pick_model", "Select Model" },
  { "T", "pick_thinking", "Select Thinking level" },
  { "e", "edit_summary", "Edit Handoff summary" },
}

local function bind_wizard_keys(st)
  local map_opts = { buffer = st.frame.buf, silent = true, nowait = true }
  local function map(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, vim.tbl_extend("force", map_opts, { desc = desc }))
  end

  local function move_down()
    STEPS[st.step].move(st, 1)
  end
  local function move_up()
    STEPS[st.step].move(st, -1)
  end
  local function confirm()
    STEPS[st.step].confirm(st)
  end
  local function step_back()
    local prev = STEPS[st.step].prev_step
    if prev then
      st.step = prev
      st.notice = nil
      render_state(st)
    end
  end
  local function cancel_wizard()
    view_stack.pop_view(st.tab)
  end

  map("j", move_down, "Next row")
  map("<Down>", move_down, "Next row")
  map("k", move_up, "Previous row")
  map("<Up>", move_up, "Previous row")
  map("<CR>", confirm, "Advance or confirm Handoff Merge")
  map("b", step_back, "Previous step")
  map("<BS>", step_back, "Previous step")
  map("q", cancel_wizard, "Cancel Handoff Merge")
  map("<Esc>", cancel_wizard, "Cancel Handoff Merge")

  for _, spec in ipairs(ACTION_KEYS) do
    local action = spec[2]
    map(spec[1], function()
      run_step_action(st, action)
    end, spec[3])
  end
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
    model_overridden = false,
    thinking_overridden = false,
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
    winbar = merge_wizard_format.step_winbar(1),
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
