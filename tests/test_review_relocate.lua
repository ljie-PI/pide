local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local git = helpers.git
local wait_for = helpers.wait_for

local suite = helpers.new_suite("review & relocate")

local function with_workspace(prefix, rules, fn)
  if type(rules) == "function" then
    fn = rules
    rules = nil
  end
  helpers.with_workspace({
    prefix = prefix or "review",
    reply_rules = rules,
    skip_git_cache_refresh = true,
  }, function(ctx)
    ctx.on_cleanup("clear columns override", function()
      require("pide.review").set_columns_override(nil)
    end)
    fn(ctx.ws, ctx.repo, ctx.run_dir)
  end)
end

local function add_diff_comment(win, text)
  local comments = require("pide.comments")
  local keys = require("pide.keys")
  vim.api.nvim_set_current_win(win)
  vim.api.nvim_win_set_cursor(win, { 2, 0 })
  keys.arm_leader_seq()
  keys.dispatch_key("c")
  local ed = assert(comments.current_float())
  vim.api.nvim_buf_set_lines(ed.buf, 0, -1, false, { text })
  ed.save()
  comments.close_float({ restore_focus = true })
end

suite.test(
  "relocation shifts single and multi-line comments across moves and updates extmarks",
  function()
    with_workspace("reloc-shift", function(ws, repo)
      local comments = require("pide.comments")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local buf = vim.api.nvim_get_current_buf()

      local c_single = assert(comments.create_comment({
        ws_id = ws.id,
        buf = buf,
        start_line = 2,
        end_line = 2,
        text = "Single line comment",
      }))
      local c_multi = assert(comments.create_comment({
        ws_id = ws.id,
        buf = buf,
        start_line = 3,
        end_line = 4,
        text = "Multi line comment",
      }))
      local c_dismissed = assert(comments.create_comment({
        ws_id = ws.id,
        buf = buf,
        start_line = 1,
        end_line = 1,
        text = "Will be dismissed",
      }))
      assert(comments.dismiss(c_dismissed.id, ws.id))

      local snap_single = vim.deepcopy(c_single.snapshot)
      local snap_multi = vim.deepcopy(c_multi.snapshot)

      vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "-- header 1", "-- header 2" })
      comments.relocate_file(ws.id, "app.lua")

      helpers.assert_eq(
        { c_single.anchor, c_single.range },
        { "moved", { start_line = 4, end_line = 4 } }
      )
      helpers.assert_eq(c_single.snapshot, snap_single)
      helpers.assert_contains(c_single.basis, "-- header 1")
      helpers.assert_eq(c_multi.range, { start_line = 5, end_line = 6 })
      helpers.assert_eq(c_multi.snapshot, snap_multi)
      helpers.assert_eq(c_dismissed.range.start_line, 1)

      local marks = comments.get_anchor_extmarks(buf)
      helpers.assert_eq(#marks, 2)
      helpers.assert_eq({ marks[1][2], marks[1][4].end_row }, { 3, 3 })
      helpers.assert_eq({ marks[2][2], marks[2][4].end_row }, { 4, 5 })

      vim.api.nvim_buf_set_lines(buf, 0, 1, false, {})
      comments.relocate_file(ws.id, "app.lua")
      helpers.assert_eq(c_single.range, { start_line = 3, end_line = 3 })
      helpers.assert_eq(c_multi.range, { start_line = 4, end_line = 5 })
    end)
  end
)

suite.test(
  "relocation preserves moved state on trailing append and marks inside-range insert outdated",
  function()
    with_workspace("reloc-inside", function(ws, repo)
      local comments = require("pide.comments")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local buf = vim.api.nvim_get_current_buf()

      local c_single = assert(comments.create_comment({
        ws_id = ws.id,
        buf = buf,
        start_line = 2,
        end_line = 2,
        text = "Single line",
      }))
      local c_multi = assert(comments.create_comment({
        ws_id = ws.id,
        buf = buf,
        start_line = 3,
        end_line = 4,
        text = "Multi line",
      }))
      local snap_multi = vim.deepcopy(c_multi.snapshot)

      vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "-- top" })
      comments.relocate_file(ws.id, "app.lua")
      helpers.assert_eq(c_single.range.start_line, 3)

      vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "-- trailing footer" })
      comments.relocate_file(ws.id, "app.lua")
      helpers.assert_eq(c_single.anchor, "moved")
      helpers.assert_contains(c_single.basis, "-- trailing footer")

      vim.api.nvim_buf_set_lines(buf, 4, 4, false, { "-- inserted inside range" })
      comments.relocate_file(ws.id, "app.lua")
      helpers.assert_eq(c_multi.anchor, "outdated")
      helpers.assert_eq(c_multi.snapshot, snap_multi)

      vim.api.nvim_buf_set_lines(buf, 0, 1, false, {})
      comments.relocate_file(ws.id, "app.lua")
      helpers.assert_eq(c_single.range.start_line, 2)
      helpers.assert_eq(c_single.anchor, "anchored")
    end)
  end
)

