--- Bounded per-task log files under `<workspace>/.pide/background/<task_id>.log`.
local config = require("pide.config")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local uv = vim.uv

M.LOG_DIR_REL = ".pide/background"
local LOG_FILE_MODE = tonumber("644", 8)

local function is_positive_int(v)
  return type(v) == "number" and v >= 1 and math.floor(v) == v and v ~= math.huge
end

local function is_non_negative_int(v)
  return type(v) == "number" and v >= 0 and math.floor(v) == v and v ~= math.huge
end

local function default_cap()
  local bg = config.get().background
  return (type(bg) == "table" and is_positive_int(bg.log_cap_bytes)) and bg.log_cap_bytes or 1048576
end

local function read_range(fd, offset, length)
  if length <= 0 then
    return "", nil
  end
  local chunks = {}
  local pos = offset
  local remaining = length
  while remaining > 0 do
    local chunk, read_err = uv.fs_read(fd, remaining, pos)
    if not chunk then
      return nil, tostring(read_err)
    end
    if chunk == "" then
      break
    end
    table.insert(chunks, chunk)
    pos = pos + #chunk
    remaining = remaining - #chunk
  end
  return table.concat(chunks), nil
end

local function write_all(fd, data, offset)
  local pos = offset
  local idx = 1
  local len = #data
  while idx <= len do
    local written, write_err = uv.fs_write(fd, data:sub(idx), pos)
    if not written then
      return false, tostring(write_err)
    end
    pos = pos + written
    idx = idx + written
  end
  return true, nil
end

---@param task_id string
---@return string
function M.rel_path(task_id)
  return string.format("%s/%s.log", M.LOG_DIR_REL, tostring(task_id))
end

---@param ws_root string
---@param rel_path string|nil
---@return string|nil
function M.abs_path(ws_root, rel_path)
  return util.resolve_path(ws_root, rel_path)
end

---@param ws table
---@param task_id string
---@return string|nil rel_path, string|nil abs_path, string|nil err
function M.ensure_log_file(ws, task_id)
  if workspace.is_read_only(ws) then
    return nil, nil, "read_only"
  end
  local rel = M.rel_path(task_id)
  local abs = M.abs_path(ws.root, rel)
  local dir = vim.fn.fnamemodify(abs, ":h")
  if vim.fn.mkdir(dir, "p") ~= 1 and vim.fn.isdirectory(dir) ~= 1 then
    return nil, nil, "failed to create background log directory: " .. dir
  end
  local fd, open_err = uv.fs_open(abs, "a", LOG_FILE_MODE)
  if not fd then
    return nil, nil, string.format("failed to initialize log file %s: %s", abs, tostring(open_err))
  end
  uv.fs_close(fd)
  return rel, abs, nil
end

