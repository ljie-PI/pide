--- Explicit Thread Fork (current and historical nodes) via offline JSONL session truncation.
local transcript = require("pide.thread.transcript")
local workspace = require("pide.workspace")

local uv = vim.uv

local M = {}

M.RUNNING_FORK_ERR = "cannot fork while source thread is running; wait or stop first"

local function is_non_empty_string(value)
  return type(value) == "string" and value ~= ""
end

local function is_json_nil(value)
  return value == nil or value == vim.NIL
end

local function generate_uuid()
  local bytes = assert(uv.random(16), "failed to generate random bytes for session UUID")
  local b = { bytes:byte(1, 16) }
  b[7] = (b[7] % 16) + 0x40
  b[9] = (b[9] % 64) + 0x80
  return string.format(
    "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
    b[1],
    b[2],
    b[3],
    b[4],
    b[5],
    b[6],
    b[7],
    b[8],
    b[9],
    b[10],
    b[11],
    b[12],
    b[13],
    b[14],
    b[15],
    b[16]
  )
end

local function generate_entry_id(used_ids)
  for _ = 1, 64 do
    local bytes = assert(uv.random(4), "failed to generate random bytes for entry id")
    local b1, b2, b3, b4 = bytes:byte(1, 4)
    local id = string.format("%02x%02x%02x%02x", b1, b2, b3, b4)
    if not used_ids[id] then
      used_ids[id] = true
      return id
    end
  end
  local fallback = generate_uuid()
  used_ids[fallback] = true
  return fallback
end

local function format_timestamps()
  local now = os.time()
  return os.date("!%Y-%m-%dT%H:%M:%SZ", now), os.date("!%Y-%m-%dT%H-%M-%SZ", now)
end

local function write_jsonl_atomic(target_ws, rel_path, lines)
  local content = table.concat(lines, "\n") .. "\n"
  local ok_write, write_err = target_ws.store:write_text(rel_path, content, { sync = true })
  if not ok_write then
    return false, "failed to write forked session file: " .. tostring(write_err)
  end
  return true, nil
end

---@param source table
---@return string|nil
function M.resolve_fork_entry_id(source)
  if is_non_empty_string(source.leaf_entry_id) then
    return source.leaf_entry_id
  end
  local msgs = source.messages or {}
  for i = #msgs, 1, -1 do
    local eid = msgs[i] and msgs[i].entry_id or nil
    if is_non_empty_string(eid) then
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

local function find_session_file_by_id(session_dir, session_id)
  if not is_non_empty_string(session_id) then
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
      if is_non_empty_string(first) then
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
  if is_non_empty_string(source.session_file) and vim.fn.filereadable(source.session_file) == 1 then
    return source.session_file
  end
  return find_session_file_by_id(ws.root .. "/.pide/sessions", source.backend_session_id)
end

local function read_session_jsonl(path)
  if not is_non_empty_string(path) or vim.fn.filereadable(path) ~= 1 then
    return nil, "session file not readable: " .. tostring(path)
  end
  local ok_read, lines = pcall(vim.fn.readfile, path)
  if not ok_read or type(lines) ~= "table" then
    return nil, "failed to read session file: " .. tostring(path)
  end

  local entries = {}
  local by_id = {}
  for _, line in ipairs(lines) do
    local trimmed = vim.trim(line)
    if trimmed ~= "" then
      local ok_dec, obj = pcall(vim.json.decode, trimmed)
      if ok_dec and type(obj) == "table" and obj.type ~= "session" then
        table.insert(entries, obj)
        if is_non_empty_string(obj.id) then
          by_id[obj.id] = obj
        end
      end
    end
  end

  return {
    entries = entries,
    by_id = by_id,
  }, nil
end

local function collect_latest_labels(entries)
  local latest = {}
  for _, entry in ipairs(entries) do
    if entry.type == "label" and is_non_empty_string(entry.targetId) then
      if is_non_empty_string(entry.label) then
        latest[entry.targetId] = {
          label = entry.label,
          timestamp = is_non_empty_string(entry.timestamp) and entry.timestamp or nil,
        }
      else
        latest[entry.targetId] = nil
      end
    end
  end
  return latest
end

local function find_default_leaf_id(entries)
  for i = #entries, 1, -1 do
    local entry = entries[i]
    if entry.type ~= "label" and is_non_empty_string(entry.id) then
      return entry.id
    end
  end
  return nil
end

