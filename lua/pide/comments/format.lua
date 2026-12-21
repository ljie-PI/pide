--- Pure comment float content formatting and anchored geometry calculations.
local M = {}

M.RESOLVED_NOTICE = "Resolved — press R to Reopen before adding a follow-up"
M.VIEW_FOOTER = "e edit/follow-up · r resolve · R reopen · t thread · Esc close"
M.RESOLVED_VIEW_FOOTER = "R reopen · t thread · Esc close"

---@param range PideCommentRange
---@return string
function M.format_range(range)
  if range.start_line == range.end_line then
    return tostring(range.start_line)
  end
  return string.format("%d-%d", range.start_line, range.end_line)
end

---@param file string
---@param side "modified"|"base"
---@param range PideCommentRange
---@return string
function M.format_location(file, side, range)
  local prefix = side == "base" and "Base:" or ""
  return string.format("%s%s:%s", prefix, file, M.format_range(range))
end

---@param c PideComment
---@return string
function M.format_status(c)
  local status
  if c.confirmation == "resolved" then
    status = "Resolved"
  elseif c.persisted == "draft" then
    status = "Draft"
  elseif c.persisted == "dismissed" then
    status = "Dismissed"
  elseif c.queued then
    status = "Queued"
  elseif c.processing then
    status = "Processing"
  else
    status = "Pending"
  end
  if c.anchor ~= "anchored" then
    status = status .. " · " .. c.anchor
  end
  return status
end

---@param c PideComment
---@return string
function M.format_view_footer(c)
  if c.confirmation == "resolved" then
    return M.RESOLVED_VIEW_FOOTER
  end
  return M.VIEW_FOOTER
end

local function append_indented_lines(out, text, prefix)
  for _, line in ipairs(vim.split(text or "", "\n", { plain = true })) do
    table.insert(out, prefix .. line)
  end
end

local function append_messages(out, messages)
  for idx, msg in ipairs(messages or {}) do
    local role_label = msg.role == "agent" and "Agent" or "User"
    if msg.turn_ref and msg.turn_ref ~= "" then
      table.insert(out, string.format("%s (%s):", role_label, msg.turn_ref))
    else
      table.insert(out, role_label .. ":")
    end
    append_indented_lines(out, msg.text, "  ")
    if idx < #messages then
      table.insert(out, "")
    end
  end
end

local function format_remote_thread_status(remote)
  if type(remote) ~= "table" then
    return "unknown"
  end
  if remote.thread_resolved == true then
    return "resolved"
  end
  if remote.thread_resolved == false then
    return "unresolved"
  end
  return "resolution unknown"
end

local function append_remote_source(out, c)
  if c.origin ~= "pr_review" or type(c.remote) ~= "table" then
    return
  end
  local r = c.remote
  local author = r.author and ("@" .. r.author) or "unknown author"
  table.insert(
    out,
    string.format(
      "PR Review: %s#%d · %s · thread %s (local-only)",
      tostring(r.repo or ""),
      tonumber(r.pr_number) or 0,
      author,
      format_remote_thread_status(r)
    )
  )
  local link = r.url or r.pr_url
  if type(link) == "string" and link ~= "" then
    table.insert(out, "PR URL: " .. link)
  end
  if r.in_reply_to_id and r.in_reply_to_id ~= "" then
    table.insert(out, "In reply to: " .. tostring(r.in_reply_to_id))
  end
  table.insert(out, string.format("Remote comment (%s, read-only):", author))
  append_indented_lines(out, r.body or "", "  ")
  if #(c.messages or {}) > 0 then
    table.insert(out, "")
  end
end

