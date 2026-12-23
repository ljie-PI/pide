local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local assert_eq = helpers.assert_eq
local assert_contains = helpers.assert_contains
local assert_match = helpers.assert_match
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

local function seed_rollback_pair(ws, th)
  local comments = require("pide.comments")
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
  assert(comments.send_comments({
    ws_id = ws.id,
    comment_ids = { c_fu.id },
    target_thread_id = th.id,
  }))
  wait_for(function()
    return c_fu.confirmation == "pending" and #c_fu.messages == 2 and th.status ~= "running"
  end, 5000, "waiting for seeded round 1 reply")
  assert(comments.set_follow_up(c_fu.id, "Unconsumed follow-up text"))
  return c_init, c_fu
end

local function queue_rollback_pair(ws, th, c_init, c_fu, steer_mode)
  local comments = require("pide.comments")
  local thread = require("pide.thread")
  assert(thread.send(th.id, "HOLD:block"))
  wait_for(function()
    return th.status == "running"
  end, 3000)
  return assert(comments.send_comments({
    ws_id = ws.id,
    comment_ids = { c_init.id, c_fu.id },
    target_thread_id = th.id,
    steer = steer_mode == true,
  }))
end

local suite = helpers.new_suite("comment dock")
local test = suite.test

test("<leader>aR opens Dock, hides comment IDs, and highlights multi-line records", function()
  with_workspace("dock-open-render", function(ws, repo)
    local comments = require("pide.comments")
    local keys = require("pide.keys")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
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
    keys.dispatch_key("R")
    local st = assert(comments.current_dock(), "Dock must open on <leader>aR")
    assert_eq(vim.api.nvim_get_current_win(), st.win)
    assert_eq(vim.wo[st.win].winfixbuf, true)
    assert_eq(vim.api.nvim_buf_get_name(st.buf), "pide://comments")

    local full_text = helpers.buf_text(st.buf)
    assert_contains(full_text, "Selected: 1")
    assert_contains(full_text, "[x] [Draft]")
    assert_eq(full_text:find("C-1", 1, true), nil)
    assert_eq(full_text:find("C-2", 1, true), nil)
    assert_eq(c1.messages[1].text, vim.trim(long_text))

    local dock_ns = assert(vim.api.nvim_get_namespaces().pide_comment_dock)
    local e1 = st.entries[1]
    local marks1 = vim.api.nvim_buf_get_extmarks(st.buf, dock_ns, 0, -1, { details = true })
    assert_eq(#marks1, e1.end_row - e1.start_row + 1)
  end)
end)

test(
  "Dock j/k navigation never jumps code, Space guards non-sendable items, q restores focus",
  function()
    with_workspace("dock-nav-select", function(ws, repo)
      local comments = require("pide.comments")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local code_win = vim.api.nvim_get_current_win()
      local code_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_win_set_cursor(code_win, { 1, 0 })

      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "Draft one",
      }))
      local c2 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "helper.lua",
        start_line = 2,
        end_line = 3,
        text = "Resolved two",
      }))
      assert(comments.mark_sent(c2.id, { target_thread_id = "th-x", target_label = "T1" }))
      assert(comments.set_resolved(c2.id))

      local st = assert(comments.open_dock())
      local dock_ns = assert(vim.api.nvim_get_namespaces().pide_comment_dock)
      local e2 = st.entries[2]

      vim.api.nvim_feedkeys("j", "tx", false)
      assert_eq(st.selected_idx, 2)
      assert_eq(vim.api.nvim_win_get_buf(code_win), code_buf)
      assert_eq(vim.api.nvim_win_get_cursor(code_win)[1], 1)
      local marks2 = vim.api.nvim_buf_get_extmarks(st.buf, dock_ns, 0, -1, { details = true })
      assert_eq(marks2[1][2], e2.start_row - 1)

      vim.api.nvim_feedkeys(" ", "tx", false)
      assert_eq(c2.selected, false)

      vim.api.nvim_feedkeys("k ", "tx", false)
      assert_eq(st.selected_idx, 1)
      assert_eq(c1.selected, false)

      vim.api.nvim_feedkeys("q", "tx", false)
      assert_eq(comments.current_dock(), nil)
      assert_eq(vim.api.nvim_get_current_win(), code_win)
    end)
  end
)

