local pide = require("pide")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local assert_eq = helpers.assert_eq
local assert_contains = helpers.assert_contains
local wait_for = helpers.wait_for

local function with_workspace(prefix, fn)
  local orig_cwd = vim.fn.getcwd()
  helpers.with_workspace({ prefix = prefix }, function(ctx)
    local function restart()
      helpers.reset_all_modules()
      helpers.cleanup_nvim(orig_cwd)
      vim.g.mapleader = " "
      pide.setup({ agent = { command = ctx.cmd } })
    end
    fn(ctx.ws, ctx.repo, { run_dir = ctx.run_dir, restart = restart })
  end)
end

local function make_legacy_v1_payload(repo, run_dir)
  local util = require("pide.util")
  return {
    version = 1,
    next_seq = 3,
    comments = {
      {
        id = "C-1",
        workspace_id = "ws-default-legacy-99",
        file = "app.lua",
        source_type = "file",
        side = "modified",
        range = { start_line = 1, end_line = 1 },
        orig_range = { start_line = 1, end_line = 1 },
        quote = "local a = 1",
        anchor = "anchored",
        persisted = "sent",
        confirmation = "pending",
        messages = {
          { role = "user", text = "Legacy comment 1", ts = 100 },
          { role = "agent", text = "Legacy reply 1", ts = 101 },
        },
        selected = false,
        target_thread_id = "t-legacy-1",
        target_label = "Legacy Thread",
        review_closure = {
          execution_workspace_id = "ws-default-legacy-99",
          execution_workspace_root = util.normalize_path(repo),
          execution_file = "app.lua",
          execution_range = { start_line = 1, end_line = 1 },
          cross_workspace = false,
        },
      },
      {
        id = "C-2",
        workspace_id = "ws-default-legacy-99",
        file = "helper.lua",
        source_type = "file",
        side = "modified",
        range = { start_line = 2, end_line = 2 },
        orig_range = { start_line = 2, end_line = 2 },
        quote = "function M.double(x)",
        anchor = "anchored",
        persisted = "sent",
        confirmation = "pending",
        messages = { { role = "user", text = "Legacy comment 2", ts = 102 } },
        selected = false,
        review_closure = {
          execution_workspace_id = "ws-managed-old-7",
          execution_workspace_root = util.normalize_path(run_dir .. "/other-worktree"),
          execution_workspace_name = "Old Display Name",
          execution_file = "helper.lua",
          execution_range = { start_line = 2, end_line = 2 },
          cross_workspace = true,
        },
      },
    },
  }
end

local function setup_twin_reverse_reopen(ctx)
  local comments = require("pide.comments")
  local thread = require("pide.thread")
  local workspace = require("pide.workspace")

  local repo_a, repo_b = helpers.make_twin_repos(ctx.run_dir, "repo")
  local ws_a = assert(workspace.open_default(repo_a, { silent = true }))
  local ws_b = assert(workspace.open_default(repo_b, { silent = true }))
  local old_a_id = ws_a.id
  local origin_a = assert(workspace.origin_of(ws_a))
  local origin_b = assert(workspace.origin_of(ws_b))

  local ca1 = assert(comments.create_comment({
    ws_id = ws_a.id,
    file = "app.lua",
    start_line = 1,
    end_line = 1,
    text = "A_INITIAL_TEXT",
  }))
  local cb1 = assert(comments.create_comment({
    ws_id = ws_b.id,
    file = "app.lua",
    start_line = 1,
    end_line = 1,
    text = "B_INITIAL_TEXT",
  }))

  local tb = assert(thread.create({ ws_id = ws_b.id, title = "ThreadB" }))
  assert(comments.send_comments({
    ws_id = ws_b.id,
    comment_ids = { cb1.id },
    target_thread_id = tb.id,
    notify = false,
  }))
  wait_for(function()
    return cb1.persisted == "sent"
      and cb1.confirmation == "pending"
      and #cb1.messages == 2
      and tb.status ~= "running"
  end, 8000, "waiting for repo B reply")

  local ta = assert(thread.create({ ws_id = ws_a.id, title = "ThreadA" }))
  assert(thread.send(ta.id, "HOLD:twin-a"))
  wait_for(function()
    return ta.status == "running"
  end, 3000)
  assert(comments.send_comments({
    ws_id = ws_a.id,
    comment_ids = { ca1.id },
    target_thread_id = ta.id,
    notify = false,
  }))
  local stale_qid = ta.queue.follow_up[1].id

  ws_a.store:close()
  ws_b.store:close()
  helpers.reset_all_modules()
  pide.setup({ agent = { command = ctx.cmd } })

  -- Reopen in reverse order so repo B reuses repo A's previous ws.id.
  local ws_b2 = assert(workspace.open_default(repo_b, { silent = true }))
  local ws_a2 = assert(workspace.open_default(repo_a, { silent = true }))
  assert_eq(ws_b2.id, old_a_id, "repo B must reuse repo A's old ws.id")

  assert(comments.restore_workspace(ws_b2))
  assert(comments.restore_workspace(ws_a2))
  local tb2 = assert(assert(thread.restore_workspace(ws_b2))[1])
  local ta2 = assert(assert(thread.restore_workspace(ws_a2))[1])
  return {
    repo_a = repo_a,
    repo_b = repo_b,
    ws_a2 = ws_a2,
    ws_b2 = ws_b2,
    origin_a = origin_a,
    origin_b = origin_b,
    ta2 = ta2,
    tb2 = tb2,
    stale_qid = stale_qid,
  }
end

local function seed_three_comments(ws)
  local comments = require("pide.comments")
  assert(comments.create_comment({
    ws_id = ws.id,
    file = "app.lua",
    start_line = 1,
    end_line = 1,
    text = "Draft comment",
  }))
  local c2 = assert(comments.create_comment({
    ws_id = ws.id,
    file = "app.lua",
    start_line = 2,
    end_line = 3,
    text = "Initial question",
  }))
  assert(comments.mark_sent(c2.id, {
    target_thread_id = "thread-42",
    target_label = "Refactor",
    turn_ref = "turn-1",
  }))
  assert(comments.append_message(c2.id, {
    role = "agent",
    text = "Done updating lines 2-3.",
    turn_ref = "turn-1",
  }))
  assert(comments.set_follow_up(c2.id, "Also add a unit test"))

  local c3 = assert(comments.create_comment({
    ws_id = ws.id,
    file = "app.lua",
    start_line = 4,
    end_line = 4,
    text = "Will be resolved",
  }))
  assert(comments.mark_sent(c3.id))
  assert(comments.set_resolved(c3.id))
  return c2, c3
end

local function seed_resolved_with_followup(ws, follow_up_text)
  local comments = require("pide.comments")
  local c = assert(comments.create_comment({
    ws_id = ws.id,
    file = "app.lua",
    start_line = 2,
    end_line = 2,
    text = "Initial review question",
  }))
  assert(comments.mark_sent(c.id, { target_thread_id = "th-1", target_label = "T1" }))
  assert(comments.record_agent_reply(c.id, { text = "Initial agent reply", turn_ref = "th-1:e2" }))
  assert(comments.set_follow_up(c.id, follow_up_text))
  assert(comments.set_resolved(c.id, ws.id))
  return c
end

local suite = helpers.new_suite("comments")
local test = suite.test

test("create_comment captures basis, base_ref SHA, snapshot, and normalized range", function()
  with_workspace("cm-create-basic", function(ws, repo)
    local comments = require("pide.comments")
    local head_sha = helpers.git(repo, "rev-parse", "HEAD")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local buf = vim.api.nvim_get_current_buf()

    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      buf = buf,
      start_line = 2,
      end_line = 2,
      text = "Rename b to count",
    }))
    assert_eq(c1.id, "C-1")
    assert_eq(c1.base_ref, head_sha)
    assert_eq(c1.quote, "local b = 2")
    assert_eq(c1.snapshot.quote, c1.quote)
    assert_eq(c1.basis, "local a = 1\nlocal b = 2\nlocal c = 3\nreturn a + b + c\n")
    assert_eq(c1.persisted, "draft")
    assert_eq(c1.messages[1].text, "Rename b to count")
    assert_eq(vim.bo[buf].modified, false)

    local c2 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 4,
      end_line = 2,
      text = "Extract helper function",
    }))
    assert_eq(c2.id, "C-2")
    assert_eq(c2.range, { start_line = 2, end_line = 4 })
    assert_eq(c2.quote, "local b = 2\nlocal c = 3\nreturn a + b + c")
  end)
end)

test("create_comment captures unsaved dirty buffer lines and base-side git ref", function()
  with_workspace("cm-create-dirty-base", function(ws, repo)
    local comments = require("pide.comments")
    local head_sha = helpers.git(repo, "rev-parse", "HEAD")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(buf, 2, 3, false, { "local c = 999 -- unsaved edit" })

    local c_dirty = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 3,
      end_line = 3,
      text = "Check dirty line",
    }))
    assert_eq(c_dirty.quote, "local c = 999 -- unsaved edit")
    assert_contains(c_dirty.basis, "local c = 999 -- unsaved edit")

    local c_base = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      source_type = "diff",
      side = "base",
      base_ref = "HEAD",
      start_line = 3,
      end_line = 3,
      text = "Original line before change",
    }))
    assert_eq(c_base.side, "base")
    assert_eq(c_base.source_type, "diff")
    assert_eq(c_base.base_ref, head_sha)
    assert_eq(c_base.quote, "local c = 3")
  end)
