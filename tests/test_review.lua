local pide = require("pide")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local git = helpers.git

local function with_workspace(prefix, fn)
  local orig_cwd = vim.fn.getcwd()
  helpers.with_workspace({ prefix = prefix }, function(ctx)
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