test("Dock <CR> reuses open dirty [+] window without dropping unsaved edits", function()
  with_workspace("dock-enter-dirty-reuse", function(ws, repo)
    local comments = require("pide.comments")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local app_win = vim.api.nvim_get_current_win()
    local app_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(app_buf, 0, 1, false, { "local a = 999 -- unsaved edit" })

    local c_app = assert(comments.create_comment({
      ws_id = ws.id,
      buf = app_buf,
      start_line = 3,
      end_line = 3,
      text = "Check line 3 in dirty app.lua",
    }))

    assert(comments.open_dock())
    local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
    vim.api.nvim_feedkeys(cr, "tx", false)

    local view = assert(comments.current_float())
    assert_eq(view.mode, "view")
    assert_eq(view.comment_id, c_app.id)
    assert_eq(view.origin_win, app_win)
    assert_eq(vim.bo[app_buf].modified, true)
    assert_eq(vim.api.nvim_buf_get_lines(app_buf, 0, 1, false)[1], "local a = 999 -- unsaved edit")
    assert_eq(vim.api.nvim_win_get_cursor(app_win)[1], 3)
    view.close({ restore_focus = true })
  end)
end)

test(
  "Dock <CR> splits safely when main window is dirty and reuses clean window without extra split",
  function()
    with_workspace("dock-enter-dirty-split", function(ws, repo)
      local comments = require("pide.comments")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local app_win = vim.api.nvim_get_current_win()
      local app_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(app_buf, 0, 1, false, { "local a = 999 -- unsaved edit" })

      local c_helper = assert(comments.create_comment({
        ws_id = ws.id,
        file = "helper.lua",
        start_line = 3,
        end_line = 3,
        text = "Check line 3 in unopened helper.lua",
      }))

      local st = assert(comments.open_dock())
      local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
      vim.api.nvim_feedkeys(cr, "tx", false)

      local view2 = assert(comments.current_float())
      assert_eq(view2.comment_id, c_helper.id)
      assert(view2.origin_win ~= app_win, "must split rather than overwriting dirty window")
      assert(view2.origin_win ~= st.win, "must never hijack Comment Dock window")
      assert_eq(vim.bo[app_buf].modified, true)
      assert_match(
        vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(view2.origin_win)),
        "helper%.lua$"
      )
      assert_eq(vim.api.nvim_win_get_cursor(view2.origin_win)[1], 3)
      assert_eq(vim.wo[st.win].winfixbuf, true)
      view2.close({ restore_focus = true })

      -- Clean main window is reused directly without an extra split.
      vim.api.nvim_win_close(view2.origin_win, true)
      vim.bo[app_buf].modified = false
      local win_count_before = #vim.api.nvim_tabpage_list_wins(0)
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys(cr, "tx", false)
      local view3 = assert(comments.current_float())
      assert_eq(view3.origin_win, app_win)
      assert_eq(#vim.api.nvim_tabpage_list_wins(0), win_count_before + 1)
      view3.close({ restore_focus = true })
    end)
  end
)

test(
  "Dock <CR> delegates base comments to open_review_comment and guards when unconfigured",
  function()
    with_workspace("dock-enter-base", function(ws, repo)
      local comments = require("pide.comments")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local app_win = vim.api.nvim_get_current_win()
      local app_buf = vim.api.nvim_get_current_buf()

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

      local st = assert(comments.open_dock())
      local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
      vim.api.nvim_feedkeys(cr, "tx", false)
      local view = assert(comments.current_float())
      assert_eq(view.comment_id, c_base.id)
      assert_eq(calls, { c_base.id })
      view.close({ restore_focus = true })

      comments.configure({})
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys(cr, "tx", false)
      assert_eq(comments.current_float(), nil)
    end)
  end
)

