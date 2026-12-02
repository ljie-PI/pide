--- Listed scratch dual-buffer registry, lazy transcript windowing, and throttled tail streaming.
local thread = require("pide.thread")
local transcript = require("pide.transcript")
local transcript_format = require("pide.transcript_format")

local M = {}

local uv = vim.uv

local LAZY_WINDOW_LINES = 500
local TS_DEGRADE_THRESHOLD = 2000
local STREAM_THROTTLE_MS = 40

local registry = {}
local unsubscribe_events = nil
local ts_degraded_hooks = {}

local function notify_ts_state(thread_id, degraded)
  for _, fn in ipairs(ts_degraded_hooks) do
    pcall(fn, thread_id, degraded)
  end
end

local function apply_ts_degradation(entry)
  local tbuf = entry.tbuf
  if not tbuf or not vim.api.nvim_buf_is_valid(tbuf) then
    return
  end
  local line_count = vim.api.nvim_buf_line_count(tbuf)
  if line_count > TS_DEGRADE_THRESHOLD and not entry.ts_degraded then
    entry.ts_degraded = true
    pcall(vim.treesitter.stop, tbuf)
    notify_ts_state(entry.thread_id, true)
  elseif line_count <= TS_DEGRADE_THRESHOLD and entry.ts_degraded then
    entry.ts_degraded = false
    notify_ts_state(entry.thread_id, false)
  end
end

local function capture_buf_views(buf)
  local prev_count = vim.api.nvim_buf_line_count(buf)
  local saved = {}
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    local ok_v, view = pcall(vim.api.nvim_win_call, win, vim.fn.winsaveview)
    if ok_v and view then
      saved[win] = { view = view, at_bottom = view.lnum >= prev_count }
    end
  end
  return saved, prev_count
end

local function restore_buf_views(saved, adjust)
  for win, item in pairs(saved) do
    if vim.api.nvim_win_is_valid(win) then
      adjust(win, item.view, item.at_bottom)
      pcall(vim.api.nvim_win_call, win, function()
        vim.fn.winrestview(item.view)
      end)
    end
  end
end

local function write_readonly_range(buf, start_idx, end_idx, lines)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, start_idx, end_idx, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
end

local function create_named_scratch(name, readonly)
  local existing = vim.fn.bufnr("^" .. vim.fn.escape(name, "\\.*[]^$~") .. "$")
  local buf
  if existing ~= -1 and vim.api.nvim_buf_is_valid(existing) then
    buf = existing
  else
    buf = vim.api.nvim_create_buf(true, true)
    pcall(vim.api.nvim_buf_set_name, buf, name)
  end
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].buflisted = true
  vim.bo[buf].modifiable = not readonly
  if readonly then
    vim.bo[buf].filetype = "markdown"
  end
  return buf
end

local function stop_stream_timer(entry)
  if entry.stream_timer then
    pcall(entry.stream_timer.stop, entry.stream_timer)
    pcall(entry.stream_timer.close, entry.stream_timer)
    entry.stream_timer = nil
  end
end

local function reset_stream_state(entry)
  stop_stream_timer(entry)
  entry.pending_text = ""
  entry.pending_thinking = ""
  entry.stream_text = ""
  entry.stream_thinking = ""
  entry.stream_tail_start = nil
  entry.live_tools = {}
end

local function flush_stream_tail(entry)
  if entry.pending_text == "" and entry.pending_thinking == "" and #entry.live_tools == 0 then
    return
  end
  local tbuf = entry.tbuf
  if not tbuf or not vim.api.nvim_buf_is_valid(tbuf) then
    entry.pending_text = ""
    entry.pending_thinking = ""
    return
  end

  entry.stream_text = entry.stream_text .. entry.pending_text
  entry.stream_thinking = entry.stream_thinking .. entry.pending_thinking
  entry.pending_text = ""
  entry.pending_thinking = ""

  local tail_lines =
    transcript_format.format_assistant_block(entry.stream_text, entry.stream_thinking, nil)
  for _, line in ipairs(transcript_format.format_live_tools(entry.live_tools)) do
    table.insert(tail_lines, line)
  end

  local start_row = entry.stream_tail_start or vim.api.nvim_buf_line_count(tbuf)
  entry.stream_tail_start = start_row

  write_readonly_range(tbuf, start_row, -1, tail_lines)
  entry.tail_updates = entry.tail_updates + 1
  apply_ts_degradation(entry)
