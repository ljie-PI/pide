--- Shared path normalization, file I/O, Git execution, and notification helpers.
local M = {}

local uv = vim.uv

M.FILE_MODE_PRIVATE = tonumber("600", 8)

local token_seq = 0

---@return string
function M.unique_token()
  token_seq = token_seq + 1
  return string.format("%d-%d-%d", vim.fn.getpid(), uv.hrtime(), token_seq)
end

---@param dir string
function M.fsync_dir(dir)
  local fd = uv.fs_open(dir, "r", 0)
  if not fd then
    return
  end
  pcall(uv.fs_fsync, fd)
  uv.fs_close(fd)
end

---@param path string
---@return string
function M.normalize_path(path)
  local expanded = vim.fn.fnamemodify(path, ":p")
  if #expanded > 1 and vim.endswith(expanded, "/") then
    expanded = expanded:sub(1, -2)
  end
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

---@param path string
---@param root string
---@return boolean
function M.is_path_within(path, root)
  local real_path = M.normalize_path(path)
  local real_root = M.normalize_path(root)
  if real_root == "/" then
    return vim.startswith(real_path, "/")
  end
  return real_path == real_root or vim.startswith(real_path, real_root .. "/")
end

---@param path string
---@return string|nil, string|nil
function M.read_file(path)
  local f, err = io.open(path, "rb")
  if not f then
    return nil, err
  end
  -- Read via stdio rather than stat.size so zero-size virtual files (e.g. /proc/self/mounts) work.
  local data = f:read("*a")
  f:close()
  return data, nil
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

---@param msg string
---@param level integer
function M.notify(msg, level)
  vim.notify(msg, level, { title = "pide.nvim" })
end

return M
