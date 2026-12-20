--- Atomic `<workspace>/.pide/background.json` persistence with read-only guard.
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

M.FILENAME = "background.json"
M.SCHEMA_VERSION = 1

local index_guard = workspace.new_index_guard(M.FILENAME)

local function validate_background_payload(data)
  if not util.is_json_object(data) then
    return false, "corrupt background.json: root must be a JSON object"
  end
  if data.version ~= nil and data.version ~= M.SCHEMA_VERSION then
    return false, "unsupported background.json version: " .. tostring(data.version)
  end
  if not util.is_json_map(data.tasks) then
    return false, "corrupt background.json: tasks must be a JSON object"
  end
  local seen = {}
  for key, raw in pairs(data.tasks) do
    if type(key) ~= "string" or vim.trim(key) == "" then
      return false, "corrupt background.json: task key must be a non-empty string"
    end
    if not util.is_json_object(raw) then
      return false, string.format("corrupt background.json: tasks[%q] must be a JSON object", key)
    end
    local task_id = util.non_empty(raw.task_id) or key
    if seen[task_id] then
      return false, string.format("corrupt background.json: duplicate task_id %q", task_id)
    end
    seen[task_id] = true
  end
  return true, nil
end

---@param ws_or_id table|string|nil
---@return "unloaded"|"empty"|"loaded"|"corrupt", string|nil
function M.index_state(ws_or_id)
  local ws = type(ws_or_id) == "string" and workspace.get(ws_or_id) or ws_or_id
  return index_guard.index_state(ws)
end

---@param ws table|nil
---@return boolean, string|nil
function M.check_writable(ws)
  if type(ws) ~= "table" or workspace.is_read_only(ws) then
    return false, "read_only"
  end
  return index_guard.check_writable(ws)
end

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
  local data, err, status = ws.store:read_json(M.FILENAME, nil)
  if err then
    index_guard.mark_corrupt(ws.store, err)
    return nil, err
  end
  if status == "missing" then
    index_guard.mark_loaded(ws.store, false)
    return {}, nil
  end
  local ok_valid, valid_err = validate_background_payload(data)
  if not ok_valid then
    index_guard.mark_corrupt(ws.store, valid_err)
    return nil, valid_err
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
  index_guard.mark_loaded(ws.store, #out > 0)
  return out, nil
end

---@param ws table|nil
---@param tasks table[]
---@return boolean, string|nil
function M.save_workspace(ws, tasks)
  local ok_idx, idx_err = M.check_writable(ws)
  if not ok_idx then
    return false, idx_err
  end
  local serialized = {}
  local count = 0
  for _, task in ipairs(tasks or {}) do
    if type(task) == "table" and util.non_empty(task.task_id) then
      serialized[task.task_id] = M.serialize_task(task)
      count = count + 1
    end
  end
  local ok_write, write_err = ws.store:write_json(M.FILENAME, {
    version = M.SCHEMA_VERSION,
    tasks = count > 0 and serialized or vim.empty_dict(),
  })
  if not ok_write then
    return false, write_err
  end
  index_guard.mark_loaded(ws.store, count > 0)
  return true, nil
end

---@param ws table
---@param on_close fun(ws_id: string)
function M.wire_close_hook(ws, on_close)
  index_guard.wire_close_hook(ws, on_close)
end

function M.reset()
  index_guard.reset()
end

return M
