--- Dual-file subagent run persistence (`.pide/runs.json` + `.pide/runs-index.json`),
--- process identity probing, and crash/restart reconciliation (D31, D32).
local budget = require("pide.subagents.budget")
local process = require("pide.process")
local registry = require("pide.subagents.registry")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local RUNS_FILE = "runs.json"
local RUNS_INDEX_FILE = "runs-index.json"
local SCHEMA_VERSION = 1

M.RUNS_INDEX_FILE = RUNS_INDEX_FILE

local index_cache = {}
local loaded_stores = setmetatable({}, { __mode = "k" })

local function nil_if_json_null(v)
  if v == nil or v == vim.NIL then
    return nil
  end
  return v
end

local function trim_non_empty(v)
  v = nil_if_json_null(v)
  if type(v) ~= "string" then
    return nil
  end
  local trimmed = vim.trim(v)
  return trimmed ~= "" and trimmed or nil
end

local function normalize_opt_path(path)
  local trimmed = trim_non_empty(path)
  if not trimmed then
    return nil
  end
  return util.normalize_path(trimmed)
end

local function root_key(path)
  local norm = normalize_opt_path(path)
  if not norm then
    return nil
  end
  return util.is_windows() and norm:lower() or norm
end

local function find_workspace_by_root(root)
  local target = normalize_opt_path(root)
  if not target then
    return nil
  end
  for _, ws in ipairs(workspace.list()) do
    if util.path_eq(ws.root, target) then
      return ws
    end
  end
  return nil
end

local function resolve_source_workspace(run)
  local src_root = normalize_opt_path(run.source_workspace_root)
  if src_root then
    return find_workspace_by_root(src_root)
  end
  local src_id = trim_non_empty(run.source_workspace_id)
  if src_id then
    return workspace.get(src_id)
  end
  return nil
end

local function resolve_exec_workspace(run)
  local exec_root = normalize_opt_path(run.execution_workspace_root)
  if exec_root then
    return find_workspace_by_root(exec_root)
  end
  local exec_id = trim_non_empty(run.execution_workspace_id)
  if exec_id then
    return workspace.get(exec_id)
  end
  return nil
end

local function check_writable_workspaces(run)
  local exec_ws = resolve_exec_workspace(run)
  if not exec_ws or not exec_ws.store then
    return nil,
      nil,
      "unknown execution workspace: " .. tostring(
        run.execution_workspace_id or run.execution_workspace_root
      )
  end
  if workspace.is_read_only(exec_ws) then
    return nil, nil, "read_only"
  end

  local source_ws = resolve_source_workspace(run)
  if source_ws and workspace.is_read_only(source_ws) then
    return nil, nil, "read_only"
  end

  return exec_ws, source_ws, nil
end

local function make_probe(alive, reason, fields)
  local probe = {
    alive = alive,
    reason = reason,
    host_match = true,
    pid_alive = false,
    token_supported = false,
    token_match = nil,
    pid_reused = false,
  }
  if type(fields) == "table" then
    for k, v in pairs(fields) do
      probe[k] = v
    end
  end
  return probe
end

local function serialize_budget(b)
  if type(b) ~= "table" then
    return nil
  end
  local out = {
    max_turns = nil_if_json_null(b.max_turns),
    max_wall_ms = nil_if_json_null(b.max_wall_ms),
    max_tokens = nil_if_json_null(b.max_tokens),
    max_cost_usd = nil_if_json_null(b.max_cost_usd),
    summary_timeout_ms = nil_if_json_null(b.summary_timeout_ms),
  }
  if type(b.baseline) == "table" then
    out.baseline = {
      tokens_total = tonumber(b.baseline.tokens_total) or 0,
      cost = tonumber(b.baseline.cost) or 0,
      assistant_messages = tonumber(b.baseline.assistant_messages) or 0,
    }
  end
  return out
end

local function serialize_result(res)
  if type(res) ~= "table" then
    return nil
  end
  local evidence = {}
  if type(res.evidence) == "table" then
    for _, item in ipairs(res.evidence) do
      if type(item) == "string" and item ~= "" then
        table.insert(evidence, item)
      end
    end
  end
  return {
    summary = nil_if_json_null(res.summary),
    evidence = evidence,
  }
end

