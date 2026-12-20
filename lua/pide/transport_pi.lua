--- Pi JSONL RPC transport over `pide.process` spawn plans.
local config = require("pide.config")
local process = require("pide.process")
local util = require("pide.util")

local M = {}

local uv = vim.uv

local DEFAULT_MAX_UI_HISTORY = 64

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
  return client:request(payload, cb)
end

---@param message string
---@param images_or_cb? table[]|fun(ok: boolean, data: any, err: string|nil)
---@param cb? fun(ok: boolean, data: any, err: string|nil)
---@return string|nil, string|nil
function Client:prompt(message, images_or_cb, cb)
  return send_message_request(self, "prompt", message, images_or_cb, cb)
end

---@param message string
---@param images_or_cb? table[]|fun(ok: boolean, data: any, err: string|nil)
---@param cb? fun(ok: boolean, data: any, err: string|nil)
---@return string|nil, string|nil
function Client:steer(message, images_or_cb, cb)
  return send_message_request(self, "steer", message, images_or_cb, cb)
end

---@param message string
---@param images_or_cb? table[]|fun(ok: boolean, data: any, err: string|nil)
---@param cb? fun(ok: boolean, data: any, err: string|nil)
---@return string|nil, string|nil
function Client:follow_up(message, images_or_cb, cb)
  return send_message_request(self, "follow_up", message, images_or_cb, cb)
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

local VALUE_UI_METHODS = {
  select = true,
  input = true,
  editor = true,
}

---@param reply { value?: string, confirmed?: boolean, cancelled?: boolean }
---@param method? string
---@return boolean, string|nil
function M.validate_ui_reply(reply, method)
  if type(reply) ~= "table" then
    return false, "extension_ui_response reply must be a table"
  end

  local field_count = 0
  local reply_field = nil
  for key, val in pairs(reply) do
    if key == "value" then
      if type(val) ~= "string" then
        return false, "extension_ui_response reply.value must be a string"
      end
      field_count = field_count + 1
      reply_field = "value"
    elseif key == "confirmed" then
      if type(val) ~= "boolean" then
        return false, "extension_ui_response reply.confirmed must be a boolean"
      end
      field_count = field_count + 1
      reply_field = "confirmed"
    elseif key == "cancelled" then
      if val ~= true then
        return false, "extension_ui_response reply.cancelled must be true"
      end
      field_count = field_count + 1
      reply_field = "cancelled"
    else
      return false, "unknown extension_ui_response reply field: " .. tostring(key)
    end
  end
  if field_count ~= 1 then
    return false,
      "extension_ui_response reply must specify exactly one of value, confirmed, or cancelled"
  end

  if method ~= nil then
    if type(method) ~= "string" or method == "" then
      return false, "extension_ui_response method must be a non-empty string"
    end
    if reply_field ~= "cancelled" then
      if method == "confirm" then
        if reply_field ~= "confirmed" then
          return false, "extension_ui_response for confirm requires confirmed or cancelled"
        end
      elseif VALUE_UI_METHODS[method] then
        if reply_field ~= "value" then
          return false,
            string.format("extension_ui_response for %s requires value or cancelled", method)
        end
      else
        return false, "unsupported extension_ui_response method: " .. method
      end
    end
  end

  return true, nil
end

---@param client_id string
---@param owner_kind "thread"|"run"
---@param owner_id string
---@param request_id string
---@return string
function M.make_ui_request_key(client_id, owner_kind, owner_id, request_id)
  return string.format(
    "%s:%s:%s:%s",
    tostring(client_id),
    tostring(owner_kind),
    tostring(owner_id),
    tostring(request_id)
  )
end

---@param raw any
---@return string|nil
function M.normalize_ui_request_key(raw)
  if type(raw) == "string" then
    local trimmed = vim.trim(raw)
    return trimmed ~= "" and trimmed or nil
  end
  if type(raw) == "table" then
    local key = raw.request_key or raw.key
    if type(key) == "string" and vim.trim(key) ~= "" then
      return vim.trim(key)
    end
  end
  return nil
end

local function monotonic_ms()
  return uv.hrtime() / 1e6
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

