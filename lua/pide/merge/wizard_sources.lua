--- Step 1 source selection state: MergeSourceRef branches, cutoff nodes, and attachments.
local comments = require("pide.comments")
local merge_format = require("pide.merge.format")
local merge_lineage = require("pide.merge.lineage")
local merge_sources = require("pide.merge.sources")
local thread = require("pide.thread")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local uv = vim.uv

local function list_regular_files(dir)
  if type(dir) ~= "string" or dir == "" or vim.fn.isdirectory(dir) ~= 1 then
    return {}
  end
  local out = {}
  local handle = uv.fs_scandir(dir)
  if not handle then
    return out
  end
  while true do
    local name, ftype = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if not name:match("^%.") and not name:match("%.tmp$") then
      local full = dir .. "/" .. name
      if ftype == "file" or (ftype == nil and vim.fn.filereadable(full) == 1) then
        table.insert(out, name)
      end
    end
  end
  table.sort(out)
  return out
end

local function first_non_empty_line(path)
  if vim.fn.filereadable(path) ~= 1 then
    return nil
  end
  local ok, lines = pcall(vim.fn.readfile, path, "", 12)
  if not ok or type(lines) ~= "table" then
    return nil
  end
  for _, line in ipairs(lines) do
    local trimmed = vim.trim(line:gsub("^#+%s*", ""))
    if trimmed ~= "" then
      return merge_format.compact_text(trimmed, 80)
    end
  end
  return nil
end

local function find_session_file(th, ref)
  return merge_lineage.resolve_source_session_file(ref, th)
end

local function entry_snippet(entry)
  if type(entry) ~= "table" then
    return ""
  end
  local msg = entry.type == "message" and entry.message or entry
  if type(msg) ~= "table" then
    return tostring(entry.type or "")
  end
  if type(msg.text) == "string" and msg.text ~= "" then
    return merge_format.compact_text(msg.text, 54)
  end
  if type(msg.content) == "string" and msg.content ~= "" then
    return merge_format.compact_text(msg.content, 54)
  end
  if type(msg.content) == "table" then
    for _, block in ipairs(msg.content) do
      if type(block) == "table" and block.type == "text" and type(block.text) == "string" then
        local txt = merge_format.compact_text(block.text, 54)
        if txt ~= "" then
          return txt
        end
      end
    end
  end
  return tostring(msg.role or entry.type or "")
end

local function branch_cutoff_slot(thread_id, leaf_id)
  return tostring(thread_id) .. "|" .. tostring(leaf_id or "")
end

local function attachment_key(att)
  return table.concat({
    tostring(att.kind or ""),
    tostring(att.id or ""),
    tostring(att.path or ""),
    tostring(att.note or ""),
  }, "|")
end

local function plan_summary_note(plan)
  if type(plan) == "string" then
    return merge_format.compact_text(plan, 80)
  end
  if type(plan) ~= "table" then
    return nil
  end
  local goal = type(plan.goal) == "string" and vim.trim(plan.goal) or ""
  local item_count = type(plan.items) == "table" and #plan.items or 0
  local loose_count = type(plan.loose) == "table" and #plan.loose or 0
  local total = item_count + loose_count
  if goal ~= "" and total > 0 then
    return merge_format.compact_text(string.format("%s (%d items)", goal, total), 80)
  end
  if goal ~= "" then
    return merge_format.compact_text(goal, 80)
  end
  if total > 0 then
    return string.format("Structured plan (%d items)", total)
  end
  return "Thread plan"
end

