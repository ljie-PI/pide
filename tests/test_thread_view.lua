local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local suite = helpers.new_suite("thread_view")

local function with_workspace(prefix_or_opts, fn)
  local opts = type(prefix_or_opts) == "table" and vim.deepcopy(prefix_or_opts)
    or { prefix = prefix_or_opts }
  opts.prefix = opts.prefix or "tv"
  if opts.skip_git_cache_refresh == nil then
    opts.skip_git_cache_refresh = true
  end
  helpers.with_workspace(opts, function(ctx)
    fn(ctx.ws, ctx.repo, ctx.run_dir, ctx)
  end)
end

local function with_isolated_pi_agent_dir(prefix_or_opts, fn)
  local orig_agent_dir = vim.env.PI_CODING_AGENT_DIR
  local empty_dir = nil
  local opts = type(prefix_or_opts) == "table" and vim.deepcopy(prefix_or_opts)
    or { prefix = prefix_or_opts }
  opts.prefix = opts.prefix or "tv-pi-sub"
  if opts.skip_git_cache_refresh == nil then
    opts.skip_git_cache_refresh = true
  end
  local ok, err = pcall(function()
    empty_dir = helpers.make_temp_dir("empty-pi-agent")
    vim.env.PI_CODING_AGENT_DIR = empty_dir
    helpers.with_workspace(opts, function(ctx)
      fn(ctx.ws, ctx.repo, ctx.run_dir, ctx)
    end)
  end)
  helpers.finalize(ok, err, {
    {
      label = "restore PI_CODING_AGENT_DIR",
      fn = function()
        vim.env.PI_CODING_AGENT_DIR = orig_agent_dir
      end,
    },
    {
      label = "remove empty pi agent dir",
      fn = function()
        if empty_dir then
          helpers.rm_rf(empty_dir)
        end
      end,
    },
  })
end

local function eval_winbar(win, with_hl)
  return vim.api.nvim_eval_statusline(
    vim.wo[win].winbar,
    { winid = win, use_winbar = true, highlights = with_hl == true }
  )
end

local function warn_slice(eval)
  for i, hl in ipairs(eval.highlights or {}) do
    if hl.group == "PideWarn" then
      local next_hl = eval.highlights[i + 1]
      local finish = next_hl and next_hl.start or #eval.str
      return eval.str:sub(hl.start + 1, finish)
    end
  end
  return nil
end

local function select_shelf_row(shelf, needle)
  local lines = vim.api.nvim_buf_get_lines(shelf.buf, 0, -1, false)
  for idx, line in ipairs(lines) do
    if line:find(needle, 1, true) then
      vim.api.nvim_win_set_cursor(shelf.win, { idx, 0 })
      return
    end
  end
  error("row not found: " .. needle)
end

local function write_sample_png(path)
  local png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwC"
    .. "AAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
  local fd = assert(io.open(path, "wb"))
  fd:write(vim.base64.decode(png_b64))
  fd:close()
end

local function create_rework_finding(review, ws_id, thread_id, summary)
  local rev_run = assert(review.create_review_run({
    ws_id = ws_id,
    thread_id = thread_id,
    axes = { standards = true, spec = false },
  }))
  local landed = assert(review.land_findings(rev_run.review_run_id, {
    {
      axis = "standards",
      severity = "must_fix",
      file = "app.lua",
      range = { start_line = 1, end_line = 1 },
      summary = summary,
      evidence = { kind = "file_line", ref = "app.lua:1", text = "local a = 1" },
    },
  }, { ws_id = ws_id }))
  return rev_run, assert(landed.findings[1])
end

suite.test("open_thread creates dual winfixbuf scratch buffers and recovers closed pane", function()
  with_workspace("tv-dual-layout", function()
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    local bufs = assert(ui.buffers.get_buffers(th.id))
    helpers.assert_eq(vim.bo[bufs.tbuf].buftype, "nofile")
    helpers.assert_eq(vim.bo[bufs.tbuf].modifiable, false)
    helpers.assert_eq(vim.bo[bufs.cbuf].buftype, "nofile")
    helpers.assert_eq(vim.bo[bufs.cbuf].modifiable, true)

    local layout = assert(ui.current_thread_windows())
    helpers.assert_eq(vim.wo[layout.twin].winfixbuf, true)
    helpers.assert_eq(vim.wo[layout.cwin].winfixbuf, true)

    vim.api.nvim_win_close(layout.twin, true)
    assert(ui.open_thread(th.id))
    layout = assert(ui.current_thread_windows())
    helpers.assert_eq(vim.api.nvim_win_get_buf(layout.twin), bufs.tbuf)
    helpers.assert_eq(vim.api.nvim_win_get_buf(layout.cwin), bufs.cbuf)

    local ok_bnext = pcall(vim.cmd, "bnext")
    helpers.assert_eq(ok_bnext, false)
    helpers.assert_eq(vim.api.nvim_win_get_buf(layout.twin), bufs.tbuf)
  end)
end)

suite.test(
  "tab switching preserves dirty code buffer, composer draft, and avoids rerender",
  function()
    with_workspace("tv-tab-state", function(ws, repo)
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local code_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_win_set_cursor(0, { 2, 0 })
      vim.api.nvim_buf_set_lines(code_buf, 0, 1, false, { "local a = 99" })

      local th = assert(ui.open_thread())
      ui.buffers.set_composer_text(th.id, "multi\nline draft")
      local renders_before = ui.buffers.get_stats(th.id).full_renders

      local _ = assert(ui.activate_tab(1))
      helpers.assert_eq(vim.api.nvim_get_current_buf(), code_buf)
      helpers.assert_eq(vim.bo[code_buf].modified, true)
      helpers.assert_eq(vim.api.nvim_win_get_cursor(0)[1], 2)

      local _ = assert(ui.activate_tab(2))
      helpers.assert_eq(ui.buffers.composer_text(th.id), "multi\nline draft")
      helpers.assert_eq(ui.buffers.get_stats(th.id).full_renders, renders_before)

      local th2 = assert(thread.create({ ws_id = ws.id, title = "Second" }))
      vim.api.nvim_feedkeys(vim.keycode("<Tab>"), "x", false)
      helpers.assert_eq(ui.active_thread_id(), th2.id)

      vim.cmd("PideTab 1")
      helpers.assert_eq(vim.api.nvim_get_current_buf(), code_buf)
      helpers.assert_eq(assert(ui.open_thread()).id, th2.id)
    end)
  end
)

suite.test("register_diff_tab registers and invokes custom diff tab handler", function()
  with_workspace("tv-diff-hook", function()
    local ui = require("pide.ui")
    local _ = assert(ui.open_thread())
    local diff_opened = false
    local diff_idx = assert(ui.register_diff_tab({
      id = "review",
      label = "Diff Review",
      open = function()
        diff_opened = true
      end,
    }))
    local activated = assert(ui.activate_tab(diff_idx))
    helpers.assert_eq(activated.kind, "diff")
    helpers.assert_eq(diff_opened, true)
  end)
end)

suite.test("multi-Tabpage Workspaces isolate Thread windows without hijacking Tabpage 1", function()
  with_workspace("tv-multitab", function(ws1, _, run_dir)
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    local th1 = assert(ui.open_thread())
    local bufs1 = assert(ui.buffers.get_buffers(th1.id))
    local tab1 = vim.api.nvim_get_current_tabpage()
    local layout1 = assert(ui.current_thread_windows())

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

    local th2 = assert(ui.open_thread())
    local bufs2 = assert(ui.buffers.get_buffers(th2.id))
    helpers.assert_eq(vim.api.nvim_get_current_tabpage(), tab2)
    local layout2 = assert(ui.current_thread_windows())
    assert(layout2.twin ~= layout1.twin)
    assert(layout2.cwin ~= layout1.cwin)
    helpers.assert_eq(vim.api.nvim_win_get_buf(layout1.twin), bufs1.tbuf)
    helpers.assert_eq(vim.api.nvim_win_get_buf(layout2.twin), bufs2.tbuf)
    helpers.assert_eq(ui.active_ws_id(), ws2.id)
    helpers.assert_contains(ui._render_tabline(), "[2/2]")
  end)
end)

