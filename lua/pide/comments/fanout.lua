--- Pure cross-workspace comment fan-out semantics: 3-workspace mapping, path normalization,
--- base_ref/anchor mapping, uncommitted/dirty/untracked isolation policy, and review closure.
local comment_relocate = require("pide.comments.relocate")
local util = require("pide.util")

local M = {}

M.WORKSPACE_MODES = {
  WORKTREE = "worktree",
  CURRENT = "current",
}

M.ISOLATION_REASONS = {
  UNSAVED_DIRTY_BUFFER = "unsaved_dirty_buffer",
  UNTRACKED_FILE = "untracked_file",
  UNCOMMITTED_CHANGES = "uncommitted_changes",
  EXPLICIT_CURRENT_WORKSPACE = "explicit_current_workspace",
}

local BLOCKER_SPECS = {
  {
    field = "dirty_buffer",
    code = M.ISOLATION_REASONS.UNSAVED_DIRTY_BUFFER,
    reason = "Worktree isolation disabled: target file has unsaved buffer edits not present on "
      .. "disk or in HEAD; save the buffer or run in the current workspace",
  },
  {
    field = "untracked",
    code = M.ISOLATION_REASONS.UNTRACKED_FILE,
    reason = "Worktree isolation disabled: target file is untracked or workspace-local and "
      .. "absent from HEAD; commit it or run in the current workspace",
  },
  {
    field = "uncommitted",
    code = M.ISOLATION_REASONS.UNCOMMITTED_CHANGES,
    reason = "Worktree isolation disabled: target file has uncommitted changes relative to HEAD "
      .. "that a Managed worktree will not inherit; commit changes or run in the current workspace",
  },
}

---@class PideFanoutWorkspaceSpec
---@field id string
---@field root string
---@field project_id? string
---@field name? string
---@field branch? string
---@field base_ref? string

---@class PideFanoutWorkspaceRelation
---@field source_workspace_id string
---@field source_root string
---@field source_name string|nil
---@field execution_workspace_id string
---@field execution_root string
---@field execution_name string|nil
---@field execution_branch string|nil
---@field execution_base_ref string|nil
---@field reply_target_workspace_id string
---@field reply_target_root string
---@field project_id string|nil
---@field cross_workspace boolean

---@alias PideFanoutAnchorStrategy
---| "direct"
---| "pinned_base_ref"
---| "base_unreadable"
---| "relocated"
---| "missing_in_execution"
---| "provisional"

---@class PideFanoutMapOpts
---@field execution_lines? string[]
---@field execution_file_missing? boolean
---@field base_unreadable? boolean

---@class PideFanoutClosureOpts
---@field child_thread_id? string
---@field run_id? string
---@field reply_turn_ref? string
---@field execution_line? integer
---@field execution_end_line? integer
---@field execution_available? boolean

---@class PideFanoutCommentMapping
---@field comment_id string
---@field workspaces PideFanoutWorkspaceRelation
---@field relative_path string
---@field source_abs_path string
---@field execution_abs_path string
---@field source_type "file"|"diff"|"plan"
---@field side "modified"|"base"
---@field base_ref string|nil
---@field base_ref_source "comment"|"execution_workspace"|"source_workspace"|"none"
---@field execution_base_ref string|nil
---@field base_ref_diverged boolean
---@field source_range PideCommentRange
---@field range PideCommentRange
---@field orig_range PideCommentRange
---@field anchor "anchored"|"moved"|"outdated"
---@field anchor_strategy PideFanoutAnchorStrategy
---@field needs_relocation boolean
---@field basis string
---@field quote string
---@field hash string
---@field snapshot PideCommentSnapshot|nil
---@field reply_target { workspace_id: string, comment_id: string }

---@class PideFanoutFileState
---@field comment_id? string
---@field file? string
---@field dirty_buffer? boolean
---@field untracked? boolean
---@field uncommitted? boolean

---@class PideFanoutIsolationBlocker
---@field comment_id string|nil
---@field file string|nil
---@field code string
---@field reason string

---@class PideFanoutIsolationDecision
---@field requested_mode "worktree"|"current"
---@field effective_mode "worktree"|"current"
---@field decision "use_worktree"|"use_current"|"disable_isolation"
---@field isolation_allowed boolean
---@field downgraded boolean
---@field reason_code string|nil
---@field reason string|nil
---@field shared_file_warning boolean
---@field blockers PideFanoutIsolationBlocker[]

