--- PR base synchronization (merge/rebase) inspection, confirmation, and execution.
local pr_gh = require("pide.pr.gh")
local pr_preflight = require("pide.pr.preflight")
local pr_status = require("pide.pr.status")
local pr_target = require("pide.pr.target")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local uv = vim.uv
local UNAUTHORIZED = pr_target.UNAUTHORIZED
local DEFAULT_SYNC_TIMEOUT_MS = 30000

local ACTIVE_OP_FILE_MARKERS = {
  { path = "MERGE_HEAD", op = "merge" },
  { path = "CHERRY_PICK_HEAD", op = "cherry-pick" },
  { path = "REVERT_HEAD", op = "revert" },
  { path = "BISECT_LOG", op = "bisect" },
}
local ACTIVE_OP_DIR_MARKERS = { "rebase-merge", "rebase-apply" }

---@type (fun(args: string[], opts: table): table)|nil
local custom_sync_runner = nil

---@param fn (fun(args: string[], opts: table): table)|nil
function M.set_sync_runner(fn)
  assert(fn == nil or type(fn) == "function", "git sync runner must be a function or nil")
  custom_sync_runner = fn
end

function M.reset()
  custom_sync_runner = nil
end

---@param cwd string
---@return boolean inside_work_tree, string|nil git_dir
local function read_worktree_git_dir(cwd)
  local res = pr_preflight.run_git_raw(cwd, { "rev-parse", "--is-inside-work-tree", "--git-dir" })
  if not res.ok then
    return false, nil
  end
  local lines = util.split_lines(vim.trim(res.stdout))
  if #lines < 2 or vim.trim(lines[1]) ~= "true" then
    return false, nil
  end
  return true, util.resolve_path(cwd, lines[2])
end

---@param cwd string
---@param git_dir? string
---@return { active: boolean, operation: string|nil }
local function detect_active_git_operation(cwd, git_dir)
  local resolved_dir = util.non_empty(git_dir)
  if not resolved_dir then
    local res = pr_preflight.run_git_raw(cwd, { "rev-parse", "--git-dir" })
    if not res.ok then
      return { active = false, operation = nil }
    end
    resolved_dir = util.resolve_path(cwd, res.stdout)
  end
  if not resolved_dir then
    return { active = false, operation = nil }
  end
  for _, item in ipairs(ACTIVE_OP_FILE_MARKERS) do
    local st = uv.fs_stat(resolved_dir .. "/" .. item.path)
    if st and st.type == "file" then
      return { active = true, operation = item.op }
    end
  end
  for _, dir_name in ipairs(ACTIVE_OP_DIR_MARKERS) do
    local st = uv.fs_stat(resolved_dir .. "/" .. dir_name)
    if st and st.type == "directory" then
      return { active = true, operation = "rebase" }
    end
  end
  return { active = false, operation = nil }
end

---@param cwd string
---@return string[]
local function list_conflicted_files(cwd)
  local seen = {}
  local files = {}
  local function add(path)
    local clean = util.non_empty(path and vim.trim(path) or nil)
    if clean and not seen[clean] then
      seen[clean] = true
      table.insert(files, clean)
    end
  end

  local diff_u = pr_preflight.run_git_raw(cwd, { "diff", "--name-only", "--diff-filter=U" })
  if diff_u.ok and vim.trim(diff_u.stdout) ~= "" then
    for line in diff_u.stdout:gmatch("[^\r\n]+") do
      add(line)
    end
  end

  if #files == 0 then
    local st = pr_preflight.run_git_raw(cwd, { "status", "--porcelain" })
    if st.ok and vim.trim(st.stdout) ~= "" then
      local conflict_codes = {
        UU = true,
        AA = true,
        DD = true,
        AU = true,
        UA = true,
        DU = true,
        UD = true,
      }
      for line in st.stdout:gmatch("[^\r\n]+") do
        local xy = line:sub(1, 2)
        if conflict_codes[xy] then
          add(line:sub(4))
        end
      end
    end
  end

  table.sort(files)
  return files
