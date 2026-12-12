--- Private `:PideReview` session state, pure layout planner, winbar formatting, and rendering.
local comments = require("pide.comments")
local review_diff = require("pide.review.diff")
local review_refs = require("pide.review.refs")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

M.NARROW_THRESHOLD = 78

local DEFAULT_HANDLERS = {
  module = "pide.review",
  toggle_side = "_toggle_side",
  next_file = "_next_file",
  prev_file = "_prev_file",
  close = "_close",
}

local columns_override = nil

---@type table<PideReviewSession, table>
local states = setmetatable({}, { __mode = "k" })

---@class PideReviewSession
local Session = {}
Session.__index = Session

---@class PideReviewClickHandlers
---@field module? string
---@field toggle_side? string
---@field next_file? string
---@field prev_file? string
---@field close? string

---@class PideReviewWinbarOpts
---@field mode "wide"|"narrow"
---@field side "base"|"modified"
---@field file string
---@field status? string
---@field idx integer
---@field total integer
---@field base_ref string
---@field head_ref? string|nil
---@field width? integer
---@field handlers? PideReviewClickHandlers

---@class PideReviewLayoutPlanOpts
---@field columns integer
---@field nav_open? boolean
---@field nav_width? integer
---@field dock_open? boolean
---@field dock_width? integer
---@field extra_side_cols? integer
---@field total_columns? integer

---@class PideReviewLayoutPlan
---@field mode "wide"|"narrow"
---@field available_width integer
---@field close_nav boolean

---@class PideReviewRenderOpts
---@field focus_side? "base"|"modified"
---@field line? integer
---@field col? integer
---@field preserve_panel_focus? boolean
---@field preserve_focus? boolean

---@class PideReviewReopenOpts
---@field file? string
---@field side? "base"|"modified"
---@field line? integer
---@field base_ref? string
---@field scope? PideResolvedReviewScope
---@field diff_tab_id? string

---@class PideReviewSuspendedState
---@field ws_id string
---@field file string|nil
---@field side "base"|"modified"
---@field line integer
---@field col integer

---@class PideReviewFrameSnapshot
---@field ws_id? string
---@field active_tab_idx? integer
---@field bufnr? integer

---@class PideReviewFrame
---@field win integer
---@field buf integer
---@field snapshot? PideReviewFrameSnapshot

---@class PideReviewSnapshot
---@field tab integer
---@field ws_id string
---@field base_ref string
---@field head_ref string|nil
---@field scope PideResolvedReviewScope|nil
---@field files PideReviewFileEntry[]
---@field file_idx integer
---@field narrow_side "base"|"modified"
---@field layout "wide"|"narrow"|nil
---@field primary_win integer|nil
---@field base_win integer|nil
---@field mod_win integer|nil
---@field base_buf integer|nil
---@field mod_buf integer|nil
---@field suspended boolean
---@field needs_refresh boolean

---@class PideReviewSessionOpts
---@field tab integer
---@field ws_id string
---@field base_ref string
---@field head_ref? string|nil
---@field scope? PideResolvedReviewScope
---@field files PideReviewFileEntry[]
---@field file_idx? integer
---@field requested_rel? string
---@field pin_base_ref? string
---@field narrow_side? "base"|"modified"
---@field primary_win integer
---@field frame PideReviewFrame
---@field pre_dock_open? boolean
---@field bind_readonly_keys? fun(buf: integer)

---@param cols integer|nil
function M.set_columns_override(cols)
  columns_override = cols
end

---@param opts PideReviewWinbarOpts
---@return string
function M.format_winbar(opts)
  local h = opts.handlers or DEFAULT_HANDLERS
  local mod = h.module or DEFAULT_HANDLERS.module
  local short_sha = tostring(opts.base_ref or ""):sub(1, 7)
  local mod_label = (type(opts.head_ref) == "string" and opts.head_ref ~= "")
      and string.format("Modified (%s)", tostring(opts.head_ref):sub(1, 7))
    or "Modified"
  local side_label = opts.side == "base" and string.format("Base (%s)", short_sha) or mod_label
  local idx_tag = string.format("[%d/%d]", opts.idx, opts.total)
  local status_tag = (type(opts.status) == "string" and opts.status ~= "")
      and string.format("[%s] ", opts.status)
    or ""

  local nav_right = util.click_seg(mod, h.prev_file or DEFAULT_HANDLERS.prev_file, 0, " < ")
    .. util.click_seg(mod, h.next_file or DEFAULT_HANDLERS.next_file, 0, " > ")
    .. util.click_seg(mod, h.close or DEFAULT_HANDLERS.close, 0, " × ")

  local reserved = (opts.mode == "narrow" and 48 or 46) + #status_tag
  local max_name = math.max(10, (opts.width or 80) - reserved)
  local display_file = util.escape_statusline(util.truncate_display_width(opts.file, max_name))

  if opts.mode == "narrow" then
    local toggle_seg =
      util.click_seg(mod, h.toggle_side or DEFAULT_HANDLERS.toggle_side, 0, " Base ⇄ Modified ")
    return string.format(
      " %s %s%s · %s · %s%%=%s",
      idx_tag,
      util.escape_statusline(status_tag),
      display_file,
      util.escape_statusline(side_label),
      toggle_seg,
      nav_right
    )
  end

  local hint = opts.side == "base" and " · ]f/[f · q exit" or ""
  return string.format(
    " %s %s%s · %s%s%%=%s",
    idx_tag,
    util.escape_statusline(status_tag),
    display_file,
    util.escape_statusline(side_label),
    hint,
    nav_right
  )
