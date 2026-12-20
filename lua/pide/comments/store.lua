--- Comment snapshot assembly and `.pide/comments.json` serialization.
local comment_origin = require("pide.comments.origin")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local COMMENTS_FILE = "comments.json"
local SCHEMA_VERSION = 1
local VALID_SOURCE_TYPES = { file = true, diff = true, plan = true }
local VALID_SIDES = { modified = true, base = true }
local VALID_ANCHORS = { anchored = true, moved = true, outdated = true }
local VALID_PERSISTED = { draft = true, sent = true, dismissed = true }
local VALID_ROLES = { user = true, agent = true }

local index_guard = workspace.new_index_guard(COMMENTS_FILE)

local function is_positive_int(v)
  return type(v) == "number" and v >= 1 and math.floor(v) == v and v ~= math.huge
end

local function validate_comments_payload(data)
  if not util.is_json_object(data) then
    return false, "corrupt comments.json: root must be a JSON object"
  end
  if data.version ~= nil and data.version ~= SCHEMA_VERSION then
    return false, "unsupported comments.json version: " .. tostring(data.version)
  end
  if data.next_seq ~= nil and not is_positive_int(data.next_seq) then
    return false, "corrupt comments.json: next_seq must be a positive integer"
  end
  if type(data.comments) ~= "table" or not vim.islist(data.comments) then
    return false, "corrupt comments.json: comments must be an array"
  end
  local seen = {}
  for i, item in ipairs(data.comments) do
    if not util.is_json_object(item) then
      return false, string.format("corrupt comments.json: comments[%d] must be a JSON object", i)
    end
    if type(item.id) ~= "string" or vim.trim(item.id) == "" then
      return false, string.format("corrupt comments.json: comments[%d] missing valid id", i)
    end
    if seen[item.id] then
      return false, string.format("corrupt comments.json: duplicate comment id %q", item.id)
    end
    seen[item.id] = true
    if item.file ~= nil and type(item.file) ~= "string" then
      return false, string.format("corrupt comments.json: comments[%d].file must be a string", i)
    end
    if item.range ~= nil and item.range ~= vim.NIL and not util.is_json_object(item.range) then
      return false,
        string.format("corrupt comments.json: comments[%d].range must be a JSON object", i)
    end
    if
      item.messages ~= nil
      and item.messages ~= vim.NIL
      and (type(item.messages) ~= "table" or not vim.islist(item.messages))
    then
      return false,
        string.format("corrupt comments.json: comments[%d].messages must be an array", i)
    end
    if item.remote ~= nil and item.remote ~= vim.NIL and not util.is_json_object(item.remote) then
      return false,
        string.format("corrupt comments.json: comments[%d].remote must be a JSON object", i)
    end
  end
  return true, nil
end

---@param ws_or_id table|string|nil
---@return "unloaded"|"empty"|"loaded"|"corrupt", string|nil
function M.index_state(ws_or_id)
  local ws = type(ws_or_id) == "string" and workspace.get(ws_or_id) or ws_or_id
  return index_guard.index_state(ws)
end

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

M.copy_range = copy_range

local function read_buffer_lines(buf)
  local raw_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local out = {}
  for i, line in ipairs(raw_lines) do
    out[i] = line:gsub("\r$", "")
  end
  return #out > 0 and out or { "" }
end

local function read_source_lines(ws, rel_path, side, base_ref, explicit_buf, target_ref)
  if side == "modified" and type(target_ref) == "string" and target_ref ~= "" then
    local out = util.run_git(ws.root, { "show", target_ref .. ":" .. rel_path })
    if out then
      return workspace.lines_from_text(out)
    end
    return { "" }
  end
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
        return workspace.lines_from_text(out)
      end
    end
    return { "" }
  end
  -- Dirty buffer lines always beat disk content.
  local abs_path = ws.root .. "/" .. rel_path
  local loaded_buf = workspace.find_loaded_file_buf(abs_path)
  if loaded_buf then
    return read_buffer_lines(loaded_buf)
  end
  local disk_raw = workspace.read_file(abs_path)
  if disk_raw then
    return workspace.lines_from_text(disk_raw)
  end
  return { "" }
