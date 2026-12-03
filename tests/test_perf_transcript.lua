local uv = vim.uv
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local function stop_timer(timer)
  if timer and not timer:is_closing() then
    pcall(timer.stop, timer)
    pcall(timer.close, timer)
  end
end

local function tail_text(buf, line_count)
  local n = vim.api.nvim_buf_line_count(buf)
  local start_idx = math.max(0, n - (line_count or 5))
  return table.concat(vim.api.nvim_buf_get_lines(buf, start_idx, n, false), "\n")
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

local function assert_initial_lazy_load(th, tbuf, twin)
  local buffers = require("pide.buffers")
  local stats = assert(buffers.get_stats(th.id))
  assert(
    stats.total_lines >= 5000,
    "expected >= 5,000 transcript lines, got " .. tostring(stats.total_lines)
  )
  local loaded = vim.api.nvim_buf_line_count(tbuf)
  assert(loaded == 500, "initial loaded lines must be 500, got " .. loaded)
  assert(stats.window_start > 1, "window_start must be > 1 for lazy-loaded transcript")
  assert(stats.ts_degraded == false, "TS must remain active at 500 loaded lines")
  vim.api.nvim_set_current_win(twin)
  assert(vim.api.nvim_win_get_cursor(twin)[1] == 500, "cursor must start at bottom line 500")
  return stats, loaded
end

local function assert_cursor_moved_auto_prepend(tbuf, twin)
  vim.api.nvim_set_current_win(twin)
  vim.api.nvim_win_set_cursor(twin, { 1, 0 })
  local line_before = vim.api.nvim_buf_get_lines(tbuf, 0, 1, false)[1]
  local view_before = vim.api.nvim_win_call(twin, vim.fn.winsaveview)

  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = tbuf })

  assert(
    vim.api.nvim_buf_line_count(tbuf) == 1000,
    "CursorMoved at line 1 must auto-prepend 500 history lines"
  )
  local view_after = vim.api.nvim_win_call(twin, vim.fn.winsaveview)
  assert(
    view_after.lnum == view_before.lnum + 500,
    "CursorMoved auto-prepend must shift cursor lnum by +500"
  )
  assert(
    view_after.topline == view_before.topline + 500,
    "CursorMoved auto-prepend must shift topline by +500 to prevent viewport jump"
  )
  assert(
    vim.api.nvim_buf_get_lines(tbuf, view_after.lnum - 1, view_after.lnum, false)[1] == line_before,
    "CursorMoved auto-prepend must preserve exact logical cursor line"
  )
end

local function assert_ts_degradation_above_2k(th, tbuf, twin)
  local buffers = require("pide.buffers")
  while vim.api.nvim_buf_line_count(tbuf) <= 2000 do
    if buffers.prepend_history(th.id, 500) == 0 then
      break
    end
  end
  local degraded_lines = vim.api.nvim_buf_line_count(tbuf)
  local stats = assert(buffers.get_stats(th.id))
  assert(degraded_lines > 2000)
  assert(stats.ts_degraded == true, "TS degradation must trigger above 2,000 lines")
  assert(vim.wo[twin].foldenable == false, "foldenable must turn off above 2,000 lines")
  assert(vim.wo[twin].foldmethod == "manual", "foldmethod must switch to manual")
  assert(
    vim.wo[twin].winbar:find("[TS off >2k]", 1, true) ~= nil,
    "winbar must display [TS off >2k] after degradation"
  )
  return stats, degraded_lines
end

local function measure_streaming_burst(th, tbuf, stats_before)
  local buffers = require("pide.buffers")
  local total_chunks = 200
  local interval_ms = 5
  local emitted = 0
  local stream_done = false
  local t_start = uv.now()

  local timer = assert(uv.new_timer())
  timer:start(
    0,
    interval_ms,
    vim.schedule_wrap(function()
      if emitted >= total_chunks then
        return
      end
      emitted = emitted + 1
      buffers.append_stream_delta(th.id, "text_delta", string.format("chunk-%03d ", emitted))
      if emitted >= total_chunks then
        stream_done = true
        stop_timer(timer)
      end
    end)
  )

  local ok_stream = vim.wait(4000, function()
    return stream_done and tail_text(tbuf, 5):find("chunk-200 ", 1, true) ~= nil
  end, 10)
  stop_timer(timer)
  local elapsed_ms = math.max(1, uv.now() - t_start)
  assert(ok_stream, "timed out waiting for 200-chunk streaming burst to flush")
  assert(emitted == total_chunks, "timer callback must not overrun total_chunks")

  local stats_after = assert(buffers.get_stats(th.id))
  local full_delta = stats_after.full_renders - stats_before.full_renders
  local tail_delta = stats_after.tail_updates - stats_before.tail_updates
  assert(
    full_delta == 0,
    "streaming burst must never trigger full re-render, got delta=" .. full_delta
  )

  local max_expected = math.max(10, math.ceil(elapsed_ms / 30) + 10)
  assert(
    tail_delta >= 5 and tail_delta <= max_expected and tail_delta < total_chunks,
    string.format(
      "expected coalesced tail_updates in [5, %d] and < %d, got %d (elapsed=%dms)",
      max_expected,
      total_chunks,
      tail_delta,
      elapsed_ms
    )
  )

  local final_tail = tail_text(tbuf, 5)
  assert(final_tail:find("chunk-001 ", 1, true) ~= nil, "tail must contain first streamed chunk")
  assert(final_tail:find("chunk-200 ", 1, true) ~= nil, "tail must contain last streamed chunk")
  return {
    chunks = total_chunks,
    elapsed_ms = elapsed_ms,
    tail_delta = tail_delta,
    full_delta = full_delta,
  }