---@class PideFanoutReviewClosure
---@field comment_id string
---@field cross_workspace boolean
---@field code_state_diverged boolean
---@field reply_target_workspace_id string
---@field execution_workspace_id string
---@field child_thread_id string|nil
---@field run_id string|nil
---@field reply_turn_ref string|nil
---@field primary_jump "execution_file"|"source_file"
---@field notice { level: "warn", code: string, summary: string, hint: string }|nil
---@field jump_targets table

local function pinned_ref(ref)
  if type(ref) ~= "string" then
    return nil
  end
  local trimmed = vim.trim(ref)
  if trimmed == "" or trimmed == "HEAD" then
    return nil
  end
  return trimmed
end

local function normalize_range(r)
  local s = math.max(1, math.floor(tonumber(type(r) == "table" and r.start_line) or 1))
  local e = math.max(s, math.floor(tonumber(type(r) == "table" and r.end_line) or s))
  return { start_line = s, end_line = e }
end

local function join_root_rel(canon_root, rel)
  if canon_root == "/" or canon_root:match("^%a:/$") then
    return canon_root .. rel
  end
  return canon_root .. "/" .. rel
end

local function resolve_dot_segments(rest)
  local stack = {}
  for seg in rest:gmatch("[^/]+") do
    if seg == ".." then
      if #stack == 0 then
        return nil, "path_escape"
      end
      table.remove(stack)
    elseif seg ~= "." then
      table.insert(stack, seg)
    end
  end
  return stack, nil
end

local function canonicalize_abs_path(raw)
  if type(raw) ~= "string" or raw == "" or raw:find("\0", 1, true) then
    return nil, false, "invalid_path"
  end
  local p = raw:gsub("\\", "/")
  local anchor, rest, is_win

  local host, share, unc_rest = p:match("^//([^/]+)/([^/]+)(.*)$")
  if host and share then
    anchor = "//" .. host .. "/" .. share
    rest = unc_rest or ""
    is_win = true
  else
    local drive, drive_rest = p:match("^([A-Za-z]):/(.*)$")
    if drive then
      anchor = drive:upper() .. ":/"
      rest = drive_rest or ""
      is_win = true
    elseif vim.startswith(p, "/") then
      anchor = "/"
      rest = p:sub(2)
      is_win = false
    else
      return nil, false, "not_absolute"
    end
  end

  local stack, err = resolve_dot_segments(rest)
  if not stack then
    return nil, is_win, err
  end
  if #stack == 0 then
    return anchor, is_win, nil
  end
  return join_root_rel(anchor, table.concat(stack, "/")), is_win, nil
end

---@param raw_path string|nil
---@param source_root? string|nil
---@return string|nil, string|nil
function M.normalize_relative_path(raw_path, source_root)
  if type(raw_path) ~= "string" or raw_path:find("\0", 1, true) or vim.trim(raw_path) == "" then
    return nil, "invalid_path"
  end

  local p = raw_path:gsub("\\", "/")
  if p:match("^[A-Za-z]:$") or p:match("^[A-Za-z]:[^/]") or vim.endswith(p, "/") then
    return nil, "invalid_path"
  end

  if util.is_abs_path_for(p, true) then
    if type(source_root) ~= "string" or vim.trim(source_root) == "" then
      return nil, "path_escape"
    end
    local canon_path, path_win, path_err = canonicalize_abs_path(p)
    if not canon_path then
      return nil, path_err
    end
    local canon_root, root_win, root_err = canonicalize_abs_path(source_root)
    if not canon_root then
      return nil, root_err == "not_absolute" and "invalid_path" or root_err
    end
    if path_win ~= root_win then
      return nil, "path_escape"
    end
    if util.path_eq_for(canon_path, canon_root, root_win) then
      return nil, "invalid_path"
    end
    if not util.is_normalized_path_within_for(canon_path, canon_root, root_win) then
      return nil, "path_escape"
    end
    return util.strip_root(canon_path, canon_root), nil
  end

  local stack, err = resolve_dot_segments(p)
  if not stack then
    return nil, err
  end

  if #stack == 0 then
    return nil, "invalid_path"
  end
  return table.concat(stack, "/"), nil
end

local function validate_workspace(ws)
  if type(ws) ~= "table" or not util.non_empty(ws.id) or not util.non_empty(ws.root) then
    return nil, "invalid_workspace"
  end
  local canon_root, _, err = canonicalize_abs_path(ws.root)
  if not canon_root then
    return nil, err == "path_escape" and "path_escape" or "invalid_workspace"
  end
  return canon_root, nil
