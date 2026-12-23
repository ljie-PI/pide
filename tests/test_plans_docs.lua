local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local comments = require("pide.comments")
local keys = require("pide.keys")
local thread = require("pide.thread")
local ui = require("pide.ui")
local workspace = require("pide.workspace")

local suite = helpers.new_suite("plans_docs")

local function with_workspace(prefix, fn)
  helpers.with_workspace({
    prefix = prefix or "plans-docs",
    skip_git_cache_refresh = true,
    setup_opts = { plans = { auto_commit = false } },
  }, function(ctx)
    fn(ctx.ws, ctx.repo, ctx)
  end)
end

local function select_picker_row(delta)
  local picker = assert(ui.floats.active_floats()[1], "expected active picker float")
  if delta and delta ~= 0 then
    picker.move(delta)
  end
  picker.confirm()
  helpers.assert_eq(#ui.floats.active_floats(), 0)
end

local function find_line_containing(buf, needle)
  for idx, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if line:find(needle, 1, true) then
      return idx
    end
  end
  return nil
end

suite.test("plan doc auto-generates on turn end", function()
  with_workspace("plan-doc-auto", function(ws)
    local sync_events = {}
    thread.on_event(function(ev)
      if ev.type == "plan_doc_synced" then
        table.insert(sync_events, ev)
      end
    end)

    local th = assert(thread.create({
      ws_id = ws.id,
      title = "DocSyncThread",
      provider = "mock-provider",
      model = "mock-sonnet",
      thinking = "high",
    }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Deliver plan docs",
        items = {
          { id = "p1", title = "Generate markdown", status = "in_progress" },
          { id = "p2", title = "Anchor comments", status = "pending", blocked_by = { "p1" } },
        },
      })
    ))

    local abs_path, rel_path = thread.plan_doc_path(th.id)
    helpers.assert_eq(rel_path, ".pide/plans/" .. th.id .. ".md")
    helpers.assert_eq(vim.fn.filereadable(abs_path), 0)

    assert(thread.send(th.id, "planning turn 1"))
    helpers.wait_for(function()
      return (th.status == "idle" or th.status == "unread") and #th.messages >= 2
    end, 4000)

    helpers.assert_eq(#sync_events, 1)
    helpers.assert_eq(sync_events[1].revision, 1)
    helpers.assert_eq(vim.fn.filereadable(abs_path), 1)
    local rev1_text = helpers.read_file(abs_path)
    local rev1_hash = vim.fn.sha256(rev1_text)
    helpers.assert_eq(th.plan_doc_revision, 1)
    helpers.assert_eq(th.plan_doc_hash, rev1_hash)
    helpers.assert_eq(th.plan_doc_history[1].doc_hash, rev1_hash)
    helpers.assert_contains(rev1_text, "Deliver plan docs")
    helpers.assert_contains(rev1_text, "[p1] Generate markdown")
  end)
end)

suite.test("plan doc skips regeneration when plan is unchanged", function()
  with_workspace("plan-doc-skip-unchanged", function(ws)
    local sync_events = {}
    thread.on_event(function(ev)
      if ev.type == "plan_doc_synced" then
        table.insert(sync_events, ev)
      end
    end)

    local th = assert(thread.create({
      ws_id = ws.id,
      title = "DocSkipThread",
      provider = "mock-provider",
      model = "mock-sonnet",
      thinking = "high",
    }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Stable plan",
        items = { { id = "p1", title = "Keep steady", status = "in_progress" } },
      })
    ))

    assert(thread.send(th.id, "planning turn 1"))
    helpers.wait_for(function()
      return (th.status == "idle" or th.status == "unread") and #th.messages >= 2
    end, 4000)
    helpers.assert_eq(#sync_events, 1)
    local rev1_hash = th.plan_doc_hash

    assert(thread.send(th.id, "no plan change turn 2"))
    helpers.wait_for(function()
      return (th.status == "idle" or th.status == "unread") and #th.messages >= 4
    end, 4000)

    helpers.assert_eq(#sync_events, 1)
    local skipped = assert(thread.sync_plan_doc(th.id))
    helpers.assert_eq(skipped.updated, false)
    helpers.assert_eq(skipped.doc_hash, rev1_hash)
  end)
end)

