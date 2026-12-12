--- Public background-command facade (L1 rank 12; depends only on L0 and workspace).
local config = require("pide.config")
local util = require("pide.util")

local M = {}

local NOT_IMPLEMENTED = "background_not_implemented"
local events = util.new_emitter()
local settings = nil

---@param opts? table
---@return table
function M.setup(opts)
  if type(opts) == "table" then
    settings = vim.deepcopy(opts)
  else
    settings = vim.deepcopy(config.get().background)
  end
  return vim.deepcopy(settings)
end

---@param _opts? table
---@return nil, string
function M.start(_opts)
  return nil, NOT_IMPLEMENTED
end

---@param _ws_id? string
---@return table[]
function M.list(_ws_id)
  return {}
end

---@param _ws_id? string
---@return table[]
function M.active_tasks(_ws_id)
  return {}
end

---@param _task_id? string
---@return table|nil
function M.get(_task_id)
  return nil
end

---@param _task_id? string
---@param _opts? table
---@return nil, string
function M.output(_task_id, _opts)
  return nil, NOT_IMPLEMENTED
end

---@param _task_id? string
---@param _opts? table
---@return boolean, string
function M.stop(_task_id, _opts)
  return false, NOT_IMPLEMENTED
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
