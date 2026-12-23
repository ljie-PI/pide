local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")
local fx = dofile(tests_dir .. "/pr_fixtures.lua")

local suite = helpers.new_suite("pr lifecycle")

local function advance_bare_main(run_dir, bare, filename, lines, message)
  local pusher = run_dir .. "/pusher"
  if vim.fn.isdirectory(pusher) == 0 then
    helpers.git(run_dir, "clone", "-b", "main", bare, pusher)
    helpers.git(pusher, "config", "user.email", "remote@pide.local")
    helpers.git(pusher, "config", "user.name", "Remote Pusher")
  else
    helpers.git(pusher, "pull", "--ff-only", "origin", "main")
  end
  vim.fn.writefile(lines, pusher .. "/" .. filename)
  helpers.git(pusher, "add", filename)
  helpers.git(pusher, "commit", "-m", message)
  helpers.git(pusher, "push", "origin", "main")
  return helpers.git(pusher, "rev-parse", "HEAD")
end

local function remote_pr_json(overrides)
  return fx.pr_json(vim.tbl_extend("force", {
    title = "Remote PR Title",
    body = "## Summary\n- original remote body",
    headRefName = "feat/edit-pr",
    baseRepository = { nameWithOwner = "pide-test/demo" },
  }, overrides or {}))
end

