local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local function with_workspace(prefix, fn)
  helpers.with_workspace({ prefix = prefix or "knf" }, function(ctx)
    fn(ctx.ws, ctx.repo, ctx.run_dir)
  end)
end

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test("code buffer preserves native Vim keys and validates leader prefix", function()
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

test("leader guide dismisses cleanly on unmatched exits and dispatches valid keys", function()
  with_workspace("knf-guide", function(_, repo)
    local keys = require("pide.keys")
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local code_win = vim.api.nvim_get_current_win()
    local code_buf = vim.api.nvim_get_current_buf()

    local guide = keys.arm_leader_seq()
    assert(keys.is_armed() and guide.is_open())

    vim.api.nvim_feedkeys("x", "x", false)
    assert(not keys.is_armed() and vim.api.nvim_get_current_win() == code_win)
    assert(vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1] == "local a = 1")

    keys.arm_leader_seq()
    vim.api.nvim_feedkeys("dj", "x", false)
    assert(
      not keys.is_armed() and vim.fn.mode() == "n" and vim.api.nvim_buf_line_count(code_buf) == 4
    )

    keys.arm_leader_seq()
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "x", false)
    assert(not keys.is_armed() and vim.api.nvim_get_current_win() == code_win)

    keys.arm_leader_seq()
    vim.api.nvim_feedkeys("a", "x", false)
    assert(not keys.is_armed() and ui.active_thread_id() ~= nil)

    keys.arm_leader_seq()
    assert(ui.activate_tab(1) and not keys.is_armed())
  end)
end)

test("left Thread Nav live-refreshes, navigates threads, and cleans up on TabClosed", function()
  with_workspace("knf-nav", function(ws, repo)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local tab1 = vim.api.nvim_get_current_tabpage()
    local th1 = assert(thread.create({ ws_id = ws.id, title = "Alpha" }))
    local panel = assert(ui.toggle_nav())
    assert(ui.is_nav_open(tab1) == true and vim.wo[panel.win].winfixbuf == true)

    local th2 = assert(thread.create({ ws_id = ws.id, title = "Beta" }))
    helpers.wait_for(function()
      return helpers.buf_text(panel.buf):find("Beta", 1, true) ~= nil
    end, 200, "open nav must live-refresh on thread creation")

    assert(ui.open_thread(th1.id) and vim.api.nvim_win_get_buf(panel.win) == panel.buf)

    vim.api.nvim_set_current_win(panel.win)
    vim.api.nvim_feedkeys("j", "x", false)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
    assert(ui.active_thread_id() == th2.id and ui.current_nav() == nil)

    assert(ui.activate_tab(1))
    local code_win = vim.api.nvim_get_current_win()
    assert(ui.toggle_nav() ~= nil)
    vim.api.nvim_feedkeys("q", "x", false)
    assert(ui.current_nav() == nil and vim.api.nvim_get_current_win() == code_win)

    vim.cmd("tabnew")
    local tab2 = vim.api.nvim_get_current_tabpage()
    local tab2_nav = assert(ui.toggle_nav())
    vim.cmd("tabclose!")
    assert(ui.is_nav_open(tab2) == false and not vim.api.nvim_buf_is_valid(tab2_nav.buf))
  end)
end)

