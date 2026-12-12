local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local keys = require("pide.keys")
local menus = require("pide.menus")
local thread = require("pide.thread")
local ui = require("pide.ui")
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

local function submit_active_input(text)
  local float = assert(ui.floats.active_floats()[1], "expected active input float")
  vim.api.nvim_buf_set_lines(float.buf, 0, -1, false, { text })
  float.submit()
  assert(#ui.floats.active_floats() == 0)
end

local function select_picker_row(delta)
  local picker = assert(ui.floats.active_floats()[1], "expected active picker float")
  if delta and delta ~= 0 then
    picker.move(delta)
  end
  picker.confirm()
  assert(#ui.floats.active_floats() == 0)
end

test(
  "plan view renders read-only structured plan, empty hint, and navigates with j/k and q",
  function()
    with_workspace("plan-view-render", function(ws)
      local empty_lines = thread.transcript_format.format_plan_lines(nil, { detailed = true })
      local empty_text = table.concat(empty_lines, "\n")
      assert(empty_text:find("(no plan yet)", 1, true) ~= nil)
      assert(empty_text:find("press g", 1, true) == nil)

      local empty_th = assert(thread.create({ ws_id = ws.id, title = "EmptyPlanThread" }))
      assert(ui.open_plan_view({ thread_id = empty_th.id }))
      local empty_pv = assert(ui.current_plan_view())
      assert(helpers.buf_text(empty_pv.frame.buf):find("press g to set goal", 1, true) ~= nil)
      vim.api.nvim_feedkeys("q", "x", false)
      assert(ui.current_plan_view() == nil)

      local th = assert(thread.create({ ws_id = ws.id, title = "PlanViewThread" }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Ship editable plan view",
          items = {
            {
              id = "p1",
              title = "Render view",
              completion = "winfixbuf enabled",
              status = "in_progress",
            },
            {
              id = "p2",
              title = "Parallel worker",
              status = "delegated",
              blocked_by = { "p1" },
              run_id = "run-7",
              thread_id = "t-worker-7",
            },
          },
          loose = {
            { id = "l1", title = "Loose polish", status = "pending", blocked_by = { "p1" } },
          },
        })
      ))

      assert(ui.open_thread(th.id))
      assert(ui.open_plan_view({ thread_id = th.id }))
      local pv = assert(ui.current_plan_view())
      assert(pv.thread_id == th.id and pv.revision == 1)
      assert(pv.frame.kind == "plan")
      assert(vim.api.nvim_buf_get_name(pv.frame.buf):find("pide://plan/" .. th.id, 1, true) ~= nil)
      assert(vim.wo[pv.frame.win].winfixbuf == true)
      assert(vim.bo[pv.frame.buf].modifiable == false)
      assert(vim.wo[pv.frame.win].winbar:find("PlanViewThread", 1, true) ~= nil)
      assert(vim.wo[pv.frame.win].winbar:find("rev=1", 1, true) ~= nil)

      local text = helpers.buf_text(pv.frame.buf)
      assert(text:find("Goal: Ship editable plan view", 1, true) ~= nil)
      assert(text:find("- [~] [p1] Render view (done: winfixbuf enabled)", 1, true) ~= nil)
      assert(
        text:find(
          "- [@] [p2] Parallel worker [blocked_by: p1] [run:run-7 · thread:t-worker-7]",
          1,
          true
        ) ~= nil
      )
      assert(text:find("### Loose", 1, true) ~= nil)
      assert(text:find("- [ ] [l1] Loose polish [blocked_by: p1]", 1, true) ~= nil)

      assert(vim.api.nvim_win_get_cursor(pv.frame.win)[1] == pv.row_by_id["p1"])
      vim.api.nvim_feedkeys("j", "x", false)
      assert(vim.api.nvim_win_get_cursor(pv.frame.win)[1] == pv.row_by_id["p2"])
      vim.api.nvim_feedkeys("j", "x", false)
      assert(vim.api.nvim_win_get_cursor(pv.frame.win)[1] == pv.row_by_id["l1"])
      vim.api.nvim_feedkeys("k", "x", false)
      assert(vim.api.nvim_win_get_cursor(pv.frame.win)[1] == pv.row_by_id["p2"])

      vim.api.nvim_feedkeys("q", "x", false)
      assert(ui.current_plan_view() == nil and ui.view_stack_depth() == 0)
      assert(ui.is_thread_visible(th.id))
    end)
  end
)

