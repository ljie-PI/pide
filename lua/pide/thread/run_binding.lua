--- Bidirectional `run_id <-> thread_id <-> client` binding table and single-writer command gate.
local M = {}

---@class PideRunController
---@field prompt? fun(payload: table, opts?: table): any, any
---@field steer? fun(payload: table, opts?: table): any, any
---@field follow_up? fun(payload: table, opts?: table): any, any
---@field abort? fun(): any, any
---@field stop? fun(): any, any
---@field interrupt? fun(payload: table): any, any
---@field compact? fun(): any, any

---@class PideRunBindingInfo
---@field run_id string
---@field thread_id string
---@field client table|nil

---@class PideRunGateError
---@field code "run_active"
---@field run_id string
---@field thread_id string
---@field command string
---@field message string

local GateError = {}
GateError.__index = GateError

function GateError:__tostring()
  return self.message
end

local by_run = {}
local by_thread = {}
local by_client = {}

local function client_key(client)
  if type(client) == "table" and type(client.id) == "string" and client.id ~= "" then
    return client.id
  end
  return client
end

---@param binding table|nil
---@return PideRunBindingInfo|nil
local function snapshot(binding)
  if not binding then
    return nil
  end
  return {
    run_id = binding.run_id,
    thread_id = binding.thread_id,
    client = binding.client,
  }
end

---@param binding table
---@param command string
---@param detail? string
---@return PideRunGateError
local function make_gate_error(binding, command, detail)
  local msg = detail
    or string.format(
      "thread %s is controlled by active run %s; %s rejected",
      binding.thread_id,
      binding.run_id,
      command
    )
  return setmetatable({
    code = "run_active",
    run_id = binding.run_id,
    thread_id = binding.thread_id,
    command = command,
    message = msg,
  }, GateError)
end

---@param run_id string
---@param thread_id string
---@param opts? { client?: table, controller?: PideRunController|function }
---@return PideRunBindingInfo|nil, string|nil
function M.bind(run_id, thread_id, opts)
  opts = opts or {}
  if type(run_id) ~= "string" or run_id == "" then
    return nil, "invalid run_id"
  end
  if type(thread_id) ~= "string" or thread_id == "" then
    return nil, "invalid thread_id"
  end
  if by_run[run_id] then
    return nil, "run already bound: " .. run_id
  end
  if by_thread[thread_id] then
    return nil, "thread already bound to active run: " .. by_thread[thread_id].run_id
  end

  local client = opts.client
  local ck = nil
  if client ~= nil then
    if type(client.is_alive) == "function" and not client:is_alive() then
      return nil, "client is not alive"
    end
    ck = client_key(client)
    if by_client[ck] then
      return nil, "client already bound to active run: " .. by_client[ck].run_id
    end
  end

  local binding = {
    run_id = run_id,
    thread_id = thread_id,
    client = client,
    controller = opts.controller,
    client_unsub = nil,
  }
  by_run[run_id] = binding
  by_thread[thread_id] = binding
  if ck ~= nil then
    by_client[ck] = binding
    if type(client.subscribe) == "function" then
      binding.client_unsub = client:subscribe({
        on_exit = function()
          M.unbind(run_id)
        end,
      })
    end
  end
  return snapshot(binding), nil
end

---@param run_id string
---@return boolean
function M.unbind(run_id)
  local binding = by_run[run_id]
  if not binding then
    return false
  end
  by_run[run_id] = nil
  if by_thread[binding.thread_id] == binding then
    by_thread[binding.thread_id] = nil
  end
  if binding.client ~= nil then
    local ck = client_key(binding.client)
    if by_client[ck] == binding then
      by_client[ck] = nil
    end
  end
  if binding.client_unsub then
    local unsub = binding.client_unsub
    binding.client_unsub = nil
    pcall(unsub)
  end
  return true
end

---@param thread_id string
---@return boolean
function M.unbind_thread(thread_id)
  local binding = by_thread[thread_id]
  if not binding then
    return false
  end
  return M.unbind(binding.run_id)
end

---@param client table|string|nil
---@return boolean
function M.unbind_client(client)
  if client == nil then
    return false
  end
  local binding = by_client[client_key(client)]
  if not binding then
    return false
  end
  return M.unbind(binding.run_id)
end

---@param run_id string
---@return string|nil thread_id, PideRunBindingInfo|nil info
function M.by_run(run_id)
  local binding = by_run[run_id]
  if not binding then
    return nil, nil
  end
  return binding.thread_id, snapshot(binding)
end

---@param thread_id string
---@return string|nil run_id, PideRunBindingInfo|nil info
function M.by_thread(thread_id)
  local binding = by_thread[thread_id]
  if not binding then
    return nil, nil
  end
  return binding.run_id, snapshot(binding)
end

---@param client table|string|nil
---@return string|nil run_id, PideRunBindingInfo|nil info
function M.by_client(client)
  if client == nil then
    return nil, nil
  end
  local binding = by_client[client_key(client)]
  if not binding then
    return nil, nil
  end
  return binding.run_id, snapshot(binding)
end

---@param thread_id string
---@return boolean
function M.is_bound(thread_id)
  return by_thread[thread_id] ~= nil
end

---@param thread_id string
---@param command string
---@param payload? any
---@param opts? table
---@return boolean gated, any result, PideRunGateError|string|nil err
function M.gate(thread_id, command, payload, opts)
  local binding = by_thread[thread_id]
  if not binding then
    return false, nil, nil
  end

  local controller = binding.controller
  local handler = nil
  local pass_command = false
  if type(controller) == "function" then
    handler = controller
    pass_command = true
  elseif type(controller) == "table" and type(controller[command]) == "function" then
    handler = controller[command]
  end

  if not handler then
    return true, nil, make_gate_error(binding, command)
  end

  local res, err
  if pass_command then
    res, err = handler(command, payload, opts)
  else
    res, err = handler(payload, opts)
  end
  if err ~= nil then
    return true, nil, err
  end
  if res == false then
    return true, nil, make_gate_error(binding, command)
  end
  if res == nil then
    return true, { routed = true, run_id = binding.run_id, command = command }, nil
  end
  return true, res, nil
end

function M.reset()
  local ids = {}
  for run_id in pairs(by_run) do
    table.insert(ids, run_id)
  end
  for _, run_id in ipairs(ids) do
    M.unbind(run_id)
  end
  by_run = {}
  by_thread = {}
  by_client = {}
end

return M