end

---@param ws table
---@param rel_path string
---@param side "modified"|"base"
---@param base_ref string|nil
---@param start_line integer
---@param end_line integer
---@param explicit_buf? integer
---@param target_ref? string|nil
---@param source_type? "file"|"diff"|"plan"
---@return table
function M.capture_source(
  ws,
  rel_path,
  side,
  base_ref,
  start_line,
  end_line,
  explicit_buf,
  target_ref,
  source_type
)
  local lines = read_source_lines(ws, rel_path, side, base_ref, explicit_buf, target_ref)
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
  local basis = workspace.build_basis(lines)
  local doc_hash = source_type == "plan" and vim.fn.sha256(basis) or nil
  local range = { start_line = s, end_line = e }

  return {
    range = copy_range(range),
    orig_range = copy_range(range),
    quote = quote,
    hash = hash,
    doc_hash = doc_hash,
    snapshot = {
      quote = quote,
      hash = hash,
      range = copy_range(range),
    },
    basis = basis,
  }
end

local function normalize_review_closure(raw, ws)
  if type(raw) ~= "table" then
    return nil
  end
  local exec_ws_id = util.non_empty(nil_if_json_null(raw.execution_workspace_id))
  local exec_file = util.non_empty(nil_if_json_null(raw.execution_file))
  if not exec_ws_id or not exec_file then
    return nil
  end
  local raw_range = type(raw.execution_range) == "table" and raw.execution_range or {}
  local s = math.max(1, math.floor(tonumber(raw_range.start_line) or 1))
  local e = math.max(s, math.floor(tonumber(raw_range.end_line) or s))
  local base_ref = util.non_empty(nil_if_json_null(raw.base_ref))
  if base_ref == "HEAD" then
    base_ref = nil
  end
  local anchor = nil_if_json_null(raw.anchor)
  if not VALID_ANCHORS[anchor] then
    anchor = nil
  end

  local raw_exec_root = util.non_empty(nil_if_json_null(raw.execution_workspace_root))
  local norm_exec_root = (raw_exec_root and util.is_abs_path(raw_exec_root))
      and util.normalize_path(raw_exec_root)
    or raw_exec_root
  local exec_origin = comment_origin.normalize_origin(nil_if_json_null(raw.execution_origin))
  local exec_origin_unverified = raw.execution_origin_unverified == true or nil
  local ws_origin = ws and workspace.origin_of(ws) or nil

  if exec_origin then
    if ws and workspace.same_origin(exec_origin, ws) then
      exec_ws_id = ws.id
    else
      local open_exec = workspace.resolve_origin(exec_origin, { allow_archived = true })
      if open_exec then
        exec_ws_id = open_exec.id
      end
    end
    exec_origin_unverified = nil
  elseif ws_origin then
    if
      raw.cross_workspace ~= true
      and norm_exec_root
      and util.is_abs_path(norm_exec_root)
      and util.path_eq(norm_exec_root, ws_origin.root)
    then
      exec_origin = vim.deepcopy(ws_origin)
      exec_ws_id = ws.id
      exec_origin_unverified = nil
    else
      -- Legacy closure without verified execution_origin cannot be rebound across workspaces.
      exec_origin = nil
      exec_origin_unverified = true
    end
  end

  return {
    execution_workspace_id = exec_ws_id,
    execution_workspace_root = norm_exec_root,
    execution_workspace_name = util.non_empty(nil_if_json_null(raw.execution_workspace_name)),
    execution_branch = util.non_empty(nil_if_json_null(raw.execution_branch)),
    execution_origin = exec_origin,
    execution_origin_unverified = exec_origin_unverified,
    execution_file = exec_file,
    execution_range = { start_line = s, end_line = e },
    base_ref = base_ref,
    anchor = anchor,
    cross_workspace = raw.cross_workspace == true,
    child_thread_id = util.non_empty(nil_if_json_null(raw.child_thread_id)),
    run_id = util.non_empty(nil_if_json_null(raw.run_id)),
    reply_turn_ref = util.non_empty(nil_if_json_null(raw.reply_turn_ref)),
  }
