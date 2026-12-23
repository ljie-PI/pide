local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local suite = helpers.new_suite("keys/nav/floats")

local function with_workspace(prefix, fn)
  helpers.with_workspace({ prefix = prefix or "knf", skip_git_cache_refresh = true }, function(ctx)
    fn(ctx.ws, ctx.repo, ctx.run_dir)
  end)
end

local function pick_line_matching(picker, needle)
  local lines = vim.api.nvim_buf_get_lines(picker.buf, 0, -1, false)
  for i, line in ipairs(lines) do
    if line:find(needle, 1, true) then
      vim.api.nvim_win_set_cursor(picker.win, { i, 0 })
      picker.confirm()
      return
    end
  end
  error("picker line not found: " .. needle)
end

local function seed_restored_historical_thread(ctx, title, hist_text)
  local pide = require("pide")
  local thread = require("pide.thread")
  local workspace = require("pide.workspace")

  local th1 = assert(thread.create({ ws_id = ctx.ws.id, title = title }))
  assert(thread.send(th1.id, "HOLD:hist-seed"))
  assert(thread.send(th1.id, { text = hist_text }))

  local cur_ws = workspace.current()
  if cur_ws and cur_ws.store then
    cur_ws.store:close()
  end
  helpers.reset_all_modules()
  pide.setup({ agent = { command = ctx.cmd } })
  local ws2 =
    assert(workspace.open_default(ctx.repo, { silent = true, skip_git_cache_refresh = true }))
  local restored = assert(thread.restore_workspace(ws2))
  return assert(restored[1])
end

suite.test("code buffer preserves native Vim keys and validates leader prefix", function()
  with_workspace("knf-boundary", function(_, repo)
    local keys = require("pide.keys")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    for _, lhs in ipairs({ "c", "gd" }) do
      assert(next(vim.fn.maparg(lhs, "n", false, true)) == nil, "native key overridden: " .. lhs)
    end

    keys.setup({ prefix = "" })
    assert(next(vim.fn.maparg("<leader>a", "n", false, true)) ~= nil, "empty prefix falls back")
    keys.setup({ prefix = "<C-s>" })
    assert(next(vim.fn.maparg("<C-s>", "n", false, true)) ~= nil, "custom <C-s> prefix binds")
  end)
end)

suite.test(
  "leader guide dismisses on unmatched edit, operator, and removed lowercase l without leaking",
  function()
    with_workspace("knf-guide-dismiss", function(_, repo)
      local keys = require("pide.keys")
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local code_win = vim.api.nvim_get_current_win()
      local code_buf = vim.api.nvim_get_current_buf()

      local guide = keys.arm_leader_seq()
      helpers.assert_eq(keys.is_armed(), true)
      helpers.assert_eq(guide.is_open(), true)

      vim.api.nvim_feedkeys("x", "x", false)
      helpers.assert_eq(keys.is_armed(), false)
      helpers.assert_eq(vim.api.nvim_get_current_win(), code_win)
      helpers.assert_eq(vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1], "local a = 1")

      keys.arm_leader_seq()
      vim.api.nvim_feedkeys("yj", "x", false)
      helpers.assert_eq(keys.is_armed(), false)
      helpers.assert_eq(vim.fn.mode(), "n")
      helpers.assert_eq(vim.api.nvim_buf_line_count(code_buf), 4)

      keys.arm_leader_seq()
      vim.api.nvim_feedkeys("l", "x", false)
      helpers.assert_eq(keys.is_armed(), false)
      helpers.assert_eq(ui.current_nav(), nil)
    end)
  end
)

suite.test(
  "leader guide dismisses on Esc, dispatches valid keys, and cancels on tab switch",
  function()
    with_workspace("knf-guide-dispatch", function(_, repo)
      local keys = require("pide.keys")
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local code_win = vim.api.nvim_get_current_win()

      keys.arm_leader_seq()
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "x", false)
      helpers.assert_eq(keys.is_armed(), false)
      helpers.assert_eq(vim.api.nvim_get_current_win(), code_win)

      keys.arm_leader_seq()
      vim.api.nvim_feedkeys("a", "x", false)
      helpers.assert_eq(keys.is_armed(), false)
      assert(ui.active_thread_id() ~= nil)

      keys.arm_leader_seq()
      assert(ui.activate_tab(1))
      helpers.assert_eq(keys.is_armed(), false)
    end)
  end
)

suite.test("left Thread Nav live-refreshes on thread creation and opens selected thread", function()
  with_workspace("knf-nav-open", function(ws, repo)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local tab1 = vim.api.nvim_get_current_tabpage()
    local th1 = assert(thread.create({ ws_id = ws.id, title = "Alpha" }))
    local panel = assert(ui.toggle_nav())
    helpers.assert_eq(ui.is_nav_open(tab1), true)
    helpers.assert_eq(vim.wo[panel.win].winfixbuf, true)

    local th2 = assert(thread.create({ ws_id = ws.id, title = "Beta" }))
    helpers.wait_for(function()
      return helpers.buf_text(panel.buf):find("Beta", 1, true) ~= nil
    end, 200, "open nav must live-refresh on thread creation")

    assert(ui.open_thread(th1.id))
    helpers.assert_eq(vim.api.nvim_win_get_buf(panel.win), panel.buf)

    vim.api.nvim_set_current_win(panel.win)
    vim.api.nvim_feedkeys("j", "x", false)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
    helpers.assert_eq(ui.active_thread_id(), th2.id)
    helpers.assert_eq(ui.current_nav(), nil)
  end)
end)

suite.test("left Thread Nav restores origin focus on q and cleans up on TabClosed", function()
  with_workspace("knf-nav-close", function(_, repo)
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local code_win = vim.api.nvim_get_current_win()
    assert(ui.toggle_nav() ~= nil)
    vim.api.nvim_feedkeys("q", "x", false)
    helpers.assert_eq(ui.current_nav(), nil)
    helpers.assert_eq(vim.api.nvim_get_current_win(), code_win)

    vim.cmd("tabnew")
    local tab2 = vim.api.nvim_get_current_tabpage()
    local tab2_nav = assert(ui.toggle_nav())
    vim.cmd("tabclose!")
    helpers.assert_eq(ui.is_nav_open(tab2), false)
    helpers.assert_eq(vim.api.nvim_buf_is_valid(tab2_nav.buf), false)
  end)
end)

