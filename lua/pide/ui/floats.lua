---@class PideFloatOpts
---@field lines? string[]
---@field relative? "editor"|"cursor"|"win"
---@field win? integer
---@field width? integer
---@field height? integer
---@field row? integer
---@field col? integer
---@field title? string
---@field footer? string
---@field focus? boolean
---@field modifiable? boolean
---@field filetype? string
---@field on_close? fun()

--- Unified `style = "minimal"` floating window engine with exact focus restoration.
local tab_session = require("pide.ui.tab_session")
local list = require("pide.ui.list")
local panel = require("pide.ui.panel")
local util = require("pide.util")

local M = {}

local active_handles = {}
local handles_by_tab = {}
local listeners_bound = false
local listener_disposables = util.new_disposables()

-- Handle-registry identity removal (not an event subscription); kept local on purpose.
local function remove_from_list(handles, handle)
  for i = #handles, 1, -1 do
    if handles[i] == handle then
      table.remove(handles, i)
    end
  end
end

local function track_handle(handle, tab)
  table.insert(active_handles, handle)
  local handles = handles_by_tab[tab]
  if not handles then
    handles = {}
    handles_by_tab[tab] = handles
  end
  table.insert(handles, handle)
end

local function remove_handle(handle, tab)
  remove_from_list(active_handles, handle)
  local handles = tab and handles_by_tab[tab] or nil
  if handles then
    remove_from_list(handles, handle)
    if #handles == 0 then
      handles_by_tab[tab] = nil
    end
  end
end

local function prune_closed_tabs()
  tab_session.prune_invalid_tabs(handles_by_tab, function(_, handles)
    for _, h in ipairs(vim.list_slice(handles)) do
      h.close({ restore_focus = false })
    end
  end)
  for _, h in ipairs(vim.list_slice(active_handles)) do
    if not h.is_open() then
      h.close({ restore_focus = false })
    end
  end
end

local function ensure_hooks()
  if not listeners_bound then
    listener_disposables.add(tab_session.on_tab_closed(prune_closed_tabs))
    listeners_bound = true
  end
end

---@param opts? PideFloatOpts
---@return table handle
function M.open(opts)
  opts = opts or {}
  ensure_hooks()

  local origin_win = vim.api.nvim_get_current_win()
  local lines = opts.lines or { "" }
  local buf = panel.create_scratch_buf({
    filetype = opts.filetype,
    lines = lines,
    modifiable = opts.modifiable == true,
  })

  local max_w = math.max(20, vim.o.columns - 4)
  local max_h = math.max(3, vim.o.lines - 4)
  local width = util.clamp(opts.width or 56, 20, max_w)
  local height = util.clamp(opts.height or math.max(1, #lines), 1, max_h)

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
  local tab = vim.api.nvim_win_get_tabpage(win)
  vim.w[win].pide_overlay = true
  vim.wo[win].winfixbuf = true
  vim.wo[win].cursorline = opts.modifiable ~= true

  local closed = false
  local win_closed_id = nil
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
    if win_closed_id then
      pcall(vim.api.nvim_del_autocmd, win_closed_id)
      win_closed_id = nil
    end
    remove_handle(handle, tab)
    util.safe_close_win(win)
    util.safe_delete_buf(buf)
    if
      close_opts.restore_focus ~= false
      and origin_win
      and util.is_valid_win_in_tab(origin_win, vim.api.nvim_get_current_tabpage())
    then
      pcall(vim.api.nvim_set_current_win, origin_win)
    end
    if type(opts.on_close) == "function" then
      pcall(opts.on_close)
    end
  end

  win_closed_id = vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      win_closed_id = nil
      if not closed then
        closed = true
        remove_handle(handle, tab)
        util.safe_delete_buf(buf)
        if type(opts.on_close) == "function" then
          pcall(opts.on_close)
        end
      end
    end,
  })

  track_handle(handle, tab)
  return handle
end

---@param opts? PideFloatOpts
---@return table handle
function M.open_anchored(opts)
  opts = vim.tbl_extend("force", { relative = "cursor", row = 1, col = 0 }, opts or {})
  return M.open(opts)
end

---@class PidePickerItem
---@field label string
---@field header? boolean
---@field key? string

