local pide = require("pide")
local util = require("pide.util")

local uv = vim.uv
local TEST_REPO_ROOT = uv.fs_realpath(vim.fn.getcwd()) or vim.fn.getcwd()
local MOCK_PI = TEST_REPO_ROOT .. "/tests/mock_pi.py"
local SCRATCH_BASE = TEST_REPO_ROOT .. "/.pide-test-scratch-e2e"
local tmp_seq = 0

local function make_run_dir(prefix)
  tmp_seq = tmp_seq + 1
  local dir = string.format("%s/%s-%d-%d", SCRATCH_BASE, prefix or "e2e", vim.fn.getpid(), tmp_seq)
  vim.fn.mkdir(dir, "p")
  return uv.fs_realpath(dir) or dir
end

local function git(cwd, ...)
  local out, err = util.run_git(cwd, { ... })
  assert(out ~= nil, "git failed: " .. tostring(err))
  return vim.trim(out)
end

local function make_git_repo(parent_dir, name)
  local dir = parent_dir .. "/" .. (name or "repo")
  vim.fn.mkdir(dir, "p")
  git(dir, "init", "-b", "main")
  git(dir, "config", "user.email", "test@pide.local")
  git(dir, "config", "user.name", "Pide Test")
  vim.fn.writefile(
    { "local a = 1", "local b = 2", "local c = 3", "return a + b + c" },
    dir .. "/app.lua"
  )
  vim.fn.writefile(
    { "local M = {}", "function M.double(x)", "  return x * 2", "end", "return M" },
    dir .. "/helper.lua"
  )
  git(dir, "add", "app.lua", "helper.lua")
  git(dir, "commit", "-m", "init")
  return uv.fs_realpath(dir) or dir
end

local function read_file(path)
  local f = assert(io.open(path, "rb"))
  local data = f:read("*a")
  f:close()
  return data
end

local function write_reply_rules(dir, rules_table)
  local path = dir .. "/.mock-reply-rules.json"
  vim.fn.writefile({ vim.json.encode(rules_table) }, path)
  return path
end

local function reset_all_modules()
  require("pide.review").reset()
  require("pide.merge_wizard").reset()
  require("pide.thread_tree").reset()
  require("pide.comment_relocate").reset()
  require("pide.comment_dock").reset()
  require("pide.comment_dispatch").reset()
  require("pide.comment_float").reset()
  require("pide.comment_anchors").reset()
  require("pide.comments").reset()
  require("pide.view_stack").reset()
  require("pide.keys").reset()
  require("pide.menus").reset()
  require("pide.nav").reset()
  require("pide.floats").reset()
  require("pide.views").reset()
  require("pide.tabline").reset()
  require("pide.thread_actions").reset()
  require("pide.buffers").reset()
  require("pide.agent").stop_all({ grace_ms = 50, term_ms = 100 })
  require("pide.workspace").reset()
  require("pide.storage").close_all()
  require("pide.thread").reset()
  require("pide.buffer_guard").reset()
end

local function cleanup_nvim(orig_cwd)
  vim.cmd("silent! tabonly!")
  vim.cmd("silent! only!")
  vim.cmd("silent! enew!")
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b) ~= "" then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
  vim.cmd("silent! cd " .. vim.fn.fnameescape(orig_cwd))
end

local function with_env(prefix, rules, fn)
  if type(rules) == "function" then
    fn = rules
    rules = nil
  end
  local orig_cwd = vim.fn.getcwd()
  local orig_cols = vim.o.columns
  local orig_diffopt = vim.o.diffopt
  local run_dir = make_run_dir(prefix)

  local cmd = { "python3", "-u", MOCK_PI }
  if rules then
    local rules_path = write_reply_rules(run_dir, rules)
    table.insert(cmd, "--reply-rules")
    table.insert(cmd, rules_path)
  end

  vim.g.mapleader = " "
  pide.setup({ agent = { command = cmd } })

  local ok, err = pcall(fn, run_dir, cmd)

  reset_all_modules()
  vim.o.columns = orig_cols
  vim.o.diffopt = orig_diffopt
  cleanup_nvim(orig_cwd)
  vim.fn.delete(run_dir, "rf")
  if not ok then
    error(err)
  end
end

local function wait_for(pred, timeout_ms, msg)
  local ok = vim.wait(timeout_ms or 5000, pred, 15)
  assert(ok, msg or "timed out waiting for condition")
end

