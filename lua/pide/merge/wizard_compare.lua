--- Pure Comparison First analyzer extracting suffix conclusions, evidence paths, and conflicts.
local comments = require("pide.comments")
local merge_format = require("pide.merge.format")
local workspace = require("pide.workspace")

local M = {}

local MAX_SUFFIX_MESSAGES = 6
local MAX_CONCLUSIONS = 3
local MAX_SNIPPET_LEN = 180

local POSITIVE_STANCE = {
  "%f[%a]use%f[%A]",
  "%f[%a]keep%f[%A]",
  "%f[%a]enable%f[%A]",
  "%f[%a]prefer%f[%A]",
  "%f[%a]add%f[%A]",
  "%f[%a]allow%f[%A]",
  "%f[%a]accept%f[%A]",
  "%f[%a]adopt%f[%A]",
  "%f[%a]recommend%f[%A]",
  "%f[%a]choose%f[%A]",
}

local NEGATIVE_STANCE = {
  "%f[%a]avoid%f[%A]",
  "%f[%a]remove%f[%A]",
  "%f[%a]disable%f[%A]",
  "%f[%a]replace%f[%A]",
  "%f[%a]reject%f[%A]",
  "%f[%a]drop%f[%A]",
  "%f[%a]instead%f[%A]",
  "%f[%a]never%f[%A]",
  "%f[%a]do%s+not%f[%A]",
  "%f[%a]don't%f[%A]",
}

local APPROACH_PATTERNS = {
  "%f[%a]approach%s+[%w_-]+",
  "%f[%a]option%s+[%w_-]+",
  "%f[%a]strategy%s*[:%-]",
  "%f[%a]decision%s*[:%-]",
  "%f[%a]proposal%s*[:%-]",
  "%f[%a]propose%f[%A]",
  "%f[%a]recommend%f[%A]",
}

local function normalize_claim(text)
  return (vim.trim(tostring(text or "")):lower():gsub("%s+", " "))
end

local function add_unique(list, seen, value)
  if type(value) ~= "string" or value == "" or seen[value] then
    return
  end
  seen[value] = true
  table.insert(list, value)
end

--- Extract plain conversational text from a Pi session entry or Thread message.
---@param entry table
---@return string|nil role, string text
function M.extract_entry_text(entry)
  if type(entry) ~= "table" then
    return nil, ""
  end
  local msg = entry.type == "message" and entry.message or entry
  if type(msg) ~= "table" then
    return nil, ""
  end
  local role = msg.role
  if role ~= "user" and role ~= "assistant" then
    return nil, ""
  end

  if type(msg.text) == "string" then
    return role, msg.text
  end
  if type(msg.content) == "string" then
    return role, msg.content
  end
  if type(msg.content) == "table" then
    local parts = {}
    for _, block in ipairs(msg.content) do
      if type(block) == "table" and block.type == "text" and type(block.text) == "string" then
        table.insert(parts, block.text)
      end
    end
    return role, table.concat(parts, "\n")
  end
  return role, ""
end

