--- Pure 7-section Handoff Markdown template builder, synthesis prompt builder, and validator.
local M = {}

M.SECTIONS = {
  "## Shared Goal",
  "## Source Conclusions",
  "## Key Decisions",
  "## Verification Evidence",
  "## Open Items",
  "## Conflicts & Assumptions",
  "## Artifacts & Source Links",
}

local REQUIRED_SECTION_ALIASES = {
  { "shared goal", "共同目标" },
  { "source conclusions", "各来源结论", "来源结论" },
  { "key decisions", "关键决策" },
  { "verification evidence", "验证证据" },
  { "open items", "未决项", "未决事项" },
  { "conflicts & assumptions", "conflicts and assumptions", "冲突与假设", "冲突及假设" },
  {
    "artifacts & source links",
    "artifacts and source links",
    "产物与来源链接",
    "产物及来源链接",
  },
}

local function normalize_heading(raw)
  local clean = vim.trim(raw):lower()
  clean = clean:gsub("^%d+[%.%)%s]+", "")
  clean = clean:gsub("^%d+、%s*", "")
  clean = clean:gsub("[%s]+", " ")
  clean = clean:gsub("[:：]+$", "")
  return vim.trim(clean)
end

---@param text string|nil
---@return boolean
function M.has_required_sections(text)
  if type(text) ~= "string" or vim.trim(text) == "" then
    return false
  end
  local matched = {}
  for _, line in ipairs(vim.split(text:gsub("\r\n", "\n"), "\n", { plain = true })) do
    local heading = line:match("^%s*#+%s*(.-)%s*$")
    if heading and heading ~= "" then
      local norm = normalize_heading(heading)
      for idx, aliases in ipairs(REQUIRED_SECTION_ALIASES) do
        if not matched[idx] then
          for _, alias in ipairs(aliases) do
            if norm == alias or norm:find(alias, 1, true) ~= nil then
              matched[idx] = true
              break
            end
          end
        end
      end
    end
  end

  for idx = 1, #REQUIRED_SECTION_ALIASES do
    if not matched[idx] then
      return false
    end
  end
  return true
end

local function append_goal_section(lines, bundle)
  table.insert(lines, M.SECTIONS[1])
  local seen_goals = {}
  local goals = {}
  local titles = {}
  for _, src in ipairs(bundle.sources or {}) do
    table.insert(titles, src.title)
    if src.first_user_prompt and src.first_user_prompt ~= "" then
      if not seen_goals[src.first_user_prompt] then
        seen_goals[src.first_user_prompt] = { src.title }
        table.insert(goals, src.first_user_prompt)
      else
        table.insert(seen_goals[src.first_user_prompt], src.title)
      end
    end
  end
  if #goals == 0 then
    table.insert(
      lines,
      string.format(
        "- Consolidate context from %d source Threads (%s).",
        #(bundle.sources or {}),
        table.concat(titles, ", ")
      )
    )
  elseif #goals == 1 then
    table.insert(lines, string.format("- %s", goals[1]))
  else
    for _, goal in ipairs(goals) do
      local owners = table.concat(seen_goals[goal], ", ")
      table.insert(lines, string.format("- [%s] %s", owners, goal))
    end
  end
  table.insert(lines, "")
end

local function append_conclusions_section(lines, bundle)
  table.insert(lines, M.SECTIONS[2])
  if #(bundle.sources or {}) == 0 then
    table.insert(lines, "- None recorded.")
  else
    for _, src in ipairs(bundle.sources) do
      local body = src.last_assistant_reply
        or src.last_user_prompt
        or "(no conversational messages recorded)"
      table.insert(
        lines,
        string.format(
          "- **%s** (`%s`, workspace `%s` · `%s`, status `%s`, origin `%s`): %s",
          src.title,
          src.id,
          src.workspace_name,
          src.branch,
          src.status,
          src.origin,
          body
        )
      )
    end
  end
  table.insert(lines, "")
end

local function append_decisions_section(lines, bundle)
  table.insert(lines, M.SECTIONS[3])
  local added = 0
  for _, item in ipairs(bundle.completed_decisions or {}) do
    table.insert(lines, "- Completed plan item: " .. item)
    added = added + 1
  end
  for _, src in ipairs(bundle.sources or {}) do
    if src.last_assistant_reply and src.last_assistant_reply ~= "" then
      table.insert(lines, string.format("- [%s] %s", src.title, src.last_assistant_reply))
      added = added + 1
    end
  end
  if added == 0 then
    table.insert(lines, "- Confirm final implementation approach in the target Workspace.")
  end
  table.insert(lines, "")
end

local function append_evidence_section(lines, bundle)
  table.insert(lines, M.SECTIONS[4])
  if #(bundle.evidence or {}) == 0 then
    table.insert(lines, "- No tool or bash verification evidence recorded in source Threads.")
  else
    for _, ev in ipairs(bundle.evidence) do
      if ev.kind == "bashExecution" then
        local exit_note = ev.exit_code ~= nil
            and string.format(" (exit %s)", tostring(ev.exit_code))
          or ""
        local detail = ev.summary ~= "" and (": " .. ev.summary) or ""
        table.insert(
          lines,
          string.format("- [%s] `$ %s`%s%s", ev.source_title, ev.command, exit_note, detail)
        )
      else
        local status = ev.is_error and "error" or "ok"
        local detail = ev.summary ~= "" and (": " .. ev.summary) or ""
        table.insert(
          lines,
          string.format("- [%s] tool `%s` (%s)%s", ev.source_title, ev.tool_name, status, detail)
        )
      end
    end
  end
  table.insert(lines, "")
