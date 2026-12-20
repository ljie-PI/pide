--- Native `"pide"` subagent provider backed by L0 Pi RPC sessions.
local agent = require("pide.transport_pi")
local autonomy = require("pide.subagents.autonomy")
local budget = require("pide.subagents.budget")
local config = require("pide.config")
local process = require("pide.process")
local registry = require("pide.subagents.registry")
local runs = require("pide.subagents.runs")
local util = require("pide.util")
local workspace = require("pide.workspace")
local workspace_select = require("pide.subagents.workspace_select")

local M = {}

local DEFAULT_TIMEOUT_MS = 5000
local DEFAULT_PROMPT_ACK_MS = 150
local DEFAULT_STOP_OPTS = { grace_ms = 50, term_ms = 100 }
local EXCLUDED_SUBAGENT_TOOLS = {
  "subagent*",
  "contact_supervisor",
  "structured_output",
  "bg_wait",
}
local STOP_TERMINAL_STATUSES = {
  cancelled = true,
  failed = true,
}

local handles = {}
local pending_stops = {}

local function normalize_string_list(list)
  local out = {}
  local seen = {}
  if type(list) ~= "table" then
    return out
  end
  for _, item in ipairs(list) do
    local trimmed = type(item) == "string" and vim.trim(item) or ""
    if trimmed ~= "" and not seen[trimmed] then
      seen[trimmed] = true
      table.insert(out, trimmed)
    end
  end
  return out
end

local function merge_unique(...)
  local out = {}
  local seen = {}
  for i = 1, select("#", ...) do
    local list = select(i, ...)
    for _, item in ipairs(normalize_string_list(list)) do
      if not seen[item] then
        seen[item] = true
        table.insert(out, item)
      end
    end
  end
  return out
end

local function merge_stop_opts(stop_opts)
  if type(stop_opts) ~= "table" then
    return DEFAULT_STOP_OPTS
  end
  return {
    grace_ms = stop_opts.grace_ms or DEFAULT_STOP_OPTS.grace_ms,
    term_ms = stop_opts.term_ms or DEFAULT_STOP_OPTS.term_ms,
    wait_ms = stop_opts.wait_ms,
  }
end

local function add_evidence(handle, item)
  if type(item) ~= "string" then
    return
  end
  local trimmed = vim.trim(item)
  if trimmed == "" or handle.evidence_seen[trimmed] then
    return
  end
  handle.evidence_seen[trimmed] = true
  table.insert(handle.evidence, trimmed)
end

local function extract_assistant_text(message, fallback_chunks)
  local parts = {}
  local content = type(message) == "table" and message.content or nil
  if type(content) == "string" then
    return content
  end
  if type(content) == "table" then
    for _, block in ipairs(content) do
      if type(block) == "table" and block.type == "text" and type(block.text) == "string" then
        table.insert(parts, block.text)
      end
    end
  end
  if #parts > 0 then
    return table.concat(parts, "\n")
  end
  return table.concat(fallback_chunks or {})
end

local function has_prompt_content(task_package)
  return util.non_empty(task_package.goal) ~= nil
    or util.non_empty(task_package.completion) ~= nil
    or util.non_empty(task_package.instructions) ~= nil
    or util.non_empty(task_package.comment_block) ~= nil
end

local function format_attachments(attachments)
  local lines = {}
  if type(attachments) ~= "table" then
    return lines
  end
  for _, item in ipairs(attachments) do
    if type(item) == "table" then
      local fields = {}
      local kind = util.non_empty(item.kind)
      local id = util.non_empty(item.id)
      local path = util.non_empty(item.path)
      local revision = util.non_empty(item.revision)
      local note = util.non_empty(item.note)
      if kind then
        table.insert(fields, "kind=" .. kind)
      end
      if id then
        table.insert(fields, "id=" .. id)
      end
      if path then
        table.insert(fields, "path=" .. path)
      end
      if revision then
        table.insert(fields, "revision=" .. revision)
      end
      if note then
        table.insert(fields, "note=" .. note)
      end
      if #fields > 0 then
        table.insert(lines, "- " .. table.concat(fields, " | "))
      end
    end
  end
  return lines
end

local function format_source_header(task_package)
  local ref = type(task_package.source_ref) == "table" and task_package.source_ref or nil
  local tid = (ref and util.non_empty(ref.thread_id))
    or util.non_empty(task_package.source_thread_id)
  if not tid then
    return nil
  end
  local fields = { "thread=" .. tid }
  if ref and util.non_empty(ref.title) then
    table.insert(fields, "title=" .. ref.title)
  end
  if ref and util.non_empty(ref.origin) then
    table.insert(fields, "origin=" .. ref.origin)
  end
  local branch = (ref and util.non_empty(ref.branch_leaf_id))
    or util.non_empty(task_package.source_branch_leaf_id)
  if branch then
    table.insert(fields, "branch=" .. branch)
  end
  local entry = (ref and util.non_empty(ref.entry_id))
    or util.non_empty(task_package.source_entry_id)
  if entry then
    table.insert(fields, "entry=" .. entry)
  end
  if ref and ref.is_merged then
    table.insert(fields, "merged=true")
    if util.non_empty(ref.strategy) then
      table.insert(fields, "strategy=" .. ref.strategy)
    end
    if type(ref.parent_ids) == "table" and #ref.parent_ids > 0 then
      table.insert(fields, "parents=" .. table.concat(ref.parent_ids, ","))
    end
  end
  return "Source: " .. table.concat(fields, " | ")
