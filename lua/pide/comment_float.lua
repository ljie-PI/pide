--- Unified anchored minimal floats for viewing, creating, editing, and following up on comments.
local comments = require("pide.comments")
local floats = require("pide.floats")
local pide = require("pide")
local send_keys = require("pide.send_keys")
local tabline = require("pide.tabline")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local RESOLVED_NOTICE = "Resolved — press R to Reopen before adding a follow-up"
local VIEW_FOOTER = "e edit/follow-up · r resolve · R reopen · t thread · Esc close"

local active_session = nil

local function leave_insert()
  -- Unconditional stopinsert clears both active Insert mode and pending startinsert! state.
  vim.cmd("stopinsert")
end

local function format_range(range)
  if range.start_line == range.end_line then
    return tostring(range.start_line)
  end
  return string.format("%d-%d", range.start_line, range.end_line)
end

local function format_location(file, side, range)
  local prefix = side == "base" and "Base:" or ""
  return string.format("%s%s:%s", prefix, file, format_range(range))
end

local function format_status(c)
  local status
  if c.confirmation == "resolved" then
    status = "Resolved"
  elseif c.persisted == "draft" then
    status = "Draft"
  elseif c.persisted == "dismissed" then
    status = "Dismissed"
  else
    status = "Pending"
  end
  if c.anchor ~= "anchored" then
    status = status .. " · " .. c.anchor
  end
  return status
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

local function build_view_lines(c)
  local lines = {}
  local loc = format_location(c.file, c.side, c.range)
  local header = string.format("[%s] %s (%s) · %s", c.id, loc, c.side, format_status(c))
  if c.target_label and c.target_label ~= "" then
    header = header .. " · " .. c.target_label
  elseif c.target_thread_id and c.target_thread_id ~= "" then
    header = header .. " · " .. c.target_thread_id
  end
  table.insert(lines, header)

  local snap = c.snapshot or { quote = c.quote, range = c.orig_range }
  table.insert(lines, string.format("Snapshot (L%s):", format_range(snap.range or c.range)))
  append_indented_lines(lines, snap.quote or "", "> ")
  table.insert(lines, "")

  append_messages(lines, c.messages)

  if type(c.draft_follow_up) == "string" and vim.trim(c.draft_follow_up) ~= "" then
    table.insert(lines, "")
    local sel_tag = c.selected and "selected" or "unselected"
    table.insert(lines, string.format("Draft follow-up (unsent, %s):", sel_tag))
    append_indented_lines(lines, c.draft_follow_up, "  ")
  end

  if c.confirmation == "resolved" then
    table.insert(lines, "")
    table.insert(lines, RESOLVED_NOTICE)
  end

  return lines
end

local function build_history_lines(c)
  local lines = {}
  local snap = c.snapshot or { quote = c.quote, range = c.orig_range }
  table.insert(lines, string.format("Snapshot (L%s):", format_range(snap.range or c.range)))
  append_indented_lines(lines, snap.quote or "", "> ")
  table.insert(lines, "")
  append_messages(lines, c.messages)
  return lines
end

local function float_width(origin_win)
  local win_w = vim.api.nvim_win_get_width(origin_win)
  local max_w = math.max(20, math.floor(win_w * 0.7))
  return math.min(max_w, math.max(20, vim.o.columns - 4))
end

local function wrapped_height(lines, width)
  local w = math.max(1, width)
  local total = 0
  for _, line in ipairs(lines) do
    local dw = vim.fn.strdisplaywidth(line)
    total = total + math.max(1, math.ceil(dw / w))
  end
  return total
end

local function compute_anchor_row(origin_win, total_height)
  local win_h = vim.api.nvim_win_get_height(origin_win)
  local cursor_winline = vim.api.nvim_win_call(origin_win, function()
    return vim.fn.winline()
  end)
  if win_h - cursor_winline >= total_height then
    return cursor_winline
  end
  if cursor_winline - 1 >= total_height then
    return math.max(0, cursor_winline - 1 - total_height)
  end
  return math.max(0, math.min(cursor_winline, math.max(0, win_h - total_height)))
