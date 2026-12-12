--- Structured Shared Plan patch parsing, schema validation, and CAS application.
local thread_plan = require("pide.thread.plan")

local M = {}

---@alias PidePlanPatchOpName
---| "set_goal"
---| "add_item"
---| "update_item"
---| "remove_item"
---| "set_status"
---| "set_blocked_by"
---| "reorder"

---@class PidePlanPatchOp
---@field op PidePlanPatchOpName
---@field goal? string
---@field item? table
---@field loose? boolean
---@field id? string
---@field set? table
---@field status? "pending"|"in_progress"|"delegated"|"done"|"dropped"
---@field blocked_by? string[]
---@field run_id? string|nil
---@field thread_id? string|nil
---@field ids? string[]

---@class PidePlanPatch
---@field expected_revision integer
---@field ops PidePlanPatchOp[]

---@class PideApplyPlanPatchOpts
---@field source? "agent"|"user"
---@field turn_entry_id? string
---@field dedupe_key? string
---@field record_conflict? boolean
---@field silent? boolean
---@field sync_doc? boolean
---@field updated_at? integer

---@class PidePlanPatchError
---@field code string
---@field message string

---@class PidePlanPatchResult
---@field ok boolean
---@field code? string
---@field message? string
---@field expected_revision? any
---@field current_revision? integer
---@field previous_revision? integer
---@field revision? integer
---@field plan? PidePlan
---@field doc_synced? boolean

local VALID_STATUSES = {
  pending = true,
  in_progress = true,
  delegated = true,
  done = true,
  dropped = true,
}

local TOP_LEVEL_KEYS = {
  expected_revision = true,
  ops = true,
}

local SET_GOAL_KEYS = {
  op = true,
  goal = true,
}

local ADD_ITEM_KEYS = {
  op = true,
  item = true,
  loose = true,
}

local ADD_ITEM_FIELDS = {
  id = true,
  title = true,
  completion = true,
  status = true,
  blocked_by = true,
  run_id = true,
  thread_id = true,
}

local UPDATE_ITEM_KEYS = {
  op = true,
  id = true,
  set = true,
}

local UPDATE_ITEM_SET_FIELDS = {
  title = true,
  completion = true,
  status = true,
  blocked_by = true,
  run_id = true,
  thread_id = true,
  loose = true,
}

local REMOVE_ITEM_KEYS = {
  op = true,
  id = true,
}

local SET_STATUS_KEYS = {
  op = true,
  id = true,
  status = true,
  run_id = true,
  thread_id = true,
}

local SET_BLOCKED_BY_KEYS = {
  op = true,
  id = true,
  blocked_by = true,
}

local REORDER_KEYS = {
  op = true,
  ids = true,
  loose = true,
}

local function nil_if_json_null(v)
  if v == vim.NIL then
    return nil
  end
  return v
end

local function is_non_empty_string(v)
  return type(v) == "string" and vim.trim(v) ~= ""
end

local function is_positive_int(v)
  return type(v) == "number" and v >= 1 and v < math.huge and math.floor(v) == v
end

local function is_non_negative_int(v)
  return type(v) == "number" and v >= 0 and v < math.huge and math.floor(v) == v
end

local function is_list(v)
  if type(v) ~= "table" then
    return false
  end
  local count = 0
  for k in pairs(v) do
    if not is_positive_int(k) then
      return false
    end
    count = count + 1
  end
  for i = 1, count do
    if v[i] == nil then
      return false
    end
  end
  return true
end

local function is_non_empty_string_list(v)
  if not is_list(v) then
    return false
  end
  for _, entry in ipairs(v) do
    if not is_non_empty_string(entry) then
      return false
    end
  end
  return true
end

local function is_patch_fence_info(info)
  local tokens = {}
  for token in vim.trim(info or ""):gmatch("%S+") do
    table.insert(tokens, token)
  end
  if #tokens == 1 and tokens[1] == "pide-plan-patch" then
    return true
  end
  if #tokens == 2 and tokens[1] == "json" and tokens[2] == "pide-plan-patch" then
    return true
  end
  return false
end

local function check_allowed_keys(tbl, allowed, ctx)
  for k in pairs(tbl) do
    if type(k) ~= "string" or not allowed[k] then
      return false, string.format("%s has unknown field %q", ctx, tostring(k))
    end
  end
  return true, nil
end

local function fail(code, message, extra)
  local res = {
    ok = false,
    code = code,
    message = message,
  }
  if type(extra) == "table" then
    for k, v in pairs(extra) do
      res[k] = v
    end
  end
  return res
end

