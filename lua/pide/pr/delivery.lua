--- Authorized PR delivery write operations: mark_ready, merge, reopen, and delete_remote_branch.
local pr_gh = require("pide.pr.gh")
local pr_preflight = require("pide.pr.preflight")
local pr_status = require("pide.pr.status")
local pr_target = require("pide.pr.target")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local UNAUTHORIZED = pr_target.UNAUTHORIZED

local VALID_MERGE_METHODS = {
  squash = true,
  merge = true,
  rebase = true,
}

local MERGE_METHOD_ORDER = { "squash", "merge", "rebase" }

local STATUS_BADGES = {
  pass = "[OK]",
  block = "[BLOCK]",
  unknown = "[UNKNOWN]",
  info = "[INFO]",
}

local in_flight_ops = {}

function M.reset()
  in_flight_ops = {}
end

---@param confirmation table|nil
---@param reason string
local function invalidate_confirmation(confirmation, reason)
  if type(confirmation) ~= "table" then
    return
  end
  pr_target.invalidate(confirmation.confirmation_id, reason)
  confirmation.invalidated = true
  confirmation.invalidated_reason = reason
end

---@param ws_id_or_opts? string|table
---@param maybe_opts? table
---@return string|nil, table
local function parse_ws_opts(ws_id_or_opts, maybe_opts)
  if type(ws_id_or_opts) == "table" then
    return ws_id_or_opts.ws_id, ws_id_or_opts
  end
  return ws_id_or_opts, type(maybe_opts) == "table" and maybe_opts or {}
end

---@param opts table
---@return boolean
local function is_direct_execute(opts)
  return opts.execute == true
    or opts.interactive == false
    or opts.authorized ~= nil
    or opts.confirmation ~= nil
end

---@param ws_id? string
---@param opts? table
---@param expected_op string
---@return table|nil ws, table|nil err_res, string|nil err_msg
local function validate_authorized_entry(ws_id, opts, expected_op)
  if type(opts) ~= "table" or opts.authorized ~= true then
    return nil, { outcome = "unauthorized", error = UNAUTHORIZED, executed = false }, UNAUTHORIZED
  end

  local ws, ws_err = workspace.resolve(ws_id)
  if not ws then
    local err = ws_id ~= nil and ws_err or "no_workspace"
    return nil, { outcome = "error", error = err, executed = false }, err
  end

  if in_flight_ops[ws.id] then
    return nil,
      {
        outcome = "already_in_progress",
        error = "operation_in_progress",
        executed = false,
      },
      "operation_in_progress"
  end

  if type(opts.confirmation) ~= "table" then
    return nil,
      {
        outcome = "confirmation_missing",
        error = "missing_confirmation",
        executed = false,
      },
      "missing_confirmation"
  end

  local inv_reason = pr_target.check_invalidated(opts.confirmation)
  if inv_reason then
    local err = "confirmation_invalidated: " .. inv_reason
    return nil, { outcome = "confirmation_invalidated", error = err, executed = false }, err
  end

  if opts.confirmation.operation ~= expected_op then
    invalidate_confirmation(opts.confirmation, "confirmation_mismatch")
    local err = "confirmation_mismatch: operation"
    return nil,
      {
        outcome = "confirmation_mismatch",
        error = err,
        mismatches = {
          { field = "operation", expected = opts.confirmation.operation, actual = expected_op },
        },
        diff = {
          operation = { expected = opts.confirmation.operation, actual = expected_op },
        },
        executed = false,
      },
      err
  end

  return ws, nil, nil
end

---@param ws table
---@param fn fun(): table, string|nil
---@return table, string|nil
local function run_locked(ws, fn)
  in_flight_ops[ws.id] = true
  local ok_call, res, err = pcall(fn)
  in_flight_ops[ws.id] = nil
  if not ok_call then
    local msg = tostring(res)
    return { outcome = "error", error = msg, executed = false }, msg
  end
  return res, err
end

---@param pf table
---@return string
local function format_block_summary(pf)
  local reasons = {}
  for _, code in ipairs(pf.blockers or {}) do
    table.insert(reasons, code)
  end
  for _, code in ipairs(pf.unknowns or {}) do
    table.insert(reasons, code)
  end
  return #reasons > 0 and table.concat(reasons, ", ") or "preflight_blocked"
end

---@param items table[]
---@param pf table
local function append_checklist_headers(items, pf)
  for _, item in ipairs(pf.checklist or {}) do
    local badge = STATUS_BADGES[item.status] or "[INFO]"
    table.insert(items, {
      header = true,
      label = string.format("%s %s: %s", badge, tostring(item.label), tostring(item.detail)),
    })
  end
  if #(pf.blockers or {}) > 0 then
    table.insert(items, {
      header = true,
      label = "Blockers: " .. table.concat(pf.blockers, ", "),
    })
  end
  if #(pf.unknowns or {}) > 0 then
    table.insert(items, {
      header = true,
      label = "Unknown (fail closed): " .. table.concat(pf.unknowns, ", "),
    })
  end
