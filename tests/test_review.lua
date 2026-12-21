local pide = require("pide")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local git = helpers.git

local function with_workspace(prefix, rules_or_fn, maybe_fn)
  local rules = type(rules_or_fn) == "table" and rules_or_fn or nil
  local fn = type(rules_or_fn) == "function" and rules_or_fn or maybe_fn
  local orig_cwd = vim.fn.getcwd()
  helpers.with_workspace({ prefix = prefix, reply_rules = rules }, function(ctx)
    ctx.on_cleanup("clear columns override", function()
      require("pide.review").set_columns_override(nil)
    end)
    local function restart()
      helpers.reset_all_modules()
      helpers.cleanup_nvim(orig_cwd)
      vim.g.mapleader = " "
      pide.setup({ agent = { command = ctx.cmd } })
    end
    fn(ctx.ws, ctx.repo, { run_dir = ctx.run_dir, restart = restart })
  end)
end

local function wait_for(pred, timeout_ms)
  local ok = vim.wait(timeout_ms or 5000, pred, 20)
  assert(ok, "wait_for timed out")
end

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test(
  "resolve_scope resolves all 5 PRD §7.1 scopes including root commit and rejects invalid",
  function()
    with_workspace("rev-scopes", function(_, repo)
      local review = require("pide.review")

      local root_sha = git(repo, "rev-parse", "HEAD")
      local default_branch = git(repo, "rev-parse", "--abbrev-ref", "HEAD")

      vim.fn.writefile(
        { "local a = 1", "local b = 20", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      git(repo, "add", "app.lua")
      git(repo, "commit", "-m", "v2 on base branch")
      local base_sha = git(repo, "rev-parse", "HEAD")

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
      local diverged_main_sha = git(repo, "rev-parse", "HEAD")
      assert(diverged_main_sha ~= base_sha)

      git(repo, "checkout", "feat/review-scopes")

      local s_uncommitted = assert(review.resolve_scope(repo, { kind = "uncommitted" }))
      assert(s_uncommitted.kind == "uncommitted")
      assert(s_uncommitted.base_ref == feat_sha and s_uncommitted.head_ref == nil)

      local s_uncommitted_base =
        assert(review.resolve_scope(repo, { kind = "uncommitted", base_ref = base_sha }))
      assert(s_uncommitted_base.base_ref == base_sha and s_uncommitted_base.head_ref == nil)

      local s_branch =
        assert(review.resolve_scope(repo, { kind = "branch", branch = default_branch }))
      assert(s_branch.kind == "branch")
      assert(
        s_branch.base_ref == base_sha,
        "branch scope must resolve merge-base, not diverged tip"
      )
      assert(s_branch.head_ref == feat_sha)
      assert(s_branch.label:find("branch " .. default_branch .. " ", 1, true) == 1)
      local s_branch_again = assert(review.resolve_scope(repo, s_branch))
      assert(s_branch_again.label == s_branch.label)

      local s_commit = assert(review.resolve_scope(repo, { kind = "commit", commit = feat_sha }))
      assert(s_commit.kind == "commit")
      assert(s_commit.base_ref == base_sha and s_commit.head_ref == feat_sha)

      local s_root = assert(review.resolve_scope(repo, { kind = "commit", commit = root_sha }))
      assert(s_root.kind == "commit")
      assert(s_root.base_ref == review.EMPTY_TREE_SHA and s_root.head_ref == root_sha)

      local s_mb = assert(review.resolve_scope(repo, {
        kind = "merge_base",
        base_ref = default_branch,
        head_ref = "feat/review-scopes",
      }))
      assert(s_mb.kind == "merge_base")
      assert(s_mb.base_ref == base_sha and s_mb.head_ref == feat_sha)

      local s_refs = assert(review.resolve_scope(repo, {
        kind = "refs",
        base_ref = root_sha,
        head_ref = feat_sha,
      }))
      assert(s_refs.kind == "refs")
      assert(s_refs.base_ref == root_sha and s_refs.head_ref == feat_sha)

      local bad_kind, bad_err = review.resolve_scope(repo, { kind = "unknown" })
      assert(bad_kind == nil and bad_err ~= nil)
      local missing_refs = review.resolve_scope(repo, { kind = "refs", base_ref = root_sha })
      assert(missing_refs == nil)
    end)
  end
)

test("review.open on root commit diffs against EMPTY_TREE_SHA with added files", function()
  with_workspace("rev-root-commit", function(ws, repo)
    local review = require("pide.review")
    local root_sha = git(repo, "rev-parse", "HEAD")

    local root_snap = assert(review.open({
      ws_id = ws.id,
      scope = { kind = "commit", commit = root_sha },
      silent = true,
    }))
    assert(root_snap.base_ref == review.EMPTY_TREE_SHA and root_snap.head_ref == root_sha)
    assert(#root_snap.files >= 2 and root_snap.files[1].status == "A")
    review.close()
  end)
end)

test("uncommitted review external refresh tracks HEAD advance", function()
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
    assert(snap.base_ref == sha_1 and snap.scope.base_ref == sha_1 and #snap.files == 2)

    git(repo, "checkout", "-b", "feat/refresh")
    git(repo, "add", "extra.lua")
    git(repo, "commit", "-m", "add extra")
    local sha_2 = git(repo, "rev-parse", "HEAD")
    assert(sha_2 ~= sha_1)

    workspace.refresh_external_changes(ws.root, { silent = true })
    local refreshed = assert(review.current())
    assert(refreshed.base_ref == sha_2)
    assert(refreshed.scope.base_ref == sha_2)
    assert(#refreshed.files == 1 and refreshed.files[1].path == "app.lua")
    review.close()
  end)
end)

test("reopening uncommitted review with explicit base_ref updates active scope", function()
  with_workspace("rev-pinned-base", function(ws, repo)
    local review = require("pide.review")

    local sha_1 = git(repo, "rev-parse", "HEAD")
    vim.fn.writefile({ "local x = 1", "return x" }, repo .. "/extra.lua")
    git(repo, "add", "extra.lua")
    git(repo, "commit", "-m", "add extra")
    local sha_2 = git(repo, "rev-parse", "HEAD")
    assert(sha_2 ~= sha_1)

    vim.fn.writefile(
      { "local a = 1", "local b = 20 -- wip", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )

    review.set_columns_override(140)
    local snap = assert(review.open({ ws_id = ws.id, silent = true }))
    assert(snap.base_ref == sha_2 and snap.scope.base_ref == sha_2 and #snap.files == 1)

    local pinned = assert(review.open({
      ws_id = ws.id,
      scope = { kind = "uncommitted", base_ref = sha_1 },
      silent = true,
    }))
    assert(pinned.base_ref == sha_1 and pinned.scope.base_ref == sha_1)
    assert(#pinned.files == 2)
    review.close()
  end)
end)

test("switching review to branch scope preserves label and diff-tab reopen callback", function()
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
    assert(sha_2 ~= sha_1)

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
    assert(switched.scope.kind == "branch")
    assert(switched.base_ref == sha_1 and switched.head_ref == sha_2)
    assert(switched.scope.label:find("branch " .. default_branch .. " ", 1, true) == 1)

    review.close()
    assert(review.current() == nil)

    local diff_tab_idx
    for i, t in ipairs(ui.list_tabs(ws.id)) do
      if t.kind == "diff" and t.id == "review" then
        diff_tab_idx = i
      end
    end
    assert(diff_tab_idx ~= nil)
    assert(ui.activate_tab(diff_tab_idx, ws.id))

    local reopened = assert(review.current())
    assert(reopened.scope.kind == "branch")
    assert(reopened.base_ref == sha_1 and reopened.head_ref == sha_2)
    assert(reopened.scope.label == switched.scope.label)
    review.close()
  end)
end)

test(
  "ref-to-ref diff loads both Base and Modified as read-only blobs unaffected by worktree edits",
  function()
    with_workspace("rev-blobs", function(ws, repo)
      local review = require("pide.review")
      local workspace = require("pide.workspace")

      local sha_a = git(repo, "rev-parse", "HEAD")
      vim.fn.writefile(
        { "local a = 1", "local b = 222 -- commit B", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      git(repo, "add", "app.lua")
      git(repo, "commit", "-m", "commit B")
      local sha_b = git(repo, "rev-parse", "HEAD")

      vim.fn.writefile(
        { "local a = 1", "local b = 999 -- live worktree", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local live_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(live_buf, 1, 2, false, { "local b = 777 -- unsaved dirty" })
      assert(vim.bo[live_buf].modified == true)

      review.set_columns_override(140)
      local snap = assert(review.open({
        ws_id = ws.id,
        scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
        silent = true,
      }))
      assert(snap.layout == "wide" and snap.base_ref == sha_a and snap.head_ref == sha_b)
      assert(snap.base_buf ~= live_buf and snap.mod_buf ~= live_buf)

      for _, buf in ipairs({ snap.base_buf, snap.mod_buf }) do
        assert(vim.bo[buf].buftype == "nofile")
        assert(vim.bo[buf].modifiable == false)
        assert(vim.bo[buf].readonly == true)
        assert(vim.bo[buf].bufhidden == "wipe")
      end

      assert(vim.api.nvim_buf_get_lines(snap.base_buf, 1, 2, false)[1] == "local b = 2")
      assert(
        vim.api.nvim_buf_get_lines(snap.mod_buf, 1, 2, false)[1] == "local b = 222 -- commit B"
      )

      local base_ctx = assert(workspace.resolve_buffer_context(snap.base_buf))
      assert(base_ctx.ws.id == ws.id and base_ctx.file == "app.lua" and base_ctx.side == "base")
      assert(base_ctx.base_ref == sha_a and base_ctx.head_ref == sha_b)

      local mod_ctx = assert(workspace.resolve_buffer_context(snap.mod_buf))
      assert(mod_ctx.ws.id == ws.id and mod_ctx.file == "app.lua" and mod_ctx.side == "modified")
      assert(
        mod_ctx.base_ref == sha_a and mod_ctx.target_ref == sha_b and mod_ctx.head_ref == sha_b
      )

      vim.fn.writefile({ "-- completely overwritten on disk" }, repo .. "/app.lua")
      workspace.refresh_external_changes(ws.root, { silent = true })
      assert(
        vim.api.nvim_buf_get_lines(snap.mod_buf, 1, 2, false)[1] == "local b = 222 -- commit B"
      )

      review.set_columns_override(70)
      review.sync_layout()
      local narrow = assert(review.current())
      assert(narrow.layout == "narrow")
      assert(#review.get_narrow_diff_extmarks(narrow.mod_buf) > 0)
      assert(
        vim.api.nvim_buf_get_lines(narrow.mod_buf, 1, 2, false)[1] == "local b = 222 -- commit B"
      )

      review.close()
    end)
  end
)

test(
  "ref-to-ref Modified comments capture blob source and round-trip metadata through comments.json",
  function()
    with_workspace("rev-comment-persist", function(ws1, repo, ctx)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local workspace = require("pide.workspace")

      local sha_a = git(repo, "rev-parse", "HEAD")
      vim.fn.writefile(
        { "local a = 1", "local b = 42 -- pinned B", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      git(repo, "add", "app.lua")
      git(repo, "commit", "-m", "commit B")
      local sha_b = git(repo, "rev-parse", "HEAD")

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

      local c_from_buf = assert(comments.create_comment({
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
      assert(c_from_buf.side == "modified" and c_from_buf.source_type == "diff")
      assert(c_from_buf.base_ref == sha_a)
      assert(c_from_buf.target_ref == sha_b and c_from_buf.head_ref == sha_b)
      assert(c_from_buf.quote == "local b = 42 -- pinned B")
      assert(c_from_buf.review_run_id == "revrun-1" and c_from_buf.origin == "reviewer")
      assert(c_from_buf.revision == "rev-1" and c_from_buf.evidence.ref == "app.lua:2")

      local c_explicit = assert(comments.create_comment({
        ws_id = ws1.id,
        buf = live_buf,
        file = "app.lua",
        source_type = "diff",
        side = "modified",
        base_ref = sha_a,
        target_ref = sha_b,
        start_line = 2,
        end_line = 2,
        text = "Explicit target_ref must ignore dirty live buffer",
      }))
      assert(c_explicit.quote == "local b = 42 -- pinned B")
      assert(c_explicit.target_ref == sha_b and c_explicit.head_ref == sha_b)

      review.close()
      ctx.restart()

      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      local restored, rerr = comments.restore_workspace(ws2)
      assert(rerr == nil and #restored == 2)

      local rc1 = assert(comments.get(c_from_buf.id, ws2.id))
      assert(rc1.base_ref == sha_a and rc1.target_ref == sha_b and rc1.head_ref == sha_b)
      assert(rc1.quote == "local b = 42 -- pinned B")
      assert(rc1.review_run_id == "revrun-1" and rc1.origin == "reviewer")
      assert(rc1.revision == "rev-1")
      assert(rc1.evidence and rc1.evidence.kind == "file_line" and rc1.evidence.ref == "app.lua:2")
    end)
  end
)

test(
  "open_for_comment and Dock <CR> reopen exact ref-to-ref blob after review is closed",
  function()
    with_workspace("rev-reopen-comment", function(ws, repo)
      local comments = require("pide.comments")
      local review = require("pide.review")

      local sha_a = git(repo, "rev-parse", "HEAD")
      vim.fn.writefile(
        { "local a = 1", "local b = 55 -- reviewed B", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      git(repo, "add", "app.lua")
      git(repo, "commit", "-m", "commit B")
      local sha_b = git(repo, "rev-parse", "HEAD")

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
      assert(review.current() == nil)

      vim.fn.writefile(
        { "local a = 1", "local b = 999 -- newer C", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      git(repo, "add", "app.lua")
      git(repo, "commit", "-m", "commit C")
      local sha_c = git(repo, "rev-parse", "HEAD")
      assert(sha_c ~= sha_b)

      local opened, open_err = review.open_for_comment(c_ref)
      assert(opened ~= nil, tostring(open_err))
      local reopened = assert(review.current())
      assert(reopened.base_ref == sha_a and reopened.head_ref == sha_b)
      assert(opened.buf == reopened.mod_buf)
      assert(vim.bo[opened.buf].modifiable == false and vim.bo[opened.buf].readonly == true)
      assert(vim.api.nvim_buf_get_lines(opened.buf, 1, 2, false)[1] == "local b = 55 -- reviewed B")
      review.close()
      assert(review.current() == nil)

      local dock_st = assert(comments.open_dock())
      vim.api.nvim_set_current_win(dock_st.win)
      local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
      vim.api.nvim_feedkeys(cr, "tx", false)

      local via_dock = assert(review.current())
      assert(via_dock.base_ref == sha_a and via_dock.head_ref == sha_b)
      assert(
        vim.api.nvim_buf_get_lines(via_dock.mod_buf, 1, 2, false)[1] == "local b = 55 -- reviewed B"
      )
      local vf = assert(comments.current_float())
      assert(vf.mode == "view" and vf.comment_id == c_ref.id)
      vf.close({ restore_focus = true })
      review.close()
    end)
  end
)

test("relocation skips fixed target_ref comments even when working-tree file changes", function()
  with_workspace("rev-reloc-skip", function(ws, repo)
    local comments = require("pide.comments")

    local sha_a = git(repo, "rev-parse", "HEAD")
    vim.fn.writefile(
      { "local a = 1", "local b = 22 -- commit B", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    git(repo, "add", "app.lua")
    git(repo, "commit", "-m", "commit B")
    local sha_b = git(repo, "rev-parse", "HEAD")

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

    assert(c_fixed.anchor == "anchored")
    assert(c_fixed.range.start_line == 2 and c_fixed.range.end_line == 2)
    assert(c_fixed.target_ref == sha_b)
    assert(c_live.anchor == "moved" and c_live.range.start_line == 4)

    vim.fn.delete(repo .. "/app.lua")
    comments.relocate_workspace(ws.id)
    assert(c_fixed.anchor == "anchored" and c_fixed.range.start_line == 2)
    assert(c_live.anchor == "outdated")

    local bad_ref = comments.relocate_comment({
      id = "C-99",
      side = "modified",
      target_ref = "HEAD",
      range = { start_line = 1, end_line = 1 },
      anchor = "anchored",
      persisted = "draft",
      basis = "a\n",
    }, { "a" })
    assert(bad_ref.anchor == "outdated")

    local unreadable = comments.relocate_comment(c_fixed, nil, { target_unreadable = true })
    assert(unreadable.anchor == "outdated")
  end)
end)

test("ReviewRun and Finding persist to .pide/reviews.json and restore on restart", function()
  with_workspace("rev-run-persist", function(ws1, repo, ctx)
    local review = require("pide.review")

    local sha_a = git(repo, "rev-parse", "HEAD")
    vim.fn.writefile(
      { "local a = 1", "local b = 20", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    git(repo, "add", "app.lua")
    git(repo, "commit", "-m", "commit B")
    local sha_b = git(repo, "rev-parse", "HEAD")

    local run = assert(review.create_review_run({
      ws_id = ws1.id,
      thread_id = "th-1",
      run_id = "run-9",
      requirement = {
        kind = "issue",
        ref = "#164",
        path = "doc/plans/phase2.md",
        revision = "r1",
      },
      scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
      axes = { standards = true, spec = true },
    }))
    assert(run.review_run_id == "revrun-1")
    assert(run.ws_id == ws1.id and run.thread_id == "th-1" and run.run_id == "run-9")
    assert(run.status == "running")
    assert(run.requirement.kind == "issue" and run.requirement.ref == "#164")
    assert(run.baseline.kind == "commit" and run.baseline.ref == sha_b)

    local updated = assert(review.update_review_run(run.review_run_id, { status = "completed" }))
    assert(updated.status == "completed" and updated.updated_at >= run.created_at)

    local f1 = assert(review.add_finding(run.review_run_id, {
      comment_id = "C-1",
      file = "app.lua",
      side = "modified",
      range = { start_line = 2, end_line = 2 },
      severity = "must_fix",
      evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 20" },
      summary = "Missing input guard",
    }))
    assert(f1.finding_id == "finding-1" and f1.review_run_id == run.review_run_id)
    assert(f1.base_ref == sha_a and f1.target_ref == sha_b and f1.head_ref == sha_b)
    assert(f1.severity == "must_fix" and f1.revision == sha_b)

    local disk_raw = table.concat(vim.fn.readfile(repo .. "/.pide/reviews.json"), "\n")
    local disk = vim.json.decode(disk_raw)
    assert(disk.version == 1)
    assert(disk.review_runs[run.review_run_id].status == "completed")
    assert(disk.findings[f1.finding_id].summary == "Missing input guard")

    ctx.restart()
    local review2 = require("pide.review")
    local workspace2 = require("pide.workspace")

    local ws2 = assert(workspace2.open_default(repo, { silent = true }))
    local auto_restored = assert(review2.get_review_run(run.review_run_id, ws2.id))
    assert(auto_restored.ws_id == ws2.id and auto_restored.status == "completed")
    assert(auto_restored.requirement.kind == "issue" and auto_restored.requirement.ref == "#164")
    assert(auto_restored.baseline.kind == "commit" and auto_restored.baseline.ref == sha_b)

    local restored, rerr = review2.restore_workspace(ws2)
    assert(rerr == nil and #restored.review_runs == 1 and #restored.findings == 1)
    assert(#review2.list_review_runs(ws2.id) == 1)

    local restored_findings = review2.list_findings(run.review_run_id, ws2.id)
    assert(#restored_findings == 1)
    assert(restored_findings[1].finding_id == f1.finding_id)
    assert(restored_findings[1].comment_id == "C-1")
    assert(restored_findings[1].evidence.kind == "file_line")

    local run2 = assert(review2.create_review_run({
      ws_id = ws2.id,
      thread_id = "th-2",
      requirement = { kind = "dispatch", ref = "user prompt" },
      scope = { kind = "commit", commit = sha_b },
    }))
    assert(run2.review_run_id == "revrun-2")
  end)
end)

test("add_finding validates severity enum and required evidence", function()
  with_workspace("rev-finding-valid", function(ws)
    local review = require("pide.review")
    local run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = "th-1",
      axes = { standards = true, spec = false },
    }))

    local bad_sev, sev_err = review.add_finding(run.review_run_id, {
      file = "app.lua",
      range = { start_line = 1, end_line = 1 },
      severity = "blocker",
      evidence = { kind = "file_line", ref = "app.lua:1" },
      summary = "Invalid severity",
    })
    assert(bad_sev == nil and sev_err:find("must_fix", 1, true))

    local no_ev, ev_err = review.add_finding(run.review_run_id, {
      file = "app.lua",
      range = { start_line = 1, end_line = 1 },
      severity = "nit",
      summary = "Missing evidence",
    })
    assert(no_ev == nil and ev_err:find("evidence", 1, true))
  end)
end)

test("ReviewRun and Finding mutations reject read-only workspaces", function()
  with_workspace("rev-run-readonly", function(ws)
    local review = require("pide.review")
    local run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = "th-1",
      axes = { standards = true, spec = false },
    }))

    ws.read_only = true
    local ro_run, ro_err = review.create_review_run({
      ws_id = ws.id,
      thread_id = "th-2",
      axes = { standards = true, spec = false },
    })
    assert(ro_run == nil and ro_err == "workspace is read-only")

    local ro_upd, ro_upd_err =
      review.update_review_run(run.review_run_id, { status = "cancelled" }, ws.id)
    assert(ro_upd == nil and ro_upd_err == "workspace is read-only")

    local ro_find, ro_find_err = review.add_finding(run.review_run_id, {
      file = "app.lua",
      range = { start_line = 1, end_line = 1 },
      severity = "should_fix",
      evidence = { kind = "spec_clause", ref = "PRD §7.2" },
      summary = "Blocked by read-only",
    }, ws.id)
    assert(ro_find == nil and ro_find_err == "workspace is read-only")
    ws.read_only = false
  end)
end)

test(
  "Spec-axis ReviewRun rejects missing or malformed requirement and allows Standards-only runs",
  function()
    with_workspace("rev-spec-guard", function(ws)
      local review = require("pide.review")

      local r_missing, err_missing = review.create_review_run({
        ws_id = ws.id,
        thread_id = "th-1",
      })
      assert(r_missing == nil and err_missing:find("Spec-axis review requires", 1, true))

      local r_bad_kind, err_kind = review.create_review_run({
        ws_id = ws.id,
        thread_id = "th-1",
        requirement = { kind = "notes", ref = "doc-1" },
      })
      assert(r_bad_kind == nil and err_kind:find("invalid kind", 1, true))

      local r_empty_ref, err_ref = review.create_review_run({
        ws_id = ws.id,
        thread_id = "th-1",
        requirement = { kind = "plan", ref = "   " },
      })
      assert(r_empty_ref == nil and err_ref:find("non-empty ref", 1, true))

      local r_std_only, std_err = review.create_review_run({
        ws_id = ws.id,
        thread_id = "th-1",
        axes = { standards = true, spec = false },
      })
      assert(r_std_only ~= nil, tostring(std_err))
      assert(r_std_only.axes.standards == true and r_std_only.axes.spec == false)
      assert(r_std_only.requirement == nil)

      local r_enable_spec, enable_err = review.update_review_run(
        r_std_only.review_run_id,
        { axes = { standards = true, spec = true } },
        ws.id
      )
      assert(r_enable_spec == nil and enable_err:find("Spec-axis review requires", 1, true))

      local r_both_off, off_err = review.create_review_run({
        ws_id = ws.id,
        thread_id = "th-1",
        axes = { standards = false, spec = false },
      })
      assert(r_both_off == nil and off_err:find("at least one review axis", 1, true))
    end)
  end
)

test(
  "ReviewRun records commit baseline for ref-to-ref and Git snapshot commit for uncommitted",
  function()
    with_workspace("rev-baselines", function(ws, repo)
      local review = require("pide.review")
      local workspace = require("pide.workspace")

      local sha_1 = git(repo, "rev-parse", "HEAD")
      vim.fn.writefile(
        { "local a = 1", "local b = 22", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      git(repo, "add", "app.lua")
      git(repo, "commit", "-m", "commit 2")
      local sha_2 = git(repo, "rev-parse", "HEAD")

      local ref_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = "th-1",
        requirement = { kind = "task_spec", ref = "B2-8b" },
        scope = { kind = "refs", base_ref = sha_1, head_ref = sha_2 },
      }))
      assert(ref_run.scope.head_ref == sha_2 and ref_run.scope.head_snapshot == nil)
      assert(ref_run.baseline.kind == "commit" and ref_run.baseline.ref == sha_2)

      vim.fn.writefile(
        { "local a = 1", "local b = 99 -- wip", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      local wip_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = "th-1",
        axes = { standards = true, spec = false },
        scope = { kind = "uncommitted" },
      }))
      local snap_1 = wip_run.scope.head_snapshot
      assert(type(snap_1) == "string" and snap_1:match("^[0-9a-f]+$") and #snap_1 == 40)
      assert(wip_run.baseline.kind == "snapshot" and wip_run.baseline.ref == snap_1)
      assert(workspace.resolve_base_ref(repo, wip_run.baseline.ref) == snap_1)

      local finding = assert(review.add_finding(wip_run.review_run_id, {
        file = "app.lua",
        range = { start_line = 2, end_line = 2 },
        severity = "should_fix",
        evidence = { kind = "file_line", ref = "app.lua:2" },
        summary = "WIP baseline finding",
      }))
      assert(finding.head_ref == snap_1)
      assert(workspace.resolve_base_ref(repo, finding.head_ref) == snap_1)

      vim.fn.writefile({ "local extra = true" }, repo .. "/untracked.lua")
      local refreshed =
        assert(review.update_review_run(wip_run.review_run_id, { refresh_baseline = true }))
      assert(refreshed.baseline.kind == "snapshot")
      assert(refreshed.baseline.ref ~= snap_1)
      assert(refreshed.scope.head_snapshot == refreshed.baseline.ref)
      assert(workspace.resolve_base_ref(repo, refreshed.baseline.ref) == refreshed.baseline.ref)
      assert(
        git(repo, "rev-parse", refreshed.baseline.ref .. "^{tree}")
          ~= git(repo, "rev-parse", snap_1 .. "^{tree}")
      )
    end)
  end
)

test(
  "uncommitted snapshot commit diffs only post-snapshot fixes without touching index or HEAD",
  function()
    with_workspace("rev-snap-diff", function(_, repo)
      local review = require("pide.review")
      local workspace = require("pide.workspace")

      vim.fn.writefile({ "local staged = 1" }, repo .. "/staged.lua")
      git(repo, "add", "staged.lua")
      git(repo, "commit", "-m", "add staged.lua")

      vim.fn.writefile({ "local staged = 2 -- pre-snap staged" }, repo .. "/staged.lua")
      git(repo, "add", "staged.lua")
      vim.fn.writefile(
        { "local a = 1", "local pre_snap = true", "local c = 3", "return a + c" },
        repo .. "/app.lua"
      )

      local head_before = git(repo, "rev-parse", "HEAD")
      local status_before = git(repo, "status", "--porcelain=v1", "-uall")
      local cached_before = git(repo, "diff", "--cached")
      local index_before = assert(workspace.read_file(repo .. "/.git/index"))

      local snap_sha = assert(review.compute_head_snapshot(repo))
      assert(snap_sha:match("^[0-9a-f]+$") and #snap_sha == 40)
      assert(workspace.resolve_base_ref(repo, snap_sha) == snap_sha)

      assert(git(repo, "rev-parse", "HEAD") == head_before, "HEAD must stay untouched")
      assert(
        git(repo, "status", "--porcelain=v1", "-uall") == status_before,
        "git status must stay untouched"
      )
      assert(git(repo, "diff", "--cached") == cached_before, "staged diff must stay untouched")
      assert(
        assert(workspace.read_file(repo .. "/.git/index")) == index_before,
        ".git/index must stay byte-for-byte untouched"
      )
      assert(
        git(repo, "show", snap_sha .. ":app.lua"):find("local pre_snap = true", 1, true),
        "git show must read exact snapshotted tracked file content"
      )
      assert(git(repo, "diff", snap_sha) == "", "immediate diff against snapshot must be empty")

      vim.fn.writefile({
        "local a = 1",
        "local pre_snap = true",
        "local post_fix = 42",
        "local c = 3",
        "return a + c",
      }, repo .. "/app.lua")

      local post_diff = git(repo, "diff", snap_sha)
      assert(
        post_diff:find("+local post_fix = 42", 1, true),
        "git diff <snap_sha> must include post-snapshot fix delta"
      )
      assert(
        not post_diff:find("+local pre_snap = true", 1, true),
        "git diff <snap_sha> must exclude pre-snapshot uncommitted change"
      )
      assert(
        not post_diff:find("staged.lua", 1, true),
        "git diff <snap_sha> must exclude untouched pre-snapshot staged file"
      )

      vim.fn.writefile({ "local note = 'before'" }, repo .. "/notes.lua")
      local status_with_untracked = git(repo, "status", "--porcelain=v1", "-uall")
      local index_with_untracked = assert(workspace.read_file(repo .. "/.git/index"))
      local snap_with_untracked = assert(review.compute_head_snapshot(repo))

      assert(
        git(repo, "show", snap_with_untracked .. ":notes.lua") == "local note = 'before'",
        "git show must read exact snapshotted untracked file content"
      )
      assert(
        git(repo, "status", "--porcelain=v1", "-uall") == status_with_untracked,
        "untracked file must remain untracked after snapshot"
      )
      assert(
        assert(workspace.read_file(repo .. "/.git/index")) == index_with_untracked,
        ".git/index must stay untouched when snapshotting untracked files"
      )
    end)
  end
)

test(":PideReview parses scope arguments and file targets", function()
  with_workspace("rev-scope-args", function(_, repo)
    local review = require("pide.review")

    local sha_a = git(repo, "rev-parse", "HEAD")
    local default_branch = git(repo, "rev-parse", "--abbrev-ref", "HEAD")

    git(repo, "checkout", "-b", "feat/scope-ui")
    vim.fn.writefile(
      { "local a = 1", "local b = 44 -- feat", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    git(repo, "add", "app.lua")
    git(repo, "commit", "-m", "feat change")
    local sha_b = git(repo, "rev-parse", "HEAD")

    review.set_columns_override(140)

    vim.cmd("PideReview commit=" .. sha_b)
    local snap_commit = assert(review.current())
    assert(snap_commit.scope.kind == "commit")
    assert(snap_commit.base_ref == sha_a and snap_commit.head_ref == sha_b)
    review.close()

    vim.cmd("PideReview branch=" .. default_branch)
    local snap_branch = assert(review.current())
    assert(snap_branch.scope.kind == "branch")
    assert(snap_branch.base_ref == sha_a and snap_branch.head_ref == sha_b)
    review.close()

    vim.cmd("PideReview merge_base=" .. default_branch .. "..feat/scope-ui")
    local snap_mb = assert(review.current())
    assert(snap_mb.scope.kind == "merge_base")
    assert(snap_mb.base_ref == sha_a and snap_mb.head_ref == sha_b)
    review.close()

    vim.cmd("PideReview refs=" .. sha_a .. ".." .. sha_b)
    local snap_refs = assert(review.current())
    assert(snap_refs.scope.kind == "refs")
    assert(snap_refs.base_ref == sha_a and snap_refs.head_ref == sha_b)
    review.close()

    vim.fn.writefile(
      { "local a = 1", "local b = 55 -- dirty", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    vim.cmd("PideReview app.lua")
    local snap_file = assert(review.current())
    assert(snap_file.scope.kind == "uncommitted" and snap_file.head_ref == nil)
    review.close()
  end)
end)

test(":PideReviewScope picker selects preset and custom ref scopes", function()
  with_workspace("rev-scope-picker", function(_, repo)
    local review = require("pide.review")
    local ui = require("pide.ui")

    local sha_a = git(repo, "rev-parse", "HEAD")
    vim.fn.writefile(
      { "local a = 1", "local b = 44 -- feat", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    git(repo, "add", "app.lua")
    git(repo, "commit", "-m", "feat change")
    local sha_b = git(repo, "rev-parse", "HEAD")

    review.set_columns_override(140)

    vim.cmd("PideReviewScope")
    local picker = assert(ui.floats.active_floats()[1])
    local picker_text = table.concat(vim.api.nvim_buf_get_lines(picker.buf, 0, -1, false), "\n")
    assert(picker_text:find("Uncommitted changes", 1, true))
    assert(picker_text:find("Latest commit", 1, true))
    vim.api.nvim_feedkeys("c", "x", false)
    local picked_commit = assert(review.current())
    assert(picked_commit.scope.kind == "commit" and picked_commit.head_ref == sha_b)
    review.close()

    vim.cmd("PideReviewScope")
    vim.api.nvim_feedkeys("r", "x", false)
    local ref_input = assert(ui.floats.active_floats()[1])
    vim.api.nvim_buf_set_lines(ref_input.buf, 0, -1, false, { sha_a .. ".." .. sha_b })
    ref_input.submit()
    local picked_refs = assert(review.current())
    assert(
      picked_refs.scope.kind == "refs"
        and picked_refs.base_ref == sha_a
        and picked_refs.head_ref == sha_b
    )
    review.close()
  end)
end)

test("more menu registers and opens Review scope picker", function()
  with_workspace("rev-scope-menu", function()
    local menus = require("pide.menus")
    local ui = require("pide.ui")

    local menu_items = menus.list_items()
    local has_review_scope = false
    for _, item in ipairs(menu_items) do
      if item.id == "review_scope" and item.label == "Review scope" then
        has_review_scope = true
        break
      end
    end
    assert(has_review_scope, "more menu must register Review scope item")

    local th = assert(ui.open_thread())
    local more = assert(menus.open_more_menu(th.id))
    local more_lines = vim.api.nvim_buf_get_lines(more.buf, 0, -1, false)
    local scope_row = nil
    for i, line in ipairs(more_lines) do
      if line:find("Review scope", 1, true) then
        scope_row = i
        break
      end
    end
    assert(scope_row ~= nil)
    vim.api.nvim_win_set_cursor(more.win, { scope_row, 0 })
    more.confirm()
    local menu_picker = assert(ui.floats.active_floats()[1])
    assert(
      table
        .concat(vim.api.nvim_buf_get_lines(menu_picker.buf, 0, -1, false), "\n")
        :find("Uncommitted changes", 1, true)
    )
    menu_picker.close()
  end)
end)

test(
  "review finding builds valid PideTaskPackage and routes through unified ui.open_subagent_create",
  function()
    with_workspace("rev-subagent-pkg", function(ws, repo)
      local review = require("pide.review")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local sha_a = git(repo, "rev-parse", "HEAD")
      vim.fn.writefile(
        { "local a = 1", "local b = 42", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      git(repo, "add", "app.lua")
      git(repo, "commit", "-m", "commit B")
      local sha_b = git(repo, "rev-parse", "HEAD")

      local parent = assert(thread.create({ ws_id = ws.id, title = "ReviewParent" }))
      local run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = parent.id,
        requirement = {
          kind = "issue",
          ref = "#166",
          path = "doc/plans/phase2.md",
          revision = "r2",
        },
        scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
        axes = { standards = true, spec = true },
      }))
      local finding = assert(review.add_finding(run.review_run_id, {
        comment_id = "C-12",
        file = "app.lua",
        side = "modified",
        range = { start_line = 2, end_line = 3 },
        severity = "must_fix",
        evidence = {
          kind = "file_line",
          ref = "app.lua:2-3",
          text = "local b = 42\nlocal c = 3",
        },
        summary = "Validate numeric bounds before sum",
      }))

      local create_opts, opts_err =
        review.build_finding_subagent_opts(ws.id, run.review_run_id, finding.finding_id)
      assert(create_opts ~= nil and opts_err == nil, tostring(opts_err))
      assert(create_opts.parent_thread_id == parent.id)
      assert(create_opts.source_workspace_id == ws.id)
      assert(vim.deep_equal(create_opts.files, { "app.lua" }))
      assert(create_opts.source.kind == "review_finding")
      assert(create_opts.source.review_run_id == run.review_run_id)
      assert(create_opts.source.finding_id == finding.finding_id)
      assert(create_opts.source.comment_id == "C-12")

      local pkg, pkg_err = ui.build_task_package(create_opts.task)
      assert(pkg ~= nil and pkg_err == nil, tostring(pkg_err))
      assert(pkg.role == "worker")
      assert(pkg.context_mode == "fresh")
      assert(pkg.goal:find("[must_fix]", 1, true))
      assert(pkg.goal:find("app.lua:2-3", 1, true))
      assert(pkg.goal:find("Validate numeric bounds before sum", 1, true))
      assert(pkg.instructions:find(run.review_run_id, 1, true))
      assert(pkg.instructions:find(finding.finding_id, 1, true))
      assert(pkg.instructions:find("app.lua:2-3", 1, true))
      assert(pkg.instructions:find("local b = 42", 1, true))
      assert(vim.deep_equal(pkg.comment_ids, { "C-12" }))
      assert(#pkg.attachments >= 2)
      assert(pkg.attachments[1].kind == "artifact")
      assert(pkg.attachments[1].id == finding.finding_id)
      assert(pkg.attachments[1].path == "app.lua")
      assert(pkg.attachments[1].note:find("review_run_id=" .. run.review_run_id, 1, true))
      assert(pkg.attachments[1].note:find("severity=must_fix", 1, true))
      assert(pkg.attachments[2].kind == "comment" and pkg.attachments[2].id == "C-12")

      local form, form_err =
        review.dispatch_finding_subagent(ws.id, run.review_run_id, finding.finding_id)
      assert(form ~= nil and form_err == nil, tostring(form_err))
      assert(form.is_open())
      local state = form.get_state()
      assert(state.role == "worker")
      assert(state.goal == pkg.goal)
      assert(vim.deep_equal(state.comment_ids, { "C-12" }))
      assert(#state.attachments == #pkg.attachments)
      form.cancel()
      assert(not form.is_open())
    end)
  end
)

test(
  "dispatching finding subagent persists traceability, reverse lookup, and restores across restart",
  function()
    with_workspace("rev-subagent-trace", function(ws1, repo, ctx)
      local review = require("pide.review")
      local subagents = require("pide.subagents")
      local thread = require("pide.thread")

      local sha_a = git(repo, "rev-parse", "HEAD")
      vim.fn.writefile(
        { "local a = 1", "local b = 77", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      git(repo, "add", "app.lua")
      git(repo, "commit", "-m", "commit B")
      local sha_b = git(repo, "rev-parse", "HEAD")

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

      local form1 = assert(
        review.dispatch_finding_subagent(
          ws1.id,
          run.review_run_id,
          finding.finding_id,
          { workspace = { mode = "current", ws_id = ws1.id } }
        )
      )
      local res1, err1 = form1.submit()
      assert(res1 ~= nil and err1 == nil, tostring(err1))
      assert(res1.run ~= nil and res1.thread ~= nil)
      assert(res1.finding ~= nil and res1.dispatch_err == nil)

      local form2 = assert(
        review.dispatch_finding_subagent(
          ws1.id,
          run.review_run_id,
          finding.finding_id,
          { workspace = { mode = "current", ws_id = ws1.id } }
        )
      )
      local res2, err2 = form2.submit()
      assert(res2 ~= nil and err2 == nil, tostring(err2))
      assert(res2.run.run_id ~= res1.run.run_id)

      subagents.stop_all()

      local dispatches =
        review.get_finding_dispatches(ws1.id, run.review_run_id, finding.finding_id)
      assert(#dispatches == 2)
      assert(dispatches[1].run_id == res1.run.run_id)
      assert(dispatches[1].thread_id == res1.thread.id)
      assert(dispatches[2].run_id == res2.run.run_id)
      assert(dispatches[2].thread_id == res2.thread.id)

      local by_run1 = assert(review.find_by_run_id(ws1.id, res1.run.run_id))
      assert(by_run1.kind == "finding_dispatch")
      assert(by_run1.review_run.review_run_id == run.review_run_id)
      assert(by_run1.finding.finding_id == finding.finding_id)
      assert(by_run1.dispatch.thread_id == res1.thread.id)

      local by_run2 = assert(review.find_by_run_id(ws1.id, res2.run.run_id))
      assert(by_run2.kind == "finding_dispatch")
      assert(by_run2.finding.finding_id == finding.finding_id)
      assert(by_run2.dispatch.thread_id == res2.thread.id)

      local by_reviewer = assert(review.find_by_run_id(ws1.id, "reviewer-run-1"))
      assert(by_reviewer.kind == "reviewer_run")
      assert(by_reviewer.review_run.review_run_id == run.review_run_id)

      local disk_raw = table.concat(vim.fn.readfile(repo .. "/.pide/reviews.json"), "\n")
      local disk = vim.json.decode(disk_raw)
      local disk_f = disk.findings[finding.finding_id]
      assert(disk_f.dispatched_run_id == res2.run.run_id)
      assert(disk_f.dispatched_thread_id == res2.thread.id)
      assert(type(disk_f.dispatched_at) == "number")
      assert(#disk_f.dispatched_runs == 2)

      ctx.restart()
      local review2 = require("pide.review")
      local workspace2 = require("pide.workspace")
      local ws2 = assert(workspace2.open_default(repo, { silent = true }))

      local restored_dispatches =
        review2.get_finding_dispatches(ws2.id, run.review_run_id, finding.finding_id)
      assert(#restored_dispatches == 2)
      assert(restored_dispatches[1].run_id == res1.run.run_id)
      assert(restored_dispatches[2].run_id == res2.run.run_id)

      local restored_lookup = assert(review2.find_by_run_id(ws2.id, res1.run.run_id))
      assert(restored_lookup.kind == "finding_dispatch")
      assert(restored_lookup.review_run.review_run_id == run.review_run_id)
      assert(restored_lookup.finding.finding_id == finding.finding_id)
      assert(restored_lookup.dispatch.thread_id == res1.thread.id)

      local restored_reviewer = assert(review2.find_by_run_id(ws2.id, "reviewer-run-1"))
      assert(restored_reviewer.kind == "reviewer_run")
      assert(restored_reviewer.review_run.review_run_id == run.review_run_id)
    end)
  end
)

test(
  "finding subagent dispatch surfaces in findings picker, Comment Dock, and :PideReview",
  function()
    with_workspace("rev-subagent-ui", function(ws, repo)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local sha_a = git(repo, "rev-parse", "HEAD")
      vim.fn.writefile(
        { "local a = 1", "local b = 77", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      git(repo, "add", "app.lua")
      git(repo, "commit", "-m", "commit B")
      local sha_b = git(repo, "rev-parse", "HEAD")

      local parent = assert(thread.create({ ws_id = ws.id, title = "ReviewOrigin" }))
      local run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = parent.id,
        axes = { standards = true, spec = false },
        scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
      }))
      local linked_comment = assert(comments.create_comment({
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
        comment_id = linked_comment.id,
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
      local picker_text = table.concat(vim.api.nvim_buf_get_lines(picker.buf, 0, -1, false), "\n")
      assert(picker_text:find("run:subrun-2", 1, true))
      assert(picker_text:find("th:thread-second-002", 1, true))
      assert(picker_text:find("(+1)", 1, true))
      picker.close()

      local badge = assert(review.format_comment_dispatch_badge(linked_comment))
      assert(badge:find("run:subrun-2", 1, true))
      assert(badge:find("th:thread-second-002", 1, true))
      assert(badge:find("(+1)", 1, true))

      local dock_st = assert(comments.open_dock())
      local dock_text = table.concat(vim.api.nvim_buf_get_lines(dock_st.buf, 0, -1, false), "\n")
      assert(dock_text:find("Subagent: th:thread-sec", 1, true))
      vim.api.nvim_set_current_win(dock_st.win)
      vim.api.nvim_feedkeys("a", "tx", false)
      local dock_float = assert(ui.floats.active_floats()[1])
      assert(dock_float.get_state().goal:find("Avoid magic constant 77", 1, true))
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
      assert(rev_float.get_state().goal:find("Avoid magic constant 77", 1, true))
      rev_float.close()
      review.close()
    end)
  end
)

test("read-only workspace guard prevents persisting finding dispatch records", function()
  with_workspace("rev-subagent-readonly", function(ws, repo)
    local review = require("pide.review")

    local run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = "th-ro",
      axes = { standards = true, spec = false },
    }))
    local finding = assert(review.add_finding(run.review_run_id, {
      file = "app.lua",
      range = { start_line = 1, end_line = 1 },
      severity = "nit",
      evidence = { kind = "file_line", ref = "app.lua:1" },
      summary = "Prefer explicit return",
    }))

    local before_raw = table.concat(vim.fn.readfile(repo .. "/.pide/reviews.json"), "\n")

    ws.read_only = true
    local ro_rec, ro_rec_err =
      review.record_finding_dispatch(ws.id, run.review_run_id, finding.finding_id, {
        run_id = "run-blocked",
        thread_id = "th-blocked",
        role = "worker",
      })
    assert(ro_rec == nil and ro_rec_err == "workspace is read-only")

    local ro_form, ro_form_err = review.dispatch_finding_subagent(
      ws.id,
      run.review_run_id,
      finding.finding_id,
      { silent = true }
    )
    assert(ro_form == nil and ro_form_err == "workspace is read-only")

    local create_opts = assert(
      review.build_finding_subagent_opts(
        ws.id,
        run.review_run_id,
        finding.finding_id,
        { silent = true }
      )
    )
    local synthetic_result = {
      run = { run_id = "run-callback-blocked", role = "worker" },
      thread = { id = "th-callback-blocked" },
      task_package = create_opts.task,
    }
    create_opts.on_spawn(synthetic_result)
    assert(synthetic_result.finding == nil)
    assert(synthetic_result.dispatch_err == "workspace is read-only")

    assert(#review.get_finding_dispatches(ws.id, run.review_run_id, finding.finding_id) == 0)
    assert(review.find_by_run_id(ws.id, "run-blocked") == nil)
    assert(review.find_by_run_id(ws.id, "run-callback-blocked") == nil)
    assert(table.concat(vim.fn.readfile(repo .. "/.pide/reviews.json"), "\n") == before_raw)

    ws.read_only = false
  end)
end)

test("reviewer run rejects Spec-only start without requirement source", function()
  with_workspace("rev-spec-guard", function(ws)
    local review = require("pide.review")
    local subagents = require("pide.subagents")
    local thread = require("pide.thread")

    local parent_th = assert(thread.create({ ws_id = ws.id, title = "FeatureThread" }))
    local blocked, block_err = review.start_reviewer_run({
      ws_id = ws.id,
      thread_id = parent_th.id,
      axes = { standards = false, spec = true },
      silent = true,
    })
    assert(blocked == nil and block_err:find("Spec-axis review requires", 1, true))
    assert(#subagents.list(ws.id) == 0)
  end)
end)

test("single reviewer run covers Standards and Spec axes and lands findings", function()
  local reviewer_payload = table.concat({
    "Review complete.",
    "```pide-review-findings",
    vim.json.encode({
      version = 1,
      findings = {
        {
          axis = "standards",
          severity = "should_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          title = "Avoid magic constant",
          summary = "Extract named constant for b",
          evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
        },
        {
          axis = "spec",
          severity = "must_fix",
          file = "helper.lua",
          side = "modified",
          range = { start_line = 3, end_line = 3 },
          summary = "Missing nil guard required by #165",
          evidence = { kind = "spec_clause", ref = "Issue #165 AC #2", text = "must guard nil" },
          requirement_ref = "#165",
        },
        {
          axis = "standards",
          severity = "nit",
          file = "app.lua",
          range = { start_line = 1, end_line = 1 },
          summary = "Unverified hunch without evidence",
        },
      },
      observations = { "Might benefit from profiling later" },
    }),
    "```",
  }, "\n")

  with_workspace("rev-single-run", {
    rules = {
      { contains = "Axis 2: Spec", reply = reviewer_payload },
    },
  }, function(ws)
    local comments = require("pide.comments")
    local review = require("pide.review")
    local subagents = require("pide.subagents")
    local thread = require("pide.thread")

    local parent_th = assert(thread.create({ ws_id = ws.id, title = "FeatureThread" }))

    local started, start_err = review.start_reviewer_run({
      ws_id = ws.id,
      thread_id = parent_th.id,
      requirement = {
        kind = "issue",
        ref = "#165",
        path = "doc/plans/phase2.md",
        revision = "v1",
      },
      requirement_text = "Verify single-run Standards+Spec review and evidence gate.\n"
        .. "- AC #2: must guard nil in helper.lua",
      silent = true,
    })
    assert(started ~= nil, tostring(start_err))
    assert(started.run.role == "reviewer")
    assert(vim.deep_equal(started.task_package.workspace, { mode = "worktree" }))
    assert(started.run.execution_workspace_id ~= ws.id)
    assert(started.run.workspace_resolution.effective_mode == "worktree")
    assert(#subagents.list(ws.id) == 1)
    assert(started.child_thread ~= nil and started.child_thread.origin == "subagent")
    assert(started.child_thread.run_id == started.run.run_id)

    local instr = started.task_package.instructions
    assert(instr:find("## Axis 1: Standards", 1, true))
    assert(instr:find("## Axis 2: Spec", 1, true))
    assert(instr:find("#165", 1, true))
    assert(instr:find("pide-review-findings", 1, true))

    local rev_id = started.review_run.review_run_id
    wait_for(function()
      return review.get_reviewer_result(rev_id) ~= nil
    end, 5000)

    local res = assert(review.get_reviewer_result(rev_id))
    assert(res.status == "completed", tostring(res.error))
    assert(#res.findings == 2 and #res.comments == 2 and res.unverified_count == 2)
    assert(review.get_review_run(rev_id, ws.id).status == "completed")

    local saved_findings = review.list_findings(rev_id, ws.id)
    assert(#saved_findings == 2)
    assert(saved_findings[1].axis == "standards" and saved_findings[1].comment_id == "C-1")
    assert(saved_findings[2].axis == "spec" and saved_findings[2].comment_id == "C-2")
    assert(#comments.list(ws.id) == 2)
  end)
end)

test(
  "reviewer workspace defaults to worktree, honors overrides, and downgrades on dirty tree",
  function()
    local empty_payload = '```pide-review-findings\n{"version":1,"findings":[]}\n```'
    with_workspace("rev-workspace-mode", {
      rules = {
        { contains = "Axis 2: Spec", reply = empty_payload },
      },
    }, function(ws, repo)
      local review = require("pide.review")
      local thread = require("pide.thread")

      local parent_th = assert(thread.create({ ws_id = ws.id, title = "WorkspaceModeThread" }))
      local rev_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = parent_th.id,
        requirement = { kind = "issue", ref = "#165" },
      }))

      local default_pkg = review.build_reviewer_task_package(rev_run)
      assert(vim.deep_equal(default_pkg.workspace, { mode = "worktree" }))

      local explicit_ws_pkg = review.build_reviewer_task_package(rev_run, {
        workspace = { mode = "current", ws_id = ws.id },
      })
      assert(vim.deep_equal(explicit_ws_pkg.workspace, { mode = "current", ws_id = ws.id }))

      local same_exec_pkg = review.build_reviewer_task_package(rev_run, {
        execution_workspace_id = ws.id,
      })
      assert(vim.deep_equal(same_exec_pkg.workspace, { mode = "current", ws_id = ws.id }))

      local other_exec_pkg = review.build_reviewer_task_package(rev_run, {
        execution_workspace_id = "ws-other",
      })
      assert(vim.deep_equal(other_exec_pkg.workspace, { mode = "worktree", ws_id = "ws-other" }))

      vim.fn.writefile({ "local dirty = true" }, repo .. "/app.lua")
      local dirty_started, dirty_err = review.start_reviewer_run({
        ws_id = ws.id,
        thread_id = parent_th.id,
        requirement = { kind = "dispatch", ref = "dirty-check" },
        silent = true,
      })
      assert(dirty_started ~= nil, tostring(dirty_err))
      assert(vim.deep_equal(dirty_started.task_package.workspace, { mode = "worktree" }))
      assert(dirty_started.run.execution_workspace_id == ws.id)
      assert(dirty_started.run.workspace_resolution.effective_mode == "current")
      assert(dirty_started.run.workspace_resolution.downgraded == true)

      local rev_id = dirty_started.review_run.review_run_id
      wait_for(function()
        return review.get_reviewer_result(rev_id) ~= nil
      end, 5000)
      assert(review.get_reviewer_result(rev_id).status == "completed")
    end)
  end
)

test("reviewer run fails cleanly when output misses structured findings block", function()
  with_workspace("rev-malformed-output", {
    rules = {
      { contains = "MALFORMED_REVIEW_OUTPUT", reply = "No structured block here." },
    },
  }, function(ws)
    local comments = require("pide.comments")
    local review = require("pide.review")
    local thread = require("pide.thread")

    local parent_th = assert(thread.create({ ws_id = ws.id, title = "MalformedThread" }))
    local bad_started = assert(review.start_reviewer_run({
      ws_id = ws.id,
      thread_id = parent_th.id,
      requirement = { kind = "dispatch", ref = "MALFORMED_REVIEW_OUTPUT" },
      silent = true,
    }))
    local bad_rev_id = bad_started.review_run.review_run_id
    wait_for(function()
      return review.get_reviewer_result(bad_rev_id) ~= nil
    end, 5000)

    local bad_res = assert(review.get_reviewer_result(bad_rev_id))
    assert(
      bad_res.status == "failed" and bad_res.error:find("missing pide-review-findings", 1, true)
    )
    assert(review.get_review_run(bad_rev_id, ws.id).status == "failed")
    assert(#review.list_findings(bad_rev_id, ws.id) == 0)
    assert(#comments.list(ws.id) == 0)
  end)
end)

test("reviewer evidence gate drops unverified observations and never creates comments", function()
  with_workspace("rev-evidence-gate", function(ws)
    local comments = require("pide.comments")
    local review = require("pide.review")
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "GateThread" }))
    local rev_run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = th.id,
      requirement = { kind = "issue", ref = "#165", revision = "v1" },
      command_outputs = {
        { command = "make test", output = "FAIL helper.lua:3\nexpected non-nil", exit_code = 1 },
      },
    }))

    local raw_output = table.concat({
      "```json pide-review-findings",
      vim.json.encode({
        version = 1,
        findings = {
          {
            axis = "standards",
            severity = "P0",
            path = "app.lua",
            line_start = 2,
            line_end = 2,
            message = "Verified file_line finding",
            evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
          },
          {
            axis = "spec",
            severity = "P1",
            file = "helper.lua",
            range = { start_line = 2, end_line = 4 },
            summary = "Verified command_output finding",
            evidence = { kind = "command_output", ref = "make test", text = "FAIL helper.lua:3" },
          },
          {
            axis = "standards",
            severity = "P2",
            file = "app.lua",
            range = { start_line = 1, end_line = 1 },
            summary = "Dropped: missing evidence",
          },
          {
            axis = "spec",
            severity = "must_fix",
            file = "app.lua",
            range = { start_line = 1, end_line = 1 },
            summary = "Dropped: placeholder evidence",
            evidence = { kind = "spec_clause", ref = "TBD" },
          },
          {
            axis = "standards",
            severity = "should_fix",
            file = "app.lua",
            range = { start_line = 1, end_line = 1 },
            summary = "Dropped: file_line without line number",
            evidence = { kind = "file_line", ref = "app.lua" },
          },
          {
            axis = "standards",
            severity = "nit",
            file = "app.lua",
            range = { start_line = 1, end_line = 1 },
            summary = "Dropped: vague prose string",
            evidence = "looks suspicious",
          },
        },
        observations = { "Follow-up idea with no proof" },
      }),
      "```",
    }, "\n")

    local parsed, perr = review.parse_reviewer_output(raw_output, {
      axes = rev_run.axes,
      ws_root = ws.root,
    })
    assert(parsed ~= nil, tostring(perr))
    assert(#parsed.findings == 2)
    assert(
      parsed.findings[1].severity == "must_fix" and parsed.findings[2].severity == "should_fix"
    )
    assert(parsed.unverified_count == 5 and #parsed.dropped_observations == 5)

    local landed, lerr = review.land_findings(rev_run.review_run_id, parsed, { ws_id = ws.id })
    assert(landed ~= nil, tostring(lerr))
    assert(#landed.findings == 2 and #landed.comments == 2 and landed.unverified_count == 5)
    assert(#review.list_findings(rev_run.review_run_id, ws.id) == 2)
    assert(#comments.list(ws.id) == 2)
  end)
end)

test("parse_reviewer_output rejects duplicate fences and malformed JSON", function()
  local review = require("pide.review")

  local dup_out =
    '```pide-review-findings\n{"findings":[]}\n```\n```pide-review-findings\n{"findings":[]}\n```'
  local dup_parsed, dup_err = review.parse_reviewer_output(dup_out)
  assert(dup_parsed == nil and dup_err:find("multiple pide-review-findings", 1, true))

  local bad_json, json_err =
    review.parse_reviewer_output("```pide-review-findings\n{not-json}\n```")
  assert(bad_json == nil and json_err:find("invalid pide-review-findings JSON", 1, true))
end)

test("land_findings rejects read-only workspace", function()
  with_workspace("rev-land-readonly", function(ws)
    local comments = require("pide.comments")
    local review = require("pide.review")
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "ReadOnlyThread" }))
    local rev_run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = th.id,
      requirement = { kind = "issue", ref = "#165" },
    }))

    ws.read_only = true
    local ro_land, ro_err = review.land_findings(rev_run.review_run_id, {
      {
        axis = "standards",
        severity = "should_fix",
        file = "app.lua",
        range = { start_line = 1, end_line = 1 },
        summary = "Verified finding blocked on read-only workspace",
        evidence = { kind = "file_line", ref = "app.lua:1", text = "local a = 1" },
      },
    }, { ws_id = ws.id })
    ws.read_only = false

    assert(ro_land == nil and ro_err == "workspace is read-only")
    assert(#review.list_findings(rev_run.review_run_id, ws.id) == 0)
    assert(#comments.list(ws.id) == 0)
  end)
end)

test("landed reviewer finding comments match D15 fields and add no new comment status", function()
  with_workspace("rev-finding-comment", function(ws1, repo, ctx)
    local comments = require("pide.comments")
    local review = require("pide.review")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local sha_a = git(repo, "rev-parse", "HEAD")
    vim.fn.writefile(
      { "local a = 1", "local b = 42 -- reviewed", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    git(repo, "add", "app.lua")
    git(repo, "commit", "-m", "commit B")
    local sha_b = git(repo, "rev-parse", "HEAD")

    local th = assert(thread.create({ ws_id = ws1.id, title = "OriginThread" }))
    local rev_run = assert(review.create_review_run({
      ws_id = ws1.id,
      thread_id = th.id,
      run_id = "run-rev-1",
      requirement = { kind = "issue", ref = "#165" },
      scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
    }))

    local landed = assert(review.land_findings(rev_run.review_run_id, {
      {
        axis = "spec",
        severity = "must_fix",
        file = "app.lua",
        side = "modified",
        range = { start_line = 2, end_line = 2 },
        summary = "Constant 42 violates spec",
        evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 42 -- reviewed" },
        suggestion = "Use configured limit",
      },
    }, { ws_id = ws1.id }))

    local c = assert(landed.comments[1])
    assert(c.persisted == "sent")
    assert(c.confirmation == "pending")
    assert(#c.messages == 1 and c.messages[1].role == "agent")
    assert(c.messages[1].text:find("Constant 42 violates spec", 1, true))
    assert(c.messages[1].text:find("app.lua:2", 1, true))
    assert(c.origin == "reviewer")
    assert(c.draft_follow_up == nil)
    assert(c.selected == false)
    assert(comments.is_sendable(c) == false)
    assert(c.target_thread_id == th.id and c.target_label == "OriginThread")
    assert(c.review_run_id == rev_run.review_run_id)
    assert(c.base_ref == sha_a and c.target_ref == sha_b and c.head_ref == sha_b)
    assert(c.revision == sha_b and c.evidence.kind == "file_line")

    local tamper, tamper_err = comments.edit_draft(c.id, "overwrite finding", ws1.id)
    assert(tamper == nil and tamper_err ~= nil)

    local bad_status, bad_err = comments.create_comment({
      ws_id = ws1.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "Invalid status",
      persisted = "reviewer_finding",
    })
    assert(bad_status == nil and bad_err:find("invalid persisted status", 1, true))

    ctx.restart()
    local ws2 = assert(workspace.open_default(repo, { silent = true }))
    local restored, rerr = comments.restore_workspace(ws2)
    assert(rerr == nil and #restored == 1)
    local rc = assert(comments.get(c.id, ws2.id))
    assert(rc.persisted == "sent" and rc.confirmation == "pending")
    assert(#rc.messages == 1 and rc.messages[1].role == "agent")
    assert(rc.origin == "reviewer" and rc.draft_follow_up == nil and rc.selected == false)
    assert(comments.is_sendable(rc) == false)
    assert(rc.review_run_id == rev_run.review_run_id)
  end)
end)

test(
  "reviewer finding supports follow-up, send, and withdraw while preserving original finding",
  function()
    with_workspace("rev-finding-followup", {
      rules = {
        {
          contains = "Constant 42 violates spec",
          reply = "[C-1] Fixed constant 42 per reviewer finding.",
        },
      },
    }, function(ws)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "FixThread" }))
      local rev_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        requirement = { kind = "issue", ref = "#165" },
      }))

      local landed = assert(review.land_findings(rev_run.review_run_id, {
        {
          axis = "spec",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          summary = "Constant 42 violates spec",
          evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
        },
      }, { ws_id = ws.id }))

      local c = assert(landed.comments[1])
      local orig_text = c.messages[1].text
      assert(comments.is_sendable(c) == false)

      local dock = assert(comments.open_dock())
      local dock_text = helpers.buf_text(dock.buf)
      assert(dock_text:find("Agent:", 1, true) and not dock_text:find("User:", 1, true))

      assert(comments.set_follow_up(c.id, "Please fix this and add a guard", ws.id))
      assert(c.draft_follow_up == "Please fix this and add a guard")
      assert(c.selected == true and comments.is_sendable(c) == true)
      assert(#c.messages == 1 and c.messages[1].text == orig_text)

      assert(thread.send(th.id, "HOLD:busy"))
      wait_for(function()
        return th.status == "running"
      end, 3000)

      local sent = assert(comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c.id },
        target_thread_id = th.id,
      }))
      assert(sent.queued == true and sent.lane == "follow_up")
      assert(#c.messages == 2 and c.messages[2].role == "user")
      assert(c.draft_follow_up == nil and comments.runtime_status(ws.id, c.id) == "queued")

      assert(thread.withdraw_queue_item(th.id, "follow_up", 1))
      assert(c.persisted == "sent")
      assert(c.confirmation == "pending")
      assert(c.origin == "reviewer")
      assert(#c.messages == 1)
      assert(c.messages[1].role == "agent" and c.messages[1].text == orig_text)
      assert(c.draft_follow_up == "Please fix this and add a guard")
      assert(c.selected == true and comments.is_sendable(c) == true)
      assert(comments.runtime_status(ws.id, c.id) == nil)

      assert(thread.stop(th.id))
      local resend = assert(comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c.id },
        target_thread_id = th.id,
      }))
      assert(resend.queued == false)
      wait_for(function()
        return #c.messages == 3 and c.confirmation == "pending"
      end, 5000)
      assert(c.messages[1].role == "agent" and c.messages[1].text == orig_text)
      assert(
        c.messages[2].role == "user" and c.messages[2].text == "Please fix this and add a guard"
      )
      assert(
        c.messages[3].role == "agent"
          and c.messages[3].text == "Fixed constant 42 per reviewer finding."
      )
    end)
  end
)

test(
  "rework routing rejects steer, uses follow_up when available, and spawns subagent otherwise",
  function()
    with_workspace("rev-rework-route", {
      rules = {
        { contains = "Rework requested for ReviewRun", reply = "Applied rework fix." },
        { contains = "Fix review finding", reply = "Subagent applied fix." },
      },
    }, function(ws, repo, ctx)
      local review = require("pide.review")
      local subagents = require("pide.subagents")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local impl_th = assert(thread.create({ ws_id = ws.id, title = "ImplThread" }))
      local rev_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = impl_th.id,
        requirement = { kind = "issue", ref = "#167" },
      }))
      local landed = assert(review.land_findings(rev_run.review_run_id, {
        {
          axis = "spec",
          severity = "must_fix",
          file = "app.lua",
          range = { start_line = 2, end_line = 2 },
          summary = "Missing bounds guard on b",
          evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
        },
      }, { ws_id = ws.id }))
      local finding = assert(landed.findings[1])

      local dec_steer, dec_steer_err = review.decide_rework_route(ws.id, rev_run, { steer = true })
      assert(dec_steer == nil and dec_steer_err == review.STEER_FORBIDDEN_ERROR)

      local route_steer, route_steer_err =
        review.route_rework(ws.id, rev_run.review_run_id, { steer = true })
      assert(route_steer == nil and route_steer_err == review.STEER_FORBIDDEN_ERROR)

      local mode_steer, mode_steer_err =
        review.route_rework(ws.id, rev_run.review_run_id, { mode = "steer" })
      assert(mode_steer == nil and mode_steer_err == review.STEER_FORBIDDEN_ERROR)

      ws.read_only = true
      local ro_res, ro_err = review.route_rework(ws.id, rev_run.review_run_id)
      ws.read_only = false
      assert(ro_res == nil and ro_err == "workspace is read-only")

      assert(thread.send(impl_th.id, "HOLD:busy"))
      wait_for(function()
        return impl_th.status == "running"
      end, 3000)

      local fu_res, fu_err = review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = impl_th.id,
      })
      assert(fu_res ~= nil, tostring(fu_err))
      assert(fu_res.route == "follow_up" and fu_res.thread_id == impl_th.id)
      assert(fu_res.send_result.queued == true and fu_res.send_result.lane == "follow_up")
      assert(#impl_th.queue.steering == 0 and #impl_th.queue.follow_up == 1)
      assert(fu_res.prompt:find("Missing bounds guard on b", 1, true))
      assert(fu_res.prompt:find("app.lua:2", 1, true))
      assert(fu_res.review_run.rework_route == "follow_up")
      assert(fu_res.review_run.rework_thread_id == impl_th.id)
      assert(vim.deep_equal(fu_res.review_run.rework_finding_ids, { finding.finding_id }))

      assert(thread.stop(impl_th.id))

      impl_th.status = "needs_input"
      local needs_input_dec = assert(review.decide_rework_route(ws.id, rev_run, {
        mode = "auto",
        thread_id = impl_th.id,
      }))
      assert(
        needs_input_dec.route == "subagent"
          and needs_input_dec.reason == "target_thread_needs_input"
      )
      local needs_input_fu, needs_input_fu_err = review.route_rework(ws.id, rev_run.review_run_id, {
        mode = "follow_up",
        thread_id = impl_th.id,
      })
      assert(
        needs_input_fu == nil
          and needs_input_fu_err
          and needs_input_fu_err:find("target_thread_needs_input", 1, true)
      )
      impl_th.status = "idle"

      local fallback_dec = assert(review.decide_rework_route(ws.id, rev_run, {
        thread_id = false,
      }))
      assert(fallback_dec.route == "subagent")

      local sub_res, sub_err = review.route_rework(ws.id, rev_run.review_run_id, {
        mode = "subagent",
        workspace = { mode = "current", ws_id = ws.id },
        silent = true,
      })
      assert(sub_res ~= nil, tostring(sub_err))
      assert(sub_res.route == "subagent")
      assert(sub_res.run_id ~= nil and sub_res.thread_id ~= nil and sub_res.thread_id ~= impl_th.id)
      assert(
        sub_res.child_thread.origin == "subagent" and sub_res.child_thread.run_id == sub_res.run_id
      )
      assert(sub_res.review_run.rework_route == "subagent")
      assert(sub_res.review_run.rework_run_id == sub_res.run_id)
      assert(sub_res.review_run.rework_thread_id == sub_res.thread_id)

      local dispatches =
        review.get_finding_dispatches(ws.id, rev_run.review_run_id, finding.finding_id)
      assert(#dispatches == 1 and dispatches[1].run_id == sub_res.run_id)
      local back = assert(review.find_by_run_id(ws.id, sub_res.run_id))
      assert(back.kind == "finding_dispatch" and back.finding_id == finding.finding_id)

      wait_for(function()
        local st = subagents.status(sub_res.run_id)
        return st == "completed" or st == "failed" or st == "cancelled"
      end, 5000)

      ctx.restart()
      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      local restored_run = assert(review.get_review_run(rev_run.review_run_id, ws2.id))
      assert(restored_run.rework_route == "subagent")
      assert(restored_run.rework_run_id == sub_res.run_id)
      assert(restored_run.rework_thread_id == sub_res.thread_id)
      assert(vim.deep_equal(restored_run.rework_finding_ids, { finding.finding_id }))
    end)
  end
)

test(
  "compute_incremental_scope handles committed and uncommitted fixes without mutating git state",
  function()
    with_workspace("rev-inc-scope", function(ws, repo)
      local review = require("pide.review")

      local sha_a = git(repo, "rev-parse", "HEAD")
      vim.fn.writefile({ "local a = 1", "local b = 10", "return a + b" }, repo .. "/app.lua")
      git(repo, "add", "app.lua")
      git(repo, "commit", "-m", "commit B")
      local sha_b = git(repo, "rev-parse", "HEAD")

      local committed_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = "th-1",
        axes = { standards = true, spec = false },
        scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
      }))
      assert(committed_run.head_sha == sha_b and committed_run.snapshot_sha == nil)

      vim.fn.writefile({ "local fixed = true", "return fixed" }, repo .. "/fix_only.lua")
      git(repo, "add", "fix_only.lua")
      git(repo, "commit", "-m", "commit C fix")
      local sha_c = git(repo, "rev-parse", "HEAD")

      local inc_committed, inc_c_err =
        review.compute_incremental_scope(ws.id, committed_run.review_run_id)
      assert(inc_committed ~= nil, tostring(inc_c_err))
      assert(inc_committed.base_ref == sha_b and inc_committed.head_ref == sha_c)
      assert(inc_committed.has_uncommitted == false and inc_committed.snapshot_sha == nil)
      assert(vim.deep_equal(inc_committed.changed_files, { "fix_only.lua" }))

      vim.fn.writefile({ "local a = 1", "local b = 99 -- wip", "return a + b" }, repo .. "/app.lua")
      vim.fn.writefile({ "local staged = 1" }, repo .. "/staged_file.lua")
      git(repo, "add", "staged_file.lua")

      local wip_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = "th-1",
        axes = { standards = true, spec = false },
        scope = { kind = "uncommitted" },
      }))
      local snap_1 = assert(wip_run.snapshot_sha)

      local index_path = repo .. "/.git/index"
      local index_before = vim.fn.sha256(table.concat(vim.fn.readfile(index_path, "b"), "\n"))
      local head_before = git(repo, "rev-parse", "HEAD")

      vim.fn.writefile(
        { "local function ok() return true end", "return ok" },
        repo .. "/helper.lua"
      )
      vim.fn.writefile({ "-- untracked follow-up note" }, repo .. "/untracked_fix.lua")

      local inc_wip, inc_w_err = review.compute_incremental_scope(ws.id, wip_run.review_run_id)
      assert(inc_wip ~= nil, tostring(inc_w_err))
      assert(inc_wip.base_ref == snap_1)
      assert(inc_wip.has_uncommitted == true)
      assert(type(inc_wip.snapshot_sha) == "string" and inc_wip.snapshot_sha ~= snap_1)
      assert(inc_wip.head_ref == inc_wip.snapshot_sha)
      assert(vim.deep_equal(inc_wip.changed_files, { "helper.lua", "untracked_fix.lua" }))

      local index_after = vim.fn.sha256(table.concat(vim.fn.readfile(index_path, "b"), "\n"))
      assert(index_after == index_before, ".git/index must not be mutated")
      assert(git(repo, "rev-parse", "HEAD") == head_before, "HEAD must not be mutated")

      local missing, missing_err = review.compute_incremental_scope(ws.id, "revrun-999")
      assert(missing == nil and missing_err:find("unknown prior review run", 1, true))
    end)
  end
)

test(
  "compute_blast_radius collects strictly changed_files, literal grep_hits, and finding_evidence",
  function()
    with_workspace("rev-blast-radius", function(ws, repo)
      local review = require("pide.review")

      vim.fn.writefile({
        "local M = {}",
        "function M.compute_invoice_total(items)",
        "  return #items",
        "end",
        "return M",
      }, repo .. "/billing.lua")
      vim.fn.writefile({
        'local billing = require("billing")',
        "return billing.compute_invoice_total({ 1, 2 })",
      }, repo .. "/caller.lua")
      git(repo, "add", "billing.lua", "caller.lua")
      git(repo, "commit", "-m", "add billing and caller")
      local sha_base = git(repo, "rev-parse", "HEAD")

      vim.fn.writefile({
        "local M = {}",
        "function M.compute_invoice_total(items)",
        "  return items and #items or 0",
        "end",
        "return M",
      }, repo .. "/billing.lua")
      git(repo, "add", "billing.lua")
      git(repo, "commit", "-m", "guard nil items")
      local sha_head = git(repo, "rev-parse", "HEAD")

      local prior_findings = {
        {
          finding_id = "finding-1",
          file = "billing.lua",
          range = { start_line = 2, end_line = 4 },
          summary = "Handle nil input in `compute_invoice_total`",
          evidence = {
            kind = "file_line",
            ref = "billing.lua:3",
            text = "return #items",
          },
        },
      }

      local br, br_err = review.compute_blast_radius(ws.id, sha_base, sha_head, prior_findings)
      assert(br ~= nil, tostring(br_err))

      local key_count = 0
      for k in pairs(br) do
        key_count = key_count + 1
        assert(k == "changed_files" or k == "grep_hits" or k == "finding_evidence")
      end
      assert(key_count == 3)
      assert(vim.deep_equal(br.changed_files, { "billing.lua" }))

      local found_caller_hit = false
      for _, hit in ipairs(br.grep_hits) do
        assert(not hit.path:find("\\", 1, true))
        assert(type(hit.line) == "number" and hit.line >= 1)
        if hit.path == "caller.lua" and hit.term == "compute_invoice_total" then
          found_caller_hit = true
          assert(hit.line == 2 and hit.text:find("compute_invoice_total", 1, true))
        end
      end
      assert(found_caller_hit, "expected literal grep hit in caller.lua")

      assert(#br.finding_evidence == 1)
      assert(br.finding_evidence[1].finding_id == "finding-1")
      assert(br.finding_evidence[1].path == "billing.lua")
      assert(br.finding_evidence[1].line_start == 2 and br.finding_evidence[1].line_end == 4)
      assert(br.finding_evidence[1].evidence.ref == "billing.lua:3")

      local bounded =
        assert(review.compute_blast_radius(ws.id, sha_base, sha_head, prior_findings, {
          max_hits = 1,
        }))
      assert(#bounded.grep_hits <= 1)
    end)
  end
)

test(
  "fix loop end-to-end: review -> finding -> rework -> uncommitted fix -> incremental re-review",
  function()
    local initial_finding_output = table.concat({
      "```pide-review-findings",
      vim.json.encode({
        version = 1,
        findings = {
          {
            axis = "spec",
            severity = "must_fix",
            file = "app.lua",
            side = "modified",
            range = { start_line = 2, end_line = 2 },
            title = "Zero limit violates spec",
            summary = "validate_retry_limit must not allow zero",
            evidence = {
              kind = "file_line",
              ref = "app.lua:2",
              text = "local validate_retry_limit = 0",
            },
          },
        },
        observations = {},
      }),
      "```",
    }, "\n")
    local clean_rereview_output = '```pide-review-findings\n{"version":1,"findings":[]}\n```'

    with_workspace("rev-e2e-fix-loop", {
      rules = {
        { contains = "Incremental Re-Review Context", reply = clean_rereview_output },
        { contains = "Rework requested for ReviewRun", reply = "Fixed validate_retry_limit." },
        { contains = "Axis 2: Spec", reply = initial_finding_output },
      },
    }, function(ws, repo, ctx)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local impl_th = assert(thread.create({ ws_id = ws.id, title = "ImplLoopThread" }))

      vim.fn.writefile({
        "local a = 1",
        "local validate_retry_limit = 0",
        "return a + validate_retry_limit",
      }, repo .. "/app.lua")

      local initial = assert(review.start_reviewer_run({
        ws_id = ws.id,
        thread_id = impl_th.id,
        requirement = { kind = "issue", ref = "#167" },
        scope = { kind = "uncommitted" },
        silent = true,
      }))
      local initial_rev_id = initial.review_run.review_run_id
      local initial_snap = assert(initial.review_run.snapshot_sha)

      wait_for(function()
        return review.get_reviewer_result(initial_rev_id) ~= nil
      end, 5000)

      local init_res = assert(review.get_reviewer_result(initial_rev_id))
      assert(init_res.status == "completed" and #init_res.findings == 1 and #init_res.comments == 1)
      local finding_comment = assert(comments.get(init_res.comments[1].id, ws.id))
      assert(finding_comment.origin == "reviewer" and finding_comment.confirmation == "pending")

      local dock = assert(comments.open_dock())
      local dock_text = helpers.buf_text(dock.buf)
      assert(dock_text:find("[Pending] Mod:L2 app.lua", 1, true))
      assert(dock_text:find("Agent: [must_fix", 1, true))
      comments.close_dock()
      assert(not comments.is_dock_open())

      local rework = assert(review.route_rework(ws.id, initial_rev_id, {
        thread_id = impl_th.id,
      }))
      assert(rework.route == "follow_up" and rework.thread_id == impl_th.id)
      wait_for(function()
        return impl_th.status ~= "running"
      end, 5000)

      vim.fn.writefile({
        "local a = 1",
        "local validate_retry_limit = 3",
        "return a + validate_retry_limit",
      }, repo .. "/app.lua")
      vim.fn.writefile({
        "-- references validate_retry_limit from uncommitted consumer",
        "local ref = 'validate_retry_limit'",
        "return ref",
      }, repo .. "/consumer.lua")

      ws.read_only = true
      local ro_rereview, ro_err = review.start_incremental_rereview(ws.id, initial_rev_id, {
        silent = true,
      })
      ws.read_only = false
      assert(ro_rereview == nil and ro_err == "workspace is read-only")

      local rereview, rr_err = review.start_incremental_rereview(ws.id, initial_rev_id, {
        silent = true,
      })
      assert(rereview ~= nil, tostring(rr_err))

      local rr_run = rereview.review_run
      assert(rr_run.parent_review_run_id == initial_rev_id)
      assert(rr_run.incremental == true)
      assert(rr_run.base_ref == initial_snap)
      assert(rr_run.snapshot_sha ~= nil and rr_run.snapshot_sha ~= initial_snap)
      assert(rr_run.head_ref == rr_run.snapshot_sha)
      assert(vim.deep_equal(rr_run.blast_radius.changed_files, { "app.lua", "consumer.lua" }))
      assert(#rr_run.blast_radius.finding_evidence == 1)

      local has_consumer_grep = false
      for _, hit in ipairs(rr_run.blast_radius.grep_hits) do
        if hit.path == "consumer.lua" and hit.term == "validate_retry_limit" then
          has_consumer_grep = true
        end
      end
      assert(has_consumer_grep, "expected blast radius grep hit in uncommitted consumer.lua")

      local instructions = rereview.task_package.instructions
      assert(instructions:find("Incremental Re-Review Context", 1, true))
      assert(instructions:find(initial_rev_id, 1, true))
      assert(instructions:find("Blast Radius (D16)", 1, true))
      assert(instructions:find("validate_retry_limit must not allow zero", 1, true))

      wait_for(function()
        return review.get_reviewer_result(rr_run.review_run_id) ~= nil
      end, 5000)

      local rr_res = assert(review.get_reviewer_result(rr_run.review_run_id))
      assert(rr_res.status == "completed" and #rr_res.findings == 0)

      ctx.restart()
      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      local restored_rr = assert(review.get_review_run(rr_run.review_run_id, ws2.id))
      assert(restored_rr.parent_review_run_id == initial_rev_id)
      assert(restored_rr.incremental == true)
      assert(restored_rr.status == "completed")
      assert(restored_rr.snapshot_sha == rr_run.snapshot_sha)
      assert(vim.deep_equal(restored_rr.blast_radius.changed_files, { "app.lua", "consumer.lua" }))
    end)
  end
)

test("corrupt reviews.json blocks writes and is preserved across restore_workspace", function()
  with_workspace("rev-corrupt-index", function(_, repo, ctx)
    local review = require("pide.review")
    local workspace = require("pide.workspace")
    local reviews_path = repo .. "/.pide/reviews.json"

    for _, bad_payload in ipairs({
      "{broken-json",
      "[]",
      vim.json.encode({ version = 1, review_runs = { "bad-array" } }),
      vim.json.encode({ version = 1, review_runs = { r1 = "not-an-object" } }),
      vim.json.encode({
        version = 1,
        review_runs = {
          ["revrun-1"] = { review_run_id = "dup" },
          ["revrun-2"] = { review_run_id = "dup" },
        },
      }),
      vim.json.encode({
        version = 1,
        review_runs = vim.empty_dict(),
        findings = { f1 = "not-an-object" },
      }),
    }) do
      ctx.restart()
      vim.fn.mkdir(repo .. "/.pide", "p")
      vim.fn.writefile({ bad_payload }, reviews_path)
      local corrupt_raw = helpers.read_file(reviews_path)

      local ws = assert(workspace.open_default(repo, { silent = true }))
      local restored, rest_err = review.restore_workspace(ws)
      assert(restored == nil and type(rest_err) == "string")
      assert(#review.list_review_runs(ws.id) == 0)
      assert(helpers.read_file(reviews_path) == corrupt_raw)

      local created, create_err = review.create_review_run({
        ws_id = ws.id,
        thread_id = "th-1",
        scope = { kind = "uncommitted", base_ref = "HEAD" },
        axes = { standards = true, spec = false },
      })
      assert(created == nil and type(create_err) == "string")
      assert(helpers.read_file(reviews_path) == corrupt_raw)
    end
  end)
end)

test(
  "review run persists source_origin, validates rework origin, and records dispatch origin",
  function()
    with_workspace("rev-origin-restore", function(ws, repo, ctx)
      local review = require("pide.review")
      local util = require("pide.util")
      local workspace = require("pide.workspace")

      local ws_origin = assert(workspace.origin_of(ws))
      local run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = "th-1",
        scope = { kind = "uncommitted", base_ref = "HEAD" },
        axes = { standards = true, spec = false },
      }))
      assert(workspace.same_origin(run.source_origin, ws_origin))

      local finding = assert(review.add_finding(run.review_run_id, {
        file = "app.lua",
        side = "modified",
        range = { start_line = 1, end_line = 1 },
        severity = "must_fix",
        summary = "Check dispatch origin",
        evidence = { kind = "file_line", ref = "app.lua:1" },
      }, ws.id))

      local create_opts =
        assert(review.build_finding_subagent_opts(ws.id, run.review_run_id, finding.finding_id, {
          silent = true,
        }))
      local spawn_res = {
        run = { run_id = "run-exec-1", role = "worker" },
        thread = { id = "th-exec-1", ws_id = ws.id },
        task_package = { role = "worker" },
      }
      create_opts.on_spawn(spawn_res)
      local dispatches = review.get_finding_dispatches(ws.id, run.review_run_id, finding.finding_id)
      assert(#dispatches == 1 and workspace.same_origin(dispatches[1].execution_origin, ws_origin))

      local saved = assert(vim.json.decode(helpers.read_file(repo .. "/.pide/reviews.json")))
      saved.review_runs["revrun-follow-ok"] = {
        review_run_id = "revrun-follow-ok",
        ws_id = "ws-old-1",
        source_origin = ws_origin,
        thread_id = "th-1",
        scope = { kind = "uncommitted", base_ref = "HEAD" },
        axes = { standards = true, spec = false },
        rework_route = "follow_up",
        rework_thread_id = "th-1",
        status = "completed",
        created_at = 100,
        updated_at = 100,
      }
      saved.review_runs["revrun-follow-moved"] = {
        review_run_id = "revrun-follow-moved",
        ws_id = "ws-old-1",
        source_origin = {
          project_id = ws_origin.project_id,
          root = util.normalize_path(ctx.run_dir .. "/moved-elsewhere"),
        },
        thread_id = "th-1",
        scope = { kind = "uncommitted", base_ref = "HEAD" },
        axes = { standards = true, spec = false },
        rework_route = "follow_up",
        rework_thread_id = "th-1",
        status = "completed",
        created_at = 101,
        updated_at = 101,
      }
      saved.review_runs["revrun-subagent-legacy"] = {
        review_run_id = "revrun-subagent-legacy",
        ws_id = "ws-old-1",
        source_origin = ws_origin,
        thread_id = "th-1",
        scope = { kind = "uncommitted", base_ref = "HEAD" },
        axes = { standards = true, spec = false },
        rework_route = "subagent",
        rework_run_id = "run-old-1",
        status = "completed",
        created_at = 102,
        updated_at = 102,
      }
      assert(ws.store:write_json("reviews.json", saved))

      ctx.restart()
      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      assert(review.restore_workspace(ws2))

      local r_ok = assert(review.get_review_run("revrun-follow-ok", ws2.id))
      assert(workspace.same_origin(r_ok.source_origin, ws2))
      assert(r_ok.source_origin_unverified == nil)
      assert(workspace.same_origin(r_ok.rework_target_origin, ws2))
      assert(r_ok.rework_target_unverified == nil)

      local r_moved = assert(review.get_review_run("revrun-follow-moved", ws2.id))
      assert(r_moved.source_origin_unverified == true)
      assert(r_moved.rework_target_origin == nil and r_moved.rework_target_unverified == true)

      local r_sub = assert(review.get_review_run("revrun-subagent-legacy", ws2.id))
      assert(r_sub.rework_target_origin == nil and r_sub.rework_target_unverified == true)

      local restored_dispatches =
        review.get_finding_dispatches(ws2.id, run.review_run_id, finding.finding_id)
      assert(
        #restored_dispatches == 1
          and workspace.same_origin(restored_dispatches[1].execution_origin, ws2)
      )
    end)
  end
)

test("frozen A..B materialization reads A and B when HEAD is C with deletes and renames", function()
  with_workspace("rev-frozen-ab-head-c", function(ws, repo)
    local review = require("pide.review")
    local thread = require("pide.thread")

    vim.fn.writefile({ "local obsolete = true", "return obsolete" }, repo .. "/obsolete.lua")
    vim.fn.writefile({ "local old_name = 1", "return old_name" }, repo .. "/old_mod.lua")
    git(repo, "add", "obsolete.lua", "old_mod.lua")
    git(repo, "commit", "-m", "commit A")
    local sha_a = git(repo, "rev-parse", "HEAD")

    vim.fn.writefile(
      { "local a = 1", "local b = 42 -- bug_in_B", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    vim.fn.delete(repo .. "/obsolete.lua")
    vim.fn.delete(repo .. "/old_mod.lua")
    vim.fn.writefile(
      { "local old_name = 1", "local renamed_in_B = true", "return old_name" },
      repo .. "/new_mod.lua"
    )
    git(repo, "add", "-A")
    git(repo, "commit", "-m", "commit B")
    local sha_b = git(repo, "rev-parse", "HEAD")

    vim.fn.writefile(
      { "local a = 1", "local b = 2 -- fixed_in_C", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    vim.fn.writefile({ "local only_in_C = true" }, repo .. "/c_only.lua")
    git(repo, "add", "-A")
    git(repo, "commit", "-m", "commit C")
    local sha_c = git(repo, "rev-parse", "HEAD")
    assert(git(repo, "rev-parse", "HEAD") == sha_c and sha_c ~= sha_b)

    local th = assert(thread.create({ ws_id = ws.id, title = "FrozenABThread" }))
    local rev_run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = th.id,
      axes = { standards = true, spec = false },
      scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
    }))
    assert(rev_run.frozen.base_sha == sha_a and rev_run.frozen.head_sha == sha_b)
    assert(rev_run.frozen.source == "git_refs")
    assert(rev_run.frozen.includes_unsaved_buffers == false)

    local mat = assert(review.materialize_frozen_review(repo, rev_run))
    assert(mat.partial_coverage == false and mat.coverage.full_coverage == true)

    local instr = review.build_reviewer_instructions(rev_run, { ws = ws, materialization = mat })
    assert(instr:find("local b = 2", 1, true), "must include original A content")
    assert(instr:find("local b = 42 -- bug_in_B", 1, true), "must include frozen B issue")
    assert(not instr:find("fixed_in_C", 1, true), "must never leak HEAD=C content")
    assert(not instr:find("only_in_C", 1, true), "must never leak files added in C")
    assert(instr:find("obsolete.lua (D)", 1, true), "must report deleted file")
    assert(instr:find("local obsolete = true", 1, true), "must include deleted file Base content")
    assert(
      instr:find("old_mod.lua -> new_mod.lua (R)", 1, true),
      "must report renamed file with old and new paths"
    )
    assert(instr:find("renamed_in_B", 1, true), "must include renamed file Modified content")
  end)
end)

test("frozen uncommitted snapshot isolates post-snapshot WIP edits", function()
  with_workspace("rev-frozen-wip-snap", function(ws, repo)
    local review = require("pide.review")
    local thread = require("pide.thread")

    vim.fn.writefile(
      { "local a = 1", "local wip = 'frozen_v1'", "local c = 3", "return a + c" },
      repo .. "/app.lua"
    )

    local th = assert(thread.create({ ws_id = ws.id, title = "FrozenWipThread" }))
    local rev_run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = th.id,
      axes = { standards = true, spec = false },
      scope = { kind = "uncommitted" },
    }))
    assert(rev_run.frozen.source == "worktree_snapshot")
    assert(rev_run.frozen.snapshot_sha == rev_run.snapshot_sha)
    assert(rev_run.frozen.includes_unsaved_buffers == false)

    vim.fn.writefile(
      { "local a = 1", "local wip = 'mutated_after_snap'", "local c = 3", "return a + c" },
      repo .. "/app.lua"
    )
    local instr = review.build_reviewer_instructions(rev_run, { ws = ws })
    assert(instr:find("frozen_v1", 1, true), "frozen WIP review must keep snapshotted content")
    assert(
      not instr:find("mutated_after_snap", 1, true),
      "post-snapshot WIP edits must not alter frozen review inputs"
    )
  end)
end)

test(
  "frozen uncommitted snapshot excludes unsaved buffers by default and includes them on opt-in",
  function()
    with_workspace("rev-frozen-unsaved-buf", function(_, repo)
      local review = require("pide.review")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/helper.lua"))
      local helper_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(helper_buf, 2, 3, false, { "  return x * 99 -- unsaved_edit" })
      assert(vim.bo[helper_buf].modified == true)

      local excl_scope = assert(review.resolve_frozen_scope(repo, { kind = "uncommitted" }))
      assert(excl_scope.includes_unsaved_buffers == false)
      local found_excl = false
      for _, item in ipairs(excl_scope.omitted_files) do
        if item.path == "helper.lua" and item.reason == "unsaved_buffer_excluded" then
          found_excl = true
        end
      end
      assert(found_excl, "excluded unsaved buffer must be listed in omitted_files")

      local incl_scope = assert(review.resolve_frozen_scope(repo, { kind = "uncommitted" }, {
        include_unsaved_buffers = true,
      }))
      assert(incl_scope.includes_unsaved_buffers == true)
      local incl_mat = assert(review.materialize_frozen_review(repo, incl_scope))
      assert(incl_mat.partial_coverage == false)
      local found_unsaved_line = false
      for _, f in ipairs(incl_mat.materialized_files) do
        if f.path == "helper.lua" and f.modified_lines[3]:find("unsaved_edit", 1, true) then
          found_unsaved_line = true
        end
      end
      assert(found_unsaved_line, "snapshot with include_unsaved_buffers must contain buffer text")
      assert(vim.bo[helper_buf].modified == true, "capturing snapshot must not save dirty buffer")
    end)
  end
)

test("start_reviewer_run refuses reused execution worktree with mismatched HEAD", function()
  with_workspace("rev-exec-wt-mismatch", function(ws, repo, ctx)
    local review = require("pide.review")
    local subagents = require("pide.subagents")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local sha_a = git(repo, "rev-parse", "HEAD")
    vim.fn.writefile(
      { "local a = 1", "local b = 20 -- commit B", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    git(repo, "add", "app.lua")
    git(repo, "commit", "-m", "commit B")
    local sha_b = git(repo, "rev-parse", "HEAD")

    vim.fn.writefile(
      { "local a = 1", "local b = 30 -- commit C", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    git(repo, "add", "app.lua")
    git(repo, "commit", "-m", "commit C")
    local sha_c = git(repo, "rev-parse", "HEAD")

    local wt_base = ctx.run_dir .. "/exec-wt-base"
    vim.fn.mkdir(wt_base, "p")
    local wt_c = assert(workspace.create_managed({
      source_root = repo,
      name = "wt-at-c",
      branch = "review/wt-at-c",
      base_ref = sha_c,
      worktree_base = wt_base,
      silent = true,
    }))

    local th = assert(thread.create({ ws_id = ws.id, title = "ExecMismatchThread" }))
    local mismatch, mis_err = review.start_reviewer_run({
      ws_id = ws.id,
      thread_id = th.id,
      axes = { standards = true, spec = false },
      scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
      execution_workspace_id = wt_c.id,
      silent = true,
    })
    assert(mismatch == nil and mis_err and mis_err:find("HEAD mismatch", 1, true))
    assert(#review.list_review_runs(ws.id) == 0)
    assert(#subagents.list(ws.id) == 0)
  end)
end)

test("start_reviewer_run rejects reused worktree at base_sha for uncommitted snapshot", function()
  with_workspace("rev-exec-wt-base-snap", function(ws, repo, ctx)
    local review = require("pide.review")
    local subagents = require("pide.subagents")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local base_sha = git(repo, "rev-parse", "HEAD")
    vim.fn.writefile(
      { "local a = 1", "local wip = 'uncommitted_edit'", "local c = 3", "return a + c" },
      repo .. "/app.lua"
    )

    local wt_base = ctx.run_dir .. "/exec-wt-snap"
    vim.fn.mkdir(wt_base, "p")
    local wt_at_base = assert(workspace.create_managed({
      source_root = repo,
      name = "wt-at-base",
      branch = "review/wt-at-base",
      base_ref = base_sha,
      worktree_base = wt_base,
      silent = true,
    }))

    local th = assert(thread.create({ ws_id = ws.id, title = "ExecSnapBaseThread" }))
    local res, err = review.start_reviewer_run({
      ws_id = ws.id,
      thread_id = th.id,
      axes = { standards = true, spec = false },
      scope = { kind = "uncommitted" },
      execution_workspace_id = wt_at_base.id,
      silent = true,
    })
    assert(res == nil and err and err:find("HEAD mismatch", 1, true))
    assert(#review.list_review_runs(ws.id) == 0)
    assert(#subagents.list(ws.id) == 0)
  end)
end)

test("start_reviewer_run refuses dirty reused execution worktree", function()
  with_workspace("rev-exec-wt-dirty", function(ws, repo, ctx)
    local review = require("pide.review")
    local subagents = require("pide.subagents")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local sha_a = git(repo, "rev-parse", "HEAD")
    vim.fn.writefile(
      { "local a = 1", "local b = 20 -- commit B", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    git(repo, "add", "app.lua")
    git(repo, "commit", "-m", "commit B")
    local sha_b = git(repo, "rev-parse", "HEAD")

    local wt_base = ctx.run_dir .. "/exec-wt-dirty"
    vim.fn.mkdir(wt_base, "p")
    local wt_b = assert(workspace.create_managed({
      source_root = repo,
      name = "wt-at-b",
      branch = "review/wt-at-b",
      base_ref = sha_b,
      worktree_base = wt_base,
      silent = true,
    }))
    vim.fn.writefile({ "-- dirty edit in reused worktree" }, wt_b.root .. "/dirty.lua")

    local th = assert(thread.create({ ws_id = ws.id, title = "ExecDirtyThread" }))
    local dirty_res, dirty_err = review.start_reviewer_run({
      ws_id = ws.id,
      thread_id = th.id,
      axes = { standards = true, spec = false },
      scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
      execution_workspace_id = wt_b.id,
      silent = true,
    })
    assert(dirty_res == nil and dirty_err and dirty_err:find("dirty", 1, true))
    assert(#review.list_review_runs(ws.id) == 0)
    assert(#subagents.list(ws.id) == 0)
  end)
end)

test("start_reviewer_run dispatches on clean reused execution worktree at matching HEAD", function()
  local clean_payload = '```pide-review-findings\n{"version":1,"findings":[]}\n```'
  with_workspace("rev-exec-wt-clean", {
    rules = {
      { contains = "Frozen Review Materialization", reply = clean_payload },
    },
  }, function(ws, repo, ctx)
    local review = require("pide.review")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local sha_a = git(repo, "rev-parse", "HEAD")
    vim.fn.writefile(
      { "local a = 1", "local b = 20 -- commit B", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    git(repo, "add", "app.lua")
    git(repo, "commit", "-m", "commit B")
    local sha_b = git(repo, "rev-parse", "HEAD")

    local wt_base = ctx.run_dir .. "/exec-wt-clean"
    vim.fn.mkdir(wt_base, "p")
    local wt_b = assert(workspace.create_managed({
      source_root = repo,
      name = "wt-at-b",
      branch = "review/wt-at-b",
      base_ref = sha_b,
      worktree_base = wt_base,
      silent = true,
    }))

    local th = assert(thread.create({ ws_id = ws.id, title = "ExecCleanThread" }))
    local ok_res, ok_err = review.start_reviewer_run({
      ws_id = ws.id,
      thread_id = th.id,
      axes = { standards = true, spec = false },
      scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
      execution_workspace_id = wt_b.id,
      silent = true,
    })
    assert(ok_res ~= nil, tostring(ok_err))
    assert(ok_res.run.execution_workspace_id == wt_b.id)
    local rev_id = ok_res.review_run.review_run_id
    wait_for(function()
      return review.get_reviewer_result(rev_id) ~= nil
    end, 5000)
    local finished = assert(review.get_reviewer_result(rev_id))
    assert(finished.status == "completed" and finished.full_pass == true)
  end)
end)

test("partial coverage from binary or budget-truncated files never claims full pass", function()
  local empty_payload = '```pide-review-findings\n{"version":1,"findings":[]}\n```'
  with_workspace("rev-partial-coverage", {
    rules = {
      { contains = "Coverage: PARTIAL", reply = empty_payload },
    },
  }, function(ws, repo)
    local review = require("pide.review")
    local thread = require("pide.thread")

    local sha_a = git(repo, "rev-parse", "HEAD")

    local bin_f = assert(io.open(repo .. "/logo.bin", "wb"))
    bin_f:write("\137PNG\r\n\26\n\0\0\0\rIHDR\0\1\2\3")
    bin_f:close()
    vim.fn.writefile({ "local x = 1", "local y = 2", "return x + y" }, repo .. "/alpha.lua")
    vim.fn.writefile({ "local p = 1", "local q = 2", "return p + q" }, repo .. "/beta.lua")
    git(repo, "add", "logo.bin", "alpha.lua", "beta.lua")
    git(repo, "commit", "-m", "add binary and text files")
    local sha_b = git(repo, "rev-parse", "HEAD")

    local th = assert(thread.create({ ws_id = ws.id, title = "PartialCovThread" }))
    local started, start_err = review.start_reviewer_run({
      ws_id = ws.id,
      thread_id = th.id,
      axes = { standards = true, spec = false },
      scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
      materialization_opts = { max_files = 1 },
      silent = true,
    })
    assert(started ~= nil, tostring(start_err))
    assert(started.coverage.partial_coverage == true)
    assert(started.coverage.status == "partial")

    local saw_binary, saw_budget = false, false
    for _, item in ipairs(started.coverage.omitted_files) do
      if item.path == "logo.bin" and item.reason == "binary" then
        saw_binary = true
      elseif item.path == "beta.lua" and item.reason == "budget_truncated" then
        saw_budget = true
      end
    end
    assert(saw_binary, "binary file must be explicitly marked omitted")
    assert(saw_budget, "budget-truncated file must be explicitly marked omitted")
    assert(started.task_package.instructions:find("Coverage: PARTIAL", 1, true))

    local rev_id = started.review_run.review_run_id
    wait_for(function()
      return review.get_reviewer_result(rev_id) ~= nil
    end, 5000)

    local res = assert(review.get_reviewer_result(rev_id))
    assert(res.status == "completed" and #res.findings == 0)
    assert(res.partial_coverage == true)
    assert(res.full_pass == false, "partial review must never claim full_pass")
    assert(res.verdict == "incomplete", "partial review with 0 findings must report incomplete")

    local saved_run = assert(review.get_review_run(rev_id, ws.id))
    assert(saved_run.partial_coverage == true and saved_run.full_pass == false)
    assert(saved_run.verdict == "incomplete")
  end)
end)

test("materialize_frozen_review marks missing Git object as partial coverage", function()
  with_workspace("rev-missing-obj", function(_, repo)
    local review = require("pide.review")
    local sha_a = git(repo, "rev-parse", "HEAD")

    local missing_mat = assert(review.materialize_frozen_review(repo, {
      kind = "refs",
      base_sha = sha_a,
      head_sha = string.rep("f", 40),
      target_sha = string.rep("f", 40),
      source = "git_refs",
    }))
    assert(missing_mat.partial_coverage == true and missing_mat.coverage.full_coverage == false)
    assert(missing_mat.omitted_files[1].reason == "missing_object")
  end)
end)

test(
  "pre-landing evidence rejects wrong side, out-of-bounds line, deleted file, and stale snapshot",
  function()
    with_workspace("rev-evidence-file-rejects", function(ws, repo)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")

      vim.fn.writefile({ "local deleted_line = 1" }, repo .. "/gone.lua")
      git(repo, "add", "gone.lua")
      git(repo, "commit", "-m", "commit A")
      local sha_a = git(repo, "rev-parse", "HEAD")

      vim.fn.writefile(
        { "local a = 1", "local b = 42 -- modified_B", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      vim.fn.delete(repo .. "/gone.lua")
      git(repo, "add", "-A")
      git(repo, "commit", "-m", "commit B")
      local sha_b = git(repo, "rev-parse", "HEAD")

      local th = assert(thread.create({ ws_id = ws.id, title = "RejectFileThread" }))
      local rev_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
        scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
      }))

      local landed = assert(review.land_findings(rev_run.review_run_id, {
        {
          axis = "standards",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 999, end_line = 999 },
          summary = "Out of bounds line must not clamp to 1",
          evidence = { kind = "file_line", ref = "app.lua:999" },
        },
        {
          axis = "standards",
          severity = "must_fix",
          file = "gone.lua",
          side = "modified",
          range = { start_line = 1, end_line = 1 },
          summary = "Deleted file cited on modified side",
          evidence = { kind = "file_line", ref = "gone.lua:1", text = "local deleted_line = 1" },
        },
        {
          axis = "standards",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          summary = "Quote belongs to base side, not modified",
          evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
        },
        {
          axis = "standards",
          severity = "must_fix",
          file = "ghost.lua",
          side = "modified",
          range = { start_line = 1, end_line = 1 },
          summary = "Nonexistent file in snapshot",
          evidence = { kind = "file_line", ref = "ghost.lua:1", text = "local ghost = true" },
        },
        {
          axis = "standards",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          revision = sha_a,
          summary = "Finding built against stale snapshot revision",
          evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 42 -- modified_B" },
        },
      }, { ws_id = ws.id }))

      assert(#landed.findings == 0, "invalid findings must never become formal Findings")
      assert(#landed.comments == 0, "invalid findings must never create formal comments")
      assert(#comments.list(ws.id) == 0)
      assert(#landed.rejected_findings == 5)
      assert(#landed.unverified_observations == 5)

      local reasons = {}
      for _, rej in ipairs(landed.rejected_findings) do
        reasons[rej.reason] = (reasons[rej.reason] or 0) + 1
        assert(type(rej.raw) == "table" and type(rej.raw.summary) == "string")
      end
      assert(reasons.line_out_of_bounds == 1)
      assert(reasons.wrong_side == 2)
      assert(reasons.file_not_in_snapshot == 1)
      assert(reasons.stale_snapshot == 1)

      -- Invalid findings must never enter automatic rework.
      local rework_res, rework_err = review.route_rework(ws.id, rev_run.review_run_id)
      assert(rework_res == nil and rework_err:find("no open findings", 1, true))
    end)
  end
)

test(
  "pre-landing evidence rejects fabricated command_output and accepts observable background output",
  function()
    with_workspace("rev-evidence-cmd", function(ws)
      local background = require("pide.background")
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "CmdEvidenceThread" }))
      local rev_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
      }))

      local task = assert(background.start({
        ws_id = ws.id,
        command = { helpers.PYTHON, "-c", "print('OBSERVED_FAIL app.lua:2')" },
        reason = "verify observable command output",
      }))
      wait_for(function()
        local cur = background.get(task.task_id)
        return cur and cur.status ~= "running"
      end, 5000)

      local landed = assert(review.land_findings(rev_run.review_run_id, {
        {
          axis = "standards",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          summary = "Fabricated command never ran",
          evidence = { kind = "command_output", ref = "make nonexistent", text = "FAIL: fake" },
        },
        {
          axis = "standards",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          summary = "Real command with fabricated output text",
          evidence = { kind = "command_output", ref = task.task_id, text = "FABRICATED_LINE_999" },
        },
        {
          axis = "standards",
          severity = "should_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          summary = "Real observed background failure",
          evidence = {
            kind = "command_output",
            ref = task.task_id,
            text = "OBSERVED_FAIL app.lua:2",
          },
        },
      }, { ws_id = ws.id }))

      assert(#landed.findings == 1 and #landed.comments == 1)
      assert(landed.findings[1].summary == "Real observed background failure")
      assert(#comments.list(ws.id) == 1)
      assert(#landed.rejected_findings == 2)
      assert(landed.rejected_findings[1].reason == "unverified_command_output")
      assert(landed.rejected_findings[2].reason == "fabricated_command_output")
    end)
  end
)

test("verify_finding_evidence checks nil side default, invalid side, and integer range", function()
  with_workspace("rev-evidence-side-range", function(ws)
    local review = require("pide.review")
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "SideRangeThread" }))
    local rev_run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = th.id,
      axes = { standards = true, spec = false },
    }))

    local nil_side = review.verify_finding_evidence(ws, rev_run, {
      file = "app.lua",
      side = nil,
      range = { start_line = 1, end_line = 1 },
      evidence = { kind = "file_line", ref = "app.lua:1" },
    })
    assert(nil_side.ok == true and nil_side.location.side == "modified")

    local bad_side = review.verify_finding_evidence(ws, rev_run, {
      file = "app.lua",
      side = "head",
      range = { start_line = 1, end_line = 1 },
      evidence = { kind = "file_line", ref = "app.lua:1" },
    })
    assert(bad_side.ok == false and bad_side.reason == "invalid_side")

    local float_range = review.verify_finding_evidence(ws, rev_run, {
      file = "app.lua",
      side = "modified",
      range = { start_line = 1.5, end_line = 2 },
      evidence = { kind = "file_line", ref = "app.lua:1" },
    })
    assert(float_range.ok == false and float_range.reason == "invalid_range")

    local float_end = review.verify_finding_evidence(ws, rev_run, {
      file = "app.lua",
      side = "modified",
      range = { start_line = 1, end_line = 2.2 },
      evidence = { kind = "file_line", ref = "app.lua:1" },
    })
    assert(float_end.ok == false and float_end.reason == "invalid_range")
  end)
end)

test(
  "pre-landing evidence validates versioned spec_clause and rejects stale or fabricated clauses",
  function()
    with_workspace("rev-evidence-spec", function(ws, repo)
      local review = require("pide.review")
      local thread = require("pide.thread")

      vim.fn.writefile({
        "# Issue #243 Spec",
        "- AC-1: Frozen review must read exact Git objects.",
        "- AC-2: Reject unverified findings before landing.",
      }, repo .. "/spec.md")
      git(repo, "add", "spec.md")
      git(repo, "commit", "-m", "add spec")

      local th = assert(thread.create({ ws_id = ws.id, title = "SpecEvidenceThread" }))
      local rev_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        requirement = { kind = "issue", ref = "#243", path = "spec.md", revision = "v2" },
      }))

      local landed = assert(review.land_findings(rev_run.review_run_id, {
        {
          axis = "spec",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          summary = "Valid versioned spec clause",
          evidence = {
            kind = "spec_clause",
            ref = "#243 AC-2@v2",
            text = "Reject unverified findings before landing.",
          },
        },
        {
          axis = "spec",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          summary = "Stale spec version cited",
          evidence = {
            kind = "spec_clause",
            ref = "#243 AC-2@v1",
            text = "Reject unverified findings before landing.",
          },
        },
        {
          axis = "spec",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          summary = "Nonexistent spec clause",
          evidence = {
            kind = "spec_clause",
            ref = "#243 AC-99",
            text = "Invented acceptance criterion",
          },
        },
        {
          axis = "spec",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          summary = "Wrong requirement ref",
          evidence = {
            kind = "spec_clause",
            ref = "#999 AC-1",
            text = "Frozen review must read exact Git objects.",
          },
        },
      }, { ws_id = ws.id }))

      assert(#landed.findings == 1 and #landed.comments == 1)
      assert(landed.findings[1].summary == "Valid versioned spec clause")
      assert(#landed.rejected_findings == 3)
      assert(landed.rejected_findings[1].reason == "stale_requirement_version")
      assert(landed.rejected_findings[2].reason == "spec_clause_mismatch")
      assert(landed.rejected_findings[3].reason == "spec_clause_mismatch")
    end)
  end
)

test("pre-landing evidence rejects spec_clause when requirement is unversioned", function()
  with_workspace("rev-evidence-spec-unversioned", function(ws)
    local comments = require("pide.comments")
    local review = require("pide.review")
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "SpecUnversionedThread" }))
    local unversioned_run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = th.id,
      requirement = { kind = "issue", ref = "#243" },
      requirement_text = "- AC-1: Frozen review must read exact Git objects.",
    }))
    local unv_landed = assert(review.land_findings(unversioned_run.review_run_id, {
      {
        axis = "spec",
        severity = "must_fix",
        file = "app.lua",
        side = "modified",
        range = { start_line = 1, end_line = 1 },
        summary = "Spec clause without versioned source",
        evidence = { kind = "spec_clause", ref = "#243 AC-1" },
      },
    }, { ws_id = ws.id }))
    assert(#unv_landed.findings == 0 and #unv_landed.rejected_findings == 1)
    assert(unv_landed.rejected_findings[1].reason == "unversioned_requirement")
    assert(#comments.list(ws.id) == 0)
  end)
end)

test(
  "restarting running ReviewRun with lost executor marks failed and allows manual restart",
  function()
    local review_output = table.concat({
      "```pide-review-findings",
      vim.json.encode({
        version = 1,
        findings = {
          {
            axis = "standards",
            severity = "must_fix",
            file = "app.lua",
            side = "modified",
            range = { start_line = 2, end_line = 2 },
            summary = "Guard b before return",
            evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
          },
        },
      }),
      "```",
    }, "\n")

    with_workspace("rev-restart-lost", {
      rules = {
        { contains = "first-slow-pass", delay_ms = 5000, reply = review_output },
        { contains = "Review changes", reply = review_output },
      },
    }, function(ws, repo, ctx)
      local review = require("pide.review")
      local subagents = require("pide.subagents")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local th = assert(thread.create({ ws_id = ws.id, title = "RestartLostThread" }))
      local started = assert(review.start_reviewer_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
        extra_sections = "first-slow-pass",
        workspace = { mode = "current", ws_id = ws.id },
        silent = true,
      }))
      local first_id = started.review_run.review_run_id
      local first_sub_id = started.run.run_id
      assert(started.review_run.status == "running")

      -- Simulate abrupt exit while executor was still running (dead PID in runs.json).
      ctx.restart()
      local runs_path = repo .. "/.pide/runs.json"
      local runs_disk = vim.json.decode(table.concat(vim.fn.readfile(runs_path), "\n"))
      runs_disk.runs[first_sub_id].status = "running"
      runs_disk.runs[first_sub_id].pid = 99999999
      runs_disk.runs[first_sub_id].ended_at = nil
      runs_disk.runs[first_sub_id].reason = nil
      vim.fn.writefile({ vim.json.encode(runs_disk) }, runs_path)

      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      local restored = assert(review.get_review_run(first_id, ws2.id))
      assert(restored.status == "failed")
      assert(restored.interrupted == true)
      assert(restored.failure_reason == "interrupted_after_restart")
      assert(#review.list_review_runs(ws2.id) == 1, "restart must never auto-rerun ReviewRun")
      assert(#subagents.active_runs(ws2.id) == 0, "restart must never spawn new subagent runs")

      local restarted = assert(review.restart_review_run(first_id, {
        ws_id = ws2.id,
        workspace = { mode = "current", ws_id = ws2.id },
        silent = true,
      }))
      assert(restarted.review_run.review_run_id ~= first_id)
      assert(restarted.review_run.parent_review_run_id == first_id)
      wait_for(function()
        local cur = review.get_review_run(restarted.review_run.review_run_id, ws2.id)
        return cur and cur.status == "completed"
      end, 5000)

      local old_after = assert(review.get_review_run(first_id, ws2.id))
      assert(old_after.status == "failed" and old_after.interrupted == true)
      assert(#review.list_review_runs(ws2.id) == 2)
    end)
  end
)

test(
  "restarting a running ReviewRun with partial results preserves findings without auto-rerunning",
  function()
    with_workspace("rev-restart-partial", function(ws, repo, ctx)
      local review = require("pide.review")
      local subagents = require("pide.subagents")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local th = assert(thread.create({ ws_id = ws.id, title = "PartialRestartThread" }))
      local rev_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        run_id = "run-missing-partial",
        axes = { standards = true, spec = false },
        status = "running",
      }))
      local partial_finding = assert(review.add_finding(rev_run.review_run_id, {
        file = "app.lua",
        side = "modified",
        range = { start_line = 2, end_line = 2 },
        axis = "standards",
        severity = "should_fix",
        summary = "Partial finding landed before disconnect",
        evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
      }, ws.id))
      assert(review.update_review_run(rev_run.review_run_id, {
        unverified_observations = {
          { reason = "unverified_observation", detail = "kept across restart" },
        },
      }, ws.id))

      ctx.restart()
      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      local restored = assert(review.get_review_run(rev_run.review_run_id, ws2.id))
      assert(restored.status == "failed")
      assert(restored.interrupted == true)
      assert(restored.failure_reason == "executor_lost_after_restart")
      assert(type(restored.unverified_observations) == "table")
      assert(#restored.unverified_observations == 1)

      local findings = review.list_findings(rev_run.review_run_id, ws2.id)
      assert(#findings == 1 and findings[1].finding_id == partial_finding.finding_id)
      assert(#review.list_review_runs(ws2.id) == 1)
      assert(#subagents.active_runs(ws2.id) == 0)
    end)
  end
)

test(
  "restarting after executor completion finalizes idempotently without duplicate comments",
  function()
    local review_output = table.concat({
      "```pide-review-findings",
      vim.json.encode({
        version = 1,
        findings = {
          {
            axis = "standards",
            severity = "must_fix",
            file = "app.lua",
            side = "modified",
            range = { start_line = 2, end_line = 2 },
            summary = "Idempotent landing check",
            evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
          },
        },
      }),
      "```",
    }, "\n")

    with_workspace("rev-restart-complete", {
      rules = {
        { contains = "Review changes", reply = review_output },
      },
    }, function(ws, repo, ctx)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local th = assert(thread.create({ ws_id = ws.id, title = "CompleteRestartThread" }))
      local started = assert(review.start_reviewer_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
        workspace = { mode = "current", ws_id = ws.id },
        silent = true,
      }))
      local rev_id = started.review_run.review_run_id
      wait_for(function()
        local cur = review.get_review_run(rev_id, ws.id)
        return cur and cur.status == "completed"
      end, 5000)
      assert(#review.list_findings(rev_id, ws.id) == 1)
      assert(#comments.list(ws.id) == 1)

      -- Re-landing on the same revision is idempotent.
      local again = assert(review.land_findings(rev_id, review_output, { ws_id = ws.id }))
      assert(again.already_finalized == true)
      assert(#review.list_findings(rev_id, ws.id) == 1)
      assert(#comments.list(ws.id) == 1)

      -- Simulate crash after executor completed in runs.json and comment landed, while reviews.json
      -- still showed running without finalized_revision or finding link.
      local reviews_path = repo .. "/.pide/reviews.json"
      local disk = vim.json.decode(table.concat(vim.fn.readfile(reviews_path), "\n"))
      disk.review_runs[rev_id].status = "running"
      disk.review_runs[rev_id].finalized_revision = nil
      disk.review_runs[rev_id].verdict = nil
      disk.findings = vim.empty_dict()
      vim.fn.writefile({ vim.json.encode(disk) }, reviews_path)

      ctx.restart()
      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      local restored = assert(review.get_review_run(rev_id, ws2.id))
      assert(restored.status == "completed")
      assert(restored.finalized_revision ~= nil)
      assert(#review.list_findings(rev_id, ws2.id) == 1)
      assert(#comments.list(ws2.id) == 1, "must reuse existing comment without duplicates")

      -- A second restart keeps the exact same single finding and comment.
      ctx.restart()
      local ws3 = assert(workspace.open_default(repo, { silent = true }))
      local restored2 = assert(review.get_review_run(rev_id, ws3.id))
      assert(restored2.status == "completed")
      assert(#review.list_findings(rev_id, ws3.id) == 1)
      assert(#comments.list(ws3.id) == 1)
    end)
  end
)

test(
  "restoring workspace with a live subscribable executor re-binds and settles cleanly",
  function()
    local review_output = table.concat({
      "```pide-review-findings",
      vim.json.encode({
        version = 1,
        findings = {
          {
            axis = "standards",
            severity = "must_fix",
            file = "app.lua",
            side = "modified",
            range = { start_line = 2, end_line = 2 },
            summary = "Live rebind finding",
            evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
          },
        },
      }),
      "```",
    }, "\n")

    with_workspace("rev-live-rebind", {
      rules = {
        { contains = "Review changes", delay_ms = 700, reply = review_output },
      },
    }, function(ws)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local subagents = require("pide.subagents")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "LiveRebindThread" }))
      local started = assert(review.start_reviewer_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
        workspace = { mode = "current", ws_id = ws.id },
        silent = true,
      }))
      local rev_id = started.review_run.review_run_id
      assert(subagents.is_live_run(started.run.run_id) == true)

      review.reset()
      assert(subagents.is_live_run(started.run.run_id) == true)
      assert(review.restore_workspace(ws))

      local mid = assert(review.get_review_run(rev_id, ws.id))
      assert(mid.status == "running")

      wait_for(function()
        local cur = review.get_review_run(rev_id, ws.id)
        return cur and cur.status == "completed"
      end, 5000)
      assert(#review.list_findings(rev_id, ws.id) == 1)
      assert(#comments.list(ws.id) == 1)
    end)
  end
)

test(
  "read-only workspace restore adjusts running ReviewRun display state without writing disk",
  function()
    with_workspace("rev-restart-readonly", function(ws, repo, ctx)
      local review = require("pide.review")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local th = assert(thread.create({ ws_id = ws.id, title = "ReadOnlyRestartThread" }))
      local rev_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        run_id = "run-ro-lost",
        axes = { standards = true, spec = false },
        status = "running",
      }))
      local reviews_path = repo .. "/.pide/reviews.json"
      local before_bytes = table.concat(vim.fn.readfile(reviews_path), "\n")

      ctx.restart()
      local lock_path = repo .. "/.pide/lock"
      vim.fn.writefile({
        vim.json.encode({
          pid = vim.fn.getpid(),
          host = vim.fn.hostname(),
          nonce = "ro-restart-lock",
        }),
      }, lock_path)
      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      assert(workspace.is_read_only(ws2) == true)

      local restored = assert(review.get_review_run(rev_run.review_run_id, ws2.id))
      assert(restored.status == "failed")
      assert(restored.interrupted == true)
      assert(restored.recovered_state == "readonly_adjusted")
      assert(type(restored.failure_reason) == "string" and restored.failure_reason ~= "")

      local after_bytes = table.concat(vim.fn.readfile(reviews_path), "\n")
      assert(after_bytes == before_bytes, "read-only restore must never rewrite reviews.json")

      local rr, rr_err = review.restart_review_run(rev_run.review_run_id, { ws_id = ws2.id })
      assert(rr == nil and rr_err == "workspace is read-only")
    end)
  end
)

test(
  "rework selection rejects resolved, cross-run, stale revision, and invalid findings until reopen",
  function()
    with_workspace("rev-rework-validate", {
      rules = {
        { contains = "Rework requested for ReviewRun", reply = "Rework applied." },
      },
    }, function(ws)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "ValidateReworkThread" }))
      local rev_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
      }))
      local other_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
      }))

      local landed = assert(review.land_findings(rev_run.review_run_id, {
        {
          axis = "standards",
          severity = "must_fix",
          file = "app.lua",
          range = { start_line = 1, end_line = 1 },
          summary = "Finding one",
          evidence = { kind = "file_line", ref = "app.lua:1", text = "local a = 1" },
        },
        {
          axis = "standards",
          severity = "should_fix",
          file = "app.lua",
          range = { start_line = 2, end_line = 2 },
          summary = "Finding two",
          evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
        },
      }, { ws_id = ws.id }))
      local f1, f2 = landed.findings[1], landed.findings[2]
      local c1, c2 = landed.comments[1], landed.comments[2]

      local other_finding = assert(review.add_finding(other_run.review_run_id, {
        file = "app.lua",
        side = "modified",
        range = { start_line = 1, end_line = 1 },
        axis = "standards",
        severity = "nit",
        summary = "Other run finding",
        evidence = { kind = "file_line", ref = "app.lua:1", text = "local a = 1" },
      }, ws.id))

      local bad_ev_finding = assert(review.add_finding(rev_run.review_run_id, {
        file = "app.lua",
        side = "modified",
        range = { start_line = 99, end_line = 99 },
        axis = "standards",
        severity = "must_fix",
        summary = "Out of bounds line",
        evidence = { kind = "file_line", ref = "app.lua:99", text = "missing" },
      }, ws.id))

      assert(comments.set_resolved(c1.id, ws.id))
      local partial_def = assert(review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = th.id,
      }))
      assert(vim.deep_equal(partial_def.finding_ids, { f2.finding_id }))
      wait_for(function()
        return th.status == "idle"
      end, 5000)

      assert(comments.set_resolved(c2.id, ws.id))

      local def_res, def_err = review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = th.id,
      })
      assert(def_res == nil and def_err:find("no open findings", 1, true))

      local exp_res, exp_err = review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { f1.finding_id },
      })
      assert(exp_res == nil and exp_err:find("resolved", 1, true))

      local cross_res, cross_err = review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { other_finding.finding_id },
      })
      assert(cross_res == nil and cross_err:find("does not belong to review run", 1, true))

      local bad_ev_res, bad_ev_err = review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { bad_ev_finding.finding_id },
      })
      assert(bad_ev_res == nil and bad_ev_err:find("evidence invalid", 1, true))

      assert(comments.reopen(c1.id, ws.id))

      local rev_mismatch, rev_err = review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { f1.finding_id },
        revision = "deadbeef",
      })
      assert(rev_mismatch == nil and rev_err:find("revision mismatch", 1, true))

      local empty_res, empty_err = review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = {},
      })
      assert(empty_res == nil and empty_err:find("non-empty list", 1, true))

      local nonlist_res, nonlist_err = review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { [f1.finding_id] = true },
      })
      assert(nonlist_res == nil and nonlist_err:find("non-empty list", 1, true))

      local ok_res, ok_err = review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { f1.finding_id },
      })
      assert(ok_res ~= nil, tostring(ok_err))
      assert(vim.deep_equal(ok_res.finding_ids, { f1.finding_id }))
      wait_for(function()
        return th.status == "idle"
      end, 5000)
    end)
  end
)

test(
  "rework follow-up withdraw rolls back active rework and send rejection records history",
  function()
    helpers.with_workspace({
      prefix = "rev-rework-wd-rej",
      reply_rules = {
        rules = {
          { contains = "active-hold", delay_ms = 2200, reply = "busy-done" },
          { contains = "Rework requested for ReviewRun", reply = "Rework finished." },
        },
        command_faults = {
          follow_up = {
            { action = "ok" },
            { action = "reject", error = "queue full" },
          },
        },
      },
    }, function(ctx)
      local review = require("pide.review")
      local thread = require("pide.thread")

      local ws = ctx.ws
      local th = assert(thread.create({ ws_id = ws.id, title = "ReworkWdRejThread" }))
      local rev_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
      }))
      local landed = assert(review.land_findings(rev_run.review_run_id, {
        {
          axis = "standards",
          severity = "must_fix",
          file = "app.lua",
          range = { start_line = 2, end_line = 2 },
          summary = "Withdraw and reject finding",
          evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
        },
      }, { ws_id = ws.id }))
      local f1 = assert(landed.findings[1])

      assert(thread.send(th.id, "active-hold"))
      wait_for(function()
        return th.status == "running"
      end, 3000)

      local rw1 = assert(review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { f1.finding_id },
      }))
      assert(rw1.review_run.rework_status == "queued")
      assert(rw1.review_run.rework_delivery_id == rw1.delivery_id)
      assert(thread.withdraw_queue_item(th.id, "follow_up", rw1.send_result.item.id))

      local after_withdraw = assert(review.get_review_run(rev_run.review_run_id, ws.id))
      assert(after_withdraw.rework_route == nil and after_withdraw.rework_status == nil)
      assert(after_withdraw.rework_delivery_id == nil)
      local hist1 = review.get_rework_dispatches(ws.id, rev_run.review_run_id)
      assert(#hist1 == 1 and hist1[1].delivery_id == rw1.delivery_id)
      assert(hist1[1].status == "withdrawn")

      local rej_res, rej_err = review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { f1.finding_id },
      })
      assert(rej_res == nil and tostring(rej_err):find("queue full", 1, true))
      local after_rej = assert(review.get_review_run(rev_run.review_run_id, ws.id))
      assert(after_rej.rework_route == nil and after_rej.rework_status == nil)
      local hist2 = review.get_rework_dispatches(ws.id, rev_run.review_run_id)
      assert(#hist2 == 2 and hist2[2].status == "rejected")
    end)
  end
)

