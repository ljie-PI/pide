--- Interactive Thread rename prompt and single-step list-removal confirmation.
local floats = require("pide.ui.floats")
local tabline = require("pide.ui.tabline")
local thread = require("pide.thread")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local nav_selected_fn = nil

---@param fn fun(): string|nil
function M.set_nav_resolver(fn)
  nav_selected_fn = fn
end

local function resolve_target_thread(opts)
  opts = type(opts) == "table" and opts or {}
  if util.non_empty(opts.thread_id) then
    local th = thread.get(opts.thread_id)
    if not th then
      return nil, "unknown thread: " .. tostring(opts.thread_id)
    end
    return th, nil
  end
  if type(nav_selected_fn) == "function" then
    local nav_tid = nav_selected_fn()
    if nav_tid then
      local nav_th = thread.get(nav_tid)
      if nav_th then
        return nav_th, nil
      end
    end
  end
  return tabline.resolve_active_thread()
end

---@param opts? { thread_id?: string, title?: string }
---@return table|nil, string|nil
function M.rename_thread(opts)
  opts = type(opts) == "table" and opts or {}
  local th, err = resolve_target_thread(opts)
  if not th then
    util.notify(
      "Rename Thread failed: " .. tostring(err or "no active thread"),
      vim.log.levels.WARN
    )
    return nil, err or "no active thread"
  end

  if th.read_only or workspace.is_read_only(th.ws_id) then
    util.notify("Workspace is read-only; cannot rename Thread", vim.log.levels.WARN)
    return nil, "read_only"
  end

  local raw_title = type(opts.title) == "string" and opts.title or nil
  if raw_title ~= nil and vim.trim(raw_title) ~= "" then
    local renamed, rename_err = thread.rename(th.id, raw_title)
    if not renamed then
      util.notify("Rename Thread failed: " .. tostring(rename_err), vim.log.levels.WARN)
      return nil, rename_err
    end
    util.notify("Renamed Thread to: " .. renamed.title, vim.log.levels.INFO)
    return renamed, nil
  end

  local target_id = th.id
  return floats.open_input({
    relative = "editor",
    title = "Rename Thread · " .. th.title,
    footer = "Enter save · Esc cancel",
    initial = th.title,
    allow_empty = true,
    on_submit = function(text)
      local renamed, rename_err = thread.rename(target_id, text)
      if not renamed then
        util.notify("Rename Thread failed: " .. tostring(rename_err), vim.log.levels.WARN)
        return
      end
      util.notify("Renamed Thread to: " .. renamed.title, vim.log.levels.INFO)
    end,
  }),
    nil
end

local function build_delete_confirm_items(th)
  local has_draft = vim.trim(th.composer_draft or "") ~= "" or #(th.draft_attachments or {}) > 0
  local draft_note = has_draft
      and "Local list record, composer draft, and draft attachments will be removed."
    or "Local list record and composer draft will be removed."
  return {
    {
      header = true,
      label = string.format("Remove list record: %s (%s)", th.title, th.id),
    },
    {
      header = true,
      label = draft_note,
    },
    {
      header = true,
      label = "Preserved: JSONL session files, other Threads, code, and worktrees.",
    },
    { action = "cancel", label = "Cancel (keep Thread)" },
    { action = "delete", label = "Remove Thread from list" },
  }
end

---@param opts? { thread_id?: string }
---@return table|nil, string|nil
function M.delete_thread(opts)
  opts = type(opts) == "table" and opts or {}
  local th, err = resolve_target_thread(opts)
  if not th then
    util.notify(
      "Delete Thread failed: " .. tostring(err or "no active thread"),
      vim.log.levels.WARN
    )
    return nil, err or "no active thread"
  end

  local ok_del, del_err = thread.can_delete(th.id)
  if not ok_del then
    local msg = del_err == "read_only" and "Workspace is read-only; cannot delete Thread"
      or tostring(del_err)
    util.notify(msg, vim.log.levels.WARN)
    return nil, del_err
  end

  local target_id = th.id
  return floats.open_picker({
    title = "Delete Thread · " .. th.title,
    footer = "j/k move · Enter confirm · Esc cancel (default: Cancel)",
    items = build_delete_confirm_items(th),
    width = math.min(72, math.max(48, vim.o.columns - 8)),
    on_select = function(item)
      if item.action ~= "delete" then
        return
      end
      local deleted, exec_err = thread.delete(target_id)
      if not deleted then
        local msg = exec_err == "read_only" and "Workspace is read-only; cannot delete Thread"
          or ("Delete Thread failed: " .. tostring(exec_err))
        util.notify(msg, vim.log.levels.WARN)
        return
      end
      util.notify(
        string.format("Removed Thread from list: %s (session files preserved)", deleted.title),
        vim.log.levels.INFO
      )
    end,
  }),
    nil
end

return M