local function resolve_non_label_leaf(parsed, candidate_id)
  local visited = {}
  local cur_id = candidate_id
  while is_non_empty_string(cur_id) do
    if visited[cur_id] then
      break
    end
    visited[cur_id] = true
    local entry = parsed.by_id[cur_id]
    if not entry then
      break
    end
    if entry.type ~= "label" then
      return cur_id
    end
    cur_id = not is_json_nil(entry.parentId) and entry.parentId or nil
  end
  return find_default_leaf_id(parsed.entries)
end

local function resolve_non_label_ancestor(parsed, entry_id)
  local visited = {}
  local cur_id = entry_id
  while is_non_empty_string(cur_id) do
    if visited[cur_id] then
      return nil
    end
    visited[cur_id] = true
    local entry = parsed.by_id[cur_id]
    if not entry then
      return nil
    end
    if entry.type ~= "label" then
      return entry.id
    end
    cur_id = not is_json_nil(entry.parentId) and entry.parentId or nil
  end
  return nil
end

local function trace_chain(parsed, target_entry_id)
  if not is_non_empty_string(target_entry_id) then
    return nil, "missing target entry_id"
  end
  local target = parsed.by_id[target_entry_id]
  if not target then
    return nil, "entry not found in session: " .. target_entry_id
  end
  if target.type == "label" then
    return nil, "cannot fork from label entry: " .. target_entry_id
  end

  local chain_rev = {}
  local visited = {}
  local cur_id = target_entry_id
  while not is_json_nil(cur_id) do
    if not is_non_empty_string(cur_id) then
      return nil, "invalid parentId in session chain"
    end
    if visited[cur_id] then
      return nil, "cycle detected in session entry chain"
    end
    visited[cur_id] = true
    local entry = parsed.by_id[cur_id]
    if not entry then
      return nil, "broken parentId chain: missing entry " .. cur_id
    end
    table.insert(chain_rev, entry)
    cur_id = entry.parentId
  end

  local chain = {}
  for i = #chain_rev, 1, -1 do
    table.insert(chain, chain_rev[i])
  end
  return chain, nil
end

local function truncate_session_jsonl(
  source_session_file,
  target_entry_id,
  target_ws,
  explicit_target
)
  local parsed, read_err = read_session_jsonl(source_session_file)
  if not parsed then
    return nil, read_err
  end

  local effective_target_id
  if explicit_target then
    effective_target_id = target_entry_id
  else
    effective_target_id = resolve_non_label_leaf(parsed, target_entry_id)
  end

  local ws_root = target_ws.root
  local iso_ts, file_ts = format_timestamps()
  local new_uuid = generate_uuid()
  local header = {
    type = "session",
    version = 3,
    id = new_uuid,
    timestamp = iso_ts,
    cwd = ws_root,
    parentSession = source_session_file,
  }
  local rel_path = string.format("sessions/%s_%s.jsonl", file_ts, new_uuid)
  local out_path = string.format("%s/.pide/%s", ws_root, rel_path)

  if effective_target_id == nil and not explicit_target and #parsed.entries == 0 then
    local ok_w, w_err = write_jsonl_atomic(target_ws, rel_path, { vim.json.encode(header) })
    if not ok_w then
      return nil, w_err
    end
    return {
      session_id = new_uuid,
      session_file = out_path,
      entries = {},
      leaf_id = nil,
      fork_entry_id = nil,
    },
      nil
  end

  local chain, chain_err = trace_chain(parsed, effective_target_id)
  if not chain then
    return nil, chain_err
  end

  -- Map each filtered label in the chain to the next kept entry for compaction remapping.
  local next_kept_id = nil
  local label_remap = {}
  for i = #chain, 1, -1 do
    local entry = chain[i]
    if entry.type == "label" then
      if next_kept_id ~= nil then
        label_remap[entry.id] = next_kept_id
      end
    else
      next_kept_id = entry.id
    end
  end

  local kept = {}
  local used_ids = {}
  local prev_id = vim.NIL
  for _, orig in ipairs(chain) do
    if orig.type ~= "label" then
      local entry = vim.deepcopy(orig)
      entry.parentId = prev_id
      if entry.type == "compaction" and is_non_empty_string(entry.firstKeptEntryId) then
        local remapped = label_remap[entry.firstKeptEntryId]
        if remapped then
          entry.firstKeptEntryId = remapped
        end
      end
      table.insert(kept, entry)
      used_ids[entry.id] = true
      prev_id = entry.id
    end
  end

  local latest_labels = collect_latest_labels(parsed.entries)
  local out_entries = {}
  for _, entry in ipairs(kept) do
    table.insert(out_entries, entry)
  end
  for _, entry in ipairs(kept) do
    local lbl = latest_labels[entry.id]
    if lbl and is_non_empty_string(lbl.label) then
      local lid = generate_entry_id(used_ids)
      local label_entry = {
        type = "label",
        id = lid,
        parentId = prev_id,
        timestamp = lbl.timestamp or iso_ts,
        targetId = entry.id,
        label = lbl.label,
      }
      table.insert(out_entries, label_entry)
      prev_id = lid
    end
  end

  local lines = { vim.json.encode(header) }
  for _, entry in ipairs(out_entries) do
    table.insert(lines, vim.json.encode(entry))
  end

  local ok_w, w_err = write_jsonl_atomic(target_ws, rel_path, lines)
  if not ok_w then
    return nil, w_err
  end

  local leaf_id = #out_entries > 0 and out_entries[#out_entries].id or nil
  return {
    session_id = new_uuid,
    session_file = out_path,
    entries = out_entries,
    leaf_id = leaf_id,
    fork_entry_id = effective_target_id,
  },
    nil