---@param run table
---@return table
function M.serialize_run(run)
  local source_ws = resolve_source_workspace(run)
  local raw_source_root = trim_non_empty(run.source_workspace_root)
    or (source_ws and source_ws.id ~= run.execution_workspace_id and source_ws.root or nil)
  local source_root = normalize_opt_path(raw_source_root)
  local exec_ws = resolve_exec_workspace(run)
  local exec_root = normalize_opt_path(run.execution_workspace_root)
    or (exec_ws and util.normalize_path(exec_ws.root) or nil)

  return {
    run_id = run.run_id,
    provider = run.provider or "pide",
    requested_provider = nil_if_json_null(run.requested_provider),
    fallback_notice = nil_if_json_null(run.fallback_notice),
    role = run.role or "worker",
    status = run.status,
    partial = nil_if_json_null(run.partial),
    orphaned = nil_if_json_null(run.orphaned),
    reason = nil_if_json_null(run.reason),
    recovered_state = nil_if_json_null(run.recovered_state),
    read_only = nil_if_json_null(run.read_only),
    parent_thread_id = nil_if_json_null(run.parent_thread_id),
    child_thread_id = nil_if_json_null(run.child_thread_id),
    source_workspace_id = run.source_workspace_id,
    source_workspace_root = source_root,
    execution_workspace_id = run.execution_workspace_id,
    execution_workspace_root = exec_root,
    workspace_resolution = type(run.workspace_resolution) == "table" and vim.deepcopy(
      run.workspace_resolution
    ) or nil,
    depth = tonumber(run.depth) or 1,
    parent_run_id = nil_if_json_null(run.parent_run_id),
    session_file = nil_if_json_null(run.session_file),
    pid = nil_if_json_null(run.pid),
    pgid = nil_if_json_null(run.pgid),
    host = nil_if_json_null(run.host),
    start_token = nil_if_json_null(run.start_token),
    budget = serialize_budget(run.budget),
    dedupe_key = nil_if_json_null(run.dedupe_key),
    result = serialize_result(run.result),
    created_at = tonumber(run.created_at) or os.time(),
    updated_at = tonumber(run.updated_at) or os.time(),
    ended_at = nil_if_json_null(run.ended_at),
  }
end

---@param run table
---@param exec_root_override? string
---@return table
function M.build_index_entry(run, exec_root_override)
  local exec_ws = resolve_exec_workspace(run)
  local exec_root = normalize_opt_path(exec_root_override)
    or normalize_opt_path(run.execution_workspace_root)
    or (exec_ws and util.normalize_path(exec_ws.root) or nil)

  return {
    run_id = run.run_id,
    execution_workspace_id = nil_if_json_null(run.execution_workspace_id),
    execution_workspace_root = exec_root,
    parent_thread_id = nil_if_json_null(run.parent_thread_id),
    status = run.status,
    dedupe_key = nil_if_json_null(run.dedupe_key),
    summary = type(run.result) == "table" and nil_if_json_null(run.result.summary) or nil,
    updated_at = tonumber(run.updated_at) or os.time(),
  }
end

---@class PideRunProcessProbe
---@field alive boolean
---@field reason string
---@field host_match boolean
---@field pid_alive boolean
---@field token_supported boolean
---@field token_match boolean|nil
---@field pid_reused boolean

---@param record table|nil
---@return PideRunProcessProbe
function M.probe_run_process(record)
  if type(record) ~= "table" or not process.is_positive_int(record.pid) then
    return make_probe(false, "no_pid")
  end

  local current_host = process.hostname()
  local rec_host = trim_non_empty(record.host)
  if rec_host and rec_host ~= current_host then
    return make_probe(false, "host_mismatch", { host_match = false })
  end

  if not process.probe_pid(record.pid) then
    return make_probe(false, "not_alive")
  end

  local current_token, supported = process.read_os_start_token(record.pid)
  local recorded_token = trim_non_empty(record.start_token)

  if not recorded_token then
    return make_probe(false, "missing_start_token", {
      pid_alive = true,
      token_supported = supported,
      token_match = false,
    })
  end

  if supported then
    if not current_token then
      return make_probe(false, "not_alive", {
        pid_alive = false,
        token_supported = true,
        token_match = false,
      })
    end
    if vim.startswith(recorded_token, "spawn:") then
      return make_probe(true, "alive_unverified_token", {
        pid_alive = true,
        token_supported = true,
        token_match = nil,
      })
    end
    if current_token == recorded_token then
      return make_probe(true, "verified", {
        pid_alive = true,
        token_supported = true,
        token_match = true,
      })
    end
    return make_probe(false, "pid_reused", {
      pid_alive = true,
      token_supported = true,
      token_match = false,
      pid_reused = true,
    })
  end

  return make_probe(true, "alive_unverified_token", {
    pid_alive = true,
    token_supported = false,
    token_match = nil,
  })
