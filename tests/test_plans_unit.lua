local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local config = require("pide.config")
local delivery_status = require("pide.thread.delivery_status")
local plan_doc = require("pide.thread.plan_doc")
local plan_model = require("pide.thread.plan")
local plan_patch = require("pide.thread.plan_patch")
local plan_pr_report = require("pide.thread.plan_pr_report")
local plan_steps = require("pide.thread.plan_steps")
local plan_transition = require("pide.thread.plan_transition")
local step_commit = require("pide.thread.step_commit")
local step_git = require("pide.thread.step_commit_git")
local transcript_format = require("pide.thread.transcript_format")
local util = require("pide.util")
local workspace = require("pide.workspace")

local git_tracker = helpers.track_git_spawns()
local suite = helpers.new_suite("plans_unit")

local function with_config_restore(fn)
  local saved = vim.deepcopy(config.get())
  local ok, err = pcall(fn, saved)
  helpers.finalize(ok, err, {
    {
      label = "restore config",
      fn = function()
        config.apply(saved)
      end,
    },
  })
end

local function with_stubbed_ws(ws_stub, fn)
  local orig_get = workspace.get
  local orig_ro = workspace.is_read_only
  workspace.get = function(id)
    if id == ws_stub.id then
      return ws_stub
    end
    return orig_get(id)
  end
  workspace.is_read_only = function(ws)
    if ws == ws_stub or ws == ws_stub.id then
      return ws_stub.read_only == true
    end
    return orig_ro(ws)
  end
  local ok, err = pcall(fn)
  helpers.finalize(ok, err, {
    {
      label = "restore workspace.get",
      fn = function()
        workspace.get = orig_get
        workspace.is_read_only = orig_ro
      end,
    },
  })
end

local function with_pure_baseline(fn)
  local ws_stub = {
    id = "ws-pure",
    root = util.normalize_path(helpers.REPO_ROOT),
    read_only = false,
    store = { read_only = false },
  }
  local orig_snap = step_git.snapshot_git_state
  local orig_fm = step_git.is_file_mode_tracked
  local orig_idx = step_git.read_index_entries
  local orig_state = step_git.capture_path_state
  step_git.snapshot_git_state = function()
    return {
      head_sha = "1111111111111111111111111111111111111111",
      head_ref = "refs/heads/main",
      file_mode_tracked = true,
      head_entries = {},
      index_entries = {},
      index_conflicts = {},
      entries = {},
      staged_paths = {},
    },
      nil
  end
  step_git.is_file_mode_tracked = function()
    return true
  end
  step_git.read_index_entries = function()
    return {}, {}, nil
  end
  step_git.capture_path_state = function(_, rel)
    return {
      path = rel,
      exists = true,
      type = "file",
      link_target = nil,
      size = 10,
      git_mode = "100644",
      sha256 = "abc123",
    }
  end
  local ok, err = pcall(function()
    with_stubbed_ws(ws_stub, function()
      local baseline =
        assert(step_commit.begin_step_baseline(ws_stub.id, "t-pure", "s1", { run_id = "run-self" }))
      fn(ws_stub, baseline)
    end)
  end)
  helpers.finalize(ok, err, {
    {
      label = "restore step_git stubs and reset step_commit",
      fn = function()
        step_git.snapshot_git_state = orig_snap
        step_git.is_file_mode_tracked = orig_fm
        step_git.read_index_entries = orig_idx
        step_git.capture_path_state = orig_state
        step_commit.reset()
      end,
    },
  })
end

local function make_transition_hooks(opts)
  opts = opts or {}
  local events = {}
  local persists = 0
  local hooks = {
    on_persist = function(ws_id)
      persists = persists + 1
      if opts.persist_err then
        return false, opts.persist_err
      end
      return true, ws_id
    end,
    on_event = function(ev)
      table.insert(events, ev)
    end,
    threads_in_workspace = function()
      return {}
    end,
    resolve_run_id = function()
      return nil
    end,
  }
  return hooks, events, function()
    return persists
  end
end

-- Plan model: validation, lookup, DAG, revision CAS, step history, IDs, snapshots

suite.test("plan.new_plan validates and find_item locates items across buckets", function()
  local plan = plan_model.new_plan({
    goal = "Ship plan schema",
    items = {
      { id = "a", title = "Define schema", status = "done" },
      { id = "b", title = "Wire facade", status = "pending", blocked_by = { "a" } },
    },
    loose = {
      { id = "l1", title = "Audit legacy plan", status = "pending" },
      { id = "l2", title = "Follow-up cleanup", status = "pending", blocked_by = { "a" } },
    },
  })

  local ok, err = plan_model.validate(plan)
  helpers.assert_eq(ok, true)
  helpers.assert_eq(err, nil)
  helpers.assert_eq(plan.revision, 1)
  helpers.assert_eq(plan.goal, "Ship plan schema")

  local loose_item, l_bucket, l_idx = plan_model.find_item(plan, "l2")
  helpers.assert_eq(loose_item.title, "Follow-up cleanup")
  helpers.assert_eq(l_bucket, "loose")
  helpers.assert_eq(l_idx, 2)

  local formal_item, f_bucket, f_idx = plan_model.find_item(plan, "b")
  helpers.assert_eq(formal_item.id, "b")
  helpers.assert_eq(f_bucket, "items")
  helpers.assert_eq(f_idx, 2)
  helpers.assert_eq(plan_model.find_item(plan, "missing"), nil)
end)