end

local function format_source_context(source_ref)
  if type(source_ref) ~= "table" then
    return nil
  end
  local lines = {}
  if source_ref.is_merged then
    if type(source_ref.lineage) == "table" and #source_ref.lineage > 0 then
      table.insert(lines, "Lineage:")
      for _, link in ipairs(source_ref.lineage) do
        if type(link) == "string" and vim.trim(link) ~= "" then
          table.insert(lines, "- " .. vim.trim(link))
        elseif type(link) == "table" then
          local parts = {}
          if util.non_empty(link.thread_id) then
            table.insert(parts, "thread=" .. link.thread_id)
          end
          if util.non_empty(link.title) then
            table.insert(parts, "title=" .. link.title)
          end
          if util.non_empty(link.workspace_name or link.ws_id) then
            table.insert(parts, "workspace=" .. (link.workspace_name or link.ws_id))
          end
          if util.non_empty(link.branch_leaf_id or link.entry_id) then
            table.insert(parts, "entry=" .. (link.branch_leaf_id or link.entry_id))
          end
          if util.non_empty(link.cutoff_entry_id) then
            table.insert(parts, "cutoff=" .. link.cutoff_entry_id)
          end
          if #parts > 0 then
            table.insert(lines, "- " .. table.concat(parts, " | "))
          end
        end
      end
    end
    if util.non_empty(source_ref.merge_summary) then
      table.insert(lines, "Merge Summary:\n" .. source_ref.merge_summary)
    end
    if
      type(source_ref.unresolved_conflicts) == "table" and #source_ref.unresolved_conflicts > 0
    then
      table.insert(lines, "Unresolved Conflicts:")
      for _, cf in ipairs(source_ref.unresolved_conflicts) do
        if type(cf) == "string" and vim.trim(cf) ~= "" then
          table.insert(lines, "- " .. vim.trim(cf))
        end
      end
    end
    if util.non_empty(source_ref.excerpt) then
      table.insert(lines, "Recent Messages:\n" .. source_ref.excerpt)
    end
    if #lines == 0 then
      return nil
    end
    return "Source Context (Merged Thread):\n" .. table.concat(lines, "\n")
  end

  if util.non_empty(source_ref.excerpt) then
    return "Source Context:\n" .. source_ref.excerpt
  end
  return nil
end

local function build_initial_prompt(task_package, isolation, resolution)
  if not has_prompt_content(task_package) then
    return nil, "task_package requires goal, completion, instructions, or comment_block"
  end

  local goal = util.non_empty(task_package.goal)
  local completion = util.non_empty(task_package.completion)
  local instructions = util.non_empty(task_package.instructions)
  local comment_block = util.non_empty(task_package.comment_block)

  local header = {}
  local role = util.non_empty(task_package.role) or "worker"
  table.insert(header, "Role: " .. role)
  if goal then
    table.insert(header, "Goal: " .. goal)
  end
  if completion then
    table.insert(header, "Completion: " .. completion)
  end
  local tools = normalize_string_list(task_package.tools or (isolation and isolation.tools))
  if #tools > 0 then
    table.insert(header, "Tools: " .. table.concat(tools, ", "))
  end
  local skills = normalize_string_list(task_package.skills)
  if #skills > 0 then
    table.insert(header, "Skills: " .. table.concat(skills, ", "))
  end
  local source_line = format_source_header(task_package)
  if source_line then
    table.insert(header, source_line)
  end
  local shared_notice = workspace_select.build_shared_file_notice(resolution)
  if shared_notice then
    table.insert(header, shared_notice)
  end

  local parts = { table.concat(header, "\n"), autonomy.build_policy_section() }
  if instructions then
    table.insert(parts, "Instructions:\n" .. instructions)
  end
  local source_context = format_source_context(task_package.source_ref)
  if source_context then
    table.insert(parts, source_context)
  end
  local attachment_lines = format_attachments(task_package.attachments)
  if #attachment_lines > 0 then
    table.insert(parts, "Attachments:\n" .. table.concat(attachment_lines, "\n"))
  end
  if comment_block then
    table.insert(parts, comment_block)
  end
  return table.concat(parts, "\n\n"), nil
end