test("rework follow-up redispatch isolates stale withdraw and settles consumed", function()
  helpers.with_workspace({
    prefix = "rev-rework-redisp",
    reply_rules = {
      rules = {
        { contains = "active-hold", delay_ms = 1200, reply = "busy-done" },
        { contains = "Rework requested for ReviewRun", reply = "Rework finished." },
      },
    },
  }, function(ctx)
    local review = require("pide.review")
    local thread = require("pide.thread")

    local ws = ctx.ws
    local th = assert(thread.create({ ws_id = ws.id, title = "ReworkRedispThread" }))
    local rev_run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = th.id,
      axes = { standards = true, spec = false },
    }))
    local landed = assert(review.land_findings(rev_run.review_run_id, {
      {
        axis = "standards",
        severity = "must_fix",
        file = "app.lua",
        range = { start_line = 2, end_line = 2 },
        summary = "Redispatch finding",
        evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
      },
    }, { ws_id = ws.id }))
    local f1 = assert(landed.findings[1])

    assert(thread.send(th.id, "active-hold"))
    wait_for(function()
      return th.status == "running"
    end, 3000)

    local rw1 = assert(review.route_rework(ws.id, rev_run.review_run_id, {
      thread_id = th.id,
      finding_ids = { f1.finding_id },
      instructions = "attempt one",
    }))
    local rw2 = assert(review.route_rework(ws.id, rev_run.review_run_id, {
      thread_id = th.id,
      finding_ids = { f1.finding_id },
      instructions = "attempt two",
    }))
    assert(rw2.review_run.rework_delivery_id == rw2.delivery_id)
    assert(rw2.review_run.rework_status == "queued")

    assert(thread.withdraw_queue_item(th.id, "follow_up", rw1.send_result.item.id))
    local after_old_wd = assert(review.get_review_run(rev_run.review_run_id, ws.id))
    assert(after_old_wd.rework_delivery_id == rw2.delivery_id)
    assert(after_old_wd.rework_status == "queued")

    wait_for(function()
      local cur = review.get_review_run(rev_run.review_run_id, ws.id)
      return cur and cur.rework_status == "consumed"
    end, 5000)

    local final_hist = review.get_rework_dispatches(ws.id, rev_run.review_run_id)
    assert(#final_hist == 2)
    assert(final_hist[1].status == "withdrawn")
    assert(final_hist[2].status == "consumed")
  end)
