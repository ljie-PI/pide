local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local uv = vim.uv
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
      local anchors = require("pide.comment_anchors")
      local comments = require("pide.comments")
      local relocate = require("pide.comment_relocate")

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
      relocate.relocate_file(ws.id, "app.lua")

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
      local marks = anchors.get_extmarks(buf)
      assert(#marks == 2, "expected 2 active extmarks")
      assert(marks[1][2] == 3 and marks[1][4].end_row == 3)
      assert(marks[2][2] == 4 and marks[2][4].end_row == 5)

      -- Move 2 (proves ADR-0003 basis tracks post-move range rather than diverging snapshot.range):
      -- delete 1 line at top -> L4 -> L3, L5-L6 -> L4-L5.
      vim.api.nvim_buf_set_lines(buf, 0, 1, false, {})
      relocate.relocate_file(ws.id, "app.lua")
      assert(c_single.anchor == "moved")
      assert(c_single.range.start_line == 3 and c_single.range.end_line == 3)
      assert(c_multi.anchor == "moved")
      assert(c_multi.range.start_line == 4 and c_multi.range.end_line == 5)
      assert(vim.deep_equal(c_single.snapshot, snap_single))

      -- Append line below range -> range stays L3 / L4-L5, basis updates, stays moved.
      vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "-- trailing footer" })
      relocate.relocate_file(ws.id, "app.lua")
      assert(c_single.range.start_line == 3 and c_single.anchor == "moved")
      assert(c_single.basis:find("-- trailing footer", 1, true) ~= nil)

      -- Insert line INSIDE multi-line range (between L4 and L5) -> Stage 1 overlaps -> outdated.
      vim.api.nvim_buf_set_lines(buf, 4, 4, false, { "-- inserted inside range" })
      relocate.relocate_file(ws.id, "app.lua")
      assert(c_multi.anchor == "outdated", "insertion inside multi-line quote must mark outdated")
      assert(vim.deep_equal(c_multi.snapshot, snap_multi))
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
      local dispatch = require("pide.comment_dispatch")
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
      local sent, send_err = dispatch.send_comments({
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
      local relocate = require("pide.comment_relocate")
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

      relocate.relocate_workspace(ws.id)
      assert(c_base.anchor == "anchored", "Base comment must stay anchored")
      assert(c_base.range.start_line == 2 and c_base.range.end_line == 2)
      assert(c_base.base_ref == head_a, "Base comment base_ref SHA must never drift")

      assert(c_mod.anchor == "moved", "Modified comment must relocate")
      assert(c_mod.range.start_line == 4 and c_mod.range.end_line == 4)

      -- Delete worktree file: Base still stays anchored on head_a; Modified turns outdated.
      vim.fn.delete(repo .. "/app.lua")
      relocate.relocate_workspace(ws.id)
      assert(c_base.anchor == "anchored" and c_base.range.start_line == 2)
      assert(c_mod.anchor == "outdated")

      -- Pure check: Base comment with missing/literal HEAD or unreadable ref marks outdated.
      local bad_ref_res = relocate.relocate_comment({
        id = "C-99",
        side = "base",
        base_ref = "HEAD",
        range = { start_line = 1, end_line = 1 },
        anchor = "anchored",
        persisted = "draft",
        basis = "a\n",
      }, { "a" })
      assert(bad_ref_res.anchor == "outdated")

      local unreadable_res = relocate.relocate_comment(c_base, nil, { base_unreadable = true })
      assert(unreadable_res.anchor == "outdated")
    end)
  end
)

test("boundary 4: ADR-0003 duplicate-quote guards & Stage 2 unique-quote fallback", function()
  with_workspace("reloc-dups", function(ws, repo)
    local comments = require("pide.comments")
    local relocate = require("pide.comment_relocate")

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

    -- 1) Unchanged file with duplicated lines stays anchored (ADR-0003 / PRD §6.5).
    relocate.relocate_file(ws.id, "dup.lua")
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
    relocate.relocate_file(ws.id, "dup.lua")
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
    relocate.relocate_file(ws.id, "dup.lua")
    assert(c_dup.anchor == "outdated", "moved duplicate block must conservatively mark outdated")
    assert(c_dup.range.start_line == 2, "must not guess a moved duplicate line")
    assert(vim.deep_equal(c_dup.snapshot, dup_snap))
    assert(c_unique.anchor == "moved" and c_unique.range.start_line == 5)

    -- Repeated relocation stays outdated idempotently.
    relocate.relocate_file(ws.id, "dup.lua")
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
    relocate.relocate_file(ws.id, "dup.lua")
    assert(c_unique.anchor == "moved", "Stage 2 unique quote must relocate to L7")
    assert(c_unique.range.start_line == 7 and c_unique.range.end_line == 7)
  end)
end)

