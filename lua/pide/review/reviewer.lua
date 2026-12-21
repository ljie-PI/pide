--- Single-run Standards+Spec reviewer orchestration, strict output parser, and comment landing.
local comments = require("pide.comments")
local review_evidence = require("pide.review.evidence")
local review_refs = require("pide.review.refs")
local review_requirement = require("pide.review.requirement")
local review_run = require("pide.review.run")
local review_snapshot = require("pide.review.snapshot")
local run_store = require("pide.review.run_store")
local subagents = require("pide.subagents")
local thread = require("pide.thread")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

M.OUTPUT_FENCE = "pide-review-findings"
M.OUTPUT_VERSION = 1
M.DEFAULT_TOOLS = { "read", "grep", "find", "ls" }

local SEVERITY_ALIASES = {
  must_fix = "must_fix",
  should_fix = "should_fix",
  nit = "nit",
  p0 = "must_fix",
  p1 = "should_fix",
  p2 = "nit",
}

local PLACEHOLDER_EVIDENCE = {
  ["n/a"] = true,
  na = true,
  none = true,
  ["nil"] = true,
  null = true,
  tbd = true,
  todo = true,
  unknown = true,
  placeholder = true,
  ["-"] = true,
  ["--"] = true,
  ["..."] = true,
  ["no evidence"] = true,
  unverified = true,
}

---@type table<string, table>
local active_runs = {}
---@type table<string, table>
local results_by_review_run = {}
local event_unsub = nil

local function nil_if_json_null(v)
  if v == nil or v == vim.NIL then
    return nil
  end
  return v
end

local function trim_non_empty(v)
  v = nil_if_json_null(v)
  if type(v) ~= "string" then
    return nil
  end
  local trimmed = vim.trim(v)
  return trimmed ~= "" and trimmed or nil
end

local function is_placeholder(text)
  local trimmed = trim_non_empty(text)
  if not trimmed then
    return true
  end
  return PLACEHOLDER_EVIDENCE[trimmed:lower()] == true
end

local function normalize_finding_file(raw_file, ws_root)
  local path = trim_non_empty(raw_file)
  if not path or path:find("%z") then
    return nil
  end
  path = path:gsub("\\", "/")
  if ws_root then
    local rel = workspace.relative_path(ws_root, path)
    if not rel or rel == "" or rel:sub(-1) == "/" then
      return nil
    end
    return rel
  end
  if path:sub(1, 1) == "/" or path:match("^[A-Za-z]:") or path:sub(-1) == "/" then
    return nil
  end
  local parts = {}
  for seg in path:gmatch("[^/]+") do
    if seg == ".." then
      if #parts == 0 then
        return nil
      end
      table.remove(parts)
    elseif seg ~= "." then
      table.insert(parts, seg)
    end
  end
  if #parts == 0 then
    return nil
  end
  return table.concat(parts, "/")
end

local function parse_severity(raw)
  local s = trim_non_empty(raw)
  if not s then
    return nil
  end
  return SEVERITY_ALIASES[s:lower()]
end

local function parse_axis(raw, axes)
  local s = trim_non_empty(raw)
  if s then
    local lower = s:lower()
    if not run_store.VALID_AXES[lower] then
      return nil, "invalid_axis"
    end
    if type(axes) == "table" and axes[lower] == false then
      return nil, "disabled_axis"
    end
    return lower, nil
  end
  if type(axes) == "table" then
    if axes.standards ~= false and axes.spec == false then
      return "standards", nil
    end
    if axes.spec ~= false and axes.standards == false then
      return "spec", nil
    end
  end
  return nil, "missing_axis"
end

local function parse_range(raw)
  local r = nil_if_json_null(raw.range)
  local start_line
  local end_line
  if type(r) == "table" then
    start_line = tonumber(nil_if_json_null(r.start_line) or nil_if_json_null(r.start))
    end_line = tonumber(nil_if_json_null(r.end_line) or nil_if_json_null(r["end"]) or start_line)
  else
    start_line = tonumber(nil_if_json_null(raw.line_start) or nil_if_json_null(raw.line))
    end_line = tonumber(nil_if_json_null(raw.line_end) or start_line)
  end
  if not start_line or not end_line then
    return nil
  end
  start_line = math.floor(start_line)
  end_line = math.floor(end_line)
  if start_line < 1 or end_line < start_line then
    return nil
  end
  return { start_line = start_line, end_line = end_line }
end

local function is_concrete_file_line_ref(ref)
  local path_part, line_part = ref:match("^([^:%s]+):(%d+)")
  return path_part ~= nil and path_part ~= "" and line_part ~= nil
end

---@param raw_ev any
---@return PideFindingEvidence|nil, string|nil
local function validate_concrete_evidence(raw_ev)
  raw_ev = nil_if_json_null(raw_ev)
  if raw_ev == nil then
    return nil, "missing_evidence"
  end

  if type(raw_ev) == "string" then
    local trimmed = trim_non_empty(raw_ev)
    if not trimmed or is_placeholder(trimmed) then
      return nil, "unverified_evidence"
    end
    local ref, rest = trimmed:match("^([^:%s]+:%d+%-?%d*)%s*:?%s*(.*)$")
    if not ref then
      return nil, "unverified_evidence"
    end
    local text = trim_non_empty(rest)
    if text and is_placeholder(text) then
      text = nil
    end
    return { kind = "file_line", ref = ref, text = text }, nil
  end

  if type(raw_ev) ~= "table" then
    return nil, "invalid_evidence"
  end

  local kind = trim_non_empty(raw_ev.kind)
  if not kind or not run_store.VALID_EVIDENCE_KINDS[kind] then
    return nil, "invalid_evidence_kind"
  end

  local ref = trim_non_empty(raw_ev.ref)
  if not ref or is_placeholder(ref) then
    return nil, "unverified_evidence"
  end

  local raw_text = nil_if_json_null(raw_ev.text)
  local text = nil
  if raw_text ~= nil then
    if type(raw_text) ~= "string" then
      return nil, "invalid_evidence_text"
    end
    text = trim_non_empty(raw_text)
    if not text or is_placeholder(text) then
      return nil, "unverified_evidence"
    end
  end

  if kind == "file_line" and not is_concrete_file_line_ref(ref) then
    return nil, "unverified_file_line_evidence"
  end

  if kind == "command_output" and not text then
    -- Without a separate output snippet, ref must include concrete detail beyond a bare word.
    if not ref:find("%s") and not ref:find("[:=]") then
      return nil, "unverified_command_output_evidence"
    end
  end

  local ev_revision = trim_non_empty(raw_ev.revision)
  return { kind = kind, ref = ref, text = text, revision = ev_revision }, nil
end

