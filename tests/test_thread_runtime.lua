local process = require("pide.process")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local uv = vim.uv

local suite = helpers.new_suite("thread runtime")
local test = suite.test

local function with_rt_ws(opts, fn)
  local ws_opts = type(opts) == "string" and { prefix = opts } or vim.deepcopy(opts or {})
  ws_opts.skip_git_cache_refresh = true
  helpers.with_workspace(ws_opts, fn)
end

local function send_ok(thread, tid, payload, opts)
  return assert(thread.send(tid, payload, opts))
end

local function spawn_ready_client(ctx)
  local agent = require("pide.transport_pi")
  local client = assert(agent.spawn({
    command = ctx.cmd,
    cwd = ctx.ws.root,
    session_dir = ctx.ws.root .. "/.pide/sessions",
  }))
  ctx.on_cleanup("stop test client", function()
    if client:is_alive() then
      client:stop({ grace_ms = 50, term_ms = 100 })
    end
  end)
  assert(client:call_sync("get_state", 3000))
  return client
end

local function with_ephemeral_env(prefix, fn)
  helpers.with_workspace({
    prefix = prefix,
    open_default = false,
    create_repo = false,
  }, function(ctx)
    local thread = require("pide.thread")
    local work_dir = ctx.run_dir .. "/work"
    assert(vim.fn.mkdir(work_dir, "p") == 1)

    local events, turn_completes = {}, {}
    thread.on_event(function(ev)
      table.insert(events, ev)
    end)
    thread.on_turn_complete(function(th, info)
      table.insert(turn_completes, { th = th, info = info })
    end)

    fn(thread, ctx, work_dir)

    helpers.assert_eq(vim.fn.isdirectory(work_dir .. "/.pide"), 0)
    helpers.assert_eq(#thread.list(), 0)
    helpers.assert_eq({ #events, #turn_completes, vim.o.busy }, { 0, 0, 0 })
  end)
end

local function assert_ephemeral_failure(res, expected_reason, expected_error)
  helpers.assert_eq({ res.ok, res.reason }, { false, expected_reason })
  if expected_error ~= nil then
    helpers.assert_eq(res.error, expected_error)
  else
    helpers.assert_eq(type(res.error), "string")
    assert(res.error ~= "")
  end
end

local function parse_cli_flags(argv)
  local flags = { no_session = false, no_tools = false, session_dir = false }
  for i, arg in ipairs(argv) do
    if arg == "--no-session" then
      flags.no_session = true
    elseif arg == "--no-tools" then
      flags.no_tools = true
    elseif arg == "--session-dir" then
      flags.session_dir = true
    elseif arg == "--thinking" then
      flags.thinking = argv[i + 1]
    end
  end
  return flags
end

local function write_argv_capture_wrapper(run_dir)
  local argv_file = run_dir .. "/argv.json"
  local wrapper = run_dir .. "/pi_wrapper.py"
  vim.fn.writefile({
    "import json, subprocess, sys",
    string.format("with open(%q, 'w', encoding='utf-8') as f:", argv_file),
    "    json.dump(sys.argv[1:], f)",
    -- Windows lacks execv replacement; keep wrapper alive as parent so transport tracks Pi exit.
    string.format(
      "sys.exit(subprocess.call([sys.executable, '-u', %q, *sys.argv[1:]]))",
      helpers.MOCK_PI
    ),
  }, wrapper)
  return wrapper, argv_file
end

local function append_crash_session_entries(session_file)
  local lines = vim.fn.readfile(session_file)
  local last_id = vim.json.decode(lines[#lines]).id
  local entries = {
    {
      type = "message",
      id = "e901",
      parentId = last_id,
      timestamp = "2026-04-17T12:34:56.789Z",
      message = {
        role = "user",
        content = {
          {
            type = "text",
            text = '<pide-system-updates version="1">\npide-system-keys: ["k-iso"]\n'
              .. "[run_result | subagents:r-iso | id=s1]\ncommitted\n"
              .. "</pide-system-updates>\n\nprior turn",
          },
        },
      },
    },
    {
      type = "message",
      id = "e902",
      parentId = "e901",
      message = {
        role = "assistant",
        content = {
          {
            type = "text",
            text = '<pide-system-updates version="1">\npide-system-keys: ["k-pending"]\n'
              .. "</pide-system-updates>\n\nassistant decoy",
          },
        },
      },
    },
    {
      type = "message",
      id = "e903",
      parentId = "e902",
      message = {
        role = "user",
        timestamp = 1767225600500,
        content = {
          {
            type = "text",
            text = '<pide-system-updates version="1">\npide-system-keys: ["k-ms"]\n'
              .. "[background_result | background:bg-ms | id=s2]\ncommitted\n"
              .. "</pide-system-updates>\n\nsecond turn",
          },
        },
      },
    },
    {
      type = "message",
      id = "e904",
      parentId = "e903",
      message = {
        role = "user",
        content = {
          {
            type = "text",
            text = 'quoted not at byte 0:\n<pide-system-updates version="1">\n'
              .. 'pide-system-keys: ["k-pending"]\n</pide-system-updates>',
          },
        },
      },
    },
  }
  for _, entry in ipairs(entries) do
    table.insert(lines, vim.json.encode(entry))
  end
  vim.fn.writefile(lines, session_file)
end

local RETRY_OK_RULE = {
  contains = "retry-ok",
  attempts = {
    {
      error = "529 overloaded",
      will_retry = true,
      after_events = {
        {
          type = "auto_retry_start",
          attempt = 1,
          maxAttempts = 2,
          errorMessage = "529 overloaded",
        },
      },
    },
    {
      reply = "recovered after retry",
      mid_events = { { type = "auto_retry_end", success = true, attempt = 1 } },
      will_retry = false,
    },
  },
}

local RETRY_FAIL_RULE = {
  contains = "retry-fail",
  attempts = {
    {
      error = "529 overloaded",
      will_retry = true,
      after_events = {
        {
          type = "auto_retry_start",
          attempt = 1,
          maxAttempts = 1,
          errorMessage = "529 overloaded",
        },
      },
    },
    {
      error = "still overloaded",
      will_retry = false,
      after_events = {
        {
          type = "auto_retry_end",
          success = false,
          attempt = 1,
          finalError = "retries exhausted",
        },
      },
    },
  },
}

local COMPACT_CONTINUE_RULE = {
  contains = "compact-continue",
  attempts = {
    {
      error = "context overflow",
      will_retry = false,
      after_events = {
        { type = "compaction_start", reason = "overflow" },
        {
          type = "compaction_end",
          reason = "overflow",
          result = { summary = "compacted" },
          aborted = false,
          willRetry = true,
        },
      },
    },
    { reply = "continued after compaction", will_retry = false },
  },
}

-- Core lifecycle & streaming

test("thread lazily materializes Pi session, isolates state, and streams turns", function()
  with_rt_ws("th-basic", function(ctx)
    local thread = require("pide.thread")
    local t1 = assert(thread.create({
      ws_id = ctx.ws.id,
      title = "Auth",
      provider = "mock-provider",
      model = "model-a",
      thinking = "low",
    }))
    local t2 = assert(thread.create({
      ws_id = ctx.ws.id,
      title = "Retry",
      provider = "mock-provider",
      model = "model-b",
      thinking = "high",
    }))

    assert(t1.backend_session_id == nil)
    assert(t2.backend_session_id == nil)
    local c_t2 = assert(thread.compact(t2.id))
    helpers.assert_eq(c_t2.compacted, false)
    assert(t2.backend_session_id == nil)

    local streamed = {}
    thread.on_event(function(ev)
      if ev.thread_id == t1.id and ev.type == "text_delta" then
        table.insert(streamed, ev.delta)
      end
    end)

    send_ok(thread, t1.id, "hello world")
    assert(t1.backend_session_id ~= nil)
    assert(t2.backend_session_id == nil)
    helpers.wait_for(function()
      return t1.status == "idle"
    end, 3000, "t1 should return idle")
    helpers.assert_eq(vim.o.busy, 0)
    helpers.assert_eq(table.concat(streamed), "echo:hello world")
    helpers.assert_eq({ #t1.messages, t1.messages[2].text }, { 2, "echo:hello world" })
    local _ = assert(thread.reconcile(t1.id))
    helpers.assert_eq(#t1.messages, 2)
  end)
end)

test("unviewed background thread marks unread on completion and set_viewed returns idle", function()
  with_rt_ws("th-unread", function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "Background" }))
    local _ = assert(thread.set_viewed(th.id, false))
    send_ok(thread, th.id, "background work")
    helpers.wait_for(function()
      return th.status == "unread"
    end, 3000, "unviewed completion should mark unread")

    ctx.on_cleanup("restore read_only", function()
      ctx.ws.store.read_only = false
    end)
    ctx.ws.store.read_only = true
    local ro_ok, ro_err = thread.set_viewed(th.id, true)
    ctx.ws.store.read_only = false
    helpers.assert_eq({ ro_ok, ro_err, th.status }, { false, "read_only", "unread" })

    -- Re-running verifies the rejected read-only call did not flip rt.viewed to true.
    send_ok(thread, th.id, "second background work")
    helpers.wait_for(function()
      return th.status == "unread"
    end, 3000, "second completion should still mark unread")

    local _ = assert(thread.set_viewed(th.id, true))
    helpers.assert_eq(th.status, "idle")
  end)
end)

test("abort stops an unbound running thread while keeping user queues intact", function()
  with_rt_ws("th-abort", function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "Abort" }))

    send_ok(thread, th.id, "HOLD:abort")
    helpers.assert_eq(th.status, "running")
    send_ok(thread, th.id, { text = "queued follow-up" })

    local res, err = thread.abort(th.id)
    assert(err == nil)
    helpers.assert_eq({ res.aborted, th.status }, { true, "idle" })
    helpers.assert_eq(
      { #th.queue.follow_up, th.queue.follow_up[1].text },
      { 1, "queued follow-up" }
    )
    helpers.assert_eq({ #th.queue.steering, th.composer_draft }, { 0, "" })
  end)
end)

test("interrupt and compact drain user queues into draft and preserve queue.system", function()
  with_rt_ws("th-rollback-int-cmp", function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "InterruptCompact" }))
    table.insert(th.queue.system, { id = "sys-2", text = "bg notice" })

    send_ok(thread, th.id, "HOLD:2")
    send_ok(thread, th.id, { text = "queued before interrupt", refs = { "ref:int" } })
    local int_res = assert(thread.interrupt(th.id, "fresh priority task"))
    helpers.assert_eq({ int_res.rolled.count, th.composer_draft }, { 1, "queued before interrupt" })
    helpers.wait_for(function()
      local last = th.messages[#th.messages]
      return th.status == "idle" and last and last.text == "echo:fresh priority task"
    end, 3000, "interrupt prompt should complete")

    th.composer_draft = ""
    send_ok(thread, th.id, "HOLD:3")
    send_ok(thread, th.id, { text = "queued before compact" })
    local cmp_res = assert(thread.compact(th.id))
    helpers.assert_eq({ cmp_res.compacted, cmp_res.rolled.count, th.status }, { true, 1, "idle" })
    helpers.assert_eq(th.composer_draft, "queued before compact")
    helpers.assert_eq({ #th.queue.system, th.queue.system[1].id }, { 1, "sys-2" })
  end)
end)

test("detach keeps Pi alive; restart reconciles entries and marks interrupted", function()
  with_rt_ws("th-restart", function(ctx)
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "Persist" }))
    send_ok(thread, th.id, "first completed turn")
    helpers.wait_for(function()
      return th.status == "idle"
    end, 3000, "first turn should finish")

    send_ok(thread, th.id, "HANG:crash-mid-turn")
    helpers.wait_for(function()
      return th.status == "running"
    end, 3000, "hang turn should run")
    local _ = assert(thread.set_viewed(th.id, false))
    send_ok(thread, th.id, { text = "survives crash", refs = { "r1" } })
    table.insert(th.queue.system, { id = "sys-crash", text = "bg done" })
    th.composer_draft = "unsent draft"

    helpers.wait_for(function()
      return th.session_file ~= nil
        and vim.fn.filereadable(th.session_file) == 1
        and helpers.read_file(th.session_file):find("HANG:crash-mid-turn", 1, true) ~= nil
    end, 5000, "session file should persist hanging turn")

    local orphan_pid = assert(vim.json.decode(vim.fn.readfile(th.session_file)[1]).pid)
    ctx.on_cleanup("kill leaked Pi", function()
      if process.is_pid_alive(orphan_pid) then
        pcall(uv.kill, orphan_pid, "sigkill")
        vim.wait(5000, function()
          return not process.is_pid_alive(orphan_pid)
        end)
      end
    end)

    ctx.ws.store:close()
    local saved = assert(vim.json.decode(helpers.read_file(ctx.repo .. "/.pide/threads.json")))
    assert(saved.threads[1].running_process == nil)

    local orig_stop = process.stop
    local leaked_handles = {}
    ctx.on_cleanup("restore process.stop", function()
      process.stop = orig_stop
    end)
    process.stop = function(handle)
      table.insert(leaked_handles, handle)
    end
    helpers.reset_all_modules()
    process.stop = orig_stop
    assert(#leaked_handles >= 1)
    assert(uv.kill(orphan_pid, 0))

    local ws2 = assert(workspace.open_default(ctx.repo, {
      silent = true,
      skip_git_cache_refresh = true,
    }))
    local rth = assert(assert(thread.restore_workspace(ws2))[1])
    assert(uv.kill(orphan_pid, 0))
    helpers.assert_eq({ rth.status, #rth.messages, rth.messages[3].text }, {
      "interrupted",
      3,
      "HANG:crash-mid-turn",
    })
    helpers.assert_eq(
      { #rth.queue.follow_up, #rth.historical_queue, rth.historical_queue[1].text },
      {
        0,
        1,
        "survives crash",
      }
    )
    helpers.assert_eq(
      { rth.queue.system[1].id, rth.composer_draft },
      { "sys-crash", "unsent draft" }
    )

    send_ok(thread, rth.id, "after restart")
    helpers.wait_for(function()
      return rth.status == "idle"
    end, 3000, "resumed session should accept new turns")
    helpers.assert_eq({ #rth.messages, rth.messages[5].text }, { 5, "echo:after restart" })
  end)
end)

test("read-only second instance never kills primary Pi process or writes sessions", function()
  with_rt_ws("th-readonly", function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "Primary" }))
    send_ok(thread, th.id, "HOLD:primary-live")
    helpers.wait_for(function()
      return th.status == "running"
        and th.session_file ~= nil
        and vim.fn.filereadable(th.session_file) == 1
    end, 2000, "primary session file should exist")

    local primary_pid = assert(vim.json.decode(vim.fn.readfile(th.session_file)[1]).pid)
    ctx.ws.store:flush()
    local threads_json_before = helpers.read_file(ctx.repo .. "/.pide/threads.json")

    local script = string.format(
      [[
      local pide = require("pide")
      local workspace = require("pide.workspace")
      local thread = require("pide.thread")
      pide.setup({ agent = { command = { %q, "-u", %q } } })
      local ro_ws = assert(
        workspace.open_default(%q, { silent = true, skip_git_cache_refresh = true })
      )
      assert(ro_ws.read_only == true)
      local restored = assert(thread.restore_workspace(ro_ws))
      assert(#restored == 1)
      local rid = restored[1].id
      local rec_ok, rec_err = thread.reconcile(rid)
      assert(rec_ok == false)
      assert(rec_err == "read_only")
      local cr_ok, cr_err = thread.create({ ws_id = ro_ws.id, title = "Blocked" })
      assert(cr_ok == nil)
      assert(cr_err == "read_only")
      local s_ok, s_err = thread.send(rid, "should fail")
      assert(s_ok == nil)
      assert(s_err == "read_only")
      local st_ok, st_err = thread.stop(rid)
      assert(st_ok == nil)
      assert(st_err == "read_only")
      local c_ok, c_err = thread.compact(rid)
      assert(c_ok == nil)
      assert(c_err == "read_only")
      local m_ok, m_err = thread.set_model(rid, "p", "m")
      assert(m_ok == false)
      assert(m_err == "read_only")
      ]],
      helpers.PYTHON,
      helpers.MOCK_PI,
      ctx.repo
    )
    helpers.run_child_nvim(script)
    assert(uv.kill(primary_pid, 0))
    helpers.assert_eq(helpers.read_file(ctx.repo .. "/.pide/threads.json"), threads_json_before)
    local _ = assert(thread.stop(th.id))
  end)
end)

test(
  "transcript preserves bashExecution, toolCall/thinking/toolResult, and stopReason error",
  function()
    with_rt_ws("th-entries", function(ctx)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "Entries" }))

      send_ok(thread, th.id, "BASH:uname -a")
      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000, "bash turn should settle")
      local found_bash = false
      for _, m in ipairs(th.messages) do
        if m.role == "bashExecution" and m.command == "uname -a" and m.output == "ran:uname -a" then
          found_bash = true
        end
      end
      helpers.assert_eq(found_bash, true)

      send_ok(thread, th.id, "TOOL:read")
      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000, "tool turn should settle")
      local found_thinking_tool, found_tool_result = false, false
      for _, m in ipairs(th.messages) do
        if m.role == "assistant" and m.thinking == "checking file" and m.tool_calls then
          found_thinking_tool = true
        elseif m.role == "toolResult" and m.tool_name == "read" and m.text == "file body" then
          found_tool_result = true
        end
      end
      helpers.assert_eq({ found_thinking_tool, found_tool_result }, { true, true })

      send_ok(thread, th.id, "ERROR:rate_limited")
      helpers.wait_for(function()
        return th.status == "failed"
      end, 3000, "stopReason error should mark thread failed")
    end)
  end
)

