--- B2-9 fix loop: explicit rework routing (Follow-up or subagent, never Steer),
--- incremental scope computation (including uncommitted snapshots), D16 blast radius,
--- and incremental re-review execution.
local comments = require("pide.comments")
local review_evidence = require("pide.review.evidence")
local review_requirement = require("pide.review.requirement")
local review_reviewer = require("pide.review.reviewer")
local review_run = require("pide.review.run")
local review_snapshot = require("pide.review.snapshot")
local review_subagent = require("pide.review.subagent")
local run_store = require("pide.review.run_store")
local thread = require("pide.thread")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

M.STEER_FORBIDDEN_ERROR = "rework must use follow_up or subagent; steer interruption is forbidden"

local delivery_unsub = nil
local pending_submissions = {}

local DEFAULT_MAX_TERMS = 12
local DEFAULT_MAX_HITS = 50
local DEFAULT_MAX_HITS_PER_TERM = 15
local MAX_GREP_TEXT_CHARS = 200

local VALID_REWORK_MODES = {
  auto = true,
  follow_up = true,
  subagent = true,
}

local GENERIC_STEMS = {
  init = true,
  index = true,
  readme = true,
  license = true,
  makefile = true,
}

local STOP_IDENTIFIERS = {
  ["local"] = true,
  ["function"] = true,
  ["return"] = true,
  ["true"] = true,
  ["false"] = true,
  ["nil"] = true,
  ["const"] = true,
  ["class"] = true,
  ["string"] = true,
  ["table"] = true,
  ["number"] = true,
  ["boolean"] = true,
  ["error"] = true,
  ["must_fix"] = true,
  ["should_fix"] = true,
  ["file_line"] = true,
  ["command_output"] = true,
  ["spec_clause"] = true,
  ["standards"] = true,
  ["spec"] = true,
}

local trim_non_empty = run_store.trim_non_empty

local function normalize_rel_path(path, ws_root)
  local s = trim_non_empty(path)
  if not s then
    return nil
  end
  s = s:gsub("\\", "/")
  if ws_root then
    local rel = workspace.relative_path(ws_root, s)
    if rel and rel ~= "" then
      return (rel:gsub("\\", "/"))
    end
  end
  return (s:gsub("^%./+", ""))
end

local is_pide_path = run_store.is_pide_path

local function format_line_range(range)
  if type(range) ~= "table" then
    return "1"
  end
  local s = math.max(1, math.floor(tonumber(range.start_line) or 1))
  local e = math.max(s, math.floor(tonumber(range.end_line) or s))
  return e > s and string.format("%d-%d", s, e) or tostring(s)
end

local function resolve_commit_sha(root, ref)
  local trimmed = trim_non_empty(ref)
  if not trimmed then
    return nil, "empty git ref"
  end
  local out, err = util.run_git(root, { "rev-parse", "--verify", trimmed .. "^{commit}" })
  if not out then
    return nil, err or ("failed to resolve commit ref: " .. trimmed)
  end
  local sha = vim.trim(out)
  if sha == "" then
    return nil, "failed to resolve commit ref: " .. trimmed
  end
  return sha, nil
end

local function diff_name_only(root, base_ref, head_ref)
  local out, err =
    util.run_git(root, { "diff", "--name-only", "--no-renames", "-z", base_ref, head_ref })
  if out == nil then
    return nil, err or "git diff --name-only failed"
  end
  local files = {}
  local seen = {}
  for _, raw in ipairs(vim.split(out, "\0", { plain = true })) do
    local norm = normalize_rel_path(raw)
    if norm and not is_pide_path(norm) and not seen[norm] then
      seen[norm] = true
      table.insert(files, norm)
    end
  end
  table.sort(files)
  return files, nil
end

local function resolve_prior_baseline(prior_run)
  if type(prior_run) ~= "table" then
    return nil
  end
  local scope = type(prior_run.scope) == "table" and prior_run.scope or {}
  local baseline = type(prior_run.baseline) == "table" and prior_run.baseline or {}
  return trim_non_empty(prior_run.snapshot_sha)
    or trim_non_empty(prior_run.head_sha)
    or trim_non_empty(baseline.ref)
    or trim_non_empty(scope.head_snapshot)
    or trim_non_empty(scope.head_ref)
end

local CLOSED_FINDING_STATUSES = {
  resolved = true,
  closed = true,
  dismissed = true,
}

local function validate_finding_for_rework(ws, rev_run, run_rev, finding, opts)
  if type(finding) ~= "table" then
    return false, "invalid finding"
  end
  if finding.review_run_id ~= rev_run.review_run_id then
    return false,
      string.format("finding does not belong to review run %s", tostring(rev_run.review_run_id))
  end

  local f_rev = trim_non_empty(finding.revision)
  if run_rev and f_rev and f_rev ~= run_rev then
    return false, string.format("finding revision mismatch: expected %s, got %s", run_rev, f_rev)
  end
  if run_rev and not f_rev then
    local f_head = trim_non_empty(finding.head_ref)
    if f_head and f_head ~= run_rev then
      return false, string.format("finding revision mismatch: expected %s, got %s", run_rev, f_head)
    end
  end

  if CLOSED_FINDING_STATUSES[finding.status] then
    return false, "finding is closed (" .. tostring(finding.status) .. ")"
  end

  local cid = trim_non_empty(finding.comment_id)
  if cid then
    local c = comments.get(cid, ws.id)
    if c then
      local c_run_id = trim_non_empty(c.review_run_id)
      if c_run_id and c_run_id ~= rev_run.review_run_id then
        return false, "finding comment belongs to different review run"
      end
      local c_rev = trim_non_empty(c.revision)
      if c_rev and f_rev and c_rev ~= f_rev then
        return false, "finding comment revision mismatch"
      end
      if c_rev and run_rev and c_rev ~= run_rev then
        return false, "finding comment revision mismatch"
      end
      if c.persisted == "dismissed" then
        return false, "finding is dismissed"
      end
      if c.confirmation == "resolved" then
        return false, "finding is resolved; reopen before routing rework"
      end
    end
  end

  local ev_res = review_evidence.verify_finding(ws, rev_run, finding, {
    command_outputs = opts and opts.command_outputs or nil,
    requirement_text = opts and opts.requirement_text or nil,
  })
  if not ev_res.ok then
    return false,
      string.format("finding evidence invalid (%s)", tostring(ev_res.reason or "unverified"))
  end

  return true, nil