test("plan view opens via Thread P, :PidePlan, toggle_plan_view, and actions menu", function()
  with_workspace("plan-view-entry", function(ws)
    assert(#keys.LEADER_ITEMS == 10)

    local th = assert(thread.create({ ws_id = ws.id, title = "EntryThread" }))
    assert(ui.open_thread(th.id))
    local layout = assert(ui.current_thread_windows())
    vim.api.nvim_set_current_win(layout.twin)

    vim.api.nvim_feedkeys("P", "x", false)
    assert(assert(ui.current_plan_view()).thread_id == th.id)
    vim.api.nvim_feedkeys("q", "x", false)
    assert(ui.current_plan_view() == nil)

    assert(ui.toggle_plan_view({ thread_id = th.id }) ~= nil)
    assert(ui.current_plan_view() ~= nil)
    ui.toggle_plan_view({ thread_id = th.id })
    assert(ui.current_plan_view() == nil)

    local menu = assert(menus.open_more_menu(th.id))
    assert(helpers.buf_text(menu.buf):find("Plan view", 1, true) ~= nil)
    menu.close()

    vim.cmd("PidePlan")
    assert(ui.current_plan_view() ~= nil)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "x", false)
    assert(ui.current_plan_view() == nil)
  end)
end)

test("plan view buffer-local keys mutate goal and items with monotonic revisions", function()
  with_workspace("plan-view-edits", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "EditPlanThread" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Initial goal",
        items = {
          { id = "p1", title = "First step", status = "pending" },
        },
      })
    ))

    assert(ui.open_plan_view({ thread_id = th.id }))
    local pv = assert(ui.current_plan_view())

    vim.api.nvim_feedkeys("g", "x", false)
    submit_active_input("Updated goal")
    assert(assert(thread.get_plan(th.id)).revision == 2)
    assert(assert(thread.get_plan(th.id)).goal == "Updated goal")
    assert(vim.wo[pv.frame.win].winbar:find("rev=2", 1, true) ~= nil)

    vim.api.nvim_feedkeys("a", "x", false)
    submit_active_input("Second step | tests pass")
    local p3 = assert(thread.get_plan(th.id))
    assert(p3.revision == 3 and #p3.items == 2)
    assert(p3.items[2].id == "p2" and p3.items[2].completion == "tests pass")

    vim.api.nvim_feedkeys("A", "x", false)
    submit_active_input("Loose idea")
    local p4 = assert(thread.get_plan(th.id))
    assert(p4.revision == 4 and #p4.loose == 1 and p4.loose[1].id == "l1")

    pv = assert(ui.current_plan_view())
    vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["p2"], 0 })
    vim.api.nvim_feedkeys("e", "x", false)
    submit_active_input("Renamed second | all green")
    local p5 = assert(thread.get_plan(th.id))
    assert(p5.revision == 5 and p5.items[2].title == "Renamed second")
    assert(p5.items[2].completion == "all green")

    vim.api.nvim_feedkeys("c", "x", false)
    submit_active_input("checked")
    local p6 = assert(thread.get_plan(th.id))
    assert(p6.revision == 6 and p6.items[2].completion == "checked")

    vim.api.nvim_feedkeys("x", "x", false)
    select_picker_row(1)
    local p7 = assert(thread.get_plan(th.id))
    assert(p7.revision == 7 and p7.items[2].status == "in_progress")

    pv = assert(ui.current_plan_view())
    vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["p2"], 0 })
    vim.api.nvim_feedkeys("b", "x", false)
    submit_active_input("p1")
    local p8 = assert(thread.get_plan(th.id))
    assert(p8.revision == 8 and vim.deep_equal(p8.items[2].blocked_by, { "p1" }))

    pv = assert(ui.current_plan_view())
    vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["l1"], 0 })
    vim.api.nvim_feedkeys("m", "x", false)
    local p9 = assert(thread.get_plan(th.id))
    assert(p9.revision == 9 and #p9.items == 3 and #p9.loose == 0)

    vim.api.nvim_feedkeys("d", "x", false)
    local p10 = assert(thread.get_plan(th.id))
    assert(p10.revision == 10 and #p10.items == 2)
  end)
end)