end

---@param source_ws PideFanoutWorkspaceSpec
---@param execution_ws? PideFanoutWorkspaceSpec|nil
---@return PideFanoutWorkspaceRelation|nil, string|nil
function M.resolve_workspaces(source_ws, execution_ws)
  local source_root, src_err = validate_workspace(source_ws)
  if not source_root then
    return nil, src_err
  end

  local exec_ws = execution_ws or source_ws
  local exec_root, exec_err = validate_workspace(exec_ws)
  if not exec_root then
    return nil, exec_err
  end

  local cross_workspace = source_ws.id ~= exec_ws.id
  local src_proj = util.non_empty(source_ws.project_id)
  local exec_proj = util.non_empty(exec_ws.project_id)
  local canon_src_proj = src_proj and (canonicalize_abs_path(src_proj) or src_proj) or nil
  local canon_exec_proj = exec_proj and (canonicalize_abs_path(exec_proj) or exec_proj) or nil
  if cross_workspace then
    if
      not canon_src_proj
      or not canon_exec_proj
      or not util.path_eq(canon_src_proj, canon_exec_proj)
    then
      return nil, "cross_project_workspace"
    end
  end

  return {
    source_workspace_id = source_ws.id,
    source_root = source_root,
    source_name = util.non_empty(source_ws.name),
    execution_workspace_id = exec_ws.id,
    execution_root = exec_root,
    execution_name = util.non_empty(exec_ws.name),
    execution_branch = util.non_empty(exec_ws.branch),
    execution_base_ref = pinned_ref(exec_ws.base_ref),
    reply_target_workspace_id = source_ws.id,
    reply_target_root = source_root,
    project_id = canon_src_proj or canon_exec_proj,
    cross_workspace = cross_workspace,
  },
    nil
end

local function map_base_ref(comment, source_ws, exec_ws, side)
  local comment_ref = pinned_ref(comment.base_ref)
  local exec_ref = pinned_ref(exec_ws.base_ref)
  local source_ref = pinned_ref(source_ws.base_ref)

  if side == "base" then
    if not comment_ref then
      return nil, nil, exec_ref, false, "unpinned_base_ref"
    end
    local diverged = exec_ref ~= nil and comment_ref ~= exec_ref
    return comment_ref, "comment", exec_ref, diverged, nil
  end

  local mapped, source
  if comment_ref then
    mapped, source = comment_ref, "comment"
  elseif exec_ref then
    mapped, source = exec_ref, "execution_workspace"
  elseif source_ref then
    mapped, source = source_ref, "source_workspace"
  else
    mapped, source = nil, "none"
  end

  local diverged = mapped ~= nil and exec_ref ~= nil and mapped ~= exec_ref
  return mapped, source, exec_ref, diverged, nil
end

local function map_anchor(comment, side, cross_workspace, src_range, opts)
  local cur_anchor = comment.anchor or "anchored"
  local cur_basis = type(comment.basis) == "string" and comment.basis or ""

  if not cross_workspace then
    return normalize_range(src_range), cur_anchor, cur_basis, "direct", false
  end

  if side == "base" then
    if opts.base_unreadable == true then
      return normalize_range(src_range), "outdated", cur_basis, "base_unreadable", false
    end
    return normalize_range(src_range), "anchored", cur_basis, "pinned_base_ref", false
  end

  if opts.execution_file_missing == true then
    return normalize_range(src_range), "outdated", cur_basis, "missing_in_execution", false
  end

  if type(opts.execution_lines) == "table" then
    local res = comment_relocate.relocate_comment(comment, opts.execution_lines)
    return normalize_range(res.range), res.anchor, res.basis, "relocated", false
  end

  return normalize_range(src_range), cur_anchor, cur_basis, "provisional", cur_anchor ~= "outdated"
end