end

local function panel_cols(open, width)
  local w = math.max(0, tonumber(width) or 0)
  return (open and w > 0) and (w + 1) or 0
end

---@param opts PideReviewLayoutPlanOpts
---@return PideReviewLayoutPlan
function M.plan_layout(opts)
  opts = opts or {}
  local total_cols = math.max(0, tonumber(opts.columns) or 0)
  local nav_open = opts.nav_open == true
  local dock_open = opts.dock_open == true
  local nav_cols = panel_cols(nav_open, opts.nav_width)
  local dock_cols = panel_cols(dock_open, opts.dock_width)
  local extra_cols = math.max(0, tonumber(opts.extra_side_cols) or 0)

  local available = math.max(0, total_cols - nav_cols - dock_cols - extra_cols)
  local mode = available < M.NARROW_THRESHOLD and "narrow" or "wide"
  local close_nav = false

  local narrow_cols = tonumber(opts.total_columns)
    or (1 + (nav_open and 1 or 0) + (dock_open and 1 or 0))
  -- Wide layout reserves the 3-column budget for `Base | Modified | Comment Dock`,
  -- so Left Nav closes whenever wide is selected or total columns exceed 3.
  if nav_open and (mode == "wide" or narrow_cols > 3) then
    close_nav = true
    available = math.max(0, total_cols - dock_cols - extra_cols)
    mode = available < M.NARROW_THRESHOLD and "narrow" or "wide"
  end

  return {
    mode = mode,
    available_width = available,
    close_nav = close_nav,
  }
end

local function buf_list(set_tbl)
  local out = {}
  for buf in pairs(set_tbl or {}) do
    table.insert(out, buf)
  end
  return out
end

local function find_file_index(files, target_path)
  if type(target_path) ~= "string" or target_path == "" then
    return nil
  end
  for idx, entry in ipairs(files) do
    if entry.path == target_path then
      return idx
    end
  end
  return nil
end

local function collect_code_wins(tab, st)
  local code_wins = {}
  if st then
    for _, win in ipairs({ st.primary_win, st.base_win, st.mod_win }) do
      if util.is_valid_win_in_tab(win, tab) then
        code_wins[win] = true
      end
    end
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if not util.is_floating_win(win) and vim.w[win].pide_review_win == true then
      code_wins[win] = true
    end
  end
  if next(code_wins) ~= nil then
    return code_wins
  end

  local cur = vim.api.nvim_get_current_win()
  if
    util.is_valid_win_in_tab(cur, tab)
    and not util.is_floating_win(cur)
    and vim.w[cur].pide_panel ~= true
  then
    code_wins[cur] = true
    return code_wins
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if not util.is_floating_win(win) and vim.w[win].pide_panel ~= true then
      code_wins[win] = true
      return code_wins
    end
  end
  return code_wins
end

local function tree_contains_any(node, win_set)
  if type(node) ~= "table" then
    return false
  end
  if node[1] == "leaf" then
    return win_set[node[2]] == true
  end
  for _, child in ipairs(node[2] or {}) do
    if tree_contains_any(child, win_set) then
      return true
    end
  end
  return false
end

local function tree_contains_panel(node, uri_prefix)
  if type(node) ~= "table" then
    return false
  end
  if node[1] == "leaf" then
    local win = node[2]
    if not win or not vim.api.nvim_win_is_valid(win) or vim.w[win].pide_panel ~= true then
      return false
    end
    local buf = vim.api.nvim_win_get_buf(win)
    return vim.startswith(vim.api.nvim_buf_get_name(buf), uri_prefix)
  end
  for _, child in ipairs(node[2] or {}) do
    if tree_contains_panel(child, uri_prefix) then
      return true
    end
  end
  return false
end

