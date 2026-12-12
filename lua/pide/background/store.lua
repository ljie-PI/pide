--- Atomic `<workspace>/.pide/background.json` persistence with read-only guard.
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

M.FILENAME = "background.json"
M.SCHEMA_VERSION = 1

local wired_stores = setmetatable({}, { __mode = "k" })

local function copy_string_list(list)
  if type(list) ~= "table" then
    return {}
  end
  local out = {}
  for _, item in ipairs(list) do
    if type(item) == "string" then
      table.insert(out, item)
    end
  end
  return out
end

---@param task table
---@return table
function M.serialize_task(task)
  local thread_id = util.non_empty(task.parent_thread_id) or util.non_empty(task.thread_id)
  return {
    task_id = task.task_id,
    ws_id = task.ws_id,
    workspace_root = task.workspace_root,
    thread_id = thread_id,
    parent_thread_id = thread_id,
    command = copy_string_list(task.command),
    cwd = task.cwd,
    reason = task.reason,
    status = task.status,
    pid = task.pid,
    pgid = task.pgid,
    host = task.host,
    start_token = task.start_token,
    exit_code = task.exit_code,
    signal = task.signal,
    log_path = task.log_path,
    log_cap_bytes = task.log_cap_bytes,
    log_truncated = task.log_truncated == true,
    started_at = task.started_at,
    ended_at = task.ended_at,
    dedupe_key = task.dedupe_key,
    recovered = task.recovered == true,
  }
end

---@param ws table
---@param raw table
---@param fallback_id? string
---@return table|nil
function M.normalize_task(ws, raw, fallback_id)
  if type(raw) ~= "table" then
    return nil
  end
  local task_id = util.non_empty(raw.task_id) or util.non_empty(fallback_id)
  if not task_id then
    return nil
  end
  local thread_id = util.non_empty(raw.parent_thread_id) or util.non_empty(raw.thread_id)
  local log_path = util.non_empty(raw.log_path) or (".pide/background/" .. task_id .. ".log")
  return {
    task_id = task_id,
    ws_id = ws.id,
    workspace_root = ws.root,
    thread_id = thread_id,
    parent_thread_id = thread_id,
    command = copy_string_list(raw.command),
    cwd = util.non_empty(raw.cwd) or ws.root,
    reason = util.non_empty(raw.reason) or "",
    status = util.non_empty(raw.status) or "exited",
    pid = type(raw.pid) == "number" and raw.pid or nil,
    pgid = type(raw.pgid) == "number" and raw.pgid or nil,
    host = util.non_empty(raw.host),
    start_token = util.non_empty(raw.start_token),
    exit_code = type(raw.exit_code) == "number" and raw.exit_code or nil,
    signal = type(raw.signal) == "number" and raw.signal or nil,
    log_path = log_path,
    log_cap_bytes = type(raw.log_cap_bytes) == "number" and raw.log_cap_bytes or nil,
    log_truncated = raw.log_truncated == true,
    started_at = type(raw.started_at) == "number" and raw.started_at or 0,
    ended_at = type(raw.ended_at) == "number" and raw.ended_at or nil,
    dedupe_key = util.non_empty(raw.dedupe_key),
    recovered = raw.recovered == true,
  }
end

---@param ws table
---@return table[]|nil, string|nil
function M.load_workspace(ws)
  if type(ws) ~= "table" or not ws.store then
    return nil, "invalid workspace"
  end
  local data, err = ws.store:read_json(M.FILENAME, { version = M.SCHEMA_VERSION, tasks = {} })
  if not data then
    return nil, err
  end
  if type(data) ~= "table" or type(data.tasks) ~= "table" then
    return {}, nil
  end
  local out = {}
  for key, raw in pairs(data.tasks) do
    local normalized = M.normalize_task(ws, raw, type(key) == "string" and key or nil)
    if normalized then
      table.insert(out, normalized)
    end
  end
  table.sort(out, function(a, b)
    if a.started_at ~= b.started_at then
      return a.started_at < b.started_at
    end
    return a.task_id < b.task_id
  end)
  return out, nil
end

---@param ws table|nil
---@param tasks table[]
---@return boolean, string|nil
function M.save_workspace(ws, tasks)
  if type(ws) ~= "table" or workspace.is_read_only(ws) then
    return false, "read_only"
  end
  local serialized = {}
  for _, task in ipairs(tasks or {}) do
    if type(task) == "table" and util.non_empty(task.task_id) then
      serialized[task.task_id] = M.serialize_task(task)
    end
  end
  return ws.store:write_json(M.FILENAME, {
    version = M.SCHEMA_VERSION,
    tasks = serialized,
  })
end

---@param ws table
---@param on_close fun(ws_id: string)
function M.wire_close_hook(ws, on_close)
  if type(ws) ~= "table" or workspace.is_read_only(ws) or wired_stores[ws.store] then
    return
  end
  local store_ref = ws.store
  local ws_id = ws.id
  wired_stores[store_ref] = true
  store_ref:on_before_close(function()
    if not wired_stores[store_ref] then
      return
    end
    pcall(on_close, ws_id)
  end)
end

function M.reset()
  wired_stores = setmetatable({}, { __mode = "k" })
end

return M
