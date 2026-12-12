--- Thread-scoped Model/Thinking picker (`<leader>aM`) and extensible winbar `⋯` actions menu.
local thread = require("pide.thread")
local ui = require("pide.ui")
local util = require("pide.util")

local M = {}

M.THINKING_LEVELS = thread.THINKING_LEVELS

---@class PideMenuContext
---@field thread_id? string
---@field thread? table

---@class PideMenuItemSpec
---@field id string
---@field label string
---@field key? string
---@field group? string
---@field order? number
---@field when? fun(ctx: PideMenuContext): boolean
---@field handler fun(ctx: PideMenuContext)

local GROUP_ORDER = {
  thread = 10,
  run = 20,
  view = 30,
  subagents = 40,
  review = 50,
  workspace = 60,
  pr = 70,
  other = 100,
}

local RESERVED_PICKER_KEYS = {
  j = true,
  k = true,
  q = true,
  ["<CR>"] = true,
  ["<Esc>"] = true,
  ["<Down>"] = true,
  ["<Up>"] = true,
}

local items_by_id = {}
local action_overrides = {}
local item_seq = 0

---@param thread_id? string
---@return table|nil, string|nil
function M.open_model_picker(thread_id)
  local th = ui.resolve_active_thread({ thread_id = thread_id })
  if not th then
    util.notify("No active Thread for model picker", vim.log.levels.WARN)
    return nil, "no active thread"
  end

  local items = { { header = true, label = "Model (" .. th.title .. ")" } }
  for _, m in ipairs(thread.available_models(th.id)) do
    local active = (m.id == th.model) and " *" or ""
    local prov = m.provider ~= "" and (m.provider .. "/") or ""
    table.insert(items, {
      kind = "model",
      provider = m.provider,
      model = m.id,
      label = prov .. m.id .. active,
    })
  end

  table.insert(items, { header = true, label = "Thinking Level" })
  for _, level in ipairs(M.THINKING_LEVELS) do
    local active = (level == th.thinking) and " *" or ""
    table.insert(items, {
      kind = "thinking",
      level = level,
      label = "thinking: " .. level .. active,
    })
  end

  return ui.floats.open_picker({
    title = "Model & Thinking · " .. th.title,
    footer = "j/k move · Enter apply to current Thread · Esc close",
    items = items,
    on_select = function(item)
      local ok, err
      if item.kind == "model" then
        ok, err = thread.set_model(th.id, item.provider, item.model)
      elseif item.kind == "thinking" then
        ok, err = thread.set_thinking(th.id, item.level)
      end
      if not ok then
        util.notify("Model update failed: " .. tostring(err), vim.log.levels.WARN)
        return
      end
      ui.refresh_winbars()
    end,
  }),
    nil
end

local function run_prompt_action(tid, label, fn)
  if not tid then
    util.notify("No active Thread", vim.log.levels.WARN)
    return
  end
  ui.floats.open_input({
    relative = "editor",
    title = label .. " prompt",
    on_submit = function(text)
      local res, err = fn(tid, text)
      if not res then
        util.notify(label .. " failed: " .. tostring(err), vim.log.levels.WARN)
        return
      end
      ui.sync_composer(tid)
      ui.refresh_winbars()
    end,
  })
end

---@param spec PideMenuItemSpec
function M.register_item(spec)
  assert(type(spec) == "table", "menu item spec must be a table")
  assert(type(spec.id) == "string" and spec.id ~= "", "menu item id must be a non-empty string")
  assert(
    type(spec.label) == "string" and spec.label ~= "",
    "menu item label must be a non-empty string"
  )
  assert(type(spec.handler) == "function", "menu item handler must be a function")
  assert(
    spec.key == nil or (type(spec.key) == "string" and spec.key ~= ""),
    "menu item key must be nil or a non-empty string"
  )
  assert(
    spec.group == nil or (type(spec.group) == "string" and spec.group ~= ""),
    "menu item group must be nil or a non-empty string"
  )
  assert(spec.order == nil or type(spec.order) == "number", "menu item order must be a number")
  assert(spec.when == nil or type(spec.when) == "function", "menu item when must be a function")

  local existing = items_by_id[spec.id]
  local seq = existing and existing.seq or (item_seq + 1)
  if not existing then
    item_seq = seq
  end

  items_by_id[spec.id] = {
    id = spec.id,
    key = spec.key,
    label = spec.label,
    group = spec.group or "other",
    order = spec.order or 1000,
    when = spec.when,
    handler = spec.handler,
    seq = seq,
  }
  action_overrides[spec.id] = nil
end

---@param name_or_spec string|PideMenuItemSpec
---@param fn? fun(ctx?: PideMenuContext)
function M.register_action(name_or_spec, fn)
  if type(name_or_spec) == "table" then
    M.register_item(name_or_spec)
    return
  end
  assert(
    type(name_or_spec) == "string" and name_or_spec ~= "",
    "action name must be a non-empty string"
  )
  assert(type(fn) == "function", "action handler must be a function")
  action_overrides[name_or_spec] = fn
