--- File:line citation extraction and dirty-window-safe navigation from Thread transcripts.
local buffer_guard = require("pide.buffer_guard")

local M = {}

local uv = vim.uv

local function resolve_candidate_path(raw_path, base_dir)
  if raw_path:sub(1, 1) == "/" then
    return raw_path
  end
  local root = base_dir or vim.fn.getcwd()
  return root .. "/" .. raw_path
end

local function is_file_candidate(raw_path, base_dir)
  if raw_path == "" or raw_path:find("://", 1, true) then
    return false
  end
  if raw_path:find("/", 1, true) or raw_path:find(".", 1, true) then
    return true
  end
  -- Accept extensionless root filenames (e.g. Makefile:10, Dockerfile:4) when present on disk.
  local stat = uv.fs_stat(resolve_candidate_path(raw_path, base_dir))
  return stat ~= nil and stat.type == "file"
end

local function scan_line(line, base_dir)
  local matches = {}
  local pos = 1
  while pos <= #line do
    local s, e, path, lnum_s, col_s = line:find("([%w%._/%-]+):(%d+):?(%d*)", pos)
    if not s then
      break
    end
    local next_two = line:sub(e + 1, e + 2)
    local prev_char = s > 1 and line:sub(s - 1, s - 1) or ""
    if next_two ~= "//" and prev_char ~= ":" and is_file_candidate(path, base_dir) then
      local lnum = tonumber(lnum_s)
      if lnum and lnum >= 1 then
        local target_col = col_s ~= "" and tonumber(col_s) or nil
        table.insert(matches, {
          s = s,
          e = e,
          path = path,
          lnum = lnum,
          col = target_col,
          label = target_col and string.format("%s:%d:%d", path, lnum, target_col)
            or string.format("%s:%d", path, lnum),
        })
      end
    end
    pos = e + 1
  end
  return matches
end

---@param line string|nil
---@param col? integer 0-based cursor column
---@param base_dir? string
---@return string|nil path, integer|nil lnum, integer|nil target_col
function M.extract(line, col, base_dir)
  if type(line) ~= "string" or line == "" then
    return nil, nil, nil
  end

  local matches = scan_line(line, base_dir)
  if #matches == 0 then
    return nil, nil, nil
  end
  if type(col) == "number" then
    local col1 = col + 1
    for _, m in ipairs(matches) do
      if col1 >= m.s and col1 <= m.e then
        return m.path, m.lnum, m.col
      end
    end
  end
  return matches[1].path, matches[1].lnum, matches[1].col
end

---@param text string|nil
---@param base_dir? string
---@return { path: string, lnum: integer, col: integer|nil, label: string }[]
function M.extract_all(text, base_dir)
  if type(text) ~= "string" or text == "" then
    return {}
  end
  local out = {}
  for _, line in ipairs(vim.split(text:gsub("\r\n", "\n"), "\n", { plain = true })) do
    for _, m in ipairs(scan_line(line, base_dir)) do
      table.insert(out, {
        path = m.path,
        lnum = m.lnum,
        col = m.col,
        label = m.label,
      })
    end
  end
  return out
end

---@param opts? { base_dir?: string, before_jump?: fun() }
---@return boolean, string|nil
function M.jump_under_cursor(opts)
  opts = opts or {}
  local line = vim.api.nvim_get_current_line()
  local cursor = vim.api.nvim_win_get_cursor(0)
  local raw_path, lnum, target_col = M.extract(line, cursor[2], opts.base_dir)
  if not raw_path then
    return false, "no file:line citation under cursor"
  end

  if type(opts.before_jump) == "function" then
    pcall(opts.before_jump)
  end

  local full = resolve_candidate_path(raw_path, opts.base_dir)
  if vim.fn.filereadable(full) == 0 then
    return false, "cited file not found: " .. raw_path
  end
  local opened, err = buffer_guard.open_file_safely(full, lnum)
  if not opened then
    return false, tostring(err)
  end
  if target_col and target_col >= 1 and vim.api.nvim_win_is_valid(opened.win) then
    pcall(vim.api.nvim_win_set_cursor, opened.win, { lnum, math.max(0, target_col - 1) })
  end
  return true, nil
end

return M
