local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local background = require("pide.background")
local config = require("pide.config")
local subagents = require("pide.subagents")
local thread = require("pide.thread")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local suite = helpers.new_suite("step_commit")

local function with_workspace(prefix, fn, extra_opts)
  local opts = vim.tbl_extend("force", {
    prefix = prefix or "step-commit",
    skip_git_cache_refresh = true,
  }, extra_opts or {})
  helpers.with_workspace(opts, function(ctx)
    fn(ctx.ws, ctx.repo, ctx)
  end)
end

local function git_head(repo)
  return vim.trim(assert(util.run_git(repo, { "rev-parse", "HEAD" })))
end

local function git_commit_count(repo)
  return tonumber(vim.trim(assert(util.run_git(repo, { "rev-list", "--count", "HEAD" }))))
end

local function git_cached_names(repo)
  return vim.trim(assert(util.run_git(repo, { "diff", "--cached", "--name-only" })))
end

local function git_status_porcelain(repo)
  return vim.trim(assert(util.run_git(repo, { "status", "--porcelain=v1" })))
end

local function git_show_files(repo, rev)
  local files = util.split_lines(
    vim.trim(assert(util.run_git(repo, { "show", "--name-only", "--format=", rev or "HEAD" })))
  )
  table.sort(files)
  return files
end

local function wait_run_terminal(run_id)
  helpers.wait_for(function()
    local st = subagents.status(run_id)
    return st == "completed" or st == "failed" or st == "cancelled" or st == "budget_exhausted"
  end, 5000, "waiting for subagent run " .. tostring(run_id) .. " to finish")
end

