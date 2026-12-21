--- Per-Tabpage dual-buffer Thread layout, `winfixbuf` management, and winbar formatting.
local buffers = require("pide.ui.buffers")
local config = require("pide.config")
local send_keys = require("pide.ui.send_keys")
local tab_session = require("pide.ui.tab_session")
local thread = require("pide.thread")
local ui_actions = require("pide.ui.actions")
local util = require("pide.util")

local M = {}

local COMPOSER_HEIGHT = 5
local HL_USAGE_WARN = "PideWarn"
local USAGE_WARN_PERCENT = 85

local state_by_tab = {}
local views_augroup = nil
local listeners_bound = false
local listener_disposables = util.new_disposables()
local extension_hooks = {}

---@class PideViewsExtensionHooks
---@field status_segment? fun(th: table): string
---@field title_suffix? fun(th: table): string|nil
---@field on_before_close_overlays? fun()

---@param spec? PideViewsExtensionHooks
function M.set_extension_hooks(spec)
  extension_hooks = type(spec) == "table" and spec or {}
end

local function ensure_highlights()
  vim.api.nvim_set_hl(0, HL_USAGE_WARN, { default = true, link = "WarningMsg" })
end

local function tab_state(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local st = state_by_tab[tab]
  if not st then
    st = { active_thread_id = nil, twin = nil, cwin = nil, saved_fold = nil }
    state_by_tab[tab] = st
  end
  return st, tab
end

local function apply_fold_state(st, win, degraded)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  if degraded then
    if not st.saved_fold then
      st.saved_fold = {
        foldmethod = vim.wo[win].foldmethod,
        foldenable = vim.wo[win].foldenable,
      }
    end
    -- Use local scope so degrading a >2k transcript window never mutates `vim.go.foldenable`.
    vim.api.nvim_set_option_value("foldmethod", "manual", { scope = "local", win = win })
    vim.api.nvim_set_option_value("foldenable", false, { scope = "local", win = win })
  elseif st.saved_fold then
    vim.api.nvim_set_option_value(
      "foldmethod",
      st.saved_fold.foldmethod,
      { scope = "local", win = win }
    )
    vim.api.nvim_set_option_value(
      "foldenable",
      st.saved_fold.foldenable,
      { scope = "local", win = win }
    )
    st.saved_fold = nil
  end
end

local function prune_closed_tabs()
  tab_session.prune_invalid_tabs(state_by_tab)
end

local function handle_ts_degraded(thread_id, degraded)
  for tab, st in pairs(state_by_tab) do
    if vim.api.nvim_tabpage_is_valid(tab) and st.active_thread_id == thread_id then
      if util.is_valid_win_in_tab(st.twin, tab) then
        apply_fold_state(st, st.twin, degraded)
      end
      M.refresh_winbars(tab)
    end
  end
end

local function ensure_hooks()
  ensure_highlights()
  if not views_augroup then
    views_augroup = vim.api.nvim_create_augroup("PideViews", { clear = true })
    vim.api.nvim_create_autocmd("ColorScheme", {
      group = views_augroup,
      callback = ensure_highlights,
    })
    vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
      group = views_augroup,
      callback = function()
        M.refresh_winbars()
      end,
    })
  end
  if not listeners_bound then
    listener_disposables.add({
      tab_session.on_tab_closed(prune_closed_tabs),
      buffers.on_ts_degraded(handle_ts_degraded),
      thread.on_event(function(ev)
        if not ev then
          return
        end
        if ev.type == "usage_changed" or ev.type == "plan_patch_rejected" then
          vim.schedule(function()
            for tab, st in pairs(state_by_tab) do
              if vim.api.nvim_tabpage_is_valid(tab) and st.active_thread_id == ev.thread_id then
                M.refresh_winbars(tab)
              end
            end
          end)
        elseif ev.type == "thread_renamed" then
          local function refresh_all()
            for tab in pairs(state_by_tab) do
              if vim.api.nvim_tabpage_is_valid(tab) then
                M.refresh_winbars(tab)
              end
            end
          end
          if vim.in_fast_event() then
            vim.schedule(refresh_all)
          else
            refresh_all()
          end
        elseif
          ev.type == "queue_changed"
          or ev.type == "thread_created"
          or ev.type == "attachments_changed"
          or ev.type == "composer_refs_changed"
          or ev.type == "pi_subagents_detected"
        then
          vim.schedule(function()
            M.refresh_winbars()
          end)
        end
      end),
    })
    listeners_bound = true
  end
