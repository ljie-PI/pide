local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local uv = vim.uv

local function with_mock_client(opts, fn)
  local agent = require("pide.transport_pi")
  local ws_opts = vim.deepcopy(opts or {})
  ws_opts.prefix = ws_opts.prefix or "mock-gates"
  ws_opts.create_repo = false
  ws_opts.setup = false
  helpers.with_workspace(ws_opts, function(ctx)
    local client, spawn_err = agent.spawn({
      command = ctx.cmd,
      cwd = ctx.run_dir,
      session_dir = ctx.run_dir .. "/sessions",
    })
    assert(client, "spawn failed: " .. tostring(spawn_err))
    ctx.on_cleanup("stop mock agent", function()
      if client:is_alive() then
        client:stop({ grace_ms = 50, term_ms = 100 })
      end
    end)
    fn(client, ctx)
  end)
end

local function extract_assistant_replies(entries)
  local replies = {}
  for _, entry in ipairs(entries or {}) do
    if entry.message and entry.message.role == "assistant" then
      local content = entry.message.content
      local text = type(content) == "table" and content[1] and content[1].text or ""
      table.insert(replies, text)
    end
  end
  return replies
end

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test(
  "turn gate pauses in streaming state, queues follow_up and steer, and drains after release",
  function()
    with_mock_client({
      prefix = "gate-turn",
      trace_log = true,
      reply_rules = {
        rules = {
          { contains = "first-turn", gate = "turn-1", reply = "done-first" },
          { contains = "steer-msg", reply = "done-steer" },
          { contains = "follow-msg", reply = "done-follow" },
        },
      },
    }, function(client, ctx)
      local saw_msg_start, saw_initial_delta, agent_ended = false, false, false
      local deltas, response_events = {}, 0
      client:subscribe(function(ev)
        if ev.type == "message_start" and ev.message and ev.message.role == "assistant" then
          saw_msg_start = true
        elseif
          ev.type == "message_update"
          and ev.assistantMessageEvent
          and ev.assistantMessageEvent.type == "text_delta"
        then
          saw_initial_delta = true
          table.insert(deltas, ev.assistantMessageEvent.delta)
        elseif ev.type == "agent_end" then
          agent_ended = true
        elseif ev.type == "response" then
          response_events = response_events + 1
        end
      end)

      assert(client:call_sync("prompt", 3000, "first-turn"))
      helpers.wait_for(function()
        return saw_msg_start and saw_initial_delta
      end, 3000, "expected assistant stream start before turn gate")

      local paused_state = assert(client:call_sync("get_state", 3000))
      assert(paused_state.isStreaming == true, "turn gate must keep isStreaming active")
      assert(not agent_ended, "turn must stay open before gate release")

      assert(client:call_sync("follow_up", 3000, "follow-msg"))
      assert(client:call_sync("steer", 3000, "steer-msg"))
      local queued_state = assert(client:call_sync("get_state", 3000))
      assert(queued_state.pendingMessageCount == 2, "queued messages must accumulate while gated")

      assert(helpers.release_gate(client, "turn-1"))
      helpers.wait_for(function()
        return agent_ended
      end, 3000, "expected agent_end after turn gate release")

      local data = assert(client:call_sync("get_entries", 3000, nil))
      local replies = extract_assistant_replies(data.entries)
      assert(
        vim.deep_equal(replies, { "done-first", "done-steer", "done-follow" }),
        "unexpected replies: " .. vim.inspect(replies)
      )
      assert(table.concat(deltas) == "done-firstdone-steerdone-follow")

      local trace = helpers.read_jsonl(ctx.trace_log)
      local turn_count, notify_cmds = 0, 0
      for _, rec in ipairs(trace) do
        if rec.kind == "turn" then
          turn_count = turn_count + 1
        elseif rec.kind == "command" and rec.type == "notify" then
          notify_cmds = notify_cmds + 1
        end
      end
      assert(turn_count == 3, "trace_log must record only the 3 normal turns")
      assert(notify_cmds == 0, "gate release must not pollute trace_log commands")
      assert(response_events == 0, "gate release must not emit RPC response frames")
    end)
  end
)

