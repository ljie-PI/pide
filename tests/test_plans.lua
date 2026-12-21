local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local background = require("pide.background")
local comments = require("pide.comments")
local config = require("pide.config")
local keys = require("pide.keys")
local menus = require("pide.menus")
local subagents = require("pide.subagents")
local thread = require("pide.thread")
local ui = require("pide.ui")
local util = require("pide.util")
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
    assert(#keys.LEADER_ITEMS == 13)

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
    assert(snap:find("pide-plan-patch", 1, true) ~= nil)
    assert(snap:find('"expected_revision":3', 1, true) ~= nil)
    assert(snap:find("\n\n", 1, true) == nil)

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
          { contains = "slow first turn", delay_ms = 1200, reply = "first done" },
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

local function find_line_containing(buf, needle)
  for idx, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if line:find(needle, 1, true) then
      return idx
    end
  end
  return nil
end

test("plan doc auto-generates on turn end", function()
  with_workspace("plan-doc-auto", function(ws)
    local sync_events = {}
    thread.on_event(function(ev)
      if ev.type == "plan_doc_synced" then
        table.insert(sync_events, ev)
      end
    end)

    local th = assert(thread.create({
      ws_id = ws.id,
      title = "DocSyncThread",
      provider = "mock-provider",
      model = "mock-sonnet",
      thinking = "high",
    }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Deliver plan docs",
        items = {
          { id = "p1", title = "Generate markdown", status = "in_progress" },
          { id = "p2", title = "Anchor comments", status = "pending", blocked_by = { "p1" } },
        },
      })
    ))

    local abs_path, rel_path = thread.plan_doc_path(th.id)
    assert(rel_path == ".pide/plans/" .. th.id .. ".md")
    assert(vim.fn.filereadable(abs_path) == 0)

    assert(thread.send(th.id, "planning turn 1"))
    helpers.wait_for(function()
      return (th.status == "idle" or th.status == "unread") and #th.messages >= 2
    end, 4000)

    assert(#sync_events == 1 and sync_events[1].revision == 1)
    assert(vim.fn.filereadable(abs_path) == 1)
    local rev1_text = helpers.read_file(abs_path)
    local rev1_hash = vim.fn.sha256(rev1_text)
    assert(th.plan_doc_revision == 1 and th.plan_doc_hash == rev1_hash)
    assert(#th.plan_doc_history == 1 and th.plan_doc_history[1].doc_hash == rev1_hash)
    assert(rev1_text:find("Deliver plan docs", 1, true) ~= nil)
    assert(rev1_text:find("[p1] Generate markdown", 1, true) ~= nil)
  end)
end)

test("plan doc skips regeneration when plan is unchanged", function()
  with_workspace("plan-doc-skip-unchanged", function(ws)
    local sync_events = {}
    thread.on_event(function(ev)
      if ev.type == "plan_doc_synced" then
        table.insert(sync_events, ev)
      end
    end)

    local th = assert(thread.create({
      ws_id = ws.id,
      title = "DocSkipThread",
      provider = "mock-provider",
      model = "mock-sonnet",
      thinking = "high",
    }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Stable plan",
        items = { { id = "p1", title = "Keep steady", status = "in_progress" } },
      })
    ))

    assert(thread.send(th.id, "planning turn 1"))
    helpers.wait_for(function()
      return (th.status == "idle" or th.status == "unread") and #th.messages >= 2
    end, 4000)
    assert(#sync_events == 1)
    local rev1_hash = th.plan_doc_hash

    assert(thread.send(th.id, "no plan change turn 2"))
    helpers.wait_for(function()
      return (th.status == "idle" or th.status == "unread") and #th.messages >= 4
    end, 4000)

    assert(#sync_events == 1)
    local skipped = assert(thread.sync_plan_doc(th.id))
    assert(skipped.updated == false and skipped.doc_hash == rev1_hash)
  end)
end)

test("plan doc tracks revision history across plan updates", function()
  with_workspace("plan-doc-history", function(ws)
    local sync_events = {}
    thread.on_event(function(ev)
      if ev.type == "plan_doc_synced" then
        table.insert(sync_events, ev)
      end
    end)

    local th = assert(thread.create({ ws_id = ws.id, title = "DocHistoryThread" }))
    local p1 = assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Deliver plan docs",
        items = { { id = "p1", title = "Generate markdown", status = "in_progress" } },
      })
    ))

    local sync1 = assert(thread.sync_plan_doc(th.id))
    local abs_path = assert(thread.plan_doc_path(th.id))
    local rev1_hash = sync1.doc_hash

    p1.goal = "Deliver plan docs v2"
    p1.items[1].status = "done"
    assert(thread.set_plan(th.id, p1, { expected_revision = 1 }))

    local sync2 = assert(thread.sync_plan_doc(th.id))
    assert(#sync_events == 2 and sync_events[2].revision == 2)
    local rev2_text = helpers.read_file(abs_path)
    local rev2_hash = vim.fn.sha256(rev2_text)
    assert(sync2.updated == true and rev2_hash == sync2.doc_hash and rev2_hash ~= rev1_hash)
    assert(th.plan_doc_revision == 2 and th.plan_doc_hash == rev2_hash)
    assert(#th.plan_doc_history == 2)
    assert(th.plan_doc_history[2].prev_doc_hash == rev1_hash)
    assert(rev2_text:find("## Revision History", 1, true) ~= nil)
    assert(rev2_text:find("rev 1: `" .. rev1_hash .. "`", 1, true) ~= nil)
  end)
end)

test("sync_plan_doc rejects read-only workspaces", function()
  with_workspace("plan-doc-readonly", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "DocReadOnlyThread" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Read-only guard",
        items = { { id = "p1", title = "Check guard", status = "pending" } },
      })
    ))

    ws.store.read_only = true
    local ro_res, ro_err = thread.sync_plan_doc(th.id, { force = true })
    ws.store.read_only = false
    assert(ro_res == nil and ro_err == "read_only")
  end)
end)

test("<leader>ap opens active Thread plan doc tagged source_type plan", function()
  with_workspace("plan-doc-leader-ap", function(ws)
    local has_p = false
    for _, item in ipairs(keys.LEADER_ITEMS) do
      if item.key == "p" then
        has_p = true
        break
      end
    end
    assert(has_p)

    local th = assert(thread.create({ ws_id = ws.id, title = "PlanOne" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "First doc",
        items = { { id = "p1", title = "Review step one", status = "pending" } },
      })
    ))
    local sync1 = assert(thread.sync_plan_doc(th.id))

    assert(ui.open_thread(th.id))
    keys.arm_leader_seq()
    assert(keys.dispatch_key("p") == true)

    local buf = vim.api.nvim_get_current_buf()
    assert(vim.b[buf].pide_source_type == "plan")
    local ctx = assert(workspace.resolve_buffer_context(buf))
    assert(ctx.source_type == "plan" and ctx.file == sync1.rel_path)
  end)
end)

test(":PidePlanReview <id> loads target Thread plan doc tagged source_type plan", function()
  with_workspace("plan-doc-cmd-id", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "PlanTwo" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Second doc",
        items = { { id = "p1", title = "Review step two", status = "pending" } },
      })
    ))
    local sync = assert(thread.sync_plan_doc(th.id))

    vim.cmd("PidePlanReview " .. th.id)
    local buf = vim.api.nvim_get_current_buf()
    assert(vim.b[buf].pide_source_type == "plan")
    local ctx = assert(workspace.resolve_buffer_context(buf))
    assert(ctx.source_type == "plan" and ctx.file == sync.rel_path)
  end)
end)

test(":PidePlanReview opens picker when multiple plan docs exist", function()
  with_workspace("plan-doc-picker", function(ws)
    local th1 = assert(thread.create({ ws_id = ws.id, title = "PlanOne" }))
    assert(thread.set_plan(
      th1.id,
      thread.new_plan({
        goal = "First doc",
        items = { { id = "p1", title = "Review step one", status = "pending" } },
      })
    ))
    local sync1 = assert(thread.sync_plan_doc(th1.id))

    local th2 = assert(thread.create({ ws_id = ws.id, title = "PlanTwo" }))
    assert(thread.set_plan(
      th2.id,
      thread.new_plan({
        goal = "Second doc",
        items = { { id = "p1", title = "Review step two", status = "pending" } },
      })
    ))
    local sync2 = assert(thread.sync_plan_doc(th2.id))

    vim.cmd("PidePlanReview")
    select_picker_row(0)
    local picked_buf = vim.api.nvim_get_current_buf()
    local picked_ctx = assert(workspace.resolve_buffer_context(picked_buf))
    assert(picked_ctx.source_type == "plan")
    assert(picked_ctx.file == sync1.rel_path or picked_ctx.file == sync2.rel_path)
  end)
end)

test(
  "Plan comments capture .pide/plans path, source_type plan, and full doc_hash across round-trip",
  function()
    with_workspace("plan-comment-meta", function(ws, repo)
      local th = assert(thread.create({ ws_id = ws.id, title = "CommentPlan" }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Reviewable plan",
          items = {
            { id = "p1", title = "Validate schema", status = "pending" },
            { id = "p2", title = "Ship review flow", status = "pending" },
          },
        })
      ))
      local synced = assert(thread.sync_plan_doc(th.id))

      vim.cmd("PidePlanReview " .. th.id)
      local plan_buf = vim.api.nvim_get_current_buf()
      local target_line = assert(find_line_containing(plan_buf, "[p1] Validate schema"))
      vim.api.nvim_win_set_cursor(0, { target_line, 0 })

      keys.arm_leader_seq({ start_line = target_line, end_line = target_line })
      assert(keys.dispatch_key("c") == true)
      local editor = assert(comments.current_float())
      vim.api.nvim_buf_set_lines(editor.buf, 0, -1, false, { "Clarify edge cases for p1" })
      assert(comments.save_active_editor() == true)

      local plan_comments = comments.list(ws.id, { source_type = "plan" })
      assert(#plan_comments == 1)
      local pc = plan_comments[1]
      assert(pc.source_type == "plan")
      assert(pc.file == synced.rel_path)
      assert(pc.hash == vim.fn.sha256(pc.quote))
      assert(pc.doc_hash == synced.doc_hash)
      assert(pc.doc_hash ~= pc.hash)

      local fc = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "Regular file comment",
      }))
      assert(fc.source_type == "file" and fc.doc_hash == nil)

      local pc_id, fc_id = pc.id, fc.id
      ws.store:close()
      helpers.reset_all_modules()

      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      local restored = assert(comments.restore_workspace(ws2))
      assert(#restored == 2)
      local r_pc = assert(comments.get(pc_id, ws2.id))
      local r_fc = assert(comments.get(fc_id, ws2.id))
      assert(r_pc.source_type == "plan" and r_pc.file == synced.rel_path)
      assert(r_pc.doc_hash == synced.doc_hash and r_pc.hash == pc.hash)
      assert(vim.deep_equal(r_pc.snapshot, pc.snapshot))
      assert(r_fc.source_type == "file" and r_fc.doc_hash == nil)
    end)
  end
)

test(
  "updating plan doc relocates Plan comments, preserves snapshots, and marks edited lines outdated",
  function()
    with_workspace("plan-comment-relocate", function(ws)
      local th = assert(thread.create({ ws_id = ws.id, title = "RelocatePlan" }))
      local p1 = assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Iterative plan",
          items = {
            { id = "p1", title = "Build core", status = "pending" },
            { id = "p2", title = "Add tests", status = "pending" },
          },
        })
      ))
      local sync1 = assert(thread.sync_plan_doc(th.id))

      vim.cmd("PidePlanReview " .. th.id)
      local plan_buf = vim.api.nvim_get_current_buf()
      local p1_line = assert(find_line_containing(plan_buf, "[p1] Build core"))
      local p2_line = assert(find_line_containing(plan_buf, "[p2] Add tests"))

      local c_edit = assert(comments.create_comment({
        ws_id = ws.id,
        buf = plan_buf,
        start_line = p1_line,
        end_line = p1_line,
        text = "Check core boundaries",
      }))
      local c_move = assert(comments.create_comment({
        ws_id = ws.id,
        buf = plan_buf,
        start_line = p2_line,
        end_line = p2_line,
        text = "Cover relocation paths",
      }))
      local snap_edit = vim.deepcopy(c_edit.snapshot)
      local snap_move = vim.deepcopy(c_move.snapshot)

      p1.items = {
        { id = "p0", title = "Scaffold module", status = "done", blocked_by = {}, steps = {} },
        { id = "p1", title = "Build core v2", status = "in_progress", blocked_by = {}, steps = {} },
        { id = "p2", title = "Add tests", status = "pending", blocked_by = {}, steps = {} },
      }
      assert(thread.set_plan(th.id, p1, { expected_revision = 1 }))
      local sync2 = assert(thread.sync_plan_doc(th.id))
      assert(sync2.updated == true and sync2.doc_hash ~= sync1.doc_hash)

      local moved = assert(comments.get(c_move.id, ws.id))
      local outdated = assert(comments.get(c_edit.id, ws.id))
      assert(moved.anchor == "moved")
      assert(moved.range.start_line == p2_line + 1 and moved.range.end_line == p2_line + 1)
      assert(vim.deep_equal(moved.snapshot, snap_move))
      assert(moved.doc_hash == sync1.doc_hash)

      assert(outdated.anchor == "outdated")
      assert(vim.deep_equal(outdated.snapshot, snap_edit))
      assert(outdated.doc_hash == sync1.doc_hash)

      local reloaded = helpers.buf_text(plan_buf)
      assert(reloaded:find("[p0] Scaffold module", 1, true) ~= nil)
      assert(reloaded:find("rev 1: `" .. sync1.doc_hash .. "`", 1, true) ~= nil)
    end)
  end
)

test("open_plan_review rejects path traversal and files outside .pide/plans/*.md", function()
  with_workspace("plan-doc-containment", function(_, repo)
    local readme = repo .. "/README.md"
    vim.fn.writefile({ "# Readme" }, readme)
    vim.fn.mkdir(repo .. "/.pide/plans", "p")
    vim.fn.writefile({ "not markdown" }, repo .. "/.pide/plans/notes.txt")
    local outside = vim.fn.tempname() .. ".md"
    vim.fn.writefile({ "# Outside" }, outside)

    local ok, err = pcall(function()
      local r1, e1 = ui.open_plan_review({ path = "README.md" })
      assert(r1 == nil and e1 ~= nil)

      local r2, e2 = ui.open_plan_review({ path = ".pide/plans/../../README.md" })
      assert(r2 == nil and e2 ~= nil)

      local r3, e3 = ui.open_plan_review({ thread_id = "../../README.md" })
      assert(r3 == nil and e3 ~= nil)

      local r4, e4 = ui.open_plan_review({ path = ".pide/plans/notes.txt" })
      assert(r4 == nil and e4 ~= nil)

      local r5, e5 = ui.open_plan_review({ path = outside })
      assert(r5 == nil and e5 ~= nil)

      for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_valid(buf) then
          local name = vim.api.nvim_buf_get_name(buf)
          if name:find("README.md", 1, true) then
            assert(vim.b[buf].pide_source_type ~= "plan")
          end
        end
      end
    end)
    vim.fn.delete(outside)
    assert(ok, err)
  end)
end)

test("cross-workspace :PidePlanReview activates the target workspace tab", function()
  with_workspace("plan-doc-cross-ws", function(ws1, _, ws_ctx)
    local repo2 =
      helpers.make_git_repo(ws_ctx.run_dir, "repo2", { files = { ["other.lua"] = { "return 2" } } })
    local ws2 = assert(workspace.open_default(repo2, { silent = true }))
    local th1 = assert(thread.create({ ws_id = ws1.id, title = "WS1Thread" }))
    local th2 = assert(thread.create({ ws_id = ws2.id, title = "WS2Thread" }))
    assert(thread.set_plan(
      th2.id,
      thread.new_plan({
        goal = "Cross-ws plan",
        items = { { id = "p1", title = "Review in ws2", status = "pending" } },
      })
    ))
    local sync2 = assert(thread.sync_plan_doc(th2.id))

    assert(workspace.switch(ws1.id))
    assert(ui.open_thread(th1.id))
    assert(assert(workspace.current()).id == ws1.id)

    vim.cmd("PidePlanReview " .. th2.id)
    assert(assert(workspace.current()).id == ws2.id)
    local buf = vim.api.nvim_get_current_buf()
    assert(vim.b[buf].pide_source_type == "plan")
    assert(vim.b[buf].pide_ws_id == ws2.id)
    local ctx = assert(workspace.resolve_buffer_context(buf))
    assert(ctx.ws.id == ws2.id and ctx.source_type == "plan" and ctx.file == sync2.rel_path)
  end)
end)

