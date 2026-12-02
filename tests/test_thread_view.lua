local pide = require("pide")
local util = require("pide.util")

local uv = vim.uv
local TEST_REPO_ROOT = vim.fn.getcwd()
local MOCK_PI = TEST_REPO_ROOT .. "/tests/mock_pi.py"

local function make_temp_dir(prefix)
  local dir = string.format("%s-%s", vim.fn.tempname(), prefix or "view")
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
  vim.fn.writefile({ "local a = 1", "local b = 2", "return a + b" }, dir .. "/app.lua")
  vim.fn.writefile({ "local x = 10", "return x" }, dir .. "/other.lua")
  git(dir, "add", "app.lua", "other.lua")
  git(dir, "commit", "-m", "init")
  return dir
end

local function with_workspace(prefix, fn)
  local workspace = require("pide.workspace")
  local storage = require("pide.storage")
  local agent = require("pide.agent")
  local thread = require("pide.thread")
  local buffer_guard = require("pide.buffer_guard")
  local buffers = require("pide.buffers")
  local tabline = require("pide.tabline")
  local views = require("pide.views")
  local orig_cwd = vim.fn.getcwd()
  local repo = make_git_repo(prefix)

  pide.setup({
    agent = { command = { "python3", "-u", MOCK_PI } },
  })
  local ok, err = pcall(function()
    local ws = assert(workspace.open_default(repo, { silent = true }))
    fn(ws, repo)
  end)

  views.reset()
  tabline.reset()
  buffers.reset()
  thread.reset()
  agent.stop_all({ grace_ms = 50, term_ms = 100 })
  workspace.reset()
  storage.close_all()
  buffer_guard.reset()
  vim.cmd("silent! tabonly!")
  vim.cmd("silent! only!")
  vim.cmd("silent! enew!")
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b) ~= "" then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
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

  local custom = assert(send_keys.resolve({ send_key = "<M-CR>" }))
  assert(send_keys.format_hint(custom):find("<M-CR>", 1, true))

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
      assert(th.tbuf and vim.api.nvim_buf_is_valid(th.tbuf))
      assert(th.cbuf and vim.api.nvim_buf_is_valid(th.cbuf))
      assert(vim.bo[th.tbuf].buftype == "nofile" and vim.bo[th.tbuf].bufhidden == "hide")
      assert(vim.bo[th.tbuf].buflisted == true and vim.bo[th.tbuf].modifiable == false)
      assert(vim.bo[th.cbuf].buftype == "nofile" and vim.bo[th.cbuf].modifiable == true)
      assert(vim.api.nvim_buf_get_name(th.tbuf):find("pide://thread/" .. th.id, 1, true))
      assert(vim.api.nvim_buf_get_name(th.cbuf):find("pide://composer/" .. th.id, 1, true))

      local layout = views.current_thread_windows()
      assert(layout and vim.wo[layout.twin].winfixbuf == true)
      assert(vim.wo[layout.cwin].winfixbuf == true and vim.wo[layout.cwin].winfixheight == true)
      assert(vim.wo[layout.twin].number == true and vim.wo[layout.twin].cursorline == true)

      -- winfixbuf prevents :bnext from hijacking the Thread transcript window.
      local ok_bnext = pcall(vim.cmd, "bnext")
      assert(not ok_bnext and vim.api.nvim_win_get_buf(layout.twin) == th.tbuf)

      assert(
        vim.fn.maparg("q", "n", false, true).rhs == nil
          and vim.fn.maparg("q", "n", false, true).callback == nil
      )
      local cr_map = vim.api.nvim_buf_call(th.cbuf, function()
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
      assert(vim.bo[code_buf].modified == true)
      assert(vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1] == "local a = 99")
      assert(vim.api.nvim_win_get_cursor(0)[1] == 2)

      assert(tabline.activate_tab(2))
      assert(buffers.composer_text(th.id) == "multi\nline draft")
      assert(
        buffers.get_stats(th.id).full_renders == renders_before,
        "tab switch must not re-render"
      )

      local th2 = assert(thread.create({ ws_id = ws.id, title = "Second" }))
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Tab>", true, false, true), "x", false)
      assert(views.active_thread_id() == th2.id)

      vim.cmd("PideTab 1")
      assert(vim.api.nvim_get_current_buf() == code_buf)
      vim.cmd("PideTabNext")
      assert(views.active_thread_id() == th.id)

      local rendered_tabline = tabline.render()
      assert(rendered_tabline:find("app.lua", 1, true))
      assert(rendered_tabline:find(ws.branch, 1, true))
    end)
  end
)

