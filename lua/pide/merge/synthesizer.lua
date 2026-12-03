--- Handoff summary synthesizer dispatching between Pi ephemeral and 7-section template adapters.
local merge_format = require("pide.merge.format")
local thread = require("pide.thread")

local M = {}

local DEFAULT_TIMEOUT_MS = 15000

local function non_empty(val)
  return type(val) == "string" and val ~= "" and val or nil
end

-- Map structured run_ephemeral reasons back to Merge's legacy fallback strings.
local function map_ephemeral_failure(res)
  if type(res) ~= "table" then
    return "summary synthesis failed"
  end
  if res.reason == "timeout" then
    return "summary synthesis timeout"
  end
  if res.reason == "cancelled" then
    return "summary synthesis cancelled"
  end
  if res.reason == "empty_output" then
    return "empty summary from Pi"
  end
  return res.error or "summary synthesis failed"
end

---@class PideMergeSummaryOpts
---@field provider? string
---@field model? string
---@field thinking? string
---@field timeout_ms? integer
---@field cwd? string
---@field command? string|string[]
---@field skip_pi? boolean

---@class PideMergeSummaryResult
---@field text string
---@field source "template"|"pi"
---@field fallback boolean
---@field fallback_reason string|nil
---@field metadata table

---@param bundle table
---@param fallback_reason? string
---@param template? table
---@return PideMergeSummaryResult
function M.synthesize_template(bundle, fallback_reason, template)
  local baseline = template or merge_format.build_template_summary(bundle)
  return {
    text = baseline.text,
    source = "template",
    fallback = fallback_reason ~= nil,
    fallback_reason = fallback_reason ~= nil and tostring(fallback_reason) or nil,
    metadata = baseline,
  }
end

---@param bundle table
---@param template? table
---@param opts? PideMergeSummaryOpts
---@return PideMergeSummaryResult|nil, string|nil
function M.synthesize_with_pi(bundle, template, opts)
  opts = opts or {}
  local baseline = template or merge_format.build_template_summary(bundle)
  local cwd = opts.cwd
    or (bundle.sources and bundle.sources[1] and bundle.sources[1].workspace_root)
    or vim.fn.getcwd()

  local res = thread.run_ephemeral({
    prompt = merge_format.build_synthesis_prompt(bundle, baseline),
    cwd = cwd,
    command = opts.command,
    provider = non_empty(opts.provider),
    model = non_empty(opts.model),
    thinking = non_empty(opts.thinking),
    timeout_ms = opts.timeout_ms or DEFAULT_TIMEOUT_MS,
  })
  if not res or not res.ok then
    return nil, map_ephemeral_failure(res)
  end

  local reply = vim.trim(res.text or "")
  if reply == "" then
    return nil, "empty summary from Pi"
  end
  if not merge_format.has_required_sections(reply) then
    return nil, "incomplete Pi summary sections"
  end

  local metadata = vim.deepcopy(baseline)
  metadata.included_summary = reply
  return {
    text = reply,
    source = "pi",
    fallback = false,
    fallback_reason = nil,
    metadata = metadata,
  },
    nil
end

---@param bundle table
---@param opts? PideMergeSummaryOpts
---@return PideMergeSummaryResult
function M.generate_summary(bundle, opts)
  opts = opts or {}
  local template = merge_format.build_template_summary(bundle)
  if opts.skip_pi then
    return M.synthesize_template(bundle, nil, template)
  end

  local result, err_reason = M.synthesize_with_pi(bundle, template, opts)
  if result then
    return result
  end
  return M.synthesize_template(bundle, err_reason or "summary synthesis failed", template)
end

return M
