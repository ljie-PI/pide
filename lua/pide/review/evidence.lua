--- Pre-landing verification for Reviewer findings against frozen snapshots,
--- observable command outputs, and versioned requirement clauses.
local background = require("pide.background")
local review_refs = require("pide.review.refs")
local run_store = require("pide.review.run_store")
local subagents = require("pide.subagents")
local thread = require("pide.thread")
local workspace = require("pide.workspace")

local M = {}

local trim_non_empty = run_store.trim_non_empty

local function normalize_newlines(s)
  return (tostring(s or ""):gsub("\r\n", "\n"):gsub("\r", "\n"))
end

local function normalize_ws(s)
  return vim.trim(normalize_newlines(s)):gsub("%s+", " ")
end

local function normalize_rel_path(raw_path, ws_root)
  local path = trim_non_empty(raw_path)
  if not path or path:find("%z") then
    return nil
  end
  path = path:gsub("\\", "/")
  if ws_root then
    local rel = workspace.relative_path(ws_root, path)
    if not rel or rel == "" or rel:sub(-1) == "/" then
      return nil
    end
    return (rel:gsub("\\", "/"))
  end
  if path:sub(1, 1) == "/" or path:match("^[A-Za-z]:") or path:sub(-1) == "/" then
    return nil
  end
  return path
end

local function slice_lines(lines, start_line, end_line)
  if type(lines) ~= "table" or start_line < 1 or end_line < start_line or end_line > #lines then
    return nil
  end
  local out = {}
  for i = start_line, end_line do
    table.insert(out, lines[i] or "")
  end
  return out
end

local function quote_matches_lines(lines, start_line, end_line, expected_text)
  local expected = trim_non_empty(expected_text)
  if not expected then
    return true
  end
  local slice = slice_lines(lines, start_line, end_line)
  if not slice then
    return false
  end
  local actual = normalize_newlines(table.concat(slice, "\n"))
  local norm_expected = normalize_newlines(expected)
  if actual == norm_expected or vim.trim(actual) == vim.trim(norm_expected) then
    return true
  end
  if actual:find(vim.trim(norm_expected), 1, true) ~= nil then
    return true
  end

  local exp_lines = {}
  for _, line in ipairs(vim.split(norm_expected, "\n", { plain = true })) do
    local t = vim.trim(line)
    if t ~= "" then
      table.insert(exp_lines, t)
    end
  end
  if #exp_lines == 0 then
    return true
  end
  local cursor = 1
  for _, exp_line in ipairs(exp_lines) do
    local found = false
    for idx = cursor, #slice do
      if slice[idx]:find(exp_line, 1, true) ~= nil then
        cursor = idx + 1
        found = true
        break
      end
    end
    if not found then
      return false
    end
  end
  return true
end

local function parse_file_line_ref(ref, ws_root)
  local trimmed = trim_non_empty(ref)
  if not trimmed then
    return nil
  end
  local path_part, s_str, e_str = trimmed:match("^(.+):L?(%d+)%-L?(%d+)$")
  if not path_part then
    path_part, s_str = trimmed:match("^(.+):L?(%d+)$")
    e_str = s_str
  end
  if not path_part or not s_str then
    return nil
  end
  local s = tonumber(s_str)
  local e = tonumber(e_str or s_str)
  if not s or not e or s < 1 or e < s then
    return nil
  end
  local norm_path = normalize_rel_path(path_part, ws_root)
  if not norm_path then
    return nil
  end
  return {
    file = norm_path,
    start_line = math.floor(s),
    end_line = math.floor(e),
  }
end

local function get_cached_blob(cache, root, ref, rel_path)
  local key = tostring(ref or "") .. "\0" .. tostring(rel_path or "")
  local cached = cache[key]
  if cached ~= nil then
    return cached
  end
  local inspected = review_refs.inspect_blob(root, ref, rel_path)
  cache[key] = inspected
  return inspected
end

local function is_positive_int(n)
  return type(n) == "number" and n >= 1 and math.floor(n) == n and n ~= math.huge
end

local function resolve_frozen_endpoints(rev_run)
  local extracted = review_refs.extract_frozen_endpoints(rev_run)
  if not extracted then
    return nil
  end
  local baseline_ref = type(rev_run) == "table"
      and type(rev_run.baseline) == "table"
      and trim_non_empty(rev_run.baseline.ref)
    or extracted.target_sha
  return {
    base_sha = extracted.base_sha,
    head_sha = extracted.head_sha,
    snapshot_sha = extracted.snapshot_sha,
    target_sha = extracted.target_sha,
    baseline_ref = baseline_ref,
  }
