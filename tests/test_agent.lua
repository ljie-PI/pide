local process = require("pide.process")
local util = require("pide.util")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local uv = vim.uv

local function with_mock_client(prefix_or_opts, fn)
  local agent = require("pide.transport_pi")
  local ws_opts = type(prefix_or_opts) == "table" and vim.deepcopy(prefix_or_opts)
    or { prefix = prefix_or_opts or "agent" }
  ws_opts.prefix = ws_opts.prefix or "agent"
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
    fn(client, ctx.run_dir, ctx)
  end)
end

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test("agent reassembles split and sticky JSONL chunks and parses get_state", function()
  with_mock_client("agent-framing", function(client, dir)
    local state = assert(client:call_sync("get_state", 8000))
    assert(type(state.sessionId) == "string" and state.sessionId ~= "")
    assert(type(state.sessionFile) == "string" and vim.startswith(state.sessionFile, dir))

    local done = false
    local deltas = {}
    client:subscribe(function(ev)
      if ev.type == "message_update" and ev.assistantMessageEvent then
        if ev.assistantMessageEvent.type == "text_delta" then
          table.insert(deltas, ev.assistantMessageEvent.delta)
        end
      elseif ev.type == "agent_end" then
        done = true
      end
    end)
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
    client:subscribe(function(ev)
      if ev.type == "agent_end" then
        done = true
      end
    end)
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

test("agent resyncs clamped thinking level via get_state", function()
  with_mock_client("agent-sync", function(client)
    local synced = assert(client:call_sync("set_thinking_level", 3000, "ultra"))
    assert(synced.thinkingLevel == "minimal")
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
          vim.wait(5000, function()
            return not uv.kill(child_pid, 0)
          end)
        end
      end
    end)
    client:subscribe(function(ev)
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
    end)
    assert(client:call_sync("prompt", 3000, "SPAWN_CHILD:hold"))
    assert(vim.wait(3000, function()
      return child_pid ~= nil
    end))

    local t0 = uv.hrtime()
    client:stop({ grace_ms = 50, term_ms = 200 })
    assert(((uv.hrtime() - t0) / 1e6) < 2500)
    assert(vim.wait(5000, function()
      return not uv.kill(child_pid, 0)
    end))
  end)
end)

test("agent spawn with empty provider omits leading slash in --model", function()
  local agent = require("pide.transport_pi")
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
    ctx.on_cleanup("stop mock agent", function()
      if client:is_alive() then
        client:stop({ grace_ms = 50, term_ms = 100 })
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

test("agent multicast subscribe fans out events and exits with idempotent unsubscribe", function()
  local agent = require("pide.transport_pi")
  helpers.with_workspace({
    prefix = "agent-multicast",
    create_repo = false,
    setup = false,
  }, function(ctx)
    local spawn_ends = 0
    local client, spawn_err = agent.spawn({
      command = ctx.cmd,
      cwd = ctx.run_dir,
      no_session = true,
      on_event = function(ev)
        if ev.type == "agent_end" then
          spawn_ends = spawn_ends + 1
        end
      end,
    })
    assert(client, "spawn failed: " .. tostring(spawn_err))
    ctx.on_cleanup("stop mock agent", function()
      if client:is_alive() then
        client:stop({ grace_ms = 50, term_ms = 100 })
      end
    end)

    local sub_a_deltas = {}
    local sub_b_ends = 0
    local exit_count = 0

    local unsub_a = client:subscribe(function(ev)
      if
        ev.type == "message_update"
        and ev.assistantMessageEvent
        and ev.assistantMessageEvent.type == "text_delta"
      then
        table.insert(sub_a_deltas, ev.assistantMessageEvent.delta)
      end
    end)
    client:subscribe(function()
      error("failing subscriber must not block peers")
    end)
    client:subscribe({
      on_event = function(ev)
        if ev.type == "agent_end" then
          sub_b_ends = sub_b_ends + 1
        end
      end,
      on_exit = function()
        exit_count = exit_count + 1
      end,
    })
    client:subscribe({
      on_exit = function()
        exit_count = exit_count + 1
      end,
    })

    assert(client:call_sync("prompt", 3000, "first"))
    assert(vim.wait(3000, function()
      return spawn_ends == 1 and sub_b_ends == 1
    end))
    assert(table.concat(sub_a_deltas) == "echo:first")

    unsub_a()
    unsub_a()
    assert(client:call_sync("prompt", 3000, "second"))
    assert(vim.wait(3000, function()
      return spawn_ends == 2 and sub_b_ends == 2
    end))
    assert(table.concat(sub_a_deltas) == "echo:first", "unsubscribed listener must stay silent")

    client:stop({ grace_ms = 50, term_ms = 100 })
    assert(vim.wait(3000, function()
      return exit_count == 2
    end))
  end)
end)

test("agent multicast subscribe fans out malformed stdout and stderr errors", function()
  local agent = require("pide.transport_pi")
  helpers.with_workspace({
    prefix = "agent-multicast-err",
    create_repo = false,
    setup = false,
  }, function(ctx)
    local err_script = table.concat({
      "import sys",
      "sys.stdout.write('not-json\\n'); sys.stdout.flush()",
      "sys.stderr.write('boom-err\\n'); sys.stderr.flush()",
    }, "; ")
    local err_client, err_spawn = agent.spawn({
      command = { helpers.PYTHON, "-u", "-c", err_script },
      cwd = ctx.run_dir,
      no_session = true,
    })
    assert(err_client, tostring(err_spawn))
    local errs_1, errs_2 = {}, {}
    local err_exited = false
    err_client:subscribe({
      on_error = function(msg)
        table.insert(errs_1, msg)
      end,
      on_exit = function()
        err_exited = true
      end,
    })
    err_client:subscribe({
      on_error = function(msg)
        table.insert(errs_2, msg)
      end,
    })
    assert(vim.wait(3000, function()
      return err_exited and #errs_1 >= 2 and #errs_2 >= 2
    end))
    assert(vim.deep_equal(errs_1, errs_2))
  end)
end)

test("agent spawn rejects unknown leave_policy", function()
  local agent = require("pide.transport_pi")
  local bad, bad_err = agent.spawn({
    command = { helpers.PYTHON, "-V" },
    no_session = true,
    leave_policy = "invalid",
  })
  assert(bad == nil and bad_err:find("invalid leave_policy", 1, true))
end)

test("agent leave_policy detach survives VimLeavePre while default stop terminates", function()
  local agent = require("pide.transport_pi")
  helpers.with_workspace({
    prefix = "agent-leave-policy",
    create_repo = false,
    setup = false,
  }, function(ctx)
    local stop_client = assert(agent.spawn({
      command = ctx.cmd,
      cwd = ctx.run_dir,
      no_session = true,
    }))
    local detach_client = assert(agent.spawn({
      command = ctx.cmd,
      cwd = ctx.run_dir,
      no_session = true,
      leave_policy = "detach",
    }))
    assert(stop_client.leave_policy == "stop")
    assert(detach_client.leave_policy == "detach")
    local stop_pid = assert(stop_client.pid)
    local detach_pid = assert(detach_client.pid)

    ctx.on_cleanup("stop test clients", function()
      if stop_client:is_alive() then
        stop_client:stop({ grace_ms = 50, term_ms = 100 })
      end
      if detach_client:is_alive() then
        detach_client:stop({ grace_ms = 50, term_ms = 100 })
      end
    end)

    vim.api.nvim_exec_autocmds("VimLeavePre", {})

    assert(not stop_client:is_alive())
    assert(vim.wait(2000, function()
      return not process.is_pid_alive(stop_pid)
    end))
    assert(detach_client:is_alive() and process.is_pid_alive(detach_pid))
    assert(type(detach_client:call_sync("get_state", 3000)) == "table")

    if not util.is_windows() then
      local meta_file = ctx.run_dir .. "/leave_pids.json"
      local sleeper = ctx.run_dir .. "/detach_sleeper.py"
      vim.fn.writefile({
        "import time",
        "time.sleep(30)",
      }, sleeper)
      local leaked_pid = nil
      ctx.on_cleanup("kill detached sleeper", function()
        if leaked_pid and process.is_pid_alive(leaked_pid) then
          pcall(uv.kill, -leaked_pid, "sigkill")
          pcall(uv.kill, leaked_pid, "sigkill")
          vim.wait(3000, function()
            return not process.is_pid_alive(leaked_pid)
          end)
        end
      end)

      helpers.run_child_nvim(
        string.format(
          [[
        local agent = require("pide.transport_pi")
        local stop_c = assert(agent.spawn({
          command = { %q, "-u", %q },
          cwd = %q,
          no_session = true,
          leave_policy = "stop",
        }))
        local detach_c = assert(agent.spawn({
          command = { %q, "-u", %q },
          cwd = %q,
          no_session = true,
          leave_policy = "detach",
        }))
        vim.fn.writefile({
          vim.json.encode({ stop_pid = stop_c.pid, detach_pid = detach_c.pid }),
        }, %q)
        ]],
          helpers.PYTHON,
          sleeper,
          ctx.run_dir,
          helpers.PYTHON,
          sleeper,
          ctx.run_dir,
          meta_file
        )
      )

      local pids = vim.json.decode(helpers.read_file(meta_file))
      leaked_pid = pids.detach_pid
      assert(vim.wait(2000, function()
        return not process.is_pid_alive(pids.stop_pid)
      end))
      assert(
        process.is_pid_alive(pids.detach_pid),
        "detached client process must survive normal VimLeavePre exit on POSIX"
      )
    end
  end)
end)

local function run_turn_and_wait(client, message)
  local done = false
  local unsub = client:subscribe(function(ev)
    if ev.type == "agent_end" then
      done = true
    end
  end)
  assert(client:call_sync("prompt", 3000, message))
  assert(vim.wait(3000, function()
    return done
  end))
  unsub()
end

local function run_ui_input_turn(client, method, respond)
  local ui_req = nil
  local deltas = {}
  local errors = {}
  local done = false
  local unsub = client:subscribe({
    on_event = function(ev)
      if ev.type == "extension_ui_request" then
        ui_req = ev
      elseif
        ev.type == "message_update"
        and ev.assistantMessageEvent
        and ev.assistantMessageEvent.type == "text_delta"
      then
        table.insert(deltas, ev.assistantMessageEvent.delta)
      elseif ev.type == "agent_end" then
        done = true
      end
    end,
    on_error = function(msg)
      table.insert(errors, msg)
    end,
  })

  assert(client:call_sync("prompt", 3000, "NEEDS_INPUT:" .. method))
  assert(vim.wait(3000, function()
    return ui_req ~= nil
  end))

  local ok, err = respond(ui_req)
  assert(ok == true and err == nil)
  assert(next(client._pending) == nil)

  assert(vim.wait(3000, function()
    return done
  end))
  unsub()
  assert(#errors == 0)
  return table.concat(deltas)
end

test("agent clone rejects empty session and switches session via get_state", function()
  with_mock_client("agent-clone", function(client)
    local empty_res, empty_err = client:call_sync("clone", 3000)
    assert(empty_res == nil and empty_err:find("not been saved", 1, true))

    run_turn_and_wait(client, "before clone")
    local orig = assert(client:call_sync("get_state", 3000))
    local orig_file_body = helpers.read_file(orig.sessionFile)

    local cloned, clone_err = client:call_sync("clone", 3000)
    assert(clone_err == nil and cloned.clone.cancelled == false)
    assert(cloned.state.sessionId ~= orig.sessionId)
    assert(cloned.state.sessionFile ~= orig.sessionFile)
    assert(client.session_id == cloned.state.sessionId)
    assert(client.session_file == cloned.state.sessionFile)

    run_turn_and_wait(client, "after clone")
    assert(helpers.read_file(orig.sessionFile) == orig_file_body)
  end)
end)

test("agent get_tree returns session hierarchy and leafId", function()
  with_mock_client("agent-tree", function(client)
    local empty_tree = assert(client:call_sync("get_tree", 3000))
    assert(vim.deep_equal(empty_tree.tree, {}))
    assert(empty_tree.leafId == vim.NIL)

    run_turn_and_wait(client, "tree root")
    local tree = assert(client:call_sync("get_tree", 3000))
    assert(#tree.tree == 1)
    local root = tree.tree[1]
    assert(root.entry.message.role == "user")
    assert(#root.children == 1)
    local leaf = root.children[1]
    assert(leaf.entry.message.role == "assistant")
    assert(leaf.entry.parentId == root.entry.id)
    assert(tree.leafId == leaf.entry.id)
  end)
end)

test("agent get_session_stats aggregates usage and clears contextUsage after compact", function()
  with_mock_client("agent-stats", function(client)
    local initial = assert(client:call_sync("get_session_stats", 3000))
    assert(type(initial.sessionId) == "string" and initial.sessionId ~= "")
    assert(type(initial.sessionFile) == "string" and initial.sessionFile ~= "")
    assert(initial.userMessages == 0 and initial.assistantMessages == 0)
    assert(initial.totalMessages == 0 and initial.tokens.total == 0 and initial.cost == 0)
    assert(initial.contextUsage.tokens == vim.NIL and initial.contextUsage.percent == vim.NIL)
    assert(initial.contextUsage.contextWindow > 0)

    run_turn_and_wait(client, "TOOL:read")
    local done, async_ok, stats = false, nil, nil
    client:get_session_stats(function(ok, data)
      async_ok, stats = ok, data
      done = true
    end)
    assert(vim.wait(3000, function()
      return done
    end))
    assert(async_ok == true)
    assert(stats.userMessages == 1 and stats.assistantMessages == 2)
    assert(stats.toolCalls == 1 and stats.toolResults == 1 and stats.totalMessages == 4)
    assert(stats.tokens.input > 0 and stats.tokens.output > 0)
    assert(
      stats.tokens.total
        == stats.tokens.input
          + stats.tokens.output
          + stats.tokens.cacheRead
          + stats.tokens.cacheWrite
    )
    assert(stats.cost > 0)
    assert(type(stats.contextUsage.tokens) == "number" and stats.contextUsage.tokens > 0)
    assert(type(stats.contextUsage.percent) == "number" and stats.contextUsage.percent > 0)

    assert(client:call_sync("compact", 3000))
    local compacted = assert(client:call_sync("get_session_stats", 3000))
    assert(compacted.contextUsage.tokens == vim.NIL and compacted.contextUsage.percent == vim.NIL)
  end)
end)

test("agent get_available_thinking_levels returns levels including max", function()
  with_mock_client("agent-thinking-levels", function(client)
    local res = assert(client:call_sync("get_available_thinking_levels", 3000))
    assert(vim.deep_equal(res.levels, {
      "off",
      "minimal",
      "low",
      "medium",
      "high",
      "xhigh",
      "max",
    }))
  end)
end)

test("agent get_commands returns command descriptors", function()
  with_mock_client("agent-commands", function(client)
    local res = assert(client:call_sync("get_commands", 3000))
    assert(type(res.commands) == "table" and #res.commands >= 1)
    assert(type(res.commands[1].name) == "string")
    assert(type(res.commands[1].source) == "string")
    assert(type(res.commands[1].sourceInfo) == "table")
  end)
end)

test("agent notify writes one-way stdin frame without registering pending RPC", function()
  with_mock_client("agent-notify", function(client)
    local reply = run_ui_input_turn(client, "confirm", function(ui_req)
      return client:notify({
        type = "extension_ui_response",
        id = ui_req.id,
        cancelled = true,
      })
    end)
    assert(reply == "ui:cancelled")
  end)
end)

test(
  "agent extension_ui_response sends confirmed, value, and cancelled replies without RPC response",
  function()
    with_mock_client("agent-ext-ui", function(client)
      local cases = {
        { method = "confirm", reply = { confirmed = true }, expect = "ui:confirmed:true" },
        { method = "input", reply = { value = "chosen" }, expect = "ui:value:chosen" },
        { method = "select", reply = { cancelled = true }, expect = "ui:cancelled" },
      }
      local errors = {}
      local response_events = 0
      client:subscribe({
        on_event = function(ev)
          if ev.type == "response" then
            response_events = response_events + 1
          end
        end,
        on_error = function(msg)
          table.insert(errors, msg)
        end,
      })

      for _, item in ipairs(cases) do
        local reply = run_ui_input_turn(client, item.method, function(ui_req)
          return client:extension_ui_response(ui_req.id, item.reply)
        end)
        assert(reply == item.expect)
      end

      local ok, err = client:extension_ui_response("ui-orphan", { confirmed = false })
      assert(ok == true and err == nil)
      assert(next(client._pending) == nil)
      assert(type(client:call_sync("get_state", 3000)) == "table")
      assert(response_events == 0 and #errors == 0)
    end)
  end
)

test("agent notify and extension_ui_response reject invalid arguments", function()
  with_mock_client("agent-oneway-invalid", function(client)
    local nil_ok, nil_err = client:notify(nil)
    assert(nil_ok == false and type(nil_err) == "string" and nil_err ~= "")

    local bad_notifies = {
      "not-a-table",
      {},
      { type = "" },
      { type = "extension_ui_response", bad = function() end },
    }
    for _, payload in ipairs(bad_notifies) do
      local ok, err = client:notify(payload)
      assert(ok == false and type(err) == "string" and err ~= "")
    end

    local bad_ui_calls = {
      { "", { cancelled = true } },
      { 123, { cancelled = true } },
      { "ui-1", nil },
      { "ui-1", {} },
      { "ui-1", { value = 42 } },
      { "ui-1", { confirmed = "yes" } },
      { "ui-1", { cancelled = false } },
      { "ui-1", { value = "ok", confirmed = true } },
      { "ui-1", { extra = true } },
    }
    for _, args in ipairs(bad_ui_calls) do
      local ok, err = client:extension_ui_response(args[1], args[2])
      assert(ok == false and type(err) == "string" and err ~= "")
    end
    assert(next(client._pending) == nil)
  end)
end)

test("agent new RPC and one-way methods report errors on stopped client", function()
  with_mock_client("agent-dead-methods", function(client)
    client:stop({ grace_ms = 50, term_ms = 100 })
    assert(not client:is_alive())

    local rpc_methods = {
      "clone",
      "get_tree",
      "get_session_stats",
      "get_available_thinking_levels",
      "get_commands",
    }
    for _, method in ipairs(rpc_methods) do
      local data, err = client:call_sync(method, 1000)
      assert(data == nil and err == "agent process is not running")
    end

    local n_ok, n_err =
      client:notify({ type = "extension_ui_response", id = "ui-1", cancelled = true })
    assert(n_ok == false and n_err == "agent process is not running")

    local ui_ok, ui_err = client:extension_ui_response("ui-1", { cancelled = true })
    assert(ui_ok == false and ui_err == "agent process is not running")
  end)
end)

test("process classify_probe keeps permission-denied targets alive", function()
  assert(process.classify_probe(true, nil))
  assert(process.classify_probe(nil, "EPERM"))
  assert(process.classify_probe(nil, "EACCES"))
  assert(not process.classify_probe(nil, "ESRCH"))
end)

test("process build_cmd_shim quotes spaces and escapes cmd.exe metacharacters", function()
  local shim = process.build_cmd_shim([[C:\Program Files\pi.cmd]], { "--mode", "rpc mode" })
  assert(shim == [==[""C:\Program Files\pi.cmd" --mode "rpc mode""]==], shim)
  local meta = process.build_cmd_shim([[C:\pi.cmd]], { "a&b|c", "x<y>z", "p^q(r)s" })
  assert(meta == [==[""C:\pi.cmd" a^&b^|c x^<y^>z p^^q^(r^)s"]==], meta)
end)

test(
  "process resolve_command returns argv as-is for resolvable executables and errors when missing",
  function()
    local found = assert(process.resolve_command({ "pi", "--mode", "rpc" }, {
      exepath = function(name)
        return name == "pi" and "/usr/local/bin/pi" or ""
      end,
    }))
    assert(found.verbatim == false)
    assert(vim.deep_equal(found.argv, { "pi", "--mode", "rpc" }))
    assert(found.display == "/usr/local/bin/pi --mode rpc")

    local missing, err = process.resolve_command({ "pi" }, {
      exepath = function()
        return ""
      end,
    })
    assert(missing == nil)
    assert(err == "agent executable not found: pi")
  end
)

test("process resolve_command wraps .cmd shims in a verbatim cmd.exe plan", function()
  local plan = assert(process.resolve_command({ "pi", "--mode", "rpc" }, {
    exepath = function(name)
      if name == "pi.cmd" then
        return [[C:\Program Files\nodejs\pi.cmd]]
      end
      return ""
    end,
  }))
  assert(plan.verbatim == true)
  assert(
    vim.deep_equal(plan.argv, {
      "cmd.exe",
      "/d",
      "/s",
      "/c",
      [==[""C:\Program Files\nodejs\pi.cmd" --mode rpc"]==],
    }),
    vim.inspect(plan.argv)
  )
  assert(plan.display == table.concat(plan.argv, " "))

  -- Windows PATHEXT resolution may return the shim path for the bare name.
  local direct = assert(process.resolve_command({ "pi" }, {
    exepath = function(name)
      return name == "pi" and [[C:\x\pi.cmd]] or ""
    end,
  }))
  assert(direct.verbatim == true)
  assert(direct.argv[5] == [==[""C:\x\pi.cmd""]==], vim.inspect(direct.argv))
end)

test("agent prompt, steer, and follow_up send images[] and store image blocks", function()
  local agent = require("pide.transport_pi")
  helpers.with_workspace({
    prefix = "agent-images",
    create_repo = false,
    setup = false,
  }, function(ctx)
    local rules_path = ctx.run_dir .. "/rules.json"
    vim.fn.writefile({
      vim.json.encode({
        rules = {
          { contains = "first-img", delay_ms = 180, reply = "ok-first" },
          { contains = "steer-img", reply = "ok-steer" },
          { contains = "follow-img", reply = "ok-follow" },
        },
      }),
    }, rules_path)
    local cmd = { helpers.PYTHON, "-u", helpers.MOCK_PI, "--reply-rules", rules_path }
    local client = assert(agent.spawn({
      command = cmd,
      cwd = ctx.run_dir,
      session_dir = ctx.run_dir .. "/sessions",
    }))
    ctx.on_cleanup("stop mock agent", function()
      if client:is_alive() then
        client:stop({ grace_ms = 50, term_ms = 100 })
      end
    end)

    local done = false
    client:subscribe(function(ev)
      if ev.type == "agent_end" then
        done = true
      end
    end)

    local img_png = { type = "image", data = vim.base64.encode("png-1"), mimeType = "image/png" }
    local img_jpg = { type = "image", data = vim.base64.encode("jpg-2"), mimeType = "image/jpeg" }
    local img_webp = {
      type = "image",
      data = vim.base64.encode("webp-3"),
      mimeType = "image/webp",
    }

    assert(client:call_sync("prompt", 3000, "first-img", { img_png }))
    assert(client:call_sync("follow_up", 3000, "follow-img", { img_webp }))
    assert(client:call_sync("steer", 3000, "steer-img", { img_jpg }))

    assert(vim.wait(4000, function()
      return done
    end))

    local data = assert(client:call_sync("get_entries", 3000, nil))
    local user_entries = {}
    for _, entry in ipairs(data.entries) do
      if entry.message and entry.message.role == "user" then
        table.insert(user_entries, entry.message.content)
      end
    end
    assert(#user_entries == 3)
    assert(user_entries[1][1].text == "first-img")
    assert(
      user_entries[1][2].type == "image"
        and user_entries[1][2].mimeType == "image/png"
        and user_entries[1][2].data == img_png.data
    )
    assert(user_entries[2][1].text == "steer-img")
    assert(
      user_entries[2][2].type == "image"
        and user_entries[2][2].mimeType == "image/jpeg"
        and user_entries[2][2].data == img_jpg.data
    )
    assert(user_entries[3][1].text == "follow-img")
    assert(
      user_entries[3][2].type == "image"
        and user_entries[3][2].mimeType == "image/webp"
        and user_entries[3][2].data == img_webp.data
    )

    done = false
    assert(client:call_sync("prompt", 3000, "plain-text", {}))
    assert(vim.wait(3000, function()
      return done
    end))
    local after = assert(client:call_sync("get_entries", 3000, nil))
    local last_user = after.entries[#after.entries - 1].message.content
    assert(#last_user == 1 and last_user[1].type == "text")
  end)
end)

test("mock_pi injects command faults with interleaved events and records trace log", function()
  with_mock_client({
    prefix = "agent-faults",
    trace_log = true,
    reply_rules = {
      command_faults = {
        clear_queue = {
          {
            action = "reject",
            error = "queue locked",
            delay_ms = 20,
            before_events = {
              {
                type = "extension_ui_request",
                id = "ui-w1",
                method = "setWidget",
                widgetKey = "fault-test",
                widgetLines = { "pending clear" },
              },
            },
          },
          {
            action = "drop_response",
            after_events = {
              {
                type = "extension_ui_request",
                id = "ui-n1",
                method = "notify",
                message = "dropped receipt",
                notifyType = "warning",
              },
            },
          },
          { action = "accept" },
        },
      },
    },
  }, function(client, _, ctx)
    local seen_events = {}
    client:subscribe(function(ev)
      table.insert(seen_events, ev)
    end)

    assert(client:call_sync("prompt", 3000, "HOLD:fault"))
    assert(client:call_sync("follow_up", 3000, "queued-a"))
    assert(client:call_sync("follow_up", 3000, "queued-b"))

    local rej_res, rej_err = client:call_sync("clear_queue", 3000)
    assert(rej_res == nil and rej_err == "queue locked")
    local st_after_rej = assert(client:call_sync("get_state", 3000))
    assert(st_after_rej.pendingMessageCount == 2, "rejected clear_queue must leave queue intact")

    local drop_res, drop_err = client:call_sync("clear_queue", 200)
    assert(drop_res == nil and drop_err == "rpc timeout")
    local st_after_drop = assert(client:call_sync("get_state", 3000))
    assert(
      st_after_drop.pendingMessageCount == 0,
      "drop_response must execute command before dropping receipt"
    )

    local acc_res = assert(client:call_sync("clear_queue", 3000))
    assert(#acc_res.steering == 0 and #acc_res.followUp == 0)
    assert(client:call_sync("abort", 3000))

    local has_widget, has_notify = false, false
    for _, ev in ipairs(seen_events) do
      if ev.type == "extension_ui_request" and ev.method == "setWidget" then
        has_widget = true
      elseif ev.type == "extension_ui_request" and ev.method == "notify" then
        has_notify = true
      end
    end
    assert(has_widget and has_notify)

    local trace = helpers.read_jsonl(ctx.trace_log)
    local has_spawn, has_dropped, clear_cmds = false, false, 0
    for _, rec in ipairs(trace) do
      if rec.kind == "spawn" then
        has_spawn = true
      elseif rec.kind == "response_dropped" and rec.command == "clear_queue" then
        has_dropped = true
      elseif rec.kind == "command" and rec.type == "clear_queue" then
        clear_cmds = clear_cmds + 1
      end
    end
    assert(has_spawn and has_dropped and clear_cmds == 3)
  end)
end)

test("mock_pi emits Pi 1.10 queue_update and agent_settled events when enabled", function()
  with_mock_client({
    prefix = "agent-pi110-events",
    reply_rules = {
      emit_queue_update = true,
      emit_agent_settled = true,
    },
  }, function(client)
    local seen_events = {}
    client:subscribe(function(ev)
      table.insert(seen_events, ev)
    end)

    assert(client:call_sync("prompt", 3000, "HOLD:events"))
    assert(client:call_sync("follow_up", 3000, "queued-a"))
    assert(client:call_sync("abort", 3000))

    helpers.wait_for(function()
      for _, ev in ipairs(seen_events) do
        if ev.type == "agent_settled" and ev.aborted == true then
          return true
        end
      end
      return false
    end, 3000, "expected agent_settled event after abort")

    local has_queue_update = false
    for _, ev in ipairs(seen_events) do
      if ev.type == "queue_update" and ev.followUp and ev.followUp[1] == "queued-a" then
        has_queue_update = true
      end
    end
    assert(has_queue_update)
  end)
end)

test("agent fork branches from a user message into a new session file", function()
  with_mock_client("agent-fork", function(client)
    local done = false
    client:subscribe(function(ev)
      if ev.type == "agent_end" then
        done = true
      end
    end)

    assert(client:call_sync("prompt", 3000, "first question"))
    assert(vim.wait(3000, function()
      return done
    end))
    done = false
    assert(client:call_sync("prompt", 3000, "second question"))
    assert(vim.wait(3000, function()
      return done
    end))

    local before_state = assert(client:call_sync("get_state", 3000))
    local before_entries = assert(client:call_sync("get_entries", 3000, nil))
    assert(#before_entries.entries == 4)
    local second_user_id = before_entries.entries[3].id

    local bad_res, bad_err = client:call_sync("fork", 3000, before_entries.entries[2].id)
    assert(bad_res == nil and type(bad_err) == "string")

    local forked = assert(client:call_sync("fork", 3000, second_user_id))
    assert(forked.fork.text == "second question" and forked.fork.cancelled == false)
    assert(forked.state.sessionId ~= before_state.sessionId)
    assert(forked.state.sessionFile ~= before_state.sessionFile)

    local after_entries = assert(client:call_sync("get_entries", 3000, nil))
    assert(#after_entries.entries == 2)
    assert(after_entries.leafId == before_entries.entries[2].id)
    local header = vim.json.decode(vim.fn.readfile(forked.state.sessionFile)[1])
    assert(header.parentSession == before_state.sessionFile)
  end)
end)

test("agent is_transport_error distinguishes transport errors from RPC rejections", function()
  local agent = require("pide.transport_pi")
  assert(agent.is_transport_error("rpc timeout"))
  assert(agent.is_transport_error("rpc write failed: broken pipe"))
  assert(agent.is_transport_error("agent exited (code=1)"))
  assert(not agent.is_transport_error("queue locked"))
end)

test("agent validate_ui_reply enforces method-specific reply fields", function()
  local agent = require("pide.transport_pi")
  assert(agent.validate_ui_reply({ confirmed = true }, "confirm"))
  assert(agent.validate_ui_reply({ cancelled = true }, "confirm"))
  local ok_bad_confirm, err_bad_confirm = agent.validate_ui_reply({ value = "yes" }, "confirm")
  assert(not ok_bad_confirm and err_bad_confirm:find("confirm", 1, true))

  for _, method in ipairs({ "select", "input", "editor" }) do
    assert(agent.validate_ui_reply({ value = "ok" }, method))
    assert(agent.validate_ui_reply({ cancelled = true }, method))
    local ok_bad, err_bad = agent.validate_ui_reply({ confirmed = true }, method)
    assert(not ok_bad and err_bad:find(method, 1, true))
  end

  local ok_unk, err_unk = agent.validate_ui_reply({ value = "x" }, "notify")
  assert(not ok_unk and err_unk:find("unsupported", 1, true))
end)

test("settlement tracker defers across auto-retry and settles once on agent_settled", function()
  local agent = require("pide.transport_pi")

  local t_ok = agent.new_settlement_tracker({ expects_agent_settled = true, active = true })
  assert(not t_ok:observe({ type = "agent_start" }).settled)
  assert(not t_ok:observe({
    type = "message_end",
    message = { role = "assistant", stopReason = "error", errorMessage = "529 overloaded" },
  }).settled)
  assert(not t_ok:observe({ type = "agent_end", willRetry = true }).settled)
  assert(not t_ok:observe({ type = "auto_retry_start", attempt = 1 }).settled)
  assert(not t_ok:observe({ type = "agent_start" }).settled)
  assert(not t_ok:observe({
    type = "message_end",
    message = { role = "assistant", stopReason = "stop" },
  }).settled)
  assert(not t_ok:observe({ type = "auto_retry_end", success = true, attempt = 1 }).settled)
  assert(not t_ok:observe({ type = "agent_end", willRetry = false }).settled)
  local res_ok = t_ok:observe({ type = "agent_settled", aborted = false })
  assert(res_ok.settled == true and res_ok.aborted == false and res_ok.error == nil)
  assert(t_ok:observe({ type = "agent_settled", aborted = false }).settled == false)

  local t_fail = agent.new_settlement_tracker({ expects_agent_settled = true, active = true })
  assert(not t_fail:observe({ type = "agent_start" }).settled)
  assert(not t_fail:observe({
    type = "message_end",
    message = { role = "assistant", stopReason = "error", errorMessage = "529 overloaded" },
  }).settled)
  assert(not t_fail:observe({ type = "agent_end", willRetry = true }).settled)
  assert(not t_fail:observe({ type = "auto_retry_start", attempt = 1 }).settled)
  assert(not t_fail:observe({ type = "agent_end", willRetry = false }).settled)
  assert(not t_fail:observe({
    type = "auto_retry_end",
    success = false,
    attempt = 1,
    finalError = "quota exhausted",
  }).settled)
  local res_fail = t_fail:observe({ type = "agent_settled", aborted = false })
  assert(res_fail.settled == true and res_fail.error == "quota exhausted")
end)

test("settlement tracker defers across overflow compaction recovery", function()
  local agent = require("pide.transport_pi")

  local t_compact = agent.new_settlement_tracker({ expects_agent_settled = true, active = true })
  assert(not t_compact:observe({ type = "agent_start" }).settled)
  assert(not t_compact:observe({
    type = "message_end",
    message = { role = "assistant", stopReason = "error", errorMessage = "context overflow" },
  }).settled)
  assert(not t_compact:observe({ type = "agent_end", willRetry = false }).settled)
  assert(not t_compact:observe({ type = "compaction_start", reason = "overflow" }).settled)
  assert(not t_compact:observe({
    type = "compaction_end",
    reason = "overflow",
    aborted = false,
    willRetry = true,
  }).settled)
  assert(not t_compact:observe({ type = "agent_start" }).settled)
  assert(not t_compact:observe({
    type = "message_end",
    message = { role = "assistant", stopReason = "stop" },
  }).settled)
  assert(not t_compact:observe({ type = "agent_end", willRetry = false }).settled)
  local res = t_compact:observe({ type = "agent_settled", aborted = false })
  assert(res.settled == true and res.aborted == false and res.error == nil)
end)

test("settlement tracker handles legacy agent_end queue deferral and inactive errors", function()
  local agent = require("pide.transport_pi")

  local t_legacy = agent.new_settlement_tracker({ active = true })
  assert(not t_legacy:observe({ type = "agent_start" }).settled)
  assert(
    not t_legacy:observe({ type = "queue_update", steering = {}, followUp = { "next" } }).settled
  )
  assert(not t_legacy:observe({ type = "agent_end" }).settled)
  assert(not t_legacy:observe({ type = "queue_update", steering = {}, followUp = {} }).settled)
  local res = t_legacy:observe({ type = "agent_end" })
  assert(res.settled == true and res.error == nil)
  assert(t_legacy:observe({ type = "agent_end" }).settled == false)

  local t_inactive = agent.new_settlement_tracker({ active = false })
  local err_res = t_inactive:observe({ type = "error", error = "pre-start failure" })
  assert(
    err_res.settled == true and err_res.aborted == false and err_res.error == "pre-start failure"
  )
end)

test("agent ui_request_queue orders entries, resolves by key, and tracks expiry history", function()
  local agent = require("pide.transport_pi")
  local fake_client = {
    id = "c1",
    is_alive = function()
      return true
    end,
  }
  local q = agent.new_ui_request_queue({ max_history = 2 })
  local key_a = agent.make_ui_request_key("c1", "thread", "t1", "req-a")
  local key_b = agent.make_ui_request_key("c1", "thread", "t1", "req-b")
  local e_a, added_a = q:enqueue({
    key = key_a,
    request_id = "req-a",
    method = "confirm",
    client = fake_client,
    client_id = "c1",
    request = { id = "req-a", request_key = key_a },
  })
  assert(added_a and e_a and q:head().id == "req-a")
  local _, dup_a = q:enqueue({
    key = key_a,
    request_id = "req-a",
    method = "confirm",
    client = fake_client,
    client_id = "c1",
    request = { id = "req-a", request_key = key_a },
  })
  assert(not dup_a)
  local e_b, added_b = q:enqueue({
    key = key_b,
    request_id = "req-b",
    method = "select",
    client = fake_client,
    client_id = "c1",
    request = { id = "req-b", request_key = key_b },
  })
  assert(added_b and e_b and q:count() == 2)

  local amb_entry, amb_err = q:lookup(nil, fake_client)
  assert(amb_entry == nil and amb_err:find("multiple", 1, true))
  local found_b = assert(q:lookup(key_b, fake_client))
  assert(found_b == e_b)
  assert(q:mark_resolved(e_b))
  local _, resolved_err = q:lookup(key_b, fake_client)
  assert(resolved_err:find("already resolved", 1, true))
  assert(q:lookup(nil, fake_client) == e_a)
  q:dispose()
  assert(q:count() == 0)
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