test(
  "boundary 5: rewritten quote & deleted file mark outdated, keep snapshot, and remain sendable",
  function()
    with_workspace("reloc-outdated", {
      rules = {
        {
          contains = "outdated (!outdated)",
          reply = "[C-1] Handled outdated app line.\n[C-2] Handled deleted helper file.",
        },
      },
    }, function(ws, repo)
      local anchors = require("pide.comment_anchors")
      local comments = require("pide.comments")
      local dispatch = require("pide.comment_dispatch")
      local protocol = require("pide.comment_protocol")
      local relocate = require("pide.comment_relocate")
      local thread = require("pide.thread")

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
      relocate.relocate_workspace(ws.id)

      assert(c1.anchor == "outdated")
      assert(c1.snapshot.quote == "local b = 2")
      assert(c2.anchor == "outdated")
      assert(c2.snapshot.quote == "function M.double(x)\n  return x * 2")

      -- Outdated extmark uses warning sign '!'.
      local marks = anchors.get_extmarks(app_buf)
      assert(#marks == 1 and vim.trim(marks[1][4].sign_text or "") == "!")

      -- Outdated comments remain sendable and include snapshot + !outdated flag.
      assert(comments.is_sendable(c1) == true and comments.is_sendable(c2) == true)
      local prompt = protocol.format_batch_prompt({ c1, c2 }, nil)
      assert(prompt:find("outdated (!outdated)", 1, true))
      assert(prompt:find("> local b = 2", 1, true))
      assert(prompt:find("> function M.double(x)", 1, true))

      local th = assert(thread.create({ ws_id = ws.id, title = "OutdatedThread" }))
      assert(dispatch.send_comments({
        ws_id = ws.id,
        target_thread_id = th.id,
        notify = false,
      }))
      wait_for(function()
        return c1.confirmation == "pending" and c2.confirmation == "pending"
      end, 5000, "waiting for replies to outdated comments")
      assert(c1.messages[2].text == "Handled outdated app line.")
      assert(c2.messages[2].text == "Handled deleted helper file.")
    end)
  end
)

test(
  "boundary 6: external disk change via buffer_guard, debounced TextChanged, and restart restore",
  function()
    with_workspace("reloc-external", function(ws, repo)
      local comments = require("pide.comments")
      local relocate = require("pide.comment_relocate")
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
      relocate.enable()
      local restored = assert(comments.restore_workspace(ws))
      assert(#restored == 2)
      local rc1 = assert(comments.get(c1.id, ws.id))
      assert(rc1.range.start_line == 6 and rc1.anchor == "moved")
    end)
  end
)

test(
  ":PideReview wide (>=78) & narrow (<78), diffopt, max 3 cols, dirty [+] protection, restore",
  function()
    with_workspace("review-layout", function(ws, repo)
      local dock = require("pide.comment_dock")
      local nav = require("pide.nav")
      local review = require("pide.review")
      local tabline = require("pide.tabline")

      -- Pure plan_layout rules: >=78 wide / <78 narrow and max-3-column budget.
      local p_wide = review.plan_layout({
        columns = 121,
        nav_open = false,
        nav_width = 32,
        dock_open = true,
        dock_width = 42,
      })
      assert(p_wide.mode == "wide" and p_wide.available_width == 78 and p_wide.close_nav == false)

      local p_narrow = review.plan_layout({
        columns = 120,
        nav_open = false,
        nav_width = 32,
        dock_open = true,
        dock_width = 42,
      })
      assert(
        p_narrow.mode == "narrow" and p_narrow.available_width == 77 and p_narrow.close_nav == false
      )

      local p_budget = review.plan_layout({
        columns = 160,
        nav_open = true,
        nav_width = 32,
        dock_open = true,
        dock_width = 42,
      })
      assert(
        p_budget.mode == "wide" and p_budget.available_width == 117 and p_budget.close_nav == true
      )

      local p_narrow3 = review.plan_layout({
        columns = 110,
        nav_open = true,
        nav_width = 32,
        dock_open = true,
        dock_width = 42,
      })
      assert(
        p_narrow3.mode == "narrow"
          and p_narrow3.available_width == 34
          and p_narrow3.close_nav == false
      )

      -- Create disk change on app.lua AND unsaved dirty [+] change on helper.lua.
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

      -- Pre-entry state: custom diffopt, Left Nav OPEN, Comment Dock CLOSED.
      vim.o.diffopt = "internal,filler,closeoff"
      review.set_columns_override(140)
      nav.open_nav()
      vim.api.nvim_set_current_win(pre_win)
      assert(nav.current_nav() ~= nil and dock.current() == nil)

      -- Enter :PideReview via user command.
      vim.cmd("PideReview")
      local st = assert(review.current(), ":PideReview must open active review session")
      assert(st.layout == "wide", "140 cols must open wide side-by-side layout")
      -- Mutating the returned snapshot must never corrupt private session state.
      st.layout = "mutated"
      st = assert(review.current())
      assert(st.layout == "wide", "review.current() must return a detached snapshot")
      assert(nav.current_nav() == nil, "Left Nav must close to enforce strict max-3-column budget")
      assert(st.base_win ~= nil and st.mod_win ~= nil and st.base_win ~= st.mod_win)
      assert(vim.wo[st.base_win].diff == true and vim.wo[st.mod_win].diff == true)

      -- Column order: Base strictly left of Modified.
      local base_col = vim.api.nvim_win_get_position(st.base_win)[2]
      local mod_col = vim.api.nvim_win_get_position(st.mod_win)[2]
      assert(base_col < mod_col, "Base window must be left of Modified window")

      -- Neovim 0.12 diffopt must include indent-heuristic & inline:char.
      assert(vim.o.diffopt:find("indent-heuristic", 1, true) ~= nil)
      assert(vim.o.diffopt:find("inline:char", 1, true) ~= nil)

      -- Base scratch buffer invariants.
      local head_sha = git(repo, "rev-parse", "HEAD")
      assert(vim.bo[st.base_buf].buftype == "nofile")
      assert(vim.bo[st.base_buf].bufhidden == "wipe")
      assert(vim.bo[st.base_buf].modifiable == false)
      assert(vim.b[st.base_buf].pide_diff_side == "base")
      assert(vim.b[st.base_buf].pide_diff_base_ref == head_sha)
      assert(vim.b[st.base_buf].pide_diff_source == "diff")
      assert(vim.wo[st.base_win].winbar:find("Base (", 1, true) ~= nil)
      assert(vim.wo[st.mod_win].winbar:find("Modified", 1, true) ~= nil)

      -- Tabline must register and activate the "review" diff peer tab.
      local _, active_tab = tabline.active_tab(ws.id)
      assert(active_tab and active_tab.kind == "diff" and active_tab.id == "review")

      -- Editable Modified buffer must NEVER override native Vim keys.
      vim.api.nvim_set_current_win(st.mod_win)
      for _, lhs in ipairs({ "c", "C", "r", "s", "gd", "gt", "gT", "gq", "gw", "q" }) do
        assert(
          next(vim.fn.maparg(lhs, "n", false, true)) == nil,
          "Modified buffer must not override native key: " .. lhs
        )
      end

      -- Navigate to second changed file (helper.lua) via ]f on Base window: dirty [+] preserved!
      vim.api.nvim_set_current_win(st.base_win)
      vim.api.nvim_feedkeys("]f", "tx", false)
      st = assert(review.current())
      assert(st.files[st.file_idx].path == "helper.lua")
      assert(st.mod_buf == helper_buf, "Modified side must reuse existing workspace buffer")
      assert(vim.bo[helper_buf].modified == true, "dirty [+] flag must never be overwritten")
      assert(
        vim.api.nvim_buf_get_lines(helper_buf, 2, 3, false)[1] == "  return x * 3 -- unsaved dirty"
      )

      -- Opening Comment Dock at 140 cols -> 140 - 42 - 1 sep = 97 >= 78 -> stays wide (3 cols).
      dock.open()
      st = assert(review.current())
      assert(st.layout == "wide")
      local non_float_wins = 0
      for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.api.nvim_win_get_config(w).relative == "" then
          non_float_wins = non_float_wins + 1
        end
      end
      assert(non_float_wins == 3, "wide review + Dock must be strictly 3 columns")

      -- Boundary threshold check with vertical split separator:
      -- 121 - 42 - 1 = 78 stays wide; 120 - 42 - 1 = 77 switches to narrow!
      review.set_columns_override(121)
      assert(review.effective_code_width() == 78)
      vim.api.nvim_exec_autocmds("VimResized", {})
      st = assert(review.current())
      assert(st.layout == "wide", "effective_code_width == 78 must stay wide")

      review.set_columns_override(120)
      assert(review.effective_code_width() == 77)
      vim.api.nvim_exec_autocmds("VimResized", {})
      st = assert(review.current())
      assert(st.layout == "narrow", "effective_code_width < 78 must switch to narrow layout")
      assert(vim.wo[st.primary_win].diff == false, "narrow single-column must turn off diff mode")
      assert(nav.current_queue_shelf() == nil, "narrow diff must never create a bottom shelf")

      local narrow_winbar = vim.wo[st.primary_win].winbar
      assert(
        narrow_winbar:find("[M]", 1, true) ~= nil,
        "narrow winbar must display entry.status [M]: " .. narrow_winbar
      )
      assert(
        narrow_winbar:find(
          "%0@v:lua.require'pide.review'._toggle_side@ Base ⇄ Modified %X",
          1,
          true
        ) ~= nil,
        "narrow winbar must include clickable Base ⇄ Modified toggle: " .. narrow_winbar
      )

      -- Toggle Base ⇄ Modified via winbar click handler and user command.
      local before_side = st.narrow_side
      review._toggle_side()
      st = assert(review.current())
      assert(st.narrow_side ~= before_side)
      vim.cmd("PideReviewToggleSide")
      st = assert(review.current())
      assert(st.narrow_side == before_side)

      -- Switch to Base side in narrow mode and exit via `q` -> restores exact pre-entry state!
      if st.narrow_side ~= "base" then
        review.toggle_side()
        st = assert(review.current())
      end
      assert(st.narrow_side == "base" and vim.api.nvim_get_current_win() == st.base_win)
      vim.api.nvim_feedkeys("q", "tx", false)

      assert(review.current() == nil, "q must exit PideReview")
      assert(vim.o.diffopt == "internal,filler,closeoff", "diffopt must be restored on exit")
      assert(
        dock.current() == nil,
        "Dock opened during review must close to restore pre-entry state"
      )
      assert(nav.current_nav() ~= nil, "Left Nav open before review must be restored on exit")
      assert(vim.api.nvim_get_current_buf() == helper_buf, "pre-entry buffer must be restored")
      assert(vim.bo[helper_buf].modified == true, "dirty [+] edits must survive review exit")
      assert(vim.b[helper_buf].pide_diff_side == nil, "review diff tags must clear on exit")
      assert(vim.b[helper_buf].pide_diff_source == nil)
      assert(vim.api.nvim_win_get_cursor(0)[1] == 3, "pre-entry cursor line must be restored")
    end)
  end
)

test(
  "Diff <leader>ac Base/Modified, Dock j/k no-jump, <CR> auto-Base (narrow), batch dispatch",
  function()
    with_workspace("review-dock-flow", {
      rules = {
        {
          contains = "Side: base (base_ref:",
          reply = "[C-1] Confirmed Base side quote.\n[C-2] Confirmed Modified side quote.",
        },
      },
    }, function(ws, repo)
      local anchors = require("pide.comment_anchors")
      local comment_float = require("pide.comment_float")
      local comments = require("pide.comments")
      local dispatch = require("pide.comment_dispatch")
      local dock = require("pide.comment_dock")
      local keys = require("pide.keys")
      local protocol = require("pide.comment_protocol")
      local review = require("pide.review")
      local thread = require("pide.thread")

      assert(dock.set_review_opener == nil)
      local head_sha = git(repo, "rev-parse", "HEAD")
      vim.fn.writefile(
        { "local a = 1", "local b = 222", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )

      -- Enter wide :PideReview and create comments via <leader>ac on BOTH Base and Modified.
      review.set_columns_override(140)
      local st = assert(review.open({ file = "app.lua" }))
      assert(st.layout == "wide")

      -- 1) Base side <leader>ac on line 2 ("local b = 2").
      vim.api.nvim_set_current_win(st.base_win)
      vim.api.nvim_win_set_cursor(st.base_win, { 2, 0 })
      keys.arm_leader_seq()
      keys.dispatch_key("c")
      local ed_base = assert(comment_float.current())
      vim.api.nvim_buf_set_lines(ed_base.buf, 0, -1, false, { "Why change old b=2?" })
      ed_base.save()
      comment_float.close({ restore_focus = true })

      local c_base = assert(comments.get("C-1", ws.id))
      assert(c_base.source_type == "diff" and c_base.side == "base")
      assert(c_base.base_ref == head_sha and c_base.base_ref ~= "HEAD")
      assert(c_base.quote == "local b = 2")
      assert(#anchors.get_extmarks(st.base_buf) == 1)
      assert(#anchors.get_extmarks(st.mod_buf) == 0)

      -- 2) Modified side <leader>ac on line 2 ("local b = 222").
      vim.api.nvim_set_current_win(st.mod_win)
      vim.api.nvim_win_set_cursor(st.mod_win, { 2, 0 })
      keys.arm_leader_seq()
      keys.dispatch_key("c")
      local ed_mod = assert(comment_float.current())
      vim.api.nvim_buf_set_lines(ed_mod.buf, 0, -1, false, { "Avoid magic number 222" })
      ed_mod.save()
      comment_float.close({ restore_focus = true })

      local c_mod = assert(comments.get("C-2", ws.id))
      assert(c_mod.source_type == "diff" and c_mod.side == "modified")
      assert(c_mod.base_ref == head_sha and c_mod.base_ref ~= "HEAD")
      assert(c_mod.quote == "local b = 222")
      assert(#anchors.get_extmarks(st.mod_buf) == 1)
      assert(#anchors.get_extmarks(st.base_buf) == 1)

      -- Exit Review and open helper.lua in normal code view.
      review.close()
      assert(review.current() == nil)
      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/helper.lua"))
      local helper_buf = vim.api.nvim_get_current_buf()
      local code_win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_cursor(code_win, { 1, 0 })

      -- Shrink to narrow effective width (90 - 42 = 48 < 78) and open Comment Dock.
      review.set_columns_override(90)
      local dock_st = assert(dock.open())
      assert(dock_st.selected_idx == 1)

      -- j/k in Dock must NEVER trigger jump, review entry, or side switch.
      vim.api.nvim_set_current_win(dock_st.win)
      vim.api.nvim_feedkeys("jk", "tx", false)
      assert(review.current() == nil, "j/k in Dock must never open :PideReview")
      assert(vim.api.nvim_win_get_buf(code_win) == helper_buf)
      assert(vim.api.nvim_win_get_cursor(code_win)[1] == 1)

      -- Press <CR> on Base comment (entry 1) -> auto-enters narrow Review on Base at L2 + float.
      local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
      vim.api.nvim_feedkeys(cr, "tx", false)

      local rev = assert(review.current(), "Dock <CR> on Base comment must auto-enter :PideReview")
      assert(rev.layout == "narrow" and rev.narrow_side == "base")
      assert(rev.files[rev.file_idx].path == "app.lua")
      assert(vim.api.nvim_win_get_cursor(rev.base_win)[1] == 2)
      local vf1 = assert(comment_float.current(), "Dock <CR> must pop comment_view float")
      assert(vf1.mode == "view" and vf1.comment_id == c_base.id and vf1.origin_win == rev.base_win)

      -- Close float, move to Modified comment (entry 2), <CR> -> switches narrow side to Mod.
      vf1.close({ restore_focus = false })
      vim.api.nvim_set_current_win(dock_st.win)
      vim.api.nvim_feedkeys("j" .. cr, "tx", false)

      rev = assert(review.current())
      assert(rev.layout == "narrow" and rev.narrow_side == "modified")
      assert(vim.api.nvim_win_get_cursor(rev.mod_win)[1] == 2)
      local vf2 = assert(comment_float.current())
      assert(vf2.mode == "view" and vf2.comment_id == c_mod.id and vf2.origin_win == rev.mod_win)
      vf2.close({ restore_focus = true })

      -- Close Review -> restores helper.lua AND keeps Dock open (pre_dock_open == true).
      review.close()
      assert(review.current() == nil)
      assert(
        dock.current() ~= nil and comments.is_dock_open() == true,
        "Dock open before review must remain open after exit"
      )
      assert(vim.api.nvim_get_current_buf() == helper_buf)
      local code_win_after = vim.api.nvim_get_current_win()

      -- Clearing review opener via comments.configure({}) falls back to safe WARN on Base <CR>;
      -- re-configuring review.open_for_comment idempotently restores the Base-side jump.
      local notices = {}
      local orig_notify = vim.notify
      vim.notify = function(msg, level)
        table.insert(notices, { msg = tostring(msg), level = level })
      end
      local ok_cfg, err_cfg = pcall(function()
        comments.configure({})
        local cur_dock = assert(dock.current())
        vim.api.nvim_set_current_win(cur_dock.win)
        vim.api.nvim_feedkeys("k", "tx", false)
        assert(cur_dock.selected_idx == 1)
        vim.api.nvim_feedkeys(cr, "tx", false)
        assert(review.current() == nil, "missing opener must not open :PideReview")
        assert(comment_float.current() == nil, "missing opener must not open float")
        assert(vim.api.nvim_win_get_buf(code_win_after) == helper_buf)
        assert(
          #notices == 1
            and notices[1].level == vim.log.levels.WARN
            and notices[1].msg:find("Review opener not configured", 1, true),
          "missing review opener must warn on Base comment jump"
        )

        comments.configure({ open_review_comment = review.open_for_comment })
        vim.api.nvim_set_current_win(cur_dock.win)
        vim.api.nvim_feedkeys(cr, "tx", false)
        local rev_re = assert(review.current(), "re-configured opener must jump to :PideReview")
        assert(rev_re.layout == "narrow" and rev_re.narrow_side == "base")
        local vf3 = assert(comment_float.current())
        assert(vf3.comment_id == c_base.id and vf3.origin_win == rev_re.base_win)
        vf3.close({ restore_focus = true })
        review.close()
        assert(review.current() == nil and comments.is_dock_open() == true)
      end)
      vim.notify = orig_notify
      assert(ok_cfg, tostring(err_cfg))

      -- Batch dispatch includes exact side & fixed base_ref SHA for Base and Modified comments.
      local prompt = protocol.format_batch_prompt({ c_base, c_mod }, nil)
      assert(prompt:find("Side: base (base_ref: " .. head_sha .. ")", 1, true) ~= nil)
      assert(prompt:find("Side: modified (base_ref: " .. head_sha .. ")", 1, true) ~= nil)

      local th = assert(thread.create({ ws_id = ws.id, title = "DiffBatchThread" }))
      assert(dispatch.send_comments({
        ws_id = ws.id,
        target_thread_id = th.id,
        notify = false,
      }))
      wait_for(function()
        return c_base.confirmation == "pending" and c_mod.confirmation == "pending"
      end, 5000, "waiting for replies to Base and Modified diff comments")
      assert(c_base.messages[2].text == "Confirmed Base side quote.")
      assert(c_mod.messages[2].text == "Confirmed Modified side quote.")
    end)
  end
)

test(
  "static ADR-0003 guard: comment_relocate uses vim.text.diff and never deprecated vim.diff",
  function()
    local lines = vim.fn.readfile(helpers.REPO_ROOT .. "/lua/pide/comment_relocate.lua")
    local src = table.concat(lines, "\n")
    assert(src:find("vim%.text%.diff") ~= nil, "must use vim.text.diff")
    assert(src:find("vim%.diff%s*%(") == nil, "must never call deprecated vim.diff()")
  end
)

test(
  ":PideReview Thread restore, tabline re-entry, untracked/deleted files, live Dock resize",
  function()
    with_workspace("review-edge-cases", function(ws, repo)
      local comments = require("pide.comments")
      local comment_float = require("pide.comment_float")
      local dock = require("pide.comment_dock")
      local review = require("pide.review")
      local tabline = require("pide.tabline")
      local thread = require("pide.thread")
      local views = require("pide.views")

      -- 1) Untracked new file + deleted tracked file in uncommitted diff.
      vim.fn.writefile({ "local fresh = true", "return fresh" }, repo .. "/brand_new.lua")
      vim.fn.delete(repo .. "/helper.lua")

      -- Start from a Thread dual-pane view so we verify pop_view restores Thread layout cleanly.
      local th = assert(thread.create({ ws_id = ws.id, title = "ReviewOriginThread" }))
      assert(tabline.open_thread(th.id))
      assert(views.current_thread_windows() ~= nil)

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
      local dock_st = assert(dock.open())
      st = assert(review.current())
      assert(st.layout == "narrow", "opening Dock at 80 cols must auto-collapse review to narrow")
      assert(vim.api.nvim_get_current_win() == dock_st.win, "opening Dock must keep Dock focus")
      dock.close()
      st = assert(review.current())
      assert(st.layout == "wide", "closing Dock at 80 cols must auto-expand review back to wide")

      -- Switching away via tabline tears down Review cleanly; re-activating diff tab re-opens it.
      local tabs = tabline.list_tabs(ws.id)
      local thread_tab_idx, diff_tab_idx
      for i, t in ipairs(tabs) do
        if t.kind == "thread" and t.thread_id == th.id then
          thread_tab_idx = i
        elseif t.kind == "diff" and t.id == "review" then
          diff_tab_idx = i
        end
      end
      assert(thread_tab_idx and diff_tab_idx)
      assert(tabline.activate_tab(thread_tab_idx, ws.id))
      assert(review.current() == nil)
      assert(views.current_thread_windows() ~= nil)

      -- Re-enter Review via tabline Diff tab, then exit via review.close() -> restores Thread!
      assert(tabline.activate_tab(diff_tab_idx, ws.id))
      assert(review.current() ~= nil)
      review.close()
      assert(review.current() == nil)
      local restored_tw =
        assert(views.current_thread_windows(), "closing review must restore Thread")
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

      local dock2 = assert(dock.open())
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
      local vf = assert(comment_float.current())
      assert(vf.mode == "view" and vf.comment_id == c_old_base.id)
      vf.close({ restore_focus = true })
      review.close()
    end)
  end
)

test("comments.update_relocation enforces immutability and validates patches", function()
  with_workspace("reloc-mutator-guards", function(ws)
    local comments = require("pide.comments")

    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Guard mutator",
    }))
    local orig_snap = vim.deepcopy(c1.snapshot)

    local bad1, err1 = comments.update_relocation(c1.id, { anchor = "invalid" }, ws.id)
    assert(bad1 == nil and err1:find("invalid anchor", 1, true))

    local bad2, err2 =
      comments.update_relocation(c1.id, { range = { start_line = 5, end_line = 2 } }, ws.id)
    assert(bad2 == nil and err2:find("invalid range", 1, true))

    -- Attempting to sneak snapshot/id/quote in patch must be ignored.
    local ok_upd = assert(comments.update_relocation(c1.id, {
      id = "C-HACK",
      quote = "hacked",
      snapshot = { quote = "hacked", hash = "000", range = { start_line = 99, end_line = 99 } },
      range = { start_line = 3, end_line = 3 },
      anchor = "moved",
    }, ws.id))
    assert(ok_upd.id == "C-1")
    assert(ok_upd.quote == "local b = 2")
    assert(vim.deep_equal(ok_upd.snapshot, orig_snap))
    assert(ok_upd.range.start_line == 3 and ok_upd.anchor == "moved")

    assert(comments.dismiss(c1.id, ws.id))
    local bad3, err3 = comments.update_relocation(c1.id, { anchor = "outdated" }, ws.id)
    assert(bad3 == nil and err3 == "cannot relocate dismissed comment")
  end)
end)

