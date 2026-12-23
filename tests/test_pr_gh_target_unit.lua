local pr_gh = require("pide.pr.gh")
local pr_target = require("pide.pr.target")
local util = require("pide.util")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")
local fx = dofile(tests_dir .. "/pr_fixtures.lua")

local suite = helpers.new_suite("pr.gh & pr.target unit")

local function with_gh_runner(runner, fn)
  pr_gh.reset()
  pr_gh.set_runner(runner)
  local ok, err = pcall(fn)
  helpers.finalize(ok, err, {
    { label = "reset pr_gh", fn = pr_gh.reset },
  })
end

suite.test("target helpers normalize refs, SHAs, bodies, and invalidation tokens", function()
  pr_target.reset()
  helpers.assert_eq(pr_target.full_branch_ref("feat/demo"), "refs/heads/feat/demo")
  helpers.assert_eq(pr_target.full_branch_ref("refs/heads/feat/demo"), "refs/heads/feat/demo")
  helpers.assert_eq(pr_target.full_branch_ref("  "), nil)
  helpers.assert_eq(pr_target.short_sha(fx.SHA_A), "aaaaaaa")
  helpers.assert_eq(pr_target.short_sha(nil), "?")
  helpers.assert_eq(pr_target.normalize_body(" a\r\nb\rc  "), "a\nb\nc")

  pr_target.invalidate("tok-1", "edited")
  helpers.assert_eq(pr_target.invalidated_reason("tok-1"), "edited")
  helpers.assert_eq(pr_target.check_invalidated({ confirmation_id = "tok-1" }), "edited")
  helpers.assert_eq(
    pr_target.check_invalidated({ invalidated = true, invalidated_reason = "drift" }),
    "drift"
  )
  pr_target.reset()
  helpers.assert_eq(pr_target.invalidated_reason("tok-1"), nil)
end)

local function make_sample_snapshot(overrides)
  local root = util.normalize_path(helpers.REPO_ROOT)
  return pr_target.build_snapshot(vim.tbl_extend("force", {
    operation = "create",
    project_id = root,
    ws_id = "ws-1",
    root = root,
    remote = "origin",
    push_url = "https://github.com/Org/Repo.git",
    target_repo = "org/repo",
    branch = "feat/demo",
    base_ref = "origin/main",
    base_branch = "main",
    base_sha = fx.SHA_B,
    head_sha = fx.SHA_A,
    title = "Title",
    body = "Body",
    draft = false,
  }, overrides or {}))
end

suite.test(
  "target compare checks case-insensitive SHAs, path equivalence, and field lists",
  function()
    local root = util.normalize_path(helpers.REPO_ROOT)
    local expected = make_sample_snapshot({
      project_id = root .. "//",
      root = root .. "/./",
      target_repo = "Org/Repo",
      base_sha = fx.SHA_B:upper(),
      head_sha = fx.SHA_A:upper(),
      body = "Body\r\n",
    })
    local actual = make_sample_snapshot()
    helpers.assert_eq(
      pr_target.compare(expected, actual, { fields = pr_target.CREATE_FIELDS }).ok,
      true
    )

    local partial = pr_target.compare(
      { branch = "feat/demo" },
      actual,
      { include_content = false, only_present = true }
    )
    helpers.assert_eq(partial.ok, true)

    local bad = pr_target.compare(
      expected,
      { operation = "update", branch = "feat/x" },
      { fields = pr_target.CREATE_FIELDS }
    )
    helpers.assert_eq(bad.ok, false)
    helpers.assert_contains(pr_target.format_mismatches(bad.mismatches), "operation")
    helpers.assert_contains(pr_target.format_mismatches(bad.mismatches), "branch")
    helpers.assert_eq(pr_target.compare(nil, actual).ok, false)
  end
)