local function discover_attachments(st, th)
  local list = {}
  local seen = {}
  local function push(raw)
    local att, err = merge_sources.validate_attachment(raw)
    if not att or err then
      return
    end
    local key = attachment_key(att)
    if seen[key] then
      return
    end
    seen[key] = true
    table.insert(list, { key = key, attachment = att })
  end

  local ws = workspace.get(th.ws_id)
  if th.plan ~= nil then
    local rev = type(th.plan) == "table" and th.plan.revision ~= nil and tostring(th.plan.revision)
      or nil
    push({
      kind = "plan",
      id = "thread-plan",
      revision = rev,
      note = plan_summary_note(th.plan),
    })
  end

  if ws and type(ws.root) == "string" and ws.root ~= "" then
    for _, name in ipairs(list_regular_files(ws.root .. "/.pide/plans")) do
      local rel = ".pide/plans/" .. name
      push({
        kind = "plan",
        id = name,
        path = rel,
        note = first_non_empty_line(ws.root .. "/" .. rel),
      })
    end
    for _, name in ipairs(list_regular_files(ws.root .. "/.pide/artifacts")) do
      local rel = ".pide/artifacts/" .. name
      push({
        kind = "artifact",
        id = name,
        path = rel,
        note = first_non_empty_line(ws.root .. "/" .. rel),
      })
    end
  end

  for _, c in ipairs(comments.list(th.ws_id)) do
    local is_closed = c.persisted == "dismissed" or c.confirmation == "resolved"
    local is_targeted = c.target_thread_id == th.id
    local is_unscoped_draft = c.target_thread_id == nil and c.persisted == "draft"
    if not is_closed and (is_targeted or is_unscoped_draft) then
      push({
        kind = "comment",
        id = c.id,
        path = c.file,
        revision = c.base_ref,
        note = merge_format.compact_text(merge_format.comment_latest_text(c), 80),
      })
    end
  end

  for _, att in ipairs(st.custom_attachments[th.id] or {}) do
    push(att)
  end

  return list
end

local function make_ref(th, session_file, leaf_id, cutoff_id)
  local ref = {
    thread_id = th.id,
    session_file = session_file,
    branch_leaf_entry_id = leaf_id,
    cutoff_entry_id = cutoff_id,
    attachments = {},
  }
  ref.key = merge_sources.source_key(ref)
  return ref
end

local function resolve_default_leaf(th, parsed)
  if parsed and type(parsed.by_id) == "table" then
    if type(th.leaf_entry_id) == "string" and parsed.by_id[th.leaf_entry_id] then
      return th.leaf_entry_id
    end
    return parsed.latest_leaf_id
  end
  return util.non_empty(th.leaf_entry_id)
end

---@param st table
---@param opts? table
function M.init_state(st, opts)
  opts = opts or {}
  st.selected_refs = {}
  st.expanded = {}
  st.branch_cutoffs = {}
  st.custom_cutoffs = {}
  st.selected_attachments = {}
  st.custom_attachments = {}
  st.step1_items = {}
  st.row_meta = {}

  for _, tid in ipairs(opts.preselect_ids or {}) do
    local th = thread.get(tid)
    if th then
      local sf = find_session_file(th)
      local parsed = sf and merge_lineage.parse_session(sf) or nil
      local leaf = resolve_default_leaf(th, parsed)
      local ref = make_ref(th, sf, leaf, nil)
      st.selected_refs[ref.key] = ref
    end
  end

  for _, raw_ref in ipairs(opts.preselect_refs or {}) do
    local norm = merge_sources.normalize_source_ref(raw_ref)
    if norm then
      local th = thread.get(norm.thread_id)
      if th then
        local sf = find_session_file(th, norm)
        local parsed = sf and merge_lineage.parse_session(sf) or nil
        local leaf = norm.branch_leaf_entry_id
        if leaf == nil and norm.cutoff_entry_id == nil then
          leaf = resolve_default_leaf(th, parsed)
        end
        local ref = make_ref(th, sf, leaf, norm.cutoff_entry_id)
        st.selected_refs[ref.key] = ref
        if norm.cutoff_entry_id and leaf then
          st.branch_cutoffs[branch_cutoff_slot(th.id, leaf)] = norm.cutoff_entry_id
        end
        for _, att in ipairs(norm.attachments or {}) do
          st.selected_attachments[ref.key] = st.selected_attachments[ref.key] or {}
          local key = attachment_key(att)
          st.selected_attachments[ref.key][key] = vim.deepcopy(att)
          st.custom_attachments[th.id] = st.custom_attachments[th.id] or {}
          table.insert(st.custom_attachments[th.id], vim.deepcopy(att))
        end
      end
    end
  end
end

