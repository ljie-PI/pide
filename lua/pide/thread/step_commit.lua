--- Step baseline snapshots, 5-source exclusivity checks, and fail-closed temp-index commits.
local background = require("pide.background")
local config = require("pide.config")
local step_git = require("pide.thread.step_commit_git")
local subagents = require("pide.subagents")
local thread_plan = require("pide.thread.plan")
local thread_plan_steps = require("pide.thread.plan_steps")
local thread_store = require("pide.thread.store")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local READ_ONLY_TOOLS = { read = true, grep = true, find = true, ls = true }
local ATTRIBUTABLE_WRITE_TOOLS = { write = true, edit = true }
local ACTIVE_THREAD_STATUSES = { running = true, needs_input = true }
local ACTOR_KIND_TO_REASON = {
  background = "background_task",
  background_task = "background_task",
  subagent = "subagent_run",
  subagent_run = "subagent_run",
  thread = "active_thread",
  active_thread = "active_thread",
}

local baselines = {}
local baseline_missing_marks = {}

---@alias PideExclusivityReason
---| "background_task"
---| "subagent_run"
---| "active_thread"
---| "user_edit"
---| "dirty_baseline"
---| "baseline_missing"
---| "external_change"
---| "external_modification_after_tool"
---| "unknown_write_set"

---@class PideExclusivityBlocker
---@field reason PideExclusivityReason
---@field detail string
---@field path? string
---@field id? string

---@class PideExclusivityResult
---@field exclusive boolean
---@field reason string|nil
---@field message string|nil
---@field blockers PideExclusivityBlocker[]
---@field unknown_paths string[]
---@field delta_paths string[]
---@field snapshot table|nil

---@class PideStepCommitResult
---@field committed boolean
---@field persisted? boolean
---@field persist_error? string
---@field reused_existing? boolean
---@field needs_manual_review? boolean
---@field reason? string
---@field message? string
---@field sha? string
---@field short_sha? string
---@field step_id? string
---@field step_revision? integer
---@field subject? string
---@field files? string[]
---@field committed_at? integer
---@field unknown_paths? string[]
---@field blockers? PideExclusivityBlocker[]
---@field delta_paths? string[]

local function add_blocker(blockers, reason, detail, path, id)
  table.insert(blockers, { reason = reason, detail = detail, path = path, id = id })
end

local function add_path_blocker(blockers, reason, prefix, path)
  add_blocker(blockers, reason, prefix .. ": " .. path, path)
end

