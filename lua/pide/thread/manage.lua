--- Thread rename and list-record removal with active-run guards and persistence-first rollback.
local subagents = require("pide.subagents")
local thread_queue = require("pide.thread.queue")
local thread_queue_ops = require("pide.thread.queue_ops")
local thread_run_binding = require("pide.thread.run_binding")
local thread_runtime = require("pide.thread.runtime")
local thread_store = require("pide.thread.store")
local thread_ui_requests = require("pide.thread.ui_requests")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local function normalize_title(raw)
  if type(raw) ~= "string" then
    return nil
  end
  local cleaned = vim.trim((raw:gsub("[\r\n]+", " ")))
  if cleaned == "" then
    return nil
  end
  return cleaned
end

local function require_writable_workspace(th)
  if th.read_only then
    return false, "read_only"
  end
  local ws, ws_err = workspace.resolve(th.ws_id, { writable = true, allow_archived = true })
  if not ws then
    return false, ws_err
  end
  local ok_idx, idx_err = thread_store.check_writable(th.ws_id)
  if not ok_idx then
    return false, idx_err
  end
  return true, nil
end

---@param thread_id string
---@param hooks table
---@return boolean ok, string|nil err, table|nil th
function M.check_deletable(thread_id, hooks)
  local th = hooks.get_thread(thread_id)
  if not th then
    return false, "unknown thread: " .. tostring(thread_id), nil
  end

  local ok_ws, ws_err = require_writable_workspace(th)
  if not ok_ws then
    return false, ws_err, th
  end

  local bound_run_id = thread_run_binding.by_thread(thread_id)
  local run_id = bound_run_id or util.non_empty(th.run_id)
  if bound_run_id ~= nil or (run_id ~= nil and subagents.is_live_run(run_id)) then
    return false,
      string.format(
        "cannot delete Thread %q: bound subagent run %s is still active; stop the run first",
        th.title or th.id,
        tostring(run_id)
      ),
      th
  end

  local rt = thread_runtime.get(thread_id)
  if
    th.status == "running"
    or (
      rt ~= nil
      and (rt.pi_streaming == true or rt.in_flight_prompt ~= nil or rt.reconciling == true)
    )
  then
    return false,
      string.format(
        "cannot delete Thread %q while it is running; stop the Thread first",
        th.title or th.id
      ),
      th
  end

  if
    th.status == "needs_input"
    or thread_ui_requests.has_pending(th, rt)
    or th.pending_ui_request ~= nil
  then
    return false,
      string.format(
        "cannot delete Thread %q while it needs input; respond or stop the Thread first",
        th.title or th.id
      ),
      th
  end

  local qstate = thread_queue_ops.get_state(th, rt)
  if qstate.op_in_flight ~= nil then
    return false,
      string.format(
        "cannot delete Thread %q while queue %s is in flight; stop the Thread first",
        th.title or th.id,
        tostring(qstate.op_in_flight)
      ),
      th
  end

  -- Only live pending user deliveries block removal; historical queue snapshots are read-only.
  if thread_queue.has_active_user_items(th) then
    return false,
      string.format(
        "cannot delete Thread %q with pending queued deliveries;"
          .. " stop or withdraw queued prompts first",
        th.title or th.id
      ),
      th
  end

  if
    rt ~= nil
    and rt.client ~= nil
    and rt.client:is_alive()
    and (qstate.last_clear_status == "unknown" or qstate.last_clear_status == "rejected")
  then
    return false,
      string.format(
        "cannot delete Thread %q: previous stop/queue clear was not confirmed (%s);"
          .. " stop the Thread cleanly first",
        th.title or th.id,
        tostring(qstate.last_clear_error or qstate.last_clear_status)
      ),
      th
  end

  return true, nil, th
end

---@param thread_id string
---@param new_title string
---@param hooks table
---@return table|nil, string|nil
function M.rename(thread_id, new_title, hooks)
  local th = hooks.get_thread(thread_id)
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end

  local ok_ws, ws_err = require_writable_workspace(th)
  if not ok_ws then
    return nil, ws_err
  end

  local trimmed = normalize_title(new_title)
  if not trimmed then
    return nil, "thread title cannot be empty"
  end

  local prev_title = th.title
  if prev_title == trimmed then
    return th, nil
  end

  th.title = trimmed
  local ok_save, save_err = hooks.persist_workspace(th.ws_id)
  if not ok_save then
    th.title = prev_title
    return nil, save_err
  end

  hooks.emit_event({
    type = "thread_renamed",
    thread_id = th.id,
    ws_id = th.ws_id,
    old_title = prev_title,
    title = trimmed,
  })
  return th, nil
end

---@param thread_id string
---@param hooks table
---@return table|nil, string|nil
function M.delete(thread_id, hooks)
  local ok_del, del_err, th = M.check_deletable(thread_id, hooks)
  if not ok_del or not th then
    return nil, del_err
  end

  local remaining = {}
  for _, item in ipairs(hooks.threads_in_workspace(th.ws_id)) do
    if item.id ~= th.id then
      table.insert(remaining, item)
    end
  end

  -- Persist updated threads.json before mutating in-memory records or emitting thread_deleted.
  local ok_save, save_err = hooks.save_workspace_threads(th.ws_id, remaining)
  if not ok_save then
    return nil, save_err
  end

  local meta = {
    id = th.id,
    ws_id = th.ws_id,
    title = th.title,
    status = th.status,
    session_file = th.session_file,
    backend_session_id = th.backend_session_id,
    parent_id = th.parent_id,
    parent_ids = th.parent_ids and vim.deepcopy(th.parent_ids) or nil,
  }

  hooks.drop_thread(th.id, { stop_idle_client = true })
  hooks.emit_event({
    type = "thread_deleted",
    thread_id = meta.id,
    ws_id = meta.ws_id,
    title = meta.title,
    status = meta.status,
    session_file = meta.session_file,
    backend_session_id = meta.backend_session_id,
    parent_id = meta.parent_id,
    parent_ids = meta.parent_ids and vim.deepcopy(meta.parent_ids) or nil,
  })
  return meta, nil
end

return M