local function validate_candidate_finding(raw, opts)
  if type(raw) ~= "table" then
    return nil, "invalid_finding_entry"
  end

  local axis, axis_err = parse_axis(raw.axis, opts and opts.axes)
  if not axis then
    return nil, axis_err
  end

  local severity = parse_severity(raw.severity)
  if not severity then
    return nil, "invalid_severity"
  end

  local file = normalize_finding_file(raw.file or raw.path, opts and opts.ws_root)
  if not file then
    return nil, "invalid_file"
  end

  local side = trim_non_empty(raw.side) or "modified"
  if not run_store.VALID_SIDES[side] then
    return nil, "invalid_side"
  end

  local range = parse_range(raw)
  if not range then
    return nil, "invalid_range"
  end

  local title = trim_non_empty(raw.title)
  local summary = trim_non_empty(raw.summary) or trim_non_empty(raw.message) or title
  if not summary then
    return nil, "missing_summary"
  end

  local evidence, ev_err = validate_concrete_evidence(raw.evidence)
  if not evidence then
    return nil, ev_err
  end

  local requirement_ref = trim_non_empty(raw.requirement_ref)
    or trim_non_empty(raw.standard_ref)
    or trim_non_empty(raw.requirement)
  local requirement_revision = trim_non_empty(raw.requirement_revision)
  local suggestion = trim_non_empty(raw.suggestion)

  return {
    axis = axis,
    severity = severity,
    file = file,
    side = side,
    range = range,
    title = title,
    summary = summary,
    evidence = evidence,
    requirement_ref = requirement_ref,
    requirement_revision = requirement_revision,
    suggestion = suggestion,
    revision = trim_non_empty(raw.revision),
    base_ref = trim_non_empty(raw.base_ref),
    head_ref = trim_non_empty(raw.head_ref),
  },
    nil
end

local function is_target_fence_info(info)
  local trimmed = vim.trim(info or "")
  if trimmed == M.OUTPUT_FENCE then
    return true
  end
  local tag = trimmed:match("^[Jj][Ss][Oo][Nn]%s+(.+)$")
  return tag == M.OUTPUT_FENCE
end

local function extract_findings_blocks(text)
  if type(text) ~= "string" then
    return nil, "missing pide-review-findings block"
  end

  local normalized = text:gsub("\r\n", "\n"):gsub("\r", "\n")
  local blocks = {}
  local in_fence = false
  local fence_len = 0
  local is_target = false
  local buf = nil

  for _, line in ipairs(vim.split(normalized, "\n", { plain = true })) do
    if not in_fence then
      local ticks, info = line:match("^%s*(```+)(.*)$")
      if ticks then
        in_fence = true
        fence_len = #ticks
        is_target = is_target_fence_info(info)
        buf = is_target and {} or nil
      end
    else
      local close_ticks = line:match("^%s*(```+)%s*$")
      if close_ticks and #close_ticks >= fence_len then
        if is_target and buf then
          table.insert(blocks, table.concat(buf, "\n"))
        end
        in_fence = false
        fence_len = 0
        is_target = false
        buf = nil
      elseif is_target and buf then
        table.insert(buf, line)
      end
    end
  end

  if in_fence and is_target then
    return nil, "unclosed pide-review-findings block"
  end
  if #blocks == 0 then
    return nil, "missing pide-review-findings block"
  end
  if #blocks > 1 then
    return nil, "multiple pide-review-findings blocks"
  end
  return blocks[1], nil
end

---@class PideParsedReviewerOutput
---@field version integer
---@field findings table[]
---@field dropped_observations { reason: string, raw: any }[]
---@field unverified_count integer

---@param text string|nil
---@param opts? { axes?: PideReviewAxes, ws_root?: string }
---@return PideParsedReviewerOutput|nil, string|nil
function M.parse_output(text, opts)
  local json_text, extract_err = extract_findings_blocks(text)
  if not json_text then
    return nil, extract_err
  end

  local ok_dec, payload = pcall(vim.json.decode, json_text)
  if not ok_dec then
    return nil, "invalid pide-review-findings JSON: " .. tostring(payload)
  end
  if type(payload) ~= "table" or vim.islist(payload) then
    return nil, "pide-review-findings payload must be a JSON object"
  end
  local version = nil_if_json_null(payload.version)
  if version ~= nil and version ~= M.OUTPUT_VERSION then
    return nil, "unsupported pide-review-findings version: " .. tostring(version)
  end
  if type(payload.findings) ~= "table" or not vim.islist(payload.findings) then
    return nil, "pide-review-findings payload requires a findings array"
  end

  local findings = {}
  local dropped = {}
  for _, raw in ipairs(payload.findings) do
    local parsed, err = validate_candidate_finding(raw, opts)
    if parsed then
      table.insert(findings, parsed)
    else
      table.insert(dropped, { reason = err or "invalid_finding", raw = raw })
    end
  end

  local obs = nil_if_json_null(payload.observations)
  if type(obs) == "table" and vim.islist(obs) then
    for _, item in ipairs(obs) do
      table.insert(dropped, { reason = "unverified_observation", raw = item })
    end
  end

  return {
    version = M.OUTPUT_VERSION,
    findings = findings,
    dropped_observations = dropped,
    unverified_count = #dropped,
  },
    nil
end

---@param finding table
---@return string
function M.format_finding_comment_text(finding)
  local lines = {}
  local sev = tostring(finding.severity or "should_fix")
  local axis = finding.axis and (" · " .. tostring(finding.axis)) or ""
  local headline = finding.title or finding.summary or ""
  table.insert(lines, string.format("[%s%s] %s", sev, axis, headline))

  if finding.title and finding.summary and finding.summary ~= finding.title then
    table.insert(lines, "")
    table.insert(lines, finding.summary)
  end

  if finding.requirement_ref then
    table.insert(lines, "")
    table.insert(lines, "Reference: " .. finding.requirement_ref)
  end

  if type(finding.evidence) == "table" then
    table.insert(lines, "")
    table.insert(
      lines,
      string.format(
        "Evidence (%s): %s",
        tostring(finding.evidence.kind),
        tostring(finding.evidence.ref)
      )
    )
    if type(finding.evidence.text) == "string" and vim.trim(finding.evidence.text) ~= "" then
      for _, eline in ipairs(vim.split(finding.evidence.text, "\n", { plain = true })) do
        table.insert(lines, "  > " .. eline)
      end
    end
  end

  if finding.suggestion then
    table.insert(lines, "")
    table.insert(lines, "Suggestion: " .. finding.suggestion)
  end

  return table.concat(lines, "\n")
end

local function resolve_git_head(root)
  local out, err = util.run_git(root, { "rev-parse", "--verify", "HEAD^{commit}" })
  if not out then
    return nil, err or "failed to resolve HEAD in execution workspace"
  end
  local sha = vim.trim(out)
  if sha == "" then
    return nil, "empty HEAD in execution workspace"
  end
  return sha, nil
end

---@param source_ws table
---@param frozen_scope PideFrozenReviewScope
---@param opts? table
---@return boolean, string|nil
function M.validate_execution_workspace(source_ws, frozen_scope, opts)
  opts = opts or {}
  local task_ws = type(opts.workspace) == "table" and opts.workspace or nil
  local explicit_exec_id = (task_ws and trim_non_empty(task_ws.ws_id))
    or trim_non_empty(opts.execution_workspace_id)

  if not explicit_exec_id then
    if opts.require_clean_workspace == true then
      local dirty, dirty_err = review_snapshot.has_uncommitted_changes(source_ws.root)
      if dirty_err then
        return false, dirty_err
      end
      if dirty then
        return false, "execution workspace is dirty; clean baseline required"
      end
    end
    return true, nil
  end

  local exec_ws = workspace.get(explicit_exec_id)
  if not exec_ws then
    return false, "unknown execution workspace: " .. tostring(explicit_exec_id)
  end

  local is_reused_worktree = exec_ws.id ~= source_ws.id
  if is_reused_worktree or opts.require_clean_workspace == true then
    local dirty, dirty_err = review_snapshot.has_uncommitted_changes(exec_ws.root)
    if dirty_err then
      return false, dirty_err
    end
    if dirty then
      return false,
        string.format(
          "reused execution worktree %s is dirty; clean baseline required",
          tostring(exec_ws.id)
        )
    end
  end

  if
    is_reused_worktree or (opts.require_clean_workspace == true and frozen_scope.head_sha ~= nil)
  then
    local exec_head, head_err = resolve_git_head(exec_ws.root)
    if not exec_head then
      return false, head_err
    end
    local expected_sha = frozen_scope.target_sha
      or frozen_scope.head_sha
      or frozen_scope.snapshot_sha
    if exec_head ~= expected_sha then
      return false,
        string.format(
          "reused execution worktree %s HEAD mismatch: expected %s, got %s",
          tostring(exec_ws.id),
          tostring(expected_sha),
          exec_head
        )
    end
  end

  return true, nil
