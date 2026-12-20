--- Public background-command facade (L1 rank 12; depends only on L0 and workspace).
local supervisor = require("pide.background.supervisor")

local M = {}

---@param opts? table
---@return table
function M.setup(opts)
  return supervisor.setup(opts)
end

---@param opts table
---@return table|nil, string|nil
function M.start(opts)
  return supervisor.start(opts)
end

---@param ws_id? string
---@return table[]
function M.list(ws_id)
  return supervisor.list(ws_id)
end

---@param ws_id? string
---@return table[]
function M.active_tasks(ws_id)
  return supervisor.active_tasks(ws_id)
end

---@param task_id string|nil
---@return table|nil
function M.get(task_id)
  return supervisor.get(task_id)
end

---@param task_id string|nil
---@param opts? { offset?: integer, max_bytes?: integer, tail_lines?: integer }
---@return table|nil, string|nil
function M.output(task_id, opts)
  return supervisor.output(task_id, opts)
end

---@param task_id string|nil
---@param opts? table
---@return boolean, string|nil
function M.stop(task_id, opts)
  return supervisor.stop(task_id, opts)
end

---@param opts? table
---@return integer
function M.stop_all(opts)
  return supervisor.stop_all(opts)
end

M.index_state = supervisor.index_state

---@param ws table
---@return table[], string|nil
function M.restore_workspace(ws)
  return supervisor.restore_workspace(ws)
end

---@param fn fun(ev: table)
---@return fun() unsubscribe
function M.on_event(fn)
  return supervisor.on_event(fn)
end

---@param fn fun(active_tasks: table[])
---@return fun() unsubscribe
function M.on_flush(fn)
  return supervisor.on_flush(fn)
end

---@param tasks? table[]
---@return string|nil
function M.format_leave_notice(tasks)
  return supervisor.format_leave_notice(tasks)
end

function M.reset()
  supervisor.reset()
end

return M
