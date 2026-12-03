--- Thread schema construction and atomic `.pide/threads.json` persistence (ADR-0002).
local workspace = require("pide.workspace")

local M = {}

local THREADS_FILE = "threads.json"
local wired_stores = setmetatable({}, { __mode = "k" })

---@param ws_id string
---@return boolean
function M.is_workspace_read_only(ws_id)
  local ws = workspace.get(ws_id)
  return not ws or not ws.store or ws.store.read_only or ws.store.closed
end

---@param ws table
---@param spec table
---@return table
function M.build_thread(ws, spec)
  local queue_in = spec.queue or {}
  local handoff_injected = nil
  if spec.handoff_context ~= nil then
    handoff_injected = spec.handoff_injected == true
  end
  return {
    id = spec.id,
    ws_id = ws.id,
    project_id = spec.project_id or ws.project_id,
    title = spec.title or spec.id,
    status = spec.status or "idle",
    parent_id = spec.parent_id,
    parent_ids = spec.parent_ids and vim.deepcopy(spec.parent_ids) or nil,
    fork_entry_id = spec.fork_entry_id,
    entry_lineage = spec.entry_lineage and vim.deepcopy(spec.entry_lineage) or {},
    origin = spec.origin or "new",
    strategy = spec.strategy,
    source_refs = spec.source_refs and vim.deepcopy(spec.source_refs) or nil,
    included_summary = spec.included_summary,
    excluded_notes = spec.excluded_notes and vim.deepcopy(spec.excluded_notes) or nil,
    unresolved_conflicts = spec.unresolved_conflicts and vim.deepcopy(spec.unresolved_conflicts)
      or nil,
    assumptions = spec.assumptions and vim.deepcopy(spec.assumptions) or nil,
    evidence_links = spec.evidence_links and vim.deepcopy(spec.evidence_links) or nil,
    target_workspace_id = spec.target_workspace_id,
    handoff_context = spec.handoff_context,
    handoff_injected = handoff_injected,
    provider = spec.provider,
    model = spec.model,
    thinking = spec.thinking,
    messages = spec.messages and vim.deepcopy(spec.messages) or {},
    queue = {
      steering = queue_in.steering and vim.deepcopy(queue_in.steering) or {},
      follow_up = queue_in.follow_up and vim.deepcopy(queue_in.follow_up) or {},
      system = queue_in.system and vim.deepcopy(queue_in.system) or {},
    },
    composer_draft = spec.composer_draft or "",
    composer_refs = spec.composer_refs and vim.deepcopy(spec.composer_refs) or {},
    plan = spec.plan ~= nil and vim.deepcopy(spec.plan) or nil,
    backend_session_id = spec.backend_session_id,
    session_file = spec.session_file,
    leaf_entry_id = spec.leaf_entry_id,
    pending_ui_request = nil,
    tbuf = nil,
    cbuf = nil,
  }
end

---@param th table
---@param proc_meta table|nil
---@return table
function M.serialize(th, proc_meta)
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
    strategy = th.strategy,
    source_refs = th.source_refs,
    included_summary = th.included_summary,
    excluded_notes = th.excluded_notes,
    unresolved_conflicts = th.unresolved_conflicts,
    assumptions = th.assumptions,
    evidence_links = th.evidence_links,
    target_workspace_id = th.target_workspace_id,
    handoff_context = th.handoff_context,
    handoff_injected = th.handoff_injected,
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

---@param ws table
---@param on_before_close fun(ws_id: string)
function M.wire_close_hook(ws, on_before_close)
  if ws and ws.store and not ws.store.read_only and not wired_stores[ws.store] then
    wired_stores[ws.store] = true
    local ws_id = ws.id
    ws.store:on_before_close(function()
      on_before_close(ws_id)
    end)
  end
end

local function build_workspace_payload(thread_list, get_proc_meta)
  local payload = { threads = {} }
  for _, th in ipairs(thread_list) do
    table.insert(payload.threads, M.serialize(th, get_proc_meta(th)))
  end
  return payload
end

---@param ws_id string
---@param thread_list table[]
---@param get_proc_meta fun(th: table): table|nil
function M.save_workspace(ws_id, thread_list, get_proc_meta)
  if M.is_workspace_read_only(ws_id) then
    return
  end
  local ws = workspace.get(ws_id)
  ws.store:write_json(THREADS_FILE, build_workspace_payload(thread_list, get_proc_meta), {
    sync = true,
  })
end

---@param ws_id string
---@param thread_list table[]
---@param get_proc_meta fun(th: table): table|nil
function M.save_workspace_debounced(ws_id, thread_list, get_proc_meta)
  if M.is_workspace_read_only(ws_id) then
    return
  end
  local ws = workspace.get(ws_id)
  ws.store:write_json_debounced(
    THREADS_FILE,
    build_workspace_payload(thread_list, get_proc_meta),
    60
  )
end

---@param ws table
---@return table|nil, string|nil
function M.load_workspace(ws)
  if not ws or not ws.store then
    return nil, "invalid workspace"
  end
  return ws.store:read_json(THREADS_FILE, { threads = {} })
end

function M.reset()
  wired_stores = setmetatable({}, { __mode = "k" })
end

return M
