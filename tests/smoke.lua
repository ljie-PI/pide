local pide = require("pide")

local source = debug.getinfo(1, "S").source:gsub("^@", "")
local repo_root = vim.fn.fnamemodify(source, ":p:h:h")

local cmds = vim.api.nvim_get_commands({})
assert(cmds.PideSend ~= nil, ":PideSend command must be registered")
assert(cmds.PideRespondUi ~= nil, ":PideRespondUi command must be registered")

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
  info = function(msg)
    table.insert(reports, { kind = "info", msg = msg })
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

local lifecycle = require("pide.lifecycle")
local runner = lifecycle.new()
local order = {}
runner.register({
  name = "a",
  enable = function()
    table.insert(order, "en:a")
  end,
  reset = function()
    table.insert(order, "rs:a")
  end,
})
runner.register({
  name = "b",
  enable = function()
    table.insert(order, "en:b")
    error("boom-enable-b")
  end,
  reset = function()
    table.insert(order, "rs:b")
    error("boom-reset-b")
  end,
})
runner.register({
  name = "c",
  enable = function(cfg)
    table.insert(order, "en:c:" .. tostring(cfg.tag))
    error("boom-enable-c")
  end,
  reset = function()
    table.insert(order, "rs:c")
    error("boom-reset-c")
  end,
})
runner.register({
  name = "a",
  enable = function(cfg)
    table.insert(order, "en:a2:" .. tostring(cfg.tag))
  end,
  reset = function()
    table.insert(order, "rs:a2")
  end,
})
assert(#runner.list() == 3 and runner.list()[1] == "a" and runner.list()[3] == "c")
local ok_en, en_errs = runner.enable_all({ tag = "ok" })
assert(
  not ok_en
    and #en_errs == 2
    and en_errs[1]:find("boom-enable-b", 1, true)
    and en_errs[2]:find("boom-enable-c", 1, true)
)
local ok_rs, rs_errs = runner.reset_all()
assert(
  not ok_rs
    and #rs_errs == 2
    and rs_errs[1]:find("boom-reset-c", 1, true)
    and rs_errs[2]:find("boom-reset-b", 1, true)
)
assert(
  table.concat(order, ",") == "en:a2:ok,en:b,en:c:ok,rs:c,rs:b,rs:a2",
  "unexpected lifecycle order: " .. table.concat(order, ",")
)

local arch_guard = dofile(repo_root .. "/tests/arch_guard.lua")
arch_guard.run_self_tests()
arch_guard.run_guard(repo_root)

local suite_guard = dofile(repo_root .. "/tests/suite_guard.lua")
suite_guard.run_self_tests()
suite_guard.run_guard(repo_root)

print("pide.nvim smoke tests passed")
vim.cmd("qall!")