local function record_ui_history(map, order, max_keys, key, bare_id)
  local function add(k)
    if type(k) ~= "string" or k == "" or map[k] then
      return
    end
    map[k] = true
    table.insert(order, k)
    while #order > max_keys do
      local oldest = table.remove(order, 1)
      map[oldest] = nil
    end
  end
  add(key)
  if bare_id then
    add(bare_id)
  end
end

local function is_ui_entry_expired(entry, now_ms)
  return entry.expires_at_ms ~= nil and now_ms >= entry.expires_at_ms
end

local UiRequestQueue = {}
UiRequestQueue.__index = UiRequestQueue

---@return table|nil
function UiRequestQueue:head()
  local first = self._entries[1]
  return first and first.request or nil
end

---@return integer
function UiRequestQueue:count()
  return #self._entries
end

---@param entry table
---@return boolean
function UiRequestQueue.is_entry_expired(_, entry)
  return is_ui_entry_expired(entry, monotonic_ms())
end

---@param key string
---@return boolean
function UiRequestQueue:is_expired_key(key)
  return self._expired[key] == true
end

---@param entry table
---@return boolean
function UiRequestQueue:has_entry(entry)
  for _, item in ipairs(self._entries) do
    if item == entry then
      return true
    end
  end
  return false
end

---@class PideUiRequestEntrySpec
---@field key string
---@field request_id string
---@field method string
---@field client table|nil
---@field client_id string
---@field request table
---@field timeout_ms? number
---@field on_timeout? fun()

---@param spec PideUiRequestEntrySpec
---@return table|nil, boolean
function UiRequestQueue:enqueue(spec)
  for _, existing in ipairs(self._entries) do
    if existing.key == spec.key then
      return nil, false
    end
  end

  local timeout_ms = type(spec.timeout_ms) == "number" and spec.timeout_ms > 0 and spec.timeout_ms
    or nil
  local now_ms = monotonic_ms()
  local entry = {
    key = spec.key,
    request_id = spec.request_id,
    method = spec.method,
    client = spec.client,
    client_id = spec.client_id,
    request = spec.request,
    expires_at_ms = timeout_ms and (now_ms + timeout_ms) or nil,
    timer = nil,
  }

  local on_timeout = spec.on_timeout or self._on_timeout
  if timeout_ms and type(on_timeout) == "function" then
    local timer = uv.new_timer()
    entry.timer = timer
    timer:start(
      math.ceil(timeout_ms),
      0,
      vim.schedule_wrap(function()
        if entry.timer ~= timer then
          return
        end
        entry.timer = close_timer(timer)
        on_timeout()
      end)
    )
  end

  table.insert(self._entries, entry)
  return entry, true
end

---@param is_stale_fn? fun(entry: table): boolean
---@return { entry: table, reason: string }[]
function UiRequestQueue:prune(is_stale_fn)
  if #self._entries == 0 then
    return {}
  end
  local now_ms = monotonic_ms()
  local removed = {}
  local i = 1
  while i <= #self._entries do
    local entry = self._entries[i]
    if is_ui_entry_expired(entry, now_ms) then
      table.remove(self._entries, i)
      entry.timer = close_timer(entry.timer)
      record_ui_history(
        self._expired,
        self._expired_order,
        self._max_history,
        entry.key,
        entry.request_id
      )
      table.insert(removed, { entry = entry, reason = "timeout" })
    elseif is_stale_fn and is_stale_fn(entry) then
      table.remove(self._entries, i)
      entry.timer = close_timer(entry.timer)
      record_ui_history(
        self._resolved,
        self._resolved_order,
        self._max_history,
        entry.key,
        entry.request_id
      )
      table.insert(removed, { entry = entry, reason = "client_closed" })
    else
      i = i + 1
    end
  end
  return removed
end

