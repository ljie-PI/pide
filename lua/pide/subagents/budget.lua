--- Subagent D5 run state machine and delta-metered budget supervision.
local config = require("pide.config")

local M = {}

local uv = vim.uv

local COST_EPSILON = 1e-9

M.DEFAULT_SUMMARY_TIMEOUT_MS = 30000

M.STATUSES = {
  queued = true,
  running = true,
  budget_summarizing = true,
  completed = true,
  failed = true,
  cancelled = true,
  budget_exhausted = true,
}

M.ACTIVE_STATUSES = {
  queued = true,
  running = true,
  budget_summarizing = true,
}

M.TERMINAL_STATUSES = {
  completed = true,
  failed = true,
  cancelled = true,
  budget_exhausted = true,
}

M.PARTIAL_REASONS = {
  max_turns = true,
  max_wall_ms = true,
  max_tokens = true,
  max_cost_usd = true,
  summarize_timeout = true,
  summarize_steer_unconsumed = true,
  summarize_tool_call = true,
}

local TRANSITIONS = {
  queued = {
    running = true,
    failed = true,
    cancelled = true,
  },
  running = {
    budget_summarizing = true,
    completed = true,
    failed = true,
    cancelled = true,
  },
  budget_summarizing = {
    budget_exhausted = true,
    failed = true,
    cancelled = true,
  },
  completed = {},
  failed = {},
  cancelled = {},
  budget_exhausted = {},
}

M.SUMMARY_MARKER = "[pide budget limit reached]"
M.SUMMARY_PROMPT = table.concat({
  M.SUMMARY_MARKER,
  "Your execution budget has been exhausted.",
  "Stop all further work immediately and do NOT call any tools.",
  "Provide a concise final summary of progress completed so far,"
    .. " key evidence/files touched, and remaining work.",
}, "\n")

local active_monitors = {}

local function is_positive_int(v)
  return type(v) == "number" and v >= 1 and v == math.floor(v) and v ~= math.huge
end

local function is_positive_number(v)
  return type(v) == "number" and v > 0 and v == v and v ~= math.huge
end

local function close_timer(timer)
  if not timer then
    return nil
  end
  pcall(timer.stop, timer)
  if not timer:is_closing() then
    pcall(timer.close, timer)
  end
  return nil
end

local function start_oneshot_timer(delay_ms, on_timeout)
  local timer = uv.new_timer()
  timer:start(
    delay_ms,
    0,
    vim.schedule_wrap(function()
      close_timer(timer)
      on_timeout(timer)
    end)
  )
  return timer
end

local function resolve_limit(budget_opts, opts, settings, key)
  if budget_opts and budget_opts[key] == false then
    return nil
  end
  if budget_opts and budget_opts[key] ~= nil then
    return budget_opts[key]
  end
  if opts and opts[key] ~= nil then
    return opts[key]
  end
  return settings and settings[key] or nil
end

local function extract_message_text(message)
  if type(message) ~= "table" then
    return ""
  end
  local content = message.content
  if type(content) == "string" then
    return content
  end
  if type(content) == "table" then
    local parts = {}
    for _, block in ipairs(content) do
      if type(block) == "table" and block.type == "text" and type(block.text) == "string" then
        table.insert(parts, block.text)
      end
    end
    return table.concat(parts, "\n")
  end
  return ""
end

---@param status string|nil
---@return boolean
function M.is_active_status(status)
  return M.ACTIVE_STATUSES[status] == true
end

---@param status string|nil
---@return boolean
function M.is_terminal_status(status)
  return M.TERMINAL_STATUSES[status] == true
end

---@param from_status string|nil
---@param to_status string|nil
---@return boolean
function M.can_transition(from_status, to_status)
  local allowed = TRANSITIONS[from_status]
  return allowed ~= nil and allowed[to_status] == true
end

