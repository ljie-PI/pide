--- Read-only Pi session JSONL discovery, parsing, latest labels, and ancestor path tracing.
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local function is_json_nil(value)
  return value == nil or value == vim.NIL
end

---@param value any
---@return string|nil|false
local function normalize_parent_id(value)
  if is_json_nil(value) then
    return nil
  end
  return util.non_empty(value) or false
end

local function sessions_dir_for_root(root)
  if not util.non_empty(root) then
    return nil
  end
  local clean = root:gsub("\\", "/")
  if clean == "/" or clean:match("^%a:/$") then
    return clean .. ".pide/sessions"
  end
  clean = clean:gsub("/+$", "")
  return clean .. "/.pide/sessions"
end

---@param session_dir string
---@param session_id string
---@return string|nil
local function find_session_file_by_id(session_dir, session_id)
  if not util.non_empty(session_id) or not util.non_empty(session_dir) then
    return nil
  end
  if vim.fn.isdirectory(session_dir) ~= 1 then
    return nil
  end
  local files = vim.fn.globpath(session_dir, "*.jsonl", false, true)
  table.sort(files)
  for _, raw_path in ipairs(files) do
    local path = (raw_path:gsub("\\", "/"))
    local base = vim.fn.fnamemodify(path, ":t")
    if base:find(session_id, 1, true) and vim.fn.filereadable(path) == 1 then
      return path
    end
  end
  for _, raw_path in ipairs(files) do
    local path = (raw_path:gsub("\\", "/"))
    if vim.fn.filereadable(path) == 1 then
      local first = vim.fn.readfile(path, "", 1)[1]
      if util.non_empty(first) then
        local ok, hdr = pcall(vim.json.decode, first)
        if ok and type(hdr) == "table" and hdr.type == "session" and hdr.id == session_id then
          return path
        end
      end
    end
  end
  return nil
end

---@class PideResolveSessionFileOpts
---@field session_file? string
---@field ws? table
---@field allow_unreadable? boolean

--- Locate a Thread's session JSONL across explicit paths and same-project workspaces.
---@param source table|nil
---@param opts? PideResolveSessionFileOpts
---@return string|nil
function M.resolve_session_file(source, opts)
  opts = opts or {}
  local explicit = util.non_empty(opts.session_file)
  if explicit and vim.fn.filereadable(explicit) == 1 then
    return explicit
  end

  local src_file = type(source) == "table" and util.non_empty(source.session_file) or nil
  if src_file and vim.fn.filereadable(src_file) == 1 then
    return src_file
  end

  local session_id = type(source) == "table" and util.non_empty(source.backend_session_id) or nil
  if session_id then
    local ws = opts.ws
      or (
        type(source) == "table" and util.non_empty(source.ws_id) and workspace.get(source.ws_id)
        or nil
      )
    local dirs = {}
    local seen_dirs = {}
    local function add_dir(dir)
      if not util.non_empty(dir) then
        return
      end
      local key = util.normalize_path(dir)
      if not seen_dirs[key] then
        seen_dirs[key] = true
        table.insert(dirs, dir)
      end
    end

    if ws then
      add_dir(sessions_dir_for_root(ws.root))
    end

    local project_id = (ws and util.non_empty(ws.project_id))
      or (type(source) == "table" and util.non_empty(source.project_id))
      or nil
    if project_id then
      for _, other_ws in ipairs(workspace.list()) do
        if other_ws.project_id == project_id then
          add_dir(sessions_dir_for_root(other_ws.root))
        end
      end
    end

    for _, dir in ipairs(dirs) do
      local found = find_session_file_by_id(dir, session_id)
      if found then
        return found
      end
    end
  end

  if opts.allow_unreadable == true then
    return explicit or src_file
  end
  return nil
end

local function collect_latest_labels(entries)
  local latest = {}
  for _, entry in ipairs(entries) do
    if entry.type == "label" and util.non_empty(entry.targetId) then
      if util.non_empty(entry.label) then
        latest[entry.targetId] = {
          label = entry.label,
          timestamp = util.non_empty(entry.timestamp),
        }
      else
        latest[entry.targetId] = nil
      end
    end
  end
  return latest
end

--- Walk parentId links skipping `label` entries to locate the effective non-label ancestor.
---@param parsed table
---@param entry_id string|nil
---@return string|nil, string|nil
function M.resolve_non_label_ancestor(parsed, entry_id)
  local visited = {}
  local cur_id = entry_id
  while cur_id ~= nil do
    if cur_id == false or not util.non_empty(cur_id) then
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
    if entry.type ~= "label" then
      return entry.id, nil
    end
    cur_id = normalize_parent_id(entry.parentId)
  end
  return nil, nil