end

local WINBAR_WIDE = 84
local WINBAR_COMPACT = 52

local function has_pending_plan_conflict(th)
  local list = type(th) == "table" and type(th.queue) == "table" and th.queue.system or nil
  if type(list) ~= "table" then
    return false
  end
  for _, item in ipairs(list) do
    if type(item) == "table" and item.kind == "plan_conflict" and item.delivered ~= true then
      return true
    end
  end
  return false
end

local function format_thread_winbar(th, width)
  local ws_threads = thread.list(th.ws_id)
  local chips = {}
  local active_chip = ""
  local active_plain = ""
  for idx, item in ipairs(ws_threads) do
    local marker = item.id == th.id and "*" or ""
    local suffix = type(extension_hooks.title_suffix) == "function"
        and extension_hooks.title_suffix(item)
      or nil
    local display_title = suffix and (item.title .. " · " .. suffix) or item.title
    local plain = string.format("#%d%s %s", idx, marker, display_title)
    local label = util.escape_statusline(plain)
    local seg = util.click_seg("pide.ui", "_click_thread_chip", idx, label)
    table.insert(chips, { seg = seg, plain = plain, active = item.id == th.id })
    if item.id == th.id then
      active_chip = seg
      active_plain = plain
    end
  end

  local stats = buffers.get_stats(th.id)
  local ts_note = (stats and stats.ts_degraded) and " · [TS off >2k]" or ""
  local pi_sub = thread.pi_subagents_status(th.id)
  local subagents_note = (pi_sub and pi_sub.enabled) and " · [pi-subagents]" or ""
  local conflict_note = has_pending_plan_conflict(th) and " · [Plan conflict]" or ""
  local ext_seg = type(extension_hooks.status_segment) == "function"
      and extension_hooks.status_segment(th)
    or ""
  local ext_note = ext_seg ~= "" and (" · " .. ext_seg) or ""
  local notes = ts_note .. subagents_note .. conflict_note .. ext_note
  local badge_provider = ui_actions.get("format_comments_badge")
  local comments_seg = type(badge_provider) == "function" and badge_provider(th) or ""
  local right_tail = (comments_seg ~= "" and (comments_seg .. " · ") or "")
    .. util.click_seg("pide.ui", "_click_more_menu", 0, " ⋯ ")
  local w = width or 120
  local reserved = vim.fn.strdisplaywidth(ts_note .. subagents_note .. conflict_note)
    + (ext_seg ~= "" and 24 or 0)
    + (comments_seg ~= "" and 16 or 0)
    + 8

  -- Trim lower-priority segments dynamically by display width so winbar stays single-line.
  if w < WINBAR_COMPACT then
    return string.format(" %s%s%%=%s", active_chip, notes, right_tail)
  end

  local prefix = w >= WINBAR_WIDE and (tab_session.thread_uri(th.id) .. " | ") or ""
  local budget = math.max(12, w - reserved - vim.fn.strdisplaywidth(prefix))
  local fitted = {}
  local used = vim.fn.strdisplaywidth(active_plain)
  for _, c in ipairs(chips) do
    if c.active then
      table.insert(fitted, c.seg)
    else
      local add = vim.fn.strdisplaywidth(c.plain) + 2
      if used + add <= budget then
        used = used + add
        table.insert(fitted, c.seg)
      end
    end
  end
  local chip_bar = #fitted > 0 and table.concat(fitted, "  ") or active_chip
  if prefix ~= "" then
    return string.format(
      " %s%s%s%%=%s",
      util.escape_statusline(prefix),
      chip_bar,
      notes,
      right_tail
    )
  end
  return string.format(" %s%s%%=%s", chip_bar, notes, right_tail)