local function count_thread_selected_refs(st, thread_id)
  local count = 0
  for _, ref in pairs(st.selected_refs or {}) do
    if ref.thread_id == thread_id then
      count = count + 1
    end
  end
  return count
end

local function count_selected_attachments(st, ref_key)
  local map = st.selected_attachments[ref_key]
  if type(map) ~= "table" then
    return 0
  end
  local count = 0
  for _ in pairs(map) do
    count = count + 1
  end
  return count
end

local function default_ref_key(item)
  if type(item.default_ref_key) == "string" then
    return item.default_ref_key
  end
  return make_ref(item.thread, item.session_file, item.default_leaf, item.default_cutoff).key
end

local function thread_attachment_ref_keys(st, thread_id, fallback_ref_key)
  local keys = {}
  local seen = {}
  for key, ref in pairs(st.selected_refs or {}) do
    if ref.thread_id == thread_id and not seen[key] then
      seen[key] = true
      table.insert(keys, key)
    end
  end
  if #keys == 0 and type(fallback_ref_key) == "string" and fallback_ref_key ~= "" then
    table.insert(keys, fallback_ref_key)
  end
  table.sort(keys)
  return keys
end

local function resolve_target_ref_keys(st, item, meta)
  if meta and meta.ref and type(meta.ref.key) == "string" then
    return { meta.ref.key }
  end
  return thread_attachment_ref_keys(st, item.thread.id, default_ref_key(item))
end

local function attachment_selected_for_refs(st, ref_keys, att_key)
  if #ref_keys == 0 then
    return false
  end
  for _, ref_key in ipairs(ref_keys) do
    local map = st.selected_attachments[ref_key]
    if type(map) ~= "table" or map[att_key] == nil then
      return false
    end
  end
  return true
end

local function toggle_attachment_for_refs(st, ref_keys, att_key, attachment)
  local remove = attachment_selected_for_refs(st, ref_keys, att_key)
  for _, ref_key in ipairs(ref_keys) do
    st.selected_attachments[ref_key] = st.selected_attachments[ref_key] or {}
    if remove then
      st.selected_attachments[ref_key][att_key] = nil
    else
      st.selected_attachments[ref_key][att_key] = vim.deepcopy(attachment)
    end
  end
end

local function ref_selected_attachments(st, thread_id, ref_key)
  local selected_map = st.selected_attachments[ref_key] or {}
  local out = {}
  local seen = {}
  for _, item in ipairs(st.step1_items or {}) do
    if item.thread.id == thread_id then
      for _, att_entry in ipairs(item.attachments or {}) do
        if selected_map[att_entry.key] and not seen[att_entry.key] then
          seen[att_entry.key] = true
          table.insert(out, vim.deepcopy(att_entry.attachment))
        end
      end
      break
    end
  end
  for key, att in pairs(selected_map) do
    if not seen[key] then
      seen[key] = true
      table.insert(out, vim.deepcopy(att))
    end
  end
  return out
end