end

---@param run table
---@param opts? { term_ms?: integer, kill_ms?: integer }
---@return boolean, string|nil
function M.terminate_detached(run, opts)
  if type(run) ~= "table" then
    return false, "invalid run record"
  end

  local _, _, ws_err = check_writable_workspaces(run)
  if ws_err then
    return false, ws_err
  end

  local probe = M.probe_run_process(run)
  if probe.reason == "host_mismatch" then
    return false, "host_mismatch: cannot signal process on foreign host"
  end
  if probe.pid_reused then
    return false, "pid_reused: refusing to signal process with mismatched start_token"
  end
  if probe.reason == "missing_start_token" then
    return false, "missing_start_token: refusing to signal unverified process"
  end
  if not probe.alive then
    return true, nil
  end
  if probe.token_match ~= true then
    return false,
      string.format(
        "unverified_start_token (%s): refusing to signal process without verified OS start_token",
        tostring(probe.reason)
      )
  end

  local terminated = process.terminate_pid(run.pid, run.pgid, opts)
  if not terminated then
    return false, "failed to terminate detached process"
  end
  return true, nil
end

---@param run table
---@param opts? { status?: string, reason?: string, term_ms?: integer, kill_ms?: integer }
---@return boolean, string|nil
function M.stop_detached(run, opts)
  opts = opts or {}
  if type(run) ~= "table" then
    return false, "invalid run record"
  end

  local _, _, ws_err = check_writable_workspaces(run)
  if ws_err then
    return false, ws_err
  end

  if run.recovered_state == "detached_running" or process.is_positive_int(run.pid) then
    local ok_term, term_err = M.terminate_detached(run, opts)
    if not ok_term then
      return false, term_err
    end
  end

  local target_status = opts.status == "failed" and "failed" or "cancelled"
  local reason = opts.reason or "stopped"
  local ok_tr, tr_err = registry.transition(run, target_status, { reason = reason })
  if not ok_tr then
    return false, tr_err
  end
  run.recovered_state = nil
  run.read_only = true

  local ok_persist, persist_err = M.persist_run(run)
  if not ok_persist then
    return false, persist_err
  end

  registry.emit_status(run, reason)
  registry.emit_result(run)
  return true, nil
end

local function encode_runs_map(runs_map)
  return next(runs_map) ~= nil and vim.deepcopy(runs_map) or vim.empty_dict()
end

local function decode_runs_map(data, status, filename)
  if status == "missing" then
    return {}, nil
  end
  if not util.is_json_object(data) then
    return nil, string.format("corrupt %s: root must be a JSON object", filename)
  end
  if data.version ~= nil and data.version ~= SCHEMA_VERSION then
    return nil, string.format("unsupported %s version: %s", filename, tostring(data.version))
  end
  if not util.is_json_map(data.runs) then
    return nil, string.format("corrupt %s: runs must be a JSON object", filename)
  end
  local runs_map = {}
  for id, entry in pairs(data.runs) do
    if type(id) ~= "string" or vim.trim(id) == "" then
      return nil, string.format("corrupt %s: run key must be a non-empty string", filename)
    end
    if not util.is_json_object(entry) then
      return nil, string.format("corrupt %s: runs[%q] must be a JSON object", filename, id)
    end
    runs_map[id] = entry
  end
  return runs_map, nil
end

local function load_source_index_cache(source_ws)
  local cached = index_cache[source_ws.id]
  if cached then
    return cached, nil
  end
  local saved, read_err, status = source_ws.store:read_json(RUNS_INDEX_FILE, nil)
  if read_err then
    return nil, read_err
  end
  local runs_map, dec_err = decode_runs_map(saved, status, RUNS_INDEX_FILE)
  if not runs_map then
    return nil, dec_err
  end
  index_cache[source_ws.id] = runs_map
  return runs_map, nil
