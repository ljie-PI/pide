--- Unified `style = "minimal"` floating window engine, pickers, input floats, and `⋯` menu.
local buffers = require("pide.buffers")
local pide = require("pide")
local tabline = require("pide.tabline")
local thread = require("pide.thread")
local util = require("pide.util")
local views = require("pide.views")

local M = {}

local THINKING_LEVELS = { "off", "minimal", "low", "medium", "high", "xhigh" }
local DEFAULT_MODELS = {
  { provider = "anthropic", id = "claude-sonnet-4-5" },
  { provider = "anthropic", id = "claude-opus-4-5" },
  { provider = "openai", id = "gpt-5.2" },
  { provider = "google", id = "gemini-2.5-pro" },
}

local active_handles = {}
local custom_actions = {}
local tab_switch_unsub = nil

local function ensure_tab_hook()
  if not tab_switch_unsub then
    tab_switch_unsub = tabline.on_before_switch(function()
      M.close_all({ restore_focus = false })
    end)
  end
end

local function clamp(val, min_v, max_v)
  return math.max(min_v, math.min(max_v, val))
end

local function remove_handle(handle)
  for i = #active_handles, 1, -1 do
    if active_handles[i] == handle then
      table.remove(active_handles, i)
    end
  end
end

---@param opts table
---@return table handle
function M.open(opts)
  opts = opts or {}
  ensure_tab_hook()

  local origin_win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].buflisted = false
  if opts.filetype then
    vim.bo[buf].filetype = opts.filetype
  end

  local lines = opts.lines or { "" }
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = opts.modifiable == true

  local max_w = math.max(20, vim.o.columns - 4)
  local max_h = math.max(3, vim.o.lines - 4)
  local width = clamp(opts.width or 56, 20, max_w)
  local height = clamp(opts.height or math.max(1, #lines), 1, max_h)

  local relative = opts.relative or "editor"
  local row = opts.row
  local col = opts.col
  if relative == "editor" then
    row = row or math.max(1, math.floor((vim.o.lines - height) / 2) - 1)
    col = col or math.max(0, math.floor((vim.o.columns - width) / 2))
  else
    row = row or 1
    col = col or 0
  end

  local win_cfg = {
    relative = relative,
    width = width,
    height = height,
    row = row,
    col = col,
    style = "minimal",
    border = "single",
    zindex = 60,
  }
  if relative == "win" then
    win_cfg.win = opts.win or origin_win
  end
  if opts.title and opts.title ~= "" then
    win_cfg.title = " " .. opts.title .. " "
    win_cfg.title_pos = "left"
  end
  if opts.footer and opts.footer ~= "" then
    win_cfg.footer = " " .. opts.footer .. " "
    win_cfg.footer_pos = "left"
  end

  local enter = opts.focus ~= false
  local win = vim.api.nvim_open_win(buf, enter, win_cfg)
  vim.w[win].pide_overlay = true
  vim.wo[win].winfixbuf = true
  vim.wo[win].cursorline = opts.modifiable ~= true

  local closed = false
  local handle = {
    win = win,
    buf = buf,
    origin_win = origin_win,
  }

  function handle.is_open()
    return not closed and vim.api.nvim_win_is_valid(win)
  end

  function handle.close(close_opts)
    if closed then
      return
    end
    closed = true
    close_opts = close_opts or {}
    remove_handle(handle)
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
    if
      close_opts.restore_focus ~= false
      and origin_win
      and vim.api.nvim_win_is_valid(origin_win)
    then
      pcall(vim.api.nvim_set_current_win, origin_win)
    end
    if type(opts.on_close) == "function" then
      pcall(opts.on_close)
    end
  end

  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      if not closed then
        closed = true
        remove_handle(handle)
        if vim.api.nvim_buf_is_valid(buf) then
          pcall(vim.api.nvim_buf_delete, buf, { force = true })
        end
        if type(opts.on_close) == "function" then
          pcall(opts.on_close)
        end
      end
    end,
  })

  table.insert(active_handles, handle)
  return handle
end

---@param opts table
---@return table handle
function M.open_anchored(opts)
  opts = vim.tbl_extend("force", { relative = "cursor", row = 1, col = 0 }, opts or {})
  return M.open(opts)
end

