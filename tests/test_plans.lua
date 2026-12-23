local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local keys = require("pide.keys")
local menus = require("pide.menus")
local thread = require("pide.thread")
local ui = require("pide.ui")
local workspace = require("pide.workspace")

local suite = helpers.new_suite("plans")

local function with_workspace(prefix, fn, extra_opts)
  local opts = vim.tbl_deep_extend("force", {
    prefix = prefix or "plans",
    skip_git_cache_refresh = true,
    setup_opts = { plans = { auto_commit = false } },
  }, extra_opts or {})
  helpers.with_workspace(opts, function(ctx)
    fn(ctx.ws, ctx.repo, ctx)
  end)
end

local function submit_active_input(text)
  local float = assert(ui.floats.active_floats()[1], "expected active input float")
  vim.api.nvim_buf_set_lines(float.buf, 0, -1, false, { text })
  float.submit()
  helpers.assert_eq(#ui.floats.active_floats(), 0)
end

local function select_picker_row(delta)
  local picker = assert(ui.floats.active_floats()[1], "expected active picker float")
  if delta and delta ~= 0 then
    picker.move(delta)
  end
  picker.confirm()
  helpers.assert_eq(#ui.floats.active_floats(), 0)
end

local function wait_settled(th, min_messages)
  helpers.wait_for(function()
    return (th.status == "idle" or th.status == "unread") and #th.messages >= min_messages
  end, 4000, "waiting for thread turn to settle")
end

local function set_plan_ok(tid, spec, opts)
  return assert(thread.set_plan(tid, thread.new_plan(spec), opts))
end

local function send_ok(tid, text, opts)
  return assert(thread.send(tid, text, opts))
end

local function release_gate_ok(target, token)
  assert(helpers.release_gate(target, token))
end

local function withdraw_ok(tid, lane, item_id)
  assert(thread.withdraw_queue_item(tid, lane, item_id))
end

local function stop_ok(tid)
  assert(thread.stop(tid))
end

-- Plan & step persistence + read-only guards

suite.test(
  "set_plan persists structured plan through threads.json round-trip and emits event",
  function()
    with_workspace("plan-persist", function(ws, repo)
      local events = {}
      thread.on_event(function(ev)
        if ev.type == "plan_changed" then
          table.insert(events, ev)
        end
      end)

      local th = assert(thread.create({ ws_id = ws.id, title = "PlanThread" }))
      helpers.assert_eq(thread.get_plan(th.id), nil)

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
                refs = { files = { "lua/pide/thread/plan.lua" }, specs = { "plan-schema" } },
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
      helpers.assert_eq(saved.revision, 1)
      helpers.assert_eq(#events, 1)
      helpers.assert_eq(events[1].thread_id, th.id)

      saved.goal = "mutated caller copy"
      local fetched = assert(thread.get_plan(th.id))
      helpers.assert_eq(fetched.goal, "Deliver shared plans")

      local saved_id = th.id
      ws.store:close()
      local raw_disk = assert(vim.json.decode(helpers.read_file(repo .. "/.pide/threads.json")))
      helpers.assert_eq(raw_disk.threads[1].plan.goal, "Deliver shared plans")
      helpers.reset_all_modules()

      local ws2 =
        assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
      local restored = assert(thread.restore_workspace(ws2))
      helpers.assert_eq(#restored, 1)
      local after = assert(thread.get_plan(saved_id))
      helpers.assert_eq(after, fetched)
      helpers.assert_eq(thread.validate_plan(after), true)
    end)
  end
)

suite.test("set_plan rejects writes on read-only workspace", function()
  with_workspace("plan-ro", function(ws, _, ctx)
    local th = assert(thread.create({ ws_id = ws.id, title = "ReadOnlyPlan" }))
    local events = {}
    thread.on_event(function(ev)
      if ev.type == "plan_changed" then
        table.insert(events, ev)
      end
    end)

    ctx.on_cleanup("restore store read_only", function()
      ws.store.read_only = false
    end)
    ws.store.read_only = true

    local res, err = thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Blocked write",
        items = { { id = "a", title = "Step A", status = "pending" } },
      })
    )
    helpers.assert_eq(res, nil)
    helpers.assert_eq(err, "read_only")
    helpers.assert_eq(thread.get_plan(th.id), nil)
    helpers.assert_eq(#events, 0)
  end)
end)

suite.test(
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
      helpers.assert_eq(started.revision, 1)
      helpers.assert_eq(started.completion, "all step fields persisted")

      local done = assert(thread.record_plan_step(th.id, "s1", {
        status = "done",
        summary = "Added plan_steps module and facade methods",
        verification = { command = "make test", result = "all suites passed", ok = true },
        commit_subject = "feat(plans): add step execution records",
        refs = {
          files = { "lua/pide/thread/plan_steps.lua" },
          specs = { "step-records" },
          changes = { "added record_plan_step" },
          commits = { "abc1234" },
        },
        review = { review_run_id = "rev-9", status = "approved", feedback = "clean" },
        ended_at = 1700001200,
      }, { item_status = "done", expected_revision = 2, now = 1700001200 }))
      helpers.assert_eq(done.brief, "Record start of step s1")
      helpers.assert_eq(done.review.status, "approved")
      helpers.assert_eq(assert(thread.get_plan(th.id)).revision, 3)
      helpers.assert_eq(#events, 3)

      local saved_id = th.id
      ws.store:close()
      helpers.reset_all_modules()

      local ws2 =
        assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
      assert(thread.restore_workspace(ws2))
      local steps = assert(thread.get_plan_steps(saved_id, "s1"))
      helpers.assert_eq(#steps, 1)
      helpers.assert_eq(steps[1], done)
    end)
  end
)

suite.test("record_plan_step rejects writes on read-only workspace", function()
  with_workspace("plan-step-ro", function(ws, _, ctx)
    local th = assert(thread.create({ ws_id = ws.id, title = "StepReadOnly" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Guard read-only writes",
        items = { { id = "s1", title = "Step 1", status = "in_progress" } },
      })
    ))

    ctx.on_cleanup("restore store read_only", function()
      ws.store.read_only = false
    end)
    ws.store.read_only = true

    local ro_res, ro_err = thread.record_plan_step(th.id, "s1", {
      status = "running",
      summary = "blocked",
    })
    helpers.assert_eq(ro_res, nil)
    helpers.assert_eq(ro_err, "read_only")
    helpers.assert_eq(#assert(thread.get_plan_steps(th.id, "s1")), 0)
  end)
end)

-- Plan View UI

suite.test("plan view renders empty hint and closes with q", function()
  with_workspace("plan-view-empty", function(ws)
    local empty_th = assert(thread.create({ ws_id = ws.id, title = "EmptyPlanThread" }))
    assert(ui.open_plan_view({ thread_id = empty_th.id }))
    local empty_pv = assert(ui.current_plan_view())
    helpers.assert_contains(helpers.buf_text(empty_pv.frame.buf), "press g to set goal")
    vim.api.nvim_feedkeys("q", "x", false)
    helpers.assert_eq(ui.current_plan_view(), nil)
  end)
end)

suite.test("plan view renders structured plan details and navigates items with j/k", function()
  with_workspace("plan-view-render", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "PlanViewThread" }))
    set_plan_ok(th.id, {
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

    local opened = assert(ui.open_thread(th.id))
    local pv = assert(ui.open_plan_view({ thread_id = th.id }))
    helpers.assert_eq(opened ~= nil, true)
    helpers.assert_eq(pv.frame.kind, "plan")
    helpers.assert_contains(vim.api.nvim_buf_get_name(pv.frame.buf), "pide://plan/" .. th.id)
    helpers.assert_eq(
      { vim.wo[pv.frame.win].winfixbuf, vim.bo[pv.frame.buf].modifiable },
      { true, false }
    )
    helpers.assert_contains(vim.wo[pv.frame.win].winbar, "rev=1")

    local text = helpers.buf_text(pv.frame.buf)
    helpers.assert_contains(text, "- [~] [p1] Render view (done: winfixbuf enabled)")
    helpers.assert_contains(
      text,
      "- [@] [p2] Parallel worker [blocked_by: p1] [run:run-7 · thread:t-worker-7]"
    )
    helpers.assert_contains(text, "- [ ] [l1] Loose polish [blocked_by: p1]")

    helpers.assert_eq(vim.api.nvim_win_get_cursor(pv.frame.win)[1], pv.row_by_id["p1"])
    vim.api.nvim_feedkeys("jjk", "x", false)
    helpers.assert_eq(vim.api.nvim_win_get_cursor(pv.frame.win)[1], pv.row_by_id["p2"])

    vim.api.nvim_feedkeys("q", "x", false)
    helpers.assert_eq(ui.current_plan_view(), nil)
    helpers.assert_eq(ui.is_thread_visible(th.id), true)
  end)
end)

suite.test("plan view opens via Thread P, :PidePlan, toggle_plan_view, and actions menu", function()
  with_workspace("plan-view-entry", function(ws)
    helpers.assert_eq(#keys.LEADER_ITEMS, 13)

    local th = assert(thread.create({ ws_id = ws.id, title = "EntryThread" }))
    assert(ui.open_thread(th.id))
    local layout = assert(ui.current_thread_windows())
    vim.api.nvim_set_current_win(layout.twin)

    vim.api.nvim_feedkeys("P", "x", false)
    helpers.assert_eq(assert(ui.current_plan_view()).thread_id, th.id)
    vim.api.nvim_feedkeys("q", "x", false)
    helpers.assert_eq(ui.current_plan_view(), nil)

    assert(ui.toggle_plan_view({ thread_id = th.id }) ~= nil)
    assert(ui.current_plan_view() ~= nil)
    ui.toggle_plan_view({ thread_id = th.id })
    helpers.assert_eq(ui.current_plan_view(), nil)

    local menu = assert(menus.open_more_menu(th.id))
    helpers.assert_contains(helpers.buf_text(menu.buf), "Plan view")
    menu.close()

    vim.cmd("PidePlan")
    assert(ui.current_plan_view() ~= nil)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "x", false)
    helpers.assert_eq(ui.current_plan_view(), nil)
  end)
end)

suite.test("plan view keys g, a, A, e, and c mutate goal and item metadata", function()
  with_workspace("plan-view-meta-edits", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "EditPlanMeta" }))
    set_plan_ok(th.id, {
      goal = "Initial goal",
      items = { { id = "p1", title = "First step", status = "pending" } },
    })

    local pv = assert(ui.open_plan_view({ thread_id = th.id }))

    vim.api.nvim_feedkeys("g", "x", false)
    submit_active_input("Updated goal")
    helpers.assert_eq(assert(thread.get_plan(th.id)).goal, "Updated goal")
    helpers.assert_contains(vim.wo[pv.frame.win].winbar, "rev=2")

    vim.api.nvim_feedkeys("a", "x", false)
    submit_active_input("Second step | tests pass")
    local p3 = assert(thread.get_plan(th.id))
    helpers.assert_eq(p3.items[2].id, "p2")
    helpers.assert_eq(p3.items[2].completion, "tests pass")

    vim.api.nvim_feedkeys("A", "x", false)
    submit_active_input("Loose idea")
    helpers.assert_eq(assert(thread.get_plan(th.id)).loose[1].id, "l1")

    pv = assert(ui.current_plan_view())
    vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["p2"], 0 })
    vim.api.nvim_feedkeys("e", "x", false)
    submit_active_input("Renamed second | all green")
    helpers.assert_eq(assert(thread.get_plan(th.id)).items[2].title, "Renamed second")

    vim.api.nvim_feedkeys("c", "x", false)
    submit_active_input("checked")
    local p6 = assert(thread.get_plan(th.id))
    helpers.assert_eq(p6.revision, 6)
    helpers.assert_eq(p6.items[2].completion, "checked")
  end)
