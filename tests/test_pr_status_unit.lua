local pr_gh = require("pide.pr.gh")
local pr_status = require("pide.pr.status")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")
local fx = dofile(tests_dir .. "/pr_fixtures.lua")

local suite = helpers.new_suite("pr.status unit")

local function refresh_badge(ws_id, resp)
  pr_gh.set_async_runner(function(_, _, cb)
    cb(resp)
  end)
  local res = pr_status.refresh_status(ws_id, { force = true })
  helpers.assert_eq(res.started, true)
  return pr_status.format_tabline_badge(ws_id)
end

suite.test(
  "format_tabline_badge renders empty for missing workspace and unknown cold badge",
  function()
    fx.with_unit_env({ ws = false }, function()
      helpers.assert_eq(pr_status.format_tabline_badge(), "")
    end)
    fx.with_unit_env({}, function(env)
      helpers.assert_eq(pr_status.format_tabline_badge(env.ws.id), "PR --")
      local st = assert(pr_status.get_cached_status(env.ws.id))
      helpers.assert_eq(st.status, "unknown")
      helpers.assert_eq(st.watching, false)
    end)
  end
)

suite.test("format_tabline_badge renders no_pr as PR none", function()
  fx.with_unit_env({}, function(env)
    local badge = refresh_badge(env.ws.id, {
      ok = false,
      code = 1,
      stderr = 'no pull requests found for branch "feat/demo"',
    })
    helpers.assert_eq(badge, "PR none")
    local st = assert(pr_status.get_cached_status(env.ws.id))
    helpers.assert_eq(st.status, "no_pr")
    helpers.assert_eq(st.stale, false)
  end)
end)

suite.test("format_tabline_badge renders open PR check states", function()
  local cases = {
    { rollup = {}, expected = "PR #42 · no checks" },
    {
      rollup = { fx.check_run("ci", "IN_PROGRESS", "") },
      expected = "PR #42 · CI pending",
    },
    {
      rollup = { fx.check_run("ci", "COMPLETED", "FAILURE") },
      expected = "PR #42 · CI failed",
    },
    {
      rollup = { fx.check_run("ci", "COMPLETED", "SUCCESS") },
      expected = "PR #42 · CI passed",
    },
  }
  fx.with_unit_env({}, function(env)
    for _, c in ipairs(cases) do
      local badge = refresh_badge(env.ws.id, {
        ok = true,
        code = 0,
        stdout = fx.pr_json({ statusCheckRollup = c.rollup }),
      })
      helpers.assert_eq(badge, c.expected)
    end
  end)
end)

suite.test(
  "format_tabline_badge renders draft, closed, merged, and unknown check states",
  function()
    fx.with_unit_env({}, function(env)
      helpers.assert_eq(
        refresh_badge(env.ws.id, {
          ok = true,
          code = 0,
          stdout = fx.pr_json({
            isDraft = true,
            statusCheckRollup = {
              { __typename = "StatusContext", context = "lint", state = "PENDING" },
            },
          }),
        }),
        "PR #42 Draft · CI pending"
      )
      helpers.assert_eq(
        refresh_badge(env.ws.id, {
          ok = true,
          code = 0,
          stdout = fx.pr_json({ state = "CLOSED", closedAt = "2026-04-01T00:00:00Z" }),
        }),
        "PR #42 Closed"
      )
      helpers.assert_eq(
        refresh_badge(env.ws.id, {
          ok = true,
          code = 0,
          stdout = fx.pr_json({ state = "MERGED", mergedAt = "2026-04-01T00:00:00Z" }),
        }),
        "PR #42 Merged"
      )
      local applied, ok = pr_status.apply_fresh_pr(env.ws.id, {
        number = 42,
        state = "OPEN",
        head_ref = "feat/demo",
        base_repo = "pide-test/demo",
        head_sha = fx.SHA_A,
      })
      helpers.assert_eq(ok, true)
      helpers.assert_eq(applied.checks.state, "unknown")
      helpers.assert_eq(pr_status.format_tabline_badge(env.ws.id), "PR #42 · CI unknown")
    end)
  end
)

