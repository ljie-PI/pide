local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")
local comments = require("pide.comments")
local subagents = require("pide.subagents")
local thread = require("pide.thread")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local assert_eq = helpers.assert_eq
local assert_contains = helpers.assert_contains
local wait_for = helpers.wait_for

local SHA_A = "1111111111111111111111111111111111111111"
local SHA_B = "2222222222222222222222222222222222222222"

local suite = helpers.new_suite("comment fanout")
local test = suite.test

local function make_ws_a(overrides)
  local base = {
    id = "ws-source",
    name = "main",
    project_id = "/repo/.git",
    root = "/repo",
    branch = "main",
    base_ref = SHA_A,
  }
  return vim.tbl_deep_extend("force", base, overrides or {})
end

local function make_ws_b(overrides)
  local base = {
    id = "ws-exec",
    name = "fix-c1",
    project_id = "/repo/.git",
    root = "/wt/repo-fix-c1",
    branch = "pide/fix-c1",
    base_ref = SHA_B,
  }
  return vim.tbl_deep_extend("force", base, overrides or {})
end

local function make_comment(overrides)
  local lines = {
    "local a = 1",
    "local b = 2",
    "local c = 3",
    "return a + b + c",
  }
  local quote = "local b = 2"
  local hash = vim.fn.sha256(quote)
  local range = { start_line = 2, end_line = 2 }
  local base = {
    id = "C-1",
    workspace_id = "ws-source",
    file = "src/app.lua",
    source_type = "file",
    side = "modified",
    base_ref = SHA_A,
    range = { start_line = range.start_line, end_line = range.end_line },
    orig_range = { start_line = range.start_line, end_line = range.end_line },
    quote = quote,
    hash = hash,
    snapshot = {
      quote = quote,
      hash = hash,
      range = { start_line = range.start_line, end_line = range.end_line },
    },
    basis = table.concat(lines, "\n") .. "\n",
    anchor = "anchored",
    persisted = "draft",
    confirmation = nil,
    messages = { { role = "user", text = "Rename b to count", ts = 1 } },
  }
  return vim.tbl_deep_extend("force", base, overrides or {})
end

local function track_spawned_clients(ctx)
  local transport = require("pide.transport_pi")
  local orig_spawn = transport.spawn
  local spawned = {}
  ctx.on_cleanup("restore transport_pi.spawn", function()
    transport.spawn = orig_spawn
  end)
  transport.spawn = function(opts)
    local client, err = orig_spawn(opts)
    if client then
      table.insert(spawned, client)
    end
    return client, err
  end
  return spawned
end

local function make_shifted_worktree(ws, wt_base)
  local ws_exec = assert(workspace.create_managed({
    source_root = ws.root,
    name = "wt-shifted",
    branch = "feat/wt-shifted",
    worktree_base = wt_base,
    silent = true,
  }))
  vim.fn.writefile({
    "-- header 1",
    "-- header 2",
    "local a = 1",
    "local b = 2",
    "local c = 3",
    "return a + b + c",
  }, ws_exec.root .. "/app.lua")
  helpers.git(ws_exec.root, "add", "app.lua")
  helpers.git(ws_exec.root, "commit", "-m", "shift lines")
  return ws_exec
end

test("resolve_workspaces maps same-workspace relation", function()
  local fanout = assert(comments.fanout, 'require("pide.comments").fanout facade must be exposed')

  local same, err = fanout.resolve_workspaces(make_ws_a(), nil)
  assert(same ~= nil, tostring(err))
  assert_eq(same.cross_workspace, false)
  assert_eq(same.source_workspace_id, "ws-source")
  assert_eq(same.execution_workspace_id, "ws-source")
  assert_eq(same.reply_target_workspace_id, "ws-source")

  local no_proj = make_ws_a()
  no_proj.project_id = nil
  local same_no_proj, no_proj_err = fanout.resolve_workspaces(no_proj, nil)
  assert(same_no_proj ~= nil, tostring(no_proj_err))
  assert_eq(same_no_proj.cross_workspace, false)
end)

test("resolve_workspaces maps cross-workspace relation within same project", function()
  local fanout = comments.fanout

  local cross, err = fanout.resolve_workspaces(make_ws_a(), make_ws_b())
  assert(cross ~= nil, tostring(err))
  assert_eq(cross.cross_workspace, true)
  assert_eq(cross.source_workspace_id, "ws-source")
  assert_eq(cross.execution_workspace_id, "ws-exec")
  assert_eq(cross.reply_target_workspace_id, "ws-source")
  assert_eq(cross.execution_branch, "pide/fix-c1")
end)

test("resolve_workspaces rejects cross-project workspaces", function()
  local fanout = comments.fanout

  local ws_other = {
    id = "ws-other",
    name = "other",
    project_id = "/other/.git",
    root = "/other",
  }
  local bad, err = fanout.resolve_workspaces(make_ws_a(), ws_other)
  assert_eq(bad, nil)
  assert_eq(err, "cross_project_workspace")
end)

test("resolve_workspaces rejects missing project_id across workspaces", function()
  local fanout = comments.fanout

  local ws_a_no_proj = make_ws_a()
  ws_a_no_proj.project_id = nil
  local ws_b_no_proj = make_ws_b()
  ws_b_no_proj.project_id = nil

  local r1, e1 = fanout.resolve_workspaces(ws_a_no_proj, make_ws_b())
  assert_eq(r1, nil)
  assert_eq(e1, "cross_project_workspace")

  local r2, e2 = fanout.resolve_workspaces(make_ws_a(), ws_b_no_proj)
  assert_eq(r2, nil)
  assert_eq(e2, "cross_project_workspace")

  local r3, e3 = fanout.resolve_workspaces(ws_a_no_proj, ws_b_no_proj)
  assert_eq(r3, nil)
  assert_eq(e3, "cross_project_workspace")
end)

test("normalize_relative_path canonicalizes POSIX and Windows paths", function()
  local fanout = comments.fanout

  assert_eq(fanout.normalize_relative_path("./src/app.lua", "/repo"), "src/app.lua")
  assert_eq(fanout.normalize_relative_path([[src\nested\..\app.lua]], "/repo"), "src/app.lua")
  assert_eq(fanout.normalize_relative_path("src//sub/./init.lua", "/repo"), "src/sub/init.lua")
  assert_eq(fanout.normalize_relative_path("/repo/src/app.lua", "/repo"), "src/app.lua")
  assert_eq(fanout.normalize_relative_path("/repo/src/../lib/x.lua", "/repo"), "lib/x.lua")
  assert_eq(fanout.normalize_relative_path([[C:\Repo\src\..\app.lua]], [[c:\repo]]), "app.lua")
  assert_eq(fanout.normalize_relative_path(".pide/plans/p1.md", "/repo"), ".pide/plans/p1.md")
end)