---@param comment PideComment
---@param source_ws PideFanoutWorkspaceSpec
---@param execution_ws? PideFanoutWorkspaceSpec|nil
---@param opts? PideFanoutMapOpts
---@return PideFanoutCommentMapping|nil, string|nil
function M.map_comment(comment, source_ws, execution_ws, opts)
  opts = opts or {}
  if type(comment) ~= "table" or not util.non_empty(comment.id) then
    return nil, "invalid_comment"
  end

  local relation, ws_err = M.resolve_workspaces(source_ws, execution_ws)
  if not relation then
    return nil, ws_err
  end

  if
    util.non_empty(comment.workspace_id)
    and comment.workspace_id ~= relation.source_workspace_id
  then
    return nil, "comment_workspace_mismatch"
  end

  if type(comment.source_origin) == "table" then
    local c_proj = util.non_empty(comment.source_origin.project_id)
    local c_root = util.non_empty(comment.source_origin.root)
    local canon_c_proj = c_proj and (canonicalize_abs_path(c_proj) or c_proj) or nil
    local canon_c_root = c_root and (canonicalize_abs_path(c_root) or c_root) or nil
    if
      not canon_c_proj
      or not canon_c_root
      or not relation.project_id
      or not util.path_eq(canon_c_proj, relation.project_id)
      or not util.path_eq(canon_c_root, relation.source_root)
    then
      return nil, "comment_workspace_mismatch"
    end
  end

  local rel_path, path_err = M.normalize_relative_path(comment.file, relation.source_root)
  if not rel_path then
    return nil, path_err
  end

  local side = comment.side or "modified"
  local exec_ws = execution_ws or source_ws
  local mapped_ref, ref_source, exec_ref, ref_diverged, ref_err =
    map_base_ref(comment, source_ws, exec_ws, side)
  if ref_err then
    return nil, ref_err
  end

  local src_range = normalize_range(comment.range)
  local mapped_range, mapped_anchor, mapped_basis, strategy, needs_reloc =
    map_anchor(comment, side, relation.cross_workspace, src_range, opts)

  return {
    comment_id = comment.id,
    workspaces = relation,
    relative_path = rel_path,
    source_abs_path = join_root_rel(relation.source_root, rel_path),
    execution_abs_path = join_root_rel(relation.execution_root, rel_path),
    source_type = comment.source_type or "file",
    side = side,
    base_ref = mapped_ref,
    base_ref_source = ref_source,
    execution_base_ref = exec_ref,
    base_ref_diverged = ref_diverged,
    source_range = src_range,
    range = mapped_range,
    orig_range = normalize_range(comment.orig_range or src_range),
    anchor = mapped_anchor,
    anchor_strategy = strategy,
    needs_relocation = needs_reloc,
    basis = mapped_basis,
    quote = type(comment.quote) == "string" and comment.quote or "",
    hash = type(comment.hash) == "string" and comment.hash or "",
    snapshot = type(comment.snapshot) == "table" and vim.deepcopy(comment.snapshot) or nil,
    reply_target = {
      workspace_id = relation.reply_target_workspace_id,
      comment_id = comment.id,
    },
  },
    nil
end

local function classify_entry_blocker(entry)
  if type(entry) ~= "table" then
    return nil, nil
  end
  for rank, spec in ipairs(BLOCKER_SPECS) do
    if entry[spec.field] == true then
      return {
        comment_id = util.non_empty(entry.comment_id),
        file = util.non_empty(entry.file),
        code = spec.code,
        reason = spec.reason,
      },
        rank
    end
  end
  return nil, nil
end

---@param entries PideFanoutFileState[]
---@param opts? { requested_mode?: "worktree"|"current" }
---@return PideFanoutIsolationDecision|nil, string|nil
function M.evaluate_isolation_policy(entries, opts)
  opts = opts or {}
  local requested = opts.requested_mode or M.WORKSPACE_MODES.WORKTREE
  if requested ~= M.WORKSPACE_MODES.WORKTREE and requested ~= M.WORKSPACE_MODES.CURRENT then
    return nil, "invalid_workspace_mode"
  end

  if requested == M.WORKSPACE_MODES.CURRENT then
    return {
      requested_mode = M.WORKSPACE_MODES.CURRENT,
      effective_mode = M.WORKSPACE_MODES.CURRENT,
      decision = "use_current",
      isolation_allowed = false,
      downgraded = false,
      reason_code = M.ISOLATION_REASONS.EXPLICIT_CURRENT_WORKSPACE,
      reason = "Current workspace explicitly selected; constrain edits to referenced files only",
      shared_file_warning = true,
      blockers = {},
    },
      nil
  end

  local blockers = {}
  local primary_rank = nil
  for _, entry in ipairs(type(entries) == "table" and entries or {}) do
    local blocker, rank = classify_entry_blocker(entry)
    if blocker then
      table.insert(blockers, blocker)
      if not primary_rank or rank < primary_rank then
        primary_rank = rank
      end
    end
  end

  if #blockers == 0 then
    return {
      requested_mode = M.WORKSPACE_MODES.WORKTREE,
      effective_mode = M.WORKSPACE_MODES.WORKTREE,
      decision = "use_worktree",
      isolation_allowed = true,
      downgraded = false,
      reason_code = nil,
      reason = nil,
      shared_file_warning = false,
      blockers = {},
    },
      nil
  end

  local primary = BLOCKER_SPECS[primary_rank]
  return {
    requested_mode = M.WORKSPACE_MODES.WORKTREE,
    effective_mode = M.WORKSPACE_MODES.CURRENT,
    decision = "disable_isolation",
    isolation_allowed = false,
    downgraded = true,
    reason_code = primary.code,
    reason = primary.reason,
    shared_file_warning = true,
    blockers = blockers,
  },
    nil
