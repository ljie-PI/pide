--- Floating image picker and draft attachment actions for Thread prompts.
local floats = require("pide.ui.floats")
local thread = require("pide.thread")
local util = require("pide.util")
local views = require("pide.ui.views")
local workspace = require("pide.workspace")

local M = {}

local uv = vim.uv

local MAX_SCAN_IMAGES = 200
local MAX_SCAN_DEPTH = 6

local IGNORED_DIRS = {
  [".git"] = true,
  [".pide"] = true,
  node_modules = true,
}

local function is_image_name(name)
  return thread.attachments.detect_mime(name) ~= nil
end

local function scan_workspace_images(root)
  if type(root) ~= "string" or root == "" then
    return {}
  end
  local results = {}
  local function walk(dir, rel_prefix, depth)
    if depth > MAX_SCAN_DEPTH or #results >= MAX_SCAN_IMAGES then
      return
    end
    local handle = uv.fs_scandir(dir)
    if not handle then
      return
    end
    local entries = {}
    while true do
      local name, ftype = uv.fs_scandir_next(handle)
      if not name then
        break
      end
      table.insert(entries, { name = name, ftype = ftype })
    end
    table.sort(entries, function(a, b)
      return a.name < b.name
    end)
    for _, entry in ipairs(entries) do
      if #results >= MAX_SCAN_IMAGES then
        return
      end
      local full = dir .. "/" .. entry.name
      local rel = rel_prefix == "" and entry.name or (rel_prefix .. "/" .. entry.name)
      local ftype = entry.ftype
      if not ftype then
        local st = uv.fs_stat(full)
        ftype = st and st.type or nil
      end
      if ftype == "directory" then
        if not IGNORED_DIRS[entry.name] then
          walk(full, rel, depth + 1)
        end
      elseif ftype == "file" and is_image_name(entry.name) then
        table.insert(results, { path = util.normalize_path(full), rel = rel })
      end
    end
  end
  walk(root, "", 0)
  return results
end

local function has_attached_path(attached, path)
  for _, item in ipairs(attached) do
    if util.path_eq(item.path, path) then
      return true
    end
  end
  return false
end

---@param thread_id string
---@param path string
---@return table|nil, string|nil
function M.attach(thread_id, path)
  local att, err = thread.attach_image(thread_id, path)
  if not att then
    return nil, err
  end
  views.refresh_winbars()
  return att, nil
end

local function attach_and_notify(thread_id, path)
  local att, err = M.attach(thread_id, path)
  if not att then
    util.notify("Attach image failed: " .. tostring(err), vim.log.levels.WARN)
    return
  end
  util.notify("Attached image: " .. att.name, vim.log.levels.INFO)
end

---@param thread_id string
---@return table|nil, string|nil
function M.open_picker(thread_id)
  local th = thread_id and thread.get(thread_id) or nil
  if not th then
    util.notify("No active Thread for image attachment", vim.log.levels.WARN)
    return nil, "no active thread"
  end

  local attached = thread.draft_attachments(th.id)
  local ws = workspace.get(th.ws_id)
  local found = scan_workspace_images(ws and ws.root or nil)

  local items = {
    { kind = "input", label = "+ Attach image by path..." },
  }

  if #attached > 0 then
    table.insert(items, { header = true, label = "Attached to Draft (Enter to detach)" })
    for _, att in ipairs(attached) do
      table.insert(items, {
        kind = "detach",
        path = att.path,
        label = string.format("[attached] %s (%s)", att.name, att.mime_type or "image"),
      })
    end
    table.insert(items, { kind = "clear", label = "Clear all draft attachments" })
  end

  local available = {}
  for _, file in ipairs(found) do
    if not has_attached_path(attached, file.path) then
      table.insert(available, file)
    end
  end
  if #available > 0 then
    table.insert(items, { header = true, label = "Workspace Images (Enter to attach)" })
    for _, file in ipairs(available) do
      table.insert(items, {
        kind = "attach",
        path = file.path,
        label = file.rel,
      })
    end
  end

  return floats.open_picker({
    title = "Prompt Images · " .. th.title,
    footer = "j/k move · Enter attach/detach · Esc close",
    items = items,
    on_select = function(item)
      if item.kind == "input" then
        floats.open_input({
          relative = "editor",
          title = "Attach image path",
          on_submit = function(raw_path)
            attach_and_notify(th.id, raw_path)
          end,
        })
      elseif item.kind == "attach" then
        attach_and_notify(th.id, item.path)
      elseif item.kind == "detach" then
        local removed, err = thread.detach_image(th.id, item.path)
        if not removed then
          util.notify("Detach image failed: " .. tostring(err), vim.log.levels.WARN)
          return
        end
        views.refresh_winbars()
        util.notify("Detached image: " .. removed.name, vim.log.levels.INFO)
      elseif item.kind == "clear" then
        local _, err = thread.clear_draft_attachments(th.id)
        if err then
          util.notify("Clear attachments failed: " .. tostring(err), vim.log.levels.WARN)
          return
        end
        views.refresh_winbars()
        util.notify("Cleared draft image attachments", vim.log.levels.INFO)
      end
    end,
  }),
    nil
end

return M
