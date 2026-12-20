--- Thread-scoped Model/Thinking picker (`<leader>aM`) and extensible winbar `⋯` actions menu.
local thread = require("pide.thread")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

---@class PideMenuContext
---@field thread_id? string
---@field thread? table
---@field ws_id? string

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

local items_by_id = {}
local item_seq = 0

local function watch_late_rejection(tid, delivery_id, label, queued)
  thread.watch_delivery(tid, delivery_id, {
    queued = queued == true,
    on_accepted = function()
      ui.refresh_winbars()
    end,
    on_rejected = function(ev)
      util.notify(label .. " failed: " .. tostring(ev.error), vim.log.levels.WARN)
      ui.sync_composer(tid)
      ui.refresh_winbars()
    end,
  })
end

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
  for _, level in ipairs(thread.get_available_thinking_levels(th.id)) do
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
      local delivery_id = res.delivery_id or (type(res.sent) == "table" and res.sent.delivery_id)
      local accepted = res.accepted == true
        or (type(res.sent) == "table" and res.sent.accepted == true)
      local is_queued = res.queued == true
        or (type(res.sent) == "table" and res.sent.queued == true)
      if delivery_id and not accepted then
        watch_late_rejection(tid, delivery_id, label, is_queued)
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
end

---@param spec PideMenuItemSpec
function M.register_action(spec)
  M.register_item(spec)
end

local function build_archive_confirm_items(preview)
  local items = {
    {
      header = true,
      label = string.format(
        "Active tasks in %s (%s)",
        preview.ws.name,
        workspace.format_active_tasks_summary(preview)
      ),
    },
  }
  for _, th in ipairs(preview.threads or {}) do
    table.insert(items, {
      header = true,
      label = string.format(
        "Thread: %s [%s]",
        tostring(th.title or th.id or "unknown"),
        tostring(th.status or "running")
      ),
    })
  end
  for _, run in ipairs(preview.subagents or {}) do
    local role = run.role and (" (" .. tostring(run.role) .. ")") or ""
    table.insert(items, {
      header = true,
      label = string.format(
        "Subagent: %s%s [%s]",
        tostring(run.run_id or run.id or "unknown"),
        role,
        tostring(run.status or "running")
      ),
    })
  end
  for _, bg in ipairs(preview.background or {}) do
    local cmd = bg.command or bg.cmd or bg.id or "unknown"
    if type(cmd) == "table" then
      cmd = table.concat(cmd, " ")
    end
    table.insert(items, {
      header = true,
      label = string.format("Background: %s [%s]", tostring(cmd), tostring(bg.status or "running")),
    })
  end
  table.insert(items, { action = "cancel", label = "Cancel (keep workspace active)" })
  table.insert(items, { action = "force", label = "Archive anyway (force)" })
  return items
end

---@param path? string
---@return table|nil, string|nil
function M.workspace_attach(path)
  local trimmed = type(path) == "string" and vim.trim(path) or ""
  if trimmed ~= "" then
    local ws, err = workspace.attach_external(trimmed)
    if not ws then
      util.notify("Attach workspace failed: " .. tostring(err), vim.log.levels.WARN)
      return nil, err
    end
    util.notify(
      string.format("Attached external workspace: %s (%s)", ws.name, ws.branch or "HEAD"),
      vim.log.levels.INFO
    )
    return ws, nil
  end
  return ui.floats.open_input({
    relative = "editor",
    title = "Attach External Workspace (path)",
    initial = vim.fn.getcwd(),
    on_submit = function(text)
      M.workspace_attach(text)
    end,
  }),
    nil
end

---@param new_name? string
---@param opts? { ws_id?: string }
---@return table|nil, string|nil
function M.workspace_rename(new_name, opts)
  opts = type(opts) == "table" and opts or {}
  local ws, ws_err = workspace.resolve(opts.ws_id, { writable = true })
  if not ws then
    util.notify("Rename workspace failed: " .. tostring(ws_err), vim.log.levels.WARN)
    return nil, ws_err
  end
  local trimmed = type(new_name) == "string" and vim.trim(new_name) or ""
  if trimmed ~= "" then
    local renamed, err = workspace.rename(ws.id, trimmed)
    if not renamed then
      util.notify("Rename workspace failed: " .. tostring(err), vim.log.levels.WARN)
      return nil, err
    end
    util.notify("Renamed workspace to: " .. renamed.name, vim.log.levels.INFO)
    return renamed, nil
  end
  local target_ws_id = ws.id
  return ui.floats.open_input({
    relative = "editor",
    title = "Rename Workspace",
    initial = ws.name,
    on_submit = function(text)
      M.workspace_rename(text, { ws_id = target_ws_id })
    end,
  }),
    nil