test("tool execution refreshes clean buffers and protects dirty [+] buffers", function()
  with_rt_ws("th-tool-guard", function(ctx)
    local thread = require("pide.thread")
    local clean_file = ctx.repo .. "/clean.lua"
    local dirty_file = ctx.repo .. "/app.lua"
    vim.fn.writefile({ "clean-v1" }, clean_file)

    vim.cmd("edit " .. vim.fn.fnameescape(clean_file))
    local clean_buf = vim.api.nvim_get_current_buf()
    vim.cmd("split " .. vim.fn.fnameescape(dirty_file))
    local dirty_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(dirty_buf, 0, -1, false, { "unsaved user code" })

    local notices = {}
    vim.notify = function(msg, level)
      table.insert(notices, { msg = msg, level = level })
    end

    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "Edits" }))
    send_ok(thread, th.id, "EDIT:clean.lua:clean-v2")
    helpers.wait_for(function()
      return th.status == "idle"
    end, 3000, "clean edit should complete")
    helpers.assert_eq(vim.api.nvim_buf_get_lines(clean_buf, 0, -1, false)[1], "clean-v2")

    send_ok(thread, th.id, "EDIT:app.lua:agent-overwrite")
    helpers.wait_for(function()
      return th.status == "idle"
    end, 3000, "dirty edit should complete")
    helpers.assert_eq(vim.api.nvim_buf_get_lines(dirty_buf, 0, -1, false)[1], "unsaved user code")
    helpers.assert_eq(vim.bo[dirty_buf].modified, true)
    helpers.assert_eq(notices[1].level, vim.log.levels.WARN)
  end)
