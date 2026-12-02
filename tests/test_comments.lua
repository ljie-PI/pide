local pide = require("pide")
local util = require("pide.util")

local uv = vim.uv
local TEST_REPO_ROOT = vim.fn.getcwd()
local MOCK_PI = TEST_REPO_ROOT .. "/tests/mock_pi.py"

local function make_temp_dir(prefix)
  local dir = string.format("%s-%s", vim.fn.tempname(), prefix or "comments")
  vim.fn.mkdir(dir, "p")
  return uv.fs_realpath(dir) or dir
end

local function git(cwd, ...)
  local out, err = util.run_git(cwd, { ... })
  assert(out ~= nil, "git failed: " .. tostring(err))
  return vim.trim(out)
end

local function make_git_repo(prefix)
  local dir = make_temp_dir(prefix)
  git(dir, "init", "-b", "main")
  git(dir, "config", "user.email", "test@pide.local")
  git(dir, "config", "user.name", "Pide Test")
  vim.fn.writefile(
    { "local a = 1", "local b = 2", "local c = 3", "return a + b + c" },
    dir .. "/app.lua"
  )
  git(dir, "add", "app.lua")
  git(dir, "commit", "-m", "init")
  return dir
end

local function reset_all_modules()
  require("pide.comment_float").reset()
  require("pide.comment_anchors").reset()
  require("pide.comments").reset()
  require("pide.keys").reset()
  require("pide.menus").reset()
  require("pide.nav").reset()
  require("pide.floats").reset()
  require("pide.views").reset()
  require("pide.tabline").reset()
  require("pide.thread_actions").reset()
  require("pide.buffers").reset()
  require("pide.thread").reset()
  require("pide.agent").stop_all({ grace_ms = 50, term_ms = 100 })
  require("pide.workspace").reset()
  require("pide.storage").close_all()
  require("pide.buffer_guard").reset()
  vim.cmd("silent! tabonly!")
  vim.cmd("silent! only!")
  vim.cmd("silent! enew!")
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b) ~= "" then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
end

local function with_workspace(prefix, fn)
  local workspace = require("pide.workspace")
  local orig_cwd = vim.fn.getcwd()
  local repo = make_git_repo(prefix)

  vim.g.mapleader = " "
  pide.setup({
    agent = { command = { "python3", "-u", MOCK_PI } },
  })
  local ok, err = pcall(function()
    local ws = assert(workspace.open_default(repo, { silent = true }))
    fn(ws, repo)
  end)

  reset_all_modules()
  vim.cmd("silent! cd " .. vim.fn.fnameescape(orig_cwd))
  vim.fn.delete(repo, "rf")
  if not ok then
    error(err)
  end