end

---@param source_ws table|nil
---@return boolean, string|nil
function M.check_source_index_writable(source_ws)
  if type(source_ws) ~= "table" or not source_ws.store then
    return false, "invalid workspace"
  end
  if workspace.is_read_only(source_ws) then
    return false, "read_only"
  end
  local loaded_idx, idx_err = load_source_index_cache(source_ws)
  if not loaded_idx then
    return false, idx_err
  end
  return true, nil
end

local function write_source_index(source_ws, runs_map, sync_flush)
  local prev_cache = index_cache[source_ws.id]
  local payload = {
    version = SCHEMA_VERSION,
    runs = encode_runs_map(runs_map),
  }
  local ok, err = source_ws.store:write_json_debounced(RUNS_INDEX_FILE, payload)
  if not ok then
    return false, err
  end
  index_cache[source_ws.id] = vim.deepcopy(runs_map)
  if sync_flush then
    local ok_flush, flush_err = source_ws.store:flush(RUNS_INDEX_FILE)
    if not ok_flush then
      index_cache[source_ws.id] = prev_cache
      return false, flush_err
    end
  end
  return true, nil
end

---@param run table
---@return boolean, string|nil
function M.persist_run(run)
  if type(run) ~= "table" or type(run.run_id) ~= "string" or run.run_id == "" then
    return false, "invalid run record"
  end

  local exec_ws, source_ws, ws_err = check_writable_workspaces(run)
  if not exec_ws then
    return false, ws_err
  end

  local existing, read_err, status = exec_ws.store:read_json(RUNS_FILE, nil)
  if read_err then
    return false, read_err
  end
  local runs_map, dec_err = decode_runs_map(existing, status, RUNS_FILE)
  if not runs_map then
    return false, dec_err
  end

  local idx_map = nil
  if source_ws and source_ws.store then
    local loaded_idx, idx_read_err = load_source_index_cache(source_ws)
    if not loaded_idx then
      return false, idx_read_err
    end
    idx_map = vim.deepcopy(loaded_idx)
    idx_map[run.run_id] = M.build_index_entry(run, exec_ws.root)
  end

  runs_map[run.run_id] = M.serialize_run(run)
  local ok_exec, exec_err = exec_ws.store:write_json(RUNS_FILE, {
    version = SCHEMA_VERSION,
    runs = encode_runs_map(runs_map),
  })
  if not ok_exec then
    return false, exec_err
  end

  if source_ws and source_ws.store and idx_map then
    local ok_idx, idx_err = write_source_index(source_ws, idx_map, false)
    if not ok_idx then
      return false, idx_err
    end
  end

  return true, nil
end

---@param run_id string|nil
---@param reason? string
---@param opts? { is_live_run?: fun(run_id: string): boolean }
---@return boolean, string|nil
function M.mark_incomplete(run_id, reason, opts)
  local run = registry.get(run_id)
  if not run then
    return false, "unknown run: " .. tostring(run_id)
  end
  if opts and type(opts.is_live_run) == "function" and opts.is_live_run(run.run_id) then
    return false, "run is live"
  end
  if run.recovered_state == "detached_running" then
    return false, "run is detached_running"
  end
  if run.status == "failed" and run.recovered_state == "incomplete" and run.read_only == true then
    return true, nil
  end
  local _, _, ws_err = check_writable_workspaces(run)
  if ws_err then
    return false, ws_err
  end

  local prev = {
    status = run.status,
    partial = run.partial,
    reason = run.reason,
    recovered_state = run.recovered_state,
    read_only = run.read_only,
    updated_at = run.updated_at,
    ended_at = run.ended_at,
  }
  local now = os.time()
  run.status = "failed"
  run.partial = true
  run.reason = trim_non_empty(reason) or "incomplete_after_restart"
  run.recovered_state = "incomplete"
  run.read_only = true
  run.updated_at = now
  run.ended_at = run.ended_at or now

  local ok_persist, perr = M.persist_run(run)
  if not ok_persist then
    run.status = prev.status
    run.partial = prev.partial
    run.reason = prev.reason
    run.recovered_state = prev.recovered_state
    run.read_only = prev.read_only
    run.updated_at = prev.updated_at
    run.ended_at = prev.ended_at
    return false, perr
  end
  return true, nil
end

