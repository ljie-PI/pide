local pr_gh = require("pide.pr.gh")
local pr_preflight = require("pide.pr.preflight")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")
local fx = dofile(tests_dir .. "/pr_fixtures.lua")

local suite = helpers.new_suite("pr.preflight unit")

local function find_item(res, key)
  for _, item in ipairs(res.checklist or {}) do
    if item.key == key then
      return item
    end
  end
  return nil
end

local function with_git_raw(handler, fn)
  fx.with_stubs({ { pr_preflight, "run_git_raw", handler } }, fn)
end

suite.test("resolve_commit_sha handles empty, failing, and valid rev-parse outputs", function()
  with_git_raw(function(_, args)
    if args[3] == "main^{commit}" then
      return { ok = true, code = 0, stdout = fx.SHA_B .. "\n", stderr = "" }
    end
    if args[3] == "empty^{commit}" then
      return { ok = true, code = 0, stdout = "   \n", stderr = "" }
    end
    return { ok = false, code = 128, stdout = "", stderr = "bad revision" }
  end, function()
    helpers.assert_eq(pr_preflight.resolve_commit_sha("/repo", nil), nil)
    helpers.assert_eq(pr_preflight.resolve_commit_sha("/repo", "   "), nil)
    helpers.assert_eq(pr_preflight.resolve_commit_sha("/repo", "main"), fx.SHA_B)
    helpers.assert_eq(pr_preflight.resolve_commit_sha("/repo", "empty"), nil)
    helpers.assert_eq(pr_preflight.resolve_commit_sha("/repo", "missing"), nil)
  end)
end)

suite.test("read_worktree_state handles non-git and git status error inside repo", function()
  local inside_ok = false
  with_git_raw(function(_, args)
    if args[1] == "rev-parse" and args[2] == "--is-inside-work-tree" then
      return inside_ok and { ok = true, code = 0, stdout = "true\n", stderr = "" }
        or { ok = false, code = 128, stdout = "", stderr = "" }
    end
    return { ok = false, code = 1, stdout = "", stderr = "status err" }
  end, function()
    helpers.assert_eq(pr_preflight.read_worktree_state("/r").not_git, true)
    inside_ok = true
    local st_err = pr_preflight.read_worktree_state("/r")
    helpers.assert_eq(st_err.ok, false)
    helpers.assert_eq(st_err.not_git, false)
  end)
end)

suite.test("read_worktree_state parses unborn, detached, dirty, and gone upstream", function()
  local out = fx.porcelain_v2({ unborn = true, branch = "main", upstream = "origin/main" })
  with_git_raw(function(_, args)
    if args[1] == "rev-parse" and args[4] == "@{u}" then
      return { ok = true, code = 0, stdout = "origin/main\n", stderr = "" }
    end
    return { ok = true, code = 0, stdout = out, stderr = "" }
  end, function()
    local st_unborn = pr_preflight.read_worktree_state("/r")
    helpers.assert_eq(st_unborn.head_sha, nil)
    helpers.assert_eq(st_unborn.upstream, "origin/main")

    out = fx.porcelain_v2({ detached = true, dirty_lines = { "? untracked.lua" } })
    local st_det = pr_preflight.read_worktree_state("/r")
    helpers.assert_eq(st_det.branch, nil)
    helpers.assert_eq(st_det.dirty, true)

    out = fx.porcelain_v2({ upstream = "origin/gone" })
    helpers.assert_eq(pr_preflight.read_worktree_state("/r").upstream, nil)
  end)
end)

suite.test(
  "resolve_base_ref honors explicit, default_branch, origin HEAD, and ws fallback",
  function()
    local for_each = "refs/remotes/origin/develop\t\tcommit\t" .. fx.SHA_B .. "\n"
    with_git_raw(function(_, args)
      if args[1] == "rev-parse" then
        local valid = args[3] == "dev^{commit}" or args[3] == "ws-base^{commit}"
        return valid and { ok = true, code = 0, stdout = fx.SHA_B .. "\n", stderr = "" }
          or { ok = false, code = 128, stdout = "", stderr = "" }
      end
      return { ok = true, code = 0, stdout = for_each, stderr = "" }
    end, function()
      local r1, s1 = pr_preflight.resolve_base_ref("/r", {}, { base_ref = "dev" })
      helpers.assert_eq(r1, "dev")
      helpers.assert_eq(s1, fx.SHA_B)
      helpers.assert_eq(pr_preflight.resolve_base_ref("/r", {}, { base_ref = "bad" }), nil)
      helpers.assert_eq(
        pr_preflight.resolve_base_ref("/r", {}, {}, { default_branch = "develop" }),
        "origin/develop"
      )

      for_each = "refs/remotes/origin/HEAD\trefs/remotes/origin/trunk\tcommit\t" .. fx.SHA_C .. "\n"
      local r3, s3 = pr_preflight.resolve_base_ref("/r", {}, {}, nil)
      helpers.assert_eq(r3, "origin/trunk")
      helpers.assert_eq(s3, fx.SHA_C)

      for_each = ""
      helpers.assert_eq(
        pr_preflight.resolve_base_ref("/r", { base_ref = "ws-base" }, {}),
        "ws-base"
      )
      helpers.assert_eq(pr_preflight.resolve_base_ref("/r", {}, {}, nil), nil)
    end)
  end
)

