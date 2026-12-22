--- Shared Lua tokenizer and repo-file helpers for static test guards.
local M = {}

local MULTI_PUNCT = {
  ["=="] = true,
  ["~="] = true,
  ["<="] = true,
  [">="] = true,
  [".."] = true,
}

---@param tbl table<string, any>
---@return string[]
function M.sorted_keys(tbl)
  local keys = {}
  for k in pairs(tbl) do
    table.insert(keys, k)
  end
  table.sort(keys)
  return keys
end

local function unescape_lua_string(raw)
  return (raw:gsub("\\([\\\"'])", "%1"))
end

local function scan_long_bracket(src, open_pos, eqs)
  local content_start = open_pos + 2 + #eqs
  local s, e = src:find("]" .. eqs .. "]", content_start, true)
  local inner = s and src:sub(content_start, s - 1) or src:sub(content_start)
  local newlines = select(2, inner:gsub("\n", ""))
  local next_pos = e and (e + 1) or (#src + 1)
  return inner, next_pos, newlines
end

-- Tokenizes Lua while skipping comments so string/comment interiors never false-positive.
---@param src string
---@return table[]
function M.tokenize_lua(src)
  local tokens = {}
  local len = #src
  local i = 1
  local line = 1

  while i <= len do
    local ch = src:sub(i, i)
    if ch == "\n" then
      line = line + 1
      i = i + 1
    elseif ch:match("%s") then
      i = i + 1
    elseif ch == "-" and src:sub(i, i + 1) == "--" then
      local eqs = src:match("^%[(=*)%[", i + 2)
      if eqs then
        local _, next_pos, newlines = scan_long_bracket(src, i + 2, eqs)
        line = line + newlines
        i = next_pos
      else
        i = src:find("\n", i + 2, true) or (len + 1)
      end
    elseif ch == '"' or ch == "'" then
      local start_line = line
      local j = i + 1
      while j <= len do
        local c = src:sub(j, j)
        if c == "\\" then
          if src:sub(j + 1, j + 1) == "\n" then
            line = line + 1
          end
          j = j + 2
        elseif c == ch then
          break
        else
          if c == "\n" then
            line = line + 1
          end
          j = j + 1
        end
      end
      local inner = unescape_lua_string(src:sub(i + 1, math.min(j - 1, len)))
      table.insert(tokens, { kind = "str", val = inner, line = start_line })
      i = j + 1
    elseif ch == "[" then
      local eqs = src:match("^%[(=*)%[", i)
      if eqs then
        local start_line = line
        local inner, next_pos, newlines = scan_long_bracket(src, i, eqs)
        line = line + newlines
        table.insert(tokens, { kind = "str", val = inner, line = start_line })
        i = next_pos
      else
        table.insert(tokens, { kind = "punct", val = ch, line = line })
        i = i + 1
      end
    elseif ch:match("[%a_]") then
      local _, e, ident = src:find("^([%a_][%w_]*)", i)
      table.insert(tokens, { kind = "ident", val = ident, line = line })
      i = e + 1
    elseif ch:match("%d") then
      local _, e, num = src:find("^(%d[%w%.]*)", i)
      table.insert(tokens, { kind = "num", val = num, line = line })
      i = e + 1
    elseif src:sub(i, i + 2) == "..." then
      table.insert(tokens, { kind = "punct", val = "...", line = line })
      i = i + 3
    elseif MULTI_PUNCT[src:sub(i, i + 1)] then
      table.insert(tokens, { kind = "punct", val = src:sub(i, i + 1), line = line })
      i = i + 2
    else
      table.insert(tokens, { kind = "punct", val = ch, line = line })
      i = i + 1
    end
  end

  return tokens
end

---@param repo_root string
---@param patterns string[]
---@return table<string, string>
function M.list_files_by_globs(repo_root, patterns)
  local root = repo_root:gsub("\\", "/"):gsub("/+$", "")
  local files = {}
  for _, pattern in ipairs(patterns) do
    local found = vim.fn.glob(root .. "/" .. pattern, true, true)
    table.sort(found)
    for _, abs in ipairs(found) do
      if vim.fn.filereadable(abs) == 1 then
        -- glob returns backslash separators on Windows; keys must stay "/"-separated.
        local rel = abs:gsub("\\", "/"):sub(#root + 2)
        files[rel] = table.concat(vim.fn.readfile(abs), "\n")
      end
    end
  end
  return files
end

return M
