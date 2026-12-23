local pide = require("pide")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local uv = vim.uv
local suite = helpers.new_suite("merge_fork")

local function list_dir_sorted(dir)
  if vim.fn.isdirectory(dir) ~= 1 then
    return {}
  end
  local out = {}
  local handle = uv.fs_scandir(dir)
  if not handle then
    return out
  end
  while true do
    local name = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    table.insert(out, name)
  end
  table.sort(out)
  return out
end

local function with_ws(prefix, fn)
  helpers.with_workspace({
    prefix = "merge-fork-" .. (prefix or "case"),
    skip_git_cache_refresh = true,
  }, function(ctx)
    fn(ctx)
  end)
end

local function with_env(prefix, fn)
  helpers.with_workspace({
    prefix = "merge-fork-" .. (prefix or "case"),
    create_repo = false,
    open_default = false,
  }, function(ctx)
    fn(ctx)
  end)
end

local function wait_idle(th, min_msgs)
  helpers.wait_for(function()
    return th.status == "idle" and #th.messages >= min_msgs
  end, 4000, string.format("timed out waiting for thread %s idle with >=%d msgs", th.id, min_msgs))
end

local function write_session_jsonl(path, header, entries)
  local lines = { vim.json.encode(header) }
  for _, entry in ipairs(entries) do
    table.insert(lines, vim.json.encode(entry))
  end
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  assert(vim.fn.writefile(lines, path) == 0, "failed to write session jsonl: " .. path)
  return path
end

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

local function create_multi_group_threads(ws)
  local thread = require("pide.thread")
  local dir = ws.root .. "/.pide/sessions/"
  local p_a = write_session_jsonl(dir .. "cp_pa.jsonl", {
    type = "session",
    version = 3,
    id = "cp-pa",
    cwd = ws.root,
  }, {
    msg_entry("p1", nil, "user", "shared root prompt"),
    msg_entry("p2", "p1", "assistant", "shared architecture baseline"),
    msg_entry("p3", "p2", "user", "compare caching options"),
    msg_entry("pa1", "p3", "assistant", "Use Redis cache in cache.lua:10"),
  })
  local p_b = write_session_jsonl(dir .. "cp_pb.jsonl", {
    type = "session",
    version = 3,
    id = "cp-pb",
    cwd = ws.root,
    parentSession = p_a,
  }, {
    msg_entry("p1", nil, "user", "shared root prompt"),
    msg_entry("p2", "p1", "assistant", "shared architecture baseline"),
    msg_entry("p3", "p2", "user", "compare caching options"),
    msg_entry("pb1", "p3", "assistant", "Avoid Redis; use LRU cache in cache.lua:10"),
  })
  local s_a = write_session_jsonl(dir .. "cp_sa.jsonl", {
    type = "session",
    version = 3,
    id = "cp-sa",
    cwd = ws.root,
  }, {
    msg_entry("s1", nil, "user", "secondary root"),
    msg_entry("s2", "s1", "assistant", "secondary shared"),
    msg_entry("sa1", "s2", "assistant", "Secondary branch A"),
  })
  local s_b = write_session_jsonl(dir .. "cp_sb.jsonl", {
    type = "session",
    version = 3,
    id = "cp-sb",
    cwd = ws.root,
    parentSession = s_a,
  }, {
    msg_entry("s1", nil, "user", "secondary root"),
    msg_entry("s2", "s1", "assistant", "secondary shared"),
    msg_entry("sb1", "s2", "assistant", "Secondary branch B"),
  })
  local u_only = write_session_jsonl(dir .. "cp_solo.jsonl", {
    type = "session",
    version = 3,
    id = "cp-solo",
    cwd = ws.root,
  }, {
    msg_entry("u1", nil, "assistant", "Unrelated handoff telemetry note"),
  })

  return {
    p_a = p_a,
    tpa = assert(thread.create({ ws_id = ws.id, title = "PrimA", session_file = p_a })),
    tpb = assert(thread.create({ ws_id = ws.id, title = "PrimB", session_file = p_b })),
    tsa = assert(thread.create({ ws_id = ws.id, title = "SecA", session_file = s_a })),
    tsb = assert(thread.create({ ws_id = ws.id, title = "SecB", session_file = s_b })),
    tu = assert(thread.create({ ws_id = ws.id, title = "SoloU", session_file = u_only })),
  }
end