test("normalize_relative_path rejects path escapes and invalid paths", function()
  local fanout = comments.fanout

  local escapes = {
    "../secret.lua",
    "src/../../secret.lua",
    "/etc/passwd",
    "/repo/../other/a.lua",
    "/repo-other/a.lua",
    [[C:\Other\a.lua]],
  }
  for _, p in ipairs(escapes) do
    local rel, err = fanout.normalize_relative_path(p, "/repo")
    assert_eq(rel, nil, p)
    assert_eq(err, "path_escape", p)
  end

  local win_esc, win_err = fanout.normalize_relative_path([[C:\..\outside.lua]], [[C:\Repo]])
  assert_eq(win_esc, nil)
  assert_eq(win_err, "path_escape")

  local invalids = { "", "   ", ".", "./", "/repo", "src/dir/", "a\0b.lua", "C:rel.lua" }
  for _, p in ipairs(invalids) do
    local rel, err = fanout.normalize_relative_path(p, "/repo")
    assert_eq(rel, nil, p)
    assert_eq(err, "invalid_path", p)
  end
end)

test("normalize_relative_path canonicalizes and validates UNC paths", function()
  local fanout = comments.fanout

  assert_eq(
    fanout.normalize_relative_path("//host/share/repo/src/app.lua", "//host/share/repo"),
    "src/app.lua"
  )
  assert_eq(
    fanout.normalize_relative_path([[\\HOST\Share\Repo\src\..\app.lua]], [[\\host\share\repo]]),
    "app.lua"
  )

  local esc_share, err_share =
    fanout.normalize_relative_path("//host/other/src/app.lua", "//host/share/repo")
  assert_eq(esc_share, nil)
  assert_eq(err_share, "path_escape")

  local esc_dotdot, err_dotdot =
    fanout.normalize_relative_path("//host/share/../other/app.lua", "//host/share")
  assert_eq(esc_dotdot, nil)
  assert_eq(err_dotdot, "path_escape")
end)

test("map_comment performs direct mapping within same workspace", function()
  local fanout = comments.fanout
  local ws_a = make_ws_a()

  local mapped, err = fanout.map_comment(make_comment({ base_ref = SHA_A }), ws_a, ws_a)
  assert(mapped ~= nil, tostring(err))
  assert_eq(mapped.workspaces.cross_workspace, false)
  assert_eq(mapped.relative_path, "src/app.lua")
  assert_eq(mapped.source_abs_path, "/repo/src/app.lua")
  assert_eq(mapped.execution_abs_path, "/repo/src/app.lua")
  assert_eq(mapped.anchor_strategy, "direct")
  assert_eq(mapped.anchor, "anchored")
  assert_eq(mapped.base_ref, SHA_A)
  assert_eq(mapped.base_ref_diverged, false)
end)

test("map_comment relocates modified comment across workspaces using execution lines", function()
  local fanout = comments.fanout
  local shifted_lines = {
    "-- added header 1",
    "-- added header 2",
    "local a = 1",
    "local b = 2",
    "local c = 3",
    "return a + b + c",
  }

  local mapped, err = fanout.map_comment(
    make_comment({ base_ref = SHA_A }),
    make_ws_a(),
    make_ws_b(),
    { execution_lines = shifted_lines }
  )
  assert(mapped ~= nil, tostring(err))
  assert_eq(mapped.workspaces.cross_workspace, true)
  assert_eq(mapped.reply_target.workspace_id, "ws-source")
  assert_eq(mapped.execution_abs_path, "/wt/repo-fix-c1/src/app.lua")
  assert_eq(mapped.base_ref, SHA_A)
  assert_eq(mapped.base_ref_source, "comment")
  assert_eq(mapped.execution_base_ref, SHA_B)
  assert_eq(mapped.base_ref_diverged, true)
  assert_eq(mapped.anchor_strategy, "relocated")
  assert_eq(mapped.anchor, "moved")
  assert_eq(mapped.range, { start_line = 4, end_line = 4 })
  assert_eq(mapped.source_range, { start_line = 2, end_line = 2 })
end)

test("map_comment marks cross-workspace modified comment provisional without lines", function()
  local fanout = comments.fanout

  local mapped = assert(fanout.map_comment(make_comment(), make_ws_a(), make_ws_b()))
  assert_eq(mapped.anchor_strategy, "provisional")
  assert_eq(mapped.needs_relocation, true)
  assert_eq(mapped.range.start_line, 2)
end)

test(
  "map_comment keeps already-outdated comment provisional without requiring relocation",
  function()
    local fanout = comments.fanout

    local mapped =
      assert(fanout.map_comment(make_comment({ anchor = "outdated" }), make_ws_a(), make_ws_b()))
    assert_eq(mapped.anchor_strategy, "provisional")
    assert_eq(mapped.anchor, "outdated")
    assert_eq(mapped.needs_relocation, false)
  end
)

test("map_comment marks cross-workspace modified comment outdated when file missing", function()
  local fanout = comments.fanout

  local mapped = assert(
    fanout.map_comment(make_comment(), make_ws_a(), make_ws_b(), { execution_file_missing = true })
  )
  assert_eq(mapped.anchor_strategy, "missing_in_execution")
  assert_eq(mapped.anchor, "outdated")
  assert_eq(mapped.snapshot.quote, "local b = 2")
end)

test("map_comment falls back modified comment base_ref from HEAD to execution workspace", function()
  local fanout = comments.fanout

  local mapped =
    assert(fanout.map_comment(make_comment({ base_ref = "HEAD" }), make_ws_a(), make_ws_b()))
  assert_eq(mapped.base_ref, SHA_B)
  assert_eq(mapped.base_ref_source, "execution_workspace")
  assert_eq(mapped.base_ref_diverged, false)
end)

