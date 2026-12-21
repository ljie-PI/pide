--- Per-Workspace flat buffer tabs, single two-layer tabline, and `active_ws_id` context.
local buffers = require("pide.ui.buffers")
local tab_session = require("pide.ui.tab_session")
local thread = require("pide.thread")
local thread_actions = require("pide.ui.thread_actions")
local ui_actions = require("pide.ui.actions")
local util = require("pide.util")
local views = require("pide.ui.views")
local workspace = require("pide.workspace")

local M = {}

local tabs_by_ws = {}
local active_idx_by_ws = {}
local last_file_ws_by_tab = {}
local before_switch_emitter = util.new_emitter()
local after_switch_emitter = util.new_emitter()
local tabline_augroup = nil
local listener_disposables = util.new_disposables()
local in_switch = false
local extension_hooks = {}

---@param spec? { title_suffix?: fun(th: table): string|nil }
function M.set_extension_hooks(spec)
  extension_hooks = type(spec) == "table" and spec or {}
end

local function current_tab()
  return vim.api.nvim_get_current_tabpage()
end

local function current_ws_id()
  local ws = workspace.current()
  if ws then
    return ws.id
  end
  local last = last_file_ws_by_tab[current_tab()]
  local cached = last and workspace.get(last) or nil
  if cached and not cached.archived then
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

local capture_tab_view

local function make_thread_navigator(ws_id)
  return {
    open_thread = function(next_id, opts)
      return M.open_thread(next_id, opts)
    end,
    fork_and_open = function(tid, opts)
      return M.fork_and_open(tid, opts)
    end,
    before_jump = function()
      capture_tab_view(ws_id)
    end,
  }
end

local TAB_KINDS = {
  file = {
    owns_buf = true,
    owns_ws_context = true,
    capture_view = function(tab)
      return views.capture_file_view(tab.bufnr)
    end,
    activate = function(tab, target_ws)
      local win = views.show_file(tab.bufnr, tab.view)
      if not win then
        return false, "file buffer is no longer valid"
      end
      last_file_ws_by_tab[current_tab()] = tab.ws_id or target_ws
      return true, nil
    end,
    format_label = function(tab)
      if tab.bufnr and vim.api.nvim_buf_is_valid(tab.bufnr) then
        local mod = vim.bo[tab.bufnr].modified and " [+]" or ""
        return (tab.label or "[No Name]") .. mod
      end
      return tab.label or "[No Name]"
    end,
  },
  thread = {
    owns_buf = false,
    owns_ws_context = false,
    capture_view = function()
      return views.capture_thread_view_state()
    end,
    activate = function(tab, target_ws, opts)
      local shown, err = views.show_thread(tab.thread_id, tab.view, opts)
      if not shown then
        return false, err
      end
      thread_actions.attach(tab.thread_id, make_thread_navigator(target_ws))
      return true, nil
    end,
    format_label = function(tab)
      local th = thread.get(tab.thread_id)
      if not th then
        return tab.label
      end
      local suffix = type(extension_hooks.title_suffix) == "function"
          and extension_hooks.title_suffix(th)
        or nil
      local title = suffix and (th.title .. " · " .. suffix) or th.title
      return string.format("%s (%s)", title, th.status)
    end,
  },
  diff = {
    owns_buf = true,
    owns_ws_context = true,
    capture_view = function(tab)
      return tab.bufnr and views.capture_file_view(tab.bufnr) or tab.view
    end,
    activate = function(tab)
      return views.show_diff(tab)
    end,
    format_label = function(tab)
      return tab.label or "Diff"
    end,
  },
}

capture_tab_view = function(ws_id)
  local list = tabs_by_ws[ws_id]
  local idx = active_idx_by_ws[ws_id]
  local prev_tab = list and idx and list[idx] or nil
  local handler = prev_tab and TAB_KINDS[prev_tab.kind] or nil
  if handler then
    local saved = handler.capture_view(prev_tab)
    if saved ~= nil then
      prev_tab.view = saved
    end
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
    label = tab_session.thread_uri(thread_id),
    ws_id = ws_id,
  })
  return #list
end

local function prune_wiped_buffer(bufnr)
  local changed = false
  for ws_id, list in pairs(tabs_by_ws) do
    for i = #list, 1, -1 do
      local tab = list[i]
      local handler = TAB_KINDS[tab.kind]
      if handler and handler.owns_buf and tab.bufnr == bufnr then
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
  tab_session.prune_invalid_tabs(last_file_ws_by_tab)
end