end

local function apply_wrap_opts(win)
  if win and vim.api.nvim_win_is_valid(win) then
    vim.wo[win].wrap = true
    vim.wo[win].linebreak = true
  end
end

local function resolve_workspace_for_buffer(buf)
  if vim.b[buf].pide_ws_id then
    local explicit = workspace.get(vim.b[buf].pide_ws_id)
    if explicit then
      return explicit
    end
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if name ~= "" then
    local best = nil
    local best_len = -1
    for _, ws in ipairs(workspace.list()) do
      if util.is_path_within(name, ws.root) and #ws.root > best_len then
        best = ws
        best_len = #ws.root
      end
    end
    if best then
      return best
    end
  end
  local active_id = tabline.active_ws_id()
  return (active_id and workspace.get(active_id)) or workspace.current()
end

local function resolve_origin_win(explicit_win)
  if explicit_win and vim.api.nvim_win_is_valid(explicit_win) then
    return explicit_win
  end
  return vim.api.nvim_get_current_win()
end

---@param opts? { restore_focus?: boolean }
function M.close(opts)
  local session = active_session
  if session then
    session.close(opts)
  end
end

---@return table|nil
function M.current()
  if active_session and active_session.is_open() then
    return active_session
  end
  return nil
end

---@param comment_id string
---@param opts? { origin_win?: integer }
---@return table|nil, string|nil
function M.open_view(comment_id, opts)
  opts = opts or {}
  local c = comments.get(comment_id)
  if not c then
    return nil, "unknown comment: " .. tostring(comment_id)
  end

  M.close({ restore_focus = false })
  local origin_win = resolve_origin_win(opts.origin_win)
  if vim.api.nvim_get_current_win() ~= origin_win then
    pcall(vim.api.nvim_set_current_win, origin_win)
  end

  local width = float_width(origin_win)
  local lines = build_view_lines(c)
  local max_h = math.max(5, math.min(20, vim.o.lines - 6))
  local height = math.min(max_h, math.max(3, wrapped_height(lines, width)))
  local row = compute_anchor_row(origin_win, height + 2)

  local loc = format_location(c.file, c.side, c.range)
  local title = string.format("[%s] %s · %s", c.id, loc, format_status(c))

  local session
  local handle = floats.open_anchored({
    relative = "win",
    win = origin_win,
    row = row,
    col = 0,
    lines = lines,
    width = width,
    height = height,
    title = title,
    footer = VIEW_FOOTER,
    focus = true,
    modifiable = false,
    on_close = function()
      if active_session == session then
        active_session = nil
      end
    end,
  })
  apply_wrap_opts(handle.win)

  session = {
    mode = "view",
    comment_id = c.id,
    win = handle.win,
    buf = handle.buf,
    origin_win = origin_win,
    is_open = handle.is_open,
    close = function(close_opts)
      handle.close(close_opts)
    end,
  }
  active_session = session

  local map_opts = { buffer = handle.buf, silent = true, nowait = true }
  local function close_view()
    session.close({ restore_focus = true })
  end

  vim.keymap.set("n", "<Esc>", close_view, map_opts)
  vim.keymap.set("n", "q", close_view, map_opts)

  vim.keymap.set("n", "e", function()
    local cur = comments.get(comment_id)
    if not cur then
      close_view()
      return
    end
    if cur.confirmation == "resolved" then
      util.notify(RESOLVED_NOTICE, vim.log.levels.INFO)
      return
    end
    if cur.persisted == "dismissed" then
      util.notify("Dismissed comment cannot be edited", vim.log.levels.INFO)
      return
    end
    session.close({ restore_focus = true })
    M.open_editor({ comment_id = cur.id, origin_win = origin_win })
  end, map_opts)

  vim.keymap.set("n", "r", function()
    local updated, err = comments.set_resolved(comment_id)
    if not updated then
      util.notify("Resolve failed: " .. tostring(err), vim.log.levels.WARN)
      return
    end
    M.open_view(comment_id, { origin_win = origin_win })
  end, map_opts)

  vim.keymap.set("n", "R", function()
    local updated, err = comments.reopen(comment_id)
    if not updated then
      util.notify("Reopen failed: " .. tostring(err), vim.log.levels.WARN)
      return
    end
    M.open_view(comment_id, { origin_win = origin_win })
  end, map_opts)

  vim.keymap.set("n", "t", function()
    local cur = comments.get(comment_id)
    local target_tid = cur and cur.target_thread_id or nil
    session.close({ restore_focus = false })
    local _, err = tabline.open_thread(target_tid)
    if err then
      util.notify("Failed to open thread: " .. tostring(err), vim.log.levels.WARN)
    end
  end, map_opts)

  return session, nil
