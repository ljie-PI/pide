--- `:PideReview` Diff controller, ReviewRun/Finding facade, and Comment Dock integration.
local comments = require("pide.comments")
local review_diff = require("pide.review.diff")
local review_evidence = require("pide.review.evidence")
local review_fix_loop = require("pide.review.fix_loop")
local review_refs = require("pide.review.refs")
local review_requirement = require("pide.review.requirement")
local review_reviewer = require("pide.review.reviewer")
local review_run = require("pide.review.run")
local review_run_ui = require("pide.review.run_ui")
local review_scope_ui = require("pide.review.scope_ui")
local review_session = require("pide.review.session")
local review_snapshot = require("pide.review.snapshot")
local review_subagent = require("pide.review.subagent")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local REVIEW_TAB_ID = "review"

---@type table<integer, PideReviewSession>
local active_reviews = {}
local saved_diffopt = nil
local review_augroup = nil
local listeners_bound = false
local listener_disposables = util.new_disposables()

M.NARROW_THRESHOLD = review_session.NARROW_THRESHOLD
M.plan_layout = review_session.plan_layout
M.set_columns_override = review_session.set_columns_override
M.column_count = review_session.column_count
M.format_winbar = review_session.format_winbar
M.get_narrow_diff_extmarks = review_diff.get_narrow_diff_extmarks
M.compute_narrow_markers = review_diff.compute_narrow_markers
M.resolve_scope = review_refs.resolve_scope
M.resolve_frozen_scope = review_refs.resolve_frozen_scope
M.materialize_frozen_review = review_refs.materialize_frozen_review
M.discover_ref_changes = review_refs.discover_ref_changes
M.open_blob_buf = review_refs.open_blob_buf
M.EMPTY_TREE_SHA = review_refs.EMPTY_TREE_SHA

M.SEVERITIES = review_run.SEVERITIES
M.compute_head_snapshot = review_run.compute_head_snapshot
M.capture_snapshot = review_snapshot.capture_snapshot
M.create_review_run = review_run.create_review_run
M.get_review_run = review_run.get_review_run
M.list_review_runs = review_run.list_review_runs
M.update_review_run = review_run.update_review_run
M.add_finding = review_run.add_finding
M.get_finding = review_run.get_finding
M.list_findings = review_run.list_findings
M.record_finding_dispatch = review_run.record_finding_dispatch
M.get_finding_dispatches = review_run.get_finding_dispatches
M.get_rework_dispatches = review_run.get_rework_dispatches
M.find_by_run_id = review_run.find_by_run_id

---@param ws_or_id table|string
---@return { review_runs: PideReviewRun[], findings: PideFinding[] }|nil, string|nil
function M.restore_workspace(ws_or_id)
  local res, err = review_run.restore_workspace(ws_or_id)
  if not res then
    return nil, err
  end
  review_reviewer.reconcile_workspace(ws_or_id)
  local ws = type(ws_or_id) == "table" and ws_or_id or workspace.get(ws_or_id)
  if ws then
    return {
      review_runs = review_run.list_review_runs(ws.id),
      findings = review_run.list_findings({ ws_id = ws.id }),
    },
      nil
  end
  return res, nil
end

M.format_finding_dispatch_badge = review_subagent.format_dispatch_badge
M.format_comment_dispatch_badge = review_subagent.format_comment_dispatch_badge
M.build_finding_subagent_opts = review_subagent.build_finding_subagent_opts
M.dispatch_finding_subagent = review_subagent.dispatch_finding_subagent
M.dispatch_comment_finding_subagent = review_subagent.dispatch_comment_finding_subagent
M.open_findings_picker = review_subagent.open_findings_picker

M.REVIEWER_OUTPUT_FENCE = review_reviewer.OUTPUT_FENCE
M.validate_execution_workspace = review_reviewer.validate_execution_workspace
M.build_reviewer_instructions = review_reviewer.build_instructions
M.build_reviewer_task_package = review_reviewer.build_task_package
M.parse_reviewer_output = review_reviewer.parse_output
M.verify_finding_evidence = review_evidence.verify_finding
M.verify_findings = review_evidence.verify_findings
M.land_findings = review_reviewer.land_findings
M.start_reviewer_run = review_reviewer.start_reviewer_run
M.restart_review_run = review_reviewer.restart_review_run
M.reconcile_workspace = review_reviewer.reconcile_workspace
M.get_reviewer_result = review_reviewer.get_result

