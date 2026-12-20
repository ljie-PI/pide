local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local git = helpers.git
local wait_for = helpers.wait_for

local function with_workspace(prefix, rules, fn)
  if type(rules) == "function" then
    fn = rules
    rules = nil
  end
  helpers.with_workspace({
    prefix = prefix or "review",
    reply_rules = rules,
  }, function(ctx)
    ctx.on_cleanup("clear columns override", function()
      require("pide.review").set_columns_override(nil)
    end)
    fn(ctx.ws, ctx.repo, ctx.run_dir)
  end)
end

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test(
  "boundary 1: line offset shifts single/multi-line comments across moves & updates extmarks",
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

      -- Move 1: insert 2 lines at top -> L2 -> L4, L3-L4 -> L5-L6.
      vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "-- header 1", "-- header 2" })
      comments.relocate_file(ws.id, "app.lua")

      assert(c_single.anchor == "moved")
      assert(c_single.range.start_line == 4 and c_single.range.end_line == 4)
      assert(vim.deep_equal(c_single.snapshot, snap_single), "snapshot must remain immutable")
      assert(c_single.basis:find("-- header 1", 1, true) ~= nil, "basis must update after move")

      assert(c_multi.anchor == "moved")
      assert(c_multi.range.start_line == 5 and c_multi.range.end_line == 6)
      assert(vim.deep_equal(c_multi.snapshot, snap_multi), "snapshot must remain immutable")

      -- Dismissed comment must never be relocated.
      assert(c_dismissed.range.start_line == 1 and c_dismissed.anchor == "anchored")

      -- Verify extmarks moved to rows 3 (L4) and 4..5 (L5..L6).
      local marks = comments.get_anchor_extmarks(buf)
      assert(#marks == 2, "expected 2 active extmarks")
      assert(marks[1][2] == 3 and marks[1][4].end_row == 3)
      assert(marks[2][2] == 4 and marks[2][4].end_row == 5)

      -- Move 2 (proves basis tracks post-move range rather than diverging snapshot.range):
      -- delete 1 line at top -> L4 -> L3, L5-L6 -> L4-L5.
      vim.api.nvim_buf_set_lines(buf, 0, 1, false, {})
      comments.relocate_file(ws.id, "app.lua")
      assert(c_single.anchor == "moved")
      assert(c_single.range.start_line == 3 and c_single.range.end_line == 3)
      assert(c_multi.anchor == "moved")
      assert(c_multi.range.start_line == 4 and c_multi.range.end_line == 5)
      assert(vim.deep_equal(c_single.snapshot, snap_single))

      -- Append line below range -> range stays L3 / L4-L5, basis updates, stays moved.
      vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "-- trailing footer" })
      comments.relocate_file(ws.id, "app.lua")
      assert(c_single.range.start_line == 3 and c_single.anchor == "moved")
      assert(c_single.basis:find("-- trailing footer", 1, true) ~= nil)

      -- Insert line INSIDE multi-line range (between L4 and L5) -> Stage 1 overlaps -> outdated.
      vim.api.nvim_buf_set_lines(buf, 4, 4, false, { "-- inserted inside range" })
      comments.relocate_file(ws.id, "app.lua")
      assert(c_multi.anchor == "outdated", "insertion inside multi-line quote must mark outdated")
      assert(vim.deep_equal(c_multi.snapshot, snap_multi))

      vim.api.nvim_buf_set_lines(buf, 0, 1, false, {})
      comments.relocate_file(ws.id, "app.lua")
      assert(c_single.range.start_line == 2 and c_single.anchor == "anchored")
    end)
  end
)

