---@class PideCommentRange
---@field start_line integer
---@field end_line integer

---@class PideCommentSnapshot
---@field quote string
---@field hash string
---@field range PideCommentRange

---@class PideCommentReviewClosure
---@field execution_workspace_id string
---@field execution_workspace_root string|nil
---@field execution_workspace_name string|nil
---@field execution_branch string|nil
---@field execution_origin? PideWorkspaceOrigin|nil
---@field execution_origin_unverified? boolean|nil
---@field execution_file string
---@field execution_range PideCommentRange
---@field base_ref string|nil
---@field anchor "anchored"|"moved"|"outdated"|nil
---@field cross_workspace boolean
---@field child_thread_id string|nil
---@field run_id string|nil
---@field reply_turn_ref string|nil

---@class PideCommentMessage
---@field role "user"|"agent"
---@field text string
---@field turn_ref string|nil
---@field ts integer
---@field run_id? string|nil
---@field child_thread_id? string|nil
---@field execution_workspace_id? string|nil
---@field execution_workspace_root? string|nil
---@field execution_origin? PideWorkspaceOrigin|nil

---@class PideCommentReplyNotice
---@field reason "partial_reply"|"duplicate_tag"|"preempted"|"aborted"|"ambiguous"|"error"
---@field text string
---@field thread_id? string|nil
---@field delivery_id? string|nil
---@field ts integer

---@class PideCommentRemoteSource
---@field kind string
---@field host string
---@field repo string
---@field pr_number integer
---@field pr_url? string|nil
---@field thread_id? string|nil
---@field thread_resolved? boolean|nil
---@field comment_id string
---@field in_reply_to_id? string|nil
---@field author? string|nil
---@field body string
---@field url? string|nil
---@field path? string|nil
---@field line? integer|nil
---@field original_line? integer|nil
---@field start_line? integer|nil
---@field original_start_line? integer|nil
---@field side? string|nil
---@field commit_id? string|nil
---@field original_commit_id? string|nil
---@field diff_hunk? string|nil
---@field outdated boolean
---@field created_at? string|nil
---@field updated_at? string|nil

---@class PideComment
---@field id string
---@field workspace_id string
---@field source_origin PideWorkspaceOrigin|nil
---@field origin_unverified? boolean|nil
---@field file string
---@field source_type "file"|"diff"|"plan"
---@field side "modified"|"base"
---@field base_ref string|nil
---@field target_ref string|nil
---@field head_ref string|nil
---@field review_run_id string|nil
---@field origin string|nil
---@field evidence table|nil
---@field revision string|nil
---@field range PideCommentRange
---@field orig_range PideCommentRange
---@field quote string
---@field hash string
---@field doc_hash string|nil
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
---@field target_origin? PideWorkspaceOrigin|nil
---@field review_closure PideCommentReviewClosure|nil
---@field reply_notice? PideCommentReplyNotice|nil
---@field remote? PideCommentRemoteSource|nil

---@class PideCommentMarkSentOpts
---@field target_thread_id? string
---@field target_label? string
---@field target_origin? PideWorkspaceOrigin|false
---@field turn_ref? string
---@field ts? integer
---@field ws_id? string
---@field source_origin? PideWorkspaceOrigin
---@field await_reply? boolean
---@field runtime_status? "queued"|"processing"|false
---@field review_closure? PideCommentReviewClosure|false

---@class PideCommentRollbackDispatch
---@field id string
---@field ws_id? string
---@field source_origin? PideWorkspaceOrigin|nil
---@field origin_unverified? boolean|nil
---@field mode? "initial"|"follow_up"
---@field prev_text? string
---@field prev_persisted? "draft"|"sent"|"dismissed"|nil
---@field prev_confirmation? "pending"|"resolved"|nil
---@field prev_target_thread_id? string|nil
---@field prev_target_label? string|nil
---@field prev_target_origin? PideWorkspaceOrigin|nil
---@field prev_review_closure? PideCommentReviewClosure|nil

---@class PideCommentFindOpts
---@field side? "modified"|"base"
---@field source_type? "file"|"diff"|"plan"
---@field include_dismissed? boolean
---@field match_target_ref? boolean
---@field target_ref? string|nil

---@class PideCommentRelocationPatch
---@field id? string
---@field range? PideCommentRange
---@field anchor? "anchored"|"moved"|"outdated"
---@field basis? string

---@class PideBatchRelocationOpts
---@field sync? boolean
---@field persist? boolean

---@alias PideReviewOpenResult { win: integer, buf: integer }|boolean|nil
---@alias PideReviewOpener fun(c: PideComment, ws?: table): PideReviewOpenResult, string|nil
---@alias PideReviewDispatcher fun(c: PideComment): table|nil, string|nil
---@alias PideReviewBadgeFormatter fun(c: PideComment): string|nil

---@class PideCommentsConfig
---@field open_review_comment? PideReviewOpener
---@field dispatch_review_comment? PideReviewDispatcher
---@field format_review_badge? PideReviewBadgeFormatter

--- Per-workspace `[C-<id>]` comment state, in-flight tracking, CRUD mutations, and change events.
local comment_origin = require("pide.comments.origin")
local comment_store = require("pide.comments.store")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

M.copy_range = comment_store.copy_range
M.relative_path = workspace.relative_path
M.index_state = comment_store.index_state

local VALID_SOURCE_TYPES = { file = true, diff = true, plan = true }
local VALID_SIDES = { modified = true, base = true }
local VALID_ANCHORS = { anchored = true, moved = true, outdated = true }
local VALID_PERSISTED = { draft = true, sent = true, dismissed = true }
local VALID_CONFIRMATIONS = { pending = true, resolved = true }
local VALID_ROLES = { user = true, agent = true }
local ALLOWED_CONFIG_FIELDS = {
  open_review_comment = true,
  dispatch_review_comment = true,
  format_review_badge = true,
}

local store_by_ws = {}
local ws_store_order = {}
local loaded_stores = setmetatable({}, { __mode = "k" })
local change_emitter = util.new_emitter()
---@type PideCommentsConfig
local config = {}

---@param spec? PideCommentsConfig
function M.configure(spec)
  local next_config = {}
  if type(spec) == "table" then
    for k, v in pairs(spec) do
      if not ALLOWED_CONFIG_FIELDS[k] then
        util.notify("Unknown comments config ignored: " .. tostring(k), vim.log.levels.WARN)
      elseif type(v) == "function" then
        next_config[k] = v
      end
    end
  end
  config = next_config
