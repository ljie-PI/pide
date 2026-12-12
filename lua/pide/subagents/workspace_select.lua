--- Workspace selection, Managed worktree isolation, and shared-file prompt constraints.
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

M.WORKSPACE_MODES = {
  WORKTREE = "worktree",
  CURRENT = "current",
}

M.SHARED_FILE_CONSTRAINT = "Do not touch files not mentioned in this task."

local DEFAULT_CURRENT_REASON =
  "Current workspace explicitly selected; constrain edits to referenced files only"
local DEFAULT_DOWNGRADE_REASON = "Worktree isolation disabled due to uncommitted or dirty source "
  .. "files; running in current workspace"

local BLOCKER_SPECS = {
  {
    list_key = "dirty_files",
    code = "unsaved_dirty_buffer",
    reason = "Worktree isolation disabled: target file has unsaved buffer edits not present on "
      .. "disk or in HEAD; save the buffer or run in the current workspace",
  },
  {
    list_key = "untracked_files",
    code = "untracked_file",
    reason = "Worktree isolation disabled: target file is untracked or workspace-local and "
      .. "absent from HEAD; commit it or run in the current workspace",
  },
  {
    list_key = "uncommitted_files",
    code = "uncommitted_changes",
    reason = "Worktree isolation disabled: target file has uncommitted changes relative to HEAD "
      .. "that a Managed worktree will not inherit; commit changes or run in the current workspace",
  },
}

local worktree_seq = 0

