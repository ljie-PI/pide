--- Public PR orchestration facade (rank 50 closed domain; L4 entry points call only this module).
local pr_body = require("pide.pr.body")
local pr_comments = require("pide.pr.comments")
local pr_delivery = require("pide.pr.delivery")
local pr_gh = require("pide.pr.gh")
local pr_investigate = require("pide.pr.investigate")
local pr_panel = require("pide.pr.panel")
local pr_preflight = require("pide.pr.preflight")
local pr_preview = require("pide.pr.preview")
local pr_status = require("pide.pr.status")
local pr_sync_base = require("pide.pr.sync_base")
local pr_target = require("pide.pr.target")
local pr_update = require("pide.pr.update")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local UNAUTHORIZED = pr_target.UNAUTHORIZED
local settings = nil

---@param opts? table
---@return table
function M.setup(opts)
  settings = type(opts) == "table" and vim.deepcopy(opts) or {}
  pr_status.setup(settings)
  return vim.deepcopy(settings)
end

function M.reset()
  settings = nil
  pr_panel.reset()
  pr_delivery.reset()
  pr_sync_base.reset()
  pr_investigate.reset()
  pr_comments.reset()
  pr_status.reset()
  pr_preview.reset()
  pr_target.reset()
  pr_gh.reset()
end

---@param fn (fun(args: string[], opts: PideGhRunOpts): table)|nil
function M.set_gh_runner(fn)
  pr_gh.set_runner(fn)
end

---@param fn PideGhAsyncRunner|nil
function M.set_async_gh_runner(fn)
  pr_gh.set_async_runner(fn)
end

---@param ws_id? string
---@param opts? table
---@return table
function M.refresh_status(ws_id, opts)
  return pr_status.refresh_status(ws_id, opts)
end

---@param ws_id? string
---@return table|nil, string|nil
function M.get_cached_status(ws_id)
  return pr_status.get_cached_status(ws_id)
end

---@param ws_id? string
---@return string
function M.format_tabline_badge(ws_id)
  return pr_status.format_tabline_badge(ws_id)
end

---@param fn fun(ev: table)
---@return fun() unsubscribe
function M.on_event(fn)
  return pr_status.on_event(fn)
end

---@param ws_id? string
---@param opts? table
---@return boolean, string|nil
function M.start_watch(ws_id, opts)
  return pr_status.start_watch(ws_id, opts)
end

---@param ws_id? string
---@return boolean, string|nil
function M.stop_watch(ws_id)
  return pr_status.stop_watch(ws_id)
end

---@param ws_id? string
---@return boolean
function M.is_watching(ws_id)
  return pr_status.is_watching(ws_id)
end

---@param ws_id? string
---@param opts? { refresh?: boolean }
---@return table|nil, string|nil
function M.open_status_panel(ws_id, opts)
  return pr_panel.open(ws_id, opts)
end

---@param tabpage? integer
---@param opts? { restore_focus?: boolean }
---@return boolean
function M.close_status_panel(tabpage, opts)
  return pr_panel.close(tabpage, opts)
end

---@param ws_id? string
---@param opts? { refresh?: boolean }
---@return table|nil
function M.toggle_status_panel(ws_id, opts)
  return pr_panel.toggle(ws_id, opts)
end

---@param tabpage? integer
---@return table|nil
function M.current_status_panel(tabpage)
  return pr_panel.current(tabpage)
end

---@param spec table
function M.register_panel_action(spec)
  pr_panel.register_action(spec)
end

---@param ws_id? string
---@param opts? table
---@return table|nil, string|nil
function M.fetch_review_comments(ws_id, opts)
  return pr_comments.fetch_review_comments(ws_id, opts)
end

---@param ws_id? string
---@param opts? table
---@return table|nil, string|nil
function M.import_review_comments(ws_id, opts)
  return pr_comments.import_review_comments(ws_id, opts)
end

---@param ws_id? string
---@return table|nil
function M.get_cached_review_comments(ws_id)
  return pr_comments.get_cached_review_comments(ws_id)
end

---@param ws_id? string
---@param opts? table
---@return table|nil, string|nil
function M.investigate_ci(ws_id, opts)
  return pr_investigate.investigate_ci(ws_id, opts)