end)

suite.test(
  "plan view keys x, b, m, and d update status, dependencies, bucket, and deletion",
  function()
    with_workspace("plan-view-struct-edits", function(ws)
      local th = assert(thread.create({ ws_id = ws.id, title = "EditPlanStruct" }))
      set_plan_ok(th.id, {
        goal = "Struct edits",
        items = {
          { id = "p1", title = "First", status = "pending" },
          { id = "p2", title = "Second", status = "pending" },
        },
        loose = { { id = "l1", title = "Loose", status = "pending" } },
      })

      assert(ui.open_plan_view({ thread_id = th.id }))
      local pv = assert(ui.current_plan_view())
      vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["p2"], 0 })

      vim.api.nvim_feedkeys("x", "x", false)
      select_picker_row(1)
      local after_status = assert(thread.get_plan(th.id))
      helpers.assert_eq(after_status.items[2].status, "in_progress")

      pv = assert(ui.current_plan_view())
      vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["p2"], 0 })
      vim.api.nvim_feedkeys("b", "x", false)
      submit_active_input("p1")
      local after_deps = assert(thread.get_plan(th.id))
      helpers.assert_eq(after_deps.items[2].blocked_by, { "p1" })

      pv = assert(ui.current_plan_view())
      vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["l1"], 0 })
      vim.api.nvim_feedkeys("m", "x", false)
      local moved = assert(thread.get_plan(th.id))
      helpers.assert_eq(#moved.items, 3)
      helpers.assert_eq(#moved.loose, 0)

      pv = assert(ui.current_plan_view())
      vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["p1"], 0 })
      vim.api.nvim_feedkeys("d", "x", false)
      local deleted = assert(thread.get_plan(th.id))
      helpers.assert_eq(deleted.revision, 5)
      helpers.assert_eq(#deleted.items, 2)
      helpers.assert_eq(deleted.items[1].id, "p2")
      helpers.assert_eq(deleted.items[1].blocked_by, {})
    end)
  end
)