end

local function slice_chain_to_entry(chain, entry_id)
  if not is_non_empty_string(entry_id) then
    return chain
  end
  for i, entry in ipairs(chain) do
    if entry.id == entry_id then
      local sliced = {}
      for j = 1, i do
        sliced[j] = chain[j]
      end
      return sliced
    end
  end
  return nil
end

local function normalize_chain_messages(chain, latest_labels, source_session_file)
  local messages = {}
  for _, entry in ipairs(chain) do
    local msg = transcript.normalize_entry_message(entry, source_session_file)
    if msg then
      local lbl = latest_labels[entry.id]
      if lbl and is_non_empty_string(lbl.label) then
        msg.label = lbl.label
      end
      table.insert(messages, msg)
    end
  end
  return messages
end

--- Read local session JSONL messages offline without spawning Pi.
--- Advances past `source.leaf_entry_id` only when the latest entry descends from it.
---@param ws table
---@param source table
---@return table[]|nil messages, string|nil leaf_id, string|nil session_file
function M.read_local_session_messages(ws, source)
  if type(ws) ~= "table" or type(source) ~= "table" then
    return nil, nil, nil
  end
  local session_file = resolve_source_session_file(ws, source)
  if not session_file then
    return nil, nil, nil
  end
  local parsed = read_session_jsonl(session_file)
  if not parsed or #parsed.entries == 0 then
    return nil, nil, session_file
  end
  local saved_leaf = resolve_non_label_ancestor(parsed, M.resolve_fork_entry_id(source))
  local latest_leaf = find_default_leaf_id(parsed.entries)
  local target_leaf = saved_leaf or latest_leaf
  if saved_leaf and latest_leaf and saved_leaf ~= latest_leaf then
    local latest_chain = trace_chain(parsed, latest_leaf)
    if latest_chain then
      for _, entry in ipairs(latest_chain) do
        if entry.id == saved_leaf then
          target_leaf = latest_leaf
          break
        end
      end
    end
  end
  if not target_leaf then
    return nil, nil, session_file
  end
  local chain = trace_chain(parsed, target_leaf)
  if not chain then
    return nil, nil, session_file
  end
  return normalize_chain_messages(chain, collect_latest_labels(parsed.entries), session_file),
    target_leaf,
    session_file
end

