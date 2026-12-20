--- Pi JSONL RPC transport over `pide.process` spawn plans.
local config = require("pide.config")
local process = require("pide.process")
local util = require("pide.util")

local M = {}

local active_clients = {}
local client_seq = 0
local leave_autocmd_id = nil

local function stop_clients(opts, predicate)
  local list = {}
  for _, client in pairs(active_clients) do
    if not predicate or predicate(client) then
      table.insert(list, client)
    end
  end
  for _, client in ipairs(list) do
    pcall(client.stop, client, opts)
  end
end

local function stop_on_leave()
  stop_clients(nil, function(client)
    return client.leave_policy ~= "detach"
  end)
end

local function ensure_leave_autocmd()
  if leave_autocmd_id then
    return
  end
  local group = vim.api.nvim_create_augroup("PideAgentLeave", { clear = true })
  leave_autocmd_id = vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      -- One unhandled throw in VimLeavePre cancels later handlers and VimLeave.
      pcall(stop_on_leave)
    end,
  })
end

local function append_csv_flag(cmd, flag, value)
  if type(value) == "table" then
    local items = {}
    for _, item in ipairs(value) do
      if type(item) == "string" and item ~= "" then
        table.insert(items, item)
      end
    end
    if #items > 0 then
      table.insert(cmd, flag)
      table.insert(cmd, table.concat(items, ","))
    end
  elseif type(value) == "string" and value ~= "" then
    table.insert(cmd, flag)
    table.insert(cmd, value)
  end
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
  if opts.no_extensions then
    table.insert(cmd, "-ne")
  end
  if type(opts.extensions) == "table" then
    for _, ext in ipairs(opts.extensions) do
      if type(ext) == "string" and ext ~= "" then
        table.insert(cmd, "-e")
        table.insert(cmd, ext)
      end
    end
  end
  append_csv_flag(cmd, "--exclude-tools", opts.exclude_tools)
  append_csv_flag(cmd, "--tools", opts.tools)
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

local TRANSPORT_ERRORS = {
  ["rpc timeout"] = true,
  ["rpc cancelled"] = true,
  ["agent process is not running"] = true,
  ["client stopped"] = true,
}

---@param err any
---@return boolean
function M.is_transport_error(err)
  if type(err) ~= "string" then
    return false
  end
  return TRANSPORT_ERRORS[err] == true
    or err:match("^rpc write failed:") ~= nil
    or err:match("^agent exited") ~= nil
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
    client._error_emitter.emit("malformed jsonl line: " .. trimmed)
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

  client._event_emitter.emit(obj)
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

---@class PideClientHandlers
---@field on_event? fun(ev: table)
---@field on_error? fun(msg: string)
---@field on_exit? fun(res: table)

---@param handler fun(ev: table)|PideClientHandlers
---@return fun() unsubscribe
function Client:subscribe(handler)
  if type(handler) == "function" then
    return self._event_emitter.on(handler)
  end
  assert(type(handler) == "table", "subscribe expects a function or handler table")
  local disposables = util.new_disposables()
  if type(handler.on_event) == "function" then
    disposables.add(self._event_emitter.on(handler.on_event))
  end
  if type(handler.on_error) == "function" then
    disposables.add(self._error_emitter.on(handler.on_error))
  end
  if type(handler.on_exit) == "function" then
    disposables.add(self._exit_emitter.on(handler.on_exit))
  end
  return disposables.dispose
end

---@return boolean
function Client:is_alive()
  return not self._stopped and self._proc ~= nil and not self._proc.exited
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
    return defer_error(cb, "rpc write failed: " .. tostring(write_err))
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
    -- Unknown `since` cursor triggers a full get_entries repull.
    if not ok and since_id then
      self:request({ type = "get_entries" }, cb)
      return
    end
    if cb then
      cb(ok, data, err)
    end
  end)
end

