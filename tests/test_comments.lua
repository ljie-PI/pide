local pide = require("pide")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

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

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test(
  "create_comment captures basis, base_ref SHA, snapshot, dirty buffer, and rejects bad base_ref",
  function()
    with_workspace("cm-create", function(ws, repo)
      local comments = require("pide.comments")
      local head_sha = helpers.git(repo, "rev-parse", "HEAD")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local buf = vim.api.nvim_get_current_buf()

      local c1, err1 = comments.create_comment({
        ws_id = ws.id,
        buf = buf,
        start_line = 2,
        end_line = 2,
        text = "Rename b to count",
      })
      assert(c1 ~= nil, tostring(err1))
      assert(c1.id == "C-1" and c1.workspace_id == ws.id and c1.file == "app.lua")
      assert(c1.source_type == "file" and c1.side == "modified" and c1.base_ref == head_sha)
      assert(c1.quote == "local b = 2" and c1.snapshot.quote == c1.quote)
      assert(c1.basis == "local a = 1\nlocal b = 2\nlocal c = 3\nreturn a + b + c\n")
      assert(c1.anchor == "anchored" and c1.persisted == "draft" and c1.confirmation == nil)
      assert(#c1.messages == 1 and c1.messages[1].text == "Rename b to count")
      assert(vim.bo[buf].modified == false)

      local c2 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 4,
        end_line = 2,
        text = "Extract helper function",
      }))
      assert(c2.id == "C-2" and c2.range.start_line == 2 and c2.range.end_line == 4)
      assert(c2.quote == "local b = 2\nlocal c = 3\nreturn a + b + c")

      vim.api.nvim_buf_set_lines(buf, 2, 3, false, { "local c = 999 -- unsaved edit" })
      local c3 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 3,
        end_line = 3,
        text = "Check dirty line",
      }))
      assert(c3.quote == "local c = 999 -- unsaved edit")
      assert(c3.basis:find("local c = 999 -- unsaved edit", 1, true) ~= nil)

      local c4 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        source_type = "diff",
        side = "base",
        base_ref = "HEAD",
        start_line = 3,
        end_line = 3,
        text = "Original line before change",
      }))
      assert(c4.side == "base" and c4.source_type == "diff" and c4.base_ref == head_sha)
      assert(c4.quote == "local c = 3")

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
      assert(bad_base == nil)

      ws.read_only = true
      local ro_c, ro_err = comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "blocked",
      })
      assert(ro_c == nil and ro_err == "read_only" and #comments.list(ws.id) == 4)
      local ed_c, ed_err = comments.edit_draft(c1.id, "blocked")
      assert(ed_c == nil and ed_err == "read_only" and c1.messages[1].text == "Rename b to count")
      ws.read_only = false
    end)
  end
)

