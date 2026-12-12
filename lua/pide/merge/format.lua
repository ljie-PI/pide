--- Merge context bundle collector, three-part template summary builder, and Pi prompt builder.
local comments = require("pide.comments")
local workspace = require("pide.workspace")

local M = {}

M.PENDING_DECISION_LABEL = "pending user decision / 待裁决"

local MAX_RECENT_MESSAGES = 6
local MAX_SNIPPET_LEN = 180

---@param text any
---@param max_len? integer
---@return string
function M.compact_text(text, max_len)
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

---@param c table
---@return string
function M.comment_latest_text(c)
  if type(c.draft_follow_up) == "string" and vim.trim(c.draft_follow_up) ~= "" then
    return c.draft_follow_up
  end
  if type(c.messages) == "table" and #c.messages > 0 then
    return c.messages[#c.messages].text or ""
  end
  return ""
end

---@param c table
---@return string
function M.comment_location(c)
  local start_line = c.range and c.range.start_line or 1
  local end_line = c.range and c.range.end_line or start_line
  return string.format("%s:%d-%d", c.file or "?", start_line, end_line)
end

local function recent_messages(th)
  local key_msgs = {}
  for _, msg in ipairs(th.messages or {}) do
    if type(msg) == "table" and (msg.role == "user" or msg.role == "assistant") then
      local text = M.compact_text(msg.text, MAX_SNIPPET_LEN)
      if text ~= "" then
        table.insert(key_msgs, { role = msg.role, text = text })
      end
    end
  end
  if #key_msgs > MAX_RECENT_MESSAGES then
    local kept = {}
    for i = #key_msgs - MAX_RECENT_MESSAGES + 1, #key_msgs do
      table.insert(kept, key_msgs[i])
    end
    key_msgs = kept
  end
  return key_msgs
end

local function collect_workspace_comments(ws_id, ws_name, selected_thread_ids, out)
  for _, c in ipairs(comments.list(ws_id)) do
    local targeted_to_selected = c.target_thread_id ~= nil
      and selected_thread_ids[c.target_thread_id] == true
    local is_unscoped_draft = c.target_thread_id == nil and c.persisted == "draft"
    local is_resolved_or_dismissed = c.persisted == "dismissed" or c.confirmation == "resolved"
    -- Never leak comments targeted at unselected Threads in the same Workspace.
    if not is_resolved_or_dismissed and (targeted_to_selected or is_unscoped_draft) then
      table.insert(out, {
        id = c.id,
        workspace_name = ws_name,
        target_thread_id = c.target_thread_id,
        location = M.comment_location(c),
        summary = M.compact_text(M.comment_latest_text(c), 140),
      })
    end
  end
end

local function summarize_lineage_groups(analysis)
  local groups = {}
  for _, g in ipairs(analysis and analysis.groups or {}) do
    local prefix = g.common_prefix or {}
    local start_id = prefix[1] and prefix[1].id or nil
    local end_id = g.common_ancestor_id
    local session_files = {}
    local seen_sf = {}
    for _, src in ipairs(g.sources or {}) do
      if
        type(src.session_file) == "string"
        and src.session_file ~= ""
        and not seen_sf[src.session_file]
      then
        seen_sf[src.session_file] = true
        table.insert(session_files, src.session_file)
      end
    end
    table.insert(groups, {
      id = g.id,
      role = g.role,
      strategy = g.strategy,
      common_prefix_length = g.common_prefix_length or 0,
      common_prefix_start = start_id,
      common_prefix_end = end_id,
      source_keys = vim.deepcopy(g.source_keys or {}),
      session_files = session_files,
    })
  end
  return groups
end

local function format_attachment_line(att)
  local parts = { "[" .. tostring(att.kind) .. "]" }
  if att.id then
    table.insert(parts, att.id)
  end
  if att.path then
    table.insert(parts, att.path)
  end
  if att.revision then
    table.insert(parts, "rev=" .. att.revision)
  end
  if att.note then
    table.insert(parts, "— " .. att.note)
  end
  return table.concat(parts, " ")
end

local function build_fallback_analysis(sources)
  local resolved = {}
  local refs = {}
  for idx, th in ipairs(sources or {}) do
    local key = string.format("thread=%s|idx=%d", tostring(th.id), idx)
    local ref = {
      thread_id = th.id,
      session_file = th.session_file,
      branch_leaf_entry_id = th.leaf_entry_id,
      cutoff_entry_id = nil,
      attachments = {},
      key = key,
    }
    table.insert(refs, ref)
    table.insert(resolved, {
      key = key,
      ref = ref,
      thread_id = th.id,
      session_file = th.session_file,
      materialized = false,
      path = {},
      entry_ids = {},
      branch_leaf_entry_id = th.leaf_entry_id,
      cutoff_entry_id = nil,
      truncated = false,
    })
  end
  local groups = {}
  for idx, src in ipairs(resolved) do
    table.insert(groups, {
      id = "lineage-" .. tostring(idx),
      strategy = "handoff",
      role = "secondary",
      common_prefix = {},
      common_prefix_length = 0,
      common_ancestor_id = nil,
      sources = { src },
      source_keys = { src.key },
      suffixes = { [src.key] = {} },
    })
  end
  return {
    strategy = "handoff",
    groups = groups,
    primary_lineage = nil,
    secondary_groups = groups,
    sources = resolved,
    validation = {
      sources = sources or {},
      source_refs = refs,
    },
  }
end

---@param sources table[]
---@param opts? { lineage_analysis?: table, comparison?: table, source_refs?: table[] }
---@return table bundle
function M.collect_bundle(sources, opts)
  opts = opts or {}
  local analysis = opts.lineage_analysis or build_fallback_analysis(sources)
  local comparison = opts.comparison or { sources = {}, conflicts = {} }

  local collected_sources = {}
  local source_refs = {}
  local unresolved_comments = {}
  local selected_thread_ids = {}
  local workspace_order = {}
  local workspace_names = {}

  local resolved_threads = (analysis.validation and analysis.validation.sources) or sources or {}
  for idx, th in ipairs(resolved_threads) do
    selected_thread_ids[th.id] = true
    local ws = workspace.get(th.ws_id)
    local ws_name = ws and ws.name or tostring(th.ws_id)
    local branch = ws and ws.branch or "HEAD"
    if not workspace_names[th.ws_id] then
      workspace_names[th.ws_id] = ws_name
      table.insert(workspace_order, th.ws_id)
    end

    local comp = comparison.sources[idx]
    local key_messages
    if comp and comp.materialized then
      key_messages = {}
      for _, m in ipairs(comp.suffix_messages or {}) do
        table.insert(key_messages, { role = m.role, text = m.text, entry_id = m.entry_id })
      end
    else
      key_messages = recent_messages(th)
    end

    local ref = (
      analysis.validation
      and analysis.validation.source_refs
      and analysis.validation.source_refs[idx]
    ) or nil
    table.insert(collected_sources, {
      id = th.id,
      key = comp and comp.key or th.id,
      title = th.title or th.id,
      label = comp and comp.label or (th.title or th.id),
      workspace_id = th.ws_id,
      workspace_name = ws_name,
      workspace_root = ws and ws.root or nil,
      branch = branch,
      origin = th.origin or "new",
      status = th.status or "idle",
      strategy_label = comp and comp.strategy_label or "handoff",
      group_id = comp and comp.group_id or nil,
      branch_leaf_entry_id = ref and ref.branch_leaf_entry_id or th.leaf_entry_id,
      cutoff_entry_id = ref and ref.cutoff_entry_id or nil,
      session_file = (ref and ref.session_file) or th.session_file,
      key_messages = key_messages,
      conclusions = comp and vim.deepcopy(comp.conclusions or {}) or {},
      evidence_paths = comp and vim.deepcopy(comp.evidence_paths or {}) or {},
      attachments = ref and vim.deepcopy(ref.attachments or {}) or {},
    })
    table.insert(source_refs, {
      thread_id = th.id,
      title = th.title or th.id,
      workspace_id = th.ws_id,
      workspace_name = ws_name,
      branch = branch,
      origin = th.origin or "new",
      leaf_entry_id = (ref and ref.branch_leaf_entry_id) or th.leaf_entry_id,
      branch_leaf_entry_id = ref and ref.branch_leaf_entry_id or nil,
      cutoff_entry_id = ref and ref.cutoff_entry_id or nil,
      session_file = (ref and ref.session_file) or th.session_file,
      attachments = ref and vim.deepcopy(ref.attachments or {}) or {},
      message_count = #(th.messages or {}),
    })
  end

  for _, ws_id in ipairs(workspace_order) do
    collect_workspace_comments(
      ws_id,
      workspace_names[ws_id],
      selected_thread_ids,
      unresolved_comments
    )
  end

  return {
    strategy = analysis.strategy or "handoff",
    lineage_groups = summarize_lineage_groups(analysis),
    sources = collected_sources,
    source_refs = source_refs,
    unresolved_comments = unresolved_comments,
    comparison = comparison,
    conflicts = vim.deepcopy(comparison.conflicts or {}),
  }
end

local function append_common_prefix_section(lines, bundle)
  table.insert(lines, "## 1. Common Prefix Reference")
  local emitted = false
  for _, g in ipairs(bundle.lineage_groups or {}) do
    if g.strategy == "common_prefix" and (g.common_prefix_length or 0) > 0 then
      emitted = true
      local range_str = string.format(
        "%s..%s (%d entries)",
        tostring(g.common_prefix_start or "?"),
        tostring(g.common_prefix_end or "?"),
        g.common_prefix_length
      )
      if g.role == "primary" then
        table.insert(
          lines,
          string.format(
            "- Primary lineage (%s): entries `%s` — inherited/referenced once"
              .. " (shared prefix messages are not duplicated below).",
            g.id,
            range_str
          )
        )
      else
        table.insert(
          lines,
          string.format(
            "- Secondary lineage (%s, structured reference): entries `%s` — referenced once.",
            g.id,
            range_str
          )
        )
      end
      if #(g.session_files or {}) > 0 then
        table.insert(
          lines,
          string.format("  - Lineage sessions: %s", table.concat(g.session_files, ", "))
        )
      end
    end
  end
  if not emitted then
    table.insert(
      lines,
      "- No shared common prefix across selected sources"
        .. " (strategy: handoff; no fabricated shared history prefix)."
    )
  end
  table.insert(lines, "")
end

local function append_source_section(lines, src, comments_by_target)
  local meta_parts = {
    string.format("`%s`", src.id),
    string.format("workspace `%s`", src.workspace_name),
    string.format("branch `%s`", src.branch),
  }
  if src.branch_leaf_entry_id then
    table.insert(meta_parts, string.format("leaf `%s`", src.branch_leaf_entry_id))
  end
  if src.cutoff_entry_id then
    table.insert(meta_parts, string.format("cutoff `%s`", src.cutoff_entry_id))
  end
  table.insert(lines, string.format("### %s", src.label or src.title))
  table.insert(
    lines,
    string.format(
      "(%s · strategy: %s)",
      table.concat(meta_parts, ", "),
      src.strategy_label or "handoff"
    )
  )

  if #(src.key_messages or {}) == 0 then
    table.insert(lines, "- Suffix conclusions: (no post-prefix conversational messages recorded)")
  else
    for _, m in ipairs(src.key_messages) do
      table.insert(lines, string.format("- [%s] %s", m.role, m.text))
    end
  end

  if #(src.evidence_paths or {}) > 0 then
    table.insert(lines, "- Evidence paths: " .. table.concat(src.evidence_paths, ", "))
  end

  if #(src.attachments or {}) > 0 then
    for _, att in ipairs(src.attachments) do
      table.insert(lines, "- Attachment " .. format_attachment_line(att))
    end
  end

  for _, c in ipairs(comments_by_target[src.id] or {}) do
    table.insert(lines, string.format("- [%s] %s: %s", c.id, c.location, c.summary))
  end
  table.insert(lines, "")
end

local function append_conflicts_section(lines, bundle, unscoped_comments)
  table.insert(lines, "## 3. Conflicts & Unresolved Items")
  local conflicts = bundle.conflicts or {}
  if #conflicts == 0 then
    table.insert(lines, "- Conflicts: none detected automatically.")
  else
    for idx, cf in ipairs(conflicts) do
      table.insert(
        lines,
        string.format(
          "- Conflict %d (%s) — %s",
          idx,
          tostring(cf.topic or "disagreement"),
          cf.status_label or M.PENDING_DECISION_LABEL
        )
      )
      table.insert(
        lines,
        string.format(
          "  - Source A conclusion (%s): %s",
          tostring(cf.source_a.label),
          tostring(cf.source_a.conclusion)
        )
      )
      table.insert(
        lines,
        string.format(
          "  - Source B conclusion (%s): %s",
          tostring(cf.source_b.label),
          tostring(cf.source_b.conclusion)
        )
      )
      local ev = #(cf.evidence_paths or {}) > 0 and table.concat(cf.evidence_paths, ", ")
        or "(no file/session path recorded)"
      table.insert(lines, "  - Evidence paths: " .. ev)
    end
  end

  if #unscoped_comments > 0 then
    table.insert(lines, "")
    table.insert(lines, "### Unresolved Workspace Comments")
    for _, c in ipairs(unscoped_comments) do
      table.insert(
        lines,
        string.format("- [%s] %s (%s): %s", c.id, c.location, c.workspace_name, c.summary)
      )
    end
  end
end

---@param bundle table
---@return table
function M.build_template_summary(bundle)
  local comments_by_target = {}
  local unscoped_comments = {}
  for _, c in ipairs(bundle.unresolved_comments or {}) do
    if c.target_thread_id ~= nil then
      comments_by_target[c.target_thread_id] = comments_by_target[c.target_thread_id] or {}
      table.insert(comments_by_target[c.target_thread_id], c)
    else
      table.insert(unscoped_comments, c)
    end
  end

  local strategy = bundle.strategy or "handoff"
  local lines = {
    string.format("Merge summary (strategy: %s, deterministic template).", strategy),
    "",
  }
  append_common_prefix_section(lines, bundle)

  table.insert(lines, "## 2. Per-Source Suffix Conclusions & Evidence")
  for _, src in ipairs(bundle.sources or {}) do
    append_source_section(lines, src, comments_by_target)
  end

  append_conflicts_section(lines, bundle, unscoped_comments)

  local text = vim.trim(table.concat(lines, "\n"))
  return {
    text = text,
    included_summary = text,
    strategy = strategy,
    source_refs = vim.deepcopy(bundle.source_refs or {}),
    conflicts = vim.deepcopy(bundle.conflicts or {}),
  }
end

---@param bundle table
---@return string
function M.build_synthesis_prompt(bundle)
  local strategy = bundle.strategy or "handoff"
  local strategy_rule = "- Strategy is handoff: never fabricate a shared history prefix."
  if strategy == "common_prefix" then
    strategy_rule = "- Cite each common prefix entry range once in Section 1;"
      .. " NEVER duplicate shared prefix messages in Section 2."
  end
  local lines = {
    "Synthesize a Merge summary from the collected sources and lineage analysis below.",
    "Rules:",
    string.format("- Effective strategy: %s.", strategy),
    strategy_rule,
    "- Context-only merge: never claim source code or git branches were merged or moved.",
    "- Structure the output into exactly three Markdown sections:",
    "  1. `## 1. Common Prefix Reference`",
    "  2. `## 2. Per-Source Suffix Conclusions & Evidence`",
    "  3. `## 3. Conflicts & Unresolved Items`",
    "- Present every disagreement explicitly as"
      .. " `Source A conclusion / Source B conclusion / Evidence paths`"
      .. string.format(" marked `%s`; NEVER auto-resolve conflicts.", M.PENDING_DECISION_LABEL),
    "",
    "Lineage Groups:",
  }

  for _, g in ipairs(bundle.lineage_groups or {}) do
    if g.strategy == "common_prefix" and (g.common_prefix_length or 0) > 0 then
      table.insert(
        lines,
        string.format(
          "- Common Prefix: group=%s role=%s entries=%s..%s count=%d (%s)",
          g.id,
          g.role,
          tostring(g.common_prefix_start or "?"),
          tostring(g.common_prefix_end or "?"),
          g.common_prefix_length,
          g.role == "primary" and "inherited/referenced once (primary lineage)"
            or "structured reference"
        )
      )
    else
      table.insert(
        lines,
        string.format("- Lineage Group: group=%s role=%s strategy=handoff", g.id, g.role)
      )
    end
  end

  table.insert(lines, "")
  table.insert(lines, "Source Suffixes & Evidence:")
  for _, src in ipairs(bundle.sources or {}) do
    table.insert(
      lines,
      string.format(
        "- Source: %s (id=%s, workspace=%s, branch=%s, strategy=%s, origin=%s, status=%s)",
        src.label or src.title,
        src.id,
        src.workspace_name,
        src.branch,
        src.strategy_label or "handoff",
        src.origin,
        src.status
      )
    )
    for _, m in ipairs(src.key_messages or {}) do
      table.insert(lines, string.format("  - [%s] %s", m.role, m.text))
    end
    if #(src.evidence_paths or {}) > 0 then
      table.insert(lines, "  - Evidence: " .. table.concat(src.evidence_paths, ", "))
    end
    for _, att in ipairs(src.attachments or {}) do
      table.insert(lines, "  - Attachment: " .. format_attachment_line(att))
    end
  end

  if #(bundle.conflicts or {}) > 0 then
    table.insert(lines, "")
    table.insert(lines, string.format("Detected Conflicts (%s):", M.PENDING_DECISION_LABEL))
    for _, cf in ipairs(bundle.conflicts) do
      local ev = #(cf.evidence_paths or {}) > 0 and table.concat(cf.evidence_paths, ", ")
        or "(none)"
      table.insert(
        lines,
        string.format(
          "- Conflict: topic=%s | Source A conclusion (%s): %s"
            .. " | Source B conclusion (%s): %s | Evidence paths: %s | status=%s",
          tostring(cf.topic or "disagreement"),
          tostring(cf.source_a.label),
          tostring(cf.source_a.conclusion),
          tostring(cf.source_b.label),
          tostring(cf.source_b.conclusion),
          ev,
          M.PENDING_DECISION_LABEL
        )
      )
    end
  end

  if #(bundle.unresolved_comments or {}) > 0 then
    table.insert(lines, "")
    table.insert(lines, "Unresolved Comments:")
    for _, c in ipairs(bundle.unresolved_comments) do
      local target = c.target_thread_id ~= nil and c.target_thread_id or "workspace draft"
      table.insert(
        lines,
        string.format("- [%s] %s (target %s): %s", c.id, c.location, target, c.summary)
      )
    end
  end
  return table.concat(lines, "\n")
end

return M