end)

-- VimLeavePre

test("VimLeavePre cleanly terminates spawned Pi child process group on Neovim exit", function()
  helpers.with_workspace({
    prefix = "th-vimleave",
    setup = false,
    open_default = false,
    skip_git_cache_refresh = true,
  }, function(ctx)
    local meta_file = ctx.repo .. "/pi_meta.json"
    helpers.run_child_nvim(string.format(
      [[
      local pide = require("pide")
      local workspace = require("pide.workspace")
      local thread = require("pide.thread")
      pide.setup({ agent = { command = { %q, "-u", %q } } })
      local ws = assert(
        workspace.open_default(%q, { silent = true, skip_git_cache_refresh = true })
      )
      local th = assert(thread.create({ ws_id = ws.id, title = "Leave" }))
      assert(thread.send(th.id, "HOLD:exit"))
      assert(vim.wait(2000, function()
        return th.session_file ~= nil and vim.fn.filereadable(th.session_file) == 1
      end))
      local header = vim.json.decode(vim.fn.readfile(th.session_file)[1])
      vim.fn.writefile({ vim.json.encode({ pid = header.pid }) }, %q)
      ]],
      helpers.PYTHON,
      helpers.MOCK_PI,
      ctx.repo,
      meta_file
    ))
    local meta = assert(vim.json.decode(helpers.read_file(meta_file)))
    local child_pid = tonumber(meta.pid)
    assert(child_pid ~= nil)
    ctx.on_cleanup("kill leaked Pi", function()
      if process.is_pid_alive(child_pid) then
        pcall(uv.kill, child_pid, "sigkill")
        vim.wait(5000, function()
          return not process.is_pid_alive(child_pid)
        end)
      end
    end)
    helpers.wait_for(function()
      return not process.is_pid_alive(child_pid)
    end, 1500, "child Pi process should terminate on Neovim exit")
  end)
end)