local function create_audit_fork_fixture(ws)
  local comments = require("pide.comments")
  local merge = require("pide.merge")
  local thread = require("pide.thread")

  local sf = write_session_jsonl(ws.root .. "/.pide/sessions/audit_branches.jsonl", {
    type = "session",
    version = 3,
    id = "audit-branches",
    cwd = ws.root,
  }, {
    msg_entry("e1", nil, "user", "shared audit prompt"),
    msg_entry("e2", "e1", "assistant", "shared audit baseline"),
    msg_entry("b1a", "e2", "assistant", "Use Redis cache in cache.lua:14"),
    msg_entry("b1b", "b1a", "assistant", "Post-cutoff speculative note"),
    msg_entry("b2a", "e2", "assistant", "Avoid Redis; use LRU cache in cache.lua:14"),
    msg_entry("b3a", "e2", "assistant", "Unselected third branch"),
  })
  local th = assert(thread.create({
    ws_id = ws.id,
    title = "AuditSource",
    session_file = sf,
    leaf_entry_id = "b1b",
  }))
  local c_open = assert(comments.create_comment({
    ws_id = ws.id,
    file = "app.lua",
    start_line = 1,
    end_line = 2,
    text = "Keep retry backoff bounded",
    target_thread_id = th.id,
  }))
  local c_closed = assert(comments.create_comment({
    ws_id = ws.id,
    file = "app.lua",
    start_line = 4,
    end_line = 4,
    text = "Already fixed",
  }))
  assert(comments.mark_sent(c_closed.id, { target_thread_id = th.id }, ws.id))
  assert(comments.set_resolved(c_closed.id, ws.id))

  local forked = assert(merge.merge_threads({
    source_refs = {
      {
        thread_id = th.id,
        branch_leaf_entry_id = "b1b",
        cutoff_entry_id = "b1a",
        attachments = {
          { kind = "plan", id = "p1", path = ".pide/plans/cache.md", revision = "2" },
          { kind = "artifact", path = "notes/bench.log" },
        },
      },
      {
        thread_id = th.id,
        branch_leaf_entry_id = "b2a",
        attachments = {
          { kind = "decision", note = "Keep offline JSONL truncation" },
        },
      },
    },
    title = "AuditForkMerged",
    provider = "anthropic",
    model = "claude-opus-4-5",
    thinking = "high",
    assumptions = { "Verify TTL defaults before rollout" },
    skip_pi_summary = true,
    open_tab = false,
  }))

  return {
    sf = sf,
    th = th,
    c_open = c_open,
    c_closed = c_closed,
    forked = forked,
  }
end

suite.test("analyze_lineage computes LCP and suffixes for real forked sessions", function()
  with_ws("lcp-fork", function(ctx)
    local merge = require("pide.merge")
    local thread = require("pide.thread")

    local parent_file = write_session_jsonl(ctx.ws.root .. "/.pide/sessions/parent_hex.jsonl", {
      type = "session",
      version = 3,
      id = "sess-parent-hex",
      timestamp = "2026-04-16T00:00:00Z",
      cwd = ctx.ws.root,
    }, {
      msg_entry("a1b2c3d4", nil, "user", "shared turn 1"),
      label_entry("10101010", "a1b2c3d4", "a1b2c3d4", "root-tag"),
      msg_entry("e5f60718", "10101010", "assistant", "shared reply 1"),
      msg_entry("1a2b3c4d", "e5f60718", "user", "parent divergence"),
      msg_entry("2b3c4d5e", "1a2b3c4d", "assistant", "parent divergence reply"),
    })
    local parent = assert(thread.create({
      ws_id = ctx.ws.id,
      title = "ParentThread",
      session_file = parent_file,
      leaf_entry_id = "2b3c4d5e",
    }))
    local forked = assert(thread.fork(parent.id, { title = "ForkedChild", entry_id = "e5f60718" }))
    assert(thread.send(forked.id, "fork divergence"))
    wait_idle(forked, 4)

    local res = assert(merge.analyze_lineage({ parent.id, forked.id }))
    helpers.assert_eq(res.strategy, "common_prefix")
    helpers.assert_eq(#res.secondary_groups, 0)
    helpers.assert_eq(res.primary_lineage.common_ancestor_id, "e5f60718")
    helpers.assert_eq(entry_ids_of(res.primary_lineage.common_prefix), { "a1b2c3d4", "e5f60718" })
    local parent_key = res.validation.source_keys[1]
    local forked_key = res.validation.source_keys[2]
    helpers.assert_eq(
      entry_ids_of(res.primary_lineage.suffixes[parent_key]),
      { "1a2b3c4d", "2b3c4d5e" }
    )
    helpers.assert_eq(#res.primary_lineage.suffixes[forked_key], 2)
    helpers.assert_eq(res.primary_lineage.suffixes[forked_key][1].parentId, "e5f60718")
    helpers.assert_eq(res.sources[2].parent_session, parent_file)
  end)
end)

suite.test(
  "analyze_lineage computes LCP and suffixes for same-thread branch and cutoff refs",
  function()
    with_ws("lcp-same-thread", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local branched_file = write_session_jsonl(
        ctx.ws.root .. "/.pide/sessions/same_thread.jsonl",
        {
          type = "session",
          version = 3,
          id = "sess-same",
          cwd = ctx.ws.root,
        },
        {
          msg_entry("e001", nil, "user", "shared 1"),
          msg_entry("e002", "e001", "assistant", "shared 2"),
          msg_entry("b101", "e002", "user", "branch 1a"),
          msg_entry("b102", "b101", "assistant", "branch 1b"),
          msg_entry("b201", "e002", "user", "branch 2a"),
        }
      )
      local th = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "BranchedThread",
        session_file = branched_file,
        leaf_entry_id = "b102",
      }))

      local res = assert(merge.analyze_lineage({
        { thread_id = th.id, branch_leaf_entry_id = "b102" },
        { thread_id = th.id, branch_leaf_entry_id = "b201" },
        { thread_id = th.id, branch_leaf_entry_id = "b102", cutoff_entry_id = "e002" },
      }))
      helpers.assert_eq(#res.validation.source_refs, 3)
      helpers.assert_eq(res.primary_lineage.common_ancestor_id, "e002")
      helpers.assert_eq(entry_ids_of(res.primary_lineage.common_prefix), { "e001", "e002" })
      local keys = res.validation.source_keys
      helpers.assert_eq(entry_ids_of(res.primary_lineage.suffixes[keys[1]]), { "b101", "b102" })
      helpers.assert_eq(entry_ids_of(res.primary_lineage.suffixes[keys[2]]), { "b201" })
      helpers.assert_eq(entry_ids_of(res.primary_lineage.suffixes[keys[3]]), {})
    end)
  end
)

