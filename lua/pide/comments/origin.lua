--- Shared comment origin resolution, composite keying, dispatch snapshots, and batch splitting.
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local function norm_key_path(p)
  return util.is_windows() and p:lower() or p
end

---@param raw any
---@return PideWorkspaceOrigin|nil
function M.normalize_origin(raw)
  if raw == nil or raw == vim.NIL then
    return nil
  end
  return workspace.origin_of(raw)
end

---@param c PideComment|nil
---@return string
function M.pending_text(c)
  if type(c) ~= "table" then
    return ""
  end
  if c.persisted == "draft" then
    local first = type(c.messages) == "table" and c.messages[1] or nil
    return first and vim.trim(first.text or "") or ""
  end
  if c.persisted == "sent" and type(c.draft_follow_up) == "string" then
    return vim.trim(c.draft_follow_up)
  end
  return ""
end

---@param c PideComment|nil
---@param ws_hint? table|string|nil
---@return PideWorkspaceOrigin|nil
function M.origin_of_comment(c, ws_hint)
  if type(c) ~= "table" then
    return M.normalize_origin(ws_hint)
  end
  return M.normalize_origin(c.source_origin)
    or M.normalize_origin(ws_hint)
    or M.normalize_origin(c.workspace_id)
end

---@param origin PideWorkspaceOrigin|table|string|nil
---@return string|nil
function M.origin_key(origin)
  local o = M.normalize_origin(origin)
  if not o then
    return nil
  end
  return norm_key_path(o.project_id) .. "\0" .. norm_key_path(o.root)
end

---@param source_origin PideWorkspaceOrigin|table|string|nil
---@param id string|nil
---@return string|nil
function M.comment_key(source_origin, id)
  if type(id) ~= "string" or id == "" then
    return nil
  end
  local ok = M.origin_key(source_origin)
  if not ok then
    return nil
  end
  return ok .. "\0" .. id
end

---@class PideCommentDispatchSnapshotOpts
---@field source_ws? table|string|nil

---@param c PideComment
---@param opts? PideCommentDispatchSnapshotOpts
---@return PideCommentRollbackDispatch
function M.build_dispatch_snapshot(c, opts)
  opts = opts or {}
  local source_origin = M.origin_of_comment(c, opts.source_ws)
  local is_follow_up = c.persisted == "sent"
  return {
    id = c.id,
    ws_id = c.workspace_id,
    source_origin = source_origin,
    mode = is_follow_up and "follow_up" or "initial",
    prev_text = M.pending_text(c),
    prev_persisted = c.persisted,
    prev_confirmation = c.confirmation,
    prev_target_thread_id = c.target_thread_id,
    prev_target_label = c.target_label,
    prev_target_origin = M.normalize_origin(c.target_origin),
    prev_review_closure = type(c.review_closure) == "table" and vim.deepcopy(c.review_closure)
      or nil,
  }
end

---@param comments PideComment[]
---@param opts? PideCommentDispatchSnapshotOpts
---@return string[] ids
---@return PideCommentRollbackDispatch[] dispatches
function M.build_dispatch_records(comments, opts)
  local ids = {}
  local dispatches = {}
  local seen = {}
  for _, c in ipairs(comments or {}) do
    if type(c) == "table" and type(c.id) == "string" and c.id ~= "" then
      local snapshot = M.build_dispatch_snapshot(c, opts)
      local dedupe = M.comment_key(snapshot.source_origin, snapshot.id)
        or (tostring(snapshot.ws_id or "") .. "\0" .. snapshot.id)
      if not seen[dedupe] then
        seen[dedupe] = true
        table.insert(ids, snapshot.id)
        table.insert(dispatches, snapshot)
      end
    end
  end
  return ids, dispatches
end

--- Split a batch by source origin when identical `[C-<id>]` tags collide across origins.
---@param comments PideComment[]
---@param ws_hint? table|string|nil
---@return PideComment[][]
function M.split_batches_by_origin(comments, ws_hint)
  if type(comments) ~= "table" or #comments == 0 then
    return {}
  end

  local deduped = {}
  local seen_pair = {}
  local origin_by_id = {}
  local has_collision = false

  for i, c in ipairs(comments) do
    if type(c) == "table" and type(c.id) == "string" and c.id ~= "" then
      local ok = M.origin_key(M.origin_of_comment(c, ws_hint))
      local bucket_key = ok or ("__unverified__:" .. tostring(i))
      local pair_key = bucket_key .. "\0" .. c.id
      if not seen_pair[pair_key] then
        seen_pair[pair_key] = true
        table.insert(deduped, { comment = c, bucket_key = bucket_key })
        local prev_bucket = origin_by_id[c.id]
        if prev_bucket == nil then
          origin_by_id[c.id] = bucket_key
        elseif prev_bucket ~= bucket_key then
          has_collision = true
        end
      end
    end
  end

  if #deduped == 0 then
    return {}
  end

  if not has_collision then
    local single = {}
    for _, item in ipairs(deduped) do
      table.insert(single, item.comment)
    end
    return { single }
  end

  local batches = {}
  local batch_by_key = {}
  for _, item in ipairs(deduped) do
    local bucket = batch_by_key[item.bucket_key]
    if not bucket then
      bucket = {}
      batch_by_key[item.bucket_key] = bucket
      table.insert(batches, bucket)
    end
    table.insert(bucket, item.comment)
  end
  return batches
end

---@param dispatch table
---@param fallback_ws_or_origin? table|string|nil
---@return PideWorkspaceOrigin|nil, string|nil
function M.resolve_dispatch_origin(dispatch, fallback_ws_or_origin)
  if type(dispatch) ~= "table" or type(dispatch.id) ~= "string" or dispatch.id == "" then
    return nil, "invalid_dispatch"
  end
  if dispatch.origin_unverified == true then
    return nil, "unverified_origin"
  end
  if dispatch.source_origin ~= nil and dispatch.source_origin ~= vim.NIL then
    local origin = M.normalize_origin(dispatch.source_origin)
    if not origin then
      return nil, "invalid_origin"
    end
    return origin, nil
  end
  if fallback_ws_or_origin ~= nil then
    local fb_origin = M.normalize_origin(fallback_ws_or_origin)
    local fb_ws_id = type(fallback_ws_or_origin) == "table" and fallback_ws_or_origin.id
      or (type(fallback_ws_or_origin) == "string" and fallback_ws_or_origin or nil)
    if dispatch.ws_id == nil or (fb_ws_id ~= nil and dispatch.ws_id == fb_ws_id) then
      if fb_origin then
        return fb_origin, nil
      end
    end
    return nil, "unverified_origin"
  end
  if dispatch.ws_id ~= nil then
    local origin = M.normalize_origin(dispatch.ws_id)
    if origin then
      return origin, nil
    end
  end
  return nil, "unverified_origin"
end

return M