--- Prepare Step 1 thread inspection snapshot (branches, cutoffs, attachments) for rendering.
---@param st table
---@param project_threads table[]
function M.prepare_step1(st, project_threads)
  st.sources = project_threads or {}
  local items = {}

  for _, th in ipairs(st.sources) do
    local sf = find_session_file(th)
    local parsed = sf and merge_lineage.parse_session(sf) or nil
    local default_leaf = resolve_default_leaf(th, parsed)
    local default_cutoff = st.branch_cutoffs[branch_cutoff_slot(th.id, default_leaf)]
    local default_ref = make_ref(th, sf, default_leaf, default_cutoff)
    local branches = {}
    local thread_ref_keys = { [default_ref.key] = true }

    if parsed then
      local leaves = merge_lineage.list_branch_leaves(parsed) or {}
      for _, leaf in ipairs(leaves) do
        local cutoff = st.branch_cutoffs[branch_cutoff_slot(th.id, leaf.entry_id)]
        local ref = make_ref(th, sf, leaf.entry_id, cutoff)
        thread_ref_keys[ref.key] = true
        local leaf_entry = parsed.by_id[leaf.entry_id]
        table.insert(branches, {
          entry_id = leaf.entry_id,
          label = leaf.label,
          depth = leaf.depth,
          role = leaf.role,
          snippet = entry_snippet(leaf_entry),
          cutoff_entry_id = cutoff,
          ref = ref,
          selected = st.selected_refs[ref.key] ~= nil,
          is_default = leaf.entry_id == default_leaf,
          attachment_selected_count = count_selected_attachments(st, ref.key),
        })
      end
    end

    local custom_cutoffs = {}
    for _, spec in ipairs(st.custom_cutoffs[th.id] or {}) do
      local ref = make_ref(th, sf, spec.branch_leaf_entry_id, spec.cutoff_entry_id)
      thread_ref_keys[ref.key] = true
      local cut_entry = parsed and parsed.by_id[spec.cutoff_entry_id] or nil
      table.insert(custom_cutoffs, {
        branch_leaf_entry_id = spec.branch_leaf_entry_id,
        cutoff_entry_id = spec.cutoff_entry_id,
        snippet = entry_snippet(cut_entry),
        ref = ref,
        selected = st.selected_refs[ref.key] ~= nil,
        attachment_selected_count = count_selected_attachments(st, ref.key),
      })
    end

    for key, ref in pairs(st.selected_refs or {}) do
      if ref.thread_id == th.id then
        thread_ref_keys[key] = true
      end
    end

    local attachments = discover_attachments(st, th)
    local inline_ref_keys = thread_attachment_ref_keys(st, th.id, default_ref.key)
    for _, att_entry in ipairs(attachments) do
      att_entry.selected = attachment_selected_for_refs(st, inline_ref_keys, att_entry.key)
    end
    local att_selected_count = 0
    for ref_key in pairs(thread_ref_keys) do
      att_selected_count = att_selected_count + count_selected_attachments(st, ref_key)
    end

    table.insert(items, {
      thread = th,
      session_file = sf,
      parsed = parsed,
      default_leaf = default_leaf,
      default_cutoff = default_cutoff,
      default_ref_key = default_ref.key,
      expanded = st.expanded[th.id] == true,
      selected_ref_count = count_thread_selected_refs(st, th.id),
      branches = branches,
      custom_cutoffs = custom_cutoffs,
      attachments = attachments,
      attachment_selected_count = att_selected_count,
    })
  end

  st.step1_items = items
end

local function find_item(st, thread_id)
  for _, item in ipairs(st.step1_items or {}) do
    if item.thread.id == thread_id then
      return item
    end
  end
  return nil
end

--- Build ordered `MergeSourceRef[]` from Step 1 selections with attached `PideContextAttachment[]`.
---@param st table
---@return PideMergeSourceRef[]
function M.selected_source_refs(st)
  local refs = {}
  local seen = {}

  local function emit(raw_ref)
    if not raw_ref or seen[raw_ref.key] then
      return
    end
    seen[raw_ref.key] = true
    local atts = ref_selected_attachments(st, raw_ref.thread_id, raw_ref.key)
    table.insert(refs, {
      thread_id = raw_ref.thread_id,
      session_file = raw_ref.session_file,
      branch_leaf_entry_id = raw_ref.branch_leaf_entry_id,
      cutoff_entry_id = raw_ref.cutoff_entry_id,
      attachments = vim.deepcopy(atts),
      key = raw_ref.key,
    })
  end

  for _, item in ipairs(st.step1_items or {}) do
    local th = item.thread
    for _, br in ipairs(item.branches) do
      if st.selected_refs[br.ref.key] then
        emit(br.ref)
      end
    end
    for _, cut in ipairs(item.custom_cutoffs) do
      if st.selected_refs[cut.ref.key] then
        emit(cut.ref)
      end
    end
    -- Catch default/unmaterialized or preselected refs not represented as a branch leaf.
    local default_ref = make_ref(th, item.session_file, item.default_leaf, item.default_cutoff)
    if st.selected_refs[default_ref.key] then
      emit(default_ref)
    end
    for key, ref in pairs(st.selected_refs or {}) do
      if ref.thread_id == th.id and not seen[key] then
        emit(ref)
      end
    end
  end

  return refs
