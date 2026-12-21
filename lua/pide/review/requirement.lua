--- Requirement discovery, protocol-noise filtering, UTF-8 truncation, and requirement diffing.
local run_store = require("pide.review.run_store")
local thread = require("pide.thread")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local trim_non_empty = run_store.trim_non_empty
local DEFAULT_SUMMARY_CHARS = 72
local STANDARDS_ONLY_NOTICE =
  "No requirement source found; degraded to Standards only (Spec axis skipped)."
local SYSTEM_UPDATE_TAGS = {
  run_result = true,
  background_result = true,
  plan_conflict = true,
  notice = true,
}

---@param text string|nil
---@param max_chars? integer
---@return string
function M.truncate_utf8(text, max_chars)
  local limit = tonumber(max_chars) or DEFAULT_SUMMARY_CHARS
  local collapsed = vim.trim(tostring(text or ""):gsub("[\r\n\t]+", " "):gsub("%s+", " "))
  if collapsed == "" or limit <= 0 then
    return ""
  end
  local char_count = vim.fn.strchars(collapsed)
  if char_count <= limit then
    return collapsed
  end
  if limit <= 3 then
    return string.rep(".", limit)
  end
  return vim.trim(vim.fn.strcharpart(collapsed, 0, limit - 3)) .. "..."
end

local function normalize_newlines(text)
  return (tostring(text or ""):gsub("\r\n", "\n"):gsub("\r", "\n"))
end

local function strip_fenced_protocol_blocks(text)
  local lines = vim.split(text, "\n", { plain = true })
  local out = {}
  local skipping = false
  local fence_len = 0

  for _, line in ipairs(lines) do
    if not skipping then
      local ticks, info = line:match("^%s*(```+)(.*)$")
      if ticks then
        local trimmed_info = vim.trim(info or ""):lower()
        local is_proto = trimmed_info == "pide-plan-patch"
          or trimmed_info == "json pide-plan-patch"
          or trimmed_info == "pide-review-findings"
          or trimmed_info == "json pide-review-findings"
        if is_proto then
          skipping = true
          fence_len = #ticks
        else
          table.insert(out, line)
        end
      else
        table.insert(out, line)
      end
    else
      local close_ticks = line:match("^%s*(```+)%s*$")
      if close_ticks and #close_ticks >= fence_len then
        skipping = false
        fence_len = 0
      end
    end
  end

  return table.concat(out, "\n")
end

local function strip_system_envelopes(text)
  local cleaned = text:gsub("<pide%-system%-updates[^>]*>.-</pide%-system%-updates>%s*", "")
  -- Also strip an unclosed envelope block if truncated.
  cleaned = cleaned:gsub("<pide%-system%-updates[^>]*>.*$", "")
  return cleaned
end

local function strip_plan_snapshot_header(text)
  local lines = vim.split(text, "\n", { plain = true })
  local idx = 1
  while idx <= #lines and vim.trim(lines[idx]) == "" do
    idx = idx + 1
  end
  if idx > #lines or not lines[idx]:match("^%[Plan rev=%d+%]") then
    return text
  end

  local proto_end = nil
  local blank_idx = nil
  for i = idx + 1, #lines do
    local line = lines[i]
    if line:match("^Plan patch protocol:") then
      proto_end = i
      break
    end
    if not blank_idx and vim.trim(line) == "" then
      blank_idx = i
    end
  end

  local start_after
  if proto_end then
    start_after = proto_end + 1
  elseif blank_idx then
    start_after = blank_idx + 1
  else
    return ""
  end

  while start_after <= #lines and vim.trim(lines[start_after]) == "" do
    start_after = start_after + 1
  end
  if start_after > #lines then
    return ""
  end

  local rest = {}
  for i = start_after, #lines do
    table.insert(rest, lines[i])
  end
  return table.concat(rest, "\n")
end

local function is_pure_slash_command(text)
  local lines = {}
  for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
    local t = vim.trim(line)
    if t ~= "" then
      table.insert(lines, t)
    end
  end
  if #lines == 0 then
    return true
  end
  for _, line in ipairs(lines) do
    if not vim.startswith(line, "/") then
      return false
    end
  end
  return true
end

