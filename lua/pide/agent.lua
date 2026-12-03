--- Pi JSONL RPC transport over detached `vim.system()` process groups (ADR-0001, ADR-0002).
local config = require("pide.config")
local process = require("pide.process")

local M = {}

local active_clients = {}
local client_seq = 0
local leave_autocmd_id = nil

local function ensure_leave_autocmd()
  if leave_autocmd_id then
    return
  end
  local group = vim.api.nvim_create_augroup("PideAgentLeave", { clear = true })
  leave_autocmd_id = vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      -- One unhandled throw in VimLeavePre cancels later handlers and VimLeave (ADR-0002).
      pcall(M.stop_all)
    end,
  })
end

local function build_command(opts)
  local cmd = config.normalize_command(opts.command or config.get().agent.command or { "pi" })
  table.insert(cmd, "--mode")
  table.insert(cmd, "rpc")

  if opts.no_session then
    table.insert(cmd, "--no-session")
  else
    if opts.session_dir then
      table.insert(cmd, "--session-dir")
      table.insert(cmd, opts.session_dir)
    end
    if opts.fork_session then
      table.insert(cmd, "--fork")
      table.insert(cmd, opts.fork_session)
    else
      local session_ref = opts.session_file or opts.session_id
      if session_ref then
        table.insert(cmd, "--session")
        table.insert(cmd, session_ref)
      end
    end
  end
  if opts.no_tools then
    table.insert(cmd, "--no-tools")
  end
  if type(opts.model) == "string" and opts.model ~= "" then
    local has_provider = type(opts.provider) == "string" and opts.provider ~= ""
    local model_arg = has_provider and (opts.provider .. "/" .. opts.model) or opts.model
    table.insert(cmd, "--model")
    table.insert(cmd, model_arg)
  end
  if opts.thinking then
    table.insert(cmd, "--thinking")
    table.insert(cmd, opts.thinking)
  end
  return cmd
end

local function defer_error(cb, msg)
  if cb then
    vim.schedule(function()
      cb(false, nil, msg)
    end)
  end
  return nil, msg
end

local Client = {}
Client.__index = Client

local function fail_all_pending(client, err_msg)
  local pending = client._pending
  client._pending = {}
  for _, cb in pairs(pending) do
    pcall(cb, false, nil, err_msg)
  end
end

local function handle_json_line(client, line)
  local trimmed = vim.trim(line)
  if trimmed == "" then
    return
  end
  local ok, obj = pcall(vim.json.decode, trimmed)
  if not ok or type(obj) ~= "table" then
    if client.on_error then
      pcall(client.on_error, "malformed jsonl line: " .. trimmed)
    end
    return
  end

  if obj.type == "response" and obj.id ~= nil then
    local cb = client._pending[tostring(obj.id)]
    client._pending[tostring(obj.id)] = nil
    if cb then
      if obj.success then
        pcall(cb, true, obj.data, nil)
      else
        pcall(cb, false, obj.data, obj.error or "rpc command failed")
      end
    end
    return
  end

  if client.on_event then
    pcall(client.on_event, obj)
  end
end

local function feed_stdout_chunk(client, chunk)
  if not chunk or chunk == "" then
    return
  end
  client._stdout_buf = client._stdout_buf .. chunk
  while true do
    local nl = client._stdout_buf:find("\n", 1, true)
    if not nl then
      break
    end
    local line = client._stdout_buf:sub(1, nl - 1):gsub("\r$", "")
    client._stdout_buf = client._stdout_buf:sub(nl + 1)
    handle_json_line(client, line)
  end
end

---@return boolean
function Client:is_alive()
  return not self._stopped and self._proc ~= nil and not self._proc.exited
end

---@return { pid: integer, pgid: integer, start_time: string, host: string }|nil
function Client:process_meta()
  if not self._proc or not self._proc.pid then
    return nil
  end
  return {
    pid = self._proc.pid,
    pgid = self._proc.pgid,
    start_time = self._proc.start_time,
    host = self._proc.host,
  }