local function next_item_id(plan, prefix)
  local used = {}
  for _, list in ipairs({ plan.items or {}, plan.loose or {} }) do
    for _, item in ipairs(list) do
      if type(item) == "table" and type(item.id) == "string" then
        used[item.id] = true
      end
    end
  end
  local n = 1
  while used[prefix .. tostring(n)] do
    n = n + 1
  end
  return prefix .. tostring(n)
end

local function classify_plan_validation_error(err)
  local msg = tostring(err or "invalid plan")
  if msg:find("cannot depend on itself", 1, true) or msg:find("cycle detected", 1, true) then
    return "invalid_blocked_by_cycle"
  end
  if msg:find("unknown blocked_by", 1, true) then
    return "unknown_blocked_by"
  end
  if msg:find("in_progress", 1, true) then
    return "multiple_in_progress"
  end
  if msg:find("delegated item", 1, true) then
    return "invalid_delegated_item"
  end
  if msg:find("duplicate plan item id", 1, true) then
    return "duplicate_item_id"
  end
  if msg:find("invalid status", 1, true) then
    return "invalid_status"
  end
  if msg:find("historical step", 1, true) or msg:find("finalized step", 1, true) then
    return "invalid_step_history"
  end
  return "invalid_plan"
end

local function validate_nullable_string(val, label)
  if val == nil or val == vim.NIL then
    return true, nil, nil
  end
  if type(val) ~= "string" then
    return false, nil, label .. " must be a string or null"
  end
  return true, val, nil
end

local function apply_set_goal(candidate, op, loc)
  local ok_keys, key_err = check_allowed_keys(op, SET_GOAL_KEYS, loc)
  if not ok_keys then
    return fail("invalid_op", key_err)
  end
  if type(op.goal) ~= "string" then
    return fail("invalid_op", loc .. ".goal must be a string")
  end
  candidate.goal = op.goal
  return nil
end

local function apply_add_item(candidate, op, loc)
  local ok_keys, key_err = check_allowed_keys(op, ADD_ITEM_KEYS, loc)
  if not ok_keys then
    return fail("invalid_op", key_err)
  end
  if op.loose ~= nil and type(op.loose) ~= "boolean" then
    return fail("invalid_op", loc .. ".loose must be a boolean")
  end
  if type(op.item) ~= "table" then
    return fail("invalid_op", loc .. ".item must be an object")
  end
  local ok_item_keys, item_key_err = check_allowed_keys(op.item, ADD_ITEM_FIELDS, loc .. ".item")
  if not ok_item_keys then
    return fail("invalid_op", item_key_err)
  end

  local raw = op.item
  if not is_non_empty_string(raw.title) then
    return fail("invalid_op", loc .. ".item.title must be a non-empty string")
  end

  local id
  if raw.id ~= nil then
    if not is_non_empty_string(raw.id) then
      return fail("invalid_op", loc .. ".item.id must be a non-empty string")
    end
    if thread_plan.find_item(candidate, raw.id) then
      return fail("duplicate_item_id", string.format("duplicate plan item id: %s", raw.id))
    end
    id = raw.id
  else
    id = next_item_id(candidate, op.loose and "l" or "p")
  end

  local ok_comp, completion, comp_err =
    validate_nullable_string(raw.completion, loc .. ".item.completion")
  if not ok_comp then
    return fail("invalid_op", comp_err)
  end

  local status = "pending"
  if raw.status ~= nil then
    if type(raw.status) ~= "string" or not VALID_STATUSES[raw.status] then
      return fail(
        "invalid_status",
        string.format("%s.item has invalid status: %s", loc, tostring(raw.status))
      )
    end
    status = raw.status
  end

  local blocked_by = {}
  if raw.blocked_by ~= nil then
    if not is_non_empty_string_list(raw.blocked_by) then
      return fail("invalid_op", loc .. ".item.blocked_by must be a list of non-empty strings")
    end
    blocked_by = vim.deepcopy(raw.blocked_by)
  end

  local ok_run, run_id, run_err = validate_nullable_string(raw.run_id, loc .. ".item.run_id")
  if not ok_run then
    return fail("invalid_op", run_err)
  end
  local ok_th, thread_id, th_err = validate_nullable_string(raw.thread_id, loc .. ".item.thread_id")
  if not ok_th then
    return fail("invalid_op", th_err)
  end

  local bucket = op.loose and candidate.loose or candidate.items
  table.insert(bucket, {
    id = id,
    title = raw.title,
    completion = completion,
    status = status,
    blocked_by = blocked_by,
    run_id = run_id,
    thread_id = thread_id,
    steps = {},
  })
  return nil
end

