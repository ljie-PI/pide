--- File:line citation extraction and dirty-window-safe navigation from Thread transcripts.
local workspace = require("pide.workspace")

local M = {}

local function resolve_candidate_path(raw_path, base_dir)
  if raw_path:sub(1, 1) == "/" then
    return raw_path
  end
  local root = base_dir or vim.fn.getcwd()
  return root .. "/" .. raw_path
end

---@param line string|nil
---@param col? integer 0-based cursor column
---@param base_dir? string
---@return string|nil path, integer|nil lnum, integer|nil target_col
function M.extract(line, col, base_dir)
  if type(line) ~= "string" or line == "" then
    return nil, nil, nil
  end

  local matches = workspace.extract_citations(line, base_dir)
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
---@return PideCitationMatch[]
function M.extract_all(text, base_dir)
  return workspace.extract_citations(text, base_dir)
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
  local opened, err = workspace.open_file_safely(full, lnum)
  if not opened then
    return false, tostring(err)
  end
  if target_col and target_col >= 1 and vim.api.nvim_win_is_valid(opened.win) then
    pcall(vim.api.nvim_win_set_cursor, opened.win, { lnum, math.max(0, target_col - 1) })
  end
  return true, nil
end

return M
