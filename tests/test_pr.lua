local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")
local fx = dofile(tests_dir .. "/pr_fixtures.lua")

local suite = helpers.new_suite("pr")

local function make_submit_unit_git_raw(get_base_sha)
  return function(_, args)
    local base_sha = get_base_sha()
    if args[1] == "rev-parse" and args[2] == "--verify" then
      return { ok = true, code = 0, stdout = base_sha .. "\n", stderr = "" }
    end
    if args[1] == "for-each-ref" then
      return {
        ok = true,
        code = 0,
        stdout = "refs/remotes/origin/main\t\tcommit\t" .. base_sha .. "\n",
        stderr = "",
      }
    end
    if args[1] == "rev-list" then
      return { ok = true, code = 0, stdout = "0\t1\n", stderr = "" }
    end
    if args[1] == "merge-tree" then
      return { ok = true, code = 0, stdout = "tree\n", stderr = "" }
    end
    return nil
  end
end

local function build_live_confirmation(pr, ws_id, opts)
  local pf = pr.preflight(ws_id, { base_ref = opts.base_ref, remote = opts.remote })
  return pr.build_confirmation(pf, {
    title = opts.title,
    body = opts.body,
    draft = opts.draft == true,
  }),
    pf
end

local function open_preview(pr, ws_id)
  local created, err = pr.create(ws_id, {
    base_ref = "main",
    silent = true,
    ephemeral_runner = function()
      return { ok = true, text = "TITLE: Initial PR\n\n## Summary\n- initial" }
    end,
  })
  assert(created and created.preview and not err, "preview create failed: " .. tostring(err))
  return created.preview
end

suite.test("L4 entry points wire PidePrCreate command and Create PR menu item", function()
  local cmds = vim.api.nvim_get_commands({})
  assert(cmds.PidePrCreate ~= nil, ":PidePrCreate must be registered")

  local found_menu = false
  for _, item in ipairs(require("pide.menus").list_items()) do
    if item.id == "create_pr" and item.label == "Create PR" and item.group == "pr" then
      found_menu = true
    end
  end
  helpers.assert_eq(found_menu, true)
end)