end

---@param payload table
---@param cb? fun(ok: boolean, data: any, err: string|nil)
---@return string|nil, string|nil
function Client:request(payload, cb)
  if not self:is_alive() then
    return defer_error(cb, "agent process is not running")
  end

  self._req_seq = self._req_seq + 1
  local req_id = tostring(self._req_seq)
  local wire = vim.tbl_extend("force", payload, { id = req_id })
  local ok_enc, encoded = pcall(vim.json.encode, wire)
  if not ok_enc then
    return defer_error(cb, encoded)
  end

  if cb then
    self._pending[req_id] = cb
  end

  local ok_write, write_err = pcall(self._proc.sys.write, self._proc.sys, encoded .. "\n")
  if not ok_write then
    self._pending[req_id] = nil
    return defer_error(cb, tostring(write_err))
  end
  return req_id, nil
end

---@param method string
---@param timeout_ms? integer
---@param ... any
---@return any, string|nil
function Client:call_sync(method, timeout_ms, ...)
  local argc = select("#", ...)
  local args = { ... }
  local done = false
  local out_ok, out_data, out_err = false, nil, "timeout"
  args[argc + 1] = function(ok, data, err)
    out_ok = ok
    out_data = data
    out_err = err
    done = true
  end
  self[method](self, unpack(args, 1, argc + 1))
  local _, wait_reason = vim.wait(timeout_ms or 5000, function()
    return done
  end, 10)
  if not done then
    if wait_reason == -2 then
      return nil, "rpc cancelled"
    end
    return nil, "rpc timeout"
  end
  if not out_ok then
    return nil, out_err or "rpc error"
  end
  return out_data == nil and true or out_data, nil
end

---@param cb fun(ok: boolean, data: table|nil, err: string|nil)
function Client:get_state(cb)
  self:request({ type = "get_state" }, function(ok, data, err)
    if ok and type(data) == "table" then
      self.session_id = data.sessionId or self.session_id
      self.session_file = data.sessionFile or self.session_file
    end
    if cb then
      cb(ok, data, err)
    end
  end)
end

---@param since_id? string|nil
---@param cb fun(ok: boolean, data: table|nil, err: string|nil)
function Client:get_entries(since_id, cb)
  local req = { type = "get_entries" }
  if since_id then
    req.since = since_id
  end
  self:request(req, function(ok, data, err)
    -- Unknown `since` cursor triggers a full get_entries repull (ADR-0001).
    if not ok and since_id then
      self:request({ type = "get_entries" }, cb)
      return
    end
    if cb then
      cb(ok, data, err)
    end
  end)
end

---@param message string
---@param cb? fun(ok: boolean, data: any, err: string|nil)
function Client:prompt(message, cb)
  self:request({ type = "prompt", message = message }, cb)
end

---@param message string
---@param cb? fun(ok: boolean, data: any, err: string|nil)
function Client:steer(message, cb)
  self:request({ type = "steer", message = message }, cb)
end

---@param message string
---@param cb? fun(ok: boolean, data: any, err: string|nil)
function Client:follow_up(message, cb)
  self:request({ type = "follow_up", message = message }, cb)
end

---@param cb? fun(ok: boolean, data: any, err: string|nil)
function Client:abort(cb)
  self:request({ type = "abort" }, cb)
end

---@param cb? fun(ok: boolean, data: any, err: string|nil)
function Client:clear_queue(cb)
  self:request({ type = "clear_queue" }, cb)
end

---@param cb? fun(ok: boolean, data: any, err: string|nil)
function Client:compact(cb)
  self:request({ type = "compact" }, cb)
end

local function request_and_sync_state(client, payload, cb)
  client:request(payload, function(ok, _, err)
    if not ok then
      if cb then
        cb(false, nil, err)
      end
      return
    end
    client:get_state(cb)
  end)
end