test("map_comment falls back modified comment base_ref to source workspace and nil", function()
  local fanout = comments.fanout
  local c_head = make_comment({ base_ref = "HEAD" })

  local ws_b_unpinned = make_ws_b()
  ws_b_unpinned.base_ref = "HEAD"
  local from_source = assert(fanout.map_comment(c_head, make_ws_a(), ws_b_unpinned))
  assert_eq(from_source.base_ref, SHA_A)
  assert_eq(from_source.base_ref_source, "source_workspace")
  assert_eq(from_source.execution_base_ref, nil)
  assert_eq(from_source.base_ref_diverged, false)

  local ws_a_unpinned = make_ws_a()
  ws_a_unpinned.base_ref = nil
  local unpinned = assert(fanout.map_comment(c_head, ws_a_unpinned, ws_b_unpinned))
  assert_eq(unpinned.base_ref, nil)
  assert_eq(unpinned.base_ref_source, "none")
  assert_eq(unpinned.execution_base_ref, nil)
  assert_eq(unpinned.base_ref_diverged, false)
end)

test("map_comment preserves pinned base_ref for base-side comments", function()
  local fanout = comments.fanout
  local c_base = make_comment({ source_type = "diff", side = "base", base_ref = SHA_A })

  local mapped = assert(fanout.map_comment(c_base, make_ws_a(), make_ws_b()))
  assert_eq(mapped.base_ref, SHA_A)
  assert_eq(mapped.base_ref_source, "comment")
  assert_eq(mapped.anchor_strategy, "pinned_base_ref")
  assert_eq(mapped.anchor, "anchored")
  assert_eq(mapped.needs_relocation, false)

  local unreadable =
    assert(fanout.map_comment(c_base, make_ws_a(), make_ws_b(), { base_unreadable = true }))
  assert_eq(unreadable.anchor_strategy, "base_unreadable")
  assert_eq(unreadable.anchor, "outdated")
end)

test("map_comment rejects base-side comment with symbolic HEAD base_ref", function()
  local fanout = comments.fanout
  local c_base_head = make_comment({ source_type = "diff", side = "base", base_ref = "HEAD" })

  local bad, err = fanout.map_comment(c_base_head, make_ws_a(), make_ws_b())
  assert_eq(bad, nil)
  assert_eq(err, "unpinned_base_ref")
end)

test("map_comment rejects comment whose workspace_id mismatches source workspace", function()
  local fanout = comments.fanout

  local bad, err =
    fanout.map_comment(make_comment({ workspace_id = "ws-other" }), make_ws_a(), make_ws_b())
  assert_eq(bad, nil)
  assert_eq(err, "comment_workspace_mismatch")
end)

