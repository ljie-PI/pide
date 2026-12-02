--- Dual-buffer Thread layout, `winfixbuf` window protection, local keymaps, and `:PideSend`.
local buffer_guard = require("pide.buffer_guard")
local buffers = require("pide.buffers")
local pide = require("pide")
local send_keys = require("pide.send_keys")
local thread = require("pide.thread")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local COMPOSER_HEIGHT = 5

local state = {
  active_thread_id = nil,
  twin = nil,
  cwin = nil,
  bound_tbufs = {},
  bound_cbufs = {},
  on_thread_changed = nil,
}

local function is_valid_win(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

local function format_thread_winbar(th)
  local ws_threads = thread.list(th.ws_id)
  local chips = {}
  for idx, item in ipairs(ws_threads) do
    local marker = item.id == th.id and "*" or ""
    table.insert(chips, string.format("#%d%s %s", idx, marker, item.title))
  end
  local stats = buffers.get_stats(th.id)
  local ts_note = (stats and stats.ts_degraded) and " · [TS off >2k]" or ""
  return string.format(" pide://thread/%s | %s%s ", th.id, table.concat(chips, "  "), ts_note)
end

local function format_composer_winbar(th, resolved_keys)
  local model_label = th.model or "pi"
  local q_count = #th.queue.steering + #th.queue.follow_up
  local q_label = q_count > 0 and string.format(" · Q:%d (r withdraw)", q_count) or ""
  local hint = send_keys.format_hint(resolved_keys)
  return string.format(" pide://composer/%s · %s%s · %s ", th.id, model_label, q_label, hint)
end

local function set_win_buf_safely(win, buf)
  local was_fixed = vim.wo[win].winfixbuf
  if was_fixed then
    vim.wo[win].winfixbuf = false
  end
  vim.api.nvim_win_set_buf(win, buf)
  return was_fixed
end

local function jump_citation_at_cursor(th)
  local line = vim.api.nvim_get_current_line()
  local rel_path, line_nr = buffers.extract_citation(line)
  if not rel_path then
    return false
  end
  local ws = workspace.get(th.ws_id)
  local full = vim.startswith(rel_path, "/") and rel_path
    or (ws and (ws.root .. "/" .. rel_path) or rel_path)
  if vim.fn.filereadable(full) == 0 then
    util.notify("Cited file not found: " .. rel_path, vim.log.levels.WARN)
    return false
  end
  local opened = buffer_guard.open_file_safely(full, line_nr)
  return opened ~= nil
end

local function cycle_thread(delta)
  local th = state.active_thread_id and thread.get(state.active_thread_id) or nil
  if not th then
    return
  end
  local list = thread.list(th.ws_id)
  if #list <= 1 then
    return
  end
  local cur_idx = 1
  for i, item in ipairs(list) do
    if item.id == th.id then
      cur_idx = i
      break
    end
  end
  local next_idx = ((cur_idx - 1 + delta) % #list) + 1
  M.show_thread(list[next_idx].id)
end

local function bind_thread_keymaps(tbuf, thread_id)
  if state.bound_tbufs[tbuf] then
    return
  end
  state.bound_tbufs[tbuf] = true
  local opts = { buffer = tbuf, silent = true, nowait = true }

  vim.keymap.set("n", "i", function()
    if is_valid_win(state.cwin) then
      vim.api.nvim_set_current_win(state.cwin)
      vim.cmd("startinsert")
    end
  end, vim.tbl_extend("force", opts, { desc = "Focus composer" }))

  vim.keymap.set("n", "<Tab>", function()
    cycle_thread(1)
  end, vim.tbl_extend("force", opts, { desc = "Next thread" }))

  vim.keymap.set("n", "<S-Tab>", function()
    cycle_thread(-1)
  end, vim.tbl_extend("force", opts, { desc = "Previous thread" }))

  vim.keymap.set("n", "n", function()
    local cur = thread.get(thread_id)
    local created = thread.create({ ws_id = cur and cur.ws_id or nil })
    if created then
      M.show_thread(created.id)
    end
  end, vim.tbl_extend("force", opts, { desc = "New thread" }))

  vim.keymap.set("n", "r", function()
    local cur = state.active_thread_id and thread.get(state.active_thread_id)
      or thread.get(thread_id)
    if not cur then
      return
    end
    local lane = #cur.queue.steering > 0 and "steering"
      or (#cur.queue.follow_up > 0 and "follow_up")
    if lane then
      local rolled = thread.withdraw_queue_item(cur.id, lane, 1)
      if rolled then
        buffers.set_composer_text(cur.id, cur.composer_draft)
        M.refresh_winbars()
      end
    end
  end, vim.tbl_extend("force", opts, { desc = "Withdraw head queue item" }))

  local function jump_fn()
    local cur = thread.get(state.active_thread_id or thread_id)
    if cur then
      jump_citation_at_cursor(cur)
    end
  end
  vim.keymap.set(
    "n",
    "<CR>",
    jump_fn,
    vim.tbl_extend("force", opts, { desc = "Jump to file citation" })
  )
  vim.keymap.set(
    "n",
    "gf",
    jump_fn,
    vim.tbl_extend("force", opts, { desc = "Jump to file citation" })
  )
  -- Intentionally never bind `q` on Thread buffers; users return to code by switching tabs.
end

local function bind_composer_keymaps(cbuf, thread_id)
  if state.bound_cbufs[cbuf] then
    return send_keys.resolve(pide.config.keys)
  end
  local resolved, err = send_keys.bind_composer(cbuf, pide.config.keys, function(mode)
    M.send_from_composer({ thread_id = thread_id, mode = mode })
  end)
  if resolved then
    state.bound_cbufs[cbuf] = true
    return resolved, nil
  end
  util.notify("Invalid send_key config: " .. tostring(err), vim.log.levels.ERROR)
  return send_keys.resolve({})
end

function M.refresh_winbars()
  local th = state.active_thread_id and thread.get(state.active_thread_id) or nil
  if not th then
    return
  end
  local resolved = send_keys.resolve(pide.config.keys) or send_keys.resolve({})
  if is_valid_win(state.twin) then
    vim.wo[state.twin].winbar = format_thread_winbar(th)
  end
  if is_valid_win(state.cwin) then
    vim.wo[state.cwin].winbar = format_composer_winbar(th, resolved)
  end
end

---@param thread_id string
---@return { twin: integer, cwin: integer, tbuf: integer, cbuf: integer }|nil, string|nil
function M.show_thread(thread_id)
  local th = thread.get(thread_id)
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end

  local entry, err = buffers.ensure(thread_id)
  if not entry then
    return nil, err
  end

  local prev_id = state.active_thread_id
  if prev_id and prev_id ~= thread_id then
    thread.set_viewed(prev_id, false)
  end
  state.active_thread_id = thread_id
  thread.set_viewed(thread_id, true)
  if state.on_thread_changed then
    pcall(state.on_thread_changed, thread_id)
  end

  if not is_valid_win(state.twin) then
    state.twin = vim.api.nvim_get_current_win()
  end

  set_win_buf_safely(state.twin, entry.tbuf)
  vim.wo[state.twin].winfixbuf = true
  vim.wo[state.twin].number = true
  vim.wo[state.twin].cursorline = true
  vim.wo[state.twin].wrap = true
  if entry.ts_degraded then
    vim.wo[state.twin].foldmethod = "manual"
    vim.wo[state.twin].foldenable = false
  end

  if not is_valid_win(state.cwin) then
    vim.api.nvim_set_current_win(state.twin)
    vim.cmd(string.format("belowright %dsplit", COMPOSER_HEIGHT))
    state.cwin = vim.api.nvim_get_current_win()
  end

  set_win_buf_safely(state.cwin, entry.cbuf)
  vim.wo[state.cwin].winfixbuf = true
  vim.wo[state.cwin].winfixheight = true
  vim.wo[state.cwin].number = true
  vim.api.nvim_win_set_height(state.cwin, COMPOSER_HEIGHT)

  bind_thread_keymaps(entry.tbuf, thread_id)
  bind_composer_keymaps(entry.cbuf, thread_id)
  M.refresh_winbars()

  vim.api.nvim_set_current_win(state.twin)
  return {
    twin = state.twin,
    cwin = state.cwin,
    tbuf = entry.tbuf,
    cbuf = entry.cbuf,
  },
    nil
end

---@param bufnr integer
---@param cursor? integer[]
---@return integer|nil
function M.show_file(bufnr, cursor)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  if state.active_thread_id then
    thread.set_viewed(state.active_thread_id, false)
  end
  if is_valid_win(state.cwin) and #vim.api.nvim_tabpage_list_wins(0) > 1 then
    pcall(vim.api.nvim_win_close, state.cwin, true)
  end
  state.cwin = nil

  local target_win = is_valid_win(state.twin) and state.twin or vim.api.nvim_get_current_win()
  set_win_buf_safely(target_win, bufnr)
  vim.wo[target_win].winfixbuf = false
  vim.wo[target_win].winbar = ""
  state.twin = nil

  vim.api.nvim_set_current_win(target_win)
  if type(cursor) == "table" and cursor[1] then
    local max_line = vim.api.nvim_buf_line_count(bufnr)
    vim.api.nvim_win_set_cursor(target_win, { math.min(cursor[1], max_line), cursor[2] or 0 })
  end
  return target_win
end

---@param opts? { thread_id?: string, text?: string, mode?: "default"|"steer"|"interrupt" }
---@return table|nil, string|nil
function M.send_from_composer(opts)
  opts = opts or {}
  local thread_id = opts.thread_id or state.active_thread_id
  if not thread_id then
    return nil, "no active thread"
  end

  local text = opts.text
  local from_composer = false
  if not text or vim.trim(text) == "" then
    text = buffers.composer_text(thread_id)
    from_composer = true
  end
  if vim.trim(text or "") == "" then
    return nil, "empty prompt"
  end

  local mode = opts.mode or "default"
  local res, err
  if mode == "interrupt" then
    res, err = thread.interrupt(thread_id, text)
  elseif mode == "steer" then
    res, err = thread.send(thread_id, text, { steer = true })
  else
    res, err = thread.send(thread_id, text)
  end

  if res and from_composer then
    buffers.set_composer_text(thread_id, "")
  end
  M.refresh_winbars()
  return res, err
end

---@param raw_args string|nil
---@param bang boolean
---@return table|nil, string|nil
function M.send_command(raw_args, bang)
  local parsed = send_keys.parse_command_args(raw_args, bang)
  local res, err = M.send_from_composer({
    text = parsed.text,
    mode = parsed.mode,
  })
  if not res and err then
    util.notify("PideSend failed: " .. tostring(err), vim.log.levels.WARN)
  end
  return res, err
end

---@return { twin: integer|nil, cwin: integer|nil, thread_id: string|nil }|nil
function M.current_thread_windows()
  if not is_valid_win(state.twin) or not is_valid_win(state.cwin) then
    return nil
  end
  return {
    twin = state.twin,
    cwin = state.cwin,
    thread_id = state.active_thread_id,
  }
end

---@return string|nil
function M.active_thread_id()
  return state.active_thread_id
end

---@param fn fun(thread_id: string)|nil
function M.set_on_thread_changed(fn)
  state.on_thread_changed = fn
end

function M.reset()
  if is_valid_win(state.cwin) and #vim.api.nvim_tabpage_list_wins(0) > 1 then
    pcall(vim.api.nvim_win_close, state.cwin, true)
  end
  if is_valid_win(state.twin) then
    pcall(function()
      vim.wo[state.twin].winfixbuf = false
      vim.wo[state.twin].winbar = ""
    end)
  end
  state.active_thread_id = nil
  state.twin = nil
  state.cwin = nil
  state.bound_tbufs = {}
  state.bound_cbufs = {}
  state.on_thread_changed = nil
end

return M
