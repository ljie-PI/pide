local pide = require("pide")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")
local fx = dofile(tests_dir .. "/pr_fixtures.lua")

local suite = helpers.new_suite("pr review & ci")

local function with_pr_workspace(prefix, fn)
  local orig_cwd = vim.fn.getcwd()
  helpers.with_workspace({ prefix = prefix, skip_git_cache_refresh = true }, function(ctx)
    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    ctx.base_sha = helpers.git(ctx.repo, "rev-parse", "HEAD")
    helpers.git(ctx.repo, "checkout", "-b", "feat/pr-panel")
    vim.fn.writefile(
      { "local a = 1", "local b = 2", "local c = 3", "return a + b + c + 1" },
      ctx.repo .. "/app.lua"
    )
    helpers.git(ctx.repo, "add", "app.lua")
    helpers.git(ctx.repo, "commit", "-m", "feat: branch commit")
    ctx.head_sha = helpers.git(ctx.repo, "rev-parse", "HEAD")

    ctx.restart = function()
      helpers.reset_all_modules()
      helpers.cleanup_nvim(orig_cwd)
      vim.g.mapleader = " "
      pide.setup({ agent = { command = ctx.cmd } })
    end

    fn(ctx)
  end)
end

local function make_panel_status_json(head_sha, overrides)
  local merged = vim.tbl_extend("force", {
    title = "Fix review workflow",
    reviewDecision = "CHANGES_REQUESTED",
    mergeStateStatus = "UNSTABLE",
    headRefName = "feat/pr-panel",
    headRefOid = head_sha,
    statusCheckRollup = {
      fx.check_run("lint", "COMPLETED", "SUCCESS", {
        detailsUrl = "https://github.com/pide-test/demo/actions/runs/9001/job/101",
      }),
      fx.check_run("unit-tests", "COMPLETED", "FAILURE", {
        detailsUrl = "https://github.com/pide-test/demo/actions/runs/9002/job/202",
      }),
      fx.check_run("deploy-preview", "IN_PROGRESS", vim.NIL, {
        detailsUrl = "https://github.com/pide-test/demo/actions/runs/9003/job/303",
      }),
    },
  }, overrides or {})
  return fx.pr_json(merged)
end

suite.test("L4 entry points wire PidePrStatus, PidePrComments, and PR menu entries", function()
  local ok, err = pcall(function()
    pide.setup()
    local cmds = vim.api.nvim_get_commands({})
    assert(cmds.PidePrStatus ~= nil)
    assert(cmds.PidePrComments ~= nil)

    local by_id = {}
    for _, item in ipairs(require("pide.menus").list_items({})) do
      by_id[item.id] = item
    end
    assert(by_id.pr_status ~= nil)
    assert(by_id.pr_comments ~= nil)
    assert(by_id.pr_investigate_ci ~= nil)
  end)
  helpers.finalize(ok, err, {
    {
      label = "reset pide",
      fn = pide.reset_all,
    },
  })
end)

suite.test("PR status panel renders metadata, checks, and custom action hooks", function()
  with_pr_workspace("pr-panel-render", function(ctx)
    local pr = require("pide.pr")
    pr.set_async_gh_runner(function(args, _, cb)
      if args[1] == "pr" and args[2] == "view" then
        cb({ ok = true, code = 0, stdout = make_panel_status_json(ctx.head_sha), stderr = "" })
        return
      end
      cb({ ok = false, code = 1, stderr = "unexpected" })
    end)

    pr.refresh_status(ctx.ws.id, { force = true })
    local panel = assert(pr.open_status_panel(ctx.ws.id))
    local text = helpers.buf_text(panel.buf)
    helpers.assert_contains(text, "Repo: pide-test/demo")
    helpers.assert_contains(text, "PR: #42 Fix review workflow")
    helpers.assert_contains(text, "Review: CHANGES_REQUESTED")
    helpers.assert_contains(text, "Mergeability: UNSTABLE")
    helpers.assert_contains(text, "[PASS] lint")
    helpers.assert_contains(text, "[FAIL] unit-tests")
    helpers.assert_contains(text, "[c] Review comments (preview & import) — available")
    helpers.assert_contains(text, "[i] Investigate failed CI check — available")

    pr.register_panel_action({
      id = "custom_noop",
      key = "x",
      label = "Custom check",
      available = function()
        return false, "waiting for review"
      end,
      handler = function() end,
    })
    helpers.assert_contains(
      helpers.buf_text(panel.buf),
      "[x] Custom check — unavailable (waiting for review)"
    )
  end)
end)