end

local VALID_REPLY_NOTICE_REASONS = {
  partial_reply = true,
  duplicate_tag = true,
  preempted = true,
  aborted = true,
  ambiguous = true,
  error = true,
}

local function normalize_reply_notice(raw)
  if type(raw) ~= "table" then
    return nil
  end
  local reason = util.non_empty(nil_if_json_null(raw.reason))
  local text = util.non_empty(nil_if_json_null(raw.text))
  if not reason or not VALID_REPLY_NOTICE_REASONS[reason] or not text then
    return nil
  end
  return {
    reason = reason,
    text = text,
    thread_id = util.non_empty(nil_if_json_null(raw.thread_id)),
    delivery_id = util.non_empty(nil_if_json_null(raw.delivery_id)),
    ts = tonumber(nil_if_json_null(raw.ts)) or 0,
  }
end

local function optional_pos_int(v)
  local n = tonumber(nil_if_json_null(v))
  if n and n >= 1 then
    return math.floor(n)
  end
  return nil
end

---@param raw any
---@return PideCommentRemoteSource|nil
function M.normalize_remote(raw)
  if type(raw) ~= "table" then
    return nil
  end
  local repo = util.non_empty(nil_if_json_null(raw.repo))
  local pr_number = optional_pos_int(raw.pr_number)
  local raw_cid = nil_if_json_null(raw.comment_id)
  local comment_id = raw_cid ~= nil and util.non_empty(tostring(raw_cid)) or nil
  if not repo or not pr_number or not comment_id then
    return nil
  end

  local host = util.non_empty(nil_if_json_null(raw.host))
  host = host and vim.trim(host):lower() or "github.com"

  local raw_resolved = nil_if_json_null(raw.thread_resolved)
  local thread_resolved = nil
  if raw_resolved == true then
    thread_resolved = true
  elseif raw_resolved == false then
    thread_resolved = false
  end

  local raw_reply = nil_if_json_null(raw.in_reply_to_id)
  local in_reply_to_id = raw_reply ~= nil and util.non_empty(tostring(raw_reply)) or nil
  local raw_tid = nil_if_json_null(raw.thread_id)
  local thread_id = raw_tid ~= nil and util.non_empty(tostring(raw_tid)) or nil
  local raw_body = nil_if_json_null(raw.body)

  return {
    kind = util.non_empty(nil_if_json_null(raw.kind)) or "pr_review",
    host = host,
    repo = vim.trim(repo),
    pr_number = pr_number,
    pr_url = util.non_empty(nil_if_json_null(raw.pr_url)),
    thread_id = thread_id,
    thread_resolved = thread_resolved,
    comment_id = comment_id,
    in_reply_to_id = in_reply_to_id,
    author = util.non_empty(nil_if_json_null(raw.author)),
    body = type(raw_body) == "string" and raw_body or "",
    url = util.non_empty(nil_if_json_null(raw.url)),
    path = util.non_empty(nil_if_json_null(raw.path)),
    line = optional_pos_int(raw.line),
    original_line = optional_pos_int(raw.original_line),
    start_line = optional_pos_int(raw.start_line),
    original_start_line = optional_pos_int(raw.original_start_line),
    side = util.non_empty(nil_if_json_null(raw.side)),
    commit_id = util.non_empty(nil_if_json_null(raw.commit_id)),
    original_commit_id = util.non_empty(nil_if_json_null(raw.original_commit_id)),
    diff_hunk = type(nil_if_json_null(raw.diff_hunk)) == "string" and raw.diff_hunk or nil,
    outdated = raw.outdated == true,
    created_at = util.non_empty(nil_if_json_null(raw.created_at)),
    updated_at = util.non_empty(nil_if_json_null(raw.updated_at)),
  }
end

