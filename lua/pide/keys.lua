--- Strict `<leader>a` 13-entry (12 with merged s/S) key boundary and no-timeout guide.
local menus = require("pide.menus")
local ui = require("pide.ui")
local util = require("pide.util")

local M = {}

local function open_selection(steer)
  return function(ctx)
    ui.open_selection_ask({
      steer = steer,
      origin_win = ctx.origin_win,
      buf = ctx.buf,
      start_line = ctx.start_line,
      end_line = ctx.end_line,
    })
  end
end

M.LEADER_ITEMS = {
  {
    key = "a",
    label = "Open / switch active Thread",
    run = function(ctx)
      menus.open_thread_interactive(ctx)
    end,
  },
  {
    key = "c",
    label = "Add / inspect Comment",
    run = function(ctx)
      require("pide.comments").open_at_cursor(ctx)
    end,
  },
  { key = "s", label = "Selection quick-ask (Follow-up)", run = open_selection(false) },
  { key = "S", label = "Selection quick-ask (Steer)", run = open_selection(true) },
  {
    key = "d",
    label = "Open Diff review (:PideReview)",
    run = function()
      require("pide.review").open()
    end,
  },
  {
    key = "r",
    label = "Open Reviewer launcher (:PideReviewRun)",
    run = function()
      require("pide.review").open_reviewer_launcher()
    end,
  },
  {
    key = "R",
    label = "Toggle Comment Dock",
    run = function()
      require("pide.comments").toggle_dock()
    end,
  },
  {
    key = "L",
    label = "Toggle Left Thread Nav",
    run = function()
      ui.toggle_nav()
    end,
  },
  {
    key = "q",
    label = "Toggle Shelf (Queue / Background)",
    run = function()
      ui.toggle_queue_shelf()
    end,
  },
  {
    key = "t",
    label = "Toggle Thread Tree",
    run = function()
      ui.toggle_thread_tree()
    end,
  },
  {
    key = "m",
    label = "Handoff Merge",
    run = function()
      require("pide.merge").open_wizard()
    end,
  },
  {
    key = "M",
    label = "Model & Thinking picker",
    run = function()
      menus.open_model_picker()
    end,
  },
  {
    key = "p",
    label = "Open Plan doc for review",
    run = function()
      ui.open_plan_review()
    end,
  },
}

local VALID_KEYS = {}
for _, item in ipairs(M.LEADER_ITEMS) do
  VALID_KEYS[item.key] = item
end

local GUIDE_KEY_NS = vim.api.nvim_create_namespace("pide_leader_guide")

local GUIDE_DISMISS_KEYS = {
  "<Esc>",
  "<CR>",
  "<Tab>",
  "<S-Tab>",
  "<BS>",
  "<Space>",
  "<Del>",
  "<Insert>",
  "<Help>",
  "<Down>",
  "<Up>",
  "<Left>",
  "<Right>",
  "<PageUp>",
  "<PageDown>",
  "<Home>",
  "<End>",
  "<C-^>",
  "<C-]>",
  "<C-\\>",
}
for code = string.byte("a"), string.byte("z") do
  table.insert(GUIDE_DISMISS_KEYS, "<C-" .. string.char(code) .. ">")
end
for fn_idx = 1, 12 do
  table.insert(GUIDE_DISMISS_KEYS, "<F" .. tostring(fn_idx) .. ">")
end
for code = 33, 126 do
  local ch = string.char(code)
  if not VALID_KEYS[ch] then
    local lhs = ch == "<" and "<lt>" or (ch == "|" and "<Bar>" or ch)
    table.insert(GUIDE_DISMISS_KEYS, lhs)
  end
end

local armed_state = nil
local custom_actions = {}
local bound_prefix = nil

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

local function disarm_key_listener()
  vim.on_key(nil, GUIDE_KEY_NS)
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

---@param opts? { restore_focus?: boolean }
function M.reset_leader_seq(opts)
  opts = opts or {}
  disarm_key_listener()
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

  local entry = VALID_KEYS[key]
  if not entry then
    return false
  end

  local custom = custom_actions[key]
  if type(custom) == "function" then
    custom(ctx)
  else
    entry.run(ctx)
  end
  return true
end

---@param opts? { start_line?: integer, end_line?: integer, visual?: boolean }
---@return table handle
function M.arm_leader_seq(opts)
  opts = opts or {}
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
  local width = 46
  local height = #lines
  local row = math.max(1, vim.o.lines - height - 4)
  local col = math.max(0, vim.o.columns - width - 3)

  -- Never attach an auto-dismiss timer; closes only on key, Esc, WinLeave, or tab switch.
  local handle
  handle = ui.floats.open({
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
      disarm_key_listener()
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
  -- Consume all unmatched printable/control/nav/F-keys on guide_buf so operators, cmdline,
  -- jumps (<C-o>/<C-]>), <F1> help, or edit keys never leak or raise E21/E1513.
  for _, lhs in ipairs(GUIDE_DISMISS_KEYS) do
    vim.keymap.set("n", lhs, dismiss, map_opts)
  end

  vim.api.nvim_create_autocmd("WinLeave", {
    buffer = handle.buf,
    once = true,
    callback = function()
      if armed_state and armed_state.handle == handle then
        M.reset_leader_seq({ restore_focus = false })
      end
    end,
  })

  -- Catch any exotic function/modifier keys not listed above.
  vim.on_key(function(key)
    if not armed_state or armed_state.handle ~= handle then
      return
    end
    if vim.api.nvim_get_current_win() ~= handle.win then
      return
    end
    local trans = vim.fn.keytrans(key)
    if trans == "" or vim.startswith(trans, "<t_") or trans == "<Ignore>" or VALID_KEYS[trans] then
      return
    end
    disarm_key_listener()
    vim.schedule(function()
      if armed_state and armed_state.handle == handle then
        M.reset_leader_seq({ restore_focus = true })
      end
    end)
  end, GUIDE_KEY_NS)

  return handle
end

---@param opts? { prefix?: string }
function M.setup(opts)
  opts = opts or {}
  local prefix = opts.prefix
  if prefix == nil then
    prefix = "<leader>a"
  elseif type(prefix) ~= "string" or prefix == "" then
    util.notify(
      "Invalid leader prefix (" .. tostring(prefix) .. "), falling back to <leader>a",
      vim.log.levels.WARN
    )
    prefix = "<leader>a"
  end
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
  if bound_prefix then
    pcall(vim.keymap.del, { "n", "x" }, bound_prefix)
    bound_prefix = nil
  end
  custom_actions = {}
end

return M