test(
  "boundary 2: dirty [+] buffer beats disk and pre-send relocates without overwriting edits",
  function()
    with_workspace("reloc-dirty", {
      rules = {
        {
          contains = "app.lua:L6",
          reply = "[C-1] Saw shifted line L6 from dirty buffer.",
        },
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
      assert(c1.range.start_line == 3 and c1.anchor == "anchored")

      -- Edit in memory WITHOUT saving to disk ([+] dirty buffer).
      vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "-- dirty 1", "-- dirty 2", "-- dirty 3" })
      assert(vim.bo[buf].modified == true)
      assert(#vim.fn.readfile(repo .. "/app.lua") == 4, "disk file must still have old 4 lines")

      -- Dispatch before debounce expires: pre-send hook must relocate from memory.
      local th = assert(thread.create({ ws_id = ws.id, title = "DirtyThread" }))
      local sent, send_err = comments.send_comments({
        ws_id = ws.id,
        target_thread_id = th.id,
        notify = false,
      })
      assert(sent ~= nil, tostring(send_err))

      assert(c1.range.start_line == 6 and c1.range.end_line == 6)
      assert(c1.anchor == "moved")
      assert(c1.snapshot.range.start_line == 3)
      assert(vim.bo[buf].modified == true, "send_comments must never clear or overwrite [+] edits")
      assert(vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == "-- dirty 1")

      wait_for(function()
        return c1.confirmation == "pending" and #c1.messages == 2
      end, 5000, "waiting for mock Pi reply confirming L6 prompt")
      assert(c1.messages[2].text == "Saw shifted line L6 from dirty buffer.")
    end)
  end
)

test(
  "boundary 3: Base side comments anchor to fixed SHA and never drift; Modified relocates normally",
  function()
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
      assert(c_base.base_ref == head_a and c_mod.base_ref == head_a)

      -- Rewrite worktree + advance HEAD commit so HEAD ~= head_a.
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
      local head_b = git(repo, "rev-parse", "HEAD")
      assert(head_b ~= head_a)

      comments.relocate_workspace(ws.id)
      assert(c_base.anchor == "anchored", "Base comment must stay anchored")
      assert(c_base.range.start_line == 2 and c_base.range.end_line == 2)
      assert(c_base.base_ref == head_a, "Base comment base_ref SHA must never drift")

      assert(c_mod.anchor == "moved", "Modified comment must relocate")
      assert(c_mod.range.start_line == 4 and c_mod.range.end_line == 4)

      -- Delete worktree file: Base still stays anchored on head_a; Modified turns outdated.
      vim.fn.delete(repo .. "/app.lua")
      comments.relocate_workspace(ws.id)
      assert(c_base.anchor == "anchored" and c_base.range.start_line == 2)
      assert(c_mod.anchor == "outdated")

      -- Pure check: Base comment with missing/literal HEAD or unreadable ref marks outdated.
      local bad_ref_res = comments.relocate_comment({
        id = "C-99",
        side = "base",
        base_ref = "HEAD",
        range = { start_line = 1, end_line = 1 },
        anchor = "anchored",
        persisted = "draft",
        basis = "a\n",
      }, { "a" })
      assert(bad_ref_res.anchor == "outdated")

      local unreadable_res = comments.relocate_comment(c_base, nil, { base_unreadable = true })
      assert(unreadable_res.anchor == "outdated")
    end)
  end
)

