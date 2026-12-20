--- Ordered per-thread Pi `extension_ui_request` queue, expiry, and shared response handling.
local agent = require("pide.transport_pi")
local subagents = require("pide.subagents")
local util = require("pide.util")

local M = {}

local queues = {}

local function ensure_queue(thread_id)
  local q = queues[thread_id]
  if not q then
    q = agent.new_ui_request_queue()
    queues[thread_id] = q
  end
  return q
end

local function sync_head(th, q)
  th.pending_ui_request = q and q:head() or nil
  return th.pending_ui_request
end

local function resume_after_last_resolved(th, rt, run_resume_hook)
  if th.status ~= "needs_input" then
    return
  end
  if rt.pi_streaming or rt.in_flight_prompt ~= nil then
    rt:set_status("running")
    if run_resume_hook and rt.hooks and type(rt.hooks.on_needs_input_resumed) == "function" then
      rt.hooks.on_needs_input_resumed(th, rt)
    end
  else
    rt:set_status("idle")
  end
end

local function emit_resolved(rt, th, entry, reason, remaining, reply)
  if not rt or not rt.hooks or type(rt.hooks.on_event) ~= "function" then
    return
  end
  rt.hooks.on_event({
    type = "ui_request_resolved",
    thread_id = th.id,
    request_id = entry.request_id,
    request_key = entry.key,
    client_id = entry.client_id,
    method = entry.method,
    reply = reply and vim.deepcopy(reply) or nil,
    reason = reason,
    remaining = remaining,
  })
end

local function is_entry_client_stale(entry, rt)
  if not rt or entry.client == nil then
    return false
  end
  return entry.client ~= rt.client or not entry.client:is_alive()
end

---@param th table
---@param rt table|nil
---@param opts? { resume_if_empty?: boolean, run_resume_hook?: boolean }
---@return integer removed
function M.prune(th, rt, opts)
  opts = opts or {}
  local q = queues[th.id]
  if not q or q:count() == 0 then
    th.pending_ui_request = nil
    return 0
  end

  local removed = q:prune(function(entry)
    return is_entry_client_stale(entry, rt)
  end)
  sync_head(th, q)

  if #removed > 0 then
    local remaining = q:count()
    for _, item in ipairs(removed) do
      emit_resolved(rt, th, item.entry, item.reason, remaining, nil)
    end
    if remaining == 0 and opts.resume_if_empty and rt then
      resume_after_last_resolved(th, rt, opts.run_resume_hook == true)
    end
  end
  return #removed
end

---@param th table
---@param rt table|nil
---@return table|nil
function M.first_pending(th, rt)
  M.prune(th, rt, { resume_if_empty = true, run_resume_hook = true })
  return th.pending_ui_request
end

---@param th table
---@param rt table|nil
---@return boolean
function M.has_pending(th, rt)
  return M.first_pending(th, rt) ~= nil
end

---@param rt table
---@param ev table
---@param client? table
function M.handle_event(rt, ev, client)
  local th = rt.thread
  local active_client = client or rt.client
  local client_id = active_client and active_client.id or "unknown"
  local req_id = util.non_empty(ev.id)
  local req_key = req_id and agent.make_ui_request_key(client_id, "thread", th.id, req_id) or nil

  local info = subagents.classify_ui_request(ev)
  if info.category == "notification" then
    rt.hooks.on_event({
      type = "extension_ui_notification",
      thread_id = th.id,
      method = ev.method,
      request = ev,
      request_id = req_id,
      request_key = req_key,
      client_id = client_id,
    })
    return
  end

  if info.category ~= "dialog" or not req_id then
    return
  end

  local q = ensure_queue(th.id)
  M.prune(th, rt)
  local req_copy = vim.deepcopy(ev)
  req_copy.request_key = req_key
  local _, added = q:enqueue({
    key = req_key,
    request_id = req_id,
    method = ev.method,
    client = active_client,
    client_id = client_id,
    request = req_copy,
    timeout_ms = ev.timeout,
    on_timeout = function()
      M.prune(th, rt, { resume_if_empty = true, run_resume_hook = true })
    end,
  })
  if not added then
    return
  end

  sync_head(th, q)
  rt:set_status("needs_input")
  rt.hooks.on_event({
    type = "needs_input",
    thread_id = th.id,
    request = req_copy,
    request_id = req_id,
    request_key = req_key,
    client_id = client_id,
    pending_count = q:count(),
  })
end

---@param th table
---@param rt table
---@param reply { value?: string, confirmed?: boolean, cancelled?: boolean }
---@param request_key? string|table
---@param opts? { before_send?: fun(entry: table, is_last: boolean): string|nil }
---@return boolean, string|nil
function M.respond(th, rt, reply, request_key, opts)
  opts = opts or {}
  M.prune(th, rt, { resume_if_empty = true, run_resume_hook = false })

  local q = queues[th.id] or agent.new_ui_request_queue()
  local entry, find_err = q:lookup(request_key, rt.client)
  if not entry then
    return false, find_err
  end

  if not rt.client or not rt.client:is_alive() or entry.client ~= rt.client then
    M.prune(th, rt, { resume_if_empty = false })
    return false, "agent process is not running"
  end

  if q:is_entry_expired(entry) then
    M.prune(th, rt, { resume_if_empty = true, run_resume_hook = true })
    return false, "ui request expired: " .. entry.key
  end

  local valid, val_err = agent.validate_ui_reply(reply, entry.method)
  if not valid then
    return false, val_err
  end

  if q:count() == 1 and type(opts.before_send) == "function" then
    local gen = rt.run_gen
    local pre_err = opts.before_send(entry, true)
    if pre_err then
      return false, pre_err
    end
    M.prune(th, rt, { resume_if_empty = false })
    if rt.run_gen ~= gen then
      return false, "no pending ui request"
    end
    if not q:has_entry(entry) then
      if q:is_expired_key(entry.key) then
        return false, "ui request expired: " .. entry.key
      end
      return false, "no pending ui request"
    end
    if not rt.client or not rt.client:is_alive() or entry.client ~= rt.client then
      return false, "agent process is not running"
    end
  end

  local ok, send_err = rt.client:extension_ui_response(entry.request_id, reply, entry.method)
  if not ok then
    return false, send_err
  end

  q:mark_resolved(entry)
  sync_head(th, q)
  emit_resolved(rt, th, entry, "responded", q:count(), reply)

  if q:count() == 0 then
    resume_after_last_resolved(th, rt, false)
  end
  return true, nil
end

---@param th table
---@param rt table|nil
---@param reason? string
---@param opts? { cancel_remote?: boolean }
function M.clear_thread(th, rt, reason, opts)
  opts = opts or {}
  local q = queues[th.id]
  if not q or q:count() == 0 then
    th.pending_ui_request = nil
    return
  end

  local removed = q:clear(reason, {
    cancel_remote = opts.cancel_remote,
    active_client = rt and rt.client or nil,
  })
  th.pending_ui_request = nil

  for _, item in ipairs(removed) do
    emit_resolved(rt, th, item.entry, item.reason, 0, nil)
  end
end

---@param thread_id string
function M.drop_thread(thread_id)
  local q = queues[thread_id]
  if not q then
    return
  end
  q:dispose()
  queues[thread_id] = nil
end

function M.reset()
  for _, q in pairs(queues) do
    q:dispose()
  end
  queues = {}
end

return M