---@param ws_id? string
function M.flush(ws_id)
  if type(ws_id) == "string" and ws_id ~= "" then
    local ws = workspace.get(ws_id)
    if ws and ws.store then
      ws.store:flush()
    end
    return
  end
  for _, ws in ipairs(workspace.list()) do
    if ws.store then
      ws.store:flush()
    end
  end
end

local function safe_unopened_ws_id(raw_id)
  if raw_id and workspace.get(raw_id) == nil then
    return raw_id
  end
  return nil
end

local function normalize_restored_run(exec_ws, run_id, raw, opts)
  opts = opts or {}
  local raw_source_id = trim_non_empty(raw.source_workspace_id)
  local raw_exec_id = trim_non_empty(raw.execution_workspace_id)
  local norm_source_root = normalize_opt_path(raw.source_workspace_root)

  local exec_ws_id
  local exec_ws_root
  local source_ws_id
  local source_ws_root = norm_source_root

  if exec_ws then
    exec_ws_id = exec_ws.id
    exec_ws_root = util.normalize_path(exec_ws.root)
    if norm_source_root then
      if util.path_eq(norm_source_root, exec_ws.root) then
        source_ws_id = exec_ws.id
        source_ws_root = nil
      else
        local open_source = find_workspace_by_root(norm_source_root)
        -- Avoid binding an unopened source workspace's stale session ID to an open workspace.
        source_ws_id = open_source and open_source.id or safe_unopened_ws_id(raw_source_id)
      end
    elseif not raw_source_id or raw_source_id == raw_exec_id then
      source_ws_id = exec_ws.id
    else
      source_ws_id = safe_unopened_ws_id(raw_source_id)
    end
  else
    exec_ws_root = normalize_opt_path(opts.exec_root)
      or normalize_opt_path(raw.execution_workspace_root)
    -- Avoid binding an unopened worktree's stale session ID to a different open workspace.
    exec_ws_id = safe_unopened_ws_id(raw_exec_id)
    source_ws_id = opts.source_ws and opts.source_ws.id or safe_unopened_ws_id(raw_source_id)
    source_ws_root = opts.source_ws and util.normalize_path(opts.source_ws.root) or norm_source_root
  end

  local raw_status = trim_non_empty(raw.status)
  local status = (raw_status and budget.STATUSES[raw_status]) and raw_status or "failed"

  return {
    run_id = run_id,
    provider = trim_non_empty(raw.provider) or "pide",
    requested_provider = trim_non_empty(raw.requested_provider),
    fallback_notice = trim_non_empty(raw.fallback_notice),
    role = trim_non_empty(raw.role) or "worker",
    status = status,
    partial = nil_if_json_null(raw.partial),
    orphaned = nil_if_json_null(raw.orphaned),
    reason = trim_non_empty(raw.reason),
    recovered_state = trim_non_empty(raw.recovered_state),
    read_only = nil_if_json_null(raw.read_only),
    parent_thread_id = trim_non_empty(raw.parent_thread_id),
    child_thread_id = trim_non_empty(raw.child_thread_id),
    source_workspace_id = source_ws_id,
    source_workspace_root = source_ws_root,
    execution_workspace_id = exec_ws_id,
    execution_workspace_root = exec_ws_root,
    workspace_resolution = type(raw.workspace_resolution) == "table" and vim.deepcopy(
      raw.workspace_resolution
    ) or nil,
    depth = tonumber(raw.depth) or 1,
    parent_run_id = trim_non_empty(raw.parent_run_id),
    session_file = trim_non_empty(raw.session_file),
    pid = nil_if_json_null(raw.pid),
    pgid = nil_if_json_null(raw.pgid),
    host = trim_non_empty(raw.host),
    start_token = trim_non_empty(raw.start_token),
    budget = serialize_budget(raw.budget) or {},
    dedupe_key = trim_non_empty(raw.dedupe_key),
    result = serialize_result(raw.result),
    created_at = tonumber(raw.created_at) or os.time(),
    updated_at = tonumber(raw.updated_at) or os.time(),
    ended_at = nil_if_json_null(raw.ended_at),
  }
end