suite.test(
  "dirty buffer beats disk and pre-send relocates without overwriting unsaved edits",
  function()
    with_workspace("reloc-dirty", {
      rules = {
        { contains = "app.lua:L6", reply = "[C-1] Saw shifted line L6 from dirty buffer." },
      },
    }, function(ws, repo)
      local comments = require("pide.comments")
      local thread = require("pide.thread")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local buf = vim.api.nvim_get_current_buf()

      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        buf = buf,
        start_line = 3,
        end_line = 3,
        text = "Inspect c assignment",
      }))
      vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "-- dirty 1", "-- dirty 2", "-- dirty 3" })
      helpers.assert_eq(vim.bo[buf].modified, true)
      helpers.assert_eq(#vim.fn.readfile(repo .. "/app.lua"), 4)

      local th = assert(thread.create({ ws_id = ws.id, title = "DirtyThread" }))
      local sent = assert(comments.send_comments({
        ws_id = ws.id,
        target_thread_id = th.id,
        notify = false,
      }))
      assert(sent ~= nil)

      helpers.assert_eq(c1.range, { start_line = 6, end_line = 6 })
      helpers.assert_eq(c1.anchor, "moved")
      helpers.assert_eq(c1.snapshot.range.start_line, 3)
      helpers.assert_eq(vim.bo[buf].modified, true)
      helpers.assert_eq(vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1], "-- dirty 1")

      wait_for(function()
        return c1.confirmation == "pending" and #c1.messages == 2
      end, 5000, "waiting for mock Pi reply confirming L6 prompt")
      helpers.assert_eq(c1.messages[2].text, "Saw shifted line L6 from dirty buffer.")
    end)
  end
)

suite.test("Base comments anchor to fixed SHA while Modified comments relocate", function()
  with_workspace("reloc-sides", function(ws, repo)
    local comments = require("pide.comments")
    local head_a = git(repo, "rev-parse", "HEAD")

    local c_base = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      source_type = "diff",
      side = "base",
      base_ref = "HEAD",
      start_line = 2,
      end_line = 2,
      text = "Base side comment",
    }))
    local c_mod = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      source_type = "diff",
      side = "modified",
      base_ref = "HEAD",
      start_line = 2,
      end_line = 2,
      text = "Modified side comment",
    }))

    vim.fn.writefile({
      "-- new top 1",
      "-- new top 2",
      "local a = 1",
      "local b = 2",
      "local c = 3",
      "return a + b + c",
    }, repo .. "/app.lua")
    git(repo, "add", "app.lua")
    git(repo, "commit", "-m", "shift lines")

    comments.relocate_workspace(ws.id)
    helpers.assert_eq(c_base.anchor, "anchored")
    helpers.assert_eq(c_base.range, { start_line = 2, end_line = 2 })
    helpers.assert_eq(c_base.base_ref, head_a)
    helpers.assert_eq(c_mod.anchor, "moved")
    helpers.assert_eq(c_mod.range, { start_line = 4, end_line = 4 })

    vim.fn.delete(repo .. "/app.lua")
    comments.relocate_workspace(ws.id)
    helpers.assert_eq(c_base.anchor, "anchored")
    helpers.assert_eq(c_mod.anchor, "outdated")

    local bad_ref = comments.relocate_comment({
      id = "C-99",
      side = "base",
      base_ref = "HEAD",
      range = { start_line = 1, end_line = 1 },
      anchor = "anchored",
      persisted = "draft",
      basis = "a\n",
    }, { "a" })
    helpers.assert_eq(bad_ref.anchor, "outdated")
    helpers.assert_eq(
      comments.relocate_comment(c_base, nil, { base_unreadable = true }).anchor,
      "outdated"
    )
  end)
end)

suite.test(
  "duplicate-quote guards keep unchanged duplicates anchored and mark moved duplicates outdated",
  function()
    with_workspace("reloc-dups-move", function(ws, repo)
      local comments = require("pide.comments")

      vim.fn.writefile({
        "local header = 1",
        "local dup = 0",
        "local middle = 2",
        "local unique_target = 42",
        "local dup = 0",
      }, repo .. "/dup.lua")
      local c_dup = assert(comments.create_comment({
        ws_id = ws.id,
        file = "dup.lua",
        start_line = 2,
        end_line = 2,
        text = "First dup",
      }))
      local c_unique = assert(comments.create_comment({
        ws_id = ws.id,
        file = "dup.lua",
        start_line = 4,
        end_line = 4,
        text = "Unique target",
      }))
      local dup_snap = vim.deepcopy(c_dup.snapshot)

      comments.relocate_file(ws.id, "dup.lua")
      helpers.assert_eq(c_dup.anchor, "anchored")

      vim.fn.writefile({
        "local header = 1",
        "local dup = 0",
        "local middle = 2",
        "local unique_target = 42",
        "local dup = 0",
        "local tail = 99",
      }, repo .. "/dup.lua")
      comments.relocate_file(ws.id, "dup.lua")
      helpers.assert_eq(c_dup.anchor, "anchored")
      helpers.assert_contains(c_dup.basis, "local tail = 99")

      vim.fn.writefile({
        "local inserted = true",
        "local header = 1",
        "local dup = 0",
        "local middle = 2",
        "local unique_target = 42",
        "local dup = 0",
        "local tail = 99",
      }, repo .. "/dup.lua")
      comments.relocate_file(ws.id, "dup.lua")
      helpers.assert_eq(c_dup.anchor, "outdated")
      helpers.assert_eq(c_dup.range.start_line, 2)
      helpers.assert_eq(c_dup.snapshot, dup_snap)
      helpers.assert_eq(c_unique.anchor, "moved")
      helpers.assert_eq(c_unique.range.start_line, 5)

      comments.relocate_file(ws.id, "dup.lua")
      helpers.assert_eq(c_dup.anchor, "outdated")
    end)
  end
)

