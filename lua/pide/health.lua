--- `:checkhealth pide` verification for Neovim 0.12+, git, Pi CLI, and subagent provider.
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
  local process = require("pide.process")
  local command = config.normalize_command(config.get().agent.command)
  local plan, err = process.resolve_command(command)
  if plan then
    vim.health.ok(string.format("Pi agent command: %s", plan.display))
  else
    vim.health.warn(string.format("Pi agent executable not found: %s", tostring(err)))
  end

  local subagents = require("pide.subagents")
  local caps = subagents.capabilities()
  if not caps.available or caps.fallback_notice then
    vim.health.warn(
      caps.fallback_notice
        or string.format(
          "Subagent provider %q is unavailable (%s)",
          tostring(caps.provider),
          tostring(caps.reason or "unavailable")
        )
    )
  else
    vim.health.ok(string.format("Subagent provider: %s", tostring(caps.provider)))
  end
end

return M