suite.test("plan view enforces validation and read-only workspace guards", function()
  with_workspace("plan-view-guards", function(ws, _, ctx)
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
    helpers.assert_eq(assert(thread.get_plan(th.id)).revision, 1)
    helpers.assert_eq(assert(thread.get_plan(th.id)).items[1].status, "pending")

    vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["p2"], 0 })
    vim.api.nvim_feedkeys("b", "x", false)
    submit_active_input("ghost-id")
    helpers.assert_eq(assert(thread.get_plan(th.id)).revision, 1)

    ctx.on_cleanup("restore store read_only", function()
      ws.store.read_only = false
    end)
    ws.store.read_only = true
    vim.api.nvim_feedkeys("d", "x", false)
    helpers.assert_eq(assert(thread.get_plan(th.id)).revision, 1)
    helpers.assert_eq(#assert(thread.get_plan(th.id)).items, 2)
  end)
end)

suite.test("plan view live-refreshes when plan changes externally", function()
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
    helpers.assert_contains(vim.wo[pv.frame.win].winbar, "rev=1")

    p1.goal = "External update"
    assert(thread.set_plan(th.id, p1, { expected_revision = 1 }))
    helpers.assert_contains(helpers.buf_text(pv.frame.buf), "Goal: External update")
    helpers.assert_contains(vim.wo[pv.frame.win].winbar, "rev=2")
  end)
end)

suite.test("next_plan_item_id fills cross-bucket ID gaps in patch and plan view", function()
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
        },
      })
    ))

    local patched = assert(thread.apply_plan_patch(th.id, {
      expected_revision = 1,
      ops = {
        { op = "add_item", item = { title = "Patched formal" } },
        { op = "add_item", loose = true, item = { title = "Patched loose" } },
      },
    }))
    helpers.assert_eq(patched.ok, true)
    assert(thread.find_plan_item(patched.plan, "p4") ~= nil)
    assert(thread.find_plan_item(patched.plan, "l2") ~= nil)

    local rm = thread.apply_plan_patch(th.id, {
      expected_revision = patched.revision,
      ops = { { op = "remove_item", id = "p2" } },
    })
    helpers.assert_eq(rm.ok, true)

    assert(ui.open_plan_view({ thread_id = th.id }))
    vim.api.nvim_feedkeys("a", "x", false)
    submit_active_input("UI gap formal")

    local ui_item = assert(thread.find_plan_item(assert(thread.get_plan(th.id)), "p2"))
    helpers.assert_eq(ui_item.title, "UI gap formal")
  end)
end)

-- Outgoing snapshots and deterministic gate-controlled queue resync