end)

test(
  "rework follow-up replay timeout marks unknown without rollback and settles consumed",
  function()
    helpers.with_workspace({
      prefix = "rev-rework-unknown",
      reply_rules = {
        rules = {
          { contains = "active-hold", delay_ms = 1400, reply = "busy-done" },
          { contains = "Rework requested for ReviewRun", reply = "Rework finished." },
        },
        command_faults = {
          follow_up = {
            { action = "ok" },
            { action = "ok" },
            { action = "drop_response" },
          },
        },
      },
    }, function(ctx)
      local review = require("pide.review")
      local thread = require("pide.thread")

      local ws = ctx.ws
      local th = assert(thread.create({ ws_id = ws.id, title = "ReworkUnknownThread" }))
      local rev_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
      }))
      local landed = assert(review.land_findings(rev_run.review_run_id, {
        {
          axis = "standards",
          severity = "must_fix",
          file = "app.lua",
          range = { start_line = 2, end_line = 2 },
          summary = "Unknown outcome finding",
          evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
        },
      }, { ws_id = ws.id }))
      local f1 = assert(landed.findings[1])

      assert(thread.send(th.id, "active-hold"))
      wait_for(function()
        return th.status == "running"
      end, 3000)

      local other = assert(thread.send(th.id, { text = "other-follow-up" }))
      local rw = assert(review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { f1.finding_id },
      }))
      assert(rw.review_run.rework_status == "queued")

      assert(
        thread.withdraw_queue_item(th.id, "follow_up", other.item.id, { replay_timeout_ms = 80 })
      )

      local after_unk = assert(review.get_review_run(rev_run.review_run_id, ws.id))
      assert(after_unk.rework_route == "follow_up")
      assert(after_unk.rework_delivery_id == rw.delivery_id)
      assert(after_unk.rework_status == "unknown")
      assert(type(after_unk.rework_reason) == "string" and after_unk.rework_reason ~= "")

      wait_for(function()
        local cur = review.get_review_run(rev_run.review_run_id, ws.id)
        return cur and cur.rework_status == "consumed"
      end, 5000)
      local final_hist = review.get_rework_dispatches(ws.id, rev_run.review_run_id)
      assert(#final_hist == 1 and final_hist[1].status == "consumed")
    end)
  end
)

