local pide = require("pide")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

-- Prefix failures with [loop/stage] so multi-step E2E breaks pinpoint the failing seam.
local function run_stage(stage_name, fn)
  local res = { pcall(fn) }
  if not res[1] then
    error(string.format("[%s] %s", stage_name, tostring(res[2])), 0)
  end
  return unpack(res, 2, table.maxn(res))
end

local function assert_no_virt_lines(buf)
  local marks = require("pide.comments").get_anchor_extmarks(buf)
  assert(#marks > 0, "expected at least one comment extmark on buffer")
  for _, m in ipairs(marks) do
    local details = m[4] or {}
    assert(details.virt_lines == nil, "comment anchors must never render virt_lines")
    assert(details.sign_text ~= nil and details.hl_group ~= nil)
  end
end

local function feed(seq, mode)
  local keys = vim.api.nvim_replace_termcodes(seq, true, false, true)
  vim.api.nvim_feedkeys(keys, mode or "tx", false)
end

local function find_line_matching(buf, needle)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if line:find(needle, 1, true) then
      return i
    end
  end
  return nil
end

local function wait_idle(th, exact_msgs, msg)
  helpers.wait_for(function()
    return th.status == "idle" and #th.messages == exact_msgs
  end, 4000, msg)
end

local function open_dirty_app(repo)
  vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
  local code_buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(code_buf, 0, 1, false, { "local a = 99 -- unsaved edit" })
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  assert(vim.bo[code_buf].modified == true)
  return code_buf
end

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test("E2E 1a: Workspace, Dual-Buffer Thread, <leader>a, Dirty [+] & Panels/Shelf/Ask", function()
  helpers.with_workspace({ prefix = "e2e-1a", repo_name = "ws-main" }, function(ctx)
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local code_buf = run_stage("1a/workspace-git-exclude", function()
      assert(vim.fn.isdirectory(ctx.repo .. "/.pide") == 1)
      local status_out = helpers.git(ctx.repo, "status", "--porcelain")
      assert(not status_out:find(".pide", 1, true), ".pide/ must stay hidden from git status")
      return open_dirty_app(ctx.repo)
    end)

    local th = run_stage("1a/leader-guide-and-dual-buffer", function()
      local guide = keys.arm_leader_seq()
      assert(keys.is_armed() and guide.is_open())
      vim.wait(120, function()
        return false
      end)
      assert(keys.is_armed(), "<leader>a guide must never auto-dismiss")
      assert(keys.dispatch_key("a"))
      assert(not keys.is_armed())

      local th_id = assert(ui.active_thread_id())
      local active = assert(thread.get(th_id))
      local bufs = assert(ui.buffers.get_buffers(active.id))
      local layout = assert(ui.current_thread_windows())
      assert(vim.wo[layout.twin].winfixbuf == true and vim.wo[layout.cwin].winfixbuf == true)
      assert(vim.bo[bufs.tbuf].buftype == "nofile" and vim.bo[bufs.tbuf].buflisted == true)
      assert(vim.bo[bufs.cbuf].buftype == "nofile" and vim.bo[bufs.cbuf].modifiable == true)

      local q_map = vim.api.nvim_buf_call(bufs.tbuf, function()
        return vim.fn.maparg("q", "n", false, true)
      end)
      assert(next(q_map) == nil, "Thread buffer must not bind `q`")

      ui.buffers.set_composer_text(active.id, "Check helper.lua:2\nloop1 line 2")
      vim.cmd("PideSend")
      wait_idle(active, 2, "waiting for Loop 1a :PideSend reply")
      assert(active.messages[2].text == "echo:Check helper.lua:2\nloop1 line 2")

      ui.buffers.set_composer_text(active.id, "draft keep 1\ndraft keep 2")
      local renders_before = ui.buffers.get_stats(active.id).full_renders
      assert(ui.activate_tab(1))
      assert(vim.api.nvim_get_current_buf() == code_buf)
      assert(vim.bo[code_buf].modified == true)
      assert(vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1] == "local a = 99 -- unsaved edit")
      assert(vim.api.nvim_win_get_cursor(0)[1] == 2)

      assert(ui.activate_tab(2))
      assert(ui.buffers.composer_text(active.id) == "draft keep 1\ndraft keep 2")
      assert(
        ui.buffers.get_stats(active.id).full_renders == renders_before,
        "tab switch back to Thread must trigger zero re-renders"
      )
      return active
    end)

    run_stage("1a/left-nav", function()
      keys.arm_leader_seq()
      assert(keys.dispatch_key("l"))
      local nav_panel = assert(ui.current_nav(), "<leader>al must open Left Nav")
      assert(vim.wo[nav_panel.win].winfixbuf == true)
      local nav_text = helpers.buf_text(nav_panel.buf)
      assert(nav_text:find(th.title, 1, true) and not nav_text:find("app.lua", 1, true))
      feed("q", "x")
      assert(ui.current_nav() == nil)
    end)

    run_stage("1a/queue-shelf-recall", function()
      ui.buffers.set_composer_text(th.id, "")
      table.insert(th.queue.system, { id = "sys-keep-e2e", text = "system notice" })
      assert(thread.send(th.id, "HOLD:loop1-shelf"))
      assert(thread.send(th.id, { text = "queued draft item", refs = { "app.lua:2" } }))
      keys.arm_leader_seq()
      assert(keys.dispatch_key("q"))
      local shelf = assert(ui.current_queue_shelf(), "<leader>aq must open Queue Shelf")
      local shelf_text = helpers.buf_text(shelf.buf)
      assert(shelf_text:find("queued draft item", 1, true))
      assert(not shelf_text:find("system notice", 1, true))
      feed("r", "x")
      assert(ui.buffers.composer_text(th.id):find("queued draft item", 1, true))
      assert(th.composer_refs[1] == "app.lua:2")
      assert(#th.queue.system == 1 and th.queue.system[1].id == "sys-keep-e2e")
      feed("q", "x")
      assert(ui.current_queue_shelf() == nil)
      assert(thread.stop(th.id))
      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000, "waiting for shelf stop to idle")
    end)

    run_stage("1a/selection-ask-and-steer", function()
      assert(ui.activate_tab(1))
      local code_win = vim.api.nvim_get_current_win()
      local msgs_before_ask = #th.messages
      keys.arm_leader_seq({ start_line = 2, end_line = 3, visual = true })
      assert(keys.dispatch_key("s"))
      local ask_float = assert(ui.floats.active_floats()[1])
      vim.api.nvim_buf_set_lines(ask_float.buf, 0, -1, false, { "explain lines 2-3" })
      ask_float.submit()
      assert(vim.api.nvim_get_current_win() == code_win, "<leader>as must keep editor focus")
      helpers.wait_for(function()
        return th.status == "unread" and #th.messages >= msgs_before_ask + 2
      end, 4000, "waiting for <leader>as completion")

      assert(thread.send(th.id, "HOLD:loop1-steer"))
      keys.arm_leader_seq({ start_line = 1, end_line = 2, visual = true })
      assert(keys.dispatch_key("S"))
      local steer_float = assert(ui.floats.active_floats()[1])
      vim.api.nvim_buf_set_lines(steer_float.buf, 0, -1, false, { "redirect immediately" })
      steer_float.submit()
      assert(vim.api.nvim_get_current_win() == code_win, "<leader>aS must keep editor focus")
      assert(#th.queue.steering == 1 and th.queue.steering[1].refs[1] == "app.lua:1-2")
      assert(thread.stop(th.id))
      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000, "waiting for steer stop to idle")
    end)

    run_stage("1a/model-switch-isolation", function()
      local th2 = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "PeerModelIso",
        model = "keep-peer-model",
      }))
      assert(ui.open_thread(th.id))
      keys.arm_leader_seq()
      assert(keys.dispatch_key("M"))
      local picker = assert(ui.floats.active_floats()[1])
      picker.confirm()
      assert(th.model == "claude-sonnet-4-5")
      assert(th2.model == "keep-peer-model", "model switch must isolate active Thread")

      assert(thread.send(th.id, "final loop1 verification"))
      helpers.wait_for(function()
        local last = th.messages[#th.messages]
        return th.status == "idle" and last and last.text == "echo:final loop1 verification"
      end, 4000, "waiting for final loop1a turn")
    end)
  end)
