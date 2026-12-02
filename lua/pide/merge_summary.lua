--- Deterministic source collector, ephemeral Pi synthesis, and 7-section Handoff fallback.
local agent = require("pide.agent")
local comments = require("pide.comments")
local pide = require("pide")
local transcript = require("pide.transcript")
local workspace = require("pide.workspace")

local M = {}

local uv = vim.uv

local DEFAULT_TIMEOUT_MS = 15000
local MAX_KEY_MESSAGES = 6
local MAX_SNIPPET_LEN = 180

M.SECTIONS = {
  "## Shared Goal",
  "## Source Conclusions",
  "## Key Decisions",
  "## Verification Evidence",
  "## Open Items",
  "## Conflicts & Assumptions",
  "## Artifacts & Source Links",
}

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

local function add_unique(list, seen, value)
  if type(value) ~= "string" then
    return
  end
  local trimmed = vim.trim(value)
  if trimmed == "" or seen[trimmed] then
    return
  end
  seen[trimmed] = true
  table.insert(list, trimmed)
end

local function extract_file_citations(text, links, seen)
  if type(text) ~= "string" or text == "" then
    return
  end
  for cite in text:gmatch("([%w%._/%-]+%.[%w]+:%d+[%-:%d]*)") do
    add_unique(links, seen, cite)
  end
end

local function collect_detail_files(details, files_out, links, seen_links)
  if type(details) ~= "table" or type(details.files) ~= "table" then
    return
  end
  for _, item in ipairs(details.files) do
    local path = type(item) == "table" and (item.path or item.file) or item
    if type(path) == "string" and path ~= "" then
      table.insert(files_out, path)
      add_unique(links, seen_links, path)
    end
  end
end

local function collect_plan_items(th, completed_out, open_out)
  if type(th.plan) ~= "table" then
    return
  end
  if #th.plan > 0 then
    for _, item in ipairs(th.plan) do
      if type(item) == "table" then
        local label = compact_text(item.title or item.text or "", 120)
        if label ~= "" then
          if item.done then
            table.insert(completed_out, string.format("[%s] %s", th.title or th.id, label))
          else
            table.insert(open_out, string.format("[%s] Plan item: %s", th.title or th.id, label))
          end
        end
      end
    end
  elseif type(th.plan.steps) == "table" then
    for _, step in ipairs(th.plan.steps) do
      local label = compact_text(step, 120)
      if label ~= "" then
        table.insert(open_out, string.format("[%s] Plan step: %s", th.title or th.id, label))
      end
    end
  end
end