end

local function collect_background_records(ws, sub_run, add_record)
  local ws_ids = {}
  if ws and ws.id then
    ws_ids[ws.id] = true
  end
  if sub_run and trim_non_empty(sub_run.execution_workspace_id) then
    ws_ids[sub_run.execution_workspace_id] = true
  end
  for target_ws_id in pairs(ws_ids) do
    for _, task in ipairs(background.list(target_ws_id)) do
      local tid = task.task_id or task.id
      local cmd = type(task.command) == "table" and table.concat(task.command, " ") or task.command
      local out_res = tid and background.output(tid) or nil
      add_record(
        tid,
        cmd or task.command_label or task.label or task.reason,
        out_res and out_res.text or "",
        task.exit_code
      )
    end
  end
end

local function collect_thread_records(rev_run, sub_run, add_record)
  local thread_ids = {}
  if sub_run and trim_non_empty(sub_run.child_thread_id) then
    table.insert(thread_ids, sub_run.child_thread_id)
  end
  if trim_non_empty(rev_run.thread_id) then
    table.insert(thread_ids, rev_run.thread_id)
  end
  local visited_threads = {}
  for _, tid in ipairs(thread_ids) do
    if not visited_threads[tid] then
      visited_threads[tid] = true
      local th = thread.get(tid)
      if th and type(th.messages) == "table" then
        local calls_by_id = {}
        for _, msg in ipairs(th.messages) do
          if type(msg) == "table" then
            if msg.role == "bashExecution" then
              add_record(msg.entry_id, msg.command, msg.output or msg.text, msg.exit_code)
            elseif msg.role == "assistant" and type(msg.tool_calls) == "table" then
              for _, tc in ipairs(msg.tool_calls) do
                if type(tc) == "table" and trim_non_empty(tc.id) then
                  local args = type(tc.arguments) == "table" and tc.arguments or {}
                  calls_by_id[tc.id] = {
                    name = trim_non_empty(tc.name),
                    command = trim_non_empty(args.command or args.cmd),
                  }
                end
              end
            elseif msg.role == "toolResult" then
              local call = trim_non_empty(msg.tool_call_id) and calls_by_id[msg.tool_call_id] or nil
              local cmd = (call and call.command) or trim_non_empty(msg.tool_name)
              add_record(msg.tool_call_id, cmd, msg.text, msg.is_error and 1 or 0)
            end
          end
        end
      end
    end
  end
end

local function collect_command_records(ws, rev_run, opts)
  local records = {}
  local seen = {}

  local function add_record(id, command, output, exit_code)
    local norm_cmd = trim_non_empty(command)
    local norm_id = trim_non_empty(id)
    local norm_out = type(output) == "string" and normalize_newlines(output) or ""
    if not norm_cmd and not norm_id then
      return
    end
    local key =
      string.format("%s\0%s\0%s", tostring(norm_id or ""), tostring(norm_cmd or ""), norm_out)
    if seen[key] then
      return
    end
    seen[key] = true
    table.insert(records, {
      id = norm_id,
      command = norm_cmd,
      output = norm_out,
      exit_code = tonumber(exit_code),
    })
  end

  local function add_list(list)
    if type(list) ~= "table" then
      return
    end
    for _, item in ipairs(list) do
      if type(item) == "table" then
        add_record(
          item.id or item.task_id or item.call_id,
          item.command or item.cmd or item.ref,
          item.output or item.text or item.stdout,
          item.exit_code
        )
      end
    end
  end

  add_list(opts and opts.command_outputs)
  add_list(rev_run.command_outputs)

  local sub_run = trim_non_empty(rev_run.run_id) and subagents.get(rev_run.run_id) or nil
  collect_background_records(ws, sub_run, add_record)
  collect_thread_records(rev_run, sub_run, add_record)
  return records
end

local function ref_matches_command(ref, rec)
  local norm_ref = normalize_ws(ref)
  if norm_ref == "" then
    return false
  end
  if rec.id then
    if norm_ref == rec.id then
      return true
    end
    if vim.startswith(norm_ref, rec.id .. ":") or vim.startswith(norm_ref, rec.id .. " ") then
      return true
    end
  end
  if rec.command then
    local norm_cmd = normalize_ws(rec.command)
    if norm_ref == norm_cmd then
      return true
    end
    if
      vim.startswith(norm_ref, norm_cmd .. " ")
      or vim.startswith(norm_ref, norm_cmd .. ":")
      or vim.startswith(norm_ref, norm_cmd .. "(")
      or vim.startswith(norm_ref, norm_cmd .. "[")
    then
      return true
    end
    if
      vim.startswith(norm_cmd, norm_ref .. " ")
      and #norm_ref >= 4
      and norm_ref:find("%s") ~= nil
    then
      return true
    end
  end
  return false