end

---@return PideReviewOpener|nil
function M.get_review_opener()
  return config.open_review_comment
end

---@return PideReviewDispatcher|nil
function M.get_review_dispatcher()
  return config.dispatch_review_comment
end

---@return PideReviewBadgeFormatter|nil
function M.get_review_badge_formatter()
  return config.format_review_badge
end

---@param thread_id string
---@param comment_ids string[]
---@param comment_dispatches? table[]
---@param fallback_ws_id? string
---@return boolean
function M.mark_thread_queued_processing(thread_id, comment_ids, comment_dispatches, fallback_ws_id)
  local changed = false
  if type(comment_dispatches) == "table" and #comment_dispatches > 0 then
    for _, d in ipairs(comment_dispatches) do
      if type(d) == "table" and type(d.id) == "string" and not d.origin_unverified then
        local origin = comment_origin.resolve_dispatch_origin(d, fallback_ws_id)
        local c = origin and M.get_by_origin(origin, d.id) or nil
        if c and c.target_thread_id == thread_id and c.queued then
          c.queued = false
          c.processing = true
          changed = true
        end
      end
    end
    return changed
  end
  for _, cid in ipairs(comment_ids or {}) do
    local c = M.get(cid, fallback_ws_id)
    if c and c.target_thread_id == thread_id and c.queued then
      c.queued = false
      c.processing = true
      changed = true
    end
  end
  return changed
end

---@param thread_id string
---@return string[]
function M.clear_thread_processing(thread_id)
  local cleared = {}
  for _, ws_store in pairs(store_by_ws) do
    for _, c in pairs(ws_store.by_id) do
      if c.target_thread_id == thread_id and c.processing then
        c.processing = false
        table.insert(cleared, c.id)
      end
    end
  end
  return cleared
end

---@param id string
---@param ws_id? string
---@return boolean had_flags
function M.clear_runtime_flags(id, ws_id)
  local c = M.get(id, ws_id)
  if not c then
    return false
  end
  local had_flags = c.queued == true or c.processing == true
  c.queued = false
  c.processing = false
  return had_flags
end

---@param ws_id string|nil
---@param comment_id string
---@return "queued"|"processing"|nil
function M.runtime_status(ws_id, comment_id)
  local c = M.get(comment_id, ws_id)
  if not c then
    return nil
  end
  if c.queued then
    return "queued"
  end
  if c.processing then
    return "processing"
  end
  return nil
end

-- Runtime flags are memory-only on purpose: a restart loses them, which leaves
-- the comment sendable (safe to resend) instead of stuck queued.
---@param id string
---@param ws_id? string
---@return boolean
function M.mark_processing(id, ws_id)
  local c = M.get(id, ws_id)
  if not c then
    return false
  end
  c.queued = false
  c.processing = true
  return true
end

---@param c PideComment|nil
---@return "queued"|"processing"|nil
function M.inflight_status(c)
  if type(c) ~= "table" then
    return nil
  end
  local status = M.runtime_status(c.workspace_id, c.id)
  if status == "queued" or status == "processing" then
    return status
  end
  return nil
end

local function is_inflight(c)
  return M.inflight_status(c) ~= nil
end

local function ensure_ws_store(ws_id)
  local ws_store = store_by_ws[ws_id]
  if not ws_store then
    ws_store = { by_id = {}, order = {}, next_seq = 1, unflushed = false }
    store_by_ws[ws_id] = ws_store
    table.insert(ws_store_order, ws_id)
  end
  return ws_store
end

local function parse_comment_seq(id)
  if type(id) ~= "string" then
    return nil
  end
  local num = id:match("^C%-(%d+)$")
  return num and tonumber(num) or nil
end

local function has_pending_persist(ws_store)
  if not ws_store then
    return false
  end
  if ws_store.unflushed then
    return true
  end
  for _, cid in ipairs(ws_store.order) do
    local c = ws_store.by_id[cid]
    if c and c.pending_persist then
      return true
    end
  end
  return false
end

local function clear_pending_persist(ws_store)
  if not ws_store then
    return
  end
  ws_store.unflushed = false
  for _, cid in ipairs(ws_store.order) do
    local c = ws_store.by_id[cid]
    if c then
      c.pending_persist = nil
    end
  end
end

local function persist_workspace(ws_id, overrides, next_seq_override, append_comment, opts)
  local ws, ws_err = workspace.resolve(ws_id, { writable = true, allow_archived = true })
  if not ws then
    return false, ws_err
  end
  local ws_store = store_by_ws[ws_id]
  local items = {}
  if ws_store then
    for _, cid in ipairs(ws_store.order) do
      local entry = (overrides and overrides[cid]) or ws_store.by_id[cid]
      if entry then
        table.insert(items, entry)
      end
    end
  end
  if append_comment then
    table.insert(items, append_comment)
  end
  local seq = next_seq_override or (ws_store and ws_store.next_seq) or 1
  local ok_write, write_err = comment_store.save_workspace(ws, seq, items, opts)
  if ok_write and ws_store then
    clear_pending_persist(ws_store)
  end
  return ok_write, write_err
end

local function flush_workspace_if_dirty(ws_id)
  local ws_store = store_by_ws[ws_id]
  if not has_pending_persist(ws_store) then
    return
  end
  persist_workspace(ws_id, nil, nil, nil, { sync = true })
end

local function wire_ws_close_hook(ws)
  comment_store.wire_close_hook(ws, flush_workspace_if_dirty)
end

local function resolve_writable_comment(id, ws_id_or_origin)
  if type(ws_id_or_origin) == "table" then
    local origin = comment_origin.normalize_origin(ws_id_or_origin)
    if not origin then
      return nil, nil, "invalid workspace origin"
    end
    local ws, ws_err = workspace.resolve_origin(origin, { writable = true, allow_archived = true })
    if not ws then
      return nil, nil, ws_err
    end
    local ws_store = store_by_ws[ws.id]
    local c = ws_store and ws_store.by_id[id] or nil
    if not c then
      return nil, nil, "unknown comment: " .. tostring(id)
    end
    if c.origin_unverified or not workspace.same_origin(c.source_origin, origin) then
      return nil, nil, "unverified comment origin"
    end
    return c, ws, nil
  end
  local c = M.get(id, ws_id_or_origin)
  if not c then
    return nil, nil, "unknown comment: " .. tostring(id)
  end
  local ws, ws_err = workspace.resolve(c.workspace_id, { writable = true, allow_archived = true })
  if not ws then
    return nil, nil, ws_err
  end
  if
    c.origin_unverified or (c.source_origin and not workspace.same_origin(c.source_origin, ws))
  then
    return nil, nil, "unverified comment origin"
  end
  return c, ws, nil