M.STEER_FORBIDDEN_ERROR = review_fix_loop.STEER_FORBIDDEN_ERROR
M.decide_rework_route = review_fix_loop.decide_rework_route
M.route_rework = review_fix_loop.route_rework
M.compute_incremental_scope = review_fix_loop.compute_incremental_scope
M.compute_blast_radius = review_fix_loop.compute_blast_radius
M.format_incremental_context = review_fix_loop.format_incremental_context
M.start_incremental_rereview = review_fix_loop.start_incremental_rereview

M.resolve_requirement_fallback = review_requirement.resolve_requirement_fallback
M.diff_requirements = review_requirement.diff_requirements
M.truncate_utf8 = review_requirement.truncate_utf8
M.open_rework_picker = review_run_ui.open_rework_picker
M.open_rereview_picker = review_run_ui.open_rereview_picker
M.save_active_editor = review_run_ui.save_active_editor
M.current_launcher = review_run_ui.current_launcher

local function has_visible_review()
  for _, session in pairs(active_reviews) do
    if session:is_visible() then
      return true
    end
  end
  return false
end

local function capture_diffopt()
  if saved_diffopt == nil then
    saved_diffopt = vim.o.diffopt
  end
end

local function restore_diffopt_if_idle()
  if not has_visible_review() and saved_diffopt ~= nil then
    vim.o.diffopt = saved_diffopt
    saved_diffopt = nil
  end
end

local function bind_readonly_keys(tab)
  return function(buf)
    -- Only read-only Base / deleted scratch buffers bind local keys; editable Modified buffers
    -- stay completely clean so native Vim operators (`c/C/r/s/gd/gt/gq/gw`) are never overridden.
    ui.bind_buf_keys(buf, {
      {
        "q",
        function()
          M.close(tab)
        end,
        desc = "Close PideReview",
      },
      {
        "<Tab>",
        function()
          M.toggle_side(tab)
        end,
        desc = "Switch Base / Modified side",
      },
      {
        "]f",
        function()
          M.next_file(tab)
        end,
        desc = "Next changed file",
      },
      {
        "[f",
        function()
          M.prev_file(tab)
        end,
        desc = "Previous changed file",
      },
      {
        "a",
        function()
          local snap = M.current(tab)
          local cur_entry = snap and snap.files and snap.files[snap.file_idx] or nil
          local cur_line = vim.api.nvim_win_get_cursor(0)[1]
          review_subagent.open_for_review_buffer(
            snap and snap.ws_id or nil,
            cur_entry and cur_entry.path or nil,
            cur_line
          )
        end,
        desc = "Dispatch fix subagent for review finding",
      },
      {
        "R",
        function()
          M.open_reviewer_launcher()
        end,
        desc = "Open Reviewer launcher for current review scope",
      },
    })
  end
end

