--- Thread lifecycle, run control, unified queue rollback, and workspace recovery.
local agent = require("pide.transport_pi")
local background = require("pide.background")
local config = require("pide.config")
local subagents = require("pide.subagents")
local system_delivery = require("pide.thread.system_delivery")
local thread_adopt = require("pide.thread.adopt")
local thread_attachments = require("pide.thread.attachments")
local thread_fork = require("pide.thread.fork")
local thread_pi_subagents = require("pide.thread.pi_subagents")
local thread_plan = require("pide.thread.plan")
local thread_plan_doc = require("pide.thread.plan_doc")
local thread_plan_patch = require("pide.thread.plan_patch")
local thread_plan_pr_report = require("pide.thread.plan_pr_report")
local thread_plan_steps = require("pide.thread.plan_steps")
local thread_queue = require("pide.thread.queue")
local thread_restore = require("pide.thread.restore")
local thread_run_binding = require("pide.thread.run_binding")
local thread_runtime = require("pide.thread.runtime")
local thread_step_commit = require("pide.thread.step_commit")
local thread_store = require("pide.thread.store")
local thread_ui_requests = require("pide.thread.ui_requests")
local transcript = require("pide.thread.transcript")
local transcript_format = require("pide.thread.transcript_format")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

M.THINKING_LEVELS = { "off", "minimal", "low", "medium", "high", "xhigh", "max" }
M.index_state = thread_store.index_state
M.resolve_fork_entry_id = thread_fork.resolve_fork_entry_id
M.run_ephemeral = thread_runtime.run_ephemeral
M.PLAN_STATUS_MARKS = thread_plan.PLAN_STATUS_MARKS
M.new_plan = thread_plan.new_plan
M.validate_plan = thread_plan.validate
M.find_plan_item = thread_plan.find_item
M.ready_plan_items = thread_plan.ready_items
M.normalize_plan = thread_plan.normalize
M.parse_plan_patch = thread_plan_patch.parse_plan_patch
M.transcript_format = {
  format_plan_lines = transcript_format.format_plan_lines,
  render_thread_lines = transcript_format.render_thread_lines,
  format_assistant_block = transcript_format.format_assistant_block,
  format_live_tools = transcript_format.format_live_tools,
  summarize_tool_result = transcript_format.summarize_tool_result,
}
M.attachments = {
  detect_mime = thread_attachments.detect_mime,
  normalize = thread_attachments.normalize,
  build_payload = thread_attachments.build_images_payload,
  validate_model = thread_attachments.validate_model_supports_images,
}

local threads = {}
local thread_order = {}
local thread_seq = 0
local touched_workspaces = {}
local event_emitter = util.new_emitter()
local turn_complete_emitter = util.new_emitter()
local comment_rollback_emitter = util.new_emitter()
local listener_disposables = util.new_disposables()
local delivery_watchers = {}
local resume_resync_in_flight = {}

local function clear_delivery_watchers(thread_id, settle_ev)
  local list = {}
  for w in pairs(delivery_watchers) do
    if thread_id == nil or w.thread_id == thread_id then
      table.insert(list, w)
    end
  end
  for _, w in ipairs(list) do
    w.dispose()
    if settle_ev ~= nil and type(w.on_settled) == "function" then
      pcall(w.on_settled, settle_ev)
    end
  end
end

local function threads_in_workspace(ws_id)
  local list = {}
  for _, id in ipairs(thread_order) do
    local th = threads[id]
    if th and th.ws_id == ws_id then
      table.insert(list, th)
    end
  end
  return list
end

local function persist_workspace(ws_id)
  touched_workspaces[ws_id] = true
  return thread_store.save_workspace(ws_id, threads_in_workspace(ws_id))
end