suite.test("Queue Shelf live-refreshes, hides system queue, and withdraws via rollback", function()
  with_workspace("knf-queue-withdraw", function()
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    table.insert(th.queue.system, { id = "sys-keep", text = "background status" })
    assert(thread.send(th.id, "HOLD:2"))
    assert(thread.send(th.id, { text = "queued followup item", refs = { "app.lua:1-2" } }))

    local shelf = assert(ui.toggle_queue_shelf())
    helpers.assert_eq(vim.wo[shelf.win].winfixbuf, true)
    helpers.assert_eq(vim.wo[shelf.win].winfixheight, true)

    assert(
      thread.send(th.id, { text = "queued steer item", refs = { "app.lua:3" } }, { steer = true })
    )
    helpers.wait_for(function()
      return helpers.buf_text(shelf.buf):find("queued steer item", 1, true) ~= nil
    end, 200, "open Queue Shelf must live-refresh on enqueue")

    local lines = helpers.buf_text(shelf.buf)
    helpers.assert_contains(lines, "queued followup item")
    assert(not lines:find("background status", 1, true))

    vim.api.nvim_feedkeys("r", "x", false)
    helpers.assert_contains(ui.buffers.composer_text(th.id), "queued steer item")
    helpers.assert_eq(th.composer_refs[1], "app.lua:3")
    helpers.assert_eq(#th.queue.system, 1)
    helpers.assert_eq(th.queue.system[1].id, "sys-keep")
    assert(thread.stop(th.id))
  end)
end)

suite.test("Queue Shelf restores focus on q and cleans up buffer on TabClosed", function()
  with_workspace("knf-queue-close", function()
    local ui = require("pide.ui")

    assert(ui.open_thread())
    local twin = assert(ui.current_thread_windows()).twin
    vim.api.nvim_set_current_win(twin)

    assert(ui.toggle_queue_shelf() ~= nil)
    vim.api.nvim_feedkeys("q", "x", false)
    helpers.assert_eq(ui.current_queue_shelf(), nil)
    helpers.assert_eq(vim.api.nvim_get_current_win(), twin)

    vim.cmd("tabnew")
    local tab2 = vim.api.nvim_get_current_tabpage()
    local tab2_shelf = assert(ui.toggle_queue_shelf())
    vim.cmd("tabclose!")
    helpers.assert_eq(ui.current_queue_shelf(tab2), nil)
    helpers.assert_eq(vim.api.nvim_buf_is_valid(tab2_shelf.buf), false)
  end)
end)

suite.test(
  "selection quick-ask captures Base prefix and sends follow-up in Insert mode keeping focus",
  function()
    with_workspace("knf-selask-follow", function(ws, repo)
      local keys = require("pide.keys")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local code_win = vim.api.nvim_get_current_win()
      local code_buf = vim.api.nvim_get_current_buf()

      vim.b[code_buf].pide_diff_side = "base"
      helpers.assert_eq(
        ui.capture_selection_ref({ buf = code_buf, start_line = 2, end_line = 4 }),
        "Base:app.lua:2-4"
      )
      vim.b[code_buf].pide_diff_side = nil

      local th = assert(thread.create({ ws_id = ws.id, title = "Target" }))
      keys.arm_leader_seq({ start_line = 2, end_line = 4, visual = true })
      local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
      vim.api.nvim_feedkeys("squick question" .. cr, "tx", false)
      helpers.assert_eq(#ui.floats.active_floats(), 0)
      helpers.assert_eq(vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1], "local a = 1")
      helpers.assert_eq(vim.api.nvim_get_current_win(), code_win)
      helpers.assert_eq(ui.current_queue_shelf(), nil)

      helpers.wait_for(function()
        return th.status == "unread" and #th.messages >= 2
      end, 3000)
      helpers.assert_contains(th.messages[1].text, "app.lua:2-4")
      helpers.assert_contains(th.messages[1].text, "quick question")
    end)
  end
)

suite.test(
  "selection quick-ask S queues steer with range ref and tab switch leaves Normal mode",
  function()
    with_workspace("knf-selask-steer", function(ws, repo)
      local keys = require("pide.keys")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local code_win = vim.api.nvim_get_current_win()
      local code_buf = vim.api.nvim_get_current_buf()
      local th = assert(thread.create({ ws_id = ws.id, title = "Target" }))

      assert(thread.send(th.id, "HOLD:2"))
      keys.arm_leader_seq({ start_line = 1, end_line = 2, visual = true })
      keys.dispatch_key("S")
      local steer_handle = assert(ui.floats.active_floats()[1])
      vim.api.nvim_buf_set_lines(steer_handle.buf, 0, -1, false, { "redirect now" })
      steer_handle.submit()

      helpers.assert_eq(vim.api.nvim_get_current_win(), code_win)
      helpers.assert_eq(#th.queue.steering, 1)
      helpers.assert_eq(th.queue.steering[1].refs[1], "app.lua:1-2")

      assert(ui.open_thread(th.id))
      assert(ui.activate_tab(1))
      local code_before = vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1]
      keys.arm_leader_seq({ start_line = 1, end_line = 1 })
      keys.dispatch_key("s")
      helpers.assert_eq(#ui.floats.active_floats(), 1)
      assert(ui.activate_tab(1))
      helpers.assert_eq(#ui.floats.active_floats(), 0)
      vim.api.nvim_feedkeys("l", "tx", false)
      helpers.assert_eq(vim.fn.mode(), "n")
      helpers.assert_eq(vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1], code_before)
      assert(thread.stop(th.id))
    end)
  end
)

suite.test("model picker isolates Thread config and winbar menu creates Thread", function()
  with_workspace("knf-model-menu", function(ws)
    local menus = require("pide.menus")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th1 = assert(thread.create({ ws_id = ws.id, title = "FirstLongTitle" }))
    local th2 = assert(thread.create({ ws_id = ws.id, title = "SecondLongTitle" }))
    th2.model = "keep-other-model"
    ui.configure_actions({
      open_more_menu = function(thread_id)
        return menus.open_more_menu(thread_id)
      end,
      open_model_picker = function(thread_id)
        return menus.open_model_picker(thread_id)
      end,
      format_comments_badge = function()
        return "Comments(2)"
      end,
    })
    assert(ui.open_thread(th1.id))

    local layout = assert(ui.current_thread_windows())
    helpers.assert_contains(vim.wo[layout.twin].winbar, "_click_more_menu")
    helpers.assert_contains(vim.wo[layout.twin].winbar, "Comments(2)")
    helpers.assert_contains(vim.wo[layout.cwin].winbar, "_click_model_picker")

    vim.api.nvim_set_current_win(layout.twin)
    vim.api.nvim_feedkeys(".", "x", false)
    local kb_menu = assert(ui.floats.active_floats()[1])
    local menu_text = helpers.buf_text(kb_menu.buf)
    helpers.assert_contains(menu_text, "Fork")
    helpers.assert_contains(menu_text, "Merge")
    kb_menu.confirm()
    helpers.assert_eq(#thread.list(ws.id), 3)

    assert(ui.open_thread(th1.id))
    local picker = assert(menus.open_model_picker(th1.id))
    picker.confirm()
    helpers.assert_eq(th1.model, "claude-sonnet-4-5")
    helpers.assert_eq(th2.model, "keep-other-model")
  end)
end)

suite.test(
  "model picker uses dynamic thinking levels including max and refreshes on model switch",
  function()
    with_workspace("knf-dynamic-thinking", function()
      local menus = require("pide.menus")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local th = assert(ui.open_thread())
      assert(thread.send(th.id, "hello"))
      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000)

      local picker = assert(menus.open_model_picker(th.id))
      pick_line_matching(picker, "thinking: max")
      helpers.assert_eq(th.thinking, "max")
      local layout = assert(ui.current_thread_windows())
      helpers.assert_contains(vim.wo[layout.cwin].winbar, "(max)")

      local model_picker = assert(menus.open_model_picker(th.id))
      model_picker.confirm()
      helpers.assert_eq(th.model, "claude-sonnet-4-5")

      local refreshed = assert(menus.open_model_picker(th.id))
      local refreshed_text = helpers.buf_text(refreshed.buf)
      helpers.assert_contains(refreshed_text, "thinking: high")
      assert(not refreshed_text:find("thinking: max", 1, true))
      assert(not refreshed_text:find("thinking: xhigh", 1, true))
      refreshed.close()

      assert(thread.set_model(th.id, "anthropic", "claude-opus-4-5"))
      local opus_picker = assert(menus.open_model_picker(th.id))
      helpers.assert_contains(helpers.buf_text(opus_picker.buf), "thinking: max")
      opus_picker.close()
    end)
  end
)

suite.test("ui.floats prunes closed tabpage floats on TabClosed", function()
  helpers.with_workspace({
    prefix = "knf-floats-tab",
    create_repo = false,
    open_default = false,
  }, function()
    local ui = require("pide.ui")
    local tab1_win = vim.api.nvim_get_current_win()
    local tab1_float = ui.floats.open({ lines = { "keep-tab1" } })
    local tab2_closed = 0
    vim.cmd("tabnew")
    local tab2_float = ui.floats.open({
      lines = { "drop-tab2" },
      on_close = function()
        tab2_closed = tab2_closed + 1
      end,
    })
    vim.cmd("tabclose!")
    helpers.assert_eq(tab2_float.is_open(), false)
    helpers.assert_eq(tab2_closed, 1)
    helpers.assert_eq(tab1_float.is_open(), true)
    helpers.assert_eq(#ui.floats.active_floats(), 1)

    tab1_float.close()
    helpers.assert_eq(#ui.floats.active_floats(), 0)
    helpers.assert_eq(vim.api.nvim_get_current_win(), tab1_win)
  end)
end)

suite.test(
  "tab switch hooks dispatch over a snapshot so mid-dispatch unsubscribe keeps remaining callbacks",
  function()
    with_workspace("knf-switch-snap", function(_, repo)
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      assert(ui.open_thread())

      local calls = {}
      local unsub_before_b
      local unsub_after_b
      ui.on_before_tab_switch(function()
        table.insert(calls, "beforeA")
        unsub_before_b()
      end)
      unsub_before_b = ui.on_before_tab_switch(function()
        table.insert(calls, "beforeB")
      end)
      ui.on_after_tab_switch(function()
        table.insert(calls, "afterA")
        unsub_after_b()
      end)
      unsub_after_b = ui.on_after_tab_switch(function()
        table.insert(calls, "afterB")
      end)

      assert(ui.activate_tab(1))
      helpers.assert_eq(calls, { "beforeA", "beforeB", "afterA", "afterB" })
    end)
  end
)

suite.test(
  "ts degraded hooks snapshot listeners so mid-dispatch unsubscribe keeps remaining callbacks",
  function()
    with_workspace("knf-ts-snap", function(ws)
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local text_lines = {}
      for i = 1, 2600 do
        text_lines[i] = "history line " .. i
      end
      local th = assert(thread.create({
        ws_id = ws.id,
        title = "TsSnap",
        messages = { { role = "user", entry_id = "u-1", text = table.concat(text_lines, "\n") } },
      }))
      assert(ui.open_thread(th.id))
      local bufs = assert(ui.buffers.get_buffers(th.id))

      local calls = {}
      local unsub_b
      ui.buffers.on_ts_degraded(function()
        table.insert(calls, "A")
        unsub_b()
      end)
      unsub_b = ui.buffers.on_ts_degraded(function()
        table.insert(calls, "B")
      end)

      while vim.api.nvim_buf_line_count(bufs.tbuf) <= 2000 do
        assert(
          ui.buffers.prepend_history(th.id, 500) > 0,
          "transcript must have enough history to cross 2k lines"
        )
      end
      helpers.assert_eq(calls, { "A", "B" })
    end)
  end
)

suite.test(
  "on_tab_closed skips a mid-dispatch unsubscribed listener but keeps the remaining ones",
  function()
    helpers.with_workspace({
      prefix = "knf-tabclosed-defer",
      create_repo = false,
      open_default = false,
    }, function()
      local ui = require("pide.ui")

      local calls = {}
      local unsub_b
      ui.on_tab_closed(function()
        table.insert(calls, "A")
        unsub_b()
      end)
      unsub_b = ui.on_tab_closed(function()
        table.insert(calls, "B")
      end)
      ui.on_tab_closed(function()
        table.insert(calls, "C")
      end)

      vim.cmd("tabnew")
      vim.cmd("tabclose!")
      helpers.assert_eq(calls, { "A", "C" })

      vim.cmd("tabnew")
      vim.cmd("tabclose!")
      helpers.assert_eq(calls, { "A", "C", "A", "C" })
    end)
  end
)

suite.test("menus open_more_menu filters via when predicate and dispatches key shortcut", function()
  with_workspace("knf-menus-ext", function(ws)
    local menus = require("pide.menus")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(thread.create({ ws_id = ws.id, title = "MenuTarget" }))
    assert(ui.open_thread(th.id))

    local calls = {}
    menus.register_item({
      id = "only_named",
      key = "x",
      label = "Custom X",
      group = "subagents",
      when = function(ctx)
        return ctx.thread and ctx.thread.title == "MenuTarget"
      end,
      handler = function(ctx)
        table.insert(calls, "x:" .. tostring(ctx.thread_id))
      end,
    })
    menus.register_item({
      id = "hidden_item",
      key = "h",
      label = "Hidden H",
      group = "subagents",
      when = function()
        return false
      end,
      handler = function()
        table.insert(calls, "h")
      end,
    })

    local handle = assert(menus.open_more_menu(th.id))
    local text = helpers.buf_text(handle.buf)
    helpers.assert_contains(text, "[x] Custom X")
    assert(not text:find("Hidden H", 1, true))

    vim.api.nvim_feedkeys("x", "x", false)
    helpers.assert_eq(handle.is_open(), false)
    helpers.assert_eq(calls, { "x:" .. th.id })
  end)
end)

suite.test("menus register_action overrides an existing item handler in place", function()
  with_workspace("knf-menus-override", function(ws)
    local menus = require("pide.menus")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(thread.create({ ws_id = ws.id, title = "OverrideTarget" }))
    assert(ui.open_thread(th.id))

    local before_count = #menus.list_items({ thread_id = th.id, thread = th })
    local called = nil
    menus.register_action({
      id = "new_thread",
      label = "New Thread",
      group = "thread",
      order = 10,
      handler = function(ctx)
        called = ctx.thread_id
      end,
    })

    helpers.assert_eq(#menus.list_items({ thread_id = th.id, thread = th }), before_count)
    local handle = assert(menus.open_more_menu(th.id))
    handle.confirm()
    helpers.assert_eq(called, th.id)
  end)
end)

suite.test(
  "ui.floats.open_picker dispatches item shortcut keys and preserves reserved keys",
  function()
    helpers.with_workspace({
      prefix = "knf-picker-keys",
      create_repo = false,
      open_default = false,
    }, function()
      local ui = require("pide.ui")

      local picked = nil
      local handle = ui.floats.open_picker({
        title = "Shortcut Test",
        items = {
          { id = "first", key = "j", label = "First (reserved j)" },
          { id = "second", key = "x", label = "Second (x)" },
        },
        on_select = function(item)
          picked = item.id
        end,
      })

      vim.api.nvim_feedkeys("j", "x", false)
      helpers.assert_eq(handle.is_open(), true)
      helpers.assert_eq(picked, nil)
      helpers.assert_eq(vim.api.nvim_win_get_cursor(handle.win)[1], 2)

      vim.api.nvim_feedkeys("x", "x", false)
      helpers.assert_eq(handle.is_open(), false)
      helpers.assert_eq(picked, "second")
    end)
  end
)

suite.test("Left Nav X stops bound subagent run and notifies when no run is bound", function()
  with_workspace("knf-nav-stop-run", function(ws)
    local subagents = require("pide.subagents")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local notices = {}
    vim.notify = function(msg)
      table.insert(notices, tostring(msg))
    end

    local run = assert(subagents.spawn({ goal = "HOLD:nav-stop" }, { source_workspace_id = ws.id }))
    local th_bound = assert(thread.create({ ws_id = ws.id, title = "BoundNav" }))
    assert(thread.bind_run(run.run_id, th_bound.id))
    local th_plain = assert(thread.create({ ws_id = ws.id, title = "PlainNav" }))

    local panel = assert(ui.open_nav())
    vim.api.nvim_set_current_win(panel.win)

    vim.api.nvim_feedkeys("X", "x", false)
    helpers.assert_eq(subagents.status(run.run_id), "cancelled")
    helpers.assert_eq(thread.binding_for_thread(th_bound.id), nil)
    helpers.assert_contains(notices[#notices], run.run_id)

    vim.api.nvim_feedkeys("jX", "x", false)
    helpers.assert_contains(notices[#notices], "No active subagent run")
    assert(th_plain.id ~= nil)
  end)
end)

suite.test(
  "Thread buffer X stops bound subagent run via th.run_id and notifies when inactive",
  function()
    with_workspace("knf-thread-buf-stop-run", function(ws)
      local subagents = require("pide.subagents")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local notices = {}
      vim.notify = function(msg)
        table.insert(notices, tostring(msg))
      end

      local run =
        assert(subagents.spawn({ goal = "HOLD:buf-stop" }, { source_workspace_id = ws.id }))
      local th = assert(thread.create({ ws_id = ws.id, title = "BoundBuf", run_id = run.run_id }))
      assert(ui.open_thread(th.id))

      local layout = assert(ui.current_thread_windows())
      vim.api.nvim_set_current_win(layout.twin)

      vim.api.nvim_feedkeys("X", "x", false)
      helpers.assert_eq(subagents.status(run.run_id), "cancelled")
      helpers.assert_contains(notices[#notices], run.run_id)

      vim.api.nvim_feedkeys("X", "x", false)
      helpers.assert_contains(notices[#notices], "No active subagent run")
    end)
  end
)

suite.test(
  "Shelf switches Queue and Background via <Tab>, 1, 2, and API preserving window and height",
  function()
    with_workspace("knf-shelf-pages", function(_, repo)
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local tab1 = vim.api.nvim_get_current_tabpage()

      local shelf = assert(ui.toggle_queue_shelf())
      helpers.assert_eq(vim.api.nvim_buf_get_name(shelf.buf), "pide://queue/" .. tostring(tab1))
      helpers.assert_contains(vim.wo[shelf.win].winbar, "[Queue]")
      local saved_height = vim.api.nvim_win_get_height(shelf.win)

      local tab_key = vim.api.nvim_replace_termcodes("<Tab>", true, false, true)
      vim.api.nvim_feedkeys(tab_key, "x", false)
      local bg_shelf = assert(ui.current_queue_shelf())
      helpers.assert_eq(bg_shelf.win, shelf.win)
      helpers.assert_eq(
        vim.api.nvim_buf_get_name(bg_shelf.buf),
        "pide://background/" .. tostring(tab1)
      )
      helpers.assert_contains(vim.wo[bg_shelf.win].winbar, "[Background]")
      helpers.assert_eq(vim.api.nvim_win_get_height(bg_shelf.win), saved_height)

      vim.api.nvim_feedkeys(tab_key, "x", false)
      helpers.assert_eq(ui.current_shelf_page(), "queue")
      vim.api.nvim_feedkeys("2", "x", false)
      helpers.assert_eq(ui.current_shelf_page(), "background")
      vim.api.nvim_feedkeys("1", "x", false)
      helpers.assert_eq(ui.current_shelf_page(), "queue")

      local switched = assert(ui.switch_shelf_page("background"))
      helpers.assert_eq(switched.page, "background")
    end)
  end
)

suite.test("Shelf restores focus on q and cleans up both page buffers on TabClosed", function()
  with_workspace("knf-shelf-tabclosed", function(_, repo)
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local code_win = vim.api.nvim_get_current_win()
    local switched = assert(ui.open_background_shelf())
    vim.api.nvim_set_current_win(switched.win)
    vim.api.nvim_feedkeys("q", "x", false)
    helpers.assert_eq(ui.current_queue_shelf(), nil)
    helpers.assert_eq(vim.api.nvim_get_current_win(), code_win)

    vim.cmd("tabnew")
    local tab2 = vim.api.nvim_get_current_tabpage()
    local t2_queue = assert(ui.toggle_queue_shelf())
    local t2_bg = assert(ui.switch_shelf_page("background"))
    helpers.assert_eq(vim.api.nvim_buf_is_valid(t2_queue.buf), true)
    helpers.assert_eq(vim.api.nvim_buf_is_valid(t2_bg.buf), true)
    vim.cmd("tabclose!")
    helpers.assert_eq(ui.current_queue_shelf(tab2), nil)
    helpers.assert_eq(vim.api.nvim_buf_is_valid(t2_queue.buf), false)
    helpers.assert_eq(vim.api.nvim_buf_is_valid(t2_bg.buf), false)
  end)
end)

suite.test("ui.push_view and pop_view preserve the active Shelf page", function()
  with_workspace("knf-shelf-view-stack", function(_, repo)
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local tab = vim.api.nvim_get_current_tabpage()
    local shelf = assert(ui.open_background_shelf())
    helpers.assert_eq(shelf.page, "background")

    ui.push_view({ kind = "temp", name = "pide://temp", lines = { "temp" } })
    assert(ui.pop_view())

    local after = assert(ui.current_queue_shelf())
    helpers.assert_eq(after.page, "background")
    helpers.assert_eq(vim.api.nvim_buf_get_name(after.buf), "pide://background/" .. tostring(tab))
  end)
end)

suite.test(":PideBackground opens the Shelf on the Background page", function()
  with_workspace("knf-cmd-background", function(_, repo)
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local tab = vim.api.nvim_get_current_tabpage()

    vim.cmd("PideBackground")
    local cmd_shelf = assert(ui.current_queue_shelf())
    helpers.assert_eq(cmd_shelf.page, "background")
    helpers.assert_eq(
      vim.api.nvim_buf_get_name(cmd_shelf.buf),
      "pide://background/" .. tostring(tab)
    )
    assert(ui.close_queue_shelf())
  end)
end)

suite.test("transcript r withdraw warns and keeps queue when clear_queue fails", function()
  helpers.with_workspace({
    prefix = "knf-withdraw-fail",
    skip_git_cache_refresh = true,
    files = { ["app.lua"] = { "initial" } },
    reply_rules = {
      command_faults = {
        clear_queue = {
          { action = "reject", error = "queue locked" },
        },
      },
    },
  }, function()
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local notes = {}
    vim.notify = function(msg, level)
      table.insert(notes, { msg = tostring(msg), level = level })
    end

    local th = assert(ui.open_thread())
    assert(thread.send(th.id, "HOLD:ui-withdraw-fail"))
    assert(thread.send(th.id, { text = "queued-a" }))
    assert(thread.send(th.id, { text = "queued-b" }))

    local twin = assert(ui.current_thread_windows()).twin
    vim.api.nvim_set_current_win(twin)
    vim.api.nvim_feedkeys("r", "x", false)

    helpers.assert_eq(#th.queue.follow_up, 2)
    helpers.assert_eq(ui.buffers.composer_text(th.id), "")
    local last_note = assert(notes[#notes])
    helpers.assert_eq(last_note.level, vim.log.levels.WARN)
    helpers.assert_contains(last_note.msg, "Withdraw failed:")
    assert(not last_note.msg:find("Withdrew", 1, true))
    assert(thread.abort(th.id))
  end)
end)

suite.test("Queue Shelf displays actual steeringMode and followUpMode from Pi get_state", function()
  helpers.with_workspace({
    prefix = "knf-shelf-modes",
    skip_git_cache_refresh = true,
    files = { ["app.lua"] = { "initial" } },
    reply_rules = {
      steering_mode = "all",
      follow_up_mode = "one-at-a-time",
    },
  }, function()
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    local shelf = assert(ui.toggle_queue_shelf())
    helpers.assert_contains(
      helpers.buf_text(shelf.buf),
      "Modes: steer=unknown · follow-up=unknown"
    )

    assert(thread.send(th.id, "HOLD:modes"))
    helpers.wait_for(function()
      return helpers
        .buf_text(shelf.buf)
        :find("Modes: steer=all · follow-up=one-at-a-time", 1, true) ~= nil
    end, 2000, "Queue Shelf must display actual steeringMode and followUpMode from get_state")

    assert(thread.abort(th.id))
  end)
end)

suite.test("Queue Shelf falls back to unknown when Pi get_state omits queue modes", function()
  helpers.with_workspace({
    prefix = "knf-shelf-modes-unknown",
    skip_git_cache_refresh = true,
    files = { ["app.lua"] = { "initial" } },
    reply_rules = {
      omit_queue_modes = true,
    },
  }, function()
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    assert(thread.send(th.id, "HOLD:modes-unk"))
    local shelf = assert(ui.toggle_queue_shelf())
    helpers.assert_contains(
      helpers.buf_text(shelf.buf),
      "Modes: steer=unknown · follow-up=unknown"
    )
    assert(thread.abort(th.id))
  end)
end)

suite.test("ui.floats closing one float keeps sibling indexed and closes idempotently", function()
  helpers.with_workspace({
    prefix = "knf-floats-sibling",
    create_repo = false,
    open_default = false,
  }, function()
    local ui = require("pide.ui")

    local tab1 = vim.api.nvim_get_current_tabpage()
    local f1_closed = 0
    local f1 = ui.floats.open({
      lines = { "float-1" },
      on_close = function()
        f1_closed = f1_closed + 1
      end,
    })
    local f2 = ui.floats.open({ lines = { "float-2" } })
    helpers.assert_eq(#ui.floats.active_floats(tab1), 2)

    f1.close()
    f1.close()
    helpers.assert_eq(f1_closed, 1)
    local remaining = ui.floats.active_floats(tab1)
    helpers.assert_eq(#remaining, 1)
    helpers.assert_eq(remaining[1], f2)
    f2.close()
  end)
end)

suite.test(
  "ui.floats cross-tab close does not restore focus across tabpages or to dead origin",
  function()
    helpers.with_workspace({
      prefix = "knf-floats-crosstab",
      create_repo = false,
      open_default = false,
    }, function()
      local ui = require("pide.ui")

      local tab1 = vim.api.nvim_get_current_tabpage()
      local f2_closed = 0
      local f1 = ui.floats.open({ lines = { "float-1" } })
      local f2 = ui.floats.open({
        lines = { "float-2" },
        on_close = function()
          f2_closed = f2_closed + 1
        end,
      })
      f1.close()

      vim.cmd("tabnew")
      local tab2 = vim.api.nvim_get_current_tabpage()
      local tab2_win = vim.api.nvim_get_current_win()
      f2.close({ restore_focus = true })
      f2.close({ restore_focus = true })
      helpers.assert_eq(f2_closed, 1)
      helpers.assert_eq(#ui.floats.active_floats(tab1), 0)
      helpers.assert_eq(vim.api.nvim_get_current_tabpage(), tab2)
      helpers.assert_eq(vim.api.nvim_get_current_win(), tab2_win)
    end)
  end
)

suite.test(
  "ui.floats tabclose prunes surviving float after an earlier same-tab float closed",
  function()
    helpers.with_workspace({
      prefix = "knf-floats-tabclose",
      create_repo = false,
      open_default = false,
    }, function()
      local ui = require("pide.ui")

      local tab1_win = vim.api.nvim_get_current_win()
      vim.cmd("tabnew")
      local tab2 = vim.api.nvim_get_current_tabpage()
      local f1_closed, f2_closed = 0, 0
      local f1 = ui.floats.open({
        lines = { "tab2-f1" },
        on_close = function()
          f1_closed = f1_closed + 1
        end,
      })
      local f2 = ui.floats.open({
        lines = { "tab2-f2" },
        on_close = function()
          f2_closed = f2_closed + 1
        end,
      })
      f1.close()
      helpers.assert_eq(#ui.floats.active_floats(tab2), 1)
      helpers.assert_eq(f1_closed, 1)

      vim.cmd("tabclose!")
      helpers.assert_eq(f2.is_open(), false)
      helpers.assert_eq(f2_closed, 1)
      helpers.assert_eq(#ui.floats.active_floats(tab2), 0)
      helpers.assert_eq(vim.api.nvim_get_current_win(), tab1_win)
    end)
  end
)

suite.test("Queue Shelf D confirmation shows both lane counts and defaults to Cancel", function()
  with_workspace("knf-shelf-clear-cancel", function()
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    ui.buffers.set_composer_text(th.id, "keep-me")
    assert(thread.send(th.id, "HOLD:shelf-D"))
    assert(thread.send(th.id, { text = "s-item-1" }, { steer = true }))
    assert(thread.send(th.id, { text = "f-item-1" }))
    assert(thread.send(th.id, { text = "f-item-2" }))

    assert(ui.toggle_queue_shelf() ~= nil)
    vim.api.nvim_feedkeys("D", "x", false)
    local picker = assert(ui.floats.active_floats()[1], "D must open confirmation float")
    local picker_text = helpers.buf_text(picker.buf)
    helpers.assert_contains(picker_text, "Cancel")
    helpers.assert_contains(picker_text, "1 steer, 2 follow-up")

    picker.confirm()
    helpers.assert_eq(#ui.floats.active_floats(), 0)
    helpers.assert_eq({ #th.queue.steering, #th.queue.follow_up }, { 1, 2 })
    helpers.assert_eq(ui.buffers.composer_text(th.id), "keep-me")
    assert(thread.abort(th.id))
  end)
end)

suite.test(
  "Queue Shelf D confirmation clears user lanes on y while preserving system queue and draft",
  function()
    with_workspace("knf-shelf-clear-yes", function()
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local notes = {}
      vim.notify = function(msg, level)
        table.insert(notes, { msg = tostring(msg), level = level })
      end

      local th = assert(ui.open_thread())
      ui.buffers.set_composer_text(th.id, "keep-me")
      table.insert(th.queue.system, { id = "sys-d", text = "keep-system" })
      local _ = assert(thread.send(th.id, "HOLD:shelf-D-yes"))
      _ = assert(thread.send(th.id, { text = "s-item-1" }, { steer = true }))
      _ = assert(thread.send(th.id, { text = "f-item-1" }))
      _ = assert(thread.send(th.id, { text = "f-item-2" }))

      local shelf = assert(ui.toggle_queue_shelf())
      vim.api.nvim_feedkeys("D", "x", false)
      helpers.assert_eq(#ui.floats.active_floats(), 1)
      vim.api.nvim_feedkeys("y", "x", false)

      helpers.assert_eq(#ui.floats.active_floats(), 0)
      helpers.assert_eq({ #th.queue.steering, #th.queue.follow_up }, { 0, 0 })
      helpers.assert_eq(th.queue.system[1].id, "sys-d")
      helpers.assert_eq(ui.buffers.composer_text(th.id), "keep-me")
      helpers.assert_contains(helpers.buf_text(shelf.buf), "(queue empty)")
      local last = assert(notes[#notes])
      helpers.assert_contains(last.msg, "Cleared 3 queued user item")
      _ = assert(thread.abort(th.id))
    end)
  end
)

suite.test(
  "Queue Shelf isolates historical items as read-only on r/d/m/D and allows y copy",
  function()
    helpers.with_workspace({
      prefix = "knf-shelf-hist-readonly",
      skip_git_cache_refresh = true,
      files = { ["app.lua"] = { "initial" } },
    }, function(ctx)
      local ui = require("pide.ui")

      local th = seed_restored_historical_thread(ctx, "HistShelf", "hist-readonly-item")
      helpers.assert_eq(#th.historical_queue, 1)

      local notes = {}
      vim.notify = function(msg, level)
        table.insert(notes, { msg = tostring(msg), level = level })
      end

      assert(ui.open_thread(th.id))
      local shelf = assert(ui.toggle_queue_shelf())
      for idx, line in ipairs(vim.api.nvim_buf_get_lines(shelf.buf, 0, -1, false)) do
        if line:find("hist-readonly-item", 1, true) then
          vim.api.nvim_win_set_cursor(shelf.win, { idx, 0 })
          break
        end
      end

      for _, key in ipairs({ "r", "d", "m" }) do
        vim.api.nvim_feedkeys(key, "x", false)
        helpers.assert_contains(assert(notes[#notes]).msg, "read-only")
      end
      vim.api.nvim_feedkeys("D", "x", false)
      helpers.assert_eq(#ui.floats.active_floats(), 0)
      helpers.assert_contains(assert(notes[#notes]).msg, "No active user queue items")
      vim.api.nvim_feedkeys("y", "x", false)
      helpers.assert_eq(vim.fn.getreg('"'), "hist-readonly-item")
      helpers.assert_eq(#th.historical_queue, 1)
    end)
  end
)

suite.test(
  "Queue Shelf D warns with remaining unknown IDs on partial clear and preserves history",
  function()
    helpers.with_workspace({
      prefix = "knf-shelf-partial-clear",
      skip_git_cache_refresh = true,
      files = { ["app.lua"] = { "initial" } },
      reply_rules = {
        command_faults = {
          clear_queue = {
            {
              action = "accept",
              rewrite_removed = {
                steering = {},
                followUp = { "live-ok", "rewritten-other" },
              },
            },
          },
        },
      },
    }, function(ctx)
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local th = seed_restored_historical_thread(ctx, "PartialShelf", "hist-preserve-item")
      local notes = {}
      vim.notify = function(msg, level)
        table.insert(notes, { msg = tostring(msg), level = level })
      end

      local _ = assert(ui.open_thread(th.id))
      local shelf = assert(ui.toggle_queue_shelf())
      _ = assert(thread.send(th.id, "HOLD:partial-shelf"))
      _ = assert(thread.send(th.id, { text = "live-ok" }))
      local q_unk = assert(thread.send(th.id, { text = "live-unk" }))
      helpers.wait_for(function()
        return helpers.buf_text(shelf.buf):find("live-unk", 1, true) ~= nil
      end, 500, "Queue Shelf should render live items")

      vim.api.nvim_feedkeys("D", "x", false)
      helpers.assert_eq(#ui.floats.active_floats(), 1)
      vim.api.nvim_feedkeys("y", "x", false)

      helpers.assert_eq(#th.queue.follow_up, 1)
      helpers.assert_eq(th.queue.follow_up[1].id, q_unk.item.id)
      helpers.assert_eq(th.queue.follow_up[1].phase, "unknown")
      helpers.assert_eq(th.historical_queue[1].text, "hist-preserve-item")
      local last = assert(notes[#notes])
      helpers.assert_eq(last.level, vim.log.levels.WARN)
      helpers.assert_contains(last.msg, "remaining/unknown:")
      helpers.assert_contains(last.msg, q_unk.item.id)
      helpers.assert_contains(helpers.buf_text(shelf.buf), "[unknown:")
      _ = assert(thread.abort(th.id))
    end)
  end
)

suite.test("Nav / search filters by workspace name and restores list on search Esc", function()
  with_workspace("knf-nav-filter-ws", function(ws, repo, run_dir)
    local thread = require("pide.thread")
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local ws2 = assert(workspace.create_managed({
      source_root = ws.root,
      name = "ReleaseBranch",
      branch = "feat/release-branch",
      worktree_base = run_dir .. "/worktrees",
      silent = true,
    }))
    assert(thread.create({ ws_id = ws.id, title = "AlphaTask" }))
    local th2 = assert(thread.create({ ws_id = ws2.id, title = "BetaDeploy" }))

    local nav = assert(ui.open_nav())
    vim.api.nvim_set_current_win(nav.win)

    vim.api.nvim_feedkeys("/", "x", false)
    local search_float = assert(ui.floats.active_floats()[1])
    vim.api.nvim_buf_set_lines(search_float.buf, 0, -1, false, { "ReleaseBranch" })
    vim.api.nvim_exec_autocmds("TextChangedI", { buffer = search_float.buf })
    local ws_filtered = helpers.buf_text(nav.buf)
    helpers.assert_contains(ws_filtered, "BetaDeploy")
    assert(not ws_filtered:find("AlphaTask", 1, true))
    search_float.submit()
    helpers.assert_eq(ui.selected_nav_thread_id(), th2.id)

    vim.api.nvim_set_current_win(nav.win)
    vim.api.nvim_feedkeys("/", "x", false)
    local esc_float = assert(ui.floats.active_floats()[1])
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "x", false)
    helpers.assert_eq(esc_float.is_open(), false)
    helpers.assert_contains(helpers.buf_text(nav.buf), "AlphaTask")
  end)
end)

suite.test(
  "PideThreadSearch filters by status, Nav Esc clears filter first, and q closes search float",
  function()
    with_workspace("knf-nav-filter-status", function(ws, repo)
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      assert(thread.create({ ws_id = ws.id, title = "AlphaTask" }))
      local th3 = assert(thread.create({ ws_id = ws.id, title = "GammaWatch" }))
      assert(thread.send(th3.id, "HOLD:status-filter"))

      local nav = assert(ui.open_nav())
      vim.cmd("PideThreadSearch running")
      local status_text = helpers.buf_text(nav.buf)
      helpers.assert_contains(status_text, "GammaWatch")
      assert(not status_text:find("AlphaTask", 1, true))

      vim.api.nvim_set_current_win(nav.win)
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "x", false)
      helpers.assert_eq(ui.is_nav_open(), true)
      helpers.assert_contains(helpers.buf_text(nav.buf), "AlphaTask")

      vim.api.nvim_set_current_win(nav.win)
      vim.api.nvim_feedkeys("/", "x", false)
      local open_search = assert(ui.floats.active_floats()[1])
      vim.cmd("stopinsert")
      vim.api.nvim_set_current_win(nav.win)
      vim.api.nvim_feedkeys("q", "x", false)
      helpers.assert_eq(open_search.is_open(), false)
      helpers.assert_eq(ui.is_nav_open(), false)

      assert(thread.stop(th3.id))
    end)
  end
)

suite.test("Thread Nav R and :PideThreadRename rename resolved Threads", function()
  with_workspace("knf-nav-rename", function(ws, repo)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local th1 = assert(thread.create({ ws_id = ws.id, title = "AlphaTask" }))
    local th2 = assert(thread.create({ ws_id = ws.id, title = "BetaDeploy" }))

    local cmds = vim.api.nvim_get_commands({})
    assert(cmds.PideThreadSearch ~= nil)
    assert(cmds.PideThreadRename ~= nil)
    assert(cmds.PideThreadDelete ~= nil)
    helpers.assert_eq(cmds.PideThreadDelete.bang, false)

    local nav = assert(ui.open_nav())
    vim.cmd("PideThreadSearch BetaDeploy")
    helpers.assert_eq(ui.selected_nav_thread_id(), th2.id)

    vim.api.nvim_set_current_win(nav.win)
    vim.api.nvim_feedkeys("R", "x", false)
    local rename_float = assert(ui.floats.active_floats()[1])
    vim.api.nvim_buf_set_lines(rename_float.buf, 0, -1, false, { "BetaRenamed" })
    rename_float.submit()
    helpers.assert_eq(th2.title, "BetaRenamed")
    helpers.assert_eq(th1.title, "AlphaTask")

    vim.cmd("PideThreadSearch AlphaTask")
    vim.cmd("PideThreadRename AlphaCmdTitle")
    helpers.assert_eq(th1.title, "AlphaCmdTitle")
  end)
end)

suite.test("Thread Nav D delete confirmation defaults to Cancel and removes on confirm", function()
  with_workspace("knf-nav-delete", function(ws, repo)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local th1 = assert(thread.create({ ws_id = ws.id, title = "AlphaTask" }))
    local th2 = assert(thread.create({ ws_id = ws.id, title = "BetaRenamed" }))

    local nav = assert(ui.open_nav())
    vim.cmd("PideThreadSearch BetaRenamed")
    vim.api.nvim_set_current_win(nav.win)
    vim.api.nvim_feedkeys("D", "x", false)
    local confirm_cancel = assert(ui.floats.active_floats()[1])
    local confirm_body = helpers.buf_text(confirm_cancel.buf)
    helpers.assert_contains(confirm_body, "BetaRenamed")
    helpers.assert_contains(confirm_body, "draft")
    helpers.assert_contains(confirm_body, "JSONL session files")
    helpers.assert_contains(confirm_body, "worktrees")
    confirm_cancel.confirm()
    assert(thread.get(th2.id) ~= nil, "default selection must be Cancel")

    vim.api.nvim_set_current_win(nav.win)
    vim.api.nvim_feedkeys("D", "x", false)
    local confirm_del = assert(ui.floats.active_floats()[1])
    pick_line_matching(confirm_del, "Remove Thread from list")
    helpers.assert_eq(thread.get(th2.id), nil)
    assert(thread.get(th1.id) ~= nil)
  end)
end)

suite.run()
