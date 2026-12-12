--- Thread user-queue operations and unified 4-path rollback preserving `queue.system`.
local thread_attachments = require("pide.thread.attachments")
local thread_plan = require("pide.thread.plan")
local util = require("pide.util")

local M = {}

local queue_seq = 0

---@param input string|table
---@return table
function M.normalize_input(input)
  if type(input) == "string" then
    return {
      text = input,
      refs = {},
      attachments = {},
      comment_ids = {},
      comment_dispatches = {},
      dedupe_key = nil,
    }
  end
  return {
    text = input.text or "",
    refs = vim.deepcopy(input.refs or {}),
    attachments = vim.deepcopy(input.attachments or {}),
    comment_ids = vim.deepcopy(input.comment_ids or {}),
    comment_dispatches = vim.deepcopy(input.comment_dispatches or {}),
    dedupe_key = input.dedupe_key,
  }
end

---@param th table
---@param key string|nil
---@return boolean
function M.has_dedupe_key(th, key)
  if not key then
    return false
  end
  for _, lane in ipairs({ "steering", "follow_up" }) do
    for _, item in ipairs(th.queue[lane]) do
      if item.dedupe_key == key then
        return true
      end
    end
  end
  return false
end

---@param th table
---@param lane "steering"|"follow_up"
---@param payload table
---@return table
function M.enqueue(th, lane, payload)
  queue_seq = queue_seq + 1
  local item = {
    id = "q" .. tostring(queue_seq),
    lane = lane,
    text = payload.text,
    wire_text = thread_plan.attach_snapshot(th.plan, payload.text),
    refs = payload.refs,
    attachments = thread_attachments.clone_metadata_list(payload.attachments),
    comment_ids = payload.comment_ids,
    comment_dispatches = payload.comment_dispatches,
    dedupe_key = payload.dedupe_key,
  }
  table.insert(th.queue[lane], item)
  return item
end

---@param th table
---@param lane "steering"|"follow_up"
---@param index_or_id integer|string
---@return table|nil, string|nil
function M.remove_item(th, lane, index_or_id)
  if lane ~= "steering" and lane ~= "follow_up" then
    return nil, "cannot withdraw from lane: " .. tostring(lane)
  end
  local list = th.queue[lane]
  local idx = nil
  if type(index_or_id) == "number" then
    idx = index_or_id
  else
    for i, item in ipairs(list) do
      if item.id == index_or_id then
        idx = i
        break
      end
    end
  end
  if not idx or not list[idx] then
    return nil, "queue item not found"
  end
  return table.remove(list, idx), nil
end

---@param th table
---@param text string
---@return table|nil
function M.pop_matching(th, text)
  for _, lane in ipairs({ "steering", "follow_up" }) do
    local list = th.queue[lane]
    if #list > 0 and (list[1].wire_text == text or list[1].text == text) then
      return table.remove(list, 1)
    end
  end
  return nil
end

---@param th table
---@return table[]
function M.drain_user_queues(th)
  local drained = {}
  for _, lane in ipairs({ "steering", "follow_up" }) do
    for _, item in ipairs(th.queue[lane]) do
      table.insert(drained, item)
    end
    th.queue[lane] = {}
  end
  -- `th.queue.system` is intentionally untouched.
  return drained
end

local function merge_refs_dedup(existing, additions)
  local seen = {}
  local out = {}
  for _, list in ipairs({ existing or {}, additions or {} }) do
    for _, ref in ipairs(list) do
      if not seen[ref] then
        seen[ref] = true
        table.insert(out, ref)
      end
    end
  end
  return out
end

---@param th table
---@param items table[]
---@param emit_rollback fun(th: table, dispatches: table[])
---@return table
function M.rollback_items(th, items, emit_rollback)
  if not items or #items == 0 then
    return { count = 0, attachments = {}, comment_ids = {}, comment_dispatches = {} }
  end

  local draft_parts = {}
  if th.composer_draft and th.composer_draft ~= "" then
    table.insert(draft_parts, th.composer_draft)
  end

  local all_refs = {}
  local all_attachments = {}
  local all_comment_ids = {}
  local all_dispatches = {}

  for _, item in ipairs(items) do
    if item.text and item.text ~= "" then
      table.insert(draft_parts, item.text)
    end
    for _, ref in ipairs(item.refs or {}) do
      table.insert(all_refs, ref)
    end
    for _, att in ipairs(item.attachments or {}) do
      table.insert(all_attachments, att)
    end
    local dispatches = item.comment_dispatches
    if type(dispatches) ~= "table" or #dispatches == 0 then
      dispatches = {}
      for _, cid in ipairs(item.comment_ids or {}) do
        table.insert(dispatches, { id = cid, mode = "initial", prev_text = "" })
      end
    end
    for _, d in ipairs(dispatches) do
      table.insert(all_comment_ids, d.id)
      table.insert(all_dispatches, d)
    end
  end

  th.composer_draft = table.concat(draft_parts, "\n")
  th.composer_refs = merge_refs_dedup(th.composer_refs, all_refs)
  th.draft_attachments = thread_attachments.merge_dedup(th.draft_attachments, all_attachments)

  if #all_dispatches > 0 then
    emit_rollback(th, all_dispatches)
  end

  return {
    count = #items,
    attachments = thread_attachments.clone_metadata_list(all_attachments),
    comment_ids = all_comment_ids,
    comment_dispatches = all_dispatches,
  }
end

local function encode_item_images(item)
  if type(item.attachments) ~= "table" or #item.attachments == 0 then
    return nil, nil
  end
  local images, err = thread_attachments.build_images_payload(item.attachments)
  if not images then
    return nil, err or "failed to encode image attachments"
  end
  return #images > 0 and images or nil, nil
end

---@param th table
---@param rt table|nil
---@param emit_rollback? fun(th: table, dispatches: table[])
---@return table[]
function M.resync_client(th, rt, emit_rollback)
  local client = rt and rt.client or nil
  if not client or not client:is_alive() then
    return {}
  end
  client:call_sync("clear_queue", 1000)
  -- Re-check streaming state after clear_queue yields; idle steer/follow_up never run.
  if th.status ~= "running" or not rt.pi_streaming or not client:is_alive() then
    return {}
  end
  local failed = {}
  local function replay_lane(lane, send_fn)
    local kept = {}
    for _, item in ipairs(th.queue[lane]) do
      local images, err = encode_item_images(item)
      if err then
        table.insert(failed, item)
        util.notify(
          "Queued prompt rolled back (attachment unavailable): " .. tostring(err),
          vim.log.levels.WARN
        )
      else
        item.wire_text = thread_plan.attach_snapshot(th.plan, item.text)
        table.insert(kept, item)
        send_fn(client, item.wire_text, images)
      end
    end
    th.queue[lane] = kept
  end

  replay_lane("steering", client.steer)
  replay_lane("follow_up", client.follow_up)

  if #failed > 0 then
    M.rollback_items(th, failed, emit_rollback or function() end)
  end
  return failed
end

function M.reset()
  queue_seq = 0
end

return M
