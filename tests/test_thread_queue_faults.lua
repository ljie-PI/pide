local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local uv = vim.uv

local SAMPLE_PNG = "\137PNG\r\n\26\n\0\0\0\rIHDR"

local suite = helpers.new_suite("thread queue faults and history")
local test = suite.test

local function write_binary(path, bytes)
  local fd = assert(uv.fs_open(path, "w", 420))
  assert(uv.fs_write(fd, bytes, 0))
  uv.fs_close(fd)
end

local function with_fault_ws(opts, fn)
  local ws_opts = type(opts) == "string" and { prefix = opts } or vim.deepcopy(opts or {})
  ws_opts.skip_git_cache_refresh = true
  helpers.with_workspace(ws_opts, fn)
end

local function send_ok(thread, tid, payload, opts)
  return assert(thread.send(tid, payload, opts))
end

local function release_ok(th, gate)
  return assert(helpers.release_gate(th, gate))
end

local function restart_workspace(ctx, reopen_trace)
  local pide = require("pide")
  local thread = require("pide.thread")
  local workspace = require("pide.workspace")

  local cur = workspace.current()
  if cur and cur.store then
    cur.store:close()
  end
  helpers.reset_all_modules()
  local cmd = ctx.cmd
  if reopen_trace then
    cmd = { helpers.PYTHON, "-u", helpers.MOCK_PI, "--trace-log", reopen_trace }
  end
  pide.setup({ agent = { command = cmd } })
  local ws_next = assert(workspace.open_default(ctx.repo, {
    silent = true,
    skip_git_cache_refresh = true,
  }))
  local restored = thread.list(ws_next.id)
  if #restored == 0 then
    restored = assert(thread.restore_workspace(ws_next))
  end
  return ws_next, assert(restored[1])
end

local function trace_contains_text(trace, needle)
  for _, rec in ipairs(trace) do
    if type(rec.message) == "string" and rec.message:find(needle, 1, true) then
      return true
    end
  end
  return false
end

local function count_trace_cmds(trace, cmd_type, message)
  local n = 0
  for _, rec in ipairs(trace) do
    if rec.kind == "command" and rec.type == cmd_type then
      if message == nil or rec.message == message then
        n = n + 1
      end
    end
  end
  return n
end

-- clear_queue fault matrix

