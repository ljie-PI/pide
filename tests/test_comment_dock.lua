local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")
local wait_for = helpers.wait_for

local function with_workspace(prefix, rules, fn)
  if type(rules) == "function" then
    fn = rules
    rules = nil
  end
  helpers.with_workspace({ prefix = prefix, reply_rules = rules }, function(ctx)
    fn(ctx.ws, ctx.repo, ctx)
  end)
end

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test(
  "<leader>ar opens Dock, hides IDs, highlights multi-line records, and j/k never jumps code",
  function()
    with_workspace("dock-ui", function(ws, repo)
      local comments = require("pide.comments")
      local keys = require("pide.keys")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local code_win = vim.api.nvim_get_current_win()
      local code_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_win_set_cursor(code_win, { 1, 0 })

      local long_text = string.rep("very-long-comment-detail ", 8)
      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = long_text,
      }))
      local c2 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "helper.lua",
        start_line = 2,
        end_line = 3,
        text = "Check multiplication overflow",
      }))
      assert(comments.mark_sent(c2.id, { target_thread_id = "th-x", target_label = "T1" }))
      assert(comments.set_resolved(c2.id))

      keys.arm_leader_seq()
      keys.dispatch_key("r")
      local st = assert(comments.current_dock(), "Dock must open on <leader>ar")
      assert(vim.api.nvim_get_current_win() == st.win and vim.wo[st.win].winfixbuf == true)
      assert(vim.api.nvim_buf_get_name(st.buf) == "pide://comments")

      local full_text = helpers.buf_text(st.buf)
      assert(full_text:find("Selected: 1", 1, true))
      assert(not full_text:find("C-1", 1, true) and not full_text:find("C-2", 1, true))
      assert(full_text:find("[x] [Draft]", 1, true))
      assert(c1.messages[1].text == vim.trim(long_text))

      local dock_ns = assert(vim.api.nvim_get_namespaces().pide_comment_dock)
      local e1 = st.entries[1]
      local e2 = st.entries[2]
      local marks1 = vim.api.nvim_buf_get_extmarks(st.buf, dock_ns, 0, -1, { details = true })
      assert(#marks1 == (e1.end_row - e1.start_row + 1))

      vim.api.nvim_feedkeys("j", "tx", false)
      assert(st.selected_idx == 2)
      assert(vim.api.nvim_win_get_buf(code_win) == code_buf)
      assert(vim.api.nvim_win_get_cursor(code_win)[1] == 1)
      local marks2 = vim.api.nvim_buf_get_extmarks(st.buf, dock_ns, 0, -1, { details = true })
      assert(marks2[1][2] == e2.start_row - 1)

      vim.api.nvim_feedkeys(" ", "tx", false)
      assert(c2.selected == false)

      vim.api.nvim_feedkeys("k ", "tx", false)
      assert(st.selected_idx == 1 and c1.selected == false)

      vim.api.nvim_feedkeys("q", "tx", false)
      assert(comments.current_dock() == nil and vim.api.nvim_get_current_win() == code_win)
    end)
  end
)