end

local function output_contains_evidence(actual_output, expected_text)
  local norm_expected = normalize_newlines(trim_non_empty(expected_text) or "")
  if norm_expected == "" then
    return trim_non_empty(actual_output) ~= nil
  end
  local norm_actual = normalize_newlines(actual_output or "")
  if norm_actual == "" then
    return false
  end
  if norm_actual:find(norm_expected, 1, true) ~= nil then
    return true
  end
  if normalize_ws(norm_actual):find(normalize_ws(norm_expected), 1, true) ~= nil then
    return true
  end
  local exp_lines = {}
  for _, line in ipairs(vim.split(norm_expected, "\n", { plain = true })) do
    local t = vim.trim(line)
    if t ~= "" then
      table.insert(exp_lines, t)
    end
  end
  if #exp_lines == 0 then
    return false
  end
  for _, line in ipairs(exp_lines) do
    if norm_actual:find(line, 1, true) == nil then
      return false
    end
  end
  return true
end

local function extract_explicit_revision(candidate, ev)
  local direct = trim_non_empty(ev.revision) or trim_non_empty(candidate.requirement_revision)
  if direct then
    return direct
  end
  local ref = trim_non_empty(ev.ref) or ""
  local at_rev = ref:match("@([%w%._%-]+)")
  if at_rev then
    return at_rev
  end
  local paren_rev = ref:match("%(rev:([%w%._%-]+)%)")
  if paren_rev then
    return paren_rev
  end
  return nil
end

local function load_requirement_doc(ws, rev_run, endpoints, blob_cache, opts)
  local req = type(rev_run.requirement) == "table" and rev_run.requirement or nil
  if not req or not trim_non_empty(req.ref) then
    return { err = "missing_requirement_source" }
  end

  local version = trim_non_empty(req.revision)
  local doc_text = trim_non_empty(opts and opts.requirement_text)
    or trim_non_empty(rev_run.requirement_text)

  local req_path = trim_non_empty(req.path)
  if req_path then
    local norm_path = normalize_rel_path(req_path, ws.root) or (req_path:gsub("\\", "/"))
    local frozen_blob = endpoints.target_sha
        and get_cached_blob(blob_cache, ws.root, endpoints.target_sha, norm_path)
      or nil
    if frozen_blob and frozen_blob.exists and not frozen_blob.binary then
      if not version then
        version = frozen_blob.oid or endpoints.target_sha
      end
      if not doc_text then
        doc_text = table.concat(frozen_blob.lines, "\n")
      end
    else
      local base_blob = endpoints.base_sha
          and get_cached_blob(blob_cache, ws.root, endpoints.base_sha, norm_path)
        or nil
      if base_blob and base_blob.exists and not base_blob.binary then
        if not version then
          version = base_blob.oid or endpoints.base_sha
        end
        if not doc_text then
          doc_text = table.concat(base_blob.lines, "\n")
        end
      elseif vim.startswith(norm_path, ".pide/") then
        local disk = workspace.read_file(ws.root .. "/" .. norm_path)
        if trim_non_empty(disk) then
          if not doc_text then
            doc_text = disk
          end
        end
      end
    end
  end

  if not version then
    return { err = "unversioned_requirement" }
  end

  if not doc_text then
    return { err = "unreadable_requirement_source" }
  end

  return {
    req = req,
    version = version,
    text = doc_text,
  }
end

local function strip_revision_tags(ref)
  local s = tostring(ref or "")
  s = s:gsub("@[%w%._%-]+", "")
  s = s:gsub("%(rev:[%w%._%-]+%)", "")
  return vim.trim(s)
end