end

---@param opts? { force?: boolean, ws_id?: string }
---@return table|nil, string|nil
function M.workspace_archive(opts)
  opts = opts or {}
  local ws, ws_err = workspace.resolve(opts.ws_id, { writable = true })
  if not ws then
    util.notify("Archive workspace failed: " .. tostring(ws_err), vim.log.levels.WARN)
    return nil, ws_err
  end
  local preview, prev_err = workspace.preview_archive(ws.id)
  if not preview then
    util.notify("Archive workspace failed: " .. tostring(prev_err), vim.log.levels.WARN)
    return nil, prev_err
  end
  local needs_confirm = preview.has_active or preview.query_failed
  if needs_confirm and opts.force ~= true then
    util.notify(
      string.format(
        "Workspace %q has active tasks: %s",
        ws.name,
        workspace.format_active_tasks_summary(preview)
      ),
      vim.log.levels.WARN
    )
    local target_ws_id = ws.id
    return ui.floats.open_picker({
      title = "Archive Workspace · Active Tasks",
      footer = "j/k move · Enter confirm · Esc cancel",
      items = build_archive_confirm_items(preview),
      on_select = function(item)
        if item.action == "force" then
          M.workspace_archive({ force = true, ws_id = target_ws_id })
        end
      end,
    }),
      nil
  end

  if needs_confirm then
    util.notify(
      string.format(
        "Force-archiving %q with active tasks: %s",
        ws.name,
        workspace.format_active_tasks_summary(preview)
      ),
      vim.log.levels.WARN
    )
  end
  local archived, err = workspace.archive(ws.id, { force = opts.force == true })
  if not archived then
    util.notify("Archive workspace failed: " .. tostring(err), vim.log.levels.WARN)
    return nil, err
  end
  util.notify("Archived workspace: " .. archived.name, vim.log.levels.INFO)
  return archived, nil
end

---@param query? string
---@return table|nil, string|nil
function M.workspace_restore(query)
  local archived = workspace.list_archived()
  if #archived == 0 then
    util.notify("No archived workspaces", vim.log.levels.INFO)
    return nil, "no archived workspaces"
  end
  local target = type(query) == "string" and vim.trim(query) or ""
  if target ~= "" then
    local match = workspace.find_archived(target)
    if not match then
      util.notify("Archived workspace not found: " .. target, vim.log.levels.WARN)
      return nil, "archived workspace not found: " .. target
    end
    local restored, err = workspace.restore_archived(match.id)
    if not restored then
      util.notify("Restore workspace failed: " .. tostring(err), vim.log.levels.WARN)
      return nil, err
    end
    util.notify("Restored workspace: " .. restored.name, vim.log.levels.INFO)
    return restored, nil
  end

  local items = {}
  for _, ws in ipairs(archived) do
    table.insert(items, {
      ws_id = ws.id,
      label = string.format("%s (%s · %s)", ws.name, ws.kind, ws.branch or "HEAD"),
    })
  end
  return ui.floats.open_picker({
    title = "Restore Archived Workspace",
    footer = "j/k move · Enter restore · Esc close",
    items = items,
    on_select = function(item)
      M.workspace_restore(item.ws_id)
    end,
  }),
    nil
end