---@param tabpage? integer
---@return PideReviewSession|nil
local function active_session(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local session = active_reviews[tab]
  return (session and session:is_visible()) and session or nil
end

local function prune_closed_tabs()
  ui.prune_invalid_tabs(active_reviews, function(_, session)
    session:teardown()
  end)
  restore_diffopt_if_idle()
end

local function bind_listeners()
  listener_disposables.dispose()
  listener_disposables.add({
    ui.on_tab_closed(prune_closed_tabs),
    comments.on_dock_toggle(function(ev)
      if ev and ev.tab then
        M.sync_layout(ev.tab, { preserve_panel_focus = ev.open == true })
      end
    end),
    ui.on_nav_toggle(function(ev)
      if ev and ev.kind == "nav" and ev.open == true and ev.tab then
        M.sync_layout(ev.tab)
      end
    end),
    workspace.on_buffer_refresh(function(target)
      local cur_tab = vim.api.nvim_get_current_tabpage()
      for _, session in pairs(active_reviews) do
        session:handle_external_refresh(target, cur_tab)
      end
    end),
  })
  listeners_bound = true
end

local function ensure_hooks()
  if not review_augroup then
    review_augroup = vim.api.nvim_create_augroup("PideReview", { clear = true })
    vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
      group = review_augroup,
      callback = function()
        M.sync_layout(vim.api.nvim_get_current_tabpage())
      end,
    })
    vim.api.nvim_create_autocmd("WinClosed", {
      group = review_augroup,
      callback = function(ev)
        local closed_win = tonumber(ev.match)
        if not closed_win then
          return
        end
        for tab, session in pairs(active_reviews) do
          if session:handle_win_closed(closed_win) then
            if active_reviews[tab] == session then
              active_reviews[tab] = nil
            end
            restore_diffopt_if_idle()
            return
          end
        end
      end,
    })
    vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
      group = review_augroup,
      callback = function(ev)
        for _, session in pairs(active_reviews) do
          session:handle_text_changed(ev.buf)
        end
      end,
    })
    vim.api.nvim_create_autocmd("TabEnter", {
      group = review_augroup,
      callback = function()
        local session = active_reviews[vim.api.nvim_get_current_tabpage()]
        if session then
          session:flush_deferred_refresh()
        end
      end,
    })
  end

  if not listeners_bound then
    bind_listeners()
  end
end

local function resolve_target_workspace(opts)
  if opts.ws_id then
    local ws = workspace.get(opts.ws_id)
    if not ws then
      return nil, "unknown workspace: " .. tostring(opts.ws_id)
    end
    local cur_ws = workspace.current()
    if not cur_ws or cur_ws.id ~= ws.id then
      local switched, switch_err = workspace.switch(ws.id)
      if not switched then
        return nil, switch_err
      end
    end
    return ws, nil
  end
  local ws = workspace.current()
  if not ws then
    if not opts.silent then
      util.notify("No active workspace for :PideReview", vim.log.levels.WARN)
    end
    return nil, "no active workspace"
  end
  return ws, nil
end

