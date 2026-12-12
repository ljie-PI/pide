--- Single-run Standards+Spec reviewer orchestration, strict output parser, and comment landing.
local comments = require("pide.comments")
local review_diff = require("pide.review.diff")
local review_run = require("pide.review.run")
local run_store = require("pide.review.run_store")
local subagents = require("pide.subagents")
local thread = require("pide.thread")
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

  return { kind = kind, ref = ref, text = text }, nil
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
    suggestion = suggestion,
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

local function discover_scope_files(ws, scope)
  if not ws or type(scope) ~= "table" then
    return {}
  end
  local discovered = review_diff.discover_changes(ws, { scope = scope })
  if not discovered or type(discovered.files) ~= "table" then
    return {}
  end
  local paths = {}
  for _, entry in ipairs(discovered.files) do
    if type(entry) == "table" and type(entry.path) == "string" and entry.path ~= "" then
      table.insert(paths, string.format("%s (%s)", entry.path, entry.status or "M"))
    end
  end
  return paths
end

---@param rev_run PideReviewRun
---@param opts? { ws?: table, changed_files?: string[], requirement_text?: string }
---@return string
function M.build_instructions(rev_run, opts)
  opts = opts or {}
  local ws = opts.ws or (rev_run.ws_id and workspace.get(rev_run.ws_id)) or nil
  local scope = rev_run.scope or { kind = "uncommitted", base_ref = "" }
  local axes = rev_run.axes or { standards = true, spec = true }
  local changed_files = opts.changed_files or discover_scope_files(ws, scope)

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
    if trim_non_empty(opts.requirement_text) then
      table.insert(out, "- Requirement details:")
      for _, line in ipairs(vim.split(opts.requirement_text, "\n", { plain = true })) do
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

---@class PideLandFindingsResult
---@field review_run_id string
---@field findings PideFinding[]
---@field comments PideComment[]
---@field dropped_observations { reason: string, raw: any }[]
---@field unverified_count integer

---@param review_run_id string
---@param parsed_or_input string|table
---@param opts? { ws_id?: string }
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

  local parse_opts = { axes = rev_run.axes, ws_root = ws.root }
  local verified = {}
  local dropped = {}

  if type(parsed_or_input) == "string" then
    local parsed, parse_err = M.parse_output(parsed_or_input, parse_opts)
    if not parsed then
      return nil, parse_err
    end
    verified = parsed.findings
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
        table.insert(verified, valid)
      else
        table.insert(dropped, { reason = err or "invalid_finding", raw = candidate })
      end
    end
  else
    return nil, "findings input must be parsed output, raw text, or a list of findings"
  end

  local target_th = thread.get(rev_run.thread_id)
  local target_label = target_th and target_th.title or nil
  local turn_ref = rev_run.run_id or rev_run.review_run_id

  local landed_findings = {}
  local landed_comments = {}
  for _, item in ipairs(verified) do
    local base_ref = rev_run.scope.base_ref
    local head_ref = rev_run.scope.head_ref or rev_run.scope.head_snapshot
    local target_ref = item.side == "modified" and rev_run.scope.head_ref or nil
    local revision = rev_run.baseline and rev_run.baseline.ref or nil

    local comment, c_err = comments.create_reviewer_finding(ws.id, {
      file = item.file,
      source_type = "diff",
      side = item.side,
      start_line = item.range.start_line,
      end_line = item.range.end_line,
      base_ref = base_ref,
      target_ref = target_ref,
      head_ref = head_ref,
      review_run_id = rev_run.review_run_id,
      evidence = item.evidence,
      revision = revision,
      text = M.format_finding_comment_text(item),
      target_thread_id = rev_run.thread_id,
      target_label = target_label,
      turn_ref = turn_ref,
    })
    if not comment then
      return nil, c_err or "failed to create finding comment"
    end

    local persisted_finding, f_err = review_run.add_finding(rev_run.review_run_id, {
      comment_id = comment.id,
      file = item.file,
      side = item.side,
      range = item.range,
      base_ref = base_ref,
      target_ref = target_ref,
      head_ref = head_ref,
      axis = item.axis,
      severity = item.severity,
      evidence = item.evidence,
      summary = item.summary,
      revision = revision,
    }, ws.id)
    if not persisted_finding then
      pcall(comments.dismiss, comment.id, ws.id)
      return nil, f_err or "failed to persist finding"
    end

    table.insert(landed_comments, comment)
    table.insert(landed_findings, persisted_finding)
  end

  return {
    review_run_id = rev_run.review_run_id,
    findings = landed_findings,
    comments = landed_comments,
    dropped_observations = dropped,
    unverified_count = #dropped,
  },
    nil
