--- Async PR/CI status cache, target identity verification, badge formatter, and explicit Watch.
local config = require("pide.config")
local pr_gh = require("pide.pr.gh")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local uv = vim.uv

local DEFAULT_WATCH_INTERVAL_MS = 30000
local DEFAULT_MAX_WATCH_FAILURES = 3

local entries = {}
local watches = {}
local gen_seq = 0
local reset_epoch = 0
local settings = nil
local status_augroup = nil
local ws_event_unsub = nil
local event_emitter = util.new_emitter()

---@return integer
local function next_gen()
  gen_seq = gen_seq + 1
  return gen_seq
end

---@param timer any
local function close_timer(timer)
  if timer and not timer:is_closing() then
    pcall(timer.stop, timer)
    pcall(timer.close, timer)
  end
end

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

---@param ws table|nil
---@return boolean
local function is_workspace_open(ws)
  return type(ws) == "table"
    and not ws.archived
    and type(ws.root) == "string"
    and ws.root ~= ""
    and ws.store ~= nil
    and ws.store.closed ~= true
end

---@param target table|nil
---@return table|nil
local function copy_target(target)
  if type(target) ~= "table" then
    return nil
  end
  return {
    ws_id = target.ws_id,
    root = target.root,
    project_id = target.project_id,
    remote = target.remote,
    remote_url = target.remote_url,
    repo = target.repo,
    branch = target.branch,
    pr_number = target.pr_number,
    head_sha = target.head_sha,
    local_head_sha = target.local_head_sha,
  }
end

---@param pr table|nil
---@return table|nil
local function copy_pr(pr)
  if type(pr) ~= "table" then
    return nil
  end
  return {
    number = pr.number,
    url = pr.url,
    title = pr.title,
    body = pr.body,
    state = pr.state,
    draft = pr.draft,
    is_draft = pr.is_draft == true,
    review_decision = pr.review_decision,
    merge_state_status = pr.merge_state_status,
    head_ref = pr.head_ref,
    head_sha = pr.head_sha,
    head_repo = pr.head_repo,
    base_ref = pr.base_ref,
    base_sha = pr.base_sha,
    base_repo = pr.base_repo,
    repo = pr.repo,
    merged_at = pr.merged_at,
    closed_at = pr.closed_at,
    additions = pr.additions,
    deletions = pr.deletions,
    changed_files = pr.changed_files,
  }
end

---@return table
local function make_unknown_checks()
  return {
    state = "unknown",
    total = 0,
    passed = 0,
    failed = 0,
    pending = 0,
    skipped = 0,
    cancelled = 0,
    items = {},
  }
end

---@param checks table|nil
---@return table|nil
local function copy_checks(checks)
  if type(checks) ~= "table" then
    return nil
  end
  return {
    state = checks.state,
    total = checks.total or 0,
    passed = checks.passed or 0,
    failed = checks.failed or 0,
    pending = checks.pending or 0,
    skipped = checks.skipped or 0,
    cancelled = checks.cancelled or 0,
    items = vim.deepcopy(checks.items or {}),
  }
end

---@param ws_id string
---@return boolean
local function is_ws_watching(ws_id)
  local w = ws_id and watches[ws_id] or nil
  return w ~= nil and w.active == true
end

---@param ws table
---@return table
local function make_unknown_snapshot(ws)
  return {
    ws_id = ws.id,
    status = "unknown",
    target = {
      ws_id = ws.id,
      root = util.normalize_path(ws.root),
      project_id = util.non_empty(ws.project_id) and util.normalize_path(ws.project_id) or nil,
      remote = nil,
      remote_url = nil,
      repo = nil,
      branch = util.non_empty(ws.branch),
      pr_number = nil,
      head_sha = nil,
      local_head_sha = nil,
    },
    pr = nil,
    checks = nil,
    sampled_at = nil,
    sampled_at_ms = nil,
    stale = false,
    error = nil,
    error_kind = nil,
    watching = is_ws_watching(ws.id),
  }
end

---@param snap table|nil
---@param watching_override? boolean
---@return table|nil
local function copy_snapshot(snap, watching_override)
  if type(snap) ~= "table" then
    return nil
  end
  return {
    ws_id = snap.ws_id,
    status = snap.status,
    target = copy_target(snap.target),
    pr = copy_pr(snap.pr),
    checks = copy_checks(snap.checks),
    sampled_at = snap.sampled_at,
    sampled_at_ms = snap.sampled_at_ms,
    stale = snap.stale == true,
    error = snap.error,
    error_kind = snap.error_kind,
    watching = watching_override ~= nil and watching_override or (snap.watching == true),
  }
end

---@param a table|nil
---@param b table|nil
---@return boolean
local function checks_equal(a, b)
  if (a == nil) ~= (b == nil) then
    return false
  end
  if a == nil then
    return true
  end
  return a.state == b.state
    and a.total == b.total
    and a.passed == b.passed
    and a.failed == b.failed
    and a.pending == b.pending
    and a.skipped == b.skipped
    and a.cancelled == b.cancelled
    and vim.deep_equal(a.items or {}, b.items or {})