local function take_tail(list, limit)
  local out = {}
  local start_idx = math.max(1, #list - limit + 1)
  for i = start_idx, #list do
    table.insert(out, list[i])
  end
  return out
end

local function collect_messages_from_entries(entries)
  local msgs = {}
  for _, entry in ipairs(entries or {}) do
    local role, raw_text = M.extract_entry_text(entry)
    if role then
      local text = merge_format.compact_text(raw_text, MAX_SNIPPET_LEN)
      if text ~= "" then
        table.insert(msgs, {
          role = role,
          text = text,
          raw_text = raw_text,
          entry_id = entry.id,
        })
      end
    end
  end
  return msgs
end

local function build_source_label(th, src)
  local base = (th and (th.title or th.id)) or src.thread_id
  local tags = {}
  if src.cutoff_entry_id then
    table.insert(tags, "cutoff:" .. src.cutoff_entry_id)
  elseif src.branch_leaf_entry_id and th and src.branch_leaf_entry_id ~= th.leaf_entry_id then
    table.insert(tags, "branch:" .. src.branch_leaf_entry_id)
  elseif src.branch_leaf_entry_id and src.ref and src.ref.branch_leaf_entry_id then
    table.insert(tags, "leaf:" .. src.branch_leaf_entry_id)
  end
  if #tags == 0 then
    return base
  end
  return string.format("%s (%s)", base, table.concat(tags, ", "))
end

local function match_any(lower_text, patterns)
  for _, pat in ipairs(patterns) do
    if lower_text:find(pat) then
      return true
    end
  end
  return false
end

local function collect_file_evidence(messages, attachments, thread_comments, ws_root)
  local evidence_paths = {}
  local seen_ev = {}
  local cited_files = {}

  for _, m in ipairs(messages) do
    local citations = workspace.extract_citations(m.raw_text or m.text or "", ws_root)
    for _, cite in ipairs(citations or {}) do
      if type(cite.path) == "string" and cite.path ~= "" then
        cited_files[cite.path] = true
        local loc = cite.label
          or (cite.lnum and string.format("%s:%d", cite.path, cite.lnum) or cite.path)
        add_unique(evidence_paths, seen_ev, loc)
      end
    end
  end

  for _, att in ipairs(attachments or {}) do
    if type(att.path) == "string" and att.path ~= "" then
      cited_files[att.path] = true
      add_unique(evidence_paths, seen_ev, att.path)
    elseif type(att.id) == "string" and att.id ~= "" and att.kind == "comment" then
      add_unique(evidence_paths, seen_ev, "comment:" .. att.id)
    end
  end

  for _, c in ipairs(thread_comments or {}) do
    if type(c.file) == "string" and c.file ~= "" then
      cited_files[c.file] = true
    end
    add_unique(evidence_paths, seen_ev, merge_format.comment_location(c))
  end

  return evidence_paths, seen_ev, cited_files
end

local function collect_source_comments(th)
  local out = {}
  if not th or not th.ws_id then
    return out
  end
  for _, c in ipairs(comments.list(th.ws_id)) do
    local is_closed = c.persisted == "dismissed" or c.confirmation == "resolved"
    local is_targeted = c.target_thread_id == th.id
    if not is_closed and is_targeted then
      table.insert(out, {
        id = c.id,
        file = c.file,
        range = c.range,
        location = merge_format.comment_location(c),
        summary = merge_format.compact_text(merge_format.comment_latest_text(c), 140),
      })
    end
  end
  return out
end

local function shared_file_topic(files_a, files_b)
  local shared = {}
  for path in pairs(files_a or {}) do
    if files_b and files_b[path] then
      table.insert(shared, path)
    end
  end
  table.sort(shared)
  return shared[1]
end

local function select_compared_claims(a, b)
  local claim_a = a.primary_conclusion
  local claim_b = b.primary_conclusion
  local comparing_decisions = a.has_decision_attachment and b.has_decision_attachment

  -- Identical shared decision notes (e.g., two branches inheriting a thread-level decision
  -- attachment) must not mask diverging branch assistant conclusions.
  if comparing_decisions and claim_a ~= nil and claim_b ~= nil then
    if normalize_claim(claim_a) == normalize_claim(claim_b) then
      claim_a = a.assistant_conclusion
      claim_b = b.assistant_conclusion
      comparing_decisions = false
    end
  end

  return claim_a, claim_b, comparing_decisions
end

local function is_conflicting_pair(a, b)
  local claim_a, claim_b, comparing_decisions = select_compared_claims(a, b)
  if claim_a == nil or claim_b == nil then
    return false, nil, nil, nil
  end
  local norm_a = normalize_claim(claim_a)
  local norm_b = normalize_claim(claim_b)
  if norm_a == "" or norm_b == "" or norm_a == norm_b then
    return false, nil, nil, nil
  end

  if comparing_decisions then
    return true, "diverging decisions", claim_a, claim_b
  end

  local shared_file = shared_file_topic(a.cited_files, b.cited_files)
  if shared_file then
    return true, shared_file, claim_a, claim_b
  end

  if a.group_id ~= nil and a.group_id == b.group_id and a.group_strategy == "common_prefix" then
    return true, "diverged lineage conclusions", claim_a, claim_b
  end

  local pos_a = match_any(norm_a, POSITIVE_STANCE)
  local neg_a = match_any(norm_a, NEGATIVE_STANCE)
  local pos_b = match_any(norm_b, POSITIVE_STANCE)
  local neg_b = match_any(norm_b, NEGATIVE_STANCE)
  if (pos_a and neg_b) or (neg_a and pos_b) then
    return true, "opposing recommendations", claim_a, claim_b
  end

  if match_any(norm_a, APPROACH_PATTERNS) and match_any(norm_b, APPROACH_PATTERNS) then
    return true, "competing approaches", claim_a, claim_b
  end

  return false, nil, nil, nil
end

--- Build structured per-source suffix comparison and unresolved conflicts from lineage analysis.
---@param analysis table
---@return table comparison
function M.build_comparison(analysis)
  local validation = analysis and analysis.validation or {}
  local threads = validation.sources or {}
  local source_refs = validation.source_refs or {}

  local group_by_key = {}
  for _, group in ipairs(analysis and analysis.groups or {}) do
    for _, key in ipairs(group.source_keys or {}) do
      group_by_key[key] = group
    end
  end

  local items = {}
  for idx, src in ipairs(analysis and analysis.sources or {}) do
    local th = threads[idx] or {}
    local ref = src.ref or source_refs[idx] or {}
    local ws = th.ws_id and workspace.get(th.ws_id) or nil
    local ws_root = ws and ws.root or nil
    local ws_name = ws and ws.name or tostring(th.ws_id or "")
    local ws_branch = ws and ws.branch or "HEAD"
    local group = group_by_key[src.key]

    local raw_suffix_entries
    if src.materialized and group and group.suffixes and group.suffixes[src.key] then
      raw_suffix_entries = group.suffixes[src.key]
    elseif src.materialized then
      raw_suffix_entries = src.path or {}
    else
      raw_suffix_entries = th.messages or {}
    end

    local all_suffix_msgs = collect_messages_from_entries(raw_suffix_entries)
    local suffix_messages = take_tail(all_suffix_msgs, MAX_SUFFIX_MESSAGES)

    local assistant_conclusions = {}
    for _, m in ipairs(all_suffix_msgs) do
      if m.role == "assistant" then
        table.insert(assistant_conclusions, m.text)
      end
    end

    local decision_notes = {}
    for _, att in ipairs(ref.attachments or {}) do
      if att.kind == "decision" and type(att.note) == "string" and att.note ~= "" then
        table.insert(decision_notes, merge_format.compact_text(att.note, MAX_SNIPPET_LEN))
      end
    end

    local conclusions = take_tail(assistant_conclusions, MAX_CONCLUSIONS)
    for _, note in ipairs(decision_notes) do
      table.insert(conclusions, "Decision: " .. note)
    end
    if #conclusions == 0 and #suffix_messages > 0 then
      table.insert(conclusions, suffix_messages[#suffix_messages].text)
    end

    local thread_comments = collect_source_comments(th)
    local evidence_paths, seen_ev, cited_files =
      collect_file_evidence(all_suffix_msgs, ref.attachments, thread_comments, ws_root)

    if type(src.session_file) == "string" and src.session_file ~= "" then
      local rel_sess = (
        type(ws_root) == "string"
        and ws_root ~= ""
        and workspace.relative_path(ws_root, src.session_file)
      ) or src.session_file
      local sess_ref = src.effective_entry_id and (rel_sess .. "#" .. src.effective_entry_id)
        or rel_sess
      add_unique(evidence_paths, seen_ev, sess_ref)
    end

    local primary_conclusion = nil
    if #decision_notes > 0 then
      primary_conclusion = decision_notes[#decision_notes]
    elseif #assistant_conclusions > 0 then
      primary_conclusion = assistant_conclusions[#assistant_conclusions]
    end

    local strategy_label = "handoff"
    if group then
      if group.role == "primary" and group.strategy == "common_prefix" then
        strategy_label = "common_prefix (primary lineage)"
      elseif group.strategy == "common_prefix" then
        strategy_label = "structured reference (secondary lineage)"
      else
        strategy_label = "handoff"
      end
    end

    table.insert(items, {
      index = idx,
      key = src.key,
      thread_id = src.thread_id,
      title = th.title or src.thread_id,
      label = build_source_label(th, src),
      workspace_id = th.ws_id,
      workspace_name = ws_name,
      workspace_root = ws_root,
      branch = ws_branch,
      origin = th.origin or "new",
      status = th.status or "idle",
      session_file = src.session_file,
      branch_leaf_entry_id = src.branch_leaf_entry_id,
      cutoff_entry_id = src.cutoff_entry_id,
      effective_entry_id = src.effective_entry_id,
      truncated = src.truncated == true,
      materialized = src.materialized == true,
      group_id = group and group.id or nil,
      group_role = group and group.role or "secondary",
      group_strategy = group and group.strategy or "handoff",
      strategy_label = strategy_label,
      suffix_entry_count = #raw_suffix_entries,
      suffix_messages = suffix_messages,
      conclusions = conclusions,
      primary_conclusion = primary_conclusion,
      assistant_conclusion = assistant_conclusions[#assistant_conclusions],
      has_decision_attachment = #decision_notes > 0,
      evidence_paths = evidence_paths,
      cited_files = cited_files,
      attachments = vim.deepcopy(ref.attachments or {}),
    })
  end

  local conflicts = {}
  for i = 1, #items - 1 do
    for j = i + 1, #items do
      local a = items[i]
      local b = items[j]
      local conflicting, topic, claim_a, claim_b = is_conflicting_pair(a, b)
      if conflicting then
        local ev = {}
        local seen = {}
        for _, p in ipairs(a.evidence_paths) do
          add_unique(ev, seen, p)
        end
        for _, p in ipairs(b.evidence_paths) do
          add_unique(ev, seen, p)
        end
        table.insert(conflicts, {
          id = "conflict-" .. tostring(#conflicts + 1),
          topic = topic,
          status = "pending_decision",
          status_label = merge_format.PENDING_DECISION_LABEL,
          source_a = {
            key = a.key,
            label = a.label,
            conclusion = claim_a,
            evidence_paths = vim.deepcopy(a.evidence_paths),
          },
          source_b = {
            key = b.key,
            label = b.label,
            conclusion = claim_b,
            evidence_paths = vim.deepcopy(b.evidence_paths),
          },
          evidence_paths = ev,
        })
      end
    end
  end

  return {
    sources = items,
    conflicts = conflicts,
  }
end

return M