local function is_protocol_or_noise(text)
  local trimmed = vim.trim(text)
  if trimmed == "" then
    return true
  end
  if is_pure_slash_command(trimmed) then
    return true
  end

  local lower = trimmed:lower()

  -- System update / queue headers that slipped outside XML tags.
  local sys_tag = trimmed:match("^%[(%a[%w_]*)%s*|")
  if vim.startswith(lower, "pide-system-keys:") or (sys_tag and SYSTEM_UPDATE_TAGS[sys_tag]) then
    return true
  end

  -- Plan patch protocol boilerplate.
  if
    vim.startswith(lower, "plan patch protocol:")
    or vim.startswith(lower, "plan patch rejected")
    or (
      lower:find("pide-plan-patch", 1, true) ~= nil
      and lower:find("expected_revision", 1, true) ~= nil
    )
  then
    return true
  end

  -- Tool instructions and reviewer system prompts.
  if
    vim.startswith(lower, "you are an independent read-only code reviewer")
    or vim.startswith(lower, "tool instructions:")
    or vim.startswith(lower, "## tool instructions")
    or vim.startswith(lower, "<tool-instructions")
    or vim.startswith(lower, "system instructions:")
    or vim.startswith(lower, "allowed tools:")
    or (trimmed:find("## Review Scope", 1, true) ~= nil and trimmed:find(
      "## Evidence Gate",
      1,
      true
    ) ~= nil)
    or trimmed:find("## Frozen Review Materialization", 1, true) ~= nil
  then
    return true
  end

  -- Prior review finding / rework packages and incremental re-review context.
  if
    vim.startswith(trimmed, "Rework requested for ReviewRun ")
    or vim.startswith(trimmed, "Fix review finding [")
    or trimmed:find("## Incremental Re-Review Context", 1, true) ~= nil
    or (trimmed:find("Review Run: ", 1, true) ~= nil and trimmed:find("Finding: ", 1, true) ~= nil)
    or (
      trimmed:find("ReviewRun ", 1, true) ~= nil
      and trimmed:find("Address the following open review finding", 1, true) ~= nil
    )
  then
    return true
  end

  return false
end

---@param raw any
---@return string|nil
function M.clean_candidate_text(raw)
  if type(raw) ~= "string" then
    return nil
  end
  local text = normalize_newlines(raw)
  text = strip_system_envelopes(text)
  text = strip_plan_snapshot_header(text)
  text = strip_fenced_protocol_blocks(text)
  -- Strip standalone Plan patch protocol footer lines if embedded.
  local kept = {}
  for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
    if not line:match("^%s*Plan patch protocol:") then
      table.insert(kept, line)
    end
  end
  text = vim.trim(table.concat(kept, "\n"))
  if text == "" or is_protocol_or_noise(text) then
    return nil
  end
  return text
end

local function format_plan_item_line(item)
  if type(item) ~= "table" then
    return nil
  end
  local title = trim_non_empty(item.title)
  local completion = trim_non_empty(item.completion)
  if not title and not completion then
    return nil
  end
  local status = trim_non_empty(item.status) or "pending"
  local id_part = trim_non_empty(item.id) and ("[" .. item.id .. "] ") or ""
  local line = string.format("- (%s) %s%s", status, id_part, title or "")
  if completion then
    line = line .. " | completion: " .. completion
  end
  return vim.trim(line)
end

---@param plan PidePlan|nil
---@return string|nil, string|nil
function M.format_plan_requirement(plan)
  if type(plan) ~= "table" then
    return nil, nil
  end
  local goal = trim_non_empty(plan.goal)
  local item_lines = {}
  for _, item in ipairs(plan.items or {}) do
    local line = format_plan_item_line(item)
    if line then
      table.insert(item_lines, line)
    end
  end
  local loose_lines = {}
  for _, item in ipairs(plan.loose or {}) do
    local line = format_plan_item_line(item)
    if line then
      table.insert(loose_lines, line)
    end
  end

  if not goal and #item_lines == 0 and #loose_lines == 0 then
    return nil, nil
  end

  local out = {}
  if goal then
    table.insert(out, "Goal: " .. goal)
  end
  if #item_lines > 0 then
    table.insert(out, "Items:")
    for _, l in ipairs(item_lines) do
      table.insert(out, l)
    end
  end
  if #loose_lines > 0 then
    table.insert(out, "Loose:")
    for _, l in ipairs(loose_lines) do
      table.insert(out, l)
    end
  end

  local summary_src = goal or item_lines[1] or loose_lines[1] or ""
  return table.concat(out, "\n"), summary_src
