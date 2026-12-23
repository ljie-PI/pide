local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local adopt = require("pide.thread.adopt")
local attachments = require("pide.thread.attachments")
local pi_subagents = require("pide.thread.pi_subagents")
local run_binding = require("pide.thread.run_binding")
local store = require("pide.thread.store")
local subagents = require("pide.subagents")
local thread_fork = require("pide.thread.fork")
local transcript = require("pide.thread.transcript")
local ui_requests = require("pide.thread.ui_requests")
local usage = require("pide.thread.usage")
local util = require("pide.util")

local suite = helpers.new_suite("thread unit")
local test = suite.test

local function make_fake_client(id, alive)
  local listeners = {}
  local sent = {}
  local client = {
    id = id or "c-1",
    _alive = alive ~= false,
    sent = sent,
    is_alive = function(self)
      return self._alive
    end,
    subscribe = function(_, cb)
      table.insert(listeners, cb)
      return function()
        for i, item in ipairs(listeners) do
          if item == cb then
            table.remove(listeners, i)
            break
          end
        end
      end
    end,
    trigger_exit = function(self)
      self._alive = false
      for _, cb in ipairs(vim.list_slice(listeners)) do
        if type(cb) == "table" and type(cb.on_exit) == "function" then
          cb.on_exit()
        end
      end
    end,
    extension_ui_response = function(_, req_id, reply, method)
      table.insert(sent, { id = req_id, reply = reply, method = method })
      return true, nil
    end,
  }
  return client
end

local function make_fake_rt(th, client, opts)
  opts = opts or {}
  local events = {}
  local resumed_hooks = 0
  local rt = {
    thread = th,
    client = client,
    pi_streaming = opts.pi_streaming == true,
    in_flight_prompt = opts.in_flight_prompt,
    run_gen = 1,
    events = events,
    set_status = function(self, st)
      self.thread.status = st
    end,
    hooks = {
      on_event = function(ev)
        table.insert(events, ev)
      end,
      on_needs_input_resumed = function()
        resumed_hooks = resumed_hooks + 1
      end,
    },
    resumed_hook_count = function()
      return resumed_hooks
    end,
  }
  return rt
end

-- transcript

test("transcript parse_content extracts text, thinking, tool calls, and image summaries", function()
  local plain, p_think, p_tools, p_imgs = transcript.parse_content("plain text")
  helpers.assert_eq(plain, "plain text")
  assert(p_think == nil)
  helpers.assert_eq(p_tools, {})
  helpers.assert_eq(p_imgs, {})

  local text, thinking, tools, imgs = transcript.parse_content({
    { type = "thinking", thinking = "step 1" },
    { type = "text", text = "line a" },
    { type = "toolCall", id = "tc-1", name = "subagent", arguments = { task = "x" } },
    { type = "image", mimeType = "image/png", name = "shot.png" },
    { type = "image", mime_type = "image/webp" },
    "line b",
  })
  helpers.assert_eq(text, "line a\nline b")
  helpers.assert_eq(thinking, "step 1")
  helpers.assert_eq(tools[1].external_delegation, true)
  helpers.assert_eq(imgs[1], { mime_type = "image/png", name = "shot.png" })
  helpers.assert_eq(imgs[2], { mime_type = "image/webp" })
end)

test(
  "transcript normalize_entry_message handles bashExecution, toolResult, and messages",
  function()
    assert(transcript.normalize_entry_message({ type = "label", id = "l1" }, "s.jsonl") == nil)

    local bash_msg = transcript.normalize_entry_message({
      type = "message",
      id = "e1",
      timestamp = "t1",
      message = { role = "bashExecution", command = "ls", output = "a.lua", exitCode = 0 },
    }, "s.jsonl")
    helpers.assert_eq(bash_msg.role, "bashExecution")
    helpers.assert_eq(bash_msg.text, "$ ls\na.lua")
    helpers.assert_eq(bash_msg.exit_code, 0)

    local tr_msg = transcript.normalize_entry_message({
      type = "message",
      id = "e2",
      message = {
        role = "toolResult",
        toolCallId = "tc-1",
        toolName = "subagent",
        isError = true,
        content = { { type = "text", text = "boom" } },
      },
    }, "s.jsonl")
    helpers.assert_eq(tr_msg.is_error, true)
    helpers.assert_eq(tr_msg.external_delegation, true)
    helpers.assert_eq(tr_msg.text, "boom")

    local asst = transcript.normalize_entry_message({
      type = "message",
      id = "e3",
      message = { role = "assistant", stopReason = "error", content = "failed" },
    }, "s.jsonl")
    helpers.assert_eq(asst.stop_reason, "error")
    helpers.assert_eq(asst.text, "failed")
  end
)