test("plan view enforces validation and read-only workspace guards", function()
  with_workspace("plan-view-guards", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "GuardPlanThread" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Guard edits",
        items = {
          { id = "p1", title = "First", status = "pending" },
          { id = "p2", title = "Active", status = "in_progress" },
        },
      })
    ))

    assert(ui.open_plan_view({ thread_id = th.id }))
    local pv = assert(ui.current_plan_view())

    vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["p1"], 0 })
    vim.api.nvim_feedkeys("x", "x", false)
    select_picker_row(1)
    assert(assert(thread.get_plan(th.id)).revision == 1)
    assert(assert(thread.get_plan(th.id)).items[1].status == "pending")

    vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["p2"], 0 })
    vim.api.nvim_feedkeys("b", "x", false)
    submit_active_input("ghost-id")
    assert(assert(thread.get_plan(th.id)).revision == 1)

    ws.store.read_only = true
    vim.api.nvim_feedkeys("d", "x", false)
    ws.store.read_only = false
    assert(assert(thread.get_plan(th.id)).revision == 1)
    assert(#assert(thread.get_plan(th.id)).items == 2)
  end)
end)

test("plan view live-refreshes when plan changes externally", function()
  with_workspace("plan-view-refresh", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "RefreshPlanThread" }))
    local p1 = assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Original goal",
        items = { { id = "p1", title = "Step", status = "pending" } },
      })
    ))

    assert(ui.open_plan_view({ thread_id = th.id }))
    local pv = assert(ui.current_plan_view())
    assert(vim.wo[pv.frame.win].winbar:find("rev=1", 1, true) ~= nil)

    p1.goal = "External update"
    assert(thread.set_plan(th.id, p1, { expected_revision = 1 }))
    assert(helpers.buf_text(pv.frame.buf):find("Goal: External update", 1, true) ~= nil)
    assert(vim.wo[pv.frame.win].winbar:find("rev=2", 1, true) ~= nil)
  end)
end)

test("subsequent outgoing prompts carry updated [Plan rev=N] snapshot after user edits", function()
  with_workspace("plan-prompt-rev", function(ws)
    local th = assert(thread.create({
      ws_id = ws.id,
      title = "PromptPlanThread",
      provider = "mock-provider",
      model = "mock-sonnet",
      thinking = "high",
    }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Phase one goal",
        items = { { id = "p1", title = "Initial step", status = "pending" } },
      })
    ))

    assert(thread.send(th.id, "first prompt"))
    helpers.wait_for(function()
      return (th.status == "idle" or th.status == "unread") and #th.messages >= 2
    end, 4000)
    assert(th.messages[1].role == "user")
    assert(th.messages[1].text:find("[Plan rev=1]", 1, true) ~= nil)
    assert(th.messages[1].text:find("Goal: Phase one goal", 1, true) ~= nil)
    assert(th.messages[1].text:find("first prompt", 1, true) ~= nil)

    assert(ui.open_plan_view({ thread_id = th.id }))
    vim.api.nvim_feedkeys("g", "x", false)
    submit_active_input("User edited goal")
    vim.api.nvim_feedkeys("a", "x", false)
    submit_active_input("Verify snapshot")
    vim.api.nvim_feedkeys("q", "x", false)

    local snap = assert(thread.format_plan_snapshot(th.id))
    assert(snap:find("[Plan rev=3]", 1, true) ~= nil)
    assert(snap:find("Goal: User edited goal", 1, true) ~= nil)

    assert(thread.send(th.id, "second prompt"))
    helpers.wait_for(function()
      return (th.status == "idle" or th.status == "unread") and #th.messages >= 4
    end, 4000)
    assert(th.messages[3].role == "user")
    assert(th.messages[3].text:find("[Plan rev=3]", 1, true) ~= nil)
    assert(th.messages[3].text:find("Goal: User edited goal", 1, true) ~= nil)
    assert(th.messages[3].text:find("Verify snapshot", 1, true) ~= nil)
    assert(th.messages[3].text:find("second prompt", 1, true) ~= nil)
  end)
