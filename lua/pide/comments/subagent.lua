--- Comment-batch subagent dispatch (combined & per-comment fan-out), B0-3 mapping,
--- reply write-back on `run_result`, and cross-workspace jump actions.
local comment_delivery = require("pide.comments.delivery")
local comment_fanout = require("pide.comments.fanout")
local comment_origin = require("pide.comments.origin")
local comment_protocol = require("pide.comments.protocol")
local comment_relocate = require("pide.comments.relocate")
local comment_state = require("pide.comments.state")
local subagents = require("pide.subagents")
local thread = require("pide.thread")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local VALID_MODES = {
  combined = true,
  fanout = true,
}

local TERMINAL_RUN_STATUSES = {
  completed = true,
  budget_exhausted = true,
  failed = true,
  cancelled = true,
}

local status_emitter = util.new_emitter()
local listener_disposables = util.new_disposables()
local enabled = false
local tracked_runs = {}

---@param fn fun(ev: table)
---@return fun() unsubscribe
function M.on_status_change(fn)
  return status_emitter.on(fn)
end

local function resolve_workspace(ws_id)
  if ws_id ~= nil then
    return workspace.resolve(ws_id, { writable = true })
  end
  local active_id = ui.active_ws_id()
  if active_id and workspace.get(active_id) then
    return workspace.resolve(active_id, { writable = true })
  end
  return workspace.resolve(nil, { writable = true })
end

local function is_exec_workspace_available(ws)
  return type(ws) == "table"
    and ws.archived ~= true
    and util.non_empty(ws.root) ~= nil
    and vim.fn.isdirectory(ws.root) == 1
end

local function collect_sendable_comments(ws, comment_ids)
  local candidates
  if type(comment_ids) == "table" then
    local seen = {}
    candidates = {}
    for _, cid in ipairs(comment_ids) do
      if type(cid) == "string" and not seen[cid] then
        seen[cid] = true
        local c = comment_state.get(cid, ws.id)
        if c then
          table.insert(candidates, c)
        end
      end
    end
  else
    candidates = comment_state.list(ws.id, { include_dismissed = false, selected = true })
  end

  local pre_ids = {}
  for _, c in ipairs(candidates) do
    if comment_state.is_sendable(c) then
      table.insert(pre_ids, c.id)
    end
  end
  if #pre_ids == 0 then
    return nil, "no sendable comments"
  end

  comment_relocate.relocate_workspace(ws.id, pre_ids, { sync = true })
  local refreshed = {}
  for _, cid in ipairs(pre_ids) do
    local c = comment_state.get(cid, ws.id)
    if c and comment_state.is_sendable(c) then
      table.insert(refreshed, c)
    end
  end
  if #refreshed == 0 then
    return nil, "no sendable comments"
  end
  return refreshed, nil
end

local function rel_key(rel)
  if type(rel) ~= "string" then
    return nil
  end
  return util.is_windows() and rel:lower() or rel
end

local function read_git_status_sets(ws_id)
  local changes, git_err = workspace.list_git_changes(ws_id)
  if not changes then
    return nil, nil, tostring(git_err or "git status failed")
  end
  local untracked = {}
  local uncommitted = {}
  for _, entry in ipairs(changes) do
    local key = rel_key(entry.path)
    if key then
      if entry.untracked then
        untracked[key] = true
      else
        uncommitted[key] = true
      end
    end
    if entry.orig_path then
      local orig_key = rel_key(entry.orig_path)
      if orig_key then
        uncommitted[orig_key] = true
      end
    end
  end
  return untracked, uncommitted, nil
end

local function inspect_file_states(source_ws, comments, overrides)
  local untracked_set = nil
  local uncommitted_set = nil
  local entries = {}
  local rel_by_id = {}

  for _, c in ipairs(comments) do
    local rel, path_err = comment_fanout.normalize_relative_path(c.file, source_ws.root)
    if not rel then
      return nil, nil, path_err
    end
    rel_by_id[c.id] = rel

    local ov = type(overrides) == "table" and (overrides[c.id] or overrides[rel]) or nil
    local dirty = false
    local is_untracked = false
    local is_uncommitted = false

    if type(ov) == "table" then
      dirty = ov.dirty_buffer == true
      is_untracked = ov.untracked == true
      is_uncommitted = ov.uncommitted == true
    else
      if not untracked_set then
        local u_set, m_set, git_err = read_git_status_sets(source_ws.id)
        if not u_set then
          return nil, nil, git_err
        end
        untracked_set, uncommitted_set = u_set, m_set
      end
      local abs_path = util.resolve_path(source_ws.root, rel)
      local loaded_buf = abs_path and workspace.find_loaded_file_buf(abs_path) or nil
      if
        loaded_buf
        and vim.api.nvim_buf_is_valid(loaded_buf)
        and vim.bo[loaded_buf].buftype == ""
        and vim.bo[loaded_buf].modified
        and vim.b[loaded_buf].pide_diff_side ~= "base"
      then
        dirty = true
      end
      local key = rel_key(rel)
      if key and untracked_set[key] then
        is_untracked = true
      elseif key and uncommitted_set[key] then
        is_uncommitted = true
      elseif c.source_type == "plan" or vim.startswith(rel, ".pide/plans/") then
        local in_head = util.run_git(source_ws.root, { "cat-file", "-e", "HEAD:" .. rel }) ~= nil
        if not in_head then
          is_untracked = true
        end
      end
    end

    table.insert(entries, {
      comment_id = c.id,
      file = rel,
      dirty_buffer = dirty,
      untracked = is_untracked,
      uncommitted = is_uncommitted,
    })
  end

  return entries, rel_by_id, nil
