--- Reversible workspace settled state evaluation, manual park, reactivation, and activity touch.
local lifecycle = require("pide.workspace.lifecycle")
local util = require("pide.util")

local M = {}

local uv = vim.uv

local VALID_REASONS = {
  manual = true,
  pr_merged = true,
  pr_closed = true,
}

local TERMINAL_PR_STATES = {
  MERGED = "pr_merged",
  CLOSED = "pr_closed",
}

local SETTLED_META_FIELDS = {
  "settled",
  "settled_at",
  "settled_reason",
  "settled_pr_key",
}

---@param a string|nil
---@param b string|nil
---@return boolean
local function ci_eq(a, b)
  if type(a) ~= "string" or type(b) ~= "string" then
    return false
  end
  return a:lower() == b:lower()
end

---@param a any
---@param b any
---@return boolean
local function same_path(a, b)
  if type(a) ~= "string" or type(b) ~= "string" or a == "" or b == "" then
    return false
  end
  return util.path_eq(util.normalize_path(a), util.normalize_path(b))
end

---@param raw any
---@return string|nil
local function normalize_sha(raw)
  local s = util.non_empty(type(raw) == "string" and vim.trim(raw) or nil)
  if not s or not s:match("^[0-9a-fA-F]+$") or #s < 7 then
    return nil
  end
  return s:lower()
end

---@class PideSettledMeta
---@field settled boolean
---@field settled_at integer|nil
---@field settled_reason string|nil
---@field settled_pr_key string|nil

---@param meta table|nil
---@param kind string
---@return PideSettledMeta
function M.extract_meta(meta, kind)
  if kind ~= "managed" or type(meta) ~= "table" then
    return {
      settled = false,
      settled_at = nil,
      settled_reason = nil,
      settled_pr_key = nil,
    }
  end
  local pr_key =
    util.non_empty(type(meta.settled_pr_key) == "string" and meta.settled_pr_key or nil)
  if meta.settled ~= true then
    return {
      settled = false,
      settled_at = nil,
      settled_reason = nil,
      settled_pr_key = pr_key,
    }
  end
  local reason = VALID_REASONS[meta.settled_reason] and meta.settled_reason or nil
  local settled_at = type(meta.settled_at) == "number" and meta.settled_at or nil
  return {
    settled = true,
    settled_at = settled_at,
    settled_reason = reason,
    settled_pr_key = pr_key,
  }
end

---@param pr table|nil
---@param repo string|nil
---@return string|nil
function M.build_pr_key(pr, repo)
  if type(pr) ~= "table" or not TERMINAL_PR_STATES[pr.state] then
    return nil
  end
  local num = pr.number
  if type(num) ~= "number" or num <= 0 or math.floor(num) ~= num then
    return nil
  end
  local pr_repo = util.non_empty(repo) or util.non_empty(pr.base_repo) or util.non_empty(pr.repo)
  if not pr_repo then
    return nil
  end
  local head_sha = normalize_sha(pr.head_sha)
  if not head_sha then
    return nil
  end
  local terminal_at
  if pr.state == "MERGED" then
    terminal_at = util.non_empty(pr.merged_at) or util.non_empty(pr.closed_at) or ""
  else
    terminal_at = util.non_empty(pr.closed_at) or ""
  end
  return string.format("%s|%d|%s|%s|%s", pr_repo:lower(), num, pr.state, head_sha, terminal_at)
end

---@param ws table
---@param explicit_remote? string
---@return table|nil, string|nil
local function read_live_git_identity(ws, explicit_remote)
  local repo_out, repo_err =
    util.run_git(ws.root, { "rev-parse", "--show-toplevel", "--git-common-dir" })
  if not repo_out then
    return nil, repo_err or "git rev-parse failed"
  end
  local repo_lines = vim.split(vim.trim(repo_out), "\n", { plain = true })
  if #repo_lines < 2 then
    return nil, "unexpected git rev-parse output"
  end
  local root = util.normalize_path(repo_lines[1])
  local project_id = util.resolve_path(ws.root, repo_lines[2])

  local head_out, head_err = util.run_git(root, { "rev-parse", "HEAD", "--abbrev-ref", "HEAD" })
  if not head_out then
    return nil, head_err or "git HEAD rev-parse failed"
  end
  local head_lines = vim.split(vim.trim(head_out), "\n", { plain = true })
  local head_sha = normalize_sha(head_lines[1])
  local branch = util.non_empty(head_lines[2] and vim.trim(head_lines[2]) or nil)
  if not branch or not head_sha then
    return nil, "unable to resolve live branch or HEAD sha"
  end

  local remote, remote_url = util.read_git_remote(root, branch, explicit_remote)
  return {
    root = root,
    project_id = project_id,
    branch = branch,
    head_sha = head_sha,
    remote = remote,
    remote_url = remote_url,
    repo = util.parse_repo_slug(remote_url),
  },
    nil
