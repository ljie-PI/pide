local pide = require("pide")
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
  "<leader>ar toggles Dock, hides IDs, highlights multi-line records, and j/k never jumps code",
  function()
    with_workspace("dock-ui", function(ws, repo)
      local comments = require("pide.comments")
      local dock = require("pide.comment_dock")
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

      -- Toggle open via <leader>ar.
      keys.arm_leader_seq()
      keys.dispatch_key("r")
      local st = assert(dock.current(), "Dock must open on <leader>ar")
      assert(vim.api.nvim_get_current_win() == st.win)
      assert(vim.w[st.win].pide_panel == true)
      assert(vim.wo[st.win].winfixbuf == true)
      assert(vim.wo[st.win].winfixwidth == true)
      assert(vim.wo[st.win].cursorline == false)
      assert(vim.bo[st.buf].buftype == "nofile")
      assert(vim.bo[st.buf].modifiable == false)
      assert(vim.api.nvim_buf_get_name(st.buf) == "pide://comments")

      local lines = vim.api.nvim_buf_get_lines(st.buf, 0, -1, false)
      local full_text = table.concat(lines, "\n")
      assert(full_text:find("Target:", 1, true), "header must show target")
      assert(full_text:find("Selected: 1", 1, true), "header must show selected count")
      assert(not full_text:find("C-1", 1, true), "Dock must never display Comment ID C-1")
      assert(not full_text:find("C-2", 1, true), "Dock must never display Comment ID C-2")
      assert(not full_text:find("[Locate]", 1, true), "Dock must have no inline buttons")
      assert(not full_text:find("[View Thread]", 1, true), "Dock must have no inline buttons")
      assert(full_text:find("[x] [Draft]", 1, true), "sendable draft must show checkbox")
      assert(full_text:find("     [Resolved]", 1, true), "resolved item must have no checkbox")
      -- Display truncation must not mutate stored comment text.
      assert(c1.messages[1].text == vim.trim(long_text))

      -- Verify multi-line extmark line_hl_group covers entire span of entry 1.
      local e1 = st.entries[1]
      local e2 = st.entries[2]
      assert(e1.end_row > e1.start_row, "each Dock entry must span multiple lines")
      local marks1 = vim.api.nvim_buf_get_extmarks(st.buf, dock.NS, 0, -1, { details = true })
      assert(#marks1 == (e1.end_row - e1.start_row + 1))
      for idx, m in ipairs(marks1) do
        assert(m[2] == (e1.start_row - 1) + (idx - 1))
        assert(m[4].line_hl_group == dock.HL_SELECTED)
      end

      -- j moves multi-line highlight to entry 2 without switching code buffer or cursor.
      vim.api.nvim_feedkeys("j", "tx", false)
      assert(st.selected_idx == 2)
      assert(vim.api.nvim_win_get_buf(code_win) == code_buf)
      assert(vim.api.nvim_win_get_cursor(code_win)[1] == 1)
      local marks2 = vim.api.nvim_buf_get_extmarks(st.buf, dock.NS, 0, -1, { details = true })
      assert(#marks2 == (e2.end_row - e2.start_row + 1))
      assert(marks2[1][2] == e2.start_row - 1)

      -- Space on Resolved item does not select it.
      vim.api.nvim_feedkeys(" ", "tx", false)
      assert(c2.selected == false)

      -- k moves back to entry 1 and Space toggles selection off (Selected: 0).
      vim.api.nvim_feedkeys("k ", "tx", false)
      assert(st.selected_idx == 1 and c1.selected == false)
      local updated_text = table.concat(vim.api.nvim_buf_get_lines(st.buf, 0, -1, false), "\n")
      assert(updated_text:find("Selected: 0", 1, true))
      assert(updated_text:find("[ ] [Draft]", 1, true))

      -- q closes Dock and restores focus strictly to code_win.
      vim.api.nvim_feedkeys("q", "tx", false)
      assert(dock.current() == nil)
      assert(vim.api.nvim_get_current_win() == code_win)

      -- Re-open and toggle close via <leader>ar as well.
      keys.arm_leader_seq()
      keys.dispatch_key("r")
      assert(dock.current() ~= nil)
      keys.arm_leader_seq()
      keys.dispatch_key("r")
      assert(dock.current() == nil and vim.api.nvim_get_current_win() == code_win)
    end)
  end
)

test(
  "Dock <CR> protects dirty [+] buffers by reusing open file or splitting, and opens comment_view",
  function()
    with_workspace("dock-enter-dirty", function(ws, repo)
      local comments = require("pide.comments")
      local comment_float = require("pide.comment_float")
      local dock = require("pide.comment_dock")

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

      local st = assert(dock.open())
      local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)

      -- Case 1: target file (app.lua) is already open with [+] edits -> reuse window, keep edits!
      vim.api.nvim_feedkeys(cr, "tx", false)
      local view1 = assert(comment_float.current())
      assert(view1.mode == "view" and view1.comment_id == c_app.id)
      assert(view1.origin_win == app_win, "must reuse already-open window")
      assert(vim.bo[app_buf].modified == true, "must never reload/drop unsaved [+] edits")
      assert(vim.api.nvim_buf_get_lines(app_buf, 0, 1, false)[1] == "local a = 999 -- unsaved edit")
      assert(vim.api.nvim_win_get_cursor(app_win)[1] == 3)
      view1.close({ restore_focus = true })

      -- Case 2: target file (helper.lua) is unopened while app.lua is [+] dirty -> split safely!
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys("j" .. cr, "tx", false)
      local view2 = assert(comment_float.current())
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
      local view3 = assert(comment_float.current())
      assert(view3.mode == "view" and view3.comment_id == c_helper.id)
      assert(view3.origin_win == app_win, "clean main window must be reused without extra split")
      assert(#vim.api.nvim_tabpage_list_wins(0) == win_count_before + 1)
      view3.close({ restore_focus = true })

      -- Case 4: Base-side Dock <CR> uses comments.configure (overwrite, fallback, reset).
      assert(dock.set_review_opener == nil)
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
      assert(#st.entries == 3 and st.entries[3].id == c_base.id)

      local notices = {}
      local orig_notify = vim.notify
      vim.notify = function(msg, level)
        table.insert(notices, { msg = tostring(msg), level = level })
      end
      local ok_cfg, err_cfg = pcall(function()
        local calls = {}
        comments.configure({
          open_review_comment = function(c, target_ws)
            table.insert(calls, { tag = "v1", id = c.id, ws_id = target_ws and target_ws.id })
            return { win = app_win, buf = app_buf }, nil
          end,
          unknown_option = true,
        })
        assert(
          #notices == 1
            and notices[1].level == vim.log.levels.WARN
            and notices[1].msg:find("unknown_option", 1, true),
          "unknown comments.configure keys must emit WARN"
        )

        vim.api.nvim_set_current_win(st.win)
        vim.api.nvim_feedkeys("j" .. cr, "tx", false)
        local view4 = assert(comment_float.current())
        assert(view4.comment_id == c_base.id and view4.origin_win == app_win)
        assert(
          #calls == 1
            and calls[1].tag == "v1"
            and calls[1].id == c_base.id
            and calls[1].ws_id == ws.id
        )
        view4.close({ restore_focus = true })

        -- Second configure() idempotently overwrites the opener.
        comments.configure({
          open_review_comment = function(c)
            table.insert(calls, { tag = "v2", id = c.id })
            return { win = app_win, buf = app_buf }, nil
          end,
        })
        vim.api.nvim_set_current_win(st.win)
        vim.api.nvim_feedkeys(cr, "tx", false)
        local view5 = assert(comment_float.current())
        assert(view5.comment_id == c_base.id)
        assert(#calls == 2 and calls[2].tag == "v2", "configure() must overwrite prior opener")
        view5.close({ restore_focus = true })

        -- Missing opener notifies safely without opening worktree file or throwing.
        notices = {}
        comments.configure({})
        vim.api.nvim_set_current_win(st.win)
        vim.api.nvim_feedkeys(cr, "tx", false)
        assert(comment_float.current() == nil, "missing opener must not open worktree file view")
        assert(
          #notices == 1
            and notices[1].level == vim.log.levels.WARN
            and notices[1].msg:find("Review opener not configured", 1, true),
          "missing review opener must safely notify"
        )

        -- comments.reset() clears the configured opener from comment_state.
        comments.configure({
          open_review_comment = function(c)
            table.insert(calls, { tag = "after_reset", id = c.id })
            return { win = app_win, buf = app_buf }, nil
          end,
        })
        comments.reset()
        local c_reset = assert(comments.create_comment({
          ws_id = ws.id,
          file = "app.lua",
          source_type = "diff",
          side = "base",
          base_ref = "HEAD",
          start_line = 2,
          end_line = 2,
          text = "Base comment after reset",
        }))
        local st_after = assert(dock.open())
        assert(#st_after.entries == 1 and st_after.entries[1].id == c_reset.id)
        notices = {}
        vim.api.nvim_set_current_win(st_after.win)
        vim.api.nvim_feedkeys(cr, "tx", false)
        assert(#calls == 2, "reset() must clear configured review opener")
        assert(comment_float.current() == nil)
        assert(
          #notices == 1
            and notices[1].level == vim.log.levels.WARN
            and notices[1].msg:find("Review opener not configured", 1, true),
          "Base <CR> after reset() must fall back to safe notify"
        )
      end)
      vim.notify = orig_notify
      assert(ok_cfg, tostring(err_cfg))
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
      local dispatch = require("pide.comment_dispatch")
      local dock = require("pide.comment_dock")
      local floats = require("pide.floats")
      local protocol = require("pide.comment_protocol")
      local thread = require("pide.thread")
      local views = require("pide.views")

      assert(comments.set_inflight_checker == nil)
      assert(dispatch.set_relocate_hook == nil)
      assert(dock.set_review_opener == nil)
      assert(dispatch.pending_text == nil and dispatch.build_dedupe_key == nil)
      assert(dispatch.format_batch_prompt == nil and dispatch.parse_comment_replies == nil)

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

      -- Verify pre-send relocation runs before building prompt and outdated stays sendable.
      local app_buf = vim.api.nvim_win_get_buf(code_win)
      vim.api.nvim_buf_set_lines(app_buf, 1, 2, false, { "local b = 999 -- rewritten" })
      assert(c1.anchor == "anchored", "c1 must stay anchored until pre-send relocation runs")

      -- Send Subset A (cross-file: app.lua + helper.lua) to Thread 1.
      local res_a, err_a = dispatch.send_comments({
        ws_id = ws.id,
        target_thread_id = th1.id,
      })
      assert(res_a ~= nil, tostring(err_a))
      assert(#res_a.comment_ids == 2)
      assert(res_a.thread.id == th1.id)
      assert(c1.anchor == "outdated", "pre-send relocation must mark rewritten c1 outdated")
      assert(c2.anchor == "anchored", "unchanged c2 must stay anchored")
      assert(vim.api.nvim_get_current_win() == code_win, "dispatch must not steal focus")
      assert(views.active_thread_id() == nil, "dispatch must not switch active Thread")

      -- Verify prompt included !outdated flag for c1.
      local sent_prompt = th1.messages[1] and th1.messages[1].text or nil
      wait_for(function()
        return c1.confirmation == "pending" and c2.confirmation == "pending"
      end, 5000, "waiting for [C-1]/[C-2] replies")
      sent_prompt = sent_prompt or (th1.messages[1] and th1.messages[1].text) or ""
      assert(sent_prompt:find("!outdated", 1, true), "prompt must include !outdated flag")
      assert(th1.status == "unread", "non-visible target thread must become unread on completion")

      assert(#c1.messages == 2 and c1.messages[2].role == "agent")
      assert(c1.messages[2].text == "Updated app.lua variable.")
      assert(c1.confirmation == "pending", "replies must enter pending, never auto-resolved")
      assert(#c2.messages == 2 and c2.messages[2].role == "agent")
      assert(c2.messages[2].text == "Guarded helper.lua input.")
      assert(c2.confirmation == "pending")
      assert(c1.messages[2].turn_ref:find(th1.id, 1, true))

      -- N = 0 rejected cleanly without creating a Thread.
      local n0, n0_err = dispatch.send_comments({ ws_id = ws.id, create_new_thread = true })
      assert(n0 == nil and n0_err == "no sendable comments")
      assert(#thread.list(ws.id) == 1, "rejected N=0 must not create a new Thread")

      -- Use Dock target picker `T` -> "+ New independent Thread" and send Subset B via `s`.
      local st = assert(dock.open())
      assert(comments.toggle_selected(c3.id, ws.id))
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys("T", "tx", false)
      local picker = assert(floats.active_floats()[1], "T must open centered target picker")
      -- Move down to "+ New independent Thread" (Active -> Thread One -> + New independent Thread).
      picker.move(1)
      picker.move(1)
      picker.confirm()
      assert(st.target_mode == "new")
      assert(vim.api.nvim_get_current_win() == st.win, "picker must return focus to Dock")

      vim.api.nvim_feedkeys("s", "tx", false)
      assert(#thread.list(ws.id) == 2, "Subset B must create Thread 2")
      assert(vim.api.nvim_get_current_win() == st.win, "s must not steal focus from Dock")
      assert(views.active_thread_id() == nil, "s to new Thread must not switch active Thread")
      wait_for(function()
        return c3.confirmation == "pending"
      end, 5000, "waiting for [C-3] reply on Thread 2")
      assert(c3.target_thread_id ~= th1.id)
      assert(c3.messages[2].text == "Cleaned up helper return.")

      -- Duplicate unconsumed queued batch is intercepted by dedupe_key without mutating state.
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
      local first_q, q_err = dispatch.send_comments({
        ws_id = ws.id,
        comment_ids = { c4.id },
        target_thread_id = th1.id,
      })
      assert(first_q ~= nil and first_q.queued == true, tostring(q_err))
      assert(dispatch.runtime_status(ws.id, c4.id) == "queued")
      assert(#th1.queue.follow_up == 1)

      -- Repeating the exact same queued comment batch is intercepted.
      local dup1, dup1_err = dispatch.send_comments({
        ws_id = ws.id,
        comment_ids = { c4.id },
        target_thread_id = th1.id,
      })
      assert(dup1 == nil and dup1_err == "duplicate_queue_item")
      assert(#th1.queue.follow_up == 1)

      -- If a draft carries the identical dedupe_key already queued, send_comments blocks it.
      local c5 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "Pre-queued dup test",
      }))
      local pre_key = protocol.build_dedupe_key(th1.id, { c5 })
      assert(thread.send(th1.id, { text = "manual", dedupe_key = pre_key }))
      local dup2, dup2_err = dispatch.send_comments({
        ws_id = ws.id,
        comment_ids = { c5.id },
        target_thread_id = th1.id,
      })
      assert(dup2 == nil and dup2_err == "duplicate_queue_item")
      assert(c5.persisted == "draft" and c5.selected == true, "deduped send must not mutate draft")

      assert(thread.stop(th1.id))
    end)
  end
)

test(
  "parse_comment_replies handles formatted tags, unknown tags, and untagged Turn summary fallback",
  function()
    local dispatch = require("pide.comment_dispatch")
    local protocol = require("pide.comment_protocol")

    local reply = table.concat({
      "Intro prose mentioning [C-2] inline should not split.",
      "### [C-1]",
      "Renamed local variable.",
      "Added nil guard.",
      "**[C-99]**: Unrelated tag must be ignored and close C-1.",
      "Should not leak into C-1 or C-2.",
      "- [C-2]: Extracted helper cleanly.",
    }, "\n")

    local parsed, matched = protocol.parse_comment_replies(
      reply,
      { "C-1", "C-2", "C-3" },
      { thread_label = "Thread #1" }
    )
    assert(matched["C-1"] == true)
    assert(parsed["C-1"] == "Renamed local variable.\nAdded nil guard.")
    assert(matched["C-2"] == true)
    assert(parsed["C-2"] == "Extracted helper cleanly.")
    assert(matched["C-3"] == false)
    assert(parsed["C-3"]:find("Thread #1", 1, true), "fallback must include thread link label")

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
      local comments = require("pide.comments")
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

      assert(dispatch.send_comments({ ws_id = ws.id, target_thread_id = th.id }))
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
      local dispatch = require("pide.comment_dispatch")
      local dock = require("pide.comment_dock")
      local protocol = require("pide.comment_protocol")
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

      assert(dispatch.send_comments({ ws_id = ws.id, target_thread_id = th1.id }))
      wait_for(function()
        return c1.confirmation == "pending" and #c1.messages == 2
      end, 5000, "waiting for round 1 reply")
      assert(c1.messages[2].text == "Round 1 reply: refactored function body.")

      -- Append round-2 follow-up draft.
      assert(comments.set_follow_up(c1.id, "ROUND_TWO_FOLLOWUP please add tests"))

      -- Same-thread prompt must omit earlier round-1 history; different-thread prompt includes it.
      local same_prompt = protocol.format_batch_prompt({ c1 }, th1)
      assert(same_prompt:find("ROUND_TWO_FOLLOWUP", 1, true))
      assert(not same_prompt:find("ROUND_ONE_INITIAL", 1, true))
      assert(not same_prompt:find("refactored function body", 1, true))

      local diff_prompt = protocol.format_batch_prompt({ c1 }, th2)
      assert(diff_prompt:find("ROUND_TWO_FOLLOWUP", 1, true))
      assert(diff_prompt:find("Prior context:", 1, true))
      assert(diff_prompt:find("ROUND_ONE_INITIAL", 1, true))

      -- Resend round 2 to the same Thread via Dock `s`.
      local st = assert(dock.open())
      st.target_mode = "thread"
      st.target_thread_id = th1.id
      dock.refresh()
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

      local dock_text = table.concat(vim.api.nvim_buf_get_lines(st.buf, 0, -1, false), "\n")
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
      local anchors = require("pide.comment_anchors")
      local comments = require("pide.comments")
      local dispatch = require("pide.comment_dispatch")
      local dock = require("pide.comment_dock")
      local thread = require("pide.thread")
      local views = require("pide.views")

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
      assert(dispatch.send_comments({ ws_id = ws.id, target_thread_id = th1.id }))
      wait_for(function()
        return c1.confirmation == "pending" and #c1.messages == 2
      end, 5000)

      -- Add follow-up draft, then press `r` in Dock to Resolve (allowed on followup_draft too).
      assert(comments.set_follow_up(c1.id, "Temporary follow-up"))
      local st = assert(dock.open())
      vim.api.nvim_feedkeys("r", "tx", false)
      assert(c1.confirmation == "resolved")
      assert(c1.draft_follow_up == nil and c1.selected == false)
      assert(comments.is_sendable(c1) == false)

      -- Folded anchor stays visible in app.lua with check sign.
      local marks = anchors.get_extmarks(app_buf)
      assert(#marks == 1 and vim.trim(marks[1][4].sign_text or "") == "✓")

      -- Subsequent send_comments permanently excludes Resolved comment even if explicitly listed.
      local res_blk, err_blk = dispatch.send_comments({
        ws_id = ws.id,
        comment_ids = { c1.id },
        target_thread_id = th1.id,
      })
      assert(res_blk == nil and err_blk == "no sendable comments")

      -- `R` in Dock Reopens comment to pending, allowing a new follow-up without mutating history.
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys("R", "tx", false)
      assert(c1.confirmation == "pending" and #c1.messages == 2)
      assert(comments.set_follow_up(c1.id, "Follow-up after reopen"))
      assert(comments.is_sendable(c1) == true)

      -- `t` in Dock opens target Thread tab and Thread winbar shows Comments(1).
      vim.api.nvim_feedkeys("t", "tx", false)
      assert(views.active_thread_id() == th1.id)
      local layout = assert(views.current_thread_windows())
      assert(vim.wo[layout.twin].winbar:find("Comments(1)", 1, true))
      assert(vim.wo[layout.twin].winbar:find("_click_toggle", 1, true))

      -- `d` in Dock dismisses comment: removes Dock item & extmark anchor, keeps Thread history.
      local msg_count_before = #th1.messages
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys("d", "tx", false)
      assert(c1.persisted == "dismissed" and c1.selected == false)
      assert(#anchors.get_extmarks(app_buf) == 0, "dismiss must clear extmark anchor")
      assert(#st.entries == 0, "dismiss must remove item from Dock")
      assert(#th1.messages == msg_count_before, "dismiss must never alter target Thread history")
      assert(vim.wo[layout.twin].winbar:find("Comments(0)", 1, true))
    end)
  end
)

test(
  "dual-path rollback restores draft and follow-up across withdraw, stop, interrupt, and compact",
  function()
    with_workspace("dock-rollback", {
      rules = {
        {
          contains = "SEED_ROUND_ONE",
          reply = "[C-2] Seeded round 1 answer.",
        },
      },
    }, function(ws)
      local comments = require("pide.comments")
      local dispatch = require("pide.comment_dispatch")
      local dock = require("pide.comment_dock")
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
      assert(dispatch.send_comments({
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

        local res = assert(dispatch.send_comments({
          ws_id = ws.id,
          comment_ids = { c_init.id, c_fu.id },
          target_thread_id = th.id,
          steer = steer_mode == true,
        }))
        assert(res.queued == true)
        assert(res.lane == (steer_mode and "steering" or "follow_up"))
        assert(dispatch.runtime_status(ws.id, c_init.id) == "queued")
        assert(dispatch.runtime_status(ws.id, c_fu.id) == "queued")
        assert(c_init.persisted == "sent" and c_init.selected == false)
        assert(#c_fu.messages == 3 and c_fu.draft_follow_up == nil and c_fu.selected == false)
      end

      local function assert_both_rolled_back(label)
        assert(c_init.persisted == "draft", label .. ": initial comment must return to draft")
        assert(c_init.selected == true, label .. ": initial comment must re-select")
        assert(c_init.confirmation == nil, label .. ": initial confirmation must be nil")
        assert(c_init.target_thread_id == nil, label .. ": initial target_thread_id must clear")
        assert(#c_init.messages == 1 and c_init.messages[1].text == "Initial draft text")
        assert(dispatch.runtime_status(ws.id, c_init.id) == nil)

        assert(c_fu.persisted == "sent", label .. ": follow-up comment stays sent")
        assert(#c_fu.messages == 2, label .. ": only trailing unconsumed user msg may be popped")
        assert(c_fu.messages[1].text == "SEED_ROUND_ONE base question")
        assert(
          c_fu.messages[2].role == "agent" and c_fu.messages[2].text == "Seeded round 1 answer."
        )
        assert(c_fu.draft_follow_up == "Unconsumed follow-up text")
        assert(c_fu.selected == true, label .. ": follow-up must re-select")
        assert(c_fu.confirmation == "pending", label .. ": follow-up must restore pending")
        assert(c_fu.target_thread_id == th.id)
        assert(dispatch.runtime_status(ws.id, c_fu.id) == nil)
        assert(#th.queue.system == 1 and th.queue.system[1].id == "sys-1")
      end

      local st = assert(dock.open())

      -- Path 1: withdraw_queue_item (follow_up lane).
      queue_both_and_verify(false)
      local dock_q_text = table.concat(vim.api.nvim_buf_get_lines(st.buf, 0, -1, false), "\n")
      assert(dock_q_text:find("[Queued]", 1, true), "Dock must show Queued badge while in queue")
      assert(thread.withdraw_queue_item(th.id, "follow_up", 1))
      assert_both_rolled_back("withdraw_queue_item")
      assert(thread.stop(th.id))

      -- Path 2: stop (steering lane).
      queue_both_and_verify(true)
      assert(thread.stop(th.id))
      assert_both_rolled_back("stop")

      -- Path 3: interrupt.
      queue_both_and_verify(false)
      assert(thread.interrupt(th.id, "fresh prompt after interrupt"))
      assert_both_rolled_back("interrupt")
      wait_for(function()
        return th.status ~= "running"
      end, 5000)

      -- Path 4: compact.
      queue_both_and_verify(false)
      assert(thread.compact(th.id))
      assert_both_rolled_back("compact")
    end)
  end
)

test(
  "Dock e edits draft/follow-up, S steers queued batch to completion, and comments.json persists",
  function()
    with_workspace("dock-steer-edit", {
      rules = {
        {
          contains = "SLOW_PRELUDE",
          delay_ms = 250,
          reply = "prelude complete",
        },
        {
          contains = "Edited via Dock e",
          reply = "[C-1] Steered queued reply received cleanly.",
        },
      },
    }, function(ws, repo)
      local comments = require("pide.comments")
      local comment_float = require("pide.comment_float")
      local dispatch = require("pide.comment_dispatch")
      local dock = require("pide.comment_dock")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "SteerThread" }))
      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "Initial before e",
      }))

      local st = assert(dock.open())
      st.target_mode = "thread"
      st.target_thread_id = th.id
      dock.refresh()

      -- Press `e` in Dock to edit draft and save.
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys("e", "tx", false)
      local ed = assert(comment_float.current())
      assert(ed.mode == "edit_draft" and ed.comment_id == c1.id)
      vim.api.nvim_buf_set_lines(ed.buf, 0, -1, false, { "Edited via Dock e" })
      ed.save()
      comment_float.close({ restore_focus = true })
      assert(c1.messages[1].text == "Edited via Dock e")
      assert(vim.api.nvim_get_current_win() == st.win)

      -- Start a delayed turn so Dock `S` enqueues c1 on the steering lane, then Pi consumes it.
      local observed_statuses = {}
      dispatch.on_status_change(function(ev)
        if ev and ev.type then
          observed_statuses[ev.type] = true
        end
      end)

      assert(thread.send(th.id, "SLOW_PRELUDE"))
      wait_for(function()
        return th.status == "running"
      end, 3000)

      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys("S", "tx", false)
      assert(dispatch.runtime_status(ws.id, c1.id) == "queued")
      assert(#th.queue.steering == 1)

      -- Wait for Pi to finish prelude, consume steered batch, and append [C-1] reply.
      wait_for(function()
        return c1.confirmation == "pending" and #c1.messages == 2
      end, 5000, "waiting for queued steer batch to complete")

      assert(observed_statuses.queued == true)
      assert(observed_statuses.processing == true)
      assert(observed_statuses.replied == true)
      assert(dispatch.runtime_status(ws.id, c1.id) == nil)
      assert(c1.messages[2].text == "Steered queued reply received cleanly.")

      -- Verify persisted comments.json on disk contains the appended reply and pending state.
      local raw_json = table.concat(vim.fn.readfile(repo .. "/.pide/comments.json"), "\n")
      local decoded = vim.json.decode(raw_json)
      assert(#decoded.comments == 1)
      assert(decoded.comments[1].confirmation == "pending")
      assert(#decoded.comments[1].messages == 2)
      assert(decoded.comments[1].messages[2].text == "Steered queued reply received cleanly.")

      -- Press `e` on pending comment opens follow-up editor; on resolved refuses cleanly.
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys("e", "tx", false)
      local fu_ed = assert(comment_float.current())
      assert(fu_ed.mode == "follow_up")
      fu_ed.cancel()
      assert(vim.api.nvim_get_current_win() == st.win)

      vim.api.nvim_feedkeys("r", "tx", false)
      assert(c1.confirmation == "resolved")
      vim.api.nvim_feedkeys("e", "tx", false)
      assert(comment_float.current() == nil, "e on Resolved comment must not open editor")
    end)
  end
)

test("failed thread.send rolls back pre-committed comment states cleanly", function()
  with_workspace("dock-send-fail", function(ws)
    local comments = require("pide.comments")
    local dispatch = require("pide.comment_dispatch")
    local thread = require("pide.thread")

    pide.config.agent.command = { "/nonexistent-pide-binary-xyz" }
    local th = assert(thread.create({ ws_id = ws.id, title = "BrokenThread" }))
    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "Should roll back on spawn failure",
    }))

    local res, err = dispatch.send_comments({
      ws_id = ws.id,
      target_thread_id = th.id,
    })
    assert(res == nil and err ~= nil)
    assert(c1.persisted == "draft" and c1.selected == true)
    assert(c1.confirmation == nil and c1.target_thread_id == nil)
    assert(dispatch.runtime_status(ws.id, c1.id) == nil)
  end)
end)

test(
  "comment_protocol parses multi-byte UTF-8 separators and glyphs without 0xE2 corruption",
  function()
    local protocol = require("pide.comment_protocol")

    local reply = table.concat({
      "[C-1] — fixed",
      "[C-2]：→ done",
      "[C-3] ✓ ok",
      "[C-4] – • bullet point",
      "[C-5] — … deferred",
    }, "\n")

    local parsed, matched = protocol.parse_comment_replies(
      reply,
      { "C-1", "C-2", "C-3", "C-4", "C-5" },
      { thread_label = "UTF8Thread" }
    )

    assert(matched["C-1"] == true and parsed["C-1"] == "fixed")
    assert(matched["C-2"] == true and parsed["C-2"] == "→ done")
    assert(matched["C-3"] == true and parsed["C-3"] == "✓ ok")
    assert(matched["C-4"] == true and parsed["C-4"] == "• bullet point")
    assert(matched["C-5"] == true and parsed["C-5"] == "… deferred")

    -- Confirm leading 0xE2 UTF-8 bytes remained intact (never stripped by a Lua byte class).
    assert(
      parsed["C-2"]:byte(1) == 0xE2
        and parsed["C-2"]:byte(2) == 0x86
        and parsed["C-2"]:byte(3) == 0x92
    )
    assert(
      parsed["C-3"]:byte(1) == 0xE2
        and parsed["C-3"]:byte(2) == 0x9C
        and parsed["C-3"]:byte(3) == 0x93
    )
    assert(
      parsed["C-4"]:byte(1) == 0xE2
        and parsed["C-4"]:byte(2) == 0x80
        and parsed["C-4"]:byte(3) == 0xA2
    )
    assert(
      parsed["C-5"]:byte(1) == 0xE2
        and parsed["C-5"]:byte(2) == 0x80
        and parsed["C-5"]:byte(3) == 0xA6
    )
    for _, cid in ipairs({ "C-1", "C-2", "C-3", "C-4", "C-5" }) do
      assert(vim.fn.strchars(parsed[cid]) > 0)
      assert(vim.fn.strdisplaywidth(parsed[cid]) > 0)
    end
  end
)

test("Dock Line 1 preserves both turns and !outdated tags for long file paths", function()
  local dock_format = require("pide.comment_dock_format")

  local long_comment = {
    id = "C-1",
    workspace_id = "ws-1",
    file = "lua/pide/comment_dispatch.lua",
    side = "modified",
    range = { start_line = 12, end_line = 18 },
    quote = "local target = resolve_target_thread(ws, opts)",
    snapshot = { quote = "local target = resolve_target_thread(ws, opts)" },
    anchor = "outdated",
    persisted = "sent",
    confirmation = "pending",
    selected = false,
    messages = {
      { role = "user", text = "Round 1 user" },
      { role = "agent", text = "Round 1 agent" },
      { role = "user", text = "Round 2 user" },
      { role = "agent", text = "Round 2 agent" },
    },
  }

  local lines_42, spans_42 = dock_format.render({
    comments = { long_comment },
    target_label = "Active Thread",
    width = 42,
    is_sendable = function()
      return false
    end,
    runtime_status = function()
      return nil
    end,
  })
  local line1_42 = lines_42[spans_42[1].start_row]
  assert(
    line1_42:find("4 turns", 1, true),
    "42-col Dock Line 1 must preserve turns tag: " .. line1_42
  )
  assert(
    line1_42:find("!outdated", 1, true),
    "42-col Dock Line 1 must preserve !outdated tag: " .. line1_42
  )

  local lines_60, spans_60 = dock_format.render({
    comments = { long_comment },
    target_label = "Active Thread",
    width = 60,
    is_sendable = function()
      return false
    end,
    runtime_status = function()
      return nil
    end,
  })
  local line1_60 = lines_60[spans_60[1].start_row]
  assert(line1_60:find("lua/pide/", 1, true), "60-col Dock Line 1 should show truncated path")
  assert(line1_60:find("4 turns", 1, true), "60-col Dock Line 1 must preserve turns tag")
  assert(line1_60:find("!outdated", 1, true), "60-col Dock Line 1 must preserve !outdated tag")
  assert(vim.fn.strdisplaywidth(line1_60) <= 60, "60-col Dock Line 1 must fit width")
end)

test("queued/processing comments block resolve, follow-up, and is_sendable everywhere", function()
  with_workspace("dock-inflight-guards", function(ws, repo)
    local comments = require("pide.comments")
    local comment_float = require("pide.comment_float")
    local dispatch = require("pide.comment_dispatch")
    local dock = require("pide.comment_dock")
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

    local sent = assert(dispatch.send_comments({
      ws_id = ws.id,
      comment_ids = { c1.id },
      target_thread_id = th.id,
    }))
    assert(sent.queued == true)
    assert(dispatch.runtime_status(ws.id, c1.id) == "queued")
    assert(comments.is_sendable(c1) == false, "queued comment must not be sendable")

    -- Direct API calls must reject resolve and follow-up while queued.
    local res_r, err_r = comments.set_resolved(c1.id, ws.id)
    assert(res_r == nil and err_r == "cannot resolve comment while queued or processing")
    local res_fu, err_fu = comments.set_follow_up(c1.id, "blocked follow-up", ws.id)
    assert(res_fu == nil and err_fu == "cannot edit follow-up while queued or processing")
    assert(c1.confirmation == nil and c1.draft_follow_up == nil)

    -- Even if persisted were still draft, is_sendable must honor inflight status.
    assert(comments.is_sendable({
      id = c1.id,
      workspace_id = ws.id,
      persisted = "draft",
      confirmation = nil,
      messages = { { role = "user", text = "draft" } },
    }) == false)

    -- Press <CR> in Dock on the queued comment -> comment_view -> r and e must both be blocked.
    local st = assert(dock.open())
    local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
    vim.api.nvim_set_current_win(st.win)
    vim.api.nvim_feedkeys(cr, "tx", false)
    local view = assert(comment_float.current())
    assert(view.mode == "view" and view.comment_id == c1.id)

    local notices = {}
    local orig_notify = vim.notify
    vim.notify = function(msg, level)
      table.insert(notices, { msg = tostring(msg), level = level })
    end
    local ok_keys, err_keys = pcall(function()
      vim.api.nvim_feedkeys("r", "tx", false)
      assert(c1.confirmation == nil, "r in comment_view must not resolve queued comment")
      vim.api.nvim_feedkeys("e", "tx", false)
      assert(
        comment_float.current() and comment_float.current().mode == "view",
        "e in comment_view must not open editor for queued comment"
      )
      assert(c1.draft_follow_up == nil)
    end)
    vim.notify = orig_notify
    assert(ok_keys, tostring(err_keys))
    assert(#notices >= 2, "blocked r and e must emit warnings")

    view.close({ restore_focus = true })
    assert(thread.stop(th.id))
  end)
end)

test(
  "cross-workspace send_comments resolves target inside ws2 and rejects ws1 target_thread_id",
  function()
    with_workspace("dock-xws", function(ws1, _, ctx)
      local comments = require("pide.comments")
      local dispatch = require("pide.comment_dispatch")
      local tabline = require("pide.tabline")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local repo2 = helpers.make_git_repo(ctx.run_dir, "repo-2")
      local ws2 = assert(workspace.open_default(repo2, { silent = true }))

      -- Make ws1 active and show th1 in views so views.active_thread_id() == th1.id.
      assert(workspace.switch(ws1.id))
      local th1 = assert(thread.create({ ws_id = ws1.id, title = "WS1Thread" }))
      assert(tabline.open_thread(th1.id))

      local c_ws2 = assert(comments.create_comment({
        ws_id = ws2.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "Workspace 2 comment",
      }))

      -- Explicit target_thread_id from ws1 must be rejected for ws2 send.
      local bad, bad_err = dispatch.send_comments({
        ws_id = ws2.id,
        target_thread_id = th1.id,
        notify = false,
      })
      assert(bad == nil and bad_err == "target thread belongs to a different workspace")
      assert(c_ws2.persisted == "draft" and c_ws2.selected == true)
      assert(#thread.list(ws2.id) == 0)

      -- Implicit target resolution with ws_id = ws2.id must create a Thread inside ws2.id.
      local res, send_err = dispatch.send_comments({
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
      local res2, send_err2 = dispatch.send_comments({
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

test("pressing t in Dock on an unsent draft notifies without auto-creating a Thread", function()
  with_workspace("dock-t-unsent", function(ws)
    local comments = require("pide.comments")
    local dock = require("pide.comment_dock")
    local thread = require("pide.thread")
    local views = require("pide.views")

    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "Unsent draft comment",
    }))
    assert(c1.target_thread_id == nil)
    assert(#thread.list(ws.id) == 0)

    local st = assert(dock.open())
    local notices = {}
    local orig_notify = vim.notify
    vim.notify = function(msg, level)
      table.insert(notices, { msg = tostring(msg), level = level })
    end
    local ok_t, err_t = pcall(function()
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys("t", "tx", false)
    end)
    vim.notify = orig_notify
    assert(ok_t, tostring(err_t))

    assert(#thread.list(ws.id) == 0, "t on unsent draft must not auto-create a Thread")
    assert(views.active_thread_id() == nil)
    local found_notice = false
    for _, n in ipairs(notices) do
      if n.msg:find("Comment has no target Thread yet", 1, true) then
        found_notice = true
      end
    end
    assert(found_notice, "t on unsent draft must notify 'Comment has no target Thread yet'")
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