end

local function build_map_opts(comment, rel_path, source_ws, exec_ws, ref_override)
  local cross = exec_ws ~= nil and exec_ws.id ~= source_ws.id
  if not cross and not ref_override then
    return {}
  end

  local side = comment.side or "modified"
  if side == "base" then
    local base_ref = util.non_empty(comment.base_ref)
    if base_ref and base_ref ~= "HEAD" then
      local root = (exec_ws and util.non_empty(exec_ws.root)) or source_ws.root
      local readable = util.run_git(root, { "cat-file", "-e", base_ref .. ":" .. rel_path }) ~= nil
      if not readable then
        return { base_unreadable = true }
      end
    end
    return {}
  end

  if ref_override then
    local raw = util.run_git(source_ws.root, { "show", ref_override .. ":" .. rel_path })
    if raw then
      return { execution_lines = workspace.lines_from_text(raw) }
    end
    return { execution_file_missing = true }
  end

  if exec_ws and util.non_empty(exec_ws.root) then
    local exec_abs = util.resolve_path(exec_ws.root, rel_path)
    local raw = exec_abs and workspace.read_file(exec_abs) or nil
    if raw then
      return { execution_lines = workspace.lines_from_text(raw) }
    end
    return { execution_file_missing = true }
  end

  return {}
end

local function build_prompt_comment_view(c, mapping)
  local copy = vim.tbl_extend("force", {}, c)
  copy.file = mapping.relative_path
  copy.range = comment_state.copy_range(mapping.range)
  copy.anchor = mapping.anchor
  copy.base_ref = mapping.base_ref
  if mapping.snapshot then
    copy.snapshot = vim.deepcopy(mapping.snapshot)
  end
  return copy
end

local function map_comments(comments, source_ws, exec_ws, ref_override)
  local mappings = {}
  local prompt_comments = {}
  for _, c in ipairs(comments) do
    local rel, path_err = comment_fanout.normalize_relative_path(c.file, source_ws.root)
    if not rel then
      return nil, nil, path_err
    end
    local map_opts = build_map_opts(c, rel, source_ws, exec_ws, ref_override)
    local mapping, map_err = comment_fanout.map_comment(c, source_ws, exec_ws, map_opts)
    if not mapping then
      return nil, nil, map_err
    end
    mappings[c.id] = mapping
    table.insert(prompt_comments, build_prompt_comment_view(c, mapping))
  end
  return mappings, prompt_comments, nil
end

local function resolve_pre_spawn_target(source_ws, ws_spec, exec_ws_id, isolation)
  local target_id = util.non_empty(ws_spec and ws_spec.ws_id) or util.non_empty(exec_ws_id)
  if target_id and target_id ~= source_ws.id then
    local exec_ws = workspace.get(target_id)
    if not exec_ws then
      return nil, nil, "unknown execution workspace: " .. tostring(target_id)
    end
    local _, rel_err = comment_fanout.resolve_workspaces(source_ws, exec_ws)
    if rel_err then
      return nil, nil, rel_err
    end
    return exec_ws, nil, nil
  end

  if isolation.effective_mode == comment_fanout.WORKSPACE_MODES.CURRENT then
    return source_ws, nil, nil
  end

  if isolation.effective_mode == comment_fanout.WORKSPACE_MODES.WORKTREE then
    local base_ref = util.non_empty(ws_spec and ws_spec.base_ref) or "HEAD"
    local resolved_sha = workspace.resolve_base_ref(source_ws.root, base_ref)
    if not resolved_sha then
      return nil, nil, "failed to resolve base_ref: " .. tostring(base_ref)
    end
    local virtual_exec = {
      id = "__pending_worktree__",
      root = source_ws.root,
      project_id = source_ws.project_id,
      base_ref = resolved_sha,
    }
    return virtual_exec, resolved_sha, nil
  end

  return source_ws, nil, nil
end

local function build_persisted_closure(mapping, run, child_thread_id, turn_ref)
  local ws_rel = mapping.workspaces
  local exec_origin = workspace.origin_of({
    project_id = ws_rel.project_id,
    root = ws_rel.execution_root,
  })
  return {
    execution_workspace_id = ws_rel.execution_workspace_id,
    execution_workspace_root = ws_rel.execution_root,
    execution_workspace_name = ws_rel.execution_name,
    execution_branch = ws_rel.execution_branch,
    execution_origin = exec_origin,
    execution_file = mapping.relative_path,
    execution_range = {
      start_line = mapping.range.start_line,
      end_line = mapping.range.end_line,
    },
    base_ref = mapping.base_ref,
    anchor = mapping.anchor,
    cross_workspace = ws_rel.cross_workspace == true,
    child_thread_id = util.non_empty(child_thread_id),
    run_id = run and util.non_empty(run.run_id) or nil,
    reply_turn_ref = util.non_empty(turn_ref),
  }
end

local function build_attachments(comments, rel_by_id)
  local out = {}
  for _, c in ipairs(comments) do
    table.insert(out, {
      kind = "comment",
      id = c.id,
      path = rel_by_id[c.id] or c.file,
      revision = c.doc_hash or c.base_ref,
    })
  end
  return out
end

