--- Existing PR loading, remote-drift detection, editing, and post-edit verification.
local pr_gh = require("pide.pr.gh")
local pr_preflight = require("pide.pr.preflight")
local pr_preview = require("pide.pr.preview")
local pr_status = require("pide.pr.status")
local pr_target = require("pide.pr.target")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local UNAUTHORIZED = pr_target.UNAUTHORIZED

local LOCAL_UPDATE_FIELDS = {
  "operation",
  "project_id",
  "ws_id",
  "root",
  "remote",
  "push_url",
  "branch",
  "title",
  "body",
}

local REMOTE_DRIFT_FIELD_SET = {
  remote_title = true,
  remote_body = true,
  remote_head_sha = true,
  pr_number = true,
  pr_url = true,
  target_repo = true,
}

---@param a string|nil
---@param b string|nil
---@return boolean
local function ci_eq(a, b)
  if a == nil and b == nil then
    return true
  end
  if type(a) ~= "string" or type(b) ~= "string" then
    return false
  end
  return a:lower() == b:lower()
end

---@param ws table
---@param opts? { remote?: string, repo?: string }
---@return table|nil, string|nil
local function resolve_local_update_target(ws, opts)
  opts = type(opts) == "table" and opts or {}
  local cwd = util.normalize_path(ws.root)
  local inside = pr_preflight.run_git_raw(cwd, { "rev-parse", "--is-inside-work-tree" })
  if not inside.ok or vim.trim(inside.stdout) ~= "true" then
    return nil, "not_git_repo"
  end

  local branch_res = pr_preflight.run_git_raw(cwd, { "symbolic-ref", "--quiet", "--short", "HEAD" })
  local branch = branch_res.ok and util.non_empty(vim.trim(branch_res.stdout)) or nil
  local head_sha = pr_preflight.resolve_commit_sha(cwd, "HEAD")
  local upstream_res =
    pr_preflight.run_git_raw(cwd, { "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}" })
  local upstream = upstream_res.ok and util.non_empty(vim.trim(upstream_res.stdout)) or nil
  local remote = pr_gh.resolve_remote(cwd, branch, upstream, opts.remote)
  local push_url = pr_gh.resolve_push_url(cwd, remote)
  local remote_url = util.run_git(cwd, { "remote", "get-url", remote })
  local target_repo = util.non_empty(opts.repo) or pr_gh.parse_repo_slug(remote_url)

  return {
    project_id = util.non_empty(ws.project_id) and util.normalize_path(ws.project_id) or nil,
    ws_id = ws.id,
    root = cwd,
    remote = remote,
    push_url = push_url,
    target_repo = target_repo,
    branch = branch,
    target_ref = pr_target.full_branch_ref(branch),
    head_sha = head_sha,
  },
    nil
end

