--- Thread schema construction and atomic `.pide/threads.json` persistence.
local composer_refs = require("pide.thread.composer_refs")
local thread_attachments = require("pide.thread.attachments")
local thread_plan = require("pide.thread.plan")
local thread_plan_steps = require("pide.thread.plan_steps")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local THREADS_FILE = "threads.json"
local SCHEMA_VERSION = 1
local index_guard = workspace.new_index_guard(THREADS_FILE)

local function nil_if_json_null(v)
  if v == nil or v == vim.NIL then
    return nil
  end
  return v
end

local function is_positive_int(v)
  return type(v) == "number" and v >= 1 and math.floor(v) == v and v ~= math.huge
end

local function validate_queue_list(list, label)
  if list == nil or list == vim.NIL then
    return true, nil
  end
  if type(list) ~= "table" or not vim.islist(list) then
    return false, string.format("corrupt threads.json: %s must be an array", label)
  end
  for j, qitem in ipairs(list) do
    if not util.is_json_object(qitem) then
      return false, string.format("corrupt threads.json: %s[%d] must be a JSON object", label, j)
    end
  end
  return true, nil
end

local function validate_threads_payload(data)
  if not util.is_json_object(data) then
    return false, "corrupt threads.json: root must be a JSON object"
  end
  if data.version ~= nil and data.version ~= SCHEMA_VERSION then
    return false, "unsupported threads.json version: " .. tostring(data.version)
  end
  if type(data.threads) ~= "table" or not vim.islist(data.threads) then
    return false, "corrupt threads.json: threads must be an array"
  end
  local seen = {}
  for i, item in ipairs(data.threads) do
    if not util.is_json_object(item) then
      return false, string.format("corrupt threads.json: threads[%d] must be a JSON object", i)
    end
    if type(item.id) ~= "string" or vim.trim(item.id) == "" then
      return false, string.format("corrupt threads.json: threads[%d] missing valid id", i)
    end
    if seen[item.id] then
      return false, string.format("corrupt threads.json: duplicate thread id %q", item.id)
    end
    seen[item.id] = true
    local title = nil_if_json_null(item.title)
    if title ~= nil and type(title) ~= "string" then
      return false, string.format("corrupt threads.json: threads[%d].title must be a string", i)
    end
    local status = nil_if_json_null(item.status)
    if status ~= nil and type(status) ~= "string" then
      return false, string.format("corrupt threads.json: threads[%d].status must be a string", i)
    end
    local last_qseq = nil_if_json_null(item.last_queue_seq)
    if last_qseq ~= nil and not is_positive_int(last_qseq) then
      return false,
        string.format(
          "corrupt threads.json: threads[%d].last_queue_seq must be a positive integer",
          i
        )
    end
    local messages = nil_if_json_null(item.messages)
    if messages ~= nil and (type(messages) ~= "table" or not vim.islist(messages)) then
      return false, string.format("corrupt threads.json: threads[%d].messages must be an array", i)
    end
    local queue = nil_if_json_null(item.queue)
    if queue ~= nil then
      if not util.is_json_object(queue) then
        return false,
          string.format("corrupt threads.json: threads[%d].queue must be a JSON object", i)
      end
      for _, lane in ipairs({ "steering", "follow_up", "system" }) do
        local ok_lane, lane_err =
          validate_queue_list(queue[lane], string.format("threads[%d].queue.%s", i, lane))
        if not ok_lane then
          return false, lane_err
        end
      end
    end
    local ok_hist, hist_err =
      validate_queue_list(item.historical_queue, string.format("threads[%d].historical_queue", i))
    if not ok_hist then
      return false, hist_err
    end
  end
  return true, nil
end

---@param ws_or_id table|string|nil
---@return "unloaded"|"empty"|"loaded"|"corrupt", string|nil
function M.index_state(ws_or_id)
  local ws = type(ws_or_id) == "string" and workspace.get(ws_or_id) or ws_or_id
  return index_guard.index_state(ws)
end

