--- Pure delivery-status constants and transition state machine for dispatch tracking.
local util = require("pide.util")

local M = {}

M.VALID_DISPATCH_STATUSES = {
  submitted = true,
  queued = true,
  accepted = true,
  consumed = true,
  handled = true,
  withdrawn = true,
  drained = true,
  rejected = true,
  failed = true,
  unknown = true,
  terminated = true,
  preempted = true,
}

M.IN_FLIGHT_DISPATCH_STATUSES = {
  submitted = true,
  queued = true,
  accepted = true,
}

M.TERMINAL_NO_REVERT = {
  consumed = true,
  handled = true,
  withdrawn = true,
  drained = true,
  rejected = true,
  failed = true,
}

M.ROLLBACK_OUTCOMES = {
  withdrawn = true,
  drained = true,
  rejected = true,
  replay_failed = true,
  failed = true,
}

---@class PideDeliveryStatusTransition
---@field status string
---@field reason? string
---@field rollback boolean

---@param send_res any
---@return string
function M.derive_initial_dispatch_status(send_res)
  if type(send_res) ~= "table" then
    return "submitted"
  end
  if send_res.status == "handled" or send_res.disposition == "handled" then
    return "handled"
  end
  if send_res.status == "unknown" then
    return "unknown"
  end
  if send_res.queued == true and send_res.accepted == true then
    return "queued"
  end
  if send_res.accepted == true then
    return "accepted"
  end
  return "submitted"
end

---@param current_status string|nil
---@param ev any
---@return PideDeliveryStatusTransition|nil
function M.transition_delivery_status(current_status, ev)
  if type(ev) ~= "table" then
    return nil
  end
  local outcome = util.non_empty(ev.outcome)
  if not outcome then
    return nil
  end
  if M.TERMINAL_NO_REVERT[current_status] then
    return nil
  end

  if outcome == "accepted" or outcome == "replay_confirmed" then
    local next_status = (
      ev.lane == "follow_up"
      or ev.lane == "steering"
      or ev.disposition == "queued"
    )
        and "queued"
      or "accepted"
    return { status = next_status, reason = nil, rollback = false }
  end
  if outcome == "consumed" or outcome == "handled" then
    return { status = outcome, reason = nil, rollback = false }
  end
  if outcome == "unknown" then
    return {
      status = "unknown",
      reason = util.non_empty(ev.reason) or "delivery_outcome_unknown",
      rollback = false,
    }
  end
  if outcome == "terminated" or outcome == "preempted" then
    return {
      status = outcome,
      reason = util.non_empty(ev.reason) or outcome,
      rollback = false,
    }
  end
  if M.ROLLBACK_OUTCOMES[outcome] then
    return {
      status = outcome == "replay_failed" and "failed" or outcome,
      reason = util.non_empty(ev.reason),
      rollback = true,
    }
  end
  return nil
end

return M