end

local function collect_rework_findings(ws, rev_run, requested_ids, opts)
  local run_rev = run_store.run_revision(rev_run)
  if opts and opts.revision ~= nil then
    local expected_rev = trim_non_empty(opts.revision)
    if not expected_rev or expected_rev ~= run_rev then
      return nil,
        string.format(
          "review run revision mismatch: expected %s, current is %s",
          tostring(opts.revision),
          tostring(run_rev)
        )
    end
  end

  if requested_ids ~= nil then
    if type(requested_ids) ~= "table" or not vim.islist(requested_ids) or #requested_ids == 0 then
      return nil, "finding_ids must be a non-empty list when provided"
    end
    local selected = {}
    local seen = {}
    for _, raw_id in ipairs(requested_ids) do
      local fid = trim_non_empty(raw_id)
      if not fid then
        return nil, "unknown finding in review run: " .. tostring(raw_id)
      end
      local finding = review_run.get_finding(fid, ws.id)
      if not finding then
        return nil, "unknown finding in review run: " .. tostring(raw_id)
      end
      if not seen[fid] then
        local ok, reason = validate_finding_for_rework(ws, rev_run, run_rev, finding, opts)
        if not ok then
          return nil, string.format("%s (%s)", tostring(reason), fid)
        end
        seen[fid] = true
        table.insert(selected, finding)
      end
    end
    return selected, nil
  end

  local all = review_run.list_findings(rev_run.review_run_id, ws.id)
  local open = {}
  for _, f in ipairs(all) do
    local ok = validate_finding_for_rework(ws, rev_run, run_rev, f, opts)
    if ok then
      table.insert(open, f)
    end
  end
  if #open == 0 then
    return nil, "no open findings to route for rework"
  end
  return open, nil
end

---@param ws_id string|nil
---@param review_run_id string
---@param opts? table
---@return PideFinding[]|nil, string|nil, string|nil
function M.list_dispatchable_findings(ws_id, review_run_id, opts)
  local rev_run, _, found_ws_id = run_store.find_run_location(review_run_id, ws_id)
  if not rev_run then
    return nil, nil, "unknown review run: " .. tostring(review_run_id)
  end
  local ws = workspace.get(found_ws_id)
  if not ws then
    return nil, nil, "unknown workspace: " .. tostring(found_ws_id)
  end
  local run_rev = run_store.run_revision(rev_run)
  local all = review_run.list_findings(rev_run.review_run_id, ws.id)
  local open = {}
  for _, f in ipairs(all) do
    local ok = validate_finding_for_rework(ws, rev_run, run_rev, f, opts)
    if ok then
      table.insert(open, f)
    end
  end
  return open, run_rev, nil
end

local function format_evidence_line(ev)
  if type(ev) == "table" then
    local base = string.format("[%s] %s", tostring(ev.kind or "file_line"), tostring(ev.ref or ""))
    if trim_non_empty(ev.text) then
      return base .. " — " .. vim.trim(ev.text)
    end
    return base
  end
  if type(ev) == "string" and vim.trim(ev) ~= "" then
    return vim.trim(ev)
  end
  return "none"
end

local function build_rework_prompt(rev_run, findings, extra_instructions)
  local lines = {
    string.format("Rework requested for ReviewRun %s.", rev_run.review_run_id),
    "Address the following open review finding(s) without introducing regressions:",
    "",
  }
  for idx, f in ipairs(findings) do
    local loc = string.format("%s:%s", f.file, format_line_range(f.range))
    local header = string.format(
      "%d. %s [%s%s] %s%s",
      idx,
      f.finding_id,
      tostring(f.severity),
      f.axis and (" · " .. f.axis) or "",
      loc,
      f.comment_id and (" (" .. f.comment_id .. ")") or ""
    )
    table.insert(lines, header)
    table.insert(lines, "   Summary: " .. tostring(f.summary or ""))
    table.insert(lines, "   Evidence: " .. format_evidence_line(f.evidence))
  end

  local extra = trim_non_empty(extra_instructions)
  if extra then
    table.insert(lines, "")
    table.insert(lines, extra)
  end
  return table.concat(lines, "\n")
end

---@param ws_id string|nil
---@param rev_run_or_id PideReviewRun|string
---@param opts? table
---@return { route: "follow_up"|"subagent", thread_id?: string, reason: string }|nil, string|nil
function M.decide_rework_route(ws_id, rev_run_or_id, opts)
  opts = opts or {}
  if type(opts) ~= "table" then
    return nil, "rework options must be a table"
  end

  if opts.steer == true or opts.mode == "steer" then
    return nil, M.STEER_FORBIDDEN_ERROR
  end

  local mode = opts.mode
  if mode ~= nil and not VALID_REWORK_MODES[mode] then
    return nil, "invalid rework mode: " .. tostring(mode)
  end

  local rev_run = rev_run_or_id
  local found_ws_id = ws_id
  if type(rev_run_or_id) == "string" then
    local located, _, loc_ws_id = run_store.find_run_location(rev_run_or_id, ws_id)
    if not located then
      return nil, "unknown review run: " .. tostring(rev_run_or_id)
    end
    rev_run = located
    found_ws_id = found_ws_id or loc_ws_id
  elseif type(rev_run_or_id) ~= "table" then
    return nil, "review_run is required"
  end

  local target_ws_id = found_ws_id or rev_run.ws_id
  if mode == "subagent" then
    return { route = "subagent", reason = "explicit_subagent_mode" }, nil
  end

  local candidate_id = nil
  if opts.thread_id ~= false and opts.target_thread_id ~= false then
    candidate_id = trim_non_empty(opts.thread_id)
      or trim_non_empty(opts.target_thread_id)
      or trim_non_empty(rev_run.target_thread_id)
      or trim_non_empty(rev_run.thread_id)
  end

  local unavailable_reason = nil
  local candidate = nil
  if not candidate_id then
    unavailable_reason = "no_target_thread"
  else
    candidate = thread.get(candidate_id)
    if not candidate then
      unavailable_reason = "target_thread_unavailable"
    elseif target_ws_id and candidate.ws_id ~= target_ws_id then
      unavailable_reason = "target_thread_different_workspace"
    elseif thread.binding_for_thread(candidate.id) ~= nil then
      unavailable_reason = "target_thread_bound_to_active_run"
    elseif candidate.status == "needs_input" then
      unavailable_reason = "target_thread_needs_input"
    end
  end

  if not unavailable_reason and candidate then
    return {
      route = "follow_up",
      thread_id = candidate.id,
      reason = "target_thread_available",
    },
      nil
  end

  if mode == "follow_up" then
    return nil, "follow_up rework requires an available target thread: " .. unavailable_reason
  end

  return { route = "subagent", reason = unavailable_reason }, nil
