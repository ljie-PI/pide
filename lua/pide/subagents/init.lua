--- Public subagents orchestration facade (L1 rank 15; depends only on L0, workspace, background).
---
--- Provider coexistence & D10 tool-naming avoidance constraint:
--- Main threads keep user extensions intact (including `pi-subagents`). If pide
--- ever exposes agent-facing dispatch tools to Pi, their names MUST avoid
--- `subagent*`, `contact_supervisor`, `structured_output`, and `bg_wait`, because
--- duplicate tool names collide with `pi-subagents` and cause Pi to refuse startup.
local budget = require("pide.subagents.budget")
local config = require("pide.config")
local detect = require("pide.subagents.detect")
local native = require("pide.subagents.native")
local provider = require("pide.subagents.provider")
local registry = require("pide.subagents.registry")

local M = {}

M.RESERVED_EXTERNAL_TOOL_PATTERNS = vim.deepcopy(detect.RESERVED_EXTERNAL_TOOL_PATTERNS)

local settings = nil

local function current_settings()
  return settings or config.get().subagents
end

local function resolve_run_provider(run_id)
  local run = registry.get(run_id)
  if not run then
    return nil, nil, "unknown run: " .. tostring(run_id)
  end
  local impl, err = provider.get(run.provider)
  if not impl then
    return run, nil, "bound provider unavailable: " .. tostring(err)
  end
  return run, impl, nil
end

---@param opts? table
---@return table
function M.setup(opts)
  local base = vim.deepcopy(config.get().subagents)
  if type(opts) == "table" then
    settings = vim.tbl_deep_extend("force", base, opts)
  else
    settings = base
  end
  return vim.deepcopy(settings)
end

---@param task_package table
---@param opts? table
---@return table|nil, string|nil
function M.spawn(task_package, opts)
  local cfg = current_settings()
  local selection, sel_err = provider.select(opts, cfg)
  if not selection then
    return nil, sel_err
  end
  return selection.impl.spawn(task_package, opts, {
    settings = cfg,
    fallback_notice = selection.fallback_notice,
    requested_provider = selection.requested,
  })
end

---@param run_id string|nil
---@return table|nil
function M.get(run_id)
  return registry.get(run_id)
end

---@param ws_id? string
---@return table[]
function M.list(ws_id)
  return registry.list(ws_id)
end

---@param ws_id? string
---@return table[]
function M.active_runs(ws_id)
  return registry.active_runs(ws_id)
end

---@param run_id string|nil
---@return string|nil
function M.status(run_id)
  local run, impl = resolve_run_provider(run_id)
  if not run then
    return nil
  end
  if impl then
    return impl.status(run.run_id)
  end
  return run.status
end

---@param run_id string|nil
---@param text string|nil
---@return boolean, string|nil
function M.steer(run_id, text)
  local run, impl, err = resolve_run_provider(run_id)
  if not impl then
    return false, err
  end
  return impl.steer(run.run_id, text)
end

---@param run_id string|nil
---@return boolean, string|nil
function M.interrupt(run_id)
  local run, impl, err = resolve_run_provider(run_id)
  if not impl then
    return false, err
  end
  if type(impl.interrupt) ~= "function" then
    return false, "interrupt_not_supported"
  end
  return impl.interrupt(run.run_id)
end

---@param run_id string|nil
---@param opts? table
---@return boolean, string|nil
function M.stop(run_id, opts)
  local run, impl, err = resolve_run_provider(run_id)
  if not impl then
    return false, err
  end
  return impl.stop(run.run_id, opts)
end

---@param opts? table
---@return integer
function M.stop_all(opts)
  opts = opts or {}
  local active = registry.active_runs(opts.ws_id)
  local count = 0
  for _, run in ipairs(active) do
    local impl = provider.get(run.provider)
    if impl and impl.stop(run.run_id, opts) then
      count = count + 1
    end
  end
  return count
end

---@param run_id string|nil
---@return table|nil, string|nil
function M.resume(run_id)
  local run, impl, err = resolve_run_provider(run_id)
  if not impl then
    return nil, err
  end
  if type(impl.resume) ~= "function" then
    return nil, "resume_not_supported"
  end
  return impl.resume(run.run_id)
end

---@param run_id string|nil
---@return table|nil
function M.result(run_id)
  local run, impl = resolve_run_provider(run_id)
  if not run then
    return nil
  end
  if impl then
    return impl.result(run.run_id)
  end
  return run.result and vim.deepcopy(run.result) or nil
end

---@param provider_name? string
---@return table
function M.capabilities(provider_name)
  return provider.capabilities(provider_name, current_settings())
end

---@param opts? table
---@return PidePiSubagentsDetection
function M.detect_pi_subagents(opts)
  return detect.detect(opts)
end

---@param tool_name any
---@return boolean
function M.is_external_delegation_tool(tool_name)
  return detect.is_external_delegation_tool(tool_name)
end

---@param fn fun(ev: table)
---@return fun() unsubscribe
function M.on_event(fn)
  return registry.on_event(fn)
end

function M.reset()
  M.stop_all()
  native.reset()
  budget.reset()
  provider.reset()
  registry.reset()
  settings = nil
end

return M