end)

test(
  "editing plan while a prompt is queued delivers queued prompt with new [Plan rev=N]",
  function()
    helpers.with_workspace({
      prefix = "plan-queued-resync",
      files = { ["app.lua"] = { "initial" } },
      reply_rules = {
        rules = {
          { contains = "slow first turn", delay_ms = 400, reply = "first done" },
          { contains = "queued follow-up", reply = "second done" },
        },
      },
    }, function(ctx)
      local ws = ctx.ws
      local th = assert(thread.create({
        ws_id = ws.id,
        title = "QueuedPlanThread",
        provider = "mock-provider",
        model = "mock-sonnet",
        thinking = "high",
      }))
      local p1 = assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Initial goal",
          items = { { id = "p1", title = "Step one", status = "pending" } },
        })
      ))
      assert(p1.revision == 1)

      assert(thread.send(th.id, "slow first turn"))
      assert(th.status == "running")

      local queued = assert(thread.send(th.id, "queued follow-up"))
      assert(queued.queued == true and queued.lane == "follow_up")
      assert(#th.queue.follow_up == 1)
      assert(th.queue.follow_up[1].wire_text:find("[Plan rev=1]", 1, true) ~= nil)

      p1.goal = "Updated while queued"
      table.insert(
        p1.items,
        { id = "p2", title = "Fresh step", status = "pending", blocked_by = {} }
      )
      local p2 = assert(thread.set_plan(th.id, p1, { expected_revision = 1 }))
      assert(p2.revision == 2)
      assert(th.queue.follow_up[1].wire_text:find("[Plan rev=2]", 1, true) ~= nil)
      assert(th.queue.follow_up[1].wire_text:find("Goal: Updated while queued", 1, true) ~= nil)

      helpers.wait_for(function()
        return (th.status == "idle" or th.status == "unread") and #th.messages >= 4
      end, 5000, "waiting for slow turn and resynced queued follow-up to complete")

      assert(#th.queue.follow_up == 0)
      assert(th.messages[1].role == "user")
      assert(th.messages[1].text:find("[Plan rev=1]", 1, true) ~= nil)
      assert(th.messages[3].role == "user")
      assert(th.messages[3].text:find("[Plan rev=2]", 1, true) ~= nil)
      assert(th.messages[3].text:find("[Plan rev=1]", 1, true) == nil)
      assert(th.messages[3].text:find("Goal: Updated while queued", 1, true) ~= nil)
      assert(th.messages[3].text:find("Fresh step", 1, true) ~= nil)
      assert(th.messages[3].text:find("queued follow-up", 1, true) ~= nil)
    end)
  end
)