test("evaluate_isolation_policy allows worktree isolation for clean tracked files", function()
  local fanout = comments.fanout

  local decision = assert(fanout.evaluate_isolation_policy({
    {
      comment_id = "C-1",
      file = "src/app.lua",
      dirty_buffer = false,
      untracked = false,
      uncommitted = false,
    },
  }))
  assert_eq(decision.decision, "use_worktree")
  assert_eq(decision.effective_mode, "worktree")
  assert_eq(decision.isolation_allowed, true)
  assert_eq(decision.downgraded, false)
  assert_eq(decision.shared_file_warning, false)
  assert_eq(#decision.blockers, 0)
end)

test("evaluate_isolation_policy honors explicit current workspace mode", function()
  local fanout = comments.fanout

  local decision = assert(fanout.evaluate_isolation_policy({
    { comment_id = "C-1", file = "src/app.lua" },
  }, { requested_mode = "current" }))
  assert_eq(decision.decision, "use_current")
  assert_eq(decision.effective_mode, "current")
  assert_eq(decision.downgraded, false)
  assert_eq(decision.reason_code, "explicit_current_workspace")
  assert_eq(decision.shared_file_warning, true)
end)

test("evaluate_isolation_policy disables isolation for uncommitted tracked changes", function()
  local fanout = comments.fanout

  local decision = assert(fanout.evaluate_isolation_policy({
    { comment_id = "C-2", file = "src/app.lua", uncommitted = true },
  }))
  assert_eq(decision.decision, "disable_isolation")
  assert_eq(decision.effective_mode, "current")
  assert_eq(decision.isolation_allowed, false)
  assert_eq(decision.downgraded, true)
  assert_eq(decision.reason_code, "uncommitted_changes")
  assert_eq(type(decision.reason), "string")
  assert(decision.reason ~= "")
  assert_eq(decision.shared_file_warning, true)
  assert_eq(#decision.blockers, 1)
  assert_eq(decision.blockers[1].code, "uncommitted_changes")
end)

test("evaluate_isolation_policy disables isolation for untracked files", function()
  local fanout = comments.fanout

  local decision = assert(fanout.evaluate_isolation_policy({
    { comment_id = "C-3", file = "src/new.lua", untracked = true },
  }))
  assert_eq(decision.decision, "disable_isolation")
  assert_eq(decision.reason_code, "untracked_file")
  assert_eq(#decision.blockers, 1)
  assert_eq(decision.blockers[1].comment_id, "C-3")
end)

test("evaluate_isolation_policy disables isolation for unsaved dirty buffers", function()
  local fanout = comments.fanout

  local decision = assert(fanout.evaluate_isolation_policy({
    { comment_id = "C-4", file = "src/app.lua", dirty_buffer = true, uncommitted = true },
  }))
  assert_eq(decision.decision, "disable_isolation")
  assert_eq(decision.reason_code, "unsaved_dirty_buffer")
  assert_eq(#decision.blockers, 1)
  assert_eq(decision.blockers[1].code, "unsaved_dirty_buffer")
end)

test("evaluate_isolation_policy prioritizes blockers across a batch", function()
  local fanout = comments.fanout

  local batch = assert(fanout.evaluate_isolation_policy({
    { comment_id = "C-1", file = "a.lua", uncommitted = true },
    { comment_id = "C-2", file = "b.lua", untracked = true },
    { comment_id = "C-3", file = "c.lua", dirty_buffer = true },
    { comment_id = "C-4", file = "d.lua" },
  }))
  assert_eq(batch.decision, "disable_isolation")
  assert_eq(batch.reason_code, "unsaved_dirty_buffer")
  assert_eq(#batch.blockers, 3)
  assert_eq(batch.blockers[1].comment_id, "C-1")
  assert_eq(batch.blockers[1].code, "uncommitted_changes")
  assert_eq(batch.blockers[2].comment_id, "C-2")
  assert_eq(batch.blockers[2].code, "untracked_file")
  assert_eq(batch.blockers[3].comment_id, "C-3")
  assert_eq(batch.blockers[3].code, "unsaved_dirty_buffer")
end)

test("evaluate_isolation_policy rejects invalid requested_mode", function()
  local fanout = comments.fanout

  local bad, err = fanout.evaluate_isolation_policy({}, { requested_mode = "bogus" })
  assert_eq(bad, nil)
  assert_eq(err, "invalid_workspace_mode")
end)

test("build_review_closure keeps source_file jump with no notice for same workspace", function()
  local fanout = comments.fanout
  local ws_a = make_ws_a()

  local mapping = assert(fanout.map_comment(make_comment(), ws_a, ws_a))
  local closure = assert(fanout.build_review_closure(mapping, {
    child_thread_id = "th-child-1",
    run_id = "run-1",
  }))
  assert_eq(closure.cross_workspace, false)
  assert_eq(closure.code_state_diverged, false)
  assert_eq(closure.notice, nil)
  assert_eq(closure.primary_jump, "source_file")
  assert_eq(closure.jump_targets.execution_file, nil)
  assert_eq(closure.jump_targets.source_file.workspace_id, "ws-source")
  assert_eq(closure.jump_targets.source_file.line, 2)
  assert_eq(closure.jump_targets.child_thread.key, "t")
  assert_eq(closure.jump_targets.child_thread.thread_id, "th-child-1")
end)

test("build_review_closure produces cross-workspace notice and primary execution jump", function()
  local fanout = comments.fanout
  local mapping = assert(fanout.map_comment(make_comment(), make_ws_a(), make_ws_b()))

  local closure = assert(fanout.build_review_closure(mapping, {
    child_thread_id = "th-child-2",
    run_id = "run-2",
    reply_turn_ref = "th-child-2:e9",
  }))
  assert_eq(closure.cross_workspace, true)
  assert_eq(closure.code_state_diverged, true)
  assert_eq(closure.reply_target_workspace_id, "ws-source")
  assert_eq(closure.execution_workspace_id, "ws-exec")
  assert_eq(closure.primary_jump, "execution_file")
  assert_eq(closure.notice.code, "cross_workspace_edits")
  assert_eq(closure.notice.level, "warn")
  assert_contains(closure.notice.summary, "fix-c1")
  assert_contains(closure.notice.hint, "press `t` to inspect child thread")
end)

test("build_review_closure populates execution, child_thread, and source jump targets", function()
  local fanout = comments.fanout
  local mapping = assert(fanout.map_comment(make_comment(), make_ws_a(), make_ws_b()))

  local closure = assert(fanout.build_review_closure(mapping, {
    child_thread_id = "th-child-2",
    run_id = "run-2",
    execution_line = 7,
    execution_end_line = 9,
  }))
  local exec_target = assert(closure.jump_targets.execution_file)
  assert_eq(exec_target.workspace_id, "ws-exec")
  assert_eq(exec_target.branch, "pide/fix-c1")
  assert_eq(exec_target.file, "src/app.lua")
  assert_eq(exec_target.abs_path, "/wt/repo-fix-c1/src/app.lua")
  assert_eq(exec_target.line, 7)
  assert_eq(exec_target.end_line, 9)

  local th_target = assert(closure.jump_targets.child_thread)
  assert_eq(th_target.key, "t")
  assert_eq(th_target.thread_id, "th-child-2")
  assert_eq(th_target.workspace_id, "ws-exec")
  assert_eq(th_target.run_id, "run-2")

  assert_eq(closure.jump_targets.source_file.workspace_id, "ws-source")
  assert_eq(closure.jump_targets.source_file.line, 2)
end)

test(
  "build_review_closure falls back to source_file when execution worktree unavailable",
  function()
    local fanout = comments.fanout

    local mapping = assert(fanout.map_comment(make_comment(), make_ws_a(), make_ws_b()))
    local closure = assert(fanout.build_review_closure(mapping, {
      child_thread_id = "th-child-3",
      run_id = "run-3",
      execution_available = false,
    }))
    assert_eq(closure.cross_workspace, true)
    assert_eq(closure.code_state_diverged, true)
    assert_eq(closure.primary_jump, "source_file")
    assert_eq(closure.jump_targets.execution_file, nil)
    assert_eq(closure.jump_targets.source_file.workspace_id, "ws-source")
    assert_eq(closure.jump_targets.child_thread.thread_id, "th-child-3")
    assert_eq(closure.notice.code, "execution_workspace_unavailable")
    assert_eq(closure.notice.level, "warn")
    assert_contains(closure.notice.hint, "press `t` to inspect child thread")
  end
)

test("build_review_closure omits child thread hint when child_thread_id is nil", function()
  local fanout = comments.fanout
  local mapping = assert(fanout.map_comment(make_comment(), make_ws_a(), make_ws_b()))

  local avail = assert(fanout.build_review_closure(mapping, { run_id = "run-4" }))
  assert_eq(avail.primary_jump, "execution_file")
  assert_eq(avail.jump_targets.child_thread, nil)
  assert_eq(avail.notice.code, "cross_workspace_edits")
  assert_eq(avail.notice.hint:find("press `t`", 1, true), nil)

  local unavail =
    assert(fanout.build_review_closure(mapping, { run_id = "run-4", execution_available = false }))
  assert_eq(unavail.primary_jump, "source_file")
  assert_eq(unavail.jump_targets.execution_file, nil)
  assert_eq(unavail.jump_targets.child_thread, nil)
  assert_eq(unavail.notice.code, "execution_workspace_unavailable")
  assert_eq(unavail.notice.hint:find("press `t`", 1, true), nil)
end)

-- Integration tests

test("dispatch_subagent combined mode opens unified form and writes back all replies", function()
  helpers.with_workspace({
    prefix = "fanout-combined",
    reply_rules = {
      rules = {
        {
          contains = "[C-1]",
          reply = "[C-1] Combined fix for app.lua.\n[C-2] Combined fix for helper.lua.",
        },
      },
    },
  }, function(ctx)
    local ws = ctx.ws
    local wt_base = ctx.run_dir .. "/worktrees"
    vim.fn.mkdir(wt_base, "p")

    local parent = assert(thread.create({ ws_id = ws.id, title = "CombinedParent" }))
    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Rename b in app.lua",
    }))
    local c2 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "helper.lua",
      start_line = 3,
      end_line = 3,
      text = "Guard nil x in helper.lua",
    }))

    local form = assert(comments.dispatch_subagent(ws.id, { c1.id, c2.id }, {
      mode = "combined",
      interactive = true,
      parent_thread_id = parent.id,
      worktree_base = wt_base,
      silent = true,
    }))
    assert(form.is_open(), "combined dispatch must open unified subagent_create float")
    assert_eq(form.get_state().dispatch_mode, "combined")

    local res = assert(form.submit())
    assert_eq(form.is_open(), false)
    assert_eq(res.mode, "combined")
    assert_eq(res.thread.parent_id, parent.id)
    assert(res.run.execution_workspace_id ~= ws.id)

    wait_for(function()
      return c1.confirmation == "pending" and c2.confirmation == "pending"
    end, 8000, "waiting for combined subagent write-back")

    assert_eq(c1.messages[2].text, "Combined fix for app.lua.")
    assert_eq(c1.messages[2].run_id, res.run.run_id)
    assert_eq(c1.messages[2].child_thread_id, res.thread.id)
    assert_eq(c2.messages[2].text, "Combined fix for helper.lua.")
    assert_eq(c1.review_closure.cross_workspace, true)
    assert_eq(c2.review_closure.execution_workspace_id, res.run.execution_workspace_id)
  end)