end

---@param fn (fun(args: string[], opts: PideGitPushOpts): table)|nil
function M.set_push_runner(fn)
  pr_gh.set_push_runner(fn)
end

---@param fn (fun(args: string[], opts: PideGitRemoteHeadOpts): table)|nil
function M.set_remote_head_runner(fn)
  pr_gh.set_remote_head_runner(fn)
end

---@param fn (fun(args: string[], opts: PideGitFetchOpts): table)|nil
function M.set_fetch_runner(fn)
  pr_gh.set_fetch_runner(fn)
end

---@param fn (fun(args: string[], opts: PideGitDeleteBranchOpts): table)|nil
function M.set_delete_branch_runner(fn)
  pr_gh.set_delete_branch_runner(fn)
end

---@param fn (fun(args: string[], opts: table): table)|nil
function M.set_sync_runner(fn)
  pr_sync_base.set_sync_runner(fn)
end

---@param ws_id? string
---@param opts? table
---@return table
function M.inspect_mark_ready(ws_id, opts)
  return pr_preflight.inspect_mark_ready(ws_id, opts)
end

---@param info table
---@param opts? table
---@return PidePrConfirmation
function M.build_mark_ready_confirmation(info, opts)
  return pr_delivery.build_mark_ready_confirmation(info, opts)
end

---@param ws_id_or_opts? string|table
---@param maybe_opts? table
---@return table|nil, string|nil
function M.mark_ready(ws_id_or_opts, maybe_opts)
  return pr_delivery.mark_ready(ws_id_or_opts, maybe_opts)
end

---@param ws_id? string
---@param opts? table
---@return table, string|nil
function M.execute_mark_ready(ws_id, opts)
  return pr_delivery.execute_mark_ready(ws_id, opts)
end

---@param ws_id? string
---@param opts? table
---@return table
function M.inspect_merge(ws_id, opts)
  return pr_preflight.inspect_merge(ws_id, opts)
end

---@param info table
---@param method "squash"|"merge"|"rebase"
---@param opts? table
---@return PidePrConfirmation
function M.build_merge_confirmation(info, method, opts)
  return pr_delivery.build_merge_confirmation(info, method, opts)
end

---@param ws_id_or_opts? string|table
---@param maybe_opts? table
---@return table|nil, string|nil
function M.merge(ws_id_or_opts, maybe_opts)
  return pr_delivery.merge(ws_id_or_opts, maybe_opts)
end

---@param ws_id? string
---@param opts? table
---@return table, string|nil
function M.execute_merge(ws_id, opts)
  return pr_delivery.execute_merge(ws_id, opts)
end

---@param ws_id? string
---@param opts? table
---@return table
function M.inspect_reopen(ws_id, opts)
  return pr_preflight.inspect_reopen(ws_id, opts)
end

---@param info table
---@param opts? table
---@return PidePrConfirmation
function M.build_reopen_confirmation(info, opts)
  return pr_delivery.build_reopen_confirmation(info, opts)
end

---@param ws_id_or_opts? string|table
---@param maybe_opts? table
---@return table|nil, string|nil
function M.reopen(ws_id_or_opts, maybe_opts)
  return pr_delivery.reopen(ws_id_or_opts, maybe_opts)
end

---@param ws_id? string
---@param opts? table
---@return table, string|nil
function M.execute_reopen(ws_id, opts)
  return pr_delivery.execute_reopen(ws_id, opts)
end

---@param ws_id? string
---@param opts? table
---@return table
function M.inspect_delete_remote_branch(ws_id, opts)
  return pr_preflight.inspect_delete_remote_branch(ws_id, opts)
end

---@param info table
---@param opts? table
---@return PidePrConfirmation
function M.build_delete_remote_branch_confirmation(info, opts)
  return pr_delivery.build_delete_remote_branch_confirmation(info, opts)
end

---@param ws_id_or_opts? string|table
---@param maybe_opts? table
---@return table|nil, string|nil
function M.delete_remote_branch(ws_id_or_opts, maybe_opts)
  return pr_delivery.delete_remote_branch(ws_id_or_opts, maybe_opts)
