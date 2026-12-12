local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local thread = require("pide.thread")
local workspace = require("pide.workspace")

local function with_workspace(prefix, fn)
  helpers.with_workspace({
    prefix = prefix or "plans",
    files = { ["app.lua"] = { "initial" } },
  }, function(ctx)
    fn(ctx.ws, ctx.repo, ctx)
  end)
end

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test("valid plan creation, loose items, find_plan_item, and ready_plan_items", function()
  local plan = thread.new_plan({
    goal = "Ship B3-0a",
    items = {
      { id = "a", title = "Define schema", status = "done" },
      { id = "b", title = "Implement validator", status = "in_progress", blocked_by = { "a" } },
      { id = "c", title = "Wire facade", status = "pending", blocked_by = { "a" } },
      { id = "d", title = "Write integration", status = "pending", blocked_by = { "b" } },
      { id = "e", title = "Old approach", status = "dropped" },
    },
    loose = {
      { id = "l1", title = "Audit legacy plan", status = "pending" },
      { id = "l2", title = "Follow-up cleanup", status = "pending", blocked_by = { "a" } },
      { id = "l3", title = "Blocked by dropped", status = "pending", blocked_by = { "e" } },
    },
  })

  local ok, err = thread.validate_plan(plan)
  assert(ok == true and err == nil, tostring(err))
  assert(plan.revision == 1 and plan.goal == "Ship B3-0a")

  local item, bucket, idx = thread.find_plan_item(plan, "l2")
  assert(item ~= nil and item.title == "Follow-up cleanup" and bucket == "loose" and idx == 2)
  local found, f_bucket, f_idx = thread.find_plan_item(plan, "c")
  assert(found ~= nil and f_bucket == "items" and f_idx == 3)
  assert(thread.find_plan_item(plan, "missing") == nil)

  local ready = thread.ready_plan_items(plan)
  assert(#ready == 3)
  assert(ready[1].id == "c" and ready[2].id == "l1" and ready[3].id == "l2")
end)

test("delegated items coexist with one main in_progress item", function()
  local plan = thread.new_plan({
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

  local ok, err = thread.validate_plan(plan)
  assert(ok == true and err == nil, tostring(err))
end)

test("rejects more than one in_progress item across items and loose", function()
  local same_bucket = thread.new_plan({
    goal = "Duplicate active",
    items = {
      { id = "a", title = "First", status = "in_progress" },
      { id = "b", title = "Second", status = "in_progress" },
    },
  })
  local ok1, err1 = thread.validate_plan(same_bucket)
  assert(ok1 == false and err1:find("in_progress", 1, true) ~= nil)

  local cross_bucket = thread.new_plan({
    goal = "Cross-bucket active",
    items = {
      { id = "a", title = "Main", status = "in_progress" },
    },
    loose = {
      { id = "l1", title = "Loose active", status = "in_progress" },
    },
  })
  local ok2, err2 = thread.validate_plan(cross_bucket)
  assert(ok2 == false and err2:find("in_progress", 1, true) ~= nil)
end)

test("rejects delegated item missing run_id or thread_id", function()
  local missing_run = thread.new_plan({
    goal = "Missing run",
    items = {
      { id = "d1", title = "Subtask", status = "delegated", thread_id = "t-1" },
    },
  })
  local ok1, err1 = thread.validate_plan(missing_run)
  assert(ok1 == false and err1:find("run_id", 1, true) ~= nil)

  local blank_run = thread.new_plan({
    goal = "Blank run",
    items = {
      { id = "d1", title = "Subtask", status = "delegated", run_id = "  ", thread_id = "t-1" },
    },
  })
  local ok2, err2 = thread.validate_plan(blank_run)
  assert(ok2 == false and err2:find("run_id", 1, true) ~= nil)

  local missing_thread = thread.new_plan({
    goal = "Missing thread",
    items = {
      { id = "d1", title = "Subtask", status = "delegated", run_id = "r-1" },
    },
  })
  local ok3, err3 = thread.validate_plan(missing_thread)
  assert(ok3 == false and err3:find("thread_id", 1, true) ~= nil)

  local blank_thread = thread.new_plan({
    goal = "Blank thread",
    items = {
      { id = "d1", title = "Subtask", status = "delegated", run_id = "r-1", thread_id = "" },
    },
  })
  local ok4, err4 = thread.validate_plan(blank_thread)
  assert(ok4 == false and err4:find("thread_id", 1, true) ~= nil)
end)

test("rejects duplicate item ids within items or across items and loose", function()
  local dup_items = thread.new_plan({
    goal = "Dup in items",
    items = {
      { id = "x", title = "One", status = "pending" },
      { id = "x", title = "Two", status = "pending" },
    },
  })
  local ok1, err1 = thread.validate_plan(dup_items)
  assert(ok1 == false and err1:find("duplicate", 1, true) ~= nil)

  local dup_cross = thread.new_plan({
    goal = "Dup cross bucket",
    items = {
      { id = "x", title = "In items", status = "pending" },
    },
    loose = {
      { id = "x", title = "In loose", status = "pending" },
    },
  })
  local ok2, err2 = thread.validate_plan(dup_cross)
  assert(ok2 == false and err2:find("duplicate", 1, true) ~= nil)
end)

test("rejects unknown blocked_by reference", function()
  local plan = thread.new_plan({
    goal = "Unknown dep",
    items = {
      { id = "a", title = "Task A", status = "pending", blocked_by = { "ghost" } },
    },
  })
  local ok, err = thread.validate_plan(plan)
  assert(ok == false and err:find("unknown blocked_by", 1, true) ~= nil)
end)

test("rejects self-dependency in blocked_by", function()
  local plan = thread.new_plan({
    goal = "Self dep",
    items = {
      { id = "a", title = "Task A", status = "pending", blocked_by = { "a" } },
    },
  })
  local ok, err = thread.validate_plan(plan)
  assert(ok == false and err:find("itself", 1, true) ~= nil)
end)

test("rejects 2-node and multi-hop blocked_by cycles while allowing diamond DAGs", function()
  local two_cycle = thread.new_plan({
    goal = "2-cycle",
    items = {
      { id = "a", title = "A", status = "pending", blocked_by = { "b" } },
      { id = "b", title = "B", status = "pending", blocked_by = { "a" } },
    },
  })
  local ok1, err1 = thread.validate_plan(two_cycle)
  assert(ok1 == false and err1:find("cycle", 1, true) ~= nil)

  local multi_cycle = thread.new_plan({
    goal = "3-cycle across loose",
    items = {
      { id = "a", title = "A", status = "pending", blocked_by = { "b" } },
      { id = "b", title = "B", status = "pending", blocked_by = { "c" } },
    },
    loose = {
      { id = "c", title = "C", status = "pending", blocked_by = { "a" } },
    },
  })
  local ok2, err2 = thread.validate_plan(multi_cycle)
  assert(ok2 == false and err2:find("cycle", 1, true) ~= nil)

  local diamond = thread.new_plan({
    goal = "Diamond DAG",
    items = {
      { id = "d", title = "Root", status = "done" },
      { id = "b", title = "Left", status = "pending", blocked_by = { "d" } },
      { id = "c", title = "Right", status = "pending", blocked_by = { "d" } },
      { id = "a", title = "Join", status = "pending", blocked_by = { "b", "c" } },
    },
  })
  local ok3, err3 = thread.validate_plan(diamond)
  assert(ok3 == true and err3 == nil, tostring(err3))
end)

test("rejects invalid item status, non-positive revision, and malformed containers", function()
  local bad_status = thread.new_plan({
    goal = "Bad status",
    items = {
      { id = "a", title = "Task", status = "running" },
    },
  })
  local ok1, err1 = thread.validate_plan(bad_status)
  assert(ok1 == false and err1:find("invalid status", 1, true) ~= nil)

  for _, rev in ipairs({ 0, -2, 1.5, "1" }) do
    local ok, err = thread.validate_plan({
      revision = rev,
      goal = "Bad rev",
      items = {},
      loose = {},
      updated_at = 0,
    })
    assert(ok == false and err:find("revision", 1, true) ~= nil)
  end

  local ok_goal, err_goal = thread.validate_plan({
    revision = 1,
    goal = 42,
    items = {},
    loose = {},
  })
  assert(ok_goal == false and err_goal:find("goal", 1, true) ~= nil)

  local ok_loose, err_loose = thread.validate_plan({
    revision = 1,
    goal = "G",
    items = {},
    loose = "not-a-list",
  })
  assert(ok_loose == false and err_loose:find("loose", 1, true) ~= nil)
end)

test("set_plan persists structured plan through threads.json round-trip and emits event", function()
  with_workspace("plan-persist", function(ws, repo)
    local events = {}
    thread.on_event(function(ev)
      if ev.type == "plan_changed" then
        table.insert(events, ev)
      end
    end)

    local th = assert(thread.create({ ws_id = ws.id, title = "PlanThread" }))
    assert(thread.get_plan(th.id) == nil)

    local initial = thread.new_plan({
      goal = "Deliver shared plans",
      updated_at = 1700000100,
      items = {
        {
          id = "p1",
          title = "Model & validator",
          completion = "all unit tests green",
          status = "done",
          steps = {
            {
              revision = 1,
              status = "done",
              owner = th.id,
              brief = "Implement plan.lua",
              summary = "Added schema and DAG validator",
              verification = { command = "make test", result = "passed", ok = true },
              commit_subject = "feat(thread): add plan model",
              refs = {
                files = { "lua/pide/thread/plan.lua" },
                specs = { "#169" },
              },
              review = { review_run_id = "rev-1", status = "approved" },
              started_at = 1700000010,
              ended_at = 1700000090,
            },
          },
        },
        {
          id = "p2",
          title = "Parallel worker step",
          status = "delegated",
          blocked_by = { "p1" },
          run_id = "run-42",
          thread_id = "t-worker-42",
        },
      },
      loose = {
        { id = "l1", title = "Loose follow-up", status = "pending", blocked_by = { "p1" } },
      },
    })

    local saved = assert(thread.set_plan(th.id, initial))
    assert(saved.revision == 1)
    assert(#events == 1 and events[1].thread_id == th.id and events[1].revision == 1)

    saved.goal = "mutated caller copy"
    local fetched = assert(thread.get_plan(th.id))
    assert(fetched.goal == "Deliver shared plans")

    local saved_id = th.id
    ws.store:close()
    local raw_disk = assert(vim.json.decode(helpers.read_file(repo .. "/.pide/threads.json")))
    assert(raw_disk.threads[1].plan.goal == "Deliver shared plans")
    helpers.reset_all_modules()

    local ws2 = assert(workspace.open_default(repo, { silent = true }))
    local restored = assert(thread.restore_workspace(ws2))
    assert(#restored == 1 and restored[1].id == saved_id)

    local after = assert(thread.get_plan(saved_id))
    assert(vim.deep_equal(after, fetched), "plan round-trip lost or altered fields")
    assert(assert(thread.validate_plan(after)) == true)
  end)
end)

test("set_plan enforces monotonic revision increment and rejects stale revisions", function()
  with_workspace("plan-rev", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "RevThread" }))

    local p1 = assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "v1",
        items = { { id = "a", title = "Step A", status = "pending" } },
      })
    ))
    assert(p1.revision == 1)

    local cur = assert(thread.get_plan(th.id))
    cur.goal = "v2"
    cur.items[1].status = "in_progress"
    local p2 = assert(thread.set_plan(th.id, cur))
    assert(p2.revision == 2)

    local stale_res, stale_err = thread.set_plan(th.id, p1)
    assert(stale_res == nil and stale_err:find("non-monotonic", 1, true) ~= nil)
    assert(assert(thread.get_plan(th.id)).revision == 2)

    local cas_res, cas_err = thread.set_plan(th.id, p2, { expected_revision = 1 })
    assert(cas_res == nil and cas_err:find("conflict", 1, true) ~= nil)
    assert(assert(thread.get_plan(th.id)).revision == 2)

    p2.goal = "v3"
    local p3 = assert(thread.set_plan(th.id, p2, { expected_revision = 2 }))
    assert(p3.revision == 3 and assert(thread.get_plan(th.id)).goal == "v3")
  end)
