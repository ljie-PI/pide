--- Per-Workspace flat buffer tabs, single two-layer tabline, and `active_ws_id` context.
local thread = require("pide.thread")
local thread_actions = require("pide.thread_actions")
local util = require("pide.util")
local views = require("pide.views")
local workspace = require("pide.workspace")

local M = {}

local tabs_by_ws = {}
local active_idx_by_ws = {}
local last_file_ws_by_tab = {}
local before_switch_hooks = {}
local tabline_augroup = nil

local function current_tab()
  return vim.api.nvim_get_current_tabpage()
end

local function current_ws_id()
  local ws = workspace.current()
  if ws then
    return ws.id
  end
  local last = last_file_ws_by_tab[current_tab()]
  if last and workspace.get(last) then
    return last
  end
  return nil
end

local function ensure_tab_list(ws_id)
  local list = tabs_by_ws[ws_id]
  if not list then
    list = {}
    tabs_by_ws[ws_id] = list
  end
  return list
end

local function find_tab(list, predicate)
  for idx, tab in ipairs(list) do
    if predicate(tab) then
      return idx
    end
  end
  return nil
end

local function close_floating_overlays()
  local tab = current_tab()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_config(win).relative ~= "" then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end
end

local function capture_tab_view(ws_id)
  local list = tabs_by_ws[ws_id]
  local idx = active_idx_by_ws[ws_id]
  local prev_tab = list and idx and list[idx] or nil
  if not prev_tab then
    return
  end
  if prev_tab.kind == "file" and vim.api.nvim_get_current_buf() == prev_tab.bufnr then
    prev_tab.view = vim.fn.winsaveview()
  elseif prev_tab.kind == "thread" then
    prev_tab.view = views.capture_thread_view_state()
  end
end

local function upsert_file_tab(ws_id, bufnr, saved_view)
  if not vim.api.nvim_buf_is_valid(bufnr) or vim.bo[bufnr].buftype ~= "" then
    return nil
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return nil
  end
  local list = ensure_tab_list(ws_id)
  local existing = find_tab(list, function(t)
    return t.kind == "file" and t.bufnr == bufnr
  end)
  if existing then
    if saved_view then
      list[existing].view = saved_view
    end
    return existing
  end
  table.insert(list, {
    kind = "file",
    bufnr = bufnr,
    path = name,
    label = vim.fn.fnamemodify(name, ":t"),
    ws_id = ws_id,
    view = saved_view,
  })
  return #list
end

local function upsert_thread_tab(ws_id, thread_id)
  local list = ensure_tab_list(ws_id)
  local existing = find_tab(list, function(t)
    return t.kind == "thread" and t.thread_id == thread_id
  end)
  if existing then
    return existing
  end
  table.insert(list, {
    kind = "thread",
    thread_id = thread_id,
    label = "pide://thread/" .. thread_id,
    ws_id = ws_id,
  })
  return #list
end

local function prune_wiped_buffer(bufnr)
  local changed = false
  for ws_id, list in pairs(tabs_by_ws) do
    for i = #list, 1, -1 do
      local tab = list[i]
      if (tab.kind == "file" or tab.kind == "diff") and tab.bufnr == bufnr then
        table.remove(list, i)
        local cur = active_idx_by_ws[ws_id]
        if cur then
          if #list == 0 then
            active_idx_by_ws[ws_id] = nil
          elseif cur > i then
            active_idx_by_ws[ws_id] = cur - 1
          elseif cur > #list then
            active_idx_by_ws[ws_id] = #list
          end
        end
        changed = true
      end
    end
  end
  if changed then
    pcall(vim.cmd, "redrawtabline")
  end
end

local function prune_closed_tabs()
  for tab in pairs(last_file_ws_by_tab) do
    if not vim.api.nvim_tabpage_is_valid(tab) then
      last_file_ws_by_tab[tab] = nil
    end
  end
end

local function capture_current_file_tab(ws_id)
  local buf = vim.api.nvim_get_current_buf()
  local idx = upsert_file_tab(ws_id, buf, vim.fn.winsaveview())
  if idx then
    active_idx_by_ws[ws_id] = idx
    last_file_ws_by_tab[current_tab()] = ws_id
  end
end

