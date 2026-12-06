--- Minimal Handoff Merge context bundle collector, fallback summary builder, and Pi prompt builder.
local comments = require("pide.comments")
local workspace = require("pide.workspace")

local M = {}

local MAX_RECENT_MESSAGES = 6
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

local function recent_messages(th)
  local key_msgs = {}
  for _, msg in ipairs(th.messages or {}) do
    if type(msg) == "table" and (msg.role == "user" or msg.role == "assistant") then
      local text = compact_text(msg.text, MAX_SNIPPET_LEN)
      if text ~= "" then
        table.insert(key_msgs, { role = msg.role, text = text })
      end
    end
  end
  if #key_msgs > MAX_RECENT_MESSAGES then
    local kept = {}
    for i = #key_msgs - MAX_RECENT_MESSAGES + 1, #key_msgs do
      table.insert(kept, key_msgs[i])
    end
    key_msgs = kept
  end
  return key_msgs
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

local function comment_location(c)
  local start_line = c.range and c.range.start_line or 1
  local end_line = c.range and c.range.end_line or start_line
  return string.format("%s:%d-%d", c.file or "?", start_line, end_line)
end

local function collect_workspace_comments(ws_id, ws_name, selected_thread_ids, out)
  for _, c in ipairs(comments.list(ws_id)) do
    local targeted_to_selected = c.target_thread_id ~= nil
      and selected_thread_ids[c.target_thread_id] == true
    local is_unscoped_draft = c.target_thread_id == nil and c.persisted == "draft"
    local is_resolved_or_dismissed = c.persisted == "dismissed" or c.confirmation == "resolved"
    -- Never leak comments targeted at unselected Threads in the same Workspace.
    if not is_resolved_or_dismissed and (targeted_to_selected or is_unscoped_draft) then
      table.insert(out, {
        id = c.id,
        workspace_name = ws_name,
        target_thread_id = c.target_thread_id,
        location = comment_location(c),
        summary = compact_text(comment_latest_text(c), 140),
      })
    end
  end
end

---@param sources table[]
---@return table bundle
function M.collect_bundle(sources)
  local collected_sources = {}
  local source_refs = {}
  local unresolved_comments = {}
  local selected_thread_ids = {}
  local workspace_order = {}
  local workspace_names = {}

  for _, th in ipairs(sources or {}) do
    selected_thread_ids[th.id] = true
    local ws = workspace.get(th.ws_id)
    local ws_name = ws and ws.name or tostring(th.ws_id)
    local branch = ws and ws.branch or "HEAD"
    if not workspace_names[th.ws_id] then
      workspace_names[th.ws_id] = ws_name
      table.insert(workspace_order, th.ws_id)
    end
    table.insert(collected_sources, {
      id = th.id,
      title = th.title or th.id,
      workspace_id = th.ws_id,
      workspace_name = ws_name,
      workspace_root = ws and ws.root or nil,
      branch = branch,
      origin = th.origin or "new",
      status = th.status or "idle",
      key_messages = recent_messages(th),
    })
    table.insert(source_refs, {
      thread_id = th.id,
      title = th.title or th.id,
      workspace_id = th.ws_id,
      workspace_name = ws_name,
      branch = branch,
      origin = th.origin or "new",
      leaf_entry_id = th.leaf_entry_id,
      session_file = th.session_file,
      message_count = #(th.messages or {}),
    })
  end

  for _, ws_id in ipairs(workspace_order) do
    collect_workspace_comments(
      ws_id,
      workspace_names[ws_id],
      selected_thread_ids,
      unresolved_comments
    )
  end

  return {
    sources = collected_sources,
    source_refs = source_refs,
    unresolved_comments = unresolved_comments,
  }
end

local function append_source_section(lines, src, comments_by_target)
  table.insert(lines, string.format("## %s", src.title))
  table.insert(
    lines,
    string.format("(`%s`, workspace `%s`, branch `%s`)", src.id, src.workspace_name, src.branch)
  )
  if #(src.key_messages or {}) == 0 then
    table.insert(lines, "- (no conversational messages recorded)")
  else
    for _, m in ipairs(src.key_messages) do
      table.insert(lines, string.format("- [%s] %s", m.role, m.text))
    end
  end
  for _, c in ipairs(comments_by_target[src.id] or {}) do
    table.insert(lines, string.format("- [%s] %s: %s", c.id, c.location, c.summary))
  end
  table.insert(lines, "")
end

---@param bundle table
---@return table
function M.build_template_summary(bundle)
  local comments_by_target = {}
  local unscoped_comments = {}
  for _, c in ipairs(bundle.unresolved_comments or {}) do
    if c.target_thread_id ~= nil then
      comments_by_target[c.target_thread_id] = comments_by_target[c.target_thread_id] or {}
      table.insert(comments_by_target[c.target_thread_id], c)
    else
      table.insert(unscoped_comments, c)
    end
  end

  local lines = { "Handoff Merge fallback summary (Pi synthesis unavailable)." }
  for _, src in ipairs(bundle.sources or {}) do
    append_source_section(lines, src, comments_by_target)
  end
  if #unscoped_comments > 0 then
    table.insert(lines, "## Unresolved Workspace Comments")
    for _, c in ipairs(unscoped_comments) do
      table.insert(
        lines,
        string.format("- [%s] %s (%s): %s", c.id, c.location, c.workspace_name, c.summary)
      )
    end
  end

  local text = vim.trim(table.concat(lines, "\n"))
  return {
    text = text,
    included_summary = text,
    source_refs = vim.deepcopy(bundle.source_refs or {}),
  }
end

---@param bundle table
---@return string
function M.build_synthesis_prompt(bundle)
  local lines = {
    "Synthesize a Handoff Merge summary from the collected source Threads below.",
    "Rules:",
    "- Strategy is strictly handoff: never fabricate a shared history prefix.",
    "- Context-only merge: never claim source code or git branches were merged.",
    "- Keep conflicting conclusions visible; do not silently pick a winner.",
    "",
    "Source Threads:",
  }
  for _, src in ipairs(bundle.sources or {}) do
    table.insert(
      lines,
      string.format(
        "- Source: %s (id=%s, workspace=%s, branch=%s, origin=%s, status=%s)",
        src.title,
        src.id,
        src.workspace_name,
        src.branch,
        src.origin,
        src.status
      )
    )
    for _, m in ipairs(src.key_messages or {}) do
      table.insert(lines, string.format("  - [%s] %s", m.role, m.text))
    end
  end

  if #(bundle.unresolved_comments or {}) > 0 then
    table.insert(lines, "")
    table.insert(lines, "Unresolved Comments:")
    for _, c in ipairs(bundle.unresolved_comments) do
      local target = c.target_thread_id ~= nil and c.target_thread_id or "workspace draft"
      table.insert(
        lines,
        string.format("- [%s] %s (target %s): %s", c.id, c.location, target, c.summary)
      )
    end
  end
  return table.concat(lines, "\n")
end

return M