suite.test("citations resolve extensionless file:line and <CR> jumps from transcript", function()
  with_workspace("tv-citations", function(ws, repo)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.fn.writefile({ "all:", "\techo ok" }, repo .. "/Makefile")
    local p_ext, l_ext = ui.extract_citations("see Makefile:2 and helper.lua:1", 5, repo)
    helpers.assert_eq(p_ext, "Makefile")
    helpers.assert_eq(l_ext, 2)
    local p_second, l_second = ui.extract_citations("see Makefile:2 and helper.lua:1", 22, repo)
    helpers.assert_eq(p_second, "helper.lua")
    helpers.assert_eq(l_second, 1)

    local th = assert(thread.create({
      ws_id = ws.id,
      title = "Citations",
      messages = { { role = "assistant", text = "check helper.lua:2" } },
    }))
    assert(ui.open_thread(th.id))
    local twin = assert(ui.current_thread_windows()).twin
    local tbuf = assert(ui.buffers.get_buffers(th.id)).tbuf
    local cite_row = nil
    for i, line in ipairs(vim.api.nvim_buf_get_lines(tbuf, 0, -1, false)) do
      if line:find("helper.lua:2", 1, true) then
        cite_row = i
        break
      end
    end
    assert(cite_row ~= nil)
    vim.api.nvim_set_current_win(twin)
    vim.api.nvim_win_set_cursor(twin, { cite_row, 0 })
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
    helpers.assert_contains(vim.api.nvim_buf_get_name(0), "helper.lua")
    helpers.assert_eq(vim.api.nvim_win_get_cursor(0)[1], 2)
  end)
end)

