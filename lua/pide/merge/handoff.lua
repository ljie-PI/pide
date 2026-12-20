--- Context handoff to Managed worktrees and fail-closed side-workspace authorization.
local comments = require("pide.comments")
local merge_core = require("pide.merge.core")
local thread = require("pide.thread")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

M.HANDOFF_ARTIFACT_PATH = "handoff.json"
M.SIDE_WORKSPACE_DENIED = "side_workspace_denied"

local MAX_RECENT_MESSAGES = 6
local MAX_SNIPPET_LEN = 180
local side_workspace_unsub = nil

local CONFLICT_HEADINGS = {
  "unresolved conflict",
  "conflict",
  "未解决冲突",
  "冲突",
}

local ASSUMPTION_HEADINGS = {
  "assumption",
  "假设",
}

local CRITERIA_HEADINGS = {
  "acceptance criteria",
  "completion criteria",
  "done criteria",
  "completion & acceptance",
  "完成条件",
  "验收标准",
  "验收条件",
}

local CONFLICT_PREFIXES = {
  "unresolved conflict:",
  "conflict:",
  "未解决冲突:",
  "未解决冲突：",
  "冲突:",
  "冲突：",
}

local ASSUMPTION_PREFIXES = {
  "assumption:",
  "假设:",
  "假设：",
}

local CRITERIA_PREFIXES = {
  "acceptance criteria:",
  "acceptance:",
  "completion criteria:",
  "completion:",
  "done criteria:",
  "done when:",
  "完成条件:",
  "完成条件：",
  "验收标准:",
  "验收标准：",
}

local function compact_text(text, max_len)
  local clean = vim.trim((tostring(text or "")):gsub("%s+", " "))
  if clean == "" then
    return ""
  end
  local limit = max_len or MAX_SNIPPET_LEN
  if #clean > limit then
    return clean:sub(1, limit - 3) .. "..."
  end
  return clean
end