end

local function resolve_rework_parent_thread(ws_id, rev_run, opts)
  local candidates = {
    trim_non_empty(opts.parent_thread_id),
    trim_non_empty(rev_run.target_thread_id),
    trim_non_empty(rev_run.thread_id),
  }
  for _, tid in ipairs(candidates) do
    local th = tid and thread.get(tid) or nil
    if th and th.ws_id == ws_id then
      return th.id
    end
  end
  local ws_threads = thread.list(ws_id)
  return ws_threads[1] and ws_threads[1].id or nil
end

local function build_rework_subagent_package(ws_id, rev_run, findings, prompt, parent_id, opts)
  local workspace_spec = opts.workspace
  if workspace_spec == nil then
    local exec_ws_id = trim_non_empty(opts.execution_workspace_id)
    if exec_ws_id then
      workspace_spec = {
        mode = exec_ws_id == ws_id and "current" or "worktree",
        ws_id = exec_ws_id,
      }
    else
      workspace_spec = {
        mode = "worktree",
        base_ref = rev_run.scope and rev_run.scope.head_ref or nil,
      }
    end
  end

  if #findings == 1 then
    local create_opts, build_err = review_subagent.build_finding_subagent_opts(
      ws_id,
      rev_run.review_run_id,
      findings[1].finding_id,
      {
        parent_thread_id = parent_id,
        goal = opts.goal,
        completion = opts.completion,
        role = opts.role or "worker",
        instructions = opts.instructions,
        context_mode = opts.context_mode or "fresh",
        workspace = workspace_spec,
        execution_workspace_id = opts.execution_workspace_id,
        tools = opts.tools,
        skills = opts.skills,
        model = opts.model,
        thinking = opts.thinking,
        foreground = opts.foreground,
        dedupe_key = opts.dedupe_key,
        attachments = opts.attachments,
        title = opts.title,
      }
    )
    if not create_opts then
      return nil, nil, build_err
    end
    return create_opts.task, create_opts.title, nil
  end

  local comment_ids = {}
  local attachments = {}
  local files = {}
  local seen_files = {}
  for _, f in ipairs(findings) do
    if trim_non_empty(f.comment_id) then
      table.insert(comment_ids, f.comment_id)
    end
    if not seen_files[f.file] then
      seen_files[f.file] = true
      table.insert(files, f.file)
    end
    table.insert(attachments, {
      kind = "artifact",
      id = f.finding_id,
      path = f.file,
      revision = f.revision or f.head_ref,
      note = string.format(
        "review_run_id=%s | finding_id=%s | lines=%s | severity=%s",
        rev_run.review_run_id,
        f.finding_id,
        format_line_range(f.range),
        f.severity
      ),
    })
  end
  if type(opts.attachments) == "table" then
    for _, att in ipairs(opts.attachments) do
      table.insert(attachments, vim.deepcopy(att))
    end
  end

  local pkg, pkg_err = ui.build_task_package({
    goal = trim_non_empty(opts.goal) or string.format(
      "Rework %d review findings from %s (%s)",
      #findings,
      rev_run.review_run_id,
      table.concat(files, ", ")
    ),
    completion = trim_non_empty(opts.completion)
      or (
        "Resolve all open findings from "
        .. rev_run.review_run_id
        .. " and verify with evidence."
      ),
    role = opts.role or "worker",
    instructions = prompt,
    context_mode = opts.context_mode or "fresh",
    source_thread_id = parent_id,
    comment_ids = comment_ids,
    attachments = attachments,
    workspace = workspace_spec,
    tools = opts.tools,
    skills = opts.skills,
    model = opts.model,
    thinking = opts.thinking,
    foreground = opts.foreground == true,
    dedupe_key = opts.dedupe_key,
  })
  if not pkg then
    return nil, nil, pkg_err
  end
  local title = trim_non_empty(opts.title) or ("Rework · " .. rev_run.review_run_id)
  return pkg, title, nil
end

local function append_rework_dispatch(existing_list, entry)
  local out = type(existing_list) == "table" and vim.deepcopy(existing_list) or {}
  table.insert(out, entry)
  return out
end

local function make_rework_dispatch(spec)
  local now = spec.now or os.time()
  return {
    dispatch_id = spec.dispatch_id,
    review_run_id = spec.review_run_id,
    revision = spec.revision,
    finding_ids = spec.finding_ids,
    route = spec.route,
    target = spec.target,
    delivery_id = spec.delivery_id,
    status = spec.status,
    reason = spec.reason,
    created_at = now,
    updated_at = now,
  }
end

local function find_dispatch_match(delivery_id, expected_run_id, expected_rev, ws_hint)
  for _, item in ipairs(run_store.iter_stores(ws_hint)) do
    local st = item.store
    for _, rev_id in ipairs(st.run_order) do
      local run = st.runs[rev_id]
      if
        run
        and (not expected_run_id or run.review_run_id == expected_run_id)
        and type(run.rework_dispatches) == "table"
      then
        for idx = #run.rework_dispatches, 1, -1 do
          local entry = run.rework_dispatches[idx]
          if
            type(entry) == "table"
            and entry.delivery_id == delivery_id
            and (expected_rev == nil or entry.revision == expected_rev)
          then
            return run, item.ws_id, idx
          end
        end
      end
    end
  end
  return nil, nil, nil