end

---@param ws_id? string
---@param opts? { base_ref?: string, remote?: string }
---@return table
function M.inspect_sync_base(ws_id, opts)
  opts = type(opts) == "table" and opts or {}
  local result = {
    ok = false,
    blockers = {},
    warnings = {},
    project_id = nil,
    ws_id = nil,
    worktree_name = nil,
    root = nil,
    remote = nil,
    push_url = nil,
    branch = nil,
    target_ref = nil,
    head_sha = nil,
    base_ref = nil,
    base_branch = nil,
    base_sha = nil,
    ahead = 0,
    behind = 0,
    dirty = false,
    active_operation = nil,
    conflicted_files = {},
    has_conflicts = false,
    predicted_conflicts = {},
  }

  local ws, ws_err = workspace.resolve(ws_id)
  if not ws then
    table.insert(result.blockers, ws_id ~= nil and ws_err or "no_workspace")
    return result
  end

  local cwd = util.normalize_path(ws.root)
  result.project_id = util.non_empty(ws.project_id) and util.normalize_path(ws.project_id) or nil
  result.ws_id = ws.id
  result.worktree_name = ws.name
  result.root = cwd

  local inside, git_dir = read_worktree_git_dir(cwd)
  if not inside then
    table.insert(result.blockers, "not_git_repo")
    return result
  end

  local state = pr_preflight.read_worktree_state(cwd)
  if state.head_sha then
    result.head_sha = state.head_sha
  else
    table.insert(result.blockers, "no_head_commit")
  end

  if state.branch then
    result.branch = state.branch
    result.target_ref = pr_target.full_branch_ref(result.branch)
  else
    table.insert(result.blockers, "detached_head")
  end

  local active_op = detect_active_git_operation(cwd, git_dir)
  if active_op.active then
    result.active_operation = active_op.operation
    result.conflicted_files = list_conflicted_files(cwd)
    table.insert(result.blockers, "active_git_operation:" .. tostring(active_op.operation))
  end

  if state.dirty then
    result.dirty = true
    table.insert(result.blockers, "dirty_tree")
  end

  local remote_info = pr_gh.resolve_remote_info(cwd, result.branch, state.upstream, opts.remote)
  result.remote = remote_info.remote
  result.push_url = remote_info.push_url

  local cached = pr_status.get_cached_status(ws.id)
  local cached_base = (
    cached
    and cached.status == "ready"
    and cached.pr
    and util.non_empty(cached.pr.base_ref)
  )
      and cached.pr.base_ref
    or nil
  local repo_hint = cached_base and { default_branch = cached_base } or nil

  local base_ref, base_sha = pr_preflight.resolve_base_ref(cwd, ws, opts, repo_hint)
  result.base_ref = base_ref
  result.base_sha = base_sha
  result.base_branch = pr_gh.normalize_base_branch(base_ref or cached_base, result.remote, cwd)
  if not base_sha then
    table.insert(result.blockers, "missing_base_ref")
  elseif result.head_sha then
    local counts_res = pr_preflight.run_git_raw(
      cwd,
      { "rev-list", "--left-right", "--count", base_sha .. "..." .. result.head_sha }
    )
    if counts_res.ok then
      local behind_s, ahead_s = counts_res.stdout:match("(%d+)%s+(%d+)")
      result.behind = tonumber(behind_s) or 0
      result.ahead = tonumber(ahead_s) or 0
    end
    local conflict_check = pr_preflight.check_merge_conflicts(cwd, base_sha, result.head_sha)
    result.has_conflicts = conflict_check.has_conflicts
    result.predicted_conflicts = conflict_check.files
    if result.has_conflicts then
      table.insert(result.warnings, "merge_conflicts_predicted")
    end
  end

  result.ok = #result.blockers == 0
  return result
end