---@param remote PideCommentRemoteSource|table|nil
---@return string|nil
function M.remote_dedupe_key(remote)
  local norm = M.normalize_remote(remote)
  if not norm then
    return nil
  end
  return string.format(
    "%s\0%s\0%d\0%s",
    norm.host:lower(),
    norm.repo:lower(),
    norm.pr_number,
    norm.comment_id
  )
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
      run_id = msg.run_id,
      child_thread_id = msg.child_thread_id,
      execution_workspace_id = msg.execution_workspace_id,
      execution_workspace_root = msg.execution_workspace_root,
      execution_origin = comment_origin.normalize_origin(msg.execution_origin),
    })
  end
  local source_origin
  if c.origin_unverified then
    source_origin = comment_origin.normalize_origin(c.source_origin)
  else
    source_origin = comment_origin.origin_of_comment(c)
  end
  return {
    id = c.id,
    workspace_id = c.workspace_id,
    source_origin = source_origin,
    origin_unverified = c.origin_unverified == true or nil,
    file = c.file,
    source_type = c.source_type,
    side = c.side,
    base_ref = c.base_ref,
    target_ref = c.target_ref,
    head_ref = c.head_ref,
    review_run_id = c.review_run_id,
    origin = c.origin,
    evidence = type(c.evidence) == "table" and vim.deepcopy(c.evidence) or nil,
    revision = c.revision,
    range = copy_range(c.range),
    orig_range = copy_range(c.orig_range),
    quote = c.quote,
    hash = c.hash,
    doc_hash = c.doc_hash,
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
    target_origin = comment_origin.normalize_origin(c.target_origin),
    review_closure = normalize_review_closure(c.review_closure),
    reply_notice = normalize_reply_notice(c.reply_notice),
    remote = M.normalize_remote(c.remote),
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
  local doc_hash = nil_if_json_null(raw.doc_hash)
  if type(doc_hash) ~= "string" or doc_hash == "" then
    doc_hash = nil
  end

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
          run_id = util.non_empty(nil_if_json_null(m.run_id)),
          child_thread_id = util.non_empty(nil_if_json_null(m.child_thread_id)),
          execution_workspace_id = util.non_empty(nil_if_json_null(m.execution_workspace_id)),
          execution_workspace_root = util.non_empty(nil_if_json_null(m.execution_workspace_root)),
          execution_origin = comment_origin.normalize_origin(nil_if_json_null(m.execution_origin)),
        })
      end
    end
  end

  local base_ref = nil_if_json_null(raw.base_ref)
  if base_ref == "HEAD" or base_ref == "" then
    base_ref = nil
  end
  local target_ref = nil_if_json_null(raw.target_ref)
  if target_ref == "HEAD" or target_ref == "" then
    target_ref = nil
  end
  local head_ref = nil_if_json_null(raw.head_ref)
  if head_ref == "HEAD" or head_ref == "" then
    head_ref = nil
  end
  local evidence = nil_if_json_null(raw.evidence)
  if type(evidence) == "table" then
    evidence = vim.deepcopy(evidence)
  else
    evidence = nil
  end

  local confirmation = nil_if_json_null(raw.confirmation)
  if confirmation ~= "pending" and confirmation ~= "resolved" then
    confirmation = nil
  end

  local ws_origin = workspace.origin_of(ws)
  local raw_source_origin = nil_if_json_null(raw.source_origin)
  local source_origin
  local origin_unverified = raw.origin_unverified == true or nil
  if raw_source_origin == nil then
    if not origin_unverified then
      source_origin = ws_origin
    end
  else
    local parsed_origin = comment_origin.normalize_origin(raw_source_origin)
    if
      not origin_unverified
      and parsed_origin
      and ws_origin
      and workspace.same_origin(parsed_origin, ws_origin)
    then
      source_origin = ws_origin
      origin_unverified = nil
    else
      -- Keep mismatched persisted origin unverified rather than auto-claiming a moved directory.
      source_origin = parsed_origin
      origin_unverified = true
    end
  end

  local review_closure = normalize_review_closure(nil_if_json_null(raw.review_closure), ws)
  local target_thread_id = nil_if_json_null(raw.target_thread_id)
  local target_origin = comment_origin.normalize_origin(nil_if_json_null(raw.target_origin))
  if target_origin == nil and target_thread_id ~= nil then
    if review_closure and review_closure.execution_origin then
      target_origin = vim.deepcopy(review_closure.execution_origin)
    elseif review_closure == nil and not origin_unverified then
      target_origin = ws_origin and vim.deepcopy(ws_origin) or nil
    end
  end

  local persisted = VALID_PERSISTED[raw.persisted] and raw.persisted or "draft"
  local selected = (confirmation ~= "resolved" and persisted ~= "dismissed")
      and (raw.selected == true)
    or false

  return {
    id = raw.id,
    workspace_id = ws.id,
    source_origin = source_origin,
    origin_unverified = origin_unverified,
    file = type(raw.file) == "string" and raw.file or "",
    source_type = VALID_SOURCE_TYPES[raw.source_type] and raw.source_type or "file",
    side = VALID_SIDES[raw.side] and raw.side or "modified",
    base_ref = base_ref,
    target_ref = target_ref,
    head_ref = head_ref,
    review_run_id = util.non_empty(nil_if_json_null(raw.review_run_id)),
    origin = util.non_empty(nil_if_json_null(raw.origin)),
    evidence = evidence,
    revision = util.non_empty(nil_if_json_null(raw.revision)),
    range = range,
    orig_range = orig_range,
    quote = quote,
    hash = hash,
    doc_hash = doc_hash,
    snapshot = snapshot,
    basis = type(raw.basis) == "string" and raw.basis or "",
    anchor = VALID_ANCHORS[raw.anchor] and raw.anchor or "anchored",
    persisted = persisted,
    confirmation = confirmation,
    messages = msgs,
    draft_follow_up = nil_if_json_null(raw.draft_follow_up),
    selected = selected,
    target_thread_id = target_thread_id,
    target_label = nil_if_json_null(raw.target_label),
    target_origin = target_origin,
    review_closure = review_closure,
    reply_notice = normalize_reply_notice(nil_if_json_null(raw.reply_notice)),
    remote = M.normalize_remote(nil_if_json_null(raw.remote)),
  }
