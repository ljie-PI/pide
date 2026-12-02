---@class PideCommentRange
---@field start_line integer
---@field end_line integer

---@class PideCommentSnapshot
---@field quote string
---@field hash string
---@field range PideCommentRange

---@class PideCommentMessage
---@field role "user"|"agent"
---@field text string
---@field turn_ref string|nil
---@field ts integer

---@class PideComment
---@field id string
---@field workspace_id string
---@field file string
---@field source_type "file"|"diff"|"plan"
---@field side "modified"|"base"
---@field base_ref string|nil
---@field range PideCommentRange
---@field orig_range PideCommentRange
---@field quote string
---@field hash string
---@field snapshot PideCommentSnapshot
---@field basis string
---@field anchor "anchored"|"moved"|"outdated"
---@field persisted "draft"|"sent"|"dismissed"
---@field confirmation "pending"|"resolved"|nil
---@field messages PideCommentMessage[]
---@field draft_follow_up string|nil
---@field selected boolean
---@field target_thread_id string|nil
---@field target_label string|nil

---@class PideCommentMarkSentOpts
---@field target_thread_id? string
---@field target_label? string
---@field turn_ref? string
---@field ts? integer

---@class PideCommentFindOpts
---@field side? "modified"|"base"
---@field source_type? "file"|"diff"|"plan"
---@field include_dismissed? boolean

--- Multi-turn `[C-<id>]` Comment data model, immutability, and `.pide/comments.json` store.
local fs = require("pide.fs")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local COMMENTS_FILE = "comments.json"
local VALID_SOURCE_TYPES = { file = true, diff = true, plan = true }
local VALID_SIDES = { modified = true, base = true }
local VALID_ANCHORS = { anchored = true, moved = true, outdated = true }
local VALID_PERSISTED = { draft = true, sent = true, dismissed = true }
local VALID_ROLES = { user = true, agent = true }

local comments = {}
local comment_order = {}
local next_seq = 0
local change_listeners = {}

local function nil_if_json_null(v)
  if v == nil or v == vim.NIL then
    return nil
  end
  return v
end

local function copy_range(r)
  return {
    start_line = r.start_line,
    end_line = r.end_line,
  }
end

local function is_ws_read_only(ws)
  return not ws or ws.read_only == true or not ws.store or ws.store.read_only or ws.store.closed
end

local function emit_change(ev)
  for _, fn in ipairs(vim.list_slice(change_listeners)) do
    pcall(fn, ev)
  end
end

local function parse_comment_seq(id)
  if type(id) ~= "string" then
    return nil
  end
  local num = id:match("^C%-(%d+)$")
  return num and tonumber(num) or nil
end

local function next_comment_id()
  next_seq = next_seq + 1
  while comments["C-" .. tostring(next_seq)] do
    next_seq = next_seq + 1
  end
  return "C-" .. tostring(next_seq)
end

