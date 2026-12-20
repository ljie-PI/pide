--- Schema validation, in-memory store, and `.pide/reviews.json` persistence for ReviewRun/Finding.
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local REVIEWS_FILE = "reviews.json"
local SCHEMA_VERSION = 1

M.VALID_REQUIREMENT_KINDS = { issue = true, plan = true, task_spec = true, dispatch = true }
M.VALID_RUN_STATUSES = { running = true, completed = true, failed = true, cancelled = true }
M.VALID_SEVERITIES = { must_fix = true, should_fix = true, nit = true }
M.VALID_AXES = { standards = true, spec = true }
M.VALID_EVIDENCE_KINDS = { file_line = true, command_output = true, spec_clause = true }
M.VALID_SIDES = { base = true, modified = true }
M.VALID_BASELINE_KINDS = { commit = true, snapshot = true }
M.VALID_REWORK_ROUTES = { follow_up = true, subagent = true }
M.VALID_REWORK_STATUSES = {
  submitted = true,
  queued = true,
  accepted = true,
  consumed = true,
  handled = true,
  withdrawn = true,
  drained = true,
  rejected = true,
  failed = true,
  unknown = true,
  terminated = true,
  preempted = true,
  dispatched = true,
}
M.VALID_VERDICTS = { pass = true, incomplete = true, findings_found = true }
M.VALID_COVERAGE_STATUSES = { full = true, partial = true }
M.VALID_FROZEN_SOURCES = { git_refs = true, worktree_snapshot = true, snapshot = true }
M.VALID_SCOPE_KINDS = {
  uncommitted = true,
  branch = true,
  commit = true,
  merge_base = true,
  refs = true,
}

M.SEVERITIES = { "must_fix", "should_fix", "nit" }

---@class PideReviewRequirement
---@field kind "issue"|"plan"|"task_spec"|"dispatch"
---@field ref string
---@field path? string
---@field revision? string

---@class PideReviewRunScope
---@field kind "uncommitted"|"branch"|"commit"|"merge_base"|"refs"
---@field base_ref string
---@field head_ref string|nil
---@field head_snapshot? string

---@class PideReviewAxes
---@field standards boolean
---@field spec boolean

---@class PideReviewBaseline
---@field kind "commit"|"snapshot"
---@field ref string
---@field recorded_at integer

---@class PideBlastRadiusGrepHit
---@field term string
---@field path string
---@field line integer
---@field text string

---@class PideBlastRadiusFindingEvidence
---@field finding_id string|nil
---@field path string
---@field line_start integer
---@field line_end integer
---@field evidence PideFindingEvidence|string|nil

---@class PideBlastRadius
---@field changed_files string[]
---@field grep_hits PideBlastRadiusGrepHit[]
---@field finding_evidence PideBlastRadiusFindingEvidence[]

---@class PideReworkDispatchTarget
---@field kind "thread"|"subagent"
---@field thread_id string|nil
---@field run_id string|nil
---@field origin? PideWorkspaceOrigin|nil

---@class PideReworkDispatch
---@field dispatch_id string
---@field review_run_id string
---@field revision string|nil
---@field finding_ids string[]
---@field route "follow_up"|"subagent"
---@field target PideReworkDispatchTarget
---@field delivery_id string|nil
---@field status string
---@field reason string|nil
---@field created_at integer
---@field updated_at integer

---@class PideReviewRun
---@field review_run_id string
---@field ws_id string
---@field source_origin? PideWorkspaceOrigin|nil
---@field source_origin_unverified? boolean|nil
---@field thread_id string
---@field target_thread_id string|nil
---@field run_id string|nil
---@field requirement PideReviewRequirement|nil
---@field scope PideReviewRunScope
---@field base_ref string|nil
---@field head_ref string|nil
---@field head_sha string|nil
---@field snapshot_sha string|nil
---@field axes PideReviewAxes
---@field baseline PideReviewBaseline|nil
---@field parent_review_run_id string|nil
---@field incremental boolean|nil
---@field blast_radius PideBlastRadius|nil
---@field rework_route "follow_up"|"subagent"|nil
---@field rework_thread_id string|nil
---@field rework_run_id string|nil
---@field rework_finding_ids string[]|nil
---@field rework_target_origin? PideWorkspaceOrigin|nil
---@field rework_target_unverified? boolean|nil
---@field rework_delivery_id string|nil
---@field rework_revision string|nil
---@field rework_status string|nil
---@field rework_reason string|nil
---@field rework_dispatches PideReworkDispatch[]|nil
---@field failure_reason string|nil
---@field interrupted boolean|nil
---@field recovered_state string|nil
---@field finalized_revision string|nil
---@field status "running"|"completed"|"failed"|"cancelled"
---@field created_at integer
---@field updated_at integer

---@class PideFindingEvidence
---@field kind "file_line"|"command_output"|"spec_clause"
---@field ref string
---@field text? string

---@class PideFindingDispatch
---@field run_id string
---@field thread_id string|nil
---@field role string|nil
---@field created_at integer
---@field execution_origin? PideWorkspaceOrigin|nil

---@class PideFinding
---@field finding_id string
---@field review_run_id string
---@field comment_id string|nil
---@field file string
---@field side "base"|"modified"
---@field range { start_line: integer, end_line: integer }
---@field base_ref string|nil
---@field target_ref string|nil
---@field head_ref string|nil
---@field axis "standards"|"spec"|nil
---@field severity "must_fix"|"should_fix"|"nit"
---@field evidence PideFindingEvidence
---@field summary string
---@field revision string|nil
---@field dispatched_run_id string|nil
---@field dispatched_thread_id string|nil
---@field dispatched_at integer|nil
---@field dispatched_runs PideFindingDispatch[]|nil

---@class PideReviewRunStore
---@field runs table<string, PideReviewRun>
---@field run_order string[]
---@field findings table<string, PideFinding>
---@field finding_order string[]
---@field next_run_seq integer
---@field next_finding_seq integer

