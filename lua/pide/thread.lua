--- Thread domain model, Pi RPC lifecycle, queue rollback, and restart recovery (ADR-0001/0002).
local agent = require("pide.agent")
local buffer_guard = require("pide.buffer_guard")
local pide = require("pide")
local process = require("pide.process")
local workspace = require("pide.workspace")

local M = {}

local THREADS_FILE = "threads.json"
local INTERACTIVE_UI_METHODS = {
  confirm = true,
  select = true,
  input = true,
  editor = true,
}

local threads = {}
local thread_order = {}
local runtimes = {}
local thread_seq = 0
local queue_seq = 0
local running_count = 0
local event_listeners = {}
local turn_complete_listeners = {}
local comment_rollback_listeners = {}
local wired_stores = {}
local provider_wired = false

local function adjust_busy(delta)
  running_count = math.max(0, running_count + delta)
  if vim.fn.exists("+busy") == 1 then
    vim.o.busy = math.max(0, vim.o.busy + delta)
  end
end

local function emit_event(ev)
  for _, fn in ipairs(event_listeners) do
    pcall(fn, ev)
  end
end

local function emit_turn_complete(th, turn_info)
  for _, fn in ipairs(turn_complete_listeners) do
    pcall(fn, th, turn_info)
  end
end

local function make_entry_key(session_file, entry_id)
  return string.format("%s\0%s", session_file or "", tostring(entry_id))
end

local function extract_content_text(content)
  if type(content) == "string" then
    return content
  end
  if type(content) ~= "table" then
    return ""
  end
  local parts = {}
  for _, block in ipairs(content) do
    if type(block) == "table" then
      if block.type == "text" and type(block.text) == "string" then
        table.insert(parts, block.text)
      elseif type(block.text) == "string" then
        table.insert(parts, block.text)
      end
    elseif type(block) == "string" then
      table.insert(parts, block)
    end
  end
  return table.concat(parts, "\n")
end

local function runtime_for(thread_id)
  local rt = runtimes[thread_id]
  if not rt then
    rt = {
      client = nil,
      seen_entries = {},
      stream_text = "",
      stream_thinking = "",
      active_turn = nil,
      abort_settled = true,
    }
    runtimes[thread_id] = rt
  end
  return rt
end

local function serialize_thread(th)
  local rt = runtimes[th.id]
  local proc_meta = nil
  if rt and rt.client and rt.client:is_alive() then
    proc_meta = rt.client:process_meta()
  end
  return {
    id = th.id,
    ws_id = th.ws_id,
    project_id = th.project_id,
    title = th.title,
    status = th.status,
    parent_id = th.parent_id,
    parent_ids = th.parent_ids,
    fork_entry_id = th.fork_entry_id,
    entry_lineage = th.entry_lineage,
    origin = th.origin,
    provider = th.provider,
    model = th.model,
    thinking = th.thinking,
    messages = th.messages,
    queue = th.queue,
    composer_draft = th.composer_draft,
    composer_refs = th.composer_refs,
    plan = th.plan,
    backend_session_id = th.backend_session_id,
    session_file = th.session_file,
    leaf_entry_id = th.leaf_entry_id,
    running_process = proc_meta,
  }
end

local function persist_workspace(ws_id, sync)
  local ws = workspace.get(ws_id)
  if not ws or not ws.store or ws.store.read_only or ws.store.closed then
    return
  end
  local payload = { threads = {} }
  for _, id in ipairs(thread_order) do
    local th = threads[id]
    if th and th.ws_id == ws_id then
      table.insert(payload.threads, serialize_thread(th))
    end
  end
  if sync == false then
    ws.store:write_json_debounced(THREADS_FILE, payload, 50)
  else
    ws.store:write_json(THREADS_FILE, payload, { sync = true })
  end
end

local function wire_workspace_hooks(ws)
  if not provider_wired then
    provider_wired = true
    workspace.set_thread_status_provider(function(ws_id)
      local out = {}
      for _, id in ipairs(thread_order) do
        local th = threads[id]
        if
          th
          and th.ws_id == ws_id
          and (th.status == "running" or th.status == "needs_input" or th.status == "unread")
        then
          table.insert(out, { id = th.id, title = th.title, status = th.status })
        end
      end
      return out
    end)
  end

  if ws and ws.store and not wired_stores[ws.store] then
    wired_stores[ws.store] = true
    local ws_id = ws.id
    ws.store:on_before_close(function()
      persist_workspace(ws_id, true)
    end)
  end