local function select_picker_row(delta)
  local picker = assert(ui.floats.active_floats()[1], "expected active picker float")
  if delta and delta ~= 0 then
    picker.move(delta)
  end
  picker.confirm()
  helpers.assert_eq(#ui.floats.active_floats(), 0)
end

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

local function set_plan_ok(tid, spec, opts)
  return assert(thread.set_plan(tid, thread.new_plan(spec), opts))
end

local function apply_patch_ok(tid, patch, opts)
  local res = assert(thread.apply_plan_patch(tid, patch, opts))
  assert(res.ok == true, tostring(res.message or res.code))
  return res
end

local function record_write_ok(tid, step_id, path)
  return assert(thread.record_step_write(tid, step_id, path))
end

local function run_git_ok(repo, args)
  return assert(util.run_git(repo, args))
end

local function send_ok(tid, text, opts)
  return assert(thread.send(tid, text, opts))
end

local function stop_ok(tid)
  assert(thread.stop(tid))
end

local function reload_workspace(ws, repo)
  ws.store:close()
  helpers.reset_all_modules()
  local ws2 = assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
  assert(thread.restore_workspace(ws2))
  return ws2
end

-- Core temp-index staging, commit persistence, and rename handling

suite.test(
  "step commit stages only attributed paths on a clean baseline and persists SHA",
  function()
    with_workspace("step-commit-clean", function(ws, repo)
      local th = assert(thread.create({ ws_id = ws.id, title = "StepCommitClean" }))
      set_plan_ok(th.id, {
        goal = "Implement step commits",
        items = {
          { id = "p1", title = "Add feature and remove legacy", status = "pending" },
        },
      })

      local baseline = assert(thread.begin_step_commit(th.id, "p1"))
      local head_before = assert(baseline.head_sha)
      local empty_res = assert(thread.commit_step(th.id, "p1"))
      helpers.assert_eq(empty_res.reason, "no_changes")

      vim.fn.mkdir(repo .. "/sub", "p")
      vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
      vim.fn.writefile({ "return 'new'" }, repo .. "/sub/feature.lua")
      vim.fn.delete(repo .. "/helper.lua")
      local recorded = {
        record_write_ok(th.id, "p1", "app.lua"),
        record_write_ok(th.id, "p1", [[sub\feature.lua]]),
        record_write_ok(th.id, "p1", repo .. "/helper.lua"),
      }
      helpers.assert_eq(recorded, { "app.lua", "sub/feature.lua", "helper.lua" })

      local res = assert(
        thread.commit_step(th.id, "p1", { message = "feat: implement step p1\r\n\r\ndetails" })
      )
      helpers.assert_eq(res.committed, true)
      helpers.assert_eq(res.subject, "feat: implement step p1")
      assert(res.sha ~= head_before)
      helpers.assert_eq(git_head(repo), res.sha)
      helpers.assert_eq(git_show_files(repo), { "app.lua", "helper.lua", "sub/feature.lua" })
      helpers.assert_eq(git_status_porcelain(repo), "")

      local saved_id, saved_sha = th.id, res.sha
      reload_workspace(ws, repo)
      local restored_th = assert(thread.get(saved_id))
      local restored_steps = assert(thread.get_plan_steps(saved_id, "p1"))
      helpers.assert_eq(restored_th.step_commits[1].sha, saved_sha)
      helpers.assert_eq(restored_steps[1].refs.commits[1], saved_sha)
    end)
  end
)

suite.test(
  "step commit handles attributed delete+create rename without false post_check drift",
  function()
    with_workspace("step-commit-rename", function(ws, repo)
      local th = assert(thread.create({ ws_id = ws.id, title = "StepCommitRename" }))
      local baseline = assert(thread.begin_step_commit(th.id, "p1"))

      local content = vim.fn.readfile(repo .. "/helper.lua")
      vim.fn.delete(repo .. "/helper.lua")
      vim.fn.writefile(content, repo .. "/new_name.lua")
      helpers.assert_eq(thread.record_step_write(th.id, "p1", "helper.lua"), "helper.lua")
      helpers.assert_eq(thread.record_step_write(th.id, "p1", "new_name.lua"), "new_name.lua")

      local res = assert(thread.commit_step(th.id, "p1", { message = "refactor: rename module" }))
      helpers.assert_eq(res.committed, true, tostring(res.message))
      assert(res.sha ~= baseline.head_sha)
      helpers.assert_eq(res.files, { "helper.lua", "new_name.lua" })
      helpers.assert_eq(git_status_porcelain(repo), "")
    end)
  end
)

suite.test("step commit commits tool-only edit with exact mode and clean index", function()
  with_workspace("step-commit-tool-only", function(ws, repo)
    local th = assert(thread.create({ ws_id = ws.id, title = "AttrToolOnly" }))
    local b = assert(thread.begin_step_commit(th.id, "p_ok"))
    vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
    helpers.assert_eq(thread.record_step_write(th.id, "p_ok", "app.lua"), "app.lua")

    local res = assert(thread.commit_step(th.id, "p_ok", { message = "feat: tool only" }))
    helpers.assert_eq(res.committed, true)
    assert(res.sha ~= b.head_sha)
    local ls_tree = vim.trim(assert(util.run_git(repo, { "ls-tree", res.sha, "--", "app.lua" })))
    helpers.assert_eq(vim.startswith(ls_tree, "100644 blob "), true)
    helpers.assert_eq(git_status_porcelain(repo), "")
    helpers.assert_eq(git_cached_names(repo), "")
  end)
end)

-- 5-source exclusivity and concurrency mutex

suite.test("step commit blocks when an active background task exists in the workspace", function()
  with_workspace("step-commit-bg", function(ws, repo, ctx)
    local th = assert(thread.create({ ws_id = ws.id, title = "BgBlocked" }))
    local baseline = assert(thread.begin_step_commit(th.id, "p1"))
    vim.fn.writefile({ "updated" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua"))

    local orig_bg = background.active_tasks
    ctx.on_cleanup("restore background.active_tasks", function()
      background.active_tasks = orig_bg
    end)
    background.active_tasks = function(query_ws)
      return query_ws == ws.id and { { task_id = "bg-1", status = "running" } } or {}
    end

    local busy, busy_reason = thread.workspace_busy(ws.id, { thread_id = th.id, step_id = "p1" })
    helpers.assert_eq(busy, true)
    helpers.assert_eq(busy_reason, "background_task")

    local res = assert(thread.commit_step(th.id, "p1"))
    helpers.assert_eq(res.committed, false)
    helpers.assert_eq(res.reason, "background_task")
    helpers.assert_contains(res.message, "bg-1")
    helpers.assert_eq(git_head(repo), baseline.head_sha)
    helpers.assert_eq(git_cached_names(repo), "")
  end)
end)

suite.test(
  "step commit blocks on another active subagent run but allows the step's own bound run",
  function()
    with_workspace("step-commit-subagent", function(ws, repo, ctx)
      local th = assert(thread.create({ ws_id = ws.id, title = "SubagentBlocked" }))
      local baseline = assert(thread.begin_step_commit(th.id, "p1", { run_id = "run-self" }))
      vim.fn.writefile({ "updated" }, repo .. "/app.lua")
      assert(thread.record_step_write(th.id, "p1", "app.lua"))

      local active_list = {
        { run_id = "run-self", status = "running", execution_workspace_id = ws.id },
        { run_id = "run-other", status = "running", execution_workspace_id = ws.id },
      }
      local orig_runs = subagents.active_runs
      ctx.on_cleanup("restore subagents.active_runs", function()
        subagents.active_runs = orig_runs
      end)
      subagents.active_runs = function(query_ws)
        return query_ws == ws.id and active_list or {}
      end

      local blocked = assert(thread.commit_step(th.id, "p1"))
      helpers.assert_eq(blocked.committed, false)
      helpers.assert_eq(blocked.reason, "subagent_run")
      helpers.assert_contains(blocked.message, "run-other")
      helpers.assert_eq(git_head(repo), baseline.head_sha)

      active_list = { { run_id = "run-self", status = "running", execution_workspace_id = ws.id } }
      local allowed = assert(thread.commit_step(th.id, "p1", { message = "feat: own run" }))
      helpers.assert_eq(allowed.committed, true)
      assert(allowed.sha ~= baseline.head_sha)
    end)
  end
)

suite.test("step commit blocks when another thread in the same workspace is active", function()
  with_workspace("step-commit-thread", function(ws, repo)
    local th1 = assert(thread.create({ ws_id = ws.id, title = "StepOwner" }))
    local th2 = assert(thread.create({ ws_id = ws.id, title = "OtherRunning" }))
    local baseline = assert(thread.begin_step_commit(th1.id, "p1"))

    vim.fn.writefile({ "updated" }, repo .. "/app.lua")
    assert(thread.record_step_write(th1.id, "p1", "app.lua"))

    assert(thread.send(th2.id, "HOLD:busy-peer"))
    helpers.assert_eq(th2.status, "running")

    local busy, busy_reason = thread.workspace_busy(ws.id, { thread_id = th1.id, step_id = "p1" })
    helpers.assert_eq(busy, true)
    helpers.assert_eq(busy_reason, "active_thread")

    local res = assert(thread.commit_step(th1.id, "p1"))
    helpers.assert_eq(res.committed, false)
    helpers.assert_eq(res.reason, "active_thread")
    helpers.assert_contains(res.message, th2.id)
    helpers.assert_eq(git_head(repo), baseline.head_sha)
    helpers.assert_eq(git_cached_names(repo), "")
    assert(thread.stop(th2.id))
  end)
end)

suite.test("step commit blocks when a transient peer thread runs mid-step", function()
  with_workspace("step-commit-transient-peer", function(ws, repo)
    local th1 = assert(thread.create({ ws_id = ws.id, title = "StepOwner" }))
    local th2 = assert(thread.create({ ws_id = ws.id, title = "TransientPeer" }))

    local b1 = assert(thread.begin_step_commit(th1.id, "p1"))
    send_ok(th2.id, "quick transient peer turn")
    helpers.wait_for(function()
      return th2.status == "idle" and #th2.messages >= 2
    end, 3000)
    vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
    record_write_ok(th1.id, "p1", "app.lua")

    local peer_res = assert(thread.commit_step(th1.id, "p1"))
    helpers.assert_eq(peer_res.committed, false)
    helpers.assert_eq(peer_res.reason, "active_thread")
    helpers.assert_contains(peer_res.message, th2.id)
    helpers.assert_eq(git_head(repo), b1.head_sha)
  end)
end)

suite.test("step commit blocks when a transient same-workspace subagent runs mid-step", function()
  with_workspace("step-commit-transient-sub", function(ws, repo)
    local th1 = assert(thread.create({ ws_id = ws.id, title = "StepOwner" }))
    local b2 = assert(thread.begin_step_commit(th1.id, "p2"))
    local sub_run = assert(subagents.spawn({
      goal = "transient same-workspace check",
      workspace = { mode = "current" },
    }, { source_workspace_id = ws.id }))
    wait_run_terminal(sub_run.run_id)
    helpers.assert_eq(#subagents.active_runs(ws.id), 0)

    vim.fn.writefile({ "return 3" }, repo .. "/app.lua")
    record_write_ok(th1.id, "p2", "app.lua")
    local sub_res = assert(thread.commit_step(th1.id, "p2"))
    helpers.assert_eq(sub_res.committed, false)
    helpers.assert_eq(sub_res.reason, "subagent_run")
    helpers.assert_contains(sub_res.message, sub_run.run_id)
    helpers.assert_eq(git_head(repo), b2.head_sha)
  end)
end)

suite.test("step commit blocks when a peer thread was active at step start", function()
  with_workspace("step-commit-transient-start", function(ws, repo)
    local th1 = assert(thread.create({ ws_id = ws.id, title = "StepOwner" }))
    local th2 = assert(thread.create({ ws_id = ws.id, title = "BusyAtStart" }))

    assert(thread.send(th2.id, "HOLD:busy-at-step-start"))
    helpers.assert_eq(th2.status, "running")
    local b3 = assert(thread.begin_step_commit(th1.id, "p3"))
    assert(thread.stop(th2.id))
    helpers.assert_eq(th2.status, "idle")

    vim.fn.writefile({ "return 4" }, repo .. "/app.lua")
    assert(thread.record_step_write(th1.id, "p3", "app.lua"))

    local start_res = assert(thread.commit_step(th1.id, "p3"))
    helpers.assert_eq(start_res.committed, false)
    helpers.assert_eq(start_res.reason, "active_thread")
    helpers.assert_contains(start_res.message, th2.id)
    helpers.assert_eq(git_head(repo), b3.head_sha)
  end)
end)

-- Dirty baseline, unattributed files, index/HEAD/branch drift, and config/RO guards

suite.test(
  "step commit refuses dirty baseline with pre-existing unstaged or staged changes",
  function()
    with_workspace("step-commit-dirty-tracked", function(ws, repo)
      local th = assert(thread.create({ ws_id = ws.id, title = "DirtyBaselineGuard" }))

      vim.fn.writefile({ "return 'unstaged'" }, repo .. "/helper.lua")
      local b1 = assert(thread.begin_step_commit(th.id, "p1"))
      vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
      record_write_ok(th.id, "p1", "app.lua")
      local unstaged_res = assert(thread.commit_step(th.id, "p1"))
      helpers.assert_eq(unstaged_res.committed, false)
      helpers.assert_eq(unstaged_res.reason, "dirty_baseline")
      helpers.assert_contains(unstaged_res.message, "helper.lua")
      helpers.assert_eq(git_head(repo), b1.head_sha)

      run_git_ok(repo, { "add", "--", "helper.lua" })
      local b2 = assert(thread.begin_step_commit(th.id, "p2"))
      record_write_ok(th.id, "p2", "app.lua")
      local staged_res = assert(thread.commit_step(th.id, "p2"))
      helpers.assert_eq(staged_res.committed, false)
      helpers.assert_eq(staged_res.reason, "dirty_baseline")
      helpers.assert_eq(git_head(repo), b2.head_sha)
    end)
  end
)

suite.test("step commit refuses dirty baseline with pre-existing untracked files", function()
  with_workspace("step-commit-dirty-untracked", function(ws, repo)
    local th = assert(thread.create({ ws_id = ws.id, title = "DirtyUntrackedGuard" }))
    vim.fn.writefile({ "scratch" }, repo .. "/scratch.txt")
    local b = assert(thread.begin_step_commit(th.id, "p3"))
    vim.fn.writefile({ "return 3" }, repo .. "/app.lua")
    record_write_ok(th.id, "p3", "app.lua")

    local untracked_res = assert(thread.commit_step(th.id, "p3"))
    helpers.assert_eq(untracked_res.committed, false)
    helpers.assert_eq(untracked_res.reason, "dirty_baseline")
    helpers.assert_contains(untracked_res.message, "scratch.txt")
    helpers.assert_eq(git_head(repo), b.head_sha)
  end)
end)

suite.test("step commit fails closed on unattributed workspace files", function()
  with_workspace("step-commit-unattributed", function(ws, repo)
    local th = assert(thread.create({ ws_id = ws.id, title = "UnattributedGuard" }))
    local baseline = assert(thread.begin_step_commit(th.id, "p1"))

    vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua"))
    vim.fn.writefile({ "rogue" }, repo .. "/external.lua")

    local unknown_res = assert(thread.commit_step(th.id, "p1"))
    helpers.assert_eq(unknown_res.committed, false)
    helpers.assert_eq(unknown_res.reason, "unknown_write_set")
    helpers.assert_eq(unknown_res.unknown_paths, { "external.lua" })
    helpers.assert_contains(unknown_res.message, "external.lua")
    helpers.assert_eq(git_head(repo), baseline.head_sha)
    helpers.assert_eq(git_cached_names(repo), "")
  end)
end)

suite.test("step commit fails closed on pre-staged git index entries added during step", function()
  with_workspace("step-commit-prestaged", function(ws, repo)
    local th = assert(thread.create({ ws_id = ws.id, title = "PreStagedGuard" }))
    local baseline = assert(thread.begin_step_commit(th.id, "p1"))

    vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua"))
    vim.fn.writefile({ "return 'staged'" }, repo .. "/helper.lua")
    assert(util.run_git(repo, { "add", "--", "helper.lua" }))

    local staged_res = assert(thread.commit_step(th.id, "p1"))
    helpers.assert_eq(staged_res.committed, false)
    helpers.assert_eq(staged_res.reason, "external_change")
    helpers.assert_eq(git_head(repo), baseline.head_sha)
    helpers.assert_eq(git_cached_names(repo), "helper.lua")
  end)
end)

suite.test("step commit fails closed when unknown write is explicitly recorded", function()
  with_workspace("step-commit-explicit-unknown", function(ws, repo)
    local th = assert(thread.create({ ws_id = ws.id, title = "ExplicitUnknownGuard" }))
    local baseline = assert(thread.begin_step_commit(th.id, "p1"))

    vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua"))
    assert(thread.record_step_unknown_write(th.id, "p1", "bash command executed"))

    local tool_res = assert(thread.commit_step(th.id, "p1"))
    helpers.assert_eq(tool_res.committed, false)
    helpers.assert_eq(tool_res.reason, "unknown_write_set")
    helpers.assert_contains(tool_res.message, "bash command executed")
    helpers.assert_eq(git_head(repo), baseline.head_sha)
  end)
end)

suite.test("step commit fails closed when HEAD drifts externally during step", function()
  with_workspace("step-commit-head-drift", function(ws, repo)
    local th = assert(thread.create({ ws_id = ws.id, title = "HeadDriftGuard" }))
    assert(thread.begin_step_commit(th.id, "p1"))

    vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua"))
    vim.fn.writefile({ "external commit" }, repo .. "/side.txt")
    assert(util.run_git(repo, { "add", "--", "side.txt" }))
    assert(util.run_git(repo, { "commit", "-m", "external head advance" }))

    local head_res = assert(thread.commit_step(th.id, "p1"))
    helpers.assert_eq(head_res.committed, false)
    helpers.assert_eq(head_res.reason, "external_change")
    helpers.assert_contains(head_res.message, "HEAD moved")
  end)
end)

suite.test("step commit fails closed when git branch changes on same HEAD SHA", function()
  with_workspace("step-commit-branch-switch", function(ws, repo)
    local th = assert(thread.create({ ws_id = ws.id, title = "BranchSwitch" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Detect branch switch on same SHA",
        items = { { id = "s1", title = "Active step", status = "in_progress" } },
      })
    ))
    local head_initial = git_head(repo)

    vim.fn.writefile({ "return 10" }, repo .. "/app.lua")
    helpers.assert_eq(thread.record_step_write(th.id, "s1", "app.lua"), "app.lua")
    assert(util.run_git(repo, { "checkout", "-q", "-b", "alt-branch" }))

    local branch_res = assert(thread.commit_step(th.id, "s1"))
    helpers.assert_eq(branch_res.committed, false)
    helpers.assert_eq(branch_res.reason, "external_change")
    helpers.assert_contains(branch_res.message, "branch")
    helpers.assert_eq(git_head(repo), head_initial)
  end)
end)

suite.test("step commit refuses when plans.auto_commit is disabled globally or per-call", function()
  with_workspace("step-commit-toggle", function(ws, repo, ctx)
    local saved_cfg = vim.deepcopy(config.get())
    ctx.on_cleanup("restore config", function()
      config.apply(saved_cfg)
    end)

    local th = assert(thread.create({ ws_id = ws.id, title = "ToggleGuard" }))
    local baseline = assert(thread.begin_step_commit(th.id, "p1"))
    vim.fn.writefile({ "updated" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua"))

    config.apply(vim.tbl_deep_extend("force", vim.deepcopy(saved_cfg), {
      plans = { auto_commit = false },
    }))
    local global_off = assert(thread.commit_step(th.id, "p1"))
    helpers.assert_eq(global_off.committed, false)
    helpers.assert_eq(global_off.reason, "auto_commit_disabled")
    helpers.assert_eq(git_head(repo), baseline.head_sha)

    config.apply(vim.tbl_deep_extend("force", vim.deepcopy(saved_cfg), {
      plans = { auto_commit = true },
    }))
    local per_call_off = assert(thread.commit_step(th.id, "p1", { auto_commit = false }))
    helpers.assert_eq(per_call_off.committed, false)
    helpers.assert_eq(per_call_off.reason, "auto_commit_disabled")
    helpers.assert_eq(git_head(repo), baseline.head_sha)
  end)
end)

suite.test("step commit refuses on read-only workspace", function()
  with_workspace("step-commit-ro", function(ws, repo, ctx)
    local th = assert(thread.create({ ws_id = ws.id, title = "ReadOnlyCommitGuard" }))
    local baseline = assert(thread.begin_step_commit(th.id, "p1"))
    vim.fn.writefile({ "updated" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua"))

    ctx.on_cleanup("restore store read_only", function()
      ws.store.read_only = false
    end)
    ws.store.read_only = true

    local ro_res = assert(thread.commit_step(th.id, "p1"))
    helpers.assert_eq(ro_res.committed, false)
    helpers.assert_eq(ro_res.reason, "read_only")
    helpers.assert_eq(git_head(repo), baseline.head_sha)
  end)
end)

suite.test("plan patch cannot bypass disabled plans.auto_commit or inject commit flags", function()
  with_workspace("plan-patch-auto-commit-guard", function(ws, repo, ctx)
    local saved_cfg = vim.deepcopy(config.get())
    ctx.on_cleanup("restore config", function()
      config.apply(saved_cfg)
    end)

    local th = assert(thread.create({ ws_id = ws.id, title = "PatchAuthGuard" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Respect auto_commit config",
        items = { { id = "p1", title = "Step 1", status = "in_progress" } },
      })
    ))
    local head_before = git_head(repo)

    local bad_field = thread.apply_plan_patch(th.id, {
      expected_revision = 1,
      auto_commit = true,
      ops = { { op = "set_status", id = "p1", status = "done" } },
    })
    helpers.assert_eq(bad_field.ok, false)
    helpers.assert_eq(bad_field.code, "invalid_patch")

    vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
    helpers.assert_eq(thread.record_step_write(th.id, "p1", "app.lua"), "app.lua")

    config.apply(vim.tbl_deep_extend("force", vim.deepcopy(saved_cfg), {
      plans = { auto_commit = false },
    }))
    local res = assert(thread.apply_plan_patch(th.id, {
      expected_revision = 1,
      ops = { { op = "set_status", id = "p1", status = "done" } },
    }, { allow_auto_commit = true }))
    helpers.assert_eq(res.ok, true)
    helpers.assert_eq(res.step_outcomes[1].status, "skipped")
    helpers.assert_eq(res.step_outcomes[1].reason, "auto_commit_disabled")
    helpers.assert_eq(git_head(repo), head_before)
  end)
end)

-- Live tool attribution, post-tool tamper, mode, symlink, and buffer reload/undo guards

suite.test(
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
      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000)

      helpers.assert_eq(#end_events, 1)
      assert(type(end_events[1].tool_call_id) == "string")
      helpers.assert_eq(end_events[1].args, nil)
      helpers.assert_eq(end_events[1].result.path, nil)

      local res = assert(thread.commit_step(th.id, "p1", { message = "feat: rpc attribution" }))
      helpers.assert_eq(res.committed, true, tostring(res.message))
      assert(res.sha ~= baseline.head_sha)
      helpers.assert_eq(res.files, { "app.lua" })
      helpers.assert_eq(git_head(repo), res.sha)
    end)
  end
)

suite.test(
  "step commit observes live tool events to attribute writes and fail closed on unknown tools",
  function()
    with_workspace("step-commit-live-tools", function(ws, repo)
      local th = assert(thread.create({ ws_id = ws.id, title = "LiveToolCommit" }))
      local baseline = assert(thread.begin_step_commit(th.id, "p1"))

      assert(thread.send(th.id, "EDIT:app.lua:written-by-tool"))
      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000)

      local ok_res = assert(thread.commit_step(th.id, "p1", { message = "feat: live tool write" }))
      helpers.assert_eq(ok_res.committed, true)
      assert(ok_res.sha ~= baseline.head_sha)
      helpers.assert_eq(ok_res.files, { "app.lua" })

      local b2 = assert(thread.begin_step_commit(th.id, "p2"))
      assert(thread.send(th.id, "SUBAGENT:unknown-side-effects"))
      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000)

      local fail_res = assert(thread.commit_step(th.id, "p2"))
      helpers.assert_eq(fail_res.committed, false)
      helpers.assert_eq(fail_res.reason, "unknown_write_set")
      helpers.assert_contains(fail_res.message, "subagent")
      helpers.assert_eq(git_head(repo), b2.head_sha)
    end)
  end
)

suite.test(
  "step commit rejects failed write tools without attributing partial disk output",
  function()
    with_workspace("step-commit-failed-tool", function(ws, repo)
      local th = assert(thread.create({ ws_id = ws.id, title = "FailedWriteGuard" }))
      local b1 = assert(thread.begin_step_commit(th.id, "p1"))

      assert(thread.send(th.id, "EDIT_FAIL:app.lua:partial-failed-write"))
      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000)

      local fail_res = assert(thread.commit_step(th.id, "p1"))
      helpers.assert_eq(fail_res.committed, false)
      helpers.assert_eq(fail_res.reason, "unknown_write_set")
      helpers.assert_eq(fail_res.unknown_paths, { "app.lua" })
      helpers.assert_eq(git_head(repo), b1.head_sha)
    end)
  end
)

suite.test("step commit refuses external post-tool edit on attributed file", function()
  with_workspace("step-commit-post-tool-ext", function(ws, repo)
    local th = assert(thread.create({ ws_id = ws.id, title = "AttrExternal" }))
    local b_ext = assert(thread.begin_step_commit(th.id, "p_ext"))
    assert(thread.send(th.id, "EDIT_RPC:app.lua:agent-written"))
    helpers.wait_for(function()
      return th.status == "idle"
    end, 3000)

    vim.fn.writefile({ "return 'external'" }, repo .. "/app.lua")
    local ext_res = assert(thread.commit_step(th.id, "p_ext"))
    helpers.assert_eq(ext_res.committed, false)
    helpers.assert_eq(ext_res.reason, "external_modification_after_tool")
    helpers.assert_contains(ext_res.message, "app.lua")
    helpers.assert_eq(git_head(repo), b_ext.head_sha)
    helpers.assert_eq(git_cached_names(repo), "")
    helpers.assert_eq(vim.fn.readfile(repo .. "/app.lua")[1], "return 'external'")
  end)
end)

suite.test("step commit refuses chmod mode change on attributed file", function()
  with_workspace("step-commit-chmod", function(ws, repo)
    local fm_out = util.run_git(repo, { "config", "--bool", "--get", "core.fileMode" })
    local tracked = not util.is_windows()
      and (type(fm_out) ~= "string" or vim.trim(fm_out) ~= "false")
    if not tracked then
      return
    end
    local th = assert(thread.create({ ws_id = ws.id, title = "AttrChmod" }))

    local b_post = assert(thread.begin_step_commit(th.id, "p_chmod"))
    vim.fn.writefile({ "return 3" }, repo .. "/app.lua")
    record_write_ok(th.id, "p_chmod", "app.lua")
    local _ = assert(vim.uv.fs_chmod(repo .. "/app.lua", tonumber("755", 8)))

    local post_res = assert(thread.commit_step(th.id, "p_chmod"))
    helpers.assert_eq(post_res.committed, false)
    helpers.assert_eq(post_res.reason, "external_modification_after_tool")
    helpers.assert_contains(post_res.message, "app.lua")
    helpers.assert_eq(git_head(repo), b_post.head_sha)
    helpers.assert_eq(git_cached_names(repo), "")
    local st_after = assert(vim.uv.fs_lstat(repo .. "/app.lua"))
    helpers.assert_eq(math.floor(st_after.mode / 64) % 2, 1)

    run_git_ok(repo, { "checkout", "--", "app.lua" })
    local b_pre = assert(thread.begin_step_commit(th.id, "p_chmod_pre"))
    local _ = assert(vim.uv.fs_chmod(repo .. "/app.lua", tonumber("755", 8)))
    vim.fn.writefile({ "return 4" }, repo .. "/app.lua")
    record_write_ok(th.id, "p_chmod_pre", "app.lua")
    local pre_res = assert(thread.commit_step(th.id, "p_chmod_pre"))
    helpers.assert_eq(pre_res.committed, false)
    helpers.assert_eq(git_head(repo), b_pre.head_sha)
  end)
end)

suite.test("step commit refuses symlink replacement on attributed file", function()
  with_workspace("step-commit-symlink", function(ws, repo)
    local th = assert(thread.create({ ws_id = ws.id, title = "AttrSymlink" }))
    local b_link = assert(thread.begin_step_commit(th.id, "p_link"))
    vim.fn.writefile({ "return 5" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p_link", "app.lua"))
    vim.fn.delete(repo .. "/app.lua")
    local link_ok = pcall(vim.uv.fs_symlink, "helper.lua", repo .. "/app.lua")
    if not (link_ok and (vim.uv.fs_lstat(repo .. "/app.lua") or {}).type == "link") then
      return
    end

    local link_res = assert(thread.commit_step(th.id, "p_link"))
    helpers.assert_eq(link_res.committed, false)
    helpers.assert_contains(link_res.message, "app.lua")
    helpers.assert_eq(git_head(repo), b_link.head_sha)
    helpers.assert_eq(git_cached_names(repo), "")
    helpers.assert_eq(assert(vim.uv.fs_lstat(repo .. "/app.lua")).type, "link")
  end)
end)

suite.test(
  "step commit refuses pre-staged index entry on attributed file and preserves user index",
  function()
    with_workspace("step-commit-attr-staged", function(ws, repo)
      local th = assert(thread.create({ ws_id = ws.id, title = "AttrStaged" }))
      local b_staged = assert(thread.begin_step_commit(th.id, "p_staged"))
      vim.fn.writefile({ "return 6" }, repo .. "/app.lua")
      assert(thread.record_step_write(th.id, "p_staged", "app.lua"))
      assert(util.run_git(repo, { "add", "--", "app.lua" }))

      local staged_res = assert(thread.commit_step(th.id, "p_staged"))
      helpers.assert_eq(staged_res.committed, false)
      helpers.assert_eq(staged_res.reason, "external_change")
      helpers.assert_contains(staged_res.message, "app.lua")
      helpers.assert_eq(git_head(repo), b_staged.head_sha)
      helpers.assert_eq(git_cached_names(repo), "app.lua")
    end)
  end
)

suite.test("step commit blocks on modified Neovim buffers and saved unattributed edits", function()
  with_workspace("step-commit-buf", function(ws, repo)
    local th = assert(thread.create({ ws_id = ws.id, title = "BufferEditGuard" }))
    local opened = assert(workspace.open_file_safely(repo .. "/helper.lua"))
    local baseline = assert(thread.begin_step_commit(th.id, "p1"))

    vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua"))

    vim.api.nvim_buf_set_lines(opened.buf, 0, -1, false, { "return 'unsaved user edit'" })
    helpers.assert_eq(vim.bo[opened.buf].modified, true)

    local dirty_res = assert(thread.commit_step(th.id, "p1"))
    helpers.assert_eq(dirty_res.committed, false)
    helpers.assert_eq(dirty_res.reason, "user_edit")
    helpers.assert_eq(git_head(repo), baseline.head_sha)

    vim.api.nvim_buf_set_lines(opened.buf, 0, -1, false, { "return 'saved different edit'" })
    vim.api.nvim_buf_call(opened.buf, function()
      vim.cmd("silent write")
    end)
    helpers.assert_eq(vim.bo[opened.buf].modified, false)

    local saved_res = assert(thread.commit_step(th.id, "p1"))
    helpers.assert_eq(saved_res.committed, false)
    helpers.assert_eq(saved_res.reason, "user_edit")
    helpers.assert_eq(git_head(repo), baseline.head_sha)
    helpers.assert_eq(git_cached_names(repo), "")
  end)
end)

suite.test("unrelated buffer :edit! reload and edit+undo allow step commit", function()
  with_workspace("step-commit-buf-unrelated", function(ws, repo)
    local th = assert(thread.create({ ws_id = ws.id, title = "BufReloadUndo" }))
    local opened = assert(workspace.open_file_safely(repo .. "/helper.lua"))

    local b1 = assert(thread.begin_step_commit(th.id, "p1"))
    local tick1 = vim.api.nvim_buf_get_changedtick(opened.buf)
    vim.api.nvim_buf_call(opened.buf, function()
      vim.cmd("silent edit!")
    end)
    assert(vim.api.nvim_buf_get_changedtick(opened.buf) ~= tick1)
    vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua"))
    local r1 = assert(thread.commit_step(th.id, "p1", { message = "feat: after reload" }))
    helpers.assert_eq(r1.committed, true, tostring(r1.message))
    assert(r1.sha ~= b1.head_sha)

    local b2 = assert(thread.begin_step_commit(th.id, "p2"))
    local tick2 = vim.api.nvim_buf_get_changedtick(opened.buf)
    vim.api.nvim_buf_call(opened.buf, function()
      vim.bo[opened.buf].undolevels = vim.bo[opened.buf].undolevels
      vim.api.nvim_buf_set_lines(opened.buf, 0, -1, false, { "return 'temp edit'" })
      vim.cmd("silent undo")
    end)
    helpers.assert_eq(vim.bo[opened.buf].modified, false)
    assert(vim.api.nvim_buf_get_changedtick(opened.buf) ~= tick2)
    vim.fn.writefile({ "return 3" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p2", "app.lua"))
    local r2 = assert(thread.commit_step(th.id, "p2", { message = "feat: after undo" }))
    helpers.assert_eq(r2.committed, true, tostring(r2.message))
    assert(r2.sha ~= b2.head_sha)
    helpers.assert_eq(git_status_porcelain(repo), "")
  end)
end)

suite.test("attributed buffer reload and edit+undo allow commit while saved edit blocks", function()
  with_workspace("step-commit-buf-attributed", function(ws, repo)
    local th = assert(thread.create({ ws_id = ws.id, title = "AttrBufReloadUndo" }))
    local opened = assert(workspace.open_file_safely(repo .. "/app.lua"))

    local b1 = assert(thread.begin_step_commit(th.id, "p1"))
    vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p1", "app.lua"))
    vim.api.nvim_buf_call(opened.buf, function()
      vim.cmd("silent edit!")
    end)
    local r1 = assert(thread.commit_step(th.id, "p1", { message = "feat: attr reload" }))
    helpers.assert_eq(r1.committed, true, tostring(r1.message))
    assert(r1.sha ~= b1.head_sha)

    local b2 = assert(thread.begin_step_commit(th.id, "p2"))
    vim.fn.writefile({ "return 3" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p2", "app.lua"))
    vim.api.nvim_buf_call(opened.buf, function()
      vim.cmd("silent edit!")
      vim.bo[opened.buf].undolevels = vim.bo[opened.buf].undolevels
      vim.api.nvim_buf_set_lines(opened.buf, 0, -1, false, { "return 'temp'" })
      vim.cmd("silent undo")
    end)
    local r2 = assert(thread.commit_step(th.id, "p2", { message = "feat: attr undo" }))
    helpers.assert_eq(r2.committed, true, tostring(r2.message))
    assert(r2.sha ~= b2.head_sha)

    local b3 = assert(thread.begin_step_commit(th.id, "p3"))
    vim.fn.writefile({ "return 4" }, repo .. "/app.lua")
    assert(thread.record_step_write(th.id, "p3", "app.lua"))
    vim.api.nvim_buf_call(opened.buf, function()
      vim.cmd("silent edit!")
      vim.api.nvim_buf_set_lines(opened.buf, 0, -1, false, { "return 'user saved'" })
      vim.cmd("silent write")
    end)
    local r3 = assert(thread.commit_step(th.id, "p3"))
    helpers.assert_eq(r3.committed, false)
    helpers.assert_eq(r3.reason, "external_modification_after_tool")
    helpers.assert_eq(git_head(repo), b3.head_sha)
  end)
end)

-- Plan lifecycle, PR report persistence, and read-only report guard

suite.test(
  "plan lifecycle captures baseline, auto-commits on done, and persists PR report across reload",
  function()
    with_workspace("step-commit-lifecycle", function(ws, repo)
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
      local head_initial = git_head(repo)
      local p1 = set_plan_ok(th.id, {
        goal = "End-to-end plan lifecycle",
        items = {
          { id = "s1", title = "Implement step one", status = "in_progress" },
          { id = "s2", title = "Implement step two", status = "pending", blocked_by = { "s1" } },
        },
      })

      vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
      record_write_ok(th.id, "s1", "app.lua")
      local done1 = assert(thread.record_plan_step(th.id, "s1", {
        status = "done",
        summary = "Finished step one",
        commit_subject = "feat: step one",
        verification = { command = "make test", result = "passed", ok = true },
      }, { item_status = "done", expected_revision = p1.revision }))
      local sha1 = assert(committed_events[1].sha)
      assert(sha1 ~= head_initial)
      helpers.assert_eq(done1.refs.commits[1], sha1)
      helpers.assert_eq(git_head(repo), sha1)
      helpers.assert_eq(thread.get_plan_pr_report(th.id), nil)

      apply_patch_ok(th.id, {
        expected_revision = assert(thread.get_plan(th.id)).revision,
        ops = { { op = "set_status", id = "s2", status = "in_progress" } },
      })

      vim.fn.writefile({ "return 99" }, repo .. "/helper.lua")
      local _ = assert(thread.record_plan_step(th.id, "s2", {
        status = "done",
        summary = "Finished step two without attribution",
      }, { item_status = "done" }))
      helpers.assert_eq(refused_events[1].reason, "unknown_write_set")
      helpers.assert_eq(git_head(repo), sha1)
      helpers.assert_eq(#report_events, 1)

      local saved_id = th.id
      reload_workspace(ws, repo)
      local restored_report = assert(thread.get_plan_pr_report(saved_id))
      helpers.assert_eq(restored_report.completed, true)
      helpers.assert_eq(restored_report.counts.done, 2)
      helpers.assert_eq(restored_report.commits[1].sha, sha1)
    end)
  end
)

suite.test("build_plan_pr_report aggregates real committed SHAs and verification notes", function()
  with_workspace("step-commit-report", function(ws, repo)
    local th = assert(thread.create({ ws_id = ws.id, title = "ReportThread" }))
    set_plan_ok(th.id, {
      goal = "Deliver step commit pipeline",
      items = {
        { id = "s1", title = "Add baseline capture", status = "in_progress" },
        { id = "s2", title = "Add PR report builder", status = "pending", blocked_by = { "s1" } },
      },
    })

    vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
    record_write_ok(th.id, "s1", "app.lua")
    local s1_done = assert(thread.record_plan_step(th.id, "s1", {
      status = "done",
      commit_subject = "feat: baseline capture",
      verification = { command = "make test", result = "passed", ok = true },
    }, { item_status = "done" }))
    local sha1 = assert(s1_done.refs.commits[1])

    apply_patch_ok(th.id, {
      expected_revision = assert(thread.get_plan(th.id)).revision,
      ops = { { op = "set_status", id = "s2", status = "in_progress" } },
    })
    vim.fn.writefile({ "return 2" }, repo .. "/helper.lua")
    record_write_ok(th.id, "s2", "helper.lua")
    local s2_done = assert(thread.record_plan_step(th.id, "s2", {
      status = "done",
      commit_subject = "feat: pr report builder",
      verification = { command = "make check", result = "0 warnings", ok = true },
    }, { item_status = "done" }))
    local sha2 = assert(s2_done.refs.commits[1])

    local report = assert(thread.build_plan_pr_report(th.id, { require_complete = true }))
    helpers.assert_eq(report.completed, true)
    helpers.assert_eq(#report.commits, 2)
    helpers.assert_eq(report.changed_files, { "app.lua", "helper.lua" })
    helpers.assert_contains(report.summary, sha1:sub(1, 7))
    helpers.assert_contains(report.summary, sha2:sub(1, 7))
    helpers.assert_contains(report.tests, "`make test` (passed): passed")
    helpers.assert_contains(report.tests, "`make check` (passed): 0 warnings")
  end)
end)

suite.test("build_plan_pr_report does not mutate or persist when workspace.is_read_only", function()
  with_workspace("step-commit-report-ro", function(ws, repo, ctx)
    local th = assert(thread.create({ ws_id = ws.id, title = "ReadOnlyReportThread" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Verify read-only report guard",
        items = { { id = "s1", title = "Pending step", status = "pending" } },
      })
    ))
    local raw_before = helpers.read_file(repo .. "/.pide/threads.json")

    ctx.on_cleanup("restore ws.read_only", function()
      ws.read_only = false
    end)
    ws.read_only = true

    local report, err = thread.build_plan_pr_report(th.id)
    assert(report ~= nil)
    helpers.assert_eq(err, nil)
    helpers.assert_eq(th.plan_pr_report, nil)
    helpers.assert_eq(thread.get_plan_pr_report(th.id), nil)
    helpers.assert_eq(helpers.read_file(repo .. "/.pide/threads.json"), raw_before)
  end)
end)

-- Entry-point parity

local CANONICAL_EVENTS = {
  "plan_changed",
  "plan_changed",
  "plan_changed",
  "step_committed",
  "plan_pr_report_ready",
}

local function setup_parity_thread(ws)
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
  local th = assert(thread.create({ ws_id = ws.id, title = "ParityThread" }))
  assert(thread.set_plan(
    th.id,
    thread.new_plan({
      goal = "Parity goal",
      items = { { id = "s1", title = "Step one", status = "pending" } },
    })
  ))
  return th, events
end

local function assert_canonical_transition_outcome(th, repo, events)
  local final_plan = assert(thread.get_plan(th.id))
  local report = assert(thread.get_plan_pr_report(th.id))
  helpers.assert_eq(final_plan.revision, 3)
  helpers.assert_eq(git_show_files(repo), { "app.lua" })
  helpers.assert_eq(report.completed, true)
  helpers.assert_eq(#report.commits, 1)
  helpers.assert_eq(final_plan.items[1].steps[#final_plan.items[1].steps].revision, 1)
  helpers.assert_eq(events, CANONICAL_EVENTS)
end

suite.test("set_plan transition captures baseline, commits step, and emits PR report", function()
  with_workspace("plan-parity-set-plan", function(ws, repo)
    local th, events = setup_parity_thread(ws)

    local cur = assert(thread.get_plan(th.id))
    cur.items[1].status = "in_progress"
    assert(thread.set_plan(th.id, cur, { expected_revision = 1 }))
    helpers.assert_eq(
      assert(thread.get_step_attribution_status(th.id, "s1")).status,
      "active_baseline"
    )

    vim.fn.writefile({ "return 42" }, repo .. "/app.lua")
    helpers.assert_eq(thread.record_step_write(th.id, "s1", "app.lua"), "app.lua")

    local cur2 = assert(thread.get_plan(th.id))
    cur2.items[1].status = "done"
    assert(thread.set_plan(th.id, cur2, { expected_revision = 2 }))
    assert_canonical_transition_outcome(th, repo, events)
  end)
end)

suite.test(
  "apply_plan_patch transition matches canonical baseline, commit, and report outcomes",
  function()
    with_workspace("plan-parity-patch", function(ws, repo)
      local th, events = setup_parity_thread(ws)

      local start_res = assert(thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "set_status", id = "s1", status = "in_progress" } },
      }))
      helpers.assert_eq(start_res.ok, true)
      helpers.assert_eq(
        assert(thread.get_step_attribution_status(th.id, "s1")).status,
        "active_baseline"
      )

      vim.fn.writefile({ "return 42" }, repo .. "/app.lua")
      helpers.assert_eq(thread.record_step_write(th.id, "s1", "app.lua"), "app.lua")

      local done_res = assert(thread.apply_plan_patch(th.id, {
        expected_revision = 2,
        ops = { { op = "set_status", id = "s1", status = "done" } },
      }))
      helpers.assert_eq(done_res.plan_result.ok, true)
      assert_canonical_transition_outcome(th, repo, events)
    end)
  end
)

suite.test(
  "record_plan_step transition matches canonical baseline, commit, and report outcomes",
  function()
    with_workspace("plan-parity-record", function(ws, repo)
      local th, events = setup_parity_thread(ws)

      assert(thread.record_plan_step(th.id, "s1", {
        status = "running",
      }, { item_status = "in_progress", expected_revision = 1 }))
      helpers.assert_eq(
        assert(thread.get_step_attribution_status(th.id, "s1")).status,
        "active_baseline"
      )

      vim.fn.writefile({ "return 42" }, repo .. "/app.lua")
      helpers.assert_eq(thread.record_step_write(th.id, "s1", "app.lua"), "app.lua")

      assert(thread.record_plan_step(th.id, "s1", {
        status = "done",
      }, { item_status = "done", expected_revision = 2 }))
      assert_canonical_transition_outcome(th, repo, events)
    end)
  end
)

suite.test(
  "plan_view status transition matches canonical baseline, commit, and report outcomes",
  function()
    with_workspace("plan-parity-view", function(ws, repo)
      local th, events = setup_parity_thread(ws)

      assert(ui.open_plan_view({ thread_id = th.id }))
      local pv = assert(ui.current_plan_view())
      vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["s1"], 0 })
      vim.api.nvim_feedkeys("x", "x", false)
      select_picker_row(1)
      helpers.assert_eq(
        assert(thread.get_step_attribution_status(th.id, "s1")).status,
        "active_baseline"
      )

      vim.fn.writefile({ "return 42" }, repo .. "/app.lua")
      helpers.assert_eq(thread.record_step_write(th.id, "s1", "app.lua"), "app.lua")

      vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["s1"], 0 })
      vim.api.nvim_feedkeys("x", "x", false)
      select_picker_row(2)
      vim.api.nvim_feedkeys("q", "x", false)
      assert_canonical_transition_outcome(th, repo, events)
    end)
  end
)

suite.test(
  "idempotent repeat transitions across all four entry points emit no extra events or commits",
  function()
    with_workspace("plan-parity-idempotent", function(ws, repo)
      local th, events = setup_parity_thread(ws)
      apply_patch_ok(th.id, {
        expected_revision = 1,
        ops = { { op = "set_status", id = "s1", status = "in_progress" } },
      })
      vim.fn.writefile({ "return 42" }, repo .. "/app.lua")
      record_write_ok(th.id, "s1", "app.lua")
      apply_patch_ok(th.id, {
        expected_revision = 2,
        ops = { { op = "set_status", id = "s1", status = "done" } },
      })

      local ev_before = #events
      local commits_before = git_commit_count(repo)

      local cur = assert(thread.get_plan(th.id))
      local _, _, set_tr = thread.set_plan(th.id, cur, { expected_revision = 3 })
      helpers.assert_eq(set_tr.idempotent, true)

      local patch_dup = assert(thread.apply_plan_patch(th.id, {
        expected_revision = 3,
        ops = { { op = "set_status", id = "s1", status = "done" } },
      }))
      helpers.assert_eq(patch_dup.idempotent, true)

      local _, _, rec_tr = thread.record_plan_step(th.id, "s1", {
        status = "done",
      }, { item_status = "done", expected_revision = 3 })
      helpers.assert_eq(rec_tr.idempotent, true)

      local pv = assert(ui.open_plan_view({ thread_id = th.id }))
      vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["s1"], 0 })
      vim.api.nvim_feedkeys("x", "x", false)
      select_picker_row(2)
      helpers.assert_eq(assert(thread.get_last_plan_transition(th.id)).idempotent, true)
      vim.api.nvim_feedkeys("q", "x", false)

      helpers.assert_eq(#events, ev_before)
      helpers.assert_eq(git_commit_count(repo), commits_before)
      helpers.assert_eq(assert(thread.get_plan(th.id)).revision, 3)
    end)
  end
)

-- Combined step A completion and step B start

local function assert_combined_a_committed_b_baselined(th, repo, tr)
  local sha_a = assert(tr.step_outcomes[1].sha)
  helpers.assert_eq(git_head(repo), sha_a)
  helpers.assert_eq(git_show_files(repo, sha_a), { "app.lua" })

  local b_attr = assert(thread.get_step_attribution_status(th.id, "B"))
  helpers.assert_eq(b_attr.status, "active_baseline")
  helpers.assert_eq(b_attr.head_sha, sha_a)
  return sha_a
end

suite.test(
  "set_plan combined step completion and next start commits A before snapshotting B",
  function()
    with_workspace("plan-combined-set", function(ws, repo)
      local th = assert(thread.create({ ws_id = ws.id, title = "CombinedSet" }))
      set_plan_ok(th.id, {
        goal = "Sequential steps in combined update",
        items = {
          { id = "A", title = "Step A", status = "in_progress" },
          { id = "B", title = "Step B", status = "pending", blocked_by = { "A" } },
        },
      })
      vim.fn.writefile({ "return 'a2'" }, repo .. "/app.lua")
      record_write_ok(th.id, "A", "app.lua")

      local cur = assert(thread.get_plan(th.id))
      cur.items[1].status = "done"
      cur.items[2].status = "in_progress"
      local saved, err, tr = thread.set_plan(th.id, cur, { expected_revision = 1 })
      assert(saved ~= nil)
      helpers.assert_eq(err, nil)
      assert_combined_a_committed_b_baselined(th, repo, tr)
    end)
  end
)

suite.test(
  "apply_plan_patch combined step completion and next start commits A then B cleanly",
  function()
    with_workspace("plan-combined-patch", function(ws, repo)
      local th = assert(thread.create({ ws_id = ws.id, title = "CombinedPatch" }))
      set_plan_ok(th.id, {
        goal = "Sequential steps in combined update",
        items = {
          { id = "A", title = "Step A", status = "in_progress" },
          { id = "B", title = "Step B", status = "pending", blocked_by = { "A" } },
        },
      })
      vim.fn.writefile({ "return 'a2'" }, repo .. "/app.lua")
      record_write_ok(th.id, "A", "app.lua")

      local tr = apply_patch_ok(th.id, {
        expected_revision = 1,
        ops = {
          { op = "set_status", id = "A", status = "done" },
          { op = "set_status", id = "B", status = "in_progress" },
        },
      })
      local sha_a = assert_combined_a_committed_b_baselined(th, repo, tr)

      vim.fn.writefile({ "return 'b2'" }, repo .. "/helper.lua")
      record_write_ok(th.id, "B", "helper.lua")
      local done_b = apply_patch_ok(th.id, {
        expected_revision = 2,
        ops = { { op = "set_status", id = "B", status = "done" } },
      })
      local sha_b = assert(done_b.step_outcomes[1].sha)
      assert(sha_b ~= sha_a)
      helpers.assert_eq(vim.trim(run_git_ok(repo, { "rev-parse", sha_b .. "^1" })), sha_a)
      helpers.assert_eq(git_show_files(repo, sha_b), { "helper.lua" })
    end)
  end
)

-- Reopening approved steps

local function seed_committed_approved_rev1(ws, repo, title)
  local th = assert(thread.create({ ws_id = ws.id, title = title }))
  set_plan_ok(th.id, {
    goal = "Approve then reopen",
    items = { { id = "s1", title = "Core feature", status = "in_progress" } },
  })
  vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
  record_write_ok(th.id, "s1", "app.lua")
  local rev1 = assert(thread.record_plan_step(th.id, "s1", {
    status = "done",
    summary = "Initial approved pass",
    review = { review_run_id = "rev-1", status = "approved" },
  }, { item_status = "done", expected_revision = 1 }))
  return th, assert(rev1.refs.commits[1])
end

local function seed_approved_rev1_state(ws, repo, title)
  local th = assert(thread.create({ ws_id = ws.id, title = title }))
  local sha1 = git_head(repo)
  set_plan_ok(th.id, {
    goal = "Approve then reopen",
    items = {
      {
        id = "s1",
        title = "Core feature",
        status = "done",
        steps = {
          {
            revision = 1,
            status = "done",
            summary = "Initial approved pass",
            review = { review_run_id = "rev-1", status = "approved" },
            refs = { files = { "app.lua" }, commits = { sha1 } },
          },
        },
      },
    },
  })
  return th, sha1
end

local function assert_reopen_state(th, sha1)
  local steps = assert(thread.get_plan_steps(th.id, "s1"))
  helpers.assert_eq(#steps, 2)
  helpers.assert_eq(steps[1].review.status, "approved")
  helpers.assert_eq(steps[1].refs.commits, { sha1 })
  helpers.assert_eq(steps[2].revision, 2)
  helpers.assert_eq(steps[2].review, nil)
  helpers.assert_eq(steps[2].refs, nil)
  helpers.assert_eq(thread.get_plan_pr_report(th.id), nil)
  helpers.assert_eq(assert(thread.get_plan_pr_report_history(th.id))[1].commits[1].sha, sha1)
  helpers.assert_eq(
    assert(thread.get_step_attribution_status(th.id, "s1")).status,
    "active_baseline"
  )
end

suite.test("reopen_plan_step on approved step appends rev 2 and commits separately", function()
  with_workspace("plan-reopen-api", function(ws, repo)
    local th, sha1 = seed_committed_approved_rev1(ws, repo, "ReopenApi")
    local _ = assert(thread.reopen_plan_step(th.id, "s1", {
      status = "running",
      item_status = "in_progress",
      expected_revision = 2,
    }))
    assert_reopen_state(th, sha1)

    vim.fn.writefile({ "return 3" }, repo .. "/app.lua")
    record_write_ok(th.id, "s1", "app.lua")
    local rev2 = assert(thread.record_plan_step(th.id, "s1", {
      status = "done",
      summary = "Reopened pass",
    }, { item_status = "done", expected_revision = 3 }))
    local sha2 = assert(rev2.refs.commits[1])
    assert(sha2 ~= sha1)

    local new_report = assert(thread.get_plan_pr_report(th.id))
    helpers.assert_eq(new_report.step_revisions.s1, 2)
    helpers.assert_eq(new_report.step_deltas[1].commits[1].sha, sha2)
    helpers.assert_eq(new_report.step_deltas[1].historical_commits[1].sha, sha1)
  end)
end)

suite.test(
  "set_plan reopening approved step appends rev 2 and archives historical report",
  function()
    with_workspace("plan-reopen-set-plan", function(ws, repo)
      local th, sha1 = seed_approved_rev1_state(ws, repo, "ReopenSetPlan")
      local cur = assert(thread.get_plan(th.id))
      cur.items[1].status = "in_progress"
      local _ = assert(thread.set_plan(th.id, cur, { expected_revision = 1 }))
      assert_reopen_state(th, sha1)
    end)
  end
)

suite.test(
  "apply_plan_patch reopening approved step appends rev 2 and archives historical report",
  function()
    with_workspace("plan-reopen-patch", function(ws, repo)
      local th, sha1 = seed_approved_rev1_state(ws, repo, "ReopenPatch")
      apply_patch_ok(th.id, {
        expected_revision = 1,
        ops = { { op = "set_status", id = "s1", status = "in_progress" } },
      })
      assert_reopen_state(th, sha1)
    end)
  end
)

suite.test(
  "plan_view reopening approved step appends rev 2 and archives historical report",
  function()
    with_workspace("plan-reopen-view", function(ws, repo)
      local th, sha1 = seed_approved_rev1_state(ws, repo, "ReopenView")
      local pv = assert(ui.open_plan_view({ thread_id = th.id }))
      vim.api.nvim_win_set_cursor(pv.frame.win, { pv.row_by_id["s1"], 0 })
      vim.api.nvim_feedkeys("x", "x", false)
      select_picker_row(1)
      vim.api.nvim_feedkeys("q", "x", false)
      assert_reopen_state(th, sha1)
    end)
  end
)

suite.test(
  "reopening approved step via record_plan_step or set_plan rejects in-place latest revision edit",
  function()
    with_workspace("plan-reopen-reject-inplace", function(ws, repo)
      local th, sha1 = seed_approved_rev1_state(ws, repo, "ReopenRejectInPlace")

      local rec_res, rec_err = thread.record_plan_step(th.id, "s1", {
        summary = "Overwritten summary",
      }, { item_status = "in_progress", expected_revision = 1 })
      helpers.assert_eq(rec_res, nil)
      helpers.assert_contains(tostring(rec_err), "reopen")

      local cur = assert(thread.get_plan(th.id))
      cur.items[1].status = "in_progress"
      cur.items[1].steps[1].summary = "Mutated in place"
      cur.items[1].steps[1].review = nil
      local set_res, set_err, set_tr = thread.set_plan(th.id, cur, { expected_revision = 1 })
      helpers.assert_eq(set_res, nil)
      helpers.assert_contains(tostring(set_err), "finalized")
      helpers.assert_eq(set_tr.code, "invalid_step_history")

      local steps = assert(thread.get_plan_steps(th.id, "s1"))
      helpers.assert_eq(#steps, 1)
      helpers.assert_eq(steps[1].summary, "Initial approved pass")
      helpers.assert_eq(steps[1].review.status, "approved")
      helpers.assert_eq(steps[1].refs.commits, { sha1 })
    end)
  end
)

-- Persist-failure retry idempotency, restart baseline_missing, and historical queue isolation

suite.test(
  "commit succeeding before persistence failure inspects existing commit on retry",
  function()
    with_workspace("plan-commit-persist-retry", function(ws, repo, ctx)
      local th = assert(thread.create({ ws_id = ws.id, title = "PersistRetry" }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Idempotent retry after persist failure",
          items = { { id = "s1", title = "Step 1", status = "in_progress" } },
        })
      ))
      local count_before = git_commit_count(repo)

      vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
      assert(thread.record_step_write(th.id, "s1", "app.lua"))

      local orig_write_json = ws.store.write_json
      ctx.on_cleanup("restore ws.store.write_json", function()
        ws.store.write_json = orig_write_json
      end)
      ws.store.write_json = function()
        return false, "simulated disk full"
      end
      local fail_res, fail_err = thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "set_status", id = "s1", status = "done" } },
      })
      ws.store.write_json = orig_write_json

      helpers.assert_eq(fail_res.ok, false)
      helpers.assert_eq(fail_res.code, "persist_failed")
      helpers.assert_contains(tostring(fail_err), "simulated disk full")
      local sha_after_fail = git_head(repo)
      helpers.assert_eq(git_commit_count(repo), count_before + 1)

      local retry_res = assert(thread.apply_plan_patch(th.id, {
        expected_revision = 1,
        ops = { { op = "set_status", id = "s1", status = "done" } },
      }))
      helpers.assert_eq(retry_res.ok, true)
      helpers.assert_eq(retry_res.step_outcomes[1].reused_existing, true)
      helpers.assert_eq(retry_res.step_outcomes[1].sha, sha_after_fail)
      helpers.assert_eq(git_commit_count(repo), count_before + 1)
      helpers.assert_eq(
        assert(thread.get_plan_steps(th.id, "s1"))[1].refs.commits,
        { sha_after_fail }
      )
    end)
  end
)

