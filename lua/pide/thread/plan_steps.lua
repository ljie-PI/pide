--- Step execution record transitions and thread-state-aware Plan Nudge routing.
local thread_plan = require("pide.thread.plan")

local M = {}

---@class PidePlanStepRecordOpts
---@field expected_revision? integer
---@field item_status? "pending"|"in_progress"|"delegated"|"done"|"dropped"
---@field updated_at? integer
---@field now? integer

---@class PidePlanReopenStepOpts
---@field status? "pending"|"running"
---@field owner? string
---@field brief? string
---@field completion? string
---@field summary? string
---@field refs? PidePlanStepRefs
---@field started_at? integer
---@field item_status? "pending"|"in_progress"|"delegated"|"done"|"dropped"
---@field expected_revision? integer
---@field updated_at? integer
---@field now? integer

---@class PidePlanDelegateOpts
---@field expected_revision? integer
---@field updated_at? integer
---@field now? integer
---@field sync_doc? boolean

---@class PidePlanNudgeOpts
---@field item_id? string
---@field message? string
---@field reason? string
---@field dedupe_key? string

---@class PidePlanNudgeResult
---@field action "sent"|"queued_follow_up"|"skipped"
---@field mode? "prompt"|"follow_up"
---@field reason? string
---@field status string
---@field item_id? string
---@field revision integer
---@field prompt? string
---@field send_result? table

local FINALIZED_STEP_STATUSES = {
  done = true,
  failed = true,
}

local OPEN_REOPEN_STATUSES = {
  pending = true,
  in_progress = true,
  delegated = true,
}

local DIRECT_NUDGE_STATUSES = {
  idle = true,
  unread = true,
  interrupted = true,
}

local function is_step_approved(step)
  return type(step) == "table" and type(step.review) == "table" and step.review.status == "approved"
end

local function is_non_empty_string(v)
  return type(v) == "string" and vim.trim(v) ~= ""
end

local function is_positive_int(v)
  return type(v) == "number" and v >= 1 and v < math.huge and math.floor(v) == v
end

local VERIFICATION_FIELDS = { "command", "result", "ok" }
local REFS_FIELDS = { "files", "specs", "changes", "commits" }
local REVIEW_FIELDS = { "review_run_id", "status", "feedback" }
local ATTRIBUTION_FIELDS = { "status", "reason", "message", "paths", "commit_sha" }

local function merge_table_fields(base, patch, fields)
  if patch == nil then
    return base and vim.deepcopy(base) or nil
  end
  if type(patch) ~= "table" then
    return patch
  end
  local out = type(base) == "table" and vim.deepcopy(base) or {}
  for _, field in ipairs(fields) do
    if patch[field] ~= nil then
      out[field] = type(patch[field]) == "table" and vim.deepcopy(patch[field]) or patch[field]
    end
  end
  return out
end

local function clone_item_target(prev_raw, item_id)
  local prev = thread_plan.normalize(prev_raw)
  if not prev then
    return nil, nil, "thread has no plan"
  end

  local candidate = thread_plan.clone(prev)
  local item = thread_plan.find_item(candidate, item_id)
  if not item then
    return nil, nil, "unknown plan item: " .. tostring(item_id)
  end
  return candidate, item, nil
end