---@param ws_id? string
---@param opts? table
---@return table|nil, string|nil
function M.load_remote_pr(ws_id, opts)
  opts = type(opts) == "table" and opts or {}
  local ws, ws_err = workspace.resolve(ws_id)
  if not ws then
    return nil, ws_id ~= nil and ws_err or "no_workspace"
  end

  local local_target, t_err = resolve_local_update_target(ws, opts)
  if not local_target then
    return nil, t_err
  end

  local cached = pr_status.get_cached_status(ws.id)
  local cached_pr = (
    cached
    and cached.status == "ready"
    and cached.pr
    and (
      not local_target.branch
      or not cached.pr.head_ref
      or cached.pr.head_ref == local_target.branch
    )
  )
      and cached.pr
    or nil

  local target_repo = local_target.target_repo
    or (cached_pr and util.non_empty(cached_pr.base_repo))
    or (cached and cached.target and util.non_empty(cached.target.repo))
    or nil
  if not target_repo then
    local repo_res = pr_gh.repo_view(local_target.root)
    if repo_res.ok and repo_res.repo then
      target_repo = repo_res.repo.nameWithOwner
    end
  end

  local pr_ref = util.non_empty(opts.pr_ref)
    or (tonumber(opts.pr_number) and tostring(tonumber(opts.pr_number)))
    or (cached_pr and cached_pr.number and tostring(cached_pr.number))
    or local_target.branch
  if not pr_ref then
    return nil, "detached_head"
  end

  local view_res = pr_gh.pr_view(local_target.root, pr_ref, {
    repo = target_repo,
    timeout_ms = opts.timeout_ms,
  })
  if not view_res.ok or not view_res.pr then
    return nil, view_res.error or "failed to load remote PR"
  end

  local pr = view_res.pr
  local resolved_repo = pr.repo or target_repo
  if
    util.non_empty(target_repo)
    and util.non_empty(pr.repo)
    and not ci_eq(target_repo, pr.repo)
  then
    return nil, string.format("pr_repo_mismatch: expected %s, got %s", target_repo, pr.repo)
  end
  if
    not opts.pr_number
    and not opts.pr_ref
    and util.non_empty(local_target.branch)
    and util.non_empty(pr.head_ref)
    and pr.head_ref ~= local_target.branch
  then
    return nil,
      string.format("pr_branch_mismatch: expected %s, got %s", local_target.branch, pr.head_ref)
  end

  local_target.target_repo = resolved_repo
  local_target.base_branch = pr.base_ref
  local_target.pr_number = pr.number
  local_target.pr_url = pr.url

  local remote_snapshot = {
    pr_number = pr.number,
    pr_url = pr.url,
    target_repo = resolved_repo,
    title = pr.title or "",
    body = pr_target.normalize_body(pr.body) or "",
    head_sha = pr.head_sha,
    base_ref = pr.base_ref,
    state = pr.state,
    updated_at = pr.updated_at,
  }

  return {
    ws_id = ws.id,
    target = pr_target.build_snapshot(local_target),
    pr = pr,
    remote_snapshot = remote_snapshot,
  },
    nil
end

---@param loaded table
---@param content_opts? table
---@return PidePrConfirmation
function M.build_update_confirmation(loaded, content_opts)
  loaded = type(loaded) == "table" and loaded or {}
  content_opts = type(content_opts) == "table" and content_opts or {}
  local target = type(loaded.target) == "table" and loaded.target or {}
  local remote = type(loaded.remote_snapshot) == "table" and loaded.remote_snapshot
    or (type(loaded.pr) == "table" and loaded.pr or {})

  return pr_target.build_snapshot({
    operation = "update",
    project_id = target.project_id,
    ws_id = target.ws_id or loaded.ws_id,
    root = target.root,
    remote = target.remote,
    push_url = target.push_url,
    target_repo = target.target_repo or remote.target_repo or remote.repo,
    branch = target.branch,
    target_ref = target.target_ref,
    base_ref = target.base_ref,
    base_branch = target.base_branch or remote.base_ref,
    pr_number = remote.pr_number or remote.number or target.pr_number,
    pr_url = remote.pr_url or remote.url or target.pr_url,
    remote_title = remote.title or "",
    remote_body = pr_target.normalize_body(remote.body) or "",
    remote_head_sha = remote.head_sha,
    remote_base_ref = remote.base_ref,
    remote_state = remote.state,
    remote_updated_at = remote.updated_at,
    title = content_opts.title ~= nil and vim.trim(tostring(content_opts.title))
      or (remote.title or ""),
    body = content_opts.body ~= nil
        and (pr_target.normalize_body(tostring(content_opts.body)) or "")
      or (pr_target.normalize_body(remote.body) or ""),
    version = tonumber(content_opts.version),
    confirmation_id = util.non_empty(content_opts.confirmation_id) or util.unique_token(),
  })
end