local function assert_no_virt_lines(buf)
  local marks = require("pide.comment_anchors").get_extmarks(buf)
  assert(#marks > 0, "expected at least one comment extmark on buffer")
  for _, m in ipairs(marks) do
    local details = m[4] or {}
    assert(details.virt_lines == nil, "comment anchors must never render virt_lines")
    assert(details.sign_text ~= nil and details.hl_group ~= nil)
  end
end

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test(
  "Loop 1 E2E: Workspace, Dual-Buffer Thread, <leader>a, Nav/Shelf/Ask/Model, and Restart",
  function()
    with_env("loop1", function(run_dir, cmd)
      local buffers = require("pide.buffers")
      local floats = require("pide.floats")
      local keys = require("pide.keys")
      local nav = require("pide.nav")
      local tabline = require("pide.tabline")
      local thread = require("pide.thread")
      local views = require("pide.views")
      local workspace = require("pide.workspace")

      local repo = make_git_repo(run_dir, "ws-main")
      local ws = assert(workspace.open_default(repo, { silent = true }))
      assert(vim.fn.isdirectory(repo .. "/.pide") == 1)
      local status_out = git(repo, "status", "--porcelain")
      assert(not status_out:find(".pide", 1, true), ".pide/ must stay hidden from git status")

      -- Open file with unsaved [+] edit and move cursor to line 2.
      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local code_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(code_buf, 0, 1, false, { "local a = 99 -- unsaved edit" })
      vim.api.nvim_win_set_cursor(0, { 2, 0 })
      assert(vim.bo[code_buf].modified == true)

      -- <leader>a no-timeout guide -> `a` opens Dual-Buffer Thread.
      local guide = keys.arm_leader_seq()
      assert(keys.is_armed() and guide.is_open())
      vim.wait(120, function()
        return false
      end)
      assert(keys.is_armed(), "<leader>a guide must never auto-dismiss")
      assert(keys.dispatch_key("a"))
      assert(not keys.is_armed())

      local th_id = assert(views.active_thread_id())
      local th = assert(thread.get(th_id))
      local bufs = assert(buffers.get_buffers(th.id))
      local layout = assert(views.current_thread_windows())
      assert(vim.wo[layout.twin].winfixbuf == true and vim.wo[layout.cwin].winfixbuf == true)
      assert(vim.bo[bufs.tbuf].buftype == "nofile" and vim.bo[bufs.tbuf].buflisted == true)
      assert(vim.bo[bufs.cbuf].buftype == "nofile" and vim.bo[bufs.cbuf].modifiable == true)

      local q_map = vim.api.nvim_buf_call(bufs.tbuf, function()
        return vim.fn.maparg("q", "n", false, true)
      end)
      assert(next(q_map) == nil, "Thread buffer must not bind `q`")

      -- Multi-line draft -> :PideSend -> wait for completion.
      buffers.set_composer_text(th.id, "loop1 line 1\nloop1 line 2")
      vim.cmd("PideSend")
      wait_for(function()
        return th.status == "idle" and #th.messages == 2
      end, 4000, "waiting for Loop 1 :PideSend reply")
      assert(th.messages[2].text == "echo:loop1 line 1\nloop1 line 2")

      -- Switch back to code file and back to Thread preserving dirty edit, cursor, draft, 0 render.
      buffers.set_composer_text(th.id, "draft keep 1\ndraft keep 2")
      local renders_before = buffers.get_stats(th.id).full_renders
      assert(tabline.activate_tab(1))
      assert(vim.api.nvim_get_current_buf() == code_buf)
      assert(vim.bo[code_buf].modified == true)
      assert(vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1] == "local a = 99 -- unsaved edit")
      assert(vim.api.nvim_win_get_cursor(0)[1] == 2)

      assert(tabline.activate_tab(2))
      assert(buffers.composer_text(th.id) == "draft keep 1\ndraft keep 2")
      assert(
        buffers.get_stats(th.id).full_renders == renders_before,
        "tab switch back to Thread must trigger zero re-renders"
      )

      -- <leader>al Left Nav lists Threads and protects winfixbuf.
      keys.arm_leader_seq()
      assert(keys.dispatch_key("l"))
      local nav_panel = assert(nav.current_nav(), "<leader>al must open Left Nav")
      assert(vim.wo[nav_panel.win].winfixbuf == true)
      local nav_text = table.concat(vim.api.nvim_buf_get_lines(nav_panel.buf, 0, -1, false), "\n")
      assert(nav_text:find(th.title, 1, true) and not nav_text:find("app.lua", 1, true))
      vim.api.nvim_feedkeys("q", "x", false)
      assert(nav.current_nav() == nil)

      -- <leader>aq Queue Shelf rollback keeps queue.system intact.
      buffers.set_composer_text(th.id, "")
      table.insert(th.queue.system, { id = "sys-keep-e2e", text = "system notice" })
      assert(thread.send(th.id, "HOLD:loop1-shelf"))
      assert(thread.send(th.id, { text = "queued draft item", refs = { "app.lua:2" } }))
      keys.arm_leader_seq()
      assert(keys.dispatch_key("q"))
      local shelf = assert(nav.current_queue_shelf(), "<leader>aq must open Queue Shelf")
      local shelf_text = table.concat(vim.api.nvim_buf_get_lines(shelf.buf, 0, -1, false), "\n")
      assert(shelf_text:find("queued draft item", 1, true))
      assert(not shelf_text:find("system notice", 1, true))
      vim.api.nvim_feedkeys("r", "x", false)
      assert(buffers.composer_text(th.id):find("queued draft item", 1, true))
      assert(th.composer_refs[1] == "app.lua:2")
      assert(#th.queue.system == 1 and th.queue.system[1].id == "sys-keep-e2e")
      vim.api.nvim_feedkeys("q", "x", false)
      assert(nav.current_queue_shelf() == nil)
      assert(thread.stop(th.id))
      wait_for(function()
        return th.status == "idle"
      end, 3000, "waiting for stop to idle")

      -- <leader>as / <leader>aS from editor preserve focus without switching tabs.
      assert(tabline.activate_tab(1))
      local code_win = vim.api.nvim_get_current_win()
      local msgs_before_ask = #th.messages
      keys.arm_leader_seq({ start_line = 2, end_line = 3, visual = true })
      assert(keys.dispatch_key("s"))
      local ask_float = assert(floats.active_floats()[1])
      vim.api.nvim_buf_set_lines(ask_float.buf, 0, -1, false, { "explain lines 2-3" })
      ask_float.submit()
      assert(vim.api.nvim_get_current_win() == code_win, "<leader>as must keep editor focus")
      wait_for(function()
        return th.status == "unread" and #th.messages >= msgs_before_ask + 2
      end, 4000, "waiting for <leader>as completion")

      assert(thread.send(th.id, "HOLD:loop1-steer"))
      keys.arm_leader_seq({ start_line = 1, end_line = 2, visual = true })
      assert(keys.dispatch_key("S"))
      local steer_float = assert(floats.active_floats()[1])
      vim.api.nvim_buf_set_lines(steer_float.buf, 0, -1, false, { "redirect immediately" })
      steer_float.submit()
      assert(vim.api.nvim_get_current_win() == code_win, "<leader>aS must keep editor focus")
      assert(#th.queue.steering == 1 and th.queue.steering[1].refs[1] == "app.lua:1-2")
      assert(thread.stop(th.id))
      wait_for(function()
        return th.status == "idle"
      end, 3000, "waiting for steer stop to idle")

      -- <leader>aM isolates active Thread model from peer Threads.
      local th2 = assert(thread.create({
        ws_id = ws.id,
        title = "PeerModelIso",
        model = "keep-peer-model",
      }))
      assert(tabline.open_thread(th.id))
      keys.arm_leader_seq()
      assert(keys.dispatch_key("M"))
      local picker = assert(floats.active_floats()[1])
      picker.confirm()
      assert(th.model == "claude-sonnet-4-5")
      assert(th2.model == "keep-peer-model", "model switch must isolate active Thread")

      -- Complete one clean turn with the new model so in-memory messages match Pi get_entries.
      assert(thread.send(th.id, "final loop1 verification"))
      wait_for(function()
        local last = th.messages[#th.messages]
        return th.status == "idle" and last and last.text == "echo:final loop1 verification"
      end, 4000, "waiting for final loop1 turn")

      -- Restart reload from .pide/threads.json reconciling via get_entries.
      local saved_id = th.id
      local saved_model = th.model
      local saved_session = th.session_file
      local saved_msg_count = #th.messages
      assert(saved_session ~= nil and vim.fn.filereadable(saved_session) == 1)
      assert(vim.fn.filereadable(repo .. "/.pide/threads.json") == 1)

      reset_all_modules()
      cleanup_nvim(repo)
      pide.setup({ agent = { command = cmd } })

      local ws_reopened = assert(workspace.open_default(repo, { silent = true }))
      local restored = assert(thread.restore_workspace(ws_reopened))
      assert(#restored == 2)
      local rth = assert(thread.get(saved_id))
      assert(rth.model == saved_model)
      assert(rth.session_file == saved_session)
      assert(rth.leaf_entry_id ~= nil)
      assert(
        #rth.messages == saved_msg_count,
        string.format("expected %d restored msgs, got %d", saved_msg_count, #rth.messages)
      )
      assert(rth.messages[#rth.messages].text == "echo:final loop1 verification")
      assert(rth.messages[1].entry_id ~= nil, "restored messages must reconcile via get_entries")
      assert(not git(repo, "status", "--porcelain"):find(".pide", 1, true))
    end)
  end
)

test(
  "Loop 2 E2E: Cross-file, :PideReview Wide/Narrow, [C-<id>] Multi-turn, Relocation, & Rollback",
  function()
    with_env("loop2", {
      rules = {
        {
          contains = "Follow-up:",
          reply = "[C-2] Verified edge case 0 on Base logic.",
        },
        {
          contains = "[C-1]",
          reply = table.concat({
            "[C-1] Checked helper.lua double implementation.",
            "[C-2] Confirmed Base commit value of b.",
            "[C-3] Reviewed Modified shifted line b = 200.",
          }, "\n"),
        },
      },
    }, function(run_dir)
      local anchors = require("pide.comment_anchors")
      local comment_dispatch = require("pide.comment_dispatch")
      local comment_dock = require("pide.comment_dock")
      local comment_float = require("pide.comment_float")
      local comment_protocol = require("pide.comment_protocol")
      local comments = require("pide.comments")
      local keys = require("pide.keys")
      local review = require("pide.review")
      local review_layout = require("pide.review_layout")
      local tabline = require("pide.tabline")
      local thread = require("pide.thread")
      local view_stack = require("pide.view_stack")
      local workspace = require("pide.workspace")

      local repo = make_git_repo(run_dir, "ws-review")
      local ws = assert(workspace.open_default(repo, { silent = true }))
      local head_sha = git(repo, "rev-parse", "HEAD")

      -- Modify app.lua on disk and leave unsaved [+] edit in helper.lua.
      vim.fn.writefile(
        { "local a = 1", "local b = 200", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/helper.lua"))
      local helper_buf = vim.api.nvim_get_current_buf()
      local helper_win = vim.api.nvim_get_current_win()
      vim.api.nvim_buf_set_lines(helper_buf, 0, 1, false, { "local M = { dirty = true }" })
      assert(vim.bo[helper_buf].modified == true)

      -- Create ordinary-file comment C-1 via <leader>ac without clobbering dirty [+] edit.
      keys.arm_leader_seq({ start_line = 2, end_line = 3, visual = true })
      assert(keys.dispatch_key("c"))
      local ed1 = assert(comment_float.current())
      vim.api.nvim_buf_set_lines(ed1.buf, 0, -1, false, { "Check overflow in double()" })
      vim.cmd("PideSend")
      local c1 = assert(comments.get("C-1", ws.id))
      assert(c1.source_type == "file" and c1.side == "modified")
      assert(vim.bo[helper_buf].modified == true)
      assert(vim.api.nvim_buf_get_lines(helper_buf, 0, 1, false)[1] == "local M = { dirty = true }")
      assert_no_virt_lines(helper_buf)
      comment_float.close({ restore_focus = true })

      -- Open :PideReview in wide mode (>= 78 cols) verifying indent-heuristic & inline:char.
      review_layout.set_columns_override(140)
      vim.cmd("PideReview app.lua")
      local st = assert(review.current())
      assert(st.layout == "wide")
      assert(vim.o.diffopt:find("indent-heuristic", 1, true) ~= nil)
      assert(vim.o.diffopt:find("inline:char", 1, true) ~= nil)

      -- Create Diff Base comment C-2 via <leader>ac.
      vim.api.nvim_set_current_win(st.base_win)
      vim.api.nvim_win_set_cursor(st.base_win, { 2, 0 })
      keys.arm_leader_seq({ start_line = 2, end_line = 2 })
      assert(keys.dispatch_key("c"))
      local ed2 = assert(comment_float.current())
      vim.api.nvim_buf_set_lines(ed2.buf, 0, -1, false, { "Why did Base start at b = 2?" })
      vim.cmd("PideSend")
      local c2 = assert(comments.get("C-2", ws.id))
      assert(c2.source_type == "diff" and c2.side == "base" and c2.base_ref == head_sha)
      assert_no_virt_lines(st.base_buf)
      comment_float.close({ restore_focus = true })

      -- Create Diff Modified comment C-3 via <leader>ac.
      vim.api.nvim_set_current_win(st.mod_win)
      vim.api.nvim_win_set_cursor(st.mod_win, { 2, 0 })
      keys.arm_leader_seq({ start_line = 2, end_line = 2 })
      assert(keys.dispatch_key("c"))
      local ed3 = assert(comment_float.current())
      vim.api.nvim_buf_set_lines(ed3.buf, 0, -1, false, { "Verify new b = 200 value" })
      vim.cmd("PideSend")
      local c3 = assert(comments.get("C-3", ws.id))
      assert(c3.source_type == "diff" and c3.side == "modified")
      local app_buf = st.mod_buf
      assert_no_virt_lines(app_buf)
      comment_float.close({ restore_focus = true })

      -- Narrow (< 78 cols) switches to single-column Base ⇄ Modified and pop_view exits cleanly.
      review_layout.set_columns_override(70)
      vim.api.nvim_exec_autocmds("VimResized", {})
      assert(st.layout == "narrow")
      assert(vim.wo[st.primary_win].winbar:find("Base ⇄ Modified", 1, true) ~= nil)
      local before_side = st.narrow_side
      vim.cmd("PideReviewToggleSide")
      assert(st.narrow_side ~= before_side)
      assert(view_stack.pop_view(), "pop_view must exit :PideReview cleanly")
      assert(review.current() == nil)
      assert(vim.api.nvim_get_current_buf() == helper_buf and vim.bo[helper_buf].modified == true)

      -- Shift lines in memory in app.lua so pre-send ADR-0003 relocation moves C-3 while C-2 stays.
      vim.api.nvim_buf_set_lines(app_buf, 0, 0, false, { "-- header 1", "-- header 2" })
      assert(vim.bo[app_buf].modified == true)

      -- Open right Comment Dock (<leader>ar): confirm hidden IDs and j/k no-jump.
      vim.api.nvim_win_set_cursor(helper_win, { 2, 0 })
      keys.arm_leader_seq()
      assert(keys.dispatch_key("r"))
      local dock_st = assert(comment_dock.current(), "<leader>ar must open Comment Dock")
      local dock_text = table.concat(vim.api.nvim_buf_get_lines(dock_st.buf, 0, -1, false), "\n")
      assert(not dock_text:find("C-1", 1, true))
      assert(not dock_text:find("C-2", 1, true))
      assert(not dock_text:find("C-3", 1, true))
      vim.api.nvim_feedkeys("jk", "tx", false)
      assert(vim.api.nvim_win_get_buf(helper_win) == helper_buf)
      assert(vim.api.nvim_win_get_cursor(helper_win)[1] == 2, "Dock j/k must never jump code")

      -- Batch-send all 3 comments -> pre-send relocation + [C-1]/[C-2]/[C-3] reply ingestion.
      local th = assert(thread.create({ ws_id = ws.id, title = "ReviewLoopThread" }))
      local send_res = assert(comment_dispatch.send_comments({
        ws_id = ws.id,
        target_thread_id = th.id,
        notify = false,
      }))
      assert(#send_res.comment_ids == 3)
      assert(c3.anchor == "moved" and c3.range.start_line == 4, "Modified C-3 must relocate to L4")
      assert(
        c2.anchor == "anchored" and c2.range.start_line == 2 and c2.base_ref == head_sha,
        "Base C-2 must remain fixed on commit SHA"
      )

      wait_for(function()
        return c1.confirmation == "pending"
          and c2.confirmation == "pending"
          and c3.confirmation == "pending"
      end, 5000, "waiting for batch [C-1]/[C-2]/[C-3] replies")
      assert(c1.messages[2].text:find("helper.lua", 1, true))
      assert(c2.messages[2].text:find("Base commit", 1, true))
      assert(c3.messages[2].text:find("b = 200", 1, true))

      -- Multi-turn follow-up on C-2 omits prior history when resent to the same Thread.
      assert(comments.set_follow_up(c2.id, "Please verify edge case 0"))
      assert(c2.selected == true)
      local followup_prompt = comment_protocol.format_batch_prompt({ c2 }, th)
      assert(not followup_prompt:find("Prior context:", 1, true))
      assert(comment_dispatch.send_comments({
        ws_id = ws.id,
        target_thread_id = th.id,
        notify = false,
      }))
      wait_for(function()
        return #c2.messages == 4 and c2.confirmation == "pending"
      end, 5000, "waiting for follow-up round 2 reply")
      assert(not th.messages[3].text:find("Prior context:", 1, true))
      assert(c2.messages[4].text:find("edge case 0", 1, true))

      -- Lifecycle in Dock: `r` Resolve excludes sends, `R` Reopen restores pending, `d` Dismisses.
      vim.api.nvim_set_current_win(dock_st.win)
      vim.api.nvim_feedkeys("j", "tx", false)
      assert(dock_st.entries[dock_st.selected_idx].id == c2.id)
      vim.api.nvim_feedkeys("r", "tx", false)
      assert(c2.confirmation == "resolved" and comments.is_sendable(c2) == false)
      local blocked_res, blocked_err = comment_dispatch.send_comments({
        ws_id = ws.id,
        comment_ids = { c2.id },
        target_thread_id = th.id,
        notify = false,
      })
      assert(blocked_res == nil and blocked_err == "no sendable comments")

      vim.api.nvim_feedkeys("R", "tx", false)
      assert(c2.confirmation == "pending")

      local thread_msgs_before_dismiss = #th.messages
      vim.api.nvim_feedkeys("kd", "tx", false)
      assert(c1.persisted == "dismissed")
      assert(#anchors.get_extmarks(helper_buf) == 0, "Dismissed must clear extmarks")
      assert(
        #th.messages == thread_msgs_before_dismiss,
        "Dismissed must preserve Thread message history"
      )
      local dock_after_dismiss =
        table.concat(vim.api.nvim_buf_get_lines(dock_st.buf, 0, -1, false), "\n")
      assert(not dock_after_dismiss:find("helper.lua", 1, true))

      -- Dock <CR> on Base comment auto-opens :PideReview on Base side without clobbering [+].
      review_layout.set_columns_override(140)
      assert(dock_st.entries[dock_st.selected_idx].id == c2.id)
      local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
      vim.api.nvim_feedkeys(cr, "tx", false)
      local rev_auto = assert(review.current(), "Dock <CR> on Base must auto-open :PideReview")
      local view_float = assert(comment_float.current())
      assert(view_float.mode == "view" and view_float.comment_id == c2.id)
      assert(view_float.origin_win == rev_auto.base_win)
      assert(vim.bo[helper_buf].modified == true)
      assert(vim.api.nvim_buf_get_lines(helper_buf, 0, 1, false)[1] == "local M = { dirty = true }")
      view_float.close({ restore_focus = true })
      assert(view_stack.pop_view())
      assert(vim.bo[helper_buf].modified == true)

      -- Queue rollback restores queued draft comment on stop.
      local c4 = assert(comments.create_comment({
        ws_id = ws.id,
        file = "helper.lua",
        start_line = 2,
        end_line = 2,
        text = "Rollback comment draft",
      }))
      assert(thread.send(th.id, "HOLD:comment-rb"))
      local q_res = assert(comment_dispatch.send_comments({
        ws_id = ws.id,
        comment_ids = { c4.id },
        target_thread_id = th.id,
        notify = false,
      }))
      assert(q_res.queued == true)
      assert(thread.stop(th.id))
      wait_for(function()
        return th.status == "idle" and c4.persisted == "draft"
      end, 3000, "waiting for queued comment rollback")
      assert(c4.selected == true)
      assert(tabline.active_ws_id() == ws.id)
    end)
  end
)

test(
  "Loop 3 E2E: Fork, Thread Tree <leader>at, Same/Cross/Managed Handoff Merge, Source Immutability",
  function()
    with_env("loop3", function(run_dir)
      local keys = require("pide.keys")
      local merge = require("pide.merge")
      local merge_summary = require("pide.merge_summary")
      local tabline = require("pide.tabline")
      local thread = require("pide.thread")
      local thread_tree = require("pide.thread_tree")
      local view_stack = require("pide.view_stack")
      local views = require("pide.views")
      local workspace = require("pide.workspace")

      local repo_a = make_git_repo(run_dir, "proj-a")
      local repo_b = make_git_repo(run_dir, "proj-b")
      local wt_base = run_dir .. "/worktrees"

      local ws_a = assert(workspace.open_default(repo_a, { silent = true }))
      local root_th = assert(tabline.open_thread())
      assert(thread.send(root_th.id, "Investigate auth tokens"))
      wait_for(function()
        return root_th.status == "idle" and #root_th.messages == 2
      end, 4000, "waiting for root turn 1")
      assert(thread.send(root_th.id, "Review token expiry rules"))
      wait_for(function()
        return root_th.status == "idle" and #root_th.messages == 4
      end, 4000, "waiting for root turn 2")

      -- Fork current node via thread.fork.
      local fork_th = assert(thread.fork(root_th.id, { title = "AuthFork" }))
      assert(fork_th.parent_id == root_th.id)
      assert(fork_th.fork_entry_id == root_th.leaf_entry_id)
      assert(fork_th.origin == "fork")
      assert(fork_th.session_file ~= root_th.session_file)
      assert(thread.send(fork_th.id, "Prototype JWT signing"))
      wait_for(function()
        return fork_th.status == "idle" and #fork_th.messages == 6
      end, 4000, "waiting for fork divergent turn")

      -- Open <leader>at Thread Tree: verify ★, p preview, non-current fork refusal, no s, q pop.
      assert(tabline.open_thread(root_th.id))
      keys.arm_leader_seq()
      assert(keys.dispatch_key("t"))
      local tree_st = assert(thread_tree.current(), "<leader>at must open Thread Tree")
      local tree_lines = vim.api.nvim_buf_get_lines(tree_st.frame.buf, 0, -1, false)
      local tree_text = table.concat(tree_lines, "\n")
      assert(tree_text:find("★", 1, true), "Thread Tree must mark current node with ★")

      local s_map = vim.api.nvim_buf_call(tree_st.frame.buf, function()
        return vim.fn.maparg("s", "n", false, true)
      end)
      assert(next(s_map) == nil, "Thread Tree must not bind `s` in Phase 1")

      vim.api.nvim_feedkeys("p", "tx", false)
      local preview_text =
        table.concat(vim.api.nvim_buf_get_lines(tree_st.frame.buf, 0, -1, false), "\n")
      assert(preview_text:find("[preview]", 1, true), "`p` must toggle node preview")

      -- Move onto a historical (non-current) node and confirm `f` refuses to fork.
      local hist_row = nil
      for row, node in pairs(tree_st.nodes_by_row) do
        if node.kind == "history" then
          hist_row = row
          break
        end
      end
      assert(hist_row ~= nil, "expected historical entry nodes under current Thread")
      vim.api.nvim_win_set_cursor(tree_st.frame.win, { hist_row, 0 })
      local count_before_refusal = #thread.list(ws_a.id)
      vim.api.nvim_feedkeys("f", "tx", false)
      assert(
        #thread.list(ws_a.id) == count_before_refusal,
        "non-current historical node Fork must be refused"
      )

      -- `q` invokes view_stack.pop_view and restores root_th dual-buffer view.
      vim.api.nvim_feedkeys("q", "tx", false)
      assert(thread_tree.current() == nil and view_stack.depth() == 0)
      assert(views.active_thread_id() == root_th.id)

      -- Create Managed worktree workspace & cross-Project workspace.
      local ws_managed = assert(workspace.create_managed({
        source_root = repo_a,
        name = "cache-spike",
        branch = "feat/cache-spike",
        worktree_base = wt_base,
        silent = true,
      }))
      assert(workspace.switch(ws_managed.id))
      local ws2_th = assert(thread.create({ ws_id = ws_managed.id, title = "CacheSpike" }))
      assert(thread.send(ws2_th.id, "Evaluate Redis TTL cache"))
      wait_for(function()
        return ws2_th.status == "idle" and #ws2_th.messages == 2
      end, 4000, "waiting for managed workspace thread turn")

      local ws_b = assert(workspace.open_default(repo_b, { silent = true }))
      local proj_b_th = assert(thread.create({ ws_id = ws_b.id, title = "ForeignProject" }))

      -- Snapshot source Thread histories, session files, git HEAD/status, and file bytes.
      local snap_root_msgs = vim.deepcopy(root_th.messages)
      local snap_fork_msgs = vim.deepcopy(fork_th.messages)
      local snap_ws2_msgs = vim.deepcopy(ws2_th.messages)
      local snap_root_jsonl = read_file(root_th.session_file)
      local snap_fork_jsonl = read_file(fork_th.session_file)
      local snap_ws2_jsonl = read_file(ws2_th.session_file)
      local snap_a_head = git(repo_a, "rev-parse", "HEAD")
      local snap_a_status = git(repo_a, "status", "--porcelain")
      local snap_a_app = read_file(repo_a .. "/app.lua")
      local snap_m_head = git(ws_managed.root, "rev-parse", "HEAD")
      local snap_m_status = git(ws_managed.root, "status", "--porcelain")
      local snap_m_app = read_file(ws_managed.root .. "/app.lua")

      -- Rejections: < 2 sources, cross-Project, cross-Workspace without target.
      local bad1, err1 = merge.merge_threads({ source_ids = { root_th.id }, silent = true })
      assert(bad1 == nil and err1 == merge.MIN_SOURCES_ERR)
      local bad2, err2 =
        merge.merge_threads({ source_ids = { root_th.id, proj_b_th.id }, silent = true })
      assert(bad2 == nil and err2 == merge.CROSS_PROJECT_ERR)
      local bad3, err3 =
        merge.merge_threads({ source_ids = { root_th.id, ws2_th.id }, silent = true })
      assert(bad3 == nil and err3 == merge.TARGET_REQUIRED_ERR)

      -- 1) Same-Workspace auto-reuse Merge with Pi 7-section summary.
      local same_child, same_err, same_meta = merge.merge_threads({
        source_ids = { root_th.id, fork_th.id },
        silent = true,
      })
      assert(same_child ~= nil and same_err == nil, tostring(same_err))
      assert(same_child.ws_id == ws_a.id)
      assert(same_child.origin == "merge" and same_child.strategy == "handoff")
      assert(same_child.fork_entry_id == nil and same_child.status == "idle")
      assert(#same_child.messages == 0, "merged Thread must open idle with no auto-run")
      assert(same_meta.summary.source == "pi" and same_meta.summary.fallback == false)
      assert(merge_summary.has_required_sections(same_meta.summary.text))

      -- 2) Pi summary failure falls back deterministically to 7-section template.
      local fb_child, fb_err, fb_meta = merge.merge_threads({
        source_ids = { root_th.id, fork_th.id },
        summary_command = { "/nonexistent-pide-binary-e2e" },
        silent = true,
        open_tab = false,
      })
      assert(fb_child ~= nil and fb_err == nil, tostring(fb_err))
      assert(fb_meta.summary.source == "template" and fb_meta.summary.fallback == true)
      assert(merge_summary.has_required_sections(fb_meta.summary.text))

      -- 3) Cross-Workspace existing target Merge.
      local cross_child, cross_err = merge.merge_threads({
        source_ids = { root_th.id, ws2_th.id },
        target_ws_id = ws_managed.id,
        silent = true,
      })
      assert(cross_child ~= nil and cross_err == nil, tostring(cross_err))
      assert(cross_child.ws_id == ws_managed.id and cross_child.status == "idle")
      assert(#cross_child.messages == 0 and cross_child.handoff_injected == false)

      -- 4) Cross-Workspace on-the-fly new Managed Workspace Merge + one-time injection + Fork.
      local new_child, new_err, new_meta = merge.merge_threads({
        source_ids = { root_th.id, ws2_th.id },
        create_managed = {
          name = "merged-impl",
          base_ref = "HEAD",
          worktree_base = wt_base,
          silent = true,
        },
        silent = true,
      })
      assert(new_child ~= nil and new_err == nil, tostring(new_err))
      local ws_new = assert(new_meta.target_workspace)
      assert(ws_new.kind == "managed" and ws_new.project_id == ws_a.project_id)
      assert(new_child.ws_id == ws_new.id and new_child.status == "idle")
      assert(#new_child.messages == 0 and new_child.handoff_injected == false)

      assert(thread.send(new_child.id, "Implement unified auth + cache"))
      wait_for(function()
        return new_child.status == "idle" and #new_child.messages == 2
      end, 4000, "waiting for merged first turn")
      assert(new_child.handoff_injected == true)
      assert(new_child.messages[1].text:find("## Shared Goal", 1, true))
      assert(new_child.messages[1].text:find("\n---\n", 1, true))
      assert(new_child.messages[1].text:find("Implement unified auth + cache", 1, true))

      assert(thread.send(new_child.id, "Write regression test"))
      wait_for(function()
        return new_child.status == "idle" and #new_child.messages == 4
      end, 4000, "waiting for merged second turn")
      assert(new_child.messages[3].text == "Write regression test")
      assert(not new_child.messages[3].text:find("## Shared Goal", 1, true))

      local post_fork = assert(thread.fork(new_child.id, { title = "PostMergeFork" }))
      assert(post_fork.parent_id == new_child.id and post_fork.origin == "fork")
      assert(post_fork.handoff_injected == true)
      assert(post_fork.session_file ~= new_child.session_file)

      -- 100% source immutability: Thread histories, sessions, git HEAD/status, and files unchanged.
      assert(vim.deep_equal(root_th.messages, snap_root_msgs))
      assert(vim.deep_equal(fork_th.messages, snap_fork_msgs))
      assert(vim.deep_equal(ws2_th.messages, snap_ws2_msgs))
      assert(read_file(root_th.session_file) == snap_root_jsonl)
      assert(read_file(fork_th.session_file) == snap_fork_jsonl)
      assert(read_file(ws2_th.session_file) == snap_ws2_jsonl)
      assert(git(repo_a, "rev-parse", "HEAD") == snap_a_head)
      assert(git(repo_a, "status", "--porcelain") == snap_a_status)
      assert(read_file(repo_a .. "/app.lua") == snap_a_app)
      assert(git(ws_managed.root, "rev-parse", "HEAD") == snap_m_head)
      assert(git(ws_managed.root, "status", "--porcelain") == snap_m_status)
      assert(read_file(ws_managed.root .. "/app.lua") == snap_m_app)
    end)
  end
)

for _, t in ipairs(tests) do
  local ok, err = pcall(t.fn)
  if not ok then
    vim.fn.delete(SCRATCH_BASE, "rf")
    io.stderr:write(string.format("FAIL: %s\n%s\n", t.name, tostring(err)))
    vim.cmd("cquit 1")
  end
  print("PASS: " .. t.name)
end

vim.fn.delete(SCRATCH_BASE, "rf")
print(string.format("phase 1 E2E tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