end

---@param st table
---@return integer
function M.selected_ref_count(st)
  local count = 0
  for _ in pairs(st.selected_refs or {}) do
    count = count + 1
  end
  return count
end

---@param st table
---@param row integer
---@return string|nil focus_key
function M.toggle_row(st, row)
  local meta = st.row_meta and st.row_meta[row]
  if not meta then
    return nil
  end
  local item = find_item(st, meta.thread_id)
  if not item then
    return nil
  end

  if meta.kind == "thread" then
    if count_thread_selected_refs(st, meta.thread_id) > 0 then
      for key, ref in pairs(st.selected_refs) do
        if ref.thread_id == meta.thread_id then
          st.selected_refs[key] = nil
        end
      end
    else
      local ref = make_ref(item.thread, item.session_file, item.default_leaf, item.default_cutoff)
      st.selected_refs[ref.key] = ref
    end
    return meta.focus_key
  end

  if meta.kind == "branch" or meta.kind == "cutoff" then
    local ref = meta.ref
    if st.selected_refs[ref.key] then
      st.selected_refs[ref.key] = nil
    else
      st.selected_refs[ref.key] = ref
    end
    return meta.focus_key
  end

  if meta.kind == "attachment" then
    local target_ref_keys = resolve_target_ref_keys(st, item, meta)
    toggle_attachment_for_refs(st, target_ref_keys, meta.att_key, meta.attachment)
    return meta.focus_key
  end

  return meta.focus_key
end

---@param st table
---@param row integer
---@param mode "toggle"|"expand"|"collapse"
---@return string|nil focus_key
function M.set_expand(st, row, mode)
  local meta = st.row_meta and st.row_meta[row]
  if not meta then
    return nil
  end
  local tid = meta.thread_id
  local currently = st.expanded[tid] == true
  local next_state = currently
  if mode == "toggle" then
    next_state = not currently
  elseif mode == "expand" then
    next_state = true
  elseif mode == "collapse" then
    next_state = false
  end
  st.expanded[tid] = next_state or nil
  if not next_state then
    return "thread:" .. tid
  end
  return meta.focus_key
end

local function resolve_target_branch_leaf(item, meta)
  if meta.kind == "branch" and meta.branch_leaf_entry_id then
    return meta.branch_leaf_entry_id
  end
  if meta.kind == "cutoff" and meta.branch_leaf_entry_id then
    return meta.branch_leaf_entry_id
  end
  return item.default_leaf
end

local function apply_branch_cutoff(st, item, leaf_id, cutoff_id)
  local slot = branch_cutoff_slot(item.thread.id, leaf_id)
  local old_cutoff = st.branch_cutoffs[slot]
  local old_ref = make_ref(item.thread, item.session_file, leaf_id, old_cutoff)
  local was_selected = st.selected_refs[old_ref.key] ~= nil
  if was_selected then
    st.selected_refs[old_ref.key] = nil
  end
  st.branch_cutoffs[slot] = cutoff_id
  local new_ref = make_ref(item.thread, item.session_file, leaf_id, cutoff_id)
  if old_ref.key ~= new_ref.key and st.selected_attachments[old_ref.key] then
    local kept_as_custom = false
    for _, cut in ipairs(item.custom_cutoffs or {}) do
      if cut.ref and cut.ref.key == old_ref.key then
        kept_as_custom = true
        break
      end
    end
    if not st.selected_attachments[new_ref.key] then
      st.selected_attachments[new_ref.key] = vim.deepcopy(st.selected_attachments[old_ref.key])
    end
    if not kept_as_custom then
      st.selected_attachments[old_ref.key] = nil
    end
  end
  if cutoff_id ~= nil or was_selected then
    st.selected_refs[new_ref.key] = new_ref
  end
end

