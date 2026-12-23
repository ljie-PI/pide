local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local subagents = require("pide.subagents")
local thread = require("pide.thread")
local ui = require("pide.ui")
local workspace = require("pide.workspace")

local suite = helpers.new_suite("plans_dispatch")

local function with_workspace(prefix, fn)
  helpers.with_workspace({
    prefix = prefix or "plans-dispatch",
    skip_git_cache_refresh = true,
    setup_opts = { plans = { auto_commit = false } },
  }, function(ctx)
    fn(ctx.ws, ctx.repo, ctx)
  end)
end

local function wait_run_terminal(run_id)
  helpers.wait_for(function()
    local st = subagents.status(run_id)
    return st == "completed" or st == "failed" or st == "cancelled" or st == "budget_exhausted"
  end, 5000, "waiting for subagent run " .. tostring(run_id) .. " to finish")
end

local function seed_dispatch_plan(ws_id, title)
  local th = assert(thread.create({ ws_id = ws_id, title = title }))
  assert(thread.set_plan(
    th.id,
    thread.new_plan({
      goal = "Deliver plan dispatch",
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
              refs = { files = { "app.lua" }, specs = { "dispatch-spec" } },
            },
          },
        },
      },
    })
  ))
  assert(thread.sync_plan_doc(th.id))
  return th
end

suite.test(
  "build_plan_item_create_opts populates task package and inline plan attachment",
  function()
    with_workspace("plan-item-create-opts", function(ws)
      local th = seed_dispatch_plan(ws.id, "DispatchPlan")
      local create_opts = assert(ui.build_plan_item_create_opts(th.id, "p2"))
      helpers.assert_eq(create_opts.parent_thread_id, th.id)
      helpers.assert_eq(create_opts.source_workspace_id, ws.id)
      helpers.assert_eq(create_opts.source.kind, "plan_item")
      helpers.assert_eq(create_opts.source.item_id, "p2")
      helpers.assert_eq(create_opts.spawn_opts.isolation_policy, nil)

      local pkg = assert(ui.build_task_package(create_opts.task))
      helpers.assert_eq(pkg.role, "worker")
      helpers.assert_contains(pkg.goal, "Wire plan dispatch")
      helpers.assert_eq(pkg.completion, "unit tests green")
      helpers.assert_contains(pkg.instructions, "[Plan rev=1]")
      helpers.assert_contains(pkg.instructions, "Reuse unified subagent float")
      helpers.assert_contains(pkg.instructions, "dispatch-spec")
      helpers.assert_eq(pkg.attachments[1], {
        kind = "plan",
        id = "p2",
        revision = "1",
        note = "Plan item p2: Wire plan dispatch",
      })
    end)
  end
)

suite.test(
  "plan view s key opens subagent creation float and cancel leaves item pending",
  function()
    with_workspace("plan-item-float-cancel", function(ws)
      local th = seed_dispatch_plan(ws.id, "DispatchFloat")
      assert(ui.open_plan_view({ thread_id = th.id }))
      local pv = assert(ui.current_plan_view())
      vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["p2"], 0 })
      vim.api.nvim_feedkeys("s", "x", false)

      local float = assert(ui.floats.active_floats()[1], "expected subagent creation float")
      local state = float.get_state()
      helpers.assert_eq(float.mode, "single")
      helpers.assert_eq(float.source.kind, "plan_item")
      helpers.assert_eq(float.source.item_id, "p2")
      helpers.assert_eq(state.role, "worker")
      helpers.assert_contains(state.goal, "Wire plan dispatch")
      helpers.assert_eq(state.completion, "unit tests green")
      helpers.assert_eq(state.attachments[1].path, nil)

      float.cancel()
      helpers.assert_eq(#ui.floats.active_floats(), 0)
      helpers.assert_eq(
        assert(thread.find_plan_item(thread.get_plan(th.id), "p2")).status,
        "pending"
      )
    end)
  end
)

local function reload_plan_item(ws, repo, tid, item_id)
  ws.store:close()
  helpers.reset_all_modules()
  local ws2 = assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
  assert(thread.restore_workspace(ws2))
  return assert(thread.find_plan_item(assert(thread.get_plan(tid)), item_id))
end

