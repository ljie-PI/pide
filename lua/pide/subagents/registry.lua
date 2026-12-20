--- Active and completed subagent run registry and lifecycle event emitter.
local budget = require("pide.subagents.budget")
local util = require("pide.util")

local M = {}

local runs_by_id = {}
local run_order = {}
local by_exec_ws = {}
local by_source_ws = {}
local by_child_thread = {}
local events = util.new_emitter()

local function child_index_remove(thread_id, run_id)
  if type(thread_id) == "string" and thread_id ~= "" and by_child_thread[thread_id] == run_id then
    by_child_thread[thread_id] = nil
  end
end

local function child_index_add(thread_id, run_id)
  if type(thread_id) == "string" and thread_id ~= "" then
    by_child_thread[thread_id] = run_id
  end
end

local function index_add(index, ws_id, run_id)
  if type(ws_id) ~= "string" or ws_id == "" then
    return
  end
  local bucket = index[ws_id]
  if not bucket then
    bucket = {}
    index[ws_id] = bucket
  end
  bucket[run_id] = true
end

local function index_remove(index, ws_id, run_id)
  if type(ws_id) ~= "string" or ws_id == "" then
    return
  end
  local bucket = index[ws_id]
  if not bucket then
    return
  end
  bucket[run_id] = nil
  if next(bucket) == nil then
    index[ws_id] = nil
  end
end

---@param status string|nil
---@return boolean
function M.is_active_status(status)
  return budget.is_active_status(status)
end

---@param status string|nil
---@return boolean
function M.is_terminal_status(status)
  return budget.is_terminal_status(status)
end

---@param run table
---@param to_status string
---@param opts? { reason?: string|nil, partial?: boolean|nil }
---@return boolean, string|nil
function M.transition(run, to_status, opts)
  return budget.transition(run, to_status, opts)
end

---@param run table
---@return table
function M.put(run)
  assert(type(run) == "table", "registry.put expects a run table")
  assert(
    type(run.run_id) == "string" and run.run_id ~= "",
    "registry.put expects a non-empty run_id"
  )

  local existing = runs_by_id[run.run_id]
  if existing then
    index_remove(by_exec_ws, existing.execution_workspace_id, run.run_id)
    index_remove(by_source_ws, existing.source_workspace_id, run.run_id)
    child_index_remove(existing.child_thread_id, run.run_id)
  else
    table.insert(run_order, run.run_id)
  end

  runs_by_id[run.run_id] = run
  index_add(by_exec_ws, run.execution_workspace_id, run.run_id)
  index_add(by_source_ws, run.source_workspace_id, run.run_id)
  child_index_add(run.child_thread_id, run.run_id)
  return run
end

---@param run_id string|nil
---@return boolean
function M.remove(run_id)
  if type(run_id) ~= "string" or run_id == "" then
    return false
  end
  local existing = runs_by_id[run_id]
  if not existing then
    return false
  end
  runs_by_id[run_id] = nil
  index_remove(by_exec_ws, existing.execution_workspace_id, run_id)
  index_remove(by_source_ws, existing.source_workspace_id, run_id)
  child_index_remove(existing.child_thread_id, run_id)
  for i = #run_order, 1, -1 do
    if run_order[i] == run_id then
      table.remove(run_order, i)
      break
    end
  end
  return true
end

---@param run_id string|nil
---@return table|nil
function M.get(run_id)
  if type(run_id) ~= "string" or run_id == "" then
    return nil
  end
  return runs_by_id[run_id]
end

---@param thread_id string|nil
---@return table|nil
function M.find_by_child_thread_id(thread_id)
  if type(thread_id) ~= "string" or thread_id == "" then
    return nil
  end
  local run_id = by_child_thread[thread_id]
  return run_id and runs_by_id[run_id] or nil
end

---@param run_id string|nil
---@param thread_id string|nil
---@return boolean, string|nil
function M.set_child_thread_id(run_id, thread_id)
  local run = M.get(run_id)
  if not run then
    return false, "unknown run: " .. tostring(run_id)
  end
  if thread_id ~= nil and (type(thread_id) ~= "string" or thread_id == "") then
    return false, "thread_id must be a non-empty string or nil"
  end
  child_index_remove(run.child_thread_id, run.run_id)
  run.child_thread_id = thread_id
  child_index_add(thread_id, run.run_id)
  run.updated_at = os.time()
  return true, nil
end

---@param run_id string|nil
---@return boolean, string|nil
function M.mark_orphaned(run_id)
  local run = M.get(run_id)
  if not run then
    return false, "unknown run: " .. tostring(run_id)
  end
  run.orphaned = true
  run.updated_at = os.time()
  return true, nil
end

---@param ws_id? string
---@return table[]
function M.list(ws_id)
  local out = {}
  if ws_id == nil then
    for _, id in ipairs(run_order) do
      local run = runs_by_id[id]
      if run then
        table.insert(out, run)
      end
    end
    return out
  end

  local exec_bucket = by_exec_ws[ws_id]
  local source_bucket = by_source_ws[ws_id]
  if not exec_bucket and not source_bucket then
    return out
  end

  for _, id in ipairs(run_order) do
    if (exec_bucket and exec_bucket[id]) or (source_bucket and source_bucket[id]) then
      local run = runs_by_id[id]
      if run then
        table.insert(out, run)
      end
    end
  end
  return out
end

---@param ws_id? string
---@return table[]
function M.active_runs(ws_id)
  local out = {}
  if ws_id == nil then
    for _, id in ipairs(run_order) do
      local run = runs_by_id[id]
      if run and M.is_active_status(run.status) then
        table.insert(out, run)
      end
    end
    return out
  end

  local exec_bucket = by_exec_ws[ws_id]
  if not exec_bucket then
    return out
  end

  for _, id in ipairs(run_order) do
    if exec_bucket[id] then
      local run = runs_by_id[id]
      if run and M.is_active_status(run.status) then
        table.insert(out, run)
      end
    end
  end
  return out
end

---@param ev table
function M.emit_event(ev)
  events.emit(ev)
end

---@param run table
---@param reason? string
function M.emit_status(run, reason)
  events.emit({
    type = "run_status",
    run_id = run.run_id,
    status = run.status,
    reason = reason or run.reason,
  })
end

---@param run table
function M.emit_result(run)
  local res = run.result or {}
  events.emit({
    type = "run_result",
    run_id = run.run_id,
    parent_thread_id = run.parent_thread_id,
    status = run.status,
    summary = res.summary,
    evidence = vim.deepcopy(res.evidence or {}),
    dedupe_key = run.dedupe_key,
    partial = run.partial,
  })
end

---@param run table
---@param to_status string
---@param opts? { reason?: string|nil, partial?: boolean|nil }
---@return boolean
function M.finalize_terminal(run, to_status, opts)
  if not M.transition(run, to_status, opts) then
    return false
  end
  M.emit_status(run, opts and opts.reason or nil)
  M.emit_result(run)
  return true
end

---@param fn fun(ev: table)
---@return fun() unsubscribe
function M.on_event(fn)
  return events.on(fn)
end

function M.reset()
  runs_by_id = {}
  run_order = {}
  by_exec_ws = {}
  by_source_ws = {}
  by_child_thread = {}
  events.clear()
end

return M