suite.test(
  "preflight passes on clean pushed branch ahead of bare origin within spawn budget",
  function()
    helpers.with_workspace({ prefix = "pr-clean", skip_git_cache_refresh = true }, function(ctx)
      local pr = require("pide.pr")
      local mock = fx.make_gh_router()
      pr.set_gh_runner(mock.gh_runner)

      fx.attach_bare_origin(ctx.repo, ctx.run_dir)
      local head_sha =
        fx.commit_feature_file(ctx.repo, "feat/clean", "app.lua", { "return 10" }, "feat: update")
      helpers.git(ctx.repo, "push", "-u", "origin", "feat/clean")

      local tracker = helpers.track_git_spawns(ctx)
      local pf = pr.preflight(ctx.ws.id)
      tracker.stop()

      helpers.assert_eq(pf.ok, true)
      helpers.assert_eq(#pf.blockers, 0)
      helpers.assert_eq(#pf.warnings, 0)
      helpers.assert_eq(pf.branch, "feat/clean")
      helpers.assert_eq(pf.upstream, "origin/feat/clean")
      helpers.assert_eq(pf.base_ref, "origin/main")
      helpers.assert_eq(pf.head_ref, head_sha)
      helpers.assert_eq(pf.ahead, 1)
      helpers.assert_eq(pf.behind, 0)
      helpers.assert_eq(mock.calls.auth + mock.calls.repo_view, 2)
      assert(tracker.count() <= 6, "expected <= 6 git spawns, got " .. tostring(tracker.count()))
    end)
  end
)

suite.test(
  "preflight detects dirty tree, zero commits ahead, and unpushed warnings on real git",
  function()
    helpers.with_workspace({ prefix = "pr-dirty-unp", skip_git_cache_refresh = true }, function(ctx)
      local pr = require("pide.pr")
      pr.set_gh_runner(fx.make_gh_router().gh_runner)

      helpers.git(ctx.repo, "checkout", "-b", "feat/state")
      vim.fn.writefile({ "-- uncommitted" }, ctx.repo .. "/app.lua")

      local pf_dirty = pr.preflight(ctx.ws.id, { base_ref = "main" })
      helpers.assert_eq(pf_dirty.ok, false)
      helpers.assert_contains(pf_dirty.blockers, "dirty_tree")
      helpers.assert_contains(pf_dirty.blockers, "no_commits_ahead")

      helpers.git(ctx.repo, "add", "app.lua")
      helpers.git(ctx.repo, "commit", "-m", "feat: commit 1")
      local pf_no_up = pr.preflight(ctx.ws.id, { base_ref = "main" })
      helpers.assert_eq(pf_no_up.ok, true)
      helpers.assert_contains(pf_no_up.warnings, "no_upstream")

      fx.attach_bare_origin(ctx.repo, ctx.run_dir)
      helpers.git(ctx.repo, "push", "-u", "origin", "feat/state")
      vim.fn.writefile({ "return 2" }, ctx.repo .. "/app.lua")
      helpers.git(ctx.repo, "add", "app.lua")
      helpers.git(ctx.repo, "commit", "-m", "feat: commit 2")

      local pf_ahead = pr.preflight(ctx.ws.id, { base_ref = "origin/main" })
      helpers.assert_eq(pf_ahead.ok, true)
      helpers.assert_contains(pf_ahead.warnings, "unpushed_commits")
    end)
  end
)

suite.test("preflight detects real base merge conflict and clean base behind", function()
  helpers.with_workspace(
    { prefix = "pr-base-diverge", skip_git_cache_refresh = true },
    function(ctx)
      local pr = require("pide.pr")
      pr.set_gh_runner(fx.make_gh_router().gh_runner)

      fx.commit_feature_file(
        ctx.repo,
        "feat/clean-behind",
        "branch_only.lua",
        { "return 'b'" },
        "feat: b"
      )
      helpers.git(ctx.repo, "checkout", "main")
      vim.fn.writefile({ "return 'base'" }, ctx.repo .. "/base_only.lua")
      helpers.git(ctx.repo, "add", "base_only.lua")
      helpers.git(ctx.repo, "commit", "-m", "main: base_only")

      helpers.git(ctx.repo, "checkout", "feat/clean-behind")
      local pf_behind = pr.preflight(ctx.ws.id, { base_ref = "main" })
      helpers.assert_eq(pf_behind.ok, true)
      helpers.assert_eq(pf_behind.has_conflicts, false)
      helpers.assert_contains(pf_behind.warnings, "base_behind")

      vim.fn.writefile({ "return 'branch-conflict'" }, ctx.repo .. "/app.lua")
      helpers.git(ctx.repo, "add", "app.lua")
      helpers.git(ctx.repo, "commit", "-m", "feat: conflict")
      helpers.git(ctx.repo, "checkout", "main")
      vim.fn.writefile({ "return 'main-conflict'" }, ctx.repo .. "/app.lua")
      helpers.git(ctx.repo, "add", "app.lua")
      helpers.git(ctx.repo, "commit", "-m", "main: conflict")
      helpers.git(ctx.repo, "checkout", "feat/clean-behind")

      local pf_conf = pr.preflight(ctx.ws.id, { base_ref = "main" })
      helpers.assert_eq(pf_conf.ok, false)
      helpers.assert_eq(pf_conf.has_conflicts, true)
      helpers.assert_contains(pf_conf.blockers, "base_conflict")
      assert(not vim.tbl_contains(pf_conf.warnings, "base_behind"))
    end
  )
end)

suite.test("preflight preserves valid upstream when status.aheadBehind is false", function()
  helpers.with_workspace({ prefix = "pr-ab-false", skip_git_cache_refresh = true }, function(ctx)
    local pr = require("pide.pr")
    local preflight = require("pide.pr.preflight")
    pr.set_gh_runner(fx.make_gh_router().gh_runner)

    fx.attach_bare_origin(ctx.repo, ctx.run_dir)
    fx.commit_feature_file(ctx.repo, "feat/ab-false", "ab.lua", { "return 1" }, "feat: ab")
    helpers.git(ctx.repo, "push", "-u", "origin", "feat/ab-false")
    helpers.git(ctx.repo, "config", "status.aheadBehind", "false")

    local pf = pr.preflight(ctx.ws.id)
    helpers.assert_eq(pf.ok, true)
    helpers.assert_eq(pf.upstream, "origin/feat/ab-false")
    helpers.assert_eq(pf.unpushed, false)

    vim.fn.writefile({ "return 2" }, ctx.repo .. "/ab.lua")
    helpers.git(ctx.repo, "add", "ab.lua")
    helpers.git(ctx.repo, "commit", "-m", "feat: unpushed")
    local st = preflight.read_worktree_state(ctx.repo)
    helpers.assert_eq(st.upstream, "origin/feat/ab-false")
    helpers.assert_eq(st.unpushed_count, 1)
  end)
end)

suite.test("read_worktree_state handles unborn HEAD and non-git directories on real git", function()
  helpers.with_workspace({
    prefix = "pr-unborn-nongit",
    external_temp = true,
    setup = false,
    create_repo = false,
  }, function(ctx)
    local preflight = require("pide.pr.preflight")
    local st_nongit = preflight.read_worktree_state(ctx.run_dir)
    helpers.assert_eq(st_nongit.ok, false)
    helpers.assert_eq(st_nongit.not_git, true)

    local empty_repo = ctx.run_dir .. "/empty"
    assert(vim.fn.mkdir(empty_repo, "p") == 1)
    helpers.git(empty_repo, "init", "-b", "main", "--template=" .. tests_dir .. "/git_template")
    local st = preflight.read_worktree_state(empty_repo)
    helpers.assert_eq(st.ok, true)
    helpers.assert_eq(st.head_sha, nil)
    helpers.assert_eq(st.branch, "main")
    helpers.assert_eq(st.dirty, false)
  end)
end)

suite.test("read_worktree_state handles detached HEAD and gone upstream on real git", function()
  helpers.with_workspace({ prefix = "pr-det-gone", skip_git_cache_refresh = true }, function(ctx)
    local preflight = require("pide.pr.preflight")
    fx.attach_bare_origin(ctx.repo, ctx.run_dir)
    local sha =
      fx.commit_feature_file(ctx.repo, "feat/gone", "gone.lua", { "return 1" }, "feat: gone")
    helpers.git(ctx.repo, "push", "-u", "origin", "feat/gone")
    helpers.git(ctx.repo, "push", "origin", "--delete", "feat/gone")

    local st_gone = preflight.read_worktree_state(ctx.repo)
    helpers.assert_eq(st_gone.branch, "feat/gone")
    helpers.assert_eq(st_gone.upstream, nil)

    helpers.git(ctx.repo, "checkout", "--detach", "HEAD")
    local st_det = preflight.read_worktree_state(ctx.repo)
    helpers.assert_eq(st_det.branch, nil)
    helpers.assert_eq(st_det.head_sha, sha)
  end)
end)

suite.test("resolve_remote_info applies matching and skips unrelated insteadOf config", function()
  helpers.with_workspace({ prefix = "pr-insteadof", skip_git_cache_refresh = true }, function(ctx)
    local pr_gh = require("pide.pr.gh")
    helpers.git(ctx.repo, "remote", "add", "origin", "https://git-rewrite.test/org/repo.git")
    helpers.git(ctx.repo, "config", "url.ssh://git@other.test/.insteadOf", "https://other.test/")

    local t1 = helpers.track_git_spawns(ctx)
    local info1 = pr_gh.resolve_remote_info(ctx.repo, "main", nil, nil)
    t1.stop()
    helpers.assert_eq(info1.push_url, "https://git-rewrite.test/org/repo.git")
    helpers.assert_eq(t1.count(), 1)

    helpers.git(
      ctx.repo,
      "config",
      "url.ssh://git@push.test/.pushInsteadOf",
      "https://git-rewrite.test/"
    )
    local t2 = helpers.track_git_spawns(ctx)
    local info2 = pr_gh.resolve_remote_info(ctx.repo, "main", nil, nil)
    t2.stop()
    helpers.assert_eq(info2.remote_url, "https://git-rewrite.test/org/repo.git")
    helpers.assert_eq(info2.push_url, "ssh://git@push.test/org/repo.git")
    helpers.assert_eq(t2.count(), 2)

    helpers.git(ctx.repo, "config", "--unset", "url.ssh://git@push.test/.pushInsteadOf")
    helpers.git(
      ctx.repo,
      "config",
      "url.ssh://git@both.test/.insteadOf",
      "https://git-rewrite.test/"
    )
    local info3 = pr_gh.resolve_remote_info(ctx.repo, "main", nil, nil)
    helpers.assert_eq(info3.remote_url, "ssh://git@both.test/org/repo.git")
    helpers.assert_eq(info3.push_url, "ssh://git@both.test/org/repo.git")
  end)
end)

suite.test(
  "compose discovers PR templates in precedence order with merge_base diff scope",
  function()
    helpers.with_workspace({ prefix = "pr-compose", skip_git_cache_refresh = true }, function(ctx)
      local pr = require("pide.pr")
      helpers.git(ctx.repo, "checkout", "-b", "feat/template")
      assert(vim.fn.mkdir(ctx.repo .. "/docs", "p") == 1)
      vim.fn.writefile({ "## Docs Template" }, ctx.repo .. "/docs/pull_request_template.md")
      vim.fn.writefile({ "return 7" }, ctx.repo .. "/module.lua")
      helpers.git(ctx.repo, "add", "docs/pull_request_template.md", "module.lua")
      helpers.git(ctx.repo, "commit", "-m", "feat: add module")

      helpers.git(ctx.repo, "checkout", "main")
      vim.fn.writefile({ "return 'base'" }, ctx.repo .. "/unrelated_base.lua")
      helpers.git(ctx.repo, "add", "unrelated_base.lua")
      helpers.git(ctx.repo, "commit", "-m", "main: unrelated")
      helpers.git(ctx.repo, "checkout", "feat/template")

      local captured = nil
      local d1 = assert(pr.compose(ctx.ws.id, {
        base_ref = "main",
        extra_evidence = { "make test passed" },
        ephemeral_runner = function(opts)
          captured = opts.prompt
          return { ok = true, text = "TITLE: Template PR\n\n## Summary\n- ok" }
        end,
      }))
      helpers.assert_eq(d1.source, "pi")
      helpers.assert_eq(d1.template_path, "docs/pull_request_template.md")
      helpers.assert_contains(captured, "## Docs Template")
      helpers.assert_contains(captured, "make test passed")
      assert(not captured:find("unrelated_base.lua", 1, true))

      assert(vim.fn.mkdir(ctx.repo .. "/.github", "p") == 1)
      vim.fn.writefile({ "## GitHub Template" }, ctx.repo .. "/.github/pull_request_template.md")
      local d2 = assert(pr.compose(ctx.ws.id, {
        base_ref = "main",
        ephemeral_runner = function(opts)
          captured = opts.prompt
          return { ok = true, text = "TITLE: Primary\n\n## Summary\n- ok" }
        end,
      }))
      helpers.assert_eq(d2.template_path, ".github/pull_request_template.md")
      helpers.assert_contains(captured, "## GitHub Template")
    end)
  end
)

suite.test("compose falls back deterministically and gates UI Media on local paths", function()
  helpers.with_workspace({ prefix = "pr-compose-fb", skip_git_cache_refresh = true }, function(ctx)
    local pr = require("pide.pr")
    helpers.git(ctx.repo, "checkout", "-b", "feat/fb")
    assert(vim.fn.mkdir(ctx.repo .. "/assets", "p") == 1)
    vim.fn.writefile({ "png" }, ctx.repo .. "/assets/preview.png")
    vim.fn.writefile({ "return true" }, ctx.repo .. "/ui.lua")
    helpers.git(ctx.repo, "add", "assets/preview.png", "ui.lua")
    helpers.git(ctx.repo, "commit", "-m", "feat: add UI feature")

    local fb = assert(pr.compose(ctx.ws.id, {
      base_ref = "main",
      extra_evidence = "make check passed",
      ephemeral_runner = function()
        return { ok = false, reason = "timeout", error = "ephemeral timed out" }
      end,
    }))
    helpers.assert_eq(fb.source, "fallback")
    helpers.assert_eq(fb.title, "feat: add UI feature")
    helpers.assert_contains(fb.body, "make check passed")
    assert(not fb.body:find("## UI Media", 1, true))

    local with_media = assert(pr.compose(ctx.ws.id, {
      base_ref = "main",
      media = { ctx.repo .. "/assets/preview.png", ctx.run_dir .. "/escape.png" },
      ephemeral_runner = function()
        return { ok = true, text = "TITLE: Media PR\n\n## Summary\n- ui" }
      end,
    }))
    helpers.assert_eq(with_media.media, { "assets/preview.png" })
    helpers.assert_contains(with_media.body, "## UI Media")
    assert(not with_media.body:find("escape.png", 1, true))
  end)
end)

suite.test(
  "preview float edits title, body, draft mode, and discovers/syncs workspace images",
  function()
    helpers.with_workspace(
      { prefix = "pr-preview-ui", skip_git_cache_refresh = true },
      function(ctx)
        local pr = require("pide.pr")
        pr.set_gh_runner(fx.make_gh_router().gh_runner)

        helpers.git(ctx.repo, "checkout", "-b", "feat/preview-ui")
        assert(vim.fn.mkdir(ctx.repo .. "/assets", "p") == 1)
        vim.fn.writefile({ "return 1" }, ctx.repo .. "/view.lua")
        vim.fn.writefile({ "png" }, ctx.repo .. "/assets/screen.png")
        vim.fn.writefile({ "webp" }, ctx.repo .. "/assets/demo.webp")
        helpers.git(ctx.repo, "add", "view.lua", "assets/screen.png", "assets/demo.webp")
        helpers.git(ctx.repo, "commit", "-m", "feat: preview")
        vim.fn.writefile({ "ignored" }, ctx.repo .. "/.git/secret.png")
        vim.fn.writefile({ "ignored" }, ctx.repo .. "/.pide/internal.png")

        local preview = open_preview(pr, ctx.ws.id)
        helpers.assert_eq(preview.discover_images(), { "assets/demo.webp", "assets/screen.png" })

        vim.api.nvim_buf_set_lines(preview.buf, 0, -1, false, {
          "Title: Edited PR Title",
          "",
          "## Summary",
          "- custom manual edit",
        })
        helpers.assert_eq(preview.toggle_draft(), true)

        local picker = assert(preview.open_media_picker())
        picker.confirm()
        local st1 = preview.get_state()
        helpers.assert_eq(st1.title, "Edited PR Title")
        helpers.assert_eq(st1.draft, true)
        helpers.assert_eq(st1.media, { "assets/demo.webp" })
        helpers.assert_contains(st1.body, "## UI Media")

        local bad = preview.toggle_media(ctx.run_dir .. "/escape.png")
        helpers.assert_eq(bad, nil)
        assert(preview.toggle_media("assets/demo.webp"))
        assert(not preview.get_state().body:find("## UI Media", 1, true))
        preview.close({ restore_focus = false })
        helpers.assert_eq(pr.current_preview(), nil)
      end
    )
  end
)

suite.test("create authorization picker gates push/create and handles cancel cleanly", function()
  helpers.with_workspace({ prefix = "pr-auth-flow", skip_git_cache_refresh = true }, function(ctx)
    local pr = require("pide.pr")
    local push_calls = {}
    pr.set_push_runner(function(args)
      table.insert(push_calls, args)
      return { ok = true, code = 0, stdout = "pushed" }
    end)
    local mock = fx.make_gh_router()
    pr.set_gh_runner(mock.gh_runner)

    local head_sha =
      fx.commit_feature_file(ctx.repo, "feat/auth-flow", "auth.lua", { "return 1" }, "feat: auth")
    local submitted_res = nil
    local preview = assert(pr.create(ctx.ws.id, {
      base_ref = "main",
      draft = true,
      silent = true,
      ephemeral_runner = function()
        return { ok = true, text = "TITLE: Auth Flow PR\n\n## Summary\n- gated push" }
      end,
      on_submit = function(res)
        submitted_res = res
      end,
    })).preview

    local auth_cancel = assert(preview.request_submit())
    helpers.assert_contains(
      helpers.buf_text(auth_cancel.buf),
      "git push origin " .. head_sha:sub(1, 7)
    )
    auth_cancel.confirm()
    helpers.assert_eq(#push_calls, 0)
    helpers.assert_eq(preview.is_open(), true)

    local auth_ok = assert(preview.request_submit())
    auth_ok.move(1)
    auth_ok.confirm()
    helpers.assert_eq(preview.is_open(), false)
    helpers.assert_eq(
      table.concat(push_calls[1], " "),
      "push origin " .. head_sha .. ":refs/heads/feat/auth-flow"
    )
    helpers.assert_eq(fx.has_flag(mock.calls.create[1].args, "--draft"), true)
    helpers.assert_eq(submitted_res.outcome, "created")
    helpers.assert_eq(submitted_res.pushed, true)
  end)
end)

suite.test(
  "preview invalidates prior confirmation on edit, cancel, and workspace switch",
  function()
    helpers.with_workspace({ prefix = "pr-prev-inv", skip_git_cache_refresh = true }, function(ctx)
      local pr = require("pide.pr")
      local workspace = require("pide.workspace")
      local rec = helpers.make_recording_pr_runners()
      pr.set_gh_runner(rec.gh_runner)
      pr.set_push_runner(rec.push_runner)
      pr.set_remote_head_runner(rec.remote_head_runner)

      helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
      fx.commit_feature_file(ctx.repo, "feat/prev-inv", "p.lua", { "return 1" }, "feat: inv")

      local preview = open_preview(pr, ctx.ws.id)
      local snap1 = preview.get_confirmation()
      preview.set_title("Updated Title")
      local snap2 = preview.get_confirmation()
      assert(snap2.version > snap1.version)

      local stale = pr.submit(ctx.ws.id, {
        title = snap1.title,
        body = snap1.body,
        base_ref = "main",
        draft = snap1.draft,
        authorized = true,
        confirmation = snap1,
      })
      helpers.assert_eq(stale.outcome, "confirmation_invalidated")

      local auth_cancel = assert(preview.request_submit())
      auth_cancel.confirm()
      local after_auth_cancel = pr.submit(ctx.ws.id, {
        title = snap2.title,
        body = snap2.body,
        base_ref = "main",
        draft = snap2.draft,
        authorized = true,
        confirmation = snap2,
      })
      helpers.assert_eq(after_auth_cancel.outcome, "confirmation_invalidated")

      local snap3 = preview.get_confirmation()
      preview.cancel()
      local after_cancel = pr.submit(ctx.ws.id, {
        title = snap3.title,
        body = snap3.body,
        base_ref = "main",
        draft = snap3.draft,
        authorized = true,
        confirmation = snap3,
      })
      helpers.assert_eq(after_cancel.outcome, "confirmation_invalidated")

      local preview2 = open_preview(pr, ctx.ws.id)
      local repo2 = helpers.make_git_repo(ctx.run_dir, "repo-switch")
      local ws2 =
        assert(workspace.attach_external(repo2, { silent = true, skip_git_cache_refresh = true }))
      assert(workspace.switch(ws2.id))
      helpers.assert_eq(preview2.get_state().invalidated, true)
      local sw_picker, sw_err = preview2.request_submit()
      helpers.assert_eq(sw_picker, nil)
      helpers.assert_eq(sw_err, "workspace_switched")
      helpers.assert_eq(rec.counts.push + rec.counts.pr_create, 0)
      preview2.close({ restore_focus = false })
    end)
  end
)

suite.test("preview preserves draft and invalidates session on confirm-to-push drift", function()
  helpers.with_workspace({ prefix = "pr-prev-drift", skip_git_cache_refresh = true }, function(ctx)
    local pr = require("pide.pr")
    local rec = helpers.make_recording_pr_runners()
    pr.set_gh_runner(rec.gh_runner)
    pr.set_push_runner(rec.push_runner)
    pr.set_remote_head_runner(rec.remote_head_runner)

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    fx.commit_feature_file(ctx.repo, "feat/prev-drift", "dp.lua", { "return 1" }, "feat: initial")

    local last_res = nil
    local preview = assert(pr.create(ctx.ws.id, {
      base_ref = "main",
      silent = true,
      ephemeral_runner = function()
        return { ok = true, text = "TITLE: Drift PR\n\n## Summary\n- drift" }
      end,
      on_submit = function(res)
        last_res = res
      end,
    })).preview
    preview.set_title("Keep Draft Title")

    local auth = assert(preview.request_submit())
    fx.commit_file(ctx.repo, "dp.lua", { "return 2" }, "feat: confirm-to-push drift")
    auth.move(1)
    auth.confirm()

    helpers.assert_eq(last_res.outcome, "confirmation_mismatch")
    helpers.assert_eq(preview.is_open(), true)
    helpers.assert_eq(preview.get_state().title, "Keep Draft Title")
    helpers.assert_eq(preview.get_state().invalidated, true)
    helpers.assert_eq(rec.counts.push + rec.counts.pr_create, 0)
    preview.close({ restore_focus = false })
  end)
end)

suite.test("preview retries push_failed and invalidates session on create_unknown", function()
  helpers.with_workspace({ prefix = "pr-prev-retry", skip_git_cache_refresh = true }, function(ctx)
    local pr = require("pide.pr")
    local push_n = 0
    local create_mode = "ok"
    local rec = helpers.make_recording_pr_runners({
      push_handler = function()
        push_n = push_n + 1
        if push_n == 1 then
          return { ok = false, code = 1, stderr = "transient network error" }
        end
        return { ok = true, code = 0, stdout = "" }
      end,
      gh_handler = function(args)
        if args[1] == "pr" and args[2] == "create" and create_mode == "timeout" then
          return { ok = false, code = -1, timed_out = true, error = "gh timed out" }
        end
        if args[1] == "pr" and args[2] == "list" then
          return { ok = true, code = 0, stdout = "[]" }
        end
        return fx.make_gh_router().gh_runner(args)
      end,
    })
    pr.set_gh_runner(rec.gh_runner)
    pr.set_push_runner(rec.push_runner)
    pr.set_remote_head_runner(rec.remote_head_runner)

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    fx.commit_feature_file(ctx.repo, "feat/retry", "rp.lua", { "return 1" }, "feat: retry")

    local last_res = nil
    local preview = assert(pr.create(ctx.ws.id, {
      base_ref = "main",
      silent = true,
      ephemeral_runner = function()
        return { ok = true, text = "TITLE: Retry PR\n\n## Summary\n- retry" }
      end,
      on_submit = function(res)
        last_res = res
      end,
    })).preview
    local id_before = preview.get_confirmation().confirmation_id

    local p1 = assert(preview.request_submit())
    p1.move(1)
    p1.confirm()
    helpers.assert_eq(last_res.outcome, "push_failed")
    helpers.assert_eq(preview.get_state().invalidated, false)
    assert(preview.get_confirmation().confirmation_id ~= id_before)

    create_mode = "timeout"
    local p2 = assert(preview.request_submit())
    p2.move(1)
    p2.confirm()
    helpers.assert_eq(last_res.outcome, "create_unknown")
    helpers.assert_eq(preview.get_state().invalidated_reason, "create_unknown")
    local blocked, err = preview.request_submit()
    helpers.assert_eq(blocked, nil)
    helpers.assert_eq(err, "create_unknown")
    preview.cancel()
  end)
end)

suite.test(
  "submit rejects unauthorized, missing confirmation, and unknown ws_id with zero writes",
  function()
    helpers.with_workspace(
      { prefix = "pr-submit-gates", skip_git_cache_refresh = true },
      function(ctx)
        local pr = require("pide.pr")
        local rec = helpers.make_recording_pr_runners()
        pr.set_gh_runner(rec.gh_runner)
        pr.set_push_runner(rec.push_runner)

        local unauth, e1 = pr.submit(ctx.ws.id, { title = "T", body = "B", authorized = false })
        helpers.assert_eq(unauth.outcome, "unauthorized")
        helpers.assert_eq(e1, "pr_submit_unauthorized")

        local miss, e2 = pr.submit(ctx.ws.id, { title = "Keep", body = "B", authorized = true })
        helpers.assert_eq(miss.outcome, "confirmation_missing")
        helpers.assert_eq(e2, "missing_confirmation")
        helpers.assert_eq(miss.preserved_draft.title, "Keep")

        helpers.assert_contains(pr.preflight("ws-nope").blockers[1], "not found")
        local _, comp_err = pr.compose("ws-nope")
        helpers.assert_contains(comp_err, "not found")
        local _, sub_err = pr.submit("ws-nope", { authorized = true, title = "T", body = "B" })
        helpers.assert_contains(sub_err, "not found")
        helpers.assert_eq(rec.counts.gh + rec.counts.push, 0)
      end
    )
  end
)

suite.test(
  "submit pins push SHA to push_url without force and skips push when already pushed",
  function()
    helpers.with_workspace(
      { prefix = "pr-pinned-push", skip_git_cache_refresh = true },
      function(ctx)
        local pr = require("pide.pr")
        local rec = helpers.make_recording_pr_runners()
        pr.set_gh_runner(rec.gh_runner)
        pr.set_push_runner(rec.push_runner)
        pr.set_remote_head_runner(rec.remote_head_runner)

        local bare = fx.attach_bare_origin(ctx.repo, ctx.run_dir)
        helpers.git(
          ctx.repo,
          "remote",
          "set-url",
          "--push",
          "origin",
          "https://push.ex/pide-test/demo.git"
        )
        local sha =
          fx.commit_feature_file(ctx.repo, "feat/pinned", "pin.lua", { "return 1" }, "feat: pinned")

        local conf1 = build_live_confirmation(
          pr,
          ctx.ws.id,
          { title = "Pinned", body = "B", base_ref = "origin/main" }
        )
        local r1, e1 = pr.submit(ctx.ws.id, {
          title = "Pinned",
          body = "B",
          base_ref = "origin/main",
          authorized = true,
          confirmation = conf1,
        })
        helpers.assert_eq(e1, nil)
        helpers.assert_eq(r1.outcome, "created")
        helpers.assert_eq(r1.verified, true)
        helpers.assert_eq(r1.pushed, true)

        local push_argv = nil
        for _, item in ipairs(rec.records) do
          if item.kind == "push" then
            push_argv = item.argv
          end
        end
        helpers.assert_eq(
          push_argv,
          { "push", "https://push.ex/pide-test/demo.git", sha .. ":refs/heads/feat/pinned" }
        )

        helpers.git(ctx.repo, "remote", "set-url", "--push", "origin", bare)
        helpers.git(ctx.repo, "push", "-u", "origin", "feat/pinned")
        local conf2 = build_live_confirmation(pr, ctx.ws.id, { title = "Ready", body = "B" })
        local r2 = pr.submit(
          ctx.ws.id,
          { title = "Ready", body = "B", authorized = true, confirmation = conf2 }
        )
        helpers.assert_eq(r2.outcome, "created")
        helpers.assert_eq(r2.pushed, false)
        helpers.assert_eq(rec.counts.push, 1)
      end
    )
  end
)

suite.test("submit blocks confirmation drift on git commit, push URL, and workspace", function()
  helpers.with_workspace({ prefix = "pr-drift-all", skip_git_cache_refresh = true }, function(ctx)
    local pr = require("pide.pr")
    local workspace = require("pide.workspace")
    local rec = helpers.make_recording_pr_runners()
    pr.set_gh_runner(rec.gh_runner)
    pr.set_push_runner(rec.push_runner)
    pr.set_remote_head_runner(rec.remote_head_runner)

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    fx.commit_feature_file(ctx.repo, "feat/drift", "d.lua", { "return 1" }, "feat: drift")
    local conf, stale_pf =
      build_live_confirmation(pr, ctx.ws.id, { title = "T", body = "B", base_ref = "main" })

    helpers.git(
      ctx.repo,
      "remote",
      "set-url",
      "--push",
      "origin",
      "https://github.com/hijack/demo.git"
    )
    local r_url = pr.submit(
      ctx.ws.id,
      { title = "T", body = "B", base_ref = "main", authorized = true, confirmation = conf }
    )
    helpers.assert_eq(r_url.outcome, "confirmation_mismatch")
    assert(r_url.diff.push_url ~= nil)

    helpers.git(
      ctx.repo,
      "remote",
      "set-url",
      "--push",
      "origin",
      "https://github.com/pide-test/demo.git"
    )
    vim.fn.writefile({ "return 2" }, ctx.repo .. "/d.lua")
    helpers.git(ctx.repo, "add", "d.lua")
    helpers.git(ctx.repo, "commit", "-m", "feat: new commit")
    vim.fn.writefile({ "-- dirty" }, ctx.repo .. "/untracked.lua")
    local r_commit = pr.submit(ctx.ws.id, {
      title = "T",
      body = "B",
      base_ref = "main",
      authorized = true,
      preflight = stale_pf,
      confirmation = conf,
    })
    helpers.assert_contains(r_commit.blockers, "dirty_tree")
    assert(r_commit.diff.head_sha ~= nil)

    local repo2 = helpers.make_git_repo(ctx.run_dir, "repo-two")
    fx.commit_feature_file(repo2, "feat/drift", "d.lua", { "return 1" }, "feat: drift")
    local ws2 =
      assert(workspace.attach_external(repo2, { silent = true, skip_git_cache_refresh = true }))
    local r_ws = pr.submit(
      ws2.id,
      { title = "T", body = "B", base_ref = "main", authorized = true, confirmation = conf }
    )
    helpers.assert_eq(r_ws.outcome, "confirmation_mismatch")
    assert(r_ws.diff.ws_id ~= nil)
    helpers.assert_eq(rec.counts.push + rec.counts.pr_create, 0)
  end)
end)

suite.test("submit blocks confirmation drift on branch, base_branch, and base_sha", function()
  local base_sha = fx.SHA_B
  fx.with_unit_env({
    git_raw = make_submit_unit_git_raw(function()
      return base_sha
    end),
  }, function(env)
    local pr = require("pide.pr")
    local rec = helpers.make_recording_pr_runners()
    pr.set_gh_runner(rec.gh_runner)
    pr.set_push_runner(rec.push_runner)
    pr.set_remote_head_runner(rec.remote_head_runner)

    local conf =
      build_live_confirmation(pr, env.ws.id, { title = "T", body = "B", base_ref = "main" })

    env.state.branch = "feat/other"
    local r_br = pr.submit(
      env.ws.id,
      { title = "T", body = "B", base_ref = "main", authorized = true, confirmation = conf }
    )
    helpers.assert_eq(r_br.outcome, "confirmation_mismatch")
    assert(r_br.diff.branch ~= nil)

    env.state.branch = "feat/demo"
    base_sha = fx.SHA_C
    local r_base_sha = pr.submit(
      env.ws.id,
      { title = "T", body = "B", base_ref = "main", authorized = true, confirmation = conf }
    )
    helpers.assert_eq(r_base_sha.outcome, "confirmation_mismatch")
    assert(r_base_sha.diff.base_sha ~= nil)

    base_sha = fx.SHA_B
    local r_base = pr.submit(
      env.ws.id,
      { title = "T", body = "B", base_ref = "release", authorized = true, confirmation = conf }
    )
    helpers.assert_eq(r_base.outcome, "confirmation_mismatch")
    assert(r_base.diff.base_branch ~= nil)
    helpers.assert_eq(rec.counts.push + rec.counts.pr_create, 0)
  end)
end)

suite.test(
  "submit aborts on post-push drift, looks up create_unknown, and flags view mismatch",
  function()
    helpers.with_workspace(
      { prefix = "pr-post-checks", skip_git_cache_refresh = true },
      function(ctx)
        local pr = require("pide.pr")
        helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
        local sha =
          fx.commit_feature_file(ctx.repo, "feat/post", "p.lua", { "return 1" }, "feat: post")
        local remote_sha = fx.SHA_D
        local create_mode = "ok"

        local rec = helpers.make_recording_pr_runners({
          remote_head_handler = function(_, ro)
            return {
              ok = true,
              code = 0,
              stdout = remote_sha .. "\t" .. tostring(ro.target_ref) .. "\n",
            }
          end,
          gh_handler = function(args)
            if args[1] == "pr" and args[2] == "create" then
              if create_mode == "timeout" then
                return { ok = false, code = -1, timed_out = true, error = "gh timed out" }
              end
              return { ok = true, code = 0, stdout = "https://github.com/pide-test/demo/pull/99\n" }
            end
            if args[1] == "pr" and args[2] == "list" then
              return {
                ok = true,
                code = 0,
                stdout = vim.json.encode({
                  fx.pr_payload({ number = 88, headRefName = "feat/post", headRefOid = sha }),
                }),
              }
            end
            if args[1] == "pr" and args[2] == "view" then
              return {
                ok = true,
                code = 0,
                stdout = fx.pr_json({
                  number = 99,
                  headRefName = "feat/post",
                  headRefOid = fx.SHA_C,
                }),
              }
            end
            return fx.make_gh_router().gh_runner(args)
          end,
        })
        pr.set_gh_runner(rec.gh_runner)
        pr.set_push_runner(rec.push_runner)
        pr.set_remote_head_runner(rec.remote_head_runner)

        local conf = build_live_confirmation(
          pr,
          ctx.ws.id,
          { title = "Post PR", body = "B", base_ref = "main" }
        )
        local r_drift = pr.submit(ctx.ws.id, {
          title = "Post PR",
          body = "B",
          base_ref = "main",
          authorized = true,
          confirmation = conf,
        })
        helpers.assert_eq(r_drift.outcome, "create_failed")
        helpers.assert_eq(r_drift.pushed, true)
        assert(r_drift.diff.remote_head_sha ~= nil)

        remote_sha = sha
        create_mode = "timeout"
        local r_unk = pr.submit(ctx.ws.id, {
          title = "Post PR",
          body = "B",
          base_ref = "main",
          authorized = true,
          confirmation = conf,
        })
        helpers.assert_eq(r_unk.outcome, "create_unknown")
        helpers.assert_eq(r_unk.existing_pr.number, 88)
        helpers.assert_eq(rec.counts.pr_create, 1)

        create_mode = "ok"
        local r_mis = pr.submit(ctx.ws.id, {
          title = "Post PR",
          body = "B",
          base_ref = "main",
          authorized = true,
          confirmation = conf,
        })
        helpers.assert_eq(r_mis.outcome, "created")
        helpers.assert_eq(r_mis.verified, false)
        assert(r_mis.verification.diff.head_sha ~= nil)
      end
    )
  end
)

suite.test("submit preserves non-fast-forward protection against local bare remote", function()
  helpers.with_workspace({ prefix = "pr-nff-local", skip_git_cache_refresh = true }, function(ctx)
    local pr = require("pide.pr")
    local rec = helpers.make_recording_pr_runners()
    pr.set_gh_runner(rec.gh_runner)

    local bare = fx.attach_bare_origin(ctx.repo, ctx.run_dir)
    fx.commit_feature_file(ctx.repo, "feat/nff", "nff.lua", { "return 1" }, "feat: first")
    helpers.git(ctx.repo, "push", "-u", "origin", "feat/nff")
    local remote_before = helpers.git(bare, "rev-parse", "refs/heads/feat/nff")

    vim.fn.writefile({ "return 2" }, ctx.repo .. "/nff.lua")
    helpers.git(ctx.repo, "add", "nff.lua")
    helpers.git(ctx.repo, "commit", "--amend", "-m", "feat: diverged")

    local conf = build_live_confirmation(pr, ctx.ws.id, {
      title = "Diverged PR",
      body = "## Summary\n- diverged",
      base_ref = "origin/main",
    })
    local res, err = pr.submit(ctx.ws.id, {
      title = "Diverged PR",
      body = "## Summary\n- diverged",
      base_ref = "origin/main",
      authorized = true,
      confirmation = conf,
    })
    assert(err ~= nil)
    helpers.assert_eq(res.outcome, "push_failed")
    helpers.assert_eq(res.pushed, false)
    helpers.assert_eq(rec.counts.pr_create, 0)
    helpers.assert_eq(helpers.git(bare, "rev-parse", "refs/heads/feat/nff"), remote_before)
  end)
end)

suite.run()
