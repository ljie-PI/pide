--- Listed scratch dual-buffer registry, lazy transcript windowing, and throttled tail streaming.
local thread = require("pide.thread")

local M = {}

local uv = vim.uv

local LAZY_WINDOW_LINES = 500
local TS_DEGRADE_THRESHOLD = 2000
local STREAM_THROTTLE_MS = 40

local registry = {}
local subscribed = false

local function split_lines(text)
  if not text or text == "" then
    return {}
  end
  return vim.split(text, "\n", { plain = true })
end

local function append_lines(dst, src)
  for _, line in ipairs(src) do
    table.insert(dst, line)
  end
end

local function format_message_lines(msg)
  local out = {}
  local role = msg.role
  if role == "user" then
    table.insert(out, "### You")
    append_lines(out, split_lines(msg.text or ""))
  elseif role == "assistant" then
    table.insert(out, "### Agent")
    if msg.thinking and msg.thinking ~= "" then
      table.insert(out, "> Thinking:")
      for _, line in ipairs(split_lines(msg.thinking)) do
        table.insert(out, "> " .. line)
      end
      table.insert(out, "")
    end
    if msg.tool_calls then
      for _, tc in ipairs(msg.tool_calls) do
        table.insert(out, string.format("- tool `%s`", tostring(tc.name or "tool")))
      end
    end
    append_lines(out, split_lines(msg.text or ""))
  elseif role == "toolResult" then
    table.insert(
      out,
      string.format(
        "#### Tool `%s`%s",
        tostring(msg.tool_name or "tool"),
        msg.is_error and " (error)" or ""
      )
    )
    table.insert(out, "```text")
    append_lines(out, split_lines(msg.text or ""))
    table.insert(out, "```")
  elseif role == "bashExecution" then
    table.insert(out, string.format("#### Command `$ %s`", tostring(msg.command or "")))
    table.insert(out, "```text")
    append_lines(out, split_lines(msg.output or msg.text or ""))
    table.insert(out, "```")
  else
    append_lines(out, split_lines(msg.text or ""))
  end
  table.insert(out, "")
  return out
end

local function build_all_lines(th)
  local lines = {}
  if type(th.plan) == "table" and #th.plan > 0 then
    table.insert(lines, "## Plan")
    for _, item in ipairs(th.plan) do
      local mark = item.done and "x" or " "
      table.insert(lines, string.format("- [%s] %s", mark, tostring(item.title or item.text or "")))
    end
    table.insert(lines, "")
  end
  for _, msg in ipairs(th.messages or {}) do
    append_lines(lines, format_message_lines(msg))
  end
  if #lines == 0 then
    table.insert(lines, string.format("# %s", th.title or th.id))
    table.insert(lines, "")
  end
  return lines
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
    for _, win in ipairs(vim.fn.win_findbuf(tbuf)) do
      vim.wo[win].foldmethod = "manual"
      vim.wo[win].foldenable = false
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

local function flush_stream_tail(entry)
  if entry.pending_text == "" and entry.pending_thinking == "" then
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

  local tail_lines = { "### Agent" }
  if entry.stream_thinking ~= "" then
    table.insert(tail_lines, "> Thinking:")
    for _, line in ipairs(split_lines(entry.stream_thinking)) do
      table.insert(tail_lines, "> " .. line)
    end
    table.insert(tail_lines, "")
  end
  append_lines(tail_lines, split_lines(entry.stream_text))

  local start_row
  if entry.stream_tail_start then
    start_row = entry.stream_tail_start
  else
    start_row = vim.api.nvim_buf_line_count(tbuf)
    entry.stream_tail_start = start_row
  end

  write_readonly_range(tbuf, start_row, -1, tail_lines)
  entry.tail_updates = entry.tail_updates + 1
  apply_ts_degradation(entry)
end

local function stop_stream_timer(entry)
  if entry.stream_timer then
    pcall(entry.stream_timer.stop, entry.stream_timer)
    pcall(entry.stream_timer.close, entry.stream_timer)
    entry.stream_timer = nil
  end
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
  if not entry.cbuf or not vim.api.nvim_buf_is_valid(entry.cbuf) then
    return
  end
  local lines = vim.api.nvim_buf_get_lines(entry.cbuf, 0, -1, false)
  thread.update_draft(entry.thread_id, table.concat(lines, "\n"))