end)

test("set_plan upgrades legacy plans with matching CAS revision", function()
  with_workspace("plan-legacy-cas", function(ws)
    local obj_th = assert(thread.create({
      ws_id = ws.id,
      title = "LegacyObjPlan",
      plan = { title = "Legacy Goal", steps = { "first step", "second step" } },
    }))
    local from_obj = assert(thread.get_plan(obj_th.id))
    assert(from_obj.revision == 1 and from_obj.goal == "Legacy Goal" and #from_obj.items == 2)

    local conflict, conflict_err = thread.set_plan(obj_th.id, from_obj, { expected_revision = 0 })
    assert(conflict == nil and conflict_err:find("conflict", 1, true) ~= nil)

    from_obj.items[1].status = "done"
    local upgraded_obj = assert(thread.set_plan(obj_th.id, from_obj, { expected_revision = 1 }))
    assert(upgraded_obj.revision == 2 and upgraded_obj.items[1].status == "done")
    local fetched_obj = assert(thread.get_plan(obj_th.id))
    assert(fetched_obj.revision == 2 and fetched_obj.items[1].status == "done")

    local list_th = assert(thread.create({
      ws_id = ws.id,
      title = "LegacyListPlan",
      plan = { "alpha", { title = "beta", done = true } },
    }))
    local from_list = assert(thread.get_plan(list_th.id))
    assert(from_list.revision == 1 and #from_list.items == 2)
    assert(from_list.items[2].status == "done")

    from_list.goal = "Upgraded list"
    local upgraded_list = assert(thread.set_plan(list_th.id, from_list, { expected_revision = 1 }))
    assert(upgraded_list.revision == 2 and upgraded_list.goal == "Upgraded list")
  end)
end)

test("set_plan rejects writes on read-only workspace", function()
  with_workspace("plan-ro", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "ReadOnlyPlan" }))
    local events = {}
    thread.on_event(function(ev)
      if ev.type == "plan_changed" then
        table.insert(events, ev)
      end
    end)

    ws.store.read_only = true
    local res, err = thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Blocked write",
        items = { { id = "a", title = "Step A", status = "pending" } },
      })
    )
    ws.store.read_only = false

    assert(res == nil and err == "read_only")
    assert(thread.get_plan(th.id) == nil)
    assert(#events == 0)
  end)