end

---@param th table|nil
---@param ev table
local function handle_delivery_outcome(th, ev)
  if type(ev) ~= "table" then
    return
  end
  local delivery_id = trim_non_empty(ev.delivery_id)
  local outcome = trim_non_empty(ev.outcome)
  if not delivery_id or not outcome then
    return
  end

  local pending = pending_submissions[delivery_id]
  if pending then
    table.insert(pending.buffered, { th = th, ev = vim.deepcopy(ev) })
    return
  end

  local meta = type(ev.metadata) == "table" and ev.metadata or nil
  local meta_kind = meta and trim_non_empty(meta.kind) or nil
  if meta_kind and meta_kind ~= "review_rework" then
    return
  end
  local meta_run_id = meta and trim_non_empty(meta.review_run_id) or nil
  local meta_rev = trim_non_empty(ev.revision) or (meta and trim_non_empty(meta.revision)) or nil
  local ws_hint = (meta and trim_non_empty(meta.ws_id)) or (th and trim_non_empty(th.ws_id)) or nil

  local rev_run, found_ws_id, match_idx =
    find_dispatch_match(delivery_id, meta_run_id, meta_rev, ws_hint)
  if not rev_run and ws_hint ~= nil then
    rev_run, found_ws_id, match_idx = find_dispatch_match(delivery_id, meta_run_id, meta_rev, nil)
  end
  if not rev_run or not found_ws_id or not match_idx then
    return
  end

  local ws = workspace.get(found_ws_id)
  if not ws or workspace.is_read_only(ws) then
    return
  end

  local dispatches = vim.deepcopy(rev_run.rework_dispatches)
  local entry = dispatches[match_idx]
  if not entry then
    return
  end

  local next_state = thread.transition_delivery_status(entry.status, ev)
  if not next_state then
    return
  end

  local is_current = rev_run.rework_delivery_id == entry.delivery_id
    and (
      rev_run.rework_revision == nil
      or entry.revision == nil
      or rev_run.rework_revision == entry.revision
    )

  entry.status = next_state.status
  entry.reason = next_state.reason
  entry.updated_at = os.time()
  local patch = { rework_dispatches = dispatches }
  if is_current then
    if next_state.rollback then
      patch.clear_active_rework = true
    else
      patch.rework_status = next_state.status
      patch.rework_reason = next_state.reason or false
    end
  end

  pcall(review_run.update_review_run, rev_run.review_run_id, patch, found_ws_id)
end

local function ensure_delivery_listener()
  if not delivery_unsub then
    delivery_unsub = thread.on_delivery_outcome(handle_delivery_outcome)
  end
end

function M.enable()
  ensure_delivery_listener()
end

function M.reset()
  if delivery_unsub then
    local unsub = delivery_unsub
    delivery_unsub = nil
    pcall(unsub)
  end
  pending_submissions = {}
end

local function route_follow_up_rework(ws, rev_run, decision, finding_ids, run_rev, prompt, opts)
  ensure_delivery_listener()
  local delivery_id = "d-" .. util.unique_token()
  local origin = workspace.origin_of(ws)
  pending_submissions[delivery_id] = { buffered = {} }

  -- Follow-up lane when running, normal prompt when idle — NEVER steer.
  local send_res, send_err = thread.send(decision.thread_id, {
    delivery_id = delivery_id,
    text = prompt,
    dedupe_key = opts.dedupe_key,
    origin = { domain = "review", review_run_id = rev_run.review_run_id },
    rework = {
      review_run_id = rev_run.review_run_id,
      revision = run_rev,
      finding_ids = finding_ids,
    },
    metadata = {
      kind = "review_rework",
      ws_id = ws.id,
      review_run_id = rev_run.review_run_id,
      revision = run_rev,
      finding_ids = finding_ids,
    },
  }, { steer = false, ack_timeout_ms = opts.ack_timeout_ms })

  local pending = pending_submissions[delivery_id]
  pending_submissions[delivery_id] = nil

  local target = {
    kind = "thread",
    thread_id = decision.thread_id,
    run_id = nil,
    origin = origin,
  }

  if not send_res then
    local err_msg = send_err or "failed to send rework follow-up"
    if send_err ~= "duplicate_queue_item" then
      local latest = review_run.get_review_run(rev_run.review_run_id, ws.id) or rev_run
      local rejected_entry = make_rework_dispatch({
        dispatch_id = delivery_id,
        review_run_id = rev_run.review_run_id,
        revision = run_rev,
        finding_ids = finding_ids,
        route = "follow_up",
        target = target,
        delivery_id = delivery_id,
        status = "rejected",
        reason = tostring(err_msg),
      })
      pcall(review_run.update_review_run, rev_run.review_run_id, {
        rework_dispatches = append_rework_dispatch(latest.rework_dispatches, rejected_entry),
      }, ws.id)
    end
    return nil, err_msg
  end

  local effective_delivery_id = trim_non_empty(send_res.delivery_id) or delivery_id
  local init_status = thread.derive_initial_dispatch_status(send_res)
  local latest = review_run.get_review_run(rev_run.review_run_id, ws.id) or rev_run
  local dispatch_entry = make_rework_dispatch({
    dispatch_id = effective_delivery_id,
    review_run_id = rev_run.review_run_id,
    revision = run_rev,
    finding_ids = finding_ids,
    route = "follow_up",
    target = target,
    delivery_id = effective_delivery_id,
    status = init_status,
    reason = trim_non_empty(send_res.reason),
  })
  local updated_run, upd_err = review_run.update_review_run(rev_run.review_run_id, {
    rework_route = "follow_up",
    rework_thread_id = decision.thread_id,
    rework_run_id = false,
    rework_finding_ids = finding_ids,
    rework_target_origin = origin,
    rework_delivery_id = effective_delivery_id,
    rework_revision = run_rev or false,
    rework_status = init_status,
    rework_reason = trim_non_empty(send_res.reason) or false,
    rework_dispatches = append_rework_dispatch(latest.rework_dispatches, dispatch_entry),
  }, ws.id)
  if not updated_run then
    return nil, upd_err
  end

  if pending and #pending.buffered > 0 then
    for _, rec in ipairs(pending.buffered) do
      if rec.ev.delivery_id == delivery_id then
        rec.ev.delivery_id = effective_delivery_id
      end
      handle_delivery_outcome(rec.th, rec.ev)
    end
    updated_run = review_run.get_review_run(rev_run.review_run_id, ws.id) or updated_run
  end

  return {
    route = "follow_up",
    reason = decision.reason,
    review_run_id = rev_run.review_run_id,
    revision = run_rev,
    thread_id = decision.thread_id,
    run_id = nil,
    delivery_id = effective_delivery_id,
    finding_ids = finding_ids,
    prompt = prompt,
    send_result = send_res,
    review_run = updated_run,
  },
    nil
