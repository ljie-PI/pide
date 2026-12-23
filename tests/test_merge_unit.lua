local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local comments = require("pide.comments")
local config = require("pide.config")
local merge_core = require("pide.merge.core")
local merge_format = require("pide.merge.format")
local merge_handoff = require("pide.merge.handoff")
local merge_lineage = require("pide.merge.lineage")
local merge_sources = require("pide.merge.sources")
local thread = require("pide.thread")
local wizard_compare = require("pide.merge.wizard_compare")
local wizard_format = require("pide.merge.wizard_format")
local wizard_sources = require("pide.merge.wizard_sources")
local workspace = require("pide.workspace")

local suite = helpers.new_suite("merge_unit")

local function msg_entry(id, parent_id, role, text)
  return {
    type = "message",
    id = id,
    parentId = parent_id == nil and vim.NIL or parent_id,
    timestamp = "2026-04-16T00:00:00Z",
    message = { role = role, content = { { type = "text", text = text } } },
  }
end

local function label_entry(id, parent_id, target_id, label)
  return {
    type = "label",
    id = id,
    parentId = parent_id == nil and vim.NIL or parent_id,
    timestamp = "2026-04-16T00:00:00Z",
    targetId = target_id,
    label = label,
  }
end

local function entry_ids_of(entries)
  local ids = {}
  for _, e in ipairs(entries or {}) do
    table.insert(ids, e.id)
  end
  return ids
end

local function stub(tbl, key, value)
  return { tbl = tbl, key = key, value = value }
end

local function with_stubs(patches, fn)
  local restores = {}
  local ok, err = pcall(function()
    for _, patch in ipairs(patches) do
      local tbl, key = patch.tbl, patch.key
      local orig = tbl[key]
      table.insert(restores, 1, {
        label = "restore " .. tostring(key),
        fn = function()
          tbl[key] = orig
        end,
      })
      tbl[key] = patch.value
    end
    fn()
  end)
  helpers.finalize(ok, err, restores)
end

local function with_temp_jsonl(header, entries, fn)
  local dir = nil
  local ok, err = pcall(function()
    dir = helpers.make_external_temp_dir("merge-unit-jsonl")
    local path = dir .. "/session.jsonl"
    local lines = { vim.json.encode(header) }
    for _, entry in ipairs(entries) do
      table.insert(lines, vim.json.encode(entry))
    end
    assert(vim.fn.writefile(lines, path) == 0, "failed to write temp session jsonl")
    fn(path, dir)
  end)
  helpers.finalize(ok, err, {
    {
      label = "remove temp jsonl dir",
      fn = function()
        helpers.rm_rf(dir)
      end,
    },
  })
end

local function make_multi_branch_entries(uuid_leaf)
  return {
    msg_entry("a1b2c3d4", nil, "user", "root prompt"),
    label_entry("11111111", "a1b2c3d4", "a1b2c3d4", "root-checkpoint"),
    msg_entry("e5f60718", "11111111", "assistant", "shared reply"),
    msg_entry(uuid_leaf, "e5f60718", "user", "branch A"),
    msg_entry("b2c3d4e5", "e5f60718", "user", "branch B step 1"),
    msg_entry("c3d4e5f6", "b2c3d4e5", "assistant", "branch B step 2"),
    label_entry("22222222", "c3d4e5f6", "c3d4e5f6", "branch-b-tip"),
  }
end

local function make_pair_src(key, root_id, leaf_id, leaf_text)
  return {
    key = key,
    path = {
      msg_entry(root_id, nil, "user", "1"),
      msg_entry(leaf_id, root_id, "user", leaf_text),
    },
  }
end

local function make_workspace_stubs(ws_map, th_map)
  return {
    stub(workspace, "get", function(id)
      return ws_map[id]
    end),
    stub(workspace, "list", function()
      local out = {}
      for _, ws in pairs(ws_map) do
        table.insert(out, ws)
      end
      table.sort(out, function(a, b)
        return a.id < b.id
      end)
      return out
    end),
    stub(workspace, "resolve", function(id, opts)
      opts = opts or {}
      local ws = ws_map[id]
      if not ws then
        return nil, "workspace not found: " .. tostring(id)
      end
      if ws.archived and not opts.allow_archived then
        return nil, "workspace is archived: " .. tostring(id)
      end
      if opts.writable and ws.read_only then
        return nil, "read_only"
      end
      return ws, nil
    end),
    stub(thread, "get", function(id)
      return th_map[id]
    end),
  }
end

local function make_comment_rec(id, line, opts)
  opts = opts or {}
  return {
    id = id,
    file = "app.lua",
    range = { start_line = line, end_line = line },
    target_thread_id = opts.target_thread_id,
    persisted = opts.persisted or "sent",
    confirmation = opts.confirmation,
    messages = { { text = opts.text or id } },
  }
end