--- Read ordered normalized message entries along a Thread's branch without spawning Pi.
---@param source table
---@param opts? { branch_leaf_id?: string, entry_id?: string }
---@return table[]
function M.get_history_entries(source, opts)
  if type(source) ~= "table" then
    return {}
  end
  opts = opts or {}
  local branch_leaf_id = is_non_empty_string(opts.branch_leaf_id) and opts.branch_leaf_id or nil
  local cutoff_entry_id = is_non_empty_string(opts.entry_id) and opts.entry_id or nil

  local ws = workspace.get(source.ws_id)
  local source_session_file = ws and resolve_source_session_file(ws, source) or nil
  if source_session_file then
    local parsed = read_session_jsonl(source_session_file)
    if parsed and #parsed.entries > 0 then
      local chain = nil
      if branch_leaf_id then
        local leaf_id = resolve_non_label_ancestor(parsed, branch_leaf_id)
        if leaf_id then
          local full_chain = trace_chain(parsed, leaf_id)
          if full_chain then
            if cutoff_entry_id then
              local cut_id = resolve_non_label_ancestor(parsed, cutoff_entry_id)
              chain = cut_id and slice_chain_to_entry(full_chain, cut_id) or nil
            else
              chain = full_chain
            end
          end
        end
      end
      if not chain and cutoff_entry_id then
        local cut_id = resolve_non_label_ancestor(parsed, cutoff_entry_id)
        if cut_id then
          chain = trace_chain(parsed, cut_id)
        end
      end
      if not chain and not branch_leaf_id and not cutoff_entry_id then
        local leaf_id = resolve_non_label_leaf(parsed, M.resolve_fork_entry_id(source))
        if leaf_id then
          chain = trace_chain(parsed, leaf_id)
        end
      end
      if chain then
        return normalize_chain_messages(
          chain,
          collect_latest_labels(parsed.entries),
          source_session_file
        )
      end
    end
  end

  local fallback = source.messages and vim.deepcopy(source.messages) or {}
  if cutoff_entry_id then
    for i, msg in ipairs(fallback) do
      if type(msg) == "table" and msg.entry_id == cutoff_entry_id then
        local sliced = {}
        for j = 1, i do
          sliced[j] = fallback[j]
        end
        return sliced
      end
    end
  end
  return fallback
end