test(
  "record_plan_step stores all step fields and persists round-trip through threads.json",
  function()
    with_workspace("plan-step-record", function(ws, repo)
      local events = {}
      thread.on_event(function(ev)
        if ev.type == "plan_changed" then
          table.insert(events, ev)
        end
      end)

      local th = assert(thread.create({ ws_id = ws.id, title = "StepRecord" }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Track execution",
          items = {
            {
              id = "s1",
              title = "Implement step records",
              completion = "all step fields persisted",
              status = "in_progress",
            },
          },
        })
      ))

      local started = assert(thread.record_plan_step(th.id, "s1", {
        status = "running",
        owner = th.id,
        brief = "Record start of step s1",
        started_at = 1700001000,
      }, { expected_revision = 1, now = 1700001000 }))
      assert(started.revision == 1 and started.status == "running")
      assert(started.completion == "all step fields persisted")
      assert(assert(thread.get_plan(th.id)).revision == 2)

      local done = assert(thread.record_plan_step(th.id, "s1", {
        status = "done",
        summary = "Added plan_steps module and facade methods",
        verification = { command = "make test", result = "all suites passed", ok = true },
        commit_subject = "feat(plans): add step execution records",
        refs = {
          files = { "lua/pide/thread/plan_steps.lua" },
          specs = { "#174" },
          changes = { "added record_plan_step" },
          commits = { "abc1234" },
        },
        review = {
          review_run_id = "rev-9",
          status = "approved",
          feedback = "clean and minimal",
        },
        ended_at = 1700001200,
      }, { item_status = "done", expected_revision = 2, now = 1700001200 }))
      assert(done.revision == 1 and done.status == "done" and done.owner == th.id)
      assert(done.brief == "Record start of step s1")
      assert(done.completion == "all step fields persisted")
      assert(done.summary == "Added plan_steps module and facade methods")
      assert(done.verification.command == "make test" and done.verification.ok == true)
      assert(done.commit_subject == "feat(plans): add step execution records")
      assert(
        done.refs.files[1] == "lua/pide/thread/plan_steps.lua" and done.refs.commits[1] == "abc1234"
      )
      assert(done.review.review_run_id == "rev-9" and done.review.status == "approved")
      assert(done.started_at == 1700001000 and done.ended_at == 1700001200)
      assert(assert(thread.get_plan(th.id)).revision == 3)
      assert(#events == 3 and events[3].revision == 3)

      local saved_id = th.id
      ws.store:close()
      helpers.reset_all_modules()

      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      assert(thread.restore_workspace(ws2))
      local steps = assert(thread.get_plan_steps(saved_id, "s1"))
      assert(#steps == 1 and vim.deep_equal(steps[1], done))
    end)
  end
)

test("record_plan_step rejects writes on read-only workspace", function()
  with_workspace("plan-step-ro", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "StepReadOnly" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Guard read-only writes",
        items = { { id = "s1", title = "Step 1", status = "in_progress" } },
      })
    ))

    ws.store.read_only = true
    local ro_res, ro_err = thread.record_plan_step(th.id, "s1", {
      status = "running",
      summary = "blocked",
    })
    ws.store.read_only = false

    assert(ro_res == nil and ro_err == "read_only")
    assert(#assert(thread.get_plan_steps(th.id, "s1")) == 0)
  end)
end)