end

---@param a table|nil
---@param b table|nil
---@return boolean
local function snapshot_changed(a, b)
  if (a == nil) ~= (b == nil) then
    return true
  end
  if a == nil then
    return false
  end
  if
    a.status ~= b.status
    or a.stale ~= b.stale
    or a.error ~= b.error
    or a.error_kind ~= b.error_kind
    or a.watching ~= b.watching
  then
    return true
  end
  if not vim.deep_equal(a.target, b.target) then
    return true
  end
  if not vim.deep_equal(a.pr, b.pr) then
    return true
  end
  return not checks_equal(a.checks, b.checks)
end

---@param job table|nil
local function cancel_job(job)
  if not job then
    return
  end
  job.cancelled = true
  job.finished = true
  local fn = job.cancel
  job.cancel = nil
  if type(fn) == "function" then
    pcall(fn)
  end
end

---@param ws table
---@param opts? { remote?: string, repo?: string, pr_number?: integer }
---@return table
local function resolve_live_target(ws, opts)
  opts = opts or {}
  local cwd = util.normalize_path(ws.root)

  local rev_out = util.run_git(cwd, { "rev-parse", "HEAD", "--abbrev-ref", "HEAD" })
  local branch = "HEAD"
  local head_sha = nil
  if type(rev_out) == "string" and rev_out ~= "" then
    local lines = vim.split(vim.trim(rev_out), "\n", { plain = true })
    head_sha = util.non_empty(lines[1] and vim.trim(lines[1]) or nil)
    branch = util.non_empty(lines[2] and vim.trim(lines[2]) or nil) or "HEAD"
  end

  local remote, remote_url = util.read_git_remote(cwd, branch, opts.remote)
  local repo = util.non_empty(opts.repo) or util.parse_repo_slug(remote_url)

  return {
    ws_id = ws.id,
    root = cwd,
    project_id = util.non_empty(ws.project_id) and util.normalize_path(ws.project_id) or nil,
    remote = remote,
    remote_url = remote_url,
    repo = repo,
    branch = branch,
    pr_number = tonumber(opts.pr_number),
    head_sha = head_sha,
    local_head_sha = head_sha,
  }
end

---@param a table|nil
---@param b table|nil
---@param opts? { check_head_sha?: boolean, check_pr_number?: boolean }
---@return boolean
local function same_target(a, b, opts)
  opts = opts or {}
  if type(a) ~= "table" or type(b) ~= "table" then
    return false
  end
  if a.ws_id ~= b.ws_id then
    return false
  end
  if not a.root or not b.root or not util.path_eq(a.root, b.root) then
    return false
  end
  if a.remote ~= b.remote then
    return false
  end
  if not util.remote_url_eq(a.remote_url, b.remote_url) then
    return false
  end
  if not ci_eq(a.repo, b.repo) then
    return false
  end
  if a.branch ~= b.branch then
    return false
  end
  if opts.check_head_sha ~= false and not ci_eq(a.local_head_sha, b.local_head_sha) then
    return false
  end
  if opts.check_pr_number == true and a.pr_number ~= b.pr_number then
    return false
  end
  return true
end

---@param ws_id? string
---@return string|nil
local function resolve_ws_id(ws_id)
  if ws_id ~= nil then
    return type(ws_id) == "string" and util.non_empty(vim.trim(ws_id)) or nil
  end
  local cur = workspace.current()
  return cur and cur.id or nil
end

---@param ws table
---@return table
local function ensure_entry(ws)
  local norm_root = util.normalize_path(ws.root)
  local existing = entries[ws.id]
  if existing then
    if existing.ws == ws and util.path_eq(existing.root, norm_root) then
      return existing
    end
    existing.gen = next_gen()
    cancel_job(existing.in_flight)
    existing.in_flight = nil
  end
  local created = {
    ws = ws,
    root = norm_root,
    gen = next_gen(),
    in_flight = nil,
    snapshot = nil,
    query_target = nil,
  }
  entries[ws.id] = created
  return created
end

---@param ws_id string
---@param reason string
---@param err_msg? string
---@return boolean
local function stop_watch_internal(ws_id, reason, err_msg)
  local watch = watches[ws_id]
  if not watch then
    return false
  end
  watches[ws_id] = nil
  watch.active = false
  close_timer(watch.timer)
  watch.timer = nil

  local entry = entries[ws_id]
  if entry and entry.in_flight then
    local old = entry.in_flight
    entry.in_flight = nil
    entry.gen = next_gen()
    cancel_job(old)
  end

  local snap = nil
  if entry and entry.snapshot then
    entry.snapshot.watching = false
    snap = copy_snapshot(entry.snapshot, false)
  else
    local ws = workspace.get(ws_id) or watch.ws
    if ws then
      snap = make_unknown_snapshot(ws)
      snap.watching = false
    end
  end

  event_emitter.emit({
    type = "pr_watch_stopped",
    ws_id = ws_id,
    target = copy_target(watch.confirmed_target or watch.query_target),
    status = snap,
    reason = reason,
    error = err_msg,
  })
  return true