end

---@param mapping PideFanoutCommentMapping
---@param opts? PideFanoutClosureOpts
---@return PideFanoutReviewClosure|nil, string|nil
function M.build_review_closure(mapping, opts)
  opts = opts or {}
  if
    type(mapping) ~= "table"
    or type(mapping.workspaces) ~= "table"
    or not util.non_empty(mapping.relative_path)
  then
    return nil, "invalid_mapping"
  end

  local ws = mapping.workspaces
  local cross = ws.cross_workspace == true
  local execution_available = opts.execution_available ~= false
  local child_thread_id = util.non_empty(opts.child_thread_id)
  local run_id = util.non_empty(opts.run_id)
  local reply_turn_ref = util.non_empty(opts.reply_turn_ref)

  local mapped_range = normalize_range(mapping.range)
  local exec_line = tonumber(opts.execution_line)
  local exec_end_line = tonumber(opts.execution_end_line)
  if not exec_end_line and not exec_line then
    exec_end_line = mapped_range.end_line
  end
  local exec_range = normalize_range({
    start_line = exec_line or mapped_range.start_line,
    end_line = exec_end_line,
  })

  local source_range = normalize_range(mapping.source_range or mapped_range)
  local source_target = {
    kind = "source_file",
    workspace_id = ws.source_workspace_id,
    workspace_name = ws.source_name,
    file = mapping.relative_path,
    abs_path = mapping.source_abs_path,
    line = source_range.start_line,
    end_line = source_range.end_line,
  }

  local execution_target = nil
  local notice = nil
  if cross then
    local exec_label = ws.execution_name or ws.execution_workspace_id
    local exec_ref_label = ws.execution_branch or ws.execution_workspace_id
    local source_label = ws.source_name or ws.source_workspace_id
    if execution_available then
      execution_target = {
        kind = "execution_file",
        workspace_id = ws.execution_workspace_id,
        workspace_name = ws.execution_name,
        branch = ws.execution_branch,
        file = mapping.relative_path,
        abs_path = mapping.execution_abs_path,
        line = exec_range.start_line,
        end_line = exec_range.end_line,
        anchor = mapping.anchor,
      }
      notice = {
        level = "warn",
        code = "cross_workspace_edits",
        summary = string.format(
          "Edits live in worktree %s (%s); source workspace %s still shows pre-edit code",
          exec_label,
          exec_ref_label,
          source_label
        ),
        hint = child_thread_id
            and "Open mapped file in execution worktree or press `t` to inspect child thread"
          or "Open mapped file in execution worktree",
      }
    else
      notice = {
        level = "warn",
        code = "execution_workspace_unavailable",
        summary = string.format(
          "Edits were made in worktree %s (%s), which is no longer available; "
            .. "source workspace %s still shows pre-edit code",
          exec_label,
          exec_ref_label,
          source_label
        ),
        hint = child_thread_id
            and "Falling back to source workspace file; press `t` to inspect child thread"
          or "Falling back to source workspace file",
      }
    end
  end

  local child_thread_target = child_thread_id
      and {
        kind = "child_thread",
        key = "t",
        thread_id = child_thread_id,
        workspace_id = ws.execution_workspace_id,
        run_id = run_id,
      }
    or nil

  return {
    comment_id = mapping.comment_id,
    cross_workspace = cross,
    code_state_diverged = cross,
    reply_target_workspace_id = ws.reply_target_workspace_id,
    execution_workspace_id = ws.execution_workspace_id,
    child_thread_id = child_thread_id,
    run_id = run_id,
    reply_turn_ref = reply_turn_ref,
    primary_jump = (cross and execution_available) and "execution_file" or "source_file",
    notice = notice,
    jump_targets = {
      source_file = source_target,
      execution_file = execution_target,
      child_thread = child_thread_target,
    },
  },
    nil
end

return M
