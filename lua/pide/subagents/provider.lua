--- Subagent provider contract, capability validation, and selection/fallback.
local config = require("pide.config")
local native = require("pide.subagents.native")
local util = require("pide.util")

local M = {}

local NATIVE_PROVIDER = "pide"

M.CORE_CAPABILITIES = {
  "spawn",
  "status",
  "stop",
  "result",
  "steer",
  "capabilities",
  "budget_limits",
  "dedupe_key",
}

local REQUIRED_METHODS = {
  "spawn",
  "status",
  "stop",
  "result",
  "steer",
  "capabilities",
}

-- Optional provider methods. `prepare(task_package, opts, ctx)` may pre-validate
-- and return `(run, start_fn, err)` so the facade can enqueue overflow runs with
-- full provider metadata; `spawn`-only D3 providers are queued by the facade too.
M.OPTIONAL_METHODS = {
  "interrupt",
  "resume",
  "prepare",
  "respond_ui",
  "pending_ui_request",
}

local providers = {
  [NATIVE_PROVIDER] = native,
}

local function unavailable_capabilities(name, reason, notice)
  local core = {}
  for _, key in ipairs(M.CORE_CAPABILITIES) do
    core[key] = false
  end
  return {
    provider = name,
    available = false,
    reason = reason,
    fallback_provider = NATIVE_PROVIDER,
    fallback_notice = notice,
    core = core,
    optional = {
      interrupt = false,
      resume = false,
      context_modes = {},
      worktree = false,
      tool_whitelist = false,
      fan_out = false,
    },
  }
end

local function build_fallback_notice(requested, reason)
  return string.format(
    "subagent provider %q is unavailable (%s); falling back to native provider %q",
    tostring(requested),
    tostring(reason),
    NATIVE_PROVIDER
  )
end

---@param impl table|nil
---@return boolean, string[]
function M.validate(impl)
  if type(impl) ~= "table" then
    return false, { "provider_not_registered" }
  end

  local missing = {}
  for _, method in ipairs(REQUIRED_METHODS) do
    if type(impl[method]) ~= "function" then
      table.insert(missing, "method:" .. method)
    end
  end
  for _, method in ipairs(M.OPTIONAL_METHODS) do
    if impl[method] ~= nil and type(impl[method]) ~= "function" then
      table.insert(missing, "method:" .. method)
    end
  end
  if #missing > 0 then
    return false, missing
  end

  local ok_caps, caps = pcall(impl.capabilities)
  if not ok_caps or type(caps) ~= "table" or type(caps.core) ~= "table" then
    return false, { "capabilities:invalid" }
  end

  for _, key in ipairs(M.CORE_CAPABILITIES) do
    if caps.core[key] ~= true then
      table.insert(missing, "core:" .. key)
    end
  end
  if #missing > 0 then
    return false, missing
  end

  return true, {}
end

---@param name string|nil
---@return table|nil, string|nil
function M.get(name)
  if type(name) ~= "string" or name == "" then
    return nil, "invalid provider name"
  end
  local impl = providers[name]
  local ok, missing = M.validate(impl)
  if not ok then
    return nil, table.concat(missing, ", ")
  end
  return impl, nil
end

---@param name? string
---@param settings? table
---@return table
function M.capabilities(name, settings)
  local cfg = settings or config.get().subagents
  local target = util.non_empty(name) or util.non_empty(cfg and cfg.provider) or NATIVE_PROVIDER
  local impl, err = M.get(target)
  if not impl then
    local reason = err or "provider_not_registered"
    local notice = target ~= NATIVE_PROVIDER and build_fallback_notice(target, reason) or nil
    return unavailable_capabilities(target, reason, notice)
  end
  local caps = vim.deepcopy(impl.capabilities())
  caps.provider = target
  caps.available = true
  return caps
end

---@param name? string
---@param settings? table
---@return table
function M.effective_capabilities(name, settings)
  local caps = M.capabilities(name, settings)
  if caps.available == false and util.non_empty(caps.fallback_provider) then
    local fb = M.capabilities(caps.fallback_provider, settings)
    fb.requested_provider = caps.provider
    fb.fallback = true
    fb.fallback_notice = caps.fallback_notice
    return fb
  end
  return caps
end

---@param opts? table
---@param settings? table
---@return table|nil, string|nil
function M.select(opts, settings)
  opts = opts or {}
  local cfg = settings or config.get().subagents
  local requested = util.non_empty(opts.provider)
    or util.non_empty(cfg and cfg.provider)
    or NATIVE_PROVIDER

  local impl, err = M.get(requested)
  if impl then
    return {
      name = requested,
      requested = requested,
      impl = impl,
      fallback = false,
      fallback_notice = nil,
    },
      nil
  end

  local fallback_impl, fallback_err = M.get(NATIVE_PROVIDER)
  if not fallback_impl then
    return nil, "no available subagent provider: " .. tostring(fallback_err)
  end

  local notice = build_fallback_notice(requested, err or "provider_not_registered")
  util.notify(notice, vim.log.levels.WARN)

  return {
    name = NATIVE_PROVIDER,
    requested = requested,
    impl = fallback_impl,
    fallback = true,
    fallback_notice = notice,
  },
    nil
end

function M.reset()
  providers = {
    [NATIVE_PROVIDER] = native,
  }
end

return M
