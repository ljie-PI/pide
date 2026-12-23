local fork = require("pide.thread.fork")
local lineage = require("pide.thread.lineage")
local workspace = require("pide.workspace")

local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local suite = helpers.new_suite("thread_tree_unit")

local function with_jsonl(header, entries, fn)
  local path = vim.fn.tempname() .. ".jsonl"
  local lines = {}
  if header then
    table.insert(lines, type(header) == "string" and header or vim.json.encode(header))
  end
  for _, entry in ipairs(entries or {}) do
    table.insert(lines, type(entry) == "string" and entry or vim.json.encode(entry))
  end
  local ok, err = pcall(function()
    assert(vim.fn.writefile(lines, path) == 0, "failed to write temp jsonl")
    fn(path)
  end)
  helpers.finalize(ok, err, {
    {
      label = "remove temp jsonl",
      fn = function()
        helpers.rm_rf(path)
      end,
    },
  })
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

local function complex_session_entries()
  return {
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
end

local function execute_pure_fork(source_path, entry_id)
  local orig_resolve = workspace.resolve
  local written = nil
  local child_out, fork_err
  local fake_ws = {
    id = "ws-unit",
    project_id = "proj-unit",
    root = "/mock/ws",
    store = {
      write_text = function(_, rel, content)
        written = { rel = rel, content = content }
        return true, nil
      end,
    },
  }
  local ok, err = pcall(function()
    workspace.resolve = function()
      return fake_ws, nil
    end
    local source = {
      id = "th-src",
      ws_id = "ws-unit",
      project_id = "proj-unit",
      title = "Src",
      status = "idle",
      session_file = source_path,
      messages = {},
    }
    child_out, fork_err = fork.execute(source, { entry_id = entry_id }, {
      register_thread = function(_, spec, cb)
        local th = vim.deepcopy(spec)
        th.id = th.id or "th-child"
        th.messages = th.messages or {}
        if cb then
          cb(th, { seen_entries = {} })
        end
        return th, nil
      end,
    })
  end)
  helpers.finalize(ok, err, {
    {
      label = "restore workspace.resolve",
      fn = function()
        workspace.resolve = orig_resolve
      end,
    },
  })
  local decoded = {}
  if written and written.content then
    for _, line in ipairs(vim.split(vim.trim(written.content), "\n", { plain = true })) do
      table.insert(decoded, vim.json.decode(line))
    end
  end
  return child_out, fork_err, decoded
end

suite.test("lineage.parse_session reads header, skips noise, and rejects missing files", function()
  local hdr = {
    type = "session",
    version = 3,
    id = "sid-1",
    cwd = "/mock/ws",
    parentSession = "/mock/parent.jsonl",
  }
  with_jsonl(hdr, {
    "",
    "not-json",
    msg_entry("e1", nil, "user", "hello"),
    label_entry("l1", "e1", "e1", "tag-1"),
  }, function(path)
    local parsed = assert(lineage.parse_session(path))
    helpers.assert_eq(parsed.session_id, "sid-1")
    helpers.assert_eq(parsed.version, 3)
    helpers.assert_eq(parsed.cwd, "/mock/ws")
    helpers.assert_eq(parsed.parent_session, "/mock/parent.jsonl")
    helpers.assert_eq(#parsed.entries, 2)
    helpers.assert_eq(#parsed.non_label_entries, 1)
    helpers.assert_eq(parsed.latest_leaf_id, "e1")
  end)

  local bad, err = lineage.parse_session("/nonexistent/pide-unit-missing.jsonl")
  helpers.assert_eq(bad, nil)
  helpers.assert_contains(err, "not readable")
end)

suite.test("lineage.resolve_non_label_ancestor skips labels and falls back to leaf", function()
  with_jsonl({ type = "session", id = "sid-anc" }, {
    msg_entry("e1", nil, "user", "q1"),
    label_entry("l1", "e1", "e1", "tag-a"),
    label_entry("l2", "l1", "e1", "tag-b"),
  }, function(path)
    local parsed = assert(lineage.parse_session(path))
    helpers.assert_eq(lineage.resolve_non_label_ancestor(parsed, "l2"), "e1")
    helpers.assert_eq(lineage.resolve_non_label_ancestor(parsed, "e1"), "e1")
    helpers.assert_eq(lineage.resolve_non_label_leaf(parsed, "l2"), "e1")
    helpers.assert_eq(lineage.resolve_non_label_leaf(parsed, nil), "e1")
  end)
end)

suite.test("lineage.trace_path resolves latest labels and clears nil or empty undo", function()
  with_jsonl({ type = "session", id = "sid-lbl" }, {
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
  }, function(path)
    local traced = assert(lineage.trace_path(path))
    helpers.assert_eq(traced.entry_ids, { "e1", "e2", "e3", "e4" })
    helpers.assert_eq(traced.entries[1].parentId, nil)
    helpers.assert_eq(traced.entries[2].parentId, "e1")
    helpers.assert_eq(traced.entries[3].parentId, "e2")
    helpers.assert_eq(traced.entries[4].parentId, "e3")
    helpers.assert_eq(traced.labels, { e1 = "final-tag" })
  end)
end)

suite.test("lineage.trace_path reports missing parent and parent cycles explicitly", function()
  with_jsonl({ type = "session", id = "sid-miss" }, {
    msg_entry("e1", "ghost", "user", "orphan"),
    msg_entry("e2", "e1", "assistant", "child"),
  }, function(path)
    local res, err = lineage.trace_path(path, { cutoff_entry_id = "e2" })
    helpers.assert_eq(res, nil)
    helpers.assert_eq(err, "broken parentId chain: missing entry ghost")
  end)

  with_jsonl({ type = "session", id = "sid-cyc" }, {
    msg_entry("c1", "l1", "user", "loop 1"),
    label_entry("l1", "c2", "c1", "loop-lbl"),
    msg_entry("c2", "c1", "assistant", "loop 2"),
  }, function(path)
    local res, err = lineage.trace_path(path, { cutoff_entry_id = "c2" })
    helpers.assert_eq(res, nil)
    helpers.assert_eq(err, "cycle detected in session entry chain")
  end)
end)

suite.test("lineage lists multi-branch leaves and validates branch cutoff tracing", function()
  with_jsonl({ type = "session", id = "sid-br" }, {
    msg_entry("e1", nil, "user", "root"),
    msg_entry("e2", "e1", "assistant", "branch-a"),
    msg_entry("e3", "e1", "assistant", "branch-b"),
    msg_entry("e4", "e3", "user", "branch-b-2"),
    label_entry("l1", "e4", "e4", "tip-b"),
  }, function(path)
    local leaves = assert(lineage.list_branch_leaves(path))
    helpers.assert_eq(#leaves, 2)
    helpers.assert_eq(leaves[1].entry_id, "e2")
    helpers.assert_eq(leaves[2].entry_id, "e4")
    helpers.assert_eq(leaves[2].label, "tip-b")
    helpers.assert_eq(leaves[2].depth, 3)

    local cut = assert(lineage.trace_path(path, {
      branch_leaf_entry_id = "l1",
      cutoff_entry_id = "e3",
    }))
    helpers.assert_eq(cut.entry_ids, { "e1", "e3" })
    helpers.assert_eq(cut.truncated, true)

    local off_branch, off_err = lineage.trace_path(path, {
      branch_leaf_entry_id = "e2",
      cutoff_entry_id = "e3",
    })
    helpers.assert_eq(off_branch, nil)
    helpers.assert_contains(off_err, "not on branch")

    local lbl_cut, lbl_err = lineage.trace_path(path, { cutoff_entry_id = "l1" })
    helpers.assert_eq(lbl_cut, nil)
    helpers.assert_contains(lbl_err, "label entry")
  end)
end)

suite.test("lineage.resolve_session_file honors explicit path and allow_unreadable", function()
  with_jsonl({ type = "session", id = "sid-res" }, {}, function(path)
    helpers.assert_eq(lineage.resolve_session_file({}, { session_file = path }), path)
    helpers.assert_eq(lineage.resolve_session_file({ session_file = path }), path)
  end)

  local missing = "/nonexistent/pide-unit-session.jsonl"
  helpers.assert_eq(lineage.resolve_session_file({ session_file = missing }), nil)
  helpers.assert_eq(
    lineage.resolve_session_file({ session_file = missing }, { allow_unreadable = true }),
    missing
  )
end)

suite.test("fork.resolve_fork_entry_id and build_entry_lineage preserve source state", function()
  local src = {
    id = "th-a",
    entry_lineage = { { thread_id = "th-root", entry_id = "e0" } },
    messages = {
      { role = "user", text = "q1", entry_id = "e1" },
      { role = "assistant", text = "a1" },
    },
  }
  helpers.assert_eq(fork.resolve_fork_entry_id(src), "e1")
  src.leaf_entry_id = "e2"
  helpers.assert_eq(fork.resolve_fork_entry_id(src), "e2")

  local next_lineage = fork.build_entry_lineage(src, "e2")
  helpers.assert_eq(next_lineage, {
    { thread_id = "th-root", entry_id = "e0" },
    { thread_id = "th-a", entry_id = "e2" },
  })
  next_lineage[1].entry_id = "mutated"
  helpers.assert_eq(src.entry_lineage[1].entry_id, "e0")
end)

suite.test("fork.get_history_entries and list_branches work offline on JSONL and memory", function()
  with_jsonl({ type = "session", id = "sid-hist" }, {
    msg_entry("e1", nil, "user", "q1"),
    msg_entry("e2", "e1", "assistant", "a1"),
    label_entry("l1", "e2", "e2", "saved"),
    msg_entry("e3", "l1", "user", "q2"),
  }, function(path)
    local src = { session_file = path, leaf_entry_id = "e3" }
    local cut = fork.get_history_entries(src, { entry_id = "e2" })
    helpers.assert_eq(#cut, 2)
    helpers.assert_eq(cut[2].label, "saved")

    local branches = fork.list_branches(src)
    helpers.assert_eq(#branches, 1)
    helpers.assert_eq(branches[1].entry_id, "e3")
    helpers.assert_eq(branches[1].is_active, true)
  end)

  local mem_src = {
    messages = {
      { role = "user", text = "m1", entry_id = "m1" },
      { role = "assistant", text = "m2", entry_id = "m2" },
    },
  }
  local mem_cut = fork.get_history_entries(mem_src, { entry_id = "m1" })
  helpers.assert_eq(#mem_cut, 1)
  helpers.assert_eq(mem_cut[1].text, "m1")
  helpers.assert_eq(fork.list_branches(mem_src)[1].depth, 2)
end)

suite.test("fork.execute offline truncation forbids forking from a label entry", function()
  with_jsonl(
    { type = "session", version = 3, id = "sid-trunc", cwd = "/mock/ws" },
    complex_session_entries(),
    function(path)
      local child, err, decoded = execute_pure_fork(path, "l1")
      helpers.assert_eq(child, nil)
      helpers.assert_contains(err, "cannot fork from label entry: l1")
      helpers.assert_eq(#decoded, 0)
    end
  )
end)

suite.test("fork.execute offline truncation filters chain labels and rewrites parentId", function()
  with_jsonl(
    { type = "session", version = 3, id = "sid-trunc", cwd = "/mock/ws" },
    complex_session_entries(),
    function(path)
      local child, err, decoded = execute_pure_fork(path, "e4")
      helpers.assert_eq(err, nil)
      helpers.assert_eq(child.fork_entry_id, "e4")
      helpers.assert_eq(decoded[1].version, 3)
      helpers.assert_eq(decoded[1].parentSession, path)
      helpers.assert_eq(decoded[2].id, "e1")
      helpers.assert_eq(decoded[2].parentId, vim.NIL)
      helpers.assert_eq(decoded[3].id, "e2")
      helpers.assert_eq(decoded[3].parentId, "e1")
      helpers.assert_eq(decoded[4].id, "e3")
      helpers.assert_eq(decoded[4].parentId, "e2")
      helpers.assert_eq(decoded[6].id, "e4")
      helpers.assert_eq(decoded[6].parentId, "c1")
    end
  )
end)

suite.test("fork.execute offline truncation remaps compaction firstKeptEntryId", function()
  with_jsonl(
    { type = "session", version = 3, id = "sid-trunc", cwd = "/mock/ws" },
    complex_session_entries(),
    function(path)
      local _, err, decoded = execute_pure_fork(path, "e4")
      helpers.assert_eq(err, nil)
      helpers.assert_eq(decoded[5].type, "compaction")
      helpers.assert_eq(decoded[5].id, "c1")
      helpers.assert_eq(decoded[5].parentId, "e3")
      helpers.assert_eq(decoded[5].firstKeptEntryId, "e3")
    end
  )
end)

suite.test("fork.execute offline truncation appends only latest non-empty kept labels", function()
  with_jsonl(
    { type = "session", version = 3, id = "sid-trunc", cwd = "/mock/ws" },
    complex_session_entries(),
    function(path)
      local _, err, decoded = execute_pure_fork(path, "e4")
      helpers.assert_eq(err, nil)
      helpers.assert_eq(#decoded, 8)
      helpers.assert_eq(decoded[7].type, "label")
      helpers.assert_eq(decoded[7].targetId, "e1")
      helpers.assert_eq(decoded[7].label, "latest-tag")
      helpers.assert_eq(decoded[7].parentId, "e4")
      helpers.assert_eq(decoded[8].type, "label")
      helpers.assert_eq(decoded[8].targetId, "e4")
      helpers.assert_eq(decoded[8].label, "checkpoint")
      helpers.assert_eq(decoded[8].parentId, decoded[7].id)
    end
  )
end)

suite.run()