local function apply_update_item(candidate, op, loc)
  local ok_keys, key_err = check_allowed_keys(op, UPDATE_ITEM_KEYS, loc)
  if not ok_keys then
    return fail("invalid_op", key_err)
  end
  if not is_non_empty_string(op.id) then
    return fail("invalid_op", loc .. ".id must be a non-empty string")
  end
  local item, bucket_name, idx = thread_plan.find_item(candidate, op.id)
  if not item then
    return fail("unknown_item", string.format("%s references unknown item id %q", loc, op.id))
  end
  if type(op.set) ~= "table" or next(op.set) == nil then
    return fail("invalid_op", loc .. ".set must be a non-empty object")
  end
  local ok_set_keys, set_key_err = check_allowed_keys(op.set, UPDATE_ITEM_SET_FIELDS, loc .. ".set")
  if not ok_set_keys then
    return fail("invalid_op", set_key_err)
  end

  local set = op.set
  if set.title ~= nil and not is_non_empty_string(set.title) then
    return fail("invalid_op", loc .. ".set.title must be a non-empty string")
  end
  local ok_comp, completion, comp_err =
    validate_nullable_string(set.completion, loc .. ".set.completion")
  if not ok_comp then
    return fail("invalid_op", comp_err)
  end
  if set.status ~= nil then
    if type(set.status) ~= "string" or not VALID_STATUSES[set.status] then
      return fail(
        "invalid_status",
        string.format("%s.set has invalid status: %s", loc, tostring(set.status))
      )
    end
  end
  if set.blocked_by ~= nil and not is_non_empty_string_list(set.blocked_by) then
    return fail("invalid_op", loc .. ".set.blocked_by must be a list of non-empty strings")
  end
  local ok_run, run_id, run_err = validate_nullable_string(set.run_id, loc .. ".set.run_id")
  if not ok_run then
    return fail("invalid_op", run_err)
  end
  local ok_th, thread_id, th_err = validate_nullable_string(set.thread_id, loc .. ".set.thread_id")
  if not ok_th then
    return fail("invalid_op", th_err)
  end
  if set.loose ~= nil and type(set.loose) ~= "boolean" then
    return fail("invalid_op", loc .. ".set.loose must be a boolean")
  end

  if set.title ~= nil then
    item.title = set.title
  end
  if set.completion ~= nil then
    item.completion = completion
  end
  if set.status ~= nil then
    item.status = set.status
  end
  if set.blocked_by ~= nil then
    item.blocked_by = vim.deepcopy(set.blocked_by)
  end
  if set.run_id ~= nil then
    item.run_id = run_id
  end
  if set.thread_id ~= nil then
    item.thread_id = thread_id
  end
  if set.loose ~= nil then
    local target_bucket = set.loose and "loose" or "items"
    if target_bucket ~= bucket_name then
      table.remove(candidate[bucket_name], idx)
      table.insert(candidate[target_bucket], item)
    end
  end
  return nil
end

local function apply_remove_item(candidate, op, loc)
  local ok_keys, key_err = check_allowed_keys(op, REMOVE_ITEM_KEYS, loc)
  if not ok_keys then
    return fail("invalid_op", key_err)
  end
  if not is_non_empty_string(op.id) then
    return fail("invalid_op", loc .. ".id must be a non-empty string")
  end
  local item, bucket_name, idx = thread_plan.find_item(candidate, op.id)
  if not item then
    return fail("unknown_item", string.format("%s references unknown item id %q", loc, op.id))
  end
  table.remove(candidate[bucket_name], idx)
  return nil
end

local function apply_set_status(candidate, op, loc)
  local ok_keys, key_err = check_allowed_keys(op, SET_STATUS_KEYS, loc)
  if not ok_keys then
    return fail("invalid_op", key_err)
  end
  if not is_non_empty_string(op.id) then
    return fail("invalid_op", loc .. ".id must be a non-empty string")
  end
  local item = thread_plan.find_item(candidate, op.id)
  if not item then
    return fail("unknown_item", string.format("%s references unknown item id %q", loc, op.id))
  end
  if type(op.status) ~= "string" or not VALID_STATUSES[op.status] then
    return fail(
      "invalid_status",
      string.format("%s has invalid status: %s", loc, tostring(op.status))
    )
  end
  local ok_run, run_id, run_err = validate_nullable_string(op.run_id, loc .. ".run_id")
  if not ok_run then
    return fail("invalid_op", run_err)
  end
  local ok_th, thread_id, th_err = validate_nullable_string(op.thread_id, loc .. ".thread_id")
  if not ok_th then
    return fail("invalid_op", th_err)
  end

  item.status = op.status
  if op.run_id ~= nil then
    item.run_id = run_id
  end
  if op.thread_id ~= nil then
    item.thread_id = thread_id
  end
  return nil