local function add_custom_cutoff(st, item, leaf_id, cutoff_id)
  st.custom_cutoffs[item.thread.id] = st.custom_cutoffs[item.thread.id] or {}
  local list = st.custom_cutoffs[item.thread.id]
  local ref = make_ref(item.thread, item.session_file, leaf_id, cutoff_id)
  local exists = false
  for _, spec in ipairs(list) do
    if spec.branch_leaf_entry_id == leaf_id and spec.cutoff_entry_id == cutoff_id then
      exists = true
      break
    end
  end
  if not exists then
    table.insert(list, {
      branch_leaf_entry_id = leaf_id,
      cutoff_entry_id = cutoff_id,
    })
  end
  st.selected_refs[ref.key] = ref
  st.expanded[item.thread.id] = true
  return "cutoff:" .. ref.key
end

local function update_custom_cutoff(st, item, leaf_id, old_cutoff_id, new_cutoff_id)
  local list = st.custom_cutoffs[item.thread.id] or {}
  local old_ref = make_ref(item.thread, item.session_file, leaf_id, old_cutoff_id)
  local was_selected = st.selected_refs[old_ref.key] ~= nil
  local branch_cutoff = st.branch_cutoffs[branch_cutoff_slot(item.thread.id, leaf_id)]
  local branch_ref = make_ref(item.thread, item.session_file, leaf_id, branch_cutoff)
  local kept_by_branch = branch_ref.key == old_ref.key

  local match_idx = nil
  for i, spec in ipairs(list) do
    if spec.branch_leaf_entry_id == leaf_id and spec.cutoff_entry_id == old_cutoff_id then
      match_idx = i
      break
    end
  end

  if new_cutoff_id == nil then
    if match_idx then
      table.remove(list, match_idx)
    end
    if not kept_by_branch then
      st.selected_refs[old_ref.key] = nil
      st.selected_attachments[old_ref.key] = nil
    end
    if leaf_id then
      return "branch:" .. item.thread.id .. ":" .. leaf_id
    end
    return "thread:" .. item.thread.id
  end

  if new_cutoff_id == old_cutoff_id then
    return "cutoff:" .. old_ref.key
  end

  local new_ref = make_ref(item.thread, item.session_file, leaf_id, new_cutoff_id)
  local dup_idx = nil
  for i, spec in ipairs(list) do
    if spec.branch_leaf_entry_id == leaf_id and spec.cutoff_entry_id == new_cutoff_id then
      dup_idx = i
      break
    end
  end

  if dup_idx then
    if match_idx then
      table.remove(list, match_idx)
    end
  elseif match_idx then
    list[match_idx].cutoff_entry_id = new_cutoff_id
  else
    st.custom_cutoffs[item.thread.id] = list
    table.insert(list, {
      branch_leaf_entry_id = leaf_id,
      cutoff_entry_id = new_cutoff_id,
    })
  end

  if not kept_by_branch then
    st.selected_refs[old_ref.key] = nil
  end
  if was_selected then
    st.selected_refs[new_ref.key] = new_ref
  end

  if old_ref.key ~= new_ref.key and st.selected_attachments[old_ref.key] then
    if not st.selected_attachments[new_ref.key] then
      st.selected_attachments[new_ref.key] = vim.deepcopy(st.selected_attachments[old_ref.key])
    else
      for att_key, att in pairs(st.selected_attachments[old_ref.key]) do
        if st.selected_attachments[new_ref.key][att_key] == nil then
          st.selected_attachments[new_ref.key][att_key] = vim.deepcopy(att)
        end
      end
    end
    if not kept_by_branch then
      st.selected_attachments[old_ref.key] = nil
    end
  end

  return "cutoff:" .. new_ref.key
end

