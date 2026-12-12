local comments = require("pide.comments")

local SHA_A = "1111111111111111111111111111111111111111"
local SHA_B = "2222222222222222222222222222222222222222"

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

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

test("resolve_workspaces maps same-workspace relation", function()
  local fanout = assert(comments.fanout, 'require("pide.comments").fanout facade must be exposed')

  local same, err = fanout.resolve_workspaces(make_ws_a(), nil)
  assert(same ~= nil, tostring(err))
  assert(same.cross_workspace == false)
  assert(same.source_workspace_id == "ws-source")
  assert(same.execution_workspace_id == "ws-source")
  assert(same.reply_target_workspace_id == "ws-source")

  local no_proj = make_ws_a()
  no_proj.project_id = nil
  local same_no_proj, no_proj_err = fanout.resolve_workspaces(no_proj, nil)
  assert(same_no_proj ~= nil, tostring(no_proj_err))
  assert(same_no_proj.cross_workspace == false)
end)

test("resolve_workspaces maps cross-workspace relation within same project", function()
  local fanout = comments.fanout

  local cross, err = fanout.resolve_workspaces(make_ws_a(), make_ws_b())
  assert(cross ~= nil, tostring(err))
  assert(cross.cross_workspace == true)
  assert(cross.source_workspace_id == "ws-source")
  assert(cross.execution_workspace_id == "ws-exec")
  assert(cross.reply_target_workspace_id == "ws-source")
  assert(cross.execution_branch == "pide/fix-c1")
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
  assert(bad == nil and err == "cross_project_workspace")
end)

test("resolve_workspaces rejects missing project_id across workspaces", function()
  local fanout = comments.fanout

  local ws_a_no_proj = make_ws_a()
  ws_a_no_proj.project_id = nil
  local ws_b_no_proj = make_ws_b()
  ws_b_no_proj.project_id = nil

  local r1, e1 = fanout.resolve_workspaces(ws_a_no_proj, make_ws_b())
  assert(r1 == nil and e1 == "cross_project_workspace")

  local r2, e2 = fanout.resolve_workspaces(make_ws_a(), ws_b_no_proj)
  assert(r2 == nil and e2 == "cross_project_workspace")

  local r3, e3 = fanout.resolve_workspaces(ws_a_no_proj, ws_b_no_proj)
  assert(r3 == nil and e3 == "cross_project_workspace")
end)

test("normalize_relative_path canonicalizes POSIX and Windows paths", function()
  local fanout = comments.fanout

  assert(fanout.normalize_relative_path("./src/app.lua", "/repo") == "src/app.lua")
  assert(fanout.normalize_relative_path([[src\nested\..\app.lua]], "/repo") == "src/app.lua")
  assert(fanout.normalize_relative_path("src//sub/./init.lua", "/repo") == "src/sub/init.lua")
  assert(fanout.normalize_relative_path("/repo/src/app.lua", "/repo") == "src/app.lua")
  assert(fanout.normalize_relative_path("/repo/src/../lib/x.lua", "/repo") == "lib/x.lua")
  assert(fanout.normalize_relative_path([[C:\Repo\src\..\app.lua]], [[c:\repo]]) == "app.lua")
  assert(fanout.normalize_relative_path(".pide/plans/p1.md", "/repo") == ".pide/plans/p1.md")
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
    assert(rel == nil and err == "path_escape", "expected path_escape for: " .. p)
  end

  local win_esc, win_err = fanout.normalize_relative_path([[C:\..\outside.lua]], [[C:\Repo]])
  assert(win_esc == nil and win_err == "path_escape")

  local invalids = { "", "   ", ".", "./", "/repo", "src/dir/", "a\0b.lua", "C:rel.lua" }
  for _, p in ipairs(invalids) do
    local rel, err = fanout.normalize_relative_path(p, "/repo")
    assert(rel == nil and err == "invalid_path", "expected invalid_path for: " .. p)
  end
end)

test("normalize_relative_path canonicalizes and validates UNC paths", function()
  local fanout = comments.fanout

  assert(
    fanout.normalize_relative_path("//host/share/repo/src/app.lua", "//host/share/repo")
      == "src/app.lua"
  )
  assert(
    fanout.normalize_relative_path([[\\HOST\Share\Repo\src\..\app.lua]], [[\\host\share\repo]])
      == "app.lua"
  )

  local esc_share, err_share =
    fanout.normalize_relative_path("//host/other/src/app.lua", "//host/share/repo")
  assert(esc_share == nil and err_share == "path_escape")

  local esc_dotdot, err_dotdot =
    fanout.normalize_relative_path("//host/share/../other/app.lua", "//host/share")
  assert(esc_dotdot == nil and err_dotdot == "path_escape")
end)

