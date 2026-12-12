--- Subagent D8 hard limits (max_depth, max_spawns_per_thread, max_concurrency) and FIFO queue.
local config = require("pide.config")
local registry = require("pide.subagents.registry")
local util = require("pide.util")

local M = {}

local spawns_by_thread = {}
local queue = {}
local queued_by_id = {}
local starting = {}
local draining = false
local drain_scheduled = false
local pending_drain = false
local event_unsub = nil
local settings_getter = nil
local generation = 0

local function is_positive_int(v)
  return type(v) == "number" and v >= 1 and v == math.floor(v) and v ~= math.huge
end

local function is_executing_status(status)
  return status == "running" or status == "budget_summarizing"
end

local function resolve_limits(settings)
  local cfg = settings or (settings_getter and settings_getter()) or config.get().subagents or {}
  local defaults = config.get().subagents or {}
  return {
    max_depth = cfg.max_depth or defaults.max_depth or 2,
    max_concurrency = cfg.max_concurrency or defaults.max_concurrency or 4,
    max_spawns_per_thread = cfg.max_spawns_per_thread or defaults.max_spawns_per_thread or 16,
  }
end

function M.schedule_drain()
  if draining then
    pending_drain = true
    return
  end
  if drain_scheduled or #queue == 0 then
    return
  end
  drain_scheduled = true
  local gen = generation
  vim.schedule(function()
    drain_scheduled = false
    if gen ~= generation then
      return
    end
    M.drain()
  end)
end

local function ensure_wired(get_settings)
  if type(get_settings) == "function" then
    settings_getter = get_settings
  end
  if event_unsub then
    return
  end
  event_unsub = registry.on_event(function(ev)
    if
      type(ev) == "table"
      and ev.type == "run_status"
      and registry.is_terminal_status(ev.status)
      and #queue > 0
    then
      M.schedule_drain()
    end
  end)
end

---@param get_settings fun(): table
function M.set_settings_getter(get_settings)
  if type(get_settings) == "function" then
    settings_getter = get_settings
  end
  if #queue > 0 and M.has_slot() then
    M.schedule_drain()
  end
end

---@param opts? table
---@return integer|nil, string|nil
function M.resolve_depth(opts)
  opts = opts or {}
  local parent_run = opts.parent_run_id and registry.get(opts.parent_run_id) or nil
  if parent_run then
    return (tonumber(parent_run.depth) or 1) + 1, nil
  end
  if opts.depth == nil then
    return 1, nil
  end
  if not is_positive_int(opts.depth) then
    return nil, "depth must be a positive integer, got " .. tostring(opts.depth)
  end
  return opts.depth, nil
end

---@param opts? table
---@param settings? table
---@return { depth: integer, parent_thread_id: string|nil }|nil, string|nil
function M.check_spawn(opts, settings)
  opts = opts or {}
  local depth, depth_err = M.resolve_depth(opts)
  if not depth then
    return nil, depth_err
  end

  local lim = resolve_limits(settings)
  if depth > lim.max_depth then
    return nil,
      string.format("max_depth_exceeded: depth %d exceeds max_depth %d", depth, lim.max_depth)
  end

  local parent_thread_id = util.non_empty(opts.parent_thread_id)
  if parent_thread_id then
    local count = spawns_by_thread[parent_thread_id] or 0
    if count >= lim.max_spawns_per_thread then
      return nil,
        string.format(
          "max_spawns_per_thread_exceeded: thread %s reached limit %d",
          parent_thread_id,
          lim.max_spawns_per_thread
        )
    end
  end

  return {
    depth = depth,
    parent_thread_id = parent_thread_id,
  }, nil
end

---@param parent_thread_id string|nil
---@return integer
function M.record_spawn(parent_thread_id)
  if type(parent_thread_id) ~= "string" or parent_thread_id == "" then
    return 0
  end
  local next_count = (spawns_by_thread[parent_thread_id] or 0) + 1
  spawns_by_thread[parent_thread_id] = next_count
  return next_count
end

---@param parent_thread_id string|nil
function M.rollback_spawn(parent_thread_id)
  if type(parent_thread_id) ~= "string" or parent_thread_id == "" then
    return
  end
  local count = spawns_by_thread[parent_thread_id] or 0
  if count <= 1 then
    spawns_by_thread[parent_thread_id] = nil
  else
    spawns_by_thread[parent_thread_id] = count - 1
  end
end

---@return integer
function M.executing_count()
  local counted = {}
  local count = 0
  for _, run in ipairs(registry.list()) do
    if is_executing_status(run.status) then
      counted[run.run_id] = true
      count = count + 1
    end
  end
  for run_id in pairs(starting) do
    if not counted[run_id] then
      count = count + 1
    end
  end
  return count
end

---@param settings? table
---@return boolean
function M.has_slot(settings)
  local lim = resolve_limits(settings)
  return M.executing_count() < lim.max_concurrency
end

---@return boolean
function M.has_queued()
  return #queue > 0
end

---@param run_id string|nil
function M.mark_starting(run_id)
  if type(run_id) == "string" and run_id ~= "" then
    starting[run_id] = true
  end
end

---@param run_id string|nil
function M.unmark_starting(run_id)
  if type(run_id) == "string" and run_id ~= "" then
    starting[run_id] = nil
  end
end

---@param run table
---@param start_fn fun(): table|nil, string|nil
---@param get_settings? fun(): table
function M.enqueue(run, start_fn, get_settings)
  ensure_wired(get_settings)
  local entry = {
    run_id = run.run_id,
    run = run,
    start_fn = start_fn,
  }
  table.insert(queue, entry)
  queued_by_id[run.run_id] = entry
end

---@param run_id string|nil
---@return boolean
function M.remove_queued(run_id)
  if not run_id or not queued_by_id[run_id] then
    return false
  end
  queued_by_id[run_id] = nil
  for i = 1, #queue do
    if queue[i].run_id == run_id then
      table.remove(queue, i)
      return true
    end
  end
  return false
end

function M.drain()
  if draining then
    pending_drain = true
    return
  end
  draining = true
  local gen = generation
  while gen == generation and #queue > 0 and M.has_slot() do
    local entry = table.remove(queue, 1)
    queued_by_id[entry.run_id] = nil
    if entry.run.status == "queued" then
      starting[entry.run_id] = true
      pcall(entry.start_fn)
      starting[entry.run_id] = nil
    end
  end
  draining = false
  if gen == generation and (pending_drain or (#queue > 0 and M.has_slot())) then
    pending_drain = false
    M.schedule_drain()
  else
    pending_drain = false
  end
end

function M.reset()
  generation = generation + 1
  if event_unsub then
    local unsub = event_unsub
    event_unsub = nil
    pcall(unsub)
  end
  spawns_by_thread = {}
  queue = {}
  queued_by_id = {}
  starting = {}
  draining = false
  drain_scheduled = false
  pending_drain = false
  settings_getter = nil
end

return M
