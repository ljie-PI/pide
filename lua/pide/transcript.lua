--- Pi `get_entries` transcript parsing and `(session_file, entry_id)` deduplication (ADR-0001).
local M = {}

local function entry_key(session_file, entry_id)
  return string.format("%s\0%s", session_file or "", tostring(entry_id))
end

---@param content any
---@return string
function M.extract_text(content)
  if type(content) == "string" then
    return content
  end
  if type(content) ~= "table" then
    return ""
  end
  local parts = {}
  for _, block in ipairs(content) do
    if type(block) == "table" and type(block.text) == "string" then
      table.insert(parts, block.text)
    elseif type(block) == "string" then
      table.insert(parts, block)
    end
  end
  return table.concat(parts, "\n")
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
---@param entries table[]
---@param leaf_id string|nil
---@return integer added
function M.apply_entries(th, seen, entries, leaf_id)
  local added = 0
  for _, entry in ipairs(entries or {}) do
    if type(entry) == "table" and entry.type == "message" and type(entry.message) == "table" then
      local role = entry.message.role
      if role == "user" or role == "assistant" or role == "bashExecution" then
        local key = entry.id and entry_key(th.session_file, entry.id) or nil
        if not key or not seen[key] then
          if key then
            seen[key] = true
          end
          table.insert(th.messages, {
            role = role,
            text = M.extract_text(entry.message.content),
            ts = entry.timestamp,
            usage = entry.message.usage,
            entry_id = entry.id,
            session_file = th.session_file,
          })
          added = added + 1
        end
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
---@return boolean, string|nil
function M.reconcile_client(th, seen, client, opts)
  opts = opts or {}
  local since = nil
  if not opts.full then
    since = th.leaf_entry_id
  end
  local data, err = client:call_sync("get_entries", opts.timeout_ms or 5000, since)
  if not data then
    return false, err
  end
  M.apply_entries(th, seen, data.entries, data.leafId)
  return true, nil
end

---@param th table
---@return boolean
function M.has_hanging_user_turn(th)
  local last = th.messages[#th.messages]
  return last ~= nil and last.role == "user"
end

return M