end

local function first_meaningful_line(text)
  for _, line in ipairs(vim.split(normalize_newlines(text), "\n", { plain = true })) do
    local t = vim.trim(line):gsub("^#+%s*", "")
    if t ~= "" then
      return t
    end
  end
  return text or ""
end

local function hash_revision(text)
  return "sha256-" .. vim.fn.sha256(text):sub(1, 12)
end

local function resolve_workspace(opts)
  if type(opts.ws) == "table" then
    return opts.ws, nil
  end
  if opts.ws_id ~= nil then
    local ws = workspace.get(opts.ws_id)
    if not ws then
      return nil, "unknown workspace: " .. tostring(opts.ws_id)
    end
    return ws, nil
  end
  return workspace.current(), nil
end

local function resolve_scoped_thread(ws, opts)
  local function same_ws(candidate)
    if type(candidate) == "string" then
      candidate = thread.get(candidate)
    end
    if type(candidate) ~= "table" then
      return nil
    end
    if ws and candidate.ws_id ~= ws.id then
      return nil
    end
    return candidate
  end

  if type(opts.thread) == "table" then
    return same_ws(opts.thread)
  end
  if opts.target_thread_id ~= nil and opts.target_thread_id ~= false then
    local tid = trim_non_empty(opts.target_thread_id)
    return tid and same_ws(tid) or nil
  end
  if opts.thread_id ~= nil then
    if opts.thread_id == false then
      return nil
    end
    local tid = trim_non_empty(opts.thread_id)
    return tid and same_ws(tid) or nil
  end
  local active_id = ui.active_thread_id()
  return active_id and same_ws(active_id) or nil
end

local function find_readable_plan_doc_path(ws, th)
  if not ws or not th then
    return nil, nil
  end
  local abs_path, rel_path = thread.plan_doc_path(th.id)
  if not abs_path or not rel_path then
    return nil, nil
  end
  if not util.is_path_within(abs_path, ws.root) then
    return nil, nil
  end
  if vim.fn.filereadable(abs_path) ~= 1 then
    return nil, nil
  end
  return abs_path, rel_path
end

local function readable_plan_doc(ws, th)
  local abs_path, rel_path = find_readable_plan_doc_path(ws, th)
  if not abs_path then
    return nil, nil
  end
  local raw = workspace.read_file(abs_path)
  local cleaned = M.clean_candidate_text(raw)
  if not cleaned then
    return nil, nil
  end
  return cleaned, rel_path
end

local function find_first_valid_user_message(th)
  if not th or type(th.messages) ~= "table" then
    return nil, nil
  end
  for _, msg in ipairs(th.messages) do
    if type(msg) == "table" and msg.role == "user" then
      local is_review_origin = msg.rework ~= nil
        or (type(msg.origin) == "table" and msg.origin.domain == "review")
      if not is_review_origin then
        local cleaned = M.clean_candidate_text(msg.text)
        if cleaned then
          return cleaned, msg
        end
      end
    end
  end
  return nil, nil
end

local function build_result(spec)
  return {
    axes = spec.axes,
    requirement = spec.requirement,
    requirement_text = spec.requirement_text,
    source = spec.source,
    degraded = spec.degraded == true,
    notice = spec.notice,
    summary = spec.summary,
  }
end

---@alias PideRequirementSource
---| "explicit"
---| "input"
---| "plan"
---| "plan_doc"
---| "workspace_prompt"
---| "thread_prompt"
---| "thread_handoff"
---| "disabled"
---| "standards_only"

---@class PideRequirementResolution
---@field axes PideReviewAxes
---@field requirement PideReviewRequirement|nil
---@field requirement_text string|nil
---@field source PideRequirementSource
---@field degraded boolean
---@field notice string|nil
---@field summary string|nil

---@class PideRequirementFallbackOpts
---@field ws? table
---@field ws_id? string
---@field thread? table
---@field thread_id? string|false
---@field target_thread_id? string|false
---@field axes? PideReviewAxes
---@field requirement? PideReviewRequirement|false|nil
---@field requirement_text? string|nil