test(
  "restarting review run reconciles superseded and active in-flight follow-up dispatches",
  function()
    helpers.with_workspace({
      prefix = "rev-rework-restart-all",
      reply_rules = {
        rules = {
          { contains = "active-hold", delay_ms = 3000, reply = "busy-done" },
          { contains = "Rework requested for ReviewRun", reply = "Rework finished." },
        },
      },
    }, function(ctx)
      local review = require("pide.review")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local ws = ctx.ws
      local th = assert(thread.create({ ws_id = ws.id, title = "ReworkRestartAllThread" }))

      -- Run A: superseded in-flight follow-up + active in-flight follow-up.
      local run_a = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
      }))
      local landed_a = assert(review.land_findings(run_a.review_run_id, {
        {
          axis = "standards",
          severity = "must_fix",
          file = "app.lua",
          range = { start_line = 2, end_line = 2 },
          summary = "Run A finding",
          evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
        },
      }, { ws_id = ws.id }))
      local fa = assert(landed_a.findings[1])

      -- Run B: superseded in-flight follow-up + active subagent rework.
      local run_b = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
      }))
      local landed_b = assert(review.land_findings(run_b.review_run_id, {
        {
          axis = "standards",
          severity = "should_fix",
          file = "app.lua",
          range = { start_line = 1, end_line = 1 },
          summary = "Run B finding",
          evidence = { kind = "file_line", ref = "app.lua:1", text = "local a = 1" },
        },
      }, { ws_id = ws.id }))
      local fb = assert(landed_b.findings[1])

      assert(thread.send(th.id, "active-hold"))
      wait_for(function()
        return th.status == "running"
      end, 3000)

      local rw_a1 = assert(review.route_rework(ws.id, run_a.review_run_id, {
        thread_id = th.id,
        finding_ids = { fa.finding_id },
        instructions = "superseded follow-up",
      }))
      local rw_a2 = assert(review.route_rework(ws.id, run_a.review_run_id, {
        thread_id = th.id,
        finding_ids = { fa.finding_id },
        instructions = "active follow-up",
      }))
      assert(rw_a1.delivery_id ~= rw_a2.delivery_id)

      assert(review.route_rework(ws.id, run_b.review_run_id, {
        thread_id = th.id,
        finding_ids = { fb.finding_id },
        instructions = "superseded by subagent",
      }))
      assert(review.route_rework(ws.id, run_b.review_run_id, {
        mode = "subagent",
        finding_ids = { fb.finding_id },
        workspace = { mode = "current", ws_id = ws.id },
        silent = true,
      }))

      pide.reset_all()
      pide.setup({ agent = { command = ctx.cmd } })
      local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))

      local restored_a = assert(review.get_review_run(run_a.review_run_id, ws2.id))
      assert(restored_a.rework_status == "unknown")
      assert(restored_a.rework_reason == "interrupted_after_restart")
      local hist_a = review.get_rework_dispatches(ws2.id, run_a.review_run_id)
      assert(#hist_a == 2)
      assert(hist_a[1].status == "unknown" and hist_a[1].reason == "interrupted_after_restart")
      assert(hist_a[2].status == "unknown" and hist_a[2].reason == "interrupted_after_restart")

      local restored_b = assert(review.get_review_run(run_b.review_run_id, ws2.id))
      assert(restored_b.rework_route == "subagent")
      assert(restored_b.rework_status == "dispatched")
      local hist_b = review.get_rework_dispatches(ws2.id, run_b.review_run_id)
      assert(#hist_b == 2)
      assert(hist_b[1].status == "unknown" and hist_b[1].reason == "interrupted_after_restart")
      assert(hist_b[2].route == "subagent" and hist_b[2].status == "dispatched")
    end)
  end
)

