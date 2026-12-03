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
  require("pide.keys").setup(merged.keys)
  require("pide.comment_anchors").enable()
  require("pide.comment_dispatch").enable()
  require("pide.comment_relocate").enable()
  require("pide.comment_dock").enable()
  require("pide.review").enable()
  require("pide.views").set_comments_winbar_provider(function(th)
    return require("pide.comment_dock").winbar_segment(th)
  end)
  return M.config
end

return M