end)

test("dispatch_subagent combined mode persists and restores review_closure across reset", function()
  helpers.with_workspace({
    prefix = "fanout-combined-persist",
    reply_rules = {
      rules = {
        { contains = "[C-1]", reply = "[C-1] Combined fix for app.lua." },
      },
    },
  }, function(ctx)
    local ws = ctx.ws
    local wt_base = ctx.run_dir .. "/worktrees"
    vim.fn.mkdir(wt_base, "p")

    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Rename b in app.lua",
    }))
    local res = assert(comments.dispatch_subagent(ws.id, { c1.id }, {
      mode = "combined",
      worktree_base = wt_base,
      silent = true,
    }))
    wait_for(function()
      return c1.confirmation == "pending"
    end, 8000, "waiting for combined subagent reply")

    local saved = assert(ws.store:read_json("comments.json", {}))
    assert_eq(saved.comments[1].review_closure.run_id, res.run.run_id)

    comments.reset()
    local restored, rest_err = comments.restore_workspace(ws)
    assert_eq(rest_err, nil)
    assert_eq(#restored, 1)

    local rc1 = assert(comments.get(c1.id, ws.id))
    assert_eq(rc1.review_closure.cross_workspace, true)
    assert_eq(rc1.review_closure.execution_workspace_id, res.run.execution_workspace_id)
    assert_eq(rc1.review_closure.child_thread_id, res.thread.id)
    assert_eq(rc1.messages[2].run_id, res.run.run_id)
    assert_eq(rc1.messages[2].execution_workspace_id, res.run.execution_workspace_id)
  end)
end)

test(
  "dispatch_subagent fanout mode spawns per-comment child threads with isolated write-back",
  function()
    helpers.with_workspace({
      prefix = "fanout-split",
      reply_rules = {
        rules = {
          {
            contains = "FANOUT_ALPHA",
            reply = "[C-1] Isolated reply alpha.\n[C-2] Cross-talk must be ignored.",
          },
          {
            contains = "FANOUT_BETA",
            reply = "[C-2] Isolated reply beta.\n[C-1] Cross-talk must be ignored.",
          },
        },
      },
    }, function(ctx)
      local ws = ctx.ws
      local wt_base = ctx.run_dir .. "/worktrees"
      vim.fn.mkdir(wt_base, "p")

      local parent = assert(thread.create({ ws_id = ws.id, title = "FanoutParent" }))
      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "FANOUT_ALPHA fix app",
      }))
      local c2 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "helper.lua",
        start_line = 3,
        end_line = 3,
        text = "FANOUT_BETA fix helper",
      }))

      local res = assert(comments.dispatch_subagent(ws.id, { c1.id, c2.id }, {
        mode = "fanout",
        parent_thread_id = parent.id,
        worktree_base = wt_base,
        silent = true,
      }))
      assert_eq(res.mode, "fanout")
      assert_eq(#res.runs, 2)
      assert(res.runs[1].execution_workspace_id ~= res.runs[2].execution_workspace_id)
      assert(res.runs[1].execution_workspace_id ~= ws.id)

      wait_for(function()
        return c1.confirmation == "pending" and c2.confirmation == "pending"
      end, 8000, "waiting for fan-out subagent replies")

      assert_eq(c1.messages[2].text, "Isolated reply alpha.")
      assert_eq(c2.messages[2].text, "Isolated reply beta.")
      assert_eq(c1.review_closure.run_id, res.runs[1].run_id)
      assert_eq(c1.review_closure.execution_workspace_id, res.runs[1].execution_workspace_id)
      assert_eq(c2.review_closure.run_id, res.runs[2].run_id)
      assert_eq(c2.review_closure.execution_workspace_id, res.runs[2].execution_workspace_id)
      assert_eq(c1.target_thread_id, res.threads[1].id)
      assert_eq(c2.target_thread_id, res.threads[2].id)
    end)
  end
)

test("dispatch_subagent rejects cross-project execution_workspace_id", function()
  helpers.with_workspace({ prefix = "fanout-cross-proj" }, function(ctx)
    local ws = ctx.ws
    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Cross-project guard",
    }))
    local other_repo = helpers.make_git_repo(ctx.run_dir, "other-project")
    local ws_other = assert(workspace.open_default(other_repo, { silent = true }))
    assert(workspace.switch(ws.id))

    local bad, err = comments.dispatch_subagent(ws.id, { c1.id }, {
      mode = "combined",
      execution_workspace_id = ws_other.id,
      notify = false,
    })
    assert_eq(bad, nil)
    assert_eq(err, "cross_project_workspace")
  end)
end)