---@param ws_id string
---@return table|nil, string|nil
local function resolve_writable_ws(ws_id)
  local ws, ws_err = workspace.resolve(ws_id, { writable = true, allow_archived = true })
  if not ws then
    return nil, ws_err
  end
  local ok_idx, idx_err = index_guard.check_writable(ws)
  if not ok_idx then
    return nil, idx_err
  end
  return ws, nil
end

---@param ws_id string
---@return boolean, string|nil
function M.check_writable(ws_id)
  local ws, err = resolve_writable_ws(ws_id)
  if not ws then
    return false, err
  end
  return true, nil
end

local function resolve_thread_origin_fields(spec, ws, opts)
  local ws_origin = workspace.origin_of(ws)
  local restored = type(opts) == "table" and opts.restored == true
  if not restored then
    return ws_origin, nil, ws_origin ~= nil
  end

  local raw_ws_origin = nil_if_json_null(spec.workspace_origin)
  local raw_project_id = util.non_empty(nil_if_json_null(spec.project_id))
  local raw_unverified = spec.workspace_origin_unverified == true
  local project_mismatch = raw_project_id ~= nil
    and ws_origin ~= nil
    and raw_project_id ~= ws_origin.project_id

  if raw_ws_origin ~= nil then
    local parsed = workspace.origin_of(raw_ws_origin)
    if
      parsed
      and ws_origin
      and workspace.same_origin(parsed, ws_origin)
      and not project_mismatch
      and not raw_unverified
    then
      return ws_origin, nil, true
    end
    return parsed, true, false
  end

  if project_mismatch or raw_unverified then
    return nil, true, false
  end
  return ws_origin, nil, ws_origin ~= nil
end

local function normalize_restored_dispatch(
  raw_dispatch,
  ws,
  raw_thread_ws_id,
  thread_origin_verified
)
  local d = vim.deepcopy(raw_dispatch)
  local ws_origin = ws and workspace.origin_of(ws) or nil
  local raw_origin = nil_if_json_null(d.source_origin)

  if raw_origin ~= nil then
    local parsed = workspace.origin_of(raw_origin)
    if parsed then
      d.source_origin = parsed
      d.origin_unverified = nil
      if ws and workspace.same_origin(parsed, ws) then
        d.ws_id = ws.id
      else
        -- Never keep a stale ephemeral ws_id across restarts; resolve by source_origin instead.
        d.ws_id = nil
      end
    else
      d.source_origin = nil
      d.ws_id = nil
      d.origin_unverified = true
    end
  else
    local raw_d_ws_id = util.non_empty(nil_if_json_null(d.ws_id))
    local same_ws_provable = thread_origin_verified
      and ws_origin ~= nil
      and d.origin_unverified ~= true
      and (raw_d_ws_id == nil or (raw_thread_ws_id ~= nil and raw_d_ws_id == raw_thread_ws_id))
    if same_ws_provable then
      d.source_origin = vim.deepcopy(ws_origin)
      d.ws_id = ws.id
      d.origin_unverified = nil
    else
      d.legacy_ws_id = util.non_empty(nil_if_json_null(d.legacy_ws_id)) or raw_d_ws_id
      d.ws_id = nil
      d.source_origin = nil
      d.origin_unverified = true
    end
  end

  d.prev_target_origin = workspace.origin_of(nil_if_json_null(d.prev_target_origin))
  d.prev_review_closure = nil_if_json_null(d.prev_review_closure)
  return d
end

local function clone_pending_reconcile(items)
  if type(items) ~= "table" or #items == 0 then
    return nil
  end
  local out = {}
  for _, rec in ipairs(items) do
    if type(rec) == "table" then
      local copy = vim.deepcopy(rec)
      copy.persist_error = nil_if_json_null(copy.persist_error)
      copy.listener_errors = nil_if_json_null(copy.listener_errors)
      table.insert(out, copy)
    end
  end
  return #out > 0 and out or nil
end