suite.test(
  "restart marks in_progress step baseline_missing and commits cleanly on reopened revision",
  function()
    with_workspace("plan-restart-baseline-missing", function(ws, repo)
      local th = assert(thread.create({ ws_id = ws.id, title = "RestartBaseline" }))
      set_plan_ok(th.id, {
        goal = "Verify restart baseline safety",
        items = { { id = "s1", title = "Active step", status = "in_progress" } },
      })
      local saved_id = th.id
      local head_initial = git_head(repo)

      reload_workspace(ws, repo)

      local status = assert(thread.get_step_attribution_status(saved_id, "s1"))
      helpers.assert_eq(status.status, "needs_manual_review")
      helpers.assert_eq(status.reason, "baseline_missing")

      vim.fn.writefile({ "return 99" }, repo .. "/app.lua")
      local done_res = apply_patch_ok(saved_id, {
        expected_revision = 1,
        ops = { { op = "set_status", id = "s1", status = "done" } },
      })
      helpers.assert_eq(done_res.step_outcomes[1].status, "refused")
      helpers.assert_eq(done_res.step_outcomes[1].reason, "baseline_missing")
      helpers.assert_eq(git_head(repo), head_initial)
      helpers.assert_eq(git_cached_names(repo), "")

      run_git_ok(repo, { "checkout", "--", "app.lua" })
      local _ = assert(thread.reopen_plan_step(saved_id, "s1", {
        status = "running",
        item_status = "in_progress",
        expected_revision = 2,
      }))
      helpers.assert_eq(
        assert(thread.get_step_attribution_status(saved_id, "s1")).status,
        "active_baseline"
      )

      vim.fn.writefile({ "return 100" }, repo .. "/app.lua")
      record_write_ok(saved_id, "s1", "app.lua")
      local commit_res = apply_patch_ok(saved_id, {
        expected_revision = 3,
        ops = { { op = "set_status", id = "s1", status = "done" } },
      })
      helpers.assert_eq(commit_res.step_outcomes[1].status, "committed")
      assert(commit_res.step_outcomes[1].sha ~= head_initial)
    end)
  end
)

