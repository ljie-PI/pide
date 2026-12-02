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

---@param msg string
---@param level integer
function M.notify(msg, level)
  vim.notify(msg, level, { title = "pide.nvim" })
end

return M