suite.test("gh URL parsers handle PR, repo web, host, and GitHub Actions run URLs", function()
  local parsed_pr = pr_gh.parse_pr_url("https://ghe.corp.example/org/repo/pull/77/files")
  helpers.assert_eq(parsed_pr, { host = "ghe.corp.example", repo = "org/repo", number = 77 })
  helpers.assert_eq(pr_gh.parse_pr_url("not-a-url"), nil)

  helpers.assert_eq(
    pr_gh.parse_repo_web_url("git@github.com:org/repo.git"),
    "https://github.com/org/repo"
  )
  helpers.assert_eq(
    pr_gh.parse_repo_web_url("ssh://git@ghe.example:22/org/repo.git"),
    "https://ghe.example/org/repo"
  )
  helpers.assert_eq(
    pr_gh.parse_repo_web_url("git://github.com/org/repo.git"),
    "https://github.com/org/repo"
  )
  helpers.assert_eq(pr_gh.parse_repo_host("https://user@GHE.Example/org/repo.git"), "ghe.example")

  local run_job =
    pr_gh.parse_actions_run_url("https://GHE.Example/org/repo/actions/runs/9002/job/202")
  helpers.assert_eq(
    run_job,
    { host = "ghe.example", repo = "org/repo", run_id = "9002", job_id = "202" }
  )
  local run_only = pr_gh.parse_actions_run_url("https://github.com/org/repo/actions/runs/9010")
  helpers.assert_eq(run_only.job_id, nil)
  helpers.assert_eq(pr_gh.parse_actions_run_url("https://circleci.com/gh/org/repo/12"), nil)
end)

suite.test(
  "gh normalize_base_branch strips full refs, origin, explicit, and configured remotes",
  function()
    helpers.assert_eq(
      pr_gh.normalize_base_branch("refs/remotes/upstream/release/v1", "fork"),
      "release/v1"
    )
    helpers.assert_eq(pr_gh.normalize_base_branch("refs/heads/main", "origin"), "main")
    helpers.assert_eq(pr_gh.normalize_base_branch("origin/main", "fork"), "main")
    helpers.assert_eq(pr_gh.normalize_base_branch("fork/develop", "fork"), "develop")
    helpers.assert_eq(pr_gh.normalize_base_branch("feat/nested", "origin"), "feat/nested")
    helpers.assert_eq(pr_gh.normalize_base_branch("  ", "origin"), nil)

    fx.with_stubs({
      {
        util,
        "run_git",
        function()
          return "origin\nupstream\n"
        end,
      },
    }, function()
      helpers.assert_eq(pr_gh.normalize_base_branch("upstream/main", "fork", "/fake"), "main")
    end)
  end
)

suite.test("gh summarize_checks classifies buckets and rollup states accurately", function()
  helpers.assert_eq(pr_gh.summarize_checks({}).state, "none")

  local passed = pr_gh.summarize_checks({
    fx.check_run("lint", "COMPLETED", "SUCCESS"),
    fx.check_run("docs", "COMPLETED", "SKIPPED"),
  })
  helpers.assert_eq(passed.state, "passed")
  helpers.assert_eq(passed.passed, 1)
  helpers.assert_eq(passed.skipped, 1)

  local pending = pr_gh.summarize_checks({
    fx.check_run("lint", "COMPLETED", "SUCCESS"),
    { context = "deploy", state = "PENDING" },
  })
  helpers.assert_eq(pending.state, "pending")
  helpers.assert_eq(pending.pending, 1)

  local failed = pr_gh.summarize_checks({
    { name = "unit", bucket = "cancel" },
    fx.check_run("e2e", "COMPLETED", "TIMED_OUT"),
  })
  helpers.assert_eq(failed.state, "failed")
  helpers.assert_eq(failed.cancelled, 1)
  helpers.assert_eq(failed.failed, 1)
end)

suite.test(
  "gh pr_view omits baseRepository, classifies no_pr, and pr_checks parses exit 1/8 JSON",
  function()
    local view_json_fields = nil
    with_gh_runner(function(args)
      if args[1] == "pr" and args[2] == "view" then
        view_json_fields = fx.flag_value(args, "--json")
        if args[3] == "missing" then
          return { ok = false, code = 1, stderr = "no pull requests found for branch" }
        end
        return { ok = true, code = 0, stdout = fx.pr_json({ number = 91 }) }
      end
      if args[1] == "pr" and args[2] == "checks" then
        if args[3] == "fail-json" then
          return {
            ok = false,
            code = 1,
            stdout = vim.json.encode({ { name = "ci", bucket = "fail" } }),
          }
        end
        if args[3] == "pending-json" then
          return {
            ok = false,
            code = 8,
            stdout = vim.json.encode({ { name = "ci", bucket = "pending" } }),
          }
        end
        return { ok = false, code = 1, stderr = "no checks reported on branch" }
      end
      return { ok = false, code = 1, stderr = "unexpected" }
    end, function()
      local ok_v = pr_gh.pr_view("/r", "91", { repo = "pide-test/demo" })
      helpers.assert_eq(ok_v.ok, true)
      helpers.assert_eq(ok_v.pr.number, 91)
      assert(not view_json_fields:find("baseRepository", 1, true))

      local no_pr = pr_gh.pr_view_detailed("/r", "missing")
      helpers.assert_eq(no_pr.error_kind, "no_pr")

      helpers.assert_eq(pr_gh.pr_checks("/r", "fail-json").checks.state, "failed")
      helpers.assert_eq(pr_gh.pr_checks("/r", "pending-json").checks.state, "pending")
      helpers.assert_eq(pr_gh.pr_checks("/r", "none").checks.state, "none")
    end)
  end
)