test(
  "transcript apply_entries deduplicates by session_file and entry_id and tracks leaf",
  function()
    local th = { session_file = "s1.jsonl", messages = {}, leaf_entry_id = nil }
    local seen = {}
    local e1 = { type = "message", id = "e1", message = { role = "user", content = "hi" } }
    local e2 = { type = "message", id = "e2", message = { role = "assistant", content = "yo" } }

    helpers.assert_eq(transcript.apply_entries(th, seen, { e1, e1 }, nil), 1)
    helpers.assert_eq(th.leaf_entry_id, "e1")
    helpers.assert_eq(transcript.has_hanging_user_turn(th), true)

    helpers.assert_eq(transcript.apply_entries(th, seen, { e1, e2 }, "leaf-2"), 1)
    helpers.assert_eq(#th.messages, 2)
    helpers.assert_eq(th.leaf_entry_id, "leaf-2")
    helpers.assert_eq(transcript.has_hanging_user_turn(th), false)
  end
)

test("transcript reconcile_client passes since leaf unless full and propagates errors", function()
  local calls = {}
  local fake_client = {
    call_sync = function(_, cmd, _, since)
      table.insert(calls, { cmd = cmd, since = since })
      if #calls == 2 then
        return nil, "rpc down"
      end
      return {
        entries = { { type = "message", id = "e2", message = { role = "user", content = "ok" } } },
        leafId = "e2",
      },
        nil
    end,
  }
  local th = { session_file = "s.jsonl", messages = {}, leaf_entry_id = "e1" }
  local ok1, err1 = transcript.reconcile_client(th, {}, fake_client)
  local ok2, err2 = transcript.reconcile_client(th, {}, fake_client, { full = true })

  helpers.assert_eq(ok1, true)
  assert(err1 == nil)
  helpers.assert_eq(calls[1].since, "e1")
  helpers.assert_eq(ok2, false)
  helpers.assert_eq(err2, "rpc down")
  assert(calls[2].since == nil)
end)

-- ui_requests

test("ui_requests routes notifications without needs_input and enqueues dialogs FIFO", function()
  local ok, err = pcall(function()
    ui_requests.reset()
    local th = { id = "t-ui-1", status = "running", pending_ui_request = nil }
    local client = make_fake_client("c-ui")
    local rt = make_fake_rt(th, client, { pi_streaming = true })

    ui_requests.handle_event(rt, { id = "n1", method = "notify", message = "hi" })
    helpers.assert_eq(th.status, "running")
    assert(th.pending_ui_request == nil)
    helpers.assert_eq(rt.events[1].type, "extension_ui_notification")

    ui_requests.handle_event(rt, { id = "d1", method = "confirm", title = "A?" })
    ui_requests.handle_event(rt, { id = "d2", method = "select", title = "B?", options = { "x" } })
    helpers.assert_eq(th.status, "needs_input")
    helpers.assert_eq(th.pending_ui_request.id, "d1")
    helpers.assert_eq(rt.events[3].pending_count, 2)
  end)
  helpers.finalize(ok, err, { ui_requests.reset })
end)

test(
  "ui_requests respond enforces request_key disambiguation and resumes to running or idle",
  function()
    local ok, err = pcall(function()
      ui_requests.reset()
      local th = { id = "t-ui-2", status = "running", pending_ui_request = nil }
      local client = make_fake_client("c-ui2")
      local rt = make_fake_rt(th, client, { pi_streaming = true })

      ui_requests.handle_event(rt, { id = "d1", method = "confirm", title = "A?" })
      ui_requests.handle_event(rt, { id = "d2", method = "confirm", title = "B?" })
      local key1 = rt.events[1].request_key
      local key2 = rt.events[2].request_key

      local ok_amb, err_amb = ui_requests.respond(th, rt, { confirmed = true })
      helpers.assert_eq(ok_amb, false)
      helpers.assert_contains(err_amb, "multiple")

      local ok_bad, err_bad = ui_requests.respond(th, rt, { value = "wrong" }, key1)
      helpers.assert_eq(ok_bad, false)
      helpers.assert_contains(err_bad, "confirm")

      helpers.assert_eq(ui_requests.respond(th, rt, { confirmed = true }, key1), true)
      helpers.assert_eq(th.status, "needs_input")
      helpers.assert_eq(th.pending_ui_request.id, "d2")

      rt.pi_streaming = false
      helpers.assert_eq(ui_requests.respond(th, rt, { confirmed = false }, key2), true)
      helpers.assert_eq(th.status, "idle")
      helpers.assert_eq(#client.sent, 2)
    end)
    helpers.finalize(ok, err, { ui_requests.reset })
  end
)

test(
  "ui_requests respond honors before_send failure and run_gen race and prunes stale clients",
  function()
    local ok, err = pcall(function()
      ui_requests.reset()
      local th = { id = "t-ui-3", status = "running", pending_ui_request = nil }
      local client = make_fake_client("c-ui3")
      local rt = make_fake_rt(th, client, { pi_streaming = true })

      ui_requests.handle_event(rt, { id = "d1", method = "confirm", title = "A?" })
      local ok_pre, err_pre = ui_requests.respond(th, rt, { confirmed = true }, nil, {
        before_send = function()
          return "blocked-by-pre"
        end,
      })
      helpers.assert_eq(ok_pre, false)
      helpers.assert_eq(err_pre, "blocked-by-pre")

      local ok_gen, err_gen = ui_requests.respond(th, rt, { confirmed = true }, nil, {
        before_send = function()
          rt.run_gen = rt.run_gen + 1
          return nil
        end,
      })
      helpers.assert_eq(ok_gen, false)
      helpers.assert_eq(err_gen, "no pending ui request")

      client._alive = false
      helpers.assert_eq(
        ui_requests.prune(th, rt, { resume_if_empty = true, run_resume_hook = true }),
        1
      )
      helpers.assert_eq(th.status, "running")
      helpers.assert_eq(rt.resumed_hook_count(), 1)
    end)
    helpers.finalize(ok, err, { ui_requests.reset })
  end
)

-- attachments (pure in-memory)

test(
  "attachments normalize_mime and detect_mime handle magic bytes, aliases, and fallbacks",
  function()
    helpers.assert_eq(attachments.normalize_mime(" IMAGE/JPG "), "image/jpeg")
    helpers.assert_eq(attachments.normalize_mime("image/webp"), "image/webp")
    assert(attachments.normalize_mime("image/svg+xml") == nil)

    helpers.assert_eq(attachments.detect_mime("x.bin", "\137PNG\r\n\26\nrest"), "image/png")
    helpers.assert_eq(attachments.detect_mime("x.bin", "\255\216\255\224"), "image/jpeg")
    helpers.assert_eq(attachments.detect_mime("x.bin", "GIF87a00"), "image/gif")
    helpers.assert_eq(attachments.detect_mime("x.bin", "RIFF1234WEBP"), "image/webp")
    helpers.assert_eq(attachments.detect_mime("photo.JPG", "plain"), "image/jpeg")

    local bad, bad_err = attachments.detect_mime("notes.txt", "hello")
    assert(bad == nil)
    helpers.assert_contains(bad_err, "unsupported image format")
  end
)

test("attachments resolve_path expands tilde and validates model image capability", function()
  local orig_home = vim.env.HOME
  local ok, err = pcall(function()
    local fake_home = util.is_windows() and "C:/fake-home" or "/fake-home"
    vim.env.HOME = fake_home
    local resolved = attachments.resolve_path("~/shots/a.png")
    helpers.assert_eq(
      util.path_eq(resolved, util.normalize_path(fake_home .. "/shots/a.png")),
      true
    )
    assert(attachments.resolve_path("   ") == nil)

    helpers.assert_eq(attachments.validate_model_supports_images(nil), true)
    helpers.assert_eq(attachments.validate_model_supports_images({ "text", "image" }), true)
    local cap_ok, cap_err = attachments.validate_model_supports_images({ "text" })
    helpers.assert_eq(cap_ok, false)
    helpers.assert_contains(cap_err, "does not support image")
  end)
  helpers.finalize(ok, err, {
    {
      label = "restore HOME",
      fn = function()
        vim.env.HOME = orig_home
      end,
    },
  })
end)

test(
  "attachments merge_dedup and detach_draft deduplicate and remove by index, name, or path",
  function()
    local merged = attachments.merge_dedup(
      { { path = "/repo/a.png", mimeType = "image/png" } },
      { { path = "/repo/a.png", name = "dup.png" }, { path = "/repo/b.jpg" } }
    )
    helpers.assert_eq(#merged, 2)
    helpers.assert_eq(merged[1].name, "a.png")
    helpers.assert_eq(merged[2].mime_type, "image/jpeg")

    local rm_name = assert(attachments.detach_draft(merged, "b.jpg"))
    helpers.assert_eq(rm_name.path, "/repo/b.jpg")
    local rm_idx = assert(attachments.detach_draft(merged, 1))
    helpers.assert_eq(rm_idx.name, "a.png")

    local miss, miss_err = attachments.detach_draft(merged, "missing.png")
    assert(miss == nil)
    helpers.assert_eq(miss_err, "attachment not found")
  end
)

-- usage

test(
  "usage normalize filters non-finite numbers and refresh honors alive and should_apply",
  function()
    assert(usage.normalize(nil) == nil)
    local norm = usage.normalize({
      cost = 0.0125,
      contextUsage = { percent = 12.5, tokens = 25000, contextWindow = 200000 },
    })
    helpers.assert_eq(norm, {
      context_percent = 12.5,
      context_tokens = 25000,
      context_window = 200000,
      cost = 0.0125,
    })
    local nan_norm = usage.normalize({ cost = 0 / 0, contextUsage = { percent = math.huge } })
    helpers.assert_eq(nan_norm, {})

    local events = {}
    local th = { id = "t-use" }
    local client = {
      is_alive = function()
        return true
      end,
      get_session_stats = function(_, cb)
        cb(true, { cost = 1.5, contextUsage = { percent = 50, tokens = 100, contextWindow = 200 } })
      end,
      call_sync = function()
        return { cost = 2.0, contextUsage = { percent = 75, tokens = 150, contextWindow = 200 } }
      end,
    }
    usage.refresh_async(th, client, function(ev)
      table.insert(events, ev)
    end, function()
      return false
    end)
    assert(th.usage == nil)

    local synced = usage.refresh_sync(th, client, function(ev)
      table.insert(events, ev)
    end)
    helpers.assert_eq(synced.cost, 2.0)
    helpers.assert_eq(#events, 1)
    helpers.assert_eq(events[1].type, "usage_changed")
  end
)

-- pi_subagents

test(
  "pi_subagents observe deduplicates events and workspace_status aggregates tool names",
  function()
    local ok, err = pcall(function()
      pi_subagents.reset()
      local events = {}
      local function on_ev(ev)
        table.insert(events, ev)
      end

      helpers.assert_eq(pi_subagents.is_external_delegation_tool("subagent"), true)
      helpers.assert_eq(pi_subagents.is_external_delegation_tool("read"), false)

      pi_subagents.observe_tool_event("t1", {
        type = "tool_execution_end",
        toolName = "subagent",
      }, on_ev)
      helpers.assert_eq(#events, 0)

      pi_subagents.observe_tool_event("t1", {
        type = "tool_execution_start",
        toolName = "subagent",
      }, on_ev)
      helpers.assert_eq(#events, 1)
      helpers.assert_eq(events[1].type, "pi_subagents_detected")

      -- Observing the same source again does not re-emit.
      pi_subagents.observe_tool_event("t1", {
        type = "tool_execution_start",
        toolName = "subagent",
      }, on_ev)
      helpers.assert_eq(#events, 1)

      local status = pi_subagents.workspace_status(nil, {
        {
          id = "t2",
          messages = {
            { role = "assistant", tool_calls = { { name = "subagent_supervisor" } } },
          },
        },
      }, { check_static = false, run_pi_list = false })
      helpers.assert_eq(status.enabled, true)
    end)
    helpers.finalize(ok, err, { pi_subagents.reset })
  end
)

-- store

test(
  "store build_thread and serialize migrate restored active queues into read-only history",
  function()
    local ws = { id = "ws-1", project_id = "proj-1", root = "/repo" }
    local spec = {
      id = "t-1",
      title = "Restored",
      handoff_context = "ctx",
      handoff_injected = false,
      last_queue_seq = 4,
      excluded_notes = { "dead-field" },
      queue = {
        steering = {
          {
            id = "q1",
            text = "st-item",
            wire_text = "wrapped",
            folded_system_ids = { "s1" },
            frozen_snapshot = { body_text = "snap" },
            delivery_id = "d-1",
          },
        },
        follow_up = {},
        system = { { id = "s1", dedupe_key = "k1", delivered = false } },
      },
    }

    local restored = store.build_thread(ws, spec, { restored = true, raw_ws_id = "ws-1" })
    helpers.assert_eq(#restored.queue.steering, 0)
    helpers.assert_eq(#restored.historical_queue, 1)
    helpers.assert_eq(restored.historical_queue[1].historical, true)
    assert(restored.historical_queue[1].wire_text == nil)
    assert(restored.historical_queue[1].frozen_snapshot == nil)
    assert(restored.excluded_notes == nil)

    table.insert(restored.queue.follow_up, {
      id = "q2",
      text = "live",
      frozen_snapshot = { body_text = "live-snap" },
    })
    local serialized = store.serialize(restored)
    assert(serialized.queue.follow_up[1].frozen_snapshot == nil)
    helpers.assert_eq(#serialized.historical_queue, 1)
  end
)

test("store load_workspace validates schema and marks corrupt payloads without crashing", function()
  local ok, err = pcall(function()
    store.reset()
    local function make_ws(data, read_err, status)
      return {
        id = "ws-fake",
        store = {
          read_json = function()
            return data, read_err, status
          end,
        },
      }
    end

    local ws_miss = make_ws(nil, nil, "missing")
    local d_miss, e_miss = store.load_workspace(ws_miss)
    helpers.assert_eq(d_miss, { threads = {} })
    assert(e_miss == nil)
    helpers.assert_eq(store.index_state(ws_miss), "empty")

    local ws_ver = make_ws({ version = 99, threads = {} }, nil, "ok")
    local d_ver, e_ver = store.load_workspace(ws_ver)
    assert(d_ver == nil)
    helpers.assert_contains(e_ver, "unsupported threads.json version")
    helpers.assert_eq(store.index_state(ws_ver), "corrupt")

    local ws_dup = make_ws({ threads = { { id = "t1" }, { id = "t1" } } }, nil, "ok")
    local d_dup, e_dup = store.load_workspace(ws_dup)
    assert(d_dup == nil)
    helpers.assert_contains(e_dup, "duplicate thread id")
  end)
  helpers.finalize(ok, err, { store.reset })
end)

-- adopt

test("adopt maps run statuses and identifies subagent threads", function()
  helpers.assert_eq(adopt.map_run_status("queued"), "idle")
  helpers.assert_eq(adopt.map_run_status("running"), "running")
  helpers.assert_eq(adopt.map_run_status("budget_summarizing"), "running")
  helpers.assert_eq(adopt.map_run_status("completed"), "unread")
  helpers.assert_eq(adopt.map_run_status("budget_exhausted"), "unread")
  helpers.assert_eq(adopt.map_run_status("failed"), "failed")
  helpers.assert_eq(adopt.map_run_status("cancelled"), "interrupted")
  assert(adopt.map_run_status("bogus") == nil)
  helpers.assert_eq(adopt.is_subagent_thread({ origin = "subagent" }), true)
  helpers.assert_eq(adopt.is_subagent_thread({ run_id = "r1" }), true)
  helpers.assert_eq(adopt.is_subagent_thread({ origin = "new" }), false)
end)

local function with_adopt_stubs(runs, fn)
  local orig_get = subagents.get
  local orig_mark = subagents.mark_incomplete
  local orig_hist = thread_fork.get_history_entries
  local orig_ro = store.is_workspace_read_only
  local marked = {}
  local ok, err = pcall(function()
    subagents.get = function(id)
      return runs[id]
    end
    subagents.mark_incomplete = function(id, reason)
      table.insert(marked, { id = id, reason = reason })
    end
    thread_fork.get_history_entries = function()
      return {}
    end
    store.is_workspace_read_only = function()
      return false
    end
    fn(marked)
  end)
  helpers.finalize(ok, err, {
    {
      label = "restore adopt stubs",
      fn = function()
        subagents.get = orig_get
        subagents.mark_incomplete = orig_mark
        thread_fork.get_history_entries = orig_hist
        store.is_workspace_read_only = orig_ro
      end,
    },
  })
end

test("adopt reconcile_restored_thread maps detached, completed, and orphan runs", function()
  local runs = {
    ["r-detached"] = {
      run_id = "r-detached",
      child_thread_id = "t-det",
      recovered_state = "detached_running",
    },
    ["r-done"] = { run_id = "r-done", child_thread_id = "t-done", status = "completed" },
    ["r-orphan"] = { run_id = "r-orphan", child_thread_id = nil, status = "running" },
  }
  with_adopt_stubs(runs, function(marked)
    local t_det = { id = "t-det", ws_id = "w1", run_id = "r-detached" }
    adopt.reconcile_restored_thread(t_det, nil, { read_only = true })
    helpers.assert_eq(t_det.status, "running")
    helpers.assert_contains(t_det.recovery_notice, "r-detached")

    local t_done = { id = "t-done", ws_id = "w1", run_id = "r-done" }
    adopt.reconcile_restored_thread(t_done, nil, { read_only = true })
    helpers.assert_eq(t_done.status, "idle")

    local t_orph = { id = "t-orph", ws_id = "w1", run_id = "r-orphan" }
    adopt.reconcile_restored_thread(t_orph, nil, { read_only = false })
    helpers.assert_eq(t_orph.status, "failed")
    helpers.assert_eq(marked[1].id, "r-orphan")
  end)
end)

-- run_binding

test("run_binding enforces uniqueness and auto-unbinds on client exit", function()
  local ok, err = pcall(function()
    run_binding.reset()
    local c1 = make_fake_client("c-bind-1", true)
    local dead = make_fake_client("c-dead", false)

    local bad_dead, dead_err = run_binding.bind("r1", "t1", { client = dead })
    assert(bad_dead == nil)
    helpers.assert_eq(dead_err, "client is not alive")

    local bound = assert(run_binding.bind("r1", "t1", { client = c1 }))
    helpers.assert_eq(bound.run_id, "r1")
    helpers.assert_eq(run_binding.by_client(c1), "r1")

    local _, dup_err = run_binding.bind("r2", "t2", { client = c1 })
    helpers.assert_contains(dup_err, "client already bound")

    c1:trigger_exit()
    helpers.assert_eq(run_binding.is_bound("t1"), false)
    assert(run_binding.by_run("r1") == nil)
  end)
  helpers.finalize(ok, err, { run_binding.reset })
end)

test(
  "run_binding gate delegates handled commands and returns run_active for unhandled ones",
  function()
    local ok, err = pcall(function()
      run_binding.reset()
      local routed = nil
      local _ = assert(run_binding.bind("r1", "t1", {
        controller = {
          steer = function(payload)
            routed = payload
            return { ok = true }, nil
          end,
        },
      }))

      helpers.assert_eq(run_binding.gate("t-unbound", "prompt"), false)

      local gated_ok, steer_res = run_binding.gate("t1", "steer", { text = "go" })
      helpers.assert_eq(gated_ok, true)
      helpers.assert_eq(steer_res.ok, true)
      helpers.assert_eq(routed.text, "go")

      local gated_rej, rej_res, rej_err = run_binding.gate("t1", "prompt", { text = "no" })
      helpers.assert_eq(gated_rej, true)
      assert(rej_res == nil)
      helpers.assert_eq(rej_err.code, "run_active")
      helpers.assert_contains(tostring(rej_err), "r1")
    end)
    helpers.finalize(ok, err, { run_binding.reset })
  end
)

test(
  "runtime reconcile_async runs a trailing get_entries for overlapping settlement callbacks",
  function()
    local runtime = require("pide.thread.runtime")
    local ok, err = pcall(function()
      runtime.reset()
      local pending, since_calls, first_done, settle_done = {}, {}, false, false
      local th = { id = "th-rec", ws_id = "ws-1", messages = {}, leaf_entry_id = nil }
      local rt = runtime.for_thread(th, { on_event = function() end, on_persist = function() end })
      rt.client = {
        is_alive = function()
          return true
        end,
        get_entries = function(_, since, cb)
          table.insert(since_calls, since or "ALL")
          table.insert(pending, cb)
        end,
      }

      rt:reconcile_async(function()
        first_done = true
      end)
      rt:reconcile_async(function()
        settle_done = true
      end)
      helpers.assert_eq(#pending, 1)

      pending[1](true, {
        entries = { { type = "message", id = "e1", message = { role = "user", content = "one" } } },
        leafId = "e1",
      })
      helpers.assert_eq(first_done, true)
      helpers.assert_eq(settle_done, false)
      helpers.assert_eq(#pending, 2)
      helpers.assert_eq(since_calls, { "ALL", "e1" })

      pending[2](true, {
        entries = {
          { type = "message", id = "e2", message = { role = "assistant", content = "two" } },
        },
        leafId = "e2",
      })
      helpers.assert_eq(settle_done, true)
      helpers.assert_eq(#th.messages, 2)
      helpers.assert_eq(th.leaf_entry_id, "e2")
      helpers.assert_eq(rt.reconciling, false)
    end)
    helpers.finalize(ok, err, { runtime.reset })
  end
)

suite.run()