local function extract_clause_locator(ref, req_ref)
  local cleaned = strip_revision_tags(ref)
  local norm_req = trim_non_empty(req_ref)
  if not norm_req then
    return cleaned
  end
  local lower_cleaned = cleaned:lower()
  local lower_req = norm_req:lower()

  for _, prefix in ipairs({
    "issue " .. lower_req,
    "plan " .. lower_req,
    "spec " .. lower_req,
    lower_req,
  }) do
    if vim.startswith(lower_cleaned, prefix) then
      local rest = cleaned:sub(#prefix + 1)
      rest = rest:gsub("^[%s:%-|/]+", "")
      return vim.trim(rest)
    end
  end
  return cleaned
end

local function verify_spec_clause(candidate, ev, req_doc)
  if req_doc.err then
    return false, req_doc.err, "requirement source cannot be verified: " .. req_doc.err
  end

  local explicit_rev = extract_explicit_revision(candidate, ev)
  if explicit_rev and explicit_rev ~= req_doc.version then
    return false,
      "stale_requirement_version",
      string.format(
        "evidence cites requirement version %q, expected %q",
        explicit_rev,
        req_doc.version
      )
  end

  local req_ref = req_doc.req.ref
  local expected_issue = req_ref:match("^#(%d+)$")
  if expected_issue then
    for cited in ev.ref:gmatch("#(%d+)") do
      if cited ~= expected_issue then
        -- Allow `#<n>` that immediately follows a clause token like `AC #2` or `Clause #3`.
        local preceded_by_clause = ev.ref:lower():match("[a-z]%s+#" .. cited .. "%f[%W]") ~= nil
        if not preceded_by_clause then
          return false,
            "spec_clause_mismatch",
            string.format("evidence cites #%s instead of requirement %s", cited, req_ref)
        end
      end
    end
  end

  local locator = extract_clause_locator(ev.ref, req_ref)
  local ev_text = trim_non_empty(ev.text)

  local norm_doc = normalize_ws(req_doc.text):lower()
  if norm_doc == "" then
    return false, "unreadable_requirement_source", "requirement document is empty"
  end

  if ev_text then
    for _, line in ipairs(vim.split(normalize_newlines(ev_text), "\n", { plain = true })) do
      local norm_line = normalize_ws(line):lower()
      if norm_line ~= "" and norm_doc:find(norm_line, 1, true) == nil then
        return false, "spec_clause_mismatch", "evidence text not found in requirement document"
      end
    end
  end

  if locator ~= "" then
    if norm_doc:find(normalize_ws(locator):lower(), 1, true) == nil then
      return false,
        "spec_clause_not_found",
        string.format("clause %q not found in requirement %s", locator, req_ref)
    end
  elseif not ev_text then
    return false, "spec_clause_not_found", "spec_clause requires a concrete clause locator or text"
  end

  return true, nil, nil
end

local function fail(reason, detail, raw)
  return {
    ok = false,
    reason = reason,
    detail = detail,
    raw = raw,
  }
end

local function verify_blob_range(
  ws_root,
  blob_cache,
  side,
  side_ref,
  other_ref,
  file,
  start_line,
  end_line,
  label
)
  local blob = get_cached_blob(blob_cache, ws_root, side_ref, file)
  if blob.missing_object then
    return nil, "stale_snapshot", "frozen blob object is unreadable for " .. file
  end
  if not blob.exists then
    local other_blob = get_cached_blob(blob_cache, ws_root, other_ref, file)
    if other_blob.exists then
      return nil,
        "wrong_side",
        string.format(
          "%s does not exist on %s side (exists on %s side)",
          file,
          side,
          side == "base" and "modified" or "base"
        )
    end
    return nil,
      "file_not_in_snapshot",
      string.format("%s does not exist in frozen review snapshot", file)
  end
  if blob.binary then
    return nil, "binary_file_unverifiable", file .. " is binary in frozen snapshot"
  end

  local line_count = #blob.lines
  if start_line > line_count or end_line > line_count then
    return nil,
      "line_out_of_bounds",
      string.format(
        "%s exceeds %d lines in frozen %s (%s)",
        label or string.format("range %d-%d", start_line, end_line),
        line_count,
        file,
        side
      )
  end
  return blob, nil, nil
end

local function verify_file_line_evidence(ws, blob_cache, side, side_ref, other_ref, ev)
  local parsed_ref = parse_file_line_ref(ev.ref, ws.root)
  if not parsed_ref then
    return false, "unverified_file_line_evidence", "invalid file_line ref: " .. tostring(ev.ref)
  end
  local ev_blob, reason, detail = verify_blob_range(
    ws.root,
    blob_cache,
    side,
    side_ref,
    other_ref,
    parsed_ref.file,
    parsed_ref.start_line,
    parsed_ref.end_line,
    "evidence ref " .. tostring(ev.ref)
  )
  if not ev_blob then
    return false, reason, detail
  end
  if trim_non_empty(ev.text) then
    if
      not quote_matches_lines(ev_blob.lines, parsed_ref.start_line, parsed_ref.end_line, ev.text)
    then
      local other_ev_blob = get_cached_blob(blob_cache, ws.root, other_ref, parsed_ref.file)
      if
        other_ev_blob.exists
        and not other_ev_blob.binary
        and parsed_ref.end_line <= #other_ev_blob.lines
        and quote_matches_lines(
          other_ev_blob.lines,
          parsed_ref.start_line,
          parsed_ref.end_line,
          ev.text
        )
      then
        return false,
          "wrong_side",
          string.format(
            "evidence quote matches %s side, not declared %s side",
            side == "base" and "modified" or "base",
            side
          )
      end
      return false,
        "evidence_quote_mismatch",
        string.format("evidence quote does not match frozen %s (%s)", ev.ref, side)
    end
  end
  return true, nil, nil
end

local function verify_command_output_evidence(ws, rev_run, ev, opts)
  local records = opts.observable_commands or collect_command_records(ws, rev_run, opts)
  local matched_cmd = false
  local matched_output = false
  for _, rec in ipairs(records) do
    if ref_matches_command(ev.ref, rec) then
      matched_cmd = true
      if output_contains_evidence(rec.output, ev.text) then
        matched_output = true
        break
      end
    end
  end
  if not matched_cmd then
    return false,
      "unverified_command_output",
      "no observable command output matches ref: " .. tostring(ev.ref)
  end
  if not matched_output then
    return false,
      "fabricated_command_output",
      "command output text does not match recorded run output for: " .. tostring(ev.ref)
  end
  return true, nil, nil
end

---@class PideEvidenceVerifyResult
---@field ok boolean
---@field finding? table
---@field location? table
---@field reason? string
---@field detail? string
---@field raw? any

---@param ws table
---@param rev_run PideReviewRun
---@param candidate table
---@param opts? table
---@return PideEvidenceVerifyResult
function M.verify_finding(ws, rev_run, candidate, opts)
  opts = opts or {}
  if type(ws) ~= "table" or type(ws.root) ~= "string" then
    return fail("invalid_workspace", "workspace root is required", candidate)
  end
  if type(rev_run) ~= "table" then
    return fail("invalid_review_run", "review run is required", candidate)
  end
  if type(candidate) ~= "table" then
    return fail("invalid_finding_entry", "candidate finding must be a table", candidate)
  end

  local blob_cache = opts.blob_cache or {}
  local endpoints = resolve_frozen_endpoints(rev_run)
  if not endpoints or not endpoints.base_sha or not endpoints.target_sha then
    return fail("stale_snapshot", "review run has no frozen base/target endpoints", candidate)
  end

  local expected_snap = trim_non_empty(opts.expected_snapshot_sha)
  if expected_snap and expected_snap ~= endpoints.target_sha then
    return fail(
      "stale_snapshot",
      string.format("expected snapshot %s, review run has %s", expected_snap, endpoints.target_sha),
      candidate
    )
  end

  local cand_rev = trim_non_empty(candidate.revision)
  if cand_rev and cand_rev ~= endpoints.target_sha and cand_rev ~= endpoints.baseline_ref then
    return fail(
      "stale_snapshot",
      string.format(
        "finding revision %s does not match frozen baseline %s",
        cand_rev,
        endpoints.target_sha
      ),
      candidate
    )
  end
  local cand_head = trim_non_empty(candidate.head_ref)
  if cand_head and cand_head ~= endpoints.target_sha then
    return fail(
      "stale_snapshot",
      string.format(
        "finding head_ref %s does not match frozen target %s",
        cand_head,
        endpoints.target_sha
      ),
      candidate
    )
  end
  local cand_base = trim_non_empty(candidate.base_ref)
  if cand_base and cand_base ~= endpoints.base_sha then
    return fail(
      "stale_snapshot",
      string.format(
        "finding base_ref %s does not match frozen base %s",
        cand_base,
        endpoints.base_sha
      ),
      candidate
    )
  end

  local side = candidate.side == nil and "modified" or candidate.side
  if not run_store.VALID_SIDES[side] then
    return fail(
      "invalid_side",
      string.format("finding side must be base or modified, got %q", tostring(side)),
      candidate
    )
  end

  local side_ref = side == "base" and endpoints.base_sha or endpoints.target_sha
  local other_ref = side == "base" and endpoints.target_sha or endpoints.base_sha

  if not review_refs.is_readable_ref(ws.root, side_ref) then
    return fail(
      "stale_snapshot",
      "frozen git object is missing or unreadable: " .. tostring(side_ref),
      candidate
    )
  end

  local file = normalize_rel_path(candidate.file, ws.root)
  if not file then
    return fail("invalid_file", "finding file must be a relative workspace path", candidate)
  end

  local range = candidate.range
  if
    type(range) ~= "table"
    or not is_positive_int(range.start_line)
    or not is_positive_int(range.end_line)
    or range.end_line < range.start_line
  then
    return fail("invalid_range", "finding range must be positive integers", candidate)
  end

  local anchor_blob, anchor_reason, anchor_detail = verify_blob_range(
    ws.root,
    blob_cache,
    side,
    side_ref,
    other_ref,
    file,
    range.start_line,
    range.end_line
  )
  if not anchor_blob then
    return fail(anchor_reason, anchor_detail, candidate)
  end

  local ev = candidate.evidence
  if type(ev) ~= "table" or not run_store.VALID_EVIDENCE_KINDS[ev.kind] then
    return fail("invalid_evidence", "finding evidence is required", candidate)
  end

  local ok_ev, ev_reason, ev_detail = true, nil, nil
  if ev.kind == "file_line" then
    ok_ev, ev_reason, ev_detail =
      verify_file_line_evidence(ws, blob_cache, side, side_ref, other_ref, ev)
  elseif ev.kind == "command_output" then
    ok_ev, ev_reason, ev_detail = verify_command_output_evidence(ws, rev_run, ev, opts)
  elseif ev.kind == "spec_clause" then
    local req_doc = opts.requirement_doc
      or load_requirement_doc(ws, rev_run, endpoints, blob_cache, opts)
    ok_ev, ev_reason, ev_detail = verify_spec_clause(candidate, ev, req_doc)
  end
  if not ok_ev then
    return fail(ev_reason, ev_detail, candidate)
  end

  local anchor_slice = slice_lines(anchor_blob.lines, range.start_line, range.end_line)
  local verified_location = {
    file = file,
    side = side,
    range = { start_line = range.start_line, end_line = range.end_line },
    base_ref = endpoints.base_sha,
    head_ref = endpoints.target_sha,
    target_ref = side == "modified" and endpoints.target_sha or nil,
    revision = endpoints.baseline_ref or endpoints.target_sha,
    quote = anchor_slice and table.concat(anchor_slice, "\n") or "",
  }

  local verified_finding = vim.deepcopy(candidate)
  verified_finding.file = verified_location.file
  verified_finding.side = verified_location.side
  verified_finding.range = vim.deepcopy(verified_location.range)
  verified_finding.base_ref = verified_location.base_ref
  verified_finding.head_ref = verified_location.head_ref
  verified_finding.target_ref = verified_location.target_ref
  verified_finding.revision = verified_location.revision

  return {
    ok = true,
    finding = verified_finding,
    location = verified_location,
  }
end

---@class PideEvidenceBatchResult
---@field verified { finding: table, location: table }[]
---@field rejected { reason: string, detail?: string, raw: any }[]

---@param ws table
---@param rev_run PideReviewRun
---@param candidates table[]
---@param opts? table
---@return PideEvidenceBatchResult
function M.verify_findings(ws, rev_run, candidates, opts)
  opts = opts or {}
  local blob_cache = opts.blob_cache or {}
  local endpoints = resolve_frozen_endpoints(rev_run)
  local shared_opts = vim.tbl_extend("force", {}, opts, {
    blob_cache = blob_cache,
    observable_commands = opts.observable_commands or collect_command_records(ws, rev_run, opts),
    requirement_doc = opts.requirement_doc or (endpoints and type(rev_run) == "table" and type(
      rev_run.requirement
    ) == "table" and load_requirement_doc(ws, rev_run, endpoints, blob_cache, opts) or nil),
  })

  local verified = {}
  local rejected = {}
  for _, candidate in ipairs(candidates or {}) do
    local res = M.verify_finding(ws, rev_run, candidate, shared_opts)
    if res.ok then
      table.insert(verified, { finding = res.finding, location = res.location })
    else
      table.insert(rejected, {
        reason = res.reason or "unverified_evidence",
        detail = res.detail,
        raw = res.raw,
      })
    end
  end
  return { verified = verified, rejected = rejected }
end

return M