suite.test(
  "gh pr_merge validates inputs and classifies queued, accepted, unknown, and failed",
  function()
    local seen = {}
    local mode = "queued"
    with_gh_runner(function(args)
      table.insert(seen, args)
      if mode == "queued" then
        return { ok = true, code = 0, stdout = "Pull request #42 added to the merge queue" }
      end
      if mode == "unknown" then
        return { ok = false, code = 1, stderr = "504 Gateway Timeout" }
      end
      return { ok = false, code = 1, stderr = "branch protection failed" }
    end, function()
      helpers.assert_eq(
        pr_gh.pr_merge("/r", "", { method = "squash", match_head_commit = fx.SHA_A }).error,
        "missing_pr_target"
      )
      helpers.assert_eq(
        pr_gh.pr_merge("/r", 42, { method = "fast", match_head_commit = fx.SHA_A }).error,
        "invalid_merge_method"
      )
      helpers.assert_eq(
        pr_gh.pr_merge("/r", 42, { method = "squash", match_head_commit = "bad" }).error,
        "missing_match_head_commit"
      )

      local q = pr_gh.pr_merge(
        "/r",
        42,
        { repo = "pide-test/demo", method = "squash", match_head_commit = fx.SHA_A }
      )
      helpers.assert_eq(q.merge_signal, "queued")
      helpers.assert_eq(fx.flag_value(seen[1], "--match-head-commit"), fx.SHA_A)

      mode = "unknown"
      local u = pr_gh.pr_merge("/r", 42, { method = "merge", match_head_commit = fx.SHA_A })
      helpers.assert_eq(u.unknown_outcome, true)
      helpers.assert_eq(u.merge_signal, "unknown")

      mode = "failed"
      helpers.assert_eq(
        pr_gh.pr_merge("/r", 42, { method = "rebase", match_head_commit = fx.SHA_A }).merge_signal,
        "failed"
      )
    end)
  end
)

suite.test(
  "gh graphql builds sorted flags, enterprise hostname, partial data, and error results",
  function()
    local captured = nil
    local resp = {
      ok = true,
      code = 0,
      stdout = vim.json.encode({
        data = { viewer = { login = "a" } },
        errors = { { message = "partial" } },
      }),
    }
    with_gh_runner(function(args)
      captured = args
      return resp
    end, function()
      local r1 = pr_gh.graphql("/r", {
        query = "query {}",
        variables = { number = 42, owner = "org", flag = true },
        hostname = "GHE.Example",
      })
      helpers.assert_eq(r1.ok, true)
      helpers.assert_eq(r1.partial, true)
      helpers.assert_eq(r1.errors[1].message, "partial")
      helpers.assert_eq(fx.flag_value(captured, "--hostname"), "ghe.example")
      helpers.assert_contains(captured, "-F")
      helpers.assert_contains(captured, "number=42")
      helpers.assert_contains(captured, "owner=org")

      resp = { ok = true, code = 0, stdout = "{broken" }
      local r2 = pr_gh.graphql("/r", { query = "query {}" })
      helpers.assert_eq(r2.ok, false)
      helpers.assert_eq(r2.error_kind, "parse_error")
    end)
  end
)

suite.test("gh branch_info encodes slashes, handles 404 absence, and parses protection", function()
  local endpoints = {}
  local mode = "ok"
  with_gh_runner(function(args)
    table.insert(endpoints, args[2])
    if mode == "404" then
      return { ok = false, code = 1, stderr = "gh: Branch not found (HTTP 404)" }
    end
    return { ok = true, code = 0, stdout = fx.branch_info_json("feat/a", fx.SHA_A, true) }
  end, function()
    helpers.assert_eq(
      pr_gh.branch_info("/r", "bad-repo", "feat/a").error,
      "invalid_branch_info_target"
    )

    local found = pr_gh.branch_info("/r", "pide-test/demo", "feat/a")
    helpers.assert_eq(endpoints[1], "repos/pide-test/demo/branches/feat%2Fa")
    helpers.assert_eq(found.ok, true)
    helpers.assert_eq(found.exists, true)
    helpers.assert_eq(found.protected, true)
    helpers.assert_eq(found.sha, fx.SHA_A)

    mode = "404"
    local missing = pr_gh.branch_info("/r", "pide-test/demo", "feat/a")
    helpers.assert_eq(missing.ok, true)
    helpers.assert_eq(missing.exists, false)
  end)
end)