local function build_isolation_opts(task_package, opts, settings)
  local extensions =
    normalize_string_list(opts.extensions or task_package.extensions or settings.extensions)
  local base_excluded = #extensions > 0 and EXCLUDED_SUBAGENT_TOOLS or nil
  local merged_excluded = merge_unique(base_excluded, settings.exclude_tools, opts.exclude_tools)
  local exclude_tools = #merged_excluded > 0 and merged_excluded or nil

  local tools = normalize_string_list(task_package.tools or opts.tools or settings.tools)
  return {
    no_extensions = true,
    extensions = #extensions > 0 and extensions or nil,
    exclude_tools = exclude_tools,
    tools = #tools > 0 and tools or nil,
  }
end

local function resolve_model_opts(task_package, opts)
  local model = util.non_empty(task_package.model) or util.non_empty(opts.model)
  local model_provider = util.non_empty(task_package.model_provider)
    or util.non_empty(opts.model_provider)
  if model then
    if model:find("/", 1, true) then
      return model, nil
    end
    return model, model_provider
  end
  local agent_cfg = config.get().agent
  return util.non_empty(agent_cfg.model), util.non_empty(agent_cfg.provider)
end

local function schedule_client_stop(client)
  if not client or not client:is_alive() then
    return
  end
  pending_stops[client] = true
  vim.schedule(function()
    pending_stops[client] = nil
    if client:is_alive() then
      pcall(client.stop, client, DEFAULT_STOP_OPTS)
    end
  end)
end

local function sync_pending_ui_head(run, handle)
  run.pending_ui_request = handle and handle.ui_queue and handle.ui_queue:head() or nil
  return run.pending_ui_request
end

local function prune_pending_ui(run, handle)
  local q = handle and handle.ui_queue or nil
  if not q or q:count() == 0 then
    run.pending_ui_request = nil
    return 0
  end
  local removed = q:prune(function(entry)
    return entry.client ~= handle.client or not handle.client or not handle.client:is_alive()
  end)

  local next_head = sync_pending_ui_head(run, handle)
  if #removed > 0 then
    run.updated_at = os.time()
    local remaining = q:count()
    for _, item in ipairs(removed) do
      registry.emit_event({
        type = "run_confirmation_resolved",
        run_id = run.run_id,
        request_id = item.entry.request_id,
        request_key = item.entry.key,
        client_id = item.entry.client_id,
        method = item.entry.method,
        reason = item.reason,
        remaining = remaining,
        next_request = next_head and vim.deepcopy(next_head) or nil,
      })
    end
  end
  return #removed
end

local function clear_pending_ui(run, handle, reason, opts)
  opts = opts or {}
  local q = handle and handle.ui_queue or nil
  if not q or q:count() == 0 then
    run.pending_ui_request = nil
    return
  end
  local removed = q:clear(reason, {
    cancel_remote = opts.cancel_remote,
    active_client = handle.client,
  })
  run.pending_ui_request = nil

  if opts.emit == false then
    return
  end
  for _, item in ipairs(removed) do
    registry.emit_event({
      type = "run_confirmation_resolved",
      run_id = run.run_id,
      request_id = item.entry.request_id,
      request_key = item.entry.key,
      client_id = item.entry.client_id,
      method = item.entry.method,
      reason = item.reason,
      terminal = opts.terminal == true or nil,
      remaining = 0,
      next_request = nil,
    })
  end
end

local function finalize_run(run, handle, status, reason, opts, before_emit)
  if handle.terminal then
    return
  end
  handle.terminal = true
  handles[run.run_id] = nil
  if handle.tracker then
    handle.tracker:mark_settled()
  end

  if handle.budget_monitor then
    handle.budget_monitor:dispose()
    handle.budget_monitor = nil
  end

  clear_pending_ui(run, handle, status, { cancel_remote = false, emit = true, terminal = true })

  if handle.unsub then
    local unsub = handle.unsub
    handle.unsub = nil
    pcall(unsub)
  end

  local ok_tr = registry.transition(run, status, {
    reason = reason,
    partial = opts and opts.partial or nil,
  })
  if not ok_tr then
    return
  end

  run.result = {
    summary = handle.last_assistant_text,
    evidence = vim.deepcopy(handle.evidence),
  }

  runs.persist_run(run)

  if before_emit then
    before_emit()
  end

  registry.emit_status(run, reason)
  registry.emit_result(run)
end

local function finalize_and_stop(run, handle, status, reason, stop_opts)
  finalize_run(run, handle, status, reason, nil, function()
    if handle.client and handle.client:is_alive() then
      pending_stops[handle.client] = nil
      pcall(handle.client.stop, handle.client, merge_stop_opts(stop_opts))
    end
  end)
end

local function finalize_abort_and_stop(run, handle, status, reason, opts)
  finalize_run(run, handle, status, reason, opts, function()
    if handle.client and handle.client:is_alive() then
      pending_stops[handle.client] = nil
      pcall(handle.client.abort, handle.client)
      pcall(handle.client.stop, handle.client, merge_stop_opts(opts and opts.stop_opts))
    end
  end)
end

local function finalize_deferred(run, handle, status, reason, opts)
  finalize_run(run, handle, status, reason, opts, function()
    if handle.rpc_in_flight == 0 then
      schedule_client_stop(handle.client)
    end
  end)