test(
  "Dock <CR> protects dirty [+] buffers by reusing open file or splitting, and opens comment_view",
  function()
    with_workspace("dock-enter-dirty", function(ws, repo)
      local comments = require("pide.comments")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local app_win = vim.api.nvim_get_current_win()
      local app_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(app_buf, 0, 1, false, { "local a = 999 -- unsaved edit" })
      assert(vim.bo[app_buf].modified == true)

      local c_app = assert(comments.create_comment({
        ws_id = ws.id,
        buf = app_buf,
        start_line = 3,
        end_line = 3,
        text = "Check line 3 in dirty app.lua",
      }))
      local c_helper = assert(comments.create_comment({
        ws_id = ws.id,
        file = "helper.lua",
        start_line = 3,
        end_line = 3,
        text = "Check line 3 in unopened helper.lua",
      }))

      local st = assert(comments.open_dock())
      local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)

      -- Case 1: target file (app.lua) is already open with [+] edits -> reuse window, keep edits!
      vim.api.nvim_feedkeys(cr, "tx", false)
      local view1 = assert(comments.current_float())
      assert(view1.mode == "view" and view1.comment_id == c_app.id)
      assert(view1.origin_win == app_win, "must reuse already-open window")
      assert(vim.bo[app_buf].modified == true, "must never reload/drop unsaved [+] edits")
      assert(vim.api.nvim_buf_get_lines(app_buf, 0, 1, false)[1] == "local a = 999 -- unsaved edit")
      assert(vim.api.nvim_win_get_cursor(app_win)[1] == 3)
      view1.close({ restore_focus = true })

      -- Case 2: target file (helper.lua) is unopened while app.lua is [+] dirty -> split safely!
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys("j" .. cr, "tx", false)
      local view2 = assert(comments.current_float())
      assert(view2.mode == "view" and view2.comment_id == c_helper.id)
      assert(view2.origin_win ~= app_win, "must split rather than overwriting dirty [+] window")
      assert(view2.origin_win ~= st.win, "must never hijack Comment Dock window")
      assert(vim.api.nvim_win_is_valid(app_win) and vim.api.nvim_win_get_buf(app_win) == app_buf)
      assert(vim.bo[app_buf].modified == true)
      local helper_buf = vim.api.nvim_win_get_buf(view2.origin_win)
      assert(vim.api.nvim_buf_get_name(helper_buf):match("helper%.lua$"))
      assert(vim.api.nvim_win_get_cursor(view2.origin_win)[1] == 3)
      assert(vim.api.nvim_win_is_valid(st.win) and vim.wo[st.win].winfixbuf == true)
      view2.close({ restore_focus = true })

      -- Case 3: clean main edit window -> opens directly without creating an extra split.
      vim.api.nvim_win_close(view2.origin_win, true)
      vim.bo[app_buf].modified = false
      local win_count_before = #vim.api.nvim_tabpage_list_wins(0)
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys(cr, "tx", false)
      local view3 = assert(comments.current_float())
      assert(view3.mode == "view" and view3.comment_id == c_helper.id)
      assert(view3.origin_win == app_win, "clean main window must be reused without extra split")
      assert(#vim.api.nvim_tabpage_list_wins(0) == win_count_before + 1)
      view3.close({ restore_focus = true })

      local c_base = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        source_type = "diff",
        side = "base",
        base_ref = "HEAD",
        start_line = 2,
        end_line = 2,
        text = "Base comment for configure contract",
      }))
      local calls = {}
      comments.configure({
        open_review_comment = function(c)
          table.insert(calls, c.id)
          return { win = app_win, buf = app_buf }, nil
        end,
      })
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys("j" .. cr, "tx", false)
      local view4 = assert(comments.current_float())
      assert(view4.comment_id == c_base.id and calls[1] == c_base.id)
      view4.close({ restore_focus = true })

      comments.configure({})
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys(cr, "tx", false)
      assert(comments.current_float() == nil)
    end)
  end
)

test(
  "cross-file dispatch isolates Threads, blocks N=0, keeps focus, deduplicates, and relocates",
  function()
    with_workspace("dock-dispatch", {
      rules = {
        {
          contains = "Subset A",
          reply = "[C-1] Updated app.lua variable.\n[C-2] Guarded helper.lua input.",
        },
        {
          contains = "Subset B",
          reply = "[C-3] Cleaned up helper return.",
        },
      },
    }, function(ws, repo)
      local comments = require("pide.comments")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local code_win = vim.api.nvim_get_current_win()

      local th1 = assert(thread.create({ ws_id = ws.id, title = "Thread One" }))

      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "Subset A: rename b",
        selected = true,
      }))
      local c2 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "helper.lua",
        start_line = 3,
        end_line = 3,
        text = "Subset A: check nil x",
        selected = true,
      }))
      local c3 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "helper.lua",
        start_line = 5,
        end_line = 5,
        text = "Subset B: export type",
        selected = false,
      }))

      local app_buf = vim.api.nvim_win_get_buf(code_win)
      vim.api.nvim_buf_set_lines(app_buf, 1, 2, false, { "local b = 999 -- rewritten" })

      local res_a, err_a = comments.send_comments({
        ws_id = ws.id,
        target_thread_id = th1.id,
      })
      assert(res_a ~= nil, tostring(err_a))
      assert(#res_a.comment_ids == 2 and c1.anchor == "outdated")
      assert(vim.api.nvim_get_current_win() == code_win and ui.active_thread_id() == nil)

      wait_for(function()
        return c1.confirmation == "pending" and c2.confirmation == "pending"
      end, 5000, "waiting for [C-1]/[C-2] replies")
      assert(th1.messages[1].text:find("!outdated", 1, true))
      assert(th1.status == "unread")
      assert(c1.messages[2].text == "Updated app.lua variable.")
      assert(c2.messages[2].text == "Guarded helper.lua input.")

      local n0, n0_err = comments.send_comments({ ws_id = ws.id, create_new_thread = true })
      assert(n0 == nil and n0_err == "no sendable comments" and #thread.list(ws.id) == 1)

      local st = assert(comments.open_dock())
      assert(comments.toggle_selected(c3.id, ws.id))
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys("T", "tx", false)
      local picker = assert(ui.floats.active_floats()[1])
      picker.move(1)
      picker.move(1)
      picker.confirm()

      vim.api.nvim_feedkeys("s", "tx", false)
      assert(#thread.list(ws.id) == 2 and vim.api.nvim_get_current_win() == st.win)
      assert(ui.active_thread_id() == nil)
      wait_for(function()
        return c3.confirmation == "pending"
      end, 5000, "waiting for [C-3] reply on Thread 2")
      assert(c3.target_thread_id ~= th1.id and c3.messages[2].text == "Cleaned up helper return.")

      assert(thread.send(th1.id, "HOLD:busy"))
      wait_for(function()
        return th1.status == "running"
      end, 3000)

      local c4 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 4,
        end_line = 4,
        text = "Dedupe check",
      }))
      local first_q = assert(comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c4.id },
        target_thread_id = th1.id,
      }))
      assert(first_q.queued == true and comments.runtime_status(ws.id, c4.id) == "queued")
      local dup1, dup1_err = comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c4.id },
        target_thread_id = th1.id,
      })
      assert(dup1 == nil and dup1_err == "duplicate_queue_item" and #th1.queue.follow_up == 1)

      assert(thread.stop(th1.id))
    end)
  end
)

