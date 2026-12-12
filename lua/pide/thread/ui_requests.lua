--- Thread-side Pi `extension_ui_request` dispatch and explicit UI response handling.
local subagents = require("pide.subagents")

local M = {}

---@param rt table
---@param ev table
function M.handle_event(rt, ev)
  local th = rt.thread
  local info = subagents.classify_ui_request(ev)
  if info.category == "notification" then
    rt.hooks.on_event({
      type = "extension_ui_notification",
      thread_id = th.id,
      method = ev.method,
      request = ev,
    })
    return
  end
  if info.category == "dialog" then
    th.pending_ui_request = ev
    rt:set_status("needs_input")
    rt.hooks.on_event({ type = "needs_input", thread_id = th.id, request = ev })
  end
end

---@param th table
---@param rt table
---@param reply { value?: string, confirmed?: boolean, cancelled?: boolean }
---@return boolean, string|nil
function M.respond(th, rt, reply)
  local req = th.pending_ui_request
  if type(req) ~= "table" or type(req.id) ~= "string" or req.id == "" then
    return false, "no pending ui request"
  end
  if not rt.client or not rt.client:is_alive() then
    return false, "agent process is not running"
  end
  local ok, send_err = rt.client:extension_ui_response(req.id, reply)
  if not ok then
    return false, send_err
  end
  th.pending_ui_request = nil
  if th.status == "needs_input" then
    rt:set_status("running")
  end
  return true, nil
end

return M
