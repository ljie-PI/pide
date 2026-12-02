local pide = require("pide")
local util = require("pide.util")

local uv = vim.uv
local TEST_REPO_ROOT = vim.fn.getcwd()
local MOCK_PI = TEST_REPO_ROOT .. "/tests/mock_pi.py"

local function make_temp_dir(prefix)
  local dir = string.format("%s-%s", vim.fn.tempname(), prefix or "knf")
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

local function with_workspace(prefix, fn)
  local workspace = require("pide.workspace")
  local storage = require("pide.storage")
  local agent = require("pide.agent")
  local thread = require("pide.thread")
  local buffer_guard = require("pide.buffer_guard")
  local buffers = require("pide.buffers")
  local tabline = require("pide.tabline")
  local views = require("pide.views")
  local floats = require("pide.floats")
  local nav = require("pide.nav")
  local keys = require("pide.keys")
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

  keys.reset()
  nav.reset()
  floats.reset()
  views.reset()
  tabline.reset()
  require("pide.thread_actions").reset()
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

test("code buffer keeps native Vim keys clean and <leader>a guide never auto-times out", function()
  with_workspace("knf-keys", function(_, repo)
    local keys = require("pide.keys")
    local tabline = require("pide.tabline")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local code_win = vim.api.nvim_get_current_win()
    local code_buf = vim.api.nvim_get_current_buf()

    -- Verify strict key boundary: native Vim keys must have zero overrides.
    for _, lhs in ipairs({
      "c",
      "C",
      "r",
      "gd",
      "gt",
      "gT",
      "gq",
      "gw",
      "<C-w>h",
      "<C-w>j",
      "<C-w>k",
      "<C-w>l",
    }) do
      local mapped = vim.fn.maparg(lhs, "n", false, true)
      assert(next(mapped) == nil, "native key must not be overridden: " .. lhs)
    end
    assert(#keys.LEADER_ITEMS == 10, "<leader>a exposes exact 9 entries (s/S share selection ask)")

    -- Arm guide float and ensure it does not auto-dismiss after waiting.
    local guide = keys.arm_leader_seq()
    assert(keys.is_armed() and guide.is_open())
    assert(vim.w[guide.win].pide_overlay == true)
    assert(vim.wo[guide.win].winfixbuf == true)
    vim.wait(300, function()
      return false
    end)
    assert(keys.is_armed(), "leader guide must never auto-dismiss on a timer")

    -- Pressing an invalid key dismisses guide without mutating code buffer and restores focus.
    vim.api.nvim_feedkeys("z", "x", false)
    assert(not keys.is_armed())
    assert(vim.api.nvim_get_current_win() == code_win)
    assert(vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1] == "local a = 1")

    -- Pressing Esc dismisses guide cleanly.
    keys.arm_leader_seq()
    assert(keys.is_armed())
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "x", false)
    assert(not keys.is_armed() and vim.api.nvim_get_current_win() == code_win)

    -- Pressing valid key 'a' opens Thread tab and closes guide.
    keys.arm_leader_seq()
    vim.api.nvim_feedkeys("a", "x", false)
    assert(not keys.is_armed())
    assert(require("pide.views").active_thread_id() ~= nil)

    -- Switching tabs automatically closes any armed guide overlay.
    keys.arm_leader_seq()
    assert(keys.is_armed())
    assert(tabline.activate_tab(1))
    assert(not keys.is_armed())
  end)
end)

test(
  "left Thread Nav lists only Threads with winfixbuf and opens/closes with focus restore",
  function()
    with_workspace("knf-nav", function(ws, repo)
      local nav = require("pide.nav")
      local thread = require("pide.thread")
      local views = require("pide.views")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))

      local th1 = assert(thread.create({ ws_id = ws.id, title = "Alpha" }))
      local th2 = assert(thread.create({ ws_id = ws.id, title = "Beta" }))

      local panel = assert(nav.toggle_nav())
      assert(vim.wo[panel.win].winfixbuf == true and vim.wo[panel.win].winfixwidth == true)
      local text = table.concat(vim.api.nvim_buf_get_lines(panel.buf, 0, -1, false), "\n")
      assert(text:find("Alpha", 1, true) and text:find("Beta", 1, true))
      assert(text:find(ws.name, 1, true) and text:find("Idle", 1, true))
      assert(not text:find("Current target", 1, true), "nav must only list Threads")

      -- Move to second Thread and press Enter to open it.
      vim.api.nvim_feedkeys("j", "x", false)
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
      assert(views.active_thread_id() == th2.id)
      assert(nav.current_nav() == nil)

      -- Re-open nav from file tab and close with q restoring exact focus.
      assert(require("pide.tabline").activate_tab(1))
      local code_win = vim.api.nvim_get_current_win()
      assert(nav.toggle_nav() ~= nil)
      vim.api.nvim_feedkeys("q", "x", false)
      assert(nav.current_nav() == nil and vim.api.nvim_get_current_win() == code_win)
      assert(thread.get(th1.id) ~= nil)
    end)
  end
)