end

local function prepare_editor_spec(opts)
  if opts.comment_id then
    local c = comments.get(opts.comment_id)
    if not c then
      return nil, "unknown comment: " .. tostring(opts.comment_id)
    end
    if c.confirmation == "resolved" then
      return { redirect_resolved = c.id }, nil
    end
    if c.persisted == "dismissed" then
      return nil, "cannot edit dismissed comment"
    end
    local loc = format_location(c.file, c.side, c.range)
    if c.persisted == "draft" then
      local first_text = c.messages[1] and c.messages[1].text or ""
      return {
        mode = "edit_draft",
        comment = c,
        title = string.format("Edit [%s] · %s", c.id, loc),
        initial_lines = vim.split(first_text, "\n", { plain = true }),
      },
        nil
    end
    local initial = type(c.draft_follow_up) == "string" and c.draft_follow_up or ""
    return {
      mode = "follow_up",
      comment = c,
      title = string.format("[%s] Follow-up draft", c.id),
      history_title = string.format("[%s] History (read-only) · %s", c.id, loc),
      history_lines = build_history_lines(c),
      initial_lines = vim.split(initial, "\n", { plain = true }),
    },
      nil
  end

  local buf = (opts.buf and vim.api.nvim_buf_is_valid(opts.buf)) and opts.buf
    or vim.api.nvim_get_current_buf()
  local ws = opts.ws_id and workspace.get(opts.ws_id) or resolve_workspace_for_buffer(buf)
  if not ws then
    return nil, "no active workspace"
  end
  local raw_file = opts.file or vim.b[buf].pide_diff_file or vim.api.nvim_buf_get_name(buf)
  local rel_file = comments.relative_path(ws.root, raw_file)
  if not rel_file then
    return nil, "buffer is not a workspace file"
  end
  local side = opts.side or vim.b[buf].pide_diff_side or "modified"
  local source_type = opts.source_type or (vim.b[buf].pide_diff_side and "diff" or "file")
  local start_line = opts.start_line or vim.api.nvim_win_get_cursor(0)[1]
  local end_line = opts.end_line or start_line
  if start_line > end_line then
    start_line, end_line = end_line, start_line
  end
  local loc = format_location(rel_file, side, { start_line = start_line, end_line = end_line })
  return {
    mode = "new",
    ws_id = ws.id,
    buf = buf,
    file = rel_file,
    side = side,
    source_type = source_type,
    base_ref = opts.base_ref,
    start_line = start_line,
    end_line = end_line,
    title = string.format("New Comment · %s", loc),
    initial_lines = opts.initial and vim.split(opts.initial, "\n", { plain = true }) or { "" },
  },
    nil
end