end

local function call_client_sync(handle, method, timeout_ms, ...)
  handle.rpc_in_flight = handle.rpc_in_flight + 1
  local ok, err = handle.client:call_sync(method, timeout_ms, ...)
  handle.rpc_in_flight = handle.rpc_in_flight - 1
  if
    handle.rpc_in_flight == 0
    and handle.terminal
    and handle.client
    and handle.client:is_alive()
  then
    schedule_client_stop(handle.client)
  end
  return ok, err
end

local function finalize_agent_end(run, handle)
  if handle.stop_requested then
    finalize_deferred(
      run,
      handle,
      handle.stop_status or "cancelled",
      handle.stop_reason or "stopped"
    )
  elseif handle.failed_error then
    finalize_deferred(run, handle, "failed", handle.failed_error)
  elseif handle.aborted then
    finalize_deferred(run, handle, "cancelled", "interrupted")
  else
    finalize_deferred(run, handle, "completed", nil)
  end
end

local function finalize_settled(run, handle)
  if handle.stop_requested or handle.failed_error or handle.aborted then
    finalize_agent_end(run, handle)
  elseif handle.budget_monitor and handle.budget_monitor:on_agent_end() then
    return
  else
    finalize_agent_end(run, handle)
  end
end

local function handle_extension_ui_request(run, handle, ev)
  local req_id = util.non_empty(ev.id)
  local client_id = handle.client and handle.client.id or "unknown"
  local req_key = req_id and agent.make_ui_request_key(client_id, "run", run.run_id, req_id) or nil
  local eval = autonomy.evaluate_request(ev)
  if eval.action == "notification" then
    registry.emit_event({
      type = "run_notification",
      run_id = run.run_id,
      method = ev.method,
      request = vim.deepcopy(ev),
      request_id = req_id,
      request_key = req_key,
      client_id = client_id,
    })
    return
  end

  if eval.action == "auto_respond" then
    if req_id and handle.client and handle.client:is_alive() then
      pcall(handle.client.extension_ui_response, handle.client, req_id, eval.reply, ev.method)
    end
    local decision = autonomy.build_decision_record(ev, eval)
    run.autonomous_decisions = run.autonomous_decisions or {}
    table.insert(run.autonomous_decisions, decision)
    run.updated_at = os.time()
    registry.emit_event({
      type = "run_autonomous_decision",
      run_id = run.run_id,
      decision = vim.deepcopy(decision),
    })
    return
  end

  if eval.action == "confirm_required" and req_id then
    prune_pending_ui(run, handle)
    local req_copy = vim.deepcopy(ev)
    req_copy.request_key = req_key
    local _, added = handle.ui_queue:enqueue({
      key = req_key,
      request_id = req_id,
      method = ev.method,
      client = handle.client,
      client_id = client_id,
      request = req_copy,
      timeout_ms = ev.timeout,
    })
    if not added then
      return
    end

    sync_pending_ui_head(run, handle)
    run.updated_at = os.time()
    registry.emit_event({
      type = "run_needs_confirmation",
      run_id = run.run_id,
      request = vim.deepcopy(req_copy),
      request_id = req_id,
      request_key = req_key,
      client_id = client_id,
      reason = eval.reason,
      risk_reason = eval.risk_reason,
      pending_count = handle.ui_queue:count(),
    })
  end
end

local function attach_client_events(run, handle, exec_root)
  local client = handle.client
  handle.unsub = client:subscribe({
    on_event = function(ev)
      if handle.terminal or handle.client ~= client or type(ev) ~= "table" then
        return
      end
      if ev.type == "agent_start" then
        handle.last_turn_error = false
      elseif ev.type == "message_start" then
        if type(ev.message) == "table" then
          if ev.message.role == "assistant" then
            handle.stream_text = {}
          elseif handle.budget_monitor then
            handle.budget_monitor:on_message(ev.message)
          end
        end
      elseif ev.type == "message_update" then
        local ame = ev.assistantMessageEvent
        if type(ame) == "table" and ame.type == "text_delta" and type(ame.delta) == "string" then
          table.insert(handle.stream_text, ame.delta)
        end
      elseif ev.type == "tool_execution_start" then
        if handle.budget_monitor and handle.budget_monitor:on_tool_execution_start() then
          return
        end
        if type(ev.args) == "table" then
          add_evidence(handle, ev.args.path)
        end
      elseif ev.type == "tool_execution_end" then
        if type(ev.result) == "table" then
          add_evidence(handle, ev.result.path)
        end
      elseif ev.type == "message_end" then
        if type(ev.message) == "table" then
          if ev.message.role == "assistant" then
            if ev.message.stopReason == "error" then
              handle.last_turn_error = true
            else
              handle.last_turn_error = false
              local text = extract_assistant_text(ev.message, handle.stream_text)
              if text ~= "" then
                handle.last_assistant_text = text
                for _, cite in ipairs(workspace.extract_citations(text, exec_root)) do
                  add_evidence(handle, cite.label or cite.path)
                end
              end
            end
          elseif handle.budget_monitor then
            handle.budget_monitor:on_message(ev.message)
          end
        end
      elseif ev.type == "turn_end" then
        if not handle.last_turn_error and handle.budget_monitor then
          handle.budget_monitor:on_turn_end()
        end
      elseif ev.type == "extension_ui_request" then
        handle_extension_ui_request(run, handle, ev)
        return
      end

      local obs = handle.tracker:observe(ev)
      if obs.settled then
        handle.aborted = obs.aborted == true
        handle.failed_error = obs.error
        finalize_settled(run, handle)
      end
    end,
    on_error = function(msg)
      if handle.terminal or handle.client ~= client then
        return
      end
      handle.last_transport_error = tostring(msg)
    end,
    on_exit = function(res)
      if handle.terminal or handle.client ~= client then
        return
      end
      if handle.stop_requested then
        finalize_run(
          run,
          handle,
          handle.stop_status or "cancelled",
          handle.stop_reason or "stopped"
        )
      else
        local reason = handle.failed_error
          or (handle.tracker and handle.tracker.pending_error)
          or handle.last_transport_error
          or string.format("agent exited (code=%s)", tostring(res and res.code))
        finalize_run(run, handle, "failed", reason)
      end
    end,
  })