---@type table<string, PideReviewRunStore>
local stores_by_ws = {}
local loaded_stores = setmetatable({}, { __mode = "k" })

---@param v any
---@return any
function M.nil_if_json_null(v)
  if v == nil or v == vim.NIL then
    return nil
  end
  return v
end

---@param v any
---@return string|nil
function M.trim_non_empty(v)
  v = M.nil_if_json_null(v)
  if type(v) ~= "string" then
    return nil
  end
  local trimmed = vim.trim(v)
  return trimmed ~= "" and trimmed or nil
end

---@param id any
---@param prefix string
---@return integer|nil
function M.parse_seq(id, prefix)
  if type(id) ~= "string" then
    return nil
  end
  local num = id:match("^" .. prefix .. "%-(%d+)$")
  return num and tonumber(num) or nil
end

---@param axes_in any
---@return PideReviewAxes|nil, string|nil
function M.validate_axes(axes_in)
  if axes_in == nil then
    return { standards = true, spec = true }, nil
  end
  if type(axes_in) ~= "table" then
    return nil, "axes must be a table"
  end
  local standards = axes_in.standards ~= false
  local spec = axes_in.spec ~= false
  if not standards and not spec then
    return nil, "at least one review axis (standards or spec) must be enabled"
  end
  return { standards = standards, spec = spec }, nil
end

---@param req any
---@param spec_enabled boolean
---@return PideReviewRequirement|nil, string|nil
function M.validate_requirement(req, spec_enabled)
  req = M.nil_if_json_null(req)
  if req == nil then
    if spec_enabled then
      return nil,
        "Spec-axis review requires a requirement source"
          .. " (kind: issue|plan|task_spec|dispatch, non-empty ref);"
          .. " provide requirement or set axes.spec = false"
    end
    return nil, nil
  end
  if type(req) ~= "table" then
    return nil, "Spec-axis review requirement must be a table with kind and ref"
  end
  if not M.VALID_REQUIREMENT_KINDS[req.kind] then
    return nil,
      string.format(
        "Spec-axis review requirement has invalid kind %q"
          .. " (expected issue, plan, task_spec, or dispatch)",
        tostring(req.kind)
      )
  end
  local ref = M.trim_non_empty(req.ref)
  if not ref then
    return nil, "Spec-axis review requirement must provide a non-empty ref"
  end
  local path = M.nil_if_json_null(req.path)
  if path ~= nil then
    path = M.trim_non_empty(path)
    if not path then
      return nil, "requirement.path must be a non-empty string when provided"
    end
  end
  local revision = M.nil_if_json_null(req.revision)
  if revision ~= nil then
    revision = M.trim_non_empty(revision)
    if not revision then
      return nil, "requirement.revision must be a non-empty string when provided"
    end
  end
  return { kind = req.kind, ref = ref, path = path, revision = revision }, nil
end

---@param baseline any
---@param fallback_ts? integer
---@return PideReviewBaseline|nil, string|nil
function M.validate_baseline(baseline, fallback_ts)
  baseline = M.nil_if_json_null(baseline)
  if baseline == nil then
    return nil, nil
  end
  if type(baseline) ~= "table" then
    return nil, "baseline must be a table"
  end
  if not M.VALID_BASELINE_KINDS[baseline.kind] then
    return nil,
      string.format(
        "invalid baseline kind %q (expected commit or snapshot)",
        tostring(baseline.kind)
      )
  end
  local ref = M.trim_non_empty(baseline.ref)
  if not ref then
    return nil, "baseline.ref must be a non-empty string"
  end
  local recorded_at = math.floor(tonumber(baseline.recorded_at) or fallback_ts or os.time())
  return { kind = baseline.kind, ref = ref, recorded_at = recorded_at }, nil
end

---@param ev any
---@return PideFindingEvidence|nil, string|nil
function M.validate_evidence(ev)
  ev = M.nil_if_json_null(ev)
  if type(ev) ~= "table" then
    return nil, "finding evidence is required (kind: file_line|command_output|spec_clause, ref)"
  end
  if not M.VALID_EVIDENCE_KINDS[ev.kind] then
    return nil,
      string.format(
        "invalid evidence kind %q (expected file_line, command_output, or spec_clause)",
        tostring(ev.kind)
      )
  end
  local ref = M.trim_non_empty(ev.ref)
  if not ref then
    return nil, "finding evidence must provide a non-empty ref"
  end
  local text = M.nil_if_json_null(ev.text)
  if text ~= nil and type(text) ~= "string" then
    return nil, "finding evidence text must be a string"
  end
  return { kind = ev.kind, ref = ref, text = text }, nil
end

---@param r any
---@return { start_line: integer, end_line: integer }|nil, string|nil
function M.validate_range(r)
  if type(r) ~= "table" then
    return nil, "finding range is required ({ start_line, end_line })"
  end
  local s = tonumber(r.start_line)
  local e = tonumber(r.end_line)
  if not s or not e then
    return nil, "finding range start_line and end_line must be positive integers"
  end
  s = math.floor(s)
  e = math.floor(e)
  if s < 1 or e < s then
    return nil, "finding range requires 1 <= start_line <= end_line"
  end
  return { start_line = s, end_line = e }, nil
end

---@param dispatch any
---@param fallback_ts? integer
---@return PideFindingDispatch|nil, string|nil
function M.validate_dispatch(dispatch, fallback_ts)
  dispatch = M.nil_if_json_null(dispatch)
  if type(dispatch) ~= "table" then
    return nil, "dispatch record must be a table"
  end
  local run_id = M.trim_non_empty(dispatch.run_id)
  if not run_id then
    return nil, "dispatch.run_id is required"
  end
  local thread_id = M.nil_if_json_null(dispatch.thread_id)
  if thread_id ~= nil then
    thread_id = M.trim_non_empty(thread_id)
    if not thread_id then
      return nil, "dispatch.thread_id must be a non-empty string when provided"
    end
  end
  local role = M.nil_if_json_null(dispatch.role)
  if role ~= nil then
    role = M.trim_non_empty(role)
    if not role then
      return nil, "dispatch.role must be a non-empty string when provided"
    end
  end
  local created_at = math.floor(tonumber(dispatch.created_at) or fallback_ts or os.time())
  local execution_origin = workspace.origin_of(M.nil_if_json_null(dispatch.execution_origin))
  return {
    run_id = run_id,
    thread_id = thread_id,
    role = role,
    created_at = created_at,
    execution_origin = execution_origin,
  },
    nil