end

local function format_usage_segment(th)
  local usage = th.usage
  if type(usage) ~= "table" then
    return ""
  end

  local pct = type(usage.context_percent) == "number" and usage.context_percent or nil
  local ctx_seg
  if pct == nil then
    ctx_seg = "ctx --"
  else
    local warn = pct >= USAGE_WARN_PERCENT
    local rounded = math.max(0, math.floor(pct + 0.5))
    if not warn and rounded >= USAGE_WARN_PERCENT then
      rounded = USAGE_WARN_PERCENT - 1
    end
    local ctx_text = util.escape_statusline(string.format("ctx %d%%", rounded))
    ctx_seg = warn and string.format("%%#%s#%s%%*", HL_USAGE_WARN, ctx_text) or ctx_text
  end

  local cost = type(usage.cost) == "number" and usage.cost or nil
  if cost ~= nil then
    local cost_text = util.escape_statusline(string.format("$%.2f", math.max(0, cost)))
    return " · " .. ctx_seg .. " · " .. cost_text
  end
  return " · " .. ctx_seg
end

local function format_composer_winbar(th, width)
  local resolved = send_keys.resolve_or_default(config.get().keys)
  local thinking = th.thinking and ("(" .. th.thinking .. ")") or ""
  local model_label = util.escape_statusline((th.model or "pi") .. thinking)
  local model_seg = util.click_seg("pide.ui", "_click_model_picker", 0, model_label)
  local usage_seg = format_usage_segment(th)
  local att_count = #(th.draft_attachments or {})
  local att_seg = att_count > 0
      and (" · " .. util.click_seg(
        "pide.ui",
        "_click_attachments",
        0,
        string.format("Img:%d", att_count)
      ))
    or ""
  local ref_count = #(th.composer_refs or {})
  local ref_seg = ref_count > 0
      and (" · " .. util.click_seg(
        "pide.ui",
        "_click_composer_refs",
        0,
        string.format("refs(%d)", ref_count)
      ))
    or ""
  local q_count = thread.user_queue_count(th.id)
  local q_full = q_count > 0
      and (" · " .. util.click_seg(
        "pide.ui",
        "_click_queue_shelf",
        0,
        string.format("Q:%d (r withdraw)", q_count)
      ))
    or ""
  local q_short = q_count > 0
      and (" · " .. util.click_seg(
        "pide.ui",
        "_click_queue_shelf",
        0,
        string.format("Q:%d", q_count)
      ))
    or ""
  local hint = util.escape_statusline(send_keys.format_hint(resolved))
  local more = util.click_seg("pide.ui", "_click_more_menu", 0, " ⋯ ")
  local w = width or 120

  if w < WINBAR_COMPACT then
    return string.format(" %s%s%s%s%s%%=%s", model_seg, usage_seg, ref_seg, att_seg, q_short, more)
  end
  if w < WINBAR_WIDE then
    return string.format(
      " %s%s%s%s%s · %s%%=%s",
      model_seg,
      usage_seg,
      ref_seg,
      att_seg,
      q_short,
      hint,
      more
    )
  end
  return string.format(
    " %s · %s%s%s%s%s · %s%%=%s",
    util.escape_statusline(tab_session.composer_uri(th.id)),
    model_seg,
    usage_seg,
    ref_seg,
    att_seg,
    q_full,
    hint,
    more
  )
end

local function set_win_buf_safely(win, buf)
  if vim.wo[win].winfixbuf then
    vim.wo[win].winfixbuf = false
  end
  vim.api.nvim_win_set_buf(win, buf)
end

local function is_dock_panel(win)
  return vim.w[win].pide_panel == true
end

local function pick_main_win(tab)
  local cur = vim.api.nvim_get_current_win()
  if
    util.is_valid_win_in_tab(cur, tab)
    and not util.is_floating_win(cur)
    and not is_dock_panel(cur)
    and not vim.wo[cur].winfixbuf
  then
    return cur
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if not util.is_floating_win(win) and not is_dock_panel(win) and not vim.wo[win].winfixbuf then
      return win
    end
  end
  -- Never hijack a winfixbuf dock panel (Left Nav / Queue Shelf); open a fresh main split.
  vim.cmd("rightbelow vsplit")
  local fresh = vim.api.nvim_get_current_win()
  util.clear_panel_window_opts(fresh)
  return fresh
