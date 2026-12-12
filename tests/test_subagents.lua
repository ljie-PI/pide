local pide = require("pide")
local config = require("pide.config")
local subagents = require("pide.subagents")

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test("subagents facade exposes capabilities, read-only queries, stubs, and events", function()
  config.apply({})
  local cfg = subagents.setup()
  assert(cfg.provider == "pide" and cfg.max_depth == 2)

  local caps = subagents.capabilities()
  assert(caps.provider == "pide" and caps.available == false)
  assert(caps.core.spawn == false and caps.core.steer == false and caps.core.stop == false)
  assert(caps.optional.interrupt == false and caps.optional.resume == false)
  caps.provider = "mutated"
  assert(subagents.capabilities().provider == "pide", "capabilities must return a fresh table")

  subagents.setup({ provider = "pi-subagents" })
  assert(subagents.capabilities().provider == "pi-subagents")

  assert(subagents.get("run-1") == nil)
  assert(#subagents.list("ws-1") == 0)
  assert(#subagents.active_runs("ws-1") == 0)
  assert(subagents.status("run-1") == nil)
  assert(subagents.result("run-1") == nil)

  local run, spawn_err = subagents.spawn({ goal = "test" }, {})
  assert(run == nil and spawn_err == "subagents_not_implemented")

  local steered, steer_err = subagents.steer("run-1", "wrap up")
  assert(steered == false and steer_err == "subagents_not_implemented")

  local interrupted, intr_err = subagents.interrupt("run-1")
  assert(interrupted == false and intr_err == "subagents_not_implemented")

  local stopped, stop_err = subagents.stop("run-1")
  assert(stopped == false and stop_err == "subagents_not_implemented")

  assert(subagents.stop_all() == 0)

  local resumed, resume_err = subagents.resume("run-1")
  assert(resumed == nil and resume_err == "subagents_not_implemented")

  local unsub = subagents.on_event(function() end)
  assert(type(unsub) == "function")
  unsub()
  unsub()

  subagents.reset()
  assert(subagents.capabilities().provider == "pide")
end)

test(
  "config provides subagents and background defaults, merges overrides, and validates",
  function()
    local defaults = config.apply({})
    assert(defaults.subagents.provider == "pide")
    assert(defaults.subagents.max_depth == 2)
    assert(defaults.subagents.max_concurrency == 4)
    assert(defaults.subagents.max_spawns_per_thread == 16)
    assert(defaults.subagents.max_turns == nil)
    assert(defaults.subagents.max_wall_ms == nil)
    assert(defaults.subagents.max_tokens == nil)
    assert(defaults.subagents.max_cost_usd == nil)
    assert(defaults.subagents.budget_summary_timeout_ms == 30000)
    assert(defaults.background.log_cap_bytes == 1048576)

    local custom = config.apply({
      subagents = {
        provider = "pi-subagents",
        max_depth = 3,
        max_turns = 12,
        max_wall_ms = 60000,
        max_tokens = 50000,
        max_cost_usd = 1.5,
        budget_summary_timeout_ms = 15000,
      },
      background = {
        log_cap_bytes = 262144,
      },
    })
    assert(custom.subagents.provider == "pi-subagents")
    assert(custom.subagents.max_depth == 3)
    assert(custom.subagents.max_concurrency == 4, "unspecified defaults must stay intact")
    assert(custom.subagents.max_spawns_per_thread == 16)
    assert(custom.subagents.max_turns == 12)
    assert(custom.subagents.max_wall_ms == 60000)
    assert(custom.subagents.max_tokens == 50000)
    assert(custom.subagents.max_cost_usd == 1.5)
    assert(custom.subagents.budget_summary_timeout_ms == 15000)
    assert(custom.background.log_cap_bytes == 262144)

    local invalid_cases = {
      { subagents = { provider = "unknown" } },
      { subagents = { max_depth = 0 } },
      { subagents = { max_concurrency = 1.5 } },
      { subagents = { max_cost_usd = 0 } },
      { subagents = { max_turns = -1 } },
      { background = { log_cap_bytes = 0 } },
    }
    for _, bad in ipairs(invalid_cases) do
      local ok = pcall(config.apply, bad)
      assert(not ok, "invalid config must be rejected: " .. vim.inspect(bad))
    end

    local reset_cfg = config.apply({})
    assert(reset_cfg.subagents.provider == "pide" and reset_cfg.subagents.max_turns == nil)
    assert(reset_cfg.background.log_cap_bytes == 1048576)
  end
)

test("pide lifecycle registers and resets domains in D28 dependency order", function()
  pide.setup({
    subagents = { provider = "pi-subagents" },
    background = { log_cap_bytes = 524288 },
  })
  assert(subagents.capabilities().provider == "pi-subagents")

  local reset_order = {}
  local tracked = {
    "workspace",
    "background",
    "subagents",
    "thread",
    "ui",
    "comments",
    "review",
    "merge",
    "menus",
    "keys",
  }
  local originals = {}
  for _, name in ipairs(tracked) do
    local mod = require("pide." .. name)
    originals[name] = mod.reset
    mod.reset = function(...)
      table.insert(reset_order, name)
      return originals[name](...)
    end
  end

  local ok, err = pcall(pide.reset_all)
  for _, name in ipairs(tracked) do
    require("pide." .. name).reset = originals[name]
  end
  assert(ok, tostring(err))

  assert(
    table.concat(reset_order, ",")
      == "keys,menus,merge,review,comments,ui,thread,subagents,background,workspace",
    "unexpected reset order: " .. table.concat(reset_order, ",")
  )
end)

for _, t in ipairs(tests) do
  local ok, err = pcall(t.fn)
  if not ok then
    io.stderr:write(string.format("FAIL: %s\n%s\n", t.name, tostring(err)))
    vim.cmd("cquit 1")
  end
  print("PASS: " .. t.name)
end

print(string.format("subagents tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