test(
  "parse_comment_replies handles formatted tags, unknown tags, and untagged Turn summary fallback",
  function()
    local comments = require("pide.comments")

    local reply = table.concat({
      "Intro prose mentioning [C-2] inline should not split.",
      "### [C-1]",
      "Renamed local variable.",
      "Added nil guard.",
      "**[C-99]**: Unrelated tag must be ignored and close C-1.",
      "Should not leak into C-1 or C-2.",
      "- [C-2]：→ Extracted helper cleanly.",
    }, "\n")

    local parsed, matched, meta = comments.protocol.parse_comment_replies(
      reply,
      { "C-1", "C-2", "C-3" },
      { thread_label = "Thread #1" }
    )
    assert(matched["C-1"] == true)
    assert(parsed["C-1"] == "Renamed local variable.\nAdded nil guard.")
    assert(matched["C-2"] == true)
    assert(parsed["C-2"] == "→ Extracted helper cleanly.")
    assert(matched["C-3"] == false and parsed["C-3"] == nil)
    assert(meta.untagged == false)

    local dup_parsed, dup_matched, dup_meta = comments.protocol.parse_comment_replies(
      "[C-1] First\n[C-1] Second",
      { "C-1" },
      { thread_label = "Thread #1" }
    )
    assert(dup_matched["C-1"] == false and dup_parsed["C-1"] == nil)
    assert(dup_meta.duplicate_ids["C-1"] == true)

    local raw_parsed, raw_matched, raw_meta = comments.protocol.parse_comment_replies(
      "Plain summary without tags.",
      { "C-1", "C-2" },
      { thread_label = "Thread #1" }
    )
    assert(raw_meta.untagged == true)
    assert(raw_matched["C-1"] == false)
    assert(raw_parsed["C-1"]:find("Thread #1", 1, true))
    assert(raw_parsed["C-2"] == raw_parsed["C-1"])

    -- End-to-end untagged reply from Mock Pi enters pending with concise Turn summary fallback.
    with_workspace("dock-untagged", {
      rules = {
        {
          contains = "UNTAGGED_CASE",
          reply = "All requested changes were implemented across the codebase cleanly "
            .. "without explicit section tags.",
        },
      },
    }, function(ws)
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "UntaggedThread" }))
      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "UNTAGGED_CASE item one",
      }))
      local c2 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "helper.lua",
        start_line = 2,
        end_line = 2,
        text = "UNTAGGED_CASE item two",
      }))

      assert(comments.send_comments({ ws_id = ws.id, target_thread_id = th.id }))
      wait_for(function()
        return c1.confirmation == "pending" and c2.confirmation == "pending"
      end, 5000, "waiting for untagged fallback replies")

      assert(#c1.messages == 2 and c1.messages[2].role == "agent")
      assert(c1.messages[2].text:find("All requested changes", 1, true))
      assert(c1.messages[2].text:find("UntaggedThread", 1, true))
      assert(#c2.messages == 2 and c2.messages[2].role == "agent")
      assert(c2.messages[2].text == c1.messages[2].text)
      assert(c1.confirmation == "pending" and c2.confirmation == "pending")
    end)
  end
)