local function derive_batch_goal(comments, rel_by_id)
  if #comments == 1 then
    local c = comments[1]
    local rel = rel_by_id[c.id] or c.file
    return string.format("Address comment %s in %s", c.id, rel)
  end
  local files = {}
  local seen = {}
  for _, c in ipairs(comments) do
    local rel = rel_by_id[c.id] or c.file
    if not seen[rel] then
      seen[rel] = true
      table.insert(files, rel)
    end
  end
  return string.format("Address %d comments (%s)", #comments, table.concat(files, ", "))
end

local function build_writeback_notice(source_ws, replied_ids, closures, tracked, partial)
  local id_list = table.concat(replied_ids, ", ")
  local source_label = (source_ws and source_ws.name) or tracked.ws_id
  local suffix = partial and " [partial: budget exhausted]" or ""

  local cross_closure = nil
  for _, cl in ipairs(closures) do
    if cl and cl.cross_workspace then
      cross_closure = cl
      break
    end
  end

  if cross_closure and cross_closure.notice then
    return string.format(
      "Subagent replied to %s in %s%s — %s (%s)",
      id_list,
      source_label,
      suffix,
      cross_closure.notice.summary,
      cross_closure.notice.hint
    ),
      vim.log.levels.WARN
  end

  local th_label = tracked.child_thread_title or tracked.child_thread_id or tracked.run_id
  return string.format(
    "Subagent replied to %s in %s%s (child thread: %s; press `t` to inspect)",
    id_list,
    source_label,
    suffix,
    tostring(th_label)
  ),
    vim.log.levels.INFO
end

local function handle_run_status(ev)
  local tracked = tracked_runs[ev.run_id]
  if not tracked or tracked.handled then
    return
  end
  if ev.status == "running" or ev.status == "budget_summarizing" then
    tracked.started = true
    if tracked.source_origin then
      for _, cid in ipairs(tracked.comment_ids) do
        comment_state.mark_processing(cid, tracked.source_origin)
      end
    end
    status_emitter.emit({
      type = "processing",
      run_id = ev.run_id,
      thread_id = tracked.child_thread_id,
      comment_ids = tracked.comment_ids,
    })
  end
end

local function handle_run_result(ev)
  local tracked = tracked_runs[ev.run_id]
  if not tracked or tracked.handled then
    return
  end
  tracked.handled = true
  tracked_runs[ev.run_id] = nil

  if tracked.source_origin then
    for _, cid in ipairs(tracked.comment_ids) do
      comment_state.clear_runtime_flags(cid, tracked.source_origin)
    end
  end

  if ev.status == "failed" or ev.status == "cancelled" then
    if ev.status == "cancelled" and not tracked.started and type(tracked.dispatches) == "table" then
      local rolled_ids = {}
      for _, d in ipairs(tracked.dispatches) do
        if comment_state.rollback_dispatch(d) then
          table.insert(rolled_ids, d.id)
        end
      end
      status_emitter.emit({
        type = "rolled_back",
        run_id = ev.run_id,
        thread_id = tracked.child_thread_id,
        comment_ids = rolled_ids,
      })
    else
      local reason = ev.status == "cancelled" and "aborted" or "error"
      if tracked.source_origin then
        for _, cid in ipairs(tracked.comment_ids) do
          comment_state.set_reply_notice(
            cid,
            comment_delivery.build_reply_notice(
              reason,
              cid,
              tracked.child_thread_id,
              ev.run_id,
              { subagent = true }
            ),
            tracked.source_origin
          )
        end
      end
      status_emitter.emit({
        type = "cleared",
        run_id = ev.run_id,
        thread_id = tracked.child_thread_id,
        comment_ids = tracked.comment_ids,
      })
    end
    if tracked.notify ~= false then
      util.notify(
        string.format(
          "Subagent run %s ended (%s) for %s",
          tostring(ev.run_id),
          tostring(ev.status),
          table.concat(tracked.comment_ids, ", ")
        ),
        vim.log.levels.WARN
      )
    end
    return
  end

  local source_ws = tracked.source_origin
      and workspace.resolve_origin(tracked.source_origin, { allow_archived = true })
    or nil
  if not source_ws or workspace.is_read_only(source_ws) then
    status_emitter.emit({
      type = "cleared",
      run_id = ev.run_id,
      thread_id = tracked.child_thread_id,
      comment_ids = tracked.comment_ids,
    })
    if tracked.notify ~= false then
      local reason = source_ws and "source workspace is read-only" or "source workspace is not open"
      util.notify(
        string.format(
          "Skipped subagent reply write-back for %s: %s",
          table.concat(tracked.comment_ids, ", "),
          reason
        ),
        vim.log.levels.WARN
      )
    end
    return
  end

  local eligible = {}
  for _, cid in ipairs(tracked.comment_ids) do
    local c = comment_state.get_by_origin(tracked.source_origin, cid)
    if c and c.persisted ~= "dismissed" and c.confirmation ~= "resolved" then
      table.insert(eligible, cid)
    end
  end

  if #eligible == 0 then
    status_emitter.emit({
      type = "cleared",
      run_id = ev.run_id,
      thread_id = tracked.child_thread_id,
      comment_ids = tracked.comment_ids,
    })
    return
  end

  local parsed, _, meta = comment_protocol.parse_comment_replies(ev.summary or "", eligible, {
    thread_label = tracked.child_thread_title,
    thread_id = tracked.child_thread_id,
  })
  local run = subagents.get(ev.run_id)
  local exec_ws = tracked.execution_origin
      and workspace.resolve_origin(tracked.execution_origin, { allow_archived = true })
    or nil
  local exec_ws_id = (exec_ws and exec_ws.id)
    or (run and run.execution_workspace_id)
    or tracked.execution_workspace_id
  local exec_available = is_exec_workspace_available(exec_ws)
  local turn_ref = tostring(tracked.child_thread_id or ev.run_id) .. ":" .. tostring(ev.run_id)
  local now = os.time()

  local replied_ids = {}
  local unverified_ids = {}
  local closures = {}
  local any_cross = false

  for _, cid in ipairs(eligible) do
    local c = comment_state.get_by_origin(tracked.source_origin, cid)
    local reply_text = parsed[cid]
    if c and type(reply_text) == "string" and reply_text ~= "" then
      local pre_mapping = tracked.mappings and tracked.mappings[cid] or nil
      local mapping = nil
      if exec_ws then
        local rel = comment_fanout.normalize_relative_path(c.file, source_ws.root)
        if rel then
          local map_opts = build_map_opts(c, rel, source_ws, exec_ws, nil)
          mapping = comment_fanout.map_comment(c, source_ws, exec_ws, map_opts)
        end
      end
      if mapping and mapping.anchor == "outdated" then
        local preserved_range = (pre_mapping and pre_mapping.range)
          or (type(c.review_closure) == "table" and c.review_closure.execution_range)
        if type(preserved_range) == "table" then
          mapping = vim.tbl_extend("force", {}, mapping, {
            range = comment_state.copy_range(preserved_range),
          })
        end
      end
      mapping = mapping or pre_mapping
      if not mapping then
        mapping = comment_fanout.map_comment(c, source_ws, source_ws)
      end

      local persisted_closure = mapping
          and build_persisted_closure(
            mapping,
            run or { run_id = ev.run_id },
            tracked.child_thread_id,
            turn_ref
          )
        or nil
      local live_closure = mapping
          and comment_fanout.build_review_closure(mapping, {
            child_thread_id = tracked.child_thread_id,
            run_id = ev.run_id,
            reply_turn_ref = turn_ref,
            execution_line = mapping.range.start_line,
            execution_end_line = mapping.range.end_line,
            execution_available = exec_available,
          })
        or nil

      if live_closure then
        table.insert(closures, live_closure)
        if live_closure.cross_workspace then
          any_cross = true
        end
      end

      local updated = comment_state.record_agent_reply(cid, {
        text = reply_text,
        turn_ref = turn_ref,
        ts = now,
        run_id = ev.run_id,
        child_thread_id = tracked.child_thread_id,
        execution_workspace_id = persisted_closure and persisted_closure.execution_workspace_id
          or exec_ws_id,
        execution_workspace_root = persisted_closure and persisted_closure.execution_workspace_root
          or (exec_ws and exec_ws.root or nil),
        execution_origin = persisted_closure and persisted_closure.execution_origin
          or tracked.execution_origin,
        review_closure = persisted_closure,
      }, tracked.source_origin)
      if updated then
        table.insert(replied_ids, cid)
      end
    elseif c then
      local reason = meta.duplicate_ids[cid] and "duplicate_tag" or "partial_reply"
      comment_state.set_reply_notice(
        cid,
        comment_delivery.build_reply_notice(
          reason,
          cid,
          tracked.child_thread_id,
          ev.run_id,
          { subagent = true, ts = now }
        ),
        tracked.source_origin
      )
      table.insert(unverified_ids, cid)
    end
  end

  comment_delivery.emit_reply_status(status_emitter, {
    run_id = ev.run_id,
    thread_id = tracked.child_thread_id,
    replied_ids = replied_ids,
    unverified_ids = unverified_ids,
    cleared_ids = tracked.comment_ids,
    cross_workspace = any_cross,
  })

  if tracked.notify ~= false and #replied_ids > 0 then
    local msg, level = build_writeback_notice(source_ws, replied_ids, closures, tracked, ev.partial)
    util.notify(msg, level)
  end
end

local function handle_subagent_event(ev)
  if type(ev) ~= "table" or not ev.run_id then
    return
  end
  if ev.type == "run_status" then
    handle_run_status(ev)
  elseif ev.type == "run_result" then
    handle_run_result(ev)
  end
end

function M.enable()
  listener_disposables.dispose()
  listener_disposables.add({
    subagents.on_event(handle_subagent_event),
  })
  enabled = true
end

local function register_spawned_unit(source_ws, comments, run, child_thread, notify)
  local exec_ws = workspace.get(run.execution_workspace_id) or source_ws
  local source_origin = workspace.origin_of(source_ws)
  local execution_origin = workspace.origin_of(exec_ws)
  local target_origin = workspace.origin_of(child_thread and child_thread.ws_id or exec_ws)
  local mappings = map_comments(comments, source_ws, exec_ws, nil) or {}
  local ids, dispatches = comment_origin.build_dispatch_records(comments, {
    source_ws = source_ws,
  })

  local cur_run = subagents.get(run.run_id) or run
  local initial_rt = nil
  if not TERMINAL_RUN_STATUSES[cur_run.status] then
    initial_rt = cur_run.status == "queued" and "queued" or "processing"
  end

  for _, c in ipairs(comments) do
    comment_state.mark_sent(c.id, {
      ws_id = source_ws.id,
      source_origin = source_origin,
      target_thread_id = child_thread and child_thread.id or nil,
      target_label = child_thread and child_thread.title or nil,
      target_origin = target_origin,
      await_reply = true,
      review_closure = false,
      runtime_status = initial_rt,
    }, source_origin or source_ws.id)
  end

  tracked_runs[run.run_id] = {
    run_id = run.run_id,
    ws_id = source_ws.id,
    source_origin = source_origin,
    execution_workspace_id = run.execution_workspace_id,
    execution_origin = execution_origin,
    child_thread_id = child_thread and child_thread.id or nil,
    child_thread_title = child_thread and child_thread.title or nil,
    comment_ids = ids,
    dispatches = dispatches,
    mappings = mappings,
    started = cur_run.status ~= "queued",
    handled = false,
    notify = notify ~= false,
  }

  if TERMINAL_RUN_STATUSES[cur_run.status] then
    handle_run_result({
      type = "run_result",
      run_id = cur_run.run_id,
      parent_thread_id = cur_run.parent_thread_id,
      status = cur_run.status,
      summary = cur_run.result and cur_run.result.summary or nil,
      evidence = cur_run.result and cur_run.result.evidence or {},
      dedupe_key = cur_run.dedupe_key,
      partial = cur_run.partial,
    })
  elseif cur_run.status == "queued" then
    status_emitter.emit({
      type = "queued",
      run_id = run.run_id,
      thread_id = child_thread and child_thread.id or nil,
      comment_ids = ids,
    })
  else
    status_emitter.emit({
      type = "processing",
      run_id = run.run_id,
      thread_id = child_thread and child_thread.id or nil,
      comment_ids = ids,
    })
  end

  return mappings
end

local function normalize_workspace_opts(source_ws, opts)
  if type(opts.workspace) == "table" then
    return vim.deepcopy(opts.workspace)
  end
  if type(opts.workspace) == "string" then
    return { mode = opts.workspace }
  end
  local exec_id = util.non_empty(opts.execution_workspace_id)
  if exec_id then
    if exec_id == source_ws.id then
      return { mode = comment_fanout.WORKSPACE_MODES.CURRENT, ws_id = source_ws.id }
    end
    return {
      mode = comment_fanout.WORKSPACE_MODES.WORKTREE,
      ws_id = exec_id,
      base_ref = util.non_empty(opts.base_ref),
    }
  end
  return {
    mode = comment_fanout.WORKSPACE_MODES.WORKTREE,
    base_ref = util.non_empty(opts.base_ref),
  }
end

local function collect_spawn_opts(opts)
  local spawn_opts =
    vim.tbl_extend("force", {}, type(opts.spawn_opts) == "table" and opts.spawn_opts or {})
  local passthrough = {
    "worktree_base",
    "silent",
    "timeout_ms",
    "budget",
    "provider",
    "command",
    "extensions",
    "tools",
    "exclude_tools",
  }
  for _, key in ipairs(passthrough) do
    if opts[key] ~= nil and spawn_opts[key] == nil then
      spawn_opts[key] = opts[key]
    end
  end
  return spawn_opts
end

---@class PideCommentSubagentOpts
---@field mode? "combined"|"fanout"
---@field interactive? boolean
---@field open_form? boolean
---@field notify? boolean
---@field parent_thread_id? string
---@field goal? string
---@field completion? string
---@field role? "worker"|"reviewer"
---@field instructions? string
---@field context_mode? "fresh"|"fork"|"compact"
---@field fork_entry_id? string
---@field workspace? table|string
---@field execution_workspace_id? string
---@field base_ref? string
---@field tools? string[]
---@field skills? string[]
---@field model? string
---@field thinking? string
---@field foreground? boolean
---@field file_states? table
---@field spawn_opts? table
---@field worktree_base? string
---@field silent? boolean
---@field timeout_ms? integer
---@field budget? table
---@field provider? string
---@field command? string|string[]
---@field on_spawn? fun(res: table)
---@field on_cancel? fun()

---@param ws_id? string
---@param comment_ids? string[]
---@param opts? PideCommentSubagentOpts
---@return table|nil, string|nil
function M.dispatch_subagent(ws_id, comment_ids, opts)
  opts = opts or {}
  if not enabled then
    M.enable()
  end

  local should_notify = opts.notify ~= false
  local function warn(msg)
    if should_notify then
      util.notify(msg, vim.log.levels.WARN)
    end
  end

  local mode = opts.mode or "combined"
  if not VALID_MODES[mode] then
    warn("Invalid subagent dispatch mode: " .. tostring(mode))
    return nil, "invalid_dispatch_mode"
  end

  local source_ws, ws_err = resolve_workspace(ws_id)
  if not source_ws then
    if ws_err == "read_only" then
      warn("Workspace is read-only")
    else
      warn(ws_err == "no active workspace" and "No active workspace" or tostring(ws_err))
    end
    return nil, ws_err
  end

  local sendable, batch_err = collect_sendable_comments(source_ws, comment_ids)
  if not sendable then
    warn("No sendable comments selected")
    return nil, batch_err
  end

  local file_states, rel_by_id, state_err =
    inspect_file_states(source_ws, sendable, opts.file_states)
  if not file_states then
    warn("Failed to inspect workspace files: " .. tostring(state_err))
    return nil, state_err
  end

  local file_state_by_id = {}
  for _, st in ipairs(file_states) do
    file_state_by_id[st.comment_id] = st
  end

  local ws_spec = normalize_workspace_opts(source_ws, opts)
  local requested_mode = util.non_empty(ws_spec.mode) or comment_fanout.WORKSPACE_MODES.WORKTREE

  local initial_isolation, iso_err =
    comment_fanout.evaluate_isolation_policy(file_states, { requested_mode = requested_mode })
  if not initial_isolation then
    warn("Invalid workspace isolation mode: " .. tostring(iso_err))
    return nil, iso_err
  end

  local pre_target, pre_ref, pre_err =
    resolve_pre_spawn_target(source_ws, ws_spec, opts.execution_workspace_id, initial_isolation)
  if not pre_target then
    warn("Cross-workspace validation failed: " .. tostring(pre_err))
    return nil, pre_err
  end

  local initial_mappings, initial_prompt_comments, map_err =
    map_comments(sendable, source_ws, pre_target, pre_ref)
  if not initial_mappings then
    warn("Comment mapping failed: " .. tostring(map_err))
    return nil, map_err
  end

  local all_ids = {}
  for _, c in ipairs(sendable) do
    table.insert(all_ids, c.id)
  end

  local default_goal = util.non_empty(opts.goal) or derive_batch_goal(sendable, rel_by_id)
  local default_completion = util.non_empty(opts.completion)
    or "Address every listed comment and reply using one [C-<id>] section per comment."

  local prefill_task = {
    goal = default_goal,
    completion = default_completion,
    role = opts.role or "worker",
    instructions = opts.instructions,
    context_mode = opts.context_mode or "fresh",
    fork_entry_id = opts.fork_entry_id,
    source_thread_id = opts.parent_thread_id,
    comment_ids = all_ids,
    comment_block = comment_protocol.format_batch_prompt(initial_prompt_comments, nil),
    attachments = build_attachments(sendable, rel_by_id),
    workspace = ws_spec,
    isolation_policy = initial_isolation,
    tools = opts.tools,
    skills = opts.skills,
    model = opts.model,
    thinking = opts.thinking,
    foreground = opts.foreground == true,
  }

  local spawn_opts = collect_spawn_opts(opts)

  local function prepare_combined(pkg, submit_ctx)
    local req_mode = (type(pkg.workspace) == "table" and pkg.workspace.mode)
      or comment_fanout.WORKSPACE_MODES.WORKTREE
    local decision, dec_err =
      comment_fanout.evaluate_isolation_policy(file_states, { requested_mode = req_mode })
    if not decision then
      return nil, nil, dec_err
    end

    local target_ws, ref_override, target_err = resolve_pre_spawn_target(
      source_ws,
      pkg.workspace,
      submit_ctx.execution_workspace_id,
      decision
    )
    if not target_ws then
      return nil, nil, target_err
    end

    local mappings, prompt_comments, m_err =
      map_comments(sendable, source_ws, target_ws, ref_override)
    if not mappings then
      return nil, nil, m_err
    end

    local is_explicit_distinct_exec = req_mode ~= comment_fanout.WORKSPACE_MODES.CURRENT
      and target_ws.id ~= source_ws.id
      and target_ws.id ~= "__pending_worktree__"

    local prepared = vim.deepcopy(pkg)
    prepared.comment_ids = vim.deepcopy(all_ids)
    prepared.comment_block = comment_protocol.format_batch_prompt(prompt_comments, nil)
    prepared.attachments = build_attachments(sendable, rel_by_id)
    if is_explicit_distinct_exec then
      -- Explicit execution workspace B never silently downgrades to A; let workspace_select
      -- evaluate required comment attachments against B and return a structured conflict if needed.
      prepared.isolation_policy = nil
    else
      prepared.isolation_policy = decision
    end
    if not util.non_empty(prepared.dedupe_key) then
      prepared.dedupe_key =
        comment_protocol.build_dedupe_key("subagent:combined:" .. source_ws.id, sendable)
    end
    local validated, val_err = ui.build_task_package(prepared)
    if not validated then
      return nil, nil, val_err
    end

    local extra_spawn_opts = nil
    if is_explicit_distinct_exec and type(opts.file_states) == "table" then
      local dirty_files, untracked_files, uncommitted_files = {}, {}, {}
      for _, st in ipairs(file_states) do
        if st.dirty_buffer then
          table.insert(dirty_files, st.file)
        elseif st.untracked then
          table.insert(untracked_files, st.file)
        elseif st.uncommitted then
          table.insert(uncommitted_files, st.file)
        end
      end
      if #dirty_files > 0 or #untracked_files > 0 or #uncommitted_files > 0 then
        extra_spawn_opts = {
          dirty_files = #dirty_files > 0 and dirty_files or nil,
          untracked_files = #untracked_files > 0 and untracked_files or nil,
          uncommitted_files = #uncommitted_files > 0 and uncommitted_files or nil,
        }
      end
    end

    return validated,
      {
        comments = sendable,
        mappings = mappings,
        isolation = decision,
        spawn_opts = extra_spawn_opts,
      },
      nil
  end

  local function build_fanout(shared_pkg, _)
    local req_mode = (type(shared_pkg.workspace) == "table" and shared_pkg.workspace.mode)
      or comment_fanout.WORKSPACE_MODES.WORKTREE
    local packages = {}
    local item_metas = {}

    for _, c in ipairs(sendable) do
      local st = file_state_by_id[c.id]
      local decision, dec_err = comment_fanout.evaluate_isolation_policy(
        { st },
        { requested_mode = req_mode }
      )
      if not decision then
        return nil, nil, dec_err
      end

      -- In fan-out worktree mode each run gets its own fresh Managed worktree from HEAD/base_ref.
      local item_ws_spec = vim.deepcopy(shared_pkg.workspace or { mode = req_mode })
      if req_mode == comment_fanout.WORKSPACE_MODES.WORKTREE then
        item_ws_spec.ws_id = nil
      end

      local target_ws, ref_override, target_err =
        resolve_pre_spawn_target(source_ws, item_ws_spec, nil, decision)
      if not target_ws then
        return nil, nil, target_err
      end

      local mappings, prompt_comments, m_err =
        map_comments({ c }, source_ws, target_ws, ref_override)
      if not mappings then
        return nil, nil, m_err
      end

      local rel = rel_by_id[c.id] or c.file
      local item_input = vim.deepcopy(shared_pkg)
      item_input.goal = string.format("%s [%s %s]", shared_pkg.goal, c.id, rel)
      item_input.comment_ids = { c.id }
      item_input.comment_block = comment_protocol.format_batch_prompt(prompt_comments, nil)
      item_input.attachments = build_attachments({ c }, rel_by_id)
      item_input.workspace = item_ws_spec
      item_input.isolation_policy = decision
      item_input.dedupe_key =
        comment_protocol.build_dedupe_key("subagent:fanout:" .. source_ws.id .. ":" .. c.id, { c })

      local item_pkg, pkg_err = ui.build_task_package(item_input)
      if not item_pkg then
        return nil, nil, pkg_err
      end

      table.insert(packages, item_pkg)
      table.insert(item_metas, {
        title = string.format("Subagent [%s]: %s", c.id, rel),
        comment = c,
        comments = { c },
        mappings = mappings,
        isolation = decision,
      })
    end

    return packages, item_metas, nil
  end

  local form, form_err = ui.open_subagent_create({
    task = prefill_task,
    dispatch_mode = mode,
    prepare_combined = prepare_combined,
    build_fanout = build_fanout,
    parent_thread_id = opts.parent_thread_id,
    source_workspace_id = source_ws.id,
    execution_workspace_id = opts.execution_workspace_id,
    spawn_opts = spawn_opts,
    on_spawn = function(res)
      if res.mode == "fanout" then
        local all_mappings = {}
        local isolations = {}
        for _, item in ipairs(res.items or {}) do
          local item_comments = (item.meta and item.meta.comments) or {}
          local post_mappings =
            register_spawned_unit(source_ws, item_comments, item.run, item.thread, should_notify)
          item.mappings = post_mappings
          item.isolation = item.meta and item.meta.isolation or nil
          for cid, m in pairs(post_mappings) do
            all_mappings[cid] = m
          end
          if item.meta and item.meta.comment then
            isolations[item.meta.comment.id] = item.meta.isolation
          end
        end
        res.comment_ids = vim.deepcopy(all_ids)
        res.mappings = all_mappings
        res.isolation = isolations
      else
        local post_mappings =
          register_spawned_unit(source_ws, sendable, res.run, res.thread, should_notify)
        res.comment_ids = vim.deepcopy(all_ids)
        res.mappings = post_mappings
        res.isolation = res.meta and res.meta.isolation or initial_isolation
      end
      if type(opts.on_spawn) == "function" then
        opts.on_spawn(res)
      end
    end,
    on_cancel = opts.on_cancel,
  })
  if not form then
    return nil, form_err
  end

  if opts.interactive == true or opts.open_form == true then
    return form, nil
  end

  local res, submit_err = form.submit({ interactive = false })
  if not res then
    if form.is_open() then
      form.close({ restore_focus = true })
    end
    return nil, submit_err
  end
  return res, nil
end

---@param ws_id string|nil
---@param comment_id string
---@return PideFanoutReviewClosure|nil, string|nil
function M.get_review_closure(ws_id, comment_id)
  local c = comment_state.get(comment_id, ws_id)
  if not c then
    return nil, "unknown comment: " .. tostring(comment_id)
  end
  local rc = c.review_closure
  if type(rc) ~= "table" then
    return nil, "no review closure"
  end

  local source_ws = c.source_origin
      and workspace.resolve_origin(c.source_origin, { allow_archived = true })
    or workspace.get(c.workspace_id)
  if not source_ws then
    return nil, "unknown source workspace"
  end

  local exec_ws = nil
  if not rc.execution_origin_unverified and rc.execution_origin ~= nil then
    exec_ws = workspace.resolve_origin(rc.execution_origin, { allow_archived = true })
  end
  local exec_available = is_exec_workspace_available(exec_ws)
  local exec_spec = exec_ws
    or {
      id = rc.execution_workspace_id,
      root = rc.execution_workspace_root or source_ws.root,
      name = rc.execution_workspace_name,
      branch = rc.execution_branch,
      project_id = source_ws.project_id,
      base_ref = rc.base_ref,
    }

  local map_opts = {}
  if exec_available and exec_ws and exec_ws.id ~= source_ws.id then
    local rel = comment_fanout.normalize_relative_path(c.file, source_ws.root)
    if rel then
      map_opts = build_map_opts(c, rel, source_ws, exec_ws, nil)
    end
  end

  local mapping, map_err = comment_fanout.map_comment(c, source_ws, exec_spec, map_opts)
  if not mapping then
    return nil, map_err
  end

  local exec_line = rc.execution_range and rc.execution_range.start_line or mapping.range.start_line
  local exec_end = rc.execution_range and rc.execution_range.end_line or mapping.range.end_line
  if
    exec_available
    and exec_ws
    and exec_ws.id ~= source_ws.id
    and mapping.anchor_strategy == "relocated"
    and mapping.anchor ~= "outdated"
  then
    exec_line = mapping.range.start_line
    exec_end = mapping.range.end_line
  end

  return comment_fanout.build_review_closure(mapping, {
    child_thread_id = rc.child_thread_id,
    run_id = rc.run_id,
    reply_turn_ref = rc.reply_turn_ref,
    execution_line = exec_line,
    execution_end_line = exec_end,
    execution_available = exec_available,
  })
end

---@param ws_id string|nil
---@param comment_id string
---@return table|nil, string|nil
function M.jump_to_subagent_thread(ws_id, comment_id)
  local c = comment_state.get(comment_id, ws_id)
  if not c then
    return nil, "unknown comment: " .. tostring(comment_id)
  end

  local child_thread_id = (
    type(c.review_closure) == "table" and util.non_empty(c.review_closure.child_thread_id)
  ) or util.non_empty(c.target_thread_id)
  if not child_thread_id then
    util.notify("Comment has no linked subagent thread", vim.log.levels.INFO)
    return nil, "no linked subagent thread"
  end

  local th = thread.get(child_thread_id)
  if not th then
    util.notify(
      "Subagent thread no longer exists: " .. tostring(child_thread_id),
      vim.log.levels.WARN
    )
    return nil, "unknown thread: " .. tostring(child_thread_id)
  end

  local _, open_err = ui.open_thread(child_thread_id)
  if open_err then
    util.notify("Failed to open subagent thread: " .. tostring(open_err), vim.log.levels.WARN)
    return nil, open_err
  end

  return {
    thread_id = child_thread_id,
    workspace_id = th.ws_id,
    run_id = type(c.review_closure) == "table" and c.review_closure.run_id or nil,
  },
    nil
end

---@param ws_id string|nil
---@param comment_id string
---@return table|nil, string|nil
function M.jump_to_execution_worktree(ws_id, comment_id)
  local c = comment_state.get(comment_id, ws_id)
  if not c then
    return nil, "unknown comment: " .. tostring(comment_id)
  end

  local source_ws = workspace.get(c.workspace_id)
  if not source_ws then
    return nil, "unknown source workspace"
  end

  local closure = M.get_review_closure(c.workspace_id, c.id)
  if closure and closure.cross_workspace then
    if closure.notice then
      util.notify(closure.notice.summary .. " — " .. closure.notice.hint, vim.log.levels.WARN)
    end

    if closure.primary_jump == "execution_file" and closure.jump_targets.execution_file then
      local target = closure.jump_targets.execution_file
      local switched, sw_err = workspace.switch(target.workspace_id)
      if not switched then
        util.notify(
          "Failed to switch to execution worktree: " .. tostring(sw_err),
          vim.log.levels.WARN
        )
        return nil, sw_err
      end
      local opened, open_err = workspace.open_file_safely(target.abs_path, target.line)
      if not opened then
        util.notify("Failed to open execution file: " .. tostring(open_err), vim.log.levels.WARN)
        return nil, open_err
      end
      return {
        target = "execution_file",
        fallback = false,
        workspace_id = target.workspace_id,
        file = target.file,
        abs_path = target.abs_path,
        line = target.line,
        end_line = target.end_line,
        win = opened.win,
        buf = opened.buf,
        closure = closure,
      },
        nil
    end

    local src = closure.jump_targets.source_file
    local cur_ws = workspace.current()
    if not cur_ws or cur_ws.id ~= src.workspace_id then
      workspace.switch(src.workspace_id)
    end
    local opened, open_err = workspace.open_file_safely(src.abs_path, src.line)
    if not opened then
      util.notify("Failed to open source file: " .. tostring(open_err), vim.log.levels.WARN)
      return nil, open_err
    end
    return {
      target = "source_file",
      fallback = true,
      workspace_id = src.workspace_id,
      file = src.file,
      abs_path = src.abs_path,
      line = src.line,
      end_line = src.end_line,
      win = opened.win,
      buf = opened.buf,
      closure = closure,
    },
      nil
  end

  local cur_ws = workspace.current()
  if not cur_ws or cur_ws.id ~= source_ws.id then
    workspace.switch(source_ws.id)
  end
  local abs_path = util.resolve_path(source_ws.root, c.file)
  if not abs_path then
    util.notify("Failed to resolve source file: " .. tostring(c.file), vim.log.levels.WARN)
    return nil, "invalid_path"
  end
  local opened, open_err = workspace.open_file_safely(abs_path, c.range.start_line)
  if not opened then
    util.notify("Failed to open source file: " .. tostring(open_err), vim.log.levels.WARN)
    return nil, open_err
  end
  return {
    target = "source_file",
    fallback = false,
    workspace_id = source_ws.id,
    file = c.file,
    abs_path = abs_path,
    line = c.range.start_line,
    end_line = c.range.end_line,
    win = opened.win,
    buf = opened.buf,
    closure = closure,
  },
    nil
end

function M.reset()
  listener_disposables.dispose()
  enabled = false
  tracked_runs = {}
  status_emitter.clear()
end

return M