---@param c PideComment
---@return string[]
function M.format_view_lines(c)
  local lines = {}
  local loc = M.format_location(c.file, c.side, c.range)
  local header = string.format("[%s] %s (%s) · %s", c.id, loc, c.side, M.format_status(c))
  if c.target_label and c.target_label ~= "" then
    header = header .. " · " .. c.target_label
  elseif c.target_thread_id and c.target_thread_id ~= "" then
    header = header .. " · " .. c.target_thread_id
  end
  table.insert(lines, header)

  -- Keep the reopen notice right under the header so long histories never clip it.
  if c.confirmation == "resolved" then
    table.insert(lines, M.RESOLVED_NOTICE)
  elseif
    type(c.reply_notice) == "table"
    and type(c.reply_notice.text) == "string"
    and vim.trim(c.reply_notice.text) ~= ""
  then
    table.insert(lines, "Unverified: " .. vim.trim(c.reply_notice.text))
  end

  if type(c.review_closure) == "table" and c.review_closure.cross_workspace == true then
    local wt_name = c.review_closure.execution_workspace_name
      or c.review_closure.execution_workspace_id
    local wt_ref = c.review_closure.execution_branch or c.review_closure.execution_workspace_id
    table.insert(
      lines,
      string.format(
        "Worktree: %s (%s) — source workspace still shows pre-edit code (t child thread)",
        tostring(wt_name),
        tostring(wt_ref)
      )
    )
  end

  local snap = c.snapshot or { quote = c.quote, range = c.orig_range }
  table.insert(lines, string.format("Snapshot (L%s):", M.format_range(snap.range or c.range)))
  append_indented_lines(lines, snap.quote or "", "> ")
  table.insert(lines, "")

  append_remote_source(lines, c)
  append_messages(lines, c.messages)

  if type(c.draft_follow_up) == "string" and vim.trim(c.draft_follow_up) ~= "" then
    table.insert(lines, "")
    if c.confirmation == "resolved" then
      table.insert(lines, "Draft follow-up (preserved, reopen to edit/send):")
    else
      local sel_tag = c.selected and "selected" or "unselected"
      table.insert(lines, string.format("Draft follow-up (unsent, %s):", sel_tag))
    end
    append_indented_lines(lines, c.draft_follow_up, "  ")
  end

  return lines
end

---@param c PideComment
---@return string[]
function M.format_history_lines(c)
  local lines = {}
  local snap = c.snapshot or { quote = c.quote, range = c.orig_range }
  table.insert(lines, string.format("Snapshot (L%s):", M.format_range(snap.range or c.range)))
  append_indented_lines(lines, snap.quote or "", "> ")
  table.insert(lines, "")
  append_remote_source(lines, c)
  append_messages(lines, c.messages)
  return lines
end

local function wrapped_height(lines, width)
  local w = math.max(1, width)
  local total = 0
  for _, line in ipairs(lines or {}) do
    local dw = vim.fn.strdisplaywidth(line)
    total = total + math.max(1, math.ceil(dw / w))
  end
  return total
end

local function anchor_row(avail_h, cursor_winline, total_box_h)
  if avail_h - cursor_winline >= total_box_h then
    return cursor_winline
  end
  if cursor_winline - 1 >= total_box_h then
    return math.max(0, cursor_winline - 1 - total_box_h)
  end
  return math.max(0, math.min(cursor_winline, math.max(0, avail_h - total_box_h)))
end

---@class PideCommentFloatGeometryOpts
---@field win_width integer
---@field win_height integer
---@field screen_cols integer
---@field screen_lines integer
---@field cursor_winline integer
---@field lines string[]
---@field history_lines? string[]
---@field is_editor? boolean
---@field max_height? integer

---@param opts PideCommentFloatGeometryOpts
---@return table
function M.clamp_float_geometry(opts)
  local max_w = math.max(20, math.floor(opts.win_width * 0.7))
  local width = math.min(max_w, math.max(20, opts.screen_cols - 4))
  local screen_cap = math.max(3, opts.screen_lines - 4)
  local avail_h = math.min(math.max(3, opts.win_height), screen_cap)

  if opts.history_lines then
    local desired_edit_h = math.max(3, math.min(8, #(opts.lines or {}) + 1))
    local desired_hist_h = math.max(1, math.min(10, wrapped_height(opts.history_lines, width)))
    local content_budget = math.max(2, avail_h - 4)
    local max_edit_h = math.max(1, math.min(desired_edit_h, content_budget - 1))
    if desired_edit_h + desired_hist_h > content_budget then
      max_edit_h = math.max(1, math.min(desired_edit_h, math.ceil(content_budget / 2)))
    end
    local edit_h = math.max(1, math.min(desired_edit_h, max_edit_h))
    local hist_h = math.max(1, math.min(desired_hist_h, math.max(1, content_budget - edit_h)))
    local total_h = (hist_h + 2) + (edit_h + 2)
    local history_row = anchor_row(avail_h, opts.cursor_winline, total_h)
    return {
      width = width,
      history_height = hist_h,
      history_row = history_row,
      editor_height = edit_h,
      editor_row = history_row + hist_h + 2,
    }
  end

  local max_h = math.max(1, math.min(opts.max_height or 20, math.max(1, avail_h - 2)))
  local desired_h
  if opts.is_editor then
    desired_h = math.max(3, math.min(8, #(opts.lines or {}) + 1))
  else
    desired_h = math.max(3, wrapped_height(opts.lines, width))
  end
  local height = math.max(1, math.min(max_h, desired_h))
  return {
    width = width,
    height = height,
    row = anchor_row(avail_h, opts.cursor_winline, height + 2),
  }
end

return M
