local process = require("pide.process")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local uv = vim.uv

local function with_workspace(prefix, fn)
  helpers.with_workspace({
    prefix = prefix or "thread",
    files = { ["app.lua"] = { "initial" } },
  }, function(ctx)
    fn(ctx.ws, ctx.repo, ctx.run_dir, ctx.on_cleanup)
  end)
end

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test(
  "thread lazily materializes Pi session, isolates state, and emits busy/Progress events",
  function()
    with_workspace("th-basic", function(ws, _, _, on_cleanup)
      local thread = require("pide.thread")
      local progress_events = {}
      local prog_group = vim.api.nvim_create_augroup("TestPideProgress", { clear = true })
      on_cleanup("delete Progress augroup", function()
        vim.api.nvim_del_augroup_by_id(prog_group)
      end)
      vim.api.nvim_create_autocmd("Progress", {
        group = prog_group,
        callback = function(ev)
          if ev.data and ev.data.source == "pide" then
            table.insert(progress_events, ev.data.status)
          end
        end,
      })

      local t1 = assert(thread.create({
        ws_id = ws.id,
        title = "Auth",
        provider = "mock-provider",
        model = "model-a",
        thinking = "low",
      }))
      local t2 = assert(thread.create({
        ws_id = ws.id,
        title = "Retry",
        provider = "mock-provider",
        model = "model-b",
        thinking = "high",
      }))

      assert(t1.backend_session_id == nil and t2.backend_session_id == nil)
      assert(t1.model == "model-a" and t2.model == "model-b")
      assert(t1.thinking == "low" and t2.thinking == "high")
      assert(vim.o.busy == 0)

      local empty_cmp = assert(thread.compact(t2.id))
      assert(empty_cmp.compacted == false and t2.backend_session_id == nil)

      t1.composer_draft = "draft-1"
      t2.composer_draft = "draft-2"
      assert(t1.composer_draft == "draft-1" and t2.composer_draft == "draft-2")

      local streamed = {}
      thread.on_event(function(ev)
        if ev.thread_id == t1.id and ev.type == "text_delta" then
          table.insert(streamed, ev.delta)
        end
      end)

      assert(thread.send(t1.id, "hello world"))
      assert(t1.backend_session_id ~= nil and t2.backend_session_id == nil)
      assert(vim.wait(3000, function()
        return t1.status == "idle"
      end))
      assert(vim.o.busy == 0)
      assert(table.concat(streamed) == "echo:hello world")
      assert(#t1.messages == 2 and t1.messages[2].text == "echo:hello world")
      assert(t1.messages[2].entry_id ~= nil)
      assert(thread.reconcile(t1.id))
      assert(#t1.messages == 2, "reconcile after live turn must not duplicate entries")
      assert(progress_events[1] == "running" and progress_events[#progress_events] == "success")
    end)
  end
)

test(
  "thread routes running follow_up/steer queues, deduplicates, and cancels needs_input",
  function()
    with_workspace("th-routing", function(ws)
      local thread = require("pide.thread")
      local t1 = assert(thread.create({ ws_id = ws.id, title = "Routing" }))
      local t2 = assert(thread.create({ ws_id = ws.id, title = "Other" }))

      assert(thread.send(t1.id, "HOLD:block"))
      assert(t1.status == "running" and vim.o.busy == 1)

      local q1 = assert(thread.send(t1.id, {
        text = "follow item",
        refs = { "app.lua:1" },
        dedupe_key = "batch-1",
      }))
      assert(q1.queued == true and q1.lane == "follow_up")
      assert(#t1.queue.follow_up == 1 and #t1.queue.steering == 0)

      local dup_ok, dup_err = thread.send(t1.id, { text = "follow item", dedupe_key = "batch-1" })
      assert(dup_ok == nil and dup_err == "duplicate_queue_item")

      local q2 = assert(thread.send(t1.id, {
        text = "steer item",
        refs = { "app.lua:2" },
      }, { steer = true }))
      assert(q2.queued == true and q2.lane == "steering")
      assert(#t1.queue.steering == 1 and #t2.queue.steering == 0)

      assert(thread.stop(t1.id))
      assert(vim.o.busy == 0)
      assert(thread.send(t1.id, "NEEDS_INPUT:confirm"))
      assert(vim.wait(3000, function()
        return t1.status == "needs_input"
      end))
      assert(thread.send(t1.id, "override input"))
      assert(t1.pending_ui_request == nil)
      assert(vim.wait(3000, function()
        return t1.status == "idle"
      end))
    end)
  end
)

test("unviewed background thread marks unread on completion and set_viewed returns idle", function()
  with_workspace("th-unread", function(ws)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ws.id, title = "Background" }))
    assert(thread.set_viewed(th.id, false))
    assert(thread.send(th.id, "background work"))
    assert(vim.wait(3000, function()
      return th.status == "unread"
    end))

    ws.store.read_only = true
    local ro_ok, ro_err = thread.set_viewed(th.id, true)
    ws.store.read_only = false
    assert(ro_ok == false and ro_err == "read_only" and th.status == "unread")

    -- Re-running verifies the rejected read-only call did not flip rt.viewed to true.
    assert(thread.send(th.id, "second background work"))
    assert(vim.wait(3000, function()
      return th.status == "unread"
    end))

    assert(thread.set_viewed(th.id, true))
    assert(th.status == "idle")
  end)
end)

test(
  "withdraw_queue_item and stop roll back drafts, refs, and comments without touching queue.system",
  function()
    with_workspace("th-rollback-stop", function(ws)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ws.id, title = "RollbackStop" }))
      table.insert(th.queue.system, { id = "sys-1", text = "subagent finished" })

      local rolled_dispatches = {}
      thread.on_comment_rollback(function(_, dispatches)
        for _, d in ipairs(dispatches) do
          table.insert(rolled_dispatches, d)
        end
      end)

      assert(thread.send(th.id, "HOLD:1"))
      th.composer_draft = "existing"
      th.composer_refs = { "ref:a" }
      local q_a = assert(thread.send(th.id, {
        text = "first-send comment",
        refs = { "ref:a", "ref:b" },
        comment_ids = { "C-1" },
        comment_dispatches = { { id = "C-1", is_follow_up = false, text = "fix auth" } },
      }))
      local q_b = assert(thread.send(th.id, {
        text = "follow-up comment",
        refs = { "ref:b", "ref:c" },
        comment_ids = { "C-2" },
        comment_dispatches = { { id = "C-2", is_follow_up = true, text = "also handle nil" } },
      }, { steer = true }))

      local w_res = assert(thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id))
      assert(w_res.count == 1)
      assert(th.composer_draft == "existing\nfirst-send comment")
      assert(#th.composer_refs == 2)
      assert(#th.queue.follow_up == 0 and #th.queue.steering == 1)
      assert(#th.queue.system == 1 and th.queue.system[1].id == "sys-1")
      assert(rolled_dispatches[1].id == "C-1" and rolled_dispatches[1].is_follow_up == false)

      local s_res = assert(thread.stop(th.id))
      assert(s_res.count == 1 and th.status == "idle")
      assert(th.composer_draft:find("follow-up comment", 1, true))
      assert(#th.composer_refs == 3)
      assert(#th.queue.steering == 0 and #th.queue.follow_up == 0)
      assert(#th.queue.system == 1 and th.queue.system[1].id == "sys-1")
      assert(rolled_dispatches[2].id == "C-2" and rolled_dispatches[2].is_follow_up == true)
      assert(q_b.item.lane == "steering")
    end)
  end
)

test("interrupt and compact drain user queues into draft and preserve queue.system", function()
  with_workspace("th-rollback-int-cmp", function(ws)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ws.id, title = "InterruptCompact" }))
    table.insert(th.queue.system, { id = "sys-2", text = "bg notice" })

    assert(thread.send(th.id, "HOLD:2"))
    assert(thread.send(th.id, { text = "queued before interrupt", refs = { "ref:int" } }))
    local int_res = assert(thread.interrupt(th.id, "fresh priority task"))
    assert(int_res.rolled.count == 1)
    assert(th.composer_draft == "queued before interrupt")
    assert(th.composer_refs[1] == "ref:int")
    assert(#th.queue.system == 1 and th.queue.system[1].id == "sys-2")
    assert(vim.wait(3000, function()
      local last = th.messages[#th.messages]
      return th.status == "idle"
        and last
        and last.role == "assistant"
        and last.text == "echo:fresh priority task"
    end))

    th.composer_draft = ""
    assert(thread.set_viewed(th.id, false))
    assert(thread.send(th.id, "HOLD:3"))
    assert(thread.send(th.id, { text = "queued before compact", refs = { "ref:cmp" } }))
    local cmp_res = assert(thread.compact(th.id))
    assert(cmp_res.compacted == true and cmp_res.rolled.count == 1)
    assert(th.status == "idle" and vim.o.busy == 0)
    assert(th.composer_draft == "queued before compact")
    assert(#th.queue.follow_up == 0 and #th.queue.steering == 0)
    assert(#th.queue.system == 1 and th.queue.system[1].id == "sys-2")
  end)
end)

test(
  "detach keeps Pi alive; restart kills orphans, reconciles entries, and marks interrupted",
  function()
    with_workspace("th-restart", function(ws, repo, _, on_cleanup)
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local th = assert(thread.create({ ws_id = ws.id, title = "Persist" }))
      assert(thread.send(th.id, "first completed turn"))
      assert(vim.wait(3000, function()
        return th.status == "idle"
      end))

      assert(thread.send(th.id, "HANG:crash-mid-turn"))
      assert(vim.wait(3000, function()
        return th.status == "running"
      end))
      assert(thread.set_viewed(th.id, false))

      assert(thread.send(th.id, { text = "survives crash", refs = { "r1" } }))
      table.insert(th.queue.system, { id = "sys-crash", text = "bg done" })
      th.composer_draft = "unsent draft"
      th.composer_refs = { "r0" }

      assert(vim.wait(1000, function()
        return th.session_file ~= nil
          and vim.fn.filereadable(th.session_file) == 1
          and helpers.read_file(th.session_file):find("HANG:crash-mid-turn", 1, true) ~= nil
      end))

      -- Flush persisted thread state + running_process before simulating an abrupt restart.
      ws.store:close()
      local saved = vim.json.decode(helpers.read_file(repo .. "/.pide/threads.json"))
      local orphan_meta = assert(saved.threads[1] and saved.threads[1].running_process)
      on_cleanup("kill orphan Pi process", function()
        process.kill_verified_orphan(orphan_meta)
      end)

      local leaked_handles = {}
      local orig_stop_group = process.stop_group
      process.stop_group = function(handle)
        table.insert(leaked_handles, handle)
      end
      local reset_ok, reset_err = pcall(helpers.reset_all_modules)
      process.stop_group = orig_stop_group
      assert(reset_ok, reset_err)
      assert(#leaked_handles >= 1)

      assert(uv.kill(orphan_meta.pid, 0))

      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      local restored = assert(thread.restore_workspace(ws2))
      assert(#restored == 1)

      assert(vim.wait(1500, function()
        return not uv.kill(orphan_meta.pid, 0)
      end))

      local rth = restored[1]
      assert(rth.status == "interrupted")
      assert(#rth.messages == 3)
      assert(rth.messages[1].role == "user" and rth.messages[1].text == "first completed turn")
      assert(
        rth.messages[2].role == "assistant" and rth.messages[2].text == "echo:first completed turn"
      )
      assert(rth.messages[3].role == "user" and rth.messages[3].text == "HANG:crash-mid-turn")
      assert(#rth.queue.follow_up == 1 and rth.queue.follow_up[1].text == "survives crash")
      assert(#rth.queue.system == 1 and rth.queue.system[1].id == "sys-crash")
      assert(rth.composer_draft == "unsent draft")

      assert(thread.reconcile(rth.id))
      assert(#rth.messages == 3)

      assert(thread.send(rth.id, "after restart"))
      assert(vim.wait(3000, function()
        return rth.status == "idle"
      end))
      assert(#rth.messages == 5 and rth.messages[5].text == "echo:after restart")
    end)
  end
)

test("read-only second instance never kills primary Pi process or writes sessions", function()
  with_workspace("th-readonly", function(ws, repo)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ws.id, title = "Primary" }))
    assert(thread.send(th.id, "HOLD:primary-live"))
    assert(vim.wait(2000, function()
      return th.status == "running"
    end))
    ws.store:flush()
    local threads_json_before = helpers.read_file(repo .. "/.pide/threads.json")
    local saved = vim.json.decode(threads_json_before)
    local primary_pid = assert(saved.threads[1] and saved.threads[1].running_process).pid

    local script = string.format(
      [[
      local pide = require("pide")
      local workspace = require("pide.workspace")
      local thread = require("pide.thread")
      pide.setup({ agent = { command = { "python3", "-u", %q } } })
      local ro_ws = assert(workspace.open_default(%q, { silent = true }))
      assert(ro_ws.read_only == true)
      local restored = assert(thread.restore_workspace(ro_ws))
      assert(#restored == 1)
      local rid = restored[1].id
      local rec_ok, rec_err = thread.reconcile(rid)
      assert(rec_ok == false and rec_err == "read_only")
      local cr_ok, cr_err = thread.create({ ws_id = ro_ws.id, title = "Blocked" })
      assert(cr_ok == nil and cr_err == "read_only")
      local s_ok, s_err = thread.send(rid, "should fail")
      assert(s_ok == nil and s_err == "read_only")
      local st_ok, st_err = thread.stop(rid)
      assert(st_ok == nil and st_err == "read_only")
      local c_ok, c_err = thread.compact(rid)
      assert(c_ok == nil and c_err == "read_only")
      local m_ok, m_err = thread.set_model(rid, "p", "m")
      assert(m_ok == false and m_err == "read_only")
      ]],
      helpers.MOCK_PI,
      repo
    )
    helpers.run_child_nvim(script)
    assert(uv.kill(primary_pid, 0), "read-only instance must not kill primary Pi process")
    assert(
      helpers.read_file(repo .. "/.pide/threads.json") == threads_json_before,
      "read-only instance must not modify threads.json"
    )
    assert(thread.stop(th.id))
  end)
end)

test(
  "transcript preserves bashExecution, toolCall/thinking/toolResult, and stopReason error",
  function()
    with_workspace("th-entries", function(ws)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ws.id, title = "Entries" }))

      assert(thread.send(th.id, "BASH:uname -a"))
      assert(vim.wait(3000, function()
        return th.status == "idle"
      end))
      local found_bash = false
      for _, m in ipairs(th.messages) do
        if m.role == "bashExecution" and m.command == "uname -a" and m.output == "ran:uname -a" then
          found_bash = true
        end
      end
      assert(found_bash, "bashExecution command/output must be preserved from get_entries")

      assert(thread.send(th.id, "TOOL:read"))
      assert(vim.wait(3000, function()
        return th.status == "idle"
      end))
      local found_thinking_tool = false
      local found_tool_result = false
      for _, m in ipairs(th.messages) do
        if m.role == "assistant" and m.thinking == "checking file" and m.tool_calls then
          found_thinking_tool = true
        elseif m.role == "toolResult" and m.tool_name == "read" and m.text == "file body" then
          found_tool_result = true
        end
      end
      assert(found_thinking_tool, "thinking and toolCall blocks must be preserved")
      assert(found_tool_result, "toolResult entries must be preserved")

      assert(thread.send(th.id, "ERROR:rate_limited"))
      assert(vim.wait(3000, function()
        return th.status == "failed"
      end))
    end)
  end
)

test(
  "restore isolates cross-workspace legacy IDs and resumes by backend_session_id alone",
  function()
    with_workspace("th-cross-ws", function(ws1, _, run_dir)
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local th1 = assert(thread.create({ ws_id = ws1.id, title = "WS1" }))
      assert(thread.send(th1.id, "from ws1"))
      assert(vim.wait(3000, function()
        return th1.status == "idle"
      end))
      local sid = th1.backend_session_id
      assert(type(sid) == "string" and sid ~= "")

      local wt_base = run_dir .. "/worktrees"
      vim.fn.mkdir(wt_base, "p")
      local ws2 = assert(workspace.create_managed({
        source_root = ws1.root,
        name = "ws2",
        branch = "feat/ws2-threads",
        worktree_base = wt_base,
        silent = true,
      }))

      assert(ws1.store:write_json("threads.json", {
        threads = {
          {
            id = "t1",
            title = "Legacy WS1",
            status = "idle",
            backend_session_id = sid,
            messages = {},
          },
        },
      }))
      assert(ws2.store:write_json("threads.json", {
        threads = {
          {
            id = "t1",
            title = "Legacy WS2",
            status = "idle",
            messages = { { role = "user", text = "ws2 note" } },
          },
        },
      }))

      thread.reset()
      local r1 = assert(thread.restore_workspace(ws1))
      local r2 = assert(thread.restore_workspace(ws2))
      assert(#r1 == 1 and #r2 == 1)
      assert(r1[1].id ~= r2[1].id, "cross-workspace restore must not collide on thread ID")
      assert(r1[1].backend_session_id == sid, "must resume existing session by backend_session_id")
      assert(#r1[1].messages == 2 and r1[1].messages[2].text == "echo:from ws1")
      assert(thread.get(r1[1].id).ws_id == ws1.id and thread.get(r2[1].id).ws_id == ws2.id)
    end)
  end
)

test("initial prompt matching a queued text does not pop the queued item prematurely", function()
  with_workspace("th-same-text", function(ws)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ws.id, title = "SameText" }))
    assert(thread.send(th.id, "HOLD:same"))
    assert(thread.send(th.id, "HOLD:same"))
    assert(#th.queue.follow_up == 1)
    local rolled = assert(thread.stop(th.id))
    assert(rolled.count == 1 and th.composer_draft == "HOLD:same")
  end)
end)

test("tool execution refreshes clean buffers and protects dirty [+] buffers", function()
  with_workspace("th-tool-guard", function(ws, repo)
    local thread = require("pide.thread")
    local clean_file = repo .. "/clean.lua"
    local dirty_file = repo .. "/app.lua"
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

    local th = assert(thread.create({ ws_id = ws.id, title = "Edits" }))
    assert(thread.send(th.id, "EDIT:clean.lua:clean-v2"))
    assert(vim.wait(3000, function()
      return th.status == "idle"
    end))
    assert(vim.api.nvim_buf_get_lines(clean_buf, 0, -1, false)[1] == "clean-v2")

    assert(thread.send(th.id, "EDIT:app.lua:agent-overwrite"))
    assert(vim.wait(3000, function()
      return th.status == "idle"
    end))
    assert(vim.api.nvim_buf_get_lines(dirty_buf, 0, -1, false)[1] == "unsaved user code")
    assert(vim.bo[dirty_buf].modified == true)
    assert(#notices >= 1 and notices[1].level == vim.log.levels.WARN)
  end)
end)

test("VimLeavePre cleanly terminates spawned Pi child process group on Neovim exit", function()
  helpers.with_workspace({
    prefix = "th-vimleave",
    setup = false,
    open_default = false,
    files = { ["app.lua"] = { "initial" } },
  }, function(ctx)
    local meta_file = ctx.repo .. "/pi_meta.json"
    local recorded_meta = nil
    local function read_meta()
      if vim.fn.filereadable(meta_file) ~= 1 then
        return nil
      end
      local raw = table.concat(vim.fn.readfile(meta_file), "\n")
      return raw ~= "" and vim.json.decode(raw) or nil
    end
    ctx.on_cleanup("kill orphan Pi process", function()
      recorded_meta = recorded_meta or read_meta()
      if recorded_meta then
        process.kill_verified_orphan(recorded_meta)
      end
    end)

    helpers.run_child_nvim(string.format(
      [[
      local pide = require("pide")
      local workspace = require("pide.workspace")
      local thread = require("pide.thread")
      pide.setup({ agent = { command = { "python3", "-u", %q } } })
      local ws = assert(workspace.open_default(%q, { silent = true }))
      local th = assert(thread.create({ ws_id = ws.id, title = "Leave" }))
      assert(thread.send(th.id, "HOLD:exit"))
      ws.store:flush()
      local raw = table.concat(vim.fn.readfile(%q .. "/.pide/threads.json"), "\n")
      local saved = vim.json.decode(raw)
      local meta = assert(saved.threads[1] and saved.threads[1].running_process)
      vim.fn.writefile({ vim.json.encode(meta) }, %q)
      ]],
      helpers.MOCK_PI,
      ctx.repo,
      ctx.repo,
      meta_file
    ))
    recorded_meta = read_meta()
    local child_pid = recorded_meta and tonumber(recorded_meta.pid) or nil
    assert(child_pid and child_pid > 0, "missing recorded pi pid")
    assert(vim.wait(1500, function()
      return not uv.kill(child_pid, 0)
    end))
  end)
end)

local function with_ephemeral_env(prefix, fn)
  helpers.with_workspace({
    prefix = prefix,
    open_default = false,
    create_repo = false,
  }, function(ctx)
    local thread = require("pide.thread")
    local work_dir = ctx.run_dir .. "/work"
    assert(vim.fn.mkdir(work_dir, "p") == 1)

    local events = {}
    local turn_completes = {}
    thread.on_event(function(ev)
      table.insert(events, ev)
    end)
    thread.on_turn_complete(function(th, info)
      table.insert(turn_completes, { th = th, info = info })
    end)

    fn(thread, ctx, work_dir)

    assert(vim.fn.isdirectory(work_dir .. "/.pide") == 0)
    assert(#thread.list() == 0)
    assert(#events == 0 and #turn_completes == 0)
    assert(vim.o.busy == 0)
  end)
end

local function assert_ephemeral_failure(res, expected_reason, expected_error)
  assert(res.ok == false and res.reason == expected_reason)
  if expected_error ~= nil then
    assert(res.error == expected_error)
  else
    assert(type(res.error) == "string" and res.error ~= "")
  end
  if expected_reason == "cancelled" then
    assert(res.cancelled == true)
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
    elseif arg == "--model" then
      flags.model = argv[i + 1]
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
    "#!/usr/bin/env python3",
    "import json, os, sys",
    string.format("with open(%q, 'w', encoding='utf-8') as f:", argv_file),
    "    json.dump(sys.argv[1:], f)",
    string.format(
      "os.execv(sys.executable, [sys.executable, '-u', %q, *sys.argv[1:]])",
      helpers.MOCK_PI
    ),
  }, wrapper)
  assert(uv.fs_chmod(wrapper, tonumber("755", 8)))
  return wrapper, argv_file
end

local function write_failing_rpc_script(run_dir, name, exit_after_error)
  local script = run_dir .. "/" .. name
  local lines = {
    "import json, sys",
    "for raw in sys.stdin:",
    "    req = json.loads(raw)",
    "    rid, cmd = req.get('id'), req.get('type')",
    "    if cmd == 'get_state':",
    "        data = {'model': {'provider': 'p0', 'id': 'm0'}, 'thinkingLevel': 'low'}",
    "        resp = {'id': rid, 'type': 'response', 'command': cmd,"
      .. " 'success': True, 'data': data}",
    "    else:",
    "        resp = {'id': rid, 'type': 'response', 'command': cmd,"
      .. " 'success': False, 'error': 'unknown model'}",
    "    sys.stdout.write(json.dumps(resp) + '\\n')",
    "    sys.stdout.flush()",
  }
  if exit_after_error then
    table.insert(lines, "    if cmd != 'get_state':")
    table.insert(lines, "        sys.exit(1)")
  end
  vim.fn.writefile(lines, script)
  return script
end

local function write_hanging_group_script(ctx)
  local pids_file = ctx.run_dir .. "/hang_pids.json"
  local script = ctx.run_dir .. "/hang_group.py"
  vim.fn.writefile({
    "import json, os, subprocess, sys, time",
    "child = subprocess.Popen(['sleep', '30'], stdout=sys.stdout, stderr=sys.stderr)",
    string.format("with open(%q, 'w', encoding='utf-8') as f:", pids_file),
    "    json.dump({'parent': os.getpid(), 'child': child.pid}, f)",
    "for raw in sys.stdin:",
    "    req = json.loads(raw)",
    "    rid, cmd = req.get('id'), req.get('type')",
    "    if cmd == 'get_state':",
    "        data = {'model': {'provider': 'p', 'id': 'm'}, 'thinkingLevel': 'low'}",
    "        resp = {'id': rid, 'type': 'response', 'command': cmd,"
      .. " 'success': True, 'data': data}",
    "    else:",
    "        resp = {'id': rid, 'type': 'response', 'command': cmd, 'success': True}",
    "    sys.stdout.write(json.dumps(resp) + '\\n')",
    "    sys.stdout.flush()",
    "    if cmd == 'prompt':",
    "        time.sleep(30)",
  }, script)
  ctx.on_cleanup("ensure hang_group pids dead", function()
    if vim.fn.filereadable(pids_file) ~= 1 then
      return
    end
    local ok_p, pids = pcall(vim.json.decode, helpers.read_file(pids_file))
    if ok_p and type(pids) == "table" then
      if pids.child then
        pcall(uv.kill, pids.child, "sigkill")
      end
      if pids.parent then
        pcall(uv.kill, pids.parent, "sigkill")
      end
    end
  end)
  return script, pids_file
end

local function run_ephemeral_with_cancel(thread, work_dir, should_cancel, prompt_text)
  local orig_wait = vim.wait
  local triggered = false
  vim.wait = function(...)
    if not triggered and should_cancel(debug.getinfo(2, "nS")) then
      triggered = true
      return false, -2
    end
    return orig_wait(...)
  end
  local ok_c, out_or_err = pcall(thread.run_ephemeral, {
    prompt = prompt_text,
    cwd = work_dir,
    command = { "python3", "-u", helpers.MOCK_PI },
    timeout_ms = 3000,
  })
  vim.wait = orig_wait
  assert(ok_c, tostring(out_or_err))
  assert(triggered, "expected cancel stub to trigger")
  return out_or_err
end

local function assert_removed_exports_absent(thread)
  for _, removed in ipairs({
    "get_client",
    "rollback_queued_items",
    "detach_ui",
    "mark_read",
    "fork_thread",
  }) do
    assert(thread[removed] == nil, "removed export must be absent: " .. removed)
  end
end

local function assert_timeout_reaps_process_group(thread, ctx, work_dir)
  local hang_script, pids_file = write_hanging_group_script(ctx)
  local res_timeout = thread.run_ephemeral({
    prompt = "hang",
    cwd = work_dir,
    command = { "python3", "-u", hang_script },
    timeout_ms = 250,
  })
  assert_ephemeral_failure(res_timeout, "timeout", "timeout")
  local pids = vim.json.decode(helpers.read_file(pids_file))
  assert(
    vim.wait(1000, function()
      return not uv.kill(pids.parent, 0) and not uv.kill(pids.child, 0)
    end),
    "timeout finally must reap both parent and grandchild process group"
  )
end

local function assert_cancel_paths(thread, work_dir)
  local res_cancel_rpc = run_ephemeral_with_cancel(thread, work_dir, function(info)
    return info ~= nil
      and type(info.source) == "string"
      and info.source:find("transport_pi.lua", 1, true) ~= nil
  end, "cancel rpc")
  assert_ephemeral_failure(res_cancel_rpc, "cancelled", "cancelled")

  local res_cancel_wait = run_ephemeral_with_cancel(thread, work_dir, function(info)
    return info ~= nil
      and type(info.source) == "string"
      and info.source:find("thread/runtime.lua", 1, true) ~= nil
  end, "HOLD:cancel")
  assert_ephemeral_failure(res_cancel_wait, "cancelled", "cancelled")
end

test("thread public boundary and run_ephemeral command forms leave zero persisted state", function()
  with_ephemeral_env("th-ephemeral-ok", function(thread, ctx, work_dir)
    assert_removed_exports_absent(thread)

    local res_arr = thread.run_ephemeral({
      prompt = "hello array",
      cwd = work_dir,
      provider = "mock-provider",
      model = "mock-sonnet",
      thinking = "low",
      command = { "python3", "-u", helpers.MOCK_PI },
      timeout_ms = 3000,
    })
    assert(res_arr.ok == true and res_arr.text == "echo:hello array")
    assert(res_arr.reason == nil and res_arr.error == nil)

    local wrapper, argv_file = write_argv_capture_wrapper(ctx.run_dir)
    local res_str = thread.run_ephemeral({
      prompt = "hello string",
      cwd = work_dir,
      provider = "",
      model = "gpt-5.2",
      thinking = "medium",
      command = wrapper,
      timeout_ms = 3000,
    })
    assert(res_str.ok == true and res_str.text == "echo:hello string")

    local flags = parse_cli_flags(vim.json.decode(helpers.read_file(argv_file)))
    assert(flags.no_session and flags.no_tools and not flags.session_dir)
    assert(flags.model == "gpt-5.2", "empty provider must not produce leading / in --model")
    assert(flags.thinking == "medium")
  end)
end)

test("run_ephemeral reports all structured failure reasons and reaps process groups", function()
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
        command = { "python3", "-u", helpers.MOCK_PI },
        timeout_ms = 3000,
      }),
      "rpc_error",
      "rate_limited"
    )

    local bad_rpc_script = write_failing_rpc_script(ctx.run_dir, "bad_rpc.py", false)
    assert_ephemeral_failure(
      thread.run_ephemeral({
        prompt = "hi",
        cwd = work_dir,
        provider = "openai",
        model = "gpt-5.2",
        command = { "python3", "-u", bad_rpc_script },
        timeout_ms = 3000,
      }),
      "rpc_error",
      "unknown model"
    )

    local bad_rpc_exit_script = write_failing_rpc_script(ctx.run_dir, "bad_rpc_exit.py", true)
    assert_ephemeral_failure(
      thread.run_ephemeral({
        prompt = "hi",
        cwd = work_dir,
        provider = "openai",
        model = "gpt-5.2",
        command = { "python3", "-u", bad_rpc_exit_script },
        timeout_ms = 3000,
      }),
      "rpc_error",
      "unknown model"
    )

    assert_ephemeral_failure(
      thread.run_ephemeral({
        prompt = "hi",
        cwd = work_dir,
        command = { "false" },
        timeout_ms = 2000,
      }),
      "exit_error"
    )

    local empty_rules = ctx.run_dir .. "/empty_rules.json"
    vim.fn.writefile({ vim.json.encode({ default = "   \n  " }) }, empty_rules)
    assert_ephemeral_failure(
      thread.run_ephemeral({
        prompt = "give empty",
        cwd = work_dir,
        command = { "python3", "-u", helpers.MOCK_PI, "--reply-rules", empty_rules },
        timeout_ms = 3000,
      }),
      "empty_output",
      "empty response"
    )

    assert_timeout_reaps_process_group(thread, ctx, work_dir)
    assert_cancel_paths(thread, work_dir)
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

print(string.format("thread tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