end

---@param ws table
---@return table|nil, string|nil
function M.load_workspace(ws)
  if not ws or not ws.store then
    return nil, "invalid workspace"
  end
  local data, read_err, status = ws.store:read_json(COMMENTS_FILE, nil)
  if read_err then
    index_guard.mark_corrupt(ws.store, read_err)
    return nil, read_err
  end
  if status == "missing" then
    index_guard.mark_loaded(ws.store, false)
    return { version = SCHEMA_VERSION, next_seq = 1, comments = {} }, nil
  end
  local ok_valid, valid_err = validate_comments_payload(data)
  if not ok_valid then
    index_guard.mark_corrupt(ws.store, valid_err)
    return nil, valid_err
  end
  index_guard.mark_loaded(ws.store, #data.comments > 0)
  return data, nil
end

---@param ws table
---@param on_before_close fun(ws_id: string)
function M.wire_close_hook(ws, on_before_close)
  index_guard.wire_close_hook(ws, on_before_close)
end

---@param ws table
---@param next_seq integer
---@param comment_list PideComment[]
---@param opts? { sync?: boolean }
---@return boolean, string|nil
function M.save_workspace(ws, next_seq, comment_list, opts)
  if workspace.is_read_only(ws) then
    return false, "read_only"
  end
  local ok_idx, idx_err = index_guard.check_writable(ws)
  if not ok_idx then
    return false, idx_err
  end
  local serialized = {}
  for _, c in ipairs(comment_list) do
    table.insert(serialized, M.serialize(c))
  end
  local sync = not opts or opts.sync ~= false
  local ok_write, write_err = ws.store:write_json(COMMENTS_FILE, {
    version = SCHEMA_VERSION,
    next_seq = next_seq,
    comments = serialized,
  }, { sync = sync })
  if not ok_write then
    return false, write_err
  end
  index_guard.mark_loaded(ws.store, #serialized > 0)
  return true, nil
end

function M.reset()
  index_guard.reset()
end

return M