local function reconcile_run_record(run)
  if budget.is_terminal_status(run.status) then
    run.read_only = true
    return false
  end

  local probe = M.probe_run_process(run)
  if probe.alive then
    if run.recovered_state ~= "detached_running" or run.read_only ~= true then
      run.recovered_state = "detached_running"
      run.read_only = true
      return true
    end
    return false
  end

  local now = os.time()
  run.status = "failed"
  run.partial = true
  run.reason = "incomplete_after_restart"
  run.recovered_state = "incomplete"
  run.read_only = true
  run.updated_at = now
  run.ended_at = run.ended_at or now
  return true
end

local function sorted_run_ids(runs_map)
  local ids = {}
  for id, item in pairs(runs_map) do
    if type(id) == "string" and id ~= "" and type(item) == "table" then
      table.insert(ids, id)
    end
  end
  table.sort(ids, function(a, b)
    local ca = tonumber(runs_map[a].created_at) or 0
    local cb = tonumber(runs_map[b].created_at) or 0
    if ca ~= cb then
      return ca < cb
    end
    return a < b
  end)
  return ids
end

local function reconcile_exec_runs(exec_ws, is_live_run)
  local saved, read_err, status = exec_ws.store:read_json(RUNS_FILE, nil)
  if read_err then
    return {}, nil, read_err
  end
  local raw_runs, dec_err = decode_runs_map(saved, status, RUNS_FILE)
  if not raw_runs then
    return {}, nil, dec_err
  end
  if status == "missing" then
    return {}, {}, nil
  end

  local read_only = workspace.is_read_only(exec_ws)
  local exec_runs_map = {}
  local restored = {}
  local runs_dirty = false

  for _, run_id in ipairs(sorted_run_ids(raw_runs)) do
    local raw = raw_runs[run_id]
    if is_live_run(run_id) then
      local live = registry.get(run_id)
      if live then
        exec_runs_map[run_id] = M.serialize_run(live)
        table.insert(restored, live)
      end
    else
      local run = normalize_restored_run(exec_ws, run_id, raw)
      if reconcile_run_record(run) then
        runs_dirty = true
      end
      registry.put(run)
      exec_runs_map[run_id] = M.serialize_run(run)
      table.insert(restored, run)
    end
  end

  if runs_dirty and not read_only then
    exec_ws.store:write_json(RUNS_FILE, {
      version = SCHEMA_VERSION,
      runs = encode_runs_map(exec_runs_map),
    })
  end

  return restored, exec_runs_map, nil
end

local function peek_disk_runs(exec_root)
  local runs_path = exec_root .. "/.pide/" .. RUNS_FILE
  local stat, _, stat_code = vim.uv.fs_stat(runs_path)
  if not stat then
    if stat_code == "ENOENT" and not vim.uv.fs_lstat(runs_path) then
      return nil, "missing"
    end
    return nil, "read_error"
  end
  if stat.type ~= "file" then
    return nil, "read_error"
  end
  local f = io.open(runs_path, "rb")
  if not f then
    return nil, "read_error"
  end
  local raw = f:read("*a")
  f:close()
  if type(raw) ~= "string" then
    return nil, "read_error"
  end
  if vim.trim(raw) == "" then
    return nil, "empty"
  end
  local ok, data = pcall(vim.json.decode, raw)
  if not ok then
    return nil, "corrupt"
  end
  local runs_map, dec_err = decode_runs_map(data, "ok", RUNS_FILE)
  if not runs_map then
    if dec_err and dec_err:find("unsupported", 1, true) then
      return nil, "unsupported_version"
    end
    return nil, "corrupt"
  end
  return runs_map, nil
end

local function restore_peeked_run(id, raw_run, norm_exec_root, source_ws, is_live_run, expected)
  if is_live_run(id) and registry.get(id) then
    expected[id] = M.build_index_entry(registry.get(id), norm_exec_root)
    return
  end
  local run = normalize_restored_run(nil, id, raw_run, {
    exec_root = norm_exec_root,
    source_ws = source_ws,
  })
  reconcile_run_record(run)
  registry.put(run)
  expected[id] = M.build_index_entry(run, norm_exec_root)
end