test(
  "cross-workspace :PidePlanReview from regular file buffer switches to target workspace tab",
  function()
    with_workspace("plan-doc-cross-ws-code", function(ws1, repo1, ws_ctx)
      local repo2 = helpers.make_git_repo(
        ws_ctx.run_dir,
        "repo2",
        { files = { ["other.lua"] = { "return 2" } } }
      )
      local ws2 = assert(workspace.open_default(repo2, { silent = true }))
      local th2 = assert(thread.create({ ws_id = ws2.id, title = "WS2Thread" }))
      assert(thread.set_plan(
        th2.id,
        thread.new_plan({
          goal = "Cross-ws plan from code buffer",
          items = { { id = "p1", title = "Review in ws2", status = "pending" } },
        })
      ))
      local sync2 = assert(thread.sync_plan_doc(th2.id))

      assert(workspace.switch(ws1.id))
      local opened = assert(workspace.open_file_safely(repo1 .. "/app.lua"))
      local ws1_tab = vim.api.nvim_get_current_tabpage()
      assert(assert(workspace.current()).id == ws1.id)
      assert(ui.current_thread_windows() == nil and ui.view_stack_depth() == 0)

      vim.cmd("PidePlanReview " .. th2.id)
      assert(assert(workspace.current()).id == ws2.id)
      assert(vim.api.nvim_get_current_tabpage() == ws2.tabpage)
      assert(vim.api.nvim_get_current_tabpage() ~= ws1_tab)

      local buf = vim.api.nvim_get_current_buf()
      assert(vim.b[buf].pide_source_type == "plan")
      assert(vim.b[buf].pide_ws_id == ws2.id)
      local ctx = assert(workspace.resolve_buffer_context(buf))
      assert(ctx.ws.id == ws2.id and ctx.source_type == "plan" and ctx.file == sync2.rel_path)

      local ws1_wins = vim.api.nvim_tabpage_list_wins(ws1_tab)
      assert(vim.api.nvim_win_get_buf(ws1_wins[1]) == opened.buf)
    end)
  end
)

test("Plan comment batch prompt includes .pide/plans path and full doc_hash", function()
  with_workspace("plan-comment-prompt", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "PromptFormatPlan" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Verify prompt metadata",
        items = { { id = "p1", title = "Check full hash", status = "pending" } },
      })
    ))
    local synced = assert(thread.sync_plan_doc(th.id))
    assert(#synced.doc_hash == 64)

    vim.cmd("PidePlanReview " .. th.id)
    local plan_buf = vim.api.nvim_get_current_buf()
    local line = assert(find_line_containing(plan_buf, "[p1] Check full hash"))

    local pc = assert(comments.create_comment({
      ws_id = ws.id,
      buf = plan_buf,
      start_line = line,
      end_line = line,
      text = "Ensure doc hash is not truncated",
    }))
    local fc = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "Plain file note",
    }))

    local plan_prompt = comments.protocol.format_batch_prompt({ pc }, th)
    assert(plan_prompt:find("(comment · plan) " .. synced.rel_path, 1, true) ~= nil)
    assert(plan_prompt:find("| DocHash: " .. synced.doc_hash, 1, true) ~= nil)

    local file_prompt = comments.protocol.format_batch_prompt({ fc }, th)
    assert(file_prompt:find("DocHash:", 1, true) == nil)
  end)
end)

local function wait_run_terminal(run_id)
  helpers.wait_for(function()
    local st = subagents.status(run_id)
    return st == "completed" or st == "failed" or st == "cancelled" or st == "budget_exhausted"
  end, 5000, "waiting for subagent run " .. tostring(run_id) .. " to finish")
end

test("plan item opens unified subagent creation float with inline step metadata", function()
  with_workspace("plan-item-create-opts", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "DispatchPlan" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Deliver B3-0d",
        items = {
          { id = "p1", title = "Foundation", status = "done" },
          {
            id = "p2",
            title = "Wire plan dispatch",
            completion = "unit tests green",
            status = "pending",
            blocked_by = { "p1" },
            steps = {
              {
                revision = 1,
                status = "pending",
                brief = "Reuse unified subagent float",
                refs = { files = { "app.lua" }, specs = { "#172" } },
              },
            },
          },
        },
      })
    ))
    assert(thread.sync_plan_doc(th.id))

    local create_opts = assert(ui.build_plan_item_create_opts(th.id, "p2"))
    assert(create_opts.parent_thread_id == th.id)
    assert(create_opts.source_workspace_id == ws.id)
    assert(create_opts.source.kind == "plan_item")
    assert(create_opts.source.thread_id == th.id and create_opts.source.item_id == "p2")
    assert(create_opts.spawn_opts.isolation_policy == nil)

    local pkg, pkg_err = ui.build_task_package(create_opts.task)
    assert(pkg ~= nil and pkg_err == nil, tostring(pkg_err))
    assert(pkg.role == "worker")
    assert(pkg.goal:find("Wire plan dispatch", 1, true) ~= nil)
    assert(pkg.completion == "unit tests green")
    assert(pkg.source_thread_id == th.id)
    assert(pkg.instructions:find("[Plan rev=1]", 1, true) ~= nil)
    assert(pkg.instructions:find("Deliver B3-0d", 1, true) ~= nil)
    assert(pkg.instructions:find("Reuse unified subagent float", 1, true) ~= nil)
    assert(pkg.instructions:find("app.lua", 1, true) ~= nil)
    assert(pkg.instructions:find("#172", 1, true) ~= nil)
    assert(#create_opts.task.attachments == 1)
    assert(#pkg.attachments == 2)
    assert(pkg.attachments[1].kind == "plan" and pkg.attachments[1].id == "p2")
    assert(pkg.attachments[1].path == nil and pkg.attachments[1].revision == "1")
    assert(pkg.attachments[2].kind == "thread_branch" and pkg.attachments[2].id == th.id)

    assert(ui.open_plan_view({ thread_id = th.id }))
    local pv = assert(ui.current_plan_view())
    vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["p2"], 0 })
    vim.api.nvim_feedkeys("s", "x", false)

    local float = assert(ui.floats.active_floats()[1], "expected subagent creation float")
    local state = float.get_state()
    assert(float.mode == "single")
    assert(float.source.kind == "plan_item" and float.source.item_id == "p2")
    assert(state.role == "worker")
    assert(state.goal:find("Wire plan dispatch", 1, true) ~= nil)
    assert(state.completion == "unit tests green")
    assert(#state.attachments == 1 and state.attachments[1].path == nil)
    float.cancel()
    assert(#ui.floats.active_floats() == 0)
    assert(assert(thread.find_plan_item(thread.get_plan(th.id), "p2")).status == "pending")
  end)
end)

test(
  "plan item dispatch marks item delegated with persisted run_id and thread_id across reload",
  function()
    with_workspace("plan-item-delegate", function(ws, repo)
      local th = assert(thread.create({ ws_id = ws.id, title = "DelegatePlan" }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Delegate single step",
          items = {
            {
              id = "p1",
              title = "Implement feature",
              completion = "tests pass",
              status = "pending",
            },
          },
        })
      ))
      local synced1 = assert(thread.sync_plan_doc(th.id))

      assert(ui.open_plan_view({ thread_id = th.id }))
      local pv = assert(ui.current_plan_view())
      vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["p1"], 0 })
      vim.api.nvim_feedkeys("s", "x", false)

      local float = assert(ui.floats.active_floats()[1], "expected subagent creation float")
      local res, submit_err = float.submit()
      assert(res ~= nil and submit_err == nil, tostring(submit_err))
      assert(res.plan_item ~= nil and res.plan_item.status == "delegated")
      assert(res.plan_item.run_id == res.run.run_id)
      assert(res.plan_item.thread_id == res.thread.id)
      assert(res.thread.origin == "subagent" and res.thread.parent_id == th.id)
      assert(res.run.execution_workspace_id ~= ws.id)
      assert(res.run.workspace_resolution.decision == "use_worktree")

      wait_run_terminal(res.run.run_id)

      local pv_text = helpers.buf_text(pv.frame.buf)
      assert(
        pv_text:find(string.format("[run:%s · thread:%s]", res.run.run_id, res.thread.id), 1, true)
          ~= nil
      )

      local doc_text = helpers.read_file(synced1.path)
      assert(doc_text:find("- [@] [p1] Implement feature", 1, true) ~= nil)
      assert(
        doc_text:find(
          string.format("[run:%s · thread:%s]", res.run.run_id, res.thread.id),
          1,
          true
        ) ~= nil
      )

      local saved_tid = th.id
      local saved_run_id = res.run.run_id
      local saved_child_tid = res.thread.id
      ws.store:close()
      helpers.reset_all_modules()

      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      assert(thread.restore_workspace(ws2))
      local reloaded_plan = assert(thread.get_plan(saved_tid))
      local reloaded_item = assert(thread.find_plan_item(reloaded_plan, "p1"))
      assert(reloaded_item.status == "delegated")
      assert(reloaded_item.run_id == saved_run_id)
      assert(reloaded_item.thread_id == saved_child_tid)
    end)
  end
)

test(
  "parse_plan_patch extracts single pide-plan-patch fence and rejects malformed blocks",
  function()
    local no_patch, no_err = thread.parse_plan_patch('Plain reply\n```json\n{"a":1}\n```')
    assert(no_patch == nil and no_err == nil)

    local nested = table.concat({
      "````markdown",
      "```json pide-plan-patch",
      '{"expected_revision": 1, "ops": []}',
      "```",
      "````",
    }, "\n")
    local n_patch, n_err = thread.parse_plan_patch(nested)
    assert(n_patch == nil and n_err == nil)

    local tagged = table.concat({
      "Updated plan:",
      "```json pide-plan-patch",
      '{"expected_revision": 1, "ops": [{"op": "set_goal", "goal": "Ship patch"}]}',
      "```",
    }, "\n")
    local p1, e1 = thread.parse_plan_patch(tagged)
    assert(e1 == nil and p1 ~= nil and p1.expected_revision == 1 and p1.ops[1].op == "set_goal")

    local bare =
      '```pide-plan-patch\n{"expected_revision":2,"ops":[{"op":"remove_item","id":"p1"}]}\n```'
    local p2, e2 = thread.parse_plan_patch(bare)
    assert(e2 == nil and p2 ~= nil and p2.expected_revision == 2 and p2.ops[1].id == "p1")

    local dup_blocks = tagged .. "\n\n" .. bare
    local p_dup, e_dup = thread.parse_plan_patch(dup_blocks)
    assert(p_dup == nil and e_dup ~= nil and e_dup.code == "multiple_plan_patches")

    local bad_json, e_json =
      thread.parse_plan_patch("```json pide-plan-patch\n{not valid json}\n```")
    assert(bad_json == nil and e_json ~= nil and e_json.code == "invalid_patch_json")

    local unclosed, e_unclosed =
      thread.parse_plan_patch('```json pide-plan-patch\n{"expected_revision": 1}')
    assert(unclosed == nil and e_unclosed ~= nil and e_unclosed.code == "invalid_patch_json")

    local after_inline = table.concat({
      "```foo```",
      "```json pide-plan-patch",
      '{"expected_revision": 3, "ops": [{"op": "set_goal", "goal": "After inline"}]}',
      "```",
    }, "\n")
    local p_inline, e_inline = thread.parse_plan_patch(after_inline)
    assert(
      e_inline == nil
        and p_inline ~= nil
        and p_inline.expected_revision == 3
        and p_inline.ops[1].goal == "After inline"
    )
  end
)

test(
  "apply_plan_patch applies atomically with CAS, persists, and updates synced plan doc",
  function()
    with_workspace("plan-patch-cas", function(ws, repo)
      local events = {}
      thread.on_event(function(ev)
        if ev.type == "plan_changed" or ev.type == "plan_doc_synced" then
          table.insert(events, ev)
        end
      end)

      local th = assert(thread.create({ ws_id = ws.id, title = "PatchCAS" }))
      local init_res = thread.apply_plan_patch(th.id, {
        expected_revision = 0,
        ops = {
          { op = "set_goal", goal = "Initial patch goal" },
          { op = "add_item", item = { id = "p1", title = "Step one", completion = "done 1" } },
          { op = "add_item", item = { id = "p2", title = "Step two", blocked_by = { "p1" } } },
          { op = "add_item", item = { title = "Loose note" }, loose = true },
        },
      })
      assert(init_res.ok == true and init_res.revision == 1 and init_res.doc_synced == false)
      assert(init_res.plan.goal == "Initial patch goal" and #init_res.plan.items == 2)
      assert(#init_res.plan.loose == 1 and init_res.plan.loose[1].id == "l1")

      local synced1 = assert(thread.sync_plan_doc(th.id))
      assert(synced1.revision == 1)

      local res2 = thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = {
          { op = "set_goal", goal = "Updated patch goal" },
          { op = "set_status", id = "p1", status = "done" },
          {
            op = "update_item",
            id = "p2",
            set = { title = "Step two v2", status = "in_progress" },
          },
          { op = "add_item", item = { id = "p3", title = "Step three" } },
          { op = "set_blocked_by", id = "p3", blocked_by = { "p2" } },
          { op = "reorder", ids = { "p3", "p2", "p1" } },
          { op = "remove_item", id = "l1" },
        },
      })
      assert(res2.ok == true and res2.previous_revision == 1 and res2.revision == 2)
      assert(res2.doc_synced == true)
      assert(res2.plan.goal == "Updated patch goal" and #res2.plan.loose == 0)
      assert(
        res2.plan.items[1].id == "p3"
          and res2.plan.items[2].id == "p2"
          and res2.plan.items[3].id == "p1"
      )
      assert(
        res2.plan.items[2].title == "Step two v2" and res2.plan.items[2].status == "in_progress"
      )
      assert(vim.deep_equal(res2.plan.items[1].blocked_by, { "p2" }))

      local abs_path = assert(thread.plan_doc_path(th.id))
      local doc_text = helpers.read_file(abs_path)
      assert(doc_text:find("- Revision: 2", 1, true) ~= nil)
      assert(doc_text:find("Updated patch goal", 1, true) ~= nil)
      assert(doc_text:find("Step two v2", 1, true) ~= nil)

      local raw_disk = assert(vim.json.decode(helpers.read_file(repo .. "/.pide/threads.json")))
      assert(raw_disk.threads[1].plan.revision == 2)
      assert(raw_disk.threads[1].plan.goal == "Updated patch goal")

      local before_stale = assert(thread.get_plan(th.id))
      local stale = thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "set_goal", goal = "Stale overwrite" } },
      }, { record_conflict = false, silent = true })
      assert(stale.ok == false and stale.code == "revision_conflict")
      assert(stale.expected_revision == 1 and stale.current_revision == 2)
      assert(vim.deep_equal(assert(thread.get_plan(th.id)), before_stale))

      ws.store.read_only = true
      local ro = thread.apply_plan_patch(th.id, {
        expected_revision = 2,
        ops = { { op = "set_goal", goal = "Read only blocked" } },
      })
      ws.store.read_only = false
      assert(ro.ok == false and ro.code == "read_only")
      assert(vim.deep_equal(assert(thread.get_plan(th.id)), before_stale))

      assert(#events == 4)
      assert(events[1].type == "plan_changed" and events[1].revision == 1)
      assert(events[2].type == "plan_doc_synced" and events[2].revision == 1)
      assert(events[3].type == "plan_changed" and events[3].revision == 2)
      assert(events[4].type == "plan_doc_synced" and events[4].revision == 2)
    end)
  end
)

test("plan item dispatch rejects done and dropped items", function()
  with_workspace("plan-dispatch-done-dropped", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "NonDispatchablePlan" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Reject terminal items",
        items = {
          { id = "p1", title = "Completed item", status = "done" },
          { id = "p2", title = "Dropped item", status = "dropped" },
        },
      })
    ))

    local done_res, done_err = ui.open_plan_item_dispatch(th.id, "p1")
    assert(done_res == nil and done_err == "item_not_dispatchable")

    local drop_res, drop_err = ui.open_plan_item_dispatch(th.id, "p2")
    assert(drop_res == nil and drop_err == "item_not_dispatchable")
    assert(#ui.floats.active_floats() == 0)
  end)
end)

test("plan item dispatch rejects already delegated items", function()
  with_workspace("plan-dispatch-delegated", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "AlreadyDelegatedPlan" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Reject duplicate delegation",
        items = {
          {
            id = "p1",
            title = "Active worker step",
            status = "delegated",
            run_id = "run-existing",
            thread_id = "t-existing",
          },
        },
      })
    ))

    local dup_res, dup_err = ui.open_plan_item_dispatch(th.id, "p1")
    assert(dup_res == nil and dup_err == "already_delegated")
    assert(#ui.floats.active_floats() == 0)
  end)
end)

test("plan dispatch and delegation reject read-only workspaces", function()
  with_workspace("plan-dispatch-readonly", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "ReadOnlyDispatchPlan" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Guard read-only workspace",
        items = {
          { id = "p1", title = "Pending step", status = "pending" },
        },
      })
    ))

    ws.store.read_only = true
    local item_res, item_err = ui.open_plan_item_dispatch(th.id, "p1")
    local fan_res, fan_err = ui.dispatch_unblocked_plan_steps(th.id, { confirm = true })
    local del_res, del_err = thread.delegate_plan_item(th.id, "p1", "run-ro", "t-ro")
    ws.store.read_only = false

    assert(item_res == nil and item_err == "read_only")
    assert(fan_res == nil and fan_err == "read_only")
    assert(del_res == nil and del_err == "read_only")
    assert(#ui.floats.active_floats() == 0)
  end)
end)

test("parallel unblocked dispatch rejects when no unblocked items are ready", function()
  with_workspace("plan-dispatch-empty-ready", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "EmptyReadyPlan" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Nothing ready",
        items = {
          { id = "p1", title = "Main step", status = "in_progress" },
          { id = "p2", title = "Blocked step", status = "pending", blocked_by = { "p1" } },
        },
      })
    ))

    local res, err = ui.dispatch_unblocked_plan_steps(th.id)
    assert(res == nil and err == "no_ready_items")
    assert(#ui.floats.active_floats() == 0)
  end)
end)