test(
  "set_plan rejects mutating or dropping historical step revisions while allowing appends",
  function()
    with_workspace("plan-step-history-readonly", function(ws)
      local th = assert(thread.create({ ws_id = ws.id, title = "HistoryReadOnly" }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Protect historical steps",
          items = {
            {
              id = "s1",
              title = "Tracked item",
              status = "in_progress",
              steps = {
                {
                  revision = 1,
                  status = "done",
                  brief = "First attempt",
                  summary = "Original summary",
                  refs = { files = { "app.lua" } },
                },
                {
                  revision = 2,
                  status = "running",
                  brief = "Second attempt",
                },
              },
            },
          },
        })
      ))

      local base_plan = assert(thread.get_plan(th.id))
      local orig_steps = assert(thread.get_plan_steps(th.id, "s1"))

      local mutated = vim.deepcopy(base_plan)
      mutated.items[1].steps[1].summary = "Tampered summary"
      local mut_res, mut_err = thread.set_plan(th.id, mutated)
      assert(mut_res == nil and mut_err:find("historical", 1, true) ~= nil)

      local dropped_old = vim.deepcopy(base_plan)
      dropped_old.items[1].steps = { vim.deepcopy(orig_steps[2]) }
      local drop_res, drop_err = thread.set_plan(th.id, dropped_old)
      assert(drop_res == nil and drop_err:find("historical", 1, true) ~= nil)

      local dropped_all = vim.deepcopy(base_plan)
      dropped_all.items[1].steps = {}
      local drop_all_res, drop_all_err = thread.set_plan(th.id, dropped_all)
      assert(drop_all_res == nil and drop_all_err:find("historical", 1, true) ~= nil)

      local mutated_while_appending = vim.deepcopy(base_plan)
      mutated_while_appending.items[1].steps[2].brief = "Tampered rev 2"
      table.insert(mutated_while_appending.items[1].steps, {
        revision = 3,
        status = "pending",
        brief = "Third attempt",
      })
      local mwa_res, mwa_err = thread.set_plan(th.id, mutated_while_appending)
      assert(mwa_res == nil and mwa_err:find("historical", 1, true) ~= nil)

      assert(vim.deep_equal(assert(thread.get_plan_steps(th.id, "s1")), orig_steps))

      local appended = vim.deepcopy(base_plan)
      table.insert(appended.items[1].steps, {
        revision = 3,
        status = "pending",
        brief = "Third attempt",
      })
      local saved = assert(thread.set_plan(th.id, appended))
      assert(saved.revision == 2)
      local after_steps = assert(thread.get_plan_steps(th.id, "s1"))
      assert(#after_steps == 3)
      assert(vim.deep_equal(after_steps[1], orig_steps[1]))
      assert(vim.deep_equal(after_steps[2], orig_steps[2]))
      assert(after_steps[3].revision == 3 and after_steps[3].brief == "Third attempt")

      local finalized = vim.deepcopy(saved)
      finalized.items[1].steps[3].status = "done"
      local done_plan = assert(thread.set_plan(th.id, finalized))

      local reopened_in_place = vim.deepcopy(done_plan)
      reopened_in_place.items[1].steps[3].status = "running"
      local rip_res, rip_err = thread.set_plan(th.id, reopened_in_place)
      assert(rip_res == nil and rip_err:find("finalized", 1, true) ~= nil)
      assert(assert(thread.get_plan_steps(th.id, "s1"))[3].status == "done")
    end)
  end
)