suite.test(
  "check_merge_conflicts handles exit 0, exit 1 file dedupe, and unexpected error",
  function()
    local resp = { ok = true, code = 0, stdout = "treeoid\n", stderr = "" }
    with_git_raw(function()
      return resp
    end, function()
      local clean = pr_preflight.check_merge_conflicts("/r", fx.SHA_B, fx.SHA_A)
      helpers.assert_eq(clean.has_conflicts, false)
      helpers.assert_eq(clean.files, {})

      resp = { ok = false, code = 1, stdout = "treeoid\nz.lua\na.lua\nz.lua\n\n", stderr = "" }
      local conflict = pr_preflight.check_merge_conflicts("/r", fx.SHA_B, fx.SHA_A)
      helpers.assert_eq(conflict.has_conflicts, true)
      helpers.assert_eq(conflict.files, { "a.lua", "z.lua" })

      resp = { ok = false, code = 2, stdout = "", stderr = "fatal" }
      helpers.assert_eq(
        pr_preflight.check_merge_conflicts("/r", fx.SHA_B, fx.SHA_A).has_conflicts,
        true
      )
    end)
  end
)

suite.test("check_merge_conflicts falls back to 3-way merge-tree on git exit 129", function()
  local scenario = "clean"
  with_git_raw(function(_, args)
    if args[1] == "merge-tree" and args[2] == "--write-tree" then
      return { ok = false, code = 129, stdout = "", stderr = "unknown option" }
    end
    if args[1] == "merge-base" then
      if scenario == "no_mb" then
        return { ok = false, code = 1, stdout = "", stderr = "" }
      end
      return { ok = true, code = 0, stdout = fx.SHA_C .. "\n", stderr = "" }
    end
    if scenario == "legacy_err" then
      return { ok = false, code = 1, stdout = "", stderr = "err" }
    end
    if scenario == "changed_both" then
      return { ok = true, code = 0, stdout = "changed in both\n", stderr = "" }
    end
    if scenario == "markers" then
      return { ok = true, code = 0, stdout = "<<<<<<< .our\n", stderr = "" }
    end
    return { ok = true, code = 0, stdout = "clean merge\n", stderr = "" }
  end, function()
    helpers.assert_eq(
      pr_preflight.check_merge_conflicts("/r", fx.SHA_B, fx.SHA_A).has_conflicts,
      false
    )
    scenario = "changed_both"
    helpers.assert_eq(
      pr_preflight.check_merge_conflicts("/r", fx.SHA_B, fx.SHA_A).has_conflicts,
      true
    )
    scenario = "markers"
    helpers.assert_eq(
      pr_preflight.check_merge_conflicts("/r", fx.SHA_B, fx.SHA_A).has_conflicts,
      true
    )
    scenario = "no_mb"
    helpers.assert_eq(
      pr_preflight.check_merge_conflicts("/r", fx.SHA_B, fx.SHA_A).has_conflicts,
      true
    )
    scenario = "legacy_err"
    helpers.assert_eq(
      pr_preflight.check_merge_conflicts("/r", fx.SHA_B, fx.SHA_A).has_conflicts,
      true
    )
  end)
end)

suite.test(
  "extract_target_snapshot and build_confirmation normalize nested and flat fields",
  function()
    helpers.assert_eq(pr_preflight.extract_target_snapshot(nil).branch, nil)
    local snap = pr_preflight.build_confirmation({
      ws_id = "ws-1",
      branch = "feat/x",
      head_sha = fx.SHA_A,
      repo = { nameWithOwner = "org/repo" },
      target = { base_branch = "main", remote = "origin" },
    }, {
      title = "  My PR  ",
      body = "Line 1\r\nLine 2  ",
      draft = true,
      version = 2,
      confirmation_id = "cid-1",
    })
    helpers.assert_eq(snap.operation, "create")
    helpers.assert_eq(snap.target_repo, "org/repo")
    helpers.assert_eq(snap.base_branch, "main")
    helpers.assert_eq(snap.title, "My PR")
    helpers.assert_eq(snap.body, "Line 1\nLine 2")
    helpers.assert_eq(snap.draft, true)
    helpers.assert_eq(snap.version, 2)
    helpers.assert_eq(snap.confirmation_id, "cid-1")
  end
)

suite.test(
  "run blocks on missing workspace, non-git repo, unborn, detached, and gh errors",
  function()
    fx.with_unit_env({ ws = false }, function()
      helpers.assert_contains(pr_preflight.run().blockers, "no_workspace")
      helpers.assert_contains(
        pr_preflight.run("ws-missing").blockers,
        "workspace not found: ws-missing"
      )
    end)

    fx.with_unit_env({
      git_raw = function(_, args)
        if args[1] == "rev-parse" and args[2] == "--is-inside-work-tree" then
          return { ok = false, code = 128, stdout = "", stderr = "" }
        end
        return { ok = false, code = 1, stdout = "", stderr = "" }
      end,
    }, function(env)
      helpers.assert_contains(pr_preflight.run(env.ws.id).blockers, "not_git_repo")
    end)

    fx.with_unit_env({ head_sha = false, branch = false, dirty = true }, function(env)
      pr_gh.set_runner(function()
        return { ok = false, code = 127, not_found = true, error = "gh not found" }
      end)
      local pf = pr_preflight.run(env.ws.id)
      helpers.assert_contains(pf.blockers, "no_head_commit")
      helpers.assert_contains(pf.blockers, "detached_head")
      helpers.assert_contains(pf.blockers, "dirty_tree")
      helpers.assert_contains(pf.blockers, "gh_unavailable")
      helpers.assert_contains(pf.blockers, "missing_base_ref")
      assert(not vim.tbl_contains(pf.warnings, "no_upstream"))
    end)
  end
)