end)

test("create_comment rejects invalid base_ref and read-only workspace mutations", function()
  with_workspace("cm-create-guards", function(ws)
    local comments = require("pide.comments")
    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Rename b to count",
    }))

    local bad_base = comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      source_type = "diff",
      side = "base",
      base_ref = "nonexistent-commit-ref-xyz",
      start_line = 1,
      end_line = 1,
      text = "Missing base ref",
    })
    assert_eq(bad_base, nil)

    ws.read_only = true
    local ro_c, ro_err = comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "blocked",
    })
    assert_eq(ro_c, nil)
    assert_eq(ro_err, "read_only")
    assert_eq(#comments.list(ws.id), 1)

    local ed_c, ed_err = comments.edit_draft(c1.id, "blocked")
    assert_eq(ed_c, nil)
    assert_eq(ed_err, "read_only")
    assert_eq(c1.messages[1].text, "Rename b to count")
    ws.read_only = false
  end)
end)

test("atomic comments.json persistence restores comments, sequence, and extmark anchors", function()
  with_workspace("cm-persist", function(ws1, repo, ctx)
    local comments = require("pide.comments")
    local workspace = require("pide.workspace")

    local c2 = seed_three_comments(ws1)
    assert_eq(vim.fn.filereadable(repo .. "/.pide/comments.json"), 1)
    assert_eq(#vim.fn.glob(repo .. "/.pide/comments.json.tmp*", false, true), 0)

    local expected_snap = vim.deepcopy(c2.snapshot)
    ctx.restart()
    local ws2 = assert(workspace.open_default(repo, { silent = true }))
    local restored, rerr = comments.restore_workspace(ws2)
    assert_eq(rerr, nil)
    assert_eq(#restored, 3)

    local r2 = assert(comments.get(c2.id))
    assert_eq(r2.target_thread_id, "thread-42")
    assert_eq(r2.draft_follow_up, "Also add a unit test")
    assert_eq(r2.snapshot, expected_snap)
    assert_eq(#r2.messages, 2)

    local c4 = assert(comments.create_comment({
      ws_id = ws2.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "After restart",
    }))
    assert_eq(c4.id, "C-4")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    assert_eq(#comments.get_anchor_extmarks(vim.api.nvim_get_current_buf()), 4)
  end)
end)

test("persist write failure leaves in-memory comment state untouched", function()
  with_workspace("cm-write-fail", function(ws)
    local comments = require("pide.comments")
    local c = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "Resolved comment",
    }))
    assert(comments.mark_sent(c.id))
    assert(comments.set_resolved(c.id))

    local orig_write = ws.store.write_json
    ws.store.write_json = function()
      return false, "simulated disk error"
    end
    local fail_reopen, err = comments.reopen(c.id, ws.id)
    ws.store.write_json = orig_write

    assert_eq(fail_reopen, nil)
    assert_contains(err, "simulated disk error")
    assert_eq(c.confirmation, "resolved")
  end)
end)

test("draft comments edit in place and block follow-up before send", function()
  with_workspace("cm-state-draft", function(ws)
    local comments = require("pide.comments")
    local c = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "First draft",
    }))
    assert_eq(comments.is_sendable(c), true)
    assert(comments.edit_draft(c.id, "Refined draft"))
    assert_eq(c.messages[1].text, "Refined draft")

    local fu, fu_err = comments.set_follow_up(c.id, "too early")
    assert_eq(fu, nil)
    assert_eq(type(fu_err), "string")
  end)
end)

test("sent comments keep historical messages immutable", function()
  with_workspace("cm-state-sent", function(ws)
    local comments = require("pide.comments")
    local c = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Refined draft",
    }))
    assert(comments.mark_sent(c.id, { target_thread_id = "th-1", turn_ref = "t1" }))
    assert_eq(c.persisted, "sent")
    assert_eq(c.confirmation, "pending")
    assert_eq(c.selected, false)
    assert_eq(comments.is_sendable(c), false)

    local tamper, tamper_err = comments.edit_draft(c.id, "mutated history")
    assert_eq(tamper, nil)
    assert_eq(type(tamper_err), "string")
    assert_eq(c.messages[1].text, "Refined draft")
  end)
end)

test(
  "set_follow_up auto-selects comment and mark_sent appends turn without mutating history",
  function()
    with_workspace("cm-state-followup", function(ws)
      local comments = require("pide.comments")
      local c = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "Refined draft",
      }))
      assert(comments.mark_sent(c.id, { target_thread_id = "th-1", turn_ref = "t1" }))
      assert(comments.append_message(c.id, {
        role = "agent",
        text = "Explained line 2.",
        turn_ref = "t1",
      }))

      assert(comments.set_follow_up(c.id, "What about nil input?"))
      assert_eq(c.selected, true)
      assert_eq(comments.is_sendable(c), true)
      assert_eq(#c.messages, 2)

      assert(comments.mark_sent(c.id, { turn_ref = "t2" }))
      assert_eq(#c.messages, 3)
      assert_eq(c.messages[1].text, "Refined draft")
      assert_eq(c.messages[3].text, "What about nil input?")
      assert_eq(c.draft_follow_up, nil)
      assert_eq(comments.is_sendable(c), false)
    end)
  end
)

test("resolved comments block follow-up and reopen restores pending", function()
  with_workspace("cm-state-resolved", function(ws)
    local comments = require("pide.comments")
    local c = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Sent comment",
    }))
    assert(comments.mark_sent(c.id))
    assert(comments.set_resolved(c.id))
    assert_eq(c.confirmation, "resolved")
    assert_eq(comments.is_sendable(c), false)
    assert_eq(comments.set_follow_up(c.id, "blocked while resolved"), nil)

    assert(comments.reopen(c.id))
    assert_eq(c.confirmation, "pending")
    assert(comments.set_follow_up(c.id, "Follow-up after reopen"))
    assert_eq(comments.is_sendable(c), true)
  end)
end)

test("dismissed comments clear selection, block follow-up, and leave line index", function()
  with_workspace("cm-state-dismissed", function(ws)
    local comments = require("pide.comments")
    local c = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Sent comment",
    }))
    assert(comments.mark_sent(c.id))
    assert(comments.set_follow_up(c.id, "Pending follow-up"))

    assert(comments.dismiss(c.id))
    assert_eq(c.persisted, "dismissed")
    assert_eq(c.selected, false)
    assert_eq(comments.is_sendable(c), false)
    assert_eq(comments.set_follow_up(c.id, "blocked while dismissed"), nil)
    assert_eq(comments.find_at_line(ws.id, "app.lua", 2), nil)
  end)
end)

test(
  "extmark anchors render anchored, outdated, and resolved signs with zero virt_lines",
  function()
    with_workspace("cm-anchors-signs", function(ws, repo)
      local comments = require("pide.comments")
      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local buf = vim.api.nvim_get_current_buf()

      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        buf = buf,
        start_line = 1,
        end_line = 2,
        text = "Anchored range",
      }))
      local c2 = assert(comments.create_comment({
        ws_id = ws.id,
        buf = buf,
        start_line = 4,
        end_line = 4,
        text = "Outdated anchor",
      }))
      c2.anchor = "outdated"
      comments.refresh_anchors(buf)

      local marks = comments.get_anchor_extmarks(buf)
      assert_eq(#marks, 2)
      assert_eq(vim.bo[buf].modified, false)

      local signs = {}
      local has_virt = false
      for _, m in ipairs(marks) do
        local details = m[4]
        if details.virt_lines ~= nil or details.virt_lines_above ~= nil then
          has_virt = true
        end
        signs[m[2] + 1] = vim.trim(details.sign_text or "")
      end
      assert_eq(has_virt, false)
      assert_eq(signs[1], "●")
      assert_eq(signs[4], "!")

      assert(comments.mark_sent(c1.id))
      assert(comments.set_resolved(c1.id))
      marks = comments.get_anchor_extmarks(buf)
      assert_eq(#marks, 2)
      assert_eq(vim.trim(marks[1][4].sign_text or ""), "✓")
    end)
  end
)

test("dismissing comments clears extmark anchors immediately without dirtying buffer", function()
  with_workspace("cm-anchors-dismiss", function(ws, repo)
    local comments = require("pide.comments")
    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local buf = vim.api.nvim_get_current_buf()

    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      buf = buf,
      start_line = 1,
      end_line = 2,
      text = "First anchor",
    }))
    local c2 = assert(comments.create_comment({
      ws_id = ws.id,
      buf = buf,
      start_line = 4,
      end_line = 4,
      text = "Second anchor",
    }))

    assert(comments.dismiss(c1.id))
    local marks = comments.get_anchor_extmarks(buf)
    assert_eq(#marks, 1)
    assert_eq(marks[1][2] + 1, 4)

    assert(comments.dismiss(c2.id))
    assert_eq(#comments.get_anchor_extmarks(buf), 0)
    assert_eq(vim.bo[buf].modified, false)
  end)
end)