end

local function resolve_active_handle(run_id)
  local run = registry.get(run_id)
  if not run then
    return nil, nil, "unknown run: " .. tostring(run_id)
  end
  if not registry.is_active_status(run.status) then
    return nil, nil, "run is not active"
  end
  local handle = handles[run.run_id]
  if not handle or not handle.client or not handle.client:is_alive() then
    if run.recovered_state == "detached_running" then
      return nil, nil, "run is detached; stdio RPC unavailable"
    end
    return nil, nil, "run process is not alive"
  end
  return run, handle, nil
end

---@param run_id string|nil
---@return boolean
function M.has_live_handle(run_id)
  local handle = handles[run_id]
  return handle ~= nil and handle.terminal ~= true
end

---@return table
function M.capabilities()
  return {
    provider = "pide",
    available = true,
    core = {
      spawn = true,
      status = true,
      stop = true,
      result = true,
      steer = true,
      capabilities = true,
      budget_limits = true,
      dedupe_key = true,
    },
    optional = {
      interrupt = true,
      resume = false,
      context_modes = { "fresh" },
      worktree = true,
      tool_whitelist = true,
      fan_out = true,
    },
  }
end

local function is_supported_context_mode(mode)
  local supported = M.capabilities().optional.context_modes or {}
  return vim.tbl_contains(supported, mode)
end

