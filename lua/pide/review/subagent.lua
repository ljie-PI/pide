--- Review finding subagent adapter, unified creation routing, and dispatch traceability UI.
local comments = require("pide.comments")
local review_run = require("pide.review.run")
local run_store = require("pide.review.run_store")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local function format_line_range(range)
  if type(range) ~= "table" then
    return "1"
  end
  local s = tonumber(range.start_line) or 1
  local e = tonumber(range.end_line) or s
  if e > s then
    return string.format("%d-%d", s, e)
  end
  return tostring(s)
end

local function build_finding_instructions(run, finding, line_label, extra_instructions)
  local scope = run.scope or {}
  local base_label = finding.base_ref or scope.base_ref or "-"
  local head_label = finding.head_ref or scope.head_ref or scope.head_snapshot or "worktree"
  local lines = {
    string.format("Review Run: %s", run.review_run_id),
    string.format(
      "Finding: %s [%s]%s",
      finding.finding_id,
      finding.severity,
      finding.comment_id and (" (Comment " .. finding.comment_id .. ")") or ""
    ),
    string.format("Location: %s:%s (side=%s)", finding.file, line_label, finding.side),
    string.format(
      "Scope: %s (base=%s, head=%s)",
      scope.kind or "uncommitted",
      base_label,
      head_label
    ),
    string.format("Summary: %s", finding.summary),
  }

  if type(finding.evidence) == "table" then
    table.insert(
      lines,
      string.format("Evidence: [%s] %s", finding.evidence.kind, finding.evidence.ref)
    )
    if util.non_empty(finding.evidence.text) then
      table.insert(lines, "Evidence Excerpt:\n" .. finding.evidence.text)
    end
  end

  if type(run.requirement) == "table" then
    local req = run.requirement
    local req_line = string.format("Requirement: [%s] %s", req.kind, req.ref)
    if util.non_empty(req.path) then
      req_line = req_line .. " (" .. req.path .. ")"
    end
    table.insert(lines, req_line)
  end

  table.insert(lines, "Target Files: " .. finding.file)
  table.insert(
    lines,
    string.format(
      "Focus changes on %s to resolve this review finding and avoid unrelated edits.",
      finding.file
    )
  )

  local extra = util.non_empty(extra_instructions)
  if extra then
    table.insert(lines, extra)
  end
  return table.concat(lines, "\n")
end

local function build_finding_attachments(run, finding, line_label, extra_attachments)
  local scope = run.scope or {}
  local revision = finding.revision
    or finding.head_ref
    or (run.baseline and run.baseline.ref)
    or nil
  local evidence_note = type(finding.evidence) == "table"
      and string.format("%s:%s", finding.evidence.kind, finding.evidence.ref)
    or "none"

  local attachments = {
    {
      kind = "artifact",
      id = finding.finding_id,
      path = finding.file,
      revision = revision,
      note = string.format(
        "review_run_id=%s | finding_id=%s | side=%s | lines=%s"
          .. " | severity=%s | scope=%s | evidence=%s",
        run.review_run_id,
        finding.finding_id,
        finding.side,
        line_label,
        finding.severity,
        scope.kind or "uncommitted",
        evidence_note
      ),
    },
  }

  if util.non_empty(finding.comment_id) then
    table.insert(attachments, {
      kind = "comment",
      id = finding.comment_id,
      path = finding.file,
      revision = revision,
      note = string.format(
        "review_run_id=%s | finding_id=%s",
        run.review_run_id,
        finding.finding_id
      ),
    })
  end

  if type(run.requirement) == "table" and util.non_empty(run.requirement.path) then
    table.insert(attachments, {
      kind = run.requirement.kind == "plan" and "plan" or "artifact",
      id = run.requirement.ref,
      path = run.requirement.path,
      revision = run.requirement.revision,
      note = "review requirement (" .. run.requirement.kind .. ")",
    })
  end

  if type(extra_attachments) == "table" then
    for _, item in ipairs(extra_attachments) do
      table.insert(attachments, vim.deepcopy(item))
    end
  end
  return attachments
end

