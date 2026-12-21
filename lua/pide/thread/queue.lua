--- Pure local thread user/system queue transforms, payload construction, dedupe, and rollback.
local composer_refs = require("pide.thread.composer_refs")
local system_delivery = require("pide.thread.system_delivery")
local thread_attachments = require("pide.thread.attachments")
local thread_plan = require("pide.thread.plan")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local queue_seq = 0
local system_seq = 0

---@param item any
---@return boolean
function M.is_historical(item)
  return type(item) == "table" and item.historical == true
end

---@param item any
---@param client_id? string
---@return boolean
function M.is_active_for_client(item, client_id)
  if type(item) ~= "table" or M.is_historical(item) then
    return false
  end
  return client_id == nil or item.client_id == nil or item.client_id == client_id
end

---@param th table
---@param client_id? string
---@return boolean
function M.has_active_user_items(th, client_id)
  if type(th) ~= "table" or type(th.queue) ~= "table" then
    return false
  end
  for _, lane in ipairs({ "steering", "follow_up" }) do
    for _, item in ipairs(th.queue[lane] or {}) do
      if M.is_active_for_client(item, client_id) then
        return true
      end
    end
  end
  return false
end

local function scan_user_queue_seq(list, max_n)
  if type(list) ~= "table" then
    return max_n
  end
  for _, item in ipairs(list) do
    local raw_id = type(item) == "table" and item.id or item
    local n = type(raw_id) == "string" and tonumber(raw_id:match("^q(%d+)$")) or nil
    if n and n > max_n then
      max_n = n
    end
  end
  return max_n
end

local function next_user_queue_id(th)
  local max_n = queue_seq
  if type(th) == "table" then
    if type(th.queue) == "table" then
      max_n = scan_user_queue_seq(th.queue.steering, max_n)
      max_n = scan_user_queue_seq(th.queue.follow_up, max_n)
    end
    max_n = scan_user_queue_seq(th.historical_queue, max_n)
    if type(th.last_queue_seq) == "number" and th.last_queue_seq > max_n then
      max_n = math.floor(th.last_queue_seq)
    end
  end
  queue_seq = max_n + 1
  if type(th) == "table" then
    th.last_queue_seq = queue_seq
  end
  return "q" .. tostring(queue_seq)
end

local VALID_SYSTEM_KINDS = {
  run_result = true,
  background_result = true,
  plan_conflict = true,
  notice = true,
}

local VALID_SYSTEM_DOMAINS = {
  subagents = true,
  background = true,
  thread = true,
}

