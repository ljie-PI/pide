local pide = require("pide")
local util = require("pide.util")

local uv = vim.uv
local TEST_REPO_ROOT = vim.fn.getcwd()
local MOCK_PI = TEST_REPO_ROOT .. "/tests/mock_pi.py"

local function make_temp_dir(prefix)
  local dir = string.format("%s-%s", vim.fn.tempname(), prefix or "thread")
  vim.fn.mkdir(dir, "p")
  return uv.fs_realpath(dir) or dir
end

local function rm_rf(path)
  if path and path ~= "" then
    vim.fn.delete(path, "rf")
  end
end

local function git(cwd, ...)
  local out, err = util.run_git(cwd, { ... })
  assert(out ~= nil, "git failed: " .. tostring(err))
  return vim.trim(out)
end

local function make_git_repo(prefix)
  local dir = make_temp_dir(prefix or "repo")
  git(dir, "init", "-b", "main")
  git(dir, "config", "user.email", "test@pide.local")
  git(dir, "config", "user.name", "Pide Test")
  vim.fn.writefile({ "initial" }, dir .. "/app.lua")
  git(dir, "add", "app.lua")
  git(dir, "commit", "-m", "init")
  return dir
end

local function with_workspace(prefix, fn)
  local workspace = require("pide.workspace")
  local storage = require("pide.storage")
  local agent = require("pide.agent")
  local thread = require("pide.thread")
  local buffer_guard = require("pide.buffer_guard")
  local orig_cwd = vim.fn.getcwd()
  local orig_notify = vim.notify
  local repo = make_git_repo(prefix)

  pide.setup({
    agent = { command = { "python3", "-u", MOCK_PI } },
  })
  local ok, err = pcall(function()
    local ws = assert(workspace.open_default(repo, { silent = true }))
    fn(ws, repo)
  end)

  vim.notify = orig_notify
  thread.reset()
  agent.stop_all({ grace_ms = 50, term_ms = 100 })
  workspace.reset()
  storage.close_all()
  buffer_guard.reset()
  vim.cmd("silent! tabonly!")
  vim.cmd("silent! only!")
  vim.cmd("silent! enew!")
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b) ~= "" then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
  vim.cmd("silent! cd " .. vim.fn.fnameescape(orig_cwd))
  rm_rf(repo)
  if not ok then
    error(err)
  end
