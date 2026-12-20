--- Subagent D8 hard limits (max_depth, max_spawns_per_thread, max_concurrency) and FIFO queue.
local config = require("pide.config")
local registry = require("pide.subagents.registry")
local util = require("pide.util")

local M = {}

local reserved_by_thread = {}
local rolled_back_runs = {}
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

local function resolve_run_chain_depth(run, visited)
  if type(run) ~= "table" then
    return 0
  end
  visited = visited or {}
  if visited[run.run_id] then
    return tonumber(run.depth) or 1
  end
  visited[run.run_id] = true

  local recorded = tonumber(run.depth)
  if not is_positive_int(recorded) then
    recorded = 1
  end

  local ancestor = util.non_empty(run.parent_run_id) and registry.get(run.parent_run_id) or nil
  if not ancestor and util.non_empty(run.parent_thread_id) then
    ancestor = registry.find_by_child_thread_id(run.parent_thread_id)
  end
  if ancestor and ancestor.run_id ~= run.run_id then
    local ancestor_depth = resolve_run_chain_depth(ancestor, visited)
    if ancestor_depth + 1 > recorded then
      return ancestor_depth + 1
    end
  end
  return recorded
end

---@param opts? table
---@return table|nil, string|nil
function M.resolve_parent_chain(opts)
  opts = opts or {}

  if opts.depth ~= nil and not is_positive_int(opts.depth) then
    return nil, "depth must be a positive integer, got " .. tostring(opts.depth)
  end

  local explicit_parent_run = nil
  if opts.parent_run_id ~= nil then
    local explicit_parent_run_id = util.non_empty(opts.parent_run_id)
    if not explicit_parent_run_id then
      return nil, "parent_chain_mismatch: invalid parent_run_id: " .. tostring(opts.parent_run_id)
    end
    explicit_parent_run = registry.get(explicit_parent_run_id)
    if not explicit_parent_run then
      return nil, "parent_chain_mismatch: unknown parent_run_id: " .. explicit_parent_run_id
    end
  end

  local parent_thread_id = util.non_empty(opts.parent_thread_id)
  local thread_parent_run = parent_thread_id and registry.find_by_child_thread_id(parent_thread_id)
    or nil

  if thread_parent_run and explicit_parent_run then
    if thread_parent_run.run_id ~= explicit_parent_run.run_id then
      return nil,
        string.format(
          "parent_chain_mismatch: parent_thread_id %s belongs to run %s, not %s",
          parent_thread_id,
          thread_parent_run.run_id,
          explicit_parent_run.run_id
        )
    end
  elseif explicit_parent_run and parent_thread_id then
    local bound_child = util.non_empty(explicit_parent_run.child_thread_id)
    if bound_child and bound_child ~= parent_thread_id then
      return nil,
        string.format(
          "parent_chain_mismatch: parent_run_id %s belongs to child thread %s, not %s",
          explicit_parent_run.run_id,
          bound_child,
          parent_thread_id
        )
    end
  end

  local real_parent_run = thread_parent_run or explicit_parent_run
  local resolved_depth
  if real_parent_run then
    resolved_depth = resolve_run_chain_depth(real_parent_run) + 1
    if opts.depth ~= nil and opts.depth ~= resolved_depth then
      return nil,
        string.format(
          "parent_chain_mismatch: explicit depth %d conflicts with parent chain depth %d",
          opts.depth,
          resolved_depth
        )
    end
  else
    resolved_depth = opts.depth or 1
  end

  return {
    depth = resolved_depth,
    parent_run_id = real_parent_run and real_parent_run.run_id or nil,
    parent_thread_id = parent_thread_id,
  },
    nil
end

---@param opts? table
---@return integer|nil, string|nil
function M.resolve_depth(opts)
  local chain, err = M.resolve_parent_chain(opts)
  if not chain then
    return nil, err
  end
  return chain.depth, nil
end

---@param parent_thread_id string|nil
---@return integer
function M.thread_spawn_count(parent_thread_id)
  if type(parent_thread_id) ~= "string" or parent_thread_id == "" then
    return 0
  end
  local counted = {}
  local count = 0
  for _, run in ipairs(registry.list()) do
    if
      run.parent_thread_id == parent_thread_id
      and not rolled_back_runs[run.run_id]
      and not counted[run.run_id]
    then
      counted[run.run_id] = true
      count = count + 1
    end
  end
  local reserved = reserved_by_thread[parent_thread_id]
  if reserved then
    for key in pairs(reserved) do
      if not counted[key] then
        counted[key] = true
        count = count + 1
      end
    end
  end
  return count
end

---@param opts? table
---@param settings? table
---@param extra? { count?: integer }
---@return table|nil, string|nil
function M.check_spawn(opts, settings, extra)
  opts = opts or {}
  local chain, chain_err = M.resolve_parent_chain(opts)
  if not chain then
    return nil, chain_err
  end

  local lim = resolve_limits(settings)
  if chain.depth > lim.max_depth then
    return nil,
      string.format("max_depth_exceeded: depth %d exceeds max_depth %d", chain.depth, lim.max_depth)
  end

  local add_count = (type(extra) == "table" and is_positive_int(extra.count)) and extra.count or 1
  local parent_thread_id = chain.parent_thread_id
  if parent_thread_id then
    local count = M.thread_spawn_count(parent_thread_id)
    if count + add_count > lim.max_spawns_per_thread then
      return nil,
        string.format(
          "max_spawns_per_thread_exceeded: thread %s reached limit %d",
          parent_thread_id,
          lim.max_spawns_per_thread
        )
    end
  end

  return chain, nil
end

---@param parent_thread_id string|nil
---@param run_id string|nil
---@return integer
function M.record_spawn(parent_thread_id, run_id)
  local key = util.non_empty(run_id)
  if type(parent_thread_id) ~= "string" or parent_thread_id == "" or not key then
    return 0
  end
  rolled_back_runs[key] = nil
  local bucket = reserved_by_thread[parent_thread_id]
  if not bucket then
    bucket = {}
    reserved_by_thread[parent_thread_id] = bucket
  end
  bucket[key] = true
  return M.thread_spawn_count(parent_thread_id)
end

---@param parent_thread_id string|nil
---@param run_id string|nil
function M.rollback_spawn(parent_thread_id, run_id)
  local key = util.non_empty(run_id)
  if type(parent_thread_id) ~= "string" or parent_thread_id == "" or not key then
    return
  end
  local bucket = reserved_by_thread[parent_thread_id]
  if bucket then
    bucket[key] = nil
    if next(bucket) == nil then
      reserved_by_thread[parent_thread_id] = nil
    end
  end
  rolled_back_runs[key] = true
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
function M.is_queued(run_id)
  return type(run_id) == "string" and queued_by_id[run_id] ~= nil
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
  reserved_by_thread = {}
  rolled_back_runs = {}
  queue = {}
  queued_by_id = {}
  starting = {}
  draining = false
  drain_scheduled = false
  pending_drain = false
  settings_getter = nil
end

return M