test(
  "Queue Shelf live-refreshes, withdraws via rollback, restores focus, and cleans up on TabClosed",
  function()
    with_workspace("knf-queue", function()
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local th = assert(ui.open_thread())
      table.insert(th.queue.system, { id = "sys-keep", text = "background status" })
      assert(thread.send(th.id, "HOLD:2"))
      assert(thread.send(th.id, { text = "queued followup item", refs = { "app.lua:1-2" } }))

      local twin = assert(ui.current_thread_windows()).twin
      vim.api.nvim_set_current_win(twin)

      local shelf = assert(ui.toggle_queue_shelf())
      assert(vim.wo[shelf.win].winfixbuf == true and vim.wo[shelf.win].winfixheight == true)

      assert(
        thread.send(th.id, { text = "queued steer item", refs = { "app.lua:3" } }, { steer = true })
      )
      helpers.wait_for(function()
        return helpers.buf_text(shelf.buf):find("queued steer item", 1, true) ~= nil
      end, 200, "open Queue Shelf must live-refresh on enqueue")

      local lines = helpers.buf_text(shelf.buf)
      assert(lines:find("queued followup item", 1, true))
      assert(not lines:find("background status", 1, true))

      vim.api.nvim_feedkeys("r", "x", false)
      assert(ui.buffers.composer_text(th.id):find("queued steer item", 1, true))
      assert(th.composer_refs[1] == "app.lua:3")
      assert(#th.queue.system == 1 and th.queue.system[1].id == "sys-keep")

      vim.api.nvim_feedkeys("q", "x", false)
      assert(ui.current_queue_shelf() == nil and vim.api.nvim_get_current_win() == twin)
      assert(thread.stop(th.id))

      vim.cmd("tabnew")
      local tab2 = vim.api.nvim_get_current_tabpage()
      local tab2_shelf = assert(ui.toggle_queue_shelf())
      vim.cmd("tabclose!")
      assert(ui.current_queue_shelf(tab2) == nil and not vim.api.nvim_buf_is_valid(tab2_shelf.buf))
    end)
  end
)

test(
  "selection quick-ask starts in Insert mode, handles 'q', captures Base prefix, keeps focus",
  function()
    with_workspace("knf-selask", function(ws, repo)
      local keys = require("pide.keys")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local code_win = vim.api.nvim_get_current_win()
      local code_buf = vim.api.nvim_get_current_buf()

      vim.b[code_buf].pide_diff_side = "base"
      assert(
        ui.capture_selection_ref({ buf = code_buf, start_line = 2, end_line = 4 })
          == "Base:app.lua:2-4"
      )
      vim.b[code_buf].pide_diff_side = nil

      local th = assert(thread.create({ ws_id = ws.id, title = "Target" }))
      keys.arm_leader_seq({ start_line = 2, end_line = 4, visual = true })
      local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
      vim.api.nvim_feedkeys("squick question" .. cr, "tx", false)
      assert(#ui.floats.active_floats() == 0)
      assert(vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1] == "local a = 1")

      assert(vim.api.nvim_get_current_win() == code_win)
      assert(ui.current_queue_shelf() == nil)
      helpers.wait_for(function()
        return th.status == "unread" and #th.messages >= 2
      end, 3000)
      assert(th.messages[1].text:find("app.lua:2-4", 1, true))
      assert(th.messages[1].text:find("quick question", 1, true))

      assert(thread.send(th.id, "HOLD:2"))
      keys.arm_leader_seq({ start_line = 1, end_line = 2, visual = true })
      keys.dispatch_key("S")
      local steer_handle = assert(ui.floats.active_floats()[1])
      vim.api.nvim_buf_set_lines(steer_handle.buf, 0, -1, false, { "redirect now" })
      steer_handle.submit()

      assert(vim.api.nvim_get_current_win() == code_win)
      assert(#th.queue.steering == 1 and th.queue.steering[1].refs[1] == "app.lua:1-2")

      -- Closing an open Insert-mode input float via activate_tab must clear pending startinsert!.
      assert(ui.open_thread(th.id))
      assert(ui.activate_tab(1))
      local code_before = vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1]
      keys.arm_leader_seq({ start_line = 1, end_line = 1 })
      keys.dispatch_key("s")
      assert(#ui.floats.active_floats() == 1)
      assert(ui.activate_tab(1))
      assert(#ui.floats.active_floats() == 0)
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

test("model picker isolates Thread config and winbar menu creates Thread", function()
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
    assert(vim.wo[layout.twin].winbar:find("_click_more_menu", 1, true))
    assert(vim.wo[layout.twin].winbar:find("Comments(2)", 1, true))
    assert(vim.wo[layout.cwin].winbar:find("_click_model_picker", 1, true))

    vim.api.nvim_set_current_win(layout.twin)
    vim.api.nvim_feedkeys(".", "x", false)
    local kb_menu = assert(ui.floats.active_floats()[1])
    local menu_text = helpers.buf_text(kb_menu.buf)
    assert(menu_text:find("Fork", 1, true) and menu_text:find("Merge", 1, true))
    kb_menu.confirm()
    assert(#thread.list(ws.id) == 3)

    assert(ui.open_thread(th1.id))
    local picker = assert(menus.open_model_picker(th1.id))
    picker.confirm()
    assert(th1.model == "claude-sonnet-4-5" and th2.model == "keep-other-model")
  end)
end)

test(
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
      local picker_lines = vim.api.nvim_buf_get_lines(picker.buf, 0, -1, false)
      local max_row = nil
      for i, line in ipairs(picker_lines) do
        if line:find("thinking: max", 1, true) then
          max_row = i
          break
        end
      end
      assert(max_row ~= nil)
      vim.api.nvim_win_set_cursor(picker.win, { max_row, 0 })
      picker.confirm()
      assert(th.thinking == "max")
      local layout = assert(ui.current_thread_windows())
      assert(vim.wo[layout.cwin].winbar:find("(max)", 1, true))

      local model_picker = assert(menus.open_model_picker(th.id))
      model_picker.confirm()
      assert(th.model == "claude-sonnet-4-5")

      local refreshed = assert(menus.open_model_picker(th.id))
      local refreshed_text = helpers.buf_text(refreshed.buf)
      assert(refreshed_text:find("thinking: high", 1, true))
      assert(not refreshed_text:find("thinking: max", 1, true))
      assert(not refreshed_text:find("thinking: xhigh", 1, true))
      refreshed.close()

      assert(thread.set_model(th.id, "anthropic", "claude-opus-4-5"))
      local opus_picker = assert(menus.open_model_picker(th.id))
      assert(helpers.buf_text(opus_picker.buf):find("thinking: max", 1, true))
      opus_picker.close()
    end)
  end
)

test("ui.floats prunes closed tabpage floats on TabClosed", function()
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
    assert(not tab2_float.is_open() and tab2_closed == 1)
    assert(tab1_float.is_open() and #ui.floats.active_floats() == 1)

    tab1_float.close()
    assert(#ui.floats.active_floats() == 0 and vim.api.nvim_get_current_win() == tab1_win)
  end)
end)

test(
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
      assert(
        table.concat(calls, ",") == "beforeA,beforeB,afterA,afterB",
        "snapshot dispatch must still call a listener unsubscribed mid-dispatch, got: "
          .. table.concat(calls, ",")
      )
    end)
  end
)

test(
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

      assert(
        table.concat(calls, ",") == "A,B",
        "snapshot dispatch must still call a listener unsubscribed mid-dispatch, got: "
          .. table.concat(calls, ",")
      )
    end)
  end
)

test(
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
      assert(
        table.concat(calls, ",") == "A,C",
        "mid-dispatch unsubscribed listener must be skipped this round, got: "
          .. table.concat(calls, ",")
      )

      vim.cmd("tabnew")
      vim.cmd("tabclose!")
      assert(
        table.concat(calls, ",") == "A,C,A,C",
        "later rounds must not revive the unsubscribed listener, got: " .. table.concat(calls, ",")
      )
    end)
  end
)

test(
  "menus registry supports idempotent registration, deterministic ordering, and reset",
  function()
    local menus = require("pide.menus")
    menus.reset()

    local initial_ids = {}
    for _, item in ipairs(menus.list_items()) do
      table.insert(initial_ids, item.id)
    end
    local expected_defaults = table.concat({
      "new_thread",
      "fork",
      "merge",
      "steer",
      "interrupt",
      "compact",
      "thread_tree",
      "model",
      "attach_image",
      "plan",
      "create_subagent",
      "split_skill",
      "review_scope",
      "workspace_attach",
      "workspace_rename",
      "workspace_archive",
      "workspace_restore",
      "workspace_handoff",
      "create_pr",
    }, ",")
    assert(
      table.concat(initial_ids, ",") == expected_defaults,
      "default menu order changed: " .. table.concat(initial_ids, ",")
    )

    menus.register_item({
      id = "zeta_action",
      label = "Zeta",
      group = "z_custom",
      handler = function() end,
    })
    menus.register_action({
      id = "alpha_action",
      label = "Alpha",
      group = "a_custom",
      handler = function() end,
    })
    menus.register_item({
      id = "custom_thread_item",
      key = "c",
      label = "Custom thread action",
      group = "thread",
      order = 25,
      handler = function() end,
    })
    -- Re-register idempotently with updated label; position and count must stay stable.
    menus.register_item({
      id = "custom_thread_item",
      key = "c",
      label = "Custom thread action (updated)",
      group = "thread",
      order = 25,
      handler = function() end,
    })

    local ids = {}
    local custom_label = nil
    for _, item in ipairs(menus.list_items()) do
      table.insert(ids, item.id)
      if item.id == "custom_thread_item" then
        custom_label = item.label
      end
    end
    assert(custom_label == "Custom thread action (updated)")
    local expected_ids = table.concat({
      "new_thread",
      "fork",
      "custom_thread_item",
      "merge",
      "steer",
      "interrupt",
      "compact",
      "thread_tree",
      "model",
      "attach_image",
      "plan",
      "create_subagent",
      "split_skill",
      "review_scope",
      "workspace_attach",
      "workspace_rename",
      "workspace_archive",
      "workspace_restore",
      "workspace_handoff",
      "create_pr",
      "alpha_action",
      "zeta_action",
    }, ",")
    assert(
      table.concat(ids, ",") == expected_ids,
      "unexpected deterministic menu order: " .. table.concat(ids, ",")
    )

    menus.reset()
    assert(#menus.list_items() == 19, "reset must restore only the 19 default menu items")
  end
)

test("menus open_more_menu filters via when predicate and dispatches key shortcut", function()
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
    assert(text:find("[x] Custom X", 1, true), "visible keyed item must render in menu")
    assert(not text:find("Hidden H", 1, true), "when=false item must be filtered out")

    vim.api.nvim_feedkeys("x", "x", false)
    assert(not handle.is_open(), "shortcut key must close menu")
    assert(table.concat(calls, ",") == "x:" .. th.id, "shortcut key must invoke handler with ctx")
  end)
end)

test("menus register_action overrides an existing item handler in place", function()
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

    assert(
      #menus.list_items({ thread_id = th.id, thread = th }) == before_count,
      "overriding an existing item must not add a duplicate row"
    )
    local handle = assert(menus.open_more_menu(th.id))
    handle.confirm()
    assert(called == th.id, "overridden handler must run with active thread ctx")
  end)
end)

test("ui.floats.open_picker dispatches item shortcut keys and preserves reserved keys", function()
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
    assert(handle.is_open() and picked == nil, "reserved key j must keep moving selection")
    assert(vim.api.nvim_win_get_cursor(handle.win)[1] == 2, "j must move to second row")

    vim.api.nvim_feedkeys("x", "x", false)
    assert(not handle.is_open() and picked == "second", "non-reserved shortcut key must select")
  end)
end)