---@param request_key any
---@param active_client table|nil
---@return table|nil, string|nil
function UiRequestQueue:lookup(request_key, active_client)
  if request_key ~= nil then
    local key_str = M.normalize_ui_request_key(request_key)
    if not key_str then
      return nil, "invalid ui request_key"
    end
    for _, entry in ipairs(self._entries) do
      if entry.key == key_str then
        return entry, nil
      end
    end
    if key_str:find(":", 1, true) == nil then
      local match = nil
      for _, entry in ipairs(self._entries) do
        if entry.request_id == key_str and entry.client == active_client then
          if match ~= nil then
            return nil, "ambiguous ui request id; pass request_key"
          end
          match = entry
        end
      end
      if match then
        return match, nil
      end
    end
    if self._expired[key_str] then
      return nil, "ui request expired: " .. key_str
    end
    if self._resolved[key_str] then
      return nil, "ui request already resolved: " .. key_str
    end
    return nil, "unknown or stale ui request: " .. key_str
  end

  if #self._entries == 0 then
    return nil, "no pending ui request"
  end
  if #self._entries > 1 then
    return nil, "multiple pending ui requests; request_key required"
  end
  return self._entries[1], nil
end

---@param entry table
---@return boolean
function UiRequestQueue:mark_resolved(entry)
  for idx, item in ipairs(self._entries) do
    if item == entry then
      table.remove(self._entries, idx)
      entry.timer = close_timer(entry.timer)
      record_ui_history(
        self._resolved,
        self._resolved_order,
        self._max_history,
        entry.key,
        entry.request_id
      )
      return true
    end
  end
  return false
end

---@param reason? string
---@param opts? { cancel_remote?: boolean, active_client?: table }
---@return { entry: table, reason: string }[]
function UiRequestQueue:clear(reason, opts)
  opts = opts or {}
  if #self._entries == 0 then
    return {}
  end
  local now_ms = monotonic_ms()
  local cleared = self._entries
  self._entries = {}
  local active_client = opts.active_client
  local removed = {}

  for _, entry in ipairs(cleared) do
    entry.timer = close_timer(entry.timer)
    local expired = is_ui_entry_expired(entry, now_ms)
    if
      opts.cancel_remote
      and not expired
      and active_client
      and entry.client == active_client
      and active_client:is_alive()
    then
      pcall(
        active_client.extension_ui_response,
        active_client,
        entry.request_id,
        { cancelled = true },
        entry.method
      )
    end
    if expired then
      record_ui_history(
        self._expired,
        self._expired_order,
        self._max_history,
        entry.key,
        entry.request_id
      )
    else
      record_ui_history(
        self._resolved,
        self._resolved_order,
        self._max_history,
        entry.key,
        entry.request_id
      )
    end
    table.insert(removed, {
      entry = entry,
      reason = expired and "timeout" or (reason or "cancelled"),
    })
  end
  return removed
end

function UiRequestQueue:dispose()
  for _, entry in ipairs(self._entries) do
    entry.timer = close_timer(entry.timer)
  end
  self._entries = {}
end

--- Create a bounded ordered `extension_ui_request` queue with expiry timers and history.
---@param opts? { max_history?: integer, on_timeout?: fun() }
---@return table
function M.new_ui_request_queue(opts)
  opts = opts or {}
  return setmetatable({
    _entries = {},
    _expired = {},
    _expired_order = {},
    _resolved = {},
    _resolved_order = {},
    _max_history = tonumber(opts.max_history) or DEFAULT_MAX_UI_HISTORY,
    _on_timeout = opts.on_timeout,
  }, UiRequestQueue)
end

---@param data any
---@return "handled"|"queued"|"started"|nil
function M.prompt_disposition(data)
  if type(data) ~= "table" then
    return nil
  end
  local disp = data.disposition
  if disp == "handled" or disp == "queued" or disp == "started" then
    return disp
  end
  return nil
end

local SettlementTracker = {}
SettlementTracker.__index = SettlementTracker

function SettlementTracker:_settle(aborted, err)
  if self.settled then
    return { settled = false }
  end
  self.settled = true
  self.active = false
  self.retrying = false
  self.awaiting_retry = false
  self.compacting = false
  self.aborted = aborted == true
  return {
    settled = true,
    aborted = self.aborted,
    error = self.aborted and nil or err,
  }
end

function SettlementTracker:mark_expects_agent_settled()
  self.expects_agent_settled = true
end

function SettlementTracker:mark_settled()
  self.settled = true
  self.active = false
  self.retrying = false
  self.awaiting_retry = false
  self.compacting = false
end