suite.test("analyze_lineage deduplicates resolved same-thread alias refs", function()
  with_ws("alias-dedup", function(ctx)
    local merge = require("pide.merge")
    local thread = require("pide.thread")

    local session_file = write_session_jsonl(ctx.ws.root .. "/.pide/sessions/alias.jsonl", {
      type = "session",
      version = 3,
      id = "sess-alias",
    }, {
      msg_entry("e1", nil, "user", "root"),
      msg_entry("e2", "e1", "assistant", "latest leaf"),
    })
    local th = assert(thread.create({
      ws_id = ctx.ws.id,
      title = "AliasThread",
      session_file = session_file,
    }))

    local by_leaf, by_leaf_err = merge.analyze_lineage({
      th.id,
      { thread_id = th.id, branch_leaf_entry_id = "e2" },
    })
    helpers.assert_eq(by_leaf, nil)
    helpers.assert_eq(by_leaf_err, merge.MIN_SOURCES_ERR)

    local by_cut, by_cut_err = merge.analyze_lineage({
      th.id,
      { thread_id = th.id, cutoff_entry_id = "e2" },
    })
    helpers.assert_eq(by_cut, nil)
    helpers.assert_eq(by_cut_err, merge.MIN_SOURCES_ERR)

    local mixed = assert(merge.analyze_lineage({
      th.id,
      { thread_id = th.id, branch_leaf_entry_id = "e2" },
      { thread_id = th.id, cutoff_entry_id = "e1" },
    }))
    helpers.assert_eq(#mixed.sources, 2)
    helpers.assert_eq(#mixed.validation.source_refs, 2)
    helpers.assert_eq(mixed.primary_lineage.common_ancestor_id, "e1")
  end)
end)

suite.test(
  "analyze_lineage isolates disjoint groups and falls back to handoff when unrelated",
  function()
    with_ws("groups-primary", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local f = create_multi_group_threads(ctx.ws)
      local t_unmat = assert(thread.create({ ws_id = ctx.ws.id, title = "Unmaterialized" }))

      local res = assert(merge.analyze_lineage({
        f.tsa.id,
        f.tsb.id,
        f.tpa.id,
        f.tpb.id,
        f.tu.id,
        t_unmat.id,
      }))
      helpers.assert_eq(res.strategy, "common_prefix")
      helpers.assert_eq(#res.groups, 4)
      helpers.assert_eq(res.primary_lineage.common_ancestor_id, "p3")
      helpers.assert_eq(res.primary_lineage.common_prefix_length, 3)
      helpers.assert_eq(#res.secondary_groups, 3)
      helpers.assert_eq(res.secondary_groups[1].common_ancestor_id, "s2")

      local handoff_only = assert(merge.analyze_lineage({ f.tu.id, t_unmat.id }))
      helpers.assert_eq(handoff_only.strategy, "handoff")
      helpers.assert_eq(handoff_only.primary_lineage, nil)
      helpers.assert_eq(#handoff_only.secondary_groups, 2)
    end)
  end
)

suite.test(
  "common-prefix merge physically forks primary lineage once without copying secondary entries",
  function()
    with_ws("physical-fork-session", function(ctx)
      local merge = require("pide.merge")
      local workspace = require("pide.workspace")

      local ws_target = assert(workspace.create_managed({
        source_root = ctx.repo,
        name = "cp-target",
        base_ref = "HEAD",
        silent = true,
      }))
      local f = create_multi_group_threads(ctx.ws)
      local src_sessions_before = list_dir_sorted(ctx.ws.root .. "/.pide/sessions")
      local tgt_sessions_before = list_dir_sorted(ws_target.root .. "/.pide/sessions")

      local child = assert(merge.merge_threads({
        source_ids = { f.tpa.id, f.tpb.id, f.tsa.id, f.tsb.id, f.tu.id },
        target_ws_id = ws_target.id,
        skip_pi_summary = true,
        open_tab = false,
      }))

      helpers.assert_eq(list_dir_sorted(ctx.ws.root .. "/.pide/sessions"), src_sessions_before)
      helpers.assert_eq(
        #list_dir_sorted(ws_target.root .. "/.pide/sessions"),
        #tgt_sessions_before + 1
      )

      local parsed = assert(merge.parse_session_lineage(child.session_file))
      helpers.assert_eq(parsed.cwd, ws_target.root)
      helpers.assert_eq(parsed.parent_session, f.p_a)
      helpers.assert_eq(entry_ids_of(parsed.non_label_entries), { "p1", "p2", "p3" })

      helpers.assert_eq(child.ws_id, ws_target.id)
      helpers.assert_eq(child.strategy, "common_prefix_fork")
      helpers.assert_eq(child.status, "idle")
      helpers.assert_eq(child.parent_id, f.tpa.id)
      helpers.assert_eq(child.fork_entry_id, "p3")
      helpers.assert_eq(child.parent_ids, { f.tpa.id, f.tpb.id, f.tsa.id, f.tsb.id, f.tu.id })
      helpers.assert_eq(child.entry_lineage, { { thread_id = f.tpa.id, entry_id = "p3" } })
    end)
  end
)

suite.test(
  "common-prefix merge records per-group primary, secondary, and handoff strategies",
  function()
    with_ws("physical-fork-groups", function(ctx)
      local merge = require("pide.merge")
      local f = create_multi_group_threads(ctx.ws)

      local child = assert(merge.merge_threads({
        source_ids = { f.tpa.id, f.tpb.id, f.tsa.id, f.tsb.id, f.tu.id },
        skip_pi_summary = true,
        open_tab = false,
      }))
      local rec = assert(child.merge_record)
      helpers.assert_eq(rec.strategy, "common_prefix_fork")
      helpers.assert_eq(rec.landing_mode, "physical_fork")
      helpers.assert_eq(rec.primary_group_id, "lineage-1")
      helpers.assert_eq(rec.physical_fork_from.thread_id, f.tpa.id)
      helpers.assert_eq(rec.physical_fork_from.entry_id, "p3")
      helpers.assert_eq(rec.group_strategies, {
        ["lineage-1"] = "common_prefix_fork",
        ["lineage-2"] = "structured_reference",
        ["lineage-3"] = "handoff",
      })
      helpers.assert_eq(rec.groups[1].included.common_prefix.entry_ids, { "p1", "p2", "p3" })
      helpers.assert_eq(rec.groups[1].included.referenced_prefix, nil)
      helpers.assert_eq(#rec.groups[1].excluded.deduplicated_prefixes, 1)
      helpers.assert_eq(rec.groups[2].included.common_prefix, nil)
      helpers.assert_eq(rec.groups[2].included.referenced_prefix.entry_ids, { "s1", "s2" })
      helpers.assert_eq(#rec.groups[3].included.suffix_ranges, 1)
    end)
  end
)

suite.test("physically forked common-prefix merge injects handoff context on first turn", function()
  with_ws("first-turn", function(ctx)
    local merge = require("pide.merge")
    local thread = require("pide.thread")

    local p_a = write_session_jsonl(ctx.ws.root .. "/.pide/sessions/ft_pa.jsonl", {
      type = "session",
      version = 3,
      id = "ft-pa",
      cwd = ctx.ws.root,
    }, {
      msg_entry("p1", nil, "user", "shared prompt"),
      msg_entry("p2", "p1", "assistant", "shared baseline"),
      msg_entry("pa1", "p2", "assistant", "Option A"),
    })
    local p_b = write_session_jsonl(ctx.ws.root .. "/.pide/sessions/ft_pb.jsonl", {
      type = "session",
      version = 3,
      id = "ft-pb",
      cwd = ctx.ws.root,
      parentSession = p_a,
    }, {
      msg_entry("p1", nil, "user", "shared prompt"),
      msg_entry("p2", "p1", "assistant", "shared baseline"),
      msg_entry("pb1", "p2", "assistant", "Option B"),
    })
    local tpa = assert(thread.create({ ws_id = ctx.ws.id, title = "TurnA", session_file = p_a }))
    local tpb = assert(thread.create({ ws_id = ctx.ws.id, title = "TurnB", session_file = p_b }))

    local child = assert(merge.merge_threads({
      source_ids = { tpa.id, tpb.id },
      skip_pi_summary = true,
      open_tab = false,
    }))
    helpers.assert_eq(child.strategy, "common_prefix_fork")
    helpers.assert_eq(child.handoff_injected, false)

    assert(thread.send(child.id, "Proceed with chosen cache"))
    wait_idle(child, 4)
    helpers.assert_eq(child.handoff_injected, true)
  end)
end)

suite.test(
  "common-prefix merge falls back to fresh_handoff when physical fork fails on anchors",
  function()
    with_ws("fallback-handoff", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local p_a = write_session_jsonl(ctx.ws.root .. "/.pide/sessions/fb_pa.jsonl", {
        type = "session",
        version = 3,
        id = "fb-pa",
        cwd = ctx.ws.root,
      }, {
        msg_entry("p1", nil, "user", "shared prompt"),
        msg_entry("p2", "p1", "assistant", "shared baseline"),
        msg_entry("pa1", "p2", "assistant", "Option A"),
      })
      local p_b = write_session_jsonl(ctx.ws.root .. "/.pide/sessions/fb_pb.jsonl", {
        type = "session",
        version = 3,
        id = "fb-pb",
        cwd = ctx.ws.root,
        parentSession = p_a,
      }, {
        msg_entry("p1", nil, "user", "shared prompt"),
        msg_entry("p2", "p1", "assistant", "shared baseline"),
        msg_entry("pb1", "p2", "assistant", "Option B"),
      })

      local tpa =
        assert(thread.create({ ws_id = ctx.ws.id, title = "FallbackA", session_file = p_a }))
      local tpb =
        assert(thread.create({ ws_id = ctx.ws.id, title = "FallbackB", session_file = p_b }))
      local analysis = assert(merge.analyze_lineage({ tpa.id, tpb.id }))

      -- Break both anchor sessions after lineage analysis so thread.fork fails on every anchor.
      write_session_jsonl(
        p_a,
        { type = "session", version = 3, id = "fb-pa", cwd = ctx.ws.root },
        {}
      )
      write_session_jsonl(p_b, { type = "session", version = 3, id = "fb-pb", cwd = ctx.ws.root }, {
        msg_entry("p2", "missing-parent", "assistant", "broken chain"),
      })

      local sessions_before = list_dir_sorted(ctx.ws.root .. "/.pide/sessions")
      local child = assert(merge.merge_threads({
        source_ids = { tpa.id, tpb.id },
        lineage_analysis = analysis,
        skip_pi_summary = true,
        open_tab = false,
      }))
      helpers.assert_eq(list_dir_sorted(ctx.ws.root .. "/.pide/sessions"), sessions_before)
      helpers.assert_eq(child.strategy, "handoff")
      helpers.assert_eq(child.session_file, nil)
      helpers.assert_eq(child.parent_id, nil)
      helpers.assert_eq(child.parent_ids, { tpa.id, tpb.id })

      local rec = assert(child.merge_record)
      helpers.assert_eq(rec.landing_mode, "fresh_handoff")
      helpers.assert_eq(rec.physical_fork_from, nil)
      helpers.assert_eq(rec.fallback_reason, "broken parentId chain: missing entry missing-parent")
      helpers.assert_eq(rec.group_strategies["lineage-1"], "structured_reference")
      helpers.assert_eq(rec.included.common_prefix, nil)
      helpers.assert_eq(rec.included.referenced_prefixes[1].entry_ids, { "p1", "p2" })
      helpers.assert_eq(rec.groups[1].included.referenced_prefix.entry_ids, { "p1", "p2" })
    end)
  end
)

suite.test(
  "merge_record fork audit records core strategy, anchor, sources, and model fields",
  function()
    with_ws("audit-core", function(ctx)
      local f = create_audit_fork_fixture(ctx.ws)
      local m = f.forked
      local r = assert(m.merge_record)

      helpers.assert_eq(m.parent_id, f.th.id)
      helpers.assert_eq(m.fork_entry_id, "e2")
      helpers.assert_eq(m.entry_lineage, { { thread_id = f.th.id, entry_id = "e2" } })
      helpers.assert_eq(r.strategy, "common_prefix_fork")
      helpers.assert_eq(r.landing_mode, "physical_fork")
      helpers.assert_eq(r.primary_group_id, "lineage-1")
      helpers.assert_eq(r.physical_fork_from.entry_id, "e2")
      helpers.assert_eq(r.physical_fork_from.prefix_range.entry_ids, { "e1", "e2" })
      helpers.assert_eq({
        thread_id = r.sources[1].thread_id,
        workspace_id = r.sources[1].workspace_id,
        session_file = r.sources[1].session_file,
        branch_leaf_id = r.sources[1].branch_leaf_id,
        cutoff_entry_id = r.sources[1].cutoff_entry_id,
        group_id = r.sources[1].group_id,
        group_role = r.sources[1].group_role,
        strategy = r.sources[1].strategy,
      }, {
        thread_id = f.th.id,
        workspace_id = ctx.ws.id,
        session_file = f.sf,
        branch_leaf_id = "b1b",
        cutoff_entry_id = "b1a",
        group_id = "lineage-1",
        group_role = "primary",
        strategy = "common_prefix_fork",
      })
      helpers.assert_eq(r.sources[2].branch_leaf_id, "b2a")
      helpers.assert_eq(r.sources[2].cutoff_entry_id, nil)
      helpers.assert_eq(
        { r.target_workspace_id, r.backend, r.provider, r.model, r.thinking },
        { ctx.ws.id, "pi", "anthropic", "claude-opus-4-5", "high" }
      )
    end)
  end
)

suite.test(
  "merge_record fork audit records included ranges, attachments, conflicts, and relative evidence",
  function()
    with_ws("audit-included", function(ctx)
      local f = create_audit_fork_fixture(ctx.ws)
      local r = assert(f.forked.merge_record)

      helpers.assert_eq(r.included.common_prefix.entry_ids, { "e1", "e2" })
      helpers.assert_eq(r.included.suffix_ranges[1].entry_ids, { "b1a" })
      helpers.assert_eq(r.included.suffix_ranges[2].entry_ids, { "b2a" })
      helpers.assert_eq(#r.included.attachments, 3)
      helpers.assert_eq(r.included.attachments[1].group_id, "lineage-1")
      helpers.assert_contains(r.included.unresolved_comment_ids, f.c_open.id)
      helpers.assert_eq(#r.unresolved_conflicts, 1)
      helpers.assert_eq(r.unresolved_conflicts[1].status, "pending_decision")
      helpers.assert_contains(r.assumptions, "Verify TTL defaults before rollout")
      helpers.assert_contains(r.evidence_paths, "cache.lua:14")
      helpers.assert_contains(r.evidence_paths, ".pide/plans/cache.md")

      local has_abs = false
      for _, p in ipairs(r.evidence_paths) do
        if p:find(ctx.ws.root, 1, true) then
          has_abs = true
        end
      end
      helpers.assert_eq(has_abs, false)
    end)
  end
)

suite.test(
  "merge_record fork audit records excluded prefixes, cutoffs, branches, comments, and rollups",
  function()
    with_ws("audit-excluded", function(ctx)
      local f = create_audit_fork_fixture(ctx.ws)
      local r = assert(f.forked.merge_record)

      helpers.assert_eq(#r.excluded.deduplicated_prefixes, 1)
      helpers.assert_eq(r.excluded.deduplicated_prefixes[1].duplicate_copies_skipped, 1)
      helpers.assert_eq(#r.excluded.truncated_entries, 1)
      helpers.assert_eq(r.excluded.truncated_entries[1].group_id, "lineage-1")
      helpers.assert_eq(r.excluded.truncated_entries[1].entry_ids, { "b1b" })

      local excluded_summary = {}
      for _, ex in ipairs(r.excluded.excluded_items) do
        table.insert(excluded_summary, {
          kind = ex.kind,
          group_id = ex.group_id,
          ref = ex.branch_leaf_id or ex.id,
        })
      end
      helpers.assert_contains(
        excluded_summary,
        { kind = "unselected_branch", group_id = "lineage-1", ref = "b3a" }
      )
      helpers.assert_contains(
        excluded_summary,
        { kind = "closed_comment", group_id = "lineage-1", ref = f.c_closed.id }
      )

      local g = assert(r.groups[1])
      helpers.assert_eq(g.id, "lineage-1")
      helpers.assert_eq(#g.included.attachments, 3)
      helpers.assert_contains(g.included.unresolved_comment_ids, f.c_open.id)
      helpers.assert_eq(#g.excluded.truncated_entries, 1)
      helpers.assert_eq(#g.excluded.excluded_items, 2)
    end)
  end
)

suite.test("merge_record persists fork and handoff audit records across restart", function()
  with_ws("audit-persist", function(ctx)
    local merge = require("pide.merge")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local f = create_audit_fork_fixture(ctx.ws)
    local u1 = assert(thread.create({ ws_id = ctx.ws.id, title = "PlainA" }))
    local u2 = assert(thread.create({ ws_id = ctx.ws.id, title = "PlainB" }))
    local handoff_merge = assert(merge.merge_threads({
      source_ids = { u1.id, u2.id },
      title = "AuditHandoffMerged",
      skip_pi_summary = true,
      open_tab = false,
    }))

    local forked_id = f.forked.id
    local handoff_id = handoff_merge.id
    local expected_fork_rec = vim.deepcopy(f.forked.merge_record)
    local expected_handoff_rec = vim.deepcopy(handoff_merge.merge_record)

    workspace.close_all_stores()
    helpers.reset_all_modules()
    pide.setup({ agent = { command = ctx.cmd } })

    local ws_reopened =
      assert(workspace.open_default(ctx.repo, { silent = true, skip_git_cache_refresh = true }))
    assert(thread.restore_workspace(ws_reopened))

    local m = assert(thread.get(forked_id))
    helpers.assert_eq(m.parent_id, f.th.id)
    helpers.assert_eq(m.fork_entry_id, "e2")
    helpers.assert_eq(m.parent_ids, { f.th.id })
    helpers.assert_eq(m.entry_lineage, { { thread_id = f.th.id, entry_id = "e2" } })
    helpers.assert_eq(m.merge_record, expected_fork_rec)

    local mh = assert(thread.get(handoff_id))
    helpers.assert_eq(mh.strategy, "handoff")
    helpers.assert_eq(mh.merge_record.landing_mode, "fresh_handoff")
    helpers.assert_eq(mh.merge_record.primary_group_id, nil)
    helpers.assert_eq(mh.merge_record.physical_fork_from, nil)
    helpers.assert_eq(mh.merge_record, expected_handoff_rec)
  end)
end)

suite.test(
  "common-prefix physical fork preserves source JSONL files, Thread state, and git working trees",
  function()
    with_ws("immutable", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local ws_a = ctx.ws
      local ws_b = assert(workspace.create_managed({
        source_root = ctx.repo,
        name = "cp-imm-b",
        base_ref = "HEAD",
        silent = true,
      }))
      vim.fn.writefile({ "local dirty_a = 1" }, ws_a.root .. "/dirty_a.lua")
      vim.fn.writefile({ "local dirty_b = 2" }, ws_b.root .. "/dirty_b.lua")

      local fa = write_session_jsonl(ws_a.root .. "/.pide/sessions/imm_a.jsonl", {
        type = "session",
        version = 3,
        id = "imm-a",
        cwd = ws_a.root,
      }, {
        msg_entry("e1", nil, "user", "shared root"),
        msg_entry("e2", "e1", "assistant", "shared reply"),
        msg_entry("a1", "e2", "assistant", "branch A"),
      })
      local fb = write_session_jsonl(ws_b.root .. "/.pide/sessions/imm_b.jsonl", {
        type = "session",
        version = 3,
        id = "imm-b",
        cwd = ws_b.root,
        parentSession = fa,
      }, {
        msg_entry("e1", nil, "user", "shared root"),
        msg_entry("e2", "e1", "assistant", "shared reply"),
        msg_entry("b1", "e2", "assistant", "branch B"),
      })

      local sa = assert(thread.create({
        ws_id = ws_a.id,
        title = "ImmA",
        session_file = fa,
        leaf_entry_id = "a1",
        composer_draft = "draft A",
        messages = { { role = "user", text = "shared root", entry_id = "e1" } },
      }))
      assert(thread.set_plan(sa.id, {
        goal = "Keep source plan",
        items = { { id = "p1", title = "Step A", status = "pending", blocked_by = {} } },
        loose = {},
      }))
      local sb = assert(thread.create({
        ws_id = ws_b.id,
        title = "ImmB",
        session_file = fb,
        leaf_entry_id = "b1",
        composer_draft = "draft B",
        messages = { { role = "user", text = "shared root", entry_id = "e1" } },
      }))

      local function capture_snap()
        return {
          fa_disk = helpers.read_file(fa),
          fb_disk = helpers.read_file(fb),
          sa_msgs = vim.deepcopy(sa.messages),
          sb_msgs = vim.deepcopy(sb.messages),
          sa_draft = sa.composer_draft,
          sb_draft = sb.composer_draft,
          sa_plan = vim.deepcopy(sa.plan),
          a_sessions = list_dir_sorted(ws_a.root .. "/.pide/sessions"),
          b_sessions = list_dir_sorted(ws_b.root .. "/.pide/sessions"),
          a_status = helpers.git(ws_a.root, "status", "--porcelain"),
          b_status = helpers.git(ws_b.root, "status", "--porcelain"),
          a_head = helpers.git(ws_a.root, "rev-parse", "HEAD"),
          b_head = helpers.git(ws_b.root, "rev-parse", "HEAD"),
          a_dirty = helpers.read_file(ws_a.root .. "/dirty_a.lua"),
          b_dirty = helpers.read_file(ws_b.root .. "/dirty_b.lua"),
        }
      end
      local before = capture_snap()

      local merged = assert(merge.merge_threads({
        source_ids = { sa.id, sb.id },
        create_managed = { name = "cp-imm-target", base_ref = "HEAD", silent = true },
        skip_pi_summary = true,
        open_tab = false,
      }))
      helpers.assert_eq(merged.strategy, "common_prefix_fork")
      helpers.assert_eq(merged.plan, nil)
      helpers.assert_eq(merged.composer_draft, "")
      helpers.assert_eq(capture_snap(), before)
    end)
  end
)

suite.test(
  "common-prefix merge rejects cross-project sources and targets with zero side effects",
  function()
    with_env("cross-project", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local repo_a = helpers.make_git_repo(ctx.run_dir, "repo-a")
      local repo_b = helpers.make_git_repo(ctx.run_dir, "repo-b")
      local ws_a =
        assert(workspace.open_default(repo_a, { silent = true, skip_git_cache_refresh = true }))
      local ws_b =
        assert(workspace.open_default(repo_b, { silent = true, skip_git_cache_refresh = true }))

      local function make_sess(ws, fname, sid, leaf)
        return write_session_jsonl(ws.root .. "/.pide/sessions/" .. fname, {
          type = "session",
          version = 3,
          id = sid,
          cwd = ws.root,
        }, {
          msg_entry("e1", nil, "user", "shared"),
          msg_entry("e2", "e1", "assistant", "reply"),
          msg_entry(leaf, "e2", "assistant", "branch " .. leaf),
        })
      end
      local ta1 = assert(thread.create({
        ws_id = ws_a.id,
        title = "A1",
        session_file = make_sess(ws_a, "a1.jsonl", "a1", "a1"),
      }))
      local ta2 = assert(thread.create({
        ws_id = ws_a.id,
        title = "A2",
        session_file = make_sess(ws_a, "a2.jsonl", "a2", "a2"),
      }))
      local tb1 = assert(thread.create({
        ws_id = ws_b.id,
        title = "B1",
        session_file = make_sess(ws_b, "b1.jsonl", "b1", "b1"),
      }))

      local a_before = list_dir_sorted(ws_a.root .. "/.pide/sessions")
      local b_before = list_dir_sorted(ws_b.root .. "/.pide/sessions")

      local m1, err1 = merge.merge_threads({
        source_refs = { { thread_id = ta1.id }, { thread_id = tb1.id } },
        skip_pi_summary = true,
        open_tab = false,
      })
      helpers.assert_eq(m1, nil)
      helpers.assert_eq(err1, merge.CROSS_PROJECT_ERR)

      local m2, err2 = merge.merge_threads({
        source_refs = { { thread_id = ta1.id }, { thread_id = ta2.id } },
        target_ws_id = ws_b.id,
        skip_pi_summary = true,
        open_tab = false,
      })
      helpers.assert_eq(m2, nil)
      helpers.assert_eq(err2, merge.CROSS_PROJECT_ERR)

      local m3, err3 = merge.merge_threads({
        source_refs = { { thread_id = ta1.id }, { thread_id = ta2.id } },
        create_managed = { source_root = repo_b, name = "bad-cross-wt", silent = true },
        skip_pi_summary = true,
        open_tab = false,
      })
      helpers.assert_eq(m3, nil)
      helpers.assert_eq(err3, merge.CROSS_PROJECT_ERR)

      helpers.assert_eq(#thread.list(ws_a.id), 2)
      helpers.assert_eq(#thread.list(ws_b.id), 1)
      helpers.assert_eq(list_dir_sorted(ws_a.root .. "/.pide/sessions"), a_before)
      helpers.assert_eq(list_dir_sorted(ws_b.root .. "/.pide/sessions"), b_before)
    end)
  end
)

suite.run()