---@param tabpage? integer
---@return integer
function M.effective_code_width(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  return review_session.effective_code_width(tab, active_reviews[tab])
end

---@class PideReviewOpenOpts
---@field file? string
---@field side? "base"|"modified"
---@field line? integer
---@field base_ref? string
---@field head_ref? string
---@field scope? PideReviewScopeSpec
---@field ws_id? string
---@field silent? boolean

local function build_scope_spec(opts)
  if opts.scope ~= nil then
    return opts.scope
  end
  if type(opts.head_ref) == "string" and opts.head_ref ~= "" then
    return {
      kind = opts.base_ref and "refs" or "commit",
      base_ref = opts.base_ref,
      head_ref = opts.head_ref,
      commit = opts.head_ref,
    }
  end
  return { kind = "uncommitted" }
end

local function register_review_diff_tab(ws_id, scope)
  local tab_scope = review_refs.should_follow_head(scope, scope and scope.head_ref or nil)
      and { kind = "uncommitted" }
    or (scope and vim.deepcopy(scope) or nil)
  ui.register_diff_tab({
    id = REVIEW_TAB_ID,
    label = "Review (Diff)",
    ws_id = ws_id,
    open = function()
      M.open({ ws_id = ws_id, scope = tab_scope })
    end,
  })
  ui.set_active_diff_tab(ws_id, REVIEW_TAB_ID)
end

---@param opts? PideReviewOpenOpts
---@return PideReviewSnapshot|nil, string|nil
function M.open(opts)
  opts = opts or {}
  ensure_hooks()

  local ws, ws_err = resolve_target_workspace(opts)
  if not ws then
    return nil, ws_err
  end

  local resolved_scope, scope_err = review_refs.resolve_scope(ws.root, build_scope_spec(opts))
  if not resolved_scope then
    if not opts.silent then
      util.notify("PideReview: " .. tostring(scope_err), vim.log.levels.WARN)
    end
    return nil, scope_err
  end

  local tab = vim.api.nvim_get_current_tabpage()
  local requested_rel = opts.file and workspace.relative_path(ws.root, opts.file) or nil
  local existing = active_reviews[tab]
  if existing then
    local outcome, snap = existing:try_reopen(ws.id, {
      file = requested_rel,
      side = opts.side,
      line = opts.line,
      base_ref = resolved_scope.head_ref == nil and opts.base_ref or nil,
      scope = resolved_scope,
    })
    if outcome == "reopened" then
      register_review_diff_tab(ws.id, snap and snap.scope or resolved_scope)
      return snap, nil
    elseif outcome == "error" then
      if not opts.silent then
        util.notify("PideReview: " .. tostring(snap), vim.log.levels.INFO)
      end
      return nil, tostring(snap)
    elseif outcome == "stale" then
      if active_reviews[tab] == existing then
        active_reviews[tab] = nil
      end
      existing:teardown()
      restore_diffopt_if_idle()
    end
  end

  local discovered, disc_err =
    review_diff.discover_changes(ws, { file = requested_rel, scope = resolved_scope })
  if not discovered then
    if not opts.silent then
      util.notify("PideReview: " .. tostring(disc_err), vim.log.levels.INFO)
    end
    return nil, disc_err
  end

  local pre_dock_open = comments.is_dock_open(tab)
  local initial_side = opts.side or "modified"

  local session
  local frame = ui.push_view({
    kind = "review",
    name = "pide://diff/review",
    winbar = " Review (Diff) ",
    on_suspend = function()
      if session and active_reviews[tab] == session then
        local saved = session:suspend()
        restore_diffopt_if_idle()
        return saved
      end
    end,
    on_resume = function(saved, target_win)
      if session and active_reviews[tab] == session then
        capture_diffopt()
        if not session:resume(saved, target_win, REVIEW_TAB_ID) then
          active_reviews[tab] = nil
          restore_diffopt_if_idle()
        end
      end
    end,
    on_pop = function()
      if session then
        if active_reviews[tab] == session then
          active_reviews[tab] = nil
        end
        session:teardown()
      end
      restore_diffopt_if_idle()
    end,
    after_pop = function(popped)
      if session then
        session:restore_after_pop(popped)
      end
    end,
  })
  -- Keep placeholder buffer alive while `frame.win` swaps to live Base/Modified diff buffers.
  vim.bo[frame.buf].bufhidden = "hide"

  session = review_session.new({
    tab = tab,
    ws_id = ws.id,
    base_ref = discovered.base_ref,
    head_ref = discovered.head_ref,
    scope = discovered.scope,
    files = discovered.files,
    requested_rel = requested_rel,
    pin_base_ref = discovered.head_ref == nil and opts.base_ref or nil,
    narrow_side = initial_side,
    primary_win = frame.win,
    frame = frame,
    pre_dock_open = pre_dock_open,
    bind_readonly_keys = bind_readonly_keys(tab),
  })
  active_reviews[tab] = session

  register_review_diff_tab(ws.id, discovered.scope)

  capture_diffopt()
  session:render({ focus_side = initial_side, line = opts.line })
  return session:snapshot(), nil
end

---@param tabpage? integer
---@return PideReviewSnapshot|nil
function M.current(tabpage)
  local session = active_session(tabpage)
  return session and session:snapshot() or nil
end

---@param tabpage? integer
---@return boolean
function M.close(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local session = active_reviews[tab]
  if not session then
    return false
  end
  ui.floats.close_overlays()
  if session:close_teardown() == "dropped" then
    if active_reviews[tab] == session then
      active_reviews[tab] = nil
    end
    restore_diffopt_if_idle()
  end
  return true
end

---@param rel_path string
---@param tabpage? integer
---@return boolean
function M.select_file(rel_path, tabpage)
  local session = active_session(tabpage)
  if not session then
    return false
  end
  ui.floats.close_overlays()
  return session:select_file(rel_path)
end

local function step_file(delta, tabpage)
  local session = active_session(tabpage)
  if not session then
    return false
  end
  ui.floats.close_overlays()
  return session:step_file(delta)
end

---@param tabpage? integer
---@return boolean
function M.next_file(tabpage)
  return step_file(1, tabpage)
end

---@param tabpage? integer
---@return boolean
function M.prev_file(tabpage)
  return step_file(-1, tabpage)
end

---@param side "base"|"modified"
---@param line? integer
---@param tabpage? integer
---@return { win: integer, buf: integer }|nil
function M.focus_side(side, line, tabpage)
  local session = active_session(tabpage)
  if not session then
    return nil
  end
  ui.floats.close_overlays()
  return session:focus_side(side, line)
end

---@param tabpage? integer
---@return "base"|"modified"|nil
function M.toggle_side(tabpage)
  local session = active_session(tabpage)
  if not session then
    return nil
  end
  ui.floats.close_overlays()
  return session:toggle_side()
end

---@param tabpage? integer
---@param opts? { preserve_panel_focus?: boolean }
function M.sync_layout(tabpage, opts)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local session = active_reviews[tab]
  if session then
    session:sync_layout(opts)
  end
end

---@param c PideComment
---@return { win: integer, buf: integer }|nil, string|nil
function M.open_for_comment(c)
  if type(c) ~= "table" then
    return nil, "invalid comment"
  end

  local cur_review = M.current()
  local target_ref = util.non_empty(c.target_ref)
  local head_ref = util.non_empty(c.head_ref)
  local pinned_head = target_ref or (c.side == "base" and head_ref or nil)
  if c.side ~= "base" and not target_ref and not cur_review then
    return nil, nil
  end

  local line = c.range and c.range.start_line or 1
  local open_opts = {
    ws_id = c.workspace_id,
    file = c.file,
    side = c.side,
    line = line,
    silent = true,
  }
  if pinned_head then
    local base_ref = util.non_empty(c.base_ref)
    if base_ref then
      open_opts.scope = { kind = "refs", base_ref = base_ref, head_ref = pinned_head }
    else
      open_opts.scope = { kind = "commit", commit = pinned_head }
    end
  elseif c.side == "base" then
    open_opts.base_ref = c.base_ref
  end

  local snap, err = M.open(open_opts)
  if not snap then
    return nil, err
  end

  local target_win = c.side == "base" and snap.base_win or snap.mod_win
  local target_buf = c.side == "base" and snap.base_buf or snap.mod_buf
  if
    not target_win
    or not vim.api.nvim_win_is_valid(target_win)
    or vim.api.nvim_win_get_tabpage(target_win) ~= snap.tab
    or not target_buf
    or not vim.api.nvim_buf_is_valid(target_buf)
  then
    return nil, "review target window unavailable"
  end
  return { win = target_win, buf = target_buf }, nil
end

M.parse_review_args = review_scope_ui.parse_review_args

---@param opts? PideReviewScopePickerOpts
---@return table|nil, string|nil
function M.open_scope_picker(opts)
  opts = opts or {}
  local ws, ws_err = resolve_target_workspace(opts)
  if not ws then
    return nil, ws_err
  end
  return review_scope_ui.open_scope_picker(ws, opts, M.open)
end

---@param opts? table
---@return table|nil, string|nil
function M.open_reviewer_launcher(opts)
  return review_run_ui.open_reviewer_launcher(opts, { current_diff = M.current() })
end

-- Statusline `%@` click handlers receive `(minwid, clicks, button, mods)`; discard them.
function M._toggle_side()
  M.toggle_side()
end

function M._next_file()
  M.next_file()
end

function M._prev_file()
  M.prev_file()
end

function M._close()
  M.close()
end

function M.enable()
  ensure_hooks()
  bind_listeners()
  review_reviewer.enable()
  review_fix_loop.enable()
end

function M.reset()
  listener_disposables.dispose()
  listeners_bound = false
  if review_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, review_augroup)
    review_augroup = nil
  end

  for tab, session in pairs(active_reviews) do
    active_reviews[tab] = nil
    session:teardown()
  end
  active_reviews = {}
  review_run_ui.reset()
  review_fix_loop.reset()
  review_reviewer.reset()
  review_run.reset()
  review_session.set_columns_override(nil)
  restore_diffopt_if_idle()
end

return M