local function slugify(text)
  local slug = (text or ""):lower():gsub("[^a-z0-9]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  if slug == "" then
    return nil
  end
  return slug
end

local function next_worktree_identity(task_package)
  worktree_seq = worktree_seq + 1
  local role_slug = slugify(util.non_empty(task_package.role) or "worker") or "worker"
  local hash = vim.fn.sha256(util.unique_token()):sub(1, 8)
  local label = string.format("subagent-%s-%d-%s", role_slug, worktree_seq, hash)
  return label, "pide/" .. label
end

local function append_file_list_blockers(blockers, list, spec)
  if type(list) ~= "table" then
    return false
  end
  local added = false
  for _, item in ipairs(list) do
    local file = nil
    local comment_id = nil
    if type(item) == "string" then
      file = util.non_empty(item)
    elseif type(item) == "table" then
      file = util.non_empty(item.file)
      comment_id = util.non_empty(item.comment_id)
    end
    if file or comment_id then
      table.insert(blockers, {
        comment_id = comment_id,
        file = file,
        code = spec.code,
        reason = spec.reason,
      })
      added = true
    end
  end
  return added
end

local function has_explicit_blocker_lists(opts)
  for _, spec in ipairs(BLOCKER_SPECS) do
    if type(opts[spec.list_key]) == "table" then
      return true
    end
  end
  return false
end

local function collect_explicit_blockers(opts)
  local blockers = {}
  local primary_rank = nil

  for rank, spec in ipairs(BLOCKER_SPECS) do
    if append_file_list_blockers(blockers, opts[spec.list_key], spec) and not primary_rank then
      primary_rank = rank
    end
  end

  return blockers, primary_rank
end

local function is_pide_attachment_path(rel)
  return (vim.startswith(rel, ".pide/plans/") and rel ~= ".pide/plans/")
    or (vim.startswith(rel, ".pide/artifacts/") and rel ~= ".pide/artifacts/")
end

local function is_ignored_pide_path(rel, attachment_set)
  if rel == ".pide" or vim.startswith(rel, ".pide/") then
    return not (is_pide_attachment_path(rel) and attachment_set[rel] == true)
  end
  return false
end

local function collect_attachment_paths(source_root, attachments)
  local ordered = {}
  local set = {}
  if type(attachments) ~= "table" then
    return ordered, set
  end
  for _, att in ipairs(attachments) do
    if type(att) == "table" and util.non_empty(att.path) then
      local rel = workspace.relative_path(source_root, att.path)
      if rel and not set[rel] then
        set[rel] = true
        table.insert(ordered, rel)
      end
    end
  end
  table.sort(ordered)
  return ordered, set
end

local function parse_porcelain_path(x, raw)
  local path = raw
  if x == "R" or x == "C" then
    local renamed = raw:match(" -> (.+)$")
    if renamed then
      path = renamed
    end
  end
  if #path >= 2 and path:sub(1, 1) == '"' and path:sub(-1) == '"' then
    path = path:sub(2, -2):gsub('\\"', '"'):gsub("\\\\", "\\")
  end
  path = path:gsub("\\", "/")
  return util.non_empty(path)
end

local function inspect_source_workspace(source_ws, task_package)
  local attachment_paths, attachment_set =
    collect_attachment_paths(source_ws.root, task_package.attachments)

  local dirty_files = {}
  local dirty_set = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) then
      if
        vim.bo[buf].buftype == ""
        and vim.bo[buf].modified
        and vim.b[buf].pide_diff_side ~= "base"
      then
        local name = vim.api.nvim_buf_get_name(buf)
        if name ~= "" then
          local rel = workspace.relative_path(source_ws.root, name)
          if rel and not is_ignored_pide_path(rel, attachment_set) and not dirty_set[rel] then
            dirty_set[rel] = true
            table.insert(dirty_files, rel)
          end
        end
      end
    end
  end
  table.sort(dirty_files)

  local status_out, status_err = util.run_git(
    source_ws.root,
    { "-c", "core.quotepath=false", "status", "--porcelain=v1", "-uall" }
  )
  if not status_out then
    return nil, nil, "failed to inspect source workspace git status: " .. tostring(status_err)
  end

  local untracked_files = {}
  local untracked_set = {}
  local uncommitted_files = {}
  local uncommitted_set = {}

  for line in status_out:gmatch("[^\r\n]+") do
    if #line >= 4 then
      local x = line:sub(1, 1)
      local y = line:sub(2, 2)
      local rel = parse_porcelain_path(x, line:sub(4))
      if rel and not is_ignored_pide_path(rel, attachment_set) and not dirty_set[rel] then
        if x == "?" and y == "?" then
          if not untracked_set[rel] then
            untracked_set[rel] = true
            table.insert(untracked_files, rel)
          end
        elseif not (x == "!" and y == "!") then
          if not untracked_set[rel] and not uncommitted_set[rel] then
            uncommitted_set[rel] = true
            table.insert(uncommitted_files, rel)
          end
        end
      end
    end
  end

  for _, rel in ipairs(attachment_paths) do
    if
      not is_ignored_pide_path(rel, attachment_set)
      and not dirty_set[rel]
      and not untracked_set[rel]
      and not uncommitted_set[rel]
    then
      local stat = vim.uv.fs_stat(source_ws.root .. "/" .. rel)
      local in_head = util.run_git(source_ws.root, { "cat-file", "-e", "HEAD:" .. rel }) ~= nil
      if (stat ~= nil or is_pide_attachment_path(rel)) and not in_head then
        untracked_set[rel] = true
        table.insert(untracked_files, rel)
      end
    end
  end

  table.sort(untracked_files)
  table.sort(uncommitted_files)

  local blockers = {}
  local primary_rank = nil
  local lists = {
    dirty_files = dirty_files,
    untracked_files = untracked_files,
    uncommitted_files = uncommitted_files,
  }
  for rank, spec in ipairs(BLOCKER_SPECS) do
    if append_file_list_blockers(blockers, lists[spec.list_key], spec) and not primary_rank then
      primary_rank = rank
    end
  end

  return blockers, primary_rank, nil
end

---@param opts? table
---@return table|nil, string|nil
function M.resolve_source_workspace(opts)
  opts = opts or {}
  local source_id = util.non_empty(opts.source_workspace_id)
  if source_id then
    local ws = workspace.get(source_id)
    if not ws then
      return nil, "unknown source workspace: " .. tostring(source_id)
    end
    return ws, nil
  end
  local ws = workspace.current()
  if not ws then
    return nil, "no active workspace"
  end
  return ws, nil
end

