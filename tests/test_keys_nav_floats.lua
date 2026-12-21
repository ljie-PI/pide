local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local function with_workspace(prefix, fn)
  helpers.with_workspace({ prefix = prefix or "knf" }, function(ctx)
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

local function write_live_lock(ctx, repo, nonce)
  local process = require("pide.process")
  assert(vim.fn.mkdir(repo .. "/.pide", "p") == 1)
  local holder = vim.system({ helpers.PYTHON, "-c", "import time; time.sleep(30)" })
  ctx.on_cleanup("stop ro lock holder", function()
    pcall(holder.kill, holder, "sigkill")
    pcall(holder.wait, holder, 1000)
  end)
  assert(vim.fn.writefile({
    vim.json.encode({
      pid = holder.pid,
      host = process.hostname(),
      nonce = nonce,
    }),
  }, repo .. "/.pide/lock") == 0)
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
    vim.api.nvim_feedkeys("yj", "x", false)
    assert(
      not keys.is_armed() and vim.fn.mode() == "n" and vim.api.nvim_buf_line_count(code_buf) == 4
    )

    -- Former lowercase `l` is no longer a valid leader suffix and dismisses without toggling Nav.
    keys.arm_leader_seq()
    vim.api.nvim_feedkeys("l", "x", false)
    assert(not keys.is_armed() and ui.current_nav() == nil)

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
      "thread_search",
      "thread_rename",
      "thread_delete",
      "steer",
      "interrupt",
      "compact",
      "thread_tree",
      "model",
      "attach_image",
      "context_file",
      "context_buffer",
      "context_diagnostics",
      "context_git_diff",
      "context_manage",
      "plan",
      "tab_prev",
      "tab_next",
      "tab_first",
      "create_subagent",
      "split_skill",
      "review_scope",
      "review_run",
      "review_rework",
      "review_rereview",
      "workspace_attach",
      "workspace_rename",
      "workspace_archive",
      "workspace_restore",
      "workspace_handoff",
      "create_pr",
      "pr_status",
      "pr_comments",
      "pr_investigate_ci",
      "pr_sync_base",
      "pr_update",
      "pr_merge",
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
      "thread_search",
      "thread_rename",
      "thread_delete",
      "steer",
      "interrupt",
      "compact",
      "thread_tree",
      "model",
      "attach_image",
      "context_file",
      "context_buffer",
      "context_diagnostics",
      "context_git_diff",
      "context_manage",
      "plan",
      "tab_prev",
      "tab_next",
      "tab_first",
      "create_subagent",
      "split_skill",
      "review_scope",
      "review_run",
      "review_rework",
      "review_rereview",
      "workspace_attach",
      "workspace_rename",
      "workspace_archive",
      "workspace_restore",
      "workspace_handoff",
      "create_pr",
      "pr_status",
      "pr_comments",
      "pr_investigate_ci",
      "pr_sync_base",
      "pr_update",
      "pr_merge",
      "alpha_action",
      "zeta_action",
    }, ",")
    assert(
      table.concat(ids, ",") == expected_ids,
      "unexpected deterministic menu order: " .. table.concat(ids, ",")
    )

    menus.reset()
    assert(#menus.list_items() == 39, "reset must restore only the 39 default menu items")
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

test("direct ui.open_thread without active workspace returns error with no picker", function()
  helpers.with_workspace({
    prefix = "knf-open-thread-api",
    open_default = false,
  }, function(ctx)
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
    local code_win = vim.api.nvim_get_current_win()
    local code_buf = vim.api.nvim_get_current_buf()

    local th, err = ui.open_thread()
    assert(th == nil and err == "no active workspace")
    assert(#ui.floats.active_floats() == 0, "programmatic open_thread must not open picker")
    assert(vim.api.nvim_get_current_win() == code_win)
    assert(vim.api.nvim_get_current_buf() == code_buf)
    assert(vim.fn.isdirectory(ctx.repo .. "/.pide") == 0)
  end)
end)

test(
  "first-time <leader>aa in main Git repo offers all choices and Cancel keeps state untouched",
  function()
    helpers.with_workspace({
      prefix = "knf-onboard-cancel",
      open_default = false,
    }, function(ctx)
      local keys = require("pide.keys")
      local ui = require("pide.ui")
      local workspace = require("pide.workspace")

      vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
      local code_win = vim.api.nvim_get_current_win()
      local code_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(code_buf, 0, 1, false, { "local a = 42" })
      vim.api.nvim_win_set_cursor(code_win, { 2, 0 })

      keys.arm_leader_seq()
      vim.api.nvim_feedkeys("a", "x", false)
      local picker = assert(ui.floats.active_floats()[1], "<leader>aa must open onboarding picker")
      local text = helpers.buf_text(picker.buf)
      assert(text:find("Default", 1, true) and text:find("Managed", 1, true))
      assert(text:find("External", 1, true) and text:find("Cancel", 1, true))

      picker.confirm()
      assert(#ui.floats.active_floats() == 0)
      assert(workspace.current() == nil)
      assert(vim.api.nvim_get_current_win() == code_win)
      assert(vim.api.nvim_get_current_buf() == code_buf)
      assert(vim.bo[code_buf].modified == true)
      assert(vim.api.nvim_win_get_cursor(code_win)[1] == 2)
      assert(vim.fn.isdirectory(ctx.repo .. "/.pide") == 0)
    end)
  end
)

test("onboarding in a linked Git worktree omits Default and offers External and Managed", function()
  helpers.with_workspace({
    prefix = "knf-onboard-linked-wt",
    open_default = false,
  }, function(ctx)
    local ui = require("pide.ui")

    local wt_dir = helpers.make_linked_worktree(ctx.repo, ctx.run_dir .. "/wt-ext", "feat/ext")
    vim.cmd("edit " .. vim.fn.fnameescape(wt_dir .. "/app.lua"))
    vim.cmd("PideThread")
    local wt_picker = assert(ui.floats.active_floats()[1])
    local wt_text = helpers.buf_text(wt_picker.buf)
    assert(not wt_text:find("Default —", 1, true), "linked worktree must not offer Default")
    assert(wt_text:find("External — attach this Git worktree", 1, true))
    assert(wt_text:find("Managed — create an isolated new Git worktree", 1, true))
    wt_picker.close({ restore_focus = true })
    assert(vim.fn.isdirectory(wt_dir .. "/.pide") == 0)
  end)
end)

test("onboarding in a non-Git directory notifies guidance and omits Default and Managed", function()
  helpers.with_workspace({
    prefix = "knf-onboard-nongit",
    create_repo = false,
    open_default = false,
  }, function(ctx)
    local keys = require("pide.keys")
    local ui = require("pide.ui")

    local notices = {}
    vim.notify = function(msg, level)
      table.insert(notices, { msg = tostring(msg), level = level })
    end

    local non_git = helpers.make_external_temp_dir("knf-nongit")
    ctx.on_cleanup("remove non-git dir", function()
      helpers.rm_rf(non_git)
    end)
    vim.fn.writefile({ "notes" }, non_git .. "/notes.txt")
    vim.cmd("edit " .. vim.fn.fnameescape(non_git .. "/notes.txt"))

    keys.dispatch_key("a")
    local ng_picker = assert(ui.floats.active_floats()[1])
    local ng_text = helpers.buf_text(ng_picker.buf)
    assert(not ng_text:find("Default —", 1, true) and not ng_text:find("Managed —", 1, true))
    assert(ng_text:find("External —", 1, true) and ng_text:find("Cancel", 1, true))
    assert(
      #notices > 0 and notices[#notices].msg:find("not a Git repository", 1, true),
      "non-Git dir must notify actionable guidance"
    )
    ng_picker.close({ restore_focus = true })
    assert(vim.fn.isdirectory(non_git .. "/.pide") == 0)
  end)
end)

test(
  "onboarding Default restores existing persisted Thread without creating a duplicate",
  function()
    helpers.with_workspace({
      prefix = "knf-onboard-default",
      open_default = false,
    }, function(ctx)
      local keys = require("pide.keys")
      local pide = require("pide")
      local thread = require("pide.thread")
      local ui = require("pide.ui")
      local workspace = require("pide.workspace")

      local seed_ws = assert(workspace.open_default(ctx.repo, { silent = true }))
      local saved = assert(thread.create({ ws_id = seed_ws.id, title = "PersistedThread" }))
      local saved_id = saved.id

      pide.reset_all()
      pide.setup({ agent = { command = { helpers.PYTHON, helpers.MOCK_PI } } })

      vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
      keys.dispatch_key("a")
      pick_line_matching(assert(ui.floats.active_floats()[1]), "Default —")
      local bound_def = assert(workspace.current())
      assert(bound_def.kind == "default")
      assert(ui.active_thread_id() == saved_id, "must open restored Thread first")
      assert(#thread.list(bound_def.id) == 1, "must not create a duplicate Thread on restore")
    end)
  end
)

test("onboarding Managed creates a new worktree and initial Thread", function()
  helpers.with_workspace({
    prefix = "knf-onboard-managed",
    open_default = false,
  }, function(ctx)
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
    keys.dispatch_key("a")
    pick_line_matching(assert(ui.floats.active_floats()[1]), "Managed — create")
    local branch_input = assert(ui.floats.active_floats()[1])
    vim.api.nvim_buf_set_lines(branch_input.buf, 0, -1, false, { "feat/onboard-managed" })
    branch_input.submit()

    local bound_mgd = assert(workspace.current())
    assert(bound_mgd.kind == "managed" and bound_mgd.branch == "feat/onboard-managed")
    assert(ui.active_thread_id() ~= nil and #thread.list(bound_mgd.id) == 1)
  end)
end)

test("onboarding External attaches a linked worktree and creates an initial Thread", function()
  helpers.with_workspace({
    prefix = "knf-onboard-external",
    open_default = false,
  }, function(ctx)
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    local wt_dir = helpers.make_linked_worktree(ctx.repo, ctx.run_dir .. "/wt-attach", "feat/wt")
    vim.cmd("edit " .. vim.fn.fnameescape(wt_dir .. "/app.lua"))
    keys.dispatch_key("a")
    pick_line_matching(
      assert(ui.floats.active_floats()[1]),
      "External — attach this Git worktree"
    )

    local bound_ext = assert(workspace.current())
    assert(bound_ext.kind == "external")
    assert(ui.active_thread_id() ~= nil and #thread.list(bound_ext.id) == 1)
  end)
end)

test("onboarding empty read-only workspace warns without creating a Thread", function()
  helpers.with_workspace({
    prefix = "knf-onboard-ro-empty",
    open_default = false,
  }, function(ctx)
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    write_live_lock(ctx, ctx.repo, "onboard-ro-holder")
    local notices = {}
    vim.notify = function(msg, level)
      table.insert(notices, { msg = tostring(msg), level = level })
    end

    vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
    keys.dispatch_key("a")
    pick_line_matching(assert(ui.floats.active_floats()[1]), "Default —")
    local ro_ws = assert(workspace.current())
    assert(workspace.is_read_only(ro_ws) == true)
    assert(#thread.list(ro_ws.id) == 0 and ui.active_thread_id() == nil)
    local saw_ro_msg = false
    for _, n in ipairs(notices) do
      if n.level == vim.log.levels.WARN and n.msg:find("read-only", 1, true) then
        saw_ro_msg = true
      end
    end
    assert(saw_ro_msg, "read-only empty workspace must show actionable warning")
  end)
end)

test("onboarding read-only workspace with persisted Thread opens that Thread", function()
  helpers.with_workspace({
    prefix = "knf-onboard-ro-seeded",
    open_default = false,
  }, function(ctx)
    local keys = require("pide.keys")
    local pide = require("pide")
    local thread = require("pide.thread")
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    local seed_ws = assert(workspace.open_default(ctx.repo, { silent = true }))
    local seed_th = assert(thread.create({ ws_id = seed_ws.id, title = "ReadOnlySaved" }))
    local seed_th_id = seed_th.id

    pide.reset_all()
    write_live_lock(ctx, ctx.repo, "onboard-ro-seeded")
    pide.setup({ agent = { command = { helpers.PYTHON, helpers.MOCK_PI } } })

    vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
    keys.dispatch_key("a")
    pick_line_matching(assert(ui.floats.active_floats()[1]), "Default —")
    local ro_ws = assert(workspace.current())
    assert(workspace.is_read_only(ro_ws) == true)
    assert(ui.active_thread_id() == seed_th_id, "read-only workspace must open restored Thread")
    assert(#thread.list(ro_ws.id) == 1)
  end)
end)

test("onboarding with corrupt threads.json warns without overwriting disk file", function()
  helpers.with_workspace({
    prefix = "knf-onboard-corrupt",
    open_default = false,
  }, function(ctx)
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    assert(vim.fn.mkdir(ctx.repo .. "/.pide", "p") == 1)
    local bad_json = "{corrupt-json"
    assert(vim.fn.writefile({ bad_json }, ctx.repo .. "/.pide/threads.json") == 0)

    local notices = {}
    vim.notify = function(msg, level)
      table.insert(notices, { msg = tostring(msg), level = level })
    end

    vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
    keys.dispatch_key("a")
    pick_line_matching(assert(ui.floats.active_floats()[1]), "Default —")
    local bad_ws = assert(workspace.current())
    assert(#thread.list(bad_ws.id) == 0 and ui.active_thread_id() == nil)
    local saw_corrupt_msg = false
    for _, n in ipairs(notices) do
      if n.level == vim.log.levels.WARN and n.msg:find("threads.json", 1, true) then
        saw_corrupt_msg = true
      end
    end
    assert(saw_corrupt_msg, "corrupt threads.json must show actionable warning")
    assert(
      table.concat(vim.fn.readfile(ctx.repo .. "/.pide/threads.json"), "\n") == bad_json,
      "corrupt threads.json must not be overwritten"
    )
  end)
end)

test("ui.floats closing one float keeps sibling indexed and closes idempotently", function()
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
    assert(#ui.floats.active_floats(tab1) == 2)

    f1.close()
    f1.close()
    assert(f1_closed == 1, "idempotent close must fire on_close once")
    local remaining = ui.floats.active_floats(tab1)
    assert(
      #remaining == 1 and remaining[1] == f2,
      "closing one float must preserve remaining float in tab index"
    )
    f2.close()
  end)
end)

test(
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
      assert(f2_closed == 1, "idempotent cross-tab close must fire on_close once")
      assert(#ui.floats.active_floats(tab1) == 0)
      assert(vim.api.nvim_get_current_tabpage() == tab2)
      assert(vim.api.nvim_get_current_win() == tab2_win)
    end)
  end
)

test("ui.floats tabclose prunes surviving float after an earlier same-tab float closed", function()
  helpers.with_workspace({
    prefix = "knf-floats-tabclose",
    create_repo = false,
    open_default = false,
  }, function()
    local ui = require("pide.ui")

    local tab1_win = vim.api.nvim_get_current_win()
    vim.cmd("tabnew")
    local tab2 = vim.api.nvim_get_current_tabpage()
    local f1_closed = 0
    local f2_closed = 0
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
    assert(#ui.floats.active_floats(tab2) == 1 and f1_closed == 1)

    vim.cmd("tabclose!")
    assert(not f2.is_open() and f2_closed == 1)
    assert(#ui.floats.active_floats(tab2) == 0)
    assert(vim.api.nvim_get_current_win() == tab1_win)
  end)
end)

test(
  "Queue Shelf D confirmation shows both lane counts, defaults to cancel, and clears on confirm",
  function()
    with_workspace("knf-shelf-clear-confirm", function()
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local notes = {}
      vim.notify = function(msg, level)
        table.insert(notes, { msg = tostring(msg), level = level })
      end

      local th = assert(ui.open_thread())
      ui.buffers.set_composer_text(th.id, "keep-me")
      table.insert(th.queue.system, { id = "sys-d", text = "keep-system" })
      assert(thread.send(th.id, "HOLD:shelf-D"))
      assert(thread.send(th.id, { text = "s-item-1" }, { steer = true }))
      assert(thread.send(th.id, { text = "f-item-1" }))
      assert(thread.send(th.id, { text = "f-item-2" }))

      local shelf = assert(ui.toggle_queue_shelf())
      vim.api.nvim_feedkeys("D", "x", false)
      local picker = assert(ui.floats.active_floats()[1], "D must open confirmation float")
      local picker_text = helpers.buf_text(picker.buf)
      assert(picker_text:find("Cancel", 1, true))
      assert(picker_text:find("1 steer, 2 follow-up", 1, true))

      -- Default selection is Cancel: pressing confirm (<CR>) leaves queue completely intact.
      picker.confirm()
      assert(#ui.floats.active_floats() == 0)
      assert(#th.queue.steering == 1 and #th.queue.follow_up == 2)
      assert(ui.buffers.composer_text(th.id) == "keep-me")

      -- Re-open D confirmation and confirm clear via 'y'.
      vim.api.nvim_feedkeys("D", "x", false)
      assert(#ui.floats.active_floats() == 1)
      vim.api.nvim_feedkeys("y", "x", false)
      assert(#ui.floats.active_floats() == 0)
      assert(#th.queue.steering == 0 and #th.queue.follow_up == 0)
      assert(#th.queue.system == 1 and th.queue.system[1].id == "sys-d")
      assert(ui.buffers.composer_text(th.id) == "keep-me")
      assert(helpers.buf_text(shelf.buf):find("(queue empty)", 1, true))
      assert(notes[#notes] and notes[#notes].msg:find("Cleared 3 queued user item", 1, true))
      assert(thread.abort(th.id))
    end)
  end
)

test("Queue Shelf isolates historical items as read-only on r/d/m/D and allows y copy", function()
  helpers.with_workspace({
    prefix = "knf-shelf-hist-readonly",
    files = { ["app.lua"] = { "initial" } },
  }, function(ctx)
    local pide = require("pide")
    local thread = require("pide.thread")
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    local th1 = assert(thread.create({ ws_id = ctx.ws.id, title = "HistShelf" }))
    assert(thread.send(th1.id, "HOLD:hist-seed"))
    assert(thread.send(th1.id, { text = "hist-readonly-item" }))

    local cur_ws = workspace.current()
    if cur_ws and cur_ws.store then
      cur_ws.store:close()
    end
    helpers.reset_all_modules()
    pide.setup({ agent = { command = ctx.cmd } })
    local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
    local restored = assert(thread.restore_workspace(ws2))
    local th = assert(restored[1])
    assert(#th.historical_queue == 1)

    local notes = {}
    vim.notify = function(msg, level)
      table.insert(notes, { msg = tostring(msg), level = level })
    end

    assert(ui.open_thread(th.id))
    local shelf = assert(ui.toggle_queue_shelf())
    local lines = vim.api.nvim_buf_get_lines(shelf.buf, 0, -1, false)
    for idx, line in ipairs(lines) do
      if line:find("hist-readonly-item", 1, true) then
        vim.api.nvim_win_set_cursor(shelf.win, { idx, 0 })
        break
      end
    end

    for _, key in ipairs({ "r", "d", "m" }) do
      vim.api.nvim_feedkeys(key, "x", false)
      assert(notes[#notes] and notes[#notes].msg:find("read-only", 1, true))
    end
    vim.api.nvim_feedkeys("D", "x", false)
    assert(#ui.floats.active_floats() == 0)
    assert(notes[#notes] and notes[#notes].msg:find("No active user queue items", 1, true))
    vim.api.nvim_feedkeys("y", "x", false)
    assert(vim.fn.getreg('"') == "hist-readonly-item")
    assert(#th.historical_queue == 1)
  end)
end)

test(
  "Queue Shelf D warns with remaining unknown IDs on partial clear and preserves history",
  function()
    helpers.with_workspace({
      prefix = "knf-shelf-partial-clear",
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
      local pide = require("pide")
      local thread = require("pide.thread")
      local ui = require("pide.ui")
      local workspace = require("pide.workspace")

      local th1 = assert(thread.create({ ws_id = ctx.ws.id, title = "PartialShelf" }))
      assert(thread.send(th1.id, "HOLD:hist-seed"))
      assert(thread.send(th1.id, { text = "hist-preserve-item" }))

      local cur_ws = workspace.current()
      if cur_ws and cur_ws.store then
        cur_ws.store:close()
      end
      helpers.reset_all_modules()
      pide.setup({ agent = { command = ctx.cmd } })
      local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
      local restored = assert(thread.restore_workspace(ws2))
      local th = assert(restored[1])
      assert(#th.historical_queue == 1)

      local notes = {}
      vim.notify = function(msg, level)
        table.insert(notes, { msg = tostring(msg), level = level })
      end

      assert(ui.open_thread(th.id))
      local shelf = assert(ui.toggle_queue_shelf())
      assert(thread.send(th.id, "HOLD:partial-shelf"))
      assert(thread.send(th.id, { text = "live-ok" }))
      local q_unk = assert(thread.send(th.id, { text = "live-unk" }))
      helpers.wait_for(function()
        return helpers.buf_text(shelf.buf):find("live-unk", 1, true) ~= nil
      end, 500, "Queue Shelf should render live items")

      vim.api.nvim_feedkeys("D", "x", false)
      assert(#ui.floats.active_floats() == 1)
      vim.api.nvim_feedkeys("y", "x", false)

      assert(#th.queue.follow_up == 1 and th.queue.follow_up[1].id == q_unk.item.id)
      assert(th.queue.follow_up[1].phase == "unknown")
      assert(#th.historical_queue == 1 and th.historical_queue[1].text == "hist-preserve-item")
      local last = notes[#notes]
      assert(last and last.level == vim.log.levels.WARN)
      assert(last.msg:find("remaining/unknown:", 1, true) and last.msg:find(q_unk.item.id, 1, true))
      assert(helpers.buf_text(shelf.buf):find("[unknown:", 1, true))
      assert(thread.abort(th.id))
    end)
  end
)

test("Nav filters by title, workspace, and status, clears on Esc, and closes float on q", function()
  with_workspace("knf-nav-filter", function(ws, repo, run_dir)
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
    local th3 = assert(thread.create({ ws_id = ws.id, title = "GammaWatch" }))
    assert(thread.send(th3.id, "HOLD:status-filter"))

    local nav = assert(ui.open_nav())
    vim.api.nvim_set_current_win(nav.win)

    vim.api.nvim_feedkeys("/", "x", false)
    local search_float = assert(ui.floats.active_floats()[1])
    vim.api.nvim_buf_set_lines(search_float.buf, 0, -1, false, { "ReleaseBranch" })
    vim.api.nvim_exec_autocmds("TextChangedI", { buffer = search_float.buf })
    local ws_filtered = helpers.buf_text(nav.buf)
    assert(
      ws_filtered:find("BetaDeploy", 1, true) and not ws_filtered:find("AlphaTask", 1, true),
      "Nav filter must match workspace name"
    )
    search_float.submit()
    assert(ui.selected_nav_thread_id() == th2.id)

    -- Search-float <Esc> clears the filter and restores the full list.
    vim.api.nvim_set_current_win(nav.win)
    vim.api.nvim_feedkeys("/", "x", false)
    local esc_float = assert(ui.floats.active_floats()[1])
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "x", false)
    assert(not esc_float.is_open(), "search float must close on Esc")
    assert(helpers.buf_text(nav.buf):find("AlphaTask", 1, true))

    -- `:PideThreadSearch` filters by status and Nav <Esc> clears filter before closing.
    vim.cmd("PideThreadSearch running")
    local status_text = helpers.buf_text(nav.buf)
    assert(status_text:find("GammaWatch", 1, true) and not status_text:find("AlphaTask", 1, true))
    vim.api.nvim_set_current_win(nav.win)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "x", false)
    assert(ui.is_nav_open() == true, "first Esc clears filter without closing Nav")
    assert(helpers.buf_text(nav.buf):find("AlphaTask", 1, true))

    -- Pressing `q` in Nav while `/` search float is open closes both without leaking the float.
    vim.api.nvim_set_current_win(nav.win)
    vim.api.nvim_feedkeys("/", "x", false)
    local open_search = assert(ui.floats.active_floats()[1])
    vim.cmd("stopinsert")
    vim.api.nvim_set_current_win(nav.win)
    vim.api.nvim_feedkeys("q", "x", false)
    assert(not open_search.is_open(), "q in Nav must close active search float")
    assert(ui.is_nav_open() == false)

    assert(thread.stop(th3.id))
  end)
end)

test(
  "Thread Nav R/D and Thread commands operate on resolved IDs with Cancel-default delete confirm",
  function()
    with_workspace("knf-nav-manage", function(ws, repo)
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local th1 = assert(thread.create({ ws_id = ws.id, title = "AlphaTask" }))
      local th2 = assert(thread.create({ ws_id = ws.id, title = "BetaDeploy" }))

      local cmds = vim.api.nvim_get_commands({})
      assert(cmds.PideThreadSearch ~= nil, ":PideThreadSearch must be registered")
      assert(cmds.PideThreadRename ~= nil, ":PideThreadRename must be registered")
      assert(cmds.PideThreadDelete ~= nil, ":PideThreadDelete must be registered")
      assert(
        cmds.PideThreadDelete.bang == false,
        ":PideThreadDelete must have no force/bang variant"
      )

      local nav = assert(ui.open_nav())
      vim.cmd("PideThreadSearch BetaDeploy")
      assert(ui.selected_nav_thread_id() == th2.id)

      vim.api.nvim_set_current_win(nav.win)
      vim.api.nvim_feedkeys("R", "x", false)
      local rename_float = assert(ui.floats.active_floats()[1])
      vim.api.nvim_buf_set_lines(rename_float.buf, 0, -1, false, { "BetaRenamed" })
      rename_float.submit()
      assert(th2.title == "BetaRenamed" and th1.title == "AlphaTask")

      vim.cmd("PideThreadSearch BetaRenamed")
      vim.api.nvim_set_current_win(nav.win)
      vim.api.nvim_feedkeys("D", "x", false)
      local confirm_cancel = assert(ui.floats.active_floats()[1])
      local confirm_body = helpers.buf_text(confirm_cancel.buf)
      assert(confirm_body:find("BetaRenamed", 1, true))
      assert(confirm_body:find("draft", 1, true))
      assert(confirm_body:find("JSONL session files", 1, true))
      assert(confirm_body:find("worktrees", 1, true))
      confirm_cancel.confirm()
      assert(thread.get(th2.id) ~= nil, "default selection must be Cancel")

      vim.api.nvim_set_current_win(nav.win)
      vim.api.nvim_feedkeys("D", "x", false)
      local confirm_del = assert(ui.floats.active_floats()[1])
      pick_line_matching(confirm_del, "Remove Thread from list")
      assert(thread.get(th2.id) == nil and thread.get(th1.id) ~= nil)

      vim.cmd("PideThreadSearch AlphaTask")
      vim.cmd("PideThreadRename AlphaCmdTitle")
      assert(th1.title == "AlphaCmdTitle")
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