suite.test("apply_fresh_pr updates cache, emits event, and rejects identity mismatch", function()
  fx.with_unit_env({}, function(env)
    local events = {}
    pr_status.on_event(function(ev)
      table.insert(events, ev)
    end)

    local snap, ok = pr_status.apply_fresh_pr(env.ws.id, {
      number = 42,
      state = "OPEN",
      is_draft = false,
      head_ref = "feat/demo",
      base_repo = "pide-test/demo",
      head_sha = fx.SHA_A,
      status_check_rollup = { state = "passed", total = 1, passed = 1 },
    })
    helpers.assert_eq(ok, true)
    helpers.assert_eq(snap.pr.number, 42)
    helpers.assert_eq(#events, 1)
    helpers.assert_eq(events[1].type, "pr_status_changed")

    local bad_branch, ok_branch = pr_status.apply_fresh_pr(env.ws.id, {
      number = 42,
      state = "OPEN",
      head_ref = "feat/other",
      base_repo = "pide-test/demo",
    })
    helpers.assert_eq(bad_branch, nil)
    helpers.assert_eq(ok_branch, false)

    local bad_repo, ok_repo = pr_status.apply_fresh_pr(env.ws.id, {
      number = 42,
      state = "OPEN",
      head_ref = "feat/demo",
      base_repo = "other-org/demo",
    })
    helpers.assert_eq(bad_repo, nil)
    helpers.assert_eq(ok_repo, false)
  end)
end)

suite.test("refresh_status parses full PR metadata and rejects detached HEAD", function()
  fx.with_unit_env({ branch = "HEAD" }, function(env)
    local det = pr_status.refresh_status(env.ws.id)
    helpers.assert_eq(det.started, false)
    helpers.assert_eq(det.error, "detached_head")
  end)

  fx.with_unit_env({}, function(env)
    pr_gh.set_async_runner(function(_, _, cb)
      cb({ ok = true, code = 0, stdout = fx.pr_json({ title = "Async PR Status" }) })
    end)
    local res = pr_status.refresh_status(env.ws.id)
    helpers.assert_eq(res.started, true)
    local st = assert(pr_status.get_cached_status(env.ws.id))
    helpers.assert_eq(st.status, "ready")
    helpers.assert_eq(st.pr.number, 42)
    helpers.assert_eq(st.pr.title, "Async PR Status")
    helpers.assert_eq(st.pr.head_repo, "pide-test/demo")
    helpers.assert_eq(st.pr.base_repo, "pide-test/demo")
    helpers.assert_eq(st.pr.additions, 48)
    helpers.assert_eq(st.checks.state, "passed")
    helpers.assert_eq(st.target.pr_number, 42)
  end)
end)

suite.test(
  "refresh_status coalesces concurrent same-target calls and honors max_age_ms and force",
  function()
    fx.with_unit_env({}, function(env)
      local ctrl = fx.make_controllable_async_runner()
      pr_gh.set_async_runner(ctrl.runner)

      local done_a, done_b = nil, nil
      local r1 = pr_status.refresh_status(env.ws.id, {
        on_done = function(st)
          done_a = st
        end,
      })
      local r2 = pr_status.refresh_status(env.ws.id, {
        on_done = function(st)
          done_b = st
        end,
      })
      helpers.assert_eq(r1.coalesced, false)
      helpers.assert_eq(r2.coalesced, true)
      helpers.assert_eq(ctrl.get_calls(), 1)

      ctrl.pending[1].resolve({ ok = true, code = 0, stdout = fx.pr_json() })
      helpers.assert_eq(done_a.pr.number, 42)
      helpers.assert_eq(done_b.pr.number, 42)

      local cached = pr_status.refresh_status(env.ws.id, { max_age_ms = 60000 })
      helpers.assert_eq(cached.cached, true)
      helpers.assert_eq(ctrl.get_calls(), 1)

      local forced = pr_status.refresh_status(env.ws.id, { force = true, max_age_ms = 60000 })
      local forced2 = pr_status.refresh_status(env.ws.id, { force = true })
      helpers.assert_eq(forced.started, true)
      helpers.assert_eq(forced2.started, true)
      helpers.assert_eq(ctrl.get_calls(), 3)
      helpers.assert_eq(ctrl.get_cancelled(), 1)
    end)
  end
)

suite.test("refresh_status falls back to gh pr checks when statusCheckRollup is omitted", function()
  fx.with_unit_env({}, function(env)
    local calls = {}
    pr_gh.set_async_runner(function(args, _, cb)
      table.insert(calls, args[1] .. " " .. args[2])
      if args[2] == "view" then
        cb({ ok = true, code = 0, stdout = fx.pr_json({ statusCheckRollup = "__OMIT__" }) })
      elseif args[2] == "checks" then
        cb({ ok = false, code = 1, stderr = "no checks reported on the branch" })
      end
    end)

    helpers.assert_eq(pr_status.refresh_status(env.ws.id, { force = true }).started, true)
    helpers.assert_eq(calls, { "pr view", "pr checks" })
    helpers.assert_eq(pr_status.format_tabline_badge(env.ws.id), "PR #42 · no checks")
  end)
end)

suite.test(
  "refresh_status retains prior snapshot as stale on auth, missing gh, timeout, and parse errors",
  function()
    fx.with_unit_env({}, function(env)
      helpers.assert_eq(
        refresh_badge(env.ws.id, { ok = true, code = 0, stdout = fx.pr_json() }),
        "PR #42 · CI passed"
      )
      local cases = {
        {
          resp = { ok = false, code = 1, stderr = "You are not logged into any GitHub hosts." },
          kind = "unauthenticated",
        },
        {
          resp = { ok = false, code = 127, not_found = true, error = "gh executable not found" },
          kind = "unavailable",
        },
        {
          resp = { ok = false, code = -1, timed_out = true, error = "gh command timed out" },
          kind = "timeout",
        },
        { resp = { ok = true, code = 0, stdout = "{not-json" }, kind = "parse_error" },
      }
      for _, c in ipairs(cases) do
        local badge = refresh_badge(env.ws.id, c.resp)
        local st = assert(pr_status.get_cached_status(env.ws.id))
        helpers.assert_eq(st.stale, true)
        helpers.assert_eq(st.error_kind, c.kind)
        helpers.assert_eq(badge, "PR #42 · CI passed [stale]")
      end
    end)
  end
)

suite.test(
  "refresh_status drops late responses after branch, remote, commit, or reset changes",
  function()
    fx.with_unit_env({}, function(env)
      local ctrl = fx.make_controllable_async_runner()
      pr_gh.set_async_runner(ctrl.runner)

      pr_status.refresh_status(env.ws.id)
      env.state.branch = "feat/switched"
      ctrl.pending[1].resolve({ ok = true, code = 0, stdout = fx.pr_json() })
      helpers.assert_eq(pr_status.get_cached_status(env.ws.id).status, "unknown")

      env.state.branch = "feat/demo"
      pr_status.refresh_status(env.ws.id)
      env.state.remote_url = "https://github.com/other-org/demo.git"
      ctrl.pending[2].resolve({ ok = true, code = 0, stdout = fx.pr_json() })
      helpers.assert_eq(pr_status.get_cached_status(env.ws.id).status, "unknown")

      env.state.remote_url = "https://github.com/pide-test/demo.git"
      pr_status.refresh_status(env.ws.id)
      env.state.head_sha = fx.SHA_C
      ctrl.pending[3].resolve({ ok = true, code = 0, stdout = fx.pr_json() })
      helpers.assert_eq(pr_status.get_cached_status(env.ws.id).status, "unknown")

      pr_status.refresh_status(env.ws.id)
      pr_status.reset()
      ctrl.pending[4].resolve({
        ok = true,
        code = 0,
        stdout = fx.pr_json({ headRefOid = fx.SHA_C }),
      })
      helpers.assert_eq(pr_status.get_cached_status(env.ws.id).status, "unknown")
    end)
  end
)

suite.test(
  "refresh_status drops late responses after workspace archive or workspace reopen",
  function()
    fx.with_unit_env({}, function(env)
      local ctrl = fx.make_controllable_async_runner()
      pr_gh.set_async_runner(ctrl.runner)
      local changed = 0
      pr_status.on_event(function(ev)
        if ev.type == "pr_status_changed" then
          changed = changed + 1
        end
      end)

      helpers.assert_eq(pr_status.refresh_status(env.ws.id).started, true)
      env.ws.archived = true
      ctrl.pending[1].resolve({ ok = true, code = 0, stdout = fx.pr_json() })
      helpers.assert_eq(pr_status.get_cached_status(env.ws.id).status, "unknown")
      env.ws.archived = false
      helpers.assert_eq(pr_status.get_cached_status(env.ws.id).status, "unknown")

      helpers.assert_eq(pr_status.refresh_status(env.ws.id).started, true)
      env.ws_by_id[env.ws.id] = fx.make_fake_ws({
        id = env.ws.id,
        root = env.ws.root,
        branch = env.ws.branch,
      })
      ctrl.pending[2].resolve({ ok = true, code = 0, stdout = fx.pr_json() })
      helpers.assert_eq(pr_status.get_cached_status(env.ws.id).status, "unknown")
      env.ws_by_id[env.ws.id] = env.ws
      helpers.assert_eq(pr_status.get_cached_status(env.ws.id).status, "unknown")
      helpers.assert_eq(changed, 0)
    end)
  end
)

suite.test(
  "refresh_status fails closed on expected_pr_number and expected_head_sha mismatch",
  function()
    fx.with_unit_env({}, function(env)
      pr_gh.set_async_runner(function(_, _, cb)
        cb({
          ok = true,
          code = 0,
          stdout = fx.pr_json({ number = 99, url = "https://github.com/pide-test/demo/pull/99" }),
        })
      end)
      pr_status.refresh_status(env.ws.id, { pr_number = 42, force = true })
      helpers.assert_eq(pr_status.get_cached_status(env.ws.id).status, "unknown")

      pr_gh.set_async_runner(function(_, _, cb)
        cb({ ok = true, code = 0, stdout = fx.pr_json({ headRefOid = fx.SHA_D }) })
      end)
      pr_status.refresh_status(env.ws.id, { expected_head_sha = fx.SHA_A, force = true })
      helpers.assert_eq(pr_status.get_cached_status(env.ws.id).status, "unknown")

      pr_gh.set_async_runner(function(_, _, cb)
        cb({ ok = true, code = 0, stdout = fx.pr_json() })
      end)
      pr_status.refresh_status(
        env.ws.id,
        { pr_number = 42, expected_head_sha = fx.SHA_A, force = true }
      )
      local st = assert(pr_status.get_cached_status(env.ws.id))
      helpers.assert_eq(st.status, "ready")
      helpers.assert_eq(st.pr.number, 42)
    end)
  end
)

suite.test("changing explicit pr_number bypasses cached snapshot and stale fallback", function()
  fx.with_unit_env({}, function(env)
    local calls = 0
    pr_gh.set_async_runner(function(argv, _, cb)
      calls = calls + 1
      if argv[3] == "42" then
        cb({ ok = true, code = 0, stdout = fx.pr_json({ number = 42 }) })
        return
      end
      cb({ ok = false, code = 1, stderr = "network timeout", error_kind = "timeout" })
    end)

    pr_status.refresh_status(env.ws.id, { pr_number = 42, force = true })
    helpers.assert_eq(pr_status.get_cached_status(env.ws.id).pr.number, 42)

    local r2 = pr_status.refresh_status(env.ws.id, { pr_number = 99, max_age_ms = 60000 })
    helpers.assert_eq(r2.cached, false)
    helpers.assert_eq(calls, 2)
    local st2 = assert(pr_status.get_cached_status(env.ws.id))
    helpers.assert_eq(st2.status, "unknown")
    helpers.assert_eq(st2.pr, nil)
    helpers.assert_eq(st2.stale, true)
  end)
end)

suite.test("watch shows [watch] badge, stops manually, and cancels in-flight request", function()
  fx.with_unit_env({}, function(env)
    local ctrl = fx.make_controllable_async_runner()
    pr_gh.set_async_runner(ctrl.runner)
    local stopped_ev = nil
    pr_status.on_event(function(ev)
      if ev.type == "pr_watch_stopped" then
        stopped_ev = ev
      end
    end)

    local ok, err = pr_status.start_watch(env.ws.id, { interval_ms = 5000 })
    helpers.assert_eq(ok, true)
    helpers.assert_eq(err, nil)
    helpers.assert_eq(pr_status.is_watching(env.ws.id), true)
    helpers.assert_eq(pr_status.format_tabline_badge(env.ws.id), "PR -- [watch]")

    helpers.assert_eq(pr_status.stop_watch(env.ws.id), true)
    helpers.assert_eq(pr_status.is_watching(env.ws.id), false)
    helpers.assert_eq(stopped_ev.reason, "manual")
    helpers.assert_eq(ctrl.get_cancelled(), 1)
  end)
end)

suite.test(
  "watch auto-stops on terminal checks, closed, merged, and 3 consecutive failures",
  function()
    fx.with_unit_env({}, function(env)
      local reasons = {}
      pr_status.on_event(function(ev)
        if ev.type == "pr_watch_stopped" then
          table.insert(reasons, ev.reason)
        end
      end)

      pr_gh.set_async_runner(function(_, _, cb)
        cb({ ok = true, code = 0, stdout = fx.pr_json() })
      end)
      pr_status.start_watch(env.ws.id, { interval_ms = 5000 })

      pr_gh.set_async_runner(function(_, _, cb)
        cb({ ok = true, code = 0, stdout = fx.pr_json({ state = "CLOSED" }) })
      end)
      pr_status.start_watch(env.ws.id, { interval_ms = 5000 })

      pr_gh.set_async_runner(function(_, _, cb)
        cb({ ok = true, code = 0, stdout = fx.pr_json({ state = "MERGED" }) })
      end)
      pr_status.start_watch(env.ws.id, { interval_ms = 5000 })

      local attempts = 0
      pr_gh.set_async_runner(function(_, _, cb)
        attempts = attempts + 1
        vim.schedule(function()
          cb({ ok = false, code = 1, stderr = "temporary network failure" })
        end)
      end)
      pr_status.start_watch(env.ws.id, { interval_ms = 15 })
      assert(vim.wait(2000, function()
        return #reasons >= 4
      end, 10))
      helpers.assert_eq(
        reasons,
        { "checks_terminal", "pr_closed", "pr_merged", "consecutive_failures" }
      )
      helpers.assert_eq(attempts, 3)
      helpers.assert_eq(pr_status.is_watching(env.ws.id), false)
    end)
  end
)

suite.test(
  "watch stops on branch drift and switches cleanly on explicit pr_number change",
  function()
    fx.with_unit_env({}, function(env)
      local ctrl = fx.make_controllable_async_runner()
      pr_gh.set_async_runner(ctrl.runner)
      local stopped = {}
      pr_status.on_event(function(ev)
        if ev.type == "pr_watch_stopped" then
          table.insert(stopped, ev)
        end
      end)

      pr_status.start_watch(env.ws.id, { interval_ms = 5000, immediate = false, pr_number = 42 })
      pr_status.start_watch(env.ws.id, { interval_ms = 5000, immediate = false, pr_number = 42 })
      helpers.assert_eq(#stopped, 0)

      pr_status.start_watch(env.ws.id, { interval_ms = 15, immediate = false, pr_number = 43 })
      helpers.assert_eq(#stopped, 1)
      helpers.assert_eq(stopped[1].reason, "target_switched")
      helpers.assert_eq(stopped[1].target.pr_number, 42)

      env.state.branch = "feat/drifted"
      assert(vim.wait(2000, function()
        return #stopped >= 2
      end, 10))
      helpers.assert_eq(stopped[2].reason, "target_switched")
      helpers.assert_eq(pr_status.is_watching(env.ws.id), false)
    end)
  end
)

suite.run()