test(
  "dispatch_subagent relocates cross-workspace comment and preserves range after post-edit",
  function()
    helpers.with_workspace({
      prefix = "fanout-map-edit",
      reply_rules = {
        rules = {
          {
            contains = "MAP_SHIFTED_FU",
            gate = "map-shifted-fu",
            reply = "[C-1] Follow-up complete.",
          },
          {
            contains = "MAP_SHIFTED_INIT",
            gate = "map-shifted-edit",
            reply = "[C-1] Relocated cross-workspace edit complete.",
          },
        },
      },
    }, function(ctx)
      local ws = ctx.ws
      local spawned = track_spawned_clients(ctx)
      local wt_base = ctx.run_dir .. "/worktrees"
      vim.fn.mkdir(wt_base, "p")
      local ws_exec = make_shifted_worktree(ws, wt_base)

      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        base_ref = "HEAD",
        text = "MAP_SHIFTED_INIT rename b",
      }))

      local res_map = assert(comments.dispatch_subagent(ws.id, { c1.id }, {
        mode = "combined",
        execution_workspace_id = ws_exec.id,
        silent = true,
      }))
      assert_eq(res_map.mappings[c1.id].anchor, "moved")
      assert_eq(res_map.mappings[c1.id].range.start_line, 4)
      assert_contains(res_map.task_package.comment_block, "app.lua:L4")
      assert_eq(c1.review_closure, nil)

      -- Simulate the subagent editing the quoted line while its reply is gated.
      vim.fn.writefile({
        "-- header 1",
        "-- header 2",
        "local a = 1",
        "local count = 2",
        "local c = 3",
        "return a + count + c",
      }, ws_exec.root .. "/app.lua")
      local client1 = assert(spawned[1])
      assert(helpers.release_gate(client1, "map-shifted-edit"))

      wait_for(function()
        return c1.confirmation == "pending"
      end, 8000, "waiting for shifted cross-workspace reply")
      assert_eq(c1.review_closure.anchor, "outdated")
      assert_eq(c1.review_closure.execution_range.start_line, 4)

      local closure = assert(comments.get_review_closure(ws.id, c1.id))
      assert_eq(closure.jump_targets.execution_file.line, 4)

      assert(comments.set_follow_up(c1.id, "MAP_SHIFTED_FU verify", ws.id))
      assert(comments.dispatch_subagent(ws.id, { c1.id }, {
        mode = "combined",
        execution_workspace_id = ws_exec.id,
        silent = true,
        notify = false,
      }))
      assert_eq(c1.review_closure, nil)
      local client2 = assert(spawned[2])
      assert(helpers.release_gate(client2, "map-shifted-fu"))
      wait_for(function()
        return c1.confirmation == "pending" and type(c1.review_closure) == "table"
      end, 8000, "waiting for follow-up subagent reply")
    end)
  end
)

test(
  "dispatch_subagent default worktree pre-spawn checks base_ref readability and resolves HEAD",
  function()
    helpers.with_workspace({ prefix = "fanout-prespawn" }, function(ctx)
      local ws = ctx.ws
      local head_sha = assert(workspace.resolve_base_ref(ws.root, "HEAD"))
      local c_base = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        source_type = "diff",
        side = "base",
        base_ref = workspace.EMPTY_TREE_SHA,
        start_line = 2,
        end_line = 2,
        text = "Unreadable base_ref in default worktree mode",
      }))
      local c_head = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        source_type = "diff",
        side = "modified",
        start_line = 2,
        end_line = 2,
        text = "Symbolic HEAD fallback in default worktree mode",
      }))
      c_head.base_ref = "HEAD"

      local pre_form = assert(comments.dispatch_subagent(ws.id, { c_base.id, c_head.id }, {
        mode = "combined",
        interactive = true,
        notify = false,
      }))
      local pre_block = pre_form.get_state().comment_block or ""
      assert_contains(pre_block, "Anchor: outdated (!outdated)")
      assert_contains(pre_block, "base_ref: " .. head_sha)
      pre_form.close({ restore_focus = true })
    end)
  end
)

test(
  "dispatch_subagent fails closed on git status error and downgrades uncommitted file",
  function()
    helpers.with_workspace({
      prefix = "fanout-iso",
      reply_rules = {
        rules = {
          {
            contains = "DIRTY_DOWNGRADE",
            reply = "[C-1] Handled in downgraded current workspace.",
          },
        },
      },
    }, function(ctx)
      local ws = ctx.ws
      local wt_base = ctx.run_dir .. "/worktrees"
      vim.fn.mkdir(wt_base, "p")

      vim.fn.writefile({
        "local M = {}",
        "function M.double(x)",
        "  return x * 3 -- uncommitted edit",
        "end",
        "return M",
      }, ws.root .. "/helper.lua")

      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "helper.lua",
        start_line = 3,
        end_line = 3,
        text = "DIRTY_DOWNGRADE review uncommitted helper",
      }))

      local orig_run_git = util.run_git
      ctx.on_cleanup("restore util.run_git", function()
        util.run_git = orig_run_git
      end)
      util.run_git = function(root, args, opts)
        if type(args) == "table" and vim.tbl_contains(args, "status") then
          return nil, "fatal: not a git repository"
        end
        return orig_run_git(root, args, opts)
      end
      local res_fail, git_err = comments.dispatch_subagent(ws.id, { c1.id }, {
        mode = "combined",
        workspace = { mode = "worktree" },
        worktree_base = wt_base,
        notify = false,
      })
      util.run_git = orig_run_git
      assert_eq(res_fail, nil)
      assert_contains(git_err, "git status failed")

      local res_down = assert(comments.dispatch_subagent(ws.id, { c1.id }, {
        mode = "combined",
        workspace = { mode = "worktree" },
        worktree_base = wt_base,
        silent = true,
      }))
      assert_eq(res_down.isolation.decision, "disable_isolation")
      assert_eq(res_down.isolation.reason_code, "uncommitted_changes")
      assert_eq(res_down.run.execution_workspace_id, ws.id)

      wait_for(function()
        return c1.confirmation == "pending"
      end, 8000, "waiting for downgraded current-workspace reply")
      assert_eq(c1.review_closure.cross_workspace, false)
    end)
  end
)

test("dispatch_subagent blocks read-only dispatch and reply write-back", function()
  helpers.with_workspace({
    prefix = "fanout-ro",
    reply_rules = {
      rules = {
        {
          contains = "RO_WRITEBACK",
          gate = "ro-writeback",
          reply = "[C-1] Must not persist to read-only source workspace.",
        },
      },
    },
  }, function(ctx)
    local ws = ctx.ws
    local spawned = track_spawned_clients(ctx)
    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 3,
      end_line = 3,
      text = "RO_WRITEBACK guard reply persistence",
    }))
    local res_ro = assert(comments.dispatch_subagent(ws.id, { c1.id }, {
      mode = "combined",
      workspace = { mode = "current" },
      silent = true,
      notify = false,
    }))
    assert_eq(c1.review_closure, nil)

    local orig_ro = workspace.is_read_only
    ctx.on_cleanup("restore workspace.is_read_only", function()
      workspace.is_read_only = orig_ro
    end)
    workspace.is_read_only = function(target_ws)
      if target_ws and target_ws.id == ws.id then
        return true
      end
      return orig_ro(target_ws)
    end

    local blocked, blk_err = comments.dispatch_subagent(ws.id, { c1.id }, {
      mode = "combined",
      notify = false,
    })
    assert_eq(blocked, nil)
    assert_eq(blk_err, "read_only")

    assert(helpers.release_gate(assert(spawned[1]), "ro-writeback"))
    wait_for(function()
      local r = subagents.get(res_ro.run.run_id)
      return r ~= nil and r.status == "completed"
    end, 8000, "waiting for read-only write-back run to finish")
    assert_eq(#c1.messages, 1)
    assert_eq(c1.confirmation, nil)
    assert_eq(c1.review_closure, nil)
  end)