suite.test("plan.ready_items returns only pending items whose dependencies are done", function()
  local plan = plan_model.new_plan({
    goal = "Select unblocked work",
    items = {
      { id = "a", title = "Done dep", status = "done" },
      { id = "b", title = "Active dep", status = "in_progress", blocked_by = { "a" } },
      { id = "c", title = "Ready formal", status = "pending", blocked_by = { "a" } },
      { id = "d", title = "Blocked by active", status = "pending", blocked_by = { "b" } },
      { id = "e", title = "Dropped dep", status = "dropped" },
    },
    loose = {
      { id = "l1", title = "Ready root loose", status = "pending" },
      { id = "l2", title = "Ready dep loose", status = "pending", blocked_by = { "a" } },
      { id = "l3", title = "Blocked by dropped", status = "pending", blocked_by = { "e" } },
    },
  })

  local ready = plan_model.ready_items(plan)
  helpers.assert_eq(#ready, 3)
  helpers.assert_eq(ready[1].id, "c")
  helpers.assert_eq(ready[2].id, "l1")
  helpers.assert_eq(ready[3].id, "l2")
end)

suite.test("plan.validate allows delegated items alongside one in_progress item", function()
  local plan = plan_model.new_plan({
    goal = "Parallel execution",
    items = {
      { id = "main", title = "Coordinate", status = "in_progress" },
      {
        id = "sub1",
        title = "Worker 1",
        status = "delegated",
        run_id = "run-1",
        thread_id = "t-sub-1",
      },
    },
    loose = {
      {
        id = "sub2",
        title = "Worker 2",
        status = "delegated",
        run_id = "run-2",
        thread_id = "t-sub-2",
      },
    },
  })

  local ok, err = plan_model.validate(plan)
  helpers.assert_eq(ok, true)
  helpers.assert_eq(err, nil)
end)

suite.test("plan.validate rejects more than one in_progress item across buckets", function()
  local same_bucket = plan_model.new_plan({
    goal = "Duplicate active",
    items = {
      { id = "a", title = "First", status = "in_progress" },
      { id = "b", title = "Second", status = "in_progress" },
    },
  })
  local ok1, err1 = plan_model.validate(same_bucket)
  helpers.assert_eq(ok1, false)
  helpers.assert_contains(err1, "in_progress")

  local cross_bucket = plan_model.new_plan({
    goal = "Cross-bucket active",
    items = { { id = "a", title = "Main", status = "in_progress" } },
    loose = { { id = "l1", title = "Loose active", status = "in_progress" } },
  })
  local ok2, err2 = plan_model.validate(cross_bucket)
  helpers.assert_eq(ok2, false)
  helpers.assert_contains(err2, "in_progress")
end)

suite.test("plan.validate rejects delegated items missing or blank run_id or thread_id", function()
  local cases = {
    {
      item = { id = "d1", title = "Sub", status = "delegated", thread_id = "t-1" },
      want = "run_id",
    },
    {
      item = { id = "d1", title = "Sub", status = "delegated", run_id = "  ", thread_id = "t-1" },
      want = "run_id",
    },
    {
      item = { id = "d1", title = "Sub", status = "delegated", run_id = "r-1" },
      want = "thread_id",
    },
    {
      item = { id = "d1", title = "Sub", status = "delegated", run_id = "r-1", thread_id = "" },
      want = "thread_id",
    },
  }
  for _, c in ipairs(cases) do
    local ok, err = plan_model.validate(plan_model.new_plan({ goal = "G", items = { c.item } }))
    helpers.assert_eq(ok, false)
    helpers.assert_contains(err, c.want)
  end
end)

suite.test("plan.validate rejects duplicate item ids within or across buckets", function()
  local dup_items = plan_model.new_plan({
    goal = "Dup in items",
    items = {
      { id = "x", title = "One", status = "pending" },
      { id = "x", title = "Two", status = "pending" },
    },
  })
  local ok1, err1 = plan_model.validate(dup_items)
  helpers.assert_eq(ok1, false)
  helpers.assert_contains(err1, "duplicate")

  local dup_cross = plan_model.new_plan({
    goal = "Dup cross bucket",
    items = { { id = "x", title = "In items", status = "pending" } },
    loose = { { id = "x", title = "In loose", status = "pending" } },
  })
  local ok2, err2 = plan_model.validate(dup_cross)
  helpers.assert_eq(ok2, false)
  helpers.assert_contains(err2, "duplicate")
end)

suite.test("plan.validate rejects unknown and self-referencing blocked_by entries", function()
  local unknown = plan_model.new_plan({
    goal = "Unknown dep",
    items = { { id = "a", title = "Task A", status = "pending", blocked_by = { "ghost" } } },
  })
  local ok1, err1 = plan_model.validate(unknown)
  helpers.assert_eq(ok1, false)
  helpers.assert_contains(err1, "unknown blocked_by")

  local self_dep = plan_model.new_plan({
    goal = "Self dep",
    items = { { id = "a", title = "Task A", status = "pending", blocked_by = { "a" } } },
  })
  local ok2, err2 = plan_model.validate(self_dep)
  helpers.assert_eq(ok2, false)
  helpers.assert_contains(err2, "itself")
end)

suite.test("plan.validate rejects blocked_by cycles while allowing diamond DAGs", function()
  local two_cycle = plan_model.new_plan({
    goal = "2-cycle",
    items = {
      { id = "a", title = "A", status = "pending", blocked_by = { "b" } },
      { id = "b", title = "B", status = "pending", blocked_by = { "a" } },
    },
  })
  local ok1, err1 = plan_model.validate(two_cycle)
  helpers.assert_eq(ok1, false)
  helpers.assert_contains(err1, "cycle")

  local multi_cycle = plan_model.new_plan({
    goal = "3-cycle across loose",
    items = {
      { id = "a", title = "A", status = "pending", blocked_by = { "b" } },
      { id = "b", title = "B", status = "pending", blocked_by = { "c" } },
    },
    loose = { { id = "c", title = "C", status = "pending", blocked_by = { "a" } } },
  })
  local ok2, err2 = plan_model.validate(multi_cycle)
  helpers.assert_eq(ok2, false)
  helpers.assert_contains(err2, "cycle")

  local diamond = plan_model.new_plan({
    goal = "Diamond DAG",
    items = {
      { id = "d", title = "Root", status = "done" },
      { id = "b", title = "Left", status = "pending", blocked_by = { "d" } },
      { id = "c", title = "Right", status = "pending", blocked_by = { "d" } },
      { id = "a", title = "Join", status = "pending", blocked_by = { "b", "c" } },
    },
  })
  local ok3, err3 = plan_model.validate(diamond)
  helpers.assert_eq(ok3, true)
  helpers.assert_eq(err3, nil)
end)

suite.test("plan.validate rejects invalid status, revision, goal, and loose container", function()
  local bad_status = plan_model.new_plan({
    goal = "Bad status",
    items = { { id = "a", title = "Task", status = "running" } },
  })
  local ok1, err1 = plan_model.validate(bad_status)
  helpers.assert_eq(ok1, false)
  helpers.assert_contains(err1, "invalid status")

  for _, rev in ipairs({ 0, -2, 1.5, "1" }) do
    local ok, err = plan_model.validate({
      revision = rev,
      goal = "Bad rev",
      items = {},
      loose = {},
      updated_at = 0,
    })
    helpers.assert_eq(ok, false)
    helpers.assert_contains(err, "revision")
  end

  local ok_goal, err_goal = plan_model.validate({
    revision = 1,
    goal = 42,
    items = {},
    loose = {},
  })
  helpers.assert_eq(ok_goal, false)
  helpers.assert_contains(err_goal, "goal")

  local ok_loose, err_loose = plan_model.validate({
    revision = 1,
    goal = "G",
    items = {},
    loose = "not-a-list",
  })
  helpers.assert_eq(ok_loose, false)
  helpers.assert_contains(err_loose, "loose")
end)

suite.test("plan.normalize converts legacy list and object shapes into valid plans", function()
  local from_strings = assert(plan_model.normalize({ "first step", "second step" }))
  helpers.assert_eq(plan_model.validate(from_strings), true)
  helpers.assert_eq(#from_strings.items, 2)
  helpers.assert_eq(from_strings.items[1].title, "first step")

  local from_legacy_obj = assert(plan_model.normalize({
    title = "Plan A",
    steps = { "step 1", { title = "step 2", done = true } },
  }))
  helpers.assert_eq(plan_model.validate(from_legacy_obj), true)
  helpers.assert_eq(from_legacy_obj.goal, "Plan A")
  helpers.assert_eq(#from_legacy_obj.items, 2)
  helpers.assert_eq(from_legacy_obj.items[2].status, "done")
end)

suite.test("plan.prepare_update enforces monotonic revisions and CAS conflicts", function()
  local p1 = assert(plan_model.prepare_update(
    nil,
    plan_model.new_plan({
      goal = "v1",
      items = { { id = "a", title = "Step A", status = "pending" } },
    })
  ))
  helpers.assert_eq(p1.revision, 1)

  local next_cand = plan_model.clone(p1)
  next_cand.goal = "v2"
  local p2 = assert(plan_model.prepare_update(p1, next_cand))
  helpers.assert_eq(p2.revision, 2)

  local stale, stale_err = plan_model.prepare_update(p2, p1)
  helpers.assert_eq(stale, nil)
  helpers.assert_contains(stale_err, "non-monotonic")

  local cas_fail, cas_err = plan_model.prepare_update(p2, p2, { expected_revision = 1 })
  helpers.assert_eq(cas_fail, nil)
  helpers.assert_contains(cas_err, "conflict")

  local p3 = assert(plan_model.prepare_update(p2, p2, { expected_revision = 2 }))
  helpers.assert_eq(p3.revision, 3)
end)

suite.test("plan.prepare_update upgrades legacy plans with matching CAS revision", function()
  local legacy_obj = { title = "Legacy Goal", steps = { "first step", "second step" } }
  local normalized = assert(plan_model.normalize(legacy_obj))

  local conflict, conflict_err =
    plan_model.prepare_update(legacy_obj, normalized, { expected_revision = 0 })
  helpers.assert_eq(conflict, nil)
  helpers.assert_contains(conflict_err, "conflict")

  normalized.items[1].status = "done"
  local upgraded =
    assert(plan_model.prepare_update(legacy_obj, normalized, { expected_revision = 1 }))
  helpers.assert_eq(upgraded.revision, 2)
  helpers.assert_eq(upgraded.items[1].status, "done")

  local legacy_list = { "alpha", { title = "beta", done = true } }
  local norm_list = assert(plan_model.normalize(legacy_list))
  norm_list.goal = "Upgraded list"
  local upgraded_list =
    assert(plan_model.prepare_update(legacy_list, norm_list, { expected_revision = 1 }))
  helpers.assert_eq(upgraded_list.revision, 2)
  helpers.assert_eq(upgraded_list.goal, "Upgraded list")
end)

suite.test("plan.prepare_update rejects mutating or dropping historical steps", function()
  local base = plan_model.new_plan({
    goal = "Protect history",
    items = {
      {
        id = "s1",
        title = "Tracked",
        status = "in_progress",
        steps = {
          { revision = 1, status = "done", brief = "First", summary = "Orig" },
          { revision = 2, status = "running", brief = "Second" },
        },
      },
    },
  })

  local mutated = plan_model.clone(base)
  mutated.items[1].steps[1].summary = "Tampered"
  local r1, e1 = plan_model.prepare_update(base, mutated)
  helpers.assert_eq(r1, nil)
  helpers.assert_contains(e1, "historical")

  local dropped = plan_model.clone(base)
  dropped.items[1].steps = { vim.deepcopy(base.items[1].steps[2]) }
  local r2, e2 = plan_model.prepare_update(base, dropped)
  helpers.assert_eq(r2, nil)
  helpers.assert_contains(e2, "historical")

  local mut_append = plan_model.clone(base)
  mut_append.items[1].steps[2].brief = "Tampered rev 2"
  table.insert(mut_append.items[1].steps, { revision = 3, status = "pending", brief = "Third" })
  local r3, e3 = plan_model.prepare_update(base, mut_append)
  helpers.assert_eq(r3, nil)
  helpers.assert_contains(e3, "historical")
end)

suite.test("plan.prepare_update allows appending step revisions and guards finalized", function()
  local base = plan_model.new_plan({
    goal = "Append history",
    items = {
      {
        id = "s1",
        title = "Tracked",
        status = "in_progress",
        steps = { { revision = 1, status = "done", brief = "First" } },
      },
    },
  })

  local appended = plan_model.clone(base)
  table.insert(appended.items[1].steps, { revision = 2, status = "done", brief = "Second" })
  local saved = assert(plan_model.prepare_update(base, appended))
  helpers.assert_eq(saved.revision, 2)
  helpers.assert_eq(#saved.items[1].steps, 2)
  helpers.assert_eq(saved.items[1].steps[2].brief, "Second")

  local reopen_inplace = plan_model.clone(saved)
  reopen_inplace.items[1].steps[2].status = "running"
  local fail_res, fail_err = plan_model.prepare_update(saved, reopen_inplace)
  helpers.assert_eq(fail_res, nil)
  helpers.assert_contains(fail_err, "finalized")
  helpers.assert_eq(plan_model.classify_validation_error(fail_err), "invalid_step_history")
end)

suite.test("plan.next_item_id scans gaps across both items and loose buckets", function()
  local plan = plan_model.new_plan({
    goal = "Gap IDs",
    items = {
      { id = "p1", title = "Formal 1", status = "done" },
      { id = "p3", title = "Formal 3", status = "pending" },
    },
    loose = {
      { id = "p2", title = "Loose holding p2", status = "pending" },
      { id = "l1", title = "Loose 1", status = "pending" },
      { id = "l3", title = "Loose 3", status = "pending" },
    },
  })

  helpers.assert_eq(plan_model.next_item_id(plan, { loose = false }), "p4")
  helpers.assert_eq(plan_model.next_item_id(plan, { loose = true }), "l2")
  helpers.assert_eq(plan_model.next_item_id(plan, "x"), "x1")
  helpers.assert_eq(plan_model.next_item_id(nil), "p1")
end)

suite.test(
  "plan.format_snapshot and attach_snapshot format prompt header and skip slash",
  function()
    local plan = plan_model.new_plan({
      revision = 3,
      goal = "Snapshot goal",
      items = { { id = "p1", title = "Initial step", status = "in_progress" } },
      loose = { { id = "l1", title = "Loose check", status = "pending", blocked_by = { "p1" } } },
    })

    local snap = assert(plan_model.format_snapshot(plan))
    helpers.assert_contains(snap, "[Plan rev=3]")
    helpers.assert_contains(snap, "Goal: Snapshot goal")
    helpers.assert_contains(snap, "- [~] p1: Initial step")
    helpers.assert_contains(snap, '"expected_revision":3')
    helpers.assert_eq(snap:find("\n\n", 1, true), nil)

    local attached = plan_model.attach_snapshot(plan, "run check")
    helpers.assert_contains(attached, "[Plan rev=3]\n")
    helpers.assert_contains(attached, "\n\nrun check")
    helpers.assert_eq(plan_model.attach_snapshot(plan, "/help"), "/help")
  end
)

suite.test("transcript_format renders structured and legacy plans cleanly", function()
  local structured = plan_model.new_plan({
    goal = "Render cleanly",
    items = {
      { id = "a", title = "Done item", status = "done" },
      { id = "b", title = "Active item", status = "in_progress" },
    },
    loose = { { id = "l1", title = "Loose item", status = "pending" } },
  })
  local rendered = table.concat(
    transcript_format.render_thread_lines({
      id = "t-render",
      title = "Render",
      plan = structured,
      messages = {},
    }),
    "\n"
  )
  helpers.assert_contains(rendered, "## Plan")
  helpers.assert_contains(rendered, "Goal: Render cleanly")
  helpers.assert_contains(rendered, "- [x] Done item")
  helpers.assert_contains(rendered, "- [~] Active item")
  helpers.assert_contains(rendered, "### Loose")
  helpers.assert_contains(rendered, "- [ ] Loose item")

  local empty = table.concat(transcript_format.format_plan_lines(nil, { detailed = true }), "\n")
  helpers.assert_contains(empty, "(no plan yet)")
  helpers.assert_eq(empty:find("press g", 1, true), nil)

  local legacy = table.concat(
    transcript_format.render_thread_lines({
      id = "t-legacy",
      title = "Legacy",
      plan = { title = "Legacy Plan", steps = { "legacy step" } },
      messages = {},
    }),
    "\n"
  )
  helpers.assert_contains(legacy, "Goal: Legacy Plan")
  helpers.assert_contains(legacy, "- [ ] legacy step")
end)

-- Plan patch: extract, parse, apply, reject, format

suite.test(
  "plan_patch.parse_plan_patch extracts valid fences and ignores non-patch blocks",
  function()
    local no_patch, no_err = plan_patch.parse_plan_patch('Plain reply\n```json\n{"a":1}\n```')
    helpers.assert_eq(no_patch, nil)
    helpers.assert_eq(no_err, nil)

    local nested = table.concat({
      "````markdown",
      "```json pide-plan-patch",
      '{"expected_revision": 1, "ops": []}',
      "```",
      "````",
    }, "\n")
    local n_patch, n_err = plan_patch.parse_plan_patch(nested)
    helpers.assert_eq(n_patch, nil)
    helpers.assert_eq(n_err, nil)

    local tagged = "Updated:\r\n```json pide-plan-patch\r\n"
      .. '{"expected_revision": 1, "ops": [{"op": "set_goal", "goal": "Ship patch"}]}\r\n```'
    local p1, e1 = plan_patch.parse_plan_patch(tagged)
    helpers.assert_eq(e1, nil)
    helpers.assert_eq(p1.expected_revision, 1)
    helpers.assert_eq(p1.ops[1].op, "set_goal")

    local after_inline = "```foo```\n```pide-plan-patch\n"
      .. '{"expected_revision": 3, "ops": [{"op": "set_goal", "goal": "After inline"}]}\n```'
    local p2, e2 = plan_patch.parse_plan_patch(after_inline)
    helpers.assert_eq(e2, nil)
    helpers.assert_eq(p2.expected_revision, 3)
    helpers.assert_eq(p2.ops[1].goal, "After inline")
  end
)

suite.test(
  "plan_patch.parse_plan_patch rejects duplicate, empty, invalid, and unclosed blocks",
  function()
    local one = '```pide-plan-patch\n{"expected_revision":1,"ops":[]}\n```'
    local p_dup, e_dup = plan_patch.parse_plan_patch(one .. "\n\n" .. one)
    helpers.assert_eq(p_dup, nil)
    helpers.assert_eq(e_dup.code, "multiple_plan_patches")

    local p_json, e_json =
      plan_patch.parse_plan_patch("```json pide-plan-patch\n{not valid json}\n```")
    helpers.assert_eq(p_json, nil)
    helpers.assert_eq(e_json.code, "invalid_patch_json")

    local p_unclosed, e_unclosed =
      plan_patch.parse_plan_patch('```json pide-plan-patch\n{"expected_revision": 1}')
    helpers.assert_eq(p_unclosed, nil)
    helpers.assert_eq(e_unclosed.code, "invalid_patch_json")

    local p_empty, e_empty = plan_patch.parse_plan_patch("```pide-plan-patch\n   \n```")
    helpers.assert_eq(p_empty, nil)
    helpers.assert_eq(e_empty.code, "invalid_patch_json")
  end
)

suite.test(
  "plan_patch.prepare_apply creates from rev 0 and applies all patch ops atomically",
  function()
    local init = plan_patch.prepare_apply(nil, {
      expected_revision = 0,
      ops = {
        { op = "set_goal", goal = "Initial patch goal" },
        { op = "add_item", item = { id = "p1", title = "Step one", completion = "done 1" } },
        { op = "add_item", item = { id = "p2", title = "Step two", blocked_by = { "p1" } } },
        { op = "add_item", item = { title = "Loose note" }, loose = true },
      },
    }, { updated_at = 100 })
    helpers.assert_eq(init.ok, true)
    helpers.assert_eq(init.revision, 1)
    helpers.assert_eq(init.plan.loose[1].id, "l1")

    local res2 = plan_patch.prepare_apply(init.plan, {
      expected_revision = 1,
      ops = {
        { op = "set_goal", goal = "Updated patch goal" },
        { op = "set_status", id = "p1", status = "done" },
        { op = "update_item", id = "p2", set = { title = "Step two v2", status = "in_progress" } },
        { op = "add_item", item = { id = "p3", title = "Step three" } },
        { op = "set_blocked_by", id = "p3", blocked_by = { "p2" } },
        { op = "reorder", ids = { "p3", "p2", "p1" } },
        { op = "remove_item", id = "l1" },
      },
    }, { updated_at = 200 })
    helpers.assert_eq(res2.ok, true)
    helpers.assert_eq(res2.previous_revision, 1)
    helpers.assert_eq(res2.revision, 2)
    helpers.assert_eq(res2.plan.goal, "Updated patch goal")
    helpers.assert_eq(#res2.plan.loose, 0)
    helpers.assert_eq(
      { res2.plan.items[1].id, res2.plan.items[2].id, res2.plan.items[3].id },
      { "p3", "p2", "p1" }
    )
    helpers.assert_eq(res2.plan.items[2].title, "Step two v2")
    helpers.assert_eq(res2.plan.items[1].blocked_by, { "p2" })
  end
)

suite.test("plan_patch.prepare_apply rejects malformed patch fields and unknown ops", function()
  local base = plan_model.new_plan({
    goal = "Original",
    items = { { id = "a", title = "Task A", status = "in_progress" } },
  })
  local cases = {
    { patch = { ops = { { op = "set_goal", goal = "X" } } }, code = "invalid_patch" },
    { patch = { expected_revision = 1, ops = {} }, code = "invalid_patch" },
    {
      patch = {
        expected_revision = 1,
        auto_commit = true,
        ops = { { op = "set_goal", goal = "X" } },
      },
      code = "invalid_patch",
    },
    {
      patch = { expected_revision = 0, ops = { { op = "set_goal", goal = "Stale" } } },
      code = "revision_conflict",
    },
    {
      patch = { expected_revision = 1, ops = { { op = "teleport", id = "a" } } },
      code = "unknown_op",
    },
    {
      patch = {
        expected_revision = 1,
        ops = { { op = "update_item", id = "missing", set = { title = "X" } } },
      },
      code = "unknown_item",
    },
    {
      patch = {
        expected_revision = 1,
        ops = { { op = "set_status", id = "a", status = "running" } },
      },
      code = "invalid_status",
    },
  }
  for _, c in ipairs(cases) do
    helpers.assert_eq(plan_patch.prepare_apply(base, c.patch).code, c.code)
  end
end)

suite.test("plan_patch.prepare_apply rejects DAG, in_progress, and delegated violations", function()
  local base = plan_model.new_plan({
    goal = "Original",
    items = {
      { id = "a", title = "Task A", status = "in_progress" },
      { id = "b", title = "Task B", status = "pending", blocked_by = { "a" } },
    },
  })
  local cases = {
    {
      op = { op = "set_blocked_by", id = "b", blocked_by = { "ghost" } },
      code = "unknown_blocked_by",
    },
    {
      op = { op = "set_blocked_by", id = "b", blocked_by = { "b" } },
      code = "invalid_blocked_by_cycle",
    },
    {
      op = { op = "set_blocked_by", id = "a", blocked_by = { "b" } },
      code = "invalid_blocked_by_cycle",
    },
    { op = { op = "set_status", id = "b", status = "in_progress" }, code = "multiple_in_progress" },
    { op = { op = "set_status", id = "b", status = "delegated" }, code = "invalid_delegated_item" },
  }
  for _, c in ipairs(cases) do
    helpers.assert_eq(
      plan_patch.prepare_apply(base, { expected_revision = 1, ops = { c.op } }).code,
      c.code
    )
  end
  helpers.assert_contains(
    plan_patch.format_rejection_text({
      code = "revision_conflict",
      expected_revision = 1,
      current_revision = 3,
    }),
    "expected revision 1, current revision is 3"
  )
end)

-- Plan steps: record, reopen, delegate, pure nudge routing, dispatch restore

suite.test("plan_steps.prepare_record appends, merges fields, and protects history", function()
  local p1 = plan_model.new_plan({
    goal = "Track execution",
    items = {
      { id = "s1", title = "Step 1", completion = "all green", status = "in_progress" },
    },
  })

  local p2, s_run = assert(plan_steps.prepare_record(p1, "s1", {
    status = "running",
    owner = "t-1",
    brief = "Initial brief",
    started_at = 1000,
  }, { expected_revision = 1, now = 1000 }))
  helpers.assert_eq(s_run.revision, 1)
  helpers.assert_eq(s_run.completion, "all green")

  local p3, s_done = assert(plan_steps.prepare_record(p2, "s1", {
    status = "done",
    summary = "Finished",
    verification = { command = "make test", result = "ok", ok = true },
    refs = { files = { "app.lua" }, commits = { "abc1234" } },
    review = { review_run_id = "rev-1", status = "approved" },
    ended_at = 1200,
  }, { item_status = "done", expected_revision = 2, now = 1200 }))
  helpers.assert_eq(p3.revision, 3)
  helpers.assert_eq(s_done.brief, "Initial brief")
  helpers.assert_eq(s_done.verification.ok, true)
  helpers.assert_eq(s_done.review.status, "approved")

  local bad, _, bad_err = plan_steps.prepare_record(p3, "s1", { status = "running" })
  helpers.assert_eq(bad, nil)
  helpers.assert_contains(bad_err, "reopen")

  local gap, _, gap_err = plan_steps.prepare_record(p3, "s1", { revision = 3, status = "pending" })
  helpers.assert_eq(gap, nil)
  helpers.assert_contains(gap_err, "contiguous")
end)

suite.test("plan_steps.prepare_reopen appends revision without mutating history", function()
  local rev1_step = {
    revision = 1,
    status = "done",
    owner = "run-1",
    brief = "Initial pass",
    summary = "Implemented v1",
    refs = { files = { "app.lua" }, commits = { "1111111" } },
    review = { review_run_id = "rev-1", status = "changes_requested" },
  }
  local p1 = plan_model.new_plan({
    goal = "Preserve step history",
    items = {
      {
        id = "s1",
        title = "Ship",
        completion = "approved",
        status = "done",
        steps = { rev1_step },
      },
    },
  })

  local p2, rev2 = assert(plan_steps.prepare_reopen(p1, "s1", {
    status = "running",
    owner = "run-2",
    brief = "Address review findings",
    started_at = 300,
    now = 300,
  }))
  helpers.assert_eq(rev2.revision, 2)
  helpers.assert_eq(rev2.status, "running")
  helpers.assert_eq(rev2.completion, "approved")
  helpers.assert_eq(rev2.summary, nil)
  helpers.assert_eq(rev2.review, nil)
  helpers.assert_eq(plan_model.find_item(p2, "s1").status, "pending")

  local steps = assert(plan_steps.get_steps(p2, "s1"))
  helpers.assert_eq(#steps, 2)
  helpers.assert_eq(steps[1], p1.items[1].steps[1])

  local hist_res, _, hist_err =
    plan_steps.prepare_record(p2, "s1", { revision = 1, summary = "edit" })
  helpers.assert_eq(hist_res, nil)
  helpers.assert_contains(hist_err, "historical")
end)

suite.test("plan_steps.prepare_delegate sets delegated fields and rejects blank ids", function()
  local p1 = plan_model.new_plan({
    goal = "Delegate",
    items = { { id = "p1", title = "Task", status = "pending" } },
  })

  local bad_run, _, run_err = plan_steps.prepare_delegate(p1, "p1", "  ", "t-1")
  helpers.assert_eq(bad_run, nil)
  helpers.assert_contains(run_err, "run_id")

  local bad_th, _, th_err = plan_steps.prepare_delegate(p1, "p1", "run-1", "")
  helpers.assert_eq(bad_th, nil)
  helpers.assert_contains(th_err, "thread_id")

  local p2, item = assert(plan_steps.prepare_delegate(p1, "p1", "run-9", "t-sub-9", { now = 50 }))
  helpers.assert_eq(p2.revision, 2)
  helpers.assert_eq(item.status, "delegated")
  helpers.assert_eq(item.run_id, "run-9")
  helpers.assert_eq(item.thread_id, "t-sub-9")
end)

suite.test("plan_steps.route_nudge routes idle to prompt and running to follow_up", function()
  local plan = plan_model.new_plan({
    goal = "Deliver nudge routing",
    items = {
      {
        id = "p1",
        title = "Implement nudge",
        completion = "all states routed",
        status = "in_progress",
        steps = {
          { revision = 1, status = "running", brief = "Wire router", summary = "Halfway" },
        },
      },
    },
  })
  local calls = {}
  local function fake_send(payload, send_opts)
    table.insert(calls, { payload = payload, mode = send_opts.mode })
    return {
      immediate = send_opts.mode == "prompt",
      delivery_id = payload.delivery_id,
      accepted = true,
    },
      nil
  end

  local idle_th = { id = "t-1", ws_id = "ws-1", status = "idle" }
  local r1 = assert(plan_steps.route_nudge(idle_th, plan, { reason = "resume" }, fake_send))
  helpers.assert_eq(r1.action, "sent")
  helpers.assert_eq(r1.mode, "prompt")
  helpers.assert_contains(r1.prompt, "[Plan rev=1] Goal: Deliver nudge routing")
  helpers.assert_contains(r1.prompt, "Brief: Wire router")
  helpers.assert_contains(r1.prompt, "Summary: Halfway")

  local run_th = { id = "t-2", ws_id = "ws-1", status = "running" }
  local r2 = assert(plan_steps.route_nudge(run_th, plan, {}, fake_send))
  helpers.assert_eq(r2.action, "queued_follow_up")
  helpers.assert_eq(r2.mode, "follow_up")
  helpers.assert_eq(#calls, 2)
end)

suite.test("plan_steps.route_nudge skips blocked states and rejects invalid targets", function()
  local plan = plan_model.new_plan({
    goal = "Validate targets",
    items = {
      { id = "p1", title = "Done", status = "done" },
      { id = "p2", title = "Open", status = "pending" },
    },
  })
  local sent_calls = 0
  local function never_send()
    sent_calls = sent_calls + 1
    return { accepted = true }, nil
  end

  local r_steer, e_steer = plan_steps.route_nudge({ id = "t1", status = "idle" }, plan, {
    steer = true,
  }, never_send)
  helpers.assert_eq(r_steer, nil)
  helpers.assert_contains(e_steer, "steer")

  local r_closed, e_closed = plan_steps.route_nudge({ id = "t1", status = "idle" }, plan, {
    item_id = "p1",
  }, never_send)
  helpers.assert_eq(r_closed, nil)
  helpers.assert_contains(e_closed, "closed")

  local r_ni =
    assert(plan_steps.route_nudge({ id = "t1", status = "needs_input" }, plan, {}, never_send))
  helpers.assert_eq(r_ni.action, "skipped")
  helpers.assert_eq(r_ni.reason, "needs_input")

  local r_fail =
    assert(plan_steps.route_nudge({ id = "t1", status = "failed" }, plan, {}, never_send))
  helpers.assert_eq(r_fail.action, "skipped")
  helpers.assert_eq(r_fail.reason, "failed")

  local all_done = plan_model.new_plan({
    goal = "Done",
    items = { { id = "d1", title = "Done", status = "done" } },
  })
  local r_none =
    assert(plan_steps.route_nudge({ id = "t1", status = "idle" }, all_done, {}, never_send))
  helpers.assert_eq(r_none.reason, "no_actionable_item")
  helpers.assert_eq(sent_calls, 0)
end)

suite.test("plan_steps.normalize_dispatches marks in-flight unknown on restore", function()
  local restored = plan_steps.normalize_dispatches({
    { item_id = "p1", plan_revision = 1, status = "withdrawn", delivery_id = "d-1" },
    { item_id = "p1", plan_revision = 2, status = "queued", delivery_id = "d-2" },
    { item_id = "bad" },
  }, { restored = true })

  helpers.assert_eq(#restored, 2)
  helpers.assert_eq(restored[1].status, "withdrawn")
  helpers.assert_eq(restored[2].status, "unknown")
  helpers.assert_eq(restored[2].reason, "interrupted_after_restart")
end)

suite.test("delivery_status guards terminal states against late callbacks", function()
  local late_events = {
    { outcome = "accepted", lane = "follow_up" },
    { outcome = "consumed" },
    { outcome = "handled" },
    { outcome = "withdrawn", reason = "late" },
    { outcome = "rejected", reason = "late" },
    { outcome = "failed", reason = "late" },
  }
  local terminals = { "consumed", "handled", "withdrawn", "drained", "rejected", "failed" }
  for _, terminal in ipairs(terminals) do
    for _, ev in ipairs(late_events) do
      helpers.assert_eq(delivery_status.transition_delivery_status(terminal, ev), nil)
    end
  end
end)

suite.test("delivery_status transitions unknown and queued replay outcomes accurately", function()
  local c = assert(delivery_status.transition_delivery_status("unknown", { outcome = "consumed" }))
  helpers.assert_eq(c.status, "consumed")
  helpers.assert_eq(not c.rollback, true)

  local h = assert(delivery_status.transition_delivery_status("unknown", { outcome = "handled" }))
  helpers.assert_eq(h.status, "handled")
  helpers.assert_eq(not h.rollback, true)

  local w = assert(delivery_status.transition_delivery_status("unknown", {
    outcome = "withdrawn",
    reason = "confirmed withdraw",
  }))
  helpers.assert_eq(w.status, "withdrawn")
  helpers.assert_eq(w.reason, "confirmed withdraw")
  helpers.assert_eq(w.rollback, true)

  local f = assert(delivery_status.transition_delivery_status("queued", {
    outcome = "replay_failed",
    reason = "broken pipe",
  }))
  helpers.assert_eq(f.status, "failed")
  helpers.assert_eq(f.reason, "broken pipe")
  helpers.assert_eq(f.rollback, true)
end)

-- Plan doc Markdown rendering and path helpers

suite.test("plan_doc path helpers sanitize thread IDs and build relative paths", function()
  helpers.assert_eq(plan_doc.doc_filename("t-1/bad:id"), "t-1_bad_id.md")
  helpers.assert_eq(plan_doc.rel_path("t-42"), ".pide/plans/t-42.md")
  helpers.assert_eq(plan_doc.store_rel_path("t-42"), "plans/t-42.md")
  helpers.assert_eq(
    plan_doc.abs_path({ root = "/ws/demo" }, "t-42"),
    "/ws/demo/.pide/plans/t-42.md"
  )
end)

suite.test(
  "plan_doc.render formats goal, items, steps, loose items, and revision history",
  function()
    local plan = plan_model.new_plan({
      revision = 2,
      goal = "Deliver plan docs",
      items = {
        {
          id = "p1",
          title = "Generate markdown",
          status = "done",
          steps = { { revision = 1, status = "done", summary = "Rendered file" } },
        },
      },
      loose = { { id = "l1", title = "Loose polish", status = "pending" } },
    })
    local md = plan_doc.render(
      { id = "t-doc", title = "DocThread" },
      plan,
      { { revision = 1, doc_hash = "deadbeef" } }
    )

    helpers.assert_contains(md, "# Plan: DocThread")
    helpers.assert_contains(md, "- Thread: `t-doc`")
    helpers.assert_contains(md, "- Revision: 2")
    helpers.assert_contains(md, "Deliver plan docs")
    helpers.assert_contains(md, "- [x] [p1] Generate markdown")
    helpers.assert_contains(md, "  - step rev 1 [done]: Rendered file")
    helpers.assert_contains(md, "## Loose Items")
    helpers.assert_contains(md, "## Revision History")
    helpers.assert_contains(md, "- rev 1: `deadbeef`")
  end
)

-- Plan PR report aggregation & Markdown formatting

suite.test("plan_pr_report.is_plan_complete checks all formal and loose items", function()
  helpers.assert_eq(plan_pr_report.is_plan_complete(nil), false)
  helpers.assert_eq(plan_pr_report.is_plan_complete(plan_model.new_plan({ goal = "Empty" })), false)
  helpers.assert_eq(
    plan_pr_report.is_plan_complete(plan_model.new_plan({
      goal = "Partial",
      items = { { id = "a", title = "A", status = "done" } },
      loose = { { id = "l1", title = "L", status = "pending" } },
    })),
    false
  )
  helpers.assert_eq(
    plan_pr_report.is_plan_complete(plan_model.new_plan({
      goal = "Complete",
      items = { { id = "a", title = "A", status = "done" } },
      loose = { { id = "l1", title = "L", status = "dropped" } },
    })),
    true
  )
end)

suite.test("plan_pr_report.build formats summary, changes, tests, and history", function()
  local s1_steps = {
    {
      revision = 1,
      status = "done",
      summary = "Initial pass",
      refs = { files = { "a.lua" }, commits = { "1111111aaaa" } },
    },
    {
      revision = 2,
      status = "done",
      summary = "Reopened pass",
      verification = { command = "make test", result = "passed", ok = true },
      refs = { files = { "b.lua" }, commits = { "2222222bbbb" } },
    },
  }
  local th = {
    id = "t-rep",
    plan = plan_model.new_plan({
      revision = 4,
      goal = "Ship step commit pipeline",
      items = {
        { id = "s1", title = "Core feature", status = "done", steps = s1_steps },
      },
    }),
    step_commits = {
      { step_id = "s1", step_revision = 1, sha = "1111111aaaa", files = { "a.lua" } },
      { step_id = "s1", step_revision = 2, sha = "2222222bbbb", files = { "b.lua" } },
    },
  }

  local report = assert(plan_pr_report.build(th, { require_complete = true }))
  helpers.assert_eq(report.completed, true)
  helpers.assert_eq(report.changed_files, { "a.lua", "b.lua" })
  helpers.assert_eq(report.step_deltas[1].commits[1].sha, "2222222bbbb")
  helpers.assert_eq(report.step_deltas[1].historical_commits[1].sha, "1111111aaaa")
  helpers.assert_contains(report.summary, "Ship step commit pipeline")
  helpers.assert_contains(report.changes, "`a.lua`")
  helpers.assert_contains(report.tests, "`make test` (passed): passed")
  helpers.assert_contains(report.markdown, "## Summary")
  helpers.assert_contains(report.markdown, "## Changes")
  helpers.assert_contains(report.markdown, "## Testing")
end)

suite.test("plan_pr_report.build rejects incomplete plan when require_complete is true", function()
  local th = {
    id = "t-inc",
    plan = plan_model.new_plan({
      goal = "Half done",
      items = {
        { id = "s1", title = "Done", status = "done" },
        { id = "s2", title = "Pending", status = "pending" },
      },
    }),
  }

  local req, req_err = plan_pr_report.build(th, { require_complete = true })
  helpers.assert_eq(req, nil)
  helpers.assert_contains(req_err, "s2")

  local partial = assert(plan_pr_report.build(th))
  helpers.assert_eq(partial.completed, false)
  helpers.assert_eq(partial.counts.done, 1)
  helpers.assert_eq(partial.counts.incomplete, 1)
end)

-- Plan transition engine (pure in-memory with stubbed hooks)

suite.test("plan_transition.execute handles idempotent no-op without persist or events", function()
  local p1 = plan_model.new_plan({
    goal = "Stable",
    items = { { id = "s1", title = "Step 1", status = "done" } },
  })
  local th = { id = "t-tr", ws_id = "ws-none", plan = plan_model.clone(p1) }
  local hooks, events, persist_count = make_transition_hooks()

  local res, err = plan_transition.execute(th, {
    candidate_plan = plan_model.clone(p1),
    expected_revision = 1,
    source = "set_plan",
  }, hooks)

  helpers.assert_eq(err, nil)
  helpers.assert_eq(res.ok, true)
  helpers.assert_eq(res.idempotent, true)
  helpers.assert_eq(res.changed, false)
  helpers.assert_eq(res.revision, 1)
  helpers.assert_eq(#events, 0)
  helpers.assert_eq(persist_count(), 0)
end)

suite.test("plan_transition.execute rolls back thread fields when on_persist fails", function()
  local ws_stub =
    { id = "ws-tr", root = "/fake/ws", read_only = false, store = { read_only = false } }
  local p1 = plan_model.new_plan({
    goal = "v1",
    items = { { id = "s1", title = "Step 1", status = "pending" } },
  })
  local th = { id = "t-tr", ws_id = ws_stub.id, plan = plan_model.clone(p1) }
  local hooks, events = make_transition_hooks({ persist_err = "simulated disk full" })
  local cand = plan_model.clone(p1)
  cand.items[1].status = "done"

  with_stubbed_ws(ws_stub, function()
    local res, err = plan_transition.execute(th, {
      candidate_plan = cand,
      expected_revision = 1,
      allow_auto_commit = false,
    }, hooks)
    helpers.assert_eq(res.ok, false)
    helpers.assert_eq(res.code, "persist_failed")
    helpers.assert_contains(err, "simulated disk full")
    helpers.assert_eq(th.plan.revision, 1)
    helpers.assert_eq(th.plan.items[1].status, "pending")
    helpers.assert_eq(th.plan_pr_report, nil)
    helpers.assert_eq(#events, 0)
  end)
end)

suite.test("plan_transition.execute auto-appends rev on reopen and archives PR report", function()
  local ws_stub =
    { id = "ws-tr2", root = "/fake/ws", read_only = false, store = { read_only = false } }
  local rev1 = {
    revision = 1,
    status = "done",
    review = { status = "approved" },
    refs = { commits = { "aaaa111" } },
  }
  local p1 = plan_model.new_plan({
    revision = 2,
    goal = "Reopen test",
    items = { { id = "s1", title = "Feature", status = "done", steps = { rev1 } } },
  })
  local th = {
    id = "t-tr2",
    ws_id = ws_stub.id,
    plan = plan_model.clone(p1),
    plan_pr_report = { completed = true, plan_revision = 2, step_revisions = { s1 = 1 } },
  }
  local hooks = make_transition_hooks()
  local cand = plan_model.clone(p1)
  cand.items[1].status = "in_progress"

  with_config_restore(function(saved)
    config.apply(vim.tbl_deep_extend("force", vim.deepcopy(saved), {
      plans = { auto_commit = false },
    }))
    with_stubbed_ws(ws_stub, function()
      local res = assert(plan_transition.execute(th, {
        candidate_plan = cand,
        expected_revision = 2,
      }, hooks))
      helpers.assert_eq(res.ok, true)
      helpers.assert_eq(res.reopened_steps.s1, 2)
      helpers.assert_eq(#th.plan.items[1].steps, 2)
      helpers.assert_eq(th.plan.items[1].steps[2].review, nil)
      helpers.assert_eq(th.plan_pr_report, nil)
      helpers.assert_eq(#th.plan_pr_report_history, 1)
      helpers.assert_eq(th.plan_pr_report_history[1].plan_revision, 2)
    end)
  end)
end)

-- Step commit & step_commit_git pure unit tests

suite.test("step_commit_git filters .pide paths and normalizes workspace paths", function()
  helpers.assert_eq(step_git.is_pide_rel_path(".pide"), true)
  helpers.assert_eq(step_git.is_pide_rel_path(".pide/threads.json"), true)
  helpers.assert_eq(step_git.is_pide_rel_path([[.pide\plans\t1.md]]), true)
  helpers.assert_eq(step_git.is_pide_rel_path(".pide_notes/a.lua"), false)
  helpers.assert_eq(step_git.is_pide_rel_path("src/app.lua"), false)

  local root = util.normalize_path(helpers.REPO_ROOT)
  helpers.assert_eq(step_git.normalize_workspace_rel_path(root, [[sub\a.lua]]), "sub/a.lua")
  helpers.assert_eq(step_git.normalize_workspace_rel_path(root, root .. "/app.lua"), "app.lua")
  helpers.assert_eq(step_git.normalize_workspace_rel_path(root, ".pide/threads.json"), nil)
  helpers.assert_eq(step_git.normalize_workspace_rel_path(root, "../outside.lua"), nil)
  helpers.assert_eq(step_git.normalize_workspace_rel_path(root, "bad\0path.lua"), nil)
  helpers.assert_eq(step_git.normalize_workspace_rel_path(root, "   "), nil)
end)

suite.test("step_commit_git compares index entries and path states accurately", function()
  local idx_a = { mode = "100644", oid = "aaa", stage = "0" }
  local idx_b = { mode = "100644", oid = "aaa", stage = "0" }
  local idx_c = { mode = "100755", oid = "aaa", stage = "0" }
  helpers.assert_eq(step_git.index_entries_equal(idx_a, idx_b), true)
  helpers.assert_eq(step_git.index_entries_equal(idx_a, idx_c), false)
  helpers.assert_eq(step_git.index_entries_equal(nil, nil), true)
  helpers.assert_eq(step_git.index_entries_equal(idx_a, nil), false)

  local st1 = { exists = true, type = "file", size = 10, git_mode = "100644", sha256 = "h1" }
  local st2 = { exists = true, type = "file", size = 10, git_mode = "100755", sha256 = "h1" }
  helpers.assert_eq(step_git.path_states_equal(st1, st2, true), false)
  helpers.assert_eq(step_git.path_states_equal(st1, st2, false), true)
  helpers.assert_eq(step_git.path_states_equal({ exists = false }, { exists = false }, true), true)
end)

suite.test("step_commit_git.describe_state_drift reports all post-tool drift classes", function()
  local base = { exists = true, type = "file", size = 10, git_mode = "100644", sha256 = "h1" }

  helpers.assert_contains(step_git.describe_state_drift(base, { exists = false }, true), "deleted")
  helpers.assert_contains(
    step_git.describe_state_drift({ exists = false }, base, true),
    "recreated"
  )
  helpers.assert_contains(
    step_git.describe_state_drift(base, {
      exists = true,
      type = "link",
      link_target = "other.lua",
      git_mode = "120000",
      sha256 = "h2",
    }, true),
    "file type changed"
  )
  helpers.assert_contains(
    step_git.describe_state_drift(base, {
      exists = true,
      type = "file",
      size = 10,
      git_mode = "100755",
      sha256 = "h1",
    }, true),
    "file mode changed"
  )
  helpers.assert_contains(
    step_git.describe_state_drift(base, {
      exists = true,
      type = "file",
      size = 12,
      git_mode = "100644",
      sha256 = "h2",
    }, true),
    "modified after tool"
  )
  helpers.assert_eq(step_git.describe_state_drift(base, vim.deepcopy(base), true), nil)
end)

suite.test("config rejects non-boolean plans.auto_commit and step_commit honors toggle", function()
  with_config_restore(function(saved)
    local ok_bad = pcall(config.apply, { plans = { auto_commit = "yes" } })
    helpers.assert_eq(ok_bad, false)

    config.apply(vim.tbl_deep_extend("force", vim.deepcopy(saved), {
      plans = { auto_commit = false },
    }))
    local global_off = step_commit.commit_step("ws-any", "t-1", "p1")
    helpers.assert_eq(global_off.committed, false)
    helpers.assert_eq(global_off.reason, "auto_commit_disabled")

    config.apply(vim.tbl_deep_extend("force", vim.deepcopy(saved), {
      plans = { auto_commit = true },
    }))
    local call_off = step_commit.commit_step("ws-any", "t-1", "p1", { auto_commit = false })
    helpers.assert_eq(call_off.committed, false)
    helpers.assert_eq(call_off.reason, "auto_commit_disabled")

    local unknown_ws = step_commit.commit_step("ws-missing", "t-1", "p1")
    helpers.assert_eq(unknown_ws.committed, false)
    helpers.assert_eq(unknown_ws.reason, "unknown_workspace")
  end)
end)

suite.test("step_commit baseline missing marks lifecycle works in memory", function()
  local ok, err = pcall(function()
    local rec = step_commit.mark_baseline_missing("t-m", "s1", { step_revision = 2 })
    helpers.assert_eq(rec.reason, "baseline_missing")
    helpers.assert_eq(rec.status, "needs_manual_review")
    helpers.assert_eq(step_commit.get_baseline_missing("t-m", "s1").step_revision, 2)
    helpers.assert_eq(step_commit.list_baseline_missing("t-m").s1.reason, "baseline_missing")

    step_commit.clear_baseline_missing("t-m", "s1")
    helpers.assert_eq(step_commit.get_baseline_missing("t-m", "s1"), nil)
    helpers.assert_eq(step_commit.list_baseline_missing("t-m"), {})
  end)
  helpers.finalize(ok, err, {
    { label = "reset step_commit", fn = step_commit.reset },
  })
end)

suite.test("step_commit.observe_tool_event attributes writes and flags unknown tools", function()
  with_pure_baseline(function(ws_stub)
    step_commit.observe_tool_event({
      type = "tool_execution_end",
      thread_id = "t-pure",
      tool_name = "read",
      args = { path = "app.lua" },
    })
    local b = assert(step_commit.get_baseline("t-pure", "s1"))
    helpers.assert_eq(b.unknown_write_set, false)
    helpers.assert_eq(next(b.attributed_writes), nil)

    step_commit.observe_tool_event({
      type = "tool_execution_start",
      thread_id = "t-pure",
      tool_call_id = "tc-1",
      tool_name = "write",
      args = { path = ws_stub.root .. "/src/app.lua" },
    })
    step_commit.observe_tool_event({
      type = "tool_execution_end",
      thread_id = "t-pure",
      tool_call_id = "tc-1",
      tool_name = "write",
      is_error = false,
      result = {},
    })
    helpers.assert_eq(b.attributed_writes[step_git.path_key("src/app.lua")], "src/app.lua")
    helpers.assert_eq(b.unknown_write_set, false)

    step_commit.observe_tool_event({
      type = "tool_execution_end",
      thread_id = "t-pure",
      tool_name = "bash",
    })
    helpers.assert_eq(b.unknown_write_set, true)
    helpers.assert_contains(b.unknown_write_reasons[1], "bash")
  end)
end)

suite.test("step_commit.note_workspace_actor records peers and ignores self", function()
  with_pure_baseline(function(ws_stub)
    step_commit.note_workspace_actor(ws_stub.id, "active_thread", "t-pure")
    step_commit.note_workspace_actor(ws_stub.id, "subagent_run", "run-self")
    local b = assert(step_commit.get_baseline("t-pure", "s1"))
    helpers.assert_eq(b.concurrent_actor_seen, nil)

    step_commit.note_workspace_actor(ws_stub.id, "active_thread", "t-peer")
    step_commit.note_workspace_actor(ws_stub.id, "background_task", "bg-7")
    step_commit.note_workspace_actor(ws_stub.id, "subagent_run", "run-other")
    helpers.assert_eq(#b.concurrent_actor_seen, 3)
    helpers.assert_eq(b.concurrent_actor_seen[1].reason, "active_thread")
    helpers.assert_eq(b.concurrent_actor_seen[2].reason, "background_task")
    helpers.assert_eq(b.concurrent_actor_seen[3].reason, "subagent_run")
  end)
end)

suite.test("pure unit suite spawns zero git processes", function()
  helpers.assert_eq(
    git_tracker.count(),
    0,
    "unexpected git spawns: " .. table.concat(git_tracker.lines, "; ")
  )
  git_tracker.stop()
end)

suite.run()