end

---@param ws_id string
---@param live table|nil
local function stop_watch_if_target_drifted(ws_id, live)
  local watch = watches[ws_id]
  if watch and watch.active and live then
    if not same_target(watch.query_target, live, { check_head_sha = false }) then
      stop_watch_internal(ws_id, "target_switched")
    end
  end
end

---@param ws_id string
local function clear_entry(ws_id)
  local entry = entries[ws_id]
  if not entry then
    return
  end
  entry.gen = next_gen()
  entries[ws_id] = nil
  local old = entry.in_flight
  entry.in_flight = nil
  cancel_job(old)
end

---@param reason string
local function shutdown_all(reason)
  local watch_ids = {}
  for ws_id in pairs(watches) do
    table.insert(watch_ids, ws_id)
  end
  for _, ws_id in ipairs(watch_ids) do
    stop_watch_internal(ws_id, reason)
  end
  for _, entry in pairs(entries) do
    if entry.in_flight then
      local old = entry.in_flight
      entry.in_flight = nil
      entry.gen = next_gen()
      cancel_job(old)
    end
  end
  pr_gh.cancel_all_async()
end

---@param ev table|nil
local function handle_workspace_event(ev)
  if type(ev) ~= "table" or not ev.ws_id then
    return
  end
  local ws_id = ev.ws_id
  if ev.type == "workspace_archived" then
    stop_watch_internal(ws_id, "target_switched")
    clear_entry(ws_id)
    return
  end
  if ev.type == "workspace_status_changed" and type(ev.status) == "table" then
    local next_branch = util.non_empty(ev.status.branch)
    if not next_branch then
      return
    end
    local ws = workspace.get(ws_id)
    local live_branch = nil
    local function confirm_live_branch()
      if live_branch ~= nil then
        return live_branch
      end
      if ws and is_workspace_open(ws) then
        local out = util.run_git(ws.root, { "symbolic-ref", "--quiet", "--short", "HEAD" })
        live_branch = util.non_empty(out and vim.trim(out) or nil) or "HEAD"
      else
        live_branch = next_branch
      end
      return live_branch
    end

    local watch = watches[ws_id]
    if
      watch
      and watch.query_target
      and watch.query_target.branch
      and watch.query_target.branch ~= next_branch
      and confirm_live_branch() ~= watch.query_target.branch
    then
      stop_watch_internal(ws_id, "target_switched")
    end
    local entry = entries[ws_id]
    if entry then
      local cached_branch = (entry.query_target and entry.query_target.branch)
        or (entry.snapshot and entry.snapshot.target and entry.snapshot.target.branch)
      if
        cached_branch
        and cached_branch ~= next_branch
        and confirm_live_branch() ~= cached_branch
      then
        entry.gen = next_gen()
        if entry.in_flight then
          local old = entry.in_flight
          entry.in_flight = nil
          cancel_job(old)
        end
        entry.snapshot = nil
        entry.query_target = nil
        entry.ws_branch_at_sample = nil
        if ws then
          local unknown = make_unknown_snapshot(ws)
          unknown.target.branch = confirm_live_branch()
          event_emitter.emit({
            type = "pr_status_changed",
            ws_id = ws_id,
            target = copy_target(unknown.target),
            status = copy_snapshot(unknown),
          })
        end
      end
    end
  end
end

local function ensure_hooks()
  if not status_augroup then
    status_augroup = vim.api.nvim_create_augroup("PidePrStatus", { clear = true })
    vim.api.nvim_create_autocmd("VimLeavePre", {
      group = status_augroup,
      callback = function()
        shutdown_all("exit")
      end,
    })
  end
  if not ws_event_unsub then
    ws_event_unsub = workspace.on_event(handle_workspace_event)
  end
end

---@return integer
local function default_watch_interval_ms()
  if type(settings) == "table" and tonumber(settings.watch_interval_ms) then
    return tonumber(settings.watch_interval_ms)
  end
  local cfg = config.get()
  local configured = type(cfg) == "table"
      and type(cfg.pr) == "table"
      and tonumber(cfg.pr.watch_interval_ms)
    or nil
  return configured or DEFAULT_WATCH_INTERVAL_MS
end

---@return integer
local function default_max_watch_failures()
  if type(settings) == "table" and tonumber(settings.max_watch_failures) then
    return tonumber(settings.max_watch_failures)
  end
  return DEFAULT_MAX_WATCH_FAILURES
end