test("multi-Tabpage Workspaces isolate Thread windows without hijacking Tabpage 1", function()
  with_workspace("tv-multitab", function(ws1)
    local tabline = require("pide.tabline")
    local views = require("pide.views")
    local workspace = require("pide.workspace")
    local wt_base = make_temp_dir("tv-multitab-wt")

    local ok_inner, err_inner = pcall(function()
      local th1 = assert(tabline.open_thread())
      local tab1 = vim.api.nvim_get_current_tabpage()
      local layout1 = assert(views.current_thread_windows())

      local ws2 = assert(workspace.create_managed({
        source_root = ws1.root,
        name = "ws-two",
        branch = "feat/ws-two",
        worktree_base = wt_base,
        silent = true,
      }))
      assert(workspace.switch(ws2.id))
      local tab2 = vim.api.nvim_get_current_tabpage()
      assert(tab2 ~= tab1)

      local th2 = assert(tabline.open_thread())
      assert(vim.api.nvim_get_current_tabpage() == tab2, "must stay on Tabpage 2")
      local layout2 = assert(views.current_thread_windows())
      assert(layout2.twin ~= layout1.twin and layout2.cwin ~= layout1.cwin)
      assert(vim.api.nvim_win_get_buf(layout1.twin) == th1.tbuf)
      assert(vim.api.nvim_win_get_buf(layout2.twin) == th2.tbuf)
      assert(tabline.active_ws_id() == ws2.id)
      assert(tabline.render():find("[2/2]", 1, true))
    end)
    vim.fn.delete(wt_base, "rf")
    if not ok_inner then
      error(err_inner)
    end
  end)
end)

test(":PideSend dispatches composer text and citation jump protects dirty [+] windows", function()
  with_workspace("tv-send-jump", function(_, repo)
    local buffers = require("pide.buffers")
    local tabline = require("pide.tabline")
    local thread = require("pide.thread")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local dirty_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(dirty_buf, 0, 1, false, { "dirty edit" })
    assert(vim.bo[dirty_buf].modified == true)

    local th = assert(tabline.open_thread())
    buffers.set_composer_text(th.id, "check other.lua:2")
    vim.cmd("PideSend")
    assert(vim.wait(3000, function()
      return th.status == "idle"
    end))
    assert(buffers.composer_text(th.id) == "", "composer should clear after successful send")
    assert(#th.messages == 2 and th.messages[2].text == "echo:check other.lua:2")

    assert(tabline.activate_tab(1))
    assert(vim.api.nvim_get_current_buf() == dirty_buf)
    local jumped = assert(require("pide.buffer_guard").open_file_safely(repo .. "/other.lua", 2))
    assert(jumped.buf ~= dirty_buf)
    assert(vim.api.nvim_buf_get_lines(dirty_buf, 0, 1, false)[1] == "dirty edit")
    assert(vim.bo[dirty_buf].modified == true)
    assert(vim.api.nvim_win_get_cursor(jumped.win)[1] == 2)
    assert(thread.get(th.id) ~= nil)
  end)
end)

test(
  "long transcript uses 500-line lazy load, prepend, throttled tail writes, and 2000-line TS stop",
  function()
    with_workspace("tv-perf", function(ws)
      local buffers = require("pide.buffers")
      local thread = require("pide.thread")
      local tabline = require("pide.tabline")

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

      local loaded_count = vim.api.nvim_buf_line_count(th.tbuf)
      assert(loaded_count == 500, "initial lazy load must cap at 500 lines, got " .. loaded_count)
      assert(buffers.get_stats(th.id).ts_degraded == false)

      local twin = require("pide.views").current_thread_windows().twin
      vim.api.nvim_set_current_win(twin)
      assert(
        vim.api.nvim_win_get_cursor(twin)[1] == 500,
        "lazy-loaded transcript must start at latest line so initial move does not auto-prepend"
      )
      vim.api.nvim_win_set_cursor(twin, { 1, 0 })
      local line_before = vim.api.nvim_buf_get_lines(th.tbuf, 0, 1, false)[1]
      local prepended = buffers.prepend_history(th.id, 500)
      assert(prepended == 500)
      local cursor_row = vim.api.nvim_win_get_cursor(twin)[1]
      assert(
        vim.api.nvim_buf_get_lines(th.tbuf, cursor_row - 1, cursor_row, false)[1] == line_before,
        "prepend must keep cursor anchored on the same logical line"
      )

      while vim.api.nvim_buf_line_count(th.tbuf) <= 2000 do
        if buffers.prepend_history(th.id, 500) == 0 then
          break
        end
      end
      assert(vim.api.nvim_buf_line_count(th.tbuf) > 2000)
      assert(buffers.get_stats(th.id).ts_degraded == true)
      assert(vim.wo[twin].foldenable == false)
      assert(
        vim.wo[twin].winbar:find("[TS off >2k]", 1, true),
        "winbar must refresh immediately on >2000-line TS degradation"
      )

      local full_before = buffers.get_stats(th.id).full_renders
      local tail_before = buffers.get_stats(th.id).tail_updates
      for i = 1, 20 do
        buffers.append_stream_delta(th.id, "text_delta", string.format("chunk%d ", i))
      end
      assert(vim.wait(300, function()
        return buffers.get_stats(th.id).tail_updates > tail_before
      end))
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