--- Open entry picker to set/clear `cutoff_entry_id` or add a separate cutoff source ref.
---@param st table
---@param row integer
---@param opts { as_separate?: boolean, on_change: fun(focus_key?: string) }
function M.open_cutoff_picker(st, row, opts)
  local meta = st.row_meta and st.row_meta[row]
  if not meta then
    return
  end
  local item = find_item(st, meta.thread_id)
  if not item then
    return
  end
  if not item.parsed then
    util.notify("No session history entries available for cutoff", vim.log.levels.INFO)
    return
  end

  local leaf_id = resolve_target_branch_leaf(item, meta)
  local traced, trace_err = merge_lineage.trace_path(item.parsed, {
    branch_leaf_entry_id = leaf_id,
  })
  if not traced or #(traced.entries or {}) == 0 then
    util.notify(trace_err or "No session history entries available for cutoff", vim.log.levels.WARN)
    return
  end

  local is_cutoff_row = not opts.as_separate and meta.kind == "cutoff"
  local current_cutoff = is_cutoff_row and meta.cutoff_entry_id
    or st.branch_cutoffs[branch_cutoff_slot(item.thread.id, leaf_id)]
  local picker_items = {
    {
      header = true,
      label = string.format(
        "%s · %s",
        opts.as_separate and "Add Cutoff Source" or "Set Cutoff Entry",
        item.thread.title or item.thread.id
      ),
    },
  }

  if not opts.as_separate then
    table.insert(picker_items, {
      kind = "clear",
      label = (is_cutoff_row and "(remove cutoff source)" or "(no cutoff — full branch)")
        .. (current_cutoff == nil and " *" or ""),
    })
  end

  for idx, entry in ipairs(traced.entries) do
    local lbl = traced.labels and traced.labels[entry.id]
    local tag = lbl and (" [" .. lbl .. "]") or ""
    local role = type(entry.message) == "table" and entry.message.role or entry.type or "entry"
    local active = (not opts.as_separate and current_cutoff == entry.id) and " *" or ""
    table.insert(picker_items, {
      kind = "entry",
      entry_id = entry.id,
      label = string.format(
        "#%d %s (%s)%s %s%s",
        idx,
        entry.id,
        tostring(role),
        tag,
        entry_snippet(entry),
        active
      ),
    })
  end

  st.picker = ui.floats.open_picker({
    title = opts.as_separate and "Merge · Add Cutoff Point" or "Merge · Cutoff Entry",
    footer = "j/k move · Enter select · Esc cancel",
    items = picker_items,
    on_select = function(choice)
      st.picker = nil
      local focus_key = meta.focus_key
      if opts.as_separate then
        if choice.kind == "entry" then
          focus_key = add_custom_cutoff(st, item, leaf_id, choice.entry_id)
        end
      elseif is_cutoff_row then
        if choice.kind == "clear" then
          focus_key = update_custom_cutoff(st, item, leaf_id, meta.cutoff_entry_id, nil)
        elseif choice.kind == "entry" then
          focus_key = update_custom_cutoff(st, item, leaf_id, meta.cutoff_entry_id, choice.entry_id)
        end
      else
        if choice.kind == "clear" then
          apply_branch_cutoff(st, item, leaf_id, nil)
        elseif choice.kind == "entry" then
          apply_branch_cutoff(st, item, leaf_id, choice.entry_id)
        end
      end
      opts.on_change(focus_key)
    end,
    on_cancel = function()
      st.picker = nil
    end,
  })
end

local function normalize_artifact_path(thread_id, value)
  local trimmed = type(value) == "string" and vim.trim(value) or value
  if type(trimmed) ~= "string" or trimmed == "" or not util.is_abs_path(trimmed) then
    return trimmed
  end
  local th = thread.get(thread_id)
  local ws = th and workspace.get(th.ws_id) or workspace.current()
  if ws and type(ws.root) == "string" and ws.root ~= "" then
    return workspace.relative_path(ws.root, trimmed) or trimmed
  end
  return trimmed
end

local function prompt_custom_attachment(st, thread_id, ref_keys, kind, return_focus_key, on_change)
  local is_decision = kind == "decision"
  st.picker = ui.floats.open_input({
    relative = "editor",
    title = is_decision and "Add Decision Attachment" or "Add Artifact Path Attachment",
    footer = "Enter confirm · Esc cancel",
    on_submit = function(value)
      st.picker = nil
      local raw = is_decision and { kind = "decision", note = value }
        or { kind = "artifact", path = normalize_artifact_path(thread_id, value) }
      local att, err = merge_sources.validate_attachment(raw)
      if not att then
        util.notify(tostring(err), vim.log.levels.WARN)
        return
      end
      st.custom_attachments[thread_id] = st.custom_attachments[thread_id] or {}
      table.insert(st.custom_attachments[thread_id], att)
      local key = attachment_key(att)
      for _, ref_key in ipairs(ref_keys) do
        st.selected_attachments[ref_key] = st.selected_attachments[ref_key] or {}
        st.selected_attachments[ref_key][key] = vim.deepcopy(att)
      end
      st.expanded[thread_id] = true
      on_change(return_focus_key or ("att:" .. thread_id .. ":" .. key))
    end,
    on_cancel = function()
      st.picker = nil
    end,
  })