suite.test("plan doc tracks revision history across plan updates", function()
  with_workspace("plan-doc-history", function(ws)
    local sync_events = {}
    thread.on_event(function(ev)
      if ev.type == "plan_doc_synced" then
        table.insert(sync_events, ev)
      end
    end)

    local th = assert(thread.create({ ws_id = ws.id, title = "DocHistoryThread" }))
    local p1 = assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Deliver plan docs",
        items = { { id = "p1", title = "Generate markdown", status = "in_progress" } },
      })
    ))

    local sync1 = assert(thread.sync_plan_doc(th.id))
    local abs_path = assert(thread.plan_doc_path(th.id))
    local rev1_hash = sync1.doc_hash

    p1.goal = "Deliver plan docs v2"
    p1.items[1].status = "done"
    assert(thread.set_plan(th.id, p1, { expected_revision = 1 }))

    local sync2 = assert(thread.sync_plan_doc(th.id))
    helpers.assert_eq(#sync_events, 2)
    helpers.assert_eq(sync_events[2].revision, 2)
    local rev2_text = helpers.read_file(abs_path)
    local rev2_hash = vim.fn.sha256(rev2_text)
    helpers.assert_eq(sync2.updated, true)
    helpers.assert_eq(sync2.doc_hash, rev2_hash)
    assert(rev2_hash ~= rev1_hash)
    helpers.assert_eq(th.plan_doc_revision, 2)
    helpers.assert_eq(#th.plan_doc_history, 2)
    helpers.assert_eq(th.plan_doc_history[2].prev_doc_hash, rev1_hash)
    helpers.assert_contains(rev2_text, "## Revision History")
    helpers.assert_contains(rev2_text, "rev 1: `" .. rev1_hash .. "`")
  end)
end)

suite.test("sync_plan_doc rejects read-only workspaces", function()
  with_workspace("plan-doc-readonly", function(ws, _, ctx)
    local th = assert(thread.create({ ws_id = ws.id, title = "DocReadOnlyThread" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Read-only guard",
        items = { { id = "p1", title = "Check guard", status = "pending" } },
      })
    ))

    ctx.on_cleanup("restore store read_only", function()
      ws.store.read_only = false
    end)
    ws.store.read_only = true
    local ro_res, ro_err = thread.sync_plan_doc(th.id, { force = true })
    helpers.assert_eq(ro_res, nil)
    helpers.assert_eq(ro_err, "read_only")
  end)
end)

suite.test("<leader>ap opens active Thread plan doc tagged source_type plan", function()
  with_workspace("plan-doc-leader-ap", function(ws)
    local has_p = false
    for _, item in ipairs(keys.LEADER_ITEMS) do
      if item.key == "p" then
        has_p = true
        break
      end
    end
    helpers.assert_eq(has_p, true)

    local th = assert(thread.create({ ws_id = ws.id, title = "PlanOne" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "First doc",
        items = { { id = "p1", title = "Review step one", status = "pending" } },
      })
    ))
    local sync1 = assert(thread.sync_plan_doc(th.id))

    assert(ui.open_thread(th.id))
    keys.arm_leader_seq()
    helpers.assert_eq(keys.dispatch_key("p"), true)

    local buf = vim.api.nvim_get_current_buf()
    helpers.assert_eq(vim.b[buf].pide_source_type, "plan")
    local buf_ctx = assert(workspace.resolve_buffer_context(buf))
    helpers.assert_eq(buf_ctx.source_type, "plan")
    helpers.assert_eq(buf_ctx.file, sync1.rel_path)
  end)
end)

suite.test(":PidePlanReview <id> loads target Thread plan doc tagged source_type plan", function()
  with_workspace("plan-doc-cmd-id", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "PlanTwo" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Second doc",
        items = { { id = "p1", title = "Review step two", status = "pending" } },
      })
    ))
    local sync = assert(thread.sync_plan_doc(th.id))

    vim.cmd("PidePlanReview " .. th.id)
    local buf = vim.api.nvim_get_current_buf()
    helpers.assert_eq(vim.b[buf].pide_source_type, "plan")
    local buf_ctx = assert(workspace.resolve_buffer_context(buf))
    helpers.assert_eq(buf_ctx.source_type, "plan")
    helpers.assert_eq(buf_ctx.file, sync.rel_path)
  end)