local function buffer_content_snapshot(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local ff = vim.bo[buf].fileformat
  local sep = ff == "dos" and "\r\n" or (ff == "mac" and "\r" or "\n")
  local eol = vim.bo[buf].endofline == true
  local is_empty_single_line = #lines == 1 and lines[1] == ""
  local text = table.concat(lines, sep)
  if eol and not (is_empty_single_line and not vim.bo[buf].endofline) then
    text = text .. sep
  end
  return vim.fn.sha256(text), is_empty_single_line
end

local function buffer_matches_disk(buf_snap, disk_state)
  if not disk_state or not disk_state.exists or disk_state.type ~= "file" then
    return false
  end
  if buf_snap.content_hash == disk_state.sha256 then
    return true
  end
  if
    buf_snap.is_empty_single_line
    and disk_state.size == 0
    and disk_state.sha256 == step_git.EMPTY_FILE_HASH
  then
    return true
  end
  return false
end

local function snapshot_workspace_buffers(root, git_snap)
  local by_buf, by_path = {}, {}
  local file_mode_tracked = git_snap and git_snap.file_mode_tracked
    or step_git.is_file_mode_tracked(root)
  local head_entries = git_snap and git_snap.head_entries or nil
  local index_entries = git_snap and git_snap.index_entries or nil
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if
      vim.api.nvim_buf_is_valid(buf)
      and vim.api.nvim_buf_is_loaded(buf)
      and vim.bo[buf].buftype == ""
      and vim.b[buf].pide_diff_side ~= "base"
    then
      local name = vim.api.nvim_buf_get_name(buf)
      local rel = name ~= "" and step_git.normalize_workspace_rel_path(root, name) or nil
      if rel then
        local key = step_git.path_key(rel)
        local content_hash, is_empty_single_line = buffer_content_snapshot(buf)
        local snap = {
          bufnr = buf,
          rel_path = rel,
          changedtick = vim.api.nvim_buf_get_changedtick(buf),
          modified = vim.bo[buf].modified == true,
          content_hash = content_hash,
          is_empty_single_line = is_empty_single_line,
          disk_state = step_git.capture_path_state(
            root,
            rel,
            file_mode_tracked,
            head_entries,
            index_entries
          ),
        }
        by_buf[buf] = snap
        by_path[key] = by_path[key] or {}
        table.insert(by_path[key], snap)
      end
    end
  end
  return by_buf, by_path
end

local function snapshot_path_buffer_ticks(root, target_key)
  local ticks = {}
  local _, by_path = snapshot_workspace_buffers(root)
  for _, snap in ipairs(by_path[target_key] or {}) do
    ticks[snap.bufnr] = snap.changedtick
  end
  return ticks
end

local function record_attribution_violation(baseline, key, path, reason, detail)
  baseline.attribution_violations = baseline.attribution_violations or {}
  baseline.attribution_violations[key] = {
    path = path,
    reason = reason,
    detail = detail,
  }
end

local function record_attributed_snapshot(baseline, rel)
  local key = step_git.path_key(rel)
  local cur_index = step_git.read_index_entries(baseline.ws_root)
  local state = step_git.capture_path_state(
    baseline.ws_root,
    rel,
    baseline.file_mode_tracked,
    baseline.head_entries,
    cur_index
  )

  baseline.attributed_writes[key] = rel
  baseline.attributed_states = baseline.attributed_states or {}
  baseline.attributed_buffers = baseline.attributed_buffers or {}
  baseline.attributed_states[key] = state
  baseline.attributed_buffers[key] = snapshot_path_buffer_ticks(baseline.ws_root, key)

  local base_head = baseline.head_entries and baseline.head_entries[key] or nil
  if base_head and base_head.mode == "120000" then
    record_attribution_violation(
      baseline,
      key,
      rel,
      "external_change",
      "attributed write targeted symlink path"
    )
  elseif state.exists and state.type == "link" then
    record_attribution_violation(
      baseline,
      key,
      rel,
      "external_modification_after_tool",
      "attributed path is a symlink"
    )
  elseif state.exists and state.type ~= "file" then
    record_attribution_violation(
      baseline,
      key,
      rel,
      "external_change",
      "attributed path is not a regular file"
    )
  elseif baseline.file_mode_tracked and state.exists and state.type == "file" then
    local expected_mode = (base_head and (base_head.mode == "100755" or base_head.mode == "100644"))
        and base_head.mode
      or "100644"
    if state.git_mode ~= expected_mode then
      record_attribution_violation(
        baseline,
        key,
        rel,
        "external_modification_after_tool",
        string.format(
          "attributed file mode changed (%s -> %s)",
          expected_mode,
          tostring(state.git_mode)
        )
      )
    end
  end

  return rel
end

local function record_concurrent_actor(baseline, reason, actor_id, detail)
  baseline.concurrent_actor_seen = baseline.concurrent_actor_seen or {}
  local id_str = actor_id ~= nil and tostring(actor_id) or nil
  for _, existing in ipairs(baseline.concurrent_actor_seen) do
    if existing.reason == reason and existing.id == id_str then
      return
    end
  end
  table.insert(baseline.concurrent_actor_seen, {
    reason = reason,
    id = id_str,
    detail = detail,
  })
end

local function check_concurrent_actors(ws_id, thread_id, baseline, opts, blockers)
  for _, task in ipairs(background.active_tasks(ws_id) or {}) do
    local id = tostring(type(task) == "table" and (task.task_id or task.id) or task)
    add_blocker(blockers, "background_task", "active background task in workspace: " .. id, nil, id)
  end

  local excluded_run_id = util.non_empty(opts.run_id)
    or (baseline and util.non_empty(baseline.run_id))
  for _, run in ipairs(subagents.active_runs(ws_id) or {}) do
    local run_id = type(run) == "table" and run.run_id or nil
    if run_id and run_id ~= excluded_run_id then
      local detail = string.format(
        "active subagent run in workspace: %s (%s)",
        run_id,
        tostring(run.status or "active")
      )
      add_blocker(blockers, "subagent_run", detail, nil, run_id)
    end
  end

  for _, th in ipairs(opts.threads or {}) do
    if
      type(th) == "table"
      and th.ws_id == ws_id
      and th.id ~= thread_id
      and ACTIVE_THREAD_STATUSES[th.status]
    then
      local detail = string.format("other active thread in workspace: %s (%s)", th.id, th.status)
      add_blocker(blockers, "active_thread", detail, nil, th.id)
    end
  end
end

---@param thread_id string
---@param step_id string
---@param info? table
---@return table
function M.mark_baseline_missing(thread_id, step_id, info)
  info = info or {}
  local rec = {
    step_id = step_id,
    step_revision = type(info.step_revision) == "number" and info.step_revision or nil,
    reason = "baseline_missing",
    status = "needs_manual_review",
    message = util.non_empty(info.message) or string.format(
      "Step %q was in_progress across restart without in-memory baseline evidence; "
        .. "manual verification required before committing. "
        .. "Start a fresh revision to capture a new baseline.",
      tostring(step_id)
    ),
    marked_at = info.marked_at or os.time(),
  }
  baseline_missing_marks[thread_id] = baseline_missing_marks[thread_id] or {}
  baseline_missing_marks[thread_id][step_id] = rec
  return vim.deepcopy(rec)
end

---@param thread_id string
---@param step_id string
---@return table|nil
function M.get_baseline_missing(thread_id, step_id)
  local bucket = baseline_missing_marks[thread_id]
  return bucket and bucket[step_id] and vim.deepcopy(bucket[step_id]) or nil
end

---@param thread_id string
---@return table<string, table>
function M.list_baseline_missing(thread_id)
  local bucket = baseline_missing_marks[thread_id]
  return bucket and vim.deepcopy(bucket) or {}
end

---@param thread_id string
---@param step_id string
function M.clear_baseline_missing(thread_id, step_id)
  local bucket = baseline_missing_marks[thread_id]
  if not bucket then
    return
  end
  bucket[step_id] = nil
  if next(bucket) == nil then
    baseline_missing_marks[thread_id] = nil
  end
end

---@param thread_id string
---@param step_id string
---@return table|nil
function M.get_baseline(thread_id, step_id)
  local bucket = baselines[thread_id]
  return bucket and bucket[step_id] or nil
end

---@param thread_id string
---@param step_id string
function M.clear_baseline(thread_id, step_id)
  local bucket = baselines[thread_id]
  if not bucket then
    return
  end
  bucket[step_id] = nil
  if next(bucket) == nil then
    baselines[thread_id] = nil
  end
end

---@param ws_id string
---@param actor_kind string
---@param actor_id string|nil
function M.note_workspace_actor(ws_id, actor_kind, actor_id)
  if not util.non_empty(ws_id) then
    return
  end
  local reason = ACTOR_KIND_TO_REASON[actor_kind]
  if not reason then
    return
  end
  local id_str = util.non_empty(actor_id ~= nil and tostring(actor_id) or nil)
  for _, bucket in pairs(baselines) do
    for _, baseline in pairs(bucket) do
      if baseline.ws_id == ws_id then
        local is_self = (
          reason == "active_thread"
          and id_str ~= nil
          and id_str == baseline.thread_id
        )
          or (reason == "subagent_run" and id_str ~= nil and id_str == baseline.run_id)
        if not is_self then
          local label = reason == "background_task" and "background task"
            or reason == "subagent_run" and "subagent run"
            or "other thread"
          local detail =
            string.format("%s ran in workspace during step: %s", label, id_str or "unknown")
          record_concurrent_actor(baseline, reason, id_str, detail)
        end
      end
    end
  end
end

---@param ws_id string
---@param thread_id string
---@param step_id string
---@param opts? { run_id?: string, step_revision?: integer, threads?: table[], now?: integer }
---@return table|nil, string|nil
function M.begin_step_baseline(ws_id, thread_id, step_id, opts)
  opts = opts or {}
  if not util.non_empty(thread_id) then
    return nil, "thread_id is required"
  end
  if not util.non_empty(step_id) then
    return nil, "step_id is required"
  end
  local ws = workspace.get(ws_id)
  if not ws then
    return nil, "unknown workspace: " .. tostring(ws_id)
  end

  local git_snap, git_err = step_git.snapshot_git_state(ws.root)
  if not git_snap then
    return nil, git_err
  end
  local bufs_by_id, bufs_by_path = snapshot_workspace_buffers(ws.root, git_snap)

  local baseline = {
    ws_id = ws.id,
    ws_root = ws.root,
    thread_id = thread_id,
    step_id = step_id,
    step_revision = type(opts.step_revision) == "number" and opts.step_revision or nil,
    run_id = util.non_empty(opts.run_id),
    head_sha = git_snap.head_sha,
    head_ref = git_snap.head_ref,
    file_mode_tracked = git_snap.file_mode_tracked,
    head_entries = git_snap.head_entries,
    index_entries = git_snap.index_entries,
    index_conflicts = git_snap.index_conflicts,
    entries = git_snap.entries,
    staged_paths = git_snap.staged_paths,
    buffers = bufs_by_id,
    buffers_by_path = bufs_by_path,
    attributed_writes = {},
    attributed_states = {},
    attributed_buffers = {},
    attribution_violations = {},
    pending_tool_calls = {},
    committed_entry = nil,
    concurrent_actor_seen = nil,
    unknown_write_set = false,
    unknown_write_reasons = {},
    created_at = opts.now ~= nil and opts.now or os.time(),
  }

  local start_blockers = {}
  check_concurrent_actors(ws.id, thread_id, baseline, opts, start_blockers)
  for _, blocker in ipairs(start_blockers) do
    record_concurrent_actor(
      baseline,
      blocker.reason,
      blocker.id,
      "concurrent actor active at step start: " .. blocker.detail
    )
  end

  M.clear_baseline_missing(thread_id, step_id)
  baselines[thread_id] = baselines[thread_id] or {}
  baselines[thread_id][step_id] = baseline
  return vim.deepcopy(baseline), nil
end

---@param thread_id string
---@param step_id string
---@param rel_path string
---@return string|nil, string|nil
function M.record_step_write(thread_id, step_id, rel_path)
  local baseline = M.get_baseline(thread_id, step_id)
  if not baseline then
    return nil, string.format("no active step baseline for thread %s step %s", thread_id, step_id)
  end
  local normalized = step_git.normalize_workspace_rel_path(baseline.ws_root, rel_path)
  if not normalized then
    return nil, "path must stay inside workspace: " .. tostring(rel_path)
  end
  return record_attributed_snapshot(baseline, normalized), nil
end

---@param thread_id string
---@param step_id string
---@param reason? string
---@return boolean, string|nil
function M.record_step_unknown_write(thread_id, step_id, reason)
  local baseline = M.get_baseline(thread_id, step_id)
  if not baseline then
    return false, string.format("no active step baseline for thread %s step %s", thread_id, step_id)
  end
  baseline.unknown_write_set = true
  baseline.unknown_write_reasons = util.append_unique(
    baseline.unknown_write_reasons,
    { util.non_empty(reason) or "unattributable write operation" }
  )
  return true, nil
end

local function extract_tool_path(ev)
  if type(ev.result) == "table" and type(ev.result.path) == "string" then
    return ev.result.path
  end
  if type(ev.args) == "table" then
    return (type(ev.args.path) == "string" and ev.args.path)
      or (type(ev.args.file_path) == "string" and ev.args.file_path)
      or nil
  end
  return nil
end

local function record_tool_path(baseline, name, raw_path)
  local rel = step_git.normalize_workspace_rel_path(baseline.ws_root, raw_path)
  if rel then
    return record_attributed_snapshot(baseline, rel)
  end
  baseline.unknown_write_set = true
  baseline.unknown_write_reasons = util.append_unique(baseline.unknown_write_reasons, {
    string.format("tool %q targeted path outside workspace: %s", name, tostring(raw_path)),
  })
  return nil
end

local function observe_attributable_write(baseline, ev, name, raw_path, call_id)
  baseline.pending_tool_calls = baseline.pending_tool_calls or {}
  if ev.type == "tool_execution_start" then
    if call_id and raw_path then
      local rel = step_git.normalize_workspace_rel_path(baseline.ws_root, raw_path)
      baseline.pending_tool_calls[call_id] = rel and { rel_path = rel }
        or { outside = true, raw_path = raw_path }
    end
    return
  end

  local cached = call_id and baseline.pending_tool_calls[call_id] or nil
  if call_id then
    baseline.pending_tool_calls[call_id] = nil
  end
  if ev.is_error == true then
    return
  end
  if raw_path then
    record_tool_path(baseline, name, raw_path)
  elseif cached then
    if cached.rel_path then
      record_attributed_snapshot(baseline, cached.rel_path)
    elseif cached.outside then
      baseline.unknown_write_set = true
      baseline.unknown_write_reasons = util.append_unique(baseline.unknown_write_reasons, {
        string.format(
          "tool %q targeted path outside workspace: %s",
          name,
          tostring(cached.raw_path)
        ),
      })
    end
  else
    baseline.unknown_write_set = true
    baseline.unknown_write_reasons = util.append_unique(baseline.unknown_write_reasons, {
      string.format("tool %q completed without an attributable path", name),
    })
  end
end

---@param ev table
function M.observe_tool_event(ev)
  if
    type(ev) ~= "table"
    or (ev.type ~= "tool_execution_start" and ev.type ~= "tool_execution_end")
  then
    return
  end
  local bucket = baselines[ev.thread_id]
  if not bucket then
    return
  end

  local name = type(ev.tool_name) == "string" and ev.tool_name:lower() or ""
  if READ_ONLY_TOOLS[name] then
    return
  end

  if ATTRIBUTABLE_WRITE_TOOLS[name] then
    local raw_path = extract_tool_path(ev)
    local call_id = util.non_empty(ev.tool_call_id) or util.non_empty(ev.toolCallId)
    for _, baseline in pairs(bucket) do
      observe_attributable_write(baseline, ev, name, raw_path, call_id)
    end
    return
  end

  local detail =
    string.format("unattributable tool %q executed during step", name ~= "" and name or "unknown")
  for _, baseline in pairs(bucket) do
    baseline.unknown_write_set = true
    baseline.unknown_write_reasons = util.append_unique(baseline.unknown_write_reasons, { detail })
  end
end

local function format_blockers_message(blockers, unknown_paths)
  if #blockers == 0 then
    return nil
  end
  local parts = {}
  for _, blocker in ipairs(blockers) do
    table.insert(parts, string.format("[%s] %s", blocker.reason, blocker.detail))
  end
  local msg = "Auto-commit refused: " .. table.concat(parts, "; ")
  if #unknown_paths > 0 then
    msg = msg .. " (unknown paths: " .. table.concat(unknown_paths, ", ") .. ")"
  end
  return msg
end

local function exclusivity_result(blockers, unknown_paths, delta_paths, snapshot)
  return {
    exclusive = #blockers == 0,
    reason = blockers[1] and blockers[1].reason or nil,
    message = format_blockers_message(blockers, unknown_paths),
    blockers = blockers,
    unknown_paths = unknown_paths,
    delta_paths = delta_paths,
    snapshot = snapshot,
  }
end

local function append_seen_concurrent_actors(baseline, blockers)
  if not baseline or type(baseline.concurrent_actor_seen) ~= "table" then
    return
  end
  for _, seen in ipairs(baseline.concurrent_actor_seen) do
    local duplicate = false
    for _, existing in ipairs(blockers) do
      if existing.reason == seen.reason and existing.id == seen.id then
        duplicate = true
        break
      end
    end
    if not duplicate then
      add_blocker(blockers, seen.reason, seen.detail, nil, seen.id)
    end
  end
end

local function check_attributed_states(ws_root, baseline, cur_snap, blockers)
  if not baseline then
    return
  end
  local violations = baseline.attribution_violations or {}
  for _, key in ipairs(step_git.sorted_items(violations, false)) do
    local v = violations[key]
    if v then
      add_path_blocker(blockers, v.reason, v.detail, v.path)
    end
  end

  local states = baseline.attributed_states or {}
  local attributed = baseline.attributed_writes or {}
  for _, key in ipairs(step_git.sorted_items(states, false)) do
    local rel = attributed[key]
    local expected = states[key]
    if rel and expected and not violations[key] then
      local live = step_git.capture_path_state(
        ws_root,
        rel,
        baseline.file_mode_tracked,
        cur_snap and cur_snap.head_entries or nil,
        cur_snap and cur_snap.index_entries or nil
      )
      local drift = step_git.describe_state_drift(expected, live, baseline.file_mode_tracked)
      if drift then
        add_path_blocker(blockers, "external_modification_after_tool", drift, rel)
      end
    end
  end
end

local function check_index_drift(baseline, cur_snap, allowed_staged, blockers)
  for _, conflict_path in ipairs(cur_snap.index_conflicts or {}) do
    add_path_blocker(blockers, "external_change", "unresolved git index conflict", conflict_path)
  end

  if not baseline then
    for _, staged_path in ipairs(cur_snap.staged_paths) do
      if not allowed_staged[step_git.path_key(staged_path)] then
        add_path_blocker(blockers, "external_change", "pre-staged index entry present", staged_path)
      end
    end
    return
  end

  local seen_keys = {}
  local all_keys = {}
  for k in pairs(baseline.index_entries or {}) do
    seen_keys[k] = true
    table.insert(all_keys, k)
  end
  for k in pairs(cur_snap.index_entries or {}) do
    if not seen_keys[k] then
      seen_keys[k] = true
      table.insert(all_keys, k)
    end
  end
  table.sort(all_keys)

  local reported = {}
  for _, key in ipairs(all_keys) do
    if not allowed_staged[key] then
      local base_idx = baseline.index_entries and baseline.index_entries[key] or nil
      local cur_idx = cur_snap.index_entries and cur_snap.index_entries[key] or nil
      if not step_git.index_entries_equal(base_idx, cur_idx) then
        local path = (cur_idx and cur_idx.path) or (base_idx and base_idx.path) or key
        reported[key] = true
        add_path_blocker(blockers, "external_change", "pre-staged index entry in git index", path)
      end
    end
  end

  for _, staged_path in ipairs(cur_snap.staged_paths) do
    local key = step_git.path_key(staged_path)
    if not allowed_staged[key] and not reported[key] and not baseline.entries[key] then
      add_path_blocker(
        blockers,
        "external_change",
        "pre-staged index entry in git index",
        staged_path
      )
    end
  end
end

local function check_buffer_edits(ws_root, baseline, cur_snap, blockers)
  local cur_bufs = snapshot_workspace_buffers(ws_root, cur_snap)
  local attributed = baseline and baseline.attributed_writes or {}
  local attributed_bufs = baseline and baseline.attributed_buffers or {}
  local base_bufs = baseline and baseline.buffers or {}
  local base_by_path = baseline and baseline.buffers_by_path or {}

  for bufnr, cur in pairs(cur_bufs) do
    local key = step_git.path_key(cur.rel_path)
    if cur.modified then
      add_path_blocker(blockers, "user_edit", "unsaved modified Neovim buffer", cur.rel_path)
    elseif baseline then
      local base = base_bufs[bufnr] or (base_by_path[key] and base_by_path[key][1])
      if base and base.modified and not cur.modified then
        add_path_blocker(
          blockers,
          "user_edit",
          "buffer with pre-existing unsaved edits was saved during step",
          cur.rel_path
        )
      elseif attributed[key] then
        local post_ticks = attributed_bufs[key]
        local expected_tick = post_ticks and post_ticks[bufnr] or nil
        if expected_tick ~= nil and cur.changedtick ~= expected_tick then
          -- Allow benign reloads or edit+undo on an attributed buffer when disk still matches
          -- the recorded post-tool snapshot and buffer content matches disk identically.
          local expected_state = baseline.attributed_states and baseline.attributed_states[key]
            or nil
          local disk_unchanged =
            step_git.path_states_equal(cur.disk_state, expected_state, baseline.file_mode_tracked)
          local matches_disk = buffer_matches_disk(cur, cur.disk_state)
          if not (disk_unchanged and matches_disk) then
            add_path_blocker(
              blockers,
              "external_modification_after_tool",
              "Neovim buffer changedtick advanced after attributed tool write",
              cur.rel_path
            )
          end
        end
      elseif base and cur.changedtick ~= base.changedtick then
        -- Use changedtick as a re-verification trigger: allow benign reloads or edit+undo
        -- on unrelated files only when buffer and disk snapshots still match baseline identically.
        local content_unchanged = cur.content_hash == base.content_hash
        local disk_unchanged =
          step_git.path_states_equal(cur.disk_state, base.disk_state, baseline.file_mode_tracked)
        local matches_disk = buffer_matches_disk(cur, cur.disk_state)
        if not (content_unchanged and disk_unchanged and matches_disk) then
          add_path_blocker(
            blockers,
            "user_edit",
            "Neovim buffer content changed without attributed write",
            cur.rel_path
          )
        end
      end
    end
  end
end

---@param ws_id string
---@param thread_id string|nil
---@param baseline table|nil
---@param opts? { run_id?: string, threads?: table[], allowed_staged?: table<string, boolean> }
---@return PideExclusivityResult
function M.check_exclusivity(ws_id, thread_id, baseline, opts)
  opts = opts or {}
  local blockers = {}
  local ws = workspace.get(ws_id)
  if not ws then
    add_blocker(blockers, "external_change", "unknown workspace: " .. tostring(ws_id))
    return exclusivity_result(blockers, {}, {}, nil)
  end

  local cur_snap, git_err = step_git.snapshot_git_state(ws.root)

  check_concurrent_actors(ws.id, thread_id, baseline, opts, blockers)
  append_seen_concurrent_actors(baseline, blockers)
  check_attributed_states(ws.root, baseline, cur_snap, blockers)
  check_buffer_edits(ws.root, baseline, cur_snap, blockers)

  if not cur_snap then
    add_blocker(blockers, "external_change", "unable to inspect git state: " .. tostring(git_err))
    return exclusivity_result(blockers, {}, {}, nil)
  end

  local allowed_staged = {}
  for p, v in pairs(opts.allowed_staged or {}) do
    if v then
      allowed_staged[step_git.path_key(p)] = true
    end
  end

  if not baseline then
    check_index_drift(nil, cur_snap, allowed_staged, blockers)
    return exclusivity_result(blockers, {}, {}, cur_snap)
  end

  if cur_snap.head_sha ~= baseline.head_sha then
    local detail = string.format(
      "HEAD moved externally (%s -> %s)",
      tostring(baseline.head_sha or "unborn"),
      tostring(cur_snap.head_sha or "unborn")
    )
    add_blocker(blockers, "external_change", detail)
  elseif cur_snap.head_ref ~= baseline.head_ref then
    local detail = string.format(
      "HEAD branch changed externally (%s -> %s)",
      tostring(baseline.head_ref or "detached"),
      tostring(cur_snap.head_ref or "detached")
    )
    add_blocker(blockers, "external_change", detail)
  end

  if cur_snap.file_mode_tracked ~= baseline.file_mode_tracked then
    add_blocker(blockers, "external_change", "git core.fileMode changed during step")
  end

  if next(baseline.entries) ~= nil then
    local dirty_paths = vim.tbl_map(function(e)
      return e.path
    end, vim.tbl_values(baseline.entries))
    table.sort(dirty_paths)
    add_blocker(
      blockers,
      "dirty_baseline",
      "baseline is not clean; pre-existing uncommitted or untracked changes: "
        .. table.concat(dirty_paths, ", "),
      dirty_paths[1]
    )
  end

  check_index_drift(baseline, cur_snap, allowed_staged, blockers)

  local attributed = baseline.attributed_writes or {}
  local unknown_set, delta_set = {}, {}
  for _, key in ipairs(step_git.sorted_items(cur_snap.entries, false)) do
    local cur_entry = cur_snap.entries[key]
    if not baseline.entries[key] then
      delta_set[key] = cur_entry.path
      if not attributed[key] then
        unknown_set[key] = cur_entry.path
        add_path_blocker(
          blockers,
          "unknown_write_set",
          "unattributed workspace change",
          cur_entry.path
        )
      end
      if cur_entry.orig_path then
        local orig_key = step_git.path_key(cur_entry.orig_path)
        delta_set[orig_key] = cur_entry.orig_path
        if not attributed[orig_key] then
          unknown_set[orig_key] = cur_entry.orig_path
          add_path_blocker(
            blockers,
            "unknown_write_set",
            "unattributed rename source path",
            cur_entry.orig_path
          )
        end
      end
    end
  end

  if baseline.unknown_write_set then
    local detail = #baseline.unknown_write_reasons > 0
        and table.concat(baseline.unknown_write_reasons, ", ")
      or "unknown write set detected during step"
    add_blocker(blockers, "unknown_write_set", detail)
  end

  return exclusivity_result(
    blockers,
    step_git.sorted_items(unknown_set, true),
    step_git.sorted_items(delta_set, true),
    cur_snap
  )
end

---@param ws_id string
---@param opts? { thread_id?: string, step_id?: string, run_id?: string, threads?: table[] }
---@return boolean, string|nil, PideExclusivityResult
function M.workspace_busy(ws_id, opts)
  opts = opts or {}
  local baseline = nil
  if util.non_empty(opts.thread_id) and util.non_empty(opts.step_id) then
    baseline = M.get_baseline(opts.thread_id, opts.step_id)
  elseif util.non_empty(opts.thread_id) and baselines[opts.thread_id] then
    for _, b in pairs(baselines[opts.thread_id]) do
      if b.ws_id == ws_id then
        baseline = b
        break
      end
    end
  end
  local check = M.check_exclusivity(ws_id, opts.thread_id, baseline, opts)
  return not check.exclusive, check.reason, check
end

local function resolve_step_revision(th, step_id, opts)
  if type(opts.step_revision) == "number" then
    return opts.step_revision
  end
  local plan_raw = opts.candidate_plan ~= nil and opts.candidate_plan or (th and th.plan)
  local plan = plan_raw ~= nil and thread_plan.normalize(plan_raw) or nil
  local item = plan and thread_plan.find_item(plan, step_id) or nil
  local latest = item and item.steps and item.steps[#item.steps] or nil
  return latest and latest.revision or 1
end

local function resolve_commit_message(th, step_id, opts)
  if util.non_empty(opts.message) then
    return vim.trim(opts.message)
  end
  local plan_raw = opts.candidate_plan ~= nil and opts.candidate_plan or (th and th.plan)
  local plan = plan_raw ~= nil and thread_plan.normalize(plan_raw) or nil
  local item = plan and thread_plan.find_item(plan, step_id) or nil
  if item then
    local latest = item.steps and item.steps[#item.steps] or nil
    if latest and util.non_empty(latest.commit_subject) then
      return vim.trim(latest.commit_subject)
    end
    if util.non_empty(item.title) then
      return string.format("step(%s): %s", step_id, vim.trim(item.title))
    end
  end
  return string.format("step(%s): commit changes", step_id)
end

local function apply_commit_to_thread(th, step_id, entry)
  if type(th) ~= "table" then
    return
  end
  th.step_commits = th.step_commits or {}
  local already = false
  for _, sc in ipairs(th.step_commits) do
    if type(sc) == "table" and sc.sha == entry.sha and sc.step_id == step_id then
      already = true
      break
    end
  end
  if not already then
    table.insert(th.step_commits, vim.deepcopy(entry))
  end

  local plan = th.plan ~= nil and thread_plan.normalize(th.plan) or nil
  local item = plan and thread_plan.find_item(plan, step_id) or nil
  if item then
    local latest = item.steps and item.steps[#item.steps] or nil
    local existing_refs = latest and latest.refs or {}
    local record = {
      commit_subject = (latest and util.non_empty(latest.commit_subject)) or entry.subject,
      refs = {
        files = util.append_unique(existing_refs.files, entry.files),
        commits = util.append_unique(existing_refs.commits, { entry.sha }),
      },
    }
    if not latest then
      record.status = item.status == "done" and "done" or "running"
      record.owner = th.id
    end
    local stored = thread_plan_steps.prepare_record(th.plan, step_id, record, {
      now = entry.committed_at,
    })
    if stored then
      th.plan = stored
    end
  end
end

local function persist_and_emit_commit(th, step_id, entry, hooks)
  local prev_step_commits = type(th) == "table" and vim.deepcopy(th.step_commits) or nil
  local prev_plan = type(th) == "table" and vim.deepcopy(th.plan) or nil

  apply_commit_to_thread(th, step_id, entry)

  if hooks and type(hooks.on_persist) == "function" and type(th) == "table" then
    local ok_save, save_err = hooks.on_persist(th.ws_id)
    if ok_save == false then
      th.step_commits = prev_step_commits
      th.plan = prev_plan
      return false, tostring(save_err or "persist failed")
    end
  end

  if hooks and type(hooks.on_event) == "function" and type(th) == "table" then
    hooks.on_event({
      type = "step_committed",
      thread_id = th.id,
      step_id = step_id,
      step_revision = entry.step_revision,
      sha = entry.sha,
      short_sha = entry.short_sha,
      message = entry.message,
      files = vim.deepcopy(entry.files),
    })
  end
  return true, nil
end

local function finalize_commit(ws_id, thread_id, step_id, baseline, entry, opts, reused_existing)
  baseline.committed_entry = vim.deepcopy(entry)
  local result_base = { committed = true }
  if reused_existing then
    result_base.reused_existing = true
  end
  if opts.defer_persist then
    return vim.tbl_extend("force", result_base, entry)
  end

  local ok_persist, persist_err = persist_and_emit_commit(opts.thread, step_id, entry, opts.hooks)
  if not ok_persist then
    result_base.persisted = false
    result_base.persist_error = persist_err
    return vim.tbl_extend("force", result_base, entry)
  end

  M.clear_baseline(thread_id, step_id)
  M.clear_baseline_missing(thread_id, step_id)
  workspace.refresh_status_async(ws_id)
  result_base.persisted = true
  return vim.tbl_extend("force", result_base, entry)
end

---@param ws_id string
---@param thread_id string
---@param step_id string
---@param opts? table
---@return PideStepCommitResult
function M.commit_step(ws_id, thread_id, step_id, opts)
  opts = opts or {}
  local cfg_plans = config.get().plans
  if
    opts.auto_commit == false or (type(cfg_plans) == "table" and cfg_plans.auto_commit == false)
  then
    return step_git.commit_fail(
      "auto_commit_disabled",
      "Auto-commit is disabled (plans.auto_commit = false or disabled for this call)."
    )
  end

  local ws = workspace.get(ws_id)
  if not ws then
    return step_git.commit_fail("unknown_workspace", "Unknown workspace: " .. tostring(ws_id))
  end
  if workspace.is_read_only(ws) or thread_store.is_workspace_read_only(ws.id) then
    return step_git.commit_fail("read_only", "Workspace is read-only; refusing step commit.")
  end

  local baseline = M.get_baseline(thread_id, step_id)
  if not baseline or baseline.ws_id ~= ws.id then
    local missing = M.get_baseline_missing(thread_id, step_id)
    local msg = missing and missing.message
      or string.format(
        "No active step baseline recorded for thread %s step %s.",
        thread_id,
        step_id
      )
    return step_git.commit_fail("baseline_missing", msg, {
      needs_manual_review = true,
      blockers = { { reason = "baseline_missing", detail = msg } },
    })
  end

  local step_revision = resolve_step_revision(opts.thread, step_id, opts)
  local commit_message = resolve_commit_message(opts.thread, step_id, opts)

  local existing = step_git.inspect_existing_commit(
    ws.root,
    opts.thread,
    step_id,
    step_revision,
    baseline,
    commit_message
  )
  if existing then
    existing.step_revision = existing.step_revision or step_revision
    return finalize_commit(ws.id, thread_id, step_id, baseline, existing, opts, true)
  end

  local pre_check = M.check_exclusivity(ws.id, thread_id, baseline, opts)
  if not pre_check.exclusive then
    return step_git.commit_fail(pre_check.reason, pre_check.message, {
      unknown_paths = pre_check.unknown_paths,
      blockers = pre_check.blockers,
      delta_paths = pre_check.delta_paths,
    })
  end

  local delta_paths = pre_check.delta_paths
  if #delta_paths == 0 then
    return step_git.commit_fail("no_changes", "No step changes to commit.", { delta_paths = {} })
  end

  local sha, fail_res = step_git.build_and_commit_via_temp_index(
    ws.root,
    baseline,
    delta_paths,
    commit_message,
    function(verified_list)
      -- Re-verify exclusivity and live paths right before creating the commit and advancing HEAD.
      local post_check = M.check_exclusivity(ws.id, thread_id, baseline, opts)
      if not post_check.exclusive then
        return step_git.commit_fail(post_check.reason, post_check.message, {
          unknown_paths = post_check.unknown_paths,
          blockers = post_check.blockers,
          delta_paths = delta_paths,
        })
      end
      for _, v in ipairs(verified_list) do
        local live_again = step_git.capture_path_state(
          ws.root,
          v.path,
          baseline.file_mode_tracked,
          post_check.snapshot and post_check.snapshot.head_entries or nil,
          post_check.snapshot and post_check.snapshot.index_entries or nil
        )
        local drift = step_git.describe_state_drift(v.state, live_again, baseline.file_mode_tracked)
        if drift then
          local blockers = {
            {
              reason = "external_modification_after_tool",
              detail = drift .. ": " .. v.path,
              path = v.path,
            },
          }
          return step_git.commit_fail(
            "external_modification_after_tool",
            format_blockers_message(blockers, {}),
            { blockers = blockers, delta_paths = delta_paths }
          )
        end
      end
      return nil
    end
  )
  if not sha then
    return fail_res
  end

  local commit_subject = util.split_lines(commit_message)[1] or commit_message
  local now = opts.now ~= nil and opts.now or os.time()
  local entry = {
    step_id = step_id,
    step_revision = step_revision,
    sha = sha,
    short_sha = sha:sub(1, 7),
    message = commit_message,
    subject = commit_subject,
    files = vim.deepcopy(delta_paths),
    committed_at = now,
  }
  return finalize_commit(ws.id, thread_id, step_id, baseline, entry, opts, false)
end

function M.reset()
  baselines = {}
  baseline_missing_marks = {}
end

return M
