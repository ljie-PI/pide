local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

local function commit_feature_file(repo, branch, filename, content, message)
  helpers.git(repo, "checkout", "-b", branch)
  vim.fn.writefile(content, repo .. "/" .. filename)
  helpers.git(repo, "add", filename)
  helpers.git(repo, "commit", "-m", message)
end

local function make_pr_view_payload(overrides)
  local base = {
    number = 42,
    url = "https://github.com/pide-test/demo/pull/42",
    title = "Async PR Status",
    body = "PR body details",
    state = "OPEN",
    isDraft = false,
    reviewDecision = "APPROVED",
    mergeStateStatus = "CLEAN",
    headRefName = "feat/pr-status",
    headRefOid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    headRepository = { name = "demo" },
    headRepositoryOwner = { login = "pide-test" },
    baseRefName = "main",
    baseRefOid = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
    mergedAt = vim.NIL,
    closedAt = vim.NIL,
    additions = 120,
    deletions = 15,
    changedFiles = 4,
    statusCheckRollup = {
      {
        __typename = "CheckRun",
        name = "test",
        workflowName = "CI",
        status = "COMPLETED",
        conclusion = "SUCCESS",
        detailsUrl = "https://github.com/pide-test/demo/actions/runs/1",
      },
    },
  }
  for k, v in pairs(overrides or {}) do
    if v == "__OMIT__" then
      base[k] = nil
    else
      base[k] = v
    end
  end
  return vim.json.encode(base)
end

local function make_controllable_async_runner()
  local pending = {}
  local calls = 0
  local cancelled = 0
  local runner = function(args, opts, on_done)
    calls = calls + 1
    local req = {
      id = calls,
      args = vim.list_slice(args),
      opts = opts,
      cancelled = false,
      resolve = function(res)
        on_done(res)
      end,
    }
    table.insert(pending, req)
    return function()
      if not req.cancelled then
        req.cancelled = true
        cancelled = cancelled + 1
      end
    end
  end
  return {
    runner = runner,
    pending = pending,
    get_calls = function()
      return calls
    end,
    get_cancelled = function()
      return cancelled
    end,
  }
end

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

local function with_pr_branch(prefix, branch, fn)
  helpers.with_workspace({ prefix = prefix }, function(ctx)
    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    commit_feature_file(ctx.repo, branch, "f.lua", { "return 1" }, "feat: " .. branch)
    ctx.head_sha = helpers.git(ctx.repo, "rev-parse", "HEAD")
    fn(ctx)
  end)
end

local function refresh_badge_with_response(ctx, resp)
  local pr = require("pide.pr")
  pr.set_async_gh_runner(function(_, _, cb)
    cb(resp)
  end)
  assert(pr.refresh_status(ctx.ws.id, { force = true }).started == true)
  return pr.format_tabline_badge(ctx.ws.id)
end

test("pr config validates watch_interval_ms", function()
  local pide = require("pide")
  pide.setup()
  assert(pide.config.pr and pide.config.pr.watch_interval_ms == 30000)

  pide.setup({ pr = { watch_interval_ms = 5000 } })
  assert(pide.config.pr.watch_interval_ms == 5000)

  for _, bad in ipairs({ 4999, 0, -100, 5000.5, "30000", false }) do
    local ok = pcall(pide.setup, { pr = { watch_interval_ms = bad } })
    assert(not ok, "must reject invalid pr.watch_interval_ms: " .. tostring(bad))
  end
  pide.reset_all()
end)

test("L4 entry points register PidePrWatch and PidePrWatchStop commands", function()
  local pide = require("pide")
  pide.setup()
  local cmds = vim.api.nvim_get_commands({})
  assert(cmds.PidePrWatch ~= nil, ":PidePrWatch must be registered")
  assert(cmds.PidePrWatchStop ~= nil, ":PidePrWatchStop must be registered")
  pide.reset_all()
end)

test("health warns non-blockingly when gh is missing", function()
  helpers.with_workspace({ prefix = "pr-health-missing" }, function()
    local reports = capture_health({
      gh_exepath = function()
        return ""
      end,
    })
    local saw_warn = false
    for _, item in ipairs(reports) do
      assert(
        not (item.kind == "error" and item.msg:find("gh", 1, true)),
        "missing gh must never report error"
      )
      if item.kind == "warn" and item.msg:find("GitHub CLI (gh) not found", 1, true) then
        saw_warn = true
      end
    end
    assert(saw_warn, "expected warning when gh is missing")
  end)
end)

test("health reports ok when gh is available", function()
  helpers.with_workspace({ prefix = "pr-health-ok" }, function()
    local reports = capture_health({
      gh_exepath = function(name)
        return name == "gh" and "/usr/bin/gh" or ""
      end,
    })
    local saw_ok = false
    for _, item in ipairs(reports) do
      if item.kind == "ok" and item.msg:find("GitHub CLI (gh):", 1, true) then
        saw_ok = true
      end
    end
    assert(saw_ok, "expected ok when gh is available")
  end)
end)

test("health warns when cached PR status is unauthenticated", function()
  helpers.with_workspace({ prefix = "pr-health-unauth" }, function(ctx)
    local pr = require("pide.pr")
    helpers.git(ctx.repo, "checkout", "-b", "feat/health-auth")
    pr.set_async_gh_runner(function(_, _, cb)
      cb({ ok = false, code = 1, stderr = "You are not logged into any GitHub hosts." })
    end)
    assert(pr.refresh_status(ctx.ws.id).started == true)

    local reports = capture_health({
      gh_exepath = function(name)
        return name == "gh" and "/usr/bin/gh" or ""
      end,
    })
    local saw_unauth_warn = false
    for _, item in ipairs(reports) do
      if item.kind == "warn" and item.msg:find("unauthenticated", 1, true) then
        saw_unauth_warn = true
      end
    end
    assert(saw_unauth_warn, "expected warning when cached PR status is unauthenticated")
  end)
end)

