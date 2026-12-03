local process = require("pide.process")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local uv = vim.uv

local function rm_rf(path)
  if path and path ~= "" and uv.fs_lstat(path) then
    assert(vim.fn.delete(path, "rf") == 0, "failed to remove temp path: " .. path)
  end
end

local function finalize(ok, err, cleanup_steps)
  local cleanup_errs = {}
  for _, step in ipairs(cleanup_steps) do
    local c_ok, c_err = pcall(step)
    if not c_ok then
      table.insert(cleanup_errs, tostring(c_err))
    end
  end
  if #cleanup_errs > 0 then
    local msg = "cleanup failed:\n  " .. table.concat(cleanup_errs, "\n  ")
    error(ok and msg or (tostring(err) .. "\n" .. msg), 0)
  end
  if not ok then
    error(err, 0)
  end
end

local function with_mock_client(prefix, fn)
  local agent = require("pide.agent")
  local orig_cwd = vim.fn.getcwd()
  local dir = nil
  local proc_meta = nil
  local ok, err = pcall(function()
    dir = helpers.make_temp_dir(prefix or "agent")
    local client, spawn_err = agent.spawn({
      command = { "python3", "-u", helpers.MOCK_PI },
      cwd = dir,
      session_dir = dir .. "/sessions",
    })
    assert(client, "spawn failed: " .. tostring(spawn_err))
    proc_meta = client:process_meta()
    fn(client, dir)
  end)

  finalize(ok, err, {
    helpers.reset_all_modules,
    function()
      if proc_meta then
        process.kill_verified_orphan(proc_meta)
      end
    end,
    function()
      helpers.cleanup_nvim(orig_cwd)
    end,
    function()
      rm_rf(dir)
    end,
  })
end

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test("agent reassembles split and sticky JSONL chunks and parses get_state", function()
  with_mock_client("agent-framing", function(client, dir)
    local state = assert(client:call_sync("get_state", 3000))
    assert(type(state.sessionId) == "string" and state.sessionId ~= "")
    assert(type(state.sessionFile) == "string" and vim.startswith(state.sessionFile, dir))

    local done = false
    local deltas = {}
    client.on_event = function(ev)
      if ev.type == "message_update" and ev.assistantMessageEvent then
        if ev.assistantMessageEvent.type == "text_delta" then
          table.insert(deltas, ev.assistantMessageEvent.delta)
        end
      elseif ev.type == "agent_end" then
        done = true
      end
    end
    assert(client:call_sync("prompt", 3000, "SPLIT:framing"))
    assert(vim.wait(3000, function()
      return done
    end))
    assert(table.concat(deltas) == "part-A part-B")
  end)
end)

test("agent get_entries supports since cursor and falls back on unknown cursor", function()
  with_mock_client("agent-entries", function(client)
    local done = false
    client.on_event = function(ev)
      if ev.type == "agent_end" then
        done = true
      end
    end
    assert(client:call_sync("prompt", 3000, "entry test"))
    assert(vim.wait(3000, function()
      return done
    end))

    local full = assert(client:call_sync("get_entries", 3000, nil))
    assert(#full.entries == 2 and full.leafId ~= nil)
    local inc = assert(client:call_sync("get_entries", 3000, full.leafId))
    assert(#inc.entries == 0)
    local repull = assert(client:call_sync("get_entries", 3000, "nonexistent-leaf"))
    assert(#repull.entries == 2)
  end)
end)

test("agent resyncs clamped thinking level and fork session id via get_state", function()
  with_mock_client("agent-sync", function(client)
    local initial = assert(client:call_sync("get_state", 3000))
    local synced = assert(client:call_sync("set_thinking_level", 3000, "ultra"))
    assert(synced.thinkingLevel == "minimal")

    local done = false
    client.on_event = function(ev)
      if ev.type == "agent_end" then
        done = true
      end
    end
    assert(client:call_sync("prompt", 3000, "fork anchor"))
    assert(vim.wait(3000, function()
      return done
    end))

    local entries = assert(client:call_sync("get_entries", 3000, nil))
    local forked = assert(client:call_sync("fork", 3000, entries.entries[1].id))
    assert(forked.state.sessionId ~= initial.sessionId)
    assert(forked.state.sessionFile ~= initial.sessionFile)
    assert(client.session_id == forked.state.sessionId)
  end)
end)

test("agent stop terminates grandchild holding inherited stdout without hanging", function()
  with_mock_client("agent-stop", function(client)
    local child_pid = nil
    client.on_event = function(ev)
      if
        ev.type == "message_update"
        and ev.assistantMessageEvent
        and ev.assistantMessageEvent.delta
      then
        local pid_str = ev.assistantMessageEvent.delta:match("^spawned:(%d+)$")
        if pid_str then
          child_pid = tonumber(pid_str)
        end
      end
    end
    assert(client:call_sync("prompt", 3000, "SPAWN_CHILD:hold"))
    assert(vim.wait(3000, function()
      return child_pid ~= nil
    end))

    local t0 = uv.hrtime()
    client:stop({ grace_ms = 50, term_ms = 200 })
    assert(((uv.hrtime() - t0) / 1e6) < 2500)
    assert(vim.wait(1000, function()
      return not uv.kill(child_pid, 0)
    end))
  end)
end)

for _, t in ipairs(tests) do
  local ok, err = pcall(t.fn)
  if not ok then
    io.stderr:write(string.format("FAIL: %s\n%s\n", t.name, tostring(err)))
    vim.cmd("cquit 1")
  end
  print("PASS: " .. t.name)
end

print(string.format("agent tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
