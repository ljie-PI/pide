--- Shared dock panel: scratch buffer creation, buffer-local key binding, and
--- the spec-driven open/close/toggle lifecycle used by nav, queue shelf and the
--- comments dock.
local util = require("pide.util")

local M = {}

local states = {}
local SPECS = {}
local toggle_emitter = util.new_emitter()

---@class PideScratchBufOpts
---@field name? string
---@field reuse? boolean -- reuse an existing valid buffer with the same name
---                       -- (reusing in place never closes a winfixbuf window showing it)
---@field listed? boolean -- default false
---@field bufhidden? string -- default "wipe"
---@field modifiable? boolean -- default false
---@field filetype? string
---@field lines? string[] -- initial content, written before the final modifiable flag
---@field reset_modified? boolean -- clear the modified flag after writing lines

---@param opts? PideScratchBufOpts
---@return integer buf
function M.create_scratch_buf(opts)
  opts = opts or {}
  local buf
  if opts.name and opts.reuse then
    local existing = vim.fn.bufnr("^" .. vim.fn.escape(opts.name, "\\.*[]^$~") .. "$")
    if existing ~= -1 and vim.api.nvim_buf_is_valid(existing) then
      buf = existing
    end
  end
  if not buf then
    buf = vim.api.nvim_create_buf(opts.listed == true, true)
    if opts.name then
      pcall(vim.api.nvim_buf_set_name, buf, opts.name)
    end
  end
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = opts.bufhidden or "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].buflisted = opts.listed == true
  if opts.filetype then
    vim.bo[buf].filetype = opts.filetype
  end
  if opts.lines then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, opts.lines)
  end
  vim.bo[buf].modifiable = opts.modifiable == true
  if opts.reset_modified then
    vim.bo[buf].modified = false
  end
  return buf
end

---@class PideBufKey
---@field [1] string lhs
---@field [2] fun() handler
---@field desc? string
---@field mode? string|string[]

---@param buf integer
---@param keys PideBufKey[]
function M.bind_buf_keys(buf, keys)
  for _, key in ipairs(keys) do
    vim.keymap.set(key.mode or "n", key[1], key[2], {
      buffer = buf,
      silent = true,
      nowait = true,
      desc = key.desc,
    })
  end
end

---@param win integer
---@return table
function M.capture_win_opts(win)
  return {
    winbar = vim.wo[win].winbar,
    number = vim.wo[win].number,
    relativenumber = vim.wo[win].relativenumber,
    cursorline = vim.wo[win].cursorline,
    wrap = vim.wo[win].wrap,
    foldmethod = vim.wo[win].foldmethod,
    foldenable = vim.wo[win].foldenable,
    winfixbuf = vim.wo[win].winfixbuf,
    winfixheight = vim.wo[win].winfixheight,
    winfixwidth = vim.wo[win].winfixwidth,
  }
end

---@param win integer
---@param opts table|nil
function M.restore_win_opts(win, opts)
  if not opts or not vim.api.nvim_win_is_valid(win) then
    return
  end
  vim.wo[win].winfixbuf = false
  vim.wo[win].winfixheight = opts.winfixheight
  vim.wo[win].winfixwidth = opts.winfixwidth
  vim.wo[win].winbar = opts.winbar
  vim.wo[win].number = opts.number
  vim.wo[win].relativenumber = opts.relativenumber
  vim.wo[win].cursorline = opts.cursorline
  vim.wo[win].wrap = opts.wrap
  vim.wo[win].foldmethod = opts.foldmethod
  vim.wo[win].foldenable = opts.foldenable
  vim.wo[win].winfixbuf = opts.winfixbuf
end

---@class PideDockSpec
---@field name fun(tab: integer): string
---@field split_cmd string
---@field fix_dim? "winfixwidth"|"winfixheight"
---@field winbar string
---@field cursorline? boolean -- default true
---@field signcolumn? string
---@field bufhidden? string -- default "hide"
---@field refresh_winbars? fun(tab: integer)
---@class PideDockCreateArgs
---@field tab integer
---@field win integer
---@field buf integer
---@field origin_win integer
---@field prev? table

---@field render fun(st: table)
---@field move fun(st: table, delta: integer) -- j/k row movement
---@field create_state? fun(args: PideDockCreateArgs): table
---@field bind? fun(st: table, tab: integer)

