--- L0 default configuration and read-only configuration view for pide.nvim.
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

local current = vim.deepcopy(defaults)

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

---@return table
function M.get()
  return current
end

---@param opts? table
---@return table
function M.apply(opts)
  local merged = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts or {})
  merged.agent.command = M.normalize_command(merged.agent.command)
  current = merged
  return current
end

---@return table
function M.reset()
  current = vim.deepcopy(defaults)
  return current
end

return M
