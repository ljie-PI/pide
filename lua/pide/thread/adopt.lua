--- D27 `run <-> child Thread` adoption, run-to-thread status mapping, and D9 rollback.
local subagents = require("pide.subagents")
local thread_fork = require("pide.thread.fork")
local thread_run_binding = require("pide.thread.run_binding")
local thread_store = require("pide.thread.store")
local transcript = require("pide.thread.transcript")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local RUN_STATUS_TO_THREAD_STATUS = {
  queued = "idle",
  running = "running",
  budget_summarizing = "running",
  completed = "unread",
  budget_exhausted = "unread",
  failed = "failed",
  cancelled = "interrupted",
}

local ACTIVE_RUN_STATUSES = {
  queued = true,
  running = true,
  budget_summarizing = true,
}

local TERMINAL_RUN_STATUSES = {
  completed = true,
  budget_exhausted = true,
  failed = true,
  cancelled = true,
}

local adopted_unsubs = {}

local function cleanup_subscription(run_id)
  local unsub = adopted_unsubs[run_id]
  if unsub then
    adopted_unsubs[run_id] = nil
    pcall(unsub)
  end
end

local function rollback_run(run_id, reason)
  cleanup_subscription(run_id)
  thread_run_binding.unbind(run_id)
  pcall(subagents.set_child_thread_id, run_id, nil)
  pcall(subagents.stop, run_id, {
    status = "failed",
    reason = "adopt_failed: " .. tostring(reason),
  })
end

local function messages_changed(prev, next_msgs)
  if #prev ~= #next_msgs then
    return true
  end
  for i = 1, #next_msgs do
    local a, b = prev[i], next_msgs[i]
    if a.entry_id ~= b.entry_id or a.role ~= b.role or a.text ~= b.text then
      return true
    end
  end
  return false
end

---@param th table
---@param hooks? table
---@param opts? { session_file?: string, persist?: boolean, emit?: boolean }
---@return boolean changed
function M.sync_transcript(th, hooks, opts)
  opts = opts or {}
  if type(th) ~= "table" then
    return false
  end
  local run = th.run_id and subagents.get(th.run_id) or nil
  local session_file = util.non_empty(opts.session_file)
    or (run and util.non_empty(run.session_file))
    or util.non_empty(th.session_file)
  if not session_file then
    return false
  end
  if not util.non_empty(th.session_file) then
    th.session_file = session_file
  end

  local entries = thread_fork.get_history_entries({
    ws_id = th.ws_id,
    session_file = session_file,
    messages = {},
  })
  if #entries == 0 or not messages_changed(th.messages or {}, entries) then
    return false
  end

  th.messages = entries
  for i = #entries, 1, -1 do
    local eid = entries[i] and entries[i].entry_id
    if type(eid) == "string" and eid ~= "" then
      th.leaf_entry_id = eid
      break
    end
  end

  if hooks and type(hooks.runtime_for) == "function" then
    local rt = hooks.runtime_for(th)
    if rt and type(rt.seen_entries) == "table" then
      transcript.seed_seen(rt.seen_entries, th.messages, th.session_file)
    end
  end
  if
    opts.persist ~= false
    and not thread_store.is_workspace_read_only(th.ws_id)
    and hooks
    and type(hooks.persist_workspace) == "function"
  then
    hooks.persist_workspace(th.ws_id)
  end
  if opts.emit ~= false and hooks and type(hooks.emit_event) == "function" then
    hooks.emit_event({ type = "transcript_updated", thread_id = th.id })
  end
  return true
end