end

---@param ws table
---@return boolean
local function has_unsaved_buffers(ws)
  local tab_wins = {}
  if ws.tabpage and vim.api.nvim_tabpage_is_valid(ws.tabpage) then
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(ws.tabpage)) do
      tab_wins[vim.api.nvim_win_get_buf(win)] = true
    end
  end

  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if
      vim.api.nvim_buf_is_valid(buf)
      and vim.api.nvim_buf_is_loaded(buf)
      and vim.bo[buf].modified
      and vim.bo[buf].buftype == ""
    then
      local name = vim.api.nvim_buf_get_name(buf)
      if name ~= "" then
        if util.is_path_within(name, ws.root) then
          return true
        end
      elseif tab_wins[buf] then
        return true
      end
    end
  end
  return false
end

---@param ws table
---@param providers table
---@return "idle"|"busy"|"unknown"
local function inspect_activity(ws, providers)
  if type(providers) ~= "table" or type(providers.active_tasks) ~= "function" then
    return "unknown"
  end
  local ok, res = pcall(providers.active_tasks, ws.id)
  if not ok or type(res) ~= "table" then
    return "unknown"
  end
  if
    res.query_failed == true
    or res.thread_state == "load_failed"
    or res.thread_state == "unloaded"
  then
    return "unknown"
  end
  local threads = type(res.threads) == "table" and res.threads or {}
  local deliveries = type(res.deliveries) == "table" and res.deliveries or {}
  local subagents = type(res.subagents) == "table" and res.subagents or {}
  local background = type(res.background) == "table" and res.background or {}
  if #threads > 0 or #deliveries > 0 or #subagents > 0 or #background > 0 then
    return "busy"
  end
  return "idle"
end

---@param ws table
---@param pr_state table|nil
---@return string|nil
local function extract_matching_terminal_pr_key(ws, pr_state)
  if type(pr_state) ~= "table" then
    return nil
  end
  if pr_state.status ~= "ready" or pr_state.stale == true or pr_state.error ~= nil then
    return nil
  end
  local target = type(pr_state.target) == "table" and pr_state.target or nil
  if not target then
    return nil
  end
  if target.ws_id ~= nil and target.ws_id ~= ws.id then
    return nil
  end
  if target.root ~= nil and not same_path(target.root, ws.root) then
    return nil
  end
  if target.project_id ~= nil and ws.project_id ~= nil then
    if not same_path(target.project_id, ws.project_id) then
      return nil
    end
  end
  local pr = type(pr_state.pr) == "table" and pr_state.pr or nil
  if not pr or not TERMINAL_PR_STATES[pr.state] then
    return nil
  end
  local pr_repo = util.non_empty(pr.base_repo)
    or util.non_empty(pr.repo)
    or util.non_empty(target.repo)
  return M.build_pr_key(pr, pr_repo)
end