end

local function ensure_dual_layout(st, tab)
  local has_twin = util.is_valid_win_in_tab(st.twin, tab)
  local has_cwin = util.is_valid_win_in_tab(st.cwin, tab)

  if not has_twin and has_cwin then
    -- Recover missing transcript pane above the surviving composer instead of collapsing them.
    vim.api.nvim_set_current_win(st.cwin)
    vim.cmd("aboveleft split")
    st.twin = vim.api.nvim_get_current_win()
    vim.wo[st.twin].winfixheight = false
  elseif not has_twin then
    st.twin = pick_main_win(tab)
    vim.wo[st.twin].winfixheight = false
  end

  if not has_cwin then
    vim.api.nvim_set_current_win(st.twin)
    vim.cmd(string.format("belowright %dsplit", COMPOSER_HEIGHT))
    st.cwin = vim.api.nvim_get_current_win()
  end

  return st.twin, st.cwin
end

function M.close_floating_overlays()
  if type(extension_hooks.on_before_close_overlays) == "function" then
    pcall(extension_hooks.on_before_close_overlays)
  end
  local tab = vim.api.nvim_get_current_tabpage()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    -- Close only Pide-owned overlays so LSP hover/diagnostic/notification floats stay intact.
    if vim.api.nvim_win_is_valid(win) and util.is_floating_win(win) and vim.w[win].pide_overlay then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end
end

---@param bufnr integer
---@return table|nil
function M.capture_file_view(bufnr)
  if vim.api.nvim_get_current_buf() == bufnr then
    return vim.fn.winsaveview()
  end
  return nil
end

---@param tabpage? integer
function M.refresh_winbars(tabpage)
  local st, tab = tab_state(tabpage)
  local th = st.active_thread_id and thread.get(st.active_thread_id) or nil
  if not th then
    return
  end
  if util.is_valid_win_in_tab(st.twin, tab) then
    vim.wo[st.twin].winbar = format_thread_winbar(th, vim.api.nvim_win_get_width(st.twin))
  end
  if util.is_valid_win_in_tab(st.cwin, tab) then
    vim.wo[st.cwin].winbar = format_composer_winbar(th, vim.api.nvim_win_get_width(st.cwin))
  end
end

---@return { tview: table|nil, cview: table|nil, focused: "thread"|"composer"|nil }|nil
function M.capture_thread_view_state()
  local st, tab = tab_state()
  local has_twin = util.is_valid_win_in_tab(st.twin, tab)
  local has_cwin = util.is_valid_win_in_tab(st.cwin, tab)
  if not has_twin and not has_cwin then
    return nil
  end
  local cur_win = vim.api.nvim_get_current_win()
  local tview, cview, focused = nil, nil, nil
  if has_twin then
    tview = vim.api.nvim_win_call(st.twin, vim.fn.winsaveview)
    if cur_win == st.twin then
      focused = "thread"
    end
  end
  if has_cwin then
    cview = vim.api.nvim_win_call(st.cwin, vim.fn.winsaveview)
    if cur_win == st.cwin then
      focused = "composer"
    end
  end
  return { tview = tview, cview = cview, focused = focused }
end

local function bind_dual_buffers(st, tab, entry)
  set_win_buf_safely(st.twin, entry.tbuf)
  vim.wo[st.twin].winfixbuf = true
  vim.wo[st.twin].winfixheight = false
  vim.wo[st.twin].number = true
  vim.wo[st.twin].cursorline = true
  vim.wo[st.twin].wrap = true
  apply_fold_state(st, st.twin, entry.ts_degraded)

  set_win_buf_safely(st.cwin, entry.cbuf)
  vim.wo[st.cwin].winfixbuf = true
  vim.wo[st.cwin].winfixheight = true
  vim.wo[st.cwin].number = true
  pcall(vim.api.nvim_win_set_height, st.cwin, COMPOSER_HEIGHT)

  M.refresh_winbars(tab)
