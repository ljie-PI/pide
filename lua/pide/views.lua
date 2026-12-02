--- Dual-buffer Thread layout, per-Tabpage `winfixbuf` management, local keymaps, and `:PideSend`.
local buffer_guard = require("pide.buffer_guard")
local buffers = require("pide.buffers")
local pide = require("pide")
local send_keys = require("pide.send_keys")
local thread = require("pide.thread")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local COMPOSER_HEIGHT = 5

local state_by_tab = {}
local bound_tbufs = {}
local bound_cbufs = {}
local effective_keys_by_cbuf = {}
local open_thread_handler = nil
local ts_hook_wired = false

local function tab_state(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local st = state_by_tab[tab]
  if not st then
    st = { active_thread_id = nil, twin = nil, cwin = nil }
    state_by_tab[tab] = st
  end
  return st, tab
end

local function is_valid_win_in_tab(win, tab)
  return win ~= nil and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) == tab
end

local function extract_citation(line)
  if type(line) ~= "string" then
    return nil, nil
  end
  local path, line_str = line:match("([%w%._%-%/]+%.[%w]+):(%d+)")
  if path and line_str then
    return path, tonumber(line_str)
  end
  return nil, nil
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

local function format_composer_winbar(th, effective_keys)
  local model_label = th.model or "pi"
  local q_count = thread.user_queue_count(th.id)
  local q_label = q_count > 0 and string.format(" · Q:%d (r withdraw)", q_count) or ""
  local hint = send_keys.format_hint(effective_keys)
  return string.format(" pide://composer/%s · %s%s · %s ", th.id, model_label, q_label, hint)
end

local function set_win_buf_safely(win, buf)
  if vim.wo[win].winfixbuf then
    vim.wo[win].winfixbuf = false
  end
  vim.api.nvim_win_set_buf(win, buf)
end

local function jump_citation_at_cursor(th)
  local rel_path, line_nr = extract_citation(vim.api.nvim_get_current_line())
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
  return buffer_guard.open_file_safely(full, line_nr) ~= nil
end

local function switch_to_thread(thread_id)
  if open_thread_handler then
    open_thread_handler(thread_id)
  else
    M.show_thread(thread_id)
  end
end

local function cycle_thread(delta)
  local st = tab_state()
  local th = st.active_thread_id and thread.get(st.active_thread_id) or nil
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
  switch_to_thread(list[next_idx].id)
end

local function bind_thread_keymaps(tbuf, thread_id)
  if bound_tbufs[tbuf] then
    return
  end
  bound_tbufs[tbuf] = true
  local opts = { buffer = tbuf, silent = true, nowait = true }

  vim.keymap.set("n", "i", function()
    local st, tab = tab_state()
    if is_valid_win_in_tab(st.cwin, tab) then
      vim.api.nvim_set_current_win(st.cwin)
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
    local st = tab_state()
    local cur = thread.get(st.active_thread_id or thread_id)
    local created = thread.create({ ws_id = cur and cur.ws_id or nil })
    if created then
      switch_to_thread(created.id)
    end
  end, vim.tbl_extend("force", opts, { desc = "New thread" }))

  vim.keymap.set("n", "r", function()
    local st = tab_state()
    local cur = thread.get(st.active_thread_id or thread_id)
    if not cur then
      return
    end
    local rolled = thread.withdraw_head_queue_item(cur.id)
    if rolled then
      buffers.set_composer_text(cur.id, cur.composer_draft)
      M.refresh_winbars()
    end
  end, vim.tbl_extend("force", opts, { desc = "Withdraw head queue item" }))

  local function jump_fn()
    local st = tab_state()
    local cur = thread.get(st.active_thread_id or thread_id)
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
  if bound_cbufs[cbuf] then
    return effective_keys_by_cbuf[cbuf]
  end
  local effective, err = send_keys.bind_composer(cbuf, pide.config.keys, function()
    M.send_from_composer({ thread_id = thread_id, mode = "default" })
  end)
  if err then
    util.notify(
      "Invalid send_key config, using safe defaults: " .. tostring(err),
      vim.log.levels.WARN
    )
  end
  bound_cbufs[cbuf] = true
  effective_keys_by_cbuf[cbuf] = effective
  return effective
end

local function ensure_ts_hook()
  if ts_hook_wired then
    return
  end
  ts_hook_wired = true
  buffers.on_ts_degraded(function()
    M.refresh_winbars()
  end)
end

---@param tabpage? integer
function M.refresh_winbars(tabpage)
  local st, tab = tab_state(tabpage)
  local th = st.active_thread_id and thread.get(st.active_thread_id) or nil
  if not th then
    return
  end
  local cbuf = th.cbuf
  local effective = (cbuf and effective_keys_by_cbuf[cbuf]) or send_keys.resolve({})
  if is_valid_win_in_tab(st.twin, tab) then
    vim.wo[st.twin].winbar = format_thread_winbar(th)
  end
  if is_valid_win_in_tab(st.cwin, tab) then
    vim.wo[st.cwin].winbar = format_composer_winbar(th, effective)
  end
end

---@return { tview: table|nil, cview: table|nil, focused: "thread"|"composer"|nil }
function M.capture_thread_view_state()
  local st, tab = tab_state()
  local cur_win = vim.api.nvim_get_current_win()
  local tview, cview, focused = nil, nil, nil
  if is_valid_win_in_tab(st.twin, tab) then
    tview = vim.api.nvim_win_call(st.twin, vim.fn.winsaveview)
    if cur_win == st.twin then
      focused = "thread"
    end
  end
  if is_valid_win_in_tab(st.cwin, tab) then
    cview = vim.api.nvim_win_call(st.cwin, vim.fn.winsaveview)
    if cur_win == st.cwin then
      focused = "composer"
    end
  end
  return { tview = tview, cview = cview, focused = focused }