end

-- Clone-mutate-persist-commit so caller references are never mutated on failed writes.
local function mutate_comment(id, ws_id, event_type, fn)
  local cur, ws, err = resolve_writable_comment(id, ws_id)
  if not cur then
    return nil, err
  end
  local draft = vim.deepcopy(cur)
  local ok_mut, mut_err = fn(draft)
  if not ok_mut then
    return nil, mut_err
  end

  local ok_write, write_err = persist_workspace(ws.id, { [cur.id] = draft })
  if not ok_write then
    return nil, write_err
  end

  for k in pairs(cur) do
    if draft[k] == nil then
      cur[k] = nil
    end
  end
  for k, v in pairs(draft) do
    cur[k] = v
  end

  change_emitter.emit({ type = event_type, comment = cur, ws_id = ws.id })
  return cur, nil
end

---@param c PideComment|nil
---@return boolean
function M.is_sendable(c)
  if type(c) ~= "table" then
    return false
  end
  if
    c.persisted == "dismissed"
    or c.confirmation == "resolved"
    or c.origin_unverified == true
    or is_inflight(c)
  then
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
  local buf = (opts.buf and vim.api.nvim_buf_is_valid(opts.buf)) and opts.buf or nil
  local buf_ctx = buf and workspace.resolve_buffer_context(buf) or nil

  local target_ws_id = opts.ws_id
  if target_ws_id == nil and buf_ctx and buf_ctx.ws then
    target_ws_id = buf_ctx.ws.id
  end
  local ws, ws_err = workspace.resolve(target_ws_id, { writable = true })
  if not ws then
    return nil, ws_err
  end

  local trimmed = vim.trim(opts.text or "")
  if trimmed == "" then
    return nil, "comment text cannot be empty"
  end

  local raw_file = opts.file or (buf_ctx and buf_ctx.file)
  local rel_file = workspace.relative_path(ws.root, raw_file)
  if not rel_file then
    return nil, "comment file must be within workspace"
  end

  local side = opts.side or (buf_ctx and buf_ctx.side) or "modified"
  if not VALID_SIDES[side] then
    return nil, "invalid side: " .. tostring(side)
  end

  local source_type = opts.source_type or (buf_ctx and buf_ctx.source_type) or "file"
  if not VALID_SOURCE_TYPES[source_type] then
    return nil, "invalid source_type: " .. tostring(source_type)
  end

  local base_ref =
    workspace.resolve_base_ref(ws.root, opts.base_ref or (buf_ctx and buf_ctx.base_ref))
  if side == "base" and not base_ref then
    return nil, "failed to resolve base_ref"
  end

  local raw_target_ref = opts.target_ref or (buf_ctx and buf_ctx.target_ref)
  local target_ref = nil
  if type(raw_target_ref) == "string" and vim.trim(raw_target_ref) ~= "" then
    target_ref = workspace.resolve_base_ref(ws.root, raw_target_ref)
    if not target_ref then
      return nil, "failed to resolve target_ref"
    end
  end

  local raw_head_ref = opts.head_ref or (buf_ctx and buf_ctx.head_ref)
  local head_ref = nil
  if type(raw_head_ref) == "string" and vim.trim(raw_head_ref) ~= "" then
    head_ref = workspace.resolve_base_ref(ws.root, raw_head_ref)
    if not head_ref then
      return nil, "failed to resolve head_ref"
    end
  elseif target_ref ~= nil then
    head_ref = target_ref
  end

  local role = opts.role or "user"
  if not VALID_ROLES[role] then
    return nil, "invalid role: " .. tostring(role)
  end

  local persisted = opts.persisted or "draft"
  if not VALID_PERSISTED[persisted] then
    return nil, "invalid persisted status: " .. tostring(persisted)
  end

  local confirmation = opts.confirmation
  if confirmation ~= nil then
    if not VALID_CONFIRMATIONS[confirmation] then
      return nil, "invalid confirmation: " .. tostring(confirmation)
    end
    if persisted ~= "sent" then
      return nil, "confirmation requires persisted status 'sent'"
    end
  end

  local selected
  if opts.selected ~= nil then
    selected = opts.selected == true
  else
    selected = persisted == "draft"
  end

  local captured = comment_store.capture_source(
    ws,
    rel_file,
    side,
    base_ref,
    opts.start_line,
    opts.end_line,
    buf,
    target_ref,
    source_type
  )

  local ws_store = ensure_ws_store(ws.id)
  local seq = ws_store.next_seq
  while ws_store.by_id["C-" .. tostring(seq)] do
    seq = seq + 1
  end
  local id = "C-" .. tostring(seq)
  local next_seq = seq + 1

  local comment = {
    id = id,
    workspace_id = ws.id,
    source_origin = workspace.origin_of(ws),
    file = rel_file,
    source_type = source_type,
    side = side,
    base_ref = base_ref,
    target_ref = target_ref,
    head_ref = head_ref,
    review_run_id = util.non_empty(opts.review_run_id),
    origin = util.non_empty(opts.origin),
    evidence = type(opts.evidence) == "table" and vim.deepcopy(opts.evidence) or nil,
    revision = util.non_empty(opts.revision),
    range = captured.range,
    orig_range = captured.orig_range,
    quote = captured.quote,
    hash = captured.hash,
    doc_hash = source_type == "plan" and (opts.doc_hash or captured.doc_hash) or nil,
    snapshot = captured.snapshot,
    basis = captured.basis,
    anchor = "anchored",
    persisted = persisted,
    confirmation = confirmation,
    messages = {
      {
        role = role,
        text = trimmed,
        turn_ref = util.non_empty(opts.turn_ref),
        ts = tonumber(opts.ts) or os.time(),
      },
    },
    draft_follow_up = nil,
    selected = selected,
    target_thread_id = opts.target_thread_id,
    target_label = opts.target_label,
    target_origin = comment_origin.normalize_origin(opts.target_origin),
  }

  local ok_write, write_err = persist_workspace(ws.id, nil, next_seq, comment)
  if not ok_write then
    return nil, write_err
  end

  wire_ws_close_hook(ws)
  ws_store.by_id[comment.id] = comment
  table.insert(ws_store.order, comment.id)
  ws_store.next_seq = next_seq

  change_emitter.emit({ type = "created", comment = comment, ws_id = ws.id })
  return comment, nil