---@param run table
---@param to_status string
---@param opts? { reason?: string|nil, partial?: boolean|nil }
---@return boolean, string|nil
function M.transition(run, to_status, opts)
  if type(run) ~= "table" then
    return false, "run must be a table"
  end
  if not M.can_transition(run.status, to_status) then
    return false,
      string.format("invalid run transition: %s -> %s", tostring(run.status), tostring(to_status))
  end
  opts = opts or {}
  local now = os.time()
  run.status = to_status
  run.reason = opts.reason
  if opts.partial ~= nil then
    run.partial = opts.partial
  elseif to_status == "budget_exhausted" then
    run.partial = true
  end
  run.updated_at = now
  if M.is_terminal_status(to_status) then
    run.ended_at = now
  end
  return true, nil
end

---@param opts? table
---@param settings? table
---@return table|nil, string|nil
function M.resolve(opts, settings)
  opts = opts or {}
  settings = settings or config.get().subagents
  local budget_opts = opts.budget
  if budget_opts ~= nil and type(budget_opts) ~= "table" then
    return nil, "budget must be a table"
  end

  local max_turns = resolve_limit(budget_opts, opts, settings, "max_turns")
  local max_wall_ms = resolve_limit(budget_opts, opts, settings, "max_wall_ms")
  local max_tokens = resolve_limit(budget_opts, opts, settings, "max_tokens")
  local max_cost_usd = resolve_limit(budget_opts, opts, settings, "max_cost_usd")

  local summary_timeout_ms
  if budget_opts and budget_opts.summary_timeout_ms ~= nil then
    summary_timeout_ms = budget_opts.summary_timeout_ms
  elseif budget_opts and budget_opts.budget_summary_timeout_ms ~= nil then
    summary_timeout_ms = budget_opts.budget_summary_timeout_ms
  elseif opts.budget_summary_timeout_ms ~= nil then
    summary_timeout_ms = opts.budget_summary_timeout_ms
  elseif settings and settings.budget_summary_timeout_ms ~= nil then
    summary_timeout_ms = settings.budget_summary_timeout_ms
  else
    summary_timeout_ms = M.DEFAULT_SUMMARY_TIMEOUT_MS
  end

  if max_turns ~= nil and not is_positive_int(max_turns) then
    return nil, "budget.max_turns must be a positive integer, got " .. tostring(max_turns)
  end
  if max_wall_ms ~= nil and not is_positive_int(max_wall_ms) then
    return nil, "budget.max_wall_ms must be a positive integer, got " .. tostring(max_wall_ms)
  end
  if max_tokens ~= nil and not is_positive_int(max_tokens) then
    return nil, "budget.max_tokens must be a positive integer, got " .. tostring(max_tokens)
  end
  if max_cost_usd ~= nil and not is_positive_number(max_cost_usd) then
    return nil, "budget.max_cost_usd must be a positive number, got " .. tostring(max_cost_usd)
  end
  if not is_positive_int(summary_timeout_ms) then
    return nil,
      "budget.summary_timeout_ms must be a positive integer, got " .. tostring(summary_timeout_ms)
  end

  return {
    max_turns = max_turns,
    max_wall_ms = max_wall_ms,
    max_tokens = max_tokens,
    max_cost_usd = max_cost_usd,
    summary_timeout_ms = summary_timeout_ms,
  },
    nil
end

---@param stats table|nil
---@return { tokens_total: integer, cost: number, assistant_messages: integer }
function M.capture_baseline(stats)
  local tokens = type(stats) == "table" and type(stats.tokens) == "table" and stats.tokens or {}
  return {
    tokens_total = tonumber(tokens.total) or 0,
    cost = tonumber(type(stats) == "table" and stats.cost) or 0,
    assistant_messages = tonumber(type(stats) == "table" and stats.assistantMessages) or 0,
  }
end

