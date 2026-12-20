--- Thread user/system queue operations, dedupe, and rollback preserving `queue.system`.
local system_delivery = require("pide.thread.system_delivery")
local thread_attachments = require("pide.thread.attachments")
local thread_plan = require("pide.thread.plan")
local transport_pi = require("pide.transport_pi")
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

---@param th table
---@return boolean
function M.has_active_user_items(th)
  if type(th) ~= "table" or type(th.queue) ~= "table" then
    return false
  end
  for _, lane in ipairs({ "steering", "follow_up" }) do
    for _, item in ipairs(th.queue[lane] or {}) do
      if not M.is_historical(item) then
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
      refs = {},
      attachments = {},
      comment_ids = {},
      comment_dispatches = {},
      dedupe_key = nil,
      origin = nil,
      rework = nil,
    }
  end
  return {
    text = input.text or "",
    refs = vim.deepcopy(input.refs or {}),
    attachments = vim.deepcopy(input.attachments or {}),
    comment_ids = vim.deepcopy(input.comment_ids or {}),
    comment_dispatches = vim.deepcopy(input.comment_dispatches or {}),
    dedupe_key = input.dedupe_key,
    origin = input.origin ~= nil and vim.deepcopy(input.origin) or nil,
    rework = type(input.rework) == "table" and vim.deepcopy(input.rework) or nil,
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
---@return boolean
function M.has_non_slash_user_items(th)
  for _, lane in ipairs({ "steering", "follow_up" }) do
    for _, item in ipairs(th.queue[lane] or {}) do
      if not M.is_historical(item) and not system_delivery.is_slash_command(item.text) then
        return true
      end
    end
  end
  return false
end

---@param th table
function M.strip_system_folds(th)
  for _, lane in ipairs({ "steering", "follow_up" }) do
    for _, item in ipairs(th.queue[lane] or {}) do
      if not M.is_historical(item) then
        item.folded_system_ids = nil
        item.wire_text = thread_plan.attach_snapshot(th.plan, item.text)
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
  local base_wire = thread_plan.attach_snapshot(th.plan, payload.text)
  local wire_text, folded_ids = base_wire, nil
  if not opts.skip_system_fold then
    wire_text, folded_ids =
      system_delivery.fold_message(th, payload.text, base_wire, opts.excluded_system_ids)
  end
  local item = {
    id = id,
    lane = lane,
    text = payload.text,
    wire_text = wire_text,
    folded_system_ids = folded_ids,
    refs = payload.refs,
    attachments = thread_attachments.clone_metadata_list(payload.attachments),
    comment_ids = payload.comment_ids,
    comment_dispatches = payload.comment_dispatches,
    dedupe_key = payload.dedupe_key,
    origin = payload.origin ~= nil and vim.deepcopy(payload.origin) or nil,
    rework = type(payload.rework) == "table" and vim.deepcopy(payload.rework) or nil,
  }
  table.insert(th.queue[lane], item)
  return item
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
    refs = type(target.refs) == "table" and vim.deepcopy(target.refs) or {},
    attachments = thread_attachments.clone_metadata_list(target.attachments),
  },
    nil
end

---@param th table
---@param lane "steering"|"follow_up"
---@param index_or_id integer|string
---@param opts? { active_only?: boolean }
---@return table|nil item, integer|nil idx, string|nil err
function M.find_item(th, lane, index_or_id, opts)
  if lane ~= "steering" and lane ~= "follow_up" then
    return nil, nil, "cannot withdraw from lane: " .. tostring(lane)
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
        return nil, nil, "cannot withdraw historical queue item: " .. tostring(historical_match.id)
      end
      return nil, nil, "queue item not found"
    end
  end
  local item = idx and list[idx] or nil
  if not item then
    return nil, nil, "queue item not found"
  end
  if opts and opts.active_only and M.is_historical(item) then
    return nil, nil, "cannot withdraw historical queue item: " .. tostring(item.id)
  end
  return item, idx, nil
end

---@param th table
---@param lane "steering"|"follow_up"
---@param index_or_id integer|string
---@param opts? { active_only?: boolean }
---@return table|nil, string|nil
function M.remove_item(th, lane, index_or_id, opts)
  local _, idx, err = M.find_item(th, lane, index_or_id, opts)
  if not idx then
    return nil, err
  end
  return table.remove(th.queue[lane], idx), nil
end