end

---@param thread_id string
---@param saved_view? { tview?: table, cview?: table, focused?: "thread"|"composer" }
---@param opts? { focus?: "thread"|"composer" }
---@return { twin: integer, cwin: integer, tbuf: integer, cbuf: integer }|nil, string|nil
function M.show_thread(thread_id, saved_view, opts)
  opts = opts or {}
  local th = thread.get(thread_id)
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end

  ensure_hooks()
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

  local twin, cwin = ensure_dual_layout(st, tab)
  bind_dual_buffers(st, tab, entry)

  if saved_view and saved_view.tview then
    vim.api.nvim_win_call(twin, function()
      pcall(vim.fn.winrestview, saved_view.tview)
    end)
  elseif entry.window_start > 1 then
    -- Start lazy-loaded long transcripts at the latest lines so initial moves do not auto-prepend.
    local last_line = vim.api.nvim_buf_line_count(entry.tbuf)
    vim.api.nvim_win_set_cursor(twin, { last_line, 0 })
  end

  if saved_view and saved_view.cview then
    vim.api.nvim_win_call(cwin, function()
      pcall(vim.fn.winrestview, saved_view.cview)
    end)
  end

  local want_composer = opts.focus == "composer"
    or (
      opts.focus == nil
      and saved_view
      and saved_view.tview ~= nil
      and saved_view.focused == "composer"
    )
  vim.api.nvim_set_current_win(want_composer and cwin or twin)
  return {
    twin = twin,
    cwin = cwin,
    tbuf = entry.tbuf,
    cbuf = entry.cbuf,
  }, nil
end

local function find_external_code_win(tab, st, target_buf)
  local fallback = nil
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if win ~= st.twin and win ~= st.cwin and not util.is_floating_win(win) then
      local buf = vim.api.nvim_win_get_buf(win)
      if buf == target_buf then
        return win
      end
      if not fallback and not vim.wo[win].winfixbuf and not vim.bo[buf].modified then
        fallback = win
      end
    end
  end
  return fallback
end

local function release_thread_panes(st, tab, keep_win)
  -- Keep active_thread_id persisted per Tabpage so :PideSend and open_thread() resume it.
  if st.active_thread_id then
    thread.set_viewed(st.active_thread_id, false)
  end
  if util.is_valid_win_in_tab(st.cwin, tab) and #vim.api.nvim_tabpage_list_wins(tab) > 1 then
    pcall(vim.api.nvim_win_close, st.cwin, true)
  end
  if keep_win and util.is_valid_win_in_tab(keep_win, tab) then
    if
      util.is_valid_win_in_tab(st.twin, tab)
      and st.twin ~= keep_win
      and #vim.api.nvim_tabpage_list_wins(tab) > 1
    then
      pcall(vim.api.nvim_win_close, st.twin, true)
    end
    st.twin = nil
    st.cwin = nil
    st.saved_fold = nil
    return keep_win
  end

  local target = util.is_valid_win_in_tab(st.twin, tab) and st.twin
    or (util.is_valid_win_in_tab(st.cwin, tab) and st.cwin or pick_main_win(tab))
  local saved_fold = st.saved_fold
  st.twin = nil
  st.cwin = nil
  st.saved_fold = nil
  util.clear_panel_window_opts(target, saved_fold)
  return target
end

---@param bufnr integer
---@param saved_view? table
---@return integer|nil
function M.show_file(bufnr, saved_view)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  ensure_hooks()
  local st, tab = tab_state()
  local external_win = find_external_code_win(tab, st, bufnr)
  local target_win = release_thread_panes(st, tab, external_win)
  if vim.api.nvim_win_get_buf(target_win) ~= bufnr then
    set_win_buf_safely(target_win, bufnr)
  end

  vim.api.nvim_set_current_win(target_win)
  if type(saved_view) == "table" then
    vim.api.nvim_win_call(target_win, function()
      pcall(vim.fn.winrestview, saved_view)
    end)
  end
  return target_win
end