local function commit_step_update(prev_raw, candidate, item_id, opts, now)
  local stored, prep_err = thread_plan.prepare_update(prev_raw, candidate, {
    expected_revision = opts.expected_revision,
    updated_at = opts.updated_at ~= nil and opts.updated_at or now,
  })
  if not stored then
    return nil, nil, prep_err
  end

  local saved_item = thread_plan.find_item(stored, item_id)
  local saved_step = saved_item and saved_item.steps[#saved_item.steps] or nil
  return stored, saved_step and vim.deepcopy(saved_step) or nil, nil
end

local function apply_step_fields(base, record, item, revision, is_append, now)
  local status
  if record.status ~= nil then
    status = record.status
  elseif is_append then
    status = "pending"
  else
    status = base.status
  end

  local completion
  if record.completion ~= nil then
    completion = record.completion
  elseif not is_append and base.completion ~= nil then
    completion = base.completion
  elseif is_append then
    completion = item.completion
  end

  local started_at
  if record.started_at ~= nil then
    started_at = record.started_at
  elseif not is_append and base.started_at ~= nil then
    started_at = base.started_at
  elseif status == "running" then
    started_at = now
  end

  local ended_at
  if record.ended_at ~= nil then
    ended_at = record.ended_at
  elseif not is_append and base.ended_at ~= nil then
    ended_at = base.ended_at
  elseif FINALIZED_STEP_STATUSES[status] then
    ended_at = now
  end

  local prev = is_append and {} or base
  return {
    revision = revision,
    status = status,
    owner = record.owner ~= nil and record.owner or prev.owner,
    brief = record.brief ~= nil and record.brief or prev.brief,
    completion = completion,
    summary = record.summary ~= nil and record.summary or prev.summary,
    verification = merge_table_fields(prev.verification, record.verification, VERIFICATION_FIELDS),
    commit_subject = record.commit_subject ~= nil and record.commit_subject or prev.commit_subject,
    refs = merge_table_fields(prev.refs, record.refs, REFS_FIELDS),
    review = merge_table_fields(prev.review, record.review, REVIEW_FIELDS),
    attribution = merge_table_fields(prev.attribution, record.attribution, ATTRIBUTION_FIELDS),
    started_at = started_at,
    ended_at = ended_at,
  }
end

---@param prev_raw any
---@param item_id string
---@param record table
---@param opts? PidePlanStepRecordOpts
---@return PidePlan|nil, PidePlanStepRecord|nil, string|nil
function M.prepare_record(prev_raw, item_id, record, opts)
  opts = opts or {}
  if type(record) ~= "table" then
    return nil, nil, "step record must be a table"
  end

  local candidate, item, target_err = clone_item_target(prev_raw, item_id)
  if not candidate then
    return nil, nil, target_err
  end

  local steps = item.steps or {}
  item.steps = steps
  local latest = steps[#steps]
  local latest_rev = latest and latest.revision or 0

  if record.revision ~= nil then
    if not is_positive_int(record.revision) then
      return nil, nil, "step revision must be a positive integer"
    end
    if latest and record.revision < latest_rev then
      return nil,
        nil,
        string.format(
          "cannot modify historical step revision %d (latest is %d)",
          record.revision,
          latest_rev
        )
    end
    if record.revision > latest_rev + 1 then
      return nil,
        nil,
        string.format(
          "step revision must be contiguous (got %d, expected %d)",
          record.revision,
          latest_rev + 1
        )
    end
  end

  local is_append = (#steps == 0) or (record.revision ~= nil and record.revision == latest_rev + 1)

  if not is_append and latest then
    local reopening = opts.item_status ~= nil
      and OPEN_REOPEN_STATUSES[opts.item_status]
      and (item.status == "done" or (is_step_approved(latest) and opts.item_status ~= item.status))
    if reopening then
      return nil,
        nil,
        string.format(
          "step revision %d is finalized (%s); reopen step to create a new revision",
          latest.revision,
          is_step_approved(latest) and "approved" or latest.status
        )
    end
    if
      FINALIZED_STEP_STATUSES[latest.status]
      and record.status ~= nil
      and record.status ~= latest.status
    then
      return nil,
        nil,
        string.format(
          "step revision %d is finalized (%s); reopen step to create a new revision",
          latest.revision,
          latest.status
        )
    end
  end

  local now = opts.now ~= nil and opts.now or os.time()
  local target_rev = is_append and (latest_rev + 1) or latest_rev
  local next_step = apply_step_fields(latest or {}, record, item, target_rev, is_append, now)

  if is_append then
    table.insert(steps, next_step)
  else
    steps[#steps] = next_step
  end

  if opts.item_status ~= nil then
    item.status = opts.item_status
  end

  return commit_step_update(prev_raw, candidate, item_id, opts, now)
end

---@param prev_raw any
---@param item_id string
---@param opts? PidePlanReopenStepOpts
---@return PidePlan|nil, PidePlanStepRecord|nil, string|nil
function M.prepare_reopen(prev_raw, item_id, opts)
  opts = opts or {}
  local candidate, item, target_err = clone_item_target(prev_raw, item_id)
  if not candidate then
    return nil, nil, target_err
  end

  local steps = item.steps or {}
  item.steps = steps
  if #steps == 0 and opts.allow_initial ~= true then
    return nil, nil, string.format("item %q has no step record to reopen", item_id)
  end

  local next_status = opts.status ~= nil and opts.status or "pending"
  if next_status ~= "pending" and next_status ~= "running" then
    return nil, nil, "reopened step status must be 'pending' or 'running'"
  end

  local now = opts.now ~= nil and opts.now or os.time()
  local prev_step = steps[#steps]
  local completion = opts.completion
  if completion == nil then
    completion = item.completion ~= nil and item.completion
      or (prev_step and prev_step.completion or nil)
  end

  local new_step = {
    revision = prev_step and (prev_step.revision + 1) or 1,
    status = next_status,
    owner = opts.owner ~= nil and opts.owner or (prev_step and prev_step.owner or nil),
    brief = opts.brief ~= nil and opts.brief or (prev_step and prev_step.brief or nil),
    completion = completion,
    summary = opts.summary,
    verification = nil,
    commit_subject = nil,
    refs = opts.refs and vim.deepcopy(opts.refs) or nil,
    review = nil,
    attribution = nil,
    started_at = opts.started_at ~= nil and opts.started_at
      or (next_status == "running" and now or nil),
    ended_at = nil,
  }
  table.insert(steps, new_step)

  if opts.item_status ~= nil then
    item.status = opts.item_status
  elseif item.status == "done" or item.status == "dropped" then
    item.status = "pending"
  end

  return commit_step_update(prev_raw, candidate, item_id, opts, now)
end

---@param prev_raw any
---@param item_id string
---@param run_id string
---@param child_thread_id string
---@param opts? PidePlanDelegateOpts
---@return PidePlan|nil, PidePlanItem|nil, string|nil
function M.prepare_delegate(prev_raw, item_id, run_id, child_thread_id, opts)
  opts = opts or {}
  if not is_non_empty_string(run_id) then
    return nil, nil, "delegated plan item requires non-empty run_id"
  end
  if not is_non_empty_string(child_thread_id) then
    return nil, nil, "delegated plan item requires non-empty thread_id"
  end

  local candidate, item, target_err = clone_item_target(prev_raw, item_id)
  if not candidate then
    return nil, nil, target_err
  end

  item.status = "delegated"
  item.run_id = vim.trim(run_id)
  item.thread_id = vim.trim(child_thread_id)

  local now = opts.now ~= nil and opts.now or os.time()
  local stored, prep_err = thread_plan.prepare_update(prev_raw, candidate, {
    expected_revision = opts.expected_revision,
    updated_at = opts.updated_at ~= nil and opts.updated_at or now,
  })
  if not stored then
    return nil, nil, prep_err
  end

  local saved_item = thread_plan.find_item(stored, item_id)
  return stored, saved_item and vim.deepcopy(saved_item) or nil, nil
end

---@param plan_raw any
---@param item_id string
---@return PidePlanStepRecord[]|nil, string|nil
function M.get_steps(plan_raw, item_id)
  local plan = thread_plan.normalize(plan_raw)
  if not plan then
    return nil, "thread has no plan"
  end
  local item = thread_plan.find_item(plan, item_id)
  if not item then
    return nil, "unknown plan item: " .. tostring(item_id)
  end
  return vim.deepcopy(item.steps or {}), nil
end

---@param plan PidePlan
---@param item_id? string
---@return PidePlanItem|nil, string|nil
local function select_nudge_item(plan, item_id)
  if item_id ~= nil then
    local item = thread_plan.find_item(plan, item_id)
    if not item then
      return nil, "unknown plan item: " .. tostring(item_id)
    end
    return item, nil
  end

  for _, list in ipairs({ plan.items, plan.loose }) do
    for _, item in ipairs(list or {}) do
      if item.status == "in_progress" then
        return item, nil
      end
    end
  end

  local ready = thread_plan.ready_items(plan)
  return ready[1], nil
end

---@param plan PidePlan
---@param item PidePlanItem
---@param opts? PidePlanNudgeOpts
---@return string
local function build_nudge_prompt(plan, item, opts)
  opts = opts or {}
  local lines = {}
  if is_non_empty_string(plan.goal) then
    table.insert(lines, string.format("[Plan rev=%d] Goal: %s", plan.revision, plan.goal))
  else
    table.insert(lines, string.format("[Plan rev=%d]", plan.revision))
  end

  table.insert(
    lines,
    string.format("Continue plan item [%s] (%s): %s", item.id, item.status, item.title)
  )

  local latest = item.steps and item.steps[#item.steps] or nil
  local completion = (latest and latest.completion) or item.completion
  if is_non_empty_string(completion) then
    table.insert(lines, "Completion criteria: " .. completion)
  end
  if latest then
    table.insert(lines, string.format("Step revision: %d (%s)", latest.revision, latest.status))
    if is_non_empty_string(latest.brief) then
      table.insert(lines, "Brief: " .. latest.brief)
    end
    if is_non_empty_string(latest.summary) then
      table.insert(lines, "Summary: " .. latest.summary)
    end
  end

  local note = is_non_empty_string(opts.message) and opts.message or opts.reason
  if is_non_empty_string(note) then
    table.insert(lines, "Note: " .. note)
  end
  return table.concat(lines, "\n")
end

---@param th table
---@param plan PidePlan
---@param opts? PidePlanNudgeOpts
---@param send_fn fun(payload: table, send_opts: table): table|nil, any
---@return PidePlanNudgeResult|nil, any
function M.route_nudge(th, plan, opts, send_fn)
  opts = opts or {}
  local item, item_err = select_nudge_item(plan, opts.item_id)
  if item_err then
    return nil, item_err
  end
  if not item then
    return {
      action = "skipped",
      reason = "no_actionable_item",
      status = th.status,
      revision = plan.revision,
    },
      nil
  end

  local status = th.status
  local mode
  if status == "running" then
    mode = "follow_up"
  elseif DIRECT_NUDGE_STATUSES[status] then
    mode = "prompt"
  end

  if not mode then
    return {
      action = "skipped",
      reason = tostring(status),
      status = tostring(status),
      item_id = item.id,
      revision = plan.revision,
    },
      nil
  end

  local prompt = build_nudge_prompt(plan, item, opts)
  local sent, send_err = send_fn({
    text = prompt,
    dedupe_key = opts.dedupe_key,
    metadata = {
      kind = "plan_nudge",
      item_id = item.id,
      plan_revision = plan.revision,
    },
  }, { mode = mode })
  if not sent then
    return nil, send_err
  end

  local immediate = mode == "prompt" or (type(sent) == "table" and sent.immediate == true)
  return {
    action = immediate and "sent" or "queued_follow_up",
    mode = immediate and "prompt" or "follow_up",
    status = status,
    item_id = item.id,
    revision = plan.revision,
    prompt = prompt,
    delivery_id = type(sent) == "table" and sent.delivery_id or nil,
    submitted = type(sent) == "table" and sent.submitted or nil,
    accepted = type(sent) == "table" and sent.accepted or nil,
    send_result = sent,
  },
    nil
end

return M