---@param th table
---@param text string
---@return table|nil
function M.pop_matching(th, text)
  for _, lane in ipairs({ "steering", "follow_up" }) do
    local list = th.queue[lane]
    for i, item in ipairs(list) do
      if not M.is_historical(item) then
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
---@return table[]
function M.drain_user_queues(th)
  local drained = {}
  for _, lane in ipairs({ "steering", "follow_up" }) do
    local kept = {}
    for _, item in ipairs(th.queue[lane]) do
      if M.is_historical(item) then
        table.insert(kept, item)
      else
        table.insert(drained, item)
      end
    end
    th.queue[lane] = kept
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
---@param emit_rollback? fun(th: table, dispatches: table[])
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

  th.composer_draft = table.concat(draft_parts, "\n")
  th.composer_refs = merge_refs_dedup(th.composer_refs, all_refs)
  th.draft_attachments = thread_attachments.merge_dedup(th.draft_attachments, all_attachments)

  if #all_dispatches > 0 and emit_rollback then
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

---@class PideClearQueueResult
---@field ok boolean
---@field status "cleared"|"rejected"|"unknown"
---@field error? string
---@field message? string

local function classify_clear_queue_error(client, err)
  local msg = tostring(err or "unknown error")
  if transport_pi.is_transport_error(msg) or not client or not client:is_alive() then
    return "unknown", msg
  end
  return "rejected", msg
end

---@param client table|nil
---@param opts? { timeout_ms?: integer, require_client?: boolean }
---@return PideClearQueueResult
function M.clear_remote_queue(client, opts)
  opts = opts or {}
  if not client or not client:is_alive() then
    if opts.require_client then
      local raw_err = "agent process is not running"
      return {
        ok = false,
        status = "unknown",
        error = raw_err,
        message = "remote clear_queue outcome unknown: " .. raw_err,
      }
    end
    return { ok = true, status = "cleared" }
  end
  local ok, err = client:call_sync("clear_queue", opts.timeout_ms or 1000)
  if ok then
    return { ok = true, status = "cleared" }
  end
  local status, raw_err = classify_clear_queue_error(client, err)
  local message = status == "rejected" and ("remote clear_queue rejected: " .. raw_err)
    or ("remote clear_queue outcome unknown: " .. raw_err)
  return {
    ok = false,
    status = status,
    error = raw_err,
    message = message,
  }
end

---@param th table
---@param rt table|nil
---@param emit_rollback? fun(th: table, dispatches: table[])
---@return table[]
function M.replay_client(th, rt, emit_rollback)
  local client = rt and rt.client or nil
  -- Re-check streaming state after clear_queue yields; idle steer/follow_up never run.
  if
    not rt
    or (th.status ~= "running" and th.status ~= "needs_input")
    or not rt.pi_streaming
    or not client
    or not client:is_alive()
  then
    return {}
  end
  M.strip_system_folds(th)
  local excluded = {}
  for _, id in ipairs(rt.in_flight_system_ids or {}) do
    if type(id) == "string" and id ~= "" then
      excluded[id] = true
    end
  end

  local failed = {}
  local function replay_lane(lane, send_fn)
    local kept = {}
    for _, item in ipairs(th.queue[lane]) do
      if M.is_historical(item) then
        table.insert(kept, item)
      else
        local images, err = encode_item_images(item)
        if err then
          table.insert(failed, item)
          util.notify(
            "Queued prompt rolled back (attachment unavailable): " .. tostring(err),
            vim.log.levels.WARN
          )
        else
          local base_wire = thread_plan.attach_snapshot(th.plan, item.text)
          local wire_text, folded_ids =
            system_delivery.fold_message(th, item.text, base_wire, excluded)
          item.wire_text = wire_text
          item.folded_system_ids = folded_ids
          if folded_ids then
            for _, id in ipairs(folded_ids) do
              excluded[id] = true
            end
          end
          table.insert(kept, item)
          send_fn(client, item.wire_text, images)
        end
      end
    end
    th.queue[lane] = kept
  end

  replay_lane("steering", client.steer)
  replay_lane("follow_up", client.follow_up)

  if #failed > 0 then
    M.rollback_items(th, failed, emit_rollback)
  end
  return failed
end

---@param th table
---@param rt table|nil
---@param emit_rollback? fun(th: table, dispatches: table[])
---@return table[]|nil failed_items, PideClearQueueResult|nil clear_err
function M.resync_client(th, rt, emit_rollback)
  local client = rt and rt.client or nil
  if not client or not client:is_alive() then
    return {}, nil
  end
  local clear_res = M.clear_remote_queue(client)
  if not clear_res.ok then
    return nil, clear_res
  end
  return M.replay_client(th, rt, emit_rollback), nil
end

function M.reset()
  queue_seq = 0
  system_seq = 0
end

return M
