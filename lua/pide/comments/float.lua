--- Unified anchored minimal floats for viewing, creating, editing, and following up on comments.
local comment_format = require("pide.comments.format")
local comment_state = require("pide.comments.state")
local config = require("pide.config")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local active_session = nil

local function apply_wrap_opts(win)
  if win and vim.api.nvim_win_is_valid(win) then
    vim.wo[win].wrap = true
    vim.wo[win].linebreak = true
  end
end

local function resolve_origin_win(explicit_win)
  if explicit_win and vim.api.nvim_win_is_valid(explicit_win) then
    return explicit_win
  end
  return vim.api.nvim_get_current_win()
end

local function compute_geometry(origin_win, extra)
  local cursor_winline = vim.api.nvim_win_call(origin_win, function()
    return vim.fn.winline()
  end)
  return comment_format.clamp_float_geometry(vim.tbl_extend("force", {
    win_width = vim.api.nvim_win_get_width(origin_win),
    win_height = vim.api.nvim_win_get_height(origin_win),
    screen_cols = vim.o.columns,
    screen_lines = vim.o.lines,
    cursor_winline = cursor_winline,
  }, extra))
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

---@return boolean
function M.save_active()
  local session = M.current()
  if not session or type(session.save) ~= "function" then
    return false
  end
  local cur_win = vim.api.nvim_get_current_win()
  local cur_buf = vim.api.nvim_get_current_buf()
  local in_editor = cur_win == session.win
    or cur_buf == session.buf
    or (session.history_win ~= nil and cur_win == session.history_win)
  if not in_editor then
    return false
  end
  session.save()
  return true
end