suite.test("L4 commands, menus, and PR panel s/e keymaps wire sync_base and update", function()
  helpers.with_workspace({ prefix = "pr-lc-wiring", skip_git_cache_refresh = true }, function(ctx)
    local menus = require("pide.menus")
    local pr = require("pide.pr")
    local ui = require("pide.ui")

    local cmds = vim.api.nvim_get_commands({})
    assert(cmds.PidePrSyncBase ~= nil)
    assert(cmds.PidePrUpdate ~= nil)

    local by_id = {}
    for _, item in ipairs(menus.list_items({})) do
      by_id[item.id] = item
    end
    assert(by_id.pr_sync_base ~= nil)
    assert(by_id.pr_update ~= nil)

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    helpers.git(ctx.repo, "checkout", "-b", "feat/edit-pr")
    local head_sha = fx.commit_file(ctx.repo, "feature.lua", { "return 1" }, "feat: panel keys")

    pr.set_async_gh_runner(function(args, _, cb)
      if args[1] == "pr" and args[2] == "view" then
        cb({ ok = true, code = 0, stdout = remote_pr_json({ headRefOid = head_sha }), stderr = "" })
        return
      end
      cb({ ok = false, code = 1, stderr = "unexpected" })
    end)

    pr.refresh_status(ctx.ws.id, { force = true })
    local panel = assert(pr.open_status_panel(ctx.ws.id))
    helpers.assert_contains(
      helpers.buf_text(panel.buf),
      "[s] Sync base (merge / rebase) — available"
    )
    helpers.assert_contains(helpers.buf_text(panel.buf), "[e] Edit PR (title & body) — available")

    vim.api.nvim_set_current_win(panel.win)
    fx.feed_normal("s")
    assert(#ui.floats.active_floats() > 0)
    fx.feed_normal("<Esc>")

    vim.api.nvim_set_current_win(panel.win)
    fx.feed_normal("e")
    local edit_preview = assert(pr.current_preview("update"))
    helpers.assert_eq(edit_preview.operation, "update")
    edit_preview.cancel()
  end)
end)

suite.test(
  "unauthorized, cancelled, and cross-operation sync_base/update execute zero writes",
  function()
    helpers.with_workspace({ prefix = "pr-lc-guards", skip_git_cache_refresh = true }, function(ctx)
      local pr = require("pide.pr")
      fx.attach_bare_origin(ctx.repo, ctx.run_dir)
      helpers.git(ctx.repo, "checkout", "-b", "feat/edit-pr")
      local head_sha = fx.commit_file(ctx.repo, "feature.lua", { "return 1" }, "feat: guards")

      local writes = 0
      local function count_write()
        writes = writes + 1
        return { ok = true, code = 0, stdout = "", stderr = "" }
      end
      pr.set_fetch_runner(count_write)
      pr.set_sync_runner(count_write)
      pr.set_push_runner(count_write)
      local mock = fx.make_gh_router({
        pr = { headRefName = "feat/edit-pr", headRefOid = head_sha },
        on_edit = count_write,
        on_create = count_write,
      })
      pr.set_gh_runner(mock.gh_runner)

      helpers.assert_eq(pr.execute_sync_base(ctx.ws.id, { mode = "merge" }).outcome, "unauthorized")
      helpers.assert_eq(
        pr.execute_update(ctx.ws.id, { title = "T", body = "B", authorized = false }).outcome,
        "unauthorized"
      )

      local prompt = assert(pr.sync_base(ctx.ws.id, { silent = true }))
      helpers.assert_contains(helpers.buf_text(prompt.picker.buf), "Branch: feat/edit-pr")
      prompt.picker.confirm()

      local create_snap =
        pr.build_confirmation(pr.preflight(ctx.ws.id), { title = "T", body = "B" })
      local sync_snap = pr.build_sync_base_confirmation(pr.inspect_sync_base(ctx.ws.id), "merge")
      local loaded = assert(pr.load_remote_pr(ctx.ws.id, { repo = "pide-test/demo" }))
      local upd_snap = pr.build_update_confirmation(loaded, { title = "U", body = "B" })

      helpers.assert_eq(
        pr.execute_sync_base(
          ctx.ws.id,
          { authorized = true, mode = "merge", confirmation = create_snap }
        ).outcome,
        "confirmation_mismatch"
      )
      helpers.assert_eq(
        pr.execute_sync_base(
          ctx.ws.id,
          { authorized = true, mode = "rebase", confirmation = sync_snap }
        ).outcome,
        "confirmation_mismatch"
      )
      helpers.assert_eq(
        pr.execute_update(
          ctx.ws.id,
          { authorized = true, title = "U", body = "B", confirmation = create_snap }
        ).outcome,
        "confirmation_mismatch"
      )
      helpers.assert_eq(
        pr.submit(
          ctx.ws.id,
          { authorized = true, title = "U", body = "B", confirmation = upd_snap }
        ).outcome,
        "confirmation_mismatch"
      )
      helpers.assert_eq(writes, 0)
    end)
  end
)

suite.test("sync_base blocks on dirty working tree with zero writes", function()
  helpers.with_workspace({ prefix = "pr-lc-dirty", skip_git_cache_refresh = true }, function(ctx)
    local pr = require("pide.pr")
    local bare = fx.attach_bare_origin(ctx.repo, ctx.run_dir)
    helpers.git(ctx.repo, "checkout", "-b", "feat/dirty")
    local head_before = fx.commit_file(ctx.repo, "dirty.lua", { "return 1" }, "feat: initial")
    advance_bare_main(ctx.run_dir, bare, "upstream.lua", { "return 2" }, "main: advance")

    vim.fn.writefile({ "return 'uncommitted'" }, ctx.repo .. "/dirty.lua")

    local writes = 0
    local function bump()
      writes = writes + 1
      return { ok = true, code = 0, stdout = "" }
    end
    pr.set_fetch_runner(bump)
    pr.set_sync_runner(bump)
    pr.set_push_runner(bump)

    local info = pr.inspect_sync_base(ctx.ws.id)
    helpers.assert_eq(info.ok, false)
    helpers.assert_contains(info.blockers, "dirty_tree")

    local res, err = pr.execute_sync_base(ctx.ws.id, {
      authorized = true,
      mode = "merge",
      confirmation = pr.build_sync_base_confirmation(info, "merge"),
    })
    assert(err ~= nil)
    helpers.assert_eq(res.outcome, "blocked")
    helpers.assert_eq(writes, 0)
    helpers.assert_eq(helpers.git(ctx.repo, "rev-parse", "HEAD"), head_before)
  end)
end)

suite.test("sync_base target switch invalidates confirmation and blocks replay", function()
  helpers.with_workspace({ prefix = "pr-lc-switch", skip_git_cache_refresh = true }, function(ctx)
    local pr = require("pide.pr")
    fx.attach_bare_origin(ctx.repo, ctx.run_dir)
    helpers.git(ctx.repo, "checkout", "-b", "feat/branch-a")
    fx.commit_file(ctx.repo, "a.lua", { "return 'a'" }, "feat: a")

    local fetch_calls = 0
    pr.set_fetch_runner(function()
      fetch_calls = fetch_calls + 1
      return { ok = true, code = 0, stdout = "" }
    end)

    local confirm_a = pr.build_sync_base_confirmation(pr.inspect_sync_base(ctx.ws.id), "merge")
    helpers.git(ctx.repo, "checkout", "-b", "feat/branch-b")

    local res = pr.execute_sync_base(ctx.ws.id, {
      authorized = true,
      mode = "merge",
      confirmation = confirm_a,
    })
    helpers.assert_eq(res.outcome, "confirmation_mismatch")
    helpers.assert_eq(res.diff.branch.expected, "feat/branch-a")
    helpers.assert_eq(res.diff.branch.actual, "feat/branch-b")
    helpers.assert_eq(fetch_calls, 0)

    helpers.git(ctx.repo, "checkout", "feat/branch-a")
    local replay = pr.execute_sync_base(ctx.ws.id, {
      authorized = true,
      mode = "merge",
      confirmation = confirm_a,
    })
    helpers.assert_eq(replay.outcome, "confirmation_invalidated")
    helpers.assert_eq(fetch_calls, 0)
  end)
end)

suite.test(
  "sync_base invalidates confirmation on remote base drift and re-confirms cleanly",
  function()
    helpers.with_workspace({ prefix = "pr-lc-drift", skip_git_cache_refresh = true }, function(ctx)
      local pr = require("pide.pr")
      local bare = fx.attach_bare_origin(ctx.repo, ctx.run_dir)
      helpers.git(ctx.repo, "checkout", "-b", "feat/drift")
      local head_before =
        fx.commit_file(ctx.repo, "branch.lua", { "return 'branch'" }, "feat: branch")
      local new_base =
        advance_bare_main(ctx.run_dir, bare, "base_new.lua", { "return 'new'" }, "main: advance")

      local info_before = pr.inspect_sync_base(ctx.ws.id)
      local old_confirm = pr.build_sync_base_confirmation(info_before, "merge")

      local drift_res = pr.execute_sync_base(ctx.ws.id, {
        authorized = true,
        mode = "merge",
        confirmation = old_confirm,
      })
      helpers.assert_eq(drift_res.outcome, "base_drifted")
      helpers.assert_eq(drift_res.fetched, true)
      helpers.assert_eq(drift_res.executed, false)
      helpers.assert_eq(drift_res.diff.base_sha.actual, new_base)
      helpers.assert_eq(helpers.git(ctx.repo, "rev-parse", "HEAD"), head_before)

      local replay = pr.execute_sync_base(ctx.ws.id, {
        authorized = true,
        mode = "merge",
        confirmation = old_confirm,
      })
      helpers.assert_eq(replay.outcome, "confirmation_invalidated")

      local ok_res = pr.execute_sync_base(ctx.ws.id, {
        authorized = true,
        mode = "merge",
        confirmation = assert(drift_res.next_confirmation),
        skip_fetch = true,
      })
      helpers.assert_eq(ok_res.outcome, "synced")
      helpers.assert_eq(ok_res.pushed, false)
      helpers.assert_eq(vim.fn.filereadable(ctx.repo .. "/base_new.lua"), 1)
      helpers.assert_eq(
        helpers.git(bare, "ls-remote", "--heads", bare, "refs/heads/feat/drift"),
        ""
      )
    end)
  end
)

suite.test("sync_base merge conflict stops cleanly leaving MERGE_HEAD and files intact", function()
  helpers.with_workspace({ prefix = "pr-lc-conflict", skip_git_cache_refresh = true }, function(ctx)
    local pr = require("pide.pr")
    local bare = fx.attach_bare_origin(ctx.repo, ctx.run_dir)
    helpers.git(ctx.repo, "checkout", "-b", "feat/conflict")
    fx.commit_file(ctx.repo, "app.lua", { "local a = 'branch'", "return a" }, "feat: branch edit")
    advance_bare_main(
      ctx.run_dir,
      bare,
      "app.lua",
      { "local a = 'base'", "return a" },
      "main: conflict"
    )
    helpers.git(ctx.repo, "fetch", "origin", "main")

    local info = pr.inspect_sync_base(ctx.ws.id)
    helpers.assert_eq(info.has_conflicts, true)
    local res, err = pr.execute_sync_base(ctx.ws.id, {
      authorized = true,
      mode = "merge",
      confirmation = pr.build_sync_base_confirmation(info, "merge"),
      skip_fetch = true,
    })
    assert(err ~= nil)
    helpers.assert_eq(res.outcome, "conflict")
    helpers.assert_eq(res.aborted, false)
    helpers.assert_eq(res.pushed, false)
    helpers.assert_eq(res.conflicted_files, { "app.lua" })

    local content = table.concat(vim.fn.readfile(ctx.repo .. "/app.lua"), "\n")
    helpers.assert_contains(content, "<<<<<<<")
    local next_info = pr.inspect_sync_base(ctx.ws.id)
    helpers.assert_eq(next_info.ok, false)
    helpers.assert_eq(next_info.active_operation, "merge")
  end)
end)

suite.test("sync_base rebase conflict stops cleanly without aborting and lists files", function()
  helpers.with_workspace(
    { prefix = "pr-lc-rebase-conf", skip_git_cache_refresh = true },
    function(ctx)
      local pr = require("pide.pr")
      local bare = fx.attach_bare_origin(ctx.repo, ctx.run_dir)
      helpers.git(ctx.repo, "checkout", "-b", "feat/rebase-conflict")
      fx.commit_file(ctx.repo, "app.lua", { "local a = 'rebase-branch'", "return a" }, "feat: edit")
      advance_bare_main(
        ctx.run_dir,
        bare,
        "app.lua",
        { "local a = 'rebase-base'", "return a" },
        "main: conflict"
      )
      helpers.git(ctx.repo, "fetch", "origin", "main")

      local info = pr.inspect_sync_base(ctx.ws.id)
      local res, err = pr.execute_sync_base(ctx.ws.id, {
        authorized = true,
        mode = "rebase",
        confirmation = pr.build_sync_base_confirmation(info, "rebase"),
        skip_fetch = true,
      })
      assert(err ~= nil)
      helpers.assert_eq(res.outcome, "conflict")
      helpers.assert_eq(res.aborted, false)
      helpers.assert_eq(res.active_operation, "rebase")
      helpers.assert_eq(res.conflicted_files, { "app.lua" })
      helpers.assert_eq(pr.inspect_sync_base(ctx.ws.id).active_operation, "rebase")
    end
  )
end)

suite.test(
  "sync_base detects post-fetch drift from local main to newly fetched origin/main",
  function()
    helpers.with_workspace(
      { prefix = "pr-lc-local-origin", skip_git_cache_refresh = true },
      function(ctx)
        local pr = require("pide.pr")
        local ui = require("pide.ui")

        local bare = ctx.run_dir .. "/origin.git"
        assert(vim.fn.mkdir(bare, "p") == 1)
        helpers.git(bare, "init", "--bare")
        helpers.git(ctx.repo, "push", bare, "main:main")
        helpers.git(ctx.repo, "remote", "add", "origin", bare)
        helpers.git(ctx.repo, "checkout", "-b", "feat/no-tracking-ref")
        fx.commit_file(ctx.repo, "work.lua", { "return 1" }, "feat: work")
        local new_base =
          advance_bare_main(ctx.run_dir, bare, "remote_only.lua", { "return 2" }, "main: remote")

        helpers.assert_eq(pr.inspect_sync_base(ctx.ws.id).base_ref, "main")

        local results = {}
        local opened = assert(pr.sync_base(ctx.ws.id, {
          mode = "merge",
          silent = true,
          on_complete = function(res)
            table.insert(results, res)
          end,
        }))
        opened.picker.move(1)
        opened.picker.confirm()

        helpers.assert_eq(results[1].outcome, "base_drifted")
        helpers.assert_eq(results[1].diff.base_ref.expected, "main")
        helpers.assert_eq(results[1].diff.base_ref.actual, "origin/main")
        helpers.assert_eq(results[1].diff.base_sha.actual, new_base)

        local reconfirm = assert(ui.floats.active_floats()[#ui.floats.active_floats()])
        reconfirm.move(1)
        reconfirm.confirm()

        helpers.assert_eq(results[2].outcome, "synced")
        helpers.assert_eq(results[2].base_ref, "origin/main")
        helpers.assert_eq(vim.fn.filereadable(ctx.repo .. "/remote_only.lua"), 1)
      end
    )
  end
)

suite.test("update separates Create/Update PideSend routing, runs pr_edit, and verifies", function()
  helpers.with_workspace(
    { prefix = "pr-lc-update-flow", skip_git_cache_refresh = true },
    function(ctx)
      local pr = require("pide.pr")
      local ui = require("pide.ui")

      helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
      helpers.git(ctx.repo, "checkout", "-b", "feat/edit-pr")
      local head_sha = fx.commit_file(ctx.repo, "edit.lua", { "return 1" }, "feat: edit")

      local remote_state = {
        title = "Remote PR Title",
        body = "## Summary\n- original remote body",
        headRefOid = head_sha,
      }
      local mock = fx.make_gh_router({
        on_view = function()
          return { ok = true, code = 0, stdout = remote_pr_json(remote_state), stderr = "" }
        end,
        on_edit = function(_, args)
          remote_state.title = fx.flag_value(args, "--title")
          remote_state.body = fx.flag_value(args, "--body")
          return {
            ok = true,
            code = 0,
            stdout = "https://github.com/pide-test/demo/pull/42\n",
            stderr = "",
          }
        end,
      })
      pr.set_gh_runner(mock.gh_runner)

      local create_preview = assert(pr.create(ctx.ws.id, {
        base_ref = "main",
        silent = true,
        ephemeral_runner = function()
          return { ok = true, text = "TITLE: Create Draft\n\n## Summary\n- draft" }
        end,
      })).preview
      create_preview.set_title("My Unsubmitted Create Draft")

      local update_res = nil
      local update_preview = assert(pr.update(ctx.ws.id, {
        silent = true,
        on_submit = function(res)
          update_res = res
        end,
      })).preview
      helpers.assert_eq(pr.current_preview("create"), create_preview)
      helpers.assert_eq(pr.current_preview("update"), update_preview)

      update_preview.set_title("Final Updated Title")
      update_preview.set_body("## Summary\n- updated content")
      vim.api.nvim_set_current_win(update_preview.win)
      vim.cmd("PideSend")
      local auth = assert(ui.floats.active_floats()[#ui.floats.active_floats()])
      auth.move(1)
      auth.confirm()

      helpers.assert_eq(#mock.calls.edit, 1)
      helpers.assert_eq(update_res.outcome, "updated")
      helpers.assert_eq(update_res.verified, true)
      helpers.assert_eq(mock.calls.view, 3)
      helpers.assert_eq(update_preview.is_open(), false)
      helpers.assert_eq(create_preview.is_open(), true)
      helpers.assert_eq(create_preview.get_state().title, "My Unsubmitted Create Draft")
      create_preview.cancel()
    end
  )
end)

suite.test("update drift picker preserves draft, allows cancel/reopen, and re-confirms", function()
  helpers.with_workspace(
    { prefix = "pr-lc-remote-drift", skip_git_cache_refresh = true },
    function(ctx)
      local pr = require("pide.pr")
      helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
      helpers.git(ctx.repo, "checkout", "-b", "feat/edit-pr")
      local head_sha = fx.commit_file(ctx.repo, "drift.lua", { "return 1" }, "feat: drift")

      local remote_state =
        { title = "Original Remote Title", body = "## Summary\n- orig", headRefOid = head_sha }
      local mock = fx.make_gh_router({
        on_view = function()
          return { ok = true, code = 0, stdout = remote_pr_json(remote_state), stderr = "" }
        end,
        on_edit = function(_, args)
          remote_state.title = fx.flag_value(args, "--title")
          remote_state.body = fx.flag_value(args, "--body")
          return {
            ok = true,
            code = 0,
            stdout = "https://github.com/pide-test/demo/pull/42\n",
            stderr = "",
          }
        end,
      })
      pr.set_gh_runner(mock.gh_runner)

      local last_res = nil
      local preview = assert(pr.update(ctx.ws.id, {
        silent = true,
        on_submit = function(res)
          last_res = res
        end,
      })).preview
      preview.set_title("User Local Draft Title")
      preview.set_body("## Summary\n- user local body")

      remote_state.title = "Collaborator Changed Title"
      remote_state.headRefOid = fx.SHA_C

      local auth = assert(preview.request_submit())
      auth.move(1)
      auth.confirm()
      helpers.assert_eq(#mock.calls.edit, 0)
      helpers.assert_eq(last_res.outcome, "remote_drift")
      helpers.assert_eq(preview.is_open(), true)

      -- Cancel drift picker, refine title, re-submit reopens drift picker.
      local drift1 = assert(preview.get_drift_picker())
      drift1.confirm()
      preview.set_title("Refined Draft Title")
      local drift2 = assert(preview.request_submit())
      helpers.assert_contains(helpers.buf_text(drift2.buf), "Refined Draft Title")
      helpers.assert_contains(helpers.buf_text(drift2.buf), "Collaborator Changed Title")
      drift2.move(1)
      drift2.confirm()

      local final_auth = assert(preview.request_submit())
      final_auth.move(1)
      final_auth.confirm()
      helpers.assert_eq(#mock.calls.edit, 1)
      helpers.assert_eq(last_res.outcome, "updated")
      helpers.assert_eq(last_res.title, "Refined Draft Title")
      helpers.assert_eq(preview.is_open(), false)
    end
  )
end)

suite.test("update reports verification warning when post-edit read disagrees", function()
  helpers.with_workspace(
    { prefix = "pr-lc-post-verify", skip_git_cache_refresh = true },
    function(ctx)
      local pr = require("pide.pr")
      helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
      helpers.git(ctx.repo, "checkout", "-b", "feat/edit-pr")
      local head_sha = fx.commit_file(ctx.repo, "verify.lua", { "return 1" }, "feat: verify")

      local mock = fx.make_gh_router({
        on_view = function(n)
          local overrides = n <= 2 and { headRefOid = head_sha }
            or { title = "Server Rewrote Title", headRefOid = head_sha }
          return { ok = true, code = 0, stdout = remote_pr_json(overrides), stderr = "" }
        end,
      })
      pr.set_gh_runner(mock.gh_runner)

      local loaded = assert(pr.load_remote_pr(ctx.ws.id, { repo = "pide-test/demo" }))
      local res, err = pr.execute_update(ctx.ws.id, {
        authorized = true,
        title = "Intended Title",
        body = "## Summary\n- intended body",
        confirmation = pr.build_update_confirmation(loaded, {
          title = "Intended Title",
          body = "## Summary\n- intended body",
        }),
      })
      helpers.assert_eq(err, nil)
      helpers.assert_eq(res.outcome, "updated")
      helpers.assert_eq(res.verified, false)
      assert(res.verification.diff.title ~= nil)
      assert(#res.warnings > 0)
    end
  )
end)

suite.test("update preview media picker preserves hand-pasted URLs with zero uploads", function()
  helpers.with_workspace(
    { prefix = "pr-lc-media-pick", skip_git_cache_refresh = true },
    function(ctx)
      local pr = require("pide.pr")
      helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
      helpers.git(ctx.repo, "checkout", "-b", "feat/edit-pr")
      fx.commit_file(ctx.repo, "assets/local_ui.png", { "png" }, "feat: add image 1")
      local head_sha =
        fx.commit_file(ctx.repo, "assets/second_ui.webp", { "webp" }, "feat: add image 2")

      local remote_body = table.concat({
        "## Summary",
        "- Inline ![arch](https://cdn.example.com/arch.png)",
        "",
        "## UI Media",
        "Custom notes:",
        "- ![hosted](https://user-images.example.com/hosted.png)",
        "- ![local_ui.png](assets/local_ui.png)",
      }, "\n")

      local mock = fx.make_gh_router({
        pr = { headRefName = "feat/edit-pr", body = remote_body, headRefOid = head_sha },
      })
      pr.set_gh_runner(mock.gh_runner)

      local preview = assert(pr.update(ctx.ws.id, { silent = true })).preview
      local views_after_open = mock.calls.view
      local picker = assert(preview.open_media_picker())
      helpers.assert_contains(helpers.buf_text(picker.buf), "no upload")
      picker.move(1)
      picker.confirm()

      local st1 = preview.get_state()
      helpers.assert_contains(st1.body, "Custom notes:")
      helpers.assert_contains(st1.body, "https://user-images.example.com/hosted.png")
      helpers.assert_contains(st1.body, "assets/second_ui.webp")

      assert(preview.toggle_media("assets/local_ui.png"))
      assert(preview.toggle_media("assets/second_ui.webp"))
      local st2 = preview.get_state()
      helpers.assert_contains(st2.body, "https://user-images.example.com/hosted.png")
      assert(not st2.body:find("assets/local_ui.png", 1, true))
      helpers.assert_eq(mock.calls.view, views_after_open)
      preview.cancel()
    end
  )
end)

suite.test("manual UI Media deletion is not resurrected by media picker or toggle_media", function()
  helpers.with_workspace(
    { prefix = "pr-lc-media-resync", skip_git_cache_refresh = true },
    function(ctx)
      local pr = require("pide.pr")
      helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
      helpers.git(ctx.repo, "checkout", "-b", "feat/edit-pr")
      fx.commit_file(ctx.repo, "assets/local_ui.png", { "png" }, "feat: img 1")
      local head_sha = fx.commit_file(ctx.repo, "assets/second_ui.webp", { "webp" }, "feat: img 2")

      local remote_body = "## Summary\n- test\n\n## UI Media\n"
        .. "- ![hosted](https://cdn.example.com/hosted.png)\n"
        .. "- ![local_ui.png](assets/local_ui.png)"
      pr.set_gh_runner(fx.make_gh_router({
        pr = { headRefName = "feat/edit-pr", body = remote_body, headRefOid = head_sha },
      }).gh_runner)

      local preview = assert(pr.update(ctx.ws.id, { silent = true })).preview
      local without_local =
        "## Summary\n- test\n\n## UI Media\n- ![hosted](https://cdn.example.com/hosted.png)"
      preview.set_body(without_local)

      local picker = assert(preview.open_media_picker())
      helpers.assert_contains(helpers.buf_text(picker.buf), "[ ] assets/local_ui.png")
      picker.move(1)
      picker.confirm()
      local st1 = preview.get_state()
      helpers.assert_eq(st1.media, { "assets/second_ui.webp" })
      assert(not st1.body:find("assets/local_ui.png", 1, true))

      preview.set_body(without_local)
      assert(preview.toggle_media("assets/local_ui.png"))
      local st2 = preview.get_state()
      helpers.assert_eq(st2.media, { "assets/local_ui.png" })
      assert(not st2.body:find("assets/second_ui.webp", 1, true))
      preview.cancel()
    end
  )
end)

local function verify_operation_markers(pr, ws_id, git_dir)
  local cases = {
    { name = "MERGE_HEAD", kind = "file", op = "merge" },
    { name = "CHERRY_PICK_HEAD", kind = "file", op = "cherry-pick" },
    { name = "REVERT_HEAD", kind = "file", op = "revert" },
    { name = "BISECT_LOG", kind = "file", op = "bisect" },
    { name = "rebase-merge", kind = "dir", op = "rebase" },
    { name = "rebase-apply", kind = "dir", op = "rebase" },
  }
  for _, item in ipairs(cases) do
    local marker_path = git_dir .. "/" .. item.name
    if item.kind == "dir" then
      assert(vim.fn.mkdir(marker_path, "p") == 1)
    else
      assert(vim.fn.writefile({ "deadbeef" }, marker_path) == 0)
    end
    local info = pr.inspect_sync_base(ws_id, { base_ref = "main" })
    helpers.rm_rf(marker_path)
    helpers.assert_eq(info.ok, false)
    helpers.assert_eq(info.active_operation, item.op)
    helpers.assert_contains(info.blockers, "active_git_operation:" .. item.op)
  end
end

suite.test("sync_base detects all active git operation markers in main repo", function()
  helpers.with_workspace(
    { prefix = "pr-lc-main-markers", skip_git_cache_refresh = true },
    function(ctx)
      local pr = require("pide.pr")
      local util = require("pide.util")

      helpers.git(ctx.repo, "checkout", "-b", "feat/main-markers")
      fx.commit_file(ctx.repo, "m.lua", { "return 1" }, "feat: marker")
      local git_dir =
        assert(util.resolve_path(ctx.repo, helpers.git(ctx.repo, "rev-parse", "--git-dir")))
      verify_operation_markers(pr, ctx.ws.id, git_dir)

      local clean = pr.inspect_sync_base(ctx.ws.id, { base_ref = "main" })
      helpers.assert_eq(clean.ok, true)
      helpers.assert_eq(clean.active_operation, nil)
    end
  )
end)

suite.test(
  "sync_base detects active git markers in linked worktree without main repo leak",
  function()
    helpers.with_workspace({
      prefix = "pr-lc-wt-markers",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      local pr = require("pide.pr")
      local util = require("pide.util")
      local workspace = require("pide.workspace")

      local wt_base = ctx.track_path(helpers.make_external_temp_dir("pr-lc-wt-dir"))
      local wt_ws = assert(workspace.create_managed({
        source_root = ctx.repo,
        name = "wt-markers",
        branch = "feat/wt-markers",
        base_ref = "main",
        worktree_base = wt_base,
        silent = true,
        skip_git_cache_refresh = true,
      }))
      fx.commit_file(wt_ws.root, "wt.lua", { "return 1" }, "feat: wt marker")

      local main_git_dir =
        assert(util.resolve_path(ctx.repo, helpers.git(ctx.repo, "rev-parse", "--git-dir")))
      local wt_git_dir =
        assert(util.resolve_path(wt_ws.root, helpers.git(wt_ws.root, "rev-parse", "--git-dir")))
      helpers.assert_eq(util.path_eq(main_git_dir, wt_git_dir), false)
      verify_operation_markers(pr, wt_ws.id, wt_git_dir)

      local main_marker = main_git_dir .. "/MERGE_HEAD"
      assert(vim.fn.writefile({ "deadbeef" }, main_marker) == 0)
      local isolated = pr.inspect_sync_base(wt_ws.id, { base_ref = "main" })
      helpers.rm_rf(main_marker)
      helpers.assert_eq(isolated.ok, true)
      helpers.assert_eq(isolated.active_operation, nil)
    end)
  end
)

suite.test("inspect_sync_base avoids per-marker git-path spawns", function()
  helpers.with_workspace(
    { prefix = "pr-lc-sync-spawns", skip_git_cache_refresh = true },
    function(ctx)
      local pr = require("pide.pr")
      fx.attach_bare_origin(ctx.repo, ctx.run_dir)
      helpers.git(ctx.repo, "checkout", "-b", "feat/sync-spawns")
      fx.commit_file(ctx.repo, "s.lua", { "return 1" }, "feat: spawns")
      helpers.git(ctx.repo, "push", "-u", "origin", "feat/sync-spawns")

      local tracker = helpers.track_git_spawns(ctx)
      local info = pr.inspect_sync_base(ctx.ws.id)
      tracker.stop()

      local git_path_spawns = 0
      for _, cmd in ipairs(tracker.cmds) do
        if vim.tbl_contains(cmd, "--git-path") then
          git_path_spawns = git_path_spawns + 1
        end
      end
      helpers.assert_eq(info.ok, true)
      helpers.assert_eq(git_path_spawns, 0)
      assert(tracker.count() <= 7, "expected <= 7 git spawns, got " .. tostring(tracker.count()))
    end
  )
end)

suite.run()