---@param tab_item table
---@return boolean, string|nil
function M.show_diff(tab_item)
  ensure_hooks()
  local st, tab = tab_state()
  if type(tab_item.open) == "function" then
    release_thread_panes(st, tab, nil)
    local ok, err = pcall(tab_item.open, tab_item)
    if not ok then
      return false, tostring(err)
    end
    return true, nil
  end
  if tab_item.bufnr and vim.api.nvim_buf_is_valid(tab_item.bufnr) then
    return M.show_file(tab_item.bufnr, tab_item.view) ~= nil, nil
  end
  return false, "diff tab has neither open handler nor valid buffer"
end

---@return integer main_win
function M.acquire_main_window()
  ensure_hooks()
  local st, tab = tab_state()
  if util.is_valid_win_in_tab(st.twin, tab) or util.is_valid_win_in_tab(st.cwin, tab) then
    return release_thread_panes(st, tab, nil)
  end
  return pick_main_win(tab)
end

---@return boolean
function M.focus_composer()
  local st, tab = tab_state()
  if util.is_valid_win_in_tab(st.cwin, tab) then
    vim.api.nvim_set_current_win(st.cwin)
    return true
  end
  return false
end

---@return { twin: integer, cwin: integer, thread_id: string|nil }|nil
function M.current_thread_windows()
  local st, tab = tab_state()
  if not util.is_valid_win_in_tab(st.twin, tab) or not util.is_valid_win_in_tab(st.cwin, tab) then
    return nil
  end
  return {
    twin = st.twin,
    cwin = st.cwin,
    thread_id = st.active_thread_id,
  }
end

