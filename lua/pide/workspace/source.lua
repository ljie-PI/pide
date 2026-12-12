--- Pure workspace source, path, commit SHA, basis, and citation primitives.
local fs = require("pide.workspace.fs")
local util = require("pide.util")

local M = {}

local uv = vim.uv

-- realpath on Windows returns backslash form; keep outputs in util.normalize_path's canonical
-- form (an identity on POSIX) because path_eq assumes normalized inputs.
local function canonical_form(p)
  return util.is_windows() and util.normalize_path(p) or p
end

local function normalize_possibly_new_path(path)
  local expanded = util.expand_path(path)
  local real = uv.fs_realpath(expanded)
  if real then
    return canonical_form(real)
  end
  local parent = vim.fn.fnamemodify(expanded, ":h")
  local tail = vim.fn.fnamemodify(expanded, ":t")
  local real_parent = uv.fs_realpath(parent)
  if real_parent and tail ~= "" then
    return canonical_form(real_parent == "/" and ("/" .. tail) or (real_parent .. "/" .. tail))
  end
  return expanded
end

local function read_buffer_lines(buf)
  local raw_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local out = {}
  for i, line in ipairs(raw_lines) do
    out[i] = line:gsub("\r$", "")
  end
  return #out > 0 and out or { "" }
end

local function is_file_candidate(raw_path, base_dir)
  if raw_path == "" or raw_path:find("://", 1, true) then
    return false
  end
  if raw_path:find("/", 1, true) or raw_path:find(".", 1, true) then
    return true
  end
  -- Accept extensionless root filenames (e.g. Makefile:10, Dockerfile:4) when present on disk.
  local stat = uv.fs_stat(util.resolve_path(base_dir or vim.fn.getcwd(), raw_path))
  return stat ~= nil and stat.type == "file"
end

local function scan_citation_line(line, base_dir)
  local matches = {}
  local pos = 1
  while pos <= #line do
    local s, e, path, lnum_s, col_s = line:find("([%w%._/%-\\]+):(%d+):?(%d*)", pos)
    if not s then
      break
    end
    -- Absorb a Windows drive prefix ("C:") directly preceding the match, so its ":" neither
    -- splits the path nor trips the prev-char guard below.
    if
      s > 2
      and line:sub(s - 1, s - 1) == ":"
      and line:sub(s - 2, s - 2):match("%a")
      and not line:sub(s - 3, s - 3):match("[%w%._/\\%-]")
    then
      path = line:sub(s - 2, s - 1) .. path
      s = s - 2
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

---@param path string
---@return string|nil, string|nil
function M.read_file(path)
  return fs.read_file(path)
end

---@param raw string|nil
---@return string[]
function M.lines_from_text(raw)
  local normalized = (raw or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  if normalized == "" then
    return { "" }
  end
  if vim.endswith(normalized, "\n") then
    normalized = normalized:sub(1, -2)
  end
  return vim.split(normalized, "\n", { plain = true })
end

-- Trailing LF on non-empty basis keeps vim.text.diff from treating the last line as modified
-- when lines are appended at EOF.
---@param lines string[]
---@return string
function M.build_basis(lines)
  if #lines == 0 or (#lines == 1 and lines[1] == "") then
    return ""
  end
  return table.concat(lines, "\n") .. "\n"
end

---@param ws_root string
---@param abs_path string|nil
---@return string|nil
function M.relative_path(ws_root, abs_path)
  if type(abs_path) ~= "string" or vim.trim(abs_path) == "" then
    return nil
  end
  local real_root = util.normalize_path(ws_root)
  local candidate = abs_path
  if not util.is_abs_path(candidate) then
    candidate = candidate:gsub("^%./", "")
    candidate = real_root .. "/" .. candidate
  end
  local real_path = normalize_possibly_new_path(candidate)
  if
    not util.is_normalized_path_within(real_path, real_root)
    or util.path_eq(real_path, real_root)
  then
    return nil
  end
  return util.strip_root(real_path, real_root)
end

local EMPTY_TREE_SHA = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
M.EMPTY_TREE_SHA = EMPTY_TREE_SHA

---@param ws_root string
---@param requested_ref? string
---@return string|nil
function M.resolve_base_ref(ws_root, requested_ref)
  if requested_ref == EMPTY_TREE_SHA then
    local tree_out = util.run_git(ws_root, { "rev-parse", "--verify", EMPTY_TREE_SHA .. "^{tree}" })
    if tree_out and vim.trim(tree_out) == EMPTY_TREE_SHA then
      return EMPTY_TREE_SHA
    end
  end
  local args = requested_ref and { "rev-parse", "--verify", requested_ref .. "^{commit}" }
    or { "rev-parse", "HEAD" }
  local out = util.run_git(ws_root, args)
  if not out then
    return nil
  end
  local sha = vim.trim(out)
  if sha == "" or sha == "HEAD" then
    return nil
  end
  return sha
end

---@param abs_path string
---@return integer|nil
function M.find_loaded_file_buf(abs_path)
  local target = normalize_possibly_new_path(abs_path)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) then
      if vim.bo[buf].buftype == "" and vim.b[buf].pide_diff_side ~= "base" then
        local name = vim.api.nvim_buf_get_name(buf)
        if name ~= "" and util.path_eq(normalize_possibly_new_path(name), target) then
          return buf
        end
      end
    end
  end
  return nil
end

---@param ws_or_root table|string|nil
---@param rel_file string
---@return string[]|nil, "buffer"|"disk"|"missing"
function M.read_current_lines(ws_or_root, rel_file)
  local ws_root = type(ws_or_root) == "table" and ws_or_root.root or ws_or_root
  if type(ws_root) ~= "string" or ws_root == "" or type(rel_file) ~= "string" or rel_file == "" then
    return nil, "missing"
  end
  local abs_path = util.is_abs_path(rel_file) and rel_file or (ws_root .. "/" .. rel_file)
  local loaded_buf = M.find_loaded_file_buf(abs_path)
  -- Dirty buffer lines beat disk content; clean buffers defer to disk so external edits
  -- and deletions are detected even before :checktime runs.
  if loaded_buf and vim.bo[loaded_buf].modified then
    return read_buffer_lines(loaded_buf), "buffer"
  end
  local st = uv.fs_stat(abs_path)
  if st and st.type == "file" then
    local disk_raw = fs.read_file(abs_path)
    if disk_raw ~= nil then
      return M.lines_from_text(disk_raw), "disk"
    end
  end
  return nil, "missing"
end

---@class PideCitationMatch
---@field s integer
---@field e integer
---@field path string
---@field lnum integer
---@field col integer|nil
---@field label string

---@param text string|nil
---@param base_dir? string
---@return PideCitationMatch[]
function M.extract_citations(text, base_dir)
  if type(text) ~= "string" or text == "" then
    return {}
  end
  local out = {}
  for _, line in ipairs(vim.split(text:gsub("\r\n", "\n"), "\n", { plain = true })) do
    for _, m in ipairs(scan_citation_line(line, base_dir)) do
      table.insert(out, m)
    end
  end
  return out
end

return M