---@param budget_cfg table
---@param stats table|nil
---@param turns_completed? integer
---@param elapsed_ms? integer
---@return { turns: integer, tokens: integer, cost: number, wall_ms: integer }
function M.compute_delta(budget_cfg, stats, turns_completed, elapsed_ms)
  local baseline = type(budget_cfg) == "table" and budget_cfg.baseline or {}
  local tokens = type(stats) == "table" and type(stats.tokens) == "table" and stats.tokens or nil
  local tokens_total = tokens and tonumber(tokens.total) or nil
  local stats_cost = type(stats) == "table" and tonumber(stats.cost) or nil
  local stats_msgs = type(stats) == "table" and tonumber(stats.assistantMessages) or nil

  local delta_turns = stats_msgs
      and math.max(0, stats_msgs - (tonumber(baseline.assistant_messages) or 0))
    or math.max(0, tonumber(turns_completed) or 0)
  local delta_tokens = tokens_total
      and math.max(0, tokens_total - (tonumber(baseline.tokens_total) or 0))
    or 0
  local delta_cost = stats_cost and math.max(0, stats_cost - (tonumber(baseline.cost) or 0)) or 0
  local wall_ms = math.max(0, tonumber(elapsed_ms) or 0)

  return {
    turns = delta_turns,
    tokens = delta_tokens,
    cost = delta_cost,
    wall_ms = wall_ms,
  }
end

---@param budget_cfg table|nil
---@param delta { turns: integer, tokens: integer, cost: number, wall_ms: integer }
---@param opts? { allow_exact_max_turns?: boolean }
---@return string|nil
function M.check_limits(budget_cfg, delta, opts)
  if type(budget_cfg) ~= "table" or type(delta) ~= "table" then
    return nil
  end
  if budget_cfg.max_wall_ms and delta.wall_ms >= budget_cfg.max_wall_ms then
    return "max_wall_ms"
  end
  if budget_cfg.max_turns then
    local allow_exact = type(opts) == "table" and opts.allow_exact_max_turns == true
    if allow_exact then
      if delta.turns > budget_cfg.max_turns then
        return "max_turns"
      end
    elseif delta.turns >= budget_cfg.max_turns then
      return "max_turns"
    end
  end
  if budget_cfg.max_tokens and delta.tokens >= budget_cfg.max_tokens then
    return "max_tokens"
  end
  if budget_cfg.max_cost_usd and (delta.cost + COST_EPSILON) >= budget_cfg.max_cost_usd then
    return "max_cost_usd"
  end
  return nil
end

local Monitor = {}
Monitor.__index = Monitor

function Monitor:_needs_stats_check()
  local b = self.budget
  return b.max_turns ~= nil or b.max_tokens ~= nil or b.max_cost_usd ~= nil
end

function Monitor:_elapsed_ms()
  if not self.started_mono_ms then
    return 0
  end
  return math.max(0, uv.now() - self.started_mono_ms)
end

function Monitor:_finish_exhausted(reason, abort_needed)
  if self.closed then
    return
  end
  self:dispose()
  self.callbacks.on_exhausted(reason, abort_needed)
end

function Monitor:_enter_summarizing(limit_name)
  if self.closed or self.run.status ~= "running" then
    return
  end
  self.wall_timer = close_timer(self.wall_timer)
  self.triggered_limit = limit_name
  self.steer_consumed = false

  self.callbacks.on_enter_summarizing(limit_name)
  if self.closed or self.run.status ~= "budget_summarizing" then
    return
  end

  local timeout_ms = self.budget.summary_timeout_ms or M.DEFAULT_SUMMARY_TIMEOUT_MS
  self.summary_timer = start_oneshot_timer(timeout_ms, function(timer)
    if self.closed or self.summary_timer ~= timer then
      return
    end
    self.summary_timer = nil
    if self.run.status == "budget_summarizing" then
      self:_finish_exhausted("summarize_timeout", true)
    end
  end)

  self.steer_in_flight = true
  self.callbacks.steer(M.SUMMARY_PROMPT, function(ok)
    self.steer_in_flight = false
    if self.closed or self.run.status ~= "budget_summarizing" then
      return
    end
    if not ok then
      self:_finish_exhausted("summarize_steer_unconsumed", true)
      return
    end
    if self.pending_agent_end and not self.steer_consumed then
      self:_finish_exhausted("summarize_steer_unconsumed", true)
    end
  end)
end

