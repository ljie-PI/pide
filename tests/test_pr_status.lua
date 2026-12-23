local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")
local fx = dofile(tests_dir .. "/pr_fixtures.lua")

local suite = helpers.new_suite("pr status")

local function capture_health(opts)
  local health = require("pide.health")
  local reports = {}
  local orig_health = vim.health
  vim.health = {
    start = function(msg)
      table.insert(reports, { kind = "start", msg = msg })
    end,
    ok = function(msg)
      table.insert(reports, { kind = "ok", msg = msg })
    end,
    info = function(msg)
      table.insert(reports, { kind = "info", msg = msg })
    end,
    warn = function(msg)
      table.insert(reports, { kind = "warn", msg = msg })
    end,
    error = function(msg)
      table.insert(reports, { kind = "error", msg = msg })
    end,
  }
  local ok, err = pcall(health.check, opts)
  vim.health = orig_health
  assert(ok, "health.check failed: " .. tostring(err))
  return reports
end

local function has_health(reports, kind, needle)
  for _, item in ipairs(reports) do
    if item.kind == kind and item.msg:find(needle, 1, true) then
      return true
    end
  end
  return false
end

local function with_managed_pr_worktree(prefix, branch, fn)
  helpers.with_workspace({
    prefix = prefix,
    external_temp = true,
    skip_git_cache_refresh = true,
  }, function(ctx)
    local workspace = require("pide.workspace")
    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    local wt_base = ctx.track_path(helpers.make_external_temp_dir(prefix .. "-wt"))
    local managed = assert(workspace.create_managed({
      source_root = ctx.repo,
      branch = branch,
      name = "Managed " .. branch,
      base_ref = "main",
      worktree_base = wt_base,
      silent = true,
      skip_git_cache_refresh = true,
    }))
    vim.fn.writefile({ "feature line 1" }, managed.root .. "/feature.lua")
    helpers.git(managed.root, "add", "feature.lua")
    helpers.git(managed.root, "commit", "-m", "feat: commit 1")
    vim.fn.writefile({ "feature line 1", "feature line 2" }, managed.root .. "/feature.lua")
    helpers.git(managed.root, "add", "feature.lua")
    helpers.git(managed.root, "commit", "-m", "feat: commit 2")
    ctx.managed = managed
    ctx.head_sha = helpers.git(managed.root, "rev-parse", "HEAD")
    fn(ctx)
  end)
end

suite.test("pr config validates watch_interval_ms and registers watch commands", function()
  local pide = require("pide")
  local ok, err = pcall(function()
    pide.setup()
    helpers.assert_eq(pide.config.pr.watch_interval_ms, 30000)

    local cmds = vim.api.nvim_get_commands({})
    assert(cmds.PidePrWatch ~= nil, ":PidePrWatch must be registered")
    assert(cmds.PidePrWatchStop ~= nil, ":PidePrWatchStop must be registered")

    pide.setup({ pr = { watch_interval_ms = 5000 } })
    helpers.assert_eq(pide.config.pr.watch_interval_ms, 5000)

    for _, bad in ipairs({ 4999, 0, -100, 5000.5, "30000", false }) do
      helpers.assert_eq(pcall(pide.setup, { pr = { watch_interval_ms = bad } }), false)
    end
  end)
  helpers.finalize(ok, err, {
    {
      label = "reset pide",
      fn = pide.reset_all,
    },
  })
end)

suite.test("health checks gh availability non-blockingly and warns when unauthenticated", function()
  local r_missing = capture_health({
    gh_exepath = function()
      return ""
    end,
  })
  helpers.assert_eq(has_health(r_missing, "warn", "GitHub CLI (gh) not found"), true)
  helpers.assert_eq(has_health(r_missing, "error", "gh"), false)

  local r_ok = capture_health({
    gh_exepath = function(name)
      return name == "gh" and "/usr/bin/gh" or ""
    end,
  })
  helpers.assert_eq(has_health(r_ok, "ok", "GitHub CLI (gh):"), true)

  helpers.with_workspace(
    { prefix = "pr-health-unauth", skip_git_cache_refresh = true },
    function(ctx)
      local pr = require("pide.pr")
      helpers.git(ctx.repo, "checkout", "-b", "feat/health-auth")
      pr.set_async_gh_runner(function(_, _, cb)
        cb({ ok = false, code = 1, stderr = "You are not logged into any GitHub hosts." })
      end)
      helpers.assert_eq(pr.refresh_status(ctx.ws.id).started, true)
      local r_unauth = capture_health({
        gh_exepath = function(name)
          return name == "gh" and "/usr/bin/gh" or ""
        end,
      })
      helpers.assert_eq(has_health(r_unauth, "warn", "unauthenticated"), true)
    end
  )
end)