end

local function apply_set_blocked_by(candidate, op, loc)
  local ok_keys, key_err = check_allowed_keys(op, SET_BLOCKED_BY_KEYS, loc)
  if not ok_keys then
    return fail("invalid_op", key_err)
  end
  if not is_non_empty_string(op.id) then
    return fail("invalid_op", loc .. ".id must be a non-empty string")
  end
  local item = thread_plan.find_item(candidate, op.id)
  if not item then
    return fail("unknown_item", string.format("%s references unknown item id %q", loc, op.id))
  end
  if not is_non_empty_string_list(op.blocked_by) then
    return fail("invalid_op", loc .. ".blocked_by must be a list of non-empty strings")
  end
  item.blocked_by = vim.deepcopy(op.blocked_by)
  return nil
end

local function apply_reorder(candidate, op, loc)
  local ok_keys, key_err = check_allowed_keys(op, REORDER_KEYS, loc)
  if not ok_keys then
    return fail("invalid_op", key_err)
  end
  if op.loose ~= nil and type(op.loose) ~= "boolean" then
    return fail("invalid_op", loc .. ".loose must be a boolean")
  end
  if not is_non_empty_string_list(op.ids) then
    return fail("invalid_op", loc .. ".ids must be a list of non-empty strings")
  end

  local bucket_name = op.loose and "loose" or "items"
  local bucket = candidate[bucket_name]
  local by_id = {}
  for _, item in ipairs(bucket) do
    by_id[item.id] = item
  end

  local seen = {}
  local reordered = {}
  for _, id in ipairs(op.ids) do
    if seen[id] then
      return fail("invalid_op", string.format("%s.ids contains duplicate id %q", loc, id))
    end
    if not by_id[id] then
      return fail(
        "unknown_item",
        string.format("%s.ids references unknown %s item id %q", loc, bucket_name, id)
      )
    end
    seen[id] = true
    table.insert(reordered, by_id[id])
  end
  if #reordered ~= #bucket then
    return fail(
      "invalid_op",
      string.format(
        "%s.ids must include all %d %s items (got %d)",
        loc,
        #bucket,
        bucket_name,
        #reordered
      )
    )
  end
  candidate[bucket_name] = reordered
  return nil
end

local OP_HANDLERS = {
  set_goal = apply_set_goal,
  add_item = apply_add_item,
  update_item = apply_update_item,
  remove_item = apply_remove_item,
  set_status = apply_set_status,
  set_blocked_by = apply_set_blocked_by,
  reorder = apply_reorder,
}

---@param text any
---@return string[]|nil blocks, PidePlanPatchError|nil err
function M.extract_plan_patches(text)
  if type(text) ~= "string" or text == "" then
    return {}, nil
  end
  local normalized = text:gsub("\r\n", "\n"):gsub("\r", "\n")
  local lines = vim.split(normalized, "\n", { plain = true })
  local blocks = {}
  local outer_fence_len = nil
  local patch_fence_len = nil
  local patch_lines = nil

  for _, line in ipairs(lines) do
    if patch_fence_len ~= nil then
      local close_ticks = line:match("^%s*(`+)%s*$")
      if close_ticks and #close_ticks >= patch_fence_len then
        table.insert(blocks, table.concat(patch_lines, "\n"))
        patch_fence_len = nil
        patch_lines = nil
      else
        table.insert(patch_lines, line)
      end
    elseif outer_fence_len ~= nil then
      local close_ticks = line:match("^%s*(`+)%s*$")
      if close_ticks and #close_ticks >= outer_fence_len then
        outer_fence_len = nil
      end
    else
      local open_ticks, info = line:match("^%s*(`+)(.*)$")
      if open_ticks and #open_ticks >= 3 and not info:find("`", 1, true) then
        if is_patch_fence_info(info) then
          patch_fence_len = #open_ticks
          patch_lines = {}
        else
          outer_fence_len = #open_ticks
        end
      end
    end
  end

  if patch_fence_len ~= nil then
    return nil,
      {
        code = "invalid_patch_json",
        message = "unclosed pide-plan-patch fenced block",
      }
  end
  return blocks, nil
end