local function slugify(text)
  local slug = (text or ""):lower():gsub("[^a-z0-9]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  if slug == "" then
    return nil
  end
  return slug
end

local function is_placeholder_line(text)
  local lowered = vim.trim(text):lower()
  return lowered == ""
    or lowered == "(none)"
    or lowered == "none"
    or lowered == "n/a"
    or lowered == "-"
    or lowered == "无"
    or lowered == "conflicts: none detected automatically."
    or lowered == "conflicts: none detected automatically"
end

local function line_indent(line)
  local leading = line:match("^([ \t]*)") or ""
  return #(leading:gsub("\t", "  "))
end

local function is_list_line(line)
  local trimmed = vim.trim(line)
  return trimmed:match("^[-*+]%s+") ~= nil or trimmed:match("^%d+[%.%)]%s+") ~= nil
end

local function strip_list_marker(line)
  local stripped = vim.trim(line)
  stripped = stripped:gsub("^[-*+]%s+%[.%]%s+", "")
  stripped = stripped:gsub("^[-*+]%s+", "")
  stripped = stripped:gsub("^%d+[%.%)]%s+", "")
  return vim.trim(stripped)
end

local function matches_any_substring(haystack, needles)
  local lower = haystack:lower()
  for _, needle in ipairs(needles) do
    if lower:find(needle, 1, true) then
      return true
    end
  end
  return false
end

local function strip_matching_prefix(line, prefixes)
  local trimmed = vim.trim(line)
  local lower = trimmed:lower()
  for _, prefix in ipairs(prefixes) do
    if vim.startswith(lower, prefix) then
      return vim.trim(trimmed:sub(#prefix + 1))
    end
  end
  return nil
end

local function format_conflict_item(item)
  if type(item) == "string" then
    return vim.trim(item)
  end
  if type(item) ~= "table" then
    return ""
  end
  local head = util.non_empty(item.summary) or util.non_empty(item.description) or ""
  local details = {}
  if util.non_empty(item.source_a) then
    table.insert(details, "A: " .. vim.trim(item.source_a))
  end
  if util.non_empty(item.source_b) then
    table.insert(details, "B: " .. vim.trim(item.source_b))
  end
  if util.non_empty(item.evidence) then
    table.insert(details, "evidence: " .. vim.trim(item.evidence))
  end
  if head ~= "" and #details > 0 then
    return string.format("%s (%s)", vim.trim(head), table.concat(details, " | "))
  end
  if head ~= "" then
    return vim.trim(head)
  end
  return table.concat(details, " | ")
end

local function append_unique_text(out, seen, raw)
  if type(raw) ~= "string" then
    return
  end
  local clean = vim.trim(raw)
  if is_placeholder_line(clean) then
    return
  end
  if not seen[clean] then
    seen[clean] = true
    table.insert(out, clean)
  end
end

local function append_unique_conflict(out, seen, raw)
  if type(raw) == "string" then
    append_unique_text(out, seen, raw)
    return
  end
  if type(raw) ~= "table" then
    return
  end
  local normalized = {}
  local keys = { "summary", "description", "source_a", "source_b", "evidence", "status" }
  for _, key in ipairs(keys) do
    if util.non_empty(raw[key]) then
      normalized[key] = vim.trim(raw[key])
    end
  end
  local formatted = format_conflict_item(normalized)
  if is_placeholder_line(formatted) then
    return
  end
  if not seen[formatted] then
    seen[formatted] = true
    table.insert(out, normalized)
  end
end

local function collect_explicit_texts(raw, out, seen)
  if type(raw) == "string" then
    append_unique_text(out, seen, raw)
  elseif type(raw) == "table" then
    for _, item in ipairs(raw) do
      append_unique_text(out, seen, item)
    end
  end
end

local function collect_explicit_conflicts(raw, out, seen)
  if type(raw) == "string" then
    append_unique_conflict(out, seen, raw)
  elseif type(raw) == "table" then
    if raw[1] ~= nil then
      for _, item in ipairs(raw) do
        append_unique_conflict(out, seen, item)
      end
    else
      append_unique_conflict(out, seen, raw)
    end
  end
end

local function collect_source_texts(source_thread)
  local texts = {}
  if util.non_empty(source_thread.handoff_context) then
    table.insert(texts, source_thread.handoff_context)
  end
  if
    util.non_empty(source_thread.included_summary)
    and source_thread.included_summary ~= source_thread.handoff_context
  then
    table.insert(texts, source_thread.included_summary)
  end
  if util.non_empty(source_thread.composer_draft) then
    table.insert(texts, source_thread.composer_draft)
  end
  for _, msg in ipairs(source_thread.messages or {}) do
    if type(msg) == "table" and util.non_empty(msg.text) then
      table.insert(texts, msg.text)
    end
  end
  return texts
end

local function flush_pending_item(pending, out, seen, adder)
  if not pending then
    return nil
  end
  if #pending.children > 0 then
    local parts = { pending.text }
    for _, child in ipairs(pending.children) do
      table.insert(parts, child)
    end
    adder(out, seen, table.concat(parts, " | "))
  else
    adder(out, seen, pending.text)
  end
  return nil
end

local function extract_from_texts(texts, heading_needles, prefixes, out, seen, adder)
  for _, block in ipairs(texts) do
    local in_section = false
    local pending = nil
    for _, line in ipairs(vim.split(block, "\n", { plain = true })) do
      local heading = line:match("^#+%s+(.+)$")
      if heading then
        pending = flush_pending_item(pending, out, seen, adder)
        in_section = matches_any_substring(heading, heading_needles)
      elseif in_section then
        if vim.trim(line) == "" then
          pending = flush_pending_item(pending, out, seen, adder)
        else
          local indent = line_indent(line)
          local item = strip_list_marker(line)
          if pending and indent > pending.indent and is_list_line(line) then
            if not is_placeholder_line(item) then
              table.insert(pending.children, item)
            end
          else
            pending = flush_pending_item(pending, out, seen, adder)
            if not is_placeholder_line(item) then
              pending = { indent = indent, text = item, children = {} }
            end
          end
        end
      else
        local stripped = strip_list_marker(line)
        local after_prefix = strip_matching_prefix(stripped, prefixes)
        if after_prefix and not is_placeholder_line(after_prefix) then
          adder(out, seen, after_prefix)
        end
      end
    end
    flush_pending_item(pending, out, seen, adder)
  end
end

local function collect_lineage_parents(source_thread)
  local out = {}
  local seen = {}
  local function add(id)
    if util.non_empty(id) and not seen[id] then
      seen[id] = true
      table.insert(out, id)
    end
  end
  if type(source_thread.parent_ids) == "table" then
    for _, id in ipairs(source_thread.parent_ids) do
      add(id)
    end
  end
  add(source_thread.parent_id)
  return out
end

local function collect_source_refs(source_thread, source_ws)
  local refs = {}
  local seen = {}

  local function ref_key(ref)
    return string.format(
      "%s|%s",
      tostring(ref.thread_id or ""),
      tostring(ref.leaf_entry_id or ref.branch_leaf_entry_id or "")
    )
  end

  local function add(ref)
    if type(ref) ~= "table" or not util.non_empty(ref.thread_id) then
      return
    end
    local key = ref_key(ref)
    if not seen[key] then
      seen[key] = true
      table.insert(refs, vim.deepcopy(ref))
    end
  end

  add({
    thread_id = source_thread.id,
    title = source_thread.title or source_thread.id,
    workspace_id = source_thread.ws_id,
    workspace_name = source_ws.name,
    branch = source_ws.branch or "HEAD",
    origin = source_thread.origin or "new",
    leaf_entry_id = source_thread.leaf_entry_id,
    session_file = source_thread.session_file,
    message_count = #(source_thread.messages or {}),
  })

  if type(source_thread.source_refs) == "table" then
    for _, ref in ipairs(source_thread.source_refs) do
      add(ref)
    end
  end

  return refs
end

local function comment_latest_text(c)
  if util.non_empty(c.draft_follow_up) then
    return vim.trim(c.draft_follow_up)
  end
  if type(c.messages) == "table" and #c.messages > 0 then
    return vim.trim(tostring(c.messages[#c.messages].text or ""))
  end
  return ""
end

local function collect_related_comments(source_thread, source_ws, source_refs, opts)
  local relevant_threads = { [source_thread.id] = true }
  if util.non_empty(source_thread.parent_id) then
    relevant_threads[source_thread.parent_id] = true
  end
  for _, id in ipairs(source_thread.parent_ids or {}) do
    if util.non_empty(id) then
      relevant_threads[id] = true
    end
  end
  for _, ref in ipairs(source_refs) do
    if util.non_empty(ref.thread_id) then
      relevant_threads[ref.thread_id] = true
    end
  end

  local ws_ids = {}
  local seen_ws = {}
  local function add_ws(ws_id)
    if util.non_empty(ws_id) and not seen_ws[ws_id] then
      seen_ws[ws_id] = true
      table.insert(ws_ids, ws_id)
    end
  end
  add_ws(source_thread.ws_id)
  for _, ref in ipairs(source_refs) do
    add_ws(ref.workspace_id)
  end

  local include_resolved = opts.include_resolved_comments == true
  local out = {}
  local seen_comments = {}
  for _, ws_id in ipairs(ws_ids) do
    local ws = workspace.get(ws_id)
    local ws_name = (ws and ws.name) or (ws_id == source_ws.id and source_ws.name) or ws_id
    for _, c in ipairs(comments.list(ws_id)) do
      local key = ws_id .. ":" .. tostring(c.id)
      local is_dismissed = c.persisted == "dismissed"
      local is_resolved = c.confirmation == "resolved"
      local targeted = c.target_thread_id ~= nil and relevant_threads[c.target_thread_id] == true
      local unscoped_draft = ws_id == source_thread.ws_id
        and c.target_thread_id == nil
        and c.persisted == "draft"
      if
        not seen_comments[key]
        and not is_dismissed
        and (include_resolved or not is_resolved)
        and (targeted or unscoped_draft)
      then
        seen_comments[key] = true
        local start_line = c.range and c.range.start_line or 1
        local end_line = c.range and c.range.end_line or start_line
        table.insert(out, {
          id = c.id,
          file = c.file,
          side = c.side,
          source_type = c.source_type,
          location = string.format("%s:%d-%d", c.file or "?", start_line, end_line),
          persisted = c.persisted,
          confirmation = c.confirmation,
          target_thread_id = c.target_thread_id,
          workspace_id = ws_id,
          workspace_name = ws_name,
          summary = compact_text(comment_latest_text(c), 180),
        })
      end
    end
  end
  return out
end

local function build_summary(source_thread, opts)
  local explicit = util.non_empty(opts.summary)
  if explicit then
    return vim.trim(explicit)
  end

  local goal_prefix = util.non_empty(opts.reason) or util.non_empty(opts.goal)
  local base_summary = util.non_empty(source_thread.included_summary)
    or util.non_empty(source_thread.handoff_context)

  if not base_summary then
    local msgs = {}
    for _, msg in ipairs(source_thread.messages or {}) do
      if type(msg) == "table" and (msg.role == "user" or msg.role == "assistant") then
        local text = compact_text(msg.text, MAX_SNIPPET_LEN)
        if text ~= "" then
          table.insert(msgs, string.format("- [%s] %s", msg.role, text))
        end
      end
    end
    if #msgs > MAX_RECENT_MESSAGES then
      local trimmed = {}
      for i = #msgs - MAX_RECENT_MESSAGES + 1, #msgs do
        table.insert(trimmed, msgs[i])
      end
      msgs = trimmed
    end
    if #msgs > 0 then
      base_summary = table.concat(msgs, "\n")
    else
      base_summary = string.format(
        "Context handoff from Thread %q (%s).",
        source_thread.title or source_thread.id,
        source_thread.origin or "new"
      )
    end
  else
    base_summary = vim.trim(base_summary)
  end

  if goal_prefix then
    return string.format("Goal: %s\n\n%s", vim.trim(goal_prefix), base_summary)
  end
  return base_summary
end

local function collect_plan_package(source_thread, opts)
  local raw_plan
  if opts.plan ~= nil then
    raw_plan = thread.normalize_plan(opts.plan)
  else
    raw_plan = thread.get_plan(source_thread.id)
  end
  if not raw_plan then
    return nil, nil
  end
  local plan_copy = vim.deepcopy(raw_plan)
  local plan_lines = thread.transcript_format.format_plan_lines(plan_copy)
  local abs_doc, rel_doc = thread.plan_doc_path(source_thread.id)
  local doc_path = (abs_doc and vim.fn.filereadable(abs_doc) == 1) and rel_doc or nil
  local pkg_plan = {
    revision = plan_copy.revision,
    goal = plan_copy.goal,
    items = vim.deepcopy(plan_copy.items or {}),
    loose = vim.deepcopy(plan_copy.loose or {}),
    updated_at = plan_copy.updated_at,
    plan_doc_path = doc_path,
    text = table.concat(plan_lines, "\n"),
  }
  return pkg_plan, plan_copy
end

local function collect_plan_completions(plan_copy, out, seen)
  if type(plan_copy) ~= "table" then
    return
  end
  for _, list in ipairs({ plan_copy.items or {}, plan_copy.loose or {} }) do
    for _, item in ipairs(list) do
      if type(item) == "table" and item.status ~= "dropped" and util.non_empty(item.completion) then
        append_unique_text(out, seen, item.completion)
      end
    end
  end
end

local function resolve_source(opts)
  local source_id = util.non_empty(opts.source_thread_id) or util.non_empty(opts.thread_id)
  local source_thread
  if source_id then
    source_thread = thread.get(source_id)
    if not source_thread then
      return nil, nil, "unknown source thread: " .. tostring(source_id)
    end
  else
    source_thread = ui.resolve_active_thread()
    if not source_thread then
      return nil, nil, "no active source thread"
    end
  end

  local source_ws = workspace.get(source_thread.ws_id)
  if not source_ws then
    return nil, nil, "unknown source workspace: " .. tostring(source_thread.ws_id)
  end
  return source_thread, source_ws, nil
end

local function plan_worktree_identity(source_thread, opts)
  local display_name = util.non_empty(opts.name)
    or util.non_empty(opts.branch)
    or ("handoff-" .. (slugify(source_thread.title) or slugify(source_thread.id) or "task"))
  local fallback_slug = "handoff-" .. vim.fn.sha256(display_name):sub(1, 8)
  local branch = util.non_empty(opts.branch)
    or ("pide/" .. (slugify(display_name) or fallback_slug))
  local path = util.non_empty(opts.path)
  local base_ref = util.non_empty(opts.base_ref) or "HEAD"
  return {
    name = display_name,
    branch = branch,
    path = path,
    base_ref = base_ref,
  }
end

---@param source_thread_id string
---@param opts? table
---@return table|nil, string|nil, table|nil
function M.build_handoff_package(source_thread_id, opts)
  opts = opts or {}
  local resolved_opts = vim.tbl_extend("force", opts, { source_thread_id = source_thread_id })
  local source_thread, source_ws, err = resolve_source(resolved_opts)
  if not source_thread then
    return nil, err, nil
  end

  local parent_ids = collect_lineage_parents(source_thread)
  local source_refs = collect_source_refs(source_thread, source_ws)
  local pkg_plan, plan_copy = collect_plan_package(source_thread, opts)
  local related_comments = collect_related_comments(source_thread, source_ws, source_refs, opts)
  local source_texts = collect_source_texts(source_thread)

  local unresolved_conflicts = {}
  local conflict_seen = {}
  collect_explicit_conflicts(opts.unresolved_conflicts, unresolved_conflicts, conflict_seen)
  collect_explicit_conflicts(opts.conflicts, unresolved_conflicts, conflict_seen)
  extract_from_texts(
    source_texts,
    CONFLICT_HEADINGS,
    CONFLICT_PREFIXES,
    unresolved_conflicts,
    conflict_seen,
    append_unique_conflict
  )

  local assumptions = {}
  local assumption_seen = {}
  collect_explicit_texts(opts.assumptions, assumptions, assumption_seen)
  extract_from_texts(
    source_texts,
    ASSUMPTION_HEADINGS,
    ASSUMPTION_PREFIXES,
    assumptions,
    assumption_seen,
    append_unique_text
  )

  local acceptance_criteria = {}
  local criteria_seen = {}
  collect_explicit_texts(opts.acceptance_criteria, acceptance_criteria, criteria_seen)
  collect_explicit_texts(opts.done_criteria, acceptance_criteria, criteria_seen)
  extract_from_texts(
    source_texts,
    CRITERIA_HEADINGS,
    CRITERIA_PREFIXES,
    acceptance_criteria,
    criteria_seen,
    append_unique_text
  )
  collect_plan_completions(plan_copy, acceptance_criteria, criteria_seen)

  local pkg = {
    version = 1,
    created_at = os.time(),
    summary = build_summary(source_thread, opts),
    source = {
      source_workspace_id = source_ws.id,
      source_workspace_name = source_ws.name,
      source_workspace_root = source_ws.root,
      source_branch = source_ws.branch or "HEAD",
      source_thread_id = source_thread.id,
      source_title = source_thread.title or source_thread.id,
      source_origin = source_thread.origin or "new",
      source_strategy = source_thread.strategy,
      source_session_file = source_thread.session_file,
      source_leaf_entry_id = source_thread.leaf_entry_id,
      parent_id = source_thread.parent_id,
      parent_ids = parent_ids,
      source_refs = source_refs,
    },
    plan = pkg_plan,
    comments = related_comments,
    unresolved_conflicts = unresolved_conflicts,
    assumptions = assumptions,
    acceptance_criteria = acceptance_criteria,
    done_criteria = vim.deepcopy(acceptance_criteria),
  }
  return pkg, nil, plan_copy
end

---@param pkg table
---@return string
function M.format_handoff_context(pkg)
  local lines = {
    "# Worktree Handoff Context",
    "",
    "## Handoff Summary & Source Links",
    pkg.summary or "",
    "",
  }

  local src = pkg.source or {}
  table.insert(
    lines,
    string.format(
      "- Source Thread: %s (`%s`, origin: `%s`)",
      tostring(src.source_title or src.source_thread_id or "unknown"),
      tostring(src.source_thread_id or "unknown"),
      tostring(src.source_origin or "new")
    )
  )
  table.insert(
    lines,
    string.format(
      "- Source Workspace: %s (`%s`, branch: `%s`)",
      tostring(src.source_workspace_name or src.source_workspace_id or "unknown"),
      tostring(src.source_workspace_id or "unknown"),
      tostring(src.source_branch or "HEAD")
    )
  )
  if util.non_empty(src.source_session_file) then
    table.insert(lines, string.format("- Source Session: `%s`", src.source_session_file))
  end
  if type(src.parent_ids) == "table" and #src.parent_ids > 0 then
    table.insert(lines, "- Lineage Parents: " .. table.concat(src.parent_ids, ", "))
  end
  if type(src.source_refs) == "table" and #src.source_refs > 1 then
    table.insert(lines, "- Source Refs:")
    for _, ref in ipairs(src.source_refs) do
      table.insert(
        lines,
        string.format(
          "  - %s (`%s`, workspace `%s`, branch `%s`)",
          tostring(ref.title or ref.thread_id),
          tostring(ref.thread_id),
          tostring(ref.workspace_name or ref.workspace_id or ""),
          tostring(ref.branch or "HEAD")
        )
      )
    end
  end

  table.insert(lines, "")
  table.insert(lines, "## Current Plan")
  if type(pkg.plan) == "table" and util.non_empty(pkg.plan.text) then
    table.insert(
      lines,
      string.format(
        "- Revision: %s · Goal: %s",
        tostring(pkg.plan.revision or 1),
        pkg.plan.goal or ""
      )
    )
    local plan_doc_path = type(pkg.execution) == "table"
        and util.non_empty(pkg.execution.plan_doc_path)
      or (pkg.execution == nil and util.non_empty(pkg.plan.plan_doc_path) or nil)
    if plan_doc_path then
      table.insert(lines, string.format("- Plan Doc: `%s`", plan_doc_path))
    end
    for _, pline in ipairs(vim.split(pkg.plan.text, "\n", { plain = true })) do
      table.insert(lines, pline)
    end
  else
    table.insert(lines, "- (none)")
  end

  table.insert(lines, "")
  table.insert(lines, "## Related Comments")
  if type(pkg.comments) == "table" and #pkg.comments > 0 then
    for _, c in ipairs(pkg.comments) do
      local status = c.confirmation or c.persisted or "draft"
      table.insert(
        lines,
        string.format(
          "- [%s] %s (%s): %s",
          tostring(c.id),
          tostring(c.location),
          status,
          c.summary or ""
        )
      )
    end
  else
    table.insert(lines, "- (none)")
  end

  table.insert(lines, "")
  table.insert(lines, "## Unresolved Conflicts")
  if type(pkg.unresolved_conflicts) == "table" and #pkg.unresolved_conflicts > 0 then
    for _, conflict in ipairs(pkg.unresolved_conflicts) do
      table.insert(lines, "- " .. format_conflict_item(conflict))
    end
  else
    table.insert(lines, "- (none)")
  end

  table.insert(lines, "")
  table.insert(lines, "## Assumptions")
  if type(pkg.assumptions) == "table" and #pkg.assumptions > 0 then
    for _, assumption in ipairs(pkg.assumptions) do
      table.insert(lines, "- " .. tostring(assumption))
    end
  else
    table.insert(lines, "- (none)")
  end

  table.insert(lines, "")
  table.insert(lines, "## Completion & Acceptance Criteria")
  local criteria = pkg.acceptance_criteria or pkg.done_criteria or {}
  if #criteria > 0 then
    for _, criterion in ipairs(criteria) do
      table.insert(lines, "- " .. tostring(criterion))
    end
  else
    table.insert(lines, "- (none)")
  end

  return table.concat(lines, "\n")
end

local SIDE_WORKSPACE_FENCE_TAG = "pide-side-workspace-request"

local REQUEST_STRING_FIELDS = {
  "name",
  "branch",
  "path",
  "base_ref",
  "reason",
  "goal",
  "summary",
  "task",
  "initial_prompt",
  "title",
}

local REQUEST_LIST_FIELDS = {
  "assumptions",
  "acceptance_criteria",
  "done_criteria",
}

local REQUEST_CONFLICT_FIELDS = {
  "unresolved_conflicts",
  "conflicts",
}

local function extract_fenced_request_body(text)
  if type(text) ~= "string" or text == "" then
    return nil
  end
  local normalized = text:gsub("\r\n", "\n")
  local lines = vim.split(normalized, "\n", { plain = true })
  local fence_char = nil
  local fence_len = 0
  local body = nil

  for _, line in ipairs(lines) do
    if not fence_char then
      local ticks, tag = line:match("^%s*(```+)%s*([%w_%-]+)%s*$")
      if not ticks then
        ticks, tag = line:match("^%s*(~~~+)%s*([%w_%-]+)%s*$")
      end
      if ticks and tag and tag:lower() == SIDE_WORKSPACE_FENCE_TAG then
        fence_char = ticks:sub(1, 1)
        fence_len = #ticks
        body = {}
      end
    else
      local close = line:match("^%s*(" .. fence_char .. "+)%s*$")
      if close and #close >= fence_len then
        local trimmed = vim.trim(table.concat(body, "\n"))
        if trimmed ~= "" then
          return trimmed
        end
        fence_char = nil
        fence_len = 0
        body = nil
      else
        table.insert(body, line)
      end
    end
  end
  return nil
end

local function parse_kv_scalar(raw_val)
  local trimmed = vim.trim(raw_val)
  if trimmed == "true" then
    return true
  end
  if trimmed == "false" then
    return false
  end
  local first = trimmed:sub(1, 1)
  if first == "[" or first == "{" then
    local ok, decoded = pcall(vim.json.decode, trimmed)
    if ok and type(decoded) == "table" then
      return decoded
    end
  end
  if
    #trimmed >= 2
    and ((first == '"' and trimmed:sub(-1) == '"') or (first == "'" and trimmed:sub(-1) == "'"))
  then
    return trimmed:sub(2, -2)
  end
  return trimmed
end

local function parse_kv_request_body(body)
  local out = {}
  local current_list_key = nil
  for _, line in ipairs(vim.split(body, "\n", { plain = true })) do
    local trimmed = vim.trim(line)
    if trimmed ~= "" and not vim.startswith(trimmed, "#") then
      if current_list_key and (trimmed:match("^[-*+]%s+") ~= nil) then
        local item = strip_list_marker(trimmed)
        if item ~= "" then
          if type(out[current_list_key]) ~= "table" then
            out[current_list_key] = {}
          end
          table.insert(out[current_list_key], parse_kv_scalar(item))
        end
      else
        local key, val = trimmed:match("^([%w_%-]+)%s*[:=]%s*(.*)$")
        if key then
          local norm_key = key:lower():gsub("%-", "_")
          local clean_val = vim.trim(val or "")
          if clean_val == "" then
            current_list_key = norm_key
            out[norm_key] = out[norm_key] or {}
          else
            current_list_key = nil
            out[norm_key] = parse_kv_scalar(clean_val)
          end
        else
          current_list_key = nil
        end
      end
    end
  end
  return out
end

local function sanitize_string_list(val)
  if type(val) == "string" then
    local trimmed = vim.trim(val)
    return trimmed ~= "" and { trimmed } or nil
  end
  if type(val) ~= "table" then
    return nil
  end
  local out = {}
  for _, item in ipairs(val) do
    if type(item) == "string" then
      local trimmed = vim.trim(item)
      if trimmed ~= "" then
        table.insert(out, trimmed)
      end
    end
  end
  return #out > 0 and out or nil
end

local function sanitize_conflict_list(val)
  local out = {}
  local seen = {}
  collect_explicit_conflicts(val, out, seen)
  return #out > 0 and out or nil
end

---@param text string|nil
---@return table|nil
function M.parse_side_workspace_request(text)
  local body = extract_fenced_request_body(text)
  if not body then
    return nil
  end

  local raw
  if body:sub(1, 1) == "{" then
    local ok, decoded = pcall(vim.json.decode, body)
    if not ok or type(decoded) ~= "table" then
      return nil
    end
    raw = decoded
  else
    raw = parse_kv_request_body(body)
  end

  local req = {}
  for _, field in ipairs(REQUEST_STRING_FIELDS) do
    if type(raw[field]) == "string" then
      local trimmed = vim.trim(raw[field])
      if trimmed ~= "" then
        req[field] = trimmed
      end
    end
  end
  if type(raw.start) == "boolean" then
    req.start = raw.start
  end
  if type(raw.open) == "boolean" then
    req.open = raw.open
  end
  for _, field in ipairs(REQUEST_LIST_FIELDS) do
    local list = sanitize_string_list(raw[field])
    if list then
      req[field] = list
    end
  end
  for _, field in ipairs(REQUEST_CONFLICT_FIELDS) do
    local list = sanitize_conflict_list(raw[field])
    if list then
      req[field] = list
    end
  end

  local has_meaningful_field = req.branch ~= nil
    or req.name ~= nil
    or req.reason ~= nil
    or req.goal ~= nil
    or req.task ~= nil
    or req.initial_prompt ~= nil
    or req.summary ~= nil
  if not has_meaningful_field then
    return nil
  end
  return req
end

local function is_explicit_approval(choice)
  if choice == true then
    return true
  end
  if type(choice) == "table" then
    return choice.approved == true or choice.authorized == true or choice.id == "approve"
  end
  return false
end

local function build_auth_prompt(req)
  local action_line = req.will_start and "Create execution Thread & start immediately"
    or "Create execution Thread with seeded draft (idle)"
  return table.concat({
    "Agent requests side workspace execution:",
    string.format("- Source Thread: %s (%s)", req.source_title, req.source_thread_id),
    string.format(
      "- Source Workspace: %s (%s)",
      req.source_workspace_name,
      req.source_branch or "HEAD"
    ),
    string.format("- Target Branch: %s (base: %s)", req.branch, req.base_ref),
    string.format("- Target Path: %s", req.path or "(managed worktree default)"),
    string.format("- Reason / Goal: %s", req.reason),
    string.format("- Execution Thread: %s", action_line),
  }, "\n")
end

local function finish(cb, res, err)
  if type(cb) == "function" then
    cb(res, err)
  end
  return res, err
end

local function execute_handoff(source_thread, source_ws, opts, cb)
  local source_root = util.non_empty(opts.source_root) or source_ws.root
  if util.non_empty(opts.base_ref) then
    local _, sha_err = workspace.resolve_commit_sha(source_root, opts.base_ref)
    if sha_err then
      return finish(cb, nil, sha_err)
    end
  end

  local pkg, pkg_err, plan_copy = M.build_handoff_package(source_thread.id, opts)
  if not pkg then
    return finish(cb, nil, pkg_err)
  end
  local identity = plan_worktree_identity(source_thread, opts)
  local task_text = util.non_empty(opts.initial_prompt) or util.non_empty(opts.task)

  local managed_ws, wt_err = workspace.create_managed({
    source_root = source_root,
    name = identity.name,
    branch = identity.branch,
    base_ref = opts.base_ref,
    worktree_base = opts.worktree_base,
    path = identity.path,
    initial_prompt = task_text,
    silent = opts.silent,
  })
  if not managed_ws then
    return finish(cb, nil, wt_err)
  end
  if workspace.is_read_only(managed_ws) then
    return finish(cb, nil, "read_only")
  end

  local model_cfg = merge_core.default_model_config({ source_thread }, opts)
  local exec_parent_ids = { source_thread.id }
  local seen_parents = { [source_thread.id] = true }
  for _, pid in ipairs(pkg.source.parent_ids or {}) do
    if not seen_parents[pid] then
      seen_parents[pid] = true
      table.insert(exec_parent_ids, pid)
    end
  end

  local should_start = opts.start == true
  local draft_text = ""
  if not should_start then
    draft_text = util.non_empty(opts.composer_draft) or task_text or ""
  end

  local exec_thread_id = util.non_empty(opts.exec_thread_id) or ("t-" .. util.unique_token())
  local exec_title = util.non_empty(opts.title)
    or ("Exec: " .. (source_thread.title or source_thread.id))
  pkg.execution = {
    workspace_id = managed_ws.id,
    workspace_name = managed_ws.name,
    workspace_root = managed_ws.root,
    branch = managed_ws.branch,
    thread_id = exec_thread_id,
    thread_title = exec_title,
  }
  local handoff_text = M.format_handoff_context(pkg)

  local exec_thread, th_err = thread.create({
    id = exec_thread_id,
    ws_id = managed_ws.id,
    title = exec_title,
    origin = "handoff",
    strategy = "handoff",
    parent_id = source_thread.id,
    parent_ids = exec_parent_ids,
    fork_entry_id = nil,
    entry_lineage = {},
    source_refs = vim.deepcopy(pkg.source.source_refs),
    included_summary = pkg.summary,
    target_workspace_id = managed_ws.id,
    handoff_context = handoff_text,
    handoff_injected = false,
    handoff_package = pkg,
    composer_draft = draft_text,
    provider = model_cfg.provider,
    model = model_cfg.model,
    thinking = model_cfg.thinking,
    messages = {},
  })
  if not exec_thread then
    return finish(cb, nil, th_err)
  end

  if plan_copy then
    local _, plan_err = thread.set_plan(exec_thread.id, vim.deepcopy(plan_copy))
    if plan_err then
      return finish(cb, nil, plan_err)
    end
    local doc_res, doc_err = thread.sync_plan_doc(exec_thread.id)
    if not doc_res then
      return finish(cb, nil, doc_err)
    end
    pkg.execution.plan_doc_path = doc_res.rel_path
    handoff_text = M.format_handoff_context(pkg)
    local _, upd_err = thread.update_handoff(exec_thread.id, {
      handoff_context = handoff_text,
      handoff_package = pkg,
    })
    if upd_err then
      return finish(cb, nil, upd_err)
    end
  end

  if workspace.is_read_only(managed_ws) then
    return finish(cb, nil, "read_only")
  end
  local wrote, write_err = managed_ws.store:write_json(M.HANDOFF_ARTIFACT_PATH, pkg, {
    sync = true,
  })
  if not wrote then
    return finish(cb, nil, write_err or "failed to persist handoff artifact")
  end

  if opts.open ~= false then
    local _, sw_err = workspace.switch(managed_ws.id)
    if sw_err then
      return finish(cb, nil, sw_err)
    end
    local _, open_err = ui.open_thread(exec_thread.id)
    if open_err then
      return finish(cb, nil, open_err)
    end
  end

  local started = false
  local start_pending = false
  local start_status = nil
  local send_res = nil
  if should_start then
    local start_prompt = task_text
      or util.non_empty(opts.reason)
      or util.non_empty(opts.goal)
      or ("Execute handoff task from " .. (source_thread.title or source_thread.id))
    local s_res, s_err = thread.send(exec_thread.id, start_prompt, {
      ack_timeout_ms = opts.ack_timeout_ms,
    })
    if not s_res then
      return finish(cb, nil, s_err)
    end
    send_res = s_res
    if s_res.accepted == true then
      started = true
      start_status = s_res.status or "accepted"
    else
      started = false
      start_pending = true
      start_status = s_res.status or "submitted"
    end
  end

  local result = {
    worktree = {
      path = managed_ws.root,
      branch = managed_ws.branch,
      base_ref = managed_ws.base_ref,
    },
    workspace = managed_ws,
    thread = exec_thread,
    handoff = pkg,
    handoff_text = handoff_text,
    handoff_path = managed_ws.root .. "/.pide/" .. M.HANDOFF_ARTIFACT_PATH,
    started = started,
    start_pending = start_pending,
    start_status = start_status,
    start_error = nil,
    send_result = send_res,
  }

  if start_pending and send_res and send_res.delivery_id then
    thread.watch_delivery(exec_thread.id, send_res.delivery_id, {
      queued = send_res.queued == true,
      on_accepted = function(ev)
        result.started = true
        result.start_pending = false
        result.start_status = ev.disposition == "handled" and "handled" or "accepted"
      end,
      on_rejected = function(ev)
        result.started = false
        result.start_pending = false
        result.start_status = "rejected"
        result.start_error = ev.error or "prompt rejected"
        if opts.silent ~= true then
          util.notify(
            "Worktree handoff prompt rejected: " .. tostring(result.start_error),
            vim.log.levels.WARN
          )
        end
      end,
      on_settled = function()
        result.start_pending = false
      end,
    })
  end

  return finish(cb, result, nil)
end

---@param opts? table
---@param cb? fun(res: table|nil, err: string|nil)
---@return table|nil, string|nil
function M.request_side_workspace(opts, cb)
  opts = opts or {}
  local source_thread, source_ws, err = resolve_source(opts)
  if not source_thread then
    return finish(cb, nil, err)
  end

  local source_root = util.non_empty(opts.source_root) or source_ws.root
  if util.non_empty(opts.base_ref) then
    local _, sha_err = workspace.resolve_commit_sha(source_root, opts.base_ref)
    if sha_err then
      return finish(cb, nil, sha_err)
    end
  end

  local identity = plan_worktree_identity(source_thread, opts)
  local will_start = opts.start ~= false
  local reason = util.non_empty(opts.reason)
    or util.non_empty(opts.goal)
    or util.non_empty(opts.initial_prompt)
    or util.non_empty(opts.task)
    or "(not specified)"

  local choices = {
    { id = "cancel", label = "Cancel / Deny (default)" },
    { id = "approve", label = "Approve & create side workspace" },
  }
  local auth_request = {
    source_thread_id = source_thread.id,
    source_title = source_thread.title or source_thread.id,
    source_workspace_id = source_ws.id,
    source_workspace_name = source_ws.name,
    source_branch = source_ws.branch or "HEAD",
    name = identity.name,
    branch = identity.branch,
    path = identity.path,
    base_ref = identity.base_ref,
    reason = reason,
    will_start = will_start,
    choices = choices,
  }
  auth_request.prompt = build_auth_prompt(auth_request)

  local settled = false
  local sync_res = nil
  local sync_err = nil

  local function complete(choice)
    if settled then
      return sync_res, sync_err
    end
    settled = true
    if not is_explicit_approval(choice) then
      sync_res, sync_err = finish(cb, nil, M.SIDE_WORKSPACE_DENIED)
      return sync_res, sync_err
    end
    local approved_opts = vim.tbl_extend("force", opts, {
      source_thread_id = source_thread.id,
      name = identity.name,
      branch = identity.branch,
      path = identity.path,
      start = will_start,
      requested_by = "agent",
      authorized = true,
    })
    sync_res, sync_err = execute_handoff(source_thread, source_ws, approved_opts, cb)
    return sync_res, sync_err
  end

  if type(opts.confirm_fn) == "function" then
    local ok = pcall(opts.confirm_fn, auth_request, complete)
    if not ok then
      return complete(false)
    end
    if settled then
      return sync_res, sync_err
    end
    return { pending = true, request = auth_request }, nil
  end

  if opts.interactive == false then
    return complete(false)
  end

  vim.ui.select(choices, {
    prompt = auth_request.prompt,
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    complete(choice)
  end)

  if settled then
    return sync_res, sync_err
  end
  return { pending = true, request = auth_request }, nil
end

---@param opts? table
---@param cb? fun(res: table|nil, err: string|nil)
---@return table|nil, string|nil
function M.handoff_to_worktree(opts, cb)
  opts = opts or {}
  if opts.requested_by == "agent" and opts.authorized ~= true then
    local routed = vim.tbl_extend("force", opts, {
      start = opts.start ~= false,
    })
    return M.request_side_workspace(routed, cb)
  end
  local source_thread, source_ws, err = resolve_source(opts)
  if not source_thread then
    return finish(cb, nil, err)
  end
  return execute_handoff(source_thread, source_ws, opts, cb)
end

function M.enable()
  M.reset()
  side_workspace_unsub = thread.on_turn_complete(function(th, turn_info)
    if type(th) ~= "table" or type(turn_info) ~= "table" then
      return
    end
    if turn_info.stop_reason == "aborted" then
      return
    end
    local req = M.parse_side_workspace_request(turn_info.text)
    if not req then
      return
    end
    req.source_thread_id = th.id
    req.requested_by = "agent"
    req.authorized = false
    M.request_side_workspace(req, function(_, err)
      if err and err ~= M.SIDE_WORKSPACE_DENIED then
        util.notify("Side workspace handoff failed: " .. tostring(err), vim.log.levels.WARN)
      end
    end)
  end)
end

function M.reset()
  if side_workspace_unsub then
    side_workspace_unsub()
    side_workspace_unsub = nil
  end
end

return M