end

---@param value any
---@return string[]|nil, string|nil
function M.validate_string_list(value)
  value = M.nil_if_json_null(value)
  if value == nil then
    return nil, nil
  end
  if type(value) ~= "table" or not vim.islist(value) then
    return nil, "expected a list of strings"
  end
  local out = {}
  local seen = {}
  for _, item in ipairs(value) do
    local s = M.trim_non_empty(item)
    if not s then
      return nil, "list entries must be non-empty strings"
    end
    if not seen[s] then
      seen[s] = true
      table.insert(out, s)
    end
  end
  return out, nil
end

---@param br any
---@return PideBlastRadius|nil, string|nil
function M.validate_blast_radius(br)
  br = M.nil_if_json_null(br)
  if br == nil then
    return nil, nil
  end
  if type(br) ~= "table" then
    return nil, "blast_radius must be a table"
  end

  local changed_files = {}
  local raw_files = M.nil_if_json_null(br.changed_files)
  if raw_files ~= nil then
    if type(raw_files) ~= "table" or not vim.islist(raw_files) then
      return nil, "blast_radius.changed_files must be a list"
    end
    for _, f in ipairs(raw_files) do
      local path = M.trim_non_empty(f)
      if path then
        table.insert(changed_files, (path:gsub("\\", "/")))
      end
    end
  end

  local grep_hits = {}
  local raw_hits = M.nil_if_json_null(br.grep_hits)
  if raw_hits ~= nil then
    if type(raw_hits) ~= "table" or not vim.islist(raw_hits) then
      return nil, "blast_radius.grep_hits must be a list"
    end
    for _, hit in ipairs(raw_hits) do
      if type(hit) == "table" then
        local term = M.trim_non_empty(hit.term)
        local path = M.trim_non_empty(hit.path)
        local line = tonumber(M.nil_if_json_null(hit.line))
        if term and path and line and line >= 1 then
          table.insert(grep_hits, {
            term = term,
            path = path:gsub("\\", "/"),
            line = math.floor(line),
            text = type(M.nil_if_json_null(hit.text)) == "string" and hit.text or "",
          })
        end
      end
    end
  end

  local finding_evidence = {}
  local raw_ev = M.nil_if_json_null(br.finding_evidence)
  if raw_ev ~= nil then
    if type(raw_ev) ~= "table" or not vim.islist(raw_ev) then
      return nil, "blast_radius.finding_evidence must be a list"
    end
    for _, item in ipairs(raw_ev) do
      if type(item) == "table" then
        local path = M.trim_non_empty(item.path)
        local ls = math.max(1, math.floor(tonumber(M.nil_if_json_null(item.line_start)) or 1))
        local le = math.max(ls, math.floor(tonumber(M.nil_if_json_null(item.line_end)) or ls))
        local ev = M.nil_if_json_null(item.evidence)
        if path then
          table.insert(finding_evidence, {
            finding_id = M.trim_non_empty(item.finding_id),
            path = path:gsub("\\", "/"),
            line_start = ls,
            line_end = le,
            evidence = type(ev) == "table" and vim.deepcopy(ev) or ev,
          })
        end
      end
    end
  end

  return {
    changed_files = changed_files,
    grep_hits = grep_hits,
    finding_evidence = finding_evidence,
  },
    nil
end

---@param rel_path any
---@return boolean
function M.is_pide_path(rel_path)
  return rel_path == ".pide" or (type(rel_path) == "string" and vim.startswith(rel_path, ".pide/"))
end

---@param raw_omitted any
---@return table[]
function M.normalize_omitted_files(raw_omitted)
  local omitted = {}
  raw_omitted = M.nil_if_json_null(raw_omitted)
  if type(raw_omitted) == "table" and vim.islist(raw_omitted) then
    for _, item in ipairs(raw_omitted) do
      if type(item) == "table" then
        local path = M.trim_non_empty(item.path)
        local reason = M.trim_non_empty(item.reason)
        if path and reason then
          local old_path = M.trim_non_empty(item.old_path)
          table.insert(omitted, {
            path = (path:gsub("\\", "/")),
            old_path = old_path and (old_path:gsub("\\", "/")) or nil,
            status = M.trim_non_empty(item.status),
            reason = reason,
            detail = M.trim_non_empty(item.detail),
          })
        end
      end
    end
  end
  return omitted
end

---@param total_files? number
---@param covered_files? number
---@param omitted_files? table[]
---@param force_partial? boolean
---@return table
function M.build_coverage(total_files, covered_files, omitted_files, force_partial)
  local omitted = omitted_files or {}
  local partial = force_partial == true or #omitted > 0
  return {
    status = partial and "partial" or "full",
    partial_coverage = partial,
    full_coverage = not partial,
    total_files = math.max(0, math.floor(tonumber(total_files) or 0)),
    covered_files = math.max(0, math.floor(tonumber(covered_files) or 0)),
    omitted_count = #omitted,
    omitted_files = omitted,
  }
end

