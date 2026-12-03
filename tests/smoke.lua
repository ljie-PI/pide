local pide = require("pide")

local source = debug.getinfo(1, "S").source:gsub("^@", "")
local repo_root = vim.fn.fnamemodify(source, ":p:h:h")

local ASSERT_ALL_6_DOMAINS_CLOSED = false

-- Cleared in #61 (T02a): zero L0-L3 -> L4 edges remain.
local LEGACY_LAYER_ALLOWLIST = {}

-- Baseline intra-domain cycle back-edge; emptied in #46 (T08).
local LEGACY_INTRA_CYCLE_ALLOWLIST = {
  ["pide.thread_actions->pide.tabline"] = true,
}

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

local function assert_docs_match_phase1_commands()
  local forbidden = { ":PideAsk", ":PideSendSelection", ":PideClose" }

  for _, rel in ipairs({ "README.md", "doc/pide.txt" }) do
    local lines = vim.fn.readfile(repo_root .. "/" .. rel)
    local raw = table.concat(lines, "\n")
    assert(raw:find(":PideSend", 1, true), rel .. " must document :PideSend")
    assert(raw:find(":PideReview", 1, true), rel .. " must document :PideReview")

    for lnum, line in ipairs(lines) do
      for _, legacy in ipairs(forbidden) do
        assert(
          not line:find(legacy, 1, true),
          string.format("%s:%d must not document removed command %s", rel, lnum, legacy)
        )
      end
      assert(
        not (line:match(":Pide[^A-Za-z]") or line:match(":Pide$")),
        string.format("%s:%d must not document standalone removed :Pide command", rel, lnum)
      )
    end
  end
end

assert_docs_match_phase1_commands()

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
    error("boom-enable")
  end,
  reset = function()
    table.insert(order, "rs:b")
    error("boom-reset")
  end,
})
runner.register({
  name = "a",
  enable = function()
    table.insert(order, "en:a2")
  end,
  reset = function()
    table.insert(order, "rs:a2")
  end,
})
assert(#runner.list() == 2 and runner.list()[1] == "a" and runner.list()[2] == "b")
local ok_en, en_errs = runner.enable_all({})
assert(not ok_en and #en_errs == 1 and en_errs[1]:find("boom-enable", 1, true))
local ok_rs, rs_errs = runner.reset_all()
assert(not ok_rs and #rs_errs == 1 and rs_errs[1]:find("boom-reset", 1, true))
assert(order[1] == "en:a2" and order[2] == "rs:b" and order[3] == "rs:a2")

local arch_guard = dofile(repo_root .. "/tests/arch_guard.lua")
arch_guard.run_self_tests()
arch_guard.run_guard(repo_root, {
  assert_all_closed = ASSERT_ALL_6_DOMAINS_CLOSED,
  layer_allowlist = LEGACY_LAYER_ALLOWLIST,
  intra_cycle_allowlist = LEGACY_INTRA_CYCLE_ALLOWLIST,
})

print("pide.nvim smoke tests passed")
vim.cmd("qall!")
