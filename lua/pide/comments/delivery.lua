--- Delivery-batch registry, reply attribution, notice formatting, and reply status emission.
local comment_origin = require("pide.comments.origin")
local comment_protocol = require("pide.comments.protocol")
local comment_state = require("pide.comments.state")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local ACTIVE_BATCH_STATES = {
  queued = true,
  processing = true,
}

local batches_by_delivery = {}
local batch_order = {}

---@param batch table|nil
---@return boolean
function M.is_active(batch)
  return batch ~= nil and ACTIVE_BATCH_STATES[batch.state] == true
end

---@param reason string
---@param comment_id string|nil
---@param thread_id string|nil
---@param delivery_id string|nil
---@param opts? { subagent?: boolean, ts?: integer }
---@return PideCommentReplyNotice
function M.build_reply_notice(reason, comment_id, thread_id, delivery_id, opts)
  local is_subagent = type(opts) == "table" and opts.subagent == true
  local reply_noun = is_subagent and "Subagent reply" or "Reply"
  local run_noun = is_subagent and "Subagent run" or "Run"
  local thread_noun = is_subagent and "child thread" or "Thread"
  local text
  if reason == "partial_reply" then
    text = string.format(
      "%s omitted this comment — inspect %s before resolving",
      reply_noun,
      thread_noun
    )
  elseif reason == "duplicate_tag" then
    text = string.format(
      "%s contained duplicate [%s] tags — inspect %s before resolving",
      reply_noun,
      tostring(comment_id),
      thread_noun
    )
  elseif reason == "preempted" then
    text = string.format(
      "%s was preempted by steer/interruption — inspect %s before resolving",
      run_noun,
      thread_noun
    )
  elseif reason == "aborted" then
    text = string.format(
      "%s was aborted/cancelled before final reply — inspect %s",
      run_noun,
      thread_noun
    )
  elseif reason == "error" then
    text =
      string.format("%s ended with error before final reply — inspect %s", run_noun, thread_noun)
  else
    reason = "ambiguous"
    text = string.format(
      "%s attribution was ambiguous — inspect %s before resolving",
      reply_noun,
      thread_noun
    )
  end
  return {
    reason = reason,
    text = text,
    thread_id = util.non_empty(thread_id),
    delivery_id = util.non_empty(delivery_id),
    ts = (type(opts) == "table" and tonumber(opts.ts)) or os.time(),
  }
end

---@class PideReplyStatusOpts
---@field thread_id? string
---@field delivery_id? string
---@field run_id? string
---@field replied_ids? string[]
---@field unverified_ids? string[]
---@field cleared_ids? string[]
---@field cross_workspace? boolean

---@param emitter table
---@param opts PideReplyStatusOpts
function M.emit_reply_status(emitter, opts)
  local replied_ids = opts.replied_ids or {}
  local unverified_ids = opts.unverified_ids or {}
  local cleared_ids = opts.cleared_ids or {}
  if #replied_ids > 0 then
    emitter.emit({
      type = "replied",
      run_id = opts.run_id,
      thread_id = opts.thread_id,
      delivery_id = opts.delivery_id,
      comment_ids = replied_ids,
      unverified_ids = #unverified_ids > 0 and unverified_ids or nil,
      cross_workspace = opts.cross_workspace,
    })
  end
  if #unverified_ids > 0 then
    emitter.emit({
      type = "unverified",
      run_id = opts.run_id,
      thread_id = opts.thread_id,
      delivery_id = opts.delivery_id,
      comment_ids = unverified_ids,
    })
  elseif #replied_ids == 0 and #cleared_ids > 0 then
    emitter.emit({
      type = "cleared",
      run_id = opts.run_id,
      thread_id = opts.thread_id,
      delivery_id = opts.delivery_id,
      comment_ids = cleared_ids,
    })
  end
end

---@param delivery_id string
---@param thread_id string
---@param comment_list PideComment[]
---@return table
function M.create_batch(delivery_id, thread_id, comment_list)
  local items = {}
  local items_by_key = {}
  for _, c in ipairs(comment_list) do
    local source_origin = comment_origin.origin_of_comment(c)
    local key = comment_origin.comment_key(source_origin, c.id)
      or (tostring(c.workspace_id) .. "\0" .. c.id)
    local entry = {
      id = c.id,
      ws_id = c.workspace_id,
      source_origin = source_origin,
      archived = false,
      rolled_back = false,
    }
    table.insert(items, entry)
    items_by_key[key] = entry
  end

  local batch = {
    delivery_id = delivery_id,
    thread_id = thread_id,
    state = "submitting",
    items = items,
    items_by_key = items_by_key,
    buffered_events = {},
  }
  batches_by_delivery[delivery_id] = batch
  table.insert(batch_order, delivery_id)
  return batch
