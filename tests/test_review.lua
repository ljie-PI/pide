local pide = require("pide")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local git = helpers.git

local suite = helpers.new_suite("review")

local function with_workspace(prefix, rules_or_fn, maybe_fn)
  local rules = type(rules_or_fn) == "table" and rules_or_fn or nil
  local fn = type(rules_or_fn) == "function" and rules_or_fn or maybe_fn
  local orig_cwd = vim.fn.getcwd()
  helpers.with_workspace({
    prefix = prefix,
    reply_rules = rules,
    skip_git_cache_refresh = true,
  }, function(ctx)
    ctx.on_cleanup("clear columns override", function()
      require("pide.review").set_columns_override(nil)
    end)
    local function restart()
      helpers.reset_all_modules()
      helpers.cleanup_nvim(orig_cwd)
      vim.g.mapleader = " "
      pide.setup({ agent = { command = ctx.cmd } })
    end
    fn(ctx.ws, ctx.repo, {
      run_dir = ctx.run_dir,
      restart = restart,
      on_cleanup = ctx.on_cleanup,
    })
  end)
end

local function commit_app(repo, line2, msg)
  vim.fn.writefile({ "local a = 1", line2, "local c = 3", "return a + b + c" }, repo .. "/app.lua")
  git(repo, "add", "app.lua")
  git(repo, "commit", "-m", msg)
  return git(repo, "rev-parse", "HEAD")
end

suite.test(
  "resolve_scope resolves uncommitted, branch, commit, root, merge_base, and refs",
  function()
    with_workspace("rev-scopes", function(_, repo)
      local review = require("pide.review")

      local root_sha = git(repo, "rev-parse", "HEAD")
      local default_branch = git(repo, "rev-parse", "--abbrev-ref", "HEAD")
      local base_sha = commit_app(repo, "local b = 20", "v2 on base branch")

      git(repo, "checkout", "-b", "feat/review-scopes")
      vim.fn.writefile(
        { "local a = 1", "local b = 20", "local c = 30", "return a + b + c" },
        repo .. "/app.lua"
      )
      git(repo, "add", "app.lua")
      git(repo, "commit", "-m", "feat commit")
      local feat_sha = git(repo, "rev-parse", "HEAD")

      git(repo, "checkout", default_branch)
      vim.fn.writefile({ "local extra = true", "return extra" }, repo .. "/main_only.lua")
      git(repo, "add", "main_only.lua")
      git(repo, "commit", "-m", "diverge default branch")
      git(repo, "checkout", "feat/review-scopes")

      local s_unc = assert(review.resolve_scope(repo, { kind = "uncommitted" }))
      helpers.assert_eq({ s_unc.kind, s_unc.base_ref, s_unc.head_ref }, {
        "uncommitted",
        feat_sha,
        nil,
      })

      local s_unc_pin =
        assert(review.resolve_scope(repo, { kind = "uncommitted", base_ref = base_sha }))
      helpers.assert_eq({ s_unc_pin.base_ref, s_unc_pin.head_ref }, { base_sha, nil })

      local s_branch =
        assert(review.resolve_scope(repo, { kind = "branch", branch = default_branch }))
      helpers.assert_eq({ s_branch.base_ref, s_branch.head_ref }, { base_sha, feat_sha })
      helpers.assert_eq(review.resolve_scope(repo, s_branch).label, s_branch.label)

      local s_commit = assert(review.resolve_scope(repo, { kind = "commit", commit = feat_sha }))
      helpers.assert_eq({ s_commit.base_ref, s_commit.head_ref }, { base_sha, feat_sha })

      local s_root = assert(review.resolve_scope(repo, { kind = "commit", commit = root_sha }))
      helpers.assert_eq({ s_root.base_ref, s_root.head_ref }, { review.EMPTY_TREE_SHA, root_sha })

      local s_mb = assert(review.resolve_scope(repo, {
        kind = "merge_base",
        base_ref = default_branch,
        head_ref = "feat/review-scopes",
      }))
      helpers.assert_eq({ s_mb.base_ref, s_mb.head_ref }, { base_sha, feat_sha })

      local s_refs = assert(review.resolve_scope(repo, {
        kind = "refs",
        base_ref = root_sha,
        head_ref = feat_sha,
      }))
      helpers.assert_eq({ s_refs.base_ref, s_refs.head_ref }, { root_sha, feat_sha })
    end)
  end
)