end

local function append_numbered_lines(out, header, lines)
  table.insert(out, header)
  table.insert(out, "```text")
  for idx, line in ipairs(lines or {}) do
    table.insert(out, string.format("%d: %s", idx, line))
  end
  table.insert(out, "```")
end

local function append_frozen_materialization(out, mat)
  if type(mat) ~= "table" then
    return
  end

  table.insert(out, "")
  table.insert(out, "## Frozen Review Materialization")
  table.insert(
    out,
    "- Review ONLY the frozen Git objects materialized below; do NOT rely on the live working "
      .. "tree or current HEAD if they differ."
  )
  table.insert(out, "- Source: " .. tostring(mat.source or "git_refs"))
  table.insert(out, "- Frozen Base SHA: " .. tostring(mat.base_sha or ""))
  if mat.head_sha then
    table.insert(out, "- Frozen Head SHA: " .. tostring(mat.head_sha))
  end
  if mat.snapshot_sha then
    table.insert(out, "- Frozen Snapshot SHA: " .. tostring(mat.snapshot_sha))
  end
  table.insert(
    out,
    "- Includes unsaved buffers: " .. tostring(mat.includes_unsaved_buffers == true)
  )

  local cov = mat.coverage or {}
  if cov.partial_coverage then
    table.insert(
      out,
      string.format(
        "- Coverage: PARTIAL (%d/%d files covered; %d omitted item(s)) — do NOT claim full pass.",
        tonumber(cov.covered_files) or 0,
        tonumber(cov.total_files) or 0,
        tonumber(cov.omitted_count) or #(mat.omitted_files or {})
      )
    )
    for _, item in ipairs(mat.omitted_files or {}) do
      local path_label = item.old_path and (item.old_path .. " -> " .. item.path) or item.path
      local detail = item.detail and (" — " .. item.detail) or ""
      table.insert(
        out,
        string.format(
          "  - UNCOVERED [%s]: %s%s",
          tostring(item.reason),
          tostring(path_label),
          detail
        )
      )
    end
  else
    table.insert(
      out,
      string.format(
        "- Coverage: FULL (%d/%d files covered)",
        tonumber(cov.covered_files) or #(mat.materialized_files or {}),
        tonumber(cov.total_files) or #(mat.files or {})
      )
    )
  end

  for _, f in ipairs(mat.materialized_files or {}) do
    local header = f.old_path
        and string.format("### %s -> %s (%s)", f.old_path, f.path, tostring(f.status))
      or string.format("### %s (%s)", f.path, tostring(f.status))
    table.insert(out, "")
    table.insert(out, header)
    if f.status == "D" then
      table.insert(out, "- Deleted in Modified side (exists only on Base side).")
    elseif f.status == "A" then
      table.insert(out, "- Added in Modified side (absent on Base side).")
    elseif f.old_path then
      table.insert(
        out,
        string.format("- Renamed from `%s` (Base) to `%s` (Modified).", f.old_path, f.path)
      )
    end

    if type(f.diff) == "string" and vim.trim(f.diff) ~= "" then
      table.insert(out, "#### Unified Diff")
      table.insert(out, "```diff")
      table.insert(out, (f.diff:gsub("\n$", "")))
      table.insert(out, "```")
    end

    if f.base_exists then
      append_numbered_lines(
        out,
        string.format(
          "#### Base (`%s:%s`)",
          tostring(mat.base_sha),
          tostring(f.base_path or f.path)
        ),
        f.base_lines
      )
    end
    if f.modified_exists then
      append_numbered_lines(
        out,
        string.format("#### Modified (`%s:%s`)", tostring(mat.target_sha), tostring(f.path)),
        f.modified_lines
      )
    end
  end
end

---@class PideReviewerInstructionsOpts
---@field ws? table
---@field changed_files? string[]
---@field requirement_text? string
---@field materialization? table
---@field materialization_opts? PideFrozenMaterializationOpts
---@field extra_sections? string

---@param rev_run PideReviewRun
---@param opts? PideReviewerInstructionsOpts
---@return string
function M.build_instructions(rev_run, opts)
  opts = opts or {}
  local ws = opts.ws or (rev_run.ws_id and workspace.get(rev_run.ws_id)) or nil
  local scope = rev_run.scope or { kind = "uncommitted", base_ref = "" }
  local axes = rev_run.axes or { standards = true, spec = true }

  local materialization = opts.materialization
  if materialization == nil and ws then
    materialization =
      review_refs.materialize_frozen_review(ws.root, rev_run, opts.materialization_opts)
  end

  local changed_files = opts.changed_files
  if not changed_files then
    changed_files = {}
    local src_files = (materialization and materialization.files)
      or (rev_run.frozen and rev_run.frozen.files)
      or {}
    for _, entry in ipairs(src_files) do
      if type(entry) == "table" and type(entry.path) == "string" and entry.path ~= "" then
        local label = entry.old_path and (entry.old_path .. " -> " .. entry.path) or entry.path
        local suffix = entry.binary and ", binary" or ""
        table.insert(changed_files, string.format("%s (%s%s)", label, entry.status or "M", suffix))
      end
    end
  end

  local out = {
    "You are an independent read-only code reviewer running a single review pass.",
    "",
    "## Review Scope",
    "- Scope kind: " .. tostring(scope.kind),
    "- Base ref: " .. tostring(scope.base_ref or ""),
  }
  if scope.head_ref then
    table.insert(out, "- Head ref: " .. tostring(scope.head_ref))
  elseif scope.head_snapshot then
    table.insert(out, "- Worktree snapshot: " .. tostring(scope.head_snapshot))
  end
  if #changed_files > 0 then
    table.insert(out, "- Changed files:")
    for _, f in ipairs(changed_files) do
      table.insert(out, "  - " .. tostring(f))
    end
  end

  append_frozen_materialization(out, materialization)

  if axes.standards ~= false then
    table.insert(out, "")
    table.insert(out, "## Axis 1: Standards (`standards`)")
    table.insert(
      out,
      "- Verify compliance with repository coding standards, architecture/layer boundaries, "
        .. "naming, error handling, read-only guards, tests, and documentation conventions."
    )
    if ws and vim.fn.filereadable(ws.root .. "/AGENTS.md") == 1 then
      table.insert(out, "- Read `AGENTS.md` in the workspace root and enforce its constraints.")
    end
    table.insert(out, '- Label every finding from this axis with `"axis": "standards"`.')
  end

  if axes.spec ~= false then
    local req = rev_run.requirement or {}
    local req_text = trim_non_empty(opts.requirement_text)
      or trim_non_empty(rev_run.requirement_text)
    table.insert(out, "")
    table.insert(out, "## Axis 2: Spec (`spec`)")
    table.insert(
      out,
      string.format(
        "- Requirement source: kind=%s | ref=%s%s%s",
        tostring(req.kind or ""),
        tostring(req.ref or ""),
        req.path and (" | path=" .. req.path) or "",
        req.revision and (" | revision=" .. req.revision) or ""
      )
    )
    if req_text then
      table.insert(out, "- Requirement details:")
      for _, line in ipairs(vim.split(req_text, "\n", { plain = true })) do
        table.insert(out, "  " .. line)
      end
    end
    table.insert(
      out,
      "- Verify implementation completeness, acceptance criteria, edge cases, and behavioral "
        .. "adherence against the original requirement."
    )
    table.insert(out, '- Label every finding from this axis with `"axis": "spec"`.')
  end

  local extra_sections = trim_non_empty(opts.extra_sections)
  if extra_sections then
    table.insert(out, "")
    table.insert(out, extra_sections)
  end

  table.insert(out, "")
  table.insert(out, "## Evidence Gate (Mandatory)")
  table.insert(
    out,
    "- Every formal finding MUST include concrete, verifiable `evidence` "
      .. '(`kind`: `"file_line"` with `path:line`, `"command_output"` with concrete output, '
      .. 'or `"spec_clause"` with concrete clause reference).'
  )
  table.insert(
    out,
    "- Do NOT put unverified hunches or observations without concrete evidence into `findings`; "
      .. "record them in `observations` instead (they will never be promoted to formal findings)."
  )

  table.insert(out, "")
  table.insert(out, "## Output Format")
  table.insert(
    out,
    "End your final response with exactly ONE fenced `" .. M.OUTPUT_FENCE .. "` JSON block:"
  )
  table.insert(out, "```" .. M.OUTPUT_FENCE)
  table.insert(
    out,
    [[{
  "version": 1,
  "findings": [
    {
      "axis": "standards | spec",
      "severity": "must_fix | should_fix | nit",
      "file": "relative/path.lua",
      "side": "modified | base",
      "range": { "start_line": 1, "end_line": 1 },
      "title": "Short title",
      "summary": "Actionable explanation",
      "evidence": {
        "kind": "file_line | command_output | spec_clause",
        "ref": "relative/path.lua:1",
        "text": "Concrete quoted snippet or output"
      },
      "requirement_ref": "Optional clause or standard reference",
      "suggestion": "Optional concrete fix"
    }
  ],
  "observations": []
}]]
  )
  table.insert(out, "```")

  return table.concat(out, "\n")