end

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test(
  "thread lazily materializes Pi session, isolates state, routes queues, and tracks busy",
  function()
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

      assert(t1.backend_session_id == nil, "empty thread must not materialize Pi session")
      assert(t2.backend_session_id == nil)
      assert(t1.model == "model-a" and t2.model == "model-b")
      assert(t1.thinking == "low" and t2.thinking == "high")
      assert(vim.o.busy == 0)

      t1.composer_draft = "draft-1"
      t2.composer_draft = "draft-2"
      assert(t1.composer_draft == "draft-1" and t2.composer_draft == "draft-2")

      local streamed = {}
      thread.on_event(function(ev)
        if ev.thread_id == t1.id and ev.type == "text_delta" then
          table.insert(streamed, ev.delta)
        end
      end)

      local sent, send_err = thread.send(t1.id, "hello world")
      assert(sent, "send failed: " .. tostring(send_err))
      assert(t1.backend_session_id ~= nil, "first send must materialize backend_session_id")
      assert(t2.backend_session_id == nil, "untouched thread must stay unmaterialized")

      assert(
        vim.wait(3000, function()
          return t1.status == "idle" or t1.status == "unread"
        end),
        "timed out waiting for turn completion, status=" .. tostring(t1.status)
      )
      assert(vim.o.busy == 0, "busy counter must return to 0 after completion")
      assert(table.concat(streamed) == "echo:hello world")
      assert(#t1.messages >= 2)
      assert(t1.messages[#t1.messages].role == "assistant")
      assert(t1.messages[#t1.messages].text == "echo:hello world")

      -- Running send routes default -> follow_up, explicit steer -> steering, and deduplicates
      assert(thread.send(t1.id, "HOLD:block"))
      assert(t1.status == "running")
      assert(vim.o.busy == 1, "running thread must increment vim.o.busy")

      local q1 = assert(thread.send(t1.id, {
        text = "follow item",
        refs = { "app.lua:1" },
        dedupe_key = "batch-1",
      }))
      assert(q1.queued == true and q1.lane == "follow_up")
      assert(#t1.queue.follow_up == 1 and #t1.queue.steering == 0)

      local dup_ok, dup_err = thread.send(t1.id, {
        text = "follow item",
        dedupe_key = "batch-1",
      })
      assert(dup_ok == nil and dup_err == "duplicate_queue_item")
      assert(#t1.queue.follow_up == 1)

      local q2 = assert(thread.send(t1.id, {
        text = "steer item",
        refs = { "app.lua:2" },
      }, { steer = true }))
      assert(q2.queued == true and q2.lane == "steering")
      assert(#t1.queue.steering == 1 and #t2.queue.steering == 0)

      -- Sending while needs_input cancels pending interactive request and advances
      assert(thread.stop(t1.id))
      assert(vim.o.busy == 0)
      assert(thread.send(t1.id, "NEEDS_INPUT:confirm"))
      assert(
        vim.wait(3000, function()
          return t1.status == "needs_input"
        end),
        "expected needs_input status"
      )
      assert(thread.send(t1.id, "override input"))
      assert(t1.pending_ui_request == nil, "sending during needs_input must cancel pending request")
    end)
  end
)

test(
  "four rollback paths restore draft/refs, call comment hook, and preserve queue.system",
  function()
    with_workspace("th-rollback", function(ws)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ws.id, title = "Rollback" }))
      table.insert(th.queue.system, { id = "sys-1", text = "subagent finished" })

      local rolled_dispatches = {}
      thread.on_comment_rollback(function(_, dispatches)
        for _, d in ipairs(dispatches) do
          table.insert(rolled_dispatches, d)
        end
      end)

      -- Path 1: withdraw_queue_item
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
      assert(#rolled_dispatches == 1 and rolled_dispatches[1].id == "C-1")
      assert(rolled_dispatches[1].is_follow_up == false)

      -- Path 2: stop
      local s_res = assert(thread.stop(th.id))
      assert(s_res.count == 1)
      assert(th.status == "idle")
      assert(th.composer_draft:find("follow-up comment", 1, true))
      assert(#th.composer_refs == 3)
      assert(#th.queue.steering == 0 and #th.queue.follow_up == 0)
      assert(#th.queue.system == 1 and th.queue.system[1].id == "sys-1")
      assert(rolled_dispatches[2].id == "C-2" and rolled_dispatches[2].is_follow_up == true)
      assert(q_b.item.lane == "steering")

      -- Path 3: interrupt (drains user queue, aborts active run, re-prompts new instruction)
      th.composer_draft = ""
      th.composer_refs = {}
      assert(thread.send(th.id, "HOLD:2"))
      assert(thread.send(th.id, { text = "queued before interrupt", refs = { "ref:int" } }))
      local int_res = assert(thread.interrupt(th.id, "fresh priority task"))
      assert(int_res.rolled.count == 1)
      assert(th.composer_draft == "queued before interrupt")
      assert(th.composer_refs[1] == "ref:int")
      assert(#th.queue.system == 1 and th.queue.system[1].id == "sys-1")
      assert(
        vim.wait(3000, function()
          local last = th.messages[#th.messages]
          return th.status == "idle"
            and last
            and last.role == "assistant"
            and last.text == "echo:fresh priority task"
        end),
        "interrupt must execute the new prompt after abort"
      )

      -- Path 4: compact (drains user queue before compact, preserves queue.system)
      th.composer_draft = ""
      assert(thread.send(th.id, "HOLD:3"))
      assert(thread.send(th.id, { text = "queued before compact", refs = { "ref:cmp" } }))
      local cmp_res = assert(thread.compact(th.id))
      assert(cmp_res.compacted == true and cmp_res.rolled.count == 1)
      assert(th.composer_draft == "queued before compact")
      assert(#th.queue.follow_up == 0 and #th.queue.steering == 0)
      assert(#th.queue.system == 1 and th.queue.system[1].id == "sys-1")
    end)
  end
)

test(
  "detach keeps Pi alive; restart kills orphans, reconciles entries, and marks interrupted",
  function()
    with_workspace("th-restart", function(ws, repo)
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")
      local storage = require("pide.storage")

      local th = assert(thread.create({ ws_id = ws.id, title = "Persist" }))
      assert(thread.send(th.id, "first completed turn"))
      assert(vim.wait(3000, function()
        return th.status == "idle"
      end))

      -- Detach UI handles while starting a hanging turn: client must remain alive
      th.tbuf = 999
      th.cbuf = 1000
      assert(thread.send(th.id, "HANG:crash-mid-turn"))
      assert(vim.wait(3000, function()
        return th.status == "running"
      end))
      thread.detach_ui(th.id)
      local client = assert(thread.get_client(th.id))
      assert(client:is_alive(), "detaching UI must not kill running Pi client")

      assert(thread.send(th.id, { text = "survives crash", refs = { "r1" } }))
      table.insert(th.queue.system, { id = "sys-crash", text = "bg done" })
      th.composer_draft = "unsent draft"
      th.composer_refs = { "r0" }

      local orphan_meta = assert(client:process_meta())
      assert(vim.wait(1000, function()
        return #th.messages >= 3
      end))

      ws.store:close()
      workspace.reset()
      storage.close_all()
      local orig_stop = client.stop
      client.stop = function() end
      thread.reset()
      client.stop = orig_stop

      assert(uv.kill(orphan_meta.pid, 0), "simulated orphan should still be alive before restore")

      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      local restored = assert(thread.restore_workspace(ws2))
      assert(#restored == 1)

      local orphan_dead = vim.wait(1500, function()
        return not uv.kill(orphan_meta.pid, 0)
      end)
      assert(orphan_dead, "restore_workspace must verify and group-kill orphaned Pi process")

      local rth = restored[1]
      assert(
        rth.status == "interrupted",
        "hanging user turn must restore as interrupted, got " .. tostring(rth.status)
      )
      assert(#rth.messages == 3, "expected 3 reconciled entries, got " .. #rth.messages)
      assert(rth.messages[1].role == "user" and rth.messages[1].text == "first completed turn")
      assert(
        rth.messages[2].role == "assistant" and rth.messages[2].text == "echo:first completed turn"
      )
      assert(rth.messages[3].role == "user" and rth.messages[3].text == "HANG:crash-mid-turn")
      assert(#rth.queue.follow_up == 1 and rth.queue.follow_up[1].text == "survives crash")
      assert(#rth.queue.system == 1 and rth.queue.system[1].id == "sys-crash")
      assert(rth.composer_draft == "unsent draft")

      -- Incremental reconcile and subsequent live send must not duplicate historical entries
      assert(thread.reconcile(rth.id))
      assert(#rth.messages == 3, "incremental reconcile must not duplicate entries")

      assert(thread.send(rth.id, "after restart"))
      assert(vim.wait(3000, function()
        return rth.status == "idle"
      end))
      assert(#rth.messages == 5, "expected 5 total messages after live send, got " .. #rth.messages)
      assert(rth.messages[5].text == "echo:after restart")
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
  local repo = make_git_repo("th-vimleave")
  local pid_file = repo .. "/pi_pid.txt"
  local ok, err = pcall(function()
    local script = string.format(
      [[
      local ok_run, run_err = pcall(function()
        local pide = require("pide")
        local workspace = require("pide.workspace")
        local thread = require("pide.thread")
        pide.setup({ agent = { command = { "python3", "-u", %q } } })
        local ws = assert(workspace.open_default(%q, { silent = true }))
        local th = assert(thread.create({ ws_id = ws.id, title = "Leave" }))
        assert(thread.send(th.id, "HOLD:exit"))
        local meta = assert(thread.get_client(th.id):process_meta())
        vim.fn.writefile({ tostring(meta.pid) }, %q)
      end)
      if not ok_run then
        io.stderr:write(tostring(run_err) .. "\n")
        vim.cmd("cquit 1")
      end
      vim.cmd("qall!")
      ]],
      MOCK_PI,
      repo,
      pid_file
    )
    local res = vim
      .system({
        "nvim",
        "--headless",
        "-u",
        TEST_REPO_ROOT .. "/tests/minimal_init.lua",
        "-c",
        "lua " .. script,
      }, { cwd = TEST_REPO_ROOT, text = true })
      :wait()
    assert(res.code == 0, "child nvim failed: " .. (res.stderr or ""))
    local child_pid = tonumber(vim.trim(vim.fn.readfile(pid_file)[1] or ""))
    assert(child_pid and child_pid > 0, "missing recorded pi pid")
    local dead = vim.wait(1500, function()
      return not uv.kill(child_pid, 0)
    end)
    assert(dead, "VimLeavePre must kill spawned Pi process group on exit")
  end)
  rm_rf(repo)
  if not ok then
    error(err)
  end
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