test(
  "multi-turn follow-up round 2 omits prior history on same Thread and keeps all 4 turns intact",
  function()
    with_workspace("dock-multiturn", {
      rules = {
        {
          contains = "ROUND_TWO_FOLLOWUP",
          reply = "[C-1] Round 2 reply: added edge-case unit tests.",
        },
        {
          contains = "ROUND_ONE_INITIAL",
          reply = "[C-1] Round 1 reply: refactored function body.",
        },
      },
    }, function(ws)
      local comments = require("pide.comments")
      local thread = require("pide.thread")

      local th1 = assert(thread.create({ ws_id = ws.id, title = "MainThread" }))
      local th2 = assert(thread.create({ ws_id = ws.id, title = "OtherThread" }))

      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "ROUND_ONE_INITIAL question alpha",
      }))

      assert(comments.send_comments({ ws_id = ws.id, target_thread_id = th1.id }))
      wait_for(function()
        return c1.confirmation == "pending" and #c1.messages == 2
      end, 5000, "waiting for round 1 reply")
      assert(c1.messages[2].text == "Round 1 reply: refactored function body.")

      -- Append round-2 follow-up draft.
      assert(comments.set_follow_up(c1.id, "ROUND_TWO_FOLLOWUP please add tests"))

      -- Same-thread prompt must omit earlier round-1 history; different-thread prompt includes it.
      local same_prompt = comments.protocol.format_batch_prompt({ c1 }, th1)
      assert(same_prompt:find("ROUND_TWO_FOLLOWUP", 1, true))
      assert(not same_prompt:find("ROUND_ONE_INITIAL", 1, true))
      assert(not same_prompt:find("refactored function body", 1, true))

      local diff_prompt = comments.protocol.format_batch_prompt({ c1 }, th2)
      assert(diff_prompt:find("ROUND_TWO_FOLLOWUP", 1, true))
      assert(diff_prompt:find("Prior context:", 1, true))
      assert(diff_prompt:find("ROUND_ONE_INITIAL", 1, true))

      -- Resend round 2 to the same Thread via Dock `s`.
      local st = assert(comments.open_dock())
      st.target_mode = "thread"
      st.target_thread_id = th1.id
      comments.refresh_dock()
      vim.api.nvim_feedkeys("s", "tx", false)

      wait_for(function()
        return #c1.messages == 4 and c1.confirmation == "pending"
      end, 5000, "waiting for round 2 reply")

      assert(
        c1.messages[1].role == "user" and c1.messages[1].text == "ROUND_ONE_INITIAL question alpha"
      )
      assert(
        c1.messages[2].role == "agent"
          and c1.messages[2].text == "Round 1 reply: refactored function body."
      )
      assert(
        c1.messages[3].role == "user"
          and c1.messages[3].text == "ROUND_TWO_FOLLOWUP please add tests"
      )
      assert(
        c1.messages[4].role == "agent"
          and c1.messages[4].text == "Round 2 reply: added edge-case unit tests."
      )
      assert(c1.draft_follow_up == nil and c1.selected == false and c1.confirmation == "pending")

      local dock_text = helpers.buf_text(st.buf)
      assert(dock_text:find("4 turns", 1, true), "Dock must show multi-turn badge")
      assert(dock_text:find("Agent: Round 2 reply", 1, true), "Dock must show latest Agent summary")
    end)
  end
)

