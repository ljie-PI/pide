local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

local function buf_text(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

local function has_item(list, value)
  for _, item in ipairs(list or {}) do
    if item == value then
      return true
    end
  end
  return false
end

local function has_flag(args, flag)
  for _, item in ipairs(args or {}) do
    if item == flag then
      return true
    end
  end
  return false
end

local function flag_value(args, flag)
  for i = 1, #(args or {}) - 1 do
    if args[i] == flag then
      return args[i + 1]
    end
  end
  return nil
end

local function feed_normal(keys)
  local term = vim.api.nvim_replace_termcodes(keys, true, false, true)
  vim.api.nvim_feedkeys(term, "xt", false)
end

local function pick_line_matching(picker, needle)
  local lines = vim.api.nvim_buf_get_lines(picker.buf, 0, -1, false)
  for i, line in ipairs(lines) do
    if line:find(needle, 1, true) then
      vim.api.nvim_win_set_cursor(picker.win, { i, 0 })
      picker.confirm()
      return
    end
  end
  error("picker line not found: " .. needle)
end

local function commit_file(repo, filename, lines, message)
  local full = repo .. "/" .. filename
  vim.fn.mkdir(vim.fn.fnamemodify(full, ":h"), "p")
  vim.fn.writefile(lines, full)
  helpers.git(repo, "add", filename)
  helpers.git(repo, "commit", "-m", message)
  return helpers.git(repo, "rev-parse", "HEAD")
end

local function make_pr_payload(overrides)
  local base = {
    number = 42,
    url = "https://github.com/pide-test/demo/pull/42",
    title = "Deliver feature",
    body = "PR description",
    state = "OPEN",
    isDraft = false,
    reviewDecision = "APPROVED",
    mergeable = "MERGEABLE",
    mergeStateStatus = "CLEAN",
    headRefName = "feat/delivery",
    headRefOid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    headRepository = { name = "demo" },
    headRepositoryOwner = { login = "pide-test" },
    isCrossRepository = false,
    baseRefName = "main",
    baseRefOid = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
    mergedAt = vim.NIL,
    closedAt = vim.NIL,
    updatedAt = "2026-04-01T10:00:00Z",
    additions = 48,
    deletions = 12,
    changedFiles = 3,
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
    autoMergeRequest = vim.NIL,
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

local function make_threads_graphql(threads, opts)
  opts = opts or {}
  local payload = {
    data = {
      repository = {
        pullRequest = {
          number = opts.number or 42,
          url = opts.url or "https://github.com/pide-test/demo/pull/42",
          baseRefOid = opts.base_sha or "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
          reviewThreads = {
            pageInfo = { hasNextPage = opts.has_next_page == true, endCursor = vim.NIL },
            nodes = threads or {},
          },
        },
      },
    },
  }
  if opts.errors then
    payload.errors = opts.errors
  end
  return vim.json.encode(payload)
end

local function make_review_thread(id, is_resolved)
  return {
    id = id,
    isResolved = is_resolved,
    isOutdated = false,
    path = "feature.lua",
    line = 1,
    originalLine = 1,
    startLine = vim.NIL,
    originalStartLine = vim.NIL,
    diffSide = "RIGHT",
    comments = {
      pageInfo = { hasNextPage = false, endCursor = vim.NIL },
      nodes = {
        {
          id = id .. "-c1",
          databaseId = 101,
          body = "Please verify edge case",
          url = "https://github.com/pide-test/demo/pull/42#discussion_r101",
          path = "feature.lua",
          line = 1,
          originalLine = 1,
          startLine = vim.NIL,
          originalStartLine = vim.NIL,
          diffHunk = "@@ -1 +1 @@",
          outdated = false,
          commit = { oid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" },
          originalCommit = { oid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" },
          author = { login = "reviewer" },
          replyTo = vim.NIL,
          createdAt = "2026-04-01T10:00:00Z",
          updatedAt = "2026-04-01T10:00:00Z",
        },
      },
    },
  }
end

local function setup_feature_branch(ctx, branch)
  helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
  helpers.git(ctx.repo, "checkout", "-b", branch or "feat/delivery")
  return commit_file(ctx.repo, "feature.lua", { "return 1" }, "feat: initial")
end

local function make_mock_github(cfg)
  cfg = cfg or {}
  local calls = {
    view = 0,
    checks = 0,
    graphql = 0,
    ready = {},
    merge = {},
    reopen = {},
    repo_view = 0,
    branch_info = 0,
    pr_list = 0,
    delete_branch = {},
  }

  local function gh_runner(args, opts)
    if args[1] == "pr" and args[2] == "view" then
      calls.view = calls.view + 1
      if type(cfg.on_view) == "function" then
        return cfg.on_view(calls.view, args, opts)
      end
      return {
        ok = true,
        code = 0,
        stdout = make_pr_payload(cfg.pr),
        stderr = "",
      }
    end
    if args[1] == "pr" and args[2] == "checks" then
      calls.checks = calls.checks + 1
      if type(cfg.on_checks) == "function" then
        return cfg.on_checks(calls.checks, args, opts)
      end
      return { ok = false, code = 1, stdout = "", stderr = "checks unavailable" }
    end
    if args[1] == "api" and args[2] == "graphql" then
      calls.graphql = calls.graphql + 1
      if type(cfg.on_graphql) == "function" then
        return cfg.on_graphql(calls.graphql, args, opts)
      end
      return {
        ok = true,
        code = 0,
        stdout = make_threads_graphql(cfg.threads or {}, cfg.threads_opts),
        stderr = "",
      }
    end
    if args[1] == "pr" and args[2] == "ready" then
      table.insert(calls.ready, { args = vim.list_slice(args), opts = opts })
      if type(cfg.on_ready) == "function" then
        return cfg.on_ready(#calls.ready, args, opts)
      end
      return { ok = true, code = 0, stdout = "Pull request #42 is marked as ready", stderr = "" }
    end
    if args[1] == "pr" and args[2] == "merge" then
      table.insert(calls.merge, { args = vim.list_slice(args), opts = opts })
      if type(cfg.on_merge) == "function" then
        return cfg.on_merge(#calls.merge, args, opts)
      end
      return { ok = true, code = 0, stdout = "Merged pull request #42", stderr = "" }
    end
    if args[1] == "pr" and args[2] == "reopen" then
      table.insert(calls.reopen, { args = vim.list_slice(args), opts = opts })
      if type(cfg.on_reopen) == "function" then
        return cfg.on_reopen(#calls.reopen, args, opts)
      end
      return { ok = true, code = 0, stdout = "Reopened pull request #42", stderr = "" }
    end
    if args[1] == "repo" and args[2] == "view" then
      calls.repo_view = calls.repo_view + 1
      if type(cfg.on_repo_view) == "function" then
        return cfg.on_repo_view(calls.repo_view, args, opts)
      end
      return {
        ok = true,
        code = 0,
        stdout = vim.json.encode({
          nameWithOwner = cfg.repo_name or "pide-test/demo",
          defaultBranchRef = { name = cfg.default_branch or "main" },
          url = "https://github.com/" .. (cfg.repo_name or "pide-test/demo"),
        }),
        stderr = "",
      }
    end
    if args[1] == "api" and type(args[2]) == "string" and args[2]:find("/branches/", 1, true) then
      calls.branch_info = calls.branch_info + 1
      if type(cfg.on_branch_info) == "function" then
        return cfg.on_branch_info(calls.branch_info, args, opts)
      end
      local sha = cfg.remote_branch_sha or (cfg.pr and cfg.pr.headRefOid)
      return {
        ok = true,
        code = 0,
        stdout = vim.json.encode({
          name = cfg.branch_name or "feat/delivery",
          protected = cfg.branch_protected == true,
          commit = { sha = sha },
        }),
        stderr = "",
      }
    end
    if args[1] == "pr" and args[2] == "list" then
      calls.pr_list = calls.pr_list + 1
      if type(cfg.on_pr_list) == "function" then
        return cfg.on_pr_list(calls.pr_list, args, opts)
      end
      return { ok = true, code = 0, stdout = vim.json.encode(cfg.open_prs or {}), stderr = "" }
    end
    return {
      ok = false,
      code = 1,
      stdout = "",
      stderr = "unexpected gh args: " .. table.concat(args, " "),
    }
  end

  local function delete_runner(args, opts)
    table.insert(calls.delete_branch, { args = vim.list_slice(args), opts = opts })
    if type(cfg.on_delete_branch) == "function" then
      return cfg.on_delete_branch(#calls.delete_branch, args, opts)
    end
    return { ok = true, code = 0, stdout = "", stderr = "" }
  end

  return {
    calls = calls,
    gh_runner = gh_runner,
    delete_runner = delete_runner,
  }
end

test(
  "command, menu, and PR panel R/M/o/B actions wire delivery flows with Cancel default",
  function()
    helpers.with_workspace({ prefix = "pr-del-wire" }, function(ctx)
      local menus = require("pide.menus")
      local pr = require("pide.pr")
      local ui = require("pide.ui")

      local cmds = vim.api.nvim_get_commands({})
      assert(cmds.PidePrMerge ~= nil, ":PidePrMerge must be registered")

      local by_id = {}
      for _, item in ipairs(menus.list_items({})) do
        by_id[item.id] = item
      end
      assert(by_id.pr_merge ~= nil, "pr_merge menu item must be registered")

      local head_sha = setup_feature_branch(ctx, "feat/delivery")
      local state_pr = { state = "OPEN", isDraft = true, headRefOid = head_sha }
      local mock = make_mock_github({
        on_view = function()
          return { ok = true, code = 0, stdout = make_pr_payload(state_pr), stderr = "" }
        end,
        pr = state_pr,
        remote_branch_sha = head_sha,
      })
      pr.set_gh_runner(mock.gh_runner)
      pr.set_delete_branch_runner(mock.delete_runner)

      pr.refresh_status(ctx.ws.id, { force = true })
      local panel = assert(pr.open_status_panel(ctx.ws.id))
      local draft_text = buf_text(panel.buf)
      assert(draft_text:find("[R] Mark PR ready for review — available", 1, true), draft_text)
      assert(
        draft_text:find("[M] Merge PR (checklist & method) — unavailable", 1, true),
        draft_text
      )
      assert(draft_text:find("[o] Reopen closed PR — unavailable", 1, true), draft_text)
      assert(draft_text:find("[B] Delete remote branch — unavailable", 1, true), draft_text)

      -- Pressing R opens confirmation picker whose default selection is Cancel (0 writes).
      vim.api.nvim_set_current_win(panel.win)
      feed_normal("R")
      local floats = ui.floats.active_floats()
      assert(#floats > 0, "R must open Mark Ready picker")
      floats[#floats].confirm()
      assert(#mock.calls.ready == 0, "Cancel default must execute 0 ready writes")

      -- Ready OPEN PR enables M.
      state_pr = { state = "OPEN", isDraft = false, headRefOid = head_sha }
      pr.refresh_status(ctx.ws.id, { force = true })
      helpers.wait_for(function()
        return buf_text(panel.buf):find("[M] Merge PR (checklist & method) — available", 1, true)
          ~= nil
      end, 500, "panel must refresh to show Merge PR available")
      vim.api.nvim_set_current_win(panel.win)
      feed_normal("M")
      floats = ui.floats.active_floats()
      assert(#floats > 0, "M must open Merge checklist picker")
      floats[#floats].confirm()
      assert(#mock.calls.merge == 0, "Cancel default must execute 0 merge writes")

      -- CLOSED PR enables o and B.
      state_pr = { state = "CLOSED", isDraft = false, headRefOid = head_sha }
      pr.refresh_status(ctx.ws.id, { force = true })
      helpers.wait_for(function()
        local txt = buf_text(panel.buf)
        return txt:find("[o] Reopen closed PR — available", 1, true) ~= nil
          and txt:find("[B] Delete remote branch — available", 1, true) ~= nil
      end, 500, "panel must refresh to show Reopen and Delete Remote Branch available")
      vim.api.nvim_set_current_win(panel.win)
      feed_normal("o")
      floats = ui.floats.active_floats()
      assert(#floats > 0, "o must open Reopen picker")
      floats[#floats].confirm()
      assert(#mock.calls.reopen == 0, "Cancel default must execute 0 reopen writes")

      vim.api.nvim_set_current_win(panel.win)
      feed_normal("B")
      floats = ui.floats.active_floats()
      assert(#floats > 0, "B must open Delete Remote Branch picker")
      local del_text = buf_text(floats[#floats].buf)
      assert(del_text:find("Source Repo: pide-test/demo", 1, true), del_text)
      assert(del_text:find("Remote: origin", 1, true), del_text)
      assert(del_text:find("Full Ref: refs/heads/feat/delivery", 1, true), del_text)
      assert(del_text:find("Current Remote SHA: " .. head_sha, 1, true), del_text)
      floats[#floats].confirm()
      assert(#mock.calls.delete_branch == 0, "Cancel default must execute 0 branch deletes")
    end)
  end
)

local function setup_managed_branch(ctx, prefix)
  local workspace = require("pide.workspace")
  helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
  local wt_base = ctx.track_path(helpers.make_external_temp_dir(prefix))
  local managed = assert(workspace.create_managed({
    source_root = ctx.repo,
    branch = "feat/delivery",
    name = "Managed feat/delivery",
    base_ref = "main",
    worktree_base = wt_base,
    silent = true,
  }))
  local head_sha = commit_file(managed.root, "feature.lua", { "return 1" }, "feat: managed")
  return managed, head_sha
end

test("merge preflight blocks dirty working tree despite green CI", function()
  helpers.with_workspace({ prefix = "pr-del-dirty" }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx, "feat/delivery")
    local mock = make_mock_github({ pr = { headRefOid = head_sha } })
    pr.set_gh_runner(mock.gh_runner)

    vim.fn.writefile({ "return 2" }, ctx.repo .. "/feature.lua")
    local pf = pr.inspect_merge(ctx.ws.id)
    assert(not pf.ok and has_item(pf.blockers, "dirty_tree"), "dirty tree must block merge")

    local snap = pr.build_merge_confirmation(pf, "squash")
    local res =
      pr.execute_merge(ctx.ws.id, { authorized = true, method = "squash", confirmation = snap })
    assert(res.outcome == "preflight_blocked" and #mock.calls.merge == 0)
  end)
end)

test("merge preflight blocks unpushed local commits despite green CI", function()
  helpers.with_workspace({ prefix = "pr-del-unpushed" }, function(ctx)
    local pr = require("pide.pr")
    local pushed_sha = setup_feature_branch(ctx, "feat/delivery")
    local mock = make_mock_github({ pr = { headRefOid = pushed_sha } })
    pr.set_gh_runner(mock.gh_runner)

    commit_file(ctx.repo, "unpushed.lua", { "return 3" }, "feat: local only")
    local pf = pr.inspect_merge(ctx.ws.id)
    assert(
      not pf.ok and has_item(pf.blockers, "head_sha_mismatch"),
      "unpushed local commit must block merge"
    )
    assert(#mock.calls.merge == 0)
  end)
end)

test(
  "merge allows stale local upstream tracking ref when local HEAD matches PR and remote head",
  function()
    helpers.with_workspace({ prefix = "pr-del-stale-up" }, function(ctx)
      local pr = require("pide.pr")
      local first_sha = setup_feature_branch(ctx, "feat/delivery")
      helpers.git(ctx.repo, "update-ref", "refs/remotes/origin/feat/delivery", first_sha)
      helpers.git(ctx.repo, "branch", "--set-upstream-to=origin/feat/delivery", "feat/delivery")

      local latest_sha = commit_file(ctx.repo, "pushed.lua", { "return 2" }, "feat: pushed commit")
      local mock = make_mock_github({ pr = { headRefOid = latest_sha } })
      pr.set_gh_runner(mock.gh_runner)
      pr.set_remote_head_runner(function()
        return {
          ok = true,
          code = 0,
          stdout = latest_sha .. "\trefs/heads/feat/delivery\n",
          stderr = "",
        }
      end)

      local pf_ok = pr.inspect_merge(ctx.ws.id)
      assert(
        pf_ok.ok == true,
        "stale local upstream ref must not block when local, PR, and remote heads match"
      )

      local mock_behind = make_mock_github({ pr = { headRefOid = first_sha } })
      pr.set_gh_runner(mock_behind.gh_runner)
      local pf_unpushed = pr.inspect_merge(ctx.ws.id)
      assert(
        not pf_unpushed.ok and has_item(pf_unpushed.blockers, "unpushed_commits"),
        "unpushed commits ahead of upstream must classify head mismatch as unpushed_commits"
      )
    end)
  end
)

test("merge preflight blocks conflicting and unknown mergeability", function()
  helpers.with_workspace({ prefix = "pr-del-mergeable" }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx, "feat/delivery")

    local mock_conflict = make_mock_github({
      pr = { headRefOid = head_sha, mergeable = "CONFLICTING", mergeStateStatus = "DIRTY" },
    })
    pr.set_gh_runner(mock_conflict.gh_runner)
    local pf_conflict = pr.inspect_merge(ctx.ws.id)
    assert(not pf_conflict.ok and has_item(pf_conflict.blockers, "merge_conflicts"))

    local mock_unk = make_mock_github({
      pr = { headRefOid = head_sha, mergeable = "UNKNOWN", mergeStateStatus = "UNKNOWN" },
    })
    pr.set_gh_runner(mock_unk.gh_runner)
    local pf_unk = pr.inspect_merge(ctx.ws.id)
    assert(not pf_unk.ok and has_item(pf_unk.unknowns, "mergeability_unknown"))
    assert(#mock_conflict.calls.merge == 0 and #mock_unk.calls.merge == 0)
  end)
end)

test("merge preflight blocks draft PR despite green CI", function()
  helpers.with_workspace({ prefix = "pr-del-draft" }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx, "feat/delivery")

    local mock = make_mock_github({ pr = { headRefOid = head_sha, isDraft = true } })
    pr.set_gh_runner(mock.gh_runner)
    local pf = pr.inspect_merge(ctx.ws.id)
    assert(not pf.ok and has_item(pf.blockers, "pr_is_draft"))
    assert(#mock.calls.merge == 0)
  end)
end)

test("merge preflight blocks review changes requested and review required", function()
  helpers.with_workspace({ prefix = "pr-del-review" }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx, "feat/delivery")

    local mock_cr = make_mock_github({
      pr = { headRefOid = head_sha, reviewDecision = "CHANGES_REQUESTED" },
    })
    pr.set_gh_runner(mock_cr.gh_runner)
    local pf_cr = pr.inspect_merge(ctx.ws.id)
    assert(not pf_cr.ok and has_item(pf_cr.blockers, "review_changes_requested"))

    local mock_rr = make_mock_github({
      pr = {
        headRefOid = head_sha,
        reviewDecision = "REVIEW_REQUIRED",
        mergeStateStatus = "BLOCKED",
      },
    })
    pr.set_gh_runner(mock_rr.gh_runner)
    local pf_rr = pr.inspect_merge(ctx.ws.id)
    assert(not pf_rr.ok and has_item(pf_rr.blockers, "review_required"))
  end)
end)

test("merge preflight fails closed when checks status is unknown", function()
  helpers.with_workspace({ prefix = "pr-del-checks" }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx, "feat/delivery")

    local mock = make_mock_github({
      pr = { headRefOid = head_sha, statusCheckRollup = "__OMIT__" },
    })
    pr.set_gh_runner(mock.gh_runner)
    local pf = pr.inspect_merge(ctx.ws.id)
    assert(not pf.ok and has_item(pf.unknowns, "checks_unknown"))
    assert(#mock.calls.merge == 0)
  end)
end)

test(
  "merge preflight blocks unresolved local comments and unresolved or unknown remote threads",
  function()
    helpers.with_workspace({ prefix = "pr-del-comments" }, function(ctx)
      local comments = require("pide.comments")
      local pr = require("pide.pr")
      local head_sha = setup_feature_branch(ctx, "feat/delivery")

      local mock_remote = make_mock_github({
        pr = { headRefOid = head_sha },
        threads = { make_review_thread("RT_1", false) },
      })
      pr.set_gh_runner(mock_remote.gh_runner)
      local pf_remote = pr.inspect_merge(ctx.ws.id)
      assert(not pf_remote.ok and has_item(pf_remote.blockers, "unresolved_remote_threads"))
      assert(pf_remote.diff_stats.changed_files == 3 and pf_remote.diff_stats.additions == 48)

      local mock_partial = make_mock_github({
        pr = { headRefOid = head_sha },
        threads = { make_review_thread("RT_2", vim.NIL) },
      })
      pr.set_gh_runner(mock_partial.gh_runner)
      local pf_partial = pr.inspect_merge(ctx.ws.id)
      assert(not pf_partial.ok and has_item(pf_partial.unknowns, "remote_review_threads_unknown"))

      local mock_clean_remote = make_mock_github({
        pr = { headRefOid = head_sha },
        threads = { make_review_thread("RT_3", true) },
      })
      pr.set_gh_runner(mock_clean_remote.gh_runner)
      local created = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "feature.lua",
        start_line = 1,
        end_line = 1,
        text = "Unresolved local note",
      }))
      local pf_local = pr.inspect_merge(ctx.ws.id)
      assert(not pf_local.ok and has_item(pf_local.blockers, "unresolved_local_comments"))

      assert(comments.dismiss(created.id, ctx.ws.id))
      local pf_ok = pr.inspect_merge(ctx.ws.id)
      assert(
        pf_ok.ok == true,
        "merge preflight should pass once local and remote comments are resolved"
      )
      assert(#mock_remote.calls.merge == 0 and #mock_clean_remote.calls.merge == 0)
    end)
  end
)

test("merge rejects unauthorized calls without invoking gh", function()
  helpers.with_workspace({ prefix = "pr-del-unauth" }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx, "feat/delivery")
    local mock = make_mock_github({ pr = { headRefOid = head_sha } })
    pr.set_gh_runner(mock.gh_runner)

    local res, err = pr.execute_merge(ctx.ws.id, { method = "squash", authorized = false })
    assert(res.outcome == "unauthorized" and err == "pr_submit_unauthorized")
    assert(#mock.calls.merge == 0)
  end)
end)

test("merge rejects head SHA drift between preview and execution", function()
  helpers.with_workspace({ prefix = "pr-del-drift" }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx, "feat/delivery")
    local live_pr_sha = head_sha
    local mock = make_mock_github({
      on_view = function()
        return {
          ok = true,
          code = 0,
          stdout = make_pr_payload({ headRefOid = live_pr_sha }),
          stderr = "",
        }
      end,
    })
    pr.set_gh_runner(mock.gh_runner)

    local pf = pr.inspect_merge(ctx.ws.id)
    assert(pf.ok == true)
    local snap = pr.build_merge_confirmation(pf, "squash")
    live_pr_sha = "cccccccccccccccccccccccccccccccccccccccc"
    local drift_res = pr.execute_merge(ctx.ws.id, {
      authorized = true,
      method = "squash",
      confirmation = snap,
    })
    assert(drift_res.outcome == "confirmation_mismatch" and #mock.calls.merge == 0)
  end)
end)

test("merge confirmation cannot be reused for delete_remote_branch", function()
  helpers.with_workspace({ prefix = "pr-del-crossop" }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx, "feat/delivery")
    local mock = make_mock_github({ pr = { headRefOid = head_sha } })
    pr.set_gh_runner(mock.gh_runner)
    pr.set_delete_branch_runner(mock.delete_runner)

    local pf = pr.inspect_merge(ctx.ws.id)
    local merge_snap = pr.build_merge_confirmation(pf, "rebase")
    local cross_res = pr.execute_delete_remote_branch(ctx.ws.id, {
      authorized = true,
      confirmation = merge_snap,
    })
    assert(cross_res.outcome == "confirmation_mismatch" and #mock.calls.delete_branch == 0)
  end)
end)

test("merge enforces single-use confirmation and exact gh merge flags", function()
  helpers.with_workspace({ prefix = "pr-del-replay" }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx, "feat/delivery")
    local merged_flag = false
    local mock = make_mock_github({
      on_view = function()
        return {
          ok = true,
          code = 0,
          stdout = make_pr_payload({
            headRefOid = head_sha,
            state = merged_flag and "MERGED" or "OPEN",
            mergedAt = merged_flag and "2026-04-01T11:00:00Z" or vim.NIL,
          }),
          stderr = "",
        }
      end,
      on_merge = function()
        merged_flag = true
        return { ok = true, code = 0, stdout = "Merged #42", stderr = "" }
      end,
    })
    pr.set_gh_runner(mock.gh_runner)
    pr.set_delete_branch_runner(mock.delete_runner)

    local picker_run = assert(pr.merge(ctx.ws.id, { silent = true }))
    pick_line_matching(picker_run.picker, "Authorize squash merge")
    assert(#mock.calls.merge == 1, "first confirmation must execute exactly 1 merge")

    local replay_res = pr.execute_merge(ctx.ws.id, {
      authorized = true,
      method = "squash",
      confirmation = picker_run.confirmations.squash,
    })
    assert(replay_res.outcome == "confirmation_invalidated" and #mock.calls.merge == 1)

    local m_args = mock.calls.merge[1].args
    assert(m_args[1] == "pr" and m_args[2] == "merge" and m_args[3] == "42")
    assert(flag_value(m_args, "--repo") == "pide-test/demo")
    assert(flag_value(m_args, "--match-head-commit") == head_sha)
    assert(has_flag(m_args, "--squash"))
    assert(not has_flag(m_args, "--admin"), "must never bypass repository protection with --admin")
    assert(
      not has_flag(m_args, "--delete-branch") and not has_flag(m_args, "-d"),
      "must never auto-delete branch on merge"
    )
    assert(#mock.calls.delete_branch == 0, "merge must never invoke delete branch runner")
    assert(pr.is_watching(ctx.ws.id) == false, "merge must never start Watch automatically")
  end)
end)

test("merge reports accepted without settling when remote PR remains OPEN", function()
  helpers.with_workspace({ prefix = "pr-del-accepted" }, function(ctx)
    local pr = require("pide.pr")
    local workspace = require("pide.workspace")
    local managed, head_sha = setup_managed_branch(ctx, "pr-del-accepted-wt")

    local mock = make_mock_github({ pr = { headRefOid = head_sha, state = "OPEN" } })
    pr.set_gh_runner(mock.gh_runner)
    local pf = pr.inspect_merge(managed.id)
    local res = pr.execute_merge(managed.id, {
      authorized = true,
      method = "merge",
      confirmation = pr.build_merge_confirmation(pf, "merge"),
    })
    assert(res.outcome == "accepted" and res.merged == false and res.accepted == true)
    assert(#mock.calls.merge == 1 and mock.calls.view == 3)
    assert(workspace.get(managed.id).settled == false, "accepted merge must not settle workspace")
    assert(pr.is_watching(managed.id) == false)
  end)
end)

test("merge reports queued without settling when PR enters merge queue", function()
  helpers.with_workspace({ prefix = "pr-del-queued" }, function(ctx)
    local pr = require("pide.pr")
    local workspace = require("pide.workspace")
    local managed, head_sha = setup_managed_branch(ctx, "pr-del-queued-wt")

    local mock = make_mock_github({
      pr = {
        headRefOid = head_sha,
        state = "OPEN",
        autoMergeRequest = { enabledAt = "2026-04-01T11:00:00Z" },
      },
      on_merge = function()
        return {
          ok = true,
          code = 0,
          stdout = "Pull request #42 added to the merge queue",
          stderr = "",
        }
      end,
    })
    pr.set_gh_runner(mock.gh_runner)
    local pf = pr.inspect_merge(managed.id)
    local res = pr.execute_merge(managed.id, {
      authorized = true,
      method = "squash",
      confirmation = pr.build_merge_confirmation(pf, "squash"),
    })
    assert(res.outcome == "queued" and res.merged == false and res.queued == true)
    assert(#mock.calls.merge == 1)
    assert(workspace.get(managed.id).settled == false, "queued merge must not settle workspace")
  end)
end)

test("merge reads back state without retrying on unknown timeout outcome", function()
  helpers.with_workspace({ prefix = "pr-del-unknown" }, function(ctx)
    local pr = require("pide.pr")
    local workspace = require("pide.workspace")
    local managed, head_sha = setup_managed_branch(ctx, "pr-del-unknown-wt")

    local view_n = 0
    local mock = make_mock_github({
      on_view = function()
        view_n = view_n + 1
        return {
          ok = true,
          code = 0,
          stdout = make_pr_payload({ headRefOid = head_sha, state = "OPEN" }),
          stderr = "",
        }
      end,
      on_merge = function()
        return { ok = false, code = -1, timed_out = true, error = "gh timed out" }
      end,
    })
    pr.set_gh_runner(mock.gh_runner)
    local pf = pr.inspect_merge(managed.id)
    local res = pr.execute_merge(managed.id, {
      authorized = true,
      method = "rebase",
      confirmation = pr.build_merge_confirmation(pf, "rebase"),
    })
    assert(res.outcome == "unknown" and res.rechecked == true and res.retried_write == false)
    assert(#mock.calls.merge == 1, "unknown outcome must never retry gh pr merge")
    assert(view_n == 3, "must perform preflight view + post-op readback view")
    assert(workspace.get(managed.id).settled == false, "unknown merge must not settle workspace")
  end)
end)

test("merge settles Managed workspace only on verified MERGED readback", function()
  helpers.with_workspace({ prefix = "pr-del-merged" }, function(ctx)
    local pr = require("pide.pr")
    local workspace = require("pide.workspace")
    local managed, head_sha = setup_managed_branch(ctx, "pr-del-merged-wt")

    local is_merged = false
    local mock = make_mock_github({
      on_view = function()
        return {
          ok = true,
          code = 0,
          stdout = make_pr_payload({
            headRefOid = head_sha,
            state = is_merged and "MERGED" or "OPEN",
            mergedAt = is_merged and "2026-04-01T12:00:00Z" or vim.NIL,
          }),
          stderr = "",
        }
      end,
      on_merge = function()
        is_merged = true
        return { ok = true, code = 0, stdout = "Merged pull request #42", stderr = "" }
      end,
    })
    pr.set_gh_runner(mock.gh_runner)
    local pf = pr.inspect_merge(managed.id)
    local res = pr.execute_merge(managed.id, {
      authorized = true,
      method = "squash",
      confirmation = pr.build_merge_confirmation(pf, "squash"),
    })
    assert(res.outcome == "merged" and res.verified == true and res.merged == true)
    assert(#mock.calls.merge == 1 and pr.is_watching(managed.id) == false)
    assert(
      workspace.get(managed.id).settled == true,
      "verified MERGED re-read must settle Managed workspace"
    )
    assert(workspace.get(managed.id).settled_reason == "pr_merged")
  end)
end)

test("mark_ready verifies draft to ready transition and rejects non-draft or closed PRs", function()
  helpers.with_workspace({ prefix = "pr-del-ready" }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx, "feat/delivery")

    -- Non-draft OPEN PR is rejected
    local mock_nondraft = make_mock_github({
      pr = { headRefOid = head_sha, state = "OPEN", isDraft = false },
    })
    pr.set_gh_runner(mock_nondraft.gh_runner)
    local pf_nd = pr.inspect_mark_ready(ctx.ws.id)
    assert(not pf_nd.ok and has_item(pf_nd.blockers, "pr_not_draft"))

    -- Closed PR is rejected
    local mock_closed = make_mock_github({
      pr = { headRefOid = head_sha, state = "CLOSED", isDraft = true },
    })
    pr.set_gh_runner(mock_closed.gh_runner)
    local pf_cl = pr.inspect_mark_ready(ctx.ws.id)
    assert(not pf_cl.ok and has_item(pf_cl.blockers, "pr_closed"))

    -- Open Draft PR transitions to isDraft == false and updates cache without starting Watch
    local is_draft = true
    local mock_draft = make_mock_github({
      on_view = function()
        return {
          ok = true,
          code = 0,
          stdout = make_pr_payload({ headRefOid = head_sha, state = "OPEN", isDraft = is_draft }),
          stderr = "",
        }
      end,
      on_ready = function()
        is_draft = false
        return { ok = true, code = 0, stdout = "Pull request #42 is marked as ready", stderr = "" }
      end,
    })
    pr.set_gh_runner(mock_draft.gh_runner)

    local pf_ready = pr.inspect_mark_ready(ctx.ws.id)
    assert(pf_ready.ok == true)
    local snap = pr.build_mark_ready_confirmation(pf_ready)
    local res = pr.execute_mark_ready(ctx.ws.id, { authorized = true, confirmation = snap })
    assert(res.outcome == "ready" and res.verified == true)
    assert(#mock_draft.calls.ready == 1)
    assert(
      mock_draft.calls.ready[1].args[1] == "pr" and mock_draft.calls.ready[1].args[2] == "ready"
    )
    assert(mock_draft.calls.ready[1].args[3] == "42")
    assert(flag_value(mock_draft.calls.ready[1].args, "--repo") == "pide-test/demo")
    local cached = pr.get_cached_status(ctx.ws.id)
    assert(cached.pr and cached.pr.is_draft == false)
    assert(pr.is_watching(ctx.ws.id) == false)
  end)
end)

test("reopen verifies closed to open transition and rejects merged PRs", function()
  helpers.with_workspace({ prefix = "pr-del-reopen" }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx, "feat/delivery")

    -- Merged PR must never be treated as closed
    local mock_merged = make_mock_github({
      pr = { headRefOid = head_sha, state = "MERGED", mergedAt = "2026-04-01T12:00:00Z" },
    })
    pr.set_gh_runner(mock_merged.gh_runner)
    local pf_merged = pr.inspect_reopen(ctx.ws.id)
    assert(not pf_merged.ok and has_item(pf_merged.blockers, "pr_merged_not_reopenable"))
    local r_merged = pr.execute_reopen(ctx.ws.id, {
      authorized = true,
      confirmation = pr.build_reopen_confirmation(pf_merged),
    })
    assert(r_merged.outcome == "preflight_blocked" and #mock_merged.calls.reopen == 0)

    -- Closed PR with verified source branch reopens to OPEN
    local cur_state = "CLOSED"
    local mock_closed = make_mock_github({
      on_view = function()
        return {
          ok = true,
          code = 0,
          stdout = make_pr_payload({ headRefOid = head_sha, state = cur_state }),
          stderr = "",
        }
      end,
      on_reopen = function()
        cur_state = "OPEN"
        return { ok = true, code = 0, stdout = "Reopened #42", stderr = "" }
      end,
    })
    pr.set_gh_runner(mock_closed.gh_runner)
    pr.set_remote_head_runner(function()
      return {
        ok = true,
        code = 0,
        stdout = head_sha .. "\trefs/heads/feat/delivery\n",
        stderr = "",
      }
    end)

    local pf_closed = pr.inspect_reopen(ctx.ws.id)
    assert(pf_closed.ok == true)
    local res = pr.execute_reopen(ctx.ws.id, {
      authorized = true,
      confirmation = pr.build_reopen_confirmation(pf_closed),
    })
    assert(res.outcome == "reopened" and res.verified == true)
    assert(#mock_closed.calls.reopen == 1)
    assert(
      mock_closed.calls.reopen[1].args[1] == "pr"
        and mock_closed.calls.reopen[1].args[2] == "reopen"
    )
    assert(mock_closed.calls.reopen[1].args[3] == "42")
    assert(flag_value(mock_closed.calls.reopen[1].args, "--repo") == "pide-test/demo")
    local cached = pr.get_cached_status(ctx.ws.id)
    assert(cached.pr and cached.pr.state == "OPEN")
    assert(pr.is_watching(ctx.ws.id) == false)
  end)
end)

test("delete_remote_branch blocks open PR source branch", function()
  helpers.with_workspace({ prefix = "pr-del-br-open" }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx, "feat/delivery")
    local mock = make_mock_github({
      pr = { headRefOid = head_sha, state = "OPEN" },
      remote_branch_sha = head_sha,
    })
    pr.set_gh_runner(mock.gh_runner)
    pr.set_delete_branch_runner(mock.delete_runner)

    local pf = pr.inspect_delete_remote_branch(ctx.ws.id)
    assert(not pf.ok and has_item(pf.blockers, "open_pr_branch"))
    assert(#mock.calls.delete_branch == 0)
  end)
end)

test("delete_remote_branch blocks default branch", function()
  helpers.with_workspace({ prefix = "pr-del-br-default" }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx, "feat/delivery")
    local mock = make_mock_github({
      pr = { headRefOid = head_sha, headRefName = "main", state = "CLOSED" },
      remote_branch_sha = head_sha,
      branch_name = "main",
    })
    pr.set_gh_runner(mock.gh_runner)
    pr.set_delete_branch_runner(mock.delete_runner)

    local pf = pr.inspect_delete_remote_branch(ctx.ws.id, { branch = "main" })
    assert(not pf.ok and has_item(pf.blockers, "default_branch"))
    assert(#mock.calls.delete_branch == 0)
  end)
end)

test("delete_remote_branch blocks protected branch", function()
  helpers.with_workspace({ prefix = "pr-del-br-prot" }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx, "feat/delivery")
    local mock = make_mock_github({
      pr = { headRefOid = head_sha, state = "MERGED" },
      remote_branch_sha = head_sha,
      branch_protected = true,
    })
    pr.set_gh_runner(mock.gh_runner)
    pr.set_delete_branch_runner(mock.delete_runner)

    local pf = pr.inspect_delete_remote_branch(ctx.ws.id)
    assert(not pf.ok and has_item(pf.blockers, "protected_branch"))
    assert(#mock.calls.delete_branch == 0)
  end)
end)

test("delete_remote_branch blocks remote branch with new commits", function()
  helpers.with_workspace({ prefix = "pr-del-br-new" }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx, "feat/delivery")
    local mock = make_mock_github({
      pr = { headRefOid = head_sha, state = "MERGED" },
      remote_branch_sha = "dddddddddddddddddddddddddddddddddddddddd",
    })
    pr.set_gh_runner(mock.gh_runner)
    pr.set_delete_branch_runner(mock.delete_runner)

    local pf = pr.inspect_delete_remote_branch(ctx.ws.id)
    assert(not pf.ok and has_item(pf.blockers, "remote_branch_has_new_commits"))
    assert(#mock.calls.delete_branch == 0)
  end)
end)

test("delete_remote_branch blocks branch referenced by another open PR head", function()
  helpers.with_workspace({ prefix = "pr-del-br-headpr" }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx, "feat/delivery")
    local mock = make_mock_github({
      pr = { number = 42, headRefOid = head_sha, state = "CLOSED" },
      remote_branch_sha = head_sha,
      open_prs = {
        { number = 99, state = "OPEN", headRefName = "feat/delivery", headRefOid = head_sha },
      },
    })
    pr.set_gh_runner(mock.gh_runner)
    pr.set_delete_branch_runner(mock.delete_runner)

    local pf = pr.inspect_delete_remote_branch(ctx.ws.id)
    assert(not pf.ok and has_item(pf.blockers, "referenced_by_open_pr"))
    assert(#mock.calls.delete_branch == 0)
  end)
end)

test("delete_remote_branch blocks branch targeted by open stacked PR as base", function()
  helpers.with_workspace({ prefix = "pr-del-br-stack" }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx, "feat/delivery")
    local mock = make_mock_github({
      pr = { number = 42, headRefOid = head_sha, state = "MERGED" },
      remote_branch_sha = head_sha,
      on_pr_list = function(_, args)
        if flag_value(args, "--base") == "feat/delivery" then
          return {
            ok = true,
            code = 0,
            stdout = vim.json.encode({
              {
                number = 108,
                state = "OPEN",
                headRefName = "feat/stacked-child",
                baseRefName = "feat/delivery",
                headRefOid = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
              },
            }),
            stderr = "",
          }
        end
        return { ok = true, code = 0, stdout = "[]", stderr = "" }
      end,
    })
    pr.set_gh_runner(mock.gh_runner)
    pr.set_delete_branch_runner(mock.delete_runner)

    local pf = pr.inspect_delete_remote_branch(ctx.ws.id)
    assert(not pf.ok and has_item(pf.blockers, "referenced_by_open_pr"))
    assert(#mock.calls.delete_branch == 0)
  end)
end)

test("delete_remote_branch blocks fork branch with open PR in source_repo", function()
  helpers.with_workspace({ prefix = "pr-del-br-fork" }, function(ctx)
    local pr = require("pide.pr")
    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/fork-user/demo.git")
    helpers.git(ctx.repo, "checkout", "-b", "feat/delivery")
    local head_sha = commit_file(ctx.repo, "feature.lua", { "return 1" }, "feat: fork")

    local mock = make_mock_github({
      pr = {
        number = 42,
        url = "https://github.com/upstream-org/demo/pull/42",
        headRefOid = head_sha,
        headRepository = { name = "demo" },
        headRepositoryOwner = { login = "fork-user" },
        isCrossRepository = true,
        state = "MERGED",
      },
      repo_name = "fork-user/demo",
      remote_branch_sha = head_sha,
      on_pr_list = function(_, args)
        if
          flag_value(args, "--repo") == "fork-user/demo"
          and flag_value(args, "--head") == "feat/delivery"
        then
          return {
            ok = true,
            code = 0,
            stdout = vim.json.encode({
              {
                number = 7,
                state = "OPEN",
                headRefName = "feat/delivery",
                baseRefName = "main",
                headRefOid = head_sha,
              },
            }),
            stderr = "",
          }
        end
        return { ok = true, code = 0, stdout = "[]", stderr = "" }
      end,
    })
    pr.set_gh_runner(mock.gh_runner)
    pr.set_delete_branch_runner(mock.delete_runner)

    local pf = pr.inspect_delete_remote_branch(ctx.ws.id, { repo = "upstream-org/demo" })
    assert(not pf.ok and has_item(pf.blockers, "referenced_by_open_pr"))
    assert(#mock.calls.delete_branch == 0)
  end)
end)

test(
  "delete_remote_branch fails closed with source_repo_unknown when isCrossRepository is nil",
  function()
    helpers.with_workspace({ prefix = "pr-del-br-cross" }, function(ctx)
      local pr = require("pide.pr")
      local head_sha = setup_feature_branch(ctx, "feat/delivery")
      local mock = make_mock_github({
        pr = {
          number = 42,
          headRefOid = head_sha,
          headRepository = "__OMIT__",
          headRepositoryOwner = "__OMIT__",
          isCrossRepository = "__OMIT__",
          state = "MERGED",
        },
        remote_branch_sha = head_sha,
      })
      pr.set_gh_runner(mock.gh_runner)
      pr.set_delete_branch_runner(mock.delete_runner)

      local pf = pr.inspect_delete_remote_branch(ctx.ws.id)
      assert(not pf.ok and has_item(pf.unknowns, "source_repo_unknown"))
      assert(#mock.calls.delete_branch == 0)
    end)
  end
)

test("delete_remote_branch blocks branch checked out in another git worktree", function()
  helpers.with_workspace({ prefix = "pr-del-br-wt" }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx, "feat/delivery")
    local mock = make_mock_github({
      pr = { number = 42, headRefOid = head_sha, state = "MERGED" },
      remote_branch_sha = head_sha,
    })
    pr.set_gh_runner(mock.gh_runner)
    pr.set_delete_branch_runner(mock.delete_runner)

    local other_wt = ctx.run_dir .. "/wt-reuse"
    helpers.git(ctx.repo, "checkout", "main")
    helpers.git(ctx.repo, "worktree", "add", other_wt, "feat/delivery")
    local pf =
      pr.inspect_delete_remote_branch(ctx.ws.id, { branch = "feat/delivery", pr_number = 42 })
    assert(not pf.ok and has_item(pf.blockers, "referenced_by_worktree"))
    helpers.git(ctx.repo, "worktree", "remove", "--force", other_wt)
    assert(#mock.calls.delete_branch == 0)
  end)
end)

test("delete_remote_branch emits single remote_sha item when remote head check fails", function()
  helpers.with_workspace({ prefix = "pr-del-br-sha" }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx, "feat/delivery")
    local mock = make_mock_github({
      pr = { number = 42, headRefOid = head_sha, state = "MERGED" },
      remote_branch_sha = head_sha,
    })
    pr.set_gh_runner(mock.gh_runner)
    pr.set_remote_head_runner(function()
      return { ok = false, code = 1, stdout = "", stderr = "network error" }
    end)

    local pf = pr.inspect_delete_remote_branch(ctx.ws.id)
    local count = 0
    for _, item in ipairs(pf.checklist) do
      if item.key == "remote_sha" then
        count = count + 1
      end
    end
    assert(count == 1, "expected exactly 1 remote_sha checklist item, got " .. tostring(count))
    assert(not pf.ok and has_item(pf.unknowns, "remote_head_check_failed"))
  end)
end)

test(
  "delete_remote_branch deletes confirmed ref and SHA with independent confirmation and readback",
  function()
    helpers.with_workspace({ prefix = "pr-del-branch-ok" }, function(ctx)
      local pr = require("pide.pr")
      local head_sha = setup_feature_branch(ctx, "feat/delivery")
      local remote_exists = true

      local mock = make_mock_github({
        pr = {
          number = 42,
          headRefOid = head_sha,
          state = "MERGED",
          mergedAt = "2026-04-01T12:00:00Z",
        },
        remote_branch_sha = head_sha,
        on_delete_branch = function()
          remote_exists = false
          return { ok = true, code = 0, stdout = "", stderr = "" }
        end,
      })
      pr.set_gh_runner(mock.gh_runner)
      pr.set_delete_branch_runner(mock.delete_runner)
      pr.set_remote_head_runner(function()
        if remote_exists then
          return {
            ok = true,
            code = 0,
            stdout = head_sha .. "\trefs/heads/feat/delivery\n",
            stderr = "",
          }
        end
        return { ok = true, code = 0, stdout = "", stderr = "" }
      end)

      local pf = pr.inspect_delete_remote_branch(ctx.ws.id)
      assert(
        pf.ok == true
          and pf.source_repo == "pide-test/demo"
          and pf.target_ref == "refs/heads/feat/delivery"
      )
      local snap = pr.build_delete_remote_branch_confirmation(pf)
      local res =
        pr.execute_delete_remote_branch(ctx.ws.id, { authorized = true, confirmation = snap })
      assert(res.outcome == "deleted" and res.deleted == true and res.verified == true)
      assert(#mock.calls.delete_branch == 1)
      local d_args = mock.calls.delete_branch[1].args
      assert(d_args[1] == "push")
      assert(d_args[2] == "--force-with-lease=refs/heads/feat/delivery:" .. head_sha)
      assert(d_args[3] == "https://github.com/pide-test/demo.git")
      assert(d_args[4] == ":refs/heads/feat/delivery")
      assert(pr.is_watching(ctx.ws.id) == false)

      -- Unknown outcome reads back remote head without retrying delete
      remote_exists = true
      local mock_unk = make_mock_github({
        pr = {
          number = 42,
          headRefOid = head_sha,
          state = "MERGED",
          mergedAt = "2026-04-01T12:00:00Z",
        },
        remote_branch_sha = head_sha,
        on_delete_branch = function()
          return { ok = false, code = -1, timed_out = true, error = "git push timed out" }
        end,
      })
      pr.set_gh_runner(mock_unk.gh_runner)
      pr.set_delete_branch_runner(mock_unk.delete_runner)
      local pf_unk = pr.inspect_delete_remote_branch(ctx.ws.id)
      local res_unk = pr.execute_delete_remote_branch(ctx.ws.id, {
        authorized = true,
        confirmation = pr.build_delete_remote_branch_confirmation(pf_unk),
      })
      assert(
        res_unk.outcome == "unknown"
          and res_unk.rechecked == true
          and res_unk.retried_write == false
      )
      assert(#mock_unk.calls.delete_branch == 1, "unknown delete outcome must never retry write")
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

print(string.format("pr delivery tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