end

---@param delivery_id string|nil
---@return table|nil
function M.get(delivery_id)
  return type(delivery_id) == "string" and batches_by_delivery[delivery_id] or nil
end

---@param delivery_id string
function M.drop(delivery_id)
  batches_by_delivery[delivery_id] = nil
  for i = #batch_order, 1, -1 do
    if batch_order[i] == delivery_id then
      table.remove(batch_order, i)
      break
    end
  end
end

---@param old_id string
---@param new_id string
function M.rekey(old_id, new_id)
  if old_id == new_id then
    return
  end
  local batch = batches_by_delivery[old_id]
  if not batch then
    return
  end
  batches_by_delivery[old_id] = nil
  batch.delivery_id = new_id
  batches_by_delivery[new_id] = batch
  for i, existing_id in ipairs(batch_order) do
    if existing_id == old_id then
      batch_order[i] = new_id
      break
    end
  end
end

---@param thread_id string
---@return table[]
function M.batches_for_thread(thread_id)
  local list = {}
  for _, did in ipairs(batch_order) do
    local b = batches_by_delivery[did]
    if b and b.thread_id == thread_id then
      table.insert(list, b)
    end
  end
  return list
end

---@param batch table
---@return string[]
function M.comment_ids(batch)
  local ids = {}
  for _, item in ipairs(batch.items) do
    table.insert(ids, item.id)
  end
  return ids
end

---@param batch table
---@param rec table
function M.buffer_event(batch, rec)
  if type(batch.buffered_events) ~= "table" then
    batch.buffered_events = {}
  end
  table.insert(batch.buffered_events, rec)
end

---@param batch table
---@return table[]|nil
function M.take_buffered_events(batch)
  local events = batch.buffered_events
  batch.buffered_events = nil
  if type(events) ~= "table" or #events == 0 then
    return nil
  end
  return events
end

-- Unified transition for initial, follow-up, immediate, and queued dispatches:
-- sets runtime flags inside mark_sent before any UI change/status listener fires.
---@param batch table
---@param target table
---@param rt_status "queued"|"processing"|false
function M.transition_batch_sent(batch, target, rt_status)
  local target_origin = workspace.origin_of(target.ws_id)
  for _, item in ipairs(batch.items) do
    local lookup = item.source_origin or item.ws_id
    comment_state.mark_sent(item.id, {
      ws_id = item.ws_id,
      source_origin = item.source_origin,
      target_thread_id = target.id,
      target_label = target.title,
      target_origin = target_origin,
      await_reply = true,
      review_closure = false,
      runtime_status = rt_status,
    }, lookup)
  end
end

---@param batch table
---@param notice_reason string|nil
---@param thread_id? string
---@return string[]
function M.clear_batch_items(batch, notice_reason, thread_id)
  local ids = {}
  for _, item in ipairs(batch.items) do
    if not item.archived and not item.rolled_back then
      local lookup = item.source_origin or item.ws_id
      comment_state.clear_runtime_flags(item.id, lookup)
      if notice_reason ~= nil then
        comment_state.set_reply_notice(
          item.id,
          M.build_reply_notice(
            notice_reason,
            item.id,
            thread_id or batch.thread_id,
            batch.delivery_id
          ),
          lookup
        )
      end
      table.insert(ids, item.id)
    end
  end
  return ids
end

---@param batch table
---@param thread_id string
---@return string[]
function M.mark_batch_processing(batch, thread_id)
  local ids = {}
  for _, item in ipairs(batch.items) do
    if not item.archived and not item.rolled_back then
      local lookup = item.source_origin or item.ws_id
      local c = item.source_origin and comment_state.get_by_origin(item.source_origin, item.id)
        or comment_state.get(item.id, item.ws_id)
      if c and c.target_thread_id == thread_id and c.persisted == "sent" then
        comment_state.mark_processing(item.id, lookup)
        table.insert(ids, item.id)
      end
    end
  end
  return ids
end