end

local function assert_tab_switch_preserves_state(th, twin, app_buf)
  local buffers = require("pide.buffers")
  local tabline = require("pide.tabline")
  local views = require("pide.views")

  buffers.set_composer_text(th.id, "perf draft line 1\nperf draft line 2")
  vim.api.nvim_set_current_win(twin)
  vim.api.nvim_win_set_cursor(twin, { 1200, 0 })
  local saved_scroll = vim.api.nvim_win_call(twin, vim.fn.winsaveview)
  local full_before = buffers.get_stats(th.id).full_renders

  assert(tabline.activate_tab(1))
  assert(vim.api.nvim_get_current_buf() == app_buf)
  assert(vim.wo[0].foldenable == true, "code file tab must restore foldenable")

  assert(tabline.activate_tab(2))
  local restored_layout = assert(views.current_thread_windows())
  local restored_scroll = vim.api.nvim_win_call(restored_layout.twin, vim.fn.winsaveview)
  local full_delta = buffers.get_stats(th.id).full_renders - full_before

  assert(
    full_delta == 0,
    "tab switch back to 5k Thread must trigger zero re-renders, got " .. full_delta
  )
  assert(buffers.composer_text(th.id) == "perf draft line 1\nperf draft line 2")
  assert(
    restored_scroll.lnum == saved_scroll.lnum and restored_scroll.topline == saved_scroll.topline,
    "tab switch must preserve transcript cursor and topline scroll position"
  )
  return full_delta
end

local function run_benchmark()
  helpers.with_workspace({ prefix = "perf", repo_name = "perf-repo" }, function(ctx)
    local buffers = require("pide.buffers")
    local tabline = require("pide.tabline")
    local thread = require("pide.thread")
    local views = require("pide.views")

    vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
    local app_buf = vim.api.nvim_get_current_buf()

    local th = assert(thread.create({
      ws_id = ctx.ws.id,
      title = "Perf5k",
      messages = build_long_messages(5200),
    }))
    assert(tabline.open_thread(th.id))

    local bufs = assert(buffers.get_buffers(th.id))
    local layout = assert(views.current_thread_windows())

    local stats_init, init_loaded = assert_initial_lazy_load(th, bufs.tbuf, layout.twin)
    assert_cursor_moved_auto_prepend(bufs.tbuf, layout.twin)
    local stats_deg, degraded_lines = assert_ts_degradation_above_2k(th, bufs.tbuf, layout.twin)
    local stream = measure_streaming_burst(th, bufs.tbuf, stats_deg)
    local switch_full_delta = assert_tab_switch_preserves_state(th, layout.twin, app_buf)

    print(
      string.format(
        "PERF_METRICS: total_lines=%d initial_loaded=%d degraded_at=%d chunks=%d elapsed_ms=%d "
          .. "tail_updates=%d stream_full_renders=%d switch_full_renders=%d",
        stats_init.total_lines,
        init_loaded,
        degraded_lines,
        stream.chunks,
        stream.elapsed_ms,
        stream.tail_delta,
        stream.full_delta,
        switch_full_delta
      )
    )
  end)
end

local ok, err = pcall(run_benchmark)
if not ok then
  io.stderr:write(string.format("FAIL: long transcript perf benchmark\n%s\n", tostring(err)))
  vim.cmd("cquit 1")
end
print("PASS: 5,000+ line transcript lazy load, >2k TS degradation, 200 chunk/s stream, 0 re-render")
print("transcript perf benchmark passed (1/1)")
vim.cmd("qall!")
