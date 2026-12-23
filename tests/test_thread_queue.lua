local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local uv = vim.uv

local SAMPLE_PNG = "\137PNG\r\n\26\n\0\0\0\rIHDR"

local suite = helpers.new_suite("thread queue")
local test = suite.test

local function write_binary(path, bytes)
  local fd = assert(uv.fs_open(path, "w", 420))
  assert(uv.fs_write(fd, bytes, 0))
  uv.fs_close(fd)
end

local function with_queue_ws(opts, fn)
  local ws_opts = type(opts) == "string" and { prefix = opts } or vim.deepcopy(opts or {})
  ws_opts.skip_git_cache_refresh = true
  helpers.with_workspace(ws_opts, fn)
end

local function collect_trace_turns(trace)
  local turns = {}
  for _, rec in ipairs(trace) do
    if rec.kind == "turn" then
      table.insert(turns, rec.message)
    end
  end
  return turns
end

local function count_trace_turns(trace, needle)
  local count = 0
  for _, rec in ipairs(trace) do
    if rec.kind == "turn" and tostring(rec.message):find(needle, 1, true) then
      count = count + 1
    end
  end
  return count
end

local function send_ok(thread, tid, payload, opts)
  return assert(thread.send(tid, payload, opts))
end

local function release_ok(th, gate)
  return assert(helpers.release_gate(th, gate))
end

local function seed_rework_finding(review, ws_id, th_id, summary)
  local rev_run = assert(review.create_review_run({
    ws_id = ws_id,
    thread_id = th_id,
    axes = { standards = true, spec = false },
  }))
  local landed = assert(review.land_findings(rev_run.review_run_id, {
    {
      axis = "standards",
      severity = "must_fix",
      file = "app.lua",
      range = { start_line = 1, end_line = 1 },
      summary = summary,
      evidence = { kind = "file_line", ref = "app.lua:1", text = "local a = 1" },
    },
  }, { ws_id = ws_id }))
  return rev_run, assert(landed.findings[1])
end

