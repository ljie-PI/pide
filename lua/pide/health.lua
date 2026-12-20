--- `:checkhealth pide` verification for Neovim 0.12+, git, Pi CLI, GitHub CLI (`gh`),
--- subagent provider, and `pi-subagents` coexistence.
local M = {}

---@param opts? { ws_root?: string, detect_opts?: table, gh_exepath?: fun(name: string): string }
function M.check(opts)
  opts = type(opts) == "table" and opts or {}
  local report_info = type(vim.health.info) == "function" and vim.health.info or vim.health.ok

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
  local pr = require("pide.pr")
  local process = require("pide.process")
  local subagents = require("pide.subagents")
  local thread = require("pide.thread")
  local workspace = require("pide.workspace")

  local cfg = config.get()
  local command = config.normalize_command(cfg.agent.command)
  local plan, err = process.resolve_command(command)
  if plan then
    vim.health.ok(string.format("Pi agent command: %s", plan.display))
  else
    vim.health.warn(string.format("Pi agent executable not found: %s", tostring(err)))
  end

  local gh_plan = process.resolve_command(
    { "gh" },
    type(opts.gh_exepath) == "function" and { exepath = opts.gh_exepath } or nil
  )
  local watch_interval_ms = type(cfg.pr) == "table" and tonumber(cfg.pr.watch_interval_ms) or 30000
  if not gh_plan then
    vim.health.warn(
      "GitHub CLI (gh) not found in PATH: PR status and Watch are unavailable "
        .. "(local Threads are unaffected)"
    )
  else
    local cached_pr = pr.get_cached_status()
    if cached_pr and cached_pr.error_kind == "unauthenticated" then
      vim.health.warn(
        string.format(
          "GitHub CLI (gh): %s (unauthenticated; run 'gh auth login' for PR status; "
            .. "local Threads are unaffected)",
          gh_plan.display
        )
      )
    else
      vim.health.ok(
        string.format(
          "GitHub CLI (gh): %s (PR status available; watch_interval_ms=%d)",
          gh_plan.display,
          watch_interval_ms
        )
      )
    end
  end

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

  local detected
  if type(opts.detect_opts) == "table" then
    detected = subagents.detect_pi_subagents(opts.detect_opts)
  else
    local ws = workspace.current()
    local ws_root = opts.ws_root or (ws and ws.root) or vim.fn.getcwd()
    local ws_runtime = ws and thread.workspace_pi_subagents_status(ws.id, { check_static = false })
      or nil
    detected = subagents.detect_pi_subagents({
      ws_root = ws_root,
      command = command,
      run_pi_list = plan ~= nil,
      previous = ws_runtime,
    })
  end

  local provider = cfg.subagents and cfg.subagents.provider or "pide"
  if detected.enabled then
    vim.health.ok(
      string.format(
        "pi-subagents extension: detected (sources: %s)",
        table.concat(detected.sources, ", ")
      )
    )
    report_info(
      string.format(
        "subagents provider coexistence: configured provider=%s; main threads keep user "
          .. "extensions intact and mark agent-invoked subagent calls as external delegation "
          .. "(excluded from pide lineage and queue.system)",
        tostring(provider)
      )
    )
  else
    report_info(
      string.format(
        "pi-subagents extension: not detected "
          .. "(configured provider=%s; main threads keep user extensions intact)",
        tostring(provider)
      )
    )
  end
end

return M