test(
  "Round-1 regression: Stage 2 duplicate-rewrite guard prevents hijacking surviving twin",
  function()
    with_workspace("reloc-dup-hijack", function(ws, repo)
      local comments = require("pide.comments")
      local relocate = require("pide.comment_relocate")

      vim.fn.writefile({
        "local dup_val = 7",
        "local middle = 1",
        "local dup_val = 7",
      }, repo .. "/twin.lua")
      git(repo, "add", "twin.lua")
      git(repo, "commit", "-m", "add twin lines")

      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "twin.lua",
        start_line = 1,
        end_line = 1,
        text = "Comment on L1 dup",
      }))
      local snap = vim.deepcopy(c1.snapshot)

      -- Rewrite L1 so ONLY unrelated L3 still contains `local dup_val = 7`.
      vim.fn.writefile({
        "local completely_new_l1 = 999",
        "local middle = 1",
        "local dup_val = 7",
      }, repo .. "/twin.lua")
      relocate.relocate_file(ws.id, "twin.lua")

      assert(c1.anchor == "outdated", "rewriting one duplicate must NOT hijack surviving twin L3")
      assert(c1.range.start_line == 1 and c1.range.end_line == 1)
      assert(vim.deep_equal(c1.snapshot, snap))
    end)
  end
)