end)

test("normalize_plan converts legacy plan shapes into valid structured plans", function()
  local from_strings = assert(thread.normalize_plan({ "first step", "second step" }))
  assert(assert(thread.validate_plan(from_strings)) == true)
  assert(#from_strings.items == 2 and from_strings.items[1].title == "first step")

  local from_legacy_obj = assert(thread.normalize_plan({
    title = "Plan A",
    steps = { "step 1", "step 2" },
  }))
  assert(assert(thread.validate_plan(from_legacy_obj)) == true)
  assert(from_legacy_obj.goal == "Plan A" and #from_legacy_obj.items == 2)
end)

test("transcript_format renders structured and legacy plans", function()
  local structured = thread.new_plan({
    goal = "Render cleanly",
    items = {
      { id = "a", title = "Done item", status = "done" },
      { id = "b", title = "Active item", status = "in_progress" },
    },
    loose = {
      { id = "l1", title = "Loose item", status = "pending" },
    },
  })
  local lines = thread.transcript_format.render_thread_lines({
    id = "t-render",
    title = "Render",
    plan = structured,
    messages = {},
  })
  local rendered = table.concat(lines, "\n")
  assert(rendered:find("## Plan", 1, true) ~= nil)
  assert(rendered:find("Goal: Render cleanly", 1, true) ~= nil)
  assert(rendered:find("- [x] Done item", 1, true) ~= nil)
  assert(rendered:find("- [~] Active item", 1, true) ~= nil)
  assert(rendered:find("### Loose", 1, true) ~= nil)
  assert(rendered:find("- [ ] Loose item", 1, true) ~= nil)

  local legacy_list_lines = thread.transcript_format.render_thread_lines({
    id = "t-legacy-list",
    title = "LegacyList",
    plan = { "plain string item", { title = "finished item", done = true } },
    messages = {},
  })
  local rendered_list = table.concat(legacy_list_lines, "\n")
  assert(rendered_list:find("- [ ] plain string item", 1, true) ~= nil)
  assert(rendered_list:find("- [x] finished item", 1, true) ~= nil)

  local legacy_obj_lines = thread.transcript_format.render_thread_lines({
    id = "t-legacy-obj",
    title = "LegacyObj",
    plan = { title = "Legacy Plan", steps = { "legacy step" } },
    messages = {},
  })
  local rendered_obj = table.concat(legacy_obj_lines, "\n")
  assert(rendered_obj:find("Goal: Legacy Plan", 1, true) ~= nil)
  assert(rendered_obj:find("- [ ] legacy step", 1, true) ~= nil)
end)

for _, t in ipairs(tests) do
  local ok, err = pcall(t.fn)
  if not ok then
    io.stderr:write(string.format("FAIL: %s\n%s\n", t.name, tostring(err)))
    vim.cmd("cquit 1")
  end
  print("PASS: " .. t.name)
end

print(string.format("plan tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