---@param frozen any
---@return table|nil, string|nil
function M.validate_frozen_metadata(frozen)
  frozen = M.nil_if_json_null(frozen)
  if frozen == nil then
    return nil, nil
  end
  if type(frozen) ~= "table" then
    return nil, "frozen metadata must be a table"
  end
  local base_sha = M.trim_non_empty(frozen.base_sha)
  local target_sha = M.trim_non_empty(frozen.target_sha)
    or M.trim_non_empty(frozen.head_sha)
    or M.trim_non_empty(frozen.snapshot_sha)
  if not base_sha or not target_sha then
    return nil, "frozen metadata requires base_sha and target_sha"
  end

  local files = {}
  local raw_files = M.nil_if_json_null(frozen.files)
  if type(raw_files) == "table" and vim.islist(raw_files) then
    for _, item in ipairs(raw_files) do
      if type(item) == "table" then
        local path = M.trim_non_empty(item.path)
        if path then
          local old_path = M.trim_non_empty(item.old_path)
          table.insert(files, {
            path = (path:gsub("\\", "/")),
            old_path = old_path and (old_path:gsub("\\", "/")) or nil,
            status = M.trim_non_empty(item.status) or "M",
            binary = item.binary == true or nil,
          })
        end
      end
    end
  end

  local omitted_files = M.normalize_omitted_files(frozen.omitted_files)

  local unsaved = {}
  local raw_unsaved = M.nil_if_json_null(frozen.unsaved_buffer_files)
  if type(raw_unsaved) == "table" and vim.islist(raw_unsaved) then
    for _, p in ipairs(raw_unsaved) do
      local path = M.trim_non_empty(p)
      if path then
        table.insert(unsaved, (path:gsub("\\", "/")))
      end
    end
  end

  local src = M.trim_non_empty(frozen.source)
  if not M.VALID_FROZEN_SOURCES[src] then
    src = M.trim_non_empty(frozen.snapshot_sha) and "worktree_snapshot" or "git_refs"
  end

  return {
    kind = M.VALID_SCOPE_KINDS[frozen.kind] and frozen.kind or "uncommitted",
    base_sha = base_sha,
    head_sha = M.trim_non_empty(frozen.head_sha),
    snapshot_sha = M.trim_non_empty(frozen.snapshot_sha),
    target_sha = target_sha,
    source = src,
    files = files,
    omitted_files = omitted_files,
    includes_unsaved_buffers = frozen.includes_unsaved_buffers == true,
    unsaved_buffer_files = unsaved,
  },
    nil
end

---@param cov any
---@return table|nil, string|nil
function M.validate_coverage(cov)
  cov = M.nil_if_json_null(cov)
  if cov == nil then
    return nil, nil
  end
  if type(cov) ~= "table" then
    return nil, "coverage must be a table"
  end
  local omitted = M.normalize_omitted_files(cov.omitted_files)
  local partial = cov.partial_coverage == true or cov.status == "partial" or #omitted > 0
  return M.build_coverage(
    tonumber(M.nil_if_json_null(cov.total_files)) or 0,
    tonumber(M.nil_if_json_null(cov.covered_files)) or 0,
    omitted,
    partial
  ),
    nil
end

---@param list any
---@return table[]|nil, string|nil
function M.validate_command_outputs(list)
  list = M.nil_if_json_null(list)
  if list == nil then
    return nil, nil
  end
  if type(list) ~= "table" or not vim.islist(list) then
    return nil, "command_outputs must be a list"
  end
  local out = {}
  for _, item in ipairs(list) do
    if type(item) == "table" then
      local cmd = M.trim_non_empty(item.command or item.cmd)
      local id = M.trim_non_empty(item.id or item.task_id)
      local raw_out = M.nil_if_json_null(item.output or item.text or item.stdout)
      if cmd or id then
        table.insert(out, {
          id = id,
          command = cmd,
          output = type(raw_out) == "string" and raw_out or "",
          exit_code = tonumber(M.nil_if_json_null(item.exit_code)),
        })
      end
    end
  end
  return out, nil
end

---@param list any
---@return table[]|nil, string|nil
function M.validate_unverified_observations(list)
  list = M.nil_if_json_null(list)
  if list == nil then
    return nil, nil
  end
  if type(list) ~= "table" or not vim.islist(list) then
    return nil, "unverified_observations must be a list"
  end
  local out = {}
  for _, item in ipairs(list) do
    if type(item) == "table" then
      local reason = M.trim_non_empty(item.reason) or "unverified_observation"
      table.insert(out, {
        reason = reason,
        detail = M.trim_non_empty(item.detail),
        raw = M.nil_if_json_null(item.raw) ~= nil and vim.deepcopy(item.raw) or nil,
      })
    end
  end
  return out, nil
end

---@param rev_run table|nil
---@return string|nil
function M.run_revision(rev_run)
  if type(rev_run) ~= "table" then
    return nil
  end
  local bl = type(rev_run.baseline) == "table" and rev_run.baseline or nil
  local scope = type(rev_run.scope) == "table" and rev_run.scope or nil
  return M.trim_non_empty(rev_run.snapshot_sha)
    or M.trim_non_empty(rev_run.head_sha)
    or (bl and M.trim_non_empty(bl.ref))
    or (scope and (M.trim_non_empty(scope.head_snapshot) or M.trim_non_empty(scope.head_ref)))
    or nil
end