suite.test("tabline redraws render cold and warm PR badges with zero remote calls", function()
  helpers.with_workspace(
    { prefix = "pr-status-tabline", skip_git_cache_refresh = true },
    function(ctx)
      local pr = require("pide.pr")
      local ui = require("pide.ui")
      helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
      local head_sha =
        fx.commit_feature_file(ctx.repo, "feat/pr-status", "f.lua", { "return 1" }, "feat: tabline")

      local ctrl = fx.make_controllable_async_runner()
      pr.set_async_gh_runner(ctrl.runner)

      for _ = 1, 10 do
        helpers.assert_contains(ui._render_tabline(), "PR --")
      end
      helpers.assert_eq(ctrl.get_calls(), 0)

      helpers.assert_eq(pr.refresh_status(ctx.ws.id).started, true)
      ctrl.pending[1].resolve({
        ok = true,
        code = 0,
        stdout = fx.pr_json({ headRefName = "feat/pr-status", headRefOid = head_sha }),
      })

      for _ = 1, 10 do
        helpers.assert_contains(ui._render_tabline(), "PR #42 · CI passed")
      end
      helpers.assert_eq(ctrl.get_calls(), 1)
    end
  )
end)

suite.test(
  "VimLeavePre stops watch, terminates in-flight subprocess, and never auto-resumes",
  function()
    local run_dir = helpers.make_temp_dir("pr-watch-exit")
    local ok, err = pcall(function()
      local repo = helpers.make_git_repo(run_dir, "repo")
      helpers.git(repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
      fx.commit_feature_file(repo, "feat/watch-exit", "x.lua", { "return 1" }, "feat: exit")

      local pid_file = run_dir .. "/child_pid.txt"
      local stop_file = run_dir .. "/stop_reason.txt"

      local child1 = helpers.start_child_nvim(string.format(
        [[
local pide = require("pide")
local pr = require("pide.pr")
local process = require("pide.process")
local workspace = require("pide.workspace")
pide.setup()
local ws = assert(workspace.open_default(%q, { silent = true, skip_git_cache_refresh = true }))
pr.on_event(function(ev)
  if ev.type == "pr_watch_stopped" then vim.fn.writefile({ tostring(ev.reason) }, %q) end
end)
pr.set_async_gh_runner(function()
  local plan = assert(process.resolve_command({ %q, "-c", "import time; time.sleep(60)" }))
  local handle = assert(process.spawn(plan, { stdin = false, text = true }))
  vim.fn.writefile({ tostring(handle.pid) }, %q)
  return function() process.stop(handle, { grace_ms = 0, term_ms = 100, wait_ms = 500 }) end
end)
assert(pr.start_watch(ws.id, { interval_ms = 50 }))
]],
        repo,
        stop_file,
        helpers.PYTHON,
        pid_file
      ))
      helpers.wait_child_nvim(child1, 15000)

      helpers.assert_eq(vim.fn.filereadable(stop_file), 1)
      helpers.assert_eq(vim.fn.readfile(stop_file)[1], "exit")
      local pid = tonumber(vim.fn.readfile(pid_file)[1])
      assert(pid ~= nil)
      helpers.assert_eq(require("pide.process").probe_pid(pid), false)

      local child2 = helpers.start_child_nvim(string.format(
        [[
local pide = require("pide")
local pr = require("pide.pr")
local workspace = require("pide.workspace")
pide.setup()
local ws = assert(workspace.open_default(%q, { silent = true, skip_git_cache_refresh = true }))
assert(pr.is_watching(ws.id) == false)
]],
        repo
      ))
      helpers.wait_child_nvim(child2, 15000)
    end)
    helpers.finalize(ok, err, {
      {
        label = "remove temp dir",
        fn = function()
          helpers.rm_rf(run_dir)
        end,
      },
    })
  end
)

suite.test("default async gh process runner stops real child on timeout and VimLeavePre", function()
  local run_dir = helpers.make_temp_dir("pr-real-gh-async")
  local ok, err = pcall(function()
    local repo = helpers.make_git_repo(run_dir, "repo")
    helpers.git(repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    fx.commit_feature_file(repo, "feat/real-async", "r.lua", { "return 1" }, "feat: real async")

    local bin_dir = run_dir .. "/bin"
    assert(vim.fn.mkdir(bin_dir, "p") == 1)
    local pid_file = run_dir .. "/gh_pids.txt"
    local py_script = bin_dir .. "/fake_gh.py"
    vim.fn.writefile({
      "import os, time",
      string.format("with open(%q, 'a') as f:", pid_file),
      "    f.write(str(os.getpid()) + '\\n')",
      "time.sleep(60)",
    }, py_script)

    local path_sep
    if require("pide.util").is_windows() then
      path_sep = ";"
      vim.fn.writefile({
        "@echo off",
        string.format('"%s" "%s" %%*', helpers.PYTHON, py_script),
      }, bin_dir .. "/gh.cmd")
    else
      path_sep = ":"
      local gh_sh = bin_dir .. "/gh"
      vim.fn.writefile({
        "#!/bin/sh",
        string.format('exec "%s" "%s" "$@"', helpers.PYTHON, py_script),
      }, gh_sh)
      assert(vim.uv.fs_chmod(gh_sh, tonumber("755", 8)))
    end

    local child = helpers.start_child_nvim(string.format(
      [[
vim.env.PATH = %q .. %q .. (vim.env.PATH or "")
local pide = require("pide")
local pr = require("pide.pr")
local workspace = require("pide.workspace")
pide.setup()
local ws = assert(workspace.open_default(%q, { silent = true, skip_git_cache_refresh = true }))
local timed_out_st = nil
local ref = pr.refresh_status(ws.id, {
  timeout_ms = 150,
  on_done = function(st) timed_out_st = st end,
})
assert(ref.started)
assert(vim.wait(3000, function() return timed_out_st ~= nil end, 20))
assert(timed_out_st.stale == true)
assert(timed_out_st.error_kind == "timeout")
assert(pr.start_watch(ws.id, { interval_ms = 5000, timeout_ms = 30000 }))
assert(vim.wait(2000, function()
  return vim.fn.filereadable(%q) == 1 and #vim.fn.readfile(%q) >= 2
end, 20))
]],
      bin_dir,
      path_sep,
      repo,
      pid_file,
      pid_file
    ))
    helpers.wait_child_nvim(child, 15000)

    local process = require("pide.process")
    local lines = vim.fn.readfile(pid_file)
    assert(#lines >= 2)
    for _, line in ipairs(lines) do
      local pid = tonumber(vim.trim(line))
      assert(pid ~= nil)
      helpers.assert_eq(process.probe_pid(pid), false)
    end
  end)
  helpers.finalize(ok, err, {
    {
      label = "remove temp dir",
      fn = function()
        helpers.rm_rf(run_dir)
      end,
    },
  })
end)

suite.test(
  "settled: normal, squash, and rebase merge auto-settle when HEAD matches headRefOid",
  function()
    for _, mode in ipairs({ "normal", "squash", "rebase" }) do
      with_managed_pr_worktree("pr-settle-" .. mode, "feat/" .. mode, function(ctx)
        local pr = require("pide.pr")
        local workspace = require("pide.workspace")
        local managed = ctx.managed

        if mode == "normal" then
          helpers.git(ctx.repo, "merge", "--no-ff", "-m", "merge normal", "feat/" .. mode)
        elseif mode == "squash" then
          helpers.git(ctx.repo, "merge", "--squash", "feat/" .. mode)
          helpers.git(ctx.repo, "commit", "-m", "squash merge")
        else
          local base_sha = helpers.git(ctx.repo, "rev-parse", "main")
          vim.fn.writefile({ "main advanced" }, ctx.repo .. "/main_only.txt")
          helpers.git(ctx.repo, "add", "main_only.txt")
          helpers.git(ctx.repo, "commit", "-m", "main: advance base")
          helpers.git(ctx.repo, "cherry-pick", base_sha .. "..feat/" .. mode)
        end

        local settled_events = 0
        workspace.on_event(function(ev)
          if ev.type == "workspace_settled" and ev.ws_id == managed.id then
            settled_events = settled_events + 1
          end
        end)

        pr.set_async_gh_runner(function(_, _, cb)
          cb({
            ok = true,
            code = 0,
            stdout = fx.pr_json({
              number = 77,
              state = "MERGED",
              headRefName = "feat/" .. mode,
              headRefOid = ctx.head_sha,
              mergedAt = "2026-04-01T10:00:00Z",
            }),
          })
        end)

        pr.refresh_status(managed.id, { force = true })
        helpers.assert_eq(managed.settled, true)
        helpers.assert_eq(managed.settled_reason, "pr_merged")
        helpers.assert_eq(settled_events, 1)
      end)
    end
  end
)

suite.test(
  "settled: local commit after merge, missing headRefOid, and reused branch block settle",
  function()
    with_managed_pr_worktree("pr-settle-mismatch", "feat/head-check", function(ctx)
      local pr = require("pide.pr")
      local managed = ctx.managed
      local merged_sha = ctx.head_sha

      pr.set_async_gh_runner(function(_, _, cb)
        cb({
          ok = true,
          code = 0,
          stdout = fx.pr_json({
            number = 81,
            state = "MERGED",
            headRefName = "feat/head-check",
            headRefOid = "__OMIT__",
            mergedAt = "2026-04-01T11:00:00Z",
          }),
        })
      end)
      pr.refresh_status(managed.id, { force = true })
      helpers.assert_eq(managed.settled, false)

      vim.fn.writefile({ "extra local commit" }, managed.root .. "/extra.lua")
      helpers.git(managed.root, "add", "extra.lua")
      helpers.git(managed.root, "commit", "-m", "feat: local follow-up")

      pr.set_async_gh_runner(function(_, _, cb)
        cb({
          ok = true,
          code = 0,
          stdout = fx.pr_json({
            number = 81,
            state = "MERGED",
            headRefName = "feat/head-check",
            headRefOid = merged_sha,
            mergedAt = "2026-04-01T11:00:00Z",
          }),
        })
      end)
      pr.refresh_status(managed.id, { force = true })
      helpers.assert_eq(managed.settled, false)

      helpers.git(managed.root, "checkout", "-b", "feat/reused-other")
      pr.refresh_status(managed.id, { force = true })
      helpers.assert_eq(managed.settled, false)
    end)
  end
)

suite.test(
  "settled: closed PR auto-settles and preserves worktree, tabpage, and history",
  function()
    with_managed_pr_worktree("pr-settle-closed", "feat/closed-pr", function(ctx)
      local comments = require("pide.comments")
      local pr = require("pide.pr")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")
      local managed = ctx.managed

      assert(workspace.switch(managed.id))
      local th = assert(thread.create({ ws_id = managed.id, title = "Closed PR Thread" }))
      local c = assert(comments.create_comment({
        ws_id = managed.id,
        file = "feature.lua",
        start_line = 1,
        end_line = 1,
        text = "comment survives settle",
      }))
      local tab_before = managed.tabpage

      pr.set_async_gh_runner(function(_, _, cb)
        cb({
          ok = true,
          code = 0,
          stdout = fx.pr_json({
            number = 82,
            state = "CLOSED",
            headRefName = "feat/closed-pr",
            headRefOid = ctx.head_sha,
            closedAt = "2026-04-01T12:30:00Z",
          }),
        })
      end)

      pr.refresh_status(managed.id, { force = true })
      helpers.assert_eq(managed.settled, true)
      helpers.assert_eq(managed.settled_reason, "pr_closed")
      helpers.assert_eq(managed.archived, false)
      helpers.assert_eq(managed.tabpage, tab_before)
      helpers.assert_eq(vim.fn.isdirectory(managed.root), 1)
      assert(thread.get(th.id) ~= nil)
      assert(comments.get(c.id) ~= nil)
    end)
  end
)

suite.test(
  "settled: busy-to-idle and dirty-to-clean re-evaluate cached PR state without watch",
  function()
    with_managed_pr_worktree("pr-settle-busy", "feat/busy-idle", function(ctx)
      local background = require("pide.background")
      local pr = require("pide.pr")
      local workspace = require("pide.workspace")
      workspace.set_git_status_runner(nil)
      local managed = ctx.managed

      local dirty_file = managed.root .. "/scratch.tmp"
      vim.fn.writefile({ "uncommitted" }, dirty_file)
      local bg = assert(background.start({
        ws_id = managed.id,
        command = { helpers.PYTHON, "-c", "import time; time.sleep(0.25)" },
        reason = "busy-to-idle test",
      }))

      local gh_calls = 0
      pr.set_async_gh_runner(function(_, _, cb)
        gh_calls = gh_calls + 1
        cb({
          ok = true,
          code = 0,
          stdout = fx.pr_json({
            number = 83,
            state = "MERGED",
            headRefName = "feat/busy-idle",
            headRefOid = ctx.head_sha,
            mergedAt = "2026-04-01T13:00:00Z",
          }),
        })
      end)

      pr.refresh_status(managed.id, { force = true })
      helpers.assert_eq(managed.settled, false)

      helpers.wait_for(function()
        local cur = background.get(bg.task_id)
        return cur and cur.status ~= "running"
      end, 5000)
      helpers.assert_eq(managed.settled, false)

      vim.fn.delete(dirty_file)
      assert(workspace.refresh_status_async(managed.id, { force = true }))
      helpers.wait_for(function()
        return managed.settled == true
      end, 5000)
      helpers.assert_eq(managed.settled_reason, "pr_merged")
      helpers.assert_eq(gh_calls, 1)
      helpers.assert_eq(pr.is_watching(managed.id), false)
    end)
  end
)

suite.test("settled: post-reactivation, restart, and reopen-reclose settle guards hold", function()
  with_managed_pr_worktree("pr-settle-react", "feat/react-guard", function(ctx)
    local pide = require("pide")
    local pr = require("pide.pr")
    local workspace = require("pide.workspace")
    local managed = ctx.managed
    local managed_root = managed.root

    local closed_t1 = fx.pr_json({
      number = 84,
      state = "CLOSED",
      headRefName = "feat/react-guard",
      headRefOid = ctx.head_sha,
      closedAt = "2026-04-01T14:00:00Z",
    })
    local closed_t2 = fx.pr_json({
      number = 84,
      state = "CLOSED",
      headRefName = "feat/react-guard",
      headRefOid = ctx.head_sha,
      closedAt = "2026-04-02T09:00:00Z",
    })

    local ctrl = fx.make_controllable_async_runner()
    pr.set_async_gh_runner(ctrl.runner)
    pr.refresh_status(managed.id, { force = true })
    ctrl.pending[1].resolve({ ok = true, code = 0, stdout = closed_t1 })
    helpers.assert_eq(managed.settled, true)

    pr.refresh_status(managed.id, { force = true })
    assert(workspace.reactivate(managed.id))
    ctrl.pending[2].resolve({ ok = true, code = 0, stdout = closed_t1 })
    helpers.assert_eq(managed.settled, false)

    pr.refresh_status(managed.id, { force = true })
    ctrl.pending[3].resolve({ ok = true, code = 0, stdout = closed_t1 })
    helpers.assert_eq(managed.settled, false)

    pide.reset_all()
    pide.setup()
    local reopened =
      assert(workspace.open_managed(managed_root, { silent = true, skip_git_cache_refresh = true }))
    local ctrl2 = fx.make_controllable_async_runner()
    pr.set_async_gh_runner(ctrl2.runner)

    pr.refresh_status(reopened.id, { force = true })
    ctrl2.pending[1].resolve({ ok = true, code = 0, stdout = closed_t1 })
    helpers.assert_eq(reopened.settled, false)

    pr.refresh_status(reopened.id, { force = true })
    ctrl2.pending[2].resolve({ ok = true, code = 0, stdout = closed_t2 })
    helpers.assert_eq(reopened.settled, true)
    helpers.assert_eq(reopened.settled_reason, "pr_closed")
  end)
end)

suite.test(
  "settled: repeated setup stays idempotent and delivery withdraw triggers settle",
  function()
    with_managed_pr_worktree("pr-settle-idem-deliv", "feat/delivery-outcome", function(ctx)
      local pide = require("pide")
      local pr = require("pide.pr")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")
      local managed = ctx.managed

      pide.setup()
      pide.setup()

      local settled_events = 0
      workspace.on_event(function(ev)
        if ev.type == "workspace_settled" and ev.ws_id == managed.id then
          settled_events = settled_events + 1
        end
      end)

      local th = assert(thread.create({ ws_id = managed.id, title = "Idle Queued Delivery" }))
      th.queue.follow_up = { { id = "q1", lane = "follow_up", text = "pending delivery" } }

      local gh_calls = 0
      pr.set_async_gh_runner(function(_, _, cb)
        gh_calls = gh_calls + 1
        cb({
          ok = true,
          code = 0,
          stdout = fx.pr_json({
            number = 86,
            state = "MERGED",
            headRefName = "feat/delivery-outcome",
            headRefOid = ctx.head_sha,
            mergedAt = "2026-04-01T16:00:00Z",
          }),
        })
      end)

      pr.refresh_status(managed.id, { force = true })
      helpers.assert_eq(managed.settled, false)

      assert(thread.withdraw_queue_item(th.id, "follow_up", "q1"))
      helpers.assert_eq(managed.settled, true)
      helpers.assert_eq(managed.settled_reason, "pr_merged")
      helpers.assert_eq(settled_events, 1)
      helpers.assert_eq(gh_calls, 1)
    end)
  end
)

suite.run()