suite.test(
  "completing restored in_progress step with auto_commit disabled skips without refusal",
  function()
    with_workspace("plan-restart-auto-commit-off", function(ws, repo, ctx)
      local saved_cfg = vim.deepcopy(config.get())
      ctx.on_cleanup("restore config", function()
        config.apply(saved_cfg)
      end)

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
      local ws2 =
        assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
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
      helpers.assert_eq(res.ok, true)
      helpers.assert_eq(res.revision, 2)
      helpers.assert_eq(res.step_outcomes[1].status, "skipped")
      helpers.assert_eq(res.step_outcomes[1].reason, "auto_commit_disabled")
      helpers.assert_eq(#refused_events, 0)
    end)
  end
)

suite.test(
  "plan transition sends zero clear_queue when thread has only historical queue items",
  function()
    with_workspace("plan-hist-queue-zero-clear", function(ws, repo, ctx)
      local pide = require("pide")
      local th = assert(thread.create({ ws_id = ws.id, title = "HistOnlyPlan" }))
      send_ok(th.id, "HOLD:seed-hist")
      send_ok(th.id, "OLD-HIST-STEER", { steer = true })
      send_ok(th.id, "OLD-HIST-FOLLOW")
      pide.reset_all()

      local trace = util.normalize_path(ctx.run_dir .. "/plan-hist-only.jsonl")
      pide.setup({
        agent = { command = { helpers.PYTHON, "-u", helpers.MOCK_PI, "--trace-log", trace } },
      })
      local _ =
        assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
      local th1 = assert(thread.get(th.id))
      helpers.assert_eq(#thread.historical_queue(th1.id), 2)

      send_ok(th1.id, "HOLD:live-turn-1")
      helpers.wait_for(function()
        return th1.status == "running"
      end, 3000)

      local _, _, set_tr = thread.set_plan(
        th1.id,
        thread.new_plan({
          goal = "Commit without touching historical queue",
          items = {
            { id = "s1", title = "Step 1", status = "in_progress" },
            { id = "s2", title = "Step 2", status = "pending" },
          },
        })
      )
      helpers.assert_eq(set_tr.queue_resync.status, "skipped")

      vim.fn.writefile({ "return 2" }, repo .. "/app.lua")
      record_write_ok(th1.id, "s1", "app.lua")
      local patch1 = apply_patch_ok(th1.id, {
        expected_revision = 1,
        ops = {
          { op = "set_status", id = "s1", status = "done" },
          { op = "set_status", id = "s2", status = "in_progress" },
        },
      })
      helpers.assert_eq(patch1.queue_resync.status, "skipped")
      helpers.assert_eq(git_head(repo), patch1.step_outcomes[1].sha)

      local entries = helpers.read_jsonl(trace)
      helpers.assert_eq(count_trace_commands(entries, "clear_queue"), 0)
      helpers.assert_eq(trace_contains_text(entries, "OLD-HIST-STEER"), false)
      helpers.assert_eq(trace_contains_text(entries, "OLD-HIST-FOLLOW"), false)
      stop_ok(th1.id)
    end)
  end
)

suite.test("rejected clear_queue isolates queue_resync failure from plan and git commit", function()
  with_workspace("plan-hist-queue-reject-clear", function(ws, repo, ctx)
    local pide = require("pide")
    local th = assert(thread.create({ ws_id = ws.id, title = "HistRejectPlan" }))
    send_ok(th.id, "HOLD:seed-hist")
    send_ok(th.id, "OLD-HIST-STEER", { steer = true })
    send_ok(th.id, "OLD-HIST-FOLLOW")
    set_plan_ok(th.id, {
      goal = "Isolate clear_queue failure",
      items = { { id = "s1", title = "Step 1", status = "in_progress" } },
    })
    pide.reset_all()

    local trace = util.normalize_path(ctx.run_dir .. "/plan-hist-reject.jsonl")
    local rules_path = util.normalize_path(ctx.run_dir .. "/clear-reject-rules.json")
    vim.fn.writefile({
      vim.json.encode({
        command_faults = { clear_queue = { { action = "reject", error = "queue locked" } } },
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

    local _ = assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
    local th2 = assert(thread.get(th.id))
    local _ = assert(thread.reopen_plan_step(th2.id, "s1", {
      status = "running",
      item_status = "in_progress",
      expected_revision = 1,
    }))
    send_ok(th2.id, "HOLD:live-turn-2")
    helpers.wait_for(function()
      return th2.status == "running"
    end, 3000)
    local live_item = send_ok(th2.id, "LIVE-FOLLOW-FOR-RESYNC")

    vim.fn.writefile({ "return 3" }, repo .. "/app.lua")
    record_write_ok(th2.id, "s1", "app.lua")
    local commit_count_before = git_commit_count(repo)
    local patch = apply_patch_ok(th2.id, {
      expected_revision = 2,
      ops = { { op = "set_status", id = "s1", status = "done" } },
    })

    helpers.assert_eq(patch.plan_result.ok, true)
    helpers.assert_eq(patch.step_outcomes[1].status, "committed")
    helpers.assert_eq(patch.queue_resync.status, "failed")
    helpers.assert_eq(patch.queue_resync.clear_status, "rejected")
    helpers.assert_contains(patch.queue_resync.error, "queue locked")
    helpers.assert_eq(git_head(repo), patch.step_outcomes[1].sha)
    helpers.assert_eq(git_commit_count(repo), commit_count_before + 1)

    local entries = helpers.read_jsonl(trace)
    helpers.assert_eq(count_trace_commands(entries, "clear_queue"), 1)
    helpers.assert_eq(trace_contains_text(entries, "OLD-HIST-STEER"), false)
    helpers.assert_eq(#thread.historical_queue(th2.id), 2)
    helpers.assert_eq(th2.queue.follow_up[1].id, live_item.item.id)
    stop_ok(th2.id)
  end)
end)

suite.run()