--- List non-label branch leaves in a Thread's session JSONL offline without spawning Pi.
---@param source table
---@return table[]
function M.list_branches(source)
  if type(source) ~= "table" then
    return {}
  end
  local ws = workspace.get(source.ws_id)
  local source_session_file = ws and resolve_source_session_file(ws, source) or nil
  if source_session_file then
    local parsed = read_session_jsonl(source_session_file)
    if parsed and #parsed.entries > 0 then
      local latest_labels = collect_latest_labels(parsed.entries)
      local active_leaf = resolve_non_label_leaf(parsed, M.resolve_fork_entry_id(source))
      local has_child = {}
      local non_labels = {}
      for _, entry in ipairs(parsed.entries) do
        if entry.type ~= "label" and is_non_empty_string(entry.id) then
          table.insert(non_labels, entry)
          local pid = resolve_non_label_ancestor(
            parsed,
            not is_json_nil(entry.parentId) and entry.parentId or nil
          )
          if is_non_empty_string(pid) then
            has_child[pid] = true
          end
        end
      end

      local leaves = {}
      for _, entry in ipairs(non_labels) do
        if not has_child[entry.id] then
          local chain = trace_chain(parsed, entry.id) or {}
          local msgs = normalize_chain_messages(chain, latest_labels, source_session_file)
          local last_msg = msgs[#msgs]
          local lbl = latest_labels[entry.id]
          table.insert(leaves, {
            entry_id = entry.id,
            role = last_msg and last_msg.role or nil,
            text = last_msg and last_msg.text or "",
            label = lbl and lbl.label or (last_msg and last_msg.label or nil),
            depth = #msgs,
            is_active = entry.id == active_leaf,
          })
        end
      end
      return leaves
    end
  end

  local msgs = source.messages or {}
  if #msgs == 0 then
    return {}
  end
  local last = msgs[#msgs]
  return {
    {
      entry_id = M.resolve_fork_entry_id(source),
      role = last and last.role or nil,
      text = last and last.text or "",
      label = last and last.label or nil,
      depth = #msgs,
      is_active = true,
    },
  }
end

local function build_child_spec(source, opts, fork_entry_id, overrides)
  local is_merge = opts.origin == "merge"
  local provider, model, thinking
  if is_merge then
    provider = opts.provider
    model = opts.model
    thinking = opts.thinking
  else
    if opts.model ~= nil then
      model = opts.model
      provider = opts.provider
    else
      model = source.model
      provider = opts.provider or source.provider
    end
    thinking = opts.thinking or source.thinking
  end

  local handoff_context = source.handoff_context
  local plan = source.plan
  local composer_draft = source.composer_draft or ""
  local composer_refs = source.composer_refs or {}
  local draft_attachments = source.draft_attachments or {}
  if is_merge then
    handoff_context = opts.handoff_context
    plan = opts.plan
    composer_draft = opts.composer_draft or ""
    composer_refs = opts.composer_refs or {}
    draft_attachments = opts.draft_attachments or {}
  end

  local handoff_injected = nil
  if handoff_context ~= nil then
    if is_merge then
      handoff_injected = opts.handoff_injected == true
    else
      handoff_injected = source.handoff_injected == true
    end
  end

  -- `thread_store.build_thread` deep-copies messages, composer_refs, plan, parent_ids, and lineage.
  local spec = vim.tbl_extend("force", {
    id = opts.id,
    title = opts.title or (source.title .. " (fork)"),
    parent_id = source.id,
    parent_ids = opts.parent_ids or { source.id },
    fork_entry_id = fork_entry_id,
    entry_lineage = opts.entry_lineage or M.build_entry_lineage(source, fork_entry_id),
    origin = opts.origin or "fork",
    strategy = opts.strategy,
    source_refs = opts.source_refs,
    included_summary = opts.included_summary,
    target_workspace_id = opts.target_workspace_id,
    merge_record = opts.merge_record,
    provider = provider,
    model = model,
    thinking = thinking,
    messages = source.messages or {},
    composer_draft = composer_draft,
    composer_refs = composer_refs,
    draft_attachments = draft_attachments,
    plan = plan,
    handoff_context = handoff_context,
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
  local source_ws, source_err = workspace.resolve(source.ws_id, { allow_archived = true })
  if not source_ws then
    return nil, source_err
  end

  local target_id = source_ws.id
  if opts.target_ws_id ~= nil then
    target_id = opts.target_ws_id
  end
  local target_ws, target_err = workspace.resolve(target_id, { writable = true })
  if not target_ws then
    return nil, target_err
  end
  if target_ws.id ~= source_ws.id then
    local source_pid = source_ws.project_id or source.project_id
    if not is_non_empty_string(source_pid) or target_ws.project_id ~= source_pid then
      return nil, "Cross-project Fork is not supported"
    end
  end

  local requested_entry_id = opts.entry_id
  if requested_entry_id == nil then
    requested_entry_id = opts.from_entry_id
  end
  if requested_entry_id ~= nil and not is_non_empty_string(requested_entry_id) then
    return nil, "invalid entry_id"
  end

  local source_running = hooks.source_running == true
    or source.status == "running"
    or source.status == "needs_input"
  local explicit_session_file = is_non_empty_string(opts.source_session_file)
      and vim.fn.filereadable(opts.source_session_file) == 1
      and opts.source_session_file
    or nil
  local source_materialized = explicit_session_file ~= nil
    or is_non_empty_string(source.session_file)
    or is_non_empty_string(source.backend_session_id)

  -- Refuse forking a materialized session mid-turn while Pi is writing to it.
  if source_materialized and source_running then
    return nil, M.RUNNING_FORK_ERR
  end

  local source_session_file = explicit_session_file
    or (source_materialized and resolve_source_session_file(source_ws, source) or nil)

  if source_session_file then
    local target_entry_id = requested_entry_id or M.resolve_fork_entry_id(source)
    local truncated, err = truncate_session_jsonl(
      source_session_file,
      target_entry_id,
      target_ws,
      requested_entry_id ~= nil
    )
    if not truncated then
      return nil, err
    end

    local effective_fork_entry_id = truncated.fork_entry_id
    local spec = build_child_spec(source, opts, effective_fork_entry_id, {
      messages = {},
      backend_session_id = truncated.session_id,
      session_file = truncated.session_file,
      leaf_entry_id = truncated.leaf_id or effective_fork_entry_id,
    })

    local child, reg_err = hooks.register_thread(target_ws, spec, function(th, rt)
      transcript.apply_entries(th, rt.seen_entries, truncated.entries, truncated.leaf_id)
    end)
    if not child then
      if truncated.session_file then
        pcall(vim.uv.fs_unlink, truncated.session_file)
      end
      return nil, reg_err
    end
    return child, nil
  end

  if source_materialized then
    return nil, "source session file not found"
  end

  local fork_entry_id = M.resolve_fork_entry_id(source)
  local child_messages = source.messages or {}
  if requested_entry_id ~= nil then
    local cut_idx = nil
    for i, msg in ipairs(child_messages) do
      if type(msg) == "table" and msg.entry_id == requested_entry_id then
        cut_idx = i
        break
      end
    end
    if not cut_idx then
      return nil, "entry not found: " .. requested_entry_id
    end
    local sliced = {}
    for i = 1, cut_idx do
      sliced[i] = child_messages[i]
    end
    child_messages = sliced
    fork_entry_id = requested_entry_id
  end

  local spec = build_child_spec(source, opts, fork_entry_id, {
    messages = child_messages,
  })
  return hooks.register_thread(target_ws, spec)
end

return M
