--- Thread schema construction and atomic `.pide/threads.json` persistence.
local thread_attachments = require("pide.thread.attachments")
local thread_plan = require("pide.thread.plan")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local THREADS_FILE = "threads.json"
local SCHEMA_VERSION = 1
local index_guard = workspace.new_index_guard(THREADS_FILE)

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

local function clone_user_queue(items)
  local out = {}
  for _, item in ipairs(items or {}) do
    if type(item) == "table" then
      local copy = vim.deepcopy(item)
      copy.attachments = thread_attachments.clone_metadata_list(item.attachments)
      table.insert(out, copy)
    end
  end
  return out
end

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
  local plan_val = nil
  if spec.plan ~= nil then
    plan_val = thread_plan.is_structured(spec.plan) and thread_plan.normalize(spec.plan)
      or vim.deepcopy(spec.plan)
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
    run_id = spec.run_id,
    read_only = spec.read_only == true or nil,
    recovered_state = spec.recovered_state,
    recovery_notice = spec.recovery_notice,
    strategy = spec.strategy,
    source_refs = spec.source_refs and vim.deepcopy(spec.source_refs) or nil,
    included_summary = spec.included_summary,
    target_workspace_id = spec.target_workspace_id,
    handoff_context = spec.handoff_context,
    handoff_injected = handoff_injected,
    handoff_package = spec.handoff_package and vim.deepcopy(spec.handoff_package) or nil,
    merge_record = type(spec.merge_record) == "table" and vim.deepcopy(spec.merge_record) or nil,
    provider = spec.provider,
    model = spec.model,
    thinking = spec.thinking,
    messages = spec.messages and vim.deepcopy(spec.messages) or {},
    queue = {
      steering = clone_user_queue(queue_in.steering),
      follow_up = clone_user_queue(queue_in.follow_up),
      system = queue_in.system and vim.deepcopy(queue_in.system) or {},
    },
    composer_draft = spec.composer_draft or "",
    composer_refs = spec.composer_refs and vim.deepcopy(spec.composer_refs) or {},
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
    backend_session_id = spec.backend_session_id,
    session_file = spec.session_file,
    leaf_entry_id = spec.leaf_entry_id,
    pending_ui_request = nil,
    usage = nil,
    tbuf = nil,
    cbuf = nil,
  }
end

---@param th table
---@return table
function M.serialize(th)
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
    run_id = th.run_id,
    read_only = th.read_only == true or nil,
    recovered_state = th.recovered_state,
    strategy = th.strategy,
    source_refs = th.source_refs,
    included_summary = th.included_summary,
    target_workspace_id = th.target_workspace_id,
    handoff_context = th.handoff_context,
    handoff_injected = th.handoff_injected,
    handoff_package = th.handoff_package,
    merge_record = th.merge_record,
    provider = th.provider,
    model = th.model,
    thinking = th.thinking,
    messages = th.messages,
    queue = {
      steering = clone_user_queue(th.queue and th.queue.steering),
      follow_up = clone_user_queue(th.queue and th.queue.follow_up),
      system = th.queue and th.queue.system or {},
    },
    composer_draft = th.composer_draft,
    composer_refs = th.composer_refs,
    draft_attachments = thread_attachments.clone_metadata_list(th.draft_attachments),
    plan = th.plan,
    plan_doc_revision = th.plan_doc_revision,
    plan_doc_hash = th.plan_doc_hash,
    plan_doc_history = th.plan_doc_history,
    step_commits = th.step_commits,
    plan_pr_report = th.plan_pr_report,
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
