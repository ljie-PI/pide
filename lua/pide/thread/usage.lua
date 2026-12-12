--- Per-thread runtime usage normalization and on-demand `get_session_stats` refresh.
local M = {}

local function finite_number(val)
  if type(val) ~= "number" then
    return nil
  end
  if val ~= val or val == math.huge or val == -math.huge then
    return nil
  end
  return val
end

---@class PideThreadUsage
---@field context_percent number|nil
---@field context_tokens integer|nil
---@field context_window integer|nil
---@field cost number|nil

---@param stats table|nil
---@return PideThreadUsage|nil
function M.normalize(stats)
  if type(stats) ~= "table" then
    return nil
  end
  local ctx = type(stats.contextUsage) == "table" and stats.contextUsage or nil
  return {
    context_percent = ctx and finite_number(ctx.percent) or nil,
    context_tokens = ctx and finite_number(ctx.tokens) or nil,
    context_window = ctx and finite_number(ctx.contextWindow) or nil,
    cost = finite_number(stats.cost),
  }
end

local function apply_usage(th, stats, emit_event)
  local usage = M.normalize(stats)
  if not usage then
    return nil
  end
  th.usage = usage
  if type(emit_event) == "function" then
    emit_event({
      type = "usage_changed",
      thread_id = th.id,
      usage = usage,
    })
  end
  return usage
end

---@param th table
---@param client table|nil
---@param emit_event fun(ev: table)
---@param should_apply? fun(): boolean
function M.refresh_async(th, client, emit_event, should_apply)
  if not client or not client:is_alive() then
    return
  end
  client:get_session_stats(function(ok, data)
    if not ok or type(data) ~= "table" then
      return
    end
    if type(should_apply) == "function" and not should_apply() then
      return
    end
    apply_usage(th, data, emit_event)
  end)
end

---@param th table
---@param client table|nil
---@param emit_event fun(ev: table)
---@param timeout_ms? integer
---@return PideThreadUsage|nil
function M.refresh_sync(th, client, emit_event, timeout_ms)
  if not client or not client:is_alive() then
    return nil
  end
  local data = client:call_sync("get_session_stats", timeout_ms or 3000)
  if type(data) ~= "table" then
    return nil
  end
  return apply_usage(th, data, emit_event)
end

return M
