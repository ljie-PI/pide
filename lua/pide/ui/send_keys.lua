--- Send-key resolution, winbar hint formatting, and `:PideSend` parser.
local M = {}

local DEFAULT_SEND_KEY = "<C-CR>"
local DEFAULT_FALLBACK_KEY = "<C-x><CR>"

---@param keys_cfg? table
---@return { send_key: string, fallback_key: string|nil }|nil, string|nil
function M.resolve(keys_cfg)
  keys_cfg = keys_cfg or {}
  local send_key = DEFAULT_SEND_KEY
  if keys_cfg.send_key ~= nil then
    if type(keys_cfg.send_key) ~= "string" or keys_cfg.send_key == "" then
      return nil, "invalid send_key: expected a non-empty key sequence"
    end
    send_key = keys_cfg.send_key
  end

  local fallback_key = DEFAULT_FALLBACK_KEY
  if keys_cfg.composer_send_fallback ~= nil then
    if keys_cfg.composer_send_fallback == false then
      fallback_key = nil
    elseif
      type(keys_cfg.composer_send_fallback) == "string"
      and keys_cfg.composer_send_fallback ~= ""
    then
      fallback_key = keys_cfg.composer_send_fallback
    else
      return nil, "invalid composer_send_fallback: expected a non-empty key sequence or false"
    end
  end

  return {
    send_key = send_key,
    fallback_key = fallback_key,
  }, nil
end

---@param resolved { send_key: string, fallback_key: string|nil }
---@return string
function M.format_hint(resolved)
  local parts = {}
  if resolved.send_key then
    table.insert(parts, resolved.send_key)
  end
  if resolved.fallback_key and resolved.fallback_key ~= resolved.send_key then
    table.insert(parts, resolved.fallback_key)
  end
  table.insert(parts, ":PideSend")
  return table.concat(parts, " / ")
end

---@param keys_cfg? table
---@return { send_key: string, fallback_key: string|nil }, string|nil
function M.resolve_or_default(keys_cfg)
  local resolved, err = M.resolve(keys_cfg)
  return resolved or {
    send_key = DEFAULT_SEND_KEY,
    fallback_key = DEFAULT_FALLBACK_KEY,
  },
    err
end

---@param buf integer
---@param keys_cfg? table
---@param on_send fun()
---@return { send_key: string, fallback_key: string|nil }, string|nil
function M.bind_composer(buf, keys_cfg, on_send)
  local effective, err = M.resolve_or_default(keys_cfg)
  local map_opts = { buffer = buf, silent = true, nowait = true, desc = "Pide send prompt" }
  vim.keymap.set({ "n", "i" }, effective.send_key, on_send, map_opts)
  if effective.fallback_key and effective.fallback_key ~= effective.send_key then
    vim.keymap.set({ "n", "i" }, effective.fallback_key, on_send, map_opts)
  end
  return effective, err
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