---Enforce the on-disk byte cap via in-place tail truncation so an actively
---appending (`O_APPEND`) child process never loses its file descriptor.
---@param abs_path string|nil
---@param cap_bytes? integer
---@return boolean truncated, integer size, string|nil err
function M.enforce_cap(abs_path, cap_bytes)
  if not abs_path then
    return false, 0, nil
  end
  local cap = is_positive_int(cap_bytes) and cap_bytes or default_cap()
  local st = uv.fs_stat(abs_path)
  if not st then
    return false, 0, nil
  end
  if st.size <= cap then
    return false, st.size, nil
  end

  local fd, open_err = uv.fs_open(abs_path, "r+", LOG_FILE_MODE)
  if not fd then
    return false, st.size, tostring(open_err)
  end

  local fst = uv.fs_fstat(fd)
  local current_size = fst and fst.size or st.size
  if current_size <= cap then
    uv.fs_close(fd)
    return false, current_size, nil
  end

  local tail, read_err = read_range(fd, current_size - cap, cap)
  if not tail then
    uv.fs_close(fd)
    return false, current_size, read_err
  end

  local ok_w, write_err = write_all(fd, tail, 0)
  if not ok_w then
    uv.fs_close(fd)
    return false, current_size, write_err
  end

  local ok_t, trunc_err = uv.fs_ftruncate(fd, #tail)
  uv.fs_close(fd)
  if not ok_t then
    return false, current_size, tostring(trunc_err)
  end
  return true, #tail, nil
end

local function slice_tail_lines(text, tail_lines)
  if text == "" then
    return "", false
  end
  local had_trailing_nl = vim.endswith(text, "\n")
  local body = had_trailing_nl and text:sub(1, -2) or text
  local lines = vim.split(body:gsub("\r\n", "\n"), "\n", { plain = true })
  if #lines <= tail_lines then
    return text, false
  end
  local sliced = vim.list_slice(lines, #lines - tail_lines + 1, #lines)
  local joined = table.concat(sliced, "\n")
  return had_trailing_nl and (joined .. "\n") or joined, true
end

---@class PideLogReadResult
---@field text string
---@field offset integer
---@field next_offset integer
---@field size integer
---@field truncated boolean

---@param abs_path string
---@param opts? { offset?: integer, max_bytes?: integer, tail_lines?: integer }
---@param cap_bytes? integer
---@return PideLogReadResult|nil, string|nil
function M.read_output(abs_path, opts, cap_bytes)
  opts = opts or {}
  local cap = is_positive_int(cap_bytes) and cap_bytes or default_cap()

  if opts.offset ~= nil and not is_non_negative_int(opts.offset) then
    return nil, "offset must be a non-negative integer"
  end
  if opts.max_bytes ~= nil and not is_non_negative_int(opts.max_bytes) then
    return nil, "max_bytes must be a non-negative integer"
  end
  if opts.tail_lines ~= nil and not is_positive_int(opts.tail_lines) then
    return nil, "tail_lines must be a positive integer"
  end

  local max_bytes = opts.max_bytes ~= nil and math.min(opts.max_bytes, cap) or cap
  local st = abs_path and uv.fs_stat(abs_path) or nil
  if not st or st.size == 0 then
    local start_off = opts.offset or 0
    return {
      text = "",
      offset = start_off,
      next_offset = start_off,
      size = 0,
      truncated = false,
    },
      nil
  end

  local size = st.size
  local start_offset
  local read_len
  local truncated
  if opts.offset ~= nil then
    start_offset = opts.offset
    if start_offset >= size then
      return {
        text = "",
        offset = start_offset,
        next_offset = start_offset,
        size = size,
        truncated = false,
      },
        nil
    end
    read_len = math.min(max_bytes, size - start_offset)
    truncated = (start_offset + read_len) < size
  else
    read_len = math.min(max_bytes, size)
    start_offset = math.max(0, size - read_len)
    truncated = start_offset > 0
  end

  local fd, open_err = uv.fs_open(abs_path, "r", 0)
  if not fd then
    return nil, string.format("failed to open log file %s: %s", abs_path, tostring(open_err))
  end
  local text, read_err = read_range(fd, start_offset, read_len)
  uv.fs_close(fd)
  if not text then
    return nil, read_err
  end

  local next_offset = start_offset + #text
  if opts.tail_lines ~= nil then
    local sliced, line_truncated = slice_tail_lines(text, opts.tail_lines)
    text = sliced
    truncated = truncated or line_truncated
  end

  return {
    text = text,
    offset = start_offset,
    next_offset = next_offset,
    size = size,
    truncated = truncated,
  },
    nil
end

---@param abs_path string
---@param max_bytes? integer
---@param max_lines? integer
---@return string|nil
function M.summarize_tail(abs_path, max_bytes, max_lines)
  local res = M.read_output(abs_path, {
    max_bytes = max_bytes or 512,
    tail_lines = max_lines or 8,
  }, max_bytes or 512)
  if not res or res.text == "" then
    return nil
  end
  local trimmed = vim.trim(res.text)
  return trimmed ~= "" and trimmed or nil
end

return M
