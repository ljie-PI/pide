--- Source Thread, branch/cutoff, and merged-thread context extraction for subagent tasks.
local thread = require("pide.thread")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local MAX_EXCERPT_MESSAGES = 6
local MAX_MESSAGE_SNIPPET = 240
local MAX_NOTE_LEN = 220

---@param text any
---@param max_len? integer
---@return string
function M.compact_text(text, max_len)
  local clean = vim.trim((tostring(text or "")):gsub("%s+", " "))
  if clean == "" then
    return ""
  end
  local limit = max_len or MAX_MESSAGE_SNIPPET
  if #clean > limit then
    return clean:sub(1, limit - 3) .. "..."
  end
  return clean
end

---@param th table|nil
---@return boolean
function M.is_merged_thread(th)
  if type(th) ~= "table" then
    return false
  end
  return th.origin == "merge"
    or (type(th.parent_ids) == "table" and #th.parent_ids >= 2)
    or (type(th.source_refs) == "table" and #th.source_refs > 0)
    or type(th.merge_record) == "table"
end

local function format_structured_conflict(cf)
  if type(cf) == "string" then
    return util.non_empty(cf)
  end
  if type(cf) ~= "table" then
    return nil
  end
  local parts = {}
  local topic = util.non_empty(cf.topic) or util.non_empty(cf.id)
  if topic then
    table.insert(parts, topic)
  end
  if type(cf.source_a) == "table" then
    local lbl = util.non_empty(cf.source_a.label) or "Source A"
    local conc = M.compact_text(cf.source_a.conclusion, 140)
    if conc ~= "" then
      table.insert(parts, string.format("Source A (%s): %s", lbl, conc))
    end
  end
  if type(cf.source_b) == "table" then
    local lbl = util.non_empty(cf.source_b.label) or "Source B"
    local conc = M.compact_text(cf.source_b.conclusion, 140)
    if conc ~= "" then
      table.insert(parts, string.format("Source B (%s): %s", lbl, conc))
    end
  end
  if type(cf.evidence_paths) == "table" and #cf.evidence_paths > 0 then
    table.insert(parts, "evidence=" .. table.concat(cf.evidence_paths, ", "))
  end
  if util.non_empty(cf.summary) then
    table.insert(parts, M.compact_text(cf.summary, 160))
  end
  if util.non_empty(cf.status_label) then
    table.insert(parts, cf.status_label)
  end
  return #parts > 0 and table.concat(parts, " | ") or nil
end

local function is_no_conflict_line(text)
  local lower = text:lower()
  return lower:find("none detected", 1, true) ~= nil
    or lower == "conflicts: none"
    or lower == "none"
end

local function parse_summary_conflicts(summary_text)
  if type(summary_text) ~= "string" or summary_text == "" then
    return {}
  end
  local in_conflicts = false
  local blocks = {}
  local current = nil

  local function flush()
    if current and #current > 0 then
      local joined = table.concat(current, " | ")
      if not is_no_conflict_line(joined) then
        table.insert(blocks, joined)
      end
    end
    current = nil
  end

  for line in (summary_text .. "\n"):gmatch("(.-)\n") do
    local trimmed = vim.trim(line)
    if trimmed:match("^##+%s") then
      local lower = trimmed:lower()
      if trimmed:match("^##%s") then
        flush()
        in_conflicts = lower:find("conflict", 1, true) ~= nil
          or lower:find("unresolved", 1, true) ~= nil
      elseif in_conflicts and lower:find("unresolved workspace comments", 1, true) then
        flush()
        in_conflicts = false
      end
    elseif in_conflicts and trimmed ~= "" then
      local is_sub_bullet = line:match("^%s%s+[-*]%s+") ~= nil
      local bullet_body = trimmed:match("^[-*]%s+(.+)$")
      if is_sub_bullet and current then
        table.insert(current, bullet_body or trimmed)
      elseif bullet_body then
        flush()
        if not is_no_conflict_line(bullet_body) then
          current = { bullet_body }
        end
      elseif current then
        table.insert(current, trimmed)
      end
    end
  end
  flush()
  return blocks
end

---@param th table
---@param summary_text string|nil
---@return string[]
function M.extract_unresolved_conflicts(th, summary_text)
  local out = {}
  local seen = {}
  local function add(item)
    if type(item) ~= "string" then
      return
    end
    local trimmed = vim.trim(item)
    if trimmed ~= "" and not seen[trimmed] then
      seen[trimmed] = true
      table.insert(out, trimmed)
    end
  end

  local raw_lists = {
    type(th.conflicts) == "table" and th.conflicts or nil,
    type(th.merge_record) == "table"
        and type(th.merge_record.conflicts) == "table"
        and th.merge_record.conflicts
      or nil,
  }
  for _, list in ipairs(raw_lists) do
    for _, cf in ipairs(list) do
      add(format_structured_conflict(cf))
    end
  end
  for _, parsed in ipairs(parse_summary_conflicts(summary_text)) do
    add(parsed)
  end
  return out
end

local function collect_merged_parent_ids(th)
  local out = {}
  local seen = {}
  local function add_id(id)
    local val = util.non_empty(id)
    if val and not seen[val] then
      seen[val] = true
      table.insert(out, val)
    end
  end
  for _, id in ipairs(th.parent_ids or {}) do
    add_id(id)
  end
  if type(th.merge_record) == "table" then
    for _, id in ipairs(th.merge_record.parent_ids or {}) do
      add_id(id)
    end
  end
  for _, ref in ipairs(th.source_refs or {}) do
    if type(ref) == "table" then
      add_id(ref.thread_id)
    end
  end
  if type(th.merge_record) == "table" then
    for _, ref in ipairs(th.merge_record.source_refs or {}) do
      if type(ref) == "table" then
        add_id(ref.thread_id)
      end
    end
  end
  return out
end

local function collect_merged_lineage(th)
  local out = {}
  local seen = {}

  local function add_ref(ref)
    if type(ref) ~= "table" then
      return
    end
    local tid = util.non_empty(ref.thread_id)
    local leaf = util.non_empty(ref.branch_leaf_entry_id)
      or util.non_empty(ref.leaf_entry_id)
      or util.non_empty(ref.entry_id)
    local cutoff = util.non_empty(ref.cutoff_entry_id)
    if not tid and not leaf then
      return
    end
    local key = string.format("%s|%s|%s", tid or "", leaf or "", cutoff or "")
    if seen[key] then
      return
    end
    seen[key] = true
    table.insert(out, {
      thread_id = tid,
      title = util.non_empty(ref.title),
      ws_id = util.non_empty(ref.workspace_id) or util.non_empty(ref.ws_id),
      workspace_name = util.non_empty(ref.workspace_name),
      branch_leaf_id = leaf,
      cutoff_entry_id = cutoff,
    })
  end

  for _, ref in ipairs(th.source_refs or {}) do
    add_ref(ref)
  end
  if type(th.merge_record) == "table" then
    for _, ref in ipairs(th.merge_record.source_refs or {}) do
      add_ref(ref)
    end
    for _, item in ipairs(th.merge_record.lineage or {}) do
      add_ref(item)
    end
  end
  for _, item in ipairs(th.entry_lineage or {}) do
    if type(item) == "table" then
      add_ref(item)
    elseif type(item) == "string" and util.non_empty(item) then
      add_ref({ entry_id = item })
    end
  end

  local covered_threads = {}
  for _, link in ipairs(out) do
    if link.thread_id then
      covered_threads[link.thread_id] = true
    end
  end
  for _, pid in ipairs(collect_merged_parent_ids(th)) do
    if not covered_threads[pid] then
      local pth = thread.get(pid)
      add_ref({
        thread_id = pid,
        title = pth and pth.title or nil,
        ws_id = pth and pth.ws_id or nil,
        leaf_entry_id = pth and thread.resolve_fork_entry_id(pth) or nil,
      })
    end
  end
  return out
end

local function extract_merge_summary(th)
  local candidates = {
    th.included_summary,
    th.handoff_context,
    type(th.merge_record) == "table" and th.merge_record.included_summary or nil,
    type(th.merge_record) == "table" and th.merge_record.summary or nil,
  }
  for _, text in ipairs(candidates) do
    local non_empty = util.non_empty(text)
    if non_empty then
      return non_empty
    end
  end
  return nil
end

local function format_messages_excerpt(entries)
  if type(entries) ~= "table" or #entries == 0 then
    return nil
  end
  local filtered = {}
  for _, msg in ipairs(entries) do
    if type(msg) == "table" then
      local text = M.compact_text(msg.text, MAX_MESSAGE_SNIPPET)
      if text ~= "" then
        table.insert(filtered, {
          role = util.non_empty(msg.role) or "message",
          entry_id = util.non_empty(msg.entry_id),
          label = util.non_empty(msg.label),
          text = text,
        })
      end
    end
  end
  if #filtered == 0 then
    return nil
  end
  local start_idx = math.max(1, #filtered - MAX_EXCERPT_MESSAGES + 1)
  local lines = {}
  for i = start_idx, #filtered do
    local m = filtered[i]
    local meta = {}
    if m.entry_id then
      table.insert(meta, m.entry_id)
    end
    if m.label then
      table.insert(meta, "label=" .. m.label)
    end
    local tag = #meta > 0 and (" (" .. table.concat(meta, ", ") .. ")") or ""
    table.insert(lines, string.format("- [%s%s] %s", m.role, tag, m.text))
  end
  return table.concat(lines, "\n")
end

---@param source_thread_id string|nil
---@param opts? { branch_leaf_id?: string, entry_id?: string }
---@return PideTaskSourceRef|nil
function M.extract_source_ref(source_thread_id, opts)
  opts = opts or {}
  local tid = util.non_empty(source_thread_id)
  if not tid then
    return nil
  end
  local th = thread.get(tid)
  if not th then
    return nil
  end

  local req_branch = util.non_empty(opts.branch_leaf_id)
  local req_entry = util.non_empty(opts.entry_id)
  local entries = thread.get_history_entries(th.id, {
    branch_leaf_id = req_branch,
    entry_id = req_entry,
  }) or {}

  local effective_branch = req_branch
  if not effective_branch and not req_entry then
    effective_branch = thread.resolve_fork_entry_id(th)
    if not effective_branch and #entries > 0 then
      effective_branch = util.non_empty(entries[#entries].entry_id)
    end
  end

  local excerpt = format_messages_excerpt(entries)
  local merged = M.is_merged_thread(th)

  if merged then
    local merge_summary = extract_merge_summary(th)
    local parent_ids = collect_merged_parent_ids(th)
    local lineage = collect_merged_lineage(th)
    local unresolved_conflicts = M.extract_unresolved_conflicts(th, merge_summary)
    local strategy = util.non_empty(th.strategy)
      or (type(th.merge_record) == "table" and util.non_empty(th.merge_record.strategy))
      or "handoff"

    return {
      thread_id = th.id,
      title = util.non_empty(th.title) or th.id,
      ws_id = th.ws_id,
      origin = util.non_empty(th.origin) or "merge",
      branch_leaf_id = effective_branch,
      entry_id = req_entry,
      is_merged = true,
      strategy = strategy,
      parent_ids = parent_ids,
      lineage = lineage,
      merge_summary = merge_summary,
      unresolved_conflicts = unresolved_conflicts,
      excerpt = excerpt,
    }
  end

  local lineage = {}
  for _, item in ipairs(th.entry_lineage or {}) do
    if type(item) == "table" then
      table.insert(lineage, vim.deepcopy(item))
    elseif type(item) == "string" and util.non_empty(item) then
      table.insert(lineage, { entry_id = item })
    end
  end

  return {
    thread_id = th.id,
    title = util.non_empty(th.title) or th.id,
    ws_id = th.ws_id,
    origin = util.non_empty(th.origin) or "new",
    branch_leaf_id = effective_branch,
    entry_id = req_entry,
    is_merged = false,
    lineage = #lineage > 0 and lineage or nil,
    excerpt = excerpt,
  }
end

---@param source_ref table|nil
---@return table|nil
function M.build_attachment(source_ref)
  if type(source_ref) ~= "table" or not util.non_empty(source_ref.thread_id) then
    return nil
  end
  local id = source_ref.thread_id
  if util.non_empty(source_ref.entry_id) then
    id = id .. "@" .. source_ref.entry_id
  elseif util.non_empty(source_ref.branch_leaf_id) then
    id = id .. "@" .. source_ref.branch_leaf_id
  end

  local note_parts = {}
  local title = util.non_empty(source_ref.title) or source_ref.thread_id
  if source_ref.is_merged then
    local p_count = #(source_ref.parent_ids or {})
    local c_count = #(source_ref.unresolved_conflicts or {})
    table.insert(
      note_parts,
      string.format(
        "merged thread %s (strategy=%s, sources=%d, conflicts=%d)",
        title,
        tostring(source_ref.strategy or "handoff"),
        p_count,
        c_count
      )
    )
    if util.non_empty(source_ref.merge_summary) then
      table.insert(note_parts, M.compact_text(source_ref.merge_summary, 120))
    end
  else
    local tag = "thread " .. title
    if util.non_empty(source_ref.entry_id) then
      tag = tag .. " cutoff " .. source_ref.entry_id
    elseif util.non_empty(source_ref.branch_leaf_id) then
      tag = tag .. " branch " .. source_ref.branch_leaf_id
    end
    table.insert(note_parts, tag)
    if util.non_empty(source_ref.excerpt) then
      table.insert(note_parts, M.compact_text(source_ref.excerpt, 120))
    end
  end

  return {
    kind = "thread_branch",
    id = id,
    path = nil,
    revision = util.non_empty(source_ref.branch_leaf_id) or util.non_empty(source_ref.entry_id),
    note = M.compact_text(table.concat(note_parts, ": "), MAX_NOTE_LEN),
  }
end

local function has_attachment(attachments, kind, id)
  for _, att in ipairs(attachments or {}) do
    if type(att) == "table" and att.kind == kind and att.id == id then
      return true
    end
  end
  return false
end

---@param pkg table
function M.enrich_task_package(pkg)
  if type(pkg) ~= "table" then
    return
  end
  local extracted = M.extract_source_ref(pkg.source_thread_id, {
    branch_leaf_id = pkg.source_branch_leaf_id,
    entry_id = pkg.source_entry_id,
  })
  if extracted then
    pkg.source_ref = extracted
    if not pkg.source_branch_leaf_id and extracted.branch_leaf_id then
      pkg.source_branch_leaf_id = extracted.branch_leaf_id
    end
  end

  if type(pkg.source_ref) == "table" then
    local att = M.build_attachment(pkg.source_ref)
    if att and not has_attachment(pkg.attachments, att.kind, att.id) then
      table.insert(pkg.attachments, att)
    end
  end
end

---@param source_ws table|nil
---@return table[]
function M.project_threads(source_ws)
  local out = {}
  local pid = source_ws and source_ws.project_id or nil
  for _, th in ipairs(thread.list()) do
    local ws = workspace.get(th.ws_id)
    local th_pid = (ws and ws.project_id) or th.project_id
    if not pid or th_pid == pid or (source_ws and th.ws_id == source_ws.id) then
      table.insert(out, th)
    end
  end
  return out
end

---@param source_thread_id string|nil
---@param parent_thread_id string|nil
---@return string
function M.format_source_thread_value(source_thread_id, parent_thread_id)
  local tid = util.non_empty(source_thread_id)
  if not tid then
    return "(none)"
  end
  local th = thread.get(tid)
  if not th then
    return tid
  end
  local tags = {}
  if tid == parent_thread_id then
    table.insert(tags, "parent")
  else
    table.insert(tags, "other thread")
  end
  if M.is_merged_thread(th) then
    table.insert(tags, "merged")
  end
  return string.format(
    "%s (%s) [%s]",
    util.truncate_display_width(th.title or th.id, 30),
    th.id,
    table.concat(tags, ", ")
  )
end

---@param source_thread_id string|nil
---@param branch_leaf_id string|nil
---@param entry_id string|nil
---@return string
function M.format_source_branch_value(source_thread_id, branch_leaf_id, entry_id)
  local th = util.non_empty(source_thread_id) and thread.get(source_thread_id) or nil
  local b = util.non_empty(branch_leaf_id)
  local e = util.non_empty(entry_id)
  if e and b and b ~= e then
    return string.format("branch:%s · cutoff:%s", b, e)
  end
  if e then
    return "entry:" .. e
  end
  if b then
    return "branch:" .. b
  end
  if th and M.is_merged_thread(th) then
    return "(merged context)"
  end
  return "(active leaf)"
end

return M