test(
  "Round-1 regression: undoing line shift back to snapshot.range restores anchored state",
  function()
    with_workspace("reloc-undo-anchored", function(ws, repo)
      local comments = require("pide.comments")
      local relocate = require("pide.comment_relocate")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local buf = vim.api.nvim_get_current_buf()

      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        buf = buf,
        start_line = 2,
        end_line = 2,
        text = "Check undo back to L2",
      }))
      assert(c1.anchor == "anchored" and c1.range.start_line == 2)

      -- Shift L2 -> L4 via Stage 1 -> becomes moved.
      vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "-- top 1", "-- top 2" })
      relocate.relocate_file(ws.id, "app.lua")
      assert(c1.anchor == "moved" and c1.range.start_line == 4)

      -- Undo shift back to exact snapshot.range L2 -> must return to anchored!
      vim.api.nvim_buf_set_lines(buf, 0, 2, false, {})
      relocate.relocate_file(ws.id, "app.lua")
      assert(c1.range.start_line == 2 and c1.range.end_line == 2)
      assert(c1.anchor == "anchored", "undo back to snapshot.range must not stick on moved")

      -- Stage 2 move to L5 then restore back to L2 -> must also return to anchored!
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
        "local x1 = 10",
        "local x2 = 20",
        "local x3 = 30",
        "local x4 = 40",
        "local b = 2",
      })
      relocate.relocate_file(ws.id, "app.lua")
      assert(c1.anchor == "moved" and c1.range.start_line == 5)

      vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
        "local y1 = 10",
        "local b = 2",
        "local y3 = 30",
        "local y4 = 40",
      })
      relocate.relocate_file(ws.id, "app.lua")
      assert(c1.range.start_line == 2 and c1.anchor == "anchored")
    end)
  end
)