local function lines_from_text(raw)
  local normalized = (raw or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  if normalized == "" then
    return { "" }
  end
  if vim.endswith(normalized, "\n") then
    normalized = normalized:sub(1, -2)
  end
  return vim.split(normalized, "\n", { plain = true })
end

-- Trailing LF on non-empty basis keeps vim.text.diff from treating the last line as modified
-- when lines are appended at EOF (ADR-0003).
local function build_basis(lines)
  if #lines == 0 or (#lines == 1 and lines[1] == "") then
    return ""
  end
  return table.concat(lines, "\n") .. "\n"
end

local function normalize_possibly_new_path(path)
  local expanded = util.expand_path(path)
  local real = vim.uv.fs_realpath(expanded)
  if real then
    return real
  end
  local parent = vim.fn.fnamemodify(expanded, ":h")
  local tail = vim.fn.fnamemodify(expanded, ":t")
  local real_parent = vim.uv.fs_realpath(parent)
  if real_parent and tail ~= "" then
    return real_parent == "/" and ("/" .. tail) or (real_parent .. "/" .. tail)
  end
  return expanded
end

---@param ws_root string
---@param path string|nil
---@return string|nil
function M.relative_path(ws_root, path)
  if type(path) ~= "string" or vim.trim(path) == "" then
    return nil
  end
  local real_root = util.normalize_path(ws_root)
  local candidate = path
  if not vim.startswith(candidate, "/") then
    candidate = candidate:gsub("^%./", "")
    candidate = real_root .. "/" .. candidate
  end
  local real_path = normalize_possibly_new_path(candidate)
  if not util.is_normalized_path_within(real_path, real_root) or real_path == real_root then
    return nil
  end
  if real_root == "/" then
    return real_path:sub(2)
  end
  return real_path:sub(#real_root + 2)
end

local function find_loaded_buffer(abs_path)
  local target = normalize_possibly_new_path(abs_path)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) then
      if vim.bo[buf].buftype == "" and vim.b[buf].pide_diff_side ~= "base" then
        local name = vim.api.nvim_buf_get_name(buf)
        if name ~= "" and normalize_possibly_new_path(name) == target then
          return buf
        end
      end
    end
  end
  return nil
end

local function read_buffer_lines(buf)
  local raw_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local out = {}
  for i, line in ipairs(raw_lines) do
    out[i] = line:gsub("\r$", "")
  end
  return #out > 0 and out or { "" }
end

local function read_source_lines(ws, rel_path, side, base_ref, explicit_buf)
  if explicit_buf and vim.api.nvim_buf_is_valid(explicit_buf) then
    if vim.api.nvim_buf_is_loaded(explicit_buf) then
      return read_buffer_lines(explicit_buf)
    end
  end
  if side == "base" then
    if base_ref then
      local out = util.run_git(ws.root, { "show", base_ref .. ":" .. rel_path })
      if out then
        return lines_from_text(out)
      end
    end
    return { "" }
  end
  -- Dirty buffer lines always beat disk content (ADR-0003).
  local abs_path = ws.root .. "/" .. rel_path
  local loaded_buf = find_loaded_buffer(abs_path)
  if loaded_buf then
    return read_buffer_lines(loaded_buf)
  end
  local disk_raw = fs.read_file(abs_path)
  if disk_raw then
    return lines_from_text(disk_raw)
  end
  return { "" }
end

local function resolve_base_ref(ws_root, requested_ref)
  local args = requested_ref and { "rev-parse", "--verify", requested_ref .. "^{commit}" }
    or { "rev-parse", "HEAD" }
  local out = util.run_git(ws_root, args)
  if not out then
    return nil
  end
  local sha = vim.trim(out)
  if sha == "" or sha == "HEAD" then
    return nil
  end
  return sha
end

local function serialize_comment(c)
  local msgs = {}
  for _, msg in ipairs(c.messages or {}) do
    table.insert(msgs, {
      role = msg.role,
      text = msg.text,
      turn_ref = msg.turn_ref,
      ts = msg.ts,
    })
  end
  return {
    id = c.id,
    workspace_id = c.workspace_id,
    file = c.file,
    source_type = c.source_type,
    side = c.side,
    base_ref = c.base_ref,
    range = copy_range(c.range),
    orig_range = copy_range(c.orig_range),
    quote = c.quote,
    hash = c.hash,
    snapshot = {
      quote = c.snapshot.quote,
      hash = c.snapshot.hash,
      range = copy_range(c.snapshot.range),
    },
    basis = c.basis,
    anchor = c.anchor,
    persisted = c.persisted,
    confirmation = c.confirmation,
    messages = msgs,
    draft_follow_up = c.draft_follow_up,
    selected = c.selected == true,
    target_thread_id = c.target_thread_id,
    target_label = c.target_label,
  }
end

local function comments_in_workspace(ws_id)
  local list = {}
  local max_ws_seq = 0
  for _, id in ipairs(comment_order) do
    local c = comments[id]
    if c and c.workspace_id == ws_id then
      table.insert(list, serialize_comment(c))
      local seq = parse_comment_seq(c.id)
      if seq and seq > max_ws_seq then
        max_ws_seq = seq
      end
    end
  end
  return list, max_ws_seq
end

local function persist_workspace(ws)
  if is_ws_read_only(ws) then
    return false, "read_only"
  end
  local items, max_ws_seq = comments_in_workspace(ws.id)
  local payload = {
    version = 1,
    next_seq = math.max(next_seq, max_ws_seq),
    comments = items,
  }
  return ws.store:write_json(COMMENTS_FILE, payload, { sync = true })
end

local function resolve_writable_comment(id)
  local c = comments[id]
  if not c then
    return nil, nil, "unknown comment: " .. tostring(id)
  end
  local ws = workspace.get(c.workspace_id)
  if is_ws_read_only(ws) then
    return nil, nil, "read_only"
  end
  return c, ws, nil
end

local function normalize_restored_comment(ws, raw, id)
  local raw_range = type(raw.range) == "table" and raw.range or { start_line = 1, end_line = 1 }
  local range = {
    start_line = math.max(1, math.floor(tonumber(raw_range.start_line) or 1)),
    end_line = math.max(
      1,
      math.floor(tonumber(raw_range.end_line) or tonumber(raw_range.start_line) or 1)
    ),
  }
  if range.start_line > range.end_line then
    range.start_line, range.end_line = range.end_line, range.start_line
  end

  local raw_orig = type(raw.orig_range) == "table" and raw.orig_range or range
  local orig_range = {
    start_line = math.max(1, math.floor(tonumber(raw_orig.start_line) or range.start_line)),
    end_line = math.max(1, math.floor(tonumber(raw_orig.end_line) or range.end_line)),
  }

  local quote = type(raw.quote) == "string" and raw.quote or ""
  local hash = type(raw.hash) == "string" and raw.hash ~= "" and raw.hash or vim.fn.sha256(quote)

  local raw_snap = type(raw.snapshot) == "table" and raw.snapshot or {}
  local snap_quote = type(raw_snap.quote) == "string" and raw_snap.quote or quote
  local snap_hash = type(raw_snap.hash) == "string" and raw_snap.hash ~= "" and raw_snap.hash
    or vim.fn.sha256(snap_quote)
  local raw_snap_range = type(raw_snap.range) == "table" and raw_snap.range or orig_range
  local snapshot = {
    quote = snap_quote,
    hash = snap_hash,
    range = {
      start_line = math.max(
        1,
        math.floor(tonumber(raw_snap_range.start_line) or orig_range.start_line)
      ),
      end_line = math.max(1, math.floor(tonumber(raw_snap_range.end_line) or orig_range.end_line)),
    },
  }

  local msgs = {}
  if type(raw.messages) == "table" then
    for _, m in ipairs(raw.messages) do
      if type(m) == "table" and VALID_ROLES[m.role] and type(m.text) == "string" then
        table.insert(msgs, {
          role = m.role,
          text = m.text,
          turn_ref = nil_if_json_null(m.turn_ref),
          ts = tonumber(m.ts) or 0,
        })
      end
    end
  end

  local base_ref = nil_if_json_null(raw.base_ref)
  if base_ref == "HEAD" then
    base_ref = nil
  end

  local confirmation = nil_if_json_null(raw.confirmation)
  if confirmation ~= "pending" and confirmation ~= "resolved" then
    confirmation = nil
  end

  return {
    id = id,
    workspace_id = ws.id,
    file = type(raw.file) == "string" and raw.file or "",
    source_type = VALID_SOURCE_TYPES[raw.source_type] and raw.source_type or "file",
    side = VALID_SIDES[raw.side] and raw.side or "modified",
    base_ref = base_ref,
    range = range,
    orig_range = orig_range,
    quote = quote,
    hash = hash,
    snapshot = snapshot,
    basis = type(raw.basis) == "string" and raw.basis or "",
    anchor = VALID_ANCHORS[raw.anchor] and raw.anchor or "anchored",
    persisted = VALID_PERSISTED[raw.persisted] and raw.persisted or "draft",
    confirmation = confirmation,
    messages = msgs,
    draft_follow_up = nil_if_json_null(raw.draft_follow_up),
    selected = raw.selected == true,
    target_thread_id = nil_if_json_null(raw.target_thread_id),
    target_label = nil_if_json_null(raw.target_label),
  }
end

---@param c PideComment|nil
---@return boolean
function M.is_sendable(c)
  if type(c) ~= "table" then
    return false
  end
  if c.persisted == "dismissed" or c.confirmation == "resolved" then
    return false
  end
  if c.persisted == "draft" then
    local first = type(c.messages) == "table" and c.messages[1] or nil
    return type(first) == "table"
      and first.role == "user"
      and type(first.text) == "string"
      and vim.trim(first.text) ~= ""
  end
  if c.persisted == "sent" then
    return type(c.draft_follow_up) == "string" and vim.trim(c.draft_follow_up) ~= ""
  end
  return false
end

---@param opts table
---@return PideComment|nil, string|nil
function M.create_comment(opts)
  opts = opts or {}
  local ws = opts.ws_id and workspace.get(opts.ws_id) or workspace.current()
  if not ws then
    return nil, "unknown workspace"
  end
  if is_ws_read_only(ws) then
    return nil, "read_only"
  end

  local trimmed = vim.trim(opts.text or "")
  if trimmed == "" then
    return nil, "comment text cannot be empty"
  end

  local buf = (opts.buf and vim.api.nvim_buf_is_valid(opts.buf)) and opts.buf or nil
  local raw_file = opts.file
  if not raw_file and buf then
    raw_file = vim.b[buf].pide_diff_file or vim.api.nvim_buf_get_name(buf)
  end
  local rel_file = M.relative_path(ws.root, raw_file)
  if not rel_file then
    return nil, "comment file must be within workspace"
  end

  local side = opts.side or (buf and vim.b[buf].pide_diff_side) or "modified"
  if not VALID_SIDES[side] then
    return nil, "invalid side: " .. tostring(side)
  end

  local source_type = opts.source_type or ((buf and vim.b[buf].pide_diff_side) and "diff" or "file")
  if not VALID_SOURCE_TYPES[source_type] then
    return nil, "invalid source_type: " .. tostring(source_type)
  end

  local base_ref = resolve_base_ref(ws.root, opts.base_ref)
  local lines = read_source_lines(ws, rel_file, side, base_ref, buf)
  local line_count = math.max(1, #lines)

  local start_line = math.floor(tonumber(opts.start_line) or 1)
  local end_line = math.floor(tonumber(opts.end_line) or start_line)
  if start_line > end_line then
    start_line, end_line = end_line, start_line
  end
  start_line = math.max(1, math.min(start_line, line_count))
  end_line = math.max(start_line, math.min(end_line, line_count))

  local excerpt = {}
  for row = start_line, end_line do
    table.insert(excerpt, lines[row] or "")
  end
  local quote = table.concat(excerpt, "\n")
  local hash = vim.fn.sha256(quote)
  local basis = build_basis(lines)

  local range = { start_line = start_line, end_line = end_line }
  local comment = {
    id = next_comment_id(),
    workspace_id = ws.id,
    file = rel_file,
    source_type = source_type,
    side = side,
    base_ref = base_ref,
    range = copy_range(range),
    orig_range = copy_range(range),
    quote = quote,
    hash = hash,
    snapshot = {
      quote = quote,
      hash = hash,
      range = copy_range(range),
    },
    basis = basis,
    anchor = "anchored",
    persisted = "draft",
    confirmation = nil,
    messages = {
      {
        role = "user",
        text = trimmed,
        turn_ref = nil,
        ts = os.time(),
      },
    },
    draft_follow_up = nil,
    selected = opts.selected ~= false,
    target_thread_id = opts.target_thread_id,
    target_label = opts.target_label,
  }

  comments[comment.id] = comment
  table.insert(comment_order, comment.id)

  local ok_write, write_err = persist_workspace(ws)
  if not ok_write then
    comments[comment.id] = nil
    table.remove(comment_order)
    return nil, write_err
  end

  emit_change({ type = "created", comment = comment, ws_id = ws.id })
  return comment, nil
end

---@param id string
---@param text string
---@return PideComment|nil, string|nil
function M.edit_draft(id, text)
  local c, ws, err = resolve_writable_comment(id)
  if not c then
    return nil, err
  end
  -- Sent comments are append-only; historical messages[] must never be mutated in place.
  if c.persisted ~= "draft" then
    return nil, "cannot edit messages of non-draft comment"
  end
  local trimmed = vim.trim(text or "")
  if trimmed == "" then
    return nil, "comment text cannot be empty"
  end

  local prev = c.messages[1] and vim.deepcopy(c.messages[1]) or nil
  if c.messages[1] then
    c.messages[1].text = trimmed
    c.messages[1].ts = os.time()
  else
    c.messages[1] = { role = "user", text = trimmed, turn_ref = nil, ts = os.time() }
  end

  local ok_write, write_err = persist_workspace(ws)
  if not ok_write then
    c.messages[1] = prev
    return nil, write_err
  end

  emit_change({ type = "updated", comment = c, ws_id = ws.id })
  return c, nil
end

---@param id string
---@param text string|nil
---@return PideComment|nil, string|nil
function M.set_follow_up(id, text)
  local c, ws, err = resolve_writable_comment(id)
  if not c then
    return nil, err
  end
  if c.persisted == "dismissed" then
    return nil, "cannot add follow-up to dismissed comment"
  end
  if c.persisted ~= "sent" then
    return nil, "comment must be sent before adding a follow-up"
  end
  if c.confirmation == "resolved" then
    return nil, "cannot add follow-up to resolved comment; reopen first"
  end

  local prev_draft = c.draft_follow_up
  local prev_selected = c.selected
  if text == nil then
    c.draft_follow_up = nil
    c.selected = false
  else
    local trimmed = type(text) == "string" and vim.trim(text) or ""
    if trimmed == "" then
      return nil, "follow-up text cannot be empty"
    end
    c.draft_follow_up = trimmed
    c.selected = true
  end

  local ok_write, write_err = persist_workspace(ws)
  if not ok_write then
    c.draft_follow_up = prev_draft
    c.selected = prev_selected
    return nil, write_err
  end

  emit_change({ type = "updated", comment = c, ws_id = ws.id })
  return c, nil
end

---@param id string
---@param msg { role: "user"|"agent", text: string, turn_ref?: string, ts?: integer }
---@return PideComment|nil, string|nil
function M.append_message(id, msg)
  local c, ws, err = resolve_writable_comment(id)
  if not c then
    return nil, err
  end
  if type(msg) ~= "table" or not VALID_ROLES[msg.role] then
    return nil, "invalid message role"
  end
  local trimmed = type(msg.text) == "string" and vim.trim(msg.text) or ""
  if trimmed == "" then
    return nil, "message text cannot be empty"
  end

  local prev_conf = c.confirmation
  table.insert(c.messages, {
    role = msg.role,
    text = trimmed,
    turn_ref = msg.turn_ref,
    ts = msg.ts or os.time(),
  })
  if msg.role == "agent" and c.persisted == "sent" and c.confirmation ~= "resolved" then
    c.confirmation = "pending"
  end

  local ok_write, write_err = persist_workspace(ws)
  if not ok_write then
    table.remove(c.messages)
    c.confirmation = prev_conf
    return nil, write_err
  end

  emit_change({ type = "message_appended", comment = c, ws_id = ws.id })
  return c, nil
end

---@param id string
---@param opts? PideCommentMarkSentOpts
---@return PideComment|nil, string|nil
function M.mark_sent(id, opts)
  opts = opts or {}
  local c, ws, err = resolve_writable_comment(id)
  if not c then
    return nil, err
  end
  if not M.is_sendable(c) then
    return nil, "comment is not sendable"
  end

  local prev = serialize_comment(c)
  if c.persisted == "draft" then
    c.persisted = "sent"
    c.confirmation = "pending"
    c.selected = false
    if opts.turn_ref and c.messages[1] and c.messages[1].turn_ref == nil then
      c.messages[1].turn_ref = opts.turn_ref
    end
  else
    table.insert(c.messages, {
      role = "user",
      text = vim.trim(c.draft_follow_up),
      turn_ref = opts.turn_ref,
      ts = opts.ts or os.time(),
    })
    c.draft_follow_up = nil
    c.confirmation = "pending"
    c.selected = false
  end

  if opts.target_thread_id ~= nil then
    c.target_thread_id = opts.target_thread_id
  end
  if opts.target_label ~= nil then
    c.target_label = opts.target_label
  end

  local ok_write, write_err = persist_workspace(ws)
  if not ok_write then
    comments[id] = prev
    return nil, write_err
  end

  emit_change({ type = "sent", comment = c, ws_id = ws.id })
  return c, nil
end

---@param id string
---@return PideComment|nil, string|nil
function M.set_resolved(id)
  local c, ws, err = resolve_writable_comment(id)
  if not c then
    return nil, err
  end
  if c.persisted == "dismissed" then
    return nil, "cannot resolve dismissed comment"
  end

  local prev_conf = c.confirmation
  local prev_sel = c.selected
  c.confirmation = "resolved"
  c.selected = false

  local ok_write, write_err = persist_workspace(ws)
  if not ok_write then
    c.confirmation = prev_conf
    c.selected = prev_sel
    return nil, write_err
  end

  emit_change({ type = "resolved", comment = c, ws_id = ws.id })
  return c, nil
end

---@param id string
---@return PideComment|nil, string|nil
function M.reopen(id)
  local c, ws, err = resolve_writable_comment(id)
  if not c then
    return nil, err
  end
  if c.persisted == "dismissed" then
    return nil, "cannot reopen dismissed comment"
  end

  local prev_conf = c.confirmation
  c.confirmation = "pending"

  local ok_write, write_err = persist_workspace(ws)
  if not ok_write then
    c.confirmation = prev_conf
    return nil, write_err
  end

  emit_change({ type = "reopened", comment = c, ws_id = ws.id })
  return c, nil
end

---@param id string
---@return PideComment|nil, string|nil
function M.dismiss(id)
  local c, ws, err = resolve_writable_comment(id)
  if not c then
    return nil, err
  end

  local prev_persisted = c.persisted
  local prev_sel = c.selected
  c.persisted = "dismissed"
  c.selected = false

  local ok_write, write_err = persist_workspace(ws)
  if not ok_write then
    c.persisted = prev_persisted
    c.selected = prev_sel
    return nil, write_err
  end

  emit_change({ type = "dismissed", comment = c, ws_id = ws.id })
  return c, nil
end

---@param id string
---@return PideComment|nil
function M.get(id)
  return comments[id]
end

local function matches_filter(c, filter)
  if not filter then
    return true
  end
  if type(filter) == "function" then
    return filter(c) == true
  end
  if filter.include_dismissed == false and c.persisted == "dismissed" then
    return false
  end
  if filter.file ~= nil and c.file ~= filter.file then
    return false
  end
  if filter.side ~= nil and c.side ~= filter.side then
    return false
  end
  if filter.source_type ~= nil and c.source_type ~= filter.source_type then
    return false
  end
  if filter.persisted ~= nil and c.persisted ~= filter.persisted then
    return false
  end
  if filter.confirmation ~= nil and c.confirmation ~= filter.confirmation then
    return false
  end
  if filter.anchor ~= nil and c.anchor ~= filter.anchor then
    return false
  end
  if filter.selected ~= nil and c.selected ~= filter.selected then
    return false
  end
  if filter.sendable ~= nil and M.is_sendable(c) ~= filter.sendable then
    return false
  end
  return true
end

---@param ws_id? string
---@param filter? table|fun(c: PideComment): boolean
---@return PideComment[]
function M.list(ws_id, filter)
  local out = {}
  for _, id in ipairs(comment_order) do
    local c = comments[id]
    if c and (ws_id == nil or c.workspace_id == ws_id) and matches_filter(c, filter) then
      table.insert(out, c)
    end
  end
  return out
end

---@param ws_id string
---@param file string
---@param line integer
---@param opts? PideCommentFindOpts
---@return PideComment|nil, PideComment[]
function M.find_at_line(ws_id, file, line, opts)
  opts = opts or {}
  local ws = workspace.get(ws_id)
  local rel_file = (ws and M.relative_path(ws.root, file)) or file
  local matches = {}
  for _, id in ipairs(comment_order) do
    local c = comments[id]
    if c and c.workspace_id == ws_id and c.file == rel_file then
      local ok_dismissed = opts.include_dismissed == true or c.persisted ~= "dismissed"
      local ok_side = opts.side == nil or c.side == opts.side
      local ok_source = opts.source_type == nil or c.source_type == opts.source_type
      if ok_dismissed and ok_side and ok_source then
        if line >= c.range.start_line and line <= c.range.end_line then
          table.insert(matches, c)
        end
      end
    end
  end
  if #matches == 0 then
    return nil, matches
  end

  local best = matches[1]
  for i = 2, #matches do
    local cur = matches[i]
    local best_resolved = best.confirmation == "resolved"
    local cur_resolved = cur.confirmation == "resolved"
    if best_resolved and not cur_resolved then
      best = cur
    elseif best_resolved == cur_resolved then
      local best_span = best.range.end_line - best.range.start_line
      local cur_span = cur.range.end_line - cur.range.start_line
      if cur_span <= best_span then
        best = cur
      end
    end
  end
  return best, matches
end

---@param ws table
---@return PideComment[], string|nil
function M.restore_workspace(ws)
  if not ws or not ws.store then
    return {}, "invalid workspace"
  end
  local saved, read_err = ws.store:read_json(COMMENTS_FILE, { comments = {} })
  if not saved then
    return {}, read_err
  end

  local max_seq = tonumber(saved.next_seq) or 0
  local restored = {}
  for _, raw in ipairs(saved.comments or {}) do
    if type(raw) == "table" and type(raw.id) == "string" and raw.id ~= "" then
      local seq = parse_comment_seq(raw.id)
      if seq and seq > max_seq then
        max_seq = seq
      end

      local target_id = raw.id
      if comments[target_id] then
        if comments[target_id].workspace_id == ws.id then
          table.insert(restored, comments[target_id])
          goto continue
        end
        target_id = string.format("%s-%s", raw.id, util.unique_token())
      end

      local comment = normalize_restored_comment(ws, raw, target_id)
      comments[comment.id] = comment
      table.insert(comment_order, comment.id)
      table.insert(restored, comment)
      ::continue::
    end
  end

  if max_seq > next_seq then
    next_seq = max_seq
  end
  emit_change({ type = "restored", ws_id = ws.id, count = #restored })
  return restored, nil
end

---@param fn fun(ev: table)
---@return fun() unsubscribe
function M.on_change(fn)
  table.insert(change_listeners, fn)
  return function()
    for i = #change_listeners, 1, -1 do
      if change_listeners[i] == fn then
        table.remove(change_listeners, i)
      end
    end
  end
end

function M.reset()
  comments = {}
  comment_order = {}
  next_seq = 0
  change_listeners = {}
end

return M