local function normalize_historical_item(item, default_lane, opts)
  local restored = type(opts) == "table" and opts.restored == true
  local ws = type(opts) == "table" and opts.ws or nil
  local raw_ws_id = type(opts) == "table" and opts.raw_ws_id or nil
  local origin_verified = type(opts) == "table" and opts.origin_verified == true

  local copy = vim.deepcopy(item)
  local lane = util.non_empty(nil_if_json_null(copy.lane)) or default_lane or "follow_up"
  if lane ~= "steering" and lane ~= "follow_up" then
    lane = default_lane or "follow_up"
  end
  copy.lane = lane
  copy.historical = true
  copy.status = "incomplete"
  copy.attachments = thread_attachments.clone_metadata_list(item.attachments)
  copy.refs = composer_refs.clone_list(item.refs, { persist = true })
  -- Strip live delivery/mount/snapshot state so historical records are strictly read-only.
  copy.wire_text = nil
  copy.folded_system_ids = nil
  copy.frozen_snapshot = nil
  copy.accepted = nil
  copy.delivery_id = nil

  if restored and type(copy.comment_dispatches) == "table" then
    local normalized = {}
    for _, d in ipairs(copy.comment_dispatches) do
      if type(d) == "table" then
        table.insert(normalized, normalize_restored_dispatch(d, ws, raw_ws_id, origin_verified))
      end
    end
    copy.comment_dispatches = normalized
  end
  return copy
end

local function clone_active_user_queue(items, opts)
  local persist = type(opts) == "table" and opts.persist == true
  local out = {}
  for _, item in ipairs(items or {}) do
    if type(item) == "table" and item.historical ~= true then
      local copy = vim.deepcopy(item)
      copy.attachments = thread_attachments.clone_metadata_list(item.attachments)
      copy.refs = composer_refs.clone_list(item.refs, persist and { persist = true } or nil)
      if persist then
        copy.frozen_snapshot = nil
      end
      copy.historical = nil
      table.insert(out, copy)
    end
  end
  return out
end

local function merge_historical_queues(prior_items, steering_items, follow_up_items, opts)
  local merged = {}
  local seen_ids = {}
  local function append_list(items, default_lane)
    for _, item in ipairs(items or {}) do
      if type(item) == "table" then
        local id = util.non_empty(nil_if_json_null(item.id))
        if not id or not seen_ids[id] then
          if id then
            seen_ids[id] = true
          end
          table.insert(merged, normalize_historical_item(item, default_lane, opts))
        end
      end
    end
  end
  append_list(prior_items, nil)
  append_list(steering_items, "steering")
  append_list(follow_up_items, "follow_up")
  return merged
end

local function collect_historical_for_save(th)
  local extra_steering = {}
  local extra_follow = {}
  if type(th.queue) == "table" then
    for _, item in ipairs(th.queue.steering or {}) do
      if type(item) == "table" and item.historical == true then
        table.insert(extra_steering, item)
      end
    end
    for _, item in ipairs(th.queue.follow_up or {}) do
      if type(item) == "table" and item.historical == true then
        table.insert(extra_follow, item)
      end
    end
  end
  return merge_historical_queues(th.historical_queue, extra_steering, extra_follow, nil)
end

local function resolve_target_workspace_fields(spec, ws, opts, thread_origin_verified)
  local restored = type(opts) == "table" and opts.restored == true
  local raw_ws_id = type(opts) == "table" and opts.raw_ws_id or nil
  local ws_origin = workspace.origin_of(ws)
  local raw_target_id = util.non_empty(nil_if_json_null(spec.target_workspace_id))
  local raw_target_origin = nil_if_json_null(spec.target_workspace_origin)

  if not restored then
    local origin = workspace.origin_of(raw_target_origin)
      or (raw_target_id and workspace.origin_of(raw_target_id))
      or nil
    return raw_target_id,
      origin,
      spec.target_workspace_unverified == true or nil,
      util.non_empty(nil_if_json_null(spec.legacy_target_workspace_id))
  end

  if raw_target_origin ~= nil then
    local parsed = workspace.origin_of(raw_target_origin)
    if parsed then
      if ws_origin and workspace.same_origin(parsed, ws_origin) then
        return ws.id, parsed, nil, nil
      end
      local open_target = workspace.resolve_origin(parsed, { allow_archived = true })
      return open_target and open_target.id or nil, parsed, nil, nil
    end
    return nil, nil, true, raw_target_id
  end

  if raw_target_id ~= nil then
    if thread_origin_verified and raw_ws_id ~= nil and raw_target_id == raw_ws_id and ws_origin then
      return ws.id, vim.deepcopy(ws_origin), nil, nil
    end
    return nil,
      nil,
      true,
      util.non_empty(nil_if_json_null(spec.legacy_target_workspace_id)) or raw_target_id
  end

  return nil,
    nil,
    spec.target_workspace_unverified == true or nil,
    util.non_empty(nil_if_json_null(spec.legacy_target_workspace_id))