test(
  "Resolved excludes sends, Reopen restores pending, Dismissed clears anchor/Dock, t opens Thread",
  function()
    with_workspace("dock-lifecycle", {
      rules = {
        {
          contains = "LIFECYCLE_MSG",
          reply = "[C-1] Handled lifecycle comment.",
        },
      },
    }, function(ws, repo)
      local comments = require("pide.comments")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local app_buf = vim.api.nvim_get_current_buf()
      local th1 = assert(thread.create({ ws_id = ws.id, title = "LifecycleThread" }))

      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        buf = app_buf,
        start_line = 2,
        end_line = 2,
        text = "LIFECYCLE_MSG fix line 2",
      }))
      assert(comments.send_comments({ ws_id = ws.id, target_thread_id = th1.id }))
      wait_for(function()
        return c1.confirmation == "pending" and #c1.messages == 2
      end, 5000)

      -- Add follow-up draft, then press `r` in Dock to Resolve: keeps follow-up, clears selected.
      assert(comments.set_follow_up(c1.id, "Temporary follow-up"))
      local st = assert(comments.open_dock())
      vim.api.nvim_feedkeys("r", "tx", false)
      assert(c1.confirmation == "resolved")
      assert(c1.draft_follow_up == "Temporary follow-up" and c1.selected == false)
      assert(comments.is_sendable(c1) == false)

      -- Folded anchor stays visible in app.lua with check sign.
      local marks = comments.get_anchor_extmarks(app_buf)
      assert(#marks == 1 and vim.trim(marks[1][4].sign_text or "") == "✓")

      -- Subsequent send_comments permanently excludes Resolved comment even if explicitly listed.
      local res_blk, err_blk = comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c1.id },
        target_thread_id = th1.id,
      })
      assert(res_blk == nil and err_blk == "no sendable comments")

      -- `R` in Dock Reopens comment, restoring preserved follow-up without mutating history.
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys("R", "tx", false)
      assert(c1.confirmation == "pending" and #c1.messages == 2)
      assert(c1.draft_follow_up == "Temporary follow-up")
      assert(comments.is_sendable(c1) == true)
      assert(comments.set_follow_up(c1.id, "Follow-up after reopen"))
      assert(comments.is_sendable(c1) == true)

      -- `t` in Dock opens target Thread tab and Thread winbar shows Comments(1).
      vim.api.nvim_feedkeys("t", "tx", false)
      assert(ui.active_thread_id() == th1.id)
      local layout = assert(ui.current_thread_windows())
      assert(vim.wo[layout.twin].winbar:find("Comments(1)", 1, true))
      assert(vim.wo[layout.twin].winbar:find("_click_toggle", 1, true))

      -- `d` in Dock dismisses comment: removes Dock item & extmark anchor, keeps Thread history.
      local msg_count_before = #th1.messages
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys("d", "tx", false)
      assert(c1.persisted == "dismissed" and c1.selected == false)
      assert(#comments.get_anchor_extmarks(app_buf) == 0, "dismiss must clear extmark anchor")
      assert(#st.entries == 0, "dismiss must remove item from Dock")
      assert(#th1.messages == msg_count_before, "dismiss must never alter target Thread history")
      assert(vim.wo[layout.twin].winbar:find("Comments(0)", 1, true))
    end)
  end
)

test("dual-path rollback restores draft and follow-up on withdraw and stop", function()
  with_workspace("dock-rollback", {
    rules = {
      {
        contains = "SEED_ROUND_ONE",
        reply = "[C-2] Seeded round 1 answer.",
      },
    },
  }, function(ws)
    local comments = require("pide.comments")
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "RollbackThread" }))
    -- Seed system queue to ensure rollback never touches queue.system.
    table.insert(th.queue.system, { id = "sys-1", text = "keep-system" })

    local c_init = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "Initial draft text",
    }))
    local c_fu = assert(comments.create_comment({
      ws_id = ws.id,
      file = "helper.lua",
      start_line = 2,
      end_line = 2,
      text = "SEED_ROUND_ONE base question",
    }))

    -- Complete round 1 on c_fu so it has [user1, agent1].
    assert(comments.send_comments({
      ws_id = ws.id,
      comment_ids = { c_fu.id },
      target_thread_id = th.id,
    }))
    wait_for(function()
      return c_fu.confirmation == "pending" and #c_fu.messages == 2
    end, 5000)

    local function queue_both_and_verify(steer_mode)
      assert(comments.set_follow_up(c_fu.id, "Unconsumed follow-up text"))
      assert(c_init.persisted == "draft" and c_init.selected == true)

      assert(thread.send(th.id, "HOLD:block"))
      wait_for(function()
        return th.status == "running"
      end, 3000)

      local res = assert(comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c_init.id, c_fu.id },
        target_thread_id = th.id,
        steer = steer_mode == true,
      }))
      assert(res.queued == true)
      assert(res.lane == (steer_mode and "steering" or "follow_up"))
      assert(comments.runtime_status(ws.id, c_init.id) == "queued")
      assert(comments.runtime_status(ws.id, c_fu.id) == "queued")
      assert(c_init.persisted == "sent" and c_init.selected == false)
      assert(#c_fu.messages == 3 and c_fu.draft_follow_up == nil and c_fu.selected == false)
    end

    local function assert_both_rolled_back(label)
      assert(c_init.persisted == "draft", label .. ": initial comment must return to draft")
      assert(c_init.selected == true, label .. ": initial comment must re-select")
      assert(c_init.confirmation == nil, label .. ": initial confirmation must be nil")
      assert(c_init.target_thread_id == nil, label .. ": initial target_thread_id must clear")
      assert(#c_init.messages == 1 and c_init.messages[1].text == "Initial draft text")
      assert(comments.runtime_status(ws.id, c_init.id) == nil)

      assert(c_fu.persisted == "sent", label .. ": follow-up comment stays sent")
      assert(#c_fu.messages == 2, label .. ": only trailing unconsumed user msg may be popped")
      assert(c_fu.messages[1].text == "SEED_ROUND_ONE base question")
      assert(c_fu.messages[2].role == "agent" and c_fu.messages[2].text == "Seeded round 1 answer.")
      assert(c_fu.draft_follow_up == "Unconsumed follow-up text")
      assert(c_fu.selected == true, label .. ": follow-up must re-select")
      assert(c_fu.confirmation == "pending", label .. ": follow-up must restore pending")
      assert(c_fu.target_thread_id == th.id)
      assert(comments.runtime_status(ws.id, c_fu.id) == nil)
      assert(#th.queue.system == 1 and th.queue.system[1].id == "sys-1")
    end

    local st = assert(comments.open_dock())

    -- Path 1: withdraw_queue_item (follow_up lane).
    queue_both_and_verify(false)
    local dock_q_text = helpers.buf_text(st.buf)
    assert(dock_q_text:find("[Queued]", 1, true), "Dock must show Queued badge while in queue")
    assert(thread.withdraw_queue_item(th.id, "follow_up", 1))
    assert_both_rolled_back("withdraw_queue_item")
    assert(thread.stop(th.id))

    -- Path 2: stop (steering lane).
    queue_both_and_verify(true)
    assert(thread.stop(th.id))
    assert_both_rolled_back("stop")
  end)
end)

test("Dock e edits draft and S steers queued batch to completion", function()
  with_workspace("dock-steer-edit", {
    rules = {
      {
        contains = "SLOW_PRELUDE",
        delay_ms = 3000,
        reply = "prelude complete",
      },
      {
        contains = "Edited via Dock e",
        reply = "[C-1] Steered queued reply received cleanly.",
      },
    },
  }, function(ws)
    local comments = require("pide.comments")
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "SteerThread" }))
    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Initial before e",
    }))

    local st = assert(comments.open_dock())
    st.target_mode = "thread"
    st.target_thread_id = th.id
    comments.refresh_dock()

    vim.api.nvim_set_current_win(st.win)
    vim.api.nvim_feedkeys("e", "tx", false)
    local ed = assert(comments.current_float())
    assert(ed.mode == "edit_draft" and ed.comment_id == c1.id)
    vim.api.nvim_buf_set_lines(ed.buf, 0, -1, false, { "Edited via Dock e" })
    ed.save()
    comments.close_float({ restore_focus = true })
    assert(c1.messages[1].text == "Edited via Dock e")

    assert(thread.send(th.id, "SLOW_PRELUDE"))
    wait_for(function()
      return th.status == "running"
    end, 3000)

    vim.api.nvim_set_current_win(st.win)
    vim.api.nvim_feedkeys("S", "tx", false)
    assert(comments.runtime_status(ws.id, c1.id) == "queued" and #th.queue.steering == 1)

    wait_for(function()
      return c1.confirmation == "pending" and #c1.messages == 2
    end, 15000, "waiting for queued steer batch to complete")
    assert(comments.runtime_status(ws.id, c1.id) == nil)
    assert(c1.messages[2].text == "Steered queued reply received cleanly.")
  end)