end

---@param operation string
---@param info table|nil
---@param opts? { confirmation_id?: string }
---@param extra? table
---@return PidePrConfirmation
local function build_delivery_snapshot(operation, info, opts, extra)
  info = type(info) == "table" and info or {}
  opts = type(opts) == "table" and opts or {}
  local pr = type(info.pr) == "table" and info.pr or {}
  local fields = {
    operation = operation,
    project_id = info.project_id,
    ws_id = info.ws_id,
    root = info.root,
    remote = info.remote,
    push_url = info.push_url,
    target_repo = info.target_repo or pr.base_repo,
    branch = info.branch,
    target_ref = info.target_ref,
    pr_number = pr.number,
    pr_url = pr.url,
    remote_head_sha = info.remote_head_sha or pr.head_sha,
    confirmation_id = util.non_empty(opts.confirmation_id) or util.unique_token(),
  }
  if type(extra) == "table" then
    for k, v in pairs(extra) do
      fields[k] = v
    end
  end
  return pr_target.build_snapshot(fields)
end

---@param info table
---@param opts? { confirmation_id?: string }
---@return PidePrConfirmation
function M.build_mark_ready_confirmation(info, opts)
  local pr = type(info) == "table" and type(info.pr) == "table" and info.pr or {}
  return build_delivery_snapshot("mark_ready", info, opts, {
    base_branch = (type(info) == "table" and info.base_branch) or pr.base_ref,
    head_sha = type(info) == "table" and info.head_sha or nil,
    remote_base_ref = pr.base_ref,
    remote_state = pr.state,
    remote_draft = pr.draft,
  })
end

---@param info table
---@param method "squash"|"merge"|"rebase"
---@param opts? { confirmation_id?: string }
---@return PidePrConfirmation
function M.build_merge_confirmation(info, method, opts)
  assert(VALID_MERGE_METHODS[method], "merge method must be 'squash', 'merge', or 'rebase'")
  local pr = type(info) == "table" and type(info.pr) == "table" and info.pr or {}
  return build_delivery_snapshot("merge", info, opts, {
    merge_method = method,
    base_branch = (type(info) == "table" and info.base_branch) or pr.base_ref,
    head_sha = type(info) == "table" and info.head_sha or nil,
    remote_base_ref = pr.base_ref,
    remote_state = pr.state,
    remote_draft = pr.draft,
  })
end

---@param info table
---@param opts? { confirmation_id?: string }
---@return PidePrConfirmation
function M.build_reopen_confirmation(info, opts)
  local pr = type(info) == "table" and type(info.pr) == "table" and info.pr or {}
  return build_delivery_snapshot("reopen", info, opts, {
    base_branch = (type(info) == "table" and info.base_branch) or pr.base_ref,
    head_sha = type(info) == "table" and info.head_sha or nil,
    remote_base_ref = pr.base_ref,
    remote_state = pr.state,
  })
end

---@param info table
---@param opts? { confirmation_id?: string }
---@return PidePrConfirmation
function M.build_delete_remote_branch_confirmation(info, opts)
  return build_delivery_snapshot("delete_remote_branch", info, opts, {
    source_repo = type(info) == "table" and info.source_repo or nil,
    remote_ref_sha = type(info) == "table" and info.remote_ref_sha or nil,
  })
end

---@param confirmation table
---@param pf table
---@param live_snap table
---@param fields string[]
---@param extra_err_fields? table
---@return boolean ok, table|nil err_res, string|nil err_msg
local function verify_confirmed_preflight(confirmation, pf, live_snap, fields, extra_err_fields)
  local function with_extra(res)
    if type(extra_err_fields) == "table" then
      for k, v in pairs(extra_err_fields) do
        res[k] = v
      end
    end
    return res
  end

  local cmp = pr_target.compare(confirmation, live_snap, { fields = fields })
  if not cmp.ok then
    invalidate_confirmation(confirmation, "confirmation_mismatch")
    local err = "confirmation_mismatch: " .. pr_target.format_mismatches(cmp.mismatches)
    return false,
      with_extra({
        outcome = "confirmation_mismatch",
        error = err,
        mismatches = cmp.mismatches,
        diff = cmp.diff,
        checklist = pf.checklist,
        executed = false,
      }),
      err
  end

  if not pf.ok then
    invalidate_confirmation(confirmation, "preflight_blocked")
    local err = format_block_summary(pf)
    return false,
      with_extra({
        outcome = "preflight_blocked",
        error = err,
        blockers = pf.blockers,
        unknowns = pf.unknowns,
        checklist = pf.checklist,
        executed = false,
      }),
      err
  end

  return true, nil, nil
end

---@param ws table
---@param pr_number integer
---@param target_repo string|nil
---@param remote string|nil
---@param timeout_ms? integer
---@return table view_res, table|nil applied_snap
local function reread_and_refresh_pr(ws, pr_number, target_repo, remote, timeout_ms)
  local post_view = pr_gh.pr_view_detailed(ws.root, pr_number, {
    repo = target_repo,
    timeout_ms = timeout_ms,
  })
  local applied = nil
  if post_view.ok and post_view.pr then
    applied = pr_status.apply_fresh_pr(ws.id, post_view.pr, {
      remote = remote,
      repo = target_repo,
      pr_number = pr_number,
    })
  end
  return post_view, applied
