--- Wide (`>= 78`) / narrow (`< 78`) layout mechanics and max-3-column budget for `:PideReview`.
local nav = require("pide.nav")
local review_diff = require("pide.review_diff")
local review_format = require("pide.review_format")

local M = {}

M.NARROW_THRESHOLD = 78

---@class PideReviewState
---@field tab integer
---@field ws_id string
---@field base_ref string
---@field file_base_refs table<string, string>
---@field files PideReviewFileEntry[]
---@field file_idx integer
---@field narrow_side "base"|"modified"
---@field layout "wide"|"narrow"|nil
---@field primary_win integer
---@field base_win integer|nil
---@field mod_win integer|nil
---@field base_buf integer|nil
---@field mod_buf integer|nil
---@field frame table
---@field pre_dock_open boolean
---@field base_cache table<string, { lines: string[], exists: boolean }>
---@field tagged_mod_bufs table<integer, boolean>
---@field diff_marked_bufs table<integer, boolean>
---@field scratch_bufs table<integer, boolean>
---@field in_sync boolean
---@field suspended boolean

local columns_override = nil

---@param cols integer|nil
function M.set_columns_override(cols)
  columns_override = cols
end

local function is_valid_win_in_tab(win, tab)
  return win ~= nil and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) == tab
end

local function is_floating_win(win)
  return vim.api.nvim_win_get_config(win).relative ~= ""
end

local function collect_code_wins(tab, st)
  local code_wins = {}
  if st then
    for _, win in ipairs({ st.primary_win, st.base_win, st.mod_win }) do
      if is_valid_win_in_tab(win, tab) then
        code_wins[win] = true
      end
    end
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if not is_floating_win(win) and vim.w[win].pide_review_win == true then
      code_wins[win] = true
    end
  end
  if next(code_wins) ~= nil then
    return code_wins
  end

  local cur = vim.api.nvim_get_current_win()
  if
    is_valid_win_in_tab(cur, tab)
    and not is_floating_win(cur)
    and vim.w[cur].pide_panel ~= true
  then
    code_wins[cur] = true
    return code_wins
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if not is_floating_win(win) and vim.w[win].pide_panel ~= true then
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

-- Subtract adjacent vertical side splits plus 1 vertical separator column per sibling branch.
local function subtract_side_cols(node, win_set)
  if type(node) ~= "table" or node[1] == "leaf" then
    return 0
  end
  local children = node[2] or {}
  if node[1] == "col" then
    for _, child in ipairs(children) do
      if tree_contains_any(child, win_set) then
        return subtract_side_cols(child, win_set)
      end
    end
    return 0
  end
  if node[1] == "row" then
    local consumed = 0
    for _, child in ipairs(children) do
      if tree_contains_any(child, win_set) then
        consumed = consumed + subtract_side_cols(child, win_set)
      else
        consumed = consumed + branch_width(child) + 1
      end
    end
    return consumed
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

---@param tabpage? integer
---@param st? PideReviewState
---@return integer
function M.effective_code_width(tabpage, st)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local total_cols = columns_override or vim.o.columns
  if not vim.api.nvim_tabpage_is_valid(tab) then
    return math.max(0, total_cols)
  end
  local code_wins = collect_code_wins(tab, st)
  local layout = vim.fn.winlayout(vim.api.nvim_tabpage_get_number(tab))
  local side_cols = subtract_side_cols(layout, code_wins)
  return math.max(0, total_cols - side_cols)
end

---@param tabpage? integer
---@param st? PideReviewState
---@return boolean
function M.is_narrow(tabpage, st)
  return M.effective_code_width(tabpage, st) < M.NARROW_THRESHOLD
end

-- Enforce strict max-3-column budget (`Base | Modified | Comment Dock`) by closing Left Nav.
---@param tab integer
---@param st? PideReviewState
---@param target_layout? "wide"|"narrow"
---@return boolean closed_nav
function M.enforce_column_budget(tab, st, target_layout)
  if not nav.current_nav(tab) then
    return false
  end
  local want = target_layout or (M.is_narrow(tab, st) and "narrow" or "wide")
  if want == "narrow" and M.column_count(tab) <= 3 then
    return false
  end
  local prev_sync = st and st.in_sync or false
  if st then
    st.in_sync = true
  end
  pcall(nav.close_nav, tab)
  if st then
    st.in_sync = prev_sync
  end
  return true