suite.test(
  "subsequent outgoing prompts carry updated [Plan rev=N] snapshot after user edits",
  function()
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
      wait_settled(th, 2)
      helpers.assert_contains(th.messages[1].text, "[Plan rev=1]")
      helpers.assert_contains(th.messages[1].text, "Goal: Phase one goal")

      assert(ui.open_plan_view({ thread_id = th.id }))
      vim.api.nvim_feedkeys("g", "x", false)
      submit_active_input("User edited goal")
      vim.api.nvim_feedkeys("a", "x", false)
      submit_active_input("Verify snapshot")
      vim.api.nvim_feedkeys("q", "x", false)

      assert(thread.send(th.id, "second prompt"))
      wait_settled(th, 4)
      helpers.assert_contains(th.messages[3].text, "[Plan rev=3]")
      helpers.assert_contains(th.messages[3].text, "Goal: User edited goal")
      helpers.assert_contains(th.messages[3].text, "Verify snapshot")
      helpers.assert_contains(th.messages[3].text, "second prompt")
    end)
  end
)

suite.test(
  "editing plan while a prompt is queued delivers queued prompt with new [Plan rev=N]",
  function()
    with_workspace("plan-queued-resync", function(ws, _, ctx)
      local th = assert(thread.create({
        ws_id = ws.id,
        title = "QueuedPlanThread",
        provider = "mock-provider",
        model = "mock-sonnet",
        thinking = "high",
      }))
      ctx.on_cleanup("release gate", function()
        helpers.release_gate(th, "slow-first")
      end)

      local p1 = set_plan_ok(th.id, {
        goal = "Initial goal",
        items = { { id = "p1", title = "Step one", status = "pending" } },
      })

      send_ok(th.id, "slow first turn")
      helpers.assert_eq(th.status, "running")

      local queued = send_ok(th.id, "queued follow-up")
      helpers.assert_eq(queued.queued, true)
      helpers.assert_eq(queued.lane, "follow_up")
      helpers.assert_contains(th.queue.follow_up[1].wire_text, "[Plan rev=1]")

      p1.goal = "Updated while queued"
      table.insert(
        p1.items,
        { id = "p2", title = "Fresh step", status = "pending", blocked_by = {} }
      )
      local p2 = assert(thread.set_plan(th.id, p1, { expected_revision = 1 }))
      helpers.assert_eq(p2.revision, 2)
      helpers.assert_contains(th.queue.follow_up[1].wire_text, "[Plan rev=2]")

      release_gate_ok(th, "slow-first")
      wait_settled(th, 4)

      helpers.assert_eq(#th.queue.follow_up, 0)
      helpers.assert_contains(th.messages[1].text, "[Plan rev=1]")
      helpers.assert_contains(th.messages[3].text, "[Plan rev=2]")
      helpers.assert_eq(th.messages[3].text:find("[Plan rev=1]", 1, true), nil)
      helpers.assert_contains(th.messages[3].text, "Goal: Updated while queued")
      helpers.assert_contains(th.messages[3].text, "Fresh step")
    end, {
      reply_rules = {
        rules = {
          { contains = "slow first turn", gate = "slow-first", reply = "first done" },
          { contains = "queued follow-up", reply = "second done" },
        },
      },
    })
  end
)

suite.test(
  "outbound prompt, steer, and follow_up carry live plan revision while slash stays clean",
  function()
    with_workspace("plan-snapshot-all-modes", function(ws, _, ctx)
      local th = assert(thread.create({
        ws_id = ws.id,
        title = "SnapshotModes",
        provider = "mock-provider",
        model = "mock-sonnet",
        thinking = "high",
      }))
      ctx.on_cleanup("release gate", function()
        helpers.release_gate(th, "first-turn")
      end)

      set_plan_ok(th.id, {
        goal = "Snapshot goal",
        items = { { id = "p1", title = "Track rev", status = "in_progress" } },
      })

      send_ok(th.id, "first turn")
      helpers.assert_eq(th.status, "running")

      local st = send_ok(th.id, "steer msg", { steer = true })
      helpers.assert_eq(st.lane, "steering")
      helpers.assert_contains(st.item.wire_text, "[Plan rev=1]")

      local fu = send_ok(th.id, "followup msg", { mode = "follow_up" })
      helpers.assert_eq(fu.lane, "follow_up")
      helpers.assert_contains(fu.item.wire_text, "[Plan rev=1]")

      local patched = thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "set_goal", goal = "Snapshot goal v2" } },
      })
      helpers.assert_eq(patched.revision, 2)

      release_gate_ok(th, "first-turn")
      wait_settled(th, 6)

      helpers.assert_contains(th.messages[1].text, "[Plan rev=1]")
      helpers.assert_contains(th.messages[3].text, "[Plan rev=2]")
      helpers.assert_contains(th.messages[3].text, "steer msg")
      helpers.assert_contains(th.messages[5].text, "[Plan rev=2]")

      local slash = send_ok(th.id, "/help")
      helpers.assert_eq(slash.immediate, true)
      helpers.assert_eq(#th.messages, 6)
    end, {
      reply_rules = {
        rules = {
          { contains = "first turn", gate = "first-turn", reply = "done 1" },
          { contains = "steer msg", reply = "done steer" },
          { contains = "followup msg", reply = "done follow" },
          { contains = "/help", disposition = "handled" },
        },
      },
    })
  end
)

-- apply_plan_patch integration & assistant turn patch handling