test("reopen_plan_step appends a new revision without mutating prior step history", function()
  with_workspace("plan-step-reopen", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "ReopenStep" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Preserve step history",
        items = {
          {
            id = "s1",
            title = "Ship feature",
            completion = "review approved",
            status = "done",
          },
          {
            id = "s2",
            title = "Failed attempt",
            completion = "tests green",
            status = "pending",
          },
        },
      })
    ))

    local rev1 = assert(thread.record_plan_step(th.id, "s1", {
      status = "done",
      owner = "run-1",
      brief = "Initial pass",
      summary = "Implemented v1",
      verification = { command = "make test", result = "passed", ok = true },
      commit_subject = "feat: v1",
      refs = { files = { "app.lua" }, commits = { "1111111" } },
      review = { review_run_id = "rev-1", status = "changes_requested" },
      started_at = 1700002000,
      ended_at = 1700002100,
    }, { now = 1700002100 }))
    local rev1_snapshot = vim.deepcopy(rev1)

    local mutate_res, mutate_err =
      thread.record_plan_step(th.id, "s1", { status = "running", summary = "overwrite" })
    assert(mutate_res == nil and mutate_err:find("reopen", 1, true) ~= nil)

    local rev2 = assert(thread.reopen_plan_step(th.id, "s1", {
      status = "running",
      owner = "run-2",
      brief = "Address review findings",
      started_at = 1700002200,
      now = 1700002200,
    }))
    assert(rev2.revision == 2 and rev2.status == "running" and rev2.owner == "run-2")
    assert(rev2.brief == "Address review findings" and rev2.completion == "review approved")
    assert(rev2.summary == nil and rev2.ended_at == nil and rev2.review == nil)

    local plan_after_reopen = assert(thread.get_plan(th.id))
    local item_after_reopen = assert(thread.find_plan_item(plan_after_reopen, "s1"))
    assert(item_after_reopen.status == "pending")

    local hist_res, hist_err =
      thread.record_plan_step(th.id, "s1", { revision = 1, summary = "tamper" })
    assert(hist_res == nil and hist_err:find("historical", 1, true) ~= nil)

    local rev2_done = assert(thread.record_plan_step(th.id, "s1", {
      status = "done",
      summary = "Addressed review feedback",
      verification = { command = "make test", result = "passed", ok = true },
      commit_subject = "fix: address review",
      review = { review_run_id = "rev-2", status = "approved" },
      ended_at = 1700002300,
    }, { item_status = "done", now = 1700002300 }))
    assert(rev2_done.revision == 2 and rev2_done.status == "done")

    local steps = assert(thread.get_plan_steps(th.id, "s1"))
    assert(#steps == 2)
    assert(vim.deep_equal(steps[1], rev1_snapshot))
    assert(steps[2].revision == 2 and steps[2].summary == "Addressed review feedback")

    assert(thread.record_plan_step(th.id, "s2", {
      status = "failed",
      owner = th.id,
      brief = "First run",
      summary = "Test failed",
      verification = { command = "make test", result = "1 failure", ok = false },
      ended_at = 1700002400,
    }))
    local s2_reopened = assert(thread.reopen_plan_step(th.id, "s2"))
    local s2_steps = assert(thread.get_plan_steps(th.id, "s2"))
    assert(#s2_steps == 2 and s2_steps[1].status == "failed" and s2_reopened.revision == 2)
    assert(s2_reopened.status == "pending")
  end)
end)

test("nudge_plan sends directly on idle and queues follow_up on running without steer", function()
  with_workspace("plan-nudge-active", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "NudgeActive" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Deliver B3-2",
        items = {
          {
            id = "p1",
            title = "Implement nudge routing",
            completion = "all states routed cleanly",
            status = "in_progress",
            steps = {
              {
                revision = 1,
                status = "running",
                brief = "Wire state-aware routing",
                summary = "Implemented idle and running branches",
              },
            },
          },
          {
            id = "p2",
            title = "Blocked step",
            status = "pending",
            blocked_by = { "p1" },
          },
        },
      })
    ))

    local idle_res = assert(thread.nudge_plan(th.id, { reason = "resume work" }))
    assert(idle_res.action == "sent" and idle_res.mode == "prompt" and idle_res.item_id == "p1")
    assert(idle_res.revision == 1)
    assert(idle_res.prompt:find("[Plan rev=1]", 1, true) ~= nil)
    assert(idle_res.prompt:find("Implement nudge routing", 1, true) ~= nil)
    assert(idle_res.prompt:find("all states routed cleanly", 1, true) ~= nil)
    assert(idle_res.prompt:find("Brief: Wire state-aware routing", 1, true) ~= nil)
    assert(idle_res.prompt:find("Summary: Implemented idle and running branches", 1, true) ~= nil)
    assert(vim.wait(3000, function()
      return th.status == "idle"
    end))
    assert(#th.messages == 2 and th.messages[1].text:find("[Plan rev=1]", 1, true) ~= nil)

    assert(thread.send(th.id, "HOLD:active-turn"))
    assert(th.status == "running")

    local run_res = assert(thread.nudge_plan(th.id, { dedupe_key = "nudge-p1" }))
    assert(run_res.action == "queued_follow_up" and run_res.mode == "follow_up")
    assert(#th.queue.follow_up == 1 and #th.queue.steering == 0)
    assert(th.queue.follow_up[1].text:find("[Plan rev=1]", 1, true) ~= nil)

    local dup_res, dup_err = thread.nudge_plan(th.id, { dedupe_key = "nudge-p1" })
    assert(dup_res == nil and dup_err == "duplicate_queue_item")
    assert(#th.queue.follow_up == 1 and #th.queue.steering == 0)

    assert(thread.stop(th.id))
  end)
end)

test("nudge_plan skips needs_input and failed threads without mutating state", function()
  with_workspace("plan-nudge-skip", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "NudgeSkip" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Respect thread state",
        items = {
          { id = "p1", title = "Pending step", completion = "done", status = "pending" },
        },
      })
    ))

    assert(thread.send(th.id, "NEEDS_INPUT:confirm"))
    assert(vim.wait(3000, function()
      return th.status == "needs_input"
    end))
    local pending_req = th.pending_ui_request
    local msg_count = #th.messages

    local ni_res = assert(thread.nudge_plan(th.id))
    assert(ni_res.action == "skipped" and ni_res.reason == "needs_input")
    assert(th.status == "needs_input" and th.pending_ui_request == pending_req)
    assert(#th.queue.steering == 0 and #th.queue.follow_up == 0 and #th.messages == msg_count)

    assert(thread.stop(th.id))
    assert(thread.send(th.id, "ERROR:boom"))
    assert(vim.wait(3000, function()
      return th.status == "failed"
    end))
    local fail_msgs = #th.messages

    local fail_res = assert(thread.nudge_plan(th.id))
    assert(fail_res.action == "skipped" and fail_res.reason == "failed")
    assert(th.status == "failed")
    assert(#th.queue.steering == 0 and #th.queue.follow_up == 0 and #th.messages == fail_msgs)
  end)
end)

