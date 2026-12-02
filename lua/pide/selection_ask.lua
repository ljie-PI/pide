--- Selection quick-ask (`<leader>as` Follow-up / `<leader>aS` Steer) keeping editor focus.
local floats = require("pide.floats")
local tabline = require("pide.tabline")
local thread = require("pide.thread")
local util = require("pide.util")
local views = require("pide.views")
local workspace = require("pide.workspace")

local M = {}

local function relative_file_path(bufnr)
  local full = vim.api.nvim_buf_get_name(bufnr)
  if full == "" then
    return "[No Name]"
  end
  local norm = util.normalize_path(full)
  local ws_id = tabline.active_ws_id()
  local ws = (ws_id and workspace.get(ws_id)) or workspace.current()
  if ws and util.is_path_within(norm, ws.root) then
    local root = util.normalize_path(ws.root)
    if vim.startswith(norm, root .. "/") then
      return norm:sub(#root + 2)
    end
  end
  return vim.fn.fnamemodify(norm, ":.")
end

---@param opts? { buf?: integer, start_line?: integer, end_line?: integer }
---@return string
function M.capture_ref(opts)
  opts = opts or {}
  local buf = opts.buf or vim.api.nvim_get_current_buf()
  local s = opts.start_line or vim.api.nvim_win_get_cursor(0)[1]
  local e = opts.end_line or s
  if s > e then
    s, e = e, s
  end
  local rel = relative_file_path(buf)
  local prefix = (vim.b[buf].pide_diff_side == "base") and "Base:" or ""
  if s == e then
    return string.format("%s%s:%d", prefix, rel, s)
  end
  return string.format("%s%s:%d-%d", prefix, rel, s, e)
end

local function resolve_or_create_target_thread()
  local ws_id = tabline.active_ws_id()
  local ws = (ws_id and workspace.get(ws_id)) or workspace.current()
  if not ws then
    return nil, "no active workspace"
  end
  local active_id = views.active_thread_id()
  local th = active_id and thread.get(active_id) or nil
  if th and th.ws_id == ws.id then
    return th, nil
  end
  local list = thread.list(ws.id)
  if list[1] then
    return list[1], nil
  end
  return thread.create({ ws_id = ws.id })
end

---@param opts? table
---@return table|nil, string|nil
function M.open(opts)
  opts = opts or {}
  local origin_win = opts.origin_win or vim.api.nvim_get_current_win()
  if origin_win and vim.api.nvim_win_is_valid(origin_win) then
    vim.api.nvim_set_current_win(origin_win)
  end

  local th, th_err = resolve_or_create_target_thread()
  if not th then
    util.notify("Selection ask failed: " .. tostring(th_err), vim.log.levels.WARN)
    return nil, th_err
  end

  local ref = M.capture_ref(opts)
  local mode_label = opts.steer and "Steer" or "Follow-up"
  local handle = floats.open_input({
    relative = "cursor",
    title = string.format("Ask (%s) · %s", mode_label, ref),
    footer = "Enter send (" .. mode_label .. ") · Esc cancel",
    on_submit = function(prompt)
      local wins = views.current_thread_windows()
      if not wins or wins.thread_id ~= th.id then
        thread.set_viewed(th.id, false)
      end
      -- Send without switching tabs or opening Queue Shelf; focus stays in origin_win.
      local res, send_err = thread.send(th.id, {
        text = string.format("[%s]\n%s", ref, prompt),
        refs = { ref },
      }, { steer = opts.steer == true })
      if not res then
        util.notify("Selection ask failed: " .. tostring(send_err), vim.log.levels.WARN)
        return
      end
      views.refresh_winbars()
      if origin_win and vim.api.nvim_win_is_valid(origin_win) then
        pcall(vim.api.nvim_set_current_win, origin_win)
      end
    end,
  })
  handle.ref = ref
  handle.thread_id = th.id
  return handle, nil
end

return M