local function collect_workspace_comments(ws_id, ws_name, state)
  if state.scanned_ws[ws_id] then
    return
  end
  state.scanned_ws[ws_id] = true
  local all_comments = comments.list(ws_id)
  local excluded_count = 0
  for _, c in ipairs(all_comments) do
    if c.persisted == "dismissed" or c.confirmation == "resolved" then
      excluded_count = excluded_count + 1
    else
      local key = ws_id .. "\0" .. c.id
      if not state.seen_comments[key] then
        state.seen_comments[key] = true
        local latest_text = ""
        if type(c.draft_follow_up) == "string" and vim.trim(c.draft_follow_up) ~= "" then
          latest_text = c.draft_follow_up
        elseif type(c.messages) == "table" and #c.messages > 0 then
          latest_text = c.messages[#c.messages].text or ""
        end
        local start_line = c.range and c.range.start_line or 1
        local end_line = c.range and c.range.end_line or start_line
        local loc = string.format("%s:%d-%d", c.file or "?", start_line, end_line)
        table.insert(state.unresolved_comments, {
          id = c.id,
          workspace_id = ws_id,
          workspace_name = ws_name,
          file = c.file,
          location = loc,
          anchor = c.anchor or "anchored",
          persisted = c.persisted or "draft",
          confirmation = c.confirmation,
          target_thread_id = c.target_thread_id,
          summary = compact_text(latest_text, 140),
        })
        add_unique(state.evidence_links, state.seen_links, string.format("%s [%s]", loc, c.id))
      end
    end
  end
  if excluded_count > 0 then
    add_unique(
      state.excluded_notes,
      state.seen_excluded,
      string.format(
        "Excluded %d resolved/dismissed comment(s) in workspace %s.",
        excluded_count,
        ws_name
      )
    )
  end
end

local function collect_source_messages(th, source_entry, state)
  local msgs = th.messages or {}
  local key_msgs = {}
  local title = source_entry.title

  for _, msg in ipairs(msgs) do
    if type(msg) == "table" then
      local role = msg.role
      if role == "user" then
        local text = compact_text(msg.text, MAX_SNIPPET_LEN)
        if text ~= "" then
          if not source_entry.first_user_prompt then
            source_entry.first_user_prompt = text
          end
          source_entry.last_user_prompt = text
          table.insert(key_msgs, { role = "user", text = text })
          extract_file_citations(msg.text, state.evidence_links, state.seen_links)
        end
      elseif role == "assistant" then
        local text = compact_text(msg.text, MAX_SNIPPET_LEN)
        if text ~= "" then
          source_entry.last_assistant_reply = text
          table.insert(key_msgs, { role = "assistant", text = text })
          extract_file_citations(msg.text, state.evidence_links, state.seen_links)
        end
      elseif role == "bashExecution" then
        local cmd = compact_text(msg.command or "", 100)
        local out = compact_text(msg.output or msg.text or "", 140)
        local files = {}
        collect_detail_files(msg.details, files, state.evidence_links, state.seen_links)
        table.insert(state.evidence, {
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
          add_unique(state.evidence_links, state.seen_links, "$ " .. cmd .. exit_tag)
        end
        if msg.exit_code ~= nil and msg.exit_code ~= 0 then
          add_unique(
            state.unresolved_conflicts,
            state.seen_conflicts,
            string.format("[%s] Command `$ %s` exited with code %s.", title, cmd, msg.exit_code)
          )
        end
      elseif role == "toolResult" then
        local tool_name = tostring(msg.tool_name or "tool")
        local out = compact_text(msg.text or "", 140)
        local files = {}
        collect_detail_files(msg.details, files, state.evidence_links, state.seen_links)
        table.insert(state.evidence, {
          source_id = th.id,
          source_title = title,
          kind = "toolResult",
          tool_name = tool_name,
          is_error = msg.is_error == true,
          summary = out,
          files = files,
        })
        add_unique(
          state.evidence_links,
          state.seen_links,
          string.format("tool:%s (%s)", tool_name, title)
        )
        if msg.is_error then
          add_unique(
            state.unresolved_conflicts,
            state.seen_conflicts,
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
      state.excluded_notes,
      state.seen_excluded,
      string.format(
        "[%s] Omitted %d earlier conversational turn(s) from compact summary input.",
        title,
        trimmed_count
      )
    )
  end
  source_entry.key_messages = key_msgs
end

---@param sources table[]
---@return table bundle
function M.collect_bundle(sources)
  local state = {
    sources = {},
    source_refs = {},
    unresolved_comments = {},
    evidence = {},
    completed_decisions = {},
    open_items = {},
    excluded_notes = {},
    unresolved_conflicts = {},
    assumptions = {},
    evidence_links = {},
    scanned_ws = {},
    seen_comments = {},
    seen_links = {},
    seen_excluded = {},
    seen_conflicts = {},
    ws_labels = {},
    seen_ws_labels = {},
    ws_ids = {},
    seen_ws_ids = {},
  }

  local project_id = nil
  local distinct_conclusions = {}
  local seen_conclusions = {}

  for _, th in ipairs(sources or {}) do
    local ws = workspace.get(th.ws_id)
    local ws_name = ws and ws.name or tostring(th.ws_id)
    local branch = ws and ws.branch or "HEAD"
    project_id = project_id or (ws and ws.project_id) or th.project_id

    if not state.seen_ws_ids[th.ws_id] then
      state.seen_ws_ids[th.ws_id] = true
      table.insert(state.ws_ids, th.ws_id)
    end
    add_unique(state.ws_labels, state.seen_ws_labels, string.format("%s (%s)", ws_name, branch))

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

    collect_source_messages(th, source_entry, state)
    collect_plan_items(th, state.completed_decisions, state.open_items)
    collect_workspace_comments(th.ws_id, ws_name, state)

    if source_entry.last_assistant_reply and source_entry.last_assistant_reply ~= "" then
      if not seen_conclusions[source_entry.last_assistant_reply] then
        seen_conclusions[source_entry.last_assistant_reply] = true
        table.insert(distinct_conclusions, source_entry.title)
      end
    end

    if
      source_entry.status == "failed"
      or source_entry.status == "interrupted"
      or source_entry.status == "needs_input"
    then
      table.insert(
        state.open_items,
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
        state.excluded_notes,
        state.seen_excluded,
        string.format(
          "[%s] %d queued prompt(s) remain in the source Thread and were not copied.",
          source_entry.title,
          queued_count
        )
      )
    end
    if type(th.composer_draft) == "string" and vim.trim(th.composer_draft) ~= "" then
      add_unique(
        state.excluded_notes,
        state.seen_excluded,
        string.format(
          "[%s] Unsent composer draft remains in the source Thread and was not copied.",
          source_entry.title
        )
      )
    end

    add_unique(state.evidence_links, state.seen_links, "pide://thread/" .. th.id)

    table.insert(state.sources, source_entry)
    table.insert(state.source_refs, {
      thread_id = th.id,
      title = source_entry.title,
      workspace_id = th.ws_id,
      workspace_name = ws_name,
      branch = branch,
      origin = source_entry.origin,
      leaf_entry_id = th.leaf_entry_id,
      session_file = th.session_file,
      message_count = source_entry.message_count,
    })
  end

  local cross_workspace = #state.ws_ids > 1
  if cross_workspace then
    add_unique(
      state.unresolved_conflicts,
      state.seen_conflicts,
      string.format(
        "Sources span multiple Workspaces (%s);"
          .. " branch and working-tree differences were not merged.",
        table.concat(state.ws_labels, ", ")
      )
    )
  end
  if #distinct_conclusions >= 2 then
    add_unique(
      state.unresolved_conflicts,
      state.seen_conflicts,
      string.format(
        "Multiple sources produced distinct conclusions (%s); reconcile explicitly before editing.",
        table.concat(distinct_conclusions, ", ")
      )
    )
  end

  add_unique(
    state.excluded_notes,
    state.seen_excluded,
    "Full raw source transcripts and Pi sessions remain immutable in their original Threads."
  )

  table.insert(
    state.assumptions,
    "Context-only Handoff Merge: merges Thread context only — never merges or moves source code."
  )
  table.insert(
    state.assumptions,
    "Strategy is strictly 'handoff'; no shared history prefix was fabricated."
  )

  return {
    project_id = project_id,
    cross_workspace = cross_workspace,
    sources = state.sources,
    source_refs = state.source_refs,
    unresolved_comments = state.unresolved_comments,
    evidence = state.evidence,
    completed_decisions = state.completed_decisions,
    open_items = state.open_items,
    excluded_notes = state.excluded_notes,
    unresolved_conflicts = state.unresolved_conflicts,
    assumptions = state.assumptions,
    evidence_links = state.evidence_links,
  }
end

local function append_goal_section(lines, bundle)
  table.insert(lines, M.SECTIONS[1])
  local seen_goals = {}
  local goals = {}
  local titles = {}
  for _, src in ipairs(bundle.sources or {}) do
    table.insert(titles, src.title)
    if src.first_user_prompt and src.first_user_prompt ~= "" then
      if not seen_goals[src.first_user_prompt] then
        seen_goals[src.first_user_prompt] = { src.title }
        table.insert(goals, src.first_user_prompt)
      else
        table.insert(seen_goals[src.first_user_prompt], src.title)
      end
    end
  end
  if #goals == 0 then
    table.insert(
      lines,
      string.format(
        "- Consolidate context from %d source Threads (%s).",
        #(bundle.sources or {}),
        table.concat(titles, ", ")
      )
    )
  elseif #goals == 1 then
    table.insert(lines, string.format("- %s", goals[1]))
  else
    for _, goal in ipairs(goals) do
      local owners = table.concat(seen_goals[goal], ", ")
      table.insert(lines, string.format("- [%s] %s", owners, goal))
    end
  end
  table.insert(lines, "")
end

local function append_conclusions_section(lines, bundle)
  table.insert(lines, M.SECTIONS[2])
  if #(bundle.sources or {}) == 0 then
    table.insert(lines, "- None recorded.")
  else
    for _, src in ipairs(bundle.sources) do
      local body = src.last_assistant_reply
        or src.last_user_prompt
        or "(no conversational messages recorded)"
      table.insert(
        lines,
        string.format(
          "- **%s** (`%s`, workspace `%s` · `%s`, status `%s`, origin `%s`): %s",
          src.title,
          src.id,
          src.workspace_name,
          src.branch,
          src.status,
          src.origin,
          body
        )
      )
    end
  end
  table.insert(lines, "")
end

local function append_decisions_section(lines, bundle)
  table.insert(lines, M.SECTIONS[3])
  local added = 0
  for _, item in ipairs(bundle.completed_decisions or {}) do
    table.insert(lines, "- Completed plan item: " .. item)
    added = added + 1
  end
  for _, src in ipairs(bundle.sources or {}) do
    if src.last_assistant_reply and src.last_assistant_reply ~= "" then
      table.insert(lines, string.format("- [%s] %s", src.title, src.last_assistant_reply))
      added = added + 1
    end
  end
  if added == 0 then
    table.insert(lines, "- Confirm final implementation approach in the target Workspace.")
  end
  table.insert(lines, "")
end

local function append_evidence_section(lines, bundle)
  table.insert(lines, M.SECTIONS[4])
  if #(bundle.evidence or {}) == 0 then
    table.insert(lines, "- No tool or bash verification evidence recorded in source Threads.")
  else
    for _, ev in ipairs(bundle.evidence) do
      if ev.kind == "bashExecution" then
        local exit_note = ev.exit_code ~= nil
            and string.format(" (exit %s)", tostring(ev.exit_code))
          or ""
        local detail = ev.summary ~= "" and (": " .. ev.summary) or ""
        table.insert(
          lines,
          string.format("- [%s] `$ %s`%s%s", ev.source_title, ev.command, exit_note, detail)
        )
      else
        local status = ev.is_error and "error" or "ok"
        local detail = ev.summary ~= "" and (": " .. ev.summary) or ""
        table.insert(
          lines,
          string.format("- [%s] tool `%s` (%s)%s", ev.source_title, ev.tool_name, status, detail)
        )
      end
    end
  end
  table.insert(lines, "")
end

local function append_open_items_section(lines, bundle)
  table.insert(lines, M.SECTIONS[5])
  local count = 0
  for _, c in ipairs(bundle.unresolved_comments or {}) do
    local state_tag = c.confirmation and (c.persisted .. "/" .. c.confirmation) or c.persisted
    table.insert(
      lines,
      string.format(
        "- [%s] [%s] `%s` (%s, %s): %s",
        c.workspace_name,
        c.id,
        c.location,
        state_tag,
        c.anchor,
        c.summary ~= "" and c.summary or "(no comment body)"
      )
    )
    count = count + 1
  end
  for _, item in ipairs(bundle.open_items or {}) do
    table.insert(lines, "- " .. item)
    count = count + 1
  end
  if count == 0 then
    table.insert(lines, "- No unresolved comments or open items recorded.")
  end
  table.insert(lines, "")
end

local function append_conflicts_section(lines, bundle)
  table.insert(lines, M.SECTIONS[6])
  if #(bundle.unresolved_conflicts or {}) == 0 then
    table.insert(lines, "- Conflict: None detected across sources.")
  else
    for _, item in ipairs(bundle.unresolved_conflicts) do
      table.insert(lines, "- Conflict: " .. item)
    end
  end
  for _, item in ipairs(bundle.assumptions or {}) do
    table.insert(lines, "- Assumption: " .. item)
  end
  for _, item in ipairs(bundle.excluded_notes or {}) do
    table.insert(lines, "- Excluded: " .. item)
  end
  table.insert(lines, "")
end

local function append_artifacts_section(lines, bundle)
  table.insert(lines, M.SECTIONS[7])
  for _, ref in ipairs(bundle.source_refs or {}) do
    table.insert(
      lines,
      string.format(
        "- Source Thread: `pide://thread/%s` (%s · workspace `%s` · `%s` · leaf `%s`)",
        ref.thread_id,
        ref.title,
        ref.workspace_name,
        ref.branch,
        ref.leaf_entry_id or "none"
      )
    )
  end
  local seen_src = {}
  for _, ref in ipairs(bundle.source_refs or {}) do
    seen_src["pide://thread/" .. ref.thread_id] = true
  end
  for _, link in ipairs(bundle.evidence_links or {}) do
    if not seen_src[link] then
      table.insert(lines, "- Artifact / Evidence: `" .. link .. "`")
    end
  end
end

---@param bundle table
---@return table
function M.build_template_summary(bundle)
  local lines = {}
  append_goal_section(lines, bundle)
  append_conclusions_section(lines, bundle)
  append_decisions_section(lines, bundle)
  append_evidence_section(lines, bundle)
  append_open_items_section(lines, bundle)
  append_conflicts_section(lines, bundle)
  append_artifacts_section(lines, bundle)

  local text = table.concat(lines, "\n")
  return {
    text = text,
    included_summary = text,
    excluded_notes = vim.deepcopy(bundle.excluded_notes or {}),
    unresolved_conflicts = vim.deepcopy(bundle.unresolved_conflicts or {}),
    assumptions = vim.deepcopy(bundle.assumptions or {}),
    evidence_links = vim.deepcopy(bundle.evidence_links or {}),
    source_refs = vim.deepcopy(bundle.source_refs or {}),
  }
end

---@param bundle table
---@return string
function M.build_synthesis_prompt(bundle)
  local lines = {
    "Synthesize a Handoff Merge summary from the collected source Threads below.",
    "Rules:",
    "- Output Markdown containing these exact 7 level-2 headings in order:",
  }
  for _, heading in ipairs(M.SECTIONS) do
    table.insert(lines, "  - " .. heading)
  end
  table.insert(lines, "- Strategy is strictly handoff: never fabricate a shared history prefix.")
  table.insert(lines, "- Context-only merge: never claim source code or git branches were merged.")
  table.insert(lines, "- Keep conflicting conclusions visible; do not silently pick a winner.")
  table.insert(lines, "")
  table.insert(lines, "Collected Source Bundle:")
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

  local template = M.build_template_summary(bundle)
  table.insert(lines, "")
  table.insert(lines, "Deterministic Evidence Baseline:")
  table.insert(lines, template.text)
  return table.concat(lines, "\n")
end

local function make_fallback_result(template, reason)
  return {
    text = template.text,
    source = "template",
    fallback = true,
    fallback_reason = tostring(reason or "summary synthesis failed"),
    metadata = template,
  }
end

local function stop_client_safely(client)
  if client then
    pcall(client.stop, client, { grace_ms = 50, term_ms = 100 })
  end
end

---@class PideMergeSummaryOpts
---@field provider? string
---@field model? string
---@field thinking? string
---@field timeout_ms? integer
---@field cwd? string
---@field session_dir? string
---@field command? string|string[]
---@field skip_pi? boolean

---@param bundle table
---@param opts? PideMergeSummaryOpts
---@return table
function M.generate_summary(bundle, opts)
  opts = opts or {}
  local template = M.build_template_summary(bundle)
  if opts.skip_pi then
    return {
      text = template.text,
      source = "template",
      fallback = false,
      fallback_reason = nil,
      metadata = template,
    }
  end

  local timeout_ms = math.max(10, tonumber(opts.timeout_ms) or DEFAULT_TIMEOUT_MS)
  local deadline = uv.now() + timeout_ms
  local function remaining_ms()
    return math.max(0, deadline - uv.now())
  end

  local cwd = opts.cwd
    or (bundle.sources and bundle.sources[1] and bundle.sources[1].workspace_root)
    or vim.fn.getcwd()

  local done = false
  local stream_text = ""
  local final_text = ""
  local err_msg = nil

  -- Spawn an ephemeral, tool-less Pi process (--no-session --no-tools) so synthesis never
  -- pollutes `.pide/sessions/` or mutates source workspaces.
  local client, spawn_err = agent.spawn({
    command = opts.command or pide.config.agent.command,
    cwd = cwd,
    no_session = opts.session_dir == nil,
    no_tools = true,
    session_dir = opts.session_dir,
    provider = opts.provider,
    model = opts.model,
    thinking = opts.thinking,
    on_event = function(ev)
      if type(ev) ~= "table" then
        return
      end
      if ev.type == "message_update" and type(ev.assistantMessageEvent) == "table" then
        local sub = ev.assistantMessageEvent
        if sub.type == "text_delta" and type(sub.delta) == "string" then
          stream_text = stream_text .. sub.delta
        end
      elseif ev.type == "message_end" and type(ev.message) == "table" then
        if ev.message.role == "assistant" then
          if ev.message.stopReason == "error" then
            err_msg = ev.message.errorMessage or "assistant error"
            done = true
          else
            local text = transcript.extract_text(ev.message.content)
            if text ~= "" then
              final_text = text
            end
          end
        end
      elseif ev.type == "agent_end" then
        done = true
      elseif ev.type == "error" then
        err_msg = ev.error or ev.message or "pi error"
        done = true
      end
    end,
    on_exit = function(res)
      if not done then
        err_msg = err_msg or string.format("agent exited (code=%s)", tostring(res.code))
        done = true
      end
    end,
  })

  if not client then
    return make_fallback_result(template, spawn_err or "failed to spawn Pi")
  end

  local ok_run, result_or_err = pcall(function()
    local rem = remaining_ms()
    if rem <= 0 then
      return make_fallback_result(template, "summary synthesis timeout")
    end

    local state, st_err = client:call_sync("get_state", rem)
    if not state then
      return make_fallback_result(template, st_err or "get_state failed")
    end

    if type(state) == "table" and opts.provider and opts.model then
      local cur_model = type(state.model) == "table" and state.model or {}
      if cur_model.provider ~= opts.provider or cur_model.id ~= opts.model then
        rem = remaining_ms()
        if rem > 0 then
          client:call_sync("set_model", rem, opts.provider, opts.model)
        end
      end
    end
    if type(state) == "table" and opts.thinking and state.thinkingLevel ~= opts.thinking then
      rem = remaining_ms()
      if rem > 0 then
        client:call_sync("set_thinking_level", rem, opts.thinking)
      end
    end

    rem = remaining_ms()
    if rem <= 0 then
      return make_fallback_result(template, "summary synthesis timeout")
    end

    local prompt_text = M.build_synthesis_prompt(bundle)
    local ok_p, p_err = client:call_sync("prompt", rem, prompt_text)
    if not ok_p then
      return make_fallback_result(template, p_err or "prompt failed")
    end

    rem = remaining_ms()
    if not done and rem > 0 then
      vim.wait(rem, function()
        return done
      end, 15)
    end

    if not done then
      return make_fallback_result(template, "summary synthesis timeout")
    end
    if err_msg then
      return make_fallback_result(template, err_msg)
    end

    local reply = vim.trim(final_text ~= "" and final_text or stream_text)
    if reply == "" then
      return make_fallback_result(template, "empty summary from Pi")
    end

    local metadata = vim.deepcopy(template)
    metadata.included_summary = reply
    return {
      text = reply,
      source = "pi",
      fallback = false,
      fallback_reason = nil,
      metadata = metadata,
    }
  end)

  stop_client_safely(client)

  if not ok_run then
    return make_fallback_result(template, result_or_err)
  end
  return result_or_err
end

return M