---@param info table
---@param mode "merge"|"rebase"
---@return PidePrConfirmation
function M.build_sync_base_confirmation(info, mode)
  assert(mode == "merge" or mode == "rebase", "sync_base mode must be 'merge' or 'rebase'")
  info = type(info) == "table" and info or {}
  return pr_target.build_snapshot({
    operation = "sync_base",
    sync_mode = mode,
    project_id = info.project_id,
    ws_id = info.ws_id,
    root = info.root,
    remote = info.remote,
    push_url = info.push_url,
    branch = info.branch,
    target_ref = info.target_ref,
    base_ref = info.base_ref,
    base_branch = info.base_branch,
    base_sha = info.base_sha,
    head_sha = info.head_sha,
    confirmation_id = util.unique_token(),
  })
end

---@param cwd string
---@param mode "merge"|"rebase"
---@param base_sha string
---@param opts table
---@return { ok: boolean, code: integer, stdout: string, stderr: string, error: string|nil }
local function run_git_sync_command(cwd, mode, base_sha, opts)
  local args = mode == "rebase" and { "rebase", base_sha } or { "merge", "--no-edit", base_sha }
  local run_opts = {
    cwd = cwd,
    mode = mode,
    base_sha = base_sha,
    base_ref = opts.base_ref,
    timeout_ms = tonumber(opts.timeout_ms) or DEFAULT_SYNC_TIMEOUT_MS,
  }
  local runner = type(opts.sync_runner) == "function" and opts.sync_runner or custom_sync_runner
  if runner then
    local ok_call, raw = pcall(runner, vim.list_slice(args), run_opts)
    if not ok_call then
      return { ok = false, code = -1, stdout = "", stderr = "", error = tostring(raw) }
    end
    local res = type(raw) == "table" and raw or {}
    local ok = res.ok ~= nil and res.ok == true or res.code == 0
    return {
      ok = ok,
      code = tonumber(res.code) or (ok and 0 or 1),
      stdout = type(res.stdout) == "string" and res.stdout or "",
      stderr = type(res.stderr) == "string" and res.stderr or "",
      error = util.non_empty(res.error)
        or (not ok and (util.non_empty(vim.trim(res.stderr or "")) or "git sync failed") or nil),
    }
  end

  local res = pr_preflight.run_git_raw(cwd, args, run_opts.timeout_ms)
  return {
    ok = res.ok,
    code = res.code,
    stdout = res.stdout,
    stderr = res.stderr,
    error = not res.ok and (util.non_empty(vim.trim(res.stderr)) or util.non_empty(
      vim.trim(res.stdout)
    ) or ("git " .. mode .. " failed")) or nil,
  }
end

---@param mismatches PidePrMismatch[]
---@return boolean
local function has_base_drift(mismatches)
  for _, item in ipairs(mismatches or {}) do
    if item.field == "base_sha" or item.field == "base_ref" or item.field == "base_branch" then
      return true
    end
  end
  return false
end

---@param ws_id string
---@param confirmation PidePrConfirmation
---@param mode "merge"|"rebase"
---@param inspect_opts { base_ref?: string, remote?: string }
---@param fetched boolean
---@return table|nil info, table|nil fail_res, string|nil fail_err
local function verify_sync_target(ws_id, confirmation, mode, inspect_opts, fetched)
  local info = M.inspect_sync_base(ws_id, inspect_opts)
  local snap = M.build_sync_base_confirmation(info, mode)
  local cmp = pr_target.compare(confirmation, snap, { fields = pr_target.SYNC_BASE_FIELDS })
  if not cmp.ok then
    local drifted = has_base_drift(cmp.mismatches)
    local outcome = drifted and "base_drifted" or "confirmation_mismatch"
    pr_target.invalidate(confirmation.confirmation_id, outcome)
    local err = outcome .. ": " .. pr_target.format_mismatches(cmp.mismatches)
    return nil,
      {
        outcome = outcome,
        error = err,
        mismatches = cmp.mismatches,
        diff = cmp.diff,
        requires_reconfirm = true,
        fetched = fetched,
        executed = false,
        pushed = false,
        inspection = info,
        next_confirmation = info.ok and M.build_sync_base_confirmation(info, mode) or nil,
      },
      err
  end

  if not info.ok then
    local err = table.concat(info.blockers, ", ")
    return nil,
      {
        outcome = "blocked",
        error = err,
        blockers = info.blockers,
        dirty = info.dirty,
        active_operation = info.active_operation,
        conflicted_files = info.conflicted_files,
        fetched = fetched,
        executed = false,
        pushed = false,
        inspection = info,
      },
      err
  end

  return info, nil, nil