---@param cwd string
---@param pr_ref string|integer
---@param target_repo string|nil
---@param expected_title string
---@param expected_body string
---@param timeout_ms? integer
---@return table
local function verify_updated_pr(
  cwd,
  pr_ref,
  target_repo,
  expected_title,
  expected_body,
  timeout_ms
)
  local view_res = pr_gh.pr_view(cwd, pr_ref, { repo = target_repo, timeout_ms = timeout_ms })
  local mismatches = {}
  local diff = {}
  local unverified = {}
  local warnings = {}

  if not view_res.ok or not view_res.pr then
    table.insert(unverified, "title")
    table.insert(unverified, "body")
    local msg = "updated_pr_verification_incomplete: title, body"
    if view_res.error then
      msg = msg .. " (" .. tostring(view_res.error) .. ")"
    end
    table.insert(warnings, msg)
    return {
      ok = false,
      title = nil,
      body = nil,
      pr_number = nil,
      url = nil,
      view_error = view_res.error,
      mismatches = mismatches,
      diff = diff,
      unverified_fields = unverified,
      warnings = warnings,
    }
  end

  local post_pr = view_res.pr
  local actual_title = type(post_pr.title) == "string" and vim.trim(post_pr.title) or nil
  local actual_body = pr_target.normalize_body(post_pr.body)

  if actual_title == nil then
    table.insert(unverified, "title")
  elseif actual_title ~= expected_title then
    table.insert(mismatches, { field = "title", expected = expected_title, actual = actual_title })
    diff.title = { expected = expected_title, actual = actual_title }
  end

  if actual_body == nil then
    table.insert(unverified, "body")
  elseif actual_body ~= expected_body then
    table.insert(mismatches, { field = "body", expected = expected_body, actual = actual_body })
    diff.body = { expected = expected_body, actual = actual_body }
  end

  if #mismatches > 0 then
    table.insert(
      warnings,
      "updated_pr_verification_mismatch: " .. pr_target.format_mismatches(mismatches)
    )
  end
  if #unverified > 0 then
    table.insert(warnings, "updated_pr_verification_incomplete: " .. table.concat(unverified, ", "))
  end

  return {
    ok = #mismatches == 0 and #unverified == 0,
    title = actual_title,
    body = actual_body,
    pr_number = post_pr.number,
    url = post_pr.url,
    view_error = nil,
    mismatches = mismatches,
    diff = diff,
    unverified_fields = unverified,
    warnings = warnings,
  }
end

---@class PidePrUpdateOpts
---@field ws_id? string
---@field pr_number? integer
---@field pr_ref? string
---@field repo? string
---@field remote? string
---@field title? string
---@field body? string
---@field media? string[]
---@field authorized? boolean
---@field confirmation? PidePrConfirmation
---@field execute? boolean
---@field interactive? boolean
---@field on_submit? fun(res: table, err: string|nil)
---@field on_cancel? fun()
---@field silent? boolean
---@field timeout_ms? integer

