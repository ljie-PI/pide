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