test("unknown future reviews.json version fails closed and preserves original file", function()
  with_workspace("rev-future-version", function(_, repo, ctx)
    local review = require("pide.review")
    local workspace = require("pide.workspace")

    local reviews_path = repo .. "/.pide/reviews.json"
    local future_payload = vim.json.encode({
      version = 99,
      review_runs = { ["revrun-future"] = { review_run_id = "revrun-future", status = "running" } },
      findings = vim.empty_dict(),
    })
    vim.fn.writefile({ future_payload }, reviews_path)

    ctx.restart()
    local ws2 = assert(workspace.open_default(repo, { silent = true }))
    local _, rerr = review.restore_workspace(ws2)
    assert(rerr ~= nil and rerr:find("unsupported reviews.json version", 1, true))

    local created, cerr = review.create_review_run({
      ws_id = ws2.id,
      thread_id = "th-1",
      axes = { standards = true, spec = false },
    })
    assert(created == nil and cerr ~= nil)

    local disk_after = table.concat(vim.fn.readfile(reviews_path), "\n")
    assert(disk_after == future_payload, "unknown future reviews.json must remain untouched")
  end)
end)

test("resolve_requirement_fallback enforces axes, malformed explicit, skip, and input", function()
  with_workspace("rev-req-step1", function(ws)
    local review = require("pide.review")
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "Step1Thread" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Plan goal should not override explicit or disabled",
        items = { { id = "p1", title = "Step 1", status = "pending" } },
      })
    ))

    local both_off, both_err = review.resolve_requirement_fallback({
      ws_id = ws.id,
      thread_id = th.id,
      axes = { standards = false, spec = false },
    })
    assert(both_off == nil and both_err:find("at least one review axis", 1, true))

    local spec_off = assert(review.resolve_requirement_fallback({
      ws_id = ws.id,
      thread_id = th.id,
      axes = { standards = true, spec = false },
    }))
    assert(spec_off.source == "disabled" and spec_off.requirement == nil)
    assert(spec_off.degraded == false and spec_off.axes.spec == false)

    local bad_req, bad_err = review.resolve_requirement_fallback({
      ws_id = ws.id,
      thread_id = th.id,
      requirement = { kind = "invalid_kind", ref = "x" },
    })
    assert(bad_req == nil and bad_err:find("invalid kind", 1, true))

    local explicit = assert(review.resolve_requirement_fallback({
      ws_id = ws.id,
      thread_id = th.id,
      requirement = { kind = "issue", ref = "#247", revision = "v1" },
      requirement_text = "Explicit spec body",
    }))
    assert(explicit.source == "explicit" and explicit.requirement.ref == "#247")
    assert(explicit.requirement_text == "Explicit spec body" and explicit.degraded == false)

    local input_only = assert(review.resolve_requirement_fallback({
      ws_id = ws.id,
      thread_id = th.id,
      requirement_text = "Verify custom dispatch requirement",
    }))
    assert(input_only.source == "input" and input_only.requirement.kind == "dispatch")
    assert(input_only.requirement.revision ~= nil and input_only.degraded == false)

    local skipped = assert(review.resolve_requirement_fallback({
      ws_id = ws.id,
      thread_id = th.id,
      requirement = false,
    }))
    assert(skipped.source == "standards_only" and skipped.degraded == true)
    assert(skipped.axes.standards == true and skipped.axes.spec == false)
    assert(skipped.notice ~= nil and skipped.notice:find("Standards only", 1, true))

    local skipped_spec_only, spec_only_err = review.resolve_requirement_fallback({
      ws_id = ws.id,
      thread_id = th.id,
      axes = { standards = false, spec = true },
      requirement = false,
    })
    assert(skipped_spec_only == nil and spec_only_err:find("Spec-axis review requires", 1, true))
  end)
