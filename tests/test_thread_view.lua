local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local REPO_FILES = {
  ["app.lua"] = { "local a = 1", "local b = 2", "return a + b" },
  ["other.lua"] = { "local x = 10", "return x" },
}

local function with_workspace(prefix, fn)
  helpers.with_workspace({
    prefix = prefix or "tv",
    files = REPO_FILES,
  }, function(ctx)
    fn(ctx.ws, ctx.repo, ctx.run_dir)
  end)
end

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test("send_keys resolves defaults/overrides and parses :PideSend args", function()
  local send_keys = require("pide.ui").send_keys

  local defaults = assert(send_keys.resolve({}))
  assert(defaults.send_key == "<C-CR>" and defaults.fallback_key == "<C-x><CR>")

  local custom = assert(send_keys.resolve({
    send_key = "<D-CR>",
    composer_send_fallback = false,
  }))
  assert(custom.send_key == "<D-CR>" and custom.fallback_key == nil)

  local bad, err = send_keys.resolve({ send_key = "" })
  assert(bad == nil and err:find("invalid", 1, true))

  local p1 = send_keys.parse_command_args("--steer focus on tests", false)
  assert(p1.mode == "steer" and p1.text == "focus on tests")
  local p2 = send_keys.parse_command_args("urgent fix", true)
  assert(p2.mode == "interrupt" and p2.text == "urgent fix")
end)

test(
  "open_thread creates dual scratch buffers with winfixbuf and tab switching keeps state",
  function()
    with_workspace("tv-dual", function(ws, repo)
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local code_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_win_set_cursor(0, { 2, 0 })
      vim.api.nvim_buf_set_lines(code_buf, 0, 1, false, { "local a = 99" })

      local th = assert(ui.open_thread())
      local bufs = assert(ui.buffers.get_buffers(th.id))
      assert(vim.bo[bufs.tbuf].buftype == "nofile" and vim.bo[bufs.tbuf].modifiable == false)
      assert(vim.bo[bufs.cbuf].buftype == "nofile" and vim.bo[bufs.cbuf].modifiable == true)

      local layout = assert(ui.current_thread_windows())
      assert(vim.wo[layout.twin].winfixbuf == true and vim.wo[layout.cwin].winfixbuf == true)

      -- Closing transcript while composer stays open must recover dual layout cleanly.
      vim.api.nvim_win_close(layout.twin, true)
      assert(ui.open_thread(th.id))
      layout = assert(ui.current_thread_windows())
      assert(vim.api.nvim_win_get_buf(layout.twin) == bufs.tbuf)
      assert(vim.api.nvim_win_get_buf(layout.cwin) == bufs.cbuf)

      local ok_bnext = pcall(vim.cmd, "bnext")
      assert(not ok_bnext and vim.api.nvim_win_get_buf(layout.twin) == bufs.tbuf)

      ui.buffers.set_composer_text(th.id, "multi\nline draft")
      local renders_before = ui.buffers.get_stats(th.id).full_renders
      assert(ui.activate_tab(1))
      assert(vim.api.nvim_get_current_buf() == code_buf and vim.bo[code_buf].modified == true)
      assert(vim.api.nvim_win_get_cursor(0)[1] == 2)

      assert(ui.activate_tab(2))
      assert(ui.buffers.composer_text(th.id) == "multi\nline draft")
      assert(ui.buffers.get_stats(th.id).full_renders == renders_before)

      local th2 = assert(thread.create({ ws_id = ws.id, title = "Second" }))
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Tab>", true, false, true), "x", false)
      assert(ui.active_thread_id() == th2.id)

      vim.cmd("PideTab 1")
      assert(vim.api.nvim_get_current_buf() == code_buf and ui.active_thread_id() == th2.id)
      assert(assert(ui.open_thread()).id == th2.id)

      local diff_opened = false
      local diff_idx = assert(ui.register_diff_tab({
        id = "review",
        label = "Diff Review",
        open = function()
          diff_opened = true
        end,
      }))
      assert(ui.activate_tab(diff_idx) and diff_opened == true)
    end)
  end
)

test("multi-Tabpage Workspaces isolate Thread windows without hijacking Tabpage 1", function()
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
    assert(vim.api.nvim_get_current_tabpage() == tab2, "must stay on Tabpage 2")
    local layout2 = assert(ui.current_thread_windows())
    assert(layout2.twin ~= layout1.twin and layout2.cwin ~= layout1.cwin)
    assert(vim.api.nvim_win_get_buf(layout1.twin) == bufs1.tbuf)
    assert(vim.api.nvim_win_get_buf(layout2.twin) == bufs2.tbuf)
    assert(ui.active_ws_id() == ws2.id)
    assert(ui._render_tabline():find("[2/2]", 1, true))
  end)
end)

test("citations resolve file:line under cursor and <CR> jumps from transcript", function()
  with_workspace("tv-citations", function(ws, repo)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.fn.writefile({ "all:", "\techo ok" }, repo .. "/Makefile")
    local p_ext, l_ext = ui.extract_citations("see Makefile:2 and other.lua:1", 5, repo)
    assert(p_ext == "Makefile" and l_ext == 2)
    local p_second, l_second = ui.extract_citations("see Makefile:2 and other.lua:1", 22, repo)
    assert(p_second == "other.lua" and l_second == 1)

    local th = assert(thread.create({
      ws_id = ws.id,
      title = "Citations",
      messages = { { role = "assistant", text = "check other.lua:2" } },
    }))
    assert(ui.open_thread(th.id))
    local twin = assert(ui.current_thread_windows()).twin
    local tbuf = assert(ui.buffers.get_buffers(th.id)).tbuf
    local cite_row = nil
    for i, line in ipairs(vim.api.nvim_buf_get_lines(tbuf, 0, -1, false)) do
      if line:find("other.lua:2", 1, true) then
        cite_row = i
        break
      end
    end
    assert(cite_row ~= nil)
    vim.api.nvim_set_current_win(twin)
    vim.api.nvim_win_set_cursor(twin, { cite_row, 0 })
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
    assert(vim.api.nvim_buf_get_name(0):find("other.lua", 1, true))
    assert(vim.api.nvim_win_get_cursor(0)[1] == 2)
  end)
end)

