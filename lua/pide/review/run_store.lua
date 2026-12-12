--- Schema validation, in-memory store, and `.pide/reviews.json` persistence for ReviewRun/Finding.
local workspace = require("pide.workspace")

local M = {}

local REVIEWS_FILE = "reviews.json"
local SCHEMA_VERSION = 1

M.VALID_REQUIREMENT_KINDS = { issue = true, plan = true, task_spec = true, dispatch = true }
M.VALID_RUN_STATUSES = { running = true, completed = true, failed = true, cancelled = true }
M.VALID_SEVERITIES = { must_fix = true, should_fix = true, nit = true }
M.VALID_EVIDENCE_KINDS = { file_line = true, command_output = true, spec_clause = true }
M.VALID_SIDES = { base = true, modified = true }
M.VALID_BASELINE_KINDS = { commit = true, snapshot = true }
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

---@class PideReviewRun
---@field review_run_id string
---@field ws_id string
---@field thread_id string
---@field run_id string|nil
---@field requirement PideReviewRequirement|nil
---@field scope PideReviewRunScope
---@field axes PideReviewAxes
---@field baseline PideReviewBaseline|nil
---@field status "running"|"completed"|"failed"|"cancelled"
---@field created_at integer
---@field updated_at integer

---@class PideFindingEvidence
---@field kind "file_line"|"command_output"|"spec_clause"
---@field ref string
---@field text? string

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
---@field severity "must_fix"|"should_fix"|"nit"
---@field evidence PideFindingEvidence
---@field summary string
---@field revision string|nil

---@class PideReviewRunStore
---@field runs table<string, PideReviewRun>
---@field run_order string[]
---@field findings table<string, PideFinding>
---@field finding_order string[]
---@field next_run_seq integer
---@field next_finding_seq integer

---@type table<string, PideReviewRunStore>
local stores_by_ws = {}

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

---@param ws_or_id table|string|nil
---@return table|nil, string|nil
function M.resolve_workspace(ws_or_id)
  if type(ws_or_id) == "table" then
    return ws_or_id, nil
  end
  if type(ws_or_id) == "string" and ws_or_id ~= "" then
    local ws = workspace.get(ws_or_id)
    if not ws then
      return nil, "unknown workspace: " .. tostring(ws_or_id)
    end
    return ws, nil
  end
  local ws = workspace.current()
  if not ws then
    return nil, "no active workspace"
  end
  return ws, nil
end

---@param review_run_id string
---@param ws_id? string
---@return PideReviewRun|nil, PideReviewRunStore|nil, string|nil
function M.find_run_location(review_run_id, ws_id)
  if type(review_run_id) ~= "string" or review_run_id == "" then
    return nil, nil, nil
  end
  if ws_id then
    local st = stores_by_ws[ws_id]
    if st and st.runs[review_run_id] then
      return st.runs[review_run_id], st, ws_id
    end
    return nil, nil, nil
  end
  local cur = workspace.current()
  if cur and stores_by_ws[cur.id] and stores_by_ws[cur.id].runs[review_run_id] then
    return stores_by_ws[cur.id].runs[review_run_id], stores_by_ws[cur.id], cur.id
  end
  for id, st in pairs(stores_by_ws) do
    if st.runs[review_run_id] then
      return st.runs[review_run_id], st, id
    end
  end
  return nil, nil, nil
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
  return ws.store:write_json(REVIEWS_FILE, {
    version = SCHEMA_VERSION,
    review_runs = ordered_map(st.runs, st.run_order),
    findings = ordered_map(st.findings, st.finding_order),
  })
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
  return {
    review_run_id = id,
    ws_id = ws.id,
    thread_id = M.trim_non_empty(raw.thread_id) or "",
    run_id = M.trim_non_empty(raw.run_id),
    requirement = requirement,
    scope = {
      kind = M.VALID_SCOPE_KINDS[scope_raw.kind] and scope_raw.kind or "uncommitted",
      base_ref = M.trim_non_empty(scope_raw.base_ref) or "",
      head_ref = M.trim_non_empty(scope_raw.head_ref),
      head_snapshot = M.trim_non_empty(scope_raw.head_snapshot),
    },
    axes = { standards = axes_raw.standards ~= false, spec = axes_raw.spec ~= false },
    baseline = baseline,
    status = M.VALID_RUN_STATUSES[raw.status] and raw.status or "failed",
    created_at = created_at,
    updated_at = math.floor(tonumber(raw.updated_at) or created_at),
  }
end

local function normalize_restored_finding(id, raw)
  local range_raw = type(raw.range) == "table" and raw.range or {}
  local s = math.max(1, math.floor(tonumber(range_raw.start_line) or 1))
  local e = math.max(s, math.floor(tonumber(range_raw.end_line) or s))
  local ev_raw = type(raw.evidence) == "table" and raw.evidence or {}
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
    severity = M.VALID_SEVERITIES[raw.severity] and raw.severity or "should_fix",
    evidence = {
      kind = M.VALID_EVIDENCE_KINDS[ev_raw.kind] and ev_raw.kind or "file_line",
      ref = M.trim_non_empty(ev_raw.ref) or "",
      text = type(M.nil_if_json_null(ev_raw.text)) == "string" and ev_raw.text or nil,
    },
    summary = M.trim_non_empty(raw.summary) or "",
    revision = M.trim_non_empty(raw.revision),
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

---@param ws_or_id table|string
---@return { review_runs: PideReviewRun[], findings: PideFinding[] }|nil, string|nil
function M.restore_workspace(ws_or_id)
  local ws, ws_err = M.resolve_workspace(ws_or_id)
  if not ws or not ws.store then
    return nil, ws_err or "invalid workspace"
  end
  local saved, read_err = ws.store:read_json(REVIEWS_FILE, nil)
  if read_err then
    return nil, read_err
  end
  local st = M.ensure_ws_store(ws.id)
  if saved == nil then
    return { review_runs = {}, findings = {} }, nil
  end
  if type(saved) ~= "table" then
    return nil, "corrupt reviews.json: root must be a JSON object"
  end
  if saved.version ~= nil and saved.version ~= SCHEMA_VERSION then
    return nil, "unsupported reviews.json version: " .. tostring(saved.version)
  end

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
  return { review_runs = restored_runs, findings = restored_findings }, nil
end

function M.reset()
  stores_by_ws = {}
end

return M