suite.test("PR status panel keymaps invoke custom action, refresh, watch, and close", function()
  with_pr_workspace("pr-panel-keys", function(ctx)
    local pr = require("pide.pr")
    local refresh_calls = 0

    pr.set_async_gh_runner(function(args, _, cb)
      if args[1] == "pr" and args[2] == "view" then
        refresh_calls = refresh_calls + 1
        cb({ ok = true, code = 0, stdout = make_panel_status_json(ctx.head_sha), stderr = "" })
        return
      end
      if args[1] == "pr" and args[2] == "checks" then
        cb({
          ok = true,
          code = 0,
          stdout = vim.json.encode({ { name = "lint", bucket = "pass", state = "SUCCESS" } }),
          stderr = "",
        })
        return
      end
      cb({ ok = false, code = 1, stderr = "unexpected" })
    end)

    pr.refresh_status(ctx.ws.id, { force = true })
    local panel = assert(pr.open_status_panel(ctx.ws.id))
    local custom_invoked = 0
    pr.register_panel_action({
      id = "custom_run",
      key = "y",
      label = "Custom runnable",
      available = true,
      handler = function()
        custom_invoked = custom_invoked + 1
      end,
    })

    vim.api.nvim_set_current_win(panel.win)
    fx.feed_normal("y")
    helpers.assert_eq(custom_invoked, 1)
    fx.feed_normal("r")
    helpers.assert_eq(refresh_calls, 2)
    fx.feed_normal("w")
    helpers.assert_eq(pr.is_watching(ctx.ws.id), true)
    fx.feed_normal("w")
    helpers.assert_eq(pr.is_watching(ctx.ws.id), false)
    fx.feed_normal("q")
    helpers.assert_eq(pr.current_status_panel(), nil)
  end)
end)

