--- Shared path normalization, unique tokens, Git execution, and notification helpers.
local M = {}

local uv = vim.uv

local token_seq = 0

---@return string
function M.unique_token()
  token_seq = token_seq + 1
  return string.format("%d-%d-%d", vim.fn.getpid(), uv.hrtime(), token_seq)
end

---@param path string
---@return string
function M.strip_trailing_slash(path)
  if #path > 1 and vim.endswith(path, "/") then
    return path:sub(1, -2)
  end
  return path
end

---@param path string
---@return string
function M.expand_path(path)
  return M.strip_trailing_slash(vim.fn.fnamemodify(path, ":p"))
end

---@param path string
---@return string
function M.normalize_path(path)
  local expanded = M.expand_path(path)
  return uv.fs_realpath(expanded) or expanded
end

---@param base string
---@param raw_path string
---@return string|nil
function M.resolve_path(base, raw_path)
  local trimmed = vim.trim(raw_path or "")
  if trimmed == "" then
    return nil
  end
  local joined = vim.startswith(trimmed, "/") and trimmed or (base .. "/" .. trimmed)
  return M.normalize_path(joined)
end

---@param real_path string
---@param real_root string
---@return boolean
function M.is_normalized_path_within(real_path, real_root)
  if real_root == "/" then
    return vim.startswith(real_path, "/")
  end
  return real_path == real_root or vim.startswith(real_path, real_root .. "/")
end

---@param path string
---@param root string
---@return boolean
function M.is_path_within(path, root)
  return M.is_normalized_path_within(M.normalize_path(path), M.normalize_path(root))
end

---@param cwd string
---@param args string[]
---@return string|nil, string|nil
function M.run_git(cwd, args)
  local cmd = { "git", "-C", cwd }
  for _, arg in ipairs(args) do
    table.insert(cmd, arg)
  end
  local res = vim.system(cmd, { text = true }):wait()
  if res.code ~= 0 then
    return nil, vim.trim(res.stderr or res.stdout or "git command failed")
  end
  return res.stdout or "", nil
end

---@param text any
---@return string
function M.escape_statusline(text)
  return (tostring(text or ""):gsub("%%", "%%%%"))
end

---@param win integer
---@param saved_fold? { foldmethod: string, foldenable: boolean }
function M.clear_panel_window_opts(win, saved_fold)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  vim.wo[win].winfixbuf = false
  vim.wo[win].winfixheight = false
  vim.wo[win].winfixwidth = false
  vim.wo[win].winbar = ""
  local fm, fe = vim.go.foldmethod, vim.go.foldenable
  if saved_fold then
    fm, fe = saved_fold.foldmethod, saved_fold.foldenable
  end
  vim.api.nvim_set_option_value("foldmethod", fm, { scope = "local", win = win })
  vim.api.nvim_set_option_value("foldenable", fe, { scope = "local", win = win })
end

---@param text string|nil
---@param max_width integer
---@return string
function M.truncate_display_width(text, max_width)
  local collapsed = vim.trim((text or ""):gsub("[\r\n\t]+", " "):gsub("%s+", " "))
  if collapsed == "" or not max_width or max_width <= 0 then
    return ""
  end
  if vim.fn.strdisplaywidth(collapsed) <= max_width then
    return collapsed
  end
  if max_width <= 3 then
    return string.rep(".", max_width)
  end
  local budget = max_width - 3
  local total_chars = vim.fn.strchars(collapsed)
  local lo, hi = 0, total_chars
  while lo < hi do
    local mid = math.ceil((lo + hi) / 2)
    if vim.fn.strdisplaywidth(vim.fn.strcharpart(collapsed, 0, mid)) <= budget then
      lo = mid
    else
      hi = mid - 1
    end
  end
  return vim.trim(vim.fn.strcharpart(collapsed, 0, lo)) .. "..."
end

---@param text string|nil
---@return string[]
function M.split_lines(text)
  if not text or text == "" then
    return {}
  end
  return vim.split(tostring(text):gsub("\r\n", "\n"), "\n", { plain = true })
end

---@param msg string
---@param level integer
function M.notify(msg, level)
  vim.notify(msg, level, { title = "pide.nvim" })
end

return M
