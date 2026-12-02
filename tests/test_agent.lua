local uv = vim.uv
local TEST_REPO_ROOT = vim.fn.getcwd()
local MOCK_PI = TEST_REPO_ROOT .. "/tests/mock_pi.py"

local function make_temp_dir(prefix)
  local dir = string.format("%s-%s", vim.fn.tempname(), prefix or "agent")
  vim.fn.mkdir(dir, "p")
  return uv.fs_realpath(dir) or dir
end

local function rm_rf(path)
  if path and path ~= "" then
    vim.fn.delete(path, "rf")
  end
end

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test(
  "agent handles JSONL RPC framing, get_entries fallback, thinking sync, and group-kill stop",
  function()
    local agent = require("pide.agent")
    local dir = make_temp_dir("agent-rpc")
    local ok, err = pcall(function()
      local events = {}
      local client, spawn_err = agent.spawn({
        command = { "python3", "-u", MOCK_PI },
        cwd = dir,
        session_dir = dir .. "/sessions",
        on_event = function(ev)
          table.insert(events, ev)
        end,
      })
      assert(client, "spawn failed: " .. tostring(spawn_err))

      local state, st_err = client:get_state_sync(3000)
      assert(state, "get_state failed: " .. tostring(st_err))
      assert(type(state.sessionId) == "string" and state.sessionId ~= "")
      assert(type(state.sessionFile) == "string" and vim.startswith(state.sessionFile, dir))

      -- Split half-packet + sticky multi-line JSONL framing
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
      local ok_p, p_err = client:prompt_sync("SPLIT:framing", 3000)
      assert(ok_p, "prompt failed: " .. tostring(p_err))
      assert(
        vim.wait(3000, function()
          return done
        end),
        "timed out waiting for agent_end"
      )
      assert(table.concat(deltas) == "part-A part-B", "split/sticky framing mismatch")

      -- get_entries full + since incremental + unknown since fallback (ADR-0001)
      local full_entries = assert(client:get_entries_sync(nil, 3000))
      assert(#full_entries.entries == 2 and full_entries.leafId ~= nil)
      local inc_entries = assert(client:get_entries_sync(full_entries.leafId, 3000))
      assert(#inc_entries.entries == 0)
      local fallback_entries = assert(client:get_entries_sync("nonexistent-leaf", 3000))
      assert(#fallback_entries.entries == 2, "unknown since must fall back to full get_entries")

      -- set_thinking_level silently clamps illegal value -> client syncs via get_state (ADR-0001)
      local synced_state = assert(client:set_thinking_level_sync("ultra", 3000))
      assert(
        synced_state.thinkingLevel == "minimal",
        "must sync clamped thinkingLevel from get_state"
      )

      -- Grandchild holding inherited stdout must not stall stop() (ADR-0002).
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
      assert(client:prompt_sync("SPAWN_CHILD:hold", 3000))
      assert(
        vim.wait(3000, function()
          return child_pid ~= nil
        end),
        "timed out waiting for grandchild pid"
      )

      local t0 = uv.hrtime()
      client:stop({ grace_ms = 50, term_ms = 200 })
      local elapsed_ms = (uv.hrtime() - t0) / 1e6
      assert(elapsed_ms < 2500, "stop() hung on grandchild inherited pipe: " .. elapsed_ms)

      local dead = vim.wait(1000, function()
        local alive = uv.kill(child_pid, 0)
        return not alive
      end)
      assert(dead, "grandchild process should be terminated by process-group kill")
    end)
    agent.stop_all()
    rm_rf(dir)
    if not ok then
      error(err)
    end
  end
)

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
