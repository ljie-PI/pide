--- Image attachment MIME detection, validation, base64 encoding, and Pi `images[]` payloads.
local util = require("pide.util")

local M = {}

local uv = vim.uv

M.SUPPORTED_MIMES = {
  ["image/png"] = true,
  ["image/jpeg"] = true,
  ["image/gif"] = true,
  ["image/webp"] = true,
}

local MIME_ALIASES = {
  ["image/jpg"] = "image/jpeg",
}

local EXT_TO_MIME = {
  png = "image/png",
  jpg = "image/jpeg",
  jpeg = "image/jpeg",
  gif = "image/gif",
  webp = "image/webp",
}

---@param mime any
---@return string|nil
function M.normalize_mime(mime)
  if type(mime) ~= "string" then
    return nil
  end
  local lowered = vim.trim(mime):lower()
  lowered = MIME_ALIASES[lowered] or lowered
  if M.SUPPORTED_MIMES[lowered] then
    return lowered
  end
  return nil
end

---@param bytes string|nil
---@return string|nil
local function detect_mime_from_bytes(bytes)
  if type(bytes) ~= "string" or #bytes == 0 then
    return nil
  end
  if #bytes >= 8 and bytes:sub(1, 8) == "\137PNG\r\n\26\n" then
    return "image/png"
  end
  if #bytes >= 3 and bytes:sub(1, 3) == "\255\216\255" then
    return "image/jpeg"
  end
  if #bytes >= 6 then
    local sig6 = bytes:sub(1, 6)
    if sig6 == "GIF87a" or sig6 == "GIF89a" then
      return "image/gif"
    end
  end
  if #bytes >= 12 and bytes:sub(1, 4) == "RIFF" and bytes:sub(9, 12) == "WEBP" then
    return "image/webp"
  end
  return nil
end

---@param path string|nil
---@return string|nil
local function detect_mime_from_ext(path)
  if type(path) ~= "string" or path == "" then
    return nil
  end
  local ext = path:match("%.([%w]+)$")
  if not ext then
    return nil
  end
  return EXT_TO_MIME[ext:lower()]
end

---@param path string|nil
---@param bytes? string|nil
---@return string|nil, string|nil
function M.detect_mime(path, bytes)
  local by_magic = detect_mime_from_bytes(bytes)
  if by_magic then
    return by_magic, nil
  end
  local by_ext = detect_mime_from_ext(path)
  if by_ext then
    return by_ext, nil
  end
  return nil, "unsupported image format: " .. tostring(path or "")
end

---@param path string
---@param max_bytes? integer
---@return string|nil, string|nil
local function read_binary_file(path, max_bytes)
  local stat = uv.fs_stat(path)
  if not stat then
    return nil, "attachment file not found: " .. tostring(path)
  end
  if stat.type ~= "file" then
    return nil, "attachment path is not a file: " .. tostring(path)
  end
  if stat.size <= 0 then
    return nil, "attachment file is empty: " .. tostring(path)
  end
  local fd, open_err = uv.fs_open(path, "r", 438)
  if not fd then
    return nil, "failed to open attachment: " .. tostring(open_err)
  end
  local to_read = max_bytes and math.min(stat.size, max_bytes) or stat.size
  local data, read_err = uv.fs_read(fd, to_read, 0)
  uv.fs_close(fd)
  if not data then
    return nil, "failed to read attachment: " .. tostring(read_err)
  end
  return data, nil
end

---@param att any
---@return { path: string, name: string, mime_type: string }|nil
function M.clone_metadata(att)
  if type(att) ~= "table" or type(att.path) ~= "string" or att.path == "" then
    return nil
  end
  local mime = M.normalize_mime(att.mime_type or att.mimeType)
    or detect_mime_from_ext(att.path)
    or att.mime_type
  local name = util.non_empty(att.name) or vim.fn.fnamemodify(att.path, ":t")
  return {
    path = att.path,
    name = name,
    mime_type = mime,
  }
end

---@param list any
---@return table[]
function M.clone_metadata_list(list)
  local out = {}
  if type(list) ~= "table" then
    return out
  end
  for _, item in ipairs(list) do
    local cloned = M.clone_metadata(item)
    if cloned then
      table.insert(out, cloned)
    end
  end
  return out
end

---@param raw_path string|nil
---@param base_dir? string|nil
---@return string|nil
function M.resolve_path(raw_path, base_dir)
  if type(raw_path) ~= "string" then
    return nil
  end
  local trimmed = vim.trim(raw_path)
  if trimmed == "" then
    return nil
  end
  if trimmed == "~" or vim.startswith(trimmed, "~/") or vim.startswith(trimmed, "~\\") then
    local home = vim.fn.expand("~")
    if trimmed == "~" then
      trimmed = home
    else
      local rest = trimmed:sub(3)
      trimmed = (vim.endswith(home, "/") or vim.endswith(home, "\\")) and (home .. rest)
        or (home .. "/" .. rest)
    end
  end
  if type(base_dir) == "string" and base_dir ~= "" then
    return util.resolve_path(base_dir, trimmed)
  end
  return util.normalize_path(trimmed)
end