test(
  "send_comments relocates outdated comments, keeps focus, and marks hidden thread unread",
  function()
    with_workspace("dock-dispatch-reloc", {
      rules = {
        {
          contains = "Subset A",
          reply = "[C-1] Updated app.lua variable.\n[C-2] Guarded helper.lua input.",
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

      local app_buf = vim.api.nvim_win_get_buf(code_win)
      vim.api.nvim_buf_set_lines(app_buf, 1, 2, false, { "local b = 999 -- rewritten" })

      local res_a = assert(comments.send_comments({
        ws_id = ws.id,
        target_thread_id = th1.id,
      }))
      assert_eq(#res_a.comment_ids, 2)
      assert_eq(c1.anchor, "outdated")
      assert_eq(vim.api.nvim_get_current_win(), code_win)
      assert_eq(ui.active_thread_id(), nil)

      wait_for(function()
        return c1.confirmation == "pending"
          and c2.confirmation == "pending"
          and th1.status ~= "running"
      end, 5000, "waiting for [C-1]/[C-2] replies")
      assert_contains(th1.messages[1].text, "!outdated")
      assert_eq(th1.status, "unread")
      assert_eq(c1.messages[2].text, "Updated app.lua variable.")
      assert_eq(c2.messages[2].text, "Guarded helper.lua input.")
    end)
  end
)

test(
  "send_comments rejects N=0 without creating thread and Dock T/s targets a new thread",
  function()
    with_workspace("dock-dispatch-new-thread", {
      rules = {
        { contains = "Subset B", reply = "[C-1] Cleaned up helper return." },
      },
    }, function(ws)
      local comments = require("pide.comments")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local th1 = assert(thread.create({ ws_id = ws.id, title = "Thread One" }))
      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "helper.lua",
        start_line = 5,
        end_line = 5,
        text = "Subset B: export type",
        selected = false,
      }))

      local n0, n0_err = comments.send_comments({ ws_id = ws.id, create_new_thread = true })
      assert_eq(n0, nil)
      assert_eq(n0_err, "no sendable comments")
      assert_eq(#thread.list(ws.id), 1)

      local st = assert(comments.open_dock())
      assert(comments.toggle_selected(c1.id, ws.id))
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys("T", "tx", false)
      local picker = assert(ui.floats.active_floats()[1])
      picker.move(1)
      picker.move(1)
      picker.confirm()

      vim.api.nvim_feedkeys("s", "tx", false)
      assert_eq(#thread.list(ws.id), 2)
      assert_eq(vim.api.nvim_get_current_win(), st.win)
      assert_eq(ui.active_thread_id(), nil)

      wait_for(function()
        return c1.confirmation == "pending"
      end, 5000, "waiting for [C-1] reply on new thread")
      assert(c1.target_thread_id ~= th1.id)
      assert_eq(c1.messages[2].text, "Cleaned up helper return.")
    end)
  end
)

test("send_comments deduplicates identical comment batch already queued on busy thread", function()
  with_workspace("dock-dispatch-dedupe", function(ws)
    local comments = require("pide.comments")
    local thread = require("pide.thread")

    local th1 = assert(thread.create({ ws_id = ws.id, title = "Thread One" }))
    assert(thread.send(th1.id, "HOLD:busy"))
    wait_for(function()
      return th1.status == "running"
    end, 3000)

    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 4,
      end_line = 4,
      text = "Dedupe check",
    }))
    local first_q = assert(comments.send_comments({
      ws_id = ws.id,
      comment_ids = { c1.id },
      target_thread_id = th1.id,
    }))
    assert_eq(first_q.queued, true)
    assert_eq(comments.runtime_status(ws.id, c1.id), "queued")

    local dup, dup_err = comments.send_comments({
      ws_id = ws.id,
      comment_ids = { c1.id },
      target_thread_id = th1.id,
    })
    assert_eq(dup, nil)
    assert_eq(dup_err, "duplicate_queue_item")
    assert_eq(#th1.queue.follow_up, 1)
    assert(thread.stop(th1.id))
  end)
end)

test("untagged Mock Pi reply enters pending with concise Turn summary fallback", function()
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

    assert(comments.send_comments({ ws_id = ws.id, target_thread_id = th.id }))
    wait_for(function()
      return c1.confirmation == "pending" and c2.confirmation == "pending"
    end, 5000, "waiting for untagged fallback replies")

    assert_eq(#c1.messages, 2)
    assert_eq(c1.messages[2].role, "agent")
    assert_contains(c1.messages[2].text, "All requested changes")
    assert_contains(c1.messages[2].text, "UntaggedThread")
    assert_eq(#c2.messages, 2)
    assert_eq(c2.messages[2].text, c1.messages[2].text)
  end)
end)

test(
  "multi-turn follow-up round 2 via Dock keeps all 4 turns intact and updates Dock badge",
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
      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "ROUND_ONE_INITIAL question alpha",
      }))

      assert(comments.send_comments({ ws_id = ws.id, target_thread_id = th1.id }))
      wait_for(function()
        return c1.confirmation == "pending" and #c1.messages == 2 and th1.status ~= "running"
      end, 5000, "waiting for round 1 reply")

      assert(comments.set_follow_up(c1.id, "ROUND_TWO_FOLLOWUP please add tests"))
      local st = assert(comments.open_dock())
      st.target_mode = "thread"
      st.target_thread_id = th1.id
      comments.refresh_dock()
      vim.api.nvim_feedkeys("s", "tx", false)

      wait_for(function()
        return #c1.messages == 4 and c1.confirmation == "pending"
      end, 5000, "waiting for round 2 reply")

      assert_eq(c1.messages[1].text, "ROUND_ONE_INITIAL question alpha")
      assert_eq(c1.messages[2].text, "Round 1 reply: refactored function body.")
      assert_eq(c1.messages[3].text, "ROUND_TWO_FOLLOWUP please add tests")
      assert_eq(c1.messages[4].text, "Round 2 reply: added edge-case unit tests.")
      assert_eq(c1.draft_follow_up, nil)
      assert_eq(c1.selected, false)

      local dock_text = helpers.buf_text(st.buf)
      assert_contains(dock_text, "4 turns")
      assert_contains(dock_text, "Agent: Round 2 reply")
    end)
  end
)

