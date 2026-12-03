local pide = require("pide")
local util = require("pide.util")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local REPO_FILES = {
  ["app.lua"] = { "local a = 1", "local b = 2", "return a + b" },
  ["other.lua"] = { "local x = 10", "return x" },
}

local function with_workspace(prefix, fn)
  local orig_cwd, orig_leader = vim.fn.getcwd(), vim.g.mapleader
  local orig_showtabline, orig_tabline = vim.o.showtabline, vim.o.tabline
  local orig_cols, orig_diffopt = vim.o.columns, vim.o.diffopt
  local orig_num, orig_rnu = vim.wo[0].number, vim.wo[0].relativenumber
  local orig_cul, orig_wrap = vim.wo[0].cursorline, vim.wo[0].wrap
  local run_dir = nil

  local ok, err = pcall(function()
    run_dir = helpers.make_temp_dir(prefix)
    local repo = helpers.make_git_repo(run_dir .. "/repo", { files = REPO_FILES })
    pide.setup({ agent = { command = { "python3", "-u", helpers.MOCK_PI } } })
    local ws = assert(require("pide.workspace").open_default(repo, { silent = true }))
    fn(ws, repo, run_dir)
  end)

  local errs = {}
  local function cleanup(label, step)
    local s_ok, s_err = pcall(step)
    if not s_ok then
      table.insert(errs, label .. ": " .. tostring(s_err))
    end
  end

  -- Reset modules before restoring mapleader so keys.reset() unbinds the active prefix.
  cleanup("reset_all_modules", helpers.reset_all_modules)
  cleanup("restore_options", function()
    vim.cmd("stopinsert")
    vim.g.mapleader = orig_leader
    vim.o.showtabline, vim.o.tabline = orig_showtabline, orig_tabline
    vim.o.columns, vim.o.diffopt = orig_cols, orig_diffopt
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_is_valid(win) then
        if vim.api.nvim_win_get_config(win).relative ~= "" then
          vim.api.nvim_win_close(win, true)
        else
          vim.wo[win].winfixbuf = false
        end
      end
    end
  end)
  cleanup("cleanup_nvim", function()
    helpers.cleanup_nvim(orig_cwd)
    local cur_buf = vim.api.nvim_get_current_buf()
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if b ~= cur_buf and vim.api.nvim_buf_is_valid(b) then
        vim.api.nvim_buf_delete(b, { force = true })
      end
    end
    util.clear_panel_window_opts(0)
    vim.wo[0].number, vim.wo[0].relativenumber = orig_num, orig_rnu
    vim.wo[0].cursorline, vim.wo[0].wrap = orig_cul, orig_wrap
  end)
  cleanup("delete_temp_dir", function()
    if run_dir then
      assert(vim.fn.delete(run_dir, "rf") == 0, "failed to delete temp dir: " .. run_dir)
    end
  end)

  if not ok then
    if #errs > 0 then
      error(tostring(err) .. "\ncleanup: " .. table.concat(errs, "; "), 0)
    end
    error(err, 0)
  end
  assert(#errs == 0, "cleanup failed: " .. table.concat(errs, "; "))
end

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test("send_keys enforces ADR-0004 contract, rejects banned keys, and parses :PideSend", function()
  local send_keys = require("pide.send_keys")
  assert(vim.fn.exists(":PideSend") == 2, ":PideSend command must be registered")
  assert(vim.fn.exists(":PideTabNext") == 2, ":PideTabNext command must be registered")
  assert(vim.fn.exists(":PideTabPrev") == 2, ":PideTabPrev command must be registered")
  assert(vim.fn.exists(":PideTab") == 2, ":PideTab command must be registered")

  local resolved = assert(send_keys.resolve({
    send_key = "<C-CR>",
    composer_send_fallback = false,
  }))
  assert(resolved.send_key == "<C-CR>" and resolved.fallback_key == "<C-x><CR>")

  local hint = send_keys.format_hint(resolved)
  assert(not hint:find("<C-CR>", 1, true), "hint must not claim Ctrl+Enter capability")
  assert(hint:find("<C-x><CR>", 1, true) and hint:find(":PideSend", 1, true))

  local ctrl_fallback_hint =
    send_keys.format_hint({ send_key = "<C-kEnter>", fallback_key = "<C-CR>" })
  assert(ctrl_fallback_hint == ":PideSend", "Ctrl+Enter/kEnter must never appear in hint")

  local custom = assert(send_keys.resolve({ send_key = "<M-CR>" }))
  assert(send_keys.format_hint(custom):find("<M-CR>", 1, true))

  local bad_empty, empty_err = send_keys.resolve({ send_key = "" })
  assert(bad_empty == nil and empty_err:find("invalid", 1, true))
  local bad_false, false_err = send_keys.resolve({ send_key = false })
  assert(bad_false == nil and false_err:find("invalid", 1, true))

  local bad_cmd, cmd_err = send_keys.resolve({ send_key = "<D-CR>" })
  assert(bad_cmd == nil and cmd_err:find("banned", 1, true))

  local bad_xoff, xoff_err = send_keys.resolve({ send_key = "<C-s>" })
  assert(bad_xoff == nil and xoff_err:find("banned", 1, true))

  local p1 = send_keys.parse_command_args("--steer focus on tests", false)
  assert(p1.mode == "steer" and p1.text == "focus on tests")
  local p2 = send_keys.parse_command_args("--interrupt stop and fix", false)
  assert(p2.mode == "interrupt" and p2.text == "stop and fix")
  local p3 = send_keys.parse_command_args("urgent fix", true)
  assert(p3.mode == "interrupt" and p3.text == "urgent fix")
end)

test(
  "open_thread creates dual listed scratch buffers with winfixbuf and tab switching keeps state",
  function()
    with_workspace("tv-dual", function(ws, repo)
      local buffers = require("pide.buffers")
      local tabline = require("pide.tabline")
      local thread = require("pide.thread")
      local views = require("pide.views")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local code_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_win_set_cursor(0, { 2, 0 })
      vim.api.nvim_buf_set_lines(code_buf, 0, 1, false, { "local a = 99" })
      assert(vim.bo[code_buf].modified == true)

      local closed_overlays = 0
      tabline.on_before_switch(function()
        closed_overlays = closed_overlays + 1
      end)

      local th = assert(tabline.open_thread())
      local bufs = assert(buffers.get_buffers(th.id))
      assert(bufs.tbuf and vim.api.nvim_buf_is_valid(bufs.tbuf))
      assert(bufs.cbuf and vim.api.nvim_buf_is_valid(bufs.cbuf))
      assert(vim.bo[bufs.tbuf].buftype == "nofile" and vim.bo[bufs.tbuf].bufhidden == "hide")
      assert(vim.bo[bufs.tbuf].buflisted == true and vim.bo[bufs.tbuf].modifiable == false)
      assert(vim.bo[bufs.cbuf].buftype == "nofile" and vim.bo[bufs.cbuf].modifiable == true)
      assert(vim.api.nvim_buf_get_name(bufs.tbuf):find("pide://thread/" .. th.id, 1, true))
      assert(vim.api.nvim_buf_get_name(bufs.cbuf):find("pide://composer/" .. th.id, 1, true))

      local layout = views.current_thread_windows()
      assert(layout and vim.wo[layout.twin].winfixbuf == true)
      assert(vim.wo[layout.cwin].winfixbuf == true and vim.wo[layout.cwin].winfixheight == true)
      assert(vim.wo[layout.twin].number == true and vim.wo[layout.twin].cursorline == true)

      -- Closing transcript while composer stays open must recover dual layout cleanly.
      vim.api.nvim_win_close(layout.twin, true)
      assert(tabline.open_thread(th.id))
      layout = assert(views.current_thread_windows())
      assert(layout.twin ~= layout.cwin and vim.wo[layout.twin].winfixheight == false)
      assert(vim.api.nvim_win_get_buf(layout.twin) == bufs.tbuf)
      assert(vim.api.nvim_win_get_buf(layout.cwin) == bufs.cbuf)

      -- winfixbuf prevents :bnext from hijacking the Thread transcript window.
      local ok_bnext = pcall(vim.cmd, "bnext")
      assert(not ok_bnext and vim.api.nvim_win_get_buf(layout.twin) == bufs.tbuf)

      assert(
        vim.fn.maparg("q", "n", false, true).rhs == nil
          and vim.fn.maparg("q", "n", false, true).callback == nil
      )
      local cr_map = vim.api.nvim_buf_call(bufs.cbuf, function()
        return vim.fn.maparg("<CR>", "i", false, true)
      end)
      assert(next(cr_map) == nil, "insert <CR> in composer must remain native newline")

      local tabs_before = #tabline.list_tabs(ws.id)
      local th_again = assert(tabline.open_thread())
      assert(th_again.id == th.id and #tabline.list_tabs(ws.id) == tabs_before)
      assert(tabline.active_ws_id() == ws.id)

      buffers.set_composer_text(th.id, "multi\nline draft")
      local renders_before = buffers.get_stats(th.id).full_renders
      assert(tabline.activate_tab(1))
      assert(closed_overlays >= 1)
      assert(vim.api.nvim_get_current_buf() == code_buf)
      assert(vim.wo[0].winfixheight == false)
      assert(vim.bo[code_buf].modified == true)
      assert(vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1] == "local a = 99")
      assert(vim.api.nvim_win_get_cursor(0)[1] == 2)

      assert(tabline.activate_tab(2))
      assert(buffers.composer_text(th.id) == "multi\nline draft")
      assert(
        buffers.get_stats(th.id).full_renders == renders_before,
        "tab switch must not re-render"
      )

      local th2 = assert(thread.create({ ws_id = ws.id, title = "Second 100%" }))
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Tab>", true, false, true), "x", false)
      assert(views.active_thread_id() == th2.id)
      assert(tabline.render():find("100%%", 1, true), "tabline must escape % in titles")

      -- Unrelated floats (LSP hover/etc.) survive activate_tab while pide overlays close.
      local ext_buf = vim.api.nvim_create_buf(false, true)
      local ext_win = vim.api.nvim_open_win(
        ext_buf,
        false,
        { relative = "editor", row = 1, col = 1, width = 10, height = 2 }
      )
      local pide_buf = vim.api.nvim_create_buf(false, true)
      local pide_win = vim.api.nvim_open_win(
        pide_buf,
        false,
        { relative = "editor", row = 4, col = 1, width = 10, height = 2 }
      )
      vim.w[pide_win].pide_overlay = true

      -- Switching to a file tab preserves active_thread_id so open_thread() resumes th2.
      vim.cmd("PideTab 1")
      assert(not vim.api.nvim_win_is_valid(pide_win), "pide overlay must close on tab switch")
      assert(vim.api.nvim_win_is_valid(ext_win), "non-pide floating windows must stay open")
      pcall(vim.api.nvim_win_close, ext_win, true)
      pcall(vim.api.nvim_buf_delete, ext_buf, { force = true })
      pcall(vim.api.nvim_buf_delete, pide_buf, { force = true })
      assert(vim.api.nvim_get_current_buf() == code_buf)
      assert(views.active_thread_id() == th2.id)
      local resumed = assert(tabline.open_thread())
      assert(resumed.id == th2.id, "open_thread must resume previously active thread")

      local diff_opened = false
      local diff_idx = assert(tabline.register_diff_tab({
        id = "review",
        label = "Diff Review",
        open = function()
          diff_opened = true
        end,
      }))
      assert(tabline.activate_tab(diff_idx))
      assert(diff_opened == true)

      vim.cmd("PideTab 1")
      assert(vim.api.nvim_get_current_buf() == code_buf)
      vim.cmd("PideTabNext")
      assert(views.active_thread_id() == th.id)

      local rendered_tabline = tabline.render()
      assert(rendered_tabline:find("app.lua", 1, true))
      assert(rendered_tabline:find("Diff Review", 1, true))
      assert(rendered_tabline:find(ws.branch, 1, true))
    end)
  end
)

test("multi-Tabpage Workspaces isolate Thread windows without hijacking Tabpage 1", function()
  with_workspace("tv-multitab", function(ws1, _, run_dir)
    local buffers = require("pide.buffers")
    local tabline = require("pide.tabline")
    local views = require("pide.views")
    local workspace = require("pide.workspace")

    local th1 = assert(tabline.open_thread())
    local bufs1 = assert(buffers.get_buffers(th1.id))
    local tab1 = vim.api.nvim_get_current_tabpage()
    local layout1 = assert(views.current_thread_windows())

    local ws2 = assert(workspace.create_managed({
      source_root = ws1.root,
      name = "ws-two",
      branch = "feat/ws-two",
      worktree_base = run_dir .. "/worktrees",
      silent = true,
    }))
    assert(workspace.switch(ws2.id))
    local tab2 = vim.api.nvim_get_current_tabpage()
    assert(tab2 ~= tab1)

    local th2 = assert(tabline.open_thread())
    local bufs2 = assert(buffers.get_buffers(th2.id))
    assert(vim.api.nvim_get_current_tabpage() == tab2, "must stay on Tabpage 2")
    local layout2 = assert(views.current_thread_windows())
    assert(layout2.twin ~= layout1.twin and layout2.cwin ~= layout1.cwin)
    assert(vim.api.nvim_win_get_buf(layout1.twin) == bufs1.tbuf)
    assert(vim.api.nvim_win_get_buf(layout2.twin) == bufs2.tbuf)
    assert(tabline.active_ws_id() == ws2.id)
    assert(tabline.render():find("[2/2]", 1, true))
  end)
end)

test(
  ":PideSend dispatches, interrupt preserves rolled-back draft, and citation jump works",
  function()
    with_workspace("tv-send-jump", function(_, repo)
      local buffers = require("pide.buffers")
      local citations = require("pide.citations")
      local tabline = require("pide.tabline")
      local thread = require("pide.thread")

      vim.fn.writefile({ "all:", "\techo ok" }, repo .. "/Makefile")
      local p_ext, l_ext = citations.extract("see Makefile:2 and other.lua:1", 5, repo)
      assert(p_ext == "Makefile" and l_ext == 2, "must match extensionless file under cursor")
      local p_second, l_second = citations.extract("see Makefile:2 and other.lua:1", 22, repo)
      assert(p_second == "other.lua" and l_second == 1, "must prefer citation under cursor col")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local dirty_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(dirty_buf, 0, 1, false, { "dirty edit" })
      assert(vim.bo[dirty_buf].modified == true)

      local th = assert(tabline.open_thread())
      local renders_before_send = buffers.get_stats(th.id).full_renders
      buffers.set_composer_text(th.id, "check other.lua:2")
      vim.cmd("PideSend")
      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000)
      assert(buffers.composer_text(th.id) == "", "composer should clear after successful send")
      assert(#th.messages == 2 and th.messages[2].text == "echo:check other.lua:2")
      assert(
        buffers.get_stats(th.id).full_renders == renders_before_send + 1,
        "turn completion must trigger exactly one full re-render"
      )

      -- Jumping citation from Thread opens clean code split with no leaked winbar.
      local twin = assert(require("pide.views").current_thread_windows()).twin
      vim.api.nvim_set_current_win(twin)
      local tbuf = assert(buffers.get_buffers(th.id)).tbuf
      local tlines = vim.api.nvim_buf_get_lines(tbuf, 0, -1, false)
      local cite_row = nil
      for i, line in ipairs(tlines) do
        if line:find("other.lua:2", 1, true) then
          cite_row = i
          break
        end
      end
      assert(cite_row ~= nil, "transcript must contain cited file:line")
      vim.api.nvim_win_set_cursor(twin, { cite_row, 0 })
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
      assert(vim.api.nvim_buf_get_name(0):find("other.lua", 1, true))
      assert(vim.wo[0].winbar == "", "citation split must not inherit Thread winbar")
      assert(vim.wo[0].winfixheight == false)
      assert(tabline.activate_tab(1))
      assert(require("pide.views").current_thread_windows() == nil, "file tab must release Thread")

      -- Inline :PideSend works from a file buffer using persisted active_thread_id.
      vim.cmd("PideSend ping from file")
      helpers.wait_for(function()
        return th.status == "unread" and #th.messages >= 4
      end, 3000)
      assert(tabline.open_thread(th.id))

      -- Interrupt rolls queued items back into composer_draft and syncs cbuf immediately.
      assert(thread.send(th.id, "HOLD:2"))
      assert(thread.send(th.id, "queued followup"))
      buffers.set_composer_text(th.id, "urgent interrupt")
      vim.cmd("PideSend!")
      assert(
        buffers.composer_text(th.id) == "queued followup",
        "interrupt must sync rolled-back queue items into composer buffer"
      )
      helpers.wait_for(function()
        local last = th.messages[#th.messages]
        return th.status == "idle" and last and last.text == "echo:urgent interrupt"
      end, 3000)

      assert(tabline.activate_tab(1))
      assert(vim.api.nvim_get_current_buf() == dirty_buf)
      local jumped = assert(require("pide.buffer_guard").open_file_safely(repo .. "/other.lua", 2))
      assert(jumped.buf ~= dirty_buf)
      assert(vim.api.nvim_buf_get_lines(dirty_buf, 0, 1, false)[1] == "dirty edit")
      assert(vim.bo[dirty_buf].modified == true)
      assert(vim.api.nvim_win_get_cursor(jumped.win)[1] == 2)
      assert(thread.get(th.id) ~= nil)
    end)
  end
)

test(
  "long transcript uses 500-line lazy load, prepend, throttled tail writes, and 2000-line TS stop",
  function()
    with_workspace("tv-perf", function(ws)
      local buffers = require("pide.buffers")
      local thread = require("pide.thread")
      local tabline = require("pide.tabline")
      local transcript_format = require("pide.transcript_format")

      local ev_lines = transcript_format.format_message({
        role = "toolResult",
        tool_name = "edit",
        text = "ok",
        details = {
          files = { { status = "M", path = "app.lua" } },
          diff_summary = "1 file changed, 2 insertions(+)",
        },
      })
      local ev_joined = table.concat(ev_lines, "\n")
      assert(ev_joined:find("M app.lua", 1, true) and ev_joined:find("1 file changed", 1, true))

      local big_lines = {}
      for i = 1, 2600 do
        table.insert(big_lines, string.format("evidence line %d", i))
      end
      local th = assert(thread.create({
        ws_id = ws.id,
        title = "Perf",
        messages = { { role = "assistant", text = table.concat(big_lines, "\n") } },
      }))
      assert(tabline.open_thread(th.id))
      local tbuf = assert(buffers.get_buffers(th.id)).tbuf

      local loaded_count = vim.api.nvim_buf_line_count(tbuf)
      assert(loaded_count == 500, "initial lazy load must cap at 500 lines, got " .. loaded_count)
      assert(buffers.get_stats(th.id).ts_degraded == false)

      local twin = require("pide.views").current_thread_windows().twin
      vim.api.nvim_set_current_win(twin)
      assert(
        vim.api.nvim_win_get_cursor(twin)[1] == 500,
        "lazy-loaded transcript must start at latest line so initial move does not auto-prepend"
      )
      vim.api.nvim_win_set_cursor(twin, { 1, 0 })
      local line_before = vim.api.nvim_buf_get_lines(tbuf, 0, 1, false)[1]
      local view_before = vim.api.nvim_win_call(twin, vim.fn.winsaveview)
      local prepended = buffers.prepend_history(th.id, 500)
      assert(prepended == 500)
      local view_after = vim.api.nvim_win_call(twin, vim.fn.winsaveview)
      assert(
        view_after.topline == view_before.topline + 500,
        "prepend must shift topline to prevent viewport jump"
      )
      assert(
        vim.api.nvim_buf_get_lines(tbuf, view_after.lnum - 1, view_after.lnum, false)[1]
          == line_before,
        "prepend must keep cursor anchored on the same logical line"
      )

      while vim.api.nvim_buf_line_count(tbuf) <= 2000 do
        if buffers.prepend_history(th.id, 500) == 0 then
          break
        end
      end
      assert(vim.api.nvim_buf_line_count(tbuf) > 2000)
      assert(buffers.get_stats(th.id).ts_degraded == true)
      assert(vim.wo[twin].foldenable == false)
      assert(
        vim.wo[twin].winbar:find("[TS off >2k]", 1, true),
        "winbar must refresh immediately on >2000-line TS degradation"
      )

      -- Switching away from a >500-line Thread and back must preserve row and composer focus.
      local app_buf = vim.fn.bufadd(ws.root .. "/app.lua")
      vim.fn.bufload(app_buf)
      local app_tab_idx = tabline.register_file_tab(ws.id, app_buf)
      assert(tabline.open_thread(th.id))
      local layout_perf = assert(require("pide.views").current_thread_windows())
      vim.api.nvim_win_set_cursor(layout_perf.twin, { 120, 0 })
      vim.api.nvim_set_current_win(layout_perf.cwin)
      assert(tabline.activate_tab(app_tab_idx))
      assert(vim.api.nvim_get_current_buf() == app_buf)
      assert(vim.wo[0].foldenable == true, "returning to file from >2k thread must restore folding")
      assert(tabline.open_thread(th.id))
      local restored_layout = assert(require("pide.views").current_thread_windows())
      assert(
        vim.api.nvim_win_get_cursor(restored_layout.twin)[1] == 120,
        "Thread transcript cursor row must survive Thread -> File -> Thread switch"
      )
      assert(
        vim.api.nvim_get_current_win() == restored_layout.cwin,
        "Composer focus must survive Thread -> File -> Thread switch"
      )

      -- Citation split from a >2k degraded Thread must not inherit foldenable=false.
      local split_res =
        assert(require("pide.buffer_guard").open_file_safely(ws.root .. "/other.lua", 1))
      assert(vim.wo[split_res.win].foldenable == true, "citation split must restore foldenable")
      assert(vim.wo[split_res.win].winbar == "")

      -- Switching to a non-degraded Thread restores window foldenable.
      assert(tabline.open_thread(th.id))
      twin = assert(require("pide.views").current_thread_windows()).twin
      local short_th = assert(thread.create({
        ws_id = ws.id,
        title = "Short",
        messages = { { role = "assistant", text = "short" } },
      }))
      assert(tabline.open_thread(short_th.id))
      assert(vim.wo[twin].foldenable == true, "foldenable must restore on non-degraded thread")
      assert(tabline.open_thread(th.id))
      assert(vim.wo[twin].foldenable == false, "foldenable must disable again on >2k thread")

      local full_before = buffers.get_stats(th.id).full_renders
      local tail_before = buffers.get_stats(th.id).tail_updates
      for i = 1, 20 do
        buffers.append_stream_delta(th.id, "text_delta", string.format("chunk%d ", i))
      end
      helpers.wait_for(function()
        return buffers.get_stats(th.id).tail_updates > tail_before
      end, 300)
      local stats = buffers.get_stats(th.id)
      assert(stats.full_renders == full_before, "streaming must never trigger full re-render")
      assert(stats.tail_updates < tail_before + 20, "rapid chunks must coalesce via throttle timer")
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

print(string.format("thread view tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