suite.test("apply_plan_patch persists updates and syncs existing plan doc", function()
  with_workspace("plan-patch-persist", function(ws, repo)
    local events = {}
    thread.on_event(function(ev)
      if ev.type == "plan_changed" or ev.type == "plan_doc_synced" then
        table.insert(events, ev)
      end
    end)

    local th = assert(thread.create({ ws_id = ws.id, title = "PatchPersist" }))
    local init_res = thread.apply_plan_patch(th.id, {
      expected_revision = 0,
      ops = {
        { op = "set_goal", goal = "Initial patch goal" },
        { op = "add_item", item = { id = "p1", title = "Step one" } },
      },
    })
    helpers.assert_eq(init_res.ok, true)
    helpers.assert_eq(init_res.doc_synced, false)

    assert(thread.sync_plan_doc(th.id))
    local res2 = thread.apply_plan_patch(th.id, {
      expected_revision = 1,
      ops = {
        { op = "set_goal", goal = "Updated patch goal" },
        { op = "set_status", id = "p1", status = "done" },
      },
    })
    helpers.assert_eq(res2.ok, true)
    helpers.assert_eq(res2.revision, 2)
    helpers.assert_eq(res2.doc_synced, true)

    local doc_text = helpers.read_file(assert(thread.plan_doc_path(th.id)))
    helpers.assert_contains(doc_text, "- Revision: 2")
    helpers.assert_contains(doc_text, "Updated patch goal")

    local raw_disk = assert(vim.json.decode(helpers.read_file(repo .. "/.pide/threads.json")))
    helpers.assert_eq(raw_disk.threads[1].plan.revision, 2)
    helpers.assert_eq(raw_disk.threads[1].plan.goal, "Updated patch goal")
    helpers.assert_eq(#events, 4)
  end)
end)

suite.test(
  "apply_plan_patch rejects stale revision and read-only workspace without mutating plan",
  function()
    with_workspace("plan-patch-reject", function(ws, _, ctx)
      local th = assert(thread.create({ ws_id = ws.id, title = "PatchReject" }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Current goal",
          items = { { id = "p1", title = "Step one", status = "pending" } },
        })
      ))
      local bumped = thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "set_goal", goal = "Rev 2 goal" } },
      })
      helpers.assert_eq(bumped.revision, 2)

      local before = assert(thread.get_plan(th.id))
      local stale = thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "set_goal", goal = "Stale overwrite" } },
      }, { record_conflict = false, silent = true })
      helpers.assert_eq(stale.ok, false)
      helpers.assert_eq(stale.code, "revision_conflict")
      helpers.assert_eq(stale.expected_revision, 1)
      helpers.assert_eq(stale.current_revision, 2)
      helpers.assert_eq(assert(thread.get_plan(th.id)), before)

      ctx.on_cleanup("restore store read_only", function()
        ws.store.read_only = false
      end)
      ws.store.read_only = true
      local ro = thread.apply_plan_patch(th.id, {
        expected_revision = 2,
        ops = { { op = "set_goal", goal = "Read only blocked" } },
      })
      helpers.assert_eq(ro.ok, false)
      helpers.assert_eq(ro.code, "read_only")
      helpers.assert_eq(assert(thread.get_plan(th.id)), before)
    end)
  end
)

suite.test("assistant turn applies valid plan patch and syncs plan doc", function()
  local valid_reply = table.concat({
    "Applied step update:",
    "```json pide-plan-patch",
    vim.json.encode({
      expected_revision = 1,
      ops = {
        { op = "set_status", id = "p1", status = "done" },
        { op = "add_item", item = { id = "p2", title = "Next step" } },
      },
    }),
    "```",
  }, "\n")

  with_workspace("plan-patch-agent-valid", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "AgentPatchValid" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Initial goal",
        items = { { id = "p1", title = "First step", status = "in_progress" } },
      })
    ))

    assert(thread.send(th.id, "apply valid patch"))
    wait_settled(th, 2)

    local p2 = assert(thread.get_plan(th.id))
    helpers.assert_eq(p2.revision, 2)
    helpers.assert_eq(#p2.items, 2)
    helpers.assert_eq(p2.items[1].status, "done")
    helpers.assert_eq(p2.items[2].id, "p2")
    helpers.assert_eq(#th.queue.system, 0)
    helpers.assert_eq(th.plan_doc_revision, 2)
  end, {
    reply_rules = { rules = { { contains = "apply valid patch", reply = valid_reply } } },
  })
end)