end

local function schedule_stream_flush(entry)
  if entry.stream_timer then
    return
  end
  local timer = uv.new_timer()
  entry.stream_timer = timer
  timer:start(
    STREAM_THROTTLE_MS,
    0,
    vim.schedule_wrap(function()
      if entry.stream_timer == timer then
        stop_stream_timer(entry)
        flush_stream_tail(entry)
      end
    end)
  )
end

local function sync_composer_draft(entry)
  if entry.syncing_composer or not entry.cbuf or not vim.api.nvim_buf_is_valid(entry.cbuf) then
    return
  end
  local lines = vim.api.nvim_buf_get_lines(entry.cbuf, 0, -1, false)
  thread.update_draft(entry.thread_id, table.concat(lines, "\n"))
end

local function summarize_tool_result(result)
  local text = nil
  if type(result) == "string" then
    text = result
  elseif type(result) == "table" then
    if type(result.content) == "table" or type(result.content) == "string" then
      text = transcript.extract_text(result.content)
    elseif type(result.text) == "string" then
      text = result.text
    elseif type(result.path) == "string" then
      text = result.path
    end
  end
  if not text or text == "" then
    return ""
  end
  local first_line = text:match("^([^\n]+)") or ""
  if #first_line > 80 then
    first_line = first_line:sub(1, 77) .. "..."
  end
  return first_line
end

local function update_live_tool_end(entry, ev)
  local summary = summarize_tool_result(ev.result)
  for i = #entry.live_tools, 1, -1 do
    local item = entry.live_tools[i]
    if
      item.running
      and (
        (ev.tool_call_id and item.id == ev.tool_call_id)
        or (not ev.tool_call_id and item.name == ev.tool_name)
      )
    then
      item.running = false
      item.is_error = ev.is_error == true
      item.summary = summary
      return
    end
  end
  table.insert(entry.live_tools, {
    id = ev.tool_call_id,
    name = ev.tool_name or "tool",
    running = false,
    is_error = ev.is_error == true,
    summary = summary,
  })
end

local function wire_thread_events()
  if unsubscribe_events then
    return
  end
  unsubscribe_events = thread.on_event(function(ev)
    local entry = ev and ev.thread_id and registry[ev.thread_id] or nil
    if not entry then
      return
    end
    if ev.type == "text_delta" or ev.type == "thinking_delta" then
      M.append_stream_delta(entry.thread_id, ev.type, ev.delta or "")
    elseif ev.type == "turn_end" then
      if entry.stream_text ~= "" and not vim.endswith(entry.stream_text, "\n\n") then
        entry.pending_text = entry.pending_text .. "\n\n"
        schedule_stream_flush(entry)
      end
    elseif ev.type == "tool_execution_start" then
      table.insert(entry.live_tools, {
        id = ev.tool_call_id,
        name = ev.tool_name or "tool",
        args = ev.args,
        running = true,
      })
      schedule_stream_flush(entry)
    elseif ev.type == "tool_execution_end" then
      update_live_tool_end(entry, ev)
      schedule_stream_flush(entry)
    elseif ev.type == "agent_end" or ev.type == "aborted" or ev.type == "error" then
      -- Reset streaming tail and re-render once from authoritative get_entries (ADR-0001).
      reset_stream_state(entry)
      M.render_thread(entry.thread_id, { preserve_window = true })
    end
  end)
end