suite.test(
  "unique-quote fallback rescues overlapped unique comments while twin duplicates turn outdated",
  function()
    with_workspace("reloc-dups-stage2", function(ws, repo)
      local comments = require("pide.comments")

      vim.fn.writefile({
        "local header = 1",
        "local unique_target = 42",
      }, repo .. "/dup.lua")
      local c_unique = assert(comments.create_comment({
        ws_id = ws.id,
        file = "dup.lua",
        start_line = 2,
        end_line = 2,
        text = "Unique target",
      }))
      vim.fn.writefile({
        "local rewritten_1 = 1",
        "local rewritten_2 = 2",
        "local rewritten_3 = 3",
        "local unique_target = 42",
      }, repo .. "/dup.lua")
      comments.relocate_file(ws.id, "dup.lua")
      helpers.assert_eq(c_unique.anchor, "moved")
      helpers.assert_eq(c_unique.range, { start_line = 4, end_line = 4 })

      vim.fn.writefile(
        { "local dup_val = 7", "local mid = 1", "local dup_val = 7" },
        repo .. "/t.lua"
      )
      local c_twin = assert(comments.create_comment({
        ws_id = ws.id,
        file = "t.lua",
        start_line = 1,
        end_line = 1,
        text = "Comment on L1 dup",
      }))
      vim.fn.writefile(
        { "local new_l1 = 9", "local mid = 1", "local dup_val = 7" },
        repo .. "/t.lua"
      )
      comments.relocate_file(ws.id, "t.lua")
      helpers.assert_eq(c_twin.anchor, "outdated")
      helpers.assert_eq(c_twin.range.start_line, 1)
    end)
  end
)

suite.test("rewritten quote and deleted file mark outdated with snapshot preserved", function()
  with_workspace("reloc-outdated", function(ws, repo)
    local comments = require("pide.comments")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local app_buf = vim.api.nvim_get_current_buf()

    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      buf = app_buf,
      start_line = 2,
      end_line = 2,
      text = "Comment on rewritten line",
    }))
    local c2 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "helper.lua",
      start_line = 2,
      end_line = 3,
      text = "Comment on deleted file",
    }))

    vim.api.nvim_buf_set_lines(app_buf, 1, 2, false, { "local b = 999 -- rewritten" })
    vim.fn.delete(repo .. "/helper.lua")
    comments.relocate_workspace(ws.id)

    helpers.assert_eq(c1.anchor, "outdated")
    helpers.assert_eq(c1.snapshot.quote, "local b = 2")
    helpers.assert_eq(c2.anchor, "outdated")
    helpers.assert_eq(c2.snapshot.quote, "function M.double(x)\n  return x * 2")

    local marks = comments.get_anchor_extmarks(app_buf)
    helpers.assert_eq(#marks, 1)
    helpers.assert_eq(vim.trim(marks[1][4].sign_text or ""), "!")

    helpers.assert_eq(comments.is_sendable(c1), true)
    helpers.assert_eq(comments.is_sendable(c2), true)
    local prompt = comments.protocol.format_batch_prompt({ c1, c2 }, nil)
    helpers.assert_contains(prompt, "outdated (!outdated)")
    helpers.assert_contains(prompt, "> local b = 2")
    helpers.assert_contains(prompt, "> function M.double(x)")
  end)
end)

suite.test(
  "external disk change, live TextChanged drift, and restart restore relocate comments",
  function()
    with_workspace("reloc-external", function(ws, repo)
      local comments = require("pide.comments")
      local workspace = require("pide.workspace")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local app_buf = vim.api.nvim_get_current_buf()
      workspace.attach_buffer_guard()

      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        buf = app_buf,
        start_line = 2,
        end_line = 2,
        text = "Track external edit",
      }))
      local c2 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "helper.lua",
        start_line = 2,
        end_line = 2,
        text = "Track unloaded external edit",
      }))

      vim.fn.writefile({
        "-- ext 1",
        "-- ext 2",
        "local a = 1",
        "local b = 2",
        "local c = 3",
        "return a + b + c",
      }, repo .. "/app.lua")
      vim.fn.writefile({
        "-- ext helper",
        "local M = {}",
        "function M.double(x)",
        "  return x * 2",
        "end",
        "return M",
      }, repo .. "/helper.lua")

      local res = workspace.refresh_external_changes(ws.root, { silent = true })
      helpers.assert_eq(#res.refreshed, 1)
      helpers.assert_eq(res.refreshed[1].buf, app_buf)
      helpers.assert_eq(c1.range.start_line, 4)
      helpers.assert_eq(c2.range.start_line, 3)

      vim.api.nvim_buf_set_lines(app_buf, 0, 0, false, { "-- live typing" })
      vim.api.nvim_exec_autocmds("TextChanged", { buffer = app_buf })
      wait_for(function()
        return c1.range.start_line == 5
      end, 1500, "debounced TextChanged must relocate c1 to L5")
      vim.cmd("silent! write")

      vim.fn.writefile({
        "-- after restart",
        "-- live typing",
        "-- ext 1",
        "-- ext 2",
        "local a = 1",
        "local b = 2",
        "local c = 3",
        "return a + b + c",
      }, repo .. "/app.lua")
      vim.cmd("silent! edit!")

      comments.reset()
      comments.enable()
      local restored = assert(comments.restore_workspace(ws))
      helpers.assert_eq(#restored, 2)
      local rc1 = assert(comments.get(c1.id, ws.id))
      helpers.assert_eq(rc1.range.start_line, 6)
      helpers.assert_eq(rc1.anchor, "moved")
    end)
  end
)