local function make_run_git_raw(get_counts, get_conflict_code)
  return function(_, args)
    if args[1] == "for-each-ref" then
      return {
        ok = true,
        code = 0,
        stdout = "refs/remotes/origin/main\t\tcommit\t" .. fx.SHA_B .. "\n",
        stderr = "",
      }
    end
    if args[1] == "rev-list" then
      return { ok = true, code = 0, stdout = get_counts(), stderr = "" }
    end
    if args[1] == "merge-tree" then
      local code = get_conflict_code()
      return { ok = code == 0, code = code, stdout = "tree\napp.lua\n", stderr = "" }
    end
    return nil
  end
end

suite.test("run evaluates gh_auth, gh_repo, unpushed warnings, behind, and conflicts", function()
  local counts_out, conflict_code = "2\t1\n", 0
  fx.with_unit_env({
    upstream = "origin/feat/demo",
    unpushed = 1,
    git_raw = make_run_git_raw(function()
      return counts_out
    end, function()
      return conflict_code
    end),
  }, function(env)
    pr_gh.set_runner(fx.make_gh_router({
      on_auth = function()
        return { ok = false, code = 1, stderr = "not logged in" }
      end,
    }).gh_runner)
    helpers.assert_contains(pr_preflight.run(env.ws.id).blockers, "gh_auth")

    pr_gh.set_runner(fx.make_gh_router({
      on_repo_view = function()
        return { ok = false, code = 1, stderr = "no repo" }
      end,
    }).gh_runner)
    helpers.assert_contains(pr_preflight.run(env.ws.id).blockers, "gh_repo")

    pr_gh.set_runner(fx.make_gh_router().gh_runner)
    local pf_ok = pr_preflight.run(env.ws.id)
    helpers.assert_eq(pf_ok.ok, true)
    helpers.assert_contains(pf_ok.warnings, "unpushed_commits")
    helpers.assert_contains(pf_ok.warnings, "base_behind")

    conflict_code = 1
    local pf_conf = pr_preflight.run(env.ws.id)
    helpers.assert_contains(pf_conf.blockers, "base_conflict")
    assert(not vim.tbl_contains(pf_conf.warnings, "base_behind"))

    counts_out = "0\t0\n"
    helpers.assert_contains(pr_preflight.run(env.ws.id).blockers, "no_commits_ahead")
  end)
end)

suite.test(
  "inspect_mark_ready covers workspace, git, detached, load error, and PR state branches",
  function()
    fx.with_unit_env({ ws = false }, function()
      helpers.assert_contains(pr_preflight.inspect_mark_ready().blockers, "no_workspace")
    end)
    fx.with_unit_env({ branch = false }, function(env)
      helpers.assert_contains(pr_preflight.inspect_mark_ready(env.ws.id).blockers, "detached_head")
    end)
    fx.with_unit_env({}, function(env)
      pr_gh.set_runner(fx.make_gh_router({
        on_view = function()
          return { ok = false, code = 1, stderr = "no pull requests found for branch" }
        end,
      }).gh_runner)
      helpers.assert_contains(pr_preflight.inspect_mark_ready(env.ws.id).blockers, "no_pr")

      pr_gh.set_runner(fx.make_gh_router({
        on_view = function()
          return { ok = false, code = 1, stderr = "HTTP 500" }
        end,
      }).gh_runner)
      helpers.assert_contains(pr_preflight.inspect_mark_ready(env.ws.id).unknowns, "pr_load_failed")

      pr_gh.set_runner(fx.make_gh_router({
        pr = {
          number = "__OMIT__",
          url = "__OMIT__",
          state = "UNKNOWN",
          isDraft = "__OMIT__",
          headRefName = "__OMIT__",
          headRefOid = "__OMIT__",
        },
      }).gh_runner)
      local unk = pr_preflight.inspect_mark_ready(env.ws.id)
      helpers.assert_contains(unk.unknowns, "pr_number_unknown")
      helpers.assert_contains(unk.unknowns, "pr_draft_unknown")
      helpers.assert_contains(unk.unknowns, "source_branch_unknown")
      helpers.assert_contains(unk.unknowns, "remote_head_unknown")

      pr_gh.set_runner(fx.make_gh_router({ pr = { state = "WEIRD" } }).gh_runner)
      helpers.assert_contains(
        pr_preflight.inspect_mark_ready(env.ws.id).unknowns,
        "pr_state_unknown"
      )
    end)
  end
)