---@param raw any
---@param fallback_ts? integer
---@return PideReworkDispatch|nil, string|nil
function M.validate_rework_dispatch(raw, fallback_ts)
  raw = M.nil_if_json_null(raw)
  if type(raw) ~= "table" then
    return nil, "rework dispatch must be a table"
  end
  local route = M.trim_non_empty(raw.route)
  if not route or not M.VALID_REWORK_ROUTES[route] then
    return nil, "invalid rework dispatch route: " .. tostring(raw.route)
  end
  local status = M.trim_non_empty(raw.status)
  if not status or not M.VALID_REWORK_STATUSES[status] then
    return nil, "invalid rework dispatch status: " .. tostring(raw.status)
  end
  local fids, fid_err = M.validate_string_list(raw.finding_ids)
  if fid_err then
    return nil, "rework dispatch finding_ids: " .. fid_err
  end
  local raw_target = M.nil_if_json_null(raw.target)
  local target_kind = route == "subagent" and "subagent" or "thread"
  local target_thread_id = nil
  local target_run_id = nil
  local target_origin = nil
  if type(raw_target) == "table" then
    local tk = M.trim_non_empty(raw_target.kind)
    if tk == "thread" or tk == "subagent" then
      target_kind = tk
    end
    target_thread_id = M.trim_non_empty(raw_target.thread_id)
    target_run_id = M.trim_non_empty(raw_target.run_id)
    target_origin = workspace.origin_of(M.nil_if_json_null(raw_target.origin))
  end
  local delivery_id = M.trim_non_empty(raw.delivery_id)
  local dispatch_id = M.trim_non_empty(raw.dispatch_id)
    or delivery_id
    or target_run_id
    or ("rw-" .. util.unique_token())
  local now = math.floor(tonumber(M.nil_if_json_null(raw.created_at)) or fallback_ts or os.time())
  local updated = math.floor(tonumber(M.nil_if_json_null(raw.updated_at)) or now)
  return {
    dispatch_id = dispatch_id,
    review_run_id = M.trim_non_empty(raw.review_run_id) or "",
    revision = M.trim_non_empty(raw.revision),
    finding_ids = fids or {},
    route = route,
    target = {
      kind = target_kind,
      thread_id = target_thread_id,
      run_id = target_run_id,
      origin = target_origin,
    },
    delivery_id = delivery_id,
    status = status,
    reason = M.trim_non_empty(raw.reason),
    created_at = now,
    updated_at = updated,
  },
    nil
end

---@param list any
---@return PideReworkDispatch[]|nil, string|nil
function M.validate_rework_dispatches(list)
  list = M.nil_if_json_null(list)
  if list == nil then
    return nil, nil
  end
  if type(list) ~= "table" or not vim.islist(list) then
    return nil, "rework_dispatches must be a list"
  end
  local out = {}
  for _, item in ipairs(list) do
    local entry, err = M.validate_rework_dispatch(item)
    if not entry then
      return nil, err
    end
    table.insert(out, entry)
  end
  return #out > 0 and out or nil, nil
end

---@param ws_id string
---@param review_run_id string
---@param fields table
---@return PideReviewRun|nil
function M.apply_in_memory_run_patch(ws_id, review_run_id, fields)
  local st = stores_by_ws[ws_id]
  local run = st and st.runs[review_run_id] or nil
  if not run or type(fields) ~= "table" then
    return nil
  end
  for k, v in pairs(fields) do
    if v == false and k ~= "full_pass" and k ~= "partial_coverage" and k ~= "incremental" then
      run[k] = nil
    else
      run[k] = type(v) == "table" and vim.deepcopy(v) or v
    end
  end
  return vim.deepcopy(run)
end

---@param ws_id string
---@return PideReviewRunStore
function M.ensure_ws_store(ws_id)
  local st = stores_by_ws[ws_id]
  if not st then
    st = {
      runs = {},
      run_order = {},
      findings = {},
      finding_order = {},
      next_run_seq = 1,
      next_finding_seq = 1,
    }
    stores_by_ws[ws_id] = st
  end
  return st
end

---@param ws_id string|nil
---@return PideReviewRunStore|nil
function M.get_ws_store(ws_id)
  return ws_id and stores_by_ws[ws_id] or nil
end

local index_guard = workspace.new_index_guard(REVIEWS_FILE)

local function validate_reviews_map(map, field_name, id_field)
  if map == nil then
    return true, nil
  end
  if not util.is_json_map(map) then
    return false, string.format("corrupt %s: %s must be a JSON object", REVIEWS_FILE, field_name)
  end
  local seen = {}
  for key, raw in pairs(map) do
    if type(key) ~= "string" or vim.trim(key) == "" then
      return false,
        string.format("corrupt %s: %s key must be a non-empty string", REVIEWS_FILE, field_name)
    end
    if not util.is_json_object(raw) then
      return false,
        string.format("corrupt %s: %s[%q] must be a JSON object", REVIEWS_FILE, field_name, key)
    end
    local raw_id = raw[id_field]
    if
      raw_id ~= nil
      and raw_id ~= vim.NIL
      and (type(raw_id) ~= "string" or vim.trim(raw_id) == "")
    then
      return false,
        string.format(
          "corrupt %s: %s[%q].%s must be a non-empty string",
          REVIEWS_FILE,
          field_name,
          key,
          id_field
        )
    end
    local effective_id = M.trim_non_empty(raw_id) or vim.trim(key)
    if seen[effective_id] then
      return false,
        string.format("corrupt %s: duplicate %s %q", REVIEWS_FILE, id_field, effective_id)
    end
    seen[effective_id] = true
  end
  return true, nil
end

---@param ws_or_id table|string|nil
---@return table|nil, string|nil
function M.resolve_workspace(ws_or_id)
  if type(ws_or_id) == "table" then
    return ws_or_id, nil
  end
  return workspace.resolve(ws_or_id)
end

---@param ws_id? string
---@return { ws_id: string, store: PideReviewRunStore }[]
function M.iter_stores(ws_id)
  local out = {}
  if ws_id then
    local st = stores_by_ws[ws_id]
    if st then
      table.insert(out, { ws_id = ws_id, store = st })
    end
    return out
  end
  local seen = {}
  local cur = workspace.current()
  if cur and stores_by_ws[cur.id] then
    seen[cur.id] = true
    table.insert(out, { ws_id = cur.id, store = stores_by_ws[cur.id] })
  end
  for id, st in pairs(stores_by_ws) do
    if not seen[id] then
      table.insert(out, { ws_id = id, store = st })
    end
  end
  return out
end

local function find_in_stores(collection, id, ws_id)
  if type(id) ~= "string" or id == "" then
    return nil, nil, nil
  end
  for _, item in ipairs(M.iter_stores(ws_id)) do
    local entry = item.store[collection][id]
    if entry then
      return entry, item.store, item.ws_id
    end
  end
  return nil, nil, nil
