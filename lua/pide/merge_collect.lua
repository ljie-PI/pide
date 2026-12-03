--- Deterministic source, comment, and verification-evidence collector for Handoff Merge.
local citations = require("pide.citations")
local comments = require("pide.comments")
local workspace = require("pide.workspace")

local M = {}

local MAX_KEY_MESSAGES = 6
local MAX_SNIPPET_LEN = 180

local function compact_text(text, max_len)
  local clean = vim.trim((tostring(text or "")):gsub("%s+", " "))
  if clean == "" then
    return ""
  end
  local limit = max_len or MAX_SNIPPET_LEN
  if #clean > limit then
    return clean:sub(1, limit - 3) .. "..."
  end
  return clean
end

local function new_unique_list()
  return { items = {}, seen = {} }
end

local function add_unique(list, value)
  if type(value) ~= "string" then
    return
  end
  local trimmed = vim.trim(value)
  if trimmed == "" or list.seen[trimmed] then
    return
  end
  list.seen[trimmed] = true
  table.insert(list.items, trimmed)
end

local function collect_citations(text, base_dir, links)
  for _, cite in ipairs(citations.extract_all(text, base_dir)) do
    add_unique(links, cite.label)
  end
end

local function collect_detail_files(details, files_out, links)
  if type(details) ~= "table" or type(details.files) ~= "table" then
    return
  end
  for _, item in ipairs(details.files) do
    local path = type(item) == "table" and (item.path or item.file) or item
    if type(path) == "string" and path ~= "" then
      table.insert(files_out, path)
      add_unique(links, path)
    end
  end
end

local function collect_plan_items(th, completed_out, open_out)
  if type(th.plan) ~= "table" then
    return
  end
  local title = th.title or th.id
  if #th.plan > 0 then
    for _, item in ipairs(th.plan) do
      if type(item) == "table" then
        local label = compact_text(item.title or item.text or "", 120)
        if label ~= "" then
          if item.done then
            table.insert(completed_out, string.format("[%s] %s", title, label))
          else
            table.insert(open_out, string.format("[%s] Plan item: %s", title, label))
          end
        end
      end
    end
  elseif type(th.plan.steps) == "table" then
    for _, step in ipairs(th.plan.steps) do
      local label = compact_text(step, 120)
      if label ~= "" then
        table.insert(open_out, string.format("[%s] Plan step: %s", title, label))
      end
    end
  end
end

local function collect_source_messages(th, source_entry, acc)
  local key_msgs = {}
  local title = source_entry.title
  local base_dir = source_entry.workspace_root

  for _, msg in ipairs(th.messages or {}) do
    if type(msg) == "table" then
      local role = msg.role
      if role == "user" then
        local text = compact_text(msg.text, MAX_SNIPPET_LEN)
        if text ~= "" then
          source_entry.first_user_prompt = source_entry.first_user_prompt or text
          source_entry.last_user_prompt = text
          table.insert(key_msgs, { role = "user", text = text })
          collect_citations(msg.text, base_dir, acc.links)
        end
      elseif role == "assistant" then
        local text = compact_text(msg.text, MAX_SNIPPET_LEN)
        if text ~= "" then
          source_entry.last_assistant_reply = text
          table.insert(key_msgs, { role = "assistant", text = text })
          collect_citations(msg.text, base_dir, acc.links)
        end
      elseif role == "bashExecution" then
        local cmd = compact_text(msg.command or "", 100)
        local out = compact_text(msg.output or msg.text or "", 140)
        local files = {}
        collect_detail_files(msg.details, files, acc.links)
        table.insert(acc.evidence, {
          source_id = th.id,
          source_title = title,
          kind = "bashExecution",
          command = cmd,
          exit_code = msg.exit_code,
          is_error = msg.exit_code ~= nil and msg.exit_code ~= 0,
          summary = out,
          files = files,
        })
        if cmd ~= "" then
          local exit_tag = msg.exit_code ~= nil and (" (exit " .. tostring(msg.exit_code) .. ")")
            or ""
          add_unique(acc.links, "$ " .. cmd .. exit_tag)
        end
        if msg.exit_code ~= nil and msg.exit_code ~= 0 then
          add_unique(
            acc.conflicts,
            string.format("[%s] Command `$ %s` exited with code %s.", title, cmd, msg.exit_code)
          )
        end
      elseif role == "toolResult" then
        local tool_name = tostring(msg.tool_name or "tool")
        local out = compact_text(msg.text or "", 140)
        local files = {}
        collect_detail_files(msg.details, files, acc.links)
        table.insert(acc.evidence, {
          source_id = th.id,
          source_title = title,
          kind = "toolResult",
          tool_name = tool_name,
          is_error = msg.is_error == true,
          summary = out,
          files = files,
        })
        add_unique(acc.links, string.format("tool:%s (%s)", tool_name, title))
        if msg.is_error then
          add_unique(
            acc.conflicts,
            string.format("[%s] Tool `%s` reported an error: %s", title, tool_name, out)
          )
        end
      end
    end
  end

  if #key_msgs > MAX_KEY_MESSAGES then
    local trimmed_count = #key_msgs - MAX_KEY_MESSAGES
    local kept = {}
    for i = #key_msgs - MAX_KEY_MESSAGES + 1, #key_msgs do
      table.insert(kept, key_msgs[i])
    end
    key_msgs = kept
    add_unique(
      acc.excluded,
      string.format(
        "[%s] Omitted %d earlier conversational turn(s) from compact summary input.",
        title,
        trimmed_count
      )
    )
  end
  source_entry.key_messages = key_msgs