function M.register(kind, spec)
  SPECS[kind] = spec
end

local function spec_for(kind)
  local spec = SPECS[kind]
  if not spec then
    error("pide.ui.panel: unregistered dock kind: " .. tostring(kind))
  end
  return spec
end

---@param kind string
---@return table<integer, table> # tab -> state（已关闭条目仍在，st.win 判活）
function M.tab_states(kind)
  return states[kind] or {}
end

function M.current(kind, tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local st = (states[kind] or {})[tab]
  if st and util.is_valid_win_in_tab(st.win, tab) then
    return st
  end
  return nil
end

---@param kind string
---@param opts? { tab?: integer, restore_focus?: boolean }
---@return boolean
function M.close(kind, opts)
  opts = opts or {}
  local tab = opts.tab or vim.api.nvim_get_current_tabpage()
  local st = (states[kind] or {})[tab]
  if not st then
    return false
  end
  local origin = st.origin_win
  local was_open = st.win and util.is_valid_win_in_tab(st.win, tab)
  if was_open and #vim.api.nvim_tabpage_list_wins(tab) > 1 then
    pcall(vim.api.nvim_win_close, st.win, true)
  end
  st.win = nil
  if opts.restore_focus ~= false and origin and util.is_valid_win_in_tab(origin, tab) then
    pcall(vim.api.nvim_set_current_win, origin)
  end
  if spec_for(kind).refresh_winbars then
    spec_for(kind).refresh_winbars(tab)
  end
  if was_open then
    toggle_emitter.emit({ kind = kind, open = false, tab = tab })
  end
  return true
end

function M.open(kind)
  local spec = spec_for(kind)
  local tab = vim.api.nvim_get_current_tabpage()
  local st = M.current(kind, tab)
  if st then
    spec.render(st)
    vim.api.nvim_set_current_win(st.win)
    return st
  end

  local prev = (states[kind] or {})[tab]
  local origin_win = vim.api.nvim_get_current_win()
  local buf = M.create_scratch_buf({
    name = spec.name(tab),
    reuse = true,
    bufhidden = spec.bufhidden,
    modifiable = false,
  })
  vim.cmd(spec.split_cmd)
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, buf)
  vim.w[win].pide_panel = true
  vim.wo[win].winfixbuf = true
  if spec.fix_dim then
    vim.wo[win][spec.fix_dim] = true
  end
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].cursorline = spec.cursorline ~= false
  vim.wo[win].wrap = false
  if spec.signcolumn then
    vim.wo[win].signcolumn = spec.signcolumn
  end
  vim.wo[win].winbar = spec.winbar

  local create_args = { tab = tab, win = win, buf = buf, origin_win = origin_win, prev = prev }
  st = spec.create_state and spec.create_state(create_args)
    or { tab = tab, win = win, buf = buf, origin_win = origin_win }
  states[kind] = states[kind] or {}
  states[kind][tab] = st
  spec.render(st)

  M.bind_buf_keys(buf, {
    {
      "j",
      function()
        spec.move(st, 1)
      end,
    },
    {
      "k",
      function()
        spec.move(st, -1)
      end,
    },
    {
      "q",
      function()
        M.close(kind, { restore_focus = true })
      end,
    },
    {
      "<Esc>",
      function()
        M.close(kind, { restore_focus = true })
      end,
    },
  })
  if spec.bind then
    spec.bind(st, tab)
  end

  if spec.refresh_winbars then
    spec.refresh_winbars(tab)
  end
  toggle_emitter.emit({ kind = kind, open = true, tab = tab })
  return st
end

function M.toggle(kind)
  if M.current(kind) then
    M.close(kind, { restore_focus = true })
    return nil
  end
  return M.open(kind)
end

---@param kind string
---@param fn fun(ev: { kind: string, open: boolean, tab: integer })
---@return fun() unsubscribe
function M.on_toggle(kind, fn)
  return toggle_emitter.on(function(ev)
    if ev.kind == kind then
      fn(ev)
    end
  end)
end

function M.reset(kind)
  for tab, st in pairs(states[kind] or {}) do
    M.close(kind, { tab = tab, restore_focus = false })
    util.safe_delete_buf(st.buf)
  end
  states[kind] = {}
end

return M