---@param ws table
---@param emit fun(ev: table)
---@return table|nil, string|nil
function M.park(ws, emit)
  if type(ws) ~= "table" then
    return nil, "invalid workspace"
  end
  if ws.archived then
    return nil, "workspace is archived: " .. tostring(ws.id)
  end
  if lifecycle.is_read_only(ws) then
    return nil, "read_only"
  end
  if ws.kind == "default" then
    return nil, "default workspace cannot be parked"
  end
  if ws.kind == "external" then
    return nil, "external workspace cannot be parked"
  end
  if ws.kind ~= "managed" then
    return nil, "workspace kind cannot be parked: " .. tostring(ws.kind)
  end
  if ws.settled then
    return ws, nil
  end

  local prev_settled = ws.settled
  local prev_at = ws.settled_at
  local prev_reason = ws.settled_reason

  ws.settled = true
  ws.settled_at = os.time()
  ws.settled_reason = "manual"

  local ok, write_err = lifecycle.persist_meta(ws, { "settled", "settled_at", "settled_reason" })
  if not ok then
    ws.settled = prev_settled
    ws.settled_at = prev_at
    ws.settled_reason = prev_reason
    return nil, write_err
  end

  emit({
    type = "workspace_settled",
    ws_id = ws.id,
    reason = "manual",
    settled_at = ws.settled_at,
  })
  return ws, nil
end

---@param ws table
---@param providers table|nil
---@param emit fun(ev: table)
---@param opts? { source?: string }
---@return table|nil, string|nil
function M.reactivate(ws, providers, emit, opts)
  opts = type(opts) == "table" and opts or {}
  if type(ws) ~= "table" then
    return nil, "invalid workspace"
  end
  if ws.archived then
    return nil, "workspace is archived: " .. tostring(ws.id)
  end
  if lifecycle.is_read_only(ws) then
    return nil, "read_only"
  end
  if not ws.settled then
    return ws, nil
  end

  local prev_settled = ws.settled
  local prev_at = ws.settled_at
  local prev_reason = ws.settled_reason
  local prev_pr_key = ws.settled_pr_key

  local next_pr_key = prev_pr_key
  if type(providers) == "table" and type(providers.pr_state) == "function" then
    local ok_pr, cached = pcall(providers.pr_state, ws.id)
    if ok_pr then
      local matching_key = extract_matching_terminal_pr_key(ws, cached)
      if matching_key then
        next_pr_key = matching_key
      end
    end
  end

  ws.settled = false
  ws.settled_at = nil
  ws.settled_reason = nil
  ws.settled_pr_key = next_pr_key

  local ok, write_err = lifecycle.persist_meta(ws, SETTLED_META_FIELDS)
  if not ok then
    ws.settled = prev_settled
    ws.settled_at = prev_at
    ws.settled_reason = prev_reason
    ws.settled_pr_key = prev_pr_key
    return nil, write_err
  end

  ws._reactivated_at_ms = uv.now()
  emit({
    type = "workspace_reactivated",
    ws_id = ws.id,
    source = opts.source or "manual",
    prev_reason = prev_reason,
  })
  return ws, nil
end

---@param ws table|nil
---@param source? string
---@param providers table|nil
---@param emit fun(ev: table)
---@return boolean, string|nil
function M.touch_activity(ws, source, providers, emit)
  if type(ws) ~= "table" or ws.archived or not ws.settled then
    return false, nil
  end
  if lifecycle.is_read_only(ws) then
    return false, "read_only"
  end
  local reactivated, err = M.reactivate(ws, providers, emit, { source = source or "activity" })
  if not reactivated then
    return false, err
  end
  return true, nil
end

