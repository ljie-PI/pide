local pide = require("pide")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local suite = helpers.new_suite("thread_tree")

local function with_workspace(prefix_or_opts, fn)
  local opts = type(prefix_or_opts) == "table" and vim.deepcopy(prefix_or_opts)
    or { prefix = prefix_or_opts }
  opts.prefix = opts.prefix or "tree"
  if opts.skip_git_cache_refresh == nil then
    opts.skip_git_cache_refresh = true
  end
  helpers.with_workspace(opts, function(ctx)
    fn(ctx.ws, ctx.repo, ctx.run_dir, ctx)
  end)
end

local function wait_idle(th, min_msgs)
  helpers.wait_for(
    function()
      return th.status == "idle" and #th.messages >= min_msgs
    end,
    4000,
    string.format(
      "timed out waiting for thread %s idle with >=%d msgs (status=%s, msgs=%d)",
      th.id,
      min_msgs,
      tostring(th.status),
      #th.messages
    )
  )
end

local function send_idle(thread, th, text, min_msgs)
  assert(thread.send(th.id, text))
  wait_idle(th, min_msgs)
end

local function write_session_jsonl(path, header, entries)
  local lines = { vim.json.encode(header) }
  for _, entry in ipairs(entries) do
    table.insert(lines, vim.json.encode(entry))
  end
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  assert(vim.fn.writefile(lines, path) == 0)
  return path
end

local function msg_entry(id, parent_id, role, text, ts)
  return {
    type = "message",
    id = id,
    parentId = parent_id == nil and vim.NIL or parent_id,
    timestamp = ts or "2026-04-01T00:00:00Z",
    message = { role = role, content = { { type = "text", text = text } } },
  }
end

local function label_entry(id, parent_id, target_id, label, ts)
  return {
    type = "label",
    id = id,
    parentId = parent_id == nil and vim.NIL or parent_id,
    timestamp = ts or "2026-04-01T00:00:00Z",
    targetId = target_id,
    label = label == nil and vim.NIL or label,
  }
end

local function create_complex_session_thread(ws)
  local thread = require("pide.thread")
  local sid = "22222222-3333-4444-5555-666666666666"
  local src_path = write_session_jsonl(
    ws.root .. "/.pide/sessions/2026-04-01T00-00-00Z_" .. sid .. ".jsonl",
    { type = "session", version = 3, id = sid, cwd = ws.root },
    {
      msg_entry("e1", nil, "user", "q1", "2026-04-01T00:00:01Z"),
      msg_entry("e2", "e1", "assistant", "a1", "2026-04-01T00:00:02Z"),
      label_entry("l1", "e2", "e1", "old-tag", "2026-04-01T00:00:03Z"),
      msg_entry("e3", "l1", "user", "q2", "2026-04-01T00:00:04Z"),
      {
        type = "compaction",
        id = "c1",
        parentId = "e3",
        timestamp = "2026-04-01T00:00:05Z",
        firstKeptEntryId = "l1",
        summary = "compacted prefix",
        tokensBefore = 100,
      },
      msg_entry("e4", "c1", "assistant", "a2", "2026-04-01T00:00:06Z"),
      label_entry("l2", "e4", "e1", "latest-tag", "2026-04-01T00:00:07Z"),
      label_entry("l3", "l2", "e4", "checkpoint", "2026-04-01T00:00:08Z"),
      label_entry("l4", "l3", "e2", "cleared-soon", "2026-04-01T00:00:09Z"),
      label_entry("l5", "l4", "e2", nil, "2026-04-01T00:00:10Z"),
      msg_entry("e5", "l5", "user", "future turn", "2026-04-01T00:00:11Z"),
      label_entry("l6", "e5", "e5", "future-label", "2026-04-01T00:00:12Z"),
    }
  )
  local src = assert(thread.create({
    ws_id = ws.id,
    title = "ComplexSession",
    backend_session_id = sid,
    session_file = src_path,
  }))
  return src, src_path, helpers.read_file(src_path)
end

local function create_unloaded_bg_thread(ws)
  local thread = require("pide.thread")
  local sid = "77777777-8888-9999-aaaa-bbbbbbbbbbbb"
  local bg_path = write_session_jsonl(
    ws.root .. "/.pide/sessions/2026-04-02T00-00-00Z_" .. sid .. ".jsonl",
    { type = "session", version = 3, id = sid, cwd = ws.root },
    {
      msg_entry("e1", nil, "user", "bg question 1", "2026-04-02T00:00:01Z"),
      msg_entry("e2", "e1", "assistant", "bg answer 1", "2026-04-02T00:00:02Z"),
      label_entry("l1", "e2", "e2", "good-point", "2026-04-02T00:00:03Z"),
      msg_entry("e3", "l1", "user", "bg question 2", "2026-04-02T00:00:04Z"),
      msg_entry("e4", "e3", "assistant", "bg answer 2", "2026-04-02T00:00:05Z"),
    }
  )
  local bg_th = assert(thread.create({
    ws_id = ws.id,
    title = "BgThread",
    backend_session_id = sid,
    session_file = bg_path,
  }))
  return bg_th, bg_path, helpers.read_file(bg_path)
end

local function create_history_thread(ws)
  local thread = require("pide.thread")
  local sid = "88888888-9999-aaaa-bbbb-cccccccccccc"
  local path = write_session_jsonl(
    ws.root .. "/.pide/sessions/2026-04-03T00-00-00Z_" .. sid .. ".jsonl",
    { type = "session", version = 3, id = sid, cwd = ws.root },
    {
      msg_entry("e1", nil, "user", "early design prompt", "2026-04-03T00:00:01Z"),
      msg_entry("e2", "e1", "assistant", "checkpoint design answer", "2026-04-03T00:00:02Z"),
      msg_entry("e3", "e2", "user", "later unrelated turn", "2026-04-03T00:00:03Z"),
      msg_entry("e4", "e3", "assistant", "later unrelated reply", "2026-04-03T00:00:04Z"),
    }
  )
  return assert(thread.create({
    ws_id = ws.id,
    title = "InactiveHistory",
    backend_session_id = sid,
    session_file = path,
  }))
end

