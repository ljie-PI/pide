--- Unified Plan step transition engine shared by all Plan mutation entry points.
local config = require("pide.config")
local thread_plan = require("pide.thread.plan")
local thread_plan_doc = require("pide.thread.plan_doc")
local thread_plan_pr_report = require("pide.thread.plan_pr_report")
local thread_step_commit = require("pide.thread.step_commit")
local thread_store = require("pide.thread.store")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local OPEN_REOPEN_STATUSES = {
  pending = true,
  in_progress = true,
  delegated = true,
}

---@class PidePlanTransitionSpec
---@field old_plan? any
---@field candidate_plan table
---@field expected_revision? integer
---@field source? string
---@field allow_auto_commit? boolean
---@field completed_step_id? string
---@field updated_at? integer
---@field now? integer
---@field sync_doc? boolean
---@field auto_sync_doc? boolean

---@class PidePlanTransitionHooks
---@field on_persist fun(ws_id: string): boolean, string|nil
---@field on_event fun(ev: table)
---@field on_queue_resync? fun(th: table): table
---@field threads_in_workspace fun(ws_id: string): table[]
---@field resolve_run_id fun(thread_id: string): string|nil

local function is_auto_commit_enabled()
  local cfg_plans = config.get().plans
  return type(cfg_plans) ~= "table" or cfg_plans.auto_commit ~= false
end

local function collect_plan_items_by_id(plan)
  local by_id = {}
  if type(plan) ~= "table" then
    return by_id
  end
  for _, list in ipairs({ plan.items or {}, plan.loose or {} }) do
    for _, item in ipairs(list) do
      if type(item) == "table" and type(item.id) == "string" then
        by_id[item.id] = item
      end
    end
  end
  return by_id
end

local function is_step_approved(step)
  return type(step) == "table" and type(step.review) == "table" and step.review.status == "approved"
end

local function is_reopening_item(old_item, cand_item, old_latest)
  if not OPEN_REOPEN_STATUSES[cand_item.status] then
    return false
  end
  if old_item.status == "done" then
    return true
  end
  return is_step_approved(old_latest) and old_item.status ~= cand_item.status
end

