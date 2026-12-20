--- Pure zero-RPC queue reconciliation and pre-flight disambiguation helpers.
local thread_queue = require("pide.thread.queue")

local M = {}

local function list_contains_text(list, text)
  if type(list) ~= "table" then
    return false
  end
  for _, s in ipairs(list) do
    if s == text then
      return true
    end
  end
  return false
end

local function lane_key_in_event(lane)
  return lane == "follow_up" and "followUp" or "steering"
end

---@param active_by_lane { steering: table[], follow_up: table[] }
---@param target_lane? "steering"|"follow_up"
---@param target_id? string
---@return boolean ok, string|nil err
function M.check_preflight_ambiguity(active_by_lane, target_lane, target_id)
  for _, lane in ipairs({ "steering", "follow_up" }) do
    local groups = {}
    for _, item in ipairs(active_by_lane[lane] or {}) do
      local key = item.wire_text or item.text or ""
      groups[key] = groups[key] or {}
      table.insert(groups[key], item)
    end
    for _, group in pairs(groups) do
      if #group >= 2 then
        local first = group[1]
        for i = 2, #group do
          if thread_queue.has_distinct_identity(first, group[i]) then
            return false,
              string.format(
                "ambiguous queue items in %s: identical text with distinct attachments/dispatches",
                lane
              )
          end
        end
        if target_id ~= nil and lane == target_lane then
          for _, item in ipairs(group) do
            if item.id == target_id then
              return false,
                string.format(
                  "ambiguous queue items in %s: multiple items share identical wire text",
                  lane
                )
            end
          end
        end
      end
    end
  end
  return true, nil
end

---@param op_updates table[]|nil
---@param lane "steering"|"follow_up"
---@param wire_text string
---@param pre_op_snapshot? table|nil
---@return boolean
function M.was_dropped_before_clear(op_updates, lane, wire_text, pre_op_snapshot)
  local ev_key = lane_key_in_event(lane)
  if
    type(pre_op_snapshot) == "table"
    and type(pre_op_snapshot[ev_key]) == "table"
    and not list_contains_text(pre_op_snapshot[ev_key], wire_text)
  then
    return true
  end
  if type(op_updates) ~= "table" or #op_updates == 0 then
    return false
  end
  for i = 1, #op_updates - 1 do
    local snap = op_updates[i]
    if type(snap) == "table" and type(snap[ev_key]) == "table" then
      if not list_contains_text(snap[ev_key], wire_text) then
        return true
      end
    end
  end
  return false
end

---@param snapshot_items table[]
---@param consumed_ids table<string, table>
---@param removed_texts string[]|nil
---@return table
function M.reconcile_lane(snapshot_items, consumed_ids, removed_texts)
  local by_id = {}
  local candidates = {}
  local consumed = {}

  for _, item in ipairs(snapshot_items or {}) do
    if consumed_ids[item.id] then
      by_id[item.id] = { status = "consumed", item = item }
      table.insert(consumed, item)
    else
      table.insert(candidates, item)
    end
  end

  if removed_texts == nil then
    local unknown = {}
    for _, item in ipairs(candidates) do
      local entry = {
        status = "unknown",
        item = item,
        reason = "clear_queue response missing removed item lists",
      }
      by_id[item.id] = entry
      table.insert(unknown, entry)
    end
    return {
      by_id = by_id,
      confirmed_removed = {},
      consumed = consumed,
      not_removed = {},
      unknown = unknown,
      unmatched_remote_texts = {},
    }
  end

  local cand_by_text = {}
  for idx, item in ipairs(candidates) do
    local key = item.wire_text or item.text or ""
    cand_by_text[key] = cand_by_text[key] or {}
    table.insert(cand_by_text[key], idx)
  end

  local rem_by_text = {}
  local unmatched_remote_texts = {}
  for r_idx, text in ipairs(removed_texts) do
    if cand_by_text[text] then
      rem_by_text[text] = rem_by_text[text] or {}
      table.insert(rem_by_text[text], r_idx)
    else
      table.insert(unmatched_remote_texts, text)
    end
  end

  local matched_pos = {}
  local not_removed = {}
  local unknown = {}

  for text, c_indices in pairs(cand_by_text) do
    local r_indices = rem_by_text[text] or {}
    if #r_indices == 0 then
      local reason = #unmatched_remote_texts > 0
          and "wire text mismatch (possible extension rewrite or out-of-band mutation)"
        or "item not present in clear_queue removed list"
      for _, c_idx in ipairs(c_indices) do
        local item = candidates[c_idx]
        local entry = {
          status = #unmatched_remote_texts > 0 and "unknown" or "not_removed",
          item = item,
          reason = reason,
        }
        by_id[item.id] = entry
        if entry.status == "unknown" then
          table.insert(unknown, entry)
        else
          table.insert(not_removed, entry)
        end
      end
    elseif #r_indices == #c_indices then
      for k, c_idx in ipairs(c_indices) do
        matched_pos[c_idx] = r_indices[k]
      end
    elseif #r_indices > #c_indices then
      local reason = "more remote removed items than local candidates for identical wire text"
      for _, c_idx in ipairs(c_indices) do
        local item = candidates[c_idx]
        local entry = { status = "unknown", item = item, reason = reason }
        by_id[item.id] = entry
        table.insert(unknown, entry)
      end
    else
      local distinct = false
      local first = candidates[c_indices[1]]
      for k = 2, #c_indices do
        if thread_queue.has_distinct_identity(first, candidates[c_indices[k]]) then
          distinct = true
          break
        end
      end
      local reason = distinct
          and "ambiguous partial removal of identical text with distinct attachments/dispatches"
        or "ambiguous partial removal of duplicate wire text"
      for _, c_idx in ipairs(c_indices) do
        local item = candidates[c_idx]
        local entry = { status = "unknown", item = item, reason = reason }
        by_id[item.id] = entry
        table.insert(unknown, entry)
      end
    end
  end

  local confirmed_removed = {}
  local last_r_pos = 0
  local order_broken = false
  for c_idx in ipairs(candidates) do
    local r_pos = matched_pos[c_idx]
    if r_pos ~= nil then
      if r_pos <= last_r_pos then
        order_broken = true
        break
      end
      last_r_pos = r_pos
    end
  end

  for c_idx, item in ipairs(candidates) do
    local r_pos = matched_pos[c_idx]
    if r_pos ~= nil then
      if order_broken then
        local entry = {
          status = "unknown",
          item = item,
          reason = "clear_queue removed order does not match local queue order",
        }
        by_id[item.id] = entry
        table.insert(unknown, entry)
      else
        by_id[item.id] = { status = "confirmed_removed", item = item, removed_index = r_pos }
        table.insert(confirmed_removed, item)
      end
    end
  end

  return {
    by_id = by_id,
    confirmed_removed = confirmed_removed,
    consumed = consumed,
    not_removed = not_removed,
    unknown = unknown,
    unmatched_remote_texts = unmatched_remote_texts,
  }
end

---@param snapshot_by_lane { steering: table[], follow_up: table[] }
---@param consumed_ids table<string, table>
---@param clear_res PideClearQueueResult
---@return { steering: table, follow_up: table }
function M.reconcile_both_lanes(snapshot_by_lane, consumed_ids, clear_res)
  local removed = clear_res.has_evidence and clear_res.removed or nil
  return {
    steering = M.reconcile_lane(
      snapshot_by_lane.steering,
      consumed_ids,
      removed and removed.steering or nil
    ),
    follow_up = M.reconcile_lane(
      snapshot_by_lane.follow_up,
      consumed_ids,
      removed and removed.follow_up or nil
    ),
  }
end

return M
