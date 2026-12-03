--- `:checkhealth pide` verification for Neovim 0.12+, git, and Pi CLI availability.
local M = {}

function M.check()
  vim.health.start("pide.nvim")

  if vim.fn.has("nvim-0.12") == 1 then
    vim.health.ok("Neovim 0.12 or newer")
  else
    vim.health.error("pide.nvim requires Neovim 0.12 or newer")
  end

  if vim.fn.executable("git") == 1 then
    vim.health.ok("git executable found")
  else
    vim.health.error("git executable not found in PATH")
  end

  local config = require("pide.config")
  local command = config.normalize_command(config.get().agent.command)
  local executable = command[1]
  if executable and vim.fn.executable(executable) == 1 then
    vim.health.ok(string.format("Pi agent executable found: %s", executable))
  else
    vim.health.warn(
      string.format("Pi agent executable not found: %s", executable or "not configured")
    )
  end
end

return M
