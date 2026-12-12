--- Public PR orchestration facade (rank 50 closed domain; L4 entry points call only this module).
local pr_body = require("pide.pr.body")
local pr_gh = require("pide.pr.gh")
local pr_preflight = require("pide.pr.preflight")
local util = require("pide.util")

local M = {}

local NOT_IMPLEMENTED = "pr_submit_not_implemented"
local UNAUTHORIZED = "pr_submit_unauthorized"
local settings = nil

---@param opts? table
---@return table
function M.setup(opts)
  settings = type(opts) == "table" and vim.deepcopy(opts) or {}
  return vim.deepcopy(settings)
end

function M.reset()
  settings = nil
  pr_gh.reset()
end

---@param fn (fun(args: string[], opts: PideGhRunOpts): table)|nil
function M.set_gh_runner(fn)
  pr_gh.set_runner(fn)
end

---@param ws_id? string
---@param opts? PidePrPreflightOpts
---@return PidePrPreflightResult
function M.preflight(ws_id, opts)
  return pr_preflight.run(ws_id, opts)
end

---@param ws_id? string
---@param opts? PidePrComposeOpts
---@return PidePrComposeResult|nil, string|nil
function M.compose(ws_id, opts)
  return pr_body.compose(ws_id, opts)
end

---@class PidePrSubmitOpts
---@field title? string
---@field body? string
---@field draft? boolean
---@field authorized? boolean

---@class PidePrSubmitResult
---@field url? string
---@field compare_url? string
---@field error? string

---@param _ws_id? string
---@param opts? PidePrSubmitOpts
---@return PidePrSubmitResult, string
function M.submit(_ws_id, opts)
  if type(opts) ~= "table" or opts.authorized ~= true then
    return { error = UNAUTHORIZED }, UNAUTHORIZED
  end
  return { error = NOT_IMPLEMENTED }, NOT_IMPLEMENTED
end

---@class PidePrCreateOpts
---@field ws_id? string
---@field base_ref? string
---@field media? string[]
---@field extra_evidence? string|string[]
---@field ephemeral_runner? fun(opts: table): table
---@field silent? boolean

---@param opts? PidePrCreateOpts
---@return { preflight: PidePrPreflightResult, draft?: PidePrComposeResult }|nil, string|nil
function M.create(opts)
  opts = opts or {}
  local pf = M.preflight(opts.ws_id, { base_ref = opts.base_ref })
  if not pf.ok then
    local reason = table.concat(pf.blockers, ", ")
    if not opts.silent then
      util.notify("PR preflight blocked: " .. reason, vim.log.levels.WARN)
    end
    return { preflight = pf }, reason
  end

  local draft, err = M.compose(opts.ws_id, {
    base_ref = pf.base_ref,
    head_ref = pf.head_ref,
    media = opts.media,
    extra_evidence = opts.extra_evidence,
    ephemeral_runner = opts.ephemeral_runner,
  })
  if not draft then
    if not opts.silent then
      util.notify("PR compose failed: " .. tostring(err), vim.log.levels.WARN)
    end
    return { preflight = pf }, err
  end

  if not opts.silent then
    local suffix = #pf.warnings > 0 and (" (warnings: " .. table.concat(pf.warnings, ", ") .. ")")
      or ""
    util.notify("PR draft ready: " .. draft.title .. suffix, vim.log.levels.INFO)
  end
  return { preflight = pf, draft = draft }, nil
end

return M