test("Left Nav X stops bound subagent run and notifies when no run is bound", function()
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
    assert(subagents.status(run.run_id) == "cancelled")
    assert(thread.binding_for_thread(th_bound.id) == nil)
    assert(notices[#notices]:find(run.run_id, 1, true))

    vim.api.nvim_feedkeys("jX", "x", false)
    assert(notices[#notices]:find("No active subagent run", 1, true))
    assert(th_plain.id ~= nil)
  end)
end)

test("Thread buffer X stops bound subagent run via th.run_id and notifies when inactive", function()
  with_workspace("knf-thread-buf-stop-run", function(ws)
    local subagents = require("pide.subagents")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local notices = {}
    vim.notify = function(msg)
      table.insert(notices, tostring(msg))
    end

    local run = assert(subagents.spawn({ goal = "HOLD:buf-stop" }, { source_workspace_id = ws.id }))
    local th = assert(thread.create({ ws_id = ws.id, title = "BoundBuf", run_id = run.run_id }))
    assert(ui.open_thread(th.id))

    local layout = assert(ui.current_thread_windows())
    vim.api.nvim_set_current_win(layout.twin)

    vim.api.nvim_feedkeys("X", "x", false)
    assert(subagents.status(run.run_id) == "cancelled")
    assert(notices[#notices]:find(run.run_id, 1, true))

    vim.api.nvim_feedkeys("X", "x", false)
    assert(notices[#notices]:find("No active subagent run", 1, true))
  end)
end)

test(
  "Shelf switches Queue <-> Background via <Tab>/1/2, updates URI/winbar, cleans up TabClosed",
  function()
    with_workspace("knf-shelf-pages", function(_, repo)
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local tab1 = vim.api.nvim_get_current_tabpage()
      local code_win = vim.api.nvim_get_current_win()

      local shelf = assert(ui.toggle_queue_shelf())
      assert(vim.api.nvim_buf_get_name(shelf.buf) == "pide://queue/" .. tostring(tab1))
      assert(ui.current_shelf_page() == "queue")
      assert(vim.wo[shelf.win].winbar:find("[Queue]", 1, true))
      assert(not vim.wo[shelf.win].winbar:find("[Background]", 1, true))
      local saved_height = vim.api.nvim_win_get_height(shelf.win)

      local tab_key = vim.api.nvim_replace_termcodes("<Tab>", true, false, true)
      vim.api.nvim_feedkeys(tab_key, "x", false)

      local bg_shelf = assert(ui.current_queue_shelf())
      assert(bg_shelf.win == shelf.win)
      assert(bg_shelf.page == "background")
      assert(vim.api.nvim_buf_get_name(bg_shelf.buf) == "pide://background/" .. tostring(tab1))
      assert(vim.wo[bg_shelf.win].winbar:find("[Background]", 1, true))
      assert(not vim.wo[bg_shelf.win].winbar:find("[Queue]", 1, true))
      assert(vim.wo[bg_shelf.win].winfixbuf == true and vim.wo[bg_shelf.win].winfixheight == true)
      assert(vim.api.nvim_win_get_height(bg_shelf.win) == saved_height)

      vim.api.nvim_feedkeys(tab_key, "x", false)
      local back_queue = assert(ui.current_queue_shelf())
      assert(back_queue.page == "queue")
      assert(vim.api.nvim_buf_get_name(back_queue.buf) == "pide://queue/" .. tostring(tab1))
      assert(vim.wo[back_queue.win].winbar:find("[Queue]", 1, true))

      vim.api.nvim_feedkeys("2", "x", false)
      assert(ui.current_shelf_page() == "background")
      vim.api.nvim_feedkeys("1", "x", false)
      assert(ui.current_shelf_page() == "queue")

      local switched = assert(ui.switch_shelf_page("background"))
      assert(switched.page == "background")
      assert(vim.api.nvim_buf_get_name(switched.buf) == "pide://background/" .. tostring(tab1))

      vim.api.nvim_set_current_win(switched.win)
      vim.api.nvim_feedkeys("q", "x", false)
      assert(ui.current_queue_shelf() == nil and vim.api.nvim_get_current_win() == code_win)

      vim.cmd("tabnew")
      local tab2 = vim.api.nvim_get_current_tabpage()
      local t2_queue = assert(ui.toggle_queue_shelf())
      local t2_bg = assert(ui.switch_shelf_page("background"))
      assert(vim.api.nvim_buf_is_valid(t2_queue.buf) and vim.api.nvim_buf_is_valid(t2_bg.buf))
      vim.cmd("tabclose!")
      assert(ui.current_queue_shelf(tab2) == nil)
      assert(not vim.api.nvim_buf_is_valid(t2_queue.buf))
      assert(not vim.api.nvim_buf_is_valid(t2_bg.buf))
    end)
  end
)

test("ui.push_view and pop_view preserve the active Shelf page", function()
  with_workspace("knf-shelf-view-stack", function(_, repo)
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local tab = vim.api.nvim_get_current_tabpage()
    local shelf = assert(ui.open_background_shelf())
    assert(shelf.page == "background")

    ui.push_view({ kind = "temp", name = "pide://temp", lines = { "temp" } })
    assert(ui.pop_view())

    local after = assert(ui.current_queue_shelf())
    assert(after.page == "background")
    assert(vim.api.nvim_buf_get_name(after.buf) == "pide://background/" .. tostring(tab))
  end)
end)

test(":PideBackground opens the Shelf on the Background page", function()
  with_workspace("knf-cmd-background", function(_, repo)
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local tab = vim.api.nvim_get_current_tabpage()

    vim.cmd("PideBackground")
    local cmd_shelf = assert(ui.current_queue_shelf())
    assert(cmd_shelf.page == "background")
    assert(vim.api.nvim_buf_get_name(cmd_shelf.buf) == "pide://background/" .. tostring(tab))
    assert(ui.close_queue_shelf())
  end)
end)

test("transcript r withdraw warns and keeps queue when clear_queue fails", function()
  helpers.with_workspace({
    prefix = "knf-withdraw-fail",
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

    assert(#th.queue.follow_up == 2)
    assert(ui.buffers.composer_text(th.id) == "")
    local last_note = notes[#notes]
    assert(last_note and last_note.level == vim.log.levels.WARN)
    assert(last_note.msg:find("Withdraw failed:", 1, true))
    assert(not last_note.msg:find("Withdrew", 1, true))
    assert(thread.abort(th.id))
  end)
end)

test("Queue Shelf displays actual steeringMode and followUpMode from Pi get_state", function()
  helpers.with_workspace({
    prefix = "knf-shelf-modes",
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
    local before = helpers.buf_text(shelf.buf)
    assert(before:find("Modes: steer=unknown · follow-up=unknown", 1, true))

    assert(thread.send(th.id, "HOLD:modes"))
    helpers.wait_for(function()
      return helpers
        .buf_text(shelf.buf)
        :find("Modes: steer=all · follow-up=one-at-a-time", 1, true) ~= nil
    end, 2000, "Queue Shelf must display actual steeringMode and followUpMode from get_state")

    assert(thread.abort(th.id))
  end)
end)

test("Queue Shelf falls back to unknown when Pi get_state omits queue modes", function()
  helpers.with_workspace({
    prefix = "knf-shelf-modes-unknown",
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
    local text = helpers.buf_text(shelf.buf)
    assert(text:find("Modes: steer=unknown · follow-up=unknown", 1, true))
    assert(thread.abort(th.id))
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

print(string.format("keys/nav/floats tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