test("<leader>ac creates single-line and visual range comments and cancels on Esc", function()
  with_workspace("cm-floats-create", function(ws, repo)
    local comments = require("pide.comments")
    local keys = require("pide.keys")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local code_win = vim.api.nvim_get_current_win()
    local code_buf = vim.api.nvim_get_current_buf()
    local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
    local save_key = vim.api.nvim_replace_termcodes("<C-x><CR>", true, false, true)
    local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)

    keys.arm_leader_seq({ start_line = 2, end_line = 2 })
    vim.api.nvim_feedkeys("cLine one" .. cr .. "Line two" .. save_key, "tx", false)

    local c1 = assert(comments.find_at_line(ws.id, "app.lua", 2))
    assert_eq(c1.messages[1].text, "Line one\nLine two")
    assert_eq(vim.bo[code_buf].modified, false)

    local view = assert(comments.current_float())
    assert_eq(view.mode, "view")
    assert_eq(vim.fn.mode(), "n")
    vim.api.nvim_feedkeys(esc, "tx", false)
    assert_eq(comments.current_float(), nil)
    assert_eq(vim.api.nvim_get_current_win(), code_win)

    keys.arm_leader_seq({ start_line = 3, end_line = 4, visual = true })
    vim.api.nvim_feedkeys("cunsaved note" .. esc, "tx", false)
    assert_eq(comments.find_at_line(ws.id, "app.lua", 3), nil)

    keys.arm_leader_seq({ start_line = 3, end_line = 4, visual = true })
    vim.api.nvim_feedkeys("cCheck sum logic" .. save_key, "tx", false)
    local c2 = assert(comments.find_at_line(ws.id, "app.lua", 3))
    assert_eq(c2.range, { start_line = 3, end_line = 4 })
    vim.api.nvim_feedkeys("q", "tx", false)
  end)
end)

test("<leader>ac edits draft via PideSend and returns to view mode", function()
  with_workspace("cm-floats-edit", function(ws, repo)
    local comments = require("pide.comments")
    local keys = require("pide.keys")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Initial draft",
    }))

    keys.arm_leader_seq({ start_line = 2, end_line = 2 })
    keys.dispatch_key("c")
    local draft_ed = assert(comments.current_float())
    assert_eq(draft_ed.mode, "edit_draft")
    vim.api.nvim_buf_set_lines(draft_ed.buf, 0, -1, false, { "Edited draft prompt" })
    vim.cmd("PideSend")
    assert_eq(c1.messages[1].text, "Edited draft prompt")
    assert_eq(comments.current_float().mode, "view")
    vim.api.nvim_feedkeys(esc, "tx", false)
    assert_eq(comments.current_float(), nil)
  end)
end)

test("follow-up editor protects read-only history and closes on cancel or tab switch", function()
  with_workspace("cm-floats-followup", function(ws, repo)
    local comments = require("pide.comments")
    local keys = require("pide.keys")
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
    local save_key = vim.api.nvim_replace_termcodes("<C-x><CR>", true, false, true)
    local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
    local function open_comment_at(line)
      keys.arm_leader_seq({ start_line = line, end_line = line })
      keys.dispatch_key("c")
      return comments.current_float()
    end

    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Initial draft",
    }))
    assert(comments.mark_sent(c1.id, { turn_ref = "turn-1" }))
    assert(comments.append_message(c1.id, {
      role = "agent",
      text = "Renamed variable cleanly.",
      turn_ref = "turn-1",
    }))

    open_comment_at(2)
    vim.api.nvim_feedkeys("e", "tx", false)
    local fu_ed = assert(comments.current_float())
    assert_eq(fu_ed.mode, "follow_up")
    assert_eq(vim.bo[fu_ed.history_buf].modifiable, false)
    local hist_win = fu_ed.history_win
    fu_ed.cancel()
    assert_eq(vim.api.nvim_win_is_valid(hist_win), false)

    open_comment_at(2)
    vim.api.nvim_feedkeys("eVerify nil" .. cr .. "edge case" .. save_key, "tx", false)
    assert_eq(c1.draft_follow_up, "Verify nil\nedge case")
    vim.api.nvim_feedkeys(esc, "tx", false)

    assert_eq(open_comment_at(2).mode, "follow_up")
    assert(ui.activate_tab(1))
    assert_eq(comments.current_float(), nil)
    assert_eq(#ui.floats.active_floats(), 0)
  end)
end)

test("comment view float guards edit while resolved and reopens to allow follow-up", function()
  with_workspace("cm-floats-resolved", function(ws, repo)
    local comments = require("pide.comments")
    local keys = require("pide.keys")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local code_win = vim.api.nvim_get_current_win()
    local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)

    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Sent comment",
    }))
    assert(comments.mark_sent(c1.id, { turn_ref = "turn-1" }))

    keys.arm_leader_seq({ start_line = 2, end_line = 2 })
    keys.dispatch_key("c")
    vim.api.nvim_feedkeys("r", "tx", false)
    assert_eq(c1.confirmation, "resolved")
    assert_eq(c1.selected, false)
    vim.api.nvim_feedkeys("e", "tx", false)
    assert_eq(comments.current_float().mode, "view")

    vim.api.nvim_feedkeys("R", "tx", false)
    assert_eq(c1.confirmation, "pending")
    vim.api.nvim_feedkeys("e", "tx", false)
    assert_eq(comments.current_float().mode, "follow_up")
    vim.api.nvim_feedkeys(esc, "tx", false)
    assert_eq(vim.api.nvim_get_current_win(), code_win)
  end)
end)

test("multi-workspace restore preserves immutable C-1 IDs and per-workspace sequences", function()
  with_workspace("cm-multi", function(ws_a, repo_a, ctx)
    local comments = require("pide.comments")
    local workspace = require("pide.workspace")
    local repo_b = helpers.make_git_repo(ctx.run_dir, "repo-b")

    local ca1 = assert(comments.create_comment({
      ws_id = ws_a.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "Workspace A comment",
    }))
    local ws_b = assert(workspace.open_default(repo_b, { silent = true }))
    local cb1 = assert(comments.create_comment({
      ws_id = ws_b.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Workspace B comment",
    }))

    ctx.restart()
    local ws_a2 = assert(workspace.open_default(repo_a, { silent = true }))
    local ws_b2 = assert(workspace.open_default(repo_b, { silent = true }))
    assert(comments.restore_workspace(ws_a2))
    assert(comments.restore_workspace(ws_b2))

    assert_eq(comments.get(ca1.id, ws_a2.id).messages[1].text, "Workspace A comment")
    assert_eq(comments.get(cb1.id, ws_b2.id).messages[1].text, "Workspace B comment")

    assert(workspace.switch(ws_a2.id))
    assert_eq(comments.get("C-1").workspace_id, ws_a2.id)
    assert(workspace.switch(ws_b2.id))
    assert_eq(comments.get("C-1").workspace_id, ws_b2.id)

    local ca2 = assert(comments.create_comment({
      ws_id = ws_a2.id,
      file = "app.lua",
      start_line = 3,
      end_line = 3,
      text = "Second in A",
    }))
    assert_eq(ca2.id, "C-2")
    local saved_b = assert(ws_b2.store:read_json("comments.json", {}))
    assert_eq(#saved_b.comments, 1)
    assert_eq(saved_b.next_seq, 2)
  end)
end)

test(
  "comments reject explicit unknown ws_id without fallback to buffer or active workspace",
  function()
    with_workspace("cm-unknown-ws", function(ws, repo)
      local comments = require("pide.comments")
      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local buf = vim.api.nvim_get_current_buf()

      local c, err = comments.create_comment({
        ws_id = "ws-nonexistent",
        buf = buf,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "must fail",
      })
      assert_eq(c, nil)
      assert_contains(err, "not found")
      assert_eq(#comments.list(ws.id), 0)

      local sent, send_err = comments.send_comments({ ws_id = "ws-nonexistent", notify = false })
      assert_eq(sent, nil)
      assert_contains(send_err, "not found")

      local sub, sub_err = comments.dispatch_subagent("ws-nonexistent", nil, { notify = false })
      assert_eq(sub, nil)
      assert_contains(sub_err, "not found")
    end)
  end
)

test("reset_all preserves persisted comments.json", function()
  with_workspace("cm-reset-preserve", function(ws, repo)
    local comments = require("pide.comments")
    assert_eq(comments.index_state(ws.id), "empty")
    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "Keep me",
    }))
    assert_eq(c1.id, "C-1")
    assert_eq(comments.index_state(ws.id), "loaded")
    local saved_raw = helpers.read_file(repo .. "/.pide/comments.json")

    pide.reset_all()
    pide.reset_all()
    assert_eq(helpers.read_file(repo .. "/.pide/comments.json"), saved_raw)
  end)
end)