end

local function wire_thread_events()
  if subscribed then
    return
  end
  subscribed = true
  thread.on_event(function(ev)
    local entry = ev and ev.thread_id and registry[ev.thread_id] or nil
    if not entry then
      return
    end
    if ev.type == "text_delta" or ev.type == "thinking_delta" then
      M.append_stream_delta(entry.thread_id, ev.type, ev.delta or "")
    elseif ev.type == "agent_end" then
      stop_stream_timer(entry)
      entry.pending_text = ""
      entry.pending_thinking = ""
      entry.stream_text = ""
      entry.stream_thinking = ""
      entry.stream_tail_start = nil
      M.render_thread(entry.thread_id)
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
    th.tbuf = existing.tbuf
    th.cbuf = existing.cbuf
    return existing, nil
  end

  local tbuf = create_named_scratch("pide://thread/" .. thread_id, true)
  local cbuf = create_named_scratch("pide://composer/" .. thread_id, false)
  th.tbuf = tbuf
  th.cbuf = cbuf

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
    stream_tail_start = nil,
    stream_timer = nil,
    rendered = false,
  }
  registry[thread_id] = entry

  local augroup = vim.api.nvim_create_augroup("PideBuffers_" .. thread_id, { clear = true })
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
      if entry.window_start > 1 then
        local cur_row = vim.api.nvim_win_get_cursor(0)[1]
        local top_row = vim.fn.line("w0")
        if cur_row <= 1 or top_row <= 1 then
          M.prepend_history(thread_id, LAZY_WINDOW_LINES)
        end
      end
    end,
  })

  if th.composer_draft and th.composer_draft ~= "" then
    vim.api.nvim_buf_set_lines(cbuf, 0, -1, false, split_lines(th.composer_draft))
  end

  M.render_thread(thread_id)
  return entry, nil
end

---@param thread_id string
function M.render_thread(thread_id)
  local th = thread.get(thread_id)
  local entry = registry[thread_id]
  if not th or not entry or not vim.api.nvim_buf_is_valid(entry.tbuf) then
    return
  end

  local all_lines = build_all_lines(th)
  entry.all_lines = all_lines
  local start_idx = math.max(1, #all_lines - LAZY_WINDOW_LINES + 1)
  entry.window_start = start_idx

  local visible = {}
  for i = start_idx, #all_lines do
    table.insert(visible, all_lines[i])
  end

  write_readonly_range(entry.tbuf, 0, -1, visible)
  entry.rendered = true
  entry.full_renders = entry.full_renders + 1
  entry.stream_tail_start = nil
  apply_ts_degradation(entry)
end

--- Prepend earlier lazy-loaded transcript lines while keeping cursor anchored on the same line.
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

  local wins = vim.fn.win_findbuf(entry.tbuf)
  local saved_cursors = {}
  for _, win in ipairs(wins) do
    saved_cursors[win] = vim.api.nvim_win_get_cursor(win)
  end

  write_readonly_range(entry.tbuf, 0, 0, prepend)
  entry.window_start = new_start
  if entry.stream_tail_start then
    entry.stream_tail_start = entry.stream_tail_start + #prepend
  end

  for win, pos in pairs(saved_cursors) do
    if vim.api.nvim_win_is_valid(win) then
      local max_l = vim.api.nvim_buf_line_count(entry.tbuf)
      vim.api.nvim_win_set_cursor(win, { math.min(max_l, pos[1] + #prepend), pos[2] })
    end
  end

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
  local lines = text == "" and { "" } or split_lines(text)
  vim.api.nvim_buf_set_lines(entry.cbuf, 0, -1, false, lines)
  sync_composer_draft(entry)
end

---@param line string|nil
---@return string|nil path, integer|nil line_nr
function M.extract_citation(line)
  if type(line) ~= "string" then
    return nil, nil
  end
  local path, line_str = line:match("([%w%._%-%/]+%.[%w]+):(%d+)")
  if path and line_str then
    return path, tonumber(line_str)
  end
  return nil, nil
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
  subscribed = false
end

return M