test(
  "Queue Shelf shows only user queue items, withdraws via rollback pipeline, and restores focus",
  function()
    with_workspace("knf-queue", function(ws)
      local buffers = require("pide.buffers")
      local nav = require("pide.nav")
      local tabline = require("pide.tabline")
      local thread = require("pide.thread")

      local th = assert(tabline.open_thread())
      table.insert(th.queue.system, { id = "sys-keep", text = "background status" })
      assert(thread.send(th.id, "HOLD:2"))
      assert(thread.send(th.id, { text = "queued followup item", refs = { "app.lua:1-2" } }))
      assert(
        thread.send(th.id, { text = "queued steer item", refs = { "app.lua:3" } }, { steer = true })
      )

      local twin = assert(require("pide.views").current_thread_windows()).twin
      vim.api.nvim_set_current_win(twin)

      local shelf = assert(nav.toggle_queue_shelf())
      assert(vim.wo[shelf.win].winfixbuf == true and vim.wo[shelf.win].winfixheight == true)
      local lines = table.concat(vim.api.nvim_buf_get_lines(shelf.buf, 0, -1, false), "\n")
      assert(
        lines:find("queued steer item", 1, true) and lines:find("queued followup item", 1, true)
      )
      assert(
        not lines:find("Diagnostics", 1, true) and not lines:find("background status", 1, true)
      )

      -- Press r on selected steer item to withdraw into composer draft while keeping queue.system.
      vim.api.nvim_feedkeys("r", "x", false)
      assert(buffers.composer_text(th.id):find("queued steer item", 1, true))
      assert(th.composer_refs[1] == "app.lua:3")
      assert(#th.queue.system == 1 and th.queue.system[1].id == "sys-keep")

      -- Press q closes shelf and returns focus to transcript window.
      vim.api.nvim_feedkeys("q", "x", false)
      assert(nav.current_queue_shelf() == nil and vim.api.nvim_get_current_win() == twin)
      assert(thread.stop(th.id))
      assert(ws.id ~= nil)
    end)
  end
)

test(
  "selection quick-ask captures range & Base prefix, sends Follow-up/Steer, never steals focus",
  function()
    with_workspace("knf-selask", function(ws, repo)
      local keys = require("pide.keys")
      local nav = require("pide.nav")
      local selection_ask = require("pide.selection_ask")
      local thread = require("pide.thread")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local code_win = vim.api.nvim_get_current_win()
      local code_buf = vim.api.nvim_get_current_buf()

      -- Verify Base: prefix capture on Diff Base side buffers.
      vim.b[code_buf].pide_diff_side = "base"
      assert(
        selection_ask.capture_ref({ buf = code_buf, start_line = 2, end_line = 4 })
          == "Base:app.lua:2-4"
      )
      vim.b[code_buf].pide_diff_side = nil

      -- Armed visual range -> s sends Follow-up without leaving code window or opening Shelf.
      local th = assert(thread.create({ ws_id = ws.id, title = "Target" }))
      keys.arm_leader_seq({ start_line = 2, end_line = 4, visual = true })
      keys.dispatch_key("s")
      local active_floats = require("pide.floats").active_floats()
      assert(#active_floats == 1)
      local ask_handle = active_floats[1]
      vim.api.nvim_buf_set_lines(ask_handle.buf, 0, -1, false, { "explain these lines" })
      ask_handle.submit()

      assert(
        vim.api.nvim_get_current_win() == code_win,
        "focus must remain strictly on code window"
      )
      assert(nav.current_queue_shelf() == nil, "selection ask must never pop open Queue Shelf")
      assert(vim.wait(3000, function()
        return th.status == "unread" and #th.messages >= 2
      end))
      assert(th.messages[1].text:find("app.lua:2-4", 1, true))

      -- While Thread is running, S sends explicit Steer and still keeps focus on code window.
      assert(thread.send(th.id, "HOLD:2"))
      keys.arm_leader_seq({ start_line = 1, end_line = 2, visual = true })
      keys.dispatch_key("S")
      local steer_handle = assert(require("pide.floats").active_floats()[1])
      vim.api.nvim_buf_set_lines(steer_handle.buf, 0, -1, false, { "redirect now" })
      steer_handle.submit()

      assert(vim.api.nvim_get_current_win() == code_win)
      assert(#th.queue.steering == 1 and th.queue.steering[1].refs[1] == "app.lua:1-2")
      assert(thread.stop(th.id))
    end)
  end
)

test(
  "model picker mutates only active Thread and winbar trims cleanly with clickable more menu",
  function()
    with_workspace("knf-model-menu", function(ws)
      local floats = require("pide.floats")
      local tabline = require("pide.tabline")
      local thread = require("pide.thread")
      local views = require("pide.views")

      local th1 = assert(thread.create({ ws_id = ws.id, title = "First" }))
      local th2 = assert(thread.create({ ws_id = ws.id, title = "Second" }))
      th2.model = "keep-other-model"
      assert(tabline.open_thread(th1.id))

      local layout = assert(views.current_thread_windows())
      assert(vim.wo[layout.twin].winbar:find("_open_more_menu", 1, true))
      assert(vim.wo[layout.cwin].winbar:find("_open_model_picker", 1, true))

      -- Open centered model picker, select first model via Enter, verify th2 is untouched.
      local picker = assert(floats.open_model_picker(th1.id))
      assert(vim.w[picker.win].pide_overlay == true)
      assert(vim.wo[picker.win].winfixbuf == true)
      picker.confirm()
      assert(th1.model == "claude-sonnet-4-5")
      assert(th2.model == "keep-other-model", "model picker must not affect other Threads")
      assert(vim.wo[layout.cwin].winbar:find("claude-sonnet-4-5", 1, true))

      -- Open more menu and trigger New Thread purely by keyboard.
      local menu = assert(floats.open_more_menu(th1.id))
      local menu_text = table.concat(vim.api.nvim_buf_get_lines(menu.buf, 0, -1, false), "\n")
      assert(
        menu_text:find("Fork", 1, true)
          and menu_text:find("Merge", 1, true)
          and menu_text:find("Compact", 1, true)
      )
      menu.confirm()
      assert(#thread.list(ws.id) == 3, "New Thread from more menu must create a new Thread")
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

print(string.format("keys/nav/floats tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