local function start_prepared(prepared, is_queued)
  local run = prepared.run
  if is_queued and run.status ~= "queued" then
    return nil, "run is no longer queued"
  end

  local function fail_startup(client_to_stop, err_msg)
    if client_to_stop then
      pcall(client_to_stop.stop, client_to_stop, DEFAULT_STOP_OPTS)
    end
    local reason = tostring(err_msg)
    if run.status == "queued" then
      registry.finalize_terminal(run, "failed", { reason = reason })
      runs.persist_run(run)
    end
    return nil, reason
  end

  local exec_ws = workspace.get(run.execution_workspace_id)
  if not exec_ws then
    return fail_startup(
      nil,
      "unknown execution workspace: " .. tostring(run.execution_workspace_id)
    )
  end
  if workspace.is_read_only(exec_ws) then
    return fail_startup(nil, "read_only")
  end

  -- D32 step 1: persist queued record to runs.json + source index before spawning.
  local ok_queued, queued_err = runs.persist_run(run)
  if not ok_queued then
    if is_queued and run.status == "queued" then
      registry.finalize_terminal(run, "failed", { reason = tostring(queued_err) })
    end
    return nil, queued_err
  end
  if not is_queued then
    registry.put(run)
  end

  local timeout_ms = prepared.timeout_ms
  -- Flat peer layout with thread sessions under `<ws>/.pide/sessions`.
  local session_dir = exec_ws.root .. "/.pide/sessions"

  -- D32 step 2: spawn client and persist process identity immediately.
  local client, spawn_err = agent.spawn({
    command = prepared.command,
    cwd = exec_ws.root,
    session_dir = session_dir,
    session_file = prepared.session_file,
    fork_session = prepared.fork_session,
    leave_policy = prepared.leave_policy,
    provider = prepared.model_provider,
    model = prepared.model,
    thinking = prepared.thinking,
    no_extensions = prepared.isolation.no_extensions,
    extensions = prepared.isolation.extensions,
    exclude_tools = prepared.isolation.exclude_tools,
    tools = prepared.isolation.tools,
  })
  if not client then
    return fail_startup(nil, spawn_err)
  end

  run.pid = client.pid
  run.pgid = client.pgid
  run.host = client.host or process.hostname()
  run.start_token = process.capture_start_token(client.pid)
  run.session_file = client.session_file or run.session_file
  run.updated_at = os.time()
  local ok_ident, ident_err = runs.persist_run(run)
  if not ok_ident then
    return fail_startup(client, ident_err)
  end

  local state, state_err = client:call_sync("get_state", timeout_ms)
  if not state then
    return fail_startup(client, state_err)
  end

  if is_queued and run.status ~= "queued" then
    pcall(client.stop, client, DEFAULT_STOP_OPTS)
    return nil, "run cancelled before start"
  end

  -- Capture usage baseline immediately after client readiness, before the initial prompt runs.
  local stats, stats_err = client:call_sync("get_session_stats", timeout_ms)
  if not stats then
    return fail_startup(client, "failed to capture baseline session stats: " .. tostring(stats_err))
  end

  if is_queued and run.status ~= "queued" then
    pcall(client.stop, client, DEFAULT_STOP_OPTS)
    return nil, "run cancelled before start"
  end

  run.budget.baseline = budget.capture_baseline(stats)
  run.session_file = state.sessionFile
    or client.session_file
    or stats.sessionFile
    or run.session_file
  run.updated_at = os.time()

  local handle
  handle = {
    run_id = run.run_id,
    client = client,
    unsub = nil,
    budget_monitor = nil,
    tracker = agent.new_settlement_tracker({ active = true }),
    ui_queue = agent.new_ui_request_queue({
      on_timeout = function()
        if not handle.terminal then
          prune_pending_ui(run, handle)
        end
      end,
    }),
    stream_text = {},
    last_assistant_text = nil,
    last_turn_error = false,
    evidence = {},
    evidence_seen = {},
    stop_requested = false,
    stop_status = nil,
    stop_reason = nil,
    aborted = false,
    failed_error = nil,
    last_transport_error = nil,
    prompt_state = "submitted",
    prompt_error = nil,
    rpc_in_flight = 0,
    terminal = false,
  }
  handle.budget_monitor = budget.new_monitor(run, {
    get_session_stats = function(cb)
      if handle.terminal or not handle.client or not handle.client:is_alive() then
        cb(false, nil)
        return
      end
      handle.client:get_session_stats(cb)
    end,
    steer = function(text, cb)
      if handle.terminal or not handle.client or not handle.client:is_alive() then
        cb(false, nil, "run process is not alive")
        return
      end
      handle.client:steer(text, cb)
    end,
    on_enter_summarizing = function(limit_name)
      if handle.terminal then
        return
      end
      local ok_tr = registry.transition(run, "budget_summarizing", { reason = limit_name })
      if ok_tr then
        runs.persist_run(run)
        registry.emit_status(run, limit_name)
      end
    end,
    on_exhausted = function(reason, abort_needed)
      if abort_needed then
        finalize_abort_and_stop(run, handle, "budget_exhausted", reason, { partial = true })
      else
        finalize_deferred(run, handle, "budget_exhausted", reason, { partial = true })
      end
    end,
    on_deferred_agent_end = function()
      if handle.terminal then
        return
      end
      finalize_agent_end(run, handle)
    end,
  })
  handles[run.run_id] = handle
  attach_client_events(run, handle, exec_ws.root)

  -- D32 step 3: persist running before prompt RPC so fast completions emit in order.
  registry.transition(run, "running")
  local ok_running, running_err = runs.persist_run(run)
  if not ok_running then
    finalize_and_stop(run, handle, "failed", tostring(running_err))
    return nil, running_err
  end
  handle.budget_monitor:start()
  registry.emit_status(run)

  local req_id, write_err = client:prompt(prepared.prompt_text, function(ok, data, rpc_err)
    if handle.terminal or handle.client ~= client then
      return
    end
    if not ok then
      handle.prompt_state = "rejected"
      handle.prompt_error = tostring(rpc_err or "prompt failed")
      finalize_and_stop(run, handle, "failed", handle.prompt_error)
      return
    end
    local disp = agent.prompt_disposition(data)
    if disp == "handled" then
      handle.prompt_state = "handled"
      handle.tracker:mark_settled()
      finalize_deferred(run, handle, "completed", nil)
      return
    end
    handle.prompt_state = "accepted"
    if disp == "started" or disp == "queued" then
      handle.tracker:mark_expects_agent_settled()
    end
  end)
  if not req_id then
    finalize_and_stop(run, handle, "failed", tostring(write_err))
    return nil, write_err
  end

  local ack_ms = math.min(timeout_ms, DEFAULT_PROMPT_ACK_MS)
  if ack_ms > 0 and handle.prompt_state == "submitted" then
    vim.wait(ack_ms, function()
      return handle.prompt_state ~= "submitted" or handle.terminal or handle.ui_queue:count() > 0
    end, 5)
  end
  if handle.prompt_state == "rejected" then
    return nil, handle.prompt_error
  end

  return run, nil
end

