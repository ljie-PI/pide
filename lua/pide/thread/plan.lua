--- Structured Shared Plan data model, validation, and pure query helpers.
local M = {}

---@class PidePlanStepVerification
---@field command? string
---@field result? string
---@field ok? boolean

---@class PidePlanStepRefs
---@field files? string[]
---@field specs? string[]
---@field changes? string[]
---@field commits? string[]

---@class PidePlanStepReview
---@field review_run_id? string
---@field status? string
---@field feedback? string

---@class PidePlanStepAttribution
---@field status? string
---@field reason? string
---@field message? string
---@field paths? string[]
---@field commit_sha? string

---@class PidePlanStepRecord
---@field revision integer
---@field status "pending"|"running"|"done"|"failed"
---@field owner string|nil
---@field brief string|nil
---@field completion string|nil
---@field summary string|nil
---@field verification PidePlanStepVerification|nil
---@field commit_subject string|nil
---@field refs PidePlanStepRefs|nil
---@field review PidePlanStepReview|nil
---@field attribution PidePlanStepAttribution|nil
---@field started_at integer|nil
---@field ended_at integer|nil

---@class PidePlanItem
---@field id string
---@field title string
---@field completion string|nil
---@field status "pending"|"in_progress"|"delegated"|"done"|"dropped"
---@field blocked_by string[]
---@field run_id string|nil
---@field thread_id string|nil
---@field steps PidePlanStepRecord[]

---@class PidePlan
---@field revision integer
---@field goal string
---@field items PidePlanItem[]
---@field loose PidePlanItem[]
---@field updated_at integer

local VALID_STATUSES = {
  pending = true,
  in_progress = true,
  delegated = true,
  done = true,
  dropped = true,
}

local VALID_STEP_STATUSES = {
  pending = true,
  running = true,
  done = true,
  failed = true,
}

local VISITING = 1
local VISITED = 2

