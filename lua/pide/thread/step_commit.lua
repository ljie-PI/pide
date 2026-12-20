--- Step baseline snapshots, 5-source exclusivity checks, and fail-closed step commits.
local background = require("pide.background")
local config = require("pide.config")
local subagents = require("pide.subagents")
local thread_plan = require("pide.thread.plan")
local thread_plan_steps = require("pide.thread.plan_steps")
local thread_store = require("pide.thread.store")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local uv = vim.uv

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
local MISSING_FILE_HASH = "<missing>"

local baselines = {}

---@alias PideExclusivityReason
---| "background_task"
---| "subagent_run"
---| "active_thread"
---| "user_edit"
---| "dirty_baseline"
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
---@field reason? string
---@field message? string
---@field sha? string
---@field short_sha? string
---@field step_id? string
---@field subject? string
---@field files? string[]
---@field committed_at? integer
---@field unknown_paths? string[]
---@field blockers? PideExclusivityBlocker[]
---@field delta_paths? string[]

local function path_key(rel)
  local normalized = tostring(rel):gsub("\\", "/")
  return util.is_windows() and normalized:lower() or normalized
end

local function is_pide_rel_path(rel)
  local key = path_key(rel)
  return key == ".pide" or vim.startswith(key, ".pide/")
end

local function sorted_items(tbl, use_values)
  local out = {}
  for k, v in pairs(tbl) do
    table.insert(out, use_values and v or k)
  end
  table.sort(out)
  return out
end

local function add_blocker(blockers, reason, detail, path, id)
  table.insert(blockers, { reason = reason, detail = detail, path = path, id = id })
end

local function add_path_blocker(blockers, reason, prefix, path)
  add_blocker(blockers, reason, prefix .. ": " .. path, path)
end

local function append_unique(list, values)
  local out = list and vim.deepcopy(list) or {}
  for _, v in ipairs(values or {}) do
    if type(v) == "string" and v ~= "" and not vim.tbl_contains(out, v) then
      table.insert(out, v)
    end
  end
  return out
end

local function commit_fail(reason, message, extra)
  return vim.tbl_extend("force", extra or {}, {
    committed = false,
    reason = reason,
    message = message,
  })
end

local function run_git_raw(cwd, args)
  local cmd = vim.list_extend({ "git", "-C", cwd }, args)
  local res = vim.system(cmd, { text = false }):wait()
  if res.code ~= 0 then
    return nil, vim.trim(res.stderr or res.stdout or "git command failed")
  end
  return res.stdout or "", nil
end

local function read_head_sha(root)
  local out = util.run_git(root, { "rev-parse", "--verify", "HEAD^{commit}" })
  return util.non_empty(type(out) == "string" and vim.trim(out) or nil)
end

local function normalize_workspace_rel_path(root, raw_path)
  local trimmed = type(raw_path) == "string" and vim.trim(raw_path) or ""
  if trimmed == "" or trimmed:find("%z") then
    return nil
  end
  local rel = workspace.relative_path(root, (trimmed:gsub("\\", "/")))
  rel = rel and rel ~= "" and rel:gsub("\\", "/") or nil
  return rel and not is_pide_rel_path(rel) and rel or nil
end

local function fingerprint_file(root, rel_path)
  local abs_path = root .. "/" .. rel_path
  local stat = uv.fs_lstat(abs_path)
  if not stat then
    return { exists = false }
  end
  local sha = nil
  if stat.type == "link" then
    sha = vim.fn.sha256("link:" .. (uv.fs_readlink(abs_path) or ""))
  elseif stat.type == "file" then
    local fh = io.open(abs_path, "rb")
    if fh then
      sha = vim.fn.sha256(fh:read("*a") or "")
      fh:close()
    end
  else
    sha = vim.fn.sha256(tostring(stat.type) .. ":" .. tostring(stat.size))
  end
  return {
    exists = true,
    type = stat.type,
    size = stat.size,
    mtime_sec = stat.mtime and stat.mtime.sec or nil,
    mtime_nsec = stat.mtime and stat.mtime.nsec or nil,
    mode = stat.mode,
    sha256 = sha,
  }