end

---@class PidePrTransitionSpec
---@field success_outcome string
---@field unverified_outcome string
---@field failed_outcome string
---@field is_verified fun(pr: table): boolean
---@field unverified_error fun(pr: table|nil): string
---@field recheck_error_prefix string

---@param write_res table
---@param post_view table
---@param status_snap table|nil
---@param pr_number integer
---@param fallback_url string|nil
---@param spec PidePrTransitionSpec
---@return table, string|nil
local function verify_pr_state_transition(
  write_res,
  post_view,
  status_snap,
  pr_number,
  fallback_url,
  spec
)
  local post_pr = post_view.ok and post_view.pr or nil
  local url = (post_pr and post_pr.url) or fallback_url

  if write_res.ok then
    if post_pr and spec.is_verified(post_pr) then
      return {
        outcome = spec.success_outcome,
        verified = true,
        executed = true,
        pr_number = pr_number,
        url = url,
        pr = post_pr,
        status = status_snap,
        refreshed = true,
      },
        nil
    end
    local err = post_view.ok and spec.unverified_error(post_pr)
      or (spec.recheck_error_prefix .. tostring(post_view.error))
    return {
      outcome = spec.unverified_outcome,
      verified = false,
      executed = true,
      pr_number = pr_number,
      url = url,
      pr = post_pr,
      status = status_snap,
      refreshed = post_view.ok,
      error = err,
    },
      err
  end

  if write_res.unknown_outcome then
    if post_pr and spec.is_verified(post_pr) then
      return {
        outcome = spec.success_outcome,
        verified = true,
        recovered_from_unknown = true,
        rechecked = true,
        retried_write = false,
        executed = true,
        pr_number = pr_number,
        url = url,
        pr = post_pr,
        status = status_snap,
        refreshed = true,
      },
        nil
    end
    return {
      outcome = "unknown",
      verified = false,
      rechecked = true,
      retried_write = false,
      executed = true,
      pr_number = pr_number,
      url = url,
      pr = post_pr,
      status = status_snap,
      refreshed = post_view.ok,
      error = write_res.error,
      recheck_error = not post_view.ok and post_view.error or nil,
    },
      write_res.error
  end

  return {
    outcome = spec.failed_outcome,
    verified = false,
    executed = true,
    retried_write = false,
    pr_number = pr_number,
    url = url,
    pr = post_pr,
    status = status_snap,
    refreshed = post_view.ok,
    error = write_res.error,
  },
    write_res.error
end

---@param merge_res table
---@param post_view table
---@param status_snap table|nil
---@param ctx table
---@return table, string|nil
local function classify_merge_outcome(merge_res, post_view, status_snap, ctx)
  local post_pr = post_view.ok and post_view.pr or nil
  local url = (post_pr and post_pr.url) or ctx.fallback_url
  local post_merged = post_pr ~= nil and post_pr.state == "MERGED"
  local post_queued = post_pr ~= nil
    and post_pr.state == "OPEN"
    and (post_pr.merge_queue_entry ~= nil or post_pr.auto_merge_enabled == true)

  local function build_res(overrides)
    local res = {
      method = ctx.method,
      match_head_commit = ctx.match_head_commit,
      verified = false,
      merged = false,
      queued = false,
      accepted = false,
      executed = true,
      pr_number = ctx.pr_number,
      url = url,
      pr = post_pr,
      status = status_snap,
      refreshed = post_view.ok,
    }
    for k, v in pairs(overrides) do
      res[k] = v
    end
    return res
  end

  if merge_res.ok then
    if post_merged then
      return build_res({ outcome = "merged", verified = true, merged = true, refreshed = true }),
        nil
    end
    if merge_res.merge_signal == "queued" or post_queued then
      return build_res({
        outcome = "queued",
        verified = post_view.ok,
        queued = true,
        recheck_error = not post_view.ok and post_view.error or nil,
      }),
        nil
    end
    return build_res({
      outcome = "accepted",
      accepted = true,
      remote_state = post_pr and post_pr.state or nil,
      recheck_error = not post_view.ok and post_view.error or nil,
    }),
      nil
  end

  if merge_res.unknown_outcome then
    if post_merged then
      return build_res({
        outcome = "merged",
        verified = true,
        merged = true,
        recovered_from_unknown = true,
        rechecked = true,
        retried_write = false,
        refreshed = true,
      }),
        nil
    end
    if post_queued then
      return build_res({
        outcome = "queued",
        verified = true,
        queued = true,
        recovered_from_unknown = true,
        rechecked = true,
        retried_write = false,
        refreshed = true,
      }),
        nil
    end
    return build_res({
      outcome = "unknown",
      rechecked = true,
      retried_write = false,
      remote_state = post_pr and post_pr.state or nil,
      error = merge_res.error,
      recheck_error = not post_view.ok and post_view.error or nil,
    }),
      merge_res.error
  end

  return build_res({
    outcome = "merge_failed",
    retried_write = false,
    error = merge_res.error,
  }),
    merge_res.error