---@param input string|table
---@return table
function M.normalize_input(input)
  if type(input) == "string" then
    return {
      text = input,
      delivery_id = nil,
      refs = {},
      attachments = {},
      comment_ids = {},
      comment_dispatches = {},
      dedupe_key = nil,
      origin = nil,
      rework = nil,
      metadata = nil,
      context_snapshots = nil,
      frozen_snapshot = nil,
    }
  end
  return {
    text = input.text or "",
    delivery_id = util.non_empty(input.delivery_id),
    refs = composer_refs.clone_list(input.refs),
    attachments = vim.deepcopy(input.attachments or {}),
    comment_ids = vim.deepcopy(input.comment_ids or {}),
    comment_dispatches = vim.deepcopy(input.comment_dispatches or {}),
    dedupe_key = input.dedupe_key,
    origin = input.origin ~= nil and vim.deepcopy(input.origin) or nil,
    rework = type(input.rework) == "table" and vim.deepcopy(input.rework) or nil,
    metadata = type(input.metadata) == "table" and vim.deepcopy(input.metadata) or nil,
    context_snapshots = type(input.context_snapshots) == "table" and vim.deepcopy(
      input.context_snapshots
    ) or nil,
    frozen_snapshot = type(input.frozen_snapshot) == "table" and vim.deepcopy(
      input.frozen_snapshot
    ) or nil,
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
      if not M.is_historical(item) and item.dedupe_key == key then
        return true
      end
    end
  end
  return false
end

---@param th table
---@param key string|nil
---@return table|nil
function M.find_system_by_dedupe_key(th, key)
  if type(key) ~= "string" or key == "" then
    return nil
  end
  local list = type(th) == "table" and type(th.queue) == "table" and th.queue.system or nil
  if type(list) ~= "table" then
    return nil
  end
  for _, item in ipairs(list) do
    if type(item) == "table" and item.dedupe_key == key then
      return item
    end
  end
  return nil
end

local function next_system_id(th)
  for _, item in ipairs(th.queue.system or {}) do
    local n = type(item) == "table"
      and type(item.id) == "string"
      and tonumber(item.id:match("^s(%d+)$"))
    if n and n > system_seq then
      system_seq = n
    end
  end
  system_seq = system_seq + 1
  return "s" .. tostring(system_seq)
end

local function normalize_evidence(raw)
  if raw == nil then
    return {}
  end
  if type(raw) ~= "table" then
    return nil, "evidence must be a list of strings"
  end
  local out = {}
  for _, entry in ipairs(raw) do
    if type(entry) ~= "string" then
      return nil, "evidence entries must be strings"
    end
    local trimmed = vim.trim(entry)
    if trimmed ~= "" then
      table.insert(out, trimmed)
    end
  end
  return out, nil
end

---@param th table
---@param payload table
---@return table|nil item, boolean added, string|nil err
function M.enqueue_system(th, payload)
  if type(payload) ~= "table" then
    return nil, false, "system payload must be a table"
  end
  if type(payload.kind) ~= "string" or not VALID_SYSTEM_KINDS[payload.kind] then
    return nil, false, "invalid system payload kind: " .. tostring(payload.kind)
  end
  local dedupe_key = util.non_empty(payload.dedupe_key)
  if not dedupe_key then
    return nil, false, "system payload requires non-empty dedupe_key"
  end
  if type(payload.source) ~= "table" or not VALID_SYSTEM_DOMAINS[payload.source.domain] then
    return nil, false, "invalid system payload source.domain"
  end
  if payload.text ~= nil and type(payload.text) ~= "string" then
    return nil, false, "system payload text must be a string"
  end
  if payload.partial ~= nil and type(payload.partial) ~= "boolean" then
    return nil, false, "system payload partial must be a boolean or nil"
  end
  local evidence, ev_err = normalize_evidence(payload.evidence)
  if not evidence then
    return nil, false, ev_err
  end

  local existing = M.find_system_by_dedupe_key(th, dedupe_key)
  if existing then
    return existing, false, nil
  end

  local source = {
    domain = payload.source.domain,
    run_id = util.non_empty(payload.source.run_id),
    task_id = util.non_empty(payload.source.task_id),
    thread_id = util.non_empty(payload.source.thread_id),
  }
  local item = {
    id = next_system_id(th),
    lane = "system",
    kind = payload.kind,
    text = payload.text or "",
    source = source,
    evidence = evidence,
    partial = payload.partial,
    dedupe_key = dedupe_key,
    delivered = false,
    created_at = type(payload.created_at) == "number" and math.floor(payload.created_at)
      or os.time(),
    delivered_at = nil,
  }
  table.insert(th.queue.system, item)
  return item, true, nil
end

---@param th table
---@param in_flight_system_ids? string[]
---@return table<string, boolean>
function M.collect_mounted_system_ids(th, in_flight_system_ids)
  local mounted = {}
  for _, id in ipairs(in_flight_system_ids or {}) do
    if type(id) == "string" and id ~= "" then
      mounted[id] = true
    end
  end
  for _, lane in ipairs({ "steering", "follow_up" }) do
    for _, item in ipairs(th.queue[lane] or {}) do
      if not M.is_historical(item) then
        for _, id in ipairs(item.folded_system_ids or {}) do
          if type(id) == "string" and id ~= "" then
            mounted[id] = true
          end
        end
      end
    end
  end
  return mounted
end

---@param th table
---@param lane "steering"|"follow_up"
---@return boolean
function M.lane_has_folded_system(th, lane)
  for _, item in ipairs(th.queue[lane] or {}) do
    if
      not M.is_historical(item)
      and type(item.folded_system_ids) == "table"
      and #item.folded_system_ids > 0
    then
      return true
    end
  end
  return false
end

---@param th table
---@param client_id? string
---@return boolean
function M.has_non_slash_user_items(th, client_id)
  for _, lane in ipairs({ "steering", "follow_up" }) do
    for _, item in ipairs(th.queue[lane] or {}) do
      if
        M.is_active_for_client(item, client_id)
        and not system_delivery.is_slash_command(item.text)
      then
        return true
      end
    end
  end
  return false
end

---@class PideOutboundPayload
---@field user_text string
---@field handoff_text string|nil
---@field folded_system_ids string[]|nil
---@field frozen_snapshot table|nil
---@field context_summary string|nil
---@field wire_text string

--- Build outbound wire text separating user input, frozen context, Plan, handoff, and system fold.
---@param th table
---@param user_text string
---@param opts? table
---@return PideOutboundPayload
function M.build_outbound_payload(th, user_text, opts)
  opts = opts or {}
  local raw_user = type(user_text) == "string" and user_text or ""
  local snapshot = type(opts.frozen_snapshot) == "table" and opts.frozen_snapshot or nil
  local body = (snapshot and type(snapshot.body_text) == "string") and snapshot.body_text
    or raw_user
  if not opts.skip_plan_snapshot and th and th.plan ~= nil then
    body = thread_plan.attach_snapshot(th.plan, body)
  end

  local handoff_text = nil
  if
    opts.include_handoff
    and th
    and type(th.handoff_context) == "string"
    and vim.trim(th.handoff_context) ~= ""
    and th.handoff_injected ~= true
  then
    handoff_text = th.handoff_context
    body = handoff_text .. "\n\n---\n\n" .. body
  end

  local wire_text, folded_ids = body, nil
  if not opts.skip_system_fold then
    wire_text, folded_ids =
      system_delivery.fold_message(th, raw_user, body, opts.excluded_system_ids)
  end

  return {
    user_text = raw_user,
    handoff_text = handoff_text,
    folded_system_ids = folded_ids,
    frozen_snapshot = snapshot,
    context_summary = snapshot and snapshot.summary or nil,
    wire_text = wire_text,
  }
end

---@param th table
function M.strip_system_folds(th)
  for _, lane in ipairs({ "steering", "follow_up" }) do
    for _, item in ipairs(th.queue[lane] or {}) do
      if not M.is_historical(item) then
        local built = M.build_outbound_payload(th, item.text, {
          skip_system_fold = true,
          frozen_snapshot = item.frozen_snapshot,
        })
        item.folded_system_ids = nil
        item.wire_text = built.wire_text
      end
    end
  end
end

---@param th table
---@param lane "steering"|"follow_up"
---@param payload table
---@param opts? table
---@return table
function M.enqueue(th, lane, payload, opts)
  opts = opts or {}
  local id = next_user_queue_id(th)
  local snapshot = type(payload.frozen_snapshot) == "table"
      and vim.deepcopy(payload.frozen_snapshot)
    or nil
  local built = M.build_outbound_payload(th, payload.text, {
    skip_system_fold = opts.skip_system_fold == true,
    excluded_system_ids = opts.excluded_system_ids,
    frozen_snapshot = snapshot,
  })
  local item = {
    id = id,
    delivery_id = opts.delivery_id,
    client_id = opts.client_id,
    order = opts.order,
    phase = opts.phase or "queued",
    lane = lane,
    text = payload.text,
    wire_text = built.wire_text,
    folded_system_ids = built.folded_system_ids,
    frozen_snapshot = snapshot,
    context_summary = built.context_summary,
    refs = composer_refs.clone_list(payload.refs),
    attachments = thread_attachments.clone_metadata_list(payload.attachments),
    comment_ids = vim.deepcopy(payload.comment_ids or {}),
    comment_dispatches = vim.deepcopy(payload.comment_dispatches or {}),
    dedupe_key = payload.dedupe_key,
    origin = payload.origin ~= nil and vim.deepcopy(payload.origin) or nil,
    rework = type(payload.rework) == "table" and vim.deepcopy(payload.rework) or nil,
    metadata = type(payload.metadata) == "table" and vim.deepcopy(payload.metadata) or nil,
  }
  table.insert(th.queue[lane], item)
  return item
end

---@param item table
---@return string
function M.item_identity_key(item)
  if type(item) ~= "table" then
    return ""
  end
  local att_keys = {}
  for _, att in ipairs(item.attachments or {}) do
    if type(att) == "table" then
      table.insert(
        att_keys,
        table.concat({
          tostring(att.path or ""),
          tostring(att.name or ""),
          tostring(att.mime_type or ""),
        }, "|")
      )
    end
  end
  local disp_keys = {}
  for _, d in ipairs(item.comment_dispatches or {}) do
    if type(d) == "table" then
      table.insert(
        disp_keys,
        table.concat({
          tostring(d.id or ""),
          tostring(d.mode or ""),
          tostring(d.is_follow_up or ""),
          tostring(d.text or ""),
        }, "|")
      )
    end
  end
  local ref_keys = {}
  for _, ref in ipairs(item.refs or {}) do
    table.insert(ref_keys, composer_refs.ref_key(ref))
  end
  return vim.json.encode({
    attachments = att_keys,
    refs = ref_keys,
    context_summary = item.context_summary or "",
    comment_ids = item.comment_ids or {},
    comment_dispatches = disp_keys,
    dedupe_key = item.dedupe_key or "",
    folded_system_ids = item.folded_system_ids or {},
    metadata = item.metadata or vim.empty_dict(),
  })
end

---@param a table
---@param b table
---@return boolean
function M.has_distinct_identity(a, b)
  return M.item_identity_key(a) ~= M.item_identity_key(b)
end

---@param th table
---@return table[]
function M.historical_items(th)
  local out = {}
  if type(th) ~= "table" then
    return out
  end
  for _, item in ipairs(th.historical_queue or {}) do
    if type(item) == "table" then
      table.insert(out, vim.deepcopy(item))
    end
  end
  if type(th.queue) == "table" then
    for _, lane in ipairs({ "steering", "follow_up" }) do
      for _, item in ipairs(th.queue[lane] or {}) do
        if M.is_historical(item) then
          table.insert(out, vim.deepcopy(item))
        end
      end
    end
  end
  return out
end

--- Build a clean prompt payload copied from a read-only historical record.
--- Strips old IDs, delivery flags, dedupe keys, and comment/rework links so re-sending
--- creates a fresh request with no inherited side effects.
---@param th table
---@param index_or_id integer|string
---@return { text: string, refs: string[], attachments: table[] }|nil, string|nil
function M.copy_historical_item(th, index_or_id)
  if type(th) ~= "table" then
    return nil, "unknown thread"
  end
  local items = M.historical_items(th)
  local target = nil
  if type(index_or_id) == "number" then
    target = items[index_or_id]
  elseif type(index_or_id) == "string" and index_or_id ~= "" then
    for _, item in ipairs(items) do
      if item.id == index_or_id then
        target = item
        break
      end
    end
  end
  if not target then
    return nil, "historical queue item not found: " .. tostring(index_or_id)
  end
  return {
    text = type(target.text) == "string" and target.text or "",
    refs = composer_refs.clone_list(target.refs),
    attachments = thread_attachments.clone_metadata_list(target.attachments),
  },
    nil
end

---@param th table
---@param in_flight_system_ids? string[]
function M.recompute_local_system_folds(th, in_flight_system_ids)
  local excluded = {}
  for _, id in ipairs(in_flight_system_ids or {}) do
    if type(id) == "string" and id ~= "" then
      excluded[id] = true
    end
  end
  for _, lane in ipairs({ "steering", "follow_up" }) do
    for _, item in ipairs(th.queue[lane] or {}) do
      if not M.is_historical(item) and item.phase == "unknown" then
        for _, sid in ipairs(item.folded_system_ids or {}) do
          if type(sid) == "string" and sid ~= "" then
            excluded[sid] = true
          end
        end
      end
    end
  end
  for _, lane in ipairs({ "steering", "follow_up" }) do
    for _, item in ipairs(th.queue[lane] or {}) do
      if not M.is_historical(item) and item.phase ~= "unknown" then
        local built = M.build_outbound_payload(th, item.text, {
          excluded_system_ids = excluded,
          frozen_snapshot = item.frozen_snapshot,
        })
        item.wire_text = built.wire_text
        item.folded_system_ids = built.folded_system_ids
        for _, sid in ipairs(built.folded_system_ids or {}) do
          excluded[sid] = true
        end
      end
    end
  end
end

---@param th table
---@param lane "steering"|"follow_up"
---@param index_or_id integer|string
---@param opts? { active_only?: boolean, client_id?: string, action?: string }
---@return table|nil item, integer|nil idx, string|nil err
function M.find_item(th, lane, index_or_id, opts)
  local action = (opts and opts.action) or "withdraw"
  if lane ~= "steering" and lane ~= "follow_up" then
    return nil, nil, "cannot " .. action .. " from lane: " .. tostring(lane)
  end
  local list = th.queue[lane]
  local idx = nil
  if type(index_or_id) == "number" then
    idx = index_or_id
  elseif type(index_or_id) == "string" then
    local total_matches = 0
    local historical_match = nil
    for _, scan_lane in ipairs({ "steering", "follow_up" }) do
      for i, item in ipairs(th.queue[scan_lane] or {}) do
        if type(item) == "table" and item.id == index_or_id then
          total_matches = total_matches + 1
          if scan_lane == lane and idx == nil then
            idx = i
          end
        end
      end
    end
    for _, hitem in ipairs(th.historical_queue or {}) do
      if type(hitem) == "table" and hitem.id == index_or_id then
        total_matches = total_matches + 1
        historical_match = historical_match or hitem
      end
    end
    if total_matches > 1 then
      return nil, nil, "ambiguous duplicate queue item id: " .. tostring(index_or_id)
    end
    if idx == nil and historical_match ~= nil then
      if opts and opts.active_only then
        return nil,
          nil,
          "cannot " .. action .. " historical queue item: " .. tostring(historical_match.id)
      end
      return nil, nil, "queue item not found"
    end
  end
  local item = idx and list[idx] or nil
  if not item then
    return nil, nil, "queue item not found"
  end
  if opts and opts.active_only and M.is_historical(item) then
    return nil, nil, "cannot " .. action .. " historical queue item: " .. tostring(item.id)
  end
  if
    opts
    and opts.client_id ~= nil
    and item.client_id ~= nil
    and item.client_id ~= opts.client_id
  then
    return nil, nil, "cannot " .. action .. " queue item from prior client: " .. tostring(item.id)
  end
  return item, idx, nil
end

---@param th table
---@param lane "steering"|"follow_up"
---@param index_or_id integer|string
---@param opts? { active_only?: boolean, client_id?: string, action?: string }
---@return table|nil, string|nil
function M.remove_item(th, lane, index_or_id, opts)
  local _, idx, err = M.find_item(th, lane, index_or_id, opts)
  if not idx then
    return nil, err
  end
  return table.remove(th.queue[lane], idx), nil
end

---@param th table
---@param from_lane "steering"|"follow_up"
---@param to_lane "steering"|"follow_up"
---@param index_or_id integer|string
---@param opts? { active_only?: boolean, client_id?: string, action?: string }
---@return table|nil, string|nil
function M.move_item(th, from_lane, to_lane, index_or_id, opts)
  if to_lane ~= "steering" and to_lane ~= "follow_up" then
    return nil, "cannot reroute to lane: " .. tostring(to_lane)
  end
  local removed, err = M.remove_item(th, from_lane, index_or_id, opts)
  if not removed then
    return nil, err
  end
  removed.lane = to_lane
  table.insert(th.queue[to_lane], removed)
  return removed, nil
end

---@param th table
---@param text string
---@param opts? { client_id?: string }
---@return table|nil
function M.pop_matching(th, text, opts)
  local client_id = opts and opts.client_id or nil
  for _, lane in ipairs({ "steering", "follow_up" }) do
    local list = th.queue[lane]
    for i, item in ipairs(list) do
      if M.is_active_for_client(item, client_id) then
        if item.wire_text == text or item.text == text then
          return table.remove(list, i)
        end
        break
      end
    end
  end
  return nil
end

---@param th table
---@param opts? { item_ids?: table<string, boolean>, client_id?: string }
---@return table[]
function M.drain_user_queues(th, opts)
  opts = opts or {}
  local item_ids = opts.item_ids
  local client_id = opts.client_id
  local drained = {}
  for _, lane in ipairs({ "steering", "follow_up" }) do
    local kept = {}
    for _, item in ipairs(th.queue[lane]) do
      local should_drain = M.is_active_for_client(item, client_id)
        and (item_ids == nil or item_ids[item.id] == true)
      if should_drain then
        table.insert(drained, item)
      else
        table.insert(kept, item)
      end
    end
    th.queue[lane] = kept
  end
  -- `th.queue.system` is intentionally untouched.
  return drained
end

--- Mark active user items from a terminated or prior client as historical.
---@param th table
---@param opts? { client_id?: string, exclude_client_id?: string, phase?: string, reason?: string }
---@return table[] marked
function M.mark_items_historical(th, opts)
  opts = opts or {}
  if type(th) ~= "table" or type(th.queue) ~= "table" then
    return {}
  end
  local marked = {}
  for _, lane in ipairs({ "steering", "follow_up" }) do
    for _, item in ipairs(th.queue[lane] or {}) do
      if not M.is_historical(item) then
        local match = true
        if opts.client_id ~= nil then
          match = item.client_id == opts.client_id or item.client_id == nil
        elseif opts.exclude_client_id ~= nil then
          match = item.client_id ~= opts.exclude_client_id
        end
        if match then
          item.historical = true
          if opts.phase and item.phase ~= "unknown" then
            item.phase = opts.phase
          end
          if opts.reason and not item.unknown_reason then
            item.terminated_reason = opts.reason
          end
          table.insert(marked, item)
        end
      end
    end
  end
  return marked
end

---@param th table
---@param items table[]
---@return string[] comment_ids, table[] comment_dispatches
function M.collect_dispatches(th, items)
  local all_comment_ids = {}
  local all_dispatches = {}
  for _, item in ipairs(items or {}) do
    local dispatches = item.comment_dispatches
    if type(dispatches) ~= "table" or #dispatches == 0 then
      dispatches = {}
      local fallback_origin = (not M.is_historical(item)) and workspace.origin_of(th.ws_id) or nil
      for _, cid in ipairs(item.comment_ids or {}) do
        table.insert(dispatches, {
          id = cid,
          source_origin = fallback_origin,
          origin_unverified = fallback_origin == nil or nil,
          mode = "initial",
          prev_text = "",
        })
      end
    end
    for _, d in ipairs(dispatches) do
      table.insert(all_comment_ids, d.id)
      table.insert(all_dispatches, d)
    end
  end
  return all_comment_ids, all_dispatches
end

---@param th table
---@param items table[]
---@return table
function M.refill_composer_draft(th, items)
  if not items or #items == 0 then
    return { count = 0, refs = {}, attachments = {} }
  end
  local draft_parts = {}
  if th.composer_draft and th.composer_draft ~= "" then
    table.insert(draft_parts, th.composer_draft)
  end
  local all_refs = {}
  local all_attachments = {}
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
  end
  th.composer_draft = table.concat(draft_parts, "\n")
  th.composer_refs = composer_refs.merge_dedup(th.composer_refs, all_refs)
  th.draft_attachments = thread_attachments.merge_dedup(th.draft_attachments, all_attachments)
  return {
    count = #items,
    refs = all_refs,
    attachments = thread_attachments.clone_metadata_list(all_attachments),
  }
end

---@param th table
---@param items table[]
---@param emit_or_opts? function|table
---@return table
function M.rollback_items(th, items, emit_or_opts)
  if not items or #items == 0 then
    return { count = 0, attachments = {}, comment_ids = {}, comment_dispatches = {} }
  end

  local refill_draft = true
  local rollback_business = true
  local emit_rollback = nil
  if type(emit_or_opts) == "function" then
    emit_rollback = emit_or_opts
  elseif type(emit_or_opts) == "table" then
    if emit_or_opts.refill_draft ~= nil then
      refill_draft = emit_or_opts.refill_draft == true
    end
    if emit_or_opts.rollback_business ~= nil then
      rollback_business = emit_or_opts.rollback_business == true
    end
    emit_rollback = emit_or_opts.emit_rollback
  end

  local attachments = {}
  if refill_draft then
    local refilled = M.refill_composer_draft(th, items)
    attachments = refilled.attachments
  else
    for _, item in ipairs(items) do
      for _, att in ipairs(item.attachments or {}) do
        table.insert(attachments, att)
      end
    end
    attachments = thread_attachments.clone_metadata_list(attachments)
  end

  local all_comment_ids, all_dispatches = M.collect_dispatches(th, items)
  local listener_error = nil
  if rollback_business and #all_dispatches > 0 and type(emit_rollback) == "function" then
    local ok_emit, emit_res = pcall(emit_rollback, th, all_dispatches)
    if not ok_emit then
      listener_error = tostring(emit_res)
    elseif type(emit_res) == "table" and #emit_res > 0 then
      listener_error = table.concat(emit_res, "; ")
    end
  end

  return {
    count = #items,
    refilled_draft = refill_draft,
    rolled_back_business = rollback_business and #all_dispatches > 0,
    attachments = attachments,
    comment_ids = all_comment_ids,
    comment_dispatches = all_dispatches,
    listener_error = listener_error,
  }
end

function M.reset()
  queue_seq = 0
  system_seq = 0
end

return M