M.PLAN_STATUS_MARKS = {
  pending = " ",
  in_progress = "~",
  delegated = "@",
  done = "x",
  dropped = "-",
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

local function is_string_list(v)
  if not is_list(v) then
    return false
  end
  for _, entry in ipairs(v) do
    if type(entry) ~= "string" then
      return false
    end
  end
  return true
end

local function normalize_step(raw)
  if type(raw) ~= "table" then
    return raw
  end
  local step = {
    revision = nil_if_json_null(raw.revision),
    status = nil_if_json_null(raw.status),
    owner = nil_if_json_null(raw.owner),
    brief = nil_if_json_null(raw.brief),
    completion = nil_if_json_null(raw.completion),
    summary = nil_if_json_null(raw.summary),
    commit_subject = nil_if_json_null(raw.commit_subject),
    started_at = nil_if_json_null(raw.started_at),
    ended_at = nil_if_json_null(raw.ended_at),
  }
  local verification = nil_if_json_null(raw.verification)
  if type(verification) == "table" then
    step.verification = {
      command = nil_if_json_null(verification.command),
      result = nil_if_json_null(verification.result),
      ok = nil_if_json_null(verification.ok),
    }
  elseif verification ~= nil then
    step.verification = verification
  end
  local refs = nil_if_json_null(raw.refs)
  if type(refs) == "table" then
    local out_refs = {}
    for _, field in ipairs({ "files", "specs", "changes", "commits" }) do
      local val = nil_if_json_null(refs[field])
      if val ~= nil then
        out_refs[field] = type(val) == "table" and vim.deepcopy(val) or val
      end
    end
    step.refs = out_refs
  elseif refs ~= nil then
    step.refs = refs
  end
  local review = nil_if_json_null(raw.review)
  if type(review) == "table" then
    step.review = {
      review_run_id = nil_if_json_null(review.review_run_id),
      status = nil_if_json_null(review.status),
      feedback = nil_if_json_null(review.feedback),
    }
  elseif review ~= nil then
    step.review = review
  end
  local attribution = nil_if_json_null(raw.attribution)
  if type(attribution) == "table" then
    local paths = nil_if_json_null(attribution.paths)
    step.attribution = {
      status = nil_if_json_null(attribution.status),
      reason = nil_if_json_null(attribution.reason),
      message = nil_if_json_null(attribution.message),
      paths = type(paths) == "table" and vim.deepcopy(paths) or paths,
      commit_sha = nil_if_json_null(attribution.commit_sha),
    }
  elseif attribution ~= nil then
    step.attribution = attribution
  end
  return step
end

local function normalize_item(raw)
  if type(raw) ~= "table" then
    return raw
  end
  local status = nil_if_json_null(raw.status)
  local blocked_by = nil_if_json_null(raw.blocked_by)
  local steps_in = nil_if_json_null(raw.steps)
  local steps
  if steps_in == nil then
    steps = {}
  elseif is_list(steps_in) then
    steps = {}
    for i, s in ipairs(steps_in) do
      steps[i] = normalize_step(s)
    end
  else
    steps = vim.deepcopy(steps_in)
  end

  return {
    id = nil_if_json_null(raw.id),
    title = nil_if_json_null(raw.title),
    completion = nil_if_json_null(raw.completion),
    status = status ~= nil and status or "pending",
    blocked_by = blocked_by ~= nil and vim.deepcopy(blocked_by) or {},
    run_id = nil_if_json_null(raw.run_id),
    thread_id = nil_if_json_null(raw.thread_id),
    steps = steps,
  }
end

local function normalize_item_list(list)
  local raw = nil_if_json_null(list)
  if raw == nil then
    return {}
  end
  if not is_list(raw) then
    return vim.deepcopy(raw)
  end
  local out = {}
  for i, item in ipairs(raw) do
    out[i] = normalize_item(item)
  end
  return out
end

local function validate_step(item_id, idx, step)
  local loc = string.format("item %q steps[%d]", item_id, idx)
  if type(step) ~= "table" then
    return false, loc .. " must be a table"
  end
  if not is_positive_int(step.revision) then
    return false, loc .. ".revision must be a positive integer"
  end
  if type(step.status) ~= "string" or not VALID_STEP_STATUSES[step.status] then
    return false, string.format("%s has invalid status: %s", loc, tostring(step.status))
  end
  for _, field in ipairs({ "owner", "brief", "completion", "summary", "commit_subject" }) do
    if step[field] ~= nil and type(step[field]) ~= "string" then
      return false, string.format("%s.%s must be a string or nil", loc, field)
    end
  end
  for _, field in ipairs({ "started_at", "ended_at" }) do
    if step[field] ~= nil and not is_non_negative_int(step[field]) then
      return false, string.format("%s.%s must be a non-negative integer or nil", loc, field)
    end
  end
  if step.verification ~= nil then
    if type(step.verification) ~= "table" then
      return false, loc .. ".verification must be a table or nil"
    end
    if step.verification.command ~= nil and type(step.verification.command) ~= "string" then
      return false, loc .. ".verification.command must be a string or nil"
    end
    if step.verification.result ~= nil and type(step.verification.result) ~= "string" then
      return false, loc .. ".verification.result must be a string or nil"
    end
    if step.verification.ok ~= nil and type(step.verification.ok) ~= "boolean" then
      return false, loc .. ".verification.ok must be a boolean or nil"
    end
  end
  if step.refs ~= nil then
    if type(step.refs) ~= "table" then
      return false, loc .. ".refs must be a table or nil"
    end
    for _, field in ipairs({ "files", "specs", "changes", "commits" }) do
      if step.refs[field] ~= nil and not is_string_list(step.refs[field]) then
        return false, string.format("%s.refs.%s must be a list of strings", loc, field)
      end
    end
  end
  if step.review ~= nil then
    if type(step.review) ~= "table" then
      return false, loc .. ".review must be a table or nil"
    end
    if step.review.review_run_id ~= nil and type(step.review.review_run_id) ~= "string" then
      return false, loc .. ".review.review_run_id must be a string or nil"
    end
    if step.review.status ~= nil and type(step.review.status) ~= "string" then
      return false, loc .. ".review.status must be a string or nil"
    end
    if step.review.feedback ~= nil and type(step.review.feedback) ~= "string" then
      return false, loc .. ".review.feedback must be a string or nil"
    end
  end
  if step.attribution ~= nil then
    if type(step.attribution) ~= "table" then
      return false, loc .. ".attribution must be a table or nil"
    end
    for _, field in ipairs({ "status", "reason", "message", "commit_sha" }) do
      if step.attribution[field] ~= nil and type(step.attribution[field]) ~= "string" then
        return false, string.format("%s.attribution.%s must be a string or nil", loc, field)
      end
    end
    if step.attribution.paths ~= nil and not is_string_list(step.attribution.paths) then
      return false, loc .. ".attribution.paths must be a list of strings"
    end
  end
  return true, nil
end

local function validate_steps(item_id, steps)
  if not is_list(steps) then
    return false, string.format("item %q steps must be a list", item_id)
  end
  local prev_rev = 0
  for idx, step in ipairs(steps) do
    local ok, err = validate_step(item_id, idx, step)
    if not ok then
      return false, err
    end
    if step.revision <= prev_rev then
      return false,
        string.format(
          "item %q steps[%d].revision must strictly increase (got %d after %d)",
          item_id,
          idx,
          step.revision,
          prev_rev
        )
    end
    prev_rev = step.revision
  end
  return true, nil
end

---@param raw any
---@return boolean
function M.is_structured(raw)
  return type(raw) == "table"
    and (raw.revision ~= nil or raw.goal ~= nil or raw.items ~= nil or raw.loose ~= nil)
end

---@param plan PidePlan|nil
---@return PidePlan|nil
function M.clone(plan)
  if plan == nil then
    return nil
  end
  return vim.deepcopy(plan)
end

---@param opts? table
---@return PidePlan
function M.new_plan(opts)
  opts = opts or {}
  return {
    revision = opts.revision ~= nil and opts.revision or 1,
    goal = opts.goal ~= nil and opts.goal or "",
    items = normalize_item_list(opts.items),
    loose = normalize_item_list(opts.loose),
    updated_at = opts.updated_at ~= nil and opts.updated_at or os.time(),
  }
end

local function legacy_entries_to_items(entries)
  local items = {}
  for idx, entry in ipairs(entries) do
    if type(entry) == "string" then
      table.insert(items, {
        id = "item-" .. tostring(idx),
        title = entry,
        completion = nil,
        status = "pending",
        blocked_by = {},
        run_id = nil,
        thread_id = nil,
        steps = {},
      })
    elseif type(entry) == "table" then
      local id = is_non_empty_string(entry.id) and entry.id or ("item-" .. tostring(idx))
      local title = tostring(entry.title or entry.text or "")
      table.insert(items, {
        id = id,
        title = title,
        completion = nil,
        status = entry.done and "done" or "pending",
        blocked_by = {},
        run_id = nil,
        thread_id = nil,
        steps = {},
      })
    end
  end
  return items
end

---@param raw any
---@return PidePlan|nil
function M.normalize(raw)
  raw = nil_if_json_null(raw)
  if type(raw) ~= "table" then
    return nil
  end

  if M.is_structured(raw) then
    local rev = nil_if_json_null(raw.revision)
    local goal = nil_if_json_null(raw.goal)
    local updated_at = nil_if_json_null(raw.updated_at)
    return {
      revision = rev ~= nil and rev or 1,
      goal = goal ~= nil and goal or "",
      items = normalize_item_list(raw.items),
      loose = normalize_item_list(raw.loose),
      updated_at = updated_at ~= nil and updated_at or 0,
    }
  end

  -- Legacy `{ title = "...", steps = { "..." } }` shape used in Phase 1 fixtures.
  if type(raw.steps) == "table" then
    return {
      revision = 1,
      goal = type(raw.title) == "string" and raw.title or "",
      items = legacy_entries_to_items(raw.steps),
      loose = {},
      updated_at = 0,
    }
  end

  -- Legacy list of strings or `{ title/text, done }` entries.
  if #raw > 0 then
    return {
      revision = 1,
      goal = "",
      items = legacy_entries_to_items(raw),
      loose = {},
      updated_at = 0,
    }
  end

  return nil
end

---@param plan any
---@return boolean, string|nil
function M.validate(plan)
  if type(plan) ~= "table" then
    return false, "plan must be a table"
  end
  if not is_positive_int(plan.revision) then
    return false, "plan.revision must be a positive integer"
  end
  if type(plan.goal) ~= "string" then
    return false, "plan.goal must be a string"
  end
  if plan.updated_at ~= nil and not is_non_negative_int(plan.updated_at) then
    return false, "plan.updated_at must be a non-negative integer"
  end
  if not is_list(plan.items) then
    return false, "plan.items must be a list"
  end
  if not is_list(plan.loose) then
    return false, "plan.loose must be a list"
  end

  local by_id = {}
  local all_items = {}
  local in_progress_id = nil

  local buckets = {
    { name = "items", list = plan.items },
    { name = "loose", list = plan.loose },
  }

  for _, bucket in ipairs(buckets) do
    for idx, item in ipairs(bucket.list) do
      local loc = string.format("%s[%d]", bucket.name, idx)
      if type(item) ~= "table" then
        return false, loc .. " must be a table"
      end
      if not is_non_empty_string(item.id) then
        return false, loc .. ".id must be a non-empty string"
      end
      if by_id[item.id] then
        return false, string.format("duplicate plan item id: %s", item.id)
      end
      if not is_non_empty_string(item.title) then
        return false, string.format("item %q title must be a non-empty string", item.id)
      end
      if item.completion ~= nil and type(item.completion) ~= "string" then
        return false, string.format("item %q completion must be a string or nil", item.id)
      end
      if type(item.status) ~= "string" or not VALID_STATUSES[item.status] then
        return false,
          string.format("item %q has invalid status: %s", item.id, tostring(item.status))
      end
      if item.run_id ~= nil and type(item.run_id) ~= "string" then
        return false, string.format("item %q run_id must be a string or nil", item.id)
      end
      if item.thread_id ~= nil and type(item.thread_id) ~= "string" then
        return false, string.format("item %q thread_id must be a string or nil", item.id)
      end

      if item.status == "delegated" then
        if not is_non_empty_string(item.run_id) then
          return false, string.format("delegated item %q requires non-empty run_id", item.id)
        end
        if not is_non_empty_string(item.thread_id) then
          return false, string.format("delegated item %q requires non-empty thread_id", item.id)
        end
      end

      if item.status == "in_progress" then
        if in_progress_id ~= nil then
          return false,
            string.format(
              "at most one in_progress item allowed (found %q and %q)",
              in_progress_id,
              item.id
            )
        end
        in_progress_id = item.id
      end

      if item.blocked_by ~= nil then
        if not is_list(item.blocked_by) then
          return false, string.format("item %q blocked_by must be a list", item.id)
        end
        for _, dep_id in ipairs(item.blocked_by) do
          if not is_non_empty_string(dep_id) then
            return false,
              string.format("item %q blocked_by entries must be non-empty strings", item.id)
          end
        end
      end

      if item.steps ~= nil then
        local steps_ok, steps_err = validate_steps(item.id, item.steps)
        if not steps_ok then
          return false, steps_err
        end
      end

      by_id[item.id] = item
      table.insert(all_items, item)
    end
  end

  for _, item in ipairs(all_items) do
    for _, dep_id in ipairs(item.blocked_by or {}) do
      if dep_id == item.id then
        return false, string.format("item %q cannot depend on itself in blocked_by", item.id)
      end
      if not by_id[dep_id] then
        return false, string.format("item %q references unknown blocked_by id %q", item.id, dep_id)
      end
    end
  end

  local state = {}
  local stack = {}
  local stack_pos = {}

  local function dfs(id)
    state[id] = VISITING
    table.insert(stack, id)
    stack_pos[id] = #stack

    for _, dep_id in ipairs(by_id[id].blocked_by or {}) do
      if state[dep_id] == VISITING then
        local cycle = {}
        for i = stack_pos[dep_id], #stack do
          table.insert(cycle, stack[i])
        end
        table.insert(cycle, dep_id)
        return false, "blocked_by cycle detected: " .. table.concat(cycle, " -> ")
      elseif not state[dep_id] then
        local ok, err = dfs(dep_id)
        if not ok then
          return false, err
        end
      end
    end

    stack_pos[id] = nil
    table.remove(stack)
    state[id] = VISITED
    return true, nil
  end

  for _, item in ipairs(all_items) do
    if not state[item.id] then
      local ok, err = dfs(item.id)
      if not ok then
        return false, err
      end
    end
  end

  return true, nil
end

local function validate_update(cur_rev, next_plan)
  local ok, err = M.validate(next_plan)
  if not ok then
    return false, err
  end
  if cur_rev > 0 and next_plan.revision <= cur_rev then
    return false,
      string.format(
        "plan revision must strictly increase (got %d, current is %d)",
        next_plan.revision,
        cur_rev
      )
  end
  return true, nil
end

local function resolve_next_revision(cur_rev, candidate_rev)
  if candidate_rev == nil then
    return cur_rev + 1, nil
  end
  if not is_positive_int(candidate_rev) then
    return nil, "plan.revision must be a positive integer"
  end
  if cur_rev == 0 then
    return candidate_rev, nil
  end
  if candidate_rev < cur_rev then
    return nil,
      string.format("non-monotonic plan revision: got %d, current is %d", candidate_rev, cur_rev)
  end
  if candidate_rev == cur_rev then
    return cur_rev + 1, nil
  end
  return candidate_rev, nil
end

local function validate_step_history(prev, candidate)
  for _, list in ipairs({ prev.items, prev.loose }) do
    for _, prev_item in ipairs(list or {}) do
      local prev_steps = prev_item.steps or {}
      local prev_count = #prev_steps
      if prev_count > 0 then
        local cand_item = M.find_item(candidate, prev_item.id)
        if cand_item then
          local cand_steps = cand_item.steps or {}
          local immutable_count = #cand_steps > prev_count and prev_count or (prev_count - 1)
          for i = 1, immutable_count do
            local prev_step = prev_steps[i]
            local cand_step = cand_steps[i]
            if
              cand_step == nil
              or cand_step.revision ~= prev_step.revision
              or not vim.deep_equal(cand_step, prev_step)
            then
              return false,
                string.format(
                  "item %q historical step revision %d is read-only",
                  prev_item.id,
                  prev_step.revision
                )
            end
          end
          local latest_prev = prev_steps[prev_count]
          local latest_cand = cand_steps[prev_count]
          if latest_cand == nil or latest_cand.revision ~= latest_prev.revision then
            return false,
              string.format(
                "item %q historical step revision %d cannot be dropped",
                prev_item.id,
                latest_prev.revision
              )
          end
          if
            #cand_steps == prev_count
            and (latest_prev.status == "done" or latest_prev.status == "failed")
            and latest_cand.status ~= latest_prev.status
          then
            return false,
              string.format(
                "item %q finalized step revision %d (%s) cannot change status; append revision %d",
                prev_item.id,
                latest_prev.revision,
                latest_prev.status,
                latest_prev.revision + 1
              )
          end
        end
      end
    end
  end
  return true, nil
end

---@param err any
---@return string
function M.classify_validation_error(err)
  local msg = tostring(err or "invalid plan")
  if msg:find("revision conflict", 1, true) then
    return "revision_conflict"
  end
  if msg:find("non-monotonic", 1, true) then
    return "non_monotonic_revision"
  end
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

---@param prev_raw any
---@param input any
---@param opts? { expected_revision?: integer, updated_at?: integer }
---@return PidePlan|nil, string|nil
function M.prepare_update(prev_raw, input, opts)
  opts = opts or {}
  if type(input) ~= "table" then
    return nil, "plan must be a table"
  end

  local prev = prev_raw ~= nil and M.normalize(prev_raw) or nil
  local cur_rev = (prev ~= nil and is_positive_int(prev.revision)) and prev.revision or 0
  if opts.expected_revision ~= nil and opts.expected_revision ~= cur_rev then
    return nil,
      string.format(
        "plan revision conflict: expected %s, current is %d",
        tostring(opts.expected_revision),
        cur_rev
      )
  end

  local next_rev, rev_err = resolve_next_revision(cur_rev, input.revision)
  if not next_rev then
    return nil, rev_err
  end

  local candidate = M.clone(input)
  candidate.revision = next_rev
  if opts.updated_at ~= nil then
    candidate.updated_at = opts.updated_at
  elseif
    candidate.updated_at == nil or (prev ~= nil and candidate.updated_at == prev.updated_at)
  then
    candidate.updated_at = os.time()
  end

  local ok, val_err = validate_update(cur_rev, candidate)
  if not ok then
    return nil, val_err
  end

  local normalized = M.normalize(candidate)
  if prev ~= nil then
    local hist_ok, hist_err = validate_step_history(prev, normalized)
    if not hist_ok then
      return nil, hist_err
    end
  end

  return normalized, nil
end

---@param plan PidePlan|nil
---@param prefix_or_opts? string|{ loose?: boolean, prefix?: string }
---@return string
function M.next_item_id(plan, prefix_or_opts)
  local prefix
  if type(prefix_or_opts) == "string" and prefix_or_opts ~= "" then
    prefix = prefix_or_opts
  elseif type(prefix_or_opts) == "table" then
    if type(prefix_or_opts.prefix) == "string" and prefix_or_opts.prefix ~= "" then
      prefix = prefix_or_opts.prefix
    else
      prefix = prefix_or_opts.loose == true and "l" or "p"
    end
  else
    prefix = "p"
  end

  local used = {}
  if type(plan) == "table" then
    for _, list in ipairs({ plan.items or {}, plan.loose or {} }) do
      if type(list) == "table" then
        for _, item in ipairs(list) do
          if type(item) == "table" and type(item.id) == "string" then
            used[item.id] = true
          end
        end
      end
    end
  end

  local n = 1
  while used[prefix .. tostring(n)] do
    n = n + 1
  end
  return prefix .. tostring(n)
end

---@param a PidePlan|nil
---@param b PidePlan|nil
---@return boolean
function M.plans_equal(a, b)
  if type(a) ~= "table" or type(b) ~= "table" then
    return a == b
  end
  return a.goal == b.goal
    and vim.deep_equal(a.items or {}, b.items or {})
    and vim.deep_equal(a.loose or {}, b.loose or {})
end

---@param plan PidePlan|nil
---@param id string
---@return PidePlanItem|nil, "items"|"loose"|nil, integer|nil
function M.find_item(plan, id)
  if type(plan) ~= "table" or not is_non_empty_string(id) then
    return nil, nil, nil
  end
  if type(plan.items) == "table" then
    for idx, item in ipairs(plan.items) do
      if type(item) == "table" and item.id == id then
        return item, "items", idx
      end
    end
  end
  if type(plan.loose) == "table" then
    for idx, item in ipairs(plan.loose) do
      if type(item) == "table" and item.id == id then
        return item, "loose", idx
      end
    end
  end
  return nil, nil, nil
end

---@param plan PidePlan|nil
---@return PidePlanItem[]
function M.ready_items(plan)
  if type(plan) ~= "table" then
    return {}
  end

  local by_id = {}
  local ordered = {}
  for _, list in ipairs({ plan.items, plan.loose }) do
    if type(list) == "table" then
      for _, item in ipairs(list) do
        if type(item) == "table" and is_non_empty_string(item.id) then
          by_id[item.id] = item
          table.insert(ordered, item)
        end
      end
    end
  end

  local ready = {}
  for _, item in ipairs(ordered) do
    if item.status == "pending" then
      local unblocked = true
      for _, dep_id in ipairs(item.blocked_by or {}) do
        local dep = by_id[dep_id]
        if not dep or dep.status ~= "done" then
          unblocked = false
          break
        end
      end
      if unblocked then
        table.insert(ready, item)
      end
    end
  end
  return ready
end

local function format_snapshot_item(item)
  local mark = M.PLAN_STATUS_MARKS[item.status] or " "
  local line = string.format("- [%s] %s: %s", mark, tostring(item.id), tostring(item.title))
  local meta = {}
  if type(item.blocked_by) == "table" and #item.blocked_by > 0 then
    table.insert(meta, "blocked_by=" .. table.concat(item.blocked_by, ","))
  end
  if item.status == "delegated" then
    if is_non_empty_string(item.run_id) then
      table.insert(meta, "run=" .. item.run_id)
    end
    if is_non_empty_string(item.thread_id) then
      table.insert(meta, "thread=" .. item.thread_id)
    end
  end
  if #meta > 0 then
    line = line .. " (" .. table.concat(meta, ", ") .. ")"
  end
  return line
end

---@param raw any
---@return string|nil
function M.format_snapshot(raw)
  local plan = M.normalize(raw)
  if not plan then
    return nil
  end
  local lines = { string.format("[Plan rev=%d]", plan.revision) }
  local goal = type(plan.goal) == "string" and vim.trim(plan.goal) or ""
  if goal ~= "" then
    table.insert(lines, "Goal: " .. goal)
  end
  for _, item in ipairs(plan.items or {}) do
    table.insert(lines, format_snapshot_item(item))
  end
  if type(plan.loose) == "table" and #plan.loose > 0 then
    table.insert(lines, "Loose:")
    for _, item in ipairs(plan.loose) do
      table.insert(lines, format_snapshot_item(item))
    end
  end
  table.insert(
    lines,
    string.format(
      "Plan patch protocol: to update this plan, emit one fenced `pide-plan-patch` JSON block "
        .. '{"expected_revision":%d,"ops":[set_goal|add_item|update_item|remove_item|'
        .. "set_status|set_blocked_by|reorder]}.",
      plan.revision
    )
  )
  return table.concat(lines, "\n")
end

---@param raw any
---@param text string
---@return string
function M.attach_snapshot(raw, text)
  if type(text) ~= "string" or text:match("^/") then
    return text
  end
  local snapshot = M.format_snapshot(raw)
  if not snapshot then
    return text
  end
  return snapshot .. "\n\n" .. text
end

return M