test(
  "parallel unblocked dispatch routes through unified creation float and isolates worktrees",
  function()
    with_workspace("plan-parallel-dispatch", function(ws)
      local th = assert(thread.create({ ws_id = ws.id, title = "ParallelPlan" }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Execute unblocked steps in parallel",
          items = {
            { id = "p0", title = "Completed prerequisite", status = "done" },
            { id = "p1", title = "Ready step A", status = "pending", blocked_by = { "p0" } },
            { id = "p2", title = "Ready step B", status = "pending" },
            { id = "p3", title = "Blocked step C", status = "pending", blocked_by = { "p1" } },
            { id = "p4", title = "Main thread active step", status = "in_progress" },
          },
          loose = {
            { id = "l1", title = "Ready loose step", status = "pending", blocked_by = { "p0" } },
          },
        })
      ))
      local synced = assert(thread.sync_plan_doc(th.id))

      assert(ui.open_plan_view({ thread_id = th.id }))
      local pv = assert(ui.current_plan_view())
      vim.api.nvim_feedkeys("S", "x", false)

      local float = assert(ui.floats.active_floats()[1], "expected unified fan-out creation float")
      assert(float.mode == "fanout")
      assert(float.source.kind == "plan_fanout" and float.source.thread_id == th.id)
      local float_text = helpers.buf_text(float.buf)
      assert(float_text:find("Tasks (3):", 1, true) ~= nil)
      assert(float_text:find("[p1] Ready step A", 1, true) ~= nil)
      assert(float_text:find("[p2] Ready step B", 1, true) ~= nil)
      assert(float_text:find("[l1] Ready loose step", 1, true) ~= nil)
      assert(float_text:find("[ Spawn 3 Subagents ]", 1, true) ~= nil)

      -- Pressing <CR> on the default-focused submit row launches all ready steps.
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
      assert(#ui.floats.active_floats() == 0)

      local after = assert(thread.get_plan(th.id))
      local p0 = assert(thread.find_plan_item(after, "p0"))
      local p1 = assert(thread.find_plan_item(after, "p1"))
      local p2 = assert(thread.find_plan_item(after, "p2"))
      local p3 = assert(thread.find_plan_item(after, "p3"))
      local p4 = assert(thread.find_plan_item(after, "p4"))
      local l1 = assert(thread.find_plan_item(after, "l1"))

      assert(p0.status == "done")
      assert(p3.status == "pending" and p3.run_id == nil and p3.thread_id == nil)
      assert(p4.status == "in_progress" and p4.run_id == nil and p4.thread_id == nil)

      local seen_runs, seen_threads, seen_exec_ws = {}, {}, {}
      for _, item in ipairs({ p1, p2, l1 }) do
        assert(item.status == "delegated")
        assert(type(item.run_id) == "string" and item.run_id ~= "")
        assert(type(item.thread_id) == "string" and item.thread_id ~= "")
        assert(not seen_runs[item.run_id], "each parallel step must have a distinct run_id")
        assert(
          not seen_threads[item.thread_id],
          "each parallel step must have a distinct thread_id"
        )
        seen_runs[item.run_id] = true
        seen_threads[item.thread_id] = true

        local run = assert(subagents.get(item.run_id))
        assert(run.execution_workspace_id ~= ws.id, "parallel worker should isolate in worktree")
        assert(run.workspace_resolution.decision == "use_worktree")
        assert(
          not seen_exec_ws[run.execution_workspace_id],
          "parallel workers must not share the same worktree"
        )
        seen_exec_ws[run.execution_workspace_id] = true

        local child = assert(thread.get(item.thread_id))
        assert(child.origin == "subagent" and child.parent_id == th.id)
        wait_run_terminal(item.run_id)
      end

      local pv_text = helpers.buf_text(pv.frame.buf)
      assert(pv_text:find("- [@] [p1]", 1, true) ~= nil)
      assert(pv_text:find("- [@] [p2]", 1, true) ~= nil)
      assert(pv_text:find("- [@] [l1]", 1, true) ~= nil)
      assert(pv_text:find("- [ ] [p3]", 1, true) ~= nil)

      local doc_text = helpers.read_file(synced.path)
      assert(doc_text:find("- [@] [p1]", 1, true) ~= nil)
      assert(doc_text:find("- [@] [p2]", 1, true) ~= nil)
      assert(doc_text:find("- [@] [l1]", 1, true) ~= nil)
    end)
  end
)

test(
  "apply_plan_patch rejects invalid ops, blocked_by violations, and in_progress constraints",
  function()
    with_workspace("plan-patch-validate", function(ws)
      local th = assert(thread.create({ ws_id = ws.id, title = "PatchValidate" }))
      local base = assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Original goal",
          items = {
            { id = "a", title = "Task A", status = "in_progress" },
            { id = "b", title = "Task B", status = "pending", blocked_by = { "a" } },
          },
        })
      ))

      local bad_rev = thread.apply_plan_patch(th.id, {
        ops = { { op = "set_goal", goal = "No rev" } },
      })
      assert(bad_rev.ok == false and bad_rev.code == "invalid_patch")

      local empty_ops = thread.apply_plan_patch(th.id, { expected_revision = 1, ops = {} })
      assert(empty_ops.ok == false and empty_ops.code == "invalid_patch")

      local unknown_op = thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = {
          { op = "set_goal", goal = "Should roll back" },
          { op = "teleport", id = "a" },
        },
      })
      assert(unknown_op.ok == false and unknown_op.code == "unknown_op")

      local unknown_id = thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "update_item", id = "missing", set = { title = "Nope" } } },
      })
      assert(unknown_id.ok == false and unknown_id.code == "unknown_item")

      local bad_status = thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "set_status", id = "b", status = "running" } },
      })
      assert(bad_status.ok == false and bad_status.code == "invalid_status")

      local unknown_dep = thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "set_blocked_by", id = "b", blocked_by = { "ghost" } } },
      })
      assert(unknown_dep.ok == false and unknown_dep.code == "unknown_blocked_by")

      local self_dep = thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "set_blocked_by", id = "b", blocked_by = { "b" } } },
      })
      assert(self_dep.ok == false and self_dep.code == "invalid_blocked_by_cycle")

      local cycle = thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "set_blocked_by", id = "a", blocked_by = { "b" } } },
      })
      assert(cycle.ok == false and cycle.code == "invalid_blocked_by_cycle")

      local multi_active = thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = {
          { op = "set_goal", goal = "Should not persist" },
          { op = "set_status", id = "b", status = "in_progress" },
        },
      })
      assert(multi_active.ok == false and multi_active.code == "multiple_in_progress")

      local bad_delegated = thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "set_status", id = "b", status = "delegated" } },
      })
      assert(bad_delegated.ok == false and bad_delegated.code == "invalid_delegated_item")

      local after = assert(thread.get_plan(th.id))
      assert(vim.deep_equal(after, base))
    end)
  end
)