end)

test("E2E 1b: Citation Jump, Dirty [+] External Refresh & Full Restart Recovery", function()
  helpers.with_workspace({ prefix = "e2e-1b", repo_name = "ws-main" }, function(ctx)
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    local code_buf, th, bufs = run_stage("1b/seed-session-and-dirty-buffer", function()
      local dirty_buf = open_dirty_app(ctx.repo)
      local active = assert(ui.open_thread())
      assert(thread.create({
        ws_id = ctx.ws.id,
        title = "PeerRestore",
        model = "keep-peer-model",
      }))
      keys.arm_leader_seq()
      assert(keys.dispatch_key("M"))
      local picker = assert(ui.floats.active_floats()[1])
      picker.confirm()
      assert(active.model == "claude-sonnet-4-5")

      assert(thread.send(active.id, "Check helper.lua:2\nrestart verification"))
      wait_idle(active, 2, "waiting for 1b citation + session turn")
      assert(active.messages[2].text == "echo:Check helper.lua:2\nrestart verification")
      return dirty_buf, active, assert(ui.buffers.get_buffers(active.id))
    end)

    run_stage("1b/citation-jump-and-winfixbuf", function()
      assert(ui.open_thread(th.id))
      local layout = assert(ui.current_thread_windows())
      local cite_row = assert(find_line_matching(bufs.tbuf, "helper.lua:2"))
      vim.api.nvim_set_current_win(layout.twin)
      vim.api.nvim_win_set_cursor(layout.twin, { cite_row, 0 })
      feed("<CR>")
      local jumped_buf = vim.api.nvim_get_current_buf()
      assert(vim.api.nvim_buf_get_name(jumped_buf):find("helper.lua", 1, true) ~= nil)
      assert(vim.api.nvim_win_get_cursor(0)[1] == 2)
      assert(vim.api.nvim_win_get_buf(layout.twin) == bufs.tbuf)
      assert(vim.api.nvim_win_get_buf(layout.cwin) == bufs.cbuf)
    end)

    local clean_helper_buf = run_stage("1b/dirty-split-and-worktree-switch", function()
      assert(ui.activate_tab(1))
      vim.cmd("silent! only!")
      local dirty_win = vim.api.nvim_get_current_win()
      assert(vim.api.nvim_win_get_buf(dirty_win) == code_buf and vim.bo[code_buf].modified == true)
      local split_res = assert(workspace.open_file_safely(ctx.repo .. "/helper.lua", 2))
      assert(split_res.win ~= dirty_win, "jump must split rather than overwrite dirty [+] buffer")
      assert(vim.api.nvim_win_get_buf(dirty_win) == code_buf and vim.bo[code_buf].modified == true)

      local ws_other = assert(workspace.create_managed({
        source_root = ctx.repo,
        name = "tabpage-dirty-check",
        branch = "feat/tabpage-dirty-check",
        worktree_base = ctx.run_dir .. "/worktrees",
        silent = true,
      }))
      assert(workspace.switch(ws_other.id))
      assert(vim.fn.getcwd() == ws_other.root)
      assert(workspace.switch(ctx.ws.id))
      assert(vim.fn.getcwd() == ctx.ws.root)
      assert(vim.bo[code_buf].modified == true)
      assert(vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1] == "local a = 99 -- unsaved edit")
      return split_res.buf
    end)

    run_stage("1b/external-refresh-conflict-vs-clean", function()
      vim.fn.writefile({ "local a = 777 -- external write" }, ctx.repo .. "/app.lua")
      vim.fn.writefile({ "local M = { refreshed = true }", "return M" }, ctx.repo .. "/helper.lua")
      local guard_res = workspace.refresh_external_changes(ctx.repo, { silent = true })
      assert(#guard_res.conflicts == 1 and guard_res.conflicts[1].buf == code_buf)
      assert(vim.bo[code_buf].modified == true)
      assert(vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1] == "local a = 99 -- unsaved edit")
      assert(#guard_res.refreshed >= 1)
      assert(
        vim.api.nvim_buf_get_lines(clean_helper_buf, 0, 1, false)[1]
          == "local M = { refreshed = true }"
      )
    end)

    run_stage("1b/full-restart-recovery", function()
      local saved = {
        id = th.id,
        model = th.model,
        session_file = th.session_file,
        msg_count = #th.messages,
      }
      assert(saved.session_file ~= nil and vim.fn.filereadable(saved.session_file) == 1)
      assert(vim.fn.filereadable(ctx.repo .. "/.pide/threads.json") == 1)

      -- Flush and close storage while in-memory threads are still populated (matches VimLeavePre)
      -- so workspace.reset() does not invoke on_before_close after thread.reset() clears state.
      workspace.close_all_stores()
      helpers.reset_all_modules()
      helpers.cleanup_nvim(ctx.repo)
      pide.setup({ agent = { command = ctx.cmd } })

      local ws_reopened = assert(workspace.open_default(ctx.repo, { silent = true }))
      local restored = assert(thread.restore_workspace(ws_reopened))
      assert(#restored == 2)
      local rth = assert(thread.get(saved.id))
      assert(rth.model == saved.model)
      assert(rth.session_file == saved.session_file)
      assert(rth.leaf_entry_id ~= nil)
      assert(
        #rth.messages == saved.msg_count,
        string.format("expected %d restored msgs, got %d", saved.msg_count, #rth.messages)
      )
      assert(rth.messages[#rth.messages].text == "echo:Check helper.lua:2\nrestart verification")
      assert(rth.messages[1].entry_id ~= nil, "restored messages must reconcile via get_entries")
      assert(not helpers.git(ctx.repo, "status", "--porcelain"):find(".pide", 1, true))
    end)
  end)
end)

test(
  "E2E 2a: Cross-file Comments, Relocation, :PideReview Wide/Narrow & Dirty [+] Safety",
  function()
    helpers.with_workspace({ prefix = "e2e-2a", repo_name = "ws-review" }, function(ctx)
      local comments = require("pide.comments")
      local keys = require("pide.keys")
      local review = require("pide.review")
      local ui = require("pide.ui")

      ctx.on_cleanup("clear columns override", function()
        review.set_columns_override(nil)
      end)

      local head_sha = helpers.git(ctx.repo, "rev-parse", "HEAD")

      local helper_buf, helper_win = run_stage("2a/dirty-file-comment-and-anchors", function()
        vim.fn.writefile(
          { "local a = 1", "local b = 200", "local c = 3", "return a + b + c" },
          ctx.repo .. "/app.lua"
        )
        vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/helper.lua"))
        local hbuf = vim.api.nvim_get_current_buf()
        local hwin = vim.api.nvim_get_current_win()
        vim.api.nvim_buf_set_lines(hbuf, 0, 1, false, { "local M = { dirty = true }" })
        assert(vim.bo[hbuf].modified == true)

        local c1 = helpers.create_comment_via_leader({
          ws_id = ctx.ws.id,
          start_line = 2,
          end_line = 3,
          visual = true,
          text = "Check overflow in double()",
        })
        assert(c1.id == "C-1" and c1.source_type == "file" and c1.side == "modified")
        assert(vim.bo[hbuf].modified == true)
        assert(vim.api.nvim_buf_get_lines(hbuf, 0, 1, false)[1] == "local M = { dirty = true }")
        assert_no_virt_lines(hbuf)
        return hbuf, hwin
      end)

      local c2, c3, app_buf = run_stage("2a/review-wide-and-diff-comments", function()
        review.set_columns_override(140)
        vim.cmd("PideReview app.lua")
        local st = assert(review.current())
        assert(st.layout == "wide")
        assert(vim.o.diffopt:find("indent-heuristic", 1, true) ~= nil)
        assert(vim.o.diffopt:find("inline:char", 1, true) ~= nil)

        local base_c = helpers.create_comment_via_leader({
          ws_id = ctx.ws.id,
          win = st.base_win,
          start_line = 2,
          end_line = 2,
          text = "Why did Base start at b = 2?",
        })
        assert(base_c.id == "C-2" and base_c.source_type == "diff" and base_c.side == "base")
        assert(base_c.base_ref == head_sha)
        assert_no_virt_lines(st.base_buf)

        local mod_c = helpers.create_comment_via_leader({
          ws_id = ctx.ws.id,
          win = st.mod_win,
          start_line = 2,
          end_line = 2,
          text = "Verify new b = 200 value",
        })
        assert(mod_c.id == "C-3" and mod_c.source_type == "diff" and mod_c.side == "modified")
        assert_no_virt_lines(st.mod_buf)
        return base_c, mod_c, st.mod_buf
      end)

      run_stage("2a/review-narrow-toggle-and-pop", function()
        review.set_columns_override(70)
        vim.api.nvim_exec_autocmds("VimResized", {})
        local st = assert(review.current())
        assert(st.layout == "narrow")
        assert(vim.wo[st.primary_win].winbar:find("Base ⇄ Modified", 1, true) ~= nil)
        local before_side = st.narrow_side
        vim.cmd("PideReviewToggleSide")
        st = assert(review.current())
        assert(st.narrow_side ~= before_side)
        assert(ui.pop_view(), "pop_view must exit :PideReview cleanly")
        assert(review.current() == nil)
        assert(vim.api.nvim_get_current_buf() == helper_buf and vim.bo[helper_buf].modified == true)
      end)

      run_stage("2a/dirty-relocation-and-base-pinning", function()
        vim.api.nvim_buf_set_lines(app_buf, 0, 0, false, { "-- header 1", "-- header 2" })
        assert(vim.bo[app_buf].modified == true)
        comments.relocate_workspace(ctx.ws.id)
        assert(c3.anchor == "moved" and c3.range.start_line == 4, "Modified C-3 must move to L4")
        assert(
          c2.anchor == "anchored" and c2.range.start_line == 2 and c2.base_ref == head_sha,
          "Base C-2 must remain fixed on commit SHA"
        )
        assert(vim.bo[app_buf].modified == true)
      end)

      run_stage("2a/dock-browse-and-base-review-jump", function()
        vim.api.nvim_win_set_cursor(helper_win, { 2, 0 })
        keys.arm_leader_seq()
        assert(keys.dispatch_key("r"))
        local dock_st = assert(comments.current_dock(), "<leader>ar must open Comment Dock")
        local dock_text = helpers.buf_text(dock_st.buf)
        assert(not dock_text:find("C-1", 1, true))
        assert(not dock_text:find("C-2", 1, true))
        assert(not dock_text:find("C-3", 1, true))
        feed("jk")
        assert(vim.api.nvim_win_get_buf(helper_win) == helper_buf)
        assert(vim.api.nvim_win_get_cursor(helper_win)[1] == 2, "Dock j/k must never jump code")

        review.set_columns_override(140)
        feed("j")
        assert(dock_st.entries[dock_st.selected_idx].id == c2.id)
        feed("<CR>")
        local rev_auto = assert(review.current(), "Dock <CR> on Base must auto-open :PideReview")
        local view_float = assert(comments.current_float())
        assert(view_float.mode == "view" and view_float.comment_id == c2.id)
        assert(view_float.origin_win == rev_auto.base_win)
        assert(vim.bo[helper_buf].modified == true)
        assert(
          vim.api.nvim_buf_get_lines(helper_buf, 0, 1, false)[1] == "local M = { dirty = true }"
        )
        view_float.close({ restore_focus = true })
        assert(ui.pop_view())
        assert(vim.bo[helper_buf].modified == true)
        assert(ui.active_ws_id() == ctx.ws.id)
      end)
    end)
  end
)

local function assert_four_path_rollback(ctx, th)
  local comments = require("pide.comments")
  local thread = require("pide.thread")

  local c_rb = assert(comments.create_comment({
    ws_id = ctx.ws.id,
    file = "helper.lua",
    start_line = 2,
    end_line = 2,
    text = "Rollback comment draft",
  }))
  table.insert(th.queue.system, { id = "sys-keep-rb", text = "system notice" })

  local function queue_on_hold(tag)
    assert(thread.send(th.id, "HOLD:" .. tag))
    local q_res = assert(comments.send_comments({
      ws_id = ctx.ws.id,
      comment_ids = { c_rb.id },
      target_thread_id = th.id,
      notify = false,
    }))
    assert(q_res.queued == true and c_rb.persisted == "sent")
  end

  local function assert_rolled_and_system_intact(path_name)
    assert(
      c_rb.persisted == "draft" and c_rb.selected == true,
      path_name .. " must roll back draft"
    )
    assert(
      #th.queue.system == 1 and th.queue.system[1].id == "sys-keep-rb",
      path_name .. " must preserve queue.system"
    )
  end

  queue_on_hold("rb-withdraw")
  assert(thread.withdraw_queue_item(th.id, "follow_up", 1))
  assert_rolled_and_system_intact("withdraw_queue_item")
  assert(thread.stop(th.id))
  helpers.wait_for(function()
    return th.status == "idle"
  end, 3000, "waiting for withdraw hold stop")

  queue_on_hold("rb-stop")
  assert(thread.stop(th.id))
  helpers.wait_for(function()
    return th.status == "idle"
  end, 3000, "waiting for stop rollback")
  assert_rolled_and_system_intact("stop")

  queue_on_hold("rb-interrupt")
  assert(thread.interrupt(th.id, "interrupt replacement turn"))
  assert_rolled_and_system_intact("interrupt")
  helpers.wait_for(function()
    local last = th.messages[#th.messages]
    return (th.status == "idle" or th.status == "unread")
      and last
      and last.text == "echo:interrupt replacement turn"
  end, 4000, "waiting for interrupt replacement completion")

  queue_on_hold("rb-compact")
  local cmp = assert(thread.compact(th.id))
  assert(cmp.compacted == true)
  assert_rolled_and_system_intact("compact")
  helpers.wait_for(function()
    return th.status ~= "running"
  end, 3000, "waiting for compact completion")
end

test("E2E 2b: Dock Batch Dispatch, Dedupe, Reply Fallback, 4-Path Rollback & Lifecycle", function()
  helpers.with_workspace({
    prefix = "e2e-2b",
    repo_name = "ws-review",
    reply_rules = {
      rules = {
        {
          contains = "UNTAGGED_SUMMARY_CHECK",
          reply = "Untagged turn summary fallback body.",
        },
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
    },
  }, function(ctx)
    local comments = require("pide.comments")
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local head_sha = helpers.git(ctx.repo, "rev-parse", "HEAD")

    local st = run_stage("2b/seed-cross-file-and-base-comments", function()
      vim.fn.writefile(
        { "local a = 1", "local b = 200", "local c = 3", "return a + b + c" },
        ctx.repo .. "/app.lua"
      )
      vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
      local app_buf = vim.api.nvim_get_current_buf()
      vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/helper.lua"))
      local helper_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(helper_buf, 0, 1, false, { "local M = { dirty = true }" })
      assert(vim.bo[helper_buf].modified == true)

      local c1 = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        buf = helper_buf,
        start_line = 2,
        end_line = 3,
        text = "Check overflow in double()",
      }))
      local c2 = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "app.lua",
        source_type = "diff",
        side = "base",
        base_ref = "HEAD",
        start_line = 2,
        end_line = 2,
        text = "Why did Base start at b = 2?",
      }))
      local c3 = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        buf = app_buf,
        source_type = "diff",
        side = "modified",
        start_line = 2,
        end_line = 2,
        text = "Verify new b = 200 value",
      }))
      assert(c1.id == "C-1" and c2.id == "C-2" and c3.id == "C-3")

      -- Shift app.lua in memory so send_comments exercises pre-send relocation over dirty [+].
      vim.api.nvim_buf_set_lines(app_buf, 0, 0, false, { "-- header 1", "-- header 2" })
      assert(vim.bo[app_buf].modified == true)

      keys.arm_leader_seq()
      assert(keys.dispatch_key("r"))
      local dock_st = assert(comments.current_dock(), "<leader>ar must open Comment Dock")
      local dock_text = helpers.buf_text(dock_st.buf)
      assert(not dock_text:find("C-1", 1, true))
      assert(not dock_text:find("C-2", 1, true))
      assert(not dock_text:find("C-3", 1, true))
      return { helper_buf = helper_buf, c1 = c1, c2 = c2, c3 = c3, dock_st = dock_st }
    end)

    local th = run_stage("2b/batch-dispatch-presend-relocate", function()
      local target = assert(thread.create({ ws_id = ctx.ws.id, title = "ReviewLoopThread" }))
      local send_res = assert(comments.send_comments({
        ws_id = ctx.ws.id,
        target_thread_id = target.id,
        notify = false,
      }))
      assert(#send_res.comment_ids == 3)
      assert(
        st.c3.anchor == "moved" and st.c3.range.start_line == 4,
        "Modified C-3 must move to L4"
      )
      assert(
        st.c2.anchor == "anchored" and st.c2.range.start_line == 2 and st.c2.base_ref == head_sha,
        "Base C-2 must remain fixed on commit SHA"
      )

      helpers.wait_for(function()
        return st.c1.confirmation == "pending"
          and st.c2.confirmation == "pending"
          and st.c3.confirmation == "pending"
      end, 5000, "waiting for batch [C-1]/[C-2]/[C-3] replies")
      assert(st.c1.messages[2].text:find("helper.lua", 1, true))
      assert(st.c2.messages[2].text:find("Base commit", 1, true))
      assert(st.c3.messages[2].text:find("b = 200", 1, true))
      return target
    end)

    run_stage("2b/followup-round2-no-prior-context", function()
      assert(comments.set_follow_up(st.c2.id, "Please verify edge case 0"))
      assert(st.c2.selected == true)
      assert(comments.send_comments({
        ws_id = ctx.ws.id,
        target_thread_id = th.id,
        notify = false,
      }))
      helpers.wait_for(function()
        return #st.c2.messages == 4 and st.c2.confirmation == "pending"
      end, 5000, "waiting for follow-up round 2 reply")
      assert(not th.messages[3].text:find("Prior context:", 1, true))
      assert(st.c2.messages[4].text:find("edge case 0", 1, true))
    end)

    run_stage("2b/queue-dedupe-and-stop-rollback", function()
      local c_dedupe = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "helper.lua",
        start_line = 2,
        end_line = 2,
        text = "Dedupe check draft",
      }))
      local expected_key = comments.protocol.build_dedupe_key(th.id, { c_dedupe })
      assert(thread.send(th.id, "HOLD:dedupe-check"))
      local first_q = assert(comments.send_comments({
        ws_id = ctx.ws.id,
        comment_ids = { c_dedupe.id },
        target_thread_id = th.id,
        notify = false,
      }))
      assert(first_q.queued == true and first_q.dedupe_key == expected_key)
      local dup_q, dup_err = comments.send_comments({
        ws_id = ctx.ws.id,
        comment_ids = { c_dedupe.id },
        target_thread_id = th.id,
        notify = false,
      })
      assert(dup_q == nil and dup_err == "duplicate_queue_item")
      assert(thread.stop(th.id))
      helpers.wait_for(function()
        return th.status == "idle" and c_dedupe.persisted == "draft"
      end, 3000, "waiting for dedupe probe stop rollback")
      assert(comments.dismiss(c_dedupe.id, ctx.ws.id))
    end)

    run_stage("2b/untagged-reply-fallback", function()
      local c_untagged = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "helper.lua",
        start_line = 3,
        end_line = 3,
        text = "UNTAGGED_SUMMARY_CHECK verify fallback",
      }))
      assert(comments.send_comments({
        ws_id = ctx.ws.id,
        comment_ids = { c_untagged.id },
        target_thread_id = th.id,
        notify = false,
      }))
      helpers.wait_for(function()
        return c_untagged.confirmation == "pending" and #c_untagged.messages == 2
      end, 5000, "waiting for untagged Turn-summary fallback reply")
      local fb_reply = c_untagged.messages[2].text
      assert(fb_reply:find("Untagged turn summary fallback body.", 1, true))
      assert(fb_reply:find("[" .. th.title .. "]", 1, true))
      assert(comments.dismiss(c_untagged.id, ctx.ws.id))
    end)

    run_stage("2b/dock-resolve-reopen-dismiss", function()
      vim.api.nvim_set_current_win(st.dock_st.win)
      feed("j")
      assert(st.dock_st.entries[st.dock_st.selected_idx].id == st.c2.id)
      feed("r")
      assert(st.c2.confirmation == "resolved" and comments.is_sendable(st.c2) == false)
      local blocked_res, blocked_err = comments.send_comments({
        ws_id = ctx.ws.id,
        comment_ids = { st.c2.id },
        target_thread_id = th.id,
        notify = false,
      })
      assert(blocked_res == nil and blocked_err == "no sendable comments")

      feed("R")
      assert(st.c2.confirmation == "pending")

      local thread_msgs_before_dismiss = #th.messages
      feed("kd")
      assert(st.c1.persisted == "dismissed")
      assert(#comments.get_anchor_extmarks(st.helper_buf) == 0, "Dismissed must clear extmarks")
      assert(
        #th.messages == thread_msgs_before_dismiss,
        "Dismissed must preserve Thread message history"
      )
      assert(not helpers.buf_text(st.dock_st.buf):find("helper.lua", 1, true))
      assert(vim.bo[st.helper_buf].modified == true)
    end)

    run_stage("2b/four-path-rollback", function()
      assert_four_path_rollback(ctx, th)
      assert(ui.active_ws_id() == ctx.ws.id)
    end)
  end)