test("withdraw preserves queue and stops replay when clear_queue is rejected", function()
  with_fault_ws({
    prefix = "th-clear-reject",
    trace_log = true,
    reply_rules = {
      rules = {
        { contains = "active-turn", gate = "clear-rej", reply = "active-done" },
        { contains = "queued-a", reply = "done-a" },
        { contains = "queued-b", reply = "done-b" },
      },
      command_faults = {
        clear_queue = { { action = "reject", error = "queue locked" } },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local img_a = ctx.repo .. "/a.png"
    local img_keep = ctx.repo .. "/keep.png"
    write_binary(img_a, SAMPLE_PNG)
    write_binary(img_keep, SAMPLE_PNG)

    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ClearReject" }))
    local rolled = {}
    thread.on_comment_rollback(function(_, dispatches)
      for _, d in ipairs(dispatches) do
        table.insert(rolled, d.id)
      end
    end)

    th.composer_draft = "keep-draft"
    th.composer_refs = { "ref:keep" }
    local _ = assert(thread.attach_image(th.id, img_keep))

    send_ok(thread, th.id, "active-turn")
    local q_a = send_ok(thread, th.id, {
      text = "queued-a",
      refs = { "ref:a" },
      attachments = { img_a },
      comment_ids = { "C-A" },
      comment_dispatches = { { id = "C-A", is_follow_up = false, text = "a" } },
    })
    local q_b = send_ok(thread, th.id, { text = "queued-b" })

    local w_res, w_err = thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id)
    assert(w_res == nil)
    helpers.assert_contains(tostring(w_err), "rejected")
    helpers.assert_contains(tostring(w_err), "queue locked")
    helpers.assert_eq({ #th.queue.follow_up, th.queue.follow_up[1].id, th.queue.follow_up[2].id }, {
      2,
      q_a.item.id,
      q_b.item.id,
    })
    helpers.assert_eq({ th.composer_draft, #rolled, th.draft_attachments[1].name }, {
      "keep-draft",
      0,
      "keep.png",
    })

    release_ok(th, "clear-rej")
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages == 6
    end, 4000, "unwithdrawn items should complete normally")

    helpers.assert_eq({ th.messages[4].text, th.messages[6].text }, { "done-a", "done-b" })
    local trace = helpers.read_jsonl(ctx.trace_log)
    helpers.assert_eq({
      count_trace_cmds(trace, "clear_queue"),
      count_trace_cmds(trace, "follow_up", "queued-a"),
      count_trace_cmds(trace, "follow_up", "queued-b"),
    }, { 1, 1, 1 })
  end)
end)

test("withdraw preserves queue without retry when clear_queue drops response", function()
  with_fault_ws({
    prefix = "th-clear-drop",
    trace_log = true,
    reply_rules = {
      rules = {
        { contains = "active-turn", gate = "clear-drop", reply = "active-done" },
        { contains = "queued-a", reply = "done-a" },
        { contains = "queued-b", reply = "done-b" },
      },
      command_faults = {
        clear_queue = { { action = "drop_response" } },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local img_a = ctx.repo .. "/a.png"
    local img_keep = ctx.repo .. "/keep.png"
    write_binary(img_a, SAMPLE_PNG)
    write_binary(img_keep, SAMPLE_PNG)

    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ClearDrop" }))
    local rolled = {}
    thread.on_comment_rollback(function(_, dispatches)
      for _, d in ipairs(dispatches) do
        table.insert(rolled, d.id)
      end
    end)

    th.composer_draft = "keep-draft"
    th.composer_refs = { "ref:keep" }
    local _ = assert(thread.attach_image(th.id, img_keep))

    send_ok(thread, th.id, "active-turn")
    local q_a = send_ok(thread, th.id, {
      text = "queued-a",
      refs = { "ref:a" },
      attachments = { img_a },
      comment_ids = { "C-Drop" },
      comment_dispatches = { { id = "C-Drop", is_follow_up = false, text = "drop" } },
    })
    local q_b = send_ok(thread, th.id, { text = "queued-b" })

    local w_res, w_err = thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id)
    assert(w_res == nil)
    helpers.assert_contains(tostring(w_err), "unknown")
    helpers.assert_contains(tostring(w_err), "rpc timeout")
    helpers.assert_eq({ #th.queue.follow_up, th.queue.follow_up[1].id, th.queue.follow_up[2].id }, {
      2,
      q_a.item.id,
      q_b.item.id,
    })
    helpers.assert_eq({ th.composer_draft, #rolled }, { "keep-draft", 0 })

    release_ok(th, "clear-drop")
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages == 2
    end, 4000, "active turn should finish without replaying dropped clear_queue items")

    local trace = helpers.read_jsonl(ctx.trace_log)
    local dropped = 0
    for _, rec in ipairs(trace) do
      if rec.kind == "response_dropped" and rec.command == "clear_queue" then
        dropped = dropped + 1
      end
    end
    helpers.assert_eq({
      count_trace_cmds(trace, "clear_queue"),
      dropped,
      count_trace_cmds(trace, "follow_up", "queued-a"),
      count_trace_cmds(trace, "follow_up", "queued-b"),
    }, { 1, 1, 1, 1 })
  end)
end)

test("stop aborts active turn without rolling back queue when clear_queue fails", function()
  with_fault_ws({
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

    local notes, rolled = {}, {}
    vim.notify = function(msg, level)
      table.insert(notes, { msg = tostring(msg), level = level })
    end
    thread.on_comment_rollback(function(_, dispatches)
      for _, d in ipairs(dispatches) do
        table.insert(rolled, d.id)
      end
    end)

    th.composer_draft = "keep"
    send_ok(thread, th.id, "HOLD:stop-1")
    send_ok(thread, th.id, {
      text = "queued-a",
      comment_ids = { "C-S1" },
      comment_dispatches = { { id = "C-S1", is_follow_up = false, text = "s1" } },
    })
    send_ok(thread, th.id, { text = "queued-b" })

    local s1 = assert(thread.stop(th.id))
    helpers.assert_eq(
      { th.status, s1.count, s1.queue_clear_failed, s1.queue_clear_status },
      { "idle", 0, true, "rejected" }
    )
    helpers.assert_contains(s1.queue_clear_error, "queue busy")
    helpers.assert_eq(notes[#notes].level, vim.log.levels.WARN)

    local w_idle, w_err = thread.withdraw_queue_item(th.id, "follow_up", th.queue.follow_up[1].id)
    assert(w_idle == nil)
    helpers.assert_contains(tostring(w_err), "still busy")

    send_ok(thread, th.id, "HOLD:stop-2")
    local s2 = assert(thread.stop(th.id))
    helpers.assert_eq({ s2.queue_clear_failed, s2.queue_clear_status }, { true, "unknown" })
    helpers.assert_contains(s2.queue_clear_error, "rpc timeout")
    helpers.assert_eq({ #th.queue.follow_up, th.composer_draft, #rolled }, { 2, "keep", 0 })
    helpers.assert_eq(count_trace_cmds(helpers.read_jsonl(ctx.trace_log), "abort"), 2)
  end)
end)

test("compact refuses to proceed when clear_queue fails", function()
  with_fault_ws({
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
    send_ok(thread, th.id, "HOLD:compact-guard")
    send_ok(thread, th.id, { text = "queued-a" })
    send_ok(thread, th.id, { text = "queued-b" })

    local c1, c1_err = thread.compact(th.id)
    assert(c1 == nil)
    helpers.assert_contains(tostring(c1_err), "busy-cmp")
    helpers.assert_eq(
      { th.status, #th.queue.follow_up, th.composer_draft },
      { "running", 2, "keep" }
    )

    local c2, c2_err = thread.compact(th.id)
    assert(c2 == nil)
    helpers.assert_contains(tostring(c2_err), "rpc timeout")
    helpers.assert_eq(
      { th.status, #th.queue.follow_up, th.composer_draft },
      { "running", 2, "keep" }
    )

    local _ = assert(thread.abort(th.id))
    helpers.assert_eq(count_trace_cmds(helpers.read_jsonl(ctx.trace_log), "compact"), 0)
  end)
end)

test("interrupt refuses to proceed when clear_queue fails", function()
  with_fault_ws({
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
    send_ok(thread, th.id, "HOLD:interrupt-1")
    send_ok(thread, th.id, { text = "queued-a" })
    send_ok(thread, th.id, { text = "queued-b" })

    local i1, i1_err = thread.interrupt(th.id, "urgent-1")
    assert(i1 == nil)
    helpers.assert_contains(tostring(i1_err), "busy-int")

    local i2, i2_err = thread.interrupt(th.id, "urgent-2")
    assert(i2 == nil)
    helpers.assert_contains(tostring(i2_err), "rpc timeout")
    helpers.assert_eq(
      { th.status, #th.queue.follow_up, th.composer_draft },
      { "running", 2, "keep" }
    )

    local trace = helpers.read_jsonl(ctx.trace_log)
    helpers.assert_eq({
      count_trace_cmds(trace, "prompt", "urgent-1"),
      count_trace_cmds(trace, "prompt", "urgent-2"),
      count_trace_cmds(trace, "abort"),
    }, { 0, 0, 0 })
    local _ = assert(thread.abort(th.id))
  end)
end)

test("needs_input resume and override refuse duplicate replay when clear_queue fails", function()
  with_fault_ws({
    prefix = "th-needs-input-clear-fail",
    trace_log = true,
    reply_rules = {
      rules = {
        { contains = "prep-turn", gate = "ni-cfail", reply = "prep-done" },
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

    send_ok(thread, th.id, "prep-turn")
    send_ok(thread, th.id, "NEEDS_INPUT:confirm")
    send_ok(thread, th.id, "after-ui")
    release_ok(th, "ni-cfail")
    helpers.wait_for(function()
      return th.status == "needs_input" and #th.queue.follow_up == 1
    end, 3000, "thread should pause at needs_input")

    local _ = assert(thread.enqueue_system(th.id, {
      kind = "background_result",
      text = "bg finished",
      source = { domain = "background", task_id = "bg-fail" },
      dedupe_key = "sys-ui-fail",
    }))

    local ok1, err1 = thread.extension_ui_response(th.id, { confirmed = true })
    helpers.assert_eq(ok1, false)
    helpers.assert_contains(tostring(err1), "rejected")

    local ok2, err2 = thread.extension_ui_response(th.id, { confirmed = true })
    helpers.assert_eq(ok2, false)
    helpers.assert_contains(tostring(err2), "rpc timeout")

    local ovr1, oerr1 = thread.send(th.id, "override-prompt")
    assert(ovr1 == nil)
    helpers.assert_contains(tostring(oerr1), "rejected")

    local ovr2, oerr2 = thread.send(th.id, "override-prompt")
    assert(ovr2 == nil)
    helpers.assert_contains(tostring(oerr2), "rpc timeout")
    helpers.assert_eq({ th.status, #th.queue.follow_up }, { "needs_input", 1 })

    local _ = assert(thread.abort(th.id))
    local trace = helpers.read_jsonl(ctx.trace_log)
    helpers.assert_eq({
      count_trace_cmds(trace, "follow_up", "after-ui"),
      count_trace_cmds(trace, "prompt", "override-prompt"),
      count_trace_cmds(trace, "extension_ui_response"),
    }, { 1, 0, 0 })
  end)
end)

test("extension_ui_response does not revive stale needs_input on failing clear_queue", function()
  with_fault_ws({
    prefix = "th-needs-input-stale-race",
    trace_log = true,
    reply_rules = {
      rules = {
        { contains = "prep-1", gate = "stale-1", reply = "prep-done" },
        { contains = "prep-2", gate = "stale-2", reply = "prep-done" },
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
            before_events = { { type = "agent_end" } },
          },
        },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "NeedsInputStaleRace" }))

    send_ok(thread, th.id, "prep-1")
    send_ok(thread, th.id, "NEEDS_INPUT:confirm")
    send_ok(thread, th.id, "after-ui")
    release_ok(th, "stale-1")
    helpers.wait_for(function()
      return th.status == "needs_input" and #th.queue.follow_up == 1
    end, 3000, "first prep should pause at needs_input")
    local _ = assert(thread.enqueue_system(th.id, {
      kind = "background_result",
      text = "bg race 1",
      source = { domain = "background", task_id = "bg-race-1" },
      dedupe_key = "sys-race-1",
    }))

    local ok1, err1 = thread.extension_ui_response(th.id, { confirmed = true })
    helpers.assert_eq(ok1, false)
    helpers.assert_contains(tostring(err1), "resume-race")
    helpers.assert_eq(th.status, "running")
    assert(th.pending_ui_request == nil)
    local _ = assert(thread.stop(th.id))

    send_ok(thread, th.id, "prep-2")
    send_ok(thread, th.id, "NEEDS_INPUT:confirm")
    send_ok(thread, th.id, "after-ui")
    release_ok(th, "stale-2")
    helpers.wait_for(function()
      return th.status == "needs_input" and #th.queue.follow_up == 1
    end, 3000, "second prep should pause at needs_input")
    local _ = assert(thread.enqueue_system(th.id, {
      kind = "background_result",
      text = "bg race 2",
      source = { domain = "background", task_id = "bg-race-2" },
      dedupe_key = "sys-race-2",
    }))

    local ok2, err2 = thread.extension_ui_response(th.id, { confirmed = true })
    helpers.assert_eq(ok2, false)
    helpers.assert_contains(tostring(err2), "finish-race")
    helpers.wait_for(function()
      return th.status == "idle"
    end, 3000, "turn should settle to idle after agent_end race")
    assert(th.pending_ui_request == nil)

    local trace = helpers.read_jsonl(ctx.trace_log)
    helpers.assert_eq(
      { count_trace_cmds(trace, "clear_queue"), count_trace_cmds(trace, "extension_ui_response") },
      { 3, 0 }
    )
  end)
end)

test(
  "withdraw reports unknown without replay when client disconnects during clear_queue",
  function()
    with_fault_ws({
      prefix = "th-clear-disconnect",
      trace_log = true,
      reply_rules = {
        command_faults = {
          clear_queue = { { action = "drop_response" } },
        },
      },
    }, function(ctx)
      local agent = require("pide.transport_pi")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ClearDisconnect" }))
      th.composer_draft = "keep"
      send_ok(thread, th.id, "HOLD:disconnect")
      local q_a = send_ok(thread, th.id, { text = "queued-a" })
      send_ok(thread, th.id, { text = "queued-b" })

      vim.defer_fn(function()
        agent.stop_all({ grace_ms = 20, term_ms = 50 })
      end, 60)

      local w_res, w_err = thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id)
      assert(w_res == nil)
      helpers.assert_contains(tostring(w_err), "unknown")
      helpers.assert_contains(tostring(w_err), "client stopped")
      helpers.assert_eq({ #th.queue.follow_up, th.composer_draft }, { 2, "keep" })

      local trace = helpers.read_jsonl(ctx.trace_log)
      helpers.assert_eq({
        count_trace_cmds(trace, "follow_up", "queued-a"),
        count_trace_cmds(trace, "follow_up", "queued-b"),
      }, { 1, 1 })
    end)
  end
)

-- User queue ID restarts

test(
  "restarted thread moves prior user queues to non-withdrawable history and advances IDs",
  function()
    with_fault_ws("th-queue-restart-1", function(ctx)
      local thread = require("pide.thread")
      local th1 = assert(thread.create({ ws_id = ctx.ws.id, title = "RestartOne" }))
      send_ok(thread, th1.id, "HOLD:r0")
      local q1 = send_ok(thread, th1.id, { text = "s1-steer", refs = { "r1" } }, { steer = true })
      local q2 = send_ok(thread, th1.id, { text = "s1-follow", refs = { "r2" } })
      local sys1 = assert(thread.enqueue_system(th1.id, {
        kind = "notice",
        text = "sys-1",
        source = { domain = "thread", thread_id = th1.id },
        dedupe_key = "sys-restart-1",
      }))
      helpers.assert_eq({ q1.item.id, q2.item.id, sys1.id }, { "q1", "q2", "s1" })

      local _, th2 = restart_workspace(ctx)
      helpers.assert_eq({ #th2.queue.steering, #th2.queue.follow_up, #th2.historical_queue }, {
        0,
        0,
        2,
      })

      local raw_before = helpers.read_file(ctx.repo .. "/.pide/threads.json")
      local hw1, he1 = thread.withdraw_queue_item(th2.id, "steering", "q1")
      local hw2, he2 = thread.withdraw_queue_item(th2.id, "follow_up", "q2")
      assert(hw1 == nil)
      assert(hw2 == nil)
      helpers.assert_eq({ type(he1), type(he2) }, { "string", "string" })
      helpers.assert_eq(helpers.read_file(ctx.repo .. "/.pide/threads.json"), raw_before)

      send_ok(thread, th2.id, "HOLD:r1")
      local q3 = send_ok(thread, th2.id, { text = "s2-follow", refs = { "r3" } })
      local q4 = send_ok(thread, th2.id, { text = "s2-steer", refs = { "r4" } }, { steer = true })
      helpers.assert_eq({ q3.item.id, q4.item.id }, { "q3", "q4" })
      local _ = assert(thread.stop(th2.id))
    end)
  end
)

test("user queue IDs stay collision-free across consecutive restarts alternating lanes", function()
  with_fault_ws("th-queue-restart-2", function(ctx)
    local thread = require("pide.thread")
    local th1 = assert(thread.create({ ws_id = ctx.ws.id, title = "AltRestarts" }))
    send_ok(thread, th1.id, "HOLD:r0")
    send_ok(thread, th1.id, { text = "s1-steer", refs = { "r1" } }, { steer = true })
    send_ok(thread, th1.id, { text = "s1-follow", refs = { "r2" } })

    local _, th2 = restart_workspace(ctx)
    send_ok(thread, th2.id, "HOLD:r1")
    local q3 = send_ok(thread, th2.id, { text = "s2-follow", refs = { "r3" } })
    local q4 = send_ok(thread, th2.id, { text = "s2-steer", refs = { "r4" } }, { steer = true })
    local sys2 = assert(thread.enqueue_system(th2.id, {
      kind = "notice",
      text = "sys-2",
      source = { domain = "thread", thread_id = th2.id },
      dedupe_key = "sys-restart-2",
    }))
    helpers.assert_eq({ q3.item.id, q4.item.id, sys2.id }, { "q3", "q4", "s1" })
    local _ = assert(thread.withdraw_queue_item(th2.id, "follow_up", q3.item.id))

    local _, th3 = restart_workspace(ctx)
    helpers.assert_eq(#th3.historical_queue, 3)
    helpers.assert_eq(
      { th3.historical_queue[1].id, th3.historical_queue[2].id, th3.historical_queue[3].id },
      { "q1", "q2", "q4" }
    )

    send_ok(thread, th3.id, "HOLD:r2")
    local q5 = send_ok(thread, th3.id, { text = "s3-steer", refs = { "r5" } }, { steer = true })
    local q6 = send_ok(thread, th3.id, { text = "s3-follow", refs = { "r6" } })
    helpers.assert_eq({ q5.item.id, q6.item.id }, { "q5", "q6" })

    local w5 = assert(thread.withdraw_queue_item(th3.id, "steering", q5.item.id))
    helpers.assert_eq({ w5.count, #th3.queue.steering, th3.queue.follow_up[1].id }, { 1, 0, "q6" })
    helpers.assert_eq(
      { th3.historical_queue[1].text, th3.historical_queue[3].text },
      { "s1-steer", "s2-steer" }
    )
    local _ = assert(thread.stop(th3.id))
  end)
end)

-- Historical queue isolation & duplicate IDs

test(
  "duplicate queue item IDs refuse ID-based withdraw without mutating queue or comments",
  function()
    with_fault_ws("th-dup-qid", function(ctx)
      local comments = require("pide.comments")
      local thread = require("pide.thread")

      local c1 = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "Comment linked to duplicate queue id",
      }))
      local _ = assert(comments.mark_sent(c1.id, { ws_id = ctx.ws.id }, ctx.ws.id))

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
      assert(w_res == nil)
      helpers.assert_contains(tostring(w_err), "duplicate")
      helpers.assert_eq({ #th.queue.follow_up, th.composer_draft, c1.persisted }, {
        2,
        "keep-draft",
        "sent",
      })

      th.queue.steering = { { id = "q9", lane = "steering", text = "steer-q9", historical = true } }
      th.queue.follow_up = { { id = "q9", lane = "follow_up", text = "follow-q9" } }
      local cw_res, cw_err = thread.withdraw_queue_item(th.id, "follow_up", "q9")
      assert(cw_res == nil)
      helpers.assert_contains(tostring(cw_err), "duplicate")
      helpers.assert_eq(helpers.read_file(ctx.repo .. "/.pide/comments.json"), raw_comments)
      helpers.assert_eq(helpers.read_file(ctx.repo .. "/.pide/threads.json"), raw_threads)
    end)
  end
)

test("withdraw_head_queue_item and user_queue_count skip historical queue items", function()
  with_fault_ws("th-head-hist", function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "HistHead" }))
    send_ok(thread, th.id, "HOLD:hist-seed")
    send_ok(thread, th.id, "hist-steer", { steer = true })
    send_ok(thread, th.id, "hist-follow")

    local _, th2 = restart_workspace(ctx)
    helpers.assert_eq(thread.user_queue_count(th2.id), 0)
    local empty_w, empty_err = thread.withdraw_head_queue_item(th2.id)
    assert(empty_w == nil)
    helpers.assert_eq(empty_err, "queue empty")

    send_ok(thread, th2.id, "HOLD:hist-live")
    send_ok(thread, th2.id, "live-follow")
    send_ok(thread, th2.id, "live-steer", { steer = true })
    helpers.assert_eq(thread.user_queue_count(th2.id), 2)

    local w1 = assert(thread.withdraw_head_queue_item(th2.id))
    local w2 = assert(thread.withdraw_head_queue_item(th2.id))
    local w3, w3_err = thread.withdraw_head_queue_item(th2.id)
    helpers.assert_eq(
      { w1.count, w2.count, th2.composer_draft },
      { 1, 1, "live-steer\nlive-follow" }
    )
    assert(w3 == nil)
    helpers.assert_eq(w3_err, "queue empty")
    helpers.assert_eq(#th2.historical_queue, 2)
    local _ = assert(thread.stop(th2.id))
  end)
end)

test(
  "stop, compact, interrupt, and old-id withdraw leave historical queue items untouched",
  function()
    with_fault_ws("th-hist-ctrl-iso", function(ctx)
      local thread = require("pide.thread")
      local util = require("pide.util")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "HistCtrl" }))
      send_ok(thread, th.id, "HOLD:seed-hist-ctrl")
      local q_steer = send_ok(thread, th.id, "HIST-STEER-NO-REPLAY", { steer = true })
      local q_follow = send_ok(thread, th.id, "HIST-FOLLOW-NO-REPLAY")
      local _ = assert(thread.update_draft(th.id, "keep-unsent-draft"))

      local reopen_trace = util.normalize_path(ctx.run_dir .. "/hist-ctrl-reopen.jsonl")
      local _, th2 = restart_workspace(ctx, reopen_trace)
      helpers.assert_eq(#helpers.read_jsonl(reopen_trace), 0)

      local _, ws_err = thread.withdraw_queue_item(th2.id, "steering", q_steer.item.id)
      local _, wf_err = thread.withdraw_queue_item(th2.id, "follow_up", q_follow.item.id)
      helpers.assert_contains(tostring(ws_err), "cannot withdraw historical queue item")
      helpers.assert_contains(tostring(wf_err), "cannot withdraw historical queue item")

      local stop_res = assert(thread.stop(th2.id))
      helpers.assert_eq({ stop_res.count, stop_res.active, #helpers.read_jsonl(reopen_trace) }, {
        0,
        false,
        0,
      })

      local cmp_res = assert(thread.compact(th2.id))
      helpers.assert_eq({ cmp_res.compacted, cmp_res.rolled.count }, { true, 0 })

      local int_res = assert(thread.interrupt(th2.id, "fresh-interrupt-turn"))
      helpers.assert_eq(int_res.rolled.count, 0)
      helpers.wait_for(function()
        return th2.status == "idle"
      end, 3000, "interrupt turn should finish")

      local trace = helpers.read_jsonl(reopen_trace)
      helpers.assert_eq(count_trace_cmds(trace, "clear_queue"), 0)
      helpers.assert_eq(trace_contains_text(trace, "HIST-STEER-NO-REPLAY"), false)
      helpers.assert_eq(trace_contains_text(trace, "HIST-FOLLOW-NO-REPLAY"), false)
      helpers.assert_eq(trace_contains_text(trace, "fresh-interrupt-turn"), true)
      helpers.assert_eq({ th2.composer_draft, #thread.historical_queue(th2.id) }, {
        "keep-unsent-draft",
        2,
      })
    end)
  end
)

test(
  "ui resume with historical queue items never replays them or triggers old rollbacks",
  function()
    with_fault_ws("th-hist-ui-iso", function(ctx)
      local thread = require("pide.thread")
      local util = require("pide.util")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "HistUi" }))
      send_ok(thread, th.id, "HOLD:seed-hist-ui")
      send_ok(thread, th.id, "HIST-UI-STEER", { steer = true })
      send_ok(thread, th.id, {
        text = "HIST-UI-FOLLOW",
        refs = { "app.lua:1" },
        dedupe_key = "old-ui-dedupe-key",
        comment_ids = { "C-OLD" },
        comment_dispatches = { { id = "C-OLD", is_follow_up = false, text = "old comment" } },
        rework = { review_run_id = "rev-old", finding_ids = { "F-OLD" } },
      })

      local reopen_trace = util.normalize_path(ctx.run_dir .. "/hist-ui-reopen.jsonl")
      local _, th2 = restart_workspace(ctx, reopen_trace)

      local rolled = {}
      local unsub = thread.on_comment_rollback(function(_, dispatches)
        for _, d in ipairs(dispatches) do
          table.insert(rolled, d)
        end
      end)
      ctx.on_cleanup("unsub rollback", unsub)

      send_ok(thread, th2.id, "NEEDS_INPUT:confirm")
      helpers.wait_for(function()
        return th2.status == "needs_input"
      end, 3000, "thread should enter needs_input")

      local _ = assert(thread.enqueue_system(th2.id, {
        kind = "notice",
        text = "system-notice-during-ui",
        source = { domain = "thread", thread_id = th2.id },
        dedupe_key = "sys-ui-resume-1",
      }))
      local _ = assert(thread.respond_ui(th2.id, { confirmed = true }))
      helpers.wait_for(function()
        return th2.status == "idle"
      end, 3000, "ui resume turn should complete")

      local trace = helpers.read_jsonl(reopen_trace)
      helpers.assert_eq(count_trace_cmds(trace, "clear_queue"), 0)
      helpers.assert_eq(trace_contains_text(trace, "HIST-UI-STEER"), false)
      helpers.assert_eq(trace_contains_text(trace, "HIST-UI-FOLLOW"), false)
      helpers.assert_eq({ #rolled, #thread.historical_queue(th2.id) }, { 0, 2 })
    end)
  end
)

test(
  "copied historical prompt sends as fresh live item without inheriting old rollbacks",
  function()
    with_fault_ws("th-hist-copy", function(ctx)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "HistCopy" }))
      send_ok(thread, th.id, "HOLD:seed-hist-copy")
      local q_old = send_ok(thread, th.id, {
        text = "HIST-COPY-FOLLOW",
        refs = { "app.lua:1" },
        dedupe_key = "old-copy-dedupe-key",
        comment_ids = { "C-OLD" },
        comment_dispatches = { { id = "C-OLD", is_follow_up = false, text = "old comment" } },
        rework = { review_run_id = "rev-old", finding_ids = { "F-OLD" } },
      })

      local _, th2 = restart_workspace(ctx)
      local rolled = {}
      local unsub = thread.on_comment_rollback(function(_, dispatches)
        for _, d in ipairs(dispatches) do
          table.insert(rolled, d)
        end
      end)
      ctx.on_cleanup("unsub rollback", unsub)

      local copied = assert(thread.copy_historical_queue_item(th2.id, q_old.item.id))
      helpers.assert_eq({ copied.text, copied.refs[1] }, { "HIST-COPY-FOLLOW", "app.lua:1" })
      assert(copied.id == nil)
      assert(copied.dedupe_key == nil)
      assert(copied.comment_dispatches == nil)
      assert(copied.rework == nil)

      send_ok(thread, th2.id, "HOLD:copy-live")
      local fresh = send_ok(thread, th2.id, {
        text = copied.text .. " (edited)",
        refs = copied.refs,
        attachments = copied.attachments,
      })
      assert(fresh.item.id ~= q_old.item.id)
      assert(fresh.item.delivery_id ~= q_old.item.delivery_id)

      local w = assert(thread.withdraw_queue_item(th2.id, "follow_up", fresh.item.id))
      helpers.assert_eq({ w.count, #rolled, #thread.historical_queue(th2.id) }, { 1, 0, 1 })
      local _ = assert(thread.stop(th2.id))
    end)
  end
)

test(
  "set_plan and apply_plan_patch ignore historical queue items and reconcile live only",
  function()
    with_fault_ws("th-hist-plan-iso", function(ctx)
      local thread = require("pide.thread")
      local util = require("pide.util")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "HistPlan" }))
      send_ok(thread, th.id, "HOLD:seed-hist-plan")
      send_ok(thread, th.id, "HIST-PLAN-STEER", { steer = true })
      send_ok(thread, th.id, "HIST-PLAN-FOLLOW")

      local reopen_trace = util.normalize_path(ctx.run_dir .. "/hist-plan-reopen.jsonl")
      local _, th2 = restart_workspace(ctx, reopen_trace)
      send_ok(thread, th2.id, "HOLD:plan-live")

      local _ = assert(thread.set_plan(
        th2.id,
        thread.new_plan({
          goal = "Plan without live queue",
          items = { { id = "S1", title = "First step", status = "pending" } },
        })
      ))
      helpers.assert_eq(count_trace_cmds(helpers.read_jsonl(reopen_trace), "clear_queue"), 0)

      local live_q = send_ok(thread, th2.id, "LIVE-PLAN-FOLLOW")
      local patch_res = assert(thread.apply_plan_patch(th2.id, {
        expected_revision = 1,
        ops = { { op = "set_status", id = "S1", status = "in_progress" } },
      }))
      helpers.assert_eq({ patch_res.ok, patch_res.revision }, { true, 2 })

      local trace_after = {}
      helpers.wait_for(function()
        trace_after = helpers.read_jsonl(reopen_trace)
        local saw_clear = false
        for _, rec in ipairs(trace_after) do
          if rec.kind == "command" and rec.type == "clear_queue" then
            saw_clear = true
          elseif
            saw_clear
            and rec.kind == "command"
            and rec.type == "follow_up"
            and tostring(rec.message):find("LIVE-PLAN-FOLLOW", 1, true)
          then
            return true
          end
        end
        return false
      end, 3000, "only the new live queued item should be reconciled")

      helpers.assert_eq(count_trace_cmds(trace_after, "clear_queue"), 1)
      helpers.assert_eq(trace_contains_text(trace_after, "HIST-PLAN-STEER"), false)
      helpers.assert_eq(trace_contains_text(trace_after, "HIST-PLAN-FOLLOW"), false)
      helpers.assert_eq({ #thread.historical_queue(th2.id), th2.queue.follow_up[1].id }, {
        2,
        live_q.item.id,
      })
      local _ = assert(thread.stop(th2.id))
    end)
  end
)

test(
  "comment send and review rework on restored thread never replay or roll back history",
  function()
    with_fault_ws("th-hist-comment-rework", function(ctx)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")
      local util = require("pide.util")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "HistCommentRework" }))
      local c_old = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "app.lua",
        side = "modified",
        start_line = 1,
        end_line = 1,
        text = "HIST-OLD-COMMENT-TEXT",
      }))
      send_ok(thread, th.id, "HOLD:seed-hist-cr")
      local _ = assert(comments.send_comments({
        ws_id = ctx.ws.id,
        target_thread_id = th.id,
        comment_ids = { c_old.id },
        notify = false,
      }))
      send_ok(thread, th.id, {
        text = "HIST-OLD-REWORK-TEXT",
        rework = { review_run_id = "rev-hist-1", finding_ids = { "F-HIST-1" } },
      })

      local reopen_trace = util.normalize_path(ctx.run_dir .. "/hist-cr-reopen.jsonl")
      local ws2, th2 = restart_workspace(ctx, reopen_trace)
      local old_status = assert(comments.get(c_old.id)).status

      local rolled_ids = {}
      local unsub = thread.on_comment_rollback(function(_, dispatches)
        for _, d in ipairs(dispatches) do
          rolled_ids[d.id] = true
        end
      end)
      ctx.on_cleanup("unsub rollback", unsub)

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
        requirement = { kind = "issue", ref = "SPEC-1" },
      }))
      local _ = assert(review.land_findings(rev_run.review_run_id, {
        {
          axis = "spec",
          severity = "must_fix",
          file = "app.lua",
          range = { start_line = 1, end_line = 1 },
          summary = "LIVE-NEW-REWORK-FINDING",
          evidence = { kind = "file_line", ref = "app.lua:1", text = "local a = 1" },
        },
      }, { ws_id = ws2.id }))

      send_ok(thread, th2.id, "HOLD:live-cr")
      local _ = assert(comments.send_comments({
        ws_id = ws2.id,
        target_thread_id = th2.id,
        comment_ids = { c_new.id },
        notify = false,
      }))
      local rw = assert(review.route_rework(ws2.id, rev_run.review_run_id, { thread_id = th2.id }))
      helpers.assert_eq({ rw.route, rw.send_result.queued }, { "follow_up", true })

      local stop_res = assert(thread.stop(th2.id))
      helpers.assert_eq({ stop_res.count, rolled_ids[c_new.id], rolled_ids[c_old.id] }, { 2, true })
      helpers.assert_eq(assert(comments.get(c_old.id)).status, old_status)

      local trace = helpers.read_jsonl(reopen_trace)
      helpers.assert_eq(trace_contains_text(trace, "HIST-OLD-COMMENT-TEXT"), false)
      helpers.assert_eq(trace_contains_text(trace, "HIST-OLD-REWORK-TEXT"), false)
      helpers.assert_eq(trace_contains_text(trace, "LIVE-NEW-COMMENT-TEXT"), true)
      helpers.assert_eq(trace_contains_text(trace, "LIVE-NEW-REWORK-FINDING"), true)
    end)
  end
)