end

local MARK_READY_TRANSITION = {
  success_outcome = "ready",
  unverified_outcome = "ready_unverified",
  failed_outcome = "ready_failed",
  is_verified = function(post_pr)
    return post_pr.draft == false
  end,
  unverified_error = function()
    return "mark_ready_unverified: PR still marked draft"
  end,
  recheck_error_prefix = "mark_ready_recheck_failed: ",
}

local REOPEN_TRANSITION = {
  success_outcome = "reopened",
  unverified_outcome = "reopen_unverified",
  failed_outcome = "reopen_failed",
  is_verified = function(post_pr)
    return post_pr.state == "OPEN"
  end,
  unverified_error = function(post_pr)
    return "reopen_unverified: PR state is " .. tostring(post_pr and post_pr.state)
  end,
  recheck_error_prefix = "reopen_recheck_failed: ",
}

--- Execute an authorized `gh pr ready` after fresh verification and confirmation match.
---@param ws_id? string
---@param opts? table
---@return table, string|nil
function M.execute_mark_ready(ws_id, opts)
  local ws, err_res, err_msg = validate_authorized_entry(ws_id, opts, "mark_ready")
  if not ws then
    return err_res, err_msg
  end
  ---@cast opts table

  return run_locked(ws, function()
    local pf = pr_preflight.inspect_mark_ready(ws.id, {
      pr_number = opts.pr_number or opts.confirmation.pr_number,
      pr_ref = opts.pr_ref,
      repo = opts.repo or opts.confirmation.target_repo,
      remote = opts.remote or opts.confirmation.remote,
      timeout_ms = opts.timeout_ms,
    })

    local ok_pf, pf_err_res, pf_err = verify_confirmed_preflight(
      opts.confirmation,
      pf,
      M.build_mark_ready_confirmation(pf),
      pr_target.MARK_READY_FIELDS
    )
    if not ok_pf then
      return pf_err_res, pf_err
    end

    invalidate_confirmation(opts.confirmation, "consumed")
    local pr_number = pf.pr.number
    local target_repo = pf.target_repo

    local ready_res = pr_gh.pr_ready(ws.root, pr_number, {
      repo = target_repo,
      timeout_ms = opts.timeout_ms,
    })
    local post_view, status_snap =
      reread_and_refresh_pr(ws, pr_number, target_repo, pf.remote, opts.timeout_ms)
    return verify_pr_state_transition(
      ready_res,
      post_view,
      status_snap,
      pr_number,
      pf.pr.url,
      MARK_READY_TRANSITION
    )
  end)
end

--- Execute an authorized `gh pr merge --match-head-commit <sha>` after checklist verification.
---@param ws_id? string
---@param opts? table
---@return table, string|nil
function M.execute_merge(ws_id, opts)
  local ws, err_res, err_msg = validate_authorized_entry(ws_id, opts, "merge")
  if not ws then
    return err_res, err_msg
  end
  ---@cast opts table

  local method = util.non_empty(opts.method)
  if not method or not VALID_MERGE_METHODS[method] then
    invalidate_confirmation(opts.confirmation, "invalid_merge_method")
    return {
      outcome = "invalid_input",
      error = "invalid_merge_method",
      executed = false,
      merged = false,
    },
      "invalid_merge_method"
  end

  return run_locked(ws, function()
    local pf = pr_preflight.inspect_merge(ws.id, {
      pr_number = opts.pr_number or opts.confirmation.pr_number,
      pr_ref = opts.pr_ref,
      repo = opts.repo or opts.confirmation.target_repo,
      remote = opts.remote or opts.confirmation.remote,
      remote_head_runner = opts.remote_head_runner,
      timeout_ms = opts.timeout_ms,
    })

    local ok_pf, pf_err_res, pf_err = verify_confirmed_preflight(
      opts.confirmation,
      pf,
      M.build_merge_confirmation(pf, method),
      pr_target.MERGE_FIELDS,
      { merged = false }
    )
    if not ok_pf then
      return pf_err_res, pf_err
    end

    local match_sha = pf.pr and util.non_empty(pf.pr.head_sha) or nil
    if not match_sha or not pf.head_sha or match_sha:lower() ~= pf.head_sha:lower() then
      invalidate_confirmation(opts.confirmation, "head_sha_unverified")
      return {
        outcome = "preflight_blocked",
        error = "head_sha_unverified",
        blockers = { "head_sha_unverified" },
        checklist = pf.checklist,
        executed = false,
        merged = false,
      },
        "head_sha_unverified"
    end

    invalidate_confirmation(opts.confirmation, "consumed")
    local pr_number = pf.pr.number
    local target_repo = pf.target_repo

    local merge_res = pr_gh.pr_merge(ws.root, pr_number, {
      repo = target_repo,
      method = method,
      match_head_commit = match_sha,
      timeout_ms = opts.timeout_ms,
    })
    local post_view, status_snap =
      reread_and_refresh_pr(ws, pr_number, target_repo, pf.remote, opts.timeout_ms)
    return classify_merge_outcome(merge_res, post_view, status_snap, {
      method = method,
      match_head_commit = match_sha,
      pr_number = pr_number,
      fallback_url = pf.pr.url,
    })
  end)