test("boundary 4: duplicate-quote guards without a full-text rescue stage", function()
  with_workspace("reloc-dups", function(ws, repo)
    local comments = require("pide.comments")

    vim.fn.writefile({
      "local header = 1",
      "local dup = 0",
      "local middle = 2",
      "local unique_target = 42",
      "local dup = 0",
    }, repo .. "/dup.lua")
    git(repo, "add", "dup.lua")
    git(repo, "commit", "-m", "add dup")

    local c_dup = assert(comments.create_comment({
      ws_id = ws.id,
      file = "dup.lua",
      start_line = 2,
      end_line = 2,
      text = "First dup occurrence",
    }))
    local c_unique = assert(comments.create_comment({
      ws_id = ws.id,
      file = "dup.lua",
      start_line = 4,
      end_line = 4,
      text = "Unique target line",
    }))
    local dup_snap = vim.deepcopy(c_dup.snapshot)

    -- 1) Unchanged file with duplicated lines stays anchored.
    comments.relocate_file(ws.id, "dup.lua")
    assert(c_dup.anchor == "anchored" and c_dup.range.start_line == 2)

    -- 2) Non-moving edit strictly below keeps anchored and refreshes basis.
    vim.fn.writefile({
      "local header = 1",
      "local dup = 0",
      "local middle = 2",
      "local unique_target = 42",
      "local dup = 0",
      "local tail = 99",
    }, repo .. "/dup.lua")
    comments.relocate_file(ws.id, "dup.lua")
    assert(c_dup.anchor == "anchored" and c_dup.range.start_line == 2)
    assert(c_dup.basis:find("local tail = 99", 1, true) ~= nil)

    -- 3) Moved + non-unique quote MUST become outdated (never mis-anchor via xdiff alignment!).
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
    assert(c_dup.anchor == "outdated", "moved duplicate block must conservatively mark outdated")
    assert(c_dup.range.start_line == 2, "must not guess a moved duplicate line")
    assert(vim.deep_equal(c_dup.snapshot, dup_snap))
    assert(c_unique.anchor == "moved" and c_unique.range.start_line == 5)

    -- Repeated relocation stays outdated idempotently.
    comments.relocate_file(ws.id, "dup.lua")
    assert(c_dup.anchor == "outdated" and c_dup.range.start_line == 2)

    -- 4) Stage 2 unique-quote fallback when Stage 1 diff overlaps the commented block.
    vim.fn.writefile({
      "local completely_rewritten_1 = 1",
      "local completely_rewritten_2 = 2",
      "local completely_rewritten_3 = 3",
      "local completely_rewritten_4 = 4",
      "local completely_rewritten_5 = 5",
      "local completely_rewritten_6 = 6",
      "local unique_target = 42",
    }, repo .. "/dup.lua")
    comments.relocate_file(ws.id, "dup.lua")
    assert(c_unique.anchor == "moved", "Stage 2 unique quote must relocate to L7")
    assert(c_unique.range.start_line == 7 and c_unique.range.end_line == 7)

    vim.fn.writefile({
      "local dup_val = 7",
      "local middle = 1",
      "local dup_val = 7",
    }, repo .. "/twin.lua")
    local c_twin = assert(comments.create_comment({
      ws_id = ws.id,
      file = "twin.lua",
      start_line = 1,
      end_line = 1,
      text = "Comment on L1 dup",
    }))
    vim.fn.writefile({
      "local completely_new_l1 = 999",
      "local middle = 1",
      "local dup_val = 7",
    }, repo .. "/twin.lua")
    comments.relocate_file(ws.id, "twin.lua")
    assert(c_twin.anchor == "outdated" and c_twin.range.start_line == 1)
  end)
end)

test("boundary 5: rewritten quote & deleted file mark outdated with snapshot preserved", function()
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

    -- Rewrite commented line in app.lua & delete helper.lua on disk.
    vim.api.nvim_buf_set_lines(app_buf, 1, 2, false, { "local b = 999 -- rewritten" })
    vim.fn.delete(repo .. "/helper.lua")
    comments.relocate_workspace(ws.id)

    assert(c1.anchor == "outdated")
    assert(c1.snapshot.quote == "local b = 2")
    assert(c2.anchor == "outdated")
    assert(c2.snapshot.quote == "function M.double(x)\n  return x * 2")

    -- Outdated extmark uses warning sign '!'.
    local marks = comments.get_anchor_extmarks(app_buf)
    assert(#marks == 1 and vim.trim(marks[1][4].sign_text or "") == "!")

    -- Outdated comments remain sendable and include snapshot + !outdated flag.
    assert(comments.is_sendable(c1) == true and comments.is_sendable(c2) == true)
    local prompt = comments.protocol.format_batch_prompt({ c1, c2 }, nil)
    assert(prompt:find("outdated (!outdated)", 1, true))
    assert(prompt:find("> local b = 2", 1, true))
    assert(prompt:find("> function M.double(x)", 1, true))
  end)
end)

