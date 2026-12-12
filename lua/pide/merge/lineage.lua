--- Offline Pi 1.8.0 session JSONL lineage parser, LCP extractor, and lineage grouping.
local merge_sources = require("pide.merge.sources")
local workspace = require("pide.workspace")

local M = {}

local function is_non_empty_string(value)
  return type(value) == "string" and value ~= ""
end

local function is_json_nil(value)
  return value == nil or value == vim.NIL
end

---@return string|nil|false parent_id
local function normalize_parent_id(value)
  if is_json_nil(value) then
    return nil
  end
  if is_non_empty_string(value) then
    return value
  end
  return false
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

--- Walk parentId links skipping `label` entries to locate the effective non-label ancestor.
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
    cur_id = normalize_parent_id(entry.parentId)
  end
  return nil
end

local function trace_canonical_chain(parsed, target_id)
  if not is_non_empty_string(target_id) then
    return nil, "missing target entry_id"
  end
  local target = parsed.by_id[target_id]
  if not target then
    return nil, "entry not found in session: " .. target_id
  end
  if target.type == "label" then
    return nil, "cannot trace canonical path from label entry: " .. target_id
  end

  local chain_rev = {}
  local visited = {}
  local cur_id = target_id
  while cur_id ~= nil do
    if cur_id == false or not is_non_empty_string(cur_id) then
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

  local canonical = {}
  local entry_ids = {}
  local labels = {}
  local prev_id = nil
  for i = #chain_rev, 1, -1 do
    local orig = chain_rev[i]
    if orig.type ~= "label" then
      local copy = vim.deepcopy(orig)
      copy.parentId = prev_id
      table.insert(canonical, copy)
      table.insert(entry_ids, copy.id)
      local lbl = parsed.labels[copy.id]
      if lbl and is_non_empty_string(lbl.label) then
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
    if is_non_empty_string(entry.id) then
      local pid = resolve_non_label_ancestor(parsed, normalize_parent_id(entry.parentId))
      eff_parents[entry.id] = pid
      if is_non_empty_string(pid) then
        has_child[pid] = true
      end
    end
  end

  local leaves = {}
  for _, entry in ipairs(parsed.non_label_entries) do
    if is_non_empty_string(entry.id) and not has_child[entry.id] then
      local traced = trace_canonical_chain(parsed, entry.id)
      local lbl = parsed.labels[entry.id]
      table.insert(leaves, {
        entry_id = entry.id,
        parent_id = eff_parents[entry.id],
        type = entry.type,
        role = type(entry.message) == "table" and entry.message.role or nil,
        timestamp = is_non_empty_string(entry.timestamp) and entry.timestamp or nil,
        label = lbl and lbl.label or nil,
        depth = traced and #traced.entries or 0,
      })
    end
  end
  return leaves
end