---@param finding PideFinding|nil
---@return string|nil
function M.format_dispatch_badge(finding)
  if type(finding) ~= "table" then
    return nil
  end
  local runs = type(finding.dispatched_runs) == "table" and finding.dispatched_runs or {}
  local latest = runs[#runs]
  local run_id = (latest and util.non_empty(latest.run_id))
    or util.non_empty(finding.dispatched_run_id)
  if not run_id then
    return nil
  end
  local thread_id = (latest and util.non_empty(latest.thread_id))
    or util.non_empty(finding.dispatched_thread_id)
  local badge = thread_id and string.format("th:%s · run:%s", thread_id, run_id)
    or ("run:" .. run_id)
  if #runs > 1 then
    badge = badge .. string.format(" (+%d)", #runs - 1)
  end
  return badge
end

---@param comment PideComment|nil
---@return string|nil
function M.format_comment_dispatch_badge(comment)
  if type(comment) ~= "table" or not util.non_empty(comment.id) then
    return nil
  end
  local finding =
    review_run.find_finding_by_comment_id(comment.id, comment.workspace_id, comment.review_run_id)
  return M.format_dispatch_badge(finding)
end

---@param ws_id string|nil
---@param review_run_id string
---@param finding_id string
---@param opts? table
---@return table|nil, string|nil
function M.build_finding_subagent_opts(ws_id, review_run_id, finding_id, opts)
  opts = opts or {}
  local run, st, found_ws_id = run_store.find_run_location(review_run_id, ws_id)
  if not run or not st then
    return nil, "unknown review run: " .. tostring(review_run_id)
  end

  local finding = st.findings[finding_id]
  if not finding or finding.review_run_id ~= run.review_run_id then
    return nil, "unknown finding: " .. tostring(finding_id)
  end

  local ws = workspace.get(found_ws_id)
  if not ws then
    return nil, "unknown workspace: " .. tostring(found_ws_id)
  end

  local line_label = format_line_range(finding.range)
  local parent_thread_id = util.non_empty(opts.parent_thread_id) or util.non_empty(run.thread_id)
  local default_goal = string.format(
    "Fix review finding [%s] %s:%s: %s",
    finding.severity,
    finding.file,
    line_label,
    finding.summary
  )
  local default_completion = string.format(
    "Resolve finding %s (%s) at %s:%s and verify the fix with evidence.",
    finding.finding_id,
    finding.severity,
    finding.file,
    line_label
  )

  local workspace_spec = opts.workspace
  if workspace_spec == nil then
    workspace_spec = {
      mode = "worktree",
      base_ref = run.scope and run.scope.head_ref or nil,
    }
  end

  local pkg, pkg_err = ui.build_task_package({
    goal = util.non_empty(opts.goal) or default_goal,
    completion = util.non_empty(opts.completion) or default_completion,
    role = opts.role or "worker",
    instructions = build_finding_instructions(run, finding, line_label, opts.instructions),
    context_mode = opts.context_mode or "fresh",
    fork_entry_id = opts.fork_entry_id,
    source_thread_id = parent_thread_id,
    comment_ids = util.non_empty(finding.comment_id) and { finding.comment_id } or {},
    comment_block = opts.comment_block,
    attachments = build_finding_attachments(run, finding, line_label, opts.attachments),
    workspace = workspace_spec,
    tools = opts.tools,
    skills = opts.skills,
    model = opts.model,
    thinking = opts.thinking,
    foreground = opts.foreground == true,
    dedupe_key = opts.dedupe_key,
  })
  if not pkg then
    return nil, pkg_err
  end

  local target_ws_id = ws.id
  local target_run_id = run.review_run_id
  local target_finding_id = finding.finding_id
  local user_on_spawn = type(opts.on_spawn) == "function" and opts.on_spawn or nil
  local silent = opts.silent == true

  local create_opts = {
    task = pkg,
    parent_thread_id = parent_thread_id,
    source_workspace_id = target_ws_id,
    execution_workspace_id = opts.execution_workspace_id,
    title = util.non_empty(opts.title)
      or string.format("Fix %s (%s)", finding.finding_id, finding.file),
    spawn_opts = opts.spawn_opts,
    on_cancel = opts.on_cancel,
    files = { finding.file },
    source = {
      kind = "review_finding",
      ws_id = target_ws_id,
      review_run_id = target_run_id,
      finding_id = target_finding_id,
      comment_id = finding.comment_id,
      file = finding.file,
      side = finding.side,
      range = vim.deepcopy(finding.range),
      base_ref = finding.base_ref,
      target_ref = finding.target_ref,
      head_ref = finding.head_ref,
      revision = finding.revision,
      severity = finding.severity,
      scope = vim.deepcopy(run.scope),
    },
    on_spawn = function(result)
      local spawned_run = type(result) == "table" and result.run or nil
      local spawned_thread = type(result) == "table" and result.thread or nil
      local spawned_pkg = type(result) == "table" and result.task_package or nil
      local run_id = spawned_run and util.non_empty(spawned_run.run_id) or nil
      if run_id then
        local updated, rec_err =
          review_run.record_finding_dispatch(target_ws_id, target_run_id, target_finding_id, {
            run_id = run_id,
            thread_id = spawned_thread and util.non_empty(spawned_thread.id) or nil,
            role = (spawned_pkg and util.non_empty(spawned_pkg.role))
              or (spawned_run and util.non_empty(spawned_run.role))
              or "worker",
            created_at = os.time(),
            execution_origin = workspace.origin_of(spawned_thread and spawned_thread.ws_id or nil),
          })
        if type(result) == "table" then
          result.finding = updated
          result.dispatch_err = rec_err
        end
        if updated then
          comments.refresh_dock()
        elseif rec_err and not silent then
          util.notify(
            "Failed to record finding dispatch: " .. tostring(rec_err),
            vim.log.levels.WARN
          )
        end
      end
      if user_on_spawn then
        user_on_spawn(result)
      end
    end,
  }

  return create_opts, nil
end

---@param ws_id string|nil
---@param review_run_id string
---@param finding_id string
---@param opts? table
---@return table|nil, string|nil
function M.dispatch_finding_subagent(ws_id, review_run_id, finding_id, opts)
  opts = opts or {}
  local function fail(err)
    if not opts.silent then
      util.notify("Dispatch finding subagent failed: " .. tostring(err), vim.log.levels.WARN)
    end
    return nil, err
  end

  local run, _, found_ws_id = run_store.find_run_location(review_run_id, ws_id)
  if not run then
    return fail("unknown review run: " .. tostring(review_run_id))
  end

  local ws = workspace.get(found_ws_id)
  if not ws then
    return fail("unknown workspace: " .. tostring(found_ws_id))
  end

  if workspace.is_read_only(ws) then
    return fail("workspace is read-only")
  end

  local create_opts, build_err =
    M.build_finding_subagent_opts(ws.id, review_run_id, finding_id, opts)
  if not create_opts then
    return fail(build_err)
  end

  return ui.open_subagent_create(create_opts)
end

---@param comment PideComment
---@param opts? table
---@return table|nil, string|nil
function M.dispatch_comment_finding_subagent(comment, opts)
  if type(comment) ~= "table" or not util.non_empty(comment.id) then
    return nil, nil
  end
  local finding, _, found_ws_id =
    review_run.find_finding_by_comment_id(comment.id, comment.workspace_id, comment.review_run_id)
  if not finding then
    return nil, nil
  end
  return M.dispatch_finding_subagent(found_ws_id, finding.review_run_id, finding.finding_id, opts)
end

---@param opts? { ws_id?: string, review_run_id?: string, file?: string, silent?: boolean }
---@return table|nil, string|nil
function M.open_findings_picker(opts)
  opts = opts or {}
  local ws, ws_err = run_store.resolve_workspace(opts.ws_id)
  if not ws then
    if not opts.silent then
      util.notify("Review findings: " .. tostring(ws_err), vim.log.levels.WARN)
    end
    return nil, ws_err
  end

  local all_findings = review_run.list_findings({
    ws_id = ws.id,
    review_run_id = opts.review_run_id,
  })
  local filtered = {}
  local filter_file = util.non_empty(opts.file)
  for _, f in ipairs(all_findings) do
    if not filter_file or f.file == filter_file then
      table.insert(filtered, f)
    end
  end

  if #filtered == 0 then
    local err = "no review findings"
    if not opts.silent then
      util.notify("No review findings in workspace " .. ws.name, vim.log.levels.INFO)
    end
    return nil, err
  end

  local items = {}
  for _, f in ipairs(filtered) do
    local badge = M.format_dispatch_badge(f)
    local badge_suffix = badge and ("  [" .. badge .. "]") or ""
    local summary = util.truncate_display_width(f.summary or "", 36)
    table.insert(items, {
      review_run_id = f.review_run_id,
      finding_id = f.finding_id,
      label = string.format(
        "[%s] %s:%s · %s%s",
        f.severity,
        f.file,
        format_line_range(f.range),
        summary,
        badge_suffix
      ),
    })
  end

  return ui.floats.open_picker({
    title = "Review Findings · Dispatch Subagent",
    footer = "j/k move · Enter dispatch fix subagent · Esc close",
    items = items,
    on_select = function(item)
      M.dispatch_finding_subagent(ws.id, item.review_run_id, item.finding_id, opts)
    end,
  }),
    nil
end

---@param ws_id string|nil
---@param file string|nil
---@param line integer|nil
---@param opts? table
---@return table|nil, string|nil
function M.open_for_review_buffer(ws_id, file, line, opts)
  opts = opts or {}
  local ws, ws_err = run_store.resolve_workspace(ws_id)
  if not ws then
    if not opts.silent then
      util.notify("Review findings: " .. tostring(ws_err), vim.log.levels.WARN)
    end
    return nil, ws_err
  end

  local findings = review_run.list_findings({ ws_id = ws.id })
  if util.non_empty(file) and type(line) == "number" then
    local matching = {}
    for _, f in ipairs(findings) do
      if f.file == file and f.range and line >= f.range.start_line and line <= f.range.end_line then
        table.insert(matching, f)
      end
    end
    if #matching == 1 then
      return M.dispatch_finding_subagent(
        ws.id,
        matching[1].review_run_id,
        matching[1].finding_id,
        opts
      )
    end
  end

  return M.open_findings_picker(vim.tbl_extend("force", {}, opts, { ws_id = ws.id }))
end

return M