end)

test(
  "resolve_requirement_fallback reads Shared Plan, falls back to plan_doc, truncates UTF-8",
  function()
    with_workspace("rev-req-plan", function(ws)
      local review = require("pide.review")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "PlanFallbackThread" }))
      local long_utf8_goal = string.rep("需求验收标准", 15)
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = long_utf8_goal,
          items = {
            {
              id = "p1",
              title = "Implement feature",
              completion = "unit tests green",
              status = "pending",
            },
          },
          loose = {
            {
              id = "l1",
              title = "Follow-up polish",
              completion = "docs updated",
              status = "pending",
            },
          },
        })
      ))

      local from_plan = assert(review.resolve_requirement_fallback({
        ws_id = ws.id,
        thread_id = th.id,
      }))
      assert(from_plan.source == "plan" and from_plan.requirement.kind == "plan")
      assert(from_plan.requirement.revision == "rev-1")
      assert(from_plan.requirement_text:find("Implement feature", 1, true))
      assert(from_plan.requirement_text:find("unit tests green", 1, true))
      assert(from_plan.requirement_text:find("Follow-up polish", 1, true))
      assert(from_plan.requirement_text:find("docs updated", 1, true))
      assert(vim.fn.strchars(from_plan.summary) <= 72)
      assert(vim.endswith(from_plan.summary, "..."))
      assert(vim.fn.stridx(from_plan.summary, "需求验收标准") == 0)

      local th_doc = assert(thread.create({ ws_id = ws.id, title = "PlanDocOnlyThread" }))
      local abs_doc, rel_doc = thread.plan_doc_path(th_doc.id)
      vim.fn.mkdir(vim.fn.fnamemodify(abs_doc, ":h"), "p")
      vim.fn.writefile({ "# Review Spec", "- Deliver clean diff review" }, abs_doc)

      local from_doc = assert(review.resolve_requirement_fallback({
        ws_id = ws.id,
        thread_id = th_doc.id,
      }))
      assert(from_doc.source == "plan_doc" and from_doc.requirement.kind == "plan")
      assert(from_doc.requirement.path == rel_doc and from_doc.requirement.revision ~= nil)
      assert(from_doc.requirement_text:find("Deliver clean diff review", 1, true))
    end)
  end
)