---@param thread_id string
---@return table|nil, string|nil
function M.ensure(thread_id)
  local th = thread.get(thread_id)
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  wire_thread_events()

  local existing = registry[thread_id]
  if
    existing
    and vim.api.nvim_buf_is_valid(existing.tbuf)
    and vim.api.nvim_buf_is_valid(existing.cbuf)
  then
    return existing, nil
  end
  if existing then
    stop_stream_timer(existing)
  end

  local tbuf = create_named_scratch("pide://thread/" .. thread_id, true)
  local cbuf = create_named_scratch("pide://composer/" .. thread_id, false)

  local entry = {
    thread_id = thread_id,
    tbuf = tbuf,
    cbuf = cbuf,
    all_lines = {},
    window_start = 1,
    ts_degraded = false,
    full_renders = 0,
    tail_updates = 0,
    stream_text = "",
    stream_thinking = "",
    pending_text = "",
    pending_thinking = "",
    live_tools = {},
    stream_tail_start = nil,
    stream_timer = nil,
    syncing_composer = false,
  }
  registry[thread_id] = entry

  local group_name = "PideBuffers_" .. thread_id
  local augroup = vim.api.nvim_create_augroup(group_name, { clear = true })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = augroup,
    buffer = cbuf,
    callback = function()
      sync_composer_draft(entry)
    end,
  })
  vim.api.nvim_create_autocmd({ "CursorMoved", "WinScrolled" }, {
    group = augroup,
    buffer = tbuf,
    callback = function()
      if entry.window_start > 1 and vim.api.nvim_get_current_buf() == tbuf then
        local cur_row = vim.api.nvim_win_get_cursor(0)[1]
        local top_row = vim.fn.line("w0")
        if cur_row <= 1 or top_row <= 1 then
          M.prepend_history(thread_id, LAZY_WINDOW_LINES)
        end
      end
    end,
  })
  local function on_wipeout()
    if registry[thread_id] == entry then
      stop_stream_timer(entry)
      registry[thread_id] = nil
      pcall(vim.api.nvim_del_augroup_by_name, group_name)
    end
  end
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = augroup,
    buffer = tbuf,
    callback = on_wipeout,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = augroup,
    buffer = cbuf,
    callback = on_wipeout,
  })

  M.sync_composer_from_thread(thread_id)
  M.render_thread(thread_id)
  return entry, nil
end

---@param thread_id string
---@return { tbuf: integer, cbuf: integer }|nil
function M.get_buffers(thread_id)
  local entry = registry[thread_id]
  if entry and vim.api.nvim_buf_is_valid(entry.tbuf) and vim.api.nvim_buf_is_valid(entry.cbuf) then
    return { tbuf = entry.tbuf, cbuf = entry.cbuf }
  end
  return nil
end

