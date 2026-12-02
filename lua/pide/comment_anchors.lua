--- Inline extmark anchor renderer for `[C-<id>]` comments (sign + underline only, no virt_lines).
local comments = require("pide.comments")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local NS = vim.api.nvim_create_namespace("pide_comment_anchors")
M.NS = NS

local augroup_id = nil
local change_unsub = nil

local function find_workspace_for_path(path)
  local best = nil
  local best_len = -1
  for _, ws in ipairs(workspace.list()) do
    if util.is_path_within(path, ws.root) and #ws.root > best_len then
      best = ws
      best_len = #ws.root
    end
  end
  return best
end

local function resolve_buffer_target(bufnr)
  local diff_file = vim.b[bufnr].pide_diff_file
  if type(diff_file) == "string" and diff_file ~= "" then
    local ws = vim.b[bufnr].pide_ws_id and workspace.get(vim.b[bufnr].pide_ws_id)
      or workspace.current()
    if not ws then
      return nil
    end
    return {
      ws_id = ws.id,
      file = comments.relative_path(ws.root, diff_file) or diff_file,
      side = vim.b[bufnr].pide_diff_side or "modified",
    }
  end

  if vim.bo[bufnr].buftype ~= "" then
    return nil
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return nil
  end
  local ws = find_workspace_for_path(name)
  if not ws then
    return nil
  end
  local rel = comments.relative_path(ws.root, name)
  if not rel then
    return nil
  end
  return {
    ws_id = ws.id,
    file = rel,
    side = vim.b[bufnr].pide_diff_side or "modified",
  }
end

local function style_for_comment(c)
  if c.anchor == "outdated" then
    return {
      sign_text = "!",
      sign_hl_group = "DiagnosticWarn",
      hl_group = "DiagnosticUnderlineWarn",
      priority = 50,
    }
  end
  if c.confirmation == "resolved" then
    return {
      sign_text = "✓",
      sign_hl_group = "Comment",
      hl_group = "Underlined",
      priority = 40,
    }
  end
  return {
    sign_text = "●",
    sign_hl_group = "DiagnosticInfo",
    hl_group = "DiagnosticUnderlineInfo",
    priority = 50,
  }
end

---@param bufnr integer
function M.refresh_buffer(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then
    return
  end

  vim.api.nvim_buf_clear_namespace(bufnr, NS, 0, -1)

  local target = resolve_buffer_target(bufnr)
  if not target then
    return
  end

  local line_count = vim.api.nvim_buf_line_count(bufnr)
  if line_count == 0 then
    return
  end

  local list = comments.list(target.ws_id, {
    file = target.file,
    side = target.side,
    include_dismissed = false,
  })
  if #list == 0 then
    return
  end

  for _, c in ipairs(list) do
    local s = math.max(1, math.min(c.range.start_line, line_count))
    local e = math.max(s, math.min(c.range.end_line, line_count))
    local end_line_text = vim.api.nvim_buf_get_lines(bufnr, e - 1, e, false)[1] or ""
    local style = style_for_comment(c)

    -- Strictly sign + range underline highlight only; never virt_lines or ASCII boxes.
    vim.api.nvim_buf_set_extmark(bufnr, NS, s - 1, 0, {
      end_row = e - 1,
      end_col = #end_line_text,
      hl_group = style.hl_group,
      sign_text = style.sign_text,
      sign_hl_group = style.sign_hl_group,
      priority = style.priority,
    })
  end
end

function M.refresh_all()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) then
      M.refresh_buffer(buf)
    end
  end
end

---@param bufnr integer
---@return table[]
function M.get_extmarks(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return {}
  end
  return vim.api.nvim_buf_get_extmarks(bufnr, NS, 0, -1, { details = true })
end

function M.enable()
  if change_unsub then
    change_unsub()
  end
  change_unsub = comments.on_change(function()
    M.refresh_all()
  end)

  augroup_id = vim.api.nvim_create_augroup("PideCommentAnchors", { clear = true })
  vim.api.nvim_create_autocmd({ "BufEnter", "BufReadPost" }, {
    group = augroup_id,
    callback = function(ev)
      M.refresh_buffer(ev.buf)
    end,
  })
  M.refresh_all()
end

function M.reset()
  if change_unsub then
    change_unsub()
    change_unsub = nil
  end
  if augroup_id then
    pcall(vim.api.nvim_del_augroup_by_id, augroup_id)
    augroup_id = nil
  end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_clear_namespace, buf, NS, 0, -1)
    end
  end
end

return M