end

local function append_open_items_section(lines, bundle)
  table.insert(lines, M.SECTIONS[5])
  local count = 0
  for _, c in ipairs(bundle.unresolved_comments or {}) do
    local state_tag = c.confirmation and (c.persisted .. "/" .. c.confirmation) or c.persisted
    table.insert(
      lines,
      string.format(
        "- [%s] [%s] `%s` (%s, %s): %s",
        c.workspace_name,
        c.id,
        c.location,
        state_tag,
        c.anchor,
        c.summary ~= "" and c.summary or "(no comment body)"
      )
    )
    count = count + 1
  end
  for _, item in ipairs(bundle.open_items or {}) do
    table.insert(lines, "- " .. item)
    count = count + 1
  end
  if count == 0 then
    table.insert(lines, "- No unresolved comments or open items recorded.")
  end
  table.insert(lines, "")
end

local function append_conflicts_section(lines, bundle)
  table.insert(lines, M.SECTIONS[6])
  if #(bundle.unresolved_conflicts or {}) == 0 then
    table.insert(lines, "- Conflict: None detected across sources.")
  else
    for _, item in ipairs(bundle.unresolved_conflicts) do
      table.insert(lines, "- Conflict: " .. item)
    end
  end
  for _, item in ipairs(bundle.assumptions or {}) do
    table.insert(lines, "- Assumption: " .. item)
  end
  for _, item in ipairs(bundle.excluded_notes or {}) do
    table.insert(lines, "- Excluded: " .. item)
  end
  table.insert(lines, "")
end

local function append_artifacts_section(lines, bundle)
  table.insert(lines, M.SECTIONS[7])
  for _, ref in ipairs(bundle.source_refs or {}) do
    table.insert(
      lines,
      string.format(
        "- Source Thread: `pide://thread/%s` (%s · workspace `%s` · `%s` · leaf `%s`)",
        ref.thread_id,
        ref.title,
        ref.workspace_name,
        ref.branch,
        ref.leaf_entry_id or "none"
      )
    )
  end
  local seen_src = {}
  for _, ref in ipairs(bundle.source_refs or {}) do
    seen_src["pide://thread/" .. ref.thread_id] = true
  end
  for _, link in ipairs(bundle.evidence_links or {}) do
    if not seen_src[link] then
      table.insert(lines, "- Artifact / Evidence: `" .. link .. "`")
    end
  end
end

---@param bundle table
---@return table
function M.build_template_summary(bundle)
  local lines = {}
  append_goal_section(lines, bundle)
  append_conclusions_section(lines, bundle)
  append_decisions_section(lines, bundle)
  append_evidence_section(lines, bundle)
  append_open_items_section(lines, bundle)
  append_conflicts_section(lines, bundle)
  append_artifacts_section(lines, bundle)

  local text = table.concat(lines, "\n")
  return {
    text = text,
    included_summary = text,
    excluded_notes = vim.deepcopy(bundle.excluded_notes or {}),
    unresolved_conflicts = vim.deepcopy(bundle.unresolved_conflicts or {}),
    assumptions = vim.deepcopy(bundle.assumptions or {}),
    evidence_links = vim.deepcopy(bundle.evidence_links or {}),
    source_refs = vim.deepcopy(bundle.source_refs or {}),
  }
end

---@param bundle table
---@param template? table
---@return string
function M.build_synthesis_prompt(bundle, template)
  local baseline = template or M.build_template_summary(bundle)
  local lines = {
    "Synthesize a Handoff Merge summary from the collected source Threads below.",
    "Rules:",
    "- Output Markdown containing these exact 7 level-2 headings in order:",
  }
  for _, heading in ipairs(M.SECTIONS) do
    table.insert(lines, "  - " .. heading)
  end
  table.insert(lines, "- Strategy is strictly handoff: never fabricate a shared history prefix.")
  table.insert(lines, "- Context-only merge: never claim source code or git branches were merged.")
  table.insert(lines, "- Keep conflicting conclusions visible; do not silently pick a winner.")
  table.insert(lines, "")
  table.insert(lines, "Collected Source Bundle:")
  for _, src in ipairs(bundle.sources or {}) do
    table.insert(
      lines,
      string.format(
        "- Source: %s (id=%s, workspace=%s, branch=%s, origin=%s, status=%s)",
        src.title,
        src.id,
        src.workspace_name,
        src.branch,
        src.origin,
        src.status
      )
    )
    for _, m in ipairs(src.key_messages or {}) do
      table.insert(lines, string.format("  - [%s] %s", m.role, m.text))
    end
  end

  table.insert(lines, "")
  table.insert(lines, "Deterministic Evidence Baseline:")
  table.insert(lines, baseline.text)
  return table.concat(lines, "\n")
end

return M