end

---@class PidePrSyncBaseOpts
---@field ws_id? string
---@field mode? "merge"|"rebase"
---@field base_ref? string
---@field remote? string
---@field authorized? boolean
---@field confirmation? PidePrConfirmation
---@field execute? boolean
---@field interactive? boolean
---@field skip_fetch? boolean
---@field fetch_runner? fun(args: string[], opts: PideGitFetchOpts): table
---@field sync_runner? fun(args: string[], opts: table): table
---@field on_complete? fun(res: table, err: string|nil)
---@field on_cancel? fun()
---@field silent? boolean
---@field timeout_ms? integer

---@param ws_id? string
---@param opts? PidePrSyncBaseOpts
---@return table, string|nil
function M.execute_sync_base(ws_id, opts)
  if type(opts) ~= "table" or opts.authorized ~= true then
    return { outcome = "unauthorized", error = UNAUTHORIZED, executed = false, pushed = false },
      UNAUTHORIZED
  end

  local ws, ws_err = workspace.resolve(ws_id)
  if not ws then
    local err = ws_id ~= nil and ws_err or "no_workspace"
    return { outcome = "error", error = err, executed = false, pushed = false }, err
  end

  if type(opts.confirmation) ~= "table" then
    return {
      outcome = "confirmation_missing",
      error = "missing_confirmation",
      requires_reconfirm = true,
      executed = false,
      pushed = false,
    },
      "missing_confirmation"
  end

  local inv_reason = pr_target.check_invalidated(opts.confirmation)
  if inv_reason then
    local err = "confirmation_invalidated: " .. inv_reason
    return {
      outcome = "confirmation_invalidated",
      error = err,
      requires_reconfirm = true,
      executed = false,
      pushed = false,
    },
      err
  end

  local mode = util.non_empty(opts.mode) or util.non_empty(opts.confirmation.sync_mode)
  if mode ~= "merge" and mode ~= "rebase" then
    return {
      outcome = "invalid_mode",
      error = "invalid_sync_mode",
      executed = false,
      pushed = false,
    },
      "invalid_sync_mode"
  end

  if opts.confirmation.operation ~= "sync_base" then
    local err = "confirmation_mismatch: operation"
    return {
      outcome = "confirmation_mismatch",
      error = err,
      mismatches = {
        { field = "operation", expected = opts.confirmation.operation, actual = "sync_base" },
      },
      diff = {
        operation = { expected = opts.confirmation.operation, actual = "sync_base" },
      },
      requires_reconfirm = true,
      executed = false,
      pushed = false,
    },
      err
  end

  local explicit_base_ref = util.non_empty(opts.base_ref and vim.trim(opts.base_ref) or nil)
  local base_ref_opt = explicit_base_ref or util.non_empty(opts.confirmation.base_ref)
  local remote_opt = util.non_empty(opts.remote) or util.non_empty(opts.confirmation.remote)

  local pre_info, pre_fail, pre_err = verify_sync_target(
    ws.id,
    opts.confirmation,
    mode,
    { base_ref = base_ref_opt, remote = remote_opt },
    false
  )
  if not pre_info then
    return pre_fail, pre_err
  end

  local fetched = false
  if opts.skip_fetch ~= true then
    local fetch_res = pr_gh.git_fetch(ws.root, {
      remote = pre_info.remote,
      base_branch = pre_info.base_branch,
      fetch_runner = opts.fetch_runner,
      timeout_ms = opts.timeout_ms,
    })
    if not fetch_res.ok then
      local err = fetch_res.error or "git fetch failed"
      return {
        outcome = "fetch_failed",
        error = err,
        fetched = false,
        executed = false,
        pushed = false,
        inspection = pre_info,
      },
        err
    end
    fetched = fetch_res.skipped ~= true
  end

  local post_base_ref_opt = base_ref_opt
  if not explicit_base_ref and fetched and pre_info.remote and pre_info.base_branch then
    local remote_tracking = pre_info.remote .. "/" .. pre_info.base_branch
    if pr_preflight.resolve_commit_sha(ws.root, remote_tracking) then
      post_base_ref_opt = remote_tracking
    end
  end

  local post_info, post_fail, post_err = verify_sync_target(
    ws.id,
    opts.confirmation,
    mode,
    { base_ref = post_base_ref_opt, remote = remote_opt },
    fetched
  )
  if not post_info then
    return post_fail, post_err
  end

  if post_info.behind == 0 then
    pr_target.invalidate(opts.confirmation.confirmation_id, "consumed")
    return {
      outcome = "up_to_date",
      mode = mode,
      fetched = fetched,
      executed = false,
      pushed = false,
      ahead = post_info.ahead,
      behind = 0,
      base_ref = post_info.base_ref,
      base_sha = post_info.base_sha,
      head_sha = post_info.head_sha,
      inspection = post_info,
    },
      nil
  end

  pr_target.invalidate(opts.confirmation.confirmation_id, "consumed")
  local old_head = post_info.head_sha
  local sync_res = run_git_sync_command(ws.root, mode, post_info.base_sha, {
    base_ref = post_info.base_ref,
    sync_runner = opts.sync_runner,
    timeout_ms = opts.timeout_ms,
  })

  if sync_res.ok then
    workspace.refresh_status_async(ws.id)
    local new_head = pr_preflight.resolve_commit_sha(ws.root, "HEAD") or old_head
    return {
      outcome = "synced",
      mode = mode,
      fetched = fetched,
      executed = true,
      pushed = false,
      old_head_sha = old_head,
      new_head_sha = new_head,
      base_ref = post_info.base_ref,
      base_sha = post_info.base_sha,
      ahead = post_info.ahead,
      behind = post_info.behind,
    },
      nil
  end

  local conflicted_files = list_conflicted_files(ws.root)
  local active_op = detect_active_git_operation(ws.root)
  if #conflicted_files > 0 or active_op.active then
    -- Stop cleanly on conflict without aborting, overwriting, or pushing.
    local file_summary = #conflicted_files > 0 and table.concat(conflicted_files, ", ")
      or "unresolved conflicts"
    local err = "sync_base_conflict: " .. file_summary
    return {
      outcome = "conflict",
      mode = mode,
      fetched = fetched,
      executed = true,
      pushed = false,
      aborted = false,
      active_operation = active_op.operation or mode,
      conflicted_files = conflicted_files,
      error = err,
      stderr = sync_res.stderr,
    },
      err
  end

  local err = sync_res.error or ("git " .. mode .. " failed")
  return {
    outcome = "sync_failed",
    mode = mode,
    fetched = fetched,
    executed = false,
    pushed = false,
    error = err,
    stderr = sync_res.stderr,
  },
    err