end)

test("queued/processing comments block resolve, follow-up, and is_sendable", function()
  with_workspace("dock-inflight-guards", function(ws, repo)
    local comments = require("pide.comments")
    local thread = require("pide.thread")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local th = assert(thread.create({ ws_id = ws.id, title = "BusyThread" }))
    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Queued comment guard test",
    }))

    assert(thread.send(th.id, "HOLD:busy"))
    wait_for(function()
      return th.status == "running"
    end, 3000)

    local sent = assert(comments.send_comments({
      ws_id = ws.id,
      comment_ids = { c1.id },
      target_thread_id = th.id,
    }))
    assert(sent.queued == true and comments.runtime_status(ws.id, c1.id) == "queued")
    assert(comments.is_sendable(c1) == false)

    local res_r = comments.set_resolved(c1.id, ws.id)
    local res_fu = comments.set_follow_up(c1.id, "blocked follow-up", ws.id)
    assert(res_r == nil and res_fu == nil)
    assert(c1.confirmation == nil and c1.draft_follow_up == nil)

    assert(thread.stop(th.id))
  end)
end)

test(
  "cross-workspace send_comments resolves target inside ws2 and rejects ws1 target_thread_id",
  function()
    with_workspace("dock-xws", function(ws1, _, ctx)
      local comments = require("pide.comments")
      local thread = require("pide.thread")
      local ui = require("pide.ui")
      local workspace = require("pide.workspace")

      local repo2 = helpers.make_git_repo(ctx.run_dir, "repo-2")
      local ws2 = assert(workspace.open_default(repo2, { silent = true }))

      -- Make ws1 active and show th1 in views so ui.active_thread_id() == th1.id.
      assert(workspace.switch(ws1.id))
      local th1 = assert(thread.create({ ws_id = ws1.id, title = "WS1Thread" }))
      assert(ui.open_thread(th1.id))

      local c_ws2 = assert(comments.create_comment({
        ws_id = ws2.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "Workspace 2 comment",
      }))

      -- Explicit target_thread_id from ws1 must be rejected for ws2 send.
      local bad, bad_err = comments.send_comments({
        ws_id = ws2.id,
        target_thread_id = th1.id,
        notify = false,
      })
      assert(bad == nil and bad_err == "target thread belongs to a different workspace")
      assert(c_ws2.persisted == "draft" and c_ws2.selected == true)
      assert(#thread.list(ws2.id) == 0)

      -- Implicit target resolution with ws_id = ws2.id must create a Thread inside ws2.id.
      local res, send_err = comments.send_comments({
        ws_id = ws2.id,
        notify = false,
      })
      assert(res ~= nil, tostring(send_err))
      assert(res.thread.ws_id == ws2.id and res.thread.id ~= th1.id)
      assert(#thread.list(ws2.id) == 1 and #thread.list(ws1.id) == 1)

      wait_for(function()
        return c_ws2.confirmation == "pending"
      end, 5000, "waiting for ws2 comment reply")

      -- A second ws2 send while ws1's th1 is still active reuses ws2's existing Thread.
      local c_ws2_b = assert(comments.create_comment({
        ws_id = ws2.id,
        file = "helper.lua",
        start_line = 2,
        end_line = 2,
        text = "Workspace 2 follow-on comment",
      }))
      local res2, send_err2 = comments.send_comments({
        ws_id = ws2.id,
        notify = false,
      })
      assert(res2 ~= nil, tostring(send_err2))
      assert(res2.thread.id == res.thread.id and #thread.list(ws2.id) == 1)
      wait_for(function()
        return c_ws2_b.confirmation == "pending"
      end, 5000, "waiting for second ws2 comment reply")
    end)
  end
)

test("Dock a opens dispatch mode picker into unified subagent float", function()
  with_workspace("dock-subagent-picker", {}, function(ws)
    local comments = require("pide.comments")
    local ui = require("pide.ui")

    assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "DOCK_SUBAGENT refactor line 2",
    }))
    assert(comments.create_comment({
      ws_id = ws.id,
      file = "helper.lua",
      start_line = 3,
      end_line = 3,
      text = "DOCK_SUBAGENT guard nil x",
    }))

    local st = assert(comments.open_dock())
    vim.api.nvim_set_current_win(st.win)
    vim.api.nvim_feedkeys("a", "tx", false)

    local picker = assert(ui.floats.active_floats()[1], "Dock `a` must open dispatch mode picker")
    local picker_text = helpers.buf_text(picker.buf)
    assert(picker_text:find("Combined task", 1, true))
    assert(picker_text:find("Fan-out per comment", 1, true))

    picker.move(1)
    picker.confirm()
    local form = assert(ui.floats.active_floats()[1], "picker must open unified subagent float")
    local form_text = helpers.buf_text(form.buf)
    assert(form_text:find("fanout", 1, true))
    assert(form_text:find("comments=2", 1, true))
    form.cancel()
  end)
end)