suite.test(
  "assistant turn rejects stale plan patch via queue.system without automatic retry",
  function()
    local stale_reply = table.concat({
      "Trying stale update:",
      "```json pide-plan-patch",
      '{"expected_revision": 1, "ops": [{"op": "set_goal", "goal": "Stale agent goal"}]}',
      "```",
    }, "\n")

    with_workspace("plan-patch-agent-stale", function(ws)
      local notices, rejected_events = {}, {}
      vim.notify = function(msg, level)
        table.insert(notices, { msg = tostring(msg), level = level })
      end
      thread.on_event(function(ev)
        if ev.type == "plan_patch_rejected" then
          table.insert(rejected_events, ev)
        end
      end)

      local th = assert(thread.create({ ws_id = ws.id, title = "AgentPatchStale" }))
      set_plan_ok(th.id, {
        goal = "Initial goal",
        items = { { id = "p1", title = "First step", status = "in_progress" } },
      })
      local bumped = thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "set_goal", goal = "User priority goal" } },
      })
      helpers.assert_eq(bumped.ok, true)

      send_ok(th.id, "submit stale patch")
      wait_settled(th, 2)
      vim.wait(80, function()
        return #th.messages > 2 or th.status == "running"
      end, 20)

      helpers.assert_eq(#th.messages, 2)
      helpers.assert_eq(assert(thread.get_plan(th.id)).goal, "User priority goal")
      helpers.assert_eq(#th.queue.system, 1)
      helpers.assert_eq(th.queue.system[1].kind, "plan_conflict")
      helpers.assert_eq(th.queue.system[1].delivered, false)
      helpers.assert_contains(th.queue.system[1].text, "expected revision 1")
      helpers.assert_eq(#rejected_events, 1)
      helpers.assert_eq(rejected_events[1].code, "revision_conflict")

      local found_warn = false
      for _, n in ipairs(notices) do
        if n.level == vim.log.levels.WARN and n.msg:find("revision_conflict", 1, true) then
          found_warn = true
          break
        end
      end
      helpers.assert_eq(found_warn, true)
    end, {
      reply_rules = { rules = { { contains = "submit stale patch", reply = stale_reply } } },
    })
  end
)

suite.test(
  "next user turn delivers queued plan conflict notice and rejects malformed patch",
  function()
    local stale_reply = table.concat({
      "```json pide-plan-patch",
      '{"expected_revision": 1, "ops": [{"op": "set_goal", "goal": "Stale"}]}',
      "```",
    }, "\n")
    local malformed_reply = "```json pide-plan-patch\n{bad json\n```"

    with_workspace("plan-patch-agent-malformed", function(ws)
      vim.notify = function() end
      local th = assert(thread.create({ ws_id = ws.id, title = "AgentPatchMalformed" }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Base",
          items = { { id = "p1", title = "Step", status = "in_progress" } },
        })
      ))
      assert(thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "set_goal", goal = "Rev 2" } },
      }).ok == true)

      assert(thread.send(th.id, "submit stale patch"))
      wait_settled(th, 2)
      helpers.assert_eq(th.queue.system[1].delivered, false)

      assert(thread.send(th.id, "submit broken patch"))
      wait_settled(th, 4)

      helpers.assert_contains(th.messages[3].text, '<pide-system-updates version="1">')
      helpers.assert_contains(th.messages[3].text, "revision_conflict")
      helpers.assert_contains(th.messages[3].text, "[Plan rev=2]")
      helpers.assert_eq(th.queue.system[1].delivered, true)
      helpers.assert_eq(#th.queue.system, 2)
      helpers.assert_eq(th.queue.system[2].kind, "notice")
      helpers.assert_contains(th.queue.system[2].text, "invalid_patch_json")
    end, {
      reply_rules = {
        rules = {
          { contains = "submit stale patch", reply = stale_reply },
          { contains = "submit broken patch", reply = malformed_reply },
        },
      },
    })
  end
)

suite.test(
  "Thread winbar displays [Plan conflict] on rejection and clears after delivery",
  function()
    local stale_reply = table.concat({
      "Stale update:",
      "```json pide-plan-patch",
      '{"expected_revision": 1, "ops": [{"op": "set_goal", "goal": "Stale goal"}]}',
      "```",
    }, "\n")

    with_workspace("plan-conflict-winbar", function(ws)
      vim.notify = function() end
      local th = assert(thread.create({
        ws_id = ws.id,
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
      assert(thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "set_goal", goal = "User updated goal" } },
      }).ok == true)

      assert(ui.open_thread(th.id))
      local layout = assert(ui.current_thread_windows())
      helpers.assert_eq(vim.wo[layout.twin].winbar:find("[Plan conflict]", 1, true), nil)

      assert(thread.send(th.id, "trigger conflict"))
      wait_settled(th, 2)
      helpers.wait_for(function()
        return vim.wo[layout.twin].winbar:find("[Plan conflict]", 1, true) ~= nil
      end, 1500, "waiting for [Plan conflict] winbar indicator")
      helpers.assert_eq(th.queue.system[1].kind, "plan_conflict")
      helpers.assert_eq(th.queue.system[1].delivered, false)

      assert(thread.send(th.id, "deliver conflict"))
      wait_settled(th, 4)
      helpers.assert_eq(th.queue.system[1].delivered, true)
      helpers.wait_for(function()
        return vim.wo[layout.twin].winbar:find("[Plan conflict]", 1, true) == nil
      end, 1500, "waiting for [Plan conflict] winbar indicator to clear")
    end, {
      reply_rules = {
        rules = {
          { contains = "trigger conflict", reply = stale_reply },
          { contains = "deliver conflict", reply = "acknowledged" },
        },
      },
    })
  end
)

-- Plan Nudge live routing & gate-controlled dispatch lifecycle

suite.test(
  "nudge_plan sends directly on idle and queues follow_up on running without steer",
  function()
    with_workspace("plan-nudge-active", function(ws)
      local th = assert(thread.create({ ws_id = ws.id, title = "NudgeActive" }))
      set_plan_ok(th.id, {
        goal = "Deliver nudge routing",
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
          { id = "p2", title = "Blocked step", status = "pending", blocked_by = { "p1" } },
        },
      })

      local idle_res = assert(thread.nudge_plan(th.id, { reason = "resume work" }))
      helpers.assert_eq(idle_res.action, "sent")
      helpers.assert_eq(idle_res.mode, "prompt")
      helpers.assert_eq(idle_res.item_id, "p1")
      helpers.assert_contains(idle_res.prompt, "Brief: Wire state-aware routing")
      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000)

      send_ok(th.id, "HOLD:active-turn")
      helpers.assert_eq(th.status, "running")

      local run_res = assert(thread.nudge_plan(th.id, { dedupe_key = "nudge-p1" }))
      helpers.assert_eq(run_res.action, "queued_follow_up")
      helpers.assert_eq(#th.queue.follow_up, 1)
      helpers.assert_eq(#th.queue.steering, 0)

      local dup_res, dup_err = thread.nudge_plan(th.id, { dedupe_key = "nudge-p1" })
      helpers.assert_eq(dup_res, nil)
      helpers.assert_eq(dup_err, "duplicate_queue_item")
      stop_ok(th.id)
    end)
  end
)