---@param ws table
---@param providers table|nil
---@param opts table
---@return table|nil, string|nil, string|nil
local function validate_pr_snapshot(ws, providers, opts)
  local pr_state = opts.pr_state
  if pr_state == nil and type(providers) == "table" and type(providers.pr_state) == "function" then
    local ok_pr, res = pcall(providers.pr_state, ws.id)
    if not ok_pr then
      return nil, "pr_state_unknown", tostring(res)
    end
    pr_state = res
  end
  if type(pr_state) ~= "table" then
    return nil, "no_pr_state"
  end
  if pr_state.status ~= "ready" then
    return nil, "pr_not_ready"
  end
  if pr_state.stale == true or pr_state.error ~= nil then
    return nil, "pr_stale"
  end
  if pr_state.sampled_at == nil and pr_state.sampled_at_ms == nil then
    return nil, "pr_stale"
  end
  if
    type(opts.max_age_ms) == "number"
    and opts.max_age_ms > 0
    and type(pr_state.sampled_at_ms) == "number"
    and (uv.now() - pr_state.sampled_at_ms) > opts.max_age_ms
  then
    return nil, "pr_stale"
  end
  if
    type(pr_state.sampled_at_ms) == "number"
    and type(ws._reactivated_at_ms) == "number"
    and pr_state.sampled_at_ms < ws._reactivated_at_ms
  then
    return nil, "stale_before_reactivation"
  end

  local pr = type(pr_state.pr) == "table" and pr_state.pr or nil
  local settled_reason = pr and TERMINAL_PR_STATES[pr.state] or nil
  if not pr or not settled_reason then
    return nil, "pr_not_terminal"
  end

  local pr_number = pr.number
  if type(pr_number) ~= "number" or pr_number <= 0 or math.floor(pr_number) ~= pr_number then
    return nil, "pr_identity_mismatch"
  end

  local target = type(pr_state.target) == "table" and pr_state.target or nil
  if not target then
    return nil, "pr_identity_mismatch"
  end
  if target.ws_id ~= ws.id then
    return nil, "workspace_instance_mismatch"
  end
  if not same_path(target.root, ws.root) then
    return nil, "workspace_instance_mismatch"
  end
  if target.project_id ~= nil and ws.project_id ~= nil then
    if not same_path(target.project_id, ws.project_id) then
      return nil, "project_mismatch"
    end
  end
  if target.pr_number ~= nil and target.pr_number ~= pr_number then
    return nil, "pr_identity_mismatch"
  end

  local pr_branch = util.non_empty(pr.head_ref)
  if not pr_branch then
    return nil, "branch_unverified"
  end
  if target.branch ~= nil and target.branch ~= pr_branch then
    return nil, "branch_mismatch"
  end

  local pr_head_sha = normalize_sha(pr.head_sha)
  if not pr_head_sha then
    return nil, "head_sha_unverified"
  end
  local target_head_sha = target.head_sha ~= nil and normalize_sha(target.head_sha) or nil
  if target.head_sha ~= nil and target_head_sha ~= pr_head_sha then
    return nil, "head_sha_mismatch"
  end

  local pr_repo = util.non_empty(pr.base_repo)
    or util.non_empty(pr.repo)
    or util.non_empty(target.repo)
  if not pr_repo then
    return nil, "repo_unverified"
  end
  if
    util.non_empty(pr.base_repo)
    and util.non_empty(target.repo)
    and not ci_eq(pr.base_repo, target.repo)
  then
    return nil, "repo_mismatch"
  end

  local pr_key = M.build_pr_key(pr, pr_repo)
  if not pr_key then
    return nil, "pr_identity_mismatch"
  end
  if ws.settled_pr_key ~= nil and ws.settled_pr_key == pr_key then
    return nil, "pr_event_already_handled"
  end

  return {
    pr = pr,
    pr_number = pr_number,
    pr_branch = pr_branch,
    pr_head_sha = pr_head_sha,
    pr_repo = pr_repo,
    pr_key = pr_key,
    settled_reason = settled_reason,
    target = target,
  },
    nil,
    nil
end

---@param ws table
---@param snap table
---@return boolean, string|nil, string|nil
local function verify_live_git_match(ws, snap)
  local live, live_err = read_live_git_identity(ws, snap.target.remote)
  if not live then
    return false, "git_status_unknown", live_err
  end
  if not same_path(live.root, ws.root) then
    return false, "workspace_instance_mismatch"
  end
  if not same_path(live.project_id, ws.project_id) then
    return false, "project_mismatch"
  end
  if live.branch == "HEAD" or live.branch ~= snap.pr_branch then
    return false, "branch_mismatch"
  end
  if not live.remote_url then
    return false, "repo_unverified"
  end
  if
    snap.target.remote_url ~= nil
    and not util.remote_url_eq(live.remote_url, snap.target.remote_url)
  then
    return false, "repo_mismatch"
  end
  if live.repo then
    if not ci_eq(live.repo, snap.pr_repo) then
      return false, "repo_mismatch"
    end
  elseif snap.target.remote_url == nil then
    return false, "repo_unverified"
  end

  -- Verify local HEAD directly against PR headRefOid rather than ahead/behind vs base,
  -- because squash and rebase merges leave local ahead of base even when fully merged.
  if live.head_sha ~= snap.pr_head_sha then
    return false, "head_sha_mismatch"
  end
  if snap.target.local_head_sha ~= nil then
    local target_local_sha = normalize_sha(snap.target.local_head_sha)
    if target_local_sha ~= live.head_sha then
      return false, "head_sha_mismatch"
    end
  end

  return true, nil, nil