test(
  "reconnect after client crash isolates prior-client queue items from new connection",
  function()
    with_fault_ws({ prefix = "th-reconnect-isolate", trace_log = true }, function(ctx)
      local agent = require("pide.transport_pi")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ReconnectIsolate" }))
      send_ok(thread, th.id, "HOLD:conn-1")
      local old_a = send_ok(thread, th.id, { text = "old-queued-a" })
      send_ok(thread, th.id, { text = "old-queued-b" })
      local client1_id = thread.queue_state(th.id).client_id

      agent.stop_all({ grace_ms = 20, term_ms = 50 })
      helpers.wait_for(function()
        return th.status == "interrupted" or th.status == "failed"
      end, 4000, "client 1 exit should settle thread")

      helpers.assert_eq(thread.user_queue_count(th.id), 0)
      local hw, herr = thread.withdraw_queue_item(th.id, "follow_up", old_a.item.id)
      assert(hw == nil)
      helpers.assert_contains(tostring(herr), "historical")

      send_ok(thread, th.id, "HOLD:conn-2")
      local client2_id = thread.queue_state(th.id).client_id
      assert(client2_id ~= client1_id)

      local new_a = send_ok(thread, th.id, { text = "new-queued-a" })
      send_ok(thread, th.id, { text = "new-queued-b" })
      local _ = assert(thread.withdraw_queue_item(th.id, "follow_up", new_a.item.id))
      local _ = assert(thread.stop(th.id))

      local trace = helpers.read_jsonl(ctx.trace_log)
      local pids = {}
      for _, rec in ipairs(trace) do
        if rec.kind == "spawn" then
          table.insert(pids, rec.pid)
        end
      end
      helpers.assert_eq(#pids, 2)
      assert(pids[1] ~= pids[2])
      local leaked = false
      for _, rec in ipairs(trace) do
        if rec.pid == pids[2] and tostring(rec.message):find("old-queued-", 1, true) then
          leaked = true
        end
      end
      helpers.assert_eq(leaked, false)
    end)
  end
)

test("queue remove, clear, and reroute isolate historical items and handle offline live", function()
  with_fault_ws("th-queue-ops-offline-hist", function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "QueueOfflineHist" }))
    send_ok(thread, th.id, "HOLD:hist-seed")
    send_ok(thread, th.id, { text = "hist-one" })
    send_ok(thread, th.id, { text = "hist-two" })

    local _, th2 = restart_workspace(ctx)
    local hist_id = th2.historical_queue[1].id

    local h_rm, h_rm_err = thread.remove_queue_item(th2.id, "follow_up", hist_id)
    assert(h_rm == nil)
    helpers.assert_contains(tostring(h_rm_err), "historical")
    local h_rr, h_rr_err = thread.reroute_queue_item(th2.id, "follow_up", hist_id)
    assert(h_rr == nil)
    helpers.assert_contains(tostring(h_rr_err), "historical")
    local h_cl = assert(thread.clear_user_queue(th2.id))
    helpers.assert_eq({ h_cl.count, #th2.historical_queue }, { 0, 2 })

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
    local off_rm = assert(thread.remove_queue_item(th2.id, "follow_up", "q91"))
    local off_cl = assert(thread.clear_user_queue(th2.id))
    helpers.assert_eq({ off_rr.to_lane, off_rm.id, off_cl.count }, { "steering", "q91", 1 })
    helpers.assert_eq({ #th2.queue.steering, #th2.queue.follow_up, #th2.historical_queue }, {
      0,
      0,
      2,
    })
  end)
end)