end

---@param ws_id? string
---@param opts? table
---@return table, string|nil
function M.execute_delete_remote_branch(ws_id, opts)
  return pr_delivery.execute_delete_remote_branch(ws_id, opts)
end

---@param kind? "create"|"update"
---@return table|nil
function M.current_preview(kind)
  return pr_preview.current(kind)
end

---@param ws_id? string
---@param opts? { base_ref?: string, remote?: string }
---@return table
function M.inspect_sync_base(ws_id, opts)
  return pr_sync_base.inspect_sync_base(ws_id, opts)
end

---@param info table
---@param mode "merge"|"rebase"
---@return PidePrConfirmation
function M.build_sync_base_confirmation(info, mode)
  return pr_sync_base.build_sync_base_confirmation(info, mode)
end

---@param ws_id_or_opts? string|PidePrSyncBaseOpts
---@param maybe_opts? PidePrSyncBaseOpts
---@return table|nil, string|nil
function M.sync_base(ws_id_or_opts, maybe_opts)
  return pr_sync_base.sync_base(ws_id_or_opts, maybe_opts)
end

---@param ws_id? string
---@param opts? PidePrSyncBaseOpts
---@return table, string|nil
function M.execute_sync_base(ws_id, opts)
  return pr_sync_base.execute_sync_base(ws_id, opts)
end

---@param ws_id? string
---@param opts? table
---@return table|nil, string|nil
function M.load_remote_pr(ws_id, opts)
  return pr_update.load_remote_pr(ws_id, opts)
end

---@param loaded table
---@param content_opts? table
---@return PidePrConfirmation
function M.build_update_confirmation(loaded, content_opts)
  return pr_update.build_update_confirmation(loaded, content_opts)
end

---@param ws_id_or_opts? string|PidePrUpdateOpts
---@param maybe_opts? PidePrUpdateOpts
---@return table|nil, string|nil
function M.update(ws_id_or_opts, maybe_opts)
  return pr_update.update(ws_id_or_opts, maybe_opts)
end

---@param ws_id? string
---@param opts? PidePrUpdateOpts
---@return table, string|nil
function M.execute_update(ws_id, opts)
  return pr_update.execute_update(ws_id, opts)
end

---@return boolean
function M.save_active_editor()
  return pr_preview.save_active_editor()
end

---@param ws_id? string
---@param opts? PidePrPreflightOpts
---@return PidePrPreflightResult
function M.preflight(ws_id, opts)
  return pr_preflight.run(ws_id, opts)
end

---@class PidePrBuildConfirmationOpts
---@field title? string
---@field body? string
---@field draft? boolean
---@field version? integer
---@field confirmation_id? string

---@param pf table|nil
---@param content_opts? PidePrBuildConfirmationOpts
---@return PidePrConfirmation
function M.build_confirmation(pf, content_opts)
  return pr_preflight.build_confirmation(pf, content_opts)
end

---@param ws_id? string
---@param opts? PidePrComposeOpts
---@return PidePrComposeResult|nil, string|nil
function M.compose(ws_id, opts)
  return pr_body.compose(ws_id, opts)
end

---@class PidePrSubmitOpts
---@field title? string
---@field body? string
---@field draft? boolean
---@field media? string[]
---@field authorized? boolean
---@field confirmation? PidePrConfirmation
---@field base_ref? string
---@field base_branch? string
---@field branch? string
---@field remote? string
---@field preflight? PidePrPreflightResult
---@field push_runner? fun(args: string[], opts: PideGitPushOpts): table
---@field remote_head_runner? fun(args: string[], opts: PideGitRemoteHeadOpts): table

---@class PidePrPreservedDraft
---@field ws_id? string
---@field title string
---@field body string
---@field draft boolean
---@field media? string[]

---@class PidePrSubmitResult
---@field outcome? string
---@field url? string
---@field draft? boolean
---@field pushed? boolean
---@field side_effect_notice? string
---@field compare_url? string
---@field blockers? string[]
---@field mismatches? PidePrMismatch[]
---@field diff? table<string, { expected: any, actual: any }>
---@field requires_repreview? boolean
---@field preserved_draft? PidePrPreservedDraft
---@field existing_pr? table
---@field existing_pr_checked? boolean
---@field lookup_error? string
---@field verified? boolean
---@field verification? table
---@field warnings? string[]
---@field error? string