suite.test(
  "inspect_mark_ready covers repo alignment, draft, branch, head SHA, and merged/closed states",
  function()
    fx.with_unit_env({ remote_url = false }, function(env)
      pr_gh.set_runner(fx.make_gh_router({
        pr = {
          url = "__OMIT__",
          state = "MERGED",
          isDraft = false,
          headRefName = "feat/other",
          headRefOid = fx.SHA_C,
        },
      }).gh_runner)
      local pf = pr_preflight.inspect_mark_ready(env.ws.id)
      helpers.assert_contains(pf.unknowns, "repo_unknown")
      helpers.assert_contains(pf.blockers, "pr_already_merged")
      helpers.assert_contains(pf.blockers, "pr_not_draft")
      helpers.assert_contains(pf.blockers, "pr_branch_mismatch")
      helpers.assert_contains(pf.blockers, "head_sha_mismatch")
    end)

    fx.with_unit_env({ head_sha = false }, function(env)
      pr_gh.set_runner(fx.make_gh_router({
        pr = { url = "https://github.com/other/repo/pull/42", state = "CLOSED", isDraft = true },
      }).gh_runner)
      local pf = pr_preflight.inspect_mark_ready(env.ws.id)
      helpers.assert_contains(pf.blockers, "pr_repo_mismatch")
      helpers.assert_contains(pf.blockers, "pr_closed")
      helpers.assert_contains(pf.blockers, "no_head_commit")
    end)

    fx.with_unit_env({}, function(env)
      pr_gh.set_runner(fx.make_gh_router({ pr = { state = "OPEN", isDraft = true } }).gh_runner)
      helpers.assert_eq(pr_preflight.inspect_mark_ready(env.ws.id).ok, true)
    end)
  end
)

suite.test(
  "inspect_merge passes on CLEAN/HAS_HOOKS with nil reviewDecision and none checks",
  function()
    fx.with_unit_env({}, function(env)
      pr_gh.set_runner(fx.make_gh_router({
        pr = {
          mergeable = "MERGEABLE",
          mergeStateStatus = "HAS_HOOKS",
          reviewDecision = "__OMIT__",
          statusCheckRollup = {},
          changedFiles = "__OMIT__",
        },
      }).gh_runner)
      pr_gh.set_remote_head_runner(function()
        return { ok = true, code = 0, stdout = fx.SHA_A .. "\trefs/heads/feat/demo\n", stderr = "" }
      end)

      local pf = pr_preflight.inspect_merge(env.ws.id)
      helpers.assert_eq(pf.ok, true)
      helpers.assert_eq(find_item(pf, "mergeability").status, "pass")
      helpers.assert_eq(find_item(pf, "review").status, "pass")
      helpers.assert_eq(find_item(pf, "checks").status, "pass")
      helpers.assert_eq(find_item(pf, "diff_stats").detail, "unknown")
      helpers.assert_eq(find_item(pf, "head_sync").status, "pass")
    end)
  end
)

suite.test("inspect_merge checks refs, working tree unknown/dirty, and draft branches", function()
  fx.with_unit_env({
    git_raw = function(_, args)
      if args[1] == "-c" and args[3] == "status" then
        return { ok = false, code = 1, stdout = "", stderr = "status err" }
      end
      if args[1] == "rev-parse" and args[2] == "--is-inside-work-tree" then
        return { ok = true, code = 0, stdout = "true\n", stderr = "" }
      end
      return nil
    end,
  }, function(env)
    pr_gh.set_runner(fx.make_gh_router({
      pr = { baseRefName = "__OMIT__", isDraft = "__OMIT__" },
    }).gh_runner)
    local pf = pr_preflight.inspect_merge(env.ws.id, { pr_number = 42 })
    helpers.assert_contains(pf.unknowns, "refs_unknown")
    helpers.assert_contains(pf.unknowns, "working_tree_unknown")
    helpers.assert_contains(pf.unknowns, "pr_draft_unknown")
  end)

  fx.with_unit_env({ dirty = true }, function(env)
    pr_gh.set_runner(fx.make_gh_router({
      pr = { headRefName = "feat/other", isDraft = true },
    }).gh_runner)
    local pf = pr_preflight.inspect_merge(env.ws.id)
    helpers.assert_contains(pf.blockers, "pr_branch_mismatch")
    helpers.assert_contains(pf.blockers, "dirty_tree")
    helpers.assert_contains(pf.blockers, "pr_is_draft")
  end)
end)

suite.test(
  "inspect_merge covers head_sync mismatch, unpushed, remote failure, missing ref, and drift",
  function()
    fx.with_unit_env({ upstream = "origin/feat/demo", unpushed = 2 }, function(env)
      pr_gh.set_runner(fx.make_gh_router({ pr = { headRefOid = fx.SHA_C } }).gh_runner)
      helpers.assert_contains(pr_preflight.inspect_merge(env.ws.id).blockers, "unpushed_commits")

      env.state.upstream = nil
      env.state.unpushed = nil
      helpers.assert_contains(pr_preflight.inspect_merge(env.ws.id).blockers, "head_sha_mismatch")

      pr_gh.set_runner(fx.make_gh_router({ pr = { headRefOid = fx.SHA_A } }).gh_runner)
      pr_gh.set_remote_head_runner(function()
        return { ok = false, code = 1, stderr = "network err" }
      end)
      helpers.assert_contains(
        pr_preflight.inspect_merge(env.ws.id).unknowns,
        "remote_head_check_failed"
      )

      pr_gh.set_remote_head_runner(function()
        return { ok = true, code = 0, stdout = "", stderr = "" }
      end)
      helpers.assert_contains(pr_preflight.inspect_merge(env.ws.id).blockers, "unpushed_commits")

      pr_gh.set_remote_head_runner(function()
        return { ok = true, code = 0, stdout = fx.SHA_D .. "\trefs/heads/feat/demo\n", stderr = "" }
      end)
      helpers.assert_contains(
        pr_preflight.inspect_merge(env.ws.id).blockers,
        "remote_head_mismatch"
      )
    end)
  end
)