local function ensure_enabled()
  if tabline_augroup then
    return
  end
  vim.o.showtabline = 2
  vim.o.tabline = "%!v:lua.require'pide.tabline'.render()"
  tabline_augroup = vim.api.nvim_create_augroup("PideTabline", { clear = true })
  vim.api.nvim_create_autocmd("BufEnter", {
    group = tabline_augroup,
    callback = function(ev)
      local ws = workspace.current()
      if not ws or not vim.api.nvim_buf_is_valid(ev.buf) or vim.bo[ev.buf].buftype ~= "" then
        return
      end
      local name = vim.api.nvim_buf_get_name(ev.buf)
      if name ~= "" and util.is_path_within(name, ws.root) then
        local idx = upsert_file_tab(ws.id, ev.buf, nil)
        if idx then
          active_idx_by_ws[ws.id] = idx
          last_file_ws_by_tab[current_tab()] = ws.id
          vim.cmd("redrawtabline")
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = tabline_augroup,
    callback = function(ev)
      prune_wiped_buffer(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd("TabClosed", {
    group = tabline_augroup,
    callback = prune_closed_tabs,
  })
end

---@param ws_id string
---@param bufnr integer
---@return integer|nil
function M.register_file_tab(ws_id, bufnr)
  ensure_enabled()
  return upsert_file_tab(ws_id, bufnr, nil)
end

---@param opts table
---@return integer|nil, string|nil
function M.register_diff_tab(opts)
  ensure_enabled()
  local ws_id = opts.ws_id or current_ws_id()
  if not ws_id then
    return nil, "no active workspace"
  end
  local list = ensure_tab_list(ws_id)
  local id = opts.id or opts.label
  local existing = find_tab(list, function(t)
    return t.kind == "diff" and t.id == id
  end)
  if existing then
    list[existing].bufnr = opts.bufnr or list[existing].bufnr
    list[existing].open = opts.open or list[existing].open
    list[existing].label = opts.label or list[existing].label
    return existing, nil
  end
  table.insert(list, {
    kind = "diff",
    id = id,
    label = opts.label,
    ws_id = ws_id,
    bufnr = opts.bufnr,
    open = opts.open,
  })
  return #list, nil
end

local function make_thread_navigator(ws_id)
  return {
    open_thread = function(next_id, opts)
      return M.open_thread(next_id, opts)
    end,
    before_jump = function()
      capture_tab_view(ws_id)
    end,
  }
end

---@param idx integer
---@param ws_id? string
---@param opts? { focus?: "thread"|"composer" }
---@return table|nil, string|nil
function M.activate_tab(idx, ws_id, opts)
  ensure_enabled()
  local target_ws = ws_id or current_ws_id()
  if not target_ws then
    return nil, "no active workspace"
  end

  local cur_ws = workspace.current()
  if cur_ws and cur_ws.id ~= target_ws and workspace.get(target_ws) then
    local switched, switch_err = workspace.switch(target_ws)
    if not switched then
      return nil, switch_err
    end
  end

  local list = ensure_tab_list(target_ws)
  local next_tab = list[idx]
  if not next_tab then
    return nil, "invalid tab index: " .. tostring(idx)
  end

  close_floating_overlays()
  for _, hook in ipairs(before_switch_hooks) do
    pcall(hook, next_tab)
  end

  capture_tab_view(target_ws)

  if next_tab.kind == "thread" then
    local shown, err = views.show_thread(next_tab.thread_id, next_tab.view, opts)
    if not shown then
      return nil, err
    end
    thread_actions.attach(next_tab.thread_id, make_thread_navigator(target_ws))
  elseif next_tab.kind == "file" then
    local win = views.show_file(next_tab.bufnr, next_tab.view)
    if not win then
      return nil, "file buffer is no longer valid"
    end
    last_file_ws_by_tab[current_tab()] = next_tab.ws_id or target_ws
  elseif next_tab.kind == "diff" then
    local ok, err = views.show_diff(next_tab)
    if not ok then
      return nil, err
    end
  end

  active_idx_by_ws[target_ws] = idx
  vim.cmd("redrawtabline")
  return next_tab, nil
end

---@param thread_id? string
---@param opts? { create_new?: boolean, focus?: "thread"|"composer" }
---@return table|nil, string|nil
function M.open_thread(thread_id, opts)
  opts = opts or {}
  local ws = workspace.current()
  if not ws then
    return nil, "no active workspace"
  end

  ensure_enabled()
  capture_current_file_tab(ws.id)

  local th
  if opts.create_new then
    local created, err = thread.create({ ws_id = ws.id })
    if not created then
      return nil, err
    end
    th = created
  elseif thread_id then
    th = thread.get(thread_id)
    if not th then
      return nil, "unknown thread: " .. tostring(thread_id)
    end
  else
    local active_id = views.active_thread_id()
    th = active_id and thread.get(active_id) or nil
    if not th or th.ws_id ~= ws.id then
      local existing_threads = thread.list(ws.id)
      th = existing_threads[1]
    end
    if not th then
      local created, err = thread.create({ ws_id = ws.id })
      if not created then
        return nil, err
      end
      th = created
    end
  end

  local idx = upsert_thread_tab(ws.id, th.id)
  local tab, err = M.activate_tab(idx, ws.id, { focus = opts.focus })
  if not tab then
    return nil, err
  end
  return th, nil
end

---@return string|nil
function M.active_ws_id()
  local tab = current_tab()
  local cur_ws = workspace.current()
  local ws_id = cur_ws and cur_ws.id or nil
  local list = ws_id and tabs_by_ws[ws_id] or nil
  local active_idx = ws_id and active_idx_by_ws[ws_id] or nil
  local active_tab = list and active_idx and list[active_idx] or nil

  if
    active_tab
    and (active_tab.kind == "file" or active_tab.kind == "diff")
    and active_tab.ws_id
  then
    return active_tab.ws_id
  end
  local last_file_ws = last_file_ws_by_tab[tab]
  if last_file_ws and workspace.get(last_file_ws) then
    return last_file_ws
  end
  return ws_id
end

---@param ws_id? string
---@return table[]
function M.list_tabs(ws_id)
  local id = ws_id or current_ws_id()
  if not id then
    return {}
  end
  return ensure_tab_list(id)
end

---@param delta integer
---@return table|nil, string|nil
function M.cycle_tab(delta)
  ensure_enabled()
  local ws_id = current_ws_id()
  if not ws_id then
    return nil, "no active workspace"
  end
  local list = ensure_tab_list(ws_id)
  if #list == 0 then
    return nil, "no tabs"
  end
  local cur = active_idx_by_ws[ws_id] or 1
  local next_idx = ((cur - 1 + delta) % #list) + 1
  return M.activate_tab(next_idx, ws_id)
end

---@param idx integer
function M._click_tab(idx)
  M.activate_tab(idx)
end

---@return string
function M.render()
  local ws = workspace.current()
  local ws_id = ws and ws.id or current_ws_id()
  local list = ws_id and ensure_tab_list(ws_id) or {}
  local active_idx = ws_id and active_idx_by_ws[ws_id] or 1

  local left_parts = {}
  for idx, tab in ipairs(list) do
    local hl = (idx == active_idx) and "%#TabLineSel#" or "%#TabLine#"
    local label = tab.label
    if tab.kind == "thread" then
      local th = thread.get(tab.thread_id)
      label = th and string.format("%s (%s)", th.title, th.status) or tab.label
    elseif tab.kind == "file" and vim.api.nvim_buf_is_valid(tab.bufnr) then
      local mod = vim.bo[tab.bufnr].modified and " [+]" or ""
      label = (tab.label or "[No Name]") .. mod
    elseif tab.kind == "diff" then
      label = tab.label or "Diff"
    end
    table.insert(
      left_parts,
      string.format("%s%%%d@v:lua.require'pide.tabline'._click_tab@ %s %%X", hl, idx, label)
    )
  end

  local tab_count = #vim.api.nvim_list_tabpages()
  local cur_tab_nr = vim.fn.tabpagenr()
  local tab_indicator = tab_count > 1 and string.format(" [%d/%d]", cur_tab_nr, tab_count) or ""
  local right_label = ws
      and string.format("%s · %s%s", ws.name, ws.branch or "HEAD", tab_indicator)
    or ("pide" .. tab_indicator)

  return table.concat(left_parts, "") .. "%#TabLineFill#%=" .. "%#TabLine# " .. right_label .. " "
end

function M.enable()
  ensure_enabled()
end

---@param fn fun(next_tab: table)
function M.on_before_switch(fn)
  table.insert(before_switch_hooks, fn)
end

function M.reset()
  if tabline_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, tabline_augroup)
    tabline_augroup = nil
  end
  tabs_by_ws = {}
  active_idx_by_ws = {}
  last_file_ws_by_tab = {}
  before_switch_hooks = {}
end

return M