local function reconcile_source_index(source_ws, is_live_run, preserve_roots)
  local expected = {}
  for _, run in ipairs(registry.list(source_ws.id)) do
    if run.source_workspace_id == source_ws.id then
      expected[run.run_id] = M.build_index_entry(run)
    end
  end

  local raw_idx, idx_err, status = source_ws.store:read_json(RUNS_INDEX_FILE, nil)
  if idx_err then
    return false, idx_err
  end
  local disk_runs, dec_err = decode_runs_map(raw_idx, status, RUNS_INDEX_FILE)
  if not disk_runs then
    return false, dec_err
  end

  if status ~= "missing" then
    local peek_cache = {}
    local peek_roots = {}
    local function get_peek(norm_exec_root)
      local key = root_key(norm_exec_root)
      local cached = peek_cache[key]
      if not cached then
        local runs_map, peek_err = peek_disk_runs(norm_exec_root)
        cached = { root = norm_exec_root, runs = runs_map, err = peek_err }
        peek_cache[key] = cached
        table.insert(peek_roots, key)
      end
      return cached
    end

    for _, id in ipairs(sorted_run_ids(disk_runs)) do
      local entry = disk_runs[id]
      local norm_exec_root = normalize_opt_path(entry.execution_workspace_root)
      local target_exec_id = trim_non_empty(entry.execution_workspace_id)
      if norm_exec_root then
        local exec_key = root_key(norm_exec_root)
        if preserve_roots and exec_key and preserve_roots[exec_key] then
          if expected[id] == nil then
            expected[id] = entry
          end
        elseif
          not util.path_eq(norm_exec_root, source_ws.root)
          and not find_workspace_by_root(norm_exec_root)
        then
          local cached = get_peek(norm_exec_root)
          if expected[id] == nil then
            if cached.err == nil then
              local raw_run = cached.runs[id]
              if type(raw_run) == "table" then
                local raw_src_root = normalize_opt_path(raw_run.source_workspace_root)
                if not raw_src_root or util.path_eq(raw_src_root, source_ws.root) then
                  restore_peeked_run(id, raw_run, norm_exec_root, source_ws, is_live_run, expected)
                end
              end
            elseif
              cached.err == "corrupt"
              or cached.err == "unsupported_version"
              or cached.err == "read_error"
            then
              expected[id] = entry
            end
          end
        end
      elseif expected[id] == nil and target_exec_id then
        local target_ws = workspace.get(target_exec_id)
        if target_ws then
          local target_key = root_key(target_ws.root)
          if preserve_roots and target_key and preserve_roots[target_key] then
            expected[id] = entry
          end
        elseif target_exec_id ~= source_ws.id then
          expected[id] = entry
        end
      end
    end

    -- Rebuild runs synced to an unopened worktree's runs.json before runs-index.json flushed.
    for _, key in ipairs(peek_roots) do
      local cached = peek_cache[key]
      if cached.err == nil then
        for _, peek_id in ipairs(sorted_run_ids(cached.runs)) do
          if expected[peek_id] == nil then
            local raw_run = cached.runs[peek_id]
            local raw_src_root = normalize_opt_path(raw_run.source_workspace_root)
            if raw_src_root and util.path_eq(raw_src_root, source_ws.root) then
              restore_peeked_run(peek_id, raw_run, cached.root, source_ws, is_live_run, expected)
            end
          end
        end
      end
    end
  end

  if workspace.is_read_only(source_ws) then
    index_cache[source_ws.id] = vim.deepcopy(expected)
    return true, nil
  end

  local has_expected = next(expected) ~= nil
  local needs_write = (status ~= "missing" and not vim.deep_equal(disk_runs, expected))
    or (status == "missing" and has_expected)

  if needs_write then
    local ok_write, write_err = write_source_index(source_ws, expected, true)
    if not ok_write then
      return false, write_err
    end
  else
    index_cache[source_ws.id] = vim.deepcopy(expected)
  end
  return true, nil
end

local function exec_runs_reference_source(other_ws, source_ws)
  local saved = other_ws.store:read_json(RUNS_FILE, nil)
  if type(saved) ~= "table" or type(saved.runs) ~= "table" then
    return false
  end
  for _, raw in pairs(saved.runs) do
    if type(raw) == "table" then
      local src_root = normalize_opt_path(raw.source_workspace_root)
      if src_root then
        if util.path_eq(src_root, source_ws.root) then
          return true
        end
      else
        local src_id = trim_non_empty(raw.source_workspace_id)
        if src_id == source_ws.id then
          return true
        end
      end
    end
  end
  return false
end