test(
  "running thread routes follow_up/steer queues, deduplicates, and cancels needs_input",
  function()
    with_queue_ws("th-routing", function(ctx)
      local thread = require("pide.thread")
      local t1 = assert(thread.create({ ws_id = ctx.ws.id, title = "Routing" }))
      local t2 = assert(thread.create({ ws_id = ctx.ws.id, title = "Other" }))

      send_ok(thread, t1.id, "HOLD:block")
      helpers.assert_eq(t1.status, "running")
      helpers.assert_eq(vim.o.busy, 1)

      local q1 = send_ok(thread, t1.id, {
        text = "follow item",
        refs = { "app.lua:1" },
        dedupe_key = "batch-1",
      })
      helpers.assert_eq({ q1.queued, q1.lane }, { true, "follow_up" })

      local dup_ok, dup_err = thread.send(t1.id, { text = "follow item", dedupe_key = "batch-1" })
      assert(dup_ok == nil)
      helpers.assert_eq(dup_err, "duplicate_queue_item")

      local q2 = send_ok(thread, t1.id, { text = "steer item", refs = { "app.lua:2" } }, {
        steer = true,
      })
      helpers.assert_eq({ q2.queued, q2.lane }, { true, "steering" })
      helpers.assert_eq({ #t1.queue.steering, #t2.queue.steering }, { 1, 0 })

      local _ = assert(thread.stop(t1.id))
      helpers.assert_eq(vim.o.busy, 0)
      send_ok(thread, t1.id, "NEEDS_INPUT:confirm")
      helpers.wait_for(function()
        return t1.status == "needs_input"
      end, 3000, "thread should enter needs_input")

      send_ok(thread, t1.id, "override input")
      assert(t1.pending_ui_request == nil)
      helpers.wait_for(function()
        return t1.status == "idle"
      end, 3000, "override should settle to idle")
    end)
  end
)

test(
  "withdraw and stop roll back user queues and comments without touching queue.system",
  function()
    with_queue_ws("th-rollback-stop", function(ctx)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "RollbackStop" }))
      table.insert(th.queue.system, { id = "sys-1", text = "subagent finished" })

      local rolled_dispatches = {}
      thread.on_comment_rollback(function(_, dispatches)
        for _, d in ipairs(dispatches) do
          table.insert(rolled_dispatches, d)
        end
      end)

      send_ok(thread, th.id, "HOLD:1")
      th.composer_draft = "existing"
      th.composer_refs = { "ref:a" }
      local q_a = send_ok(thread, th.id, {
        text = "first-send comment",
        refs = { "ref:a", "ref:b" },
        comment_ids = { "C-1" },
        comment_dispatches = { { id = "C-1", is_follow_up = false, text = "fix auth" } },
      })
      send_ok(thread, th.id, {
        text = "follow-up comment",
        refs = { "ref:b", "ref:c" },
        comment_ids = { "C-2" },
        comment_dispatches = { { id = "C-2", is_follow_up = true, text = "also handle nil" } },
      }, { steer = true })

      local w_res = assert(thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id))
      helpers.assert_eq(w_res.count, 1)
      helpers.assert_eq(th.composer_draft, "existing\nfirst-send comment")
      helpers.assert_eq({ #th.composer_refs, #th.queue.follow_up, #th.queue.steering }, { 2, 0, 1 })
      helpers.assert_eq(
        { rolled_dispatches[1].id, rolled_dispatches[1].is_follow_up },
        { "C-1", false }
      )

      local s_res = assert(thread.stop(th.id))
      helpers.assert_eq({ s_res.count, th.status }, { 1, "idle" })
      helpers.assert_contains(th.composer_draft, "follow-up comment")
      helpers.assert_eq(#th.composer_refs, 3)
      helpers.assert_eq(
        { rolled_dispatches[2].id, rolled_dispatches[2].is_follow_up },
        { "C-2", true }
      )
      helpers.assert_eq({ #th.queue.system, th.queue.system[1].id }, { 1, "sys-1" })
    end)
  end
)

test(
  "enqueue_system enforces guards, deduplicates retained items, and isolates user lanes",
  function()
    with_queue_ws("th-sys-dedupe", function(ctx)
      local thread = require("pide.thread")
      local miss_item, miss_err = thread.enqueue_system("th-missing", {
        kind = "notice",
        text = "ignored",
        source = { domain = "thread", thread_id = "th-missing" },
        dedupe_key = "miss-1",
      })
      assert(miss_item == nil)
      helpers.assert_eq(type(miss_err), "string")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "SysDedupe" }))
      ctx.on_cleanup("restore read_only", function()
        ctx.ws.store.read_only = false
      end)
      ctx.ws.store.read_only = true
      local ro_item, ro_err = thread.enqueue_system(th.id, {
        kind = "notice",
        text = "blocked",
        source = { domain = "thread", thread_id = th.id },
        dedupe_key = "ro-1",
      })
      ctx.ws.store.read_only = false
      assert(ro_item == nil)
      helpers.assert_eq(ro_err, "read_only")

      local s1 = assert(thread.enqueue_system(th.id, {
        kind = "run_result",
        text = "subagent done",
        source = { domain = "subagents", run_id = "r-1" },
        evidence = { "app.lua:1" },
        dedupe_key = "shared-key",
      }))
      local dup_pending = assert(thread.enqueue_system(th.id, {
        kind = "run_result",
        text = "duplicate pending",
        source = { domain = "subagents", run_id = "r-1" },
        dedupe_key = "shared-key",
      }))
      helpers.assert_eq(dup_pending, s1)
      helpers.assert_eq(thread.has_dedupe_key(th.id, "shared-key"), false)

      local w_res, w_err = thread.withdraw_queue_item(th.id, "system", s1.id)
      assert(w_res == nil)
      helpers.assert_eq(w_err, "cannot withdraw from lane: system")

      local _ = assert(thread.stop(th.id))
      local _ = assert(thread.compact(th.id))
      send_ok(thread, th.id, { text = "deliver now", dedupe_key = "shared-key" })
      helpers.wait_for(function()
        return th.status == "idle" and #th.messages == 2
      end, 3000, "system item should deliver")
      helpers.assert_eq(s1.delivered, true)

      local dup_done = assert(thread.enqueue_system(th.id, {
        kind = "run_result",
        text = "dup after",
        source = { domain = "subagents", run_id = "r-1" },
        dedupe_key = "shared-key",
      }))
      helpers.assert_eq(dup_done, s1)
      helpers.assert_eq(#th.queue.system, 1)
    end)
  end
)

test(
  "system delivery folds on non-slash prompts, escapes closing tag, and skips slash commands",
  function()
    with_queue_ws({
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

      send_ok(thread, th.id, "/ext")
      helpers.assert_eq({ th.status, item.delivered }, { "idle", false })

      send_ok(thread, th.id, "/echo")
      helpers.wait_for(function()
        return th.status == "idle" and #th.messages == 2
      end, 3000, "slash echo should finish")
      helpers.assert_eq({ th.messages[1].text, item.delivered }, { "/echo", false })

      send_ok(thread, th.id, "normal prompt")
      helpers.wait_for(function()
        return th.status == "idle" and #th.messages == 4
      end, 3000, "normal prompt should finish")

      local wire = th.messages[3].text
      helpers.assert_match(
        wire,
        '^<pide%-system%-updates version="1">\npide%-system%-keys: %["esc%-1"%]\n'
      )
      helpers.assert_contains(wire, "[run_result | subagents:r-esc | id=s1 | partial=true]")
      helpers.assert_contains(wire, "<\\/pide-system-updates>")
      helpers.assert_contains(
        wire,
        "Evidence:\n- app.lua:1\n</pide-system-updates>\n\nnormal prompt"
      )
      helpers.assert_eq(item.text, raw_text)
      helpers.assert_eq({ item.delivered, type(item.delivered_at) }, { true, "number" })
    end)
  end
)

test("priority re-folding covers running enqueue_system, steer preemption, and withdraw", function()
  with_queue_ws({
    prefix = "th-sys-priority",
    reply_rules = {
      rules = {
        { contains = "slow-turn", gate = "sys-prio", reply = "slow-done" },
        { contains = "steer-2", reply = "s2-done" },
        { contains = "fu-1", reply = "fu1-done" },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "PriorityFold" }))

    send_ok(thread, th.id, "slow-turn")
    local q_fu = send_ok(thread, th.id, "fu-1")
    assert(q_fu.item.folded_system_ids == nil)

    local sys = assert(thread.enqueue_system(th.id, {
      kind = "run_result",
      text = "arrived while running",
      source = { domain = "subagents", run_id = "r-live" },
      dedupe_key = "sys-live",
    }))
    helpers.assert_eq(q_fu.item.folded_system_ids, { sys.id })

    local q_s1 = send_ok(thread, th.id, "steer-1", { steer = true })
    assert(q_fu.item.folded_system_ids == nil)
    helpers.assert_eq(q_s1.item.folded_system_ids, { sys.id })

    local q_s2 = send_ok(thread, th.id, "steer-2", { steer = true })
    assert(q_s2.item.folded_system_ids == nil)

    local _ = assert(thread.withdraw_queue_item(th.id, "steering", q_s1.item.id))
    helpers.assert_eq(th.composer_draft, "steer-1")
    helpers.assert_eq(q_s2.item.folded_system_ids, { sys.id })

    release_ok(th, "sys-prio")
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages == 6
    end, 4000, "queued turns should drain after gate release")

    helpers.assert_contains(th.messages[3].text, "sys-live")
    helpers.assert_eq(vim.endswith(th.messages[3].text, "\n\nsteer-2"), true)
    helpers.assert_eq(th.messages[5].text, "fu-1")
    helpers.assert_eq(sys.delivered, true)
  end)
end)

test("needs_input resume folds queued system item into follow-up without duplication", function()
  with_queue_ws({
    prefix = "th-sys-ni-resume",
    reply_rules = {
      rules = {
        { contains = "prep-turn", gate = "prep-resume", reply = "prep-done" },
        { contains = "after-ui", reply = "after-ui-done" },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "NeedsInputResume" }))

    send_ok(thread, th.id, "prep-turn")
    send_ok(thread, th.id, "NEEDS_INPUT:confirm")
    send_ok(thread, th.id, "after-ui")
    release_ok(th, "prep-resume")
    helpers.wait_for(function()
      return th.status == "needs_input" and #th.queue.follow_up == 1
    end, 3000, "thread should pause at needs_input")

    local sys_resume = assert(thread.enqueue_system(th.id, {
      kind = "background_result",
      text = "bg finished during needs_input",
      source = { domain = "background", task_id = "bg-ui" },
      dedupe_key = "sys-during-ui",
    }))
    helpers.assert_eq({ th.status, sys_resume.delivered }, { "needs_input", false })

    local _ = assert(thread.extension_ui_response(th.id, { confirmed = true }))
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages == 6
    end, 4000, "resumed turn and follow-up should complete")

    helpers.assert_match(th.messages[5].text, '^<pide%-system%-updates version="1">\n')
    helpers.assert_contains(th.messages[5].text, "sys-during-ui")
    helpers.assert_eq(vim.endswith(th.messages[5].text, "\n\nafter-ui"), true)
    helpers.assert_eq(sys_resume.delivered, true)
  end)
end)

test("needs_input override delivers queued system item once without duplication", function()
  with_queue_ws({
    prefix = "th-sys-ni-override",
    reply_rules = {
      rules = {
        { contains = "prep-turn", gate = "prep-ovr", reply = "prep-done" },
        { contains = "override-now", gate = "ovr-turn", reply = "override-done" },
        { contains = "queued-after", reply = "queued-after-done" },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "NeedsInputOverride" }))

    send_ok(thread, th.id, "prep-turn")
    send_ok(thread, th.id, "NEEDS_INPUT:confirm")
    send_ok(thread, th.id, "queued-after")
    local sys_ovr = assert(thread.enqueue_system(th.id, {
      kind = "run_result",
      text = "override delivery",
      source = { domain = "subagents", run_id = "r-ovr" },
      dedupe_key = "sys-override",
    }))
    release_ok(th, "prep-ovr")
    helpers.wait_for(function()
      return th.status == "needs_input" and #th.queue.follow_up == 1
    end, 3000, "thread should pause at needs_input")

    send_ok(thread, th.id, "override-now")
    release_ok(th, "ovr-turn")
    helpers.wait_for(function()
      return th.status == "idle" and #th.queue.follow_up == 0 and sys_ovr.delivered == true
    end, 4000, "override turn should settle and deliver system item")

    local occurrences = 0
    for _, msg in ipairs(th.messages) do
      if msg.role == "user" and msg.text:find("sys-override", 1, true) then
        occurrences = occurrences + 1
      end
    end
    helpers.assert_eq(occurrences, 1)
  end)
end)

