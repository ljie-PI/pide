--- Current-node explicit Thread Fork over dedicated Pi sessions (ADR-0001).
local agent = require("pide.agent")
local pide = require("pide")
local thread_store = require("pide.thread_store")
local transcript = require("pide.transcript")
local workspace = require("pide.workspace")

local M = {}

M.PHASE1_HISTORY_FORK_ERR =
  "Phase 1 only supports forking from the current node; historical-node fork is Phase 2"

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

local function fork_via_dedicated_client(ws, source, fork_entry_id, opts)
  local timeout_ms = opts.timeout_ms or 5000
  local base_spawn = {
    command = opts.command or pide.config.agent.command,
    cwd = ws.root,
    session_dir = ws.root .. "/.pide/sessions",
    provider = source.provider,
    model = source.model,
    thinking = source.thinking,
  }

  -- Spawn a dedicated child client so source's live Pi process, turn, and queues stay untouched.
  local child_client, spawn_err =
    agent.spawn(vim.tbl_extend("force", base_spawn, { session_file = source.session_file }))
  if not child_client then
    return nil, spawn_err
  end

  local forked, fork_err = child_client:call_sync("fork", timeout_ms, fork_entry_id)
  local state = forked and forked.state or nil

  -- Real Pi rejects assistant leaf entry IDs on RPC `fork`; fall back to `--fork <session_file>`.
  if
    not state
    and type(fork_err) == "string"
    and fork_err:find("Invalid entry ID for forking", 1, true)
  then
    stop_client_quietly(child_client)
    child_client, spawn_err =
      agent.spawn(vim.tbl_extend("force", base_spawn, { fork_session = source.session_file }))
    if not child_client then
      return nil, spawn_err
    end
    state, fork_err = child_client:call_sync("get_state", timeout_ms)
  end

  if type(state) ~= "table" then
    stop_client_quietly(child_client)
    return nil, fork_err or "fork failed"
  end

  if not state.sessionId or not state.sessionFile or state.sessionFile == source.session_file then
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

---@param source table
---@param opts? table
---@param hooks { register_thread: fun(ws: table, spec: table, cb?: fun(th: table, rt: table)) }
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

  local lineage = M.build_entry_lineage(source, fork_entry_id)
  local title = opts.title or (source.title .. " (fork)")
  local materialized = type(source.session_file) == "string"
    and source.session_file ~= ""
    and fork_entry_id ~= nil
    and vim.fn.filereadable(source.session_file) == 1

  if materialized then
    local forked, err = fork_via_dedicated_client(ws, source, fork_entry_id, opts)
    if not forked then
      return nil, err
    end

    local state = forked.state
    local state_model = type(state.model) == "table" and state.model or {}
    local spec = {
      id = opts.id,
      title = title,
      parent_id = source.id,
      parent_ids = { source.id },
      fork_entry_id = fork_entry_id,
      entry_lineage = lineage,
      origin = "fork",
      provider = state_model.provider or source.provider,
      model = state_model.id or source.model,
      thinking = type(state.thinkingLevel) == "string" and state.thinkingLevel or source.thinking,
      messages = {},
      composer_draft = source.composer_draft or "",
      composer_refs = source.composer_refs and vim.deepcopy(source.composer_refs) or {},
      plan = source.plan,
      backend_session_id = state.sessionId,
      session_file = state.sessionFile,
      leaf_entry_id = forked.entries_data.leafId or fork_entry_id,
    }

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

  local spec = {
    id = opts.id,
    title = title,
    parent_id = source.id,
    parent_ids = { source.id },
    fork_entry_id = fork_entry_id,
    entry_lineage = lineage,
    origin = "fork",
    provider = source.provider,
    model = source.model,
    thinking = source.thinking,
    messages = source.messages and vim.deepcopy(source.messages) or {},
    composer_draft = source.composer_draft or "",
    composer_refs = source.composer_refs and vim.deepcopy(source.composer_refs) or {},
    plan = source.plan,
    backend_session_id = nil,
    session_file = nil,
    leaf_entry_id = fork_entry_id,
  }
  return hooks.register_thread(ws, spec), nil
end

---@param thread_id string
---@param opts? table
---@return table|nil, string|nil
function M.fork_thread(thread_id, opts)
  return require("pide.thread").fork(thread_id, opts)
end

return M