suite.test(
  "gh run_view_failed_log strips ANSI, bounds tail lines/bytes, and prefixes GHE host",
  function()
    local captured = nil
    local big = {}
    for i = 1, 30 do
      table.insert(big, string.format("build\tRun tests\t\27[31mline %d\27[0m\r", i))
    end
    with_gh_runner(function(args)
      captured = args
      if args[3] == "empty" then
        return { ok = true, code = 0, stdout = "   \n" }
      end
      return { ok = true, code = 0, stdout = table.concat(big, "\n") }
    end, function()
      local res = pr_gh.run_view_failed_log("/r", "9055", {
        repo = "pide-test/demo",
        hostname = "ghe.corp.example",
        max_lines = 5,
      })
      helpers.assert_eq(res.ok, true)
      helpers.assert_eq(res.truncated, true)
      helpers.assert_eq(res.failed_steps, { "build / Run tests" })
      helpers.assert_eq(fx.flag_value(captured, "--repo"), "ghe.corp.example/pide-test/demo")
      helpers.assert_contains(res.excerpt, "line 30")
      assert(not res.excerpt:find("\27", 1, true), "ANSI codes must be stripped")

      local empty = pr_gh.run_view_failed_log("/r", "empty")
      helpers.assert_eq(empty.ok, false)
      helpers.assert_eq(empty.error_kind, "logs_unavailable")
    end)
  end
)

suite.test("gh git_push and git_delete_remote_branch validate inputs and format args", function()
  local pushed, deleted = nil, nil
  local ok_p, err_p = pcall(function()
    pr_gh.reset()
    pr_gh.set_push_runner(function(args)
      pushed = args
      return { ok = true, code = 0 }
    end)
    pr_gh.set_delete_branch_runner(function(args)
      deleted = args
      return { ok = true, code = 0 }
    end)

    local bad_push = pr_gh.git_push("/r", { remote = "origin", head_sha = "a:b", branch = "x" })
    helpers.assert_eq(bad_push.error, "invalid_push_head_sha")
    local ok_push = pr_gh.git_push("/r", {
      push_url = "https://push.ex/a/b.git",
      head_sha = fx.SHA_A,
      branch = "feat/x",
    })
    helpers.assert_eq(ok_push.ok, true)
    helpers.assert_eq(
      pushed,
      { "push", "https://push.ex/a/b.git", fx.SHA_A .. ":refs/heads/feat/x" }
    )

    local bad_del = pr_gh.git_delete_remote_branch(
      "/r",
      { remote = "origin", branch = "feat/x", expected_sha = "bad" }
    )
    helpers.assert_eq(bad_del.error, "missing_expected_remote_sha")
    local ok_del = pr_gh.git_delete_remote_branch(
      "/r",
      { remote = "origin", branch = "feat/x", expected_sha = fx.SHA_A }
    )
    helpers.assert_eq(ok_del.ok, true)
    helpers.assert_eq(deleted, {
      "push",
      "--force-with-lease=refs/heads/feat/x:" .. fx.SHA_A,
      "origin",
      ":refs/heads/feat/x",
    })
  end)
  helpers.finalize(ok_p, err_p, { { label = "reset pr_gh", fn = pr_gh.reset } })
end)

suite.test("gh query_remote_head skips in mock mode and build_compare_url encodes refs", function()
  with_gh_runner(function()
    return { ok = true, code = 0 }
  end, function()
    local skipped = pr_gh.query_remote_head("/r", { remote = "origin", branch = "feat/x" })
    helpers.assert_eq(skipped.skipped, true)
  end)

  fx.with_stubs({
    {
      util,
      "run_git",
      function(_, args)
        return args[3] == "origin" and "git@github.com:octo/demo.git\n" or nil
      end,
    },
  }, function()
    helpers.assert_eq(
      pr_gh.build_compare_url("/r", { remote = "origin", base = "main", branch = "feat/a b" }),
      "https://github.com/octo/demo/compare/main...feat/a%20b?expand=1"
    )
  end)
end)

suite.run()