local function resolve_explicit_or_input(axes, opts)
  if not axes.spec then
    return build_result({
      axes = axes,
      requirement = nil,
      requirement_text = nil,
      source = "disabled",
      degraded = false,
      notice = nil,
      summary = nil,
    }),
      nil
  end

  local skip_discovery = opts.requirement == false
  if opts.requirement ~= nil and not skip_discovery then
    local req, req_err = run_store.validate_requirement(opts.requirement, true)
    if not req then
      return nil, req_err
    end
    local req_text = trim_non_empty(opts.requirement_text)
    local summary_src = req.ref
    if req.revision then
      summary_src = summary_src .. " (" .. req.revision .. ")"
    end
    return build_result({
      axes = axes,
      requirement = req,
      requirement_text = req_text,
      source = "explicit",
      degraded = false,
      notice = nil,
      summary = M.truncate_utf8(summary_src, DEFAULT_SUMMARY_CHARS),
    }),
      nil
  end

  if not skip_discovery then
    local input_text = trim_non_empty(opts.requirement_text)
    if input_text then
      local ref_label = M.truncate_utf8(first_meaningful_line(input_text), DEFAULT_SUMMARY_CHARS)
      return build_result({
        axes = axes,
        requirement = {
          kind = "dispatch",
          ref = ref_label,
          revision = hash_revision(input_text),
        },
        requirement_text = input_text,
        source = "input",
        degraded = false,
        notice = nil,
        summary = ref_label,
      }),
        nil
    end
  end

  return nil, nil
end

local function resolve_from_thread_plan(ws, th, axes)
  if not th then
    return nil
  end

  local plan = thread.get_plan(th.id)
  local plan_text, summary_src = M.format_plan_requirement(plan)
  if plan_text then
    local _, doc_path = find_readable_plan_doc_path(ws, th)
    local rev = "rev-" .. tostring(plan.revision or 1)
    return build_result({
      axes = axes,
      requirement = {
        kind = "plan",
        ref = "plan:" .. th.id,
        path = doc_path,
        revision = rev,
      },
      requirement_text = plan_text,
      source = "plan",
      degraded = false,
      notice = nil,
      summary = M.truncate_utf8(summary_src, DEFAULT_SUMMARY_CHARS),
    })
  end

  local doc_text, rel_path = readable_plan_doc(ws, th)
  if doc_text and rel_path then
    local rev = hash_revision(doc_text)
    return build_result({
      axes = axes,
      requirement = {
        kind = "plan",
        ref = rel_path,
        path = rel_path,
        revision = rev,
      },
      requirement_text = doc_text,
      source = "plan_doc",
      degraded = false,
      notice = nil,
      summary = M.truncate_utf8(first_meaningful_line(doc_text), DEFAULT_SUMMARY_CHARS),
    })
  end

  return nil
end

local function resolve_from_text_sources(ws, th, axes)
  if ws then
    local ws_prompt = M.clean_candidate_text(ws.initial_prompt)
    if ws_prompt then
      return build_result({
        axes = axes,
        requirement = {
          kind = "dispatch",
          ref = "workspace:" .. ws.id,
          revision = hash_revision(ws_prompt),
        },
        requirement_text = ws_prompt,
        source = "workspace_prompt",
        degraded = false,
        notice = nil,
        summary = M.truncate_utf8(first_meaningful_line(ws_prompt), DEFAULT_SUMMARY_CHARS),
      })
    end
  end

  if th then
    local user_text, msg = find_first_valid_user_message(th)
    if user_text then
      local rev = trim_non_empty(msg and msg.entry_id) or hash_revision(user_text)
      return build_result({
        axes = axes,
        requirement = {
          kind = "dispatch",
          ref = "thread:" .. th.id,
          revision = rev,
        },
        requirement_text = user_text,
        source = "thread_prompt",
        degraded = false,
        notice = nil,
        summary = M.truncate_utf8(first_meaningful_line(user_text), DEFAULT_SUMMARY_CHARS),
      })
    end

    local handoff_text = M.clean_candidate_text(th.included_summary)
      or M.clean_candidate_text(th.handoff_context)
    if handoff_text then
      return build_result({
        axes = axes,
        requirement = {
          kind = "dispatch",
          ref = "handoff:" .. th.id,
          revision = hash_revision(handoff_text),
        },
        requirement_text = handoff_text,
        source = "thread_handoff",
        degraded = false,
        notice = nil,
        summary = M.truncate_utf8(first_meaningful_line(handoff_text), DEFAULT_SUMMARY_CHARS),
      })
    end
  end

  return nil