test("Dock <CR> and t jump to cross-workspace execution worktree and child thread", function()
  with_workspace("dock-subagent-jump", {
    rules = {
      {
        contains = "DOCK_SUBAGENT",
        reply = "[C-1] Subagent updated app.lua in worktree.",
      },
    },
  }, function(ws, _, ctx)
    local comments = require("pide.comments")
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    local wt_base = ctx.run_dir .. "/worktrees"
    vim.fn.mkdir(wt_base, "p")

    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "DOCK_SUBAGENT refactor line 2",
    }))

    local st = assert(comments.open_dock())
    local res, err = comments.dispatch_subagent(ws.id, { c1.id }, {
      mode = "combined",
      worktree_base = wt_base,
      silent = true,
    })
    assert(res ~= nil and err == nil, tostring(err))
    wait_for(function()
      return c1.confirmation == "pending" and #c1.messages == 2
    end, 8000, "waiting for Dock cross-workspace subagent reply")

    comments.refresh_dock()
    local dock_text = helpers.buf_text(st.buf)
    assert(dock_text:find("! Worktree:", 1, true), "Dock must flag cross-workspace worktree edits")

    local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
    vim.api.nvim_set_current_win(st.win)
    vim.api.nvim_feedkeys(cr, "tx", false)
    assert(workspace.current().id == res.run.execution_workspace_id)
    local view = assert(comments.current_float())
    assert(view.mode == "view" and view.comment_id == c1.id)
    assert(helpers.buf_text(view.buf):find("Worktree:", 1, true))
    view.close({ restore_focus = true })

    assert(workspace.switch(ws.id))
    st = assert(comments.current_dock())
    vim.api.nvim_set_current_win(st.win)
    vim.api.nvim_feedkeys("t", "tx", false)
    assert(ui.active_thread_id() == res.thread.id)
    assert(workspace.current().id == res.run.execution_workspace_id)
  end)
end)

test(
  "Dock <CR> jumps to execution_file for base/ref comments and falls back to review_opener",
  function()
    with_workspace("dock-base-worktree-jump", {
      rules = {
        {
          contains = "BASE_WORKTREE",
          reply = "[C-1] Addressed base-side comment in execution worktree.",
        },
      },
    }, function(ws, repo, ctx)
      local comments = require("pide.comments")
      local subagents = require("pide.subagents")
      local workspace = require("pide.workspace")

      local wt_base = ctx.run_dir .. "/worktrees"
      vim.fn.mkdir(wt_base, "p")
      local head_sha = helpers.git(repo, "rev-parse", "HEAD")

      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        source_type = "diff",
        side = "base",
        base_ref = head_sha,
        start_line = 2,
        end_line = 2,
        text = "BASE_WORKTREE verify execution jump",
      }))

      local review_opener_calls = 0
      comments.configure({
        open_review_comment = function()
          review_opener_calls = review_opener_calls + 1
          return true
        end,
      })

      local res, err = comments.dispatch_subagent(ws.id, { c1.id }, {
        mode = "combined",
        worktree_base = wt_base,
        silent = true,
      })
      assert(res ~= nil and err == nil, tostring(err))
      wait_for(function()
        return c1.confirmation == "pending" and #c1.messages == 2
      end, 8000, "waiting for base-side cross-workspace subagent reply")

      local st = assert(comments.open_dock())
      local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys(cr, "tx", false)
      assert(
        workspace.current().id == res.run.execution_workspace_id,
        "Dock <CR> must jump to execution_file for base comments when worktree is available"
      )
      assert(
        review_opener_calls == 0,
        "review_opener must not run when execution_file is available"
      )
      local view = assert(comments.current_float())
      view.close({ restore_focus = true })

      assert(workspace.switch(ws.id))
      assert(subagents.get(res.run.run_id).status == "completed")
      assert(workspace.archive(res.run.execution_workspace_id, { force = true }))

      st = assert(comments.current_dock())
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys(cr, "tx", false)
      assert(
        review_opener_calls == 1,
        "Dock <CR> must fall back to review_opener when worktree is unavailable"
      )
    end)
  end
)

