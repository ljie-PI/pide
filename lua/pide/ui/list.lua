--- Shared list view primitives: sparse-row cursor navigation, free cursor
--- movement, index selection, read-only rendering with cursor clamping, and
--- optional range highlight.
local util = require("pide.util")

local M = {}

---@param map table
---@return integer[] # numeric keys sorted ascending
function M.sorted_keys(map)
  local rows = {}
  for r in pairs(map) do
    rows[#rows + 1] = r
  end
  table.sort(rows)
  return rows
end

-- Moves the window cursor across a sparse row map: a cursor sitting between
-- rows jumps to the next/previous row, otherwise it wraps around the list.
---@param win integer
---@param rows integer[] # sorted row numbers
---@param delta integer
function M.move_cursor(win, rows, delta)
  if #rows == 0 then
    return
  end
  local cur = vim.api.nvim_win_get_cursor(win)[1]
  local idx = 1
  for i, r in ipairs(rows) do
    if r == cur then
      idx = i
      break
    elseif r > cur then
      vim.api.nvim_win_set_cursor(win, { delta > 0 and r or rows[math.max(1, i - 1)], 0 })
      return
    end
  end
  local next_idx = ((idx - 1 + delta) % #rows) + 1
  vim.api.nvim_win_set_cursor(win, { rows[next_idx], 0 })
end

---@param win integer
---@param buf integer
---@param delta integer
function M.move_cursor_line(win, buf, delta)
  local count = vim.api.nvim_buf_line_count(buf)
  local cur = vim.api.nvim_win_get_cursor(win)[1]
  local next_row = math.max(1, math.min(count, cur + delta))
  vim.api.nvim_win_set_cursor(win, { next_row, 0 })
end

-- Index selection clamps into [1, count]; callers handle the empty-list case.
---@param count integer
---@param current integer
---@param delta integer
---@return integer
function M.clamp_index(count, current, delta)
  return math.max(1, math.min(count, (current > 0 and current or 1) + delta))
end

---@param buf integer
---@param win integer|nil
---@param lines string[]
---@param rows? table<integer, any>
---@return boolean written
function M.render_readonly(buf, win, lines, rows)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  local valid_win = win ~= nil
    and vim.api.nvim_win_is_valid(win)
    and vim.api.nvim_win_get_buf(win) == buf
  local prev_row = valid_win and vim.api.nvim_win_get_cursor(win)[1] or nil
  util.write_readonly_lines(buf, lines)
  if not valid_win then
    return true
  end

  local line_count = math.max(1, #lines)
  local target_row = math.max(1, math.min(line_count, prev_row or 1))
  if type(rows) == "table" and not rows[target_row] then
    local sorted = M.sorted_keys(rows)
    if #sorted > 0 then
      local clamped = sorted[#sorted]
      for _, r in ipairs(sorted) do
        if r >= target_row then
          clamped = r
          break
        end
      end
      target_row = math.max(1, math.min(line_count, clamped))
    end
  end
  pcall(vim.api.nvim_win_set_cursor, win, { target_row, 0 })
  return true
end

---@param buf integer
---@param ns integer
---@param start_row integer # 1-based, inclusive
---@param end_row integer # 1-based, inclusive
---@param hl_group string
function M.highlight_range(buf, ns, start_row, end_row, hl_group)
  for row = start_row, end_row do
    vim.api.nvim_buf_set_extmark(buf, ns, row - 1, 0, {
      line_hl_group = hl_group,
      priority = 60,
    })
  end
end

return M
