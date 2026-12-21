local process = require("pide.process")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local uv = vim.uv

local function with_workspace(prefix, fn)
  helpers.with_workspace({
    prefix = prefix or "thread",
    files = { ["app.lua"] = { "initial" } },
  }, function(ctx)
    fn(ctx.ws, ctx.repo, ctx.run_dir, ctx.on_cleanup, ctx)
  end)
end

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test("thread lazily materializes Pi session, isolates state, and streams turns", function()
  with_workspace("th-basic", function(ws)
    local thread = require("pide.thread")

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
    assert(assert(thread.compact(t2.id)).compacted == false and t2.backend_session_id == nil)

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
    assert(thread.reconcile(t1.id) and #t1.messages == 2)
  end)
end)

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

test("abort stops an unbound running thread while keeping user queues intact", function()
  with_workspace("th-abort", function(ws)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ws.id, title = "Abort" }))

    assert(thread.send(th.id, "HOLD:abort"))
    assert(th.status == "running")
    assert(thread.send(th.id, { text = "queued follow-up" }))
    assert(#th.queue.follow_up == 1)

    local res, err = thread.abort(th.id)
    assert(err == nil and type(res) == "table" and res.aborted == true)
    assert(th.status == "idle")
    assert(#th.queue.follow_up == 1 and th.queue.follow_up[1].text == "queued follow-up")
    assert(#th.queue.steering == 0 and th.composer_draft == "")
  end)
end)

test(
  "withdraw and stop roll back user queues and comments without touching queue.system",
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
      assert(thread.send(th.id, {
        text = "follow-up comment",
        refs = { "ref:b", "ref:c" },
        comment_ids = { "C-2" },
        comment_dispatches = { { id = "C-2", is_follow_up = true, text = "also handle nil" } },
      }, { steer = true }))

      local w_res = assert(thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id))
      assert(w_res.count == 1 and th.composer_draft == "existing\nfirst-send comment")
      assert(#th.composer_refs == 2 and #th.queue.follow_up == 0 and #th.queue.steering == 1)
      assert(rolled_dispatches[1].id == "C-1" and rolled_dispatches[1].is_follow_up == false)

      local s_res = assert(thread.stop(th.id))
      assert(s_res.count == 1 and th.status == "idle")
      assert(th.composer_draft:find("follow-up comment", 1, true) and #th.composer_refs == 3)
      assert(rolled_dispatches[2].id == "C-2" and rolled_dispatches[2].is_follow_up == true)
      assert(#th.queue.system == 1 and th.queue.system[1].id == "sys-1")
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
    assert(int_res.rolled.count == 1 and th.composer_draft == "queued before interrupt")
    assert(vim.wait(3000, function()
      local last = th.messages[#th.messages]
      return th.status == "idle" and last and last.text == "echo:fresh priority task"
    end))

    th.composer_draft = ""
    assert(thread.send(th.id, "HOLD:3"))
    assert(thread.send(th.id, { text = "queued before compact" }))
    local cmp_res = assert(thread.compact(th.id))
    assert(cmp_res.compacted == true and cmp_res.rolled.count == 1 and th.status == "idle")
    assert(th.composer_draft == "queued before compact")
    assert(#th.queue.system == 1 and th.queue.system[1].id == "sys-2")
  end)
end)

test("detach keeps Pi alive; restart reconciles entries and marks interrupted", function()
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

    assert(vim.wait(5000, function()
      return th.session_file ~= nil
        and vim.fn.filereadable(th.session_file) == 1
        and helpers.read_file(th.session_file):find("HANG:crash-mid-turn", 1, true) ~= nil
    end))
    -- mock_pi records its pid in the session header; process metadata is no longer persisted.
    local orphan_pid = assert(vim.json.decode(vim.fn.readfile(th.session_file)[1]).pid)
    -- The orphan is leaked on purpose; Windows cannot remove its cwd until it exits.
    on_cleanup("kill leaked Pi", function()
      if process.is_pid_alive(orphan_pid) then
        pcall(uv.kill, orphan_pid, "sigkill")
        vim.wait(5000, function()
          return not process.is_pid_alive(orphan_pid)
        end)
      end
    end)

    -- Flush persisted thread state before simulating an abrupt restart.
    ws.store:close()
    local saved_threads = assert(vim.json.decode(helpers.read_file(repo .. "/.pide/threads.json")))
    assert(
      saved_threads.threads[1].running_process == nil,
      "threads.json must not persist process metadata"
    )

    local leaked_handles = {}
    local orig_stop = process.stop
    process.stop = function(handle)
      table.insert(leaked_handles, handle)
    end
    local reset_ok, reset_err = pcall(helpers.reset_all_modules)
    process.stop = orig_stop
    assert(reset_ok, reset_err)
    assert(#leaked_handles >= 1)

    -- The detached Pi survives the simulated crash.
    assert(uv.kill(orphan_pid, 0))

    local ws2 = assert(workspace.open_default(repo, { silent = true }))
    local restored = assert(thread.restore_workspace(ws2))
    assert(#restored == 1)

    -- Orphan cleanup on restart is abandoned (#98); the stale Pi outlives restore.
    assert(uv.kill(orphan_pid, 0))

    local rth = restored[1]
    assert(rth.status == "interrupted")
    assert(#rth.messages == 3)
    assert(rth.messages[1].role == "user" and rth.messages[1].text == "first completed turn")
    assert(
      rth.messages[2].role == "assistant" and rth.messages[2].text == "echo:first completed turn"
    )
    assert(rth.messages[3].role == "user" and rth.messages[3].text == "HANG:crash-mid-turn")
    assert(#rth.queue.follow_up == 0 and #rth.queue.steering == 0)
    assert(
      #rth.historical_queue == 1
        and rth.historical_queue[1].lane == "follow_up"
        and rth.historical_queue[1].text == "survives crash"
        and rth.historical_queue[1].historical == true
    )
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
end)

test("restore silently ignores legacy merge-produced metadata fields", function()
  with_workspace("th-legacy-meta", function(ws)
    local thread = require("pide.thread")

    assert(ws.store:write_json("threads.json", {
      threads = {
        {
          id = "t-legacy-meta",
          title = "Legacy metadata",
          status = "idle",
          messages = {},
          excluded_notes = { "note" },
          unresolved_conflicts = { "conflict" },
          assumptions = { "assumption" },
          evidence_links = { "link" },
        },
      },
    }))
    thread.reset()
    local restored = assert(thread.restore_workspace(ws))
    assert(#restored == 1)
    assert(
      restored[1].id == "t-legacy-meta"
        and restored[1].title == "Legacy metadata"
        and restored[1].status == "idle",
      "legacy merge-produced metadata fields must not break restore"
    )
  end)
end)

test("create drops dead merge-produced metadata fields from persisted threads.json", function()
  with_workspace("th-schema-drop", function(ws, repo)
    local thread = require("pide.thread")

    assert(thread.create({
      ws_id = ws.id,
      title = "Schema",
      excluded_notes = { "note" },
      unresolved_conflicts = { "conflict" },
      assumptions = { "assumption" },
      evidence_links = { "link" },
    }))
    local saved = assert(vim.json.decode(helpers.read_file(repo .. "/.pide/threads.json")))
    assert(#saved.threads == 1)
    assert(
      saved.threads[1].excluded_notes == nil
        and saved.threads[1].unresolved_conflicts == nil
        and saved.threads[1].assumptions == nil
        and saved.threads[1].evidence_links == nil,
      "threads.json must not persist dead merge-produced metadata fields"
    )
  end)
end)

test("read-only second instance never kills primary Pi process or writes sessions", function()
  with_workspace("th-readonly", function(ws, repo)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ws.id, title = "Primary" }))
    assert(thread.send(th.id, "HOLD:primary-live"))
    assert(vim.wait(2000, function()
      return th.status == "running"
    end))
    assert(vim.wait(2000, function()
      return th.session_file ~= nil and vim.fn.filereadable(th.session_file) == 1
    end))
    -- mock_pi records its pid in the session header; process metadata is no longer persisted.
    local primary_pid = assert(vim.json.decode(vim.fn.readfile(th.session_file)[1]).pid)
    ws.store:flush()
    local threads_json_before = helpers.read_file(repo .. "/.pide/threads.json")

    local script = string.format(
      [[
      local pide = require("pide")
      local workspace = require("pide.workspace")
      local thread = require("pide.thread")
      pide.setup({ agent = { command = { %q, "-u", %q } } })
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
      helpers.PYTHON,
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
    local function read_meta()
      if vim.fn.filereadable(meta_file) ~= 1 then
        return nil
      end
      local raw = table.concat(vim.fn.readfile(meta_file), "\n")
      return raw ~= "" and vim.json.decode(raw) or nil
    end

    helpers.run_child_nvim(string.format(
      [[
      local pide = require("pide")
      local workspace = require("pide.workspace")
      local thread = require("pide.thread")
      pide.setup({ agent = { command = { %q, "-u", %q } } })
      local ws = assert(workspace.open_default(%q, { silent = true }))
      local th = assert(thread.create({ ws_id = ws.id, title = "Leave" }))
      assert(thread.send(th.id, "HOLD:exit"))
      assert(vim.wait(2000, function()
        return th.session_file ~= nil and vim.fn.filereadable(th.session_file) == 1
      end))
      -- mock_pi records its pid in the session header; process metadata is no longer persisted.
      local header = vim.json.decode(vim.fn.readfile(th.session_file)[1])
      vim.fn.writefile({ vim.json.encode({ pid = header.pid }) }, %q)
      ]],
      helpers.PYTHON,
      helpers.MOCK_PI,
      ctx.repo,
      meta_file
    ))
    local recorded_meta = read_meta()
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
    -- Windows has no exec: os.execv starts a new process and exits, which the
    -- transport sees as Pi exiting. Keep the wrapper alive as the parent.
    string.format(
      "sys.exit(subprocess.call([sys.executable, '-u', %q, *sys.argv[1:]]))",
      helpers.MOCK_PI
    ),
  }, wrapper)
  return wrapper, argv_file
end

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
    assert(res_arr.ok == true and res_arr.text == "echo:hello array")

    local wrapper, argv_file = write_argv_capture_wrapper(ctx.run_dir)
    local res_wrap = thread.run_ephemeral({
      prompt = "hello string",
      cwd = work_dir,
      thinking = "medium",
      command = { helpers.PYTHON, "-u", wrapper },
      timeout_ms = 3000,
    })
    assert(res_wrap.ok == true and res_wrap.text == "echo:hello string")

    local flags = parse_cli_flags(vim.json.decode(helpers.read_file(argv_file)))
    assert(flags.no_session and flags.no_tools and not flags.session_dir)
    assert(flags.thinking == "medium")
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
  "on_event emit visits a snapshot so unsubscribing another listener during emit still runs it",
  function()
    with_workspace("th-emit-snapshot", function(ws)
      local thread = require("pide.thread")

      local b_called = false
      local unsub_b
      thread.on_event(function()
        unsub_b()
      end)
      unsub_b = thread.on_event(function()
        b_called = true
      end)

      assert(thread.create({ ws_id = ws.id, title = "Emit snapshot" }))
      assert(b_called == true)
    end)
  end
)

test(
  "run-bound client fans out concurrently to transcript, budget stats observer, and run stop",
  function()
    with_workspace("th-multicast-run", function(ws, _, _, on_cleanup, ctx)
      local agent = require("pide.transport_pi")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "SubagentRun" }))
      local client = assert(agent.spawn({
        command = ctx.cmd,
        cwd = ws.root,
        session_dir = ws.root .. "/.pide/sessions",
      }))
      on_cleanup("stop run client", function()
        if client:is_alive() then
          client:stop({ grace_ms = 50, term_ms = 100 })
        end
      end)

      local stats = { input = 0, output = 0, turns = 0 }
      local stopped_by_observer = false
      local exit_observed = false

      -- Register observers BEFORE binding so Runtime:attach_client must subscribe, not overwrite.
      local unsub_budget = client:subscribe(function(ev)
        if ev.type == "message_end" and type(ev.message) == "table" and ev.message.usage then
          stats.input = stats.input + (ev.message.usage.input or 0)
          stats.output = stats.output + (ev.message.usage.output or 0)
        elseif ev.type == "turn_end" then
          stats.turns = stats.turns + 1
        end
      end)

      local unsub_stopper
      unsub_stopper = client:subscribe({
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

      assert(client:call_sync("get_state", 3000))
      assert(thread.bind_run("run-concurrent", th.id, { client = client }))

      assert(client:call_sync("prompt", 3000, "first step"))
      assert(vim.wait(3000, function()
        return th.status == "idle" and #th.messages == 2 and stats.turns == 1
      end))
      assert(th.messages[2].text == "echo:first step")
      assert(stats.input == 10 and stats.output == 5)

      assert(client:call_sync("prompt", 3000, "HOLD:trigger-stop"))
      assert(vim.wait(3000, function()
        return stopped_by_observer and exit_observed and thread.run_binding("run-concurrent") == nil
      end))
      assert(not client:is_alive())

      unsub_budget()
      unsub_stopper()
    end)
  end
)

local function spawn_ready_client(ws, on_cleanup, ctx)
  local agent = require("pide.transport_pi")
  local client = assert(agent.spawn({
    command = ctx.cmd,
    cwd = ws.root,
    session_dir = ws.root .. "/.pide/sessions",
  }))
  on_cleanup("stop test client", function()
    if client:is_alive() then
      client:stop({ grace_ms = 50, term_ms = 100 })
    end
  end)
  assert(client:call_sync("get_state", 3000))
  return client
end

test(
  "run binding tracks bidirectional lookups and enforces run, thread, and client uniqueness",
  function()
    with_workspace("th-run-unique", function(ws, _, _, on_cleanup, ctx)
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "Bound" }))
      local other = assert(thread.create({ ws_id = ws.id, title = "Other" }))
      local client = spawn_ready_client(ws, on_cleanup, ctx)

      local bound = assert(thread.bind_run("run-1", th.id, { client = client }))
      assert(bound.run_id == "run-1" and bound.thread_id == th.id and bound.client == client)

      local bound_tid, info = thread.run_binding("run-1")
      assert(bound_tid == th.id and info.client == client)
      assert(thread.binding_for_thread(th.id) == "run-1")
      assert(thread.binding_for_client(client) == "run-1")

      assert(thread.bind_run("run-1", other.id) == nil)
      assert(thread.bind_run("run-dup", th.id) == nil)
      assert(thread.bind_run("run-dup", other.id, { client = client }) == nil)
    end)
  end
)

test("run binding rejects unhandled user commands with structured run_active errors", function()
  with_workspace("th-run-reject", function(ws, _, _, on_cleanup, ctx)
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "Gated" }))
    local client = spawn_ready_client(ws, on_cleanup, ctx)
    assert(thread.bind_run("run-1", th.id, { client = client }))

    local p_res, p_err = thread.send(th.id, "blocked prompt")
    assert(
      p_res == nil
        and type(p_err) == "table"
        and p_err.code == "run_active"
        and p_err.run_id == "run-1"
        and p_err.thread_id == th.id
        and p_err.command == "prompt"
        and tostring(p_err):find("run-1", 1, true)
    )

    local f_res, f_err = thread.send(th.id, "blocked follow_up", { mode = "follow_up" })
    assert(f_res == nil and f_err.code == "run_active" and f_err.command == "follow_up")

    local a_res, a_err = thread.abort(th.id)
    assert(a_res == nil and a_err.code == "run_active" and a_err.command == "abort")

    local c_res, c_err = thread.compact(th.id)
    assert(c_res == nil and c_err.code == "run_active" and c_err.command == "compact")

    local t_ok, t_err = thread.set_thinking(th.id, "high")
    assert(t_ok == false and t_err.code == "run_active" and t_err.command == "set_thinking")
  end)
end)

test("run binding routes handled commands to controller without mutating thread queues", function()
  with_workspace("th-run-route", function(ws, _, _, on_cleanup, ctx)
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "Routed" }))
    local client = spawn_ready_client(ws, on_cleanup, ctx)

    local routed = {}
    assert(thread.bind_run("run-1", th.id, {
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

    local steer_res = assert(thread.send(th.id, "focus on tests", { steer = true }))
    assert(steer_res.routed == true and #th.queue.steering == 0)
    local stop_res = assert(thread.stop(th.id))
    assert(stop_res.stopped == true and client:is_alive())
    local thinking_ok, thinking_err = thread.set_thinking(th.id, "high")
    assert(thinking_ok == true and thinking_err == nil)
    assert(
      #routed == 3
        and routed[1].cmd == "steer"
        and routed[2].cmd == "stop"
        and routed[3].cmd == "set_thinking"
        and routed[3].level == "high"
    )
  end)
end)

test("unbinding a run clears lookups and hands client ownership back to the thread", function()
  with_workspace("th-run-unbind", function(ws, _, _, on_cleanup, ctx)
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "Handback" }))
    local client = spawn_ready_client(ws, on_cleanup, ctx)

    assert(thread.bind_run("run-1", th.id, { client = client }))
    assert(thread.unbind_run("run-1") == true)
    assert(thread.unbind_run("run-1") == false)
    assert(thread.run_binding("run-1") == nil)
    assert(thread.binding_for_thread(th.id) == nil)
    assert(thread.binding_for_client(client) == nil)

    local handed = assert(thread.send(th.id, "after handback"))
    assert(handed.immediate == true)
    assert(vim.wait(3000, function()
      return th.status == "idle" and #th.messages == 2
    end))
    assert(th.messages[2].text == "echo:after handback")
  end)
end)

test("replacing a thread client isolates the new run binding when the old client exits", function()
  with_workspace("th-run-replace", function(ws, _, _, on_cleanup, ctx)
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "Replace" }))
    local client1 = spawn_ready_client(ws, on_cleanup, ctx)
    local client2 = spawn_ready_client(ws, on_cleanup, ctx)

    assert(thread.bind_run("run-1", th.id, { client = client1 }))
    assert(thread.unbind_run("run-1") == true)
    assert(thread.bind_run("run-2", th.id, { client = client2 }))
    assert(thread.run_binding("run-2") == th.id)

    local old_exited = false
    client1:subscribe({
      on_exit = function()
        old_exited = true
      end,
    })
    client1:stop({ grace_ms = 50, term_ms = 100 })
    assert(vim.wait(3000, function()
      return old_exited
    end))
    assert(thread.run_binding("run-2") == th.id and client2:is_alive())
  end)
end)

test("bound client exit clears the run binding and lets the thread resume sending", function()
  with_workspace("th-run-exit", function(ws, _, _, on_cleanup, ctx)
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "ExitCleanup" }))
    local client = spawn_ready_client(ws, on_cleanup, ctx)

    assert(thread.bind_run("run-exit", th.id, { client = client }))
    client:stop({ grace_ms = 50, term_ms = 100 })
    assert(vim.wait(3000, function()
      return thread.run_binding("run-exit") == nil
    end))
    assert(thread.binding_for_thread(th.id) == nil)
    assert(thread.binding_for_client(client) == nil)

    assert(thread.send(th.id, "after exit"))
    assert(vim.wait(3000, function()
      return th.status == "idle" and #th.messages == 2
    end))
    assert(th.messages[2].text == "echo:after exit")
  end)
end)

local function write_binary(path, bytes)
  local fd = assert(uv.fs_open(path, "w", 420))
  assert(uv.fs_write(fd, bytes, 0))
  uv.fs_close(fd)
end

local SAMPLE_PNG = "\137PNG\r\n\26\n\0\0\0\rIHDR"
local SAMPLE_JPG = "\255\216\255\224\0\16JFIF"
local SAMPLE_GIF = "GIF89a\1\0\1\0"
local SAMPLE_WEBP = "RIFF\24\0\0\0WEBPVP8 "

test("attachments validate MIME types and normalize metadata", function()
  with_workspace("th-att-mime", function(_, repo)
    local thread = require("pide.thread")
    local att = thread.attachments

    local png = repo .. "/shot.png"
    local jpg = repo .. "/photo.jpeg"
    local gif = repo .. "/anim.gif"
    local webp = repo .. "/icon.webp"
    local no_ext = repo .. "/magic_only"
    local txt = repo .. "/notes.txt"
    local empty = repo .. "/empty.png"

    write_binary(png, SAMPLE_PNG)
    write_binary(jpg, SAMPLE_JPG)
    write_binary(gif, SAMPLE_GIF)
    write_binary(webp, SAMPLE_WEBP)
    write_binary(no_ext, SAMPLE_PNG)
    write_binary(txt, "plain text")
    write_binary(empty, "")

    local m_png = assert(att.normalize(png))
    assert(m_png.mime_type == "image/png" and m_png.name == "shot.png" and m_png.data == nil)
    assert(assert(att.normalize(jpg)).mime_type == "image/jpeg")
    assert(assert(att.normalize(gif)).mime_type == "image/gif")
    assert(assert(att.normalize(webp)).mime_type == "image/webp")
    assert(assert(att.normalize(no_ext)).mime_type == "image/png")

    local bad_txt, txt_err = att.normalize(txt)
    assert(bad_txt == nil and txt_err:find("unsupported", 1, true))
    local bad_empty, empty_err = att.normalize(empty)
    assert(bad_empty == nil and empty_err:find("empty", 1, true))
    local bad_missing, miss_err = att.normalize(repo .. "/missing.png")
    assert(bad_missing == nil and miss_err:find("not found", 1, true))
    local bad_mime, mime_err = att.normalize({ path = png, mime_type = "image/svg+xml" })
    assert(bad_mime == nil and mime_err:find("unsupported", 1, true))
  end)
end)