test(
  "Round-1 regression: debounced keystroke without range/anchor change avoids disk write & fsync",
  function()
    with_workspace("reloc-batch-nosync", function(ws, repo)
      local comments = require("pide.comments")
      local relocate = require("pide.comment_relocate")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local buf = vim.api.nvim_get_current_buf()

      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        buf = buf,
        start_line = 2,
        end_line = 2,
        text = "First comment",
      }))
      local c2 = assert(comments.create_comment({
        ws_id = ws.id,
        buf = buf,
        start_line = 3,
        end_line = 3,
        text = "Second comment",
      }))

      local comments_path = ws.store.pide_dir .. "/comments.json"
      local stat_before = assert(uv.fs_stat(comments_path))

      local writes = {}
      local orig_write_json = ws.store.write_json
      ws.store.write_json = function(self, rel_path, value, opts)
        table.insert(writes, {
          rel_path = rel_path,
          sync = not opts or opts.sync ~= false,
        })
        return orig_write_json(self, rel_path, value, opts)
      end

      local change_events = 0
      local unsub = comments.on_change(function(ev)
        if ev and ev.type == "relocated" then
          change_events = change_events + 1
        end
      end)

      -- 1) Unrelated keystroke below both comments: basis updates in memory, ZERO disk writes!
      vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "-- unrelated typing" })
      vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
      wait_for(function()
        return c1.basis:find("-- unrelated typing", 1, true) ~= nil
      end, 1500, "waiting for debounced in-memory basis refresh")

      local stat_after_noop = assert(uv.fs_stat(comments_path))
      assert(#writes == 0, "unrelated debounced keystroke must not write comments.json")
      assert(
        stat_after_noop.mtime.sec == stat_before.mtime.sec
          and stat_after_noop.mtime.nsec == stat_before.mtime.nsec,
        "comments.json mtime must remain untouched on unrelated typing"
      )
      assert(change_events == 0)

      -- 2) Shift both comments via TextChanged -> SINGLE batched non-sync write + ONE event!
      vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "-- inserted header" })
      vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
      wait_for(function()
        return c1.range.start_line == 3 and c2.range.start_line == 4
      end, 1500, "waiting for debounced batch relocation")

      assert(#writes == 1, "batch relocation must write comments.json once, got: " .. #writes)
      assert(writes[1].sync == false, "debounced TextChanged write must omit fsync (ADR-0002)")
      assert(change_events == 1, "batch relocation must emit one change notification")

      -- 3) Structural pre-send / BufWritePost saves with sync = true.
      vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "-- another footer" })
      vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
      wait_for(function()
        return c1.basis:find("-- another footer", 1, true) ~= nil
      end, 1500, "waiting for second unrelated basis update")
      assert(#writes == 1, "still no disk write for basis-only typing")

      relocate.relocate_workspace(ws.id, nil, { sync = true })
      assert(#writes == 2, "structural sync=true must flush deferred basis to disk")
      assert(writes[2].sync == true, "structural relocate_workspace must persist with sync=true")

      unsub()
      ws.store.write_json = orig_write_json
    end)
  end
)