---@param ev table
---@return table
function SettlementTracker:observe(ev)
  if self.settled or type(ev) ~= "table" then
    return { settled = false }
  end
  local t = ev.type
  if t == "agent_start" then
    self.active = true
    self.awaiting_retry = false
    self.saw_agent_end = false
    return { settled = false }
  elseif t == "message_end" then
    local msg = type(ev.message) == "table" and ev.message or nil
    if msg and msg.role == "assistant" then
      if msg.stopReason == "error" then
        self.pending_error = util.non_empty(msg.errorMessage) or "assistant error"
      elseif msg.stopReason == "aborted" then
        self.aborted = true
      else
        self.pending_error = nil
      end
    end
    return { settled = false }
  elseif t == "auto_retry_start" then
    self.active = true
    self.retrying = true
    self.awaiting_retry = false
    local err_msg = util.non_empty(ev.errorMessage)
    if err_msg then
      self.pending_error = err_msg
    end
    return { settled = false }
  elseif t == "auto_retry_end" then
    self.retrying = false
    if ev.success == true then
      self.pending_error = nil
      return { settled = false }
    end
    self.awaiting_retry = false
    self.pending_error = util.non_empty(ev.finalError) or self.pending_error or "retry exhausted"
    if
      self.saw_agent_end
      and not self.expects_agent_settled
      and not self.compacting
      and self.remote_queued == 0
    then
      return self:_settle(self.aborted, self.pending_error)
    end
    return { settled = false }
  elseif t == "compaction_start" then
    self.compacting = true
    return { settled = false }
  elseif t == "compaction_end" then
    self.compacting = false
    if ev.aborted == true then
      self.aborted = true
      self.awaiting_retry = false
    elseif ev.willRetry == true then
      self.awaiting_retry = true
      self.pending_error = nil
    else
      self.awaiting_retry = false
      local err_msg = util.non_empty(ev.errorMessage)
      if err_msg then
        self.pending_error = err_msg
      end
      if
        self.saw_agent_end
        and not self.expects_agent_settled
        and not self.retrying
        and self.remote_queued == 0
      then
        return self:_settle(self.aborted, self.pending_error)
      end
    end
    return { settled = false }
  elseif t == "queue_update" then
    local st = type(ev.steering) == "table" and #ev.steering or 0
    local fu = type(ev.followUp) == "table" and #ev.followUp or 0
    self.remote_queued = st + fu
    return { settled = false }
  elseif t == "aborted" then
    self.aborted = true
    return { settled = false }
  elseif t == "error" then
    self.pending_error = util.non_empty(ev.error) or util.non_empty(ev.message) or "pi error"
    if not self.active then
      return self:_settle(self.aborted, self.pending_error)
    end
    return { settled = false }
  elseif t == "agent_end" then
    self.saw_agent_end = true
    if ev.aborted == true then
      self.aborted = true
    end
    if ev.willRetry == true then
      self.awaiting_retry = true
      return { settled = false }
    end
    if self.retrying or self.compacting or self.awaiting_retry or self.remote_queued > 0 then
      return { settled = false }
    end
    if self.expects_agent_settled then
      return { settled = false }
    end
    return self:_settle(self.aborted, self.pending_error)
  elseif t == "agent_settled" then
    self.expects_agent_settled = true
    local aborted = ev.aborted == true or self.aborted
    return self:_settle(aborted, aborted and nil or self.pending_error)
  end
  return { settled = false }
end

--- Create a pure Pi 1.10.0 session run settlement tracker.
---@param opts? { expects_agent_settled?: boolean, active?: boolean }
---@return table
function M.new_settlement_tracker(opts)
  opts = opts or {}
  return setmetatable({
    active = opts.active == true,
    settled = false,
    expects_agent_settled = opts.expects_agent_settled == true,
    retrying = false,
    awaiting_retry = false,
    compacting = false,
    remote_queued = 0,
    saw_agent_end = false,
    aborted = false,
    pending_error = nil,
  }, SettlementTracker)
end

---@param id string
---@param reply { value?: string, confirmed?: boolean, cancelled?: boolean }
---@param method? string
---@return boolean, string|nil
function Client:extension_ui_response(id, reply, method)
  if type(id) ~= "string" or id == "" then
    return false, "extension_ui_response id must be a non-empty string"
  end
  local valid, err = M.validate_ui_reply(reply, method)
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