end

local function collect_source_state_notes(th, source_entry, acc)
  if
    source_entry.status == "failed"
    or source_entry.status == "interrupted"
    or source_entry.status == "needs_input"
  then
    table.insert(
      acc.open_items,
      string.format(
        "[%s] Source Thread status is `%s`; verify incomplete work before continuing.",
        source_entry.title,
        source_entry.status
      )
    )
  end

  local q = th.queue or {}
  local queued_count = #(q.steering or {}) + #(q.follow_up or {})
  if queued_count > 0 then
    add_unique(
      acc.excluded,
      string.format(
        "[%s] %d queued prompt(s) remain in the source Thread and were not copied.",
        source_entry.title,
        queued_count
      )
    )
  end
  if type(th.composer_draft) == "string" and vim.trim(th.composer_draft) ~= "" then
    add_unique(
      acc.excluded,
      string.format(
        "[%s] Unsent composer draft remains in the source Thread and was not copied.",
        source_entry.title
      )
    )
  end
end

local function comment_latest_text(c)
  if type(c.draft_follow_up) == "string" and vim.trim(c.draft_follow_up) ~= "" then
    return c.draft_follow_up
  end
  if type(c.messages) == "table" and #c.messages > 0 then
    return c.messages[#c.messages].text or ""
  end
  return ""
end

local function collect_workspace_comments(ws_id, ws_name, selected_thread_ids, acc)
  local excluded_count = 0
  for _, c in ipairs(comments.list(ws_id)) do
    local targeted_to_selected = c.target_thread_id ~= nil
      and selected_thread_ids[c.target_thread_id] == true
    local is_unscoped_draft = c.target_thread_id == nil and c.persisted == "draft"
    local is_resolved_or_dismissed = c.persisted == "dismissed" or c.confirmation == "resolved"

    if is_resolved_or_dismissed then
      if targeted_to_selected or c.target_thread_id == nil then
        excluded_count = excluded_count + 1
      end
    elseif targeted_to_selected or is_unscoped_draft then
      -- Never leak comments targeted at unselected Threads in the same Workspace.
      local start_line = c.range and c.range.start_line or 1
      local end_line = c.range and c.range.end_line or start_line
      local loc = string.format("%s:%d-%d", c.file or "?", start_line, end_line)
      table.insert(acc.unresolved_comments, {
        id = c.id,
        workspace_id = ws_id,
        workspace_name = ws_name,
        file = c.file,
        location = loc,
        anchor = c.anchor or "anchored",
        persisted = c.persisted or "draft",
        confirmation = c.confirmation,
        target_thread_id = c.target_thread_id,
        summary = compact_text(comment_latest_text(c), 140),
      })
      add_unique(acc.links, string.format("%s [%s]", loc, c.id))
    end
  end

  if excluded_count > 0 then
    add_unique(
      acc.excluded,
      string.format(
        "Excluded %d resolved/dismissed comment(s) in workspace %s.",
        excluded_count,
        ws_name
      )
    )
  end
end

local function collect_source(th, acc)
  local ws = workspace.get(th.ws_id)
  local ws_name = ws and ws.name or tostring(th.ws_id)
  local branch = ws and ws.branch or "HEAD"

  local source_entry = {
    id = th.id,
    title = th.title or th.id,
    workspace_id = th.ws_id,
    workspace_name = ws_name,
    workspace_root = ws and ws.root or nil,
    branch = branch,
    origin = th.origin or "new",
    status = th.status or "idle",
    provider = th.provider,
    model = th.model,
    thinking = th.thinking,
    session_file = th.session_file,
    backend_session_id = th.backend_session_id,
    leaf_entry_id = th.leaf_entry_id,
    message_count = #(th.messages or {}),
    first_user_prompt = nil,
    last_user_prompt = nil,
    last_assistant_reply = nil,
    key_messages = {},
  }

  collect_source_messages(th, source_entry, acc)
  collect_plan_items(th, acc.completed_decisions, acc.open_items)
  collect_source_state_notes(th, source_entry, acc)
  add_unique(acc.links, "pide://thread/" .. th.id)

  local source_ref = {
    thread_id = th.id,
    title = source_entry.title,
    workspace_id = th.ws_id,
    workspace_name = ws_name,
    branch = branch,
    origin = source_entry.origin,
    leaf_entry_id = th.leaf_entry_id,
    session_file = th.session_file,
    message_count = source_entry.message_count,
  }
  return source_entry, source_ref, (ws and ws.project_id) or th.project_id
end

---@param sources table[]
---@return table bundle
function M.collect_bundle(sources)
  local acc = {
    unresolved_comments = {},
    evidence = {},
    completed_decisions = {},
    open_items = {},
    excluded = new_unique_list(),
    conflicts = new_unique_list(),
    links = new_unique_list(),
  }

  local collected_sources = {}
  local source_refs = {}
  local selected_thread_ids = {}
  local workspaces_seen = {}
  local workspace_order = {}
  local ws_labels = new_unique_list()
  local conclusion_owners = {}
  local distinct_conclusions = {}
  local project_id = nil

  for _, th in ipairs(sources or {}) do
    selected_thread_ids[th.id] = true
    local entry, ref, pid = collect_source(th, acc)
    project_id = project_id or pid
    table.insert(collected_sources, entry)
    table.insert(source_refs, ref)

    if not workspaces_seen[th.ws_id] then
      workspaces_seen[th.ws_id] = entry.workspace_name
      table.insert(workspace_order, th.ws_id)
    end
    add_unique(ws_labels, string.format("%s (%s)", entry.workspace_name, entry.branch))

    if entry.last_assistant_reply and entry.last_assistant_reply ~= "" then
      if not conclusion_owners[entry.last_assistant_reply] then
        conclusion_owners[entry.last_assistant_reply] = true
        table.insert(distinct_conclusions, entry.title)
      end
    end
  end

  for _, ws_id in ipairs(workspace_order) do
    collect_workspace_comments(ws_id, workspaces_seen[ws_id], selected_thread_ids, acc)
  end

  local cross_workspace = #workspace_order > 1
  if cross_workspace then
    add_unique(
      acc.conflicts,
      string.format(
        "Sources span multiple Workspaces (%s);"
          .. " branch and working-tree differences were not merged.",
        table.concat(ws_labels.items, ", ")
      )
    )
  end
  if #distinct_conclusions >= 2 then
    add_unique(
      acc.conflicts,
      string.format(
        "Multiple sources produced distinct conclusions (%s); reconcile explicitly before editing.",
        table.concat(distinct_conclusions, ", ")
      )
    )
  end

  add_unique(
    acc.excluded,
    "Full raw source transcripts and Pi sessions remain immutable in their original Threads."
  )

  return {
    project_id = project_id,
    cross_workspace = cross_workspace,
    sources = collected_sources,
    source_refs = source_refs,
    unresolved_comments = acc.unresolved_comments,
    evidence = acc.evidence,
    completed_decisions = acc.completed_decisions,
    open_items = acc.open_items,
    excluded_notes = acc.excluded.items,
    unresolved_conflicts = acc.conflicts.items,
    assumptions = {
      "Context-only Handoff Merge: merges Thread context only — never merges or moves source code.",
      "Strategy is strictly 'handoff'; no shared history prefix was fabricated.",
    },
    evidence_links = acc.links.items,
  }
end

return M