---@param root string
---@param remote string
---@param base string|nil
---@param branch string|nil
---@param repo? PideGhRepoInfo
---@return string|nil
local function compare_url_for(root, remote, base, branch, repo)
  return pr_gh.build_compare_url(root, {
    remote = remote,
    base = base,
    branch = branch,
    repo = repo,
  })
end

---@param pushed boolean
---@param snapshot PidePrConfirmation
---@return string|nil
local function pushed_side_effect_notice(pushed, snapshot)
  if not pushed then
    return nil
  end
  local target = snapshot.push_url or snapshot.remote or "remote"
  local ref = snapshot.target_ref
    or (snapshot.branch and ("refs/heads/" .. snapshot.branch))
    or "HEAD"
  local sha = snapshot.head_sha and snapshot.head_sha:sub(1, 7) or "HEAD"
  return string.format(
    "Commit %s was already pushed to %s (%s); "
      .. "remote state has changed even though PR creation did not complete.",
    sha,
    target,
    ref
  )
end

---@param target_list PidePrMismatch[]
---@param target_diff table<string, { expected: any, actual: any }>
---@param extra PidePrMismatch[]|nil
local function append_mismatches(target_list, target_diff, extra)
  for _, item in ipairs(extra or {}) do
    if not target_diff[item.field] then
      table.insert(target_list, item)
      target_diff[item.field] = { expected = item.expected, actual = item.actual }
    end
  end
end

---@param pr_record table|nil
---@param snapshot PidePrConfirmation
---@return { ok: boolean, mismatches: PidePrMismatch[], diff: table, unverified_fields: string[] }
local function verify_pr_record(pr_record, snapshot)
  local mismatches = {}
  local diff = {}
  local unverified = {}

  if type(pr_record) ~= "table" then
    return {
      ok = false,
      mismatches = {},
      diff = {},
      unverified_fields = { "target_repo", "branch", "base_branch", "head_sha" },
    }
  end

  if util.non_empty(pr_record.repo) then
    if util.non_empty(snapshot.target_repo) and pr_record.repo ~= snapshot.target_repo then
      append_mismatches(mismatches, diff, {
        { field = "target_repo", expected = snapshot.target_repo, actual = pr_record.repo },
      })
    end
  elseif util.non_empty(snapshot.target_repo) then
    table.insert(unverified, "target_repo")
  end

  if util.non_empty(pr_record.head_ref) then
    if util.non_empty(snapshot.branch) and pr_record.head_ref ~= snapshot.branch then
      append_mismatches(mismatches, diff, {
        { field = "branch", expected = snapshot.branch, actual = pr_record.head_ref },
      })
    end
  else
    table.insert(unverified, "branch")
  end

  if util.non_empty(pr_record.base_ref) then
    if util.non_empty(snapshot.base_branch) and pr_record.base_ref ~= snapshot.base_branch then
      append_mismatches(mismatches, diff, {
        { field = "base_branch", expected = snapshot.base_branch, actual = pr_record.base_ref },
      })
    end
  else
    table.insert(unverified, "base_branch")
  end

  if util.non_empty(pr_record.head_sha) then
    if
      util.non_empty(snapshot.head_sha)
      and pr_record.head_sha:lower() ~= snapshot.head_sha:lower()
    then
      append_mismatches(mismatches, diff, {
        { field = "head_sha", expected = snapshot.head_sha, actual = pr_record.head_sha },
      })
    end
  else
    table.insert(unverified, "head_sha")
  end

  return {
    ok = #mismatches == 0,
    mismatches = mismatches,
    diff = diff,
    unverified_fields = unverified,
  }
end

