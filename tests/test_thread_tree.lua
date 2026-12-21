local pide = require("pide")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local REPO_FILES = {
  ["app.lua"] = {
    "local a = 1",
    "local b = 2",
    "local c = 3",
    "local d = 4",
    "return a + b + c + d",
  },
}

local function with_workspace(prefix_or_opts, fn)
  local opts = type(prefix_or_opts) == "table" and vim.deepcopy(prefix_or_opts)
    or { prefix = prefix_or_opts }
  opts.prefix = opts.prefix or "tree"
  opts.files = opts.files or REPO_FILES
  helpers.with_workspace(opts, function(ctx)
    fn(ctx.ws, ctx.repo, ctx.run_dir, ctx.on_cleanup)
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

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test(
  "thread.fork on unmaterialized Thread copies state, lineage, plan, and enforces read_only",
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
      assert(child.id ~= src.id and child.origin == "fork" and child.parent_id == src.id)
      assert(
        child.backend_session_id == nil and child.session_file == nil and child.leaf_entry_id == nil
      )
      assert(#child.entry_lineage == 1 and child.entry_lineage[1].thread_id == src.id)
      assert(
        child.provider == "anthropic"
          and child.model == "claude-sonnet-4-5"
          and child.thinking == "medium"
      )
      assert(child.composer_draft == "unsent draft" and child.plan.steps[1] == "step 1")
      assert(#child.messages == 2 and #child.queue.steering == 0 and #child.queue.follow_up == 0)
      assert(created_events[#created_events] == child.id)

      table.insert(child.messages, { role = "user", text = "child only" })
      child.composer_draft = "child draft"
      child.plan.steps[1] = "mutated step"
      assert(
        #src.messages == 2
          and src.composer_draft == "unsent draft"
          and src.plan.steps[1] == "step 1"
      )

      -- Unmaterialized fork with a logical parent entry id must keep `leaf_entry_id == nil`
      -- so sending its first prompt reconciles and preserves the first turn in `child.messages`.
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
      assert(tagged_child.session_file == nil and tagged_child.backend_session_id == nil)
      assert(tagged_child.fork_entry_id == "e2")
      assert(tagged_child.leaf_entry_id == nil)
      assert(thread.send(tagged_child.id, "first prompt on unmaterialized fork"))
      wait_idle(tagged_child, 4)
      assert(tagged_child.session_file ~= nil and tagged_child.backend_session_id ~= nil)
      assert(
        tagged_child.messages[3].role == "user"
          and tagged_child.messages[3].text == "first prompt on unmaterialized fork"
      )
      assert(tagged_child.messages[4].role == "assistant")
      assert(tagged_child.leaf_entry_id ~= nil)

      -- Read-only workspace must reject fork cleanly.
      ws.store.read_only = true
      local denied, ro_err = thread.fork(src.id)
      ws.store.read_only = false
      assert(denied == nil and ro_err == "read_only")
    end)
  end
)

test("thread.fork on materialized Pi Thread isolates session and records lineage", function()
  with_workspace("fork-mat", function(ws)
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
    assert(thread.send(src.id, "second prompt"))
    wait_idle(src, 4)

    local leaf_before = src.leaf_entry_id
    local src_session_id = src.backend_session_id
    local src_session_file = src.session_file
    local src_disk_before = helpers.read_file(src_session_file)
    assert(leaf_before ~= nil and src_session_id ~= nil and src_session_file ~= nil)
    assert(src.status == "idle")

    local child = assert(thread.fork(src.id))
    assert(child.id ~= src.id and child.origin == "fork" and child.parent_id == src.id)
    assert(child.fork_entry_id == leaf_before and #child.entry_lineage == 1)
    assert(child.backend_session_id ~= nil and child.backend_session_id ~= src_session_id)
    assert(child.session_file ~= nil and child.session_file ~= src_session_file)
    local child_header = vim.json.decode(vim.fn.readfile(child.session_file, "", 1)[1])
    assert(child_header.version == 3 and child_header.id == child.backend_session_id)
    assert(child_header.parentSession == src_session_file and child_header.cwd == ws.root)
    assert(#child.messages == 4 and child.status == "idle")
    assert(helpers.read_file(src_session_file) == src_disk_before and #src.messages == 4)

    assert(thread.set_model(child.id, "openai", "gpt-5.2"))
    assert(thread.set_thinking(child.id, "low"))
    thread.update_draft(child.id, "child draft text")
    assert(thread.send(child.id, "child follow prompt"))
    wait_idle(child, 6)
    assert(src.model == "mock-sonnet" and src.thinking == "high" and src.composer_draft == "")
    assert(child.model == "gpt-5.2" and child.thinking == "low")
    assert(#src.messages == 4 and helpers.read_file(src_session_file) == src_disk_before)
    local grandchild = assert(thread.fork(child.id))
    assert(grandchild.parent_id == child.id)
    assert(#grandchild.entry_lineage == 2)
    assert(
      grandchild.entry_lineage[1].thread_id == src.id
        and grandchild.entry_lineage[1].entry_id == leaf_before
    )
    assert(
      grandchild.entry_lineage[2].thread_id == child.id
        and grandchild.entry_lineage[2].entry_id == child.leaf_entry_id
    )
  end)
end)

test(
  "thread.fork truncates historical assistant and user entries offline with byte-identical source",
  function()
    with_workspace("fork-history-entries", function(ws)
      local thread = require("pide.thread")

      local src = assert(thread.create({
        ws_id = ws.id,
        title = "HistorySrc",
        provider = "mock-provider",
        model = "mock-sonnet",
        thinking = "high",
      }))
      assert(thread.send(src.id, "turn one"))
      wait_idle(src, 2)
      assert(thread.send(src.id, "turn two"))
      wait_idle(src, 4)

      local e1_id = assert(src.messages[1].entry_id)
      local e2_id = assert(src.messages[2].entry_id)
      local src_leaf_before = src.leaf_entry_id
      local src_file = src.session_file
      local src_bytes_before = helpers.read_file(src_file)

      local child_asst = assert(thread.fork(src.id, { entry_id = e2_id }))
      assert(child_asst.parent_id == src.id and child_asst.origin == "fork")
      assert(child_asst.fork_entry_id == e2_id and child_asst.leaf_entry_id == e2_id)
      assert(
        #child_asst.entry_lineage == 1
          and child_asst.entry_lineage[1].thread_id == src.id
          and child_asst.entry_lineage[1].entry_id == e2_id
      )
      assert(child_asst.session_file ~= nil and child_asst.session_file ~= src_file)
      local asst_hdr = vim.json.decode(vim.fn.readfile(child_asst.session_file, "", 1)[1])
      assert(
        asst_hdr.type == "session"
          and asst_hdr.version == 3
          and asst_hdr.id == child_asst.backend_session_id
          and asst_hdr.cwd == ws.root
          and asst_hdr.parentSession == src_file
      )
      assert(#child_asst.messages == 2 and child_asst.messages[2].entry_id == e2_id)
      assert(thread.send(child_asst.id, "branch from assistant"))
      wait_idle(child_asst, 4)
      assert(
        child_asst.messages[3].text == "branch from assistant"
          and child_asst.messages[4].text == "echo:branch from assistant"
      )

      local child_user = assert(thread.fork(src.id, { entry_id = e1_id }))
      assert(child_user.parent_id == src.id and child_user.fork_entry_id == e1_id)
      assert(child_user.leaf_entry_id == e1_id and #child_user.messages == 1)
      assert(child_user.session_file ~= nil and child_user.session_file ~= src_file)
      assert(thread.send(child_user.id, "branch from user"))
      wait_idle(child_user, 3)
      assert(
        child_user.messages[2].text == "branch from user"
          and child_user.messages[3].text == "echo:branch from user"
      )

      local missing, missing_err = thread.fork(src.id, { entry_id = "nonexistent-id" })
      assert(missing == nil and type(missing_err) == "string")

      assert(helpers.read_file(src_file) == src_bytes_before)
      assert(src.leaf_entry_id == src_leaf_before and #src.messages == 4)
    end)
  end
)

test(
  "offline JSONL truncation filters chain labels, remaps compaction, and appends latest labels",
  function()
    with_workspace("fork-labels-compaction", function(ws)
      local thread = require("pide.thread")

      local sessions_dir = ws.root .. "/.pide/sessions"
      vim.fn.mkdir(sessions_dir, "p")
      local sid = "22222222-3333-4444-5555-666666666666"
      local src_path = sessions_dir .. "/2026-04-01T00-00-00Z_" .. sid .. ".jsonl"
      vim.fn.writefile({
        vim.json.encode({ type = "session", version = 3, id = sid, cwd = ws.root }),
        vim.json.encode({
          type = "message",
          id = "e1",
          parentId = vim.NIL,
          timestamp = "2026-04-01T00:00:01Z",
          message = { role = "user", content = { { type = "text", text = "q1" } } },
        }),
        vim.json.encode({
          type = "message",
          id = "e2",
          parentId = "e1",
          timestamp = "2026-04-01T00:00:02Z",
          message = { role = "assistant", content = { { type = "text", text = "a1" } } },
        }),
        vim.json.encode({
          type = "label",
          id = "l1",
          parentId = "e2",
          timestamp = "2026-04-01T00:00:03Z",
          targetId = "e1",
          label = "old-tag",
        }),
        vim.json.encode({
          type = "message",
          id = "e3",
          parentId = "l1",
          timestamp = "2026-04-01T00:00:04Z",
          message = { role = "user", content = { { type = "text", text = "q2" } } },
        }),
        vim.json.encode({
          type = "compaction",
          id = "c1",
          parentId = "e3",
          timestamp = "2026-04-01T00:00:05Z",
          firstKeptEntryId = "l1",
          summary = "compacted prefix",
          tokensBefore = 100,
        }),
        vim.json.encode({
          type = "message",
          id = "e4",
          parentId = "c1",
          timestamp = "2026-04-01T00:00:06Z",
          message = { role = "assistant", content = { { type = "text", text = "a2" } } },
        }),
        vim.json.encode({
          type = "label",
          id = "l2",
          parentId = "e4",
          timestamp = "2026-04-01T00:00:07Z",
          targetId = "e1",
          label = "latest-tag",
        }),
        vim.json.encode({
          type = "label",
          id = "l3",
          parentId = "l2",
          timestamp = "2026-04-01T00:00:08Z",
          targetId = "e4",
          label = "checkpoint",
        }),
        vim.json.encode({
          type = "label",
          id = "l4",
          parentId = "l3",
          timestamp = "2026-04-01T00:00:09Z",
          targetId = "e2",
          label = "cleared-soon",
        }),
        vim.json.encode({
          type = "label",
          id = "l5",
          parentId = "l4",
          timestamp = "2026-04-01T00:00:10Z",
          targetId = "e2",
          label = vim.NIL,
        }),
        vim.json.encode({
          type = "message",
          id = "e5",
          parentId = "l5",
          timestamp = "2026-04-01T00:00:11Z",
          message = { role = "user", content = { { type = "text", text = "future turn" } } },
        }),
        vim.json.encode({
          type = "label",
          id = "l6",
          parentId = "e5",
          timestamp = "2026-04-01T00:00:12Z",
          targetId = "e5",
          label = "future-label",
        }),
      }, src_path)
      local src_bytes = helpers.read_file(src_path)

      local src = assert(thread.create({
        ws_id = ws.id,
        title = "ComplexSession",
        backend_session_id = sid,
        session_file = src_path,
      }))

      local label_fork, label_err = thread.fork(src.id, { entry_id = "l1" })
      assert(label_fork == nil and type(label_err) == "string")

      local child = assert(thread.fork(src.id, { entry_id = "e4" }))
      assert(child.parent_id == src.id and child.fork_entry_id == "e4")
      assert(
        #child.entry_lineage == 1
          and child.entry_lineage[1].thread_id == src.id
          and child.entry_lineage[1].entry_id == "e4"
      )
      assert(#child.messages == 4 and child.messages[4].text == "a2")

      local child_lines = vim.fn.readfile(child.session_file)
      assert(#child_lines == 8)
      local hdr = vim.json.decode(child_lines[1])
      assert(
        hdr.type == "session"
          and hdr.version == 3
          and hdr.id == child.backend_session_id
          and hdr.cwd == ws.root
          and hdr.parentSession == src_path
      )

      local r1 = vim.json.decode(child_lines[2])
      local r2 = vim.json.decode(child_lines[3])
      local r3 = vim.json.decode(child_lines[4])
      local r4 = vim.json.decode(child_lines[5])
      local r5 = vim.json.decode(child_lines[6])
      local t1 = vim.json.decode(child_lines[7])
      local t2 = vim.json.decode(child_lines[8])

      assert(r1.id == "e1" and r1.parentId == vim.NIL)
      assert(r2.id == "e2" and r2.parentId == "e1")
      assert(r3.id == "e3" and r3.parentId == "e2")
      assert(r4.id == "c1" and r4.parentId == "e3" and r4.firstKeptEntryId == "e3")
      assert(r5.id == "e4" and r5.parentId == "c1")
      assert(
        t1.type == "label"
          and t1.targetId == "e1"
          and t1.label == "latest-tag"
          and t1.parentId == "e4"
      )
      assert(
        t2.type == "label"
          and t2.targetId == "e4"
          and t2.label == "checkpoint"
          and t2.parentId == t1.id
      )
      assert(helpers.read_file(src_path) == src_bytes)
    end)
  end
)

test("forking a running materialized Thread refuses cleanly and leaves source untouched", function()
  with_workspace("fork-running", function(ws)
    local thread = require("pide.thread")

    local src = assert(thread.create({
      ws_id = ws.id,
      title = "RunningSrc",
      provider = "mock-provider",
      model = "mock-sonnet",
      thinking = "high",
    }))
    assert(thread.send(src.id, "committed one"))
    wait_idle(src, 2)

    local leaf_before = src.leaf_entry_id
    local src_session_file = src.session_file
    local count_before = #thread.list(ws.id)

    assert(thread.send(src.id, "HOLD:inflight-secret"))
    assert(thread.send(src.id, "queued parent follow"))
    assert(src.status == "running")

    local denied, fork_err = thread.fork(src.id)
    assert(denied == nil and type(fork_err) == "string" and fork_err:find("running", 1, true))
    local hist_denied, hist_err = thread.fork(src.id, { entry_id = src.messages[1].entry_id })
    assert(hist_denied == nil and type(hist_err) == "string" and hist_err:find("running", 1, true))
    assert(#thread.list(ws.id) == count_before)
    assert(src.session_file == src_session_file and src.leaf_entry_id == leaf_before)
    assert(assert(thread.stop(src.id)).count == 1)

    src.status = "needs_input"
    local ni_child, ni_err = thread.fork(src.id)
    src.status = "idle"
    assert(ni_child == nil and type(ni_err) == "string" and ni_err:find("running", 1, true))

    local child = assert(thread.fork(src.id))
    assert(child.id ~= src.id and child.origin == "fork" and child.parent_id == src.id)
    assert(child.session_file ~= nil and child.session_file ~= src_session_file)
  end)
end)

test(
  "backend_session_id-only thread resolves .pide/sessions and interrupted leaf forks cleanly",
  function()
    with_workspace("fork-resolve-interrupted", function(ws)
      local thread = require("pide.thread")

      local sessions_dir = ws.root .. "/.pide/sessions"
      vim.fn.mkdir(sessions_dir, "p")

      -- 1) backend_session_id-only Thread (session_file = nil) resolves from .pide/sessions/.
      local sid = "11111111-2222-3333-4444-555555555555"
      local resolved_path = sessions_dir .. "/2026-12-03T00-00-00Z_" .. sid .. ".jsonl"
      vim.fn.writefile({
        vim.json.encode({ type = "session", id = sid, cwd = ws.root }),
        vim.json.encode({
          type = "message",
          id = "e1",
          parentId = vim.NIL,
          message = { role = "user", content = { { type = "text", text = "id-only q" } } },
        }),
        vim.json.encode({
          type = "message",
          id = "e2",
          parentId = "e1",
          message = { role = "assistant", content = { { type = "text", text = "id-only a" } } },
        }),
      }, resolved_path)
      local id_disk_before = helpers.read_file(resolved_path)

      local id_src = assert(thread.create({
        ws_id = ws.id,
        title = "IdOnlySrc",
        backend_session_id = sid,
        session_file = nil,
      }))
      local id_child = assert(thread.fork(id_src.id))
      assert(id_child.backend_session_id ~= nil and id_child.backend_session_id ~= sid)
      assert(id_child.session_file ~= nil and id_child.session_file ~= resolved_path)
      assert(#id_child.messages == 2 and id_child.messages[2].text == "id-only a")
      assert(id_child.fork_entry_id == "e2" and id_child.leaf_entry_id == "e2")
      assert(helpers.read_file(resolved_path) == id_disk_before)

      -- 2) Interrupted Thread with hanging user leaf preserves hanging leaf via `--fork`.
      local hang_sid = "66666666-7777-8888-9999-aaaaaaaaaaaa"
      local hang_path = sessions_dir .. "/mock_" .. hang_sid .. ".jsonl"
      vim.fn.writefile({
        vim.json.encode({ type = "session", id = hang_sid, cwd = ws.root }),
        vim.json.encode({
          type = "message",
          id = "e1",
          parentId = vim.NIL,
          message = { role = "user", content = { { type = "text", text = "first q" } } },
        }),
        vim.json.encode({
          type = "message",
          id = "e2",
          parentId = "e1",
          message = { role = "assistant", content = { { type = "text", text = "first a" } } },
        }),
        vim.json.encode({
          type = "message",
          id = "e3",
          parentId = "e2",
          message = { role = "user", content = { { type = "text", text = "hanging user leaf" } } },
        }),
      }, hang_path)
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
          {
            role = "user",
            text = "hanging user leaf",
            entry_id = "e3",
            session_file = hang_path,
          },
        },
      }))
      hang_src.status = "interrupted"

      local hang_child = assert(thread.fork(hang_src.id))
      assert(hang_child.session_file ~= nil and hang_child.session_file ~= hang_path)
      assert(hang_child.fork_entry_id == "e3" and hang_child.leaf_entry_id == "e3")
      assert(#hang_child.messages == 3)
      assert(
        hang_child.messages[3].role == "user"
          and hang_child.messages[3].text == "hanging user leaf"
          and hang_child.messages[3].entry_id == "e3"
      )
      assert(helpers.read_file(hang_path) == hang_disk_before)
    end)
  end
)

test(
  "restart reload from .pide/threads.json restores lineage and independent transcripts",
  function()
    with_workspace("fork-restart", function(ws, repo)
      local workspace = require("pide.workspace")
      local thread = require("pide.thread")

      local parent = assert(thread.create({ ws_id = ws.id, title = "PersistParent" }))
      assert(thread.send(parent.id, "common prefix"))
      wait_idle(parent, 2)
      local expected_fork_entry_id = parent.leaf_entry_id

      local child = assert(thread.fork(parent.id, { title = "PersistChild" }))
      assert(thread.send(child.id, "child branch work"))
      wait_idle(child, 4)
      local expected_child_leaf_id = child.leaf_entry_id

      local grandchild = assert(thread.fork(child.id, { title = "PersistGrandchild" }))
      assert(thread.send(parent.id, "parent branch work"))
      wait_idle(parent, 4)

      local unmat_parent = assert(thread.create({
        ws_id = ws.id,
        title = "UnmatParent",
        messages = { { role = "user", text = "offline note" } },
      }))
      local unmat_child = assert(thread.fork(unmat_parent.id, { title = "UnmatChild" }))

      local parent_id = parent.id
      local child_id = child.id
      local grandchild_id = grandchild.id
      local unmat_parent_id = unmat_parent.id
      local unmat_child_id = unmat_child.id

      -- Flush and close storage while in-memory threads are still populated (matches VimLeavePre)
      -- so workspace.reset() does not invoke on_before_close after thread.reset() clears state.
      require("pide.workspace").close_all_stores()
      helpers.reset_all_modules()
      helpers.cleanup_nvim(repo)

      pide.setup({ agent = { command = { helpers.PYTHON, "-u", helpers.MOCK_PI } } })
      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      local thread2 = require("pide.thread")
      local restored = assert(thread2.restore_workspace(ws2))
      assert(#restored == 5)

      local r_parent = assert(thread2.get(parent_id))
      local r_child = assert(thread2.get(child_id))
      local r_grand = assert(thread2.get(grandchild_id))
      local r_unmat_child = assert(thread2.get(unmat_child_id))

      assert(r_parent.origin == "new" and r_parent.parent_id == nil)
      assert(#r_parent.messages == 4 and r_parent.messages[3].text == "parent branch work")

      assert(r_child.origin == "fork" and r_child.parent_id == parent_id)
      assert(r_child.fork_entry_id == expected_fork_entry_id)
      assert(#r_child.entry_lineage == 1 and r_child.entry_lineage[1].thread_id == parent_id)
      assert(r_child.entry_lineage[1].entry_id == expected_fork_entry_id)
      assert(#r_child.messages == 4 and r_child.messages[3].text == "child branch work")
      assert(r_child.session_file ~= r_parent.session_file)

      assert(r_grand.origin == "fork" and r_grand.parent_id == child_id)
      assert(r_grand.fork_entry_id == expected_child_leaf_id)
      assert(#r_grand.entry_lineage == 2)
      assert(r_grand.entry_lineage[1].thread_id == parent_id)
      assert(r_grand.entry_lineage[2].thread_id == child_id)
      assert(#r_grand.messages == 4)

      assert(r_unmat_child.origin == "fork" and r_unmat_child.parent_id == unmat_parent_id)
      assert(#r_unmat_child.messages == 1 and r_unmat_child.messages[1].text == "offline note")
    end)
  end
)

test("<leader>at Thread Tree previews, toggles history, forks node, and restores view", function()
  with_workspace("tree-ui", function(ws, repo)
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.notify = function() end
    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local code_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(code_buf, 0, 1, false, { "local a = 42" })
    vim.api.nvim_win_set_cursor(0, { 3, 4 })
    assert(vim.bo[code_buf].modified == true)

    local root = assert(thread.create({ ws_id = ws.id, title = "RootBranch" }))
    assert(thread.send(root.id, "turn one"))
    wait_idle(root, 2)
    assert(thread.send(root.id, "turn two"))
    wait_idle(root, 4)

    local child_existing = assert(thread.fork(root.id, { title = "ExistingFork" }))

    local nav_panel = assert(ui.open_nav())
    vim.api.nvim_set_current_win(nav_panel.origin_win)
    local code_win = vim.api.nvim_get_current_win()

    keys.arm_leader_seq()
    vim.api.nvim_feedkeys("t", "x", false)

    assert(ui.view_stack_depth() == 1)
    local st = assert(ui.current_thread_tree())
    local tree_buf = st.frame.buf
    local tree_win = st.frame.win
    assert(vim.api.nvim_buf_get_name(tree_buf):find("pide://tree/" .. root.id, 1, true))
    assert(vim.wo[tree_win].winfixbuf == true)
    assert(vim.api.nvim_win_is_valid(nav_panel.win))

    local rendered = helpers.buf_text(tree_buf)
    assert(rendered:find("★", 1, true) and rendered:find("RootBranch", 1, true))
    assert(rendered:find("ExistingFork", 1, true) and rendered:find("[history]", 1, true))

    vim.api.nvim_feedkeys("p", "x", false)
    assert(helpers.buf_text(tree_buf):find("[preview]", 1, true))
    vim.api.nvim_feedkeys("p", "x", false)
    assert(not helpers.buf_text(tree_buf):find("[preview]", 1, true))

    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
    assert(not helpers.buf_text(tree_buf):find("[history]", 1, true))
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
    assert(helpers.buf_text(tree_buf):find("[history]", 1, true))

    vim.api.nvim_feedkeys("q", "x", false)
    assert(ui.view_stack_depth() == 0 and not vim.api.nvim_buf_is_valid(tree_buf))
    assert(vim.api.nvim_get_current_win() == code_win and vim.bo[code_buf].modified == true)
    local cur = vim.api.nvim_win_get_cursor(code_win)
    assert(cur[1] == 3 and cur[2] == 4)
    ui.close_nav()

    assert(ui.open_thread(child_existing.id))
    keys.dispatch_key("t")
    vim.api.nvim_feedkeys("f", "x", false)
    assert(ui.view_stack_depth() == 0)
    local forked_from_tree = assert(thread.get(ui.active_thread_id()))
    assert(forked_from_tree.parent_id == child_existing.id and forked_from_tree.origin == "fork")
  end)
end)

test(
  "Thread Tree expands non-active unloaded thread history offline and forks historical node",
  function()
    with_workspace("tree-nonactive-history-fork", function(ws)
      local keys = require("pide.keys")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      vim.notify = function() end

      local sessions_dir = ws.root .. "/.pide/sessions"
      vim.fn.mkdir(sessions_dir, "p")
      local bg_sid = "77777777-8888-9999-aaaa-bbbbbbbbbbbb"
      local bg_path = sessions_dir .. "/2026-04-02T00-00-00Z_" .. bg_sid .. ".jsonl"
      vim.fn.writefile({
        vim.json.encode({ type = "session", version = 3, id = bg_sid, cwd = ws.root }),
        vim.json.encode({
          type = "message",
          id = "e1",
          parentId = vim.NIL,
          timestamp = "2026-04-02T00:00:01Z",
          message = { role = "user", content = { { type = "text", text = "bg question 1" } } },
        }),
        vim.json.encode({
          type = "message",
          id = "e2",
          parentId = "e1",
          timestamp = "2026-04-02T00:00:02Z",
          message = { role = "assistant", content = { { type = "text", text = "bg answer 1" } } },
        }),
        vim.json.encode({
          type = "label",
          id = "l1",
          parentId = "e2",
          timestamp = "2026-04-02T00:00:03Z",
          targetId = "e2",
          label = "good-point",
        }),
        vim.json.encode({
          type = "message",
          id = "e3",
          parentId = "l1",
          timestamp = "2026-04-02T00:00:04Z",
          message = { role = "user", content = { { type = "text", text = "bg question 2" } } },
        }),
        vim.json.encode({
          type = "message",
          id = "e4",
          parentId = "e3",
          timestamp = "2026-04-02T00:00:05Z",
          message = { role = "assistant", content = { { type = "text", text = "bg answer 2" } } },
        }),
      }, bg_path)
      local bg_bytes_before = helpers.read_file(bg_path)

      local bg_th = assert(thread.create({
        ws_id = ws.id,
        title = "BgThread",
        backend_session_id = bg_sid,
        session_file = bg_path,
      }))
      local active_th = assert(ui.open_thread(nil, { create_new = true }))
      assert(ui.active_thread_id() == active_th.id)

      keys.dispatch_key("t")
      local st = assert(ui.current_thread_tree())
      local tree_win = st.frame.win
      local tree_buf = st.frame.buf
      assert(st.row_by_key["history:" .. bg_th.id .. ":e2"] == nil)

      local bg_row = assert(st.row_by_key["thread:" .. bg_th.id])
      vim.api.nvim_win_set_cursor(tree_win, { bg_row, 0 })
      vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)

      st = assert(ui.current_thread_tree())
      local hist_e2_row = assert(st.row_by_key["history:" .. bg_th.id .. ":e2"])
      assert(st.row_by_key["history:" .. bg_th.id .. ":e1"] ~= nil)
      assert(st.row_by_key["history:" .. bg_th.id .. ":e3"] ~= nil)
      local expanded_text = helpers.buf_text(tree_buf)
      assert(expanded_text:find("bg answer 1", 1, true))
      assert(expanded_text:find("[good-point]", 1, true))
      assert(helpers.read_file(bg_path) == bg_bytes_before)

      vim.api.nvim_win_set_cursor(tree_win, { hist_e2_row, 0 })
      vim.api.nvim_feedkeys("f", "x", false)

      assert(ui.view_stack_depth() == 0)
      local forked = assert(thread.get(ui.active_thread_id()))
      assert(forked.id ~= bg_th.id and forked.id ~= active_th.id)
      assert(forked.parent_id == bg_th.id and forked.origin == "fork")
      assert(forked.fork_entry_id == "e2")
      assert(
        #forked.entry_lineage == 1
          and forked.entry_lineage[1].thread_id == bg_th.id
          and forked.entry_lineage[1].entry_id == "e2"
      )
      assert(#forked.messages == 2 and forked.messages[2].text == "bg answer 1")
      assert(helpers.read_file(bg_path) == bg_bytes_before)

      keys.dispatch_key("t")
      st = assert(ui.current_thread_tree())
      local bg_leaf_row = assert(st.row_by_key["thread:" .. bg_th.id])
      vim.api.nvim_win_set_cursor(st.frame.win, { bg_leaf_row, 0 })
      vim.api.nvim_feedkeys("f", "x", false)
      local leaf_fork = assert(thread.get(ui.active_thread_id()))
      assert(leaf_fork.parent_id == bg_th.id and leaf_fork.fork_entry_id == "e4")
      assert(#leaf_fork.messages == 4 and helpers.read_file(bg_path) == bg_bytes_before)
    end)
  end
)

test("Thread buffer f keymap and ⋯ menu Fork / Thread Tree work end-to-end", function()
  with_workspace("tree-actions-menu", function()
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local src = assert(ui.open_thread())
    assert(thread.send(src.id, "menu fork test"))
    wait_idle(src, 2)
    ui.buffers.set_composer_text(src.id, "copied draft")

    local layout = assert(ui.current_thread_windows())
    vim.api.nvim_set_current_win(layout.twin)

    -- Normal `f` on pide://thread/<id> forks and opens child Thread tab with copied state.
    vim.api.nvim_feedkeys("f", "x", false)
    local child1_id = ui.active_thread_id()
    assert(child1_id ~= nil and child1_id ~= src.id)
    local child1 = assert(thread.get(child1_id))
    assert(child1.parent_id == src.id and child1.origin == "fork")
    assert(child1.fork_entry_id == src.leaf_entry_id)
    assert(ui.buffers.composer_text(child1.id) == "copied draft")
    local child1_bufs = assert(ui.buffers.get_buffers(child1.id))
    local child1_text = helpers.buf_text(child1_bufs.tbuf)
    assert(child1_text:find("menu fork test", 1, true))

    -- Left Nav immediately lists forked child Thread.
    local panel = assert(ui.open_nav())
    local nav_text = helpers.buf_text(panel.buf)
    assert(nav_text:find(child1.title, 1, true))
    ui.close_nav()

    -- Open `⋯` menu via `.` on Thread buffer -> item #2 is Fork from current node.
    layout = assert(ui.current_thread_windows())
    vim.api.nvim_set_current_win(layout.twin)
    vim.api.nvim_feedkeys(".", "x", false)
    local menu1 = assert(ui.floats.active_floats()[1])
    menu1.move(1)
    menu1.confirm()
    local child2_id = ui.active_thread_id()
    assert(child2_id ~= nil and child2_id ~= child1_id)
    local child2 = assert(thread.get(child2_id))
    assert(child2.parent_id == child1_id and child2.origin == "fork")

    -- Open `⋯` menu -> navigate to Thread Tree (item #10) and confirm.
    layout = assert(ui.current_thread_windows())
    vim.api.nvim_set_current_win(layout.twin)
    vim.api.nvim_feedkeys(".", "x", false)
    local menu2 = assert(ui.floats.active_floats()[1])
    for _ = 1, 9 do
      menu2.move(1)
    end
    menu2.confirm()
    assert(ui.view_stack_depth() == 1)
    assert(ui.current_thread_tree() ~= nil)
    assert(vim.api.nvim_buf_get_name(0):find("pide://tree/" .. child2_id, 1, true))

    -- `q` pops back to child2 dual layout.
    vim.api.nvim_feedkeys("q", "x", false)
    assert(ui.view_stack_depth() == 0)
    assert(ui.active_thread_id() == child2_id)
    assert(ui.current_thread_windows() ~= nil)
  end)
end)

test(
  "pop_view reconciles docks, keeps focus on main window, and restores single-pane Thread",
  function()
    with_workspace("view-stack-docks-thread", function(ws, repo)
      local keys = require("pide.keys")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local code_buf = vim.api.nvim_get_current_buf()
      local code_win = vim.api.nvim_get_current_win()
      local th = assert(thread.create({ ws_id = ws.id, title = "DockRoot" }))

      -- Case 1: Nav open, Shelf closed BEFORE push -> close Nav & open Shelf inside Tree -> pop!
      assert(ui.open_nav())
      vim.api.nvim_set_current_win(code_win)
      assert(ui.current_nav() ~= nil and ui.current_queue_shelf() == nil)

      keys.dispatch_key("t")
      assert(ui.view_stack_depth() == 1)
      ui.close_nav()
      assert(ui.open_queue_shelf())
      assert(ui.current_nav() == nil and ui.current_queue_shelf() ~= nil)

      assert(ui.pop_view())
      assert(ui.view_stack_depth() == 0)
      assert(ui.current_nav() ~= nil, "Nav open before push must be re-opened on pop")
      assert(ui.current_queue_shelf() == nil, "Shelf opened inside Tree must be closed on pop")
      assert(
        vim.api.nvim_get_current_win() == code_win,
        "re-opened dock must never steal focus from restored main window"
      )
      assert(vim.api.nvim_get_current_buf() == code_buf)
      ui.close_nav()

      assert(ui.open_thread(th.id))
      local layout = assert(ui.current_thread_windows())
      vim.api.nvim_win_close(layout.cwin, true)
      assert(ui.current_thread_windows() == nil)

      keys.dispatch_key("t")
      assert(ui.view_stack_depth() == 1)
      assert(ui.pop_view())
      assert(ui.view_stack_depth() == 0)
      local restored = assert(
        ui.current_thread_windows(),
        "single-pane Thread must restore full dual layout on pop_view"
      )
      assert(restored.thread_id == th.id)
      assert(vim.wo[restored.twin].winfixbuf == true)
      assert(vim.wo[restored.cwin].winfixbuf == true)
      assert(
        vim.api.nvim_get_current_win() == restored.twin
          or vim.api.nvim_get_current_win() == restored.cwin
      )
    end)
  end
)

test("multi-tabpage Thread Trees isolate buffers and discard cleans external splits", function()
  with_workspace("tree-multitab-discard", function(ws, repo, run_dir)
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    vim.fn.writefile({ "local x = 10", "return x" }, repo .. "/other.lua")
    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local app_buf = vim.api.nvim_get_current_buf()
    local th = assert(thread.create({ ws_id = ws.id, title = "SharedRoot" }))

    -- Open Thread Tree in Tabpage 1 (Default Workspace).
    local tab1 = vim.api.nvim_get_current_tabpage()
    keys.dispatch_key("t")
    local st1 = assert(ui.current_thread_tree(tab1))
    local buf1 = st1.frame.buf
    assert(vim.api.nvim_buf_is_valid(buf1))

    -- Open Tabpage 2 (same Project) and open Tree on the EXACT same Thread.
    local ws2 = assert(workspace.create_managed({
      source_root = repo,
      name = "tab2-branch",
      worktree_base = run_dir .. "/worktrees",
      silent = true,
    }))
    assert(workspace.switch(ws2.id))
    local tab2 = vim.api.nvim_get_current_tabpage()
    assert(tab2 ~= tab1)
    local st2 = assert(ui.open_thread_tree({ thread_id = th.id }))
    local buf2 = st2.frame.buf
    assert(buf2 ~= buf1)
    assert(vim.api.nvim_buf_is_valid(buf1), "Tab 2 Tree must never wipe Tab 1's Tree buffer")
    assert(vim.api.nvim_buf_is_valid(buf2))
    assert(vim.api.nvim_buf_get_name(buf1):find("pide://tree/" .. th.id, 1, true))
    assert(vim.api.nvim_buf_get_name(buf2):find("pide://tree/" .. th.id, 1, true))
    assert(vim.api.nvim_buf_get_name(buf1) ~= vim.api.nvim_buf_get_name(buf2))

    assert(ui.pop_view(tab2))
    assert(workspace.switch(ws.id))
    assert(vim.api.nvim_get_current_tabpage() == tab1)
    assert(vim.api.nvim_buf_is_valid(buf1))
    assert(ui.pop_view(tab1))
    assert(not vim.api.nvim_buf_is_valid(buf1))

    -- External split discard: Win A has app.lua, Win B has other.lua -> push Tree on Win B ->
    -- activate_tab(app.lua) focuses Win A and cleans stale Tree buffer/window options in Win B.
    vim.cmd("vsplit " .. vim.fn.fnameescape(repo .. "/other.lua"))
    local other_buf = vim.api.nvim_get_current_buf()
    local other_win = vim.api.nvim_get_current_win()
    keys.dispatch_key("t")
    local st_split = assert(ui.current_thread_tree())
    local split_tree_buf = st_split.frame.buf
    assert(vim.api.nvim_win_get_buf(other_win) == split_tree_buf)

    assert(ui.activate_tab(1))
    assert(ui.view_stack_depth() == 0)
    assert(vim.api.nvim_get_current_buf() == app_buf)
    assert(
      not vim.api.nvim_buf_is_valid(split_tree_buf),
      "stale Tree buffer must be wiped even when show_file focuses external split"
    )
    assert(vim.api.nvim_win_get_buf(other_win) == other_buf)
    assert(vim.wo[other_win].winfixbuf == false)
  end)
end)

test("Thread Tree X stops bound subagent run and notifies when no run is bound", function()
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
    assert(subagents.status(run.run_id) == "cancelled")
    assert(thread.binding_for_thread(th_bound.id) == nil)
    assert(notices[#notices]:find(run.run_id, 1, true))

    st = assert(ui.current_thread_tree())
    vim.api.nvim_win_set_cursor(st.frame.win, { st.row_by_key["thread:" .. th_plain.id], 0 })
    vim.api.nvim_feedkeys("X", "x", false)
    assert(notices[#notices]:find("No active subagent run", 1, true))
  end)
end)

local function create_history_thread(ws)
  local thread = require("pide.thread")
  local sessions_dir = ws.root .. "/.pide/sessions"
  vim.fn.mkdir(sessions_dir, "p")
  local bg_sid = "88888888-9999-aaaa-bbbb-cccccccccccc"
  local bg_path = sessions_dir .. "/2026-04-03T00-00-00Z_" .. bg_sid .. ".jsonl"
  vim.fn.writefile({
    vim.json.encode({ type = "session", version = 3, id = bg_sid, cwd = ws.root }),
    vim.json.encode({
      type = "message",
      id = "e1",
      parentId = vim.NIL,
      timestamp = "2026-04-03T00:00:01Z",
      message = {
        role = "user",
        content = { { type = "text", text = "early design prompt" } },
      },
    }),
    vim.json.encode({
      type = "message",
      id = "e2",
      parentId = "e1",
      timestamp = "2026-04-03T00:00:02Z",
      message = {
        role = "assistant",
        content = { { type = "text", text = "checkpoint design answer" } },
      },
    }),
    vim.json.encode({
      type = "message",
      id = "e3",
      parentId = "e2",
      timestamp = "2026-04-03T00:00:03Z",
      message = {
        role = "user",
        content = { { type = "text", text = "later unrelated turn" } },
      },
    }),
    vim.json.encode({
      type = "message",
      id = "e4",
      parentId = "e3",
      timestamp = "2026-04-03T00:00:04Z",
      message = {
        role = "assistant",
        content = { { type = "text", text = "later unrelated reply" } },
      },
    }),
  }, bg_path)

  return assert(thread.create({
    ws_id = ws.id,
    title = "InactiveHistory",
    backend_session_id = bg_sid,
    session_file = bg_path,
  }))
end

test("Thread Tree s routes active thread node through open_subagent_create", function()
  with_workspace("tree-subagent-active", function()
    local keys = require("pide.keys")
    local ui = require("pide.ui")

    vim.notify = function() end
    local active_th = assert(ui.open_thread(nil, { create_new = true }))
    assert(ui.active_thread_id() == active_th.id)

    local captured = {}
    local orig_open = ui.open_subagent_create
    ui.open_subagent_create = function(opts)
      table.insert(captured, vim.deepcopy(opts))
      return orig_open(opts)
    end

    local ok, err = pcall(function()
      keys.dispatch_key("t")
      local st = assert(ui.current_thread_tree())
      local active_row = assert(st.row_by_key["thread:" .. active_th.id])
      vim.api.nvim_win_set_cursor(st.frame.win, { active_row, 0 })
      vim.api.nvim_feedkeys("s", "x", false)

      local form = assert(ui.floats.active_floats()[1])
      assert(form.get_state().source_thread_id == active_th.id)
      assert(#captured == 1 and captured[1].parent_thread_id == active_th.id)
      form.close()
    end)

    ui.open_subagent_create = orig_open
    assert(ok, tostring(err))
  end)
end)

test("Thread Tree s spawns subagent from inactive unloaded thread node", function()
  with_workspace("tree-subagent-inactive", function(ws)
    local keys = require("pide.keys")
    local subagents = require("pide.subagents")
    local ui = require("pide.ui")

    vim.notify = function() end
    local inactive_th = create_history_thread(ws)
    assert(ui.open_thread(nil, { create_new = true }))

    keys.dispatch_key("t")
    local st = assert(ui.current_thread_tree())
    local inactive_row = assert(st.row_by_key["thread:" .. inactive_th.id])
    vim.api.nvim_win_set_cursor(st.frame.win, { inactive_row, 0 })
    vim.api.nvim_feedkeys("s", "x", false)

    local form = assert(ui.floats.active_floats()[1])
    assert(form.get_state().source_thread_id == inactive_th.id)
    assert(form.set_field("goal", "implement from inactive thread"))
    assert(form.set_field("workspace", { mode = "current", ws_id = ws.id }))
    local res, submit_err = form.submit()
    assert(res ~= nil and submit_err == nil, tostring(submit_err))
    assert(res.thread.parent_id == inactive_th.id)
    assert(res.thread.fork_entry_id == "e4")
    assert(
      type(res.thread.entry_lineage) == "table"
        and #res.thread.entry_lineage == 1
        and res.thread.entry_lineage[1].thread_id == inactive_th.id
        and res.thread.entry_lineage[1].entry_id == "e4"
    )
    assert(res.task_package.source_ref.branch_leaf_id == "e4")
    assert(res.task_package.source_ref.excerpt:find("later unrelated reply", 1, true) ~= nil)
    helpers.wait_for(function()
      return subagents.status(res.run.run_id) == "completed"
    end, 4000)
  end)
end)

test("Thread Tree s spawns subagent from expanded historical entry node", function()
  with_workspace("tree-subagent-history", function(ws)
    local keys = require("pide.keys")
    local subagents = require("pide.subagents")
    local ui = require("pide.ui")

    vim.notify = function() end
    local inactive_th = create_history_thread(ws)
    assert(ui.open_thread(nil, { create_new = true }))

    local captured = {}
    local orig_open = ui.open_subagent_create
    ui.open_subagent_create = function(opts)
      table.insert(captured, vim.deepcopy(opts))
      return orig_open(opts)
    end

    local ok, err = pcall(function()
      keys.dispatch_key("t")
      local st = assert(ui.current_thread_tree())
      local inactive_row = assert(st.row_by_key["thread:" .. inactive_th.id])
      vim.api.nvim_win_set_cursor(st.frame.win, { inactive_row, 0 })
      vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)

      st = assert(ui.current_thread_tree())
      local hist_row = assert(st.row_by_key["history:" .. inactive_th.id .. ":e2"])
      vim.api.nvim_win_set_cursor(st.frame.win, { hist_row, 0 })
      vim.api.nvim_feedkeys("s", "x", false)

      local form = assert(ui.floats.active_floats()[1])
      local hstate = form.get_state()
      assert(hstate.source_thread_id == inactive_th.id and hstate.source_entry_id == "e2")
      assert(form.set_field("goal", "derive from historical checkpoint"))
      assert(form.set_field("workspace", { mode = "current", ws_id = ws.id }))
      local res, submit_err = form.submit()
      assert(res ~= nil and submit_err == nil, tostring(submit_err))
      assert(res.thread.origin == "subagent")
      assert(res.thread.parent_id == inactive_th.id)
      assert(res.thread.fork_entry_id == "e2")
      assert(vim.deep_equal(res.thread.entry_lineage, {
        { thread_id = inactive_th.id, entry_id = "e2" },
      }))
      local src_ref = res.task_package.source_ref
      assert(src_ref ~= nil and src_ref.thread_id == inactive_th.id and src_ref.entry_id == "e2")
      assert(src_ref.excerpt:find("checkpoint design answer", 1, true) ~= nil)
      assert(src_ref.excerpt:find("later unrelated", 1, true) == nil)
      local saw_branch_att = false
      for _, att in ipairs(res.task_package.attachments or {}) do
        if att.kind == "thread_branch" and att.id == inactive_th.id .. "@e2" then
          saw_branch_att = true
          break
        end
      end
      assert(saw_branch_att, "history node subagent must include thread_branch attachment")
      assert(
        #captured == 1
          and captured[1].source_workspace_id == ws.id
          and captured[1].source_entry_id == "e2"
      )
      helpers.wait_for(function()
        return subagents.status(res.run.run_id) == "completed"
      end, 4000)
    end)

    ui.open_subagent_create = orig_open
    assert(ok, tostring(err))
  end)
end)

test("Thread Tree s warns and returns on history node without entry_id", function()
  with_workspace("tree-subagent-history-no-eid", function(ws)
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
    local hist_row = assert(st.row_by_key["history:" .. th.id .. ":1"])
    vim.api.nvim_win_set_cursor(st.frame.win, { hist_row, 0 })
    vim.api.nvim_feedkeys("s", "x", false)

    assert(#ui.floats.active_floats() == 0)
    assert(#notices >= 1 and notices[#notices].level == vim.log.levels.WARN)
    assert(notices[#notices].msg:find("entry_id", 1, true) ~= nil)
  end)
end)

local function write_session_jsonl(path, header, entries)
  local lines = { vim.json.encode(header) }
  for _, entry in ipairs(entries) do
    table.insert(lines, vim.json.encode(entry))
  end
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  assert(vim.fn.writefile(lines, path) == 0)
  return path
end

test(
  "thread read-only lineage resolves label chains and label undo without mutating source",
  function()
    with_workspace("lineage-label-undo", function(ws)
      local thread = require("pide.thread")

      local sid = "label-undo-session"
      local session_path = write_session_jsonl(
        ws.root .. "/.pide/sessions/2026-04-17_" .. sid .. ".jsonl",
        { type = "session", version = 3, id = sid, cwd = ws.root },
        {
          {
            type = "message",
            id = "e1",
            parentId = vim.NIL,
            timestamp = "2026-04-17T00:00:01Z",
            message = { role = "user", content = { { type = "text", text = "q1" } } },
          },
          {
            type = "label",
            id = "l1",
            parentId = "e1",
            timestamp = "2026-04-17T00:00:02Z",
            targetId = "e1",
            label = "draft-tag",
          },
          {
            type = "message",
            id = "e2",
            parentId = "l1",
            timestamp = "2026-04-17T00:00:03Z",
            message = { role = "assistant", content = { { type = "text", text = "a1" } } },
          },
          {
            type = "label",
            id = "l2",
            parentId = "e2",
            timestamp = "2026-04-17T00:00:04Z",
            targetId = "e1",
            label = "final-tag",
          },
          {
            type = "label",
            id = "l3",
            parentId = "l2",
            timestamp = "2026-04-17T00:00:05Z",
            targetId = "e2",
            label = "temp-nil",
          },
          {
            type = "label",
            id = "l4",
            parentId = "l3",
            timestamp = "2026-04-17T00:00:06Z",
            targetId = "e2",
            label = vim.NIL,
          },
          {
            type = "message",
            id = "e3",
            parentId = "l4",
            timestamp = "2026-04-17T00:00:07Z",
            message = { role = "user", content = { { type = "text", text = "q2" } } },
          },
          {
            type = "label",
            id = "l5",
            parentId = "e3",
            timestamp = "2026-04-17T00:00:08Z",
            targetId = "e3",
            label = "temp-empty",
          },
          {
            type = "label",
            id = "l6",
            parentId = "l5",
            timestamp = "2026-04-17T00:00:09Z",
            targetId = "e3",
            label = "",
          },
          {
            type = "message",
            id = "e4",
            parentId = "l6",
            timestamp = "2026-04-17T00:00:10Z",
            message = { role = "assistant", content = { { type = "text", text = "a2" } } },
          },
        }
      )
      local bytes_before = helpers.read_file(session_path)

      local parsed = assert(thread.parse_session_lineage(session_path))
      local traced = assert(thread.trace_session_path(parsed))
      assert(vim.deep_equal(traced.entry_ids, { "e1", "e2", "e3", "e4" }))
      assert(traced.entries[1].parentId == nil and traced.entries[2].parentId == "e1")
      assert(traced.entries[3].parentId == "e2" and traced.entries[4].parentId == "e3")
      assert(vim.deep_equal(traced.labels, { e1 = "final-tag" }))

      local th = assert(thread.create({
        ws_id = ws.id,
        title = "LabelUndo",
        session_file = session_path,
      }))
      local hist = assert(thread.get_history_entries(th.id))
      assert(#hist == 4 and hist[1].label == "final-tag")
      assert(hist[2].label == nil and hist[3].label == nil and hist[4].label == nil)
      assert(helpers.read_file(session_path) == bytes_before)
    end)
  end
)

test("thread lineage and fork report explicit error on missing parent", function()
  with_workspace("lineage-missing-parent", function(ws)
    local thread = require("pide.thread")

    local missing_path = write_session_jsonl(
      ws.root .. "/.pide/sessions/missing_parent.jsonl",
      { type = "session", version = 3, id = "sess-missing", cwd = ws.root },
      {
        {
          type = "message",
          id = "e1",
          parentId = "ghost-parent",
          message = { role = "user", content = { { type = "text", text = "orphan" } } },
        },
        {
          type = "message",
          id = "e2",
          parentId = "e1",
          message = { role = "assistant", content = { { type = "text", text = "child" } } },
        },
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
    assert(m_trace == nil and m_fork == nil)
    assert(m_trace_err == "broken parentId chain: missing entry ghost-parent")
    assert(m_fork_err == m_trace_err)
    assert(helpers.read_file(missing_path) == missing_bytes)
  end)
end)

test("thread lineage and fork report explicit error on parent cycle", function()
  with_workspace("lineage-parent-cycle", function(ws)
    local thread = require("pide.thread")

    local cycle_path = write_session_jsonl(
      ws.root .. "/.pide/sessions/cycle_parent.jsonl",
      { type = "session", version = 3, id = "sess-cycle", cwd = ws.root },
      {
        {
          type = "message",
          id = "c1",
          parentId = "l1",
          message = { role = "user", content = { { type = "text", text = "loop 1" } } },
        },
        {
          type = "label",
          id = "l1",
          parentId = "c2",
          targetId = "c1",
          label = "loop-lbl",
        },
        {
          type = "message",
          id = "c2",
          parentId = "c1",
          message = { role = "assistant", content = { { type = "text", text = "loop 2" } } },
        },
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
    assert(c_trace == nil and c_fork == nil)
    assert(c_trace_err == "cycle detected in session entry chain")
    assert(c_fork_err == c_trace_err)
    assert(helpers.read_file(cycle_path) == cycle_bytes)
  end)
end)

test(
  "thread resolves cross-directory session files by explicit path and same-project header id",
  function()
    with_workspace("lineage-cross-dir", function(ws_a, repo_a, run_dir)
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
      local ws_other = assert(workspace.open_default(repo_other, { silent = true }))

      local ext_path = write_session_jsonl(
        run_dir .. "/external-sessions/outside.jsonl",
        { type = "session", version = 3, id = "ext-sid", cwd = run_dir .. "/external-sessions" },
        {
          {
            type = "message",
            id = "x1",
            parentId = vim.NIL,
            message = { role = "user", content = { { type = "text", text = "external root" } } },
          },
        }
      )
      local ext_bytes = helpers.read_file(ext_path)

      local sibling_sid = "hdr-matched-sibling-sid"
      local sibling_path = write_session_jsonl(
        ws_b.root .. "/.pide/sessions/opaque_name.jsonl",
        { type = "session", version = 3, id = sibling_sid, cwd = ws_b.root },
        {
          {
            type = "message",
            id = "s1",
            parentId = vim.NIL,
            message = { role = "user", content = { { type = "text", text = "sibling q" } } },
          },
          {
            type = "message",
            id = "s2",
            parentId = "s1",
            message = { role = "assistant", content = { { type = "text", text = "sibling a" } } },
          },
        }
      )
      local sibling_bytes = helpers.read_file(sibling_path)

      local other_sid = "other-project-only-sid"
      write_session_jsonl(
        ws_other.root .. "/.pide/sessions/other.jsonl",
        { type = "session", version = 3, id = other_sid, cwd = ws_other.root },
        {
          {
            type = "message",
            id = "o1",
            parentId = vim.NIL,
            message = { role = "user", content = { { type = "text", text = "other" } } },
          },
        }
      )

      local th_ext = assert(thread.create({
        ws_id = ws_a.id,
        title = "ExternalSession",
        session_file = ext_path,
      }))
      assert(thread.resolve_session_file(th_ext.id) == ext_path)
      local ext_hist = assert(thread.get_history_entries(th_ext.id))
      assert(#ext_hist == 1 and ext_hist[1].entry_id == "x1")

      local th_sib = assert(thread.create({
        ws_id = ws_a.id,
        title = "SiblingById",
        backend_session_id = sibling_sid,
      }))
      assert(thread.resolve_session_file(th_sib.id) == sibling_path)
      local sib_hist = assert(thread.get_history_entries(th_sib.id))
      assert(#sib_hist == 2 and sib_hist[2].entry_id == "s2")
      local sib_fork = assert(thread.fork(th_sib.id, { entry_id = "s1" }))
      assert(sib_fork.fork_entry_id == "s1" and #sib_fork.messages == 1)

      local th_other = assert(thread.create({
        ws_id = ws_a.id,
        title = "OtherProjectId",
        backend_session_id = other_sid,
      }))
      assert(thread.resolve_session_file(th_other.id) == nil)

      assert(helpers.read_file(ext_path) == ext_bytes)
      assert(helpers.read_file(sibling_path) == sibling_bytes)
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

print(string.format("thread tree & fork tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
