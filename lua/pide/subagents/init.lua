--- Public subagents orchestration facade (L1 rank 15; depends only on L0, workspace, background).
local config = require("pide.config")
local util = require("pide.util")

local M = {}

local NOT_IMPLEMENTED = "subagents_not_implemented"
local events = util.new_emitter()
local settings = nil

local function current_settings()
  return settings or config.get().subagents
end

---@param opts? table
---@return table
function M.setup(opts)
  if type(opts) == "table" then
    settings = vim.deepcopy(opts)
  else
    settings = vim.deepcopy(config.get().subagents)
  end
  return vim.deepcopy(settings)
end

---@param _task_package? table
---@param _opts? table
---@return nil, string
function M.spawn(_task_package, _opts)
  return nil, NOT_IMPLEMENTED
end

---@param _run_id? string
---@return table|nil
function M.get(_run_id)
  return nil
end

---@param _ws_id? string
---@return table[]
function M.list(_ws_id)
  return {}
end

---@param _ws_id? string
---@return table[]
function M.active_runs(_ws_id)
  return {}
end

---@param _run_id? string
---@return string|nil
function M.status(_run_id)
  return nil
end

---@param _run_id? string
---@param _text? string
---@return boolean, string
function M.steer(_run_id, _text)
  return false, NOT_IMPLEMENTED
end

---@param _run_id? string
---@return boolean, string
function M.interrupt(_run_id)
  return false, NOT_IMPLEMENTED
end

---@param _run_id? string
---@param _opts? table
---@return boolean, string
function M.stop(_run_id, _opts)
  return false, NOT_IMPLEMENTED
end

---@param _opts? table
---@return integer
function M.stop_all(_opts)
  return 0
end

---@param _run_id? string
---@return nil, string
function M.resume(_run_id)
  return nil, NOT_IMPLEMENTED
end

---@param _run_id? string
---@return table|nil
function M.result(_run_id)
  return nil
end

---@return table
function M.capabilities()
  local cfg = current_settings()
  return {
    provider = cfg.provider,
    available = false,
    core = {
      spawn = false,
      status = false,
      steer = false,
      stop = false,
      result = false,
      budget = false,
      limits = false,
      dedupe = false,
    },
    optional = {
      interrupt = false,
      resume = false,
      context_modes = {},
      worktree = false,
      tool_allowlist = false,
      fan_out = false,
    },
  }
end

---@param fn fun(ev: table)
---@return fun() unsubscribe
function M.on_event(fn)
  return events.on(fn)
end

function M.reset()
  events.clear()
  settings = nil
end

return M