test("attachments encode base64 image payloads", function()
  with_workspace("th-att-payload", function(_, repo)
    local thread = require("pide.thread")
    local att = thread.attachments

    local png = repo .. "/shot.png"
    local webp = repo .. "/icon.webp"
    write_binary(png, SAMPLE_PNG)
    write_binary(webp, SAMPLE_WEBP)

    local m_png = assert(att.normalize(png))
    local payload = assert(att.build_payload({ m_png, webp }))
    assert(#payload == 2)
    assert(
      payload[1].type == "image"
        and payload[1].mimeType == "image/png"
        and payload[1].data == vim.base64.encode(SAMPLE_PNG)
    )
    assert(
      payload[2].type == "image"
        and payload[2].mimeType == "image/webp"
        and payload[2].data == vim.base64.encode(SAMPLE_WEBP)
    )
  end)
end)

test(
  "attachments expand leading tilde paths on normalize, attach_image, and detach_image",
  function()
    with_workspace("th-att-tilde", function(ws, repo)
      local thread = require("pide.thread")
      local fake_home = repo .. "/fake_home"
      vim.fn.mkdir(fake_home .. "/shots", "p")
      local img = fake_home .. "/shots/home.png"
      write_binary(img, SAMPLE_PNG)

      local orig_home = vim.env.HOME
      vim.env.HOME = fake_home
      local ok, err = pcall(function()
        local meta = assert(thread.attachments.normalize("~/shots/home.png", repo))
        assert(meta.name == "home.png" and meta.mime_type == "image/png")
        assert(meta.path == require("pide.util").normalize_path(img))

        local th = assert(thread.create({ ws_id = ws.id, title = "TildeAtt" }))
        local attached = assert(thread.attach_image(th.id, "~/shots/home.png"))
        assert(attached.path == meta.path and #thread.draft_attachments(th.id) == 1)

        local detached = assert(thread.detach_image(th.id, "~/shots/home.png"))
        assert(detached.path == meta.path and #thread.draft_attachments(th.id) == 0)
      end)
      vim.env.HOME = orig_home
      assert(ok, err)
    end)
  end
)

test("thread sends image attachments on prompt, steer, and follow_up", function()
  helpers.with_workspace({
    prefix = "th-att-send",
    files = { ["app.lua"] = { "initial" } },
  }, function(ctx)
    local pide = require("pide")
    local thread = require("pide.thread")

    local rules_path = ctx.run_dir .. "/rules.json"
    vim.fn.writefile({
      vim.json.encode({
        rules = {
          { contains = "prompt-img", delay_ms = 800, reply = "saw-prompt" },
          { contains = "steer-img", reply = "saw-steer" },
          { contains = "follow-img", reply = "saw-follow" },
        },
      }),
    }, rules_path)
    pide.setup({
      agent = {
        command = { helpers.PYTHON, "-u", helpers.MOCK_PI, "--reply-rules", rules_path },
      },
    })

    local png = ctx.repo .. "/p1.png"
    local jpg = ctx.repo .. "/p2.jpg"
    local gif = ctx.repo .. "/p3.gif"
    write_binary(png, SAMPLE_PNG)
    write_binary(jpg, SAMPLE_JPG)
    write_binary(gif, SAMPLE_GIF)

    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ImgSend" }))
    assert(thread.send(th.id, { text = "prompt-img", attachments = { "p1.png" } }))

    local q_f = assert(thread.send(th.id, { text = "follow-img", attachments = { gif } }))
    assert(q_f.queued == true and q_f.lane == "follow_up")
    local q_s = assert(thread.send(th.id, { text = "steer-img", attachments = { jpg } }, {
      steer = true,
    }))
    assert(q_s.queued == true and q_s.lane == "steering")

    assert(vim.wait(4000, function()
      return th.status == "idle" and #th.messages == 6
    end))

    assert(
      th.messages[1].role == "user"
        and th.messages[1].images
        and th.messages[1].images[1].mime_type == "image/png"
        and th.messages[1].images[1].data == nil
    )
    assert(
      th.messages[3].role == "user"
        and th.messages[3].text == "steer-img"
        and th.messages[3].images[1].mime_type == "image/jpeg"
    )
    assert(
      th.messages[5].role == "user"
        and th.messages[5].text == "follow-img"
        and th.messages[5].images[1].mime_type == "image/gif"
    )

    local raw_session = helpers.read_file(th.session_file)
    assert(raw_session:find(vim.base64.encode(SAMPLE_PNG), 1, true))
    assert(raw_session:find(vim.base64.encode(SAMPLE_JPG), 1, true))
    assert(raw_session:find(vim.base64.encode(SAMPLE_GIF), 1, true))
  end)
end)

test("thread rejects image attachments when model.input excludes image", function()
  with_workspace("th-att-text-only", function(ws, repo)
    local thread = require("pide.thread")
    assert(thread.attachments.validate_model(nil) == true)
    assert(thread.attachments.validate_model({ "text", "image" }) == true)

    local png = repo .. "/p1.png"
    write_binary(png, SAMPLE_PNG)

    local txt_th = assert(thread.create({
      ws_id = ws.id,
      title = "TextOnly",
      provider = "mock-provider",
      model = "text-only-v1",
    }))
    local res, err = thread.send(txt_th.id, { text = "describe", attachments = { png } })
    assert(res == nil and err:find("does not support image", 1, true))
    assert(txt_th.status == "idle")
  end)
end)

test("thread detach_image removes draft attachments by name, path, and index", function()
  with_workspace("th-att-detach", function(ws, repo)
    local thread = require("pide.thread")
    local img_a = repo .. "/a.png"
    local img_b = repo .. "/b.webp"
    local img_c = repo .. "/c.jpg"
    write_binary(img_a, SAMPLE_PNG)
    write_binary(img_b, SAMPLE_WEBP)
    write_binary(img_c, SAMPLE_JPG)

    local th = assert(thread.create({ ws_id = ws.id, title = "DetachAtt" }))
    assert(thread.attach_image(th.id, "a.png"))
    assert(thread.attach_image(th.id, img_b))
    assert(thread.attach_image(th.id, img_c))
    assert(#thread.draft_attachments(th.id) == 3)

    local by_name = assert(thread.detach_image(th.id, "b.webp"))
    assert(by_name.name == "b.webp" and #thread.draft_attachments(th.id) == 2)

    local by_rel = assert(thread.detach_image(th.id, "a.png"))
    assert(by_rel.name == "a.png" and #thread.draft_attachments(th.id) == 1)

    local by_idx = assert(thread.detach_image(th.id, 1))
    assert(by_idx.name == "c.jpg" and #thread.draft_attachments(th.id) == 0)
  end)
end)

test(
  "queue items carry lightweight attachments and withdraw/stop restores refs and attachments",
  function()
    with_workspace("th-att-queue", function(ws, repo)
      local thread = require("pide.thread")

      local img_a = repo .. "/a.png"
      local img_b = repo .. "/b.webp"
      local img_c = repo .. "/c.jpg"
      write_binary(img_a, SAMPLE_PNG)
      write_binary(img_b, SAMPLE_WEBP)
      write_binary(img_c, SAMPLE_JPG)

      local th = assert(thread.create({ ws_id = ws.id, title = "QueueAtt" }))
      table.insert(th.queue.system, { id = "sys-keep", text = "keep me" })
      assert(thread.send(th.id, "HOLD:queue-att"))
      assert(th.status == "running")

      th.composer_draft = "existing"
      th.composer_refs = { "ref:1" }
      assert(thread.attach_image(th.id, img_a))

      local q1 = assert(thread.send(th.id, {
        text = "queued follow-up",
        refs = { "ref:1", "ref:2" },
        attachments = { img_a, img_b },
      }))
      assert(q1.item.attachments[1].data == nil and #q1.item.attachments == 2)

      local q2 = assert(thread.send(th.id, {
        text = "queued steer",
        refs = { "ref:3" },
        attachments = { img_c },
      }, { steer = true }))
      assert(
        q2.item.attachments[1].mime_type == "image/jpeg" and q2.item.attachments[1].data == nil
      )

      local w_res = assert(thread.withdraw_queue_item(th.id, "follow_up", q1.item.id))
      assert(w_res.count == 1 and #w_res.attachments == 2)
      assert(th.composer_draft == "existing\nqueued follow-up")
      assert(#th.composer_refs == 2)
      assert(#th.draft_attachments == 2)
      assert(th.draft_attachments[1].name == "a.png" and th.draft_attachments[2].name == "b.webp")
      assert(#th.queue.steering == 1)

      local s_res = assert(thread.stop(th.id))
      assert(s_res.count == 1 and #s_res.attachments == 1)
      assert(#th.composer_refs == 3)
      assert(#th.draft_attachments == 3 and th.draft_attachments[3].name == "c.jpg")
      assert(#th.queue.system == 1 and th.queue.system[1].id == "sys-keep")
    end)
  end
)

test("resync_client warns and rolls back queued item when attachment disappears", function()
  helpers.with_workspace({
    prefix = "th-att-resync-fail",
    files = { ["app.lua"] = { "initial" } },
  }, function(ctx)
    local pide = require("pide")
    local thread = require("pide.thread")

    local rules_path = ctx.run_dir .. "/rules.json"
    vim.fn.writefile({
      vim.json.encode({
        rules = {
          { contains = "slow-first", delay_ms = 800, reply = "done-first" },
        },
      }),
    }, rules_path)
    pide.setup({
      agent = {
        command = { helpers.PYTHON, "-u", helpers.MOCK_PI, "--reply-rules", rules_path },
      },
    })

    local gone = ctx.repo .. "/gone.png"
    write_binary(gone, SAMPLE_PNG)

    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ResyncFail" }))
    assert(thread.send(th.id, "slow-first"))
    local q1 = assert(thread.send(th.id, "withdraw-me"))
    assert(thread.send(th.id, { text = "needs-gone-img", attachments = { gone } }))

    assert(os.remove(gone))

    local notices = {}
    local orig_notify = vim.notify
    vim.notify = function(msg, level)
      table.insert(notices, { msg = tostring(msg), level = level })
    end
    local ok, err = pcall(function()
      assert(thread.withdraw_queue_item(th.id, "follow_up", q1.item.id))
    end)
    vim.notify = orig_notify
    assert(ok, err)

    assert(#th.queue.follow_up == 0)
    assert(th.composer_draft:find("needs-gone-img", 1, true))
    assert(th.composer_draft:find("withdraw-me", 1, true))
    assert(#th.draft_attachments == 1 and th.draft_attachments[1].name == "gone.png")

    local warned = false
    for _, n in ipairs(notices) do
      if n.level == vim.log.levels.WARN and n.msg:find("attachment", 1, true) then
        warned = true
      end
    end
    assert(warned)

    assert(vim.wait(4000, function()
      return th.status == "idle" and #th.messages >= 2
    end))
    assert(#th.messages == 2)
  end)
end)

test(
  "draft and queued attachments persist in threads.json without base64 and round-trip cleanly",
  function()
    with_workspace("th-att-persist", function(ws, repo)
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local img_draft = repo .. "/draft.png"
      local img_queued = repo .. "/queued.webp"
      write_binary(img_draft, SAMPLE_PNG)
      write_binary(img_queued, SAMPLE_WEBP)

      local th = assert(thread.create({ ws_id = ws.id, title = "PersistAtt" }))
      assert(thread.attach_image(th.id, img_draft))
      assert(thread.send(th.id, "HOLD:persist"))
      assert(thread.send(th.id, {
        text = "waiting with image",
        refs = { "app.lua:1" },
        attachments = { img_queued },
      }))

      ws.store:flush()
      local raw_json = helpers.read_file(repo .. "/.pide/threads.json")
      assert(not raw_json:find(vim.base64.encode(SAMPLE_PNG), 1, true))
      assert(not raw_json:find(vim.base64.encode(SAMPLE_WEBP), 1, true))

      local saved = assert(vim.json.decode(raw_json))
      assert(#saved.threads == 1)
      assert(
        #saved.threads[1].draft_attachments == 1
          and saved.threads[1].draft_attachments[1].name == "draft.png"
          and saved.threads[1].draft_attachments[1].mime_type == "image/png"
      )
      assert(
        #saved.threads[1].queue.follow_up == 1
          and saved.threads[1].queue.follow_up[1].attachments[1].name == "queued.webp"
          and saved.threads[1].queue.follow_up[1].attachments[1].mime_type == "image/webp"
      )

      ws.store:close()
      helpers.reset_all_modules()

      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      local restored = assert(thread.restore_workspace(ws2))
      assert(#restored == 1)
      local rth = restored[1]
      assert(
        #rth.draft_attachments == 1
          and rth.draft_attachments[1].name == "draft.png"
          and rth.draft_attachments[1].mime_type == "image/png"
      )
      assert(#rth.queue.follow_up == 0 and #rth.queue.steering == 0)
      assert(
        #rth.historical_queue == 1
          and #rth.historical_queue[1].attachments == 1
          and rth.historical_queue[1].attachments[1].name == "queued.webp"
          and rth.historical_queue[1].attachments[1].mime_type == "image/webp"
      )
    end)
  end
)

test(
  "get_available_thinking_levels falls back offline and queries live model-scoped levels",
  function()
    with_workspace("th-thinking-levels", function(ws)
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "ThinkingLevels" }))
      local offline = thread.get_available_thinking_levels(th.id)
      assert(type(offline) == "table" and vim.tbl_contains(offline, "max"))
      table.insert(offline, "mutated")
      assert(not vim.tbl_contains(thread.THINKING_LEVELS, "mutated"))

      local unknown = thread.get_available_thinking_levels("missing-thread")
      assert(type(unknown) == "table" and vim.tbl_contains(unknown, "max"))

      assert(thread.send(th.id, "hello"))
      assert(vim.wait(3000, function()
        return th.status == "idle"
      end))

      local live = thread.get_available_thinking_levels(th.id)
      assert(vim.tbl_contains(live, "max"))

      assert(thread.set_model(th.id, "anthropic", "claude-sonnet-4-5"))
      local sonnet = thread.get_available_thinking_levels(th.id)
      assert(vim.tbl_contains(sonnet, "high"))
      assert(not vim.tbl_contains(sonnet, "xhigh"))
      assert(not vim.tbl_contains(sonnet, "max"))

      assert(thread.set_model(th.id, "anthropic", "claude-opus-4-5"))
      local opus = thread.get_available_thinking_levels(th.id)
      assert(vim.tbl_contains(opus, "max"))
    end)
  end
)

test(
  "enqueue_system enforces guards, deduplicates retained items, and isolates user lanes",
  function()
    with_workspace("th-sys-dedupe", function(ws, repo)
      local thread = require("pide.thread")

      local miss_item, miss_err = thread.enqueue_system("th-missing", {
        kind = "notice",
        text = "ignored",
        source = { domain = "thread", thread_id = "th-missing" },
        dedupe_key = "miss-1",
      })
      assert(miss_item == nil and type(miss_err) == "string")

      local th = assert(thread.create({ ws_id = ws.id, title = "SysDedupe" }))
      ws.store.read_only = true
      local ro_item, ro_err = thread.enqueue_system(th.id, {
        kind = "notice",
        text = "blocked",
        source = { domain = "thread", thread_id = th.id },
        dedupe_key = "ro-1",
      })
      ws.store.read_only = false
      assert(ro_item == nil and ro_err == "read_only" and #th.queue.system == 0)

      local s1 = assert(thread.enqueue_system(th.id, {
        kind = "run_result",
        text = "subagent done",
        source = { domain = "subagents", run_id = "r-1" },
        evidence = { "app.lua:1" },
        dedupe_key = "shared-key",
      }))
      assert(s1.id == "s1" and s1.lane == "system" and s1.delivered == false)
      assert(th.backend_session_id == nil and th.status == "idle" and #th.messages == 0)

      local saved = assert(vim.json.decode(helpers.read_file(repo .. "/.pide/threads.json")))
      assert(#saved.threads[1].queue.system == 1 and saved.threads[1].queue.system[1].id == "s1")

      local dup_pending = assert(thread.enqueue_system(th.id, {
        kind = "run_result",
        text = "duplicate pending",
        source = { domain = "subagents", run_id = "r-1" },
        dedupe_key = "shared-key",
      }))
      assert(dup_pending == s1 and #th.queue.system == 1)

      assert(thread.has_dedupe_key(th.id, "shared-key") == false)
      local w_res, w_err = thread.withdraw_queue_item(th.id, "system", s1.id)
      assert(w_res == nil and w_err == "cannot withdraw from lane: system")

      assert(thread.stop(th.id))
      assert(thread.compact(th.id))
      assert(#th.queue.system == 1 and th.queue.system[1].delivered == false)

      assert(thread.send(th.id, { text = "deliver now", dedupe_key = "shared-key" }))
      assert(vim.wait(3000, function()
        return th.status == "idle" and #th.messages == 2
      end))
      assert(s1.delivered == true and type(s1.delivered_at) == "number")

      local dup_delivered = assert(thread.enqueue_system(th.id, {
        kind = "run_result",
        text = "duplicate after delivery",
        source = { domain = "subagents", run_id = "r-1" },
        dedupe_key = "shared-key",
      }))
      assert(dup_delivered == s1 and #th.queue.system == 1 and s1.delivered == true)
    end)
  end
)

test(
  "background_result event enqueues into parent queue.system and thread.reset unsubscribes",
  function()
    with_workspace("th-bg-result", function(ws)
      local background = require("pide.background")
      local thread = require("pide.thread")

      local captured_listener = nil
      local unsubscribed = false
      local orig_on_event = background.on_event
      background.on_event = function(fn)
        captured_listener = fn
        return function()
          unsubscribed = true
        end
      end

      local ok, err = pcall(function()
        thread.enable()
        assert(type(captured_listener) == "function")

        local th = assert(thread.create({ ws_id = ws.id, title = "BgParent" }))
        captured_listener({
          type = "background_result",
          task_id = "bg-1",
          ws_id = ws.id,
          thread_id = th.id,
          status = "exited",
          exit_code = 0,
          summary = "tests green",
          evidence = { ".pide/logs/bg-1.log" },
        })
        assert(#th.queue.system == 1)
        local item1 = th.queue.system[1]
        assert(item1.kind == "background_result" and item1.source.domain == "background")
        assert(item1.source.task_id == "bg-1" and item1.dedupe_key == "background_result:bg-1")
        assert(item1.partial == nil and item1.delivered == false)
        assert(vim.deep_equal(item1.evidence, { ".pide/logs/bg-1.log" }))
        assert(th.backend_session_id == nil and th.status == "idle")

        captured_listener({
          type = "background_result",
          task_id = "bg-2",
          ws_id = ws.id,
          thread_id = th.id,
          status = "failed",
          exit_code = 1,
          summary = "lint failed",
          evidence = { ".pide/logs/bg-2.log" },
          dedupe_key = "custom-bg-key",
        })
        assert(#th.queue.system == 2 and th.queue.system[2].dedupe_key == "custom-bg-key")

        captured_listener({
          type = "background_result",
          task_id = "bg-orphan",
          ws_id = ws.id,
          thread_id = "th-nonexistent",
          status = "exited",
          exit_code = 0,
          summary = "ignored",
          evidence = {},
        })
        assert(#th.queue.system == 2)

        thread.reset()
        assert(unsubscribed == true)
      end)
      background.on_event = orig_on_event
      assert(ok, err)
    end)
  end
)

test(
  "system delivery folds on non-slash prompts, escapes closing tag, and skips slash commands",
  function()
    helpers.with_workspace({
      prefix = "th-sys-slash",
      reply_rules = {
        rules = {
          { contains = "/ext", disposition = "handled" },
          { contains = "/echo", reply = "slash-turn" },
          { contains = "normal prompt", reply = "normal-turn" },
        },
      },
    }, function(ctx)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "SlashGuard" }))

      local raw_text = "output contains </pide-system-updates> literal"
      local item = assert(thread.enqueue_system(th.id, {
        kind = "run_result",
        text = raw_text,
        source = { domain = "subagents", run_id = "r-esc" },
        evidence = { "app.lua:1" },
        partial = true,
        dedupe_key = "esc-1",
      }))

      assert(thread.send(th.id, "/ext"))
      assert(th.status == "idle" and item.delivered == false)

      assert(thread.send(th.id, "/echo"))
      assert(vim.wait(3000, function()
        return th.status == "idle" and #th.messages == 2
      end))
      assert(th.messages[1].text == "/echo" and item.delivered == false)

      assert(thread.send(th.id, "normal prompt"))
      assert(vim.wait(3000, function()
        return th.status == "idle" and #th.messages == 4
      end))

      local wire = th.messages[3].text
      assert(wire:find('^<pide%-system%-updates version="1">\npide%-system%-keys: %["esc%-1"%]\n'))
      assert(wire:find("[run_result | subagents:r-esc | id=s1 | partial=true]", 1, true))
      assert(wire:find("<\\/pide-system-updates>", 1, true))
      assert(wire:find("Evidence:\n- app.lua:1\n</pide-system-updates>\n\nnormal prompt", 1, true))
      assert(item.text == raw_text)
      assert(item.delivered == true and type(item.delivered_at) == "number")
    end)
  end
)

test("priority re-folding covers running enqueue_system, steer preemption, and withdraw", function()
  helpers.with_workspace({
    prefix = "th-sys-priority",
    reply_rules = {
      rules = {
        { contains = "slow-turn", delay_ms = 1500, reply = "slow-done" },
        { contains = "steer-2", reply = "s2-done" },
        { contains = "fu-1", reply = "fu1-done" },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "PriorityFold" }))

    assert(thread.send(th.id, "slow-turn"))
    local q_fu = assert(thread.send(th.id, "fu-1"))
    assert(q_fu.lane == "follow_up" and q_fu.item.folded_system_ids == nil)

    local sys = assert(thread.enqueue_system(th.id, {
      kind = "run_result",
      text = "arrived while running",
      source = { domain = "subagents", run_id = "r-live" },
      dedupe_key = "sys-live",
    }))
    assert(q_fu.item.text == "fu-1")
    assert(vim.deep_equal(q_fu.item.folded_system_ids, { sys.id }))
    assert(q_fu.item.wire_text:find('^<pide%-system%-updates version="1">\n'))

    local q_s1 = assert(thread.send(th.id, "steer-1", { steer = true }))
    assert(q_fu.item.folded_system_ids == nil and q_fu.item.wire_text == "fu-1")
    assert(vim.deep_equal(q_s1.item.folded_system_ids, { sys.id }))
    assert(q_s1.item.text == "steer-1")

    local q_s2 = assert(thread.send(th.id, "steer-2", { steer = true }))
    assert(q_s2.item.folded_system_ids == nil)

    assert(thread.withdraw_queue_item(th.id, "steering", q_s1.item.id))
    assert(th.composer_draft == "steer-1")
    assert(vim.deep_equal(q_s2.item.folded_system_ids, { sys.id }))
    assert(q_fu.item.folded_system_ids == nil)

    assert(vim.wait(4000, function()
      return th.status == "idle" and #th.messages == 6
    end))
    assert(th.messages[3].role == "user")
    assert(th.messages[3].text:find('^<pide%-system%-updates version="1">\n'))
    assert(th.messages[3].text:find("sys-live", 1, true))
    assert(vim.endswith(th.messages[3].text, "\n\nsteer-2"))
    assert(th.messages[5].role == "user" and th.messages[5].text == "fu-1")
    assert(sys.delivered == true and type(sys.delivered_at) == "number")
  end)
end)

test("needs_input resume and override deliver queued system items without duplication", function()
  helpers.with_workspace({
    prefix = "th-sys-needs-input",
    reply_rules = {
      rules = {
        { contains = "prep-turn", delay_ms = 500, reply = "prep-done" },
        { contains = "after-ui", reply = "after-ui-done" },
        { contains = "override-now", delay_ms = 800, reply = "override-done" },
        { contains = "queued-after", reply = "queued-after-done" },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "NeedsInputSys" }))

    assert(thread.send(th.id, "prep-turn"))
    assert(thread.send(th.id, "NEEDS_INPUT:confirm"))
    assert(thread.send(th.id, "after-ui"))
    assert(vim.wait(3000, function()
      return th.status == "needs_input" and #th.queue.follow_up == 1
    end))

    local sys_resume = assert(thread.enqueue_system(th.id, {
      kind = "background_result",
      text = "bg finished during needs_input",
      source = { domain = "background", task_id = "bg-ui" },
      dedupe_key = "sys-during-ui",
    }))
    assert(th.status == "needs_input" and th.pending_ui_request ~= nil)
    assert(sys_resume.delivered == false)

    assert(thread.extension_ui_response(th.id, { confirmed = true }))
    assert(vim.wait(4000, function()
      return th.status == "idle" and #th.messages == 6
    end))
    assert(th.messages[5].role == "user")
    assert(th.messages[5].text:find('^<pide%-system%-updates version="1">\n'))
    assert(th.messages[5].text:find("sys-during-ui", 1, true))
    assert(vim.endswith(th.messages[5].text, "\n\nafter-ui"))
    assert(sys_resume.delivered == true)

    assert(thread.send(th.id, "prep-turn"))
    assert(thread.send(th.id, "NEEDS_INPUT:confirm"))
    assert(thread.send(th.id, "queued-after"))
    local sys_ovr = assert(thread.enqueue_system(th.id, {
      kind = "run_result",
      text = "override delivery",
      source = { domain = "subagents", run_id = "r-ovr" },
      dedupe_key = "sys-override",
    }))
    assert(vim.wait(3000, function()
      return th.status == "needs_input" and #th.queue.follow_up == 1
    end))

    assert(thread.send(th.id, "override-now"))
    assert(vim.wait(4000, function()
      return th.status == "idle" and #th.queue.follow_up == 0 and sys_ovr.delivered == true
    end))

    local occurrences = 0
    for _, msg in ipairs(th.messages) do
      if msg.role == "user" and msg.text:find("sys-override", 1, true) then
        occurrences = occurrences + 1
      end
    end
    assert(occurrences == 1)
  end)
end)

test(
  "crash-window reconciliation marks committed session.jsonl keys delivered on restore",
  function()
    with_workspace("th-sys-crash-reconcile", function(ws, repo)
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local th = assert(thread.create({ ws_id = ws.id, title = "CrashReconcile" }))
      assert(thread.send(th.id, "seed session"))
      assert(vim.wait(3000, function()
        return th.status == "idle" and th.session_file ~= nil
      end))

      assert(thread.enqueue_system(th.id, {
        kind = "run_result",
        text = "committed with iso timestamp",
        source = { domain = "subagents", run_id = "r-iso" },
        dedupe_key = "k-iso",
      }))
      assert(thread.enqueue_system(th.id, {
        kind = "background_result",
        text = "committed with ms timestamp",
        source = { domain = "background", task_id = "bg-ms" },
        dedupe_key = "k-ms",
      }))
      assert(thread.enqueue_system(th.id, {
        kind = "notice",
        text = "still pending after crash",
        source = { domain = "thread", thread_id = th.id },
        dedupe_key = "k-pending",
      }))

      local lines = vim.fn.readfile(th.session_file)
      local last_id = vim.json.decode(lines[#lines]).id
      local appended = {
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
      for _, entry in ipairs(appended) do
        table.insert(lines, vim.json.encode(entry))
      end
      vim.fn.writefile(lines, th.session_file)

      ws.store:close()
      helpers.reset_all_modules()

      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      local restored = assert(thread.restore_workspace(ws2))
      assert(#restored == 1)
      local rth = restored[1]
      assert(#rth.queue.system == 3)
      assert(
        rth.queue.system[1].delivered == true and rth.queue.system[1].delivered_at == 1776429296
      )
      assert(
        rth.queue.system[2].delivered == true and rth.queue.system[2].delivered_at == 1767225600
      )
      assert(rth.queue.system[3].delivered == false and rth.queue.system[3].delivered_at == nil)

      assert(thread.send(rth.id, "after crash restore"))
      assert(vim.wait(3000, function()
        return rth.status == "idle" and rth.queue.system[3].delivered == true
      end))

      local last_user = rth.messages[#rth.messages - 1]
      assert(last_user.role == "user")
      assert(
        last_user.text:find(
          '^<pide%-system%-updates version="1">\npide%-system%-keys: %["k%-pending"%]\n'
        )
      )
      assert(not last_user.text:find("k-iso", 1, true))
      assert(not last_user.text:find("k-ms", 1, true))
    end)
  end
)

test(
  "thread.fork rejects cross-project targets and nil source project_id across workspaces",
  function()
    with_workspace("th-fork-cross-project", function(ws_a, _repo_a, run_dir)
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local repo_b = helpers.make_git_repo(run_dir, "repo-b")
      local ws_b = assert(workspace.open_default(repo_b, { silent = true }))
      assert(ws_a.project_id ~= ws_b.project_id and ws_a.id ~= ws_b.id)

      local session_dir = ws_a.root .. "/.pide/sessions"
      vim.fn.mkdir(session_dir, "p")
      local sf = session_dir .. "/xp_fork_a.jsonl"
      vim.fn.writefile({
        vim.json.encode({ type = "session", version = 3, id = "xp-fork-a", cwd = ws_a.root }),
        vim.json.encode({
          type = "message",
          id = "e1",
          parentId = vim.NIL,
          timestamp = "2026-01-01T00:00:00Z",
          message = { role = "user", content = { { type = "text", text = "root" } } },
        }),
        vim.json.encode({
          type = "message",
          id = "e2",
          parentId = "e1",
          timestamp = "2026-01-01T00:00:01Z",
          message = { role = "assistant", content = { { type = "text", text = "reply" } } },
        }),
      }, sf)

      local ta = assert(thread.create({ ws_id = ws_a.id, title = "SrcA", session_file = sf }))
      local b_sessions_before =
        vim.fn.globpath(ws_b.root .. "/.pide/sessions", "*.jsonl", false, true)

      local f_bad, f_err = thread.fork(ta.id, { target_ws_id = ws_b.id, from_entry_id = "e2" })
      assert(f_bad == nil and f_err == "Cross-project Fork is not supported")
      assert(#thread.list(ws_b.id) == 0)
      assert(
        vim.deep_equal(
          vim.fn.globpath(ws_b.root .. "/.pide/sessions", "*.jsonl", false, true),
          b_sessions_before
        )
      )

      -- Missing source project_id also rejects cross-workspace fork but allows same-workspace.
      local saved_pid = ws_a.project_id
      ws_a.project_id = nil
      ta.project_id = nil
      local f_nil, f_nil_err = thread.fork(ta.id, { target_ws_id = ws_b.id, from_entry_id = "e2" })
      assert(f_nil == nil and f_nil_err == "Cross-project Fork is not supported")

      local f_same, f_same_err =
        thread.fork(ta.id, { target_ws_id = ws_a.id, from_entry_id = "e2" })
      assert(f_same ~= nil, tostring(f_same_err))
      assert(f_same.ws_id == ws_a.id and f_same.fork_entry_id == "e2")
      ws_a.project_id = saved_pid
    end)
  end
)

test("read-only extension_ui_request notifications never set thread to needs_input", function()
  with_workspace("th-ui-notifications", function(ws)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ws.id, title = "NotifyOnly" }))

    local statuses = {}
    local notifications = {}
    local needs_input_events = 0
    local unsub = thread.on_event(function(ev)
      if ev.thread_id ~= th.id then
        return
      end
      if ev.type == "status_changed" then
        table.insert(statuses, ev.status)
      elseif ev.type == "needs_input" then
        needs_input_events = needs_input_events + 1
      elseif ev.type == "extension_ui_notification" then
        table.insert(notifications, ev.method)
      end
    end)

    assert(thread.send(th.id, "UI_NOTIFY:notify,setStatus,setWidget,setTitle,set_editor_text"))
    assert(vim.wait(3000, function()
      return th.status == "idle"
    end, 10))

    assert(needs_input_events == 0)
    assert(th.pending_ui_request == nil)
    assert(not vim.tbl_contains(statuses, "needs_input"))
    assert(
      vim.deep_equal(
        notifications,
        { "notify", "setStatus", "setWidget", "setTitle", "set_editor_text" }
      )
    )
    assert(
      th.messages[#th.messages].text
        == "notified:notify,setStatus,setWidget,setTitle,set_editor_text"
    )

    unsub()
  end)
end)

test("thread.respond_ui replies to blocking dialog requests and resumes the turn", function()
  with_workspace("th-ui-respond", function(ws)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ws.id, title = "DialogThread" }))

    local needs_input_events = 0
    local unsub = thread.on_event(function(ev)
      if ev.thread_id == th.id and ev.type == "needs_input" then
        needs_input_events = needs_input_events + 1
      end
    end)

    assert(thread.send(th.id, "NEEDS_INPUT:confirm"))
    assert(vim.wait(3000, function()
      return th.status == "needs_input"
    end, 10))
    assert(needs_input_events == 1 and th.pending_ui_request ~= nil)

    local ok_resp, resp_err = thread.respond_ui(th.id, { confirmed = true })
    assert(ok_resp == true and resp_err == nil, tostring(resp_err))
    assert(vim.wait(3000, function()
      return th.status == "idle" and #th.messages >= 2
    end, 10))
    assert(th.pending_ui_request == nil)
    assert(th.messages[#th.messages].text == "ui:confirmed:true")

    unsub()
  end)
end)

test(
  "thread.update_handoff updates handoff fields, persists, and enforces writable workspace",
  function()
    with_workspace("th-update-handoff", function(ws)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ws.id, title = "HandoffTarget" }))

      local pkg = { version = 1, execution = { plan_doc_path = ".pide/plans/" .. th.id .. ".md" } }
      local updated, err = thread.update_handoff(th.id, {
        handoff_context = "Synced context",
        handoff_package = pkg,
      })
      assert(updated == th and err == nil)
      assert(th.handoff_context == "Synced context" and th.handoff_injected == false)
      assert(th.handoff_package.execution.plan_doc_path == ".pide/plans/" .. th.id .. ".md")

      pkg.execution.plan_doc_path = "mutated-externally"
      assert(th.handoff_package.execution.plan_doc_path == ".pide/plans/" .. th.id .. ".md")

      local disk = assert(ws.store:read_json("threads.json"))
      assert(disk.threads[1].handoff_context == "Synced context")
      assert(
        disk.threads[1].handoff_package.execution.plan_doc_path == ".pide/plans/" .. th.id .. ".md"
      )

      local miss, miss_err = thread.update_handoff("missing-thread", { handoff_context = "nope" })
      assert(miss == nil and miss_err:find("unknown thread", 1, true))

      ws.store.read_only = true
      local ro_res, ro_err = thread.update_handoff(th.id, { handoff_context = "blocked" })
      ws.store.read_only = false
      assert(ro_res == nil and ro_err == "read_only")
      assert(th.handoff_context == "Synced context")
    end)
  end
)

test(
  "thread.create rejects explicit unknown ws_id without falling back to active workspace",
  function()
    with_workspace("th-unknown-ws", function(ws, repo)
      local thread = require("pide.thread")
      local bad, err = thread.create({ ws_id = "ws-does-not-exist", title = "WrongWS" })
      assert(bad == nil and type(err) == "string" and err:find("not found", 1, true))
      assert(#thread.list(ws.id) == 0)
      assert(vim.fn.filereadable(repo .. "/.pide/threads.json") == 0)
    end)
  end
)

test("unloaded threads.json blocks writes until restore_workspace succeeds", function()
  with_workspace("th-unloaded-guard", function(ws, repo)
    local pide = require("pide")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    assert(thread.index_state(ws.id) == "empty")
    local t1 = assert(thread.create({ ws_id = ws.id, title = "PersistedOne" }))
    assert(thread.index_state(ws.id) == "loaded")
    local saved_raw = helpers.read_file(repo .. "/.pide/threads.json")
    assert(saved_raw and saved_raw:find("PersistedOne", 1, true))

    -- Without pide.setup(), workspace open leaves threads unloaded and write-protected.
    pide.reset_all()
    local ws2 = assert(workspace.open_default(repo, { silent = true }))
    assert(thread.index_state(ws2.id) == "unloaded")
    local blocked, block_err = thread.create({ ws_id = ws2.id, title = "ClobberAttempt" })
    assert(blocked == nil and type(block_err) == "string" and block_err:find("unloaded", 1, true))
    assert(#thread.list(ws2.id) == 0)
    assert(helpers.read_file(repo .. "/.pide/threads.json") == saved_raw)

    local restored, rest_err = thread.restore_workspace(ws2)
    assert(rest_err == nil and #restored == 1 and restored[1].id == t1.id)
    assert(thread.index_state(ws2.id) == "loaded")
    local t2 = assert(thread.create({ ws_id = ws2.id, title = "PersistedTwo" }))
    assert(#thread.list(ws2.id) == 2 and t2.title == "PersistedTwo")
  end)
end)

test("corrupt threads.json blocks writes and preserves disk payload", function()
  with_workspace("th-corrupt-guard", function(_, repo, _, _, ctx)
    local pide = require("pide")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    for _, bad_payload in ipairs({
      "{not-json",
      vim.json.encode({ version = 99, threads = {} }),
      vim.json.encode({ threads = { { id = "dup" }, { id = "dup" } } }),
    }) do
      pide.reset_all()
      pide.setup({ agent = { command = ctx.cmd } })
      vim.fn.mkdir(repo .. "/.pide", "p")
      vim.fn.writefile({ bad_payload }, repo .. "/.pide/threads.json")
      local corrupt_raw = helpers.read_file(repo .. "/.pide/threads.json")
      local ws_bad = assert(workspace.open_default(repo, { silent = true }))
      local bad_res, bad_err = thread.restore_workspace(ws_bad)
      assert(#bad_res == 0 and type(bad_err) == "string")
      assert(thread.index_state(ws_bad.id) == "corrupt")

      local c_th, c_err = thread.create({ ws_id = ws_bad.id, title = "BlockedByCorrupt" })
      assert(c_th == nil and type(c_err) == "string")
      assert(helpers.read_file(repo .. "/.pide/threads.json") == corrupt_raw)
    end
  end)
end)

test("reset_all flushes pending debounced thread draft and preserves threads.json", function()
  with_workspace("th-reset-flush", function(ws, repo)
    local pide = require("pide")
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "DraftSurvivor" }))
    assert(thread.update_draft(th.id, "pending draft before reset"))

    pide.reset_all()
    pide.reset_all()
    vim.wait(100)

    local after_reset = assert(vim.json.decode(helpers.read_file(repo .. "/.pide/threads.json")))
    assert(#after_reset.threads == 1 and after_reset.threads[1].id == th.id)
    assert(after_reset.threads[1].composer_draft == "pending draft before reset")
  end)
end)

test("async debounced thread save failure notifies owning workspace and preserves disk", function()
  with_workspace("th-async-fail", function(ws, repo)
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "AsyncGuard" }))
    local disk_before = helpers.read_file(repo .. "/.pide/threads.json")

    local orig_write = ws.store.write_json
    ws.store.write_json = function()
      return false, "simulated async disk full"
    end
    local warnings = {}
    local orig_notify = vim.notify
    vim.notify = function(msg, level)
      table.insert(warnings, { msg = msg, level = level })
    end
    local failed_events = {}
    local unsub = thread.on_event(function(ev)
      if ev.type == "persist_failed" then
        table.insert(failed_events, ev)
      end
    end)

    assert(thread.update_draft(th.id, "unsaved in-memory draft"))
    assert(vim.wait(1000, function()
      return #failed_events >= 1
    end))
    unsub()
    vim.notify = orig_notify
    ws.store.write_json = orig_write

    assert(th.composer_draft == "unsaved in-memory draft")
    assert(helpers.read_file(repo .. "/.pide/threads.json") == disk_before)
    assert(failed_events[1].ws_id == ws.id)
    assert(#warnings >= 1 and warnings[1].msg:find(ws.id, 1, true))
  end)
end)

test("update_draft restores composer_draft when synchronous debounced save fails", function()
  with_workspace("th-draft-sync-fail", function(ws)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ws.id, title = "DraftRollback" }))
    assert(thread.update_draft(th.id, "initial draft"))
    ws.store:flush()

    local orig_debounced = ws.store.write_json_debounced
    ws.store.write_json_debounced = function()
      return false, "simulated sync debounced error"
    end
    local ok, err = thread.update_draft(th.id, "rejected draft")
    ws.store.write_json_debounced = orig_debounced

    assert(ok == false and err == "simulated sync debounced error")
    assert(th.composer_draft == "initial draft")
  end)
end)

test("withdraw preserves queue and stops replay when clear_queue is rejected", function()
  helpers.with_workspace({
    prefix = "th-clear-reject",
    trace_log = true,
    reply_rules = {
      rules = {
        { contains = "active-turn", delay_ms = 1200, reply = "active-done" },
        { contains = "queued-a", reply = "done-a" },
        { contains = "queued-b", reply = "done-b" },
      },
      command_faults = {
        clear_queue = {
          { action = "reject", error = "queue locked" },
        },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local img_a = ctx.repo .. "/a.png"
    local img_keep = ctx.repo .. "/keep.png"
    write_binary(img_a, SAMPLE_PNG)
    write_binary(img_keep, SAMPLE_PNG)

    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ClearReject" }))
    local rolled_dispatches = {}
    thread.on_comment_rollback(function(_, dispatches)
      for _, d in ipairs(dispatches) do
        table.insert(rolled_dispatches, d)
      end
    end)

    th.composer_draft = "keep-draft"
    th.composer_refs = { "ref:keep" }
    assert(thread.attach_image(th.id, img_keep))

    assert(thread.send(th.id, "active-turn"))
    local q_a = assert(thread.send(th.id, {
      text = "queued-a",
      refs = { "ref:a" },
      attachments = { img_a },
      comment_ids = { "C-A" },
      comment_dispatches = { { id = "C-A", is_follow_up = false, text = "a" } },
    }))
    local q_b = assert(thread.send(th.id, { text = "queued-b" }))

    local w_res, w_err = thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id)
    assert(w_res == nil and type(w_err) == "string")
    assert(w_err:find("rejected", 1, true) and w_err:find("queue locked", 1, true))

    assert(#th.queue.follow_up == 2)
    assert(th.queue.follow_up[1].id == q_a.item.id and th.queue.follow_up[2].id == q_b.item.id)
    assert(th.queue.follow_up[1].text == "queued-a" and th.queue.follow_up[2].text == "queued-b")
    assert(
      #th.queue.follow_up[1].attachments == 1
        and th.queue.follow_up[1].attachments[1].name == "a.png"
    )
    assert(vim.deep_equal(th.queue.follow_up[1].comment_ids, { "C-A" }))
    assert(th.composer_draft == "keep-draft")
    assert(vim.deep_equal(th.composer_refs, { "ref:keep" }))
    assert(#th.draft_attachments == 1 and th.draft_attachments[1].name == "keep.png")
    assert(#rolled_dispatches == 0)

    assert(vim.wait(4000, function()
      return th.status == "idle" and #th.messages == 6
    end))

    local done_a, done_b = 0, 0
    for _, msg in ipairs(th.messages) do
      if msg.role == "assistant" and msg.text == "done-a" then
        done_a = done_a + 1
      elseif msg.role == "assistant" and msg.text == "done-b" then
        done_b = done_b + 1
      end
    end
    assert(done_a == 1 and done_b == 1)

    local trace = helpers.read_jsonl(ctx.trace_log)
    local clear_cmds, follow_up_a, follow_up_b = 0, 0, 0
    for _, rec in ipairs(trace) do
      if rec.kind == "command" and rec.type == "clear_queue" then
        clear_cmds = clear_cmds + 1
      elseif rec.kind == "command" and rec.type == "follow_up" and rec.message == "queued-a" then
        follow_up_a = follow_up_a + 1
      elseif rec.kind == "command" and rec.type == "follow_up" and rec.message == "queued-b" then
        follow_up_b = follow_up_b + 1
      end
    end
    assert(clear_cmds == 1 and follow_up_a == 1 and follow_up_b == 1)
  end)
end)

test("withdraw preserves queue without retry when clear_queue drops response", function()
  helpers.with_workspace({
    prefix = "th-clear-drop",
    trace_log = true,
    reply_rules = {
      rules = {
        { contains = "active-turn", delay_ms = 2000, reply = "active-done" },
        { contains = "queued-a", reply = "done-a" },
        { contains = "queued-b", reply = "done-b" },
      },
      command_faults = {
        clear_queue = {
          { action = "drop_response" },
        },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local img_a = ctx.repo .. "/a.png"
    local img_keep = ctx.repo .. "/keep.png"
    write_binary(img_a, SAMPLE_PNG)
    write_binary(img_keep, SAMPLE_PNG)

    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ClearDrop" }))
    local rolled_dispatches = {}
    thread.on_comment_rollback(function(_, dispatches)
      for _, d in ipairs(dispatches) do
        table.insert(rolled_dispatches, d)
      end
    end)

    th.composer_draft = "keep-draft"
    th.composer_refs = { "ref:keep" }
    assert(thread.attach_image(th.id, img_keep))

    assert(thread.send(th.id, "active-turn"))
    local q_a = assert(thread.send(th.id, {
      text = "queued-a",
      refs = { "ref:a" },
      attachments = { img_a },
      comment_ids = { "C-Drop" },
      comment_dispatches = { { id = "C-Drop", is_follow_up = false, text = "drop" } },
    }))
    local q_b = assert(thread.send(th.id, { text = "queued-b" }))

    local w_res, w_err = thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id)
    assert(w_res == nil and type(w_err) == "string")
    assert(w_err:find("unknown", 1, true) and w_err:find("rpc timeout", 1, true))

    assert(#th.queue.follow_up == 2)
    assert(th.queue.follow_up[1].id == q_a.item.id and th.queue.follow_up[2].id == q_b.item.id)
    assert(th.queue.follow_up[1].text == "queued-a" and th.queue.follow_up[2].text == "queued-b")
    assert(
      #th.queue.follow_up[1].attachments == 1
        and th.queue.follow_up[1].attachments[1].name == "a.png"
    )
    assert(vim.deep_equal(th.queue.follow_up[1].comment_ids, { "C-Drop" }))
    assert(th.composer_draft == "keep-draft")
    assert(vim.deep_equal(th.composer_refs, { "ref:keep" }))
    assert(#th.draft_attachments == 1 and th.draft_attachments[1].name == "keep.png")
    assert(#rolled_dispatches == 0)

    assert(vim.wait(4000, function()
      return th.status == "idle" and #th.messages == 2
    end))

    local done_a, done_b = 0, 0
    for _, msg in ipairs(th.messages) do
      if msg.role == "assistant" and msg.text == "done-a" then
        done_a = done_a + 1
      elseif msg.role == "assistant" and msg.text == "done-b" then
        done_b = done_b + 1
      end
    end
    assert(done_a == 0 and done_b == 0)

    local trace = helpers.read_jsonl(ctx.trace_log)
    local clear_cmds, dropped, follow_up_a, follow_up_b = 0, 0, 0, 0
    for _, rec in ipairs(trace) do
      if rec.kind == "command" and rec.type == "clear_queue" then
        clear_cmds = clear_cmds + 1
      elseif rec.kind == "response_dropped" and rec.command == "clear_queue" then
        dropped = dropped + 1
      elseif rec.kind == "command" and rec.type == "follow_up" and rec.message == "queued-a" then
        follow_up_a = follow_up_a + 1
      elseif rec.kind == "command" and rec.type == "follow_up" and rec.message == "queued-b" then
        follow_up_b = follow_up_b + 1
      end
    end
    assert(clear_cmds == 1 and dropped == 1 and follow_up_a == 1 and follow_up_b == 1)
  end)
end)

test("stop aborts active turn without rolling back queue when clear_queue fails", function()
  helpers.with_workspace({
    prefix = "th-stop-clear-fail",
    trace_log = true,
    reply_rules = {
      command_faults = {
        clear_queue = {
          { action = "reject", error = "queue busy" },
          { action = "reject", error = "still busy" },
          { action = "drop_response" },
        },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "StopClearFail" }))

    local notes = {}
    vim.notify = function(msg, level)
      table.insert(notes, { msg = tostring(msg), level = level })
    end
    local rolled_dispatches = {}
    thread.on_comment_rollback(function(_, dispatches)
      for _, d in ipairs(dispatches) do
        table.insert(rolled_dispatches, d)
      end
    end)

    th.composer_draft = "keep"
    assert(thread.send(th.id, "HOLD:stop-1"))
    assert(thread.send(th.id, {
      text = "queued-a",
      comment_ids = { "C-S1" },
      comment_dispatches = { { id = "C-S1", is_follow_up = false, text = "s1" } },
    }))
    assert(thread.send(th.id, { text = "queued-b" }))

    local s1 = assert(thread.stop(th.id))
    assert(th.status == "idle" and s1.count == 0)
    assert(s1.queue_clear_failed == true and s1.queue_clear_status == "rejected")
    assert(s1.queue_clear_error:find("queue busy", 1, true))
    assert(#th.queue.follow_up == 2 and th.composer_draft == "keep" and #rolled_dispatches == 0)
    assert(#notes >= 1 and notes[#notes].level == vim.log.levels.WARN)

    local w_idle, w_idle_err =
      thread.withdraw_queue_item(th.id, "follow_up", th.queue.follow_up[1].id)
    assert(w_idle == nil and tostring(w_idle_err):find("still busy", 1, true))
    assert(#th.queue.follow_up == 2 and th.composer_draft == "keep" and #rolled_dispatches == 0)

    assert(thread.send(th.id, "HOLD:stop-2"))
    local s2 = assert(thread.stop(th.id))
    assert(th.status == "idle" and s2.count == 0)
    assert(s2.queue_clear_failed == true and s2.queue_clear_status == "unknown")
    assert(s2.queue_clear_error:find("rpc timeout", 1, true))
    assert(#th.queue.follow_up == 2 and th.composer_draft == "keep" and #rolled_dispatches == 0)

    local trace = helpers.read_jsonl(ctx.trace_log)
    local aborts = 0
    for _, rec in ipairs(trace) do
      if rec.kind == "command" and rec.type == "abort" then
        aborts = aborts + 1
      end
    end
    assert(aborts == 2)
  end)
end)

test("compact refuses to proceed when clear_queue fails", function()
  helpers.with_workspace({
    prefix = "th-compact-clear-fail",
    trace_log = true,
    reply_rules = {
      command_faults = {
        clear_queue = {
          { action = "reject", error = "busy-cmp" },
          { action = "drop_response" },
        },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "CompactFail" }))

    th.composer_draft = "keep"
    assert(thread.send(th.id, "HOLD:compact-guard"))
    assert(thread.send(th.id, { text = "queued-a" }))
    assert(thread.send(th.id, { text = "queued-b" }))

    local c1, c1_err = thread.compact(th.id)
    assert(c1 == nil and c1_err:find("rejected", 1, true) and c1_err:find("busy-cmp", 1, true))
    assert(th.status == "running" and #th.queue.follow_up == 2 and th.composer_draft == "keep")

    local c2, c2_err = thread.compact(th.id)
    assert(c2 == nil and c2_err:find("unknown", 1, true) and c2_err:find("rpc timeout", 1, true))
    assert(th.status == "running" and #th.queue.follow_up == 2 and th.composer_draft == "keep")

    assert(thread.abort(th.id))

    local trace = helpers.read_jsonl(ctx.trace_log)
    local compacts = 0
    for _, rec in ipairs(trace) do
      if rec.kind == "command" and rec.type == "compact" then
        compacts = compacts + 1
      end
    end
    assert(compacts == 0)
  end)
end)

test("interrupt refuses to proceed when clear_queue fails", function()
  helpers.with_workspace({
    prefix = "th-interrupt-clear-fail",
    trace_log = true,
    reply_rules = {
      command_faults = {
        clear_queue = {
          { action = "reject", error = "busy-int" },
          { action = "drop_response" },
        },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "InterruptFail" }))

    th.composer_draft = "keep"
    assert(thread.send(th.id, "HOLD:interrupt-1"))
    assert(thread.send(th.id, { text = "queued-a" }))
    assert(thread.send(th.id, { text = "queued-b" }))

    local i1, i1_err = thread.interrupt(th.id, "urgent-1")
    assert(i1 == nil and i1_err:find("rejected", 1, true) and i1_err:find("busy-int", 1, true))
    assert(th.status == "running" and #th.queue.follow_up == 2 and th.composer_draft == "keep")

    local i2, i2_err = thread.interrupt(th.id, "urgent-2")
    assert(i2 == nil and i2_err:find("unknown", 1, true) and i2_err:find("rpc timeout", 1, true))
    assert(th.status == "running" and #th.queue.follow_up == 2 and th.composer_draft == "keep")

    local trace = helpers.read_jsonl(ctx.trace_log)
    local urgent_prompts, aborts = 0, 0
    for _, rec in ipairs(trace) do
      if
        rec.kind == "command"
        and rec.type == "prompt"
        and (rec.message == "urgent-1" or rec.message == "urgent-2")
      then
        urgent_prompts = urgent_prompts + 1
      elseif rec.kind == "command" and rec.type == "abort" then
        aborts = aborts + 1
      end
    end
    assert(urgent_prompts == 0 and aborts == 0)
    assert(thread.abort(th.id))
  end)
end)

test("needs_input resume and override refuse duplicate replay when clear_queue fails", function()
  helpers.with_workspace({
    prefix = "th-needs-input-clear-fail",
    trace_log = true,
    reply_rules = {
      rules = {
        { contains = "prep-turn", delay_ms = 1200, reply = "prep-done" },
        { contains = "after-ui", reply = "after-ui-done" },
      },
      command_faults = {
        clear_queue = {
          { action = "reject", error = "resume-blocked" },
          { action = "drop_response" },
          { action = "reject", error = "override-blocked" },
          { action = "drop_response" },
        },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "NeedsInputClearFail" }))

    assert(thread.send(th.id, "prep-turn"))
    assert(thread.send(th.id, "NEEDS_INPUT:confirm"))
    assert(thread.send(th.id, "after-ui"))
    assert(vim.wait(3000, function()
      return th.status == "needs_input" and #th.queue.follow_up == 1
    end))

    assert(thread.enqueue_system(th.id, {
      kind = "background_result",
      text = "bg finished",
      source = { domain = "background", task_id = "bg-fail" },
      dedupe_key = "sys-ui-fail",
    }))

    local ok_res, res_err = thread.extension_ui_response(th.id, { confirmed = true })
    assert(ok_res == false and res_err:find("rejected", 1, true))
    assert(th.status == "needs_input" and th.pending_ui_request ~= nil)
    assert(#th.queue.follow_up == 1 and th.queue.follow_up[1].text == "after-ui")

    local ok_res2, res_err2 = thread.extension_ui_response(th.id, { confirmed = true })
    assert(
      ok_res2 == false
        and res_err2:find("unknown", 1, true)
        and res_err2:find("rpc timeout", 1, true)
    )
    assert(th.status == "needs_input" and th.pending_ui_request ~= nil)
    assert(#th.queue.follow_up == 1 and th.queue.follow_up[1].text == "after-ui")

    local ovr_res, ovr_err = thread.send(th.id, "override-prompt")
    assert(ovr_res == nil and ovr_err:find("rejected", 1, true))
    assert(th.status == "needs_input" and th.pending_ui_request ~= nil)
    assert(#th.queue.follow_up == 1 and th.queue.follow_up[1].text == "after-ui")

    local ovr_res2, ovr_err2 = thread.send(th.id, "override-prompt")
    assert(
      ovr_res2 == nil
        and ovr_err2:find("unknown", 1, true)
        and ovr_err2:find("rpc timeout", 1, true)
    )
    assert(th.status == "needs_input" and th.pending_ui_request ~= nil)
    assert(#th.queue.follow_up == 1 and th.queue.follow_up[1].text == "after-ui")

    assert(thread.abort(th.id))

    local trace = helpers.read_jsonl(ctx.trace_log)
    local follow_up_after, override_prompts, ui_responses = 0, 0, 0
    for _, rec in ipairs(trace) do
      if rec.kind == "command" and rec.type == "follow_up" and rec.message == "after-ui" then
        follow_up_after = follow_up_after + 1
      elseif
        rec.kind == "command"
        and rec.type == "prompt"
        and rec.message == "override-prompt"
      then
        override_prompts = override_prompts + 1
      elseif rec.kind == "command" and rec.type == "extension_ui_response" then
        ui_responses = ui_responses + 1
      end
    end
    assert(follow_up_after == 1 and override_prompts == 0 and ui_responses == 0)
  end)
end)

test("extension_ui_response does not revive stale needs_input on failing clear_queue", function()
  helpers.with_workspace({
    prefix = "th-needs-input-stale-race",
    trace_log = true,
    reply_rules = {
      rules = {
        { contains = "prep-turn", delay_ms = 1200, reply = "prep-done" },
        { contains = "after-ui", reply = "after-ui-done" },
      },
      command_faults = {
        clear_queue = {
          {
            action = "reject",
            error = "resume-race",
            delay_ms = 20,
            before_events = {
              {
                type = "message_update",
                assistantMessageEvent = { type = "text_delta", delta = "resumed" },
              },
            },
          },
          { action = "accept" },
          {
            action = "reject",
            error = "finish-race",
            delay_ms = 20,
            before_events = {
              { type = "agent_end" },
            },
          },
        },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "NeedsInputStaleRace" }))

    assert(thread.send(th.id, "prep-turn"))
    assert(thread.send(th.id, "NEEDS_INPUT:confirm"))
    assert(thread.send(th.id, "after-ui"))
    assert(vim.wait(3000, function()
      return th.status == "needs_input" and #th.queue.follow_up == 1
    end))
    assert(thread.enqueue_system(th.id, {
      kind = "background_result",
      text = "bg race 1",
      source = { domain = "background", task_id = "bg-race-1" },
      dedupe_key = "sys-race-1",
    }))

    local ok1, err1 = thread.extension_ui_response(th.id, { confirmed = true })
    assert(ok1 == false and err1:find("rejected", 1, true) and err1:find("resume-race", 1, true))
    assert(th.status == "running" and th.pending_ui_request == nil)

    assert(thread.stop(th.id))

    assert(thread.send(th.id, "prep-turn"))
    assert(thread.send(th.id, "NEEDS_INPUT:confirm"))
    assert(thread.send(th.id, "after-ui"))
    assert(vim.wait(3000, function()
      return th.status == "needs_input" and #th.queue.follow_up == 1
    end))
    assert(thread.enqueue_system(th.id, {
      kind = "background_result",
      text = "bg race 2",
      source = { domain = "background", task_id = "bg-race-2" },
      dedupe_key = "sys-race-2",
    }))

    local ok2, err2 = thread.extension_ui_response(th.id, { confirmed = true })
    assert(ok2 == false and err2:find("rejected", 1, true) and err2:find("finish-race", 1, true))
    assert(th.pending_ui_request == nil)
    assert(vim.wait(3000, function()
      return th.status == "idle"
    end))
    assert(th.pending_ui_request == nil)

    local trace = helpers.read_jsonl(ctx.trace_log)
    local clear_queues, ui_responses = 0, 0
    for _, rec in ipairs(trace) do
      if rec.kind == "command" and rec.type == "clear_queue" then
        clear_queues = clear_queues + 1
      elseif rec.kind == "command" and rec.type == "extension_ui_response" then
        ui_responses = ui_responses + 1
      end
    end
    assert(clear_queues == 3 and ui_responses == 0)
  end)
end)

test(
  "VimLeavePre on normal :qa flushes pending debounced thread draft and releases lock",
  function()
    with_workspace("th-qa-flush", function(_, repo, _, _, ctx)
      local pide = require("pide")
      pide.reset_all()

      helpers.run_child_nvim(string.format(
        [[
      local pide = require("pide")
      local workspace = require("pide.workspace")
      local thread = require("pide.thread")
      pide.setup({ agent = { command = %s } })
      local w = assert(workspace.open_default(%q, { silent = true }))
      local th = assert(thread.create({ ws_id = w.id, title = "ExitDraft" }))
      assert(thread.update_draft(th.id, "saved on qa exit"))
      vim.cmd.qall()
      ]],
        vim.inspect(ctx.cmd),
        repo
      ))

      assert(vim.fn.filereadable(repo .. "/.pide/lock") == 0, "lock must be released on :qa")
      local disk = assert(vim.json.decode(helpers.read_file(repo .. "/.pide/threads.json")))
      assert(#disk.threads == 1 and disk.threads[1].title == "ExitDraft")
      assert(disk.threads[1].composer_draft == "saved on qa exit")
    end)
  end
)

test(
  "withdraw reports unknown without replay when client disconnects during clear_queue",
  function()
    helpers.with_workspace({
      prefix = "th-clear-disconnect",
      trace_log = true,
      reply_rules = {
        command_faults = {
          clear_queue = {
            { action = "drop_response" },
          },
        },
      },
    }, function(ctx)
      local agent = require("pide.transport_pi")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ClearDisconnect" }))
      th.composer_draft = "keep"
      assert(thread.send(th.id, "HOLD:disconnect"))
      local q_a = assert(thread.send(th.id, { text = "queued-a" }))
      assert(thread.send(th.id, { text = "queued-b" }))

      vim.defer_fn(function()
        agent.stop_all({ grace_ms = 20, term_ms = 50 })
      end, 80)

      local w_res, w_err = thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id)
      assert(w_res == nil and type(w_err) == "string")
      assert(w_err:find("unknown", 1, true) and w_err:find("client stopped", 1, true))
      assert(#th.queue.follow_up == 2)
      assert(th.queue.follow_up[1].text == "queued-a" and th.queue.follow_up[2].text == "queued-b")
      assert(th.composer_draft == "keep")

      local trace = helpers.read_jsonl(ctx.trace_log)
      local follow_up_a, follow_up_b = 0, 0
      for _, rec in ipairs(trace) do
        if rec.kind == "command" and rec.type == "follow_up" and rec.message == "queued-a" then
          follow_up_a = follow_up_a + 1
        elseif rec.kind == "command" and rec.type == "follow_up" and rec.message == "queued-b" then
          follow_up_b = follow_up_b + 1
        end
      end
      assert(follow_up_a == 1 and follow_up_b == 1)
    end)
  end
)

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
      mid_events = {
        { type = "auto_retry_end", success = true, attempt = 1 },
      },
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
    {
      reply = "continued after compaction",
      will_retry = false,
    },
  },
}

test("thread settles once across auto-retry recovery and exhaustion", function()
  helpers.with_workspace({
    prefix = "th-settle-retry",
    reply_rules = {
      emit_agent_settled = true,
      rules = { RETRY_OK_RULE, RETRY_FAIL_RULE },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "RetrySettle" }))

    local settled_count = 0
    local error_events = {}
    local unsub = thread.on_event(function(ev)
      if ev.thread_id ~= th.id then
        return
      end
      if ev.type == "agent_settled" then
        settled_count = settled_count + 1
      elseif ev.type == "error" then
        table.insert(error_events, ev.error)
      end
    end)

    assert(thread.send(th.id, "retry-ok"))
    helpers.wait_for(function()
      return th.status == "idle" and settled_count == 1
    end, 4000, "retry-ok should settle once as idle")
    assert(#error_events == 0)
    assert(th.messages[#th.messages].text == "recovered after retry")

    settled_count = 0
    error_events = {}
    assert(thread.send(th.id, "retry-fail"))
    helpers.wait_for(function()
      return th.status == "failed" and settled_count == 1
    end, 4000, "retry-fail should settle once as failed")
    assert(#error_events == 1 and error_events[1] == "retries exhausted")
    unsub()
  end)
end)

test("thread settles once across overflow compaction recovery", function()
  helpers.with_workspace({
    prefix = "th-settle-compact",
    reply_rules = {
      emit_agent_settled = true,
      rules = { COMPACT_CONTINUE_RULE },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "CompactSettle" }))

    local settled_count = 0
    local error_events = {}
    local unsub = thread.on_event(function(ev)
      if ev.thread_id ~= th.id then
        return
      end
      if ev.type == "agent_settled" then
        settled_count = settled_count + 1
      elseif ev.type == "error" then
        table.insert(error_events, ev.error)
      end
    end)

    assert(thread.send(th.id, "compact-continue"))
    helpers.wait_for(function()
      return th.status == "idle" and settled_count == 1
    end, 4000, "compact-continue should settle once as idle")
    assert(#error_events == 0)
    assert(th.messages[#th.messages].text == "continued after compaction")
    unsub()
  end)
end)

test("thread settles handled disposition, explicit stop, and process exit cleanly", function()
  helpers.with_workspace({
    prefix = "th-settle-terminal",
    reply_rules = {
      emit_agent_settled = true,
      rules = {
        { contains = "/handled-cmd", disposition = "handled" },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local agent = require("pide.transport_pi")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "TerminalSettle" }))

    local settled_count = 0
    local status_history = {}
    local unsub = thread.on_event(function(ev)
      if ev.thread_id ~= th.id then
        return
      end
      if ev.type == "agent_settled" then
        settled_count = settled_count + 1
      elseif ev.type == "status_changed" then
        table.insert(status_history, ev.status)
      end
    end)

    local msgs_before = #th.messages
    local h_res = assert(thread.send(th.id, "/handled-cmd"))
    assert(h_res.disposition == "handled" and h_res.accepted == true)
    assert(th.status == "idle" and #th.messages == msgs_before and settled_count == 0)

    assert(thread.send(th.id, "HOLD:stop-settle"))
    assert(thread.stop(th.id))
    assert(th.status == "idle")

    status_history = {}
    assert(thread.send(th.id, "HOLD:exit-settle"))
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
    assert(terminal_transitions == 1)
    unsub()
  end)
end)

test(
  "run_ephemeral preserves output across retry and compaction and surfaces finalError",
  function()
    helpers.with_workspace({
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
      assert(eph_retry.ok == true and eph_retry.text == "recovered after retry")

      local eph_compact = thread.run_ephemeral({
        prompt = "compact-continue",
        cwd = ctx.repo,
        command = ctx.cmd,
        timeout_ms = 4000,
      })
      assert(eph_compact.ok == true and eph_compact.text == "continued after compaction")

      local eph_fail = thread.run_ephemeral({
        prompt = "retry-fail",
        cwd = ctx.repo,
        command = ctx.cmd,
        timeout_ms = 4000,
      })
      assert(eph_fail.ok == false and eph_fail.error == "retries exhausted")
    end)
  end
)

test(
  "user queue IDs stay collision-free across two restarts alternating steer and follow-up",
  function()
    helpers.with_workspace({ prefix = "th-queue-restarts" }, function(ctx)
      local pide = require("pide")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local function restart()
        local cur = workspace.current()
        if cur and cur.store then
          cur.store:close()
        end
        helpers.reset_all_modules()
        pide.setup({ agent = { command = ctx.cmd } })
        local ws_next = assert(workspace.open_default(ctx.repo, { silent = true }))
        local restored = assert(thread.restore_workspace(ws_next))
        assert(#restored == 1)
        return ws_next, restored[1]
      end

      -- Session 1: enqueue steer (q1), follow_up (q2), and system (s1).
      local th1 = assert(thread.create({ ws_id = ctx.ws.id, title = "AltRestarts" }))
      assert(thread.send(th1.id, "HOLD:r0"))
      local q1 =
        assert(thread.send(th1.id, { text = "s1-steer", refs = { "r1" } }, { steer = true }))
      local q2 = assert(thread.send(th1.id, { text = "s1-follow", refs = { "r2" } }))
      local sys1 = assert(thread.enqueue_system(th1.id, {
        kind = "notice",
        text = "sys-1",
        source = { domain = "thread", thread_id = th1.id },
        dedupe_key = "sys-restart-1",
      }))
      assert(q1.item.id == "q1" and q2.item.id == "q2" and sys1.id == "s1")

      -- Restart 1: q1/q2 become historical and cannot be withdrawn; new follow_up/steer get q3/q4.
      local _, th2 = restart()
      assert(#th2.queue.steering == 0 and #th2.queue.follow_up == 0)
      assert(
        #th2.historical_queue == 2
          and th2.historical_queue[1].id == "q1"
          and th2.historical_queue[1].historical == true
          and th2.historical_queue[2].id == "q2"
          and th2.historical_queue[2].historical == true
      )

      local raw_after_r1 = helpers.read_file(ctx.repo .. "/.pide/threads.json")
      local hw1, he1 = thread.withdraw_queue_item(th2.id, "steering", "q1")
      local hw2, he2 = thread.withdraw_queue_item(th2.id, "follow_up", "q2")
      assert(hw1 == nil and type(he1) == "string")
      assert(hw2 == nil and type(he2) == "string")
      assert(helpers.read_file(ctx.repo .. "/.pide/threads.json") == raw_after_r1)

      assert(thread.send(th2.id, "HOLD:r1"))
      local q3 = assert(thread.send(th2.id, { text = "s2-follow", refs = { "r3" } }))
      local q4 =
        assert(thread.send(th2.id, { text = "s2-steer", refs = { "r4" } }, { steer = true }))
      local sys2 = assert(thread.enqueue_system(th2.id, {
        kind = "notice",
        text = "sys-2",
        source = { domain = "thread", thread_id = th2.id },
        dedupe_key = "sys-restart-2",
      }))
      assert(q3.item.id == "q3" and q4.item.id == "q4" and sys2.id == "s2")

      local w3 = assert(thread.withdraw_queue_item(th2.id, "follow_up", q3.item.id))
      assert(w3.count == 1)
      assert(#th2.queue.follow_up == 0)
      assert(#th2.queue.steering == 1 and th2.queue.steering[1].id == "q4")
      assert(
        #th2.historical_queue == 2
          and th2.historical_queue[2].id == "q2"
          and th2.historical_queue[2].text == "s1-follow"
          and th2.historical_queue[2].refs[1] == "r2"
      )
      assert(th2.composer_draft:find("s2-follow", 1, true) ~= nil)
      assert(#th2.queue.system == 2)

      -- Restart 2: q1, q2, q4 are all historical; new steer/follow_up get q5/q6.
      local _, th3 = restart()
      assert(#th3.queue.steering == 0 and #th3.queue.follow_up == 0)
      assert(
        #th3.historical_queue == 3
          and th3.historical_queue[1].id == "q1"
          and th3.historical_queue[1].historical
          and th3.historical_queue[2].id == "q2"
          and th3.historical_queue[2].historical
          and th3.historical_queue[3].id == "q4"
          and th3.historical_queue[3].historical
      )

      assert(thread.send(th3.id, "HOLD:r2"))
      local q5 =
        assert(thread.send(th3.id, { text = "s3-steer", refs = { "r5" } }, { steer = true }))
      local q6 = assert(thread.send(th3.id, { text = "s3-follow", refs = { "r6" } }))
      assert(q5.item.id == "q5" and q6.item.id == "q6")

      local w5 = assert(thread.withdraw_queue_item(th3.id, "steering", q5.item.id))
      assert(w5.count == 1)
      assert(#th3.queue.steering == 0)
      assert(#th3.queue.follow_up == 1 and th3.queue.follow_up[1].id == "q6")
      assert(
        #th3.historical_queue == 3
          and th3.historical_queue[1].text == "s1-steer"
          and th3.historical_queue[3].text == "s2-steer"
      )
      assert(thread.stop(th3.id))
    end)
  end
)

test("thread disposition=queued settles via agent_settled and returns queued status", function()
  helpers.with_workspace({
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

    local res = assert(thread.send(th.id, "queued-settle"))
    assert(res.accepted == true and res.disposition == "queued")
    assert(res.queued == true and res.immediate == false and res.status == "queued")

    helpers.wait_for(function()
      return th.status == "idle" and settled_count == 1
    end, 4000, "queued disposition should defer until agent_settled and settle once")
    assert(th.messages[#th.messages].text == "recovered after retry")
    unsub()
  end)
end)

test("idle thread UI request resumes to idle after prior prompt completion", function()
  helpers.with_workspace({
    prefix = "th-idle-ui-resume",
    reply_rules = {
      emit_agent_settled = true,
      rules = {
        {
          contains = "idle-ui-after",
          reply = "first turn done",
          after_settled_events = {
            {
              delay_ms = 800,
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

    assert(thread.send(th.id, "idle-ui-after"))
    helpers.wait_for(function()
      local head = thread.pending_ui_request(th.id)
      return saw_idle
        and #th.messages >= 2
        and th.status == "needs_input"
        and head ~= nil
        and head.id == "idle-req-1"
    end, 5000, "first turn should settle to idle then receive idle UI request")

    local req = assert(thread.pending_ui_request(th.id))
    assert(thread.respond_ui(th.id, { confirmed = true }, req.request_key))
    assert(th.status == "idle", "answering idle UI request must return to idle, not running")
    assert(thread.pending_ui_request(th.id) == nil)
    unsub()
  end)
end)

test("concurrent UI requests survive >5s prompt wait with request_key routing", function()
  helpers.with_workspace({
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

    local send_res = assert(thread.send(th.id, "dual-long-wait"))
    assert(send_res.submitted == true and send_res.accepted == false)
    helpers.wait_for(function()
      return #needs_events == 2 and th.status == "needs_input"
    end, 3000, "expected both concurrent UI requests A and B")

    local req_a = thread.pending_ui_request(th.id)
    assert(req_a ~= nil and req_a.id == "ui-a" and th.pending_ui_request == req_a)
    assert(type(req_a.request_key) == "string" and req_a.request_key == needs_events[1].request_key)
    local key_b = needs_events[2].request_key
    assert(type(key_b) == "string" and key_b ~= req_a.request_key)

    local ok_amb, err_amb = thread.respond_ui(th.id, { confirmed = true })
    assert(ok_amb == false and err_amb:find("multiple", 1, true))

    local ok_bad_m, err_bad_m =
      thread.extension_ui_response(th.id, { value = "nope" }, req_a.request_key)
    assert(ok_bad_m == false and err_bad_m:find("confirm", 1, true))

    vim.wait(5100, function()
      return th.status ~= "needs_input"
    end, 50)
    assert(th.status == "needs_input", "thread must stay in needs_input after >5s wait")
    assert(thread.pending_ui_request(th.id).id == "ui-a")

    assert(thread.extension_ui_response(th.id, { confirmed = true }, req_a.request_key))
    assert(th.status == "needs_input")
    local next_req = thread.pending_ui_request(th.id)
    assert(next_req ~= nil and next_req.id == "ui-b" and next_req.request_key == key_b)

    assert(thread.respond_ui(th.id, { value = "allow" }, key_b))
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages >= 2
    end, 4000, "dual-long-wait should complete after answering A and B")
    assert(
      th.messages[#th.messages].text == "concurrent:ui-a=ui:confirmed:true,ui-b=ui:value:allow"
    )
    assert(thread.pending_ui_request(th.id) == nil)

    local trace = helpers.read_jsonl(ctx.trace_log)
    local ui_frames = {}
    for _, rec in ipairs(trace) do
      if rec.kind == "command" and rec.type == "extension_ui_response" then
        table.insert(ui_frames, rec)
      end
    end
    assert(#ui_frames == 2, "expected exactly 2 extension_ui_response frames, got " .. #ui_frames)
    assert(ui_frames[1].id == "ui-a" and ui_frames[1].confirmed == true)
    assert(ui_frames[2].id == "ui-b" and ui_frames[2].value == "allow")
    unsub()
  end)
end)

test("expired concurrent UI request rejects late replies without affecting peers", function()
  helpers.with_workspace({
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

    assert(thread.send(th.id, "dual-expiry"))
    helpers.wait_for(function()
      return #needs_events == 2 and th.status == "needs_input"
    end, 3000, "expected expiring A and pending B")

    local exp_key_a = needs_events[1].request_key
    local keep_key_b = needs_events[2].request_key
    assert(thread.pending_ui_request(th.id).id == "ui-exp-a")

    helpers.wait_for(function()
      local head = thread.pending_ui_request(th.id)
      return head ~= nil and head.id == "ui-keep-b"
    end, 2000, "expired A should advance pending_ui_request to B")

    local ok_late1, err_late1 =
      thread.extension_ui_response(th.id, { confirmed = false }, exp_key_a)
    assert(ok_late1 == false and err_late1:find("expired", 1, true))
    local ok_late2, err_late2 = thread.respond_ui(th.id, { confirmed = false }, "ui-exp-a")
    assert(ok_late2 == false and err_late2:find("expired", 1, true))
    assert(th.status == "needs_input" and thread.pending_ui_request(th.id).id == "ui-keep-b")

    assert(thread.respond_ui(th.id, { confirmed = true }, keep_key_b))
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages >= 2
    end, 4000, "dual-expiry should finish with B answered and A expired")
    assert(
      th.messages[#th.messages].text == "concurrent:ui-exp-a=expired,ui-keep-b=ui:confirmed:true"
    )

    local trace = helpers.read_jsonl(ctx.trace_log)
    local ui_frames = {}
    for _, rec in ipairs(trace) do
      if rec.kind == "command" and rec.type == "extension_ui_response" then
        table.insert(ui_frames, rec)
      end
    end
    assert(#ui_frames == 1, "expected exactly 1 extension_ui_response frame, got " .. #ui_frames)
    assert(ui_frames[1].id == "ui-keep-b" and ui_frames[1].confirmed == true)
    unsub()
  end)
end)

test(
  "duplicate queue item IDs refuse ID-based withdraw without mutating queue or comments",
  function()
    helpers.with_workspace({ prefix = "th-dup-qid" }, function(ctx)
      local comments = require("pide.comments")
      local thread = require("pide.thread")

      local c1 = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "Comment linked to duplicate queue id",
      }))
      assert(comments.mark_sent(c1.id, { ws_id = ctx.ws.id }, ctx.ws.id))

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "DupQID" }))
      th.composer_draft = "keep-draft"
      th.queue.follow_up = {
        {
          id = "q1",
          lane = "follow_up",
          text = "first-q1",
          comment_ids = { c1.id },
          comment_dispatches = {
            { id = c1.id, ws_id = ctx.ws.id, mode = "initial", prev_text = "Comment linked" },
          },
        },
        {
          id = "q1",
          lane = "follow_up",
          text = "second-q1",
          comment_ids = { c1.id },
          comment_dispatches = {
            { id = c1.id, ws_id = ctx.ws.id, mode = "initial", prev_text = "Comment linked" },
          },
        },
      }

      local raw_comments = helpers.read_file(ctx.repo .. "/.pide/comments.json")
      local raw_threads = helpers.read_file(ctx.repo .. "/.pide/threads.json")

      local w_res, w_err = thread.withdraw_queue_item(th.id, "follow_up", "q1")
      assert(w_res == nil and type(w_err) == "string" and w_err:find("duplicate", 1, true) ~= nil)
      assert(#th.queue.follow_up == 2)
      assert(th.composer_draft == "keep-draft")
      assert(c1.persisted == "sent")
      assert(helpers.read_file(ctx.repo .. "/.pide/comments.json") == raw_comments)
      assert(helpers.read_file(ctx.repo .. "/.pide/threads.json") == raw_threads)

      -- Cross-lane duplicate ID must also be refused without mutating either lane.
      th.queue.steering = { { id = "q9", lane = "steering", text = "steer-q9", historical = true } }
      th.queue.follow_up = { { id = "q9", lane = "follow_up", text = "follow-q9" } }
      local cw_res, cw_err = thread.withdraw_queue_item(th.id, "follow_up", "q9")
      assert(
        cw_res == nil and type(cw_err) == "string" and cw_err:find("duplicate", 1, true) ~= nil
      )
      assert(#th.queue.steering == 1 and #th.queue.follow_up == 1)
      assert(helpers.read_file(ctx.repo .. "/.pide/comments.json") == raw_comments)
      assert(helpers.read_file(ctx.repo .. "/.pide/threads.json") == raw_threads)
    end)
  end
)

test("legacy threads.json normalizes nested refs without rewriting on open", function()
  helpers.with_workspace({ prefix = "th-legacy-refs" }, function(ctx)
    local pide = require("pide")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local legacy_payload = {
      threads = {
        {
          id = "t-legacy-same",
          ws_id = "ws-default-old-1",
          title = "Legacy Same",
          status = "idle",
          target_workspace_id = "ws-default-old-1",
          messages = {},
          queue = {
            steering = {},
            follow_up = {
              {
                id = "q1",
                lane = "follow_up",
                text = "legacy queued batch",
                comment_ids = { "C-1", "C-2" },
                comment_dispatches = {
                  {
                    id = "C-1",
                    ws_id = "ws-default-old-1",
                    mode = "initial",
                    prev_text = "same",
                  },
                  {
                    id = "C-2",
                    ws_id = "ws-default-old-2",
                    mode = "initial",
                    prev_text = "cross",
                  },
                },
              },
            },
            system = {},
          },
        },
        {
          id = "t-legacy-cross",
          ws_id = "ws-default-old-1",
          title = "Legacy Cross Target",
          status = "idle",
          target_workspace_id = "ws-default-old-2",
          messages = {},
        },
      },
    }
    assert(ctx.ws.store:write_json("threads.json", legacy_payload))
    local raw_legacy = helpers.read_file(ctx.repo .. "/.pide/threads.json")

    ctx.ws.store:close()
    helpers.reset_all_modules()
    pide.setup({ agent = { command = ctx.cmd } })

    local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
    local restored, rerr = thread.restore_workspace(ws2)
    assert(rerr == nil and #restored == 2)
    assert(
      helpers.read_file(ctx.repo .. "/.pide/threads.json") == raw_legacy,
      "restore_workspace must not rewrite legacy threads.json on open"
    )

    local t_same = assert(thread.get("t-legacy-same"))
    local t_cross = assert(thread.get("t-legacy-cross"))
    assert(t_same.target_workspace_id == ws2.id)
    assert(workspace.same_origin(t_same.target_workspace_origin, ws2))
    assert(t_cross.target_workspace_id == nil and t_cross.target_workspace_unverified == true)

    assert(#t_same.queue.follow_up == 0 and #t_same.queue.steering == 0)
    local q1 = t_same.historical_queue[1]
    assert(q1.historical == true and q1.lane == "follow_up")
    local d_same = q1.comment_dispatches[1]
    local d_cross = q1.comment_dispatches[2]
    assert(workspace.same_origin(d_same.source_origin, ws2) and d_same.ws_id == ws2.id)
    assert(d_same.origin_unverified == nil)
    assert(d_cross.source_origin == nil and d_cross.ws_id == nil)
    assert(d_cross.origin_unverified == true and d_cross.legacy_ws_id == "ws-default-old-2")

    -- Closing without any live mutation must still preserve the legacy file byte-for-byte.
    ws2.store:close()
    assert(helpers.read_file(ctx.repo .. "/.pide/threads.json") == raw_legacy)
  end)
end)

test("unknown future threads.json version fails closed without overwriting", function()
  helpers.with_workspace({ prefix = "th-future-ver" }, function(ctx)
    local pide = require("pide")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    ctx.ws.store:close()
    helpers.reset_all_modules()
    pide.setup({ agent = { command = ctx.cmd } })

    local future_raw = vim.json.encode({ version = 2, threads = {} }) .. "\n"
    vim.fn.writefile({ vim.trim(future_raw) }, ctx.repo .. "/.pide/threads.json")
    local saved_future = helpers.read_file(ctx.repo .. "/.pide/threads.json")
    local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
    local bad_res, bad_err = thread.restore_workspace(ws2)
    assert(#bad_res == 0 and type(bad_err) == "string")
    local created, c_err = thread.create({ ws_id = ws2.id, title = "Blocked" })
    assert(created == nil and type(c_err) == "string")
    assert(helpers.read_file(ctx.repo .. "/.pide/threads.json") == saved_future)
  end)
end)

test(
  "moved directory restore keeps thread origin unverified and refuses legacy rebinding",
  function()
    helpers.with_workspace({ prefix = "th-moved-dir" }, function(ctx)
      local pide = require("pide")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local old_ws_id = ctx.ws.id
      local old_origin = assert(workspace.origin_of(ctx.ws))
      local opaque_closure = {
        execution_workspace_id = "ws-opaque-9",
        execution_file = "app.lua",
        execution_range = { start_line = 1, end_line = 1 },
        cross_workspace = true,
      }
      assert(ctx.ws.store:write_json("threads.json", {
        threads = {
          {
            id = "t-moved-1",
            ws_id = old_ws_id,
            project_id = old_origin.project_id,
            workspace_origin = old_origin,
            title = "Moved Thread",
            status = "idle",
            target_workspace_id = old_ws_id,
            messages = {},
            queue = {
              steering = {},
              follow_up = {
                {
                  id = "q1",
                  lane = "follow_up",
                  text = "moved queued batch",
                  comment_ids = { "C-1" },
                  comment_dispatches = {
                    {
                      id = "C-1",
                      ws_id = old_ws_id,
                      mode = "initial",
                      prev_text = "moved",
                      prev_review_closure = opaque_closure,
                    },
                  },
                },
              },
              system = {},
            },
          },
        },
      }))

      ctx.ws.store:close()
      helpers.reset_all_modules()
      vim.cmd("silent! cd " .. vim.fn.fnameescape(ctx.run_dir))
      vim.cmd("silent! tcd " .. vim.fn.fnameescape(ctx.run_dir))
      local moved_repo = ctx.run_dir .. "/repo-moved"
      assert(os.rename(ctx.repo, moved_repo))

      pide.setup({ agent = { command = ctx.cmd } })

      local ws2 = assert(workspace.open_default(moved_repo, { silent = true }))
      local restored, rerr = thread.restore_workspace(ws2)
      assert(rerr == nil and #restored == 1)

      local th = assert(thread.get("t-moved-1"))
      assert(th.workspace_origin_unverified == true)
      assert(workspace.same_origin(th.workspace_origin, old_origin))
      assert(th.target_workspace_id == nil and th.target_workspace_origin == nil)
      assert(th.target_workspace_unverified == true and th.legacy_target_workspace_id == old_ws_id)

      assert(#th.queue.follow_up == 0 and #th.queue.steering == 0)
      local d = assert(th.historical_queue[1].comment_dispatches[1])
      assert(d.source_origin == nil and d.ws_id == nil)
      assert(d.origin_unverified == true and d.legacy_ws_id == old_ws_id)
      assert(vim.deep_equal(d.prev_review_closure, opaque_closure))
    end)
  end
)

test("withdraw_head_queue_item and user_queue_count skip historical queue items", function()
  helpers.with_workspace({ prefix = "th-head-hist" }, function(ctx)
    local pide = require("pide")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "HistHead" }))
    assert(thread.send(th.id, "HOLD:hist-seed"))
    assert(thread.send(th.id, "hist-steer", { steer = true }))
    assert(thread.send(th.id, "hist-follow"))
    assert(thread.user_queue_count(th.id) == 2)

    ctx.ws.store:close()
    helpers.reset_all_modules()
    pide.setup({ agent = { command = ctx.cmd } })

    local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
    local restored = assert(thread.restore_workspace(ws2))
    local th2 = assert(restored[1])
    assert(#th2.queue.steering == 0 and #th2.queue.follow_up == 0)
    assert(
      #th2.historical_queue == 2
        and th2.historical_queue[1].historical == true
        and th2.historical_queue[2].historical == true
    )

    assert(thread.user_queue_count(th2.id) == 0)
    local empty_w, empty_err = thread.withdraw_head_queue_item(th2.id)
    assert(empty_w == nil and empty_err == "queue empty")

    assert(thread.send(th2.id, "HOLD:hist-live"))
    assert(thread.send(th2.id, "live-follow"))
    assert(thread.user_queue_count(th2.id) == 1)
    assert(thread.send(th2.id, "live-steer", { steer = true }))
    assert(thread.user_queue_count(th2.id) == 2)

    local w1, w1_err = thread.withdraw_head_queue_item(th2.id)
    assert(w1 ~= nil and w1.count == 1, tostring(w1_err))
    assert(th2.composer_draft == "live-steer")
    assert(thread.user_queue_count(th2.id) == 1)

    local w2, w2_err = thread.withdraw_head_queue_item(th2.id)
    assert(w2 ~= nil and w2.count == 1, tostring(w2_err))
    assert(th2.composer_draft == "live-steer\nlive-follow")
    assert(thread.user_queue_count(th2.id) == 0)

    local w3, w3_err = thread.withdraw_head_queue_item(th2.id)
    assert(w3 == nil and w3_err == "queue empty")
    assert(#th2.queue.steering == 0 and #th2.queue.follow_up == 0)
    assert(#th2.historical_queue == 2)
    assert(thread.stop(th2.id))
  end)
end)

local function trace_contains_text(trace, needle)
  for _, rec in ipairs(trace) do
    if type(rec.message) == "string" and rec.message:find(needle, 1, true) then
      return true
    end
  end
  return false
end

local function count_trace_commands(trace, cmd_type)
  local n = 0
  for _, rec in ipairs(trace) do
    if rec.kind == "command" and rec.type == cmd_type then
      n = n + 1
    end
  end
  return n
end

test(
  "stop, compact, interrupt, and old-id withdraw leave historical queue items untouched",
  function()
    helpers.with_workspace({ prefix = "th-hist-ctrl-iso" }, function(ctx)
      local pide = require("pide")
      local thread = require("pide.thread")
      local util = require("pide.util")
      local workspace = require("pide.workspace")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "HistCtrl" }))
      assert(thread.send(th.id, "HOLD:seed-hist-ctrl"))
      local q_steer = assert(thread.send(th.id, "HIST-STEER-NO-REPLAY", { steer = true }))
      local q_follow = assert(thread.send(th.id, "HIST-FOLLOW-NO-REPLAY"))
      assert(thread.update_draft(th.id, "keep-unsent-draft"))

      pide.reset_all()

      local reopen_trace = util.normalize_path(ctx.run_dir .. "/hist-ctrl-reopen.jsonl")
      local reopen_cmd = { helpers.PYTHON, "-u", helpers.MOCK_PI, "--trace-log", reopen_trace }
      pide.setup({ agent = { command = reopen_cmd } })

      local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
      assert(util.path_eq(ws2.root, util.normalize_path(ctx.repo)))
      assert(#helpers.read_jsonl(reopen_trace) == 0, "auto-restore must not spawn Pi")

      local th2 = assert(thread.get(th.id))
      assert(#th2.queue.steering == 0 and #th2.queue.follow_up == 0)
      assert(#thread.historical_queue(th2.id) == 2)
      assert(th2.composer_draft == "keep-unsent-draft")

      local ws_res, ws_err = thread.withdraw_queue_item(th2.id, "steering", q_steer.item.id)
      assert(ws_res == nil and ws_err:find("cannot withdraw historical queue item", 1, true))
      local wf_res, wf_err = thread.withdraw_queue_item(th2.id, "follow_up", q_follow.item.id)
      assert(wf_res == nil and wf_err:find("cannot withdraw historical queue item", 1, true))
      local wh_res, wh_err = thread.withdraw_head_queue_item(th2.id)
      assert(wh_res == nil and wh_err == "queue empty")

      local stop_res = assert(thread.stop(th2.id))
      assert(
        stop_res.count == 0 and stop_res.active == false and stop_res.reason == "no_active_run"
      )
      assert(
        #helpers.read_jsonl(reopen_trace) == 0,
        "stop on idle restored thread must not spawn Pi"
      )
      assert(th2.composer_draft == "keep-unsent-draft" and #thread.historical_queue(th2.id) == 2)

      local cmp_res = assert(thread.compact(th2.id))
      assert(cmp_res.compacted == true and cmp_res.rolled.count == 0)
      assert(th2.composer_draft == "keep-unsent-draft" and #thread.historical_queue(th2.id) == 2)

      local int_res = assert(thread.interrupt(th2.id, "fresh-interrupt-turn"))
      assert(int_res.rolled.count == 0)
      helpers.wait_for(function()
        return th2.status == "idle"
      end, 3000, "interrupt turn should finish")

      local stop_live = assert(thread.stop(th2.id))
      assert(
        stop_live.count == 0 and stop_live.active == false and stop_live.reason == "no_active_run"
      )
      local cmp_live = assert(thread.compact(th2.id))
      assert(cmp_live.compacted == true and cmp_live.rolled.count == 0)

      assert(th2.composer_draft == "keep-unsent-draft")
      local hist = thread.historical_queue(th2.id)
      assert(#hist == 2 and hist[1].id == q_steer.item.id and hist[2].id == q_follow.item.id)

      local trace = helpers.read_jsonl(reopen_trace)
      assert(
        count_trace_commands(trace, "clear_queue") == 0,
        "idle stop/compact/interrupt with only historical items must send 0 clear_queue"
      )
      assert(not trace_contains_text(trace, "HIST-STEER-NO-REPLAY"))
      assert(not trace_contains_text(trace, "HIST-FOLLOW-NO-REPLAY"))
      assert(trace_contains_text(trace, "fresh-interrupt-turn"))
    end)
  end
)

test(
  "ui resume with historical queue items never replays them or triggers old rollbacks",
  function()
    helpers.with_workspace({ prefix = "th-hist-ui-iso" }, function(ctx)
      local pide = require("pide")
      local thread = require("pide.thread")
      local util = require("pide.util")
      local workspace = require("pide.workspace")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "HistUi" }))
      assert(thread.send(th.id, "HOLD:seed-hist-ui"))
      assert(thread.send(th.id, "HIST-UI-STEER", { steer = true }))
      assert(thread.send(th.id, {
        text = "HIST-UI-FOLLOW",
        refs = { "app.lua:1" },
        dedupe_key = "old-ui-dedupe-key",
        comment_ids = { "C-OLD" },
        comment_dispatches = { { id = "C-OLD", is_follow_up = false, text = "old comment" } },
        rework = { review_run_id = "rev-old", finding_ids = { "F-OLD" } },
      }))
      pide.reset_all()

      local reopen_trace = util.normalize_path(ctx.run_dir .. "/hist-ui-reopen.jsonl")
      local reopen_cmd = { helpers.PYTHON, "-u", helpers.MOCK_PI, "--trace-log", reopen_trace }
      pide.setup({ agent = { command = reopen_cmd } })

      local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
      assert(util.path_eq(ws2.root, util.normalize_path(ctx.repo)))
      local th2 = assert(thread.get(th.id))

      local rolled_dispatches = {}
      local unsub = thread.on_comment_rollback(function(_, dispatches)
        for _, d in ipairs(dispatches) do
          table.insert(rolled_dispatches, d)
        end
      end)

      assert(thread.send(th2.id, "NEEDS_INPUT:confirm"))
      helpers.wait_for(function()
        return th2.status == "needs_input"
      end, 3000, "thread should enter needs_input")

      assert(thread.enqueue_system(th2.id, {
        kind = "notice",
        text = "system-notice-during-ui",
        source = { domain = "thread", thread_id = th2.id },
        dedupe_key = "sys-ui-resume-1",
      }))
      assert(thread.respond_ui(th2.id, { confirmed = true }))
      helpers.wait_for(function()
        return th2.status == "idle"
      end, 3000, "ui resume turn should complete")

      local trace_after_ui = helpers.read_jsonl(reopen_trace)
      assert(count_trace_commands(trace_after_ui, "clear_queue") == 0)
      assert(not trace_contains_text(trace_after_ui, "HIST-UI-STEER"))
      assert(not trace_contains_text(trace_after_ui, "HIST-UI-FOLLOW"))
      assert(#rolled_dispatches == 0 and #thread.historical_queue(th2.id) == 2)
      unsub()
    end)
  end
)

test(
  "copied historical prompt sends as fresh live item without inheriting old rollbacks",
  function()
    helpers.with_workspace({ prefix = "th-hist-copy" }, function(ctx)
      local pide = require("pide")
      local thread = require("pide.thread")
      local util = require("pide.util")
      local workspace = require("pide.workspace")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "HistCopy" }))
      assert(thread.send(th.id, "HOLD:seed-hist-copy"))
      local q_old = assert(thread.send(th.id, {
        text = "HIST-COPY-FOLLOW",
        refs = { "app.lua:1" },
        dedupe_key = "old-copy-dedupe-key",
        comment_ids = { "C-OLD" },
        comment_dispatches = { { id = "C-OLD", is_follow_up = false, text = "old comment" } },
        rework = { review_run_id = "rev-old", finding_ids = { "F-OLD" } },
      }))
      pide.reset_all()

      local reopen_trace = util.normalize_path(ctx.run_dir .. "/hist-copy-reopen.jsonl")
      local reopen_cmd = { helpers.PYTHON, "-u", helpers.MOCK_PI, "--trace-log", reopen_trace }
      pide.setup({ agent = { command = reopen_cmd } })

      local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
      assert(util.path_eq(ws2.root, util.normalize_path(ctx.repo)))
      local th2 = assert(thread.get(th.id))

      local rolled_dispatches = {}
      local unsub = thread.on_comment_rollback(function(_, dispatches)
        for _, d in ipairs(dispatches) do
          table.insert(rolled_dispatches, d)
        end
      end)

      local copied = assert(thread.copy_historical_queue_item(th2.id, q_old.item.id))
      assert(copied.text == "HIST-COPY-FOLLOW" and copied.refs[1] == "app.lua:1")
      assert(copied.id == nil and copied.dedupe_key == nil)
      assert(copied.comment_dispatches == nil and copied.rework == nil)

      assert(thread.send(th2.id, "HOLD:copy-live"))
      local fresh = assert(thread.send(th2.id, {
        text = copied.text .. " (edited)",
        refs = copied.refs,
        attachments = copied.attachments,
      }))
      assert(fresh.queued == true)
      assert(fresh.item.id ~= q_old.item.id)
      assert(fresh.item.delivery_id ~= q_old.item.delivery_id)
      assert(#(fresh.item.comment_dispatches or {}) == 0 and fresh.item.rework == nil)

      local w = assert(thread.withdraw_queue_item(th2.id, "follow_up", fresh.item.id))
      assert(w.count == 1 and #rolled_dispatches == 0)
      assert(#thread.historical_queue(th2.id) == 1)
      assert(thread.stop(th2.id))
      unsub()
    end)
  end
)

test(
  "set_plan and apply_plan_patch ignore historical queue items and reconcile only live items",
  function()
    helpers.with_workspace({ prefix = "th-hist-plan-iso" }, function(ctx)
      local pide = require("pide")
      local thread = require("pide.thread")
      local util = require("pide.util")
      local workspace = require("pide.workspace")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "HistPlan" }))
      assert(thread.send(th.id, "HOLD:seed-hist-plan"))
      assert(thread.send(th.id, "HIST-PLAN-STEER", { steer = true }))
      assert(thread.send(th.id, "HIST-PLAN-FOLLOW"))
      pide.reset_all()

      local reopen_trace = util.normalize_path(ctx.run_dir .. "/hist-plan-reopen.jsonl")
      local reopen_cmd = { helpers.PYTHON, "-u", helpers.MOCK_PI, "--trace-log", reopen_trace }
      pide.setup({ agent = { command = reopen_cmd } })

      local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
      assert(util.path_eq(ws2.root, util.normalize_path(ctx.repo)))
      local th2 = assert(thread.get(th.id))
      assert(#thread.historical_queue(th2.id) == 2)

      assert(thread.send(th2.id, "HOLD:plan-live"))
      helpers.wait_for(function()
        return th2.status == "running"
      end, 3000, "thread should be running")

      assert(thread.set_plan(
        th2.id,
        thread.new_plan({
          goal = "Plan without live queue",
          items = { { id = "S1", title = "First step", status = "pending" } },
        })
      ))
      local trace_only_hist = helpers.read_jsonl(reopen_trace)
      assert(
        count_trace_commands(trace_only_hist, "clear_queue") == 0,
        "set_plan must not clear_queue when only historical items exist"
      )
      assert(not trace_contains_text(trace_only_hist, "HIST-PLAN-STEER"))
      assert(not trace_contains_text(trace_only_hist, "HIST-PLAN-FOLLOW"))

      local live_q = assert(thread.send(th2.id, "LIVE-PLAN-FOLLOW"))
      local patch_res = assert(thread.apply_plan_patch(th2.id, {
        expected_revision = 1,
        ops = { { op = "set_status", id = "S1", status = "in_progress" } },
      }))
      assert(patch_res.ok == true and patch_res.revision == 2)

      local trace_after_patch = {}
      local function has_resent_live_after_clear(entries)
        local clear_idx = nil
        for i, rec in ipairs(entries) do
          if rec.kind == "command" and rec.type == "clear_queue" then
            clear_idx = i
          elseif
            clear_idx
            and i > clear_idx
            and rec.kind == "command"
            and rec.type == "follow_up"
            and type(rec.message) == "string"
            and rec.message:find("LIVE-PLAN-FOLLOW", 1, true)
          then
            return true
          end
        end
        return false
      end

      helpers.wait_for(function()
        trace_after_patch = helpers.read_jsonl(reopen_trace)
        return has_resent_live_after_clear(trace_after_patch)
      end, 3000, "only the new live queued item should be reconciled")
      assert(count_trace_commands(trace_after_patch, "clear_queue") == 1)
      assert(not trace_contains_text(trace_after_patch, "HIST-PLAN-STEER"))
      assert(not trace_contains_text(trace_after_patch, "HIST-PLAN-FOLLOW"))
      assert(#thread.historical_queue(th2.id) == 2)
      assert(#th2.queue.follow_up == 1 and th2.queue.follow_up[1].id == live_q.item.id)
      assert(thread.stop(th2.id))
    end)
  end
)

test(
  "withdrawing queued A executes remaining B exactly once with original attachments and refs",
  function()
    helpers.with_workspace({
      prefix = "th-withdraw-exec-once",
      trace_log = true,
      reply_rules = {
        emit_queue_update = true,
        rules = {
          { contains = "active-hold", delay_ms = 1200, reply = "active-done" },
          { contains = "steer-s", reply = "done-s" },
          { contains = "queued-a", reply = "done-a" },
          { contains = "queued-b", reply = "done-b" },
        },
      },
    }, function(ctx)
      local thread = require("pide.thread")
      local img_b = ctx.repo .. "/keep-b.png"
      write_binary(img_b, SAMPLE_PNG)

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "WithdrawOnce" }))
      assert(thread.send(th.id, "active-hold"))
      local q_a = assert(thread.send(th.id, { text = "queued-a", refs = { "ref:a" } }))
      local q_b = assert(thread.send(th.id, {
        text = "queued-b",
        refs = { "ref:b" },
        attachments = { img_b },
      }))
      local q_s = assert(thread.send(th.id, { text = "steer-s" }, { steer = true }))

      local w_res = assert(thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id))
      assert(w_res.count == 1 and w_res.status == "withdrawn")
      assert(th.composer_draft == "queued-a")
      assert(#w_res.reconciliation.confirmed == 2)
      assert(q_s.item.phase == "queued" and q_b.item.phase == "queued")

      helpers.wait_for(function()
        return th.status == "idle" and #th.messages == 6
      end, 6000, "steer-s and queued-b should execute once in lane order")

      assert(th.messages[3].role == "user" and th.messages[3].text == "steer-s")
      assert(th.messages[4].role == "assistant" and th.messages[4].text == "done-s")
      assert(
        th.messages[5].role == "user"
          and th.messages[5].text == "queued-b"
          and th.messages[5].images
          and #th.messages[5].images == 1
          and th.messages[5].images[1].mime_type == "image/png"
      )
      assert(th.messages[6].role == "assistant" and th.messages[6].text == "done-b")

      local trace = helpers.read_jsonl(ctx.trace_log)
      local turn_a, turn_b, turn_s = 0, 0, 0
      for _, rec in ipairs(trace) do
        if rec.kind == "turn" then
          if rec.message == "queued-a" then
            turn_a = turn_a + 1
          elseif rec.message == "queued-b" then
            turn_b = turn_b + 1
          elseif rec.message == "steer-s" then
            turn_s = turn_s + 1
          end
        end
      end
      assert(turn_a == 0 and turn_b == 1 and turn_s == 1)
    end)
  end
)

test("enqueue rejection preserves editable draft without mutating local queue", function()
  helpers.with_workspace({
    prefix = "th-enqueue-reject",
    reply_rules = {
      rules = {
        { contains = "active-hold", delay_ms = 1200, reply = "active-done" },
      },
      command_faults = {
        follow_up = {
          { action = "reject", error = "queue full" },
        },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "EnqueueReject" }))

    local outcomes = {}
    local unsub = thread.on_delivery_outcome(function(_, ev)
      table.insert(outcomes, ev.outcome)
    end)

    th.composer_draft = "editable-draft"
    assert(thread.send(th.id, "active-hold"))

    local rej_res, rej_err = thread.send(th.id, { text = "will-reject" })
    assert(rej_res == nil and tostring(rej_err):find("queue full", 1, true))
    assert(#th.queue.follow_up == 0 and th.composer_draft == "editable-draft")
    assert(vim.tbl_contains(outcomes, "rejected"))

    unsub()
    assert(thread.abort(th.id))
  end)
end)

test("handled disposition on queued send is never retained in local queue or replayed", function()
  helpers.with_workspace({
    prefix = "th-enqueue-handled",
    trace_log = true,
    reply_rules = {
      rules = {
        { contains = "active-hold", delay_ms = 1200, reply = "active-done" },
        { contains = "/handled-fu", disposition = "handled" },
        { contains = "queued-a", reply = "done-a" },
        { contains = "queued-b", reply = "done-b" },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "EnqueueHandled" }))

    local outcomes = {}
    local unsub = thread.on_delivery_outcome(function(_, ev)
      table.insert(outcomes, ev.outcome)
    end)

    assert(thread.send(th.id, "active-hold"))

    local hand_res = assert(thread.send(th.id, { text = "/handled-fu" }))
    assert(hand_res.queued == false and hand_res.disposition == "handled")
    assert(#th.queue.follow_up == 0)

    local q_a = assert(thread.send(th.id, { text = "queued-a" }))
    assert(thread.send(th.id, { text = "queued-b" }))
    assert(thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id))

    helpers.wait_for(function()
      return th.status == "idle" and #th.messages == 4
    end, 6000, "only active-hold and queued-b should complete")

    local trace = helpers.read_jsonl(ctx.trace_log)
    local handled_cmds = 0
    for _, rec in ipairs(trace) do
      if rec.kind == "command" and rec.type == "follow_up" and rec.message == "/handled-fu" then
        handled_cmds = handled_cmds + 1
      end
    end
    assert(handled_cmds == 1, "handled item must never be replayed")
    assert(
      vim.tbl_contains(outcomes, "handled")
        and vim.tbl_contains(outcomes, "withdrawn")
        and vim.tbl_contains(outcomes, "replay_confirmed")
    )
    unsub()
  end)
end)

test(
  "pre-flight refuses selective withdraw on identical text with distinct attachments/dispatches",
  function()
    helpers.with_workspace({
      prefix = "th-preflight-ambig",
      trace_log = true,
    }, function(ctx)
      local thread = require("pide.thread")
      local img1 = ctx.repo .. "/one.png"
      local img2 = ctx.repo .. "/two.png"
      write_binary(img1, SAMPLE_PNG)
      write_binary(img2, SAMPLE_PNG)

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "PreflightAmbig" }))
      assert(thread.send(th.id, "HOLD:ambig"))

      local q1 = assert(thread.send(th.id, {
        text = "same prompt",
        attachments = { img1 },
        comment_ids = { "C-1" },
      }))
      assert(thread.send(th.id, {
        text = "same prompt",
        attachments = { img2 },
        comment_ids = { "C-2" },
      }))
      local q3 = assert(thread.send(th.id, { text = "distinct prompt" }))

      local w1, err1 = thread.withdraw_queue_item(th.id, "follow_up", q1.item.id)
      assert(w1 == nil and tostring(err1):find("ambiguous", 1, true))
      assert(#th.queue.follow_up == 3 and th.composer_draft == "")

      local w3, err3 = thread.withdraw_queue_item(th.id, "follow_up", q3.item.id)
      assert(w3 == nil and tostring(err3):find("ambiguous", 1, true))
      assert(#th.queue.follow_up == 3)

      local trace = helpers.read_jsonl(ctx.trace_log)
      local clear_cmds = 0
      for _, rec in ipairs(trace) do
        if rec.kind == "command" and rec.type == "clear_queue" then
          clear_cmds = clear_cmds + 1
        end
      end
      assert(clear_cmds == 0, "ambiguous selective withdraw must refuse before clear_queue")
      assert(thread.abort(th.id))
    end)
  end
)

test(
  "comment send and review rework on restored thread never replay or roll back historical queue",
  function()
    helpers.with_workspace({ prefix = "th-hist-comment-rework" }, function(ctx)
      local comments = require("pide.comments")
      local pide = require("pide")
      local review = require("pide.review")
      local thread = require("pide.thread")
      local util = require("pide.util")
      local workspace = require("pide.workspace")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "HistCommentRework" }))
      local c_old = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "app.lua",
        side = "modified",
        start_line = 1,
        end_line = 1,
        text = "HIST-OLD-COMMENT-TEXT",
      }))
      assert(thread.send(th.id, "HOLD:seed-hist-cr"))
      assert(comments.send_comments({
        ws_id = ctx.ws.id,
        target_thread_id = th.id,
        comment_ids = { c_old.id },
        notify = false,
      }))
      assert(thread.send(th.id, {
        text = "HIST-OLD-REWORK-TEXT",
        rework = { review_run_id = "rev-hist-1", finding_ids = { "F-HIST-1" } },
      }))
      pide.reset_all()

      local reopen_trace = util.normalize_path(ctx.run_dir .. "/hist-cr-reopen.jsonl")
      local reopen_cmd = { helpers.PYTHON, "-u", helpers.MOCK_PI, "--trace-log", reopen_trace }
      pide.setup({ agent = { command = reopen_cmd } })

      local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
      assert(util.path_eq(ws2.root, util.normalize_path(ctx.repo)))
      local th2 = assert(thread.get(th.id))
      assert(#thread.historical_queue(th2.id) == 2)
      assert(#th2.queue.steering == 0 and #th2.queue.follow_up == 0)

      local old_comment_status = assert(comments.get(c_old.id)).status
      local rolled_comment_ids = {}
      local unsub = thread.on_comment_rollback(function(_, dispatches)
        for _, d in ipairs(dispatches) do
          rolled_comment_ids[d.id] = true
        end
      end)

      local c_new = assert(comments.create_comment({
        ws_id = ws2.id,
        file = "app.lua",
        side = "modified",
        start_line = 1,
        end_line = 1,
        text = "LIVE-NEW-COMMENT-TEXT",
      }))
      local rev_run = assert(review.create_review_run({
        ws_id = ws2.id,
        thread_id = th2.id,
        requirement = { kind = "issue", ref = "#237" },
      }))
      assert(review.land_findings(rev_run.review_run_id, {
        {
          axis = "spec",
          severity = "must_fix",
          file = "app.lua",
          range = { start_line = 1, end_line = 1 },
          summary = "LIVE-NEW-REWORK-FINDING",
          evidence = { kind = "file_line", ref = "app.lua:1", text = "local a = 1" },
        },
      }, { ws_id = ws2.id }))

      assert(thread.send(th2.id, "HOLD:live-cr"))
      helpers.wait_for(function()
        return th2.status == "running"
      end, 3000, "thread should be running")

      assert(comments.send_comments({
        ws_id = ws2.id,
        target_thread_id = th2.id,
        comment_ids = { c_new.id },
        notify = false,
      }))
      local rework_res = assert(review.route_rework(ws2.id, rev_run.review_run_id, {
        thread_id = th2.id,
      }))
      assert(rework_res.route == "follow_up" and rework_res.send_result.queued == true)
      assert(#th2.queue.follow_up == 2)

      local stop_res = assert(thread.stop(th2.id))
      assert(stop_res.count == 2)
      assert(rolled_comment_ids[c_new.id] == true)
      assert(
        rolled_comment_ids[c_old.id] == nil,
        "historical comment dispatch must never roll back"
      )
      assert(assert(comments.get(c_old.id)).status == old_comment_status)
      assert(#thread.historical_queue(th2.id) == 2)

      local trace = helpers.read_jsonl(reopen_trace)
      assert(not trace_contains_text(trace, "HIST-OLD-COMMENT-TEXT"))
      assert(not trace_contains_text(trace, "HIST-OLD-REWORK-TEXT"))
      assert(trace_contains_text(trace, "LIVE-NEW-COMMENT-TEXT"))
      assert(trace_contains_text(trace, "LIVE-NEW-REWORK-FINDING"))
      unsub()
    end)
  end
)

test(
  "mid-flight consumption before clear_queue reports consumed and replays remaining item once",
  function()
    helpers.with_workspace({
      prefix = "th-midflight-consume",
      trace_log = true,
      reply_rules = {
        emit_queue_update = true,
        rules = {
          { contains = "active-hold", delay_ms = 1200, reply = "active-done" },
          { contains = "queued-a", reply = "done-a" },
          { contains = "queued-b", reply = "done-b" },
        },
        command_faults = {
          clear_queue = {
            { action = "accept", consume_head_lane = "follow_up" },
          },
        },
      },
    }, function(ctx)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ConsumeRace" }))

      local rolled_comments = {}
      thread.on_comment_rollback(function(_, dispatches)
        for _, d in ipairs(dispatches) do
          table.insert(rolled_comments, d.id)
        end
      end)

      th.composer_draft = "keep-me"
      assert(thread.send(th.id, "active-hold"))
      local q_a = assert(thread.send(th.id, {
        text = "queued-a",
        comment_ids = { "C-Race" },
        comment_dispatches = { { id = "C-Race", mode = "initial", prev_text = "" } },
      }))
      assert(thread.send(th.id, { text = "queued-b" }))

      local w_res, w_err = thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id)
      assert(w_res == nil and tostring(w_err):find("already consumed", 1, true))
      assert(th.composer_draft == "keep-me")
      assert(#rolled_comments == 0)
      assert(#th.queue.follow_up == 1 and th.queue.follow_up[1].text == "queued-b")

      helpers.wait_for(function()
        return th.status == "idle"
      end, 6000, "thread should settle after replayed queued-b executes")

      local trace = helpers.read_jsonl(ctx.trace_log)
      local turn_a, turn_b = 0, 0
      for _, rec in ipairs(trace) do
        if rec.kind == "turn" then
          if rec.message == "queued-a" then
            turn_a = turn_a + 1
          elseif rec.message == "queued-b" then
            turn_b = turn_b + 1
          end
        end
      end
      assert(turn_a == 1 and turn_b == 1)
    end)
  end
)

test(
  "partial replay failure isolates rejected and unknown items while confirming healthy peers",
  function()
    helpers.with_workspace({
      prefix = "th-partial-replay",
      trace_log = true,
      reply_rules = {
        rules = {
          { contains = "active-hold", delay_ms = 2500, reply = "active-done" },
          { contains = "queued-d", reply = "done-d" },
        },
        command_faults = {
          follow_up = {
            { action = "accept" },
            { action = "accept" },
            { action = "accept" },
            { action = "accept" },
            { action = "reject", error = "quota exceeded" },
            { action = "drop_response" },
            { action = "accept" },
          },
        },
      },
    }, function(ctx)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "PartialReplay" }))

      local rolled_ids = {}
      thread.on_comment_rollback(function(_, dispatches)
        for _, d in ipairs(dispatches) do
          table.insert(rolled_ids, d.id)
        end
      end)

      assert(thread.send(th.id, "active-hold"))
      local q_a = assert(thread.send(th.id, { text = "queued-a" }))
      local q_b = assert(thread.send(th.id, {
        text = "queued-b",
        comment_ids = { "C-FailB" },
        comment_dispatches = { { id = "C-FailB", mode = "initial", prev_text = "" } },
      }))
      local q_c = assert(thread.send(th.id, {
        text = "queued-c",
        comment_ids = { "C-UnkC" },
        comment_dispatches = { { id = "C-UnkC", mode = "initial", prev_text = "" } },
      }))
      local q_d = assert(thread.send(th.id, { text = "queued-d" }))

      local w_res = assert(
        thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id, { replay_timeout_ms = 300 })
      )
      assert(w_res.status == "partial")
      assert(#w_res.reconciliation.failed == 1 and w_res.reconciliation.failed[1].id == q_b.item.id)
      assert(w_res.reconciliation.failed[1].reason:find("quota exceeded", 1, true))
      assert(
        #w_res.reconciliation.unknown == 1 and w_res.reconciliation.unknown[1].id == q_c.item.id
      )
      assert(w_res.reconciliation.unknown[1].reason:find("rpc timeout", 1, true))
      assert(
        #w_res.reconciliation.confirmed == 1 and w_res.reconciliation.confirmed[1].id == q_d.item.id
      )

      assert(th.composer_draft:find("queued-a", 1, true) ~= nil)
      assert(th.composer_draft:find("queued-b", 1, true) ~= nil)
      assert(th.composer_draft:find("queued-c", 1, true) == nil)
      assert(vim.deep_equal(rolled_ids, { "C-FailB" }))
      assert(q_c.item.phase == "unknown" and q_c.item.unknown_reason == "rpc timeout")
      assert(q_d.item.phase == "queued")
      assert(thread.abort(th.id))
    end)
  end
)

test(
  "wire text mismatch on clear_queue marks unmatched item unknown without inferring by count",
  function()
    helpers.with_workspace({
      prefix = "th-wire-mismatch",
      trace_log = true,
      reply_rules = {
        command_faults = {
          clear_queue = {
            {
              action = "accept",
              rewrite_removed = {
                steering = {},
                followUp = { "ext-rewritten-a", "queued-b" },
              },
            },
          },
        },
      },
    }, function(ctx)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "WireMismatch" }))

      assert(thread.send(th.id, "HOLD:mismatch"))
      local q_a = assert(thread.send(th.id, { text = "queued-a" }))
      local q_b = assert(thread.send(th.id, { text = "queued-b" }))

      local w_res, w_err = thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id)
      assert(w_res == nil and tostring(w_err):find("unknown", 1, true))
      assert(tostring(w_err):find("wire text mismatch", 1, true))
      assert(th.composer_draft == "")
      assert(q_a.item.phase == "unknown")
      assert(q_b.item.phase == "queued")

      local trace = helpers.read_jsonl(ctx.trace_log)
      local send_a, send_b = 0, 0
      for _, rec in ipairs(trace) do
        if rec.kind == "command" and rec.type == "follow_up" then
          if rec.message == "queued-a" then
            send_a = send_a + 1
          elseif rec.message == "queued-b" then
            send_b = send_b + 1
          end
        end
      end
      assert(send_a == 1 and send_b == 2, "unmatched A must not replay; confirmed B replays once")
      assert(thread.abort(th.id))
    end)
  end
)

test("re-entrant queue mutation during in-flight clear_queue is rejected", function()
  helpers.with_workspace({
    prefix = "th-reentrant-guard",
    reply_rules = {
      command_faults = {
        clear_queue = {
          { action = "accept", delay_ms = 250 },
        },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ReentrantGuard" }))

    assert(thread.send(th.id, "HOLD:reentrant"))
    local q_a = assert(thread.send(th.id, { text = "queued-a" }))
    local q_b = assert(thread.send(th.id, { text = "queued-b" }))

    local reentrant_err = nil
    vim.defer_fn(function()
      local r_res, r_err = thread.withdraw_queue_item(th.id, "follow_up", q_b.item.id)
      assert(r_res == nil)
      reentrant_err = r_err
    end, 40)

    local w_res = assert(thread.withdraw_queue_item(th.id, "follow_up", 1))
    assert(w_res.count == 1 and th.composer_draft == "queued-a")
    assert(type(reentrant_err) == "string" and reentrant_err:find("in progress", 1, true))
    assert(#th.queue.follow_up == 1 and th.queue.follow_up[1].id == q_b.item.id)
    assert(q_a.item.phase == "withdrawn")
    assert(thread.abort(th.id))
  end)
end)

test("one-at-a-time queue mode from Pi get_state runs follow-up items in separate turns", function()
  helpers.with_workspace({
    prefix = "th-mode-one",
    trace_log = true,
    reply_rules = {
      steering_mode = "one-at-a-time",
      follow_up_mode = "one-at-a-time",
      rules = {
        { contains = "first-turn", delay_ms = 800, reply = "first-done" },
        { contains = "fu-1", reply = "r1" },
        { contains = "fu-2", reply = "r2" },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ModeOne" }))
    local initial_modes = thread.queue_modes(th.id)
    assert(initial_modes.steering == "unknown" and initial_modes.follow_up == "unknown")

    assert(thread.send(th.id, "first-turn"))
    local live_modes = thread.queue_modes(th.id)
    assert(live_modes.steering == "one-at-a-time" and live_modes.follow_up == "one-at-a-time")
    assert(thread.send(th.id, "fu-1"))
    assert(thread.send(th.id, "fu-2"))

    helpers.wait_for(function()
      return th.status == "idle" and #th.messages == 6
    end, 6000, "one-at-a-time mode should execute fu-1 and fu-2 in separate turns")
    assert(th.messages[4].text == "r1" and th.messages[6].text == "r2")

    local trace = helpers.read_jsonl(ctx.trace_log)
    for _, rec in ipairs(trace) do
      assert(
        rec.type ~= "set_steering_mode" and rec.type ~= "set_follow_up_mode",
        "host must not force-set Pi queue modes"
      )
    end
  end)
end)

test("all queue mode from Pi get_state batches follow-up items in one turn", function()
  helpers.with_workspace({
    prefix = "th-mode-all",
    reply_rules = {
      steering_mode = "all",
      follow_up_mode = "all",
      rules = {
        { contains = "first-turn", delay_ms = 800, reply = "first-done" },
        { contains = "fu-1", reply = "r1" },
        { contains = "fu-2", reply = "r2" },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ModeAll" }))

    local completed_comment_ids = {}
    thread.on_turn_complete(function(_, info)
      for _, cid in ipairs(info.comment_ids or {}) do
        table.insert(completed_comment_ids, cid)
      end
    end)

    assert(thread.send(th.id, "first-turn"))
    local live_modes = thread.queue_modes(th.id)
    assert(live_modes.steering == "all" and live_modes.follow_up == "all")

    local sys_item = assert(thread.enqueue_system(th.id, {
      kind = "notice",
      text = "batch sys",
      source = { domain = "thread", thread_id = th.id },
      dedupe_key = "sys-mode-all",
    }))
    assert(thread.send(th.id, { text = "fu-1", comment_ids = { "C-All1" } }))
    assert(thread.send(th.id, { text = "fu-2", comment_ids = { "C-All2" } }))

    helpers.wait_for(function()
      return th.status == "idle" and #th.messages == 5
    end, 6000, "all mode should consume fu-1 and fu-2 in one batch assistant turn")
    assert(th.messages[5].role == "assistant" and th.messages[5].text == "batch:r1|r2")
    assert(sys_item.delivered == true)
    assert(vim.deep_equal(completed_comment_ids, { "C-All1", "C-All2" }))
  end)
end)

test(
  "system delivery advances only on actual consumption and never on reject, handled, or withdraw",
  function()
    helpers.with_workspace({
      prefix = "th-sys-actual-consume",
      trace_log = true,
      reply_rules = {
        rules = {
          { contains = "active-hold", delay_ms = 1200, reply = "active-done" },
          { contains = "/handled-cmd", disposition = "handled" },
          { contains = "queued-a", reply = "done-a" },
          { contains = "queued-b", reply = "done-b" },
        },
        command_faults = {
          follow_up = {
            { action = "reject", error = "rejected once" },
          },
        },
      },
    }, function(ctx)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "SysActual" }))

      assert(thread.send(th.id, "active-hold"))
      local sys_item = assert(thread.enqueue_system(th.id, {
        kind = "background_result",
        text = "checks passed",
        source = { domain = "background", task_id = "bg-actual" },
        dedupe_key = "sys-actual-1",
      }))
      assert(sys_item.delivered == false)

      local rej = thread.send(th.id, "will-reject")
      assert(rej == nil and sys_item.delivered == false)

      local h = assert(thread.send(th.id, "/handled-cmd"))
      assert(h.disposition == "handled" and sys_item.delivered == false)

      local q_a = assert(thread.send(th.id, "queued-a"))
      assert(sys_item.delivered == false)
      assert(thread.send(th.id, "queued-b"))
      assert(thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id))
      assert(sys_item.delivered == false and #th.queue.system == 1)

      helpers.wait_for(function()
        return th.status == "idle" and sys_item.delivered == true
      end, 6000, "system item should mark delivered only after queued-b is consumed")

      local trace = helpers.read_jsonl(ctx.trace_log)
      local sys_turns = 0
      for _, rec in ipairs(trace) do
        if rec.kind == "turn" and tostring(rec.message):find("sys-actual-1", 1, true) then
          sys_turns = sys_turns + 1
        end
      end
      assert(sys_turns == 1, "system item must appear in remote turns exactly once")
    end)
  end
)

test(
  "reconnect after client crash isolates prior-client queue items from new connection",
  function()
    helpers.with_workspace({
      prefix = "th-reconnect-isolate",
      trace_log = true,
    }, function(ctx)
      local agent = require("pide.transport_pi")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ReconnectIsolate" }))
      assert(thread.send(th.id, "HOLD:conn-1"))
      local old_a = assert(thread.send(th.id, { text = "old-queued-a" }))
      assert(thread.send(th.id, { text = "old-queued-b" }))

      local client1_id = thread.queue_state(th.id).client_id
      assert(type(client1_id) == "string")

      agent.stop_all({ grace_ms = 20, term_ms = 50 })
      helpers.wait_for(function()
        return th.status == "interrupted" or th.status == "failed"
      end, 4000, "client 1 exit should settle thread")

      assert(thread.user_queue_count(th.id) == 0)
      assert(th.queue.follow_up[1].historical == true and th.queue.follow_up[2].historical == true)
      local hw, herr = thread.withdraw_queue_item(th.id, "follow_up", old_a.item.id)
      assert(hw == nil and tostring(herr):find("historical", 1, true))

      -- Reconnect spawns a fresh client; old items must never be mounted or sent to it.
      assert(thread.send(th.id, "HOLD:conn-2"))
      local client2_id = thread.queue_state(th.id).client_id
      assert(type(client2_id) == "string" and client2_id ~= client1_id)

      local new_a = assert(thread.send(th.id, { text = "new-queued-a" }))
      assert(thread.send(th.id, { text = "new-queued-b" }))
      assert(thread.withdraw_queue_item(th.id, "follow_up", new_a.item.id))
      assert(thread.stop(th.id))

      local trace = helpers.read_jsonl(ctx.trace_log)
      local pids = {}
      for _, rec in ipairs(trace) do
        if rec.kind == "spawn" then
          table.insert(pids, rec.pid)
        end
      end
      assert(#pids == 2 and pids[1] ~= pids[2])
      local pid2 = pids[2]
      for _, rec in ipairs(trace) do
        if rec.pid == pid2 and type(rec.message) == "string" then
          assert(
            not rec.message:find("old-queued-", 1, true),
            "prior-client item must never mount on new client"
          )
        end
      end
    end)
  end
)

test("withdraw options control draft refill and business comment rollback independently", function()
  helpers.with_workspace({ prefix = "th-separate-rollback" }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "SeparateRollback" }))

    local rolled_ids = {}
    thread.on_comment_rollback(function(_, dispatches)
      for _, d in ipairs(dispatches) do
        table.insert(rolled_ids, d.id)
      end
    end)

    assert(thread.send(th.id, "HOLD:sep"))
    local q1 = assert(thread.send(th.id, {
      text = "business-only",
      comment_ids = { "C-Biz" },
      comment_dispatches = { { id = "C-Biz", mode = "initial", prev_text = "" } },
    }))
    local q2 = assert(thread.send(th.id, {
      text = "draft-only",
      comment_ids = { "C-Draft" },
      comment_dispatches = { { id = "C-Draft", mode = "initial", prev_text = "" } },
    }))

    local r1 = assert(thread.withdraw_queue_item(th.id, "follow_up", q1.item.id, {
      refill_draft = false,
      rollback_business = true,
    }))
    assert(r1.count == 1 and th.composer_draft == "")
    assert(vim.deep_equal(rolled_ids, { "C-Biz" }))

    local r2 = assert(thread.withdraw_queue_item(th.id, "follow_up", q2.item.id, {
      refill_draft = true,
      rollback_business = false,
    }))
    assert(r2.count == 1 and th.composer_draft == "draft-only")
    assert(vim.deep_equal(rolled_ids, { "C-Biz" }))

    assert(thread.abort(th.id))
  end)
end)

test(
  "delivery outcome listener failure records pending_reconcile and persists across restart",
  function()
    helpers.with_workspace({ prefix = "th-pending-reconcile-persist" }, function(ctx)
      local pide = require("pide")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "PendingReconcilePersist" }))
      assert(thread.send(th.id, "HOLD:reconcile"))
      local q1 = assert(thread.send(th.id, { text = "queued-reconcile" }))

      local pending_events = {}
      local unsub_ev = thread.on_event(function(ev)
        if ev.thread_id == th.id and ev.type == "reconcile_pending" then
          table.insert(pending_events, ev)
        end
      end)
      local unsub_bad = thread.on_delivery_outcome(function(_, ev)
        if ev.outcome == "withdrawn" then
          error("subscriber boom")
        end
      end)

      local r = assert(thread.withdraw_queue_item(th.id, "follow_up", q1.item.id))
      assert(r.pending_reconcile == true)
      assert(#r.listener_errors == 1 and r.listener_errors[1]:find("subscriber boom", 1, true))
      assert(#pending_events == 1 and #thread.queue_state(th.id).pending_reconcile == 1)

      unsub_bad()
      unsub_ev()
      assert(thread.abort(th.id))

      local cur = workspace.current()
      if cur and cur.store then
        cur.store:close()
      end
      helpers.reset_all_modules()
      pide.setup({ agent = { command = ctx.cmd } })
      local ws_next = assert(workspace.open_default(ctx.repo, { silent = true }))
      local restored = assert(thread.restore_workspace(ws_next))
      assert(#restored == 1)
      local rec_list = thread.queue_state(restored[1].id).pending_reconcile
      assert(#rec_list == 1 and rec_list[1].op == "withdraw")
      assert(
        type(rec_list[1].listener_errors) == "table"
          and #rec_list[1].listener_errors == 1
          and rec_list[1].listener_errors[1]:find("subscriber boom", 1, true)
      )
    end)
  end
)

test(
  "needs_input override rolls back cleared items when override prompt returns handled",
  function()
    helpers.with_workspace({
      prefix = "th-override-handled-rollback",
      reply_rules = {
        rules = {
          { contains = "prep-turn", delay_ms = 500, reply = "prep-done" },
          { contains = "/handled-ovr", disposition = "handled" },
        },
      },
    }, function(ctx)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "OverrideHandled" }))

      local rolled_ids = {}
      thread.on_comment_rollback(function(_, dispatches)
        for _, d in ipairs(dispatches) do
          table.insert(rolled_ids, d.id)
        end
      end)

      assert(thread.send(th.id, "prep-turn"))
      assert(thread.send(th.id, "NEEDS_INPUT:confirm"))
      assert(thread.send(th.id, {
        text = "queued-before-override",
        comment_ids = { "C-Ovr" },
        comment_dispatches = { { id = "C-Ovr", mode = "initial", prev_text = "" } },
      }))
      helpers.wait_for(function()
        return th.status == "needs_input" and #th.queue.follow_up == 1
      end, 3000, "thread should reach needs_input with queued follow_up")

      local ovr_res = assert(thread.send(th.id, "/handled-ovr"))
      assert(ovr_res.disposition == "handled")
      assert(#th.queue.follow_up == 0, "cleared override item must not remain stuck in queue")
      assert(th.composer_draft:find("queued-before-override", 1, true) ~= nil)
      assert(vim.deep_equal(rolled_ids, { "C-Ovr" }))
    end)
  end
)

test(
  "needs_input override rolls back cleared items when override prompt fails on same client",
  function()
    helpers.with_workspace({
      prefix = "th-override-fail-rollback",
      reply_rules = {
        rules = {
          { contains = "prep-turn", delay_ms = 500, reply = "prep-done" },
        },
        command_faults = {
          prompt = {
            { action = "accept" },
            { action = "reject", error = "override prompt failed" },
          },
        },
      },
    }, function(ctx)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "OverrideFail" }))

      local rolled_ids = {}
      thread.on_comment_rollback(function(_, dispatches)
        for _, d in ipairs(dispatches) do
          table.insert(rolled_ids, d.id)
        end
      end)

      assert(thread.send(th.id, "prep-turn"))
      assert(thread.send(th.id, "NEEDS_INPUT:confirm"))
      assert(thread.send(th.id, {
        text = "queued-before-fail",
        comment_ids = { "C-OvrFail" },
        comment_dispatches = { { id = "C-OvrFail", mode = "initial", prev_text = "" } },
      }))
      helpers.wait_for(function()
        return th.status == "needs_input" and #th.queue.follow_up == 1
      end, 3000, "thread should reach needs_input with queued follow_up")

      local ovr_res, ovr_err = thread.send(th.id, "override-fail")
      assert(ovr_res == nil and tostring(ovr_err):find("override prompt failed", 1, true))
      assert(
        #th.queue.follow_up == 0,
        "cleared override item must roll back when start_prompt fails"
      )
      assert(th.composer_draft:find("queued-before-fail", 1, true) ~= nil)
      assert(vim.deep_equal(rolled_ids, { "C-OvrFail" }))
    end)
  end
)

test(
  "steer resync synchronous rejection preserves draft and emits rejected without rollback",
  function()
    helpers.with_workspace({
      prefix = "th-steer-resync-reject",
      reply_rules = {
        command_faults = {
          steer = {
            { action = "reject", error = "steer denied" },
          },
        },
      },
    }, function(ctx)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "SteerResyncReject" }))

      local rolled_ids = {}
      local steer_outcomes = {}
      local rejected_events = {}
      thread.on_comment_rollback(function(_, dispatches)
        for _, d in ipairs(dispatches) do
          table.insert(rolled_ids, d.id)
        end
      end)
      thread.on_delivery_outcome(function(_, ev)
        if ev.lane == "steering" then
          table.insert(steer_outcomes, ev.outcome)
        end
      end)
      thread.on_event(function(ev)
        if ev.thread_id == th.id and ev.type == "prompt_rejected" and ev.lane == "steering" then
          table.insert(rejected_events, ev)
        end
      end)

      assert(thread.send(th.id, "HOLD:resync-rej"))
      assert(thread.enqueue_system(th.id, {
        kind = "notice",
        text = "sys-fold",
        source = { domain = "thread", thread_id = th.id },
        dedupe_key = "sys-resync-rej",
      }))
      assert(thread.send(th.id, { text = "fu-with-sys" }))
      assert(#th.queue.follow_up == 1 and th.queue.follow_up[1].folded_system_ids ~= nil)

      th.composer_draft = "keep-editable"
      local s_res, s_err = thread.send(th.id, {
        text = "steer-will-reject",
        comment_ids = { "C-SteerRej" },
        comment_dispatches = { { id = "C-SteerRej", mode = "initial", prev_text = "" } },
      }, { steer = true })

      assert(s_res == nil and tostring(s_err):find("steer denied", 1, true))
      assert(th.composer_draft == "keep-editable")
      assert(#rolled_ids == 0, "synchronously rejected steer must not trigger comment rollback")
      assert(vim.deep_equal(steer_outcomes, { "rejected" }))
      assert(#rejected_events == 1)
      assert(#th.queue.steering == 0 and #th.queue.follow_up == 1)
      assert(thread.abort(th.id))
    end)
  end
)

test("steer resync acceptance emits prompt_accepted and accepted delivery outcome", function()
  helpers.with_workspace({ prefix = "th-steer-resync-accept" }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "SteerResyncAccept" }))

    local steer_outcomes = {}
    local accepted_events = {}
    thread.on_delivery_outcome(function(_, ev)
      if ev.lane == "steering" then
        table.insert(steer_outcomes, ev.outcome)
      end
    end)
    thread.on_event(function(ev)
      if ev.thread_id == th.id and ev.type == "prompt_accepted" and ev.lane == "steering" then
        table.insert(accepted_events, ev)
      end
    end)

    assert(thread.send(th.id, "HOLD:resync-acc"))
    assert(thread.enqueue_system(th.id, {
      kind = "notice",
      text = "sys-fold-acc",
      source = { domain = "thread", thread_id = th.id },
      dedupe_key = "sys-resync-acc",
    }))
    assert(thread.send(th.id, { text = "fu-with-sys" }))

    local s_res = assert(thread.send(th.id, { text = "steer-accepted" }, { steer = true }))
    assert(s_res.accepted == true and s_res.status == "queued")
    assert(vim.deep_equal(steer_outcomes, { "accepted" }))
    assert(#accepted_events == 1 and accepted_events[1].delivery_id == s_res.delivery_id)
    assert(thread.abort(th.id))
  end)
end)

test(
  "remove_queue_item deletes live item and rolls back comment, rework, and plan without draft",
  function()
    helpers.with_workspace({
      prefix = "th-remove-queue-item",
      trace_log = true,
      reply_rules = {
        rules = {
          { contains = "first-comment-turn", reply = "[C-2] first reply" },
          { contains = "active-hold", delay_ms = 2000, reply = "hold-done" },
          { contains = "keep-follow", reply = "keep-done" },
        },
      },
    }, function(ctx)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")

      local img_draft = ctx.repo .. "/draft.png"
      local img_rm = ctx.repo .. "/rm.png"
      write_binary(img_draft, SAMPLE_PNG)
      write_binary(img_rm, SAMPLE_PNG)

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "RemoveQueueItem" }))

      -- Seed an initial comment and a second comment that already has an archived reply.
      local c_init = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "app.lua",
        side = "modified",
        start_line = 1,
        end_line = 1,
        text = "Initial comment to remove",
      }))
      local c_fu = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "app.lua",
        side = "modified",
        start_line = 2,
        end_line = 2,
        text = "first-comment-turn",
      }))
      assert(comments.send_comments({
        ws_id = ctx.ws.id,
        target_thread_id = th.id,
        comment_ids = { c_fu.id },
        notify = false,
      }))
      helpers.wait_for(function()
        local cur = comments.get(c_fu.id, ctx.ws.id)
        return (th.status == "idle" or th.status == "unread") and cur and #cur.messages == 2
      end, 4000, "initial comment turn should archive agent reply")
      assert(comments.set_follow_up(c_fu.id, "Follow-up to remove", ctx.ws.id))

      -- Seed a ReviewRun with an open finding and a Plan with an actionable item.
      local rev_run = assert(review.create_review_run({
        ws_id = ctx.ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
      }))
      local landed = assert(review.land_findings(rev_run.review_run_id, {
        {
          axis = "standards",
          severity = "must_fix",
          file = "app.lua",
          range = { start_line = 1, end_line = 1 },
          summary = "Rework to remove",
          evidence = { kind = "file_line", ref = "app.lua:1", text = "local a = 1" },
        },
      }, { ws_id = ctx.ws.id }))
      local finding = assert(landed.findings[1])

      local plan = thread.new_plan({
        goal = "Ship queue ops",
        items = { { id = "p1", title = "Step 1", status = "in_progress" } },
      })
      assert(thread.set_plan(th.id, plan))

      th.composer_draft = "existing-draft"
      th.composer_refs = { "ref:existing" }
      assert(thread.attach_image(th.id, img_draft))

      assert(thread.send(th.id, "active-hold"))
      local sys_item = assert(thread.enqueue_system(th.id, {
        kind = "notice",
        text = "sys-once-remove",
        source = { domain = "thread", thread_id = th.id },
        dedupe_key = "sys-remove-once",
      }))

      -- Queue initial comment, follow-up comment, rework, plan nudge, and survivor.
      assert(comments.send_comments({
        ws_id = ctx.ws.id,
        target_thread_id = th.id,
        comment_ids = { c_init.id },
        steer = true,
        notify = false,
      }))
      local steer_item_id = th.queue.steering[1].id

      assert(comments.send_comments({
        ws_id = ctx.ws.id,
        target_thread_id = th.id,
        comment_ids = { c_fu.id },
        notify = false,
      }))
      local fu_comment_id = th.queue.follow_up[1].id

      local rw = assert(review.route_rework(ctx.ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { finding.finding_id },
      }))
      local nudge = assert(thread.nudge_plan(th.id, { item_id = "p1" }))
      local q_att = assert(thread.send(th.id, {
        text = "remove-with-att",
        refs = { "ref:drop" },
        attachments = { img_rm },
      }))
      assert(thread.send(th.id, { text = "keep-follow" }))

      -- Remove each queued business item across both lanes without modifying Composer draft.
      local rm_steer = assert(thread.remove_queue_item(th.id, "steering", steer_item_id))
      assert(rm_steer.status == "removed" and rm_steer.id == steer_item_id)
      assert(rm_steer.item.id == steer_item_id and rm_steer.refilled_draft == false)
      local c_init_after = assert(comments.get(c_init.id, ctx.ws.id))
      assert(c_init_after.persisted == "draft" and c_init_after.queued == false)

      local rm_fu = assert(thread.remove_queue_item(th.id, "follow_up", fu_comment_id))
      assert(rm_fu.status == "removed" and rm_fu.refilled_draft == false)
      local c_fu_after = assert(comments.get(c_fu.id, ctx.ws.id))
      assert(
        c_fu_after.persisted == "sent"
          and c_fu_after.draft_follow_up == "Follow-up to remove"
          and #c_fu_after.messages == 2
          and c_fu_after.messages[2].role == "agent"
      )

      local rm_rw = assert(thread.remove_queue_item(th.id, "follow_up", rw.send_result.item.id))
      assert(rm_rw.delivery_id == rw.delivery_id and rm_rw.refilled_draft == false)
      local run_after = assert(review.get_review_run(rev_run.review_run_id, ctx.ws.id))
      assert(run_after.rework_delivery_id == nil and run_after.rework_status == nil)
      local rw_hist = review.get_rework_dispatches(ctx.ws.id, rev_run.review_run_id)
      assert(#rw_hist == 1 and rw_hist[1].status == "withdrawn")

      local rm_nudge =
        assert(thread.remove_queue_item(th.id, "follow_up", nudge.send_result.item.id))
      assert(rm_nudge.delivery_id == nudge.delivery_id and rm_nudge.refilled_draft == false)
      assert(thread.get_plan_dispatch(th.id) == nil)
      local p_hist = assert(thread.get_plan_dispatches(th.id))
      assert(#p_hist == 1 and p_hist[1].status == "withdrawn")

      local rm_att = assert(thread.remove_queue_item(th.id, "follow_up", q_att.item.id))
      assert(rm_att.item.attachments[1].name == "rm.png")

      -- Composer draft, refs, and attachments must remain completely untouched.
      assert(th.composer_draft == "existing-draft")
      assert(vim.deep_equal(th.composer_refs, { "ref:existing" }))
      assert(#th.draft_attachments == 1 and th.draft_attachments[1].name == "draft.png")

      -- Surviving follow-up executes and delivers system queue exactly once.
      helpers.wait_for(function()
        return (th.status == "idle" or th.status == "unread")
          and sys_item.delivered == true
          and #th.queue.follow_up == 0
      end, 5000, "surviving follow-up should finish and deliver system item once")

      local trace = helpers.read_jsonl(ctx.trace_log)
      local sys_turns = 0
      for _, rec in ipairs(trace) do
        if rec.kind == "turn" and tostring(rec.message):find("sys-remove-once", 1, true) then
          sys_turns = sys_turns + 1
        end
      end
      assert(sys_turns == 1, "system item must be delivered exactly once")
    end)
  end
)

test(
  "clear_user_queue clears confirmed items without draft refill and reports partial/unknown",
  function()
    helpers.with_workspace({
      prefix = "th-clear-user-queue",
      trace_log = true,
      reply_rules = {
        command_faults = {
          clear_queue = {
            { action = "accept" },
            {
              action = "accept",
              rewrite_removed = {
                steering = {},
                followUp = { "rewritten-mismatch", "partial-ok" },
              },
            },
            {
              action = "accept",
              rewrite_removed = {
                steering = {},
                followUp = { "completely-unknown" },
              },
            },
          },
        },
      },
    }, function(ctx)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ClearUserQueue" }))
      local c1 = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "app.lua",
        side = "modified",
        start_line = 1,
        end_line = 1,
        text = "Comment cleared by D",
      }))
      local rev_run = assert(review.create_review_run({
        ws_id = ctx.ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
      }))
      local landed = assert(review.land_findings(rev_run.review_run_id, {
        {
          axis = "standards",
          severity = "must_fix",
          file = "app.lua",
          range = { start_line = 1, end_line = 1 },
          summary = "Rework cleared by D",
          evidence = { kind = "file_line", ref = "app.lua:1", text = "local a = 1" },
        },
      }, { ws_id = ctx.ws.id }))
      local finding = assert(landed.findings[1])

      th.composer_draft = "keep-composer"
      assert(thread.send(th.id, "HOLD:clear-all"))
      local sys_item = assert(thread.enqueue_system(th.id, {
        kind = "notice",
        text = "sys-survives-clear",
        source = { domain = "thread", thread_id = th.id },
        dedupe_key = "sys-clear-keep",
      }))

      assert(comments.send_comments({
        ws_id = ctx.ws.id,
        target_thread_id = th.id,
        comment_ids = { c1.id },
        steer = true,
        notify = false,
      }))
      local rw = assert(review.route_rework(ctx.ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { finding.finding_id },
      }))
      local q_extra = assert(thread.send(th.id, { text = "extra-follow" }))

      -- 1) Full clear across both lanes without refilling Composer draft.
      local res = assert(thread.clear_user_queue(th.id))
      assert(
        res.ok == true and res.status == "cleared" and res.count == 3 and res.removed_count == 3
      )
      assert(res.refilled_draft == false and #res.remaining_ids == 0 and #res.unknown_ids == 0)
      assert(#res.removed_ids == 3 and #res.delivery_ids == 3)
      assert(vim.deep_equal(res.comment_ids, { c1.id }))
      assert(vim.deep_equal(res.rework_ids, { rev_run.review_run_id }))
      assert(q_extra.item.phase == "drained")
      assert(#th.queue.steering == 0 and #th.queue.follow_up == 0)
      assert(#th.queue.system == 1 and sys_item.delivered == false)
      assert(th.composer_draft == "keep-composer")
      assert(assert(comments.get(c1.id, ctx.ws.id)).persisted == "draft")
      assert(
        assert(review.get_review_run(rev_run.review_run_id, ctx.ws.id)).rework_delivery_id == nil
      )
      assert(rw.delivery_id ~= nil)

      -- 2) Partial success: clear confirmed item only, list remaining unknown item without replay.
      local q_unk = assert(thread.send(th.id, { text = "partial-unk" }))
      local q_ok = assert(thread.send(th.id, { text = "partial-ok" }))
      local pres = assert(thread.clear_user_queue(th.id))
      assert(pres.ok == false and pres.partial == true and pres.status == "partial")
      assert(pres.count == 1 and vim.deep_equal(pres.removed_ids, { q_ok.item.id }))
      assert(vim.deep_equal(pres.remaining_ids, { q_unk.item.id }))
      assert(vim.deep_equal(pres.unknown_ids, { q_unk.item.id }))
      assert(#th.queue.follow_up == 1 and th.queue.follow_up[1].id == q_unk.item.id)
      assert(th.queue.follow_up[1].phase == "unknown")
      assert(th.composer_draft == "keep-composer")

      -- 3) All-unknown outcome: returns nil + error + detail without false success or replay.
      local ures, uerr, udetail = thread.clear_user_queue(th.id)
      assert(ures == nil and type(uerr) == "string" and uerr:find("unknown", 1, true))
      assert(udetail and udetail.ok == false and udetail.status == "unknown")
      assert(vim.deep_equal(udetail.remaining_ids, { q_unk.item.id }))
      assert(#th.queue.follow_up == 1 and th.queue.follow_up[1].id == q_unk.item.id)

      local trace = helpers.read_jsonl(ctx.trace_log)
      local sent_unk = 0
      for _, rec in ipairs(trace) do
        if
          rec.kind == "command"
          and rec.type == "follow_up"
          and tostring(rec.message):find("partial-unk", 1, true)
        then
          sent_unk = sent_unk + 1
        end
      end
      assert(sent_unk == 1, "uncertain item must never be blindly replayed")
      assert(thread.abort(th.id))
    end)
  end
)

test(
  "reroute_queue_item moves across lanes keeping delivery_id, attachments, refs, and single system",
  function()
    helpers.with_workspace({
      prefix = "th-reroute-both-lanes",
      trace_log = true,
      reply_rules = {
        steering_mode = "one-at-a-time",
        follow_up_mode = "one-at-a-time",
        rules = {
          { contains = "active-hold", delay_ms = 1800, reply = "hold-done" },
          { contains = "Comment reroute text", reply = "[C-1] comment reply after reroute" },
          { contains = "Rework requested", reply = "rework applied after reroute" },
          { contains = "demoted-steer", reply = "demoted-done" },
        },
      },
    }, function(ctx)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")

      local img_s = ctx.repo .. "/steer.png"
      write_binary(img_s, SAMPLE_PNG)

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "RerouteBothLanes" }))
      local c1 = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "app.lua",
        side = "modified",
        start_line = 1,
        end_line = 1,
        text = "Comment reroute text",
      }))
      local rev_run = assert(review.create_review_run({
        ws_id = ctx.ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
      }))
      local landed = assert(review.land_findings(rev_run.review_run_id, {
        {
          axis = "standards",
          severity = "must_fix",
          file = "app.lua",
          range = { start_line = 1, end_line = 1 },
          summary = "Reroute rework finding",
          evidence = { kind = "file_line", ref = "app.lua:1", text = "local a = 1" },
        },
      }, { ws_id = ctx.ws.id }))
      local finding = assert(landed.findings[1])

      th.composer_draft = "keep-draft"
      assert(thread.send(th.id, "active-hold"))
      local sys_item = assert(thread.enqueue_system(th.id, {
        kind = "background_result",
        text = "bg-reroute-ok",
        source = { domain = "background", task_id = "bg-rr" },
        dedupe_key = "sys-reroute-once",
      }))

      -- Queue: steer=[demoted-steer], follow_up=[comment, rework]
      local q_s = assert(thread.send(th.id, {
        text = "demoted-steer",
        refs = { "app.lua:1" },
        attachments = { img_s },
        dedupe_key = "dk-demote",
      }, { steer = true }))
      assert(comments.send_comments({
        ws_id = ctx.ws.id,
        target_thread_id = th.id,
        comment_ids = { c1.id },
        notify = false,
      }))
      local comment_item = th.queue.follow_up[1]
      local comment_delivery_id = comment_item.delivery_id
      local rw = assert(review.route_rework(ctx.ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { finding.finding_id },
      }))
      local rework_item = rw.send_result.item

      -- 1) Move steer -> end of follow_up.
      local m1 = assert(thread.reroute_queue_item(th.id, "steering", q_s.item.id))
      assert(m1.ok == true and m1.status == "rerouted")
      assert(m1.from_lane == "steering" and m1.to_lane == "follow_up")
      assert(m1.id == q_s.item.id and m1.delivery_id == q_s.delivery_id)
      assert(#th.queue.steering == 0 and #th.queue.follow_up == 3)
      assert(th.queue.follow_up[3].id == q_s.item.id)
      assert(th.queue.follow_up[3].dedupe_key == "dk-demote")
      assert(vim.deep_equal(th.queue.follow_up[3].refs, { "app.lua:1" }))
      assert(th.queue.follow_up[3].attachments[1].name == "steer.png")

      -- 2) Move rework from follow_up -> steering (must execute first, preserving delivery_id).
      local m2 = assert(thread.reroute_queue_item(th.id, "follow_up", rework_item.id))
      assert(m2.ok == true and m2.from_lane == "follow_up" and m2.to_lane == "steering")
      assert(m2.id == rework_item.id and m2.delivery_id == rw.delivery_id)
      assert(#th.queue.steering == 1 and th.queue.steering[1].id == rework_item.id)
      assert(#th.queue.follow_up == 2 and th.queue.follow_up[1].id == comment_item.id)
      assert(th.queue.follow_up[2].id == q_s.item.id)

      -- Business state must NOT roll back on reroute.
      assert(th.composer_draft == "keep-draft")
      local c_mid = assert(comments.get(c1.id, ctx.ws.id))
      assert(c_mid.persisted == "sent" and c_mid.queued == true)
      local r_mid = assert(review.get_review_run(rev_run.review_run_id, ctx.ws.id))
      assert(r_mid.rework_delivery_id == rw.delivery_id and r_mid.rework_status == "queued")
      assert(comment_item.delivery_id == comment_delivery_id)

      -- Wait for all turns and verify remote execution order and single system delivery.
      helpers.wait_for(function()
        return (th.status == "idle" or th.status == "unread")
          and #th.queue.steering == 0
          and #th.queue.follow_up == 0
      end, 8000, "all rerouted items should execute in updated lane order")

      assert(sys_item.delivered == true)
      local c_done = assert(comments.get(c1.id, ctx.ws.id))
      assert(
        #c_done.messages == 2
          and c_done.messages[2].text:find("comment reply after reroute", 1, true)
      )
      local r_done = assert(review.get_review_run(rev_run.review_run_id, ctx.ws.id))
      assert(r_done.rework_status == "consumed")

      local trace = helpers.read_jsonl(ctx.trace_log)
      local turns = {}
      local sys_turns = 0
      for _, rec in ipairs(trace) do
        if rec.kind == "turn" then
          table.insert(turns, rec)
          if tostring(rec.message):find("sys-reroute-once", 1, true) then
            sys_turns = sys_turns + 1
          end
        end
      end
      assert(#turns == 4, "expected 4 executed turns, got " .. #turns)
      assert(
        turns[2].message:find("Rework requested", 1, true),
        "rerouted steer rework must run 2nd"
      )
      assert(
        turns[3].message:find("Comment reroute text", 1, true),
        "remaining follow-up comment must run 3rd"
      )
      assert(
        turns[4].message:find("demoted-steer", 1, true),
        "demoted steer moved to end of follow-up must run 4th"
      )
      local demoted_msg = nil
      for _, msg in ipairs(th.messages) do
        if msg.role == "user" and tostring(msg.text):find("demoted-steer", 1, true) then
          demoted_msg = msg
        end
      end
      assert(
        demoted_msg ~= nil
          and demoted_msg.images
          and #demoted_msg.images == 1
          and demoted_msg.images[1].mime_type == "image/png",
        "rerouted item must execute with its image attachment intact"
      )
      assert(sys_turns == 1, "system item must be delivered exactly once after reroutes")
    end)
  end
)

test(
  "queue remove, clear, and reroute refuse ambiguous duplicate text with distinct attachments",
  function()
    helpers.with_workspace({
      prefix = "th-queue-ops-ambig",
      reply_rules = {
        command_faults = {
          clear_queue = {
            {
              action = "accept",
              rewrite_removed = {
                steering = {},
                followUp = { "same text" },
              },
            },
          },
        },
      },
    }, function(ctx)
      local thread = require("pide.thread")

      local img1 = ctx.repo .. "/i1.png"
      local img2 = ctx.repo .. "/i2.png"
      write_binary(img1, SAMPLE_PNG)
      write_binary(img2, SAMPLE_PNG)

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "QueueAmbig" }))
      assert(thread.send(th.id, "HOLD:ambig-ops"))
      local q1 = assert(thread.send(th.id, { text = "same text", attachments = { img1 } }))
      local q2 = assert(thread.send(th.id, { text = "same text", attachments = { img2 } }))

      -- Same-lane identical text with distinct attachments: remove & reroute refuse pre-flight.
      local rm_amb, rm_err = thread.remove_queue_item(th.id, "follow_up", q1.item.id)
      assert(rm_amb == nil and tostring(rm_err):find("ambiguous", 1, true))
      local rr_amb, rr_err = thread.reroute_queue_item(th.id, "follow_up", q2.item.id)
      assert(rr_amb == nil and tostring(rr_err):find("ambiguous", 1, true))

      -- Partial removal of identical text + distinct attachments marks both unknown, no rollback.
      local cl_res, cl_err, cl_detail = thread.clear_user_queue(th.id)
      assert(cl_res == nil and tostring(cl_err):find("unknown", 1, true))
      assert(cl_detail and #cl_detail.unknown_ids == 2 and #th.queue.follow_up == 2)
      assert(thread.abort(th.id))
    end)
  end
)

test(
  "queue remove, clear, and reroute isolate historical items and handle offline live items",
  function()
    helpers.with_workspace({
      prefix = "th-queue-ops-offline-hist",
    }, function(ctx)
      local pide = require("pide")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "QueueOfflineHist" }))
      assert(thread.send(th.id, "HOLD:hist-seed"))
      assert(thread.send(th.id, { text = "hist-one" }))
      assert(thread.send(th.id, { text = "hist-two" }))

      local cur_ws = workspace.current()
      if cur_ws and cur_ws.store then
        cur_ws.store:close()
      end
      helpers.reset_all_modules()
      pide.setup({ agent = { command = ctx.cmd } })
      local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
      local restored = assert(thread.restore_workspace(ws2))
      local th2 = assert(restored[1])
      assert(#th2.historical_queue == 2)
      local hist_id = th2.historical_queue[1].id

      -- Offline operations on historical items must be rejected without mutating historical_queue.
      local h_rm, h_rm_err = thread.remove_queue_item(th2.id, "follow_up", hist_id)
      assert(h_rm == nil and tostring(h_rm_err):find("historical", 1, true))
      local h_rr, h_rr_err = thread.reroute_queue_item(th2.id, "follow_up", hist_id)
      assert(h_rr == nil and tostring(h_rr_err):find("historical", 1, true))
      local h_cl = assert(thread.clear_user_queue(th2.id))
      assert(h_cl.count == 0 and #th2.historical_queue == 2)

      -- Offline local live items coexist safely with historical_queue.
      table.insert(th2.queue.follow_up, {
        id = "q90",
        lane = "follow_up",
        text = "offline-move",
        phase = "queued",
      })
      table.insert(th2.queue.follow_up, {
        id = "q91",
        lane = "follow_up",
        text = "offline-rm",
        phase = "queued",
      })
      local off_rr = assert(thread.reroute_queue_item(th2.id, "follow_up", "q90"))
      assert(off_rr.to_lane == "steering" and #th2.queue.steering == 1)
      local off_rm = assert(thread.remove_queue_item(th2.id, "follow_up", "q91"))
      assert(off_rm.id == "q91" and #th2.queue.follow_up == 0)
      local off_cl = assert(thread.clear_user_queue(th2.id))
      assert(off_cl.count == 1 and #th2.queue.steering == 0 and #th2.historical_queue == 2)
    end)
  end
)

test("queue reroute and remove update remote queue during needs_input before resume", function()
  helpers.with_workspace({
    prefix = "th-queue-ops-needs-input",
    reply_rules = {
      rules = {
        { contains = "prep-ni", delay_ms = 300, reply = "prep-done" },
        { contains = "ni-first", reply = "ni-first-done" },
        { contains = "ni-second", reply = "ni-second-done" },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "QueueNeedsInput" }))
    assert(thread.send(th.id, "prep-ni"))
    assert(thread.send(th.id, "NEEDS_INPUT:confirm"))
    local q_ni1 = assert(thread.send(th.id, "ni-first"))
    local q_ni2 = assert(thread.send(th.id, "ni-second"))
    helpers.wait_for(function()
      return th.status == "needs_input" and #th.queue.follow_up == 2
    end, 4000, "thread should pause at needs_input with 2 queued follow-ups")

    local ni_rr = assert(thread.reroute_queue_item(th.id, "follow_up", q_ni2.item.id))
    assert(ni_rr.to_lane == "steering" and #th.queue.steering == 1 and #th.queue.follow_up == 1)
    local ni_rm = assert(thread.remove_queue_item(th.id, "follow_up", q_ni1.item.id))
    assert(ni_rm.id == q_ni1.item.id and #th.queue.follow_up == 0)

    assert(thread.extension_ui_response(th.id, { confirmed = true }))
    helpers.wait_for(function()
      return th.status == "idle" and #th.queue.steering == 0
    end, 5000, "needs_input resume should execute rerouted steer item")

    local saw_second, saw_first = false, false
    for _, msg in ipairs(th.messages) do
      if msg.role == "assistant" and msg.text == "ni-second-done" then
        saw_second = true
      elseif msg.role == "assistant" and msg.text == "ni-first-done" then
        saw_first = true
      end
    end
    assert(
      saw_second and not saw_first,
      "only rerouted ni-second should run after removing ni-first"
    )
  end)
end)

test("stop refills Composer draft only with confirmed-unconsumed live user items", function()
  helpers.with_workspace({
    prefix = "th-stop-confirmed-only",
    reply_rules = {
      command_faults = {
        clear_queue = {
          {
            action = "accept",
            rewrite_removed = {
              steering = {},
              followUp = { "stop-confirmed", "mismatch-stop" },
            },
          },
        },
      },
    },
  }, function(ctx)
    local pide = require("pide")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local th1 = assert(thread.create({ ws_id = ctx.ws.id, title = "StopConfirmed" }))
    assert(thread.send(th1.id, "HOLD:seed-hist"))
    assert(thread.send(th1.id, "hist-never-refill"))

    local cur_ws = workspace.current()
    if cur_ws and cur_ws.store then
      cur_ws.store:close()
    end
    helpers.reset_all_modules()
    pide.setup({ agent = { command = ctx.cmd } })
    local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
    local restored = assert(thread.restore_workspace(ws2))
    local th = assert(restored[1])
    assert(#th.historical_queue == 1)

    assert(thread.send(th.id, "HOLD:stop-phase"))
    assert(thread.send(th.id, "stop-confirmed"))
    local q_stop_unk = assert(thread.send(th.id, "stop-unknown"))
    local s_res = assert(thread.stop(th.id))
    assert(s_res.count == 1)
    assert(th.composer_draft == "stop-confirmed")
    assert(not th.composer_draft:find("stop-unknown", 1, true))
    assert(not th.composer_draft:find("hist-never-refill", 1, true))
    assert(#th.queue.follow_up == 1 and th.queue.follow_up[1].id == q_stop_unk.item.id)
    assert(th.queue.follow_up[1].phase == "unknown")
    assert(#th.historical_queue == 1)
  end)
end)

test("compact refills Composer draft only with confirmed-unconsumed live user items", function()
  helpers.with_workspace({
    prefix = "th-compact-confirmed-only",
    reply_rules = {
      command_faults = {
        clear_queue = {
          {
            action = "accept",
            rewrite_removed = {
              steering = {},
              followUp = { "compact-confirmed", "mismatch-compact" },
            },
          },
        },
      },
    },
  }, function(ctx)
    local pide = require("pide")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local th1 = assert(thread.create({ ws_id = ctx.ws.id, title = "CompactConfirmed" }))
    assert(thread.send(th1.id, "HOLD:seed-hist"))
    assert(thread.send(th1.id, "hist-never-refill"))

    local cur_ws = workspace.current()
    if cur_ws and cur_ws.store then
      cur_ws.store:close()
    end
    helpers.reset_all_modules()
    pide.setup({ agent = { command = ctx.cmd } })
    local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
    local restored = assert(thread.restore_workspace(ws2))
    local th = assert(restored[1])
    assert(#th.historical_queue == 1)

    assert(thread.send(th.id, "HOLD:compact-phase"))
    assert(thread.send(th.id, "compact-confirmed"))
    local q_cmp_unk = assert(thread.send(th.id, "compact-unknown"))
    local c_res = assert(thread.compact(th.id))
    assert(c_res.compacted == true and c_res.rolled.count == 1)
    assert(th.composer_draft == "compact-confirmed")
    assert(not th.composer_draft:find("compact-unknown", 1, true))
    assert(not th.composer_draft:find("hist-never-refill", 1, true))
    assert(#th.queue.follow_up == 1 and th.queue.follow_up[1].id == q_cmp_unk.item.id)
    assert(th.queue.follow_up[1].phase == "unknown")
    assert(#th.historical_queue == 1)
  end)
end)

test(
  "thread.rename validates input, enforces read-only, rolls back write failure, and persists",
  function()
    with_workspace("th-rename", function(ws, repo)
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local th = assert(thread.create({ ws_id = ws.id, title = "Initial Title" }))
      assert(thread.send(th.id, "hello rename"))
      assert(vim.wait(3000, function()
        return th.status == "idle" and #th.messages >= 2
      end))
      local orig_id = th.id
      local orig_session = th.session_file
      assert(orig_session ~= nil and vim.fn.filereadable(orig_session) == 1)

      local events = {}
      thread.on_event(function(ev)
        if ev.type == "thread_renamed" then
          table.insert(events, ev)
        end
      end)

      local empty_ok, empty_err = thread.rename(th.id, "   \n  ")
      assert(empty_ok == nil and tostring(empty_err):find("empty", 1, true))
      assert(th.title == "Initial Title" and #events == 0)

      ws.store.read_only = true
      local ro_ok, ro_err = thread.rename(th.id, "Blocked Title")
      ws.store.read_only = false
      assert(ro_ok == nil and ro_err == "read_only")
      assert(th.title == "Initial Title" and #events == 0)

      local orig_write = ws.store.write_json
      ws.store.write_json = function()
        return false, "disk full"
      end
      local fail_ok, fail_err = thread.rename(th.id, "Rollback Title")
      ws.store.write_json = orig_write
      assert(fail_ok == nil and tostring(fail_err):find("disk full", 1, true))
      assert(th.title == "Initial Title" and #events == 0)

      local renamed = assert(thread.rename(th.id, "  Renamed Auth  "))
      assert(renamed.title == "Renamed Auth")
      assert(renamed.id == orig_id and renamed.session_file == orig_session)
      assert(
        #events == 1
          and events[1].old_title == "Initial Title"
          and events[1].title == "Renamed Auth"
      )

      helpers.reset_all_modules()
      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      assert(thread.restore_workspace(ws2))
      local restored = assert(thread.get(orig_id))
      assert(restored.title == "Renamed Auth")
      assert(restored.session_file == orig_session)
    end)
  end
)

test(
  "idle thread.delete guards read-only and write-failure, skips stop RPCs, and preserves JSONL",
  function()
    helpers.with_workspace({
      prefix = "th-delete-idle-guards",
      trace_log = true,
    }, function(ctx)
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local t_idle = assert(thread.create({ ws_id = ctx.ws.id, title = "IdleThread" }))
      assert(thread.send(t_idle.id, "idle turn"))
      assert(vim.wait(3000, function()
        return t_idle.status == "idle" and #t_idle.messages >= 2
      end))
      local idle_session = assert(t_idle.session_file)
      assert(vim.fn.filereadable(idle_session) == 1)

      t_idle.historical_queue = {
        {
          id = "q1",
          lane = "follow_up",
          text = "old snapshot",
          historical = true,
          status = "incomplete",
        },
      }

      local deleted_events = {}
      thread.on_event(function(ev)
        if ev.type == "thread_deleted" then
          table.insert(deleted_events, ev)
        end
      end)

      ctx.ws.store.read_only = true
      local ro_del, ro_err = thread.delete(t_idle.id)
      ctx.ws.store.read_only = false
      assert(ro_del == nil and ro_err == "read_only" and thread.get(t_idle.id) ~= nil)

      local orig_write = ctx.ws.store.write_json
      ctx.ws.store.write_json = function()
        return false, "io error"
      end
      local wf_del, wf_err = thread.delete(t_idle.id)
      ctx.ws.store.write_json = orig_write
      assert(wf_del == nil and tostring(wf_err):find("io error", 1, true))
      assert(thread.get(t_idle.id) ~= nil and #deleted_events == 0)

      local trace_before_idle_del = #helpers.read_jsonl(ctx.trace_log)
      local idle_meta = assert(thread.delete(t_idle.id))
      assert(idle_meta.id == t_idle.id and thread.get(t_idle.id) == nil)
      assert(#deleted_events == 1 and deleted_events[1].thread_id == t_idle.id)
      assert(vim.fn.filereadable(idle_session) == 1, "JSONL session file must be preserved")
      local trace_after_idle_del = helpers.read_jsonl(ctx.trace_log)
      for i = trace_before_idle_del + 1, #trace_after_idle_del do
        local rec = trace_after_idle_del[i]
        assert(
          not (rec.kind == "command" and (rec.type == "abort" or rec.type == "clear_queue")),
          "idle delete must not send abort or clear_queue RPC"
        )
      end

      helpers.reset_all_modules()
      local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
      assert(thread.restore_workspace(ws2))
      assert(#thread.list(ws2.id) == 0)
      assert(vim.fn.filereadable(idle_session) == 1)
    end)
  end
)

test(
  "thread.delete blocks running, needs_input, stop failure, and bound runs until cleanly stopped",
  function()
    helpers.with_workspace({
      prefix = "th-delete-active-guards",
      reply_rules = {
        command_faults = {
          clear_queue = {
            { action = "reject", error = "queue busy" },
          },
        },
      },
    }, function(ctx)
      local thread = require("pide.thread")

      local t_run = assert(thread.create({ ws_id = ctx.ws.id, title = "RunningThread" }))
      assert(thread.send(t_run.id, "HOLD:del-guard"))
      assert(thread.send(t_run.id, "queued prompt"))

      local run_del, run_err = thread.delete(t_run.id)
      assert(run_del == nil and tostring(run_err):find("stop", 1, true))
      assert(thread.get(t_run.id) ~= nil)

      local s_fail = assert(thread.stop(t_run.id))
      assert(s_fail.queue_clear_failed == true)
      local post_fail_del, post_fail_err = thread.delete(t_run.id)
      assert(post_fail_del == nil and tostring(post_fail_err):find("stop", 1, true))
      assert(thread.get(t_run.id) ~= nil)

      local s_ok = assert(thread.stop(t_run.id))
      assert(s_ok.queue_clear_failed ~= true)
      local run_session = t_run.session_file
      assert(thread.delete(t_run.id))
      assert(thread.get(t_run.id) == nil)
      assert(run_session == nil or vim.fn.filereadable(run_session) == 1)

      local t_ui = assert(thread.create({ ws_id = ctx.ws.id, title = "NeedsInputThread" }))
      assert(thread.send(t_ui.id, "NEEDS_INPUT:confirm"))
      assert(vim.wait(3000, function()
        return t_ui.status == "needs_input"
      end))
      local ui_del, ui_err = thread.delete(t_ui.id)
      assert(ui_del == nil and tostring(ui_err):find("stop", 1, true))
      local ui_s1 = assert(thread.stop(t_ui.id))
      assert(ui_s1.queue_clear_failed == true)
      assert(
        thread.delete(t_ui.id) == nil,
        "unconfirmed stop clear must still reject delete even without local queue"
      )
      local ui_s2 = assert(thread.stop(t_ui.id))
      assert(ui_s2.queue_clear_failed ~= true)
      assert(thread.delete(t_ui.id))

      local t_bound = assert(thread.create({ ws_id = ctx.ws.id, title = "BoundThread" }))
      assert(thread.bind_run("run-del-1", t_bound.id))
      local b_del, b_err = thread.delete(t_bound.id)
      assert(b_del == nil and tostring(b_err):find("stop", 1, true))
      assert(thread.unbind_run("run-del-1"))
      assert(thread.delete(t_bound.id))
    end)
  end
)

local function is_valid_utf8(s)
  local i, len = 1, #s
  while i <= len do
    local b1 = s:byte(i)
    if b1 < 0x80 then
      i = i + 1
    elseif b1 >= 0xC2 and b1 <= 0xDF then
      local b2 = s:byte(i + 1)
      if not b2 or b2 < 0x80 or b2 > 0xBF then
        return false
      end
      i = i + 2
    elseif b1 >= 0xE0 and b1 <= 0xEF then
      local b2, b3 = s:byte(i + 1), s:byte(i + 2)
      if not b2 or not b3 or b2 < 0x80 or b2 > 0xBF or b3 < 0x80 or b3 > 0xBF then
        return false
      end
      i = i + 3
    elseif b1 >= 0xF0 and b1 <= 0xF4 then
      local b2, b3, b4 = s:byte(i + 1), s:byte(i + 2), s:byte(i + 3)
      if
        not b2
        or not b3
        or not b4
        or b2 < 0x80
        or b2 > 0xBF
        or b3 < 0x80
        or b3 > 0xBF
        or b4 < 0x80
        or b4 > 0xBF
      then
        return false
      end
      i = i + 4
    else
      return false
    end
  end
  return true
end

test(
  "composer refs support file, unsaved buffer, diagnostics, and git diff with summary parity",
  function()
    with_workspace("th-ctx-four-kinds", function(ws, repo)
      local thread = require("pide.thread")

      vim.fn.writefile({ "local x = 1", "return x" }, repo .. "/lib.lua")
      vim.fn.writefile({ "initial", "changed line" }, repo .. "/app.lua")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/lib.lua"))
      local buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "local x = 999 -- unsaved", "return x" })
      assert(vim.bo[buf].modified == true)

      local th = assert(thread.create({ ws_id = ws.id, title = "CtxKinds" }))
      assert(thread.add_composer_ref(th.id, { kind = "file", ws_id = ws.id, path = "app.lua" }))
      assert(thread.add_composer_ref(th.id, {
        kind = "buffer",
        ws_id = ws.id,
        bufnr = buf,
        path = "lib.lua",
        modified = true,
        content = "local x = 999 -- unsaved\nreturn x",
      }))
      assert(thread.add_composer_ref(th.id, {
        kind = "diagnostics",
        ws_id = ws.id,
        diagnostics = {
          {
            path = "lib.lua",
            lnum = 1,
            col = 7,
            severity = vim.diagnostic.severity.ERROR,
            source = "lua_ls",
            message = "unused local x",
          },
        },
      }))
      assert(
        thread.add_composer_ref(th.id, { kind = "git_diff", ws_id = ws.id, scope = "working_tree" })
      )
      assert(#thread.composer_refs(th.id) == 4)

      local sent = assert(thread.send(th.id, "inspect all four", { consume_composer_refs = true }))
      assert(vim.wait(3000, function()
        return th.status == "idle"
      end))
      assert(#thread.composer_refs(th.id) == 0, "confirmed acceptance must clear draft refs")

      local snap = assert(sent.frozen_snapshot)
      assert(#snap.entries == 4)
      assert(snap.summary == sent.context_summary)
      assert(snap.context_block:find(snap.summary, 1, true), "wire block must embed exact summary")
      assert(snap.context_block:find("changed line", 1, true))
      assert(snap.context_block:find("local x = 999 -- unsaved", 1, true))
      assert(snap.summary:find("lib.lua [+]", 1, true))
      assert(snap.context_block:find("unused local x", 1, true))
      assert(snap.context_block:find("+changed line", 1, true))

      local wire_msg = assert(th.messages[1].text)
      assert(wire_msg:find(snap.summary, 1, true))
      assert(wire_msg:find("inspect all four", 1, true))
    end)
  end
)

test(
  "composer refs detect stale or deleted file and buffer and surface selection-to-send changes",
  function()
    with_workspace("th-ctx-stale-changed", function(ws, repo)
      local thread = require("pide.thread")

      vim.fn.writefile({ "gone soon" }, repo .. "/temp.lua")
      vim.fn.writefile({ "before edit" }, repo .. "/edit.lua")
      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/temp.lua"))
      local temp_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(temp_buf, 0, -1, false, { "unsaved temp" })

      local th = assert(thread.create({ ws_id = ws.id, title = "CtxStale" }))
      assert(thread.add_composer_ref(th.id, { kind = "file", ws_id = ws.id, path = "temp.lua" }))
      assert(thread.add_composer_ref(th.id, { kind = "file", ws_id = ws.id, path = "edit.lua" }))
      assert(thread.add_composer_ref(th.id, {
        kind = "buffer",
        ws_id = ws.id,
        bufnr = temp_buf,
        path = "temp.lua",
      }))

      assert(os.remove(repo .. "/temp.lua"))
      vim.fn.writefile({ "after edit on disk" }, repo .. "/edit.lua")
      vim.api.nvim_buf_delete(temp_buf, { force = true })

      local preview = assert(thread.preview_composer_context(th.id, { text = "check stale" }))
      assert(preview.stale_count == 2)
      assert(preview.changed_count == 1)
      assert(
        preview.entries[1].stale == true and preview.entries[1].reason:find("not found", 1, true)
      )
      assert(
        preview.entries[2].changed == true
          and preview.entries[2].content:find("after edit", 1, true)
      )
      assert(
        preview.entries[3].stale == true
          and preview.entries[3].reason:find("no longer exists", 1, true)
      )
      assert(preview.summary:find("stale:", 1, true) and preview.summary:find("changed", 1, true))
    end)
  end
)

test("composer refs enforce cross-workspace guard and exclude .git and .pide paths", function()
  with_workspace("th-ctx-cross-ws", function(ws1, repo1, run_dir)
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local ws2 = assert(workspace.create_managed({
      source_root = repo1,
      name = "other-ws",
      branch = "feat/other-ws",
      worktree_base = run_dir .. "/wt",
      silent = true,
    }))
    vim.fn.writefile({ "secret from ws2" }, ws2.root .. "/ws2.lua")

    local th1 = assert(thread.create({ ws_id = ws1.id, title = "Ws1Thread" }))

    local r1, err1 = thread.add_composer_ref(th1.id, {
      kind = "file",
      ws_id = ws2.id,
      path = "ws2.lua",
    })
    assert(r1 == nil and err1:find("different workspace", 1, true))

    local r2, err2 = thread.add_composer_ref(th1.id, {
      kind = "file",
      path = ws2.root .. "/ws2.lua",
    })
    assert(r2 == nil and err2:find("different workspace", 1, true))

    local r3, err3 = thread.add_composer_ref(th1.id, {
      kind = "file",
      ws_id = ws1.id,
      path = ".git/HEAD",
    })
    assert(r3 == nil and err3:find("excluded", 1, true))

    local r4, err4 = thread.add_composer_ref(th1.id, {
      kind = "file",
      ws_id = ws1.id,
      path = ".pide/threads.json",
    })
    assert(r4 == nil and err4:find("excluded", 1, true))

    local r5, err5 = thread.add_composer_ref(th1.id, {
      kind = "file",
      ws_id = ws1.id,
      path = "nested/.git/config",
    })
    assert(r5 == nil and err5:find("excluded", 1, true))

    local r6, err6 = thread.add_composer_ref(th1.id, {
      kind = "file",
      ws_id = ws1.id,
      path = "nested/.pide/state.json",
    })
    assert(r6 == nil and err6:find("excluded", 1, true))

    local th2 = assert(thread.create({ ws_id = ws2.id, title = "Ws2Thread" }))
    local r7, err7 = thread.add_composer_ref(th2.id, {
      kind = "file",
      ws_id = ws2.id,
      path = ".git",
    })
    assert(r7 == nil and err7:find("excluded", 1, true))

    -- Even if a cross-workspace ref is passed directly to send, snapshot freeze marks it invalid.
    local snap = assert(thread.preview_composer_context(th1.id, {
      text = "check",
      refs = { { kind = "file", ws_id = ws2.id, path = "ws2.lua", source_id = "file:ws2.lua" } },
    }))
    assert(snap.invalid_count == 1 and snap.total_bytes == 0)
    assert(not snap.body_text:find("secret from ws2", 1, true))
  end)
end)

test(
  "composer refs truncate on UTF-8 boundaries and enforce 4 KiB per-ref and 12 KiB total budgets",
  function()
    with_workspace("th-ctx-budget-utf8", function(ws, repo)
      local thread = require("pide.thread")
      local cc = thread.composer_context

      assert(cc.PER_REF_BUDGET_BYTES == 4096 and cc.TOTAL_BUDGET_BYTES == 12288)

      -- Two ASCII bytes + repeated 3-byte CJK chars lands mid-codepoint at byte 4096.
      local cjk_text = "ab" .. string.rep("中", 2000)
      local emoji_text = "x" .. string.rep("🚀", 1500)
      local big_ascii = string.rep("A", 5000)
      local extra_text = "must be omitted after 12 KiB"

      vim.fn.writefile({ cjk_text }, repo .. "/cjk.txt")
      vim.fn.writefile({ emoji_text }, repo .. "/emoji.txt")
      vim.fn.writefile({ big_ascii }, repo .. "/ascii.txt")
      vim.fn.writefile({ extra_text }, repo .. "/extra.txt")

      local th = assert(thread.create({ ws_id = ws.id, title = "CtxBudget" }))
      for _, fname in ipairs({ "cjk.txt", "emoji.txt", "ascii.txt", "extra.txt" }) do
        assert(thread.add_composer_ref(th.id, { kind = "file", ws_id = ws.id, path = fname }))
      end

      local snap = assert(thread.preview_composer_context(th.id, { text = "budget check" }))
      assert(#snap.entries == 4)
      assert(snap.entries[1].truncated == true and snap.entries[1].included_bytes <= 4096)
      assert(is_valid_utf8(snap.entries[1].content), "CJK truncation must preserve valid UTF-8")
      assert(snap.entries[2].truncated == true and snap.entries[2].included_bytes <= 4096)
      assert(is_valid_utf8(snap.entries[2].content), "emoji truncation must preserve valid UTF-8")
      assert(snap.entries[3].truncated == true and snap.entries[3].included_bytes <= 4096)
      assert(snap.total_bytes <= 12288)

      -- Ref 1 (4094 B) + Ref 2 (4093 B) + Ref 3 (4096 B) leaves 5 B for Ref 4.
      -- Add a 5th file to verify full omission when 0 B remain.
      vim.fn.writefile({ "fifth omitted file" }, repo .. "/fifth.txt")
      assert(thread.add_composer_ref(th.id, { kind = "file", ws_id = ws.id, path = "fifth.txt" }))
      local snap2 = assert(thread.preview_composer_context(th.id, { text = "budget check 2" }))
      assert(snap2.total_bytes == 12288)
      assert(snap2.omitted_count == 1 and snap2.entries[5].omitted == true)
      assert(snap2.entries[5].included_bytes == 0)
      assert(not snap2.body_text:find("fifth omitted file", 1, true))
      assert(snap2.summary:find("truncated", 1, true) and snap2.summary:find("omitted:", 1, true))
      assert(snap2.summary:find("12288/12288 B", 1, true))
    end)
  end
)

test(
  "queued context snapshot stays frozen across source mutation, reroute, and system-fold replay",
  function()
    with_workspace("th-ctx-freeze-reroute", function(ws, repo)
      local thread = require("pide.thread")

      vim.fn.writefile({ "ORIGINAL_FROZEN_LINE_V1" }, repo .. "/app.lua")
      local th = assert(thread.create({ ws_id = ws.id, title = "FreezeReroute" }))
      assert(thread.add_composer_ref(th.id, { kind = "file", ws_id = ws.id, path = "app.lua" }))

      assert(thread.send(th.id, "HOLD:freeze-reroute"))
      local q_res = assert(thread.send(th.id, "review app", { consume_composer_refs = true }))
      assert(q_res.queued == true and q_res.lane == "follow_up")
      assert(#thread.composer_refs(th.id) == 0)
      assert(q_res.item.wire_text:find("ORIGINAL_FROZEN_LINE_V1", 1, true))

      -- Mutate file on disk AFTER queuing and BEFORE reroute + system update resync.
      vim.fn.writefile({ "MUTATED_AFTER_QUEUE_V2" }, repo .. "/app.lua")

      local rerouted = assert(thread.reroute_queue_item(th.id, "follow_up", q_res.item.id))
      assert(rerouted.to_lane == "steering")
      assert(rerouted.item.wire_text:find("ORIGINAL_FROZEN_LINE_V1", 1, true))
      assert(not rerouted.item.wire_text:find("MUTATED_AFTER_QUEUE_V2", 1, true))

      -- Enqueue a system update to force clear+replay resync; system fold must stay independent
      -- while reusing the exact original frozen context snapshot.
      assert(thread.enqueue_system(th.id, {
        kind = "notice",
        text = "independent system notice",
        source = { domain = "thread", thread_id = th.id },
        evidence = {},
        dedupe_key = "ctx-sys-1",
      }))
      local replayed = assert(th.queue.steering[1])
      assert(replayed.wire_text:find('<pide-system-updates version="1">', 1, true))
      assert(replayed.wire_text:find("independent system notice", 1, true))
      assert(replayed.wire_text:find("ORIGINAL_FROZEN_LINE_V1", 1, true))
      assert(not replayed.wire_text:find("MUTATED_AFTER_QUEUE_V2", 1, true))

      assert(thread.abort(th.id))
    end)
  end
)

test(
  "send rejection and empty input retain draft refs while withdraw restores and dedupes refs",
  function()
    helpers.with_workspace({
      prefix = "th-ctx-reject-withdraw",
      files = {
        ["app.lua"] = { "app v1" },
        ["other.lua"] = { "other v1" },
      },
      reply_rules = {
        command_faults = {
          prompt = {
            { action = "reject", error = "backend rejected prompt" },
          },
        },
      },
    }, function(ctx)
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "RejectWithdraw" }))
      assert(thread.add_composer_ref(th.id, { kind = "file", ws_id = ctx.ws.id, path = "app.lua" }))

      local empty_res, empty_err = thread.send(th.id, "   ", { consume_composer_refs = true })
      assert(empty_res == nil and empty_err == "empty prompt")
      assert(#thread.composer_refs(th.id) == 1, "empty input must retain draft refs")

      local rej_res, rej_err = thread.send(th.id, "will reject", { consume_composer_refs = true })
      assert(rej_res == nil and rej_err:find("backend rejected", 1, true))
      assert(#thread.composer_refs(th.id) == 1, "rejected send must retain draft refs")

      -- Next prompt succeeds (HOLD); queue a prompt carrying app.lua + other.lua.
      assert(thread.send(th.id, "HOLD:withdraw-dedup"))
      assert(
        thread.add_composer_ref(th.id, { kind = "file", ws_id = ctx.ws.id, path = "other.lua" })
      )
      local q = assert(thread.send(th.id, "queued with two refs", { consume_composer_refs = true }))
      assert(#thread.composer_refs(th.id) == 0)

      -- Re-add app.lua to draft before withdrawing so withdraw must deduplicate app.lua.
      assert(thread.add_composer_ref(th.id, { kind = "file", ws_id = ctx.ws.id, path = "app.lua" }))
      local w = assert(thread.withdraw_queue_item(th.id, "follow_up", q.item.id))
      assert(w.count == 1)
      assert(th.composer_draft == "queued with two refs", "withdraw must restore composer_draft")
      local restored_refs = thread.composer_refs(th.id)
      assert(#restored_refs == 2, "withdraw must restore and deduplicate structured refs")
      assert(restored_refs[1].path == "app.lua" and restored_refs[2].path == "other.lua")

      -- Edit app.lua and remove other.lua, then re-send so the fresh snapshot reflects the edits.
      vim.fn.writefile({ "app v2 after withdraw" }, ctx.repo .. "/app.lua")
      assert(thread.remove_composer_ref(th.id, "file:other.lua"))
      local q2 = assert(thread.send(th.id, th.composer_draft, { consume_composer_refs = true }))
      assert(q2.item.frozen_snapshot ~= nil and #q2.item.frozen_snapshot.entries == 1)
      assert(q2.item.wire_text:find("app v2 after withdraw", 1, true))
      assert(not q2.item.wire_text:find("app v1", 1, true))
      assert(not q2.item.wire_text:find("other v1", 1, true))
      assert(#thread.composer_refs(th.id) == 0)
      assert(thread.abort(th.id))
    end)
  end
)

test(
  "restarted historical queue items strip frozen snapshots and do not auto-enter send paths",
  function()
    helpers.with_workspace({
      prefix = "th-ctx-hist-isolation",
      files = { ["app.lua"] = { "persisted v1" } },
    }, function(ctx)
      local pide = require("pide")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local th1 = assert(thread.create({ ws_id = ctx.ws.id, title = "HistCtx" }))
      assert(
        thread.add_composer_ref(th1.id, { kind = "file", ws_id = ctx.ws.id, path = "app.lua" })
      )
      assert(thread.send(th1.id, "HOLD:hist-ctx"))
      local q = assert(thread.send(th1.id, "queued ctx item", { consume_composer_refs = true }))
      assert(q.item.frozen_snapshot ~= nil)

      local cur_ws = workspace.current()
      if cur_ws and cur_ws.store then
        cur_ws.store:close()
      end
      helpers.reset_all_modules()
      pide.setup({ agent = { command = ctx.cmd } })
      local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
      local restored = assert(thread.restore_workspace(ws2))
      local th2 = assert(restored[1])
      assert(#th2.queue.steering == 0 and #th2.queue.follow_up == 0)
      assert(#th2.historical_queue == 1)
      assert(th2.historical_queue[1].frozen_snapshot == nil)
      assert(th2.historical_queue[1].wire_text == nil)
      assert(
        #th2.historical_queue[1].refs == 1 and th2.historical_queue[1].refs[1].path == "app.lua"
      )

      local copied = assert(thread.copy_historical_queue_item(th2.id, th2.historical_queue[1].id))
      assert(
        copied.text == "queued ctx item" and #copied.refs == 1 and copied.frozen_snapshot == nil
      )
    end)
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

print(string.format("thread tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