local function branch_width(node)
  if type(node) ~= "table" then
    return 0
  end
  if node[1] == "leaf" then
    local win = node[2]
    return (win and vim.api.nvim_win_is_valid(win)) and vim.api.nvim_win_get_width(win) or 0
  end
  local children = node[2] or {}
  if node[1] == "col" then
    local widest = 0
    for _, child in ipairs(children) do
      widest = math.max(widest, branch_width(child))
    end
    return widest
  end
  if node[1] == "row" then
    local sum = 0
    for _, child in ipairs(children) do
      sum = sum + branch_width(child)
    end
    return sum + math.max(0, #children - 1)
  end
  return 0
end

local function count_layout_columns(node)
  if type(node) ~= "table" then
    return 0
  end
  if node[1] == "leaf" then
    return 1
  end
  local children = node[2] or {}
  if node[1] == "row" then
    local sum = 0
    for _, child in ipairs(children) do
      sum = sum + count_layout_columns(child)
    end
    return sum
  end
  if node[1] == "col" then
    local widest = 0
    for _, child in ipairs(children) do
      widest = math.max(widest, count_layout_columns(child))
    end
    return widest
  end
  return 0
end

local function collect_side_metrics(node, code_wins, nav_open)
  local metrics = {
    nav_open = false,
    nav_width = 0,
    dock_open = false,
    dock_width = 0,
    extra_side_cols = 0,
  }
  local function walk(n)
    if type(n) ~= "table" or n[1] == "leaf" then
      return
    end
    local children = n[2] or {}
    if n[1] == "col" then
      for _, child in ipairs(children) do
        if tree_contains_any(child, code_wins) then
          walk(child)
          return
        end
      end
      return
    end
    if n[1] == "row" then
      for _, child in ipairs(children) do
        if tree_contains_any(child, code_wins) then
          walk(child)
        else
          local w = branch_width(child)
          if nav_open and not metrics.nav_open and tree_contains_panel(child, "pide://nav") then
            metrics.nav_open = true
            metrics.nav_width = w
          elseif not metrics.dock_open and tree_contains_panel(child, "pide://comments") then
            metrics.dock_open = true
            metrics.dock_width = w
          else
            metrics.extra_side_cols = metrics.extra_side_cols + w + 1
          end
        end
      end
    end
  end
  walk(node)
  return metrics
end

---@param tabpage? integer
---@return integer
function M.column_count(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  if not vim.api.nvim_tabpage_is_valid(tab) then
    return 0
  end
  local layout = vim.fn.winlayout(vim.api.nvim_tabpage_get_number(tab))
  return count_layout_columns(layout)
end

local function measure_layout_inputs(tab, st)
  local total_cols = columns_override or vim.o.columns
  if not vim.api.nvim_tabpage_is_valid(tab) then
    return { columns = math.max(0, total_cols) }
  end
  local code_wins = collect_code_wins(tab, st)
  local layout = vim.fn.winlayout(vim.api.nvim_tabpage_get_number(tab))
  local nav_open = ui.is_nav_open(tab)
  local metrics = collect_side_metrics(layout, code_wins, nav_open)
  if nav_open and not metrics.nav_open then
    metrics.nav_open = true
  end
  return {
    columns = total_cols,
    nav_open = metrics.nav_open,
    nav_width = metrics.nav_width,
    dock_open = metrics.dock_open,
    dock_width = metrics.dock_width,
    extra_side_cols = metrics.extra_side_cols,
    total_columns = count_layout_columns(layout),
  }
end

---@param tabpage? integer
---@param session? PideReviewSession
---@return integer
function M.effective_code_width(tabpage, session)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local st = session and states[session] or nil
  local inputs = measure_layout_inputs(tab, st)
  local nav_cols = panel_cols(inputs.nav_open, inputs.nav_width)
  local dock_cols = panel_cols(inputs.dock_open, inputs.dock_width)
  return math.max(0, inputs.columns - nav_cols - dock_cols - (inputs.extra_side_cols or 0))
end

local function plan_for_session(st)
  local tab = st.tab
  local plan = M.plan_layout(measure_layout_inputs(tab, st))
  if plan.close_nav then
    local prev_sync = st.in_sync
    st.in_sync = true
    pcall(ui.close_nav, tab)
    st.in_sync = prev_sync
    plan = M.plan_layout(measure_layout_inputs(tab, st))
  end
  return plan
end

local function set_win_buf_safely(win, buf)
  if vim.wo[win].winfixbuf then
    vim.wo[win].winfixbuf = false
  end
  vim.api.nvim_win_set_buf(win, buf)
end

local function disable_diff_in_win(win, tab)
  if util.is_valid_win_in_tab(win, tab) then
    vim.api.nvim_win_call(win, function()
      pcall(vim.cmd, "diffoff")
    end)
  end
end

local function clear_review_win_tag(win, tab)
  if util.is_valid_win_in_tab(win, tab) then
    vim.w[win].pide_review_win = nil
  end
end

local function jump_win_cursor(win, buf, line, col)
  if not line or not vim.api.nvim_win_is_valid(win) or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local max_line = math.max(1, vim.api.nvim_buf_line_count(buf))
  local target_line = math.max(1, math.min(math.floor(line), max_line))
  local target_col = math.max(0, math.floor(tonumber(col) or 0))
  pcall(vim.api.nvim_win_set_cursor, win, { target_line, target_col })
end

local function clear_session_narrow_markers(st)
  review_diff.clear_narrow_diff_markers(buf_list(st.diff_marked_bufs))
  st.diff_marked_bufs = {}
end

local function untag_session_modified_bufs(st)
  review_diff.untag_modified_bufs(buf_list(st.tagged_mod_bufs))
  st.tagged_mod_bufs = {}
end

local function render_session_narrow_markers(st, ws)
  clear_session_narrow_markers(st)
  if st.layout ~= "narrow" then
    return
  end
  local entry = st.files[st.file_idx]
  if not entry then
    return
  end
  local target_buf = st.narrow_side == "base" and st.base_buf or st.mod_buf
  if not target_buf or not vim.api.nvim_buf_is_valid(target_buf) then
    return
  end
  local base_ref = st.file_base_refs[entry.path] or st.base_ref
  local base_data =
    review_refs.get_cached_blob_lines(st.base_cache, ws.root, base_ref, entry.path, true)
  local head_data =
    review_refs.get_cached_blob_lines(st.head_cache, ws.root, st.head_ref, entry.path)
  local marked = review_diff.render_narrow_diff_markers({
    ws = ws,
    path = entry.path,
    side = st.narrow_side,
    buf = target_buf,
    is_scratch = st.scratch_bufs[target_buf] == true,
    base_data = base_data,
    head_data = head_data,
  })
  if marked then
    st.diff_marked_bufs[target_buf] = true
  end
end

local function refresh_winbars(st)
  local entry = st.files[st.file_idx]
  if not entry then
    return
  end
  local tab = st.tab
  local base_ref = st.file_base_refs[entry.path] or st.base_ref

  if st.layout == "narrow" and util.is_valid_win_in_tab(st.primary_win, tab) then
    vim.wo[st.primary_win].winbar = M.format_winbar({
      mode = "narrow",
      side = st.narrow_side,
      file = entry.path,
      status = entry.status,
      idx = st.file_idx,
      total = #st.files,
      base_ref = base_ref,
      head_ref = st.head_ref,
      width = vim.api.nvim_win_get_width(st.primary_win),
    })
  elseif st.layout == "wide" then
    if util.is_valid_win_in_tab(st.base_win, tab) then
      vim.wo[st.base_win].winbar = M.format_winbar({
        mode = "wide",
        side = "base",
        file = entry.path,
        status = entry.status,
        idx = st.file_idx,
        total = #st.files,
        base_ref = base_ref,
        head_ref = st.head_ref,
        width = vim.api.nvim_win_get_width(st.base_win),
      })
    end
    if util.is_valid_win_in_tab(st.mod_win, tab) then
      vim.wo[st.mod_win].winbar = M.format_winbar({
        mode = "wide",
        side = "modified",
        file = entry.path,
        status = entry.status,
        idx = st.file_idx,
        total = #st.files,
        base_ref = base_ref,
        head_ref = st.head_ref,
        width = vim.api.nvim_win_get_width(st.mod_win),
      })
    end
  end
end

local function open_base_for_session(st, ws, entry, base_ref)
  local opened = review_diff.open_base_buf({
    tab = st.tab,
    ws = ws,
    path = entry.path,
    base_ref = base_ref,
    head_ref = st.head_ref,
    base_data = review_refs.get_cached_blob_lines(
      st.base_cache,
      ws.root,
      base_ref,
      entry.path,
      true
    ),
    bind_readonly_keys = st.bind_readonly_keys,
  })
  st.scratch_bufs[opened.buf] = true
  return opened.buf
end

local function open_modified_for_session(st, ws, entry, base_ref)
  local opened = review_diff.open_modified_buf({
    tab = st.tab,
    ws = ws,
    path = entry.path,
    base_ref = base_ref,
    head_ref = st.head_ref,
    head_data = review_refs.get_cached_blob_lines(st.head_cache, ws.root, st.head_ref, entry.path),
    bind_readonly_keys = st.bind_readonly_keys,
  })
  if opened.is_scratch then
    st.scratch_bufs[opened.buf] = true
  else
    st.tagged_mod_bufs[opened.buf] = true
  end
  return opened.buf, opened.is_scratch
end

local function apply_narrow_layout(st, ws, entry, base_ref, opts)
  local tab = st.tab
  local primary_win = st.primary_win

  disable_diff_in_win(st.base_win, tab)
  disable_diff_in_win(st.mod_win, tab)

  if
    st.base_win
    and st.base_win ~= primary_win
    and util.is_valid_win_in_tab(st.base_win, tab)
    and #vim.api.nvim_tabpage_list_wins(tab) > 1
  then
    clear_review_win_tag(st.base_win, tab)
    pcall(vim.api.nvim_win_close, st.base_win, true)
  end

  st.layout = "narrow"
  local side = opts.focus_side or st.narrow_side or "modified"
  st.narrow_side = side

  local target_buf, is_scratch
  if side == "base" then
    target_buf = open_base_for_session(st, ws, entry, base_ref)
    is_scratch = true
    st.base_buf = target_buf
    st.mod_buf = nil
    st.base_win = primary_win
    st.mod_win = nil
  else
    target_buf, is_scratch = open_modified_for_session(st, ws, entry, base_ref)
    st.mod_buf = target_buf
    st.base_buf = nil
    st.mod_win = primary_win
    st.base_win = nil
  end

  set_win_buf_safely(primary_win, target_buf)
  vim.w[primary_win].pide_review_win = true
  vim.wo[primary_win].winfixbuf = is_scratch
  vim.wo[primary_win].number = true

  render_session_narrow_markers(st, ws)
  refresh_winbars(st)
  return { win = primary_win, buf = target_buf }
end

local function apply_wide_layout(st, ws, entry, base_ref, opts)
  local tab = st.tab
  local primary_win = st.primary_win

  clear_session_narrow_markers(st)
  st.layout = "wide"
  disable_diff_in_win(st.base_win, tab)
  disable_diff_in_win(st.mod_win, tab)
  vim.o.diffopt = review_diff.ensure_diffopt(vim.o.diffopt)

  local mod_buf, mod_is_scratch = open_modified_for_session(st, ws, entry, base_ref)
  st.mod_buf = mod_buf
  st.mod_win = primary_win

  -- Swap `primary_win` to `mod_buf` before creating `base_buf` so switching from narrow Base
  -- (where `base_buf` has `bufhidden = "wipe"`) does not wipe the newly reused `base_buf`.
  set_win_buf_safely(primary_win, mod_buf)
  vim.w[primary_win].pide_review_win = true
  vim.wo[primary_win].winfixbuf = mod_is_scratch
  vim.wo[primary_win].number = true

  if
    not st.base_win
    or st.base_win == primary_win
    or not util.is_valid_win_in_tab(st.base_win, tab)
  then
    vim.api.nvim_set_current_win(primary_win)
    vim.cmd("leftabove vsplit")
    st.base_win = vim.api.nvim_get_current_win()
  end

  local base_buf = open_base_for_session(st, ws, entry, base_ref)
  st.base_buf = base_buf
  set_win_buf_safely(st.base_win, base_buf)
  vim.w[st.base_win].pide_review_win = true
  vim.wo[st.base_win].winfixbuf = true
  vim.wo[st.base_win].winfixwidth = false
  vim.wo[st.base_win].winfixheight = false
  vim.wo[st.base_win].number = true

  vim.api.nvim_win_call(st.base_win, function()
    vim.cmd("diffthis")
  end)
  vim.api.nvim_win_call(st.mod_win, function()
    vim.cmd("diffthis")
  end)
  pcall(vim.cmd, "diffupdate")

  refresh_winbars(st)

  local target_side = opts.focus_side or st.narrow_side or "modified"
  st.narrow_side = target_side
  local target_win = target_side == "base" and st.base_win or st.mod_win
  local target_buf = target_side == "base" and base_buf or mod_buf
  return { win = target_win, buf = target_buf }
end

local function finalize_focus_and_cursor(result, opts, keep_prev_focus, prev_win, tab)
  if opts.line then
    jump_win_cursor(result.win, result.buf, opts.line, opts.col)
  end
  if tab ~= vim.api.nvim_get_current_tabpage() then
    return
  end
  if not keep_prev_focus then
    vim.api.nvim_set_current_win(result.win)
  elseif util.is_valid_win_in_tab(prev_win, tab) then
    vim.api.nvim_set_current_win(prev_win)
  end
end

local function render_session(st, ws, opts, precomputed_plan)
  opts = opts or {}
  local tab = st.tab
  local entry = st.files[st.file_idx]
  if not entry then
    return nil
  end

  local prev_win = vim.api.nvim_get_current_win()
  local keep_prev_focus = (opts.preserve_focus == true and util.is_valid_win_in_tab(prev_win, tab))
    or (
      opts.preserve_panel_focus == true
      and util.is_valid_win_in_tab(prev_win, tab)
      and vim.w[prev_win].pide_panel == true
    )

  local plan = precomputed_plan or plan_for_session(st)
  local base_ref = st.file_base_refs[entry.path] or st.base_ref
  if not util.is_valid_win_in_tab(st.primary_win, tab) then
    return nil
  end

  st.in_sync = true
  local ok, result = pcall(function()
    local target = plan.mode == "narrow" and apply_narrow_layout(st, ws, entry, base_ref, opts)
      or apply_wide_layout(st, ws, entry, base_ref, opts)
    finalize_focus_and_cursor(target, opts, keep_prev_focus, prev_win, tab)
    return target
  end)
  st.in_sync = false

  if not ok then
    error(result)
  end
  return result
end

local function pin_current_base_ref(st, ws, base_ref)
  if not base_ref or not ws then
    return
  end
  local entry = st.files[st.file_idx]
  local resolved_sha = workspace.resolve_base_ref(ws.root, base_ref)
  if entry and resolved_sha then
    st.file_base_refs[entry.path] = resolved_sha
  end
end

local function target_overlaps_workspace(target, ws)
  if type(target) == "string" then
    local real_target = util.normalize_path(target)
    return util.is_normalized_path_within(ws.root, real_target)
      or util.is_normalized_path_within(real_target, ws.root)
  end
  if type(target) == "table" then
    for _, path in ipairs(target) do
      if type(path) == "string" and workspace.relative_path(ws.root, path) ~= nil then
        return true
      end
    end
  end
  return false
end

local function restore_dock_state(tab, want_open)
  if not vim.api.nvim_tabpage_is_valid(tab) then
    return
  end
  local focus_win = vim.api.nvim_get_current_win()
  local dock_open = comments.is_dock_open(tab)
  if want_open and not dock_open then
    comments.open_dock()
    if util.is_valid_win_in_tab(focus_win, tab) then
      pcall(vim.api.nvim_set_current_win, focus_win)
    end
  elseif not want_open and dock_open then
    comments.close_dock(tab, { restore_focus = false })
    if util.is_valid_win_in_tab(focus_win, tab) then
      pcall(vim.api.nvim_set_current_win, focus_win)
    end
  end
end

local function delete_scratch_bufs(st)
  for buf in pairs(st.scratch_bufs or {}) do
    util.safe_delete_buf(buf)
  end
  st.scratch_bufs = {}
end

local function reset_window_refs(st)
  st.base_win = nil
  st.mod_win = nil
  st.base_buf = nil
  st.mod_buf = nil
  st.layout = nil
end

local function count_other_main_wins(tab, excluded)
  local count = 0
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if not excluded[win] and not util.is_floating_win(win) and vim.w[win].pide_panel ~= true then
      count = count + 1
    end
  end
  return count
end

local function pick_fallback_buf(st)
  if
    st.mod_buf
    and vim.api.nvim_buf_is_valid(st.mod_buf)
    and not (st.scratch_bufs and st.scratch_bufs[st.mod_buf])
  then
    return st.mod_buf
  end
  local snap = st.frame and st.frame.snapshot or nil
  if snap and snap.bufnr and vim.api.nvim_buf_is_valid(snap.bufnr) then
    return snap.bufnr
  end
  return vim.api.nvim_create_buf(true, false)
end

local function teardown_windows(st, opts)
  opts = opts or {}
  if st.closed then
    return
  end
  local tab = st.tab
  local closing_win = opts.closing_win

  st.in_sync = true
  pcall(function()
    disable_diff_in_win(st.base_win, tab)
    disable_diff_in_win(st.mod_win, tab)
    clear_review_win_tag(st.base_win, tab)
    clear_review_win_tag(st.mod_win, tab)
    clear_review_win_tag(st.primary_win, tab)

    if closing_win then
      local other_win = (closing_win == st.base_win) and st.mod_win
        or ((closing_win == st.mod_win) and st.base_win or nil)
      if other_win and other_win ~= closing_win and util.is_valid_win_in_tab(other_win, tab) then
        vim.wo[other_win].winfixbuf = false
        vim.wo[other_win].winbar = ""
        local other_buf = vim.api.nvim_win_get_buf(other_win)
        if st.scratch_bufs and st.scratch_bufs[other_buf] then
          if count_other_main_wins(tab, { [closing_win] = true, [other_win] = true }) > 0 then
            pcall(vim.api.nvim_win_close, other_win, true)
          else
            set_win_buf_safely(other_win, pick_fallback_buf(st))
          end
        end
      end
    else
      if
        st.base_win
        and st.base_win ~= st.primary_win
        and util.is_valid_win_in_tab(st.base_win, tab)
        and #vim.api.nvim_tabpage_list_wins(tab) > 1
      then
        pcall(vim.api.nvim_win_close, st.base_win, true)
      end
      if util.is_valid_win_in_tab(st.primary_win, tab) then
        vim.wo[st.primary_win].winfixbuf = false
        vim.wo[st.primary_win].winbar = ""
        -- Swap primary_win off any review scratch buffer before deleting scratch_bufs so
        -- nvim_buf_delete never closes primary_win while a side dock is open.
        local cur_buf = vim.api.nvim_win_get_buf(st.primary_win)
        if
          st.scratch_bufs
          and st.scratch_bufs[cur_buf]
          and st.frame
          and st.frame.buf
          and vim.api.nvim_buf_is_valid(st.frame.buf)
        then
          pcall(vim.api.nvim_win_set_buf, st.primary_win, st.frame.buf)
        end
      end
    end

    clear_session_narrow_markers(st)
    untag_session_modified_bufs(st)
    delete_scratch_bufs(st)
    reset_window_refs(st)
  end)
  if not opts.suspend then
    st.closed = true
    st.primary_win = nil
  end
  st.in_sync = false
end

---@param opts PideReviewSessionOpts
---@return PideReviewSession
function M.new(opts)
  local self = setmetatable({}, Session)
  local files = opts.files or {}
  local st = {
    tab = opts.tab,
    ws_id = opts.ws_id,
    base_ref = opts.base_ref,
    head_ref = opts.head_ref,
    scope = opts.scope and vim.deepcopy(opts.scope) or nil,
    file_base_refs = {},
    files = files,
    file_idx = opts.file_idx or find_file_index(files, opts.requested_rel) or 1,
    narrow_side = opts.narrow_side or "modified",
    layout = nil,
    primary_win = opts.primary_win,
    base_win = nil,
    mod_win = nil,
    base_buf = nil,
    mod_buf = nil,
    frame = opts.frame,
    pre_dock_open = opts.pre_dock_open == true,
    bind_readonly_keys = opts.bind_readonly_keys,
    base_cache = {},
    head_cache = {},
    tagged_mod_bufs = {},
    diff_marked_bufs = {},
    scratch_bufs = {},
    in_sync = false,
    suspended = false,
    closed = false,
    needs_refresh = false,
  }
  if opts.pin_base_ref then
    pin_current_base_ref(st, workspace.get(opts.ws_id), opts.pin_base_ref)
  end
  states[self] = st
  return self
end

local function active_ws(st)
  if st.closed then
    return nil
  end
  return workspace.get(st.ws_id)
end

local function can_auto_refresh(st)
  return not st.closed
    and not st.suspended
    and not st.in_sync
    and vim.api.nvim_tabpage_is_valid(st.tab)
    and util.is_valid_win_in_tab(st.primary_win, st.tab)
end

---@return boolean
function Session:is_visible()
  local st = states[self]
  return not st.closed and not st.suspended and util.is_valid_win_in_tab(st.primary_win, st.tab)
end

---@param opts? PideReviewRenderOpts
---@return { win: integer, buf: integer }|nil
function Session:render(opts)
  local st = states[self]
  local ws = active_ws(st)
  if not ws then
    return nil
  end
  return render_session(st, ws, opts)
end

---@param requested_rel? string
---@return boolean
function Session:refresh_files(requested_rel)
  local st = states[self]
  local ws = active_ws(st)
  if not ws then
    return false
  end

  if review_refs.should_follow_head(st.scope, st.head_ref) then
    local latest_head = workspace.resolve_base_ref(ws.root)
    if latest_head and latest_head ~= st.base_ref then
      st.base_ref = latest_head
      if st.scope then
        st.scope.base_ref = latest_head
      end
      st.base_cache = {}
    end
  end

  local prev_path = st.files[st.file_idx] and st.files[st.file_idx].path or nil
  local discover_opts = {
    file = requested_rel,
    base_ref = st.base_ref,
    head_ref = st.head_ref,
    scope = st.scope,
  }
  local discovered = review_diff.discover_changes(ws, discover_opts)
  if not discovered and prev_path then
    discover_opts.file = prev_path
    discovered = review_diff.discover_changes(ws, discover_opts)
  end
  if not discovered then
    return false
  end

  st.files = discovered.files
  local next_idx = find_file_index(st.files, requested_rel)
    or find_file_index(st.files, prev_path)
    or 1
  if next_idx ~= st.file_idx or (st.files[next_idx] and st.files[next_idx].path ~= prev_path) then
    untag_session_modified_bufs(st)
  end
  st.file_idx = next_idx
  return true
end

---@param ws_id string
---@param opts? PideReviewReopenOpts
---@return "reopened"|"stale"|"none"|"error", PideReviewSnapshot|string|nil
function Session:try_reopen(ws_id, opts)
  opts = opts or {}
  local st = states[self]
  if st.suspended and st.ws_id == ws_id then
    while st.suspended and ui.top_view(st.tab) and ui.top_view(st.tab) ~= st.frame do
      ui.pop_view(st.tab)
    end
  end
  if st.closed or not util.is_valid_win_in_tab(st.primary_win, st.tab) then
    return "stale", nil
  end
  if st.ws_id ~= ws_id or st.suspended or ui.top_view(st.tab) ~= st.frame then
    return "none", nil
  end

  local ws = active_ws(st)
  if not ws then
    return "stale", nil
  end

  local next_scope = opts.scope
  local scope_changed = review_refs.scopes_differ(st.scope, st.base_ref, st.head_ref, next_scope)
  if scope_changed then
    local discovered, disc_err =
      review_diff.discover_changes(ws, { file = opts.file, scope = next_scope })
    if not discovered then
      return "error", disc_err
    end
    untag_session_modified_bufs(st)
    st.scope = vim.deepcopy(discovered.scope)
    st.base_ref = discovered.base_ref
    st.head_ref = discovered.head_ref
    st.base_cache = {}
    st.head_cache = {}
    st.file_base_refs = {}
    st.files = discovered.files
    st.file_idx = find_file_index(st.files, opts.file) or 1
  else
    self:refresh_files(opts.file)
  end
  if st.head_ref == nil then
    pin_current_base_ref(st, ws, opts.base_ref)
  end

  render_session(st, ws, {
    focus_side = opts.side or st.narrow_side or "modified",
    line = opts.line,
  })
  if opts.diff_tab_id then
    ui.set_active_diff_tab(ws.id, opts.diff_tab_id)
  end
  return "reopened", self:snapshot()
end

---@param target string|string[]
---@param cur_tab? integer
---@return boolean refreshed
function Session:handle_external_refresh(target, cur_tab)
  local st = states[self]
  if st.head_ref ~= nil or not can_auto_refresh(st) then
    return false
  end
  local ws = active_ws(st)
  if not ws or not target_overlaps_workspace(target, ws) then
    return false
  end
  local active_tab = cur_tab or vim.api.nvim_get_current_tabpage()
  if st.tab ~= active_tab then
    -- Defer background-tab review re-render until TabEnter so focus never jumps tabs.
    st.needs_refresh = true
    return false
  end
  if not self:refresh_files(nil) then
    return false
  end
  st.needs_refresh = false
  render_session(st, ws, { focus_side = st.narrow_side, preserve_focus = true })
  return true
end

---@return boolean refreshed
function Session:flush_deferred_refresh()
  local st = states[self]
  if not st.needs_refresh or not can_auto_refresh(st) then
    return false
  end
  st.needs_refresh = false
  local ws = active_ws(st)
  if not ws or not self:refresh_files(nil) then
    return false
  end
  render_session(st, ws, { focus_side = st.narrow_side, preserve_focus = true })
  return true
end

---@param buf integer
function Session:handle_text_changed(buf)
  local st = states[self]
  if
    st.closed
    or st.in_sync
    or st.suspended
    or st.layout ~= "narrow"
    or st.narrow_side ~= "modified"
    or st.mod_buf ~= buf
    or not vim.api.nvim_tabpage_is_valid(st.tab)
  then
    return
  end
  local ws = active_ws(st)
  if ws then
    render_session_narrow_markers(st, ws)
  end
end

---@param closed_win integer
---@return boolean handled
function Session:handle_win_closed(closed_win)
  local st = states[self]
  if
    st.closed
    or st.in_sync
    or st.suspended
    or (closed_win ~= st.base_win and closed_win ~= st.mod_win and closed_win ~= st.primary_win)
  then
    return false
  end
  ui.drop_view_frame(st.tab, st.frame)
  teardown_windows(st, { closing_win = closed_win })
  pcall(vim.cmd, "redrawtabline")
  return true
end

---@param rel_path string
---@return boolean
function Session:select_file(rel_path)
  local st = states[self]
  local ws = active_ws(st)
  if not ws then
    return false
  end
  local rel = workspace.relative_path(ws.root, rel_path) or rel_path
  local idx = find_file_index(st.files, rel)
  if not idx then
    return false
  end
  if idx ~= st.file_idx then
    untag_session_modified_bufs(st)
    st.file_idx = idx
  end
  render_session(st, ws, { focus_side = st.narrow_side })
  return true
end

---@param delta integer
---@return boolean
function Session:step_file(delta)
  local st = states[self]
  local ws = #st.files > 0 and active_ws(st) or nil
  if not ws then
    return false
  end
  local next_idx = ((st.file_idx - 1 + delta) % #st.files) + 1
  if next_idx ~= st.file_idx then
    untag_session_modified_bufs(st)
    st.file_idx = next_idx
  end
  render_session(st, ws, { focus_side = st.narrow_side })
  return true
end

---@param side "base"|"modified"
---@param line? integer
---@return { win: integer, buf: integer }|nil
function Session:focus_side(side, line)
  local st = states[self]
  local ws = active_ws(st)
  if not ws then
    return nil
  end
  local target_side = side == "base" and "base" or "modified"
  st.narrow_side = target_side
  return render_session(st, ws, {
    focus_side = target_side,
    line = line,
  })
end

---@return "base"|"modified"|nil
function Session:toggle_side()
  local st = states[self]
  local ws = active_ws(st)
  if not ws then
    return nil
  end
  if st.layout == "wide" then
    local cur = vim.api.nvim_get_current_win()
    local next_side = (cur == st.base_win) and "modified" or "base"
    st.narrow_side = next_side
    local target_win = next_side == "base" and st.base_win or st.mod_win
    if util.is_valid_win_in_tab(target_win, st.tab) then
      vim.api.nvim_set_current_win(target_win)
    end
    return next_side
  end

  local next_side = st.narrow_side == "base" and "modified" or "base"
  st.narrow_side = next_side
  render_session(st, ws, { focus_side = next_side })
  return next_side
end

---@param opts? { preserve_panel_focus?: boolean }
function Session:sync_layout(opts)
  opts = opts or {}
  local st = states[self]
  if not can_auto_refresh(st) then
    return
  end
  local ws = active_ws(st)
  if not ws then
    return
  end

  -- Always enforce strict max-3-column budget for the upcoming layout before early return.
  local plan = plan_for_session(st)
  if plan.mode == st.layout then
    refresh_winbars(st)
    return
  end

  local cur_win = vim.api.nvim_get_current_win()
  local focus_side = st.narrow_side
  if st.layout == "wide" then
    if cur_win == st.base_win then
      focus_side = "base"
    elseif cur_win == st.mod_win then
      focus_side = "modified"
    end
  end
  render_session(st, ws, {
    focus_side = focus_side,
    preserve_panel_focus = opts.preserve_panel_focus == true,
  }, plan)
end

---@return PideReviewSuspendedState|nil
function Session:suspend()
  local st = states[self]
  if st.closed or st.suspended then
    return nil
  end

  local tab = st.tab
  local cur_win = vim.api.nvim_get_current_win()
  local side = st.narrow_side or "modified"
  if st.layout == "wide" then
    if cur_win == st.base_win then
      side = "base"
    elseif cur_win == st.mod_win then
      side = "modified"
    end
  end

  local cursor_win = side == "base" and st.base_win or st.mod_win
  if not util.is_valid_win_in_tab(cursor_win, tab) then
    cursor_win = st.primary_win
  end
  local cursor = util.is_valid_win_in_tab(cursor_win, tab)
      and vim.api.nvim_win_get_cursor(cursor_win)
    or { 1, 0 }
  local entry = st.files[st.file_idx]
  local saved = {
    ws_id = st.ws_id,
    file = entry and entry.path or nil,
    side = side,
    line = cursor[1],
    col = cursor[2],
  }

  st.suspended = true
  teardown_windows(st, { suspend = true })
  return saved
end

---@param saved? PideReviewSuspendedState
---@param win integer
---@param diff_tab_id? string
---@return boolean resumed
function Session:resume(saved, win, diff_tab_id)
  local st = states[self]
  local ws = workspace.get(st.ws_id)
  if st.closed or not ws or not util.is_valid_win_in_tab(win, st.tab) then
    teardown_windows(st)
    return false
  end

  st.suspended = false
  st.primary_win = win
  st.narrow_side = (saved and saved.side) or st.narrow_side or "modified"

  self:refresh_files(saved and saved.file or nil)
  render_session(st, ws, {
    focus_side = st.narrow_side,
    line = saved and saved.line or nil,
    col = saved and saved.col or nil,
  })
  if diff_tab_id then
    ui.set_active_diff_tab(st.ws_id, diff_tab_id)
  end
  return true
end

---@return "popped"|"dropped"
function Session:close_teardown()
  local st = states[self]
  if ui.top_view(st.tab) == st.frame then
    ui.pop_view(st.tab)
    return "popped"
  end
  ui.drop_view_frame(st.tab, st.frame)
  teardown_windows(st)
  restore_dock_state(st.tab, st.pre_dock_open)
  return "dropped"
end

---@param popped? PideReviewFrame
function Session:restore_after_pop(popped)
  local st = states[self]
  restore_dock_state(st.tab, st.pre_dock_open)
  if popped and popped.snapshot and popped.snapshot.active_tab_idx then
    ui.set_active_tab_index(popped.snapshot.ws_id, popped.snapshot.active_tab_idx)
  end
end

---@param opts? { closing_win?: integer }
function Session:teardown(opts)
  teardown_windows(states[self], opts)
end

---@return PideReviewSnapshot
function Session:snapshot()
  local st = states[self]
  local files = {}
  for i, entry in ipairs(st.files) do
    files[i] = { path = entry.path, status = entry.status }
  end
  return {
    tab = st.tab,
    ws_id = st.ws_id,
    base_ref = st.base_ref,
    head_ref = st.head_ref,
    scope = st.scope and vim.deepcopy(st.scope) or nil,
    files = files,
    file_idx = st.file_idx,
    narrow_side = st.narrow_side,
    layout = st.layout,
    primary_win = st.primary_win,
    base_win = st.base_win,
    mod_win = st.mod_win,
    base_buf = st.base_buf,
    mod_buf = st.mod_buf,
    suspended = st.suspended,
    needs_refresh = st.needs_refresh,
  }
end

return M