test("unloaded comments.json blocks writes until restore_workspace succeeds", function()
  with_workspace("cm-unloaded-guard", function(ws, repo)
    local comments = require("pide.comments")
    local workspace = require("pide.workspace")

    assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "Keep me",
    }))
    local saved_raw = helpers.read_file(repo .. "/.pide/comments.json")

    pide.reset_all()
    local ws2 = assert(workspace.open_default(repo, { silent = true }))
    assert_eq(comments.index_state(ws2.id), "unloaded")
    local blocked, block_err = comments.create_comment({
      ws_id = ws2.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Clobber C-1",
    })
    assert_eq(blocked, nil)
    assert_contains(block_err, "unloaded")
    assert_eq(helpers.read_file(repo .. "/.pide/comments.json"), saved_raw)

    local restored, rerr = comments.restore_workspace(ws2)
    assert_eq(rerr, nil)
    assert_eq(#restored, 1)
    assert_eq(comments.index_state(ws2.id), "loaded")
    local c2 = assert(comments.create_comment({
      ws_id = ws2.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Second comment",
    }))
    assert_eq(c2.id, "C-2")
  end)
end)

test("corrupt comments.json blocks writes and preserves disk payload", function()
  with_workspace("cm-corrupt-guard", function(_, repo, ctx)
    local comments = require("pide.comments")
    local workspace = require("pide.workspace")

    for _, bad_payload in ipairs({
      "{broken",
      vim.json.encode({ version = 99, next_seq = 1, comments = {} }),
      vim.json.encode({
        version = 1,
        next_seq = 3,
        comments = {
          { id = "C-1", file = "app.lua" },
          { id = "C-1", file = "app.lua" },
        },
      }),
    }) do
      ctx.restart()
      vim.fn.mkdir(repo .. "/.pide", "p")
      vim.fn.writefile({ bad_payload }, repo .. "/.pide/comments.json")
      local corrupt_raw = helpers.read_file(repo .. "/.pide/comments.json")
      local ws_bad = assert(workspace.open_default(repo, { silent = true }))
      local bad_res, bad_err = comments.restore_workspace(ws_bad)
      assert_eq(#bad_res, 0)
      assert_eq(type(bad_err), "string")
      assert_eq(comments.index_state(ws_bad.id), "corrupt")

      local bad_c = comments.create_comment({
        ws_id = ws_bad.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "Blocked",
      })
      assert_eq(bad_c, nil)
      assert_eq(helpers.read_file(repo .. "/.pide/comments.json"), corrupt_raw)
    end
  end)
end)

test(
  "twin repos reopened in reverse order refuse stale post-restart withdraw with zero disk writes",
  function()
    helpers.with_workspace({
      prefix = "cm-twin-stale",
      open_default = false,
      reply_rules = {
        rules = {
          { contains = "B_INITIAL_TEXT", reply = "[C-1] Replied in repo B." },
        },
      },
    }, function(ctx)
      local comments = require("pide.comments")
      local thread = require("pide.thread")
      local env = setup_twin_reverse_reopen(ctx)

      local raw_a_c = helpers.read_file(env.repo_a .. "/.pide/comments.json")
      local raw_b_c = helpers.read_file(env.repo_b .. "/.pide/comments.json")
      local raw_a_t = helpers.read_file(env.repo_a .. "/.pide/threads.json")
      local raw_b_t = helpers.read_file(env.repo_b .. "/.pide/threads.json")

      local stale_w, stale_err = thread.withdraw_queue_item(env.ta2.id, "follow_up", env.stale_qid)
      assert_eq(stale_w, nil)
      assert_eq(type(stale_err), "string")
      assert_eq(helpers.read_file(env.repo_a .. "/.pide/comments.json"), raw_a_c)
      assert_eq(helpers.read_file(env.repo_b .. "/.pide/comments.json"), raw_b_c)
      assert_eq(helpers.read_file(env.repo_a .. "/.pide/threads.json"), raw_a_t)
      assert_eq(helpers.read_file(env.repo_b .. "/.pide/threads.json"), raw_b_t)
      assert_eq(#comments.get_by_origin(env.origin_b, "C-1").messages, 2)
    end)
  end
)

test("twin repos reopened in reverse order isolate live initial withdraw to repo A", function()
  helpers.with_workspace({
    prefix = "cm-twin-live-a",
    open_default = false,
    reply_rules = {
      rules = {
        { contains = "B_INITIAL_TEXT", reply = "[C-1] Replied in repo B." },
      },
    },
  }, function(ctx)
    local comments = require("pide.comments")
    local thread = require("pide.thread")
    local env = setup_twin_reverse_reopen(ctx)
    local raw_b_comments = helpers.read_file(env.repo_b .. "/.pide/comments.json")

    local ca2 = assert(comments.create_comment({
      ws_id = env.ws_a2.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "A_LIVE_INITIAL",
    }))
    assert(thread.send(env.ta2.id, "HOLD:live-a"))
    wait_for(function()
      return env.ta2.status == "running"
    end, 3000)
    local send_a2 = assert(comments.send_comments({
      ws_id = env.ws_a2.id,
      comment_ids = { ca2.id },
      target_thread_id = env.ta2.id,
      notify = false,
    }))
    assert_eq(send_a2.queued, true)
    local live_a_qid = env.ta2.queue.follow_up[#env.ta2.queue.follow_up].id
    assert(live_a_qid ~= env.stale_qid)

    assert(thread.withdraw_queue_item(env.ta2.id, "follow_up", live_a_qid))
    assert_eq(ca2.persisted, "draft")
    assert_eq(ca2.selected, true)
    assert_eq(ca2.messages[1].text, "A_LIVE_INITIAL")
    assert_eq(ca2.target_thread_id, nil)
    assert_eq(ca2.target_origin, nil)
    assert_eq(helpers.read_file(env.repo_b .. "/.pide/comments.json"), raw_b_comments)
    assert(thread.stop(env.ta2.id))
  end)
end)

test("twin repos reopened in reverse order isolate live follow-up withdraw to repo B", function()
  helpers.with_workspace({
    prefix = "cm-twin-live-b",
    open_default = false,
    reply_rules = {
      rules = {
        { contains = "B_INITIAL_TEXT", reply = "[C-1] Replied in repo B." },
      },
    },
  }, function(ctx)
    local comments = require("pide.comments")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")
    local env = setup_twin_reverse_reopen(ctx)

    local cb1_r = assert(comments.get_by_origin(env.origin_b, "C-1"))
    local raw_a_comments = helpers.read_file(env.repo_a .. "/.pide/comments.json")
    local prev_target = cb1_r.target_thread_id
    local prev_origin = vim.deepcopy(cb1_r.target_origin)

    assert(comments.set_follow_up(cb1_r.id, "B_LIVE_FOLLOWUP", env.ws_b2.id))
    assert(thread.send(env.tb2.id, "HOLD:live-b"))
    wait_for(function()
      return env.tb2.status == "running"
    end, 3000)
    assert(comments.send_comments({
      ws_id = env.ws_b2.id,
      comment_ids = { cb1_r.id },
      target_thread_id = env.tb2.id,
      notify = false,
    }))
    local live_b_qid = env.tb2.queue.follow_up[#env.tb2.queue.follow_up].id
    assert(thread.withdraw_queue_item(env.tb2.id, "follow_up", live_b_qid))

    assert_eq(cb1_r.persisted, "sent")
    assert_eq(cb1_r.confirmation, "pending")
    assert_eq(cb1_r.draft_follow_up, "B_LIVE_FOLLOWUP")
    assert_eq(cb1_r.selected, true)
    assert_eq(#cb1_r.messages, 2)
    assert_eq(cb1_r.target_thread_id, prev_target)
    assert_eq(workspace.same_origin(cb1_r.target_origin, prev_origin), true)
    assert_eq(helpers.read_file(env.repo_a .. "/.pide/comments.json"), raw_a_comments)
    thread.stop(env.tb2.id)
  end)
end)

test("renamed workspace keeps comment origin lookup intact", function()
  helpers.with_workspace({ prefix = "cm-origin-rename", open_default = false }, function(ctx)
    local comments = require("pide.comments")
    local workspace = require("pide.workspace")

    local repo_a, repo_b = helpers.make_twin_repos(ctx.run_dir, "repo")
    local ws_a = assert(workspace.open_default(repo_a, { silent = true }))
    local ws_b = assert(workspace.open_default(repo_b, { silent = true }))
    local origin_a = assert(workspace.origin_of(ws_a))
    local origin_b = assert(workspace.origin_of(ws_b))

    local ca1 = assert(comments.create_comment({
      ws_id = ws_a.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "Comment in A",
    }))
    local cb1 = assert(comments.create_comment({
      ws_id = ws_b.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "Comment in B",
    }))

    assert(workspace.rename(ws_a.id, "Renamed-A"))
    assert_eq(comments.get_by_origin(origin_a, "C-1"), ca1)
    assert_eq(comments.get_by_origin(origin_b, "C-1"), cb1)
  end)
end)

test(
  "rollback_dispatch refuses unopened origin and unverified origin without disk writes",
  function()
    helpers.with_workspace({ prefix = "cm-origin-rollback", open_default = false }, function(ctx)
      local comments = require("pide.comments")
      local workspace = require("pide.workspace")

      local repo_a, repo_b = helpers.make_twin_repos(ctx.run_dir, "repo")
      local ws_a = assert(workspace.open_default(repo_a, { silent = true }))
      local ws_b = assert(workspace.open_default(repo_b, { silent = true }))
      local old_a_id = ws_a.id
      local origin_a = assert(workspace.origin_of(ws_a))
      local origin_b = assert(workspace.origin_of(ws_b))

      assert(comments.create_comment({
        ws_id = ws_a.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "Repo A comment",
      }))
      local cb1 = assert(comments.create_comment({
        ws_id = ws_b.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "Repo B comment",
      }))
      assert(comments.mark_sent(cb1.id, { ws_id = ws_b.id }, ws_b.id))

      ws_a.store:close()
      ws_b.store:close()
      helpers.reset_all_modules()
      pide.setup({ agent = { command = ctx.cmd } })

      local ws_b2 = assert(workspace.open_default(repo_b, { silent = true }))
      assert_eq(ws_b2.id, old_a_id)
      assert(comments.restore_workspace(ws_b2))

      local raw_a_before = helpers.read_file(repo_a .. "/.pide/comments.json")
      local raw_b_before = helpers.read_file(repo_b .. "/.pide/comments.json")

      local r1 = comments.rollback_dispatch({
        id = "C-1",
        ws_id = old_a_id,
        source_origin = origin_a,
        mode = "initial",
        prev_text = "Repo A comment",
      })
      assert_eq(r1, nil)

      local r2 = comments.rollback_dispatch({
        id = "C-1",
        ws_id = ws_b2.id,
        origin_unverified = true,
        mode = "initial",
      })
      assert_eq(r2, nil)
      assert_eq(helpers.read_file(repo_a .. "/.pide/comments.json"), raw_a_before)
      assert_eq(helpers.read_file(repo_b .. "/.pide/comments.json"), raw_b_before)
      assert_eq(comments.get_by_origin(origin_b, "C-1").persisted, "sent")
    end)
  end
)

test(
  "send_comments splits colliding multi-origin C-1 batch and routes replies to each origin",
  function()
    helpers.with_workspace({
      prefix = "cm-multi-origin-send",
      open_default = false,
      reply_rules = {
        rules = {
          {
            contains = "MULTI_ORIGIN_A",
            gate = "multi-origin-a",
            reply = "[C-1] Reply for origin A.",
          },
          { contains = "MULTI_ORIGIN_B", reply = "[C-1] Reply for origin B." },
        },
      },
    }, function(ctx)
      local comments = require("pide.comments")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local repo_a, repo_b = helpers.make_twin_repos(ctx.run_dir, "repo")
      local ws_a = assert(workspace.open_default(repo_a, { silent = true }))
      local ws_b = assert(workspace.open_default(repo_b, { silent = true }))
      local origin_a = assert(workspace.origin_of(ws_a))
      local origin_b = assert(workspace.origin_of(ws_b))

      local ca1 = assert(comments.create_comment({
        ws_id = ws_a.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "MULTI_ORIGIN_A",
      }))
      local cb1 = assert(comments.create_comment({
        ws_id = ws_b.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "MULTI_ORIGIN_B",
      }))

      local ta = assert(thread.create({ ws_id = ws_a.id, title = "MultiOriginThread" }))
      local res = assert(comments.send_comments({
        ws_id = ws_a.id,
        target_thread_id = ta.id,
        comment_ids = {
          { id = "C-1", source_origin = origin_a },
          { id = "C-1", source_origin = origin_b },
        },
        notify = false,
      }))
      assert_eq(#res.batches, 2)

      assert(helpers.release_gate(ta, "multi-origin-a"))
      wait_for(function()
        return #ca1.messages == 2 and #cb1.messages == 2 and ta.status ~= "running"
      end, 8000, "waiting for split multi-origin replies")

      assert_eq(ca1.messages[2].text, "Reply for origin A.")
      assert_eq(cb1.messages[2].text, "Reply for origin B.")
      assert_eq(ca1.confirmation, "pending")
      assert_eq(cb1.confirmation, "pending")
    end)
  end
)

test("reply ingestion refuses write-back for unverified turn comment dispatches", function()
  helpers.with_workspace({
    prefix = "cm-unverified-reply",
    open_default = false,
    reply_rules = {
      rules = {
        { contains = "UNVERIFIED_TURN", reply = "[C-1] Should never write back." },
      },
    },
  }, function(ctx)
    local comments = require("pide.comments")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local repo_a = helpers.make_twin_repos(ctx.run_dir, "repo")
    local ws_a = assert(workspace.open_default(repo_a, { silent = true }))

    local ca1 = assert(comments.create_comment({
      ws_id = ws_a.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "Guarded comment in A",
    }))
    assert(comments.mark_sent(ca1.id, { ws_id = ws_a.id }, ws_a.id))

    comments.enable()
    local ta = assert(thread.create({ ws_id = ws_a.id, title = "UnverifiedTurn" }))
    local raw_a_before = helpers.read_file(repo_a .. "/.pide/comments.json")
    assert(thread.send(ta.id, {
      text = "UNVERIFIED_TURN",
      comment_ids = { "C-1" },
      comment_dispatches = { { id = "C-1", origin_unverified = true } },
    }))
    wait_for(function()
      return ta.status ~= "running" and #ta.messages >= 2
    end, 8000, "waiting for unverified turn completion")

    assert_eq(#ca1.messages, 1)
    assert_eq(helpers.read_file(repo_a .. "/.pide/comments.json"), raw_a_before)
  end)
end)

test("legacy v1 comments.json restores origins without rewriting disk on open or close", function()
  with_workspace("cm-legacy-v1-open", function(ws, repo, ctx)
    local comments = require("pide.comments")
    local workspace = require("pide.workspace")

    assert(ws.store:write_json("comments.json", make_legacy_v1_payload(repo, ctx.run_dir)))
    local raw_v1 = helpers.read_file(repo .. "/.pide/comments.json")

    ctx.restart()
    local ws2 = assert(workspace.open_default(repo, { silent = true }))
    local restored, rerr = comments.restore_workspace(ws2)
    assert_eq(rerr, nil)
    assert_eq(#restored, 2)
    assert_eq(helpers.read_file(repo .. "/.pide/comments.json"), raw_v1)

    local c1 = assert(comments.get("C-1", ws2.id))
    local c2 = assert(comments.get("C-2", ws2.id))
    assert_eq(workspace.same_origin(c1.source_origin, ws2), true)
    assert_eq(workspace.same_origin(c1.target_origin, ws2), true)
    assert_eq(workspace.same_origin(c1.review_closure.execution_origin, ws2), true)
    assert_eq(c2.review_closure.execution_origin, nil)
    assert_eq(c2.review_closure.execution_origin_unverified, true)

    ws2.store:close()
    assert_eq(helpers.read_file(repo .. "/.pide/comments.json"), raw_v1)
  end)
end)

test("mutating restored v1 comments.json writes normalized origins and round-trips", function()
  with_workspace("cm-legacy-v1-mutate", function(ws, repo, ctx)
    local comments = require("pide.comments")
    local workspace = require("pide.workspace")

    assert(ws.store:write_json("comments.json", make_legacy_v1_payload(repo, ctx.run_dir)))
    ctx.restart()
    local ws2 = assert(workspace.open_default(repo, { silent = true }))
    assert(comments.restore_workspace(ws2))
    assert(comments.set_follow_up("C-1", "Follow-up after v1 restore", ws2.id))

    local serialized = assert(vim.json.decode(helpers.read_file(repo .. "/.pide/comments.json")))
    assert_eq(serialized.version, 1)
    assert_eq(workspace.same_origin(serialized.comments[1].source_origin, ws2), true)
    assert_eq(workspace.same_origin(serialized.comments[1].target_origin, ws2), true)
    assert_eq(serialized.comments[2].review_closure.execution_origin_unverified, true)

    ctx.restart()
    local ws3 = assert(workspace.open_default(repo, { silent = true }))
    local roundtrip = assert(comments.restore_workspace(ws3))
    assert_eq(#roundtrip, 2)
    assert_eq(roundtrip[1].draft_follow_up, "Follow-up after v1 restore")
    assert_eq(workspace.same_origin(roundtrip[1].source_origin, ws3), true)
  end)
end)

test(
  "unverified comments stay unverified and non-sendable across unrelated save and restart",
  function()
    with_workspace("cm-unverified-roundtrip", function(ws, repo, ctx)
      local comments = require("pide.comments")
      local workspace = require("pide.workspace")

      assert(ws.store:write_json("comments.json", {
        version = 1,
        next_seq = 2,
        comments = {
          {
            id = "C-1",
            workspace_id = "ws-old-1",
            source_origin = { invalid = true },
            origin_unverified = true,
            file = "app.lua",
            source_type = "file",
            side = "modified",
            range = { start_line = 1, end_line = 1 },
            orig_range = { start_line = 1, end_line = 1 },
            quote = "local a = 1",
            anchor = "anchored",
            persisted = "draft",
            messages = { { role = "user", text = "Unverified draft", ts = 100 } },
            selected = true,
          },
        },
      }))

      ctx.restart()
      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      assert(comments.restore_workspace(ws2))
      local c1 = assert(comments.get("C-1", ws2.id))
      assert_eq(c1.origin_unverified, true)
      assert_eq(c1.source_origin, nil)
      assert_eq(comments.is_sendable(c1), false)

      assert(comments.create_comment({
        ws_id = ws2.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "Valid new comment",
      }))

      ctx.restart()
      local ws3 = assert(workspace.open_default(repo, { silent = true }))
      assert(comments.restore_workspace(ws3))
      local c1_after = assert(comments.get("C-1", ws3.id))
      assert_eq(c1_after.origin_unverified, true)
      assert_eq(c1_after.source_origin, nil)
      assert_eq(comments.is_sendable(c1_after), false)
    end)
  end
)

test(
  "immediate batch sets processing before UI events, skips two tool turns, archives final once",
  function()
    helpers.with_workspace({
      prefix = "cm-imm-two-tools",
      reply_rules = {
        rules = {
          {
            contains = "IMM_TWO_TOOLS",
            turns = {
              {
                tool_call = { name = "read", path = "app.lua", gate = "imm-tool-1" },
                reply = "Checking app.lua",
              },
              {
                tool_call = { name = "edit", path = "app.lua" },
                reply = "Updating app.lua",
              },
              { reply = "[C-1] Final immediate answer for app.lua." },
            },
          },
        },
      },
    }, function(ctx)
      local comments = require("pide.comments")
      local thread = require("pide.thread")
      local ws = ctx.ws

      local th = assert(thread.create({ ws_id = ws.id, title = "ImmTwoTools" }))
      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "IMM_TWO_TOOLS rename b",
      }))

      local sent_saw_processing = false
      local unsub_change = comments.on_change(function(ev)
        if ev.type == "sent" and ev.comment and ev.comment.id == c1.id then
          sent_saw_processing = comments.runtime_status(ws.id, c1.id) == "processing"
        end
      end)
      local tool_turns_seen = 0
      local resolve_blocked_mid_tool = true
      local unsub_turn = thread.on_turn_complete(function(_, info)
        if info.has_tool_calls then
          tool_turns_seen = tool_turns_seen + 1
          if comments.set_resolved(c1.id, ws.id) ~= nil then
            resolve_blocked_mid_tool = false
          end
        end
      end)

      local res = assert(comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c1.id },
        target_thread_id = th.id,
        notify = false,
      }))
      assert_eq(res.queued, false)
      assert_eq(sent_saw_processing, true)
      assert_eq(comments.runtime_status(ws.id, c1.id), "processing")
      assert_eq(comments.set_resolved(c1.id, ws.id), nil)

      assert(helpers.release_gate(th, "imm-tool-1"))
      wait_for(function()
        return c1.confirmation == "pending" and th.status ~= "running"
      end, 8000, "waiting for immediate two-tool-turn batch")
      unsub_change()
      unsub_turn()

      assert_eq(tool_turns_seen, 2)
      assert_eq(resolve_blocked_mid_tool, true)
      assert_eq(#c1.messages, 2)
      assert_eq(c1.messages[2].text, "Final immediate answer for app.lua.")
      assert_eq(comments.runtime_status(ws.id, c1.id), nil)
    end)
  end
)

test(
  "queued batch transitions to processing, skips two tool turns, and interleaves cleanly",
  function()
    helpers.with_workspace({
      prefix = "cm-queued-interleave",
      reply_rules = {
        rules = {
          {
            contains = "BATCH_ONE_PROMPT",
            turns = {
              {
                tool_call = { name = "read", path = "app.lua", gate = "batch-one-tool" },
                reply = "Checking app.lua for batch one",
              },
              {
                tool_call = { name = "edit", path = "app.lua" },
                reply = "Updating app.lua for batch one",
              },
              { reply = "[C-1] Batch one final reply." },
            },
          },
          { contains = "PLAIN_INTERLEAVE", reply = "Plain thread answer without comments." },
          {
            contains = "BATCH_TWO_PROMPT",
            turns = {
              {
                tool_call = { name = "read", path = "helper.lua" },
                reply = "Checking helper.lua for batch two",
              },
              {
                tool_call = { name = "edit", path = "helper.lua" },
                reply = "Updating helper.lua for batch two",
              },
              { reply = "[C-2] Batch two final reply." },
            },
          },
        },
      },
    }, function(ctx)
      local comments = require("pide.comments")
      local thread = require("pide.thread")
      local ws = ctx.ws

      local th = assert(thread.create({ ws_id = ws.id, title = "InterleaveThread" }))
      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "BATCH_ONE_PROMPT first",
      }))
      local c2 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "helper.lua",
        start_line = 2,
        end_line = 2,
        text = "BATCH_TWO_PROMPT second",
      }))

      local res1 = assert(comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c1.id },
        target_thread_id = th.id,
        notify = false,
      }))
      assert_eq(res1.queued, false)
      assert_eq(comments.runtime_status(ws.id, c1.id), "processing")

      assert(thread.send(th.id, "PLAIN_INTERLEAVE"))
      local res2 = assert(comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c2.id },
        target_thread_id = th.id,
        notify = false,
      }))
      assert_eq(res2.queued, true)
      assert_eq(comments.runtime_status(ws.id, c2.id), "queued")

      assert(helpers.release_gate(th, "batch-one-tool"))
      wait_for(function()
        return c1.confirmation == "pending"
          and c2.confirmation == "pending"
          and th.status ~= "running"
      end, 8000, "waiting for interleaved batches")

      assert_eq(c1.messages[2].text, "Batch one final reply.")
      assert_eq(c2.messages[2].text, "Batch two final reply.")
      assert_eq(comments.runtime_status(ws.id, c1.id), nil)
      assert_eq(comments.runtime_status(ws.id, c2.id), nil)
    end)
  end
)