test(
  "plan dispatch respects B0-3 fail-closed downgrade on dirty files and untracked plan attachments",
  function()
    with_workspace("plan-dispatch-b03", function(ws, repo)
      local th = assert(thread.create({ ws_id = ws.id, title = "IsolationPlan" }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Verify real B0-3 isolation rules",
          items = {
            { id = "p1", title = "With untracked plan attachment", status = "pending" },
            { id = "p2", title = "With dirty tracked file", status = "pending" },
          },
        })
      ))
      local synced = assert(thread.sync_plan_doc(th.id))

      -- Explicit untracked .pide/plans/* attachment must trigger B0-3 fail-closed downgrade.
      local att_float = assert(ui.open_plan_item_dispatch(th.id, "p1", {
        attachments = { { kind = "plan", path = synced.rel_path } },
      }))
      local att_res, att_err = att_float.submit()
      assert(att_res ~= nil and att_err == nil, tostring(att_err))
      assert(att_res.run.execution_workspace_id == ws.id)
      assert(att_res.run.workspace_resolution.decision == "disable_isolation")
      assert(att_res.run.workspace_resolution.reason_code == "untracked_file")
      assert(att_res.run.workspace_resolution.shared_file_warning == true)
      wait_run_terminal(att_res.run.run_id)

      -- Uncommitted change in tracked file must also trigger B0-3 fail-closed downgrade.
      vim.fn.writefile({ "modified" }, repo .. "/app.lua")
      local dirty_res, dirty_err = ui.dispatch_unblocked_plan_steps(th.id, { confirm = true })
      assert(dirty_res ~= nil and dirty_err == nil, tostring(dirty_err))
      assert(dirty_res.count == 1 and dirty_res.dispatched[1].item_id == "p2")
      local dirty_run = dirty_res.dispatched[1].run
      assert(dirty_run.execution_workspace_id == ws.id)
      assert(dirty_run.workspace_resolution.decision == "disable_isolation")
      assert(dirty_run.workspace_resolution.reason_code == "uncommitted_changes")
      assert(dirty_run.workspace_resolution.shared_file_warning == true)
      wait_run_terminal(dirty_run.run_id)
    end)
  end
)

test(
  "outbound prompt, steer, and follow_up carry live plan revision while slash stays clean",
  function()
    helpers.with_workspace({
      prefix = "plan-snapshot-all-modes",
      files = { ["app.lua"] = { "initial" } },
      reply_rules = {
        rules = {
          { contains = "first turn", delay_ms = 1200, reply = "done 1" },
          { contains = "steer msg", reply = "done steer" },
          { contains = "followup msg", reply = "done follow" },
          { contains = "/help", disposition = "handled" },
        },
      },
    }, function(ctx)
      local th = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "SnapshotModes",
        provider = "mock-provider",
        model = "mock-sonnet",
        thinking = "high",
      }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Snapshot goal",
          items = { { id = "p1", title = "Track rev", status = "in_progress" } },
        })
      ))

      assert(thread.send(th.id, "first turn"))
      assert(th.status == "running")

      local st = assert(thread.send(th.id, "steer msg", { steer = true }))
      assert(st.queued == true and st.lane == "steering")
      assert(st.item.text == "steer msg")
      assert(st.item.wire_text:find("[Plan rev=1]", 1, true) ~= nil)

      local fu = assert(thread.send(th.id, "followup msg", { mode = "follow_up" }))
      assert(fu.queued == true and fu.lane == "follow_up")
      assert(fu.item.text == "followup msg")
      assert(fu.item.wire_text:find("[Plan rev=1]", 1, true) ~= nil)

      local patched = thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "set_goal", goal = "Snapshot goal v2" } },
      })
      assert(patched.ok == true and patched.revision == 2)

      helpers.wait_for(function()
        return (th.status == "idle" or th.status == "unread") and #th.messages >= 6
      end, 5000, "waiting for prompt, steer, and follow_up turns")

      assert(
        th.messages[1].role == "user" and th.messages[1].text:find("[Plan rev=1]", 1, true) ~= nil
      )
      assert(
        th.messages[3].role == "user" and th.messages[3].text:find("[Plan rev=2]", 1, true) ~= nil
      )
      assert(th.messages[3].text:find("steer msg", 1, true) ~= nil)
      assert(
        th.messages[5].role == "user" and th.messages[5].text:find("[Plan rev=2]", 1, true) ~= nil
      )
      assert(th.messages[5].text:find("followup msg", 1, true) ~= nil)

      local slash = assert(thread.send(th.id, "/help"))
      assert(slash.immediate == true and th.status == "idle")
      assert(#th.messages == 6)
    end)
  end
)

test(
  "assistant turn applies valid patch and rejects stale patch via queue.system without retries",
  function()
    local valid_patch_json = vim.json.encode({
      expected_revision = 1,
      ops = {
        { op = "set_status", id = "p1", status = "done" },
        { op = "add_item", item = { id = "p2", title = "Next step" } },
      },
    })
    local valid_patch_reply = table.concat({
      "Applied step update:",
      "```json pide-plan-patch",
      valid_patch_json,
      "```",
    }, "\n")
    local stale_patch_reply = table.concat({
      "Trying stale update:",
      "```json pide-plan-patch",
      '{"expected_revision": 2, "ops": [{"op": "set_goal", "goal": "Stale agent goal"}]}',
      "```",
    }, "\n")
    local malformed_patch_reply = table.concat({
      "Broken output:",
      "```json pide-plan-patch",
      "{bad json",
      "```",
    }, "\n")

    helpers.with_workspace({
      prefix = "plan-patch-agent-turn",
      files = { ["app.lua"] = { "initial" } },
      reply_rules = {
        rules = {
          { contains = "apply valid patch", reply = valid_patch_reply },
          { contains = "submit stale patch", reply = stale_patch_reply },
          { contains = "submit broken patch", reply = malformed_patch_reply },
        },
      },
    }, function(ctx)
      local notices = {}
      local orig_notify = vim.notify
      vim.notify = function(msg, level, opts)
        table.insert(notices, { msg = tostring(msg), level = level, opts = opts })
      end

      local ok, err = pcall(function()
        local rejected_events = {}
        thread.on_event(function(ev)
          if ev.type == "plan_patch_rejected" then
            table.insert(rejected_events, ev)
          end
        end)

        local th = assert(thread.create({
          ws_id = ctx.ws.id,
          title = "AgentPatchThread",
          provider = "mock-provider",
          model = "mock-sonnet",
          thinking = "high",
        }))
        assert(thread.set_plan(
          th.id,
          thread.new_plan({
            goal = "Initial goal",
            items = { { id = "p1", title = "First step", status = "in_progress" } },
          })
        ))

        assert(thread.send(th.id, "apply valid patch"))
        helpers.wait_for(function()
          return (th.status == "idle" or th.status == "unread") and #th.messages >= 2
        end, 4000)

        local p2 = assert(thread.get_plan(th.id))
        assert(p2.revision == 2 and #p2.items == 2 and p2.items[1].status == "done")
        assert(p2.items[2].id == "p2" and #th.queue.system == 0)
        assert(th.plan_doc_revision == 2)

        local user_edit = thread.apply_plan_patch(th.id, {
          expected_revision = 2,
          ops = { { op = "set_goal", goal = "User priority goal" } },
        })
        assert(user_edit.ok == true and user_edit.revision == 3)

        assert(thread.send(th.id, "submit stale patch"))
        helpers.wait_for(function()
          return (th.status == "idle" or th.status == "unread") and #th.messages >= 4
        end, 4000)

        -- Confirm no automatic retry turn is spawned after conflict rejection.
        vim.wait(250, function()
          return #th.messages > 4 or th.status == "running"
        end, 20)
        assert(#th.messages == 4 and (th.status == "idle" or th.status == "unread"))

        local after_conflict = assert(thread.get_plan(th.id))
        assert(after_conflict.revision == 3 and after_conflict.goal == "User priority goal")

        assert(#th.queue.system == 1)
        local sys_item = th.queue.system[1]
        assert(sys_item.kind == "plan_conflict" and sys_item.delivered == false)
        assert(sys_item.source.domain == "thread" and sys_item.source.thread_id == th.id)
        assert(sys_item.text:find("revision_conflict", 1, true) ~= nil)
        assert(sys_item.text:find("expected revision 2", 1, true) ~= nil)
        assert(sys_item.text:find("current revision is 3", 1, true) ~= nil)

        assert(#rejected_events == 1 and rejected_events[1].code == "revision_conflict")
        assert(
          rejected_events[1].expected_revision == 2 and rejected_events[1].current_revision == 3
        )

        local found_notice = false
        for _, n in ipairs(notices) do
          if
            n.level == vim.log.levels.WARN
            and n.msg:find("revision_conflict", 1, true) ~= nil
            and n.msg:find("expected 2, current is 3", 1, true) ~= nil
          then
            found_notice = true
            break
          end
        end
        assert(found_notice, "expected WARN notification on plan revision conflict")

        assert(thread.send(th.id, "submit broken patch"))
        helpers.wait_for(function()
          return (th.status == "idle" or th.status == "unread") and #th.messages >= 6
        end, 4000)

        assert(th.messages[5].role == "user")
        assert(th.messages[5].text:find('<pide-system-updates version="1">', 1, true) ~= nil)
        assert(th.messages[5].text:find("revision_conflict", 1, true) ~= nil)
        assert(th.messages[5].text:find("[Plan rev=3]", 1, true) ~= nil)
        assert(th.queue.system[1].delivered == true)

        assert(#th.queue.system == 2)
        assert(th.queue.system[2].kind == "notice" and th.queue.system[2].delivered == false)
        assert(th.queue.system[2].text:find("invalid_patch_json", 1, true) ~= nil)
        assert(#th.messages == 6)
      end)

      vim.notify = orig_notify
      assert(ok, err)
    end)
  end
)

test("Thread winbar displays [Plan conflict] on rejection and clears after delivery", function()
  local stale_reply = table.concat({
    "Stale update:",
    "```json pide-plan-patch",
    '{"expected_revision": 1, "ops": [{"op": "set_goal", "goal": "Stale goal"}]}',
    "```",
  }, "\n")

  helpers.with_workspace({
    prefix = "plan-conflict-winbar",
    files = { ["app.lua"] = { "initial" } },
    reply_rules = {
      rules = {
        { contains = "trigger conflict", reply = stale_reply },
        { contains = "deliver conflict", reply = "acknowledged" },
      },
    },
  }, function(ctx)
    local orig_notify = vim.notify
    vim.notify = function() end
    local ok, err = pcall(function()
      local th = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "ConflictWinbar",
        provider = "mock-provider",
        model = "mock-sonnet",
        thinking = "high",
      }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Base goal",
          items = { { id = "p1", title = "Step one", status = "in_progress" } },
        })
      ))
      local bumped = thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "set_goal", goal = "User updated goal" } },
      })
      assert(bumped.ok == true and bumped.revision == 2)

      assert(ui.open_thread(th.id))
      local layout = assert(ui.current_thread_windows())
      assert(vim.wo[layout.twin].winbar:find("[Plan conflict]", 1, true) == nil)

      assert(thread.send(th.id, "trigger conflict"))
      helpers.wait_for(function()
        return (th.status == "idle" or th.status == "unread") and #th.messages >= 2
      end, 4000)
      helpers.wait_for(function()
        return vim.wo[layout.twin].winbar:find("[Plan conflict]", 1, true) ~= nil
      end, 1500, "waiting for [Plan conflict] winbar indicator")
      assert(#th.queue.system == 1 and th.queue.system[1].kind == "plan_conflict")
      assert(th.queue.system[1].delivered == false)

      assert(thread.send(th.id, "deliver conflict"))
      helpers.wait_for(function()
        return (th.status == "idle" or th.status == "unread") and #th.messages >= 4
      end, 4000)
      assert(th.queue.system[1].delivered == true)
      helpers.wait_for(function()
        return vim.wo[layout.twin].winbar:find("[Plan conflict]", 1, true) == nil
      end, 1500, "waiting for [Plan conflict] winbar indicator to clear after delivery")
    end)
    vim.notify = orig_notify
    assert(ok, err)
  end)
end)

test("step commit stages only attributed paths on a clean baseline and persists SHA", function()
  helpers.with_workspace({
    prefix = "step-commit-clean",
    files = {
      ["app.lua"] = { "return 1" },
      ["old.lua"] = { "return 'remove'" },
    },
  }, function(ctx)
    local ws, repo = ctx.ws, ctx.repo
    local th = assert(thread.create({ ws_id = ws.id, title = "StepCommitClean" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Implement B3-3 step commits",
        items = {
          { id = "p1", title = "Add feature and remove legacy", status = "in_progress" },
        },
      })
    ))

    local baseline = assert(thread.begin_step_commit(th.id, "p1"))
    local head_before = assert(baseline.head_sha)

    local empty_res = assert(thread.commit_step(th.id, "p1"))
    assert(empty_res.committed == false and empty_res.reason == "no_changes")

    vim.fn.mkdir(repo .. "/sub", "p")
    vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
    vim.fn.writefile({ "return 'new'" }, repo .. "/sub/feature.lua")
    vim.fn.delete(repo .. "/old.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua") == "app.lua")
    assert(thread.record_step_write(th.id, "p1", "sub\\feature.lua") == "sub/feature.lua")
    assert(thread.record_step_write(th.id, "p1", repo .. "/old.lua") == "old.lua")

    local res = assert(
      thread.commit_step(th.id, "p1", { message = "feat: implement step p1\r\n\r\ndetails" })
    )
    assert(res.committed == true)
    assert(res.subject == "feat: implement step p1")
    assert(res.sha ~= nil and res.sha ~= head_before)
    assert(vim.deep_equal(res.files, { "app.lua", "old.lua", "sub/feature.lua" }))

    local head_after = vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" })))
    assert(head_after == res.sha)

    local committed_files = util.split_lines(
      vim.trim(assert(util.run_git(repo, { "show", "--name-only", "--format=", "HEAD" })))
    )
    table.sort(committed_files)
    assert(vim.deep_equal(committed_files, { "app.lua", "old.lua", "sub/feature.lua" }))

    local status_after = vim.trim(assert(util.run_git(repo, { "status", "--porcelain=v1" })))
    assert(status_after == "")

    local steps = assert(thread.get_plan_steps(th.id, "p1"))
    assert(#steps == 1 and steps[1].refs.commits[1] == res.sha)
    assert(#th.step_commits == 1 and th.step_commits[1].sha == res.sha)

    local saved_id, saved_sha = th.id, res.sha
    ws.store:close()
    helpers.reset_all_modules()

    local ws2 = assert(workspace.open_default(repo, { silent = true }))
    assert(thread.restore_workspace(ws2))
    local restored_th = assert(thread.get(saved_id))
    assert(#restored_th.step_commits == 1 and restored_th.step_commits[1].sha == saved_sha)
    local restored_steps = assert(thread.get_plan_steps(saved_id, "p1"))
    assert(restored_steps[1].refs.commits[1] == saved_sha)
  end)
end)

test(
  "step commit handles attributed delete+create rename without false post_check drift",
  function()
    helpers.with_workspace({
      prefix = "step-commit-rename",
      files = {
        ["old_name.lua"] = { "local M = {}", "function M.run() return 42 end", "return M" },
      },
    }, function(ctx)
      local ws, repo = ctx.ws, ctx.repo
      local th = assert(thread.create({ ws_id = ws.id, title = "StepCommitRename" }))
      local baseline = assert(thread.begin_step_commit(th.id, "p1"))

      local content = vim.fn.readfile(repo .. "/old_name.lua")
      vim.fn.delete(repo .. "/old_name.lua")
      vim.fn.writefile(content, repo .. "/new_name.lua")
      assert(thread.record_step_write(th.id, "p1", "old_name.lua") == "old_name.lua")
      assert(thread.record_step_write(th.id, "p1", "new_name.lua") == "new_name.lua")

      local res = assert(thread.commit_step(th.id, "p1", { message = "refactor: rename module" }))
      assert(res.committed == true, tostring(res.message))
      assert(res.sha ~= nil and res.sha ~= baseline.head_sha)
      assert(vim.deep_equal(res.files, { "new_name.lua", "old_name.lua" }))

      local status_after = vim.trim(assert(util.run_git(repo, { "status", "--porcelain=v1" })))
      assert(status_after == "")
    end)
  end
)

test("step commit blocks when an active background task exists in the workspace", function()
  with_workspace("step-commit-bg", function(ws, repo)
    local th = assert(thread.create({ ws_id = ws.id, title = "BgBlocked" }))
    local baseline = assert(thread.begin_step_commit(th.id, "p1"))
    vim.fn.writefile({ "updated" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua"))

    local orig_bg = background.active_tasks
    background.active_tasks = function(query_ws)
      if query_ws == ws.id then
        return { { task_id = "bg-1", status = "running" } }
      end
      return {}
    end

    local ok, err = pcall(function()
      local busy, busy_reason = thread.workspace_busy(ws.id, { thread_id = th.id, step_id = "p1" })
      assert(busy == true and busy_reason == "background_task")

      local res = assert(thread.commit_step(th.id, "p1"))
      assert(res.committed == false and res.reason == "background_task")
      assert(res.message:find("bg-1", 1, true) ~= nil)
      assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == baseline.head_sha)
      assert(vim.trim(assert(util.run_git(repo, { "diff", "--cached", "--name-only" }))) == "")
    end)
    background.active_tasks = orig_bg
    assert(ok, err)
  end)
end)

test(
  "step commit blocks on another active subagent run but allows the step's own bound run",
  function()
    with_workspace("step-commit-subagent", function(ws, repo)
      local th = assert(thread.create({ ws_id = ws.id, title = "SubagentBlocked" }))
      local baseline = assert(thread.begin_step_commit(th.id, "p1", { run_id = "run-self" }))
      vim.fn.writefile({ "updated" }, repo .. "/app.lua")
      assert(thread.record_step_write(th.id, "p1", "app.lua"))

      local active_list = {
        { run_id = "run-self", status = "running", execution_workspace_id = ws.id },
        { run_id = "run-other", status = "running", execution_workspace_id = ws.id },
      }
      local orig_runs = subagents.active_runs
      subagents.active_runs = function(query_ws)
        if query_ws == ws.id then
          return active_list
        end
        return {}
      end

      local ok, err = pcall(function()
        local blocked = assert(thread.commit_step(th.id, "p1"))
        assert(blocked.committed == false and blocked.reason == "subagent_run")
        assert(blocked.message:find("run-other", 1, true) ~= nil)
        assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == baseline.head_sha)

        active_list = {
          { run_id = "run-self", status = "running", execution_workspace_id = ws.id },
        }
        local allowed = assert(thread.commit_step(th.id, "p1", { message = "feat: own run" }))
        assert(allowed.committed == true and allowed.sha ~= baseline.head_sha)
      end)
      subagents.active_runs = orig_runs
      assert(ok, err)
    end)
  end
)

test("step commit blocks when another thread in the same workspace is active", function()
  with_workspace("step-commit-thread", function(ws, repo)
    local th1 = assert(thread.create({ ws_id = ws.id, title = "StepOwner" }))
    local th2 = assert(thread.create({ ws_id = ws.id, title = "OtherRunning" }))
    local baseline = assert(thread.begin_step_commit(th1.id, "p1"))

    vim.fn.writefile({ "updated" }, repo .. "/app.lua")
    assert(thread.record_step_write(th1.id, "p1", "app.lua"))

    assert(thread.send(th2.id, "HOLD:busy-peer"))
    assert(th2.status == "running")

    local busy, busy_reason = thread.workspace_busy(ws.id, { thread_id = th1.id, step_id = "p1" })
    assert(busy == true and busy_reason == "active_thread")

    local res = assert(thread.commit_step(th1.id, "p1"))
    assert(res.committed == false and res.reason == "active_thread")
    assert(res.message:find(th2.id, 1, true) ~= nil)
    assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == baseline.head_sha)
    assert(vim.trim(assert(util.run_git(repo, { "diff", "--cached", "--name-only" }))) == "")

    assert(thread.stop(th2.id))
  end)
end)

test("step commit blocks on modified Neovim buffers and saved unattributed buffer edits", function()
  helpers.with_workspace({
    prefix = "step-commit-buf",
    files = {
      ["app.lua"] = { "return 1" },
      ["notes.lua"] = { "return 'note'" },
    },
  }, function(ctx)
    local ws, repo = ctx.ws, ctx.repo
    local th = assert(thread.create({ ws_id = ws.id, title = "BufferEditGuard" }))

    local opened = assert(workspace.open_file_safely(repo .. "/notes.lua"))
    local baseline = assert(thread.begin_step_commit(th.id, "p1"))

    vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua"))

    vim.api.nvim_buf_set_lines(opened.buf, 0, -1, false, { "return 'unsaved user edit'" })
    assert(vim.bo[opened.buf].modified == true)

    local dirty_res = assert(thread.commit_step(th.id, "p1"))
    assert(dirty_res.committed == false and dirty_res.reason == "user_edit")
    assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == baseline.head_sha)

    vim.api.nvim_buf_set_lines(opened.buf, 0, -1, false, { "return 'saved different edit'" })
    vim.api.nvim_buf_call(opened.buf, function()
      vim.cmd("silent write")
    end)
    assert(vim.bo[opened.buf].modified == false)

    local saved_res = assert(thread.commit_step(th.id, "p1"))
    assert(saved_res.committed == false and saved_res.reason == "user_edit")
    assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == baseline.head_sha)
    assert(vim.trim(assert(util.run_git(repo, { "diff", "--cached", "--name-only" }))) == "")
  end)
end)

test(
  "step commit refuses dirty baseline with pre-existing unstaged, staged, or untracked changes",
  function()
    helpers.with_workspace({
      prefix = "step-commit-dirty-baseline",
      files = {
        ["app.lua"] = { "return 1" },
        ["wip.lua"] = { "return 'base'" },
      },
    }, function(ctx)
      local ws, repo = ctx.ws, ctx.repo
      local th = assert(thread.create({ ws_id = ws.id, title = "DirtyBaselineGuard" }))

      vim.fn.writefile({ "return 'unstaged'" }, repo .. "/wip.lua")
      local b1 = assert(thread.begin_step_commit(th.id, "p1"))
      vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
      assert(thread.record_step_write(th.id, "p1", "app.lua"))
      local unstaged_res = assert(thread.commit_step(th.id, "p1"))
      assert(unstaged_res.committed == false and unstaged_res.reason == "dirty_baseline")
      assert(unstaged_res.message:find("wip.lua", 1, true) ~= nil)
      assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == b1.head_sha)

      assert(util.run_git(repo, { "add", "--", "wip.lua" }))
      local b2 = assert(thread.begin_step_commit(th.id, "p2"))
      assert(thread.record_step_write(th.id, "p2", "app.lua"))
      local staged_res = assert(thread.commit_step(th.id, "p2"))
      assert(staged_res.committed == false and staged_res.reason == "dirty_baseline")
      assert(staged_res.message:find("wip.lua", 1, true) ~= nil)
      assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == b2.head_sha)
      assert(util.run_git(repo, { "reset", "-q", "HEAD", "--", "wip.lua" }))
      assert(util.run_git(repo, { "checkout", "--", "wip.lua", "app.lua" }))

      vim.fn.writefile({ "scratch" }, repo .. "/scratch.txt")
      local b3 = assert(thread.begin_step_commit(th.id, "p3"))
      vim.fn.writefile({ "return 3" }, repo .. "/app.lua")
      assert(thread.record_step_write(th.id, "p3", "app.lua"))
      local untracked_res = assert(thread.commit_step(th.id, "p3"))
      assert(untracked_res.committed == false and untracked_res.reason == "dirty_baseline")
      assert(untracked_res.message:find("scratch.txt", 1, true) ~= nil)
      assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == b3.head_sha)
    end)
  end
)

test("step commit fails closed on unattributed workspace files", function()
  with_workspace("step-commit-unattributed", function(ws, repo)
    local th = assert(thread.create({ ws_id = ws.id, title = "UnattributedGuard" }))
    local baseline = assert(thread.begin_step_commit(th.id, "p1"))

    vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua"))
    vim.fn.writefile({ "rogue" }, repo .. "/external.lua")

    local unknown_res = assert(thread.commit_step(th.id, "p1"))
    assert(unknown_res.committed == false and unknown_res.reason == "unknown_write_set")
    assert(vim.deep_equal(unknown_res.unknown_paths, { "external.lua" }))
    assert(unknown_res.message:find("external.lua", 1, true) ~= nil)
    assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == baseline.head_sha)
    assert(vim.trim(assert(util.run_git(repo, { "diff", "--cached", "--name-only" }))) == "")
  end)
end)

test("step commit fails closed on pre-staged git index entries added during step", function()
  helpers.with_workspace({
    prefix = "step-commit-prestaged",
    files = {
      ["app.lua"] = { "return 1" },
      ["other.lua"] = { "return 'base'" },
    },
  }, function(ctx)
    local ws, repo = ctx.ws, ctx.repo
    local th = assert(thread.create({ ws_id = ws.id, title = "PreStagedGuard" }))
    local baseline = assert(thread.begin_step_commit(th.id, "p1"))

    vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua"))
    vim.fn.writefile({ "return 'staged'" }, repo .. "/other.lua")
    assert(util.run_git(repo, { "add", "--", "other.lua" }))

    local staged_res = assert(thread.commit_step(th.id, "p1"))
    assert(staged_res.committed == false and staged_res.reason == "external_change")
    assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == baseline.head_sha)
    assert(
      vim.trim(assert(util.run_git(repo, { "diff", "--cached", "--name-only" }))) == "other.lua"
    )
  end)
end)

test("step commit fails closed when unknown write is explicitly recorded", function()
  with_workspace("step-commit-explicit-unknown", function(ws, repo)
    local th = assert(thread.create({ ws_id = ws.id, title = "ExplicitUnknownGuard" }))
    local baseline = assert(thread.begin_step_commit(th.id, "p1"))

    vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua"))
    assert(thread.record_step_unknown_write(th.id, "p1", "bash command executed"))

    local tool_res = assert(thread.commit_step(th.id, "p1"))
    assert(tool_res.committed == false and tool_res.reason == "unknown_write_set")
    assert(tool_res.message:find("bash command executed", 1, true) ~= nil)
    assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == baseline.head_sha)
  end)
end)

test("step commit fails closed when HEAD drifts externally during step", function()
  with_workspace("step-commit-head-drift", function(ws, repo)
    local th = assert(thread.create({ ws_id = ws.id, title = "HeadDriftGuard" }))
    assert(thread.begin_step_commit(th.id, "p1"))

    vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua"))
    vim.fn.writefile({ "external commit" }, repo .. "/side.txt")
    assert(util.run_git(repo, { "add", "--", "side.txt" }))
    assert(util.run_git(repo, { "commit", "-m", "external head advance" }))

    local head_res = assert(thread.commit_step(th.id, "p1"))
    assert(head_res.committed == false and head_res.reason == "external_change")
    assert(head_res.message:find("HEAD moved", 1, true) ~= nil)
  end)
end)

test("config rejects non-boolean plans.auto_commit", function()
  local saved_cfg = vim.deepcopy(config.get())
  local ok_bad = pcall(config.apply, { plans = { auto_commit = "yes" } })
  config.apply(saved_cfg)
  assert(not ok_bad, "non-boolean plans.auto_commit must be rejected")
end)

test("step commit refuses when plans.auto_commit is disabled globally or per-call", function()
  with_workspace("step-commit-toggle", function(ws, repo)
    local saved_cfg = vim.deepcopy(config.get())
    local th = assert(thread.create({ ws_id = ws.id, title = "ToggleGuard" }))
    local baseline = assert(thread.begin_step_commit(th.id, "p1"))
    vim.fn.writefile({ "updated" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua"))

    local ok, err = pcall(function()
      config.apply(vim.tbl_deep_extend("force", vim.deepcopy(saved_cfg), {
        plans = { auto_commit = false },
      }))
      local global_off = assert(thread.commit_step(th.id, "p1"))
      assert(global_off.committed == false and global_off.reason == "auto_commit_disabled")
      assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == baseline.head_sha)

      config.apply(vim.tbl_deep_extend("force", vim.deepcopy(saved_cfg), {
        plans = { auto_commit = true },
      }))
      local per_call_off = assert(thread.commit_step(th.id, "p1", { auto_commit = false }))
      assert(per_call_off.committed == false and per_call_off.reason == "auto_commit_disabled")
      assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == baseline.head_sha)
    end)
    config.apply(saved_cfg)
    assert(ok, err)
  end)
end)

test("step commit refuses on read-only workspace", function()
  with_workspace("step-commit-ro", function(ws, repo)
    local th = assert(thread.create({ ws_id = ws.id, title = "ReadOnlyCommitGuard" }))
    local baseline = assert(thread.begin_step_commit(th.id, "p1"))
    vim.fn.writefile({ "updated" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua"))

    ws.store.read_only = true
    local ro_res = assert(thread.commit_step(th.id, "p1"))
    ws.store.read_only = false
    assert(ro_res.committed == false and ro_res.reason == "read_only")
    assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == baseline.head_sha)
  end)
end)

test(
  "step commit attributes real Pi RPC tool_execution_end via tool_call_id without path or args",
  function()
    with_workspace("step-commit-rpc-tool-call-id", function(ws, repo)
      local end_events = {}
      thread.on_event(function(ev)
        if ev.type == "tool_execution_end" then
          table.insert(end_events, ev)
        end
      end)

      local th = assert(thread.create({ ws_id = ws.id, title = "RpcToolCallId" }))
      local baseline = assert(thread.begin_step_commit(th.id, "p1"))

      assert(thread.send(th.id, "EDIT_RPC:app.lua:written-via-real-rpc"))
      assert(vim.wait(3000, function()
        return th.status == "idle"
      end))

      assert(#end_events == 1)
      assert(type(end_events[1].tool_call_id) == "string" and end_events[1].tool_call_id ~= "")
      assert(end_events[1].args == nil)
      assert(type(end_events[1].result) == "table" and end_events[1].result.path == nil)

      local res = assert(thread.commit_step(th.id, "p1", { message = "feat: rpc attribution" }))
      assert(res.committed == true, tostring(res.message))
      assert(res.sha ~= nil and res.sha ~= baseline.head_sha)
      assert(vim.deep_equal(res.files, { "app.lua" }))
      assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == res.sha)
    end)
  end
)

test(
  "step commit observes live tool events to attribute writes and fail closed on unknown tools",
  function()
    with_workspace("step-commit-live-tools", function(ws, repo)
      local th = assert(thread.create({ ws_id = ws.id, title = "LiveToolCommit" }))
      local baseline = assert(thread.begin_step_commit(th.id, "p1"))

      assert(thread.send(th.id, "EDIT:app.lua:written-by-tool"))
      assert(vim.wait(3000, function()
        return th.status == "idle"
      end))

      local ok_res = assert(thread.commit_step(th.id, "p1", { message = "feat: live tool write" }))
      assert(ok_res.committed == true and ok_res.sha ~= baseline.head_sha)
      assert(vim.deep_equal(ok_res.files, { "app.lua" }))

      local b2 = assert(thread.begin_step_commit(th.id, "p2"))
      assert(thread.send(th.id, "SUBAGENT:unknown-side-effects"))
      assert(vim.wait(3000, function()
        return th.status == "idle"
      end))

      local fail_res = assert(thread.commit_step(th.id, "p2"))
      assert(fail_res.committed == false and fail_res.reason == "unknown_write_set")
      assert(fail_res.message:find("subagent", 1, true) ~= nil)
      assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == b2.head_sha)
    end)
  end
)

test(
  "plan lifecycle captures baseline, auto-commits on done, and stores PR report on completion",
  function()
    helpers.with_workspace({
      prefix = "step-commit-lifecycle",
      files = {
        ["a.lua"] = { "return 1" },
        ["b.lua"] = { "return 1" },
      },
    }, function(ctx)
      local ws, repo = ctx.ws, ctx.repo
      local committed_events, refused_events, report_events = {}, {}, {}
      thread.on_event(function(ev)
        if ev.type == "step_committed" then
          table.insert(committed_events, ev)
        elseif ev.type == "step_commit_refused" then
          table.insert(refused_events, ev)
        elseif ev.type == "plan_pr_report_ready" then
          table.insert(report_events, ev)
        end
      end)

      local th = assert(thread.create({ ws_id = ws.id, title = "LifecyclePlan" }))
      local head_initial = vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" })))

      local p1 = assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "End-to-end plan lifecycle",
          items = {
            { id = "s1", title = "Implement step one", status = "in_progress" },
            { id = "s2", title = "Implement step two", status = "pending", blocked_by = { "s1" } },
          },
        })
      ))
      assert(thread.get_plan_pr_report(th.id) == nil)

      vim.fn.writefile({ "return 2" }, repo .. "/a.lua")
      assert(thread.record_step_write(th.id, "s1", "a.lua") == "a.lua")
      local done1 = assert(thread.record_plan_step(th.id, "s1", {
        status = "done",
        summary = "Finished step one",
        commit_subject = "feat: step one",
        verification = { command = "make test", result = "passed", ok = true },
      }, { item_status = "done", expected_revision = p1.revision }))
      assert(#committed_events == 1 and committed_events[1].step_id == "s1")
      local sha1 = committed_events[1].sha
      assert(sha1 ~= nil and sha1 ~= head_initial)
      assert(done1.refs and done1.refs.commits and done1.refs.commits[1] == sha1)
      assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == sha1)
      assert(thread.get_plan_pr_report(th.id) == nil)

      local cur = assert(thread.get_plan(th.id))
      cur.items[2].status = "in_progress"
      assert(thread.set_plan(th.id, cur, { expected_revision = cur.revision }))

      vim.fn.writefile({ "return 99" }, repo .. "/b.lua")
      local done2 = assert(thread.record_plan_step(th.id, "s2", {
        status = "done",
        summary = "Finished step two without attribution",
      }, { item_status = "done" }))
      assert(done2.status == "done")
      assert(#refused_events == 1 and refused_events[1].step_id == "s2")
      assert(refused_events[1].reason == "unknown_write_set")
      assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == sha1)

      assert(#report_events == 1)
      local stored_report = assert(thread.get_plan_pr_report(th.id))
      assert(stored_report.completed == true)
      assert(stored_report.counts.done == 2 and stored_report.counts.incomplete == 0)
      assert(#stored_report.commits == 1 and stored_report.commits[1].sha == sha1)
      assert(stored_report.summary:find("End-to-end plan lifecycle", 1, true) ~= nil)
      assert(th.plan_pr_report ~= nil and th.plan_pr_report.completed == true)

      local saved_id = th.id
      ws.store:close()
      helpers.reset_all_modules()

      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      assert(thread.restore_workspace(ws2))
      local restored_report = assert(thread.get_plan_pr_report(saved_id))
      assert(restored_report.completed == true and restored_report.commits[1].sha == sha1)
    end)
  end
)

test("build_plan_pr_report generates PR-ready summary, changes, and test notes", function()
  helpers.with_workspace({
    prefix = "step-commit-report",
    files = {
      ["a.lua"] = { "return 1" },
      ["b.lua"] = { "return 1" },
    },
  }, function(ctx)
    local ws, repo = ctx.ws, ctx.repo
    local th = assert(thread.create({ ws_id = ws.id, title = "ReportThread" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Deliver B3-3 step commit pipeline",
        items = {
          {
            id = "s1",
            title = "Add baseline capture",
            completion = "unit tests pass",
            status = "in_progress",
          },
          {
            id = "s2",
            title = "Add PR report builder",
            completion = "markdown formatted",
            status = "pending",
            blocked_by = { "s1" },
          },
        },
      })
    ))

    assert(thread.begin_step_commit(th.id, "s1"))
    vim.fn.writefile({ "return 2" }, repo .. "/a.lua")
    assert(thread.record_step_write(th.id, "s1", "a.lua"))
    local c1 = assert(thread.commit_step(th.id, "s1", { message = "feat: baseline capture" }))
    assert(c1.committed == true)
    assert(thread.record_plan_step(th.id, "s1", {
      status = "done",
      summary = "Captured baseline snapshot and hashes",
      verification = { command = "make test", result = "44/44 passed", ok = true },
    }, { item_status = "done" }))

    local req_res, req_err = thread.build_plan_pr_report(th.id, { require_complete = true })
    assert(req_res == nil and req_err:find("incomplete", 1, true) ~= nil)

    local partial = assert(thread.build_plan_pr_report(th.id))
    assert(
      partial.completed == false and partial.counts.done == 1 and partial.counts.incomplete == 1
    )

    assert(thread.begin_step_commit(th.id, "s2"))
    vim.fn.writefile({ "return 2" }, repo .. "/b.lua")
    assert(thread.record_step_write(th.id, "s2", "b.lua"))
    local c2 = assert(thread.commit_step(th.id, "s2", { message = "feat: pr report builder" }))
    assert(c2.committed == true)
    assert(thread.record_plan_step(th.id, "s2", {
      status = "done",
      summary = "Formatted PR summary, changes, and test notes",
      verification = { command = "make check", result = "0 warnings", ok = true },
    }, { item_status = "done" }))

    local report = assert(thread.build_plan_pr_report(th.id, { require_complete = true }))
    assert(report.completed == true)
    assert(report.counts.total == 2 and report.counts.done == 2 and report.counts.incomplete == 0)
    assert(#report.commits == 2)
    assert(vim.deep_equal(report.changed_files, { "a.lua", "b.lua" }))

    assert(report.summary:find("Deliver B3-3 step commit pipeline", 1, true) ~= nil)
    assert(report.summary:find(c1.short_sha, 1, true) ~= nil)
    assert(report.summary:find(c2.short_sha, 1, true) ~= nil)

    assert(report.changes:find("`a.lua`", 1, true) ~= nil)
    assert(report.changes:find("`b.lua`", 1, true) ~= nil)
    assert(report.changes:find("Add baseline capture", 1, true) ~= nil)
    assert(report.changes:find("Add PR report builder", 1, true) ~= nil)

    assert(report.tests:find("`make test` (passed): 44/44 passed", 1, true) ~= nil)
    assert(report.tests:find("`make check` (passed): 0 warnings", 1, true) ~= nil)

    assert(report.markdown:find("## Summary", 1, true) ~= nil)
    assert(report.markdown:find("## Changes", 1, true) ~= nil)
    assert(report.markdown:find("## Testing", 1, true) ~= nil)
  end)
end)

test(
  "step commit blocks when a transient concurrent actor runs mid-step or at step start",
  function()
    with_workspace("step-commit-transient-actor", function(ws, repo)
      local th1 = assert(thread.create({ ws_id = ws.id, title = "StepOwner" }))
      local th2 = assert(thread.create({ ws_id = ws.id, title = "TransientPeer" }))

      local b1 = assert(thread.begin_step_commit(th1.id, "p1"))
      assert(thread.send(th2.id, "quick transient peer turn"))
      assert(vim.wait(3000, function()
        return th2.status == "idle" and #th2.messages >= 2
      end))
      vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
      assert(thread.record_step_write(th1.id, "p1", "app.lua"))

      local peer_res = assert(thread.commit_step(th1.id, "p1"))
      assert(peer_res.committed == false and peer_res.reason == "active_thread")
      assert(peer_res.message:find(th2.id, 1, true) ~= nil)
      assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == b1.head_sha)
      assert(util.run_git(repo, { "checkout", "--", "app.lua" }))

      local b2 = assert(thread.begin_step_commit(th1.id, "p2"))
      local sub_run = assert(subagents.spawn({
        goal = "transient same-workspace check",
        workspace = { mode = "current" },
      }, { source_workspace_id = ws.id }))
      assert(sub_run.execution_workspace_id == ws.id)
      wait_run_terminal(sub_run.run_id)
      assert(#subagents.active_runs(ws.id) == 0)

      vim.fn.writefile({ "return 3" }, repo .. "/app.lua")
      assert(thread.record_step_write(th1.id, "p2", "app.lua"))

      local sub_res = assert(thread.commit_step(th1.id, "p2"))
      assert(sub_res.committed == false and sub_res.reason == "subagent_run")
      assert(sub_res.message:find(sub_run.run_id, 1, true) ~= nil)
      assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == b2.head_sha)
      assert(util.run_git(repo, { "checkout", "--", "app.lua" }))

      assert(thread.send(th2.id, "HOLD:busy-at-step-start"))
      assert(th2.status == "running")
      local b3 = assert(thread.begin_step_commit(th1.id, "p3"))
      assert(thread.stop(th2.id))
      assert(th2.status == "idle")

      vim.fn.writefile({ "return 4" }, repo .. "/app.lua")
      assert(thread.record_step_write(th1.id, "p3", "app.lua"))

      local start_res = assert(thread.commit_step(th1.id, "p3"))
      assert(start_res.committed == false and start_res.reason == "active_thread")
      assert(start_res.message:find(th2.id, 1, true) ~= nil)
      assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == b3.head_sha)
    end)
  end
)

test(
  "step commit rejects failed write tools and post-tool external modifications on attributed files",
  function()
    with_workspace("step-commit-post-tool-hash", function(ws, repo)
      local th = assert(thread.create({ ws_id = ws.id, title = "PostToolHashGuard" }))

      local b1 = assert(thread.begin_step_commit(th.id, "p1"))
      assert(thread.send(th.id, "EDIT_FAIL:app.lua:partial-failed-write"))
      assert(vim.wait(3000, function()
        return th.status == "idle"
      end))

      local fail_res = assert(thread.commit_step(th.id, "p1"))
      assert(fail_res.committed == false and fail_res.reason == "unknown_write_set")
      assert(vim.deep_equal(fail_res.unknown_paths, { "app.lua" }))
      assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == b1.head_sha)
      assert(util.run_git(repo, { "checkout", "--", "app.lua" }))

      local b2 = assert(thread.begin_step_commit(th.id, "p2"))
      assert(thread.send(th.id, "EDIT_RPC:app.lua:agent-written"))
      assert(vim.wait(3000, function()
        return th.status == "idle"
      end))

      vim.fn.writefile({ "external-tamper" }, repo .. "/app.lua")
      local ext_res = assert(thread.commit_step(th.id, "p2"))
      assert(ext_res.committed == false and ext_res.reason == "external_modification_after_tool")
      assert(ext_res.message:find("app.lua", 1, true) ~= nil)
      assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == b2.head_sha)
      assert(util.run_git(repo, { "checkout", "--", "app.lua" }))

      local opened = assert(workspace.open_file_safely(repo .. "/app.lua"))
      local b3 = assert(thread.begin_step_commit(th.id, "p3"))
      assert(thread.send(th.id, "EDIT_RPC:app.lua:agent-v2"))
      assert(vim.wait(3000, function()
        return th.status == "idle"
      end))

      vim.api.nvim_buf_set_lines(opened.buf, 0, -1, false, { "agent-v2-user-edit" })
      vim.api.nvim_buf_call(opened.buf, function()
        vim.cmd("silent write")
      end)
      local saved_res = assert(thread.commit_step(th.id, "p3"))
      assert(
        saved_res.committed == false and saved_res.reason == "external_modification_after_tool"
      )
      assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == b3.head_sha)
    end)
  end
)

test("build_plan_pr_report does not mutate or persist when workspace.is_read_only", function()
  with_workspace("step-commit-report-ro", function(ws, repo)
    local th = assert(thread.create({ ws_id = ws.id, title = "ReadOnlyReportThread" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Verify read-only report guard",
        items = { { id = "s1", title = "Pending step", status = "pending" } },
      })
    ))
    assert(thread.get_plan_pr_report(th.id) == nil)
    local raw_before = helpers.read_file(repo .. "/.pide/threads.json")

    ws.read_only = true
    local report, err = thread.build_plan_pr_report(th.id)
    ws.read_only = false

    assert(report ~= nil and err == nil)
    assert(th.plan_pr_report == nil)
    assert(thread.get_plan_pr_report(th.id) == nil)
    assert(helpers.read_file(repo .. "/.pide/threads.json") == raw_before)
  end)
end)

local function count_trace_commands(entries, cmd_type)
  local n = 0
  for _, rec in ipairs(entries or {}) do
    if rec.kind == "command" and rec.type == cmd_type then
      n = n + 1
    end
  end
  return n
end

local function trace_contains_text(entries, needle)
  for _, rec in ipairs(entries or {}) do
    if type(rec.message) == "string" and rec.message:find(needle, 1, true) then
      return true
    end
  end
  return false
end

test(
  "all plan mutation entry points produce identical baselines, revisions, commits, "
    .. "reports, and events",
  function()
    local function run_via(mode)
      local result = {}
      helpers.with_workspace({
        prefix = "plan-parity-" .. mode,
        files = { ["app.lua"] = { "return 1" } },
      }, function(ctx)
        local ws, repo = ctx.ws, ctx.repo
        local events = {}
        thread.on_event(function(ev)
          if
            ev.type == "plan_changed"
            or ev.type == "step_committed"
            or ev.type == "step_commit_refused"
            or ev.type == "plan_pr_report_ready"
          then
            table.insert(events, ev.type)
          end
        end)

        local th = assert(thread.create({ ws_id = ws.id, title = "Parity-" .. mode }))
        assert(thread.set_plan(
          th.id,
          thread.new_plan({
            goal = "Parity goal",
            items = { { id = "s1", title = "Step one", status = "pending" } },
          })
        ))

        if mode == "set_plan" then
          local cur = assert(thread.get_plan(th.id))
          cur.items[1].status = "in_progress"
          assert(thread.set_plan(th.id, cur, { expected_revision = cur.revision }))
        elseif mode == "apply_plan_patch" then
          local res = assert(thread.apply_plan_patch(th.id, {
            expected_revision = 1,
            ops = { { op = "set_status", id = "s1", status = "in_progress" } },
          }))
          assert(res.ok == true)
        elseif mode == "record_plan_step" then
          assert(thread.record_plan_step(th.id, "s1", {
            status = "running",
          }, { item_status = "in_progress", expected_revision = 1 }))
        elseif mode == "plan_view" then
          assert(ui.open_plan_view({ thread_id = th.id }))
          local pv = assert(ui.current_plan_view())
          vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["s1"], 0 })
          vim.api.nvim_feedkeys("x", "x", false)
          select_picker_row(1)
        end

        local attr_start = assert(thread.get_step_attribution_status(th.id, "s1"))
        assert(attr_start.status == "active_baseline")

        vim.fn.writefile({ "return 42" }, repo .. "/app.lua")
        assert(thread.record_step_write(th.id, "s1", "app.lua") == "app.lua")

        if mode == "set_plan" then
          local cur = assert(thread.get_plan(th.id))
          cur.items[1].status = "done"
          assert(thread.set_plan(th.id, cur, { expected_revision = cur.revision }))
        elseif mode == "apply_plan_patch" then
          local res = assert(thread.apply_plan_patch(th.id, {
            expected_revision = 2,
            ops = { { op = "set_status", id = "s1", status = "done" } },
          }))
          assert(res.ok == true and res.plan_result.ok == true)
        elseif mode == "record_plan_step" then
          assert(thread.record_plan_step(th.id, "s1", {
            status = "done",
          }, { item_status = "done", expected_revision = 2 }))
        elseif mode == "plan_view" then
          local pv = assert(ui.current_plan_view())
          vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["s1"], 0 })
          vim.api.nvim_feedkeys("x", "x", false)
          select_picker_row(2)
        end

        -- Duplicate/idempotent transition must not emit extra events, reports, or commits.
        local event_count_before = #events
        local commit_count_before =
          tonumber(vim.trim(assert(util.run_git(repo, { "rev-list", "--count", "HEAD" }))))
        if mode == "set_plan" then
          local cur = assert(thread.get_plan(th.id))
          local dup_plan, dup_err, dup_tr =
            thread.set_plan(th.id, cur, { expected_revision = cur.revision })
          assert(dup_plan ~= nil and dup_err == nil and dup_tr.idempotent == true)
        elseif mode == "apply_plan_patch" then
          local dup_res = assert(thread.apply_plan_patch(th.id, {
            expected_revision = 3,
            ops = { { op = "set_status", id = "s1", status = "done" } },
          }))
          assert(dup_res.ok == true and dup_res.idempotent == true and dup_res.revision == 3)
        elseif mode == "record_plan_step" then
          local dup_step, dup_err, dup_tr = thread.record_plan_step(th.id, "s1", {
            status = "done",
          }, { item_status = "done", expected_revision = 3 })
          assert(dup_step ~= nil and dup_err == nil and dup_tr.idempotent == true)
        elseif mode == "plan_view" then
          local pv = assert(ui.current_plan_view())
          vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["s1"], 0 })
          vim.api.nvim_feedkeys("x", "x", false)
          select_picker_row(2)
          local dup_tr = assert(thread.get_last_plan_transition(th.id))
          assert(dup_tr.idempotent == true and dup_tr.revision == 3)
          vim.api.nvim_feedkeys("q", "x", false)
        end
        assert(#events == event_count_before, "idempotent transition emitted duplicate events")
        assert(
          tonumber(vim.trim(assert(util.run_git(repo, { "rev-list", "--count", "HEAD" }))))
            == commit_count_before,
          "idempotent transition created duplicate commit"
        )

        local final_plan = assert(thread.get_plan(th.id))
        local report = assert(thread.get_plan_pr_report(th.id))
        local tree_files = util.split_lines(
          vim.trim(assert(util.run_git(repo, { "show", "--name-only", "--format=", "HEAD" })))
        )
        table.sort(tree_files)

        result.revision = final_plan.revision
        result.events = events
        result.tree_files = tree_files
        result.report_completed = report.completed
        result.report_files = report.changed_files
        result.commit_count = #report.commits
        result.step_rev = final_plan.items[1].steps[#final_plan.items[1].steps].revision
      end)
      return result
    end

    local r_set = run_via("set_plan")
    local r_patch = run_via("apply_plan_patch")
    local r_record = run_via("record_plan_step")
    local r_view = run_via("plan_view")

    assert(vim.deep_equal(r_set, r_patch), "set_plan and apply_plan_patch diverged")
    assert(vim.deep_equal(r_set, r_record), "set_plan and record_plan_step diverged")
    assert(vim.deep_equal(r_set, r_view), "set_plan and plan_view diverged")
    assert(r_set.revision == 3)
    assert(vim.deep_equal(r_set.tree_files, { "app.lua" }))
    assert(r_set.report_completed == true and r_set.commit_count == 1 and r_set.step_rev == 1)
    assert(vim.deep_equal(r_set.events, {
      "plan_changed",
      "plan_changed",
      "plan_changed",
      "step_committed",
      "plan_pr_report_ready",
    }))
  end
)

test("plan patch cannot bypass disabled plans.auto_commit or inject commit flags", function()
  helpers.with_workspace({
    prefix = "plan-patch-auto-commit-guard",
    files = { ["app.lua"] = { "return 1" } },
  }, function(ctx)
    local saved_cfg = vim.deepcopy(config.get())
    local ws, repo = ctx.ws, ctx.repo
    local ok, err = pcall(function()
      local th = assert(thread.create({ ws_id = ws.id, title = "PatchAuthGuard" }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Respect auto_commit config",
          items = { { id = "p1", title = "Step 1", status = "in_progress" } },
        })
      ))
      local head_before = vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" })))

      local bad_field = thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        auto_commit = true,
        ops = { { op = "set_status", id = "p1", status = "done" } },
      })
      assert(bad_field.ok == false and bad_field.code == "invalid_patch")

      vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
      assert(thread.record_step_write(th.id, "p1", "app.lua") == "app.lua")

      config.apply(vim.tbl_deep_extend("force", vim.deepcopy(saved_cfg), {
        plans = { auto_commit = false },
      }))
      local res = assert(thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "set_status", id = "p1", status = "done" } },
      }, { allow_auto_commit = true }))
      assert(res.ok == true and res.revision == 2)
      assert(res.step_outcomes[1].status == "skipped")
      assert(res.step_outcomes[1].reason == "auto_commit_disabled")
      assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == head_before)
    end)
    config.apply(saved_cfg)
    assert(ok, err)
  end)
end)

test(
  "combined step A completion and step B start commits A first then captures clean baseline for B",
  function()
    for _, mode in ipairs({ "set_plan", "apply_plan_patch" }) do
      helpers.with_workspace({
        prefix = "plan-combined-" .. mode,
        files = {
          ["a.lua"] = { "return 'a1'" },
          ["b.lua"] = { "return 'b1'" },
        },
      }, function(ctx)
        local ws, repo = ctx.ws, ctx.repo
        local th = assert(thread.create({ ws_id = ws.id, title = "Combined-" .. mode }))
        assert(thread.set_plan(
          th.id,
          thread.new_plan({
            goal = "Sequential steps in combined update",
            items = {
              { id = "A", title = "Step A", status = "in_progress" },
              { id = "B", title = "Step B", status = "pending", blocked_by = { "A" } },
            },
          })
        ))

        vim.fn.writefile({ "return 'a2'" }, repo .. "/a.lua")
        assert(thread.record_step_write(th.id, "A", "a.lua") == "a.lua")

        local tr
        if mode == "set_plan" then
          local cur = assert(thread.get_plan(th.id))
          cur.items[1].status = "done"
          cur.items[2].status = "in_progress"
          local saved, err, t = thread.set_plan(th.id, cur, { expected_revision = cur.revision })
          assert(saved ~= nil and err == nil)
          tr = t
        else
          tr = assert(thread.apply_plan_patch(th.id, {
            expected_revision = 1,
            ops = {
              { op = "set_status", id = "A", status = "done" },
              { op = "set_status", id = "B", status = "in_progress" },
            },
          }))
          assert(tr.ok == true)
        end

        local sha_a = assert(tr.step_outcomes[1].sha)
        assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == sha_a)
        local files_a = util.split_lines(
          vim.trim(assert(util.run_git(repo, { "show", "--name-only", "--format=", sha_a })))
        )
        assert(vim.deep_equal(files_a, { "a.lua" }))

        local b_attr = assert(thread.get_step_attribution_status(th.id, "B"))
        assert(b_attr.status == "active_baseline" and b_attr.head_sha == sha_a)

        vim.fn.writefile({ "return 'b2'" }, repo .. "/b.lua")
        assert(thread.record_step_write(th.id, "B", "b.lua") == "b.lua")
        local done_b = assert(thread.apply_plan_patch(th.id, {
          expected_revision = 2,
          ops = { { op = "set_status", id = "B", status = "done" } },
        }))
        assert(done_b.ok == true)
        local sha_b = assert(done_b.step_outcomes[1].sha)
        assert(sha_b ~= sha_a)
        assert(vim.trim(assert(util.run_git(repo, { "rev-parse", sha_b .. "^1" }))) == sha_a)
        local files_b = util.split_lines(
          vim.trim(assert(util.run_git(repo, { "show", "--name-only", "--format=", sha_b })))
        )
        assert(vim.deep_equal(files_b, { "b.lua" }))
      end)
    end
  end
)

test(
  "unified next_plan_item_id scans both items and loose gaps across patch and plan_view",
  function()
    with_workspace("plan-id-gaps", function(ws)
      local th = assert(thread.create({ ws_id = ws.id, title = "IdGapThread" }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Fill ID gaps across buckets",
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
      ))

      local cur = assert(thread.get_plan(th.id))
      assert(thread.next_plan_item_id(cur, { loose = false }) == "p4")
      assert(thread.next_plan_item_id(cur, { loose = true }) == "l2")

      local patched = assert(thread.apply_plan_patch(th.id, {
        expected_revision = cur.revision,
        ops = {
          { op = "add_item", item = { title = "Patched formal" } },
          { op = "add_item", loose = true, item = { title = "Patched loose" } },
        },
      }))
      assert(patched.ok == true)
      assert(thread.find_plan_item(patched.plan, "p4") ~= nil)
      assert(thread.find_plan_item(patched.plan, "l2") ~= nil)

      assert(thread.apply_plan_patch(th.id, {
        expected_revision = patched.revision,
        ops = { { op = "remove_item", id = "p2" } },
      }).ok == true)

      assert(ui.open_plan_view({ thread_id = th.id }))
      vim.api.nvim_feedkeys("a", "x", false)
      local input = assert(ui.floats.active_floats()[1])
      vim.api.nvim_buf_set_lines(input.buf, 0, -1, false, { "UI gap formal" })
      input.submit()

      local after_ui = assert(thread.get_plan(th.id))
      local ui_item = assert(thread.find_plan_item(after_ui, "p2"))
      assert(ui_item.title == "UI gap formal")
    end)
  end
)

test(
  "reopening an approved step creates a new revision requiring re-approval "
    .. "and preserves historical report and SHA",
  function()
    for _, reopen_via in ipairs({
      "set_plan",
      "apply_plan_patch",
      "reopen_plan_step",
      "plan_view",
    }) do
      helpers.with_workspace({
        prefix = "plan-reopen-approved-" .. reopen_via,
        files = { ["app.lua"] = { "return 1" } },
      }, function(ctx)
        local ws, repo = ctx.ws, ctx.repo
        local th = assert(thread.create({ ws_id = ws.id, title = "Reopen-" .. reopen_via }))
        assert(thread.set_plan(
          th.id,
          thread.new_plan({
            goal = "Approve then reopen",
            items = { { id = "s1", title = "Core feature", status = "in_progress" } },
          })
        ))

        vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
        assert(thread.record_step_write(th.id, "s1", "app.lua") == "app.lua")
        local rev1 = assert(thread.record_plan_step(th.id, "s1", {
          status = "done",
          summary = "Initial approved pass",
          review = { review_run_id = "rev-1", status = "approved" },
        }, { item_status = "done", expected_revision = 1 }))
        local sha1 = assert(rev1.refs.commits[1])

        local old_report = assert(thread.get_plan_pr_report(th.id))
        assert(old_report.completed == true and old_report.plan_revision == 2)
        assert(old_report.step_revisions.s1 == 1)
        assert(#old_report.commits == 1 and old_report.commits[1].sha == sha1)
        assert(old_report.commits[1].step_revision == 1)

        if reopen_via == "set_plan" then
          local cur = assert(thread.get_plan(th.id))
          cur.items[1].status = "in_progress"
          assert(thread.set_plan(th.id, cur, { expected_revision = cur.revision }))
        elseif reopen_via == "apply_plan_patch" then
          local p = assert(thread.apply_plan_patch(th.id, {
            expected_revision = 2,
            ops = { { op = "set_status", id = "s1", status = "in_progress" } },
          }))
          assert(p.ok == true)
        elseif reopen_via == "reopen_plan_step" then
          assert(thread.reopen_plan_step(th.id, "s1", {
            status = "running",
            item_status = "in_progress",
            expected_revision = 2,
          }))
        elseif reopen_via == "plan_view" then
          assert(ui.open_plan_view({ thread_id = th.id }))
          local pv = assert(ui.current_plan_view())
          vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["s1"], 0 })
          vim.api.nvim_feedkeys("x", "x", false)
          select_picker_row(1)
          vim.api.nvim_feedkeys("q", "x", false)
        end

        local steps_after_reopen = assert(thread.get_plan_steps(th.id, "s1"))
        assert(#steps_after_reopen == 2)
        assert(
          steps_after_reopen[1].revision == 1 and steps_after_reopen[1].review.status == "approved"
        )
        assert(vim.deep_equal(steps_after_reopen[1].refs.commits, { sha1 }))
        assert(steps_after_reopen[2].revision == 2 and steps_after_reopen[2].review == nil)
        assert(steps_after_reopen[2].refs == nil)

        -- Old completed report stays archived under old revision; current report is nil
        -- while reopened.
        assert(thread.get_plan_pr_report(th.id) == nil)
        local hist = assert(thread.get_plan_pr_report_history(th.id))
        assert(#hist == 1 and hist[1].plan_revision == 2 and hist[1].step_revisions.s1 == 1)
        assert(hist[1].commits[1].sha == sha1)

        -- Fresh baseline is active for revision 2; completing rev 2 produces sha2 strictly
        -- on rev 2.
        vim.fn.writefile({ "return 3" }, repo .. "/app.lua")
        assert(thread.record_step_write(th.id, "s1", "app.lua") == "app.lua")
        local rev2 = assert(thread.record_plan_step(th.id, "s1", {
          status = "done",
          summary = "Reopened pass",
        }, { item_status = "done", expected_revision = 3 }))
        local sha2 = assert(rev2.refs.commits[1])
        assert(sha2 ~= sha1)

        local final_steps = assert(thread.get_plan_steps(th.id, "s1"))
        assert(vim.deep_equal(final_steps[1].refs.commits, { sha1 }))
        assert(final_steps[1].review.status == "approved")
        assert(vim.deep_equal(final_steps[2].refs.commits, { sha2 }))
        assert(final_steps[2].review == nil)

        local new_report = assert(thread.get_plan_pr_report(th.id))
        assert(new_report.plan_revision == 4 and new_report.step_revisions.s1 == 2)
        assert(#new_report.step_deltas[1].commits == 1)
        assert(new_report.step_deltas[1].commits[1].sha == sha2)
        assert(new_report.step_deltas[1].commits[1].step_revision == 2)
        assert(#new_report.step_deltas[1].historical_commits == 1)
        assert(new_report.step_deltas[1].historical_commits[1].sha == sha1)
      end)
    end
  end
)

test(
  "reopening approved step via record_plan_step or set_plan rejects in-place latest revision edit",
  function()
    helpers.with_workspace({
      prefix = "plan-reopen-reject-inplace",
      files = { ["app.lua"] = { "return 1" } },
    }, function(ctx)
      local ws, repo = ctx.ws, ctx.repo
      local th = assert(thread.create({ ws_id = ws.id, title = "ReopenRejectInPlace" }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Protect approved revision 1",
          items = { { id = "s1", title = "Core feature", status = "in_progress" } },
        })
      ))

      vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
      assert(thread.record_step_write(th.id, "s1", "app.lua") == "app.lua")
      local rev1 = assert(thread.record_plan_step(th.id, "s1", {
        status = "done",
        summary = "Initial approved pass",
        review = { review_run_id = "rev-1", status = "approved" },
      }, { item_status = "done", expected_revision = 1 }))
      local sha1 = assert(rev1.refs.commits[1])

      local rec_res, rec_err = thread.record_plan_step(th.id, "s1", {
        summary = "Overwritten summary",
      }, { item_status = "in_progress", expected_revision = 2 })
      assert(rec_res == nil and tostring(rec_err):find("reopen", 1, true) ~= nil)

      local cur = assert(thread.get_plan(th.id))
      cur.items[1].status = "in_progress"
      cur.items[1].steps[1].summary = "Mutated in place"
      cur.items[1].steps[1].review = nil
      local set_res, set_err, set_tr = thread.set_plan(th.id, cur, { expected_revision = 2 })
      assert(set_res == nil and tostring(set_err):find("finalized", 1, true) ~= nil)
      assert(set_tr.code == "invalid_step_history")

      local saved = assert(thread.get_plan(th.id))
      assert(saved.revision == 2 and saved.items[1].status == "done")
      local steps = assert(thread.get_plan_steps(th.id, "s1"))
      assert(#steps == 1)
      assert(steps[1].summary == "Initial approved pass")
      assert(steps[1].review.status == "approved")
      assert(vim.deep_equal(steps[1].refs.commits, { sha1 }))
    end)
  end
)

test(
  "commit succeeding before persistence failure inspects existing commit on retry "
    .. "without re-committing",
  function()
    helpers.with_workspace({
      prefix = "plan-commit-persist-retry",
      files = { ["app.lua"] = { "return 1" } },
    }, function(ctx)
      local ws, repo = ctx.ws, ctx.repo
      local th = assert(thread.create({ ws_id = ws.id, title = "PersistRetry" }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Idempotent retry after persist failure",
          items = { { id = "s1", title = "Step 1", status = "in_progress" } },
        })
      ))
      local count_before =
        tonumber(vim.trim(assert(util.run_git(repo, { "rev-list", "--count", "HEAD" }))))

      vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
      assert(thread.record_step_write(th.id, "s1", "app.lua") == "app.lua")

      local orig_write_json = ws.store.write_json
      ws.store.write_json = function()
        return false, "simulated disk full"
      end
      local fail_res, fail_err = thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "set_status", id = "s1", status = "done" } },
      })
      ws.store.write_json = orig_write_json

      assert(fail_res.ok == false and fail_res.code == "persist_failed")
      assert(tostring(fail_err):find("simulated disk full", 1, true) ~= nil)
      assert(assert(thread.get_plan(th.id)).revision == 1)

      local sha_after_fail = vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" })))
      local count_after_fail =
        tonumber(vim.trim(assert(util.run_git(repo, { "rev-list", "--count", "HEAD" }))))
      assert(count_after_fail == count_before + 1)

      local retry_res = assert(thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "set_status", id = "s1", status = "done" } },
      }))
      assert(retry_res.ok == true and retry_res.revision == 2)
      assert(retry_res.step_outcomes[1].status == "committed")
      assert(retry_res.step_outcomes[1].reused_existing == true)
      assert(retry_res.step_outcomes[1].sha == sha_after_fail)
      assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == sha_after_fail)
      assert(
        tonumber(vim.trim(assert(util.run_git(repo, { "rev-list", "--count", "HEAD" }))))
          == count_before + 1
      )
      local steps = assert(thread.get_plan_steps(th.id, "s1"))
      assert(vim.deep_equal(steps[1].refs.commits, { sha_after_fail }))
    end)
  end
)

test("step commit fails closed when git branch changes on same HEAD SHA", function()
  helpers.with_workspace({
    prefix = "plan-branch-switch",
    files = { ["app.lua"] = { "return 1" } },
  }, function(ctx)
    local ws, repo = ctx.ws, ctx.repo
    local th = assert(thread.create({ ws_id = ws.id, title = "BranchSwitch" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Detect branch switch on same SHA",
        items = { { id = "s1", title = "Active step", status = "in_progress" } },
      })
    ))
    local head_initial = vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" })))

    vim.fn.writefile({ "return 10" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "s1", "app.lua") == "app.lua")
    assert(util.run_git(repo, { "checkout", "-q", "-b", "alt-branch" }))

    local branch_res = assert(thread.commit_step(th.id, "s1"))
    assert(branch_res.committed == false and branch_res.reason == "external_change")
    assert(branch_res.message:find("branch", 1, true) ~= nil)
    assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == head_initial)
  end)
end)

test(
  "restart marks in_progress step baseline_missing and commits cleanly on reopened revision",
  function()
    helpers.with_workspace({
      prefix = "plan-restart-baseline-missing",
      files = { ["app.lua"] = { "return 1" } },
    }, function(ctx)
      local ws, repo = ctx.ws, ctx.repo
      local th = assert(thread.create({ ws_id = ws.id, title = "RestartBaseline" }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Verify restart baseline safety",
          items = { { id = "s1", title = "Active step", status = "in_progress" } },
        })
      ))
      local saved_id = th.id
      local head_initial = vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" })))

      ws.store:close()
      helpers.reset_all_modules()

      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      assert(util.path_eq(ws2.root, util.normalize_path(repo)))
      assert(thread.restore_workspace(ws2))

      local status = assert(thread.get_step_attribution_status(saved_id, "s1"))
      assert(status.status == "needs_manual_review" and status.reason == "baseline_missing")

      vim.fn.writefile({ "return 99" }, repo .. "/app.lua")
      local refused_events = {}
      thread.on_event(function(ev)
        if ev.type == "step_commit_refused" then
          table.insert(refused_events, ev)
        end
      end)
      local done_res = assert(thread.apply_plan_patch(saved_id, {
        expected_revision = 1,
        ops = { { op = "set_status", id = "s1", status = "done" } },
      }))
      assert(done_res.ok == true)
      assert(done_res.step_outcomes[1].status == "refused")
      assert(done_res.step_outcomes[1].reason == "baseline_missing")
      assert(done_res.step_outcomes[1].needs_manual_review == true)
      assert(#refused_events == 1 and refused_events[1].reason == "baseline_missing")
      assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == head_initial)
      assert(vim.trim(assert(util.run_git(repo, { "diff", "--cached", "--name-only" }))) == "")
      assert(vim.fn.readfile(repo .. "/app.lua")[1] == "return 99")

      assert(util.run_git(repo, { "checkout", "--", "app.lua" }))
      local rev2 = assert(thread.reopen_plan_step(saved_id, "s1", {
        status = "running",
        item_status = "in_progress",
        expected_revision = 2,
      }))
      assert(rev2.revision == 2)
      local active_status = assert(thread.get_step_attribution_status(saved_id, "s1"))
      assert(active_status.status == "active_baseline")

      vim.fn.writefile({ "return 100" }, repo .. "/app.lua")
      assert(thread.record_step_write(saved_id, "s1", "app.lua") == "app.lua")
      local commit_res = assert(thread.apply_plan_patch(saved_id, {
        expected_revision = 3,
        ops = { { op = "set_status", id = "s1", status = "done" } },
      }))
      assert(commit_res.ok == true and commit_res.step_outcomes[1].status == "committed")
      assert(commit_res.step_outcomes[1].sha ~= head_initial)
    end)
  end
)

test(
  "completing restored in_progress step with auto_commit disabled skips without refusal",
  function()
    helpers.with_workspace({
      prefix = "plan-restart-auto-commit-off",
      files = { ["app.lua"] = { "return 1" } },
    }, function(ctx)
      local saved_cfg = vim.deepcopy(config.get())
      local ws, repo = ctx.ws, ctx.repo
      local ok, err = pcall(function()
        local th = assert(thread.create({ ws_id = ws.id, title = "RestartNoAutoCommit" }))
        assert(thread.set_plan(
          th.id,
          thread.new_plan({
            goal = "Respect disabled auto_commit after restart",
            items = { { id = "s1", title = "Active step", status = "in_progress" } },
          })
        ))
        local saved_id = th.id

        ws.store:close()
        helpers.reset_all_modules()

        config.apply(vim.tbl_deep_extend("force", vim.deepcopy(saved_cfg), {
          plans = { auto_commit = false },
        }))
        local ws2 = assert(workspace.open_default(repo, { silent = true }))
        assert(thread.restore_workspace(ws2))

        local refused_events = {}
        thread.on_event(function(ev)
          if ev.type == "step_commit_refused" then
            table.insert(refused_events, ev)
          end
        end)

        local res = assert(thread.apply_plan_patch(saved_id, {
          expected_revision = 1,
          ops = { { op = "set_status", id = "s1", status = "done" } },
        }))
        assert(res.ok == true and res.revision == 2)
        assert(res.step_outcomes[1].status == "skipped")
        assert(res.step_outcomes[1].reason == "auto_commit_disabled")
        assert(#refused_events == 0)
      end)
      config.apply(saved_cfg)
      assert(ok, err)
    end)
  end
)

test("step commit commits tool-only edit with exact mode and clean index", function()
  helpers.with_workspace({
    prefix = "plan-attr-tool-only",
    files = { ["app.lua"] = { "return 1" } },
  }, function(ctx)
    local ws, repo = ctx.ws, ctx.repo
    local th = assert(thread.create({ ws_id = ws.id, title = "AttrToolOnly" }))
    local b = assert(thread.begin_step_commit(th.id, "p_ok"))
    vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p_ok", "app.lua") == "app.lua")

    local res = assert(thread.commit_step(th.id, "p_ok", { message = "feat: tool only" }))
    assert(res.committed == true and res.sha ~= b.head_sha)
    local ls_tree = vim.trim(assert(util.run_git(repo, { "ls-tree", res.sha, "--", "app.lua" })))
    assert(vim.startswith(ls_tree, "100644 blob "))
    assert(vim.trim(assert(util.run_git(repo, { "status", "--porcelain=v1" }))) == "")
    assert(vim.trim(assert(util.run_git(repo, { "diff", "--cached", "--name-only" }))) == "")
  end)
end)

test("step commit refuses chmod mode change on attributed file", function()
  helpers.with_workspace({
    prefix = "plan-attr-chmod",
    files = { ["app.lua"] = { "return 1" } },
  }, function(ctx)
    local ws, repo = ctx.ws, ctx.repo
    local fm_out = util.run_git(repo, { "config", "--bool", "--get", "core.fileMode" })
    local file_mode_tracked = not util.is_windows()
      and (type(fm_out) ~= "string" or vim.trim(fm_out) ~= "false")
    if not file_mode_tracked then
      return
    end
    local th = assert(thread.create({ ws_id = ws.id, title = "AttrChmod" }))

    local b_post = assert(thread.begin_step_commit(th.id, "p_chmod"))
    vim.fn.writefile({ "return 3" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p_chmod", "app.lua") == "app.lua")
    assert(vim.uv.fs_chmod(repo .. "/app.lua", tonumber("755", 8)))

    local post_res = assert(thread.commit_step(th.id, "p_chmod"))
    assert(post_res.committed == false)
    assert(post_res.reason == "external_modification_after_tool")
    assert(post_res.message:find("app.lua", 1, true) ~= nil)
    assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == b_post.head_sha)
    assert(vim.trim(assert(util.run_git(repo, { "diff", "--cached", "--name-only" }))) == "")
    local st_after = assert(vim.uv.fs_lstat(repo .. "/app.lua"))
    assert(math.floor(st_after.mode / 64) % 2 == 1, "worktree mode must stay untouched")

    assert(util.run_git(repo, { "checkout", "--", "app.lua" }))
    local b_pre = assert(thread.begin_step_commit(th.id, "p_chmod_pre"))
    assert(vim.uv.fs_chmod(repo .. "/app.lua", tonumber("755", 8)))
    vim.fn.writefile({ "return 4" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p_chmod_pre", "app.lua") == "app.lua")
    local pre_res = assert(thread.commit_step(th.id, "p_chmod_pre"))
    assert(pre_res.committed == false)
    assert(pre_res.message:find("app.lua", 1, true) ~= nil)
    assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == b_pre.head_sha)
  end)
end)

test("step commit refuses symlink replacement on attributed file", function()
  helpers.with_workspace({
    prefix = "plan-attr-symlink",
    files = {
      ["app.lua"] = { "return 1" },
      ["helper.lua"] = { "return 'helper'" },
    },
  }, function(ctx)
    local ws, repo = ctx.ws, ctx.repo
    local th = assert(thread.create({ ws_id = ws.id, title = "AttrSymlink" }))
    local b_link = assert(thread.begin_step_commit(th.id, "p_link"))
    vim.fn.writefile({ "return 5" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p_link", "app.lua") == "app.lua")
    vim.fn.delete(repo .. "/app.lua")
    local link_ok = pcall(vim.uv.fs_symlink, "helper.lua", repo .. "/app.lua")
    if not (link_ok and (vim.uv.fs_lstat(repo .. "/app.lua") or {}).type == "link") then
      return
    end

    local link_res = assert(thread.commit_step(th.id, "p_link"))
    assert(link_res.committed == false)
    assert(link_res.message:find("app.lua", 1, true) ~= nil)
    assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == b_link.head_sha)
    assert(vim.trim(assert(util.run_git(repo, { "diff", "--cached", "--name-only" }))) == "")
    assert(assert(vim.uv.fs_lstat(repo .. "/app.lua")).type == "link")
  end)
end)

test(
  "step commit refuses pre-staged index entry on attributed file and preserves user index",
  function()
    helpers.with_workspace({
      prefix = "plan-attr-staged",
      files = { ["app.lua"] = { "return 1" } },
    }, function(ctx)
      local ws, repo = ctx.ws, ctx.repo
      local th = assert(thread.create({ ws_id = ws.id, title = "AttrStaged" }))
      local b_staged = assert(thread.begin_step_commit(th.id, "p_staged"))
      vim.fn.writefile({ "return 6" }, repo .. "/app.lua")
      assert(thread.record_step_write(th.id, "p_staged", "app.lua") == "app.lua")
      assert(util.run_git(repo, { "add", "--", "app.lua" }))

      local staged_res = assert(thread.commit_step(th.id, "p_staged"))
      assert(staged_res.committed == false and staged_res.reason == "external_change")
      assert(staged_res.message:find("app.lua", 1, true) ~= nil)
      assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == b_staged.head_sha)
      assert(
        vim.trim(assert(util.run_git(repo, { "diff", "--cached", "--name-only" }))) == "app.lua"
      )
    end)
  end
)

test("step commit refuses external post-tool edit on attributed file", function()
  helpers.with_workspace({
    prefix = "plan-attr-external-edit",
    files = { ["app.lua"] = { "return 1" } },
  }, function(ctx)
    local ws, repo = ctx.ws, ctx.repo
    local th = assert(thread.create({ ws_id = ws.id, title = "AttrExternal" }))
    local b_ext = assert(thread.begin_step_commit(th.id, "p_ext"))
    vim.fn.writefile({ "return 7" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p_ext", "app.lua") == "app.lua")
    vim.fn.writefile({ "return 'external'" }, repo .. "/app.lua")

    local ext_res = assert(thread.commit_step(th.id, "p_ext"))
    assert(ext_res.committed == false and ext_res.reason == "external_modification_after_tool")
    assert(ext_res.message:find("app.lua", 1, true) ~= nil)
    assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == b_ext.head_sha)
    assert(vim.trim(assert(util.run_git(repo, { "diff", "--cached", "--name-only" }))) == "")
    assert(vim.fn.readfile(repo .. "/app.lua")[1] == "return 'external'")
  end)
end)

test("unrelated buffer :edit! reload allows step commit", function()
  helpers.with_workspace({
    prefix = "plan-buf-unrelated-reload",
    files = {
      ["app.lua"] = { "return 1" },
      ["notes.lua"] = { "return 'note'" },
    },
  }, function(ctx)
    local ws, repo = ctx.ws, ctx.repo
    local th = assert(thread.create({ ws_id = ws.id, title = "BufReload" }))
    local opened = assert(workspace.open_file_safely(repo .. "/notes.lua"))

    local b = assert(thread.begin_step_commit(th.id, "p1"))
    local tick_before = vim.api.nvim_buf_get_changedtick(opened.buf)
    vim.api.nvim_buf_call(opened.buf, function()
      vim.cmd("silent edit!")
    end)
    assert(vim.api.nvim_buf_get_changedtick(opened.buf) ~= tick_before)
    vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua") == "app.lua")

    local res = assert(thread.commit_step(th.id, "p1", { message = "feat: after reload" }))
    assert(res.committed == true and res.sha ~= b.head_sha, tostring(res.message))
    assert(vim.deep_equal(res.files, { "app.lua" }))
    assert(vim.trim(assert(util.run_git(repo, { "status", "--porcelain=v1" }))) == "")
  end)
end)

test("unrelated buffer edit and undo allows step commit", function()
  helpers.with_workspace({
    prefix = "plan-buf-unrelated-undo",
    files = {
      ["app.lua"] = { "return 1" },
      ["notes.lua"] = { "return 'note'" },
    },
  }, function(ctx)
    local ws, repo = ctx.ws, ctx.repo
    local th = assert(thread.create({ ws_id = ws.id, title = "BufUndo" }))
    local opened = assert(workspace.open_file_safely(repo .. "/notes.lua"))

    local b = assert(thread.begin_step_commit(th.id, "p2"))
    local tick_before = vim.api.nvim_buf_get_changedtick(opened.buf)
    vim.api.nvim_buf_call(opened.buf, function()
      vim.bo[opened.buf].undolevels = vim.bo[opened.buf].undolevels
      vim.api.nvim_buf_set_lines(opened.buf, 0, -1, false, { "return 'temp edit'" })
      assert(vim.bo[opened.buf].modified == true)
      vim.cmd("silent undo")
    end)
    assert(vim.bo[opened.buf].modified == false)
    assert(vim.api.nvim_buf_get_changedtick(opened.buf) ~= tick_before)
    vim.fn.writefile({ "return 3" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p2", "app.lua") == "app.lua")

    local res = assert(thread.commit_step(th.id, "p2", { message = "feat: after undo" }))
    assert(res.committed == true and res.sha ~= b.head_sha, tostring(res.message))
    assert(vim.deep_equal(res.files, { "app.lua" }))
  end)
end)

test("attributed buffer :edit! reload and edit+undo allow step commit", function()
  helpers.with_workspace({
    prefix = "plan-buf-attributed-reload-undo",
    files = { ["app.lua"] = { "return 1" } },
  }, function(ctx)
    local ws, repo = ctx.ws, ctx.repo
    local th = assert(thread.create({ ws_id = ws.id, title = "AttrBufReloadUndo" }))
    local opened = assert(workspace.open_file_safely(repo .. "/app.lua"))

    local b1 = assert(thread.begin_step_commit(th.id, "p1"))
    vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua") == "app.lua")
    local tick_after_tool = vim.api.nvim_buf_get_changedtick(opened.buf)
    vim.api.nvim_buf_call(opened.buf, function()
      vim.cmd("silent edit!")
    end)
    assert(vim.api.nvim_buf_get_changedtick(opened.buf) ~= tick_after_tool)
    local r1 = assert(thread.commit_step(th.id, "p1", { message = "feat: attr reload" }))
    assert(r1.committed == true and r1.sha ~= b1.head_sha, tostring(r1.message))
    assert(vim.deep_equal(r1.files, { "app.lua" }))

    local b2 = assert(thread.begin_step_commit(th.id, "p2"))
    vim.fn.writefile({ "return 3" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p2", "app.lua") == "app.lua")
    vim.api.nvim_buf_call(opened.buf, function()
      vim.cmd("silent edit!")
      vim.bo[opened.buf].undolevels = vim.bo[opened.buf].undolevels
      vim.api.nvim_buf_set_lines(opened.buf, 0, -1, false, { "return 'temp'" })
      assert(vim.bo[opened.buf].modified == true)
      vim.cmd("silent undo")
    end)
    assert(vim.bo[opened.buf].modified == false)
    local r2 = assert(thread.commit_step(th.id, "p2", { message = "feat: attr undo" }))
    assert(r2.committed == true and r2.sha ~= b2.head_sha, tostring(r2.message))
    assert(vim.deep_equal(r2.files, { "app.lua" }))

    local b3 = assert(thread.begin_step_commit(th.id, "p3"))
    vim.fn.writefile({ "return 4" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p3", "app.lua") == "app.lua")
    vim.api.nvim_buf_call(opened.buf, function()
      vim.cmd("silent edit!")
      vim.api.nvim_buf_set_lines(opened.buf, 0, -1, false, { "return 'user saved'" })
      vim.cmd("silent write")
    end)
    local r3 = assert(thread.commit_step(th.id, "p3"))
    assert(r3.committed == false and r3.reason == "external_modification_after_tool")
    assert(vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" }))) == b3.head_sha)
  end)
end)

test(
  "plan transition sends zero clear_queue when thread has only historical queue items",
  function()
    helpers.with_workspace({
      prefix = "plan-hist-queue-zero-clear",
      files = { ["app.lua"] = { "return 1" } },
    }, function(ctx)
      local pide = require("pide")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "HistOnlyPlan" }))
      assert(thread.send(th.id, "HOLD:seed-hist"))
      assert(thread.send(th.id, "OLD-HIST-STEER", { steer = true }))
      assert(thread.send(th.id, "OLD-HIST-FOLLOW"))
      pide.reset_all()

      local trace = util.normalize_path(ctx.run_dir .. "/plan-hist-only.jsonl")
      pide.setup({
        agent = { command = { helpers.PYTHON, "-u", helpers.MOCK_PI, "--trace-log", trace } },
      })
      local ws1 = assert(workspace.open_default(ctx.repo, { silent = true }))
      assert(util.path_eq(ws1.root, util.normalize_path(ctx.repo)))
      local th1 = assert(thread.get(th.id))
      assert(#thread.historical_queue(th1.id) == 2)

      assert(thread.send(th1.id, "HOLD:live-turn-1"))
      helpers.wait_for(function()
        return th1.status == "running"
      end, 3000)

      local _, set_err, set_tr = thread.set_plan(
        th1.id,
        thread.new_plan({
          goal = "Commit without touching historical queue",
          items = {
            { id = "s1", title = "Step 1", status = "in_progress" },
            { id = "s2", title = "Step 2", status = "pending" },
          },
        })
      )
      assert(set_err == nil and set_tr.plan_result.ok == true)
      assert(set_tr.queue_resync.status == "skipped")

      vim.fn.writefile({ "return 2" }, ctx.repo .. "/app.lua")
      assert(thread.record_step_write(th1.id, "s1", "app.lua") == "app.lua")
      local patch1 = assert(thread.apply_plan_patch(th1.id, {
        expected_revision = 1,
        ops = {
          { op = "set_status", id = "s1", status = "done" },
          { op = "set_status", id = "s2", status = "in_progress" },
        },
      }))
      assert(patch1.ok == true and patch1.plan_result.ok == true)
      assert(patch1.queue_resync.status == "skipped")
      local sha1 = assert(patch1.step_outcomes[1].sha)
      assert(vim.trim(assert(util.run_git(ctx.repo, { "rev-parse", "HEAD" }))) == sha1)

      local entries = helpers.read_jsonl(trace)
      assert(count_trace_commands(entries, "clear_queue") == 0)
      assert(not trace_contains_text(entries, "OLD-HIST-STEER"))
      assert(not trace_contains_text(entries, "OLD-HIST-FOLLOW"))
      assert(thread.stop(th1.id))
    end)
  end
)

test("rejected clear_queue isolates queue_resync failure from plan and git commit", function()
  helpers.with_workspace({
    prefix = "plan-hist-queue-reject-clear",
    files = { ["app.lua"] = { "return 1" } },
  }, function(ctx)
    local pide = require("pide")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "HistRejectPlan" }))
    assert(thread.send(th.id, "HOLD:seed-hist"))
    assert(thread.send(th.id, "OLD-HIST-STEER", { steer = true }))
    assert(thread.send(th.id, "OLD-HIST-FOLLOW"))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Isolate clear_queue failure",
        items = { { id = "s1", title = "Step 1", status = "in_progress" } },
      })
    ))
    pide.reset_all()

    local trace = util.normalize_path(ctx.run_dir .. "/plan-hist-reject.jsonl")
    local rules_path = util.normalize_path(ctx.run_dir .. "/clear-reject-rules.json")
    vim.fn.writefile({
      vim.json.encode({
        command_faults = {
          clear_queue = { { action = "reject", error = "queue locked" } },
        },
      }),
    }, rules_path)
    pide.setup({
      agent = {
        command = {
          helpers.PYTHON,
          "-u",
          helpers.MOCK_PI,
          "--trace-log",
          trace,
          "--reply-rules",
          rules_path,
        },
      },
    })

    local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
    assert(util.path_eq(ws2.root, util.normalize_path(ctx.repo)))
    local th2 = assert(thread.get(th.id))
    assert(#thread.historical_queue(th2.id) == 2)

    assert(thread.reopen_plan_step(th2.id, "s1", {
      status = "running",
      item_status = "in_progress",
      expected_revision = 1,
    }))

    assert(thread.send(th2.id, "HOLD:live-turn-2"))
    helpers.wait_for(function()
      return th2.status == "running"
    end, 3000)
    local live_item = assert(thread.send(th2.id, "LIVE-FOLLOW-FOR-RESYNC"))
    assert(live_item.queued == true)

    vim.fn.writefile({ "return 3" }, ctx.repo .. "/app.lua")
    assert(thread.record_step_write(th2.id, "s1", "app.lua") == "app.lua")

    local commit_count_before =
      tonumber(vim.trim(assert(util.run_git(ctx.repo, { "rev-list", "--count", "HEAD" }))))
    local patch = assert(thread.apply_plan_patch(th2.id, {
      expected_revision = 2,
      ops = { { op = "set_status", id = "s1", status = "done" } },
    }))

    assert(patch.ok == true and patch.plan_result.ok == true and patch.revision == 3)
    assert(patch.step_outcomes[1].status == "committed")
    local sha = assert(patch.step_outcomes[1].sha)
    assert(patch.queue_resync.status == "failed")
    assert(patch.queue_resync.clear_status == "rejected")
    assert(patch.queue_resync.error:find("queue locked", 1, true) ~= nil)

    assert(vim.trim(assert(util.run_git(ctx.repo, { "rev-parse", "HEAD" }))) == sha)
    assert(
      tonumber(vim.trim(assert(util.run_git(ctx.repo, { "rev-list", "--count", "HEAD" }))))
        == commit_count_before + 1
    )

    local last_tr = assert(thread.get_last_plan_transition(th2.id))
    assert(last_tr.plan_result.ok == true and last_tr.queue_resync.status == "failed")

    local entries = helpers.read_jsonl(trace)
    assert(count_trace_commands(entries, "clear_queue") == 1)
    assert(not trace_contains_text(entries, "OLD-HIST-STEER"))
    assert(not trace_contains_text(entries, "OLD-HIST-FOLLOW"))
    assert(#thread.historical_queue(th2.id) == 2)
    assert(#th2.queue.follow_up == 1 and th2.queue.follow_up[1].id == live_item.item.id)
    assert(thread.stop(th2.id))
  end)
end)

test(
  "nudge_plan rejects steer, closed explicit items, and revision conflicts until reopened",
  function()
    with_workspace("plan-nudge-validate", function(ws)
      local th = assert(thread.create({ ws_id = ws.id, title = "NudgeValidate" }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Validate plan nudge targets",
          items = {
            { id = "p1", title = "Completed step", status = "done" },
            { id = "p2", title = "Dropped step", status = "dropped" },
            { id = "p3", title = "Open step", status = "pending" },
          },
        })
      ))

      local steer_res, steer_err = thread.nudge_plan(th.id, { steer = true })
      assert(steer_res == nil and tostring(steer_err):find("steer", 1, true))
      local mode_res, mode_err = thread.nudge_plan(th.id, { mode = "steer" })
      assert(mode_res == nil and tostring(mode_err):find("steer", 1, true))

      local done_res, done_err = thread.nudge_plan(th.id, { item_id = "p1" })
      assert(done_res == nil and tostring(done_err):find("closed", 1, true))
      local drop_res, drop_err = thread.nudge_plan(th.id, { item_id = "p2" })
      assert(drop_res == nil and tostring(drop_err):find("closed", 1, true))

      local rev_res, rev_err = thread.nudge_plan(th.id, { item_id = "p3", expected_revision = 99 })
      assert(rev_res == nil and tostring(rev_err):find("revision conflict", 1, true))

      assert(thread.reopen_plan_step(th.id, "p1", {
        allow_initial = true,
        item_status = "pending",
      }))
      local ok_res, ok_err = thread.nudge_plan(th.id, { item_id = "p1", expected_revision = 2 })
      assert(ok_res ~= nil, tostring(ok_err))
      assert(ok_res.item_id == "p1" and ok_res.revision == 2)
      assert(vim.wait(3000, function()
        return th.status == "idle"
      end))
    end)
  end
)

test("transition_delivery_status guards all terminal states against late callbacks", function()
  local all_outcomes = {
    { outcome = "accepted", lane = "follow_up" },
    { outcome = "replay_confirmed", disposition = "queued" },
    { outcome = "consumed" },
    { outcome = "handled" },
    { outcome = "unknown", reason = "late timeout" },
    { outcome = "terminated", reason = "late term" },
    { outcome = "preempted", reason = "late preempt" },
    { outcome = "withdrawn", reason = "late withdraw" },
    { outcome = "drained", reason = "late drain" },
    { outcome = "rejected", reason = "late reject" },
    { outcome = "replay_failed", reason = "late replay fail" },
    { outcome = "failed", reason = "late fail" },
  }

  for _, terminal in ipairs({
    "consumed",
    "handled",
    "withdrawn",
    "drained",
    "rejected",
    "failed",
  }) do
    for _, ev in ipairs(all_outcomes) do
      assert(
        thread.transition_delivery_status(terminal, ev) == nil,
        string.format("terminal status %s must ignore late outcome %s", terminal, ev.outcome)
      )
    end
  end

  local from_unknown_consumed =
    thread.transition_delivery_status("unknown", { outcome = "consumed" })
  assert(
    from_unknown_consumed
      and from_unknown_consumed.status == "consumed"
      and not from_unknown_consumed.rollback
  )

  local from_unknown_handled = thread.transition_delivery_status("unknown", { outcome = "handled" })
  assert(
    from_unknown_handled
      and from_unknown_handled.status == "handled"
      and not from_unknown_handled.rollback
  )

  local from_unknown_withdrawn = thread.transition_delivery_status("unknown", {
    outcome = "withdrawn",
    reason = "confirmed withdraw",
  })
  assert(
    from_unknown_withdrawn
      and from_unknown_withdrawn.status == "withdrawn"
      and from_unknown_withdrawn.reason == "confirmed withdraw"
      and from_unknown_withdrawn.rollback == true
  )

  local from_queued_replay_fail = thread.transition_delivery_status("queued", {
    outcome = "replay_failed",
    reason = "broken pipe",
  })
  assert(
    from_queued_replay_fail
      and from_queued_replay_fail.status == "failed"
      and from_queued_replay_fail.reason == "broken pipe"
      and from_queued_replay_fail.rollback == true
  )
end)

test("plan nudge withdraw rolls back active dispatch and send rejection records history", function()
  helpers.with_workspace({
    prefix = "plan-nudge-wd-rej",
    reply_rules = {
      rules = {
        { contains = "active-hold", delay_ms = 2200, reply = "busy-done" },
        { contains = "Continue plan item", reply = "Plan step continued." },
      },
      command_faults = {
        follow_up = {
          { action = "ok" },
          { action = "reject", error = "queue full" },
        },
      },
    },
  }, function(ctx)
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "PlanWdRej" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Track plan nudge withdraw and reject",
        items = {
          { id = "p1", title = "Active step", status = "in_progress" },
        },
      })
    ))

    assert(thread.send(th.id, "active-hold"))
    helpers.wait_for(function()
      return th.status == "running"
    end, 3000)

    local n1 = assert(thread.nudge_plan(th.id, { item_id = "p1", reason = "first attempt" }))
    local d1 = assert(thread.get_plan_dispatch(th.id))
    assert(d1.delivery_id == n1.delivery_id and d1.status == "queued" and d1.plan_revision == 1)

    assert(thread.withdraw_queue_item(th.id, "follow_up", n1.send_result.item.id))
    assert(thread.get_plan_dispatch(th.id) == nil)
    local hist1 = assert(thread.get_plan_dispatches(th.id))
    assert(#hist1 == 1 and hist1[1].status == "withdrawn")
    assert(assert(thread.get_plan(th.id)).revision == 1)

    local rej_res, rej_err = thread.nudge_plan(th.id, { item_id = "p1", reason = "will reject" })
    assert(rej_res == nil and tostring(rej_err):find("queue full", 1, true))
    assert(thread.get_plan_dispatch(th.id) == nil)
    local hist2 = assert(thread.get_plan_dispatches(th.id))
    assert(#hist2 == 2 and hist2[2].status == "rejected")
  end)
end)

test("plan nudge redispatch isolates stale withdraw and settles consumed", function()
  helpers.with_workspace({
    prefix = "plan-nudge-redisp",
    reply_rules = {
      rules = {
        { contains = "active-hold", delay_ms = 1200, reply = "busy-done" },
        { contains = "Continue plan item", reply = "Plan step continued." },
      },
    },
  }, function(ctx)
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "PlanRedisp" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Track plan nudge redispatch",
        items = {
          { id = "p1", title = "Active step", status = "in_progress" },
        },
      })
    ))

    assert(thread.send(th.id, "active-hold"))
    helpers.wait_for(function()
      return th.status == "running"
    end, 3000)

    local n1 = assert(thread.nudge_plan(th.id, { item_id = "p1", reason = "rev1 attempt" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Track plan nudge redispatch (v2)",
        items = {
          { id = "p1", title = "Active step", status = "in_progress" },
        },
      }),
      { expected_revision = 1 }
    ))
    local n2 = assert(thread.nudge_plan(th.id, { item_id = "p1", reason = "rev2 attempt" }))
    local d2 = assert(thread.get_plan_dispatch(th.id))
    assert(d2.delivery_id == n2.delivery_id and d2.plan_revision == 2 and d2.status == "queued")

    assert(thread.withdraw_queue_item(th.id, "follow_up", n1.send_result.item.id))
    local after_old_wd = assert(thread.get_plan_dispatch(th.id))
    assert(after_old_wd.delivery_id == n2.delivery_id and after_old_wd.plan_revision == 2)
    assert(after_old_wd.status == "queued")

    helpers.wait_for(function()
      local cur = thread.get_plan_dispatch(th.id)
      return cur and cur.status == "consumed"
    end, 5000)
    local hist = assert(thread.get_plan_dispatches(th.id))
    assert(#hist == 2 and hist[1].status == "withdrawn" and hist[2].status == "consumed")
    assert(assert(thread.get_plan(th.id)).revision == 2)
  end)
end)

test(
  "plan nudge restart marks in-flight dispatch unknown while preserving terminal history",
  function()
    helpers.with_workspace({
      prefix = "plan-nudge-restart",
      reply_rules = {
        rules = {
          { contains = "active-hold", delay_ms = 2200, reply = "busy-done" },
          { contains = "Continue plan item", reply = "Plan step continued." },
        },
      },
    }, function(ctx)
      local pide = require("pide")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "PlanRestart" }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Track plan nudge restart",
          items = {
            { id = "p1", title = "Active step", status = "in_progress" },
          },
        })
      ))

      assert(thread.send(th.id, "active-hold"))
      helpers.wait_for(function()
        return th.status == "running"
      end, 3000)

      local n1 = assert(thread.nudge_plan(th.id, { item_id = "p1", reason = "withdrawn" }))
      assert(thread.withdraw_queue_item(th.id, "follow_up", n1.send_result.item.id))
      local n2 = assert(thread.nudge_plan(th.id, { item_id = "p1", reason = "before restart" }))
      assert(assert(thread.get_plan_dispatch(th.id)).delivery_id == n2.delivery_id)

      pide.reset_all()
      pide.setup({ agent = { command = ctx.cmd } })
      local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
      local th2 = assert(thread.get(th.id))
      assert(th2.ws_id == ws2.id)

      local restored_active = assert(thread.get_plan_dispatch(th2.id))
      assert(restored_active.delivery_id == n2.delivery_id)
      assert(restored_active.status == "unknown")
      assert(restored_active.reason == "interrupted_after_restart")

      local restored_hist = assert(thread.get_plan_dispatches(th2.id))
      assert(#restored_hist == 2)
      assert(restored_hist[1].status == "withdrawn")
      assert(restored_hist[2].status == "unknown")
      assert(assert(thread.get_plan(th2.id)).revision == 1)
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
