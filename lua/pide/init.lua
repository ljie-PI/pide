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

local comments_winbar_unsub = nil

---@param opts? table
---@return table
function M.setup(opts)
  local merged = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts or {})
  merged.agent.command = M.normalize_command(merged.agent.command)
  M.config = merged
  local comments = require("pide.comments")
  local keys = require("pide.keys")
  local views = require("pide.views")

  require("pide.tabline").enable()
  keys.setup(merged.keys)
  require("pide.comment_anchors").enable()
  keys.register_action("c", function(ctx)
    require("pide.comment_float").open_at_cursor(ctx)
  end)
  views.set_comments_winbar_provider(function(th)
    if not th or not th.ws_id then
      return ""
    end
    local active = comments.list(th.ws_id, { include_dismissed = false })
    if #active == 0 then
      return ""
    end
    return string.format("Comments(%d)", #active)
  end)
  if comments_winbar_unsub then
    comments_winbar_unsub()
  end
  comments_winbar_unsub = comments.on_change(function()
    pcall(views.refresh_winbars)
  end)
  return M.config
end

return M