local function send_message_request(client, cmd_type, message, images_or_cb, cb)
  local images = nil
  if type(images_or_cb) == "function" then
    cb = images_or_cb
  elseif type(images_or_cb) == "table" then
    images = images_or_cb
  end
  local payload = { type = cmd_type, message = message }
  if type(images) == "table" and #images > 0 then
    payload.images = images
  end
  client:request(payload, cb)
end

---@param message string
---@param images_or_cb? table[]|fun(ok: boolean, data: any, err: string|nil)
---@param cb? fun(ok: boolean, data: any, err: string|nil)
function Client:prompt(message, images_or_cb, cb)
  send_message_request(self, "prompt", message, images_or_cb, cb)
end

---@param message string
---@param images_or_cb? table[]|fun(ok: boolean, data: any, err: string|nil)
---@param cb? fun(ok: boolean, data: any, err: string|nil)
function Client:steer(message, images_or_cb, cb)
  send_message_request(self, "steer", message, images_or_cb, cb)
end

---@param message string
---@param images_or_cb? table[]|fun(ok: boolean, data: any, err: string|nil)
---@param cb? fun(ok: boolean, data: any, err: string|nil)
function Client:follow_up(message, images_or_cb, cb)
  send_message_request(self, "follow_up", message, images_or_cb, cb)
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

local function request_and_sync_state(client, payload, result_key, cb)
  client:request(payload, function(ok, res_data, err)
    if not ok then
      if cb then
        cb(false, nil, err)
      end
      return
    end
    if not result_key then
      client:get_state(cb)
      return
    end
    client:get_state(function(st_ok, state, st_err)
      if cb then
        cb(st_ok, st_ok and { [result_key] = res_data, state = state } or nil, st_err)
      end
    end)
  end)
end

---@param provider string
---@param model_id string
---@param cb? fun(ok: boolean, state: table|nil, err: string|nil)
function Client:set_model(provider, model_id, cb)
  request_and_sync_state(
    self,
    { type = "set_model", provider = provider, modelId = model_id },
    nil,
    cb
  )
end

---@param level string
---@param cb? fun(ok: boolean, state: table|nil, err: string|nil)
function Client:set_thinking_level(level, cb)
  -- Pi silently rewrites invalid thinking levels; always resync from get_state.
  request_and_sync_state(self, { type = "set_thinking_level", level = level }, nil, cb)
end

---@param cb? fun(ok: boolean, data: table|nil, err: string|nil)
function Client:get_available_models(cb)
  self:request({ type = "get_available_models" }, cb)
end

---@param cb? fun(ok: boolean, data: table|nil, err: string|nil)
function Client:get_available_thinking_levels(cb)
  self:request({ type = "get_available_thinking_levels" }, cb)
end

---@param cb? fun(ok: boolean, data: table|nil, err: string|nil)
function Client:get_tree(cb)
  self:request({ type = "get_tree" }, cb)
end

---@param cb? fun(ok: boolean, data: table|nil, err: string|nil)
function Client:get_session_stats(cb)
  self:request({ type = "get_session_stats" }, cb)
end

---@param cb? fun(ok: boolean, data: table|nil, err: string|nil)
function Client:get_commands(cb)
  self:request({ type = "get_commands" }, cb)
end

---@param entry_id string
---@param cb fun(ok: boolean, data: table|nil, err: string|nil)
function Client:fork(entry_id, cb)
  -- Fork response omits the new session id/file; immediately fetch get_state.
  request_and_sync_state(self, { type = "fork", entryId = entry_id }, "fork", cb)
end

---@param cb? fun(ok: boolean, data: { clone: table|nil, state: table }|nil, err: string|nil)
function Client:clone(cb)
  -- Clone switches the process session without returning session id/file; resync via get_state.
  request_and_sync_state(self, { type = "clone" }, "clone", cb)
end