test(
  "Round-1 regression: narrow diff extmarks (+/-/~), entry.status, & >=152-col max-3-col budget",
  function()
    with_workspace("review-narrow-markers-cols", function(_, repo)
      local dock = require("pide.comment_dock")
      local nav = require("pide.nav")
      local review = require("pide.review")

      -- Create a file with a deleted line (L1), modified line (L2), and added line (EOF).
      vim.fn.writefile({
        "local b = 200 -- changed",
        "local c = 3",
        "return a + b + c",
        "local added_line = 4",
      }, repo .. "/app.lua")

      -- Open narrow review at 120 cols with 42-col Dock: 120 - 42 - 1 = 77 < 78 -> narrow!
      review.set_columns_override(120)
      dock.open()
      local st = assert(review.open({ file = "app.lua" }))
      assert(review.effective_code_width() == 77)
      assert(st.layout == "narrow", "120 - 42 - 1 = 77 must be narrow")

      local mod_buf = st.mod_buf
      local mod_winbar = vim.wo[st.primary_win].winbar
      assert(mod_winbar:find("[M]", 1, true) ~= nil, "winbar must show [M] status")
      assert(vim.bo[mod_buf].modified == false, "narrow markers must never dirty buffer")

      local function collect_signs_and_hls(buf)
        local signs, hls = {}, {}
        for _, m in ipairs(review.get_narrow_diff_extmarks(buf)) do
          local d = m[4] or {}
          local s = vim.trim(d.sign_text or "")
          if s ~= "" then
            signs[s] = true
          end
          if d.line_hl_group then
            hls[d.line_hl_group] = true
          end
        end
        return signs, hls
      end

      -- Modified side has + (DiffAdd) and ~ (DiffChange) markers.
      local mod_signs, mod_hls = collect_signs_and_hls(mod_buf)
      assert(mod_signs["+"] and mod_hls["DiffAdd"], "narrow Modified must mark added lines with +")
      assert(
        mod_signs["~"] and mod_hls["DiffChange"],
        "narrow Modified must mark changed lines with ~"
      )

      -- Toggle to Base side: Base has ~ (DiffChange), - (DiffDelete), and + (DiffAdd) markers.
      review.toggle_side()
      st = assert(review.current())
      assert(st.narrow_side == "base")
      local base_signs, base_hls = collect_signs_and_hls(st.base_buf)
      assert(
        base_signs["~"] and base_hls["DiffChange"],
        "narrow Base must mark changed/deleted lines"
      )
      assert(base_signs["+"] and base_hls["DiffAdd"], "narrow Base must mark insertion anchor +")
      assert(
        #review.get_narrow_diff_extmarks(mod_buf) == 0,
        "switching side must clear old buffer markers"
      )

      -- Pure deletion check on a separate line (delete L3 cleanly).
      vim.fn.writefile({ "local a = 1", "local b = 2", "return a + b + c" }, repo .. "/app.lua")
      vim.api.nvim_buf_call(mod_buf, function()
        vim.cmd("silent! edit!")
      end)
      review.toggle_side()
      local del_mod_signs, del_mod_hls = collect_signs_and_hls(mod_buf)
      assert(
        del_mod_signs["-"] and del_mod_hls["DiffDelete"],
        "narrow Modified must mark deleted line with - / DiffDelete"
      )
      review.toggle_side()
      st = assert(review.current())
      local del_base_signs, del_base_hls = collect_signs_and_hls(st.base_buf)
      assert(
        del_base_signs["-"] and del_base_hls["DiffDelete"],
        "narrow Base must mark deleted line with - / DiffDelete"
      )

      -- Expand to wide >= 152 cols -> clears narrow extmarks; opening Left Nav enforces <= 3 cols!
      review.set_columns_override(160)
      vim.api.nvim_exec_autocmds("VimResized", {})
      st = assert(review.current())
      assert(st.layout == "wide", "160 - 42 - 1 = 117 >= 78 must switch to wide")
      assert(
        st.base_buf ~= nil and vim.api.nvim_buf_is_valid(st.base_buf),
        "expanding from narrow Base to wide must keep a valid Base buffer"
      )
      assert(vim.wo[st.base_win].diff == true and vim.wo[st.mod_win].diff == true)
      assert(
        #review.get_narrow_diff_extmarks(st.mod_buf) == 0,
        "switching to wide mode must clear pide_review_diff extmarks"
      )
      assert(review.column_count() == 3, "Base | Modified | Dock = 3 columns")

      nav.open_nav()
      assert(
        nav.current_nav() == nil,
        "opening Left Nav in wide >=152-col Review + Dock must close Nav to enforce max 3 columns"
      )
      assert(review.column_count() == 3, "total columns must never exceed 3")
      review.close()
    end)
  end
)