test(
  "VimLeavePre on normal :qa flushes pending debounced thread draft and releases lock",
  function()
    with_rt_ws("th-qa-flush", function(ctx)
      local pide = require("pide")
      pide.reset_all()

      helpers.run_child_nvim(string.format(
        [[
      local pide = require("pide")
      local workspace = require("pide.workspace")
      local thread = require("pide.thread")
      pide.setup({ agent = { command = %s } })
      local w = assert(workspace.open_default(%q, { silent = true, skip_git_cache_refresh = true }))
      local th = assert(thread.create({ ws_id = w.id, title = "ExitDraft" }))
      assert(thread.update_draft(th.id, "saved on qa exit"))
      vim.cmd.qall()
      ]],
        vim.inspect(ctx.cmd),
        ctx.repo
      ))

      helpers.assert_eq(vim.fn.filereadable(ctx.repo .. "/.pide/lock"), 0)
      local disk = assert(vim.json.decode(helpers.read_file(ctx.repo .. "/.pide/threads.json")))
      helpers.assert_eq(
        { #disk.threads, disk.threads[1].title, disk.threads[1].composer_draft },
        { 1, "ExitDraft", "saved on qa exit" }
      )
    end)
  end
)

-- Ephemeral runner & event snapshot

test("run_ephemeral runs array commands with zero persisted state", function()
  with_ephemeral_env("th-ephemeral-ok", function(thread, ctx, work_dir)
    local res_arr = thread.run_ephemeral({
      prompt = "hello array",
      cwd = work_dir,
      provider = "mock-provider",
      model = "mock-sonnet",
      thinking = "low",
      command = { helpers.PYTHON, "-u", helpers.MOCK_PI },
      timeout_ms = 3000,
    })
    helpers.assert_eq({ res_arr.ok, res_arr.text }, { true, "echo:hello array" })

    local wrapper, argv_file = write_argv_capture_wrapper(ctx.run_dir)
    local res_wrap = thread.run_ephemeral({
      prompt = "hello string",
      cwd = work_dir,
      thinking = "medium",
      command = { helpers.PYTHON, "-u", wrapper },
      timeout_ms = 3000,
    })
    helpers.assert_eq({ res_wrap.ok, res_wrap.text }, { true, "echo:hello string" })

    local flags = parse_cli_flags(vim.json.decode(helpers.read_file(argv_file)))
    helpers.assert_eq(flags, {
      no_session = true,
      no_tools = true,
      session_dir = false,
      thinking = "medium",
    })
  end)
end)

test("run_ephemeral reports structured spawn, rpc, exit, and timeout failures", function()
  with_ephemeral_env("th-ephemeral-fail", function(thread, ctx, work_dir)
    assert_ephemeral_failure(
      thread.run_ephemeral({
        prompt = "hi",
        cwd = work_dir,
        command = ctx.run_dir .. "/missing-pi-binary",
      }),
      "spawn_error"
    )
    assert_ephemeral_failure(
      thread.run_ephemeral({
        prompt = "ERROR:rate_limited",
        cwd = work_dir,
        command = { helpers.PYTHON, "-u", helpers.MOCK_PI },
        timeout_ms = 3000,
      }),
      "rpc_error",
      "rate_limited"
    )
    assert_ephemeral_failure(
      thread.run_ephemeral({
        prompt = "hi",
        cwd = work_dir,
        command = { helpers.PYTHON, "-c", "import sys; sys.exit(1)" },
        timeout_ms = 2000,
      }),
      "exit_error"
    )
    assert_ephemeral_failure(
      thread.run_ephemeral({
        prompt = "HOLD:timeout",
        cwd = work_dir,
        command = { helpers.PYTHON, "-u", helpers.MOCK_PI },
        timeout_ms = 150,
      }),
      "timeout",
      "timeout"
    )
  end)
end)

test(
  "run_ephemeral preserves output across retry and compaction and surfaces finalError",
  function()
    with_rt_ws({
      prefix = "th-ephemeral-settle",
      reply_rules = {
        emit_agent_settled = true,
        rules = { RETRY_OK_RULE, RETRY_FAIL_RULE, COMPACT_CONTINUE_RULE },
      },
    }, function(ctx)
      local thread = require("pide.thread")
      local eph_retry = thread.run_ephemeral({
        prompt = "retry-ok",
        cwd = ctx.repo,
        command = ctx.cmd,
        timeout_ms = 4000,
      })
      local eph_compact = thread.run_ephemeral({
        prompt = "compact-continue",
        cwd = ctx.repo,
        command = ctx.cmd,
        timeout_ms = 4000,
      })
      local eph_fail = thread.run_ephemeral({
        prompt = "retry-fail",
        cwd = ctx.repo,
        command = ctx.cmd,
        timeout_ms = 4000,
      })

      helpers.assert_eq({ eph_retry.ok, eph_retry.text }, { true, "recovered after retry" })
      helpers.assert_eq(
        { eph_compact.ok, eph_compact.text },
        { true, "continued after compaction" }
      )
      helpers.assert_eq({ eph_fail.ok, eph_fail.error }, { false, "retries exhausted" })
    end)
  end
)

test(
  "on_event emit visits a snapshot so unsubscribing another listener during emit still runs it",
  function()
    with_rt_ws("th-emit-snapshot", function(ctx)
      local thread = require("pide.thread")
      local b_called = false
      local unsub_b
      thread.on_event(function()
        unsub_b()
      end)
      unsub_b = thread.on_event(function()
        b_called = true
      end)
      local _ = assert(thread.create({ ws_id = ctx.ws.id, title = "Emit snapshot" }))
      helpers.assert_eq(b_called, true)
    end)
  end
)

-- Run binding integration

test("run-bound client fans out concurrently to transcript, budget stats, and run stop", function()
  with_rt_ws("th-multicast-run", function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "SubagentRun" }))
    local client = spawn_ready_client(ctx)

    local stats = { input = 0, output = 0, turns = 0 }
    local stopped_by_observer, exit_observed = false, false

    local unsub_budget = client:subscribe(function(ev)
      if ev.type == "message_end" and type(ev.message) == "table" and ev.message.usage then
        stats.input = stats.input + (ev.message.usage.input or 0)
        stats.output = stats.output + (ev.message.usage.output or 0)
      elseif ev.type == "turn_end" then
        stats.turns = stats.turns + 1
      end
    end)
    local unsub_stopper = client:subscribe({
      on_event = function(ev)
        if
          not stopped_by_observer
          and ev.type == "message_update"
          and ev.assistantMessageEvent
          and ev.assistantMessageEvent.delta == "holding"
        then
          stopped_by_observer = true
          thread.unbind_run("run-concurrent")
          client:stop({ grace_ms = 50, term_ms = 100 })
        end
      end,
      on_exit = function()
        exit_observed = true
      end,
    })
    ctx.on_cleanup("unsub observers", function()
      unsub_budget()
      unsub_stopper()
    end)

    local _ = assert(thread.bind_run("run-concurrent", th.id, { client = client }))
    local _ = assert(client:call_sync("prompt", 3000, "first step"))
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages == 2 and stats.turns == 1
    end, 3000, "first bound step should fan out")
    helpers.assert_eq(th.messages[2].text, "echo:first step")
    helpers.assert_eq({ stats.input, stats.output }, { 10, 5 })

    local _ = assert(client:call_sync("prompt", 3000, "HOLD:trigger-stop"))
    helpers.wait_for(function()
      return stopped_by_observer and exit_observed and thread.run_binding("run-concurrent") == nil
    end, 3000, "observer stop should unbind and exit client")
    helpers.assert_eq(client:is_alive(), false)
  end)