function Monitor:_run_stats_check()
  if self.closed or self.run.status ~= "running" then
    return
  end
  self.stats_check_in_flight = true
  self.callbacks.get_session_stats(function(ok, stats)
    self.stats_check_in_flight = false
    if self.closed or self.run.status ~= "running" then
      return
    end

    local delta =
      M.compute_delta(self.budget, ok and stats or nil, self.turns_completed, self:_elapsed_ms())
    local exceeded = M.check_limits(self.budget, delta, {
      allow_exact_max_turns = self.pending_agent_end == true,
    })
    if exceeded then
      self:_enter_summarizing(exceeded)
      return
    end

    if self.recheck_stats_needed then
      self.recheck_stats_needed = false
      self:_run_stats_check()
      return
    end

    if self.pending_agent_end then
      self.pending_agent_end = false
      self.callbacks.on_deferred_agent_end()
    end
  end)
end

function Monitor:start()
  if self.closed or self.started then
    return
  end
  self.started = true
  self.started_mono_ms = uv.now()
  local max_wall_ms = self.budget.max_wall_ms
  if max_wall_ms then
    self.wall_timer = start_oneshot_timer(max_wall_ms, function(timer)
      if self.closed or self.wall_timer ~= timer then
        return
      end
      self.wall_timer = nil
      if self.run.status == "running" then
        self:_enter_summarizing("max_wall_ms")
      end
    end)
  end
end

function Monitor:on_turn_end()
  if self.closed or self.run.status ~= "running" then
    return
  end
  self.turns_completed = self.turns_completed + 1
  if self.budget.max_wall_ms and self:_elapsed_ms() >= self.budget.max_wall_ms then
    self:_enter_summarizing("max_wall_ms")
    return
  end
  if not self:_needs_stats_check() then
    return
  end
  if self.stats_check_in_flight then
    self.recheck_stats_needed = true
    return
  end
  self:_run_stats_check()
end

---@param message table
function Monitor:on_message(message)
  if self.closed or self.run.status ~= "budget_summarizing" then
    return
  end
  if type(message) == "table" and message.role == "user" then
    local text = extract_message_text(message)
    if text:find(M.SUMMARY_MARKER, 1, true) ~= nil then
      self.steer_consumed = true
    end
  end
end

---@return boolean handled
function Monitor:on_tool_execution_start()
  if self.closed or self.run.status ~= "budget_summarizing" or self.steer_consumed ~= true then
    return false
  end
  self:_finish_exhausted("summarize_tool_call", true)
  return true
end

---@return boolean handled_or_deferred
function Monitor:on_agent_end()
  if self.closed then
    return false
  end
  if self.run.status == "running" then
    if self.stats_check_in_flight then
      self.pending_agent_end = true
      return true
    end
    return false
  end
  if self.run.status == "budget_summarizing" then
    if self.steer_consumed then
      self:_finish_exhausted(self.triggered_limit or "max_turns", false)
    elseif self.steer_in_flight then
      self.pending_agent_end = true
    else
      self:_finish_exhausted("summarize_steer_unconsumed", true)
    end
    return true
  end
  return false
end

function Monitor:dispose()
  if self.closed then
    return
  end
  self.closed = true
  self.wall_timer = close_timer(self.wall_timer)
  self.summary_timer = close_timer(self.summary_timer)
  active_monitors[self.run_id] = nil
end

---@param run table
---@param callbacks table
---@return table
function M.new_monitor(run, callbacks)
  assert(type(run) == "table" and type(run.run_id) == "string", "new_monitor requires a run")
  assert(type(callbacks) == "table", "new_monitor requires callbacks")

  if active_monitors[run.run_id] then
    active_monitors[run.run_id]:dispose()
  end

  local monitor = setmetatable({
    run_id = run.run_id,
    run = run,
    budget = type(run.budget) == "table" and run.budget or {},
    callbacks = callbacks,
    started = false,
    started_mono_ms = nil,
    turns_completed = 0,
    stats_check_in_flight = false,
    recheck_stats_needed = false,
    pending_agent_end = false,
    steer_in_flight = false,
    steer_consumed = false,
    triggered_limit = nil,
    wall_timer = nil,
    summary_timer = nil,
    closed = false,
  }, Monitor)

  active_monitors[run.run_id] = monitor
  return monitor
end

function M.reset()
  local monitors = {}
  for _, monitor in pairs(active_monitors) do
    table.insert(monitors, monitor)
  end
  active_monitors = {}
  for _, monitor in ipairs(monitors) do
    monitor:dispose()
  end
end

return M