---@param comment_id string
---@param opts? { origin_win?: integer, ws_id?: string }
---@return table|nil, string|nil
function M.open_view(comment_id, opts)
  opts = opts or {}
  local c = comment_state.get(comment_id, opts.ws_id)
  if not c then
    return nil, "unknown comment: " .. tostring(comment_id)
  end
  local ws_id = c.workspace_id

  M.close({ restore_focus = false })
  local origin_win = resolve_origin_win(opts.origin_win)
  if vim.api.nvim_get_current_win() ~= origin_win then
    pcall(vim.api.nvim_set_current_win, origin_win)
  end

  local lines = comment_format.format_view_lines(c)
  local geom = compute_geometry(origin_win, { lines = lines, is_editor = false })
  local loc = comment_format.format_location(c.file, c.side, c.range)
  local title = string.format("[%s] %s · %s", c.id, loc, comment_format.format_status(c))

  local session
  local handle = ui.floats.open_anchored({
    relative = "win",
    win = origin_win,
    row = geom.row,
    col = 0,
    lines = lines,
    width = geom.width,
    height = geom.height,
    title = title,
    footer = comment_format.format_view_footer(c),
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
    ws_id = ws_id,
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
    local cur = comment_state.get(comment_id, ws_id)
    if not cur then
      close_view()
      return
    end
    if cur.confirmation == "resolved" then
      util.notify(comment_format.RESOLVED_NOTICE, vim.log.levels.INFO)
      return
    end
    if cur.persisted == "dismissed" then
      util.notify("Dismissed comment cannot be edited", vim.log.levels.INFO)
      return
    end
    local rt_status = comment_state.inflight_status(cur)
    if rt_status then
      util.notify(
        string.format("Comment is %s; wait for reply or withdraw from Queue Shelf", rt_status),
        vim.log.levels.WARN
      )
      return
    end
    session.close({ restore_focus = true })
    M.open_editor({ comment_id = cur.id, ws_id = ws_id, origin_win = origin_win })
  end, map_opts)

  vim.keymap.set("n", "r", function()
    local updated, err = comment_state.set_resolved(comment_id, ws_id)
    if not updated then
      util.notify("Resolve failed: " .. tostring(err), vim.log.levels.WARN)
      return
    end
    M.open_view(comment_id, { ws_id = ws_id, origin_win = origin_win })
  end, map_opts)

  vim.keymap.set("n", "R", function()
    local updated, err = comment_state.reopen(comment_id, ws_id)
    if not updated then
      util.notify("Reopen failed: " .. tostring(err), vim.log.levels.WARN)
      return
    end
    M.open_view(comment_id, { ws_id = ws_id, origin_win = origin_win })
  end, map_opts)

  vim.keymap.set("n", "t", function()
    local cur = comment_state.get(comment_id, ws_id)
    local target_tid = (
      cur
      and type(cur.review_closure) == "table"
      and cur.review_closure.child_thread_id
    )
      or (cur and cur.target_thread_id)
      or nil
    session.close({ restore_focus = true })
    local _, err = ui.open_thread(target_tid)
    if err then
      util.notify("Failed to open thread: " .. tostring(err), vim.log.levels.WARN)
    end
  end, map_opts)

  return session, nil
end

local function prepare_editor_spec(opts)
  if opts.comment_id then
    local c = comment_state.get(opts.comment_id, opts.ws_id)
    if not c then
      return nil, "unknown comment: " .. tostring(opts.comment_id)
    end
    if c.confirmation == "resolved" then
      return { redirect_resolved = c.id, ws_id = c.workspace_id }, nil
    end
    if c.persisted == "dismissed" then
      return nil, "cannot edit dismissed comment"
    end
    if comment_state.inflight_status(c) then
      return nil, "cannot edit follow-up while queued or processing"
    end
    local loc = comment_format.format_location(c.file, c.side, c.range)
    if c.persisted == "draft" then
      local first_text = c.messages[1] and c.messages[1].text or ""
      return {
        mode = "edit_draft",
        comment = c,
        ws_id = c.workspace_id,
        title = string.format("Edit [%s] · %s", c.id, loc),
        initial_lines = vim.split(first_text, "\n", { plain = true }),
      },
        nil
    end
    local initial = type(c.draft_follow_up) == "string" and c.draft_follow_up or ""
    return {
      mode = "follow_up",
      comment = c,
      ws_id = c.workspace_id,
      title = string.format("[%s] Follow-up draft", c.id),
      history_title = string.format("[%s] History (read-only) · %s", c.id, loc),
      history_lines = comment_format.format_history_lines(c),
      initial_lines = vim.split(initial, "\n", { plain = true }),
    },
      nil
  end

  local buf = (opts.buf and vim.api.nvim_buf_is_valid(opts.buf)) and opts.buf
    or vim.api.nvim_get_current_buf()
  local buf_ctx, ctx_err = workspace.resolve_buffer_context(buf)

  local target_ws_id = opts.ws_id
  if target_ws_id == nil and buf_ctx and buf_ctx.ws then
    target_ws_id = buf_ctx.ws.id
  end
  local ws, ws_err = workspace.resolve(target_ws_id)
  if not ws then
    return nil, opts.ws_id ~= nil and ws_err or (ctx_err or ws_err)
  end

  local rel_file
  if opts.file then
    rel_file = workspace.relative_path(ws.root, opts.file)
  elseif buf_ctx then
    rel_file = buf_ctx.file
  end
  if not rel_file then
    return nil, ctx_err or "buffer is not a workspace file"
  end

  local side = opts.side or (buf_ctx and buf_ctx.side) or "modified"
  local source_type = opts.source_type or (buf_ctx and buf_ctx.source_type) or "file"
  local start_line = opts.start_line or vim.api.nvim_win_get_cursor(0)[1]
  local end_line = opts.end_line or start_line
  if start_line > end_line then
    start_line, end_line = end_line, start_line
  end
  local loc =
    comment_format.format_location(rel_file, side, { start_line = start_line, end_line = end_line })
  return {
    mode = "new",
    ws_id = ws.id,
    buf = buf,
    file = rel_file,
    side = side,
    source_type = source_type,
    base_ref = opts.base_ref or (buf_ctx and buf_ctx.base_ref),
    target_ref = opts.target_ref or (buf_ctx and buf_ctx.target_ref),
    head_ref = opts.head_ref or (buf_ctx and buf_ctx.head_ref),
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
    util.notify(comment_format.RESOLVED_NOTICE, vim.log.levels.INFO)
    return M.open_view(spec.redirect_resolved, { ws_id = spec.ws_id, origin_win = origin_win })
  end

  M.close({ restore_focus = false })
  if vim.api.nvim_get_current_win() ~= origin_win then
    pcall(vim.api.nvim_set_current_win, origin_win)
  end

  local resolved_keys = ui.send_keys.resolve_or_default(config.get().keys)
  local footer = string.format("%s save · Esc cancel", ui.send_keys.format_hint(resolved_keys))
  local geom = compute_geometry(origin_win, {
    lines = spec.initial_lines,
    history_lines = spec.mode == "follow_up" and spec.history_lines or nil,
    is_editor = true,
  })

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
    ui.floats.leave_insert()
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

  if spec.mode == "follow_up" then
    -- Keep read-only history in a separate minimal float above the editable scratch pane so
    -- historical messages[] cannot be mutated or corrupted while editing multi-line follow-ups.
    history_handle = ui.floats.open_anchored({
      relative = "win",
      win = origin_win,
      row = geom.history_row,
      col = 0,
      lines = spec.history_lines,
      width = geom.width,
      height = geom.history_height,
      title = spec.history_title,
      focus = false,
      modifiable = false,
      on_close = function()
        close_pair({ restore_focus = false })
      end,
    })
    apply_wrap_opts(history_handle.win)
  end

  editor_handle = ui.floats.open_anchored({
    relative = "win",
    win = origin_win,
    row = spec.mode == "follow_up" and geom.editor_row or geom.row,
    col = 0,
    lines = spec.initial_lines,
    width = geom.width,
    height = spec.mode == "follow_up" and geom.editor_height or geom.height,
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
      saved, err = comment_state.create_comment({
        ws_id = spec.ws_id,
        buf = spec.buf,
        file = spec.file,
        start_line = spec.start_line,
        end_line = spec.end_line,
        text = text,
        source_type = spec.source_type,
        side = spec.side,
        base_ref = spec.base_ref,
        target_ref = spec.target_ref,
        head_ref = spec.head_ref,
      })
    elseif spec.mode == "edit_draft" then
      saved, err = comment_state.edit_draft(spec.comment.id, text, spec.ws_id)
    else
      saved, err = comment_state.set_follow_up(spec.comment.id, text, spec.ws_id)
    end

    if not saved then
      util.notify("Failed to save comment: " .. tostring(err), vim.log.levels.WARN)
      return nil, err
    end

    close_pair({ restore_focus = true })
    return M.open_view(saved.id, { ws_id = saved.workspace_id, origin_win = origin_win })
  end

  local function cancel()
    close_pair({ restore_focus = true })
  end

  local _, key_err = ui.send_keys.bind_composer(editor_handle.buf, config.get().keys, save)
  if key_err then
    util.notify(key_err .. " (using safe defaults)", vim.log.levels.WARN)
  end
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
    ws_id = spec.ws_id,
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
  local buf_ctx, ctx_err = workspace.resolve_buffer_context(buf)
  if not buf_ctx then
    util.notify("Comment unavailable: " .. tostring(ctx_err), vim.log.levels.WARN)
    return nil, ctx_err
  end

  local start_line = ctx.start_line or vim.api.nvim_win_get_cursor(origin_win)[1]
  local end_line = ctx.end_line or start_line
  if start_line > end_line then
    start_line, end_line = end_line, start_line
  end

  local find_opts = {
    side = buf_ctx.side,
    match_target_ref = buf_ctx.side == "modified",
    target_ref = buf_ctx.target_ref,
  }
  local existing
  if ctx.visual == true and start_line ~= end_line then
    local _, matches =
      comment_state.find_at_line(buf_ctx.ws.id, buf_ctx.file, start_line, find_opts)
    for _, c in ipairs(matches) do
      if c.range.start_line == start_line and c.range.end_line == end_line then
        if
          not existing or (existing.confirmation == "resolved" and c.confirmation ~= "resolved")
        then
          existing = c
        end
      end
    end
  else
    existing = comment_state.find_at_line(buf_ctx.ws.id, buf_ctx.file, start_line, find_opts)
  end

  if not existing then
    return M.open_editor({
      ws_id = buf_ctx.ws.id,
      buf = buf,
      file = buf_ctx.file,
      start_line = start_line,
      end_line = end_line,
      side = buf_ctx.side,
      source_type = buf_ctx.source_type,
      base_ref = buf_ctx.base_ref,
      target_ref = buf_ctx.target_ref,
      head_ref = buf_ctx.head_ref,
      origin_win = origin_win,
    })
  end

  if existing.confirmation == "resolved" then
    util.notify(comment_format.RESOLVED_NOTICE, vim.log.levels.INFO)
    return M.open_view(existing.id, { ws_id = buf_ctx.ws.id, origin_win = origin_win })
  end

  if existing.persisted == "draft" then
    return M.open_editor({
      comment_id = existing.id,
      ws_id = buf_ctx.ws.id,
      origin_win = origin_win,
    })
  end

  if
    existing.persisted == "sent"
    and not comment_state.inflight_status(existing)
    and type(existing.draft_follow_up) == "string"
    and vim.trim(existing.draft_follow_up) ~= ""
  then
    return M.open_editor({
      comment_id = existing.id,
      ws_id = buf_ctx.ws.id,
      origin_win = origin_win,
    })
  end

  return M.open_view(existing.id, { ws_id = buf_ctx.ws.id, origin_win = origin_win })
end

function M.reset()
  M.close({ restore_focus = false })
  active_session = nil
end

return M