local function make_conflict_bundle()
  return {
    strategy = "common_prefix",
    lineage_groups = {
      {
        id = "lineage-1",
        role = "primary",
        strategy = "common_prefix",
        common_prefix_length = 2,
        common_prefix_start = "e1",
        common_prefix_end = "e2",
        source_keys = { "k1", "k2" },
        session_files = { ".pide/sessions/a.jsonl" },
      },
    },
    sources = {
      {
        id = "t1",
        label = "CacheA",
        workspace_name = "main",
        branch = "main",
        strategy_label = "common_prefix (primary lineage)",
        key_messages = { { role = "assistant", text = "Use Redis in cache.lua:14" } },
        evidence_paths = { "cache.lua:14" },
        attachments = { { kind = "decision", note = "Keep TTL explicit" } },
      },
      {
        id = "t2",
        label = "CacheB",
        workspace_name = "main",
        branch = "main",
        strategy_label = "common_prefix (primary lineage)",
        key_messages = { { role = "assistant", text = "Avoid Redis in cache.lua:14" } },
        evidence_paths = { "cache.lua:14" },
        attachments = {},
      },
    },
    source_refs = {},
    unresolved_comments = {},
    conflicts = {
      {
        id = "conflict-1",
        topic = "cache.lua",
        status_label = merge_format.PENDING_DECISION_LABEL,
        source_a = { label = "CacheA", conclusion = "Use Redis in cache.lua:14" },
        source_b = { label = "CacheB", conclusion = "Avoid Redis in cache.lua:14" },
        evidence_paths = { "cache.lua:14" },
      },
    },
  }
end

local function make_shared_decision_analysis()
  local shared_dec = { kind = "decision", note = "Keep offline JSONL truncation" }
  return {
    strategy = "common_prefix",
    groups = {
      {
        id = "lineage-1",
        role = "primary",
        strategy = "common_prefix",
        source_keys = { "k1", "k2" },
        suffixes = {
          k1 = { msg_entry("b1", "r2", "assistant", "Use Redis cache in cache.lua:18") },
          k2 = {
            msg_entry("b2", "r2", "assistant", "Avoid Redis; use LRU cache in cache.lua:18"),
          },
        },
      },
    },
    sources = {
      {
        key = "k1",
        thread_id = "th-1",
        materialized = true,
        branch_leaf_entry_id = "b1",
        effective_entry_id = "b1",
        ref = { branch_leaf_entry_id = "b1", attachments = { shared_dec } },
      },
      {
        key = "k2",
        thread_id = "th-1",
        materialized = true,
        branch_leaf_entry_id = "b2",
        effective_entry_id = "b2",
        ref = { branch_leaf_entry_id = "b2", attachments = { shared_dec } },
      },
    },
    validation = {
      sources = {
        { id = "th-1", ws_id = "ws-1", title = "CacheBranches", leaf_entry_id = "b1" },
        { id = "th-1", ws_id = "ws-1", title = "CacheBranches", leaf_entry_id = "b1" },
      },
    },
  }
end

local function make_handoff_context_pkg()
  return {
    summary = "Ship isolated fix",
    source = {
      source_title = "MergedPlan",
      source_thread_id = "t-src",
      source_origin = "merge",
      source_workspace_name = "main",
      source_workspace_id = "ws-1",
      source_branch = "main",
      source_session_file = ".pide/sessions/s.jsonl",
      parent_ids = { "t-p1", "t-p2" },
      source_refs = {
        { thread_id = "t-src", title = "MergedPlan", workspace_name = "main", branch = "main" },
        { thread_id = "t-p1", title = "ParentOne", workspace_name = "main", branch = "feat/a" },
      },
    },
    plan = {
      revision = 2,
      goal = "Deliver fix",
      plan_doc_path = ".pide/plans/t-src.md",
      text = "- [ ] Step 1",
    },
    comments = {
      { id = "C-1", location = "app.lua:1-2", confirmation = "open", summary = "Check nil" },
    },
    unresolved_conflicts = {
      { summary = "Cache choice", source_a = "Redis", source_b = "LRU", evidence = "cache.lua:9" },
    },
    assumptions = { "Keep backwards compatibility" },
    acceptance_criteria = { "All unit tests pass" },
  }
end

local function make_handoff_markdown_thread()
  return {
    id = "t-1",
    ws_id = "ws-1",
    title = "DesignThread",
    origin = "merge",
    parent_ids = { "p1", "p2" },
    included_summary = table.concat({
      "## Conflicts",
      "- Cache policy",
      "  - Source A: Redis",
      "  - Source B: LRU",
      "## Assumptions",
      "- Read-only source repos",
      "## Acceptance Criteria",
      "- Unit tests stay green",
    }, "\n"),
    messages = {
      { role = "assistant", text = "Assumption: Schema stays v1\nDone when: Docs updated" },
    },
  }
end

local function const_fn(val)
  return function()
    return val
  end
end

local function make_branch_wizard_parsed()
  return {
    by_id = {
      r1 = msg_entry("r1", nil, "user", "root"),
      b1 = msg_entry("b1", "r1", "assistant", "branch one"),
      b2 = msg_entry("b2", "r1", "assistant", "branch two"),
    },
    latest_leaf_id = "b1",
    leaves = {
      { entry_id = "b1", depth = 2, role = "assistant" },
      { entry_id = "b2", depth = 2, role = "assistant" },
    },
  }
end