end)

test("run binding tracks bidirectional lookups and enforces uniqueness", function()
  with_rt_ws("th-run-unique", function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "Bound" }))
    local other = assert(thread.create({ ws_id = ctx.ws.id, title = "Other" }))
    local client = spawn_ready_client(ctx)

    local bound = assert(thread.bind_run("run-1", th.id, { client = client }))
    helpers.assert_eq({ bound.run_id, bound.thread_id, bound.client }, { "run-1", th.id, client })
    local bound_tid, info = thread.run_binding("run-1")
    helpers.assert_eq({ bound_tid, info.client }, { th.id, client })
    helpers.assert_eq(thread.binding_for_thread(th.id), "run-1")
    helpers.assert_eq(thread.binding_for_client(client), "run-1")
    assert(thread.bind_run("run-1", other.id) == nil)
    assert(thread.bind_run("run-dup", th.id) == nil)
    assert(thread.bind_run("run-dup", other.id, { client = client }) == nil)
  end)
end)

test("run binding rejects unhandled user commands with structured run_active errors", function()
  with_rt_ws("th-run-reject", function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "Gated" }))
    local client = spawn_ready_client(ctx)
    local _ = assert(thread.bind_run("run-1", th.id, { client = client }))

    local p_res, p_err = thread.send(th.id, "blocked prompt")
    assert(p_res == nil)
    helpers.assert_eq(
      { p_err.code, p_err.run_id, p_err.thread_id, p_err.command },
      { "run_active", "run-1", th.id, "prompt" }
    )
    helpers.assert_contains(tostring(p_err), "run-1")

    local _, f_err = thread.send(th.id, "blocked follow_up", { mode = "follow_up" })
    local _, a_err = thread.abort(th.id)
    local _, c_err = thread.compact(th.id)
    local t_ok, t_err = thread.set_thinking(th.id, "high")
    helpers.assert_eq(
      { f_err.command, a_err.command, c_err.command, t_ok, t_err.command },
      { "follow_up", "abort", "compact", false, "set_thinking" }
    )
  end)
end)

test("run binding routes handled commands to controller without mutating thread queues", function()
  with_rt_ws("th-run-route", function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "Routed" }))
    local client = spawn_ready_client(ctx)

    local routed = {}
    local _ = assert(thread.bind_run("run-1", th.id, {
      client = client,
      controller = {
        steer = function(payload)
          table.insert(routed, { cmd = "steer", text = payload.text })
          return { routed = true, lane = "steering" }
        end,
        stop = function()
          table.insert(routed, { cmd = "stop" })
          return { stopped = true }
        end,
        set_thinking = function(args)
          table.insert(routed, { cmd = "set_thinking", level = args[1] })
          return true
        end,
      },
    }))

    local steer_res = send_ok(thread, th.id, "focus on tests", { steer = true })
    local stop_res = assert(thread.stop(th.id))
    local thinking_ok, thinking_err = thread.set_thinking(th.id, "high")
    helpers.assert_eq({ steer_res.routed, #th.queue.steering }, { true, 0 })
    helpers.assert_eq({ stop_res.stopped, client:is_alive() }, { true, true })
    helpers.assert_eq(thinking_ok, true)
    assert(thinking_err == nil)
    helpers.assert_eq(routed, {
      { cmd = "steer", text = "focus on tests" },
      { cmd = "stop" },
      { cmd = "set_thinking", level = "high" },
    })
  end)
end)

test("unbinding a run clears lookups and hands client ownership back to the thread", function()
  with_rt_ws("th-run-unbind", function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "Handback" }))
    local client = spawn_ready_client(ctx)

    local _ = assert(thread.bind_run("run-1", th.id, { client = client }))
    helpers.assert_eq(thread.unbind_run("run-1"), true)
    helpers.assert_eq(thread.unbind_run("run-1"), false)
    assert(thread.run_binding("run-1") == nil)
    assert(thread.binding_for_thread(th.id) == nil)
    assert(thread.binding_for_client(client) == nil)

    local handed = send_ok(thread, th.id, "after handback")
    helpers.assert_eq(handed.immediate, true)
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages == 2
    end, 3000, "handed-back thread should complete turn")
    helpers.assert_eq(th.messages[2].text, "echo:after handback")
  end)
end)

test("replacing a thread client isolates the new run binding when the old client exits", function()
  with_rt_ws("th-run-replace", function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "Replace" }))
    local client1 = spawn_ready_client(ctx)
    local client2 = spawn_ready_client(ctx)

    local _ = assert(thread.bind_run("run-1", th.id, { client = client1 }))
    local _ = assert(thread.unbind_run("run-1"))
    local _ = assert(thread.bind_run("run-2", th.id, { client = client2 }))

    local old_exited = false
    client1:subscribe({
      on_exit = function()
        old_exited = true
      end,
    })
    client1:stop({ grace_ms = 50, term_ms = 100 })
    helpers.wait_for(function()
      return old_exited
    end, 3000, "old client should exit")
    helpers.assert_eq({ thread.run_binding("run-2"), client2:is_alive() }, { th.id, true })
  end)
end)

test("bound client exit clears the run binding and lets the thread resume sending", function()
  with_rt_ws("th-run-exit", function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ExitCleanup" }))
    local client = spawn_ready_client(ctx)

    local _ = assert(thread.bind_run("run-exit", th.id, { client = client }))
    client:stop({ grace_ms = 50, term_ms = 100 })
    helpers.wait_for(function()
      return thread.run_binding("run-exit") == nil
    end, 3000, "client exit should clear binding")
    assert(thread.binding_for_thread(th.id) == nil)
    assert(thread.binding_for_client(client) == nil)

    send_ok(thread, th.id, "after exit")
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages == 2
    end, 3000, "thread should resume sending on fresh client")
    helpers.assert_eq(th.messages[2].text, "echo:after exit")
  end)