suite.test("live TextChanged drifts comment ranges without persisting until write", function()
  with_workspace("live-drift", function(ws, repo)
    local comments = require("pide.comments")
    local app_buf = vim.fn.bufadd(repo .. "/app.lua")
    vim.fn.bufload(app_buf)
    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      buf = app_buf,
      start_line = 2,
      end_line = 2,
      text = "Drift probe",
    }))
    local before = helpers.read_file(repo .. "/.pide/comments.json")

    vim.api.nvim_buf_set_lines(app_buf, 0, 0, false, { "-- new line" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = app_buf })
    helpers.assert_eq(c1.range.start_line, 3)
    vim.wait(400)
    helpers.assert_eq(helpers.read_file(repo .. "/.pide/comments.json"), before)

    vim.api.nvim_buf_call(app_buf, function()
      vim.cmd("silent! write")
    end)
    assert(helpers.read_file(repo .. "/.pide/comments.json") ~= before)
    helpers.assert_eq(c1.anchor, "moved")
  end)
end)

suite.test(
  ":PideReview wide layout enables diffopt, protects dirty buffer, and navigates files",
  function()
    with_workspace("review-wide", function(ws, repo)
      local review = require("pide.review")
      local ui = require("pide.ui")

      vim.fn.writefile(
        { "local a = 1", "local b = 200", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/helper.lua"))
      local helper_buf = vim.api.nvim_get_current_buf()
      local pre_win = vim.api.nvim_get_current_win()
      vim.api.nvim_buf_set_lines(helper_buf, 2, 3, false, { "  return x * 3 -- unsaved dirty" })
      vim.o.diffopt = "internal,filler,closeoff"
      review.set_columns_override(140)
      ui.open_nav()
      vim.api.nvim_set_current_win(pre_win)

      vim.cmd("PideReview")
      local st = assert(review.current())
      helpers.assert_eq(st.layout, "wide")
      helpers.assert_eq(ui.current_nav(), nil)
      helpers.assert_eq({ vim.wo[st.base_win].diff, vim.wo[st.mod_win].diff }, { true, true })
      assert(
        vim.api.nvim_win_get_position(st.base_win)[2] < vim.api.nvim_win_get_position(st.mod_win)[2]
      )
      helpers.assert_contains(vim.o.diffopt, "indent-heuristic")
      helpers.assert_contains(vim.o.diffopt, "inline:char")

      local head_sha = git(repo, "rev-parse", "HEAD")
      helpers.assert_eq(vim.bo[st.base_buf].modifiable, false)
      helpers.assert_eq(vim.b[st.base_buf].pide_diff_base_ref, head_sha)

      local _, active_tab = ui.active_tab(ws.id)
      helpers.assert_eq({ active_tab.kind, active_tab.id }, { "diff", "review" })

      vim.api.nvim_set_current_win(st.base_win)
      vim.api.nvim_feedkeys("]f", "tx", false)
      st = assert(review.current())
      helpers.assert_eq(st.files[st.file_idx].path, "helper.lua")
      helpers.assert_eq({ st.mod_buf, vim.bo[helper_buf].modified }, { helper_buf, true })
      review.close()
    end)
  end
)

suite.test(
  ":PideReview narrow resize toggles side and closing restores diffopt, nav, and buffer",
  function()
    with_workspace("review-narrow-restore", function(_, repo)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/helper.lua"))
      local helper_buf = vim.api.nvim_get_current_buf()
      local pre_win = vim.api.nvim_get_current_win()
      vim.api.nvim_buf_set_lines(helper_buf, 2, 3, false, { "  return x * 3 -- unsaved dirty" })
      vim.api.nvim_win_set_cursor(pre_win, { 3, 0 })
      vim.o.diffopt = "internal,filler,closeoff"
      review.set_columns_override(140)
      ui.open_nav()
      vim.api.nvim_set_current_win(pre_win)

      vim.cmd("PideReview")
      comments.open_dock()
      local st = assert(review.current())
      helpers.assert_eq({ st.layout, review.column_count() }, { "wide", 3 })

      review.set_columns_override(120)
      vim.api.nvim_exec_autocmds("VimResized", {})
      st = assert(review.current())
      helpers.assert_eq({ st.layout, vim.wo[st.primary_win].diff }, { "narrow", false })

      local before_side = st.narrow_side
      review._toggle_side()
      assert(review.current().narrow_side ~= before_side)
      vim.cmd("PideReviewToggleSide")
      helpers.assert_eq(review.current().narrow_side, before_side)

      if review.current().narrow_side ~= "base" then
        review.toggle_side()
      end
      vim.api.nvim_feedkeys("q", "tx", false)

      helpers.assert_eq(review.current(), nil)
      helpers.assert_eq(vim.o.diffopt, "internal,filler,closeoff")
      helpers.assert_eq(comments.current_dock(), nil)
      assert(ui.current_nav() ~= nil)
      helpers.assert_eq({ vim.api.nvim_get_current_buf(), vim.bo[helper_buf].modified }, {
        helper_buf,
        true,
      })
      helpers.assert_eq(vim.b[helper_buf].pide_diff_side, nil)
      helpers.assert_eq(vim.api.nvim_win_get_cursor(0)[1], 3)
    end)
  end
)

suite.test("narrow :PideReview renders diff extmarks on modified lines", function()
  with_workspace("review-narrow-marks", function(_, repo)
    local review = require("pide.review")

    vim.fn.writefile(
      { "local a = 1", "local b = 99", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    review.set_columns_override(70)
    local st = assert(review.open({ file = "app.lua" }))
    helpers.assert_eq(st.layout, "narrow")
    assert(#review.get_narrow_diff_extmarks(st.mod_buf) > 0)
    review.close()
  end)
end)

suite.test(
  "narrow to wide :PideReview resize enforces max 3 columns by closing Left Nav",
  function()
    with_workspace("review-narrow-wide", function(_, repo)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local ui = require("pide.ui")

      vim.fn.writefile(
        { "local a = 1", "local b = 99", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      review.set_columns_override(110)
      assert(review.open({ file = "app.lua" }))
      assert(comments.open_dock() ~= nil)
      assert(ui.open_nav() ~= nil)
      review.sync_layout()
      helpers.assert_eq({ review.current().layout, review.column_count() }, { "narrow", 3 })

      review.set_columns_override(160)
      review.sync_layout()
      helpers.assert_eq(review.current().layout, "wide")
      helpers.assert_eq(ui.current_nav(), nil)
      assert(review.column_count() <= 3)
      review.close()
    end)
  end
)

suite.test("Diff leader-ac creates Base and Modified comments and dispatches in batch", function()
  with_workspace("review-diff-batch", {
    rules = {
      {
        contains = "Side: base (base_ref:",
        reply = "[C-1] Confirmed Base side quote.\n[C-2] Confirmed Modified side quote.",
      },
    },
  }, function(ws, repo)
    local comments = require("pide.comments")
    local review = require("pide.review")
    local thread = require("pide.thread")

    local head_sha = git(repo, "rev-parse", "HEAD")
    vim.fn.writefile(
      { "local a = 1", "local b = 222", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    review.set_columns_override(140)
    local st = assert(review.open({ file = "app.lua" }))

    add_diff_comment(st.base_win, "Why change old b=2?")
    local c_base = assert(comments.get("C-1", ws.id))
    helpers.assert_eq({ c_base.side, c_base.base_ref, c_base.quote }, {
      "base",
      head_sha,
      "local b = 2",
    })

    add_diff_comment(st.mod_win, "Avoid magic number 222")
    local c_mod = assert(comments.get("C-2", ws.id))
    helpers.assert_eq({ c_mod.side, c_mod.base_ref, c_mod.quote }, {
      "modified",
      head_sha,
      "local b = 222",
    })
    review.close()

    local prompt = comments.protocol.format_batch_prompt({ c_base, c_mod }, nil)
    helpers.assert_contains(prompt, "Side: base (base_ref: " .. head_sha .. ")")
    helpers.assert_contains(prompt, "Side: modified (base_ref: " .. head_sha .. ")")

    local th = assert(thread.create({ ws_id = ws.id, title = "DiffBatchThread" }))
    assert(comments.send_comments({ ws_id = ws.id, target_thread_id = th.id, notify = false }))
    wait_for(function()
      return c_base.confirmation == "pending" and c_mod.confirmation == "pending"
    end, 5000, "waiting for replies to Base and Modified diff comments")
    helpers.assert_eq(c_base.messages[2].text, "Confirmed Base side quote.")
    helpers.assert_eq(c_mod.messages[2].text, "Confirmed Modified side quote.")
  end)
end)

suite.test(
  "Comment Dock CR opens narrow :PideReview focused on matching Base or Modified side",
  function()
    with_workspace("review-dock-cr", function(ws, repo)
      local comments = require("pide.comments")
      local review = require("pide.review")

      local head_sha = git(repo, "rev-parse", "HEAD")
      vim.fn.writefile(
        { "local a = 1", "local b = 222", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      local c_base = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        source_type = "diff",
        side = "base",
        base_ref = head_sha,
        start_line = 2,
        end_line = 2,
        text = "Base note",
      }))
      local c_mod = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        source_type = "diff",
        side = "modified",
        base_ref = head_sha,
        start_line = 2,
        end_line = 2,
        text = "Mod note",
      }))

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/helper.lua"))
      local helper_buf = vim.api.nvim_get_current_buf()
      review.set_columns_override(90)
      local dock_st = assert(comments.open_dock())
      vim.api.nvim_set_current_win(dock_st.win)
      local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
      vim.api.nvim_feedkeys(cr, "tx", false)

      local rev = assert(review.current())
      helpers.assert_eq({ rev.layout, rev.narrow_side }, { "narrow", "base" })
      local vf1 = assert(comments.current_float())
      helpers.assert_eq({ vf1.comment_id, vf1.origin_win }, { c_base.id, rev.base_win })

      vf1.close({ restore_focus = false })
      vim.api.nvim_set_current_win(dock_st.win)
      vim.api.nvim_feedkeys("j" .. cr, "tx", false)
      rev = assert(review.current())
      helpers.assert_eq({ rev.layout, rev.narrow_side }, { "narrow", "modified" })
      local vf2 = assert(comments.current_float())
      helpers.assert_eq({ vf2.comment_id, vf2.origin_win }, { c_mod.id, rev.mod_win })
      vf2.close({ restore_focus = true })

      review.close()
      helpers.assert_eq(comments.is_dock_open(), true)
      helpers.assert_eq(vim.api.nvim_get_current_buf(), helper_buf)
    end)
  end
)

suite.test(
  "uncommitted :PideReview displays untracked new file and deleted tracked file",
  function()
    with_workspace("review-untracked-del", function(_, repo)
      local review = require("pide.review")

      vim.fn.writefile({ "local fresh = true", "return fresh" }, repo .. "/brand_new.lua")
      vim.fn.delete(repo .. "/helper.lua")

      local st = assert(review.open())
      helpers.assert_eq(st.layout, "wide")
      helpers.assert_eq(#st.files, 2)
      helpers.assert_eq(st.files[1], { path = "brand_new.lua", status = "?" })
      helpers.assert_eq(st.files[2], { path = "helper.lua", status = "D" })
      helpers.assert_eq(vim.api.nvim_buf_get_lines(st.base_buf, 0, -1, false)[1], "")
      helpers.assert_eq(
        vim.api.nvim_buf_get_lines(st.mod_buf, 0, 1, false)[1],
        "local fresh = true"
      )

      review.next_file()
      st = assert(review.current())
      helpers.assert_eq(st.files[st.file_idx].path, "helper.lua")
      helpers.assert_eq(vim.api.nvim_buf_get_lines(st.base_buf, 0, 1, false)[1], "local M = {}")
      helpers.assert_eq({ vim.bo[st.mod_buf].buftype, vim.bo[st.mod_buf].modifiable }, {
        "nofile",
        false,
      })
      review.close()
    end)
  end
)

suite.test("live Dock toggle at 80 cols collapses review to narrow and expands to wide", function()
  with_workspace("review-dock-80", function(_, repo)
    local comments = require("pide.comments")
    local review = require("pide.review")

    vim.fn.writefile({ "local fresh = true", "return fresh" }, repo .. "/brand_new.lua")
    local st = assert(review.open())
    helpers.assert_eq(st.layout, "wide")

    local dock_st = assert(comments.open_dock())
    helpers.assert_eq(review.current().layout, "narrow")
    helpers.assert_eq(vim.api.nvim_get_current_win(), dock_st.win)

    comments.close_dock()
    helpers.assert_eq(review.current().layout, "wide")
    review.close()
  end)
end)

suite.test(
  "tabline switch tears down :PideReview and closing re-entered diff restores Thread",
  function()
    with_workspace("review-tabline", function(ws, repo)
      local review = require("pide.review")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      vim.fn.writefile({ "local fresh = true", "return fresh" }, repo .. "/brand_new.lua")
      local th = assert(thread.create({ ws_id = ws.id, title = "ReviewOriginThread" }))
      assert(ui.open_thread(th.id))
      assert(ui.current_thread_windows() ~= nil)
      assert(review.open())

      local thread_tab_idx, diff_tab_idx
      for i, t in ipairs(ui.list_tabs(ws.id)) do
        if t.kind == "thread" and t.thread_id == th.id then
          thread_tab_idx = i
        elseif t.kind == "diff" and t.id == "review" then
          diff_tab_idx = i
        end
      end
      assert(thread_tab_idx ~= nil)
      assert(diff_tab_idx ~= nil)

      assert(ui.activate_tab(thread_tab_idx, ws.id))
      helpers.assert_eq(review.current(), nil)
      assert(ui.current_thread_windows() ~= nil)

      assert(ui.activate_tab(diff_tab_idx, ws.id))
      assert(review.current() ~= nil)
      review.close()
      helpers.assert_eq(review.current(), nil)
      local restored_tw = assert(ui.current_thread_windows())
      helpers.assert_eq(restored_tw.thread_id, th.id)
    end)
  end
)

suite.test("Dock CR opens Base comment pinned to older SHA on clean worktree", function()
  with_workspace("review-clean-old-base", function(ws, repo)
    local comments = require("pide.comments")
    local review = require("pide.review")

    local head_a = git(repo, "rev-parse", "HEAD")
    local c_old = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      source_type = "diff",
      side = "base",
      base_ref = head_a,
      start_line = 2,
      end_line = 2,
      text = "Pinned to older commit SHA",
    }))
    vim.fn.writefile(
      { "local a = 1", "local b = 999", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    git(repo, "add", "app.lua")
    git(repo, "commit", "-m", "advance HEAD")
    helpers.assert_eq(git(repo, "status", "--porcelain"), "")

    local dock = assert(comments.open_dock())
    vim.api.nvim_set_current_win(dock.win)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "tx", false)

    local rev = assert(review.current())
    helpers.assert_eq(rev.files[rev.file_idx].path, "app.lua")
    helpers.assert_eq(vim.b[rev.base_buf].pide_diff_base_ref, head_a)
    helpers.assert_eq(vim.api.nvim_buf_get_lines(rev.base_buf, 1, 2, false)[1], "local b = 2")
    local vf = assert(comments.current_float())
    helpers.assert_eq({ vf.mode, vf.comment_id }, { "view", c_old.id })
    vf.close({ restore_focus = true })
    review.close()
  end)
end)

suite.test("stacking leader-at Tree over :PideReview suspends and restores Diff cleanly", function()
  with_workspace("review-stack-tree", function(ws, repo)
    local keys = require("pide.keys")
    local review = require("pide.review")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.fn.writefile(
      { "local a = 1", "local b = 200", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    vim.fn.writefile(
      { "local M = {}", "function M.double(x)", "  return x * 3", "end", "return M" },
      repo .. "/helper.lua"
    )
    assert(thread.create({ ws_id = ws.id, title = "StackThread" }))

    vim.o.diffopt = "internal,filler,closeoff"
    review.set_columns_override(140)
    local st = assert(review.open({ file = "helper.lua", side = "base", line = 3 }))
    helpers.assert_eq({ st.layout, vim.api.nvim_get_current_win() }, { "wide", st.base_win })
    helpers.assert_contains(vim.o.diffopt, "inline:char")

    keys.arm_leader_seq()
    keys.dispatch_key("t")
    helpers.assert_eq({ review.current(), vim.o.diffopt, ui.view_stack_depth() }, {
      nil,
      "internal,filler,closeoff",
      2,
    })

    vim.api.nvim_feedkeys("q", "tx", false)
    helpers.assert_eq({ ui.current_thread_tree(), ui.view_stack_depth() }, { nil, 1 })
    local resumed = assert(review.current())
    helpers.assert_eq({ resumed.layout, resumed.files[resumed.file_idx].path }, {
      "wide",
      "helper.lua",
    })
    helpers.assert_eq({ vim.wo[resumed.base_win].diff, vim.wo[resumed.mod_win].diff }, {
      true,
      true,
    })
    helpers.assert_eq(vim.api.nvim_get_current_win(), resumed.base_win)
    helpers.assert_eq(vim.api.nvim_win_get_cursor(resumed.base_win)[1], 3)

    review.close()
    helpers.assert_eq({ review.current(), ui.view_stack_depth() }, { nil, 0 })
    helpers.assert_eq(vim.o.diffopt, "internal,filler,closeoff")
  end)
end)

suite.test("background-tab buffer_guard refresh defers update without stealing focus", function()
  with_workspace("review-bg-refresh", function(ws1, repo1, run_dir)
    local review = require("pide.review")
    local workspace = require("pide.workspace")
    local wt_base = run_dir .. "/review-bg-wt"
    vim.fn.mkdir(wt_base, "p")

    vim.cmd("edit " .. vim.fn.fnameescape(repo1 .. "/app.lua"))
    local tab1 = vim.api.nvim_get_current_tabpage()
    local win1 = vim.api.nvim_get_current_win()

    local ws2 = assert(workspace.create_managed({
      source_root = ws1.root,
      name = "ws-bg",
      branch = "feat/ws-bg",
      worktree_base = wt_base,
      silent = true,
    }))
    assert(workspace.switch(ws2.id))
    local tab2 = vim.api.nvim_get_current_tabpage()

    vim.fn.writefile(
      { "local a = 1", "local b = 55", "local c = 3", "return a + b + c" },
      ws2.root .. "/app.lua"
    )
    vim.o.diffopt = "internal,filler,closeoff"
    review.set_columns_override(140)
    assert(review.open({ file = "app.lua" }))

    vim.api.nvim_set_current_tabpage(tab1)
    vim.fn.writefile({ "local added = true" }, ws2.root .. "/bg_new.lua")
    workspace.refresh_external_changes(ws2.root, { silent = true })

    helpers.assert_eq({ vim.api.nvim_get_current_tabpage(), vim.api.nvim_get_current_win() }, {
      tab1,
      win1,
    })
    helpers.assert_eq(review.current(tab2).needs_refresh, true)

    vim.api.nvim_set_current_tabpage(tab2)
    local st2 = assert(review.current(tab2))
    helpers.assert_eq(st2.needs_refresh, false)
    local found = false
    for _, entry in ipairs(st2.files) do
      if entry.path == "bg_new.lua" then
        found = true
      end
    end
    helpers.assert_eq(found, true)

    vim.cmd("tabclose")
    helpers.assert_eq(vim.api.nvim_tabpage_is_valid(tab2), false)
    helpers.assert_eq(review.current(tab2), nil)
    helpers.assert_eq(review.close(tab2), false)
    helpers.assert_eq(vim.o.diffopt, "internal,filler,closeoff")
  end)
end)

suite.test(
  "verified finding shares frozen anchor across Finding, comment, jump, and task package",
  function()
    with_workspace("review-verified-anchor", function(ws, repo)
      local review = require("pide.review")
      local thread = require("pide.thread")

      local sha_a = git(repo, "rev-parse", "HEAD")
      vim.fn.writefile(
        { "local a = 1", "local b = 42 -- bug_in_B", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      git(repo, "add", "app.lua")
      git(repo, "commit", "-m", "commit B")
      local sha_b = git(repo, "rev-parse", "HEAD")

      vim.fn.writefile(
        { "local a = 1", "local b = 2 -- fixed_in_C", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      git(repo, "add", "app.lua")
      git(repo, "commit", "-m", "commit C")

      local th = assert(thread.create({ ws_id = ws.id, title = "AnchorThread" }))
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
          range = { start_line = 2, end_line = 2 },
          summary = "Bug in frozen B",
          evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 42 -- bug_in_B" },
        },
      }, { ws_id = ws.id }))
      local finding, c_finding = assert(landed.findings[1]), assert(landed.comments[1])

      helpers.assert_eq(
        { finding.file, finding.side, finding.range, finding.base_ref, finding.target_ref },
        { "app.lua", "modified", { start_line = 2, end_line = 2 }, sha_a, sha_b }
      )
      helpers.assert_eq(
        { c_finding.file, c_finding.range, c_finding.target_ref, c_finding.quote },
        { "app.lua", finding.range, sha_b, "local b = 42 -- bug_in_B" }
      )

      review.set_columns_override(140)
      local jumped = assert(review.open_for_comment(c_finding))
      local snap = assert(review.current())
      helpers.assert_eq({ snap.base_ref, snap.head_ref }, { sha_a, sha_b })
      helpers.assert_eq({ jumped.win, jumped.buf }, { snap.mod_win, snap.mod_buf })
      helpers.assert_eq(vim.api.nvim_win_get_cursor(jumped.win)[1], 2)
      helpers.assert_eq(
        vim.api.nvim_buf_get_lines(snap.mod_buf, 1, 2, false)[1],
        "local b = 42 -- bug_in_B"
      )
      review.close()

      local sub_opts =
        assert(review.build_finding_subagent_opts(ws.id, rev_run.review_run_id, finding.finding_id))
      helpers.assert_eq(
        { sub_opts.source.file, sub_opts.source.base_ref, sub_opts.source.target_ref },
        { "app.lua", sha_a, sha_b }
      )
      helpers.assert_contains(sub_opts.task.instructions, "Location: app.lua:2 (side=modified)")
      helpers.assert_contains(sub_opts.task.instructions, sha_b)
    end)
  end
)

suite.test(
  "verified finding stays anchored on frozen ref while live user comment relocates",
  function()
    with_workspace("review-verified-relocate", function(ws, repo)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")

      local sha_a = git(repo, "rev-parse", "HEAD")
      vim.fn.writefile(
        { "local a = 1", "local b = 42 -- bug_in_B", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      git(repo, "add", "app.lua")
      git(repo, "commit", "-m", "commit B")
      local sha_b = git(repo, "rev-parse", "HEAD")

      vim.fn.writefile(
        { "local a = 1", "local b = 2 -- fixed_in_C", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      git(repo, "add", "app.lua")
      git(repo, "commit", "-m", "commit C")

      local th = assert(thread.create({ ws_id = ws.id, title = "RelocateThread" }))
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
          range = { start_line = 2, end_line = 2 },
          summary = "Bug in frozen B",
          evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 42 -- bug_in_B" },
        },
      }, { ws_id = ws.id }))
      local c_finding = assert(landed.comments[1])
      local c_user = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "Normal live user comment",
      }))

      vim.fn.writefile({
        "-- shifted header 1",
        "-- shifted header 2",
        "local a = 1",
        "local b = 2 -- fixed_in_C",
        "local c = 3",
        "return a + b + c",
      }, repo .. "/app.lua")
      comments.relocate_workspace(ws.id)

      helpers.assert_eq({ c_user.anchor, c_user.range.start_line }, { "moved", 4 })
      helpers.assert_eq({ c_finding.anchor, c_finding.range.start_line }, { "anchored", 2 })
    end)
  end
)

suite.test(
  "uncommitted finding pins target_ref to frozen snapshot across post-snapshot edits",
  function()
    with_workspace("review-wip-anchor", function(ws, repo)
      local review = require("pide.review")
      local thread = require("pide.thread")

      vim.fn.writefile({
        "-- shifted header 1",
        "-- shifted header 2",
        "local a = 1",
        "local b = 2 -- wip_snap_line",
        "local c = 3",
        "return a + b + c",
      }, repo .. "/app.lua")

      local th = assert(thread.create({ ws_id = ws.id, title = "WipAnchorThread" }))
      local wip_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
        scope = { kind = "uncommitted" },
      }))
      local wip_snap = assert(wip_run.snapshot_sha)

      vim.fn.writefile({ "-- completely rewritten WIP after snapshot" }, repo .. "/app.lua")

      local wip_landed = assert(review.land_findings(wip_run.review_run_id, {
        {
          axis = "standards",
          severity = "should_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 4, end_line = 4 },
          summary = "Frozen WIP finding",
          evidence = {
            kind = "file_line",
            ref = "app.lua:4",
            text = "local b = 2 -- wip_snap_line",
          },
        },
      }, { ws_id = ws.id }))
      local wip_c = assert(wip_landed.comments[1])
      helpers.assert_eq({ wip_c.target_ref, wip_c.head_ref }, { wip_snap, wip_snap })
      helpers.assert_eq(wip_c.quote, "local b = 2 -- wip_snap_line")

      review.set_columns_override(140)
      local wip_jump = assert(review.open_for_comment(wip_c))
      helpers.assert_eq(
        vim.api.nvim_buf_get_lines(wip_jump.buf, 3, 4, false)[1],
        "local b = 2 -- wip_snap_line"
      )
      review.close()
    end)
  end
)

suite.run()
