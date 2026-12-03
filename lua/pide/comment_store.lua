--- Comment buffer/path resolution, source capture, and `.pide/comments.json` store (ADR-0003).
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

M.copy_range = copy_range
M.lines_from_text = lines_from_text
M.build_basis = build_basis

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

M.normalize_possibly_new_path = normalize_possibly_new_path

---@param ws_or_id table|string|nil
---@return boolean
function M.is_workspace_read_only(ws_or_id)
  local ws = type(ws_or_id) == "string" and workspace.get(ws_or_id) or ws_or_id
  return type(ws) ~= "table"
    or ws.read_only == true
    or not ws.store
    or ws.store.read_only
    or ws.store.closed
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

---@param path string|nil
---@return table|nil
function M.find_workspace_for_path(path)
  if type(path) ~= "string" or path == "" then
    return nil
  end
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

---@class PideCommentBufferContext
---@field ws table
---@field file string
---@field side "modified"|"base"
---@field source_type "file"|"diff"|"plan"
---@field base_ref string|nil

---@param buf integer
---@return PideCommentBufferContext|nil, string|nil
function M.resolve_buffer_context(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return nil, "invalid buffer"
  end

  local explicit_ws = vim.b[buf].pide_ws_id and workspace.get(vim.b[buf].pide_ws_id) or nil
  local diff_file = vim.b[buf].pide_diff_file
  if type(diff_file) == "string" and diff_file ~= "" then
    local ws = explicit_ws
      or (vim.startswith(diff_file, "/") and M.find_workspace_for_path(diff_file))
      or workspace.current()
    if not ws then
      return nil, "no active workspace"
    end
    local rel = M.relative_path(ws.root, diff_file)
    if not rel then
      return nil, "buffer is not a workspace file"
    end
    local side = vim.b[buf].pide_diff_side or "modified"
    return {
      ws = ws,
      file = rel,
      side = side,
      source_type = vim.b[buf].pide_diff_source or "diff",
      base_ref = vim.b[buf].pide_diff_base_ref,
    },
      nil
  end

  if vim.bo[buf].buftype ~= "" then
    return nil, "buffer is not a workspace file"
  end

  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" then
    return nil, "buffer is not a workspace file"
  end

  local ws = M.find_workspace_for_path(name)
  if not ws and explicit_ws and M.relative_path(explicit_ws.root, name) then
    ws = explicit_ws
  end
  if not ws then
    if #workspace.list() == 0 then
      return nil, "no active workspace"
    end
    return nil, "buffer is not a workspace file"
  end

  local rel = M.relative_path(ws.root, name)
  if not rel then
    return nil, "buffer is not a workspace file"
  end

  local side = vim.b[buf].pide_diff_side or "modified"
  local source_type = vim.b[buf].pide_diff_source
    or (vim.b[buf].pide_diff_side and "diff" or "file")
  return {
    ws = ws,
    file = rel,
    side = side,
    source_type = source_type,
    base_ref = vim.b[buf].pide_diff_base_ref,
  },
    nil
end

---@param ws_root string
---@param requested_ref? string
---@return string|nil
function M.resolve_base_ref(ws_root, requested_ref)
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

---@param abs_path string
---@return integer|nil
function M.find_loaded_file_buf(abs_path)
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

local find_loaded_buffer = M.find_loaded_file_buf

local function read_buffer_lines(buf)
  local raw_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local out = {}
  for i, line in ipairs(raw_lines) do
    out[i] = line:gsub("\r$", "")
  end
  return #out > 0 and out or { "" }
end

local function read_source_lines(ws, rel_path, side, base_ref, explicit_buf)
  if
    explicit_buf
    and vim.api.nvim_buf_is_valid(explicit_buf)
    and vim.api.nvim_buf_is_loaded(explicit_buf)
    and (side ~= "base" or vim.b[explicit_buf].pide_diff_side == "base")
  then
    return read_buffer_lines(explicit_buf)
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

---@param ws table
---@param rel_path string
---@return string[]|nil, "buffer"|"disk"|"missing"
function M.read_current_lines(ws, rel_path)
  if not ws or type(rel_path) ~= "string" or rel_path == "" then
    return nil, "missing"
  end
  local abs_path = ws.root .. "/" .. rel_path
  local loaded_buf = find_loaded_buffer(abs_path)
  -- Dirty buffer lines beat disk content; clean buffers defer to disk so external edits
  -- and deletions are detected even before :checktime runs (ADR-0003).
  if loaded_buf and vim.bo[loaded_buf].modified then
    return read_buffer_lines(loaded_buf), "buffer"
  end
  local st = vim.uv.fs_stat(abs_path)
  if st and st.type == "file" then
    local disk_raw = fs.read_file(abs_path)
    if disk_raw ~= nil then
      return lines_from_text(disk_raw), "disk"
    end
  end
  return nil, "missing"
end

---@param ws table
---@param rel_path string
---@param side "modified"|"base"
---@param base_ref string|nil
---@param start_line integer
---@param end_line integer
---@param explicit_buf? integer
---@return table
function M.capture_source(ws, rel_path, side, base_ref, start_line, end_line, explicit_buf)
  local lines = read_source_lines(ws, rel_path, side, base_ref, explicit_buf)
  local line_count = math.max(1, #lines)

  local s = math.floor(tonumber(start_line) or 1)
  local e = math.floor(tonumber(end_line) or s)
  if s > e then
    s, e = e, s
  end
  s = math.max(1, math.min(s, line_count))
  e = math.max(s, math.min(e, line_count))

  local excerpt = {}
  for row = s, e do
    table.insert(excerpt, lines[row] or "")
  end
  local quote = table.concat(excerpt, "\n")
  local hash = vim.fn.sha256(quote)
  local basis = build_basis(lines)
  local range = { start_line = s, end_line = e }

  return {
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
  }
end

---@param c PideComment
---@return table
function M.serialize(c)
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

---@param ws table
---@param raw table
---@return PideComment
function M.normalize_restored(ws, raw)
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
    id = raw.id,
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

---@param ws table
---@return table|nil, string|nil
function M.load_workspace(ws)
  if not ws or not ws.store then
    return nil, "invalid workspace"
  end
  return ws.store:read_json(COMMENTS_FILE, { version = 1, next_seq = 1, comments = {} })
end

---@param ws table
---@param next_seq integer
---@param comment_list PideComment[]
---@param opts? { sync?: boolean }
---@return boolean, string|nil
function M.save_workspace(ws, next_seq, comment_list, opts)
  if M.is_workspace_read_only(ws) then
    return false, "read_only"
  end
  local serialized = {}
  for _, c in ipairs(comment_list) do
    table.insert(serialized, M.serialize(c))
  end
  local sync = not opts or opts.sync ~= false
  return ws.store:write_json(COMMENTS_FILE, {
    version = 1,
    next_seq = next_seq,
    comments = serialized,
  }, { sync = sync })
end

return M