---@param task_package table
---@param opts? table
---@param requested_mode string
---@param source_ws? table
---@return table|nil, string|nil
function M.evaluate_isolation(task_package, opts, requested_mode, source_ws)
  opts = opts or {}

  if
    requested_mode ~= M.WORKSPACE_MODES.WORKTREE and requested_mode ~= M.WORKSPACE_MODES.CURRENT
  then
    return nil, "invalid workspace mode: " .. tostring(requested_mode)
  end

  if requested_mode == M.WORKSPACE_MODES.CURRENT then
    return {
      requested_mode = M.WORKSPACE_MODES.CURRENT,
      effective_mode = M.WORKSPACE_MODES.CURRENT,
      decision = "use_current",
      downgraded = false,
      shared_file_warning = true,
      reason_code = "explicit_current_workspace",
      reason = DEFAULT_CURRENT_REASON,
      blockers = {},
    },
      nil
  end

  local policy = task_package.isolation_policy or opts.isolation_policy
  if type(policy) == "table" then
    local decision = util.non_empty(policy.decision)
    if
      decision
      and decision ~= "use_worktree"
      and decision ~= "use_current"
      and decision ~= "disable_isolation"
    then
      return nil, "invalid isolation_policy decision: " .. tostring(decision)
    end
    if
      decision == "disable_isolation"
      or decision == "use_current"
      or policy.isolation_allowed == false
      or policy.effective_mode == M.WORKSPACE_MODES.CURRENT
    then
      local downgraded = decision ~= "use_current"
      local default_reason = downgraded and DEFAULT_DOWNGRADE_REASON or DEFAULT_CURRENT_REASON
      return {
        requested_mode = M.WORKSPACE_MODES.WORKTREE,
        effective_mode = M.WORKSPACE_MODES.CURRENT,
        decision = downgraded and "disable_isolation" or "use_current",
        downgraded = downgraded,
        shared_file_warning = true,
        reason_code = util.non_empty(policy.reason_code)
          or (downgraded and "uncommitted_changes" or "explicit_current_workspace"),
        reason = util.non_empty(policy.reason) or default_reason,
        blockers = type(policy.blockers) == "table" and vim.deepcopy(policy.blockers) or {},
      },
        nil
    end
    return {
      requested_mode = M.WORKSPACE_MODES.WORKTREE,
      effective_mode = M.WORKSPACE_MODES.WORKTREE,
      decision = "use_worktree",
      downgraded = false,
      shared_file_warning = false,
      reason_code = nil,
      reason = nil,
      blockers = {},
    },
      nil
  end

  local blockers, primary_rank, inspect_err
  if has_explicit_blocker_lists(opts) then
    blockers, primary_rank = collect_explicit_blockers(opts)
  elseif type(source_ws) == "table" then
    blockers, primary_rank, inspect_err = inspect_source_workspace(source_ws, task_package)
    if inspect_err then
      return nil, inspect_err
    end
  else
    blockers = {}
  end

  if #blockers > 0 then
    local primary = BLOCKER_SPECS[primary_rank]
    return {
      requested_mode = M.WORKSPACE_MODES.WORKTREE,
      effective_mode = M.WORKSPACE_MODES.CURRENT,
      decision = "disable_isolation",
      downgraded = true,
      shared_file_warning = true,
      reason_code = primary.code,
      reason = primary.reason,
      blockers = blockers,
    },
      nil
  end

  return {
    requested_mode = M.WORKSPACE_MODES.WORKTREE,
    effective_mode = M.WORKSPACE_MODES.WORKTREE,
    decision = "use_worktree",
    downgraded = false,
    shared_file_warning = false,
    reason_code = nil,
    reason = nil,
    blockers = {},
  },
    nil
end

---@param resolution table|nil
---@return string|nil
function M.build_shared_file_notice(resolution)
  if type(resolution) ~= "table" or resolution.shared_file_warning ~= true then
    return nil
  end
  local lines = {
    "Shared workspace warning: running directly in the source workspace without worktree "
      .. "isolation; concurrent edits may conflict with user changes or other tasks.",
  }
  if resolution.downgraded == true and util.non_empty(resolution.reason) then
    table.insert(lines, "Isolation downgrade reason: " .. resolution.reason)
  end
  table.insert(lines, M.SHARED_FILE_CONSTRAINT)
  return table.concat(lines, "\n")
end

---@param instructions string|nil
---@param resolution table|nil
---@return string|nil
function M.apply_instruction_constraints(instructions, resolution)
  local notice = M.build_shared_file_notice(resolution)
  local existing = util.non_empty(instructions)
  if not notice then
    return existing
  end
  if existing then
    return notice .. "\n\n" .. existing
  end
  return notice
end

---@param resolution table
---@return table
function M.snapshot(resolution)
  return {
    requested_mode = resolution.requested_mode,
    effective_mode = resolution.effective_mode,
    decision = resolution.decision,
    source_workspace_id = resolution.source_workspace_id,
    execution_workspace_id = resolution.execution_workspace_id,
    created_worktree = resolution.created_worktree == true,
    base_ref = resolution.base_ref,
    downgraded = resolution.downgraded == true,
    shared_file_warning = resolution.shared_file_warning == true,
    reason_code = resolution.reason_code,
    reason = resolution.reason,
    blockers = vim.deepcopy(resolution.blockers or {}),
  }