end

---@param review_run_id string
---@param ws_id? string
---@return PideReviewRun|nil, PideReviewRunStore|nil, string|nil
function M.find_run_location(review_run_id, ws_id)
  return find_in_stores("runs", review_run_id, ws_id)
end

---@param finding_id string
---@param ws_id? string
---@return PideFinding|nil, PideReviewRunStore|nil, string|nil
function M.find_finding_location(finding_id, ws_id)
  return find_in_stores("findings", finding_id, ws_id)
end

local function ordered_map(tbl, order)
  local map = {}
  for _, id in ipairs(order) do
    if tbl[id] then
      map[id] = tbl[id]
    end
  end
  return next(map) ~= nil and map or vim.empty_dict()
end

---@param ws table
---@param st PideReviewRunStore
---@return boolean, string|nil
function M.persist(ws, st)
  if workspace.is_read_only(ws) then
    return false, "workspace is read-only"
  end
  local ok_idx, idx_err = index_guard.check_writable(ws)
  if not ok_idx then
    return false, idx_err
  end
  local ok_write, write_err = ws.store:write_json(REVIEWS_FILE, {
    version = SCHEMA_VERSION,
    review_runs = ordered_map(st.runs, st.run_order),
    findings = ordered_map(st.findings, st.finding_order),
  })
  if not ok_write then
    return false, write_err
  end
  index_guard.mark_loaded(ws.store, #st.run_order > 0 or #st.finding_order > 0)
  return true, nil
end

local function normalize_restored_run(ws, id, raw)
  local axes_raw = type(raw.axes) == "table" and raw.axes or {}
  local req_raw = M.nil_if_json_null(raw.requirement)
  local requirement = nil
  if type(req_raw) == "table" and M.VALID_REQUIREMENT_KINDS[req_raw.kind] then
    local ref = M.trim_non_empty(req_raw.ref)
    if ref then
      requirement = {
        kind = req_raw.kind,
        ref = ref,
        path = M.trim_non_empty(req_raw.path),
        revision = M.trim_non_empty(req_raw.revision),
      }
    end
  end
  local scope_raw = type(raw.scope) == "table" and raw.scope or {}
  local bl_raw = M.nil_if_json_null(raw.baseline)
  local baseline = nil
  if type(bl_raw) == "table" and M.VALID_BASELINE_KINDS[bl_raw.kind] then
    local ref = M.trim_non_empty(bl_raw.ref)
    if ref then
      baseline = {
        kind = bl_raw.kind,
        ref = ref,
        recorded_at = math.floor(tonumber(bl_raw.recorded_at) or 0),
      }
    end
  end
  local created_at = math.floor(tonumber(raw.created_at) or 0)
  local scope = {
    kind = M.VALID_SCOPE_KINDS[scope_raw.kind] and scope_raw.kind or "uncommitted",
    base_ref = M.trim_non_empty(scope_raw.base_ref) or "",
    head_ref = M.trim_non_empty(scope_raw.head_ref),
    head_snapshot = M.trim_non_empty(scope_raw.head_snapshot),
  }
  local blast_radius = M.validate_blast_radius(raw.blast_radius)
  local rework_finding_ids = M.validate_string_list(raw.rework_finding_ids)
  if rework_finding_ids and #rework_finding_ids == 0 then
    rework_finding_ids = nil
  end
  local ws_origin = workspace.origin_of(ws)
  local raw_source_origin = M.nil_if_json_null(raw.source_origin)
  local source_origin
  local source_origin_unverified = raw.source_origin_unverified == true or nil
  local source_verified
  if raw_source_origin == nil then
    source_origin = ws_origin
    source_verified = ws_origin ~= nil and source_origin_unverified ~= true
  else
    local parsed_source = workspace.origin_of(raw_source_origin)
    if
      parsed_source
      and ws_origin
      and workspace.same_origin(parsed_source, ws_origin)
      and source_origin_unverified ~= true
    then
      source_origin = ws_origin
      source_origin_unverified = nil
      source_verified = true
    else
      source_origin = parsed_source
      source_origin_unverified = true
      source_verified = false
    end
  end

  local rework_route = M.VALID_REWORK_ROUTES[raw.rework_route] and raw.rework_route or nil
  local rework_target_origin = workspace.origin_of(M.nil_if_json_null(raw.rework_target_origin))
  local rework_target_unverified = raw.rework_target_unverified == true or nil
  if rework_target_origin ~= nil then
    rework_target_unverified = nil
  elseif rework_route ~= nil then
    -- Follow-up rework targets the review workspace only when source_origin is verified;
    -- subagent rework or moved-directory runs stay unverified without persisted origin.
    if rework_route == "follow_up" and source_verified then
      rework_target_origin = vim.deepcopy(ws_origin)
      rework_target_unverified = nil
    else
      rework_target_unverified = true
    end
  end
  local snapshot_sha = M.trim_non_empty(raw.snapshot_sha) or scope.head_snapshot
  local head_sha = M.trim_non_empty(raw.head_sha) or scope.head_ref
  local frozen = M.validate_frozen_metadata(raw.frozen)
  local coverage = M.validate_coverage(raw.coverage)
  local command_outputs = M.validate_command_outputs(raw.command_outputs)
  local unverified_observations = M.validate_unverified_observations(raw.unverified_observations)
  local rejected_findings = M.validate_unverified_observations(raw.rejected_findings)
  local verdict = M.VALID_VERDICTS[raw.verdict] and raw.verdict or nil
  local partial_coverage = nil
  if coverage ~= nil then
    partial_coverage = coverage.partial_coverage
  elseif raw.partial_coverage ~= nil and raw.partial_coverage ~= vim.NIL then
    partial_coverage = raw.partial_coverage == true
  end
  local full_pass = nil
  if raw.full_pass ~= nil and raw.full_pass ~= vim.NIL then
    full_pass = raw.full_pass == true and partial_coverage ~= true
  end
  local rework_dispatches = nil
  local raw_dispatches = M.nil_if_json_null(raw.rework_dispatches)
  if type(raw_dispatches) == "table" and vim.islist(raw_dispatches) then
    local parsed_list = {}
    for _, item in ipairs(raw_dispatches) do
      local entry = M.validate_rework_dispatch(item, created_at)
      if entry then
        if entry.review_run_id == "" then
          entry.review_run_id = id
        end
        table.insert(parsed_list, entry)
      end
    end
    if #parsed_list > 0 then
      rework_dispatches = parsed_list
    end
  end
  local rework_status = M.VALID_REWORK_STATUSES[raw.rework_status] and raw.rework_status or nil
  return {
    review_run_id = id,
    ws_id = ws.id,
    source_origin = source_origin,
    source_origin_unverified = source_origin_unverified,
    thread_id = M.trim_non_empty(raw.thread_id) or "",
    target_thread_id = M.trim_non_empty(raw.target_thread_id),
    run_id = M.trim_non_empty(raw.run_id),
    requirement = requirement,
    requirement_text = M.trim_non_empty(raw.requirement_text),
    scope = scope,
    frozen = frozen,
    coverage = coverage,
    partial_coverage = partial_coverage,
    full_pass = full_pass,
    verdict = verdict,
    command_outputs = command_outputs,
    unverified_observations = unverified_observations,
    rejected_findings = rejected_findings,
    base_ref = M.trim_non_empty(raw.base_ref) or (scope.base_ref ~= "" and scope.base_ref or nil),
    head_ref = M.trim_non_empty(raw.head_ref) or scope.head_ref,
    head_sha = head_sha,
    snapshot_sha = snapshot_sha,
    axes = { standards = axes_raw.standards ~= false, spec = axes_raw.spec ~= false },
    baseline = baseline,
    parent_review_run_id = M.trim_non_empty(raw.parent_review_run_id),
    incremental = raw.incremental == true or nil,
    blast_radius = blast_radius,
    rework_route = rework_route,
    rework_thread_id = M.trim_non_empty(raw.rework_thread_id),
    rework_run_id = M.trim_non_empty(raw.rework_run_id),
    rework_finding_ids = rework_finding_ids,
    rework_target_origin = rework_target_origin,
    rework_target_unverified = rework_target_unverified,
    rework_delivery_id = M.trim_non_empty(raw.rework_delivery_id),
    rework_revision = M.trim_non_empty(raw.rework_revision),
    rework_status = rework_status,
    rework_reason = M.trim_non_empty(raw.rework_reason),
    rework_dispatches = rework_dispatches,
    failure_reason = M.trim_non_empty(raw.failure_reason),
    interrupted = raw.interrupted == true or nil,
    recovered_state = M.trim_non_empty(raw.recovered_state),
    finalized_revision = M.trim_non_empty(raw.finalized_revision),
    status = M.VALID_RUN_STATUSES[raw.status] and raw.status or "failed",
    created_at = created_at,
    updated_at = math.floor(tonumber(raw.updated_at) or created_at),
  }
end

local function normalize_restored_dispatches(raw)
  local raw_list = M.nil_if_json_null(raw.dispatched_runs)
  local out = {}
  local seen = {}
  if type(raw_list) == "table" then
    for _, item in ipairs(raw_list) do
      if type(item) == "table" then
        local run_id = M.trim_non_empty(item.run_id)
        if run_id and not seen[run_id] then
          seen[run_id] = true
          table.insert(out, {
            run_id = run_id,
            thread_id = M.trim_non_empty(item.thread_id),
            role = M.trim_non_empty(item.role),
            created_at = math.floor(tonumber(item.created_at) or 0),
            execution_origin = workspace.origin_of(M.nil_if_json_null(item.execution_origin)),
          })
        end
      end
    end
  end

  local latest_run_id = M.trim_non_empty(raw.dispatched_run_id)
  local latest_thread_id = M.trim_non_empty(raw.dispatched_thread_id)
  local latest_at = tonumber(M.nil_if_json_null(raw.dispatched_at))
  if latest_run_id and not seen[latest_run_id] then
    table.insert(out, {
      run_id = latest_run_id,
      thread_id = latest_thread_id,
      role = nil,
      created_at = math.floor(latest_at or 0),
    })
  end

  if #out == 0 then
    return nil, nil, nil, nil
  end
  local last = out[#out]
  return out,
    latest_run_id or last.run_id,
    latest_thread_id or last.thread_id,
    math.floor(latest_at or last.created_at)
end

local function normalize_restored_finding(id, raw)
  local range_raw = type(raw.range) == "table" and raw.range or {}
  local s = math.max(1, math.floor(tonumber(range_raw.start_line) or 1))
  local e = math.max(s, math.floor(tonumber(range_raw.end_line) or s))
  local ev_raw = type(raw.evidence) == "table" and raw.evidence or {}
  local dispatched_runs, dispatched_run_id, dispatched_thread_id, dispatched_at =
    normalize_restored_dispatches(raw)
  return {
    finding_id = id,
    review_run_id = M.trim_non_empty(raw.review_run_id) or "",
    comment_id = M.trim_non_empty(raw.comment_id),
    file = M.trim_non_empty(raw.file) or "",
    side = M.VALID_SIDES[raw.side] and raw.side or "modified",
    range = { start_line = s, end_line = e },
    base_ref = M.trim_non_empty(raw.base_ref),
    target_ref = M.trim_non_empty(raw.target_ref),
    head_ref = M.trim_non_empty(raw.head_ref),
    axis = M.VALID_AXES[raw.axis] and raw.axis or nil,
    severity = M.VALID_SEVERITIES[raw.severity] and raw.severity or "should_fix",
    evidence = {
      kind = M.VALID_EVIDENCE_KINDS[ev_raw.kind] and ev_raw.kind or "file_line",
      ref = M.trim_non_empty(ev_raw.ref) or "",
      text = type(M.nil_if_json_null(ev_raw.text)) == "string" and ev_raw.text or nil,
    },
    summary = M.trim_non_empty(raw.summary) or "",
    revision = M.trim_non_empty(raw.revision),
    dispatched_run_id = dispatched_run_id,
    dispatched_thread_id = dispatched_thread_id,
    dispatched_at = dispatched_at,
    dispatched_runs = dispatched_runs,
  }
end

local function restore_collection(raw_map, target_map, target_order, prefix, cmp, normalize)
  local restored = {}
  local max_seq = 0
  if type(raw_map) ~= "table" then
    return restored, max_seq
  end
  local keys = {}
  for k, v in pairs(raw_map) do
    if type(k) == "string" and k ~= "" and type(v) == "table" then
      table.insert(keys, k)
    end
  end
  table.sort(keys, cmp)
  for _, id in ipairs(keys) do
    local seq = M.parse_seq(id, prefix)
    if seq and seq > max_seq then
      max_seq = seq
    end
    if target_map[id] then
      table.insert(restored, vim.deepcopy(target_map[id]))
    else
      local normalized = normalize(id, raw_map[id])
      target_map[id] = normalized
      table.insert(target_order, id)
      table.insert(restored, vim.deepcopy(normalized))
    end
  end
  return restored, max_seq
end

local function compare_run_keys(runs_tbl)
  return function(a, b)
    local ta = tonumber(type(runs_tbl[a]) == "table" and runs_tbl[a].created_at or 0) or 0
    local tb = tonumber(type(runs_tbl[b]) == "table" and runs_tbl[b].created_at or 0) or 0
    if ta ~= tb then
      return ta < tb
    end
    local sa, sb = M.parse_seq(a, "revrun"), M.parse_seq(b, "revrun")
    if sa and sb and sa ~= sb then
      return sa < sb
    end
    return a < b
  end
end

local function compare_finding_keys(a, b)
  local sa, sb = M.parse_seq(a, "finding"), M.parse_seq(b, "finding")
  if sa and sb and sa ~= sb then
    return sa < sb
  end
  return a < b
end

local function snapshot_ws_store(ws_id)
  local st = M.ensure_ws_store(ws_id)
  local runs_list = {}
  for _, id in ipairs(st.run_order) do
    if st.runs[id] then
      table.insert(runs_list, vim.deepcopy(st.runs[id]))
    end
  end
  local findings_list = {}
  for _, id in ipairs(st.finding_order) do
    if st.findings[id] then
      table.insert(findings_list, vim.deepcopy(st.findings[id]))
    end
  end
  return { review_runs = runs_list, findings = findings_list }
end

---@param ws_or_id table|string
---@return { review_runs: PideReviewRun[], findings: PideFinding[] }|nil, string|nil
function M.restore_workspace(ws_or_id)
  local ws, ws_err = M.resolve_workspace(ws_or_id)
  if not ws or not ws.store then
    return nil, ws_err or "invalid workspace"
  end

  local cached = loaded_stores[ws.store]
  if cached then
    if not cached.ok then
      return nil, cached.err
    end
    return snapshot_ws_store(ws.id), nil
  end

  local saved, read_err, status = ws.store:read_json(REVIEWS_FILE, nil)
  if read_err then
    index_guard.mark_corrupt(ws.store, read_err)
    loaded_stores[ws.store] = { ok = false, err = read_err }
    return nil, read_err
  end
  if status == "missing" or saved == nil then
    M.ensure_ws_store(ws.id)
    index_guard.mark_loaded(ws.store, false)
    loaded_stores[ws.store] = { ok = true, err = nil }
    return { review_runs = {}, findings = {} }, nil
  end
  if not util.is_json_object(saved) then
    local err = "corrupt reviews.json: root must be a JSON object"
    index_guard.mark_corrupt(ws.store, err)
    loaded_stores[ws.store] = { ok = false, err = err }
    return nil, err
  end
  if saved.version ~= nil and saved.version ~= SCHEMA_VERSION then
    local err = "unsupported reviews.json version: " .. tostring(saved.version)
    index_guard.mark_corrupt(ws.store, err)
    loaded_stores[ws.store] = { ok = false, err = err }
    return nil, err
  end
  local ok_runs, runs_err = validate_reviews_map(saved.review_runs, "review_runs", "review_run_id")
  if not ok_runs then
    index_guard.mark_corrupt(ws.store, runs_err)
    loaded_stores[ws.store] = { ok = false, err = runs_err }
    return nil, runs_err
  end
  local ok_findings, findings_err = validate_reviews_map(saved.findings, "findings", "finding_id")
  if not ok_findings then
    index_guard.mark_corrupt(ws.store, findings_err)
    loaded_stores[ws.store] = { ok = false, err = findings_err }
    return nil, findings_err
  end

  local st = M.ensure_ws_store(ws.id)
  local restored_runs, max_run_seq = restore_collection(
    saved.review_runs,
    st.runs,
    st.run_order,
    "revrun",
    compare_run_keys(saved.review_runs),
    function(id, raw)
      return normalize_restored_run(ws, id, raw)
    end
  )
  local restored_findings, max_finding_seq = restore_collection(
    saved.findings,
    st.findings,
    st.finding_order,
    "finding",
    compare_finding_keys,
    normalize_restored_finding
  )
  st.next_run_seq = math.max(st.next_run_seq, max_run_seq + 1)
  st.next_finding_seq = math.max(st.next_finding_seq, max_finding_seq + 1)
  index_guard.mark_loaded(ws.store, #restored_runs > 0 or #restored_findings > 0)
  loaded_stores[ws.store] = { ok = true, err = nil }
  return { review_runs = restored_runs, findings = restored_findings }, nil
end

function M.reset()
  stores_by_ws = {}
  loaded_stores = setmetatable({}, { __mode = "k" })
  index_guard.reset()
end

return M