---@param ws_id? string
---@param opts? PidePrUpdateOpts
---@return table, string|nil
function M.execute_update(ws_id, opts)
  if type(opts) ~= "table" or opts.authorized ~= true then
    return { outcome = "unauthorized", error = UNAUTHORIZED, updated = false }, UNAUTHORIZED
  end

  local ws, ws_err = workspace.resolve(ws_id)
  if not ws then
    local err = ws_id ~= nil and ws_err or "no_workspace"
    return { outcome = "error", error = err, updated = false }, err
  end

  local title = util.non_empty(opts.title and vim.trim(opts.title) or nil)
  if not title then
    return { outcome = "invalid_input", error = "missing_title", updated = false }, "missing_title"
  end
  local body = pr_target.normalize_body(opts.body) or ""
  local preserved_draft = {
    operation = "update",
    ws_id = ws.id,
    pr_number = tonumber(opts.pr_number)
      or (type(opts.confirmation) == "table" and tonumber(opts.confirmation.pr_number) or nil),
    pr_url = type(opts.confirmation) == "table" and opts.confirmation.pr_url or nil,
    title = title,
    body = body,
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
      updated = false,
    }, "missing_confirmation")
  end

  local inv_reason = pr_target.check_invalidated(opts.confirmation)
  if inv_reason then
    local err = "confirmation_invalidated: " .. inv_reason
    return preserve_and_return({
      outcome = "confirmation_invalidated",
      error = err,
      requires_repreview = true,
      updated = false,
    }, err)
  end

  if opts.confirmation.operation ~= "update" then
    local err = "confirmation_mismatch: operation"
    return preserve_and_return({
      outcome = "confirmation_mismatch",
      error = err,
      mismatches = {
        { field = "operation", expected = opts.confirmation.operation, actual = "update" },
      },
      diff = {
        operation = { expected = opts.confirmation.operation, actual = "update" },
      },
      requires_repreview = true,
      updated = false,
    }, err)
  end

  local local_target, t_err = resolve_local_update_target(ws, {
    remote = util.non_empty(opts.remote) or util.non_empty(opts.confirmation.remote),
    repo = util.non_empty(opts.repo) or util.non_empty(opts.confirmation.target_repo),
  })
  if not local_target then
    return preserve_and_return({
      outcome = "preflight_failed",
      error = t_err,
      updated = false,
    }, t_err)
  end

  local local_check_snap = pr_target.build_snapshot(vim.tbl_extend("force", local_target, {
    operation = "update",
    title = title,
    body = body,
  }))
  local local_cmp =
    pr_target.compare(opts.confirmation, local_check_snap, { fields = LOCAL_UPDATE_FIELDS })
  if not local_cmp.ok then
    pr_target.invalidate(opts.confirmation.confirmation_id, "confirmation_mismatch")
    local err = "confirmation_mismatch: " .. pr_target.format_mismatches(local_cmp.mismatches)
    return preserve_and_return({
      outcome = "confirmation_mismatch",
      error = err,
      mismatches = local_cmp.mismatches,
      diff = local_cmp.diff,
      requires_repreview = true,
      updated = false,
    }, err)
  end

  local pr_number = tonumber(opts.pr_number) or tonumber(opts.confirmation.pr_number)
  local pr_ref = util.non_empty(opts.pr_ref)
    or (pr_number and tostring(pr_number))
    or util.non_empty(opts.confirmation.pr_url)
    or local_target.branch
  if not pr_ref then
    return preserve_and_return({
      outcome = "preflight_failed",
      error = "missing_pr_target",
      updated = false,
    }, "missing_pr_target")
  end

  local target_repo = util.non_empty(opts.repo)
    or util.non_empty(opts.confirmation.target_repo)
    or local_target.target_repo

  local live_view = pr_gh.pr_view(ws.root, pr_ref, {
    repo = target_repo,
    timeout_ms = opts.timeout_ms,
  })
  if not live_view.ok or not live_view.pr then
    return preserve_and_return({
      outcome = "load_failed",
      error = live_view.error or "failed to re-read remote PR",
      updated = false,
    }, live_view.error or "failed to re-read remote PR")
  end

  local live_pr = live_view.pr
  local current_snapshot = pr_target.build_snapshot({
    operation = "update",
    project_id = local_target.project_id,
    ws_id = local_target.ws_id,
    root = local_target.root,
    remote = local_target.remote,
    push_url = local_target.push_url,
    target_repo = live_pr.repo or target_repo,
    branch = local_target.branch,
    pr_number = live_pr.number,
    pr_url = live_pr.url,
    remote_title = live_pr.title or "",
    remote_body = pr_target.normalize_body(live_pr.body) or "",
    remote_head_sha = live_pr.head_sha,
    remote_base_ref = live_pr.base_ref,
    remote_state = live_pr.state,
    remote_updated_at = live_pr.updated_at,
    title = title,
    body = body,
  })

  local cmp =
    pr_target.compare(opts.confirmation, current_snapshot, { fields = pr_target.UPDATE_FIELDS })
  if not cmp.ok then
    local drifted_fields = {}
    for _, m in ipairs(cmp.mismatches) do
      if REMOTE_DRIFT_FIELD_SET[m.field] then
        table.insert(drifted_fields, m.field)
      end
    end
    local is_remote_drift = #drifted_fields > 0
    local reason_kind = is_remote_drift and "remote_drift" or "confirmation_mismatch"
    pr_target.invalidate(opts.confirmation.confirmation_id, reason_kind)
    local err = (is_remote_drift and "remote_pr_drift: " or "confirmation_mismatch: ")
      .. pr_target.format_mismatches(cmp.mismatches)
    return preserve_and_return({
      outcome = reason_kind,
      error = err,
      mismatches = cmp.mismatches,
      diff = cmp.diff,
      drifted_fields = is_remote_drift and drifted_fields or nil,
      latest_remote = is_remote_drift and live_pr or nil,
      requires_reconfirm = true,
      requires_repreview = not is_remote_drift or nil,
      updated = false,
    }, err)
  end

  pr_target.invalidate(opts.confirmation.confirmation_id, "consumed")
  local edit_target = live_pr.number or pr_ref
  local edit_repo = live_pr.repo or target_repo
  local edit_res = pr_gh.pr_edit(ws.root, edit_target, {
    repo = edit_repo,
    title = title,
    body = body,
    timeout_ms = opts.timeout_ms,
  })
  if not edit_res.ok then
    local outcome = edit_res.unknown_outcome and "update_unknown" or "update_failed"
    return preserve_and_return({
      outcome = outcome,
      error = edit_res.error,
      requires_repreview = edit_res.unknown_outcome or nil,
      updated = false,
    }, edit_res.error)
  end

  local verification =
    verify_updated_pr(ws.root, edit_target, edit_repo, title, body, opts.timeout_ms)
  return {
    outcome = "updated",
    pr_number = verification.pr_number or live_pr.number,
    url = verification.url or live_pr.url or edit_res.url,
    title = title,
    body = body,
    updated = true,
    verified = verification.ok,
    verification = verification,
    warnings = #verification.warnings > 0 and verification.warnings or nil,
  },
    nil
