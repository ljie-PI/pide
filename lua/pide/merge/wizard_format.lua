--- Pure Step 1/2/3 rendering helpers for the Merge wizard (`pide://merge`).
local merge_format = require("pide.merge.format")
local wizard_sources = require("pide.merge.wizard_sources")
local workspace = require("pide.workspace")

local M = {}

M.BANNER = "Context-only Merge: merges Thread context only — never merges or moves source code."

local STEP_WINBARS = {
  [1] = " pide://merge · [1 Select Sources]  2 Lineage & Target  3 Summary & Confirm"
    .. " · Space toggle · o expand · c/C cutoff · a attach · Enter next · q cancel ",
  [2] = " pide://merge · 1 Select Sources  [2 Lineage & Target]  3 Summary & Confirm"
    .. " · v compare · w target · M model · T thinking · b prev · Enter next · q cancel ",
  [3] = " pide://merge · 1 Select Sources  2 Lineage & Target  [3 Summary & Confirm]"
    .. " · e edit · M model · T thinking · Enter confirm · b prev · q cancel ",
}

local STEP_BARS = {
  [1] = "[1 Select Sources] -> 2 Lineage & Target -> 3 Summary & Confirm",
  [2] = "1 Select Sources -> [2 Lineage & Target] -> 3 Summary & Confirm",
  [3] = "1 Select Sources -> 2 Lineage & Target -> [3 Summary & Confirm]",
}

---@param step integer
---@return string
function M.step_winbar(step)
  return STEP_WINBARS[step] or STEP_WINBARS[1]
end

---@param provider string|nil
---@param model string|nil
---@return string
function M.format_model_label(provider, model)
  if type(model) ~= "string" or model == "" then
    return "(default)"
  end
  if type(provider) == "string" and provider ~= "" then
    return provider .. "/" .. model
  end
  return model
end

---@param analysis table|nil
---@return string
function M.format_strategy_label(analysis)
  if not analysis or analysis.strategy ~= "common_prefix" or not analysis.primary_lineage then
    return "handoff (no shared lineage prefix)"
  end
  local secondary = analysis.secondary_groups or {}
  if #secondary > 0 then
    return "common_prefix (primary lineage) + structured reference / handoff"
  end
  return "common_prefix (primary lineage — common prefix inherited/referenced once)"
end

---@param analysis table|nil
---@return string
function M.format_strategy_short(analysis)
  if analysis and analysis.strategy == "common_prefix" and analysis.primary_lineage then
    return "common_prefix"
  end
  return "handoff"
end

---@param st table
---@return string
function M.format_target_line(st)
  if st.validation and st.validation.same_workspace then
    local ws = workspace.get(st.validation.shared_ws_id)
    local label = ws and string.format("%s [%s]", ws.name, ws.branch or "HEAD")
      or tostring(st.validation.shared_ws_id)
    return string.format("Target Workspace: %s (auto — same workspace)", label)
  end
  if st.target_mode == "existing" and st.target_ws_id then
    local ws = workspace.get(st.target_ws_id)
    local label = ws and string.format("%s [%s]", ws.name, ws.branch or "HEAD")
      or tostring(st.target_ws_id)
    return string.format("Target Workspace: %s (existing workspace)", label)
  end
  if st.target_mode == "managed" and st.managed_spec then
    local base_ref = (st.managed_spec.base_ref and st.managed_spec.base_ref ~= "")
        and st.managed_spec.base_ref
      or "HEAD"
    return string.format(
      "Target Workspace: [New Managed Workspace] name=%s · base_ref=%s",
      tostring(st.managed_spec.name),
      base_ref
    )
  end
  return "Target Workspace: <select with w>  (required for cross-workspace Merge)"
end

---@param st table
---@return string
function M.format_summary_source_label(st)
  local res = st.summary_result
  if st.summary_edited then
    local base = (res and res.fallback) and "Template fallback" or "Pi"
    return "Edited (from " .. base .. ")"
  end
  if res and res.source == "pi" then
    return "Pi"
  end
  if res and res.fallback then
    return "Template fallback (" .. tostring(res.fallback_reason or "unavailable") .. ")"
  end
  return "Template"
end

local function step_header_lines(step)
  return {
    "Merge · " .. (STEP_BARS[step] or STEP_BARS[1]),
    "! " .. M.BANNER,
    string.rep("─", 78),
  }
end

local function format_attachment_summary(att)
  local target = att.path or att.id or att.note or ""
  local extra = (att.note and att.note ~= target) and (" — " .. att.note) or ""
  local rev = att.revision and (" (rev " .. att.revision .. ")") or ""
  return string.format("[%s] %s%s%s", tostring(att.kind), target, rev, extra)