suite.test(
  "PR panel c and i keymaps trigger comments import and CI investigation pickers",
  function()
    with_pr_workspace("pr-panel-ci-keys", function(ctx)
      local pr = require("pide.pr")
      local ui = require("pide.ui")

      pr.set_async_gh_runner(function(args, _, cb)
        if args[1] == "pr" and args[2] == "view" then
          cb({ ok = true, code = 0, stdout = make_panel_status_json(ctx.head_sha), stderr = "" })
          return
        end
        if args[1] == "api" and args[2] == "graphql" then
          cb({
            ok = true,
            code = 0,
            stdout = fx.threads_graphql_json({ fx.review_thread_node("PRRT_KEY", false) }),
            stderr = "",
          })
          return
        end
        if args[1] == "run" and args[2] == "view" then
          cb({ ok = true, code = 0, stdout = "unit-tests\tRun suite\tFAIL test_a", stderr = "" })
          return
        end
        cb({ ok = false, code = 1, stderr = "unexpected" })
      end)

      pr.refresh_status(ctx.ws.id, { force = true })
      ui._click_pr_status()
      local panel = assert(pr.current_status_panel())
      helpers.assert_contains(helpers.buf_text(panel.buf), "Review Threads: not fetched")

      vim.api.nvim_set_current_win(panel.win)
      fx.feed_normal("c")
      assert(#ui.floats.active_floats() > 0)
      fx.feed_normal("<Esc>")
      helpers.wait_for(function()
        return helpers.buf_text(panel.buf):find(
          "Review Threads: 1 unresolved · 0 resolved · 0 unknown (1 comments)",
          1,
          true
        ) ~= nil
      end, 2000)

      vim.api.nvim_set_current_win(panel.win)
      fx.feed_normal("i")
      assert(#ui.floats.active_floats() > 0)
      fx.feed_normal("<Esc>")
    end)
  end
)

suite.test(
  "composite dedupe isolates repos/hosts and preserves local state across restart",
  function()
    with_pr_workspace("pr-dedupe-restart", function(ctx)
      local comments = require("pide.comments")
      local pr = require("pide.pr")
      local workspace = require("pide.workspace")

      local item_a = {
        host = "github.com",
        repo = "org/alpha",
        pr_number = 7,
        thread_id = "T_A",
        thread_resolved = false,
        comment_id = "PRRC_SAME",
        author = "alice",
        body = "Alpha review note",
        url = "https://github.com/org/alpha/pull/7#discussion_r1",
        path = "app.lua",
        line = 2,
        original_line = 2,
        side = "RIGHT",
      }
      local item_b = vim.tbl_extend("force", {}, item_a, { repo = "org/beta", thread_id = "T_B" })
      local item_ghe = vim.tbl_extend(
        "force",
        {},
        item_a,
        { host = "ghe.corp.example", thread_id = "T_GHE" }
      )
      local fetched = { target = { repo = "org/alpha", pr_number = 7 }, comments = {} }

      local res1 = assert(pr.import_review_comments(ctx.ws.id, {
        fetched = fetched,
        items = { item_a, item_b, item_ghe },
        interactive = false,
      }))
      helpers.assert_eq(#res1.imported, 3)

      assert(comments.set_follow_up(res1.imported[1].id, "Local follow-up draft"))
      assert(comments.set_resolved(res1.imported[2].id))

      local mutated_a = vim.tbl_extend(
        "force",
        {},
        item_a,
        { body = "Edited remote", author = "mallory" }
      )
      local res2 = assert(pr.import_review_comments(ctx.ws.id, {
        fetched = fetched,
        items = { mutated_a, item_b },
        interactive = false,
      }))
      helpers.assert_eq(#res2.imported, 0)
      helpers.assert_eq(#res2.deduplicated, 2)

      ctx.restart()
      local ws2 =
        assert(workspace.open_default(ctx.repo, { silent = true, skip_git_cache_refresh = true }))
      helpers.assert_eq(#comments.restore_workspace(ws2), 3)

      local res3 = assert(require("pide.pr").import_review_comments(ws2.id, {
        fetched = fetched,
        items = { item_a, item_b, item_ghe },
        interactive = false,
      }))
      helpers.assert_eq(#res3.deduplicated, 3)
      local found_a = assert(require("pide.comments").find_by_remote(ws2.id, item_a))
      helpers.assert_eq(found_a.draft_follow_up, "Local follow-up draft")
      helpers.assert_eq(found_a.remote.body, "Alpha review note")
      helpers.assert_eq(
        assert(require("pide.comments").find_by_remote(ws2.id, item_b)).confirmation,
        "resolved"
      )
    end)
  end
)

suite.test(
  "outdated and unlocatable review lines retain text and stay outdated on relocate",
  function()
    with_pr_workspace("pr-outdated", function(ctx)
      local comments = require("pide.comments")
      local pr = require("pide.pr")

      local items = {
        {
          host = "github.com",
          repo = "pide-test/demo",
          pr_number = 42,
          thread_id = "PRRT_OLD",
          thread_resolved = false,
          comment_id = "PRRC_OLD",
          author = "alice",
          body = "This old line had a bug",
          url = "https://github.com/pide-test/demo/pull/42#discussion_r500",
          path = "app.lua",
          line = nil,
          original_line = 99,
          diff_hunk = "@@ -95,5 +95,5 @@\n local stale = old_call()",
          outdated = true,
          side = "RIGHT",
        },
        {
          host = "github.com",
          repo = "pide-test/demo",
          pr_number = 42,
          thread_id = "PRRT_MISS",
          thread_resolved = nil,
          comment_id = "PRRC_MISS",
          author = "bob",
          body = "Deleted file comment",
          url = "https://github.com/pide-test/demo/pull/42#discussion_r501",
          path = "removed.lua",
          line = 12,
          original_line = 12,
          diff_hunk = "@@ -10,3 +10,3 @@\n return old_val",
          outdated = false,
          side = "RIGHT",
        },
      }

      local res = assert(pr.import_review_comments(ctx.ws.id, {
        fetched = { target = { repo = "pide-test/demo", pr_number = 42 }, comments = {} },
        items = items,
        interactive = false,
      }))
      local c1, c2 = res.imported[1], res.imported[2]
      helpers.assert_eq(c1.anchor, "outdated")
      helpers.assert_contains(c1.snapshot.quote, "old_call")
      helpers.assert_eq(c2.anchor, "outdated")

      comments.relocate_workspace(ctx.ws.id, { c1.id, c2.id }, { sync = true })
      helpers.assert_eq(comments.get(c1.id, ctx.ws.id).anchor, "outdated")
      helpers.assert_eq(comments.get(c2.id, ctx.ws.id).anchor, "outdated")
    end)
  end
)

suite.test("interactive import picker supports cancel, single-item, and import-all", function()
  with_pr_workspace("pr-import-picker", function(ctx)
    local comments = require("pide.comments")
    local pr = require("pide.pr")

    local fetched = {
      ok = true,
      source = "graphql",
      partial = false,
      target = { host = "github.com", repo = "pide-test/demo", pr_number = 42 },
      threads = {},
      summary = {
        total_threads = 1,
        unresolved_threads = 1,
        resolved_threads = 0,
        unknown_threads = 0,
        total_comments = 2,
      },
      comments = {
        {
          host = "github.com",
          repo = "pide-test/demo",
          pr_number = 42,
          thread_id = "T1",
          thread_resolved = false,
          thread_resolution_status = "unresolved",
          comment_id = "R1",
          author = "alice",
          body = "First note",
          url = "https://github.com/pide-test/demo/pull/42#discussion_r1",
          path = "app.lua",
          line = 1,
          original_line = 1,
          side = "RIGHT",
          outdated = false,
        },
        {
          host = "github.com",
          repo = "pide-test/demo",
          pr_number = 42,
          thread_id = "T1",
          thread_resolved = false,
          thread_resolution_status = "unresolved",
          comment_id = "R2",
          in_reply_to_id = "R1",
          is_reply = true,
          author = "bob",
          body = "Second reply",
          url = "https://github.com/pide-test/demo/pull/42#discussion_r2",
          path = "app.lua",
          line = 1,
          original_line = 1,
          side = "RIGHT",
          outdated = false,
        },
      },
    }

    local cancelled = false
    assert(pr.import_review_comments(ctx.ws.id, {
      fetched = fetched,
      silent = true,
      on_cancel = function()
        cancelled = true
      end,
    }))
    fx.feed_normal("<Esc>")
    helpers.assert_eq(cancelled, true)
    helpers.assert_eq(#comments.list(ctx.ws.id), 0)

    local single_res = nil
    local p2 = assert(pr.import_review_comments(ctx.ws.id, {
      fetched = fetched,
      silent = true,
      on_import = function(r)
        single_res = r
      end,
    }))
    fx.pick_line_matching(p2.picker, "Second reply")
    helpers.assert_eq(#single_res.imported, 1)
    helpers.assert_eq(single_res.imported[1].remote.comment_id, "R2")
    helpers.assert_eq(single_res.imported[1].remote.in_reply_to_id, "R1")

    local all_res = nil
    local p3 = assert(pr.import_review_comments(ctx.ws.id, {
      fetched = fetched,
      silent = true,
      on_import = function(r)
        all_res = r
      end,
    }))
    fx.pick_line_matching(p3.picker, "Import all")
    helpers.assert_eq(#all_res.imported, 1)
    helpers.assert_eq(#all_res.deduplicated, 1)
    helpers.assert_eq(#comments.list(ctx.ws.id), 2)
  end)
end)

suite.test(
  "imported PR comment blocks dispatch until follow-up is set and keeps remote immutable",
  function()
    with_pr_workspace("pr-followup-gate", function(ctx)
      local comments = require("pide.comments")

      local c = assert(comments.import_pr_review_comment(ctx.ws.id, {
        host = "github.com",
        repo = "pide-test/demo",
        pr_number = 42,
        pr_url = "https://github.com/pide-test/demo/pull/42",
        thread_id = "PRRT_1",
        thread_resolved = false,
        comment_id = "PRRC_1",
        author = "alice",
        body = "Handle nil input safely",
        url = "https://github.com/pide-test/demo/pull/42#discussion_r101",
        path = "app.lua",
        line = 2,
        original_line = 2,
        side = "RIGHT",
      }))

      helpers.assert_eq(c.origin, "pr_review")
      helpers.assert_eq(comments.is_sendable(c), false)
      local _, sel_err = comments.toggle_selected(c.id, ctx.ws.id)
      assert(sel_err ~= nil)
      local _, edit_err = comments.edit_draft(c.id, "overwrite", ctx.ws.id)
      assert(edit_err ~= nil)
      local _, send_err =
        comments.send_comments({ ws_id = ctx.ws.id, comment_ids = { c.id }, notify = false })
      helpers.assert_eq(send_err, "no sendable comments")
      local _, sub_err = comments.dispatch_subagent(ctx.ws.id, { c.id }, { notify = false })
      helpers.assert_eq(sub_err, "no sendable comments")

      assert(comments.set_follow_up(c.id, "Add nil guard and unit test", ctx.ws.id))
      helpers.assert_eq(comments.is_sendable(c), true)
      local prompt = comments.protocol.format_batch_prompt({ c }, nil)
      helpers.assert_contains(prompt, "PR Review Source: pide-test/demo#42 by @alice")
      helpers.assert_contains(prompt, "Follow-up: Add nil guard and unit test")
    end)
  end
)

suite.test(
  "imported PR comment dispatches follow-ups to Thread and Subagent with zero remote writes",
  function()
    with_pr_workspace("pr-followup-dispatch", function(ctx)
      local comments = require("pide.comments")
      local pr = require("pide.pr")
      local thread = require("pide.thread")

      local remote_calls = 0
      pr.set_gh_runner(function()
        remote_calls = remote_calls + 1
        return { ok = false, code = 1, error = "forbidden" }
      end)

      local c = assert(comments.import_pr_review_comment(ctx.ws.id, {
        host = "github.com",
        repo = "pide-test/demo",
        pr_number = 42,
        thread_id = "PRRT_1",
        thread_resolved = false,
        comment_id = "PRRC_1",
        author = "alice",
        body = "Handle nil input safely",
        url = "https://github.com/pide-test/demo/pull/42#discussion_r101",
        path = "app.lua",
        line = 2,
        original_line = 2,
        side = "RIGHT",
      }))
      assert(comments.set_follow_up(c.id, "Add nil guard", ctx.ws.id))

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "PR Fix Thread" }))
      assert(comments.send_comments({
        ws_id = ctx.ws.id,
        comment_ids = { c.id },
        target_thread_id = th.id,
        notify = false,
      }))
      helpers.wait_for(function()
        local cur = comments.get(c.id, ctx.ws.id)
        return cur and #cur.messages >= 2 and not comments.inflight_status(cur)
      end, 10000)

      assert(comments.set_follow_up(c.id, "Verify edge cases", ctx.ws.id))
      assert(comments.dispatch_subagent(ctx.ws.id, { c.id }, {
        mode = "combined",
        workspace = { mode = "current" },
        parent_thread_id = th.id,
        notify = false,
        spawn_opts = { command = ctx.cmd, silent = true },
      }))
      helpers.wait_for(function()
        local cur = comments.get(c.id, ctx.ws.id)
        return cur and #cur.messages >= 4 and not comments.inflight_status(cur)
      end, 10000)

      assert(comments.set_resolved(c.id, ctx.ws.id))
      helpers.assert_eq(comments.get(c.id, ctx.ws.id).confirmation, "resolved")
      assert(comments.reopen(c.id, ctx.ws.id))
      helpers.assert_eq(comments.get(c.id, ctx.ws.id).confirmation, "pending")
      helpers.assert_eq(remote_calls, 0)
    end)
  end
)

suite.test("investigate_ci picker cancels cleanly and dispatches only to chosen target", function()
  with_pr_workspace("pr-ci-dispatch", function(ctx)
    local pr = require("pide.pr")
    local subagents = require("pide.subagents")
    local thread = require("pide.thread")

    pr.set_gh_runner(function(args)
      if args[1] == "run" and args[2] == "view" then
        return {
          ok = true,
          code = 0,
          stdout = "build\tCompile\tERROR: missing symbol foo",
          stderr = "",
        }
      end
      return { ok = false, code = 1, stderr = "unexpected" }
    end)

    local th_target = assert(thread.create({ ws_id = ctx.ws.id, title = "Target CI Thread" }))
    local th_other = assert(thread.create({ ws_id = ctx.ws.id, title = "Other Thread" }))
    local status = {
      status = "ready",
      pr = {
        number = 42,
        base_repo = "pide-test/demo",
        url = "https://github.com/pide-test/demo/pull/42",
        head_sha = ctx.head_sha,
      },
      checks = {
        state = "failed",
        failed = 1,
        items = {
          {
            name = "build",
            workflow = "CI",
            bucket = "fail",
            state = "FAILURE",
            url = "https://github.com/pide-test/demo/actions/runs/9010",
          },
        },
      },
    }

    local cancelled = false
    local picker_res = assert(pr.investigate_ci(ctx.ws.id, {
      status = status,
      silent = true,
      on_cancel = function()
        cancelled = true
      end,
    }))
    assert(picker_res.picker.is_open())
    fx.feed_normal("<Esc>")
    helpers.assert_eq(cancelled, true)
    helpers.assert_eq(#th_target.messages, 0)

    local fu = assert(pr.investigate_ci(ctx.ws.id, {
      status = status,
      dispatch = "follow_up",
      target_thread_id = th_target.id,
      silent = true,
    }))
    helpers.assert_eq(fu.dispatched, true)
    helpers.wait_for(function()
      return #th_target.messages >= 1
    end, 10000)
    helpers.assert_contains(th_target.messages[1].text, "ERROR: missing symbol foo")
    helpers.assert_eq(#th_other.messages, 0)

    local sub = assert(pr.investigate_ci(ctx.ws.id, {
      status = status,
      dispatch = "subagent",
      auto_submit = true,
      workspace = { mode = "current" },
      parent_thread_id = th_target.id,
      spawn_opts = { command = ctx.cmd, silent = true },
      silent = true,
    }))
    helpers.assert_contains(sub.spawn.task_package.instructions, "ERROR: missing symbol foo")
    helpers.wait_for(function()
      local run = subagents.get(sub.spawn.run.run_id)
      return run and run.status ~= "running" and run.status ~= "queued"
    end, 10000)
    helpers.assert_eq(#th_other.messages, 0)
  end)
end)

suite.test("LEFT-side PR comment anchors against real git base_ref or marks outdated", function()
  with_pr_workspace("pr-left-base", function(ctx)
    local comments = require("pide.comments")
    local pr = require("pide.pr")

    pr.set_gh_runner(function()
      return {
        ok = true,
        code = 0,
        stdout = fx.threads_graphql_json({
          fx.review_thread_node("PRRT_L1", false, {
            diffSide = "LEFT",
            line = 4,
            originalLine = 4,
            comment_nodes = {
              fx.review_comment_node("PRRC_L1", { line = 4, originalLine = 4 }),
            },
          }),
        }, { base_sha = ctx.base_sha }),
      }
    end)

    local res1 = assert(pr.import_review_comments(ctx.ws.id, {
      repo = "pide-test/demo",
      pr_number = 42,
      interactive = false,
    }))
    local c_base = res1.imported[1]
    helpers.assert_eq(c_base.side, "base")
    helpers.assert_eq(c_base.base_ref, ctx.base_sha)
    helpers.assert_eq(c_base.anchor, "anchored")
    helpers.assert_eq(c_base.quote, "return a + b + c")

    local c_unres = assert(comments.import_pr_review_comment(ctx.ws.id, {
      host = "github.com",
      repo = "pide-test/demo",
      pr_number = 42,
      thread_id = "PRRT_L3",
      thread_resolved = false,
      comment_id = "PRRC_L3",
      author = "carol",
      body = "Unresolvable base side",
      url = "https://github.com/pide-test/demo/pull/42#discussion_r803",
      path = "app.lua",
      line = 4,
      original_line = 4,
      side = "LEFT",
      commit_id = ctx.head_sha,
      original_commit_id = ctx.head_sha,
      diff_hunk = "@@ -3,2 +3,2 @@\n local c = 3\n-return old_base_expr()",
    }))
    helpers.assert_eq(c_unres.anchor, "outdated")
    helpers.assert_contains(c_unres.quote, "old_base_expr()")
    assert(not c_unres.quote:find("a + b + c + 1", 1, true))
  end)
end)

suite.test(
  "review comments cache evicts on non-ready status, branch switch, and archive",
  function()
    with_pr_workspace("pr-comments-cache", function(ctx)
      local pr = require("pide.pr")
      local workspace = require("pide.workspace")
      workspace.set_git_status_runner(nil)

      local status_mode = "ready"
      pr.set_async_gh_runner(function(args, _, cb)
        if args[1] == "pr" and args[2] == "view" then
          if status_mode == "ready" then
            cb({ ok = true, code = 0, stdout = make_panel_status_json(ctx.head_sha), stderr = "" })
          else
            cb({ ok = false, code = 1, stderr = "no pull requests found for branch" })
          end
          return
        end
        cb({ ok = false, code = 1, stderr = "unexpected" })
      end)
      pr.set_gh_runner(function()
        return { ok = true, code = 0, stdout = fx.threads_graphql_json({}) }
      end)

      pr.refresh_status(ctx.ws.id, { force = true })
      assert(pr.fetch_review_comments(ctx.ws.id, { repo = "pide-test/demo", pr_number = 42 }))
      assert(pr.get_cached_review_comments(ctx.ws.id) ~= nil)

      status_mode = "no_pr"
      pr.refresh_status(ctx.ws.id, { force = true })
      helpers.assert_eq(pr.get_cached_review_comments(ctx.ws.id), nil)

      status_mode = "ready"
      pr.refresh_status(ctx.ws.id, { force = true })
      assert(pr.get_cached_review_comments(ctx.ws.id) ~= nil)

      helpers.git(ctx.repo, "checkout", "-b", "feat/other-branch")
      workspace.refresh_status_async(ctx.ws.id)
      helpers.wait_for(function()
        return pr.get_cached_review_comments(ctx.ws.id) == nil
      end, 3000)

      helpers.git(ctx.repo, "checkout", "feat/pr-panel")
      workspace.refresh_status_async(ctx.ws.id)
      helpers.wait_for(function()
        local w = workspace.get(ctx.ws.id)
        return w and w.branch == "feat/pr-panel"
      end, 3000)
      pr.refresh_status(ctx.ws.id, { force = true })
      assert(pr.fetch_review_comments(ctx.ws.id, { repo = "pide-test/demo", pr_number = 42 }))
      assert(workspace.archive(ctx.ws.id, { force = true }))
      helpers.assert_eq(pr.get_cached_review_comments(ctx.ws.id), nil)
    end)
  end
)

suite.run()