end)

suite.test(":PidePlanReview opens picker when multiple plan docs exist", function()
  with_workspace("plan-doc-picker", function(ws)
    local th1 = assert(thread.create({ ws_id = ws.id, title = "PlanOne" }))
    assert(thread.set_plan(
      th1.id,
      thread.new_plan({
        goal = "First doc",
        items = { { id = "p1", title = "Review step one", status = "pending" } },
      })
    ))
    local sync1 = assert(thread.sync_plan_doc(th1.id))

    local th2 = assert(thread.create({ ws_id = ws.id, title = "PlanTwo" }))
    assert(thread.set_plan(
      th2.id,
      thread.new_plan({
        goal = "Second doc",
        items = { { id = "p1", title = "Review step two", status = "pending" } },
      })
    ))
    local sync2 = assert(thread.sync_plan_doc(th2.id))

    vim.cmd("PidePlanReview")
    select_picker_row(0)
    local picked_buf = vim.api.nvim_get_current_buf()
    local picked_ctx = assert(workspace.resolve_buffer_context(picked_buf))
    helpers.assert_eq(picked_ctx.source_type, "plan")
    helpers.assert_contains({ sync1.rel_path, sync2.rel_path }, picked_ctx.file)
  end)
end)

suite.test(
  "Plan comments capture .pide/plans path, source_type plan, and full doc_hash across reload",
  function()
    with_workspace("plan-comment-meta", function(ws, repo)
      local th = assert(thread.create({ ws_id = ws.id, title = "CommentPlan" }))
      assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Reviewable plan",
          items = {
            { id = "p1", title = "Validate schema", status = "pending" },
            { id = "p2", title = "Ship review flow", status = "pending" },
          },
        })
      ))
      local synced = assert(thread.sync_plan_doc(th.id))

      vim.cmd("PidePlanReview " .. th.id)
      local plan_buf = vim.api.nvim_get_current_buf()
      local target_line = assert(find_line_containing(plan_buf, "[p1] Validate schema"))
      vim.api.nvim_win_set_cursor(0, { target_line, 0 })

      keys.arm_leader_seq({ start_line = target_line, end_line = target_line })
      helpers.assert_eq(keys.dispatch_key("c"), true)
      local editor = assert(comments.current_float())
      vim.api.nvim_buf_set_lines(editor.buf, 0, -1, false, { "Clarify edge cases for p1" })
      helpers.assert_eq(comments.save_active_editor(), true)

      local plan_comments = comments.list(ws.id, { source_type = "plan" })
      local pc = assert(plan_comments[1])
      local fc = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "Regular file comment",
      }))
      helpers.assert_eq(pc.doc_hash, synced.doc_hash)
      assert(pc.doc_hash ~= pc.hash)

      local pc_id, fc_id = pc.id, fc.id
      ws.store:close()
      helpers.reset_all_modules()

      local ws2 =
        assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
      local restored = assert(comments.restore_workspace(ws2))
      helpers.assert_eq(#restored, 2)
      local r_pc = assert(comments.get(pc_id, ws2.id))
      local r_fc = assert(comments.get(fc_id, ws2.id))
      helpers.assert_eq(r_pc.source_type, "plan")
      helpers.assert_eq(r_pc.file, synced.rel_path)
      helpers.assert_eq(r_pc.doc_hash, synced.doc_hash)
      helpers.assert_eq(r_pc.snapshot, pc.snapshot)
      helpers.assert_eq(r_fc.source_type, "file")
      helpers.assert_eq(r_fc.doc_hash, nil)
    end)
  end
)

