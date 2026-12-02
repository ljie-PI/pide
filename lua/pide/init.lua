--- Top-level configuration and entrypoint for pide.nvim.
local M = {}

local defaults = {
  agent = {
    command = { "pi" },
    provider = nil,
    model = nil,
    thinking = nil,
  },
  keys = {
    send_key = "<C-CR>",
    composer_send_fallback = "<C-x><CR>",
  },
}

M.config = vim.deepcopy(defaults)

---@param opts? table
---@return table
function M.setup(opts)
  local merged = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts or {})
  if type(merged.agent.command) == "string" then
    merged.agent.command = { merged.agent.command }
  end
  M.config = merged
  return M.config
end

return M