test(
  "Dock and Float preserve saved follow-up across Resolve and Reopen without confirmation dialog",
  function()
    with_workspace("dock-resolve-preserve-fu", {
      rules = {
        { contains = "INIT_Q", reply = "[C-1] Initial answer." },
        { contains = "PRESERVED_FOLLOWUP", reply = "[C-1] Follow-up answer." },
      },
    }, function(ws, repo)
      local comments = require("pide.comments")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local th = assert(thread.create({ ws_id = ws.id, title = "PreserveFuThread" }))
      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "INIT_Q check line 2",
      }))

      assert(comments.send_comments({ ws_id = ws.id, target_thread_id = th.id, notify = false }))
      wait_for(function()
        return c1.confirmation == "pending" and #c1.messages == 2
      end, 5000)

      assert(comments.set_follow_up(c1.id, "PRESERVED_FOLLOWUP verify nil"))
      local st = assert(comments.open_dock())
      vim.api.nvim_set_current_win(st.win)

      -- Resolve via Dock `r` succeeds directly with no extra confirmation dialog.
      vim.api.nvim_feedkeys("r", "tx", false)
      assert(#ui.floats.active_floats() == 0, "normal Resolve must not open a confirmation dialog")
      assert(c1.confirmation == "resolved" and c1.selected == false)
      assert(c1.draft_follow_up == "PRESERVED_FOLLOWUP verify nil")

      local resolved_dock = helpers.buf_text(st.buf)
      assert(resolved_dock:find("[Resolved]", 1, true) ~= nil)
      assert(resolved_dock:find("Follow-up: PRESERVED_FOLLOWUP", 1, true) ~= nil)
      assert(resolved_dock:find("Selected: 0", 1, true) ~= nil)

      -- Open view float while resolved: displays preserved follow-up and blocks `e`.
      local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
      vim.api.nvim_feedkeys(cr, "tx", false)
      local view = assert(comments.current_float())
      assert(view.mode == "view")
      local view_text = helpers.buf_text(view.buf)
      assert(view_text:find("PRESERVED_FOLLOWUP verify nil", 1, true) ~= nil)
      assert(view_text:find("preserved, reopen to edit/send", 1, true) ~= nil)
      vim.api.nvim_feedkeys("e", "tx", false)
      assert(comments.current_float().mode == "view")

      -- Reopen via float `R`, then `e` opens follow-up editor prefilled with preserved text.
      vim.api.nvim_feedkeys("R", "tx", false)
      assert(c1.confirmation == "pending" and c1.draft_follow_up == "PRESERVED_FOLLOWUP verify nil")
      vim.api.nvim_feedkeys("e", "tx", false)
      local ed = assert(comments.current_float())
      assert(ed.mode == "follow_up")
      assert(helpers.buf_text(ed.buf) == "PRESERVED_FOLLOWUP verify nil")
      ed.cancel()

      -- Re-select via Dock `<Space>` and send via `s`.
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys(" s", "tx", false)
      wait_for(function()
        return #c1.messages == 4 and c1.confirmation == "pending"
      end, 6000, "waiting for preserved follow-up reply")
      assert(c1.messages[3].text == "PRESERVED_FOLLOWUP verify nil")
      assert(c1.messages[4].text == "Follow-up answer.")
    end)
  end
)

test("Dock shows Processing on immediate send and Unverified notice on partial reply", function()
  with_workspace("dock-processing-unverified", {
    rules = {
      {
        contains = "DOCK_PARTIAL",
        turns = {
          {
            delay_ms = 220,
            tool_call = { name = "read", path = "app.lua", delay_ms = 120 },
            reply = "Checking app.lua",
          },
          {
            reply = "[C-1] Handled C-1 only.",
          },
        },
      },
    },
  }, function(ws)
    local comments = require("pide.comments")
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "DockStatusThread" }))
    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "DOCK_PARTIAL one",
    }))
    local c2 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "helper.lua",
      start_line = 2,
      end_line = 2,
      text = "DOCK_PARTIAL two",
    }))

    local st = assert(comments.open_dock())
    st.target_mode = "thread"
    st.target_thread_id = th.id
    comments.refresh_dock()

    vim.api.nvim_set_current_win(st.win)
    vim.api.nvim_feedkeys("s", "tx", false)
    local live_text = helpers.buf_text(st.buf)
    assert(live_text:find("[Processing]", 1, true) ~= nil)
    assert(comments.set_resolved(c1.id, ws.id) == nil)
    assert(comments.set_resolved(c2.id, ws.id) == nil)

    wait_for(function()
      return th.status ~= "running" and c1.confirmation == "pending"
    end, 10000, "waiting for Dock partial reply")

    comments.refresh_dock()
    local final_text = helpers.buf_text(st.buf)
    assert(final_text:find("! Unverified:", 1, true) ~= nil)
    assert(#c1.messages == 2 and #c2.messages == 1 and c2.confirmation == nil)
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

print(string.format("comment dock tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