---@param job table
---@return boolean, table|nil
local function validate_live_job(job)
  if job.cancelled or job.reset_epoch ~= reset_epoch then
    return false, nil
  end
  local ws = workspace.get(job.ws_id)
  if not ws or ws ~= job.ws or not is_workspace_open(ws) then
    return false, nil
  end
  if not util.path_eq(util.normalize_path(ws.root), job.root) then
    return false, nil
  end
  local entry = entries[job.ws_id]
  if not entry or entry.gen ~= job.gen then
    return false, nil
  end
  local live = resolve_live_target(ws, {
    remote = job.explicit_remote,
    repo = job.explicit_repo,
    pr_number = job.expected_pr_number,
  })
  if not same_target(job.target, live, { check_head_sha = true, check_pr_number = true }) then
    return false, live
  end
  return true, live
end

---@param job table
---@param live table
---@param pr table
---@return boolean
local function validate_pr_identity(job, live, pr)
  if type(pr) ~= "table" then
    return false
  end
  if util.non_empty(pr.head_ref) and util.non_empty(live.branch) and live.branch ~= "HEAD" then
    if pr.head_ref ~= live.branch then
      return false
    end
  end
  if util.non_empty(pr.base_repo) and util.non_empty(live.repo) then
    if not ci_eq(pr.base_repo, live.repo) then
      return false
    end
  end
  if
    job.expected_pr_number ~= nil and (pr.number == nil or pr.number ~= job.expected_pr_number)
  then
    return false
  end
  if
    job.expected_head_sha ~= nil
    and (not util.non_empty(pr.head_sha) or not ci_eq(pr.head_sha, job.expected_head_sha))
  then
    return false
  end
  return true
end

---@param callbacks fun[]
---@param snap table|nil
---@param ev table|nil
local function notify_callbacks(callbacks, snap, ev)
  for _, cb in ipairs(callbacks or {}) do
    if type(cb) == "function" then
      pcall(cb, copy_snapshot(snap), ev)
    end
  end
end

---@param ws_id string
---@param ok boolean
---@param next_snap table
---@param err_msg? string
local function evaluate_watch_after_refresh(ws_id, ok, next_snap, err_msg)
  local watch = watches[ws_id]
  if not watch or not watch.active then
    return
  end

  if not ok then
    watch.consecutive_failures = watch.consecutive_failures + 1
    if watch.consecutive_failures >= watch.max_failures then
      stop_watch_internal(ws_id, "consecutive_failures", err_msg)
    end
    return
  end

  watch.consecutive_failures = 0

  if next_snap.status == "no_pr" then
    stop_watch_internal(ws_id, "no_pr")
    return
  end

  local pr = next_snap.pr
  if not pr then
    return
  end

  if watch.confirmed_target.pr_number == nil and pr.number ~= nil then
    watch.confirmed_target.pr_number = pr.number
    watch.confirmed_target.repo = watch.confirmed_target.repo or pr.base_repo
    watch.confirmed_target.head_sha = pr.head_sha or watch.confirmed_target.head_sha
  elseif
    watch.confirmed_target.pr_number ~= nil
    and pr.number ~= nil
    and pr.number ~= watch.confirmed_target.pr_number
  then
    stop_watch_internal(ws_id, "target_switched")
    return
  elseif
    util.non_empty(watch.confirmed_target.repo)
    and util.non_empty(pr.base_repo)
    and not ci_eq(watch.confirmed_target.repo, pr.base_repo)
  then
    stop_watch_internal(ws_id, "target_switched")
    return
  end

  if pr.state == "MERGED" then
    stop_watch_internal(ws_id, "pr_merged")
    return
  end
  if pr.state == "CLOSED" then
    stop_watch_internal(ws_id, "pr_closed")
    return
  end
  if next_snap.checks and next_snap.checks.state ~= "unknown" and next_snap.checks.pending == 0 then
    stop_watch_internal(ws_id, "checks_terminal")
  end
end

---@class PidePrJobOutcome
---@field ok boolean
---@field kind "ready"|"no_pr"|"error"
---@field pr? table
---@field checks? table
---@field error? string
---@field error_kind? string