end

---@param ws_id string
---@return boolean
function M.is_workspace_read_only(ws_id)
  local ws = workspace.get(ws_id)
  return not ws or not ws.store or ws.store.read_only or ws.store.closed
end

---@param ws table
---@param spec table
---@param opts? { restored?: boolean, raw_ws_id?: string|nil }
---@return table
function M.build_thread(ws, spec, opts)
  local ws_origin_val, ws_origin_unverified, thread_origin_verified =
    resolve_thread_origin_fields(spec, ws, opts)
  local restored = type(opts) == "table" and opts.restored == true
  local queue_in = spec.queue or {}
  local queue_opts = restored
      and {
        restored = true,
        ws = ws,
        raw_ws_id = opts.raw_ws_id,
        origin_verified = thread_origin_verified,
      }
    or nil
  local active_steering, active_follow_up, historical_queue
  if restored then
    -- Active user lanes always start empty on restore; persisted items become read-only history.
    active_steering = {}
    active_follow_up = {}
    historical_queue = merge_historical_queues(
      spec.historical_queue,
      queue_in.steering,
      queue_in.follow_up,
      queue_opts
    )
  else
    active_steering = clone_active_user_queue(queue_in.steering)
    active_follow_up = clone_active_user_queue(queue_in.follow_up)
    historical_queue = merge_historical_queues(spec.historical_queue, nil, nil, nil)
  end
  local handoff_injected = nil
  if spec.handoff_context ~= nil then
    handoff_injected = spec.handoff_injected == true
  end
  local plan_val = nil
  if spec.plan ~= nil then
    plan_val = thread_plan.is_structured(spec.plan) and thread_plan.normalize(spec.plan)
      or vim.deepcopy(spec.plan)
  end
  local target_ws_id, target_ws_origin, target_ws_unverified, legacy_target_ws_id =
    resolve_target_workspace_fields(spec, ws, opts, thread_origin_verified)
  return {
    id = spec.id,
    ws_id = ws.id,
    project_id = spec.project_id or ws.project_id,
    workspace_origin = ws_origin_val,
    workspace_origin_unverified = ws_origin_unverified,
    title = spec.title or spec.id,
    status = spec.status or "idle",
    parent_id = spec.parent_id,
    parent_ids = spec.parent_ids and vim.deepcopy(spec.parent_ids) or nil,
    fork_entry_id = spec.fork_entry_id,
    entry_lineage = spec.entry_lineage and vim.deepcopy(spec.entry_lineage) or {},
    origin = spec.origin or "new",
    run_id = spec.run_id,
    read_only = spec.read_only == true or nil,
    recovered_state = spec.recovered_state,
    recovery_notice = spec.recovery_notice,
    strategy = spec.strategy,
    source_refs = spec.source_refs and vim.deepcopy(spec.source_refs) or nil,
    included_summary = spec.included_summary,
    target_workspace_id = target_ws_id,
    target_workspace_origin = target_ws_origin,
    target_workspace_unverified = target_ws_unverified,
    legacy_target_workspace_id = legacy_target_ws_id,
    handoff_context = spec.handoff_context,
    handoff_injected = handoff_injected,
    handoff_package = spec.handoff_package and vim.deepcopy(spec.handoff_package) or nil,
    merge_record = type(spec.merge_record) == "table" and vim.deepcopy(spec.merge_record) or nil,
    provider = spec.provider,
    model = spec.model,
    thinking = spec.thinking,
    messages = spec.messages and vim.deepcopy(spec.messages) or {},
    queue = {
      steering = active_steering,
      follow_up = active_follow_up,
      system = queue_in.system and vim.deepcopy(queue_in.system) or {},
    },
    historical_queue = historical_queue,
    last_queue_seq = is_positive_int(spec.last_queue_seq) and spec.last_queue_seq or nil,
    pending_reconcile = clone_pending_reconcile(spec.pending_reconcile),
    composer_draft = spec.composer_draft or "",
    composer_refs = composer_refs.clone_list(spec.composer_refs),
    draft_attachments = thread_attachments.clone_metadata_list(spec.draft_attachments),
    plan = plan_val,
    plan_doc_revision = type(spec.plan_doc_revision) == "number" and spec.plan_doc_revision or nil,
    plan_doc_hash = type(spec.plan_doc_hash) == "string"
        and spec.plan_doc_hash ~= ""
        and spec.plan_doc_hash
      or nil,
    plan_doc_history = type(spec.plan_doc_history) == "table" and vim.deepcopy(
      spec.plan_doc_history
    ) or {},
    step_commits = type(spec.step_commits) == "table" and vim.deepcopy(spec.step_commits) or {},
    plan_pr_report = type(spec.plan_pr_report) == "table" and vim.deepcopy(spec.plan_pr_report)
      or nil,
    plan_pr_report_history = type(spec.plan_pr_report_history) == "table" and vim.deepcopy(
      spec.plan_pr_report_history
    ) or {},
    plan_dispatch = thread_plan_steps.normalize_dispatch(
      spec.plan_dispatch,
      { restored = restored }
    ),
    plan_dispatches = thread_plan_steps.normalize_dispatches(
      spec.plan_dispatches,
      { restored = restored }
    ),
    backend_session_id = spec.backend_session_id,
    session_file = spec.session_file,
    leaf_entry_id = spec.leaf_entry_id,
    pending_ui_request = nil,
    history_unverified = nil,
    usage = nil,
    tbuf = nil,
    cbuf = nil,
  }