test("Dock r resolves comment keeping folded anchor and R reopens it for sending", function()
  with_workspace("dock-resolve-reopen", {
    rules = {
      { contains = "LIFECYCLE_MSG", reply = "[C-1] Handled lifecycle comment." },
    },
  }, function(ws, repo)
    local comments = require("pide.comments")
    local thread = require("pide.thread")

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
      return c1.confirmation == "pending" and #c1.messages == 2 and th1.status ~= "running"
    end, 5000)

    assert(comments.set_follow_up(c1.id, "Temporary follow-up"))
    local st = assert(comments.open_dock())
    vim.api.nvim_feedkeys("r", "tx", false)
    assert_eq(c1.confirmation, "resolved")
    assert_eq(c1.selected, false)
    assert_eq(comments.is_sendable(c1), false)

    local marks = comments.get_anchor_extmarks(app_buf)
    assert_eq(#marks, 1)
    assert_eq(vim.trim(marks[1][4].sign_text or ""), "✓")

    local res_blk, err_blk = comments.send_comments({
      ws_id = ws.id,
      comment_ids = { c1.id },
      target_thread_id = th1.id,
    })
    assert_eq(res_blk, nil)
    assert_eq(err_blk, "no sendable comments")

    vim.api.nvim_set_current_win(st.win)
    vim.api.nvim_feedkeys("R", "tx", false)
    assert_eq(c1.confirmation, "pending")
    assert_eq(c1.draft_follow_up, "Temporary follow-up")
    assert_eq(comments.is_sendable(c1), true)
  end)
end)

test(
  "Dock t opens target Thread with winbar badge and d dismisses without altering Thread",
  function()
    with_workspace("dock-thread-dismiss", {
      rules = {
        { contains = "DISMISS_MSG", reply = "[C-1] Handled dismiss comment." },
      },
    }, function(ws, repo)
      local comments = require("pide.comments")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local app_buf = vim.api.nvim_get_current_buf()
      local th1 = assert(thread.create({ ws_id = ws.id, title = "DismissThread" }))

      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        buf = app_buf,
        start_line = 2,
        end_line = 2,
        text = "DISMISS_MSG fix line 2",
      }))
      assert(comments.send_comments({ ws_id = ws.id, target_thread_id = th1.id }))
      wait_for(function()
        return c1.confirmation == "pending" and #c1.messages == 2 and th1.status ~= "running"
      end, 5000)

      local st = assert(comments.open_dock())
      vim.api.nvim_feedkeys("t", "tx", false)
      assert_eq(ui.active_thread_id(), th1.id)
      local layout = assert(ui.current_thread_windows())
      assert_contains(vim.wo[layout.twin].winbar, "Comments(1)")
      assert_contains(vim.wo[layout.twin].winbar, "_click_toggle")

      local msg_count_before = #th1.messages
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys("d", "tx", false)
      assert_eq(c1.persisted, "dismissed")
      assert_eq(#comments.get_anchor_extmarks(app_buf), 0)
      assert_eq(#st.entries, 0)
      assert_eq(#th1.messages, msg_count_before)
      assert_contains(vim.wo[layout.twin].winbar, "Comments(0)")
    end)
  end
)

test("withdrawing queued follow-up batch rolls back initial draft and follow-up cleanly", function()
  with_workspace("dock-rollback-withdraw", {
    rules = {
      { contains = "SEED_ROUND_ONE", reply = "[C-2] Seeded round 1 answer." },
    },
  }, function(ws)
    local comments = require("pide.comments")
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "RollbackThread" }))
    table.insert(th.queue.system, { id = "sys-1", text = "keep-system" })
    local c_init, c_fu = seed_rollback_pair(ws, th)

    local st = assert(comments.open_dock())
    local res = queue_rollback_pair(ws, th, c_init, c_fu, false)
    assert_eq(res.lane, "follow_up")
    assert_contains(helpers.buf_text(st.buf), "[Queued]")

    assert(thread.withdraw_queue_item(th.id, "follow_up", 1))
    assert_eq(c_init.persisted, "draft")
    assert_eq(c_init.selected, true)
    assert_eq(c_init.target_thread_id, nil)
    assert_eq(comments.runtime_status(ws.id, c_init.id), nil)
    assert_eq(c_fu.persisted, "sent")
    assert_eq(#c_fu.messages, 2)
    assert_eq(c_fu.draft_follow_up, "Unconsumed follow-up text")
    assert_eq(c_fu.confirmation, "pending")
    assert_eq(#th.queue.system, 1)
    thread.stop(th.id)
  end)
end)

