--- Pure Step 1/2/3 rendering helpers for the Handoff Merge wizard (`pide://merge`).
local workspace = require("pide.workspace")

local M = {}

M.BANNER =
  "Context-only Handoff Merge: merges Thread context only — never merges or moves source code."

local STEP_WINBARS = {
  [1] = " pide://merge · [1 Select Sources]  2 Target & Config  3 Summary & Confirm"
    .. " · Space toggle · Enter next · q cancel ",
  [2] = " pide://merge · 1 Select Sources  [2 Target & Config]  3 Summary & Confirm"
    .. " · w target · M model · T thinking · b prev step · Enter next · q cancel ",
  [3] = " pide://merge · 1 Select Sources  2 Target & Config  [3 Summary & Confirm]"
    .. " · e edit · Enter confirm · b prev step · q cancel ",
}

local STEP_BARS = {
  [1] = "[1 Select Sources] -> 2 Target & Config -> 3 Summary & Confirm",
  [2] = "1 Select Sources -> [2 Target & Config] -> 3 Summary & Confirm",
  [3] = "1 Select Sources -> 2 Target & Config -> [3 Summary & Confirm]",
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
    "Handoff Merge · " .. (STEP_BARS[step] or STEP_BARS[1]),
    "! " .. M.BANNER,
    string.rep("─", 78),
  }
end

local function render_step1(st)
  local lines = step_header_lines(1)
  local sources = st.sources or {}
  local row_to_thread = {}
  local selectable_rows = {}

  local count = 0
  for _, th in ipairs(sources) do
    if st.selected[th.id] then
      count = count + 1
    end
  end

  table.insert(
    lines,
    string.format(
      "Step 1 · Select at least 2 source Threads in this Project (%d selected):",
      count
    )
  )
  table.insert(lines, "")

  if #sources == 0 then
    table.insert(lines, "  (no Threads available in current Project)")
  else
    for _, th in ipairs(sources) do
      local ws = workspace.get(th.ws_id)
      local ws_label = ws and string.format("%s · %s", ws.name, ws.branch or "HEAD")
        or tostring(th.ws_id)
      local mark = st.selected[th.id] and "[x]" or "[ ]"
      local row = #lines + 1
      table.insert(
        lines,
        string.format(
          "  %s %s  [%s]  (%s, origin:%s, %d msgs)",
          mark,
          th.title or th.id,
          ws_label,
          th.status or "idle",
          th.origin or "new",
          #(th.messages or {})
        )
      )
      row_to_thread[row] = th.id
      table.insert(selectable_rows, row)
    end
  end

  table.insert(lines, "")
  if st.notice then
    table.insert(lines, "WARNING: " .. st.notice)
    table.insert(lines, "")
  end
  table.insert(lines, "Keys: j/k move · Space toggle · Enter next step · q/Esc cancel")
  return {
    lines = lines,
    winbar = M.step_winbar(1),
    row_to_thread = row_to_thread,
    selectable_rows = selectable_rows,
  }
end

local function render_step2(st)
  local lines = step_header_lines(2)
  local sources = st.validation and st.validation.sources or {}
  table.insert(lines, string.format("Step 2 · Target Workspace & Config (%d sources):", #sources))
  for _, th in ipairs(sources) do
    local ws = workspace.get(th.ws_id)
    local ws_label = ws and string.format("%s · %s", ws.name, ws.branch or "HEAD")
      or tostring(th.ws_id)
    table.insert(lines, string.format("  - %s  [%s]", th.title or th.id, ws_label))
  end

  table.insert(lines, "")
  table.insert(lines, "Strategy: Handoff — no fabricated shared history prefix")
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
    "Keys: w target workspace · M model · T thinking · b/<BS> prev step"
      .. " · Enter generate summary · q/Esc cancel"
  )
  return {
    lines = lines,
    winbar = M.step_winbar(2),
    row_to_thread = {},
    selectable_rows = {},
  }
end

local function render_step3(st)
  local lines = step_header_lines(3)
  table.insert(lines, "Step 3 · Summary Preview, Edit & Confirm:")
  table.insert(lines, M.format_target_line(st))
  table.insert(
    lines,
    string.format(
      "Model: %s · Thinking: %s · Strategy: handoff",
      M.format_model_label(st.provider, st.model),
      tostring(st.thinking or "(default)")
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
  table.insert(lines, "Keys: e edit · Enter confirm · b/<BS> prev step · q/Esc cancel")
  return {
    lines = lines,
    winbar = M.step_winbar(3),
    row_to_thread = {},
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
---@field row_to_thread table<integer, string>
---@field selectable_rows integer[]

---@param step integer
---@param st table
---@return PideMergeStepRender
function M.render_step(step, st)
  local fn = STEP_RENDERERS[step] or render_step1
  return fn(st)
end

return M