end

---@param parsed table
---@param candidate_id string|nil
---@return string|nil
function M.resolve_non_label_leaf(parsed, candidate_id)
  local resolved = M.resolve_non_label_ancestor(parsed, candidate_id)
  if resolved then
    return resolved
  end
  return parsed.latest_leaf_id
end

--- Walk raw parentId links (including intermediate labels) from `target_entry_id` to root.
---@param parsed table
---@param target_entry_id string
---@param opts? { label_error?: string }
---@return table[]|nil, string|nil
function M.trace_raw_chain(parsed, target_entry_id, opts)
  if not util.non_empty(target_entry_id) then
    return nil, "missing target entry_id"
  end
  local target = parsed.by_id[target_entry_id]
  if not target then
    return nil, "entry not found in session: " .. target_entry_id
  end
  if target.type == "label" then
    local msg = (opts and opts.label_error)
      or ("cannot trace canonical path from label entry: " .. target_entry_id)
    return nil, msg
  end

  local chain_rev = {}
  local visited = {}
  local cur_id = target_entry_id
  while cur_id ~= nil do
    if cur_id == false or not util.non_empty(cur_id) then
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
    cur_id = normalize_parent_id(entry.parentId)
  end

  local chain = {}
  for i = #chain_rev, 1, -1 do
    table.insert(chain, chain_rev[i])
  end
  return chain, nil
end

local function trace_canonical_chain(parsed, target_id)
  local raw_chain, err = M.trace_raw_chain(parsed, target_id)
  if not raw_chain then
    return nil, err
  end

  local canonical = {}
  local entry_ids = {}
  local labels = {}
  local prev_id = nil
  for _, orig in ipairs(raw_chain) do
    if orig.type ~= "label" then
      local copy = vim.deepcopy(orig)
      copy.parentId = prev_id
      table.insert(canonical, copy)
      table.insert(entry_ids, copy.id)
      local lbl = parsed.labels[copy.id]
      if lbl and util.non_empty(lbl.label) then
        labels[copy.id] = lbl.label
      end
      prev_id = copy.id
    end
  end

  return {
    entries = canonical,
    entry_ids = entry_ids,
    labels = labels,
  }, nil
end

local function compute_leaves(parsed)
  local has_child = {}
  local eff_parents = {}
  for _, entry in ipairs(parsed.non_label_entries) do
    if util.non_empty(entry.id) then
      local pid = M.resolve_non_label_ancestor(parsed, normalize_parent_id(entry.parentId))
      eff_parents[entry.id] = pid
      if util.non_empty(pid) then
        has_child[pid] = true
      end
    end
  end

  local leaves = {}
  for _, entry in ipairs(parsed.non_label_entries) do
    if util.non_empty(entry.id) and not has_child[entry.id] then
      local traced = trace_canonical_chain(parsed, entry.id)
      local lbl = parsed.labels[entry.id]
      table.insert(leaves, {
        entry_id = entry.id,
        parent_id = eff_parents[entry.id],
        type = entry.type,
        role = type(entry.message) == "table" and entry.message.role or nil,
        timestamp = util.non_empty(entry.timestamp),
        label = lbl and lbl.label or nil,
        depth = traced and #traced.entries or 0,
      })
    end
  end
  return leaves
end

--- Parse a Pi session JSONL file offline without spawning Pi or mutating the file.
---@param session_file string
---@return table|nil, string|nil
function M.parse_session(session_file)
  if not util.non_empty(session_file) or vim.fn.filereadable(session_file) ~= 1 then
    return nil, "session file not readable: " .. tostring(session_file)
  end
  local ok_read, lines = pcall(vim.fn.readfile, session_file)
  if not ok_read or type(lines) ~= "table" then
    return nil, "failed to read session file: " .. tostring(session_file)
  end

  local header = nil
  local entries = {}
  local non_label_entries = {}
  local by_id = {}
  local latest_leaf_id = nil

  for _, line in ipairs(lines) do
    local trimmed = vim.trim(line)
    if trimmed ~= "" then
      local ok_dec, obj = pcall(vim.json.decode, trimmed)
      if ok_dec and type(obj) == "table" then
        if obj.type == "session" then
          if header == nil then
            header = obj
          end
        else
          table.insert(entries, obj)
          if util.non_empty(obj.id) then
            by_id[obj.id] = obj
          end
          if obj.type ~= "label" then
            table.insert(non_label_entries, obj)
            if util.non_empty(obj.id) then
              latest_leaf_id = obj.id
            end
          end
        end
      end
    end
  end

  local parsed = {
    session_file = session_file,
    header = header,
    session_id = header and util.non_empty(header.id) or nil,
    version = header and header.version or nil,
    cwd = header and util.non_empty(header.cwd) or nil,
    parent_session = header and util.non_empty(header.parentSession) or nil,
    entries = entries,
    non_label_entries = non_label_entries,
    by_id = by_id,
    labels = collect_latest_labels(entries),
    latest_leaf_id = latest_leaf_id,
    leaves = {},
  }
  parsed.leaves = compute_leaves(parsed)
  return parsed, nil
