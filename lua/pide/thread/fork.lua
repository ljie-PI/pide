--- Current-node explicit Thread Fork over dedicated Pi sessions.
local agent = require("pide.transport_pi")
local config = require("pide.config")
local thread_store = require("pide.thread.store")
local transcript = require("pide.thread.transcript")
local workspace = require("pide.workspace")

local M = {}

M.PHASE1_HISTORY_FORK_ERR =
  "Phase 1 only supports forking from the current node; historical-node fork is Phase 2"
M.RUNNING_FORK_ERR = "cannot fork while source thread is running; wait or stop first"

local function is_non_empty_string(value)
  return type(value) == "string" and value ~= ""
end

---@param source table
---@return string|nil
function M.resolve_fork_entry_id(source)
  if type(source.leaf_entry_id) == "string" and source.leaf_entry_id ~= "" then
    return source.leaf_entry_id
  end
  local msgs = source.messages or {}
  for i = #msgs, 1, -1 do
    local eid = msgs[i] and msgs[i].entry_id or nil
    if type(eid) == "string" and eid ~= "" then
      return eid
    end
  end
  return nil
end

---@param source table
---@param fork_entry_id string|nil
---@return table[]
function M.build_entry_lineage(source, fork_entry_id)
  local lineage = source.entry_lineage and vim.deepcopy(source.entry_lineage) or {}
  table.insert(lineage, {
    thread_id = source.id,
    entry_id = fork_entry_id,
  })
  return lineage
end

local function stop_client_quietly(client)
  if client then
    pcall(client.stop, client, { grace_ms = 50, term_ms = 100 })
  end
end

local function find_session_file_by_id(session_dir, session_id)
  if type(session_id) ~= "string" or session_id == "" then
    return nil
  end
  if vim.fn.isdirectory(session_dir) ~= 1 then
    return nil
  end
  local files = vim.fn.globpath(session_dir, "*.jsonl", false, true)
  table.sort(files)
  for _, path in ipairs(files) do
    local base = vim.fn.fnamemodify(path, ":t")
    if base:find(session_id, 1, true) and vim.fn.filereadable(path) == 1 then
      return path
    end
  end
  for _, path in ipairs(files) do
    if vim.fn.filereadable(path) == 1 then
      local first = vim.fn.readfile(path, "", 1)[1]
      if type(first) == "string" and first ~= "" then
        local ok, hdr = pcall(vim.json.decode, first)
        if ok and type(hdr) == "table" and hdr.type == "session" and hdr.id == session_id then
          return path
        end
      end
    end
  end
  return nil
end

local function resolve_source_session_file(ws, source)
  if
    type(source.session_file) == "string"
    and source.session_file ~= ""
    and vim.fn.filereadable(source.session_file) == 1
  then
    return source.session_file
  end
  return find_session_file_by_id(ws.root .. "/.pide/sessions", source.backend_session_id)
end

local function build_child_spec(source, opts, fork_entry_id, overrides)
  local handoff_injected = nil
  if source.handoff_context ~= nil then
    handoff_injected = source.handoff_injected == true
  end
  -- `thread_store.build_thread` deep-copies messages, composer_refs, plan, parent_ids, and lineage.
  local spec = vim.tbl_extend("force", {
    id = opts.id,
    title = opts.title or (source.title .. " (fork)"),
    parent_id = source.id,
    parent_ids = { source.id },
    fork_entry_id = fork_entry_id,
    entry_lineage = M.build_entry_lineage(source, fork_entry_id),
    origin = "fork",
    provider = source.provider,
    model = source.model,
    thinking = source.thinking,
    messages = source.messages or {},
    composer_draft = source.composer_draft or "",
    composer_refs = source.composer_refs or {},
    draft_attachments = source.draft_attachments or {},
    plan = source.plan,
    handoff_context = source.handoff_context,
    handoff_injected = handoff_injected,
    backend_session_id = nil,
    session_file = nil,
    leaf_entry_id = nil,
  }, overrides or {})
  -- Sessionless children keep `leaf_entry_id = nil` so initial `get_entries` pulls the first turn.
  if spec.session_file == nil then
    spec.leaf_entry_id = nil
  end
  return spec