test("stop refills Composer draft only with confirmed-unconsumed live user items", function()
  with_fault_ws({
    prefix = "th-stop-confirmed-only",
    reply_rules = {
      command_faults = {
        clear_queue = {
          {
            action = "accept",
            rewrite_removed = { steering = {}, followUp = { "stop-confirmed", "mismatch-stop" } },
          },
        },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th1 = assert(thread.create({ ws_id = ctx.ws.id, title = "StopConfirmed" }))
    send_ok(thread, th1.id, "HOLD:seed-hist")
    send_ok(thread, th1.id, "hist-never-refill")

    local _, th = restart_workspace(ctx)
    send_ok(thread, th.id, "HOLD:stop-phase")
    send_ok(thread, th.id, "stop-confirmed")
    local q_unk = send_ok(thread, th.id, "stop-unknown")

    local s_res = assert(thread.stop(th.id))
    helpers.assert_eq({ s_res.count, th.composer_draft }, { 1, "stop-confirmed" })
    assert(th.composer_draft:find("stop-unknown", 1, true) == nil)
    assert(th.composer_draft:find("hist-never-refill", 1, true) == nil)
    helpers.assert_eq(
      { #th.queue.follow_up, th.queue.follow_up[1].id, th.queue.follow_up[1].phase },
      { 1, q_unk.item.id, "unknown" }
    )
    helpers.assert_eq(#th.historical_queue, 1)
  end)
end)

test("compact refills Composer draft only with confirmed-unconsumed live user items", function()
  with_fault_ws({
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
    local thread = require("pide.thread")
    local th1 = assert(thread.create({ ws_id = ctx.ws.id, title = "CompactConfirmed" }))
    send_ok(thread, th1.id, "HOLD:seed-hist")
    send_ok(thread, th1.id, "hist-never-refill")

    local _, th = restart_workspace(ctx)
    send_ok(thread, th.id, "HOLD:compact-phase")
    send_ok(thread, th.id, "compact-confirmed")
    local q_unk = send_ok(thread, th.id, "compact-unknown")

    local c_res = assert(thread.compact(th.id))
    helpers.assert_eq({ c_res.compacted, c_res.rolled.count, th.composer_draft }, {
      true,
      1,
      "compact-confirmed",
    })
    assert(th.composer_draft:find("compact-unknown", 1, true) == nil)
    assert(th.composer_draft:find("hist-never-refill", 1, true) == nil)
    helpers.assert_eq(
      { #th.queue.follow_up, th.queue.follow_up[1].id, th.queue.follow_up[1].phase },
      { 1, q_unk.item.id, "unknown" }
    )
    helpers.assert_eq(#th.historical_queue, 1)
  end)
end)

suite.run()