---@class PidePickerOpts
---@field title? string
---@field footer? string
---@field items PidePickerItem[]
---@field width? integer
---@field on_select fun(item: table)
---@field on_cancel? fun()

local RESERVED_PICKER_KEYS = {
  j = true,
  k = true,
  q = true,
  ["<CR>"] = true,
  ["<Esc>"] = true,
  ["<Down>"] = true,
  ["<Up>"] = true,
}

---@param opts PidePickerOpts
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
    list.move_cursor(handle.win, selectable, delta)
  end

  local function select_item(item)
    if not handle.is_open() or not item or item.header then
      return
    end
    handle.close({ restore_focus = true })
    if type(opts.on_select) == "function" then
      opts.on_select(item)
    end
  end

  local function confirm()
    if not handle.is_open() then
      return
    end
    local row = vim.api.nvim_win_get_cursor(handle.win)[1]
    select_item(items[row])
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

  for _, item in ipairs(items) do
    if
      not item.header
      and type(item.key) == "string"
      and item.key ~= ""
      and not RESERVED_PICKER_KEYS[item.key]
    then
      vim.keymap.set("n", item.key, function()
        select_item(item)
      end, map_opts)
    end
  end

  handle.confirm = confirm
  handle.move = move_selection
  return handle
end

---@class PideInputOpts
---@field title? string
---@field footer? string
---@field relative? "editor"|"cursor"|"win"
---@field initial? string
---@field width? integer
---@field height? integer
---@field allow_empty? boolean
---@field on_submit fun(text: string)
---@field on_cancel? fun()

-- Unconditional stopinsert clears both active Insert mode and pending startinsert! / niI state.
function M.leave_insert()
  vim.cmd("stopinsert")
end

---@param opts PideInputOpts
---@return table handle
function M.open_input(opts)
  local initial = opts.initial and vim.split(opts.initial, "\n", { plain = true }) or { "" }

  local open_fn = (opts.relative == nil or opts.relative == "cursor" or opts.relative == "win")
      and M.open_anchored
    or M.open
  local handle = open_fn({
    relative = opts.relative or "cursor",
    lines = initial,
    width = opts.width or 56,
    height = opts.height or 3,
    title = opts.title,
    footer = opts.footer or "Enter send · Esc cancel",
    focus = true,
    modifiable = true,
    on_close = M.leave_insert,
  })

  local function submit()
    if not handle.is_open() then
      return
    end
    local lines = vim.api.nvim_buf_get_lines(handle.buf, 0, -1, false)
    local text = vim.trim(table.concat(lines, "\n"))
    M.leave_insert()
    handle.close({ restore_focus = true })
    if (text ~= "" or opts.allow_empty == true) and type(opts.on_submit) == "function" then
      opts.on_submit(text)
    end
  end

  local function cancel()
    M.leave_insert()
    handle.close({ restore_focus = true })
    if type(opts.on_cancel) == "function" then
      opts.on_cancel()
    end
  end

  local map_opts = { buffer = handle.buf, silent = true, nowait = true }
  -- Never bind Normal `q` on input floats so typing text cannot accidentally cancel/leak.
  vim.keymap.set({ "n", "i" }, "<CR>", submit, map_opts)
  vim.keymap.set({ "n", "i" }, "<Esc>", cancel, map_opts)

  -- Start in Insert mode so typing immediately after opening enters text cleanly.
  vim.cmd("startinsert!")
  handle.submit = submit
  handle.cancel = cancel
  return handle
end

---@param opts? { restore_focus?: boolean }
function M.close_all(opts)
  local handles = vim.list_slice(active_handles)
  for _, h in ipairs(handles) do
    h.close(opts)
  end
end

---@param tabpage? integer
---@return table[]
function M.active_floats(tabpage)
  local source = tabpage ~= nil and (handles_by_tab[tabpage] or {}) or active_handles
  local out = {}
  for _, h in ipairs(source) do
    if h.is_open() then
      table.insert(out, h)
    end
  end
  return out
end

function M.reset()
  listener_disposables.dispose()
  listeners_bound = false
  M.close_all({ restore_focus = false })
  active_handles = {}
  handles_by_tab = {}
end

return M