end

local function finalize_current_workspace(source_ws, eval, opts)
  if workspace.is_read_only(source_ws) then
    return nil, nil, "read_only"
  end
  if eval.downgraded and opts.silent ~= true and util.non_empty(eval.reason) then
    util.notify(eval.reason, vim.log.levels.WARN)
  end
  eval.source_workspace_id = source_ws.id
  eval.execution_workspace_id = source_ws.id
  eval.created_worktree = false
  eval.base_ref = source_ws.base_ref
  return source_ws, eval, nil
end

---@param task_package table
---@param opts? table
---@return table|nil, table|nil, string|nil
function M.resolve(task_package, opts)
  opts = opts or {}
  local task_ws = type(task_package.workspace) == "table" and task_package.workspace or {}

  local source_ws, src_err = M.resolve_source_workspace(opts)
  if not source_ws then
    return nil, nil, src_err
  end

  local explicit_mode = util.non_empty(task_ws.mode)
  if
    explicit_mode
    and explicit_mode ~= M.WORKSPACE_MODES.WORKTREE
    and explicit_mode ~= M.WORKSPACE_MODES.CURRENT
  then
    return nil, nil, "invalid workspace mode: " .. tostring(explicit_mode)
  end

  local explicit_exec_id = util.non_empty(task_ws.ws_id)
    or util.non_empty(opts.execution_workspace_id)
  if explicit_exec_id then
    local exec_ws = workspace.get(explicit_exec_id)
    if not exec_ws then
      return nil, nil, "unknown execution workspace: " .. tostring(explicit_exec_id)
    end
    local same_ws = exec_ws.id == source_ws.id
    if same_ws then
      if explicit_mode == M.WORKSPACE_MODES.WORKTREE then
        return nil,
          nil,
          "conflicting workspace selection: mode 'worktree' cannot target source workspace"
      end
      local eval, eval_err = M.evaluate_isolation(task_package, opts, M.WORKSPACE_MODES.CURRENT)
      if not eval then
        return nil, nil, eval_err
      end
      return finalize_current_workspace(source_ws, eval, opts)
    end

    local src_proj = util.non_empty(source_ws.project_id)
    local exec_proj = util.non_empty(exec_ws.project_id)
    if not src_proj or not exec_proj or src_proj ~= exec_proj then
      return nil, nil, "cross_project_workspace"
    end
    if explicit_mode == M.WORKSPACE_MODES.CURRENT then
      return nil,
        nil,
        "conflicting workspace selection: mode 'current' cannot target "
          .. "a different execution workspace"
    end

    local eval, eval_err =
      M.evaluate_isolation(task_package, opts, M.WORKSPACE_MODES.WORKTREE, source_ws)
    if not eval then
      return nil, nil, eval_err
    end
    if eval.effective_mode == M.WORKSPACE_MODES.CURRENT then
      return finalize_current_workspace(source_ws, eval, opts)
    end
    if workspace.is_read_only(exec_ws) then
      return nil, nil, "read_only"
    end
    eval.source_workspace_id = source_ws.id
    eval.execution_workspace_id = exec_ws.id
    eval.created_worktree = false
    eval.base_ref = exec_ws.base_ref
    return exec_ws, eval, nil
  end

  local requested_mode = explicit_mode or M.WORKSPACE_MODES.WORKTREE

  local eval, eval_err = M.evaluate_isolation(task_package, opts, requested_mode, source_ws)
  if not eval then
    return nil, nil, eval_err
  end

  if eval.effective_mode == M.WORKSPACE_MODES.CURRENT then
    return finalize_current_workspace(source_ws, eval, opts)
  end

  local base_ref = util.non_empty(task_ws.base_ref) or "HEAD"
  local wt_name, wt_branch = next_worktree_identity(task_package)
  local exec_ws, wt_err = workspace.create_managed({
    source_root = source_ws.root,
    name = wt_name,
    branch = wt_branch,
    base_ref = base_ref,
    worktree_base = opts.worktree_base,
    silent = opts.silent ~= false,
  })
  if not exec_ws then
    return nil, nil, wt_err
  end
  if workspace.is_read_only(exec_ws) then
    return nil, nil, "read_only"
  end

  eval.source_workspace_id = source_ws.id
  eval.execution_workspace_id = exec_ws.id
  eval.created_worktree = true
  eval.base_ref = exec_ws.base_ref
  return exec_ws, eval, nil
end

function M.reset()
  worktree_seq = 0
end

return M
