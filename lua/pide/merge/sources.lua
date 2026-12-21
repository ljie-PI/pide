--- MergeSourceRef identity, PideContextAttachment validation, and source normalization.
local thread = require("pide.thread")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

M.MIN_SOURCES_ERR = "Merge requires at least 2 source Threads; use Fork for a single Thread"
M.CROSS_PROJECT_ERR = "Cross-project Merge is not supported"
M.READ_ONLY_ERR = "read_only"

M.ATTACHMENT_KINDS = { "comment", "plan", "artifact", "decision" }

local VALID_ATTACHMENT_KINDS = {}
for _, kind in ipairs(M.ATTACHMENT_KINDS) do
  VALID_ATTACHMENT_KINDS[kind] = true
end

---@class PideContextAttachment
---@field kind "comment"|"plan"|"artifact"|"decision"
---@field id string|nil
---@field path string|nil
---@field revision string|nil
---@field note string|nil

---@class PideMergeSourceRef
---@field thread_id string
---@field session_file string|nil
---@field branch_leaf_entry_id string|nil
---@field cutoff_entry_id string|nil
---@field attachments PideContextAttachment[]
---@field key string

local function normalize_optional_string(value, field_name)
  if value == nil then
    return nil, nil
  end
  if type(value) ~= "string" then
    return nil, string.format("invalid %s: expected string", field_name)
  end
  local trimmed = vim.trim(value)
  if trimmed == "" then
    return nil, nil
  end
  return trimmed, nil
end

local function escape_key_part(value)
  if type(value) ~= "string" or value == "" then
    return ""
  end
  return (value:gsub("%%", "%%25"):gsub("|", "%%7C"):gsub("=", "%%3D"))
end

--- Compute canonical identity key for `(thread_id, branch_leaf_entry_id, cutoff_entry_id)`.
---@param ref table
---@return string
function M.source_key(ref)
  local tid = escape_key_part(ref and ref.thread_id or "")
  local leaf = escape_key_part(ref and ref.branch_leaf_entry_id or "")
  local cutoff = escape_key_part(ref and ref.cutoff_entry_id or "")
  return string.format("thread=%s|branch=%s|cutoff=%s", tid, leaf, cutoff)
end

---@param raw any
---@return PideContextAttachment|nil, string|nil
function M.validate_attachment(raw)
  if type(raw) ~= "table" then
    return nil, "invalid attachment: expected table"
  end
  if type(raw.kind) ~= "string" or not VALID_ATTACHMENT_KINDS[raw.kind] then
    return nil, "invalid attachment kind: " .. tostring(raw.kind)
  end

  local id, id_err = normalize_optional_string(raw.id, "attachment.id")
  if id_err then
    return nil, id_err
  end
  local path, path_err = normalize_optional_string(raw.path, "attachment.path")
  if path_err then
    return nil, path_err
  end
  local revision, rev_err = normalize_optional_string(raw.revision, "attachment.revision")
  if rev_err then
    return nil, rev_err
  end
  local note, note_err = normalize_optional_string(raw.note, "attachment.note")
  if note_err then
    return nil, note_err
  end

  return {
    kind = raw.kind,
    id = id,
    path = path,
    revision = revision,
    note = note,
  },
    nil
end

---@param raw_list any
---@return PideContextAttachment[]|nil, string|nil
function M.validate_attachments(raw_list)
  if raw_list == nil then
    return {}, nil
  end
  if type(raw_list) ~= "table" then
    return nil, "invalid attachments: expected list"
  end
  if next(raw_list) ~= nil and #raw_list == 0 then
    return nil, "invalid attachments: expected list"
  end

  local out = {}
  for i = 1, #raw_list do
    local att, err = M.validate_attachment(raw_list[i])
    if not att then
      return nil, string.format("attachments[%d]: %s", i, tostring(err))
    end
    table.insert(out, att)
  end
  return out, nil
end

--- Normalize a legacy thread_id string, Thread table, or MergeSourceRef table.
---@param raw any
---@return PideMergeSourceRef|nil, string|nil
function M.normalize_source_ref(raw)
  if type(raw) == "string" then
    local tid = util.non_empty(vim.trim(raw))
    if not tid then
      return nil, "invalid source ref: empty thread_id"
    end
    local ref = {
      thread_id = tid,
      session_file = nil,
      branch_leaf_entry_id = nil,
      cutoff_entry_id = nil,
      attachments = {},
    }
    ref.key = M.source_key(ref)
    return ref, nil
  end

  if type(raw) ~= "table" then
    return nil, "invalid source ref: expected thread_id string, Thread table, or MergeSourceRef"
  end

  -- Legacy Phase 1 Thread table (`{ id = "...", session_file = ..., leaf_entry_id = ... }`).
  if raw.thread_id == nil and type(raw.id) == "string" then
    local tid = util.non_empty(vim.trim(raw.id))
    if not tid then
      return nil, "invalid source ref: empty thread id"
    end
    local session_file, sf_err = normalize_optional_string(raw.session_file, "session_file")
    if sf_err then
      return nil, sf_err
    end
    local leaf_id, leaf_err = normalize_optional_string(raw.leaf_entry_id, "leaf_entry_id")
    if leaf_err then
      return nil, leaf_err
    end
    local ref = {
      thread_id = tid,
      session_file = session_file,
      branch_leaf_entry_id = leaf_id,
      cutoff_entry_id = nil,
      attachments = {},
    }
    ref.key = M.source_key(ref)
    return ref, nil
  end

  if type(raw.thread_id) ~= "string" or vim.trim(raw.thread_id) == "" then
    return nil, "invalid source ref: missing thread_id"
  end

  local session_file, sf_err = normalize_optional_string(raw.session_file, "session_file")
  if sf_err then
    return nil, sf_err
  end
  local raw_leaf = raw.branch_leaf_entry_id
  if raw_leaf == nil then
    raw_leaf = raw.leaf_entry_id
  end
  local branch_leaf_id, leaf_err = normalize_optional_string(raw_leaf, "branch_leaf_entry_id")
  if leaf_err then
    return nil, leaf_err
  end
  local cutoff_id, cut_err = normalize_optional_string(raw.cutoff_entry_id, "cutoff_entry_id")
  if cut_err then
    return nil, cut_err
  end
  local attachments, att_err = M.validate_attachments(raw.attachments)
  if not attachments then
    return nil, att_err
  end

  local ref = {
    thread_id = vim.trim(raw.thread_id),
    session_file = session_file,
    branch_leaf_entry_id = branch_leaf_id,
    cutoff_entry_id = cutoff_id,
    attachments = attachments,
  }
  ref.key = M.source_key(ref)
  return ref, nil
