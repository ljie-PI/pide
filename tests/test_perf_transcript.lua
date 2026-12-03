local pide = require("pide")
local util = require("pide.util")

local uv = vim.uv
local TEST_REPO_ROOT = uv.fs_realpath(vim.fn.getcwd()) or vim.fn.getcwd()
local MOCK_PI = TEST_REPO_ROOT .. "/tests/mock_pi.py"
local SCRATCH_BASE = TEST_REPO_ROOT .. "/.pide-test-scratch-perf"

local function git(cwd, ...)
  local out, err = util.run_git(cwd, { ... })
  assert(out ~= nil, "git failed: " .. tostring(err))
  return vim.trim(out)
end

local function make_git_repo(dir)
  vim.fn.mkdir(dir, "p")
  git(dir, "init", "-b", "main")
  git(dir, "config", "user.email", "test@pide.local")
  git(dir, "config", "user.name", "Pide Test")
  vim.fn.writefile(
    { "local a = 1", "local b = 2", "local c = 3", "return a + b + c" },
    dir .. "/app.lua"
  )
  git(dir, "add", "app.lua")
  git(dir, "commit", "-m", "init")
  return uv.fs_realpath(dir) or dir
end

local function build_long_messages(target_lines)
  local messages = {}
  local approx_lines = 0
  local turn = 0

  while approx_lines < target_lines do
    turn = turn + 1
    table.insert(messages, {
      role = "user",
      entry_id = string.format("u-%d", turn),
      text = string.format("Investigate performance bottleneck batch #%d in app.lua", turn),
    })
    approx_lines = approx_lines + 3

    local tool_body = {}
    for line = 1, 22 do
      table.insert(
        tool_body,
        string.format("  [%03d:%02d] trace event: span_ms=%d bytes=%d", turn, line, line * 3, 1024)
      )
    end
    table.insert(messages, {
      role = "toolResult",
      entry_id = string.format("tr-%d", turn),
      tool_name = "read",
      text = table.concat(tool_body, "\n"),
    })
    approx_lines = approx_lines + #tool_body + 4

    local reply_body = {}
    for line = 1, 20 do
      table.insert(
        reply_body,
        string.format(
          "- Analysis #%d.%02d: tail-only incremental update avoids full rewrite.",
          turn,
          line
        )
      )
    end
    table.insert(messages, {
      role = "assistant",
      entry_id = string.format("a-%d", turn),
      text = table.concat(reply_body, "\n"),
    })
    approx_lines = approx_lines + #reply_body + 2
  end

  return messages
end

local function reset_all_modules()
  require("pide.review").reset()
  require("pide.merge_wizard").reset()
  require("pide.thread_tree").reset()
  require("pide.comment_relocate").reset()
  require("pide.comment_dock").reset()
  require("pide.comment_dispatch").reset()
  require("pide.comment_float").reset()
  require("pide.comment_anchors").reset()
  require("pide.comments").reset()
  require("pide.view_stack").reset()
  require("pide.keys").reset()
  require("pide.menus").reset()
  require("pide.nav").reset()
  require("pide.floats").reset()
  require("pide.views").reset()
  require("pide.tabline").reset()
  require("pide.thread_actions").reset()
  require("pide.buffers").reset()
  require("pide.thread").reset()
  require("pide.agent").stop_all({ grace_ms = 50, term_ms = 100 })
  require("pide.workspace").reset()
  require("pide.storage").close_all()
  require("pide.buffer_guard").reset()
end

