--- Leaf UI action table configured once by the L4 composition root.
local util = require("pide.util")

local M = {}

---@alias PideUiActionName
---| "open_more_menu"
---| "open_model_picker"
---| "open_merge"
---| "toggle_comments"
---| "format_comments_badge"
---| "format_pr_badge"
---| "save_active_comment_editor"
---| "save_active_merge_editor"
---| "save_active_pr_editor"
---| "open_pr_status"
---| "save_active_review_editor"

---@class PideUiActions
---@field open_more_menu? fun(thread_id?: string): any
---@field open_model_picker? fun(thread_id?: string): any
---@field open_merge? fun(): any
---@field toggle_comments? fun(): any
---@field format_comments_badge? fun(th: table): string
---@field format_pr_badge? fun(ws_id: string): string
---@field save_active_comment_editor? fun(): boolean
---@field save_active_merge_editor? fun(): boolean
---@field save_active_pr_editor? fun(): boolean
---@field open_pr_status? fun(ws_id?: string): any
---@field save_active_review_editor? fun(): boolean

local ALLOWED_FIELDS = {
  open_more_menu = true,
  open_model_picker = true,
  open_merge = true,
  toggle_comments = true,
  format_comments_badge = true,
  format_pr_badge = true,
  save_active_comment_editor = true,
  save_active_merge_editor = true,
  save_active_pr_editor = true,
  open_pr_status = true,
  save_active_review_editor = true,
}

---@type PideUiActions
local actions = {}

---@param spec? PideUiActions
function M.configure(spec)
  local next_actions = {}
  if type(spec) == "table" then
    for k, v in pairs(spec) do
      if not ALLOWED_FIELDS[k] then
        util.notify("Unknown UI action ignored: " .. tostring(k), vim.log.levels.WARN)
      elseif type(v) == "function" then
        next_actions[k] = v
      end
    end
  end
  actions = next_actions
end

---@param name PideUiActionName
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

---@param name PideUiActionName
---@return function|nil
function M.get(name)
  return actions[name]
end

function M.reset()
  actions = {}
end

return M