test("boundary 6: external disk change, live TextChanged drift, and restart restore", function()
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

    -- External disk write on both open clean buffer and unloaded file.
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
    assert(#res.refreshed == 1 and res.refreshed[1].buf == app_buf)
    assert(c1.range.start_line == 4 and c1.anchor == "moved")
    assert(c2.range.start_line == 3 and c2.anchor == "moved")

    -- Debounced TextChanged in memory relocates automatically after debounce window.
    vim.api.nvim_buf_set_lines(app_buf, 0, 0, false, { "-- live typing" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = app_buf })
    wait_for(function()
      return c1.range.start_line == 5
    end, 1500, "debounced TextChanged must relocate c1 to L5")
    vim.cmd("silent! write")

    -- Restart recovery: clear in-memory comments, modify disk again, restore_workspace relocates.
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
    assert(#restored == 2)
    local rc1 = assert(comments.get(c1.id, ws.id))
    assert(rc1.range.start_line == 6 and rc1.anchor == "moved")
  end)
end)

test("live TextChanged drifts comment ranges without persisting until write", function()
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
    assert(c1.range.start_line == 3, "extmark drift must move the comment to L3 immediately")
    vim.wait(400)
    local after = helpers.read_file(repo .. "/.pide/comments.json")
    assert(before == after, "live edits must not rewrite the persisted comment snapshot")

    vim.api.nvim_buf_call(app_buf, function()
      vim.cmd("silent! write")
    end)
    local persisted = helpers.read_file(repo .. "/.pide/comments.json")
    assert(persisted ~= before, "validation on write must persist the drifted range")
    assert(c1.anchor == "moved")
  end)
end)

test(
  ":PideReview wide (>=78) & narrow (<78), diffopt, dirty [+] protection, and restore",
  function()
    with_workspace("review-layout", function(ws, repo)
      local comments = require("pide.comments")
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
      vim.api.nvim_win_set_cursor(pre_win, { 3, 0 })
      assert(vim.bo[helper_buf].modified == true)

      vim.o.diffopt = "internal,filler,closeoff"
      review.set_columns_override(140)
      ui.open_nav()
      vim.api.nvim_set_current_win(pre_win)

      vim.cmd("PideReview")
      local st = assert(review.current())
      assert(st.layout == "wide" and ui.current_nav() == nil)
      assert(vim.wo[st.base_win].diff == true and vim.wo[st.mod_win].diff == true)
      assert(
        vim.api.nvim_win_get_position(st.base_win)[2] < vim.api.nvim_win_get_position(st.mod_win)[2]
      )
      assert(vim.o.diffopt:find("indent-heuristic", 1, true) ~= nil)
      assert(vim.o.diffopt:find("inline:char", 1, true) ~= nil)

      local head_sha = git(repo, "rev-parse", "HEAD")
      assert(vim.bo[st.base_buf].modifiable == false)
      assert(
        vim.b[st.base_buf].pide_diff_side == "base"
          and vim.b[st.base_buf].pide_diff_base_ref == head_sha
      )

      local _, active_tab = ui.active_tab(ws.id)
      assert(active_tab and active_tab.kind == "diff" and active_tab.id == "review")

      vim.api.nvim_set_current_win(st.base_win)
      vim.api.nvim_feedkeys("]f", "tx", false)
      st = assert(review.current())
      assert(st.files[st.file_idx].path == "helper.lua")
      assert(st.mod_buf == helper_buf and vim.bo[helper_buf].modified == true)

      comments.open_dock()
      st = assert(review.current())
      assert(st.layout == "wide" and review.column_count() == 3)

      review.set_columns_override(120)
      vim.api.nvim_exec_autocmds("VimResized", {})
      st = assert(review.current())
      assert(st.layout == "narrow" and vim.wo[st.primary_win].diff == false)

      local before_side = st.narrow_side
      review._toggle_side()
      st = assert(review.current())
      assert(st.narrow_side ~= before_side)
      vim.cmd("PideReviewToggleSide")
      st = assert(review.current())
      assert(st.narrow_side == before_side)

      if st.narrow_side ~= "base" then
        review.toggle_side()
        st = assert(review.current())
      end
      assert(st.narrow_side == "base" and vim.api.nvim_get_current_win() == st.base_win)
      vim.api.nvim_feedkeys("q", "tx", false)

      assert(review.current() == nil and vim.o.diffopt == "internal,filler,closeoff")
      assert(comments.current_dock() == nil and ui.current_nav() ~= nil)
      assert(vim.api.nvim_get_current_buf() == helper_buf and vim.bo[helper_buf].modified == true)
      assert(vim.b[helper_buf].pide_diff_side == nil and vim.b[helper_buf].pide_diff_source == nil)
      assert(vim.api.nvim_win_get_cursor(0)[1] == 3)
    end)
  end
)