end

local function route_subagent_rework(
  ws,
  rev_run,
  decision,
  findings,
  finding_ids,
  run_rev,
  prompt,
  opts
)
  local parent_id = resolve_rework_parent_thread(ws.id, rev_run, opts)
  local task_package, title, pkg_err =
    build_rework_subagent_package(ws.id, rev_run, findings, prompt, parent_id, opts)
  if not task_package then
    return nil, pkg_err
  end

  local spawn_opts = vim.tbl_extend(
    "force",
    {},
    type(opts.spawn_opts) == "table" and opts.spawn_opts or {},
    {
      parent_thread_id = parent_id,
      source_workspace_id = ws.id,
      execution_workspace_id = opts.execution_workspace_id,
      provider = opts.provider,
      budget = opts.budget,
      command = opts.command,
      timeout_ms = opts.timeout_ms,
      silent = opts.silent,
    }
  )

  local launched, launch_err = thread.spawn_subagent(task_package, {
    spawn_opts = spawn_opts,
    parent_thread_id = parent_id,
    title = title,
    model = task_package.model,
    thinking = task_package.thinking,
  })
  if not launched then
    return nil, launch_err
  end
  local run = launched.run
  local child_thread = launched.thread

  local exec_origin = workspace.origin_of(child_thread.ws_id)
  local now = os.time()
  for _, f in ipairs(findings) do
    local _, rec_err =
      review_run.record_finding_dispatch(ws.id, rev_run.review_run_id, f.finding_id, {
        run_id = run.run_id,
        thread_id = child_thread.id,
        role = task_package.role or "worker",
        created_at = now,
        execution_origin = exec_origin,
      })
    if rec_err then
      return nil, rec_err
    end
  end
  comments.refresh_dock()

  local latest = review_run.get_review_run(rev_run.review_run_id, ws.id) or rev_run
  local sub_entry = make_rework_dispatch({
    dispatch_id = run.run_id,
    review_run_id = rev_run.review_run_id,
    revision = run_rev,
    finding_ids = finding_ids,
    route = "subagent",
    target = {
      kind = "subagent",
      thread_id = child_thread.id,
      run_id = run.run_id,
      origin = exec_origin,
    },
    delivery_id = nil,
    status = "dispatched",
    reason = nil,
    now = now,
  })

  local updated_run, upd_err = review_run.update_review_run(rev_run.review_run_id, {
    rework_route = "subagent",
    rework_thread_id = child_thread.id,
    rework_run_id = run.run_id,
    rework_finding_ids = finding_ids,
    rework_target_origin = exec_origin,
    rework_delivery_id = false,
    rework_revision = run_rev or false,
    rework_status = "dispatched",
    rework_reason = false,
    rework_dispatches = append_rework_dispatch(latest.rework_dispatches, sub_entry),
  }, ws.id)
  if not updated_run then
    return nil, upd_err
  end

  return {
    route = "subagent",
    reason = decision.reason,
    review_run_id = rev_run.review_run_id,
    revision = run_rev,
    thread_id = child_thread.id,
    run_id = run.run_id,
    finding_ids = finding_ids,
    prompt = prompt,
    run = run,
    child_thread = child_thread,
    task_package = task_package,
    review_run = updated_run,
  },
    nil
end

---@param ws_id string|nil
---@param review_run_id string
---@param opts? table
---@return table|nil, string|nil
function M.route_rework(ws_id, review_run_id, opts)
  opts = opts or {}
  if type(opts) ~= "table" then
    return nil, "rework options must be a table"
  end

  if opts.steer == true or opts.mode == "steer" then
    return nil, M.STEER_FORBIDDEN_ERROR
  end

  local rev_run, _, found_ws_id = run_store.find_run_location(review_run_id, ws_id)
  if not rev_run then
    return nil, "unknown review run: " .. tostring(review_run_id)
  end

  local ws = workspace.get(found_ws_id)
  if not ws then
    return nil, "unknown workspace: " .. tostring(found_ws_id)
  end
  if workspace.is_read_only(ws) then
    return nil, "workspace is read-only"
  end

  local findings, find_err = collect_rework_findings(ws, rev_run, opts.finding_ids, opts)
  if not findings then
    return nil, find_err
  end

  local decision, dec_err = M.decide_rework_route(ws.id, rev_run, opts)
  if not decision then
    return nil, dec_err
  end

  local finding_ids = {}
  for _, f in ipairs(findings) do
    table.insert(finding_ids, f.finding_id)
  end
  local run_rev = run_store.run_revision(rev_run)
  local prompt = build_rework_prompt(rev_run, findings, opts.instructions)

  if decision.route == "follow_up" then
    return route_follow_up_rework(ws, rev_run, decision, finding_ids, run_rev, prompt, opts)
  end
  return route_subagent_rework(ws, rev_run, decision, findings, finding_ids, run_rev, prompt, opts)
end