--- Parse a Pi 1.8.0 session JSONL file offline without spawning Pi.
---@param session_file string
---@return table|nil, string|nil
function M.parse_session(session_file)
  if not is_non_empty_string(session_file) or vim.fn.filereadable(session_file) ~= 1 then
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
          if is_non_empty_string(obj.id) then
            by_id[obj.id] = obj
          end
          if obj.type ~= "label" then
            table.insert(non_label_entries, obj)
            if is_non_empty_string(obj.id) then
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
    session_id = header and is_non_empty_string(header.id) and header.id or nil,
    version = header and header.version or nil,
    cwd = header and is_non_empty_string(header.cwd) and header.cwd or nil,
    parent_session = header and is_non_empty_string(header.parentSession) and header.parentSession
      or nil,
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

  local branch_leaf = is_non_empty_string(opts.branch_leaf_entry_id) and opts.branch_leaf_entry_id
    or nil
  local cutoff = is_non_empty_string(opts.cutoff_entry_id) and opts.cutoff_entry_id or nil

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
    local resolved_leaf = resolve_non_label_ancestor(parsed, branch_leaf)
    if not resolved_leaf then
      return nil, "branch leaf resolves to no non-label entry: " .. branch_leaf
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
    return {
      entries = traced.entries,
      entry_ids = traced.entry_ids,
      root_entry_id = traced.entry_ids[1],
      effective_entry_id = effective_id,
      branch_leaf_entry_id = resolved_leaf,
      cutoff_entry_id = cutoff,
      truncated = cutoff ~= nil and effective_id ~= resolved_leaf,
      labels = traced.labels,
    },
      nil
  end

  if cutoff then
    local traced, err = trace_canonical_chain(parsed, cutoff)
    if not traced then
      return nil, err
    end
    local effective_id = traced.entry_ids[#traced.entry_ids]
    return {
      entries = traced.entries,
      entry_ids = traced.entry_ids,
      root_entry_id = traced.entry_ids[1],
      effective_entry_id = effective_id,
      branch_leaf_entry_id = nil,
      cutoff_entry_id = cutoff,
      truncated = effective_id ~= parsed.latest_leaf_id,
      labels = traced.labels,
    },
      nil
  end

  if not parsed.latest_leaf_id then
    return {
      entries = {},
      entry_ids = {},
      root_entry_id = nil,
      effective_entry_id = nil,
      branch_leaf_entry_id = nil,
      cutoff_entry_id = nil,
      truncated = false,
      labels = {},
    },
      nil
  end

  local traced, err = trace_canonical_chain(parsed, parsed.latest_leaf_id)
  if not traced then
    return nil, err
  end
  local effective_id = traced.entry_ids[#traced.entry_ids]
  return {
    entries = traced.entries,
    entry_ids = traced.entry_ids,
    root_entry_id = traced.entry_ids[1],
    effective_entry_id = effective_id,
    branch_leaf_entry_id = parsed.latest_leaf_id,
    cutoff_entry_id = nil,
    truncated = false,
    labels = traced.labels,
  },
    nil
end

local function source_path(src)
  if type(src.path) == "table" then
    return src.path
  end
  if type(src.entries) == "table" then
    return src.entries
  end
  return {}
end

local function slice_entries(entries, start_idx, end_idx)
  local out = {}
  for i = start_idx, end_idx do
    table.insert(out, vim.deepcopy(entries[i]))
  end
  return out
end

local function entry_content_equal(a, b)
  if type(a) ~= "table" or type(b) ~= "table" or a.type ~= b.type then
    return false
  end
  if a.type == "message" then
    return vim.deep_equal(a.message, b.message)
  end
  local ca = vim.deepcopy(a)
  local cb = vim.deepcopy(b)
  ca.parentId = nil
  cb.parentId = nil
  ca.timestamp = nil
  cb.timestamp = nil
  return vim.deep_equal(ca, cb)
end

--- Compute longest common prefix (LCP) by `entry.id`, `parentId`, and entry content.
---@param resolved_sources table[]
---@return table lcp_result
function M.compute_lcp(resolved_sources)
  local suffixes = {}
  if type(resolved_sources) ~= "table" or #resolved_sources == 0 then
    return {
      common_prefix = {},
      common_ancestor_id = nil,
      suffixes = suffixes,
    }
  end

  if #resolved_sources == 1 then
    local only = resolved_sources[1]
    local p = source_path(only)
    suffixes[only.key] = slice_entries(p, 1, #p)
    return {
      common_prefix = {},
      common_ancestor_id = nil,
      suffixes = suffixes,
    }
  end

  local paths = {}
  local min_len = math.huge
  for i, src in ipairs(resolved_sources) do
    local p = source_path(src)
    paths[i] = p
    if #p < min_len then
      min_len = #p
    end
  end

  local lcp_len = 0
  local first_path = paths[1]
  for idx = 1, min_len do
    local ref_entry = first_path[idx]
    if type(ref_entry) ~= "table" then
      break
    end
    local ref_id = ref_entry.id
    local expected_parent = nil
    if idx > 1 then
      expected_parent = first_path[idx - 1].id
    end
    local ref_parent = normalize_parent_id(ref_entry.parentId)
    if not is_non_empty_string(ref_id) or ref_parent ~= expected_parent then
      break
    end

    local all_match = true
    for s = 2, #paths do
      local entry = paths[s][idx]
      if type(entry) ~= "table" then
        all_match = false
        break
      end
      local eparent = normalize_parent_id(entry.parentId)
      if
        entry.id ~= ref_id
        or eparent ~= expected_parent
        or not entry_content_equal(entry, ref_entry)
      then
        all_match = false
        break
      end
    end
    if not all_match then
      break
    end
    lcp_len = idx
  end

  local common_prefix = slice_entries(first_path, 1, lcp_len)
  local common_ancestor_id = lcp_len > 0 and common_prefix[lcp_len].id or nil
  for i, src in ipairs(resolved_sources) do
    local p = paths[i]
    suffixes[src.key] = slice_entries(p, lcp_len + 1, #p)
  end

  return {
    common_prefix = common_prefix,
    common_ancestor_id = common_ancestor_id,
    suffixes = suffixes,
  }
end

local function is_better_primary(cand, best)
  if best == nil then
    return true
  end
  if cand.common_prefix_length ~= best.common_prefix_length then
    return cand.common_prefix_length > best.common_prefix_length
  end
  if #cand.sources ~= #best.sources then
    return #cand.sources > #best.sources
  end
  return cand.first_source_index < best.first_source_index
end

--- Partition resolved sources into disjoint lineage groups and pick primary_lineage candidate.
---@param resolved_sources table[]
---@return table
function M.group_sources(resolved_sources)
  resolved_sources = resolved_sources or {}
  local buckets_by_root = {}
  local raw_buckets = {}

  for idx, src in ipairs(resolved_sources) do
    local p = source_path(src)
    local root_entry = p[1]
    local root_id = type(root_entry) == "table"
        and is_non_empty_string(root_entry.id)
        and normalize_parent_id(root_entry.parentId) == nil
        and root_entry.id
      or nil

    if root_id then
      local bucket = nil
      for _, cand in ipairs(buckets_by_root[root_id] or {}) do
        if entry_content_equal(cand.root_entry, root_entry) then
          bucket = cand
          break
        end
      end
      if not bucket then
        bucket = {
          root_entry_id = root_id,
          root_entry = root_entry,
          first_source_index = idx,
          sources = {},
        }
        buckets_by_root[root_id] = buckets_by_root[root_id] or {}
        table.insert(buckets_by_root[root_id], bucket)
        table.insert(raw_buckets, bucket)
      end
      table.insert(bucket.sources, src)
    else
      table.insert(raw_buckets, {
        root_entry_id = nil,
        first_source_index = idx,
        sources = { src },
      })
    end
  end

  table.sort(raw_buckets, function(a, b)
    return a.first_source_index < b.first_source_index
  end)

  local groups = {}
  local primary_lineage = nil

  for i, bucket in ipairs(raw_buckets) do
    local source_keys = {}
    for _, s in ipairs(bucket.sources) do
      table.insert(source_keys, s.key)
    end

    local group
    if #bucket.sources >= 2 then
      local lcp = M.compute_lcp(bucket.sources)
      local shared = #lcp.common_prefix >= 1
      group = {
        id = "lineage-" .. tostring(i),
        strategy = shared and "common_prefix" or "handoff",
        role = "secondary",
        root_entry_id = bucket.root_entry_id,
        common_prefix = lcp.common_prefix,
        common_prefix_length = #lcp.common_prefix,
        common_ancestor_id = lcp.common_ancestor_id,
        sources = bucket.sources,
        source_keys = source_keys,
        suffixes = lcp.suffixes,
        first_source_index = bucket.first_source_index,
      }
      if shared and is_better_primary(group, primary_lineage) then
        primary_lineage = group
      end
    else
      local only = bucket.sources[1]
      local p = source_path(only)
      group = {
        id = "lineage-" .. tostring(i),
        strategy = "handoff",
        role = "secondary",
        root_entry_id = bucket.root_entry_id,
        common_prefix = {},
        common_prefix_length = 0,
        common_ancestor_id = nil,
        sources = bucket.sources,
        source_keys = source_keys,
        suffixes = {
          [only.key] = slice_entries(p, 1, #p),
        },
        first_source_index = bucket.first_source_index,
      }
    end
    table.insert(groups, group)
  end

  local secondary_groups = {}
  if primary_lineage then
    primary_lineage.role = "primary"
  end
  for _, group in ipairs(groups) do
    if group ~= primary_lineage then
      table.insert(secondary_groups, group)
    end
  end

  return {
    strategy = primary_lineage ~= nil and "common_prefix" or "handoff",
    groups = groups,
    primary_lineage = primary_lineage,
    secondary_groups = secondary_groups,
    sources = resolved_sources,
  }
end

local function find_session_file_by_id(session_dir, session_id)
  if not is_non_empty_string(session_id) or vim.fn.isdirectory(session_dir) ~= 1 then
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

---@param ref table|nil
---@param th table|nil
---@return string|nil
function M.resolve_source_session_file(ref, th)
  if type(ref) == "table" and is_non_empty_string(ref.session_file) then
    return ref.session_file
  end
  if type(th) ~= "table" then
    return nil
  end
  if is_non_empty_string(th.session_file) then
    return th.session_file
  end
  if is_non_empty_string(th.backend_session_id) then
    local ws = workspace.get(th.ws_id)
    if ws then
      return find_session_file_by_id(ws.root .. "/.pide/sessions", th.backend_session_id)
    end
  end
  return nil
end

local function escape_key_part(value)
  if type(value) ~= "string" or value == "" then
    return ""
  end
  return (value:gsub("%%", "%%25"):gsub("|", "%%7C"):gsub("=", "%%3D"))
end

local function resolved_source_identity(src)
  return string.format(
    "thread=%s|session=%s|entry=%s",
    escape_key_part(src.thread_id),
    escape_key_part(src.session_file),
    escape_key_part(src.effective_entry_id)
  )
end

local function is_validated_refs(value)
  return type(value) == "table"
    and type(value.source_refs) == "table"
    and type(value.sources) == "table"
    and type(value.project_id) == "string"
end

--- Validate source refs, parse sessions offline, trace paths, and group lineages.
---@param raw_refs_or_validation table
---@param opts? { target_ws_id?: string }
---@return table|nil, string|nil
function M.analyze_lineage(raw_refs_or_validation, opts)
  local validation, val_err
  if is_validated_refs(raw_refs_or_validation) then
    validation = raw_refs_or_validation
  else
    validation, val_err = merge_sources.validate_source_refs(raw_refs_or_validation, opts)
  end
  if not validation then
    return nil, val_err
  end

  local parsed_cache = {}
  local resolved_sources = {}
  local seen_resolved = {}
  local deduped_refs = {}
  local deduped_threads = {}
  local deduped_keys = {}

  for i, ref in ipairs(validation.source_refs) do
    local th = validation.sources[i]
    local session_file = M.resolve_source_session_file(ref, th)
    local resolved

    if session_file then
      if not is_non_empty_string(ref.session_file) then
        ref.session_file = session_file
      end

      local parsed = parsed_cache[session_file]
      if not parsed then
        local parse_err
        parsed, parse_err = M.parse_session(session_file)
        if not parsed then
          return nil, parse_err
        end
        parsed_cache[session_file] = parsed
      end

      local traced, trace_err = M.trace_path(parsed, {
        branch_leaf_entry_id = ref.branch_leaf_entry_id,
        cutoff_entry_id = ref.cutoff_entry_id,
      })
      if not traced then
        return nil, trace_err
      end

      resolved = {
        key = ref.key,
        ref = ref,
        thread_id = ref.thread_id,
        session_file = session_file,
        parent_session = parsed.parent_session,
        materialized = true,
        path = traced.entries,
        entry_ids = traced.entry_ids,
        root_entry_id = traced.root_entry_id,
        effective_entry_id = traced.effective_entry_id,
        branch_leaf_entry_id = traced.branch_leaf_entry_id,
        cutoff_entry_id = ref.cutoff_entry_id,
        truncated = traced.truncated,
        labels = traced.labels,
        leaves = vim.deepcopy(parsed.leaves),
      }
    else
      if ref.branch_leaf_entry_id ~= nil or ref.cutoff_entry_id ~= nil then
        return nil, "unmaterialized source cannot resolve entry_id: " .. ref.thread_id
      end
      resolved = {
        key = ref.key,
        ref = ref,
        thread_id = ref.thread_id,
        session_file = nil,
        parent_session = nil,
        materialized = false,
        path = {},
        entry_ids = {},
        root_entry_id = nil,
        effective_entry_id = nil,
        branch_leaf_entry_id = nil,
        cutoff_entry_id = nil,
        truncated = false,
        labels = {},
        leaves = {},
      }
    end

    local identity = resolved_source_identity(resolved)
    if not seen_resolved[identity] then
      seen_resolved[identity] = true
      table.insert(resolved_sources, resolved)
      table.insert(deduped_refs, ref)
      table.insert(deduped_threads, th)
      table.insert(deduped_keys, ref.key)
    end
  end

  if #resolved_sources < 2 then
    return nil, merge_sources.MIN_SOURCES_ERR
  end

  local final_validation = validation
  if #resolved_sources < #validation.source_refs then
    final_validation = {
      source_refs = deduped_refs,
      sources = deduped_threads,
      unique_threads = validation.unique_threads,
      source_ids = validation.source_ids,
      source_keys = deduped_keys,
      project_id = validation.project_id,
      ws_ids = validation.ws_ids,
      same_workspace = validation.same_workspace,
      shared_ws_id = validation.shared_ws_id,
    }
  end

  local analysis = M.group_sources(resolved_sources)
  analysis.validation = final_validation
  return analysis, nil
end

return M