---@param thread_id string
---@param key string
function M.mark_item_rolled_back(thread_id, key)
  for _, did in ipairs(batch_order) do
    local b = batches_by_delivery[did]
    if
      b
      and b.thread_id == thread_id
      and (ACTIVE_BATCH_STATES[b.state] or b.state == "submitting")
    then
      local item = b.items_by_key[key]
      if item and not item.rolled_back then
        item.rolled_back = true
        local all_rolled = true
        for _, entry in ipairs(b.items) do
          if not entry.rolled_back then
            all_rolled = false
            break
          end
        end
        if all_rolled then
          b.state = "rolled_back"
        end
        return
      end
    end
  end
end

---@param batch table
function M.update_completion_state(batch)
  local archived_count = 0
  local open_count = 0
  for _, item in ipairs(batch.items) do
    if not item.rolled_back then
      open_count = open_count + 1
      if item.archived then
        archived_count = archived_count + 1
      end
    end
  end
  if open_count > 0 and archived_count == open_count then
    batch.state = "completed"
  elseif archived_count > 0 then
    batch.state = "partial"
  else
    batch.state = "unverified"
  end
end

---@param th table
---@param turn_info table
---@param entries table[]
---@param is_unambiguous boolean
---@return string[], string[]
function M.apply_replies(th, turn_info, entries, is_unambiguous)
  local origin_count_by_id = {}
  local candidates = {}
  for _, entry in ipairs(entries) do
    local c = entry.source_origin and comment_state.get_by_origin(entry.source_origin, entry.id)
      or nil
    if c and c.persisted == "sent" and c.confirmation ~= "resolved" then
      table.insert(candidates, entry)
      local bucket = origin_count_by_id[entry.id]
      if not bucket then
        bucket = {}
        origin_count_by_id[entry.id] = bucket
      end
      local ok = comment_origin.origin_key(entry.source_origin)
      if ok and not bucket[ok] then
        bucket[ok] = true
        bucket._n = (bucket._n or 0) + 1
      end
    end
  end

  local any_collision = false
  local eligible_ids = {}
  local seen_eligible_id = {}
  for _, entry in ipairs(candidates) do
    local counts = origin_count_by_id[entry.id]
    if counts and counts._n == 1 then
      if not seen_eligible_id[entry.id] then
        seen_eligible_id[entry.id] = true
        table.insert(eligible_ids, entry.id)
      end
    else
      any_collision = true
    end
  end

  local unambiguous = is_unambiguous and not any_collision
  local parsed, _, meta =
    comment_protocol.parse_comment_replies(turn_info.text or "", eligible_ids, {
      thread_label = th.title,
      thread_id = th.id,
    })

  local turn_ref = th.id .. ":" .. tostring(turn_info.entry_id or th.leaf_entry_id or "")
  local now = os.time()
  local replied_ids = {}
  local unverified_ids = {}

  for _, entry in ipairs(candidates) do
    local counts = origin_count_by_id[entry.id]
    local reply_text = parsed[entry.id]
    if not counts or counts._n ~= 1 then
      comment_state.set_reply_notice(
        entry.id,
        M.build_reply_notice("ambiguous", entry.id, th.id, entry.delivery_id, { ts = now }),
        entry.source_origin
      )
      table.insert(unverified_ids, entry.id)
    elseif meta.untagged then
      if unambiguous and type(reply_text) == "string" and reply_text ~= "" then
        local saved = comment_state.record_agent_reply(entry.id, {
          text = reply_text,
          turn_ref = turn_ref,
          ts = now,
        }, entry.source_origin)
        if saved then
          if entry.item then
            entry.item.archived = true
          end
          table.insert(replied_ids, entry.id)
        end
      else
        comment_state.set_reply_notice(
          entry.id,
          M.build_reply_notice("ambiguous", entry.id, th.id, entry.delivery_id, { ts = now }),
          entry.source_origin
        )
        table.insert(unverified_ids, entry.id)
      end
    else
      if type(reply_text) == "string" and reply_text ~= "" then
        local saved = comment_state.record_agent_reply(entry.id, {
          text = reply_text,
          turn_ref = turn_ref,
          ts = now,
        }, entry.source_origin)
        if saved then
          if entry.item then
            entry.item.archived = true
          end
          table.insert(replied_ids, entry.id)
        end
      else
        local reason = meta.duplicate_ids[entry.id] and "duplicate_tag" or "partial_reply"
        comment_state.set_reply_notice(
          entry.id,
          M.build_reply_notice(reason, entry.id, th.id, entry.delivery_id, { ts = now }),
          entry.source_origin
        )
        table.insert(unverified_ids, entry.id)
      end
    end
  end

  return replied_ids, unverified_ids
end

function M.reset()
  batches_by_delivery = {}
  batch_order = {}
end

return M