---@class PideIncrementalScope
---@field ws_id string
---@field prior_review_run_id string
---@field base_ref string
---@field head_ref string
---@field head_sha string
---@field snapshot_sha string|nil
---@field has_uncommitted boolean
---@field changed_files string[]
---@field scope { kind: "refs", base_ref: string, head_ref: string }

---@param ws_id string|nil
---@param prior_review_run_id string
---@param opts? table
---@return PideIncrementalScope|nil, string|nil
function M.compute_incremental_scope(ws_id, prior_review_run_id, opts)
  opts = opts or {}
  local prior_run, _, found_ws_id = run_store.find_run_location(prior_review_run_id, ws_id)
  if not prior_run then
    return nil, "unknown prior review run: " .. tostring(prior_review_run_id)
  end

  local ws = workspace.get(found_ws_id)
  if not ws then
    return nil, "unknown workspace: " .. tostring(found_ws_id)
  end

  local raw_base = resolve_prior_baseline(prior_run)
  if not raw_base then
    return nil,
      "prior review run has no baseline snapshot_sha or head_sha: " .. tostring(prior_review_run_id)
  end

  local base_sha, base_err = resolve_commit_sha(ws.root, raw_base)
  if not base_sha then
    return nil, "prior review run baseline ref is invalid: " .. tostring(base_err)
  end

  local has_uncommitted, status_err = review_snapshot.has_uncommitted_changes(ws.root)
  if status_err then
    return nil, status_err
  end

  local head_sha
  local snapshot_sha = nil
  if has_uncommitted then
    local snap_sha, snap_err = review_snapshot.capture_uncommitted(ws.root)
    if not snap_sha then
      return nil, snap_err
    end
    head_sha = snap_sha
    snapshot_sha = snap_sha
  else
    local resolved_head, head_err =
      resolve_commit_sha(ws.root, trim_non_empty(opts.head_ref) or "HEAD")
    if not resolved_head then
      return nil, head_err
    end
    head_sha = resolved_head
  end

  local changed_files, diff_err = diff_name_only(ws.root, base_sha, head_sha)
  if not changed_files then
    return nil, diff_err
  end

  return {
    ws_id = ws.id,
    prior_review_run_id = prior_run.review_run_id,
    base_ref = base_sha,
    head_ref = head_sha,
    head_sha = head_sha,
    snapshot_sha = snapshot_sha,
    has_uncommitted = has_uncommitted,
    changed_files = changed_files,
    scope = {
      kind = "refs",
      base_ref = base_sha,
      head_ref = head_sha,
    },
  },
    nil
end

local function extract_file_stem(path)
  local base = path:match("([^/]+)$") or path
  local stem = base:match("^(.+)%.[^%.]+$") or base
  if #stem < 3 or GENERIC_STEMS[stem:lower()] then
    return nil
  end
  return stem
end

local function add_term(terms, seen, raw, max_terms)
  if #terms >= max_terms then
    return
  end
  local s = trim_non_empty(raw)
  if not s or #s < 3 or s:find("[%c]") then
    return
  end
  if STOP_IDENTIFIERS[s:lower()] then
    return
  end
  if not seen[s] then
    seen[s] = true
    table.insert(terms, s)
  end
end

local function extract_identifiers_from_text(text, bucket)
  if type(text) ~= "string" or text == "" then
    return
  end
  for code in text:gmatch("`([^`\n]+)`") do
    local sym = code:match("^([%a_][%w_%.:%-]*)$")
    if sym and #sym >= 3 then
      local leaf = sym:match("([%a_][%w_]+)$") or sym
      table.insert(bucket, leaf)
    end
  end
  for token in text:gmatch("[%a_][%w_]+") do
    local has_underscore = token:find("_", 1, true) ~= nil
    local has_camel = token:match("[a-z][A-Z]") ~= nil
    if #token >= 3 and (has_underscore or has_camel) then
      table.insert(bucket, token)
    end
  end
end

local function collect_grep_terms(changed_files, prior_findings, opts)
  local max_terms = math.max(1, math.floor(tonumber(opts.max_terms) or DEFAULT_MAX_TERMS))
  local terms = {}
  local seen = {}

  if type(opts.terms) == "table" then
    for _, t in ipairs(opts.terms) do
      add_term(terms, seen, t, max_terms)
    end
  end

  local sym_candidates = {}
  for _, f in ipairs(prior_findings or {}) do
    if type(f) == "table" then
      extract_identifiers_from_text(f.summary, sym_candidates)
      if type(f.evidence) == "table" then
        extract_identifiers_from_text(f.evidence.text, sym_candidates)
      elseif type(f.evidence) == "string" then
        extract_identifiers_from_text(f.evidence, sym_candidates)
      end
    end
  end
  table.sort(sym_candidates)
  for _, sym in ipairs(sym_candidates) do
    add_term(terms, seen, sym, max_terms)
  end

  local stem_candidates = {}
  for _, path in ipairs(changed_files) do
    local stem = extract_file_stem(path)
    if stem then
      table.insert(stem_candidates, stem)
    end
  end
  for _, f in ipairs(prior_findings or {}) do
    local fpath = type(f) == "table" and normalize_rel_path(f.file or f.path) or nil
    if fpath then
      local stem = extract_file_stem(fpath)
      if stem then
        table.insert(stem_candidates, stem)
      end
    end
  end
  table.sort(stem_candidates)
  for _, stem in ipairs(stem_candidates) do
    add_term(terms, seen, stem, max_terms)
  end

  return terms
end