test(
  "atomic .pide/comments.json persistence, restore_workspace, and write-failure isolation",
  function()
    with_workspace("cm-persist", function(ws1, repo, ctx)
      local comments = require("pide.comments")
      local workspace = require("pide.workspace")

      local c1 = assert(comments.create_comment({
        ws_id = ws1.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "Draft comment",
      }))
      local c2 = assert(comments.create_comment({
        ws_id = ws1.id,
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
        ws_id = ws1.id,
        file = "app.lua",
        start_line = 4,
        end_line = 4,
        text = "Will be resolved",
      }))
      assert(comments.mark_sent(c3.id))
      assert(comments.set_resolved(c3.id))

      local saved_path = repo .. "/.pide/comments.json"
      assert(vim.fn.filereadable(saved_path) == 1)
      local tmp_matches = vim.fn.glob(repo .. "/.pide/comments.json.tmp*", false, true)
      assert(#tmp_matches == 0, "atomic write must leave no .tmp files behind")

      local expected_basis = c2.basis
      local expected_snap = vim.deepcopy(c2.snapshot)
      local expected_base_ref = c2.base_ref

      -- Simulate fresh Neovim restart.
      ctx.restart()
      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      local restored, rerr = comments.restore_workspace(ws2)
      assert(rerr == nil and #restored == 3)

      local r1 = assert(comments.get(c1.id))
      assert(r1.workspace_id == ws2.id and r1.persisted == "draft")
      assert(r1.messages[1].text == "Draft comment")

      local r2 = assert(comments.get(c2.id))
      assert(r2.workspace_id == ws2.id and r2.persisted == "sent")
      assert(r2.confirmation == "pending" and r2.selected == true)
      assert(r2.target_thread_id == "thread-42" and r2.target_label == "Refactor")
      assert(#r2.messages == 2)
      assert(r2.messages[1].role == "user" and r2.messages[1].text == "Initial question")
      assert(r2.messages[2].role == "agent" and r2.messages[2].text == "Done updating lines 2-3.")
      assert(r2.draft_follow_up == "Also add a unit test")
      assert(r2.basis == expected_basis)
      assert(r2.base_ref == expected_base_ref)
      assert(vim.deep_equal(r2.snapshot, expected_snap))

      local r3 = assert(comments.get(c3.id))
      assert(r3.confirmation == "resolved" and r3.selected == false)

      -- Next created comment must get C-4, never colliding with restored IDs.
      local c4 = assert(comments.create_comment({
        ws_id = ws2.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "After restart",
      }))
      assert(c4.id == "C-4", "expected C-4 after restoring C-1..C-3, got " .. tostring(c4.id))

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local marks = comments.get_anchor_extmarks(vim.api.nvim_get_current_buf())
      assert(#marks == 4, "all 4 non-dismissed comments must render extmark anchors")

      local orig_write = ws2.store.write_json
      ws2.store.write_json = function()
        return false, "simulated disk error"
      end
      local fail_reopen = comments.reopen(r3.id, ws2.id)
      ws2.store.write_json = orig_write
      assert(fail_reopen == nil and r3.confirmation == "resolved")
    end)
  end
)

test("sent immutability, follow-up auto-select, and complete is_sendable state matrix", function()
  with_workspace("cm-immutability", function(ws)
    local comments = require("pide.comments")

    local c = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "First draft",
    }))
    assert(comments.is_sendable(c) == true)

    -- Draft can be edited repeatedly in place.
    assert(comments.edit_draft(c.id, "Refined draft"))
    assert(c.messages[1].text == "Refined draft")
    assert(comments.is_sendable(c) == true)

    -- Cannot set_follow_up on unsent draft.
    local fu_draft, fu_draft_err = comments.set_follow_up(c.id, "too early")
    assert(fu_draft == nil and fu_draft_err ~= nil)

    -- Mark sent: historical messages are now permanently immutable.
    assert(comments.mark_sent(c.id, { target_thread_id = "th-1", turn_ref = "t1" }))
    assert(c.persisted == "sent" and c.confirmation == "pending" and c.selected == false)
    assert(comments.is_sendable(c) == false)

    local tamper, tamper_err = comments.edit_draft(c.id, "mutated history")
    assert(tamper == nil and tamper_err ~= nil)
    assert(c.messages[1].text == "Refined draft")

    -- Append agent reply without touching turn 1.
    assert(comments.append_message(c.id, {
      role = "agent",
      text = "Explained line 2.",
      turn_ref = "t1",
    }))
    assert(#c.messages == 2)
    assert(c.messages[1].text == "Refined draft")
    assert(c.messages[2].role == "agent" and c.messages[2].text == "Explained line 2.")
    assert(comments.is_sendable(c) == false)

    -- Follow-up writes ONLY draft_follow_up and auto-selects; history untouched.
    assert(comments.set_follow_up(c.id, "What about nil input?"))
    assert(c.draft_follow_up == "What about nil input?")
    assert(c.selected == true)
    assert(#c.messages == 2 and c.messages[1].text == "Refined draft")
    assert(comments.is_sendable(c) == true)

    -- Sending the follow-up appends turn 3 and clears draft_follow_up.
    assert(comments.mark_sent(c.id, { turn_ref = "t2" }))
    assert(#c.messages == 3)
    assert(c.messages[3].role == "user" and c.messages[3].text == "What about nil input?")
    assert(c.draft_follow_up == nil and c.selected == false)
    assert(comments.is_sendable(c) == false)

    -- Resolved blocks follow-up and is_sendable is strictly false.
    assert(comments.set_resolved(c.id))
    assert(c.confirmation == "resolved" and c.selected == false)
    assert(comments.is_sendable(c) == false)
    local res_fu, res_err = comments.set_follow_up(c.id, "blocked while resolved")
    assert(res_fu == nil and res_err ~= nil)

    -- Reopen restores pending and permits new follow-up without mutating history.
    assert(comments.reopen(c.id))
    assert(c.confirmation == "pending" and #c.messages == 3)
    assert(comments.set_follow_up(c.id, "Follow-up after reopen"))
    assert(c.selected == true and comments.is_sendable(c) == true)

    -- Dismissed clears selected, blocks follow-up, and is_sendable is strictly false.
    assert(comments.dismiss(c.id))
    assert(c.persisted == "dismissed" and c.selected == false)
    assert(comments.is_sendable(c) == false)
    local dis_fu, dis_err = comments.set_follow_up(c.id, "blocked while dismissed")
    assert(dis_fu == nil and dis_err ~= nil)
    assert(comments.find_at_line(ws.id, "app.lua", 2) == nil)
  end)
end)

test(
  "extmark anchors render sign and highlight with zero virt_lines and clear on dismiss",
  function()
    with_workspace("cm-anchors", function(ws, repo)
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
      assert(#marks == 2)
      assert(vim.bo[buf].modified == false)

      local signs = {}
      for _, m in ipairs(marks) do
        local details = m[4]
        assert(details.virt_lines == nil, "virt_lines is strictly forbidden in code buffers")
        assert(details.virt_lines_above == nil, "virt_lines_above is strictly forbidden")
        assert(details.hl_group ~= nil, "underline highlight must be set")
        signs[m[2] + 1] = vim.trim(details.sign_text or "")
      end
      assert(signs[1] == "●", "anchored comment must show ● sign")
      assert(signs[4] == "!", "outdated comment must show ! sign")

      -- Resolved comment retains a subtle folded anchor.
      assert(comments.mark_sent(c1.id))
      assert(comments.set_resolved(c1.id))
      marks = comments.get_anchor_extmarks(buf)
      assert(#marks == 2, "resolved comment must keep its folded anchor")
      assert(vim.trim(marks[1][4].sign_text or "") == "✓")
      assert(marks[1][4].virt_lines == nil)

      -- Dismissed comment removes its extmark immediately.
      assert(comments.dismiss(c1.id))
      marks = comments.get_anchor_extmarks(buf)
      assert(#marks == 1 and marks[1][2] + 1 == 4, "dismissed extmark must clear immediately")
      assert(comments.dismiss(c2.id))
      assert(#comments.get_anchor_extmarks(buf) == 0)
      assert(vim.bo[buf].modified == false)
    end)
  end
)

test(
  "<leader>ac floats: insert newline, edit draft, follow-up, resolved guard, and tab close",
  function()
    with_workspace("cm-floats", function(ws, repo)
      local comments = require("pide.comments")
      local keys = require("pide.keys")
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local code_win = vim.api.nvim_get_current_win()
      local code_buf = vim.api.nvim_get_current_buf()
      local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
      local save_key = vim.api.nvim_replace_termcodes("<C-x><CR>", true, false, true)
      local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
      local function open_comment_at(line)
        keys.arm_leader_seq({ start_line = line, end_line = line })
        keys.dispatch_key("c")
        return comments.current_float()
      end

      keys.arm_leader_seq({ start_line = 2, end_line = 2 })
      vim.api.nvim_feedkeys("cLine one" .. cr .. "Line two" .. save_key, "tx", false)

      local c1 = assert(comments.find_at_line(ws.id, "app.lua", 2))
      assert(c1.messages[1].text == "Line one\nLine two")
      assert(vim.bo[code_buf].modified == false)

      local view = assert(comments.current_float())
      assert(view.mode == "view" and view.comment_id == c1.id and vim.fn.mode() == "n")
      vim.api.nvim_feedkeys(esc, "tx", false)
      assert(comments.current_float() == nil and vim.api.nvim_get_current_win() == code_win)

      keys.arm_leader_seq({ start_line = 3, end_line = 4, visual = true })
      vim.api.nvim_feedkeys("cunsaved note" .. esc, "tx", false)
      assert(comments.current_float() == nil and comments.find_at_line(ws.id, "app.lua", 3) == nil)

      keys.arm_leader_seq({ start_line = 3, end_line = 4, visual = true })
      vim.api.nvim_feedkeys("cCheck sum logic" .. save_key, "tx", false)
      local c2 = assert(comments.find_at_line(ws.id, "app.lua", 3))
      assert(c2.range.start_line == 3 and c2.range.end_line == 4)
      vim.api.nvim_feedkeys("q", "tx", false)

      vim.api.nvim_win_set_cursor(code_win, { 2, 0 })
      local draft_ed = assert(open_comment_at(2))
      assert(draft_ed.mode == "edit_draft" and draft_ed.comment_id == c1.id)
      vim.api.nvim_buf_set_lines(draft_ed.buf, 0, -1, false, { "Edited draft prompt" })
      vim.cmd("PideSend")
      assert(c1.messages[1].text == "Edited draft prompt")
      assert(comments.current_float().mode == "view")
      vim.api.nvim_feedkeys(esc, "tx", false)

      assert(comments.mark_sent(c1.id, { turn_ref = "turn-1" }))
      assert(comments.append_message(c1.id, {
        role = "agent",
        text = "Renamed variable cleanly.",
        turn_ref = "turn-1",
      }))
      assert(open_comment_at(2).mode == "view")

      vim.api.nvim_feedkeys("e", "tx", false)
      local fu_ed = assert(comments.current_float())
      assert(fu_ed.mode == "follow_up" and vim.bo[fu_ed.history_buf].modifiable == false)
      local hist_win = fu_ed.history_win
      fu_ed.cancel()
      assert(not vim.api.nvim_win_is_valid(hist_win))

      open_comment_at(2)
      vim.api.nvim_feedkeys("ePlease verify edge case" .. cr .. "with nil" .. save_key, "tx", false)
      assert(c1.draft_follow_up == "Please verify edge case\nwith nil" and c1.selected == true)
      vim.api.nvim_feedkeys(esc, "tx", false)

      assert(open_comment_at(2).mode == "follow_up")
      assert(ui.activate_tab(1))
      assert(comments.current_float() == nil and #ui.floats.active_floats() == 0)
      assert(vim.fn.mode() == "n")

      assert(comments.set_follow_up(c1.id, nil))
      open_comment_at(2)
      vim.api.nvim_feedkeys("r", "tx", false)
      assert(c1.confirmation == "resolved" and c1.selected == false)
      vim.api.nvim_feedkeys("e", "tx", false)
      assert(comments.current_float() and comments.current_float().mode == "view")

      vim.api.nvim_feedkeys("R", "tx", false)
      assert(c1.confirmation == "pending")
      vim.api.nvim_feedkeys("e", "tx", false)
      assert(comments.current_float() and comments.current_float().mode == "follow_up")
      vim.api.nvim_feedkeys(esc, "tx", false)
      assert(vim.api.nvim_get_current_win() == code_win)
    end)
  end
)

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
    assert(ca1.id == "C-1")

    local ws_b = assert(workspace.open_default(repo_b, { silent = true }))
    local cb1 = assert(comments.create_comment({
      ws_id = ws_b.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Workspace B comment",
    }))
    assert(cb1.id == "C-1", "each workspace must maintain independent C-1..N sequence")

    -- Simulate restart and restore both workspaces; neither C-1 ID may be rewritten.
    ctx.restart()
    local ws_a2 = assert(workspace.open_default(repo_a, { silent = true }))
    local ws_b2 = assert(workspace.open_default(repo_b, { silent = true }))

    local ra, rerr_a = comments.restore_workspace(ws_a2)
    local rb, rerr_b = comments.restore_workspace(ws_b2)
    assert(rerr_a == nil and #ra == 1 and ra[1].id == "C-1")
    assert(rerr_b == nil and #rb == 1 and rb[1].id == "C-1")

    local got_a = assert(comments.get("C-1", ws_a2.id))
    local got_b = assert(comments.get("C-1", ws_b2.id))
    assert(got_a.workspace_id == ws_a2.id and got_a.messages[1].text == "Workspace A comment")
    assert(got_b.workspace_id == ws_b2.id and got_b.messages[1].text == "Workspace B comment")

    -- Omitting ws_id checks active workspace first.
    assert(workspace.switch(ws_a2.id))
    assert(comments.get("C-1").workspace_id == ws_a2.id)
    assert(workspace.switch(ws_b2.id))
    assert(comments.get("C-1").workspace_id == ws_b2.id)

    -- New comment in ws_a2 gets C-2 without affecting ws_b2's persisted comments.json.
    local ca2 = assert(comments.create_comment({
      ws_id = ws_a2.id,
      file = "app.lua",
      start_line = 3,
      end_line = 3,
      text = "Second in A",
    }))
    assert(ca2.id == "C-2")
    local saved_b = assert(ws_b2.store:read_json("comments.json", {}))
    assert(#saved_b.comments == 1 and saved_b.comments[1].id == "C-1" and saved_b.next_seq == 2)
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
      assert(c == nil and type(err) == "string" and err:find("not found", 1, true))
      assert(#comments.list(ws.id) == 0)

      local sent, send_err = comments.send_comments({ ws_id = "ws-nonexistent", notify = false })
      assert(sent == nil and type(send_err) == "string" and send_err:find("not found", 1, true))

      local sub, sub_err = comments.dispatch_subagent("ws-nonexistent", nil, { notify = false })
      assert(sub == nil and type(sub_err) == "string" and sub_err:find("not found", 1, true))
    end)
  end
)

test("reset_all preserves persisted comments.json", function()
  with_workspace("cm-reset-preserve", function(ws, repo)
    local comments = require("pide.comments")
    assert(comments.index_state(ws.id) == "empty")
    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "Keep me",
    }))
    assert(c1.id == "C-1" and comments.index_state(ws.id) == "loaded")
    local saved_raw = helpers.read_file(repo .. "/.pide/comments.json")

    pide.reset_all()
    pide.reset_all()
    assert(helpers.read_file(repo .. "/.pide/comments.json") == saved_raw)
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
    assert(comments.index_state(ws2.id) == "unloaded")
    local blocked, block_err = comments.create_comment({
      ws_id = ws2.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Clobber C-1",
    })
    assert(blocked == nil and type(block_err) == "string" and block_err:find("unloaded", 1, true))
    assert(#comments.list(ws2.id) == 0)
    assert(helpers.read_file(repo .. "/.pide/comments.json") == saved_raw)

    local restored, rerr = comments.restore_workspace(ws2)
    assert(rerr == nil and #restored == 1 and comments.index_state(ws2.id) == "loaded")
    local c2 = assert(comments.create_comment({
      ws_id = ws2.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Second comment",
    }))
    assert(c2.id == "C-2")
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
      assert(#bad_res == 0 and type(bad_err) == "string")
      assert(comments.index_state(ws_bad.id) == "corrupt")

      local bad_c, bad_c_err = comments.create_comment({
        ws_id = ws_bad.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "Blocked",
      })
      assert(bad_c == nil and type(bad_c_err) == "string")
      assert(helpers.read_file(repo .. "/.pide/comments.json") == corrupt_raw)
    end
  end)
end)

test(
  "twin repos reopened in reverse order isolate live withdraws and refuse stale withdraw",
  function()
    helpers.with_workspace({
      prefix = "cm-twin-reverse",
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
      assert(ca1.id == "C-1" and cb1.id == "C-1")

      local tb = assert(thread.create({ ws_id = ws_b.id, title = "ThreadB" }))
      assert(comments.send_comments({
        ws_id = ws_b.id,
        comment_ids = { cb1.id },
        target_thread_id = tb.id,
        notify = false,
      }))
      helpers.wait_for(function()
        return cb1.persisted == "sent" and cb1.confirmation == "pending" and #cb1.messages == 2
      end, 8000, "waiting for repo B reply")

      local ta = assert(thread.create({ ws_id = ws_a.id, title = "ThreadA" }))
      assert(thread.send(ta.id, "HOLD:twin-a"))
      local send_a = assert(comments.send_comments({
        ws_id = ws_a.id,
        comment_ids = { ca1.id },
        target_thread_id = ta.id,
        notify = false,
      }))
      assert(send_a.queued == true and #ta.queue.follow_up == 1)
      local stale_qid = ta.queue.follow_up[1].id

      ws_a.store:close()
      ws_b.store:close()
      helpers.reset_all_modules()
      pide.setup({ agent = { command = ctx.cmd } })

      -- Reopen in reverse order so repo B reuses repo A's previous ws.id.
      local ws_b2 = assert(workspace.open_default(repo_b, { silent = true }))
      local ws_a2 = assert(workspace.open_default(repo_a, { silent = true }))
      assert(ws_b2.id == old_a_id, "repo B must reuse repo A's old ws.id")

      assert(comments.restore_workspace(ws_b2))
      assert(comments.restore_workspace(ws_a2))
      local tb2_list = assert(thread.restore_workspace(ws_b2))
      local ta2_list = assert(thread.restore_workspace(ws_a2))
      local tb2 = assert(tb2_list[1])
      local ta2 = assert(ta2_list[1])

      local raw_a_comments = helpers.read_file(repo_a .. "/.pide/comments.json")
      local raw_b_comments = helpers.read_file(repo_b .. "/.pide/comments.json")
      local raw_a_threads = helpers.read_file(repo_a .. "/.pide/threads.json")
      local raw_b_threads = helpers.read_file(repo_b .. "/.pide/threads.json")

      -- Post-restart withdraw of old queued ID refuses with zero disk writes to either repo.
      local stale_w, stale_err = thread.withdraw_queue_item(ta2.id, "follow_up", stale_qid)
      assert(stale_w == nil and type(stale_err) == "string")
      assert(helpers.read_file(repo_a .. "/.pide/comments.json") == raw_a_comments)
      assert(helpers.read_file(repo_b .. "/.pide/comments.json") == raw_b_comments)
      assert(helpers.read_file(repo_a .. "/.pide/threads.json") == raw_a_threads)
      assert(helpers.read_file(repo_b .. "/.pide/threads.json") == raw_b_threads)

      local cb1_r = assert(comments.get_by_origin(origin_b, "C-1"))
      local ca1_r = assert(comments.get_by_origin(origin_a, "C-1"))
      assert(cb1_r.persisted == "sent" and cb1_r.confirmation == "pending" and #cb1_r.messages == 2)
      assert(ca1_r.persisted == "sent")

      -- Live initial withdraw in repo A after reverse reopen touches only repo A.
      local ca2 = assert(comments.create_comment({
        ws_id = ws_a2.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "A_LIVE_INITIAL",
      }))
      assert(thread.send(ta2.id, "HOLD:live-a"))
      local send_a2 = assert(comments.send_comments({
        ws_id = ws_a2.id,
        comment_ids = { ca2.id },
        target_thread_id = ta2.id,
        notify = false,
      }))
      assert(send_a2.queued == true)
      local live_a_qid = ta2.queue.follow_up[#ta2.queue.follow_up].id
      assert(live_a_qid ~= stale_qid)
      assert(thread.withdraw_queue_item(ta2.id, "follow_up", live_a_qid))
      assert(ca2.persisted == "draft" and ca2.selected == true)
      assert(ca2.messages[1].text == "A_LIVE_INITIAL")
      assert(ca2.target_thread_id == nil and ca2.target_origin == nil and ca2.review_closure == nil)
      assert(helpers.read_file(repo_b .. "/.pide/comments.json") == raw_b_comments)
      assert(thread.stop(ta2.id))

      -- Live follow-up withdraw in repo B restores prior fields and leaves repo A untouched.
      local raw_a_comments_before_b = helpers.read_file(repo_a .. "/.pide/comments.json")
      local prev_b_target = cb1_r.target_thread_id
      local prev_b_label = cb1_r.target_label
      local prev_b_origin = vim.deepcopy(cb1_r.target_origin)
      assert(comments.set_follow_up(cb1_r.id, "B_LIVE_FOLLOWUP", ws_b2.id))
      assert(thread.send(tb2.id, "HOLD:live-b"))
      local send_b_fu = assert(comments.send_comments({
        ws_id = ws_b2.id,
        comment_ids = { cb1_r.id },
        target_thread_id = tb2.id,
        notify = false,
      }))
      assert(send_b_fu.queued == true)
      local live_b_qid = tb2.queue.follow_up[#tb2.queue.follow_up].id
      assert(thread.withdraw_queue_item(tb2.id, "follow_up", live_b_qid))
      assert(cb1_r.persisted == "sent" and cb1_r.confirmation == "pending")
      assert(cb1_r.draft_follow_up == "B_LIVE_FOLLOWUP" and cb1_r.selected == true)
      assert(#cb1_r.messages == 2)
      assert(cb1_r.target_thread_id == prev_b_target and cb1_r.target_label == prev_b_label)
      assert(workspace.same_origin(cb1_r.target_origin, prev_b_origin))
      assert(helpers.read_file(repo_a .. "/.pide/comments.json") == raw_a_comments_before_b)
      assert(thread.stop(tb2.id))
    end)
  end
)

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
    assert(comments.get_by_origin(origin_a, "C-1") == ca1)
    assert(comments.get_by_origin(origin_b, "C-1") == cb1)
  end)
end)

test("dedupe keys and split_batches_by_origin distinguish colliding IDs across origins", function()
  helpers.with_workspace({ prefix = "cm-origin-split", open_default = false }, function(ctx)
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
      text = "Same text in both repos",
    }))
    local cb1 = assert(comments.create_comment({
      ws_id = ws_b.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "Same text in both repos",
    }))
    local ca2 = assert(comments.create_comment({
      ws_id = ws_a.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Second in A",
    }))

    local dk_a = comments.protocol.build_dedupe_key("t-shared", { ca1 })
    local dk_b = comments.protocol.build_dedupe_key("t-shared", { cb1 })
    assert(dk_a ~= dk_b, "dedupe keys must include source_origin")

    local split = comments.protocol.split_batches_by_origin({ ca1, cb1 })
    assert(#split == 2 and #split[1] == 1 and #split[2] == 1)
    assert(workspace.same_origin(split[1][1].source_origin, origin_a))
    assert(workspace.same_origin(split[2][1].source_origin, origin_b))

    local unsplit = comments.protocol.split_batches_by_origin({ ca1, ca2 })
    assert(#unsplit == 1 and #unsplit[1] == 2)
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

      -- Reopen ONLY repo B (reusing A's old ws.id); repo A remains unopened.
      local ws_b2 = assert(workspace.open_default(repo_b, { silent = true }))
      assert(ws_b2.id == old_a_id)
      assert(comments.restore_workspace(ws_b2))

      local raw_a_before = helpers.read_file(repo_a .. "/.pide/comments.json")
      local raw_b_before = helpers.read_file(repo_b .. "/.pide/comments.json")

      local r1, e1 = comments.rollback_dispatch({
        id = "C-1",
        ws_id = old_a_id,
        source_origin = origin_a,
        mode = "initial",
        prev_text = "Repo A comment",
      })
      assert(r1 == nil and type(e1) == "string")

      local r2, e2 = comments.rollback_dispatch({
        id = "C-1",
        ws_id = ws_b2.id,
        origin_unverified = true,
        mode = "initial",
      })
      assert(r2 == nil and type(e2) == "string")

      assert(helpers.read_file(repo_a .. "/.pide/comments.json") == raw_a_before)
      assert(helpers.read_file(repo_b .. "/.pide/comments.json") == raw_b_before)
      assert(comments.get_by_origin(origin_b, "C-1").persisted == "sent")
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
          { contains = "MULTI_ORIGIN_A", delay_ms = 200, reply = "[C-1] Reply for origin A." },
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
      assert(ca1.id == "C-1" and cb1.id == "C-1")

      local ta = assert(thread.create({ ws_id = ws_a.id, title = "MultiOriginThread" }))
      local res, send_err = comments.send_comments({
        ws_id = ws_a.id,
        target_thread_id = ta.id,
        comment_ids = {
          { id = "C-1", source_origin = origin_a },
          { id = "C-1", source_origin = origin_b },
        },
        notify = false,
      })
      assert(res ~= nil, tostring(send_err))
      assert(type(res.batches) == "table" and #res.batches == 2)

      helpers.wait_for(function()
        return #ca1.messages == 2 and #cb1.messages == 2 and ta.status ~= "running"
      end, 8000, "waiting for split multi-origin replies")

      assert(#ca1.messages == 2 and ca1.messages[2].text == "Reply for origin A.")
      assert(#cb1.messages == 2 and cb1.messages[2].text == "Reply for origin B.")
      assert(ca1.confirmation == "pending" and cb1.confirmation == "pending")
    end)
  end
)

test(
  "parse_turn_comment_refs and reply ingestion refuse unverified and cross-origin phantom refs",
  function()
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

      local repo_a, repo_b = helpers.make_twin_repos(ctx.run_dir, "repo")
      local ws_a = assert(workspace.open_default(repo_a, { silent = true }))
      local ws_b = assert(workspace.open_default(repo_b, { silent = true }))
      local origin_b = assert(workspace.origin_of(ws_b))

      local ca1 = assert(comments.create_comment({
        ws_id = ws_a.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "Guarded comment in A",
      }))
      assert(comments.mark_sent(ca1.id, { ws_id = ws_a.id }, ws_a.id))

      -- Cross-origin dispatch with bare comment_ids must not synthesize a phantom fallback ref.
      local cross_refs = comments.protocol.parse_turn_comment_refs({
        comment_ids = { "C-1" },
        comment_dispatches = { { id = "C-1", source_origin = origin_b } },
      }, ws_a.id)
      assert(#cross_refs == 1 and workspace.same_origin(cross_refs[1].source_origin, origin_b))

      -- Unverified dispatch with bare comment_ids must not synthesize a verified fallback ref.
      local unverified_refs = comments.protocol.parse_turn_comment_refs({
        comment_ids = { "C-1" },
        comment_dispatches = { { id = "C-1", origin_unverified = true } },
      }, ws_a.id)
      assert(
        #unverified_refs == 1
          and unverified_refs[1].source_origin == nil
          and unverified_refs[1].origin_unverified == true
      )

      -- End-to-end turn completion with an unverified dispatch refuses write-back to repo A.
      comments.enable()
      local ta = assert(thread.create({ ws_id = ws_a.id, title = "UnverifiedTurn" }))
      local raw_a_before = helpers.read_file(repo_a .. "/.pide/comments.json")
      assert(thread.send(ta.id, {
        text = "UNVERIFIED_TURN",
        comment_ids = { "C-1" },
        comment_dispatches = { { id = "C-1", origin_unverified = true } },
      }))
      helpers.wait_for(function()
        return ta.status ~= "running" and #ta.messages >= 2
      end, 8000, "waiting for unverified turn completion")

      assert(#ca1.messages == 1)
      assert(helpers.read_file(repo_a .. "/.pide/comments.json") == raw_a_before)
    end)
  end
)

test(
  "legacy v1 comments.json restores without rewriting on open and round-trips cleanly",
  function()
    with_workspace("cm-legacy-v1", function(ws, repo, ctx)
      local comments = require("pide.comments")
      local util = require("pide.util")
      local workspace = require("pide.workspace")

      local norm_repo = util.normalize_path(repo)
      local legacy_payload = {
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
              execution_workspace_root = norm_repo,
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
              execution_workspace_root = util.normalize_path(ctx.run_dir .. "/other-worktree"),
              execution_workspace_name = "Old Display Name",
              execution_file = "helper.lua",
              execution_range = { start_line = 2, end_line = 2 },
              cross_workspace = true,
            },
          },
        },
      }
      assert(ws.store:write_json("comments.json", legacy_payload))
      local raw_v1 = helpers.read_file(repo .. "/.pide/comments.json")

      ctx.restart()
      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      local restored, rerr = comments.restore_workspace(ws2)
      assert(rerr == nil and #restored == 2)
      assert(
        helpers.read_file(repo .. "/.pide/comments.json") == raw_v1,
        "opening v1 comments.json must not rewrite disk file"
      )

      local c1 = assert(comments.get("C-1", ws2.id))
      local c2 = assert(comments.get("C-2", ws2.id))
      assert(workspace.same_origin(c1.source_origin, ws2))
      assert(workspace.same_origin(c1.target_origin, ws2))
      assert(workspace.same_origin(c1.review_closure.execution_origin, ws2))
      assert(c2.review_closure.execution_origin == nil)
      assert(c2.review_closure.execution_origin_unverified == true)

      -- Closing without mutation still must not rewrite v1 file.
      ws2.store:close()
      assert(helpers.read_file(repo .. "/.pide/comments.json") == raw_v1)

      -- Explicit mutation writes normalized origin fields and round-trips cleanly.
      ctx.restart()
      local ws3 = assert(workspace.open_default(repo, { silent = true }))
      assert(comments.restore_workspace(ws3))
      assert(comments.set_follow_up("C-1", "Follow-up after v1 restore", ws3.id))
      local serialized = assert(vim.json.decode(helpers.read_file(repo .. "/.pide/comments.json")))
      assert(serialized.version == 1 and #serialized.comments == 2)
      assert(workspace.same_origin(serialized.comments[1].source_origin, ws3))
      assert(workspace.same_origin(serialized.comments[1].target_origin, ws3))
      assert(serialized.comments[2].review_closure.execution_origin_unverified == true)

      ctx.restart()
      local ws4 = assert(workspace.open_default(repo, { silent = true }))
      local roundtrip = assert(comments.restore_workspace(ws4))
      assert(#roundtrip == 2 and roundtrip[1].draft_follow_up == "Follow-up after v1 restore")
      assert(workspace.same_origin(roundtrip[1].source_origin, ws4))
    end)
  end
)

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
      assert(c1.origin_unverified == true and c1.source_origin == nil)
      assert(comments.is_sendable(c1) == false)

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
      assert(c1_after.origin_unverified == true and c1_after.source_origin == nil)
      assert(comments.is_sendable(c1_after) == false)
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
                delay_ms = 120,
                tool_call = { name = "read", path = "app.lua", delay_ms = 80 },
                reply = "Checking app.lua",
              },
              {
                delay_ms = 80,
                tool_call = { name = "edit", path = "app.lua", delay_ms = 80 },
                reply = "Updating app.lua",
              },
              {
                reply = "[C-1] Final immediate answer for app.lua.",
              },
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
      local resolve_blocked_in_sent = false
      local unsub_change = comments.on_change(function(ev)
        if ev.type == "sent" and ev.comment and ev.comment.id == c1.id then
          sent_saw_processing = comments.runtime_status(ws.id, c1.id) == "processing"
          local r = comments.set_resolved(c1.id, ws.id)
          resolve_blocked_in_sent = r == nil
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

      local res, send_err = comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c1.id },
        target_thread_id = th.id,
        notify = false,
      })
      assert(res ~= nil and send_err == nil, tostring(send_err))
      assert(res.queued == false and type(res.delivery_id) == "string")
      assert(sent_saw_processing == true, "processing flag must be set before sent UI event")
      assert(resolve_blocked_in_sent == true, "immediate send must block resolve before reply")
      assert(comments.runtime_status(ws.id, c1.id) == "processing")
      assert(comments.set_resolved(c1.id, ws.id) == nil)

      helpers.wait_for(function()
        return c1.confirmation == "pending" and th.status ~= "running"
      end, 10000, "waiting for immediate two-tool-turn batch")

      unsub_change()
      unsub_turn()

      assert(tool_turns_seen == 2, "expected 2 intermediate tool turns, got " .. tool_turns_seen)
      assert(resolve_blocked_mid_tool == true, "resolve must remain blocked during tool turns")
      assert(#c1.messages == 2, "only final reply may be archived once, got " .. #c1.messages)
      assert(c1.messages[2].text == "Final immediate answer for app.lua.")
      assert(c1.confirmation == "pending" and c1.reply_notice == nil)
      assert(comments.runtime_status(ws.id, c1.id) == nil)

      -- Tool progress stays in the Thread transcript.
      local transcript_texts = {}
      for _, msg in ipairs(th.messages) do
        if msg.role == "assistant" then
          table.insert(transcript_texts, msg.text)
        end
      end
      local joined = table.concat(transcript_texts, "\n")
      assert(joined:find("Checking app.lua", 1, true) ~= nil)
      assert(joined:find("Updating app.lua", 1, true) ~= nil)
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
                delay_ms = 120,
                tool_call = { name = "read", path = "app.lua", delay_ms = 80 },
                reply = "Checking app.lua for batch one",
              },
              {
                tool_call = { name = "edit", path = "app.lua", delay_ms = 60 },
                reply = "Updating app.lua for batch one",
              },
              {
                reply = "[C-1] Batch one final reply.",
              },
            },
          },
          {
            contains = "PLAIN_INTERLEAVE",
            reply = "Plain thread answer without comments.",
          },
          {
            contains = "BATCH_TWO_PROMPT",
            turns = {
              {
                tool_call = { name = "read", path = "helper.lua", delay_ms = 60 },
                reply = "Checking helper.lua for batch two",
              },
              {
                tool_call = { name = "edit", path = "helper.lua", delay_ms = 60 },
                reply = "Updating helper.lua for batch two",
              },
              {
                reply = "[C-2] Batch two final reply.",
              },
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
      assert(res1.queued == false and comments.runtime_status(ws.id, c1.id) == "processing")

      assert(thread.send(th.id, "PLAIN_INTERLEAVE"))

      local res2 = assert(comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c2.id },
        target_thread_id = th.id,
        notify = false,
      }))
      assert(res2.queued == true and comments.runtime_status(ws.id, c2.id) == "queued")
      assert(comments.set_resolved(c1.id, ws.id) == nil)
      assert(comments.set_resolved(c2.id, ws.id) == nil)

      helpers.wait_for(function()
        return c1.confirmation == "pending"
          and c2.confirmation == "pending"
          and th.status ~= "running"
      end, 12000, "waiting for interleaved batches")

      assert(#c1.messages == 2 and c1.messages[2].text == "Batch one final reply.")
      assert(#c2.messages == 2 and c2.messages[2].text == "Batch two final reply.")
      assert(c1.confirmation == "pending" and c1.reply_notice == nil)
      assert(c2.confirmation == "pending" and c2.reply_notice == nil)
      assert(comments.runtime_status(ws.id, c1.id) == nil)
      assert(comments.runtime_status(ws.id, c2.id) == nil)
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
          {
            contains = "PARTIAL_BATCH",
            reply = "[C-1] Addressed C-1 only.",
          },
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

      helpers.wait_for(function()
        return th.status ~= "running" and #c1.messages == 2
      end, 8000, "waiting for partial reply settlement")

      assert(#c1.messages == 2 and c1.messages[2].text == "Addressed C-1 only.")
      assert(c1.confirmation == "pending" and c1.reply_notice == nil)
      assert(#c2.messages == 1, "unmatched comment must not receive fabricated reply")
      assert(c2.confirmation == nil, "unmatched comment must not be marked pending or resolved")
      assert(type(c2.reply_notice) == "table" and c2.reply_notice.reason == "partial_reply")
      assert(comments.runtime_status(ws.id, c2.id) == nil)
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

    helpers.wait_for(function()
      return th.status ~= "running" and #c2.messages == 2
    end, 8000, "waiting for duplicate-tag turn")

    assert(#c1.messages == 1 and c1.confirmation == nil)
    assert(type(c1.reply_notice) == "table" and c1.reply_notice.reason == "duplicate_tag")
    assert(#c2.messages == 2 and c2.messages[2].text == "Clean fix.")
    assert(c2.confirmation == "pending" and c2.reply_notice == nil)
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
                delay_ms = 220,
                tool_call = { name = "read", path = "app.lua", delay_ms = 120 },
                reply = "Checking app.lua before steer",
              },
              {
                reply = "[C-1] Should never run after steer preemption.",
              },
            },
          },
          {
            contains = "STEER_BATCH",
            reply = "[C-2] Handled steer comment cleanly.",
          },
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
      assert(res2.queued == true and res2.lane == "steering")

      helpers.wait_for(function()
        return th.status ~= "running" and c2.confirmation == "pending"
      end, 10000, "waiting for steer preemption settlement")

      assert(#c1.messages == 1, "preempted batch must not archive tool progress or steer reply")
      assert(c1.confirmation == nil, "preempted batch must never auto-resolve")
      assert(type(c1.reply_notice) == "table" and c1.reply_notice.reason == "preempted")
      assert(comments.runtime_status(ws.id, c1.id) == nil)

      assert(#c2.messages == 2 and c2.messages[2].text == "Handled steer comment cleanly.")
      assert(c2.confirmation == "pending" and c2.reply_notice == nil)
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
          { contains = "PRELUDE_HOLD", delay_ms = 260, reply = "prelude done" },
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

      helpers.wait_for(function()
        return th.status ~= "running" and #th.messages >= 5
      end, 8000, "waiting for mode=all merged turn")

      assert(#c1.messages == 1 and c1.confirmation == nil)
      assert(#c2.messages == 1 and c2.confirmation == nil)
      assert(type(c1.reply_notice) == "table" and c1.reply_notice.reason == "ambiguous")
      assert(type(c2.reply_notice) == "table" and c2.reply_notice.reason == "ambiguous")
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
                delay_ms = 240,
                tool_call = { name = "read", path = "app.lua", delay_ms = 120 },
                reply = "Checking app.lua",
              },
              {
                reply = "[C-1] Completed after sibling withdrawal.",
              },
            },
          },
          {
            contains = "WITHDRAW_ME",
            reply = "[C-2] Should never arrive.",
          },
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
      assert(q_res.queued == true)

      -- Withdraw only queued c2 while c1 continues processing through its tool turn.
      assert(thread.withdraw_queue_item(th.id, "follow_up", 1))
      assert(c2.persisted == "draft" and c2.selected == true)
      assert(comments.runtime_status(ws.id, c2.id) == nil)
      assert(comments.runtime_status(ws.id, c1.id) == "processing")

      helpers.wait_for(function()
        return c1.confirmation == "pending" and th.status ~= "running"
      end, 10000, "waiting for c1 to finish after c2 withdrawal")
      assert(#c1.messages == 2 and c1.messages[2].text == "Completed after sibling withdrawal.")
      assert(c1.confirmation == "pending" and c1.reply_notice == nil)
    end)
  end
)

test(
  "aborting or stopping mid-tool-turn sets aborted notice and abort preserves queued comments",
  function()
    helpers.with_workspace({
      prefix = "cm-abort-processing",
      reply_rules = {
        rules = {
          {
            contains = "ABORT_ME",
            turns = {
              {
                delay_ms = 500,
                tool_call = { name = "read", path = "app.lua", delay_ms = 400 },
                reply = "Checking app.lua before abort",
              },
              {
                reply = "[C-1] Should never arrive.",
              },
            },
          },
          {
            contains = "STAY_QUEUED",
            turns = {
              {
                delay_ms = 500,
                tool_call = { name = "read", path = "helper.lua", delay_ms = 400 },
                reply = "Checking helper.lua before stop",
              },
              {
                reply = "[C-2] Should never arrive.",
              },
            },
          },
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
      local q_res = assert(comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c2.id },
        target_thread_id = th.id,
        notify = false,
      }))
      assert(comments.runtime_status(ws.id, c1.id) == "processing")
      assert(q_res.queued == true and comments.runtime_status(ws.id, c2.id) == "queued")

      -- Aborting the active turn must clear only processing c1 and preserve unconsumed queued c2.
      assert(thread.abort(th.id))
      assert(comments.runtime_status(ws.id, c1.id) == nil)
      assert(#c1.messages == 1, "aborted run must not archive tool progress")
      assert(c1.confirmation == nil, "aborted run must never auto-resolve")
      assert(type(c1.reply_notice) == "table" and c1.reply_notice.reason == "aborted")
      assert(c2.queued == true and comments.runtime_status(ws.id, c2.id) == "queued")
      assert(c2.reply_notice == nil)
      assert(comments.set_resolved(c2.id, ws.id) == nil)

      -- Stopping drains queued c2 back to draft; re-send and stop mid-tool-turn to verify aborted.
      assert(thread.stop(th.id))
      assert(c2.persisted == "draft" and c2.queued == false)
      assert(comments.runtime_status(ws.id, c2.id) == nil)

      assert(comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c2.id },
        target_thread_id = th.id,
        notify = false,
      }))
      assert(comments.runtime_status(ws.id, c2.id) == "processing")
      assert(thread.stop(th.id))

      assert(comments.runtime_status(ws.id, c2.id) == nil)
      assert(#c2.messages == 1, "stopped run must not archive tool progress")
      assert(c2.confirmation == nil, "stopped run must never auto-resolve")
      assert(type(c2.reply_notice) == "table" and c2.reply_notice.reason == "aborted")
    end)
  end
)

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
                tool_call = { name = "read", path = "app.lua", delay_ms = 50 },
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

      helpers.wait_for(function()
        return th.status ~= "running" and c1.reply_notice ~= nil
      end, 8000, "waiting for tool-only run settlement")
      unsub()

      assert(#c1.messages == 1, "tool progress must not be archived as final reply")
      assert(c1.confirmation == nil)
      assert(comments.runtime_status(ws.id, c1.id) == nil)
      assert(type(c1.reply_notice) == "table" and c1.reply_notice.reason == "ambiguous")

      local saw_unverified = false
      local saw_cleared = false
      for _, ev in ipairs(events) do
        if ev.type == "unverified" and ev.reason == "ambiguous" then
          saw_unverified = true
        elseif ev.type == "cleared" then
          saw_cleared = true
        end
      end
      assert(saw_unverified == true, "expected unverified event with ambiguous reason")
      assert(saw_cleared == false, "status_changed must not emit cleared after agent_settled")
    end)
  end
)

test("auto-retry archives recovered reply and marks exhausted retries with error notice", function()
  helpers.with_workspace({
    prefix = "cm-auto-retry",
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

    local th = assert(thread.create({ ws_id = ws.id, title = "AutoRetryThread" }))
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

    helpers.wait_for(function()
      return th.status ~= "running" and #c1.messages == 2
    end, 8000, "waiting for auto-retry recovery reply")

    assert(#c1.messages == 2)
    assert(c1.messages[2].role == "agent")
    assert(c1.messages[2].text:find("Recovered after auto-retry", 1, true) ~= nil)
    assert(c1.confirmation == "pending")
    assert(c1.reply_notice == nil)
    assert(comments.runtime_status(ws.id, c1.id) == nil)

    local c2 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "helper.lua",
      start_line = 2,
      end_line = 2,
      text = "RETRY_FAIL check",
    }))

    assert(comments.send_comments({
      ws_id = ws.id,
      comment_ids = { c2.id },
      target_thread_id = th.id,
      notify = false,
    }))

    helpers.wait_for(function()
      return th.status == "failed" and c2.reply_notice ~= nil
    end, 8000, "waiting for exhausted retry error settlement")

    assert(#c2.messages == 1, "exhausted retry must not archive an agent reply")
    assert(c2.confirmation == nil)
    assert(comments.runtime_status(ws.id, c2.id) == nil)
    assert(type(c2.reply_notice) == "table" and c2.reply_notice.reason == "error")
  end)
end)

test(
  "resolve keeps saved follow-up unselected and unsendable across reopen and restart round-trip",
  function()
    with_workspace("cm-resolve-keep-followup", function(ws1, repo, ctx)
      local comments = require("pide.comments")
      local workspace = require("pide.workspace")

      local c = assert(comments.create_comment({
        ws_id = ws1.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "Initial review question",
      }))
      assert(comments.mark_sent(c.id, { target_thread_id = "th-1", target_label = "T1" }))
      assert(
        comments.record_agent_reply(c.id, { text = "Initial agent reply", turn_ref = "th-1:e2" })
      )

      local follow_up_text = "Keep this saved follow-up\nwith multiple lines"
      assert(comments.set_follow_up(c.id, follow_up_text))
      assert(c.draft_follow_up == follow_up_text and c.selected == true)
      assert(comments.is_sendable(c) == true)

      -- Resolve keeps draft_follow_up intact, clears selected, and blocks edits/sends.
      assert(comments.set_resolved(c.id, ws1.id))
      assert(c.confirmation == "resolved")
      assert(c.draft_follow_up == follow_up_text, "resolve must preserve draft_follow_up")
      assert(c.selected == false, "resolve must unselect comment")
      assert(comments.is_sendable(c) == false, "resolved comment must not be sendable")
      assert(comments.toggle_selected(c.id, ws1.id) == nil)
      assert(comments.set_follow_up(c.id, "blocked edit", ws1.id) == nil)
      assert(c.draft_follow_up == follow_up_text)
      local blocked_send, blocked_err = comments.send_comments({
        ws_id = ws1.id,
        comment_ids = { c.id },
        notify = false,
      })
      assert(blocked_send == nil and blocked_err == "no sendable comments")

      -- Restart while resolved: preserved follow-up survives disk round-trip and stays blocked.
      ctx.restart()
      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      assert(comments.restore_workspace(ws2))
      local r_resolved = assert(comments.get(c.id, ws2.id))
      assert(r_resolved.confirmation == "resolved")
      assert(r_resolved.draft_follow_up == follow_up_text)
      assert(r_resolved.selected == false)
      assert(comments.is_sendable(r_resolved) == false)
      assert(#r_resolved.messages == 2 and r_resolved.messages[1].text == "Initial review question")

      -- Reopen restores pending, editability, and sendability of the preserved follow-up.
      assert(comments.reopen(r_resolved.id, ws2.id))
      assert(r_resolved.confirmation == "pending")
      assert(r_resolved.draft_follow_up == follow_up_text)
      assert(comments.is_sendable(r_resolved) == true)

      -- Restart after reopen: original follow-up remains intact and sendable.
      ctx.restart()
      local ws3 = assert(workspace.open_default(repo, { silent = true }))
      assert(comments.restore_workspace(ws3))
      local r_reopened = assert(comments.get(c.id, ws3.id))
      assert(r_reopened.confirmation == "pending")
      assert(r_reopened.draft_follow_up == follow_up_text)
      assert(comments.is_sendable(r_reopened) == true)
      assert(#r_reopened.messages == 2 and r_reopened.messages[2].text == "Initial agent reply")
    end)
  end
)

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
    local dock_text = table.concat(vim.api.nvim_buf_get_lines(dock.buf, 0, -1, false), "\n")
    assert(dock_text:find("PR #9 @reviewer: Check boundary", 1, true), dock_text)
    assert(not dock_text:find("     User:", 1, true), "must not render empty User line")

    local view = assert(comments.open_view(c.id, { ws_id = ws.id }))
    local view_text = table.concat(vim.api.nvim_buf_get_lines(view.buf, 0, -1, false), "\n")
    assert(view_text:find("PR Review: pide-test/demo#9", 1, true), view_text)
    assert(view_text:find("thread resolution unknown (local-only)", 1, true), view_text)
    assert(view_text:find("https://github.com/pide-test/demo/pull/9#discussion_r9", 1, true))
    assert(view_text:find("Check boundary condition", 1, true), view_text)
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
    assert(#c.messages == 1 and c.draft_follow_up == nil)

    local rolled = assert(comments.rollback_dispatch({
      id = c.id,
      ws_id = ws.id,
      source_origin = c.source_origin,
      mode = "follow_up",
      prev_text = "Fix off-by-one",
      prev_persisted = "sent",
      prev_confirmation = "pending",
    }))
    assert(#rolled.messages == 0 and rolled.draft_follow_up == "Fix off-by-one")
    assert(rolled.selected == true and comments.is_sendable(rolled) == true)
  end)
end)

for _, t in ipairs(tests) do
  local ok, err = pcall(t.fn)
  if not ok then
    io.stderr:write(string.format("FAIL: %s\n%s\n", t.name, tostring(err)))
    vim.cmd("cquit 1")
  end
  print("PASS: " .. t.name)
end

print(string.format("comments tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