local function capture_current_file_tab(ws_id)
  local buf = vim.api.nvim_get_current_buf()
  local idx = upsert_file_tab(ws_id, buf, views.capture_file_view(buf))
  if idx then
    active_idx_by_ws[ws_id] = idx
    last_file_ws_by_tab[current_tab()] = ws_id
  end
end

local function is_valid_fallback_tab(entry)
  if type(entry) ~= "table" then
    return false
  end
  if entry.kind == "thread" then
    return entry.thread_id ~= nil and thread.get(entry.thread_id) ~= nil
  end
  if entry.kind == "file" then
    return entry.bufnr ~= nil and vim.api.nvim_buf_is_valid(entry.bufnr)
  end
  if entry.kind == "diff" then
    return type(entry.open) == "function"
      or (entry.bufnr ~= nil and vim.api.nvim_buf_is_valid(entry.bufnr))
  end
  return false
end

local function select_fallback_tab(ws_id, preferred_idx)
  if not ws_id then
    return nil, nil
  end
  local list = tabs_by_ws[ws_id]
  if list and #list > 0 then
    local start_idx = preferred_idx and math.max(1, math.min(preferred_idx, #list)) or 1
    if is_valid_fallback_tab(list[start_idx]) then
      return start_idx, list[start_idx]
    end
    for i = start_idx - 1, 1, -1 do
      if is_valid_fallback_tab(list[i]) then
        return i, list[i]
      end
    end
    for i = start_idx + 1, #list do
      if is_valid_fallback_tab(list[i]) then
        return i, list[i]
      end
    end
  end
  local remaining_threads = thread.list(ws_id)
  if remaining_threads[1] then
    local idx = upsert_thread_tab(ws_id, remaining_threads[1].id)
    return idx, tabs_by_ws[ws_id][idx]
  end
  return nil, nil
end

local function prune_thread_tabs(tid)
  local ws_id = nil
  local preferred_idx = nil
  for w_id, list in pairs(tabs_by_ws) do
    for i = #list, 1, -1 do
      local item = list[i]
      if item.kind == "thread" and item.thread_id == tid then
        ws_id = ws_id or w_id
        local cur = active_idx_by_ws[w_id]
        table.remove(list, i)
        if cur then
          if #list == 0 then
            active_idx_by_ws[w_id] = nil
          elseif cur == i then
            preferred_idx = math.min(i, #list)
            active_idx_by_ws[w_id] = preferred_idx
          elseif cur > i then
            active_idx_by_ws[w_id] = cur - 1
          elseif cur > #list then
            active_idx_by_ws[w_id] = #list
          end
        end
      end
    end
  end
  return ws_id, preferred_idx
end

local function handle_thread_deleted(ev)
  local tid = ev and ev.thread_id
  if type(tid) ~= "string" or tid == "" then
    return
  end
  local pruned_ws_id, preferred_idx = prune_thread_tabs(tid)
  local ws_id = ev.ws_id or pruned_ws_id
  local affected_tabs = views.tabs_for_thread(tid)

  if #affected_tabs > 0 then
    local fallback_resolved = false
    local fallback_idx, fallback_tab = nil, nil
    local orig_tab = vim.api.nvim_get_current_tabpage()
    local orig_win = vim.api.nvim_get_current_win()

    in_switch = true
    pcall(function()
      for _, tab in ipairs(affected_tabs) do
        local visible = views.is_thread_visible(tid, tab)
        if not visible then
          views.clear_active_thread(tid, tab)
        else
          if not fallback_resolved then
            fallback_idx, fallback_tab = select_fallback_tab(
              ws_id,
              preferred_idx or (ws_id and active_idx_by_ws[ws_id] or nil)
            )
            fallback_resolved = true
          end
          local was_in_deleted_win = (tab == orig_tab) and views.is_managed_win(tid, tab, orig_win)
          local next_win
          if fallback_tab and fallback_tab.kind == "thread" then
            local switched = views.switch_visible_thread_in_tab(tab, fallback_tab.thread_id)
            if switched then
              thread_actions.attach(fallback_tab.thread_id, make_thread_navigator(ws_id))
              active_idx_by_ws[ws_id] = fallback_idx
              next_win = switched.twin
            else
              next_win = views.release_deleted_thread(tid, tab, {})
            end
          elseif fallback_tab and fallback_tab.kind == "file" then
            next_win = views.release_deleted_thread(tid, tab, {
              fallback_buf = fallback_tab.bufnr,
              fallback_view = fallback_tab.view,
            })
            active_idx_by_ws[ws_id] = fallback_idx
            last_file_ws_by_tab[tab] = fallback_tab.ws_id or ws_id
          elseif fallback_tab and fallback_tab.kind == "diff" then
            if fallback_tab.bufnr and vim.api.nvim_buf_is_valid(fallback_tab.bufnr) then
              next_win = views.release_deleted_thread(tid, tab, {
                fallback_buf = fallback_tab.bufnr,
                fallback_view = fallback_tab.view,
              })
              active_idx_by_ws[ws_id] = fallback_idx
              last_file_ws_by_tab[tab] = fallback_tab.ws_id or ws_id
            elseif tab == orig_tab and type(fallback_tab.open) == "function" then
              next_win = views.release_deleted_thread(tid, tab, {})
              if next_win and util.is_valid_win_in_tab(next_win, tab) then
                pcall(vim.api.nvim_set_current_win, next_win)
              end
              if pcall(fallback_tab.open, fallback_tab) then
                active_idx_by_ws[ws_id] = fallback_idx
                last_file_ws_by_tab[tab] = fallback_tab.ws_id or ws_id
                next_win = vim.api.nvim_get_current_win()
              end
            else
              next_win = views.release_deleted_thread(tid, tab, {})
            end
          else
            next_win = views.release_deleted_thread(tid, tab, {})
          end

          if tab == orig_tab then
            if was_in_deleted_win or not util.is_valid_win_in_tab(orig_win, tab) then
              if next_win and util.is_valid_win_in_tab(next_win, tab) then
                pcall(vim.api.nvim_set_current_win, next_win)
              end
            elseif util.is_valid_win_in_tab(orig_win, tab) then
              pcall(vim.api.nvim_set_current_win, orig_win)
            end
          end
        end
      end
    end)
    in_switch = false
  end

  buffers.drop(tid)
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    views.refresh_winbars(tab)
  end
  pcall(vim.cmd, "redrawtabline")
end

local function ensure_enabled()
  if tabline_augroup then
    return
  end
  vim.o.showtabline = 2
  vim.o.tabline = "%!v:lua.require'pide.ui'._render_tabline()"
  tabline_augroup = vim.api.nvim_create_augroup("PideTabline", { clear = true })
  vim.api.nvim_create_autocmd("BufLeave", {
    group = tabline_augroup,
    callback = function()
      if in_switch then
        return
      end
      local ws = workspace.current()
      if ws then
        capture_tab_view(ws.id)
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufEnter", {
    group = tabline_augroup,
    callback = function(ev)
      if in_switch then
        return
      end
      local ws = workspace.current()
      if not ws or not vim.api.nvim_buf_is_valid(ev.buf) then
        return
      end
      local name = vim.api.nvim_buf_get_name(ev.buf)
      if name == "" then
        return
      end
      local parsed = tab_session.parse_uri(name)
      local tid = parsed and (parsed.kind == "thread" or parsed.kind == "composer") and parsed.id
        or nil
      if tid then
        local th = thread.get(tid)
        if th and th.ws_id == ws.id then
          local idx = upsert_thread_tab(ws.id, tid)
          if idx then
            active_idx_by_ws[ws.id] = idx
            vim.cmd("redrawtabline")
          end
        end
        return
      end
      if vim.bo[ev.buf].buftype == "" and util.is_path_within(name, ws.root) then
        -- Keep the active Review diff tab selected when entering a Modified buffer inside review.
        if vim.b[ev.buf].pide_diff_source == "diff" then
          return
        end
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
  listener_disposables.add({
    tab_session.on_tab_closed(prune_closed_tabs),
    workspace.on_event(function(ev)
      if ev and ev.type == "workspace_archived" and ev.ws_id then
        for tab, id in pairs(last_file_ws_by_tab) do
          if id == ev.ws_id then
            last_file_ws_by_tab[tab] = nil
          end
        end
      elseif ev and ev.type == "workspace_status_changed" and ev.ws_id then
        local cur = workspace.current()
        if not cur or cur.id ~= ev.ws_id then
          return
        end
      end
      vim.schedule(function()
        pcall(vim.cmd, "redrawtabline")
      end)
    end),
    thread.on_event(function(ev)
      if not ev then
        return
      end
      if ev.type == "status_changed" then
        vim.schedule(function()
          pcall(vim.cmd, "redrawtabline")
        end)
      elseif ev.type == "thread_renamed" then
        if vim.in_fast_event() then
          vim.schedule(function()
            pcall(vim.cmd, "redrawtabline")
          end)
        else
          pcall(vim.cmd, "redrawtabline")
        end
      elseif ev.type == "thread_deleted" then
        if vim.in_fast_event() then
          vim.schedule(function()
            handle_thread_deleted(ev)
          end)
        else
          handle_thread_deleted(ev)
        end
      end
    end),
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

---@param ws_id string|nil
---@param idx integer|nil
function M.set_active_index(ws_id, idx)
  local target_ws = ws_id or current_ws_id()
  if not target_ws or not idx then
    return
  end
  local list = tabs_by_ws[target_ws]
  if list and list[idx] then
    active_idx_by_ws[target_ws] = idx
    pcall(vim.cmd, "redrawtabline")
  end
end

---@param ws_id string|nil
---@param id string
function M.set_active_diff_tab(ws_id, id)
  local target_ws = ws_id or current_ws_id()
  local list = target_ws and tabs_by_ws[target_ws] or nil
  if not list then
    return
  end
  local idx = find_tab(list, function(t)
    return t.kind == "diff" and t.id == id
  end)
  M.set_active_index(target_ws, idx)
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

  before_switch_emitter.emit(next_tab)
  views.close_floating_overlays()

  capture_tab_view(target_ws)

  local handler = TAB_KINDS[next_tab.kind]
  if not handler then
    return nil, "unsupported tab kind: " .. tostring(next_tab.kind)
  end
  in_switch = true
  local call_ok, ok, err = pcall(handler.activate, next_tab, target_ws, opts)
  in_switch = false
  if not call_ok then
    return nil, tostring(ok)
  end
  if not ok then
    return nil, err
  end

  active_idx_by_ws[target_ws] = idx
  vim.cmd("redrawtabline")
  after_switch_emitter.emit(next_tab)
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
  local target_ws_id = ws.id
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
    target_ws_id = th.ws_id
    if target_ws_id ~= ws.id and workspace.get(target_ws_id) then
      local switched, switch_err = workspace.switch(target_ws_id)
      if not switched then
        return nil, switch_err
      end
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

  local idx = upsert_thread_tab(target_ws_id, th.id)
  local tab, err = M.activate_tab(idx, target_ws_id, { focus = opts.focus })
  if not tab then
    return nil, err
  end
  return th, nil
end

---@param thread_id string|nil
---@param opts? table
---@return table|nil, string|nil
function M.fork_and_open(thread_id, opts)
  if not thread_id then
    util.notify("No active Thread to fork", vim.log.levels.WARN)
    return nil, "no active thread"
  end
  local child, err = thread.fork(thread_id, opts)
  if not child then
    local msg = err == "read_only" and "Workspace is read-only"
      or ("Fork failed: " .. tostring(err))
    util.notify(msg, vim.log.levels.WARN)
    return nil, err
  end
  M.open_thread(child.id)
  return child, nil
end

---@param opts? { thread_id?: string, create?: boolean }
---@return table|nil, string|nil
function M.resolve_active_thread(opts)
  opts = opts or {}
  if opts.thread_id then
    local explicit = thread.get(opts.thread_id)
    if not explicit then
      return nil, "unknown thread: " .. tostring(opts.thread_id)
    end
    return explicit, nil
  end
  local ws_id = M.active_ws_id()
  local ws = (ws_id and workspace.get(ws_id)) or workspace.current()
  if not ws then
    return nil, "no active workspace"
  end
  local active_id = views.active_thread_id()
  local th = active_id and thread.get(active_id) or nil
  if th and th.ws_id == ws.id then
    return th, nil
  end
  local list = thread.list(ws.id)
  if list[1] then
    return list[1], nil
  end
  if opts.create then
    return thread.create({ ws_id = ws.id })
  end
  return nil, "no active thread"
end

---@return string|nil
function M.active_ws_id()
  local tab = current_tab()
  local cur_ws = workspace.current()
  local ws_id = cur_ws and cur_ws.id or nil
  local list = ws_id and tabs_by_ws[ws_id] or nil
  local active_idx = ws_id and active_idx_by_ws[ws_id] or nil
  local active_tab = list and active_idx and list[active_idx] or nil

  local handler = active_tab and TAB_KINDS[active_tab.kind] or nil
  if handler and handler.owns_ws_context and active_tab.ws_id then
    return active_tab.ws_id
  end
  local last_file_ws = last_file_ws_by_tab[tab]
  local cached = last_file_ws and workspace.get(last_file_ws) or nil
  if cached and not cached.archived then
    return last_file_ws
  end
  return ws_id
end

---@param ws_id? string
---@return integer|nil, table|nil
function M.active_tab(ws_id)
  local id = ws_id or current_ws_id()
  if not id then
    return nil, nil
  end
  local idx = active_idx_by_ws[id]
  local list = tabs_by_ws[id]
  return idx, (list and idx) and list[idx] or nil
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

---@param idx integer
function M._click_thread_chip(idx)
  local ws_id = current_ws_id()
  if not ws_id then
    return
  end
  local list = thread.list(ws_id)
  local target = list[idx]
  if target then
    M.open_thread(target.id)
  end
end

local function short_base_label(base_ref)
  if type(base_ref) ~= "string" or base_ref == "" then
    return nil
  end
  if #base_ref == 40 and base_ref:match("^[0-9a-fA-F]+$") then
    return base_ref:sub(1, 7)
  end
  return base_ref
end

---@param ws table
---@param st? table
---@return string
function M.format_workspace_status(ws, st)
  local branch = (st and st.branch) or ws.branch or "HEAD"
  local parts = { util.escape_statusline(ws.name), "·", util.escape_statusline(branch) }

  local base = short_base_label((st and st.base_ref) or ws.base_name or ws.base_ref)
  if base and base ~= branch then
    table.insert(parts, "(" .. util.escape_statusline(base) .. ")")
  end

  if st == nil or st.status == "unknown" then
    table.insert(parts, "?")
    if ws.settled then
      table.insert(parts, "[settled]")
    end
    return table.concat(parts, " ")
  end

  local ahead = tonumber(st.ahead) or 0
  local behind = tonumber(st.behind) or 0
  if ahead > 0 and behind > 0 then
    table.insert(parts, string.format("↑%d/↓%d", ahead, behind))
  elseif ahead > 0 then
    table.insert(parts, string.format("↑%d", ahead))
  elseif behind > 0 then
    table.insert(parts, string.format("↓%d", behind))
  end

  if st.dirty then
    table.insert(parts, "*")
  end

  if st.status == "stale" or st.stale == true then
    table.insert(parts, "[stale]")
  end

  if ws.settled then
    table.insert(parts, "[settled]")
  end

  return table.concat(parts, " ")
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
    local handler = TAB_KINDS[tab.kind]
    local label = util.escape_statusline(handler and handler.format_label(tab) or (tab.label or ""))
    table.insert(
      left_parts,
      string.format("%s%%%d@v:lua.require'pide.ui'._click_tab@ %s %%X", hl, idx, label)
    )
  end

  local tab_count = #vim.api.nvim_list_tabpages()
  local cur_tab_nr = vim.fn.tabpagenr()
  local tab_indicator = tab_count > 1 and string.format(" [%d/%d]", cur_tab_nr, tab_count) or ""
  local right_label
  if ws then
    local st = workspace.get_cached_status(ws.id)
    local ws_label = M.format_workspace_status(ws, st)
    local pr_badge_fn = ui_actions.get("format_pr_badge")
    local pr_badge = nil
    if type(pr_badge_fn) == "function" then
      local ok_badge, formatted = pcall(pr_badge_fn, ws.id)
      if ok_badge and type(formatted) == "string" and formatted ~= "" then
        pr_badge = util.escape_statusline(formatted)
      end
    end
    if pr_badge then
      right_label = ws_label
        .. " · %0@v:lua.require'pide.ui'._click_pr_status@"
        .. pr_badge
        .. "%X"
        .. tab_indicator
    else
      right_label = ws_label .. tab_indicator
    end
    local other_settled = 0
    for _, item in ipairs(workspace.list_settled()) do
      if item.id ~= ws.id then
        other_settled = other_settled + 1
      end
    end
    if other_settled > 0 then
      right_label = right_label .. string.format(" · %d settled", other_settled)
    end
  else
    local settled_count = #workspace.list_settled()
    if settled_count > 0 then
      right_label = string.format("pide · %d settled%s", settled_count, tab_indicator)
    else
      right_label = "pide" .. tab_indicator
    end
  end

  return table.concat(left_parts, "") .. "%#TabLineFill#%=" .. "%#TabLine# " .. right_label .. " "
end

function M.enable()
  ensure_enabled()
end

---@param fn fun(next_tab: table)
---@return fun() unsubscribe
function M.on_before_switch(fn)
  return before_switch_emitter.on(fn)
end

---@param fn fun(next_tab: table)
---@return fun() unsubscribe
function M.on_after_switch(fn)
  return after_switch_emitter.on(fn)
end

function M.reset()
  listener_disposables.dispose()
  if tabline_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, tabline_augroup)
    tabline_augroup = nil
  end
  tabs_by_ws = {}
  active_idx_by_ws = {}
  last_file_ws_by_tab = {}
  before_switch_emitter.clear()
  after_switch_emitter.clear()
  in_switch = false
end

return M
