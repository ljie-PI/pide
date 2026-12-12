local background = require("pide.background")
local config = require("pide.config")

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test("background facade exposes read-only queries, stubs, and resettable events", function()
  config.apply({})
  local cfg = background.setup()
  assert(cfg.log_cap_bytes == 1048576, "setup must read default background config")

  assert(#background.active_tasks("ws-1") == 0, "active_tasks must return empty list in skeleton")
  assert(#background.list("ws-1") == 0, "list must return empty list in skeleton")
  assert(background.get("bg-1") == nil, "get must return nil in skeleton")

  local task, start_err = background.start({ ws_id = "ws-1", command = { "echo", "hi" } })
  assert(task == nil and start_err == "background_not_implemented")

  local out, out_err = background.output("bg-1")
  assert(out == nil and out_err == "background_not_implemented")

  local stopped, stop_err = background.stop("bg-1")
  assert(stopped == false and stop_err == "background_not_implemented")

  local unsub = background.on_event(function() end)
  assert(type(unsub) == "function", "on_event must return unsubscribe callback")
  unsub()
  unsub()

  background.reset()
  assert(#background.active_tasks() == 0, "active_tasks must stay empty after reset")
end)

for _, t in ipairs(tests) do
  local ok, err = pcall(t.fn)
  if not ok then
    io.stderr:write(string.format("FAIL: %s\n%s\n", t.name, tostring(err)))
    vim.cmd("cquit 1")
  end
  print("PASS: " .. t.name)
end

print(string.format("background tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
