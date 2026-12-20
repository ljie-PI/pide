--- ReviewRun and Finding lifecycle, Spec-axis guard, and baseline management.
local review_refs = require("pide.review.refs")
local review_snapshot = require("pide.review.snapshot")
local run_store = require("pide.review.run_store")
local workspace = require("pide.workspace")

local M = {}

local nil_if_json_null = run_store.nil_if_json_null
local trim_non_empty = run_store.trim_non_empty

M.SEVERITIES = run_store.SEVERITIES
M.compute_head_snapshot = review_snapshot.compute_head_snapshot
M.restore_workspace = run_store.restore_workspace
M.reset = run_store.reset

local function allocate_id(tbl, explicit_raw, prefix, next_seq)
  local explicit_id = trim_non_empty(explicit_raw)
  if explicit_id then
    if tbl[explicit_id] then
      return nil,
        nil,
        string.format(
          "duplicate %s: %s",
          prefix == "revrun" and "review_run_id" or "finding_id",
          explicit_id
        )
    end
    local seq = run_store.parse_seq(explicit_id, prefix)
    return explicit_id, (seq and seq >= next_seq) and (seq + 1) or next_seq, nil
  end
  return prefix .. "-" .. tostring(next_seq), next_seq + 1, nil
end

---@param opts table
---@return PideReviewRun|nil, string|nil
function M.create_review_run(opts)
  if type(opts) ~= "table" then
    return nil, "review run options must be a table"
  end

  local ws, ws_err = run_store.resolve_workspace(opts.ws_id)
  if not ws then
    return nil, ws_err
  end
  if workspace.is_read_only(ws) then
    return nil, "workspace is read-only"
  end

  local thread_id = trim_non_empty(opts.thread_id)
  if not thread_id then
    return nil, "thread_id is required"
  end

  local axes, axes_err = run_store.validate_axes(opts.axes)
  if not axes then
    return nil, axes_err
  end

  local requirement, req_err = run_store.validate_requirement(opts.requirement, axes.spec)
  if req_err then
    return nil, req_err
  end

  local status = opts.status or "running"
  if not run_store.VALID_RUN_STATUSES[status] then
    return nil, "invalid review run status: " .. tostring(status)
  end

  local run_id = nil_if_json_null(opts.run_id)
  if run_id ~= nil then
    run_id = trim_non_empty(run_id)
    if not run_id then
      return nil, "run_id must be a non-empty string when provided"
    end
  end

  local target_thread_id = nil_if_json_null(opts.target_thread_id)
  if target_thread_id ~= nil then
    target_thread_id = trim_non_empty(target_thread_id)
    if not target_thread_id then
      return nil, "target_thread_id must be a non-empty string when provided"
    end
  end

  local parent_review_run_id = nil_if_json_null(opts.parent_review_run_id)
  if parent_review_run_id ~= nil then
    parent_review_run_id = trim_non_empty(parent_review_run_id)
    if not parent_review_run_id then
      return nil, "parent_review_run_id must be a non-empty string when provided"
    end
  end

  local blast_radius, br_err = run_store.validate_blast_radius(opts.blast_radius)
  if br_err then
    return nil, br_err
  end

  local command_outputs, cmd_err = run_store.validate_command_outputs(opts.command_outputs)
  if cmd_err then
    return nil, cmd_err
  end

  local requirement_text = nil_if_json_null(opts.requirement_text)
  if requirement_text ~= nil then
    requirement_text = trim_non_empty(requirement_text)
  end

  local frozen_scope
  if type(opts.frozen_scope) == "table" then
    local validated_frozen, frozen_err = run_store.validate_frozen_metadata(opts.frozen_scope)
    if not validated_frozen then
      return nil, frozen_err
    end
    frozen_scope = validated_frozen
  else
    local resolved_frozen, scope_err =
      review_refs.resolve_frozen_scope(ws.root, opts.scope or { kind = "uncommitted" }, {
        snapshot_sha = opts.snapshot_sha,
        include_unsaved_buffers = opts.include_unsaved_buffers == true,
      })
    if not resolved_frozen then
      return nil, scope_err
    end
    frozen_scope = resolved_frozen
  end

  local now = math.floor(tonumber(opts.created_at) or os.time())
  local run_scope = {
    kind = frozen_scope.kind,
    base_ref = frozen_scope.base_sha,
    head_ref = frozen_scope.head_sha,
    head_snapshot = frozen_scope.snapshot_sha,
  }

  local snapshot_sha = frozen_scope.snapshot_sha
  local head_sha = frozen_scope.head_sha
  local baseline
  if snapshot_sha then
    baseline = { kind = "snapshot", ref = snapshot_sha, recorded_at = now }
  else
    baseline = { kind = "commit", ref = head_sha, recorded_at = now }
  end

  local coverage, cov_err = run_store.validate_coverage(opts.coverage)
  if cov_err then
    return nil, cov_err
  end

  local st = run_store.ensure_ws_store(ws.id)
  local prev_next_seq = st.next_run_seq
  local review_run_id, next_seq, id_err =
    allocate_id(st.runs, opts.review_run_id, "revrun", st.next_run_seq)
  if id_err then
    return nil, id_err
  end

  local record = {
    review_run_id = review_run_id,
    ws_id = ws.id,
    source_origin = workspace.origin_of(ws),
    thread_id = thread_id,
    target_thread_id = target_thread_id,
    run_id = run_id,
    requirement = requirement,
    requirement_text = requirement_text,
    scope = run_scope,
    frozen = frozen_scope,
    coverage = coverage,
    partial_coverage = coverage and coverage.partial_coverage or nil,
    full_pass = nil,
    verdict = nil,
    command_outputs = command_outputs,
    unverified_observations = nil,
    rejected_findings = nil,
    base_ref = run_scope.base_ref,
    head_ref = run_scope.head_ref,
    head_sha = head_sha,
    snapshot_sha = snapshot_sha,
    axes = axes,
    baseline = baseline,
    parent_review_run_id = parent_review_run_id,
    incremental = opts.incremental == true or nil,
    blast_radius = blast_radius,
    status = status,
    created_at = now,
    updated_at = now,
  }

  st.runs[review_run_id] = record
  table.insert(st.run_order, review_run_id)
  st.next_run_seq = next_seq

  local ok, write_err = run_store.persist(ws, st)
  if not ok then
    st.runs[review_run_id] = nil
    table.remove(st.run_order)
    st.next_run_seq = prev_next_seq
    return nil, write_err
  end

  return vim.deepcopy(record), nil
