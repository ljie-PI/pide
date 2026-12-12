--- Inline extmark anchor renderer for `[C-<id>]` comments (sign + underline only, no virt_lines).
local comment_state = require("pide.comments.state")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local NS = vim.api.nvim_create_namespace("pide_comment_anchors")
M.NS = NS

local augroup_id = nil
local listener_disposables = util.new_disposables()
local marks_by_buf = {} -- buf -> comment id -> extmark id (positions drift with edits)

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

local function render_buffer(bufnr, ctx)
  vim.api.nvim_buf_clear_namespace(bufnr, NS, 0, -1)
  local marks = {}
  marks_by_buf[bufnr] = marks
  if not ctx then
    return
  end

  local line_count = vim.api.nvim_buf_line_count(bufnr)
  if line_count == 0 then
    return
  end

  local list = comment_state.list(ctx.ws.id, {
    file = ctx.file,
    side = ctx.side,
    include_dismissed = false,
  })
  if #list == 0 then
    return
  end

  for _, c in ipairs(list) do
    local target_match = ctx.side ~= "modified" or c.target_ref == ctx.target_ref
    if target_match then
      local s = math.max(1, math.min(c.range.start_line, line_count))
      local e = math.max(s, math.min(c.range.end_line, line_count))
      local end_line_text = vim.api.nvim_buf_get_lines(bufnr, e - 1, e, false)[1] or ""
      local style = style_for_comment(c)

      -- Strictly sign + range underline highlight only; never virt_lines or ASCII boxes.
      marks[c.id] = vim.api.nvim_buf_set_extmark(bufnr, NS, s - 1, 0, {
        end_row = e - 1,
        end_col = #end_line_text,
        hl_group = style.hl_group,
        sign_text = style.sign_text,
        sign_hl_group = style.sign_hl_group,
        priority = style.priority,
      })
    end
  end
  marks_by_buf[bufnr] = marks
end

local function refresh_file(ws_id, file)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) then
      local ctx = workspace.resolve_buffer_context(buf)
      if ctx and ctx.ws.id == ws_id and ctx.file == file then
        render_buffer(buf, ctx)
      end
    end
  end
end

---@param bufnr integer
function M.refresh_buffer(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then
    return
  end
  render_buffer(bufnr, workspace.resolve_buffer_context(bufnr))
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

-- Anchor extmarks drift with buffer edits natively; read them back to learn the
-- current range of each comment without recomputing a diff on every keystroke.
---@param bufnr integer
---@return table<string, { start_line: integer, end_line: integer }> # comment id -> drifted range
function M.live_ranges(bufnr)
  local out = {}
  for comment_id, mark_id in pairs(marks_by_buf[bufnr] or {}) do
    local pos = vim.api.nvim_buf_get_extmark_by_id(bufnr, NS, mark_id, { details = true })
    if pos and #pos > 0 then
      out[comment_id] = { start_line = pos[1] + 1, end_line = pos[3].end_row + 1 }
    end
  end
  return out
end

function M.enable()
  listener_disposables.dispose()
  listener_disposables.add(comment_state.on_change(function(ev)
    if ev and ev.comment and ev.ws_id and ev.comment.file then
      refresh_file(ev.ws_id, ev.comment.file)
    elseif ev and type(ev.files) == "table" and ev.ws_id then
      for _, file in ipairs(ev.files) do
        refresh_file(ev.ws_id, file)
      end
    else
      M.refresh_all()
    end
  end))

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
  listener_disposables.dispose()
  marks_by_buf = {}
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