suite.test(
  "unmaterialized thread.fork deep-copies state, lineage, plan, and resets queues",
  function()
    with_workspace("fork-unmat", function(ws)
      local thread = require("pide.thread")
      local created_events = {}
      thread.on_event(function(ev)
        if ev.type == "thread_created" then
          table.insert(created_events, ev.thread_id)
        end
      end)

      local src = assert(thread.create({
        ws_id = ws.id,
        title = "DraftRoot",
        provider = "anthropic",
        model = "claude-sonnet-4-5",
        thinking = "medium",
        composer_draft = "unsent draft",
        composer_refs = { "app.lua:1-2" },
        plan = { title = "Plan A", steps = { "step 1" } },
        messages = {
          { role = "user", text = "local question" },
          { role = "assistant", text = "local answer" },
        },
      }))
      table.insert(src.queue.steering, { id = "q1", text = "steer1" })
      table.insert(src.queue.follow_up, { id = "q2", text = "follow1" })
      table.insert(src.queue.system, { id = "q3", text = "sys1" })

      local child = assert(thread.fork(src.id))
      assert(child.id ~= src.id)
      helpers.assert_eq(child.origin, "fork")
      helpers.assert_eq(child.parent_id, src.id)
      helpers.assert_eq(
        { child.backend_session_id, child.session_file, child.leaf_entry_id },
        { nil, nil, nil }
      )
      helpers.assert_eq(child.entry_lineage, { { thread_id = src.id, entry_id = nil } })
      helpers.assert_eq(
        { child.provider, child.model, child.thinking },
        { "anthropic", "claude-sonnet-4-5", "medium" }
      )
      helpers.assert_eq({ child.composer_draft, child.plan.steps[1] }, { "unsent draft", "step 1" })
      helpers.assert_eq(
        { #child.messages, #child.queue.steering, #child.queue.follow_up },
        { 2, 0, 0 }
      )
      helpers.assert_eq(created_events[#created_events], child.id)

      table.insert(child.messages, { role = "user", text = "child only" })
      child.composer_draft = "child draft"
      child.plan.steps[1] = "mutated step"
      helpers.assert_eq(
        { #src.messages, src.composer_draft, src.plan.steps[1] },
        { 2, "unsent draft", "step 1" }
      )
    end)
  end
)

suite.test("unmaterialized fork with logical entry_id reconciles first prompt turn", function()
  with_workspace("fork-unmat-tagged", function(ws)
    local thread = require("pide.thread")
    local tagged_src = assert(thread.create({
      ws_id = ws.id,
      title = "TaggedDraft",
      provider = "mock-provider",
      model = "mock-sonnet",
      thinking = "medium",
      leaf_entry_id = "e2",
      messages = {
        { role = "user", text = "draft q", entry_id = "e1" },
        { role = "assistant", text = "draft a", entry_id = "e2" },
      },
    }))

    local tagged_child = assert(thread.fork(tagged_src.id))
    helpers.assert_eq(tagged_child.session_file, nil)
    helpers.assert_eq(tagged_child.backend_session_id, nil)
    helpers.assert_eq(tagged_child.fork_entry_id, "e2")
    helpers.assert_eq(tagged_child.leaf_entry_id, nil)

    assert(thread.send(tagged_child.id, "first prompt on unmaterialized fork"))
    wait_idle(tagged_child, 4)
    assert(tagged_child.session_file ~= nil)
    assert(tagged_child.backend_session_id ~= nil)
    helpers.assert_eq(tagged_child.messages[3].role, "user")
    helpers.assert_eq(tagged_child.messages[3].text, "first prompt on unmaterialized fork")
    helpers.assert_eq(tagged_child.messages[4].role, "assistant")
    assert(tagged_child.leaf_entry_id ~= nil)
  end)
end)

suite.test("thread.fork rejects read-only workspace", function()
  with_workspace("fork-readonly", function(ws, _, _, ctx)
    local thread = require("pide.thread")
    local src = assert(thread.create({ ws_id = ws.id, title = "ReadOnlySrc" }))
    local orig_ro = ws.store.read_only
    ctx.on_cleanup("restore read_only", function()
      ws.store.read_only = orig_ro
    end)
    ws.store.read_only = true

    local denied, ro_err = thread.fork(src.id)
    helpers.assert_eq(denied, nil)
    helpers.assert_eq(ro_err, "read_only")
  end)
end)

suite.test("materialized Pi thread.fork writes isolated v3 JSONL and preserves source", function()
  with_workspace("fork-mat-v3", function(ws)
    local thread = require("pide.thread")
    local src = assert(thread.create({
      ws_id = ws.id,
      title = "MainPi",
      provider = "mock-provider",
      model = "mock-sonnet",
      thinking = "high",
    }))
    send_idle(thread, src, "first prompt", 2)
    send_idle(thread, src, "second prompt", 4)

    local leaf_before = assert(src.leaf_entry_id)
    local src_session_id = assert(src.backend_session_id)
    local src_session_file = assert(src.session_file)
    local src_disk_before = helpers.read_file(src_session_file)

    local child = assert(thread.fork(src.id))
    helpers.assert_eq(child.origin, "fork")
    helpers.assert_eq(child.parent_id, src.id)
    helpers.assert_eq(child.fork_entry_id, leaf_before)
    helpers.assert_eq(child.entry_lineage, { { thread_id = src.id, entry_id = leaf_before } })
    assert(child.backend_session_id ~= src_session_id)
    assert(child.session_file ~= src_session_file)

    local hdr = vim.json.decode(vim.fn.readfile(child.session_file, "", 1)[1])
    helpers.assert_eq(
      { hdr.version, hdr.id, hdr.parentSession, hdr.cwd },
      { 3, child.backend_session_id, src_session_file, ws.root }
    )
    helpers.assert_eq(#child.messages, 4)
    helpers.assert_eq(child.status, "idle")
    helpers.assert_eq(helpers.read_file(src_session_file), src_disk_before)
    helpers.assert_eq(#src.messages, 4)
  end)
end)

suite.test("materialized fork isolates model, thinking, turns, and grandchild lineage", function()
  with_workspace("fork-mat-isolate", function(ws)
    local thread = require("pide.thread")
    local src = assert(thread.create({
      ws_id = ws.id,
      title = "MainPi",
      provider = "mock-provider",
      model = "mock-sonnet",
      thinking = "high",
    }))
    assert(thread.send(src.id, "first prompt"))
    wait_idle(src, 2)
    local leaf_before = assert(src.leaf_entry_id)
    local src_session_file = assert(src.session_file)
    local src_disk_before = helpers.read_file(src_session_file)

    local child = assert(thread.fork(src.id))
    assert(thread.set_model(child.id, "openai", "gpt-5.2"))
    assert(thread.set_thinking(child.id, "low"))
    thread.update_draft(child.id, "child draft text")
    assert(thread.send(child.id, "child follow prompt"))
    wait_idle(child, 4)

    helpers.assert_eq(
      { src.model, src.thinking, src.composer_draft },
      { "mock-sonnet", "high", "" }
    )
    helpers.assert_eq({ child.model, child.thinking }, { "gpt-5.2", "low" })
    helpers.assert_eq(#src.messages, 2)
    helpers.assert_eq(helpers.read_file(src_session_file), src_disk_before)

    local grandchild = assert(thread.fork(child.id))
    helpers.assert_eq(grandchild.parent_id, child.id)
    helpers.assert_eq(grandchild.entry_lineage, {
      { thread_id = src.id, entry_id = leaf_before },
      { thread_id = child.id, entry_id = child.leaf_entry_id },
    })
  end)
end)

suite.test(
  "thread.fork truncates historical assistant entry offline and branches cleanly",
  function()
    with_workspace("fork-hist-asst", function(ws)
      local thread = require("pide.thread")
      local src = assert(thread.create({
        ws_id = ws.id,
        title = "HistorySrc",
        provider = "mock-provider",
        model = "mock-sonnet",
        thinking = "high",
      }))
      send_idle(thread, src, "turn one", 2)
      send_idle(thread, src, "turn two", 4)

      local e2_id = assert(src.messages[2].entry_id)
      local src_file = assert(src.session_file)
      local src_bytes = helpers.read_file(src_file)

      local child = assert(thread.fork(src.id, { entry_id = e2_id }))
      helpers.assert_eq(child.parent_id, src.id)
      helpers.assert_eq(child.fork_entry_id, e2_id)
      helpers.assert_eq(child.leaf_entry_id, e2_id)
      helpers.assert_eq(child.entry_lineage, { { thread_id = src.id, entry_id = e2_id } })
      local hdr = vim.json.decode(vim.fn.readfile(child.session_file, "", 1)[1])
      helpers.assert_eq(
        { hdr.type, hdr.version, hdr.id, hdr.cwd, hdr.parentSession },
        { "session", 3, child.backend_session_id, ws.root, src_file }
      )
      helpers.assert_eq(#child.messages, 2)

      send_idle(thread, child, "branch from assistant", 4)
      helpers.assert_eq(child.messages[3].text, "branch from assistant")
      helpers.assert_eq(child.messages[4].text, "echo:branch from assistant")
      helpers.assert_eq(helpers.read_file(src_file), src_bytes)
      helpers.assert_eq(#src.messages, 4)
    end)
  end
)

suite.test("thread.fork truncates historical user entry offline and rejects missing id", function()
  with_workspace("fork-hist-user", function(ws)
    local thread = require("pide.thread")
    local src = assert(thread.create({
      ws_id = ws.id,
      title = "HistorySrc",
      provider = "mock-provider",
      model = "mock-sonnet",
      thinking = "high",
    }))
    send_idle(thread, src, "turn one", 2)
    send_idle(thread, src, "turn two", 4)

    local e1_id = assert(src.messages[1].entry_id)
    local src_leaf = src.leaf_entry_id
    local src_file = assert(src.session_file)
    local src_bytes = helpers.read_file(src_file)

    local child = assert(thread.fork(src.id, { entry_id = e1_id }))
    helpers.assert_eq(child.fork_entry_id, e1_id)
    helpers.assert_eq(child.leaf_entry_id, e1_id)
    helpers.assert_eq(#child.messages, 1)
    assert(child.session_file ~= src_file)

    send_idle(thread, child, "branch from user", 3)
    helpers.assert_eq(child.messages[2].text, "branch from user")
    helpers.assert_eq(child.messages[3].text, "echo:branch from user")

    local missing, missing_err = thread.fork(src.id, { entry_id = "nonexistent-id" })
    helpers.assert_eq(missing, nil)
    helpers.assert_eq(type(missing_err), "string")
    helpers.assert_eq(helpers.read_file(src_file), src_bytes)
    helpers.assert_eq(src.leaf_entry_id, src_leaf)
  end)
end)

suite.test("offline JSONL truncation forbids forking directly from a label entry", function()
  with_workspace("fork-forbid-label", function(ws)
    local thread = require("pide.thread")
    local src, src_path, src_bytes = create_complex_session_thread(ws)

    local label_fork, label_err = thread.fork(src.id, { entry_id = "l1" })
    helpers.assert_eq(label_fork, nil)
    helpers.assert_contains(label_err, "cannot fork from label entry")
    helpers.assert_eq(helpers.read_file(src_path), src_bytes)
  end)
end)

suite.test(
  "offline JSONL truncation filters intermediate chain labels and rewrites parentId",
  function()
    with_workspace("fork-filter-labels", function(ws)
      local thread = require("pide.thread")
      local src, src_path, src_bytes = create_complex_session_thread(ws)

      local child = assert(thread.fork(src.id, { entry_id = "e4" }))
      helpers.assert_eq(child.entry_lineage, { { thread_id = src.id, entry_id = "e4" } })
      helpers.assert_eq(#child.messages, 4)
      helpers.assert_eq(child.messages[4].text, "a2")

      local lines = vim.fn.readfile(child.session_file)
      local hdr = vim.json.decode(lines[1])
      helpers.assert_eq(
        { hdr.type, hdr.version, hdr.id, hdr.cwd, hdr.parentSession },
        { "session", 3, child.backend_session_id, ws.root, src_path }
      )
      local r1 = vim.json.decode(lines[2])
      local r2 = vim.json.decode(lines[3])
      local r3 = vim.json.decode(lines[4])
      local r5 = vim.json.decode(lines[6])
      helpers.assert_eq({ r1.id, r1.parentId }, { "e1", vim.NIL })
      helpers.assert_eq({ r2.id, r2.parentId }, { "e2", "e1" })
      helpers.assert_eq({ r3.id, r3.parentId }, { "e3", "e2" })
      helpers.assert_eq({ r5.id, r5.parentId }, { "e4", "c1" })
      helpers.assert_eq(helpers.read_file(src_path), src_bytes)
    end)
  end
)

suite.test(
  "offline JSONL truncation remaps compaction firstKeptEntryId past filtered label",
  function()
    with_workspace("fork-compaction-remap", function(ws)
      local thread = require("pide.thread")
      local src, src_path, src_bytes = create_complex_session_thread(ws)

      local child = assert(thread.fork(src.id, { entry_id = "e4" }))
      local lines = vim.fn.readfile(child.session_file)
      local r4 = vim.json.decode(lines[5])
      helpers.assert_eq(r4.type, "compaction")
      helpers.assert_eq(r4.id, "c1")
      helpers.assert_eq(r4.parentId, "e3")
      helpers.assert_eq(r4.firstKeptEntryId, "e3")
      helpers.assert_eq(helpers.read_file(src_path), src_bytes)
    end)
  end
)

suite.test(
  "offline JSONL truncation appends latest non-empty labels for kept entries only",
  function()
    with_workspace("fork-latest-labels", function(ws)
      local thread = require("pide.thread")
      local src, src_path, src_bytes = create_complex_session_thread(ws)

      local child = assert(thread.fork(src.id, { entry_id = "e4" }))
      local lines = vim.fn.readfile(child.session_file)
      helpers.assert_eq(#lines, 8)
      local t1 = vim.json.decode(lines[7])
      local t2 = vim.json.decode(lines[8])
      helpers.assert_eq(
        { t1.type, t1.targetId, t1.label, t1.parentId },
        { "label", "e1", "latest-tag", "e4" }
      )
      helpers.assert_eq(
        { t2.type, t2.targetId, t2.label, t2.parentId },
        { "label", "e4", "checkpoint", t1.id }
      )
      helpers.assert_eq(helpers.read_file(src_path), src_bytes)
    end)
  end
)

suite.test("forking a running materialized Thread refuses cleanly and preserves source", function()
  with_workspace("fork-running", function(ws)
    local thread = require("pide.thread")
    local src = assert(thread.create({
      ws_id = ws.id,
      title = "RunningSrc",
      provider = "mock-provider",
      model = "mock-sonnet",
      thinking = "high",
    }))
    send_idle(thread, src, "committed one", 2)

    local leaf_before = src.leaf_entry_id
    local src_session_file = src.session_file
    local count_before = #thread.list(ws.id)

    local _ = assert(thread.send(src.id, "HOLD:inflight-secret"))
    local _ = assert(thread.send(src.id, "queued parent follow"))
    helpers.assert_eq(src.status, "running")

    local denied, fork_err = thread.fork(src.id)
    helpers.assert_eq(denied, nil)
    helpers.assert_contains(fork_err, "running")

    local hist_denied, hist_err = thread.fork(src.id, { entry_id = src.messages[1].entry_id })
    helpers.assert_eq(hist_denied, nil)
    helpers.assert_contains(hist_err, "running")
    helpers.assert_eq(#thread.list(ws.id), count_before)
    helpers.assert_eq({ src.session_file, src.leaf_entry_id }, { src_session_file, leaf_before })
    helpers.assert_eq(assert(thread.stop(src.id)).count, 1)
  end)
end)

suite.test("forking refuses needs_input Thread and succeeds after stopping run", function()
  with_workspace("fork-needs-input", function(ws, _, _, ctx)
    local thread = require("pide.thread")
    local src = assert(thread.create({
      ws_id = ws.id,
      title = "NeedsInputSrc",
      provider = "mock-provider",
      model = "mock-sonnet",
      thinking = "high",
    }))
    send_idle(thread, src, "committed one", 2)
    local src_session_file = src.session_file

    local _ = assert(thread.send(src.id, "HOLD:inflight-stop"))
    local _ = assert(thread.stop(src.id))
    helpers.assert_eq(src.status, "idle")

    ctx.on_cleanup("restore src status", function()
      src.status = "idle"
    end)
    src.status = "needs_input"
    local ni_child, ni_err = thread.fork(src.id)
    src.status = "idle"
    helpers.assert_eq(ni_child, nil)
    helpers.assert_contains(ni_err, "running")

    local child = assert(thread.fork(src.id))
    helpers.assert_eq(child.origin, "fork")
    helpers.assert_eq(child.parent_id, src.id)
    assert(child.session_file ~= src_session_file)
  end)
end)

suite.test("backend_session_id-only thread resolves .pide/sessions JSONL on fork", function()
  with_workspace("fork-resolve-id", function(ws)
    local thread = require("pide.thread")
    local sid = "11111111-2222-3333-4444-555555555555"
    local resolved_path = write_session_jsonl(
      ws.root .. "/.pide/sessions/2026-12-03T00-00-00Z_" .. sid .. ".jsonl",
      { type = "session", id = sid, cwd = ws.root },
      {
        msg_entry("e1", nil, "user", "id-only q"),
        msg_entry("e2", "e1", "assistant", "id-only a"),
      }
    )
    local disk_before = helpers.read_file(resolved_path)

    local id_src = assert(thread.create({
      ws_id = ws.id,
      title = "IdOnlySrc",
      backend_session_id = sid,
      session_file = nil,
    }))
    local id_child = assert(thread.fork(id_src.id))
    assert(id_child.backend_session_id ~= sid)
    assert(id_child.session_file ~= resolved_path)
    helpers.assert_eq(#id_child.messages, 2)
    helpers.assert_eq(id_child.messages[2].text, "id-only a")
    helpers.assert_eq(id_child.fork_entry_id, "e2")
    helpers.assert_eq(id_child.leaf_entry_id, "e2")
    helpers.assert_eq(helpers.read_file(resolved_path), disk_before)
  end)
end)

suite.test("interrupted thread with hanging user leaf preserves leaf on fork", function()
  with_workspace("fork-interrupted-leaf", function(ws)
    local thread = require("pide.thread")
    local hang_sid = "66666666-7777-8888-9999-aaaaaaaaaaaa"
    local hang_path = write_session_jsonl(
      ws.root .. "/.pide/sessions/mock_" .. hang_sid .. ".jsonl",
      { type = "session", id = hang_sid, cwd = ws.root },
      {
        msg_entry("e1", nil, "user", "first q"),
        msg_entry("e2", "e1", "assistant", "first a"),
        msg_entry("e3", "e2", "user", "hanging user leaf"),
      }
    )
    local hang_disk_before = helpers.read_file(hang_path)

    local hang_src = assert(thread.create({
      ws_id = ws.id,
      title = "InterruptedSrc",
      backend_session_id = hang_sid,
      session_file = hang_path,
      leaf_entry_id = "e3",
      messages = {
        { role = "user", text = "first q", entry_id = "e1", session_file = hang_path },
        { role = "assistant", text = "first a", entry_id = "e2", session_file = hang_path },
        { role = "user", text = "hanging user leaf", entry_id = "e3", session_file = hang_path },
      },
    }))
    hang_src.status = "interrupted"

    local hang_child = assert(thread.fork(hang_src.id))
    assert(hang_child.session_file ~= hang_path)
    helpers.assert_eq(hang_child.fork_entry_id, "e3")
    helpers.assert_eq(hang_child.leaf_entry_id, "e3")
    helpers.assert_eq(#hang_child.messages, 3)
    helpers.assert_eq(hang_child.messages[3].role, "user")
    helpers.assert_eq(hang_child.messages[3].text, "hanging user leaf")
    helpers.assert_eq(hang_child.messages[3].entry_id, "e3")
    helpers.assert_eq(helpers.read_file(hang_path), hang_disk_before)
  end)
end)

suite.test(
  "restart reload restores materialized fork lineage and independent transcripts",
  function()
    with_workspace("fork-restart-mat", function(ws, repo)
      local workspace = require("pide.workspace")
      local thread = require("pide.thread")

      local parent = assert(thread.create({ ws_id = ws.id, title = "PersistParent" }))
      assert(thread.send(parent.id, "common prefix"))
      wait_idle(parent, 2)
      local fork_eid = parent.leaf_entry_id

      local child = assert(thread.fork(parent.id, { title = "PersistChild" }))
      assert(thread.send(child.id, "child branch work"))
      wait_idle(child, 4)
      local child_leaf_id = child.leaf_entry_id

      local grandchild = assert(thread.fork(child.id, { title = "PersistGrandchild" }))
      assert(thread.send(parent.id, "parent branch work"))
      wait_idle(parent, 4)

      local ids = { parent = parent.id, child = child.id, grand = grandchild.id }
      workspace.close_all_stores()
      helpers.reset_all_modules()
      helpers.cleanup_nvim(repo)

      pide.setup({ agent = { command = { helpers.PYTHON, "-u", helpers.MOCK_PI } } })
      local ws2 = assert(workspace.open_default(repo, {
        silent = true,
        skip_git_cache_refresh = true,
      }))
      local thread2 = require("pide.thread")
      local restored = assert(thread2.restore_workspace(ws2))
      helpers.assert_eq(#restored, 3)

      local r_parent = assert(thread2.get(ids.parent))
      local r_child = assert(thread2.get(ids.child))
      local r_grand = assert(thread2.get(ids.grand))

      helpers.assert_eq({ r_parent.origin, r_parent.parent_id }, { "new", nil })
      helpers.assert_eq(r_parent.messages[3].text, "parent branch work")
      helpers.assert_eq({ r_child.origin, r_child.parent_id, r_child.fork_entry_id }, {
        "fork",
        ids.parent,
        fork_eid,
      })
      helpers.assert_eq(r_child.entry_lineage, { { thread_id = ids.parent, entry_id = fork_eid } })
      helpers.assert_eq(r_child.messages[3].text, "child branch work")
      assert(r_child.session_file ~= r_parent.session_file)
      helpers.assert_eq(r_grand.fork_entry_id, child_leaf_id)
      helpers.assert_eq(r_grand.entry_lineage, {
        { thread_id = ids.parent, entry_id = fork_eid },
        { thread_id = ids.child, entry_id = child_leaf_id },
      })
    end)
  end
)

suite.test("restart reload restores unmaterialized fork lineage and offline messages", function()
  with_workspace("fork-restart-unmat", function(ws, repo)
    local workspace = require("pide.workspace")
    local thread = require("pide.thread")

    local unmat_parent = assert(thread.create({
      ws_id = ws.id,
      title = "UnmatParent",
      messages = { { role = "user", text = "offline note" } },
    }))
    local unmat_child = assert(thread.fork(unmat_parent.id, { title = "UnmatChild" }))
    local parent_id, child_id = unmat_parent.id, unmat_child.id

    workspace.close_all_stores()
    helpers.reset_all_modules()
    helpers.cleanup_nvim(repo)

    pide.setup({ agent = { command = { helpers.PYTHON, "-u", helpers.MOCK_PI } } })
    local ws2 = assert(workspace.open_default(repo, {
      silent = true,
      skip_git_cache_refresh = true,
    }))
    local thread2 = require("pide.thread")
    assert(thread2.restore_workspace(ws2))

    local r_child = assert(thread2.get(child_id))
    helpers.assert_eq(r_child.origin, "fork")
    helpers.assert_eq(r_child.parent_id, parent_id)
    helpers.assert_eq(#r_child.messages, 1)
    helpers.assert_eq(r_child.messages[1].text, "offline note")
  end)
end)

suite.test("<leader>at Thread Tree renders markers and toggles preview and history", function()
  with_workspace("tree-ui-toggles", function(ws)
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.notify = function() end
    local root = assert(thread.create({ ws_id = ws.id, title = "RootBranch" }))
    send_idle(thread, root, "turn one", 2)
    send_idle(thread, root, "turn two", 4)
    local _ = assert(thread.fork(root.id, { title = "ExistingFork" }))

    keys.arm_leader_seq()
    vim.api.nvim_feedkeys("t", "x", false)

    local st = assert(ui.current_thread_tree())
    local tree_buf = st.frame.buf
    helpers.assert_contains(vim.api.nvim_buf_get_name(tree_buf), "pide://tree/" .. root.id)
    helpers.assert_eq(vim.wo[st.frame.win].winfixbuf, true)

    local rendered = helpers.buf_text(tree_buf)
    helpers.assert_contains(rendered, "★")
    helpers.assert_contains(rendered, "ExistingFork")
    helpers.assert_contains(rendered, "[history]")

    vim.api.nvim_feedkeys("p", "x", false)
    helpers.assert_contains(helpers.buf_text(tree_buf), "[preview]")
    vim.api.nvim_feedkeys("p", "x", false)
    assert(not helpers.buf_text(tree_buf):find("[preview]", 1, true))

    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
    assert(not helpers.buf_text(tree_buf):find("[history]", 1, true))
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
    helpers.assert_contains(helpers.buf_text(tree_buf), "[history]")
  end)
end)

suite.test("Thread Tree q restores dirty code buffer, cursor, and keeps Nav open", function()
  with_workspace("tree-ui-restore", function(ws, repo)
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.notify = function() end
    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local code_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(code_buf, 0, 1, false, { "local a = 42" })
    vim.api.nvim_win_set_cursor(0, { 3, 4 })
    local _ = assert(thread.create({ ws_id = ws.id, title = "RestoreRoot" }))

    local nav_panel = assert(ui.open_nav())
    vim.api.nvim_set_current_win(nav_panel.origin_win)
    local code_win = vim.api.nvim_get_current_win()

    keys.arm_leader_seq()
    vim.api.nvim_feedkeys("t", "x", false)
    local tree_buf = assert(ui.current_thread_tree()).frame.buf
    assert(vim.api.nvim_win_is_valid(nav_panel.win))

    vim.api.nvim_feedkeys("q", "x", false)
    helpers.assert_eq(ui.view_stack_depth(), 0)
    helpers.assert_eq(vim.api.nvim_buf_is_valid(tree_buf), false)
    helpers.assert_eq(vim.api.nvim_get_current_win(), code_win)
    helpers.assert_eq(vim.bo[code_buf].modified, true)
    helpers.assert_eq(vim.api.nvim_win_get_cursor(code_win), { 3, 4 })
  end)
end)

suite.test("Thread Tree f keymap forks selected active thread node", function()
  with_workspace("tree-ui-fork", function(ws)
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.notify = function() end
    local root = assert(thread.create({ ws_id = ws.id, title = "RootBranch" }))
    local existing = assert(thread.fork(root.id, { title = "ExistingFork" }))

    assert(ui.open_thread(existing.id))
    keys.dispatch_key("t")
    vim.api.nvim_feedkeys("f", "x", false)

    helpers.assert_eq(ui.view_stack_depth(), 0)
    local forked = assert(thread.get(ui.active_thread_id()))
    helpers.assert_eq(forked.parent_id, existing.id)
    helpers.assert_eq(forked.origin, "fork")
  end)
end)

suite.test("Thread Tree expands non-active unloaded thread history offline with labels", function()
  with_workspace("tree-bg-expand", function(ws)
    local keys = require("pide.keys")
    local ui = require("pide.ui")

    vim.notify = function() end
    local bg_th, bg_path, bg_bytes = create_unloaded_bg_thread(ws)
    local active_th = assert(ui.open_thread(nil, { create_new = true }))
    helpers.assert_eq(ui.active_thread_id(), active_th.id)

    keys.dispatch_key("t")
    local st = assert(ui.current_thread_tree())
    helpers.assert_eq(st.row_by_key["history:" .. bg_th.id .. ":e2"], nil)

    local bg_row = assert(st.row_by_key["thread:" .. bg_th.id])
    vim.api.nvim_win_set_cursor(st.frame.win, { bg_row, 0 })
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)

    st = assert(ui.current_thread_tree())
    assert(st.row_by_key["history:" .. bg_th.id .. ":e1"] ~= nil)
    assert(st.row_by_key["history:" .. bg_th.id .. ":e2"] ~= nil)
    assert(st.row_by_key["history:" .. bg_th.id .. ":e3"] ~= nil)
    local text = helpers.buf_text(st.frame.buf)
    helpers.assert_contains(text, "bg answer 1")
    helpers.assert_contains(text, "[good-point]")
    helpers.assert_eq(helpers.read_file(bg_path), bg_bytes)
  end)
end)

suite.test("Thread Tree forks historical entry node of unloaded thread offline", function()
  with_workspace("tree-bg-fork-hist", function(ws)
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.notify = function() end
    local bg_th, bg_path, bg_bytes = create_unloaded_bg_thread(ws)
    local _ = assert(ui.open_thread(nil, { create_new = true }))

    keys.dispatch_key("t")
    local st = assert(ui.current_thread_tree())
    vim.api.nvim_win_set_cursor(st.frame.win, { assert(st.row_by_key["thread:" .. bg_th.id]), 0 })
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)

    st = assert(ui.current_thread_tree())
    local hist_row = assert(st.row_by_key["history:" .. bg_th.id .. ":e2"])
    vim.api.nvim_win_set_cursor(st.frame.win, { hist_row, 0 })
    vim.api.nvim_feedkeys("f", "x", false)

    helpers.assert_eq(ui.view_stack_depth(), 0)
    local forked = assert(thread.get(ui.active_thread_id()))
    helpers.assert_eq(forked.parent_id, bg_th.id)
    helpers.assert_eq(forked.fork_entry_id, "e2")
    helpers.assert_eq(forked.entry_lineage, { { thread_id = bg_th.id, entry_id = "e2" } })
    helpers.assert_eq(#forked.messages, 2)
    helpers.assert_eq(forked.messages[2].text, "bg answer 1")
    helpers.assert_eq(helpers.read_file(bg_path), bg_bytes)
  end)
end)

suite.test("Thread Tree forks leaf node of unloaded thread offline", function()
  with_workspace("tree-bg-fork-leaf", function(ws)
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.notify = function() end
    local bg_th, bg_path, bg_bytes = create_unloaded_bg_thread(ws)
    local _ = assert(ui.open_thread(nil, { create_new = true }))

    keys.dispatch_key("t")
    local st = assert(ui.current_thread_tree())
    vim.api.nvim_win_set_cursor(st.frame.win, { assert(st.row_by_key["thread:" .. bg_th.id]), 0 })
    vim.api.nvim_feedkeys("f", "x", false)

    local leaf_fork = assert(thread.get(ui.active_thread_id()))
    helpers.assert_eq(leaf_fork.parent_id, bg_th.id)
    helpers.assert_eq(leaf_fork.fork_entry_id, "e4")
    helpers.assert_eq(#leaf_fork.messages, 4)
    helpers.assert_eq(helpers.read_file(bg_path), bg_bytes)
  end)
end)

suite.test(
  "Thread buffer f keymap forks active thread with copied draft and updates Nav",
  function()
    with_workspace("tree-buf-f", function()
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local src = assert(ui.open_thread())
      assert(thread.send(src.id, "menu fork test"))
      wait_idle(src, 2)
      ui.buffers.set_composer_text(src.id, "copied draft")

      local layout = assert(ui.current_thread_windows())
      vim.api.nvim_set_current_win(layout.twin)
      vim.api.nvim_feedkeys("f", "x", false)

      local child_id = assert(ui.active_thread_id())
      assert(child_id ~= src.id)
      local child = assert(thread.get(child_id))
      helpers.assert_eq(child.parent_id, src.id)
      helpers.assert_eq(child.origin, "fork")
      helpers.assert_eq(child.fork_entry_id, src.leaf_entry_id)
      helpers.assert_eq(ui.buffers.composer_text(child.id), "copied draft")
      local child_bufs = assert(ui.buffers.get_buffers(child.id))
      helpers.assert_contains(helpers.buf_text(child_bufs.tbuf), "menu fork test")

      local panel = assert(ui.open_nav())
      helpers.assert_contains(helpers.buf_text(panel.buf), child.title)
    end)
  end
)

suite.test("Thread dot menu forks from current node and opens and pops Thread Tree", function()
  with_workspace("tree-dot-menu", function()
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local src = assert(ui.open_thread())
    local layout = assert(ui.current_thread_windows())
    vim.api.nvim_set_current_win(layout.twin)

    vim.api.nvim_feedkeys(".", "x", false)
    local menu1 = assert(ui.floats.active_floats()[1])
    menu1.move(1)
    menu1.confirm()

    local child_id = assert(ui.active_thread_id())
    assert(child_id ~= src.id)
    local child = assert(thread.get(child_id))
    helpers.assert_eq(child.parent_id, src.id)
    helpers.assert_eq(child.origin, "fork")

    layout = assert(ui.current_thread_windows())
    vim.api.nvim_set_current_win(layout.twin)
    vim.api.nvim_feedkeys(".", "x", false)
    local menu2 = assert(ui.floats.active_floats()[1])
    for _ = 1, 9 do
      menu2.move(1)
    end
    menu2.confirm()
    helpers.assert_eq(ui.view_stack_depth(), 1)
    assert(ui.current_thread_tree() ~= nil)
    helpers.assert_contains(vim.api.nvim_buf_get_name(0), "pide://tree/" .. child_id)

    vim.api.nvim_feedkeys("q", "x", false)
    helpers.assert_eq(ui.view_stack_depth(), 0)
    helpers.assert_eq(ui.active_thread_id(), child_id)
    assert(ui.current_thread_windows() ~= nil)
  end)
end)

suite.test("pop_view reconciles Nav and Queue Shelf docks without stealing focus", function()
  with_workspace("view-stack-docks", function(ws, repo)
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local code_buf = vim.api.nvim_get_current_buf()
    local code_win = vim.api.nvim_get_current_win()
    local _ = assert(thread.create({ ws_id = ws.id, title = "DockRoot" }))

    local _ = assert(ui.open_nav())
    vim.api.nvim_set_current_win(code_win)
    assert(ui.current_nav() ~= nil)
    helpers.assert_eq(ui.current_queue_shelf(), nil)

    keys.dispatch_key("t")
    helpers.assert_eq(ui.view_stack_depth(), 1)
    ui.close_nav()
    local _ = assert(ui.open_queue_shelf())
    helpers.assert_eq(ui.current_nav(), nil)
    assert(ui.current_queue_shelf() ~= nil)

    local _ = assert(ui.pop_view())
    helpers.assert_eq(ui.view_stack_depth(), 0)
    assert(ui.current_nav() ~= nil, "Nav open before push must re-open on pop")
    helpers.assert_eq(ui.current_queue_shelf(), nil, "Shelf opened inside Tree must close")
    helpers.assert_eq(vim.api.nvim_get_current_win(), code_win)
    helpers.assert_eq(vim.api.nvim_get_current_buf(), code_buf)
  end)
end)

suite.test("pop_view restores full dual Thread layout from single-pane Thread", function()
  with_workspace("view-stack-single-pane", function(ws)
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(thread.create({ ws_id = ws.id, title = "SinglePaneRoot" }))
    assert(ui.open_thread(th.id))
    local layout = assert(ui.current_thread_windows())
    vim.api.nvim_win_close(layout.cwin, true)
    helpers.assert_eq(ui.current_thread_windows(), nil)

    keys.dispatch_key("t")
    helpers.assert_eq(ui.view_stack_depth(), 1)
    assert(ui.pop_view())
    helpers.assert_eq(ui.view_stack_depth(), 0)

    local restored = assert(ui.current_thread_windows())
    helpers.assert_eq(restored.thread_id, th.id)
    helpers.assert_eq(vim.wo[restored.twin].winfixbuf, true)
    helpers.assert_eq(vim.wo[restored.cwin].winfixbuf, true)
    local cur = vim.api.nvim_get_current_win()
    assert(cur == restored.twin or cur == restored.cwin)
  end)
end)

suite.test("multi-tabpage Thread Trees isolate buffers for the same Thread", function()
  with_workspace("tree-multitab", function(ws, repo, run_dir)
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    local th = assert(thread.create({ ws_id = ws.id, title = "SharedRoot" }))
    local tab1 = vim.api.nvim_get_current_tabpage()
    keys.dispatch_key("t")
    local buf1 = assert(ui.current_thread_tree(tab1)).frame.buf

    local ws2 = assert(workspace.create_managed({
      source_root = repo,
      name = "tab2-branch",
      worktree_base = run_dir .. "/worktrees",
      silent = true,
    }))
    local _ = assert(workspace.switch(ws2.id))
    local tab2 = vim.api.nvim_get_current_tabpage()
    assert(tab2 ~= tab1)

    local buf2 = assert(ui.open_thread_tree({ thread_id = th.id })).frame.buf
    assert(buf2 ~= buf1)
    assert(vim.api.nvim_buf_is_valid(buf1))
    assert(vim.api.nvim_buf_is_valid(buf2))
    helpers.assert_contains(vim.api.nvim_buf_get_name(buf1), "pide://tree/" .. th.id)
    helpers.assert_contains(vim.api.nvim_buf_get_name(buf2), "pide://tree/" .. th.id)
    assert(vim.api.nvim_buf_get_name(buf1) ~= vim.api.nvim_buf_get_name(buf2))

    local _ = assert(ui.pop_view(tab2))
    local _ = assert(workspace.switch(ws.id))
    helpers.assert_eq(vim.api.nvim_get_current_tabpage(), tab1)
    local _ = assert(ui.pop_view(tab1))
    helpers.assert_eq(vim.api.nvim_buf_is_valid(buf1), false)
  end)
end)

suite.test("activating code tab discards Thread Tree and cleans external split", function()
  with_workspace("tree-split-discard", function(ws, repo)
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local app_buf = vim.api.nvim_get_current_buf()
    assert(thread.create({ ws_id = ws.id, title = "SplitRoot" }))

    vim.cmd("vsplit " .. vim.fn.fnameescape(repo .. "/helper.lua"))
    local other_buf = vim.api.nvim_get_current_buf()
    local other_win = vim.api.nvim_get_current_win()
    keys.dispatch_key("t")
    local split_tree_buf = assert(ui.current_thread_tree()).frame.buf
    helpers.assert_eq(vim.api.nvim_win_get_buf(other_win), split_tree_buf)

    assert(ui.activate_tab(1))
    helpers.assert_eq(ui.view_stack_depth(), 0)
    helpers.assert_eq(vim.api.nvim_get_current_buf(), app_buf)
    helpers.assert_eq(vim.api.nvim_buf_is_valid(split_tree_buf), false)
    helpers.assert_eq(vim.api.nvim_win_get_buf(other_win), other_buf)
    helpers.assert_eq(vim.wo[other_win].winfixbuf, false)
  end)
end)

suite.test("Thread Tree X stops bound subagent run and notifies when unbound", function()
  with_workspace("tree-stop-run", function(ws)
    local subagents = require("pide.subagents")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local notices = {}
    vim.notify = function(msg)
      table.insert(notices, tostring(msg))
    end

    local run =
      assert(subagents.spawn({ goal = "HOLD:tree-stop" }, { source_workspace_id = ws.id }))
    local th_bound = assert(thread.create({ ws_id = ws.id, title = "BoundTree" }))
    assert(thread.bind_run(run.run_id, th_bound.id))
    local th_plain = assert(thread.create({ ws_id = ws.id, title = "PlainTree" }))

    local st = assert(ui.open_thread_tree({ thread_id = th_bound.id }))
    vim.api.nvim_win_set_cursor(st.frame.win, { st.row_by_key["thread:" .. th_bound.id], 0 })
    vim.api.nvim_feedkeys("X", "x", false)
    helpers.assert_eq(subagents.status(run.run_id), "cancelled")
    helpers.assert_eq(thread.binding_for_thread(th_bound.id), nil)
    helpers.assert_contains(notices[#notices], run.run_id)

    st = assert(ui.current_thread_tree())
    vim.api.nvim_win_set_cursor(st.frame.win, { st.row_by_key["thread:" .. th_plain.id], 0 })
    vim.api.nvim_feedkeys("X", "x", false)
    helpers.assert_contains(notices[#notices], "No active subagent run")
  end)
end)

suite.test("Thread Tree s routes active thread node through open_subagent_create", function()
  with_workspace("tree-subagent-active", function(_, _, _, ctx)
    local keys = require("pide.keys")
    local ui = require("pide.ui")

    vim.notify = function() end
    local active_th = assert(ui.open_thread(nil, { create_new = true }))
    helpers.assert_eq(ui.active_thread_id(), active_th.id)

    local captured = {}
    local orig_open = ui.open_subagent_create
    ctx.on_cleanup("restore ui.open_subagent_create", function()
      ui.open_subagent_create = orig_open
    end)
    ui.open_subagent_create = function(opts)
      table.insert(captured, vim.deepcopy(opts))
      return orig_open(opts)
    end

    keys.dispatch_key("t")
    local st = assert(ui.current_thread_tree())
    vim.api.nvim_win_set_cursor(
      st.frame.win,
      { assert(st.row_by_key["thread:" .. active_th.id]), 0 }
    )
    vim.api.nvim_feedkeys("s", "x", false)

    local form = assert(ui.floats.active_floats()[1])
    helpers.assert_eq(form.get_state().source_thread_id, active_th.id)
    helpers.assert_eq(#captured, 1)
    helpers.assert_eq(captured[1].parent_thread_id, active_th.id)
    form.close()
  end)
end)

suite.test("Thread Tree s spawns subagent from inactive unloaded thread node", function()
  with_workspace("tree-subagent-inactive", function(ws)
    local keys = require("pide.keys")
    local subagents = require("pide.subagents")
    local ui = require("pide.ui")

    vim.notify = function() end
    local inactive_th = create_history_thread(ws)
    assert(ui.open_thread(nil, { create_new = true }))

    keys.dispatch_key("t")
    local st = assert(ui.current_thread_tree())
    vim.api.nvim_win_set_cursor(
      st.frame.win,
      { assert(st.row_by_key["thread:" .. inactive_th.id]), 0 }
    )
    vim.api.nvim_feedkeys("s", "x", false)

    local form = assert(ui.floats.active_floats()[1])
    helpers.assert_eq(form.get_state().source_thread_id, inactive_th.id)
    assert(form.set_field("goal", "implement from inactive thread"))
    assert(form.set_field("workspace", { mode = "current", ws_id = ws.id }))
    local res, submit_err = form.submit()
    helpers.assert_eq(submit_err, nil)
    helpers.assert_eq(res.thread.parent_id, inactive_th.id)
    helpers.assert_eq(res.thread.fork_entry_id, "e4")
    helpers.assert_eq(res.thread.entry_lineage, { { thread_id = inactive_th.id, entry_id = "e4" } })
    helpers.assert_eq(res.task_package.source_ref.branch_leaf_id, "e4")
    helpers.assert_contains(res.task_package.source_ref.excerpt, "later unrelated reply")
    helpers.wait_for(function()
      return subagents.status(res.run.run_id) == "completed"
    end, 4000)
  end)
end)

suite.test("Thread Tree s spawns subagent from expanded historical entry node", function()
  with_workspace("tree-subagent-history", function(ws, _, _, ctx)
    local keys = require("pide.keys")
    local subagents = require("pide.subagents")
    local ui = require("pide.ui")

    vim.notify = function() end
    local inactive_th = create_history_thread(ws)
    local _ = assert(ui.open_thread(nil, { create_new = true }))

    local captured = {}
    local orig_open = ui.open_subagent_create
    ctx.on_cleanup("restore ui.open_subagent_create", function()
      ui.open_subagent_create = orig_open
    end)
    ui.open_subagent_create = function(opts)
      table.insert(captured, vim.deepcopy(opts))
      return orig_open(opts)
    end

    keys.dispatch_key("t")
    local st = assert(ui.current_thread_tree())
    vim.api.nvim_win_set_cursor(
      st.frame.win,
      { assert(st.row_by_key["thread:" .. inactive_th.id]), 0 }
    )
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)

    st = assert(ui.current_thread_tree())
    vim.api.nvim_win_set_cursor(
      st.frame.win,
      { assert(st.row_by_key["history:" .. inactive_th.id .. ":e2"]), 0 }
    )
    vim.api.nvim_feedkeys("s", "x", false)

    local form = assert(ui.floats.active_floats()[1])
    local hstate = form.get_state()
    helpers.assert_eq({ hstate.source_thread_id, hstate.source_entry_id }, { inactive_th.id, "e2" })
    local _ = assert(form.set_field("goal", "derive from historical checkpoint"))
    local _ = assert(form.set_field("workspace", { mode = "current", ws_id = ws.id }))
    local res, submit_err = form.submit()
    helpers.assert_eq(submit_err, nil)
    helpers.assert_eq(
      { res.thread.origin, res.thread.parent_id, res.thread.fork_entry_id },
      { "subagent", inactive_th.id, "e2" }
    )
    helpers.assert_eq(res.thread.entry_lineage, { { thread_id = inactive_th.id, entry_id = "e2" } })
    helpers.assert_contains(res.task_package.source_ref.excerpt, "checkpoint design answer")
    assert(not res.task_package.source_ref.excerpt:find("later unrelated", 1, true))
    local saw_att = false
    for _, att in ipairs(res.task_package.attachments or {}) do
      if att.kind == "thread_branch" and att.id == inactive_th.id .. "@e2" then
        saw_att = true
      end
    end
    assert(saw_att, "history node subagent must include thread_branch attachment")
    helpers.assert_eq(
      { #captured, captured[1].source_workspace_id, captured[1].source_entry_id },
      { 1, ws.id, "e2" }
    )
    helpers.wait_for(function()
      return subagents.status(res.run.run_id) == "completed"
    end, 4000)
  end)
end)

suite.test("Thread Tree s warns and returns on history node without entry_id", function()
  with_workspace("tree-subagent-no-eid", function(ws)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local notices = {}
    vim.notify = function(msg, level)
      table.insert(notices, { msg = tostring(msg), level = level })
    end

    local th = assert(thread.create({
      ws_id = ws.id,
      title = "NoEntryIds",
      messages = {
        { role = "user", text = "first message without entry_id" },
        { role = "assistant", text = "second message without entry_id" },
      },
    }))

    local st = assert(ui.open_thread_tree({ thread_id = th.id }))
    vim.api.nvim_win_set_cursor(
      st.frame.win,
      { assert(st.row_by_key["history:" .. th.id .. ":1"]), 0 }
    )
    vim.api.nvim_feedkeys("s", "x", false)

    helpers.assert_eq(#ui.floats.active_floats(), 0)
    assert(#notices >= 1)
    helpers.assert_eq(notices[#notices].level, vim.log.levels.WARN)
    helpers.assert_contains(notices[#notices].msg, "entry_id")
  end)
end)

suite.test("thread.get_history_entries resolves label undo without mutating source", function()
  with_workspace("lineage-label-undo", function(ws)
    local thread = require("pide.thread")
    local sid = "label-undo-session"
    local session_path = write_session_jsonl(
      ws.root .. "/.pide/sessions/2026-04-17_" .. sid .. ".jsonl",
      { type = "session", version = 3, id = sid, cwd = ws.root },
      {
        msg_entry("e1", nil, "user", "q1"),
        label_entry("l1", "e1", "e1", "draft-tag"),
        msg_entry("e2", "l1", "assistant", "a1"),
        label_entry("l2", "e2", "e1", "final-tag"),
        label_entry("l3", "l2", "e2", "temp-nil"),
        label_entry("l4", "l3", "e2", nil),
        msg_entry("e3", "l4", "user", "q2"),
        label_entry("l5", "e3", "e3", "temp-empty"),
        label_entry("l6", "l5", "e3", ""),
        msg_entry("e4", "l6", "assistant", "a2"),
      }
    )
    local bytes_before = helpers.read_file(session_path)

    local th = assert(thread.create({
      ws_id = ws.id,
      title = "LabelUndo",
      session_file = session_path,
    }))
    local hist = assert(thread.get_history_entries(th.id))
    helpers.assert_eq(#hist, 4)
    helpers.assert_eq(hist[1].label, "final-tag")
    helpers.assert_eq({ hist[2].label, hist[3].label, hist[4].label }, { nil, nil, nil })
    helpers.assert_eq(helpers.read_file(session_path), bytes_before)
  end)
end)

suite.test("thread lineage and fork report explicit error on missing parent", function()
  with_workspace("lineage-missing-parent", function(ws)
    local thread = require("pide.thread")
    local missing_path = write_session_jsonl(
      ws.root .. "/.pide/sessions/missing_parent.jsonl",
      { type = "session", version = 3, id = "sess-missing", cwd = ws.root },
      {
        msg_entry("e1", "ghost-parent", "user", "orphan"),
        msg_entry("e2", "e1", "assistant", "child"),
      }
    )
    local missing_bytes = helpers.read_file(missing_path)
    local th_missing = assert(thread.create({
      ws_id = ws.id,
      title = "MissingParent",
      session_file = missing_path,
    }))

    local m_trace, m_trace_err = thread.trace_session_path(missing_path, { cutoff_entry_id = "e2" })
    local m_fork, m_fork_err = thread.fork(th_missing.id, { entry_id = "e2" })
    helpers.assert_eq(m_trace, nil)
    helpers.assert_eq(m_fork, nil)
    helpers.assert_eq(m_trace_err, "broken parentId chain: missing entry ghost-parent")
    helpers.assert_eq(m_fork_err, m_trace_err)
    helpers.assert_eq(helpers.read_file(missing_path), missing_bytes)
  end)
end)

suite.test("thread lineage and fork report explicit error on parent cycle", function()
  with_workspace("lineage-parent-cycle", function(ws)
    local thread = require("pide.thread")
    local cycle_path = write_session_jsonl(
      ws.root .. "/.pide/sessions/cycle_parent.jsonl",
      { type = "session", version = 3, id = "sess-cycle", cwd = ws.root },
      {
        msg_entry("c1", "l1", "user", "loop 1"),
        label_entry("l1", "c2", "c1", "loop-lbl"),
        msg_entry("c2", "c1", "assistant", "loop 2"),
      }
    )
    local cycle_bytes = helpers.read_file(cycle_path)
    local th_cycle = assert(thread.create({
      ws_id = ws.id,
      title = "CycleParent",
      session_file = cycle_path,
    }))

    local c_trace, c_trace_err = thread.trace_session_path(cycle_path, { cutoff_entry_id = "c2" })
    local c_fork, c_fork_err = thread.fork(th_cycle.id, { entry_id = "c2" })
    helpers.assert_eq(c_trace, nil)
    helpers.assert_eq(c_fork, nil)
    helpers.assert_eq(c_trace_err, "cycle detected in session entry chain")
    helpers.assert_eq(c_fork_err, c_trace_err)
    helpers.assert_eq(helpers.read_file(cycle_path), cycle_bytes)
  end)
end)

suite.test("thread resolves external session_file by explicit path", function()
  with_workspace("lineage-ext-path", function(ws, _, run_dir)
    local thread = require("pide.thread")
    local ext_path = write_session_jsonl(
      run_dir .. "/external-sessions/outside.jsonl",
      { type = "session", version = 3, id = "ext-sid", cwd = run_dir .. "/external-sessions" },
      { msg_entry("x1", nil, "user", "external root") }
    )
    local ext_bytes = helpers.read_file(ext_path)

    local th_ext = assert(thread.create({
      ws_id = ws.id,
      title = "ExternalSession",
      session_file = ext_path,
    }))
    helpers.assert_eq(thread.resolve_session_file(th_ext.id), ext_path)
    local ext_hist = assert(thread.get_history_entries(th_ext.id))
    helpers.assert_eq(#ext_hist, 1)
    helpers.assert_eq(ext_hist[1].entry_id, "x1")
    helpers.assert_eq(helpers.read_file(ext_path), ext_bytes)
  end)
end)

suite.test(
  "thread resolves same-project sibling session by header id and ignores other projects",
  function()
    with_workspace("lineage-sibling-id", function(ws_a, repo_a, run_dir)
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local ws_b = assert(workspace.create_managed({
        source_root = repo_a,
        name = "sibling-wt",
        branch = "pide/sibling-lineage",
        worktree_base = run_dir .. "/wt-base",
        silent = true,
      }))
      local repo_other = helpers.make_git_repo(run_dir, "repo-other-proj")
      local ws_other = assert(workspace.open_default(repo_other, {
        silent = true,
        skip_git_cache_refresh = true,
      }))

      local sibling_sid = "hdr-matched-sibling-sid"
      local sibling_path = write_session_jsonl(
        ws_b.root .. "/.pide/sessions/opaque_name.jsonl",
        { type = "session", version = 3, id = sibling_sid, cwd = ws_b.root },
        {
          msg_entry("s1", nil, "user", "sibling q"),
          msg_entry("s2", "s1", "assistant", "sibling a"),
        }
      )
      local sibling_bytes = helpers.read_file(sibling_path)

      local other_sid = "other-project-only-sid"
      write_session_jsonl(
        ws_other.root .. "/.pide/sessions/other.jsonl",
        { type = "session", version = 3, id = other_sid, cwd = ws_other.root },
        { msg_entry("o1", nil, "user", "other") }
      )

      local th_sib = assert(thread.create({
        ws_id = ws_a.id,
        title = "SiblingById",
        backend_session_id = sibling_sid,
      }))
      helpers.assert_eq(thread.resolve_session_file(th_sib.id), sibling_path)
      local sib_hist = assert(thread.get_history_entries(th_sib.id))
      helpers.assert_eq(#sib_hist, 2)
      helpers.assert_eq(sib_hist[2].entry_id, "s2")

      local sib_fork = assert(thread.fork(th_sib.id, { entry_id = "s1" }))
      helpers.assert_eq(sib_fork.fork_entry_id, "s1")
      helpers.assert_eq(#sib_fork.messages, 1)

      local th_other = assert(thread.create({
        ws_id = ws_a.id,
        title = "OtherProjectId",
        backend_session_id = other_sid,
      }))
      helpers.assert_eq(thread.resolve_session_file(th_other.id), nil)
      helpers.assert_eq(helpers.read_file(sibling_path), sibling_bytes)
    end)
  end
)

suite.run()