test("narrow :PideReview renders diff extmarks on modified lines", function()
  with_workspace("review-narrow-marks", function(_, repo)
    local review = require("pide.review")

    vim.fn.writefile(
      { "local a = 1", "local b = 99", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    review.set_columns_override(70)
    local st = assert(review.open({ file = "app.lua" }))
    assert(st.layout == "narrow" and #review.get_narrow_diff_extmarks(st.mod_buf) > 0)
    review.close()
  end)
end)

test("narrow->wide :PideReview resize enforces max 3 columns by closing Left Nav", function()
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
    assert(comments.open_dock() ~= nil and ui.open_nav() ~= nil)
    review.sync_layout()
    assert(review.current().layout == "narrow" and review.column_count() == 3)

    review.set_columns_override(160)
    review.sync_layout()
    assert(review.current().layout == "wide" and ui.current_nav() == nil)
    assert(review.column_count() <= 3)
    review.close()
  end)
end)

test("Diff <leader>ac Base/Modified, Dock <CR> auto-Base (narrow), and batch dispatch", function()
  with_workspace("review-dock-flow", {
    rules = {
      {
        contains = "Side: base (base_ref:",
        reply = "[C-1] Confirmed Base side quote.\n[C-2] Confirmed Modified side quote.",
      },
    },
  }, function(ws, repo)
    local comments = require("pide.comments")
    local keys = require("pide.keys")
    local review = require("pide.review")
    local thread = require("pide.thread")

    local head_sha = git(repo, "rev-parse", "HEAD")
    vim.fn.writefile(
      { "local a = 1", "local b = 222", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )

    review.set_columns_override(140)
    local st = assert(review.open({ file = "app.lua" }))
    local function add_diff_comment(win, text)
      vim.api.nvim_set_current_win(win)
      vim.api.nvim_win_set_cursor(win, { 2, 0 })
      keys.arm_leader_seq()
      keys.dispatch_key("c")
      local ed = assert(comments.current_float())
      vim.api.nvim_buf_set_lines(ed.buf, 0, -1, false, { text })
      ed.save()
      comments.close_float({ restore_focus = true })
    end

    add_diff_comment(st.base_win, "Why change old b=2?")
    local c_base = assert(comments.get("C-1", ws.id))
    assert(c_base.source_type == "diff" and c_base.side == "base" and c_base.base_ref == head_sha)
    assert(c_base.quote == "local b = 2")

    add_diff_comment(st.mod_win, "Avoid magic number 222")
    local c_mod = assert(comments.get("C-2", ws.id))
    assert(c_mod.source_type == "diff" and c_mod.side == "modified" and c_mod.base_ref == head_sha)
    assert(c_mod.quote == "local b = 222")

    review.close()
    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/helper.lua"))
    local helper_buf = vim.api.nvim_get_current_buf()

    review.set_columns_override(90)
    local dock_st = assert(comments.open_dock())
    vim.api.nvim_set_current_win(dock_st.win)
    local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
    vim.api.nvim_feedkeys(cr, "tx", false)

    local rev = assert(review.current())
    assert(rev.layout == "narrow" and rev.narrow_side == "base")
    local vf1 = assert(comments.current_float())
    assert(vf1.comment_id == c_base.id and vf1.origin_win == rev.base_win)

    vf1.close({ restore_focus = false })
    vim.api.nvim_set_current_win(dock_st.win)
    vim.api.nvim_feedkeys("j" .. cr, "tx", false)
    rev = assert(review.current())
    assert(rev.layout == "narrow" and rev.narrow_side == "modified")
    local vf2 = assert(comments.current_float())
    assert(vf2.comment_id == c_mod.id and vf2.origin_win == rev.mod_win)
    vf2.close({ restore_focus = true })

    review.close()
    assert(comments.is_dock_open() == true and vim.api.nvim_get_current_buf() == helper_buf)

    local prompt = comments.protocol.format_batch_prompt({ c_base, c_mod }, nil)
    assert(prompt:find("Side: base (base_ref: " .. head_sha .. ")", 1, true) ~= nil)
    assert(prompt:find("Side: modified (base_ref: " .. head_sha .. ")", 1, true) ~= nil)

    local th = assert(thread.create({ ws_id = ws.id, title = "DiffBatchThread" }))
    assert(comments.send_comments({ ws_id = ws.id, target_thread_id = th.id, notify = false }))
    wait_for(function()
      return c_base.confirmation == "pending" and c_mod.confirmation == "pending"
    end, 5000, "waiting for replies to Base and Modified diff comments")
    assert(c_base.messages[2].text == "Confirmed Base side quote.")
    assert(c_mod.messages[2].text == "Confirmed Modified side quote.")
  end)
end)

test(
  ":PideReview Thread restore, tabline re-entry, untracked/deleted files, live Dock resize",
  function()
    with_workspace("review-edge-cases", function(ws, repo)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      -- 1) Untracked new file + deleted tracked file in uncommitted diff.
      vim.fn.writefile({ "local fresh = true", "return fresh" }, repo .. "/brand_new.lua")
      vim.fn.delete(repo .. "/helper.lua")

      -- Start from a Thread dual-pane view so we verify pop_view restores Thread layout cleanly.
      local th = assert(thread.create({ ws_id = ws.id, title = "ReviewOriginThread" }))
      assert(ui.open_thread(th.id))
      assert(ui.current_thread_windows() ~= nil)

      -- Native 80 cols (no override): Dock closed -> 80 >= 78 -> Wide!
      local st = assert(review.open())
      assert(st.layout == "wide")
      assert(#st.files == 2)
      assert(st.files[1].path == "brand_new.lua" and st.files[1].status == "?")
      assert(st.files[2].path == "helper.lua" and st.files[2].status == "D")
      assert(vim.api.nvim_buf_get_lines(st.base_buf, 0, -1, false)[1] == "")
      assert(vim.api.nvim_buf_get_lines(st.mod_buf, 0, 1, false)[1] == "local fresh = true")

      -- Navigate to deleted file: Base has committed lines, Modified is read-only scratch.
      review.next_file()
      st = assert(review.current())
      assert(st.files[st.file_idx].path == "helper.lua")
      assert(vim.api.nvim_buf_get_lines(st.base_buf, 0, 1, false)[1] == "local M = {}")
      assert(vim.bo[st.mod_buf].buftype == "nofile" and vim.bo[st.mod_buf].modifiable == false)

      -- Live Dock toggle at native 80 cols: opening Dock shrinks effective width < 78 -> narrow
      -- while preserving focus in Dock; closing Dock expands back to wide!
      local dock_st = assert(comments.open_dock())
      st = assert(review.current())
      assert(st.layout == "narrow", "opening Dock at 80 cols must auto-collapse review to narrow")
      assert(vim.api.nvim_get_current_win() == dock_st.win, "opening Dock must keep Dock focus")
      comments.close_dock()
      st = assert(review.current())
      assert(st.layout == "wide", "closing Dock at 80 cols must auto-expand review back to wide")

      -- Switching away via tabline tears down Review cleanly; re-activating diff tab re-opens it.
      local tabs = ui.list_tabs(ws.id)
      local thread_tab_idx, diff_tab_idx
      for i, t in ipairs(tabs) do
        if t.kind == "thread" and t.thread_id == th.id then
          thread_tab_idx = i
        elseif t.kind == "diff" and t.id == "review" then
          diff_tab_idx = i
        end
      end
      assert(thread_tab_idx and diff_tab_idx)
      assert(ui.activate_tab(thread_tab_idx, ws.id))
      assert(review.current() == nil)
      assert(ui.current_thread_windows() ~= nil)

      -- Re-enter Review via tabline Diff tab, then exit via review.close() -> restores Thread!
      assert(ui.activate_tab(diff_tab_idx, ws.id))
      assert(review.current() ~= nil)
      review.close()
      assert(review.current() == nil)
      local restored_tw = assert(ui.current_thread_windows(), "closing review must restore Thread")
      assert(restored_tw.thread_id == th.id)

      -- 2) Dock <CR> on Base comment pinned to older SHA works even on a 100% clean worktree!
      local head_a = git(repo, "rev-parse", "HEAD")
      local c_old_base = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        source_type = "diff",
        side = "base",
        base_ref = head_a,
        start_line = 2,
        end_line = 2,
        text = "Pinned to older commit SHA",
      }))
      vim.fn.delete(repo .. "/brand_new.lua")
      git(repo, "checkout", "--", "helper.lua")
      vim.fn.writefile(
        { "local a = 1", "local b = 999", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      git(repo, "add", "app.lua")
      git(repo, "commit", "-m", "advance HEAD")
      assert(git(repo, "status", "--porcelain") == "", "worktree must be completely clean")

      local dock2 = assert(comments.open_dock())
      vim.api.nvim_set_current_win(dock2.win)
      local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
      vim.api.nvim_feedkeys(cr, "tx", false)

      local rev2 =
        assert(review.current(), "Dock <CR> on Base comment must open even on clean tree")
      assert(rev2.files[rev2.file_idx].path == "app.lua")
      assert(vim.b[rev2.base_buf].pide_diff_base_ref == head_a)
      assert(
        vim.api.nvim_buf_get_lines(rev2.base_buf, 1, 2, false)[1] == "local b = 2",
        "Base buffer must load pinned base_ref SHA rather than newer HEAD"
      )
      local vf = assert(comments.current_float())
      assert(vf.mode == "view" and vf.comment_id == c_old_base.id)
      vf.close({ restore_focus = true })
      review.close()
    end)
  end
)

test("stacking <leader>at Tree over :PideReview suspends and restores Diff cleanly", function()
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
    assert(st.layout == "wide" and vim.api.nvim_get_current_win() == st.base_win)
    assert(vim.o.diffopt:find("inline:char", 1, true) ~= nil)
    assert(ui.view_stack_depth() == 1)

    keys.arm_leader_seq()
    keys.dispatch_key("t")
    assert(ui.current_thread_tree() ~= nil and review.current() == nil)
    assert(vim.o.diffopt == "internal,filler,closeoff")
    assert(ui.view_stack_depth() == 2)

    vim.api.nvim_feedkeys("q", "tx", false)
    assert(ui.current_thread_tree() == nil and ui.view_stack_depth() == 1)
    local resumed = assert(review.current())
    assert(resumed.layout == "wide" and resumed.files[resumed.file_idx].path == "helper.lua")
    assert(vim.wo[resumed.base_win].diff == true and vim.wo[resumed.mod_win].diff == true)
    assert(vim.o.diffopt:find("inline:char", 1, true) ~= nil)
    assert(vim.api.nvim_get_current_win() == resumed.base_win)
    assert(vim.api.nvim_win_get_cursor(resumed.base_win)[1] == 3)

    review.close()
    assert(review.current() == nil and ui.view_stack_depth() == 0)
    assert(vim.o.diffopt == "internal,filler,closeoff")
  end)
end)

