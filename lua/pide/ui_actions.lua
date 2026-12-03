--- Leaf UI action table configured once by the L4 composition root.
local util = require("pide.util")

local M = {}

---@class PideUiActions
---@field open_more_menu? fun(thread_id?: string): any
---@field open_model_picker? fun(thread_id?: string): any
---@field open_merge? fun(): any
---@field toggle_comments? fun(): any
---@field format_comments_badge? fun(th: table): string

local ALLOWED_FIELDS = {
  open_more_menu = true,
  open_model_picker = true,
  open_merge = true,
  toggle_comments = true,
  format_comments_badge = true,
}

---@type PideUiActions
local actions = {}

---@param spec? PideUiActions
function M.configure(spec)
  local next_actions = {}
  if type(spec) == "table" then
    for k, v in pairs(spec) do
      if ALLOWED_FIELDS[k] and type(v) == "function" then
        next_actions[k] = v
      end
    end
  end
  actions = next_actions
end

---@param name string
---@param ... any
---@return any
function M.invoke(name, ...)
  local fn = actions[name]
  if type(fn) ~= "function" then
    util.notify("UI action not configured: " .. tostring(name), vim.log.levels.WARN)
    return nil
  end
  return fn(...)
end

---@param name string
---@return function|nil
function M.get(name)
  return actions[name]
end

function M.reset()
  actions = {}
end

return M