end

local function record_result(tracked, outcome)
  results_by_review_run[tracked.review_run_id] = outcome
  if type(tracked.on_complete) == "function" then
    pcall(tracked.on_complete, vim.deepcopy(outcome))
  end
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

  local function finish_error(status, err_msg)
    pcall(review_run.update_review_run, tracked.review_run_id, { status = status }, tracked.ws_id)
    if not tracked.silent and err_msg then
      util.notify("Reviewer run failed: " .. tostring(err_msg), vim.log.levels.WARN)
    end
    record_result(tracked, {
      review_run_id = tracked.review_run_id,
      run_id = ev.run_id,
      status = status,
      error = err_msg,
      findings = {},
      comments = {},
      dropped_observations = {},
      unverified_count = 0,
    })
  end

  if ev.status == "cancelled" then
    finish_error("cancelled", nil)
    return
  end
  if ev.status ~= "completed" and ev.status ~= "budget_exhausted" then
    finish_error("failed", tostring(ev.reason or "reviewer run failed"))
    return
  end

  local landed, land_err =
    M.land_findings(tracked.review_run_id, ev.summary or "", { ws_id = tracked.ws_id })
  if not landed then
    finish_error("failed", land_err)
    return
  end

  local _, upd_err =
    review_run.update_review_run(tracked.review_run_id, { status = "completed" }, tracked.ws_id)
  if upd_err then
    finish_error("failed", upd_err)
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
    unverified_count = landed.unverified_count,
  })
end

local function ensure_event_listener()
  if not event_unsub then
    event_unsub = subagents.on_event(handle_run_result)
  end
end

local function resolve_initiating_thread_id(ws, opts)
  local explicit = trim_non_empty(opts.thread_id) or trim_non_empty(opts.parent_thread_id)
  if explicit then
    return explicit
  end
  local ws_threads = thread.list(ws.id)
  return ws_threads[1] and ws_threads[1].id or nil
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

  local pre_run_id = trim_non_empty(opts.run_id) or ("run-" .. util.unique_token())
  local rev_run, rev_err = review_run.create_review_run({
    ws_id = ws.id,
    thread_id = thread_id,
    target_thread_id = opts.target_thread_id,
    run_id = pre_run_id,
    requirement = opts.requirement,
    scope = opts.scope,
    axes = opts.axes,
    status = "running",
    parent_review_run_id = opts.parent_review_run_id,
    incremental = opts.incremental,
    blast_radius = opts.blast_radius,
    snapshot_sha = opts.snapshot_sha,
  })
  if not rev_run then
    return nil, rev_err
  end

  local task_package = M.build_task_package(rev_run, {
    ws = ws,
    goal = opts.goal,
    completion = opts.completion,
    changed_files = opts.changed_files,
    requirement_text = opts.requirement_text,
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
  }

  local spawn_opts = {
    run_id = pre_run_id,
    parent_thread_id = thread_id,
    source_workspace_id = ws.id,
    execution_workspace_id = opts.execution_workspace_id,
    provider = opts.provider,
    budget = opts.budget,
    command = opts.command,
    timeout_ms = opts.timeout_ms,
    silent = opts.silent,
  }

  local run, spawn_err = subagents.spawn(task_package, spawn_opts)
  if not run then
    active_runs[pre_run_id] = nil
    pcall(review_run.update_review_run, rev_run.review_run_id, { status = "failed" }, ws.id)
    return nil, spawn_err
  end

  local child_thread = nil
  if opts.adopt ~= false then
    local adopted, adopt_err = thread.adopt_run(run.run_id, {
      parent_thread_id = thread_id,
      title = trim_non_empty(opts.title) or ("Reviewer · " .. rev_run.review_run_id),
      execution_workspace_id = run.execution_workspace_id,
      model = task_package.model,
      thinking = task_package.thinking,
    })
    if not adopted then
      active_runs[pre_run_id] = nil
      pcall(review_run.update_review_run, rev_run.review_run_id, { status = "failed" }, ws.id)
      return nil, adopt_err
    end
    child_thread = adopted
  end

  local latest_run = review_run.get_review_run(rev_run.review_run_id, ws.id) or rev_run
  local landing = results_by_review_run[rev_run.review_run_id]
  return {
    review_run = latest_run,
    run = run,
    child_thread = child_thread,
    task_package = task_package,
    landing = landing and vim.deepcopy(landing) or nil,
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
