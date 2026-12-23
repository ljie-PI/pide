local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")
local fx = dofile(tests_dir .. "/pr_fixtures.lua")

local suite = helpers.new_suite("pr delivery")

local function setup_feature_branch(ctx, branch)
  helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
  helpers.git(ctx.repo, "checkout", "-b", branch or "feat/delivery")
  return fx.commit_file(ctx.repo, "feature.lua", { "return 1" }, "feat: initial")
end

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
    skip_git_cache_refresh = true,
  }))
  local head_sha = fx.commit_file(managed.root, "feature.lua", { "return 1" }, "feat: managed")
  return managed, head_sha
end

suite.test("L4 command, menu, and PR panel R/M actions wire pickers with Cancel default", function()
  helpers.with_workspace({ prefix = "pr-del-rm", skip_git_cache_refresh = true }, function(ctx)
    local menus = require("pide.menus")
    local pr = require("pide.pr")
    local ui = require("pide.ui")

    local cmds = vim.api.nvim_get_commands({})
    assert(cmds.PidePrMerge ~= nil, ":PidePrMerge must be registered")
    local has_menu = false
    for _, item in ipairs(menus.list_items({})) do
      if item.id == "pr_merge" then
        has_menu = true
      end
    end
    helpers.assert_eq(has_menu, true)

    local head_sha = setup_feature_branch(ctx)
    local state_pr =
      { headRefName = "feat/delivery", state = "OPEN", isDraft = true, headRefOid = head_sha }
    local mock = fx.make_gh_router({
      on_view = function()
        return { ok = true, code = 0, stdout = fx.pr_json(state_pr), stderr = "" }
      end,
    })
    pr.set_gh_runner(mock.gh_runner)
    pr.refresh_status(ctx.ws.id, { force = true })
    local panel = assert(pr.open_status_panel(ctx.ws.id))
    helpers.assert_contains(
      helpers.buf_text(panel.buf),
      "[R] Mark PR ready for review — available"
    )

    vim.api.nvim_set_current_win(panel.win)
    fx.feed_normal("R")
    local floats = ui.floats.active_floats()
    assert(#floats > 0)
    floats[#floats].confirm()
    helpers.assert_eq(#mock.calls.ready, 0)

    state_pr.isDraft = false
    pr.refresh_status(ctx.ws.id, { force = true })
    helpers.wait_for(function()
      return helpers
        .buf_text(panel.buf)
        :find("[M] Merge PR (checklist & method) — available", 1, true) ~= nil
    end, 500)
    vim.api.nvim_set_current_win(panel.win)
    fx.feed_normal("M")
    floats = ui.floats.active_floats()
    assert(#floats > 0)
    floats[#floats].confirm()
    helpers.assert_eq(#mock.calls.merge, 0)
  end)
end)

suite.test(
  "PR panel o and B actions wire reopen and delete branch pickers with Cancel default",
  function()
    helpers.with_workspace({ prefix = "pr-del-ob", skip_git_cache_refresh = true }, function(ctx)
      local pr = require("pide.pr")
      local ui = require("pide.ui")

      local head_sha = setup_feature_branch(ctx)
      local mock = fx.make_gh_router({
        pr = {
          headRefName = "feat/delivery",
          state = "CLOSED",
          isDraft = false,
          headRefOid = head_sha,
        },
        remote_branch_sha = head_sha,
        branch_name = "feat/delivery",
      })
      pr.set_gh_runner(mock.gh_runner)
      pr.set_delete_branch_runner(mock.delete_runner)
      pr.refresh_status(ctx.ws.id, { force = true })

      local panel = assert(pr.open_status_panel(ctx.ws.id))
      local txt = helpers.buf_text(panel.buf)
      helpers.assert_contains(txt, "[o] Reopen closed PR — available")
      helpers.assert_contains(txt, "[B] Delete remote branch — available")

      vim.api.nvim_set_current_win(panel.win)
      fx.feed_normal("o")
      local floats = ui.floats.active_floats()
      assert(#floats > 0)
      floats[#floats].confirm()
      helpers.assert_eq(#mock.calls.reopen, 0)

      vim.api.nvim_set_current_win(panel.win)
      fx.feed_normal("B")
      floats = ui.floats.active_floats()
      local del_text = helpers.buf_text(floats[#floats].buf)
      helpers.assert_contains(del_text, "Source Repo: pide-test/demo")
      helpers.assert_contains(del_text, "Full Ref: refs/heads/feat/delivery")
      helpers.assert_contains(del_text, "Current Remote SHA: " .. head_sha)
      floats[#floats].confirm()
      helpers.assert_eq(#mock.calls.delete_branch, 0)
    end)
  end
)

suite.test("merge preflight checks real local comments store and unblocks after dismiss", function()
  helpers.with_workspace(
    { prefix = "pr-del-comments", skip_git_cache_refresh = true },
    function(ctx)
      local comments = require("pide.comments")
      local pr = require("pide.pr")
      local head_sha = setup_feature_branch(ctx)

      local mock = fx.make_gh_router({
        pr = { headRefName = "feat/delivery", headRefOid = head_sha },
        threads = { fx.review_thread_node("RT_1", true) },
      })
      pr.set_gh_runner(mock.gh_runner)

      local created = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "feature.lua",
        start_line = 1,
        end_line = 1,
        text = "Unresolved local note",
      }))
      local pf_blocked = pr.inspect_merge(ctx.ws.id)
      helpers.assert_eq(pf_blocked.ok, false)
      helpers.assert_contains(pf_blocked.blockers, "unresolved_local_comments")

      assert(comments.dismiss(created.id, ctx.ws.id))
      local pf_ok = pr.inspect_merge(ctx.ws.id)
      helpers.assert_eq(pf_ok.ok, true)
      helpers.assert_eq(#mock.calls.merge, 0)
    end
  )
end)

suite.test("merge picker enforces single-use confirmation and exact gh merge flags", function()
  helpers.with_workspace({ prefix = "pr-del-replay", skip_git_cache_refresh = true }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx)
    local merged_flag = false
    local mock = fx.make_gh_router({
      on_view = function()
        return {
          ok = true,
          code = 0,
          stdout = fx.pr_json({
            headRefName = "feat/delivery",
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
    fx.pick_line_matching(picker_run.picker, "Authorize squash merge")
    helpers.assert_eq(#mock.calls.merge, 1)

    local replay = pr.execute_merge(ctx.ws.id, {
      authorized = true,
      method = "squash",
      confirmation = picker_run.confirmations.squash,
    })
    helpers.assert_eq(replay.outcome, "confirmation_invalidated")
    local args = mock.calls.merge[1].args
    helpers.assert_eq(fx.flag_value(args, "--match-head-commit"), head_sha)
    helpers.assert_eq(fx.has_flag(args, "--squash"), true)
    helpers.assert_eq(fx.has_flag(args, "--admin"), false)
    helpers.assert_eq(fx.has_flag(args, "--delete-branch"), false)
    helpers.assert_eq(#mock.calls.delete_branch, 0)
    helpers.assert_eq(pr.is_watching(ctx.ws.id), false)
  end)
end)

suite.test("merge settles Managed workspace on verified MERGED readback", function()
  helpers.with_workspace({ prefix = "pr-del-merged", skip_git_cache_refresh = true }, function(ctx)
    local pr = require("pide.pr")
    local workspace = require("pide.workspace")
    local managed, head_sha = setup_managed_branch(ctx, "pr-del-merged-wt")

    local is_merged = false
    local mock = fx.make_gh_router({
      on_view = function()
        return {
          ok = true,
          code = 0,
          stdout = fx.pr_json({
            headRefName = "feat/delivery",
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
    helpers.assert_eq(res.outcome, "merged")
    helpers.assert_eq(res.verified, true)
    helpers.assert_eq(workspace.get(managed.id).settled, true)
    helpers.assert_eq(workspace.get(managed.id).settled_reason, "pr_merged")
    helpers.assert_eq(pr.is_watching(managed.id), false)
  end)
end)

suite.test(
  "merge leaves Managed workspace unsettled on accepted, queued, and unknown outcomes",
  function()
    helpers.with_workspace(
      { prefix = "pr-del-unsettle", skip_git_cache_refresh = true },
      function(ctx)
        local pr = require("pide.pr")
        local workspace = require("pide.workspace")
        local managed, head_sha = setup_managed_branch(ctx, "pr-del-unsettle-wt")

        local cases = {
          {
            method = "merge",
            expected = "accepted",
            cfg = { pr = { headRefName = "feat/delivery", headRefOid = head_sha, state = "OPEN" } },
          },
          {
            method = "squash",
            expected = "queued",
            cfg = {
              pr = {
                headRefName = "feat/delivery",
                headRefOid = head_sha,
                state = "OPEN",
                autoMergeRequest = { enabledAt = "2026-04-01T11:00:00Z" },
              },
              on_merge = function()
                return { ok = true, code = 0, stdout = "Pull request #42 added to the merge queue" }
              end,
            },
          },
          {
            method = "rebase",
            expected = "unknown",
            cfg = {
              pr = { headRefName = "feat/delivery", headRefOid = head_sha, state = "OPEN" },
              on_merge = function()
                return { ok = false, code = -1, timed_out = true, error = "gh timed out" }
              end,
            },
          },
        }

        for _, c in ipairs(cases) do
          local mock = fx.make_gh_router(c.cfg)
          pr.set_gh_runner(mock.gh_runner)
          local pf = pr.inspect_merge(managed.id)
          local res = pr.execute_merge(managed.id, {
            authorized = true,
            method = c.method,
            confirmation = pr.build_merge_confirmation(pf, c.method),
          })
          helpers.assert_eq(res.outcome, c.expected)
          helpers.assert_eq(#mock.calls.merge, 1)
          helpers.assert_eq(workspace.get(managed.id).settled, false)
        end
      end
    )
  end
)

suite.test("delete_remote_branch blocks branch checked out in another real git worktree", function()
  helpers.with_workspace({ prefix = "pr-del-br-wt", skip_git_cache_refresh = true }, function(ctx)
    local pr = require("pide.pr")
    local head_sha = setup_feature_branch(ctx)
    local mock = fx.make_gh_router({
      pr = { number = 42, headRefName = "feat/delivery", headRefOid = head_sha, state = "MERGED" },
      remote_branch_sha = head_sha,
      branch_name = "feat/delivery",
    })
    pr.set_gh_runner(mock.gh_runner)
    pr.set_delete_branch_runner(mock.delete_runner)

    local other_wt = ctx.run_dir .. "/wt-reuse"
    helpers.git(ctx.repo, "checkout", "main")
    helpers.git(ctx.repo, "worktree", "add", other_wt, "feat/delivery")
    local pf =
      pr.inspect_delete_remote_branch(ctx.ws.id, { branch = "feat/delivery", pr_number = 42 })
    helpers.git(ctx.repo, "worktree", "remove", "--force", other_wt)

    helpers.assert_eq(pf.ok, false)
    helpers.assert_contains(pf.blockers, "referenced_by_worktree")
    helpers.assert_eq(#mock.calls.delete_branch, 0)
  end)
end)

suite.run()