---@param job table
---@param outcome PidePrJobOutcome
local function complete_job(job, outcome)
  if job.finished or job.cancelled then
    return
  end
  job.finished = true
  job.cancel = nil

  local entry = entries[job.ws_id]
  if entry and entry.in_flight == job then
    entry.in_flight = nil
  end

  local valid, live = validate_live_job(job)
  if not valid then
    stop_watch_if_target_drifted(job.ws_id, live)
    return
  end

  local ws = workspace.get(job.ws_id)
  if outcome.kind == "ready" then
    if not validate_pr_identity(job, live, outcome.pr) then
      return
    end
  end

  local prev = (
    entry.snapshot
    and entry.query_target
    and same_target(entry.query_target, live, { check_head_sha = false, check_pr_number = true })
  )
      and entry.snapshot
    or make_unknown_snapshot(ws)

  local next_snap
  local refresh_ok = outcome.ok == true
  local now_s = os.time()
  local now_ms = uv.now()

  if outcome.kind == "ready" then
    local confirmed_target = copy_target(live)
    confirmed_target.repo = confirmed_target.repo or outcome.pr.base_repo
    confirmed_target.pr_number = outcome.pr.number
    confirmed_target.head_sha = outcome.pr.head_sha or confirmed_target.local_head_sha

    next_snap = {
      ws_id = ws.id,
      status = "ready",
      target = confirmed_target,
      pr = copy_pr(outcome.pr),
      checks = copy_checks(outcome.checks),
      sampled_at = now_s,
      sampled_at_ms = now_ms,
      stale = outcome.error ~= nil,
      error = outcome.error,
      error_kind = outcome.error_kind,
      watching = is_ws_watching(ws.id),
    }
    entry.query_target = copy_target(live)
  elseif outcome.kind == "no_pr" then
    local confirmed_target = copy_target(live)
    confirmed_target.pr_number = nil
    next_snap = {
      ws_id = ws.id,
      status = "no_pr",
      target = confirmed_target,
      pr = nil,
      checks = nil,
      sampled_at = now_s,
      sampled_at_ms = now_ms,
      stale = false,
      error = nil,
      error_kind = nil,
      watching = is_ws_watching(ws.id),
    }
    entry.query_target = copy_target(live)
  else
    next_snap = copy_snapshot(prev, is_ws_watching(ws.id))
    next_snap.sampled_at_ms = prev.sampled_at_ms
    next_snap.stale = true
    next_snap.error = outcome.error or "PR status refresh failed"
    next_snap.error_kind = outcome.error_kind or "command_failed"
    if not entry.query_target then
      next_snap.target = copy_target(live)
      entry.query_target = copy_target(live)
    end
  end

  local changed = snapshot_changed(entry.snapshot, next_snap)
  entry.snapshot = next_snap
  entry.ws_branch_at_sample = util.non_empty(ws.branch)

  local ev = {
    type = "pr_status_changed",
    ws_id = ws.id,
    target = copy_target(next_snap.target),
    status = copy_snapshot(next_snap),
  }
  if changed then
    event_emitter.emit(ev)
  end

  notify_callbacks(job.callbacks, next_snap, ev)
  evaluate_watch_after_refresh(ws.id, refresh_ok, next_snap, outcome.error)
end

---@param ws table
---@param entry table
---@param live table
---@param opts table
---@return table job
local function start_job(ws, entry, live, opts)
  entry.gen = next_gen()
  local job = {
    ws_id = ws.id,
    ws = ws,
    root = live.root,
    target = copy_target(live),
    explicit_remote = util.non_empty(opts.remote),
    explicit_repo = util.non_empty(opts.repo),
    expected_pr_number = tonumber(opts.pr_number),
    expected_head_sha = util.non_empty(opts.expected_head_sha),
    gen = entry.gen,
    reset_epoch = reset_epoch,
    callbacks = {},
    cancel = nil,
    cancelled = false,
    finished = false,
  }
  if type(opts.on_done) == "function" then
    table.insert(job.callbacks, opts.on_done)
  end
  entry.in_flight = job

  local query_ref = job.expected_pr_number and tostring(job.expected_pr_number) or live.branch
  local view_cancel = pr_gh.pr_view_async(
    live.root,
    query_ref,
    { repo = live.repo, timeout_ms = opts.timeout_ms },
    function(view_res)
      if job.finished or job.cancelled then
        return
      end
      job.cancel = nil

      if not view_res.ok then
        if view_res.error_kind == "no_pr" then
          complete_job(job, { ok = true, kind = "no_pr" })
          return
        end
        complete_job(job, {
          ok = false,
          kind = "error",
          error = view_res.error,
          error_kind = view_res.error_kind,
        })
        return
      end

      local pr = view_res.pr
      local need_checks_call = pr.state == "OPEN"
        and opts.fetch_checks ~= false
        and (opts.detailed_checks == true or pr.status_check_rollup == nil)

      if not need_checks_call then
        local checks = pr.status_check_rollup
        if not checks and pr.state == "OPEN" then
          checks = make_unknown_checks()
        end
        complete_job(job, {
          ok = true,
          kind = "ready",
          pr = pr,
          checks = checks,
        })
        return
      end

      local valid_mid, live_mid = validate_live_job(job)
      if not valid_mid or not validate_pr_identity(job, live_mid, pr) then
        job.finished = true
        job.cancel = nil
        local cur_entry = entries[job.ws_id]
        if cur_entry and cur_entry.in_flight == job then
          cur_entry.in_flight = nil
        end
        stop_watch_if_target_drifted(job.ws_id, live_mid)
        return
      end

      local checks_ref = pr.number or pr.url or query_ref
      local checks_cancel = pr_gh.pr_checks_async(
        live.root,
        checks_ref,
        { repo = pr.base_repo or live.repo, timeout_ms = opts.timeout_ms },
        function(checks_res)
          if job.finished or job.cancelled then
            return
          end
          job.cancel = nil
          if not checks_res.ok then
            complete_job(job, {
              ok = false,
              kind = "ready",
              pr = pr,
              checks = make_unknown_checks(),
              error = checks_res.error,
              error_kind = checks_res.error_kind,
            })
            return
          end
          complete_job(job, {
            ok = true,
            kind = "ready",
            pr = pr,
            checks = checks_res.checks,
          })
        end
      )
      if job.cancelled or job.finished then
        if type(checks_cancel) == "function" then
          pcall(checks_cancel)
        end
      else
        job.cancel = checks_cancel
      end
    end
  )
  if job.cancelled or job.finished then
    if type(view_cancel) == "function" then
      pcall(view_cancel)
    end
  else
    job.cancel = view_cancel
  end

  return job