suite.test(
  "inspect_merge passes with stale local upstream when HEAD, PR, and remote SHAs match",
  function()
    fx.with_unit_env({ upstream = "origin/feat/demo", unpushed = 2 }, function(env)
      pr_gh.set_runner(fx.make_gh_router({ pr = { headRefOid = fx.SHA_A } }).gh_runner)
      pr_gh.set_remote_head_runner(function()
        return { ok = true, code = 0, stdout = fx.SHA_A .. "\trefs/heads/feat/demo\n", stderr = "" }
      end)

      local pf = pr_preflight.inspect_merge(env.ws.id)
      helpers.assert_eq(pf.ok, true)
      helpers.assert_eq(find_item(pf, "head_sync").status, "pass")
      helpers.assert_eq(pf.remote_ref_sha, fx.SHA_A)
    end)
  end
)

suite.test("inspect_merge covers all mergeability and reviewDecision decision branches", function()
  local merge_cases = {
    {
      pr = { mergeable = "CONFLICTING", mergeStateStatus = "DIRTY" },
      bucket = "blockers",
      code = "merge_conflicts",
    },
    { pr = { mergeStateStatus = "DRAFT" }, bucket = "blockers", code = "pr_is_draft" },
    {
      pr = { mergeStateStatus = "BLOCKED", reviewDecision = "REVIEW_REQUIRED" },
      bucket = "blockers",
      code = "merge_blocked",
    },
    {
      pr = { mergeStateStatus = "BEHIND", reviewDecision = "CHANGES_REQUESTED" },
      bucket = "blockers",
      code = "base_behind",
    },
    {
      pr = { mergeStateStatus = "UNSTABLE", reviewDecision = "__OMIT__" },
      bucket = "blockers",
      code = "checks_unstable",
    },
    {
      pr = { mergeable = "UNKNOWN", mergeStateStatus = "UNKNOWN" },
      bucket = "unknowns",
      code = "mergeability_unknown",
    },
  }
  fx.with_unit_env({}, function(env)
    for _, c in ipairs(merge_cases) do
      pr_gh.set_runner(fx.make_gh_router({ pr = c.pr }).gh_runner)
      local pf = pr_preflight.inspect_merge(env.ws.id)
      helpers.assert_contains(pf[c.bucket], c.code)
    end
    pr_gh.set_runner(fx.make_gh_router({
      pr = { mergeStateStatus = "UNSTABLE", reviewDecision = "__OMIT__" },
    }).gh_runner)
    helpers.assert_contains(
      pr_preflight.inspect_merge(env.ws.id).unknowns,
      "review_decision_unknown"
    )
  end)
end)

suite.test(
  "inspect_merge covers CI checks failed, pending, none non-CLEAN, and fallback error",
  function()
    fx.with_unit_env({}, function(env)
      pr_gh.set_runner(fx.make_gh_router({
        pr = { statusCheckRollup = { fx.check_run("ci", "COMPLETED", "FAILURE") } },
      }).gh_runner)
      helpers.assert_contains(pr_preflight.inspect_merge(env.ws.id).blockers, "checks_failed")

      pr_gh.set_runner(fx.make_gh_router({
        pr = { statusCheckRollup = { fx.check_run("ci", "IN_PROGRESS", "") } },
      }).gh_runner)
      helpers.assert_contains(pr_preflight.inspect_merge(env.ws.id).blockers, "checks_pending")

      pr_gh.set_runner(fx.make_gh_router({
        pr = { mergeStateStatus = "BLOCKED", statusCheckRollup = {} },
      }).gh_runner)
      helpers.assert_contains(pr_preflight.inspect_merge(env.ws.id).unknowns, "checks_unknown")

      pr_gh.set_runner(fx.make_gh_router({
        pr = { statusCheckRollup = "__OMIT__" },
        on_checks = function()
          return {
            ok = true,
            code = 0,
            stdout = vim.json.encode({ { name = "ci", bucket = "pass", state = "SUCCESS" } }),
          }
        end,
      }).gh_runner)
      helpers.assert_eq(find_item(pr_preflight.inspect_merge(env.ws.id), "checks").status, "pass")

      pr_gh.set_runner(fx.make_gh_router({ pr = { statusCheckRollup = "__OMIT__" } }).gh_runner)
      helpers.assert_contains(pr_preflight.inspect_merge(env.ws.id).unknowns, "checks_unknown")
    end)
  end
)

suite.test(
  "inspect_merge covers local comments corrupt/unresolved and remote threads branches",
  function()
    fx.with_unit_env(
      { comments_index_state = "corrupt", comments_index_err = "bad json" },
      function(env)
        pr_gh.set_runner(fx.make_gh_router({
          threads = { fx.review_thread_node("RT_1", false) },
        }).gh_runner)
        local pf1 = pr_preflight.inspect_merge(env.ws.id)
        helpers.assert_contains(pf1.unknowns, "local_comments_unknown")
        helpers.assert_contains(pf1.blockers, "unresolved_remote_threads")

        env.state.comments_index_state = "ok"
        env.state.local_comments = {
          { persisted = "sent", confirmation = "pending" },
          { persisted = "dismissed", confirmation = "pending" },
          { persisted = "sent", confirmation = "resolved" },
        }
        pr_gh.set_runner(fx.make_gh_router({
          threads = { fx.review_thread_node("RT_2", vim.NIL) },
        }).gh_runner)
        local pf2 = pr_preflight.inspect_merge(env.ws.id)
        helpers.assert_eq(pf2.local_comments.unresolved, 1)
        helpers.assert_contains(pf2.blockers, "unresolved_local_comments")
        helpers.assert_contains(pf2.unknowns, "remote_review_threads_unknown")

        env.state.local_comments = {}
        pr_gh.set_runner(fx.make_gh_router({
          on_graphql = function()
            return { ok = false, code = 1, stderr = "graphql down" }
          end,
        }).gh_runner)
        helpers.assert_contains(
          pr_preflight.inspect_merge(env.ws.id).unknowns,
          "remote_review_threads_unknown"
        )
      end
    )
  end
)