end

---@param th table
---@return table
function M.serialize(th)
  local hist = collect_historical_for_save(th)
  return {
    id = th.id,
    ws_id = th.ws_id,
    project_id = th.project_id,
    workspace_origin = th.workspace_origin_unverified and workspace.origin_of(th.workspace_origin)
      or (workspace.origin_of(th.workspace_origin) or workspace.origin_of(th.ws_id)),
    workspace_origin_unverified = th.workspace_origin_unverified == true or nil,
    title = th.title,
    status = th.status,
    parent_id = th.parent_id,
    parent_ids = th.parent_ids,
    fork_entry_id = th.fork_entry_id,
    entry_lineage = th.entry_lineage,
    origin = th.origin,
    run_id = th.run_id,
    read_only = th.read_only == true or nil,
    recovered_state = th.recovered_state,
    strategy = th.strategy,
    source_refs = th.source_refs,
    included_summary = th.included_summary,
    target_workspace_id = th.target_workspace_id,
    target_workspace_origin = workspace.origin_of(th.target_workspace_origin),
    target_workspace_unverified = th.target_workspace_unverified == true or nil,
    legacy_target_workspace_id = th.legacy_target_workspace_id,
    handoff_context = th.handoff_context,
    handoff_injected = th.handoff_injected,
    handoff_package = th.handoff_package,
    merge_record = th.merge_record,
    provider = th.provider,
    model = th.model,
    thinking = th.thinking,
    messages = th.messages,
    queue = {
      steering = clone_active_user_queue(th.queue and th.queue.steering, { persist = true }),
      follow_up = clone_active_user_queue(th.queue and th.queue.follow_up, { persist = true }),
      system = th.queue and th.queue.system or {},
    },
    historical_queue = #hist > 0 and hist or nil,
    last_queue_seq = is_positive_int(th.last_queue_seq) and th.last_queue_seq or nil,
    pending_reconcile = clone_pending_reconcile(th.pending_reconcile),
    composer_draft = th.composer_draft,
    composer_refs = composer_refs.clone_list(th.composer_refs, { persist = true }),
    draft_attachments = thread_attachments.clone_metadata_list(th.draft_attachments),
    plan = th.plan,
    plan_doc_revision = th.plan_doc_revision,
    plan_doc_hash = th.plan_doc_hash,
    plan_doc_history = th.plan_doc_history,
    step_commits = th.step_commits,
    plan_pr_report = th.plan_pr_report,
    plan_pr_report_history = (
      type(th.plan_pr_report_history) == "table" and #th.plan_pr_report_history > 0
    )
        and th.plan_pr_report_history
      or nil,
    plan_dispatch = type(th.plan_dispatch) == "table" and vim.deepcopy(th.plan_dispatch) or nil,
    plan_dispatches = (type(th.plan_dispatches) == "table" and #th.plan_dispatches > 0)
        and vim.deepcopy(th.plan_dispatches)
      or nil,
    backend_session_id = th.backend_session_id,
    session_file = th.session_file,
    leaf_entry_id = th.leaf_entry_id,
  }
end

---@param ws table
---@param on_before_close fun(ws_id: string)
function M.wire_close_hook(ws, on_before_close)
  index_guard.wire_close_hook(ws, on_before_close)
end

local function build_workspace_payload(thread_list)
  local payload = { threads = {} }
  for _, th in ipairs(thread_list) do
    table.insert(payload.threads, M.serialize(th))
  end
  return payload
end

---@param ws_id string
---@param thread_list table[]
---@return boolean, string|nil
function M.save_workspace(ws_id, thread_list)
  local ws, err = resolve_writable_ws(ws_id)
  if not ws then
    return false, err
  end
  local ok_write, write_err =
    ws.store:write_json(THREADS_FILE, build_workspace_payload(thread_list), {
      sync = true,
    })
  if not ok_write then
    return false, write_err
  end
  index_guard.mark_loaded(ws.store, #thread_list > 0)
  return true, nil
end

---@param ws_id string
---@param thread_list table[]
---@param opts? { delay_ms?: integer, on_error?: fun(err: string, ws: table) }
---@return boolean, string|nil
function M.save_workspace_debounced(ws_id, thread_list, opts)
  local ws, err = resolve_writable_ws(ws_id)
  if not ws then
    return false, err
  end
  opts = opts or {}
  local user_on_error = opts.on_error
  return ws.store:write_json_debounced(
    THREADS_FILE,
    build_workspace_payload(thread_list),
    opts.delay_ms or 60,
    {
      on_error = function(async_err)
        util.notify(
          string.format(
            "failed to save %s for workspace %s (%s): %s",
            THREADS_FILE,
            tostring(ws.name or ws.id),
            tostring(ws.id),
            tostring(async_err)
          ),
          vim.log.levels.WARN
        )
        if type(user_on_error) == "function" then
          pcall(user_on_error, async_err, ws)
        end
      end,
    }
  )
end

---@param ws table
---@return table|nil, string|nil
function M.load_workspace(ws)
  if not ws or not ws.store then
    return nil, "invalid workspace"
  end
  local data, read_err, status = ws.store:read_json(THREADS_FILE, nil)
  if read_err then
    index_guard.mark_corrupt(ws.store, read_err)
    return nil, read_err
  end
  if status == "missing" then
    index_guard.mark_loaded(ws.store, false)
    return { threads = {} }, nil
  end
  local ok_valid, valid_err = validate_threads_payload(data)
  if not ok_valid then
    index_guard.mark_corrupt(ws.store, valid_err)
    return nil, valid_err
  end
  index_guard.mark_loaded(ws.store, #data.threads > 0)
  return data, nil
end

function M.flush_all()
  index_guard.flush_all()
end

function M.reset()
  index_guard.reset({ cancel_pending = true })
end

return M