test("nudge_plan skips with no_actionable_item when no item is actionable", function()
  with_workspace("plan-nudge-no-actionable", function(ws)
    local done_th = assert(thread.create({ ws_id = ws.id, title = "AllDone" }))
    assert(thread.set_plan(
      done_th.id,
      thread.new_plan({
        goal = "Finished",
        items = { { id = "d1", title = "Already done", status = "done" } },
      })
    ))
    local none_res = assert(thread.nudge_plan(done_th.id))
    assert(none_res.action == "skipped" and none_res.reason == "no_actionable_item")
    assert(#done_th.messages == 0)
  end)
end)

test("nudge_plan rejects read-only workspace", function()
  with_workspace("plan-nudge-ro", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "NudgeReadOnly" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Guard read-only nudge",
        items = {
          { id = "p1", title = "Step 1", completion = "verified", status = "pending" },
        },
      })
    ))

    ws.store.read_only = true
    local ro_res, ro_err = thread.nudge_plan(th.id)
    ws.store.read_only = false

    assert(ro_res == nil and ro_err == "read_only")
    assert(#th.messages == 0)
  end)
end)

test("nudge_plan enforces run-binding gate", function()
  with_workspace("plan-nudge-run-gate", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "NudgeRunGate" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Enforce run gate",
        items = {
          { id = "p1", title = "Step 1", completion = "verified", status = "pending" },
        },
      })
    ))

    local routed = {}
    assert(thread.bind_run("run-gate-1", th.id, {
      controller = {
        prompt = function(payload)
          table.insert(routed, { cmd = "prompt", text = payload.text })
          return { accepted = true }, nil
        end,
      },
    }))
    local bound_res = assert(thread.nudge_plan(th.id))
    assert(bound_res.action == "sent" and #routed == 1 and routed[1].cmd == "prompt")
    assert(routed[1].text:find("[Plan rev=1]", 1, true) ~= nil)
    assert(thread.unbind_run("run-gate-1"))

    assert(thread.bind_run("run-gate-2", th.id, {}))
    local gate_res, gate_err = thread.nudge_plan(th.id)
    assert(gate_res == nil and type(gate_err) == "table" and gate_err.code == "run_active")
    assert(thread.unbind_run("run-gate-2"))
  end)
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