test(
  "partial tagged replies archive only matched items and preserve unverified notice on unmatched",
  function()
    helpers.with_workspace({
      prefix = "cm-partial-reply",
      reply_rules = {
        rules = {
          { contains = "PARTIAL_BATCH", reply = "[C-1] Addressed C-1 only." },
        },
      },
    }, function(ctx)
      local comments = require("pide.comments")
      local thread = require("pide.thread")
      local ws = ctx.ws

      local th = assert(thread.create({ ws_id = ws.id, title = "PartialThread" }))
      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "PARTIAL_BATCH item 1",
      }))
      local c2 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "helper.lua",
        start_line = 2,
        end_line = 2,
        text = "PARTIAL_BATCH item 2",
      }))

      assert(comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c1.id, c2.id },
        target_thread_id = th.id,
        notify = false,
      }))
      wait_for(function()
        return th.status ~= "running" and #c1.messages == 2
      end, 8000, "waiting for partial reply settlement")

      assert_eq(c1.messages[2].text, "Addressed C-1 only.")
      assert_eq(c1.confirmation, "pending")
      assert_eq(c1.reply_notice, nil)
      assert_eq(#c2.messages, 1)
      assert_eq(c2.confirmation, nil)
      assert_eq(c2.reply_notice.reason, "partial_reply")
      assert_eq(comments.runtime_status(ws.id, c2.id), nil)
    end)
  end
)