test("tool call gate pauses after tool_execution_start and completes after release", function()
  with_mock_client({
    prefix = "gate-tool",
    reply_rules = {
      rules = {
        {
          contains = "run-tool",
          tool_call = { name = "read", path = "app.lua", gate = "tool-1" },
          reply = "tool-finished",
        },
      },
    },
  }, function(client)
    local tool_start, tool_end, agent_ended = nil, nil, false
    local deltas = {}
    client:subscribe(function(ev)
      if ev.type == "tool_execution_start" then
        tool_start = ev
      elseif ev.type == "tool_execution_end" then
        tool_end = ev
      elseif
        ev.type == "message_update"
        and ev.assistantMessageEvent
        and ev.assistantMessageEvent.type == "text_delta"
      then
        table.insert(deltas, ev.assistantMessageEvent.delta)
      elseif ev.type == "agent_end" then
        agent_ended = true
      end
    end)

    assert(client:call_sync("prompt", 3000, "run-tool"))
    helpers.wait_for(function()
      return tool_start ~= nil
    end, 3000, "expected tool_execution_start before tool gate")

    assert(tool_start.toolName == "read")
    assert(tool_start.args.path == "app.lua")
    assert(tool_end == nil, "tool_execution_end must wait for gate release")
    assert(#deltas == 0, "final reply must not emit while tool gate is held")
    local paused = assert(client:call_sync("get_state", 3000))
    assert(paused.isStreaming == true)

    assert(helpers.release_gate(client, "tool-1"))
    helpers.wait_for(function()
      return agent_ended
    end, 3000, "expected agent_end after tool gate release")

    assert(tool_end ~= nil, "expected tool_execution_end after release")
    assert(tool_end.toolName == "read")
    assert(tool_end.isError == false)
    assert(table.concat(deltas) == "tool-finished")
  end)
end)

test("abort during paused gate interrupts immediately without deadlock", function()
  with_mock_client({
    prefix = "gate-abort",
    reply_rules = {
      rules = {
        {
          contains = "abort-me",
          gate = "never-open",
          gate_timeout_ms = 10000,
          reply = "must-not-finish",
        },
      },
    },
  }, function(client)
    local started, saw_aborted, agent_ended = false, false, false
    local deltas = {}
    client:subscribe(function(ev)
      if ev.type == "message_start" and ev.message and ev.message.role == "assistant" then
        started = true
      elseif ev.type == "aborted" then
        saw_aborted = true
      elseif ev.type == "agent_end" then
        agent_ended = true
      elseif
        ev.type == "message_update"
        and ev.assistantMessageEvent
        and ev.assistantMessageEvent.type == "text_delta"
      then
        table.insert(deltas, ev.assistantMessageEvent.delta)
      end
    end)

    assert(client:call_sync("prompt", 3000, "abort-me"))
    helpers.wait_for(function()
      return started
    end, 3000, "expected assistant stream start before abort")

    local t0 = uv.hrtime()
    assert(client:call_sync("abort", 3000))
    helpers.wait_for(function()
      return agent_ended
    end, 2000, "expected agent_end after abort")
    local elapsed_ms = (uv.hrtime() - t0) / 1e6

    assert(saw_aborted == true)
    assert(elapsed_ms < 2000, "abort must interrupt gate promptly")
    assert(not table.concat(deltas):find("must-not-finish", 1, true))
    local after = assert(client:call_sync("get_state", 3000))
    assert(after.isStreaming == false)
  end)
end)

test("unreleased gate expires at gate_timeout_ms and exits cleanly without hanging", function()
  with_mock_client({
    prefix = "gate-timeout",
    reply_rules = {
      rules = {
        {
          contains = "expire-me",
          gate = "stuck-gate",
          gate_timeout_ms = 150,
          reply = "must-not-finish",
        },
      },
    },
  }, function(client)
    local started, error_ev, agent_ended = false, nil, false
    local deltas = {}
    client:subscribe(function(ev)
      if ev.type == "message_start" and ev.message and ev.message.role == "assistant" then
        started = true
      elseif ev.type == "error" then
        error_ev = ev
      elseif ev.type == "agent_end" then
        agent_ended = true
      elseif
        ev.type == "message_update"
        and ev.assistantMessageEvent
        and ev.assistantMessageEvent.type == "text_delta"
      then
        table.insert(deltas, ev.assistantMessageEvent.delta)
      end
    end)

    local t0 = uv.hrtime()
    assert(client:call_sync("prompt", 3000, "expire-me"))
    helpers.wait_for(function()
      return agent_ended
    end, 3000, "expected gate timeout to settle turn")
    local elapsed_ms = (uv.hrtime() - t0) / 1e6

    assert(started == true)
    assert(error_ev ~= nil, "expected error event on gate timeout")
    assert(tostring(error_ev.error):find("gate timeout", 1, true) ~= nil)
    assert(tostring(error_ev.error):find("stuck-gate", 1, true) ~= nil)
    assert(elapsed_ms < 2000, "gate timeout must bound execution time")
    assert(not table.concat(deltas):find("must-not-finish", 1, true))
    local after = assert(client:call_sync("get_state", 3000))
    assert(after.isStreaming == false)
  end)
end)

test("pre-signalled gate release unblocks turn without race", function()
  with_mock_client({
    prefix = "gate-presignal",
    reply_rules = {
      rules = {
        { contains = "early-release", gate = "pre-1", reply = "unblocked" },
      },
    },
  }, function(client)
    local agent_ended = false
    local deltas = {}
    client:subscribe(function(ev)
      if
        ev.type == "message_update"
        and ev.assistantMessageEvent
        and ev.assistantMessageEvent.type == "text_delta"
      then
        table.insert(deltas, ev.assistantMessageEvent.delta)
      elseif ev.type == "agent_end" then
        agent_ended = true
      end
    end)

    assert(helpers.release_gate(client, "pre-1"))
    assert(client:call_sync("prompt", 3000, "early-release"))
    helpers.wait_for(function()
      return agent_ended
    end, 3000, "pre-signalled gate release must unblock turn")

    assert(table.concat(deltas) == "unblocked")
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

print(string.format("mock_pi gate tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