end

---@param ws table
---@param providers table|nil
---@return boolean, string|nil, string|nil
local function check_clean_and_idle(ws, providers)
  local changes, git_err = lifecycle.list_git_changes(ws)
  if not changes then
    return false, "git_status_unknown", git_err
  end
  if #changes > 0 then
    return false, "dirty_worktree"
  end

  if has_unsaved_buffers(ws) then
    return false, "unsaved_buffers"
  end

  local activity = inspect_activity(ws, providers)
  if activity == "unknown" then
    return false, "status_unknown"
  end
  if activity == "busy" then
    return false, "busy"
  end

  return true, nil, nil
end

---@param ws table
---@param snap table
---@param emit fun(ev: table)
---@return boolean, string|nil, string|nil
local function persist_settled_state(ws, snap, emit)
  local prev_settled = ws.settled
  local prev_at = ws.settled_at
  local prev_reason = ws.settled_reason
  local prev_pr_key = ws.settled_pr_key

  ws.settled = true
  ws.settled_at = os.time()
  ws.settled_reason = snap.settled_reason
  ws.settled_pr_key = snap.pr_key

  local ok, write_err = lifecycle.persist_meta(ws, SETTLED_META_FIELDS)
  if not ok then
    ws.settled = prev_settled
    ws.settled_at = prev_at
    ws.settled_reason = prev_reason
    ws.settled_pr_key = prev_pr_key
    return false, "persist_failed", write_err
  end

  emit({
    type = "workspace_settled",
    ws_id = ws.id,
    reason = snap.settled_reason,
    settled_at = ws.settled_at,
    pr_number = snap.pr_number,
    pr_state = snap.pr.state,
    pr_key = snap.pr_key,
  })
  return true, nil, nil
end

---@param ws table|nil
---@param providers table|nil
---@param emit fun(ev: table)
---@param opts? { pr_state?: table, ws?: table, max_age_ms?: integer }
---@return { settled: boolean, changed: boolean, reason: string, ws_id: string|nil, error?: string }
function M.evaluate(ws, providers, emit, opts)
  opts = type(opts) == "table" and opts or {}
  local function outcome(settled_flag, changed, reason, err)
    return {
      settled = settled_flag == true,
      changed = changed == true,
      reason = reason,
      ws_id = type(ws) == "table" and ws.id or nil,
      error = err,
    }
  end

  if type(ws) ~= "table" or not ws.store or ws.store.closed == true then
    return outcome(false, false, "invalid_workspace")
  end
  if opts.ws ~= nil and opts.ws ~= ws then
    return outcome(ws.settled == true, false, "workspace_instance_mismatch")
  end
  if ws.archived then
    return outcome(ws.settled == true, false, "archived")
  end
  if lifecycle.is_read_only(ws) then
    return outcome(ws.settled == true, false, "read_only")
  end
  if ws.kind ~= "managed" then
    return outcome(false, false, "unsupported_kind")
  end
  if ws.settled then
    return outcome(true, false, "already_settled")
  end

  local snap, snap_reason, snap_err = validate_pr_snapshot(ws, providers, opts)
  if not snap then
    return outcome(false, false, snap_reason, snap_err)
  end

  local live_ok, live_reason, live_err = verify_live_git_match(ws, snap)
  if not live_ok then
    return outcome(false, false, live_reason, live_err)
  end

  local clean_ok, clean_reason, clean_err = check_clean_and_idle(ws, providers)
  if not clean_ok then
    return outcome(false, false, clean_reason, clean_err)
  end

  local persisted, persist_reason, persist_err = persist_settled_state(ws, snap, emit)
  if not persisted then
    return outcome(false, false, persist_reason, persist_err)
  end

  return outcome(true, true, snap.settled_reason)
end

return M
