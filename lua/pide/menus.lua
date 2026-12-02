--- Thread-scoped Model/Thinking picker (`<leader>aM`) and winbar `⋯` actions menu.
local buffers = require("pide.buffers")
local floats = require("pide.floats")
local tabline = require("pide.tabline")
local thread = require("pide.thread")
local thread_actions = require("pide.thread_actions")
local util = require("pide.util")
local views = require("pide.views")

local M = {}

local THINKING_LEVELS = { "off", "minimal", "low", "medium", "high", "xhigh" }
local custom_actions = {}

---@param name string
---@param fn fun(ctx?: table)
function M.register_action(name, fn)
  custom_actions[name] = fn
end

---@param thread_id? string
---@return table|nil, string|nil
function M.open_model_picker(thread_id)
  local th = tabline.resolve_active_thread({ thread_id = thread_id })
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
  for _, level in ipairs(THINKING_LEVELS) do
    local active = (level == th.thinking) and " *" or ""
    table.insert(items, {
      kind = "thinking",
      level = level,
      label = "thinking: " .. level .. active,
    })
  end

  return floats.open_picker({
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
      views.refresh_winbars()
    end,
  }),
    nil
end

local function run_prompt_action(tid, label, fn)
  if not tid then
    util.notify("No active Thread", vim.log.levels.WARN)
    return
  end
  floats.open_input({
    relative = "editor",
    title = label .. " prompt",
    on_submit = function(text)
      local res, err = fn(tid, text)
      if not res then
        util.notify(label .. " failed: " .. tostring(err), vim.log.levels.WARN)
        return
      end
      buffers.sync_composer_from_thread(tid)
      views.refresh_winbars()
    end,
  })
end

local BUILTIN_MORE_HANDLERS = {
  new_thread = function()
    tabline.open_thread(nil, { create_new = true })
  end,
  fork = function(tid)
    thread_actions.fork_and_open(tid)
  end,
  merge = function()
    require("pide.merge_wizard").open()
  end,
  thread_tree = function(tid)
    require("pide.thread_tree").open({ thread_id = tid })
  end,
  model = function(tid)
    M.open_model_picker(tid)
  end,
  compact = function(tid)
    if not tid then
      util.notify("No active Thread", vim.log.levels.WARN)
      return
    end
    local res, err = thread.compact(tid)
    if not res then
      util.notify("Compact failed: " .. tostring(err), vim.log.levels.WARN)
      return
    end
    buffers.sync_composer_from_thread(tid)
    views.refresh_winbars()
  end,
  steer = function(tid)
    run_prompt_action(tid, "Steer", function(id, text)
      return thread.send(id, text, { steer = true })
    end)
  end,
  interrupt = function(tid)
    run_prompt_action(tid, "Interrupt", function(id, text)
      return thread.interrupt(id, text)
    end)
  end,
}

---@param thread_id? string
---@return table|nil, string|nil
function M.open_more_menu(thread_id)
  local th = tabline.resolve_active_thread({ thread_id = thread_id })
  local tid = th and th.id or nil
  local items = {
    { id = "new_thread", label = "New Thread" },
    { id = "fork", label = "Fork from current node" },
    { id = "merge", label = "Merge handoff" },
    { id = "steer", label = "Steer active run" },
    { id = "interrupt", label = "Interrupt & re-prompt" },
    { id = "compact", label = "Compact context" },
    { id = "thread_tree", label = "Thread Tree" },
    { id = "model", label = "Switch Model / Thinking" },
  }

  return floats.open_picker({
    title = "Thread Actions (⋯)",
    footer = "j/k move · Enter run · Esc close",
    items = items,
    on_select = function(item)
      local custom = custom_actions[item.id]
      if type(custom) == "function" then
        custom({ thread_id = tid })
        return
      end
      local builtin = BUILTIN_MORE_HANDLERS[item.id]
      if builtin then
        builtin(tid)
      else
        util.notify("Action not registered yet: " .. item.label, vim.log.levels.INFO)
      end
    end,
  }),
    nil
end

-- Statusline `%@` click handlers receive `(minwid, clicks, button, mods)`; discard them.
function M._open_model_picker()
  M.open_model_picker()
end

function M._open_more_menu()
  M.open_more_menu()
end

function M.reset()
  custom_actions = {}
end

return M
