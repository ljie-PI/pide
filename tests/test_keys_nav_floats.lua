local pide = require("pide")
local util = require("pide.util")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local function with_workspace(prefix, fn)
  local orig_cwd, orig_leader = vim.fn.getcwd(), vim.g.mapleader
  local orig_showtabline, orig_tabline = vim.o.showtabline, vim.o.tabline
  local orig_cols, orig_diffopt = vim.o.columns, vim.o.diffopt
  local orig_num, orig_rnu = vim.wo[0].number, vim.wo[0].relativenumber
  local orig_cul, orig_wrap = vim.wo[0].cursorline, vim.wo[0].wrap
  local run_dir = nil

  local ok, err = pcall(function()
    run_dir = helpers.make_temp_dir(prefix)
    local repo = helpers.make_git_repo(run_dir, "repo")
    vim.g.mapleader = " "
    pide.setup({ agent = { command = { "python3", "-u", helpers.MOCK_PI } } })
    local ws = assert(require("pide.workspace").open_default(repo, { silent = true }))
    fn(ws, repo)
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

test("code buffer preserves native Vim keys and rejects banned leader prefixes", function()
  with_workspace("knf-boundary", function(_, repo)
    local keys = require("pide.keys")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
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
      assert(next(vim.fn.maparg(lhs, "n", false, true)) == nil, "native key overridden: " .. lhs)
    end
    assert(#keys.LEADER_ITEMS == 10)

    keys.setup({ prefix = "<C-s>" })
    assert(next(vim.fn.maparg("<C-s>", "n", false, true)) == nil, "banned <C-s> must not bind")
    keys.setup({ prefix = "<D-a>" })
    assert(next(vim.fn.maparg("<D-a>", "n", false, true)) == nil, "banned <D-a> must not bind")
  end)
end)

test("leader guide never auto-times out and dismisses cleanly on all unmatched exits", function()
  with_workspace("knf-guide", function(_, repo)
    local keys = require("pide.keys")
    local tabline = require("pide.tabline")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local code_win = vim.api.nvim_get_current_win()
    local code_buf = vim.api.nvim_get_current_buf()

    local guide = keys.arm_leader_seq()
    assert(keys.is_armed() and guide.is_open())
    assert(vim.w[guide.win].pide_overlay == true and vim.wo[guide.win].winfixbuf == true)
    vim.wait(300, function()
      return false
    end)
    assert(keys.is_armed(), "guide must stay open without auto-dismiss timer")

    vim.api.nvim_feedkeys("x", "x", false)
    assert(not keys.is_armed() and vim.api.nvim_get_current_win() == code_win)
    assert(
      vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1] == "local a = 1",
      "unmatched edit key must not mutate code buffer"
    )

    keys.arm_leader_seq()
    vim.api.nvim_feedkeys("dj", "x", false)
    assert(not keys.is_armed() and vim.fn.mode() == "n")
    assert(
      vim.api.nvim_buf_line_count(code_buf) == 4,
      "unmatched operator key 'd' must not carry operator-pending mode into code buffer"
    )

    keys.arm_leader_seq()
    vim.api.nvim_feedkeys(":", "x", false)
    assert(not keys.is_armed() and vim.fn.mode() == "n", "':' must not leak into cmdline mode")

    keys.arm_leader_seq()
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Down>", true, false, true), "x", false)
    assert(not keys.is_armed() and vim.api.nvim_get_current_win() == code_win)

    keys.arm_leader_seq()
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-d>", true, false, true), "x", false)
    assert(not keys.is_armed())

    for _, lhs in ipairs({ "<C-a>", "<C-o>", "<C-v>", "<F1>", "<Del>" }) do
      keys.arm_leader_seq()
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(lhs, true, false, true), "x", false)
      assert(not keys.is_armed() and vim.api.nvim_get_current_win() == code_win)
    end
    assert(vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1] == "local a = 1")

    keys.arm_leader_seq()
    vim.api.nvim_set_current_win(code_win)
    assert(not keys.is_armed(), "leaving guide window must dismiss armed guide")

    keys.arm_leader_seq()
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "x", false)
    assert(not keys.is_armed() and vim.api.nvim_get_current_win() == code_win)

    keys.arm_leader_seq()
    vim.api.nvim_feedkeys("a", "x", false)
    assert(not keys.is_armed())
    assert(require("pide.views").active_thread_id() ~= nil)

    keys.arm_leader_seq()
    assert(keys.is_armed())
    assert(tabline.activate_tab(1))
    assert(not keys.is_armed())
  end)
end)

