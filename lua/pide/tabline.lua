--- Per-Workspace flat buffer tabs, single two-layer tabline, and `active_ws_id` context.
local thread = require("pide.thread")
local views = require("pide.views")
local workspace = require("pide.workspace")

local M = {}

local tabs_by_ws = {}
local active_idx_by_ws = {}
local last_file_ws_id = nil
local before_switch_hooks = {}

local function current_ws_id()
  local ws = workspace.current()
  if ws then
    return ws.id
  end
  return last_file_ws_id
end

local function ensure_tab_list(ws_id)
  local list = tabs_by_ws[ws_id]
  if not list then
    list = {}
    tabs_by_ws[ws_id] = list
  end
  return list
end

local function find_file_tab(list, bufnr)
  for idx, tab in ipairs(list) do
    if tab.kind == "file" and tab.bufnr == bufnr then
      return idx
    end
  end
  return nil
end

local function find_thread_tab(list, thread_id)
  for idx, tab in ipairs(list) do
    if tab.kind == "thread" and tab.thread_id == thread_id then
      return idx
    end
  end
  return nil
end

local function capture_current_file_tab(ws_id)
  local buf = vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= "" then
    return
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" then
    return
  end
  local list = ensure_tab_list(ws_id)
  local existing = find_file_tab(list, buf)
  local cursor = vim.api.nvim_win_get_cursor(0)
  if existing then
    list[existing].cursor = cursor
    active_idx_by_ws[ws_id] = existing
    last_file_ws_id = ws_id
    return
  end
  table.insert(list, {
    kind = "file",
    bufnr = buf,
    path = name,
    label = vim.fn.fnamemodify(name, ":t"),
    ws_id = ws_id,
    center_mode = "code",
    cursor = cursor,
  })
  active_idx_by_ws[ws_id] = #list
  last_file_ws_id = ws_id
end

---@param ws_id string
---@param bufnr integer
---@return integer|nil
function M.register_file_tab(ws_id, bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  local list = ensure_tab_list(ws_id)
  local existing = find_file_tab(list, bufnr)
  if existing then
    return existing
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  table.insert(list, {
    kind = "file",
    bufnr = bufnr,
    path = name,
    label = name ~= "" and vim.fn.fnamemodify(name, ":t") or "[No Name]",
    ws_id = ws_id,
    center_mode = "code",
    cursor = { 1, 0 },
  })
  return #list
end

---@param idx integer
---@param ws_id? string
---@return table|nil, string|nil
function M.activate_tab(idx, ws_id)
  local target_ws = ws_id or current_ws_id()
  if not target_ws then
    return nil, "no active workspace"
  end
  local list = ensure_tab_list(target_ws)
  local next_tab = list[idx]
  if not next_tab then
    return nil, "invalid tab index: " .. tostring(idx)
  end

  for _, hook in ipairs(before_switch_hooks) do
    pcall(hook, next_tab)
  end

  local prev_idx = active_idx_by_ws[target_ws]
  local prev_tab = prev_idx and list[prev_idx] or nil
  if prev_tab and prev_tab.kind == "file" and vim.api.nvim_get_current_buf() == prev_tab.bufnr then
    prev_tab.cursor = vim.api.nvim_win_get_cursor(0)
  end

  active_idx_by_ws[target_ws] = idx
  if next_tab.kind == "thread" then
    local shown, err = views.show_thread(next_tab.thread_id)
    if not shown then
      return nil, err
    end
  elseif next_tab.kind == "file" then
    last_file_ws_id = next_tab.ws_id or target_ws
    views.show_file(next_tab.bufnr, next_tab.cursor)
  end

  vim.cmd("redrawtabline")
  return next_tab, nil
end

local function sync_active_thread_tab(thread_id)
  local th = thread.get(thread_id)
  if not th then
    return
  end
  local list = ensure_tab_list(th.ws_id)
  local idx = find_thread_tab(list, thread_id)
  if not idx then
    table.insert(list, {
      kind = "thread",
      thread_id = thread_id,
      label = "pide://thread/" .. thread_id,
      ws_id = th.ws_id,
    })
    idx = #list
  end
  active_idx_by_ws[th.ws_id] = idx
  vim.cmd("redrawtabline")
end

---@param thread_id? string
---@return table|nil, string|nil
function M.open_thread(thread_id)
  local ws = workspace.current()
  if not ws then
    return nil, "no active workspace"
  end

  views.set_on_thread_changed(sync_active_thread_tab)
  capture_current_file_tab(ws.id)

  local th
  if thread_id then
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

  local list = ensure_tab_list(ws.id)
  local idx = find_thread_tab(list, th.id)
  if not idx then
    table.insert(list, {
      kind = "thread",
      thread_id = th.id,
      label = "pide://thread/" .. th.id,
      ws_id = ws.id,
    })
    idx = #list
  end

  local tab, err = M.activate_tab(idx, ws.id)
  if not tab then
    return nil, err
  end
  return th, nil
end

--- Resolve active workspace context: file tabs use their own `ws_id`; Thread tabs fall back to the
--- most recent file tab's workspace so comment/file lookups stay consistent.
---@return string|nil
function M.active_ws_id()
  local ws_id = current_ws_id()
  if not ws_id then
    return last_file_ws_id
  end
  local list = tabs_by_ws[ws_id]
  local active_idx = active_idx_by_ws[ws_id]
  local active_tab = list and active_idx and list[active_idx] or nil
  if active_tab and active_tab.kind == "file" and active_tab.ws_id then
    return active_tab.ws_id
  end
  return last_file_ws_id or ws_id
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

function M._click_tab(idx)
  M.activate_tab(idx)
end

---@return string
function M.render()
  local ws = workspace.current()
  local ws_id = ws and ws.id or last_file_ws_id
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
  vim.o.showtabline = 2
  vim.o.tabline = "%!v:lua.require'pide.tabline'.render()"
end

---@param fn fun(next_tab: table)
function M.on_before_switch(fn)
  table.insert(before_switch_hooks, fn)
end

function M.reset()
  tabs_by_ws = {}
  active_idx_by_ws = {}
  last_file_ws_id = nil
  before_switch_hooks = {}
end

return M