local function normalize_reopened_steps(prev_plan, candidate, now)
  local reopened_ids = {}
  local new_step_rev_ids = {}
  if type(prev_plan) ~= "table" or type(candidate) ~= "table" then
    return reopened_ids, new_step_rev_ids, nil
  end

  local prev_by_id = collect_plan_items_by_id(prev_plan)
  for _, list in ipairs({ candidate.items or {}, candidate.loose or {} }) do
    for _, cand_item in ipairs(list) do
      if type(cand_item) == "table" and type(cand_item.id) == "string" then
        local old_item = prev_by_id[cand_item.id]
        if old_item then
          local old_steps = old_item.steps or {}
          local cand_steps = cand_item.steps or {}
          local old_latest = old_steps[#old_steps]

          if #cand_steps > #old_steps then
            local cand_latest = cand_steps[#cand_steps]
            if type(cand_latest) == "table" and type(cand_latest.revision) == "number" then
              new_step_rev_ids[cand_item.id] = cand_latest.revision
              if old_item.status == "done" and OPEN_REOPEN_STATUSES[cand_item.status] then
                reopened_ids[cand_item.id] = cand_latest.revision
              end
            end
          elseif
            old_latest ~= nil
            and #cand_steps == #old_steps
            and is_reopening_item(old_item, cand_item, old_latest)
          then
            if not vim.deep_equal(cand_steps, old_steps) then
              return nil,
                nil,
                string.format(
                  "item %q finalized step revision %d cannot be modified while reopening; "
                    .. "append revision %d",
                  cand_item.id,
                  old_latest.revision,
                  old_latest.revision + 1
                )
            end
            -- Reopening a completed/approved step always appends a fresh revision requiring
            -- re-approval.
            local next_rev = old_latest.revision + 1
            local next_step_status = cand_item.status == "in_progress" and "running" or "pending"
            cand_item.steps = vim.deepcopy(old_steps)
            table.insert(cand_item.steps, {
              revision = next_rev,
              status = next_step_status,
              owner = old_latest.owner,
              brief = old_latest.brief,
              completion = cand_item.completion ~= nil and cand_item.completion
                or old_latest.completion,
              summary = nil,
              verification = nil,
              commit_subject = nil,
              refs = nil,
              review = nil,
              attribution = nil,
              started_at = next_step_status == "running" and now or nil,
              ended_at = nil,
            })
            reopened_ids[cand_item.id] = next_rev
            new_step_rev_ids[cand_item.id] = next_rev
          end
        end
      end
    end
  end

  return reopened_ids, new_step_rev_ids, nil
end

local function collect_problem_paths(commit_res)
  local paths = util.append_unique({}, commit_res.unknown_paths)
  for _, blocker in ipairs(commit_res.blockers or {}) do
    if type(blocker) == "table" and util.non_empty(blocker.path) then
      paths = util.append_unique(paths, { blocker.path })
    end
  end
  table.sort(paths)
  return paths
end

local function ensure_latest_step(th, plan, step_id, now)
  local item = thread_plan.find_item(plan, step_id)
  if not item then
    return nil, nil
  end
  item.steps = item.steps or {}
  local latest = item.steps[#item.steps]
  if not latest then
    latest = {
      revision = 1,
      status = item.status == "done" and "done" or "running",
      owner = th.id,
      brief = nil,
      completion = item.completion,
      summary = nil,
      verification = nil,
      commit_subject = nil,
      refs = nil,
      review = nil,
      attribution = nil,
      started_at = nil,
      ended_at = item.status == "done" and now or nil,
    }
    table.insert(item.steps, latest)
  end
  return item, latest
end

local function attach_commit_to_plan(th, plan, step_id, entry, now)
  local _, latest = ensure_latest_step(th, plan, step_id, now)
  if not latest then
    return
  end
  latest.commit_subject = util.non_empty(latest.commit_subject) or entry.subject
  latest.refs = type(latest.refs) == "table" and latest.refs or {}
  latest.refs.files = util.append_unique(latest.refs.files, entry.files)
  latest.refs.commits = util.append_unique(latest.refs.commits, { entry.sha })
  latest.attribution = {
    status = "committed",
    commit_sha = entry.sha,
  }
end

local function attach_refusal_attribution(th, plan, step_id, reason, message, paths, now)
  local _, latest = ensure_latest_step(th, plan, step_id, now)
  if not latest then
    return
  end
  latest.attribution = {
    status = reason == "baseline_missing" and "needs_manual_review" or "pending_manual_review",
    reason = reason,
    message = message,
    paths = (#paths > 0) and vim.deepcopy(paths) or nil,
  }
end

local function append_step_commit_entry(step_commits, entry)
  for _, existing in ipairs(step_commits) do
    if
      type(existing) == "table"
      and existing.sha == entry.sha
      and existing.step_id == entry.step_id
    then
      if existing.step_revision == nil and entry.step_revision ~= nil then
        existing.step_revision = entry.step_revision
      end
      return false
    end
  end
  table.insert(step_commits, vim.deepcopy(entry))
  return true
end

local function archive_completed_report(history, report)
  if type(report) ~= "table" or report.completed ~= true then
    return
  end
  for _, existing in ipairs(history) do
    if type(existing) == "table" and existing.plan_revision == report.plan_revision then
      return
    end
  end
  table.insert(history, vim.deepcopy(report))
end

local function has_synced_plan_doc(th)
  if th.plan_doc_revision ~= nil then
    return true
  end
  if type(th.plan_doc_hash) == "string" and th.plan_doc_hash ~= "" then
    return true
  end
  local ws = workspace.get(th.ws_id)
  return ws ~= nil and vim.fn.filereadable(thread_plan_doc.abs_path(ws, th.id)) == 1
end

local function is_step_already_committed(item)
  if not item or type(item.steps) ~= "table" or #item.steps == 0 then
    return false
  end
  local latest = item.steps[#item.steps]
  return type(latest.refs) == "table"
    and type(latest.refs.commits) == "table"
    and #latest.refs.commits > 0
end

local function partition_step_transitions(
  prev_items,
  next_items,
  completed_id_changed,
  spec_completed_id,
  reopened_ids,
  new_step_rev_ids
)
  local completed_ids, completed_seen = {}, {}
  local function mark_completed(id)
    if util.non_empty(id) and not completed_seen[id] then
      completed_seen[id] = true
      table.insert(completed_ids, id)
    end
  end
  for id, next_item in pairs(next_items) do
    local prev_item = prev_items[id]
    if next_item.status == "done" and (not prev_item or prev_item.status ~= "done") then
      mark_completed(id)
    end
  end
  if completed_id_changed then
    mark_completed(spec_completed_id)
  end
  table.sort(completed_ids)

  local exited_ids = {}
  for id, prev_item in pairs(prev_items) do
    local next_item = next_items[id]
    if
      prev_item.status == "in_progress"
      and (not next_item or (next_item.status ~= "in_progress" and next_item.status ~= "done"))
    then
      table.insert(exited_ids, id)
    end
  end
  table.sort(exited_ids)

  local started_ids = {}
  for id, next_item in pairs(next_items) do
    local prev_item = prev_items[id]
    if
      next_item.status == "in_progress"
      and (
        not prev_item
        or prev_item.status ~= "in_progress"
        or reopened_ids[id] ~= nil
        or new_step_rev_ids[id] ~= nil
      )
    then
      table.insert(started_ids, id)
    end
  end
  table.sort(started_ids)

  return completed_ids, exited_ids, started_ids
end

local function settle_completed_steps(
  th,
  stored,
  completed_ids,
  next_items,
  auto_commit_allowed,
  ws_threads,
  run_id,
  now
)
  local next_step_commits = vim.deepcopy(th.step_commits or {})
  local step_outcomes = {}
  local pending_events = {}
  local clear_baselines = {}
  local last_step_commit_res = th.last_step_commit
  local any_git_committed = false

  for _, step_id in ipairs(completed_ids) do
    local next_item = next_items[step_id]
    local has_baseline = thread_step_commit.get_baseline(th.id, step_id) ~= nil
    local missing_info = thread_step_commit.get_baseline_missing(th.id, step_id)

    if has_baseline or missing_info then
      if not auto_commit_allowed then
        clear_baselines[step_id] = true
        table.insert(step_outcomes, {
          step_id = step_id,
          status = "skipped",
          reason = "auto_commit_disabled",
        })
      elseif missing_info then
        local reason = "baseline_missing"
        local message = missing_info.message
        attach_refusal_attribution(th, stored, step_id, reason, message, {}, now)
        local res = {
          committed = false,
          reason = reason,
          message = message,
          needs_manual_review = true,
          blockers = { { reason = reason, detail = message } },
          unknown_paths = {},
        }
        last_step_commit_res = vim.deepcopy(res)
        table.insert(step_outcomes, {
          step_id = step_id,
          status = "refused",
          reason = reason,
          message = message,
          needs_manual_review = true,
          paths = {},
          result = res,
        })
        table.insert(pending_events, {
          type = "step_commit_refused",
          thread_id = th.id,
          step_id = step_id,
          reason = reason,
          message = message,
          needs_manual_review = true,
          blockers = vim.deepcopy(res.blockers),
          unknown_paths = {},
        })
      else
        local commit_res = thread_step_commit.commit_step(th.ws_id, th.id, step_id, {
          thread = th,
          candidate_plan = stored,
          defer_persist = true,
          threads = ws_threads,
          run_id = run_id,
          now = now,
        })
        last_step_commit_res = vim.deepcopy(commit_res)
        if commit_res.committed then
          any_git_committed = true
          attach_commit_to_plan(th, stored, step_id, commit_res, now)
          append_step_commit_entry(next_step_commits, {
            step_id = step_id,
            step_revision = commit_res.step_revision,
            sha = commit_res.sha,
            short_sha = commit_res.short_sha,
            message = commit_res.message,
            subject = commit_res.subject,
            files = vim.deepcopy(commit_res.files or {}),
            committed_at = commit_res.committed_at,
          })
          clear_baselines[step_id] = true
          table.insert(step_outcomes, {
            step_id = step_id,
            step_revision = commit_res.step_revision,
            status = "committed",
            sha = commit_res.sha,
            short_sha = commit_res.short_sha,
            reused_existing = commit_res.reused_existing == true,
            files = vim.deepcopy(commit_res.files or {}),
            result = vim.deepcopy(commit_res),
          })
          table.insert(pending_events, {
            type = "step_committed",
            thread_id = th.id,
            step_id = step_id,
            step_revision = commit_res.step_revision,
            sha = commit_res.sha,
            short_sha = commit_res.short_sha,
            message = commit_res.message,
            files = vim.deepcopy(commit_res.files or {}),
          })
        elseif commit_res.reason == "no_changes" then
          clear_baselines[step_id] = true
          table.insert(step_outcomes, {
            step_id = step_id,
            status = "skipped",
            reason = "no_changes",
            result = vim.deepcopy(commit_res),
          })
        else
          local problem_paths = collect_problem_paths(commit_res)
          attach_refusal_attribution(
            th,
            stored,
            step_id,
            commit_res.reason,
            commit_res.message,
            problem_paths,
            now
          )
          clear_baselines[step_id] = true
          table.insert(step_outcomes, {
            step_id = step_id,
            status = "refused",
            reason = commit_res.reason,
            message = commit_res.message,
            needs_manual_review = true,
            paths = problem_paths,
            result = vim.deepcopy(commit_res),
          })
          table.insert(pending_events, {
            type = "step_commit_refused",
            thread_id = th.id,
            step_id = step_id,
            reason = commit_res.reason,
            message = commit_res.message,
            needs_manual_review = commit_res.needs_manual_review == true or nil,
            blockers = commit_res.blockers and vim.deepcopy(commit_res.blockers) or nil,
            unknown_paths = commit_res.unknown_paths and vim.deepcopy(commit_res.unknown_paths)
              or nil,
          })
        end
      end
    elseif next_item and is_step_already_committed(next_item) then
      table.insert(step_outcomes, {
        step_id = step_id,
        status = "already_committed",
      })
    end
  end

  return {
    step_commits = next_step_commits,
    step_outcomes = step_outcomes,
    pending_events = pending_events,
    clear_baselines = clear_baselines,
    last_step_commit = last_step_commit_res,
    any_git_committed = any_git_committed,
  }
end

local function compute_pr_report_update(th, stored, next_step_commits)
  local next_pr_history = vim.deepcopy(th.plan_pr_report_history or {})
  local next_pr_report = th.plan_pr_report and vim.deepcopy(th.plan_pr_report) or nil
  local emit_pr_report_ready = false

  if thread_plan_pr_report.is_plan_complete(stored) then
    if
      type(next_pr_report) == "table"
      and next_pr_report.completed == true
      and next_pr_report.plan_revision ~= stored.revision
    then
      archive_completed_report(next_pr_history, next_pr_report)
    end
    local report = thread_plan_pr_report.build({
      id = th.id,
      plan = stored,
      step_commits = next_step_commits,
    })
    if report then
      next_pr_report = vim.deepcopy(report)
      emit_pr_report_ready = true
    end
  elseif type(next_pr_report) == "table" and next_pr_report.completed == true then
    archive_completed_report(next_pr_history, next_pr_report)
    next_pr_report = nil
  end

  return next_pr_report, next_pr_history, emit_pr_report_ready
end

local function persist_transition(
  th,
  stored,
  settlement,
  next_pr_report,
  next_pr_history,
  writable,
  hooks
)
  local snap_plan = th.plan
  local snap_commits = th.step_commits
  local snap_report = th.plan_pr_report
  local snap_history = th.plan_pr_report_history
  local snap_last_commit = th.last_step_commit

  th.plan = stored
  th.step_commits = settlement.step_commits
  if writable then
    th.plan_pr_report = next_pr_report
    th.plan_pr_report_history = next_pr_history
  end
  th.last_step_commit = settlement.last_step_commit

  local ok_save, save_err = hooks.on_persist(th.ws_id)
  if not ok_save then
    -- Roll back thread state while preserving baseline.committed_entry so retry avoids
    -- double-committing.
    th.plan = snap_plan
    th.step_commits = snap_commits
    th.plan_pr_report = snap_report
    th.plan_pr_report_history = snap_history
    th.last_step_commit = snap_last_commit
    return false, save_err
  end
  return true, nil
end

local function clear_settled_baselines(
  thread_id,
  clear_baselines,
  completed_ids,
  exited_ids,
  reopened_ids
)
  for step_id in pairs(clear_baselines) do
    thread_step_commit.clear_baseline(thread_id, step_id)
    thread_step_commit.clear_baseline_missing(thread_id, step_id)
  end
  for _, step_id in ipairs(completed_ids) do
    thread_step_commit.clear_baseline_missing(thread_id, step_id)
  end
  for _, step_id in ipairs(exited_ids) do
    thread_step_commit.clear_baseline(thread_id, step_id)
    thread_step_commit.clear_baseline_missing(thread_id, step_id)
  end
  for step_id in pairs(reopened_ids) do
    thread_step_commit.clear_baseline(thread_id, step_id)
    thread_step_commit.clear_baseline_missing(thread_id, step_id)
  end
end

local function capture_started_baselines(
  th,
  started_ids,
  next_items,
  writable,
  ws_threads,
  run_id,
  now
)
  local started_baselines = {}
  for _, step_id in ipairs(started_ids) do
    thread_step_commit.clear_baseline_missing(th.id, step_id)
    if writable and is_auto_commit_enabled() then
      local next_item = next_items[step_id]
      local latest = next_item and next_item.steps and next_item.steps[#next_item.steps] or nil
      local baseline = thread_step_commit.begin_step_baseline(th.ws_id, th.id, step_id, {
        step_revision = latest and latest.revision or nil,
        threads = ws_threads,
        run_id = run_id,
        now = now,
      })
      if baseline then
        started_baselines[step_id] = baseline
      end
    end
  end
  return started_baselines
end

local function emit_transition_events(
  th,
  stored,
  spec,
  settlement,
  next_pr_report,
  emit_pr_report_ready,
  hooks
)
  hooks.on_event({
    type = "plan_changed",
    thread_id = th.id,
    revision = stored.revision,
    source = spec.source,
  })
  for _, ev in ipairs(settlement.pending_events) do
    hooks.on_event(ev)
  end
  if settlement.any_git_committed then
    workspace.refresh_status_async(th.ws_id)
  end
  if emit_pr_report_ready and next_pr_report then
    hooks.on_event({
      type = "plan_pr_report_ready",
      thread_id = th.id,
      revision = next_pr_report.plan_revision,
    })
  end
end

--- Execute a unified Plan transition across all Plan mutation entry points.
---@param th table
---@param spec PidePlanTransitionSpec
---@param hooks PidePlanTransitionHooks
---@return table result, string|nil err
function M.execute(th, spec, hooks)
  if type(th) ~= "table" then
    return { ok = false, code = "invalid_thread", message = "invalid thread" }, "invalid thread"
  end
  if type(spec) ~= "table" or type(spec.candidate_plan) ~= "table" then
    return { ok = false, code = "invalid_plan", message = "plan must be a table" },
      "plan must be a table"
  end

  local now = spec.now ~= nil and spec.now or os.time()
  local raw_prev = spec.old_plan ~= nil and spec.old_plan or th.plan
  local prev_plan = raw_prev ~= nil and thread_plan.normalize(raw_prev) or nil
  local prev_rev = prev_plan and prev_plan.revision or 0

  if spec.expected_revision ~= nil and spec.expected_revision ~= prev_rev then
    local msg = string.format(
      "plan revision conflict: expected %s, current is %d",
      tostring(spec.expected_revision),
      prev_rev
    )
    return {
      ok = false,
      code = "revision_conflict",
      message = msg,
      expected_revision = spec.expected_revision,
      current_revision = prev_rev,
    },
      msg
  end

  local candidate = thread_plan.clone(spec.candidate_plan)
  local reopened_ids, new_step_rev_ids, reopen_err =
    normalize_reopened_steps(prev_plan, candidate, now)
  if reopen_err then
    return {
      ok = false,
      code = thread_plan.classify_validation_error(reopen_err),
      message = reopen_err,
      expected_revision = spec.expected_revision,
      current_revision = prev_rev,
    },
      reopen_err
  end

  local stored, prep_err = thread_plan.prepare_update(raw_prev, candidate, {
    expected_revision = spec.expected_revision,
    updated_at = spec.updated_at ~= nil and spec.updated_at or now,
  })
  if not stored then
    return {
      ok = false,
      code = thread_plan.classify_validation_error(prep_err),
      message = prep_err,
      expected_revision = spec.expected_revision,
      current_revision = prev_rev,
    },
      prep_err
  end

  local completed_id_changed = false
  if util.non_empty(spec.completed_step_id) then
    local old_c = prev_plan and thread_plan.find_item(prev_plan, spec.completed_step_id) or nil
    local old_s = old_c and old_c.steps and old_c.steps[#old_c.steps] or nil
    local has_pending_baseline = thread_step_commit.get_baseline(th.id, spec.completed_step_id)
      ~= nil
    if not old_s or old_s.status ~= "done" or has_pending_baseline then
      completed_id_changed = true
    end
  end

  if
    prev_plan ~= nil
    and thread_plan.is_structured(raw_prev)
    and thread_plan.plans_equal(prev_plan, stored)
    and not completed_id_changed
  then
    local noop_res = {
      ok = true,
      idempotent = true,
      changed = false,
      source = spec.source,
      previous_revision = prev_rev,
      revision = prev_rev,
      plan = thread_plan.clone(prev_plan),
      doc_synced = false,
      step_outcomes = {},
      started_baselines = {},
      reopened_steps = {},
      pr_report = th.plan_pr_report and vim.deepcopy(th.plan_pr_report) or nil,
      plan_result = {
        ok = true,
        idempotent = true,
        changed = false,
        previous_revision = prev_rev,
        revision = prev_rev,
        step_outcomes = {},
      },
      queue_resync = {
        status = "skipped",
        reason = "idempotent",
      },
    }
    th.last_plan_transition = vim.deepcopy(noop_res)
    return noop_res, nil
  end

  local prev_items = collect_plan_items_by_id(prev_plan)
  local next_items = collect_plan_items_by_id(stored)
  local completed_ids, exited_ids, started_ids = partition_step_transitions(
    prev_items,
    next_items,
    completed_id_changed,
    spec.completed_step_id,
    reopened_ids,
    new_step_rev_ids
  )

  local ws = workspace.get(th.ws_id)
  local writable = ws ~= nil
    and not workspace.is_read_only(ws)
    and not thread_store.is_workspace_read_only(th.ws_id)
  -- Patches and callers can never override disabled plans.auto_commit.
  local auto_commit_allowed = writable
    and is_auto_commit_enabled()
    and (spec.allow_auto_commit ~= false)

  local ws_threads = hooks.threads_in_workspace and hooks.threads_in_workspace(th.ws_id) or {}
  local run_id = hooks.resolve_run_id and hooks.resolve_run_id(th.id) or util.non_empty(th.run_id)

  local settlement = settle_completed_steps(
    th,
    stored,
    completed_ids,
    next_items,
    auto_commit_allowed,
    ws_threads,
    run_id,
    now
  )
  local next_pr_report, next_pr_history, emit_pr_report_ready =
    compute_pr_report_update(th, stored, settlement.step_commits)

  local ok_save, save_err =
    persist_transition(th, stored, settlement, next_pr_report, next_pr_history, writable, hooks)
  if not ok_save then
    return {
      ok = false,
      code = "persist_failed",
      message = save_err,
      step_outcomes = settlement.step_outcomes,
      plan_result = {
        ok = false,
        code = "persist_failed",
        message = save_err,
        step_outcomes = vim.deepcopy(settlement.step_outcomes),
      },
      queue_resync = {
        status = "skipped",
        reason = "persist_failed",
      },
    },
      save_err
  end

  clear_settled_baselines(
    th.id,
    settlement.clear_baselines,
    completed_ids,
    exited_ids,
    reopened_ids
  )
  local started_baselines =
    capture_started_baselines(th, started_ids, next_items, writable, ws_threads, run_id, now)
  emit_transition_events(th, stored, spec, settlement, next_pr_report, emit_pr_report_ready, hooks)

  local doc_synced = false
  if
    spec.sync_doc == true
    or (spec.auto_sync_doc == true and spec.sync_doc ~= false and has_synced_plan_doc(th))
  then
    local synced = thread_plan_doc.sync(th, hooks.on_persist, hooks.on_event)
    doc_synced = synced ~= nil and synced.updated == true
  end

  local queue_resync = { status = "skipped", reason = "no_hook" }
  if type(hooks.on_queue_resync) == "function" then
    queue_resync = hooks.on_queue_resync(th) or { status = "skipped", reason = "no_active_items" }
  end

  local result = {
    ok = true,
    idempotent = false,
    changed = true,
    source = spec.source,
    previous_revision = prev_rev,
    revision = stored.revision,
    plan = thread_plan.clone(th.plan),
    doc_synced = doc_synced,
    step_outcomes = settlement.step_outcomes,
    started_baselines = started_baselines,
    reopened_steps = reopened_ids,
    pr_report = next_pr_report and vim.deepcopy(next_pr_report) or nil,
    plan_result = {
      ok = true,
      idempotent = false,
      changed = true,
      previous_revision = prev_rev,
      revision = stored.revision,
      step_outcomes = vim.deepcopy(settlement.step_outcomes),
    },
    queue_resync = queue_resync,
  }
  th.last_plan_transition = vim.deepcopy(result)
  return result, nil
end

return M