local function collect_indexed_open_exec_workspaces(source_ws)
  local out = {}
  local raw_idx = source_ws.store:read_json(RUNS_INDEX_FILE, nil)
  if type(raw_idx) ~= "table" or type(raw_idx.runs) ~= "table" then
    return out
  end
  for _, entry in pairs(raw_idx.runs) do
    if type(entry) == "table" then
      local norm_exec_root = normalize_opt_path(entry.execution_workspace_root)
      if norm_exec_root and not util.path_eq(norm_exec_root, source_ws.root) then
        local open_ws = find_workspace_by_root(norm_exec_root)
        if open_ws and open_ws.id ~= source_ws.id then
          out[open_ws.id] = open_ws
        end
      end
    end
  end
  return out
end

local function build_preserve_roots(reconciled_roots)
  local preserve = {}
  for _, open_ws in ipairs(workspace.list()) do
    local key = root_key(open_ws.root)
    if key and not reconciled_roots[key] then
      preserve[key] = true
    end
  end
  return preserve
end

---@param ws_or_id table|string|nil
---@return string|nil
function M.load_error(ws_or_id)
  local ws = type(ws_or_id) == "string" and workspace.get(ws_or_id) or ws_or_id
  if type(ws) ~= "table" or not ws.store then
    return nil
  end
  local cached = loaded_stores[ws.store]
  if cached and not cached.ok then
    return cached.err
  end
  return nil
end

---@param ws_or_id table|string
---@param opts? { is_live_run?: fun(run_id: string): boolean }
---@return table[], string|nil
function M.restore_workspace(ws_or_id, opts)
  local ws = type(ws_or_id) == "string" and workspace.get(ws_or_id) or ws_or_id
  if type(ws) ~= "table" or not ws.store then
    return {}, "invalid workspace"
  end

  local cached = loaded_stores[ws.store]
  if cached then
    if not cached.ok then
      return cached.restored or {}, cached.err
    end
    return registry.list(ws.id), nil
  end

  local is_live_run = (opts and type(opts.is_live_run) == "function") and opts.is_live_run
    or function()
      return false
    end

  local restored, _, err = reconcile_exec_runs(ws, is_live_run)
  if err then
    loaded_stores[ws.store] = { ok = false, err = err, restored = {} }
    return {}, err
  end

  local reconciled_roots = {}
  local failed_roots = {}
  local ws_key = root_key(ws.root)
  if ws_key then
    reconciled_roots[ws_key] = true
  end

  local related_exec = collect_indexed_open_exec_workspaces(ws)
  for _, other_ws in ipairs(workspace.list()) do
    if other_ws.id ~= ws.id and other_ws.store and exec_runs_reference_source(other_ws, ws) then
      related_exec[other_ws.id] = other_ws
    end
  end
  for _, other_ws in pairs(related_exec) do
    local other_key = root_key(other_ws.root)
    if other_ws.store then
      local _, _, other_err = reconcile_exec_runs(other_ws, is_live_run)
      if other_key then
        if other_err then
          failed_roots[other_key] = true
        else
          reconciled_roots[other_key] = true
        end
      end
    end
  end

  local _, idx_err = reconcile_source_index(ws, is_live_run, build_preserve_roots(reconciled_roots))

  local external_sources = {}
  for _, run in ipairs(restored) do
    if run.source_workspace_id ~= ws.id then
      local src_ws = resolve_source_workspace(run)
      if src_ws and src_ws.id ~= ws.id then
        external_sources[src_ws.id] = src_ws
      end
    end
  end
  for _, src_ws in pairs(external_sources) do
    local src_key = root_key(src_ws.root)
    if src_ws.store and src_key and not reconciled_roots[src_key] and not failed_roots[src_key] then
      local _, _, src_err = reconcile_exec_runs(src_ws, is_live_run)
      if src_err then
        failed_roots[src_key] = true
      else
        reconciled_roots[src_key] = true
      end
    end
    reconcile_source_index(src_ws, is_live_run, build_preserve_roots(reconciled_roots))
  end

  if idx_err then
    loaded_stores[ws.store] = { ok = false, err = idx_err, restored = restored }
  else
    loaded_stores[ws.store] = { ok = true, err = nil }
  end
  return restored, idx_err
end

function M.reset()
  index_cache = {}
  loaded_stores = setmetatable({}, { __mode = "k" })
end

return M