suite.test(
  "updating plan doc relocates Plan comments, preserves snapshots, and marks edited lines outdated",
  function()
    with_workspace("plan-comment-relocate", function(ws)
      local th = assert(thread.create({ ws_id = ws.id, title = "RelocatePlan" }))
      local p1 = assert(thread.set_plan(
        th.id,
        thread.new_plan({
          goal = "Iterative plan",
          items = {
            { id = "p1", title = "Build core", status = "pending" },
            { id = "p2", title = "Add tests", status = "pending" },
          },
        })
      ))
      local sync1 = assert(thread.sync_plan_doc(th.id))

      vim.cmd("PidePlanReview " .. th.id)
      local plan_buf = vim.api.nvim_get_current_buf()
      local p1_line = assert(find_line_containing(plan_buf, "[p1] Build core"))
      local p2_line = assert(find_line_containing(plan_buf, "[p2] Add tests"))

      local c_edit = assert(comments.create_comment({
        ws_id = ws.id,
        buf = plan_buf,
        start_line = p1_line,
        end_line = p1_line,
        text = "Check core boundaries",
      }))
      local c_move = assert(comments.create_comment({
        ws_id = ws.id,
        buf = plan_buf,
        start_line = p2_line,
        end_line = p2_line,
        text = "Cover relocation paths",
      }))
      local snap_edit = vim.deepcopy(c_edit.snapshot)
      local snap_move = vim.deepcopy(c_move.snapshot)

      p1.items = {
        { id = "p0", title = "Scaffold module", status = "done", blocked_by = {}, steps = {} },
        { id = "p1", title = "Build core v2", status = "in_progress", blocked_by = {}, steps = {} },
        { id = "p2", title = "Add tests", status = "pending", blocked_by = {}, steps = {} },
      }
      assert(thread.set_plan(th.id, p1, { expected_revision = 1 }))
      local sync2 = assert(thread.sync_plan_doc(th.id))
      helpers.assert_eq(sync2.updated, true)

      local moved = assert(comments.get(c_move.id, ws.id))
      local outdated = assert(comments.get(c_edit.id, ws.id))
      helpers.assert_eq(moved.anchor, "moved")
      helpers.assert_eq(moved.range.start_line, p2_line + 1)
      helpers.assert_eq(moved.snapshot, snap_move)
      helpers.assert_eq(moved.doc_hash, sync1.doc_hash)
      helpers.assert_eq(outdated.anchor, "outdated")
      helpers.assert_eq(outdated.snapshot, snap_edit)
      helpers.assert_eq(outdated.doc_hash, sync1.doc_hash)

      local reloaded = helpers.buf_text(plan_buf)
      helpers.assert_contains(reloaded, "[p0] Scaffold module")
      helpers.assert_contains(reloaded, "rev 1: `" .. sync1.doc_hash .. "`")
    end)
  end
)

suite.test("open_plan_review rejects path traversal and files outside .pide/plans/*.md", function()
  with_workspace("plan-doc-containment", function(_, repo, ctx)
    vim.fn.writefile({ "# Readme" }, repo .. "/README.md")
    vim.fn.mkdir(repo .. "/.pide/plans", "p")
    vim.fn.writefile({ "not markdown" }, repo .. "/.pide/plans/notes.txt")
    local outside = ctx.track_path(vim.fn.tempname() .. ".md")
    vim.fn.writefile({ "# Outside" }, outside)

    local cases = {
      { path = "README.md" },
      { path = ".pide/plans/../../README.md" },
      { thread_id = "../../README.md" },
      { path = ".pide/plans/notes.txt" },
      { path = outside },
    }
    for _, opts in ipairs(cases) do
      local res, err = ui.open_plan_review(opts)
      helpers.assert_eq(res, nil)
      assert(err ~= nil)
    end

    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(buf) then
        local name = vim.api.nvim_buf_get_name(buf)
        if name:find("README.md", 1, true) then
          assert(vim.b[buf].pide_source_type ~= "plan")
        end
      end
    end
  end)
end)

suite.test("cross-workspace :PidePlanReview activates the target workspace tab", function()
  with_workspace("plan-doc-cross-ws", function(ws1, _, ctx)
    local repo2 = helpers.make_git_repo(ctx.run_dir, "repo2")
    local ws2 =
      assert(workspace.open_default(repo2, { silent = true, skip_git_cache_refresh = true }))
    local th1 = assert(thread.create({ ws_id = ws1.id, title = "WS1Thread" }))
    local th2 = assert(thread.create({ ws_id = ws2.id, title = "WS2Thread" }))
    assert(thread.set_plan(
      th2.id,
      thread.new_plan({
        goal = "Cross-ws plan",
        items = { { id = "p1", title = "Review in ws2", status = "pending" } },
      })
    ))
    local sync2 = assert(thread.sync_plan_doc(th2.id))

    assert(workspace.switch(ws1.id))
    assert(ui.open_thread(th1.id))
    helpers.assert_eq(assert(workspace.current()).id, ws1.id)

    vim.cmd("PidePlanReview " .. th2.id)
    helpers.assert_eq(assert(workspace.current()).id, ws2.id)
    local buf = vim.api.nvim_get_current_buf()
    helpers.assert_eq(vim.b[buf].pide_source_type, "plan")
    helpers.assert_eq(vim.b[buf].pide_ws_id, ws2.id)
    local buf_ctx = assert(workspace.resolve_buffer_context(buf))
    helpers.assert_eq(buf_ctx.ws.id, ws2.id)
    helpers.assert_eq(buf_ctx.source_type, "plan")
    helpers.assert_eq(buf_ctx.file, sync2.rel_path)
  end)
end)

