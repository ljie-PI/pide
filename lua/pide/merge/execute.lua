--- Common-prefix physical fork landing, fresh handoff execution, and structured merge_record.
local comments = require("pide.comments")
local merge_lineage = require("pide.merge.lineage")
local merge_sources = require("pide.merge.sources")
local thread = require("pide.thread")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

M.CROSS_PROJECT_ERR = merge_sources.CROSS_PROJECT_ERR
M.READ_ONLY_ERR = merge_sources.READ_ONLY_ERR
M.DEFAULT_BACKEND = "pi"

local function is_non_empty_string(value)
  return type(value) == "string" and value ~= ""
end

local function add_unique_string(list, seen, value)
  if not is_non_empty_string(value) or seen[value] then
    return
  end
  seen[value] = true
  table.insert(list, value)
end

local function thread_project_id(th)
  local ws = th and workspace.get(th.ws_id) or nil
  return (ws and ws.project_id) or (th and th.project_id) or nil
end

local function extract_entry_ids(entries)
  local ids = {}
  for _, entry in ipairs(entries or {}) do
    if type(entry) == "table" and is_non_empty_string(entry.id) then
      table.insert(ids, entry.id)
    end
  end
  return ids
end

local function build_prefix_range(group)
  if
    type(group) ~= "table"
    or group.strategy ~= "common_prefix"
    or (group.common_prefix_length or 0) <= 0
  then
    return nil
  end
  local entry_ids = extract_entry_ids(group.common_prefix)
  if #entry_ids == 0 then
    return nil
  end
  return {
    group_id = group.id,
    start_entry_id = entry_ids[1],
    end_entry_id = group.common_ancestor_id or entry_ids[#entry_ids],
    count = #entry_ids,
    entry_ids = entry_ids,
  }
end

local function effective_group_strategy(group, primary_group_id, landing_mode)
  if group.id == primary_group_id and landing_mode == "physical_fork" then
    return "common_prefix_fork"
  end
  if group.strategy == "common_prefix" and (group.common_prefix_length or 0) > 0 then
    return "structured_reference"
  end
  return "handoff"
end

local function collect_primary_anchors(primary_lineage, threads_by_id)
  if
    type(primary_lineage) ~= "table"
    or primary_lineage.strategy ~= "common_prefix"
    or (primary_lineage.common_prefix_length or 0) <= 0
    or not is_non_empty_string(primary_lineage.common_ancestor_id)
  then
    return {}, nil
  end

  local candidates = {}
  local saw_running = false
  for _, src in ipairs(primary_lineage.sources or {}) do
    local th = threads_by_id[src.thread_id] or thread.get(src.thread_id)
    if
      th
      and src.materialized == true
      and is_non_empty_string(src.session_file)
      and vim.fn.filereadable(src.session_file) == 1
    then
      if th.status == "running" or th.status == "needs_input" then
        saw_running = true
      else
        table.insert(candidates, src)
      end
    end
  end

  if #candidates > 0 then
    return candidates, nil
  end
  if saw_running then
    return {}, "primary lineage source thread is currently running"
  end
  return {}, "no readable materialized anchor session for primary lineage"
end

local function compute_truncated_post_cutoff(src, group_id)
  if
    not src.materialized
    or not is_non_empty_string(src.cutoff_entry_id)
    or src.truncated ~= true
    or not is_non_empty_string(src.session_file)
  then
    return nil
  end

  local full_traced = merge_lineage.trace_path(src.session_file, {
    branch_leaf_entry_id = src.branch_leaf_entry_id,
  })
  if not full_traced or type(full_traced.entry_ids) ~= "table" then
    return nil
  end

  local cut_idx = nil
  for i, eid in ipairs(full_traced.entry_ids) do
    if eid == src.cutoff_entry_id then
      cut_idx = i
      break
    end
  end
  if not cut_idx or cut_idx >= #full_traced.entry_ids then
    return nil
  end

  local post_ids = {}
  for i = cut_idx + 1, #full_traced.entry_ids do
    table.insert(post_ids, full_traced.entry_ids[i])
  end
  if #post_ids == 0 then
    return nil
  end

  return {
    source_key = src.key,
    thread_id = src.thread_id,
    group_id = group_id,
    branch_leaf_entry_id = src.branch_leaf_entry_id,
    cutoff_entry_id = src.cutoff_entry_id,
    start_entry_id = post_ids[1],
    end_entry_id = post_ids[#post_ids],
    count = #post_ids,
    entry_ids = post_ids,
  }
end

local function normalize_evidence_path(raw_path, ws_roots)
  if not is_non_empty_string(raw_path) then
    return nil
  end
  local trimmed = vim.trim(raw_path)
  if trimmed == "" then
    return nil
  end

  local base = trimmed
  local suffix = ""
  local hash_idx = trimmed:find("#", 1, true)
  if hash_idx then
    base = trimmed:sub(1, hash_idx - 1)
    suffix = trimmed:sub(hash_idx)
  else
    local path_part, line_part = trimmed:match("^(.-)(:%d+%-?%d*)$")
    if path_part and path_part ~= "" then
      base = path_part
      suffix = line_part
    end
  end

  if util.is_abs_path(base) then
    for _, root in ipairs(ws_roots) do
      if is_non_empty_string(root) then
        local rel = workspace.relative_path(root, base)
        if is_non_empty_string(rel) then
          return rel .. suffix
        end
      end
    end
  end
  return trimmed
end

local function collect_ws_roots(validation, target_ws)
  local roots = {}
  local seen = {}
  for _, th in ipairs(validation.sources or {}) do
    local ws = th and workspace.get(th.ws_id) or nil
    if ws and is_non_empty_string(ws.root) and not seen[ws.root] then
      seen[ws.root] = true
      table.insert(roots, ws.root)
    end
  end
  if target_ws and is_non_empty_string(target_ws.root) and not seen[target_ws.root] then
    seen[target_ws.root] = true
    table.insert(roots, target_ws.root)
  end
  return roots
end

local function collect_unresolved_conflicts(comparison, bundle, ws_roots)
  local raw_conflicts = (comparison and comparison.conflicts) or (bundle and bundle.conflicts) or {}
  local out = {}
  for _, cf in ipairs(raw_conflicts) do
    local ev = {}
    local seen_ev = {}
    for _, p in ipairs(cf.evidence_paths or {}) do
      add_unique_string(ev, seen_ev, normalize_evidence_path(p, ws_roots))
    end
    table.insert(out, {
      id = cf.id,
      topic = cf.topic,
      status = cf.status or "pending_decision",
      source_a = cf.source_a and {
        key = cf.source_a.key,
        label = cf.source_a.label,
        conclusion = cf.source_a.conclusion,
      } or nil,
      source_b = cf.source_b and {
        key = cf.source_b.key,
        label = cf.source_b.label,
        conclusion = cf.source_b.conclusion,
      } or nil,
      evidence_paths = ev,
    })
  end
  return out
end

local function collect_evidence_paths(analysis, comparison, bundle, ws_roots)
  local out = {}
  local seen = {}

  for _, item in ipairs(comparison and comparison.sources or {}) do
    for _, p in ipairs(item.evidence_paths or {}) do
      add_unique_string(out, seen, normalize_evidence_path(p, ws_roots))
    end
  end
  for _, cf in ipairs(comparison and comparison.conflicts or {}) do
    for _, p in ipairs(cf.evidence_paths or {}) do
      add_unique_string(out, seen, normalize_evidence_path(p, ws_roots))
    end
  end
  for _, src in ipairs(analysis.sources or {}) do
    local ref = src.ref or {}
    for _, att in ipairs(ref.attachments or {}) do
      if is_non_empty_string(att.path) then
        add_unique_string(out, seen, normalize_evidence_path(att.path, ws_roots))
      end
    end
    if is_non_empty_string(src.session_file) then
      local sess_ev = is_non_empty_string(src.effective_entry_id)
          and (src.session_file .. "#" .. src.effective_entry_id)
        or src.session_file
      add_unique_string(out, seen, normalize_evidence_path(sess_ev, ws_roots))
    end
  end
  for _, c in ipairs(bundle and bundle.unresolved_comments or {}) do
    add_unique_string(out, seen, normalize_evidence_path(c.location, ws_roots))
  end

  return out
end

local function collect_excluded_items(
  analysis,
  validation,
  extra_excluded,
  group_by_key,
  group_by_thread
)
  local items = {}

  local selected_leaves_by_thread = {}
  local selected_thread_ids = {}
  for _, src in ipairs(analysis.sources or {}) do
    selected_thread_ids[src.thread_id] = true
    selected_leaves_by_thread[src.thread_id] = selected_leaves_by_thread[src.thread_id] or {}
    if is_non_empty_string(src.branch_leaf_entry_id) then
      selected_leaves_by_thread[src.thread_id][src.branch_leaf_entry_id] = true
    end
  end

  local checked_threads = {}
  for _, src in ipairs(analysis.sources or {}) do
    if not checked_threads[src.thread_id] and type(src.leaves) == "table" and #src.leaves > 1 then
      checked_threads[src.thread_id] = true
      local group = group_by_key[src.key]
      local g_id = group and group.id or nil
      local chosen = selected_leaves_by_thread[src.thread_id] or {}
      for _, leaf in ipairs(src.leaves) do
        if is_non_empty_string(leaf.entry_id) and not chosen[leaf.entry_id] then
          table.insert(items, {
            kind = "unselected_branch",
            thread_id = src.thread_id,
            group_id = g_id,
            branch_leaf_id = leaf.entry_id,
          })
        end
      end
    end
  end

  local checked_ws = {}
  for _, th in ipairs(validation.sources or {}) do
    if th and is_non_empty_string(th.ws_id) and not checked_ws[th.ws_id] then
      checked_ws[th.ws_id] = true
      for _, c in ipairs(comments.list(th.ws_id)) do
        local is_closed = c.persisted == "dismissed" or c.confirmation == "resolved"
        if is_closed and c.target_thread_id ~= nil and selected_thread_ids[c.target_thread_id] then
          local group = group_by_thread[c.target_thread_id]
          table.insert(items, {
            kind = "closed_comment",
            id = c.id,
            thread_id = c.target_thread_id,
            group_id = group and group.id or nil,
            reason = c.persisted == "dismissed" and "dismissed" or "resolved",
          })
        end
      end
    end
  end

  for _, extra in ipairs(extra_excluded or {}) do
    local copy = vim.deepcopy(extra)
    if copy.group_id == nil then
      local group = (copy.source_key and group_by_key[copy.source_key])
        or (copy.thread_id and group_by_thread[copy.thread_id])
        or nil
      if group then
        copy.group_id = group.id
      end
    end
    table.insert(items, copy)
  end

  return items
end

local function collect_assumptions(params, landing_mode, unresolved_conflicts)
  local assumptions = {}
  local seen = {}

  add_unique_string(
    assumptions,
    seen,
    "Context-only merge: source code, git branches, and source Threads remain unchanged."
  )

  if landing_mode == "physical_fork" and #(params.analysis.secondary_groups or {}) > 0 then
    add_unique_string(
      assumptions,
      seen,
      "Primary lineage physically forked once; secondary lineage groups and unrelated sources"
        .. " are incorporated via structured references/handoff only."
    )
  end

  if is_non_empty_string(params.fallback_reason) then
    add_unique_string(
      assumptions,
      seen,
      "Physical fork fell back to fresh handoff (" .. params.fallback_reason .. ")."
    )
  end

  local summary_res = params.summary_res
  if type(summary_res) == "table" and summary_res.fallback == true then
    add_unique_string(
      assumptions,
      seen,
      "Summary synthesized via deterministic template fallback ("
        .. tostring(summary_res.fallback_reason or "unavailable")
        .. ")."
    )
  end

  local differs_from_source_ws = false
  for _, th in ipairs(params.validation.sources or {}) do
    if th and th.ws_id ~= params.target_ws.id then
      differs_from_source_ws = true
      break
    end
  end
  if differs_from_source_ws then
    add_unique_string(
      assumptions,
      seen,
      "Target workspace differs from one or more source workspaces; verify workspace-local"
        .. " files before execution."
    )
  end

  if #unresolved_conflicts > 0 then
    add_unique_string(
      assumptions,
      seen,
      "Detected conflicts remain unresolved and pending user decision."
    )
  end

  for _, item in ipairs(params.assumptions or {}) do
    add_unique_string(assumptions, seen, item)
  end

  return assumptions
end

--- Build the structured `merge_record` persisted on a newly created merged Thread.
---@param params table
---@return table merge_record
function M.build_merge_record(params)
  local analysis = params.analysis
  local validation = params.validation or analysis.validation or {}
  local comparison = params.comparison or { sources = {}, conflicts = {} }
  local bundle = params.bundle or {}
  local target_ws = params.target_ws
  local landing_mode = params.landing_mode
  local anchor = params.anchor

  local primary_lineage = analysis.primary_lineage
  local primary_group_id = primary_lineage and primary_lineage.id or nil
  local primary_prefix_range = build_prefix_range(primary_lineage)
  local strategy = landing_mode == "physical_fork" and "common_prefix_fork" or "handoff"

  local group_by_key = {}
  local group_by_thread = {}
  local group_ids_by_thread = {}
  local group_strategies = {}
  local group_records = {}
  local group_records_by_id = {}
  local referenced_prefixes = {}
  local deduplicated_prefixes = {}

  for _, group in ipairs(analysis.groups or {}) do
    local g_strat = effective_group_strategy(group, primary_group_id, landing_mode)
    group_strategies[group.id] = g_strat
    for _, key in ipairs(group.source_keys or {}) do
      group_by_key[key] = group
    end
    for _, src in ipairs(group.sources or {}) do
      if is_non_empty_string(src.thread_id) then
        if not group_by_thread[src.thread_id] then
          group_by_thread[src.thread_id] = group
        end
        group_ids_by_thread[src.thread_id] = group_ids_by_thread[src.thread_id] or {}
        if not vim.tbl_contains(group_ids_by_thread[src.thread_id], group.id) then
          table.insert(group_ids_by_thread[src.thread_id], group.id)
        end
      end
    end

    local prange = build_prefix_range(group)
    local is_primary_fork = group.id == primary_group_id and landing_mode == "physical_fork"
    local g_rec = {
      id = group.id,
      role = group.role,
      strategy = g_strat,
      source_keys = vim.deepcopy(group.source_keys or {}),
      common_prefix = prange and vim.deepcopy(prange) or nil,
      included = {
        common_prefix = (is_primary_fork and prange) and vim.deepcopy(prange) or nil,
        referenced_prefix = (not is_primary_fork and prange) and vim.deepcopy(prange) or nil,
        suffix_ranges = {},
        attachments = {},
        unresolved_comment_ids = {},
      },
      excluded = {
        deduplicated_prefixes = {},
        truncated_entries = {},
        excluded_items = {},
      },
    }
    group_records_by_id[group.id] = g_rec
    table.insert(group_records, g_rec)

    if prange then
      if not is_primary_fork then
        table.insert(referenced_prefixes, prange)
      end
      if #(group.sources or {}) >= 2 then
        local skipped_keys = {}
        local keeper_key = (group.id == primary_group_id and anchor and anchor.key)
          or group.sources[1].key
        for _, src in ipairs(group.sources) do
          if src.key ~= keeper_key then
            table.insert(skipped_keys, src.key)
          end
        end
        local dedup_entry = {
          group_id = group.id,
          group_role = group.role,
          start_entry_id = prange.start_entry_id,
          end_entry_id = prange.end_entry_id,
          entry_count = prange.count,
          duplicate_copies_skipped = #skipped_keys,
          source_keys = skipped_keys,
          reason = is_primary_fork and "inherited_once_via_physical_fork"
            or "referenced_once_no_duplicate_copy",
        }
        table.insert(deduplicated_prefixes, dedup_entry)
        table.insert(g_rec.excluded.deduplicated_prefixes, vim.deepcopy(dedup_entry))
      end
    end
  end

  local physical_fork_from = nil
  if landing_mode == "physical_fork" and anchor and primary_prefix_range then
    physical_fork_from = {
      thread_id = anchor.thread_id,
      entry_id = primary_lineage.common_ancestor_id,
      session_file = anchor.session_file,
      prefix_range = vim.deepcopy(primary_prefix_range),
    }
  end

  local source_links = {}
  local suffix_ranges = {}
  local included_attachments = {}
  local truncated_entries = {}
  local threads_by_idx = validation.sources or {}

  for idx, src in ipairs(analysis.sources or {}) do
    local th = threads_by_idx[idx] or thread.get(src.thread_id)
    local group = group_by_key[src.key]
    local g_id = group and group.id or nil
    local g_rec = g_id and group_records_by_id[g_id] or nil
    local g_strat = (g_id and group_strategies[g_id]) or "handoff"

    table.insert(source_links, {
      key = src.key,
      thread_id = src.thread_id,
      title = th and (th.title or th.id) or src.thread_id,
      workspace_id = th and th.ws_id or nil,
      session_file = src.session_file,
      branch_leaf_id = src.branch_leaf_entry_id,
      cutoff_entry_id = src.cutoff_entry_id,
      effective_entry_id = src.effective_entry_id,
      group_id = g_id,
      group_role = group and group.role or "secondary",
      strategy = g_strat,
    })

    local suffix_entries = (group and group.suffixes and group.suffixes[src.key]) or {}
    local suffix_ids = extract_entry_ids(suffix_entries)
    local suffix_range = {
      source_key = src.key,
      thread_id = src.thread_id,
      group_id = g_id,
      start_entry_id = suffix_ids[1],
      end_entry_id = suffix_ids[#suffix_ids],
      count = #suffix_ids,
      entry_ids = suffix_ids,
    }
    table.insert(suffix_ranges, suffix_range)
    if g_rec then
      table.insert(g_rec.included.suffix_ranges, vim.deepcopy(suffix_range))
    end

    local ref = src.ref or {}
    for _, att in ipairs(ref.attachments or {}) do
      local att_entry = {
        source_key = src.key,
        thread_id = src.thread_id,
        group_id = g_id,
        kind = att.kind,
        id = att.id,
        path = att.path,
        revision = att.revision,
        note = att.note,
      }
      table.insert(included_attachments, att_entry)
      if g_rec then
        table.insert(g_rec.included.attachments, vim.deepcopy(att_entry))
      end
    end

    local truncated = compute_truncated_post_cutoff(src, g_id)
    if truncated then
      table.insert(truncated_entries, truncated)
      if g_rec then
        table.insert(g_rec.excluded.truncated_entries, vim.deepcopy(truncated))
      end
    end
  end

  local unresolved_comment_ids = {}
  local seen_comments_by_group = {}
  for _, c in ipairs(bundle.unresolved_comments or {}) do
    if is_non_empty_string(c.id) then
      table.insert(unresolved_comment_ids, c.id)
      if is_non_empty_string(c.target_thread_id) then
        for _, g_id in ipairs(group_ids_by_thread[c.target_thread_id] or {}) do
          seen_comments_by_group[g_id] = seen_comments_by_group[g_id] or {}
          if not seen_comments_by_group[g_id][c.id] then
            seen_comments_by_group[g_id][c.id] = true
            table.insert(group_records_by_id[g_id].included.unresolved_comment_ids, c.id)
          end
        end
      end
    end
  end

  local ws_roots = collect_ws_roots(validation, target_ws)
  local unresolved_conflicts = collect_unresolved_conflicts(comparison, bundle, ws_roots)
  local evidence_paths = collect_evidence_paths(analysis, comparison, bundle, ws_roots)
  local excluded_items = collect_excluded_items(
    analysis,
    validation,
    params.excluded_items,
    group_by_key,
    group_by_thread
  )
  for _, ex in ipairs(excluded_items) do
    local g_rec = is_non_empty_string(ex.group_id) and group_records_by_id[ex.group_id] or nil
    if g_rec then
      table.insert(g_rec.excluded.excluded_items, vim.deepcopy(ex))
    end
  end
  local assumptions = collect_assumptions(params, landing_mode, unresolved_conflicts)

  return {
    strategy = strategy,
    landing_mode = landing_mode,
    fallback_reason = is_non_empty_string(params.fallback_reason) and params.fallback_reason or nil,
    primary_group_id = primary_group_id,
    physical_fork_from = physical_fork_from,
    group_strategies = group_strategies,
    groups = group_records,
    sources = source_links,
    included = {
      common_prefix = landing_mode == "physical_fork" and vim.deepcopy(primary_prefix_range) or nil,
      referenced_prefixes = referenced_prefixes,
      suffix_ranges = suffix_ranges,
      attachments = included_attachments,
      unresolved_comment_ids = unresolved_comment_ids,
    },
    excluded = {
      deduplicated_prefixes = deduplicated_prefixes,
      truncated_entries = truncated_entries,
      excluded_items = excluded_items,
    },
    unresolved_conflicts = unresolved_conflicts,
    assumptions = assumptions,
    evidence_paths = evidence_paths,
    target_workspace_id = target_ws.id,
    backend = util.non_empty(params.backend) or M.DEFAULT_BACKEND,
    provider = params.provider,
    model = params.model,
    thinking = params.thinking,
  }
end

local function validate_project_boundary(validation, target_ws)
  if type(target_ws) ~= "table" or not is_non_empty_string(target_ws.id) then
    return false, "unknown target workspace"
  end
  if not is_non_empty_string(target_ws.project_id) then
    return false, M.CROSS_PROJECT_ERR
  end
  if validation.project_id ~= target_ws.project_id then
    return false, M.CROSS_PROJECT_ERR
  end
  for _, th in ipairs(validation.sources or {}) do
    local pid = thread_project_id(th)
    if not is_non_empty_string(pid) or pid ~= target_ws.project_id then
      return false, M.CROSS_PROJECT_ERR
    end
  end
  if workspace.is_read_only(target_ws) then
    return false, M.READ_ONLY_ERR
  end
  return true, nil
end

--- Land a validated Merge via at most ONE common-prefix physical fork (or fresh handoff)
--- and persist the complete structured `merge_record` on the new Thread.
---@param params table
---@return table|nil child, string|nil err, table|nil merge_record
function M.execute(params)
  local analysis = params.analysis
  local validation = params.validation or (analysis and analysis.validation) or {}
  local target_ws = params.target_ws

  local ok_boundary, boundary_err = validate_project_boundary(validation, target_ws)
  if not ok_boundary then
    return nil, boundary_err, nil
  end

  local threads_by_id = {}
  for _, th in ipairs(validation.sources or {}) do
    if th and is_non_empty_string(th.id) then
      threads_by_id[th.id] = th
    end
  end

  local function build_record(mode, anchor, fb_reason)
    return M.build_merge_record({
      analysis = analysis,
      validation = validation,
      comparison = params.comparison,
      bundle = params.bundle,
      target_ws = target_ws,
      landing_mode = mode,
      anchor = anchor,
      fallback_reason = fb_reason,
      summary_res = params.summary_res,
      backend = params.backend,
      provider = params.provider,
      model = params.model,
      thinking = params.thinking,
      assumptions = params.assumptions,
      excluded_items = params.excluded_items,
    })
  end

  local primary_lineage = analysis.primary_lineage
  local fallback_reason = nil
  if primary_lineage ~= nil and params.landing_mode ~= "fresh_handoff" then
    local anchors, initial_fb_reason = collect_primary_anchors(primary_lineage, threads_by_id)
    fallback_reason = initial_fb_reason
    for _, anchor in ipairs(anchors) do
      local merge_record = build_record("physical_fork", anchor, nil)
      local child, fork_err = thread.fork(anchor.thread_id, {
        target_ws_id = target_ws.id,
        from_entry_id = primary_lineage.common_ancestor_id,
        source_session_file = anchor.session_file,
        title = params.title,
        origin = "merge",
        strategy = merge_record.strategy,
        parent_ids = vim.deepcopy(validation.source_ids),
        source_refs = params.source_refs,
        included_summary = params.summary_text,
        target_workspace_id = target_ws.id,
        handoff_context = params.summary_text,
        handoff_injected = false,
        merge_record = merge_record,
        provider = params.provider,
        model = params.model,
        thinking = params.thinking,
      })
      if child then
        return child, nil, merge_record
      end
      fallback_reason = is_non_empty_string(fork_err) and fork_err or "physical fork failed"
    end
  end

  local merge_record = build_record("fresh_handoff", nil, fallback_reason)
  local child, create_err = thread.create({
    ws_id = target_ws.id,
    title = params.title,
    origin = "merge",
    strategy = merge_record.strategy,
    parent_id = nil,
    parent_ids = vim.deepcopy(validation.source_ids),
    fork_entry_id = nil,
    entry_lineage = {},
    source_refs = params.source_refs,
    included_summary = params.summary_text,
    target_workspace_id = target_ws.id,
    handoff_context = params.summary_text,
    handoff_injected = false,
    merge_record = merge_record,
    provider = params.provider,
    model = params.model,
    thinking = params.thinking,
    messages = {},
  })
  if not child then
    return nil, create_err, nil
  end
  return child, nil, merge_record
end

return M
