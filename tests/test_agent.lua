local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local agent = require("pide.transport_pi")
local process = require("pide.process")
local util = require("pide.util")

local uv = vim.uv
local suite = helpers.new_suite("agent")

local function with_mock_client(prefix_or_opts, fn)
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
  helpers.assert_eq(ok, true)
  helpers.assert_eq(err, nil)
  helpers.assert_eq(next(client._pending), nil)

  assert(vim.wait(3000, function()
    return done
  end))
  unsub()
  helpers.assert_eq(#errors, 0)
  return table.concat(deltas)
end

suite.test("agent reassembles split and sticky JSONL chunks and parses get_state", function()
  with_mock_client("agent-framing", function(client, dir)
    local state = assert(client:call_sync("get_state", 8000))
    helpers.assert_eq(type(state.sessionId), "string")
    assert(state.sessionId ~= "")
    helpers.assert_eq(type(state.sessionFile), "string")
    assert(util.is_path_within(state.sessionFile, dir))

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
    helpers.assert_eq(table.concat(deltas), "part-A part-B")
  end)
end)

suite.test("agent get_entries supports since cursor and falls back on unknown cursor", function()
  with_mock_client("agent-entries", function(client)
    run_turn_and_wait(client, "entry test")

    local full = assert(client:call_sync("get_entries", 3000, nil))
    helpers.assert_eq(#full.entries, 2)
    assert(full.leafId ~= nil)
    local inc = assert(client:call_sync("get_entries", 3000, full.leafId))
    helpers.assert_eq(#inc.entries, 0)
    local repull = assert(client:call_sync("get_entries", 3000, "nonexistent-leaf"))
    helpers.assert_eq(#repull.entries, 2)
  end)
end)

suite.test("agent resyncs clamped thinking level via get_state", function()
  with_mock_client("agent-sync", function(client)
    local synced = assert(client:call_sync("set_thinking_level", 3000, "ultra"))
    helpers.assert_eq(synced.thinkingLevel, "minimal")
  end)
end)

suite.test("agent stop terminates grandchild holding inherited stdout without hanging", function()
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

suite.test("agent spawn with empty provider omits leading slash in --model", function()
  helpers.with_workspace({
    prefix = "agent-empty-provider",
    create_repo = false,
    setup = false,
  }, function(ctx)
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
    helpers.assert_eq(type(state), "table", tostring(st_err))
    helpers.assert_eq(state.model.id, "gpt-5.2")
    helpers.assert_eq(state.model.provider, "mock-provider")
  end)
end)

suite.test(
  "agent multicast subscribe fans out events and exits with idempotent unsubscribe",
  function()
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

      local sub_a_deltas, sub_b_ends, exit_count = {}, 0, 0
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
      helpers.assert_eq(table.concat(sub_a_deltas), "echo:first")

      unsub_a()
      unsub_a()
      assert(client:call_sync("prompt", 3000, "second"))
      assert(vim.wait(3000, function()
        return spawn_ends == 2 and sub_b_ends == 2
      end))
      helpers.assert_eq(table.concat(sub_a_deltas), "echo:first")

      client:stop({ grace_ms = 50, term_ms = 100 })
      assert(vim.wait(3000, function()
        return exit_count == 2
      end))
    end)
  end
)

suite.test("agent multicast subscribe fans out malformed stdout and stderr errors", function()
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
    ctx.on_cleanup("stop err client", function()
      if err_client:is_alive() then
        err_client:stop({ grace_ms = 50, term_ms = 100 })
      end
    end)
    local errs_1, errs_2, err_exited = {}, {}, false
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
    helpers.assert_eq(errs_1, errs_2)
  end)
end)

suite.test("agent spawn rejects unknown leave_policy", function()
  local bad, bad_err = agent.spawn({
    command = { helpers.PYTHON, "-V" },
    no_session = true,
    leave_policy = "invalid",
  })
  helpers.assert_eq(bad, nil)
  helpers.assert_contains(bad_err, "invalid leave_policy")
end)

suite.test(
  "agent leave_policy detach survives VimLeavePre while default stop terminates",
  function()
    helpers.with_workspace({
      prefix = "agent-leave-policy",
      create_repo = false,
      setup = false,
    }, function(ctx)
      local stop_client, detach_client = nil, nil
      ctx.on_cleanup("stop test clients", function()
        if stop_client and stop_client:is_alive() then
          stop_client:stop({ grace_ms = 50, term_ms = 100 })
        end
        if detach_client and detach_client:is_alive() then
          detach_client:stop({ grace_ms = 50, term_ms = 100 })
        end
      end)

      stop_client = assert(agent.spawn({
        command = ctx.cmd,
        cwd = ctx.run_dir,
        no_session = true,
      }))
      detach_client = assert(agent.spawn({
        command = ctx.cmd,
        cwd = ctx.run_dir,
        no_session = true,
        leave_policy = "detach",
      }))
      helpers.assert_eq(stop_client.leave_policy, "stop")
      helpers.assert_eq(detach_client.leave_policy, "detach")
      local stop_pid = assert(stop_client.pid)
      local detach_pid = assert(detach_client.pid)

      vim.api.nvim_exec_autocmds("VimLeavePre", {})

      helpers.assert_eq(stop_client:is_alive(), false)
      assert(vim.wait(2000, function()
        return not process.is_pid_alive(stop_pid)
      end))
      helpers.assert_eq(detach_client:is_alive(), true)
      helpers.assert_eq(process.is_pid_alive(detach_pid), true)
      helpers.assert_eq(type(detach_client:call_sync("get_state", 3000)), "table")
    end)
  end
)

if not util.is_windows() then
  suite.test("agent leave_policy detach survives child Neovim exit on POSIX", function()
    helpers.with_workspace({
      prefix = "agent-leave-child",
      create_repo = false,
      setup = false,
    }, function(ctx)
      local meta_file = ctx.run_dir .. "/leave_pids.json"
      local sleeper = ctx.run_dir .. "/detach_sleeper.py"
      vim.fn.writefile({ "import time", "time.sleep(30)" }, sleeper)
      local leaked_pid, stop_pid = nil, nil
      ctx.on_cleanup("kill detached sleeper", function()
        if leaked_pid == nil and vim.fn.filereadable(meta_file) == 1 then
          local ok, decoded = pcall(function()
            return vim.json.decode(helpers.read_file(meta_file))
          end)
          if ok and type(decoded) == "table" then
            leaked_pid = decoded.detach_pid
            stop_pid = decoded.stop_pid
          end
        end
        local function kill_pid(pid)
          if pid and process.is_pid_alive(pid) then
            pcall(uv.kill, -pid, "sigkill")
            pcall(uv.kill, pid, "sigkill")
            vim.wait(3000, function()
              return not process.is_pid_alive(pid)
            end)
          end
        end
        kill_pid(leaked_pid)
        kill_pid(stop_pid)
      end)

      helpers.run_child_nvim(
        string.format(
          [[
        local agent = require("pide.transport_pi")
        local stop_c = assert(agent.spawn({
          command = { %q, "-u", %q }, cwd = %q, no_session = true, leave_policy = "stop",
        }))
        local detach_c = assert(agent.spawn({
          command = { %q, "-u", %q }, cwd = %q, no_session = true, leave_policy = "detach",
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
      stop_pid = pids.stop_pid
      assert(vim.wait(2000, function()
        return not process.is_pid_alive(pids.stop_pid)
      end))
      helpers.assert_eq(
        process.is_pid_alive(pids.detach_pid),
        true,
        "detached client process must survive normal VimLeavePre exit on POSIX"
      )
    end)
  end)
end

suite.test("agent clone rejects empty session and switches session via get_state", function()
  with_mock_client("agent-clone", function(client)
    local empty_res, empty_err = client:call_sync("clone", 3000)
    helpers.assert_eq(empty_res, nil)
    helpers.assert_contains(empty_err, "not been saved")

    run_turn_and_wait(client, "before clone")
    local orig = assert(client:call_sync("get_state", 3000))
    local orig_file_body = helpers.read_file(orig.sessionFile)

    local cloned, clone_err = client:call_sync("clone", 3000)
    helpers.assert_eq(clone_err, nil)
    helpers.assert_eq(cloned.clone.cancelled, false)
    assert(cloned.state.sessionId ~= orig.sessionId)
    assert(cloned.state.sessionFile ~= orig.sessionFile)
    helpers.assert_eq(client.session_id, cloned.state.sessionId)
    helpers.assert_eq(client.session_file, cloned.state.sessionFile)

    run_turn_and_wait(client, "after clone")
    helpers.assert_eq(helpers.read_file(orig.sessionFile), orig_file_body)
  end)
end)

suite.test("agent get_tree returns session hierarchy and leafId", function()
  with_mock_client("agent-tree", function(client)
    local empty_tree = assert(client:call_sync("get_tree", 3000))
    helpers.assert_eq(empty_tree.tree, {})
    helpers.assert_eq(empty_tree.leafId, vim.NIL)

    run_turn_and_wait(client, "tree root")
    local tree = assert(client:call_sync("get_tree", 3000))
    helpers.assert_eq(#tree.tree, 1)
    local root = tree.tree[1]
    helpers.assert_eq(root.entry.message.role, "user")
    helpers.assert_eq(#root.children, 1)
    local leaf = root.children[1]
    helpers.assert_eq(leaf.entry.message.role, "assistant")
    helpers.assert_eq(leaf.entry.parentId, root.entry.id)
    helpers.assert_eq(tree.leafId, leaf.entry.id)
  end)
end)

suite.test("agent get_session_stats reports zeroed initial usage and context window", function()
  with_mock_client("agent-stats-init", function(client)
    local initial = assert(client:call_sync("get_session_stats", 3000))
    helpers.assert_eq(type(initial.sessionId), "string")
    assert(initial.sessionId ~= "")
    helpers.assert_eq(type(initial.sessionFile), "string")
    assert(initial.sessionFile ~= "")
    helpers.assert_eq(initial.userMessages, 0)
    helpers.assert_eq(initial.assistantMessages, 0)
    helpers.assert_eq(initial.totalMessages, 0)
    helpers.assert_eq(initial.tokens.total, 0)
    helpers.assert_eq(initial.cost, 0)
    helpers.assert_eq(initial.contextUsage.tokens, vim.NIL)
    helpers.assert_eq(initial.contextUsage.percent, vim.NIL)
    assert(initial.contextUsage.contextWindow > 0)
  end)
end)

suite.test(
  "agent get_session_stats aggregates tool usage and clears contextUsage after compact",
  function()
    with_mock_client("agent-stats-turn", function(client)
      run_turn_and_wait(client, "TOOL:read")
      local done, async_ok, stats = false, nil, nil
      client:get_session_stats(function(ok, data)
        async_ok, stats = ok, data
        done = true
      end)
      assert(vim.wait(3000, function()
        return done
      end))
      helpers.assert_eq(async_ok, true)
      helpers.assert_eq({
        stats.userMessages,
        stats.assistantMessages,
        stats.toolCalls,
        stats.toolResults,
        stats.totalMessages,
      }, { 1, 2, 1, 1, 4 })
      assert(stats.tokens.input > 0)
      assert(stats.tokens.output > 0)
      helpers.assert_eq(
        stats.tokens.total,
        stats.tokens.input + stats.tokens.output + stats.tokens.cacheRead + stats.tokens.cacheWrite
      )
      assert(stats.cost > 0)
      assert(stats.contextUsage.tokens > 0)
      assert(stats.contextUsage.percent > 0)

      assert(client:call_sync("compact", 3000))
      local compacted = assert(client:call_sync("get_session_stats", 3000))
      helpers.assert_eq(compacted.contextUsage.tokens, vim.NIL)
      helpers.assert_eq(compacted.contextUsage.percent, vim.NIL)
    end)
  end
)

suite.test("agent get_available_thinking_levels returns levels including max", function()
  with_mock_client("agent-thinking-levels", function(client)
    local res = assert(client:call_sync("get_available_thinking_levels", 3000))
    helpers.assert_eq(res.levels, { "off", "minimal", "low", "medium", "high", "xhigh", "max" })
  end)
end)

suite.test("agent get_commands returns command descriptors", function()
  with_mock_client("agent-commands", function(client)
    local res = assert(client:call_sync("get_commands", 3000))
    helpers.assert_eq(type(res.commands), "table")
    assert(#res.commands >= 1)
    helpers.assert_eq(type(res.commands[1].name), "string")
    helpers.assert_eq(type(res.commands[1].source), "string")
    helpers.assert_eq(type(res.commands[1].sourceInfo), "table")
  end)
end)

suite.test("agent notify writes one-way stdin frame without registering pending RPC", function()
  with_mock_client("agent-notify", function(client)
    local reply = run_ui_input_turn(client, "confirm", function(ui_req)
      return client:notify({
        type = "extension_ui_response",
        id = ui_req.id,
        cancelled = true,
      })
    end)
    helpers.assert_eq(reply, "ui:cancelled")
  end)
end)

suite.test(
  "agent extension_ui_response sends confirmed, value, and cancelled replies without RPC response",
  function()
    with_mock_client("agent-ext-ui", function(client)
      local cases = {
        { method = "confirm", reply = { confirmed = true }, expect = "ui:confirmed:true" },
        { method = "input", reply = { value = "chosen" }, expect = "ui:value:chosen" },
        { method = "select", reply = { cancelled = true }, expect = "ui:cancelled" },
      }
      local errors, response_events = {}, 0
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
        helpers.assert_eq(reply, item.expect)
      end

      local ok, err = client:extension_ui_response("ui-orphan", { confirmed = false })
      helpers.assert_eq(ok, true)
      helpers.assert_eq(err, nil)
      helpers.assert_eq(next(client._pending), nil)
      helpers.assert_eq(type(client:call_sync("get_state", 3000)), "table")
      helpers.assert_eq(response_events, 0)
      helpers.assert_eq(#errors, 0)
    end)
  end
)

suite.test("agent notify and extension_ui_response reject invalid arguments", function()
  with_mock_client("agent-oneway-invalid", function(client)
    local nil_ok, nil_err = client:notify(nil)
    helpers.assert_eq(nil_ok, false)
    assert(type(nil_err) == "string")

    local bad_notifies = {
      "not-a-table",
      {},
      { type = "" },
      { type = "extension_ui_response", bad = function() end },
    }
    for _, payload in ipairs(bad_notifies) do
      local ok, err = client:notify(payload)
      helpers.assert_eq(ok, false)
      assert(type(err) == "string")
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
      helpers.assert_eq(ok, false)
      assert(type(err) == "string")
    end
    helpers.assert_eq(next(client._pending), nil)
  end)
end)

suite.test("agent new RPC and one-way methods report errors on stopped client", function()
  with_mock_client("agent-dead-methods", function(client)
    client:stop({ grace_ms = 50, term_ms = 100 })
    helpers.assert_eq(client:is_alive(), false)

    for _, method in ipairs({
      "clone",
      "get_tree",
      "get_session_stats",
      "get_available_thinking_levels",
      "get_commands",
    }) do
      local data, err = client:call_sync(method, 1000)
      helpers.assert_eq(data, nil)
      helpers.assert_eq(err, "agent process is not running")
    end

    local n_ok, n_err =
      client:notify({ type = "extension_ui_response", id = "ui-1", cancelled = true })
    helpers.assert_eq(n_ok, false)
    helpers.assert_eq(n_err, "agent process is not running")

    local ui_ok, ui_err = client:extension_ui_response("ui-1", { cancelled = true })
    helpers.assert_eq(ui_ok, false)
    helpers.assert_eq(ui_err, "agent process is not running")
  end)
end)

suite.test("process classify_probe keeps permission-denied targets alive", function()
  helpers.assert_eq(process.classify_probe(true, nil), true)
  helpers.assert_eq(process.classify_probe(nil, "EPERM"), true)
  helpers.assert_eq(process.classify_probe(nil, "EACCES"), true)
  helpers.assert_eq(process.classify_probe(nil, "ESRCH"), false)
end)

suite.test("process build_cmd_shim quotes spaces and escapes cmd.exe metacharacters", function()
  local shim = process.build_cmd_shim([[C:\Program Files\pi.cmd]], { "--mode", "rpc mode" })
  helpers.assert_eq(shim, [==[""C:\Program Files\pi.cmd" --mode "rpc mode""]==])
  local meta = process.build_cmd_shim([[C:\pi.cmd]], { "a&b|c", "x<y>z", "p^q(r)s" })
  helpers.assert_eq(meta, [==[""C:\pi.cmd" a^&b^|c x^<y^>z p^^q^(r^)s"]==])
end)

suite.test(
  "process resolve_command returns argv as-is for resolvable executables and errors when missing",
  function()
    local found = assert(process.resolve_command({ "pi", "--mode", "rpc" }, {
      exepath = function(name)
        return name == "pi" and "/usr/local/bin/pi" or ""
      end,
    }))
    helpers.assert_eq(found.verbatim, false)
    helpers.assert_eq(found.argv, { "pi", "--mode", "rpc" })
    helpers.assert_eq(found.display, "/usr/local/bin/pi --mode rpc")

    local missing, err = process.resolve_command({ "pi" }, {
      exepath = function()
        return ""
      end,
    })
    helpers.assert_eq(missing, nil)
    helpers.assert_eq(err, "agent executable not found: pi")
  end
)

suite.test("process resolve_command wraps .cmd shims in a verbatim cmd.exe plan", function()
  local plan = assert(process.resolve_command({ "pi", "--mode", "rpc" }, {
    exepath = function(name)
      return name == "pi.cmd" and [[C:\Program Files\nodejs\pi.cmd]] or ""
    end,
  }))
  helpers.assert_eq(plan.verbatim, true)
  helpers.assert_eq(plan.argv, {
    "cmd.exe",
    "/d",
    "/s",
    "/c",
    [==[""C:\Program Files\nodejs\pi.cmd" --mode rpc"]==],
  })
  helpers.assert_eq(plan.display, table.concat(plan.argv, " "))

  local direct = assert(process.resolve_command({ "pi" }, {
    exepath = function(name)
      return name == "pi" and [[C:\x\pi.cmd]] or ""
    end,
  }))
  helpers.assert_eq(direct.verbatim, true)
  helpers.assert_eq(direct.argv[5], [==[""C:\x\pi.cmd""]==])
end)

suite.test("agent prompt, steer, and follow_up send images[] and omit empty images", function()
  with_mock_client({
    prefix = "agent-images",
    reply_rules = {
      rules = {
        { contains = "first-img", delay_ms = 180, reply = "ok-first" },
        { contains = "steer-img", reply = "ok-steer" },
        { contains = "follow-img", reply = "ok-follow" },
      },
    },
  }, function(client)
    local done = false
    client:subscribe(function(ev)
      if ev.type == "agent_end" then
        done = true
      end
    end)

    local img_png = { type = "image", data = vim.base64.encode("png-1"), mimeType = "image/png" }
    local img_jpg = { type = "image", data = vim.base64.encode("jpg-2"), mimeType = "image/jpeg" }
    local img_webp = { type = "image", data = vim.base64.encode("webp-3"), mimeType = "image/webp" }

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
    helpers.assert_eq(user_entries, {
      { { type = "text", text = "first-img" }, img_png },
      { { type = "text", text = "steer-img" }, img_jpg },
      { { type = "text", text = "follow-img" }, img_webp },
    })

    done = false
    local _ = assert(client:call_sync("prompt", 3000, "plain-text", {}))
    assert(vim.wait(3000, function()
      return done
    end))
    local after = assert(client:call_sync("get_entries", 3000, nil))
    local last_user = after.entries[#after.entries - 1].message.content
    helpers.assert_eq(last_user, { { type = "text", text = "plain-text" } })
  end)
end)

suite.test(
  "mock_pi injects command faults with interleaved events and records trace log",
  function()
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

      local _ = assert(client:call_sync("prompt", 3000, "HOLD:fault"))
      _ = assert(client:call_sync("follow_up", 3000, "queued-a"))
      _ = assert(client:call_sync("follow_up", 3000, "queued-b"))

      local rej_res, rej_err = client:call_sync("clear_queue", 3000)
      helpers.assert_eq({ rej_res, rej_err }, { nil, "queue locked" })
      local st_rej = assert(client:call_sync("get_state", 3000))
      helpers.assert_eq(st_rej.pendingMessageCount, 2)

      local drop_res, drop_err = client:call_sync("clear_queue", 200)
      helpers.assert_eq({ drop_res, drop_err }, { nil, "rpc timeout" })
      local st_drop = assert(client:call_sync("get_state", 3000))
      helpers.assert_eq(st_drop.pendingMessageCount, 0)

      local acc_res = assert(client:call_sync("clear_queue", 3000))
      helpers.assert_eq({ #acc_res.steering, #acc_res.followUp }, { 0, 0 })
      _ = assert(client:call_sync("abort", 3000))

      local ui_methods = {}
      for _, ev in ipairs(seen_events) do
        if ev.type == "extension_ui_request" then
          ui_methods[ev.method] = true
        end
      end
      helpers.assert_eq(ui_methods, { setWidget = true, notify = true })

      local has_spawn, has_dropped, clear_cmds = false, false, 0
      for _, rec in ipairs(helpers.read_jsonl(ctx.trace_log)) do
        if rec.kind == "spawn" then
          has_spawn = true
        elseif rec.kind == "response_dropped" and rec.command == "clear_queue" then
          has_dropped = true
        elseif rec.kind == "command" and rec.type == "clear_queue" then
          clear_cmds = clear_cmds + 1
        end
      end
      helpers.assert_eq({ has_spawn, has_dropped, clear_cmds }, { true, true, 3 })
    end)
  end
)

suite.test("mock_pi emits Pi 1.10 queue_update and agent_settled events when enabled", function()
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
    helpers.assert_eq(has_queue_update, true)
  end)
end)

suite.test("agent fork branches from a user message into a new session file", function()
  with_mock_client("agent-fork", function(client)
    run_turn_and_wait(client, "first question")
    run_turn_and_wait(client, "second question")

    local before_state = assert(client:call_sync("get_state", 3000))
    local before_entries = assert(client:call_sync("get_entries", 3000, nil))
    helpers.assert_eq(#before_entries.entries, 4)
    local second_user_id = before_entries.entries[3].id

    local bad_res, bad_err = client:call_sync("fork", 3000, before_entries.entries[2].id)
    helpers.assert_eq(bad_res, nil)
    helpers.assert_eq(type(bad_err), "string")

    local forked = assert(client:call_sync("fork", 3000, second_user_id))
    helpers.assert_eq(forked.fork.text, "second question")
    helpers.assert_eq(forked.fork.cancelled, false)
    assert(forked.state.sessionId ~= before_state.sessionId)
    assert(forked.state.sessionFile ~= before_state.sessionFile)

    local after_entries = assert(client:call_sync("get_entries", 3000, nil))
    helpers.assert_eq(#after_entries.entries, 2)
    helpers.assert_eq(after_entries.leafId, before_entries.entries[2].id)
    local header = vim.json.decode(vim.fn.readfile(forked.state.sessionFile)[1])
    helpers.assert_eq(header.parentSession, before_state.sessionFile)
  end)
end)

suite.test("agent is_transport_error distinguishes transport errors from RPC rejections", function()
  helpers.assert_eq(agent.is_transport_error("rpc timeout"), true)
  helpers.assert_eq(agent.is_transport_error("rpc write failed: broken pipe"), true)
  helpers.assert_eq(agent.is_transport_error("agent exited (code=1)"), true)
  helpers.assert_eq(agent.is_transport_error("queue locked"), false)
end)

suite.test("agent validate_ui_reply enforces method-specific reply fields", function()
  assert(agent.validate_ui_reply({ confirmed = true }, "confirm"))
  assert(agent.validate_ui_reply({ cancelled = true }, "confirm"))
  local ok_bad_confirm, err_bad_confirm = agent.validate_ui_reply({ value = "yes" }, "confirm")
  helpers.assert_eq(ok_bad_confirm, false)
  helpers.assert_contains(err_bad_confirm, "confirm")

  for _, method in ipairs({ "select", "input", "editor" }) do
    assert(agent.validate_ui_reply({ value = "ok" }, method))
    assert(agent.validate_ui_reply({ cancelled = true }, method))
    local ok_bad, err_bad = agent.validate_ui_reply({ confirmed = true }, method)
    helpers.assert_eq(ok_bad, false)
    helpers.assert_contains(err_bad, method)
  end

  local ok_unk, err_unk = agent.validate_ui_reply({ value = "x" }, "notify")
  helpers.assert_eq(ok_unk, false)
  helpers.assert_contains(err_unk, "unsupported")
end)

suite.test(
  "settlement tracker defers across successful auto-retry and settles once on agent_settled",
  function()
    local tracker = agent.new_settlement_tracker({ expects_agent_settled = true, active = true })
    local events = {
      { type = "agent_start" },
      {
        type = "message_end",
        message = { role = "assistant", stopReason = "error", errorMessage = "529 overloaded" },
      },
      { type = "agent_end", willRetry = true },
      { type = "auto_retry_start", attempt = 1 },
      { type = "agent_start" },
      { type = "message_end", message = { role = "assistant", stopReason = "stop" } },
      { type = "auto_retry_end", success = true, attempt = 1 },
      { type = "agent_end", willRetry = false },
    }
    for _, ev in ipairs(events) do
      helpers.assert_eq(tracker:observe(ev).settled, false)
    end
    local res_ok = tracker:observe({ type = "agent_settled", aborted = false })
    helpers.assert_eq(res_ok, { settled = true, aborted = false, error = nil })
    helpers.assert_eq(tracker:observe({ type = "agent_settled", aborted = false }).settled, false)
  end
)

suite.test("settlement tracker preserves finalError when auto-retry fails", function()
  local tracker = agent.new_settlement_tracker({ expects_agent_settled = true, active = true })
  local events = {
    { type = "agent_start" },
    {
      type = "message_end",
      message = { role = "assistant", stopReason = "error", errorMessage = "529 overloaded" },
    },
    { type = "agent_end", willRetry = true },
    { type = "auto_retry_start", attempt = 1 },
    { type = "agent_end", willRetry = false },
    { type = "auto_retry_end", success = false, attempt = 1, finalError = "quota exhausted" },
  }
  for _, ev in ipairs(events) do
    helpers.assert_eq(tracker:observe(ev).settled, false)
  end
  local res_fail = tracker:observe({ type = "agent_settled", aborted = false })
  helpers.assert_eq(res_fail, { settled = true, aborted = false, error = "quota exhausted" })
end)

suite.test("settlement tracker defers across overflow compaction recovery", function()
  local tracker = agent.new_settlement_tracker({ expects_agent_settled = true, active = true })
  local events = {
    { type = "agent_start" },
    {
      type = "message_end",
      message = { role = "assistant", stopReason = "error", errorMessage = "context overflow" },
    },
    { type = "agent_end", willRetry = false },
    { type = "compaction_start", reason = "overflow" },
    { type = "compaction_end", reason = "overflow", aborted = false, willRetry = true },
    { type = "agent_start" },
    { type = "message_end", message = { role = "assistant", stopReason = "stop" } },
    { type = "agent_end", willRetry = false },
  }
  for _, ev in ipairs(events) do
    helpers.assert_eq(tracker:observe(ev).settled, false)
  end
  local res = tracker:observe({ type = "agent_settled", aborted = false })
  helpers.assert_eq(res, { settled = true, aborted = false, error = nil })
end)

suite.test(
  "settlement tracker handles legacy agent_end queue deferral and inactive errors",
  function()
    local t_legacy = agent.new_settlement_tracker({ active = true })
    helpers.assert_eq(t_legacy:observe({ type = "agent_start" }).settled, false)
    helpers.assert_eq(
      t_legacy:observe({ type = "queue_update", steering = {}, followUp = { "next" } }).settled,
      false
    )
    helpers.assert_eq(t_legacy:observe({ type = "agent_end" }).settled, false)
    helpers.assert_eq(
      t_legacy:observe({ type = "queue_update", steering = {}, followUp = {} }).settled,
      false
    )
    helpers.assert_eq(t_legacy:observe({ type = "agent_end" }), { settled = true, aborted = false })
    helpers.assert_eq(t_legacy:observe({ type = "agent_end" }).settled, false)

    local t_inactive = agent.new_settlement_tracker({ active = false })
    helpers.assert_eq(
      t_inactive:observe({ type = "error", error = "pre-start failure" }),
      { settled = true, aborted = false, error = "pre-start failure" }
    )
  end
)

local function make_ui_request_spec(client, req_id, method, timeout_ms)
  local key = agent.make_ui_request_key(client.id, "thread", "t1", req_id)
  return {
    key = key,
    request_id = req_id,
    method = method or "confirm",
    client = client,
    client_id = client.id,
    request = { id = req_id, request_key = key },
    timeout_ms = timeout_ms,
  }
end

suite.test("agent ui_request_queue orders entries, deduplicates, and resolves by key", function()
  local fake_client = {
    id = "c1",
    is_alive = function()
      return true
    end,
  }
  local q = agent.new_ui_request_queue({ max_history = 2 })
  local spec_a = make_ui_request_spec(fake_client, "req-a", "confirm")
  local spec_b = make_ui_request_spec(fake_client, "req-b", "select")
  local e_a, added_a = q:enqueue(spec_a)
  helpers.assert_eq(added_a, true)
  helpers.assert_eq(q:head().id, "req-a")
  local _, dup_a = q:enqueue(spec_a)
  helpers.assert_eq(dup_a, false)

  local e_b, added_b = q:enqueue(spec_b)
  helpers.assert_eq(added_b, true)
  helpers.assert_eq(q:count(), 2)

  local amb_entry, amb_err = q:lookup(nil, fake_client)
  helpers.assert_eq(amb_entry, nil)
  helpers.assert_contains(amb_err, "multiple")
  local looked_b = assert(q:lookup(spec_b.key, fake_client))
  helpers.assert_eq(looked_b, e_b)
  helpers.assert_eq(q:mark_resolved(e_b), true)
  local _, resolved_err = q:lookup(spec_b.key, fake_client)
  helpers.assert_contains(resolved_err, "already resolved")
  helpers.assert_eq(q:lookup(nil, fake_client), e_a)
  q:dispose()
  helpers.assert_eq(q:count(), 0)
end)

suite.test("agent ui_request_queue prunes and clears expired entries and evicts history", function()
  local alive = function()
    return true
  end
  local fake_client = { id = "c1", is_alive = alive }
  local timeouts = 0
  local q = agent.new_ui_request_queue({
    max_history = 2,
    on_timeout = function()
      timeouts = timeouts + 1
    end,
  })
  local ok, err = pcall(function()
    local s1 = make_ui_request_spec(fake_client, "req-1", "confirm", 10)
    local s2 = make_ui_request_spec(fake_client, "req-2", "confirm", 10)
    local s3 = make_ui_request_spec(fake_client, "req-3", "select", 5000)
    local e1 = assert(q:enqueue(s1))
    assert(vim.wait(1000, function()
      return timeouts >= 1 and q:is_entry_expired(e1)
    end))
    local pruned = q:prune()
    helpers.assert_eq({ #pruned, pruned[1].reason }, { 1, "timeout" })
    helpers.assert_eq(q:is_expired_key(s1.key), true)
    local _, exp1_err = q:lookup(s1.key, fake_client)
    helpers.assert_contains(exp1_err, "ui request expired")

    local e2 = assert(q:enqueue(s2))
    assert(q:enqueue(s3))
    assert(vim.wait(1000, function()
      return timeouts >= 2 and q:is_entry_expired(e2)
    end))
    local cleared = q:clear("cancelled", { active_client = fake_client })
    helpers.assert_eq(
      { #cleared, cleared[1].reason, cleared[2].reason },
      { 2, "timeout", "cancelled" }
    )
    helpers.assert_eq(q:is_expired_key(s1.key), false)
    helpers.assert_eq(q:is_expired_key(s2.key), true)
    local _, exp2_err = q:lookup(s2.key, fake_client)
    helpers.assert_contains(exp2_err, "ui request expired")
    local _, evicted_err = q:lookup(s1.key, fake_client)
    helpers.assert_contains(evicted_err, "unknown or stale")
  end)
  helpers.finalize(ok, err, {
    function()
      q:dispose()
    end,
  })
end)

suite.run()