end

---@param ws_id_or_opts string|table
---@param maybe_opts? table
---@return PideComment|nil, string|nil
function M.create_reviewer_finding(ws_id_or_opts, maybe_opts)
  local opts
  if type(ws_id_or_opts) == "string" then
    opts = vim.tbl_extend("force", {}, type(maybe_opts) == "table" and maybe_opts or {}, {
      ws_id = ws_id_or_opts,
    })
  elseif type(ws_id_or_opts) == "table" then
    opts = vim.tbl_extend("force", {}, ws_id_or_opts)
  else
    return nil, "reviewer finding options must be a table"
  end

  opts.source_type = opts.source_type or "diff"
  opts.persisted = "sent"
  opts.confirmation = "pending"
  opts.role = "agent"
  opts.origin = "reviewer"
  opts.selected = false
  return M.create_comment(opts)
end

local function extract_hunk_excerpt(diff_hunk)
  if type(diff_hunk) ~= "string" or vim.trim(diff_hunk) == "" then
    return ""
  end
  local code_lines = {}
  for _, line in ipairs(vim.split(diff_hunk:gsub("\r\n", "\n"), "\n", { plain = true })) do
    if not vim.startswith(line, "@@") then
      local stripped = line:sub(1, 1):match("[ +%-]") and line:sub(2) or line
      table.insert(code_lines, stripped)
    end
  end
  if #code_lines == 0 then
    return ""
  end
  local start_idx = math.max(1, #code_lines - 3)
  local excerpt = {}
  for i = start_idx, #code_lines do
    table.insert(excerpt, code_lines[i])
  end
  return table.concat(excerpt, "\n")
end

local function read_local_lines_for_import(ws, rel_file, side, base_ref)
  if side == "base" then
    if util.non_empty(base_ref) then
      local out = util.run_git(ws.root, { "show", base_ref .. ":" .. rel_file })
      if type(out) == "string" then
        return workspace.lines_from_text(out)
      end
    end
    return nil
  end
  local lines = workspace.read_current_lines(ws, rel_file)
  return lines
end

local function read_commit_excerpt(ws, commit_id, rel_file, start_line, end_line)
  if not util.non_empty(commit_id) then
    return nil
  end
  local out = util.run_git(ws.root, { "show", commit_id .. ":" .. rel_file })
  if type(out) ~= "string" then
    return nil
  end
  local lines = workspace.lines_from_text(out)
  if start_line < 1 or end_line > #lines or start_line > end_line then
    return nil
  end
  local excerpt = {}
  for row = start_line, end_line do
    table.insert(excerpt, lines[row] or "")
  end
  return table.concat(excerpt, "\n")
end

---@param ws_id string
---@param remote PideCommentRemoteSource|table
---@return PideComment|nil
function M.find_by_remote(ws_id, remote)
  local key = comment_store.remote_dedupe_key(remote)
  if not key then
    return nil
  end
  local ws_store = store_by_ws[ws_id]
  if not ws_store then
    return nil
  end
  for _, cid in ipairs(ws_store.order) do
    local c = ws_store.by_id[cid]
    if c and c.remote and comment_store.remote_dedupe_key(c.remote) == key then
      return c
    end
  end
  return nil
end

local function normalize_import_remote(opts)
  local raw = type(opts.remote) == "table" and opts.remote or opts
  return comment_store.normalize_remote({
    kind = "pr_review",
    host = raw.host,
    repo = raw.repo,
    pr_number = raw.pr_number,
    pr_url = raw.pr_url,
    thread_id = raw.thread_id,
    thread_resolved = raw.thread_resolved,
    comment_id = raw.comment_id,
    in_reply_to_id = raw.in_reply_to_id,
    author = raw.author,
    body = raw.body,
    url = raw.url,
    path = raw.path or opts.file,
    line = raw.line,
    original_line = raw.original_line,
    start_line = raw.start_line,
    original_start_line = raw.original_start_line,
    side = raw.side,
    commit_id = raw.commit_id,
    original_commit_id = raw.original_commit_id,
    diff_hunk = raw.diff_hunk,
    outdated = raw.outdated,
    created_at = raw.created_at,
    updated_at = raw.updated_at,
  })
end

local function normalize_line_pair(start_line, end_line)
  local e = end_line or 1
  local s = start_line or e
  if s > e then
    s, e = e, s
  end
  return { start_line = math.max(1, s), end_line = math.max(1, e) }
end

local function resolve_import_anchor(ws, rel_file, side, base_ref, remote)
  local orig_range =
    normalize_line_pair(remote.original_start_line, remote.original_line or remote.line)
  local is_outdated = remote.outdated == true or remote.line == nil
  local local_lines = read_local_lines_for_import(ws, rel_file, side, base_ref)

  if not is_outdated then
    local live_range = normalize_line_pair(remote.start_line, remote.line)
    if local_lines and live_range.start_line >= 1 and live_range.end_line <= #local_lines then
      local excerpt = {}
      for row = live_range.start_line, live_range.end_line do
        table.insert(excerpt, local_lines[row] or "")
      end
      local quote = table.concat(excerpt, "\n")
      return {
        range = live_range,
        orig_range = orig_range,
        quote = quote,
        hash = vim.fn.sha256(quote),
        basis = workspace.build_basis(local_lines),
        anchor = "anchored",
      }
    end
  end

  local range = normalize_line_pair(
    remote.start_line or remote.original_start_line,
    remote.line or remote.original_line
  )
  local excerpt_commit
  if side == "base" then
    excerpt_commit = base_ref
  else
    excerpt_commit = remote.original_commit_id or remote.commit_id
  end
  local quote = read_commit_excerpt(
    ws,
    excerpt_commit,
    rel_file,
    orig_range.start_line,
    orig_range.end_line
  ) or extract_hunk_excerpt(remote.diff_hunk)
  remote.outdated = true
  return {
    range = range,
    orig_range = orig_range,
    quote = quote,
    hash = vim.fn.sha256(quote),
    basis = "",
    anchor = "outdated",
  }
end

---@param ws_id_or_opts string|table
---@param maybe_opts? table
---@return PideComment|nil, string|nil, { created: boolean, deduplicated: boolean }|nil
function M.import_pr_review_comment(ws_id_or_opts, maybe_opts)
  local opts
  if type(ws_id_or_opts) == "string" then
    opts = vim.tbl_extend("force", {}, type(maybe_opts) == "table" and maybe_opts or {}, {
      ws_id = ws_id_or_opts,
    })
  elseif type(ws_id_or_opts) == "table" then
    opts = vim.tbl_extend("force", {}, ws_id_or_opts)
  else
    return nil, "PR review import options must be a table", nil
  end

  local ws, ws_err = workspace.resolve(opts.ws_id, { writable = true })
  if not ws then
    return nil, ws_err, nil
  end

  local remote = normalize_import_remote(opts)
  if not remote then
    return nil, "remote review comment requires repo, pr_number, and comment_id", nil
  end
  if vim.trim(remote.body) == "" then
    return nil, "remote review comment body cannot be empty", nil
  end

  local existing = M.find_by_remote(ws.id, remote)
  if existing then
    return existing, nil, { created = false, deduplicated = true }
  end

  local raw_file = remote.path or opts.file
  local rel_file = workspace.relative_path(ws.root, raw_file)
  if not rel_file then
    return nil, "comment file must be within workspace", nil
  end
  remote.path = rel_file

  local raw_side = remote.side and remote.side:upper() or "RIGHT"
  local side = (raw_side == "LEFT" or raw_side == "BASE") and "base" or "modified"
  local base_ref = nil
  if side == "base" and util.non_empty(opts.base_ref) then
    base_ref = workspace.resolve_base_ref(ws.root, opts.base_ref)
  end
  local resolved = resolve_import_anchor(ws, rel_file, side, base_ref, remote)

  local ws_store = ensure_ws_store(ws.id)
  local seq = ws_store.next_seq
  while ws_store.by_id["C-" .. tostring(seq)] do
    seq = seq + 1
  end
  local id = "C-" .. tostring(seq)
  local next_seq = seq + 1

  local comment = {
    id = id,
    workspace_id = ws.id,
    source_origin = workspace.origin_of(ws),
    file = rel_file,
    source_type = "diff",
    side = side,
    base_ref = side == "base" and base_ref or nil,
    target_ref = nil,
    head_ref = util.non_empty(remote.commit_id),
    review_run_id = nil,
    origin = "pr_review",
    evidence = nil,
    revision = util.non_empty(remote.commit_id or remote.original_commit_id),
    range = comment_store.copy_range(resolved.range),
    orig_range = comment_store.copy_range(resolved.orig_range),
    quote = resolved.quote,
    hash = resolved.hash,
    doc_hash = nil,
    snapshot = {
      quote = resolved.quote,
      hash = resolved.hash,
      range = comment_store.copy_range(resolved.orig_range),
    },
    basis = resolved.basis,
    anchor = resolved.anchor,
    persisted = "sent",
    confirmation = "pending",
    messages = {},
    draft_follow_up = nil,
    selected = false,
    target_thread_id = nil,
    target_label = nil,
    target_origin = nil,
    remote = remote,
  }

  local ok_write, write_err = persist_workspace(ws.id, nil, next_seq, comment)
  if not ok_write then
    return nil, write_err, nil
  end

  wire_ws_close_hook(ws)
  ws_store.by_id[comment.id] = comment
  table.insert(ws_store.order, comment.id)
  ws_store.next_seq = next_seq

  change_emitter.emit({ type = "created", comment = comment, ws_id = ws.id })
  return comment, nil, { created = true, deduplicated = false }
end

---@param id string
---@param text string
---@param ws_id? string
---@return PideComment|nil, string|nil
function M.edit_draft(id, text, ws_id)
  return mutate_comment(id, ws_id, "updated", function(c)
    -- Sent comments are append-only; historical messages[] must never be mutated in place.
    if c.persisted ~= "draft" then
      return false, "cannot edit messages of non-draft comment"
    end
    local trimmed = vim.trim(text or "")
    if trimmed == "" then
      return false, "comment text cannot be empty"
    end
    if c.messages[1] then
      c.messages[1].text = trimmed
      c.messages[1].ts = os.time()
    else
      c.messages[1] = { role = "user", text = trimmed, turn_ref = nil, ts = os.time() }
    end
    return true
  end)
end

---@param id string
---@param text string|nil
---@param ws_id? string
---@return PideComment|nil, string|nil
function M.set_follow_up(id, text, ws_id)
  return mutate_comment(id, ws_id, "updated", function(c)
    if c.persisted == "dismissed" then
      return false, "cannot add follow-up to dismissed comment"
    end
    if c.persisted ~= "sent" then
      return false, "comment must be sent before adding a follow-up"
    end
    if c.confirmation == "resolved" then
      return false, "cannot add follow-up to resolved comment; reopen first"
    end
    if is_inflight(c) then
      return false, "cannot edit follow-up while queued or processing"
    end
    if text == nil then
      c.draft_follow_up = nil
      c.selected = false
    else
      local trimmed = type(text) == "string" and vim.trim(text) or ""
      if trimmed == "" then
        return false, "follow-up text cannot be empty"
      end
      c.draft_follow_up = trimmed
      c.selected = true
    end
    return true
  end)
end

local function append_message_internal(id, role, msg, ws_id, event_type)
  return mutate_comment(id, ws_id, event_type, function(c)
    if c.persisted ~= "sent" then
      return false, "cannot append message to non-sent comment"
    end
    if c.confirmation == "resolved" then
      return false, "cannot append message to resolved comment"
    end
    if not VALID_ROLES[role] then
      return false, "invalid message role"
    end
    local trimmed = type(msg) == "table" and type(msg.text) == "string" and vim.trim(msg.text) or ""
    if trimmed == "" then
      return false, "message text cannot be empty"
    end
    table.insert(c.messages, {
      role = role,
      text = trimmed,
      turn_ref = msg.turn_ref,
      ts = msg.ts or os.time(),
      run_id = util.non_empty(msg.run_id),
      child_thread_id = util.non_empty(msg.child_thread_id),
      execution_workspace_id = util.non_empty(msg.execution_workspace_id),
      execution_workspace_root = util.non_empty(msg.execution_workspace_root),
      execution_origin = comment_origin.normalize_origin(msg.execution_origin),
    })
    if msg.review_closure == false then
      c.review_closure = nil
    elseif msg.review_closure ~= nil then
      c.review_closure = vim.deepcopy(msg.review_closure)
    end
    if role == "agent" then
      c.confirmation = "pending"
      c.reply_notice = nil
    end
    return true
  end)
end

---@param id string
---@param notice PideCommentReplyNotice|nil
---@param ws_id_or_origin? string|PideWorkspaceOrigin
---@return PideComment|nil, string|nil
function M.set_reply_notice(id, notice, ws_id_or_origin)
  return mutate_comment(id, ws_id_or_origin, "updated", function(c)
    if c.persisted ~= "sent" or c.confirmation == "resolved" then
      return false, "reply notice applies only to open sent comments"
    end
    if notice == nil then
      c.reply_notice = nil
      return true
    end
    if
      type(notice) ~= "table"
      or not util.non_empty(notice.reason)
      or not util.non_empty(notice.text)
    then
      return false, "invalid reply notice"
    end
    c.reply_notice = {
      reason = notice.reason,
      text = vim.trim(notice.text),
      thread_id = util.non_empty(notice.thread_id),
      delivery_id = util.non_empty(notice.delivery_id),
      ts = tonumber(notice.ts) or os.time(),
    }
    return true
  end)
end

---@param id string
---@param msg { role: "user"|"agent", text: string, turn_ref?: string, ts?: integer }
---@param ws_id? string
---@return PideComment|nil, string|nil
function M.append_message(id, msg, ws_id)
  local role = type(msg) == "table" and msg.role or nil
  return append_message_internal(id, role, msg, ws_id, "message_appended")
end

---@param id string
---@param ws_id? string
---@return PideComment|nil, string|nil
function M.toggle_selected(id, ws_id)
  return mutate_comment(id, ws_id, "updated", function(c)
    if not M.is_sendable(c) then
      return false, "comment is not sendable"
    end
    c.selected = not c.selected
    return true
  end)
end

---@param id string
---@param msg { text: string, turn_ref?: string, ts?: integer }
---@param ws_id? string
---@return PideComment|nil, string|nil
function M.record_agent_reply(id, msg, ws_id)
  return append_message_internal(id, "agent", msg, ws_id, "agent_reply")
end

---@param dispatch PideCommentRollbackDispatch
---@return PideComment|nil, string|nil
function M.rollback_dispatch(dispatch)
  if type(dispatch) ~= "table" or type(dispatch.id) ~= "string" then
    return nil, "invalid rollback dispatch"
  end
  if dispatch.origin_unverified == true then
    return nil, "unverified comment origin"
  end
  local lookup_key
  if dispatch.source_origin ~= nil and dispatch.source_origin ~= vim.NIL then
    local origin = comment_origin.normalize_origin(dispatch.source_origin)
    if not origin then
      return nil, "invalid comment source_origin"
    end
    lookup_key = origin
  elseif dispatch.ws_id ~= nil then
    lookup_key = dispatch.ws_id
  else
    return nil, "unverified comment origin"
  end

  local has_full_snapshot = dispatch.prev_persisted ~= nil
  return mutate_comment(dispatch.id, lookup_key, "rolled_back", function(c)
    if c.persisted == "dismissed" or c.confirmation == "resolved" then
      return false, "cannot roll back closed comment"
    end
    c.processing = false
    c.queued = false
    c.reply_notice = nil
    if dispatch.mode == "follow_up" then
      local expected = type(dispatch.prev_text) == "string" and vim.trim(dispatch.prev_text) or ""
      local popped_text = nil
      local last = c.messages[#c.messages]
      local can_pop = #c.messages > 1 or (c.origin == "pr_review" and #c.messages >= 1)
      if can_pop and last and last.role == "user" and (expected == "" or last.text == expected) then
        popped_text = table.remove(c.messages).text
      end
      local restored = expected ~= "" and expected or popped_text or c.draft_follow_up
      c.persisted = VALID_PERSISTED[dispatch.prev_persisted] and dispatch.prev_persisted or "sent"
      c.draft_follow_up = restored
      c.selected = restored ~= nil and vim.trim(restored) ~= ""
      if has_full_snapshot then
        c.confirmation = dispatch.prev_confirmation
        c.target_thread_id = dispatch.prev_target_thread_id
        c.target_label = dispatch.prev_target_label
        c.target_origin = comment_origin.normalize_origin(dispatch.prev_target_origin)
      else
        c.confirmation = dispatch.prev_confirmation or "pending"
        if dispatch.prev_target_thread_id ~= nil then
          c.target_thread_id = dispatch.prev_target_thread_id
        end
        if dispatch.prev_target_label ~= nil then
          c.target_label = dispatch.prev_target_label
        end
        if dispatch.prev_target_origin ~= nil then
          c.target_origin = comment_origin.normalize_origin(dispatch.prev_target_origin)
        end
      end
      c.review_closure = type(dispatch.prev_review_closure) == "table"
          and vim.deepcopy(dispatch.prev_review_closure)
        or nil
    else
      c.persisted = VALID_PERSISTED[dispatch.prev_persisted] and dispatch.prev_persisted or "draft"
      c.selected = true
      c.confirmation = has_full_snapshot and dispatch.prev_confirmation or nil
      if
        type(dispatch.prev_text) == "string"
        and vim.trim(dispatch.prev_text) ~= ""
        and type(c.messages[1]) == "table"
      then
        c.messages[1].text = vim.trim(dispatch.prev_text)
      end
      c.target_thread_id = dispatch.prev_target_thread_id
      c.target_label = dispatch.prev_target_label
      c.target_origin = comment_origin.normalize_origin(dispatch.prev_target_origin)
      c.review_closure = type(dispatch.prev_review_closure) == "table"
          and vim.deepcopy(dispatch.prev_review_closure)
        or nil
    end
    return true
  end)
end

---@param id string
---@param opts? PideCommentMarkSentOpts
---@param ws_id_or_origin? string|PideWorkspaceOrigin
---@return PideComment|nil, string|nil
function M.mark_sent(id, opts, ws_id_or_origin)
  opts = opts or {}
  local target_key = ws_id_or_origin or opts.source_origin or opts.ws_id
  local next_confirmation = "pending"
  if opts.await_reply == true then
    next_confirmation = nil
  end
  return mutate_comment(id, target_key, "sent", function(c)
    if not M.is_sendable(c) then
      return false, "comment is not sendable"
    end
    if c.persisted == "draft" then
      c.persisted = "sent"
      c.confirmation = next_confirmation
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
      c.confirmation = next_confirmation
      c.selected = false
    end
    if opts.target_thread_id ~= nil then
      c.target_thread_id = opts.target_thread_id
    end
    if opts.target_label ~= nil then
      c.target_label = opts.target_label
    end
    if opts.target_origin == false then
      c.target_origin = nil
    elseif opts.target_origin ~= nil then
      c.target_origin = comment_origin.normalize_origin(opts.target_origin)
    end
    if opts.review_closure == false then
      c.review_closure = nil
    elseif opts.review_closure ~= nil then
      c.review_closure = vim.deepcopy(opts.review_closure)
    end
    c.reply_notice = nil
    -- Set in-flight runtime flags inside mutate_comment so UI listeners see them immediately.
    if opts.runtime_status == "queued" then
      c.queued = true
      c.processing = false
    elseif opts.runtime_status == "processing" then
      c.queued = false
      c.processing = true
    elseif opts.runtime_status == false then
      c.queued = false
      c.processing = false
    end
    return true
  end)
end

---@param id string
---@param ws_id? string
---@return PideComment|nil, string|nil
function M.set_resolved(id, ws_id)
  return mutate_comment(id, ws_id, "resolved", function(c)
    if c.persisted ~= "sent" then
      return false, "only sent comments can be resolved"
    end
    if is_inflight(c) then
      return false, "cannot resolve comment while queued or processing"
    end
    c.confirmation = "resolved"
    c.selected = false
    c.reply_notice = nil
    return true
  end)
end

---@param id string
---@param ws_id? string
---@return PideComment|nil, string|nil
function M.reopen(id, ws_id)
  return mutate_comment(id, ws_id, "reopened", function(c)
    if c.persisted ~= "sent" or c.confirmation ~= "resolved" then
      return false, "only resolved comments can be reopened"
    end
    c.confirmation = "pending"
    return true
  end)
end

---@param id string
---@param ws_id? string
---@return PideComment|nil, string|nil
function M.dismiss(id, ws_id)
  return mutate_comment(id, ws_id, "dismissed", function(c)
    c.persisted = "dismissed"
    c.selected = false
    c.draft_follow_up = nil
    c.reply_notice = nil
    return true
  end)
end

local function validate_relocation_patch(cur, patch)
  if cur.persisted == "dismissed" then
    return nil, "cannot relocate dismissed comment"
  end

  local next_start = cur.range.start_line
  local next_end = cur.range.end_line
  if patch.range ~= nil then
    if type(patch.range) ~= "table" then
      return nil, "invalid range"
    end
    local s = math.floor(tonumber(patch.range.start_line) or 0)
    local e = math.floor(tonumber(patch.range.end_line) or 0)
    if s < 1 or e < s then
      return nil, "invalid range bounds"
    end
    next_start, next_end = s, e
  end

  local next_anchor = cur.anchor
  if patch.anchor ~= nil then
    if not VALID_ANCHORS[patch.anchor] then
      return nil, "invalid anchor: " .. tostring(patch.anchor)
    end
    next_anchor = patch.anchor
  end

  local next_basis = cur.basis
  if patch.basis ~= nil then
    if type(patch.basis) ~= "string" then
      return nil, "invalid basis"
    end
    next_basis = patch.basis
  end

  return {
    range = { start_line = next_start, end_line = next_end },
    anchor = next_anchor,
    basis = next_basis,
    range_changed = next_start ~= cur.range.start_line or next_end ~= cur.range.end_line,
    anchor_changed = next_anchor ~= cur.anchor,
    basis_changed = next_basis ~= cur.basis,
  },
    nil
end

---@param ws_id string
---@param patches PideCommentRelocationPatch[]
---@param opts? PideBatchRelocationOpts
---@return PideComment[]|nil, string|nil
function M.batch_update_relocations(ws_id, patches, opts)
  if type(patches) ~= "table" then
    return nil, "invalid relocation patches"
  end
  opts = opts or {}
  local should_write = opts.persist ~= false
  local ws, ws_err = workspace.resolve(ws_id, { writable = should_write, allow_archived = true })
  if not ws then
    return nil, ws_err
  end

  local sync = opts.sync == true
  local ws_store = ensure_ws_store(ws.id)
  local overrides = {}
  local updated_ids = {}
  local seen_updated = {}
  local changed_files = {}
  local seen_files = {}
  local has_structural_change = false

  for _, patch in ipairs(patches) do
    if type(patch) ~= "table" or type(patch.id) ~= "string" then
      return nil, "invalid relocation patch"
    end
    local cur = M.get(patch.id, ws.id)
    if not cur then
      return nil, "unknown comment: " .. tostring(patch.id)
    end
    local base = overrides[cur.id] or cur
    local checked, err = validate_relocation_patch(base, patch)
    if not checked then
      return nil, err
    end
    if checked.range_changed or checked.anchor_changed or checked.basis_changed then
      -- Identity (`id`, `snapshot`) is immutable; update only `range`, `anchor`, `basis`.
      local draft = overrides[cur.id] or vim.deepcopy(cur)
      draft.range = checked.range
      draft.anchor = checked.anchor
      draft.basis = checked.basis
      overrides[cur.id] = draft
      if not seen_updated[cur.id] then
        seen_updated[cur.id] = true
        table.insert(updated_ids, cur.id)
      end
      if checked.range_changed or checked.anchor_changed then
        has_structural_change = true
        if cur.file ~= "" and not seen_files[cur.file] then
          seen_files[cur.file] = true
          table.insert(changed_files, cur.file)
        end
      end
    end
  end

  local has_changes = #updated_ids > 0
  if should_write then
    -- Skip disk I/O during non-sync typing ticks when only `basis` changed;
    -- flush deferred `basis` updates on the next structural/pre-send `sync = true` save.
    local should_persist = has_structural_change or (sync and (has_changes or ws_store.unflushed))
    if should_persist then
      local ok_write, write_err = persist_workspace(ws.id, overrides, nil, nil, { sync = sync })
      if not ok_write then
        return nil, write_err
      end
    elseif has_changes then
      ws_store.unflushed = true
    end
  end

  local updated = {}
  for _, cid in ipairs(updated_ids) do
    local cur = ws_store.by_id[cid]
    local draft = overrides[cid]
    if cur and draft then
      cur.range = draft.range
      cur.anchor = draft.anchor
      cur.basis = draft.basis
      table.insert(updated, cur)
    end
  end

  if has_structural_change then
    change_emitter.emit({
      type = "relocated",
      ws_id = ws.id,
      files = changed_files,
      comments = updated,
      comment = #updated == 1 and updated[1] or nil,
    })
  end
  return updated, nil
end

---@param id string
---@param patch PideCommentRelocationPatch
---@param ws_id? string
---@param opts? PideBatchRelocationOpts
---@return PideComment|nil, string|nil
function M.update_relocation(id, patch, ws_id, opts)
  if type(patch) ~= "table" then
    return nil, "invalid relocation patch"
  end
  local cur = M.get(id, ws_id)
  if not cur then
    return nil, "unknown comment: " .. tostring(id)
  end
  local sync = not opts or opts.sync ~= false
  local updated, err = M.batch_update_relocations(cur.workspace_id, {
    {
      id = id,
      range = patch.range,
      anchor = patch.anchor,
      basis = patch.basis,
    },
  }, { sync = sync })
  if not updated then
    return nil, err
  end
  return cur, nil
end

-- Live drift: extmark-derived range updates advance both the range and its
-- basis, so the (basis, range) snapshot pair stays consistent for the next
-- validation pass (otherwise the diff would map an already-drifted range twice).
---@param id string
---@param range PideCommentRange
---@param basis string
---@param ws_id? string
---@return boolean changed
function M.update_live_range(id, range, basis, ws_id)
  local c = M.get(id, ws_id)
  if not c then
    return false
  end
  if
    c.range.start_line == range.start_line
    and c.range.end_line == range.end_line
    and c.basis == basis
  then
    return false
  end
  c.range = { start_line = range.start_line, end_line = range.end_line }
  c.basis = basis
  c.pending_persist = true
  change_emitter.emit({ type = "live_range", comment = c, ws_id = c.workspace_id })
  return true
end

---@param source_origin PideWorkspaceOrigin|table|nil
---@param id string
---@return PideComment|nil
function M.get_by_origin(source_origin, id)
  if type(id) ~= "string" or id == "" then
    return nil
  end
  local origin = comment_origin.normalize_origin(source_origin)
  if not origin then
    return nil
  end
  local ws = workspace.resolve_origin(origin, { allow_archived = true })
  if not ws then
    return nil
  end
  local ws_store = store_by_ws[ws.id]
  local c = ws_store and ws_store.by_id[id] or nil
  if not c or c.origin_unverified or not workspace.same_origin(c.source_origin, origin) then
    return nil
  end
  return c
end

---@param id string
---@param ws_id_or_origin? string|PideWorkspaceOrigin
---@return PideComment|nil
function M.get(id, ws_id_or_origin)
  if type(ws_id_or_origin) == "table" then
    return M.get_by_origin(ws_id_or_origin, id)
  end
  if ws_id_or_origin ~= nil then
    local ws_store = store_by_ws[ws_id_or_origin]
    return ws_store and ws_store.by_id[id] or nil
  end
  local cur_ws = workspace.current()
  if cur_ws then
    local cur_store = store_by_ws[cur_ws.id]
    if cur_store and cur_store.by_id[id] then
      return cur_store.by_id[id]
    end
  end
  for _, key in ipairs(ws_store_order) do
    local ws_store = store_by_ws[key]
    if ws_store and ws_store.by_id[id] then
      return ws_store.by_id[id]
    end
  end
  return nil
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

local function append_filtered(out, ws_store, filter)
  if not ws_store then
    return
  end
  for _, id in ipairs(ws_store.order) do
    local c = ws_store.by_id[id]
    if c and matches_filter(c, filter) then
      table.insert(out, c)
    end
  end
end

---@param ws_id? string
---@param filter? table|fun(c: PideComment): boolean
---@return PideComment[]
function M.list(ws_id, filter)
  local out = {}
  if ws_id ~= nil then
    append_filtered(out, store_by_ws[ws_id], filter)
    return out
  end
  for _, key in ipairs(ws_store_order) do
    append_filtered(out, store_by_ws[key], filter)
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
  local ws_store = store_by_ws[ws_id]
  if not ws_store then
    return nil, {}
  end
  local ws = workspace.get(ws_id)
  local rel_file = (ws and workspace.relative_path(ws.root, file)) or file
  local matches = {}
  for _, id in ipairs(ws_store.order) do
    local c = ws_store.by_id[id]
    if c and c.file == rel_file then
      local ok_dismissed = opts.include_dismissed == true or c.persisted ~= "dismissed"
      local ok_side = opts.side == nil or c.side == opts.side
      local ok_source = opts.source_type == nil or c.source_type == opts.source_type
      local ok_target = opts.match_target_ref ~= true or c.target_ref == opts.target_ref
      if ok_dismissed and ok_side and ok_source and ok_target then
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
  if type(ws) ~= "table" or not ws.store then
    return {}, "invalid workspace"
  end

  local cached = loaded_stores[ws.store]
  if cached then
    if not cached.ok then
      return {}, cached.err
    end
    return M.list(ws.id, { include_dismissed = true }), nil
  end

  local saved, read_err = comment_store.load_workspace(ws)
  if not saved then
    loaded_stores[ws.store] = { ok = false, err = read_err }
    return {}, read_err
  end

  local ws_store = ensure_ws_store(ws.id)
  local max_seq = 0
  local restored = {}
  for _, raw in ipairs(saved.comments or {}) do
    if type(raw) == "table" and type(raw.id) == "string" and raw.id ~= "" then
      local seq = parse_comment_seq(raw.id)
      if seq and seq > max_seq then
        max_seq = seq
      end
      -- Per-workspace stores keep immutable comment IDs intact across workspaces.
      if ws_store.by_id[raw.id] then
        table.insert(restored, ws_store.by_id[raw.id])
      else
        local comment = comment_store.normalize_restored(ws, raw)
        ws_store.by_id[comment.id] = comment
        table.insert(ws_store.order, comment.id)
        table.insert(restored, comment)
      end
    end
  end

  local saved_next = tonumber(saved.next_seq) or 1
  ws_store.next_seq = math.max(ws_store.next_seq, saved_next, max_seq + 1)
  wire_ws_close_hook(ws)
  loaded_stores[ws.store] = { ok = true, err = nil }
  change_emitter.emit({ type = "restored", ws_id = ws.id, count = #restored })
  return restored, nil
end

---@param fn fun(ev: table)
---@return fun() unsubscribe
function M.on_change(fn)
  return change_emitter.on(fn)
end

function M.reset()
  for _, ws_id in ipairs(ws_store_order) do
    flush_workspace_if_dirty(ws_id)
  end
  comment_store.reset()
  store_by_ws = {}
  ws_store_order = {}
  loaded_stores = setmetatable({}, { __mode = "k" })
  config = {}
  change_emitter.emit({ type = "reset" })
  change_emitter.clear()
end

return M