test("left Thread Nav lists only Threads, live-refreshes, and resists winfixbuf hijack", function()
  with_workspace("knf-nav", function(ws, repo)
    local nav = require("pide.nav")
    local tabline = require("pide.tabline")
    local thread = require("pide.thread")
    local views = require("pide.views")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local th1 = assert(thread.create({ ws_id = ws.id, title = "Alpha" }))
    local panel = assert(nav.toggle_nav())
    assert(vim.wo[panel.win].winfixbuf == true and vim.wo[panel.win].winfixwidth == true)
    assert(vim.w[panel.win].pide_panel == true)

    local th2 = assert(thread.create({ ws_id = ws.id, title = "Beta" }))
    helpers.wait_for(function()
      return helpers.buf_text(panel.buf):find("Beta", 1, true) ~= nil
    end, 200, "open nav must live-refresh on thread creation")

    local text = helpers.buf_text(panel.buf)
    assert(
      text:find("Alpha", 1, true) and text:find(ws.name, 1, true) and text:find("Idle", 1, true)
    )
    assert(not text:find("Current target", 1, true))

    assert(tabline.open_thread(th1.id))
    assert(vim.api.nvim_win_is_valid(panel.win))
    assert(vim.api.nvim_win_get_buf(panel.win) == panel.buf)

    vim.api.nvim_set_current_win(panel.win)
    vim.api.nvim_feedkeys("j", "x", false)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
    assert(views.active_thread_id() == th2.id)
    assert(nav.current_nav() == nil)

    assert(tabline.activate_tab(1))
    local code_win = vim.api.nvim_get_current_win()
    assert(nav.toggle_nav() ~= nil)
    vim.api.nvim_feedkeys("q", "x", false)
    assert(nav.current_nav() == nil and vim.api.nvim_get_current_win() == code_win)
  end)
end)