end

---@param thread_id string
---@param saved_view? { tview?: table, cview?: table, focused?: "thread"|"composer" }
---@return { twin: integer, cwin: integer, tbuf: integer, cbuf: integer }|nil, string|nil
function M.show_thread(thread_id, saved_view)
  local th = thread.get(thread_id)
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end

  ensure_ts_hook()
  local entry, err = buffers.ensure(thread_id)
  if not entry then
    return nil, err
  end

  local st, tab = tab_state()
  local prev_id = st.active_thread_id
  if prev_id and prev_id ~= thread_id then
    thread.set_viewed(prev_id, false)
  end
  st.active_thread_id = thread_id
  thread.set_viewed(thread_id, true)

  if not is_valid_win_in_tab(st.twin, tab) then
    st.twin = vim.api.nvim_get_current_win()
  end

  set_win_buf_safely(st.twin, entry.tbuf)
  vim.wo[st.twin].winfixbuf = true
  vim.wo[st.twin].number = true
  vim.wo[st.twin].cursorline = true
  vim.wo[st.twin].wrap = true
  if entry.ts_degraded then
    vim.wo[st.twin].foldmethod = "manual"
    vim.wo[st.twin].foldenable = false
  end

  if not is_valid_win_in_tab(st.cwin, tab) then
    vim.api.nvim_set_current_win(st.twin)
    vim.cmd(string.format("belowright %dsplit", COMPOSER_HEIGHT))
    st.cwin = vim.api.nvim_get_current_win()
  end

  set_win_buf_safely(st.cwin, entry.cbuf)
  vim.wo[st.cwin].winfixbuf = true
  vim.wo[st.cwin].winfixheight = true
  vim.wo[st.cwin].number = true
  vim.api.nvim_win_set_height(st.cwin, COMPOSER_HEIGHT)

  bind_thread_keymaps(entry.tbuf, thread_id)
  bind_composer_keymaps(entry.cbuf, thread_id)
  M.refresh_winbars(tab)

  if saved_view and saved_view.tview then
    vim.api.nvim_win_call(st.twin, function()
      pcall(vim.fn.winrestview, saved_view.tview)
    end)
  elseif entry.window_start > 1 then
    -- Start lazy-loaded long transcripts at the latest lines so initial moves do not auto-prepend.
    local last_line = vim.api.nvim_buf_line_count(entry.tbuf)
    vim.api.nvim_win_set_cursor(st.twin, { last_line, 0 })
  end

  if saved_view and saved_view.cview then
    vim.api.nvim_win_call(st.cwin, function()
      pcall(vim.fn.winrestview, saved_view.cview)
    end)
  end

  local focus_win = (saved_view and saved_view.focused == "composer") and st.cwin or st.twin
  vim.api.nvim_set_current_win(focus_win)
  return {
    twin = st.twin,
    cwin = st.cwin,
    tbuf = entry.tbuf,
    cbuf = entry.cbuf,
  },
    nil
end

---@param bufnr integer
---@param saved_view? table
---@return integer|nil
function M.show_file(bufnr, saved_view)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  local st, tab = tab_state()
  if st.active_thread_id then
    thread.set_viewed(st.active_thread_id, false)
  end
  if is_valid_win_in_tab(st.cwin, tab) and #vim.api.nvim_tabpage_list_wins(tab) > 1 then
    pcall(vim.api.nvim_win_close, st.cwin, true)
  end
  st.cwin = nil

  local target_win = is_valid_win_in_tab(st.twin, tab) and st.twin or vim.api.nvim_get_current_win()
  set_win_buf_safely(target_win, bufnr)
  vim.wo[target_win].winfixbuf = false
  vim.wo[target_win].winbar = ""
  st.twin = nil

  vim.api.nvim_set_current_win(target_win)
  if type(saved_view) == "table" then
    vim.api.nvim_win_call(target_win, function()
      pcall(vim.fn.winrestview, saved_view)
    end)
  end
  return target_win
end

---@param opts? { thread_id?: string, text?: string, mode?: "default"|"steer"|"interrupt" }
---@return table|nil, string|nil
function M.send_from_composer(opts)
  opts = opts or {}
  local st = tab_state()
  local thread_id = opts.thread_id or st.active_thread_id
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

---@return { twin: integer, cwin: integer, thread_id: string|nil }|nil
function M.current_thread_windows()
  local st, tab = tab_state()
  if not is_valid_win_in_tab(st.twin, tab) or not is_valid_win_in_tab(st.cwin, tab) then
    return nil
  end
  return {
    twin = st.twin,
    cwin = st.cwin,
    thread_id = st.active_thread_id,
  }
end

---@return string|nil
function M.active_thread_id()
  return tab_state().active_thread_id
end

---@param fn fun(thread_id: string)|nil
function M.set_open_thread_handler(fn)
  open_thread_handler = fn
end

function M.reset()
  for tab, st in pairs(state_by_tab) do
    if vim.api.nvim_tabpage_is_valid(tab) then
      if is_valid_win_in_tab(st.cwin, tab) and #vim.api.nvim_tabpage_list_wins(tab) > 1 then
        pcall(vim.api.nvim_win_close, st.cwin, true)
      end
      if is_valid_win_in_tab(st.twin, tab) then
        pcall(function()
          vim.wo[st.twin].winfixbuf = false
          vim.wo[st.twin].winbar = ""
        end)
      end
    end
  end
  state_by_tab = {}
  bound_tbufs = {}
  bound_cbufs = {}
  effective_keys_by_cbuf = {}
  open_thread_handler = nil
  ts_hook_wired = false
end

return M
