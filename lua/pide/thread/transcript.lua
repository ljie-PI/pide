--- Pi `get_entries` transcript parsing and `(session_file, entry_id)` deduplication.
local subagents = require("pide.subagents")

local M = {}

local function entry_key(session_file, entry_id)
  return string.format("%s\0%s", session_file or "", tostring(entry_id))
end

local function extract_image_summary(block)
  local mime = type(block.mimeType) == "string" and block.mimeType ~= "" and block.mimeType
    or (type(block.mime_type) == "string" and block.mime_type ~= "" and block.mime_type)
    or "image/unknown"
  local name = type(block.name) == "string" and block.name ~= "" and block.name or nil
  return {
    mime_type = mime,
    name = name,
  }
end

---@param content any
---@return string, string|nil, table[], table[]
function M.parse_content(content)
  if type(content) == "string" then
    return content, nil, {}, {}
  end
  if type(content) ~= "table" then
    return "", nil, {}, {}
  end
  local text_parts = {}
  local thinking_parts = {}
  local tool_calls = {}
  local images = {}
  for _, block in ipairs(content) do
    if type(block) == "table" then
      if block.type == "thinking" and type(block.thinking) == "string" then
        table.insert(thinking_parts, block.thinking)
      elseif block.type == "toolCall" then
        table.insert(tool_calls, {
          id = block.id,
          name = block.name,
          arguments = block.arguments,
          external_delegation = subagents.is_external_delegation_tool(block.name) or nil,
        })
      elseif block.type == "image" then
        table.insert(images, extract_image_summary(block))
      elseif type(block.text) == "string" then
        table.insert(text_parts, block.text)
      end
    elseif type(block) == "string" then
      table.insert(text_parts, block)
    end
  end
  local thinking = #thinking_parts > 0 and table.concat(thinking_parts, "\n") or nil
  return table.concat(text_parts, "\n"), thinking, tool_calls, images
end

---@param content any
---@return string
function M.extract_text(content)
  local text = M.parse_content(content)
  return text
end

---@param entry table
---@param session_file string|nil
---@return table|nil
function M.normalize_entry_message(entry, session_file)
  if type(entry) ~= "table" or entry.type ~= "message" or type(entry.message) ~= "table" then
    return nil
  end
  local raw = entry.message
  local role = raw.role
  if role == "bashExecution" then
    -- Pi bashExecution entries carry command/output/exitCode rather than content blocks.
    local cmd = type(raw.command) == "string" and raw.command or ""
    local output = type(raw.output) == "string" and raw.output or M.extract_text(raw.content)
    local text = cmd ~= "" and string.format("$ %s\n%s", cmd, output) or output
    return {
      role = "bashExecution",
      command = cmd,
      output = output,
      exit_code = raw.exitCode,
      text = text,
      details = type(raw.details) == "table" and raw.details or nil,
      ts = entry.timestamp,
      entry_id = entry.id,
      session_file = session_file,
    }
  end
  if role == "toolResult" then
    local text, _, _, images = M.parse_content(raw.content)
    return {
      role = "toolResult",
      tool_call_id = raw.toolCallId,
      tool_name = raw.toolName,
      external_delegation = subagents.is_external_delegation_tool(raw.toolName) or nil,
      is_error = raw.isError == true,
      text = text,
      images = #images > 0 and images or nil,
      details = type(raw.details) == "table" and raw.details or nil,
      ts = entry.timestamp,
      entry_id = entry.id,
      session_file = session_file,
    }
  end
  if role == "user" or role == "assistant" then
    local text, thinking, tool_calls, images = M.parse_content(raw.content)
    return {
      role = role,
      text = text,
      thinking = thinking,
      tool_calls = #tool_calls > 0 and tool_calls or nil,
      images = #images > 0 and images or nil,
      stop_reason = raw.stopReason,
      ts = entry.timestamp,
      usage = raw.usage,
      entry_id = entry.id,
      session_file = session_file,
    }
  end
  return nil
end

---@param seen table<string, boolean>
---@param messages table[]
---@param fallback_session_file string|nil
function M.seed_seen(seen, messages, fallback_session_file)
  for _, msg in ipairs(messages or {}) do
    if type(msg) == "table" and msg.entry_id then
      seen[entry_key(msg.session_file or fallback_session_file, msg.entry_id)] = true
    end
  end
end

---@param th table
---@param seen table<string, boolean>
---@param messages table[]
function M.load_fallback_messages(th, seen, messages)
  th.messages = messages and vim.deepcopy(messages) or {}
  M.seed_seen(seen, th.messages, th.session_file)
end

---@param th table
---@param seen table<string, boolean>
---@param entries table[]
---@param leaf_id string|nil
---@return integer added
function M.apply_entries(th, seen, entries, leaf_id)
  local added = 0
  for _, entry in ipairs(entries or {}) do
    local msg = M.normalize_entry_message(entry, th.session_file)
    if msg then
      local key = msg.entry_id and entry_key(th.session_file, msg.entry_id) or nil
      if not key or not seen[key] then
        if key then
          seen[key] = true
        end
        table.insert(th.messages, msg)
        added = added + 1
      end
    end
  end
  if leaf_id then
    th.leaf_entry_id = leaf_id
  elseif entries and #entries > 0 and entries[#entries].id then
    th.leaf_entry_id = entries[#entries].id
  end
  return added
end

---@param th table
---@param seen table<string, boolean>
---@param client table
---@param opts? { full?: boolean, timeout_ms?: integer }
---@return boolean, string|nil, table|nil
function M.reconcile_client(th, seen, client, opts)
  opts = opts or {}
  local since = nil
  if not opts.full then
    since = th.leaf_entry_id
  end
  local data, err = client:call_sync("get_entries", opts.timeout_ms or 5000, since)
  if not data then
    return false, err, nil
  end
  M.apply_entries(th, seen, data.entries, data.leafId)
  return true, nil, data
end

---@param th table
---@return boolean
function M.has_hanging_user_turn(th)
  local last = th.messages[#th.messages]
  return last ~= nil and last.role == "user"
end

return M
