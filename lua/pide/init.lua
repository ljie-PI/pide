--- Top-level configuration and entrypoint for pide.nvim.
local M = {}

local defaults = {
  agent = {
    command = { "pi" },
    provider = nil,
    model = nil,
    thinking = nil,
    models = nil,
  },
  keys = {
    prefix = "<leader>a",
    send_key = "<C-CR>",
    composer_send_fallback = "<C-x><CR>",
  },
}

M.config = vim.deepcopy(defaults)

---@param command string|string[]|nil
---@return string[]
function M.normalize_command(command)
  if type(command) == "string" then
    return { command }
  end
  if type(command) == "table" then
    return vim.deepcopy(command)
  end
  return {}
end

---@param opts? table
---@return table
function M.setup(opts)
  local merged = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts or {})
  merged.agent.command = M.normalize_command(merged.agent.command)
  M.config = merged
  require("pide.tabline").enable()
  local keys = require("pide.keys")
  keys.setup(merged.keys)
  keys.register_action("t", function()
    require("pide.thread_tree").open()
  end)
  local menus = require("pide.menus")
  menus.register_action("fork", function(ctx)
    local tabline = require("pide.tabline")
    local util = require("pide.util")
    local th = tabline.resolve_active_thread({ thread_id = ctx and ctx.thread_id or nil })
    if not th then
      util.notify("No active Thread to fork", vim.log.levels.WARN)
      return
    end
    local child, err = require("pide.thread").fork(th.id)
    if not child then
      util.notify("Fork failed: " .. tostring(err), vim.log.levels.WARN)
      return
    end
    tabline.open_thread(child.id)
  end)
  menus.register_action("thread_tree", function(ctx)
    require("pide.thread_tree").open({ thread_id = ctx and ctx.thread_id or nil })
  end)
  return M.config
end

return M