---@param thread_id string
---@param opts? { preserve_window?: boolean }
function M.render_thread(thread_id, opts)
  opts = opts or {}
  local th = thread.get(thread_id)
  local entry = registry[thread_id]
  if not th or not entry or not vim.api.nvim_buf_is_valid(entry.tbuf) then
    return
  end

  local saved_views, prev_count = capture_buf_views(entry.tbuf)
  local all_lines = transcript_format.render_thread_lines(th)
  entry.all_lines = all_lines
  local target_window = opts.preserve_window and math.max(LAZY_WINDOW_LINES, prev_count)
    or LAZY_WINDOW_LINES
  local start_idx = math.max(1, #all_lines - target_window + 1)
  entry.window_start = start_idx

  local visible = {}
  for i = start_idx, #all_lines do
    table.insert(visible, all_lines[i])
  end

  write_readonly_range(entry.tbuf, 0, -1, visible)
  entry.full_renders = entry.full_renders + 1
  entry.stream_tail_start = nil

  local new_count = vim.api.nvim_buf_line_count(entry.tbuf)
  restore_buf_views(saved_views, function(win, view, at_bottom)
    if at_bottom then
      view.lnum = new_count
      view.topline = math.max(1, new_count - vim.api.nvim_win_get_height(win) + 1)
    else
      view.lnum = math.min(new_count, math.max(1, view.lnum))
      view.topline = math.min(new_count, math.max(1, view.topline))
    end
  end)

  apply_ts_degradation(entry)
end

---@param thread_id string
---@param chunk_size? integer
---@return integer prepended_count
function M.prepend_history(thread_id, chunk_size)
  local entry = registry[thread_id]
  if not entry or not vim.api.nvim_buf_is_valid(entry.tbuf) or entry.window_start <= 1 then
    return 0
  end
  local count = chunk_size or LAZY_WINDOW_LINES
  local new_start = math.max(1, entry.window_start - count)
  local prepend = {}
  for i = new_start, entry.window_start - 1 do
    table.insert(prepend, entry.all_lines[i])
  end
  if #prepend == 0 then
    return 0
  end

  local saved_views = capture_buf_views(entry.tbuf)
  write_readonly_range(entry.tbuf, 0, 0, prepend)
  entry.window_start = new_start
  if entry.stream_tail_start then
    entry.stream_tail_start = entry.stream_tail_start + #prepend
  end

  local max_l = vim.api.nvim_buf_line_count(entry.tbuf)
  restore_buf_views(saved_views, function(_, view)
    view.lnum = math.min(max_l, view.lnum + #prepend)
    view.topline = math.min(max_l, view.topline + #prepend)
  end)

  apply_ts_degradation(entry)
  return #prepend
end

---@param thread_id string
---@param kind "text_delta"|"thinking_delta"
---@param delta string
function M.append_stream_delta(thread_id, kind, delta)
  local entry = registry[thread_id]
  if not entry or not delta or delta == "" then
    return
  end
  if kind == "thinking_delta" then
    entry.pending_thinking = entry.pending_thinking .. delta
  else
    entry.pending_text = entry.pending_text .. delta
  end
  schedule_stream_flush(entry)
end

---@param thread_id string
function M.flush_stream(thread_id)
  local entry = registry[thread_id]
  if not entry then
    return
  end
  stop_stream_timer(entry)
  flush_stream_tail(entry)
end

---@param thread_id string
---@return string
function M.composer_text(thread_id)
  local entry = registry[thread_id]
  if not entry or not vim.api.nvim_buf_is_valid(entry.cbuf) then
    local th = thread.get(thread_id)
    return th and th.composer_draft or ""
  end
  return table.concat(vim.api.nvim_buf_get_lines(entry.cbuf, 0, -1, false), "\n")
end

---@param thread_id string
---@param text string
function M.set_composer_text(thread_id, text)
  local entry = M.ensure(thread_id)
  if not entry or not vim.api.nvim_buf_is_valid(entry.cbuf) then
    return
  end
  local lines = (text == nil or text == "") and { "" } or transcript_format.split_lines(text)
  entry.syncing_composer = true
  vim.api.nvim_buf_set_lines(entry.cbuf, 0, -1, false, lines)
  entry.syncing_composer = false
  sync_composer_draft(entry)
end

---@param thread_id string
function M.sync_composer_from_thread(thread_id)
  local th = thread.get(thread_id)
  local entry = registry[thread_id]
  if not th or not entry or not vim.api.nvim_buf_is_valid(entry.cbuf) then
    return
  end
  local draft = th.composer_draft or ""
  local lines = draft == "" and { "" } or transcript_format.split_lines(draft)
  entry.syncing_composer = true
  vim.api.nvim_buf_set_lines(entry.cbuf, 0, -1, false, lines)
  entry.syncing_composer = false
end

---@param fn fun(thread_id: string, degraded: boolean)
---@return fun() unsubscribe
function M.on_ts_degraded(fn)
  local found = false
  for _, existing in ipairs(ts_degraded_hooks) do
    if existing == fn then
      found = true
      break
    end
  end
  if not found then
    table.insert(ts_degraded_hooks, fn)
  end
  return function()
    for i = #ts_degraded_hooks, 1, -1 do
      if ts_degraded_hooks[i] == fn then
        table.remove(ts_degraded_hooks, i)
      end
    end
  end
end

---@param thread_id string
---@return table|nil
function M.get_stats(thread_id)
  local entry = registry[thread_id]
  if not entry then
    return nil
  end
  return {
    full_renders = entry.full_renders,
    tail_updates = entry.tail_updates,
    ts_degraded = entry.ts_degraded,
    window_start = entry.window_start,
    total_lines = #entry.all_lines,
  }
end

function M.reset()
  if unsubscribe_events then
    unsubscribe_events()
    unsubscribe_events = nil
  end
  for thread_id, entry in pairs(registry) do
    stop_stream_timer(entry)
    pcall(vim.api.nvim_del_augroup_by_name, "PideBuffers_" .. thread_id)
    if entry.tbuf and vim.api.nvim_buf_is_valid(entry.tbuf) then
      pcall(vim.api.nvim_buf_delete, entry.tbuf, { force = true })
    end
    if entry.cbuf and vim.api.nvim_buf_is_valid(entry.cbuf) then
      pcall(vim.api.nvim_buf_delete, entry.cbuf, { force = true })
    end
  end
  registry = {}
  ts_degraded_hooks = {}
end

return M
