--- Strict `<leader>a` 9-entry key boundary and no-timeout which-key guide state machine.
local floats = require("pide.floats")
local nav = require("pide.nav")
local selection_ask = require("pide.selection_ask")
local tabline = require("pide.tabline")
local util = require("pide.util")

local M = {}

M.LEADER_ITEMS = {
  { key = "a", label = "Open / switch active Thread" },
  { key = "c", label = "Add / inspect Comment" },
  { key = "s", label = "Selection quick-ask (Follow-up)" },
  { key = "S", label = "Selection quick-ask (Steer)" },
  { key = "r", label = "Toggle Comment Dock" },
  { key = "l", label = "Toggle Left Thread Nav" },
  { key = "q", label = "Toggle Queue Shelf" },
  { key = "t", label = "Toggle Thread Tree" },
  { key = "m", label = "Handoff Merge" },
  { key = "M", label = "Model & Thinking picker" },
}

local VALID_KEYS = {}
for _, item in ipairs(M.LEADER_ITEMS) do
  VALID_KEYS[item.key] = item
end

local armed_state = nil
local custom_actions = {}
local bound_prefix = nil
local tab_switch_unsub = nil

local function capture_visual_range()
  local mode = vim.fn.mode()
  local is_visual = mode == "v" or mode == "V" or mode == "\22"
  if not is_visual then
    local row = vim.api.nvim_win_get_cursor(0)[1]
    return row, row, false
  end
  local start_line = vim.fn.line("v")
  local end_line = vim.fn.line(".")
  if start_line > end_line then
    start_line, end_line = end_line, start_line
  end
  vim.cmd("normal! \27")
  return start_line, end_line, true
end

local function build_guide_lines()
  local lines = {}
  for _, item in ipairs(M.LEADER_ITEMS) do
    table.insert(lines, string.format(" %s  %s", item.key, item.label))
  end
  return lines
end

local function ensure_tab_hook()
  if not tab_switch_unsub then
    tab_switch_unsub = tabline.on_before_switch(function()
      M.reset_leader_seq({ restore_focus = false })
    end)
  end
end

---@param key string
---@param fn fun(ctx: table)
function M.register_action(key, fn)
  custom_actions[key] = fn
end

---@return boolean
function M.is_armed()
  return armed_state ~= nil and armed_state.handle ~= nil and armed_state.handle.is_open()
end

---@return table|nil
function M.current_guide()
  return M.is_armed() and armed_state.handle or nil
end

---@param opts? { restore_focus?: boolean }
function M.reset_leader_seq(opts)
  opts = opts or {}
  local st = armed_state
  armed_state = nil
  if st and st.handle then
    st.handle.close({ restore_focus = opts.restore_focus ~= false })
  end
end

---@param key string
---@return boolean
function M.dispatch_key(key)
  local st = armed_state
  local ctx = st
      and {
        origin_win = st.origin_win,
        buf = st.origin_buf,
        start_line = st.start_line,
        end_line = st.end_line,
        visual = st.visual,
      }
    or {
      origin_win = vim.api.nvim_get_current_win(),
      buf = vim.api.nvim_get_current_buf(),
      start_line = vim.api.nvim_win_get_cursor(0)[1],
      end_line = vim.api.nvim_win_get_cursor(0)[1],
      visual = false,
    }

  M.reset_leader_seq({ restore_focus = true })

  if not VALID_KEYS[key] then
    return false
  end

  local custom = custom_actions[key]
  if type(custom) == "function" then
    custom(ctx)
    return true
  end

  if key == "a" then
    tabline.open_thread()
  elseif key == "s" then
    selection_ask.open({
      steer = false,
      origin_win = ctx.origin_win,
      buf = ctx.buf,
      start_line = ctx.start_line,
      end_line = ctx.end_line,
    })
  elseif key == "S" then
    selection_ask.open({
      steer = true,
      origin_win = ctx.origin_win,
      buf = ctx.buf,
      start_line = ctx.start_line,
      end_line = ctx.end_line,
    })
  elseif key == "l" then
    nav.toggle_nav()
  elseif key == "q" then
    nav.toggle_queue_shelf()
  elseif key == "M" then
    floats.open_model_picker()
  else
    util.notify(
      "pide: <leader>a" .. key .. " not wired yet (" .. VALID_KEYS[key].label .. ")",
      vim.log.levels.INFO
    )
  end
  return true
end

---@param opts? { start_line?: integer, end_line?: integer, visual?: boolean }
---@return table handle
function M.arm_leader_seq(opts)
  opts = opts or {}
  ensure_tab_hook()
  M.reset_leader_seq({ restore_focus = true })

  local origin_win = vim.api.nvim_get_current_win()
  local origin_buf = vim.api.nvim_get_current_buf()
  local start_line, end_line, is_visual
  if opts.start_line then
    start_line = opts.start_line
    end_line = opts.end_line or opts.start_line
    is_visual = opts.visual == true
  else
    start_line, end_line, is_visual = capture_visual_range()
  end

  local lines = build_guide_lines()
  local width = 40
  local height = #lines
  local row = math.max(1, vim.o.lines - height - 4)
  local col = math.max(0, vim.o.columns - width - 3)

  -- Never attach an auto-dismiss timer; closes only on key, Esc, or tab switch.
  local handle
  handle = floats.open({
    relative = "editor",
    lines = lines,
    width = width,
    height = height,
    row = row,
    col = col,
    title = "<leader>a · Pide",
    footer = "Press key · Esc cancel (no timeout)",
    focus = true,
    modifiable = false,
    on_close = function()
      if armed_state and armed_state.handle == handle then
        armed_state = nil
      end
    end,
  })

  armed_state = {
    handle = handle,
    origin_win = origin_win,
    origin_buf = origin_buf,
    start_line = start_line,
    end_line = end_line,
    visual = is_visual,
  }

  local map_opts = { buffer = handle.buf, silent = true, nowait = true }
  for _, item in ipairs(M.LEADER_ITEMS) do
    local k = item.key
    vim.keymap.set("n", k, function()
      M.dispatch_key(k)
    end, map_opts)
  end

  local function dismiss()
    M.reset_leader_seq({ restore_focus = true })
  end
  for _, special in ipairs({ "<Esc>", "<C-c>", "<CR>", "<Tab>", "<BS>", "<Space>" }) do
    vim.keymap.set("n", special, dismiss, map_opts)
  end
  for code = 33, 126 do
    local ch = string.char(code)
    if not VALID_KEYS[ch] then
      local lhs = ch == "<" and "<lt>" or ch
      pcall(vim.keymap.set, "n", lhs, dismiss, map_opts)
    end
  end

  return handle
end

---@param opts? { prefix?: string }
function M.setup(opts)
  opts = opts or {}
  local prefix = opts.prefix or "<leader>a"
  if bound_prefix and bound_prefix ~= prefix then
    pcall(vim.keymap.del, { "n", "x" }, bound_prefix)
  end
  bound_prefix = prefix
  -- Register ONLY the <leader>a prefix; never override native c/C/r/gd/gt/gT/gq/gw/<C-w>.
  vim.keymap.set({ "n", "x" }, prefix, function()
    M.arm_leader_seq()
  end, { silent = true, nowait = true, desc = "Pide action guide (<leader>a)" })
end

function M.reset()
  M.reset_leader_seq({ restore_focus = false })
  if tab_switch_unsub then
    tab_switch_unsub()
    tab_switch_unsub = nil
  end
  if bound_prefix then
    pcall(vim.keymap.del, { "n", "x" }, bound_prefix)
    bound_prefix = nil
  end
  custom_actions = {}
end

return M