end

local function resolve_task_workspace(rev_run, opts)
  if type(opts.workspace) == "table" then
    return vim.deepcopy(opts.workspace)
  end
  local exec_ws_id = trim_non_empty(opts.execution_workspace_id)
  if exec_ws_id then
    return {
      mode = exec_ws_id == rev_run.ws_id and "current" or "worktree",
      ws_id = exec_ws_id,
    }
  end
  local head_ref = rev_run.scope and trim_non_empty(rev_run.scope.head_ref) or nil
  if head_ref then
    return { mode = "worktree", base_ref = head_ref }
  end
  return { mode = "worktree" }
end

---@param rev_run PideReviewRun
---@param opts? table
---@return PideTaskPackage
function M.build_task_package(rev_run, opts)
  opts = opts or {}
  local axes = rev_run.axes or { standards = true, spec = true }
  local axis_names = {}
  if axes.standards ~= false then
    table.insert(axis_names, "Standards")
  end
  if axes.spec ~= false then
    table.insert(axis_names, "Spec")
  end

  local attachments = {}
  if type(opts.attachments) == "table" then
    for _, att in ipairs(opts.attachments) do
      table.insert(attachments, vim.deepcopy(att))
    end
  end
  if type(rev_run.requirement) == "table" and util.non_empty(rev_run.requirement.path) then
    table.insert(attachments, {
      kind = rev_run.requirement.kind == "plan" and "plan" or "artifact",
      path = rev_run.requirement.path,
      revision = rev_run.requirement.revision,
      note = "Requirement source: " .. tostring(rev_run.requirement.ref),
    })
  end

  local tools = type(opts.tools) == "table" and vim.deepcopy(opts.tools)
    or vim.deepcopy(M.DEFAULT_TOOLS)

  return {
    goal = trim_non_empty(opts.goal) or string.format(
      "Review changes (%s) across %s",
      tostring(rev_run.scope and rev_run.scope.kind or "uncommitted"),
      table.concat(axis_names, " + ")
    ),
    completion = trim_non_empty(opts.completion)
      or (
        "Emit exactly one fenced "
        .. M.OUTPUT_FENCE
        .. " JSON block containing only evidence-backed findings."
      ),
    role = "reviewer",
    instructions = M.build_instructions(rev_run, opts),
    context_mode = opts.context_mode or "fresh",
    comment_ids = {},
    attachments = attachments,
    workspace = resolve_task_workspace(rev_run, opts),
    tools = tools,
    skills = type(opts.skills) == "table" and vim.deepcopy(opts.skills) or nil,
    model = util.non_empty(opts.model),
    thinking = util.non_empty(opts.thinking),
    foreground = opts.foreground == true,
    dedupe_key = trim_non_empty(opts.dedupe_key) or ("review:" .. rev_run.review_run_id),
  }
end