end

---@param review_run_id string
---@param ws_id? string
---@return PideReviewRun|nil
function M.get_review_run(review_run_id, ws_id)
  local record = run_store.find_run_location(review_run_id, ws_id)
  return record and vim.deepcopy(record) or nil
end

---@param ws_id? string
---@param opts? { thread_id?: string, status?: string }
---@return PideReviewRun[]
function M.list_review_runs(ws_id, opts)
  opts = opts or {}
  local target_ws_id = ws_id
  if not target_ws_id then
    local cur = workspace.current()
    target_ws_id = cur and cur.id or nil
  end
  local st = run_store.get_ws_store(target_ws_id)
  if not st then
    return {}
  end

  local out = {}
  for _, id in ipairs(st.run_order) do
    local run = st.runs[id]
    if run then
      local match = true
      if opts.thread_id and run.thread_id ~= opts.thread_id then
        match = false
      end
      if opts.status and run.status ~= opts.status then
        match = false
      end
      if match then
        table.insert(out, vim.deepcopy(run))
      end
    end
  end
  return out
end

local function apply_non_empty_string_patch(target, patch, field)
  local val = patch[field]
  if val == nil then
    return true
  end
  if val == false then
    target[field] = nil
    return true
  end
  local trimmed = trim_non_empty(val)
  if not trimmed then
    return false, field .. " must be a non-empty string"
  end
  target[field] = trimmed
  return true