test(
  "tabline redraws 10x with 0 remote calls and normal refresh makes 1 call with full metadata",
  function()
    with_pr_branch("pr-status-basic", "feat/pr-status", function(ctx)
      local pr = require("pide.pr")
      local ui = require("pide.ui")

      local ctrl = make_controllable_async_runner()
      pr.set_async_gh_runner(ctrl.runner)

      for _ = 1, 10 do
        local line = ui._render_tabline()
        assert(line:find("PR --", 1, true), "cold tabline must render unknown PR badge: " .. line)
      end
      assert(ctrl.get_calls() == 0, "10x cold redraws must trigger 0 remote calls")
      assert(pr.is_watching(ctx.ws.id) == false, "watch must not start automatically")

      local events = {}
      local unsub = pr.on_event(function(ev)
        table.insert(events, ev)
      end)

      local start_res = pr.refresh_status(ctx.ws.id)
      assert(start_res.started == true and start_res.coalesced == false)
      assert(ctrl.get_calls() == 1, "normal refresh must issue 1 remote call")
      assert(assert(pr.get_cached_status(ctx.ws.id)).status == "unknown")

      ctrl.pending[1].resolve({
        ok = true,
        code = 0,
        stdout = make_pr_view_payload({ headRefOid = ctx.head_sha }),
        stderr = "",
      })

      local st = assert(pr.get_cached_status(ctx.ws.id))
      assert(st.status == "ready" and st.stale == false and st.sampled_at ~= nil)
      assert(st.pr.number == 42 and st.pr.title == "Async PR Status")
      assert(st.pr.body == "PR body details" and st.pr.state == "OPEN" and st.pr.is_draft == false)
      assert(st.pr.review_decision == "APPROVED" and st.pr.merge_state_status == "CLEAN")
      assert(st.pr.head_repo == "pide-test/demo" and st.pr.base_repo == "pide-test/demo")
      assert(st.pr.head_ref == "feat/pr-status" and st.pr.base_ref == "main")
      assert(st.pr.head_sha == ctx.head_sha)
      assert(st.pr.additions == 120 and st.pr.deletions == 15 and st.pr.changed_files == 4)
      assert(st.checks and st.checks.state == "passed" and st.checks.passed == 1)
      assert(st.target and st.target.pr_number == 42 and st.target.repo == "pide-test/demo")

      assert(#events == 1 and events[1].type == "pr_status_changed")
      assert(events[1].ws_id == ctx.ws.id and events[1].target.pr_number == 42)
      unsub()

      for _ = 1, 10 do
        local line = ui._render_tabline()
        assert(
          line:find("PR #42 · CI passed", 1, true),
          "warm tabline must render cached PR badge: " .. line
        )
      end
      assert(ctrl.get_calls() == 1, "10x warm redraws must trigger 0 additional remote calls")
    end)
  end
)

test("concurrent same-target refreshes coalesce and force=true bypasses cache", function()
  with_pr_branch("pr-coalesce", "feat/coalesce", function(ctx)
    local pr = require("pide.pr")
    local ctrl = make_controllable_async_runner()
    pr.set_async_gh_runner(ctrl.runner)

    local done_a, done_b = nil, nil
    local r1 = pr.refresh_status(ctx.ws.id, {
      on_done = function(st)
        done_a = st
      end,
    })
    local r2 = pr.refresh_status(ctx.ws.id, {
      on_done = function(st)
        done_b = st
      end,
    })
    assert(r1.started == true and r1.coalesced == false)
    assert(r2.started == true and r2.coalesced == true)
    assert(ctrl.get_calls() == 1, "concurrent same-target calls must coalesce into 1 gh call")

    ctrl.pending[1].resolve({
      ok = true,
      code = 0,
      stdout = make_pr_view_payload({
        headRefName = "feat/coalesce",
        headRefOid = ctx.head_sha,
      }),
      stderr = "",
    })
    assert(done_a and done_a.pr.number == 42)
    assert(done_b and done_b.pr.number == 42)

    local cached_res = pr.refresh_status(ctx.ws.id, { max_age_ms = 60000 })
    assert(cached_res.started == false and cached_res.cached == true)
    assert(ctrl.get_calls() == 1, "non-forced refresh within max_age_ms must reuse cache")

    local forced_res = pr.refresh_status(ctx.ws.id, { force = true, max_age_ms = 60000 })
    assert(forced_res.started == true and forced_res.coalesced == false)
    assert(ctrl.get_calls() == 2, "force=true must bypass cache")

    local forced_again = pr.refresh_status(ctx.ws.id, { force = true })
    assert(forced_again.started == true and forced_again.coalesced == false)
    assert(ctrl.get_calls() == 3 and ctrl.get_cancelled() == 1)
  end)
end)

test("badge formats no_pr status as PR none", function()
  with_pr_branch("pr-badge-none", "feat/badge-none", function(ctx)
    local pr = require("pide.pr")
    assert(pr.format_tabline_badge(ctx.ws.id) == "PR --")
    local badge = refresh_badge_with_response(ctx, {
      ok = false,
      code = 1,
      stderr = 'no pull requests found for branch "feat/badge-none"',
    })
    assert(badge == "PR none")
  end)
end)

test("badge formats open PR with no checks", function()
  with_pr_branch("pr-badge-nochecks", "feat/badge-nochecks", function(ctx)
    local badge = refresh_badge_with_response(ctx, {
      ok = true,
      code = 0,
      stdout = make_pr_view_payload({
        headRefName = "feat/badge-nochecks",
        headRefOid = ctx.head_sha,
        statusCheckRollup = {},
      }),
    })
    assert(badge == "PR #42 · no checks")
  end)
end)

test("badge formats open PR with pending checks", function()
  with_pr_branch("pr-badge-pending", "feat/badge-pending", function(ctx)
    local badge = refresh_badge_with_response(ctx, {
      ok = true,
      code = 0,
      stdout = make_pr_view_payload({
        headRefName = "feat/badge-pending",
        headRefOid = ctx.head_sha,
        statusCheckRollup = {
          { __typename = "CheckRun", name = "ci", status = "IN_PROGRESS", conclusion = "" },
        },
      }),
    })
    assert(badge == "PR #42 · CI pending")
  end)
end)

test("badge formats open PR with failed checks", function()
  with_pr_branch("pr-badge-failed", "feat/badge-failed", function(ctx)
    local badge = refresh_badge_with_response(ctx, {
      ok = true,
      code = 0,
      stdout = make_pr_view_payload({
        headRefName = "feat/badge-failed",
        headRefOid = ctx.head_sha,
        statusCheckRollup = {
          { __typename = "CheckRun", name = "ci", status = "COMPLETED", conclusion = "FAILURE" },
        },
      }),
    })
    assert(badge == "PR #42 · CI failed")
  end)
end)

test("badge formats open PR with passed checks", function()
  with_pr_branch("pr-badge-passed", "feat/badge-passed", function(ctx)
    local badge = refresh_badge_with_response(ctx, {
      ok = true,
      code = 0,
      stdout = make_pr_view_payload({
        headRefName = "feat/badge-passed",
        headRefOid = ctx.head_sha,
      }),
    })
    assert(badge == "PR #42 · CI passed")
  end)
end)

test("badge formats draft PR with checks", function()
  with_pr_branch("pr-badge-draft", "feat/badge-draft", function(ctx)
    local badge = refresh_badge_with_response(ctx, {
      ok = true,
      code = 0,
      stdout = make_pr_view_payload({
        headRefName = "feat/badge-draft",
        headRefOid = ctx.head_sha,
        isDraft = true,
        statusCheckRollup = {
          { __typename = "StatusContext", context = "lint", state = "PENDING" },
        },
      }),
    })
    assert(badge == "PR #42 Draft · CI pending")
  end)
end)

test("badge formats closed PR", function()
  with_pr_branch("pr-badge-closed", "feat/badge-closed", function(ctx)
    local badge = refresh_badge_with_response(ctx, {
      ok = true,
      code = 0,
      stdout = make_pr_view_payload({
        headRefName = "feat/badge-closed",
        headRefOid = ctx.head_sha,
        state = "CLOSED",
        closedAt = "2026-01-02T00:00:00Z",
      }),
    })
    assert(badge == "PR #42 Closed")
  end)
end)

test("badge formats merged PR", function()
  with_pr_branch("pr-badge-merged", "feat/badge-merged", function(ctx)
    local badge = refresh_badge_with_response(ctx, {
      ok = true,
      code = 0,
      stdout = make_pr_view_payload({
        headRefName = "feat/badge-merged",
        headRefOid = ctx.head_sha,
        state = "MERGED",
        mergedAt = "2026-01-03T00:00:00Z",
      }),
    })
    assert(badge == "PR #42 Merged")
  end)
end)

test("missing statusCheckRollup falls back to gh pr checks", function()
  with_pr_branch("pr-checks-fallback", "feat/checks-fallback", function(ctx)
    local pr = require("pide.pr")
    local calls = {}
    pr.set_async_gh_runner(function(args, _, cb)
      table.insert(calls, args[1] .. " " .. args[2])
      if args[2] == "view" then
        cb({
          ok = true,
          code = 0,
          stdout = make_pr_view_payload({
            headRefName = "feat/checks-fallback",
            headRefOid = ctx.head_sha,
            statusCheckRollup = "__OMIT__",
          }),
        })
      elseif args[2] == "checks" then
        cb({
          ok = false,
          code = 1,
          stderr = "no checks reported on the 'feat/checks-fallback' branch",
        })
      end
    end)
    assert(pr.refresh_status(ctx.ws.id, { force = true }).started == true)
    assert(#calls == 2 and calls[1] == "pr view" and calls[2] == "pr checks")
    assert(pr.format_tabline_badge(ctx.ws.id) == "PR #42 · no checks")
  end)
end)

test(
  "auth failure, unavailable gh, timeout, and parse errors retain prior snapshot as stale",
  function()
    with_pr_branch("pr-errors-stale", "feat/errors", function(ctx)
      local pr = require("pide.pr")
      assert(refresh_badge_with_response(ctx, {
        ok = true,
        code = 0,
        stdout = make_pr_view_payload({
          headRefName = "feat/errors",
          headRefOid = ctx.head_sha,
        }),
      }) == "PR #42 · CI passed")

      local error_cases = {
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
        {
          resp = { ok = true, code = 0, stdout = "{not-json" },
          kind = "parse_error",
        },
      }

      for _, c in ipairs(error_cases) do
        pr.set_async_gh_runner(function(_, _, cb)
          cb(c.resp)
        end)
        assert(pr.refresh_status(ctx.ws.id, { force = true }).started == true)
        local st = assert(pr.get_cached_status(ctx.ws.id))
        assert(st.stale == true, "expected stale=true for " .. c.kind)
        assert(
          st.error_kind == c.kind,
          "expected error_kind=" .. c.kind .. ", got " .. tostring(st.error_kind)
        )
        assert(st.pr and st.pr.number == 42, "must retain prior PR values on error")
        assert(pr.format_tabline_badge(ctx.ws.id) == "PR #42 · CI passed [stale]")
      end
    end)
  end
)

test("late response after branch switch is dropped", function()
  with_pr_branch("pr-stale-branch", "feat/branch-a", function(ctx)
    local pr = require("pide.pr")
    local ctrl = make_controllable_async_runner()
    pr.set_async_gh_runner(ctrl.runner)

    assert(pr.refresh_status(ctx.ws.id).started == true)
    helpers.git(ctx.repo, "checkout", "-b", "feat/branch-b")

    ctrl.pending[1].resolve({
      ok = true,
      code = 0,
      stdout = make_pr_view_payload({
        headRefName = "feat/branch-a",
        headRefOid = ctx.head_sha,
      }),
    })
    assert(assert(pr.get_cached_status(ctx.ws.id)).status == "unknown")
  end)
end)

test("late response after remote URL change is dropped", function()
  helpers.with_workspace({ prefix = "pr-stale-remote" }, function(ctx)
    local pr = require("pide.pr")
    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/org-a/demo.git")
    commit_feature_file(ctx.repo, "feat/remote", "r.lua", { "return 1" }, "feat: remote")
    local head_sha = helpers.git(ctx.repo, "rev-parse", "HEAD")

    local ctrl = make_controllable_async_runner()
    pr.set_async_gh_runner(ctrl.runner)

    assert(pr.refresh_status(ctx.ws.id).started == true)
    helpers.git(ctx.repo, "remote", "set-url", "origin", "https://github.com/org-b/demo.git")

    ctrl.pending[1].resolve({
      ok = true,
      code = 0,
      stdout = make_pr_view_payload({
        url = "https://github.com/org-a/demo/pull/42",
        headRefName = "feat/remote",
        headRefOid = head_sha,
      }),
    })
    assert(assert(pr.get_cached_status(ctx.ws.id)).status == "unknown")
  end)
end)

test("late response from superseded PR on new commit is dropped", function()
  with_pr_branch("pr-stale-commit", "feat/superseded", function(ctx)
    local pr = require("pide.pr")
    local ctrl = make_controllable_async_runner()
    pr.set_async_gh_runner(ctrl.runner)

    assert(pr.refresh_status(ctx.ws.id).started == true)
    local slow_old_pr = ctrl.pending[1]

    vim.fn.writefile({ "return 2" }, ctx.repo .. "/f.lua")
    helpers.git(ctx.repo, "add", "f.lua")
    helpers.git(ctx.repo, "commit", "-m", "feat: new commit for reopened PR")
    local sha2 = helpers.git(ctx.repo, "rev-parse", "HEAD")

    assert(pr.refresh_status(ctx.ws.id, { force = true }).started == true)
    ctrl.pending[2].resolve({
      ok = true,
      code = 0,
      stdout = make_pr_view_payload({
        number = 43,
        url = "https://github.com/pide-test/demo/pull/43",
        headRefName = "feat/superseded",
        headRefOid = sha2,
      }),
    })
    assert(assert(pr.get_cached_status(ctx.ws.id)).pr.number == 43)

    slow_old_pr.resolve({
      ok = true,
      code = 0,
      stdout = make_pr_view_payload({
        number = 42,
        url = "https://github.com/pide-test/demo/pull/42",
        state = "CLOSED",
        headRefName = "feat/superseded",
        headRefOid = ctx.head_sha,
      }),
    })
    local after_late = assert(pr.get_cached_status(ctx.ws.id))
    assert(after_late.pr.number == 43 and after_late.pr.state == "OPEN")
  end)
end)

test("late response after reset_all is dropped", function()
  with_pr_branch("pr-stale-reset", "feat/reset-drop", function(ctx)
    local pide = require("pide")
    local pr = require("pide.pr")
    local ctrl = make_controllable_async_runner()
    pr.set_async_gh_runner(ctrl.runner)

    assert(pr.refresh_status(ctx.ws.id).started == true)
    local pre_reset_req = ctrl.pending[1]
    pide.reset_all()

    pre_reset_req.resolve({
      ok = true,
      code = 0,
      stdout = make_pr_view_payload({
        number = 99,
        url = "https://github.com/pide-test/demo/pull/99",
        headRefName = "feat/reset-drop",
        headRefOid = ctx.head_sha,
      }),
    })
    assert(pr.get_cached_status(ctx.ws.id) == nil)
  end)
end)

test("late response after workspace archive and reopen is dropped", function()
  with_pr_branch("pr-stale-reopen", "feat/reopen", function(ctx)
    local pr = require("pide.pr")
    local workspace = require("pide.workspace")
    local ctrl = make_controllable_async_runner()
    pr.set_async_gh_runner(ctrl.runner)

    assert(pr.refresh_status(ctx.ws.id).started == true)
    local pre_archive_req = ctrl.pending[1]

    assert(workspace.archive(ctx.ws.id, { force = true }))
    local restored = assert(workspace.restore_archived(ctx.ws.id))
    assert(restored.id == ctx.ws.id)

    pre_archive_req.resolve({
      ok = true,
      code = 0,
      stdout = make_pr_view_payload({
        headRefName = "feat/reopen",
        headRefOid = ctx.head_sha,
      }),
    })
    assert(assert(pr.get_cached_status(restored.id)).status == "unknown")

    -- Reopening a fresh workspace object with the same ws_id also drops prior in-flight responses.
    assert(pr.refresh_status(restored.id).started == true)
    local pre_reopen_req = ctrl.pending[2]
    workspace.reset()
    local reopened = assert(workspace.open_default(ctx.repo, { silent = true }))
    assert(reopened.id == ctx.ws.id and reopened ~= restored)

    pre_reopen_req.resolve({
      ok = true,
      code = 0,
      stdout = make_pr_view_payload({
        headRefName = "feat/reopen",
        headRefOid = ctx.head_sha,
      }),
    })
    assert(assert(pr.get_cached_status(reopened.id)).status == "unknown")
  end)
end)

test("refresh_status fails closed when expected_pr_number is missing or mismatched", function()
  with_pr_branch("pr-expect-num", "feat/expect-num", function(ctx)
    local pr = require("pide.pr")

    pr.set_async_gh_runner(function(_, _, cb)
      cb({
        ok = true,
        code = 0,
        stdout = make_pr_view_payload({
          number = vim.NIL,
          url = vim.NIL,
          headRefName = "feat/expect-num",
          headRefOid = ctx.head_sha,
        }),
      })
    end)
    assert(pr.refresh_status(ctx.ws.id, { pr_number = 42, force = true }).started == true)
    assert(assert(pr.get_cached_status(ctx.ws.id)).status == "unknown")

    pr.set_async_gh_runner(function(_, _, cb)
      cb({
        ok = true,
        code = 0,
        stdout = make_pr_view_payload({
          number = 99,
          url = "https://github.com/pide-test/demo/pull/99",
          headRefName = "feat/expect-num",
          headRefOid = ctx.head_sha,
        }),
      })
    end)
    assert(pr.refresh_status(ctx.ws.id, { pr_number = 42, force = true }).started == true)
    assert(assert(pr.get_cached_status(ctx.ws.id)).status == "unknown")

    pr.set_async_gh_runner(function(_, _, cb)
      cb({
        ok = true,
        code = 0,
        stdout = make_pr_view_payload({
          number = 42,
          url = "https://github.com/pide-test/demo/pull/42",
          headRefName = "feat/expect-num",
          headRefOid = ctx.head_sha,
        }),
      })
    end)
    assert(pr.refresh_status(ctx.ws.id, { pr_number = 42, force = true }).started == true)
    local st = assert(pr.get_cached_status(ctx.ws.id))
    assert(st.status == "ready" and st.pr.number == 42)
  end)
end)

test("refresh_status fails closed when expected_head_sha is missing or mismatched", function()
  with_pr_branch("pr-expect-sha", "feat/expect-sha", function(ctx)
    local pr = require("pide.pr")

    pr.set_async_gh_runner(function(_, _, cb)
      cb({
        ok = true,
        code = 0,
        stdout = make_pr_view_payload({
          headRefName = "feat/expect-sha",
          headRefOid = vim.NIL,
        }),
      })
    end)
    assert(
      pr.refresh_status(ctx.ws.id, { expected_head_sha = ctx.head_sha, force = true }).started
        == true
    )
    assert(assert(pr.get_cached_status(ctx.ws.id)).status == "unknown")

    pr.set_async_gh_runner(function(_, _, cb)
      cb({
        ok = true,
        code = 0,
        stdout = make_pr_view_payload({
          headRefName = "feat/expect-sha",
          headRefOid = "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef",
        }),
      })
    end)
    assert(
      pr.refresh_status(ctx.ws.id, { expected_head_sha = ctx.head_sha, force = true }).started
        == true
    )
    assert(assert(pr.get_cached_status(ctx.ws.id)).status == "unknown")

    pr.set_async_gh_runner(function(_, _, cb)
      cb({
        ok = true,
        code = 0,
        stdout = make_pr_view_payload({
          headRefName = "feat/expect-sha",
          headRefOid = ctx.head_sha,
        }),
      })
    end)
    assert(
      pr.refresh_status(ctx.ws.id, { expected_head_sha = ctx.head_sha, force = true }).started
        == true
    )
    local st = assert(pr.get_cached_status(ctx.ws.id))
    assert(st.status == "ready" and st.pr.head_sha == ctx.head_sha)
  end)
end)

test("explicit watch auto-stops when checks reach terminal state", function()
  with_pr_branch("pr-watch-terminal", "feat/watch-term", function(ctx)
    local pr = require("pide.pr")
    local call_n = 0
    pr.set_async_gh_runner(function(_, _, cb)
      call_n = call_n + 1
      local rollup
      if call_n == 1 then
        rollup = {
          { __typename = "CheckRun", name = "ci", status = "IN_PROGRESS", conclusion = "" },
        }
      else
        rollup = {
          { __typename = "CheckRun", name = "ci", status = "COMPLETED", conclusion = "SUCCESS" },
        }
      end
      vim.schedule(function()
        cb({
          ok = true,
          code = 0,
          stdout = make_pr_view_payload({
            headRefName = "feat/watch-term",
            headRefOid = ctx.head_sha,
            statusCheckRollup = rollup,
          }),
        })
      end)
    end)

    local stopped_ev = nil
    pr.on_event(function(ev)
      if ev.type == "pr_watch_stopped" then
        stopped_ev = ev
      end
    end)

    local ok, err = pr.start_watch(ctx.ws.id, { interval_ms = 20 })
    assert(ok and not err)
    assert(pr.is_watching(ctx.ws.id) == true)

    helpers.wait_for(function()
      return stopped_ev ~= nil
    end, 2000)
    assert(stopped_ev.reason == "checks_terminal")
    assert(stopped_ev.ws_id == ctx.ws.id and stopped_ev.target.pr_number == 42)
    assert(pr.is_watching(ctx.ws.id) == false)
    assert(pr.format_tabline_badge(ctx.ws.id) == "PR #42 · CI passed")
  end)
end)

test("explicit watch auto-stops when PR becomes closed", function()
  with_pr_branch("pr-watch-closed", "feat/watch-closed", function(ctx)
    local pr = require("pide.pr")
    local stopped_ev = nil
    pr.on_event(function(ev)
      if ev.type == "pr_watch_stopped" then
        stopped_ev = ev
      end
    end)
    pr.set_async_gh_runner(function(_, _, cb)
      vim.schedule(function()
        cb({
          ok = true,
          code = 0,
          stdout = make_pr_view_payload({
            headRefName = "feat/watch-closed",
            headRefOid = ctx.head_sha,
            state = "CLOSED",
          }),
        })
      end)
    end)
    assert(pr.start_watch(ctx.ws.id, { interval_ms = 20 }))
    helpers.wait_for(function()
      return stopped_ev ~= nil
    end, 2000)
    assert(stopped_ev.reason == "pr_closed")
    assert(pr.is_watching(ctx.ws.id) == false)
  end)
end)

test("explicit watch auto-stops when PR becomes merged", function()
  with_pr_branch("pr-watch-merged", "feat/watch-merged", function(ctx)
    local pr = require("pide.pr")
    local stopped_ev = nil
    pr.on_event(function(ev)
      if ev.type == "pr_watch_stopped" then
        stopped_ev = ev
      end
    end)
    pr.set_async_gh_runner(function(_, _, cb)
      vim.schedule(function()
        cb({
          ok = true,
          code = 0,
          stdout = make_pr_view_payload({
            headRefName = "feat/watch-merged",
            headRefOid = ctx.head_sha,
            state = "MERGED",
          }),
        })
      end)
    end)
    assert(pr.start_watch(ctx.ws.id, { interval_ms = 20 }))
    helpers.wait_for(function()
      return stopped_ev ~= nil
    end, 2000)
    assert(stopped_ev.reason == "pr_merged")
    assert(pr.is_watching(ctx.ws.id) == false)
  end)
end)

test("explicit watch auto-stops after 3 consecutive failures", function()
  with_pr_branch("pr-watch-failures", "feat/watch-fail", function(ctx)
    local pr = require("pide.pr")
    local attempts = 0
    pr.set_async_gh_runner(function(_, _, cb)
      attempts = attempts + 1
      vim.schedule(function()
        cb({ ok = false, code = 1, stderr = "temporary network failure" })
      end)
    end)

    local stopped_ev = nil
    pr.on_event(function(ev)
      if ev.type == "pr_watch_stopped" then
        stopped_ev = ev
      end
    end)

    assert(pr.start_watch(ctx.ws.id, { interval_ms = 20 }))
    helpers.wait_for(function()
      return stopped_ev ~= nil
    end, 2000)
    assert(stopped_ev.reason == "consecutive_failures")
    assert(attempts == 3, "expected 3 consecutive failed attempts, got " .. tostring(attempts))
    assert(pr.is_watching(ctx.ws.id) == false)
    assert(assert(pr.get_cached_status(ctx.ws.id)).stale == true)
  end)
end)

test("manual stop_watch stops watch and cancels in-flight request", function()
  with_pr_branch("pr-watch-manual", "feat/watch-manual", function(ctx)
    local pr = require("pide.pr")
    local ctrl = make_controllable_async_runner()
    pr.set_async_gh_runner(ctrl.runner)

    local stopped_ev = nil
    pr.on_event(function(ev)
      if ev.type == "pr_watch_stopped" then
        stopped_ev = ev
      end
    end)

    assert(pr.start_watch(ctx.ws.id, { interval_ms = 20 }))
    assert(pr.is_watching(ctx.ws.id) == true)
    assert(pr.stop_watch(ctx.ws.id) == true)
    assert(pr.is_watching(ctx.ws.id) == false)
    assert(stopped_ev and stopped_ev.reason == "manual")
    assert(ctrl.get_cancelled() == 1, "manual stop must cancel in-flight handle")
  end)
end)

test("explicit watch stops on target switch on next tick", function()
  with_pr_branch("pr-watch-switch", "feat/watch-a", function(ctx)
    local pr = require("pide.pr")
    local ctrl = make_controllable_async_runner()
    pr.set_async_gh_runner(ctrl.runner)

    local stopped_ev = nil
    pr.on_event(function(ev)
      if ev.type == "pr_watch_stopped" then
        stopped_ev = ev
      end
    end)

    assert(pr.start_watch(ctx.ws.id, { interval_ms = 20, immediate = false }))
    assert(pr.is_watching(ctx.ws.id) == true)
    helpers.git(ctx.repo, "checkout", "-b", "feat/watch-b")
    helpers.wait_for(function()
      return stopped_ev ~= nil
    end, 2000)
    assert(stopped_ev.reason == "target_switched")
    assert(pr.is_watching(ctx.ws.id) == false)
  end)
end)

test("reset_all stops active watch and cancels in-flight request", function()
  with_pr_branch("pr-watch-reset", "feat/watch-reset", function(ctx)
    local pide = require("pide")
    local pr = require("pide.pr")
    local ctrl = make_controllable_async_runner()
    pr.set_async_gh_runner(ctrl.runner)

    local stopped_ev = nil
    pr.on_event(function(ev)
      if ev.type == "pr_watch_stopped" then
        stopped_ev = ev
      end
    end)

    assert(pr.start_watch(ctx.ws.id, { interval_ms = 20 }))
    assert(pr.is_watching(ctx.ws.id) == true)
    pide.reset_all()
    assert(pr.is_watching(ctx.ws.id) == false)
    assert(stopped_ev and stopped_ev.reason == "reset")
    assert(ctrl.get_cancelled() == 1, "reset must cancel in-flight handle")
  end)
end)

test("start_watch preserves explicit pr_number across ticks", function()
  with_pr_branch("pr-watch-explicit-num", "feat/watch-num", function(ctx)
    local pr = require("pide.pr")
    local refs = {}
    pr.set_async_gh_runner(function(args, _, cb)
      table.insert(refs, args[3])
      local rollup
      if #refs == 1 then
        rollup = {
          { __typename = "CheckRun", name = "ci", status = "IN_PROGRESS", conclusion = "" },
        }
      else
        rollup = {
          { __typename = "CheckRun", name = "ci", status = "COMPLETED", conclusion = "SUCCESS" },
        }
      end
      vim.schedule(function()
        cb({
          ok = true,
          code = 0,
          stdout = make_pr_view_payload({
            number = 77,
            url = "https://github.com/pide-test/demo/pull/77",
            headRefName = "feat/watch-num",
            headRefOid = ctx.head_sha,
            statusCheckRollup = rollup,
          }),
        })
      end)
    end)

    local stopped_ev = nil
    pr.on_event(function(ev)
      if ev.type == "pr_watch_stopped" then
        stopped_ev = ev
      end
    end)

    assert(pr.start_watch(ctx.ws.id, { interval_ms = 20, pr_number = 77 }))
    helpers.wait_for(function()
      return stopped_ev ~= nil
    end, 2000)

    assert(stopped_ev.reason == "checks_terminal")
    assert(#refs == 2 and refs[1] == "77" and refs[2] == "77")
    assert(assert(pr.get_cached_status(ctx.ws.id)).pr.number == 77)
  end)
end)

test(
  "start_watch reuses active watch for same pr_number and switches on different pr_number",
  function()
    with_pr_branch("pr-watch-num-switch", "feat/watch-num-switch", function(ctx)
      local pr = require("pide.pr")
      local ctrl = make_controllable_async_runner()
      pr.set_async_gh_runner(ctrl.runner)

      local stopped = {}
      pr.on_event(function(ev)
        if ev.type == "pr_watch_stopped" then
          table.insert(stopped, ev)
        end
      end)

      assert(pr.start_watch(ctx.ws.id, { interval_ms = 5000, immediate = false, pr_number = 42 }))
      assert(pr.start_watch(ctx.ws.id, { interval_ms = 5000, immediate = false, pr_number = 42 }))
      assert(#stopped == 0, "same pr_number must reuse active watch without stopping")

      assert(pr.start_watch(ctx.ws.id, { interval_ms = 5000, immediate = true, pr_number = 43 }))
      assert(#stopped == 1 and stopped[1].reason == "target_switched")
      assert(stopped[1].target and stopped[1].target.pr_number == 42)
      assert(ctrl.get_calls() == 1 and ctrl.pending[1].args[3] == "43")

      ctrl.pending[1].resolve({
        ok = true,
        code = 0,
        stdout = make_pr_view_payload({
          number = 43,
          url = "https://github.com/pide-test/demo/pull/43",
          headRefName = "feat/watch-num-switch",
          headRefOid = ctx.head_sha,
          statusCheckRollup = {
            { __typename = "CheckRun", name = "ci", status = "IN_PROGRESS", conclusion = "" },
          },
        }),
      })
      assert(assert(pr.get_cached_status(ctx.ws.id)).pr.number == 43)
      assert(pr.is_watching(ctx.ws.id) == true)
    end)
  end
)

test("VimLeavePre stops watch, terminates in-flight subprocess, and never auto-resumes", function()
  local run_dir = helpers.make_temp_dir("pr-watch-exit")
  local ok, err = pcall(function()
    local repo = helpers.make_git_repo(run_dir, "repo")
    helpers.git(repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    commit_feature_file(repo, "feat/watch-exit", "x.lua", { "return 1" }, "feat: exit")

    local pid_file = run_dir .. "/child_pid.txt"
    local stop_file = run_dir .. "/stop_reason.txt"

    local child1 = helpers.start_child_nvim(string.format(
      [[
local pide = require("pide")
local pr = require("pide.pr")
local process = require("pide.process")
local workspace = require("pide.workspace")

pide.setup()
local ws = assert(workspace.open_default(%q, { silent = true }))

pr.on_event(function(ev)
  if ev.type == "pr_watch_stopped" then
    vim.fn.writefile({ tostring(ev.reason) }, %q)
  end
end)

pr.set_async_gh_runner(function()
  local plan = assert(process.resolve_command({ %q, "-c", "import time; time.sleep(60)" }))
  local handle = assert(process.spawn(plan, { stdin = false, text = true }))
  vim.fn.writefile({ tostring(handle.pid) }, %q)
  return function()
    process.stop(handle, { grace_ms = 0, term_ms = 100, wait_ms = 500 })
  end
end)

assert(pr.start_watch(ws.id, { interval_ms = 50 }))
assert(pr.is_watching(ws.id) == true)
]],
      repo,
      stop_file,
      helpers.PYTHON,
      pid_file
    ))
    helpers.wait_child_nvim(child1, 15000)

    assert(vim.fn.filereadable(stop_file) == 1, "expected pr_watch_stopped on VimLeavePre")
    assert(vim.fn.readfile(stop_file)[1] == "exit")
    assert(vim.fn.filereadable(pid_file) == 1, "expected spawned subprocess pid")
    local pid = tonumber(vim.fn.readfile(pid_file)[1])
    local process = require("pide.process")
    assert(
      pid and not process.probe_pid(pid),
      "in-flight subprocess leaked after exit: " .. tostring(pid)
    )

    -- Reopening workspace in a fresh Neovim session must never auto-resume Watch.
    local child2 = helpers.start_child_nvim(string.format(
      [[
local pide = require("pide")
local pr = require("pide.pr")
local workspace = require("pide.workspace")

pide.setup()
local ws = assert(workspace.open_default(%q, { silent = true }))
assert(pr.is_watching(ws.id) == false, "watch must never auto-resume after restart")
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
end)

test("default async gh process runner stops real child on timeout and VimLeavePre", function()
  local run_dir = helpers.make_temp_dir("pr-real-gh-async")
  local ok, err = pcall(function()
    local repo = helpers.make_git_repo(run_dir, "repo")
    helpers.git(repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    commit_feature_file(repo, "feat/real-async", "r.lua", { "return 1" }, "feat: real async")

    local bin_dir = run_dir .. "/bin"
    assert(vim.fn.mkdir(bin_dir, "p") == 1)
    local pid_file = run_dir .. "/gh_pids.txt"
    local py_script = bin_dir .. "/fake_gh.py"
    vim.fn.writefile({
      "import os, sys, time",
      string.format("with open(%q, 'a') as f:", pid_file),
      "    f.write(str(os.getpid()) + '\\n')",
      "time.sleep(60)",
    }, py_script)

    local util = require("pide.util")
    local path_sep
    if util.is_windows() then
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
local ws = assert(workspace.open_default(%q, { silent = true }))

local timed_out_st = nil
assert(pr.refresh_status(ws.id, {
  timeout_ms = 150,
  on_done = function(st)
    timed_out_st = st
  end,
}).started == true)

assert(vim.wait(3000, function()
  return timed_out_st ~= nil
end, 20), "expected async gh timeout callback")
assert(timed_out_st.stale == true and timed_out_st.error_kind == "timeout")

-- Start a second real async gh watch call and exit immediately to verify VimLeavePre cleanup.
assert(pr.start_watch(ws.id, { interval_ms = 5000, timeout_ms = 30000 }))
assert(vim.wait(2000, function()
  return vim.fn.filereadable(%q) == 1 and #vim.fn.readfile(%q) >= 2
end, 20), "expected second fake gh process to spawn")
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
    assert(#lines >= 2, "expected at least 2 fake gh process pids")
    for _, line in ipairs(lines) do
      local pid = tonumber(vim.trim(line))
      assert(pid and not process.probe_pid(pid), "fake gh process leaked: " .. tostring(pid))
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

test("changing explicit pr_number bypasses cached snapshot and stale fallback", function()
  with_pr_branch("pr-switch-number", "feat/switch-number", function(ctx)
    local pr = require("pide.pr")
    local calls = 0

    pr.set_async_gh_runner(function(argv, _, cb)
      calls = calls + 1
      if argv[3] == "42" then
        cb({
          ok = true,
          code = 0,
          stdout = make_pr_view_payload({
            number = 42,
            headRefName = "feat/switch-number",
            headRefOid = ctx.head_sha,
          }),
        })
        return
      end
      cb({
        ok = false,
        code = 1,
        stderr = "network timeout",
        error_kind = "timeout",
      })
    end)

    local r1 = pr.refresh_status(ctx.ws.id, { pr_number = 42, force = true })
    assert(r1.started == true and calls == 1)
    assert(assert(pr.get_cached_status(ctx.ws.id)).pr.number == 42)

    local r2 = pr.refresh_status(ctx.ws.id, { pr_number = 99, max_age_ms = 60000 })
    assert(r2.started == true and r2.cached == false and calls == 2)
    local st2 = assert(pr.get_cached_status(ctx.ws.id))
    assert(st2.status == "unknown" and st2.pr == nil and st2.stale == true)
  end)
end)

local function with_managed_pr_worktree(prefix, branch, fn)
  helpers.with_workspace({
    prefix = prefix,
    external_temp = true,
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

test(
  "settled: normal, squash, and rebase merge auto-settle when local HEAD matches PR headRefOid",
  function()
    local modes = { "normal", "squash", "rebase" }
    for _, mode in ipairs(modes) do
      with_managed_pr_worktree("pr-settle-" .. mode, "feat/" .. mode, function(ctx)
        local pr = require("pide.pr")
        local workspace = require("pide.workspace")
        local managed = ctx.managed

        if mode == "normal" then
          helpers.git(ctx.repo, "merge", "--no-ff", "-m", "merge normal", "feat/" .. mode)
        elseif mode == "squash" then
          helpers.git(ctx.repo, "merge", "--squash", "feat/" .. mode)
          helpers.git(ctx.repo, "commit", "-m", "squash merge")
          local st = assert(workspace.get_status(managed.id))
          assert(st.ahead > 0, "squash merge should leave local branch ahead of main")
        elseif mode == "rebase" then
          local base_sha = helpers.git(ctx.repo, "rev-parse", "main")
          vim.fn.writefile({ "main advanced" }, ctx.repo .. "/main_only.txt")
          helpers.git(ctx.repo, "add", "main_only.txt")
          helpers.git(ctx.repo, "commit", "-m", "main: advance base")
          helpers.git(ctx.repo, "cherry-pick", base_sha .. "..feat/" .. mode)
          local st = assert(workspace.get_status(managed.id))
          assert(st.ahead > 0, "rebase merge should leave local branch ahead of main")
        end

        local settled_events = {}
        workspace.on_event(function(ev)
          if ev.type == "workspace_settled" and ev.ws_id == managed.id then
            table.insert(settled_events, ev)
          end
        end)

        pr.set_async_gh_runner(function(_, _, cb)
          cb({
            ok = true,
            code = 0,
            stdout = make_pr_view_payload({
              number = 77,
              state = "MERGED",
              headRefName = "feat/" .. mode,
              headRefOid = ctx.head_sha,
              mergedAt = "2026-04-01T10:00:00Z",
              closedAt = "2026-04-01T10:00:00Z",
            }),
          })
        end)

        assert(pr.refresh_status(managed.id, { force = true }).started == true)
        assert(managed.settled == true, mode .. " merge should auto-settle")
        assert(managed.settled_reason == "pr_merged")
        assert(#settled_events == 1)
        assert(pr.is_watching(managed.id) == false)
      end)
    end
  end
)

test(
  "settled: local commit after merge, missing headRefOid, and reused branch block auto-settle",
  function()
    with_managed_pr_worktree("pr-settle-head-mismatch", "feat/head-check", function(ctx)
      local pr = require("pide.pr")
      local managed = ctx.managed
      local merged_sha = ctx.head_sha

      -- 1. Missing headRefOid must not auto-settle.
      pr.set_async_gh_runner(function(_, _, cb)
        cb({
          ok = true,
          code = 0,
          stdout = make_pr_view_payload({
            number = 81,
            state = "MERGED",
            headRefName = "feat/head-check",
            headRefOid = "__OMIT__",
            mergedAt = "2026-04-01T11:00:00Z",
          }),
        })
      end)
      assert(pr.refresh_status(managed.id, { force = true }).started == true)
      assert(managed.settled == false)

      -- 2. Adding +1 local commit after PR merge blocks auto-settle.
      vim.fn.writefile({ "extra local commit" }, managed.root .. "/extra.lua")
      helpers.git(managed.root, "add", "extra.lua")
      helpers.git(managed.root, "commit", "-m", "feat: local follow-up")
      assert(helpers.git(managed.root, "rev-parse", "HEAD") ~= merged_sha)

      pr.set_async_gh_runner(function(_, _, cb)
        cb({
          ok = true,
          code = 0,
          stdout = make_pr_view_payload({
            number = 81,
            state = "MERGED",
            headRefName = "feat/head-check",
            headRefOid = merged_sha,
            mergedAt = "2026-04-01T11:00:00Z",
          }),
        })
      end)
      assert(pr.refresh_status(managed.id, { force = true }).started == true)
      assert(managed.settled == false)

      -- 3. Reusing workspace on another branch also blocks auto-settle.
      helpers.git(managed.root, "checkout", "-b", "feat/reused-other")
      assert(pr.refresh_status(managed.id, { force = true }).started == true)
      assert(managed.settled == false)
    end)
  end
)

test("settled: closed PR auto-settles and preserves worktree, tabpage, and history", function()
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
        stdout = make_pr_view_payload({
          number = 82,
          state = "CLOSED",
          headRefName = "feat/closed-pr",
          headRefOid = ctx.head_sha,
          closedAt = "2026-04-01T12:30:00Z",
        }),
      })
    end)

    assert(pr.refresh_status(managed.id, { force = true }).started == true)
    assert(managed.settled == true and managed.settled_reason == "pr_closed")
    assert(managed.archived == false)
    assert(managed.tabpage == tab_before)
    assert(vim.fn.isdirectory(managed.root) == 1)
    assert(thread.get(th.id) ~= nil and comments.get(c.id) ~= nil)
  end)
end)

test(
  "settled: busy-to-idle and dirty-to-clean re-evaluate cached PR state without starting watch",
  function()
    with_managed_pr_worktree("pr-settle-busy-idle", "feat/busy-idle", function(ctx)
      local background = require("pide.background")
      local pr = require("pide.pr")
      local workspace = require("pide.workspace")
      local managed = ctx.managed

      local dirty_file = managed.root .. "/scratch.tmp"
      vim.fn.writefile({ "uncommitted" }, dirty_file)

      local bg = assert(background.start({
        ws_id = managed.id,
        command = { helpers.PYTHON, "-c", "import time; time.sleep(0.25)" },
        reason = "busy-to-idle re-evaluation test",
      }))
      assert(bg.status == "running")

      local gh_calls = 0
      pr.set_async_gh_runner(function(_, _, cb)
        gh_calls = gh_calls + 1
        cb({
          ok = true,
          code = 0,
          stdout = make_pr_view_payload({
            number = 83,
            state = "MERGED",
            headRefName = "feat/busy-idle",
            headRefOid = ctx.head_sha,
            mergedAt = "2026-04-01T13:00:00Z",
          }),
        })
      end)

      assert(pr.refresh_status(managed.id, { force = true }).started == true)
      assert(gh_calls == 1)
      assert(managed.settled == false, "must not settle while busy and dirty")
      assert(pr.is_watching(managed.id) == false)

      -- Wait for background task to finish: still dirty, so remains unsettled.
      helpers.wait_for(function()
        local cur = background.get(bg.task_id)
        return cur and cur.status ~= "running"
      end, 5000, "background task finish")
      assert(managed.settled == false, "must not settle while worktree is dirty")
      assert(gh_calls == 1)

      -- Cleaning the worktree and refreshing async git status settles using cached PR state.
      vim.fn.delete(dirty_file)
      assert(workspace.refresh_status_async(managed.id, { force = true }))
      helpers.wait_for(function()
        return managed.settled == true
      end, 5000, "dirty->clean settle")
      assert(managed.settled_reason == "pr_merged")
      assert(gh_calls == 1, "re-evaluation must not call gh again")
      assert(pr.is_watching(managed.id) == false, "must never start an implicit watch")
    end)
  end
)

test(
  "settled: post-reactivation refresh, stale callback, restart re-refresh, and reopen-reclose",
  function()
    with_managed_pr_worktree("pr-settle-reactivate-guard", "feat/react-guard", function(ctx)
      local pide = require("pide")
      local pr = require("pide.pr")
      local workspace = require("pide.workspace")
      local managed = ctx.managed
      local managed_root = managed.root

      local closed_t1 = make_pr_view_payload({
        number = 84,
        state = "CLOSED",
        headRefName = "feat/react-guard",
        headRefOid = ctx.head_sha,
        closedAt = "2026-04-01T14:00:00Z",
      })
      local closed_t2 = make_pr_view_payload({
        number = 84,
        state = "CLOSED",
        headRefName = "feat/react-guard",
        headRefOid = ctx.head_sha,
        closedAt = "2026-04-02T09:00:00Z",
      })

      local ctrl = make_controllable_async_runner()
      pr.set_async_gh_runner(ctrl.runner)

      -- First terminal close settles workspace.
      assert(pr.refresh_status(managed.id, { force = true }).started == true)
      ctrl.pending[1].resolve({ ok = true, code = 0, stdout = closed_t1 })
      assert(managed.settled == true and managed.settled_reason == "pr_closed")

      -- Start an in-flight refresh BEFORE manual reactivation; resolve it AFTER reactivation.
      assert(pr.refresh_status(managed.id, { force = true }).started == true)
      assert(workspace.reactivate(managed.id))
      assert(managed.settled == false)
      ctrl.pending[2].resolve({ ok = true, code = 0, stdout = closed_t1 })
      assert(managed.settled == false, "stale post-reactivation callback must not re-settle")

      -- Repeated fresh refresh for the same terminal event still must not re-settle.
      assert(pr.refresh_status(managed.id, { force = true }).started == true)
      ctrl.pending[3].resolve({ ok = true, code = 0, stdout = closed_t1 })
      assert(managed.settled == false, "repeated refresh of same terminal PR must not re-settle")

      -- Restart and refresh again with the same terminal PR event: still must not re-settle.
      pide.reset_all()
      pide.setup()
      local reopened = assert(workspace.open_managed(managed_root, { silent = true }))
      assert(reopened.settled == false)

      local ctrl2 = make_controllable_async_runner()
      pr.set_async_gh_runner(ctrl2.runner)
      assert(pr.refresh_status(reopened.id, { force = true }).started == true)
      ctrl2.pending[1].resolve({ ok = true, code = 0, stdout = closed_t1 })
      assert(reopened.settled == false, "restart re-refresh of handled PR event must not re-settle")

      -- Reopened and later closed again (new closedAt) is a new terminal event -> settles.
      assert(pr.refresh_status(reopened.id, { force = true }).started == true)
      ctrl2.pending[2].resolve({ ok = true, code = 0, stdout = closed_t2 })
      assert(reopened.settled == true and reopened.settled_reason == "pr_closed")
    end)
  end
)

test("settled: repeated setup stays idempotent and emits workspace_settled once", function()
  with_managed_pr_worktree("pr-settle-setup-idempotent", "feat/idempotent-setup", function(ctx)
    local pide = require("pide")
    local pr = require("pide.pr")
    local workspace = require("pide.workspace")
    local managed = ctx.managed

    pide.setup()
    pide.setup()

    local settled_events = {}
    workspace.on_event(function(ev)
      if ev.type == "workspace_settled" and ev.ws_id == managed.id then
        table.insert(settled_events, ev)
      end
    end)

    pr.set_async_gh_runner(function(_, _, cb)
      cb({
        ok = true,
        code = 0,
        stdout = make_pr_view_payload({
          number = 85,
          state = "MERGED",
          headRefName = "feat/idempotent-setup",
          headRefOid = ctx.head_sha,
          mergedAt = "2026-04-01T15:00:00Z",
        }),
      })
    end)

    assert(pr.refresh_status(managed.id, { force = true }).started == true)
    assert(managed.settled == true and managed.settled_reason == "pr_merged")
    assert(
      #settled_events == 1,
      "expected exactly 1 workspace_settled event, got " .. #settled_events
    )
  end)
end)

test(
  "settled: withdrawing active delivery on idle thread triggers auto-settle end-to-end",
  function()
    with_managed_pr_worktree("pr-settle-delivery-outcome", "feat/delivery-outcome", function(ctx)
      local pr = require("pide.pr")
      local thread = require("pide.thread")
      local managed = ctx.managed

      local th = assert(thread.create({ ws_id = managed.id, title = "Idle Queued Delivery" }))
      assert(th.status == "idle")
      th.queue.follow_up = {
        { id = "q1", lane = "follow_up", text = "pending delivery" },
      }
      assert(#thread.active_deliveries(managed.id) == 1)

      local gh_calls = 0
      pr.set_async_gh_runner(function(_, _, cb)
        gh_calls = gh_calls + 1
        cb({
          ok = true,
          code = 0,
          stdout = make_pr_view_payload({
            number = 86,
            state = "MERGED",
            headRefName = "feat/delivery-outcome",
            headRefOid = ctx.head_sha,
            mergedAt = "2026-04-01T16:00:00Z",
          }),
        })
      end)

      assert(pr.refresh_status(managed.id, { force = true }).started == true)
      assert(gh_calls == 1)
      assert(managed.settled == false, "active delivery on idle thread must block auto-settle")

      -- Withdrawing the queued delivery leaves thread status idle and triggers
      -- composition-root thread.on_delivery_outcome(th, outcome) re-evaluation.
      assert(thread.withdraw_queue_item(th.id, "follow_up", "q1"))
      assert(th.status == "idle")
      assert(#thread.active_deliveries(managed.id) == 0)
      assert(managed.settled == true, "delivery outcome on idle thread should auto-settle")
      assert(managed.settled_reason == "pr_merged")
      assert(gh_calls == 1, "re-evaluation must reuse cached PR status")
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

print(string.format("pr status tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