end)

test("rollback_dispatch clears review_closure when prev_review_closure is nil", function()
  helpers.with_workspace({ prefix = "fanout-rollback" }, function(ctx)
    local ws = ctx.ws

    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 3,
      end_line = 3,
      text = "Initial comment",
    }))
    assert(comments.mark_sent(c1.id, { ws_id = ws.id, await_reply = true }, ws.id))
    assert(comments.record_agent_reply(c1.id, {
      text = "Round 1 reply",
      turn_ref = "t1",
      review_closure = {
        execution_workspace_id = ws.id,
        execution_file = "app.lua",
        execution_range = { start_line = 3, end_line = 3 },
        cross_workspace = false,
      },
    }, ws.id))
    assert_eq(type(c1.review_closure), "table")
    assert(comments.set_follow_up(c1.id, "Follow-up prompt", ws.id))
    assert(comments.mark_sent(c1.id, { ws_id = ws.id, await_reply = true }, ws.id))
    assert(comments.rollback_dispatch({
      id = c1.id,
      ws_id = ws.id,
      mode = "follow_up",
      prev_text = "Follow-up prompt",
      prev_confirmation = "pending",
      prev_review_closure = nil,
    }))
    assert_eq(c1.review_closure, nil)
  end)
end)

test("write-back notifies user and jumps to execution worktree and child thread", function()
  helpers.with_workspace({
    prefix = "fanout-jump",
    reply_rules = {
      rules = {
        { contains = "JUMP_VERIFY", reply = "[C-1] Updated line 2 in isolated worktree." },
      },
    },
  }, function(ctx)
    local ws = ctx.ws
    local wt_base = ctx.run_dir .. "/worktrees"
    vim.fn.mkdir(wt_base, "p")

    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "JUMP_VERIFY rename b",
    }))

    local notices = {}
    vim.notify = function(msg, level)
      table.insert(notices, { msg = tostring(msg), level = level })
    end

    local res = assert(comments.dispatch_subagent(ws.id, { c1.id }, {
      mode = "combined",
      worktree_base = wt_base,
      silent = true,
    }))
    wait_for(function()
      return c1.confirmation == "pending" and #c1.messages == 2
    end, 8000, "waiting for jump verification reply")

    local found_notice = false
    for _, n in ipairs(notices) do
      if n.msg:find("C-1", 1, true) and n.msg:find("worktree", 1, true) then
        found_notice = true
        break
      end
    end
    assert_eq(found_notice, true)

    local exec_jump = assert(comments.jump_to_execution_worktree(ws.id, c1.id))
    assert_eq(exec_jump.target, "execution_file")
    assert_eq(exec_jump.fallback, false)
    assert_eq(workspace.current().id, res.run.execution_workspace_id)
    assert_eq(vim.api.nvim_win_get_cursor(exec_jump.win)[1], 2)

    assert(workspace.switch(ws.id))
    local th_jump = assert(comments.jump_to_subagent_thread(ws.id, c1.id))
    assert_eq(th_jump.thread_id, res.thread.id)
    assert_eq(ui.active_thread_id(), res.thread.id)
    assert_eq(workspace.current().id, res.run.execution_workspace_id)
  end)
end)

test(
  "archived execution worktree falls back to source file jump with unavailable notice",
  function()
    helpers.with_workspace({
      prefix = "fanout-fallback",
      reply_rules = {
        rules = {
          { contains = "FALLBACK_VERIFY", reply = "[C-1] Updated line 2 before worktree archive." },
        },
      },
    }, function(ctx)
      local ws = ctx.ws
      local wt_base = ctx.run_dir .. "/worktrees"
      vim.fn.mkdir(wt_base, "p")

      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "FALLBACK_VERIFY rename b",
      }))

      local res = assert(comments.dispatch_subagent(ws.id, { c1.id }, {
        mode = "combined",
        worktree_base = wt_base,
        silent = true,
      }))
      wait_for(function()
        return c1.confirmation == "pending" and #c1.messages == 2
      end, 8000, "waiting for fallback test reply")

      assert_eq(subagents.get(res.run.run_id).status, "completed")
      assert(workspace.archive(res.run.execution_workspace_id, { force = true }))

      local unavail_closure = assert(comments.get_review_closure(ws.id, c1.id))
      assert_eq(unavail_closure.primary_jump, "source_file")
      assert_eq(unavail_closure.notice.code, "execution_workspace_unavailable")

      local fb_jump = assert(comments.jump_to_execution_worktree(ws.id, c1.id))
      assert_eq(fb_jump.target, "source_file")
      assert_eq(fb_jump.fallback, true)
      assert_eq(fb_jump.workspace_id, ws.id)
    end)
  end
)

test(
  "cross-workspace review_closure resolves by origin after reverse reopen and rejects id-only",
  function()
    helpers.with_workspace({
      prefix = "fanout-origin-reverse",
      open_default = false,
      reply_rules = {
        rules = {
          { contains = "ORIGIN_CLOSURE_VERIFY", reply = "[C-1] Updated line 2 in worktree." },
        },
      },
    }, function(ctx)
      local pide = require("pide")
      local repo_a, repo_b = helpers.make_twin_repos(ctx.run_dir, "repo")
      local wt_base = ctx.run_dir .. "/worktrees"
      vim.fn.mkdir(wt_base, "p")

      local ws_a = assert(workspace.open_default(repo_a, { silent = true }))
      local origin_a = assert(workspace.origin_of(ws_a))
      local c1 = assert(comments.create_comment({
        ws_id = ws_a.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "ORIGIN_CLOSURE_VERIFY rename b",
      }))
      local res = assert(comments.dispatch_subagent(ws_a.id, { c1.id }, {
        mode = "combined",
        worktree_base = wt_base,
        silent = true,
      }))
      wait_for(function()
        return c1.confirmation == "pending" and #c1.messages == 2
      end, 8000, "waiting for subagent reply")

      local exec_ws = assert(workspace.get(res.run.execution_workspace_id))
      local exec_root = exec_ws.root
      ws_a.store:close()
      exec_ws.store:close()
      helpers.reset_all_modules()
      pide.setup({ agent = { command = ctx.cmd } })

      -- Reopen A and B while execution worktree stays closed.
      local ws_a2 = assert(workspace.open_default(repo_a, { silent = true }))
      local ws_b2 = assert(workspace.open_default(repo_b, { silent = true }))
      assert(comments.restore_workspace(ws_a2))
      assert(comments.restore_workspace(ws_b2))

      local unavail = assert(comments.get_review_closure(ws_a2.id, "C-1"))
      assert_eq(unavail.primary_jump, "source_file")
      assert_eq(unavail.notice.code, "execution_workspace_unavailable")

      local ws_exec2 = assert(workspace.open_managed(exec_root, { silent = true }))
      local avail = assert(comments.get_review_closure(ws_a2.id, "C-1"))
      assert_eq(avail.primary_jump, "execution_file")
      assert_eq(avail.jump_targets.execution_file.workspace_id, ws_exec2.id)

      -- Legacy id-only closure without execution_origin stays unverified.
      local c_restored = assert(comments.get_by_origin(origin_a, "C-1"))
      c_restored.review_closure.execution_origin = nil
      c_restored.review_closure.execution_workspace_root = nil
      c_restored.review_closure.execution_workspace_id = ws_b2.id
      c_restored.review_closure.execution_origin_unverified = true
      local unverified = assert(comments.get_review_closure(ws_a2.id, "C-1"))
      assert_eq(unverified.primary_jump, "source_file")
      assert_eq(unverified.notice.code, "execution_workspace_unavailable")
    end)
  end
)