suite.test("inspect_reopen covers PR states and remote source branch verification", function()
  fx.with_unit_env({}, function(env)
    pr_gh.set_runner(fx.make_gh_router({ pr = { state = "MERGED" } }).gh_runner)
    helpers.assert_contains(
      pr_preflight.inspect_reopen(env.ws.id).blockers,
      "pr_merged_not_reopenable"
    )

    pr_gh.set_runner(fx.make_gh_router({ pr = { state = "OPEN" } }).gh_runner)
    helpers.assert_contains(pr_preflight.inspect_reopen(env.ws.id).blockers, "pr_already_open")

    pr_gh.set_runner(
      fx.make_gh_router({ pr = { state = "WEIRD", baseRefName = "__OMIT__" } }).gh_runner
    )
    local pf_unk = pr_preflight.inspect_reopen(env.ws.id)
    helpers.assert_contains(pf_unk.unknowns, "pr_state_unknown")
    helpers.assert_contains(pf_unk.unknowns, "source_branch_unknown")

    pr_gh.set_runner(fx.make_gh_router({ pr = { state = "CLOSED" } }).gh_runner)
    pr_gh.set_remote_head_runner(function()
      return { ok = false, code = 1, stderr = "timeout" }
    end)
    helpers.assert_contains(
      pr_preflight.inspect_reopen(env.ws.id).unknowns,
      "source_branch_check_failed"
    )

    pr_gh.set_remote_head_runner(function()
      return { ok = true, code = 0, stdout = "", stderr = "" }
    end)
    helpers.assert_contains(
      pr_preflight.inspect_reopen(env.ws.id).blockers,
      "source_branch_missing"
    )

    pr_gh.set_remote_head_runner(function()
      return { ok = true, code = 0, stdout = fx.SHA_A .. "\trefs/heads/feat/demo\n", stderr = "" }
    end)
    helpers.assert_eq(pr_preflight.inspect_reopen(env.ws.id).ok, true)
  end)
end)

suite.test(
  "inspect_delete_remote_branch guards default branch, source_repo, and PR state",
  function()
    fx.with_unit_env({ branch = "main" }, function(env)
      pr_gh.set_runner(fx.make_gh_router({
        on_view = function()
          return { ok = false, code = 1, stderr = "no pull requests found for branch" }
        end,
      }).gh_runner)
      local pf_no_pr = pr_preflight.inspect_delete_remote_branch(env.ws.id)
      helpers.assert_contains(pf_no_pr.blockers, "default_branch")
      helpers.assert_contains(pf_no_pr.blockers, "no_pr")
    end)

    fx.with_unit_env({}, function(env)
      pr_gh.set_runner(fx.make_gh_router({
        pr = {
          state = "OPEN",
          headRepository = "__OMIT__",
          headRepositoryOwner = "__OMIT__",
          isCrossRepository = "__OMIT__",
        },
        on_repo_view = function()
          return { ok = false, code = 1, stderr = "repo err" }
        end,
      }).gh_runner)
      local pf1 = pr_preflight.inspect_delete_remote_branch(env.ws.id)
      helpers.assert_contains(pf1.unknowns, "source_repo_unknown")
      helpers.assert_contains(pf1.blockers, "open_pr_branch")
      helpers.assert_contains(pf1.unknowns, "repo_default_branch_unknown")

      pr_gh.set_runner(fx.make_gh_router({
        pr = {
          state = "MERGED",
          headRepository = { name = "demo" },
          headRepositoryOwner = { login = "other-fork" },
          isCrossRepository = true,
        },
      }).gh_runner)
      helpers.assert_contains(
        pr_preflight.inspect_delete_remote_branch(env.ws.id).blockers,
        "source_repo_remote_mismatch"
      )
    end)
  end
)

suite.test("inspect_delete_remote_branch covers branch protection API outcomes", function()
  fx.with_unit_env({}, function(env)
    pr_gh.set_runner(fx.make_gh_router({
      pr = { state = "MERGED" },
      on_branch_info = function()
        return { ok = false, code = 1, stderr = "HTTP 404 Not Found" }
      end,
    }).gh_runner)
    helpers.assert_contains(
      pr_preflight.inspect_delete_remote_branch(env.ws.id).blockers,
      "remote_branch_not_found"
    )

    pr_gh.set_runner(
      fx.make_gh_router({ pr = { state = "MERGED" }, branch_protected = true }).gh_runner
    )
    helpers.assert_contains(
      pr_preflight.inspect_delete_remote_branch(env.ws.id).blockers,
      "protected_branch"
    )

    pr_gh.set_runner(
      fx.make_gh_router({ pr = { state = "MERGED" }, branch_protected = "__OMIT__" }).gh_runner
    )
    helpers.assert_contains(
      pr_preflight.inspect_delete_remote_branch(env.ws.id).unknowns,
      "branch_protection_unknown"
    )
  end)
end)