--- Write a one-way JSONL frame to stdin without expecting an RPC response.
---@param payload table
---@return boolean, string|nil
function Client:notify(payload)
  if type(payload) ~= "table" then
    return false, "notify payload must be a table"
  end
  if type(payload.type) ~= "string" or payload.type == "" then
    return false, "notify payload.type must be a non-empty string"
  end
  if not self:is_alive() then
    return false, "agent process is not running"
  end

  local ok_enc, encoded = pcall(vim.json.encode, payload)
  if not ok_enc then
    return false, tostring(encoded)
  end

  local ok_write, write_err = pcall(self._proc.sys.write, self._proc.sys, encoded .. "\n")
  if not ok_write then
    return false, tostring(write_err)
  end
  return true, nil
end

---@param reply { value?: string, confirmed?: boolean, cancelled?: boolean }
---@return boolean, string|nil
function M.validate_ui_reply(reply)
  if type(reply) ~= "table" then
    return false, "extension_ui_response reply must be a table"
  end

  local field_count = 0
  for key, val in pairs(reply) do
    if key == "value" then
      if type(val) ~= "string" then
        return false, "extension_ui_response reply.value must be a string"
      end
      field_count = field_count + 1
    elseif key == "confirmed" then
      if type(val) ~= "boolean" then
        return false, "extension_ui_response reply.confirmed must be a boolean"
      end
      field_count = field_count + 1
    elseif key == "cancelled" then
      if val ~= true then
        return false, "extension_ui_response reply.cancelled must be true"
      end
      field_count = field_count + 1
    else
      return false, "unknown extension_ui_response reply field: " .. tostring(key)
    end
  end
  if field_count ~= 1 then
    return false,
      "extension_ui_response reply must specify exactly one of value, confirmed, or cancelled"
  end
  return true, nil
end

---@param id string
---@param reply { value?: string, confirmed?: boolean, cancelled?: boolean }
---@return boolean, string|nil
function Client:extension_ui_response(id, reply)
  if type(id) ~= "string" or id == "" then
    return false, "extension_ui_response id must be a non-empty string"
  end
  local valid, err = M.validate_ui_reply(reply)
  if not valid then
    return false, err
  end
  local payload = vim.tbl_extend("force", {
    type = "extension_ui_response",
    id = id,
  }, reply)
  return self:notify(payload)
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
    process.stop(self._proc, opts)
  end
end

---@param opts table
---@return table|nil, string|nil
function M.spawn(opts)
  opts = opts or {}
  local leave_policy = opts.leave_policy or "stop"
  if leave_policy ~= "stop" and leave_policy ~= "detach" then
    return nil, "invalid leave_policy: " .. tostring(leave_policy)
  end

  local cmd = build_command(opts)
  local plan, resolve_err = process.resolve_command(cmd)
  if not plan then
    return nil, resolve_err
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
    leave_policy = leave_policy,
    pid = nil,
    pgid = nil,
    _event_emitter = util.new_emitter(),
    _error_emitter = util.new_emitter(),
    _exit_emitter = util.new_emitter(),
    _proc = nil,
    _req_seq = 0,
    _pending = {},
    _stdout_buf = "",
    _stopped = false,
  }, Client)

  if opts.on_event or opts.on_error or opts.on_exit then
    client:subscribe({
      on_event = opts.on_event,
      on_error = opts.on_error,
      on_exit = opts.on_exit,
    })
  end

  local proc, spawn_err = process.spawn(plan, {
    cwd = client.cwd,
    stdin = true,
    stdout = function(err, data)
      if err then
        vim.schedule(function()
          client._error_emitter.emit(tostring(err))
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
          client._error_emitter.emit(vim.trim(data))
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
      client._exit_emitter.emit(res)
    end,
  })
  if not proc then
    return nil, spawn_err
  end

  client._proc = proc
  client.pid = proc.pid
  client.pgid = proc.pgid
  active_clients[client.id] = client
  ensure_leave_autocmd()
  return client, nil
end

function M.stop_all(opts)
  stop_clients(opts)
  active_clients = {}
end

return M