---@param task_package table
---@param opts? table
---@param ctx? table
---@return table|nil, (fun(is_queued?: boolean): table|nil, string|nil)|nil, string|nil
function M.prepare(task_package, opts, ctx)
  if type(task_package) ~= "table" then
    return nil, nil, "task_package must be a table"
  end
  opts = opts or {}
  ctx = ctx or {}
  local settings = ctx.settings or config.get().subagents

  if not has_prompt_content(task_package) then
    return nil, nil, "task_package requires goal, completion, instructions, or comment_block"
  end

  local context_mode = task_package.context_mode == nil and "fresh" or task_package.context_mode
  if type(context_mode) ~= "string" or not is_supported_context_mode(context_mode) then
    return nil, nil, "unsupported context_mode: " .. tostring(context_mode)
  end

  local budget_cfg, budget_err = budget.resolve(opts, settings)
  if not budget_cfg then
    return nil, nil, budget_err
  end

  local source_ws_check, src_err = workspace_select.resolve_source_workspace(opts)
  if not source_ws_check then
    return nil, nil, src_err
  end
  if workspace.is_read_only(source_ws_check) then
    return nil, nil, "read_only"
  end

  local ok_idx, idx_err = runs.check_source_index_writable(source_ws_check)
  if not ok_idx then
    return nil, nil, idx_err
  end

  local exec_ws, resolution, ws_err = workspace_select.resolve(task_package, opts)
  if not exec_ws then
    return nil, nil, ws_err
  end
  if workspace.is_read_only(exec_ws) then
    return nil, nil, "read_only"
  end

  local source_ws = workspace.get(resolution.source_workspace_id) or source_ws_check
  local isolation = build_isolation_opts(task_package, opts, settings)
  local prompt_text, prompt_err = build_initial_prompt(task_package, isolation, resolution)
  if not prompt_text then
    return nil, nil, prompt_err
  end
  local model, model_provider = resolve_model_opts(task_package, opts)
  local thinking = util.non_empty(task_package.thinking)
    or util.non_empty(opts.thinking)
    or util.non_empty(config.get().agent.thinking)
  local timeout_ms = opts.timeout_ms or DEFAULT_TIMEOUT_MS

  local now = os.time()
  local run = {
    run_id = util.non_empty(opts.run_id) or ("run-" .. util.unique_token()),
    provider = "pide",
    role = util.non_empty(task_package.role) or "worker",
    status = "queued",
    partial = nil,
    reason = nil,
    recovered_state = nil,
    read_only = nil,
    parent_thread_id = opts.parent_thread_id,
    child_thread_id = nil,
    source_workspace_id = resolution.source_workspace_id,
    source_workspace_root = source_ws.id ~= exec_ws.id and util.normalize_path(source_ws.root)
      or nil,
    execution_workspace_id = exec_ws.id,
    execution_workspace_root = util.normalize_path(exec_ws.root),
    workspace_resolution = workspace_select.snapshot(resolution),
    depth = tonumber(ctx.depth) or tonumber(opts.depth) or 1,
    parent_run_id = ctx.parent_run_id or opts.parent_run_id,
    session_file = opts.session_file,
    pid = nil,
    pgid = nil,
    host = process.hostname(),
    start_token = nil,
    budget = budget_cfg,
    dedupe_key = task_package.dedupe_key or opts.dedupe_key,
    autonomous_decisions = {},
    pending_ui_request = nil,
    result = nil,
    created_at = now,
    updated_at = now,
    ended_at = nil,
  }
  if ctx.fallback_notice then
    run.fallback_notice = ctx.fallback_notice
    run.requested_provider = ctx.requested_provider
  end

  local prepared = {
    run = run,
    prompt_text = prompt_text,
    command = opts.command or config.get().agent.command,
    session_file = opts.session_file,
    fork_session = opts.fork_session,
    leave_policy = opts.leave_policy or "detach",
    model = model,
    model_provider = model_provider,
    thinking = thinking,
    isolation = isolation,
    timeout_ms = timeout_ms,
  }

  return run, function(is_queued)
    return start_prepared(prepared, is_queued == true)
  end, nil
end

---@param task_package table
---@param opts? table
---@param ctx? table
---@return table|nil, string|nil
function M.spawn(task_package, opts, ctx)
  local run, start_fn, prep_err = M.prepare(task_package, opts, ctx)
  if not run then
    return nil, prep_err
  end
  return start_fn(false)
end

---@param run_id string|nil
---@return string|nil
function M.status(run_id)
  local run = registry.get(run_id)
  return run and run.status or nil
end

---@param run_id string|nil
---@param text string|nil
---@return boolean, string|nil
function M.steer(run_id, text)
  if type(text) ~= "string" or vim.trim(text) == "" then
    return false, "steer text must be a non-empty string"
  end
  local run, handle, err = resolve_active_handle(run_id)
  if not handle then
    return false, err
  end
  if run.status == "budget_summarizing" then
    return false, "run is summarizing due to budget limit"
  end
  local ok, rpc_err = call_client_sync(handle, "steer", DEFAULT_TIMEOUT_MS, text)
  if not ok then
    return false, rpc_err
  end
  return true, nil