suite.test(":PideSend dispatches composer text and prompts from Code tab with unread", function()
  with_workspace("tv-send", function(_, repo)
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local th = assert(ui.open_thread())
    local renders_before = ui.buffers.get_stats(th.id).full_renders
    ui.buffers.set_composer_text(th.id, "hello composer")
    vim.cmd("PideSend")
    helpers.wait_for(function()
      return th.status == "idle"
    end, 3000)

    helpers.assert_eq(ui.buffers.composer_text(th.id), "")
    helpers.assert_eq(#th.messages, 2)
    helpers.assert_eq(th.messages[2].text, "echo:hello composer")
    helpers.assert_eq(ui.buffers.get_stats(th.id).full_renders, renders_before + 1)

    assert(ui.activate_tab(1))
    vim.cmd("PideSend ping from file")
    helpers.wait_for(function()
      return th.status == "unread" and #th.messages >= 4
    end, 3000)
    helpers.assert_eq(th.messages[4].text, "echo:ping from file")
  end)
end)

suite.test(":PideSend! interrupts active turn and rolls back queued follow-up draft", function()
  with_workspace("tv-send-bang", function()
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    assert(thread.send(th.id, "HOLD:2"))
    assert(thread.send(th.id, "queued followup"))
    ui.buffers.set_composer_text(th.id, "urgent interrupt")
    vim.cmd("PideSend!")

    helpers.assert_eq(ui.buffers.composer_text(th.id), "queued followup")
    helpers.wait_for(function()
      local last = th.messages[#th.messages]
      return th.status == "idle" and last and last.text == "echo:urgent interrupt"
    end, 3000)
    helpers.assert_eq(th.messages[#th.messages].text, "echo:urgent interrupt")
  end)
end)

suite.test(
  "degraded >2k thread disables folding locally and restores on splits and short",
  function()
    with_workspace("tv-degraded", function(ws)
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local big_lines = {}
      for i = 1, 2600 do
        table.insert(big_lines, string.format("evidence line %d", i))
      end
      local th = assert(thread.create({
        ws_id = ws.id,
        title = "Degraded",
        messages = { { role = "assistant", text = table.concat(big_lines, "\n") } },
      }))
      assert(ui.open_thread(th.id))
      local tbuf = assert(ui.buffers.get_buffers(th.id)).tbuf
      while vim.api.nvim_buf_line_count(tbuf) <= 2000 do
        if ui.buffers.prepend_history(th.id, 500) == 0 then
          break
        end
      end
      helpers.assert_eq(ui.buffers.get_stats(th.id).ts_degraded, true)

      local twin = assert(ui.current_thread_windows()).twin
      vim.api.nvim_set_current_win(twin)
      local split_res =
        assert(require("pide.workspace").open_file_safely(ws.root .. "/helper.lua", 1))
      helpers.assert_eq(vim.wo[split_res.win].foldenable, true)

      assert(ui.open_thread(th.id))
      twin = assert(ui.current_thread_windows()).twin
      local short_th = assert(thread.create({
        ws_id = ws.id,
        title = "Short",
        messages = { { role = "assistant", text = "short" } },
      }))
      assert(ui.open_thread(short_th.id))
      helpers.assert_eq(vim.wo[twin].foldenable, true)
      assert(ui.open_thread(th.id))
      helpers.assert_eq(vim.wo[twin].foldenable, false)
    end)
  end
)

suite.test(":PideAttachImage, picker, winbar badge, and :PideSend send draft images", function()
  with_workspace("tv-attach-ui", function(_, repo)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local img_path = repo .. "/screen.png"
    write_sample_png(img_path)

    local th = assert(ui.open_thread())
    local layout = assert(ui.current_thread_windows())

    vim.cmd("PideAttachImage " .. vim.fn.fnameescape(img_path))
    helpers.assert_eq(#thread.draft_attachments(th.id), 1)
    ui.refresh_winbars()
    helpers.assert_contains(vim.wo[layout.cwin].winbar, "Img:1")

    local picker = assert(ui.open_image_picker(th.id))
    assert(picker.is_open())
    helpers.assert_contains(helpers.buf_text(picker.buf), "[attached] screen.png")
    picker.close()

    ui.buffers.set_composer_text(th.id, "inspect screenshot")
    vim.cmd("PideSend")
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages == 2
    end, 3000)

    helpers.assert_eq(#thread.draft_attachments(th.id), 0)
    helpers.assert_eq(th.messages[1].images[1].mime_type, "image/png")
    local tbuf = assert(ui.buffers.get_buffers(th.id)).tbuf
    helpers.assert_contains(helpers.buf_text(tbuf), "[image: image/png]")
    assert(not vim.wo[layout.cwin].winbar:find("Img:", 1, true))
  end)
end)

suite.test("composer winbar displays usage after turn end without transcript lines", function()
  with_workspace("tv-usage-turn", function()
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    local layout = assert(ui.current_thread_windows())
    local bufs = assert(ui.buffers.get_buffers(th.id))
    local usage_events = 0
    thread.on_event(function(ev)
      if ev.type == "usage_changed" and ev.thread_id == th.id then
        usage_events = usage_events + 1
      end
    end)

    assert(not eval_winbar(layout.cwin).str:find("ctx ", 1, true))
    assert(thread.send(th.id, "USAGE:84000:0.37"))
    helpers.wait_for(function()
      return th.status == "idle"
        and usage_events == 1
        and eval_winbar(layout.cwin).str:find("ctx 42% · $0.37", 1, true) ~= nil
    end, 3000)

    helpers.assert_contains(eval_winbar(layout.cwin).str, "mock-sonnet(high) · ctx 42% · $0.37")
    helpers.assert_eq(th.usage.context_percent, 42)
    helpers.assert_eq(th.usage.context_tokens, 84000)
    helpers.assert_eq(th.usage.context_window, 200000)
    helpers.assert_eq(th.usage.cost, 0.37)

    vim.wait(80, function()
      return usage_events > 1
    end, 15)
    helpers.assert_eq(usage_events, 1)

    local tbuf_text = helpers.buf_text(bufs.tbuf)
    assert(not tbuf_text:find("ctx 42%", 1, true))
    assert(not tbuf_text:find("$0.37", 1, true))
  end)
end)

suite.test("composer winbar resets context usage to ctx -- on compact", function()
  with_workspace("tv-usage-compact", function()
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    local layout = assert(ui.current_thread_windows())
    local bufs = assert(ui.buffers.get_buffers(th.id))
    local usage_events = 0
    thread.on_event(function(ev)
      if ev.type == "usage_changed" and ev.thread_id == th.id then
        usage_events = usage_events + 1
      end
    end)

    assert(thread.send(th.id, "USAGE:84000:0.37"))
    helpers.wait_for(function()
      return th.status == "idle" and usage_events == 1
    end, 3000)

    assert(thread.compact(th.id))
    helpers.wait_for(function()
      return usage_events == 2
        and eval_winbar(layout.cwin).str:find("ctx -- · $0.37", 1, true) ~= nil
    end, 3000)

    helpers.assert_eq(th.usage.context_percent, nil)
    helpers.assert_eq(th.usage.context_tokens, nil)
    local compacted_text = helpers.buf_text(bufs.tbuf)
    assert(not compacted_text:find("ctx --", 1, true))
    assert(not compacted_text:find("$0.37", 1, true))
  end)
end)

suite.test("composer winbar highlights context usage at or above 85% with PideWarn", function()
  with_workspace("tv-usage-warn", function()
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    local layout = assert(ui.current_thread_windows())

    assert(thread.send(th.id, "USAGE:168000:0.12"))
    helpers.wait_for(function()
      return th.status == "idle"
        and eval_winbar(layout.cwin, true).str:find("ctx 84% · $0.12", 1, true) ~= nil
    end, 3000)
    helpers.assert_eq(warn_slice(eval_winbar(layout.cwin, true)), nil)

    assert(thread.send(th.id, "USAGE:170000:0.25"))
    helpers.wait_for(function()
      return th.status == "idle"
        and eval_winbar(layout.cwin, true).str:find("ctx 85% · $0.37", 1, true) ~= nil
    end, 3000)

    helpers.assert_eq(warn_slice(eval_winbar(layout.cwin, true)), "ctx 85%")
    helpers.assert_eq(vim.api.nvim_get_hl(0, { name = "PideWarn" }).link, "WarningMsg")
  end)
end)

suite.test("composer winbar refreshes usage on turn_end between gated queued turns", function()
  with_workspace({
    prefix = "tv-usage-turn-end",
    reply_rules = {
      rules = {
        { contains = "FIRST_TURN", gate = "first-turn", reply = "turn-one-done" },
      },
    },
  }, function()
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    local layout = assert(ui.current_thread_windows())
    local saw_stream, turn_ends, agent_ends, usage_events = false, 0, 0, 0
    thread.on_event(function(ev)
      if ev.thread_id ~= th.id then
        return
      end
      if ev.type == "text_delta" then
        saw_stream = true
      elseif ev.type == "turn_end" then
        turn_ends = turn_ends + 1
      elseif ev.type == "agent_end" then
        agent_ends = agent_ends + 1
      elseif ev.type == "usage_changed" then
        usage_events = usage_events + 1
      end
    end)

    assert(thread.send(th.id, "FIRST_TURN"))
    helpers.wait_for(function()
      return saw_stream and th.status == "running"
    end, 3000, "expected gated first turn to start streaming")

    local queued = assert(thread.send(th.id, "HOLD:block"))
    helpers.assert_eq(queued.queued, true)
    assert(helpers.release_gate(th.id, "first-turn"))

    helpers.wait_for(function()
      return turn_ends == 1
        and usage_events == 1
        and eval_winbar(layout.cwin).str:find("ctx 0% · $0.00", 1, true) ~= nil
    end, 3000)

    helpers.assert_eq(agent_ends, 0)
    helpers.assert_eq(th.status, "running")
    helpers.assert_eq(th.usage.context_tokens, 15)

    assert(thread.stop(th.id))
    vim.wait(80, function()
      return usage_events > 1
    end, 15)
    helpers.assert_eq(usage_events, 1)
  end)
end)

suite.test("main thread marks subagent calls as external delegation without lineage", function()
  with_isolated_pi_agent_dir("tv-ext-delegation", function(ws)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    local layout = assert(ui.current_thread_windows())
    assert(not vim.wo[layout.twin].winbar:find("[pi-subagents]", 1, true))

    assert(thread.send(th.id, "SUBAGENT:audit-api"))
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages >= 4
    end, 3000)
    helpers.wait_for(function()
      return vim.wo[layout.twin].winbar:find("[pi-subagents]", 1, true) ~= nil
    end, 1500)

    local det = thread.pi_subagents_status(th.id)
    helpers.assert_eq(det.enabled, true)
    helpers.assert_contains(det.sources, "runtime_event")

    local tbuf = assert(ui.buffers.get_buffers(th.id)).tbuf
    local rendered = helpers.buf_text(tbuf)
    helpers.assert_contains(rendered, "- tool `subagent` [external delegation]")
    helpers.assert_contains(rendered, "#### Tool `subagent` [external delegation]")
    helpers.assert_eq(th.parent_id, nil)
    helpers.assert_eq(th.parent_ids, nil)
    helpers.assert_eq(#th.entry_lineage, 0)
    helpers.assert_eq(#th.queue.system, 0)
    helpers.assert_eq(#thread.list(ws.id), 1)
  end)
end)

suite.test("main thread winbar shows pi-subagents badge via get_commands", function()
  with_isolated_pi_agent_dir({
    prefix = "tv-pi-sub-cmd",
    setup_opts = {
      agent = {
        command = { helpers.PYTHON, "-u", helpers.MOCK_PI, "--with-subagents-cmd" },
        thinking = "high",
      },
    },
  }, function(ws)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    local layout = assert(ui.current_thread_windows())
    assert(not vim.wo[layout.twin].winbar:find("[pi-subagents]", 1, true))

    assert(thread.send(th.id, "hello"))
    helpers.wait_for(function()
      return th.status == "idle" and thread.pi_subagents_status(th.id).enabled == true
    end, 3000)
    helpers.wait_for(function()
      return vim.wo[layout.twin].winbar:find("[pi-subagents]", 1, true) ~= nil
    end, 1500)

    helpers.assert_contains(thread.pi_subagents_status(th.id).sources, "commands")
    helpers.assert_eq(th.parent_id, nil)
    helpers.assert_eq(#th.entry_lineage, 0)
    helpers.assert_eq(#th.queue.system, 0)
    helpers.assert_eq(#thread.list(ws.id), 1)
  end)
end)

suite.test("main thread winbar shows pi-subagents badge via system toolsAdded", function()
  with_isolated_pi_agent_dir({
    prefix = "tv-pi-sub-tools",
    setup_opts = {
      agent = {
        command = { helpers.PYTHON, "-u", helpers.MOCK_PI, "--with-subagents-tools" },
        thinking = "high",
      },
    },
  }, function(ws)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    local layout = assert(ui.current_thread_windows())
    assert(not vim.wo[layout.twin].winbar:find("[pi-subagents]", 1, true))

    assert(thread.send(th.id, "hello"))
    helpers.wait_for(function()
      return th.status == "idle" and thread.pi_subagents_status(th.id).enabled == true
    end, 3000)
    helpers.wait_for(function()
      return vim.wo[layout.twin].winbar:find("[pi-subagents]", 1, true) ~= nil
    end, 1500)

    helpers.assert_contains(thread.pi_subagents_status(th.id).sources, "runtime_tools")
    helpers.assert_eq(th.parent_id, nil)
    helpers.assert_eq(#th.entry_lineage, 0)
    helpers.assert_eq(#th.queue.system, 0)
    helpers.assert_eq(#thread.list(ws.id), 1)
  end)
end)

suite.test("offline thread detects pi-subagents from JSONL toolsAdded without client", function()
  with_isolated_pi_agent_dir("tv-pi-sub-offline", function(ws)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local sessions_dir = ws.root .. "/.pide/sessions"
    vim.fn.mkdir(sessions_dir, "p")
    local session_file = sessions_dir .. "/offline_tools.jsonl"
    vim.fn.writefile({
      vim.json.encode({ type = "session", id = "offline-s1", cwd = ws.root }),
      vim.json.encode({
        type = "message",
        id = "e1",
        message = { role = "system", toolsAdded = { "subagent", "bg_wait" } },
      }),
    }, session_file)

    local th = assert(thread.create({
      ws_id = ws.id,
      title = "Offline JSONL",
      session_file = session_file,
    }))
    local det = thread.pi_subagents_status(th.id)
    helpers.assert_eq(det.enabled, true)
    helpers.assert_contains(det.sources, "runtime_tools")

    assert(ui.open_thread(th.id))
    local layout = assert(ui.current_thread_windows())
    helpers.assert_contains(vim.wo[layout.twin].winbar, "[pi-subagents]")
  end)
end)

suite.test("offline thread detects pi-subagents from message tool_calls without file", function()
  with_isolated_pi_agent_dir("tv-pi-sub-offline-msg", function(ws)
    local thread = require("pide.thread")
    local th_msg = assert(thread.create({
      ws_id = ws.id,
      title = "Offline Messages",
      messages = {
        { role = "assistant", text = "delegating", tool_calls = { { name = "subagent" } } },
      },
    }))
    local det = thread.pi_subagents_status(th_msg.id)
    helpers.assert_eq(det.enabled, true)
    helpers.assert_contains(det.sources, "runtime_event")
  end)
end)

suite.test("thread view tabline renders 10x cold and 10x warm with zero spawns", function()
  with_workspace("tv-tabline-async", function(ws1, _, run_dir, ctx)
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    local pending = {}
    workspace.set_git_status_runner(function(cwd, args, on_done)
      table.insert(pending, { cwd = cwd, args = args, resolve = on_done })
    end)

    local ws2 = assert(workspace.create_managed({
      source_root = ws1.root,
      name = "Slow Git",
      branch = "feat/slow-git",
      worktree_base = run_dir .. "/wt-slow",
      silent = true,
    }))
    ws2.base_name = nil
    ws2.base_ref = nil
    assert(workspace.switch(ws2.id))
    local th = assert(ui.open_thread())

    local orig_system, orig_uv_spawn = vim.system, vim.uv.spawn
    ctx.on_cleanup("restore process spawn hooks", function()
      vim.system = orig_system
      vim.uv.spawn = orig_uv_spawn
    end)
    local spawns = 0
    vim.system = function(...)
      spawns = spawns + 1
      return orig_system(...)
    end
    vim.uv.spawn = function(...)
      spawns = spawns + 1
      return orig_uv_spawn(...)
    end

    for _ = 1, 10 do
      local line = ui._render_tabline()
      helpers.assert_contains(line, "Slow Git")
      helpers.assert_contains(line, "?")
    end
    helpers.assert_eq(spawns, 0)

    ui.buffers.set_composer_text(th.id, "responsive while git is slow")
    helpers.assert_eq(ui.buffers.composer_text(th.id), "responsive while git is slow")

    pending = {}
    assert(workspace.refresh_status_async(ws2.id, { force = true }))
    helpers.assert_eq(#pending, 1)
    pending[1].resolve({
      ok = true,
      code = 0,
      stdout = "# branch.oid 1111111\n# branch.head feat/slow-git\n",
      stderr = "",
    })

    local warm = assert(workspace.get_cached_status(ws2.id))
    helpers.assert_eq(warm.status, "ready")
    helpers.assert_eq(warm.base_ref, nil)

    spawns = 0
    for _ = 1, 10 do
      local line = ui._render_tabline()
      helpers.assert_contains(line, "feat/slow-git")
      assert(not line:find("?", 1, true))
    end
    helpers.assert_eq(spawns, 0)
  end)
end)

suite.test("Thread transcript preserves native n/N search without creating Threads", function()
  with_workspace("tv-search-n", function(ws)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(thread.create({
      ws_id = ws.id,
      title = "Searchable",
      messages = {
        {
          role = "assistant",
          text = "alpha needle one\nmiddle line\nbeta needle two\ngamma needle three",
        },
      },
    }))
    assert(ui.open_thread(th.id))
    local layout = assert(ui.current_thread_windows())
    local tbuf = assert(ui.buffers.get_buffers(th.id)).tbuf
    helpers.assert_eq(next(vim.fn.maparg("n", "n", false, true)), nil)

    vim.api.nvim_set_current_win(layout.twin)
    vim.api.nvim_win_set_cursor(layout.twin, { 1, 0 })
    vim.api.nvim_feedkeys("/needle" .. vim.keycode("<CR>"), "tx", false)
    local first_row = vim.api.nvim_win_get_cursor(layout.twin)[1]
    helpers.assert_contains(
      vim.api.nvim_buf_get_lines(tbuf, first_row - 1, first_row, false)[1],
      "one"
    )

    vim.api.nvim_feedkeys("n", "tx", false)
    local second_row = vim.api.nvim_win_get_cursor(layout.twin)[1]
    assert(second_row > first_row)
    helpers.assert_contains(
      vim.api.nvim_buf_get_lines(tbuf, second_row - 1, second_row, false)[1],
      "two"
    )
    helpers.assert_eq(#thread.list(ws.id), 1)

    vim.api.nvim_feedkeys("N", "tx", false)
    helpers.assert_eq(vim.api.nvim_win_get_cursor(layout.twin)[1], first_row)
  end)
end)

suite.test("Thread dot menu exposes tab actions and creates a new Thread via n", function()
  with_workspace("tv-dot-menu-new", function(ws)
    local menus = require("pide.menus")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    ui.configure_actions({
      open_more_menu = function(thread_id)
        return menus.open_more_menu(thread_id)
      end,
    })

    local th = assert(thread.create({ ws_id = ws.id, title = "MenuSource" }))
    assert(ui.open_thread(th.id))
    vim.api.nvim_set_current_win(assert(ui.current_thread_windows()).twin)

    vim.api.nvim_feedkeys(".", "x", false)
    local menu = assert(ui.floats.active_floats()[1])
    local menu_text = helpers.buf_text(menu.buf)
    helpers.assert_contains(menu_text, "New Thread")
    helpers.assert_contains(menu_text, ":PideTabPrev")
    helpers.assert_contains(menu_text, ":PideTabNext")
    helpers.assert_contains(menu_text, ":PideTab 1")
    vim.api.nvim_feedkeys("n", "x", false)
    helpers.assert_eq(#thread.list(ws.id), 2)
  end)
end)

suite.test("<Tab> and <S-Tab> preserve thread composer drafts and transcript cursor", function()
  with_workspace("tv-tab-cycle", function(ws)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th1 = assert(thread.create({
      ws_id = ws.id,
      title = "First",
      messages = { { role = "assistant", text = "line 1\nline 2\nline 3\nline 4" } },
    }))
    local th2 = assert(thread.create({
      ws_id = ws.id,
      title = "Second",
      messages = { { role = "assistant", text = "second thread body" } },
    }))

    assert(ui.open_thread(th1.id))
    ui.buffers.set_composer_text(th1.id, "draft in first thread")
    local layout1 = assert(ui.current_thread_windows())
    vim.api.nvim_set_current_win(layout1.twin)
    local t1_line =
      math.min(4, vim.api.nvim_buf_line_count(assert(ui.buffers.get_buffers(th1.id)).tbuf))
    vim.api.nvim_win_set_cursor(layout1.twin, { t1_line, 0 })

    vim.api.nvim_feedkeys(vim.keycode("<Tab>"), "x", false)
    helpers.assert_eq(ui.active_thread_id(), th2.id)
    ui.buffers.set_composer_text(th2.id, "draft in second thread")

    vim.api.nvim_feedkeys(vim.keycode("<S-Tab>"), "x", false)
    helpers.assert_eq(ui.active_thread_id(), th1.id)
    helpers.assert_eq(ui.buffers.composer_text(th1.id), "draft in first thread")
    helpers.assert_eq(
      vim.api.nvim_win_get_cursor(assert(ui.current_thread_windows()).twin)[1],
      t1_line
    )
  end)
end)

suite.test(":PideTab 1 and :PideTabNext preserve dirty code edits, cursor, and drafts", function()
  with_workspace("tv-pidetab-dirty", function(ws, repo)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local code_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(code_buf, 0, 1, false, { "local a = 100 -- dirty" })
    vim.api.nvim_win_set_cursor(0, { 3, 2 })

    local th1 = assert(thread.create({
      ws_id = ws.id,
      title = "First",
      messages = { { role = "assistant", text = "line 1\nline 2\nline 3\nline 4" } },
    }))
    local th2 = assert(thread.create({
      ws_id = ws.id,
      title = "Second",
      messages = { { role = "assistant", text = "second thread body" } },
    }))

    local _ = assert(ui.open_thread(th1.id))
    ui.buffers.set_composer_text(th1.id, "draft in first thread")
    local layout1 = assert(ui.current_thread_windows())
    vim.api.nvim_set_current_win(layout1.twin)
    local t1_line =
      math.min(4, vim.api.nvim_buf_line_count(assert(ui.buffers.get_buffers(th1.id)).tbuf))
    vim.api.nvim_win_set_cursor(layout1.twin, { t1_line, 0 })
    local _ = assert(ui.open_thread(th2.id))
    ui.buffers.set_composer_text(th2.id, "draft in second thread")

    vim.cmd("PideTab 1")
    helpers.assert_eq(vim.api.nvim_get_current_buf(), code_buf)
    helpers.assert_eq(vim.bo[code_buf].modified, true)
    helpers.assert_eq(
      vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1],
      "local a = 100 -- dirty"
    )
    helpers.assert_eq(vim.api.nvim_win_get_cursor(0)[1], 3)

    vim.cmd("PideTabNext")
    helpers.assert_eq(ui.active_thread_id(), th1.id)
    helpers.assert_eq(ui.buffers.composer_text(th1.id), "draft in first thread")
    helpers.assert_eq(
      vim.api.nvim_win_get_cursor(assert(ui.current_thread_windows()).twin)[1],
      t1_line
    )

    vim.cmd("PideTabNext")
    helpers.assert_eq(ui.active_thread_id(), th2.id)
    helpers.assert_eq(ui.buffers.composer_text(th2.id), "draft in second thread")
  end)
end)

suite.test(":PideTabNext and :PideTabPrev re-enter and leave Diff tab cleanly", function()
  with_workspace("tv-diff-reentry", function(ws, repo)
    local review = require("pide.review")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local code_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(code_buf, 0, 1, false, { "local a = 100 -- dirty" })
    vim.api.nvim_win_set_cursor(0, { 3, 2 })
    vim.fn.writefile({ "local x = 10", "local y = 20", "return x + y" }, repo .. "/helper.lua")

    local th1 = assert(thread.create({ ws_id = ws.id, title = "First" }))
    local th2 = assert(thread.create({ ws_id = ws.id, title = "Second" }))
    assert(ui.open_thread(th1.id))
    assert(ui.open_thread(th2.id))

    assert(review.open())
    assert(review.current() ~= nil)

    vim.cmd("PideTab 1")
    helpers.assert_eq(review.current(), nil)
    helpers.assert_eq(vim.api.nvim_get_current_buf(), code_buf)

    vim.cmd("PideTabNext")
    vim.cmd("PideTabNext")
    vim.cmd("PideTabNext")
    assert(review.current() ~= nil, ":PideTabNext must re-enter Diff tab cleanly")

    vim.cmd("PideTabPrev")
    helpers.assert_eq(review.current(), nil)
    helpers.assert_eq(ui.active_thread_id(), th2.id)

    vim.cmd("PideTab 1")
    helpers.assert_eq(vim.api.nvim_get_current_buf(), code_buf)
    helpers.assert_eq(vim.bo[code_buf].modified, true)
    helpers.assert_eq(vim.api.nvim_win_get_cursor(0)[1], 3)
  end)
end)

suite.test("Queue Shelf m moves queued rework across lanes without changing Composer", function()
  with_workspace("tv-shelf-m", function(ws)
    local review = require("pide.review")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    local rev_run, finding = create_rework_finding(review, ws.id, th.id, "Rework for shelf m")

    ui.buffers.set_composer_text(th.id, "existing composer")
    assert(thread.send(th.id, "HOLD:shelf-m"))
    assert(thread.send(th.id, { text = "existing-steer" }, { steer = true }))
    local rw = assert(review.route_rework(ws.id, rev_run.review_run_id, {
      thread_id = th.id,
      finding_ids = { finding.finding_id },
    }))

    local shelf = assert(ui.toggle_queue_shelf())
    select_shelf_row(shelf, "Rework requested")
    vim.api.nvim_feedkeys("m", "x", false)

    helpers.assert_eq(#th.queue.steering, 2)
    helpers.assert_eq(th.queue.steering[2].id, rw.send_result.item.id)
    helpers.assert_eq(ui.buffers.composer_text(th.id), "existing composer")
    local run_mid = assert(review.get_review_run(rev_run.review_run_id, ws.id))
    helpers.assert_eq(run_mid.rework_delivery_id, rw.delivery_id)
    helpers.assert_eq(run_mid.rework_status, "queued")
    assert(thread.abort(th.id))
  end)
end)

suite.test("Queue Shelf d removes queued comment follow-up back to draft", function()
  with_workspace({
    prefix = "tv-shelf-d",
    reply_rules = {
      rules = {
        { contains = "seed-comment", reply = "[C-1] initial archived reply" },
      },
    },
  }, function(ws)
    local comments = require("pide.comments")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      side = "modified",
      start_line = 1,
      end_line = 1,
      text = "seed-comment",
    }))
    assert(comments.send_comments({
      ws_id = ws.id,
      target_thread_id = th.id,
      comment_ids = { c1.id },
      notify = false,
    }))
    helpers.wait_for(function()
      local cur = comments.get(c1.id, ws.id)
      return th.status == "idle" and cur and #cur.messages == 2
    end, 4000, "initial comment reply should archive")
    assert(comments.set_follow_up(c1.id, "follow-up question", ws.id))

    ui.buffers.set_composer_text(th.id, "existing composer")
    assert(thread.send(th.id, "HOLD:shelf-d"))
    assert(comments.send_comments({
      ws_id = ws.id,
      target_thread_id = th.id,
      comment_ids = { c1.id },
      notify = false,
    }))

    local shelf = assert(ui.toggle_queue_shelf())
    select_shelf_row(shelf, "follow-up question")
    vim.api.nvim_feedkeys("d", "x", false)

    helpers.assert_eq(#th.queue.follow_up, 0)
    helpers.assert_eq(ui.buffers.composer_text(th.id), "existing composer")
    local c_after_d = assert(comments.get(c1.id, ws.id))
    helpers.assert_eq(c_after_d.persisted, "sent")
    helpers.assert_eq(c_after_d.draft_follow_up, "follow-up question")
    helpers.assert_eq(#c_after_d.messages, 2)
    assert(thread.abort(th.id))
  end)
end)

suite.test("Queue Shelf r withdraws queued item and merges text, refs, and images", function()
  with_workspace("tv-shelf-r", function(_, repo)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local img_path = repo .. "/shot.png"
    write_sample_png(img_path)

    local th = assert(ui.open_thread())
    ui.buffers.set_composer_text(th.id, "existing composer")
    th.composer_refs = { "app.lua:1" }

    assert(thread.send(th.id, "HOLD:shelf-r"))
    local q_s = assert(thread.send(th.id, {
      text = "steer-withdraw",
      refs = { "app.lua:1", "app.lua:2" },
      attachments = { img_path },
    }, { steer = true }))

    local shelf = assert(ui.toggle_queue_shelf())
    select_shelf_row(shelf, "steer-withdraw")
    vim.api.nvim_feedkeys("r", "x", false)

    helpers.assert_eq(q_s.item.phase, "withdrawn")
    helpers.assert_eq(ui.buffers.composer_text(th.id), "existing composer\nsteer-withdraw")
    helpers.assert_eq(th.composer_refs, { "app.lua:1", "app.lua:2" })
    helpers.assert_eq(#th.draft_attachments, 1)
    helpers.assert_eq(th.draft_attachments[1].name, "shot.png")
    assert(thread.abort(th.id))
  end)
end)

suite.test("Queue Shelf D clears active queued rework after confirmation", function()
  with_workspace("tv-shelf-D", function(ws)
    local review = require("pide.review")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    local rev_run, finding = create_rework_finding(review, ws.id, th.id, "Rework for shelf D")

    ui.buffers.set_composer_text(th.id, "existing composer")
    assert(thread.send(th.id, "HOLD:shelf-D"))
    assert(review.route_rework(ws.id, rev_run.review_run_id, {
      thread_id = th.id,
      finding_ids = { finding.finding_id },
    }))

    assert(ui.toggle_queue_shelf())
    vim.api.nvim_feedkeys("D", "x", false)
    local picker = assert(ui.floats.active_floats()[1])
    helpers.assert_contains(helpers.buf_text(picker.buf), "0 steer, 1 follow-up")
    vim.api.nvim_feedkeys("y", "x", false)

    helpers.assert_eq(#th.queue.steering, 0)
    helpers.assert_eq(#th.queue.follow_up, 0)
    helpers.assert_eq(ui.buffers.composer_text(th.id), "existing composer")
    local run_done = assert(review.get_review_run(rev_run.review_run_id, ws.id))
    helpers.assert_eq(run_done.rework_delivery_id, nil)
    assert(thread.abort(th.id))
  end)
end)

suite.test("Queue Shelf r/d/m error paths sync Composer when sibling replay rolls back", function()
  with_workspace({
    prefix = "tv-shelf-err-sync",
    reply_rules = {
      command_faults = {
        clear_queue = {
          {
            action = "accept",
            rewrite_removed = { steering = {}, followUp = { "sib-r", "mismatch-r" } },
          },
          {
            action = "accept",
            rewrite_removed = { steering = {}, followUp = { "sib-d", "mismatch-d" } },
          },
          {
            action = "accept",
            rewrite_removed = { steering = {}, followUp = { "sib-m", "mismatch-m" } },
          },
        },
      },
    },
  }, function(_, repo)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    assert(thread.send(th.id, "HOLD:shelf-err-sync"))
    local shelf = assert(ui.toggle_queue_shelf())

    for _, case in ipairs({
      { key = "r", sib = "sib-r", tgt = "tgt-r" },
      { key = "d", sib = "sib-d", tgt = "tgt-d" },
      { key = "m", sib = "sib-m", tgt = "tgt-m" },
    }) do
      ui.buffers.set_composer_text(th.id, "base-" .. case.key)
      local img_path = repo .. "/" .. case.sib .. ".png"
      write_sample_png(img_path)
      assert(thread.send(th.id, { text = case.sib, attachments = { img_path } }))
      assert(thread.send(th.id, { text = case.tgt }))
      helpers.wait_for(function()
        return helpers.buf_text(shelf.buf):find(case.tgt, 1, true) ~= nil
      end, 500, "Shelf should render target " .. case.tgt)

      assert(os.remove(img_path))
      select_shelf_row(shelf, case.tgt)
      vim.api.nvim_feedkeys(case.key, "x", false)

      helpers.assert_eq(
        ui.buffers.composer_text(th.id),
        "base-" .. case.key .. "\n" .. case.sib,
        "Composer buffer must sync rolled-back sibling on " .. case.key
      )
      th.queue.follow_up = {}
    end
    assert(thread.abort(th.id))
  end)
end)

suite.test("thread rename refreshes Nav, Tabline, and winbar live", function()
  with_workspace("tv-rename-live", function(ws, repo)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local th1 = assert(ui.open_thread(nil, { create_new = true }))
    assert(thread.create({ ws_id = ws.id, title = "Second" }))
    local nav = assert(ui.open_nav())
    vim.api.nvim_set_current_win(assert(ui.current_thread_windows()).twin)

    assert(thread.rename(th1.id, "Renamed Alpha"))
    helpers.assert_contains(ui._render_tabline(), "Renamed Alpha")
    local layout = assert(ui.current_thread_windows())
    helpers.assert_contains(vim.wo[layout.twin].winbar, "Renamed Alpha")
    helpers.assert_contains(helpers.buf_text(nav.buf), "Renamed Alpha")
  end)
end)

suite.test("thread delete rolls back on store write failure without closing panes", function()
  with_workspace("tv-delete-rollback", function(ws, repo, _, ctx)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local th1 = assert(ui.open_thread(nil, { create_new = true }))
    local layout = assert(ui.current_thread_windows())
    local bufs1 = assert(ui.buffers.get_buffers(th1.id))

    local orig_write = ws.store.write_json
    ctx.on_cleanup("restore store.write_json", function()
      ws.store.write_json = orig_write
    end)
    ws.store.write_json = function()
      return false, "disk full"
    end

    local fail_del = thread.delete(th1.id)
    helpers.assert_eq(fail_del, nil)
    assert(vim.api.nvim_win_is_valid(layout.twin))
    helpers.assert_eq(vim.wo[layout.twin].winfixbuf, true)
    assert(vim.api.nvim_buf_is_valid(bufs1.tbuf))
    assert(vim.api.nvim_buf_is_valid(bufs1.cbuf))
  end)
end)

suite.test("thread delete wipes buffers while leaving sibling code window untouched", function()
  with_workspace("tv-delete-sibling", function(ws, repo)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local app_buf = vim.api.nvim_get_current_buf()
    vim.cmd("vsplit " .. vim.fn.fnameescape(repo .. "/helper.lua"))
    local sibling_win = vim.api.nvim_get_current_win()
    local sibling_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_win_set_cursor(sibling_win, { 2, 0 })

    vim.api.nvim_set_current_win(vim.fn.win_findbuf(app_buf)[1])
    local th1 = assert(ui.open_thread(nil, { create_new = true }))
    assert(thread.create({ ws_id = ws.id, title = "Second" }))
    local bufs1 = assert(ui.buffers.get_buffers(th1.id))

    assert(thread.delete(th1.id))
    helpers.assert_eq(vim.api.nvim_buf_is_valid(bufs1.tbuf), false)
    helpers.assert_eq(vim.api.nvim_buf_is_valid(bufs1.cbuf), false)
    helpers.assert_eq(ui.buffers.get_buffers(th1.id), nil)
    assert(vim.api.nvim_win_is_valid(sibling_win))
    helpers.assert_eq(vim.api.nvim_win_get_buf(sibling_win), sibling_buf)
    helpers.assert_eq(vim.api.nvim_win_get_cursor(sibling_win)[1], 2)
  end)
end)

suite.test("deleting last Thread clears winfixbuf, preserves sibling, and updates Nav", function()
  with_workspace("tv-delete-last", function(_, repo)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local app_buf = vim.api.nvim_get_current_buf()
    vim.cmd("vsplit " .. vim.fn.fnameescape(repo .. "/helper.lua"))
    local sibling_win = vim.api.nvim_get_current_win()
    local sibling_buf = vim.api.nvim_get_current_buf()

    vim.api.nvim_set_current_win(vim.fn.win_findbuf(app_buf)[1])
    local th = assert(ui.open_thread(nil, { create_new = true }))
    local _ = assert(thread.rename(th.id, "LastThread"))
    local nav = assert(ui.open_nav())
    local bufs = assert(ui.buffers.get_buffers(th.id))
    local layout = assert(ui.current_thread_windows())
    vim.api.nvim_set_current_win(layout.twin)
    helpers.assert_eq(vim.wo[layout.twin].winfixbuf, true)
    helpers.assert_eq(vim.wo[layout.cwin].winfixbuf, true)

    assert(thread.delete(th.id))
    helpers.assert_eq(vim.api.nvim_buf_is_valid(bufs.tbuf), false)
    helpers.assert_eq(vim.api.nvim_buf_is_valid(bufs.cbuf), false)
    helpers.assert_eq(ui.current_thread_windows(), nil)
    assert(vim.api.nvim_win_is_valid(sibling_win))
    helpers.assert_eq(vim.api.nvim_win_get_buf(sibling_win), sibling_buf)
    helpers.assert_eq(vim.wo[vim.api.nvim_get_current_win()].winfixbuf, false)
    assert(not helpers.buf_text(nav.buf):find("LastThread", 1, true))
  end)
end)

suite.test("thread delete falls back cleanly to open-only diff tab", function()
  with_workspace("tv-delete-diff-fallback", function(ws)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local diff_opened = 0
    local diff_buf = vim.api.nvim_create_buf(true, true)
    assert(ui.register_diff_tab({
      id = "open-only-diff",
      label = "OpenOnlyDiff",
      ws_id = ws.id,
      open = function()
        diff_opened = diff_opened + 1
        vim.api.nvim_win_set_buf(vim.api.nvim_get_current_win(), diff_buf)
      end,
    }))
    local th1 = assert(ui.open_thread(nil, { create_new = true }))
    local th_bg = assert(thread.create({ ws_id = ws.id, title = "BackgroundIdle" }))

    assert(thread.delete(th_bg.id))
    helpers.assert_eq(ui.active_thread_id(), th1.id)
    helpers.assert_eq(diff_opened, 0)

    assert(thread.delete(th1.id))
    helpers.assert_eq(diff_opened, 1)
    helpers.assert_eq(vim.api.nvim_get_current_buf(), diff_buf)
    local active_idx, active_tab = ui.active_tab(ws.id)
    helpers.assert_eq(active_idx, 1)
    helpers.assert_eq(active_tab.kind, "diff")
  end)
end)

suite.test("deleting Thread while Plan View is open clears winfixbuf and buffer", function()
  with_workspace("tv-delete-plan-view", function(_, repo)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(ui.open_thread(nil, { create_new = true }))
    local plan_st = assert(ui.open_plan_view({ thread_id = th.id }))
    local plan_buf = plan_st.frame.buf
    helpers.assert_eq(vim.wo[plan_st.frame.win].winfixbuf, true)
    helpers.assert_contains(vim.api.nvim_buf_get_name(plan_buf), "pide://plan/" .. th.id)

    assert(thread.delete(th.id))

    helpers.assert_eq(ui.current_plan_view(), nil)
    helpers.assert_eq(vim.api.nvim_buf_is_valid(plan_buf), false)
    local cur_win = vim.api.nvim_get_current_win()
    assert(vim.api.nvim_win_is_valid(cur_win))
    helpers.assert_eq(vim.wo[cur_win].winfixbuf, false)

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    helpers.assert_contains(vim.api.nvim_buf_get_name(0), "app.lua")
  end)
end)

suite.test("background shelf retains original thread_id and displays removed label", function()
  with_workspace("tv-bg-removed-target", function(ws, repo)
    local background = require("pide.background")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local th1 = assert(thread.create({ ws_id = ws.id, title = "BuildWorker" }))

    local task = assert(background.start({
      ws_id = ws.id,
      thread_id = th1.id,
      command = { helpers.PYTHON, "-c", "print('done')" },
      reason = "build check",
    }))
    helpers.wait_for(function()
      local cur = background.get(task.task_id)
      return cur and cur.status == "completed"
    end, 3000, "background task should finish")

    assert(thread.delete(th1.id))

    local bg_rec = assert(background.get(task.task_id))
    helpers.assert_eq(bg_rec.thread_id, th1.id)
    local shelf = assert(ui.open_background_shelf())
    helpers.assert_contains(helpers.buf_text(shelf.buf), th1.id .. " (removed)")
  end)
end)

suite.test("comments retain removed target_thread_id and require reselection", function()
  with_workspace("tv-comments-removed-target", function(ws, repo)
    local comments = require("pide.comments")
    local thread = require("pide.thread")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local th1 = assert(thread.create({ ws_id = ws.id, title = "TargetWorker" }))
    local th2 = assert(thread.create({ ws_id = ws.id, title = "FallbackWorker" }))

    local c = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "Initial note",
    }))
    assert(comments.mark_sent(c.id, { target_thread_id = th1.id, target_label = th1.title }))
    assert(comments.set_follow_up(c.id, "Follow-up after removal", ws.id))

    local dock = assert(comments.open_dock())
    dock.target_mode = "thread"
    dock.target_thread_id = th1.id
    comments.refresh_dock()

    assert(thread.delete(th1.id))
    helpers.wait_for(function()
      return helpers.buf_text(dock.buf):find("(removed) " .. th1.id:sub(1, 8), 1, true) ~= nil
    end, 2000, "Comment Dock must display removed-target label")
    helpers.assert_eq(dock.target_thread_id, th1.id)
    helpers.assert_eq(assert(comments.get(c.id, ws.id)).target_thread_id, th1.id)

    local implicit_res, implicit_err = comments.send_comments({
      ws_id = ws.id,
      comment_ids = { c.id },
      notify = false,
    })
    helpers.assert_eq(implicit_res, nil)
    helpers.assert_contains(tostring(implicit_err), "removed thread")

    local explicit_res = assert(comments.send_comments({
      ws_id = ws.id,
      comment_ids = { c.id },
      target_thread_id = th2.id,
      notify = false,
    }))
    helpers.assert_eq(explicit_res.thread.id, th2.id)
    helpers.wait_for(function()
      return th2.status == "idle" or th2.status == "unread"
    end, 3000)
  end)
end)

suite.test("ReviewRun retains thread_id and target_thread_id after Thread deletion", function()
  with_workspace("tv-review-removed-target", function(ws)
    local review = require("pide.review")
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "ReviewWorker" }))
    local rev_run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = th.id,
      target_thread_id = th.id,
      axes = { standards = true, spec = false },
      status = "completed",
    }))

    assert(thread.delete(th.id))

    local stored = assert(review.get_review_run(rev_run.review_run_id, ws.id))
    helpers.assert_eq(stored.thread_id, th.id)
    helpers.assert_eq(stored.target_thread_id, th.id)
  end)
end)

suite.test("composer file picker excludes .git/.pide in repo and worktree and shows [+]", function()
  with_workspace("tv-ctx-file-picker", function(ws1, repo1, run_dir)
    local thread = require("pide.thread")
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    assert(vim.fn.mkdir(repo1 .. "/.pide/notes", "p") == 1)
    vim.fn.writefile({ "secret internal" }, repo1 .. "/.pide/notes/hidden.txt")

    local ws2 = assert(workspace.create_managed({
      source_root = repo1,
      name = "ctx-other-ws",
      branch = "feat/ctx-other-ws",
      worktree_base = run_dir .. "/wt",
      silent = true,
    }))
    vim.fn.writefile({ "other ws file" }, ws2.root .. "/foreign.lua")

    vim.cmd("edit " .. vim.fn.fnameescape(repo1 .. "/app.lua"))
    vim.api.nvim_buf_set_lines(0, 0, 1, false, { "local a = 42 -- dirty" })
    local th = assert(ui.open_thread())

    local saw_foreign = false
    for _, root in ipairs({ ws1.root, ws2.root }) do
      for _, f in ipairs(ui.composer_context.scan_workspace_files(root)) do
        assert(f.rel ~= ".git")
        assert(not vim.startswith(f.rel, ".git/"))
        assert(f.rel ~= ".pide")
        assert(not vim.startswith(f.rel, ".pide/"))
        if root == ws2.root and f.rel == "foreign.lua" then
          saw_foreign = true
        end
      end
    end
    assert(saw_foreign, "worktree scan must return normal workspace files")

    local file_picker = assert(ui.open_composer_context_file(th.id))
    local fp_text = helpers.buf_text(file_picker.buf)
    helpers.assert_contains(fp_text, "app.lua [+]")
    assert(not fp_text:find("hidden.txt", 1, true))
    file_picker.confirm()
    helpers.assert_eq(#thread.composer_refs(th.id), 1)
  end)
end)

suite.test("composer buffer and diagnostics pickers scope to active workspace", function()
  with_workspace("tv-ctx-buf-diag", function(_, repo1, run_dir, ctx)
    local thread = require("pide.thread")
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    local ws2 = assert(workspace.create_managed({
      source_root = repo1,
      name = "ctx-other-ws",
      branch = "feat/ctx-other-ws",
      worktree_base = run_dir .. "/wt",
      silent = true,
    }))
    vim.fn.writefile({ "other ws file" }, ws2.root .. "/foreign.lua")
    vim.cmd("edit " .. vim.fn.fnameescape(ws2.root .. "/foreign.lua"))

    vim.cmd("edit " .. vim.fn.fnameescape(repo1 .. "/app.lua"))
    local app_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(app_buf, 0, 1, false, { "local a = 42 -- dirty" })

    local diag_ns = vim.api.nvim_create_namespace("tv_ctx_diag")
    ctx.on_cleanup("reset diagnostics", function()
      if vim.api.nvim_buf_is_valid(app_buf) then
        vim.diagnostic.reset(diag_ns, app_buf)
      end
    end)
    vim.diagnostic.set(diag_ns, app_buf, {
      {
        lnum = 0,
        col = 6,
        severity = vim.diagnostic.severity.WARN,
        source = "test_lsp",
        message = "shadowed variable a",
      },
    })

    local th = assert(ui.open_thread())
    local buf_picker = assert(ui.open_composer_context_buffer(th.id))
    local bp_text = helpers.buf_text(buf_picker.buf)
    helpers.assert_contains(bp_text, "app.lua [+]")
    assert(not bp_text:find("foreign.lua", 1, true))
    buf_picker.confirm()
    helpers.assert_eq(#thread.composer_refs(th.id), 1)

    local diag_picker = assert(ui.open_composer_context_diagnostics(th.id))
    helpers.assert_contains(helpers.buf_text(diag_picker.buf), "workspace (1 item)")
    diag_picker.confirm()
    helpers.assert_eq(#thread.composer_refs(th.id), 2)
  end)
end)

suite.test("composer git diff picker lists modified files and excludes untracked", function()
  with_workspace("tv-ctx-diff-picker", function(_, repo1)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.fn.writefile({ "local x = 10", "return x" }, repo1 .. "/helper.lua")
    vim.fn.writefile({ "untracked scratch" }, repo1 .. "/untracked.lua")
    local th = assert(ui.open_thread())

    local diff_picker = assert(ui.open_composer_context_git_diff(th.id))
    local dp_text = helpers.buf_text(diff_picker.buf)
    helpers.assert_contains(dp_text, "Working tree (HEAD)")
    helpers.assert_contains(dp_text, "helper.lua (M)")
    assert(not dp_text:find("untracked.lua", 1, true))
    diff_picker.confirm()
    helpers.assert_eq(#thread.composer_refs(th.id), 1)
  end)
end)

suite.test("composer manage picker inspects ref on <CR> and removes ref on d", function()
  with_workspace("tv-ctx-manage", function(_, repo1)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo1 .. "/app.lua"))
    local app_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(app_buf, 0, 1, false, { "local a = 42 -- dirty" })

    local th = assert(ui.open_thread())
    assert(ui.composer_context.add_file(th.id, "app.lua"))
    assert(ui.composer_context.add_buffer(th.id, app_buf))

    local layout = assert(ui.current_thread_windows())
    helpers.assert_contains(vim.wo[layout.cwin].winbar, "refs(2)")

    local manage = assert(ui.open_composer_context_manage(th.id))
    local m_text = helpers.buf_text(manage.buf)
    helpers.assert_contains(m_text, "Selected Context · 2 refs")
    helpers.assert_contains(m_text, "app.lua [+]")
    manage.confirm()

    local inspect = assert(ui.floats.active_floats()[1])
    local inspect_text = helpers.buf_text(inspect.buf)
    helpers.assert_contains(inspect_text, "Source:  file")
    helpers.assert_contains(inspect_text, "Target:  app.lua")
    inspect.close({ restore_focus = true })

    local manage2 = assert(ui.open_composer_context_manage(th.id))
    helpers.assert_contains(helpers.buf_text(manage2.buf), "Selected Context · 2 refs")
    vim.api.nvim_feedkeys("d", "x", false)
    helpers.assert_eq(#thread.composer_refs(th.id), 1)
    helpers.assert_contains(vim.wo[layout.cwin].winbar, "refs(1)")
    ui.floats.close_overlays()
  end)
end)

suite.test("transcript shows compact context summary and <CR> expands preview", function()
  with_workspace("tv-ctx-transcript", function(_, repo)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.fn.writefile({ "UNIQUE_RAW_SENTINEL_LINE_98765" }, repo .. "/app.lua")
    local th = assert(ui.open_thread())
    assert(ui.composer_context.add_file(th.id, "app.lua"))

    ui.buffers.set_composer_text(th.id, "explain sentinel")
    vim.cmd("PideSend")
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages >= 2
    end, 3000)

    helpers.assert_eq(#thread.composer_refs(th.id), 0)
    local layout = assert(ui.current_thread_windows())
    assert(not vim.wo[layout.cwin].winbar:find("refs(", 1, true))

    local t_lines =
      vim.api.nvim_buf_get_lines(assert(ui.buffers.get_buffers(th.id)).tbuf, 0, -1, false)
    local summary_row, user_has_raw, in_user = nil, false, false
    for i, line in ipairs(t_lines) do
      if line == "### You" then
        in_user = true
      elseif line == "### Agent" then
        in_user = false
      elseif in_user then
        if line:find("> [context:", 1, true) then
          summary_row = i
        end
        if line:find("UNIQUE_RAW_SENTINEL_LINE_98765", 1, true) then
          user_has_raw = true
        end
      end
    end
    assert(summary_row ~= nil, "transcript must render compact context summary")
    helpers.assert_eq(user_has_raw, false)

    vim.api.nvim_set_current_win(layout.twin)
    vim.api.nvim_win_set_cursor(layout.twin, { summary_row, 0 })
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)

    local preview = assert(ui.floats.active_floats()[1])
    helpers.assert_contains(helpers.buf_text(preview.buf), "UNIQUE_RAW_SENTINEL_LINE_98765")
    preview.close({ restore_focus = true })
  end)
end)

suite.test("transcript <CR> expands exact turn snapshot when two turns share summary", function()
  with_workspace("tv-ctx-exact-turn", function(_, repo)
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    vim.fn.writefile({ "TURN_ONE_FROZEN_AAA!" }, repo .. "/app.lua")
    assert(ui.composer_context.add_file(th.id, "app.lua"))
    ui.buffers.set_composer_text(th.id, "first turn")
    vim.cmd("PideSend")
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages >= 2
    end, 3000)

    vim.fn.writefile({ "TURN_TWO_FROZEN_BBB!" }, repo .. "/app.lua")
    assert(ui.composer_context.add_file(th.id, "app.lua"))
    ui.buffers.set_composer_text(th.id, "second turn")
    vim.cmd("PideSend")
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages >= 4
    end, 3000)

    local layout = assert(ui.current_thread_windows())
    local t_lines =
      vim.api.nvim_buf_get_lines(assert(ui.buffers.get_buffers(th.id)).tbuf, 0, -1, false)
    local summary_rows = {}
    for i, line in ipairs(t_lines) do
      if line:find("> [context:", 1, true) then
        table.insert(summary_rows, i)
      end
    end
    helpers.assert_eq(#summary_rows, 2)
    helpers.assert_eq(t_lines[summary_rows[1]], t_lines[summary_rows[2]])

    vim.api.nvim_set_current_win(layout.twin)
    vim.api.nvim_win_set_cursor(layout.twin, { summary_rows[1], 0 })
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
    local p1 = assert(ui.floats.active_floats()[1])
    local p1_text = helpers.buf_text(p1.buf)
    helpers.assert_contains(p1_text, "TURN_ONE_FROZEN_AAA!")
    assert(not p1_text:find("TURN_TWO_FROZEN_BBB!", 1, true))
    p1.close({ restore_focus = true })

    vim.api.nvim_set_current_win(layout.twin)
    vim.api.nvim_win_set_cursor(layout.twin, { summary_rows[2], 0 })
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
    local p2 = assert(ui.floats.active_floats()[1])
    local p2_text = helpers.buf_text(p2.buf)
    helpers.assert_contains(p2_text, "TURN_TWO_FROZEN_BBB!")
    assert(not p2_text:find("TURN_ONE_FROZEN_AAA!", 1, true))
    p2.close({ restore_focus = true })
  end)
end)

suite.test("Composer Normal <C-x> pickers keep Insert completion and <C-x><CR> intact", function()
  with_workspace("tv-ctx-keys-insert", function()
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    local layout = assert(ui.current_thread_windows())
    local cbuf = assert(ui.buffers.get_buffers(th.id)).cbuf
    vim.api.nvim_set_current_win(layout.cwin)

    for _, lhs in ipairs({
      "<C-x>f",
      "<C-x>b",
      "<C-x>d",
      "<C-x>g",
      "<C-x>r",
      "<C-x><C-f>",
      "<C-x><C-o>",
    }) do
      helpers.assert_eq(next(vim.fn.maparg(lhs, "i", false, true)), nil)
    end
    assert(next(vim.fn.maparg("<C-x><CR>", "i", false, true)) ~= nil)
    assert(next(vim.fn.maparg("<C-x><CR>", "n", false, true)) ~= nil)

    for _, key in ipairs({ "f", "b", "d", "g", "r" }) do
      vim.api.nvim_feedkeys(vim.keycode("<C-x>" .. key), "x", false)
      local flt = assert(ui.floats.active_floats()[1])
      flt.close({ restore_focus = true })
    end

    vim.api.nvim_buf_set_lines(cbuf, 0, -1, false, { "hello via fallback" })
    vim.api.nvim_set_current_win(layout.cwin)
    vim.api.nvim_feedkeys(vim.keycode("A<C-x><CR>"), "tx", false)
    vim.cmd("stopinsert")
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages >= 2
    end, 3000)
    helpers.assert_eq(th.messages[1].text, "hello via fallback")
  end)
end)

suite.run()