local function build_entry_lineage(opts, parent_thread)
  if type(opts.entry_lineage) == "table" then
    return vim.deepcopy(opts.entry_lineage)
  end
  local fork_entry_id = util.non_empty(opts.fork_entry_id)
  if not fork_entry_id then
    return {}
  end
  local lineage = {}
  if parent_thread and type(parent_thread.entry_lineage) == "table" then
    for _, eid in ipairs(parent_thread.entry_lineage) do
      table.insert(lineage, eid)
    end
  end
  if lineage[#lineage] ~= fork_entry_id then
    table.insert(lineage, fork_entry_id)
  end
  return lineage
end

local function build_controller(run_id)
  return {
    steer = function(payload)
      local text = type(payload) == "table" and payload.text or payload
      return subagents.steer(run_id, text)
    end,
    interrupt = function()
      return subagents.interrupt(run_id)
    end,
    abort = function()
      return subagents.interrupt(run_id)
    end,
    stop = function()
      return subagents.stop(run_id)
    end,
  }
end

---@param run_status string|nil
---@return string|nil
function M.map_run_status(run_status)
  return RUN_STATUS_TO_THREAD_STATUS[run_status]
end

---@class PideAdoptRunOpts
---@field parent_thread_id? string
---@field fork_entry_id? string
---@field entry_lineage? string[]
---@field title? string
---@field execution_workspace_id? string
---@field provider? string
---@field model? string
---@field thinking? string

---@param run_id string
---@param opts? PideAdoptRunOpts
---@param hooks table
---@return table|nil, string|nil
function M.adopt_run(run_id, opts, hooks)
  opts = opts or {}
  if type(run_id) ~= "string" or run_id == "" then
    return nil, "invalid run_id"
  end

  local existing_tid = thread_run_binding.by_run(run_id)
  if existing_tid then
    return nil, "run already adopted: " .. run_id
  end

  local run = subagents.get(run_id)
  if not run then
    rollback_run(run_id, "unknown_run")
    return nil, "unknown run: " .. run_id
  end

  if util.non_empty(run.child_thread_id) then
    return nil, "run already adopted: " .. run_id
  end

  local exec_ws_id = util.non_empty(opts.execution_workspace_id)
    or util.non_empty(run.execution_workspace_id)
  local ws = exec_ws_id and workspace.get(exec_ws_id) or workspace.current()
  if not ws then
    rollback_run(run_id, "unknown_workspace")
    return nil, "unknown execution workspace: " .. tostring(exec_ws_id)
  end

  if thread_store.is_workspace_read_only(ws.id) then
    rollback_run(run_id, "read_only")
    return nil, "read_only"
  end

  local parent_id = util.non_empty(opts.parent_thread_id) or util.non_empty(run.parent_thread_id)
  local parent_thread = parent_id and hooks.get_thread(parent_id) or nil
  local fork_entry_id = util.non_empty(opts.fork_entry_id)
  local lineage = build_entry_lineage(opts, parent_thread)
  local title = util.non_empty(opts.title)
    or string.format("Subagent (%s)", util.non_empty(run.role) or "worker")
  local initial_status = M.map_run_status(run.status) or "idle"
  local is_active = ACTIVE_RUN_STATUSES[run.status] == true

  local bind_err = nil
  local created_id = nil
  local ok_reg, th_or_err = pcall(hooks.register_thread, ws, {
    title = title,
    origin = "subagent",
    run_id = run_id,
    parent_id = parent_id,
    fork_entry_id = fork_entry_id,
    entry_lineage = lineage,
    session_file = run.session_file,
    provider = util.non_empty(opts.provider),
    model = util.non_empty(opts.model),
    thinking = util.non_empty(opts.thinking),
  }, function(th, rt)
    created_id = th.id
    if is_active then
      local bound, err = thread_run_binding.bind(run_id, th.id, {
        controller = build_controller(run_id),
      })
      if not bound then
        bind_err = err or "bind_failed"
        error(bind_err, 0)
      end

      adopted_unsubs[run_id] = subagents.on_event(function(ev)
        if type(ev) ~= "table" or ev.type ~= "run_status" or ev.run_id ~= run_id then
          return
        end
        local mapped = M.map_run_status(ev.status)
        local cur_th = hooks.get_thread(th.id)
        local is_terminal = TERMINAL_RUN_STATUSES[ev.status] == true
        if cur_th then
          local synced = false
          if is_terminal then
            synced = M.sync_transcript(cur_th, hooks, { persist = false, emit = false })
          end
          if mapped then
            local cur_rt = hooks.runtime_for(cur_th)
            cur_rt:set_status(mapped)
          end
          if (mapped or synced) and not thread_store.is_workspace_read_only(cur_th.ws_id) then
            hooks.persist_workspace(cur_th.ws_id)
          end
          if synced and type(hooks.emit_event) == "function" then
            hooks.emit_event({ type = "transcript_updated", thread_id = cur_th.id })
          end
        end
        if is_terminal then
          cleanup_subscription(run_id)
          thread_run_binding.unbind(run_id)
        end
      end)
    end

    local ok_child, child_err = subagents.set_child_thread_id(run_id, th.id)
    if not ok_child then
      bind_err = child_err or "set_child_thread_id_failed"
      error(bind_err, 0)
    end
    M.sync_transcript(th, hooks, {
      session_file = run.session_file,
      persist = false,
      emit = false,
    })
    if initial_status ~= "idle" then
      rt:set_status(initial_status)
    end
  end)

  if not ok_reg then
    if created_id then
      hooks.remove_thread(created_id)
    end
    local reason = bind_err or tostring(th_or_err)
    rollback_run(run_id, reason)
    return nil, reason
  end

  return th_or_err, nil
end

function M.reset()
  local ids = {}
  for run_id in pairs(adopted_unsubs) do
    table.insert(ids, run_id)
  end
  for _, run_id in ipairs(ids) do
    cleanup_subscription(run_id)
  end
  adopted_unsubs = {}
end

return M