end

--- Execute an authorized `gh pr reopen` for a reopenable CLOSED PR.
---@param ws_id? string
---@param opts? table
---@return table, string|nil
function M.execute_reopen(ws_id, opts)
  local ws, err_res, err_msg = validate_authorized_entry(ws_id, opts, "reopen")
  if not ws then
    return err_res, err_msg
  end
  ---@cast opts table

  return run_locked(ws, function()
    local pf = pr_preflight.inspect_reopen(ws.id, {
      pr_number = opts.pr_number or opts.confirmation.pr_number,
      pr_ref = opts.pr_ref,
      repo = opts.repo or opts.confirmation.target_repo,
      remote = opts.remote or opts.confirmation.remote,
      remote_head_runner = opts.remote_head_runner,
      timeout_ms = opts.timeout_ms,
    })

    local ok_pf, pf_err_res, pf_err = verify_confirmed_preflight(
      opts.confirmation,
      pf,
      M.build_reopen_confirmation(pf),
      pr_target.REOPEN_FIELDS
    )
    if not ok_pf then
      return pf_err_res, pf_err
    end

    invalidate_confirmation(opts.confirmation, "consumed")
    local pr_number = pf.pr.number
    local target_repo = pf.target_repo

    local reopen_res = pr_gh.pr_reopen(ws.root, pr_number, {
      repo = target_repo,
      timeout_ms = opts.timeout_ms,
    })
    local post_view, status_snap =
      reread_and_refresh_pr(ws, pr_number, target_repo, pf.remote, opts.timeout_ms)
    return verify_pr_state_transition(
      reopen_res,
      post_view,
      status_snap,
      pr_number,
      pf.pr.url,
      REOPEN_TRANSITION
    )
  end)
end

--- Execute an independently authorized remote branch deletion against the confirmed ref and SHA.
---@param ws_id? string
---@param opts? table
---@return table, string|nil
function M.execute_delete_remote_branch(ws_id, opts)
  local ws, err_res, err_msg = validate_authorized_entry(ws_id, opts, "delete_remote_branch")
  if not ws then
    return err_res, err_msg
  end
  ---@cast opts table

  return run_locked(ws, function()
    local pf = pr_preflight.inspect_delete_remote_branch(ws.id, {
      pr_number = opts.pr_number or opts.confirmation.pr_number,
      pr_ref = opts.pr_ref,
      branch = opts.branch or opts.confirmation.branch,
      repo = opts.repo or opts.confirmation.target_repo,
      source_repo = opts.source_repo or opts.confirmation.source_repo,
      remote = opts.remote or opts.confirmation.remote,
      remote_head_runner = opts.remote_head_runner,
      timeout_ms = opts.timeout_ms,
    })

    local ok_pf, pf_err_res, pf_err = verify_confirmed_preflight(
      opts.confirmation,
      pf,
      M.build_delete_remote_branch_confirmation(pf),
      pr_target.DELETE_REMOTE_BRANCH_FIELDS,
      { deleted = false }
    )
    if not ok_pf then
      return pf_err_res, pf_err
    end

    invalidate_confirmation(opts.confirmation, "consumed")
    local del_res = pr_gh.git_delete_remote_branch(ws.root, {
      remote = pf.remote,
      push_url = pf.push_url,
      branch = pf.branch,
      target_ref = pf.target_ref,
      expected_sha = pf.remote_ref_sha,
      delete_branch_runner = opts.delete_branch_runner,
      timeout_ms = opts.timeout_ms,
    })

    local recheck = pr_gh.query_remote_head(ws.root, {
      remote = pf.remote,
      push_url = pf.push_url,
      branch = pf.branch,
      target_ref = pf.target_ref,
      remote_head_runner = opts.remote_head_runner,
      timeout_ms = opts.timeout_ms,
    })
    local verified_absent = recheck.ok and not recheck.skipped and not recheck.verified
    local still_present = recheck.ok and not recheck.skipped and recheck.verified

    local refresh_res = pr_status.refresh_status(ws.id, {
      force = true,
      fetch_checks = false,
      remote = pf.remote,
      repo = pf.target_repo,
      pr_number = pf.pr and pf.pr.number or nil,
      timeout_ms = opts.timeout_ms,
    })

    if del_res.ok then
      if still_present then
        local err = "delete_remote_branch_unverified: remote ref still exists"
        return {
          outcome = "delete_unverified",
          deleted = false,
          verified = false,
          executed = true,
          source_repo = pf.source_repo,
          remote = pf.remote,
          target_ref = pf.target_ref,
          expected_sha = pf.remote_ref_sha,
          remaining_sha = recheck.sha,
          refreshed = refresh_res.started or refresh_res.cached,
          error = err,
        },
          err
      end
      return {
        outcome = "deleted",
        deleted = true,
        verified = verified_absent or recheck.skipped,
        executed = true,
        source_repo = pf.source_repo,
        remote = pf.remote,
        target_ref = pf.target_ref,
        expected_sha = pf.remote_ref_sha,
        refreshed = refresh_res.started or refresh_res.cached,
      },
        nil
    end

    if del_res.unknown_outcome then
      if verified_absent then
        return {
          outcome = "deleted",
          deleted = true,
          verified = true,
          recovered_from_unknown = true,
          rechecked = true,
          retried_write = false,
          executed = true,
          source_repo = pf.source_repo,
          remote = pf.remote,
          target_ref = pf.target_ref,
          expected_sha = pf.remote_ref_sha,
          refreshed = refresh_res.started or refresh_res.cached,
        },
          nil
      end
      return {
        outcome = "unknown",
        deleted = false,
        verified = false,
        rechecked = true,
        retried_write = false,
        executed = true,
        source_repo = pf.source_repo,
        remote = pf.remote,
        target_ref = pf.target_ref,
        expected_sha = pf.remote_ref_sha,
        remaining_sha = still_present and recheck.sha or nil,
        refreshed = refresh_res.started or refresh_res.cached,
        error = del_res.error,
        recheck_error = not recheck.ok and recheck.error or nil,
      },
        del_res.error
    end

    return {
      outcome = "delete_failed",
      deleted = false,
      verified = false,
      retried_write = false,
      executed = true,
      source_repo = pf.source_repo,
      remote = pf.remote,
      target_ref = pf.target_ref,
      expected_sha = pf.remote_ref_sha,
      refreshed = refresh_res.started or refresh_res.cached,
      error = del_res.error,
    },
      del_res.error
  end)