end)

-- Thinking levels, background wiring, crash-window system reconcile

test(
  "get_available_thinking_levels falls back offline and queries live model-scoped levels",
  function()
    with_rt_ws("th-thinking-levels", function(ctx)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ThinkingLevels" }))
      local offline = thread.get_available_thinking_levels(th.id)
      helpers.assert_contains(offline, "max")
      table.insert(offline, "mutated")
      assert(not vim.tbl_contains(thread.THINKING_LEVELS, "mutated"))
      helpers.assert_contains(thread.get_available_thinking_levels("missing-thread"), "max")

      send_ok(thread, th.id, "hello")
      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000, "turn should finish")
      helpers.assert_contains(thread.get_available_thinking_levels(th.id), "max")

      local _ = assert(thread.set_model(th.id, "anthropic", "claude-sonnet-4-5"))
      local sonnet = thread.get_available_thinking_levels(th.id)
      helpers.assert_contains(sonnet, "high")
      assert(not vim.tbl_contains(sonnet, "xhigh"))
      assert(not vim.tbl_contains(sonnet, "max"))

      local _ = assert(thread.set_model(th.id, "anthropic", "claude-opus-4-5"))
      helpers.assert_contains(thread.get_available_thinking_levels(th.id), "max")
    end)
  end
)

test(
  "background_result event enqueues into parent queue.system and thread.reset unsubscribes",
  function()
    with_rt_ws("th-bg-result", function(ctx)
      local background = require("pide.background")
      local thread = require("pide.thread")

      local captured_listener, unsubscribed = nil, false
      local orig_on_event = background.on_event
      ctx.on_cleanup("restore background.on_event", function()
        background.on_event = orig_on_event
      end)
      background.on_event = function(fn)
        captured_listener = fn
        return function()
          unsubscribed = true
        end
      end

      thread.enable()
      helpers.assert_eq(type(captured_listener), "function")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "BgParent" }))
      captured_listener({
        type = "background_result",
        task_id = "bg-1",
        ws_id = ctx.ws.id,
        thread_id = th.id,
        status = "exited",
        exit_code = 0,
        summary = "tests green",
        evidence = { ".pide/logs/bg-1.log" },
      })
      local item1 = th.queue.system[1]
      helpers.assert_eq(
        { #th.queue.system, item1.kind, item1.source.domain, item1.source.task_id },
        {
          1,
          "background_result",
          "background",
          "bg-1",
        }
      )
      helpers.assert_eq({ item1.dedupe_key, item1.delivered, item1.evidence }, {
        "background_result:bg-1",
        false,
        { ".pide/logs/bg-1.log" },
      })

      captured_listener({
        type = "background_result",
        task_id = "bg-2",
        ws_id = ctx.ws.id,
        thread_id = th.id,
        status = "failed",
        exit_code = 1,
        summary = "lint failed",
        evidence = { ".pide/logs/bg-2.log" },
        dedupe_key = "custom-bg-key",
      })
      captured_listener({
        type = "background_result",
        task_id = "bg-orphan",
        ws_id = ctx.ws.id,
        thread_id = "th-nonexistent",
        status = "exited",
        exit_code = 0,
        summary = "ignored",
        evidence = {},
      })
      helpers.assert_eq({ #th.queue.system, th.queue.system[2].dedupe_key }, { 2, "custom-bg-key" })

      thread.reset()
      helpers.assert_eq(unsubscribed, true)
    end)
  end
)

test(
  "crash-window reconciliation marks committed session.jsonl keys delivered on restore",
  function()
    with_rt_ws("th-sys-crash-reconcile", function(ctx)
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "CrashReconcile" }))
      send_ok(thread, th.id, "seed session")
      helpers.wait_for(function()
        return th.status == "idle" and th.session_file ~= nil
      end, 3000, "seed turn should create session_file")

      local _ = assert(thread.enqueue_system(th.id, {
        kind = "run_result",
        text = "iso",
        source = { domain = "subagents", run_id = "r-iso" },
        dedupe_key = "k-iso",
      }))
      local _ = assert(thread.enqueue_system(th.id, {
        kind = "background_result",
        text = "ms",
        source = { domain = "background", task_id = "bg-ms" },
        dedupe_key = "k-ms",
      }))
      local _ = assert(thread.enqueue_system(th.id, {
        kind = "notice",
        text = "pending",
        source = { domain = "thread", thread_id = th.id },
        dedupe_key = "k-pending",
      }))
      append_crash_session_entries(th.session_file)

      ctx.ws.store:close()
      helpers.reset_all_modules()
      local ws2 = assert(workspace.open_default(ctx.repo, {
        silent = true,
        skip_git_cache_refresh = true,
      }))
      local rth = assert(assert(thread.restore_workspace(ws2))[1])
      helpers.assert_eq({ rth.queue.system[1].delivered, rth.queue.system[1].delivered_at }, {
        true,
        1776429296,
      })
      helpers.assert_eq({ rth.queue.system[2].delivered, rth.queue.system[2].delivered_at }, {
        true,
        1767225600,
      })
      helpers.assert_eq(rth.queue.system[3].delivered, false)
      assert(rth.queue.system[3].delivered_at == nil)

      send_ok(thread, rth.id, "after crash restore")
      helpers.wait_for(function()
        return rth.status == "idle" and rth.queue.system[3].delivered == true
      end, 3000, "pending system item should deliver on next turn")

      local last_user = rth.messages[#rth.messages - 1]
      helpers.assert_match(
        last_user.text,
        '^<pide%-system%-updates version="1">\npide%-system%-keys: %["k%-pending"%]\n'
      )
      assert(last_user.text:find("k-iso", 1, true) == nil)
      assert(last_user.text:find("k-ms", 1, true) == nil)
    end)
  end
)

-- Settlement

test("thread settles once across auto-retry recovery and exhaustion", function()
  with_rt_ws({
    prefix = "th-settle-retry",
    reply_rules = {
      emit_agent_settled = true,
      rules = { RETRY_OK_RULE, RETRY_FAIL_RULE },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "RetrySettle" }))

    local settled_count, error_events = 0, {}
    local unsub = thread.on_event(function(ev)
      if ev.thread_id == th.id then
        if ev.type == "agent_settled" then
          settled_count = settled_count + 1
        elseif ev.type == "error" then
          table.insert(error_events, ev.error)
        end
      end
    end)
    ctx.on_cleanup("unsub retry", unsub)

    send_ok(thread, th.id, "retry-ok")
    helpers.wait_for(function()
      return th.status == "idle" and settled_count == 1
    end, 4000, "retry-ok should settle once as idle")
    helpers.assert_eq({ #error_events, th.messages[#th.messages].text }, {
      0,
      "recovered after retry",
    })

    settled_count, error_events = 0, {}
    send_ok(thread, th.id, "retry-fail")
    helpers.wait_for(function()
      return th.status == "failed" and settled_count == 1
    end, 4000, "retry-fail should settle once as failed")
    helpers.assert_eq(error_events, { "retries exhausted" })
  end)