end)

local function capture_immutability_snapshot(threads, repos)
  local thread_snaps = {}
  for _, th in ipairs(threads) do
    table.insert(thread_snaps, {
      th = th,
      messages = vim.deepcopy(th.messages),
      session_file = th.session_file,
      jsonl = helpers.read_file(th.session_file),
    })
  end

  local repo_snaps = {}
  for _, root in ipairs(repos) do
    table.insert(repo_snaps, {
      root = root,
      head = helpers.git(root, "rev-parse", "HEAD"),
      status = helpers.git(root, "status", "--porcelain"),
      app = helpers.read_file(root .. "/app.lua"),
    })
  end

  return { threads = thread_snaps, repos = repo_snaps }
end

local function assert_immutability_preserved(snapshot)
  for _, item in ipairs(snapshot.threads) do
    assert(vim.deep_equal(item.th.messages, item.messages))
    assert(helpers.read_file(item.session_file) == item.jsonl)
  end
  for _, repo in ipairs(snapshot.repos) do
    assert(helpers.git(repo.root, "rev-parse", "HEAD") == repo.head)
    assert(helpers.git(repo.root, "status", "--porcelain") == repo.status)
    assert(helpers.read_file(repo.root .. "/app.lua") == repo.app)
  end
end

test("E2E 3a: Materialized Fork, Thread Tree <leader>at & Keyboard <leader>am Wizard", function()
  helpers.with_workspace({ prefix = "e2e-3a", repo_name = "proj-a" }, function(ctx)
    local keys = require("pide.keys")
    local merge = require("pide.merge")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local root_th, fork_th, code_buf = run_stage("3a/root-and-materialized-fork", function()
      vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
      local cbuf = vim.api.nvim_get_current_buf()
      vim.api.nvim_win_set_cursor(0, { 2, 0 })

      local root = assert(ui.open_thread())
      assert(thread.send(root.id, "Investigate auth tokens"))
      wait_idle(root, 2, "waiting for root turn 1")
      assert(thread.send(root.id, "Review token expiry rules"))
      wait_idle(root, 4, "waiting for root turn 2")

      local forked = assert(thread.fork(root.id, { title = "AuthFork" }))
      assert(forked.parent_id == root.id)
      assert(forked.fork_entry_id == root.leaf_entry_id)
      assert(forked.origin == "fork")
      assert(forked.session_file ~= root.session_file)
      assert(thread.send(forked.id, "Prototype JWT signing"))
      wait_idle(forked, 6, "waiting for fork divergent turn")
      return root, forked, cbuf
    end)

    run_stage("3a/thread-tree-navigation-and-guards", function()
      assert(ui.open_thread(root_th.id))
      keys.arm_leader_seq()
      assert(keys.dispatch_key("t"))
      local tree_st = assert(ui.current_thread_tree(), "<leader>at must open Thread Tree")
      assert(helpers.buf_text(tree_st.frame.buf):find("★", 1, true), "Thread Tree must show ★")

      local s_map = vim.api.nvim_buf_call(tree_st.frame.buf, function()
        return vim.fn.maparg("s", "n", false, true)
      end)
      assert(next(s_map) == nil, "Thread Tree must not bind `s` in Phase 1")

      feed("p")
      assert(
        helpers.buf_text(tree_st.frame.buf):find("[preview]", 1, true),
        "`p` must toggle preview"
      )

      local hist_row = nil
      for row, node in pairs(tree_st.nodes_by_row) do
        if node.kind == "history" then
          hist_row = row
          break
        end
      end
      assert(hist_row ~= nil, "expected historical entry nodes under current Thread")
      vim.api.nvim_win_set_cursor(tree_st.frame.win, { hist_row, 0 })
      local count_before_refusal = #thread.list(ctx.ws.id)
      feed("f")
      assert(
        #thread.list(ctx.ws.id) == count_before_refusal,
        "non-current historical node Fork must be refused"
      )

      feed("q")
      assert(ui.current_thread_tree() == nil and ui.view_stack_depth() == 0)
      assert(ui.active_thread_id() == root_th.id)
    end)

    local snapshot = capture_immutability_snapshot({ root_th, fork_th }, { ctx.repo })

    run_stage("3a/merge-wizard-cancel-restores-code", function()
      assert(ui.activate_tab(1))
      assert(vim.api.nvim_get_current_buf() == code_buf)
      vim.api.nvim_win_set_cursor(0, { 2, 0 })

      keys.arm_leader_seq()
      assert(keys.dispatch_key("m"))
      local wiz_cancel = assert(merge.current_wizard(), "<leader>am must open pide://merge")
      assert(wiz_cancel.step == 1)
      assert(vim.api.nvim_buf_get_name(wiz_cancel.frame.buf):find("pide://merge", 1, true) ~= nil)
      assert(vim.wo[wiz_cancel.frame.win].winfixbuf == true)
      feed("q")
      assert(merge.current_wizard() == nil and ui.view_stack_depth() == 0)
      assert(vim.api.nvim_get_current_buf() == code_buf and vim.api.nvim_win_get_cursor(0)[1] == 2)
    end)

    run_stage("3a/merge-wizard-keyboard-create", function()
      keys.arm_leader_seq()
      assert(keys.dispatch_key("m"))
      local wiz = assert(merge.current_wizard(), "<leader>am must reopen pide://merge")
      assert(wiz.step == 1)
      feed("<Space>j<Space><CR>")
      assert(wiz.step == 2 and wiz.target_mode == "auto")
      feed("<CR>")
      assert(wiz.step == 3 and merge.has_required_sections(wiz.summary_text))
      feed("<CR>")

      assert(merge.current_wizard() == nil and ui.view_stack_depth() == 0)
      local created = assert(wiz.created_thread, "Step 3 <CR> must create merged Thread")
      assert(created.ws_id == ctx.ws.id and created.origin == "merge")
      assert(created.strategy == "handoff" and created.fork_entry_id == nil)
      assert(created.status == "idle" and #created.messages == 0)
      assert(ui.active_thread_id() == created.id)
      assert_immutability_preserved(snapshot)
    end)
  end)
end)

test(
  "E2E 3b: Cross-Workspace & Managed Merge, First-Turn Handoff Injection & Source Immutability",
  function()
    helpers.with_workspace({ prefix = "e2e-3b", repo_name = "proj-a" }, function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local ui = require("pide.ui")
      local workspace = require("pide.workspace")

      local wt_base = ctx.run_dir .. "/worktrees"

      local seed = run_stage("3b/seed-cross-workspace-sources", function()
        local root_th = assert(ui.open_thread())
        assert(thread.send(root_th.id, "Investigate auth tokens"))
        wait_idle(root_th, 2, "waiting for 3b root turn")

        local fork_th = assert(thread.fork(root_th.id, { title = "AuthFork" }))
        assert(thread.send(fork_th.id, "Prototype JWT signing"))
        wait_idle(fork_th, 4, "waiting for 3b fork turn")

        local ws_managed = assert(workspace.create_managed({
          source_root = ctx.repo,
          name = "cache-spike",
          branch = "feat/cache-spike",
          worktree_base = wt_base,
          silent = true,
        }))
        assert(workspace.switch(ws_managed.id))
        local ws2_th = assert(thread.create({ ws_id = ws_managed.id, title = "CacheSpike" }))
        assert(thread.send(ws2_th.id, "Evaluate Redis TTL cache"))
        wait_idle(ws2_th, 2, "waiting for managed workspace thread turn")

        local snapshot = capture_immutability_snapshot(
          { root_th, fork_th, ws2_th },
          { ctx.repo, ws_managed.root }
        )
        return {
          root_th = root_th,
          fork_th = fork_th,
          ws_managed = ws_managed,
          ws2_th = ws2_th,
          snapshot = snapshot,
        }
      end)

      run_stage("3b/template-fallback-merge", function()
        local fb_child, fb_err, fb_meta = merge.merge_threads({
          source_ids = { seed.root_th.id, seed.fork_th.id },
          summary_command = { "/nonexistent-pide-binary-e2e" },
          silent = true,
          open_tab = false,
        })
        assert(fb_child ~= nil and fb_err == nil, tostring(fb_err))
        assert(fb_meta.summary.source == "template" and fb_meta.summary.fallback == true)
        assert(merge.has_required_sections(fb_meta.summary.text))
      end)

      run_stage("3b/cross-workspace-existing-target", function()
        local cross_child, cross_err = merge.merge_threads({
          source_ids = { seed.root_th.id, seed.ws2_th.id },
          target_ws_id = seed.ws_managed.id,
          silent = true,
        })
        assert(cross_child ~= nil and cross_err == nil, tostring(cross_err))
        assert(cross_child.ws_id == seed.ws_managed.id and cross_child.status == "idle")
        assert(#cross_child.messages == 0 and cross_child.handoff_injected == false)
      end)

      local new_child = run_stage("3b/cross-workspace-new-managed-target", function()
        local child, new_err, new_meta = merge.merge_threads({
          source_ids = { seed.root_th.id, seed.ws2_th.id },
          create_managed = {
            name = "merged-impl",
            base_ref = "HEAD",
            worktree_base = wt_base,
            silent = true,
          },
          silent = true,
        })
        assert(child ~= nil and new_err == nil, tostring(new_err))
        local ws_new = assert(new_meta.target_workspace)
        assert(ws_new.kind == "managed" and ws_new.project_id == ctx.ws.project_id)
        assert(child.ws_id == ws_new.id and child.status == "idle")
        assert(#child.messages == 0 and child.handoff_injected == false)
        return child
      end)

      run_stage("3b/handoff-inject-once-and-post-fork", function()
        assert(thread.send(new_child.id, "Implement unified auth + cache"))
        wait_idle(new_child, 2, "waiting for merged first turn")
        assert(new_child.handoff_injected == true)
        assert(new_child.messages[1].text:find("## Shared Goal", 1, true))
        assert(new_child.messages[1].text:find("\n---\n", 1, true))
        assert(new_child.messages[1].text:find("Implement unified auth + cache", 1, true))

        assert(thread.send(new_child.id, "Write regression test"))
        wait_idle(new_child, 4, "waiting for merged second turn")
        assert(new_child.messages[3].text == "Write regression test")
        assert(not new_child.messages[3].text:find("## Shared Goal", 1, true))

        local post_fork = assert(thread.fork(new_child.id, { title = "PostMergeFork" }))
        assert(post_fork.parent_id == new_child.id and post_fork.origin == "fork")
        assert(post_fork.handoff_injected == true)
        assert(post_fork.session_file ~= new_child.session_file)
      end)

      run_stage("3b/source-immutability-preserved", function()
        assert_immutability_preserved(seed.snapshot)
      end)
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

print(string.format("phase 1 E2E tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