test("map_comment performs direct mapping within same workspace", function()
  local fanout = comments.fanout
  local ws_a = make_ws_a()

  local mapped, err = fanout.map_comment(make_comment({ base_ref = SHA_A }), ws_a, ws_a)
  assert(mapped ~= nil, tostring(err))
  assert(mapped.workspaces.cross_workspace == false)
  assert(mapped.relative_path == "src/app.lua")
  assert(mapped.source_abs_path == "/repo/src/app.lua")
  assert(mapped.execution_abs_path == "/repo/src/app.lua")
  assert(mapped.anchor_strategy == "direct" and mapped.anchor == "anchored")
  assert(mapped.base_ref == SHA_A and mapped.base_ref_diverged == false)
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
  assert(mapped.workspaces.cross_workspace == true)
  assert(mapped.reply_target.workspace_id == "ws-source")
  assert(mapped.execution_abs_path == "/wt/repo-fix-c1/src/app.lua")
  assert(mapped.base_ref == SHA_A and mapped.base_ref_source == "comment")
  assert(mapped.execution_base_ref == SHA_B and mapped.base_ref_diverged == true)
  assert(mapped.anchor_strategy == "relocated")
  assert(mapped.anchor == "moved")
  assert(mapped.range.start_line == 4 and mapped.range.end_line == 4)
  assert(mapped.source_range.start_line == 2 and mapped.source_range.end_line == 2)
  assert(mapped.needs_relocation == false)
end)

test("map_comment marks cross-workspace modified comment provisional without lines", function()
  local fanout = comments.fanout

  local mapped = assert(fanout.map_comment(make_comment(), make_ws_a(), make_ws_b()))
  assert(mapped.anchor_strategy == "provisional" and mapped.needs_relocation == true)
  assert(mapped.range.start_line == 2)
end)

test(
  "map_comment keeps already-outdated comment provisional without requiring relocation",
  function()
    local fanout = comments.fanout

    local mapped =
      assert(fanout.map_comment(make_comment({ anchor = "outdated" }), make_ws_a(), make_ws_b()))
    assert(mapped.anchor_strategy == "provisional")
    assert(mapped.anchor == "outdated")
    assert(mapped.needs_relocation == false)
  end
)

test("map_comment marks cross-workspace modified comment outdated when file missing", function()
  local fanout = comments.fanout

  local mapped = assert(
    fanout.map_comment(make_comment(), make_ws_a(), make_ws_b(), { execution_file_missing = true })
  )
  assert(mapped.anchor_strategy == "missing_in_execution" and mapped.anchor == "outdated")
  assert(mapped.snapshot.quote == "local b = 2")
end)

test("map_comment falls back modified comment base_ref from HEAD to execution workspace", function()
  local fanout = comments.fanout

  local mapped =
    assert(fanout.map_comment(make_comment({ base_ref = "HEAD" }), make_ws_a(), make_ws_b()))
  assert(mapped.base_ref == SHA_B and mapped.base_ref_source == "execution_workspace")
  assert(mapped.base_ref_diverged == false)
end)

test("map_comment falls back modified comment base_ref to source workspace and nil", function()
  local fanout = comments.fanout
  local c_head = make_comment({ base_ref = "HEAD" })

  local ws_b_unpinned = make_ws_b()
  ws_b_unpinned.base_ref = "HEAD"
  local from_source = assert(fanout.map_comment(c_head, make_ws_a(), ws_b_unpinned))
  assert(from_source.base_ref == SHA_A and from_source.base_ref_source == "source_workspace")
  assert(from_source.execution_base_ref == nil and from_source.base_ref_diverged == false)

  local ws_a_unpinned = make_ws_a()
  ws_a_unpinned.base_ref = nil
  local unpinned = assert(fanout.map_comment(c_head, ws_a_unpinned, ws_b_unpinned))
  assert(unpinned.base_ref == nil and unpinned.base_ref_source == "none")
  assert(unpinned.execution_base_ref == nil and unpinned.base_ref_diverged == false)
end)

test("map_comment preserves pinned base_ref for base-side comments", function()
  local fanout = comments.fanout
  local c_base = make_comment({ source_type = "diff", side = "base", base_ref = SHA_A })

  local mapped = assert(fanout.map_comment(c_base, make_ws_a(), make_ws_b()))
  assert(mapped.base_ref == SHA_A and mapped.base_ref_source == "comment")
  assert(mapped.anchor_strategy == "pinned_base_ref" and mapped.anchor == "anchored")
  assert(mapped.needs_relocation == false)

  local unreadable =
    assert(fanout.map_comment(c_base, make_ws_a(), make_ws_b(), { base_unreadable = true }))
  assert(unreadable.anchor_strategy == "base_unreadable" and unreadable.anchor == "outdated")
end)