end

local function fingerprints_equal(a, b)
  if a == nil or b == nil then
    return a == b
  end
  if a.exists ~= b.exists then
    return false
  end
  return not a.exists
    or (a.type == b.type and a.size == b.size and a.mode == b.mode and a.sha256 == b.sha256)
end

local function file_content_hash(root, rel_path)
  local fp = fingerprint_file(root, rel_path)
  if not fp.exists then
    return MISSING_FILE_HASH
  end
  return fp.sha256
end

local function snapshot_git_state(root)
  local inside = util.run_git(root, { "rev-parse", "--is-inside-work-tree" })
  if type(inside) ~= "string" or vim.trim(inside) ~= "true" then
    return nil, "not_git_repo"
  end
  local out, err = run_git_raw(root, { "status", "--porcelain=v1", "-z", "-uall" })
  if not out then
    return nil, "git status failed: " .. tostring(err)
  end

  local entries, staged_set = {}, {}
  local parts = vim.split(out, "\0", { plain = true })
  local i = 1
  while i <= #parts do
    local token = parts[i]
    if token ~= "" and #token >= 4 then
      local x, y = token:sub(1, 1), token:sub(2, 2)
      local path = token:sub(4):gsub("\\", "/")
      local orig_path = nil
      if x == "R" or x == "C" or y == "R" or y == "C" then
        i = i + 1
        orig_path = parts[i] and parts[i] ~= "" and parts[i]:gsub("\\", "/") or nil
      end
      if path ~= "" and not is_pide_rel_path(path) then
        local key = path_key(path)
        entries[key] = {
          path = path,
          x = x,
          y = y,
          orig_path = orig_path,
          fingerprint = fingerprint_file(root, path),
        }
        if x ~= " " and x ~= "?" and x ~= "!" then
          staged_set[key] = path
        end
      end
    end
    i = i + 1
  end

  return {
    head_sha = read_head_sha(root),
    entries = entries,
    staged_paths = sorted_items(staged_set, true),
  },
    nil
end

