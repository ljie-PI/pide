--- System-queue envelope folding, delivery confirmation, and crash reconciliation.
local transcript = require("pide.thread.transcript")
local util = require("pide.util")

local M = {}

local ENVELOPE_HEADER_PATTERN =
  '^<pide%-system%-updates version="1">\npide%-system%-keys: ([^\n]+)\n'

local function is_deliverable_system_item(item)
  return type(item) == "table"
    and item.delivered == false
    and type(item.dedupe_key) == "string"
    and item.dedupe_key ~= ""
end

local function to_id_set(excluded)
  local set = {}
  if type(excluded) ~= "table" then
    return set
  end
  for k, v in pairs(excluded) do
    if type(k) == "number" and type(v) == "string" and v ~= "" then
      set[v] = true
    elseif type(k) == "string" and k ~= "" and v == true then
      set[k] = true
    end
  end
  return set
end

local function escape_envelope_text(text)
  return (tostring(text or ""):gsub("</pide%-system%-updates>", "<\\/pide-system-updates>"))
end

-- Gregorian days since 1970-01-01 (Howard Hinnant civil-to-days), TZ-independent.
local function days_from_civil(y, m, d)
  if m <= 2 then
    y = y - 1
  end
  local era = math.floor(y / 400)
  local yoe = y - era * 400
  local mp = m + (m > 2 and -3 or 9)
  local doy = math.floor((153 * mp + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  return era * 146097 + doe - 719468
end

local function parse_iso8601(str)
  if type(str) ~= "string" then
    return nil
  end
  local y, mo, d, h, mi, s, rest =
    str:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[Tt ](%d%d):(%d%d):(%d%d)(.*)$")
  if not y then
    return nil
  end
  y, mo, d = tonumber(y), tonumber(mo), tonumber(d)
  h, mi, s = tonumber(h), tonumber(mi), tonumber(s)
  if mo < 1 or mo > 12 or d < 1 or d > 31 or h > 23 or mi > 59 or s > 60 then
    return nil
  end
  rest = rest:gsub("^%.%d+", "")
  local offset_sec = 0
  if rest ~= "" and rest ~= "Z" and rest ~= "z" then
    local sign, tzh, tzm = rest:match("^([+-])(%d%d):?(%d%d)$")
    if not sign then
      return nil
    end
    local tz_h, tz_m = tonumber(tzh), tonumber(tzm)
    if tz_h > 23 or tz_m > 59 then
      return nil
    end
    offset_sec = (tz_h * 3600 + tz_m * 60) * (sign == "+" and 1 or -1)
  end
  return days_from_civil(y, mo, d) * 86400 + h * 3600 + mi * 60 + s - offset_sec
end

local function normalize_unix_seconds(val)
  if type(val) ~= "number" or val ~= val or val == math.huge or val == -math.huge or val < 0 then
    return nil
  end
  if val >= 1e11 then
    return math.floor(val / 1000)
  end
  return math.floor(val)
end

local function parse_timestamp_value(val)
  if type(val) == "string" then
    return parse_iso8601(val) or normalize_unix_seconds(tonumber(val))
  end
  return normalize_unix_seconds(val)
end

local function resolve_entry_timestamp(entry)
  local ts = parse_timestamp_value(entry.timestamp)
  if ts ~= nil then
    return ts
  end
  if type(entry.message) == "table" then
    ts = parse_timestamp_value(entry.message.timestamp)
    if ts ~= nil then
      return ts
    end
  end
  return os.time()
end

local function read_jsonl_entries(session_file)
  if type(session_file) ~= "string" or session_file == "" then
    return {}
  end
  if vim.fn.filereadable(session_file) ~= 1 then
    return {}
  end
  local ok_read, lines = pcall(vim.fn.readfile, session_file)
  if not ok_read or type(lines) ~= "table" then
    return {}
  end
  local entries = {}
  for _, line in ipairs(lines) do
    if type(line) == "string" and line ~= "" then
      local ok_dec, obj = pcall(vim.json.decode, line)
      if ok_dec and type(obj) == "table" then
        table.insert(entries, obj)
      end
    end
  end
  return entries
end

---@param text any
---@return boolean
function M.is_slash_command(text)
  return type(text) == "string" and text:match("^/") ~= nil
end

---@param th table
---@return boolean
function M.has_undelivered(th)
  local list = type(th) == "table" and type(th.queue) == "table" and th.queue.system or nil
  if type(list) ~= "table" then
    return false
  end
  for _, item in ipairs(list) do
    if is_deliverable_system_item(item) then
      return true
    end
  end
  return false
end

---@param th table
---@param excluded_ids? string[]|table<string, boolean>
---@return boolean
function M.has_unmounted_pending(th, excluded_ids)
  local list = type(th) == "table" and type(th.queue) == "table" and th.queue.system or nil
  if type(list) ~= "table" then
    return false
  end
  local excluded = to_id_set(excluded_ids)
  for _, item in ipairs(list) do
    if is_deliverable_system_item(item) and not excluded[item.id] then
      return true
    end
  end
  return false
end

---@param items table[]
---@return string
function M.format_envelope(items)
  local keys = {}
  for _, item in ipairs(items) do
    if type(item.dedupe_key) == "string" and item.dedupe_key ~= "" then
      table.insert(keys, item.dedupe_key)
    end
  end
  local lines = {
    '<pide-system-updates version="1">',
    "pide-system-keys: " .. vim.json.encode(keys),
  }
  for _, item in ipairs(items) do
    local src = type(item.source) == "table" and item.source or {}
    local domain = util.non_empty(src.domain) or "thread"
    local source_id = util.non_empty(src.run_id)
      or util.non_empty(src.task_id)
      or util.non_empty(src.thread_id)
      or "-"
    local kind = util.non_empty(item.kind) or "notice"
    local header
    if item.partial ~= nil then
      header = string.format(
        "[%s | %s:%s | id=%s | partial=%s]",
        kind,
        domain,
        source_id,
        tostring(item.id or ""),
        tostring(item.partial == true)
      )
    else
      header =
        string.format("[%s | %s:%s | id=%s]", kind, domain, source_id, tostring(item.id or ""))
    end
    table.insert(lines, header)
    table.insert(lines, escape_envelope_text(item.text))
    if type(item.evidence) == "table" and #item.evidence > 0 then
      table.insert(lines, "Evidence:")
      for _, ev_path in ipairs(item.evidence) do
        table.insert(lines, "- " .. escape_envelope_text(ev_path))
      end
    end
  end
  table.insert(lines, "</pide-system-updates>")
  return table.concat(lines, "\n")
end

---@param th table
---@param user_text string
---@param body_text string
---@param excluded_ids? string[]|table<string, boolean>
---@return string wire_text, string[]|nil folded_ids
function M.fold_message(th, user_text, body_text, excluded_ids)
  local body = type(body_text) == "string" and body_text or ""
  if M.is_slash_command(user_text) then
    return body, nil
  end
  local list = type(th) == "table" and type(th.queue) == "table" and th.queue.system or nil
  if type(list) ~= "table" or #list == 0 then
    return body, nil
  end
  local excluded = to_id_set(excluded_ids)
  local pending = {}
  local folded_ids = {}
  for _, item in ipairs(list) do
    if is_deliverable_system_item(item) and not excluded[item.id] then
      table.insert(pending, item)
      table.insert(folded_ids, item.id)
    end
  end
  if #pending == 0 then
    return body, nil
  end
  return M.format_envelope(pending) .. "\n\n" .. body, folded_ids
end

---@param th table
---@param folded_ids string[]|nil
---@param delivered_at? integer
---@return integer confirmed_count
function M.confirm_delivered(th, folded_ids, delivered_at)
  local list = type(th) == "table" and type(th.queue) == "table" and th.queue.system or nil
  if type(list) ~= "table" or type(folded_ids) ~= "table" or #folded_ids == 0 then
    return 0
  end
  local wanted = to_id_set(folded_ids)
  local ts = type(delivered_at) == "number" and math.floor(delivered_at) or os.time()
  local count = 0
  for _, item in ipairs(list) do
    if is_deliverable_system_item(item) and wanted[item.id] then
      item.delivered = true
      item.delivered_at = ts
      count = count + 1
    end
  end
  return count
end

---@param text any
---@return string[]|nil
function M.parse_envelope_keys(text)
  if type(text) ~= "string" then
    return nil
  end
  local raw_keys = text:match(ENVELOPE_HEADER_PATTERN)
  if not raw_keys then
    return nil
  end
  local ok, decoded = pcall(vim.json.decode, raw_keys)
  if not ok or type(decoded) ~= "table" then
    return nil
  end
  local out = {}
  for _, key in ipairs(decoded) do
    if type(key) == "string" and key ~= "" then
      table.insert(out, key)
    end
  end
  return #out > 0 and out or nil
end

---@param th table
---@param entries_or_session_file table[]|string|nil
---@return integer reconciled_count
function M.reconcile_delivered(th, entries_or_session_file)
  if not M.has_undelivered(th) then
    return 0
  end
  local entries
  if type(entries_or_session_file) == "table" then
    entries = entries_or_session_file
  elseif type(entries_or_session_file) == "string" then
    entries = read_jsonl_entries(entries_or_session_file)
  elseif type(th.session_file) == "string" then
    entries = read_jsonl_entries(th.session_file)
  else
    return 0
  end

  local committed = {}
  for _, entry in ipairs(entries) do
    if
      type(entry) == "table"
      and entry.type == "message"
      and type(entry.message) == "table"
      and entry.message.role == "user"
    then
      local text = transcript.extract_text(entry.message.content)
      local keys = M.parse_envelope_keys(text)
      if keys then
        local ts = resolve_entry_timestamp(entry)
        for _, key in ipairs(keys) do
          if committed[key] == nil then
            committed[key] = ts
          end
        end
      end
    end
  end

  if next(committed) == nil then
    return 0
  end

  local count = 0
  for _, item in ipairs(th.queue.system) do
    if is_deliverable_system_item(item) and committed[item.dedupe_key] ~= nil then
      item.delivered = true
      item.delivered_at = committed[item.dedupe_key]
      count = count + 1
    end
  end
  return count
end

return M