end

---@param opts? PideRequirementFallbackOpts
---@return PideRequirementResolution|nil, string|nil
function M.resolve_requirement_fallback(opts)
  opts = opts or {}
  if type(opts) ~= "table" then
    return nil, "requirement resolution options must be a table"
  end

  local axes, axes_err = run_store.validate_axes(opts.axes)
  if not axes then
    return nil, axes_err
  end

  local direct, direct_err = resolve_explicit_or_input(axes, opts)
  if direct or direct_err then
    return direct, direct_err
  end

  local ws, ws_err = resolve_workspace(opts)
  if ws_err then
    return nil, ws_err
  end

  if opts.requirement ~= false then
    local th = resolve_scoped_thread(ws, opts)
    local discovered = resolve_from_thread_plan(ws, th, axes)
      or resolve_from_text_sources(ws, th, axes)
    if discovered then
      return discovered, nil
    end
  end

  if axes.standards then
    return build_result({
      axes = { standards = true, spec = false },
      requirement = nil,
      requirement_text = nil,
      source = "standards_only",
      degraded = true,
      notice = STANDARDS_ONLY_NOTICE,
      summary = "Standards only",
    }),
      nil
  end

  return nil,
    "Spec-axis review requires a requirement source"
      .. " (provide requirement, requirement_text, or enable Standards axis)"
end

local function format_req_label(req, text)
  if type(req) == "table" and trim_non_empty(req.ref) then
    local parts = { tostring(req.kind or "dispatch") .. ":" .. tostring(req.ref) }
    if trim_non_empty(req.revision) then
      table.insert(parts, "@" .. req.revision)
    end
    return table.concat(parts, "")
  end
  local cleaned = trim_non_empty(text)
  if cleaned then
    return M.truncate_utf8(first_meaningful_line(cleaned), 48)
  end
  return "(none / Standards only)"
end

---@class PideRequirementDiff
---@field changed boolean
---@field summary string
---@field lines string[]

---@param prior_req PideReviewRequirement|nil
---@param prior_text string|nil
---@param next_req PideReviewRequirement|nil
---@param next_text string|nil
---@return PideRequirementDiff
function M.diff_requirements(prior_req, prior_text, next_req, next_text)
  local p_kind = type(prior_req) == "table" and trim_non_empty(prior_req.kind) or nil
  local n_kind = type(next_req) == "table" and trim_non_empty(next_req.kind) or nil
  local p_ref = type(prior_req) == "table" and trim_non_empty(prior_req.ref) or nil
  local n_ref = type(next_req) == "table" and trim_non_empty(next_req.ref) or nil
  local p_path = type(prior_req) == "table" and trim_non_empty(prior_req.path) or nil
  local n_path = type(next_req) == "table" and trim_non_empty(next_req.path) or nil
  local p_rev = type(prior_req) == "table" and trim_non_empty(prior_req.revision) or nil
  local n_rev = type(next_req) == "table" and trim_non_empty(next_req.revision) or nil
  local p_text = trim_non_empty(prior_text)
  local n_text = trim_non_empty(next_text)

  local changed = p_kind ~= n_kind
    or p_ref ~= n_ref
    or p_path ~= n_path
    or p_rev ~= n_rev
    or p_text ~= n_text

  local prior_label = format_req_label(prior_req, p_text)
  local next_label = format_req_label(next_req, n_text)
  if not changed then
    return {
      changed = false,
      summary = "unchanged (" .. prior_label .. ")",
      lines = { "Requirement unchanged: " .. prior_label },
    }
  end

  local lines = {
    "Requirement changed:",
    "  - before: " .. prior_label,
    "  + after:  " .. next_label,
  }
  if p_text ~= n_text then
    if p_text then
      table.insert(lines, "  - text:   " .. M.truncate_utf8(p_text, 64))
    end
    if n_text then
      table.insert(lines, "  + text:   " .. M.truncate_utf8(n_text, 64))
    end
  end
  return {
    changed = true,
    summary = string.format("changed: %s -> %s", prior_label, next_label),
    lines = lines,
  }
end

return M