suite.test(
  "lineage.parse_session and list_branch_leaves parse headers, leaves, and labels",
  function()
    local uuid_leaf = "550e8400-e29b-41d4-a716-446655440000"
    local parent_path = "sessions/parent.jsonl"
    with_temp_jsonl(
      {
        type = "session",
        version = 3,
        id = "sess-multi",
        timestamp = "2026-04-16T00:00:00Z",
        parentSession = parent_path,
      },
      make_multi_branch_entries(uuid_leaf),
      function(path)
        local parsed = assert(merge_lineage.parse_session(path))
        helpers.assert_eq(parsed.version, 3)
        helpers.assert_eq(parsed.session_id, "sess-multi")
        helpers.assert_eq(parsed.parent_session, parent_path)
        helpers.assert_eq(parsed.latest_leaf_id, "c3d4e5f6")

        local leaves = assert(merge_lineage.list_branch_leaves(parsed))
        helpers.assert_eq(#leaves, 2)
        helpers.assert_eq(leaves[1].entry_id, uuid_leaf)
        helpers.assert_eq(leaves[1].depth, 3)
        helpers.assert_eq(leaves[2].entry_id, "c3d4e5f6")
        helpers.assert_eq(leaves[2].depth, 4)
        helpers.assert_eq(leaves[2].label, "branch-b-tip")
      end
    )
  end
)

suite.test(
  "lineage.trace_path strips labels, resolves trailing labels, and truncates at cutoff",
  function()
    local uuid_leaf = "550e8400-e29b-41d4-a716-446655440000"
    with_temp_jsonl(
      {
        type = "session",
        version = 3,
        id = "sess-trace",
      },
      make_multi_branch_entries(uuid_leaf),
      function(path)
        local parsed = assert(merge_lineage.parse_session(path))
        local default_path = assert(merge_lineage.trace_path(parsed))
        helpers.assert_eq(
          default_path.entry_ids,
          { "a1b2c3d4", "e5f60718", "b2c3d4e5", "c3d4e5f6" }
        )
        helpers.assert_eq(default_path.entries[1].parentId, nil)
        helpers.assert_eq(default_path.entries[2].parentId, "a1b2c3d4")
        helpers.assert_eq(default_path.labels["a1b2c3d4"], "root-checkpoint")

        local trailing =
          assert(merge_lineage.trace_path(parsed, { branch_leaf_entry_id = "22222222" }))
        helpers.assert_eq(trailing.effective_entry_id, "c3d4e5f6")

        local cut = assert(merge_lineage.trace_path(parsed, {
          branch_leaf_entry_id = "c3d4e5f6",
          cutoff_entry_id = "e5f60718",
        }))
        helpers.assert_eq(cut.entry_ids, { "a1b2c3d4", "e5f60718" })
        helpers.assert_eq(cut.truncated, true)
        helpers.assert_eq(cut.effective_entry_id, "e5f60718")
      end
    )
  end
)

suite.test(
  "lineage.trace_path rejects invalid cutoffs, label cutoffs, broken links, and cycles",
  function()
    local uuid_leaf = "550e8400-e29b-41d4-a716-446655440000"
    with_temp_jsonl(
      {
        type = "session",
        version = 3,
        id = "sess-errs",
      },
      make_multi_branch_entries(uuid_leaf),
      function(path)
        local parsed = assert(merge_lineage.parse_session(path))
        local bad_cut, bad_err = merge_lineage.trace_path(parsed, {
          branch_leaf_entry_id = "c3d4e5f6",
          cutoff_entry_id = uuid_leaf,
        })
        helpers.assert_eq(bad_cut, nil)
        helpers.assert_contains(bad_err, "not on branch")

        local lbl_cut, lbl_err = merge_lineage.trace_path(parsed, { cutoff_entry_id = "11111111" })
        helpers.assert_eq(lbl_cut, nil)
        helpers.assert_contains(lbl_err, "label")
      end
    )

    with_temp_jsonl({ type = "session", version = 3, id = "sess-broken" }, {
      msg_entry("m1", "absent-root", "user", "orphan"),
      msg_entry("m2", "m1", "assistant", "leaf"),
    }, function(path)
      local res, err = merge_lineage.trace_path(path, { cutoff_entry_id = "m2" })
      helpers.assert_eq(res, nil)
      helpers.assert_contains(err, "broken parentId chain")
    end)

    with_temp_jsonl({ type = "session", version = 3, id = "sess-cycle" }, {
      msg_entry("c1", "c2", "user", "cycle a"),
      msg_entry("c2", "c1", "assistant", "cycle b"),
    }, function(path)
      local res, err = merge_lineage.trace_path(path, { cutoff_entry_id = "c2" })
      helpers.assert_eq(res, nil)
      helpers.assert_contains(err, "cycle")
    end)
  end
)

suite.test("lineage.compute_lcp computes shared prefix and stops on content mismatch", function()
  local empty_lcp = merge_lineage.compute_lcp({})
  helpers.assert_eq(empty_lcp.common_ancestor_id, nil)
  helpers.assert_eq(empty_lcp.common_prefix, {})

  local single_lcp = merge_lineage.compute_lcp({
    { key = "only", path = { msg_entry("e1", nil, "user", "solo") } },
  })
  helpers.assert_eq(single_lcp.common_ancestor_id, nil)
  helpers.assert_eq(entry_ids_of(single_lcp.suffixes["only"]), { "e1" })

  local shared = merge_lineage.compute_lcp({
    {
      key = "k1",
      path = {
        msg_entry("e1", nil, "user", "root"),
        msg_entry("e2", "e1", "assistant", "shared"),
        msg_entry("e3", "e2", "user", "variant A"),
      },
    },
    {
      key = "k2",
      path = {
        msg_entry("e1", nil, "user", "root"),
        msg_entry("e2", "e1", "assistant", "shared"),
        msg_entry("e3", "e2", "user", "variant B"),
      },
    },
  })
  helpers.assert_eq(shared.common_ancestor_id, "e2")
  helpers.assert_eq(entry_ids_of(shared.common_prefix), { "e1", "e2" })
  helpers.assert_eq(entry_ids_of(shared.suffixes["k1"]), { "e3" })
  helpers.assert_eq(entry_ids_of(shared.suffixes["k2"]), { "e3" })
end)

suite.test(
  "lineage.group_sources picks longest prefix and breaks ties by source count then input order",
  function()
    local longer = merge_lineage.group_sources({
      make_pair_src("g1a", "r1", "r1a", "a"),
      make_pair_src("g1b", "r1", "r1b", "b"),
      {
        key = "g2a",
        path = {
          msg_entry("r2", nil, "user", "1"),
          msg_entry("r2a", "r2", "assistant", "2"),
          msg_entry("r2x", "r2a", "user", "x"),
        },
      },
      {
        key = "g2b",
        path = {
          msg_entry("r2", nil, "user", "1"),
          msg_entry("r2a", "r2", "assistant", "2"),
          msg_entry("r2y", "r2a", "user", "y"),
        },
      },
    })
    helpers.assert_eq(longer.strategy, "common_prefix")
    helpers.assert_eq(longer.primary_lineage.common_ancestor_id, "r2a")
    helpers.assert_eq(longer.primary_lineage.role, "primary")
    helpers.assert_eq(#longer.secondary_groups, 1)

    local tie_count = merge_lineage.group_sources({
      make_pair_src("a1", "p", "pa", "a"),
      make_pair_src("a2", "p", "pb", "b"),
      make_pair_src("b1", "q", "qa", "a"),
      make_pair_src("b2", "q", "qb", "b"),
      make_pair_src("b3", "q", "qc", "c"),
    })
    helpers.assert_eq(tie_count.primary_lineage.root_entry_id, "q")

    local tie_order = merge_lineage.group_sources({
      make_pair_src("a1", "p", "pa", "a"),
      make_pair_src("a2", "p", "pb", "b"),
      make_pair_src("b1", "q", "qa", "a"),
      make_pair_src("b2", "q", "qb", "b"),
    })
    helpers.assert_eq(tie_order.primary_lineage.root_entry_id, "p")
  end
)

suite.test("lineage.group_sources falls back to handoff for disjoint or empty paths", function()
  local res = merge_lineage.group_sources({
    { key = "s1", path = { msg_entry("r1", nil, "user", "solo one") } },
    { key = "s2", path = { msg_entry("r2", nil, "user", "solo two") } },
    { key = "s3", path = {} },
  })
  helpers.assert_eq(res.strategy, "handoff")
  helpers.assert_eq(res.primary_lineage, nil)
  helpers.assert_eq(#res.groups, 3)
  helpers.assert_eq(#res.secondary_groups, 3)
  helpers.assert_eq(res.groups[1].strategy, "handoff")
  helpers.assert_eq(entry_ids_of(res.groups[1].suffixes["s1"]), { "r1" })
end)

suite.test(
  "sources.normalize_source_refs normalizes forms, deduplicates keys, and validates attachments",
  function()
    local refs = assert(merge_sources.normalize_source_refs({
      " th-1 ",
      { id = "th-1", leaf_entry_id = "leaf-a" },
      {
        thread_id = "th-1",
        branch_leaf_entry_id = "leaf-alt",
        attachments = {
          { kind = "comment", id = "C-1", note = "open question" },
          { kind = "plan", id = "step-2", path = ".pide/plans/p1.md", revision = "3" },
          { kind = "artifact", path = "out/trace.log" },
          { kind = "decision", note = "keep offline truncation" },
        },
      },
      { thread_id = "th-1", cutoff_entry_id = "cut-1" },
      { thread_id = "th-1", cutoff_entry_id = "cut-1" },
    }))
    helpers.assert_eq(#refs, 4)
    helpers.assert_eq(refs[1].thread_id, "th-1")
    helpers.assert_eq(refs[2].branch_leaf_entry_id, "leaf-a")
    helpers.assert_eq(#refs[3].attachments, 4)
    helpers.assert_eq(refs[3].attachments[2].revision, "3")
    helpers.assert_eq(refs[4].cutoff_entry_id, "cut-1")

    local key_a = merge_sources.source_key({ thread_id = "a|b=c", branch_leaf_entry_id = "x%y" })
    helpers.assert_contains(key_a, "a%7Cb%3Dc")
    helpers.assert_contains(key_a, "x%25y")
  end
)

suite.test("sources.normalize_source_refs rejects invalid refs and attachment kinds", function()
  local bad_kind, kind_err = merge_sources.normalize_source_refs({
    { thread_id = "th-1", attachments = { { kind = "screenshot", path = "a.png" } } },
  })
  helpers.assert_eq(bad_kind, nil)
  helpers.assert_contains(kind_err, "invalid attachment kind")

  local bad_map, map_err = merge_sources.normalize_source_refs({
    { thread_id = "th-1", attachments = { kind = "plan" } },
  })
  helpers.assert_eq(bad_map, nil)
  helpers.assert_contains(map_err, "expected list")

  local bad_empty, empty_err = merge_sources.normalize_source_ref("   ")
  helpers.assert_eq(bad_empty, nil)
  helpers.assert_contains(empty_err, "empty thread_id")

  local bad_list, list_err = merge_sources.normalize_source_refs("not-a-table")
  helpers.assert_eq(bad_list, nil)
  helpers.assert_eq(list_err, merge_sources.MIN_SOURCES_ERR)
end)

suite.test(
  "sources.validate_source_refs enforces min sources, same-thread refs, and target checks",
  function()
    local ws_map = {
      ["ws-a"] = { id = "ws-a", project_id = "proj-a", root = "/repo-a", kind = "default" },
      ["ws-b"] = { id = "ws-b", project_id = "proj-b", root = "/repo-b", kind = "default" },
      ["ws-ro"] = { id = "ws-ro", project_id = "proj-a", root = "/repo-ro", read_only = true },
      ["ws-arch"] = { id = "ws-arch", project_id = "proj-a", root = "/repo-arch", archived = true },
    }
    local th_a = { id = "t-a", ws_id = "ws-a", leaf_entry_id = "leaf-a" }
    local th_b = { id = "t-b", ws_id = "ws-b" }
    local pair = { th_a.id, { thread_id = th_a.id, cutoff_entry_id = "cut-1" } }

    with_stubs(make_workspace_stubs(ws_map, { ["t-a"] = th_a, ["t-b"] = th_b }), function()
      local dup, dup_err = merge_sources.validate_source_refs({
        th_a.id,
        th_a,
        { thread_id = th_a.id, branch_leaf_entry_id = "leaf-a" },
      })
      helpers.assert_eq(dup, nil)
      helpers.assert_eq(dup_err, merge_sources.MIN_SOURCES_ERR)

      local same_th = assert(merge_sources.validate_source_refs({
        th_a.id,
        { thread_id = th_a.id, branch_leaf_entry_id = "leaf-alt" },
        { thread_id = th_a.id, cutoff_entry_id = "cut-1" },
      }))
      helpers.assert_eq(#same_th.source_refs, 3)
      helpers.assert_eq(#same_th.source_ids, 1)

      local _, xp_err = merge_sources.validate_source_refs({ th_a.id, th_b.id })
      helpers.assert_eq(xp_err, merge_sources.CROSS_PROJECT_ERR)

      local _, ro_err = merge_sources.validate_source_refs(pair, { target_ws_id = "ws-ro" })
      helpers.assert_eq(ro_err, merge_sources.READ_ONLY_ERR)

      local _, arch_err = merge_sources.validate_source_refs(pair, { target_ws_id = "ws-arch" })
      helpers.assert_contains(arch_err, "archived")
    end)
  end
)

suite.test(
  "core.validate_sources and plan_target enforce min sources, cross-project, and target rules",
  function()
    local ws_map = {
      ["ws-a1"] = { id = "ws-a1", project_id = "proj-a", root = "/repo-a", kind = "default" },
      ["ws-a2"] = { id = "ws-a2", project_id = "proj-a", root = "/repo-a-wt", kind = "managed" },
      ["ws-b"] = { id = "ws-b", project_id = "proj-b", root = "/repo-b", kind = "default" },
    }
    local t1 = { id = "t1", ws_id = "ws-a1" }
    local t2 = { id = "t2", ws_id = "ws-a1" }
    local th_map =
      { t1 = t1, t2 = t2, t3 = { id = "t3", ws_id = "ws-a2" }, tb = { id = "tb", ws_id = "ws-b" } }

    with_stubs(make_workspace_stubs(ws_map, th_map), function()
      local _, err_min = merge_core.validate_sources({ "t1", "t1" })
      helpers.assert_eq(err_min, merge_core.MIN_SOURCES_ERR)

      local _, err_unk = merge_core.validate_sources({ "t1", "missing" })
      helpers.assert_contains(err_unk, "unknown thread")

      local _, err_xp = merge_core.validate_sources({ "t1", "tb" })
      helpers.assert_eq(err_xp, merge_core.CROSS_PROJECT_ERR)

      helpers.assert_eq(merge_core.validate_target({ t1, t2 }), true)

      local ok_bad, err_bad = merge_core.validate_target("not-a-table")
      helpers.assert_eq(ok_bad, false)
      helpers.assert_eq(err_bad, merge_core.MIN_SOURCES_ERR)

      local ok_cross, err_cross = merge_core.validate_target({ "t1", "t3" })
      helpers.assert_eq(ok_cross, false)
      helpers.assert_eq(err_cross, merge_core.TARGET_REQUIRED_ERR)

      local plan = assert(merge_core.plan_target({ "t1", "t3" }, { target_ws_id = "ws-a2" }))
      helpers.assert_eq(plan.mode, "existing")
      helpers.assert_eq(plan.workspace.id, "ws-a2")

      local bad_plan, bad_err = merge_core.plan_target({ "t1", "t2" }, { target_ws_id = "ws-b" })
      helpers.assert_eq(bad_plan, nil)
      helpers.assert_eq(bad_err, merge_core.CROSS_PROJECT_ERR)
    end)
  end
)

suite.test(
  "core.plan_target validates create_managed source_root and base_ref without materializing",
  function()
    local ws_a = { id = "ws-a", project_id = "proj-a", root = "/repo-a", kind = "default" }
    local stubs = make_workspace_stubs(
      { ["ws-a"] = ws_a },
      { t1 = { id = "t1", ws_id = "ws-a" }, t2 = { id = "t2", ws_id = "ws-a" } }
    )
    table.insert(
      stubs,
      stub(workspace, "project_id", function(root)
        return root == "/repo-b" and "proj-b" or "proj-a", nil
      end)
    )
    table.insert(
      stubs,
      stub(workspace, "resolve_commit_sha", function(_, ref)
        if ref == "bad-ref" then
          return nil, "unknown ref: bad-ref"
        end
        return "deadbeef", nil
      end)
    )

    with_stubs(stubs, function()
      local xp, xp_err = merge_core.plan_target({ "t1", "t2" }, {
        create_managed = { source_root = "/repo-b", name = "wt" },
      })
      helpers.assert_eq(xp, nil)
      helpers.assert_eq(xp_err, merge_core.CROSS_PROJECT_ERR)

      local bad_ref, ref_err = merge_core.plan_target({ "t1", "t2" }, {
        create_managed = { name = "wt", base_ref = "bad-ref" },
      })
      helpers.assert_eq(bad_ref, nil)
      helpers.assert_contains(ref_err, "bad-ref")

      local ok_plan = assert(merge_core.plan_target({ "t1", "t2" }, {
        create_managed = { name = "wt", base_ref = "HEAD" },
      }))
      helpers.assert_eq(ok_plan.mode, "managed")
      helpers.assert_eq(ok_plan.source_root, "/repo-a")
    end)
  end
)

suite.test(
  "core.default_model_config pairs provider with model across opts, config, and source",
  function()
    local src = { { provider = "openai", model = "gpt-5.2", thinking = "high" } }
    with_stubs({
      stub(config, "get", function()
        return {
          agent = { provider = "anthropic", model = "claude-sonnet-4-5", thinking = "medium" },
        }
      end),
    }, function()
      local explicit = merge_core.default_model_config(src, { model = "gpt-5.2" })
      helpers.assert_eq(explicit.model, "gpt-5.2")
      helpers.assert_eq(explicit.provider, nil)
      helpers.assert_eq(explicit.thinking, "medium")

      local from_cfg = merge_core.default_model_config(src, {})
      helpers.assert_eq(from_cfg.provider, "anthropic")
      helpers.assert_eq(from_cfg.model, "claude-sonnet-4-5")
    end)

    with_stubs({
      stub(config, "get", function()
        return { agent = {} }
      end),
    }, function()
      local from_src = merge_core.default_model_config(src)
      helpers.assert_eq(from_src.provider, "openai")
      helpers.assert_eq(from_src.model, "gpt-5.2")
      helpers.assert_eq(from_src.thinking, "high")
    end)
  end
)

suite.test(
  "format.collect_bundle keeps six recent messages and filters unselected and closed comments",
  function()
    local ws = { id = "ws-1", name = "main-ws", root = "/repo", branch = "main" }
    local msgs = {}
    for i = 1, 8 do
      table.insert(msgs, { role = "user", text = "Recent msg " .. i })
    end
    table.insert(msgs, { role = "bashExecution", command = "make test", output = "ok" })
    table.insert(msgs, { role = "toolResult", tool_name = "read", text = "secret tool output" })

    local s1 = { id = "s1", ws_id = "ws-1", title = "One", messages = msgs }
    local s2 = { id = "s2", ws_id = "ws-1", title = "Two", messages = {} }
    local fake_comments = {
      make_comment_rec("c-sel", 1, { target_thread_id = "s1", text = "selected" }),
      make_comment_rec("c-draft", 2, { persisted = "draft", text = "draft" }),
      make_comment_rec("c-other", 3, { target_thread_id = "other", text = "leaked" }),
      make_comment_rec("c-res", 4, { target_thread_id = "s1", confirmation = "resolved" }),
      make_comment_rec("c-dis", 5, { persisted = "dismissed" }),
    }

    with_stubs({
      stub(workspace, "get", function()
        return ws
      end),
      stub(comments, "list", function()
        return fake_comments
      end),
    }, function()
      local bundle = merge_format.collect_bundle({ s1, s2 })
      helpers.assert_eq(#bundle.sources[1].key_messages, 6)
      helpers.assert_eq(bundle.sources[1].key_messages[1].text, "Recent msg 3")
      helpers.assert_eq(bundle.sources[1].key_messages[6].text, "Recent msg 8")

      local comment_ids = {}
      for _, c in ipairs(bundle.unresolved_comments) do
        table.insert(comment_ids, c.id)
      end
      helpers.assert_eq(comment_ids, { "c-sel", "c-draft" })
    end)
  end
)

suite.test(
  "format.build_template_summary and build_synthesis_prompt preserve prefix refs and conflicts",
  function()
    local bundle = make_conflict_bundle()
    local summary = merge_format.build_template_summary(bundle)
    helpers.assert_contains(summary.text, "## 1. Common Prefix Reference")
    helpers.assert_contains(summary.text, "e1..e2 (2 entries)")
    helpers.assert_contains(summary.text, "## 2. Per-Source Suffix Conclusions & Evidence")
    helpers.assert_contains(summary.text, "## 3. Conflicts & Unresolved Items")
    helpers.assert_contains(summary.text, merge_format.PENDING_DECISION_LABEL)
    helpers.assert_contains(summary.text, "Source A conclusion (CacheA): Use Redis in cache.lua:14")
    helpers.assert_contains(
      summary.text,
      "Source B conclusion (CacheB): Avoid Redis in cache.lua:14"
    )

    local prompt = merge_format.build_synthesis_prompt(bundle)
    helpers.assert_contains(prompt, "NEVER duplicate shared prefix messages")
    helpers.assert_contains(prompt, "NEVER auto-resolve conflicts")
    helpers.assert_contains(prompt, "entries=e1..e2")
  end
)

suite.test(
  "handoff.format_handoff_context formats metadata, conflicts, plan, and empty sections",
  function()
    local text = merge_handoff.format_handoff_context(make_handoff_context_pkg())

    helpers.assert_contains(text, "# Worktree Handoff Context")
    helpers.assert_contains(text, "Lineage Parents: t-p1, t-p2")
    helpers.assert_contains(text, "Plan Doc: `.pide/plans/t-src.md`")
    helpers.assert_contains(text, "[C-1] app.lua:1-2 (open): Check nil")
    helpers.assert_contains(text, "Cache choice (A: Redis | B: LRU | evidence: cache.lua:9)")
    helpers.assert_contains(text, "Keep backwards compatibility")
    helpers.assert_contains(text, "All unit tests pass")

    local empty_text = merge_handoff.format_handoff_context({ summary = "Minimal", source = {} })
    helpers.assert_contains(empty_text, "## Current Plan\n- (none)")
    helpers.assert_contains(empty_text, "## Unresolved Conflicts\n- (none)")
  end
)

suite.test(
  "handoff.parse_side_workspace_request parses fenced JSON and KV blocks and rejects invalid text",
  function()
    local json_block = table.concat({
      "Please run this in a side worktree:",
      "```pide-side-workspace-request",
      '{"branch":"feat/side-a","reason":"Isolate refactor","start":true,',
      ' "assumptions":["No API break"],"conflicts":["Redis vs LRU"]}',
      "```",
    }, "\n")
    local parsed_json = assert(merge_handoff.parse_side_workspace_request(json_block))
    helpers.assert_eq(parsed_json.branch, "feat/side-a")
    helpers.assert_eq(parsed_json.reason, "Isolate refactor")
    helpers.assert_eq(parsed_json.start, true)
    helpers.assert_eq(parsed_json.assumptions, { "No API break" })
    helpers.assert_eq(parsed_json.conflicts, { "Redis vs LRU" })

    local kv_block = table.concat({
      "~~~pide-side-workspace-request",
      "name: side-kv",
      'goal: "Verify migration"',
      "open: false",
      "acceptance-criteria:",
      "  - make check passes",
      "  - no regressions",
      "~~~",
    }, "\n")
    local parsed_kv = assert(merge_handoff.parse_side_workspace_request(kv_block))
    helpers.assert_eq(parsed_kv.name, "side-kv")
    helpers.assert_eq(parsed_kv.goal, "Verify migration")
    helpers.assert_eq(parsed_kv.open, false)
    helpers.assert_eq(parsed_kv.acceptance_criteria, { "make check passes", "no regressions" })

    helpers.assert_eq(merge_handoff.parse_side_workspace_request("plain text"), nil)
    helpers.assert_eq(
      merge_handoff.parse_side_workspace_request("```pide-side-workspace-request\n{bad json\n```"),
      nil
    )
    local empty_req = "```pide-side-workspace-request\nstart: true\n```"
    helpers.assert_eq(merge_handoff.parse_side_workspace_request(empty_req), nil)
  end
)

suite.test(
  "handoff.build_handoff_package extracts markdown conflicts, assumptions, and criteria",
  function()
    local ws = { id = "ws-1", name = "main", root = "/repo", branch = "main" }
    local th = make_handoff_markdown_thread()

    with_stubs({
      stub(thread, "get", function(id)
        return id == "t-1" and th or nil
      end),
      stub(thread, "get_plan", const_fn(nil)),
      stub(workspace, "get", const_fn(ws)),
      stub(comments, "list", const_fn({})),
    }, function()
      local pkg = assert(merge_handoff.build_handoff_package("t-1", {
        assumptions = { "Explicit assumption" },
      }))
      helpers.assert_eq(pkg.source.parent_ids, { "p1", "p2" })
      helpers.assert_eq(
        pkg.unresolved_conflicts,
        { "Cache policy | Source A: Redis | Source B: LRU" }
      )
      helpers.assert_contains(pkg.assumptions, "Explicit assumption")
      helpers.assert_contains(pkg.assumptions, "Read-only source repos")
      helpers.assert_contains(pkg.assumptions, "Schema stays v1")
      helpers.assert_contains(pkg.acceptance_criteria, "Unit tests stay green")
      helpers.assert_contains(pkg.acceptance_criteria, "Docs updated")
    end)
  end
)

suite.test("wizard_format formats winbars, labels, targets, and summary sources", function()
  helpers.assert_contains(wizard_format.step_winbar(1), "[1 Select Sources]")
  helpers.assert_contains(wizard_format.step_winbar(2), "[2 Lineage & Target]")
  helpers.assert_contains(wizard_format.step_winbar(3), "[3 Summary & Confirm]")
  helpers.assert_eq(wizard_format.format_model_label(nil, nil), "(default)")
  helpers.assert_eq(
    wizard_format.format_model_label("anthropic", "claude-opus-4-5"),
    "anthropic/claude-opus-4-5"
  )
  helpers.assert_eq(wizard_format.format_strategy_short({ strategy = "handoff" }), "handoff")
  helpers.assert_eq(
    wizard_format.format_strategy_short({ strategy = "common_prefix", primary_lineage = {} }),
    "common_prefix"
  )
  helpers.assert_contains(
    wizard_format.format_strategy_label({
      strategy = "common_prefix",
      primary_lineage = {},
      secondary_groups = { {} },
    }),
    "structured reference / handoff"
  )
  helpers.assert_eq(
    wizard_format.format_summary_source_label({ summary_result = { source = "pi" } }),
    "Pi"
  )
  helpers.assert_contains(
    wizard_format.format_summary_source_label({
      summary_result = { source = "template", fallback = true, fallback_reason = "timeout" },
    }),
    "Template fallback (timeout)"
  )
  helpers.assert_eq(
    wizard_format.format_summary_source_label({
      summary_edited = true,
      summary_result = { source = "pi", fallback = false },
    }),
    "Edited (from Pi)"
  )
end)

suite.test("wizard_format.render_step renders Step 1, Step 2, and Step 3 views", function()
  local ws = { id = "ws-1", name = "main", branch = "main" }
  with_stubs({
    stub(workspace, "get", function()
      return ws
    end),
  }, function()
    local r1 = wizard_format.render_step(1, {
      selected_refs = {},
      step1_items = {},
      notice = "Select 2 sources",
    })
    helpers.assert_contains(table.concat(r1.lines, "\n"), wizard_format.BANNER)
    helpers.assert_contains(table.concat(r1.lines, "\n"), "WARNING: Select 2 sources")

    local r2 = wizard_format.render_step(2, {
      validation = { same_workspace = false, sources = {} },
      target_mode = "managed",
      managed_spec = { name = "wt-merge", base_ref = "main" },
      show_comparison = false,
      provider = "openai",
      model = "gpt-5.2",
      thinking = "high",
    })
    local t2 = table.concat(r2.lines, "\n")
    helpers.assert_contains(t2, "[New Managed Workspace] name=wt-merge · base_ref=main")
    helpers.assert_contains(t2, "Comparison First: [hidden — press v to show]")

    local r3 = wizard_format.render_step(3, {
      validation = { same_workspace = true, shared_ws_id = "ws-1" },
      summary_result = { source = "template" },
      summary_text = "## 1. Common Prefix Reference",
    })
    local t3 = table.concat(r3.lines, "\n")
    helpers.assert_contains(t3, "Target Workspace: main [main] (auto — same workspace)")
    helpers.assert_contains(t3, "## 1. Common Prefix Reference")
  end)
end)

suite.test(
  "wizard_compare.build_comparison detects conflicts and preserves shared-decision divergence",
  function()
    local ws = { id = "ws-1", name = "main", root = "/repo", branch = "main" }
    local analysis = make_shared_decision_analysis()

    with_stubs({
      stub(workspace, "get", function()
        return ws
      end),
      stub(workspace, "extract_citations", function()
        return { { path = "cache.lua", lnum = 18, label = "cache.lua:18" } }
      end),
      stub(comments, "list", function()
        return {}
      end),
    }, function()
      local comp = wizard_compare.build_comparison(analysis)
      helpers.assert_eq(#comp.conflicts, 1)
      local cf = comp.conflicts[1]
      helpers.assert_eq(cf.topic, "cache.lua")
      helpers.assert_eq(cf.status, "pending_decision")
      helpers.assert_eq(cf.status_label, merge_format.PENDING_DECISION_LABEL)
      helpers.assert_eq(cf.source_a.conclusion, "Use Redis cache in cache.lua:18")
      helpers.assert_eq(cf.source_b.conclusion, "Avoid Redis; use LRU cache in cache.lua:18")
      helpers.assert_contains(cf.evidence_paths, "cache.lua:18")
    end)
  end
)

suite.test(
  "wizard_compare.build_comparison ignores identical conclusions across sources",
  function()
    local ws = { id = "ws-1", name = "main", root = "/repo", branch = "main" }
    local analysis = {
      strategy = "handoff",
      groups = {
        { id = "lineage-1", role = "secondary", strategy = "handoff", source_keys = { "k1" } },
        { id = "lineage-2", role = "secondary", strategy = "handoff", source_keys = { "k2" } },
      },
      sources = {
        { key = "k1", thread_id = "t1", materialized = false, ref = { attachments = {} } },
        { key = "k2", thread_id = "t2", materialized = false, ref = { attachments = {} } },
      },
      validation = {
        sources = {
          {
            id = "t1",
            ws_id = "ws-1",
            title = "A",
            messages = { { role = "assistant", text = "Keep parser" } },
          },
          {
            id = "t2",
            ws_id = "ws-1",
            title = "B",
            messages = { { role = "assistant", text = "  keep  parser " } },
          },
        },
      },
    }

    with_stubs({
      stub(workspace, "get", function()
        return ws
      end),
      stub(workspace, "extract_citations", function()
        return {}
      end),
      stub(comments, "list", function()
        return {}
      end),
    }, function()
      local comp = wizard_compare.build_comparison(analysis)
      helpers.assert_eq(#comp.sources, 2)
      helpers.assert_eq(#comp.conflicts, 0)
    end)
  end
)

suite.test(
  "wizard_sources toggles thread, branch, attachment rows and tracks expand state",
  function()
    local ws = { id = "ws-1", name = "main", branch = "main" }
    local th = { id = "t1", ws_id = "ws-1", title = "Branched", leaf_entry_id = "b1" }
    local parsed = make_branch_wizard_parsed()
    local fake_comment = make_comment_rec("C-1", 1, { target_thread_id = "t1", text = "Check" })

    with_stubs({
      stub(workspace, "get", const_fn(ws)),
      stub(comments, "list", const_fn({ fake_comment })),
      stub(merge_lineage, "resolve_source_session_file", const_fn("mem://s1.jsonl")),
      stub(merge_lineage, "parse_session", const_fn(parsed)),
    }, function()
      local st = {}
      wizard_sources.init_state(st, {})
      wizard_sources.prepare_step1(st, { th })
      local r1 = wizard_format.render_step(1, st)
      st.row_meta = r1.row_meta

      helpers.assert_eq(wizard_sources.set_expand(st, r1.selectable_rows[1], "expand"), "thread:t1")
      wizard_sources.prepare_step1(st, { th })
      local r2 = wizard_format.render_step(1, st)
      st.row_meta = r2.row_meta

      wizard_sources.toggle_row(st, r2.selectable_rows[3])
      wizard_sources.toggle_row(st, r2.selectable_rows[4])
      local refs = wizard_sources.selected_source_refs(st)
      helpers.assert_eq(#refs, 1)
      helpers.assert_eq(refs[1].branch_leaf_entry_id, "b2")
      helpers.assert_eq(#refs[1].attachments, 1)
      helpers.assert_eq(refs[1].attachments[1].id, "C-1")

      wizard_sources.toggle_row(st, r2.selectable_rows[1])
      helpers.assert_eq(wizard_sources.selected_ref_count(st), 0)
      helpers.assert_eq(
        wizard_sources.set_expand(st, r2.selectable_rows[3], "collapse"),
        "thread:t1"
      )
      helpers.assert_eq(st.expanded["t1"], nil)
    end)
  end
)

suite.run()