test("background-tab buffer_guard refresh never steals Tab 1 focus", function()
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
    assert(tab2 ~= tab1)

    vim.fn.writefile(
      { "local a = 1", "local b = 55", "local c = 3", "return a + b + c" },
      ws2.root .. "/app.lua"
    )
    vim.o.diffopt = "internal,filler,closeoff"
    review.set_columns_override(140)
    local st2 = assert(review.open({ file = "app.lua" }))
    assert(st2.tab == tab2)
    assert(vim.o.diffopt:find("inline:char", 1, true) ~= nil)

    -- Return focus to Tab 1 and trigger an external refresh on Tab 2's workspace.
    vim.api.nvim_set_current_tabpage(tab1)
    assert(vim.api.nvim_get_current_tabpage() == tab1)
    vim.fn.writefile({ "local added = true" }, ws2.root .. "/bg_new.lua")
    workspace.refresh_external_changes(ws2.root, { silent = true })

    assert(
      vim.api.nvim_get_current_tabpage() == tab1 and vim.api.nvim_get_current_win() == win1,
      "background tab review refresh must never yank focus from Tab 1"
    )
    assert(review.current(tab2).needs_refresh == true)

    -- Switching to Tab 2 flushes deferred refresh cleanly.
    vim.api.nvim_set_current_tabpage(tab2)
    st2 = assert(review.current(tab2))
    assert(st2.needs_refresh == false)
    local found = false
    for _, entry in ipairs(st2.files) do
      if entry.path == "bg_new.lua" then
        found = true
        break
      end
    end
    assert(found, "entering Tab 2 must flush deferred external refresh")

    -- Closing Tab 2 via :tabclose cleans up closed-tab Review session and restores diffopt.
    vim.cmd("tabclose")
    assert(not vim.api.nvim_tabpage_is_valid(tab2), "tab2 must be closed")
    assert(review.current(tab2) == nil, "tab_session.on_tab_closed must clear closed tab Review")
    assert(review.close(tab2) == false, "closed tab must have no lingering active Review session")
    assert(
      vim.o.diffopt == "internal,filler,closeoff",
      "closing tabpage hosting Review must restore global diffopt"
    )
  end)