---@param path_or_spec string|table
---@param base_dir? string|nil
---@return { path: string, name: string, mime_type: string }|nil, string|nil
function M.normalize(path_or_spec, base_dir)
  local raw_path, explicit_name, explicit_mime
  if type(path_or_spec) == "string" then
    raw_path = path_or_spec
  elseif type(path_or_spec) == "table" then
    raw_path = path_or_spec.path
    explicit_name = util.non_empty(path_or_spec.name)
    explicit_mime = util.non_empty(path_or_spec.mime_type or path_or_spec.mimeType)
  else
    return nil, "invalid attachment specification"
  end

  if type(raw_path) ~= "string" or vim.trim(raw_path) == "" then
    return nil, "attachment path is required"
  end

  local resolved = M.resolve_path(raw_path, base_dir)
  if not resolved then
    return nil, "invalid attachment path"
  end

  local header, read_err = read_binary_file(resolved, 16)
  if not header then
    return nil, read_err
  end

  local mime
  if explicit_mime ~= nil then
    mime = M.normalize_mime(explicit_mime)
    if not mime then
      return nil, "unsupported image MIME type: " .. tostring(explicit_mime)
    end
  else
    local detect_err
    mime, detect_err = M.detect_mime(resolved, header)
    if not mime then
      return nil, detect_err
    end
  end

  return {
    path = resolved,
    name = explicit_name or vim.fn.fnamemodify(resolved, ":t"),
    mime_type = mime,
  },
    nil
end

---@param list any
---@param base_dir? string|nil
---@return table[]|nil, string|nil
function M.normalize_list(list, base_dir)
  if list == nil then
    return {}, nil
  end
  if type(list) ~= "table" then
    return nil, "attachments must be a list"
  end
  local out = {}
  for _, entry in ipairs(list) do
    local normalized, err = M.normalize(entry, base_dir)
    if not normalized then
      return nil, err
    end
    table.insert(out, normalized)
  end
  return out, nil
end

---@param model_input string[]|nil
---@return boolean, string|nil
function M.validate_model_supports_images(model_input)
  -- Allow when model capabilities are unknown; reject only when `model.input` excludes `"image"`.
  if model_input == nil then
    return true, nil
  end
  if type(model_input) ~= "table" then
    return true, nil
  end
  for _, cap in ipairs(model_input) do
    if cap == "image" then
      return true, nil
    end
  end
  return false, "current model does not support image attachments"
end

---@param list table[]|nil
---@param opts? { base_dir?: string }
---@return table[]|nil, string|nil
function M.build_images_payload(list, opts)
  opts = opts or {}
  if type(list) ~= "table" or #list == 0 then
    return {}, nil
  end
  local images = {}
  for _, entry in ipairs(list) do
    local meta, norm_err = M.normalize(entry, opts.base_dir)
    if not meta then
      return nil, norm_err
    end
    local bytes, read_err = read_binary_file(meta.path)
    if not bytes then
      return nil, read_err
    end
    local mime = M.normalize_mime(meta.mime_type)
    if not mime then
      return nil, "unsupported image MIME type: " .. tostring(meta.mime_type)
    end
    table.insert(images, {
      type = "image",
      data = vim.base64.encode(bytes),
      mimeType = mime,
    })
  end
  return images, nil
end

---@param list table[]|nil
---@param model_input string[]|nil
---@param opts? { base_dir?: string }
---@return table[]|nil, string|nil
function M.prepare_send(list, model_input, opts)
  if type(list) ~= "table" or #list == 0 then
    return nil, nil
  end
  local cap_ok, cap_err = M.validate_model_supports_images(model_input)
  if not cap_ok then
    return nil, cap_err
  end
  return M.build_images_payload(list, opts)
end

---@param existing table[]|nil
---@param additions table[]|nil
---@return table[]
function M.merge_dedup(existing, additions)
  local out = {}
  local function contains(path)
    for _, item in ipairs(out) do
      if util.path_eq(item.path, path) then
        return true
      end
    end
    return false
  end
  for _, list in ipairs({ existing or {}, additions or {} }) do
    for _, att in ipairs(list) do
      local cloned = M.clone_metadata(att)
      if cloned and not contains(cloned.path) then
        table.insert(out, cloned)
      end
    end
  end
  return out
end

---@param list table[]
---@param path_or_spec string|table
---@param base_dir? string|nil
---@return { path: string, name: string, mime_type: string }|nil, boolean, string|nil
function M.attach_draft(list, path_or_spec, base_dir)
  local meta, norm_err = M.normalize(path_or_spec, base_dir)
  if not meta then
    return nil, false, norm_err
  end
  for _, existing in ipairs(list) do
    if util.path_eq(existing.path, meta.path) then
      return M.clone_metadata(existing), false, nil
    end
  end
  table.insert(list, meta)
  return M.clone_metadata(meta), true, nil
end

---@param list table[]|nil
---@param index_or_path integer|string
---@param base_dir? string|nil
---@return { path: string, name: string, mime_type: string }|nil, string|nil
function M.detach_draft(list, index_or_path, base_dir)
  if type(list) ~= "table" then
    return nil, "attachment not found"
  end
  local idx = nil
  if type(index_or_path) == "number" then
    idx = index_or_path
  elseif type(index_or_path) == "string" and index_or_path ~= "" then
    local resolved = M.resolve_path(index_or_path, base_dir)
    for i, item in ipairs(list) do
      if
        item.name == index_or_path
        or (resolved and util.path_eq(item.path, resolved))
        or item.path == index_or_path
      then
        idx = i
        break
      end
    end
  end
  if not idx or not list[idx] then
    return nil, "attachment not found"
  end
  return table.remove(list, idx), nil
end

return M