end

--- Normalize and deduplicate source refs by canonical `(thread_id, branch_leaf, cutoff)` key.
---@param raw_list any
---@return PideMergeSourceRef[]|nil, string|nil
function M.normalize_source_refs(raw_list)
  if type(raw_list) ~= "table" then
    return nil, M.MIN_SOURCES_ERR
  end

  local refs = {}
  local seen = {}
  for _, raw in ipairs(raw_list) do
    local ref, err = M.normalize_source_ref(raw)
    if not ref then
      return nil, err
    end
    if not seen[ref.key] then
      seen[ref.key] = true
      table.insert(refs, ref)
    end
  end
  return refs, nil
end

---@param th table
---@return string|nil
function M.thread_project_id(th)
  local ws = workspace.get(th.ws_id)
  return (ws and ws.project_id) or th.project_id
end

---@param target_ws_id any
---@param project_id string|nil
---@return table|nil, string|nil
function M.validate_existing_target(target_ws_id, project_id)
  if type(target_ws_id) ~= "string" or vim.trim(target_ws_id) == "" then
    return nil, "unknown target workspace: " .. tostring(target_ws_id)
  end
  local target_ws, res_err = workspace.resolve(target_ws_id)
  if not target_ws then
    if res_err and res_err:find("not found", 1, true) then
      return nil, "unknown target workspace: " .. tostring(target_ws_id)
    end
    return nil, res_err
  end
  if type(project_id) ~= "string" or project_id == "" or target_ws.project_id ~= project_id then
    return nil, M.CROSS_PROJECT_ERR
  end
  local writable_ws, w_err = workspace.resolve(target_ws_id, { writable = true })
  if not writable_ws then
    if w_err == "read_only" then
      return nil, M.READ_ONLY_ERR
    end
    return nil, w_err
  end
  return writable_ws, nil
end

--- Normalize, hydrate from Thread records, deduplicate, and enforce >=2 same-Project sources.
---@param raw_list any
---@param opts? { target_ws_id?: string }
---@return table|nil, string|nil
function M.validate_source_refs(raw_list, opts)
  opts = opts or {}
  if type(raw_list) ~= "table" then
    return nil, M.MIN_SOURCES_ERR
  end

  local source_refs = {}
  local resolved_threads = {}
  local unique_threads = {}
  local unique_thread_ids = {}
  local source_keys = {}
  local seen_keys = {}
  local seen_thread_ids = {}

  for _, raw in ipairs(raw_list) do
    local ref, err = M.normalize_source_ref(raw)
    if not ref then
      return nil, err
    end
    local th = thread.get(ref.thread_id)
    if not th then
      return nil, "unknown thread: " .. ref.thread_id
    end
    if ref.session_file == nil then
      ref.session_file = util.non_empty(th.session_file)
    end
    -- Only default branch_leaf_entry_id when neither branch nor cutoff was explicitly specified.
    if ref.branch_leaf_entry_id == nil and ref.cutoff_entry_id == nil then
      ref.branch_leaf_entry_id = util.non_empty(th.leaf_entry_id)
    end
    ref.key = M.source_key(ref)

    if not seen_keys[ref.key] then
      seen_keys[ref.key] = true
      table.insert(source_refs, ref)
      table.insert(resolved_threads, th)
      table.insert(source_keys, ref.key)
      if not seen_thread_ids[th.id] then
        seen_thread_ids[th.id] = true
        table.insert(unique_threads, th)
        table.insert(unique_thread_ids, th.id)
      end
    end
  end

  if #source_refs < 2 then
    return nil, M.MIN_SOURCES_ERR
  end

  local project_id = nil
  local ws_ids = {}
  local seen_ws = {}
  for _, th in ipairs(unique_threads) do
    local pid = M.thread_project_id(th)
    if type(pid) ~= "string" or pid == "" then
      return nil, "source thread has no project_id: " .. th.id
    end
    if project_id == nil then
      project_id = pid
    elseif pid ~= project_id then
      return nil, M.CROSS_PROJECT_ERR
    end
    if not seen_ws[th.ws_id] then
      seen_ws[th.ws_id] = true
      table.insert(ws_ids, th.ws_id)
    end
  end

  if opts.target_ws_id ~= nil then
    local _, target_err = M.validate_existing_target(opts.target_ws_id, project_id)
    if target_err then
      return nil, target_err
    end
  end

  return {
    source_refs = source_refs,
    sources = resolved_threads,
    unique_threads = unique_threads,
    source_ids = unique_thread_ids,
    source_keys = source_keys,
    project_id = project_id,
    ws_ids = ws_ids,
    same_workspace = #ws_ids == 1,
    shared_ws_id = #ws_ids == 1 and ws_ids[1] or nil,
  },
    nil
end

return M