end)

test(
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

      vim.fn.writefile({
        "local a = 1",
        "local b = 2 -- fixed_in_C",
        "local c = 3",
        "return a + b + c",
      }, repo .. "/app.lua")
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
      local finding = assert(landed.findings[1])
      local c_finding = assert(landed.comments[1])

      assert(finding.file == "app.lua" and c_finding.file == "app.lua")
      assert(finding.side == "modified" and c_finding.side == "modified")
      assert(vim.deep_equal(finding.range, { start_line = 2, end_line = 2 }))
      assert(vim.deep_equal(c_finding.range, finding.range))
      assert(finding.base_ref == sha_a and c_finding.base_ref == sha_a)
      assert(finding.target_ref == sha_b and c_finding.target_ref == sha_b)
      assert(finding.head_ref == sha_b and c_finding.head_ref == sha_b)
      assert(c_finding.quote == "local b = 42 -- bug_in_B")

      review.set_columns_override(140)
      local jumped, jump_err = review.open_for_comment(c_finding)
      assert(jumped ~= nil, tostring(jump_err))
      local snap = assert(review.current())
      assert(snap.base_ref == sha_a and snap.head_ref == sha_b)
      assert(jumped.win == snap.mod_win and jumped.buf == snap.mod_buf)
      assert(vim.api.nvim_win_get_cursor(jumped.win)[1] == 2)
      assert(vim.api.nvim_buf_get_lines(snap.base_buf, 1, 2, false)[1] == "local b = 2")
      assert(vim.api.nvim_buf_get_lines(snap.mod_buf, 1, 2, false)[1] == "local b = 42 -- bug_in_B")
      review.close()

      local sub_opts =
        assert(review.build_finding_subagent_opts(ws.id, rev_run.review_run_id, finding.finding_id))
      assert(sub_opts.source.file == finding.file and sub_opts.source.side == finding.side)
      assert(vim.deep_equal(sub_opts.source.range, finding.range))
      assert(sub_opts.source.base_ref == sha_a and sub_opts.source.target_ref == sha_b)
      assert(sub_opts.source.head_ref == sha_b)
      assert(sub_opts.task.instructions:find("Location: app.lua:2 (side=modified)", 1, true))
      assert(sub_opts.task.instructions:find(sha_b, 1, true))
    end)
  end
)