end

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test(
  "create_comment captures ADR-0003 basis, SHA base_ref, snapshot, and dirty buffer over disk",
  function()
    with_workspace("cm-create", function(ws, repo)
      local comments = require("pide.comments")
      local head_sha = git(repo, "rev-parse", "HEAD")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local buf = vim.api.nvim_get_current_buf()
      assert(vim.bo[buf].modified == false)

      local c1, err1 = comments.create_comment({
        ws_id = ws.id,
        buf = buf,
        start_line = 2,
        end_line = 2,
        text = "Rename b to count",
      })
      assert(c1 ~= nil, tostring(err1))
      assert(c1.id == "C-1")
      assert(c1.workspace_id == ws.id)
      assert(c1.file == "app.lua")
      assert(c1.source_type == "file" and c1.side == "modified")
      assert(c1.base_ref == head_sha and c1.base_ref ~= "HEAD")
      assert(c1.quote == "local b = 2")
      assert(c1.hash == vim.fn.sha256("local b = 2"))
      assert(c1.snapshot.quote == c1.quote and c1.snapshot.hash == c1.hash)
      assert(c1.snapshot.range.start_line == 2 and c1.snapshot.range.end_line == 2)
      assert(c1.basis == "local a = 1\nlocal b = 2\nlocal c = 3\nreturn a + b + c\n")
      assert(c1.anchor == "anchored" and c1.persisted == "draft" and c1.confirmation == nil)
      assert(#c1.messages == 1 and c1.messages[1].role == "user")
      assert(c1.messages[1].text == "Rename b to count")
      assert(vim.bo[buf].modified == false, "creating a comment must never modify source buffer")

      -- Mutating range must not leak into immutable snapshot.range or orig_range.
      c1.range.start_line = 99
      assert(c1.snapshot.range.start_line == 2 and c1.orig_range.start_line == 2)
      c1.range.start_line = 2

      -- Multi-line comment.
      local c2 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 4,
        end_line = 2,
        text = "Extract helper function",
      }))
      assert(c2.id == "C-2")
      assert(c2.range.start_line == 2 and c2.range.end_line == 4)
      assert(c2.quote == "local b = 2\nlocal c = 3\nreturn a + b + c")
      assert(c2.hash == vim.fn.sha256(c2.quote))

      -- Dirty buffer lines beat disk content (ADR-0003), even when called with `file` only.
      vim.api.nvim_buf_set_lines(buf, 2, 3, false, { "local c = 999 -- unsaved edit" })
      assert(vim.bo[buf].modified == true)
      local c3 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 3,
        end_line = 3,
        text = "Check dirty line",
      }))
      assert(c3.quote == "local c = 999 -- unsaved edit")
      assert(c3.hash == vim.fn.sha256("local c = 999 -- unsaved edit"))
      assert(c3.snapshot.quote == "local c = 999 -- unsaved edit")
      assert(c3.basis:find("local c = 999 -- unsaved edit", 1, true) ~= nil)

      -- Base side resolves literal "HEAD" to commit SHA and reads git object at base_ref.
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
      assert(c4.side == "base" and c4.source_type == "diff")
      assert(c4.base_ref == head_sha and c4.base_ref ~= "HEAD")
      assert(c4.quote == "local c = 3")

      -- Read-only workspace rejects mutations before touching in-memory state.
      ws.read_only = true
      local ro_c, ro_err = comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "blocked",
      })
      assert(ro_c == nil and ro_err == "read_only")
      assert(#comments.list(ws.id) == 4)
      local ed_c, ed_err = comments.edit_draft(c1.id, "blocked")
      assert(ed_c == nil and ed_err == "read_only")
      assert(c1.messages[1].text == "Rename b to count")
      ws.read_only = false
    end)
  end
)