end

---@param res table
---@param silent boolean
local function notify_sync_base_result(res, silent)
  if silent or type(res) ~= "table" then
    return
  end
  if res.outcome == "synced" then
    util.notify(
      string.format(
        "Synced %s via %s (%s -> %s)",
        tostring(res.base_ref or "base"),
        tostring(res.mode),
        pr_target.short_sha(res.old_head_sha),
        pr_target.short_sha(res.new_head_sha)
      ),
      vim.log.levels.INFO
    )
  elseif res.outcome == "up_to_date" then
    util.notify(
      string.format("Branch is already up to date with %s", tostring(res.base_ref or "base")),
      vim.log.levels.INFO
    )
  elseif res.outcome == "conflict" then
    local files = #(res.conflicted_files or {}) > 0 and table.concat(res.conflicted_files, ", ")
      or "(inspect git status)"
    util.notify(
      string.format(
        "Sync Base stopped on %s conflict (not aborted, not pushed). Conflicted files: %s",
        tostring(res.mode or "git"),
        files
      ),
      vim.log.levels.WARN
    )
  elseif res.outcome == "base_drifted" then
    util.notify(
      "Base changed during fetch; re-confirmation required before syncing",
      vim.log.levels.WARN
    )
  else
    util.notify("Sync Base failed: " .. tostring(res.error or res.outcome), vim.log.levels.WARN)
  end
