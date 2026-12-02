--- Send-key resolution, ADR-0004 banned-key enforcement, winbar hint, and `:PideSend` parser.
local M = {}

local DEFAULT_SEND_KEY = "<C-CR>"
local DEFAULT_FALLBACK_KEY = "<C-x><CR>"

---@param lhs any
---@return boolean, string|nil
function M.is_banned(lhs)
  if type(lhs) ~= "string" then
    return false, nil
  end
  local lower = lhs:lower()
  -- macOS terminals never deliver Cmd (<D-...>) and <C-s> triggers XOFF (ADR-0004).
  if lower:find("<d%-", 1) then
    return true, string.format("banned key %q: Cmd (<D-...>) is unsupported in terminals", lhs)
  end
  if lower:find("<c%-s>", 1) then
    return true, string.format("banned key %q: <C-s> conflicts with XOFF flow control", lhs)
  end
  if lower == "<cr>" or lower == "<enter>" or lower == "<return>" then
    return true, string.format("banned key %q: insert <CR> must remain a native newline", lhs)
  end
  return false, nil
end

---@param keys_cfg? table
---@return { send_key: string, fallback_key: string|false }|nil, string|nil
function M.resolve(keys_cfg)
  keys_cfg = keys_cfg or {}
  local send_key = keys_cfg.send_key ~= nil and keys_cfg.send_key or DEFAULT_SEND_KEY
  local fallback_key
  if keys_cfg.composer_send_fallback == false then
    fallback_key = false
  else
    fallback_key = keys_cfg.composer_send_fallback or DEFAULT_FALLBACK_KEY
  end

  local banned_s, err_s = M.is_banned(send_key)
  if banned_s then
    return nil, err_s
  end
  if fallback_key ~= false then
    local banned_f, err_f = M.is_banned(fallback_key)
    if banned_f then
      return nil, err_f
    end
  end

  return {
    send_key = send_key,
    fallback_key = fallback_key,
  }, nil
end

--- Pure winbar hint function: never claims Ctrl+Enter capability alone (ADR-0004).
---@param resolved { send_key: string, fallback_key: string|false }
---@return string
function M.format_hint(resolved)
  local parts = { resolved.send_key }
  if resolved.fallback_key and resolved.fallback_key ~= resolved.send_key then
    table.insert(parts, resolved.fallback_key)
  end
  table.insert(parts, ":PideSend")
  return table.concat(parts, " / ")
end

---@param buf integer
---@param keys_cfg? table
---@param on_send fun(mode: "default"|"steer"|"interrupt")
---@return table|nil, string|nil
function M.bind_composer(buf, keys_cfg, on_send)
  local resolved, err = M.resolve(keys_cfg)
  if not resolved then
    return nil, err
  end
  local function trigger()
    on_send("default")
  end
  local map_opts = { buffer = buf, silent = true, nowait = true, desc = "Pide send prompt" }
  vim.keymap.set({ "n", "i" }, resolved.send_key, trigger, map_opts)
  if resolved.fallback_key and resolved.fallback_key ~= resolved.send_key then
    vim.keymap.set({ "n", "i" }, resolved.fallback_key, trigger, map_opts)
  end
  return resolved, nil
end

---@param raw_args string|nil
---@param bang boolean
---@return { mode: "default"|"steer"|"interrupt", text: string }
function M.parse_command_args(raw_args, bang)
  local trimmed = vim.trim(raw_args or "")
  local mode = bang and "interrupt" or "default"
  local rest = trimmed

  if vim.startswith(trimmed, "--steer") then
    local after = trimmed:sub(8)
    if after == "" or after:sub(1, 1):match("%s") then
      mode = "steer"
      rest = vim.trim(after)
    end
  elseif vim.startswith(trimmed, "--interrupt") then
    local after = trimmed:sub(12)
    if after == "" or after:sub(1, 1):match("%s") then
      mode = "interrupt"
      rest = vim.trim(after)
    end
  end

  return { mode = mode, text = rest }
end

return M