suite.test(
  "plan item dispatch marks item delegated with persisted run_id and thread_id across reload",
  function()
    with_workspace("plan-item-delegate", function(ws, repo)
      local th = assert(thread.create({ ws_id = ws.id, title = "DelegatePlan" }))
      local plan = assert(thread.set_plan(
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
      local pv = assert(ui.open_plan_view({ thread_id = th.id }))
      vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id[plan.items[1].id], 0 })
      vim.api.nvim_feedkeys("s", "x", false)

      local float = assert(ui.floats.active_floats()[1], "expected subagent creation float")
      local res = assert(float.submit())
      helpers.assert_eq(res.plan_item.status, "delegated")
      helpers.assert_eq(res.thread.origin, "subagent")
      helpers.assert_eq(res.thread.parent_id, th.id)
      helpers.assert_eq(res.run.workspace_resolution.decision, "use_worktree")
      assert(res.run.execution_workspace_id ~= ws.id)

      wait_run_terminal(res.run.run_id)

      local tag = string.format("[run:%s · thread:%s]", res.run.run_id, res.thread.id)
      helpers.assert_contains(helpers.buf_text(pv.frame.buf), tag)
      helpers.assert_contains(helpers.read_file(synced1.path), tag)

      local reloaded_item = reload_plan_item(ws, repo, th.id, "p1")
      helpers.assert_eq(reloaded_item.status, "delegated")
      helpers.assert_eq(reloaded_item.run_id, res.run.run_id)
      helpers.assert_eq(reloaded_item.thread_id, res.thread.id)
    end)
  end
)

suite.test("plan item dispatch rejects done and dropped items", function()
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
    helpers.assert_eq(done_res, nil)
    helpers.assert_eq(done_err, "item_not_dispatchable")

    local drop_res, drop_err = ui.open_plan_item_dispatch(th.id, "p2")
    helpers.assert_eq(drop_res, nil)
    helpers.assert_eq(drop_err, "item_not_dispatchable")
    helpers.assert_eq(#ui.floats.active_floats(), 0)
  end)
end)

suite.test("plan item dispatch rejects already delegated items", function()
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
    helpers.assert_eq(dup_res, nil)
    helpers.assert_eq(dup_err, "already_delegated")
    helpers.assert_eq(#ui.floats.active_floats(), 0)
  end)
end)

suite.test("plan dispatch and delegation reject read-only workspaces", function()
  with_workspace("plan-dispatch-readonly", function(ws, _, ctx)
    local th = assert(thread.create({ ws_id = ws.id, title = "ReadOnlyDispatchPlan" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Guard read-only workspace",
        items = { { id = "p1", title = "Pending step", status = "pending" } },
      })
    ))

    ctx.on_cleanup("restore store read_only", function()
      ws.store.read_only = false
    end)
    ws.store.read_only = true

    local item_res, item_err = ui.open_plan_item_dispatch(th.id, "p1")
    local fan_res, fan_err = ui.dispatch_unblocked_plan_steps(th.id, { confirm = true })
    local del_res, del_err = thread.delegate_plan_item(th.id, "p1", "run-ro", "t-ro")

    helpers.assert_eq(item_res, nil)
    helpers.assert_eq(item_err, "read_only")
    helpers.assert_eq(fan_res, nil)
    helpers.assert_eq(fan_err, "read_only")
    helpers.assert_eq(del_res, nil)
    helpers.assert_eq(del_err, "read_only")
    helpers.assert_eq(#ui.floats.active_floats(), 0)
  end)
end)

suite.test("parallel unblocked dispatch rejects when no unblocked items are ready", function()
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
    helpers.assert_eq(res, nil)
    helpers.assert_eq(err, "no_ready_items")
    helpers.assert_eq(#ui.floats.active_floats(), 0)
  end)
end)

local function seed_parallel_plan(ws_id)
  local th = assert(thread.create({ ws_id = ws_id, title = "ParallelPlan" }))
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
  return th, assert(thread.sync_plan_doc(th.id))
end

suite.test("plan view S key opens fan-out creation float listing only ready items", function()
  with_workspace("plan-parallel-float", function(ws)
    local th = seed_parallel_plan(ws.id)
    assert(ui.open_plan_view({ thread_id = th.id }))
    vim.api.nvim_feedkeys("S", "x", false)

    local float = assert(ui.floats.active_floats()[1], "expected unified fan-out creation float")
    helpers.assert_eq(float.mode, "fanout")
    helpers.assert_eq(float.source.kind, "plan_fanout")
    helpers.assert_eq(float.source.thread_id, th.id)

    local text = helpers.buf_text(float.buf)
    helpers.assert_contains(text, "Tasks (3):")
    helpers.assert_contains(text, "[p1] Ready step A")
    helpers.assert_contains(text, "[p2] Ready step B")
    helpers.assert_contains(text, "[l1] Ready loose step")
    helpers.assert_contains(text, "[ Spawn 3 Subagents ]")
    helpers.assert_eq(text:find("[p3]", 1, true), nil)
    float.cancel()
  end)
end)