---@param cwd string
---@param url string|nil
---@param snapshot PidePrConfirmation
---@param remote_head table
---@return table
local function verify_created_pr(cwd, url, snapshot, remote_head)
  local parsed = pr_gh.parse_pr_url(url)
  local non_atomic_fields = { "head_sha" }
  local warnings = {}
  local view_res = url and pr_gh.pr_view(cwd, url, { repo = snapshot.target_repo })
    or { ok = false, pr = nil, error = "missing_pr_url" }

  local record = view_res.ok and view_res.pr or nil
  if not record and parsed then
    record = {
      url = url,
      repo = parsed.repo,
      number = parsed.number,
    }
  end

  local check = verify_pr_record(record, snapshot)
  if remote_head and remote_head.skipped then
    table.insert(check.unverified_fields, "remote_head_sha")
  end

  if #check.mismatches > 0 then
    table.insert(
      warnings,
      "created_pr_verification_mismatch: " .. pr_target.format_mismatches(check.mismatches)
    )
  end
  if #check.unverified_fields > 0 then
    local msg = "created_pr_verification_incomplete: "
      .. table.concat(check.unverified_fields, ", ")
    if not view_res.ok and view_res.error then
      msg = msg .. " (" .. tostring(view_res.error) .. ")"
    end
    table.insert(warnings, msg)
  end

  local note = "gh pr create binds by branch name rather than commit SHA atomically"
  if #check.unverified_fields > 0 then
    note = note
      .. "; unverified post-create fields: "
      .. table.concat(check.unverified_fields, ", ")
  else
    note = note .. "; head_sha verified post-create via gh pr view"
  end

  return {
    ok = check.ok and #check.unverified_fields == 0,
    repo = record and record.repo or nil,
    branch = record and record.head_ref or nil,
    base_branch = record and record.base_ref or nil,
    head_sha = record and record.head_sha or nil,
    number = record and record.number or nil,
    view_error = not view_res.ok and view_res.error or nil,
    mismatches = check.mismatches,
    diff = check.diff,
    unverified_fields = check.unverified_fields,
    non_atomic_fields = non_atomic_fields,
    note = note,
    warnings = warnings,
  }
end

---@param prs table[]
---@param snapshot PidePrConfirmation
---@return table|nil
local function select_existing_pr(prs, snapshot)
  local first_branch_match = nil
  for _, item in ipairs(prs or {}) do
    local same_head = not util.non_empty(item.head_ref) or item.head_ref == snapshot.branch
    local same_base = not util.non_empty(item.base_ref) or item.base_ref == snapshot.base_branch
    if same_head and same_base then
      local check = verify_pr_record(item, snapshot)
      local annotated = vim.deepcopy(item)
      annotated.verified = check.ok and #check.unverified_fields == 0
      annotated.mismatches = check.mismatches
      annotated.diff = check.diff
      annotated.unverified_fields = check.unverified_fields
      if
        util.non_empty(item.head_sha)
        and util.non_empty(snapshot.head_sha)
        and item.head_sha:lower() == snapshot.head_sha:lower()
      then
        return annotated
      end
      if not first_branch_match then
        first_branch_match = annotated
      end
    end
  end
  return first_branch_match
end