test(
  "atomic .pide/comments.json persistence and restore_workspace preserve full state and IDs",
  function()
    local comments = require("pide.comments")
    local comment_anchors = require("pide.comment_anchors")
    local workspace = require("pide.workspace")
    local orig_cwd = vim.fn.getcwd()
    local repo = make_git_repo("cm-persist")

    local ok, err = pcall(function()
      vim.g.mapleader = " "
      pide.setup({ agent = { command = { "python3", "-u", MOCK_PI } } })
      local ws1 = assert(workspace.open_default(repo, { silent = true }))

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
      reset_all_modules()
      pide.setup({ agent = { command = { "python3", "-u", MOCK_PI } } })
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

      -- Opening file automatically renders restored extmark anchors.
      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local marks = comment_anchors.get_extmarks(vim.api.nvim_get_current_buf())
      assert(#marks == 4, "all 4 non-dismissed comments must render extmark anchors")
    end)

    reset_all_modules()
    vim.cmd("silent! cd " .. vim.fn.fnameescape(orig_cwd))
    vim.fn.delete(repo, "rf")
    if not ok then
      error(err)
    end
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
      local anchors = require("pide.comment_anchors")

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
      anchors.refresh_buffer(buf)

      local marks = anchors.get_extmarks(buf)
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
      marks = anchors.get_extmarks(buf)
      assert(#marks == 2, "resolved comment must keep its folded anchor")
      assert(vim.trim(marks[1][4].sign_text or "") == "✓")
      assert(marks[1][4].virt_lines == nil)

      -- Dismissed comment removes its extmark immediately.
      assert(comments.dismiss(c1.id))
      marks = anchors.get_extmarks(buf)
      assert(#marks == 1 and marks[1][2] + 1 == 4, "dismissed extmark must clear immediately")
      assert(comments.dismiss(c2.id))
      assert(#anchors.get_extmarks(buf) == 0)
      assert(vim.bo[buf].modified == false)
    end)
  end
)

test(
  "<leader>ac floats: insert newline, edit draft, follow-up, resolved guard, and tab close",
  function()
    with_workspace("cm-floats", function(ws, repo)
      local comments = require("pide.comments")
      local comment_float = require("pide.comment_float")
      local floats = require("pide.floats")
      local keys = require("pide.keys")
      local tabline = require("pide.tabline")
      local views = require("pide.views")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local code_win = vim.api.nvim_get_current_win()
      local code_buf = vim.api.nvim_get_current_buf()
      local code_width = vim.api.nvim_win_get_width(code_win)
      vim.api.nvim_win_set_cursor(code_win, { 2, 0 })

      local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
      local save_key = vim.api.nvim_replace_termcodes("<C-x><CR>", true, false, true)
      local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)

      -- 1. Empty line -> <leader>ac opens unified scratch editor; verify float properties first.
      keys.arm_leader_seq({ start_line = 2, end_line = 2 })
      keys.dispatch_key("c")
      local editor = assert(comment_float.current())
      assert(editor.mode == "new")
      assert(vim.w[editor.win].pide_overlay == true)
      assert(vim.wo[editor.win].wrap == true)
      assert(vim.api.nvim_win_get_width(editor.win) <= math.max(20, math.floor(code_width * 0.7)))
      local ed_cfg = vim.api.nvim_win_get_config(editor.win)
      assert(ed_cfg.relative == "win" and ed_cfg.border ~= nil)
      -- Verify ADR-0004 bindings: <C-CR> + <C-x><CR> bound, insert <CR> remains native newline.
      assert(next(vim.fn.maparg("<C-CR>", "i", false, true)) ~= nil)
      assert(next(vim.fn.maparg("<C-x><CR>", "i", false, true)) ~= nil)
      assert(next(vim.fn.maparg("<CR>", "i", false, true)) == nil)
      editor.cancel()
      assert(comment_float.current() == nil and vim.api.nvim_get_current_win() == code_win)

      -- Real <leader>ac keystroke flow: Insert <CR> stays native newline, <C-x><CR> saves.
      keys.arm_leader_seq({ start_line = 2, end_line = 2 })
      vim.api.nvim_feedkeys("cLine one" .. cr .. "Line two" .. save_key, "tx", false)

      local c1 = assert(comments.find_at_line(ws.id, "app.lua", 2))
      assert(c1.messages[1].text == "Line one\nLine two", "insert <CR> must insert native newline")
      assert(vim.bo[code_buf].modified == false)

      -- Saving switches cleanly into comment_view in Normal mode.
      local view = assert(comment_float.current())
      assert(view.mode == "view" and view.comment_id == c1.id and vim.fn.mode() == "n")
      assert(vim.wo[view.win].wrap == true and vim.w[view.win].pide_overlay == true)
      local view_text = table.concat(vim.api.nvim_buf_get_lines(view.buf, 0, -1, false), "\n")
      assert(view_text:find("[C-1]", 1, true) and view_text:find("Line one", 1, true))
      assert(view_text:find("Line two", 1, true) and view_text:find("local b = 2", 1, true))

      -- Esc closes view and restores exact focus to code_win.
      vim.api.nvim_feedkeys(esc, "tx", false)
      assert(comment_float.current() == nil and #floats.active_floats() == 0)
      assert(vim.api.nvim_get_current_win() == code_win)

      -- 2. Visual multi-line selection cancel (<Esc>) creates nothing and restores focus.
      keys.arm_leader_seq({ start_line = 3, end_line = 4, visual = true })
      vim.api.nvim_feedkeys("cunsaved note" .. esc, "tx", false)
      assert(comment_float.current() == nil and vim.api.nvim_get_current_win() == code_win)
      assert(comments.find_at_line(ws.id, "app.lua", 3) == nil)

      -- 3. Visual multi-line selection save creates a range comment (3..4).
      keys.arm_leader_seq({ start_line = 3, end_line = 4, visual = true })
      vim.api.nvim_feedkeys("cCheck sum logic" .. save_key, "tx", false)
      local c2 = assert(comments.find_at_line(ws.id, "app.lua", 3))
      assert(c2.range.start_line == 3 and c2.range.end_line == 4)
      vim.api.nvim_feedkeys("q", "tx", false)
      assert(vim.api.nvim_get_current_win() == code_win)

      -- 4. Existing draft -> <leader>ac opens edit_draft pre-filled and updates in place.
      vim.api.nvim_win_set_cursor(code_win, { 2, 0 })
      keys.arm_leader_seq({ start_line = 2, end_line = 2 })
      keys.dispatch_key("c")
      local draft_ed = assert(comment_float.current())
      assert(draft_ed.mode == "edit_draft" and draft_ed.comment_id == c1.id)
      local prefilled = table.concat(vim.api.nvim_buf_get_lines(draft_ed.buf, 0, -1, false), "\n")
      assert(prefilled == "Line one\nLine two")
      vim.api.nvim_buf_set_lines(draft_ed.buf, 0, -1, false, { "Edited draft prompt" })
      draft_ed.save()
      assert(c1.messages[1].text == "Edited draft prompt")
      assert(comment_float.current().mode == "view")
      vim.api.nvim_feedkeys(esc, "tx", false)

      -- 5. Sent multi-turn comment without follow-up opens view, then `e` opens stacked editor.
      assert(comments.mark_sent(c1.id, { turn_ref = "turn-1" }))
      assert(comments.append_message(c1.id, {
        role = "agent",
        text = "Renamed variable cleanly.",
        turn_ref = "turn-1",
      }))
      keys.arm_leader_seq({ start_line = 2, end_line = 2 })
      keys.dispatch_key("c")
      local sent_view = assert(comment_float.current())
      assert(sent_view.mode == "view")
      local sent_txt = table.concat(vim.api.nvim_buf_get_lines(sent_view.buf, 0, -1, false), "\n")
      assert(
        sent_txt:find("Edited draft prompt", 1, true)
          and sent_txt:find("Renamed variable cleanly.", 1, true)
      )

      -- Inspect stacked read-only history pane + editable scratch on `e`.
      vim.api.nvim_feedkeys("e", "tx", false)
      local fu_ed = assert(comment_float.current())
      assert(fu_ed.mode == "follow_up")
      assert(fu_ed.history_win ~= nil and vim.api.nvim_win_is_valid(fu_ed.history_win))
      assert(vim.bo[fu_ed.history_buf].modifiable == false, "history pane must stay read-only")
      assert(vim.w[fu_ed.history_win].pide_overlay == true and vim.wo[fu_ed.history_win].wrap)
      local hist_txt =
        table.concat(vim.api.nvim_buf_get_lines(fu_ed.history_buf, 0, -1, false), "\n")
      assert(hist_txt:find("Renamed variable cleanly.", 1, true))
      local hist_win = fu_ed.history_win
      fu_ed.cancel()
      assert(not vim.api.nvim_win_is_valid(hist_win), "history float must close on cancel")
      assert(vim.api.nvim_get_current_win() == code_win)

      -- Reopen view and press `e` + multi-line follow-up + save via <C-x><CR>.
      keys.arm_leader_seq({ start_line = 2, end_line = 2 })
      keys.dispatch_key("c")
      vim.api.nvim_feedkeys("ePlease verify edge case" .. cr .. "with nil" .. save_key, "tx", false)
      assert(c1.draft_follow_up == "Please verify edge case\nwith nil")
      assert(c1.selected == true, "saving follow-up must auto-select comment")
      assert(#c1.messages == 2 and c1.messages[1].text == "Edited draft prompt")

      -- View now previews draft_follow_up.
      local after_fu_view = assert(comment_float.current())
      assert(after_fu_view.mode == "view")
      local preview_txt =
        table.concat(vim.api.nvim_buf_get_lines(after_fu_view.buf, 0, -1, false), "\n")
      assert(preview_txt:find("Please verify edge case", 1, true))
      vim.api.nvim_feedkeys(esc, "tx", false)

      -- 6. Sent comment WITH draft_follow_up -> <leader>ac goes straight to follow-up editor.
      keys.arm_leader_seq({ start_line = 2, end_line = 2 })
      keys.dispatch_key("c")
      local reopen_fu = assert(comment_float.current())
      assert(reopen_fu.mode == "follow_up")
      local fu_prefill = table.concat(vim.api.nvim_buf_get_lines(reopen_fu.buf, 0, -1, false), "\n")
      assert(fu_prefill == "Please verify edge case\nwith nil")

      -- Switching tab auto-closes BOTH stacked floats and cleanly exits Insert mode.
      assert(tabline.activate_tab(1))
      assert(comment_float.current() == nil and #floats.active_floats() == 0)
      assert(vim.fn.mode() == "n")

      -- 7. Pressing `r` resolves comment and blocks `e` until `R` Reopen.
      assert(comments.set_follow_up(c1.id, nil))
      keys.arm_leader_seq({ start_line = 2, end_line = 2 })
      keys.dispatch_key("c")
      assert(comment_float.current().mode == "view")
      vim.api.nvim_feedkeys("r", "tx", false)
      assert(c1.confirmation == "resolved" and c1.selected == false)
      local res_view = assert(comment_float.current())
      assert(res_view.mode == "view")
      local res_txt = table.concat(vim.api.nvim_buf_get_lines(res_view.buf, 0, -1, false), "\n")
      assert(res_txt:find("Resolved", 1, true) and res_txt:find("Reopen", 1, true))
      vim.api.nvim_feedkeys(esc, "tx", false)

      -- Re-entering via <leader>ac on resolved comment stays in read-only view and blocks `e`.
      keys.arm_leader_seq({ start_line = 2, end_line = 2 })
      keys.dispatch_key("c")
      assert(comment_float.current().mode == "view")

      vim.api.nvim_feedkeys("e", "tx", false)
      assert(
        comment_float.current() and comment_float.current().mode == "view",
        "pressing e on resolved comment must NOT enter editor"
      )

      vim.api.nvim_feedkeys("R", "tx", false)
      assert(c1.confirmation == "pending")
      assert(comment_float.current() and comment_float.current().mode == "view")
      vim.api.nvim_feedkeys("e", "tx", false)
      assert(
        comment_float.current() and comment_float.current().mode == "follow_up",
        "pressing e after R Reopen must enter follow-up editor"
      )
      vim.api.nvim_feedkeys(esc, "tx", false)
      assert(vim.api.nvim_get_current_win() == code_win)

      -- 8. `t` opens thread and winbar provider renders Comments(N) dynamically.
      keys.arm_leader_seq({ start_line = 2, end_line = 2 })
      keys.dispatch_key("c")
      assert(comment_float.current().mode == "view")
      vim.api.nvim_feedkeys("t", "tx", false)
      assert(comment_float.current() == nil)
      local tw = assert(views.current_thread_windows())
      assert(
        vim.wo[tw.twin].winbar:find("Comments(2)", 1, true) ~= nil,
        "thread winbar must display Comments(2)"
      )
      assert(comments.dismiss(c2.id))
      assert(vim.wo[tw.twin].winbar:find("Comments(1)", 1, true) ~= nil)
      assert(comments.dismiss(c1.id))
      assert(vim.wo[tw.twin].winbar:find("Comments(", 1, true) == nil)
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

print(string.format("comments tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
