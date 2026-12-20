--- Plan item to unified subagent creation adapter and parallel unblocked fan-out.
local subagent_create = require("pide.ui.subagent_create")
local tabline = require("pide.ui.tabline")
local thread = require("pide.thread")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local NON_DISPATCHABLE_STATUSES = {
  delegated = "already_delegated",
  done = "item_not_dispatchable",
  dropped = "item_not_dispatchable",
}

local function format_item_title(item)
  return string.format("Plan [%s]: %s", item.id, util.truncate_display_width(item.title, 40))
end

local function format_item_label(item)
  return string.format("[%s] %s", item.id, item.title)
end

local function build_item_instructions(plan, item, completion, extra)
  local lines = { string.format("[Plan rev=%d]", plan.revision) }
  if util.non_empty(plan.goal) then
    table.insert(lines, "Plan goal: " .. vim.trim(plan.goal))
  end
  table.insert(lines, string.format("Plan item: [%s] %s", item.id, item.title))
  if util.non_empty(completion) then
    table.insert(lines, "Completion: " .. vim.trim(completion))
  end
  if type(item.blocked_by) == "table" and #item.blocked_by > 0 then
    table.insert(lines, "Dependencies: " .. table.concat(item.blocked_by, ", "))
  end

  local latest = type(item.steps) == "table" and item.steps[#item.steps] or nil
  if type(latest) == "table" then
    if util.non_empty(latest.brief) then
      table.insert(lines, "Brief: " .. vim.trim(latest.brief))
    end
    if util.non_empty(latest.summary) then
      table.insert(lines, "Latest summary: " .. vim.trim(latest.summary))
    end
    if type(latest.refs) == "table" then
      if type(latest.refs.files) == "table" and #latest.refs.files > 0 then
        table.insert(lines, "Referenced files: " .. table.concat(latest.refs.files, ", "))
      end
      if type(latest.refs.specs) == "table" and #latest.refs.specs > 0 then
        table.insert(lines, "Referenced specs: " .. table.concat(latest.refs.specs, ", "))
      end
    end
  end

  if util.non_empty(extra) then
    table.insert(lines, "")
    table.insert(lines, extra)
  end
  return table.concat(lines, "\n")
end

local function build_item_attachments(plan, item, extra_attachments)
  local attachments = {
    {
      kind = "plan",
      id = item.id,
      revision = tostring(plan.revision),
      note = string.format("Plan item %s: %s", item.id, item.title),
    },
  }
  if type(extra_attachments) == "table" then
    for _, att in ipairs(extra_attachments) do
      if type(att) == "table" then
        table.insert(attachments, vim.deepcopy(att))
      end
    end
  end
  return attachments
end

local function resolve_thread_and_workspace(thread_id)
  local th
  if util.non_empty(thread_id) then
    th = thread.get(thread_id)
    if not th then
      return nil, nil, "unknown thread: " .. tostring(thread_id)
    end
  else
    th = tabline.resolve_active_thread()
    if not th then
      return nil, nil, "no active thread"
    end
  end
  local ws = workspace.get(th.ws_id)
  if not ws then
    return nil, nil, "unknown workspace: " .. tostring(th.ws_id)
  end
  return th, ws, nil
end

local function normalize_ws_spec(raw)
  if type(raw) == "table" then
    return vim.deepcopy(raw)
  end
  if type(raw) == "string" then
    return { mode = raw }
  end
  return { mode = "worktree" }
end

---@param thread_id string
---@param item_id string
---@param opts? table
---@return PideSubagentCreateOpts|nil, string|nil
function M.build_create_opts(thread_id, item_id, opts)
  opts = opts or {}
  local th, ws, res_err = resolve_thread_and_workspace(thread_id)
  if not th then
    return nil, res_err
  end

  local plan = thread.get_plan(th.id)
  if not plan then
    return nil, "thread has no plan"
  end

  local item = thread.find_plan_item(plan, item_id)
  if not item then
    return nil, "unknown plan item: " .. tostring(item_id)
  end

  local latest = type(item.steps) == "table" and item.steps[#item.steps] or nil
  local completion = util.non_empty(opts.completion)
    or util.non_empty(item.completion)
    or (type(latest) == "table" and util.non_empty(latest.completion) or nil)

  local ws_spec = normalize_ws_spec(opts.workspace)
  local spawn_opts = type(opts.spawn_opts) == "table" and vim.deepcopy(opts.spawn_opts) or {}
  local goal = util.non_empty(opts.goal) or string.format("[%s] %s", item.id, item.title)
  local dedupe_key = util.non_empty(opts.dedupe_key)
    or string.format("plan_item:%s:%s:rev%d", th.id, item.id, plan.revision)

  return {
    parent_thread_id = th.id,
    source_workspace_id = ws.id,
    execution_workspace_id = util.non_empty(opts.execution_workspace_id),
    title = util.non_empty(opts.title) or format_item_title(item),
    source = {
      kind = "plan_item",
      thread_id = th.id,
      item_id = item.id,
      ws_id = ws.id,
    },
    task = {
      goal = goal,
      completion = completion,
      role = util.non_empty(opts.role) or "worker",
      instructions = build_item_instructions(plan, item, completion, opts.instructions),
      context_mode = util.non_empty(opts.context_mode) or "fresh",
      fork_entry_id = util.non_empty(opts.fork_entry_id),
      source_thread_id = th.id,
      attachments = build_item_attachments(plan, item, opts.attachments),
      workspace = ws_spec,
      tools = type(opts.tools) == "table" and vim.deepcopy(opts.tools) or nil,
      skills = type(opts.skills) == "table" and vim.deepcopy(opts.skills) or nil,
      model = util.non_empty(opts.model),
      thinking = util.non_empty(opts.thinking),
      foreground = opts.foreground == true,
      dedupe_key = dedupe_key,
    },
    spawn_opts = spawn_opts,
    on_cancel = opts.on_cancel,
  },
    nil
end

---@param thread_id string
---@param item_id string
---@param opts? table
---@return table|nil, string|nil
function M.open_item(thread_id, item_id, opts)
  opts = opts or {}
  local th, ws, res_err = resolve_thread_and_workspace(thread_id)
  if not th then
    util.notify("Plan dispatch failed: " .. tostring(res_err), vim.log.levels.WARN)
    return nil, res_err
  end
  if workspace.is_read_only(ws.id) then
    util.notify("Workspace is read-only", vim.log.levels.WARN)
    return nil, "read_only"
  end

  local plan = thread.get_plan(th.id)
  if not plan then
    util.notify("Thread has no plan", vim.log.levels.WARN)
    return nil, "thread has no plan"
  end

  local item = thread.find_plan_item(plan, item_id)
  if not item then
    local err = "unknown plan item: " .. tostring(item_id)
    util.notify("Plan dispatch failed: " .. err, vim.log.levels.WARN)
    return nil, err
  end

  local block_code = NON_DISPATCHABLE_STATUSES[item.status]
  if block_code then
    local msg = item.status == "delegated"
        and string.format("Plan item [%s] is already delegated", item.id)
      or string.format("Plan item [%s] cannot be dispatched (status=%s)", item.id, item.status)
    util.notify(msg, vim.log.levels.WARN)
    return nil, block_code
  end

  local create_opts, build_err = M.build_create_opts(th.id, item.id, opts)
  if not create_opts then
    util.notify("Plan dispatch failed: " .. tostring(build_err), vim.log.levels.WARN)
    return nil, build_err
  end

  local user_on_spawn = opts.on_spawn
  create_opts.on_spawn = function(res)
    local delegated, del_err =
      thread.delegate_plan_item(th.id, item.id, res.run.run_id, res.thread.id, {
        sync_doc = opts.sync_doc,
      })
    if delegated then
      res.plan_item = delegated
    else
      res.delegation_error = del_err
      util.notify(
        string.format(
          "Subagent spawned, but delegating [%s] failed: %s",
          item.id,
          tostring(del_err)
        ),
        vim.log.levels.WARN
      )
    end
    if type(user_on_spawn) == "function" then
      user_on_spawn(res)
    end
  end

  return subagent_create.open(create_opts)
end

local function should_sync_plan_doc_after_batch(th, opts)
  if opts.sync_doc == true then
    return true
  end
  if opts.sync_doc == false then
    return false
  end
  local abs_path = thread.plan_doc_path(th.id)
  return th.plan_doc_revision ~= nil or (abs_path ~= nil and vim.fn.filereadable(abs_path) == 1)
end

---@param thread_id? string|table
---@param opts? table
---@return PideSubagentCreateOpts|nil, string|nil
function M.build_fanout_opts(thread_id, opts)
  if type(thread_id) == "table" and opts == nil then
    opts = thread_id
    thread_id = opts.thread_id
  end
  opts = opts or {}

  local th, ws, res_err = resolve_thread_and_workspace(thread_id)
  if not th then
    return nil, res_err
  end

  local plan = thread.get_plan(th.id)
  if not plan then
    return nil, "thread has no plan"
  end

  local ready = thread.ready_plan_items(plan)
  if #ready == 0 then
    return nil, "no_ready_items"
  end

  local ws_spec = normalize_ws_spec(opts.workspace)
  local item_opts = vim.tbl_extend("force", {}, opts, {
    workspace = ws_spec,
    foreground = false,
  })
  item_opts.instructions = nil

  local task_packages = {}
  local item_ids = {}
  for _, item in ipairs(ready) do
    local create_opts, build_err = M.build_create_opts(th.id, item.id, item_opts)
    if not create_opts then
      return nil, build_err
    end
    table.insert(item_ids, item.id)
    table.insert(task_packages, {
      task = create_opts.task,
      title = create_opts.title,
      label = format_item_label(item),
      meta = {
        item_id = item.id,
      },
    })
  end

  local spawn_opts = type(opts.spawn_opts) == "table" and vim.deepcopy(opts.spawn_opts) or {}
  return {
    parent_thread_id = th.id,
    source_workspace_id = ws.id,
    float_title = string.format("Dispatch Unblocked Plan Steps (%d)", #task_packages),
    source = {
      kind = "plan_fanout",
      thread_id = th.id,
      item_ids = item_ids,
      ws_id = ws.id,
    },
    task = {
      role = util.non_empty(opts.role) or "worker",
      context_mode = util.non_empty(opts.context_mode) or "fresh",
      fork_entry_id = util.non_empty(opts.fork_entry_id),
      source_thread_id = th.id,
      workspace = ws_spec,
      tools = type(opts.tools) == "table" and vim.deepcopy(opts.tools) or nil,
      skills = type(opts.skills) == "table" and vim.deepcopy(opts.skills) or nil,
      model = util.non_empty(opts.model),
      thinking = util.non_empty(opts.thinking),
      instructions = util.non_empty(opts.instructions),
      foreground = false,
    },
    task_packages = task_packages,
    spawn_opts = spawn_opts,
    on_cancel = opts.on_cancel,
  },
    nil
end

---@param thread_id? string|table
---@param opts? table
---@return table|nil, string|nil
function M.dispatch_unblocked(thread_id, opts)
  if type(thread_id) == "table" and opts == nil then
    opts = thread_id
    thread_id = opts.thread_id
  end
  opts = opts or {}

  local th, ws, res_err = resolve_thread_and_workspace(thread_id)
  if not th then
    util.notify("Plan parallel dispatch failed: " .. tostring(res_err), vim.log.levels.WARN)
    return nil, res_err
  end
  if workspace.is_read_only(ws.id) then
    util.notify("Workspace is read-only", vim.log.levels.WARN)
    return nil, "read_only"
  end

  local fanout_opts, build_err = M.build_fanout_opts(th.id, opts)
  if not fanout_opts then
    if build_err == "no_ready_items" then
      util.notify("No unblocked plan items to dispatch", vim.log.levels.INFO)
    else
      util.notify("Plan parallel dispatch failed: " .. tostring(build_err), vim.log.levels.WARN)
    end
    return nil, build_err
  end

  local user_on_spawn = opts.on_spawn
  fanout_opts.on_spawn = function(fanout_res)
    local dispatched = {}
    local errors = {}

    for _, err_entry in ipairs(fanout_res.errors or {}) do
      table.insert(errors, {
        item_id = err_entry.meta and err_entry.meta.item_id or nil,
        run_id = err_entry.run_id,
        error = err_entry.error,
      })
    end

    for _, entry in ipairs(fanout_res.spawned or {}) do
      local item_id = entry.meta and entry.meta.item_id or nil
      local delegated, del_err = thread.delegate_plan_item(
        th.id,
        item_id,
        entry.run.run_id,
        entry.thread.id,
        { sync_doc = false }
      )
      if not delegated then
        table.insert(errors, {
          item_id = item_id,
          run_id = entry.run.run_id,
          thread_id = entry.thread.id,
          error = del_err,
        })
      else
        table.insert(dispatched, {
          item = delegated,
          item_id = item_id,
          run = entry.run,
          thread = entry.thread,
          task_package = entry.task_package,
        })
      end
    end

    if #dispatched > 0 and should_sync_plan_doc_after_batch(th, opts) then
      thread.sync_plan_doc(th.id)
    end

    if #dispatched > 0 and #errors == 0 then
      util.notify(
        string.format("Dispatched %d unblocked plan item(s) in parallel", #dispatched),
        vim.log.levels.INFO
      )
    elseif #dispatched > 0 then
      util.notify(
        string.format("Dispatched %d unblocked plan item(s) (%d failed)", #dispatched, #errors),
        vim.log.levels.WARN
      )
    elseif #errors > 0 then
      util.notify(
        string.format("Plan parallel dispatch failed (%d error(s))", #errors),
        vim.log.levels.WARN
      )
    end

    local result = {
      thread_id = th.id,
      dispatched = dispatched,
      spawned = fanout_res.spawned,
      errors = errors,
      count = #dispatched,
    }
    if type(user_on_spawn) == "function" then
      user_on_spawn(result)
    end
    return result
  end

  local handle, open_err = subagent_create.open_fanout(fanout_opts)
  if not handle then
    return nil, open_err
  end
  if opts.confirm == true then
    return handle.submit({ interactive = false })
  end
  return handle, nil
end

return M