suite.test("review.open on root commit diffs against EMPTY_TREE_SHA with added files", function()
  with_workspace("rev-root-commit", function(ws, repo)
    local review = require("pide.review")
    local root_sha = git(repo, "rev-parse", "HEAD")

    local snap = assert(review.open({
      ws_id = ws.id,
      scope = { kind = "commit", commit = root_sha },
      silent = true,
    }))
    helpers.assert_eq({ snap.base_ref, snap.head_ref }, { review.EMPTY_TREE_SHA, root_sha })
    assert(#snap.files >= 2)
    helpers.assert_eq(snap.files[1].status, "A")
    review.close()
  end)
end)

suite.test("uncommitted review external refresh tracks HEAD advance", function()
  with_workspace("rev-head-advance", function(ws, repo)
    local review = require("pide.review")
    local workspace = require("pide.workspace")

    local sha_1 = git(repo, "rev-parse", "HEAD")
    vim.fn.writefile({ "local x = 1", "return x" }, repo .. "/extra.lua")
    vim.fn.writefile(
      { "local a = 1", "local b = 20 -- wip", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )

    review.set_columns_override(140)
    local snap = assert(review.open({ ws_id = ws.id, silent = true }))
    helpers.assert_eq({ snap.base_ref, #snap.files }, { sha_1, 2 })

    git(repo, "checkout", "-b", "feat/refresh")
    git(repo, "add", "extra.lua")
    git(repo, "commit", "-m", "add extra")
    local sha_2 = git(repo, "rev-parse", "HEAD")

    workspace.refresh_external_changes(ws.root, { silent = true })
    local refreshed = assert(review.current())
    helpers.assert_eq({ refreshed.base_ref, refreshed.scope.base_ref }, { sha_2, sha_2 })
    helpers.assert_eq({ #refreshed.files, refreshed.files[1].path }, { 1, "app.lua" })
    review.close()
  end)
end)

suite.test("reopening uncommitted review with explicit base_ref updates active scope", function()
  with_workspace("rev-pinned-base", function(ws, repo)
    local review = require("pide.review")

    local sha_1 = git(repo, "rev-parse", "HEAD")
    vim.fn.writefile({ "local x = 1", "return x" }, repo .. "/extra.lua")
    git(repo, "add", "extra.lua")
    git(repo, "commit", "-m", "add extra")
    local sha_2 = git(repo, "rev-parse", "HEAD")

    vim.fn.writefile(
      { "local a = 1", "local b = 20 -- wip", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )

    review.set_columns_override(140)
    local snap = assert(review.open({ ws_id = ws.id, silent = true }))
    helpers.assert_eq({ snap.base_ref, #snap.files }, { sha_2, 1 })

    local pinned = assert(review.open({
      ws_id = ws.id,
      scope = { kind = "uncommitted", base_ref = sha_1 },
      silent = true,
    }))
    helpers.assert_eq(
      { pinned.base_ref, pinned.scope.base_ref, #pinned.files },
      { sha_1, sha_1, 2 }
    )
    review.close()
  end)
end)

suite.test("switching review to branch scope preserves label and diff-tab reopen", function()
  with_workspace("rev-branch-switch", function(ws, repo)
    local review = require("pide.review")
    local ui = require("pide.ui")

    local sha_1 = git(repo, "rev-parse", "HEAD")
    local default_branch = git(repo, "rev-parse", "--abbrev-ref", "HEAD")
    git(repo, "checkout", "-b", "feat/switch")
    vim.fn.writefile({ "local x = 1", "return x" }, repo .. "/extra.lua")
    git(repo, "add", "extra.lua")
    git(repo, "commit", "-m", "add extra")
    local sha_2 = git(repo, "rev-parse", "HEAD")

    vim.fn.writefile(
      { "local a = 1", "local b = 20 -- wip", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )

    review.set_columns_override(140)
    assert(review.open({ ws_id = ws.id, silent = true }))
    local switched = assert(review.open({
      ws_id = ws.id,
      scope = { kind = "branch", branch = default_branch },
      silent = true,
    }))
    helpers.assert_eq(
      { switched.scope.kind, switched.base_ref, switched.head_ref },
      { "branch", sha_1, sha_2 }
    )
    review.close()

    local diff_tab_idx
    for i, t in ipairs(ui.list_tabs(ws.id)) do
      if t.kind == "diff" and t.id == "review" then
        diff_tab_idx = i
      end
    end
    assert(diff_tab_idx ~= nil)
    assert(ui.activate_tab(diff_tab_idx, ws.id))

    local reopened = assert(review.current())
    helpers.assert_eq(
      { reopened.scope.kind, reopened.base_ref, reopened.head_ref, reopened.scope.label },
      { "branch", sha_1, sha_2, switched.scope.label }
    )
    review.close()
  end)
end)

suite.test("ref-to-ref diff loads read-only blobs unaffected by worktree edits", function()
  with_workspace("rev-blobs", function(ws, repo)
    local review = require("pide.review")
    local workspace = require("pide.workspace")

    local sha_a = git(repo, "rev-parse", "HEAD")
    local sha_b = commit_app(repo, "local b = 222 -- commit B", "commit B")

    vim.fn.writefile(
      { "local a = 1", "local b = 999 -- live worktree", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local live_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(live_buf, 1, 2, false, { "local b = 777 -- unsaved dirty" })

    review.set_columns_override(140)
    local snap = assert(review.open({
      ws_id = ws.id,
      scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
      silent = true,
    }))
    helpers.assert_eq({ snap.layout, snap.base_ref, snap.head_ref }, { "wide", sha_a, sha_b })
    assert(snap.base_buf ~= live_buf)
    assert(snap.mod_buf ~= live_buf)
    helpers.assert_eq(
      { vim.bo[snap.base_buf].modifiable, vim.bo[snap.mod_buf].modifiable },
      { false, false }
    )
    helpers.assert_eq({
      vim.api.nvim_buf_get_lines(snap.base_buf, 1, 2, false)[1],
      vim.api.nvim_buf_get_lines(snap.mod_buf, 1, 2, false)[1],
    }, { "local b = 2", "local b = 222 -- commit B" })

    local mod_ctx = assert(workspace.resolve_buffer_context(snap.mod_buf))
    helpers.assert_eq(
      { mod_ctx.side, mod_ctx.base_ref, mod_ctx.target_ref },
      { "modified", sha_a, sha_b }
    )

    vim.fn.writefile({ "-- completely overwritten on disk" }, repo .. "/app.lua")
    workspace.refresh_external_changes(ws.root, { silent = true })
    helpers.assert_eq(
      vim.api.nvim_buf_get_lines(snap.mod_buf, 1, 2, false)[1],
      "local b = 222 -- commit B"
    )

    review.set_columns_override(70)
    review.sync_layout()
    local narrow = assert(review.current())
    helpers.assert_eq(narrow.layout, "narrow")
    assert(#review.get_narrow_diff_extmarks(narrow.mod_buf) > 0)
    review.close()
  end)
end)

suite.test("ref-to-ref Modified comments capture blob quote and persist across restart", function()
  with_workspace("rev-comment-persist", function(ws1, repo, ctx)
    local comments = require("pide.comments")
    local review = require("pide.review")

    local sha_a = git(repo, "rev-parse", "HEAD")
    local sha_b = commit_app(repo, "local b = 42 -- pinned B", "commit B")

    vim.fn.writefile(
      { "local a = 1", "local b = 999 -- worktree C", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local live_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(live_buf, 1, 2, false, { "local b = 888 -- dirty buffer" })

    review.set_columns_override(140)
    local snap = assert(review.open({
      ws_id = ws1.id,
      scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
      silent = true,
    }))
    local c1 = assert(comments.create_comment({
      ws_id = ws1.id,
      buf = snap.mod_buf,
      start_line = 2,
      end_line = 2,
      text = "Inspect pinned commit B line",
      review_run_id = "revrun-1",
      origin = "reviewer",
      evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 42 -- pinned B" },
      revision = "rev-1",
    }))
    helpers.assert_eq(
      { c1.side, c1.base_ref, c1.target_ref, c1.quote },
      { "modified", sha_a, sha_b, "local b = 42 -- pinned B" }
    )

    local c2 = assert(comments.create_comment({
      ws_id = ws1.id,
      buf = live_buf,
      file = "app.lua",
      source_type = "diff",
      side = "modified",
      base_ref = sha_a,
      target_ref = sha_b,
      start_line = 2,
      end_line = 2,
      text = "Explicit target_ref ignores dirty live buffer",
    }))
    helpers.assert_eq({ c2.quote, c2.target_ref }, { "local b = 42 -- pinned B", sha_b })

    review.close()
    ctx.restart()
    local ws2 = assert(
      require("pide.workspace").open_default(repo, { silent = true, skip_git_cache_refresh = true })
    )
    local restored = assert(comments.restore_workspace(ws2))
    helpers.assert_eq(#restored, 2)
    local rc1 = assert(comments.get(c1.id, ws2.id))
    helpers.assert_eq(
      { rc1.base_ref, rc1.target_ref, rc1.review_run_id, rc1.origin, rc1.revision },
      { sha_a, sha_b, "revrun-1", "reviewer", "rev-1" }
    )
    helpers.assert_eq(rc1.evidence.ref, "app.lua:2")
  end)
end)

suite.test(
  "open_for_comment and Dock CR reopen pinned ref-to-ref blob after HEAD advances",
  function()
    with_workspace("rev-reopen-comment", function(ws, repo)
      local comments = require("pide.comments")
      local review = require("pide.review")

      local sha_a = git(repo, "rev-parse", "HEAD")
      local sha_b = commit_app(repo, "local b = 55 -- reviewed B", "commit B")

      review.set_columns_override(140)
      local snap = assert(review.open({
        ws_id = ws.id,
        scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
        silent = true,
      }))
      local c_ref = assert(comments.create_comment({
        ws_id = ws.id,
        buf = snap.mod_buf,
        start_line = 2,
        end_line = 2,
        text = "Pinned finding on B",
      }))
      review.close()

      commit_app(repo, "local b = 999 -- newer C", "commit C")

      local opened = assert(review.open_for_comment(c_ref))
      local reopened = assert(review.current())
      helpers.assert_eq({ reopened.base_ref, reopened.head_ref }, { sha_a, sha_b })
      helpers.assert_eq(vim.bo[opened.buf].modifiable, false)
      helpers.assert_eq(
        vim.api.nvim_buf_get_lines(opened.buf, 1, 2, false)[1],
        "local b = 55 -- reviewed B"
      )
      review.close()

      local dock_st = assert(comments.open_dock())
      vim.api.nvim_set_current_win(dock_st.win)
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "tx", false)

      local via_dock = assert(review.current())
      helpers.assert_eq({ via_dock.base_ref, via_dock.head_ref }, { sha_a, sha_b })
      helpers.assert_eq(
        vim.api.nvim_buf_get_lines(via_dock.mod_buf, 1, 2, false)[1],
        "local b = 55 -- reviewed B"
      )
      local vf = assert(comments.current_float())
      helpers.assert_eq({ vf.mode, vf.comment_id }, { "view", c_ref.id })
      vf.close({ restore_focus = true })
      review.close()
    end)
  end
)

suite.test(
  "relocation skips fixed target_ref comments across worktree edits and deletion",
  function()
    with_workspace("rev-reloc-skip", function(ws, repo)
      local comments = require("pide.comments")

      local sha_a = git(repo, "rev-parse", "HEAD")
      local sha_b = commit_app(repo, "local b = 22 -- commit B", "commit B")

      local c_fixed = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        source_type = "diff",
        side = "modified",
        base_ref = sha_a,
        target_ref = sha_b,
        start_line = 2,
        end_line = 2,
        text = "Fixed to commit B",
      }))
      local c_live = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        source_type = "file",
        side = "modified",
        start_line = 2,
        end_line = 2,
        text = "Live worktree comment",
      }))

      vim.fn.writefile({
        "-- prepended 1",
        "-- prepended 2",
        "local a = 1",
        "local b = 22 -- commit B",
        "local c = 3",
        "return a + b + c",
      }, repo .. "/app.lua")
      comments.relocate_workspace(ws.id)
      helpers.assert_eq({ c_fixed.anchor, c_fixed.range.start_line }, { "anchored", 2 })
      helpers.assert_eq({ c_live.anchor, c_live.range.start_line }, { "moved", 4 })

      vim.fn.delete(repo .. "/app.lua")
      comments.relocate_workspace(ws.id)
      helpers.assert_eq({ c_fixed.anchor, c_live.anchor }, { "anchored", "outdated" })

      local bad_ref = comments.relocate_comment({
        id = "C-99",
        side = "modified",
        target_ref = "HEAD",
        range = { start_line = 1, end_line = 1 },
        anchor = "anchored",
        persisted = "draft",
        basis = "a\n",
      }, { "a" })
      helpers.assert_eq(bad_ref.anchor, "outdated")
      helpers.assert_eq(
        comments.relocate_comment(c_fixed, nil, { target_unreadable = true }).anchor,
        "outdated"
      )
    end)
  end
)

suite.test(":PideReview command opens commit, branch, merge_base, refs, and file scopes", function()
  with_workspace("rev-scope-args", function(_, repo)
    local review = require("pide.review")

    local sha_a = git(repo, "rev-parse", "HEAD")
    local default_branch = git(repo, "rev-parse", "--abbrev-ref", "HEAD")
    git(repo, "checkout", "-b", "feat/scope-ui")
    local sha_b = commit_app(repo, "local b = 44 -- feat", "feat change")

    review.set_columns_override(140)
    for _, case in ipairs({
      { cmd = "PideReview commit=" .. sha_b, kind = "commit" },
      { cmd = "PideReview branch=" .. default_branch, kind = "branch" },
      {
        cmd = "PideReview merge_base=" .. default_branch .. "..feat/scope-ui",
        kind = "merge_base",
      },
      { cmd = "PideReview refs=" .. sha_a .. ".." .. sha_b, kind = "refs" },
    }) do
      vim.cmd(case.cmd)
      local snap = assert(review.current())
      helpers.assert_eq({ snap.scope.kind, snap.base_ref, snap.head_ref }, {
        case.kind,
        sha_a,
        sha_b,
      })
      review.close()
    end

    vim.fn.writefile(
      { "local a = 1", "local b = 55 -- dirty", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    vim.cmd("PideReview app.lua")
    local snap_file = assert(review.current())
    helpers.assert_eq({ snap_file.scope.kind, snap_file.head_ref }, { "uncommitted", nil })
    review.close()
  end)
end)

suite.test(":PideReviewScope picker selects preset and custom ref scopes", function()
  with_workspace("rev-scope-picker", function(_, repo)
    local review = require("pide.review")
    local ui = require("pide.ui")

    local sha_a = git(repo, "rev-parse", "HEAD")
    local sha_b = commit_app(repo, "local b = 44 -- feat", "feat change")
    review.set_columns_override(140)

    vim.cmd("PideReviewScope")
    local picker = assert(ui.floats.active_floats()[1])
    helpers.assert_contains(helpers.buf_text(picker.buf), "Latest commit")
    vim.api.nvim_feedkeys("c", "x", false)
    local picked_commit = assert(review.current())
    helpers.assert_eq({ picked_commit.scope.kind, picked_commit.head_ref }, { "commit", sha_b })
    review.close()

    vim.cmd("PideReviewScope")
    vim.api.nvim_feedkeys("r", "x", false)
    local ref_input = assert(ui.floats.active_floats()[1])
    vim.api.nvim_buf_set_lines(ref_input.buf, 0, -1, false, { sha_a .. ".." .. sha_b })
    ref_input.submit()
    local picked_refs = assert(review.current())
    helpers.assert_eq(
      { picked_refs.scope.kind, picked_refs.base_ref, picked_refs.head_ref },
      { "refs", sha_a, sha_b }
    )
    review.close()
  end)
end)

suite.test("more menu registers and opens Review scope picker", function()
  with_workspace("rev-scope-menu", function()
    local menus = require("pide.menus")
    local ui = require("pide.ui")

    local has_review_scope = false
    for _, item in ipairs(menus.list_items()) do
      if item.id == "review_scope" and item.label == "Review scope" then
        has_review_scope = true
      end
    end
    helpers.assert_eq(has_review_scope, true)

    local th = assert(ui.open_thread())
    local more = assert(menus.open_more_menu(th.id))
    local scope_row = nil
    for i, line in ipairs(vim.api.nvim_buf_get_lines(more.buf, 0, -1, false)) do
      if line:find("Review scope", 1, true) then
        scope_row = i
      end
    end
    assert(scope_row ~= nil)
    vim.api.nvim_win_set_cursor(more.win, { scope_row, 0 })
    more.confirm()
    local menu_picker = assert(ui.floats.active_floats()[1])
    helpers.assert_contains(helpers.buf_text(menu_picker.buf), "Uncommitted changes")
    menu_picker.close()
  end)
end)

suite.test("dispatching finding subagent opens form prefilled with finding package", function()
  with_workspace("rev-subagent-form", function(ws, repo)
    local review = require("pide.review")
    local thread = require("pide.thread")

    local sha_a = git(repo, "rev-parse", "HEAD")
    local sha_b = commit_app(repo, "local b = 42", "commit B")
    local parent = assert(thread.create({ ws_id = ws.id, title = "ReviewParent" }))
    local run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = parent.id,
      requirement = { kind = "issue", ref = "SPEC-1", path = "spec.md", revision = "r2" },
      scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
      axes = { standards = true, spec = true },
    }))
    local finding = assert(review.add_finding(run.review_run_id, {
      comment_id = "C-12",
      file = "app.lua",
      side = "modified",
      range = { start_line = 2, end_line = 3 },
      severity = "must_fix",
      evidence = { kind = "file_line", ref = "app.lua:2-3", text = "local b = 42" },
      summary = "Validate numeric bounds before sum",
    }))

    local form =
      assert(review.dispatch_finding_subagent(ws.id, run.review_run_id, finding.finding_id))
    helpers.assert_eq(form.is_open(), true)
    local state = form.get_state()
    helpers.assert_eq(state.role, "worker")
    helpers.assert_contains(state.goal, "Validate numeric bounds before sum")
    helpers.assert_eq(state.comment_ids, { "C-12" })
    assert(#state.attachments >= 2)
    form.cancel()
    helpers.assert_eq(form.is_open(), false)
  end)
end)

suite.test(
  "dispatching finding subagent persists traceability and restores across restart",
  function()
    with_workspace("rev-subagent-trace", function(ws1, repo, ctx)
      local review = require("pide.review")
      local subagents = require("pide.subagents")
      local thread = require("pide.thread")

      local sha_a = git(repo, "rev-parse", "HEAD")
      local sha_b = commit_app(repo, "local b = 77", "commit B")
      local parent = assert(thread.create({ ws_id = ws1.id, title = "ReviewOrigin" }))
      local run = assert(review.create_review_run({
        ws_id = ws1.id,
        thread_id = parent.id,
        run_id = "reviewer-run-1",
        axes = { standards = true, spec = false },
        scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
      }))
      local finding = assert(review.add_finding(run.review_run_id, {
        file = "app.lua",
        side = "modified",
        range = { start_line = 2, end_line = 2 },
        severity = "should_fix",
        evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 77" },
        summary = "Avoid magic constant 77",
      }))

      local res1 = assert(
        assert(review.dispatch_finding_subagent(ws1.id, run.review_run_id, finding.finding_id, {
          workspace = { mode = "current", ws_id = ws1.id },
        })).submit()
      )
      local res2 = assert(
        assert(review.dispatch_finding_subagent(ws1.id, run.review_run_id, finding.finding_id, {
          workspace = { mode = "current", ws_id = ws1.id },
        })).submit()
      )
      subagents.stop_all()

      local disps = review.get_finding_dispatches(ws1.id, run.review_run_id, finding.finding_id)
      helpers.assert_eq({ #disps, disps[1].run_id, disps[2].run_id }, {
        2,
        res1.run.run_id,
        res2.run.run_id,
      })
      local by_run = assert(review.find_by_run_id(ws1.id, res1.run.run_id))
      helpers.assert_eq(
        { by_run.kind, by_run.finding.finding_id },
        { "finding_dispatch", finding.finding_id }
      )
      helpers.assert_eq(review.find_by_run_id(ws1.id, "reviewer-run-1").kind, "reviewer_run")

      ctx.restart()
      local review2 = require("pide.review")
      local ws2 = assert(
        require("pide.workspace").open_default(
          repo,
          { silent = true, skip_git_cache_refresh = true }
        )
      )
      local restored = review2.get_finding_dispatches(ws2.id, run.review_run_id, finding.finding_id)
      helpers.assert_eq({ #restored, restored[2].run_id }, { 2, res2.run.run_id })
      helpers.assert_eq(review2.find_by_run_id(ws2.id, res1.run.run_id).kind, "finding_dispatch")
      helpers.assert_eq(review2.find_by_run_id(ws2.id, "reviewer-run-1").kind, "reviewer_run")
    end)
  end
)

suite.test(
  "finding subagent dispatch surfaces in findings picker, Comment Dock, and Diff",
  function()
    with_workspace("rev-subagent-ui", function(ws, repo)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local sha_a = git(repo, "rev-parse", "HEAD")
      local sha_b = commit_app(repo, "local b = 77", "commit B")
      local parent = assert(thread.create({ ws_id = ws.id, title = "ReviewOrigin" }))
      local run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = parent.id,
        axes = { standards = true, spec = false },
        scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
      }))
      local c = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        source_type = "diff",
        side = "modified",
        base_ref = sha_a,
        target_ref = sha_b,
        start_line = 2,
        end_line = 2,
        text = "Avoid magic constant 77",
        review_run_id = run.review_run_id,
        origin = "reviewer",
      }))
      local finding = assert(review.add_finding(run.review_run_id, {
        comment_id = c.id,
        file = "app.lua",
        side = "modified",
        range = { start_line = 2, end_line = 2 },
        severity = "should_fix",
        evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 77" },
        summary = "Avoid magic constant 77",
      }))
      assert(review.record_finding_dispatch(ws.id, run.review_run_id, finding.finding_id, {
        run_id = "subrun-1",
        thread_id = "thread-first-001",
        role = "worker",
      }))
      assert(review.record_finding_dispatch(ws.id, run.review_run_id, finding.finding_id, {
        run_id = "subrun-2",
        thread_id = "thread-second-002",
        role = "worker",
      }))

      local picker = assert(review.open_findings_picker({ ws_id = ws.id }))
      helpers.assert_contains(helpers.buf_text(picker.buf), "run:subrun-2")
      helpers.assert_contains(helpers.buf_text(picker.buf), "(+1)")
      picker.close()

      local dock_st = assert(comments.open_dock())
      helpers.assert_contains(helpers.buf_text(dock_st.buf), "Subagent: th:thread-sec")
      vim.api.nvim_set_current_win(dock_st.win)
      vim.api.nvim_feedkeys("a", "tx", false)
      local dock_float = assert(ui.floats.active_floats()[1])
      helpers.assert_contains(dock_float.get_state().goal, "Avoid magic constant 77")
      dock_float.close()
      comments.close_dock()

      review.set_columns_override(140)
      local snap = assert(review.open({
        ws_id = ws.id,
        scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
        silent = true,
      }))
      vim.api.nvim_set_current_win(snap.mod_win)
      vim.api.nvim_win_set_cursor(snap.mod_win, { 2, 0 })
      vim.api.nvim_feedkeys("a", "tx", false)
      local rev_float = assert(ui.floats.active_floats()[1])
      helpers.assert_contains(rev_float.get_state().goal, "Avoid magic constant 77")
      rev_float.close()
      review.close()
    end)
  end
)

suite.test("read-only workspace guard prevents persisting finding dispatch records", function()
  with_workspace("rev-subagent-ro", function(ws, repo, ctx)
    local review = require("pide.review")

    local sha = git(repo, "rev-parse", "HEAD")
    local run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = "th-ro",
      axes = { standards = true, spec = false },
      frozen_scope = {
        kind = "refs",
        base_sha = sha,
        head_sha = sha,
        target_sha = sha,
        source = "git_refs",
        includes_unsaved_buffers = false,
        omitted_files = {},
      },
    }))
    local finding = assert(review.add_finding(run.review_run_id, {
      file = "app.lua",
      range = { start_line = 1, end_line = 1 },
      severity = "nit",
      evidence = { kind = "file_line", ref = "app.lua:1" },
      summary = "Prefer explicit return",
    }))
    local before_raw = helpers.read_file(repo .. "/.pide/reviews.json")

    ctx.on_cleanup("restore ws.read_only", function()
      ws.read_only = false
    end)
    ws.read_only = true

    local _, rec_err =
      review.record_finding_dispatch(ws.id, run.review_run_id, finding.finding_id, {
        run_id = "run-blocked",
        thread_id = "th-blocked",
        role = "worker",
      })
    helpers.assert_eq(rec_err, "workspace is read-only")

    local create_opts = assert(
      review.build_finding_subagent_opts(
        ws.id,
        run.review_run_id,
        finding.finding_id,
        { silent = true }
      )
    )
    local synthetic = {
      run = { run_id = "run-cb-blocked", role = "worker" },
      thread = { id = "th-cb-blocked" },
      task_package = create_opts.task,
    }
    create_opts.on_spawn(synthetic)
    helpers.assert_eq(
      { synthetic.finding, synthetic.dispatch_err },
      { nil, "workspace is read-only" }
    )
    helpers.assert_eq(
      #review.get_finding_dispatches(ws.id, run.review_run_id, finding.finding_id),
      0
    )
    helpers.assert_eq(helpers.read_file(repo .. "/.pide/reviews.json"), before_raw)
  end)
end)

suite.test(
  "read-only Diff R opens launcher while editable Modified and Plan keep native R",
  function()
    with_workspace("rev-readonly-R", function(ws, repo)
      local review = require("pide.review")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "DiffKeyThread" }))
      assert(thread.set_plan(th.id, thread.new_plan({ goal = "Check R binding", items = {} })))
      assert(thread.sync_plan_doc(th.id))

      vim.fn.writefile(
        { "local a = 1", "local b = 77", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      review.set_columns_override(140)
      local snap = assert(review.open({ ws_id = ws.id, silent = true }))
      local mod_map = vim.api.nvim_buf_call(snap.mod_buf, function()
        return vim.fn.maparg("R", "n", false, true)
      end)
      helpers.assert_eq(next(mod_map), nil)

      vim.api.nvim_set_current_win(snap.base_win)
      vim.api.nvim_feedkeys("R", "x", false)
      local launcher = assert(review.current_launcher())
      launcher.cancel()
      review.close()

      vim.cmd("PideReviewRun commit=HEAD")
      local cmd_launcher = assert(review.current_launcher())
      helpers.assert_eq(cmd_launcher.get_state().resolved_scope.kind, "commit")
      cmd_launcher.cancel()

      vim.cmd("PidePlanReview " .. th.id)
      local plan_map = vim.api.nvim_buf_call(vim.api.nvim_get_current_buf(), function()
        return vim.fn.maparg("R", "n", false, true)
      end)
      helpers.assert_eq(next(plan_map), nil)
    end)
  end
)

suite.test("all 13 leader-a keys fire once and leader-ar opens launcher only", function()
  with_workspace("rev-leader-13", function(ws, repo)
    local comments = require("pide.comments")
    local keys = require("pide.keys")
    local review = require("pide.review")
    local subagents = require("pide.subagents")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local expected = { "a", "c", "s", "S", "d", "r", "R", "L", "q", "t", "m", "M", "p" }
    local actual_keys = {}
    for _, item in ipairs(keys.LEADER_ITEMS) do
      table.insert(actual_keys, item.key)
    end
    helpers.assert_eq(actual_keys, expected)

    local counts = {}
    for _, suffix in ipairs(expected) do
      counts[suffix] = 0
      keys.register_action(suffix, function()
        counts[suffix] = counts[suffix] + 1
      end)
    end
    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    for _, suffix in ipairs(expected) do
      keys.arm_leader_seq()
      vim.api.nvim_feedkeys(suffix, "x", false)
    end
    local expected_counts = {}
    for _, suffix in ipairs(expected) do
      expected_counts[suffix] = 1
    end
    helpers.assert_eq(counts, expected_counts)

    keys.reset()
    keys.setup()
    assert(thread.create({ ws_id = ws.id, title = "LeaderLiveThread" }))
    vim.fn.writefile(
      { "local a = 1", "local b = 88", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )

    keys.arm_leader_seq()
    vim.api.nvim_feedkeys("r", "x", false)
    local launcher = assert(review.current_launcher())
    helpers.assert_eq(#subagents.list(ws.id), 0)
    launcher.cancel()

    keys.arm_leader_seq()
    vim.api.nvim_feedkeys("R", "x", false)
    assert(comments.current_dock() ~= nil)
    comments.close_dock()

    keys.arm_leader_seq()
    vim.api.nvim_feedkeys("L", "x", false)
    assert(ui.current_nav() ~= nil)
    ui.close_nav()

    keys.arm_leader_seq()
    vim.api.nvim_feedkeys("d", "x", false)
    assert(review.current() ~= nil)
    review.close()
  end)
end)

suite.run()