end

local function apply_optional_string_patch(target, patch, field)
  local val = patch[field]
  if val == nil then
    return
  end
  if val == false then
    target[field] = nil
  else
    target[field] = trim_non_empty(val)
  end
end

local function apply_enum_patch(target, patch, field, valid_set)
  local val = patch[field]
  if val == nil then
    return true
  end
  if val == false then
    target[field] = nil
    return true
  end
  if not valid_set[val] then
    return false, string.format("invalid %s: %s", field, tostring(val))
  end
  target[field] = val
  return true
end

---@param review_run_id string
---@param patch table
---@param ws_id? string
---@return PideReviewRun|nil, string|nil
function M.update_review_run(review_run_id, patch, ws_id)
  if type(patch) ~= "table" then
    return nil, "patch must be a table"
  end

  local existing, st, found_ws_id = run_store.find_run_location(review_run_id, ws_id)
  if not existing or not st then
    return nil, "unknown review run: " .. tostring(review_run_id)
  end

  local ws = workspace.get(found_ws_id)
  if not ws then
    return nil, "unknown workspace: " .. tostring(found_ws_id)
  end
  if workspace.is_read_only(ws) then
    return nil, "workspace is read-only"
  end

  local next_run = vim.deepcopy(existing)
  local now =
    math.max(existing.updated_at or 0, math.floor(tonumber(patch.updated_at) or os.time()))

  if patch.status ~= nil then
    if not run_store.VALID_RUN_STATUSES[patch.status] then
      return nil, "invalid review run status: " .. tostring(patch.status)
    end
    next_run.status = patch.status
  end

  local ok_run_id, run_id_err = apply_non_empty_string_patch(next_run, patch, "run_id")
  if not ok_run_id then
    return nil, run_id_err
  end

  if patch.axes ~= nil then
    local axes, axes_err = run_store.validate_axes(patch.axes)
    if not axes then
      return nil, axes_err
    end
    next_run.axes = axes
  end

  if patch.requirement ~= nil or patch.axes ~= nil then
    local candidate_req = patch.requirement ~= nil and patch.requirement or next_run.requirement
    if patch.requirement == false then
      candidate_req = nil
    end
    local req, req_err = run_store.validate_requirement(candidate_req, next_run.axes.spec)
    if req_err then
      return nil, req_err
    end
    next_run.requirement = req
  end

  if patch.refresh_baseline == true then
    if next_run.scope.kind == "uncommitted" then
      local include_unsaved = next_run.frozen and next_run.frozen.includes_unsaved_buffers == true
        or false
      local refreshed_frozen, snap_err = review_refs.resolve_frozen_scope(
        ws.root,
        { kind = "uncommitted", base_ref = next_run.scope.base_ref },
        { include_unsaved_buffers = include_unsaved }
      )
      if not refreshed_frozen then
        return nil, snap_err
      end
      next_run.frozen = refreshed_frozen
      next_run.scope.head_snapshot = refreshed_frozen.snapshot_sha
      next_run.snapshot_sha = refreshed_frozen.snapshot_sha
      next_run.baseline = {
        kind = "snapshot",
        ref = refreshed_frozen.snapshot_sha,
        recorded_at = now,
      }
    else
      next_run.head_sha = next_run.scope.head_ref
      next_run.baseline = { kind = "commit", ref = next_run.scope.head_ref, recorded_at = now }
    end
  elseif patch.baseline ~= nil then
    local bl, bl_err = run_store.validate_baseline(patch.baseline, now)
    if bl_err then
      return nil, bl_err
    end
    next_run.baseline = bl
  end

  if patch.coverage ~= nil then
    if patch.coverage == false then
      next_run.coverage = nil
      next_run.partial_coverage = nil
    else
      local cov, cov_err = run_store.validate_coverage(patch.coverage)
      if cov_err then
        return nil, cov_err
      end
      next_run.coverage = cov
      next_run.partial_coverage = cov.partial_coverage
    end
  end

  local ok_verdict, verdict_err =
    apply_enum_patch(next_run, patch, "verdict", run_store.VALID_VERDICTS)
  if not ok_verdict then
    return nil, verdict_err
  end

  if patch.full_pass ~= nil then
    next_run.full_pass = patch.full_pass == true and next_run.partial_coverage ~= true
  end

  apply_optional_string_patch(next_run, patch, "requirement_text")

  if patch.command_outputs ~= nil then
    if patch.command_outputs == false then
      next_run.command_outputs = nil
    else
      local cmds, cmd_err = run_store.validate_command_outputs(patch.command_outputs)
      if cmd_err then
        return nil, cmd_err
      end
      next_run.command_outputs = cmds
    end
  end

  if patch.unverified_observations ~= nil then
    if patch.unverified_observations == false then
      next_run.unverified_observations = nil
    else
      local obs, obs_err = run_store.validate_unverified_observations(patch.unverified_observations)
      if obs_err then
        return nil, obs_err
      end
      next_run.unverified_observations = obs
    end
  end

  if patch.rejected_findings ~= nil then
    if patch.rejected_findings == false then
      next_run.rejected_findings = nil
    else
      local rej, rej_err = run_store.validate_unverified_observations(patch.rejected_findings)
      if rej_err then
        return nil, rej_err
      end
      next_run.rejected_findings = rej
    end
  end

  local ok_target_tid, target_tid_err =
    apply_non_empty_string_patch(next_run, patch, "target_thread_id")
  if not ok_target_tid then
    return nil, target_tid_err
  end

  if patch.clear_active_rework == true then
    next_run.rework_route = nil
    next_run.rework_thread_id = nil
    next_run.rework_run_id = nil
    next_run.rework_finding_ids = nil
    next_run.rework_target_origin = nil
    next_run.rework_target_unverified = nil
    next_run.rework_delivery_id = nil
    next_run.rework_revision = nil
    next_run.rework_status = nil
    next_run.rework_reason = nil
  end

  local ok_rw_route, rw_route_err =
    apply_enum_patch(next_run, patch, "rework_route", run_store.VALID_REWORK_ROUTES)
  if not ok_rw_route then
    return nil, rw_route_err
  end

  for _, field in ipairs({
    "rework_thread_id",
    "rework_run_id",
    "rework_delivery_id",
    "rework_revision",
    "finalized_revision",
  }) do
    local ok_field, field_err = apply_non_empty_string_patch(next_run, patch, field)
    if not ok_field then
      return nil, field_err
    end
  end

  if patch.rework_finding_ids ~= nil then
    if patch.rework_finding_ids == false then
      next_run.rework_finding_ids = nil
    else
      local fids, fid_err = run_store.validate_string_list(patch.rework_finding_ids)
      if fid_err then
        return nil, "rework_finding_ids: " .. fid_err
      end
      next_run.rework_finding_ids = (fids and #fids > 0) and fids or nil
    end
  end

  if patch.rework_target_origin ~= nil then
    if patch.rework_target_origin == false then
      next_run.rework_target_origin = nil
      next_run.rework_target_unverified = nil
    else
      local origin = workspace.origin_of(patch.rework_target_origin)
      if not origin then
        return nil, "invalid rework_target_origin"
      end
      next_run.rework_target_origin = origin
      next_run.rework_target_unverified = nil
    end
  end

  local ok_rw_status, rw_status_err =
    apply_enum_patch(next_run, patch, "rework_status", run_store.VALID_REWORK_STATUSES)
  if not ok_rw_status then
    return nil, rw_status_err
  end

  for _, field in ipairs({ "rework_reason", "failure_reason", "recovered_state" }) do
    apply_optional_string_patch(next_run, patch, field)
  end

  if patch.rework_dispatches ~= nil then
    if patch.rework_dispatches == false then
      next_run.rework_dispatches = nil
    else
      local dispatches, disp_err = run_store.validate_rework_dispatches(patch.rework_dispatches)
      if disp_err then
        return nil, disp_err
      end
      next_run.rework_dispatches = dispatches
    end
  end

  if patch.interrupted ~= nil then
    next_run.interrupted = patch.interrupted == true or nil
  end

  if patch.blast_radius ~= nil then
    if patch.blast_radius == false then
      next_run.blast_radius = nil
    else
      local br, br_err = run_store.validate_blast_radius(patch.blast_radius)
      if br_err then
        return nil, br_err
      end
      next_run.blast_radius = br
    end
  end

  next_run.updated_at = now
  st.runs[review_run_id] = next_run

  local ok, write_err = run_store.persist(ws, st)
  if not ok then
    st.runs[review_run_id] = existing
    return nil, write_err
  end

  return vim.deepcopy(next_run), nil
end

---@param review_run_id string
---@param finding_opts table
---@param ws_id? string
---@return PideFinding|nil, string|nil
function M.add_finding(review_run_id, finding_opts, ws_id)
  if type(finding_opts) ~= "table" then
    return nil, "finding options must be a table"
  end

  local run, st, found_ws_id = run_store.find_run_location(review_run_id, ws_id)
  if not run or not st then
    return nil, "unknown review run: " .. tostring(review_run_id)
  end

  local ws = workspace.get(found_ws_id)
  if not ws then
    return nil, "unknown workspace: " .. tostring(found_ws_id)
  end
  if workspace.is_read_only(ws) then
    return nil, "workspace is read-only"
  end

  local raw_file = trim_non_empty(finding_opts.file)
  if not raw_file then
    return nil, "finding file is required"
  end
  local rel_file = workspace.relative_path(ws.root, raw_file) or raw_file

  local side = finding_opts.side or "modified"
  if not run_store.VALID_SIDES[side] then
    return nil, "invalid finding side: " .. tostring(side)
  end

  local range, range_err = run_store.validate_range(finding_opts.range)
  if not range then
    return nil, range_err
  end

  local severity = finding_opts.severity
  if not run_store.VALID_SEVERITIES[severity] then
    return nil,
      string.format(
        "invalid finding severity %q (expected must_fix, should_fix, or nit)",
        tostring(severity)
      )
  end

  local axis = nil_if_json_null(finding_opts.axis)
  if axis ~= nil and not run_store.VALID_AXES[axis] then
    return nil,
      string.format("invalid finding axis %q (expected standards or spec)", tostring(axis))
  end

  local evidence, ev_err = run_store.validate_evidence(finding_opts.evidence)
  if not evidence then
    return nil, ev_err
  end

  local summary = trim_non_empty(finding_opts.summary)
  if not summary then
    return nil, "finding summary is required"
  end

  local comment_id = nil_if_json_null(finding_opts.comment_id)
  if comment_id ~= nil then
    comment_id = trim_non_empty(comment_id)
    if not comment_id then
      return nil, "comment_id must be a non-empty string when provided"
    end
  end

  local base_ref = trim_non_empty(finding_opts.base_ref) or run.scope.base_ref
  local head_ref = trim_non_empty(finding_opts.head_ref)
    or run.scope.head_ref
    or run.scope.head_snapshot
  local target_ref
  if finding_opts.target_ref ~= nil then
    target_ref = trim_non_empty(finding_opts.target_ref)
  elseif side == "modified" and run.scope.head_ref ~= nil then
    target_ref = run.scope.head_ref
  end
  local revision = trim_non_empty(finding_opts.revision)
    or (run.baseline and run.baseline.ref)
    or nil

  local prev_next_seq = st.next_finding_seq
  local finding_id, next_seq, id_err =
    allocate_id(st.findings, finding_opts.finding_id, "finding", st.next_finding_seq)
  if id_err then
    return nil, id_err
  end

  local finding = {
    finding_id = finding_id,
    review_run_id = run.review_run_id,
    comment_id = comment_id,
    file = rel_file,
    side = side,
    range = range,
    base_ref = base_ref,
    target_ref = target_ref,
    head_ref = head_ref,
    axis = axis,
    severity = severity,
    evidence = evidence,
    summary = summary,
    revision = revision,
  }

  st.findings[finding_id] = finding
  table.insert(st.finding_order, finding_id)
  st.next_finding_seq = next_seq

  local ok, write_err = run_store.persist(ws, st)
  if not ok then
    st.findings[finding_id] = nil
    table.remove(st.finding_order)
    st.next_finding_seq = prev_next_seq
    return nil, write_err
  end

  return vim.deepcopy(finding), nil
end

---@param review_run_id_or_opts? string|table
---@param ws_id? string
---@return PideFinding[]
function M.list_findings(review_run_id_or_opts, ws_id)
  local filter_run_id = nil
  local filter_severity = nil
  local target_ws_id = ws_id

  if type(review_run_id_or_opts) == "string" then
    filter_run_id = review_run_id_or_opts
  elseif type(review_run_id_or_opts) == "table" then
    filter_run_id = review_run_id_or_opts.review_run_id
    filter_severity = review_run_id_or_opts.severity
    target_ws_id = review_run_id_or_opts.ws_id or target_ws_id
  end

  local st
  if target_ws_id then
    st = run_store.get_ws_store(target_ws_id)
  elseif filter_run_id then
    local _, found_st = run_store.find_run_location(filter_run_id, nil)
    st = found_st
  else
    local cur = workspace.current()
    st = run_store.get_ws_store(cur and cur.id or nil)
  end
  if not st then
    return {}
  end

  local out = {}
  for _, id in ipairs(st.finding_order) do
    local f = st.findings[id]
    if f then
      local match = true
      if filter_run_id and f.review_run_id ~= filter_run_id then
        match = false
      end
      if filter_severity and f.severity ~= filter_severity then
        match = false
      end
      if match then
        table.insert(out, vim.deepcopy(f))
      end
    end
  end
  return out
end

---@param finding_id string
---@param ws_id? string
---@return PideFinding|nil
function M.get_finding(finding_id, ws_id)
  local finding = run_store.find_finding_location(finding_id, ws_id)
  return finding and vim.deepcopy(finding) or nil
end

---@param comment_id string
---@param ws_id? string
---@param review_run_id? string
---@return PideFinding|nil, PideReviewRun|nil, string|nil
function M.find_finding_by_comment_id(comment_id, ws_id, review_run_id)
  local cid = trim_non_empty(comment_id)
  if not cid then
    return nil, nil, nil
  end
  local expected_run_id = trim_non_empty(review_run_id)
  for _, item in ipairs(run_store.iter_stores(ws_id)) do
    local st = item.store
    for _, fid in ipairs(st.finding_order) do
      local f = st.findings[fid]
      if
        f
        and f.comment_id == cid
        and (not expected_run_id or f.review_run_id == expected_run_id)
      then
        local run = st.runs[f.review_run_id]
        return vim.deepcopy(f), run and vim.deepcopy(run) or nil, item.ws_id
      end
    end
  end
  return nil, nil, nil
end

---@param ws_id string|nil
---@param review_run_id string
---@param finding_id string
---@param dispatch table
---@return PideFinding|nil, string|nil
function M.record_finding_dispatch(ws_id, review_run_id, finding_id, dispatch)
  local run, st, found_ws_id = run_store.find_run_location(review_run_id, ws_id)
  if not run or not st then
    return nil, "unknown review run: " .. tostring(review_run_id)
  end

  local ws = workspace.get(found_ws_id)
  if not ws then
    return nil, "unknown workspace: " .. tostring(found_ws_id)
  end
  if workspace.is_read_only(ws) then
    return nil, "workspace is read-only"
  end

  local existing = st.findings[finding_id]
  if not existing or existing.review_run_id ~= run.review_run_id then
    return nil, "unknown finding: " .. tostring(finding_id)
  end

  local entry, entry_err = run_store.validate_dispatch(dispatch)
  if not entry then
    return nil, entry_err
  end

  local next_finding = vim.deepcopy(existing)
  local runs = type(next_finding.dispatched_runs) == "table" and next_finding.dispatched_runs or {}
  local replaced = false
  for i, prev in ipairs(runs) do
    if prev.run_id == entry.run_id then
      runs[i] = {
        run_id = entry.run_id,
        thread_id = entry.thread_id or prev.thread_id,
        role = entry.role or prev.role,
        created_at = prev.created_at or entry.created_at,
        execution_origin = entry.execution_origin or prev.execution_origin,
      }
      entry = runs[i]
      replaced = true
      break
    end
  end
  if not replaced then
    table.insert(runs, entry)
  end

  local latest = runs[#runs]
  next_finding.dispatched_runs = runs
  next_finding.dispatched_run_id = latest.run_id
  next_finding.dispatched_thread_id = latest.thread_id
  next_finding.dispatched_at = latest.created_at

  st.findings[finding_id] = next_finding
  local ok, write_err = run_store.persist(ws, st)
  if not ok then
    st.findings[finding_id] = existing
    return nil, write_err
  end

  return vim.deepcopy(next_finding), nil
end

---@param ws_id string|nil
---@param review_run_id string
---@return PideReworkDispatch[]
function M.get_rework_dispatches(ws_id, review_run_id)
  local run = run_store.find_run_location(review_run_id, ws_id)
  if not run or type(run.rework_dispatches) ~= "table" then
    return {}
  end
  return vim.deepcopy(run.rework_dispatches)
end

---@param ws_id string|nil
---@param review_run_id string|nil
---@param finding_id string
---@return PideFindingDispatch[]
function M.get_finding_dispatches(ws_id, review_run_id, finding_id)
  local finding = run_store.find_finding_location(finding_id, ws_id)
  if not finding then
    return {}
  end
  local expected_run_id = trim_non_empty(review_run_id)
  if expected_run_id and finding.review_run_id ~= expected_run_id then
    return {}
  end
  if type(finding.dispatched_runs) ~= "table" then
    return {}
  end
  return vim.deepcopy(finding.dispatched_runs)
end

---@param ws_id string|nil
---@param run_id string
---@return table|nil
function M.find_by_run_id(ws_id, run_id)
  local rid = trim_non_empty(run_id)
  if not rid then
    return nil
  end
  local stores = run_store.iter_stores(ws_id)
  for _, item in ipairs(stores) do
    local st = item.store
    for _, fid in ipairs(st.finding_order) do
      local f = st.findings[fid]
      if f then
        local matched_dispatch = nil
        if type(f.dispatched_runs) == "table" then
          for _, d in ipairs(f.dispatched_runs) do
            if d.run_id == rid then
              matched_dispatch = d
              break
            end
          end
        end
        if not matched_dispatch and f.dispatched_run_id == rid then
          matched_dispatch = {
            run_id = rid,
            thread_id = f.dispatched_thread_id,
            role = nil,
            created_at = f.dispatched_at or 0,
          }
        end
        if matched_dispatch then
          local review_run = st.runs[f.review_run_id]
          return {
            kind = "finding_dispatch",
            ws_id = item.ws_id,
            review_run_id = f.review_run_id,
            finding_id = f.finding_id,
            run_id = matched_dispatch.run_id,
            thread_id = matched_dispatch.thread_id,
            review_run = review_run and vim.deepcopy(review_run) or nil,
            finding = vim.deepcopy(f),
            dispatch = vim.deepcopy(matched_dispatch),
          }
        end
      end
    end
  end

  for _, item in ipairs(stores) do
    local st = item.store
    for _, rev_id in ipairs(st.run_order) do
      local run = st.runs[rev_id]
      if run and run.run_id == rid then
        return {
          kind = "reviewer_run",
          ws_id = item.ws_id,
          review_run_id = run.review_run_id,
          finding_id = nil,
          run_id = run.run_id,
          thread_id = run.thread_id,
          review_run = vim.deepcopy(run),
          finding = nil,
          dispatch = nil,
        }
      end
    end
  end

  return nil
end

return M