test("map_comment rejects base-side comment with symbolic HEAD base_ref", function()
  local fanout = comments.fanout
  local c_base_head = make_comment({ source_type = "diff", side = "base", base_ref = "HEAD" })

  local bad, err = fanout.map_comment(c_base_head, make_ws_a(), make_ws_b())
  assert(bad == nil and err == "unpinned_base_ref")
end)

test("map_comment rejects comment whose workspace_id mismatches source workspace", function()
  local fanout = comments.fanout

  local bad, err =
    fanout.map_comment(make_comment({ workspace_id = "ws-other" }), make_ws_a(), make_ws_b())
  assert(bad == nil and err == "comment_workspace_mismatch")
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
  assert(decision.decision == "use_worktree")
  assert(decision.effective_mode == "worktree")
  assert(decision.isolation_allowed == true)
  assert(decision.downgraded == false)
  assert(decision.shared_file_warning == false)
  assert(#decision.blockers == 0)
end)

test("evaluate_isolation_policy honors explicit current workspace mode", function()
  local fanout = comments.fanout

  local decision = assert(fanout.evaluate_isolation_policy({
    {
      comment_id = "C-1",
      file = "src/app.lua",
    },
  }, { requested_mode = "current" }))
  assert(decision.decision == "use_current")
  assert(decision.effective_mode == "current")
  assert(decision.downgraded == false)
  assert(decision.reason_code == "explicit_current_workspace")
  assert(decision.shared_file_warning == true)
end)

test("evaluate_isolation_policy disables isolation for uncommitted tracked changes", function()
  local fanout = comments.fanout

  local decision = assert(fanout.evaluate_isolation_policy({
    {
      comment_id = "C-2",
      file = "src/app.lua",
      uncommitted = true,
    },
  }))
  assert(decision.decision == "disable_isolation")
  assert(decision.effective_mode == "current")
  assert(decision.isolation_allowed == false)
  assert(decision.downgraded == true)
  assert(decision.reason_code == "uncommitted_changes")
  assert(type(decision.reason) == "string" and decision.reason ~= "")
  assert(decision.shared_file_warning == true)
  assert(#decision.blockers == 1 and decision.blockers[1].code == "uncommitted_changes")
end)

test("evaluate_isolation_policy disables isolation for untracked files", function()
  local fanout = comments.fanout

  local decision = assert(fanout.evaluate_isolation_policy({
    {
      comment_id = "C-3",
      file = "src/new.lua",
      untracked = true,
    },
  }))
  assert(decision.decision == "disable_isolation")
  assert(decision.reason_code == "untracked_file")
  assert(#decision.blockers == 1 and decision.blockers[1].comment_id == "C-3")
end)

test("evaluate_isolation_policy disables isolation for unsaved dirty buffers", function()
  local fanout = comments.fanout

  local decision = assert(fanout.evaluate_isolation_policy({
    {
      comment_id = "C-4",
      file = "src/app.lua",
      dirty_buffer = true,
      uncommitted = true,
    },
  }))
  assert(decision.decision == "disable_isolation")
  assert(decision.reason_code == "unsaved_dirty_buffer")
  assert(#decision.blockers == 1 and decision.blockers[1].code == "unsaved_dirty_buffer")
end)

test("evaluate_isolation_policy prioritizes blockers across a batch", function()
  local fanout = comments.fanout

  local batch = assert(fanout.evaluate_isolation_policy({
    { comment_id = "C-1", file = "a.lua", uncommitted = true },
    { comment_id = "C-2", file = "b.lua", untracked = true },
    { comment_id = "C-3", file = "c.lua", dirty_buffer = true },
    { comment_id = "C-4", file = "d.lua" },
  }))
  assert(batch.decision == "disable_isolation")
  assert(batch.reason_code == "unsaved_dirty_buffer")
  assert(#batch.blockers == 3)
  assert(batch.blockers[1].comment_id == "C-1" and batch.blockers[1].code == "uncommitted_changes")
  assert(batch.blockers[2].comment_id == "C-2" and batch.blockers[2].code == "untracked_file")
  assert(batch.blockers[3].comment_id == "C-3" and batch.blockers[3].code == "unsaved_dirty_buffer")
end)

test("evaluate_isolation_policy rejects invalid requested_mode", function()
  local fanout = comments.fanout

  local bad, err = fanout.evaluate_isolation_policy({}, { requested_mode = "bogus" })
  assert(bad == nil and err == "invalid_workspace_mode")
end)

test("build_review_closure keeps source_file jump with no notice for same workspace", function()
  local fanout = comments.fanout
  local ws_a = make_ws_a()

  local mapping = assert(fanout.map_comment(make_comment(), ws_a, ws_a))
  local closure = assert(fanout.build_review_closure(mapping, {
    child_thread_id = "th-child-1",
    run_id = "run-1",
  }))
  assert(closure.cross_workspace == false)
  assert(closure.code_state_diverged == false)
  assert(closure.notice == nil)
  assert(closure.primary_jump == "source_file")
  assert(closure.jump_targets.execution_file == nil)
  assert(closure.jump_targets.source_file.workspace_id == "ws-source")
  assert(closure.jump_targets.source_file.line == 2)
  assert(closure.jump_targets.child_thread.key == "t")
  assert(closure.jump_targets.child_thread.thread_id == "th-child-1")
end)

test("build_review_closure produces notice and jump targets for cross-workspace reply", function()
  local fanout = comments.fanout

  local mapping = assert(fanout.map_comment(make_comment(), make_ws_a(), make_ws_b()))
  local closure = assert(fanout.build_review_closure(mapping, {
    child_thread_id = "th-child-2",
    run_id = "run-2",
    reply_turn_ref = "th-child-2:e9",
    execution_line = 7,
    execution_end_line = 9,
  }))
  assert(closure.cross_workspace == true)
  assert(closure.code_state_diverged == true)
  assert(closure.reply_target_workspace_id == "ws-source")
  assert(closure.execution_workspace_id == "ws-exec")
  assert(closure.primary_jump == "execution_file")
  assert(closure.notice ~= nil and closure.notice.code == "cross_workspace_edits")
  assert(closure.notice.level == "warn")
  assert(closure.notice.summary:find("fix-c1", 1, true) ~= nil)
  assert(closure.notice.hint:find("press `t` to inspect child thread", 1, true) ~= nil)

  local exec_target = assert(closure.jump_targets.execution_file)
  assert(exec_target.workspace_id == "ws-exec")
  assert(exec_target.branch == "pide/fix-c1")
  assert(exec_target.file == "src/app.lua")
  assert(exec_target.abs_path == "/wt/repo-fix-c1/src/app.lua")
  assert(exec_target.line == 7 and exec_target.end_line == 9)

  local th_target = assert(closure.jump_targets.child_thread)
  assert(th_target.key == "t")
  assert(th_target.thread_id == "th-child-2")
  assert(th_target.workspace_id == "ws-exec")
  assert(th_target.run_id == "run-2")

  local src_target = assert(closure.jump_targets.source_file)
  assert(src_target.workspace_id == "ws-source" and src_target.line == 2)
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
    assert(closure.cross_workspace == true)
    assert(closure.code_state_diverged == true)
    assert(closure.primary_jump == "source_file")
    assert(closure.jump_targets.execution_file == nil)
    assert(closure.jump_targets.source_file.workspace_id == "ws-source")
    assert(closure.jump_targets.child_thread.thread_id == "th-child-3")
    assert(closure.notice ~= nil and closure.notice.code == "execution_workspace_unavailable")
    assert(closure.notice.level == "warn")
    assert(closure.notice.hint:find("press `t` to inspect child thread", 1, true) ~= nil)
  end
)

test("build_review_closure omits child thread hint when child_thread_id is nil", function()
  local fanout = comments.fanout
  local mapping = assert(fanout.map_comment(make_comment(), make_ws_a(), make_ws_b()))

  local avail = assert(fanout.build_review_closure(mapping, { run_id = "run-4" }))
  assert(avail.primary_jump == "execution_file")
  assert(avail.jump_targets.child_thread == nil)
  assert(avail.notice ~= nil and avail.notice.code == "cross_workspace_edits")
  assert(avail.notice.hint:find("press `t`", 1, true) == nil)

  local unavail =
    assert(fanout.build_review_closure(mapping, { run_id = "run-4", execution_available = false }))
  assert(unavail.primary_jump == "source_file")
  assert(unavail.jump_targets.execution_file == nil)
  assert(unavail.jump_targets.child_thread == nil)
  assert(unavail.notice ~= nil and unavail.notice.code == "execution_workspace_unavailable")
  assert(unavail.notice.hint:find("press `t`", 1, true) == nil)
end)

for _, t in ipairs(tests) do
  local ok, err = pcall(t.fn)
  if not ok then
    io.stderr:write(string.format("FAIL: %s\n%s\n", t.name, tostring(err)))
    vim.cmd("cquit 1")
  end
  print("PASS: " .. t.name)
end

print(string.format("comment fanout tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