end

local function set_status(th, next_status)
  local prev = th.status
  if prev == next_status then
    return
  end
  th.status = next_status
  if prev ~= "running" and next_status == "running" then
    adjust_busy(1)
  elseif prev == "running" and next_status ~= "running" then
    adjust_busy(-1)
  end
  emit_event({
    type = "status_changed",
    thread_id = th.id,
    old_status = prev,
    status = next_status,
  })
  pcall(vim.api.nvim_exec_autocmds, "User", {
    pattern = "PideThreadStatus",
    data = { thread_id = th.id, old_status = prev, status = next_status },
  })
  persist_workspace(th.ws_id, true)
end

local function append_message_dedup(th, msg, session_file, entry_id)
  local rt = runtime_for(th.id)
  if entry_id then
    local key = make_entry_key(session_file or th.session_file, entry_id)
    if rt.seen_entries[key] then
      return false
    end
    rt.seen_entries[key] = true
    msg.entry_id = entry_id
    msg.session_file = session_file or th.session_file
  end
  table.insert(th.messages, msg)
  return true
end

local function apply_reconciled_entries(th, entries, leaf_id)
  local added = 0
  for _, entry in ipairs(entries or {}) do
    if type(entry) == "table" and entry.type == "message" and type(entry.message) == "table" then
      local role = entry.message.role
      if role == "user" or role == "assistant" or role == "bashExecution" then
        local text = extract_content_text(entry.message.content)
        local ok_add = append_message_dedup(th, {
          role = role,
          text = text,
          ts = entry.timestamp,
          usage = entry.message.usage,
        }, th.session_file, entry.id)
        if ok_add then
          added = added + 1
        end
      end
    end
  end
  if leaf_id then
    th.leaf_entry_id = leaf_id
  elseif entries and #entries > 0 and entries[#entries].id then
    th.leaf_entry_id = entries[#entries].id
  end
  return added
end

local function pop_matching_queued_user_msg(th, text)
  for _, lane in ipairs({ "steering", "follow_up" }) do
    local list = th.queue[lane]
    if #list > 0 and list[1].text == text then
      local popped = table.remove(list, 1)
      persist_workspace(th.ws_id, true)
      return popped
    end
  end
  return nil
end

local function refresh_workspace_files(th, rel_path)
  local ws = workspace.get(th.ws_id)
  if not ws then
    return
  end
  if type(rel_path) == "string" and rel_path ~= "" then
    local target = vim.startswith(rel_path, "/") and rel_path or (ws.root .. "/" .. rel_path)
    buffer_guard.refresh_external_changes({ target })
  else
    buffer_guard.refresh_external_changes(ws.root)
  end
end

local function handle_agent_event(th, ev)
  local rt = runtime_for(th.id)
  local ev_type = ev.type

  if ev_type == "agent_start" then
    rt.stream_text = ""
    rt.stream_thinking = ""
    if th.status ~= "running" then
      set_status(th, "running")
    end
    emit_event({ type = "agent_start", thread_id = th.id })
  elseif ev_type == "message_update" and type(ev.assistantMessageEvent) == "table" then
    local sub = ev.assistantMessageEvent
    if sub.type == "text_delta" and type(sub.delta) == "string" then
      rt.stream_text = rt.stream_text .. sub.delta
      emit_event({ type = "text_delta", thread_id = th.id, delta = sub.delta })
      persist_workspace(th.ws_id, false)
    elseif sub.type == "thinking_delta" and type(sub.delta) == "string" then
      rt.stream_thinking = rt.stream_thinking .. sub.delta
      emit_event({ type = "thinking_delta", thread_id = th.id, delta = sub.delta })
    end
  elseif ev_type == "message_end" and type(ev.message) == "table" then
    local role = ev.message.role
    local text = extract_content_text(ev.message.content)
    if role == "user" then
      local consumed = pop_matching_queued_user_msg(th, text)
      if consumed then
        rt.active_turn = {
          comment_ids = consumed.comment_ids,
          comment_dispatches = consumed.comment_dispatches,
        }
      end
      append_message_dedup(th, { role = "user", text = text }, th.session_file, ev.entryId)
    elseif role == "assistant" then
      local final_text = text ~= "" and text or rt.stream_text
      append_message_dedup(th, {
        role = "assistant",
        text = final_text,
        thinking = rt.stream_thinking ~= "" and rt.stream_thinking or nil,
        usage = ev.message.usage,
      }, th.session_file, ev.entryId)
      if ev.entryId then
        th.leaf_entry_id = ev.entryId
      end
      local turn_meta = rt.active_turn or {}
      rt.active_turn = nil
      rt.stream_text = ""
      rt.stream_thinking = ""
      emit_event({
        type = "message_end",
        thread_id = th.id,
        role = "assistant",
        text = final_text,
        usage = ev.message.usage,
        entry_id = ev.entryId,
      })
      emit_turn_complete(th, {
        text = final_text,
        entry_id = ev.entryId,
        usage = ev.message.usage,
        comment_ids = turn_meta.comment_ids,
        comment_dispatches = turn_meta.comment_dispatches,
      })
      persist_workspace(th.ws_id, true)
    end
  elseif ev_type == "tool_execution_start" then
    emit_event({
      type = "tool_execution_start",
      thread_id = th.id,
      tool_name = ev.toolName,
      args = ev.args,
    })
  elseif ev_type == "tool_execution_end" then
    local path = type(ev.result) == "table" and ev.result.path or nil
    refresh_workspace_files(th, path)
    emit_event({
      type = "tool_execution_end",
      thread_id = th.id,
      tool_name = ev.toolName,
      result = ev.result,
      is_error = ev.isError == true,
    })
  elseif ev_type == "extension_ui_request" and INTERACTIVE_UI_METHODS[ev.method] then
    th.pending_ui_request = ev
    set_status(th, "needs_input")
    emit_event({ type = "needs_input", thread_id = th.id, request = ev })
  elseif ev_type == "aborted" then
    th.pending_ui_request = nil
    rt.abort_settled = true
    emit_event({ type = "aborted", thread_id = th.id })
  elseif ev_type == "agent_end" then
    th.pending_ui_request = nil
    rt.abort_settled = true
    if th.status == "running" then
      set_status(th, "idle")
    end
    emit_event({ type = "agent_end", thread_id = th.id })
  elseif ev_type == "error" then
    th.pending_ui_request = nil
    set_status(th, "failed")
    emit_event({ type = "error", thread_id = th.id, error = ev.error or ev.message })
  end
end

local function sync_state_fields(th, state)
  if type(state) ~= "table" then
    return
  end
  if state.sessionId then
    th.backend_session_id = state.sessionId
  end
  if state.sessionFile then
    th.session_file = state.sessionFile
  end
  if type(state.model) == "table" then
    if state.model.id then
      th.model = state.model.id
    end
    if state.model.provider then
      th.provider = state.model.provider
    end
  end
  if type(state.thinkingLevel) == "string" then
    th.thinking = state.thinkingLevel
  end
end

local function ensure_client(th, opts)
  opts = opts or {}
  local rt = runtime_for(th.id)
  if rt.client and rt.client:is_alive() then
    return rt.client, nil
  end

  local ws = workspace.get(th.ws_id)
  if not ws then
    return nil, "unknown workspace: " .. tostring(th.ws_id)
  end

  local client, err
  client, err = agent.spawn({
    command = opts.command or pide.config.agent.command,
    cwd = ws.root,
    session_dir = ws.root .. "/.pide/sessions",
    session_file = th.session_file,
    provider = th.provider,
    model = th.model,
    thinking = th.thinking,
    on_event = function(ev)
      handle_agent_event(th, ev)
    end,
    on_error = function(msg)
      emit_event({ type = "transport_error", thread_id = th.id, message = msg })
    end,
    on_exit = function(res)
      if rt.client == client then
        rt.client = nil
      end
      if th.status == "running" then
        set_status(th, res.code == 0 and "interrupted" or "failed")
      end
    end,
  })
  if not client then
    return nil, err
  end

  rt.client = client
  local state, st_err = client:get_state_sync(opts.timeout_ms or 5000)
  if not state then
    client:stop()
    rt.client = nil
    return nil, st_err
  end
  sync_state_fields(th, state)
  persist_workspace(th.ws_id, true)
  return client, nil
end

local function normalize_input(input)
  if type(input) == "string" then
    return {
      text = input,
      refs = {},
      comment_ids = {},
      comment_dispatches = {},
      dedupe_key = nil,
    }
  end
  return {
    text = input.text or "",
    refs = vim.deepcopy(input.refs or {}),
    comment_ids = vim.deepcopy(input.comment_ids or {}),
    comment_dispatches = vim.deepcopy(input.comment_dispatches or {}),
    dedupe_key = input.dedupe_key,
  }
end

local function has_dedupe_key(th, key)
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

local function merge_refs_dedup(existing, additions)
  local seen = {}
  local out = {}
  for _, r in ipairs(existing or {}) do
    if not seen[r] then
      seen[r] = true
      table.insert(out, r)
    end
  end
  for _, r in ipairs(additions or {}) do
    if not seen[r] then
      seen[r] = true
      table.insert(out, r)
    end
  end
  return out
end

--- Unified 4-path rollback pipeline shared by withdraw, stop, interrupt, and compact.
--- Strictly preserves `thread.queue.system`.
---@param th table
---@param items table[]
---@return { count: integer, comment_ids: string[], comment_dispatches: table[] }
function M.rollback_queued_items(th, items)
  if not items or #items == 0 then
    return { count = 0, comment_ids = {}, comment_dispatches = {} }
  end

  local draft_parts = {}
  if th.composer_draft and th.composer_draft ~= "" then
    table.insert(draft_parts, th.composer_draft)
  end

  local all_refs = {}
  local all_comment_ids = {}
  local all_dispatches = {}

  for _, item in ipairs(items) do
    if item.text and item.text ~= "" then
      table.insert(draft_parts, item.text)
    end
    for _, r in ipairs(item.refs or {}) do
      table.insert(all_refs, r)
    end
    local dispatches = item.comment_dispatches
    if type(dispatches) ~= "table" or #dispatches == 0 then
      dispatches = {}
      for _, cid in ipairs(item.comment_ids or {}) do
        table.insert(dispatches, { id = cid, is_follow_up = false, text = "" })
      end
    end
    for _, d in ipairs(dispatches) do
      table.insert(all_comment_ids, d.id)
      table.insert(all_dispatches, d)
    end
  end

  th.composer_draft = table.concat(draft_parts, "\n")
  th.composer_refs = merge_refs_dedup(th.composer_refs, all_refs)

  if #all_dispatches > 0 then
    for _, hook in ipairs(comment_rollback_listeners) do
      pcall(hook, th, all_dispatches)
    end
  end

  persist_workspace(th.ws_id, true)
  return {
    count = #items,
    comment_ids = all_comment_ids,
    comment_dispatches = all_dispatches,
  }
end

local function drain_user_queues(th)
  local drained = {}
  for _, item in ipairs(th.queue.steering) do
    table.insert(drained, item)
  end
  for _, item in ipairs(th.queue.follow_up) do
    table.insert(drained, item)
  end
  th.queue.steering = {}
  th.queue.follow_up = {}
  -- `th.queue.system` is intentionally untouched.
  return drained
end

local function resync_pi_queues(th, client)
  if not client or not client:is_alive() then
    return
  end
  client:clear_queue_sync(1000)
  for _, item in ipairs(th.queue.steering) do
    client:steer(item.text)
  end
  for _, item in ipairs(th.queue.follow_up) do
    client:follow_up(item.text)
  end
end

local function clear_and_abort_client(th, rt)
  local client = rt.client
  if not client or not client:is_alive() then
    return
  end
  local was_running = th.status == "running"
  client:clear_queue_sync(1000)
  rt.abort_settled = not was_running
  client:abort_sync(1000)
  if was_running then
    -- Wait for the aborted turn's trailing event so a following prompt cannot race it.
    vim.wait(500, function()
      return rt.abort_settled
    end, 10)
  end
end

---@param opts? table
---@return table|nil, string|nil
function M.create(opts)
  opts = opts or {}
  local ws = opts.ws_id and workspace.get(opts.ws_id) or workspace.current()
  if not ws then
    return nil, "no active workspace available"
  end

  wire_workspace_hooks(ws)

  thread_seq = thread_seq + 1
  local id = opts.id or ("t" .. tostring(thread_seq))
  local th = {
    id = id,
    ws_id = ws.id,
    project_id = ws.project_id,
    title = opts.title or ("Thread #" .. tostring(thread_seq)),
    status = "idle",
    parent_id = opts.parent_id,
    parent_ids = opts.parent_ids,
    fork_entry_id = opts.fork_entry_id,
    entry_lineage = opts.entry_lineage or {},
    origin = opts.origin or "new",
    provider = opts.provider or pide.config.agent.provider,
    model = opts.model or pide.config.agent.model,
    thinking = opts.thinking or pide.config.agent.thinking,
    messages = opts.messages and vim.deepcopy(opts.messages) or {},
    queue = {
      steering = {},
      follow_up = {},
      system = {},
    },
    composer_draft = opts.composer_draft or "",
    composer_refs = opts.composer_refs and vim.deepcopy(opts.composer_refs) or {},
    plan = opts.plan,
    backend_session_id = opts.backend_session_id,
    session_file = opts.session_file,
    leaf_entry_id = opts.leaf_entry_id,
    pending_ui_request = nil,
    tbuf = nil,
    cbuf = nil,
  }

  threads[id] = th
  table.insert(thread_order, id)
  runtime_for(id)
  persist_workspace(ws.id, true)
  return th, nil
end

---@param thread_id string
---@param input string|table
---@param opts? { steer?: boolean, mode?: "follow_up"|"steer" }
---@return table|nil, string|nil
function M.send(thread_id, input, opts)
  opts = opts or {}
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end

  local payload = normalize_input(input)
  if vim.trim(payload.text) == "" then
    return nil, "empty prompt"
  end
  if has_dedupe_key(th, payload.dedupe_key) then
    return nil, "duplicate_queue_item"
  end

  local rt = runtime_for(th.id)

  -- Sending while waiting on an interactive UI request cancels the pending prompt first.
  if th.status == "needs_input" then
    th.pending_ui_request = nil
    clear_and_abort_client(th, rt)
    set_status(th, "idle")
  end

  if th.status == "running" then
    local lane = (opts.steer or opts.mode == "steer") and "steering" or "follow_up"
    queue_seq = queue_seq + 1
    local item = {
      id = "q" .. tostring(queue_seq),
      lane = lane,
      text = payload.text,
      refs = payload.refs,
      comment_ids = payload.comment_ids,
      comment_dispatches = payload.comment_dispatches,
      dedupe_key = payload.dedupe_key,
    }
    table.insert(th.queue[lane], item)
    if rt.client and rt.client:is_alive() then
      if lane == "steering" then
        rt.client:steer(item.text)
      else
        rt.client:follow_up(item.text)
      end
    end
    persist_workspace(th.ws_id, true)
    return { queued = true, lane = lane, item = item }, nil
  end

  -- Idle/unread/interrupted/failed: always use `prompt`, never idle `steer`/`follow_up` (ADR-0001).
  local client, err = ensure_client(th)
  if not client then
    set_status(th, "failed")
    return nil, err
  end

  rt.active_turn = {
    comment_ids = payload.comment_ids,
    comment_dispatches = payload.comment_dispatches,
  }
  set_status(th, "running")

  local ok_p, p_err = client:prompt_sync(payload.text, 5000)
  if not ok_p then
    rt.active_turn = nil
    set_status(th, "failed")
    return nil, p_err
  end
  return { queued = false, immediate = true }, nil
end

---@param thread_id string
---@param lane "steering"|"follow_up"
---@param index_or_id integer|string
---@return table|nil, string|nil
function M.withdraw_queue_item(thread_id, lane, index_or_id)
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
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

  local removed = table.remove(list, idx)
  local rt = runtime_for(th.id)
  if th.status == "running" and rt.client and rt.client:is_alive() then
    resync_pi_queues(th, rt.client)
  end
  return M.rollback_queued_items(th, { removed }), nil
end

---@param thread_id string
---@return table|nil, string|nil
function M.stop(thread_id)
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  local rt = runtime_for(th.id)
  th.pending_ui_request = nil
  clear_and_abort_client(th, rt)
  local drained = drain_user_queues(th)
  local rolled = M.rollback_queued_items(th, drained)
  set_status(th, "idle")
  return rolled, nil
end

---@param thread_id string
---@param new_input string|table
---@return table|nil, string|nil
function M.interrupt(thread_id, new_input)
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  local rt = runtime_for(th.id)
  th.pending_ui_request = nil
  -- Pi has no native interrupt; drain queues, abort active run, then re-prompt (ADR-0001).
  clear_and_abort_client(th, rt)
  local drained = drain_user_queues(th)
  local rolled = M.rollback_queued_items(th, drained)
  set_status(th, "idle")
  local sent, send_err = M.send(thread_id, new_input)
  if not sent then
    return nil, send_err
  end
  return { rolled = rolled, sent = sent }, nil
end

---@param thread_id string
---@return table|nil, string|nil
function M.compact(thread_id)
  local th = threads[thread_id]
  if not th then
    return nil, "unknown thread: " .. tostring(thread_id)
  end
  local rt = runtime_for(th.id)
  -- Compact aborts active turns without draining Pi queues; clear & rollback first (ADR-0001).
  if rt.client and rt.client:is_alive() then
    rt.client:clear_queue_sync(1000)
  end
  local drained = drain_user_queues(th)
  local rolled = M.rollback_queued_items(th, drained)

  local client, err = ensure_client(th)
  if not client then
    return nil, err
  end
  local ok_c, c_err = client:compact_sync(5000)
  if not ok_c then
    return nil, c_err
  end
  if th.status == "running" then
    set_status(th, "idle")
  end
  persist_workspace(th.ws_id, true)
  return { rolled = rolled, compacted = true }, nil
end

---@param thread_id string
---@param provider string
---@param model_id string
---@return boolean, string|nil
function M.set_model(thread_id, provider, model_id)
  local th = threads[thread_id]
  if not th then
    return false, "unknown thread: " .. tostring(thread_id)
  end
  local rt = runtime_for(th.id)
  if rt.client and rt.client:is_alive() then
    local state, err = rt.client:set_model_sync(provider, model_id, 3000)
    if not state then
      return false, err
    end
    sync_state_fields(th, state)
  else
    th.provider = provider
    th.model = model_id
  end
  persist_workspace(th.ws_id, true)
  return true, nil
end

---@param thread_id string
---@param level string
---@return boolean, string|nil
function M.set_thinking(thread_id, level)
  local th = threads[thread_id]
  if not th then
    return false, "unknown thread: " .. tostring(thread_id)
  end
  local rt = runtime_for(th.id)
  if rt.client and rt.client:is_alive() then
    local state, err = rt.client:set_thinking_level_sync(level, 3000)
    if not state then
      return false, err
    end
    sync_state_fields(th, state)
  else
    th.thinking = level
  end
  persist_workspace(th.ws_id, true)
  return true, nil
end

---@param thread_id string
---@param opts? { full?: boolean }
---@return boolean, string|nil
function M.reconcile(thread_id, opts)
  opts = opts or {}
  local th = threads[thread_id]
  if not th then
    return false, "unknown thread: " .. tostring(thread_id)
  end
  if not th.backend_session_id and not th.session_file then
    return true, nil
  end
  local client, err = ensure_client(th)
  if not client then
    return false, err
  end
  local since = opts.full and nil or th.leaf_entry_id
  local data, ent_err = client:get_entries_sync(since, 5000)
  if not data then
    return false, ent_err
  end
  apply_reconciled_entries(th, data.entries, data.leafId)
  persist_workspace(th.ws_id, true)
  return true, nil
end

---@param ws table
---@return table[], string|nil
function M.restore_workspace(ws)
  if not ws or not ws.store then
    return {}, "invalid workspace"
  end
  wire_workspace_hooks(ws)

  local saved, read_err = ws.store:read_json(THREADS_FILE, { threads = {} })
  if not saved then
    return {}, read_err
  end

  local restored = {}
  for _, raw in ipairs(saved.threads or {}) do
    if type(raw) == "table" and type(raw.id) == "string" then
      if raw.running_process then
        process.kill_verified_orphan(raw.running_process)
      end

      local num = tonumber(raw.id:match("^t(%d+)$"))
      if num and num > thread_seq then
        thread_seq = num
      end

      local was_running = raw.status == "running"
      local th = {
        id = raw.id,
        ws_id = ws.id,
        project_id = raw.project_id or ws.project_id,
        title = raw.title or raw.id,
        status = was_running and "interrupted" or (raw.status or "idle"),
        parent_id = raw.parent_id,
        parent_ids = raw.parent_ids,
        fork_entry_id = raw.fork_entry_id,
        entry_lineage = raw.entry_lineage or {},
        origin = raw.origin or "new",
        provider = raw.provider,
        model = raw.model,
        thinking = raw.thinking,
        messages = {},
        queue = {
          steering = raw.queue and raw.queue.steering or {},
          follow_up = raw.queue and raw.queue.follow_up or {},
          system = raw.queue and raw.queue.system or {},
        },
        composer_draft = raw.composer_draft or "",
        composer_refs = raw.composer_refs or {},
        plan = raw.plan,
        backend_session_id = raw.backend_session_id,
        session_file = raw.session_file,
        leaf_entry_id = nil,
        pending_ui_request = nil,
        tbuf = nil,
        cbuf = nil,
      }

      threads[th.id] = th
      table.insert(thread_order, th.id)
      runtime_for(th.id)

      if th.backend_session_id or th.session_file then
        local ok_rec = M.reconcile(th.id, { full = true })
        if not ok_rec then
          th.messages = raw.messages or {}
        end
      else
        th.messages = raw.messages or {}
      end

      -- Hanging user turns restore as interrupted and are never auto-resent (ADR-0001).
      local last_msg = th.messages[#th.messages]
      if was_running or (last_msg and last_msg.role == "user") then
        th.status = "interrupted"
      end

      table.insert(restored, th)
    end
  end

  persist_workspace(ws.id, true)
  buffer_guard.refresh_external_changes(ws.root)
  return restored, nil
end

---@param thread_id string
function M.detach_ui(thread_id)
  local th = threads[thread_id]
  if not th then
    return
  end
  th.tbuf = nil
  th.cbuf = nil
end

---@param thread_id string
---@return table|nil
function M.get_client(thread_id)
  local rt = runtimes[thread_id]
  return rt and rt.client or nil
end

---@param thread_id string
---@return table|nil
function M.get(thread_id)
  return threads[thread_id]
end

---@param ws_id? string
---@return table[]
function M.list(ws_id)
  local out = {}
  for _, id in ipairs(thread_order) do
    local th = threads[id]
    if th and (not ws_id or th.ws_id == ws_id) then
      table.insert(out, th)
    end
  end
  return out
end

---@param fn fun(ev: table)
function M.on_event(fn)
  table.insert(event_listeners, fn)
end

---@param fn fun(th: table, turn_info: table)
function M.on_turn_complete(fn)
  table.insert(turn_complete_listeners, fn)
end

---@param fn fun(th: table, comment_dispatches: table[])
function M.on_comment_rollback(fn)
  table.insert(comment_rollback_listeners, fn)
end

function M.reset()
  for _, rt in pairs(runtimes) do
    if rt.client then
      pcall(rt.client.stop, rt.client, { grace_ms = 50, term_ms = 100 })
    end
  end
  if running_count > 0 then
    adjust_busy(-running_count)
  end
  threads = {}
  thread_order = {}
  runtimes = {}
  thread_seq = 0
  queue_seq = 0
  running_count = 0
  event_listeners = {}
  turn_complete_listeners = {}
  comment_rollback_listeners = {}
  wired_stores = {}
  provider_wired = false
end

return M