end

local function set_win_buf_safely(win, buf)
  if vim.wo[win].winfixbuf then
    vim.wo[win].winfixbuf = false
  end
  vim.api.nvim_win_set_buf(win, buf)
end

local function disable_diff_in_win(win, tab)
  if is_valid_win_in_tab(win, tab) then
    vim.api.nvim_win_call(win, function()
      pcall(vim.cmd, "diffoff")
    end)
  end
end

local function clear_review_win_tag(win, tab)
  if is_valid_win_in_tab(win, tab) then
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

---@param st PideReviewState
function M.refresh_winbars(st)
  local entry = st.files[st.file_idx]
  if not entry then
    return
  end
  local tab = st.tab
  local base_ref = st.file_base_refs[entry.path] or st.base_ref

  if st.layout == "narrow" and is_valid_win_in_tab(st.primary_win, tab) then
    vim.wo[st.primary_win].winbar = review_format.format_winbar({
      mode = "narrow",
      side = st.narrow_side,
      file = entry.path,
      status = entry.status,
      idx = st.file_idx,
      total = #st.files,
      base_ref = base_ref,
      width = vim.api.nvim_win_get_width(st.primary_win),
    })
  elseif st.layout == "wide" then
    if is_valid_win_in_tab(st.base_win, tab) then
      vim.wo[st.base_win].winbar = review_format.format_winbar({
        mode = "wide",
        side = "base",
        file = entry.path,
        status = entry.status,
        idx = st.file_idx,
        total = #st.files,
        base_ref = base_ref,
        width = vim.api.nvim_win_get_width(st.base_win),
      })
    end
    if is_valid_win_in_tab(st.mod_win, tab) then
      vim.wo[st.mod_win].winbar = review_format.format_winbar({
        mode = "wide",
        side = "modified",
        file = entry.path,
        status = entry.status,
        idx = st.file_idx,
        total = #st.files,
        base_ref = base_ref,
        width = vim.api.nvim_win_get_width(st.mod_win),
      })
    end
  end
end

---@class PideReviewApplyOpts
---@field focus_side? "base"|"modified"
---@field line? integer
---@field col? integer
---@field bind_readonly_keys? fun(buf: integer)
---@field preserve_panel_focus? boolean
---@field preserve_focus? boolean

---@param st PideReviewState
---@param ws table
---@param entry PideReviewFileEntry
---@param base_ref string
---@param opts PideReviewApplyOpts
---@return { win: integer, buf: integer }
function M.apply_narrow_layout(st, ws, entry, base_ref, opts)
  local tab = st.tab
  local primary_win = st.primary_win

  disable_diff_in_win(st.base_win, tab)
  disable_diff_in_win(st.mod_win, tab)

  if
    st.base_win
    and st.base_win ~= primary_win
    and is_valid_win_in_tab(st.base_win, tab)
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
    target_buf = review_diff.create_base_buf(st, ws, entry, base_ref, opts.bind_readonly_keys)
    is_scratch = true
    st.base_buf = target_buf
    st.mod_buf = nil
    st.base_win = primary_win
    st.mod_win = nil
  else
    target_buf, is_scratch =
      review_diff.acquire_modified_buf(st, ws, entry, base_ref, opts.bind_readonly_keys)
    st.mod_buf = target_buf
    st.base_buf = nil
    st.mod_win = primary_win
    st.base_win = nil
  end

  set_win_buf_safely(primary_win, target_buf)
  vim.w[primary_win].pide_review_win = true
  vim.wo[primary_win].winfixbuf = is_scratch
  vim.wo[primary_win].number = true

  review_diff.render_narrow_diff_markers(st, ws)
  M.refresh_winbars(st)
  return { win = primary_win, buf = target_buf }
end