test(
  "resolve_requirement_fallback follows workspace, thread prompt, handoff, and isolates workspaces",
  function()
    with_workspace("rev-req-step3", function(ws, _, ctx)
      local review = require("pide.review")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local repo2 = helpers.make_git_repo(ctx.run_dir, "other-ws")
      local ws2 = assert(workspace.open_default(repo2, { silent = true }))
      local other_th = assert(thread.create({ ws_id = ws2.id, title = "OtherWsThread" }))
      assert(
        thread.set_plan(
          other_th.id,
          thread.new_plan({ goal = "Foreign workspace secret plan", items = {} })
        )
      )
      assert(workspace.switch(ws.id))

      -- Cross-workspace thread_id must not leak its plan into ws.
      local isolated = assert(review.resolve_requirement_fallback({
        ws_id = ws.id,
        thread_id = other_th.id,
      }))
      assert(isolated.source == "standards_only" and isolated.degraded == true)

      local th_handoff = assert(thread.create({
        ws_id = ws.id,
        title = "HandoffThread",
        handoff_context = "Complete migration of storage layer",
      }))
      local from_handoff = assert(review.resolve_requirement_fallback({
        ws_id = ws.id,
        thread_id = th_handoff.id,
      }))
      assert(from_handoff.source == "thread_handoff")
      assert(from_handoff.requirement_text == "Complete migration of storage layer")

      local th_msg = assert(thread.create({
        ws_id = ws.id,
        title = "PromptThread",
        messages = {
          { role = "user", entry_id = "e-user-1", text = "Add pagination to search endpoint" },
        },
        included_summary = "Fallback summary below user prompt",
      }))
      local from_prompt = assert(review.resolve_requirement_fallback({
        ws_id = ws.id,
        thread_id = th_msg.id,
      }))
      assert(from_prompt.source == "thread_prompt")
      assert(from_prompt.requirement.revision == "e-user-1")
      assert(from_prompt.requirement_text == "Add pagination to search endpoint")

      ws.initial_prompt = "Build workspace feature from initial prompt"
      local from_ws = assert(review.resolve_requirement_fallback({
        ws_id = ws.id,
        thread_id = th_msg.id,
      }))
      assert(from_ws.source == "workspace_prompt")
      assert(from_ws.requirement_text == "Build workspace feature from initial prompt")
    end)
  end
)

test(
  "resolve_requirement_fallback filters envelopes, plan headers, slash cmds, and protocol noise",
  function()
    with_workspace("rev-req-noise", function(ws)
      local review = require("pide.review")
      local thread = require("pide.thread")

      local noise_th = assert(thread.create({
        ws_id = ws.id,
        title = "NoiseFilterThread",
        messages = {
          { role = "user", entry_id = "e-1", text = "/compact" },
          {
            role = "user",
            entry_id = "e-2",
            text = table.concat({
              '<pide-system-updates version="1">',
              'pide-system-keys: ["k1"]',
              "[run_result | subagents:r1 | id=s1]",
              "status=completed",
              "</pide-system-updates>",
            }, "\n"),
          },
          {
            role = "user",
            entry_id = "e-3",
            text = '```pide-plan-patch\n{"expected_revision":1,"ops":[]}\n```',
          },
          {
            role = "user",
            entry_id = "e-4",
            text = "Tool instructions:\nOnly call read and grep.",
          },
          {
            role = "user",
            entry_id = "e-5",
            text = "Rework requested for ReviewRun revrun-1.\n"
              .. "Address the following open review finding(s) without introducing regressions:",
          },
          {
            role = "user",
            entry_id = "e-5b",
            text = "[run_result | subagents:r1 | id=s1]\nstatus=completed",
          },
          {
            role = "user",
            entry_id = "e-5c",
            text = "Plan patch rejected (invalid_patch): malformed op payload",
          },
          {
            role = "user",
            entry_id = "e-6",
            text = table.concat({
              '<pide-system-updates version="1">',
              'pide-system-keys: ["k2"]',
              "[notice | thread:t1 | id=s2]",
              "ok",
              "</pide-system-updates>",
              "",
              "[Plan rev=2]",
              "Goal: temp",
              "Plan patch protocol: to update this plan...",
              "",
              "Implement dark mode toggle in settings",
            }, "\n"),
          },
        },
      }))

      local res = assert(review.resolve_requirement_fallback({
        ws_id = ws.id,
        thread_id = noise_th.id,
      }))
      assert(res.source == "thread_prompt")
      assert(res.requirement.revision == "e-6")
      assert(res.requirement_text == "Implement dark mode toggle in settings")

      local only_noise = assert(thread.create({
        ws_id = ws.id,
        title = "OnlyNoiseThread",
        messages = {
          { role = "user", entry_id = "n-1", text = "/model gpt-5" },
          {
            role = "user",
            entry_id = "n-2",
            text = "Review Run: revrun-1\nFinding: finding-1 [must_fix]\nSummary: Fix bug",
          },
          {
            role = "user",
            entry_id = "n-3",
            text = "[run_result | subagents:r1 | id=s1]\nstatus=completed",
          },
          {
            role = "user",
            entry_id = "n-4",
            text = "Plan patch rejected (invalid_patch): malformed op payload",
          },
        },
      }))
      local degraded = assert(review.resolve_requirement_fallback({
        ws_id = ws.id,
        thread_id = only_noise.id,
      }))
      assert(degraded.source == "standards_only" and degraded.degraded == true)
    end)
  end
)