end

--- Open attachments picker for a source ref (`comment` / `plan` / `artifact` / `decision`).
---@param st table
---@param row integer
---@param on_change fun(focus_key?: string)
function M.open_attachment_picker(st, row, on_change)
  local meta = st.row_meta and st.row_meta[row]
  if not meta then
    return
  end
  local item = find_item(st, meta.thread_id)
  if not item then
    return
  end

  local target_ref_keys = resolve_target_ref_keys(st, item, meta)
  local target_label = item.thread.title or item.thread.id
  if meta.kind == "branch" and meta.branch_leaf_entry_id then
    target_label = target_label .. " · branch " .. meta.branch_leaf_entry_id
  elseif meta.kind == "cutoff" and meta.cutoff_entry_id then
    target_label = target_label .. " · cutoff @" .. meta.cutoff_entry_id
  end
  local return_focus_key = (meta.kind == "branch" or meta.kind == "cutoff") and meta.focus_key
    or nil

  local picker_items = {
    {
      header = true,
      label = "Attachments · " .. target_label,
    },
  }
  for _, att_entry in ipairs(item.attachments or {}) do
    local att = att_entry.attachment
    local ref_str = att.path or att.id or att.note or ""
    local extra = (att.note and att.note ~= ref_str) and (" — " .. att.note) or ""
    local mark = attachment_selected_for_refs(st, target_ref_keys, att_entry.key) and "[x] "
      or "[ ] "
    table.insert(picker_items, {
      kind = "toggle",
      att_key = att_entry.key,
      attachment = att,
      label = string.format("%s[%s] %s%s", mark, att.kind, ref_str, extra),
    })
  end
  table.insert(picker_items, { header = true, label = "Add Custom Attachment" })
  table.insert(picker_items, { kind = "add_decision", label = "+ Add decision note..." })
  table.insert(picker_items, { kind = "add_artifact", label = "+ Add artifact path..." })

  st.picker = ui.floats.open_picker({
    title = "Merge · Context Attachments",
    footer = "j/k move · Enter toggle/add · Esc cancel",
    items = picker_items,
    on_select = function(choice)
      st.picker = nil
      if choice.kind == "toggle" then
        toggle_attachment_for_refs(st, target_ref_keys, choice.att_key, choice.attachment)
        on_change(meta.focus_key)
      elseif choice.kind == "add_decision" then
        prompt_custom_attachment(
          st,
          meta.thread_id,
          target_ref_keys,
          "decision",
          return_focus_key,
          on_change
        )
      elseif choice.kind == "add_artifact" then
        prompt_custom_attachment(
          st,
          meta.thread_id,
          target_ref_keys,
          "artifact",
          return_focus_key,
          on_change
        )
      end
    end,
    on_cancel = function()
      st.picker = nil
    end,
  })
end

--- Dispatch Step 1 source-selection actions against the focused row.
---@param st table
---@param action string
---@param row integer
---@param on_change fun(focus_key?: string)
function M.handle_action(st, action, row, on_change)
  if action == "toggle" then
    local focus_key = M.toggle_row(st, row)
    if focus_key then
      on_change(focus_key)
    end
  elseif action == "toggle_expand" or action == "expand" or action == "collapse" then
    local mode = action == "toggle_expand" and "toggle" or action
    local focus_key = M.set_expand(st, row, mode)
    if focus_key then
      on_change(focus_key)
    end
  elseif action == "pick_cutoff" or action == "add_cutoff" then
    M.open_cutoff_picker(st, row, {
      as_separate = action == "add_cutoff",
      on_change = on_change,
    })
  elseif action == "pick_attachments" then
    M.open_attachment_picker(st, row, on_change)
  end
end

return M