test("verified finding stays anchored on frozen ref while live user comment relocates", function()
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

    vim.fn.writefile({
      "local a = 1",
      "local b = 2 -- fixed_in_C",
      "local c = 3",
      "return a + b + c",
    }, repo .. "/app.lua")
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
    assert(c_user.quote == "local b = 2 -- fixed_in_C")

    vim.fn.writefile({
      "-- shifted header 1",
      "-- shifted header 2",
      "local a = 1",
      "local b = 2 -- fixed_in_C",
      "local c = 3",
      "return a + b + c",
    }, repo .. "/app.lua")
    comments.relocate_workspace(ws.id)

    assert(c_user.anchor == "moved" and c_user.range.start_line == 4)
    assert(c_finding.anchor == "anchored" and c_finding.range.start_line == 2)
  end)
end)

test("uncommitted finding pins target_ref to frozen snapshot across post-snapshot edits", function()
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
        evidence = { kind = "file_line", ref = "app.lua:4", text = "local b = 2 -- wip_snap_line" },
      },
    }, { ws_id = ws.id }))
    local wip_c = assert(wip_landed.comments[1])
    assert(wip_c.target_ref == wip_snap and wip_c.head_ref == wip_snap)
    assert(wip_c.quote == "local b = 2 -- wip_snap_line")

    review.set_columns_override(140)
    local wip_jump = assert(review.open_for_comment(wip_c))
    assert(
      vim.api.nvim_buf_get_lines(wip_jump.buf, 3, 4, false)[1] == "local b = 2 -- wip_snap_line"
    )
    review.close()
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

print(string.format("review & relocate tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