---@param st PideReviewState
---@param ws table
---@param entry PideReviewFileEntry
---@param base_ref string
---@param opts PideReviewApplyOpts
---@return { win: integer, buf: integer }
function M.apply_wide_layout(st, ws, entry, base_ref, opts)
  local tab = st.tab
  local primary_win = st.primary_win

  review_diff.clear_narrow_diff_markers(st)
  st.layout = "wide"
  disable_diff_in_win(st.base_win, tab)
  disable_diff_in_win(st.mod_win, tab)
  vim.o.diffopt = review_diff.ensure_diffopt(vim.o.diffopt)

  local mod_buf, mod_is_scratch =
    review_diff.acquire_modified_buf(st, ws, entry, base_ref, opts.bind_readonly_keys)
  st.mod_buf = mod_buf
  st.mod_win = primary_win

  -- Swap `primary_win` to `mod_buf` before creating `base_buf` so switching from narrow Base
  -- (where `base_buf` has `bufhidden = "wipe"`) does not wipe the newly reused `base_buf`.
  set_win_buf_safely(primary_win, mod_buf)
  vim.w[primary_win].pide_review_win = true
  vim.wo[primary_win].winfixbuf = mod_is_scratch
  vim.wo[primary_win].number = true

  if not st.base_win or st.base_win == primary_win or not is_valid_win_in_tab(st.base_win, tab) then
    vim.api.nvim_set_current_win(primary_win)
    vim.cmd("leftabove vsplit")
    st.base_win = vim.api.nvim_get_current_win()
  end

  local base_buf = review_diff.create_base_buf(st, ws, entry, base_ref, opts.bind_readonly_keys)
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

  M.refresh_winbars(st)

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
  elseif is_valid_win_in_tab(prev_win, tab) then
    vim.api.nvim_set_current_win(prev_win)
  end
end

---@param st PideReviewState
---@param ws table
---@param opts? PideReviewApplyOpts
---@return { win: integer, buf: integer }|nil
function M.apply_layout(st, ws, opts)
  opts = opts or {}
  local tab = st.tab
  local entry = st.files[st.file_idx]
  if not entry then
    return nil
  end

  local prev_win = vim.api.nvim_get_current_win()
  local keep_prev_focus = (opts.preserve_focus == true and is_valid_win_in_tab(prev_win, tab))
    or (
      opts.preserve_panel_focus == true
      and is_valid_win_in_tab(prev_win, tab)
      and vim.w[prev_win].pide_panel == true
    )

  local narrow = M.is_narrow(tab, st)
  if M.enforce_column_budget(tab, st, narrow and "narrow" or "wide") then
    narrow = M.is_narrow(tab, st)
  end

  local base_ref = st.file_base_refs[entry.path] or st.base_ref
  if not is_valid_win_in_tab(st.primary_win, tab) then
    return nil
  end

  st.in_sync = true
  local ok, result = pcall(function()
    local target = narrow and M.apply_narrow_layout(st, ws, entry, base_ref, opts)
      or M.apply_wide_layout(st, ws, entry, base_ref, opts)
    finalize_focus_and_cursor(target, opts, keep_prev_focus, prev_win, tab)
    return target
  end)
  st.in_sync = false

  if not ok then
    error(result)
  end
  return result
end

local function delete_scratch_bufs(st)
  for buf in pairs(st.scratch_bufs or {}) do
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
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
    if not excluded[win] and not is_floating_win(win) and vim.w[win].pide_panel ~= true then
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

---@param st PideReviewState
---@param opts? { closing_win?: integer }
function M.teardown_windows(st, opts)
  opts = opts or {}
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
      if other_win and other_win ~= closing_win and is_valid_win_in_tab(other_win, tab) then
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
        and is_valid_win_in_tab(st.base_win, tab)
        and #vim.api.nvim_tabpage_list_wins(tab) > 1
      then
        pcall(vim.api.nvim_win_close, st.base_win, true)
      end
      if is_valid_win_in_tab(st.primary_win, tab) then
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

    review_diff.clear_narrow_diff_markers(st)
    review_diff.untag_modified_bufs(st)
    delete_scratch_bufs(st)
    reset_window_refs(st)
  end)
  st.in_sync = false
end

return M