---@param provider string
---@param model_id string
---@param cb? fun(ok: boolean, state: table|nil, err: string|nil)
function Client:set_model(provider, model_id, cb)
  request_and_sync_state(self, { type = "set_model", provider = provider, modelId = model_id }, cb)
end

---@param level string
---@param cb? fun(ok: boolean, state: table|nil, err: string|nil)
function Client:set_thinking_level(level, cb)
  -- Pi silently rewrites invalid thinking levels; always resync from get_state (ADR-0001).
  request_and_sync_state(self, { type = "set_thinking_level", level = level }, cb)
end

---@param cb fun(ok: boolean, data: table|nil, err: string|nil)
function Client:get_available_models(cb)
  self:request({ type = "get_available_models" }, cb)
end

---@param entry_id string
---@param cb fun(ok: boolean, data: table|nil, err: string|nil)
function Client:fork(entry_id, cb)
  self:request({ type = "fork", entryId = entry_id }, function(ok, fork_data, err)
    if not ok then
      if cb then
        cb(false, nil, err)
      end
      return
    end
    -- Fork response omits the new session id/file; immediately fetch get_state (ADR-0001).
    self:get_state(function(st_ok, state, st_err)
      if cb then
        cb(st_ok, st_ok and { fork = fork_data, state = state } or nil, st_err)
      end
    end)
  end)
end

---@param opts? { grace_ms?: integer, term_ms?: integer, wait_ms?: integer }
function Client:stop(opts)
  if self._stopped then
    return
  end
  self._stopped = true
  active_clients[self.id] = nil
  fail_all_pending(self, "client stopped")
  if self._proc then
    process.stop_group(self._proc, opts)
  end
end

---@param opts table
---@return table|nil, string|nil
function M.spawn(opts)
  opts = opts or {}
  local cmd = build_command(opts)
  if #cmd == 0 or vim.fn.executable(cmd[1]) ~= 1 then
    return nil, string.format("agent executable not found: %s", tostring(cmd[1]))
  end
  if opts.session_dir and not opts.no_session then
    vim.fn.mkdir(opts.session_dir, "p")
  end

  client_seq = client_seq + 1
  local client = setmetatable({
    id = "agent-" .. tostring(client_seq),
    cwd = opts.cwd or vim.fn.getcwd(),
    session_dir = opts.session_dir,
    session_id = nil,
    session_file = opts.session_file,
    on_event = opts.on_event,
    on_error = opts.on_error,
    on_exit = opts.on_exit,
    _proc = nil,
    _req_seq = 0,
    _pending = {},
    _stdout_buf = "",
    _stopped = false,
  }, Client)

  local proc, spawn_err = process.spawn_detached(cmd, {
    cwd = client.cwd,
    stdin = true,
    stdout = function(err, data)
      if err then
        vim.schedule(function()
          if client.on_error then
            pcall(client.on_error, tostring(err))
          end
        end)
        return
      end
      if data then
        vim.schedule(function()
          feed_stdout_chunk(client, data)
        end)
      end
    end,
    stderr = function(_, data)
      if data and vim.trim(data) ~= "" then
        vim.schedule(function()
          if client.on_error then
            pcall(client.on_error, vim.trim(data))
          end
        end)
      end
    end,
    on_exit = function(res)
      active_clients[client.id] = nil
      if client._stdout_buf ~= "" then
        handle_json_line(client, client._stdout_buf)
        client._stdout_buf = ""
      end
      fail_all_pending(client, string.format("agent exited (code=%s)", tostring(res.code)))
      if client.on_exit then
        pcall(client.on_exit, res)
      end
    end,
  })
  if not proc then
    return nil, spawn_err
  end

  client._proc = proc
  active_clients[client.id] = client
  ensure_leave_autocmd()
  return client, nil
end

function M.stop_all(opts)
  local list = {}
  for _, client in pairs(active_clients) do
    table.insert(list, client)
  end
  for _, client in ipairs(list) do
    pcall(client.stop, client, opts)
  end
  active_clients = {}
end

return M