end

---@param title string
---@param items table[]
---@param snaps table[]
---@param opts table
---@param on_authorize fun(item: table)
---@return table picker
local function open_delivery_picker(title, items, snaps, opts, on_authorize)
  local handled = false
  local function invalidate_all(reason)
    for _, snap in ipairs(snaps) do
      invalidate_confirmation(snap, reason)
    end
  end

  return ui.floats.open_picker({
    title = title,
    footer = "j/k move · Enter confirm · Esc cancel",
    items = items,
    width = math.min(96, math.max(64, vim.o.columns - 10)),
    on_select = function(item)
      if handled then
        return
      end
      handled = true
      if item.action ~= "authorize" then
        invalidate_all("cancelled")
        if type(opts.on_cancel) == "function" then
          pcall(opts.on_cancel)
        end
        return
      end
      on_authorize(item)
    end,
    on_cancel = function()
      if handled then
        return
      end
      handled = true
      invalidate_all("cancelled")
      if type(opts.on_cancel) == "function" then
        pcall(opts.on_cancel)
      end
    end,
  })
end

---@param res table
---@param silent boolean
local function notify_mark_ready(res, silent)
  if silent or type(res) ~= "table" then
    return
  end
  if res.outcome == "ready" then
    util.notify(
      "PR marked ready for review: " .. tostring(res.url or ("#" .. tostring(res.pr_number))),
      vim.log.levels.INFO
    )
  elseif res.outcome == "unknown" then
    util.notify(
      "PR mark ready outcome unknown (re-checked without retrying): " .. tostring(res.error),
      vim.log.levels.WARN
    )
  else
    util.notify("PR mark ready failed: " .. tostring(res.error or res.outcome), vim.log.levels.WARN)
  end
end

---@param res table
---@param silent boolean
local function notify_merge(res, silent)
  if silent or type(res) ~= "table" then
    return
  end
  local ref = tostring(res.url or ("#" .. tostring(res.pr_number or "?")))
  if res.outcome == "merged" then
    util.notify(string.format("PR merged (%s): %s", tostring(res.method), ref), vim.log.levels.INFO)
  elseif res.outcome == "queued" then
    util.notify(
      string.format("PR entered merge queue (%s, not yet merged): %s", tostring(res.method), ref),
      vim.log.levels.INFO
    )
  elseif res.outcome == "accepted" then
    util.notify(
      string.format(
        "PR merge request accepted (%s, not yet verified merged): %s",
        tostring(res.method),
        ref
      ),
      vim.log.levels.INFO
    )
  elseif res.outcome == "unknown" then
    util.notify(
      "PR merge outcome unknown (re-checked without retrying): " .. tostring(res.error),
      vim.log.levels.WARN
    )
  else
    util.notify("PR merge failed: " .. tostring(res.error or res.outcome), vim.log.levels.WARN)
  end
end

