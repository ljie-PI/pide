--- Top-level configuration and L4 composition root for pide.nvim.
local config = require("pide.config")
local lifecycle = require("pide.lifecycle")
local util = require("pide.util")

local M = {}

M.config = config.get()
M.normalize_command = config.normalize_command

local runner = lifecycle.new()
local registered = false
local pr_disposables = util.new_disposables()

local function register_module(name, mod_name, opts)
  opts = opts or {}
  runner.register({
    name = name,
    enable = opts.enable and function(cfg)
      return opts.enable(require(mod_name), cfg)
    end or nil,
    reset = function()
      local mod = require(mod_name)
      if opts.reset then
        opts.reset(mod)
      end
      mod.reset()
    end,
  })
end

local function configure_ui_actions()
  require("pide.ui").configure_actions({
    open_more_menu = function(thread_id)
      return require("pide.menus").open_more_menu(thread_id)
    end,
    open_model_picker = function(thread_id)
      return require("pide.menus").open_model_picker(thread_id)
    end,
    open_merge = function()
      return require("pide.keys").dispatch_key("m")
    end,
    toggle_comments = function()
      return require("pide.comments").toggle_dock()
    end,
    format_comments_badge = function(th)
      return require("pide.comments").winbar_segment(th)
    end,
    format_pr_badge = function(ws_id)
      return require("pide.pr").format_tabline_badge(ws_id)
    end,
    save_active_comment_editor = function()
      return require("pide.comments").save_active_editor()
    end,
    save_active_merge_editor = function()
      return require("pide.merge").save_active_editor()
    end,
    save_active_pr_editor = function()
      return require("pide.pr").save_active_editor()
    end,
  })
end

local function restore_workspace_domains(ws)
  if type(ws) ~= "table" or not ws.store then
    return {
      ok = false,
      domains = {},
      errors = { workspace = "invalid workspace" },
    }
  end
  local domain_order = {
    { name = "background", mod = "pide.background" },
    { name = "subagents", mod = "pide.subagents" },
    { name = "thread", mod = "pide.thread" },
    { name = "comments", mod = "pide.comments" },
    { name = "review", mod = "pide.review" },
  }
  local results = {}
  local errors = {}
  local ok_all = true

  for _, entry in ipairs(domain_order) do
    local ok_call, res, err = pcall(function()
      return require(entry.mod).restore_workspace(ws)
    end)
    if not ok_call then
      ok_all = false
      local msg = tostring(res)
      results[entry.name] = { ok = false, status = "load_failed", error = msg }
      errors[entry.name] = msg
    elseif err ~= nil then
      ok_all = false
      local msg = tostring(err)
      results[entry.name] = { ok = false, status = "load_failed", error = msg, data = res }
      errors[entry.name] = msg
    else
      results[entry.name] = { ok = true, status = "loaded", data = res }
    end
  end

  local summary = {
    ok = ok_all,
    domains = results,
    errors = errors,
  }
  ws.restore_result = summary
  return summary
end

local function configure_workspace()
  local workspace = require("pide.workspace")
  workspace.set_restore_provider(restore_workspace_domains)
  workspace.set_thread_status_provider(function(ws_id)
    return require("pide.thread").workspace_status(ws_id)
  end)
  workspace.set_active_tasks_provider(function(ws_id)
    local thread = require("pide.thread")
    local subagents = require("pide.subagents")
    local background = require("pide.background")

    local th_st = thread.workspace_status(ws_id)
    local active_threads = {}
    for _, item in ipairs(th_st.running) do
      table.insert(active_threads, item)
    end
    for _, item in ipairs(th_st.needs_input) do
      table.insert(active_threads, item)
    end

    local query_errors = {}
    if th_st.state == "load_failed" then
      table.insert(query_errors, "thread: " .. tostring(th_st.error or "load failed"))
    elseif th_st.state == "unloaded" then
      table.insert(query_errors, "thread: workspace not loaded")
    end

    local bg_state, bg_err = background.index_state(ws_id)
    if bg_state == "corrupt" then
      table.insert(query_errors, "background: " .. tostring(bg_err or "load failed"))
    end
    local sub_err = subagents.load_error(ws_id)
    if sub_err then
      table.insert(query_errors, "subagents: " .. tostring(sub_err))
    end

    return {
      threads = active_threads,
      subagents = subagents.active_runs(ws_id),
      background = background.active_tasks(ws_id),
      thread_state = th_st.state,
      query_failed = #query_errors > 0,
      query_errors = query_errors,
    }
  end)
end

local function configure_comments()
  require("pide.comments").configure({
    open_review_comment = function(c)
      return require("pide.review").open_for_comment(c)
    end,
    dispatch_review_comment = function(c)
      return require("pide.review").dispatch_comment_finding_subagent(c)
    end,
    format_review_badge = function(c)
      return require("pide.review").format_comment_dispatch_badge(c)
    end,
  })
end

-- Register domains bottom-up so enable runs bottom-up and reset_all runs top-down in exact reverse.
local function ensure_registered()
  if registered then
    return
  end
  registered = true

  register_module("workspace", "pide.workspace", {
    enable = function()
      configure_workspace()
    end,
  })
  register_module("background", "pide.background", {
    enable = function(m, cfg)
      m.setup(cfg.background)
    end,
  })
  register_module("subagents", "pide.subagents", {
    enable = function(m, cfg)
      m.setup(cfg.subagents)
    end,
  })
  register_module("thread", "pide.thread", {
    enable = function(m)
      m.enable()
    end,
  })
  register_module("ui", "pide.ui", {
    enable = function(m)
      m.enable()
      configure_ui_actions()
    end,
  })
  register_module("comments", "pide.comments", {
    enable = function(m)
      m.enable()
      configure_comments()
    end,
  })
  register_module("review", "pide.review", {
    enable = function(m)
      m.enable()
    end,
  })
  register_module("merge", "pide.merge", {
    enable = function(m)
      m.enable()
    end,
  })
  register_module("pr", "pide.pr", {
    enable = function(m, cfg)
      pr_disposables.dispose()
      m.setup(cfg.pr)
      pr_disposables.add(m.on_event(function()
        vim.schedule(function()
          pcall(vim.cmd, "redrawtabline")
        end)
      end))
    end,
    reset = function()
      pr_disposables.dispose()
    end,
  })
  register_module("menus", "pide.menus")
  register_module("keys", "pide.keys", {
    enable = function(m, cfg)
      m.setup(cfg.keys)
    end,
  })
end

---@param ws table
---@return table
function M.restore_workspace(ws)
  return restore_workspace_domains(ws)
end

---@param opts? table
---@return table
function M.setup(opts)
  local merged = config.apply(opts)
  M.config = merged
  ensure_registered()
  local ok, errs = runner.enable_all(merged)
  if not ok then
    error("pide.setup failed:\n  " .. table.concat(errs, "\n  "))
  end
  local workspace = require("pide.workspace")
  for _, list in ipairs({ workspace.list(), workspace.list_archived() }) do
    for _, ws in ipairs(list) do
      restore_workspace_domains(ws)
    end
  end
  return M.config
end

function M.reset_all()
  ensure_registered()
  local ok, errs = runner.reset_all()
  if not ok then
    error("pide.reset_all failed:\n  " .. table.concat(errs, "\n  "))
  end
end

return M