suite.test("nudge_plan skips needs_input and failed threads without mutating state", function()
  with_workspace("plan-nudge-skip", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "NudgeSkip" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Respect thread state",
        items = { { id = "p1", title = "Pending step", completion = "done", status = "pending" } },
      })
    ))

    assert(thread.send(th.id, "NEEDS_INPUT:confirm"))
    helpers.wait_for(function()
      return th.status == "needs_input"
    end, 3000)
    local pending_req = th.pending_ui_request
    local msg_count = #th.messages

    local ni_res = assert(thread.nudge_plan(th.id))
    helpers.assert_eq(ni_res.action, "skipped")
    helpers.assert_eq(ni_res.reason, "needs_input")
    helpers.assert_eq(th.pending_ui_request, pending_req)
    helpers.assert_eq(#th.messages, msg_count)

    assert(thread.stop(th.id))
    assert(thread.send(th.id, "ERROR:boom"))
    helpers.wait_for(function()
      return th.status == "failed"
    end, 3000)
    local fail_msgs = #th.messages

    local fail_res = assert(thread.nudge_plan(th.id))
    helpers.assert_eq(fail_res.action, "skipped")
    helpers.assert_eq(fail_res.reason, "failed")
    helpers.assert_eq(#th.messages, fail_msgs)
  end)
end)

suite.test("nudge_plan skips with no_actionable_item when no item is actionable", function()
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
    helpers.assert_eq(none_res.action, "skipped")
    helpers.assert_eq(none_res.reason, "no_actionable_item")
    helpers.assert_eq(#done_th.messages, 0)
  end)
end)

suite.test("nudge_plan rejects read-only workspace", function()
  with_workspace("plan-nudge-ro", function(ws, _, ctx)
    local th = assert(thread.create({ ws_id = ws.id, title = "NudgeReadOnly" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Guard read-only nudge",
        items = { { id = "p1", title = "Step 1", completion = "verified", status = "pending" } },
      })
    ))

    ctx.on_cleanup("restore store read_only", function()
      ws.store.read_only = false
    end)
    ws.store.read_only = true

    local ro_res, ro_err = thread.nudge_plan(th.id)
    helpers.assert_eq(ro_res, nil)
    helpers.assert_eq(ro_err, "read_only")
    helpers.assert_eq(#th.messages, 0)
  end)
end)

suite.test("nudge_plan enforces run-binding gate", function()
  with_workspace("plan-nudge-run-gate", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "NudgeRunGate" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Enforce run gate",
        items = { { id = "p1", title = "Step 1", completion = "verified", status = "pending" } },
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
    helpers.assert_eq(bound_res.action, "sent")
    helpers.assert_eq(#routed, 1)
    helpers.assert_contains(routed[1].text, "[Plan rev=1]")
    assert(thread.unbind_run("run-gate-1"))

    assert(thread.bind_run("run-gate-2", th.id, {}))
    local gate_res, gate_err = thread.nudge_plan(th.id)
    helpers.assert_eq(gate_res, nil)
    helpers.assert_eq(gate_err.code, "run_active")
    assert(thread.unbind_run("run-gate-2"))
  end)
end)

suite.test(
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

      local _, steer_err = thread.nudge_plan(th.id, { steer = true })
      helpers.assert_contains(tostring(steer_err), "steer")
      local _, mode_err = thread.nudge_plan(th.id, { mode = "steer" })
      helpers.assert_contains(tostring(mode_err), "steer")

      local _, done_err = thread.nudge_plan(th.id, { item_id = "p1" })
      helpers.assert_contains(tostring(done_err), "closed")
      local _, drop_err = thread.nudge_plan(th.id, { item_id = "p2" })
      helpers.assert_contains(tostring(drop_err), "closed")

      local _, rev_err = thread.nudge_plan(th.id, { item_id = "p3", expected_revision = 99 })
      helpers.assert_contains(tostring(rev_err), "revision conflict")

      assert(
        thread.reopen_plan_step(th.id, "p1", { allow_initial = true, item_status = "pending" })
      )
      local ok_res = assert(thread.nudge_plan(th.id, { item_id = "p1", expected_revision = 2 }))
      helpers.assert_eq(ok_res.item_id, "p1")
      helpers.assert_eq(ok_res.revision, 2)
      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000)
    end)
  end
)