---@param text any
---@return PidePlanPatch|nil patch, PidePlanPatchError|nil err
function M.parse_plan_patch(text)
  local blocks, ext_err = M.extract_plan_patches(text)
  if ext_err then
    return nil, ext_err
  end
  if #blocks == 0 then
    return nil, nil
  end
  if #blocks > 1 then
    return nil,
      {
        code = "multiple_plan_patches",
        message = string.format("expected at most one pide-plan-patch block (found %d)", #blocks),
      }
  end

  local raw = vim.trim(blocks[1])
  if raw == "" then
    return nil,
      {
        code = "invalid_patch_json",
        message = "empty pide-plan-patch block",
      }
  end

  local ok, decoded = pcall(vim.json.decode, raw)
  if not ok or type(decoded) ~= "table" or (is_list(decoded) and #decoded > 0) then
    return nil,
      {
        code = "invalid_patch_json",
        message = ok and "pide-plan-patch must decode to a JSON object"
          or ("invalid JSON in pide-plan-patch block: " .. tostring(decoded)),
      }
  end
  return decoded, nil
end

---@param prev_raw any
---@param patch any
---@param opts? { updated_at?: integer }
---@return PidePlanPatchResult
function M.prepare_apply(prev_raw, patch, opts)
  opts = opts or {}
  local prev = prev_raw ~= nil and thread_plan.normalize(prev_raw) or nil
  local cur_rev = (prev ~= nil and is_positive_int(prev.revision)) and prev.revision or 0

  if type(patch) ~= "table" or (is_list(patch) and #patch > 0) then
    return fail("invalid_patch", "plan patch must be a JSON object", {
      current_revision = cur_rev,
    })
  end

  local ok_top, top_err = check_allowed_keys(patch, TOP_LEVEL_KEYS, "patch")
  if not ok_top then
    return fail("invalid_patch", top_err, { current_revision = cur_rev })
  end

  local exp = nil_if_json_null(patch.expected_revision)
  if not is_non_negative_int(exp) then
    return fail("invalid_patch", "patch.expected_revision must be a non-negative integer", {
      expected_revision = exp,
      current_revision = cur_rev,
    })
  end

  if exp ~= cur_rev then
    return fail(
      "revision_conflict",
      string.format("plan revision conflict: expected %d, current is %d", exp, cur_rev),
      {
        expected_revision = exp,
        current_revision = cur_rev,
      }
    )
  end

  local ops = nil_if_json_null(patch.ops)
  if not is_list(ops) or #ops == 0 then
    return fail("invalid_patch", "patch.ops must be a non-empty list", {
      expected_revision = exp,
      current_revision = cur_rev,
    })
  end

  local candidate
  if prev ~= nil then
    candidate = thread_plan.clone(prev)
    candidate.revision = cur_rev + 1
  else
    candidate = thread_plan.new_plan({
      revision = 1,
      goal = "",
      items = {},
      loose = {},
      updated_at = opts.updated_at,
    })
  end

  for idx, op in ipairs(ops) do
    local loc = string.format("ops[%d]", idx)
    if type(op) ~= "table" then
      return fail("invalid_op", loc .. " must be an object", {
        expected_revision = exp,
        current_revision = cur_rev,
      })
    end
    local op_name = nil_if_json_null(op.op)
    if type(op_name) ~= "string" then
      return fail("invalid_op", loc .. ".op must be a string", {
        expected_revision = exp,
        current_revision = cur_rev,
      })
    end
    local handler = OP_HANDLERS[op_name]
    if not handler then
      return fail("unknown_op", string.format("%s has unknown op %q", loc, op_name), {
        expected_revision = exp,
        current_revision = cur_rev,
      })
    end
    local op_err = handler(candidate, op, loc)
    if op_err then
      op_err.expected_revision = exp
      op_err.current_revision = cur_rev
      return op_err
    end
  end

  local stored, val_err = thread_plan.prepare_update(prev_raw, candidate, {
    expected_revision = cur_rev,
    updated_at = opts.updated_at,
  })
  if not stored then
    return fail(classify_plan_validation_error(val_err), tostring(val_err), {
      expected_revision = exp,
      current_revision = cur_rev,
    })
  end

  return {
    ok = true,
    previous_revision = cur_rev,
    revision = stored.revision,
    plan = stored,
  }
end

---@param result PidePlanPatchResult
---@return string
function M.format_rejection_text(result)
  local cur_rev = type(result.current_revision) == "number" and result.current_revision or 0
  if result.code == "revision_conflict" then
    return string.format(
      "Plan patch rejected (revision_conflict): expected revision %s, current revision is %d. "
        .. "Re-read the latest [Plan rev=%d] snapshot before submitting a new patch.",
      tostring(result.expected_revision),
      cur_rev,
      cur_rev
    )
  end
  return string.format(
    "Plan patch rejected (%s): %s. Re-read [Plan rev=%d] and submit a valid pide-plan-patch.",
    tostring(result.code or "invalid_patch"),
    tostring(result.message or "invalid patch"),
    cur_rev
  )
end

return M