local function record_plan_patch_rejection(th, res, opts)
  opts = opts or {}
  local is_conflict = res.code == "revision_conflict"
  local should_record = opts.record_conflict == true
    or opts.source == "agent"
    or (is_conflict and opts.record_conflict ~= false)
  if not should_record then
    return
  end
  local kind = is_conflict and "plan_conflict" or "notice"
  local dedupe_key = util.non_empty(opts.dedupe_key)
  if not dedupe_key then
    if util.non_empty(opts.turn_entry_id) then
      dedupe_key =
        string.format("plan_patch:%s:%s:%s", th.id, opts.turn_entry_id, tostring(res.code))
    else
      local base_key = string.format(
        "plan_patch:%s:%s:exp=%s:cur=%s",
        th.id,
        tostring(res.code),
        tostring(res.expected_revision),
        tostring(res.current_revision)
      )
      local delivered_matches = 0
      local pending_match = false
      local sys_list = type(th.queue) == "table" and th.queue.system or nil
      if type(sys_list) == "table" then
        for _, item in ipairs(sys_list) do
          if
            type(item) == "table"
            and type(item.dedupe_key) == "string"
            and (
              item.dedupe_key == base_key
              or item.dedupe_key:sub(1, #base_key + 2) == base_key .. ":n"
            )
          then
            if item.delivered then
              delivered_matches = delivered_matches + 1
            else
              pending_match = true
            end
          end
        end
      end
      dedupe_key = (not pending_match and delivered_matches > 0)
          and (base_key .. ":n" .. tostring(delivered_matches + 1))
        or base_key
    end
  end
  M.enqueue_system(th.id, {
    kind = kind,
    text = thread_plan_patch.format_rejection_text(res),
    source = { domain = "thread", thread_id = th.id },
    evidence = {},
    dedupe_key = dedupe_key,
  })
  event_emitter.emit({
    type = "plan_patch_rejected",
    thread_id = th.id,
    code = res.code,
    expected_revision = res.expected_revision,
    current_revision = res.current_revision,
    message = res.message,
  })
  if not opts.silent then
    util.notify(
      string.format(
        "Plan patch rejected on %s (%s): %s",
        th.title or th.id,
        tostring(res.code),
        tostring(res.message)
      ),
      vim.log.levels.WARN
    )
  end
end

local function apply_turn_plan_patch(th, turn_info)
  if
    not th
    or type(turn_info) ~= "table"
    or type(turn_info.text) ~= "string"
    or turn_info.text == ""
    or turn_info.stop_reason == "aborted"
    or turn_info.stop_reason == "error"
    or thread_store.is_workspace_read_only(th.ws_id)
  then
    return
  end
  local patch, parse_err = thread_plan_patch.parse_plan_patch(turn_info.text)
  if parse_err then
    local cur_plan = th.plan ~= nil and thread_plan.normalize(th.plan) or nil
    local cur_rev = cur_plan and cur_plan.revision or 0
    record_plan_patch_rejection(th, {
      ok = false,
      code = parse_err.code,
      message = parse_err.message,
      current_revision = cur_rev,
    }, {
      source = "agent",
      turn_entry_id = turn_info.entry_id,
    })
    return
  end
  if patch ~= nil then
    M.apply_plan_patch(th.id, patch, {
      source = "agent",
      turn_entry_id = turn_info.entry_id,
    })
  end
end

local function handle_turn_complete(th, turn_info)
  apply_turn_plan_patch(th, turn_info)
  if
    th
    and th.plan ~= nil
    and (type(turn_info) ~= "table" or turn_info.stop_reason ~= "aborted")
  then
    thread_plan_doc.sync(th, persist_workspace, event_emitter.emit)
  end
  turn_complete_emitter.emit(th, turn_info)
end

---@param th table
---@param opts? table
---@return table[]|nil failed_items, PideClearQueueResult|nil clear_err
local function maybe_resync_running_client(th, opts)
  opts = opts or {}
  local rt = thread_runtime.get(th.id)
  local status_ok = th.status == "running"
    or (opts.allow_needs_input == true and th.status == "needs_input")
  if
    not rt
    or thread_run_binding.is_bound(th.id)
    or not status_ok
    or not rt.pi_streaming
    or not rt.client
    or not rt.client:is_alive()
  then
    return nil, nil
  end
  if opts.require_user_items and not thread_queue.has_active_user_items(th) then
    return nil, nil
  end
  if opts.require_non_slash_user_items and not thread_queue.has_non_slash_user_items(th) then
    return nil, nil
  end
  if
    opts.require_unmounted_system
    and not system_delivery.has_unmounted_pending(
      th,
      thread_queue.collect_mounted_system_ids(th, rt.in_flight_system_ids)
    )
  then
    return nil, nil
  end
  local failed, clear_err = thread_queue.resync_client(th, rt, comment_rollback_emitter.emit)
  if clear_err then
    return nil, clear_err
  end
  if opts.persist then
    persist_workspace(th.ws_id)
  end
  return failed, nil
end

---@param th table
---@param opts? { allow_needs_input?: boolean }
---@return PideClearQueueResult|nil
local function resync_unmounted_on_resume(th, opts)
  if resume_resync_in_flight[th.id] then
    return nil
  end
  resume_resync_in_flight[th.id] = true
  local ok, res_or_err, clear_err = pcall(maybe_resync_running_client, th, {
    allow_needs_input = opts and opts.allow_needs_input == true or nil,
    require_non_slash_user_items = true,
    require_unmounted_system = true,
    persist = true,
  })
  resume_resync_in_flight[th.id] = nil
  if not ok then
    error(res_or_err)
  end
  return clear_err
end

local function handle_runtime_event(ev)
  thread_step_commit.observe_tool_event(ev)
  if
    type(ev) == "table"
    and (
      ev.type == "agent_start"
      or (ev.type == "status_changed" and (ev.status == "running" or ev.status == "needs_input"))
    )
  then
    local th = threads[ev.thread_id]
    if th then
      thread_step_commit.note_workspace_actor(th.ws_id, "active_thread", th.id)
    end
  end
  event_emitter.emit(ev)
end

local runtime_hooks = {
  on_event = handle_runtime_event,
  on_turn_complete = handle_turn_complete,
  on_comment_rollback = comment_rollback_emitter.emit,
  on_persist = persist_workspace,
  on_client_exit = function(th, res)
    clear_delivery_watchers(th.id, {
      type = "client_exit",
      thread_id = th.id,
      code = res and res.code or nil,
    })
  end,
  on_needs_input_resumed = function(th)
    local clear_err = resync_unmounted_on_resume(th)
    if clear_err then
      util.notify(
        "Failed to resync queued prompts on resume (" .. clear_err.message .. ")",
        vim.log.levels.WARN
      )
    end
  end,
}

local function runtime_for(th)
  return thread_runtime.for_thread(th, runtime_hooks)
end

local function flush_workspace_on_close(ws_id)
  if touched_workspaces[ws_id] then
    persist_workspace(ws_id)
    return
  end
  local ws = workspace.get(ws_id)
  if ws and ws.store and not ws.store.closed and not ws.store.read_only then
    ws.store:flush("threads.json")
  end
end

local function wire_workspace_hooks(ws)
  thread_store.wire_close_hook(ws, flush_workspace_on_close)
end

local function require_writable_thread(thread_id)
  local th = threads[thread_id]
  if not th then
    return nil, nil, "unknown thread: " .. tostring(thread_id)
  end
  if th.read_only then
    return nil, nil, "read_only"
  end
  local ws, ws_err = workspace.resolve(th.ws_id, { writable = true, allow_archived = true })
  if not ws then
    return nil, nil, ws_err
  end
  return th, runtime_for(th), nil
end

local function gate_writable_thread(thread_id, cmd, ...)
  local th, rt, err = require_writable_thread(thread_id)
  if not th then
    return nil, nil, nil, err
  end
  local gated, gate_res, gate_err = thread_run_binding.gate(thread_id, cmd, ...)
  if gated then
    return nil, nil, gate_res, gate_err
  end
  return th, rt, nil, nil
end

local function rollback_queued_items(th, items)
  local result = thread_queue.rollback_items(th, items, comment_rollback_emitter.emit)
  if result.count > 0 then
    persist_workspace(th.ws_id)
  end
  return result
end

local function stop_and_drain(th, rt)
  local was_active = th.status == "running" or th.status == "needs_input" or rt.pi_streaming
  local had_active_queue = thread_queue.has_active_user_items(th)
  local clear_res
  if was_active or had_active_queue then
    clear_res = rt:abort(true, { cancel_pending_ui = true, cancel_reason = "stopped" })
  else
    thread_ui_requests.clear_thread(th, rt, "stopped")
    clear_res = { ok = true, status = "cleared" }
  end
  local rolled
  if clear_res.ok then
    local drained = thread_queue.drain_user_queues(th)
    rolled = rollback_queued_items(th, drained)
    if #drained > 0 then
      event_emitter.emit({ type = "queue_changed", thread_id = th.id })
    end
  else
    rolled = thread_queue.rollback_items(th, {})
    rolled.queue_clear_failed = true
    rolled.queue_clear_status = clear_res.status
    rolled.queue_clear_error = clear_res.message
    local has_local_queue = thread_queue.has_active_user_items(th)
    local prefix = has_local_queue
        and "Stopped active turn, but queued prompts were not confirmed withdrawn ("
      or "Stopped active turn, but remote queue clear was not confirmed ("
    util.notify(prefix .. clear_res.message .. ")", vim.log.levels.WARN)
  end
  rolled.active = was_active or had_active_queue or rolled.count > 0
  if not rolled.active and not rolled.queue_clear_failed then
    rolled.reason = "no_active_run"
  end
  rt:set_status("idle")
  event_emitter.emit({ type = "aborted", thread_id = th.id })
  return rolled
end

local function drop_thread_record(thread_id)
  clear_delivery_watchers(thread_id, nil)
  threads[thread_id] = nil
  for i = #thread_order, 1, -1 do
    if thread_order[i] == thread_id then
      table.remove(thread_order, i)
      break
    end
  end
  thread_runtime.drop(thread_id)
end

local function register_thread(ws, spec, before_emit)
  local ok_idx, idx_err = thread_store.check_writable(ws.id)
  if not ok_idx then
    return nil, idx_err
  end
  wire_workspace_hooks(ws)

  thread_seq = thread_seq + 1
  -- Use a unique token so threads from separate workspaces/sessions never collide on restore.
  local id = spec.id or ("t-" .. util.unique_token())
  local th = thread_store.build_thread(
    ws,
    vim.tbl_extend("force", spec, {
      id = id,
      title = spec.title or ("Thread #" .. tostring(thread_seq)),
    })
  )

  threads[id] = th
  table.insert(thread_order, id)
  local rt = runtime_for(th)
  transcript.seed_seen(rt.seen_entries, th.messages, th.session_file)
  if type(before_emit) == "function" then
    before_emit(th, rt)
  end
  local ok_save, save_err = persist_workspace(ws.id)
  if not ok_save then
    drop_thread_record(id)
    return nil, save_err
  end
  event_emitter.emit({ type = "thread_created", thread_id = th.id })
  return th, nil
end

---@param opts? table
---@return table|nil, string|nil
function M.create(opts)
  opts = opts or {}
  local ws, ws_err = workspace.resolve(opts.ws_id, { writable = true })
  if not ws then
    return nil, ws_err
  end

  local cfg = config.get().agent or {}
  local opt_model = util.non_empty(opts.model)
  local opt_provider = util.non_empty(opts.provider)
  local model = opt_model or util.non_empty(cfg.model)
  -- Keep (provider, model) paired: an explicit model never inherits a mismatched default provider.
  local provider
  if opt_model ~= nil then
    provider = opt_provider
  else
    provider = opt_provider or util.non_empty(cfg.provider)
  end
  local thinking = util.non_empty(opts.thinking) or util.non_empty(cfg.thinking)

  return register_thread(ws, {
    id = opts.id,
    title = opts.title,
    parent_id = opts.parent_id,
    parent_ids = opts.parent_ids,
    fork_entry_id = opts.fork_entry_id,
    entry_lineage = opts.entry_lineage,
    origin = opts.origin,
    run_id = opts.run_id,
    strategy = opts.strategy,
    source_refs = opts.source_refs,
    included_summary = opts.included_summary,
    target_workspace_id = opts.target_workspace_id,
    handoff_context = opts.handoff_context,
    handoff_injected = opts.handoff_injected,
    handoff_package = opts.handoff_package,
    merge_record = opts.merge_record,
    provider = provider,
    model = model,
    thinking = thinking,
    messages = opts.messages,
    composer_draft = opts.composer_draft,
    composer_refs = opts.composer_refs,
    draft_attachments = opts.draft_attachments,
    plan = opts.plan,
    backend_session_id = opts.backend_session_id,
    session_file = opts.session_file,
    leaf_entry_id = opts.leaf_entry_id,
  })
end

---@param thread_id string
---@param opts? table
---@return table|nil, string|nil
function M.fork(thread_id, opts)
  local source = threads[thread_id]
  if not source then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  local rt = thread_runtime.get(thread_id)
  local source_running = source.status == "running"
    or source.status == "needs_input"
    or (rt ~= nil and (rt.pi_streaming == true or rt.reconciling == true))
  return thread_fork.execute(source, opts, {
    register_thread = register_thread,
    source_running = source_running,
  })
end

---@param thread_id string
---@param opts? { branch_leaf_id?: string, entry_id?: string }
---@return table[]|nil, string|nil
function M.get_history_entries(thread_id, opts)
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  return thread_fork.get_history_entries(th, opts), nil
end

---@param thread_id string
---@return table[]|nil, string|nil
function M.list_branches(thread_id)
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  return thread_fork.list_branches(th), nil
end

---@param run_id string
---@param thread_id string
---@param opts? { client?: table, controller?: PideRunController }
---@return PideRunBindingInfo|nil, string|nil
function M.bind_run(run_id, thread_id, opts)
  opts = opts or {}
  local th, rt, err = require_writable_thread(thread_id)
  if not th then
    return nil, err
  end
  local client = opts.client
  if client == nil and rt.client and rt.client:is_alive() then
    client = rt.client
  end
  local bound, bind_err = thread_run_binding.bind(run_id, thread_id, {
    client = client,
    controller = opts.controller,
  })
  if not bound then
    return nil, bind_err
  end
  if opts.client ~= nil and rt.client ~= opts.client then
    rt:attach_client(opts.client)
    if opts.client.session_id and not th.backend_session_id then
      th.backend_session_id = opts.client.session_id
    end
    if opts.client.session_file and not th.session_file then
      th.session_file = opts.client.session_file
    end
  end
  return bound, nil
end

---@param run_id string
---@return boolean
function M.unbind_run(run_id)
  return thread_run_binding.unbind(run_id)
end

---@param run_id string
---@return string|nil thread_id, PideRunBindingInfo|nil binding
function M.run_binding(run_id)
  return thread_run_binding.by_run(run_id)
end

---@param thread_id string
---@return string|nil run_id, PideRunBindingInfo|nil binding
function M.binding_for_thread(thread_id)
  return thread_run_binding.by_thread(thread_id)
end

---@param client table|string|nil
---@return string|nil run_id, PideRunBindingInfo|nil binding
function M.binding_for_client(client)
  return thread_run_binding.by_client(client)
end

local function adopt_hooks()
  return {
    register_thread = register_thread,
    get_thread = function(id)
      return threads[id]
    end,
    remove_thread = drop_thread_record,
    runtime_for = runtime_for,
    persist_workspace = persist_workspace,
    emit_event = event_emitter.emit,
  }
end

---@param run_id string
---@param opts? PideAdoptRunOpts
---@return table|nil, string|nil
function M.adopt_run(run_id, opts)
  return thread_adopt.adopt_run(run_id, opts, adopt_hooks())
end

---@param thread_id string|nil
---@param opts? table
---@return boolean, string|nil
function M.stop_bound_run(thread_id, opts)
  local th = thread_id and threads[thread_id] or nil
  if not th then
    local msg = "unknown thread: " .. tostring(thread_id)
    util.notify(msg, vim.log.levels.WARN)
    return false, msg
  end
  local bound_run_id = thread_run_binding.by_thread(thread_id)
  local run_id = bound_run_id or util.non_empty(th.run_id)
  if not run_id then
    util.notify("No active subagent run bound to thread " .. th.title, vim.log.levels.INFO)
    return false, "no_bound_run"
  end
  local ok, err = subagents.stop(run_id, opts)
  if not ok then
    local status = subagents.status(run_id)
    local detail = status and string.format("run %s is %s", run_id, status) or tostring(err)
    util.notify(
      string.format("No active subagent run bound to thread %s (%s)", th.title, detail),
      vim.log.levels.INFO
    )
    return false, err
  end
  if bound_run_id == run_id then
    thread_run_binding.unbind(run_id)
  end
  util.notify(string.format("Stopped subagent run %s (%s)", run_id, th.title), vim.log.levels.INFO)
  return true, nil
end

local function normalize_payload_attachments(th, payload)
  local raw = payload.attachments
  if type(raw) ~= "table" or #raw == 0 then
    payload.attachments = {}
    return true, nil
  end
  local ws = workspace.get(th.ws_id)
  local normalized, err = thread_attachments.normalize_list(raw, ws and ws.root or nil)
  if not normalized then
    return false, err
  end
  payload.attachments = normalized
  return true, nil
end

---@param thread_id string
---@param input string|table
---@param opts? { steer?: boolean, mode?: "prompt"|"follow_up"|"steer" }
---@return table|nil, PideRunGateError|string|nil
function M.send(thread_id, input, opts)
  opts = opts or {}
  local th, rt, err = require_writable_thread(thread_id)
  if not th then
    return nil, err
  end

  local payload = thread_queue.normalize_input(input)
  local att_ok, att_err = normalize_payload_attachments(th, payload)
  if not att_ok then
    return nil, att_err
  end
  if vim.trim(payload.text) == "" and #payload.attachments == 0 then
    return nil, "empty prompt"
  end

  if thread_run_binding.is_bound(thread_id) then
    local cmd
    if opts.steer or opts.mode == "steer" then
      cmd = "steer"
    elseif opts.mode == "follow_up" or th.status == "running" or rt.pi_streaming then
      cmd = "follow_up"
    else
      cmd = "prompt"
    end
    local _, res, gate_err = thread_run_binding.gate(thread_id, cmd, payload, opts)
    return res, gate_err
  end

  if thread_queue.has_dedupe_key(th, payload.dedupe_key) then
    return nil, "duplicate_queue_item"
  end

  local had_queued_on_override = false
  if th.status == "needs_input" then
    thread_ui_requests.prune(th, rt, { resume_if_empty = true, run_resume_hook = true })
  end
  if th.status == "needs_input" then
    had_queued_on_override = thread_queue.has_active_user_items(th)
    if had_queued_on_override and rt.client then
      local clear_res = thread_queue.clear_remote_queue(rt.client, { require_client = true })
      if not clear_res.ok then
        return nil, clear_res.message
      end
    end
    if had_queued_on_override then
      thread_queue.strip_system_folds(th)
    end
    rt:abort(false, { cancel_pending_ui = true, cancel_reason = "override" })
    rt:set_status("idle")
    if had_queued_on_override then
      persist_workspace(th.ws_id)
    end
  end

  -- If agent_end already made Pi idle while get_entries reconciliation finishes, wait and prompt.
  if th.status == "running" and not rt.pi_streaming then
    rt:wait_for_reconcile()
    if th.status == "running" and not rt.pi_streaming then
      rt:set_status("idle")
    end
  end

  if th.status == "running" and rt.pi_streaming then
    local images, prep_err = thread_attachments.prepare_send(payload.attachments, rt.model_input)
    if prep_err then
      return nil, prep_err
    end
    local lane = (opts.steer or opts.mode == "steer") and "steering" or "follow_up"
    local should_resync = lane == "steering"
      and not system_delivery.is_slash_command(payload.text)
      and thread_queue.lane_has_folded_system(th, "follow_up")
    if should_resync and rt.client then
      local clear_res = thread_queue.clear_remote_queue(rt.client, { require_client = true })
      if not clear_res.ok then
        return nil, clear_res.message
      end
    end
    local excluded = not should_resync
        and thread_queue.collect_mounted_system_ids(th, rt.in_flight_system_ids)
      or nil
    local item = thread_queue.enqueue(th, lane, payload, {
      excluded_system_ids = excluded,
      skip_system_fold = should_resync,
    })
    local delivery_id = "d-" .. util.unique_token()
    item.delivery_id = delivery_id
    local q_delivery = {
      state = "submitted",
      disposition = nil,
      error = nil,
      returned = false,
    }
    if rt.client and rt.client:is_alive() then
      if should_resync then
        thread_queue.replay_client(th, rt, comment_rollback_emitter.emit)
        q_delivery.state = "accepted"
        q_delivery.disposition = "queued"
      else
        local send_client = rt.client
        local send_gen = rt.run_gen
        local wire = item.wire_text or item.text
        local send_fn = lane == "steering" and send_client.steer or send_client.follow_up
        local req_id, write_err = send_fn(send_client, wire, images, function(ok, data, rpc_err)
          if rt.client ~= send_client or rt.run_gen ~= send_gen then
            return
          end
          if not ok then
            q_delivery.state = "rejected"
            q_delivery.error = rpc_err or (lane .. " rejected")
            local removed = thread_queue.remove_item(th, lane, item.id)
            if removed then
              if
                q_delivery.returned
                and type(removed.comment_dispatches) == "table"
                and #removed.comment_dispatches > 0
              then
                comment_rollback_emitter.emit(th, removed.comment_dispatches)
              end
              persist_workspace(th.ws_id)
              event_emitter.emit({ type = "queue_changed", thread_id = th.id })
            end
            event_emitter.emit({
              type = "prompt_rejected",
              thread_id = th.id,
              delivery_id = delivery_id,
              lane = lane,
              error = q_delivery.error,
            })
            return
          end

          local disp = agent.prompt_disposition(data)
          q_delivery.disposition = disp or "queued"
          if disp == "handled" then
            q_delivery.state = "handled"
            if thread_queue.remove_item(th, lane, item.id) then
              persist_workspace(th.ws_id)
              event_emitter.emit({ type = "queue_changed", thread_id = th.id })
            end
            event_emitter.emit({
              type = "prompt_accepted",
              thread_id = th.id,
              delivery_id = delivery_id,
              lane = lane,
              disposition = "handled",
            })
            return
          end
          q_delivery.state = "accepted"
          item.accepted = true
          if disp == "started" or disp == "queued" then
            rt.client_expects_settled = true
            if rt.tracker then
              rt.tracker:mark_expects_agent_settled()
            end
          end
          event_emitter.emit({
            type = "prompt_accepted",
            thread_id = th.id,
            delivery_id = delivery_id,
            lane = lane,
            disposition = q_delivery.disposition,
          })
        end)
        if not req_id then
          thread_queue.remove_item(th, lane, item.id)
          return nil, write_err
        end
        local ack_ms = tonumber(opts.ack_timeout_ms) or 150
        if ack_ms > 0 and q_delivery.state == "submitted" then
          vim.wait(ack_ms, function()
            return q_delivery.state ~= "submitted"
              or rt.run_gen ~= send_gen
              or rt.client ~= send_client
          end, 5)
        end
      end
    end
    q_delivery.returned = true
    if q_delivery.state == "rejected" then
      return nil, q_delivery.error
    end
    if q_delivery.state == "handled" then
      return {
        queued = false,
        lane = lane,
        item = item,
        delivery_id = delivery_id,
        submitted = true,
        accepted = true,
        status = "handled",
        disposition = "handled",
      },
        nil
    end
    persist_workspace(th.ws_id)
    event_emitter.emit({ type = "queue_changed", thread_id = th.id })
    local accepted = q_delivery.state == "accepted"
    return {
      queued = true,
      lane = lane,
      item = item,
      delivery_id = delivery_id,
      submitted = true,
      accepted = accepted,
      status = accepted and "queued" or "submitted",
      disposition = q_delivery.disposition,
    },
      nil
  end

  -- Idle/unread/interrupted/failed: always use `prompt`, never idle `steer`/`follow_up`.
  local send_res, p_err = rt:start_prompt(payload, opts)
  if not send_res then
    return nil, p_err
  end
  if had_queued_on_override and send_res.disposition ~= "handled" then
    local _, resync_err = maybe_resync_running_client(th, { persist = true })
    if resync_err then
      util.notify(
        "Override started, but queued prompts could not be resynced (" .. resync_err.message .. ")",
        vim.log.levels.WARN
      )
    end
  end
  return send_res, nil
end

---@param thread_id string
---@param payload table
---@return table|nil, string|nil
function M.enqueue_system(thread_id, payload)
  local th, _, err = require_writable_thread(thread_id)
  if not th then
    return nil, err
  end
  local item, added, q_err = thread_queue.enqueue_system(th, payload)
  if not item then
    return nil, q_err
  end
  if not added then
    return item, nil
  end
  persist_workspace(th.ws_id)
  local _, resync_err = maybe_resync_running_client(th, {
    require_non_slash_user_items = true,
    persist = true,
  })
  if resync_err then
    util.notify(
      "System update queued, but running queue resync failed (" .. resync_err.message .. ")",
      vim.log.levels.WARN
    )
  end
  event_emitter.emit({
    type = "queue_changed",
    thread_id = th.id,
    lane = "system",
    item_id = item.id,
  })
  return item, nil
end

---@param thread_id string
---@return table|nil
function M.pending_ui_request(thread_id)
  local th = threads[thread_id]
  if not th then
    return nil
  end
  local run_id = thread_run_binding.by_thread(thread_id)
  if run_id then
    local req = subagents.pending_ui_request(run_id)
    th.pending_ui_request = req and vim.deepcopy(req) or nil
    return th.pending_ui_request
  end
  return thread_ui_requests.first_pending(th, thread_runtime.get(thread_id))
end

local function respond_ui_request(thread_id, command, reply, request_key)
  local gate_opts = request_key ~= nil and { request_key = request_key } or nil
  local th, rt, gate_res, err = gate_writable_thread(thread_id, command, reply, gate_opts)
  if not th then
    return gate_res == true, err
  end
  return thread_ui_requests.respond(th, rt, reply, request_key, {
    before_send = function()
      local resync_err = resync_unmounted_on_resume(th, { allow_needs_input = true })
      if resync_err then
        return resync_err.message
      end
      return nil
    end,
  })
end

---@param thread_id string
---@param reply { value?: string, confirmed?: boolean, cancelled?: boolean }
---@param request_key? string|table
---@return boolean, PideRunGateError|string|nil
function M.extension_ui_response(thread_id, reply, request_key)
  return respond_ui_request(thread_id, "extension_ui_response", reply, request_key)
end

---@param thread_id string
---@param lane "steering"|"follow_up"
---@param index_or_id integer|string
---@return table|nil, PideRunGateError|string|nil
function M.withdraw_queue_item(thread_id, lane, index_or_id)
  local th, rt, gate_res, err = gate_writable_thread(thread_id, "withdraw_queue_item", {
    lane = lane,
    index_or_id = index_or_id,
  })
  if not th then
    return gate_res, err
  end
  local target, _, find_err = thread_queue.find_item(th, lane, index_or_id, { active_only = true })
  if not target then
    return nil, find_err
  end
  local target_id = target.id

  local active_stream = (th.status == "running" or th.status == "needs_input") and rt.pi_streaming
  local needs_remote_clear = active_stream or (rt.client ~= nil and rt.client:is_alive())
  if needs_remote_clear then
    local clear_res = thread_queue.clear_remote_queue(rt.client, {
      require_client = active_stream,
    })
    if not clear_res.ok then
      return nil, clear_res.message
    end
  end

  local removed, rem_err = thread_queue.remove_item(th, lane, target_id, { active_only = true })
  local replay_failed = nil
  if needs_remote_clear then
    replay_failed = thread_queue.replay_client(th, rt, comment_rollback_emitter.emit)
  end
  if not removed then
    if replay_failed and #replay_failed > 0 then
      persist_workspace(th.ws_id)
      event_emitter.emit({ type = "queue_changed", thread_id = th.id })
    end
    return nil, rem_err
  end

  local rolled = rollback_queued_items(th, { removed })
  event_emitter.emit({ type = "queue_changed", thread_id = th.id })
  return rolled, nil
end

---@param thread_id string
---@param reply { value?: string, confirmed?: boolean, cancelled?: boolean }
---@param request_key? string|table
---@return boolean, PideRunGateError|string|nil
function M.respond_ui(thread_id, reply, request_key)
  return respond_ui_request(thread_id, "respond_ui", reply, request_key)
end

---@param thread_id string
---@return table|nil, PideRunGateError|string|nil
function M.abort(thread_id)
  local th, rt, gate_res, err = gate_writable_thread(thread_id, "abort")
  if not th then
    return gate_res, err
  end
  rt:abort(false, { cancel_pending_ui = false, cancel_reason = "aborted" })
  if th.status == "running" or th.status == "needs_input" then
    rt:set_status("idle")
  end
  event_emitter.emit({ type = "aborted", thread_id = th.id })
  return { aborted = true }, nil
end

---@param thread_id string
---@return table|nil, PideRunGateError|string|nil
function M.stop(thread_id)
  local th, rt, gate_res, err = gate_writable_thread(thread_id, "stop")
  if not th then
    return gate_res, err
  end
  return stop_and_drain(th, rt), nil
end

---@param thread_id string
---@param new_input string|table
---@return table|nil, PideRunGateError|string|nil
function M.interrupt(thread_id, new_input)
  local normalized = thread_queue.normalize_input(new_input)
  local th, rt, gate_res, err = gate_writable_thread(thread_id, "interrupt", normalized)
  if not th then
    return gate_res, err
  end
  local att_ok, att_err = normalize_payload_attachments(th, normalized)
  if not att_ok then
    return nil, att_err
  end
  if vim.trim(normalized.text) == "" and #normalized.attachments == 0 then
    return nil, "empty prompt"
  end
  if #normalized.attachments > 0 then
    local cap_ok, cap_err = thread_attachments.validate_model_supports_images(rt.model_input)
    if not cap_ok then
      return nil, cap_err
    end
  end
  local was_active = th.status == "running" or th.status == "needs_input" or rt.pi_streaming
  local had_active_queue = thread_queue.has_active_user_items(th)
  -- Pi has no native interrupt; clear queues, abort active run, then re-prompt.
  if was_active or had_active_queue then
    if rt.client then
      local clear_res = thread_queue.clear_remote_queue(rt.client, {
        require_client = was_active,
      })
      if not clear_res.ok then
        return nil, clear_res.message
      end
    end
    rt:abort(false, { cancel_pending_ui = true, cancel_reason = "interrupt" })
  else
    thread_ui_requests.clear_thread(th, rt, "interrupt")
  end
  local drained = thread_queue.drain_user_queues(th)
  local rolled = rollback_queued_items(th, drained)
  if #drained > 0 then
    event_emitter.emit({ type = "queue_changed", thread_id = th.id })
  end
  rt:set_status("idle")
  event_emitter.emit({ type = "aborted", thread_id = th.id })
  local sent, send_err = M.send(thread_id, normalized)
  if not sent then
    return nil, send_err
  end
  return {
    rolled = rolled,
    sent = sent,
    delivery_id = sent.delivery_id,
    submitted = sent.submitted,
    accepted = sent.accepted,
    status = sent.status,
  },
    nil
end

---@param thread_id string
---@return table|nil, PideRunGateError|string|nil
function M.compact(thread_id)
  local th, rt, gate_res, err = gate_writable_thread(thread_id, "compact")
  if not th then
    return gate_res, err
  end

  local was_active = th.status == "running" or th.status == "needs_input" or rt.pi_streaming
  local had_active_queue = thread_queue.has_active_user_items(th)
  -- Compact aborts active turns without draining Pi queues; clear & rollback first.
  if was_active or had_active_queue then
    if rt.client then
      local clear_res = thread_queue.clear_remote_queue(rt.client, {
        require_client = was_active,
      })
      if not clear_res.ok then
        return nil, clear_res.message
      end
    end
  else
    thread_ui_requests.clear_thread(th, rt, "compact")
  end

  local drained = thread_queue.drain_user_queues(th)
  local rolled = rollback_queued_items(th, drained)
  if #drained > 0 then
    event_emitter.emit({ type = "queue_changed", thread_id = th.id })
  end

  -- Preserve lazy backend_session_id materialization on empty threads.
  if not th.backend_session_id and not th.session_file then
    thread_ui_requests.clear_thread(th, rt, "compact")
    return { rolled = rolled, compacted = false, reason = "no_active_session" }, nil
  end

  local ok_c, c_err = rt:compact()
  if not ok_c then
    return nil, c_err
  end
  persist_workspace(th.ws_id)
  return { rolled = rolled, compacted = true }, nil
end

local function update_config_field(thread_id, gate_cmd, rpc_method, rpc_args, offline_apply)
  local th, rt, gate_res, err = gate_writable_thread(thread_id, gate_cmd, rpc_args)
  if not th then
    return gate_res ~= nil and gate_res ~= false, err
  end
  local prev_provider, prev_model, prev_thinking = th.provider, th.model, th.thinking
  local prev_model_input = rt.model_input
  if rt.client and rt.client:is_alive() then
    local state, rpc_err = rt.client:call_sync(rpc_method, 3000, unpack(rpc_args))
    if not state then
      return false, rpc_err
    end
    rt:sync_state_fields(state)
  else
    offline_apply(th)
  end
  local ok_save, save_err = persist_workspace(th.ws_id)
  if not ok_save then
    th.provider, th.model, th.thinking = prev_provider, prev_model, prev_thinking
    rt.model_input = prev_model_input
    return false, save_err
  end
  return true, nil
end

---@param thread_id string
---@param provider string
---@param model_id string
---@return boolean, PideRunGateError|string|nil
function M.set_model(thread_id, provider, model_id)
  return update_config_field(
    thread_id,
    "set_model",
    "set_model",
    { provider, model_id },
    function(th)
      th.provider = provider
      th.model = model_id
      local rt = thread_runtime.get(thread_id)
      if rt then
        rt.model_input = nil
      end
    end
  )
end

---@param thread_id string
---@param level string
---@return boolean, PideRunGateError|string|nil
function M.set_thinking(thread_id, level)
  return update_config_field(
    thread_id,
    "set_thinking",
    "set_thinking_level",
    { level },
    function(th)
      th.thinking = level
    end
  )
end

local DEFAULT_MODELS = {
  { provider = "anthropic", id = "claude-sonnet-4-5" },
  { provider = "anthropic", id = "claude-opus-4-5" },
  { provider = "openai", id = "gpt-5.2" },
  { provider = "google", id = "gemini-2.5-pro" },
}

---@param thread_id string
---@return { provider: string, id: string }[]
function M.available_models(thread_id)
  local th = threads[thread_id]
  local choices = {}
  local seen = {}
  local function add_model(provider, id)
    if type(id) ~= "string" or id == "" then
      return
    end
    local prov = type(provider) == "string" and provider or ""
    local key = prov .. "/" .. id
    if not seen[key] then
      seen[key] = true
      table.insert(choices, { provider = prov, id = id })
    end
  end

  local rt = th and thread_runtime.get(thread_id) or nil
  if rt and rt.client and rt.client:is_alive() then
    local data = rt.client:call_sync("get_available_models", 1500)
    if type(data) == "table" and type(data.models) == "table" then
      for _, m in ipairs(data.models) do
        if type(m) == "table" then
          add_model(m.provider, m.id or m.name)
        end
      end
    end
  end

  if #choices == 0 then
    local configured = config.get().agent and config.get().agent.models or nil
    for _, m in ipairs(type(configured) == "table" and configured or DEFAULT_MODELS) do
      if type(m) == "table" then
        add_model(m.provider, m.id)
      end
    end
  end
  if th and th.model then
    add_model(th.provider, th.model)
  end
  return choices
end

local function extract_thinking_levels(raw)
  if type(raw) ~= "table" then
    return nil
  end
  local levels = {}
  local seen = {}
  for _, level in ipairs(raw) do
    if type(level) == "string" and level ~= "" and not seen[level] then
      seen[level] = true
      table.insert(levels, level)
    end
  end
  return #levels > 0 and levels or nil
end

local function fallback_thinking_levels()
  return vim.deepcopy(M.THINKING_LEVELS)
end

---@param thread_id string
---@return string[]
function M.get_available_thinking_levels(thread_id)
  local th = threads[thread_id]
  local rt = th and thread_runtime.get(thread_id) or nil
  if rt and rt.client and rt.client:is_alive() then
    local data = rt.client:call_sync("get_available_thinking_levels", 1500)
    local levels = type(data) == "table" and extract_thinking_levels(data.levels) or nil
    if levels then
      return levels
    end
  end
  return fallback_thinking_levels()
end

---@param thread_id string
---@param opts? { full?: boolean, persist?: boolean }
---@return boolean, string|nil
function M.reconcile(thread_id, opts)
  local th, rt, err = require_writable_thread(thread_id)
  if not th then
    return false, err
  end
  local should_persist = not opts or opts.persist ~= false
  if thread_adopt.is_subagent_thread(th) then
    thread_adopt.sync_transcript(th, adopt_hooks(), {
      session_file = th.session_file,
      persist = should_persist,
      emit = true,
    })
    return true, nil
  end
  if not th.backend_session_id and not th.session_file then
    return true, nil
  end
  local client, client_err = rt:ensure_client({ persist = should_persist })
  if not client then
    return false, client_err
  end
  local ok, rec_err, data = transcript.reconcile_client(th, rt.seen_entries, client, opts)
  if not ok then
    return false, rec_err
  end
  thread_restore.clear_history_unverified(th)
  if type(data) == "table" then
    thread_pi_subagents.observe_entries(th.id, data.entries, event_emitter.emit)
    system_delivery.reconcile_delivered(th, data.entries)
  end
  if system_delivery.has_undelivered(th) and th.session_file then
    system_delivery.reconcile_delivered(th, th.session_file)
  end
  if should_persist then
    persist_workspace(th.ws_id)
  end
  return true, nil
end

---@param ws table
---@return table[], string|nil
function M.restore_workspace(ws)
  return thread_restore.restore_workspace(ws, {
    threads = threads,
    thread_order = thread_order,
    threads_in_workspace = threads_in_workspace,
    runtime_for = runtime_for,
    adopt_hooks = adopt_hooks,
    on_close = flush_workspace_on_close,
  })
end

---@class PideWorkspaceThreadStatus
---@field state "unloaded"|"load_failed"|"empty"|"loaded"
---@field source "memory"
---@field error string|nil
---@field total integer
---@field running table[]
---@field needs_input table[]
---@field unread table[]
---@field active table[]

---@param ws_id string
---@return PideWorkspaceThreadStatus
function M.workspace_status(ws_id)
  local idx_state, idx_err = thread_store.index_state(ws_id)
  if idx_state == "unloaded" then
    return {
      state = "unloaded",
      source = "memory",
      error = nil,
      total = 0,
      running = {},
      needs_input = {},
      unread = {},
      active = {},
    }
  end
  if idx_state == "corrupt" then
    return {
      state = "load_failed",
      source = "memory",
      error = idx_err or "failed to load threads.json",
      total = 0,
      running = {},
      needs_input = {},
      unread = {},
      active = {},
    }
  end

  local list = threads_in_workspace(ws_id)
  local running, needs_input, unread, active = {}, {}, {}, {}
  for _, th in ipairs(list) do
    local entry = { id = th.id, title = th.title, status = th.status }
    if th.status == "running" then
      table.insert(running, entry)
      table.insert(active, entry)
    elseif th.status == "needs_input" then
      table.insert(needs_input, entry)
      table.insert(active, entry)
    elseif th.status == "unread" then
      table.insert(unread, entry)
      table.insert(active, entry)
    end
  end

  return {
    state = #list == 0 and "empty" or "loaded",
    source = "memory",
    error = nil,
    total = #list,
    running = running,
    needs_input = needs_input,
    unread = unread,
    active = active,
  }
end

---@param thread_id string
---@return PidePlan|nil, string|nil
function M.get_plan(thread_id)
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  if th.plan == nil then
    return nil, nil
  end
  return thread_plan.normalize(th.plan), nil
end

local function is_auto_commit_enabled()
  local cfg_plans = config.get().plans
  return type(cfg_plans) ~= "table" or cfg_plans.auto_commit ~= false
end

local function collect_plan_item_statuses(plan_raw)
  local statuses = {}
  local plan = plan_raw ~= nil and thread_plan.normalize(plan_raw) or nil
  if not plan then
    return statuses
  end
  for _, list in ipairs({ plan.items or {}, plan.loose or {} }) do
    for _, item in ipairs(list) do
      statuses[item.id] = item.status
    end
  end
  return statuses
end

local function run_plan_lifecycle_hooks(th, prev_plan, stored, opts)
  opts = opts or {}
  local ws = workspace.get(th.ws_id)
  local writable = ws ~= nil
    and not workspace.is_read_only(ws)
    and not thread_store.is_workspace_read_only(th.ws_id)
  local prev_statuses = collect_plan_item_statuses(prev_plan)
  local next_statuses = collect_plan_item_statuses(stored)

  if writable and is_auto_commit_enabled() then
    for item_id, status in pairs(next_statuses) do
      if
        status == "in_progress"
        and prev_statuses[item_id] ~= "in_progress"
        and not thread_step_commit.get_baseline(th.id, item_id)
      then
        M.begin_step_commit(th.id, item_id)
      end
    end

    local completed_ids, seen = {}, {}
    local function mark_completed(id)
      if id and not seen[id] then
        seen[id] = true
        table.insert(completed_ids, id)
      end
    end
    for item_id, status in pairs(next_statuses) do
      if status == "done" and prev_statuses[item_id] ~= "done" then
        mark_completed(item_id)
      end
    end
    if opts.completed_step_id then
      mark_completed(opts.completed_step_id)
    end
    table.sort(completed_ids)

    for _, step_id in ipairs(completed_ids) do
      if thread_step_commit.get_baseline(th.id, step_id) then
        local res = M.commit_step(th.id, step_id)
        th.last_step_commit = vim.deepcopy(res)
        if not res.committed and res.reason ~= "no_changes" then
          event_emitter.emit({
            type = "step_commit_refused",
            thread_id = th.id,
            step_id = step_id,
            reason = res.reason,
            message = res.message,
            blockers = res.blockers and vim.deepcopy(res.blockers) or nil,
            unknown_paths = res.unknown_paths and vim.deepcopy(res.unknown_paths) or nil,
          })
        end
      end
    end
  end

  if thread_plan_pr_report.is_plan_complete(th.plan) then
    local report = thread_plan_pr_report.build(th)
    if report then
      if writable then
        th.plan_pr_report = vim.deepcopy(report)
        persist_workspace(th.ws_id)
      end
      event_emitter.emit({
        type = "plan_pr_report_ready",
        thread_id = th.id,
        revision = report.plan_revision,
      })
    end
  end
end

local function commit_plan(th, stored)
  local prev_plan = th.plan
  th.plan = stored
  local ok_save, save_err = persist_workspace(th.ws_id)
  if not ok_save then
    th.plan = prev_plan
    return false, save_err
  end
  local failed, resync_err = maybe_resync_running_client(th, { require_user_items = true })
  if resync_err then
    util.notify(
      "Plan saved, but running queue resync failed (" .. resync_err.message .. ")",
      vim.log.levels.WARN
    )
  end
  local rolled_queue = failed ~= nil and #failed > 0
  if rolled_queue then
    persist_workspace(th.ws_id)
    event_emitter.emit({ type = "queue_changed", thread_id = th.id })
  end
  event_emitter.emit({
    type = "plan_changed",
    thread_id = th.id,
    revision = stored.revision,
  })
  return true, nil
end

---@param thread_id string
---@return string|nil, string|nil
function M.format_plan_snapshot(thread_id)
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  if th.plan == nil then
    return nil, nil
  end
  return thread_plan.format_snapshot(th.plan), nil
end

local function has_synced_plan_doc(th)
  if th.plan_doc_revision ~= nil then
    return true
  end
  if type(th.plan_doc_hash) == "string" and th.plan_doc_hash ~= "" then
    return true
  end
  local ws = workspace.get(th.ws_id)
  return ws ~= nil and vim.fn.filereadable(thread_plan_doc.abs_path(ws, th.id)) == 1
end

---@param thread_id string
---@param input_plan PidePlan
---@param opts? { expected_revision?: integer, updated_at?: integer }
---@return PidePlan|nil, string|nil
function M.set_plan(thread_id, input_plan, opts)
  local th, _, err = require_writable_thread(thread_id)
  if not th then
    return nil, err
  end

  local prev_plan = th.plan
  local stored, prep_err = thread_plan.prepare_update(prev_plan, input_plan, opts)
  if not stored then
    return nil, prep_err
  end

  local ok_commit, commit_err = commit_plan(th, stored)
  if not ok_commit then
    return nil, commit_err
  end
  run_plan_lifecycle_hooks(th, prev_plan, stored)
  return thread_plan.clone(th.plan), nil
end

---@param thread_id string
---@param patch PidePlanPatch
---@param opts? PideApplyPlanPatchOpts
---@return PidePlanPatchResult, string|nil
function M.apply_plan_patch(thread_id, patch, opts)
  opts = opts or {}
  local th, _, err = require_writable_thread(thread_id)
  if not th then
    local code = err == "read_only" and "read_only" or "unknown_thread"
    return { ok = false, code = code, message = err }, err
  end

  local result = thread_plan_patch.prepare_apply(th.plan, patch, {
    updated_at = opts.updated_at,
  })
  if not result.ok then
    record_plan_patch_rejection(th, result, opts)
    return result, result.message
  end

  local ok_commit, commit_err = commit_plan(th, result.plan)
  if not ok_commit then
    return { ok = false, code = "persist_failed", message = commit_err }, commit_err
  end

  local doc_synced = false
  if opts.sync_doc == true or (opts.sync_doc ~= false and has_synced_plan_doc(th)) then
    local synced = thread_plan_doc.sync(th, persist_workspace, event_emitter.emit)
    doc_synced = synced ~= nil and synced.updated == true
  end

  return {
    ok = true,
    previous_revision = result.previous_revision,
    revision = result.revision,
    plan = thread_plan.clone(result.plan),
    doc_synced = doc_synced,
  },
    nil
end

---@param thread_id string
---@param item_id string
---@param record table
---@param opts? PidePlanStepRecordOpts
---@return PidePlanStepRecord|nil, string|nil
function M.record_plan_step(thread_id, item_id, record, opts)
  local th, _, err = require_writable_thread(thread_id)
  if not th then
    return nil, err
  end

  local prev_plan = th.plan
  local stored, step, step_err = thread_plan_steps.prepare_record(prev_plan, item_id, record, opts)
  if not stored then
    return nil, step_err
  end

  local ok_commit, commit_err = commit_plan(th, stored)
  if not ok_commit then
    return nil, commit_err
  end
  run_plan_lifecycle_hooks(th, prev_plan, stored, {
    completed_step_id = (step and step.status == "done") and item_id or nil,
  })
  local updated_item = thread_plan.find_item(th.plan, item_id)
  local latest = updated_item and updated_item.steps and updated_item.steps[#updated_item.steps]
  return latest and vim.deepcopy(latest) or step, nil
end

---@param thread_id string
---@param item_id string
---@param opts? PidePlanReopenStepOpts
---@return PidePlanStepRecord|nil, string|nil
function M.reopen_plan_step(thread_id, item_id, opts)
  local th, _, err = require_writable_thread(thread_id)
  if not th then
    return nil, err
  end

  local prev_plan = th.plan
  local stored, step, step_err = thread_plan_steps.prepare_reopen(prev_plan, item_id, opts)
  if not stored then
    return nil, step_err
  end

  local ok_commit, commit_err = commit_plan(th, stored)
  if not ok_commit then
    return nil, commit_err
  end
  run_plan_lifecycle_hooks(th, prev_plan, stored)
  return step, nil
end

---@param thread_id string
---@param item_id string
---@param run_id string
---@param child_thread_id string
---@param opts? PidePlanDelegateOpts
---@return PidePlanItem|nil, string|nil
function M.delegate_plan_item(thread_id, item_id, run_id, child_thread_id, opts)
  opts = opts or {}
  local th, _, err = require_writable_thread(thread_id)
  if not th then
    return nil, err
  end

  local stored, item, del_err =
    thread_plan_steps.prepare_delegate(th.plan, item_id, run_id, child_thread_id, opts)
  if not stored then
    return nil, del_err
  end

  local ok_commit, commit_err = commit_plan(th, stored)
  if not ok_commit then
    return nil, commit_err
  end
  local should_sync = opts.sync_doc == true
  if not should_sync and opts.sync_doc ~= false then
    local ws = workspace.get(th.ws_id)
    local abs_path = ws and thread_plan_doc.abs_path(ws, th.id) or nil
    should_sync = th.plan_doc_revision ~= nil
      or (abs_path ~= nil and vim.fn.filereadable(abs_path) == 1)
  end
  if should_sync then
    thread_plan_doc.sync(th, persist_workspace, event_emitter.emit)
  end
  return item, nil
end

---@param thread_id string
---@param item_id string
---@return PidePlanStepRecord[]|nil, string|nil
function M.get_plan_steps(thread_id, item_id)
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  return thread_plan_steps.get_steps(th.plan, item_id)
end

---@param thread_id string
---@param step_id string
---@param opts? { run_id?: string, now?: integer }
---@return PideStepBaseline|nil, string|nil
function M.begin_step_commit(thread_id, step_id, opts)
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  opts = opts or {}
  local bound_run_id = thread_run_binding.by_thread(thread_id)
  return thread_step_commit.begin_step_baseline(
    th.ws_id,
    th.id,
    step_id,
    vim.tbl_extend("force", {}, opts, {
      threads = threads_in_workspace(th.ws_id),
      run_id = util.non_empty(opts.run_id) or bound_run_id or util.non_empty(th.run_id),
    })
  )
end

---@param thread_id string
---@param step_id string
---@param rel_path string
---@return string|nil, string|nil
function M.record_step_write(thread_id, step_id, rel_path)
  return thread_step_commit.record_step_write(thread_id, step_id, rel_path)
end

---@param thread_id string
---@param step_id string
---@param reason? string
---@return boolean, string|nil
function M.record_step_unknown_write(thread_id, step_id, reason)
  return thread_step_commit.record_step_unknown_write(thread_id, step_id, reason)
end

---@param ws_id string
---@param opts? { thread_id?: string, step_id?: string, run_id?: string }
---@return boolean, string|nil, PideExclusivityResult
function M.workspace_busy(ws_id, opts)
  opts = opts or {}
  return thread_step_commit.workspace_busy(
    ws_id,
    vim.tbl_extend("force", {}, opts, {
      threads = threads_in_workspace(ws_id),
    })
  )
end

---@param thread_id string
---@param step_id string
---@param opts? { auto_commit?: boolean, message?: string, run_id?: string, now?: integer }
---@return PideStepCommitResult
function M.commit_step(thread_id, step_id, opts)
  local th = threads[thread_id]
  if not th then
    return {
      committed = false,
      reason = "unknown_thread",
      message = "Unknown thread: " .. tostring(thread_id),
    }
  end
  opts = opts or {}
  local bound_run_id = thread_run_binding.by_thread(thread_id)
  return thread_step_commit.commit_step(
    th.ws_id,
    th.id,
    step_id,
    vim.tbl_extend("force", {}, opts, {
      thread = th,
      threads = threads_in_workspace(th.ws_id),
      run_id = util.non_empty(opts.run_id) or bound_run_id or util.non_empty(th.run_id),
      hooks = {
        on_persist = persist_workspace,
        on_event = event_emitter.emit,
      },
    })
  )
end

---@param thread_id string
---@param opts? { require_complete?: boolean, extra_tests?: string[] }
---@return table|nil, string|nil
function M.build_plan_pr_report(thread_id, opts)
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  local report, err = thread_plan_pr_report.build(th, opts)
  if not report then
    return nil, err
  end
  if not workspace.is_read_only(th.ws_id) and not thread_store.is_workspace_read_only(th.ws_id) then
    th.plan_pr_report = vim.deepcopy(report)
    persist_workspace(th.ws_id)
  end
  return report, nil
end

---@param thread_id string
---@return table|nil, string|nil
function M.get_plan_pr_report(thread_id)
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  if type(th.plan_pr_report) ~= "table" then
    return nil, nil
  end
  return vim.deepcopy(th.plan_pr_report), nil
end

---@param thread_id string
---@param opts? PidePlanNudgeOpts
---@return PidePlanNudgeResult|nil, PideRunGateError|string|nil
function M.nudge_plan(thread_id, opts)
  local th, _, err = require_writable_thread(thread_id)
  if not th then
    return nil, err
  end
  local plan = thread_plan.normalize(th.plan)
  if not plan then
    return nil, "thread has no plan"
  end
  return thread_plan_steps.route_nudge(th, plan, opts, function(payload, send_opts)
    return M.send(th.id, payload, send_opts)
  end)
end

---@param thread_id string
---@return string|nil, string|nil
function M.plan_doc_path(thread_id)
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  local ws = workspace.get(th.ws_id)
  if not ws then
    return nil, "unknown workspace: " .. tostring(th.ws_id)
  end
  return thread_plan_doc.abs_path(ws, th.id), thread_plan_doc.rel_path(th.id)
end

---@param thread_id string
---@param opts? { force?: boolean }
---@return PidePlanDocSyncResult|nil, string|nil
function M.sync_plan_doc(thread_id, opts)
  local th, _, err = require_writable_thread(thread_id)
  if not th then
    return nil, err
  end
  return thread_plan_doc.sync(th, persist_workspace, event_emitter.emit, opts)
end

---@param thread_id string
---@param opts? { handoff_context?: string, handoff_package?: table, handoff_injected?: boolean }
---@return table|nil, string|nil
function M.update_handoff(thread_id, opts)
  local th, _, err = require_writable_thread(thread_id)
  if not th then
    return nil, err
  end
  opts = opts or {}
  local prev_ctx = th.handoff_context
  local prev_inj = th.handoff_injected
  local prev_pkg = th.handoff_package
  if opts.handoff_context ~= nil then
    th.handoff_context = opts.handoff_context
    if opts.handoff_injected ~= nil then
      th.handoff_injected = opts.handoff_injected == true
    elseif th.handoff_injected == nil then
      th.handoff_injected = false
    end
  elseif opts.handoff_injected ~= nil then
    th.handoff_injected = opts.handoff_injected == true
  end
  if opts.handoff_package ~= nil then
    th.handoff_package = type(opts.handoff_package) == "table"
        and vim.deepcopy(opts.handoff_package)
      or nil
  end
  local ok_save, save_err = persist_workspace(th.ws_id)
  if not ok_save then
    th.handoff_context = prev_ctx
    th.handoff_injected = prev_inj
    th.handoff_package = prev_pkg
    return nil, save_err
  end
  return th, nil
end

---@param thread_id string
---@param draft string
---@return boolean, string|nil
function M.update_draft(thread_id, draft)
  local th = threads[thread_id]
  if not th then
    return false, "unknown thread: " .. tostring(thread_id)
  end
  local ws, ws_err = workspace.resolve(th.ws_id, { writable = true, allow_archived = true })
  if not ws then
    return false, ws_err
  end
  local prev = th.composer_draft
  th.composer_draft = draft
  local ok, err = thread_store.save_workspace_debounced(th.ws_id, threads_in_workspace(th.ws_id), {
    on_error = function(async_err, target_ws)
      event_emitter.emit({
        type = "persist_failed",
        thread_id = th.id,
        ws_id = target_ws.id,
        error = async_err,
      })
    end,
  })
  if not ok then
    th.composer_draft = prev
  end
  return ok, err
end

---@param thread_id string
---@param path_or_spec string|table
---@return { path: string, name: string, mime_type: string }|nil, string|nil
function M.attach_image(thread_id, path_or_spec)
  local th, _, err = require_writable_thread(thread_id)
  if not th then
    return nil, err
  end
  local prev = thread_attachments.clone_metadata_list(th.draft_attachments)
  th.draft_attachments = th.draft_attachments or {}
  local ws = workspace.get(th.ws_id)
  local meta, added, attach_err =
    thread_attachments.attach_draft(th.draft_attachments, path_or_spec, ws and ws.root or nil)
  if not meta then
    return nil, attach_err
  end
  if added then
    local ok_save, save_err = persist_workspace(th.ws_id)
    if not ok_save then
      th.draft_attachments = prev
      return nil, save_err
    end
    event_emitter.emit({ type = "attachments_changed", thread_id = th.id })
  end
  return meta, nil
end

---@param thread_id string
---@param index_or_path integer|string
---@return { path: string, name: string, mime_type: string }|nil, string|nil
function M.detach_image(thread_id, index_or_path)
  local th, _, err = require_writable_thread(thread_id)
  if not th then
    return nil, err
  end
  local prev = thread_attachments.clone_metadata_list(th.draft_attachments)
  local ws = workspace.get(th.ws_id)
  local removed, detach_err =
    thread_attachments.detach_draft(th.draft_attachments, index_or_path, ws and ws.root or nil)
  if not removed then
    return nil, detach_err
  end
  local ok_save, save_err = persist_workspace(th.ws_id)
  if not ok_save then
    th.draft_attachments = prev
    return nil, save_err
  end
  event_emitter.emit({ type = "attachments_changed", thread_id = th.id })
  return removed, nil
end

---@param thread_id string
---@return table[]|nil, string|nil
function M.clear_draft_attachments(thread_id)
  local th, _, err = require_writable_thread(thread_id)
  if not th then
    return nil, err
  end
  local prev = thread_attachments.clone_metadata_list(th.draft_attachments)
  if #prev > 0 then
    th.draft_attachments = {}
    local ok_save, save_err = persist_workspace(th.ws_id)
    if not ok_save then
      th.draft_attachments = prev
      return nil, save_err
    end
    event_emitter.emit({ type = "attachments_changed", thread_id = th.id })
  end
  return prev, nil
end

---@param thread_id string
---@return table[]
function M.draft_attachments(thread_id)
  local th = threads[thread_id]
  if not th then
    return {}
  end
  return thread_attachments.clone_metadata_list(th.draft_attachments)
end

---@param thread_id string
---@return table|nil, string|nil
function M.withdraw_head_queue_item(thread_id)
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  for _, lane in ipairs({ "steering", "follow_up" }) do
    for idx, item in ipairs(th.queue[lane] or {}) do
      if not thread_queue.is_historical(item) then
        return M.withdraw_queue_item(thread_id, lane, item.id or idx)
      end
    end
  end
  return nil, "queue empty"
end

---@param thread_id string
---@return integer
function M.user_queue_count(thread_id)
  local th = threads[thread_id]
  if not th then
    return 0
  end
  local count = 0
  for _, lane in ipairs({ "steering", "follow_up" }) do
    for _, item in ipairs(th.queue[lane] or {}) do
      if not thread_queue.is_historical(item) then
        count = count + 1
      end
    end
  end
  return count
end

---@param thread_id string
---@return table[]
function M.historical_queue(thread_id)
  local th = threads[thread_id]
  if not th then
    return {}
  end
  return thread_queue.historical_items(th)
end

---@param thread_id string
---@param index_or_id integer|string
---@return { text: string, refs: string[], attachments: table[] }|nil, string|nil
function M.copy_historical_queue_item(thread_id, index_or_id)
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  return thread_queue.copy_historical_item(th, index_or_id)
end

---@param thread_id string
---@param viewed boolean
---@return boolean, string|nil
function M.set_viewed(thread_id, viewed)
  local th = threads[thread_id]
  if not th then
    return false, "unknown thread: " .. tostring(thread_id)
  end
  local rt = runtime_for(th)
  if not viewed then
    rt.viewed = false
    return true, nil
  end
  if th.status == "unread" and thread_store.is_workspace_read_only(th.ws_id) then
    return false, "read_only"
  end
  rt.viewed = true
  if th.origin == "subagent" and th.session_file then
    thread_adopt.sync_transcript(th, adopt_hooks())
  end
  if th.status == "unread" then
    rt:set_status("idle")
  end
  return true, nil
end

---@param thread_id string
---@return table|nil
function M.get(thread_id)
  return threads[thread_id]
end

---@param ws_id? string
---@return table[]
function M.list(ws_id)
  if ws_id then
    return threads_in_workspace(ws_id)
  end
  local out = {}
  for _, id in ipairs(thread_order) do
    if threads[id] then
      table.insert(out, threads[id])
    end
  end
  return out
end

---@param ws_id string
---@param opts? table
---@return PidePiSubagentsDetection
function M.workspace_pi_subagents_status(ws_id, opts)
  local ws = workspace.get(ws_id)
  return thread_pi_subagents.workspace_status(
    ws and ws.root or nil,
    threads_in_workspace(ws_id),
    opts
  )
end

---@param thread_id string
---@param opts? table
---@return PidePiSubagentsDetection
function M.pi_subagents_status(thread_id, opts)
  local th = threads[thread_id]
  if not th then
    return { enabled = false, sources = {}, details = {} }
  end
  return M.workspace_pi_subagents_status(th.ws_id, opts)
end

---@param thread_id string
---@param key string|nil
---@return boolean
function M.has_dedupe_key(thread_id, key)
  local th = threads[thread_id]
  if not th then
    return false
  end
  return thread_queue.has_dedupe_key(th, key)
end

---@param fn fun(ev: table)
---@return fun() unsubscribe
function M.on_event(fn)
  return event_emitter.on(fn)
end

---@class PideDeliveryWatchCallbacks
---@field queued? boolean
---@field on_accepted? fun(ev: table)
---@field on_rejected? fun(ev: table)
---@field on_settled? fun(ev: table)

--- Watch an in-flight prompt/steer/follow_up delivery until accepted, rejected, or settled.
--- Queued deliveries stay subscribed across normal idle/unread transitions until ack or exit.
---@param thread_id string
---@param delivery_id string
---@param callbacks PideDeliveryWatchCallbacks
---@return fun() unsubscribe
function M.watch_delivery(thread_id, delivery_id, callbacks)
  if
    type(thread_id) ~= "string"
    or thread_id == ""
    or type(delivery_id) ~= "string"
    or delivery_id == ""
    or type(callbacks) ~= "table"
  then
    return function() end
  end
  local queued = callbacks.queued == true
  local unsub = nil
  local watcher = {
    thread_id = thread_id,
    on_settled = callbacks.on_settled,
  }
  local function cleanup()
    if unsub then
      local fn = unsub
      unsub = nil
      delivery_watchers[watcher] = nil
      pcall(fn)
    end
  end
  watcher.dispose = cleanup
  unsub = event_emitter.on(function(ev)
    if type(ev) ~= "table" or ev.thread_id ~= thread_id then
      return
    end
    if ev.type == "prompt_accepted" and ev.delivery_id == delivery_id then
      cleanup()
      if type(callbacks.on_accepted) == "function" then
        callbacks.on_accepted(ev)
      end
    elseif ev.type == "prompt_rejected" and ev.delivery_id == delivery_id then
      cleanup()
      if type(callbacks.on_rejected) == "function" then
        callbacks.on_rejected(ev)
      end
    elseif
      not queued
      and ev.type == "status_changed"
      and ev.status ~= "running"
      and ev.status ~= "needs_input"
    then
      cleanup()
      if type(callbacks.on_settled) == "function" then
        callbacks.on_settled(ev)
      end
    end
  end)
  delivery_watchers[watcher] = true
  return cleanup
end

---@param fn fun(th: table, turn_info: table)
---@return fun() unsubscribe
function M.on_turn_complete(fn)
  return turn_complete_emitter.on(fn)
end

---@param fn fun(th: table, comment_dispatches: table[])
---@return fun() unsubscribe
function M.on_comment_rollback(fn)
  return comment_rollback_emitter.on(fn)
end

local function handle_subagent_event(ev)
  if type(ev) ~= "table" then
    return
  end
  local run_id = util.non_empty(ev.run_id)
  if run_id and (ev.type == "run_status" or ev.type == "run_result") then
    local run = subagents.get(run_id)
    local exec_ws_id = util.non_empty(ev.execution_workspace_id)
      or util.non_empty(ev.ws_id)
      or (run and util.non_empty(run.execution_workspace_id))
    if exec_ws_id then
      thread_step_commit.note_workspace_actor(exec_ws_id, "subagent_run", run_id)
    end
  end
  if ev.type ~= "run_result" or not run_id then
    return
  end
  local parent_thread_id = util.non_empty(ev.parent_thread_id)
  if not parent_thread_id or not threads[parent_thread_id] then
    subagents.mark_orphaned(run_id)
    return
  end
  local run = subagents.get(run_id)
  local child_thread_id = util.non_empty(ev.child_thread_id)
    or util.non_empty(ev.thread_id)
    or (run and util.non_empty(run.child_thread_id))
    or (thread_run_binding.by_run(run_id))
  local status = util.non_empty(ev.status) or "completed"
  local summary = util.non_empty(ev.summary)
  local text = summary and string.format("status=%s\n%s", status, summary)
    or string.format("status=%s", status)
  M.enqueue_system(parent_thread_id, {
    kind = "run_result",
    text = text,
    source = {
      domain = "subagents",
      run_id = run_id,
      thread_id = child_thread_id,
    },
    evidence = type(ev.evidence) == "table" and ev.evidence or {},
    partial = ev.partial,
    dedupe_key = util.non_empty(ev.dedupe_key) or ("run_result:" .. run_id),
  })
end

local function handle_background_event(ev)
  if type(ev) ~= "table" then
    return
  end
  local task_id = util.non_empty(ev.task_id) or util.non_empty(ev.id)
  local parent_thread_id = util.non_empty(ev.thread_id)
  local task = task_id and background.get(task_id) or nil
  local ws_id = util.non_empty(ev.ws_id)
    or (task and util.non_empty(task.ws_id))
    or (parent_thread_id and threads[parent_thread_id] and threads[parent_thread_id].ws_id)
  if ws_id and task_id then
    thread_step_commit.note_workspace_actor(ws_id, "background_task", task_id)
  end
  if ev.type ~= "background_result" then
    return
  end
  if not parent_thread_id or not task_id or not threads[parent_thread_id] then
    return
  end
  local status = util.non_empty(ev.status) or "exited"
  local header = ev.exit_code ~= nil
      and string.format("status=%s exit_code=%s", status, tostring(ev.exit_code))
    or string.format("status=%s", status)
  local summary = util.non_empty(ev.summary)
  local text = summary and (header .. "\n" .. summary) or header
  local evidence = type(ev.evidence) == "table" and ev.evidence
    or (util.non_empty(ev.log_path) and { ev.log_path } or {})
  M.enqueue_system(parent_thread_id, {
    kind = "background_result",
    text = text,
    source = {
      domain = "background",
      task_id = task_id,
    },
    evidence = evidence,
    partial = nil,
    dedupe_key = util.non_empty(ev.dedupe_key) or ("background_result:" .. task_id),
  })
end

function M.enable()
  listener_disposables.dispose()
  listener_disposables.add({
    subagents.on_event(handle_subagent_event),
    background.on_event(handle_background_event),
  })
end

function M.reset()
  listener_disposables.dispose()
  clear_delivery_watchers(nil, nil)
  -- Flush pending debounced drafts and unregister close hooks before clearing memory.
  thread_store.flush_all()
  thread_store.reset()
  thread_restore.reset()
  thread_adopt.reset()
  thread_pi_subagents.reset()
  thread_run_binding.reset()
  thread_runtime.reset()
  thread_step_commit.reset()
  agent.stop_all({ grace_ms = 50, term_ms = 100 })
  thread_queue.reset()
  threads = {}
  thread_order = {}
  thread_seq = 0
  touched_workspaces = {}
  event_emitter.clear()
  turn_complete_emitter.clear()
  comment_rollback_emitter.clear()
  resume_resync_in_flight = {}
end

return M