local function resolve_run_coverage(rev_run, opts)
  if type(opts) == "table" and type(opts.coverage) == "table" then
    local validated = run_store.validate_coverage(opts.coverage)
    if validated then
      return validated
    end
  end
  if type(rev_run.coverage) == "table" then
    local validated = run_store.validate_coverage(rev_run.coverage)
    if validated then
      return validated
    end
  end
  local frozen = type(rev_run.frozen) == "table" and rev_run.frozen or nil
  local omitted = frozen
      and type(frozen.omitted_files) == "table"
      and vim.deepcopy(frozen.omitted_files)
    or {}
  local total = frozen and type(frozen.files) == "table" and #frozen.files or 0
  return run_store.build_coverage(total, math.max(0, total - #omitted), omitted)
end

local function compute_verdict(finding_count, coverage)
  if finding_count > 0 then
    return "findings_found", false
  end
  if coverage and coverage.partial_coverage then
    return "incomplete", false
  end
  return "pass", true
end

local function finding_fingerprint(
  revision,
  file,
  side,
  start_line,
  end_line,
  severity,
  axis,
  summary
)
  return table.concat({
    tostring(revision or ""),
    tostring(file or ""),
    tostring(side or "modified"),
    tostring(start_line or 1),
    tostring(end_line or 1),
    tostring(severity or ""),
    tostring(axis or ""),
    tostring(summary or ""),
  }, "\0")
end

local function comment_fingerprint(revision, file, side, start_line, end_line, text)
  return table.concat({
    tostring(revision or ""),
    tostring(file or ""),
    tostring(side or "modified"),
    tostring(start_line or 1),
    tostring(end_line or 1),
    tostring(text or ""),
  }, "\0")
end

local function build_existing_landed_result(ws_id, rev_run, opts)
  local existing_findings = review_run.list_findings(rev_run.review_run_id, ws_id)
  local existing_comments = {}
  local seen_comments = {}
  for _, f in ipairs(existing_findings) do
    local cid = trim_non_empty(f.comment_id)
    if cid and not seen_comments[cid] then
      local c = comments.get(cid, ws_id)
      if c then
        seen_comments[cid] = true
        table.insert(existing_comments, c)
      end
    end
  end
  local coverage = resolve_run_coverage(rev_run, opts)
  local verdict = rev_run.verdict
  local full_pass = rev_run.full_pass
  if verdict == nil or full_pass == nil then
    verdict, full_pass = compute_verdict(#existing_findings, coverage)
  end
  local dropped = type(rev_run.unverified_observations) == "table"
      and vim.deepcopy(rev_run.unverified_observations)
    or {}
  local rejected = type(rev_run.rejected_findings) == "table"
      and vim.deepcopy(rev_run.rejected_findings)
    or {}
  return {
    review_run_id = rev_run.review_run_id,
    findings = existing_findings,
    comments = existing_comments,
    dropped_observations = dropped,
    unverified_observations = vim.deepcopy(dropped),
    rejected_findings = rejected,
    unverified_count = #dropped,
    coverage = coverage,
    partial_coverage = coverage.partial_coverage,
    full_pass = full_pass == true,
    verdict = verdict,
    already_finalized = true,
  }
end

---@class PideLandFindingsResult
---@field review_run_id string
---@field findings PideFinding[]
---@field comments PideComment[]
---@field dropped_observations { reason: string, detail?: string, raw: any }[]
---@field unverified_observations { reason: string, detail?: string, raw: any }[]
---@field rejected_findings { reason: string, detail?: string, raw: any }[]
---@field unverified_count integer
---@field coverage table
---@field partial_coverage boolean
---@field full_pass boolean
---@field verdict "pass"|"incomplete"|"findings_found"
---@field already_finalized? boolean

---@class PideLandFindingsOpts
---@field ws_id? string
---@field command_outputs? table[]
---@field requirement_text? string
---@field expected_snapshot_sha? string
---@field coverage? table
---@field status? string
---@field recovered_state? string|false

---@param review_run_id string
---@param parsed_or_input string|table
---@param opts? PideLandFindingsOpts
---@return PideLandFindingsResult|nil, string|nil
function M.land_findings(review_run_id, parsed_or_input, opts)
  opts = opts or {}
  local rev_run = review_run.get_review_run(review_run_id, opts.ws_id)
  if not rev_run then
    return nil, "unknown review run: " .. tostring(review_run_id)
  end

  local ws = workspace.get(rev_run.ws_id)
  if not ws then
    return nil, "unknown workspace: " .. tostring(rev_run.ws_id)
  end
  if workspace.is_read_only(ws) then
    return nil, "workspace is read-only"
  end

  local run_revision = run_store.run_revision(rev_run)
  if run_revision and rev_run.finalized_revision == run_revision then
    if opts.status ~= nil and rev_run.status ~= opts.status then
      local _, upd_err = review_run.update_review_run(rev_run.review_run_id, {
        status = opts.status,
        recovered_state = opts.recovered_state,
        interrupted = false,
        failure_reason = false,
      }, ws.id)
      if upd_err then
        return nil, upd_err
      end
    end
    return build_existing_landed_result(ws.id, rev_run, opts), nil
  end

  local parse_opts = { axes = rev_run.axes, ws_root = ws.root }
  local candidates = {}
  local dropped = {}

  if type(parsed_or_input) == "string" then
    local parsed, parse_err = M.parse_output(parsed_or_input, parse_opts)
    if not parsed then
      return nil, parse_err
    end
    candidates = parsed.findings
    dropped = parsed.dropped_observations
  elseif type(parsed_or_input) == "table" then
    local raw_list
    if type(parsed_or_input.findings) == "table" and vim.islist(parsed_or_input.findings) then
      raw_list = parsed_or_input.findings
      if type(parsed_or_input.dropped_observations) == "table" then
        for _, item in ipairs(parsed_or_input.dropped_observations) do
          table.insert(dropped, vim.deepcopy(item))
        end
      end
    elseif vim.islist(parsed_or_input) then
      raw_list = parsed_or_input
    else
      return nil, "findings input must be parsed output, raw text, or a list of findings"
    end

    for _, candidate in ipairs(raw_list) do
      local valid, err = validate_candidate_finding(candidate, parse_opts)
      if valid then
        table.insert(candidates, valid)
      else
        table.insert(dropped, { reason = err or "invalid_finding", raw = candidate })
      end
    end
  else
    return nil, "findings input must be parsed output, raw text, or a list of findings"
  end

  local verification = review_evidence.verify_findings(ws, rev_run, candidates, {
    command_outputs = opts.command_outputs,
    requirement_text = opts.requirement_text,
    expected_snapshot_sha = opts.expected_snapshot_sha,
  })
  for _, rej in ipairs(verification.rejected) do
    table.insert(dropped, vim.deepcopy(rej))
  end

  local existing_by_fp = {}
  for _, f in ipairs(review_run.list_findings(rev_run.review_run_id, ws.id)) do
    local fp = finding_fingerprint(
      f.revision,
      f.file,
      f.side,
      f.range and f.range.start_line,
      f.range and f.range.end_line,
      f.severity,
      f.axis,
      f.summary
    )
    if not existing_by_fp[fp] then
      existing_by_fp[fp] = f
    end
  end

  local existing_comments_by_fp = {}
  for _, c in ipairs(comments.list(ws.id)) do
    if
      c.origin == "reviewer"
      and c.review_run_id == rev_run.review_run_id
      and c.persisted ~= "dismissed"
    then
      local first_msg = type(c.messages) == "table" and c.messages[1] or nil
      local cfp = comment_fingerprint(
        c.revision,
        c.file,
        c.side,
        c.range and c.range.start_line,
        c.range and c.range.end_line,
        first_msg and first_msg.text or ""
      )
      if not existing_comments_by_fp[cfp] then
        existing_comments_by_fp[cfp] = c
      end
    end
  end

  local target_th = thread.get(rev_run.thread_id)
  local target_label = target_th and target_th.title or nil
  local turn_ref = rev_run.run_id or rev_run.review_run_id

  local landed_findings = {}
  local landed_comments = {}
  local seen_finding_ids = {}
  for _, entry in ipairs(verification.verified) do
    local item = entry.finding
    local loc = entry.location
    local ffp = finding_fingerprint(
      loc.revision,
      loc.file,
      loc.side,
      loc.range.start_line,
      loc.range.end_line,
      item.severity,
      item.axis,
      item.summary
    )
    local reused = existing_by_fp[ffp]
    if reused then
      if not seen_finding_ids[reused.finding_id] then
        seen_finding_ids[reused.finding_id] = true
        table.insert(landed_findings, reused)
        local linked_comment = reused.comment_id and comments.get(reused.comment_id, ws.id) or nil
        if linked_comment then
          table.insert(landed_comments, linked_comment)
        end
      end
    else
      local comment_text = M.format_finding_comment_text(item)
      local cfp = comment_fingerprint(
        loc.revision,
        loc.file,
        loc.side,
        loc.range.start_line,
        loc.range.end_line,
        comment_text
      )
      local comment = existing_comments_by_fp[cfp]
      local created_comment = false
      if not comment then
        local c_err
        comment, c_err = comments.create_reviewer_finding(ws.id, {
          file = loc.file,
          source_type = "diff",
          side = loc.side,
          start_line = loc.range.start_line,
          end_line = loc.range.end_line,
          base_ref = loc.base_ref,
          target_ref = loc.target_ref,
          head_ref = loc.head_ref,
          review_run_id = rev_run.review_run_id,
          evidence = item.evidence,
          revision = loc.revision,
          text = comment_text,
          target_thread_id = rev_run.thread_id,
          target_label = target_label,
          turn_ref = turn_ref,
        })
        if not comment then
          return nil, c_err or "failed to create finding comment"
        end
        created_comment = true
        existing_comments_by_fp[cfp] = comment
      end

      local persisted_finding, f_err = review_run.add_finding(rev_run.review_run_id, {
        comment_id = comment.id,
        file = loc.file,
        side = loc.side,
        range = loc.range,
        base_ref = loc.base_ref,
        target_ref = loc.target_ref,
        head_ref = loc.head_ref,
        axis = item.axis,
        severity = item.severity,
        evidence = item.evidence,
        summary = item.summary,
        revision = loc.revision,
      }, ws.id)
      if not persisted_finding then
        if created_comment then
          pcall(comments.dismiss, comment.id, ws.id)
          existing_comments_by_fp[cfp] = nil
        end
        return nil, f_err or "failed to persist finding"
      end

      existing_by_fp[ffp] = persisted_finding
      seen_finding_ids[persisted_finding.finding_id] = true
      table.insert(landed_comments, comment)
      table.insert(landed_findings, persisted_finding)
    end
  end

  local all_findings = review_run.list_findings(rev_run.review_run_id, ws.id)
  local coverage = resolve_run_coverage(rev_run, opts)
  local verdict, full_pass = compute_verdict(#all_findings, coverage)

  local update_patch = {
    coverage = coverage,
    verdict = verdict,
    full_pass = full_pass,
    unverified_observations = dropped,
    rejected_findings = verification.rejected,
    finalized_revision = run_revision,
  }
  if opts.status ~= nil then
    update_patch.status = opts.status
    update_patch.interrupted = false
    update_patch.failure_reason = false
    if opts.recovered_state ~= nil then
      update_patch.recovered_state = opts.recovered_state
    end
  end

  local _, upd_err = review_run.update_review_run(rev_run.review_run_id, update_patch, ws.id)
  if upd_err then
    return nil, upd_err
  end

  return {
    review_run_id = rev_run.review_run_id,
    findings = landed_findings,
    comments = landed_comments,
    dropped_observations = dropped,
    unverified_observations = vim.deepcopy(dropped),
    rejected_findings = verification.rejected,
    unverified_count = #dropped,
    coverage = coverage,
    partial_coverage = coverage.partial_coverage,
    full_pass = full_pass,
    verdict = verdict,
  },
    nil
end

local function record_result(tracked, outcome)
  results_by_review_run[tracked.review_run_id] = outcome
  if type(tracked.on_complete) == "function" then
    pcall(tracked.on_complete, vim.deepcopy(outcome))
  end
end

local function finalize_from_executor(tracked, ev)
  local function finish_error(status, err_msg, extra_patch)
    local patch = {
      status = status,
      failure_reason = err_msg or false,
    }
    if type(extra_patch) == "table" then
      for k, v in pairs(extra_patch) do
        patch[k] = v
      end
    end
    pcall(review_run.update_review_run, tracked.review_run_id, patch, tracked.ws_id)
    if not tracked.silent and err_msg then
      util.notify("Reviewer run failed: " .. tostring(err_msg), vim.log.levels.WARN)
    end
    local existing_findings = review_run.list_findings(tracked.review_run_id, tracked.ws_id)
    local existing_comments = {}
    for _, f in ipairs(existing_findings) do
      local c = f.comment_id and comments.get(f.comment_id, tracked.ws_id) or nil
      if c then
        table.insert(existing_comments, c)
      end
    end
    record_result(tracked, {
      review_run_id = tracked.review_run_id,
      run_id = ev.run_id,
      status = status,
      error = err_msg,
      findings = existing_findings,
      comments = existing_comments,
      dropped_observations = {},
      unverified_observations = {},
      rejected_findings = {},
      unverified_count = 0,
      coverage = tracked.coverage,
      partial_coverage = tracked.coverage and tracked.coverage.partial_coverage or false,
      full_pass = false,
      verdict = nil,
    })
  end

  if ev.status == "cancelled" then
    finish_error("cancelled", trim_non_empty(ev.reason), {
      recovered_state = tracked.recovered and "cancelled_after_restart" or nil,
    })
    return
  end
  if ev.status ~= "completed" and ev.status ~= "budget_exhausted" then
    finish_error("failed", tostring(ev.reason or "reviewer run failed"), {
      interrupted = tracked.recovered == true or nil,
      recovered_state = tracked.recovered and "interrupted" or nil,
    })
    return
  end

  local landed, land_err = M.land_findings(tracked.review_run_id, ev.summary or "", {
    ws_id = tracked.ws_id,
    coverage = tracked.coverage,
    command_outputs = tracked.command_outputs,
    requirement_text = tracked.requirement_text,
    status = "completed",
    recovered_state = tracked.recovered and "finalized_after_restart" or false,
  })
  if not landed then
    finish_error("failed", land_err, {
      recovered_state = tracked.recovered and "failed_after_restart" or nil,
    })
    return
  end

  record_result(tracked, {
    review_run_id = tracked.review_run_id,
    run_id = ev.run_id,
    status = "completed",
    error = nil,
    findings = landed.findings,
    comments = landed.comments,
    dropped_observations = landed.dropped_observations,
    unverified_observations = landed.unverified_observations,
    rejected_findings = landed.rejected_findings,
    unverified_count = landed.unverified_count,
    coverage = landed.coverage,
    partial_coverage = landed.partial_coverage,
    full_pass = landed.full_pass,
    verdict = landed.verdict,
    already_finalized = landed.already_finalized,
  })
end

local function handle_run_result(ev)
  if type(ev) ~= "table" or ev.type ~= "run_result" or type(ev.run_id) ~= "string" then
    return
  end
  local tracked = active_runs[ev.run_id]
  if not tracked then
    return
  end
  active_runs[ev.run_id] = nil
  finalize_from_executor(tracked, ev)
end

local function ensure_event_listener()
  if not event_unsub then
    event_unsub = subagents.on_event(handle_run_result)
  end
end

local function apply_recovery_patch(ws, rev_run, read_only, patch)
  if read_only then
    run_store.apply_in_memory_run_patch(ws.id, rev_run.review_run_id, patch)
  else
    pcall(review_run.update_review_run, rev_run.review_run_id, patch, ws.id)
  end
end

local function classify_lost_executor_reason(rev_run, sub_run)
  if not sub_run then
    if not trim_non_empty(rev_run.run_id) then
      return "interrupted_no_executor"
    end
    return "executor_lost_after_restart"
  end
  if sub_run.recovered_state == "detached_running" then
    return "executor_detached_after_restart"
  end
  if sub_run.recovered_state == "incomplete" or sub_run.reason == "incomplete_after_restart" then
    return "interrupted_after_restart"
  end
  if sub_run.status == "failed" then
    return trim_non_empty(sub_run.reason) or "executor_failed_after_restart"
  end
  return "interrupted_after_restart"
end

local function is_rework_delivery_live(thread_id, delivery_id)
  if not trim_non_empty(thread_id) or not trim_non_empty(delivery_id) then
    return false
  end
  local qs = thread.queue_state(thread_id)
  if type(qs) == "table" and qs.client_id ~= nil and not qs.terminated then
    for _, rec in ipairs(qs.records or {}) do
      if
        type(rec) == "table"
        and rec.delivery_id == delivery_id
        and (rec.phase == "queued" or rec.phase == "submitting")
      then
        return true
      end
    end
  end
  local th = thread.get(thread_id)
  return th ~= nil and th.status == "running" and qs ~= nil and qs.client_id ~= nil
end

local function reconcile_inflight_rework(ws, rev_run, read_only)
  local now = os.time()
  local reason = "interrupted_after_restart"
  local dispatches = type(rev_run.rework_dispatches) == "table"
      and vim.deepcopy(rev_run.rework_dispatches)
    or nil
  local changed = false
  local active_transitioned = false

  if dispatches then
    for _, entry in ipairs(dispatches) do
      if
        type(entry) == "table"
        and entry.route == "follow_up"
        and thread.IN_FLIGHT_DISPATCH_STATUSES[entry.status]
      then
        local target_thread_id = (
          type(entry.target) == "table" and trim_non_empty(entry.target.thread_id)
        ) or trim_non_empty(rev_run.rework_thread_id)
        if not is_rework_delivery_live(target_thread_id, entry.delivery_id) then
          entry.status = "unknown"
          entry.reason = reason
          entry.updated_at = now
          changed = true
          if
            rev_run.rework_route == "follow_up"
            and trim_non_empty(rev_run.rework_delivery_id) == entry.delivery_id
            and (
              rev_run.rework_revision == nil
              or entry.revision == nil
              or rev_run.rework_revision == entry.revision
            )
          then
            active_transitioned = true
          end
        end
      end
    end
  end

  if
    not active_transitioned
    and rev_run.rework_route == "follow_up"
    and trim_non_empty(rev_run.rework_delivery_id)
    and thread.IN_FLIGHT_DISPATCH_STATUSES[rev_run.rework_status]
    and not is_rework_delivery_live(rev_run.rework_thread_id, rev_run.rework_delivery_id)
  then
    active_transitioned = true
    changed = true
  end

  if not changed then
    return false
  end

  local patch = {}
  if dispatches then
    patch.rework_dispatches = dispatches
  end
  if active_transitioned then
    patch.rework_status = "unknown"
    patch.rework_reason = reason
  end
  apply_recovery_patch(ws, rev_run, read_only, patch)
  return true
end

local function reconcile_running_run(ws, rev_run, read_only, summary)
  local run_revision = run_store.run_revision(rev_run)
  local sub_run = trim_non_empty(rev_run.run_id) and subagents.get(rev_run.run_id) or nil
  local is_live = sub_run ~= nil and subagents.is_live_run(sub_run.run_id)

  if is_live then
    ensure_event_listener()
    if not active_runs[sub_run.run_id] then
      active_runs[sub_run.run_id] = {
        review_run_id = rev_run.review_run_id,
        ws_id = ws.id,
        silent = true,
        coverage = resolve_run_coverage(rev_run),
        command_outputs = rev_run.command_outputs,
        requirement_text = rev_run.requirement_text,
      }
    end
    summary.reattached = summary.reattached + 1
    summary.reconciled = summary.reconciled + 1
  elseif run_revision and rev_run.finalized_revision == run_revision then
    apply_recovery_patch(ws, rev_run, read_only, {
      status = "completed",
      interrupted = false,
      failure_reason = false,
      recovered_state = read_only and "readonly_adjusted" or "finalized_after_restart",
    })
    summary.finalized = summary.finalized + 1
    summary.reconciled = summary.reconciled + 1
  elseif
    sub_run ~= nil and (sub_run.status == "completed" or sub_run.status == "budget_exhausted")
  then
    if read_only then
      apply_recovery_patch(ws, rev_run, true, {
        status = "failed",
        failure_reason = "executor_finished_readonly",
        interrupted = true,
        recovered_state = "readonly_adjusted",
      })
      summary.interrupted = summary.interrupted + 1
    else
      local sub_res = subagents.result(sub_run.run_id) or sub_run.result
      finalize_from_executor({
        review_run_id = rev_run.review_run_id,
        ws_id = ws.id,
        silent = true,
        coverage = resolve_run_coverage(rev_run),
        command_outputs = rev_run.command_outputs,
        requirement_text = rev_run.requirement_text,
        recovered = true,
      }, {
        run_id = sub_run.run_id,
        status = sub_run.status,
        reason = sub_run.reason,
        summary = type(sub_res) == "table" and sub_res.summary or "",
      })
      summary.finalized = summary.finalized + 1
    end
    summary.reconciled = summary.reconciled + 1
  elseif sub_run ~= nil and sub_run.status == "cancelled" then
    apply_recovery_patch(ws, rev_run, read_only, {
      status = "cancelled",
      failure_reason = trim_non_empty(sub_run.reason) or "cancelled",
      interrupted = false,
      recovered_state = read_only and "readonly_adjusted" or "cancelled_after_restart",
    })
    summary.reconciled = summary.reconciled + 1
  else
    local reason = classify_lost_executor_reason(rev_run, sub_run)
    apply_recovery_patch(ws, rev_run, read_only, {
      status = "failed",
      failure_reason = reason,
      interrupted = true,
      recovered_state = read_only and "readonly_adjusted" or "interrupted",
    })
    summary.interrupted = summary.interrupted + 1
    summary.reconciled = summary.reconciled + 1
  end
end

---@param ws_or_id table|string
---@return table|nil, string|nil
function M.reconcile_workspace(ws_or_id)
  local ws, ws_err = run_store.resolve_workspace(ws_or_id)
  if not ws then
    return nil, ws_err
  end
  local st = run_store.get_ws_store(ws.id)
  if not st then
    return { reconciled = 0, reattached = 0, finalized = 0, interrupted = 0 }, nil
  end

  local read_only = workspace.is_read_only(ws)
  local summary = { reconciled = 0, reattached = 0, finalized = 0, interrupted = 0 }

  for _, rev_id in ipairs(st.run_order) do
    local rev_run = st.runs[rev_id]
    if rev_run then
      if rev_run.status == "running" then
        reconcile_running_run(ws, rev_run, read_only, summary)
      end

      if reconcile_inflight_rework(ws, st.runs[rev_id] or rev_run, read_only) then
        summary.reconciled = summary.reconciled + 1
      end
    end
  end

  return summary, nil
end

---@param review_run_id string
---@param opts? table
---@return table|nil, string|nil
function M.restart_review_run(review_run_id, opts)
  opts = opts or {}
  if type(opts) ~= "table" then
    return nil, "restart options must be a table"
  end
  local prior = review_run.get_review_run(review_run_id, opts.ws_id)
  if not prior then
    return nil, "unknown review run: " .. tostring(review_run_id)
  end
  local ws = workspace.get(prior.ws_id)
  if not ws then
    return nil, "unknown workspace: " .. tostring(prior.ws_id)
  end
  if workspace.is_read_only(ws) then
    return nil, "workspace is read-only"
  end
  if prior.status == "running" then
    return nil, "review run is still running: " .. prior.review_run_id
  end

  local scope = opts.scope
  if scope == nil then
    local prior_scope = type(prior.scope) == "table" and prior.scope or {}
    if
      prior_scope.kind ~= "uncommitted"
      and trim_non_empty(prior.base_ref)
      and trim_non_empty(prior.head_ref)
    then
      scope = { kind = "refs", base_ref = prior.base_ref, head_ref = prior.head_ref }
    else
      scope = {
        kind = prior_scope.kind or "uncommitted",
        base_ref = trim_non_empty(prior_scope.base_ref),
        head_ref = trim_non_empty(prior_scope.head_ref),
      }
    end
  end

  return M.start_reviewer_run(vim.tbl_extend("force", {}, opts, {
    ws_id = ws.id,
    thread_id = opts.thread_id ~= nil and opts.thread_id or prior.thread_id,
    target_thread_id = opts.target_thread_id ~= nil and opts.target_thread_id
      or prior.target_thread_id,
    axes = opts.axes ~= nil and opts.axes or prior.axes,
    requirement = opts.requirement ~= nil and opts.requirement or prior.requirement,
    requirement_text = opts.requirement_text ~= nil and opts.requirement_text
      or prior.requirement_text,
    command_outputs = opts.command_outputs ~= nil and opts.command_outputs or prior.command_outputs,
    scope = scope,
    parent_review_run_id = opts.parent_review_run_id or prior.review_run_id,
  }))
end

local function resolve_initiating_thread_id(ws, opts)
  local explicit = trim_non_empty(opts.thread_id) or trim_non_empty(opts.parent_thread_id)
  if explicit then
    return explicit
  end
  local active_id = ui.active_thread_id()
  local active_th = active_id and thread.get(active_id) or nil
  if active_th and active_th.ws_id == ws.id then
    return active_th.id
  end
  return nil
end

---@param opts table
---@return table|nil, string|nil
function M.start_reviewer_run(opts)
  if type(opts) ~= "table" then
    return nil, "reviewer run options must be a table"
  end

  local ws, ws_err = run_store.resolve_workspace(opts.ws_id)
  if not ws then
    return nil, ws_err
  end
  if workspace.is_read_only(ws) then
    return nil, "workspace is read-only"
  end

  local thread_id = resolve_initiating_thread_id(ws, opts)
  if not thread_id then
    return nil, "thread_id is required"
  end

  -- Resolve requirement fallback and validate axes/requirement before snapshots or worktrees.
  local req_res, req_res_err = review_requirement.resolve_requirement_fallback({
    ws = ws,
    ws_id = ws.id,
    thread_id = thread_id,
    target_thread_id = opts.target_thread_id,
    axes = opts.axes,
    requirement = opts.requirement,
    requirement_text = opts.requirement_text,
  })
  if not req_res then
    return nil, req_res_err
  end
  local axes, axes_err = run_store.validate_axes(req_res.axes)
  if not axes then
    return nil, axes_err
  end
  local _, req_err = run_store.validate_requirement(req_res.requirement, axes.spec)
  if req_err then
    return nil, req_err
  end

  local frozen_scope, frozen_err =
    review_refs.resolve_frozen_scope(ws.root, opts.scope or { kind = "uncommitted" }, {
      snapshot_sha = opts.snapshot_sha,
      include_unsaved_buffers = opts.include_unsaved_buffers == true,
    })
  if not frozen_scope then
    return nil, frozen_err
  end

  local exec_ok, exec_err = M.validate_execution_workspace(ws, frozen_scope, opts)
  if not exec_ok then
    return nil, exec_err
  end

  local materialization, mat_err =
    review_refs.materialize_frozen_review(ws.root, frozen_scope, opts.materialization_opts)
  if not materialization then
    return nil, mat_err
  end

  local pre_run_id = trim_non_empty(opts.run_id) or ("run-" .. util.unique_token())
  local rev_run, rev_err = review_run.create_review_run({
    ws_id = ws.id,
    thread_id = thread_id,
    target_thread_id = opts.target_thread_id,
    run_id = pre_run_id,
    requirement = req_res.requirement,
    requirement_text = req_res.requirement_text,
    command_outputs = opts.command_outputs,
    scope = opts.scope,
    frozen_scope = frozen_scope,
    coverage = materialization.coverage,
    axes = req_res.axes,
    status = "running",
    parent_review_run_id = opts.parent_review_run_id,
    incremental = opts.incremental,
    blast_radius = opts.blast_radius,
    snapshot_sha = opts.snapshot_sha,
    include_unsaved_buffers = opts.include_unsaved_buffers,
  })
  if not rev_run then
    return nil, rev_err
  end

  local task_package = M.build_task_package(rev_run, {
    ws = ws,
    goal = opts.goal,
    completion = opts.completion,
    changed_files = opts.changed_files,
    requirement_text = req_res.requirement_text,
    materialization = materialization,
    materialization_opts = opts.materialization_opts,
    extra_sections = opts.extra_sections,
    attachments = opts.attachments,
    workspace = opts.workspace,
    execution_workspace_id = opts.execution_workspace_id,
    tools = opts.tools,
    skills = opts.skills,
    model = opts.model,
    thinking = opts.thinking,
    foreground = opts.foreground,
    dedupe_key = opts.dedupe_key,
  })

  ensure_event_listener()
  active_runs[pre_run_id] = {
    review_run_id = rev_run.review_run_id,
    ws_id = ws.id,
    silent = opts.silent == true,
    on_complete = opts.on_complete,
    coverage = materialization.coverage,
    command_outputs = opts.command_outputs,
    requirement_text = req_res.requirement_text,
  }

  local spawn_opts = {
    run_id = pre_run_id,
    parent_thread_id = thread_id,
    parent_run_id = opts.parent_run_id,
    depth = opts.depth,
    source_workspace_id = ws.id,
    execution_workspace_id = opts.execution_workspace_id,
    provider = opts.provider,
    budget = opts.budget,
    command = opts.command,
    timeout_ms = opts.timeout_ms,
    silent = opts.silent,
  }

  local run = nil
  local child_thread = nil
  local launch_err = nil
  if opts.adopt ~= false then
    local launched, err = thread.spawn_subagent(task_package, {
      spawn_opts = spawn_opts,
      parent_thread_id = thread_id,
      title = trim_non_empty(opts.title) or ("Reviewer · " .. rev_run.review_run_id),
      model = task_package.model,
      thinking = task_package.thinking,
    })
    if not launched then
      launch_err = err
    else
      run = launched.run
      child_thread = launched.thread
    end
  else
    run, launch_err = subagents.spawn(task_package, spawn_opts)
  end
  if not run then
    active_runs[pre_run_id] = nil
    pcall(review_run.update_review_run, rev_run.review_run_id, {
      status = "failed",
      failure_reason = tostring(launch_err or "spawn_failed"),
    }, ws.id)
    return nil, launch_err
  end

  -- Emit degradation notice only after launch succeeds.
  if req_res.degraded and req_res.notice and opts.silent ~= true then
    util.notify(req_res.notice, vim.log.levels.WARN)
  end

  local latest_run = review_run.get_review_run(rev_run.review_run_id, ws.id) or rev_run
  local landing = results_by_review_run[rev_run.review_run_id]
  return {
    review_run = latest_run,
    run = run,
    child_thread = child_thread,
    task_package = task_package,
    materialization = materialization,
    coverage = materialization.coverage,
    landing = landing and vim.deepcopy(landing) or nil,
    requirement_resolution = vim.deepcopy(req_res),
  },
    nil
end

---@param review_run_id string
---@return table|nil
function M.get_result(review_run_id)
  local res = review_run_id and results_by_review_run[review_run_id] or nil
  return res and vim.deepcopy(res) or nil
end

function M.enable()
  ensure_event_listener()
end

function M.reset()
  if event_unsub then
    local unsub = event_unsub
    event_unsub = nil
    pcall(unsub)
  end
  active_runs = {}
  results_by_review_run = {}
end

return M