test(
  "Queue Shelf live-refreshes, protects winfixbuf, withdraws via rollback, and restores focus",
  function()
    with_workspace("knf-queue", function()
      local buffers = require("pide.buffers")
      local nav = require("pide.nav")
      local tabline = require("pide.tabline")
      local thread = require("pide.thread")

      local th = assert(tabline.open_thread())
      table.insert(th.queue.system, { id = "sys-keep", text = "background status" })
      assert(thread.send(th.id, "HOLD:2"))
      assert(thread.send(th.id, { text = "queued followup item", refs = { "app.lua:1-2" } }))

      local twin = assert(require("pide.views").current_thread_windows()).twin
      vim.api.nvim_set_current_win(twin)

      local shelf = assert(nav.toggle_queue_shelf())
      assert(vim.wo[shelf.win].winfixbuf == true and vim.wo[shelf.win].winfixheight == true)

      assert(
        thread.send(th.id, { text = "queued steer item", refs = { "app.lua:3" } }, { steer = true })
      )
      helpers.wait_for(function()
        return helpers.buf_text(shelf.buf):find("queued steer item", 1, true) ~= nil
      end, 200, "open Queue Shelf must live-refresh on enqueue")

      local lines = helpers.buf_text(shelf.buf)
      assert(lines:find("queued followup item", 1, true))
      assert(
        not lines:find("Diagnostics", 1, true) and not lines:find("background status", 1, true)
      )

      vim.api.nvim_feedkeys("r", "x", false)
      assert(buffers.composer_text(th.id):find("queued steer item", 1, true))
      assert(th.composer_refs[1] == "app.lua:3")
      assert(#th.queue.system == 1 and th.queue.system[1].id == "sys-keep")

      vim.api.nvim_feedkeys("q", "x", false)
      assert(nav.current_queue_shelf() == nil and vim.api.nvim_get_current_win() == twin)
      assert(thread.stop(th.id))
    end)
  end
)

test(
  "selection quick-ask starts in Insert mode, handles 'q', captures Base prefix, keeps focus",
  function()
    with_workspace("knf-selask", function(ws, repo)
      local keys = require("pide.keys")
      local nav = require("pide.nav")
      local selection_ask = require("pide.selection_ask")
      local thread = require("pide.thread")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local code_win = vim.api.nvim_get_current_win()
      local code_buf = vim.api.nvim_get_current_buf()

      vim.b[code_buf].pide_diff_side = "base"
      assert(
        selection_ask.capture_ref({ buf = code_buf, start_line = 2, end_line = 4 })
          == "Base:app.lua:2-4"
      )
      vim.b[code_buf].pide_diff_side = nil

      local th = assert(thread.create({ ws_id = ws.id, title = "Target" }))
      keys.arm_leader_seq({ start_line = 2, end_line = 4, visual = true })
      local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
      vim.api.nvim_feedkeys("squick question" .. cr, "tx", false)
      assert(#require("pide.floats").active_floats() == 0)
      assert(vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1] == "local a = 1")

      assert(vim.api.nvim_get_current_win() == code_win)
      assert(nav.current_queue_shelf() == nil)
      helpers.wait_for(function()
        return th.status == "unread" and #th.messages >= 2
      end, 3000)
      assert(th.messages[1].text:find("app.lua:2-4", 1, true))
      assert(th.messages[1].text:find("quick question", 1, true))

      assert(thread.send(th.id, "HOLD:2"))
      keys.arm_leader_seq({ start_line = 1, end_line = 2, visual = true })
      keys.dispatch_key("S")
      local steer_handle = assert(require("pide.floats").active_floats()[1])
      vim.api.nvim_buf_set_lines(steer_handle.buf, 0, -1, false, { "redirect now" })
      steer_handle.submit()

      assert(vim.api.nvim_get_current_win() == code_win)
      assert(#th.queue.steering == 1 and th.queue.steering[1].refs[1] == "app.lua:1-2")

      -- Closing an open Insert-mode input float via activate_tab must clear pending startinsert!.
      local tabline = require("pide.tabline")
      assert(tabline.open_thread(th.id))
      assert(tabline.activate_tab(1))
      local code_before = vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1]
      keys.arm_leader_seq({ start_line = 1, end_line = 1 })
      keys.dispatch_key("s")
      assert(#require("pide.floats").active_floats() == 1)
      assert(tabline.activate_tab(1))
      assert(#require("pide.floats").active_floats() == 0)
      vim.api.nvim_feedkeys("l", "tx", false)
      assert(vim.fn.mode() == "n", "tab switch closing input float must leave Normal mode")
      assert(
        vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1] == code_before,
        "post-switch keystroke must not insert into target buffer"
      )
      assert(thread.stop(th.id))
    end)
  end
)

test(
  "model picker isolates Thread config and winbar supports menu key, Comments slot, narrow trim",
  function()
    with_workspace("knf-model-menu", function(ws)
      local floats = require("pide.floats")
      local menus = require("pide.menus")
      local nav = require("pide.nav")
      local tabline = require("pide.tabline")
      local thread = require("pide.thread")
      local views = require("pide.views")

      local th1 = assert(thread.create({ ws_id = ws.id, title = "FirstLongTitle" }))
      local th2 = assert(thread.create({ ws_id = ws.id, title = "SecondLongTitle" }))
      th2.model = "keep-other-model"
      views.set_comments_winbar_provider(function()
        return "Comments(2)"
      end)
      assert(tabline.open_thread(th1.id))

      local layout = assert(views.current_thread_windows())
      assert(vim.wo[layout.twin].winbar:find("_click_more_menu", 1, true))
      assert(vim.wo[layout.twin].winbar:find("Comments(2)", 1, true))
      assert(vim.wo[layout.cwin].winbar:find("_click_model_picker", 1, true))

      vim.api.nvim_set_current_win(layout.twin)
      vim.api.nvim_feedkeys(".", "x", false)
      local kb_menu = assert(floats.active_floats()[1])
      local menu_text = helpers.buf_text(kb_menu.buf)
      assert(
        menu_text:find("Fork", 1, true)
          and menu_text:find("Merge", 1, true)
          and menu_text:find("Compact", 1, true)
      )
      kb_menu.confirm()
      assert(#thread.list(ws.id) == 3)

      assert(tabline.open_thread(th1.id))
      local picker = assert(menus.open_model_picker(th1.id))
      assert(vim.w[picker.win].pide_overlay == true and vim.wo[picker.win].winfixbuf == true)
      picker.confirm()
      assert(th1.model == "claude-sonnet-4-5")
      assert(th2.model == "keep-other-model")
      assert(vim.wo[layout.cwin].winbar:find("claude-sonnet-4-5", 1, true))

      nav.toggle_nav()
      layout = assert(views.current_thread_windows())
      vim.api.nvim_win_set_width(layout.twin, 45)
      views.refresh_winbars()
      assert(not vim.wo[layout.twin].winbar:find("pide://thread/", 1, true))
      assert(vim.wo[layout.twin].winbar:find("_click_more_menu", 1, true))
      nav.close_nav()

      -- Verify ui.configure_actions idempotent overwrite, safe missing-action fallback, and reset.
      local ui = require("pide.ui")
      local calls = 0
      ui.configure_actions({
        open_more_menu = function()
          calls = calls + 1
        end,
      })
      ui._click_more_menu()
      assert(calls == 1)
      ui.configure_actions({
        open_model_picker = function()
          calls = calls + 10
        end,
      })
      ui._click_more_menu()
      assert(calls == 1, "reconfiguring without open_more_menu must replace table cleanly")
      ui._click_model_picker()
      assert(calls == 11, "reconfigured open_model_picker must fire")
      ui.reset()
      ui._click_model_picker()
      assert(calls == 11, "ui.reset() must clear configured actions safely")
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