end

---@param opts? table
---@return table
function M.setup(opts)
  settings = type(opts) == "table" and vim.deepcopy(opts) or {}
  ensure_hooks()
  return vim.deepcopy(settings)
end

---@class PidePrRefreshOpts
---@field force? boolean
---@field max_age_ms? integer
---@field remote? string
---@field repo? string
---@field pr_number? integer
---@field expected_head_sha? string
---@field fetch_checks? boolean
---@field detailed_checks? boolean
---@field timeout_ms? integer
---@field on_done? fun(status: table, ev: table)

---@class PidePrRefreshStartResult
---@field started boolean
---@field coalesced boolean
---@field cached boolean
---@field ws_id string|nil
---@field target table|nil
---@field error string|nil

---@param ws_id? string
---@param opts? PidePrRefreshOpts
---@return PidePrRefreshStartResult
function M.refresh_status(ws_id, opts)
  opts = type(opts) == "table" and opts or {}
  ensure_hooks()

  local ws, ws_err = workspace.resolve(ws_id)
  if not ws then
    return {
      started = false,
      coalesced = false,
      cached = false,
      ws_id = ws_id,
      target = nil,
      error = ws_err or "no active workspace",
    }
  end

  local live = opts._live_target
    or resolve_live_target(ws, {
      remote = opts.remote,
      repo = opts.repo,
      pr_number = opts.pr_number,
    })
  if live.branch == "HEAD" and not live.pr_number then
    return {
      started = false,
      coalesced = false,
      cached = false,
      ws_id = ws.id,
      target = copy_target(live),
      error = "detached_head",
    }
  end

  local entry = ensure_entry(ws)

  if
    entry.query_target
    and not same_target(entry.query_target, live, {
      check_head_sha = false,
      check_pr_number = true,
    })
  then
    entry.snapshot = nil
    entry.query_target = nil
  end

  local max_age_ms = tonumber(opts.max_age_ms)
  if
    opts.force ~= true
    and max_age_ms
    and max_age_ms > 0
    and entry.snapshot
    and entry.snapshot.status ~= "unknown"
    and not entry.snapshot.stale
    and entry.snapshot.sampled_at_ms
    and entry.query_target
    and same_target(entry.query_target, live, { check_head_sha = true, check_pr_number = true })
    and (uv.now() - entry.snapshot.sampled_at_ms) < max_age_ms
  then
    local snap = copy_snapshot(entry.snapshot, is_ws_watching(ws.id))
    if type(opts.on_done) == "function" then
      local ev = {
        type = "pr_status_changed",
        ws_id = ws.id,
        target = copy_target(snap.target),
        status = copy_snapshot(snap),
      }
      vim.schedule(function()
        pcall(opts.on_done, snap, ev)
      end)
    end
    return {
      started = false,
      coalesced = false,
      cached = true,
      ws_id = ws.id,
      target = copy_target(live),
      error = nil,
    }
  end

  if entry.in_flight then
    local same_in_flight = same_target(entry.in_flight.target, live, {
      check_head_sha = true,
      check_pr_number = true,
    })
    if same_in_flight and opts.force ~= true then
      if type(opts.on_done) == "function" then
        table.insert(entry.in_flight.callbacks, opts.on_done)
      end
      return {
        started = true,
        coalesced = true,
        cached = false,
        ws_id = ws.id,
        target = copy_target(live),
        error = nil,
      }
    end
    local old = entry.in_flight
    entry.in_flight = nil
    cancel_job(old)
  end

  start_job(ws, entry, live, opts)
  return {
    started = true,
    coalesced = false,
    cached = false,
    ws_id = ws.id,
    target = copy_target(live),
    error = nil,
  }
end