end

---@param current_info table
---@param snaps table<string, PidePrConfirmation>
---@param opts? { only_mode?: string, reconfirm?: boolean, drift_summary?: string }
---@return table[]
local function build_sync_base_picker_items(current_info, snaps, opts)
  opts = opts or {}
  local is_reconfirm = opts.reconfirm == true
  local mode_display = opts.only_mode or "merge or rebase"
  local items = {
    {
      header = true,
      label = string.format(
        "Worktree: %s (%s)",
        tostring(current_info.worktree_name or current_info.ws_id),
        tostring(current_info.root)
      ),
    },
    {
      header = true,
      label = string.format(
        "Branch: %s @ %s",
        tostring(current_info.branch),
        pr_target.short_sha(current_info.head_sha)
      ),
    },
    {
      header = true,
      label = string.format(
        "Base: %s @ %s (ahead %d, behind %d)",
        tostring(current_info.base_ref),
        pr_target.short_sha(current_info.base_sha),
        current_info.ahead or 0,
        current_info.behind or 0
      ),
    },
    { header = true, label = "Mode: " .. mode_display },
  }
  if is_reconfirm and opts.drift_summary then
    table.insert(items, { header = true, label = opts.drift_summary })
  end
  if current_info.dirty then
    table.insert(items, { header = true, label = "Blocker: dirty working tree (clean first)" })
  end
  if current_info.active_operation then
    table.insert(items, {
      header = true,
      label = "Blocker: active Git " .. tostring(current_info.active_operation) .. " in progress",
    })
  end
  if current_info.has_conflicts then
    local c_list = #(current_info.predicted_conflicts or {}) > 0
        and table.concat(current_info.predicted_conflicts, ", ")
      or "conflicts detected"
    table.insert(
      items,
      { header = true, label = "Warning: conflicts predicted (" .. c_list .. ")" }
    )
  end

  table.insert(items, {
    action = "cancel",
    label = "Cancel (do not fetch, merge, or rebase)",
  })
  if snaps.merge then
    table.insert(items, {
      action = "authorize",
      mode = "merge",
      label = string.format(
        "%s merge (%s into %s)",
        is_reconfirm and "Re-authorize" or "Authorize",
        tostring(current_info.base_ref),
        tostring(current_info.branch)
      ),
    })
  end
  if snaps.rebase then
    table.insert(items, {
      action = "authorize",
      mode = "rebase",
      label = string.format(
        "%s rebase (%s onto %s)",
        is_reconfirm and "Re-authorize" or "Authorize",
        tostring(current_info.branch),
        tostring(current_info.base_ref)
      ),
    })
  end
  return items
end