test("duplicate comment tags refuse write-back and preserve unverified notice", function()
  helpers.with_workspace({
    prefix = "cm-dup-tags",
    reply_rules = {
      rules = {
        {
          contains = "DUP_TAG_BATCH",
          reply = "[C-1] First attempt.\n[C-1] Second conflicting attempt.\n[C-2] Clean fix.",
        },
      },
    },
  }, function(ctx)
    local comments = require("pide.comments")
    local thread = require("pide.thread")
    local ws = ctx.ws

    local th = assert(thread.create({ ws_id = ws.id, title = "DupTagThread" }))
    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "DUP_TAG_BATCH first",
    }))
    local c2 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "helper.lua",
      start_line = 2,
      end_line = 2,
      text = "DUP_TAG_BATCH second",
    }))

    assert(comments.send_comments({
      ws_id = ws.id,
      comment_ids = { c1.id, c2.id },
      target_thread_id = th.id,
      notify = false,
    }))
    wait_for(function()
      return th.status ~= "running" and #c2.messages == 2
    end, 8000, "waiting for duplicate-tag turn")

    assert_eq(#c1.messages, 1)
    assert_eq(c1.confirmation, nil)
    assert_eq(c1.reply_notice.reason, "duplicate_tag")
    assert_eq(c2.messages[2].text, "Clean fix.")
    assert_eq(c2.confirmation, "pending")
    assert_eq(c2.reply_notice, nil)
  end)
end)

test(
  "steer preemption mid-tool-turn keeps unverified notice on preempted batch and routes steer",
  function()
    helpers.with_workspace({
      prefix = "cm-steer-preempt",
      reply_rules = {
        rules = {
          {
            contains = "PREEMPT_TARGET",
            turns = {
              {
                tool_call = { name = "read", path = "app.lua", gate = "preempt-tool" },
                reply = "Checking app.lua before steer",
              },
              { reply = "[C-1] Should never run after steer preemption." },
            },
          },
          { contains = "STEER_BATCH", reply = "[C-2] Handled steer comment cleanly." },
        },
      },
    }, function(ctx)
      local comments = require("pide.comments")
      local thread = require("pide.thread")
      local ws = ctx.ws

      local th = assert(thread.create({ ws_id = ws.id, title = "PreemptThread" }))
      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "PREEMPT_TARGET check app",
      }))
      local c2 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "helper.lua",
        start_line = 2,
        end_line = 2,
        text = "STEER_BATCH urgent fix",
      }))

      assert(comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c1.id },
        target_thread_id = th.id,
        notify = false,
      }))
      local res2 = assert(comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c2.id },
        target_thread_id = th.id,
        steer = true,
        notify = false,
      }))
      assert_eq(res2.queued, true)
      assert_eq(res2.lane, "steering")

      assert(helpers.release_gate(th, "preempt-tool"))
      wait_for(function()
        return th.status ~= "running" and c2.confirmation == "pending"
      end, 8000, "waiting for steer preemption settlement")

      assert_eq(#c1.messages, 1)
      assert_eq(c1.confirmation, nil)
      assert_eq(c1.reply_notice.reason, "preempted")
      assert_eq(comments.runtime_status(ws.id, c1.id), nil)
      assert_eq(c2.messages[2].text, "Handled steer comment cleanly.")
      assert_eq(c2.confirmation, "pending")
    end)
  end
)

