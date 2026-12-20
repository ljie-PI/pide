local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")
local comments = require("pide.comments")
local subagents = require("pide.subagents")
local thread = require("pide.thread")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local wait_for = helpers.wait_for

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

test(
  "dispatch_subagent combined mode uses ui.open_subagent_create and writes back all comments",
  function()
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

      local form, form_err = comments.dispatch_subagent(ws.id, { c1.id, c2.id }, {
        mode = "combined",
        interactive = true,
        parent_thread_id = parent.id,
        worktree_base = wt_base,
        silent = true,
      })
      assert(form ~= nil and form_err == nil, tostring(form_err))
      assert(form.is_open(), "combined dispatch must open unified subagent_create float")
      assert(form.get_state().dispatch_mode == "combined")
      assert(#form.get_state().comment_ids == 2)

      local res, submit_err = form.submit()
      assert(res ~= nil and submit_err == nil, tostring(submit_err))
      assert(not form.is_open())
      assert(res.mode == "combined")
      assert(#res.runs == 1 and #res.threads == 1)
      assert(res.thread.origin == "subagent")
      assert(res.thread.run_id == res.run.run_id)
      assert(res.thread.parent_id == parent.id)
      assert(res.run.execution_workspace_id ~= ws.id)

      wait_for(function()
        return c1.confirmation == "pending" and c2.confirmation == "pending"
      end, 8000, "waiting for combined subagent write-back")

      assert(#c1.messages == 2 and c1.messages[2].role == "agent")
      assert(c1.messages[2].text == "Combined fix for app.lua.")
      assert(c1.messages[2].run_id == res.run.run_id)
      assert(c1.messages[2].child_thread_id == res.thread.id)
      assert(c1.messages[2].execution_workspace_id == res.run.execution_workspace_id)
      assert(type(c1.messages[2].execution_workspace_root) == "string")

      assert(#c2.messages == 2 and c2.messages[2].role == "agent")
      assert(c2.messages[2].text == "Combined fix for helper.lua.")
      assert(c2.messages[2].run_id == res.run.run_id)
      assert(c2.messages[2].child_thread_id == res.thread.id)

      assert(type(c1.review_closure) == "table" and c1.review_closure.cross_workspace == true)
      assert(c1.review_closure.execution_workspace_id == res.run.execution_workspace_id)
      assert(c1.review_closure.child_thread_id == res.thread.id)
      assert(c1.review_closure.run_id == res.run.run_id)
      assert(c2.review_closure.execution_workspace_id == res.run.execution_workspace_id)

      local saved = assert(ws.store:read_json("comments.json", {}))
      assert(#(saved.comments or {}) == 2)
      assert(saved.comments[1].review_closure.run_id == res.run.run_id)
      assert(saved.comments[2].review_closure.child_thread_id == res.thread.id)

      comments.reset()
      local restored, rest_err = comments.restore_workspace(ws)
      assert(#restored == 2 and rest_err == nil, tostring(rest_err))
      local rc1 = assert(comments.get(c1.id, ws.id))
      assert(type(rc1.review_closure) == "table" and rc1.review_closure.cross_workspace == true)
      assert(rc1.review_closure.execution_workspace_id == res.run.execution_workspace_id)
      assert(rc1.review_closure.child_thread_id == res.thread.id)
      assert(rc1.messages[2].run_id == res.run.run_id)
      assert(rc1.messages[2].execution_workspace_id == res.run.execution_workspace_id)
    end)
  end
)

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

      local res, err = comments.dispatch_subagent(ws.id, { c1.id, c2.id }, {
        mode = "fanout",
        parent_thread_id = parent.id,
        worktree_base = wt_base,
        silent = true,
      })
      assert(res ~= nil and err == nil, tostring(err))
      assert(res.mode == "fanout")
      assert(#res.runs == 2 and #res.threads == 2)
      assert(res.runs[1].run_id ~= res.runs[2].run_id)
      assert(res.threads[1].id ~= res.threads[2].id)
      assert(res.runs[1].execution_workspace_id ~= res.runs[2].execution_workspace_id)
      assert(res.runs[1].execution_workspace_id ~= ws.id)
      assert(res.runs[2].execution_workspace_id ~= ws.id)

      wait_for(function()
        return c1.confirmation == "pending" and c2.confirmation == "pending"
      end, 8000, "waiting for fan-out subagent replies")

      assert(#c1.messages == 2 and c1.messages[2].text == "Isolated reply alpha.")
      assert(#c2.messages == 2 and c2.messages[2].text == "Isolated reply beta.")
      assert(c1.review_closure.run_id == res.runs[1].run_id)
      assert(c1.review_closure.child_thread_id == res.threads[1].id)
      assert(c1.review_closure.execution_workspace_id == res.runs[1].execution_workspace_id)
      assert(c2.review_closure.run_id == res.runs[2].run_id)
      assert(c2.review_closure.child_thread_id == res.threads[2].id)
      assert(c2.review_closure.execution_workspace_id == res.runs[2].execution_workspace_id)
      assert(c1.target_thread_id == res.threads[1].id and c2.target_thread_id == res.threads[2].id)
    end)
  end
)

test(
  "dispatch_subagent maps cross-workspace comments and preserves execution_range after post-edit",
  function()
    helpers.with_workspace({
      prefix = "fanout-b03-map",
      reply_rules = {
        rules = {
          {
            contains = "MAP_SHIFTED",
            delay_ms = 200,
            reply = "[C-1] Relocated cross-workspace edit complete.",
          },
        },
      },
    }, function(ctx)
      local ws = ctx.ws
      local wt_base = ctx.run_dir .. "/worktrees"
      vim.fn.mkdir(wt_base, "p")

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

      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        base_ref = "HEAD",
        text = "MAP_SHIFTED rename b",
      }))

      local other_repo = helpers.make_git_repo(ctx.run_dir, "other-project")
      local ws_other = assert(workspace.open_default(other_repo, { silent = true }))
      assert(workspace.switch(ws.id))

      local bad_proj, bad_proj_err = comments.dispatch_subagent(ws.id, { c1.id }, {
        mode = "combined",
        execution_workspace_id = ws_other.id,
        notify = false,
      })
      assert(bad_proj == nil and bad_proj_err == "cross_project_workspace")

      local res_map, map_err = comments.dispatch_subagent(ws.id, { c1.id }, {
        mode = "combined",
        execution_workspace_id = ws_exec.id,
        silent = true,
      })
      assert(res_map ~= nil and map_err == nil, tostring(map_err))
      assert(res_map.mappings[c1.id].relative_path == "app.lua")
      assert(res_map.mappings[c1.id].anchor == "moved")
      assert(res_map.mappings[c1.id].range.start_line == 4)
      assert(res_map.mappings[c1.id].base_ref == c1.base_ref)
      assert(
        res_map.task_package.comment_block:find("app.lua:L4", 1, true) ~= nil,
        "subagent prompt must use B0-3 relocated line range"
      )
      assert(
        c1.review_closure == nil,
        "review_closure must not be persisted prematurely before reply write-back"
      )

      -- Simulate the subagent editing the quoted line in the execution worktree before finishing.
      vim.fn.writefile({
        "-- header 1",
        "-- header 2",
        "local a = 1",
        "local count = 2",
        "local c = 3",
        "return a + count + c",
      }, ws_exec.root .. "/app.lua")

      wait_for(function()
        return c1.confirmation == "pending"
      end, 8000, "waiting for shifted cross-workspace reply")
      assert(c1.review_closure.anchor == "outdated")
      assert(
        c1.review_closure.execution_range.start_line == 4,
        "outdated post-edit re-mapping must preserve pre-edit mapped execution_range"
      )
      assert(c1.review_closure.base_ref == c1.base_ref)

      local closure = assert(comments.get_review_closure(ws.id, c1.id))
      assert(
        closure.jump_targets.execution_file.line == 4,
        "get_review_closure must preserve execution_range when post-edit anchor is outdated"
      )

      -- Follow-up re-dispatch clears stale review_closure until the new reply lands.
      assert(comments.set_follow_up(c1.id, "MAP_SHIFTED follow-up", ws.id))
      assert(comments.dispatch_subagent(ws.id, { c1.id }, {
        mode = "combined",
        execution_workspace_id = ws_exec.id,
        silent = true,
        notify = false,
      }))
      assert(
        c1.review_closure == nil,
        "follow-up subagent re-dispatch must clear stale review_closure until reply lands"
      )
      wait_for(function()
        return c1.confirmation == "pending" and type(c1.review_closure) == "table"
      end, 8000, "waiting for follow-up subagent reply")

      -- Default worktree mode (base_ref = nil) runs pre-spawn cross-workspace checks against HEAD.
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
      local pre_form, pre_err = comments.dispatch_subagent(ws.id, { c_base.id, c_head.id }, {
        mode = "combined",
        interactive = true,
        notify = false,
      })
      assert(pre_form ~= nil and pre_err == nil, tostring(pre_err))
      local pre_block = pre_form.get_state().comment_block or ""
      assert(
        pre_block:find("Anchor: outdated (!outdated)", 1, true) ~= nil,
        "default worktree pre-spawn must mark unreadable base_ref outdated via cat-file"
      )
      assert(
        pre_block:find("base_ref: " .. head_sha, 1, true) ~= nil,
        "default worktree pre-spawn must resolve HEAD into virtual_exec.base_ref"
      )
      pre_form.close({ restore_focus = true })
    end)
  end
)

test(
  "dispatch_subagent downgrades uncommitted worktree isolation and fails closed on git status",
  function()
    helpers.with_workspace({
      prefix = "fanout-b03-iso",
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
      util.run_git = function(root, args, opts)
        if type(args) == "table" and vim.tbl_contains(args, "status") then
          return nil, "fatal: not a git repository"
        end
        return orig_run_git(root, args, opts)
      end
      local ok_fail, fail_err = pcall(function()
        local res_fail, git_err = comments.dispatch_subagent(ws.id, { c1.id }, {
          mode = "combined",
          workspace = { mode = "worktree" },
          worktree_base = wt_base,
          notify = false,
        })
        assert(res_fail == nil, "git status failure must fail closed")
        assert(type(git_err) == "string" and git_err:find("git status failed", 1, true) ~= nil)
      end)
      util.run_git = orig_run_git
      assert(ok_fail, tostring(fail_err))

      local res_down, down_err = comments.dispatch_subagent(ws.id, { c1.id }, {
        mode = "combined",
        workspace = { mode = "worktree" },
        worktree_base = wt_base,
        silent = true,
      })
      assert(res_down ~= nil and down_err == nil, tostring(down_err))
      assert(res_down.isolation.decision == "disable_isolation")
      assert(res_down.isolation.reason_code == "uncommitted_changes")
      assert(res_down.run.execution_workspace_id == ws.id)

      wait_for(function()
        return c1.confirmation == "pending"
      end, 8000, "waiting for downgraded current-workspace reply")
      assert(c1.review_closure.cross_workspace == false)
    end)
  end
)

test("dispatch_subagent blocks read-only dispatch and reply write-back", function()
  helpers.with_workspace({
    prefix = "fanout-b03-ro",
    reply_rules = {
      rules = {
        {
          contains = "RO_WRITEBACK",
          delay_ms = 250,
          reply = "[C-1] Must not persist to read-only source workspace.",
        },
      },
    },
  }, function(ctx)
    local ws = ctx.ws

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
    assert(c1.review_closure == nil, "review_closure must remain nil until write-back")

    local orig_ro = workspace.is_read_only
    workspace.is_read_only = function(target_ws)
      if target_ws and target_ws.id == ws.id then
        return true
      end
      return orig_ro(target_ws)
    end
    local ro_ok, ro_err = pcall(function()
      local blocked, blk_err = comments.dispatch_subagent(ws.id, { c1.id }, {
        mode = "combined",
        notify = false,
      })
      assert(blocked == nil and blk_err == "read_only")

      wait_for(function()
        local r = subagents.get(res_ro.run.run_id)
        return r ~= nil and r.status == "completed"
      end, 8000, "waiting for read-only write-back run to finish")
      assert(#c1.messages == 1 and c1.confirmation == nil, "read-only source must block reply")
      assert(c1.review_closure == nil, "blocked write-back must not leave review_closure")
    end)
    workspace.is_read_only = orig_ro
    assert(ro_ok, tostring(ro_err))
  end)
end)

test("rollback_dispatch clears review_closure when prev_review_closure is nil", function()
  helpers.with_workspace({
    prefix = "fanout-b03-rollback",
  }, function(ctx)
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
    assert(type(c1.review_closure) == "table")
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
    assert(
      c1.review_closure == nil,
      "follow_up rollback must clear review_closure when prev is nil"
    )
  end)
end)

test("write-back notifies user and jumps to execution worktree and child thread", function()
  helpers.with_workspace({
    prefix = "fanout-jump",
    reply_rules = {
      rules = {
        {
          contains = "JUMP_VERIFY",
          reply = "[C-1] Updated line 2 in isolated worktree.",
        },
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
    local orig_notify = vim.notify
    vim.notify = function(msg, level)
      table.insert(notices, { msg = tostring(msg), level = level })
    end

    local ok_run, run_err = pcall(function()
      local res, err = comments.dispatch_subagent(ws.id, { c1.id }, {
        mode = "combined",
        worktree_base = wt_base,
        silent = true,
      })
      assert(res ~= nil and err == nil, tostring(err))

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
      assert(found_notice, "write-back must notify user with cross-workspace worktree hint")

      local closure = assert(comments.get_review_closure(ws.id, c1.id))
      assert(closure.cross_workspace == true)
      assert(closure.primary_jump == "execution_file")
      assert(closure.jump_targets.child_thread.thread_id == res.thread.id)

      local exec_jump, exec_err = comments.jump_to_execution_worktree(ws.id, c1.id)
      assert(exec_jump ~= nil and exec_err == nil, tostring(exec_err))
      assert(exec_jump.target == "execution_file" and exec_jump.fallback == false)
      assert(workspace.current().id == res.run.execution_workspace_id)
      assert(vim.api.nvim_buf_get_name(exec_jump.buf):find("app%.lua$"))
      assert(vim.api.nvim_win_get_cursor(exec_jump.win)[1] == 2)

      assert(workspace.switch(ws.id))
      local th_jump, th_err = comments.jump_to_subagent_thread(ws.id, c1.id)
      assert(th_jump ~= nil and th_err == nil, tostring(th_err))
      assert(th_jump.thread_id == res.thread.id)
      assert(ui.active_thread_id() == res.thread.id)
      assert(workspace.current().id == res.run.execution_workspace_id)
    end)

    vim.notify = orig_notify
    assert(ok_run, tostring(run_err))
  end)
end)

test(
  "archived execution worktree falls back to source file jump with unavailable notice",
  function()
    helpers.with_workspace({
      prefix = "fanout-fallback",
      reply_rules = {
        rules = {
          {
            contains = "FALLBACK_VERIFY",
            reply = "[C-1] Updated line 2 before worktree archive.",
          },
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

      local res, err = comments.dispatch_subagent(ws.id, { c1.id }, {
        mode = "combined",
        worktree_base = wt_base,
        silent = true,
      })
      assert(res ~= nil and err == nil, tostring(err))

      wait_for(function()
        return c1.confirmation == "pending" and #c1.messages == 2
      end, 8000, "waiting for fallback test reply")

      assert(subagents.get(res.run.run_id).status == "completed")
      assert(workspace.archive(res.run.execution_workspace_id, { force = true }))

      local unavail_closure = assert(comments.get_review_closure(ws.id, c1.id))
      assert(unavail_closure.primary_jump == "source_file")
      assert(unavail_closure.notice.code == "execution_workspace_unavailable")

      local fb_jump, fb_err = comments.jump_to_execution_worktree(ws.id, c1.id)
      assert(fb_jump ~= nil and fb_err == nil, tostring(fb_err))
      assert(fb_jump.target == "source_file" and fb_jump.fallback == true)
      assert(fb_jump.workspace_id == ws.id)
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
          {
            contains = "ORIGIN_CLOSURE_VERIFY",
            reply = "[C-1] Updated line 2 in worktree.",
          },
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

      local res, err = comments.dispatch_subagent(ws_a.id, { c1.id }, {
        mode = "combined",
        worktree_base = wt_base,
        silent = true,
      })
      assert(res ~= nil and err == nil, tostring(err))

      wait_for(function()
        return c1.confirmation == "pending" and #c1.messages == 2
      end, 8000, "waiting for subagent reply")

      local exec_ws = assert(workspace.get(res.run.execution_workspace_id))
      local exec_origin = assert(workspace.origin_of(exec_ws))
      local exec_root = exec_ws.root
      assert(type(c1.review_closure) == "table")
      assert(workspace.same_origin(c1.review_closure.execution_origin, exec_origin))
      assert(workspace.same_origin(c1.source_origin, origin_a))

      ws_a.store:close()
      exec_ws.store:close()
      helpers.reset_all_modules()
      pide.setup({ agent = { command = ctx.cmd } })

      -- Reopen A and B (exec worktree stays closed); B takes the second ws sequence slot.
      local ws_a2 = assert(workspace.open_default(repo_a, { silent = true }))
      local ws_b2 = assert(workspace.open_default(repo_b, { silent = true }))
      assert(comments.restore_workspace(ws_a2))
      assert(comments.restore_workspace(ws_b2))

      local raw_b_before = vim.fn.filereadable(repo_b .. "/.pide/comments.json") == 1
          and helpers.read_file(repo_b .. "/.pide/comments.json")
        or nil

      local unavail = assert(comments.get_review_closure(ws_a2.id, "C-1"))
      assert(
        unavail.primary_jump == "source_file",
        "unopened execution origin must not match unrelated repo B"
      )
      assert(unavail.notice and unavail.notice.code == "execution_workspace_unavailable")

      -- Opening the real execution worktree resolves it via execution_origin.
      local ws_exec2 = assert(workspace.open_managed(exec_root, { silent = true }))
      local avail = assert(comments.get_review_closure(ws_a2.id, "C-1"))
      assert(avail.primary_jump == "execution_file")
      assert(avail.jump_targets.execution_file.workspace_id == ws_exec2.id)
      assert(
        util.path_eq(
          util.normalize_path(avail.jump_targets.execution_file.abs_path),
          util.normalize_path(exec_root .. "/app.lua")
        )
      )

      -- Legacy id-only/name-only closure (no execution_origin, no root) stays unverified.
      local c_restored = assert(comments.get_by_origin(origin_a, "C-1"))
      c_restored.review_closure.execution_origin = nil
      c_restored.review_closure.execution_workspace_root = nil
      c_restored.review_closure.execution_workspace_id = ws_b2.id
      c_restored.review_closure.execution_origin_unverified = true
      local unverified = assert(comments.get_review_closure(ws_a2.id, "C-1"))
      assert(unverified.primary_jump == "source_file")
      assert(unverified.notice and unverified.notice.code == "execution_workspace_unavailable")

      local raw_b_after = vim.fn.filereadable(repo_b .. "/.pide/comments.json") == 1
          and helpers.read_file(repo_b .. "/.pide/comments.json")
        or nil
      assert(raw_b_after == raw_b_before)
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

    local res, err = comments.dispatch_subagent(ws_a.id, { c1.id }, {
      mode = "combined",
      execution_workspace_id = ws_b.id,
      worktree_base = wt_base,
      silent = true,
    })
    assert(res ~= nil and err == nil, tostring(err))
    assert(res.run.execution_workspace_id == ws_b.id)
    assert(util.path_eq(res.run.execution_workspace_root, ws_b.root))
    helpers.wait_for(function()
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
      assert(conflict_res == nil)
      assert(type(conflict) == "table" and conflict.code == "workspace_input_conflict")
      assert(vim.tbl_contains(conflict.files, "dir one/new name.lua"))
      assert(util.path_eq(conflict.source_root, ws_a.root))
      assert(util.path_eq(conflict.execution_root, ws_b.root))
      assert(#subagents.list() == runs_before, "conflict must not spawn a run in A")
      assert(comments.get(c1.id, ws_a.id).persisted == "draft")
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
          {
            contains = "FANOUT_PARTIAL",
            reply = "[C-1] Fixed app.lua in worktree.",
          },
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

      local res, err = comments.dispatch_subagent(ws.id, { c1.id, c2.id }, {
        mode = "combined",
        worktree_base = wt_base,
        silent = true,
        notify = false,
      })
      assert(res ~= nil and err == nil, tostring(err))

      wait_for(function()
        local r = subagents.get(res.run.run_id)
        return r ~= nil and r.status == "completed" and c1.confirmation == "pending"
      end, 8000, "waiting for combined subagent partial reply")

      assert(#c1.messages == 2 and c1.messages[2].text == "Fixed app.lua in worktree.")
      assert(c1.confirmation == "pending" and c1.reply_notice == nil)
      assert(#c2.messages == 1 and c2.confirmation == nil)
      assert(type(c2.reply_notice) == "table" and c2.reply_notice.reason == "partial_reply")
      assert(comments.runtime_status(ws.id, c2.id) == nil)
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

print(string.format("comment fanout tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