end

local function fork_via_dedicated_client(ws, source, source_session_file, opts)
  local timeout_ms = opts.timeout_ms or 5000
  -- `--fork` clones the active branch tip into a new immutable-source session in a single spawn.
  local child_client, spawn_err = agent.spawn({
    command = opts.command or config.get().agent.command,
    cwd = ws.root,
    session_dir = ws.root .. "/.pide/sessions",
    fork_session = source_session_file,
    provider = source.provider,
    model = source.model,
    thinking = source.thinking,
  })
  if not child_client then
    return nil, spawn_err
  end

  local state, state_err = child_client:call_sync("get_state", timeout_ms)
  if type(state) ~= "table" then
    stop_client_quietly(child_client)
    return nil, state_err or "fork failed"
  end

  if not state.sessionId or not state.sessionFile or state.sessionFile == source_session_file then
    stop_client_quietly(child_client)
    return nil, "fork did not produce a distinct session"
  end

  local entries_data, entries_err = child_client:call_sync("get_entries", timeout_ms, nil)
  if type(entries_data) ~= "table" then
    stop_client_quietly(child_client)
    return nil, entries_err or "failed to reconcile forked entries"
  end

  return {
    client = child_client,
    state = state,
    entries_data = entries_data,
  }, nil
end

---@class PideForkHooks
---@field register_thread fun(ws: table, spec: table, cb?: fun(th: table, rt: table)): table
---@field source_running? boolean

---@param source table
---@param opts? table
---@param hooks PideForkHooks
---@return table|nil, string|nil
function M.execute(source, opts, hooks)
  opts = opts or {}
  if type(source) ~= "table" then
    return nil, "unknown thread"
  end
  local ws = workspace.get(source.ws_id)
  if not ws then
    return nil, "unknown workspace: " .. tostring(source.ws_id)
  end
  if thread_store.is_workspace_read_only(source.ws_id) then
    return nil, "read_only"
  end

  local fork_entry_id = M.resolve_fork_entry_id(source)
  if opts.entry_id ~= nil and opts.entry_id ~= fork_entry_id then
    return nil, M.PHASE1_HISTORY_FORK_ERR
  end

  local source_running = hooks.source_running == true
    or source.status == "running"
    or source.status == "needs_input"
  local source_materialized = is_non_empty_string(source.session_file)
    or is_non_empty_string(source.backend_session_id)

  -- Refuse forking a materialized session mid-turn while Pi is writing to it.
  if source_materialized and source_running then
    return nil, M.RUNNING_FORK_ERR
  end

  local source_session_file = source_materialized and resolve_source_session_file(ws, source) or nil

  if source_session_file then
    local forked, err = fork_via_dedicated_client(ws, source, source_session_file, opts)
    if not forked then
      return nil, err
    end

    local state = forked.state
    local state_model = type(state.model) == "table" and state.model or {}
    local effective_fork_entry_id = fork_entry_id or forked.entries_data.leafId
    local spec = build_child_spec(source, opts, effective_fork_entry_id, {
      provider = state_model.provider or source.provider,
      model = state_model.id or source.model,
      thinking = type(state.thinkingLevel) == "string" and state.thinkingLevel or source.thinking,
      messages = {},
      backend_session_id = state.sessionId,
      session_file = state.sessionFile,
      leaf_entry_id = forked.entries_data.leafId or effective_fork_entry_id,
    })

    local child = hooks.register_thread(ws, spec, function(th, rt)
      rt:attach_client(forked.client)
      transcript.apply_entries(
        th,
        rt.seen_entries,
        forked.entries_data.entries,
        forked.entries_data.leafId
      )
    end)
    return child, nil
  end

  local spec = build_child_spec(source, opts, fork_entry_id)
  return hooks.register_thread(ws, spec), nil
end

return M