test(
  "Round-1 regression: manual nvim_win_close (:q) cleans diffopt, diff, tags & file <leader>ac",
  function()
    with_workspace("review-manual-close", function(ws, repo)
      local comment_float = require("pide.comment_float")
      local comments = require("pide.comments")
      local keys = require("pide.keys")
      local review = require("pide.review")
      local view_stack = require("pide.view_stack")

      vim.fn.writefile(
        { "local a = 1", "local b = 222", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      vim.o.diffopt = "internal,filler,closeoff"
      review.set_columns_override(140)

      local st = assert(review.open({ file = "app.lua" }))
      assert(st.layout == "wide")
      local base_win = st.base_win
      local mod_win = st.mod_win
      local mod_buf = st.mod_buf
      assert(vim.wo[mod_win].diff == true)
      assert(vim.b[mod_buf].pide_diff_source == "diff")

      -- Manually close Base window as user would via `:q` / `<C-w>c`.
      vim.api.nvim_win_close(base_win, true)

      assert(review.current() == nil, "manual close must tear down Review state")
      assert(vim.o.diffopt == "internal,filler,closeoff", "diffopt must be restored")
      assert(vim.wo[mod_win].diff == false, "diff mode must be turned off on surviving window")
      assert(vim.b[mod_buf].pide_diff_source == nil, "pide_diff_source must be cleared")
      assert(vim.b[mod_buf].pide_diff_side == nil, "pide_diff_side must be cleared")
      assert(vim.b[mod_buf].pide_diff_base_ref == nil, "pide_diff_base_ref must be cleared")
      assert(#review.get_narrow_diff_extmarks(mod_buf) == 0)
      assert(view_stack.depth() == 0, "view_stack must drop dead review frame")

      -- Subsequent <leader>ac in surviving window must create normal `source_type = "file"`.
      vim.api.nvim_set_current_win(mod_win)
      vim.api.nvim_win_set_cursor(mod_win, { 2, 0 })
      keys.arm_leader_seq()
      keys.dispatch_key("c")
      local ed = assert(comment_float.current())
      vim.api.nvim_buf_set_lines(ed.buf, 0, -1, false, { "Normal file comment after :q" })
      ed.save()
      comment_float.close({ restore_focus = true })

      local c1 = assert(comments.get("C-1", ws.id))
      assert(
        c1.source_type == "file",
        "expected source_type='file', got: " .. tostring(c1.source_type)
      )
    end)
  end
)

test(
  "Round-1 regression: stacking <leader>at Tree & <leader>am Merge over :PideReview restores Diff",
  function()
    with_workspace("review-stack-tree", function(ws, repo)
      local keys = require("pide.keys")
      local merge = require("pide.merge")
      local review = require("pide.review")
      local thread = require("pide.thread")
      local thread_tree = require("pide.thread_tree")
      local view_stack = require("pide.view_stack")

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
      assert(vim.api.nvim_win_get_cursor(st.base_win)[1] == 3)
      assert(vim.o.diffopt:find("inline:char", 1, true) ~= nil)
      assert(view_stack.depth() == 1)

      -- Stack <leader>at (Thread Tree) over active :PideReview.
      keys.arm_leader_seq()
      keys.dispatch_key("t")

      assert(thread_tree.current() ~= nil, "Thread Tree must open over Review")
      assert(review.current() == nil, "Review must suspend while Thread Tree is on top")
      assert(
        vim.o.diffopt == "internal,filler,closeoff",
        "suspending Review must immediately restore global diffopt"
      )
      assert(view_stack.depth() == 2)

      -- Verify ZERO dangling base_win while Thread Tree is active.
      local main_wins = {}
      for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.api.nvim_win_get_config(w).relative == "" and not vim.w[w].pide_panel then
          table.insert(main_wins, w)
        end
      end
      assert(#main_wins == 1, "must leave zero dangling base_win while Thread Tree is stacked")
      assert(vim.wo[main_wins[1]].diff == false, "diff must be off while Thread Tree is open")

      -- Pop Thread Tree via `q` -> cleanly restores :PideReview on helper.lua Base L3!
      vim.api.nvim_feedkeys("q", "tx", false)

      assert(thread_tree.current() == nil)
      assert(view_stack.depth() == 1)
      local resumed = assert(review.current(), "popping Thread Tree must resume :PideReview")
      assert(resumed.layout == "wide")
      assert(resumed.files[resumed.file_idx].path == "helper.lua")
      assert(resumed.base_win ~= nil and resumed.mod_win ~= nil)
      assert(vim.wo[resumed.base_win].diff == true and vim.wo[resumed.mod_win].diff == true)
      assert(
        vim.o.diffopt:find("inline:char", 1, true) ~= nil,
        "resuming Review must re-apply diffopt"
      )
      assert(vim.api.nvim_get_current_win() == resumed.base_win)
      assert(vim.api.nvim_win_get_cursor(resumed.base_win)[1] == 3)
      assert(
        vim.api.nvim_buf_get_lines(resumed.base_buf, 0, 1, false)[1] == "local M = {}",
        "must restore live Base buffer rather than empty placeholder frame.buf"
      )

      -- Stack <leader>am (Handoff Merge wizard) over resumed :PideReview.
      keys.arm_leader_seq()
      keys.dispatch_key("m")

      assert(merge.current_wizard() ~= nil, "Handoff Merge wizard must open over Review")
      assert(review.current() == nil, "Review must suspend while Merge wizard is on top")
      assert(
        vim.o.diffopt == "internal,filler,closeoff",
        "suspending Review for <leader>am must immediately restore global diffopt"
      )
      assert(view_stack.depth() == 2)

      -- Pop Merge wizard via `q` -> cleanly resumes :PideReview and re-applies diffopt!
      vim.api.nvim_feedkeys("q", "tx", false)

      assert(merge.current_wizard() == nil)
      assert(view_stack.depth() == 1)
      resumed = assert(review.current(), "popping Merge wizard must resume :PideReview")
      assert(resumed.layout == "wide")
      assert(resumed.files[resumed.file_idx].path == "helper.lua")
      assert(vim.wo[resumed.base_win].diff == true and vim.wo[resumed.mod_win].diff == true)
      assert(
        vim.o.diffopt:find("inline:char", 1, true) ~= nil,
        "resuming Review after <leader>am must re-apply diffopt"
      )
      assert(vim.api.nvim_get_current_win() == resumed.base_win)
      assert(vim.api.nvim_win_get_cursor(resumed.base_win)[1] == 3)

      review.close()
      assert(review.current() == nil and view_stack.depth() == 0)
      assert(vim.o.diffopt == "internal,filler,closeoff", "closing Review must restore diffopt")
    end)
  end
)

test(
  "Round-1 regression: buffer_guard refreshes :PideReview safely & toggle closes comment_view",
  function()
    with_workspace("review-refresh-overlays", function(ws, repo)
      local comment_float = require("pide.comment_float")
      local comments = require("pide.comments")
      local review = require("pide.review")
      local workspace = require("pide.workspace")

      vim.fn.writefile(
        { "local a = 1", "local b = 22", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      -- Dirty [+] helper.lua in memory must never be clobbered by external refresh.
      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/helper.lua"))
      local helper_buf = vim.api.nvim_get_current_buf()
      workspace.attach_buffer_guard()
      vim.api.nvim_buf_set_lines(
        helper_buf,
        2,
        3,
        false,
        { "  return x * 99 -- unsaved user edit" }
      )
      assert(vim.bo[helper_buf].modified == true)

      -- Narrow mode so toggle_side switches active buffer.
      review.set_columns_override(70)
      local st = assert(review.open({ file = "app.lua", side = "modified" }))
      assert(st.layout == "narrow")

      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        buf = st.mod_buf,
        start_line = 2,
        end_line = 2,
        text = "Inspect overlay close on toggle_side",
      }))
      assert(comment_float.open_view(c1.id, { ws_id = ws.id, origin_win = st.mod_win }))
      assert(comment_float.current() ~= nil)

      -- Toggling side must close open comment_view float so it is never orphaned.
      review.toggle_side()
      st = assert(review.current())
      assert(comment_float.current() == nil, "toggle_side must close open comment_view float")
      assert(st.narrow_side == "base")
      review.toggle_side()
      st = assert(review.current())
      assert(st.narrow_side == "modified")

      -- Simulate Agent writing a new file, editing app.lua, and conflicting with dirty helper.lua.
      vim.fn.writefile({ "local agent_new = true" }, repo .. "/agent_added.lua")
      vim.fn.writefile({
        "local a = 1",
        "local b = 22",
        "local c = 3",
        "return a + b + c",
        "local agent_line = 5",
      }, repo .. "/app.lua")
      vim.fn.writefile({ "-- disk conflict" }, repo .. "/helper.lua")

      local res = workspace.refresh_external_changes(ws.root, { silent = true })
      assert(#res.conflicts == 1 and res.conflicts[1].buf == helper_buf)
      assert(vim.bo[helper_buf].modified == true, "dirty [+] buffer must never be clobbered")
      assert(
        vim.api.nvim_buf_get_lines(helper_buf, 2, 3, false)[1]
          == "  return x * 99 -- unsaved user edit"
      )

      -- Open :PideReview file list must include the newly created agent_added.lua!
      st = assert(review.current())
      local found_agent_file = false
      for _, entry in ipairs(st.files) do
        if entry.path == "agent_added.lua" then
          found_agent_file = true
          break
        end
      end
      assert(found_agent_file, "buffer_guard refresh must update open :PideReview file list")

      -- Narrow diff markers on app.lua must now include `+` for the newly appended line 5!
      local has_add_on_l5 = false
      for _, m in ipairs(review.get_narrow_diff_extmarks(st.mod_buf)) do
        if m[2] == 4 and vim.trim((m[4] and m[4].sign_text) or "") == "+" then
          has_add_on_l5 = true
          break
        end
      end
      assert(has_add_on_l5, "narrow diff markers must refresh after external edit")
      review.close()
    end)
  end
)

test("static ADR-0003 guard: review_diff never passes literal HEAD to git diff or show", function()
  local lines = vim.fn.readfile(helpers.REPO_ROOT .. "/lua/pide/review/diff.lua")
  local src = table.concat(lines, "\n")
  assert(
    src:find('"diff"[^\n]*"HEAD"') == nil,
    "review_diff must pass resolved head_sha, never literal HEAD, to git diff"
  )
  assert(
    src:find('"show"[^\n]*"HEAD:') == nil,
    "review_diff must pass resolved base_ref SHA, never literal HEAD, to git show"
  )
end)

test(
  "Round-2 regression: narrow->wide resize enforces max 3 columns by closing Left Nav",
  function()
    with_workspace("review-narrow-to-wide", function(_, repo)
      local dock = require("pide.comment_dock")
      local nav = require("pide.nav")
      local review = require("pide.review")

      vim.fn.writefile(
        { "local a = 1", "local b = 99", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )

      -- Start narrow (110 - 42 dock - 32 nav - 2 seps = 34 < 78) with 3 cols: Nav|Diff|Dock.
      review.set_columns_override(110)
      assert(review.open({ file = "app.lua" }))
      assert(dock.open() ~= nil)
      assert(nav.open_nav() ~= nil)
      review.sync_layout()
      assert(review.current().layout == "narrow")
      assert(review.column_count() == 3)

      -- Widen past 160 cols (160 - 42 - 32 - 2 = 84 >= 78): must close Left Nav and stay <= 3 cols.
      review.set_columns_override(160)
      review.sync_layout()
      assert(review.current().layout == "wide")
      assert(nav.current_nav() == nil, "Left Nav must close on narrow->wide transition")
      assert(
        review.column_count() <= 3,
        "wide layout with Dock must never exceed 3 columns, got " .. review.column_count()
      )
      review.close()
    end)
  end
)

test("Round-2 regression: background-tab buffer_guard refresh never steals Tab 1 focus", function()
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