local function run_literal_git_grep(root, head_ref, term, max_hits_per_term)
  local cmd = {
    "git",
    "-C",
    root,
    "grep",
    "-z",
    "-n",
    "-I",
    "-F",
    "--no-color",
    "-m",
    tostring(max_hits_per_term),
    "-e",
    term,
    head_ref,
  }
  local res = vim.system(cmd, { text = true }):wait()
  -- git grep returns 1 when no matches are found; only codes > 1 are errors.
  if res.code == 1 then
    return {}, nil
  end
  if res.code ~= 0 then
    return nil, vim.trim(res.stderr or res.stdout or "git grep failed")
  end

  local hits = {}
  local prefix = head_ref .. ":"
  for _, raw_line in ipairs(vim.split(res.stdout or "", "\n", { plain = true })) do
    if raw_line ~= "" then
      local parts = vim.split(raw_line, "\0", { plain = true })
      if #parts >= 3 then
        local ref_path = parts[1]
        local line_num = tonumber(parts[2])
        local text = table.concat(parts, "\0", 3):gsub("\r$", "")
        if vim.startswith(ref_path, prefix) then
          ref_path = ref_path:sub(#prefix + 1)
        end
        local norm_path = normalize_rel_path(ref_path)
        if norm_path and not is_pide_path(norm_path) and line_num and line_num >= 1 then
          if #text > MAX_GREP_TEXT_CHARS then
            text = text:sub(1, MAX_GREP_TEXT_CHARS)
          end
          table.insert(hits, {
            term = term,
            path = norm_path,
            line = math.floor(line_num),
            text = vim.trim(text),
          })
          if #hits >= max_hits_per_term then
            break
          end
        end
      end
    end
  end
  return hits, nil
end

local function extract_finding_evidence(ws_root, prior_findings)
  local out = {}
  for _, f in ipairs(prior_findings or {}) do
    if type(f) == "table" then
      local path = normalize_rel_path(f.file or f.path, ws_root)
      if path then
        local ls = f.range and tonumber(f.range.start_line) or tonumber(f.line_start) or 1
        local le = f.range and tonumber(f.range.end_line) or tonumber(f.line_end) or ls
        ls = math.max(1, math.floor(ls))
        le = math.max(ls, math.floor(le))
        local ev = type(f.evidence) == "table" and vim.deepcopy(f.evidence) or f.evidence
        table.insert(out, {
          finding_id = trim_non_empty(f.finding_id),
          path = path,
          line_start = ls,
          line_end = le,
          evidence = ev,
        })
      end
    end
  end
  return out
end

---@class PideBlastRadiusOpts
---@field max_terms? integer
---@field max_hits? integer
---@field max_hits_per_term? integer
---@field changed_files? string[]
---@field terms? string[]

--- D16 blast radius: strictly `changed_files` + bounded literal `grep_hits` + `finding_evidence`.
---@param ws_id string|nil
---@param base_ref string
---@param head_ref string
---@param prior_findings? PideFinding[]
---@param opts? PideBlastRadiusOpts
---@return PideBlastRadius|nil, string|nil
function M.compute_blast_radius(ws_id, base_ref, head_ref, prior_findings, opts)
  opts = opts or {}
  local ws, ws_err = run_store.resolve_workspace(ws_id)
  if not ws then
    return nil, ws_err
  end

  local base_sha, base_err = resolve_commit_sha(ws.root, base_ref)
  if not base_sha then
    return nil, "invalid base_ref: " .. tostring(base_err)
  end
  local head_sha, head_err = resolve_commit_sha(ws.root, head_ref)
  if not head_sha then
    return nil, "invalid head_ref: " .. tostring(head_err)
  end

  local changed_files
  if type(opts.changed_files) == "table" then
    changed_files = {}
    local seen = {}
    for _, raw in ipairs(opts.changed_files) do
      local norm = normalize_rel_path(raw, ws.root)
      if norm and not is_pide_path(norm) and not seen[norm] then
        seen[norm] = true
        table.insert(changed_files, norm)
      end
    end
    table.sort(changed_files)
  else
    local diff_err
    changed_files, diff_err = diff_name_only(ws.root, base_sha, head_sha)
    if not changed_files then
      return nil, diff_err
    end
  end

  local max_hits = math.max(0, math.floor(tonumber(opts.max_hits) or DEFAULT_MAX_HITS))
  local max_hits_per_term =
    math.max(1, math.floor(tonumber(opts.max_hits_per_term) or DEFAULT_MAX_HITS_PER_TERM))
  local terms = collect_grep_terms(changed_files, prior_findings, opts)

  local grep_hits = {}
  local seen_hits = {}
  for _, term in ipairs(terms) do
    if #grep_hits >= max_hits then
      break
    end
    local remaining = max_hits - #grep_hits
    local cap = math.min(max_hits_per_term, remaining)
    local hits, grep_err = run_literal_git_grep(ws.root, head_sha, term, cap)
    if not hits then
      return nil, grep_err
    end
    for _, hit in ipairs(hits) do
      local key = string.format("%s\0%s\0%d", hit.term, hit.path, hit.line)
      if not seen_hits[key] then
        seen_hits[key] = true
        table.insert(grep_hits, hit)
        if #grep_hits >= max_hits then
          break
        end
      end
    end
  end

  table.sort(grep_hits, function(a, b)
    if a.path ~= b.path then
      return a.path < b.path
    end
    if a.line ~= b.line then
      return a.line < b.line
    end
    return a.term < b.term
  end)

  return {
    changed_files = changed_files,
    grep_hits = grep_hits,
    finding_evidence = extract_finding_evidence(ws.root, prior_findings),
  },
    nil
end

---@param prior_run PideReviewRun
---@param inc_scope PideIncrementalScope
---@param prior_findings PideFinding[]
---@param blast_radius PideBlastRadius
---@return string
function M.format_incremental_context(prior_run, inc_scope, prior_findings, blast_radius)
  local out = {
    "## Incremental Re-Review Context",
    "- Prior ReviewRun: " .. tostring(prior_run.review_run_id),
    string.format("- Incremental Diff Range: %s..%s", inc_scope.base_ref, inc_scope.head_ref),
    "- Includes Uncommitted Snapshot: " .. tostring(inc_scope.has_uncommitted == true),
    "- Focus ONLY on the incremental changes in this range, verifying whether prior findings "
      .. "are resolved and whether any new regressions were introduced.",
  }

  table.insert(out, "")
  table.insert(out, "### Prior Findings")
  if type(prior_findings) == "table" and #prior_findings > 0 then
    for _, f in ipairs(prior_findings) do
      table.insert(
        out,
        string.format(
          "- %s [%s%s] %s:%s%s — %s | Evidence: %s",
          tostring(f.finding_id),
          tostring(f.severity),
          f.axis and (" · " .. f.axis) or "",
          tostring(f.file),
          format_line_range(f.range),
          f.comment_id and (" (" .. f.comment_id .. ")") or "",
          tostring(f.summary or ""),
          format_evidence_line(f.evidence)
        )
      )
    end
  else
    table.insert(out, "- (none)")
  end

  table.insert(out, "")
  table.insert(out, "### Blast Radius (D16)")
  table.insert(out, "- Changed files:")
  if #blast_radius.changed_files > 0 then
    for _, path in ipairs(blast_radius.changed_files) do
      table.insert(out, "  - " .. path)
    end
  else
    table.insert(out, "  - (none)")
  end

  table.insert(out, "- Text grep hits:")
  if #blast_radius.grep_hits > 0 then
    for _, hit in ipairs(blast_radius.grep_hits) do
      table.insert(out, string.format("  - %s:%d [%s] %s", hit.path, hit.line, hit.term, hit.text))
    end
  else
    table.insert(out, "  - (none)")
  end

  table.insert(out, "- Prior finding evidence locations:")
  if #blast_radius.finding_evidence > 0 then
    for _, item in ipairs(blast_radius.finding_evidence) do
      table.insert(
        out,
        string.format(
          "  - %s %s:%d-%d (%s)",
          tostring(item.finding_id or "-"),
          item.path,
          item.line_start,
          item.line_end,
          format_evidence_line(item.evidence)
        )
      )
    end
  else
    table.insert(out, "  - (none)")
  end

  return table.concat(out, "\n")
end

---@param ws_id string|nil
---@param prior_review_run_id string
---@param opts? table
---@return table|nil, string|nil
function M.start_incremental_rereview(ws_id, prior_review_run_id, opts)
  opts = opts or {}
  if type(opts) ~= "table" then
    return nil, "incremental re-review options must be a table"
  end

  local prior_run, _, found_ws_id = run_store.find_run_location(prior_review_run_id, ws_id)
  if not prior_run then
    return nil, "unknown prior review run: " .. tostring(prior_review_run_id)
  end

  local ws = workspace.get(found_ws_id)
  if not ws then
    return nil, "unknown workspace: " .. tostring(found_ws_id)
  end
  if workspace.is_read_only(ws) then
    return nil, "workspace is read-only"
  end

  local inc_scope, scope_err = M.compute_incremental_scope(ws.id, prior_run.review_run_id, opts)
  if not inc_scope then
    return nil, scope_err
  end

  local prior_findings = type(opts.prior_findings) == "table" and opts.prior_findings
    or review_run.list_findings(prior_run.review_run_id, ws.id)

  local blast_radius, br_err =
    M.compute_blast_radius(ws.id, inc_scope.base_ref, inc_scope.head_ref, prior_findings, {
      changed_files = inc_scope.changed_files,
      terms = opts.terms,
      max_terms = opts.max_terms,
      max_hits = opts.max_hits,
      max_hits_per_term = opts.max_hits_per_term,
    })
  if not blast_radius then
    return nil, br_err
  end

  local incremental_section =
    M.format_incremental_context(prior_run, inc_scope, prior_findings, blast_radius)

  local axes = opts.axes ~= nil and opts.axes or prior_run.axes
  local requirement = opts.requirement
  local requirement_text = opts.requirement_text
  if requirement == nil then
    if requirement_text == nil or requirement_text == prior_run.requirement_text then
      requirement = prior_run.requirement
      requirement_text = prior_run.requirement_text
    end
  elseif requirement_text == nil and vim.deep_equal(requirement, prior_run.requirement) then
    requirement_text = prior_run.requirement_text
  end
  local thread_id = trim_non_empty(opts.thread_id) or trim_non_empty(prior_run.thread_id)
  local target_thread_id = trim_non_empty(opts.target_thread_id)
    or trim_non_empty(prior_run.target_thread_id)

  local started, start_err = review_reviewer.start_reviewer_run({
    ws_id = ws.id,
    thread_id = thread_id,
    target_thread_id = target_thread_id,
    run_id = opts.run_id,
    requirement = requirement,
    requirement_text = requirement_text,
    command_outputs = opts.command_outputs,
    materialization_opts = opts.materialization_opts,
    axes = axes,
    scope = inc_scope.scope,
    snapshot_sha = inc_scope.snapshot_sha,
    parent_review_run_id = prior_run.review_run_id,
    incremental = true,
    blast_radius = blast_radius,
    changed_files = inc_scope.changed_files,
    extra_sections = incremental_section,
    goal = trim_non_empty(opts.goal) or string.format(
      "Incremental re-review of %s (%s..%s)",
      prior_run.review_run_id,
      inc_scope.base_ref:sub(1, 7),
      inc_scope.head_ref:sub(1, 7)
    ),
    completion = opts.completion,
    attachments = opts.attachments,
    workspace = opts.workspace,
    execution_workspace_id = opts.execution_workspace_id,
    tools = opts.tools,
    skills = opts.skills,
    model = opts.model,
    thinking = opts.thinking,
    foreground = opts.foreground,
    dedupe_key = opts.dedupe_key,
    provider = opts.provider,
    budget = opts.budget,
    command = opts.command,
    timeout_ms = opts.timeout_ms,
    silent = opts.silent,
    adopt = opts.adopt,
    title = trim_non_empty(opts.title) or ("Re-Review · " .. prior_run.review_run_id),
    on_complete = opts.on_complete,
  })
  if not started then
    return nil, start_err
  end

  started.incremental_scope = inc_scope
  started.blast_radius = blast_radius
  started.parent_review_run_id = prior_run.review_run_id
  started.requirement_change = review_requirement.diff_requirements(
    prior_run.requirement,
    prior_run.requirement_text,
    started.review_run and started.review_run.requirement or nil,
    started.review_run and started.review_run.requirement_text or nil
  )
  return started, nil
end

return M