suite.test(
  "cross-workspace :PidePlanReview from regular file buffer switches to target workspace tab",
  function()
    with_workspace("plan-doc-cross-ws-code", function(ws1, repo1, ctx)
      local repo2 = helpers.make_git_repo(ctx.run_dir, "repo2")
      local ws2 =
        assert(workspace.open_default(repo2, { silent = true, skip_git_cache_refresh = true }))
      local th2 = assert(thread.create({ ws_id = ws2.id, title = "WS2Thread" }))
      assert(thread.set_plan(
        th2.id,
        thread.new_plan({
          goal = "Cross-ws plan from code buffer",
          items = { { id = "p1", title = "Review in ws2", status = "pending" } },
        })
      ))
      local sync2 = assert(thread.sync_plan_doc(th2.id))

      assert(workspace.switch(ws1.id))
      local opened = assert(workspace.open_file_safely(repo1 .. "/app.lua"))
      local ws1_tab = vim.api.nvim_get_current_tabpage()
      helpers.assert_eq(ui.current_thread_windows(), nil)

      vim.cmd("PidePlanReview " .. th2.id)
      helpers.assert_eq(assert(workspace.current()).id, ws2.id)
      helpers.assert_eq(vim.api.nvim_get_current_tabpage(), ws2.tabpage)
      assert(vim.api.nvim_get_current_tabpage() ~= ws1_tab)

      local buf = vim.api.nvim_get_current_buf()
      local buf_ctx = assert(workspace.resolve_buffer_context(buf))
      helpers.assert_eq(buf_ctx.ws.id, ws2.id)
      helpers.assert_eq(buf_ctx.source_type, "plan")
      helpers.assert_eq(buf_ctx.file, sync2.rel_path)
      helpers.assert_eq(
        vim.api.nvim_win_get_buf(vim.api.nvim_tabpage_list_wins(ws1_tab)[1]),
        opened.buf
      )
    end)
  end
)

suite.test("Plan comment batch prompt includes .pide/plans path and full doc_hash", function()
  with_workspace("plan-comment-prompt", function(ws)
    local th = assert(thread.create({ ws_id = ws.id, title = "PromptFormatPlan" }))
    assert(thread.set_plan(
      th.id,
      thread.new_plan({
        goal = "Verify prompt metadata",
        items = { { id = "p1", title = "Check full hash", status = "pending" } },
      })
    ))
    local synced = assert(thread.sync_plan_doc(th.id))
    helpers.assert_eq(#synced.doc_hash, 64)

    vim.cmd("PidePlanReview " .. th.id)
    local plan_buf = vim.api.nvim_get_current_buf()
    local line = assert(find_line_containing(plan_buf, "[p1] Check full hash"))

    local pc = assert(comments.create_comment({
      ws_id = ws.id,
      buf = plan_buf,
      start_line = line,
      end_line = line,
      text = "Ensure doc hash is not truncated",
    }))
    local fc = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "Plain file note",
    }))

    local plan_prompt = comments.protocol.format_batch_prompt({ pc }, th)
    helpers.assert_contains(plan_prompt, "(comment · plan) " .. synced.rel_path)
    helpers.assert_contains(plan_prompt, "| DocHash: " .. synced.doc_hash)

    local file_prompt = comments.protocol.format_batch_prompt({ fc }, th)
    helpers.assert_eq(file_prompt:find("DocHash:", 1, true), nil)
  end)
end)

suite.run()