--- Apply a freshly re-read PR snapshot to the cache without starting Watch.
---@param ws_id? string
---@param pr table|nil
---@param opts? { remote?: string, repo?: string, pr_number?: integer, checks?: table }
---@return table|nil, boolean
function M.apply_fresh_pr(ws_id, pr, opts)
  opts = type(opts) == "table" and opts or {}
  ensure_hooks()
  if type(pr) ~= "table" then
    return nil, false
  end
  local ws = workspace.resolve(ws_id)
  if not ws or not is_workspace_open(ws) then
    return nil, false
  end

  local live = resolve_live_target(ws, {
    remote = opts.remote,
    repo = opts.repo,
    pr_number = opts.pr_number or pr.number,
  })
  local entry = ensure_entry(ws)
  if entry.in_flight then
    local old = entry.in_flight
    entry.in_flight = nil
    cancel_job(old)
  end
  entry.gen = next_gen()

  local check_job = {
    expected_pr_number = tonumber(opts.pr_number) or pr.number,
    expected_head_sha = nil,
  }
  if not validate_pr_identity(check_job, live, pr) then
    return nil, false
  end

  local confirmed_target = copy_target(live)
  confirmed_target.repo = confirmed_target.repo or pr.base_repo
  confirmed_target.pr_number = pr.number
  confirmed_target.head_sha = pr.head_sha or confirmed_target.local_head_sha

  local checks = opts.checks or pr.status_check_rollup
  if not checks and pr.state == "OPEN" then
    checks = make_unknown_checks()
  end

  local next_snap = {
    ws_id = ws.id,
    status = "ready",
    target = confirmed_target,
    pr = copy_pr(pr),
    checks = copy_checks(checks),
    sampled_at = os.time(),
    sampled_at_ms = uv.now(),
    stale = false,
    error = nil,
    error_kind = nil,
    watching = is_ws_watching(ws.id),
  }
  entry.query_target = copy_target(live)

  local changed = snapshot_changed(entry.snapshot, next_snap)
  entry.snapshot = next_snap
  entry.ws_branch_at_sample = util.non_empty(ws.branch)

  local ev = {
    type = "pr_status_changed",
    ws_id = ws.id,
    target = copy_target(next_snap.target),
    status = copy_snapshot(next_snap),
  }
  if changed then
    event_emitter.emit(ev)
  end
  evaluate_watch_after_refresh(ws.id, true, next_snap, nil)
  return copy_snapshot(next_snap), true
end

--- Pure cache-only read. Never spawns git or gh.
---@param ws_id? string
---@return table|nil, string|nil
function M.get_cached_status(ws_id)
  local ws, ws_err = workspace.resolve(ws_id, { allow_archived = true })
  if not ws then
    return nil, ws_err
  end
  local entry = entries[ws.id]
  if entry and entry.ws == ws and entry.snapshot then
    if util.path_eq(entry.root, util.normalize_path(ws.root)) then
      local cached_branch = (entry.query_target and entry.query_target.branch)
        or (entry.snapshot.target and entry.snapshot.target.branch)
      local ws_branch = util.non_empty(ws.branch)
      if
        not ws_branch
        or not cached_branch
        or ws_branch == cached_branch
        or (entry.ws_branch_at_sample ~= nil and ws_branch == entry.ws_branch_at_sample)
      then
        return copy_snapshot(entry.snapshot, is_ws_watching(ws.id)), nil
      end
    end
  end
  return make_unknown_snapshot(ws), nil
end

--- Pure cache-only Tabline badge formatter. Never spawns git or gh.
---@param ws_id? string
---@return string
function M.format_tabline_badge(ws_id)
  local st = M.get_cached_status(ws_id)
  if not st then
    return ""
  end

  local label
  if st.status == "unknown" then
    label = "PR --"
  elseif st.status == "no_pr" then
    label = "PR none"
  elseif st.pr then
    local prefix = st.pr.number and string.format("PR #%d", st.pr.number) or "PR"
    if st.pr.state == "MERGED" then
      label = prefix .. " Merged"
    elseif st.pr.state == "CLOSED" then
      label = prefix .. " Closed"
    else
      if st.pr.is_draft then
        prefix = prefix .. " Draft"
      end
      local checks_state = st.checks and st.checks.state or "unknown"
      local checks_label
      if checks_state == "none" then
        checks_label = "no checks"
      elseif checks_state == "pending" then
        checks_label = "CI pending"
      elseif checks_state == "failed" then
        checks_label = "CI failed"
      elseif checks_state == "passed" then
        checks_label = "CI passed"
      else
        checks_label = "CI unknown"
      end
      label = prefix .. " · " .. checks_label
    end
  else
    label = "PR --"
  end

  if st.watching then
    label = label .. " [watch]"
  end
  if st.stale then
    label = label .. " [stale]"
  end
  return label
end

---@class PidePrWatchOpts
---@field interval_ms? integer
---@field max_failures? integer
---@field immediate? boolean
---@field force? boolean
---@field remote? string
---@field repo? string
---@field pr_number? integer
---@field timeout_ms? integer