---@param ws_id? string
---@param opts? PidePrSubmitOpts
---@return PidePrSubmitResult, string|nil
function M.submit(ws_id, opts)
  if type(opts) ~= "table" or opts.authorized ~= true then
    return { outcome = "unauthorized", error = UNAUTHORIZED, pushed = false }, UNAUTHORIZED
  end

  local ws, ws_err = workspace.resolve(ws_id)
  if not ws then
    local err = ws_id ~= nil and ws_err or "no_workspace"
    return { error = err, pushed = false }, err
  end

  local title = util.non_empty(opts.title and vim.trim(opts.title) or nil)
  if not title then
    return { error = "missing_title", draft = opts.draft == true, pushed = false }, "missing_title"
  end
  local body = type(opts.body) == "string" and vim.trim(opts.body) or ""
  local draft = opts.draft == true
  local preserved_draft = {
    ws_id = ws.id,
    title = title,
    body = body,
    draft = draft,
    media = type(opts.media) == "table" and vim.list_slice(opts.media) or nil,
  }

  local function preserve_and_return(res, err)
    res.preserved_draft = vim.deepcopy(preserved_draft)
    return res, err
  end

  if type(opts.confirmation) ~= "table" then
    return preserve_and_return({
      outcome = "confirmation_missing",
      error = "missing_confirmation",
      requires_repreview = true,
      draft = draft,
      pushed = false,
    }, "missing_confirmation")
  end

  local inv_reason = pr_target.check_invalidated(opts.confirmation)
  if inv_reason then
    local err = "confirmation_invalidated: " .. inv_reason
    return preserve_and_return({
      outcome = "confirmation_invalidated",
      error = err,
      requires_repreview = true,
      draft = draft,
      pushed = false,
    }, err)
  end

  -- Always run a fresh preflight; caller-supplied opts.preflight never bypasses live checks.
  local pf = pr_preflight.run(ws.id, {
    base_ref = util.non_empty(opts.base_ref),
    remote = util.non_empty(opts.remote),
  })
  local current_snapshot = pr_preflight.build_confirmation(pf, {
    operation = "create",
    title = title,
    body = body,
    draft = draft,
  })
  local compare_url = compare_url_for(
    ws.root,
    current_snapshot.remote or "origin",
    current_snapshot.base_branch,
    current_snapshot.branch,
    pf.repo
  )

  local cmp =
    pr_target.compare(opts.confirmation, current_snapshot, { fields = pr_target.CREATE_FIELDS })
  local mismatches = {}
  local diff = {}
  if not cmp.ok then
    append_mismatches(mismatches, diff, cmp.mismatches)
  end

  if type(opts.preflight) == "table" then
    local stale_pf_snap = pr_preflight.extract_target_snapshot(opts.preflight)
    local pf_cmp = pr_target.compare(stale_pf_snap, current_snapshot, {
      include_content = false,
      only_present = true,
    })
    if not pf_cmp.ok then
      append_mismatches(mismatches, diff, pf_cmp.mismatches)
    end
  end

  if util.non_empty(opts.branch) and opts.branch ~= pf.branch then
    append_mismatches(mismatches, diff, {
      { field = "branch", expected = opts.branch, actual = pf.branch },
    })
  end
  if util.non_empty(opts.base_branch) and opts.base_branch ~= pf.base_branch then
    append_mismatches(mismatches, diff, {
      { field = "base_branch", expected = opts.base_branch, actual = pf.base_branch },
    })
  end

  if not pf.ok or #mismatches > 0 then
    local parts = {}
    if not pf.ok then
      table.insert(parts, table.concat(pf.blockers or { "preflight_failed" }, ", "))
    end
    if #mismatches > 0 then
      table.insert(parts, "confirmation_mismatch: " .. pr_target.format_mismatches(mismatches))
    end
    local reason = table.concat(parts, "; ")
    return preserve_and_return({
      outcome = #mismatches > 0 and "confirmation_mismatch" or "preflight_failed",
      error = reason,
      blockers = not pf.ok and pf.blockers or nil,
      mismatches = #mismatches > 0 and mismatches or nil,
      diff = #mismatches > 0 and diff or nil,
      requires_repreview = true,
      compare_url = compare_url,
      draft = draft,
      pushed = false,
    }, reason)
  end

  if not current_snapshot.branch or not current_snapshot.target_ref then
    return preserve_and_return(
      { outcome = "preflight_failed", error = "missing_branch", draft = draft, pushed = false },
      "missing_branch"
    )
  end
  if not current_snapshot.base_branch then
    return preserve_and_return(
      { outcome = "preflight_failed", error = "missing_base_ref", draft = draft, pushed = false },
      "missing_base_ref"
    )
  end
  if not current_snapshot.head_sha then
    return preserve_and_return(
      { outcome = "preflight_failed", error = "missing_head_sha", draft = draft, pushed = false },
      "missing_head_sha"
    )
  end

  local pushed = false
  local needs_push = pf.unpushed == true or pf.upstream == nil
  local push_was_mocked = false
  if needs_push then
    push_was_mocked = type(opts.push_runner) == "function" or pr_gh.has_custom_push_runner()
    local push_res = pr_gh.git_push(ws.root, {
      remote = current_snapshot.remote,
      push_url = current_snapshot.push_url,
      branch = current_snapshot.branch,
      head_sha = current_snapshot.head_sha,
      target_ref = current_snapshot.target_ref,
      push_runner = opts.push_runner,
    })
    if not push_res.ok then
      return preserve_and_return({
        outcome = "push_failed",
        error = push_res.error,
        compare_url = compare_url,
        draft = draft,
        pushed = false,
      }, push_res.error)
    end
    pushed = true
    workspace.refresh_status_async(ws.id)
  end

  local remote_head = pr_gh.query_remote_head(ws.root, {
    remote = current_snapshot.remote,
    push_url = current_snapshot.push_url,
    branch = current_snapshot.branch,
    target_ref = current_snapshot.target_ref,
    remote_head_runner = opts.remote_head_runner,
    push_was_mocked = push_was_mocked,
  })
  if not remote_head.ok then
    local err = "remote_head_check_failed: " .. tostring(remote_head.error)
    return preserve_and_return({
      outcome = "create_failed",
      error = err,
      pushed = pushed,
      side_effect_notice = pushed_side_effect_notice(pushed, current_snapshot),
      requires_repreview = true,
      compare_url = compare_url,
      draft = draft,
    }, err)
  end
  if
    not remote_head.skipped
    and (not remote_head.verified or remote_head.sha:lower() ~= current_snapshot.head_sha:lower())
  then
    local err = string.format(
      "remote_head_mismatch: expected %s, got %s",
      current_snapshot.head_sha,
      tostring(remote_head.sha)
    )
    return preserve_and_return({
      outcome = "create_failed",
      error = err,
      pushed = pushed,
      side_effect_notice = pushed_side_effect_notice(pushed, current_snapshot),
      mismatches = {
        {
          field = "remote_head_sha",
          expected = current_snapshot.head_sha,
          actual = remote_head.sha,
        },
      },
      diff = {
        remote_head_sha = {
          expected = current_snapshot.head_sha,
          actual = remote_head.sha,
        },
      },
      requires_repreview = true,
      compare_url = compare_url,
      draft = draft,
    }, err)
  end

  local create_res = pr_gh.pr_create(ws.root, {
    repo = current_snapshot.target_repo,
    base = current_snapshot.base_branch,
    head = current_snapshot.branch,
    title = title,
    body = body,
    draft = draft,
  })
  if create_res.ok then
    local verification = verify_created_pr(ws.root, create_res.url, current_snapshot, remote_head)
    return {
      outcome = "created",
      url = create_res.url,
      draft = draft,
      pushed = pushed,
      verified = verification.ok,
      verification = verification,
      warnings = #verification.warnings > 0 and verification.warnings or nil,
    },
      nil
  end

  if create_res.unknown_outcome then
    local list_res = pr_gh.pr_list(ws.root, {
      repo = current_snapshot.target_repo,
      head = current_snapshot.branch,
      base = current_snapshot.base_branch,
      state = "all",
    })
    local existing_pr = list_res.ok and select_existing_pr(list_res.prs, current_snapshot) or nil
    return preserve_and_return({
      outcome = "create_unknown",
      error = create_res.error,
      pushed = pushed,
      side_effect_notice = pushed_side_effect_notice(pushed, current_snapshot),
      requires_repreview = true,
      existing_pr = existing_pr,
      existing_pr_checked = list_res.ok,
      lookup_error = not list_res.ok and list_res.error or nil,
      url = existing_pr and existing_pr.url or nil,
      compare_url = compare_url,
      draft = draft,
    }, create_res.error)
  end

  return preserve_and_return({
    outcome = "create_failed",
    compare_url = compare_url,
    error = create_res.error,
    draft = draft,
    pushed = pushed,
    requires_repreview = pushed or nil,
    side_effect_notice = pushed_side_effect_notice(pushed, current_snapshot),
  }, create_res.error)