---@param ws_id_or_opts? string|PidePrSyncBaseOpts
---@param maybe_opts? PidePrSyncBaseOpts
---@return table|nil, string|nil
function M.sync_base(ws_id_or_opts, maybe_opts)
  local ws_id, opts
  if type(ws_id_or_opts) == "table" then
    opts = ws_id_or_opts
    ws_id = opts.ws_id
  else
    ws_id = ws_id_or_opts
    opts = maybe_opts or {}
  end

  if
    opts.execute == true
    or opts.interactive == false
    or opts.authorized ~= nil
    or opts.confirmation ~= nil
  then
    return M.execute_sync_base(ws_id, opts)
  end

  local info = M.inspect_sync_base(ws_id, {
    base_ref = opts.base_ref,
    remote = opts.remote,
  })
  if not info.ws_id or not info.branch or not info.base_ref or not info.base_sha then
    local reason = table.concat(info.blockers or { "sync_base_unavailable" }, ", ")
    if not opts.silent then
      util.notify("Sync Base blocked: " .. reason, vim.log.levels.WARN)
    end
    return { inspection = info }, reason
  end

  local requested_mode = util.non_empty(opts.mode)
  if requested_mode and requested_mode ~= "merge" and requested_mode ~= "rebase" then
    if not opts.silent then
      util.notify("Sync Base mode must be 'merge' or 'rebase'", vim.log.levels.WARN)
    end
    return { inspection = info }, "invalid_sync_mode"
  end

  local function open_confirm_picker(current_info, picker_opts)
    picker_opts = picker_opts or {}
    local is_reconfirm = picker_opts.reconfirm == true
    local only_mode = picker_opts.only_mode or requested_mode
    local snaps = {}
    if not only_mode or only_mode == "merge" then
      snaps.merge = picker_opts.confirmation and only_mode == "merge" and picker_opts.confirmation
        or M.build_sync_base_confirmation(current_info, "merge")
    end
    if not only_mode or only_mode == "rebase" then
      snaps.rebase = picker_opts.confirmation and only_mode == "rebase" and picker_opts.confirmation
        or M.build_sync_base_confirmation(current_info, "rebase")
    end

    local function invalidate_all(reason)
      for _, snap in pairs(snaps) do
        pr_target.invalidate(snap.confirmation_id, reason)
      end
    end

    local items = build_sync_base_picker_items(current_info, snaps, {
      only_mode = only_mode,
      reconfirm = is_reconfirm,
      drift_summary = picker_opts.drift_summary,
    })

    return ui.floats.open_picker({
      title = is_reconfirm and "Re-confirm PR Sync Base (Base Changed)" or "Confirm PR Sync Base",
      footer = "j/k move · Enter confirm · Esc cancel",
      items = items,
      width = math.min(92, math.max(60, vim.o.columns - 10)),
      on_select = function(item)
        if item.action ~= "authorize" then
          invalidate_all("cancelled")
          if type(opts.on_cancel) == "function" then
            pcall(opts.on_cancel)
          end
          return
        end

        local chosen_mode = item.mode
        local chosen_snap = snaps[chosen_mode]
        for m, snap in pairs(snaps) do
          if m ~= chosen_mode then
            pr_target.invalidate(snap.confirmation_id, "other_mode_selected")
          end
        end

        local res, exec_err = M.execute_sync_base(current_info.ws_id, {
          authorized = true,
          mode = chosen_mode,
          confirmation = chosen_snap,
          base_ref = opts.base_ref,
          remote = opts.remote or current_info.remote,
          skip_fetch = is_reconfirm,
          fetch_runner = opts.fetch_runner,
          sync_runner = opts.sync_runner,
          timeout_ms = opts.timeout_ms,
        })
        notify_sync_base_result(res, opts.silent == true)
        if res.outcome == "base_drifted" and type(res.inspection) == "table" then
          local old_s = pr_target.short_sha(current_info.base_sha)
          local new_s = pr_target.short_sha(res.inspection.base_sha)
          open_confirm_picker(res.inspection, {
            reconfirm = true,
            only_mode = chosen_mode,
            confirmation = res.next_confirmation,
            drift_summary = string.format(
              "Base drifted after fetch: %s (%s -> %s)",
              tostring(res.inspection.base_ref or current_info.base_ref),
              old_s,
              new_s
            ),
          })
        end
        if type(opts.on_complete) == "function" then
          opts.on_complete(res, exec_err)
        end
      end,
      on_cancel = function()
        invalidate_all("cancelled")
        if type(opts.on_cancel) == "function" then
          pcall(opts.on_cancel)
        end
      end,
    }),
      snaps
  end

  local picker, snaps = open_confirm_picker(info)
  return { inspection = info, picker = picker, confirmations = snaps }, nil
end

return M