---@param ws_id? string
---@param opts? PidePrWatchOpts
---@return boolean, string|nil
function M.start_watch(ws_id, opts)
  opts = type(opts) == "table" and opts or {}
  ensure_hooks()

  local ws, ws_err = workspace.resolve(ws_id)
  if not ws then
    return false, ws_err or "no active workspace"
  end

  local live = resolve_live_target(ws, {
    remote = opts.remote,
    repo = opts.repo,
    pr_number = opts.pr_number,
  })
  if live.branch == "HEAD" and not live.pr_number then
    return false, "detached_head"
  end

  local interval_ms = tonumber(opts.interval_ms) or default_watch_interval_ms()
  if not interval_ms or interval_ms < 10 then
    return false, "invalid watch interval"
  end
  local max_failures = tonumber(opts.max_failures) or default_max_watch_failures()
  if not max_failures or max_failures < 1 then
    max_failures = DEFAULT_MAX_WATCH_FAILURES
  end

  local existing = watches[ws.id]
  if existing and existing.active then
    if
      same_target(existing.query_target, live, { check_head_sha = false, check_pr_number = true })
    then
      return true, nil
    end
    stop_watch_internal(ws.id, "target_switched")
  end

  local confirmed = copy_target(live)
  local entry = entries[ws.id]
  if
    not confirmed.pr_number
    and entry
    and entry.snapshot
    and entry.snapshot.status == "ready"
    and entry.snapshot.pr
    and entry.query_target
    and same_target(entry.query_target, live, { check_head_sha = false, check_pr_number = true })
  then
    confirmed.pr_number = entry.snapshot.pr.number
    confirmed.repo = confirmed.repo or entry.snapshot.pr.base_repo
    confirmed.head_sha = entry.snapshot.pr.head_sha or confirmed.head_sha
  end

  local timer = uv.new_timer()
  if not timer then
    return false, "failed to create watch timer"
  end

  local watch = {
    ws_id = ws.id,
    ws = ws,
    root = live.root,
    query_target = copy_target(live),
    confirmed_target = confirmed,
    explicit_remote = util.non_empty(opts.remote),
    explicit_repo = util.non_empty(opts.repo),
    explicit_pr_number = tonumber(opts.pr_number),
    timeout_ms = opts.timeout_ms,
    interval_ms = interval_ms,
    max_failures = max_failures,
    consecutive_failures = 0,
    timer = timer,
    active = true,
  }
  watches[ws.id] = watch

  if entry and entry.snapshot and not entry.snapshot.watching then
    entry.snapshot.watching = true
    event_emitter.emit({
      type = "pr_status_changed",
      ws_id = ws.id,
      target = copy_target(entry.snapshot.target),
      status = copy_snapshot(entry.snapshot, true),
    })
  end

  local function on_tick()
    if watch.in_tick or not watch.active or watches[ws.id] ~= watch then
      return
    end
    local cur_entry = entries[ws.id]
    if cur_entry and cur_entry.in_flight then
      return
    end
    watch.in_tick = true
    local cur_ws = workspace.get(ws.id)
    if not cur_ws or cur_ws ~= watch.ws or not is_workspace_open(cur_ws) then
      watch.in_tick = false
      stop_watch_internal(ws.id, "target_switched")
      return
    end
    local cur_live = resolve_live_target(cur_ws, {
      remote = watch.explicit_remote,
      repo = watch.explicit_repo,
      pr_number = watch.explicit_pr_number,
    })
    watch.in_tick = false
    if not watch.active or watches[ws.id] ~= watch then
      return
    end
    if
      not same_target(
        watch.query_target,
        cur_live,
        { check_head_sha = false, check_pr_number = true }
      )
    then
      stop_watch_internal(ws.id, "target_switched")
      return
    end
    M.refresh_status(ws.id, {
      force = false,
      remote = watch.explicit_remote,
      repo = watch.explicit_repo,
      pr_number = watch.explicit_pr_number,
      timeout_ms = watch.timeout_ms,
      _live_target = cur_live,
    })
  end

  timer:start(interval_ms, interval_ms, vim.schedule_wrap(on_tick))

  if opts.immediate ~= false then
    M.refresh_status(ws.id, {
      force = opts.force == true,
      remote = watch.explicit_remote,
      repo = watch.explicit_repo,
      pr_number = watch.explicit_pr_number,
      timeout_ms = watch.timeout_ms,
      _live_target = copy_target(live),
    })
  end

  return true, nil
end

---@param ws_id? string
---@return boolean, string|nil
function M.stop_watch(ws_id)
  local target_id = resolve_ws_id(ws_id)
  if not target_id then
    return false, nil
  end
  return stop_watch_internal(target_id, "manual"), nil
end

---@param ws_id? string
---@return boolean
function M.is_watching(ws_id)
  local target_id = resolve_ws_id(ws_id)
  if not target_id then
    return false
  end
  return is_ws_watching(target_id)
end

---@param fn fun(ev: table)
---@return fun() unsubscribe
function M.on_event(fn)
  assert(type(fn) == "function", "event listener must be a function")
  return event_emitter.on(fn)
end

function M.reset()
  reset_epoch = reset_epoch + 1
  shutdown_all("reset")
  entries = {}
  watches = {}
  if ws_event_unsub then
    pcall(ws_event_unsub)
    ws_event_unsub = nil
  end
  if status_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, status_augroup)
    status_augroup = nil
  end
  event_emitter.clear()
  settings = nil
end

return M