suite.test(
  "inspect_delete_remote_branch covers remote SHA drift and single failure item",
  function()
    fx.with_unit_env({}, function(env)
      pr_gh.set_runner(
        fx.make_gh_router({ pr = { state = "MERGED" }, remote_branch_sha = fx.SHA_C }).gh_runner
      )
      pr_gh.set_remote_head_runner(function()
        return { ok = true, code = 0, stdout = fx.SHA_A .. "\trefs/heads/feat/demo\n", stderr = "" }
      end)
      helpers.assert_contains(
        pr_preflight.inspect_delete_remote_branch(env.ws.id).blockers,
        "remote_head_drifted"
      )

      pr_gh.set_remote_head_runner(function()
        return { ok = false, code = 1, stderr = "network err" }
      end)
      local pf_err = pr_preflight.inspect_delete_remote_branch(env.ws.id)
      local sha_items = 0
      for _, item in ipairs(pf_err.checklist) do
        if item.key == "remote_sha" then
          sha_items = sha_items + 1
        end
      end
      helpers.assert_eq(sha_items, 1)
      helpers.assert_contains(pf_err.unknowns, "remote_head_check_failed")
    end)
  end
)

local function make_fork_delete_router()
  return fx.make_gh_router({
    pr = {
      number = 42,
      url = "https://github.com/upstream/demo/pull/42",
      state = "MERGED",
      headRepository = { name = "demo" },
      headRepositoryOwner = { login = "fork-user" },
      isCrossRepository = true,
    },
    repo_name = "fork-user/demo",
    on_pr_list = function(_, args)
      if
        fx.flag_value(args, "--repo") == "fork-user/demo"
        and fx.flag_value(args, "--head") == "feat/demo"
      then
        return {
          ok = true,
          code = 0,
          stdout = vim.json.encode({ { number = 7, state = "OPEN", headRefName = "feat/demo" } }),
        }
      end
      return { ok = true, code = 0, stdout = "[]" }
    end,
  })
end

suite.test("inspect_delete_remote_branch covers fork open PRs and worktree references", function()
  local main_ws = fx.make_fake_ws()
  local other_ws = fx.make_fake_ws({
    id = "ws-other",
    root = main_ws.root .. "-wt",
    project_id = main_ws.project_id,
    branch = "feat/demo",
  })
  fx.with_unit_env({
    remote_url = "https://github.com/fork-user/demo.git",
    ws = main_ws,
    ws_list = { main_ws, other_ws },
  }, function(env)
    pr_gh.set_runner(make_fork_delete_router().gh_runner)
    local pf = pr_preflight.inspect_delete_remote_branch(env.ws.id, { repo = "upstream/demo" })
    helpers.assert_contains(pf.blockers, "referenced_by_open_pr")
    helpers.assert_contains(pf.blockers, "referenced_by_worktree")

    env.state.worktree_list = { ok = false, code = 1, stdout = "", stderr = "wt err" }
    pr_gh.set_runner(fx.make_gh_router({
      pr = { state = "MERGED" },
      on_pr_list = function()
        return { ok = false, code = 1, stderr = "api err" }
      end,
    }).gh_runner)
    local pf_fail = pr_preflight.inspect_delete_remote_branch(env.ws.id)
    helpers.assert_contains(pf_fail.unknowns, "open_pr_check_failed")
    helpers.assert_contains(pf_fail.unknowns, "worktree_check_failed")
  end)
end)

suite.test(
  "inspect_delete_remote_branch covers stacked PR, new commits, missing SHAs, and pass",
  function()
    fx.with_unit_env({}, function(env)
      pr_gh.set_runner(fx.make_gh_router({
        pr = { state = "MERGED", headRefOid = fx.SHA_A },
        remote_branch_sha = fx.SHA_D,
        on_pr_list = function(_, args)
          if fx.flag_value(args, "--base") == "feat/demo" then
            return {
              ok = true,
              code = 0,
              stdout = vim.json.encode({
                { number = 108, state = "OPEN", baseRefName = "feat/demo" },
              }),
            }
          end
          return { ok = true, code = 0, stdout = "[]" }
        end,
      }).gh_runner)
      local pf_new = pr_preflight.inspect_delete_remote_branch(env.ws.id)
      helpers.assert_contains(pf_new.blockers, "remote_branch_has_new_commits")
      helpers.assert_contains(pf_new.blockers, "referenced_by_open_pr")

      pr_gh.set_runner(fx.make_gh_router({
        pr = { state = "UNKNOWN", headRefOid = "__OMIT__" },
        on_branch_info = function()
          return { ok = false, code = 1, stderr = "HTTP 500" }
        end,
      }).gh_runner)
      local pf_unk = pr_preflight.inspect_delete_remote_branch(env.ws.id, { branch = "feat/other" })
      helpers.assert_contains(pf_unk.blockers, "pr_branch_mismatch")
      helpers.assert_contains(pf_unk.unknowns, "pr_state_unknown")
      helpers.assert_contains(pf_unk.unknowns, "branch_protection_unknown")
      helpers.assert_contains(pf_unk.unknowns, "remote_sha_unknown")

      pr_gh.set_runner(
        fx.make_gh_router({ pr = { state = "MERGED" }, remote_branch_sha = fx.SHA_A }).gh_runner
      )
      local pf_ok = pr_preflight.inspect_delete_remote_branch(env.ws.id)
      helpers.assert_eq(pf_ok.ok, true)
      helpers.assert_eq(pf_ok.source_repo, "pide-test/demo")
      helpers.assert_eq(pf_ok.target_ref, "refs/heads/feat/demo")
    end)
  end
)