end

local function register_default_items()
  local defaults = {
    {
      id = "new_thread",
      label = "New Thread",
      group = "thread",
      order = 10,
      handler = function()
        ui.open_thread(nil, { create_new = true })
      end,
    },
    {
      id = "fork",
      label = "Fork from current node",
      group = "thread",
      order = 20,
      handler = function(ctx)
        ui.fork_and_open(ctx.thread_id)
      end,
    },
    {
      id = "merge",
      label = "Merge handoff",
      group = "thread",
      order = 30,
      handler = function()
        require("pide.merge").open_wizard()
      end,
    },
    {
      id = "steer",
      label = "Steer active run",
      group = "run",
      order = 10,
      handler = function(ctx)
        run_prompt_action(ctx.thread_id, "Steer", function(id, text)
          return thread.send(id, text, { steer = true })
        end)
      end,
    },
    {
      id = "interrupt",
      label = "Interrupt & re-prompt",
      group = "run",
      order = 20,
      handler = function(ctx)
        run_prompt_action(ctx.thread_id, "Interrupt", function(id, text)
          return thread.interrupt(id, text)
        end)
      end,
    },
    {
      id = "compact",
      label = "Compact context",
      group = "run",
      order = 30,
      handler = function(ctx)
        local tid = ctx.thread_id
        if not tid then
          util.notify("No active Thread", vim.log.levels.WARN)
          return
        end
        local res, err = thread.compact(tid)
        if not res then
          util.notify("Compact failed: " .. tostring(err), vim.log.levels.WARN)
          return
        end
        ui.sync_composer(tid)
        ui.refresh_winbars()
      end,
    },
    {
      id = "thread_tree",
      label = "Thread Tree",
      group = "view",
      order = 10,
      handler = function(ctx)
        ui.open_thread_tree({ thread_id = ctx.thread_id })
      end,
    },
    {
      id = "model",
      label = "Switch Model / Thinking",
      group = "view",
      order = 20,
      handler = function(ctx)
        M.open_model_picker(ctx.thread_id)
      end,
    },
  }
  for _, spec in ipairs(defaults) do
    M.register_item(spec)
  end
end

local function compare_items(a, b)
  local ga = GROUP_ORDER[a.group] or 100
  local gb = GROUP_ORDER[b.group] or 100
  if ga ~= gb then
    return ga < gb
  end
  if a.group ~= b.group then
    return a.group < b.group
  end
  if a.order ~= b.order then
    return a.order < b.order
  end
  if a.seq ~= b.seq then
    return a.seq < b.seq
  end
  return a.id < b.id
end

local function is_visible(item, ctx)
  if item.when == nil then
    return true
  end
  local ok, visible = pcall(item.when, ctx)
  return ok and not not visible
end

local function resolve_items(ctx)
  local visible = {}
  for _, item in pairs(items_by_id) do
    if is_visible(item, ctx) then
      table.insert(visible, item)
    end
  end
  table.sort(visible, compare_items)
  return visible
end

---@param ctx? PideMenuContext
---@return table[]
function M.list_items(ctx)
  local out = {}
  for _, item in ipairs(resolve_items(ctx or {})) do
    table.insert(out, {
      id = item.id,
      key = item.key,
      label = item.label,
      group = item.group,
      order = item.order,
    })
  end
  return out
end

local function invoke_item(item, ctx)
  local fn = action_overrides[item.id] or item.handler
  if type(fn) == "function" then
    fn(ctx)
  else
    util.notify("Action not registered yet: " .. item.label, vim.log.levels.INFO)
  end
end

---@param thread_id? string
---@return table|nil, string|nil
function M.open_more_menu(thread_id)
  local th = ui.resolve_active_thread({ thread_id = thread_id })
  local tid = th and th.id or nil
  local ctx = { thread_id = tid, thread = th }
  local resolved = resolve_items(ctx)
  local picker_items = {}
  for _, item in ipairs(resolved) do
    local display = item.key and string.format("[%s] %s", item.key, item.label) or item.label
    table.insert(picker_items, {
      id = item.id,
      key = item.key,
      label = display,
      group = item.group,
      _entry = item,
    })
  end

  local handle = ui.floats.open_picker({
    title = "Thread Actions (⋯)",
    footer = "j/k move · Enter run · Esc close",
    items = picker_items,
    on_select = function(item)
      invoke_item(item._entry, ctx)
    end,
  })

  if handle and vim.api.nvim_buf_is_valid(handle.buf) then
    local map_opts = { buffer = handle.buf, silent = true, nowait = true }
    for _, item in ipairs(resolved) do
      if item.key and not RESERVED_PICKER_KEYS[item.key] then
        vim.keymap.set("n", item.key, function()
          if not handle.is_open() then
            return
          end
          handle.close({ restore_focus = true })
          invoke_item(item, ctx)
        end, map_opts)
      end
    end
  end

  return handle, nil
end

function M.reset()
  items_by_id = {}
  action_overrides = {}
  item_seq = 0
  register_default_items()
end

register_default_items()

return M