end)

test("thread settles once across overflow compaction recovery", function()
  with_rt_ws({
    prefix = "th-settle-compact",
    reply_rules = {
      emit_agent_settled = true,
      rules = { COMPACT_CONTINUE_RULE },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "CompactSettle" }))

    local settled_count, error_events = 0, {}
    local unsub = thread.on_event(function(ev)
      if ev.thread_id == th.id then
        if ev.type == "agent_settled" then
          settled_count = settled_count + 1
        elseif ev.type == "error" then
          table.insert(error_events, ev.error)
        end
      end
    end)
    ctx.on_cleanup("unsub compact", unsub)

    send_ok(thread, th.id, "compact-continue")
    helpers.wait_for(function()
      return th.status == "idle" and settled_count == 1
    end, 4000, "compact-continue should settle once as idle")
    helpers.assert_eq({ #error_events, th.messages[#th.messages].text }, {
      0,
      "continued after compaction",
    })
  end)
end)

test("thread settles handled disposition, explicit stop, and process exit cleanly", function()
  with_rt_ws({
    prefix = "th-settle-terminal",
    reply_rules = {
      emit_agent_settled = true,
      rules = { { contains = "/handled-cmd", disposition = "handled" } },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local agent = require("pide.transport_pi")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "TerminalSettle" }))

    local settled_count, status_history = 0, {}
    local unsub = thread.on_event(function(ev)
      if ev.thread_id == th.id then
        if ev.type == "agent_settled" then
          settled_count = settled_count + 1
        elseif ev.type == "status_changed" then
          table.insert(status_history, ev.status)
        end
      end
    end)
    ctx.on_cleanup("unsub terminal", unsub)

    local msgs_before = #th.messages
    local h_res = send_ok(thread, th.id, "/handled-cmd")
    helpers.assert_eq(
      { h_res.disposition, h_res.accepted, th.status, #th.messages, settled_count },
      {
        "handled",
        true,
        "idle",
        msgs_before,
        0,
      }
    )

    send_ok(thread, th.id, "HOLD:stop-settle")
    local _ = assert(thread.stop(th.id))
    helpers.assert_eq(th.status, "idle")

    status_history = {}
    send_ok(thread, th.id, "HOLD:exit-settle")
    agent.stop_all({ grace_ms = 20, term_ms = 50 })
    helpers.wait_for(function()
      return th.status == "interrupted" or th.status == "failed"
    end, 3000, "exit should transition running thread out once")
    local terminal_transitions = 0
    for _, st in ipairs(status_history) do
      if st == "interrupted" or st == "failed" then
        terminal_transitions = terminal_transitions + 1
      end
    end
    helpers.assert_eq(terminal_transitions, 1)
  end)
end)

test("thread disposition=queued settles via agent_settled and returns queued status", function()
  with_rt_ws({
    prefix = "th-queued-disp",
    reply_rules = {
      emit_agent_settled = true,
      rules = {
        {
          contains = "queued-settle",
          disposition = "queued",
          run_turn = true,
          attempts = RETRY_OK_RULE.attempts,
        },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "QueuedDisp" }))

    local settled_count = 0
    local unsub = thread.on_event(function(ev)
      if ev.thread_id == th.id and ev.type == "agent_settled" then
        settled_count = settled_count + 1
      end
    end)
    ctx.on_cleanup("unsub queued", unsub)

    local res = send_ok(thread, th.id, "queued-settle")
    helpers.assert_eq({ res.accepted, res.disposition, res.queued, res.immediate, res.status }, {
      true,
      "queued",
      true,
      false,
      "queued",
    })
    helpers.wait_for(function()
      return th.status == "idle" and settled_count == 1
    end, 4000, "queued disposition should settle once")
    helpers.assert_eq(th.messages[#th.messages].text, "recovered after retry")
  end)
end)

-- Extension UI requests

test("read-only extension_ui_request notifications never set thread to needs_input", function()
  with_rt_ws("th-ui-notifications", function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "NotifyOnly" }))

    local statuses, notifications, needs_input_events = {}, {}, 0
    local unsub = thread.on_event(function(ev)
      if ev.thread_id == th.id then
        if ev.type == "status_changed" then
          table.insert(statuses, ev.status)
        elseif ev.type == "needs_input" then
          needs_input_events = needs_input_events + 1
        elseif ev.type == "extension_ui_notification" then
          table.insert(notifications, ev.method)
        end
      end
    end)
    ctx.on_cleanup("unsub notify", unsub)

    send_ok(thread, th.id, "UI_NOTIFY:notify,setStatus,setWidget,setTitle,set_editor_text")
    helpers.wait_for(function()
      return th.status == "idle"
    end, 3000, "notify turn should finish")

    helpers.assert_eq(needs_input_events, 0)
    assert(th.pending_ui_request == nil)
    assert(not vim.tbl_contains(statuses, "needs_input"))
    helpers.assert_eq(
      notifications,
      { "notify", "setStatus", "setWidget", "setTitle", "set_editor_text" }
    )
    helpers.assert_eq(
      th.messages[#th.messages].text,
      "notified:notify,setStatus,setWidget,setTitle,set_editor_text"
    )
  end)
end)

test("thread.respond_ui replies to blocking dialog requests and resumes the turn", function()
  with_rt_ws("th-ui-respond", function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "DialogThread" }))

    local needs_input_events = 0
    local unsub = thread.on_event(function(ev)
      if ev.thread_id == th.id and ev.type == "needs_input" then
        needs_input_events = needs_input_events + 1
      end
    end)
    ctx.on_cleanup("unsub respond", unsub)

    send_ok(thread, th.id, "NEEDS_INPUT:confirm")
    helpers.wait_for(function()
      return th.status == "needs_input"
    end, 3000, "thread should enter needs_input")
    helpers.assert_eq(needs_input_events, 1)
    assert(th.pending_ui_request ~= nil)

    local ok_resp, resp_err = thread.respond_ui(th.id, { confirmed = true })
    helpers.assert_eq(ok_resp, true)
    assert(resp_err == nil)
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages >= 2
    end, 3000, "turn should finish after respond_ui")
    assert(th.pending_ui_request == nil)
    helpers.assert_eq(th.messages[#th.messages].text, "ui:confirmed:true")
  end)
end)