test("dispatch_subagent to explicit workspace B ignores unrelated untracked note in A", function()
  helpers.with_workspace({
    prefix = "fanout-explicit-ws-clean",
    files = {
      ["app.lua"] = { "local a = 1", "local b = 2", "return a + b" },
    },
    reply_rules = {
      rules = {
        { contains = "CLEAN_B", reply = "[C-1]\nHandled in B." },
      },
    },
  }, function(ctx)
    local ws_a = ctx.ws
    local wt_base = ctx.run_dir .. "/worktrees"
    vim.fn.mkdir(wt_base, "p")

    local ws_b = assert(workspace.create_managed({
      source_root = ws_a.root,
      name = "explicit-b",
      branch = "feat/explicit-b",
      worktree_base = wt_base,
      silent = true,
    }))
    assert(workspace.switch(ws_a.id))

    vim.fn.mkdir(ws_a.root .. "/notes", "p")
    vim.fn.writefile({ "unrelated scratch" }, ws_a.root .. "/notes/unrelated note.md")

    local c1 = assert(comments.create_comment({
      ws_id = ws_a.id,
      file = "app.lua",
      side = "modified",
      start_line = 2,
      end_line = 2,
      text = "CLEAN_B verify in B",
    }))

    local res = assert(comments.dispatch_subagent(ws_a.id, { c1.id }, {
      mode = "combined",
      execution_workspace_id = ws_b.id,
      worktree_base = wt_base,
      silent = true,
    }))
    assert_eq(res.run.execution_workspace_id, ws_b.id)
    assert(util.path_eq(res.run.execution_workspace_root, ws_b.root))
    wait_for(function()
      local cur = comments.get(c1.id, ws_a.id)
      return cur ~= nil and #cur.messages == 2
    end, 4000, "expected reply in B")
  end)
end)

test(
  "dispatch_subagent to explicit workspace B conflicts on comment targeting renamed file in A",
  function()
    helpers.with_workspace({
      prefix = "fanout-explicit-ws-renamed-conflict",
      files = {
        ["dir one/old name.lua"] = { "local x = 1", "return x" },
      },
    }, function(ctx)
      local ws_a = ctx.ws
      local wt_base = ctx.run_dir .. "/worktrees"
      vim.fn.mkdir(wt_base, "p")

      local ws_b = assert(workspace.create_managed({
        source_root = ws_a.root,
        name = "explicit-b",
        branch = "feat/explicit-b",
        worktree_base = wt_base,
        silent = true,
      }))
      assert(workspace.switch(ws_a.id))

      assert(util.run_git(ws_a.root, { "mv", "dir one/old name.lua", "dir one/new name.lua" }))
      local c1 = assert(comments.create_comment({
        ws_id = ws_a.id,
        file = "dir one/new name.lua",
        side = "modified",
        start_line = 1,
        end_line = 1,
        text = "RENAMED_B check renamed file",
      }))

      local runs_before = #subagents.list()
      local conflict_res, conflict = comments.dispatch_subagent(ws_a.id, { c1.id }, {
        mode = "combined",
        execution_workspace_id = ws_b.id,
        worktree_base = wt_base,
        notify = false,
        silent = true,
      })
      assert_eq(conflict_res, nil)
      assert_eq(conflict.code, "workspace_input_conflict")
      assert_contains(conflict.files, "dir one/new name.lua")
      assert(util.path_eq(conflict.source_root, ws_a.root))
      assert(util.path_eq(conflict.execution_root, ws_b.root))
      assert_eq(#subagents.list(), runs_before)
      assert_eq(comments.get(c1.id, ws_a.id).persisted, "draft")
    end)
  end
)

test(
  "dispatch_subagent combined partial reply archives matched comment and marks rest unverified",
  function()
    helpers.with_workspace({
      prefix = "fanout-partial-reply",
      reply_rules = {
        rules = {
          { contains = "FANOUT_PARTIAL", reply = "[C-1] Fixed app.lua in worktree." },
        },
      },
    }, function(ctx)
      local ws = ctx.ws
      local wt_base = ctx.run_dir .. "/worktrees"
      vim.fn.mkdir(wt_base, "p")

      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "FANOUT_PARTIAL item one",
      }))
      local c2 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "helper.lua",
        start_line = 3,
        end_line = 3,
        text = "FANOUT_PARTIAL item two",
      }))

      local res = assert(comments.dispatch_subagent(ws.id, { c1.id, c2.id }, {
        mode = "combined",
        worktree_base = wt_base,
        silent = true,
        notify = false,
      }))

      wait_for(function()
        local r = subagents.get(res.run.run_id)
        return r ~= nil and r.status == "completed" and c1.confirmation == "pending"
      end, 8000, "waiting for combined subagent partial reply")

      assert_eq(#c1.messages, 2)
      assert_eq(c1.messages[2].text, "Fixed app.lua in worktree.")
      assert_eq(c1.confirmation, "pending")
      assert_eq(c1.reply_notice, nil)
      assert_eq(#c2.messages, 1)
      assert_eq(c2.confirmation, nil)
      assert_eq(c2.reply_notice.reason, "partial_reply")
      assert_eq(comments.runtime_status(ws.id, c2.id), nil)
    end)
  end
)

suite.run()