test(
  "start_reviewer_run degrades to standards_only and emits notice only after launch succeeds",
  function()
    local review_output = table.concat({
      "```pide-review-findings",
      vim.json.encode({ version = 1, findings = {} }),
      "```",
    }, "\n")

    with_workspace("rev-degrade-timing", {
      rules = {
        { contains = "Review changes", reply = review_output },
      },
    }, function(ws)
      local review = require("pide.review")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "DegradeTimingThread" }))
      local notices = {}
      vim.notify = function(msg, level)
        table.insert(notices, { msg = tostring(msg), level = level })
      end

      -- Prefill resolution never emits a degradation notice.
      local prefill = assert(review.resolve_requirement_fallback({
        ws_id = ws.id,
        thread_id = th.id,
      }))
      assert(prefill.source == "standards_only" and prefill.degraded == true)
      assert(#notices == 0, "prefill must not emit degradation notice")

      -- Failed launch (bad scope) must NOT emit a degradation notice.
      local failed, fail_err = review.start_reviewer_run({
        ws_id = ws.id,
        thread_id = th.id,
        scope = { kind = "commit", commit = "nonexistent-ref-xyz" },
      })
      assert(failed == nil and fail_err ~= nil)
      assert(#notices == 0, "failed launch must not emit degradation notice")

      -- Successful launch emits degradation notice and attaches requirement_resolution.
      local started, start_err = review.start_reviewer_run({
        ws_id = ws.id,
        thread_id = th.id,
        workspace = { mode = "current", ws_id = ws.id },
      })
      assert(started ~= nil, tostring(start_err))
      assert(started.requirement_resolution ~= nil)
      assert(started.requirement_resolution.source == "standards_only")
      assert(started.requirement_resolution.degraded == true)
      assert(started.review_run.axes.standards == true and started.review_run.axes.spec == false)
      local saw_notice = false
      for _, n in ipairs(notices) do
        if n.msg:find("Standards only", 1, true) then
          saw_notice = true
          break
        end
      end
      assert(saw_notice, "degradation notice must fire after successful launch")

      wait_for(function()
        local cur = review.get_review_run(started.review_run.review_run_id, ws.id)
        return cur and cur.status == "completed"
      end, 5000)
    end)
  end
)

test(
  "launcher respects scope priority, prompts Create/Cancel on empty ws, and cancel never launches",
  function()
    with_workspace("rev-launcher-entry", function(ws, repo, ctx)
      local review = require("pide.review")
      local subagents = require("pide.subagents")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      -- Create a Thread in ANOTHER workspace to ensure empty-ws prompt never silently steals it.
      local repo2 = helpers.make_git_repo(ctx.run_dir, "foreign-ws")
      local ws2 = assert(workspace.open_default(repo2, { silent = true }))
      assert(thread.create({ ws_id = ws2.id, title = "ForeignThread" }))
      assert(workspace.switch(ws.id))
      assert(#thread.list(ws.id) == 0)

      local prompt = assert(review.open_reviewer_launcher({ ws_id = ws.id, silent = true }))
      assert(prompt.mode == "no_thread_prompt")
      local prompt_text = helpers.buf_text(prompt.buf)
      assert(prompt_text:find("Cancel", 1, true) and prompt_text:find("Create new Thread", 1, true))
      assert(not prompt_text:find("ForeignThread", 1, true))
      -- Confirm default row (Cancel) -> creates nothing, launches nothing.
      prompt.confirm()
      assert(#thread.list(ws.id) == 0 and #subagents.list(ws.id) == 0)

      -- Choose Create -> creates same-workspace Thread and opens launcher.
      local prompt2 = assert(review.open_reviewer_launcher({ ws_id = ws.id, silent = true }))
      prompt2.move(1)
      prompt2.confirm()
      assert(#thread.list(ws.id) == 1)
      local launcher = assert(review.current_launcher())
      assert(launcher.mode == "reviewer_launcher")
      assert(launcher.get_state().resolved_scope.kind == "uncommitted")
      launcher.cancel()
      assert(review.current_launcher() == nil and #subagents.list(ws.id) == 0)

      -- Scope priority: current same-workspace Diff scope beats uncommitted; explicit beats Diff.
      local sha1 = git(repo, "rev-parse", "HEAD")
      vim.fn.writefile(
        { "local a = 1", "local b = 99", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      git(repo, "add", "app.lua")
      git(repo, "commit", "-m", "commit for diff scope")
      local sha2 = git(repo, "rev-parse", "HEAD")

      assert(
        review.open({ ws_id = ws.id, scope = { kind = "commit", commit = sha2 }, silent = true })
      )
      local from_diff = assert(review.open_reviewer_launcher({ ws_id = ws.id, silent = true }))
      assert(from_diff.get_state().resolved_scope.kind == "commit")
      assert(from_diff.get_state().resolved_scope.head_ref == sha2)
      assert(from_diff.get_state().thread_id == nil)
      from_diff.cancel()

      local from_explicit = assert(review.open_reviewer_launcher({
        ws_id = ws.id,
        scope = { kind = "refs", base_ref = sha1, head_ref = sha2 },
        silent = true,
      }))
      assert(from_explicit.get_state().resolved_scope.kind == "refs")
      assert(from_explicit.get_state().thread_id == nil)
      from_explicit.cancel()
      review.close()
      assert(#subagents.list(ws.id) == 0)
    end)
  end
)

test("multi-thread workspace without active thread never falls back to ws_threads[1]", function()
  local review_output = table.concat({
    "```pide-review-findings",
    vim.json.encode({ version = 1, findings = {} }),
    "```",
  }, "\n")

  with_workspace("rev-no-active-multi", {
    rules = {
      { contains = "Review changes", reply = review_output },
    },
  }, function(ws)
    local review = require("pide.review")
    local subagents = require("pide.subagents")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th1 = assert(thread.create({ ws_id = ws.id, title = "FirstThread" }))
    assert(
      thread.set_plan(th1.id, thread.new_plan({ goal = "First thread secret plan", items = {} }))
    )
    local th2 = assert(thread.create({ ws_id = ws.id, title = "SecondThread" }))
    assert(
      thread.set_plan(th2.id, thread.new_plan({ goal = "Second thread explicit plan", items = {} }))
    )
    assert(ui.active_thread_id() == nil)

    -- start_reviewer_run must fail closed without an explicit or active same-ws thread.
    local direct_res, direct_err = review.start_reviewer_run({
      ws_id = ws.id,
      workspace = { mode = "current", ws_id = ws.id },
      silent = true,
    })
    assert(direct_res == nil and direct_err == "thread_id is required")
    assert(#subagents.list(ws.id) == 0 and #review.list_review_runs(ws.id) == 0)

    -- Launcher must NOT silently select ws_threads[1]; it focuses thread_id and blocks submit.
    local launcher1 = assert(review.open_reviewer_launcher({
      ws_id = ws.id,
      workspace = { mode = "current", ws_id = ws.id },
      silent = true,
    }))
    assert(launcher1.get_state().thread_id == nil)
    assert(launcher1.get_state().resolution.source == "standards_only")
    assert(vim.api.nvim_win_get_cursor(launcher1.win)[1] == launcher1.field_rows.thread_id)
    local text1 = helpers.buf_text(launcher1.buf)
    assert(text1:find("(select or create Thread)", 1, true))
    assert(text1:find("Blocked", 1, true))

    local blocked, blk_err = launcher1.submit()
    assert(blocked == nil and blk_err and blk_err:find("host Thread is required", 1, true))
    assert(#subagents.list(ws.id) == 0 and #review.list_review_runs(ws.id) == 0)

    -- Opening a second launcher must close the prior active_editor cleanly.
    local launcher2 = assert(review.open_reviewer_launcher({
      ws_id = ws.id,
      workspace = { mode = "current", ws_id = ws.id },
      silent = true,
    }))
    assert(not launcher1.is_open(), "prior active_editor must close when a new one opens")
    assert(review.current_launcher() == launcher2)

    -- Explicitly selecting th2 unblocks submit and uses th2's plan (never th1).
    launcher2.set_field("thread_id", th2.id)
    assert(launcher2.get_state().thread_id == th2.id)
    assert(launcher2.get_state().resolution.source == "plan")
    assert(launcher2.get_state().resolution.requirement.ref == "plan:" .. th2.id)

    local started, start_err = launcher2.submit()
    assert(started ~= nil, tostring(start_err))
    assert(started.review_run.thread_id == th2.id)
    assert(started.review_run.requirement.ref == "plan:" .. th2.id)

    wait_for(function()
      local cur = review.get_review_run(started.review_run.review_run_id, ws.id)
      return cur and cur.status == "completed"
    end, 5000)
  end)
end)

test(
  "launcher re-verifies target change, submits via :PideSend, notifies coverage & Comment Dock",
  function()
    local review_output = table.concat({
      "```pide-review-findings",
      vim.json.encode({
        version = 1,
        findings = {
          {
            axis = "standards",
            severity = "should_fix",
            file = "app.lua",
            side = "modified",
            range = { start_line = 2, end_line = 2 },
            summary = "Use named constant",
            evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
          },
        },
      }),
      "```",
    }, "\n")

    with_workspace("rev-launcher-reverify", {
      rules = {
        { contains = "Review changes", reply = review_output },
      },
    }, function(ws)
      local review = require("pide.review")
      local subagents = require("pide.subagents")
      local thread = require("pide.thread")

      local th_with_plan = assert(thread.create({ ws_id = ws.id, title = "PlannedThread" }))
      assert(
        thread.set_plan(
          th_with_plan.id,
          thread.new_plan({ goal = "Implement launcher validation", items = {} })
        )
      )
      local th_empty = assert(thread.create({ ws_id = ws.id, title = "EmptyThread" }))

      local notices = {}
      vim.notify = function(msg, level)
        table.insert(notices, { msg = tostring(msg), level = level })
      end

      local launcher = assert(review.open_reviewer_launcher({
        ws_id = ws.id,
        thread_id = th_with_plan.id,
        axes = { standards = false, spec = true },
        workspace = { mode = "current", ws_id = ws.id },
      }))
      assert(launcher.get_state().resolution.source == "plan")

      -- Change target thread to empty thread while Spec-only -> must re-verify and block.
      launcher.set_field("thread_id", th_empty.id)
      assert(launcher.get_state().resolution_err ~= nil)
      local blocked, blk_err = launcher.submit()
      assert(blocked == nil and blk_err ~= nil)
      assert(#subagents.list(ws.id) == 0, "blocked submit must never launch model")

      -- Switch to Standards + Spec -> degrades to Standards only (no notice before submit).
      notices = {}
      launcher.set_field("axes", { standards = true, spec = true })
      assert(launcher.get_state().resolution.source == "standards_only")
      assert(helpers.buf_text(launcher.buf):find("Standards only", 1, true))
      assert(#notices == 0, "prefill update must not emit degradation notice")

      -- Submit through :PideSend priority chain while focused in Reviewer launcher buffer.
      vim.api.nvim_set_current_win(launcher.win)
      vim.cmd("PideSend")
      assert(review.current_launcher() == nil, ":PideSend must submit and close launcher")

      wait_for(function()
        local runs = review.list_review_runs(ws.id)
        return #runs == 1 and runs[1].status == "completed"
      end, 5000)

      local saw_degrade, saw_completion = false, false
      for _, n in ipairs(notices) do
        if n.msg:find("Standards only", 1, true) then
          saw_degrade = true
        end
        if n.msg:find("coverage", 1, true) and n.msg:find("<leader>aR", 1, true) then
          saw_completion = true
        end
      end
      assert(saw_degrade, "degradation notice must emit after launch succeeds")
      assert(saw_completion, "completion notice must report coverage and <leader>aR Comment Dock")
    end)
  end
)

test(
  "open_rework_picker lists only dispatchable open findings and preserves history on failure",
  function()
    with_workspace("rev-rework-picker", {
      rules = {
        { contains = "Rework requested for ReviewRun", reply = "Fixed open finding." },
      },
    }, function(ws)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "ReworkPickerThread" }))
      local rev_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
      }))
      local landed = assert(review.land_findings(rev_run.review_run_id, {
        {
          axis = "standards",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          summary = "Open finding to rework",
          evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
        },
        {
          axis = "standards",
          severity = "nit",
          file = "app.lua",
          side = "modified",
          range = { start_line = 3, end_line = 3 },
          summary = "Resolved finding should be hidden",
          evidence = { kind = "file_line", ref = "app.lua:3", text = "local c = 3" },
        },
      }, { ws_id = ws.id }))
      assert(comments.set_resolved(landed.comments[2].id, ws.id))

      local run_picker = assert(review.open_rework_picker({ ws_id = ws.id, silent = true }))
      local run_text = helpers.buf_text(run_picker.buf)
      assert(run_text:find(rev_run.review_run_id, 1, true))
      assert(run_text:find("1 open finding(s)", 1, true))
      run_picker.confirm()

      local ui = require("pide.ui")
      local finding_picker = assert(ui.floats.active_floats()[1])
      local f_text = helpers.buf_text(finding_picker.buf)
      assert(f_text:find("Open finding to rework", 1, true))
      assert(not f_text:find("Resolved finding should be hidden", 1, true))

      -- Confirm "Route all 1 open finding(s)" -> dispatches via Follow-up.
      finding_picker.confirm()
      wait_for(function()
        local cur = review.get_review_run(rev_run.review_run_id, ws.id)
        return cur
          and cur.rework_route == "follow_up"
          and #review.get_rework_dispatches(ws.id, rev_run.review_run_id) == 1
      end, 5000)

      -- Failure on a subsequent rework call (e.g. invalid mode) preserves prior rework history.
      local bad_rw, bad_err = review.route_rework(ws.id, rev_run.review_run_id, { mode = "steer" })
      assert(bad_rw == nil and bad_err == review.STEER_FORBIDDEN_ERROR)
      assert(#review.get_rework_dispatches(ws.id, rev_run.review_run_id) == 1)
    end)
  end
)

test(
  "open_rereview_picker reuses verified requirement, shows switch diff, preserves history",
  function()
    local review_output = table.concat({
      "```pide-review-findings",
      vim.json.encode({ version = 1, findings = {} }),
      "```",
    }, "\n")

    with_workspace("rev-rereview-picker", {
      rules = {
        { contains = "Incremental Re-Review Context", reply = review_output },
      },
    }, function(ws, repo)
      local review = require("pide.review")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local th = assert(thread.create({ ws_id = ws.id, title = "RereviewPickerThread" }))
      local p1 = assert(
        thread.set_plan(th.id, thread.new_plan({ goal = "Original v1 requirement", items = {} }))
      )
      local prior_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        requirement = { kind = "plan", ref = "plan:" .. th.id, revision = "rev-1" },
        requirement_text = "Goal: Original v1 requirement",
        axes = { standards = true, spec = true },
        status = "completed",
      }))

      -- Update Thread plan to rev-2 after prior_run; re-review must still default to rev-1.
      p1.goal = "Updated v2 requirement"
      assert(thread.set_plan(th.id, p1, { expected_revision = 1 }))

      vim.fn.writefile(
        { "local a = 1", "local b = 42 -- fix", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )

      local run_picker = assert(review.open_rereview_picker({
        ws_id = ws.id,
        workspace = { mode = "current", ws_id = ws.id },
        silent = true,
      }))
      assert(helpers.buf_text(run_picker.buf):find(prior_run.review_run_id, 1, true))
      run_picker.confirm()

      local confirm = assert(ui.floats.active_floats()[1])
      assert(confirm.mode == "rereview_confirm")
      local before_text = helpers.buf_text(confirm.buf)
      assert(before_text:find("[reused]", 1, true) and before_text:find("rev-1", 1, true))

      -- Switching requirement shows diff/change in confirmation float.
      confirm.set_requirement(
        { kind = "plan", ref = "plan:" .. th.id, revision = "rev-2" },
        "Goal: Updated v2 requirement"
      )
      local switched_text = helpers.buf_text(confirm.buf)
      assert(switched_text:find("[switched]", 1, true))
      assert(switched_text:find("Requirement Change", 1, true))
      assert(switched_text:find("rev-1", 1, true) and switched_text:find("rev-2", 1, true))

      -- Restore original v1 requirement and submit re-review.
      confirm.set_requirement(prior_run.requirement, prior_run.requirement_text)
      local started = assert(confirm.submit())
      assert(started.parent_review_run_id == prior_run.review_run_id)
      assert(started.review_run.requirement.revision == "rev-1")
      assert(started.requirement_change.changed == false)

      wait_for(function()
        local cur = review.get_review_run(started.review_run.review_run_id, ws.id)
        return cur and cur.status == "completed"
      end, 5000)

      -- Failed incremental re-review preserves prior run history intact.
      local bad_re, bad_err = review.start_incremental_rereview(ws.id, prior_run.review_run_id, {
        axes = { standards = false, spec = false },
        silent = true,
      })
      assert(bad_re == nil and bad_err ~= nil)
      assert(review.get_review_run(prior_run.review_run_id, ws.id) ~= nil)
      assert(#review.list_review_runs(ws.id) == 2)
    end)
  end
)

test(
  "read-only Diff R opens launcher while editable Modified and Plan buffers keep native R",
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
      -- Editable Modified buffer must NOT bind buffer-local R.
      local mod_map = vim.api.nvim_buf_call(snap.mod_buf, function()
        return vim.fn.maparg("R", "n", false, true)
      end)
      assert(next(mod_map) == nil, "editable Modified buffer must never override native R")

      -- Read-only Base buffer binds R -> opens Reviewer launcher.
      vim.api.nvim_set_current_win(snap.base_win)
      vim.api.nvim_feedkeys("R", "x", false)
      local launcher = assert(review.current_launcher(), "read-only Diff R must open launcher")
      launcher.cancel()
      review.close()

      -- :PideReviewRun accepts optional scope argument and opens launcher without starting model.
      vim.cmd("PideReviewRun commit=HEAD")
      local cmd_launcher = assert(review.current_launcher(), ":PideReviewRun must open launcher")
      assert(cmd_launcher.get_state().resolved_scope.kind == "commit")
      cmd_launcher.cancel()

      -- Plan doc buffer must NOT bind buffer-local R.
      vim.cmd("PidePlanReview " .. th.id)
      local plan_buf = vim.api.nvim_get_current_buf()
      local plan_map = vim.api.nvim_buf_call(plan_buf, function()
        return vim.fn.maparg("R", "n", false, true)
      end)
      assert(next(plan_map) == nil, "editable Plan buffer must never override native R")
    end)
  end
)

test(
  "all 13 <leader>a keys fire once and <leader>ar opens launcher without launching model",
  function()
    with_workspace("rev-leader-13", function(ws, repo)
      local comments = require("pide.comments")
      local keys = require("pide.keys")
      local review = require("pide.review")
      local subagents = require("pide.subagents")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local expected = { "a", "c", "s", "S", "d", "r", "R", "L", "q", "t", "m", "M", "p" }
      assert(#keys.LEADER_ITEMS == #expected, "expected exactly 13 <leader>a entries")
      for idx, suffix in ipairs(expected) do
        assert(keys.LEADER_ITEMS[idx].key == suffix, "mismatch at index " .. tostring(idx))
      end

      -- Verify every full <leader>a<suffix> sequence dispatches exactly once.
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
        assert(counts[suffix] == 1, "suffix " .. suffix .. " must fire exactly once")
      end

      -- Reset custom overrides and verify live behavior of d, r, R, L.
      keys.reset()
      keys.setup()
      assert(thread.create({ ws_id = ws.id, title = "LeaderLiveThread" }))
      vim.fn.writefile(
        { "local a = 1", "local b = 88", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )

      -- <leader>ar opens confirmation launcher only (never launches model directly).
      keys.arm_leader_seq()
      vim.api.nvim_feedkeys("r", "x", false)
      local launcher = assert(review.current_launcher(), "<leader>ar must open Reviewer launcher")
      assert(#subagents.list(ws.id) == 0, "<leader>ar must never launch model directly")
      launcher.cancel()
      assert(#subagents.list(ws.id) == 0)

      -- <leader>aR toggles Comment Dock; <leader>aL toggles Left Thread Nav; <leader>ad opens Diff.
      keys.arm_leader_seq()
      vim.api.nvim_feedkeys("R", "x", false)
      assert(comments.current_dock() ~= nil, "<leader>aR must open Comment Dock")
      comments.close_dock()

      keys.arm_leader_seq()
      vim.api.nvim_feedkeys("L", "x", false)
      assert(ui.current_nav() ~= nil, "<leader>aL must open Left Thread Nav")
      ui.close_nav()

      keys.arm_leader_seq()
      vim.api.nvim_feedkeys("d", "x", false)
      assert(review.current() ~= nil, "<leader>ad must open :PideReview Diff")
      review.close()
    end)
  end
)

local ok_all = true
for _, t in ipairs(tests) do
  local ok, err = pcall(t.fn)
  if not ok then
    ok_all = false
    io.stderr:write(string.format("FAIL: %s\n%s\n", t.name, tostring(err)))
  else
    print("PASS: " .. t.name)
  end
end

if not ok_all then
  vim.cmd("cquit 1")
end

print(string.format("review ref-to-ref tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