test(
  "untagged reply refuses write-back when queue mode all merges multiple deliveries ambiguously",
  function()
    helpers.with_workspace({
      prefix = "cm-ambiguous-all",
      reply_rules = {
        follow_up_mode = "all",
        rules = {
          { contains = "PRELUDE_HOLD", gate = "prelude-hold", reply = "prelude done" },
          { contains = "ALL_BATCH_A", reply = "merged untagged part A" },
          { contains = "ALL_BATCH_B", reply = "merged untagged part B" },
        },
      },
    }, function(ctx)
      local comments = require("pide.comments")
      local thread = require("pide.thread")
      local ws = ctx.ws

      local th = assert(thread.create({ ws_id = ws.id, title = "AmbigAllThread" }))
      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "ALL_BATCH_A first",
      }))
      local c2 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "helper.lua",
        start_line = 2,
        end_line = 2,
        text = "ALL_BATCH_B second",
      }))

      assert(thread.send(th.id, "PRELUDE_HOLD"))
      wait_for(function()
        return th.status == "running"
      end, 3000)

      assert(comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c1.id },
        target_thread_id = th.id,
        notify = false,
      }))
      assert(comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c2.id },
        target_thread_id = th.id,
        notify = false,
      }))
      -- Ensure mock_pi acknowledged both follow_up items before releasing the prelude gate.
      wait_for(function()
        return #th.queue.follow_up == 2
          and th.queue.follow_up[1].accepted == true
          and th.queue.follow_up[2].accepted == true
      end, 3000, "waiting for both follow_up batches to be queued")

      assert(helpers.release_gate(th, "prelude-hold"))
      wait_for(function()
        return th.status ~= "running" and #th.messages >= 5
      end, 8000, "waiting for mode=all merged turn")

      assert_eq(#c1.messages, 1)
      assert_eq(c1.confirmation, nil)
      assert_eq(#c2.messages, 1)
      assert_eq(c2.confirmation, nil)
      assert_eq(c1.reply_notice.reason, "ambiguous")
      assert_eq(c2.reply_notice.reason, "ambiguous")
    end)
  end
)

test(
  "withdrawing a queued sibling batch reverses only that batch and leaves active processing intact",
  function()
    helpers.with_workspace({
      prefix = "cm-withdraw-sibling",
      reply_rules = {
        rules = {
          {
            contains = "KEEP_PROCESSING",
            turns = {
              {
                tool_call = { name = "read", path = "app.lua", gate = "keep-tool" },
                reply = "Checking app.lua",
              },
              { reply = "[C-1] Completed after sibling withdrawal." },
            },
          },
          { contains = "WITHDRAW_ME", reply = "[C-2] Should never arrive." },
        },
      },
    }, function(ctx)
      local comments = require("pide.comments")
      local thread = require("pide.thread")
      local ws = ctx.ws

      local th = assert(thread.create({ ws_id = ws.id, title = "WithdrawSiblingThread" }))
      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "KEEP_PROCESSING first",
      }))
      local c2 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "helper.lua",
        start_line = 2,
        end_line = 2,
        text = "WITHDRAW_ME second",
      }))

      assert(comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c1.id },
        target_thread_id = th.id,
        notify = false,
      }))
      local q_res = assert(comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c2.id },
        target_thread_id = th.id,
        notify = false,
      }))
      assert_eq(q_res.queued, true)

      assert(thread.withdraw_queue_item(th.id, "follow_up", 1))
      assert_eq(c2.persisted, "draft")
      assert_eq(c2.selected, true)
      assert_eq(comments.runtime_status(ws.id, c2.id), nil)
      assert_eq(comments.runtime_status(ws.id, c1.id), "processing")

      assert(helpers.release_gate(th, "keep-tool"))
      wait_for(function()
        return c1.confirmation == "pending" and th.status ~= "running"
      end, 8000, "waiting for c1 to finish after c2 withdrawal")
      assert_eq(c1.messages[2].text, "Completed after sibling withdrawal.")
      assert_eq(c1.reply_notice, nil)
    end)
  end
)

test("aborting mid-tool-turn marks active comment aborted and preserves queued sibling", function()
  helpers.with_workspace({
    prefix = "cm-abort-processing",
    reply_rules = {
      rules = {
        {
          contains = "ABORT_ME",
          turns = {
            {
              tool_call = { name = "read", path = "app.lua", gate = "abort-tool" },
              reply = "Checking app.lua before abort",
            },
            { reply = "[C-1] Should never arrive." },
          },
        },
        { contains = "STAY_QUEUED", reply = "[C-2] Should remain queued." },
      },
    },
  }, function(ctx)
    local comments = require("pide.comments")
    local thread = require("pide.thread")
    local ws = ctx.ws

    local th = assert(thread.create({ ws_id = ws.id, title = "AbortProcessingThread" }))
    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "ABORT_ME first",
    }))
    local c2 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "helper.lua",
      start_line = 2,
      end_line = 2,
      text = "STAY_QUEUED second",
    }))

    assert(comments.send_comments({
      ws_id = ws.id,
      comment_ids = { c1.id },
      target_thread_id = th.id,
      notify = false,
    }))
    assert(comments.send_comments({
      ws_id = ws.id,
      comment_ids = { c2.id },
      target_thread_id = th.id,
      notify = false,
    }))

    assert(thread.abort(th.id))
    assert_eq(comments.runtime_status(ws.id, c1.id), nil)
    assert_eq(#c1.messages, 1)
    assert_eq(c1.confirmation, nil)
    assert_eq(c1.reply_notice.reason, "aborted")
    assert_eq(comments.runtime_status(ws.id, c2.id), "queued")
    assert_eq(c2.reply_notice, nil)
    assert_eq(comments.set_resolved(c2.id, ws.id), nil)
    assert(thread.stop(th.id))
  end)
end)

test("stopping mid-tool-turn drains queued sibling and marks active comment aborted", function()
  helpers.with_workspace({
    prefix = "cm-stop-processing",
    reply_rules = {
      rules = {
        {
          contains = "STOP_ME",
          turns = {
            {
              tool_call = { name = "read", path = "helper.lua", gate = "stop-tool" },
              reply = "Checking helper.lua before stop",
            },
            { reply = "[C-1] Should never arrive." },
          },
        },
        { contains = "DRAIN_ME", reply = "[C-2] Should never arrive." },
      },
    },
  }, function(ctx)
    local comments = require("pide.comments")
    local thread = require("pide.thread")
    local ws = ctx.ws

    local th = assert(thread.create({ ws_id = ws.id, title = "StopProcessingThread" }))
    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "STOP_ME first",
    }))
    local c2 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "helper.lua",
      start_line = 2,
      end_line = 2,
      text = "DRAIN_ME second",
    }))

    assert(comments.send_comments({
      ws_id = ws.id,
      comment_ids = { c1.id },
      target_thread_id = th.id,
      notify = false,
    }))
    assert(comments.send_comments({
      ws_id = ws.id,
      comment_ids = { c2.id },
      target_thread_id = th.id,
      notify = false,
    }))

    assert(thread.stop(th.id))
    assert_eq(comments.runtime_status(ws.id, c1.id), nil)
    assert_eq(#c1.messages, 1)
    assert_eq(c1.confirmation, nil)
    assert_eq(c1.reply_notice.reason, "aborted")
    assert_eq(c2.persisted, "draft")
    assert_eq(comments.runtime_status(ws.id, c2.id), nil)
  end)
end)

test(
  "clean tool-only run settlement marks ambiguous notice and emits unverified instead of aborted",
  function()
    helpers.with_workspace({
      prefix = "cm-tool-only-settle",
      reply_rules = {
        emit_agent_settled = true,
        rules = {
          {
            contains = "TOOL_ONLY_SETTLE",
            turns = {
              {
                tool_call = { name = "read", path = "app.lua" },
                reply = "Read app.lua without final answer",
              },
            },
          },
        },
      },
    }, function(ctx)
      local comments = require("pide.comments")
      local thread = require("pide.thread")
      local ws = ctx.ws

      local th = assert(thread.create({ ws_id = ws.id, title = "ToolOnlySettleThread" }))
      local c1 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "TOOL_ONLY_SETTLE check",
      }))

      local events = {}
      local unsub = comments.on_status_change(function(ev)
        if ev.thread_id == th.id then
          table.insert(events, ev)
        end
      end)

      assert(comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c1.id },
        target_thread_id = th.id,
        notify = false,
      }))
      wait_for(function()
        return th.status ~= "running" and c1.reply_notice ~= nil
      end, 8000, "waiting for tool-only run settlement")
      unsub()

      assert_eq(#c1.messages, 1)
      assert_eq(c1.confirmation, nil)
      assert_eq(comments.runtime_status(ws.id, c1.id), nil)
      assert_eq(c1.reply_notice.reason, "ambiguous")

      local saw_unverified, saw_cleared = false, false
      for _, ev in ipairs(events) do
        if ev.type == "unverified" and ev.reason == "ambiguous" then
          saw_unverified = true
        elseif ev.type == "cleared" then
          saw_cleared = true
        end
      end
      assert_eq(saw_unverified, true)
      assert_eq(saw_cleared, false)
    end)
  end
)