local function run_benchmark()
  local buffers = require("pide.buffers")
  local tabline = require("pide.tabline")
  local thread = require("pide.thread")
  local views = require("pide.views")
  local workspace = require("pide.workspace")

  local orig_cwd = vim.fn.getcwd()
  local repo_dir = string.format("%s/perf-%d", SCRATCH_BASE, vim.fn.getpid())
  local repo = make_git_repo(repo_dir)

  pide.setup({
    agent = { command = { "python3", "-u", MOCK_PI } },
  })

  local ok, err = pcall(function()
    local ws = assert(workspace.open_default(repo, { silent = true }))

    -- Register app.lua as Tab 1 before opening the 5,000+ line Thread as Tab 2.
    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
    local app_buf = vim.api.nvim_get_current_buf()

    local th = assert(thread.create({
      ws_id = ws.id,
      title = "Perf5k",
      messages = build_long_messages(5200),
    }))
    assert(tabline.open_thread(th.id))

    local bufs = assert(buffers.get_buffers(th.id))
    local tbuf = bufs.tbuf
    local layout = assert(views.current_thread_windows())
    local twin = layout.twin

    -- 1) Initial 500-line lazy load without TS degradation.
    local stats_init = assert(buffers.get_stats(th.id))
    assert(
      stats_init.total_lines >= 5000,
      "expected >= 5,000 transcript lines, got " .. tostring(stats_init.total_lines)
    )
    local init_buf_lines = vim.api.nvim_buf_line_count(tbuf)
    assert(init_buf_lines == 500, "initial loaded lines must be 500, got " .. init_buf_lines)
    assert(stats_init.window_start > 1, "window_start must be > 1 for lazy-loaded transcript")
    assert(stats_init.ts_degraded == false, "TS must remain active at 500 loaded lines")

    -- 2) Cursor starts at bottom (500); moving to line 1 and prepending preserves line & topline.
    vim.api.nvim_set_current_win(twin)
    assert(vim.api.nvim_win_get_cursor(twin)[1] == 500, "cursor must start at bottom line 500")
    vim.api.nvim_win_set_cursor(twin, { 1, 0 })
    local line_before = vim.api.nvim_buf_get_lines(tbuf, 0, 1, false)[1]
    local view_before = vim.api.nvim_win_call(twin, vim.fn.winsaveview)
    local prepended = buffers.prepend_history(th.id, 500)
    assert(prepended == 500, "prepend_history must prepend 500 lines")
    local view_after = vim.api.nvim_win_call(twin, vim.fn.winsaveview)
    assert(
      view_after.topline == view_before.topline + 500,
      "prepend must shift topline by +500 to prevent viewport jump"
    )
    assert(
      vim.api.nvim_buf_get_lines(tbuf, view_after.lnum - 1, view_after.lnum, false)[1]
        == line_before,
      "prepend must preserve exact logical cursor line"
    )

    -- 3) Prepending past 2,000 lines triggers TS degradation, disables folds, updates winbar.
    while vim.api.nvim_buf_line_count(tbuf) <= 2000 do
      if buffers.prepend_history(th.id, 500) == 0 then
        break
      end
    end
    local degraded_lines = vim.api.nvim_buf_line_count(tbuf)
    local stats_deg = assert(buffers.get_stats(th.id))
    assert(degraded_lines > 2000)
    assert(stats_deg.ts_degraded == true, "TS degradation must trigger above 2,000 lines")
    assert(vim.wo[twin].foldenable == false, "foldenable must turn off above 2,000 lines")
    assert(vim.wo[twin].foldmethod == "manual", "foldmethod must switch to manual")
    assert(
      vim.wo[twin].winbar:find("[TS off >2k]", 1, true) ~= nil,
      "winbar must display [TS off >2k] after degradation"
    )

    -- 4) Drive 200 chunk/s simulated streaming (200 chunks every 5ms) via uv.new_timer().
    local total_chunks = 200
    local interval_ms = 5
    local full_before_stream = stats_deg.full_renders
    local tail_before_stream = stats_deg.tail_updates
    local emitted = 0
    local stream_done = false
    local t_start = uv.now()

    local timer = assert(uv.new_timer())
    timer:start(
      0,
      interval_ms,
      vim.schedule_wrap(function()
        emitted = emitted + 1
        buffers.append_stream_delta(th.id, "text_delta", string.format("chunk-%03d ", emitted))
        if emitted >= total_chunks then
          stream_done = true
          if not timer:is_closing() then
            pcall(timer.stop, timer)
            pcall(timer.close, timer)
          end
        end
      end)
    )

    local ok_stream = vim.wait(4000, function()
      if not stream_done then
        return false
      end
      local n = vim.api.nvim_buf_line_count(tbuf)
      local tail =
        table.concat(vim.api.nvim_buf_get_lines(tbuf, math.max(0, n - 5), n, false), "\n")
      return tail:find("chunk-200 ", 1, true) ~= nil
    end, 10)
    if not timer:is_closing() then
      pcall(timer.stop, timer)
      pcall(timer.close, timer)
    end
    local elapsed_ms = math.max(1, uv.now() - t_start)
    assert(ok_stream, "timed out waiting for 200-chunk streaming burst to flush")

    local stats_stream = assert(buffers.get_stats(th.id))
    local full_delta_stream = stats_stream.full_renders - full_before_stream
    local tail_delta_stream = stats_stream.tail_updates - tail_before_stream
    assert(
      full_delta_stream == 0,
      "streaming burst must never trigger full re-render, got delta=" .. full_delta_stream
    )
    assert(
      tail_delta_stream >= 5 and tail_delta_stream <= 60,
      string.format("expected coalesced tail_updates in [5, 60], got %d", tail_delta_stream)
    )

    local final_n = vim.api.nvim_buf_line_count(tbuf)
    local final_tail =
      table.concat(vim.api.nvim_buf_get_lines(tbuf, math.max(0, final_n - 5), final_n, false), "\n")
    assert(final_tail:find("chunk-001 ", 1, true) ~= nil, "tail must contain first streamed chunk")
    assert(final_tail:find("chunk-200 ", 1, true) ~= nil, "tail must contain last streamed chunk")

    -- 5) Tab switch to code file and back to 5,000-line Thread: 0 re-renders, draft & scroll kept.
    buffers.set_composer_text(th.id, "perf draft line 1\nperf draft line 2")
    vim.api.nvim_set_current_win(twin)
    vim.api.nvim_win_set_cursor(twin, { 1200, 0 })
    local saved_scroll = vim.api.nvim_win_call(twin, vim.fn.winsaveview)
    local full_before_switch = buffers.get_stats(th.id).full_renders

    assert(tabline.activate_tab(1))
    assert(vim.api.nvim_get_current_buf() == app_buf)
    assert(vim.wo[0].foldenable == true, "code file tab must restore foldenable")

    assert(tabline.activate_tab(2))
    local restored_layout = assert(views.current_thread_windows())
    local restored_scroll = vim.api.nvim_win_call(restored_layout.twin, vim.fn.winsaveview)
    local full_delta_switch = buffers.get_stats(th.id).full_renders - full_before_switch

    assert(
      full_delta_switch == 0,
      "tab switch back to 5k Thread must trigger zero re-renders, got " .. full_delta_switch
    )
    assert(buffers.composer_text(th.id) == "perf draft line 1\nperf draft line 2")
    assert(
      restored_scroll.lnum == saved_scroll.lnum and restored_scroll.topline == saved_scroll.topline,
      "tab switch must preserve transcript cursor and topline scroll position"
    )

    print(
      string.format(
        "PERF_METRICS: total_lines=%d initial_loaded=%d degraded_at=%d chunks=%d elapsed_ms=%d "
          .. "tail_updates=%d stream_full_renders=%d switch_full_renders=%d",
        stats_init.total_lines,
        init_buf_lines,
        degraded_lines,
        total_chunks,
        elapsed_ms,
        tail_delta_stream,
        full_delta_stream,
        full_delta_switch
      )
    )
  end)

  reset_all_modules()
  vim.cmd("silent! tabonly!")
  vim.cmd("silent! only!")
  vim.cmd("silent! enew!")
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b) ~= "" then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
  vim.cmd("silent! cd " .. vim.fn.fnameescape(orig_cwd))
  vim.fn.delete(SCRATCH_BASE, "rf")

  if not ok then
    io.stderr:write(string.format("FAIL: long transcript perf benchmark\n%s\n", tostring(err)))
    vim.cmd("cquit 1")
  end
end

run_benchmark()
print("PASS: 5,000+ line transcript lazy load, >2k TS degradation, 200 chunk/s stream, 0 re-render")
print("transcript perf benchmark passed (1/1)")
vim.cmd("qall!")