suite.test(
  "inspect_merge covers missing local/PR head SHA, PR non-open states, and missing PR number",
  function()
    fx.with_unit_env({ head_sha = false }, function(env)
      pr_gh.set_runner(fx.make_gh_router({ pr = { state = "MERGED" } }).gh_runner)
      local pf1 = pr_preflight.inspect_merge(env.ws.id)
      helpers.assert_contains(pf1.blockers, "pr_already_merged")
      helpers.assert_contains(pf1.blockers, "no_head_commit")

      env.state.head_sha = fx.SHA_A
      pr_gh.set_runner(fx.make_gh_router({
        pr = { number = "__OMIT__", url = "__OMIT__", state = "CLOSED", headRefOid = "__OMIT__" },
      }).gh_runner)
      local pf2 = pr_preflight.inspect_merge(env.ws.id)
      helpers.assert_contains(pf2.unknowns, "pr_number_unknown")
      helpers.assert_contains(pf2.unknowns, "remote_head_unknown")
      helpers.assert_contains(pf2.unknowns, "remote_review_threads_unknown")
    end)
  end
)

suite.test("inspect_reopen covers not_git_repo and branch mismatch", function()
  fx.with_unit_env({
    git_raw = function(_, args)
      if args[1] == "rev-parse" and args[2] == "--is-inside-work-tree" then
        return { ok = false, code = 128, stdout = "", stderr = "" }
      end
      return { ok = false, code = 1, stdout = "", stderr = "" }
    end,
  }, function(env)
    helpers.assert_contains(pr_preflight.inspect_reopen(env.ws.id).blockers, "not_git_repo")
  end)

  fx.with_unit_env({}, function(env)
    pr_gh.set_runner(fx.make_gh_router({
      pr = { state = "CLOSED", headRefName = "feat/other" },
    }).gh_runner)
    helpers.assert_contains(pr_preflight.inspect_reopen(env.ws.id).blockers, "pr_branch_mismatch")
  end)
end)

suite.test("inspect_delete_remote_branch covers missing ref and default branch guards", function()
  fx.with_unit_env({ branch = false }, function(env)
    pr_gh.set_runner(fx.make_gh_router({
      pr = { state = "MERGED", headRefName = "__OMIT__" },
    }).gh_runner)
    helpers.assert_contains(
      pr_preflight.inspect_delete_remote_branch(env.ws.id, { pr_number = 42 }).unknowns,
      "source_branch_unknown"
    )
  end)

  fx.with_unit_env({}, function(env)
    pr_gh.set_runner(fx.make_gh_router({
      pr = { number = 42, state = "MERGED", headRefName = "main", headRefOid = "__OMIT__" },
      remote_branch_sha = fx.SHA_A,
      on_pr_list = function(_, args)
        local body = fx.flag_value(args, "--head")
            and vim.json.encode({ { number = 42, state = "OPEN", headRefName = "main" } })
          or "[]"
        return { ok = true, code = 0, stdout = body }
      end,
    }).gh_runner)
    local pf1 = pr_preflight.inspect_delete_remote_branch(env.ws.id, { branch = "main" })
    helpers.assert_contains(pf1.blockers, "default_branch")
    helpers.assert_contains(pf1.unknowns, "pr_head_sha_unknown")
    helpers.assert_contains(pf1.blockers, "open_pr_branch")
  end)

  fx.with_unit_env({ branch = "develop", remote_default_branch = "develop" }, function(env)
    pr_gh.set_runner(fx.make_gh_router({
      default_branch = "develop",
      pr = { state = "MERGED", headRefName = "develop", baseRefName = "release" },
      remote_branch_sha = fx.SHA_A,
    }).gh_runner)
    local pf_dev = pr_preflight.inspect_delete_remote_branch(env.ws.id)
    helpers.assert_eq(pf_dev.ok, false)
    helpers.assert_contains(pf_dev.blockers, "default_branch")
  end)
end)

suite.test(
  "inspect_delete_remote_branch covers missing remote ref and base PR list error",
  function()
    fx.with_unit_env({}, function(env)
      pr_gh.set_remote_head_runner(function()
        return { ok = true, code = 0, stdout = "", stderr = "" }
      end)
      pr_gh.set_runner(fx.make_gh_router({
        pr = { state = "MERGED" },
        on_pr_list = function(_, args)
          if fx.flag_value(args, "--base") then
            return { ok = false, code = 1, stderr = "base list err" }
          end
          return { ok = true, code = 0, stdout = "[]" }
        end,
      }).gh_runner)
      local pf = pr_preflight.inspect_delete_remote_branch(env.ws.id)
      helpers.assert_contains(pf.blockers, "remote_branch_not_found")
      helpers.assert_contains(pf.unknowns, "open_pr_check_failed")
    end)
  end
)

suite.run()