end

---@param run_id string|nil
---@return table|nil
function M.pending_ui_request(run_id)
  local run = registry.get(run_id)
  if not run then
    return nil
  end
  local handle = handles[run.run_id]
  if handle and not handle.terminal then
    prune_pending_ui(run, handle)
  end
  return run.pending_ui_request
end

---@param run_id string|nil
---@param reply { value?: string, confirmed?: boolean, cancelled?: boolean }
---@param request_key? string|table
---@return boolean, string|nil
function M.respond_ui(run_id, reply, request_key)
  local run, handle, err = resolve_active_handle(run_id)
  if not handle then
    return false, err
  end
  prune_pending_ui(run, handle)

  local entry, find_err = handle.ui_queue:lookup(request_key, handle.client)
  if not entry then
    return false, find_err
  end

  if entry.client ~= handle.client or not handle.client or not handle.client:is_alive() then
    prune_pending_ui(run, handle)
    return false, "run process is not alive"
  end

  if handle.ui_queue:is_entry_expired(entry) then
    prune_pending_ui(run, handle)
    return false, "ui request expired: " .. entry.key
  end

  local valid, val_err = agent.validate_ui_reply(reply, entry.method)
  if not valid then
    return false, val_err
  end

  local ok, send_err = handle.client:extension_ui_response(entry.request_id, reply, entry.method)
  if not ok then
    return false, send_err
  end

  handle.ui_queue:mark_resolved(entry)
  local next_head = sync_pending_ui_head(run, handle)
  run.updated_at = os.time()
  registry.emit_event({
    type = "run_confirmation_resolved",
    run_id = run.run_id,
    request_id = entry.request_id,
    request_key = entry.key,
    client_id = entry.client_id,
    method = entry.method,
    reply = vim.deepcopy(reply),
    reason = "responded",
    remaining = handle.ui_queue:count(),
    next_request = next_head and vim.deepcopy(next_head) or nil,
  })
  return true, nil
end

---@param run_id string|nil
---@return boolean, string|nil
function M.interrupt(run_id)
  local run, handle, err = resolve_active_handle(run_id)
  if not handle then
    return false, err
  end
  handle.rpc_in_flight = handle.rpc_in_flight + 1
  local done = false
  local out_ok, out_err = false, "rpc timeout"
  handle.client:abort(function(ok, _, rpc_err)
    out_ok = ok
    out_err = rpc_err
    done = true
  end)
  clear_pending_ui(run, handle, "interrupted", { cancel_remote = true })
  vim.wait(DEFAULT_TIMEOUT_MS, function()
    return done
  end, 10)
  handle.rpc_in_flight = handle.rpc_in_flight - 1
  if
    handle.rpc_in_flight == 0
    and handle.terminal
    and handle.client
    and handle.client:is_alive()
  then
    schedule_client_stop(handle.client)
  end
  if not done or not out_ok then
    return false, out_err or "rpc timeout"
  end
  return true, nil
end

---@param run_id string|nil
---@param opts? table
---@return boolean, string|nil
function M.stop(run_id, opts)
  opts = opts or {}
  local target_status = opts.status == nil and "cancelled" or opts.status
  if not STOP_TERMINAL_STATUSES[target_status] then
    return false, "invalid stop status: " .. tostring(opts.status)
  end
  local run = registry.get(run_id)
  if not run then
    return false, "unknown run: " .. tostring(run_id)
  end
  if not registry.is_active_status(run.status) then
    return false, "run is not active"
  end
  local handle = handles[run.run_id]
  if not handle then
    return runs.stop_detached(run, vim.tbl_extend("force", {}, opts, { status = target_status }))
  end
  handle.stop_requested = true
  handle.stop_status = target_status
  handle.stop_reason = opts.reason or "stopped"
  finalize_and_stop(run, handle, target_status, handle.stop_reason, opts)
  return true, nil
end

---@param run_id string|nil
---@return table|nil
function M.result(run_id)
  local run = registry.get(run_id)
  if not run or not run.result then
    return nil
  end
  return {
    summary = run.result.summary,
    evidence = vim.deepcopy(run.result.evidence or {}),
    partial = run.partial,
  }
end

function M.reset()
  for _, handle in pairs(handles) do
    if handle.ui_queue then
      handle.ui_queue:dispose()
    end
    if handle.budget_monitor then
      handle.budget_monitor:dispose()
      handle.budget_monitor = nil
    end
    if handle.unsub then
      pcall(handle.unsub)
    end
    if handle.client and handle.client:is_alive() then
      pcall(handle.client.stop, handle.client, DEFAULT_STOP_OPTS)
    end
  end
  handles = {}
  budget.reset()

  local to_stop = {}
  for client in pairs(pending_stops) do
    table.insert(to_stop, client)
  end
  pending_stops = {}
  for _, client in ipairs(to_stop) do
    if client:is_alive() then
      pcall(client.stop, client, DEFAULT_STOP_OPTS)
    end
  end
end

return M
