local pide = require("pide")

local cmds = vim.api.nvim_get_commands({})
assert(cmds.Pide == nil, "legacy :Pide command must be removed")
assert(cmds.PideAsk == nil, "legacy :PideAsk command must be removed")
assert(cmds.PideSendSelection == nil, "legacy :PideSendSelection command must be removed")
assert(cmds.PideClose == nil, "legacy :PideClose command must be removed")
assert(cmds.PideSend ~= nil, ":PideSend command must be registered")

pide.setup({
  agent = {
    command = { "pi" },
    thinking = "medium",
  },
})

assert(pide.config.agent.command[1] == "pi", "default agent command should be pi")
assert(pide.config.agent.thinking == "medium", "setup should apply agent overrides")
assert(pide.config.keys.send_key == "<C-CR>", "default send_key must be <C-CR>")
assert(
  pide.config.keys.composer_send_fallback == "<C-x><CR>",
  "default fallback key must be <C-x><CR>"
)

local health = require("pide.health")
local reports = {}
local orig_health = vim.health
vim.health = {
  start = function(name)
    table.insert(reports, { kind = "start", msg = name })
  end,
  ok = function(msg)
    table.insert(reports, { kind = "ok", msg = msg })
  end,
  warn = function(msg)
    table.insert(reports, { kind = "warn", msg = msg })
  end,
  error = function(msg)
    table.insert(reports, { kind = "error", msg = msg })
  end,
}
local ok, err = pcall(health.check)
vim.health = orig_health
assert(ok, "health.check failed: " .. tostring(err))

local has_nvim = false
local has_git = false
local has_pi = false
for _, item in ipairs(reports) do
  if item.msg:find("Neovim 0.12", 1, true) then
    has_nvim = true
  elseif item.msg:find("git", 1, true) then
    has_git = true
  elseif item.msg:find("pi", 1, true) then
    has_pi = true
  end
end
assert(has_nvim, "health check must verify Neovim 0.12+")
assert(has_git, "health check must verify git")
assert(has_pi, "health check must verify pi")

-- Verify user docs stay synced with Phase 1 commands and omit deleted legacy commands.
local legacy_commands = {
  ":PideAsk",
  ":PideSendSelection",
  ":PideClose",
  "*:Pide*",
  "`:Pide`",
}
for _, doc_path in ipairs({ "README.md", "doc/pide.txt" }) do
  local raw = table.concat(vim.fn.readfile(doc_path), "\n")
  assert(raw:find(":PideSend", 1, true), doc_path .. " must document :PideSend")
  assert(raw:find(":PideReview", 1, true), doc_path .. " must document :PideReview")
  for _, legacy in ipairs(legacy_commands) do
    assert(
      not raw:find(legacy, 1, true),
      doc_path .. " must not document removed legacy command " .. legacy
    )
  end
end

print("pide.nvim smoke tests passed")
vim.cmd("qall!")
