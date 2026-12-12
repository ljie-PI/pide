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
      assert(
        #rth.queue.follow_up == 1
          and #rth.queue.follow_up[1].attachments == 1
          and rth.queue.follow_up[1].attachments[1].name == "queued.webp"
          and rth.queue.follow_up[1].attachments[1].mime_type == "image/webp"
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