local function snapshot_workspace_buffers(root)
  local by_buf, by_path = {}, {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if
      vim.api.nvim_buf_is_valid(buf)
      and vim.api.nvim_buf_is_loaded(buf)
      and vim.bo[buf].buftype == ""
      and vim.b[buf].pide_diff_side ~= "base"
    then
      local name = vim.api.nvim_buf_get_name(buf)
      local rel = name ~= "" and normalize_workspace_rel_path(root, name) or nil
      if rel then
        local key = path_key(rel)
        local snap = {
          bufnr = buf,
          rel_path = rel,
          changedtick = vim.api.nvim_buf_get_changedtick(buf),
          modified = vim.bo[buf].modified == true,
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

local function record_attributed_snapshot(baseline, rel)
  local key = path_key(rel)
  baseline.attributed_writes[key] = rel
  baseline.attributed_hashes = baseline.attributed_hashes or {}
  baseline.attributed_buffers = baseline.attributed_buffers or {}
  baseline.attributed_hashes[key] = file_content_hash(baseline.ws_root, rel)
  baseline.attributed_buffers[key] = snapshot_path_buffer_ticks(baseline.ws_root, key)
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
---@param opts? { run_id?: string, threads?: table[], now?: integer }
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

  local git_snap, git_err = snapshot_git_state(ws.root)
  if not git_snap then
    return nil, git_err
  end
  local bufs_by_id, bufs_by_path = snapshot_workspace_buffers(ws.root)

  local baseline = {
    ws_id = ws.id,
    ws_root = ws.root,
    thread_id = thread_id,
    step_id = step_id,
    run_id = util.non_empty(opts.run_id),
    head_sha = git_snap.head_sha,
    entries = git_snap.entries,
    staged_paths = git_snap.staged_paths,
    buffers = bufs_by_id,
    buffers_by_path = bufs_by_path,
    attributed_writes = {},
    attributed_hashes = {},
    attributed_buffers = {},
    pending_tool_calls = {},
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
  local normalized = normalize_workspace_rel_path(baseline.ws_root, rel_path)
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
  baseline.unknown_write_reasons = append_unique(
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
  local rel = normalize_workspace_rel_path(baseline.ws_root, raw_path)
  if rel then
    return record_attributed_snapshot(baseline, rel)
  end
  baseline.unknown_write_set = true
  baseline.unknown_write_reasons = append_unique(baseline.unknown_write_reasons, {
    string.format("tool %q targeted path outside workspace: %s", name, tostring(raw_path)),
  })
  return nil
end

local function observe_attributable_write(baseline, ev, name, raw_path, call_id)
  baseline.pending_tool_calls = baseline.pending_tool_calls or {}
  if ev.type == "tool_execution_start" then
    if call_id and raw_path then
      local rel = normalize_workspace_rel_path(baseline.ws_root, raw_path)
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
      baseline.unknown_write_reasons = append_unique(baseline.unknown_write_reasons, {
        string.format(
          "tool %q targeted path outside workspace: %s",
          name,
          tostring(cached.raw_path)
        ),
      })
    end
  else
    baseline.unknown_write_set = true
    baseline.unknown_write_reasons = append_unique(baseline.unknown_write_reasons, {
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
    baseline.unknown_write_reasons = append_unique(baseline.unknown_write_reasons, { detail })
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

local function check_attributed_file_hashes(ws_root, baseline, blockers)
  if not baseline or type(baseline.attributed_hashes) ~= "table" then
    return
  end
  local attributed = baseline.attributed_writes or {}
  for _, key in ipairs(sorted_items(baseline.attributed_hashes, false)) do
    local rel = attributed[key]
    if rel then
      local expected_hash = baseline.attributed_hashes[key]
      local live_hash = file_content_hash(ws_root, rel)
      if live_hash ~= expected_hash then
        add_path_blocker(
          blockers,
          "external_modification_after_tool",
          "attributed file modified after tool execution",
          rel
        )
      end
    end
  end
end

local function check_buffer_edits(ws_root, baseline, blockers)
  local cur_bufs = snapshot_workspace_buffers(ws_root)
  local attributed = baseline and baseline.attributed_writes or {}
  local attributed_bufs = baseline and baseline.attributed_buffers or {}
  local base_bufs = baseline and baseline.buffers or {}
  local base_by_path = baseline and baseline.buffers_by_path or {}

  for bufnr, cur in pairs(cur_bufs) do
    local key = path_key(cur.rel_path)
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
          add_path_blocker(
            blockers,
            "external_modification_after_tool",
            "Neovim buffer changedtick advanced after attributed tool write",
            cur.rel_path
          )
        end
      elseif base and cur.changedtick ~= base.changedtick then
        add_path_blocker(
          blockers,
          "user_edit",
          "Neovim buffer changedtick advanced without attributed write",
          cur.rel_path
        )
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

  check_concurrent_actors(ws.id, thread_id, baseline, opts, blockers)
  append_seen_concurrent_actors(baseline, blockers)
  check_attributed_file_hashes(ws.root, baseline, blockers)
  check_buffer_edits(ws.root, baseline, blockers)

  local cur_snap, git_err = snapshot_git_state(ws.root)
  if not cur_snap then
    add_blocker(blockers, "external_change", "unable to inspect git state: " .. tostring(git_err))
    return exclusivity_result(blockers, {}, {}, nil)
  end

  local allowed_staged = {}
  for p, v in pairs(opts.allowed_staged or {}) do
    if v then
      allowed_staged[path_key(p)] = true
    end
  end

  if not baseline then
    for _, staged_path in ipairs(cur_snap.staged_paths) do
      if not allowed_staged[path_key(staged_path)] then
        add_path_blocker(blockers, "external_change", "pre-staged index entry present", staged_path)
      end
    end
    return exclusivity_result(blockers, {}, {}, cur_snap)
  end

  if cur_snap.head_sha ~= baseline.head_sha then
    local detail = string.format(
      "HEAD moved externally (%s -> %s)",
      tostring(baseline.head_sha or "unborn"),
      tostring(cur_snap.head_sha or "unborn")
    )
    add_blocker(blockers, "external_change", detail)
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

  for _, staged_path in ipairs(cur_snap.staged_paths) do
    local key = path_key(staged_path)
    if not allowed_staged[key] and not baseline.entries[key] then
      add_path_blocker(
        blockers,
        "external_change",
        "pre-staged index entry in git index",
        staged_path
      )
    end
  end

  local attributed = baseline.attributed_writes or {}
  local unknown_set, delta_set = {}, {}
  for _, key in ipairs(sorted_items(cur_snap.entries, false)) do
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
      if cur_entry.orig_path and not attributed[path_key(cur_entry.orig_path)] then
        unknown_set[path_key(cur_entry.orig_path)] = cur_entry.orig_path
        add_path_blocker(
          blockers,
          "unknown_write_set",
          "unattributed rename source path",
          cur_entry.orig_path
        )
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
    sorted_items(unknown_set, true),
    sorted_items(delta_set, true),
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

local function unstage_paths(root, head_sha, paths)
  if #paths == 0 then
    return
  end
  local args = head_sha and { "reset", "-q", "HEAD", "--" } or { "rm", "--cached", "-q", "--" }
  vim.list_extend(args, paths)
  util.run_git(root, args)
end

local function resolve_commit_message(th, step_id, opts)
  if util.non_empty(opts.message) then
    return vim.trim(opts.message)
  end
  local plan = th and th.plan ~= nil and thread_plan.normalize(th.plan) or nil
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

local function record_commit_on_thread(th, step_id, entry, hooks)
  if type(th) ~= "table" then
    return
  end
  th.step_commits = th.step_commits or {}
  table.insert(th.step_commits, vim.deepcopy(entry))

  local plan = th.plan ~= nil and thread_plan.normalize(th.plan) or nil
  local item = plan and thread_plan.find_item(plan, step_id) or nil
  if item then
    local latest = item.steps and item.steps[#item.steps] or nil
    local existing_refs = latest and latest.refs or {}
    local record = {
      commit_subject = (latest and util.non_empty(latest.commit_subject)) or entry.subject,
      refs = {
        files = append_unique(existing_refs.files, entry.files),
        commits = append_unique(existing_refs.commits, { entry.sha }),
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

  if hooks and type(hooks.on_persist) == "function" then
    hooks.on_persist(th.ws_id)
  end
  if hooks and type(hooks.on_event) == "function" then
    hooks.on_event({
      type = "step_committed",
      thread_id = th.id,
      step_id = step_id,
      sha = entry.sha,
      short_sha = entry.short_sha,
      message = entry.message,
      files = vim.deepcopy(entry.files),
    })
  end
end

local function find_drifted_staged_path(ws_root, post_snapshot, delta_paths, pre_fingerprints)
  local staged_rename_sources = {}
  for _, entry in pairs(post_snapshot.entries) do
    if entry.x == "R" and entry.y == " " and entry.orig_path then
      staged_rename_sources[path_key(entry.orig_path)] = entry
    end
  end
  for _, path in ipairs(delta_paths) do
    local key = path_key(path)
    local cur_entry = post_snapshot.entries[key]
    local cur_fp = cur_entry and cur_entry.fingerprint or fingerprint_file(ws_root, path)
    local ok_entry = cur_entry ~= nil and cur_entry.y == " "
    local ok_rename_orig = cur_entry == nil and staged_rename_sources[key] ~= nil
    if
      not (ok_entry or ok_rename_orig) or not fingerprints_equal(pre_fingerprints[key], cur_fp)
    then
      return path
    end
  end
  return nil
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
    return commit_fail(
      "auto_commit_disabled",
      "Auto-commit is disabled (plans.auto_commit = false or disabled for this call)."
    )
  end

  local ws = workspace.get(ws_id)
  if not ws then
    return commit_fail("unknown_workspace", "Unknown workspace: " .. tostring(ws_id))
  end
  if workspace.is_read_only(ws) or thread_store.is_workspace_read_only(ws.id) then
    return commit_fail("read_only", "Workspace is read-only; refusing step commit.")
  end

  local baseline = M.get_baseline(thread_id, step_id)
  if not baseline or baseline.ws_id ~= ws.id then
    return commit_fail(
      "missing_baseline",
      string.format("No active step baseline recorded for thread %s step %s.", thread_id, step_id)
    )
  end

  local pre_check = M.check_exclusivity(ws.id, thread_id, baseline, opts)
  if not pre_check.exclusive then
    return commit_fail(pre_check.reason, pre_check.message, {
      unknown_paths = pre_check.unknown_paths,
      blockers = pre_check.blockers,
      delta_paths = pre_check.delta_paths,
    })
  end

  local delta_paths = pre_check.delta_paths
  if #delta_paths == 0 then
    return commit_fail("no_changes", "No step changes to commit.", { delta_paths = {} })
  end

  local allowed_staged, pre_fingerprints = {}, {}
  local add_args = { "add", "--" }
  for _, path in ipairs(delta_paths) do
    local key = path_key(path)
    allowed_staged[key] = true
    local snap_entry = pre_check.snapshot and pre_check.snapshot.entries[key]
    pre_fingerprints[key] = snap_entry and snap_entry.fingerprint or fingerprint_file(ws.root, path)
    table.insert(add_args, path)
  end

  local _, add_err = util.run_git(ws.root, add_args)
  if add_err then
    unstage_paths(ws.root, baseline.head_sha, delta_paths)
    return commit_fail(
      "git_stage_failed",
      "Failed to stage attributed step paths: " .. tostring(add_err)
    )
  end

  local post_check = M.check_exclusivity(
    ws.id,
    thread_id,
    baseline,
    vim.tbl_extend("force", opts, { allowed_staged = allowed_staged })
  )
  local drifted_path = post_check.exclusive
      and post_check.snapshot
      and find_drifted_staged_path(ws.root, post_check.snapshot, delta_paths, pre_fingerprints)
    or nil
  if not post_check.exclusive or drifted_path then
    unstage_paths(ws.root, baseline.head_sha, delta_paths)
    local blockers = post_check.blockers or {}
    local message = post_check.message
    if drifted_path then
      add_path_blocker(
        blockers,
        "external_change",
        "file changed between staging and commit",
        drifted_path
      )
      message = format_blockers_message(blockers, post_check.unknown_paths or {})
    end
    return commit_fail(post_check.reason or "external_change", message, {
      unknown_paths = post_check.unknown_paths or {},
      blockers = blockers,
      delta_paths = delta_paths,
    })
  end

  local commit_message = resolve_commit_message(opts.thread, step_id, opts)
  local commit_subject = util.split_lines(commit_message)[1] or commit_message
  local commit_args = { "commit", "--only", "-m", commit_message, "--" }
  vim.list_extend(commit_args, delta_paths)

  local _, commit_err = util.run_git(ws.root, commit_args)
  if commit_err then
    unstage_paths(ws.root, baseline.head_sha, delta_paths)
    return commit_fail("git_commit_failed", "Git commit failed: " .. tostring(commit_err))
  end

  local sha = read_head_sha(ws.root)
  if not sha then
    return commit_fail("git_commit_failed", "Unable to read HEAD SHA after commit.")
  end

  local now = opts.now ~= nil and opts.now or os.time()
  local entry = {
    step_id = step_id,
    sha = sha,
    short_sha = sha:sub(1, 7),
    message = commit_message,
    subject = commit_subject,
    files = vim.deepcopy(delta_paths),
    committed_at = now,
  }

  record_commit_on_thread(opts.thread, step_id, entry, opts.hooks)
  M.clear_baseline(thread_id, step_id)
  workspace.refresh_status_async(ws.id)

  return vim.tbl_extend("force", { committed = true }, entry)
end

function M.reset()
  baselines = {}
end

return M