---@param tabpage? integer
---@return string|nil
function M.active_thread_id(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local st = state_by_tab[tab]
  return st and st.active_thread_id or nil
end

---@param thread_id string
---@return integer[]
function M.tabs_for_thread(thread_id)
  local out = {}
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    local st = state_by_tab[tab]
    if st and st.active_thread_id == thread_id then
      table.insert(out, tab)
    end
  end
  return out
end

---@param thread_id string
---@param tabpage? integer
function M.clear_active_thread(thread_id, tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local st = state_by_tab[tab]
  if st and st.active_thread_id == thread_id then
    st.active_thread_id = nil
  end
end

---@param thread_id string
---@param tab integer
---@param win integer
---@return boolean
function M.is_managed_win(thread_id, tab, win)
  local st = state_by_tab[tab]
  if not st or st.active_thread_id ~= thread_id then
    return false
  end
  return win == st.twin or win == st.cwin
end

---@param tab integer
---@param next_thread_id string
---@return { twin: integer, cwin: integer }|nil, string|nil
function M.switch_visible_thread_in_tab(tab, next_thread_id)
  if not vim.api.nvim_tabpage_is_valid(tab) then
    return nil, "invalid tabpage"
  end
  local th = thread.get(next_thread_id)
  if not th then
    return nil, "unknown thread: " .. tostring(next_thread_id)
  end
  ensure_hooks()
  local entry, err = buffers.ensure(next_thread_id)
  if not entry then
    return nil, err
  end
  local st = tab_state(tab)
  local has_twin = util.is_valid_win_in_tab(st.twin, tab)
  local has_cwin = util.is_valid_win_in_tab(st.cwin, tab)
  if not has_twin or not has_cwin then
    if tab == vim.api.nvim_get_current_tabpage() then
      return M.show_thread(next_thread_id)
    end
    return nil, "incomplete thread layout in background tab"
  end

  st.active_thread_id = next_thread_id
  thread.set_viewed(next_thread_id, true)

  bind_dual_buffers(st, tab, entry)
  return { twin = st.twin, cwin = st.cwin }, nil
end

local function find_sibling_code_win(tab, st, preferred_buf)
  local first_sibling = nil
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if
      win ~= st.twin
      and win ~= st.cwin
      and not util.is_floating_win(win)
      and not is_dock_panel(win)
    then
      local buf = vim.api.nvim_win_get_buf(win)
      if preferred_buf and buf == preferred_buf then
        return win, true
      end
      if not first_sibling and not vim.wo[win].winfixbuf then
        first_sibling = win
      end
    end
  end
  return first_sibling, false
end

--- Clear `winfixbuf` and release managed Thread windows for a deleted Thread without
--- disturbing sibling windows in the same Tabpage.
---@param thread_id string
---@param tab integer
---@param opts? { fallback_buf?: integer, fallback_view?: table }
---@return integer|nil fallback_win
function M.release_deleted_thread(thread_id, tab, opts)
  opts = opts or {}
  if not vim.api.nvim_tabpage_is_valid(tab) then
    return nil
  end
  local st = state_by_tab[tab]
  if not st or st.active_thread_id ~= thread_id then
    return nil
  end

  local has_twin = util.is_valid_win_in_tab(st.twin, tab)
  local has_cwin = util.is_valid_win_in_tab(st.cwin, tab)
  local saved_fold = st.saved_fold
  local twin = st.twin
  local cwin = st.cwin

  if not has_twin and not has_cwin then
    st.active_thread_id = nil
    st.twin = nil
    st.cwin = nil
    st.saved_fold = nil
    return nil
  end

  if has_cwin then
    vim.wo[cwin].winfixbuf = false
    if #vim.api.nvim_tabpage_list_wins(tab) > 1 then
      pcall(vim.api.nvim_win_close, cwin, true)
      has_cwin = false
    end
  end

  local fallback_buf = opts.fallback_buf
  local valid_fallback_buf = fallback_buf and vim.api.nvim_buf_is_valid(fallback_buf)
  local sibling_win, sibling_matches_buf =
    find_sibling_code_win(tab, st, valid_fallback_buf and fallback_buf or nil)

  st.active_thread_id = nil
  st.twin = nil
  st.cwin = nil
  st.saved_fold = nil

  local keep_win = has_twin and twin or (has_cwin and cwin or nil)

  -- Reuse an existing sibling window if it already displays the fallback file or if there is
  -- no fallback file tab to place into `keep_win`, leaving sibling buffers untouched.
  if
    sibling_win
    and (sibling_matches_buf or not valid_fallback_buf)
    and keep_win
    and util.is_valid_win_in_tab(keep_win, tab)
    and #vim.api.nvim_tabpage_list_wins(tab) > 1
  then
    vim.wo[keep_win].winfixbuf = false
    pcall(vim.api.nvim_win_close, keep_win, true)
    return sibling_win
  end

  if keep_win and util.is_valid_win_in_tab(keep_win, tab) then
    util.clear_panel_window_opts(keep_win, saved_fold)
    local target_buf = valid_fallback_buf and fallback_buf or vim.api.nvim_create_buf(true, false)
    set_win_buf_safely(keep_win, target_buf)
    if valid_fallback_buf and type(opts.fallback_view) == "table" then
      vim.api.nvim_win_call(keep_win, function()
        pcall(vim.fn.winrestview, opts.fallback_view)
      end)
    end
    return keep_win
  end

  return sibling_win
end

---@param thread_id string|nil
---@param tabpage? integer
---@return boolean
function M.is_thread_visible(thread_id, tabpage)
  if not thread_id then
    return false
  end
  local st, tab = tab_state(tabpage)
  if st.active_thread_id ~= thread_id then
    return false
  end
  return util.is_valid_win_in_tab(st.twin, tab) or util.is_valid_win_in_tab(st.cwin, tab)
end

function M.reset()
  listener_disposables.dispose()
  listeners_bound = false
  if views_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, views_augroup)
    views_augroup = nil
  end
  for tab, st in pairs(state_by_tab) do
    if vim.api.nvim_tabpage_is_valid(tab) then
      if util.is_valid_win_in_tab(st.cwin, tab) and #vim.api.nvim_tabpage_list_wins(tab) > 1 then
        pcall(vim.api.nvim_win_close, st.cwin, true)
      end
      if util.is_valid_win_in_tab(st.twin, tab) then
        pcall(util.clear_panel_window_opts, st.twin, st.saved_fold)
      end
    end
  end
  state_by_tab = {}
end

return M