---@param res table
---@param silent boolean
local function notify_reopen(res, silent)
  if silent or type(res) ~= "table" then
    return
  end
  if res.outcome == "reopened" then
    util.notify(
      "PR reopened: " .. tostring(res.url or ("#" .. tostring(res.pr_number))),
      vim.log.levels.INFO
    )
  elseif res.outcome == "unknown" then
    util.notify(
      "PR reopen outcome unknown (re-checked without retrying): " .. tostring(res.error),
      vim.log.levels.WARN
    )
  else
    util.notify("PR reopen failed: " .. tostring(res.error or res.outcome), vim.log.levels.WARN)
  end
end

---@param res table
---@param silent boolean
local function notify_delete_remote_branch(res, silent)
  if silent or type(res) ~= "table" then
    return
  end
  if res.outcome == "deleted" then
    util.notify(
      string.format(
        "Deleted remote branch %s @ %s on %s",
        tostring(res.target_ref),
        pr_target.short_sha(res.expected_sha),
        tostring(res.source_repo or res.remote)
      ),
      vim.log.levels.INFO
    )
  elseif res.outcome == "unknown" then
    util.notify(
      "Delete remote branch outcome unknown (re-checked without retrying): " .. tostring(res.error),
      vim.log.levels.WARN
    )
  else
    util.notify(
      "Delete remote branch failed: " .. tostring(res.error or res.outcome),
      vim.log.levels.WARN
    )
  end
end

---@param ws_id_or_opts? string|table
---@param maybe_opts? table
---@return table|nil, string|nil
function M.mark_ready(ws_id_or_opts, maybe_opts)
  local ws_id, opts = parse_ws_opts(ws_id_or_opts, maybe_opts)
  if is_direct_execute(opts) then
    return M.execute_mark_ready(ws_id, opts)
  end

  local pf = pr_preflight.inspect_mark_ready(ws_id, opts)
  local snap = pf.ok and M.build_mark_ready_confirmation(pf) or nil
  local items = {}
  append_checklist_headers(items, pf)
  table.insert(items, {
    action = "cancel",
    label = pf.ok and "Cancel (keep PR as Draft)" or "Close (Mark Ready blocked)",
  })
  if snap then
    table.insert(items, {
      action = "authorize",
      confirmation = snap,
      label = string.format(
        "Authorize Mark Ready: #%d (%s @ %s)",
        pf.pr.number,
        tostring(pf.branch),
        pr_target.short_sha(pf.remote_head_sha)
      ),
    })
  end

  local picker = open_delivery_picker(
    "Confirm Mark PR Ready",
    items,
    snap and { snap } or {},
    opts,
    function(item)
      local res, exec_err = M.execute_mark_ready(pf.ws_id, {
        authorized = true,
        confirmation = item.confirmation,
        pr_number = pf.pr and pf.pr.number or opts.pr_number,
        repo = pf.target_repo or opts.repo,
        remote = pf.remote or opts.remote,
        timeout_ms = opts.timeout_ms,
      })
      notify_mark_ready(res, opts.silent == true)
      if type(opts.on_complete) == "function" then
        opts.on_complete(res, exec_err)
      end
    end
  )
  return { preflight = pf, picker = picker, confirmation = snap }, nil
end

---@param ws_id_or_opts? string|table
---@param maybe_opts? table
---@return table|nil, string|nil
function M.merge(ws_id_or_opts, maybe_opts)
  local ws_id, opts = parse_ws_opts(ws_id_or_opts, maybe_opts)
  if is_direct_execute(opts) then
    return M.execute_merge(ws_id, opts)
  end

  local requested_method = util.non_empty(opts.method)
  if requested_method and not VALID_MERGE_METHODS[requested_method] then
    if not opts.silent then
      util.notify("PR merge method must be 'squash', 'merge', or 'rebase'", vim.log.levels.WARN)
    end
    return nil, "invalid_merge_method"
  end

  local pf = pr_preflight.inspect_merge(ws_id, opts)
  local items = {}
  append_checklist_headers(items, pf)
  table.insert(items, {
    action = "cancel",
    label = pf.ok and "Cancel (do not merge)" or "Close (Merge blocked)",
  })

  local snaps = {}
  local snap_list = {}
  if pf.ok then
    for _, method in ipairs(MERGE_METHOD_ORDER) do
      if not requested_method or requested_method == method then
        local snap = M.build_merge_confirmation(pf, method)
        snaps[method] = snap
        table.insert(snap_list, snap)
        table.insert(items, {
          action = "authorize",
          method = method,
          confirmation = snap,
          label = string.format(
            "Authorize %s merge: #%d (%s -> %s @ %s)",
            method,
            pf.pr.number,
            tostring(pf.pr.head_ref),
            tostring(pf.pr.base_ref),
            pr_target.short_sha(pf.remote_head_sha)
          ),
        })
      end
    end
  end

  local picker = open_delivery_picker(
    "Confirm PR Merge Checklist",
    items,
    snap_list,
    opts,
    function(item)
      for m, s in pairs(snaps) do
        if m ~= item.method then
          invalidate_confirmation(s, "other_method_selected")
        end
      end
      local res, exec_err = M.execute_merge(pf.ws_id, {
        authorized = true,
        method = item.method,
        confirmation = item.confirmation,
        pr_number = pf.pr and pf.pr.number or opts.pr_number,
        repo = pf.target_repo or opts.repo,
        remote = pf.remote or opts.remote,
        remote_head_runner = opts.remote_head_runner,
        timeout_ms = opts.timeout_ms,
      })
      notify_merge(res, opts.silent == true)
      if type(opts.on_complete) == "function" then
        opts.on_complete(res, exec_err)
      end
    end
  )
  return { preflight = pf, picker = picker, confirmations = snaps }, nil