end

---@class PidePrCreateOpts
---@field ws_id? string
---@field base_ref? string
---@field remote? string
---@field draft? boolean
---@field media? string[]
---@field extra_evidence? string|string[]
---@field ephemeral_runner? fun(opts: table): table
---@field push_runner? fun(args: string[], opts: PideGitPushOpts): table
---@field remote_head_runner? fun(args: string[], opts: PideGitRemoteHeadOpts): table
---@field on_submit? fun(res: PidePrSubmitResult, err: string|nil)
---@field on_cancel? fun()
---@field silent? boolean

---@param ws_id_or_opts? string|PidePrCreateOpts
---@param maybe_opts? PidePrCreateOpts
---@return table|nil, string|nil
function M.create(ws_id_or_opts, maybe_opts)
  local ws_id, opts
  if type(ws_id_or_opts) == "table" then
    opts = ws_id_or_opts
    ws_id = opts.ws_id
  else
    ws_id = ws_id_or_opts
    opts = maybe_opts or {}
  end

  local ws, ws_err = workspace.resolve(ws_id)
  if not ws then
    if not opts.silent then
      util.notify("PR create failed: " .. tostring(ws_err), vim.log.levels.WARN)
    end
    return nil, ws_err
  end

  local pf = M.preflight(ws.id, { base_ref = opts.base_ref, remote = opts.remote })
  if not pf.ok then
    local reason = table.concat(pf.blockers, ", ")
    if not opts.silent then
      util.notify("PR preflight blocked: " .. reason, vim.log.levels.WARN)
    end
    return { preflight = pf }, reason
  end

  local draft, err = M.compose(ws.id, {
    base_ref = pf.base_ref,
    head_ref = pf.head_ref,
    media = opts.media,
    extra_evidence = opts.extra_evidence,
    ephemeral_runner = opts.ephemeral_runner,
  })
  if not draft then
    if not opts.silent then
      util.notify("PR compose failed: " .. tostring(err), vim.log.levels.WARN)
    end
    return { preflight = pf }, err
  end

  local preview = pr_preview.open({
    operation = "create",
    target = pf.target,
    title = draft.title,
    body = draft.body,
    media = draft.media,
    draft = opts.draft == true,
    unpushed = pf.unpushed == true or pf.upstream == nil,
    on_cancel = opts.on_cancel,
    silent = opts.silent == true,
    on_submit = function(payload)
      local res, submit_err = M.submit(ws.id, {
        title = payload.title,
        body = payload.body,
        draft = payload.draft,
        media = payload.media,
        authorized = payload.authorized,
        confirmation = payload.confirmation,
        preflight = pf,
        remote = opts.remote,
        base_ref = opts.base_ref,
        push_runner = opts.push_runner,
        remote_head_runner = opts.remote_head_runner,
      })
      if not opts.silent then
        if res.outcome == "created" and res.url then
          if res.verified == false then
            util.notify(
              "PR created with verification warning: "
                .. res.url
                .. " ("
                .. table.concat(res.warnings or {}, "; ")
                .. ")",
              vim.log.levels.WARN
            )
          else
            util.notify("PR created: " .. res.url, vim.log.levels.INFO)
          end
        elseif res.outcome == "create_unknown" then
          local msg = "PR create outcome unknown (" .. tostring(res.error) .. ")"
          if res.existing_pr and res.existing_pr.url then
            msg = msg .. " · Existing PR found: " .. res.existing_pr.url
          end
          if res.side_effect_notice then
            msg = msg .. " · " .. res.side_effect_notice
          end
          util.notify(msg, vim.log.levels.WARN)
        elseif res.side_effect_notice then
          local msg = "PR create failed ("
            .. tostring(res.error)
            .. ") · "
            .. res.side_effect_notice
          if res.compare_url then
            msg = msg .. " · Compare URL: " .. res.compare_url
          end
          util.notify(msg, vim.log.levels.WARN)
        elseif res.compare_url then
          util.notify(
            "PR submit failed (" .. tostring(res.error) .. ") · Compare URL: " .. res.compare_url,
            vim.log.levels.WARN
          )
        else
          util.notify("PR submit failed: " .. tostring(res.error), vim.log.levels.WARN)
        end
      end
      if type(opts.on_submit) == "function" then
        opts.on_submit(res, submit_err)
      end
      return res, submit_err
    end,
  })

  return { preflight = pf, draft = draft, preview = preview }, nil
end

return M