test("auto-retry recovery archives final comment reply cleanly", function()
  helpers.with_workspace({
    prefix = "cm-auto-retry-ok",
    reply_rules = {
      emit_agent_settled = true,
      rules = {
        {
          contains = "RETRY_OK",
          attempts = {
            {
              error = "529 overloaded",
              will_retry = true,
              after_events = {
                {
                  type = "auto_retry_start",
                  attempt = 1,
                  maxAttempts = 2,
                  errorMessage = "529 overloaded",
                },
              },
            },
            {
              reply = "[C-1] Recovered after auto-retry.",
              mid_events = {
                { type = "auto_retry_end", success = true, attempt = 1 },
              },
              will_retry = false,
            },
          },
        },
      },
    },
  }, function(ctx)
    local comments = require("pide.comments")
    local thread = require("pide.thread")
    local ws = ctx.ws

    local th = assert(thread.create({ ws_id = ws.id, title = "AutoRetryOkThread" }))
    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "RETRY_OK check",
    }))

    assert(comments.send_comments({
      ws_id = ws.id,
      comment_ids = { c1.id },
      target_thread_id = th.id,
      notify = false,
    }))
    wait_for(function()
      return th.status ~= "running" and #c1.messages == 2
    end, 8000, "waiting for auto-retry recovery reply")

    assert_eq(#c1.messages, 2)
    assert_eq(c1.messages[2].role, "agent")
    assert_contains(c1.messages[2].text, "Recovered after auto-retry")
    assert_eq(c1.confirmation, "pending")
    assert_eq(c1.reply_notice, nil)
    assert_eq(comments.runtime_status(ws.id, c1.id), nil)
  end)
end)

test("exhausted auto-retry marks comment with error reply notice", function()
  helpers.with_workspace({
    prefix = "cm-auto-retry-fail",
    reply_rules = {
      emit_agent_settled = true,
      rules = {
        {
          contains = "RETRY_FAIL",
          attempts = {
            {
              error = "529 overloaded",
              will_retry = true,
              after_events = {
                {
                  type = "auto_retry_start",
                  attempt = 1,
                  maxAttempts = 1,
                  errorMessage = "529 overloaded",
                },
              },
            },
            {
              error = "still overloaded",
              will_retry = false,
              after_events = {
                {
                  type = "auto_retry_end",
                  success = false,
                  attempt = 1,
                  finalError = "retries exhausted",
                },
              },
            },
          },
        },
      },
    },
  }, function(ctx)
    local comments = require("pide.comments")
    local thread = require("pide.thread")
    local ws = ctx.ws

    local th = assert(thread.create({ ws_id = ws.id, title = "AutoRetryFailThread" }))
    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "helper.lua",
      start_line = 2,
      end_line = 2,
      text = "RETRY_FAIL check",
    }))

    assert(comments.send_comments({
      ws_id = ws.id,
      comment_ids = { c1.id },
      target_thread_id = th.id,
      notify = false,
    }))
    wait_for(function()
      return th.status == "failed" and c1.reply_notice ~= nil
    end, 8000, "waiting for exhausted retry error settlement")

    assert_eq(#c1.messages, 1)
    assert_eq(c1.confirmation, nil)
    assert_eq(comments.runtime_status(ws.id, c1.id), nil)
    assert_eq(c1.reply_notice.reason, "error")
  end)
end)

test("resolve keeps saved follow-up unselected and blocks edits or sends", function()
  with_workspace("cm-resolve-block-fu", function(ws)
    local comments = require("pide.comments")
    local follow_up_text = "Keep this saved follow-up\nwith multiple lines"
    local c = seed_resolved_with_followup(ws, follow_up_text)

    assert_eq(c.confirmation, "resolved")
    assert_eq(c.draft_follow_up, follow_up_text)
    assert_eq(c.selected, false)
    assert_eq(comments.is_sendable(c), false)
    assert_eq(comments.toggle_selected(c.id, ws.id), nil)
    assert_eq(comments.set_follow_up(c.id, "blocked edit", ws.id), nil)
    local blocked_send, blocked_err = comments.send_comments({
      ws_id = ws.id,
      comment_ids = { c.id },
      notify = false,
    })
    assert_eq(blocked_send, nil)
    assert_eq(blocked_err, "no sendable comments")
  end)
end)

test("resolved comment preserves saved follow-up across restart and reopen", function()
  with_workspace("cm-resolve-restart-fu", function(ws1, repo, ctx)
    local comments = require("pide.comments")
    local workspace = require("pide.workspace")

    local follow_up_text = "Keep this saved follow-up\nwith multiple lines"
    local c = seed_resolved_with_followup(ws1, follow_up_text)

    ctx.restart()
    local ws2 = assert(workspace.open_default(repo, { silent = true }))
    assert(comments.restore_workspace(ws2))
    local r_resolved = assert(comments.get(c.id, ws2.id))
    assert_eq(r_resolved.confirmation, "resolved")
    assert_eq(r_resolved.draft_follow_up, follow_up_text)
    assert_eq(comments.is_sendable(r_resolved), false)

    assert(comments.reopen(r_resolved.id, ws2.id))
    ctx.restart()
    local ws3 = assert(workspace.open_default(repo, { silent = true }))
    assert(comments.restore_workspace(ws3))
    local r_reopened = assert(comments.get(c.id, ws3.id))
    assert_eq(r_reopened.confirmation, "pending")
    assert_eq(r_reopened.draft_follow_up, follow_up_text)
    assert_eq(comments.is_sendable(r_reopened), true)
    assert_eq(#r_reopened.messages, 2)
  end)
end)

test("import_pr_review_comment renders remote source in float and dock", function()
  with_workspace("cm-pr-import-ui", function(ws)
    local comments = require("pide.comments")

    local c = assert(comments.import_pr_review_comment(ws.id, {
      host = "github.com",
      repo = "pide-test/demo",
      pr_number = 9,
      pr_url = "https://github.com/pide-test/demo/pull/9",
      thread_id = "PRRT_9",
      thread_resolved = nil,
      comment_id = "PRRC_9",
      author = "reviewer",
      body = "Check boundary condition",
      url = "https://github.com/pide-test/demo/pull/9#discussion_r9",
      path = "app.lua",
      line = 2,
      original_line = 2,
      side = "RIGHT",
    }))

    local dock = assert(comments.open_dock())
    local dock_text = helpers.buf_text(dock.buf)
    assert_contains(dock_text, "PR #9 @reviewer: Check boundary")
    assert_eq(dock_text:find("     User:", 1, true), nil)

    local view = assert(comments.open_view(c.id, { ws_id = ws.id }))
    local view_text = helpers.buf_text(view.buf)
    assert_contains(view_text, "PR Review: pide-test/demo#9")
    assert_contains(view_text, "thread resolution unknown (local-only)")
    assert_contains(view_text, "https://github.com/pide-test/demo/pull/9#discussion_r9")
    assert_contains(view_text, "Check boundary condition")
    comments.close_float({ restore_focus = false })
    comments.close_dock(nil, { restore_focus = false })
  end)
end)

test("import_pr_review_comment rolls back first follow-up dispatch to draft_follow_up", function()
  with_workspace("cm-pr-import-rollback", function(ws)
    local comments = require("pide.comments")

    local c = assert(comments.import_pr_review_comment(ws.id, {
      host = "github.com",
      repo = "pide-test/demo",
      pr_number = 9,
      pr_url = "https://github.com/pide-test/demo/pull/9",
      thread_id = "PRRT_9",
      thread_resolved = nil,
      comment_id = "PRRC_9",
      author = "reviewer",
      body = "Check boundary condition",
      url = "https://github.com/pide-test/demo/pull/9#discussion_r9",
      path = "app.lua",
      line = 2,
      original_line = 2,
      side = "RIGHT",
    }))

    assert(comments.set_follow_up(c.id, "Fix off-by-one", ws.id))
    assert(comments.mark_sent(c.id, { ws_id = ws.id, runtime_status = "queued" }))
    assert_eq(#c.messages, 1)
    assert_eq(c.draft_follow_up, nil)

    local rolled = assert(comments.rollback_dispatch({
      id = c.id,
      ws_id = ws.id,
      source_origin = c.source_origin,
      mode = "follow_up",
      prev_text = "Fix off-by-one",
      prev_persisted = "sent",
      prev_confirmation = "pending",
    }))
    assert_eq(#rolled.messages, 0)
    assert_eq(rolled.draft_follow_up, "Fix off-by-one")
    assert_eq(rolled.selected, true)
    assert_eq(comments.is_sendable(rolled), true)
  end)
end)

suite.run()