end

---@param ws_id_or_opts? string|PidePrUpdateOpts
---@param maybe_opts? PidePrUpdateOpts
---@return table|nil, string|nil
function M.update(ws_id_or_opts, maybe_opts)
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
    return M.execute_update(ws_id, opts)
  end

  local loaded, load_err = M.load_remote_pr(ws_id, {
    pr_number = opts.pr_number,
    pr_ref = opts.pr_ref,
    repo = opts.repo,
    remote = opts.remote,
    timeout_ms = opts.timeout_ms,
  })
  if not loaded then
    if not opts.silent then
      util.notify("PR update failed: " .. tostring(load_err), vim.log.levels.WARN)
    end
    return nil, load_err
  end

  local preview = pr_preview.open({
    operation = "update",
    target = loaded.target,
    pr_number = loaded.pr.number,
    pr_url = loaded.pr.url,
    remote_snapshot = loaded.remote_snapshot,
    title = loaded.remote_snapshot.title,
    body = loaded.remote_snapshot.body,
    on_cancel = opts.on_cancel,
    silent = opts.silent == true,
    on_submit = function(payload)
      local res, submit_err = M.execute_update(loaded.ws_id, {
        title = payload.title,
        body = payload.body,
        media = payload.media,
        authorized = payload.authorized,
        confirmation = payload.confirmation,
        pr_number = loaded.pr.number,
        repo = loaded.target.target_repo,
        remote = opts.remote,
        timeout_ms = opts.timeout_ms,
      })
      if not opts.silent then
        if res.outcome == "updated" then
          local ref_label = res.url or ("#" .. tostring(res.pr_number or loaded.pr.number or "?"))
          if res.verified == false then
            util.notify(
              "PR updated with verification warning: "
                .. ref_label
                .. " ("
                .. table.concat(res.warnings or {}, "; ")
                .. ")",
              vim.log.levels.WARN
            )
          else
            util.notify("PR updated: " .. ref_label, vim.log.levels.INFO)
          end
        elseif res.outcome == "remote_drift" then
          util.notify(
            "Remote PR changed while editing; your draft was preserved for comparison",
            vim.log.levels.WARN
          )
        else
          util.notify("PR update failed: " .. tostring(res.error), vim.log.levels.WARN)
        end
      end
      if type(opts.on_submit) == "function" then
        opts.on_submit(res, submit_err)
      end
      return res, submit_err
    end,
  })

  return { loaded = loaded, preview = preview }, nil
end

return M