test(
  "stopping busy thread rolls back queued steering batch without touching system queue",
  function()
    with_workspace("dock-rollback-stop", {
      rules = {
        { contains = "SEED_ROUND_ONE", reply = "[C-2] Seeded round 1 answer." },
      },
    }, function(ws)
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "RollbackStopThread" }))
      table.insert(th.queue.system, { id = "sys-1", text = "keep-system" })
      local c_init, c_fu = seed_rollback_pair(ws, th)

      local res = queue_rollback_pair(ws, th, c_init, c_fu, true)
      assert_eq(res.lane, "steering")

      assert(thread.stop(th.id))
      assert_eq(c_init.persisted, "draft")
      assert_eq(c_init.selected, true)
      assert_eq(c_init.confirmation, nil)
      assert_eq(c_init.messages[1].text, "Initial draft text")
      assert_eq(c_fu.persisted, "sent")
      assert_eq(#c_fu.messages, 2)
      assert_eq(c_fu.draft_follow_up, "Unconsumed follow-up text")
      assert_eq(c_fu.selected, true)
      assert_eq(c_fu.target_thread_id, th.id)
      assert_eq(#th.queue.system, 1)
    end)
  end
)

test("Dock e edits draft and S steers queued batch to completion", function()
  with_workspace("dock-steer-edit", {
    rules = {
      {
        contains = "SLOW_PRELUDE",
        gate = "dock-steer-prelude",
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
    assert_eq(ed.mode, "edit_draft")
    vim.api.nvim_buf_set_lines(ed.buf, 0, -1, false, { "Edited via Dock e" })
    ed.save()
    comments.close_float({ restore_focus = true })
    assert_eq(c1.messages[1].text, "Edited via Dock e")

    assert(thread.send(th.id, "SLOW_PRELUDE"))
    wait_for(function()
      return th.status == "running"
    end, 3000)

    vim.api.nvim_set_current_win(st.win)
    vim.api.nvim_feedkeys("S", "tx", false)
    assert_eq(comments.runtime_status(ws.id, c1.id), "queued")
    assert_eq(#th.queue.steering, 1)

    assert(helpers.release_gate(th, "dock-steer-prelude"))
    wait_for(function()
      return c1.confirmation == "pending" and #c1.messages == 2
    end, 8000, "waiting for queued steer batch to complete")
    assert_eq(comments.runtime_status(ws.id, c1.id), nil)
    assert_eq(c1.messages[2].text, "Steered queued reply received cleanly.")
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
    assert_eq(sent.queued, true)
    assert_eq(comments.runtime_status(ws.id, c1.id), "queued")
    assert_eq(comments.is_sendable(c1), false)
    assert_eq(comments.set_resolved(c1.id, ws.id), nil)
    assert_eq(comments.set_follow_up(c1.id, "blocked follow-up", ws.id), nil)
    assert_eq(c1.confirmation, nil)
    assert_eq(c1.draft_follow_up, nil)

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

      local bad, bad_err = comments.send_comments({
        ws_id = ws2.id,
        target_thread_id = th1.id,
        notify = false,
      })
      assert_eq(bad, nil)
      assert_eq(bad_err, "target thread belongs to a different workspace")
      assert_eq(#thread.list(ws2.id), 0)

      local res = assert(comments.send_comments({ ws_id = ws2.id, notify = false }))
      assert_eq(res.thread.ws_id, ws2.id)
      assert(res.thread.id ~= th1.id)

      -- Wait for both reply archive and thread settlement before issuing the second ws2 turn.
      wait_for(function()
        return c_ws2.confirmation == "pending" and res.thread.status ~= "running"
      end, 5000, "waiting for ws2 comment reply and idle thread")

      local c_ws2_b = assert(comments.create_comment({
        ws_id = ws2.id,
        file = "helper.lua",
        start_line = 2,
        end_line = 2,
        text = "Workspace 2 follow-on comment",
      }))
      local res2 = assert(comments.send_comments({ ws_id = ws2.id, notify = false }))
      assert_eq(res2.thread.id, res.thread.id)
      assert_eq(#thread.list(ws2.id), 1)
      wait_for(function()
        return c_ws2_b.confirmation == "pending" and res2.thread.status ~= "running"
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
    assert_contains(picker_text, "Combined task")
    assert_contains(picker_text, "Fan-out per comment")

    picker.move(1)
    picker.confirm()
    local form = assert(ui.floats.active_floats()[1], "picker must open unified subagent float")
    local form_text = helpers.buf_text(form.buf)
    assert_contains(form_text, "fanout")
    assert_contains(form_text, "comments=2")
    form.cancel()
  end)
end)

test("Dock <CR> and t jump to cross-workspace execution worktree and child thread", function()
  with_workspace("dock-subagent-jump", {
    rules = {
      { contains = "DOCK_SUBAGENT", reply = "[C-1] Subagent updated app.lua in worktree." },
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
    local res = assert(comments.dispatch_subagent(ws.id, { c1.id }, {
      mode = "combined",
      worktree_base = wt_base,
      silent = true,
    }))
    wait_for(function()
      return c1.confirmation == "pending" and #c1.messages == 2
    end, 8000, "waiting for Dock cross-workspace subagent reply")

    comments.refresh_dock()
    assert_contains(helpers.buf_text(st.buf), "! Worktree:")

    local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
    vim.api.nvim_set_current_win(st.win)
    vim.api.nvim_feedkeys(cr, "tx", false)
    assert_eq(workspace.current().id, res.run.execution_workspace_id)
    local view = assert(comments.current_float())
    assert_eq(view.mode, "view")
    assert_contains(helpers.buf_text(view.buf), "Worktree:")
    view.close({ restore_focus = true })

    assert(workspace.switch(ws.id))
    st = assert(comments.current_dock())
    vim.api.nvim_set_current_win(st.win)
    vim.api.nvim_feedkeys("t", "tx", false)
    assert_eq(ui.active_thread_id(), res.thread.id)
    assert_eq(workspace.current().id, res.run.execution_workspace_id)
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

      local res = assert(comments.dispatch_subagent(ws.id, { c1.id }, {
        mode = "combined",
        worktree_base = wt_base,
        silent = true,
      }))
      wait_for(function()
        return c1.confirmation == "pending" and #c1.messages == 2
      end, 8000, "waiting for base-side cross-workspace subagent reply")

      local st = assert(comments.open_dock())
      local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys(cr, "tx", false)
      assert_eq(workspace.current().id, res.run.execution_workspace_id)
      assert_eq(review_opener_calls, 0)
      local view = assert(comments.current_float())
      view.close({ restore_focus = true })

      assert(workspace.switch(ws.id))
      assert_eq(subagents.get(res.run.run_id).status, "completed")
      assert(workspace.archive(res.run.execution_workspace_id, { force = true }))

      st = assert(comments.current_dock())
      vim.api.nvim_set_current_win(st.win)
      vim.api.nvim_feedkeys(cr, "tx", false)
      assert_eq(review_opener_calls, 1)
    end)
  end
)

test(
  "Dock r resolves preserving saved follow-up without dialog and view float blocks edit",
  function()
    with_workspace("dock-resolve-fu-view", {
      rules = {
        { contains = "INIT_Q", reply = "[C-1] Initial answer." },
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
        return c1.confirmation == "pending" and #c1.messages == 2 and th.status ~= "running"
      end, 5000)

      assert(comments.set_follow_up(c1.id, "PRESERVED_FOLLOWUP verify nil"))
      local st = assert(comments.open_dock())
      vim.api.nvim_set_current_win(st.win)

      vim.api.nvim_feedkeys("r", "tx", false)
      assert_eq(#ui.floats.active_floats(), 0)
      assert_eq(c1.confirmation, "resolved")
      assert_eq(c1.draft_follow_up, "PRESERVED_FOLLOWUP verify nil")

      local resolved_dock = helpers.buf_text(st.buf)
      assert_contains(resolved_dock, "[Resolved]")
      assert_contains(resolved_dock, "Follow-up: PRESERVED_FOLLOWUP")
      assert_contains(resolved_dock, "Selected: 0")

      local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
      vim.api.nvim_feedkeys(cr, "tx", false)
      local view = assert(comments.current_float())
      assert_contains(helpers.buf_text(view.buf), "preserved, reopen to edit/send")
      vim.api.nvim_feedkeys("e", "tx", false)
      assert_eq(comments.current_float().mode, "view")
    end)
  end
)

test("reopening resolved comment in float restores editable follow-up and Dock sends it", function()
  with_workspace("dock-reopen-fu-send", {
    rules = {
      { contains = "PRESERVED_FOLLOWUP", reply = "[C-1] Follow-up answer." },
      { contains = "INIT_Q", reply = "[C-1] Initial answer." },
    },
  }, function(ws, repo)
    local comments = require("pide.comments")
    local thread = require("pide.thread")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local th = assert(thread.create({ ws_id = ws.id, title = "ReopenFuThread" }))
    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "INIT_Q check line 2",
    }))

    assert(comments.send_comments({ ws_id = ws.id, target_thread_id = th.id, notify = false }))
    wait_for(function()
      return c1.confirmation == "pending" and #c1.messages == 2 and th.status ~= "running"
    end, 5000)

    assert(comments.set_follow_up(c1.id, "PRESERVED_FOLLOWUP verify nil"))
    assert(comments.set_resolved(c1.id, ws.id))

    local st = assert(comments.open_dock())
    local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
    vim.api.nvim_feedkeys(cr, "tx", false)
    vim.api.nvim_feedkeys("R", "tx", false)
    assert_eq(c1.confirmation, "pending")
    assert_eq(c1.draft_follow_up, "PRESERVED_FOLLOWUP verify nil")

    vim.api.nvim_feedkeys("e", "tx", false)
    local ed = assert(comments.current_float())
    assert_eq(ed.mode, "follow_up")
    assert_eq(helpers.buf_text(ed.buf), "PRESERVED_FOLLOWUP verify nil")
    ed.cancel()

    vim.api.nvim_set_current_win(st.win)
    vim.api.nvim_feedkeys(" s", "tx", false)
    wait_for(function()
      return #c1.messages == 4 and c1.confirmation == "pending"
    end, 6000, "waiting for preserved follow-up reply")
    assert_eq(c1.messages[3].text, "PRESERVED_FOLLOWUP verify nil")
    assert_eq(c1.messages[4].text, "Follow-up answer.")
  end)
end)

test("Dock shows Processing on immediate send and Unverified notice on partial reply", function()
  with_workspace("dock-processing-unverified", {
    rules = {
      {
        contains = "DOCK_PARTIAL",
        turns = {
          {
            tool_call = { name = "read", path = "app.lua", gate = "dock-partial-tool" },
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
    assert_contains(helpers.buf_text(st.buf), "[Processing]")
    assert_eq(comments.set_resolved(c1.id, ws.id), nil)
    assert_eq(comments.set_resolved(c2.id, ws.id), nil)

    assert(helpers.release_gate(th, "dock-partial-tool"))
    wait_for(function()
      return th.status ~= "running" and c1.confirmation == "pending"
    end, 8000, "waiting for Dock partial reply")

    comments.refresh_dock()
    assert_contains(helpers.buf_text(st.buf), "! Unverified:")
    assert_eq(#c1.messages, 2)
    assert_eq(#c2.messages, 1)
    assert_eq(c2.confirmation, nil)
  end)
end)

suite.run()