---@param opts? table
---@return table|nil, string|nil
function M.open_editor(opts)
  opts = opts or {}
  local origin_win = resolve_origin_win(opts.origin_win)
  local spec, spec_err = prepare_editor_spec(opts)
  if not spec then
    util.notify("Comment editor failed: " .. tostring(spec_err), vim.log.levels.WARN)
    return nil, spec_err
  end
  if spec.redirect_resolved then
    util.notify(RESOLVED_NOTICE, vim.log.levels.INFO)
    return M.open_view(spec.redirect_resolved, { origin_win = origin_win })
  end

  M.close({ restore_focus = false })
  if vim.api.nvim_get_current_win() ~= origin_win then
    pcall(vim.api.nvim_set_current_win, origin_win)
  end

  local resolved_keys = send_keys.resolve_or_default(pide.config.keys)
  local footer = string.format("%s save · Esc cancel", send_keys.format_hint(resolved_keys))
  local width = float_width(origin_win)
  local edit_h = math.max(3, math.min(8, math.max(3, #spec.initial_lines + 1)))

  local history_handle = nil
  local editor_handle = nil
  local session = nil
  local closing = false

  local function close_pair(close_opts)
    if closing then
      return
    end
    closing = true
    close_opts = close_opts or {}
    leave_insert()
    if active_session == session then
      active_session = nil
    end
    if history_handle then
      history_handle.close({ restore_focus = false })
    end
    if editor_handle then
      editor_handle.close({ restore_focus = close_opts.restore_focus ~= false })
    end
  end

  local editor_row
  if spec.mode == "follow_up" then
    -- Keep read-only history in a separate minimal float above the editable scratch pane so
    -- historical messages[] cannot be mutated or corrupted while editing multi-line follow-ups.
    local avail_h = math.max(8, vim.o.lines - 6)
    local max_hist_h = math.max(3, math.min(10, avail_h - edit_h - 4))
    local hist_h = math.min(max_hist_h, math.max(2, wrapped_height(spec.history_lines, width)))
    local top_row = compute_anchor_row(origin_win, (hist_h + 2) + (edit_h + 2))
    editor_row = top_row + hist_h + 2

    history_handle = floats.open_anchored({
      relative = "win",
      win = origin_win,
      row = top_row,
      col = 0,
      lines = spec.history_lines,
      width = width,
      height = hist_h,
      title = spec.history_title,
      focus = false,
      modifiable = false,
      on_close = function()
        close_pair({ restore_focus = false })
      end,
    })
    apply_wrap_opts(history_handle.win)
  else
    editor_row = compute_anchor_row(origin_win, edit_h + 2)
  end

  editor_handle = floats.open_anchored({
    relative = "win",
    win = origin_win,
    row = editor_row,
    col = 0,
    lines = spec.initial_lines,
    width = width,
    height = edit_h,
    title = spec.title,
    footer = footer,
    focus = true,
    modifiable = true,
    on_close = function()
      close_pair({ restore_focus = false })
    end,
  })
  apply_wrap_opts(editor_handle.win)

  local last_line = #spec.initial_lines
  local last_col = #(spec.initial_lines[last_line] or "")
  pcall(vim.api.nvim_win_set_cursor, editor_handle.win, { last_line, last_col })

  local function save()
    if not editor_handle.is_open() then
      return nil, "closed"
    end
    local raw_lines = vim.api.nvim_buf_get_lines(editor_handle.buf, 0, -1, false)
    local text = vim.trim(table.concat(raw_lines, "\n"))
    if text == "" then
      util.notify("Comment text cannot be empty", vim.log.levels.WARN)
      return nil, "comment text cannot be empty"
    end

    local saved, err
    if spec.mode == "new" then
      saved, err = comments.create_comment({
        ws_id = spec.ws_id,
        buf = spec.buf,
        file = spec.file,
        start_line = spec.start_line,
        end_line = spec.end_line,
        text = text,
        source_type = spec.source_type,
        side = spec.side,
        base_ref = spec.base_ref,
      })
    elseif spec.mode == "edit_draft" then
      saved, err = comments.edit_draft(spec.comment.id, text)
    else
      saved, err = comments.set_follow_up(spec.comment.id, text)
    end

    if not saved then
      util.notify("Failed to save comment: " .. tostring(err), vim.log.levels.WARN)
      return nil, err
    end

    close_pair({ restore_focus = true })
    return M.open_view(saved.id, { origin_win = origin_win })
  end

  local function cancel()
    close_pair({ restore_focus = true })
  end

  -- ADR-0004: bind default send key + unconditional fallback; insert <CR> stays a native newline.
  send_keys.bind_composer(editor_handle.buf, pide.config.keys, save)
  vim.keymap.set(
    { "n", "i" },
    "<Esc>",
    cancel,
    { buffer = editor_handle.buf, silent = true, nowait = true }
  )
  if history_handle then
    local hist_map = { buffer = history_handle.buf, silent = true, nowait = true }
    vim.keymap.set("n", "<Esc>", cancel, hist_map)
    vim.keymap.set("n", "q", cancel, hist_map)
  end

  session = {
    mode = spec.mode,
    comment_id = spec.comment and spec.comment.id or nil,
    win = editor_handle.win,
    buf = editor_handle.buf,
    history_win = history_handle and history_handle.win or nil,
    history_buf = history_handle and history_handle.buf or nil,
    origin_win = origin_win,
    save = save,
    cancel = cancel,
    is_open = function()
      return editor_handle.is_open()
    end,
    close = close_pair,
  }
  active_session = session

  vim.cmd("startinsert!")
  return session, nil
end

---@class PideCommentCursorCtx
---@field origin_win? integer
---@field buf? integer
---@field start_line? integer
---@field end_line? integer
---@field visual? boolean

---@param ctx? PideCommentCursorCtx
---@return table|nil, string|nil
function M.open_at_cursor(ctx)
  ctx = ctx or {}
  local origin_win = resolve_origin_win(ctx.origin_win)
  if vim.api.nvim_get_current_win() ~= origin_win then
    pcall(vim.api.nvim_set_current_win, origin_win)
  end

  local buf = (ctx.buf and vim.api.nvim_buf_is_valid(ctx.buf)) and ctx.buf
    or vim.api.nvim_win_get_buf(origin_win)
  local ws = resolve_workspace_for_buffer(buf)
  if not ws then
    util.notify("No active Pide workspace for comment", vim.log.levels.WARN)
    return nil, "no active workspace"
  end

  local raw_file = vim.b[buf].pide_diff_file or vim.api.nvim_buf_get_name(buf)
  local rel_file = comments.relative_path(ws.root, raw_file)
  if not rel_file then
    util.notify("Current buffer is not a workspace file", vim.log.levels.WARN)
    return nil, "buffer is not a workspace file"
  end

  local start_line = ctx.start_line or vim.api.nvim_win_get_cursor(origin_win)[1]
  local end_line = ctx.end_line or start_line
  if start_line > end_line then
    start_line, end_line = end_line, start_line
  end
  local side = vim.b[buf].pide_diff_side or "modified"
  local source_type = vim.b[buf].pide_diff_side and "diff" or "file"

  local existing = comments.find_at_line(ws.id, rel_file, start_line, { side = side })
  if not existing then
    return M.open_editor({
      ws_id = ws.id,
      buf = buf,
      file = rel_file,
      start_line = start_line,
      end_line = end_line,
      side = side,
      source_type = source_type,
      origin_win = origin_win,
    })
  end

  if existing.confirmation == "resolved" then
    return M.open_view(existing.id, { origin_win = origin_win })
  end

  if existing.persisted == "draft" then
    return M.open_editor({ comment_id = existing.id, origin_win = origin_win })
  end

  if
    existing.persisted == "sent"
    and type(existing.draft_follow_up) == "string"
    and vim.trim(existing.draft_follow_up) ~= ""
  then
    return M.open_editor({ comment_id = existing.id, origin_win = origin_win })
  end

  return M.open_view(existing.id, { origin_win = origin_win })
end

function M.reset()
  M.close({ restore_focus = false })
  active_session = nil
end

return M