---@param branch? string
---@param opts? table
---@return table|nil, string|nil
function M.worktree_handoff(branch, opts)
  opts = opts or {}
  local th
  if opts.source_thread_id ~= nil then
    th = util.non_empty(opts.source_thread_id) and thread.get(opts.source_thread_id) or nil
    if not th then
      local msg = "source thread not found: " .. tostring(opts.source_thread_id)
      util.notify("Worktree handoff failed: " .. msg, vim.log.levels.WARN)
      return nil, msg
    end
  else
    th = ui.resolve_active_thread({ thread_id = opts.thread_id })
    if not th then
      util.notify("No active Thread for worktree handoff", vim.log.levels.WARN)
      return nil, "no active thread"
    end
  end

  local trimmed = type(branch) == "string" and vim.trim(branch) or ""
  if trimmed ~= "" then
    local handoff_opts = vim.tbl_extend("force", opts, {
      source_thread_id = th.id,
      branch = trimmed,
    })
    local res, err = require("pide.merge").handoff_to_worktree(handoff_opts)
    if not res then
      util.notify("Worktree handoff failed: " .. tostring(err), vim.log.levels.WARN)
      return nil, err
    end
    if res.start_pending and res.send_result and res.send_result.delivery_id then
      watch_late_rejection(
        res.thread.id,
        res.send_result.delivery_id,
        "Worktree handoff",
        res.send_result.queued == true
      )
      util.notify(
        string.format(
          "Created Managed worktree %s (%s) with Thread %s (awaiting prompt confirmation)",
          res.workspace.name,
          res.worktree.branch or "HEAD",
          res.thread.title
        ),
        vim.log.levels.INFO
      )
      return res, nil
    end
    util.notify(
      string.format(
        "Created Managed worktree %s (%s) with execution Thread %s",
        res.workspace.name,
        res.worktree.branch or "HEAD",
        res.thread.title
      ),
      vim.log.levels.INFO
    )
    return res, nil
  end

  local slug = (th.title or th.id):lower():gsub("[^a-z0-9]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  local initial_branch = "pide/" .. (slug ~= "" and slug or "handoff")
  local pinned_opts = vim.tbl_extend("force", opts, { source_thread_id = th.id })
  return ui.floats.open_input({
    relative = "editor",
    title = "Handoff Thread to Managed Worktree (branch)",
    initial = initial_branch,
    on_submit = function(text)
      M.worktree_handoff(text, pinned_opts)
    end,
  }),
    nil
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
    {
      id = "attach_image",
      label = "Attach image",
      group = "view",
      order = 30,
      handler = function(ctx)
        ui.open_image_picker(ctx.thread_id)
      end,
    },
    {
      id = "plan",
      label = "Plan view",
      group = "view",
      order = 40,
      handler = function(ctx)
        ui.open_plan_view({ thread_id = ctx.thread_id })
      end,
    },
    {
      id = "create_subagent",
      label = "Create subagent",
      group = "subagents",
      order = 10,
      handler = function(ctx)
        ui.open_subagent_create({ parent_thread_id = ctx.thread_id })
      end,
    },
    {
      id = "split_skill",
      key = "s",
      label = "Split skill (spawn subagent)",
      group = "subagents",
      order = 20,
      handler = function(ctx)
        ui.open_subagent_create({
          parent_thread_id = ctx.thread_id,
          split_skill = true,
        })
      end,
    },
    {
      id = "review_scope",
      label = "Review scope",
      group = "review",
      order = 10,
      handler = function()
        require("pide.review").open_scope_picker()
      end,
    },
    {
      id = "workspace_attach",
      label = "Attach External Workspace",
      group = "workspace",
      order = 10,
      handler = function()
        M.workspace_attach()
      end,
    },
    {
      id = "workspace_rename",
      label = "Rename Workspace",
      group = "workspace",
      order = 20,
      handler = function(ctx)
        M.workspace_rename(nil, { ws_id = ctx.ws_id })
      end,
    },
    {
      id = "workspace_archive",
      label = "Archive Workspace",
      group = "workspace",
      order = 30,
      handler = function(ctx)
        M.workspace_archive({ ws_id = ctx.ws_id })
      end,
    },
    {
      id = "workspace_restore",
      label = "Restore Archived Workspace",
      group = "workspace",
      order = 40,
      handler = function()
        M.workspace_restore()
      end,
    },
    {
      id = "workspace_handoff",
      label = "Handoff Thread to Managed Worktree",
      group = "workspace",
      order = 50,
      handler = function(ctx)
        M.worktree_handoff(nil, { thread_id = ctx.thread_id })
      end,
    },
    {
      id = "create_pr",
      label = "Create PR",
      group = "pr",
      order = 10,
      handler = function(ctx)
        require("pide.pr").create(ctx.ws_id)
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

---@param thread_id? string
---@return table|nil, string|nil
function M.open_more_menu(thread_id)
  local th = ui.resolve_active_thread({ thread_id = thread_id })
  local tid = th and th.id or nil
  local ws_id = (th and th.ws_id) or (workspace.current() and workspace.current().id) or nil
  local ctx = { thread_id = tid, thread = th, ws_id = ws_id }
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

  return ui.floats.open_picker({
    title = "Thread Actions (⋯)",
    footer = "j/k move · Enter run · Esc close",
    items = picker_items,
    on_select = function(item)
      item._entry.handler(ctx)
    end,
  }),
    nil
end

function M.reset()
  items_by_id = {}
  item_seq = 0
  register_default_items()
end

register_default_items()

return M