test("withdrawing queued A executes remaining B once with original attachments and refs", function()
  with_queue_ws({
    prefix = "th-withdraw-exec-once",
    trace_log = true,
    reply_rules = {
      emit_queue_update = true,
      rules = {
        { contains = "active-hold", gate = "w-once", reply = "active-done" },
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
    send_ok(thread, th.id, "active-hold")
    local q_a = send_ok(thread, th.id, { text = "queued-a", refs = { "ref:a" } })
    local q_b = send_ok(thread, th.id, {
      text = "queued-b",
      refs = { "ref:b" },
      attachments = { img_b },
    })
    local q_s = send_ok(thread, th.id, { text = "steer-s" }, { steer = true })

    local w_res = assert(thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id))
    helpers.assert_eq({ w_res.count, w_res.status }, { 1, "withdrawn" })
    helpers.assert_eq(th.composer_draft, "queued-a")
    helpers.assert_eq(#w_res.reconciliation.confirmed, 2)
    helpers.assert_eq({ q_s.item.phase, q_b.item.phase }, { "queued", "queued" })

    release_ok(th, "w-once")
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages == 6
    end, 6000, "steer-s and queued-b should execute once in lane order")

    helpers.assert_eq({ th.messages[3].text, th.messages[4].text }, { "steer-s", "done-s" })
    helpers.assert_eq({ th.messages[5].text, th.messages[6].text }, { "queued-b", "done-b" })
    helpers.assert_eq(th.messages[5].images[1].mime_type, "image/png")

    local trace = helpers.read_jsonl(ctx.trace_log)
    helpers.assert_eq({
      count_trace_turns(trace, "queued-a"),
      count_trace_turns(trace, "queued-b"),
      count_trace_turns(trace, "steer-s"),
    }, { 0, 1, 1 })
  end)
end)

test("enqueue rejection preserves editable draft without mutating local queue", function()
  with_queue_ws({
    prefix = "th-enqueue-reject",
    reply_rules = {
      rules = {
        { contains = "active-hold", gate = "enq-rej", reply = "active-done" },
      },
      command_faults = {
        follow_up = { { action = "reject", error = "queue full" } },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "EnqueueReject" }))

    local outcomes = {}
    local unsub = thread.on_delivery_outcome(function(_, ev)
      table.insert(outcomes, ev.outcome)
    end)
    ctx.on_cleanup("unsub outcome", unsub)

    th.composer_draft = "editable-draft"
    send_ok(thread, th.id, "active-hold")

    local rej_res, rej_err = thread.send(th.id, { text = "will-reject" })
    assert(rej_res == nil)
    helpers.assert_contains(tostring(rej_err), "queue full")
    helpers.assert_eq(#th.queue.follow_up, 0)
    helpers.assert_eq(th.composer_draft, "editable-draft")
    helpers.assert_contains(outcomes, "rejected")

    local _ = assert(thread.abort(th.id))
  end)
end)

test("handled disposition on queued send is never retained in local queue or replayed", function()
  with_queue_ws({
    prefix = "th-enqueue-handled",
    trace_log = true,
    reply_rules = {
      rules = {
        { contains = "active-hold", gate = "enq-hand", reply = "active-done" },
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
    ctx.on_cleanup("unsub outcome", unsub)

    send_ok(thread, th.id, "active-hold")
    local hand_res = send_ok(thread, th.id, { text = "/handled-fu" })
    helpers.assert_eq({ hand_res.queued, hand_res.disposition }, { false, "handled" })
    helpers.assert_eq(#th.queue.follow_up, 0)

    local q_a = send_ok(thread, th.id, { text = "queued-a" })
    send_ok(thread, th.id, { text = "queued-b" })
    local _ = assert(thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id))

    release_ok(th, "enq-hand")
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages == 4
    end, 6000, "only active-hold and queued-b should complete")

    local handled_cmds = 0
    for _, rec in ipairs(helpers.read_jsonl(ctx.trace_log)) do
      if rec.kind == "command" and rec.type == "follow_up" and rec.message == "/handled-fu" then
        handled_cmds = handled_cmds + 1
      end
    end
    helpers.assert_eq(handled_cmds, 1)
    helpers.assert_contains(outcomes, "handled")
    helpers.assert_contains(outcomes, "withdrawn")
    helpers.assert_contains(outcomes, "replay_confirmed")
  end)
end)

test("pre-flight refuses selective withdraw on identical text with distinct identity", function()
  with_queue_ws({
    prefix = "th-preflight-ambig",
    trace_log = true,
  }, function(ctx)
    local thread = require("pide.thread")
    local img1 = ctx.repo .. "/one.png"
    local img2 = ctx.repo .. "/two.png"
    write_binary(img1, SAMPLE_PNG)
    write_binary(img2, SAMPLE_PNG)

    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "PreflightAmbig" }))
    send_ok(thread, th.id, "HOLD:ambig")

    local q1 = send_ok(thread, th.id, {
      text = "same prompt",
      attachments = { img1 },
      comment_ids = { "C-1" },
    })
    send_ok(thread, th.id, {
      text = "same prompt",
      attachments = { img2 },
      comment_ids = { "C-2" },
    })
    local q3 = send_ok(thread, th.id, { text = "distinct prompt" })

    local w1, err1 = thread.withdraw_queue_item(th.id, "follow_up", q1.item.id)
    assert(w1 == nil)
    helpers.assert_contains(tostring(err1), "ambiguous")

    local w3, err3 = thread.withdraw_queue_item(th.id, "follow_up", q3.item.id)
    assert(w3 == nil)
    helpers.assert_contains(tostring(err3), "ambiguous")
    helpers.assert_eq({ #th.queue.follow_up, th.composer_draft }, { 3, "" })

    local clear_cmds = 0
    for _, rec in ipairs(helpers.read_jsonl(ctx.trace_log)) do
      if rec.kind == "command" and rec.type == "clear_queue" then
        clear_cmds = clear_cmds + 1
      end
    end
    helpers.assert_eq(clear_cmds, 0)
    local _ = assert(thread.abort(th.id))
  end)
end)

test(
  "mid-flight consumption before clear_queue reports consumed and replays remaining once",
  function()
    with_queue_ws({
      prefix = "th-midflight-consume",
      trace_log = true,
      reply_rules = {
        emit_queue_update = true,
        rules = {
          { contains = "active-hold", gate = "mid-consume", reply = "active-done" },
          { contains = "queued-a", reply = "done-a" },
          { contains = "queued-b", reply = "done-b" },
        },
        command_faults = {
          clear_queue = { { action = "accept", consume_head_lane = "follow_up" } },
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
      send_ok(thread, th.id, "active-hold")
      local q_a = send_ok(thread, th.id, {
        text = "queued-a",
        comment_ids = { "C-Race" },
        comment_dispatches = { { id = "C-Race", mode = "initial", prev_text = "" } },
      })
      send_ok(thread, th.id, { text = "queued-b" })

      local w_res, w_err = thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id)
      assert(w_res == nil)
      helpers.assert_contains(tostring(w_err), "already consumed")
      helpers.assert_eq({ th.composer_draft, #rolled_comments }, { "keep-me", 0 })
      helpers.assert_eq({ #th.queue.follow_up, th.queue.follow_up[1].text }, { 1, "queued-b" })

      release_ok(th, "mid-consume")
      helpers.wait_for(function()
        return th.status == "idle"
      end, 6000, "thread should settle after replayed queued-b executes")

      local trace = helpers.read_jsonl(ctx.trace_log)
      helpers.assert_eq({
        count_trace_turns(trace, "queued-a"),
        count_trace_turns(trace, "queued-b"),
      }, { 1, 1 })
    end)
  end
)

test("partial replay failure isolates rejected and unknown items while confirming peers", function()
  with_queue_ws({
    prefix = "th-partial-replay",
    trace_log = true,
    reply_rules = {
      rules = {
        { contains = "active-hold", gate = "partial-rep", reply = "active-done" },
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

    send_ok(thread, th.id, "active-hold")
    local q_a = send_ok(thread, th.id, { text = "queued-a" })
    local q_b = send_ok(thread, th.id, {
      text = "queued-b",
      comment_ids = { "C-FailB" },
      comment_dispatches = { { id = "C-FailB", mode = "initial", prev_text = "" } },
    })
    local q_c = send_ok(thread, th.id, {
      text = "queued-c",
      comment_ids = { "C-UnkC" },
      comment_dispatches = { { id = "C-UnkC", mode = "initial", prev_text = "" } },
    })
    local q_d = send_ok(thread, th.id, { text = "queued-d" })

    local w_res = assert(
      thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id, { replay_timeout_ms = 300 })
    )
    helpers.assert_eq(w_res.status, "partial")
    helpers.assert_eq(w_res.reconciliation.failed[1].id, q_b.item.id)
    helpers.assert_contains(w_res.reconciliation.failed[1].reason, "quota exceeded")
    helpers.assert_eq(w_res.reconciliation.unknown[1].id, q_c.item.id)
    helpers.assert_contains(w_res.reconciliation.unknown[1].reason, "rpc timeout")
    helpers.assert_eq(w_res.reconciliation.confirmed[1].id, q_d.item.id)
    helpers.assert_contains(th.composer_draft, "queued-a")
    helpers.assert_contains(th.composer_draft, "queued-b")
    assert(th.composer_draft:find("queued-c", 1, true) == nil)
    helpers.assert_eq(rolled_ids, { "C-FailB" })
    helpers.assert_eq({ q_c.item.phase, q_c.item.unknown_reason, q_d.item.phase }, {
      "unknown",
      "rpc timeout",
      "queued",
    })
    local _ = assert(thread.abort(th.id))
  end)
end)

test("wire text mismatch on clear_queue marks unmatched item unknown without inferring", function()
  with_queue_ws({
    prefix = "th-wire-mismatch",
    trace_log = true,
    reply_rules = {
      command_faults = {
        clear_queue = {
          {
            action = "accept",
            rewrite_removed = { steering = {}, followUp = { "ext-rewritten-a", "queued-b" } },
          },
        },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "WireMismatch" }))

    send_ok(thread, th.id, "HOLD:mismatch")
    local q_a = send_ok(thread, th.id, { text = "queued-a" })
    local q_b = send_ok(thread, th.id, { text = "queued-b" })

    local w_res, w_err = thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id)
    assert(w_res == nil)
    helpers.assert_contains(tostring(w_err), "unknown")
    helpers.assert_contains(tostring(w_err), "wire text mismatch")
    helpers.assert_eq({ th.composer_draft, q_a.item.phase, q_b.item.phase }, {
      "",
      "unknown",
      "queued",
    })

    local send_a, send_b = 0, 0
    for _, rec in ipairs(helpers.read_jsonl(ctx.trace_log)) do
      if rec.kind == "command" and rec.type == "follow_up" then
        if rec.message == "queued-a" then
          send_a = send_a + 1
        elseif rec.message == "queued-b" then
          send_b = send_b + 1
        end
      end
    end
    helpers.assert_eq({ send_a, send_b }, { 1, 2 })
    local _ = assert(thread.abort(th.id))
  end)
end)

test("re-entrant queue mutation during in-flight clear_queue is rejected", function()
  with_queue_ws({
    prefix = "th-reentrant-guard",
    reply_rules = {
      command_faults = {
        clear_queue = { { action = "accept", delay_ms = 180 } },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ReentrantGuard" }))

    send_ok(thread, th.id, "HOLD:reentrant")
    local q_a = send_ok(thread, th.id, { text = "queued-a" })
    local q_b = send_ok(thread, th.id, { text = "queued-b" })

    local reentrant_res, reentrant_err = "unset", nil
    vim.defer_fn(function()
      reentrant_res, reentrant_err = thread.withdraw_queue_item(th.id, "follow_up", q_b.item.id)
    end, 30)

    local w_res = assert(thread.withdraw_queue_item(th.id, "follow_up", 1))
    helpers.assert_eq({ w_res.count, th.composer_draft }, { 1, "queued-a" })
    assert(reentrant_res == nil)
    helpers.assert_contains(tostring(reentrant_err), "in progress")
    helpers.assert_eq({ #th.queue.follow_up, th.queue.follow_up[1].id }, { 1, q_b.item.id })
    helpers.assert_eq(q_a.item.phase, "withdrawn")
    local _ = assert(thread.abort(th.id))
  end)
end)

test("one-at-a-time queue mode from Pi get_state runs follow-up items in separate turns", function()
  with_queue_ws({
    prefix = "th-mode-one",
    trace_log = true,
    reply_rules = {
      steering_mode = "one-at-a-time",
      follow_up_mode = "one-at-a-time",
      rules = {
        { contains = "first-turn", gate = "mode-one", reply = "first-done" },
        { contains = "fu-1", reply = "r1" },
        { contains = "fu-2", reply = "r2" },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ModeOne" }))
    helpers.assert_eq(thread.queue_modes(th.id), { steering = "unknown", follow_up = "unknown" })

    send_ok(thread, th.id, "first-turn")
    helpers.assert_eq(
      thread.queue_modes(th.id),
      { steering = "one-at-a-time", follow_up = "one-at-a-time" }
    )
    send_ok(thread, th.id, "fu-1")
    send_ok(thread, th.id, "fu-2")
    release_ok(th, "mode-one")

    helpers.wait_for(function()
      return th.status == "idle" and #th.messages == 6
    end, 6000, "one-at-a-time mode should execute fu-1 and fu-2 in separate turns")
    helpers.assert_eq({ th.messages[4].text, th.messages[6].text }, { "r1", "r2" })

    local mode_sets = 0
    for _, rec in ipairs(helpers.read_jsonl(ctx.trace_log)) do
      if rec.type == "set_steering_mode" or rec.type == "set_follow_up_mode" then
        mode_sets = mode_sets + 1
      end
    end
    helpers.assert_eq(mode_sets, 0)
  end)
end)

test("all queue mode from Pi get_state batches follow-up items in one turn", function()
  with_queue_ws({
    prefix = "th-mode-all",
    reply_rules = {
      steering_mode = "all",
      follow_up_mode = "all",
      rules = {
        { contains = "first-turn", gate = "mode-all", reply = "first-done" },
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

    send_ok(thread, th.id, "first-turn")
    helpers.assert_eq(thread.queue_modes(th.id), { steering = "all", follow_up = "all" })

    local sys_item = assert(thread.enqueue_system(th.id, {
      kind = "notice",
      text = "batch sys",
      source = { domain = "thread", thread_id = th.id },
      dedupe_key = "sys-mode-all",
    }))
    send_ok(thread, th.id, { text = "fu-1", comment_ids = { "C-All1" } })
    send_ok(thread, th.id, { text = "fu-2", comment_ids = { "C-All2" } })
    release_ok(th, "mode-all")

    helpers.wait_for(function()
      return th.status == "idle" and #th.messages == 5
    end, 6000, "all mode should consume fu-1 and fu-2 in one batch assistant turn")
    helpers.assert_eq({ th.messages[5].role, th.messages[5].text }, { "assistant", "batch:r1|r2" })
    helpers.assert_eq(sys_item.delivered, true)
    helpers.assert_eq(completed_comment_ids, { "C-All1", "C-All2" })
  end)
end)

test(
  "system delivery advances only on actual consumption, not reject, handled, or withdraw",
  function()
    with_queue_ws({
      prefix = "th-sys-actual-consume",
      trace_log = true,
      reply_rules = {
        rules = {
          { contains = "active-hold", gate = "sys-actual", reply = "active-done" },
          { contains = "/handled-cmd", disposition = "handled" },
          { contains = "queued-a", reply = "done-a" },
          { contains = "queued-b", reply = "done-b" },
        },
        command_faults = {
          follow_up = { { action = "reject", error = "rejected once" } },
        },
      },
    }, function(ctx)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "SysActual" }))

      send_ok(thread, th.id, "active-hold")
      local sys_item = assert(thread.enqueue_system(th.id, {
        kind = "background_result",
        text = "checks passed",
        source = { domain = "background", task_id = "bg-actual" },
        dedupe_key = "sys-actual-1",
      }))

      assert(thread.send(th.id, "will-reject") == nil)
      helpers.assert_eq(sys_item.delivered, false)

      local h = send_ok(thread, th.id, "/handled-cmd")
      helpers.assert_eq({ h.disposition, sys_item.delivered }, { "handled", false })

      local q_a = send_ok(thread, th.id, "queued-a")
      send_ok(thread, th.id, "queued-b")
      local _ = assert(thread.withdraw_queue_item(th.id, "follow_up", q_a.item.id))
      helpers.assert_eq({ sys_item.delivered, #th.queue.system }, { false, 1 })

      release_ok(th, "sys-actual")
      helpers.wait_for(function()
        return th.status == "idle" and sys_item.delivered == true
      end, 6000, "system item should mark delivered only after queued-b is consumed")
      helpers.assert_eq(count_trace_turns(helpers.read_jsonl(ctx.trace_log), "sys-actual-1"), 1)
    end)
  end
)

test("withdraw options control draft refill and business comment rollback independently", function()
  with_queue_ws("th-separate-rollback", function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "SeparateRollback" }))

    local rolled_ids = {}
    thread.on_comment_rollback(function(_, dispatches)
      for _, d in ipairs(dispatches) do
        table.insert(rolled_ids, d.id)
      end
    end)

    send_ok(thread, th.id, "HOLD:sep")
    local q1 = send_ok(thread, th.id, {
      text = "business-only",
      comment_ids = { "C-Biz" },
      comment_dispatches = { { id = "C-Biz", mode = "initial", prev_text = "" } },
    })
    local q2 = send_ok(thread, th.id, {
      text = "draft-only",
      comment_ids = { "C-Draft" },
      comment_dispatches = { { id = "C-Draft", mode = "initial", prev_text = "" } },
    })

    local r1 = assert(thread.withdraw_queue_item(th.id, "follow_up", q1.item.id, {
      refill_draft = false,
      rollback_business = true,
    }))
    helpers.assert_eq({ r1.count, th.composer_draft }, { 1, "" })
    helpers.assert_eq(rolled_ids, { "C-Biz" })

    local r2 = assert(thread.withdraw_queue_item(th.id, "follow_up", q2.item.id, {
      refill_draft = true,
      rollback_business = false,
    }))
    helpers.assert_eq({ r2.count, th.composer_draft }, { 1, "draft-only" })
    helpers.assert_eq(rolled_ids, { "C-Biz" })
    local _ = assert(thread.abort(th.id))
  end)
end)

test(
  "delivery outcome listener failure records pending_reconcile and persists across restart",
  function()
    with_queue_ws("th-pending-reconcile-persist", function(ctx)
      local pide = require("pide")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "PendingReconcilePersist" }))
      send_ok(thread, th.id, "HOLD:reconcile")
      local q1 = send_ok(thread, th.id, { text = "queued-reconcile" })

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
      ctx.on_cleanup("unsub listeners", function()
        unsub_bad()
        unsub_ev()
      end)

      local r = assert(thread.withdraw_queue_item(th.id, "follow_up", q1.item.id))
      helpers.assert_eq(r.pending_reconcile, true)
      helpers.assert_contains(r.listener_errors[1], "subscriber boom")
      helpers.assert_eq({ #pending_events, #thread.queue_state(th.id).pending_reconcile }, { 1, 1 })

      unsub_bad()
      unsub_ev()
      local _ = assert(thread.abort(th.id))

      workspace.current().store:close()
      helpers.reset_all_modules()
      pide.setup({ agent = { command = ctx.cmd } })
      local ws_next = assert(workspace.open_default(ctx.repo, {
        silent = true,
        skip_git_cache_refresh = true,
      }))
      local restored = assert(thread.restore_workspace(ws_next))
      local rec_list = thread.queue_state(restored[1].id).pending_reconcile
      helpers.assert_eq({ #rec_list, rec_list[1].op }, { 1, "withdraw" })
      helpers.assert_contains(rec_list[1].listener_errors[1], "subscriber boom")
    end)
  end
)

test(
  "needs_input override rolls back cleared items when override prompt returns handled",
  function()
    with_queue_ws({
      prefix = "th-override-handled-rollback",
      reply_rules = {
        rules = {
          { contains = "prep-turn", gate = "ovr-handled", reply = "prep-done" },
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

      send_ok(thread, th.id, "prep-turn")
      send_ok(thread, th.id, "NEEDS_INPUT:confirm")
      send_ok(thread, th.id, {
        text = "queued-before-override",
        comment_ids = { "C-Ovr" },
        comment_dispatches = { { id = "C-Ovr", mode = "initial", prev_text = "" } },
      })
      release_ok(th, "ovr-handled")
      helpers.wait_for(function()
        return th.status == "needs_input" and #th.queue.follow_up == 1
      end, 3000, "thread should reach needs_input with queued follow_up")

      local ovr_res = send_ok(thread, th.id, "/handled-ovr")
      helpers.assert_eq(ovr_res.disposition, "handled")
      helpers.assert_eq(#th.queue.follow_up, 0)
      helpers.assert_contains(th.composer_draft, "queued-before-override")
      helpers.assert_eq(rolled_ids, { "C-Ovr" })
    end)
  end
)

test(
  "needs_input override rolls back cleared items when override prompt fails on same client",
  function()
    with_queue_ws({
      prefix = "th-override-fail-rollback",
      reply_rules = {
        rules = {
          { contains = "prep-turn", gate = "ovr-fail", reply = "prep-done" },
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

      send_ok(thread, th.id, "prep-turn")
      send_ok(thread, th.id, "NEEDS_INPUT:confirm")
      send_ok(thread, th.id, {
        text = "queued-before-fail",
        comment_ids = { "C-OvrFail" },
        comment_dispatches = { { id = "C-OvrFail", mode = "initial", prev_text = "" } },
      })
      release_ok(th, "ovr-fail")
      helpers.wait_for(function()
        return th.status == "needs_input" and #th.queue.follow_up == 1
      end, 3000, "thread should reach needs_input with queued follow_up")

      local ovr_res, ovr_err = thread.send(th.id, "override-fail")
      assert(ovr_res == nil)
      helpers.assert_contains(tostring(ovr_err), "override prompt failed")
      helpers.assert_eq(#th.queue.follow_up, 0)
      helpers.assert_contains(th.composer_draft, "queued-before-fail")
      helpers.assert_eq(rolled_ids, { "C-OvrFail" })
    end)
  end
)

test(
  "steer resync synchronous rejection preserves draft and emits rejected without rollback",
  function()
    with_queue_ws({
      prefix = "th-steer-resync-reject",
      reply_rules = {
        command_faults = {
          steer = { { action = "reject", error = "steer denied" } },
        },
      },
    }, function(ctx)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "SteerResyncReject" }))

      local rolled_ids, steer_outcomes, rejected_events = {}, {}, {}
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

      send_ok(thread, th.id, "HOLD:resync-rej")
      local _ = assert(thread.enqueue_system(th.id, {
        kind = "notice",
        text = "sys-fold",
        source = { domain = "thread", thread_id = th.id },
        dedupe_key = "sys-resync-rej",
      }))
      send_ok(thread, th.id, { text = "fu-with-sys" })

      th.composer_draft = "keep-editable"
      local s_res, s_err = thread.send(th.id, {
        text = "steer-will-reject",
        comment_ids = { "C-SteerRej" },
        comment_dispatches = { { id = "C-SteerRej", mode = "initial", prev_text = "" } },
      }, { steer = true })

      assert(s_res == nil)
      helpers.assert_contains(tostring(s_err), "steer denied")
      helpers.assert_eq({ th.composer_draft, #rolled_ids }, { "keep-editable", 0 })
      helpers.assert_eq(steer_outcomes, { "rejected" })
      helpers.assert_eq({ #rejected_events, #th.queue.steering, #th.queue.follow_up }, { 1, 0, 1 })
      local _ = assert(thread.abort(th.id))
    end)
  end
)

test("steer resync acceptance emits prompt_accepted and accepted delivery outcome", function()
  with_queue_ws("th-steer-resync-accept", function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "SteerResyncAccept" }))

    local steer_outcomes, accepted_events = {}, {}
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

    send_ok(thread, th.id, "HOLD:resync-acc")
    local _ = assert(thread.enqueue_system(th.id, {
      kind = "notice",
      text = "sys-fold-acc",
      source = { domain = "thread", thread_id = th.id },
      dedupe_key = "sys-resync-acc",
    }))
    send_ok(thread, th.id, { text = "fu-with-sys" })

    local s_res = send_ok(thread, th.id, { text = "steer-accepted" }, { steer = true })
    helpers.assert_eq({ s_res.accepted, s_res.status }, { true, "queued" })
    helpers.assert_eq(steer_outcomes, { "accepted" })
    helpers.assert_eq(
      { #accepted_events, accepted_events[1].delivery_id },
      { 1, s_res.delivery_id }
    )
    local _ = assert(thread.abort(th.id))
  end)
end)

-- remove_queue_item

test(
  "remove_queue_item rolls back initial and follow-up comments without touching draft",
  function()
    with_queue_ws({
      prefix = "th-rm-comments",
      reply_rules = {
        rules = {
          { contains = "first-comment-turn", reply = "[C-2] first reply" },
        },
      },
    }, function(ctx)
      local comments = require("pide.comments")
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "RmComments" }))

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
      local _ = assert(comments.send_comments({
        ws_id = ctx.ws.id,
        target_thread_id = th.id,
        comment_ids = { c_fu.id },
        notify = false,
      }))
      helpers.wait_for(function()
        local cur = comments.get(c_fu.id, ctx.ws.id)
        return (th.status == "idle" or th.status == "unread") and cur and #cur.messages == 2
      end, 4000, "initial comment turn should archive reply")
      local _ = assert(comments.set_follow_up(c_fu.id, "Follow-up to remove", ctx.ws.id))

      th.composer_draft = "existing-draft"
      send_ok(thread, th.id, "HOLD:rm-c")
      local _ = assert(comments.send_comments({
        ws_id = ctx.ws.id,
        target_thread_id = th.id,
        comment_ids = { c_init.id },
        steer = true,
        notify = false,
      }))
      local _ = assert(comments.send_comments({
        ws_id = ctx.ws.id,
        target_thread_id = th.id,
        comment_ids = { c_fu.id },
        notify = false,
      }))

      local steer_id = th.queue.steering[1].id
      local fu_id = th.queue.follow_up[1].id
      local rm_s = assert(thread.remove_queue_item(th.id, "steering", steer_id))
      local rm_f = assert(thread.remove_queue_item(th.id, "follow_up", fu_id))

      helpers.assert_eq(
        { rm_s.status, rm_s.id, rm_s.refilled_draft },
        { "removed", steer_id, false }
      )
      helpers.assert_eq({ rm_f.status, rm_f.refilled_draft }, { "removed", false })
      local c_init_after = assert(comments.get(c_init.id, ctx.ws.id))
      helpers.assert_eq({ c_init_after.persisted, c_init_after.queued }, { "draft", false })
      local c_fu_after = assert(comments.get(c_fu.id, ctx.ws.id))
      helpers.assert_eq(
        { c_fu_after.persisted, c_fu_after.draft_follow_up, #c_fu_after.messages },
        { "sent", "Follow-up to remove", 2 }
      )
      helpers.assert_eq(th.composer_draft, "existing-draft")
      local _ = assert(thread.abort(th.id))
    end)
  end
)

test("remove_queue_item rolls back review rework and plan nudge without touching draft", function()
  with_queue_ws("th-rm-rework-plan", function(ctx)
    local review = require("pide.review")
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "RmReworkPlan" }))

    local rev_run, finding = seed_rework_finding(review, ctx.ws.id, th.id, "Rework to remove")
    local plan = thread.new_plan({
      goal = "Ship queue ops",
      items = { { id = "p1", title = "Step 1", status = "in_progress" } },
    })
    local _ = assert(thread.set_plan(th.id, plan))

    th.composer_draft = "existing-draft"
    send_ok(thread, th.id, "HOLD:rm-rp")
    local rw = assert(review.route_rework(ctx.ws.id, rev_run.review_run_id, {
      thread_id = th.id,
      finding_ids = { finding.finding_id },
    }))
    local nudge = assert(thread.nudge_plan(th.id, { item_id = "p1" }))

    local rm_rw = assert(thread.remove_queue_item(th.id, "follow_up", rw.send_result.item.id))
    local rm_nudge = assert(thread.remove_queue_item(th.id, "follow_up", nudge.send_result.item.id))

    helpers.assert_eq({ rm_rw.delivery_id, rm_rw.refilled_draft }, { rw.delivery_id, false })
    local run_after = assert(review.get_review_run(rev_run.review_run_id, ctx.ws.id))
    assert(run_after.rework_delivery_id == nil)
    assert(run_after.rework_status == nil)
    local rw_hist = review.get_rework_dispatches(ctx.ws.id, rev_run.review_run_id)
    helpers.assert_eq({ #rw_hist, rw_hist[1].status }, { 1, "withdrawn" })

    helpers.assert_eq(
      { rm_nudge.delivery_id, rm_nudge.refilled_draft },
      { nudge.delivery_id, false }
    )
    assert(thread.get_plan_dispatch(th.id) == nil)
    local p_hist = assert(thread.get_plan_dispatches(th.id))
    helpers.assert_eq({ #p_hist, p_hist[1].status }, { 1, "withdrawn" })
    helpers.assert_eq(th.composer_draft, "existing-draft")
    local _ = assert(thread.abort(th.id))
  end)
end)

test(
  "remove_queue_item drops attachment item and delivers system queue once on survivor",
  function()
    with_queue_ws({
      prefix = "th-rm-att-sys",
      trace_log = true,
      reply_rules = {
        rules = {
          { contains = "active-hold", gate = "rm-att", reply = "hold-done" },
          { contains = "keep-follow", reply = "keep-done" },
        },
      },
    }, function(ctx)
      local thread = require("pide.thread")
      local img_draft = ctx.repo .. "/draft.png"
      local img_rm = ctx.repo .. "/rm.png"
      write_binary(img_draft, SAMPLE_PNG)
      write_binary(img_rm, SAMPLE_PNG)

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "RmAttSys" }))
      th.composer_draft = "existing-draft"
      th.composer_refs = { "ref:existing" }
      local _ = assert(thread.attach_image(th.id, img_draft))

      send_ok(thread, th.id, "active-hold")
      local sys_item = assert(thread.enqueue_system(th.id, {
        kind = "notice",
        text = "sys-once-remove",
        source = { domain = "thread", thread_id = th.id },
        dedupe_key = "sys-remove-once",
      }))
      local q_att = send_ok(thread, th.id, {
        text = "remove-with-att",
        refs = { "ref:drop" },
        attachments = { img_rm },
      })
      send_ok(thread, th.id, { text = "keep-follow" })

      local rm_att = assert(thread.remove_queue_item(th.id, "follow_up", q_att.item.id))
      helpers.assert_eq(rm_att.item.attachments[1].name, "rm.png")
      helpers.assert_eq(th.composer_draft, "existing-draft")
      helpers.assert_eq(th.composer_refs, { "ref:existing" })
      helpers.assert_eq({ #th.draft_attachments, th.draft_attachments[1].name }, { 1, "draft.png" })

      release_ok(th, "rm-att")
      helpers.wait_for(function()
        return (th.status == "idle" or th.status == "unread")
          and sys_item.delivered == true
          and #th.queue.follow_up == 0
      end, 5000, "surviving follow-up should deliver system item once")
      helpers.assert_eq(count_trace_turns(helpers.read_jsonl(ctx.trace_log), "sys-remove-once"), 1)
    end)
  end
)

-- clear_user_queue

test(
  "clear_user_queue clears both lanes, rolls back business items, and preserves draft",
  function()
    with_queue_ws("th-clear-full", function(ctx)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ClearFull" }))
      local c1 = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "app.lua",
        side = "modified",
        start_line = 1,
        end_line = 1,
        text = "Comment cleared",
      }))
      local rev_run, finding = seed_rework_finding(review, ctx.ws.id, th.id, "Rework cleared")

      th.composer_draft = "keep-composer"
      send_ok(thread, th.id, "HOLD:clear-all")
      local sys_item = assert(thread.enqueue_system(th.id, {
        kind = "notice",
        text = "sys-survives-clear",
        source = { domain = "thread", thread_id = th.id },
        dedupe_key = "sys-clear-keep",
      }))
      local _ = assert(comments.send_comments({
        ws_id = ctx.ws.id,
        target_thread_id = th.id,
        comment_ids = { c1.id },
        steer = true,
        notify = false,
      }))
      local _ = assert(review.route_rework(ctx.ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { finding.finding_id },
      }))
      local q_extra = send_ok(thread, th.id, { text = "extra-follow" })

      local res = assert(thread.clear_user_queue(th.id))
      helpers.assert_eq({ res.ok, res.status, res.count, res.removed_count }, {
        true,
        "cleared",
        3,
        3,
      })
      helpers.assert_eq(
        { res.refilled_draft, #res.remaining_ids, #res.unknown_ids },
        { false, 0, 0 }
      )
      helpers.assert_eq({ res.comment_ids, res.rework_ids }, {
        { c1.id },
        { rev_run.review_run_id },
      })
      helpers.assert_eq({ q_extra.item.phase, #th.queue.steering, #th.queue.follow_up }, {
        "drained",
        0,
        0,
      })
      helpers.assert_eq({ #th.queue.system, sys_item.delivered, th.composer_draft }, {
        1,
        false,
        "keep-composer",
      })
      helpers.assert_eq(assert(comments.get(c1.id, ctx.ws.id)).persisted, "draft")
      assert(
        assert(review.get_review_run(rev_run.review_run_id, ctx.ws.id)).rework_delivery_id == nil
      )
      local _ = assert(thread.abort(th.id))
    end)
  end
)

test(
  "clear_user_queue reports partial and all-unknown outcomes without replaying uncertain",
  function()
    with_queue_ws({
      prefix = "th-clear-partial",
      trace_log = true,
      reply_rules = {
        command_faults = {
          clear_queue = {
            {
              action = "accept",
              rewrite_removed = {
                steering = {},
                followUp = { "rewritten-mismatch", "partial-ok" },
              },
            },
            {
              action = "accept",
              rewrite_removed = { steering = {}, followUp = { "completely-unknown" } },
            },
          },
        },
      },
    }, function(ctx)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ClearPartial" }))
      th.composer_draft = "keep-composer"
      send_ok(thread, th.id, "HOLD:clear-partial")
      local q_unk = send_ok(thread, th.id, { text = "partial-unk" })
      local q_ok = send_ok(thread, th.id, { text = "partial-ok" })

      local pres = assert(thread.clear_user_queue(th.id))
      helpers.assert_eq({ pres.ok, pres.partial, pres.status, pres.count }, {
        false,
        true,
        "partial",
        1,
      })
      helpers.assert_eq(pres.removed_ids, { q_ok.item.id })
      helpers.assert_eq({ pres.remaining_ids, pres.unknown_ids }, {
        { q_unk.item.id },
        { q_unk.item.id },
      })
      helpers.assert_eq({ th.queue.follow_up[1].id, th.queue.follow_up[1].phase }, {
        q_unk.item.id,
        "unknown",
      })

      local ures, uerr, udetail = thread.clear_user_queue(th.id)
      assert(ures == nil)
      helpers.assert_contains(tostring(uerr), "unknown")
      helpers.assert_eq({ udetail.ok, udetail.status, udetail.remaining_ids }, {
        false,
        "unknown",
        { q_unk.item.id },
      })

      local sent_unk = 0
      for _, rec in ipairs(helpers.read_jsonl(ctx.trace_log)) do
        if
          rec.kind == "command"
          and rec.type == "follow_up"
          and tostring(rec.message):find("partial-unk", 1, true)
        then
          sent_unk = sent_unk + 1
        end
      end
      helpers.assert_eq(sent_unk, 1)
      helpers.assert_eq(th.composer_draft, "keep-composer")
      local _ = assert(thread.abort(th.id))
    end)
  end
)

-- reroute_queue_item

test(
  "reroute_queue_item demotes steering to follow_up keeping delivery_id, refs, and attachments",
  function()
    with_queue_ws("th-reroute-demote", function(ctx)
      local thread = require("pide.thread")
      local img_s = ctx.repo .. "/steer.png"
      write_binary(img_s, SAMPLE_PNG)

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "RerouteDemote" }))
      th.composer_draft = "keep-draft"
      send_ok(thread, th.id, "HOLD:rr-demote")

      local q_s = send_ok(thread, th.id, {
        text = "demoted-steer",
        refs = { "app.lua:1" },
        attachments = { img_s },
        dedupe_key = "dk-demote",
      }, { steer = true })
      send_ok(thread, th.id, { text = "existing-follow" })

      local m = assert(thread.reroute_queue_item(th.id, "steering", q_s.item.id))
      helpers.assert_eq({ m.ok, m.status, m.from_lane, m.to_lane }, {
        true,
        "rerouted",
        "steering",
        "follow_up",
      })
      helpers.assert_eq({ m.id, m.delivery_id }, { q_s.item.id, q_s.delivery_id })
      helpers.assert_eq({ #th.queue.steering, #th.queue.follow_up }, { 0, 2 })
      local moved = th.queue.follow_up[2]
      helpers.assert_eq({ moved.id, moved.dedupe_key }, { q_s.item.id, "dk-demote" })
      helpers.assert_eq(moved.refs, { "app.lua:1" })
      helpers.assert_eq(moved.attachments[1].name, "steer.png")
      helpers.assert_eq(th.composer_draft, "keep-draft")
      local _ = assert(thread.abort(th.id))
    end)
  end
)

test(
  "reroute_queue_item promotes rework to steering and delivers system once in lane order",
  function()
    with_queue_ws({
      prefix = "th-reroute-exec",
      trace_log = true,
      reply_rules = {
        steering_mode = "one-at-a-time",
        follow_up_mode = "one-at-a-time",
        rules = {
          { contains = "active-hold", gate = "rr-exec", reply = "hold-done" },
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
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "RerouteExec" }))
      local c1 = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "app.lua",
        side = "modified",
        start_line = 1,
        end_line = 1,
        text = "Comment reroute text",
      }))
      local rev_run, finding =
        seed_rework_finding(review, ctx.ws.id, th.id, "Reroute rework finding")

      send_ok(thread, th.id, "active-hold")
      local sys_item = assert(thread.enqueue_system(th.id, {
        kind = "background_result",
        text = "bg-reroute-ok",
        source = { domain = "background", task_id = "bg-rr" },
        dedupe_key = "sys-reroute-once",
      }))
      local q_s = send_ok(thread, th.id, {
        text = "demoted-steer",
        attachments = { img_s },
      }, { steer = true })
      local _ = assert(comments.send_comments({
        ws_id = ctx.ws.id,
        target_thread_id = th.id,
        comment_ids = { c1.id },
        notify = false,
      }))
      local rw = assert(review.route_rework(ctx.ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { finding.finding_id },
      }))

      local _ = assert(thread.reroute_queue_item(th.id, "steering", q_s.item.id))
      local m2 = assert(thread.reroute_queue_item(th.id, "follow_up", rw.send_result.item.id))
      helpers.assert_eq({ m2.from_lane, m2.to_lane, m2.delivery_id }, {
        "follow_up",
        "steering",
        rw.delivery_id,
      })

      local r_mid = assert(review.get_review_run(rev_run.review_run_id, ctx.ws.id))
      helpers.assert_eq({ r_mid.rework_delivery_id, r_mid.rework_status }, {
        rw.delivery_id,
        "queued",
      })

      release_ok(th, "rr-exec")
      helpers.wait_for(function()
        return (th.status == "idle" or th.status == "unread")
          and #th.queue.steering == 0
          and #th.queue.follow_up == 0
      end, 8000, "all rerouted items should execute in lane order")

      helpers.assert_eq(sys_item.delivered, true)
      helpers.assert_eq(
        assert(review.get_review_run(rev_run.review_run_id, ctx.ws.id)).rework_status,
        "consumed"
      )
      helpers.assert_contains(
        assert(comments.get(c1.id, ctx.ws.id)).messages[2].text,
        "comment reply after reroute"
      )

      local trace = helpers.read_jsonl(ctx.trace_log)
      local turns = collect_trace_turns(trace)
      helpers.assert_eq(#turns, 4)
      helpers.assert_contains(turns[2], "Rework requested")
      helpers.assert_contains(turns[3], "Comment reroute text")
      helpers.assert_contains(turns[4], "demoted-steer")
      helpers.assert_eq(count_trace_turns(trace, "sys-reroute-once"), 1)
    end)
  end
)

test(
  "queue remove, clear, and reroute refuse ambiguous duplicate text with distinct attachments",
  function()
    with_queue_ws({
      prefix = "th-queue-ops-ambig",
      reply_rules = {
        command_faults = {
          clear_queue = {
            { action = "accept", rewrite_removed = { steering = {}, followUp = { "same text" } } },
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
      send_ok(thread, th.id, "HOLD:ambig-ops")
      local q1 = send_ok(thread, th.id, { text = "same text", attachments = { img1 } })
      local q2 = send_ok(thread, th.id, { text = "same text", attachments = { img2 } })

      local rm_amb, rm_err = thread.remove_queue_item(th.id, "follow_up", q1.item.id)
      assert(rm_amb == nil)
      helpers.assert_contains(tostring(rm_err), "ambiguous")

      local rr_amb, rr_err = thread.reroute_queue_item(th.id, "follow_up", q2.item.id)
      assert(rr_amb == nil)
      helpers.assert_contains(tostring(rr_err), "ambiguous")

      local cl_res, cl_err, cl_detail = thread.clear_user_queue(th.id)
      assert(cl_res == nil)
      helpers.assert_contains(tostring(cl_err), "unknown")
      helpers.assert_eq({ #cl_detail.unknown_ids, #th.queue.follow_up }, { 2, 2 })
      local _ = assert(thread.abort(th.id))
    end)
  end
)

test("queue reroute and remove update remote queue during needs_input before resume", function()
  with_queue_ws({
    prefix = "th-queue-ops-needs-input",
    reply_rules = {
      rules = {
        { contains = "prep-ni", gate = "ni-ops", reply = "prep-done" },
        { contains = "ni-first", reply = "ni-first-done" },
        { contains = "ni-second", reply = "ni-second-done" },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "QueueNeedsInput" }))
    send_ok(thread, th.id, "prep-ni")
    send_ok(thread, th.id, "NEEDS_INPUT:confirm")
    local q_ni1 = send_ok(thread, th.id, "ni-first")
    local q_ni2 = send_ok(thread, th.id, "ni-second")
    release_ok(th, "ni-ops")
    helpers.wait_for(function()
      return th.status == "needs_input" and #th.queue.follow_up == 2
    end, 4000, "thread should pause at needs_input with 2 queued follow-ups")

    local ni_rr = assert(thread.reroute_queue_item(th.id, "follow_up", q_ni2.item.id))
    helpers.assert_eq({ ni_rr.to_lane, #th.queue.steering, #th.queue.follow_up }, {
      "steering",
      1,
      1,
    })
    local ni_rm = assert(thread.remove_queue_item(th.id, "follow_up", q_ni1.item.id))
    helpers.assert_eq({ ni_rm.id, #th.queue.follow_up }, { q_ni1.item.id, 0 })

    local _ = assert(thread.extension_ui_response(th.id, { confirmed = true }))
    helpers.wait_for(function()
      return th.status == "idle" and #th.queue.steering == 0
    end, 5000, "needs_input resume should execute rerouted steer item")

    local replies = {}
    for _, msg in ipairs(th.messages) do
      if msg.role == "assistant" then
        table.insert(replies, msg.text)
      end
    end
    helpers.assert_contains(replies, "ni-second-done")
    assert(not vim.tbl_contains(replies, "ni-first-done"))
  end)
end)

suite.run()