---@param opts table
---@return table handle
function M.open_picker(opts)
  local items = opts.items or {}
  local lines = {}
  local selectable = {}
  local max_len = 32
  for idx, item in ipairs(items) do
    local text = item.header and ("── " .. tostring(item.label) .. " ──")
      or ("  " .. tostring(item.label))
    table.insert(lines, text)
    max_len = math.max(max_len, vim.fn.strdisplaywidth(text) + 4)
    if not item.header then
      table.insert(selectable, idx)
    end
  end
  if #lines == 0 then
    lines = { "  (empty)" }
  end

  local handle = M.open({
    relative = "editor",
    lines = lines,
    width = opts.width or math.min(64, max_len),
    height = math.min(18, math.max(1, #lines)),
    title = opts.title,
    footer = opts.footer or "j/k move · Enter confirm · Esc close",
    focus = true,
    modifiable = false,
  })

  if selectable[1] then
    pcall(vim.api.nvim_win_set_cursor, handle.win, { selectable[1], 0 })
  end

  local function move_selection(delta)
    if #selectable == 0 or not handle.is_open() then
      return
    end
    local cur = vim.api.nvim_win_get_cursor(handle.win)[1]
    local pos = 1
    for i, row in ipairs(selectable) do
      if row == cur then
        pos = i
        break
      elseif row > cur then
        pos = delta > 0 and i or math.max(1, i - 1)
        vim.api.nvim_win_set_cursor(handle.win, { selectable[pos], 0 })
        return
      end
    end
    local next_pos = ((pos - 1 + delta) % #selectable) + 1
    vim.api.nvim_win_set_cursor(handle.win, { selectable[next_pos], 0 })
  end

  local function confirm()
    if not handle.is_open() then
      return
    end
    local row = vim.api.nvim_win_get_cursor(handle.win)[1]
    local item = items[row]
    if not item or item.header then
      return
    end
    handle.close({ restore_focus = true })
    if type(opts.on_select) == "function" then
      opts.on_select(item)
    end
  end

  local function cancel()
    handle.close({ restore_focus = true })
    if type(opts.on_cancel) == "function" then
      opts.on_cancel()
    end
  end

  local map_opts = { buffer = handle.buf, silent = true, nowait = true }
  vim.keymap.set("n", "j", function()
    move_selection(1)
  end, map_opts)
  vim.keymap.set("n", "k", function()
    move_selection(-1)
  end, map_opts)
  vim.keymap.set("n", "<Down>", function()
    move_selection(1)
  end, map_opts)
  vim.keymap.set("n", "<Up>", function()
    move_selection(-1)
  end, map_opts)
  vim.keymap.set("n", "<CR>", confirm, map_opts)
  vim.keymap.set("n", "<Esc>", cancel, map_opts)
  vim.keymap.set("n", "q", cancel, map_opts)

  handle.confirm = confirm
  handle.move = move_selection
  return handle
end

---@param opts table
---@return table handle
function M.open_input(opts)
  local initial = opts.initial and vim.split(opts.initial, "\n", { plain = true }) or { "" }
  local handle = M.open({
    relative = opts.relative or "cursor",
    lines = initial,
    width = opts.width or 56,
    height = opts.height or 3,
    title = opts.title,
    footer = opts.footer or "Enter send · Esc cancel",
    focus = true,
    modifiable = true,
  })

  local function submit()
    if not handle.is_open() then
      return
    end
    local lines = vim.api.nvim_buf_get_lines(handle.buf, 0, -1, false)
    local text = vim.trim(table.concat(lines, "\n"))
    if vim.fn.mode():sub(1, 1) == "i" then
      vim.cmd("stopinsert")
    end
    handle.close({ restore_focus = true })
    if text ~= "" and type(opts.on_submit) == "function" then
      opts.on_submit(text)
    end
  end

  local function cancel()
    if vim.fn.mode():sub(1, 1) == "i" then
      vim.cmd("stopinsert")
    end
    handle.close({ restore_focus = true })
    if type(opts.on_cancel) == "function" then
      opts.on_cancel()
    end
  end

  local map_opts = { buffer = handle.buf, silent = true, nowait = true }
  vim.keymap.set({ "n", "i" }, "<CR>", submit, map_opts)
  vim.keymap.set({ "n", "i" }, "<Esc>", cancel, map_opts)
  vim.keymap.set("n", "q", cancel, map_opts)

  handle.submit = submit
  handle.cancel = cancel
  return handle
end

local function resolve_active_thread(thread_id)
  local tid = thread_id or views.active_thread_id()
  local th = tid and thread.get(tid) or nil
  if th then
    return th
  end
  local ws_id = tabline.active_ws_id()
  local list = ws_id and thread.list(ws_id) or {}
  return list[1]
end

local function collect_model_choices(th)
  local choices = {}
  local seen = {}
  local function add_model(provider, id)
    if type(id) ~= "string" or id == "" then
      return
    end
    local prov = type(provider) == "string" and provider or ""
    local key = prov .. "/" .. id
    if seen[key] then
      return
    end
    seen[key] = true
    table.insert(choices, { provider = prov, id = id })
  end

  local client = thread.get_client(th.id)
  if client and client:is_alive() then
    local data = client:call_sync("get_available_models", 1500)
    if type(data) == "table" and type(data.models) == "table" then
      for _, m in ipairs(data.models) do
        if type(m) == "table" then
          add_model(m.provider, m.id or m.name)
        end
      end
    end
  end

  if #choices == 0 then
    if type(pide.config.models) == "table" then
      for _, m in ipairs(pide.config.models) do
        if type(m) == "table" then
          add_model(m.provider, m.id)
        end
      end
    end
    if #choices == 0 then
      for _, m in ipairs(DEFAULT_MODELS) do
        add_model(m.provider, m.id)
      end
    end
  end
  if th.model then
    add_model(th.provider, th.model)
  end
  return choices
end

---@param thread_id? string
---@return table|nil, string|nil
function M.open_model_picker(thread_id)
  local th = resolve_active_thread(thread_id)
  if not th then
    util.notify("No active Thread for model picker", vim.log.levels.WARN)
    return nil, "no active thread"
  end

  local items = { { header = true, label = "Model (" .. th.title .. ")" } }
  for _, m in ipairs(collect_model_choices(th)) do
    local active = (m.id == th.model) and " *" or ""
    local prov = m.provider ~= "" and (m.provider .. "/") or ""
    table.insert(items, {
      kind = "model",
      provider = m.provider,
      model = m.id,
      label = prov .. m.id .. active,
    })
  end

  table.insert(items, { header = true, label = "Thinking Level" })
  for _, level in ipairs(THINKING_LEVELS) do
    local active = (level == th.thinking) and " *" or ""
    table.insert(items, {
      kind = "thinking",
      level = level,
      label = "thinking: " .. level .. active,
    })
  end

  return M.open_picker({
    title = "Model & Thinking · " .. th.title,
    footer = "j/k move · Enter apply to current Thread · Esc close",
    items = items,
    on_select = function(item)
      local ok, err
      if item.kind == "model" then
        ok, err = thread.set_model(th.id, item.provider, item.model)
      elseif item.kind == "thinking" then
        ok, err = thread.set_thinking(th.id, item.level)
      end
      if not ok then
        util.notify("Model update failed: " .. tostring(err), vim.log.levels.WARN)
        return
      end
      views.refresh_winbars()
    end,
  }),
    nil
end

---@param name string
---@param fn fun(ctx?: table)
function M.register_action(name, fn)
  custom_actions[name] = fn
end

---@param thread_id? string
---@return table|nil, string|nil
function M.open_more_menu(thread_id)
  local th = resolve_active_thread(thread_id)
  local tid = th and th.id or nil
  local items = {
    { id = "new_thread", label = "New Thread" },
    { id = "fork", label = "Fork from current node" },
    { id = "merge", label = "Merge handoff" },
    { id = "steer", label = "Steer active run" },
    { id = "interrupt", label = "Interrupt & re-prompt" },
    { id = "compact", label = "Compact context" },
    { id = "thread_tree", label = "Thread Tree" },
    { id = "model", label = "Switch Model / Thinking" },
  }

  return M.open_picker({
    title = "Thread Actions (⋯)",
    footer = "j/k move · Enter run · Esc close",
    items = items,
    on_select = function(item)
      local custom = custom_actions[item.id]
      if type(custom) == "function" then
        custom({ thread_id = tid })
        return
      end
      if item.id == "new_thread" then
        tabline.open_thread(nil, { create_new = true })
      elseif item.id == "model" then
        M.open_model_picker(tid)
      elseif item.id == "compact" then
        if not tid then
          util.notify("No active Thread", vim.log.levels.WARN)
          return
        end
        local res, err = thread.compact(tid)
        if not res then
          util.notify("Compact failed: " .. tostring(err), vim.log.levels.WARN)
          return
        end
        buffers.sync_composer_from_thread(tid)
        views.refresh_winbars()
      elseif item.id == "steer" or item.id == "interrupt" then
        if not tid then
          util.notify("No active Thread", vim.log.levels.WARN)
          return
        end
        M.open_input({
          relative = "editor",
          title = item.id == "steer" and "Steer prompt" or "Interrupt prompt",
          on_submit = function(text)
            local res, err
            if item.id == "steer" then
              res, err = thread.send(tid, text, { steer = true })
            else
              res, err = thread.interrupt(tid, text)
            end
            if not res then
              util.notify(item.id .. " failed: " .. tostring(err), vim.log.levels.WARN)
              return
            end
            buffers.sync_composer_from_thread(tid)
            views.refresh_winbars()
          end,
        })
      else
        util.notify("Action not registered yet: " .. item.label, vim.log.levels.INFO)
      end
    end,
  }),
    nil
end

function M._open_model_picker()
  M.open_model_picker()
end

function M._open_more_menu()
  M.open_more_menu()
end

---@param opts? { restore_focus?: boolean }
function M.close_all(opts)
  local list = vim.list_slice(active_handles)
  for _, h in ipairs(list) do
    h.close(opts)
  end
end

---@return table[]
function M.active_floats()
  local out = {}
  for _, h in ipairs(active_handles) do
    if h.is_open() then
      table.insert(out, h)
    end
  end
  return out
end

function M.reset()
  M.close_all({ restore_focus = false })
  if tab_switch_unsub then
    tab_switch_unsub()
    tab_switch_unsub = nil
  end
  active_handles = {}
  custom_actions = {}
end

return M