end

---@param ws_id_or_opts? string|table
---@param maybe_opts? table
---@return table|nil, string|nil
function M.reopen(ws_id_or_opts, maybe_opts)
  local ws_id, opts = parse_ws_opts(ws_id_or_opts, maybe_opts)
  if is_direct_execute(opts) then
    return M.execute_reopen(ws_id, opts)
  end

  local pf = pr_preflight.inspect_reopen(ws_id, opts)
  local snap = pf.ok and M.build_reopen_confirmation(pf) or nil
  local items = {}
  append_checklist_headers(items, pf)
  table.insert(items, {
    action = "cancel",
    label = pf.ok and "Cancel (keep PR closed)" or "Close (Reopen blocked)",
  })
  if snap then
    table.insert(items, {
      action = "authorize",
      confirmation = snap,
      label = string.format(
        "Authorize Reopen: #%d (%s -> %s)",
        pf.pr.number,
        tostring(pf.pr.head_ref),
        tostring(pf.pr.base_ref)
      ),
    })
  end

  local picker = open_delivery_picker(
    "Confirm Reopen PR",
    items,
    snap and { snap } or {},
    opts,
    function(item)
      local res, exec_err = M.execute_reopen(pf.ws_id, {
        authorized = true,
        confirmation = item.confirmation,
        pr_number = pf.pr and pf.pr.number or opts.pr_number,
        repo = pf.target_repo or opts.repo,
        remote = pf.remote or opts.remote,
        remote_head_runner = opts.remote_head_runner,
        timeout_ms = opts.timeout_ms,
      })
      notify_reopen(res, opts.silent == true)
      if type(opts.on_complete) == "function" then
        opts.on_complete(res, exec_err)
      end
    end
  )
  return { preflight = pf, picker = picker, confirmation = snap }, nil
end

---@param ws_id_or_opts? string|table
---@param maybe_opts? table
---@return table|nil, string|nil
function M.delete_remote_branch(ws_id_or_opts, maybe_opts)
  local ws_id, opts = parse_ws_opts(ws_id_or_opts, maybe_opts)
  if is_direct_execute(opts) then
    return M.execute_delete_remote_branch(ws_id, opts)
  end

  local pf = pr_preflight.inspect_delete_remote_branch(ws_id, opts)
  local snap = pf.ok and M.build_delete_remote_branch_confirmation(pf) or nil
  local items = {
    {
      header = true,
      label = "Source Repo: " .. tostring(pf.source_repo or "unknown"),
    },
    {
      header = true,
      label = string.format(
        "Remote: %s (%s)",
        tostring(pf.remote or "unknown"),
        tostring(pf.push_url or "unknown")
      ),
    },
    {
      header = true,
      label = "Full Ref: " .. tostring(pf.target_ref or "unknown"),
    },
    {
      header = true,
      label = "Current Remote SHA: " .. tostring(pf.remote_ref_sha or "unknown"),
    },
  }
  append_checklist_headers(items, pf)
  table.insert(items, {
    action = "cancel",
    label = pf.ok and "Cancel (keep remote branch)" or "Close (Delete remote branch blocked)",
  })
  if snap then
    table.insert(items, {
      action = "authorize",
      confirmation = snap,
      label = string.format(
        "Authorize Delete: %s @ %s on %s",
        tostring(pf.target_ref),
        pr_target.short_sha(pf.remote_ref_sha),
        tostring(pf.source_repo)
      ),
    })
  end

  local picker = open_delivery_picker(
    "Confirm Delete Remote Branch",
    items,
    snap and { snap } or {},
    opts,
    function(item)
      local res, exec_err = M.execute_delete_remote_branch(pf.ws_id, {
        authorized = true,
        confirmation = item.confirmation,
        pr_number = pf.pr and pf.pr.number or opts.pr_number,
        branch = pf.branch or opts.branch,
        repo = pf.target_repo or opts.repo,
        source_repo = pf.source_repo or opts.source_repo,
        remote = pf.remote or opts.remote,
        remote_head_runner = opts.remote_head_runner,
        delete_branch_runner = opts.delete_branch_runner,
        timeout_ms = opts.timeout_ms,
      })
      notify_delete_remote_branch(res, opts.silent == true)
      if type(opts.on_complete) == "function" then
        opts.on_complete(res, exec_err)
      end
    end
  )
  return { preflight = pf, picker = picker, confirmation = snap }, nil
end

return M