test(":PideSend dispatches from Thread/file and :PideSend! rolls back queued draft", function()
  with_workspace("tv-send", function(_, repo)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local th = assert(ui.open_thread())
    local renders_before_send = ui.buffers.get_stats(th.id).full_renders
    ui.buffers.set_composer_text(th.id, "hello composer")
    vim.cmd("PideSend")
    helpers.wait_for(function()
      return th.status == "idle"
    end, 3000)
    assert(ui.buffers.composer_text(th.id) == "")
    assert(#th.messages == 2 and th.messages[2].text == "echo:hello composer")
    assert(ui.buffers.get_stats(th.id).full_renders == renders_before_send + 1)

    assert(ui.activate_tab(1))
    vim.cmd("PideSend ping from file")
    helpers.wait_for(function()
      return th.status == "unread" and #th.messages >= 4
    end, 3000)
    assert(ui.open_thread(th.id))

    assert(thread.send(th.id, "HOLD:2"))
    assert(thread.send(th.id, "queued followup"))
    ui.buffers.set_composer_text(th.id, "urgent interrupt")
    vim.cmd("PideSend!")
    assert(ui.buffers.composer_text(th.id) == "queued followup")
    helpers.wait_for(function()
      local last = th.messages[#th.messages]
      return th.status == "idle" and last and last.text == "echo:urgent interrupt"
    end, 3000)
  end)
end)

test("transcript_format renders tool evidence files and diff summary", function()
  local thread = require("pide.thread")
  local ev_lines = thread.transcript_format.render_thread_lines({
    messages = {
      {
        role = "toolResult",
        tool_name = "edit",
        text = "ok",
        details = {
          files = { { status = "M", path = "app.lua" } },
          diff_summary = "1 file changed, 2 insertions(+)",
        },
      },
    },
  })
  local ev_joined = table.concat(ev_lines, "\n")
  assert(ev_joined:find("M app.lua", 1, true) and ev_joined:find("1 file changed", 1, true))
end)

test(
  "degraded >2k thread disables folding and restores folding on splits and short threads",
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
      assert(ui.buffers.get_stats(th.id).ts_degraded == true)

      local twin = assert(ui.current_thread_windows()).twin
      vim.api.nvim_set_current_win(twin)
      local split_res =
        assert(require("pide.workspace").open_file_safely(ws.root .. "/other.lua", 1))
      assert(vim.wo[split_res.win].foldenable == true)

      assert(ui.open_thread(th.id))
      twin = assert(ui.current_thread_windows()).twin
      local short_th = assert(thread.create({
        ws_id = ws.id,
        title = "Short",
        messages = { { role = "assistant", text = "short" } },
      }))
      assert(ui.open_thread(short_th.id))
      assert(vim.wo[twin].foldenable == true)
      assert(ui.open_thread(th.id))
      assert(vim.wo[twin].foldenable == false)
    end)
  end
)

test(
  "transcript_format renders inline type=='image' content blocks as summaries without base64",
  function()
    local thread = require("pide.thread")
    local raw_b64 = vim.base64.encode("SECRET_RAW_BASE64_PAYLOAD_1234567890")
    local lines = thread.transcript_format.render_thread_lines({
      messages = {
        {
          role = "user",
          content = {
            { type = "text", text = "check screenshot" },
            { type = "image", data = raw_b64, mimeType = "image/png", name = "bug.png" },
          },
        },
        {
          role = "user",
          text = "normalized entry",
          images = {
            { mime_type = "image/webp" },
          },
        },
        {
          role = "toolResult",
          tool_name = "read",
          content = {
            { type = "image", data = raw_b64, mimeType = "image/jpeg" },
          },
        },
      },
    })
    local joined = table.concat(lines, "\n")
    assert(joined:find("[image: image/png / bug.png]", 1, true))
    assert(joined:find("[image: image/webp]", 1, true))
    assert(joined:find("[image: image/jpeg]", 1, true))
    assert(not joined:find(raw_b64, 1, true), "transcript must never render raw base64")
    assert(thread.transcript_format.summarize_tool_result({
      content = { { type = "image", data = raw_b64, mimeType = "image/gif" } },
    }) == "[image: image/gif]")
  end
)

test(
  ":PideAttachImage, image picker, winbar badge, and :PideSend work end-to-end with draft images",
  function()
    with_workspace("tv-attach-ui", function(_, repo)
      local thread = require("pide.thread")
      local ui = require("pide.ui")
      local uv = vim.uv

      local img_path = repo .. "/screen.png"
      local fd = assert(uv.fs_open(img_path, "w", 420))
      assert(uv.fs_write(fd, "\137PNG\r\n\26\n\0\0\0\rIHDR", 0))
      uv.fs_close(fd)

      local th = assert(ui.open_thread())
      local layout = assert(ui.current_thread_windows())

      vim.cmd("PideAttachImage " .. vim.fn.fnameescape(img_path))
      assert(#thread.draft_attachments(th.id) == 1)
      ui.refresh_winbars()
      assert(vim.wo[layout.cwin].winbar:find("Img:1", 1, true))

      local picker = assert(ui.open_image_picker(th.id))
      assert(picker.is_open())
      local picker_lines = table.concat(vim.api.nvim_buf_get_lines(picker.buf, 0, -1, false), "\n")
      assert(picker_lines:find("[attached] screen.png", 1, true))
      picker.close()

      ui.buffers.set_composer_text(th.id, "inspect screenshot")
      vim.cmd("PideSend")
      helpers.wait_for(function()
        return th.status == "idle" and #th.messages == 2
      end, 3000)

      assert(#thread.draft_attachments(th.id) == 0)
      assert(th.messages[1].images and th.messages[1].images[1].mime_type == "image/png")
      local tbuf = assert(ui.buffers.get_buffers(th.id)).tbuf
      local rendered = table.concat(vim.api.nvim_buf_get_lines(tbuf, 0, -1, false), "\n")
      assert(rendered:find("[image: image/png]", 1, true))
      assert(not vim.wo[layout.cwin].winbar:find("Img:", 1, true))
    end)
  end
)

test(
  "composer winbar displays usage after turn end and refreshes on compact without transcript lines",
  function()
    with_workspace("tv-usage", function()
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

      local function composer_bar_str()
        local eval = vim.api.nvim_eval_statusline(
          vim.wo[layout.cwin].winbar,
          { winid = layout.cwin, use_winbar = true }
        )
        return eval.str
      end

      assert(not composer_bar_str():find("ctx ", 1, true))

      assert(thread.send(th.id, "USAGE:84000:0.37"))
      helpers.wait_for(function()
        return th.status == "idle"
          and usage_events == 1
          and composer_bar_str():find("ctx 42% · $0.37", 1, true) ~= nil
      end, 3000)

      assert(composer_bar_str():find("mock-sonnet(high) · ctx 42% · $0.37", 1, true))
      assert(th.usage.context_percent == 42 and th.usage.context_tokens == 84000)
      assert(th.usage.context_window == 200000 and th.usage.cost == 0.37)

      vim.wait(120, function()
        return usage_events > 1
      end, 15)
      assert(usage_events == 1)

      local tbuf_text = helpers.buf_text(bufs.tbuf)
      assert(not tbuf_text:find("ctx 42%", 1, true) and not tbuf_text:find("$0.37", 1, true))

      assert(thread.compact(th.id))
      helpers.wait_for(function()
        return usage_events == 2 and composer_bar_str():find("ctx -- · $0.37", 1, true) ~= nil
      end, 3000)

      assert(th.usage.context_percent == nil and th.usage.context_tokens == nil)
      local compacted_text = helpers.buf_text(bufs.tbuf)
      assert(
        not compacted_text:find("ctx --", 1, true) and not compacted_text:find("$0.37", 1, true)
      )
    end)
  end
)

test("composer winbar highlights context usage at or above 85% with PideWarn", function()
  with_workspace("tv-usage-warn", function()
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    local layout = assert(ui.current_thread_windows())

    local function eval_composer_bar()
      return vim.api.nvim_eval_statusline(
        vim.wo[layout.cwin].winbar,
        { winid = layout.cwin, use_winbar = true, highlights = true }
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

    assert(thread.send(th.id, "USAGE:168000:0.12"))
    helpers.wait_for(function()
      return th.status == "idle"
        and eval_composer_bar().str:find("ctx 84% · $0.12", 1, true) ~= nil
    end, 3000)
    assert(warn_slice(eval_composer_bar()) == nil)

    assert(thread.send(th.id, "USAGE:170000:0.25"))
    helpers.wait_for(function()
      return th.status == "idle"
        and eval_composer_bar().str:find("ctx 85% · $0.37", 1, true) ~= nil
    end, 3000)

    local eval = eval_composer_bar()
    assert(warn_slice(eval) == "ctx 85%")
    assert(vim.api.nvim_get_hl(0, { name = "PideWarn" }).link == "WarningMsg")
  end)
end)

test("composer winbar refreshes usage on turn_end between queued turns before agent_end", function()
  helpers.with_workspace({
    prefix = "tv-usage-turn-end",
    files = REPO_FILES,
    reply_rules = {
      rules = {
        { contains = "FIRST_TURN", delay_ms = 800, reply = "turn-one-done" },
      },
    },
  }, function()
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(ui.open_thread())
    local layout = assert(ui.current_thread_windows())
    local turn_ends = 0
    local agent_ends = 0
    local usage_events = 0
    thread.on_event(function(ev)
      if ev.thread_id ~= th.id then
        return
      end
      if ev.type == "turn_end" then
        turn_ends = turn_ends + 1
      elseif ev.type == "agent_end" then
        agent_ends = agent_ends + 1
      elseif ev.type == "usage_changed" then
        usage_events = usage_events + 1
      end
    end)

    local function composer_bar_str()
      local eval = vim.api.nvim_eval_statusline(
        vim.wo[layout.cwin].winbar,
        { winid = layout.cwin, use_winbar = true }
      )
      return eval.str
    end

    assert(thread.send(th.id, "FIRST_TURN"))
    local queued = assert(thread.send(th.id, "HOLD:block"))
    assert(queued.queued == true)

    helpers.wait_for(function()
      return turn_ends == 1
        and usage_events == 1
        and composer_bar_str():find("ctx 0% · $0.00", 1, true) ~= nil
    end, 3000)

    assert(agent_ends == 0 and th.status == "running")
    assert(th.usage ~= nil and th.usage.context_tokens == 15)

    assert(thread.stop(th.id))
    vim.wait(120, function()
      return usage_events > 1
    end, 15)
    assert(usage_events == 1)
  end)
end)

test("transcript_format.format_live_tools marks external delegation tools", function()
  local thread = require("pide.thread")
  local live = thread.transcript_format.format_live_tools({
    { name = "subagent", args = { task = "scan" }, running = true },
    { name = "read", args = { path = "app.lua" }, running = false, summary = "ok" },
  })
  assert(live[1]:find("[external delegation]", 1, true))
  assert(not live[2]:find("[external delegation]", 1, true))
end)

test(
  "main thread marks subagent calls as external delegation without lineage or queue.system",
  function()
    local empty_agent_dir = helpers.make_temp_dir("empty-pi-agent")
    local orig_agent_dir = vim.env.PI_CODING_AGENT_DIR
    vim.env.PI_CODING_AGENT_DIR = empty_agent_dir
    local ok, err = pcall(function()
      with_workspace("tv-ext-delegation", function(ws)
        local thread = require("pide.thread")
        local ui = require("pide.ui")

        local th = assert(ui.open_thread())
        local layout = assert(ui.current_thread_windows())
        assert(
          not vim.wo[layout.twin].winbar:find("[pi-subagents]", 1, true),
          "winbar must not show pi-subagents before detection"
        )

        assert(thread.send(th.id, "SUBAGENT:audit-api"))
        helpers.wait_for(function()
          return th.status == "idle" and #th.messages >= 4
        end, 3000)
        helpers.wait_for(function()
          return vim.wo[layout.twin].winbar:find("[pi-subagents]", 1, true) ~= nil
        end, 1500)

        local det = thread.pi_subagents_status(th.id)
        assert(det.enabled == true)
        local has_runtime_event = false
        for _, src in ipairs(det.sources) do
          if src == "runtime_event" then
            has_runtime_event = true
          end
        end
        assert(has_runtime_event)

        local tbuf = assert(ui.buffers.get_buffers(th.id)).tbuf
        local rendered = table.concat(vim.api.nvim_buf_get_lines(tbuf, 0, -1, false), "\n")
        assert(rendered:find("- tool `subagent` [external delegation]", 1, true))
        assert(rendered:find("#### Tool `subagent` [external delegation]", 1, true))

        assert(th.parent_id == nil and th.parent_ids == nil and #th.entry_lineage == 0)
        assert(#th.queue.system == 0)
        assert(#thread.list(ws.id) == 1)
      end)
    end)
    vim.env.PI_CODING_AGENT_DIR = orig_agent_dir
    helpers.finalize(ok, err, {
      function()
        helpers.rm_rf(empty_agent_dir)
      end,
    })
  end
)

test("main thread winbar shows pi-subagents badge when detected via get_commands", function()
  local empty_agent_dir = helpers.make_temp_dir("empty-pi-agent-cmd")
  local orig_agent_dir = vim.env.PI_CODING_AGENT_DIR
  vim.env.PI_CODING_AGENT_DIR = empty_agent_dir
  local ok, err = pcall(function()
    helpers.with_workspace({
      prefix = "tv-pi-sub-cmd",
      files = REPO_FILES,
      setup_opts = {
        agent = {
          command = { helpers.PYTHON, "-u", helpers.MOCK_PI, "--with-subagents-cmd" },
          thinking = "high",
        },
      },
    }, function(ctx)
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

      local det = thread.pi_subagents_status(th.id)
      local has_commands = false
      for _, src in ipairs(det.sources) do
        if src == "commands" then
          has_commands = true
        end
      end
      assert(has_commands)
      assert(th.parent_id == nil and #th.entry_lineage == 0 and #th.queue.system == 0)
      assert(#thread.list(ctx.ws.id) == 1)
    end)
  end)
  vim.env.PI_CODING_AGENT_DIR = orig_agent_dir
  helpers.finalize(ok, err, {
    function()
      helpers.rm_rf(empty_agent_dir)
    end,
  })
end)

test("main thread winbar shows pi-subagents badge when detected via system toolsAdded", function()
  local empty_agent_dir = helpers.make_temp_dir("empty-pi-agent-tools")
  local orig_agent_dir = vim.env.PI_CODING_AGENT_DIR
  vim.env.PI_CODING_AGENT_DIR = empty_agent_dir
  local ok, err = pcall(function()
    helpers.with_workspace({
      prefix = "tv-pi-sub-tools",
      files = REPO_FILES,
      setup_opts = {
        agent = {
          command = { helpers.PYTHON, "-u", helpers.MOCK_PI, "--with-subagents-tools" },
          thinking = "high",
        },
      },
    }, function(ctx)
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

      local det = thread.pi_subagents_status(th.id)
      local has_runtime_tools = false
      for _, src in ipairs(det.sources) do
        if src == "runtime_tools" then
          has_runtime_tools = true
        end
      end
      assert(has_runtime_tools)
      assert(th.parent_id == nil and #th.entry_lineage == 0 and #th.queue.system == 0)
      assert(#thread.list(ctx.ws.id) == 1)
    end)
  end)
  vim.env.PI_CODING_AGENT_DIR = orig_agent_dir
  helpers.finalize(ok, err, {
    function()
      helpers.rm_rf(empty_agent_dir)
    end,
  })
end)

test(
  "offline thread detects pi-subagents from session_file JSONL toolsAdded without live client",
  function()
    local empty_agent_dir = helpers.make_temp_dir("empty-pi-agent-offline")
    local orig_agent_dir = vim.env.PI_CODING_AGENT_DIR
    vim.env.PI_CODING_AGENT_DIR = empty_agent_dir
    local ok, err = pcall(function()
      with_workspace("tv-pi-sub-offline", function(ws)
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
        assert(det.enabled == true)
        local has_runtime_tools = false
        for _, src in ipairs(det.sources) do
          if src == "runtime_tools" then
            has_runtime_tools = true
          end
        end
        assert(has_runtime_tools)

        assert(ui.open_thread(th.id))
        local layout = assert(ui.current_thread_windows())
        assert(vim.wo[layout.twin].winbar:find("[pi-subagents]", 1, true) ~= nil)
      end)
    end)
    vim.env.PI_CODING_AGENT_DIR = orig_agent_dir
    helpers.finalize(ok, err, {
      function()
        helpers.rm_rf(empty_agent_dir)
      end,
    })
  end
)

test("offline thread detects pi-subagents from message tool_calls without session_file", function()
  local empty_agent_dir = helpers.make_temp_dir("empty-pi-agent-offline-msg")
  local orig_agent_dir = vim.env.PI_CODING_AGENT_DIR
  vim.env.PI_CODING_AGENT_DIR = empty_agent_dir
  local ok, err = pcall(function()
    with_workspace("tv-pi-sub-offline-msg", function(ws)
      local thread = require("pide.thread")

      local th_msg = assert(thread.create({
        ws_id = ws.id,
        title = "Offline Messages",
        messages = {
          { role = "assistant", text = "delegating", tool_calls = { { name = "subagent" } } },
        },
      }))
      local det_msg = thread.pi_subagents_status(th_msg.id)
      local has_runtime_event = false
      for _, src in ipairs(det_msg.sources) do
        if src == "runtime_event" then
          has_runtime_event = true
        end
      end
      assert(det_msg.enabled == true and has_runtime_event)
    end)
  end)
  vim.env.PI_CODING_AGENT_DIR = orig_agent_dir
  helpers.finalize(ok, err, {
    function()
      helpers.rm_rf(empty_agent_dir)
    end,
  })
end)

test(
  "thread view tabline renders 10x cold and 10x warm with zero spawns and stays responsive",
  function()
    with_workspace("tv-tabline-async", function(ws1, _, run_dir)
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

      local orig_system = vim.system
      local orig_uv_spawn = vim.uv.spawn
      local spawns = 0
      vim.system = function(...)
        spawns = spawns + 1
        return orig_system(...)
      end
      vim.uv.spawn = function(...)
        spawns = spawns + 1
        return orig_uv_spawn(...)
      end

      local ok, err = pcall(function()
        for _ = 1, 10 do
          local line = ui._render_tabline()
          assert(line:find("Slow Git", 1, true), "missing workspace label: " .. line)
          assert(line:find("?", 1, true), "expected cold unknown marker: " .. line)
        end
        assert(
          spawns == 0,
          "cold thread view tabline render spawned processes: " .. tostring(spawns)
        )

        ui.buffers.set_composer_text(th.id, "responsive while git is slow")
        assert(ui.buffers.composer_text(th.id) == "responsive while git is slow")

        pending = {}
        assert(workspace.refresh_status_async(ws2.id, { force = true }))
        assert(#pending == 1)
        pending[1].resolve({
          ok = true,
          code = 0,
          stdout = "# branch.oid 1111111\n# branch.head feat/slow-git\n",
          stderr = "",
        })

        local warm = assert(workspace.get_cached_status(ws2.id))
        assert(warm.status == "ready" and warm.base_ref == nil)

        spawns = 0
        for _ = 1, 10 do
          local line = ui._render_tabline()
          assert(line:find("feat/slow-git", 1, true), "missing warm branch: " .. line)
          assert(not line:find("?", 1, true), "unexpected unknown marker in warm render: " .. line)
        end
        assert(
          spawns == 0,
          "warm thread view tabline render spawned processes: " .. tostring(spawns)
        )
      end)

      vim.system = orig_system
      vim.uv.spawn = orig_uv_spawn
      assert(ok, tostring(err))
    end)
  end
)

test("Thread transcript preserves native n/N search without creating Threads", function()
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
    assert(next(vim.fn.maparg("n", "n", false, true)) == nil, "transcript buffer must not map n")

    vim.api.nvim_set_current_win(layout.twin)
    vim.api.nvim_win_set_cursor(layout.twin, { 1, 0 })
    local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
    vim.api.nvim_feedkeys("/needle" .. cr, "tx", false)
    local first_row = vim.api.nvim_win_get_cursor(layout.twin)[1]
    assert(
      vim.api.nvim_buf_get_lines(tbuf, first_row - 1, first_row, false)[1]:find("one", 1, true)
    )

    vim.api.nvim_feedkeys("n", "tx", false)
    local second_row = vim.api.nvim_win_get_cursor(layout.twin)[1]
    assert(second_row > first_row, "n must advance to next search match")
    assert(
      vim.api.nvim_buf_get_lines(tbuf, second_row - 1, second_row, false)[1]:find("two", 1, true)
    )
    assert(#thread.list(ws.id) == 1, "n must not create a new Thread")

    vim.api.nvim_feedkeys("N", "tx", false)
    assert(vim.api.nvim_win_get_cursor(layout.twin)[1] == first_row, "N must jump back")
  end)
end)

test("Thread dot menu exposes tab actions and creates a new Thread via n", function()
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
    local layout = assert(ui.current_thread_windows())
    vim.api.nvim_set_current_win(layout.twin)

    vim.api.nvim_feedkeys(".", "x", false)
    local menu = assert(ui.floats.active_floats()[1])
    local menu_text = helpers.buf_text(menu.buf)
    assert(menu_text:find("New Thread", 1, true))
    assert(menu_text:find(":PideTabPrev", 1, true))
    assert(menu_text:find(":PideTabNext", 1, true))
    assert(menu_text:find(":PideTab 1", 1, true))
    vim.api.nvim_feedkeys("n", "x", false)
    assert(#thread.list(ws.id) == 2, ". menu must create a new Thread")
  end)
end)

test(
  "Code <-> Thread <-> Diff round-trip and :PideTab* / <Tab> keep edits, drafts, and cursors",
  function()
    with_workspace("tv-roundtrip-nav", function(ws, repo)
      local review = require("pide.review")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local code_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(code_buf, 0, 1, false, { "local a = 100 -- dirty" })
      vim.api.nvim_win_set_cursor(0, { 3, 2 })
      vim.fn.writefile({ "local x = 10", "local y = 20", "return x + y" }, repo .. "/other.lua")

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

      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Tab>", true, false, true), "x", false)
      assert(ui.active_thread_id() == th2.id)
      ui.buffers.set_composer_text(th2.id, "draft in second thread")
      vim.api.nvim_feedkeys(
        vim.api.nvim_replace_termcodes("<S-Tab>", true, false, true),
        "x",
        false
      )
      assert(ui.active_thread_id() == th1.id)
      assert(ui.buffers.composer_text(th1.id) == "draft in first thread")
      assert(vim.api.nvim_win_get_cursor(assert(ui.current_thread_windows()).twin)[1] == t1_line)

      assert(review.open())
      assert(review.current() ~= nil)

      vim.cmd("PideTab 1")
      assert(review.current() == nil)
      assert(vim.api.nvim_get_current_buf() == code_buf)
      assert(vim.bo[code_buf].modified == true)
      assert(vim.api.nvim_buf_get_lines(code_buf, 0, 1, false)[1] == "local a = 100 -- dirty")
      assert(vim.api.nvim_win_get_cursor(0)[1] == 3)

      vim.cmd("PideTabNext")
      assert(ui.active_thread_id() == th1.id)
      assert(ui.buffers.composer_text(th1.id) == "draft in first thread")
      assert(vim.api.nvim_win_get_cursor(assert(ui.current_thread_windows()).twin)[1] == t1_line)

      vim.cmd("PideTabNext")
      assert(ui.active_thread_id() == th2.id)
      assert(ui.buffers.composer_text(th2.id) == "draft in second thread")

      vim.cmd("PideTabNext")
      assert(review.current() ~= nil, ":PideTabNext must re-enter Diff tab cleanly")

      vim.cmd("PideTabPrev")
      assert(review.current() == nil and ui.active_thread_id() == th2.id)
      vim.cmd("PideTab 1")
      assert(vim.api.nvim_get_current_buf() == code_buf and vim.bo[code_buf].modified == true)
      assert(vim.api.nvim_win_get_cursor(0)[1] == 3)
    end)
  end
)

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

test(
  "Queue Shelf m moves queued rework across lanes without rollback or changing Composer",
  function()
    helpers.with_workspace({
      prefix = "tv-shelf-m",
      files = REPO_FILES,
    }, function(ctx)
      local review = require("pide.review")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local th = assert(ui.open_thread())
      local rev_run = assert(review.create_review_run({
        ws_id = ctx.ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
      }))
      local landed = assert(review.land_findings(rev_run.review_run_id, {
        {
          axis = "standards",
          severity = "must_fix",
          file = "app.lua",
          range = { start_line = 1, end_line = 1 },
          summary = "Rework for shelf m",
          evidence = { kind = "file_line", ref = "app.lua:1", text = "local a = 1" },
        },
      }, { ws_id = ctx.ws.id }))
      local finding = assert(landed.findings[1])

      ui.buffers.set_composer_text(th.id, "existing composer")
      assert(thread.send(th.id, "HOLD:shelf-m"))
      assert(thread.send(th.id, { text = "existing-steer" }, { steer = true }))
      local rw = assert(review.route_rework(ctx.ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { finding.finding_id },
      }))

      local shelf = assert(ui.toggle_queue_shelf())
      select_shelf_row(shelf, "Rework requested")
      vim.api.nvim_feedkeys("m", "x", false)

      assert(#th.queue.steering == 2 and th.queue.steering[2].id == rw.send_result.item.id)
      assert(ui.buffers.composer_text(th.id) == "existing composer")
      local run_mid = assert(review.get_review_run(rev_run.review_run_id, ctx.ws.id))
      assert(run_mid.rework_delivery_id == rw.delivery_id and run_mid.rework_status == "queued")
      assert(thread.abort(th.id))
    end)
  end
)

test(
  "Queue Shelf d removes queued comment follow-up back to draft without changing Composer",
  function()
    helpers.with_workspace({
      prefix = "tv-shelf-d",
      files = REPO_FILES,
      reply_rules = {
        rules = {
          { contains = "seed-comment", reply = "[C-1] initial archived reply" },
        },
      },
    }, function(ctx)
      local comments = require("pide.comments")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local th = assert(ui.open_thread())
      local c1 = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "app.lua",
        side = "modified",
        start_line = 1,
        end_line = 1,
        text = "seed-comment",
      }))
      assert(comments.send_comments({
        ws_id = ctx.ws.id,
        target_thread_id = th.id,
        comment_ids = { c1.id },
        notify = false,
      }))
      helpers.wait_for(function()
        local cur = comments.get(c1.id, ctx.ws.id)
        return th.status == "idle" and cur and #cur.messages == 2
      end, 4000, "initial comment reply should archive")
      assert(comments.set_follow_up(c1.id, "follow-up question", ctx.ws.id))

      ui.buffers.set_composer_text(th.id, "existing composer")
      assert(thread.send(th.id, "HOLD:shelf-d"))
      assert(comments.send_comments({
        ws_id = ctx.ws.id,
        target_thread_id = th.id,
        comment_ids = { c1.id },
        notify = false,
      }))

      local shelf = assert(ui.toggle_queue_shelf())
      select_shelf_row(shelf, "follow-up question")
      vim.api.nvim_feedkeys("d", "x", false)

      assert(#th.queue.follow_up == 0)
      assert(ui.buffers.composer_text(th.id) == "existing composer")
      local c_after_d = assert(comments.get(c1.id, ctx.ws.id))
      assert(
        c_after_d.persisted == "sent"
          and c_after_d.draft_follow_up == "follow-up question"
          and #c_after_d.messages == 2
      )
      assert(thread.abort(th.id))
    end)
  end
)

test(
  "Queue Shelf r withdraws queued item and merges text, refs, and attachments into Composer",
  function()
    helpers.with_workspace({
      prefix = "tv-shelf-r",
      files = REPO_FILES,
    }, function(ctx)
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local img_path = ctx.repo .. "/shot.png"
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

      assert(q_s.item.phase == "withdrawn")
      assert(ui.buffers.composer_text(th.id) == "existing composer\nsteer-withdraw")
      assert(vim.deep_equal(th.composer_refs, { "app.lua:1", "app.lua:2" }))
      assert(#th.draft_attachments == 1 and th.draft_attachments[1].name == "shot.png")
      assert(thread.abort(th.id))
    end)
  end
)

test(
  "Queue Shelf D clears active queued rework after confirmation without changing Composer",
  function()
    helpers.with_workspace({
      prefix = "tv-shelf-D",
      files = REPO_FILES,
    }, function(ctx)
      local review = require("pide.review")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local th = assert(ui.open_thread())
      local rev_run = assert(review.create_review_run({
        ws_id = ctx.ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
      }))
      local landed = assert(review.land_findings(rev_run.review_run_id, {
        {
          axis = "standards",
          severity = "must_fix",
          file = "app.lua",
          range = { start_line = 1, end_line = 1 },
          summary = "Rework for shelf D",
          evidence = { kind = "file_line", ref = "app.lua:1", text = "local a = 1" },
        },
      }, { ws_id = ctx.ws.id }))
      local finding = assert(landed.findings[1])

      ui.buffers.set_composer_text(th.id, "existing composer")
      assert(thread.send(th.id, "HOLD:shelf-D"))
      assert(review.route_rework(ctx.ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { finding.finding_id },
      }))

      assert(ui.toggle_queue_shelf())
      vim.api.nvim_feedkeys("D", "x", false)
      local picker = assert(ui.floats.active_floats()[1])
      assert(helpers.buf_text(picker.buf):find("0 steer, 1 follow-up", 1, true))
      vim.api.nvim_feedkeys("y", "x", false)

      assert(#th.queue.steering == 0 and #th.queue.follow_up == 0)
      assert(ui.buffers.composer_text(th.id) == "existing composer")
      local run_done = assert(review.get_review_run(rev_run.review_run_id, ctx.ws.id))
      assert(run_done.rework_delivery_id == nil)
      assert(thread.abort(th.id))
    end)
  end
)

test(
  "Queue Shelf r/d/m error paths sync open Composer buffer when sibling replay rolls back",
  function()
    helpers.with_workspace({
      prefix = "tv-shelf-err-sync",
      files = REPO_FILES,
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
    }, function(ctx)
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
        local img_path = ctx.repo .. "/" .. case.sib .. ".png"
        write_sample_png(img_path)
        assert(thread.send(th.id, { text = case.sib, attachments = { img_path } }))
        assert(thread.send(th.id, { text = case.tgt }))
        helpers.wait_for(function()
          return helpers.buf_text(shelf.buf):find(case.tgt, 1, true) ~= nil
        end, 500, "Shelf should render target " .. case.tgt)

        assert(os.remove(img_path))
        select_shelf_row(shelf, case.tgt)
        vim.api.nvim_feedkeys(case.key, "x", false)

        assert(
          ui.buffers.composer_text(th.id) == ("base-" .. case.key .. "\n" .. case.sib),
          "Composer buffer must sync rolled-back sibling on " .. case.key .. " error path"
        )
        th.queue.follow_up = {}
      end
      assert(thread.abort(th.id))
    end)
  end
)

test("thread rename refreshes Nav, Tabline, and winbar live", function()
  with_workspace("tv-rename-live", function(ws, repo)
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local th1 = assert(ui.open_thread(nil, { create_new = true }))
    assert(thread.create({ ws_id = ws.id, title = "Second" }))
    local nav = assert(ui.open_nav())
    vim.api.nvim_set_current_win(assert(ui.current_thread_windows()).twin)

    assert(thread.rename(th1.id, "Renamed Alpha"))
    assert(
      ui._render_tabline():find("Renamed Alpha", 1, true),
      "tabline must reflect renamed title"
    )
    local layout = assert(ui.current_thread_windows())
    assert(
      vim.wo[layout.twin].winbar:find("Renamed Alpha", 1, true),
      "winbar must reflect renamed title"
    )
    assert(
      helpers.buf_text(nav.buf):find("Renamed Alpha", 1, true),
      "nav must reflect renamed title"
    )
  end)
end)

test(
  "thread delete rolls back on write failure and cleans winfixbuf panes without sibling impact",
  function()
    with_workspace("tv-delete-cleanup", function(ws, repo)
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      local app_buf = vim.api.nvim_get_current_buf()
      vim.cmd("vsplit " .. vim.fn.fnameescape(repo .. "/other.lua"))
      local sibling_win = vim.api.nvim_get_current_win()
      local sibling_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_win_set_cursor(sibling_win, { 2, 0 })

      local main_win = vim.fn.win_findbuf(app_buf)[1]
      vim.api.nvim_set_current_win(main_win)

      local th1 = assert(ui.open_thread(nil, { create_new = true }))
      local th2 = assert(thread.create({ ws_id = ws.id, title = "Second" }))
      local nav = assert(ui.open_nav())
      local layout = assert(ui.current_thread_windows())
      vim.api.nvim_set_current_win(layout.twin)

      local bufs1 = assert(ui.buffers.get_buffers(th1.id))
      local orig_write = ws.store.write_json
      ws.store.write_json = function()
        return false, "disk full"
      end
      local fail_del = thread.delete(th1.id)
      ws.store.write_json = orig_write
      assert(fail_del == nil)
      assert(vim.api.nvim_win_is_valid(layout.twin) and vim.wo[layout.twin].winfixbuf == true)
      assert(vim.api.nvim_buf_is_valid(bufs1.tbuf) and vim.api.nvim_buf_is_valid(bufs1.cbuf))

      assert(thread.delete(th1.id))
      assert(
        not vim.api.nvim_buf_is_valid(bufs1.tbuf) and not vim.api.nvim_buf_is_valid(bufs1.cbuf)
      )
      assert(ui.buffers.get_buffers(th1.id) == nil)
      assert(
        vim.api.nvim_win_is_valid(sibling_win)
          and vim.api.nvim_win_get_buf(sibling_win) == sibling_buf
          and vim.api.nvim_win_get_cursor(sibling_win)[1] == 2,
        "sibling window must remain untouched"
      )

      assert(ui.open_thread(th2.id))
      local bufs2 = assert(ui.buffers.get_buffers(th2.id))
      local layout2 = assert(ui.current_thread_windows())
      assert(vim.wo[layout2.twin].winfixbuf == true and vim.wo[layout2.cwin].winfixbuf == true)

      assert(thread.delete(th2.id))
      assert(
        not vim.api.nvim_buf_is_valid(bufs2.tbuf) and not vim.api.nvim_buf_is_valid(bufs2.cbuf)
      )
      assert(ui.current_thread_windows() == nil)
      assert(
        vim.api.nvim_win_is_valid(sibling_win)
          and vim.api.nvim_win_get_buf(sibling_win) == sibling_buf,
        "sibling window must stay intact after deleting last Thread"
      )
      assert(vim.wo[vim.api.nvim_get_current_win()].winfixbuf == false)
      assert(not helpers.buf_text(nav.buf):find("Second", 1, true))
    end)
  end
)

test("thread delete falls back cleanly to open-only diff tab", function()
  with_workspace("tv-delete-diff-fallback", function(ws, repo)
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

    -- Deleting a non-active thread keeps the active thread tab intact.
    assert(thread.delete(th_bg.id))
    assert(ui.active_thread_id() == th1.id and diff_opened == 0)

    -- Deleting the visible thread falls back to the open-only diff tab via its open handler.
    assert(thread.delete(th1.id))
    assert(diff_opened == 1, "open-only diff tab fallback must invoke its open handler")
    assert(vim.api.nvim_get_current_buf() == diff_buf)
    local active_idx, active_tab = ui.active_tab(ws.id)
    assert(active_idx == 1 and active_tab and active_tab.kind == "diff")
    assert(vim.fn.filereadable(repo .. "/app.lua") == 1)
  end)
end)

test(
  "deleting a Thread while Plan View is open clears winfixbuf and deletes Plan buffer",
  function()
    with_workspace("tv-delete-plan-view", function(_, repo)
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local th = assert(ui.open_thread(nil, { create_new = true }))
      local plan_st = assert(ui.open_plan_view({ thread_id = th.id }))
      local plan_win = plan_st.frame.win
      local plan_buf = plan_st.frame.buf
      assert(vim.wo[plan_win].winfixbuf == true)
      assert(vim.api.nvim_buf_is_valid(plan_buf))
      assert(vim.api.nvim_buf_get_name(plan_buf):find("pide://plan/" .. th.id, 1, true))

      assert(thread.delete(th.id))

      assert(ui.current_plan_view() == nil, "Plan View must close on thread_deleted")
      assert(not vim.api.nvim_buf_is_valid(plan_buf), "Plan View buffer must be deleted")
      local cur_win = vim.api.nvim_get_current_win()
      assert(vim.api.nvim_win_is_valid(cur_win))
      assert(vim.wo[cur_win].winfixbuf == false, "window must clear winfixbuf after Plan View pop")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
      assert(vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf()):find("app.lua", 1, true))
    end)
  end
)

test("background shelf retains original thread_id and displays removed label", function()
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
    assert(bg_rec.thread_id == th1.id, "background history must keep original thread_id")
    local shelf = assert(ui.open_background_shelf())
    local shelf_text = helpers.buf_text(shelf.buf)
    assert(
      shelf_text:find(th1.id .. " (removed)", 1, true),
      "background shelf must mark deleted target cleanly: " .. shelf_text
    )
  end)
end)

test(
  "comments retain removed target_thread_id, show Dock removed label, and require reselection",
  function()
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
      assert(dock.target_thread_id == th1.id, "Comment Dock must retain removed target_thread_id")

      local stored_c = assert(comments.get(c.id, ws.id))
      assert(stored_c.target_thread_id == th1.id, "comment must keep original target_thread_id")
      local implicit_res, implicit_err = comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c.id },
        notify = false,
      })
      assert(implicit_res == nil and tostring(implicit_err):find("removed thread", 1, true))

      local explicit_res = assert(comments.send_comments({
        ws_id = ws.id,
        comment_ids = { c.id },
        target_thread_id = th2.id,
        notify = false,
      }))
      assert(explicit_res.thread.id == th2.id)
      assert(vim.wait(3000, function()
        return th2.status == "idle" or th2.status == "unread"
      end))
    end)
  end
)

test("ReviewRun retains thread_id and target_thread_id after Thread deletion", function()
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
    assert(stored.thread_id == th.id, "ReviewRun must retain original thread_id")
    assert(stored.target_thread_id == th.id, "ReviewRun must retain original target_thread_id")
  end)
end)

test(
  "composer context pickers exclude .git/.pide and cross-workspace buffers and show unsaved [+]",
  function()
    with_workspace("tv-ctx-pickers", function(ws1, repo1, run_dir)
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
      vim.cmd("edit " .. vim.fn.fnameescape(ws2.root .. "/foreign.lua"))

      vim.cmd("edit " .. vim.fn.fnameescape(repo1 .. "/app.lua"))
      local app_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(app_buf, 0, 1, false, { "local a = 42 -- dirty" })
      assert(vim.bo[app_buf].modified == true)

      local diag_ns = vim.api.nvim_create_namespace("tv_ctx_diag")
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

      local files = ui.composer_context.scan_workspace_files(ws1.root)
      for _, f in ipairs(files) do
        assert(f.rel ~= ".git" and not vim.startswith(f.rel, ".git/"), ".git must be excluded")
        assert(f.rel ~= ".pide" and not vim.startswith(f.rel, ".pide/"), ".pide must be excluded")
      end

      -- Managed worktrees have a regular `.git` file that must also be excluded.
      local wt_files = ui.composer_context.scan_workspace_files(ws2.root)
      local saw_foreign = false
      for _, f in ipairs(wt_files) do
        assert(
          f.rel ~= ".git" and not vim.startswith(f.rel, ".git/"),
          "worktree .git must be excluded"
        )
        assert(
          f.rel ~= ".pide" and not vim.startswith(f.rel, ".pide/"),
          "worktree .pide must be excluded"
        )
        if f.rel == "foreign.lua" then
          saw_foreign = true
        end
      end
      assert(saw_foreign, "worktree scan must still return normal workspace files")

      local file_picker = assert(ui.open_composer_context_file(th.id))
      local fp_text = helpers.buf_text(file_picker.buf)
      assert(fp_text:find("app.lua [+]", 1, true))
      assert(not fp_text:find("hidden.txt", 1, true))
      file_picker.confirm()
      assert(#thread.composer_refs(th.id) == 1)

      local buf_picker = assert(ui.open_composer_context_buffer(th.id))
      local bp_text = helpers.buf_text(buf_picker.buf)
      assert(bp_text:find("app.lua [+]", 1, true))
      assert(not bp_text:find("foreign.lua", 1, true), "cross-workspace buffer must be excluded")
      buf_picker.confirm()
      assert(#thread.composer_refs(th.id) == 2)

      local diag_picker = assert(ui.open_composer_context_diagnostics(th.id))
      assert(helpers.buf_text(diag_picker.buf):find("workspace (1 item)", 1, true))
      diag_picker.confirm()
      assert(#thread.composer_refs(th.id) == 3)

      vim.fn.writefile({ "local x = 10", "local y = 20", "return x + y" }, repo1 .. "/other.lua")
      vim.fn.writefile({ "untracked scratch" }, repo1 .. "/untracked.lua")
      local diff_picker = assert(ui.open_composer_context_git_diff(th.id))
      local dp_text = helpers.buf_text(diff_picker.buf)
      assert(
        dp_text:find("Working tree (HEAD)", 1, true) and dp_text:find("other.lua (M)", 1, true)
      )
      assert(
        not dp_text:find("untracked.lua", 1, true),
        "git diff picker must exclude untracked files"
      )
      diff_picker.confirm()
      assert(#thread.composer_refs(th.id) == 4)

      local layout = assert(ui.current_thread_windows())
      assert(
        vim.wo[layout.cwin].winbar:find("refs(4)", 1, true),
        "composer winbar must show refs(4)"
      )

      -- Manage picker inspects on <CR> and removes on d.
      local manage = assert(ui.open_composer_context_manage(th.id))
      local m_text = helpers.buf_text(manage.buf)
      assert(m_text:find("Selected Context · 4 refs", 1, true))
      assert(m_text:find("app.lua [+]", 1, true))
      manage.confirm()
      local inspect = assert(ui.floats.active_floats()[1], "<CR> must open ref inspect float")
      local inspect_text = helpers.buf_text(inspect.buf)
      assert(
        inspect_text:find("Source:  file", 1, true)
          and inspect_text:find("Target:  app.lua", 1, true)
      )
      inspect.close({ restore_focus = true })

      local manage2 = assert(ui.open_composer_context_manage(th.id))
      assert(helpers.buf_text(manage2.buf):find("Selected Context · 4 refs", 1, true))
      vim.api.nvim_feedkeys("d", "x", false)
      assert(#thread.composer_refs(th.id) == 3)
      assert(vim.wo[layout.cwin].winbar:find("refs(3)", 1, true))
      ui.floats.close_overlays()
      vim.diagnostic.reset(diag_ns, app_buf)
    end)
  end
)

test(
  "transcript shows compact context summary without raw duplication and <CR> expands preview",
  function()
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

      assert(#thread.composer_refs(th.id) == 0)
      local layout = assert(ui.current_thread_windows())
      assert(not vim.wo[layout.cwin].winbar:find("refs(", 1, true))

      local bufs = assert(ui.buffers.get_buffers(th.id))
      local t_lines = vim.api.nvim_buf_get_lines(bufs.tbuf, 0, -1, false)
      local summary_row = nil
      local user_block_has_raw = false
      local in_user = false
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
            user_block_has_raw = true
          end
        end
      end
      assert(summary_row ~= nil, "transcript must render compact context summary line")
      assert(not user_block_has_raw, "raw context must not be duplicated into user transcript")

      vim.api.nvim_set_current_win(layout.twin)
      vim.api.nvim_win_set_cursor(layout.twin, { summary_row, 0 })
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)

      local preview = assert(ui.floats.active_floats()[1], "<CR> must expand context preview float")
      assert(helpers.buf_text(preview.buf):find("UNIQUE_RAW_SENTINEL_LINE_98765", 1, true))
      preview.close({ restore_focus = true })
    end)
  end
)

test(
  "transcript <CR> expands the exact turn snapshot when two turns share the same context summary",
  function()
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
      local bufs = assert(ui.buffers.get_buffers(th.id))
      local t_lines = vim.api.nvim_buf_get_lines(bufs.tbuf, 0, -1, false)
      local summary_rows = {}
      for i, line in ipairs(t_lines) do
        if line:find("> [context:", 1, true) then
          table.insert(summary_rows, i)
        end
      end
      assert(#summary_rows == 2, "transcript must render both turn context summary lines")
      assert(
        t_lines[summary_rows[1]] == t_lines[summary_rows[2]],
        "both turns must share the same summary string for this regression test"
      )

      vim.api.nvim_set_current_win(layout.twin)
      vim.api.nvim_win_set_cursor(layout.twin, { summary_rows[1], 0 })
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
      local p1 = assert(ui.floats.active_floats()[1], "<CR> on turn 1 must open preview")
      local p1_text = helpers.buf_text(p1.buf)
      assert(p1_text:find("TURN_ONE_FROZEN_AAA!", 1, true))
      assert(not p1_text:find("TURN_TWO_FROZEN_BBB!", 1, true))
      p1.close({ restore_focus = true })

      vim.api.nvim_set_current_win(layout.twin)
      vim.api.nvim_win_set_cursor(layout.twin, { summary_rows[2], 0 })
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
      local p2 = assert(ui.floats.active_floats()[1], "<CR> on turn 2 must open preview")
      local p2_text = helpers.buf_text(p2.buf)
      assert(p2_text:find("TURN_TWO_FROZEN_BBB!", 1, true))
      assert(not p2_text:find("TURN_ONE_FROZEN_AAA!", 1, true))
      p2.close({ restore_focus = true })
    end)
  end
)

test(
  "Composer Normal <C-x>f/b/d/g/r open pickers while Insert <C-x> completion and <C-x><CR> work",
  function()
    with_workspace("tv-ctx-keys-insert", function()
      local ui = require("pide.ui")

      local th = assert(ui.open_thread())
      local layout = assert(ui.current_thread_windows())
      local cbuf = assert(ui.buffers.get_buffers(th.id)).cbuf
      vim.api.nvim_set_current_win(layout.cwin)

      -- Insert mode must keep native <C-x> completion unmapped and preserve <C-x><CR> submit.
      for _, lhs in ipairs({
        "<C-x>f",
        "<C-x>b",
        "<C-x>d",
        "<C-x>g",
        "<C-x>r",
        "<C-x><C-f>",
        "<C-x><C-o>",
      }) do
        assert(
          next(vim.fn.maparg(lhs, "i", false, true)) == nil,
          "Insert mode must not bind " .. lhs
        )
      end
      assert(
        next(vim.fn.maparg("<C-x><CR>", "i", false, true)) ~= nil,
        "Insert mode <C-x><CR> submit must remain bound"
      )
      assert(
        next(vim.fn.maparg("<C-x><CR>", "n", false, true)) ~= nil,
        "Normal mode <C-x><CR> submit must remain bound"
      )

      for _, key in ipairs({ "f", "b", "d", "g", "r" }) do
        local seq = vim.api.nvim_replace_termcodes("<C-x>" .. key, true, false, true)
        vim.api.nvim_feedkeys(seq, "x", false)
        local flt =
          assert(ui.floats.active_floats()[1], "Normal <C-x>" .. key .. " must open context picker")
        flt.close({ restore_focus = true })
      end

      -- Verify <C-x><CR> still submits from Composer in Insert mode.
      vim.api.nvim_buf_set_lines(cbuf, 0, -1, false, { "hello via fallback" })
      vim.api.nvim_set_current_win(layout.cwin)
      local submit_seq = vim.api.nvim_replace_termcodes("A<C-x><CR>", true, false, true)
      vim.api.nvim_feedkeys(submit_seq, "tx", false)
      vim.cmd("stopinsert")
      helpers.wait_for(function()
        return th.status == "idle" and #th.messages >= 2
      end, 3000)
      assert(th.messages[1].text == "hello via fallback")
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
