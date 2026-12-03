local process = require("pide.process")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local uv = vim.uv

local function with_mock_client(prefix, fn)
  local agent = require("pide.thread.transport_pi")
  helpers.with_workspace({
    prefix = prefix or "agent",
    create_repo = false,
    setup = false,
  }, function(ctx)
    local client, spawn_err = agent.spawn({
      command = ctx.cmd,
      cwd = ctx.run_dir,
      session_dir = ctx.run_dir .. "/sessions",
    })
    assert(client, "spawn failed: " .. tostring(spawn_err))
    local proc_meta = client:process_meta()
    ctx.on_cleanup("stop mock agent", function()
      if client:is_alive() then
        client:stop({ grace_ms = 50, term_ms = 100 })
      end
      if proc_meta then
        process.kill_verified_orphan(proc_meta)
      end
    end)
    fn(client, ctx.run_dir, ctx)
  end)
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
  with_mock_client("agent-stop", function(client, _, ctx)
    local child_pid = nil
    ctx.on_cleanup("kill leaked grandchild", function()
      if child_pid and uv.kill(child_pid, 0) then
        pcall(client.stop, client, { grace_ms = 50, term_ms = 100 })
        if uv.kill(child_pid, 0) then
          pcall(uv.kill, child_pid, 9)
          vim.wait(1000, function()
            return not uv.kill(child_pid, 0)
          end)
        end
      end
    end)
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

test("agent spawn with empty provider omits leading slash in --model", function()
  local agent = require("pide.thread.transport_pi")
  helpers.with_workspace({
    prefix = "agent-empty-provider",
    create_repo = false,
    setup = false,
  }, function(ctx)
    -- Empty string provider must never produce `--model "/gpt-5.2"`.
    local client, err = agent.spawn({
      command = ctx.cmd,
      cwd = ctx.run_dir,
      no_session = true,
      provider = "",
      model = "gpt-5.2",
    })
    assert(client ~= nil, tostring(err))
    local proc_meta = client:process_meta()
    ctx.on_cleanup("stop mock agent", function()
      if client:is_alive() then
        client:stop({ grace_ms = 50, term_ms = 100 })
      end
      if proc_meta then
        process.kill_verified_orphan(proc_meta)
      end
    end)
    local state, st_err = client:call_sync("get_state", 3000)
    assert(type(state) == "table", tostring(st_err))
    assert(state.model.id == "gpt-5.2")
    assert(
      state.model.provider == "mock-provider",
      "empty provider must not produce leading slash in --model (got provider="
        .. tostring(state.model.provider)
        .. ")"
    )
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