test("idle thread UI request resumes to idle after prior prompt completion", function()
  with_rt_ws({
    prefix = "th-idle-ui-resume",
    reply_rules = {
      emit_agent_settled = true,
      rules = {
        {
          contains = "idle-ui-after",
          reply = "first turn done",
          after_settled_events = {
            {
              gate = "idle-ui-after",
              type = "extension_ui_request",
              id = "idle-req-1",
              method = "confirm",
              title = "Confirm idle action?",
            },
          },
        },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "IdleUiResume" }))

    local saw_idle = false
    local unsub = thread.on_event(function(ev)
      if ev.thread_id == th.id and ev.type == "status_changed" and ev.status == "idle" then
        saw_idle = true
      end
    end)
    ctx.on_cleanup("unsub idle-ui", unsub)
    ctx.on_cleanup("release idle-ui-after gate", function()
      helpers.release_gate(th, "idle-ui-after")
    end)

    send_ok(thread, th.id, "idle-ui-after")
    helpers.wait_for(function()
      return saw_idle and th.status == "idle" and #th.messages >= 2
    end, 5000, "first turn should settle to idle before idle UI request")

    assert(helpers.release_gate(th, "idle-ui-after"))
    helpers.wait_for(function()
      local head = thread.pending_ui_request(th.id)
      return th.status == "needs_input" and head ~= nil and head.id == "idle-req-1"
    end, 5000, "idle thread should receive idle UI request after gate release")

    local req = assert(thread.pending_ui_request(th.id))
    local _ = assert(thread.respond_ui(th.id, { confirmed = true }, req.request_key))
    helpers.assert_eq(th.status, "idle")
    assert(thread.pending_ui_request(th.id) == nil)
  end)
end)

test("concurrent UI requests survive >5s prompt wait with request_key routing", function()
  with_rt_ws({
    prefix = "th-concurrent-ui-wait",
    trace_log = true,
    reply_rules = {
      emit_agent_settled = true,
      rules = {
        {
          contains = "dual-long-wait",
          disposition = "started",
          prompt_dialogs = {
            { id = "ui-a", method = "confirm", title = "Allow step A?" },
            {
              id = "ui-b",
              method = "select",
              title = "Pick mode B",
              options = { "allow", "deny" },
            },
          },
        },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ConcurrentUIWait" }))

    local needs_events = {}
    local unsub = thread.on_event(function(ev)
      if ev.thread_id == th.id and ev.type == "needs_input" then
        table.insert(needs_events, ev)
      end
    end)
    ctx.on_cleanup("unsub concurrent", unsub)

    local send_res = send_ok(thread, th.id, "dual-long-wait")
    helpers.assert_eq({ send_res.submitted, send_res.accepted }, { true, false })
    helpers.wait_for(function()
      return #needs_events == 2 and th.status == "needs_input"
    end, 3000, "expected both concurrent UI requests A and B")

    local req_a = assert(thread.pending_ui_request(th.id))
    local key_b = needs_events[2].request_key
    helpers.assert_eq({ req_a.id, req_a.request_key }, { "ui-a", needs_events[1].request_key })

    local ok_amb, err_amb = thread.respond_ui(th.id, { confirmed = true })
    helpers.assert_eq(ok_amb, false)
    helpers.assert_contains(err_amb, "multiple")

    local ok_bad, err_bad =
      thread.extension_ui_response(th.id, { value = "nope" }, req_a.request_key)
    helpers.assert_eq(ok_bad, false)
    helpers.assert_contains(err_bad, "confirm")

    vim.wait(5100, function()
      return th.status ~= "needs_input"
    end, 50)
    helpers.assert_eq({ th.status, thread.pending_ui_request(th.id).id }, { "needs_input", "ui-a" })

    local _ = assert(thread.extension_ui_response(th.id, { confirmed = true }, req_a.request_key))
    helpers.assert_eq({ th.status, thread.pending_ui_request(th.id).id }, { "needs_input", "ui-b" })

    local _ = assert(thread.respond_ui(th.id, { value = "allow" }, key_b))
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages >= 2
    end, 4000, "dual-long-wait should complete after answering A and B")
    helpers.assert_eq(
      th.messages[#th.messages].text,
      "concurrent:ui-a=ui:confirmed:true,ui-b=ui:value:allow"
    )

    local ui_frames = {}
    for _, rec in ipairs(helpers.read_jsonl(ctx.trace_log)) do
      if rec.kind == "command" and rec.type == "extension_ui_response" then
        table.insert(ui_frames, { id = rec.id, confirmed = rec.confirmed, value = rec.value })
      end
    end
    helpers.assert_eq(ui_frames, {
      { id = "ui-a", confirmed = true },
      { id = "ui-b", value = "allow" },
    })
  end)
end)

test("expired concurrent UI request rejects late replies without affecting peers", function()
  with_rt_ws({
    prefix = "th-concurrent-ui-expiry",
    trace_log = true,
    reply_rules = {
      emit_agent_settled = true,
      rules = {
        {
          contains = "dual-expiry",
          concurrent_ui_requests = {
            { id = "ui-exp-a", method = "confirm", title = "Expiring A?", timeout = 250 },
            { id = "ui-keep-b", method = "confirm", title = "Keep B?" },
          },
        },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ConcurrentUIExpiry" }))

    local needs_events = {}
    local unsub = thread.on_event(function(ev)
      if ev.thread_id == th.id and ev.type == "needs_input" then
        table.insert(needs_events, ev)
      end
    end)
    ctx.on_cleanup("unsub expiry", unsub)

    send_ok(thread, th.id, "dual-expiry")
    helpers.wait_for(function()
      return #needs_events == 2 and th.status == "needs_input"
    end, 3000, "expected expiring A and pending B")

    local exp_key_a, keep_key_b = needs_events[1].request_key, needs_events[2].request_key
    helpers.wait_for(function()
      local head = thread.pending_ui_request(th.id)
      return head ~= nil and head.id == "ui-keep-b"
    end, 2000, "expired A should advance pending_ui_request to B")

    local ok1, err1 = thread.extension_ui_response(th.id, { confirmed = false }, exp_key_a)
    local ok2, err2 = thread.respond_ui(th.id, { confirmed = false }, "ui-exp-a")
    helpers.assert_eq({ ok1, ok2 }, { false, false })
    helpers.assert_contains(err1, "expired")
    helpers.assert_contains(err2, "expired")

    local _ = assert(thread.respond_ui(th.id, { confirmed = true }, keep_key_b))
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages >= 2
    end, 4000, "dual-expiry should finish with B answered and A expired")
    helpers.assert_eq(
      th.messages[#th.messages].text,
      "concurrent:ui-exp-a=expired,ui-keep-b=ui:confirmed:true"
    )

    local ui_frames = {}
    for _, rec in ipairs(helpers.read_jsonl(ctx.trace_log)) do
      if rec.kind == "command" and rec.type == "extension_ui_response" then
        table.insert(ui_frames, { id = rec.id, confirmed = rec.confirmed })
      end
    end
    helpers.assert_eq(ui_frames, { { id = "ui-keep-b", confirmed = true } })
  end)
end)

suite.run()