suite.test(
  "plan nudge withdraw rolls back active dispatch and send rejection records history",
  function()
    with_workspace("plan-nudge-wd-rej", function(ws, _, ctx)
      local th = assert(thread.create({ ws_id = ws.id, title = "PlanWdRej" }))
      ctx.on_cleanup("release gate", function()
        helpers.release_gate(th, "hold-wd")
      end)

      set_plan_ok(th.id, {
        goal = "Track plan nudge withdraw and reject",
        items = { { id = "p1", title = "Active step", status = "in_progress" } },
      })

      send_ok(th.id, "active-hold")
      helpers.wait_for(function()
        return th.status == "running"
      end, 3000)

      local n1 = assert(thread.nudge_plan(th.id, { item_id = "p1", reason = "first attempt" }))
      local d1 = assert(thread.get_plan_dispatch(th.id))
      helpers.assert_eq(d1.delivery_id, n1.delivery_id)
      helpers.assert_eq(d1.status, "queued")

      withdraw_ok(th.id, "follow_up", n1.send_result.item.id)
      helpers.assert_eq(thread.get_plan_dispatch(th.id), nil)
      helpers.assert_eq(assert(thread.get_plan_dispatches(th.id))[1].status, "withdrawn")

      local rej_res, rej_err = thread.nudge_plan(th.id, { item_id = "p1", reason = "will reject" })
      helpers.assert_eq(rej_res, nil)
      helpers.assert_contains(tostring(rej_err), "queue full")
      helpers.assert_eq(thread.get_plan_dispatch(th.id), nil)
      local hist2 = assert(thread.get_plan_dispatches(th.id))
      helpers.assert_eq(#hist2, 2)
      helpers.assert_eq(hist2[2].status, "rejected")

      release_gate_ok(th, "hold-wd")
      wait_settled(th, 2)
    end, {
      reply_rules = {
        rules = {
          { contains = "active-hold", gate = "hold-wd", reply = "busy-done" },
          { contains = "Continue plan item", reply = "Plan step continued." },
        },
        command_faults = {
          follow_up = {
            { action = "ok" },
            { action = "reject", error = "queue full" },
          },
        },
      },
    })
  end
)

suite.test("plan nudge redispatch isolates stale withdraw and settles consumed", function()
  with_workspace("plan-nudge-redisp", function(ws, _, ctx)
    local th = assert(thread.create({ ws_id = ws.id, title = "PlanRedisp" }))
    ctx.on_cleanup("release gate", function()
      helpers.release_gate(th, "hold-redisp")
    end)

    set_plan_ok(th.id, {
      goal = "Track plan nudge redispatch",
      items = { { id = "p1", title = "Active step", status = "in_progress" } },
    })

    send_ok(th.id, "active-hold")
    helpers.wait_for(function()
      return th.status == "running"
    end, 3000)

    local n1 = assert(thread.nudge_plan(th.id, { item_id = "p1", reason = "rev1 attempt" }))
    set_plan_ok(th.id, {
      goal = "Track plan nudge redispatch (v2)",
      items = { { id = "p1", title = "Active step", status = "in_progress" } },
    }, { expected_revision = 1 })
    local n2 = assert(thread.nudge_plan(th.id, { item_id = "p1", reason = "rev2 attempt" }))
    local d2 = assert(thread.get_plan_dispatch(th.id))
    helpers.assert_eq(d2.delivery_id, n2.delivery_id)
    helpers.assert_eq(d2.plan_revision, 2)
    helpers.assert_eq(d2.status, "queued")

    withdraw_ok(th.id, "follow_up", n1.send_result.item.id)
    local after_old_wd = assert(thread.get_plan_dispatch(th.id))
    helpers.assert_eq(after_old_wd.delivery_id, n2.delivery_id)
    helpers.assert_eq(after_old_wd.status, "queued")

    release_gate_ok(th, "hold-redisp")
    helpers.wait_for(function()
      local cur = thread.get_plan_dispatch(th.id)
      return cur and cur.status == "consumed"
    end, 5000)
    local hist = assert(thread.get_plan_dispatches(th.id))
    helpers.assert_eq(#hist, 2)
    helpers.assert_eq(hist[1].status, "withdrawn")
    helpers.assert_eq(hist[2].status, "consumed")
    helpers.assert_eq(assert(thread.get_plan(th.id)).revision, 2)
    wait_settled(th, 4)
  end, {
    reply_rules = {
      rules = {
        { contains = "active-hold", gate = "hold-redisp", reply = "busy-done" },
        { contains = "Continue plan item", reply = "Plan step continued." },
      },
    },
  })
end)

suite.test(
  "plan nudge restart marks in-flight dispatch unknown while preserving terminal history",
  function()
    with_workspace("plan-nudge-restart", function(ws, repo, ctx)
      local pide = require("pide")
      local th = assert(thread.create({ ws_id = ws.id, title = "PlanRestart" }))
      ctx.on_cleanup("release gate", function()
        helpers.release_gate(th, "hold-restart")
      end)

      set_plan_ok(th.id, {
        goal = "Track plan nudge restart",
        items = { { id = "p1", title = "Active step", status = "in_progress" } },
      })

      send_ok(th.id, "active-hold")
      helpers.wait_for(function()
        return th.status == "running"
      end, 3000)

      local n1 = assert(thread.nudge_plan(th.id, { item_id = "p1", reason = "withdrawn" }))
      withdraw_ok(th.id, "follow_up", n1.send_result.item.id)
      local n2 = assert(thread.nudge_plan(th.id, { item_id = "p1", reason = "before restart" }))
      helpers.assert_eq(assert(thread.get_plan_dispatch(th.id)).delivery_id, n2.delivery_id)

      pide.reset_all()
      pide.setup({ agent = { command = ctx.cmd } })
      local ws2 =
        assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
      local th2 = assert(thread.get(th.id))
      helpers.assert_eq(th2.ws_id, ws2.id)

      local restored_active = assert(thread.get_plan_dispatch(th2.id))
      helpers.assert_eq(restored_active.delivery_id, n2.delivery_id)
      helpers.assert_eq(restored_active.status, "unknown")
      helpers.assert_eq(restored_active.reason, "interrupted_after_restart")

      local restored_hist = assert(thread.get_plan_dispatches(th2.id))
      helpers.assert_eq(#restored_hist, 2)
      helpers.assert_eq(restored_hist[1].status, "withdrawn")
      helpers.assert_eq(restored_hist[2].status, "unknown")
      helpers.assert_eq(assert(thread.get_plan(th2.id)).revision, 1)
    end, {
      reply_rules = {
        rules = {
          { contains = "active-hold", gate = "hold-restart", reply = "busy-done" },
          { contains = "Continue plan item", reply = "Plan step continued." },
        },
      },
    })
  end
)

suite.run()