local function assert_isolated_workers(ws_id, parent_tid, items)
  local seen_runs, seen_threads, seen_ws = {}, {}, {}
  for _, item in ipairs(items) do
    helpers.assert_eq(item.status, "delegated")
    assert(not seen_runs[item.run_id], "duplicate run_id")
    assert(not seen_threads[item.thread_id], "duplicate thread_id")
    seen_runs[item.run_id] = true
    seen_threads[item.thread_id] = true

    local run = assert(subagents.get(item.run_id))
    helpers.assert_eq(run.workspace_resolution.decision, "use_worktree")
    assert(run.execution_workspace_id ~= ws_id)
    assert(not seen_ws[run.execution_workspace_id], "workers must not share a worktree")
    seen_ws[run.execution_workspace_id] = true

    local child = assert(thread.get(item.thread_id))
    helpers.assert_eq(child.origin, "subagent")
    helpers.assert_eq(child.parent_id, parent_tid)
    wait_run_terminal(item.run_id)
  end
end

suite.test(
  "parallel unblocked dispatch delegates ready items into distinct isolated worktrees",
  function()
    with_workspace("plan-parallel-dispatch", function(ws)
      local th, synced = seed_parallel_plan(ws.id)
      assert(ui.open_plan_view({ thread_id = th.id }))
      local pv = assert(ui.current_plan_view())
      vim.api.nvim_feedkeys("S", "x", false)
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
      helpers.assert_eq(#ui.floats.active_floats(), 0)

      local after = assert(thread.get_plan(th.id))
      local p1 = assert(thread.find_plan_item(after, "p1"))
      local p2 = assert(thread.find_plan_item(after, "p2"))
      local p3 = assert(thread.find_plan_item(after, "p3"))
      local p4 = assert(thread.find_plan_item(after, "p4"))
      local l1 = assert(thread.find_plan_item(after, "l1"))

      helpers.assert_eq(p3.status, "pending")
      helpers.assert_eq(p3.run_id, nil)
      helpers.assert_eq(p4.status, "in_progress")
      assert_isolated_workers(ws.id, th.id, { p1, p2, l1 })

      local pv_text = helpers.buf_text(pv.frame.buf)
      helpers.assert_contains(pv_text, "- [@] [p1]")
      helpers.assert_contains(pv_text, "- [@] [p2]")
      helpers.assert_contains(pv_text, "- [@] [l1]")
      helpers.assert_contains(pv_text, "- [ ] [p3]")

      local doc_text = helpers.read_file(synced.path)
      helpers.assert_contains(doc_text, "- [@] [p1]")
      helpers.assert_contains(doc_text, "- [@] [l1]")
    end)
  end
)

suite.test("plan dispatch downgrades isolation for explicit untracked plan attachment", function()
  with_workspace("plan-dispatch-untracked-att", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "IsolationPlanAtt" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Verify fail-closed isolation downgrade",
        items = { { id = "p1", title = "With untracked plan attachment", status = "pending" } },
      })
    ))
    local synced = assert(thread.sync_plan_doc(th.id))

    local att_float = assert(ui.open_plan_item_dispatch(th.id, "p1", {
      attachments = { { kind = "plan", path = synced.rel_path } },
    }))
    local att_res = assert(att_float.submit())
    helpers.assert_eq(att_res.run.execution_workspace_id, ws.id)
    helpers.assert_eq(att_res.run.workspace_resolution.decision, "disable_isolation")
    helpers.assert_eq(att_res.run.workspace_resolution.reason_code, "untracked_file")
    helpers.assert_eq(att_res.run.workspace_resolution.shared_file_warning, true)
    wait_run_terminal(att_res.run.run_id)
  end)
end)

suite.test(
  "parallel plan dispatch downgrades isolation when tracked files have uncommitted changes",
  function()
    with_workspace("plan-dispatch-dirty-tracked", function(ws, repo)
      local th = assert(thread.create({ ws_id = ws.id, title = "IsolationPlanDirty" }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Verify fail-closed downgrade on dirty files",
          items = { { id = "p2", title = "With dirty tracked file", status = "pending" } },
        })
      ))

      vim.fn.writefile({ "modified" }, repo .. "/app.lua")
      local dirty_res = assert(ui.dispatch_unblocked_plan_steps(th.id, { confirm = true }))
      helpers.assert_eq(dirty_res.count, 1)
      helpers.assert_eq(dirty_res.dispatched[1].item_id, "p2")
      local dirty_run = dirty_res.dispatched[1].run
      helpers.assert_eq(dirty_run.execution_workspace_id, ws.id)
      helpers.assert_eq(dirty_run.workspace_resolution.decision, "disable_isolation")
      helpers.assert_eq(dirty_run.workspace_resolution.reason_code, "uncommitted_changes")
      helpers.assert_eq(dirty_run.workspace_resolution.shared_file_warning, true)
      wait_run_terminal(dirty_run.run_id)
    end)
  end
)

suite.run()