end

local function render_step1(st)
  local lines = step_header_lines(1)
  local items = st.step1_items or {}
  local row_meta = {}
  local selectable_rows = {}

  local total_selected = wizard_sources.selected_ref_count(st)

  table.insert(
    lines,
    string.format(
      "Step 1 · Select at least 2 sources (Threads, branches, or cutoffs)"
        .. " in this Project (%d selected):",
      total_selected
    )
  )
  table.insert(lines, "")

  if #items == 0 then
    table.insert(lines, "  (no Threads available in current Project)")
  else
    for _, item in ipairs(items) do
      local th = item.thread
      local ws = workspace.get(th.ws_id)
      local ws_label = ws and string.format("%s · %s", ws.name, ws.branch or "HEAD")
        or tostring(th.ws_id)
      local mark = item.selected_ref_count > 0 and "[x]" or "[ ]"
      local chevron = item.expanded and "▾" or "▸"
      local badges = {}
      if item.selected_ref_count > 1 then
        table.insert(badges, string.format("%d refs", item.selected_ref_count))
      end
      if #item.branches > 1 then
        table.insert(badges, string.format("%d branches", #item.branches))
      end
      if item.default_cutoff then
        table.insert(badges, "cutoff:" .. item.default_cutoff)
      end
      if item.attachment_selected_count > 0 then
        table.insert(badges, string.format("%d att", item.attachment_selected_count))
      end
      local badge_str = #badges > 0 and ("  {" .. table.concat(badges, ", ") .. "}") or ""

      local row = #lines + 1
      table.insert(
        lines,
        string.format(
          "  %s %s %s  [%s]  (%s, origin:%s, %d msgs)%s",
          mark,
          chevron,
          th.title or th.id,
          ws_label,
          th.status or "idle",
          th.origin or "new",
          #(th.messages or {}),
          badge_str
        )
      )
      row_meta[row] = {
        kind = "thread",
        thread_id = th.id,
        focus_key = "thread:" .. th.id,
      }
      table.insert(selectable_rows, row)

      if item.expanded then
        if #item.branches == 0 then
          table.insert(lines, "      (no materialized session branches)")
        else
          for _, br in ipairs(item.branches) do
            local bmark = br.selected and "[x]" or "[ ]"
            local btags = { string.format("depth %d", br.depth or 0) }
            if br.label then
              table.insert(btags, "label:" .. br.label)
            end
            if br.cutoff_entry_id then
              table.insert(btags, "cutoff:" .. br.cutoff_entry_id)
            end
            if (br.attachment_selected_count or 0) > 0 then
              table.insert(btags, string.format("%d att", br.attachment_selected_count))
            end
            local snip = (br.snippet and br.snippet ~= "") and (" — " .. br.snippet) or ""
            local brow = #lines + 1
            table.insert(
              lines,
              string.format(
                "      %s Branch %s (%s)%s",
                bmark,
                br.entry_id,
                table.concat(btags, ", "),
                snip
              )
            )
            row_meta[brow] = {
              kind = "branch",
              thread_id = th.id,
              branch_leaf_entry_id = br.entry_id,
              ref = br.ref,
              focus_key = "branch:" .. th.id .. ":" .. br.entry_id,
            }
            table.insert(selectable_rows, brow)
          end
        end

        for _, cut in ipairs(item.custom_cutoffs or {}) do
          local cmark = cut.selected and "[x]" or "[ ]"
          local ctags = { "branch " .. tostring(cut.branch_leaf_entry_id or "default") }
          if (cut.attachment_selected_count or 0) > 0 then
            table.insert(ctags, string.format("%d att", cut.attachment_selected_count))
          end
          local snip = (cut.snippet and cut.snippet ~= "") and (" — " .. cut.snippet) or ""
          local crow = #lines + 1
          table.insert(
            lines,
            string.format(
              "      %s Cutoff @%s (%s)%s",
              cmark,
              cut.cutoff_entry_id,
              table.concat(ctags, ", "),
              snip
            )
          )
          row_meta[crow] = {
            kind = "cutoff",
            thread_id = th.id,
            branch_leaf_entry_id = cut.branch_leaf_entry_id,
            cutoff_entry_id = cut.cutoff_entry_id,
            ref = cut.ref,
            focus_key = "cutoff:" .. cut.ref.key,
          }
          table.insert(selectable_rows, crow)
        end

        if #(item.attachments or {}) > 0 then
          for _, att_entry in ipairs(item.attachments) do
            local amark = att_entry.selected and "[x]" or "[ ]"
            local arow = #lines + 1
            table.insert(
              lines,
              string.format("      %s %s", amark, format_attachment_summary(att_entry.attachment))
            )
            row_meta[arow] = {
              kind = "attachment",
              thread_id = th.id,
              att_key = att_entry.key,
              attachment = att_entry.attachment,
              focus_key = "att:" .. th.id .. ":" .. att_entry.key,
            }
            table.insert(selectable_rows, arow)
          end
        end
      end
    end
  end

  table.insert(lines, "")
  if st.notice then
    table.insert(lines, "WARNING: " .. st.notice)
    table.insert(lines, "")
  end
  table.insert(
    lines,
    "Keys: j/k move · Space toggle · o/l/h expand/collapse · c set cutoff · C add cutoff"
      .. " · a attachments · Enter next · q/Esc cancel"
  )
  return {
    lines = lines,
    winbar = M.step_winbar(1),
    row_meta = row_meta,
    selectable_rows = selectable_rows,
  }
end

local function append_lineage_groups(lines, st)
  local analysis = st.lineage_analysis
  local groups = analysis and analysis.groups or {}
  local comp_by_key = {}
  for _, item in ipairs(st.comparison and st.comparison.sources or {}) do
    comp_by_key[item.key] = item
  end

  table.insert(lines, "Source Relationships / Lineage Groups:")
  if #groups == 0 then
    local sources = st.validation and st.validation.sources or {}
    for _, th in ipairs(sources) do
      local ws = workspace.get(th.ws_id)
      local ws_label = ws and string.format("%s · %s", ws.name, ws.branch or "HEAD")
        or tostring(th.ws_id)
      table.insert(lines, string.format("  - %s  [%s]  (handoff)", th.title or th.id, ws_label))
    end
    return
  end

  for idx, group in ipairs(groups) do
    local header_tag
    if group.role == "primary" and group.strategy == "common_prefix" then
      header_tag = "primary lineage · common_prefix"
    elseif group.strategy == "common_prefix" then
      header_tag = "secondary lineage · structured reference"
    else
      header_tag = "handoff · unrelated"
    end
    table.insert(lines, string.format("  Group %d [%s]:", idx, header_tag))

    if group.strategy == "common_prefix" and (group.common_prefix_length or 0) > 0 then
      local start_id = group.common_prefix[1] and group.common_prefix[1].id or "?"
      local end_id = group.common_ancestor_id or "?"
      local note = group.role == "primary" and "inherited/referenced once (primary lineage)"
        or "structured reference (secondary group)"
      table.insert(
        lines,
        string.format(
          "    Common prefix: %s..%s (%d entries) — %s",
          start_id,
          end_id,
          group.common_prefix_length,
          note
        )
      )
    else
      table.insert(lines, "    Strategy: handoff (no shared prefix with other sources)")
    end

    for _, src in ipairs(group.sources or {}) do
      local comp = comp_by_key[src.key]
      local ws_label = comp and string.format("%s · %s", comp.workspace_name, comp.branch) or ""
      local suffix_len = group.suffixes and group.suffixes[src.key] and #group.suffixes[src.key]
        or 0
      local extra = {}
      if src.materialized then
        table.insert(extra, string.format("%d suffix entries", suffix_len))
      end
      if src.cutoff_entry_id then
        table.insert(extra, "cutoff:" .. src.cutoff_entry_id)
      end
      if comp and #(comp.attachments or {}) > 0 then
        table.insert(extra, string.format("%d att", #comp.attachments))
      end
      local extra_str = #extra > 0 and (" (" .. table.concat(extra, ", ") .. ")") or ""
      table.insert(
        lines,
        string.format("    - %s  [%s]%s", comp and comp.label or src.thread_id, ws_label, extra_str)
      )
    end
  end
end

local function append_comparison_view(lines, st)
  if st.show_comparison == false then
    table.insert(lines, "Comparison First: [hidden — press v to show]")
    return
  end

  local comp = st.comparison
  table.insert(lines, "Comparison First (v toggle — inspect before summary generation):")
  if not comp or #(comp.sources or {}) == 0 then
    table.insert(lines, "  (no source comparison data)")
    return
  end

  for _, item in ipairs(comp.sources) do
    table.insert(
      lines,
      string.format("  [%d] %s  (%s)", item.index, item.label, item.strategy_label)
    )
    if #(item.conclusions or {}) == 0 then
      table.insert(lines, "      Suffix conclusion: (no post-prefix conclusions recorded)")
    else
      for _, c in ipairs(item.conclusions) do
        table.insert(lines, "      Suffix conclusion: " .. c)
      end
    end
    local ev_str = #(item.evidence_paths or {}) > 0 and table.concat(item.evidence_paths, ", ")
      or "(none)"
    table.insert(lines, "      Evidence paths:    " .. ev_str)
    if #(item.attachments or {}) > 0 then
      local att_labels = {}
      for _, att in ipairs(item.attachments) do
        table.insert(att_labels, format_attachment_summary(att))
      end
      table.insert(lines, "      Attachments:       " .. table.concat(att_labels, "; "))
    end
  end

  local conflicts = comp.conflicts or {}
  table.insert(lines, "")
  if #conflicts == 0 then
    table.insert(lines, "  Conflicting Claims: (none detected automatically)")
  else
    table.insert(
      lines,
      string.format("  Conflicting Claims (%s):", merge_format.PENDING_DECISION_LABEL)
    )
    for idx, cf in ipairs(conflicts) do
      table.insert(
        lines,
        string.format(
          "    Conflict %d (%s) [%s]:",
          idx,
          tostring(cf.topic or "disagreement"),
          cf.status_label or merge_format.PENDING_DECISION_LABEL
        )
      )
      table.insert(
        lines,
        string.format(
          "      Source A (%s): %s",
          tostring(cf.source_a.label),
          tostring(cf.source_a.conclusion)
        )
      )
      table.insert(
        lines,
        string.format(
          "      Source B (%s): %s",
          tostring(cf.source_b.label),
          tostring(cf.source_b.conclusion)
        )
      )
      local ev = #(cf.evidence_paths or {}) > 0 and table.concat(cf.evidence_paths, ", ")
        or "(none)"
      table.insert(lines, "      Evidence paths: " .. ev)
    end
  end
end

local function render_step2(st)
  local lines = step_header_lines(2)
  local count = st.validation and #(st.validation.source_refs or st.validation.sources or {}) or 0
  table.insert(
    lines,
    string.format("Step 2 · Lineage Grouping, Comparison & Target (%d sources):", count)
  )
  table.insert(lines, "")

  append_lineage_groups(lines, st)
  table.insert(lines, "")
  append_comparison_view(lines, st)
  table.insert(lines, "")
  table.insert(lines, string.rep("─", 78))
  table.insert(lines, "Strategy: " .. M.format_strategy_label(st.lineage_analysis))
  table.insert(lines, M.format_target_line(st))
  table.insert(lines, "Model (M): " .. M.format_model_label(st.provider, st.model))
  table.insert(lines, "Thinking (T): " .. tostring(st.thinking or "(default)"))
  table.insert(lines, "")
  if st.notice then
    table.insert(lines, "WARNING: " .. st.notice)
    table.insert(lines, "")
  end
  table.insert(
    lines,
    "Keys: v toggle comparison · w target workspace · M model · T thinking · b/<BS> prev step"
      .. " · Enter generate summary · q/Esc cancel"
  )
  return {
    lines = lines,
    winbar = M.step_winbar(2),
    row_meta = {},
    selectable_rows = {},
  }
end

local function render_step3(st)
  local lines = step_header_lines(3)
  table.insert(lines, "Step 3 · Three-Part Summary Preview, Edit & Confirm:")
  table.insert(lines, M.format_target_line(st))
  table.insert(
    lines,
    string.format(
      "Model: %s · Thinking: %s · Strategy: %s",
      M.format_model_label(st.provider, st.model),
      tostring(st.thinking or "(default)"),
      M.format_strategy_short(st.lineage_analysis)
    )
  )
  table.insert(lines, "Source: " .. M.format_summary_source_label(st))
  table.insert(lines, "Result Thread opens as `idle` (no automatic Agent turn).")
  table.insert(lines, string.rep("─", 78))

  for _, line in ipairs(vim.split(st.summary_text or "", "\n", { plain = true })) do
    table.insert(lines, line)
  end

  table.insert(lines, string.rep("─", 78))
  if st.notice then
    table.insert(lines, "WARNING: " .. st.notice)
  end
  table.insert(
    lines,
    "Keys: e edit · M model · T thinking · Enter confirm · b/<BS> prev step · q/Esc cancel"
  )
  return {
    lines = lines,
    winbar = M.step_winbar(3),
    row_meta = {},
    selectable_rows = {},
  }
end

local STEP_RENDERERS = {
  [1] = render_step1,
  [2] = render_step2,
  [3] = render_step3,
}

---@class PideMergeStepRender
---@field lines string[]
---@field winbar string
---@field row_meta table<integer, table>
---@field selectable_rows integer[]

---@param step integer
---@param st table
---@return PideMergeStepRender
function M.render_step(step, st)
  local fn = STEP_RENDERERS[step] or render_step1
  return fn(st)
end

return M
