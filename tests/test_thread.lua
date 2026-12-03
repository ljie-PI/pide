local pide = require("pide")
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

local function make_thread_repo(run_dir)
  return helpers.make_git_repo(run_dir .. "/repo", {
    files = { ["app.lua"] = { "initial" } },
  })
end

local function with_workspace(prefix, fn)
  local workspace = require("pide.workspace")
  local orig_cwd = vim.fn.getcwd()
  local orig_notify = vim.notify
  local run_dir = nil
  local extra_cleanups = {}
  local function on_cleanup(step)
    table.insert(extra_cleanups, step)
  end

  local ok, err = pcall(function()
    run_dir = helpers.make_temp_dir(prefix or "thread")
    local repo = make_thread_repo(run_dir)
    pide.setup({
      agent = { command = { "python3", "-u", helpers.MOCK_PI } },
    })
    local ws = assert(workspace.open_default(repo, { silent = true }))
    fn(ws, repo, run_dir, on_cleanup)
  end)

  local cleanup_steps = {
    function()
      vim.notify = orig_notify
    end,
  }
  for i = #extra_cleanups, 1, -1 do
    table.insert(cleanup_steps, extra_cleanups[i])
  end
  table.insert(cleanup_steps, helpers.reset_all_modules)
  table.insert(cleanup_steps, function()
    helpers.cleanup_nvim(orig_cwd)
  end)
  table.insert(cleanup_steps, function()
    rm_rf(run_dir)
  end)
  finalize(ok, err, cleanup_steps)
end

local function run_child_nvim(lua_code)
  local wrapped = string.format(
    [[
    local ok_run, run_err = pcall(function()
      %s
    end)
    if not ok_run then
      io.stderr:write(tostring(run_err) .. "\n")
      vim.cmd("cquit 1")
    end
    vim.cmd("qall!")
    ]],
    lua_code
  )
  local res = vim
    .system({
      "nvim",
      "--headless",
      "-u",
      helpers.REPO_ROOT .. "/tests/minimal_init.lua",
      "-c",
      "lua " .. wrapped,
    }, { cwd = helpers.REPO_ROOT, text = true })
    :wait()
  assert(
    res.code == 0,
    string.format("child nvim failed (%d): %s %s", res.code, res.stdout or "", res.stderr or "")
  )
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
      on_cleanup(function()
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

test("detached background thread marks unread on completion and mark_read returns idle", function()
  with_workspace("th-unread", function(ws)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ws.id, title = "Background" }))
    th.tbuf = 101
    thread.detach_ui(th.id)
    assert(thread.send(th.id, "background work"))
    assert(vim.wait(3000, function()
      return th.status == "unread"
    end))
    thread.mark_read(th.id)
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
    thread.detach_ui(th.id)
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

      th.tbuf = 999
      th.cbuf = 1000
      assert(thread.send(th.id, "HANG:crash-mid-turn"))
      assert(vim.wait(3000, function()
        return th.status == "running"
      end))
      thread.detach_ui(th.id)
      local client = assert(thread.get_client(th.id))
      assert(client:is_alive())

      assert(thread.send(th.id, { text = "survives crash", refs = { "r1" } }))
      table.insert(th.queue.system, { id = "sys-crash", text = "bg done" })
      th.composer_draft = "unsent draft"
      th.composer_refs = { "r0" }

      local orphan_meta = assert(client:process_meta())
      on_cleanup(function()
        process.kill_verified_orphan(orphan_meta)
      end)
      assert(vim.wait(1000, function()
        local data = client:call_sync("get_entries", 1000, nil)
        return data and #data.entries >= 3
      end))

      -- Flush persisted thread state + running_process before simulating an abrupt restart.
      ws.store:close()
      local orig_stop = client.stop
      client.stop = function() end
      local reset_ok, reset_err = pcall(helpers.reset_all_modules)
      client.stop = orig_stop
      assert(reset_ok, reset_err)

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
    local primary_pid = assert(thread.get_client(th.id):process_meta()).pid
    ws.store:flush()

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
      assert(thread.get_client(rid) == nil)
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
    run_child_nvim(script)
    assert(uv.kill(primary_pid, 0), "read-only instance must not kill primary Pi process")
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
  local run_dir = nil
  local meta_file = nil
  local recorded_meta = nil
  local function read_meta()
    if not meta_file or vim.fn.filereadable(meta_file) ~= 1 then
      return nil
    end
    local raw = table.concat(vim.fn.readfile(meta_file), "\n")
    return raw ~= "" and vim.json.decode(raw) or nil
  end
  local ok, err = pcall(function()
    run_dir = helpers.make_temp_dir("th-vimleave")
    local repo = make_thread_repo(run_dir)
    meta_file = repo .. "/pi_meta.json"
    run_child_nvim(string.format(
      [[
      local pide = require("pide")
      local workspace = require("pide.workspace")
      local thread = require("pide.thread")
      pide.setup({ agent = { command = { "python3", "-u", %q } } })
      local ws = assert(workspace.open_default(%q, { silent = true }))
      local th = assert(thread.create({ ws_id = ws.id, title = "Leave" }))
      assert(thread.send(th.id, "HOLD:exit"))
      local meta = assert(thread.get_client(th.id):process_meta())
      vim.fn.writefile({ vim.json.encode(meta) }, %q)
      ]],
      helpers.MOCK_PI,
      repo,
      meta_file
    ))
    recorded_meta = read_meta()
    local child_pid = recorded_meta and tonumber(recorded_meta.pid) or nil
    assert(child_pid and child_pid > 0, "missing recorded pi pid")
    assert(vim.wait(1500, function()
      return not uv.kill(child_pid, 0)
    end))
  end)

  finalize(ok, err, {
    function()
      recorded_meta = recorded_meta or read_meta()
      if recorded_meta then
        process.kill_verified_orphan(recorded_meta)
      end
    end,
    function()
      rm_rf(run_dir)
    end,
  })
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