end

local function ensure_parsed(parsed_or_path)
  if type(parsed_or_path) == "string" then
    return M.parse_session(parsed_or_path)
  end
  if type(parsed_or_path) == "table" and type(parsed_or_path.by_id) == "table" then
    return parsed_or_path, nil
  end
  return nil, "invalid session input: expected session_file path or parsed session"
end

---@param parsed_or_path string|table
---@return table[]|nil, string|nil
function M.list_branch_leaves(parsed_or_path)
  local parsed, err = ensure_parsed(parsed_or_path)
  if not parsed then
    return nil, err
  end
  return vim.deepcopy(parsed.leaves), nil
end

--- Trace canonical non-label entry path from `cutoff_entry_id or branch_leaf_entry_id or latest`
--- back to root (`parentId == nil`).
---@param parsed_or_path string|table
---@param opts? { branch_leaf_entry_id?: string, cutoff_entry_id?: string }
---@return table|nil, string|nil
function M.trace_path(parsed_or_path, opts)
  opts = opts or {}
  local parsed, parse_err = ensure_parsed(parsed_or_path)
  if not parsed then
    return nil, parse_err
  end

  local function build_trace_result(traced, leaf_id, cutoff_id, truncated)
    local entries = traced and traced.entries or {}
    local entry_ids = traced and traced.entry_ids or {}
    return {
      entries = entries,
      entry_ids = entry_ids,
      root_entry_id = entry_ids[1],
      effective_entry_id = entry_ids[#entry_ids],
      branch_leaf_entry_id = leaf_id,
      cutoff_entry_id = cutoff_id,
      truncated = truncated == true,
      labels = traced and traced.labels or {},
    },
      nil
  end

  local branch_leaf = util.non_empty(opts.branch_leaf_entry_id)
  local cutoff = util.non_empty(opts.cutoff_entry_id)

  if cutoff then
    local cut_entry = parsed.by_id[cutoff]
    if not cut_entry then
      return nil, "cutoff entry not found in session: " .. cutoff
    end
    if cut_entry.type == "label" then
      return nil, "cannot use label entry as cutoff: " .. cutoff
    end
  end

  if branch_leaf then
    if not parsed.by_id[branch_leaf] then
      return nil, "entry not found in session: " .. branch_leaf
    end
    local resolved_leaf, leaf_err = M.resolve_non_label_ancestor(parsed, branch_leaf)
    if not resolved_leaf then
      return nil, leaf_err or ("branch leaf resolves to no non-label entry: " .. branch_leaf)
    end
    local traced, err = trace_canonical_chain(parsed, resolved_leaf)
    if not traced then
      return nil, err
    end
    if cutoff then
      local cut_idx = nil
      for i, eid in ipairs(traced.entry_ids) do
        if eid == cutoff then
          cut_idx = i
          break
        end
      end
      if not cut_idx then
        return nil, string.format("cutoff_entry_id %s is not on branch %s", cutoff, branch_leaf)
      end
      local entries = {}
      local entry_ids = {}
      local labels = {}
      for i = 1, cut_idx do
        local e = traced.entries[i]
        table.insert(entries, e)
        table.insert(entry_ids, e.id)
        if traced.labels[e.id] then
          labels[e.id] = traced.labels[e.id]
        end
      end
      traced = {
        entries = entries,
        entry_ids = entry_ids,
        labels = labels,
      }
    end
    local effective_id = traced.entry_ids[#traced.entry_ids]
    return build_trace_result(
      traced,
      resolved_leaf,
      cutoff,
      cutoff ~= nil and effective_id ~= resolved_leaf
    )
  end

  if cutoff then
    local traced, err = trace_canonical_chain(parsed, cutoff)
    if not traced then
      return nil, err
    end
    local effective_id = traced.entry_ids[#traced.entry_ids]
    return build_trace_result(traced, nil, cutoff, effective_id ~= parsed.latest_leaf_id)
  end

  if not parsed.latest_leaf_id then
    return build_trace_result(nil, nil, nil, false)
  end

  local traced, err = trace_canonical_chain(parsed, parsed.latest_leaf_id)
  if not traced then
    return nil, err
  end
  return build_trace_result(traced, parsed.latest_leaf_id, nil, false)
end

return M
