--- PR preflight checks: git state, upstream, base conflicts, delivery checklists, and `gh`.
local comments = require("pide.comments")
local pr_comments = require("pide.pr.comments")
local pr_gh = require("pide.pr.gh")
local pr_status = require("pide.pr.status")
local pr_target = require("pide.pr.target")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

---@class PidePrPreflightOpts
---@field base_ref? string
---@field remote? string

---@class PidePrPreflightResult
---@field ok boolean
---@field blockers string[]
---@field warnings string[]
---@field project_id string|nil
---@field ws_id string|nil
---@field root string|nil
---@field remote string|nil
---@field push_url string|nil
---@field target_repo string|nil
---@field target_ref string|nil
---@field base_ref string|nil
---@field base_branch string|nil
---@field base_sha string|nil
---@field head_ref string|nil
---@field head_sha string|nil
---@field branch string|nil
---@field upstream string|nil
---@field dirty boolean
---@field unpushed boolean
---@field has_conflicts boolean
---@field ahead integer
---@field behind integer
---@field repo { nameWithOwner?: string, default_branch?: string, url?: string }|nil
---@field target PidePrConfirmation|nil

---@param cwd string
---@param args string[]
---@param timeout_ms? integer
---@return { ok: boolean, code: integer, stdout: string, stderr: string }
function M.run_git_raw(cwd, args, timeout_ms)
  local cmd = { "git", "-C", cwd }
  for _, arg in ipairs(args) do
    table.insert(cmd, arg)
  end
  local sys = vim.system(cmd, { text = true })
  local res = timeout_ms and sys:wait(timeout_ms) or sys:wait()
  return {
    ok = res.code == 0,
    code = res.code or -1,
    stdout = res.stdout or "",
    stderr = res.stderr or "",
  }
end

---@param cwd string
---@param ref string|nil
---@return string|nil
function M.resolve_commit_sha(cwd, ref)
  if type(ref) ~= "string" or vim.trim(ref) == "" then
    return nil
  end
  local res = M.run_git_raw(cwd, { "rev-parse", "--verify", vim.trim(ref) .. "^{commit}" })
  if not res.ok then
    return nil
  end
  local sha = vim.trim(res.stdout)
  return sha ~= "" and sha or nil
end

---@class PidePrWorktreeState
---@field ok boolean
---@field not_git boolean
---@field head_sha string|nil
---@field branch string|nil
---@field dirty boolean
---@field upstream string|nil
---@field unpushed_count integer|nil

---@class PidePrPorcelainHeader
---@field head_sha string|nil
---@field unborn boolean
---@field branch string|nil
---@field upstream string|nil
---@field unpushed_count integer|nil

---@param line string
---@param parsed PidePrPorcelainHeader
local function parse_porcelain_header(line, parsed)
  local oid = line:match("^# branch%.oid%s+(.+)$")
  if oid then
    local trimmed = vim.trim(oid)
    if trimmed == "(initial)" then
      parsed.unborn = true
      parsed.head_sha = nil
    else
      parsed.head_sha = util.non_empty(trimmed)
    end
    return
  end

  local head = line:match("^# branch%.head%s+(.+)$")
  if head then
    local trimmed = vim.trim(head)
    parsed.branch = trimmed ~= "(detached)" and util.non_empty(trimmed) or nil
    return
  end

  local up = line:match("^# branch%.upstream%s+(.+)$")
  if up then
    parsed.upstream = util.non_empty(vim.trim(up))
    return
  end

  local ahead_s = line:match("^# branch%.ab%s+%+(%d+)%s+%-%d+$")
  if ahead_s then
    parsed.unpushed_count = tonumber(ahead_s)
  end
end

---@param cwd string
---@return PidePrWorktreeState
function M.read_worktree_state(cwd)
  local st_res =
    M.run_git_raw(cwd, { "-c", "status.aheadBehind=true", "status", "--porcelain=v2", "--branch" })
  if not st_res.ok then
    local inside = M.run_git_raw(cwd, { "rev-parse", "--is-inside-work-tree" })
    local not_git = not inside.ok or vim.trim(inside.stdout) ~= "true"
    return {
      ok = false,
      not_git = not_git,
      head_sha = nil,
      branch = nil,
      dirty = false,
      upstream = nil,
      unpushed_count = nil,
    }
  end

  local parsed = {
    head_sha = nil,
    unborn = false,
    branch = nil,
    upstream = nil,
    unpushed_count = nil,
  }
  local dirty = false

  for line in st_res.stdout:gmatch("[^\r\n]+") do
    if vim.startswith(line, "# ") then
      parse_porcelain_header(line, parsed)
    elseif
      vim.startswith(line, "1 ")
      or vim.startswith(line, "2 ")
      or vim.startswith(line, "u ")
      or vim.startswith(line, "? ")
    then
      dirty = true
    end
  end

  local upstream = parsed.upstream
  -- When HEAD exists but git omits `# branch.ab`, the configured upstream tracking ref is gone.
  if upstream and not parsed.unborn and parsed.unpushed_count == nil then
    upstream = nil
  elseif upstream and parsed.unborn then
    local up_res =
      M.run_git_raw(cwd, { "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}" })
    upstream = up_res.ok and util.non_empty(vim.trim(up_res.stdout)) or nil
  end

  return {
    ok = true,
    not_git = false,
    head_sha = parsed.head_sha,
    branch = parsed.branch,
    dirty = dirty,
    upstream = upstream,
    unpushed_count = parsed.unpushed_count,
  }
end

local BASE_REF_FALLBACKS = {
  { name = "origin/main", full = "refs/remotes/origin/main" },
  { name = "origin/master", full = "refs/remotes/origin/master" },
  { name = "main", full = "refs/heads/main" },
  { name = "master", full = "refs/heads/master" },
}

---@param refname string
---@return string
local function short_ref_name(refname)
  if vim.startswith(refname, "refs/remotes/") then
    return refname:sub(#"refs/remotes/" + 1)
  end
  if vim.startswith(refname, "refs/heads/") then
    return refname:sub(#"refs/heads/" + 1)
  end
  return refname
end

---@param cwd string
---@param ws table
---@param opts PidePrPreflightOpts
---@param repo? { default_branch?: string }
---@return string|nil base_ref, string|nil base_sha
function M.resolve_base_ref(cwd, ws, opts, repo)
  opts = opts or {}
  local explicit = util.non_empty(opts.base_ref and vim.trim(opts.base_ref) or nil)
  if explicit then
    local sha = M.resolve_commit_sha(cwd, explicit)
    if sha then
      return explicit, sha
    end
    return nil, nil
  end

  local default_branch = repo and util.non_empty(repo.default_branch) or nil
  local default_refs = {}
  if default_branch then
    default_refs = {
      { name = "origin/" .. default_branch, full = "refs/remotes/origin/" .. default_branch },
      { name = default_branch, full = "refs/heads/" .. default_branch },
    }
  end

  local args = {
    "for-each-ref",
    "--format=%(refname)\t%(symref)\t%(objecttype)\t%(objectname)",
    "refs/remotes/origin/HEAD",
  }
  local seen_pat = { ["refs/remotes/origin/HEAD"] = true }
  for _, list in ipairs({ default_refs, BASE_REF_FALLBACKS }) do
    for _, item in ipairs(list) do
      if not seen_pat[item.full] then
        seen_pat[item.full] = true
        table.insert(args, item.full)
      end
    end
  end
  local ref_res = M.run_git_raw(cwd, args)

  local commit_by_ref = {}
  local origin_head_ref = nil
  local origin_head_sha = nil
  if ref_res.ok and ref_res.stdout ~= "" then
    for line in ref_res.stdout:gmatch("[^\r\n]+") do
      local refname, symref, objtype, oid = line:match("^([^\t]+)\t([^\t]*)\t([^\t]*)\t([^\t]+)$")
      if refname and oid and objtype == "commit" then
        commit_by_ref[refname] = oid
        if refname == "refs/remotes/origin/HEAD" and symref ~= "" then
          origin_head_ref = short_ref_name(symref)
          origin_head_sha = oid
        end
      end
    end
  end

  local candidate_lists = { default_refs }
  if origin_head_ref and origin_head_sha then
    table.insert(candidate_lists, { { name = origin_head_ref, sha = origin_head_sha } })
  end
  table.insert(candidate_lists, BASE_REF_FALLBACKS)

  local seen = {}
  for _, list in ipairs(candidate_lists) do
    for _, item in ipairs(list) do
      if not seen[item.name] then
        seen[item.name] = true
        local sha = item.sha or commit_by_ref[item.full]
        if sha then
          return item.name, sha
        end
      end
    end
  end

  if ws and util.non_empty(ws.base_ref) and not seen[ws.base_ref] then
    local sha = M.resolve_commit_sha(cwd, ws.base_ref)
    if sha then
      return ws.base_ref, sha
    end
  end

  return nil, nil
end

---@param cwd string
---@param base_sha string
---@param head_sha string
---@return { has_conflicts: boolean, files: string[] }
function M.check_merge_conflicts(cwd, base_sha, head_sha)
  local res = M.run_git_raw(
    cwd,
    { "merge-tree", "--write-tree", "--name-only", "--no-messages", base_sha, head_sha }
  )
  if res.code == 0 then
    return { has_conflicts = false, files = {} }
  end
  if res.code == 1 then
    local files = {}
    local seen = {}
    local lines = vim.split(res.stdout, "\n", { plain = true })
    -- Line 1 is the merged tree OID; subsequent non-empty lines are conflicted paths.
    for i = 2, #lines do
      local path = util.non_empty(vim.trim(lines[i] or ""))
      if path and not seen[path] then
        seen[path] = true
        table.insert(files, path)
      end
    end
    table.sort(files)
    return { has_conflicts = true, files = files }
  end
  -- Git < 2.38 does not support `--write-tree`; fall back to 3-way merge-tree output scanning.
  if res.code == 129 then
    local mb = M.run_git_raw(cwd, { "merge-base", base_sha, head_sha })
    local mb_sha = mb.ok and util.non_empty(vim.trim(mb.stdout)) or nil
    if not mb_sha then
      return { has_conflicts = true, files = {} }
    end
    local legacy = M.run_git_raw(cwd, { "merge-tree", mb_sha, base_sha, head_sha })
    if not legacy.ok then
      return { has_conflicts = true, files = {} }
    end
    local has = legacy.stdout:find("changed in both", 1, true) ~= nil
      or legacy.stdout:find("<<<<<<<", 1, true) ~= nil
    return { has_conflicts = has, files = {} }
  end
  return { has_conflicts = true, files = {} }
end

---@param pf table|nil
---@return PidePrConfirmation
function M.extract_target_snapshot(pf)
  if type(pf) ~= "table" then
    return pr_target.build_snapshot({})
  end
  local base = type(pf.target) == "table" and pf.target or pf
  return pr_target.build_snapshot({
    project_id = pf.project_id or base.project_id,
    ws_id = pf.ws_id or base.ws_id,
    root = pf.root or base.root,
    remote = pf.remote or base.remote,
    push_url = pf.push_url or base.push_url,
    target_repo = pf.target_repo
      or base.target_repo
      or (type(pf.repo) == "table" and pf.repo.nameWithOwner or nil),
    branch = pf.branch or base.branch,
    target_ref = pf.target_ref or base.target_ref,
    base_ref = pf.base_ref or base.base_ref,
    base_branch = pf.base_branch or base.base_branch,
    base_sha = pf.base_sha or base.base_sha,
    head_sha = pf.head_sha or pf.head_ref or base.head_sha,
  })
end

---@param pf table|nil
---@param content_opts? table
---@return PidePrConfirmation
function M.build_confirmation(pf, content_opts)
  content_opts = type(content_opts) == "table" and content_opts or {}
  local target_snap = M.extract_target_snapshot(pf)
  target_snap.operation = util.non_empty(content_opts.operation) or "create"
  target_snap.title = content_opts.title ~= nil and vim.trim(tostring(content_opts.title)) or nil
  target_snap.body = content_opts.body ~= nil and vim.trim(tostring(content_opts.body)) or nil
  if content_opts.draft ~= nil then
    target_snap.draft = content_opts.draft == true
  end
  target_snap.version = tonumber(content_opts.version)
  target_snap.confirmation_id = util.non_empty(content_opts.confirmation_id)
  return pr_target.build_snapshot(target_snap)
end

---@param ws_id? string
---@param opts? PidePrPreflightOpts
---@return PidePrPreflightResult
function M.run(ws_id, opts)
  opts = opts or {}
  local result = {
    ok = false,
    blockers = {},
    warnings = {},
    project_id = nil,
    ws_id = nil,
    root = nil,
    remote = nil,
    push_url = nil,
    target_repo = nil,
    target_ref = nil,
    base_ref = nil,
    base_branch = nil,
    base_sha = nil,
    head_ref = nil,
    head_sha = nil,
    branch = nil,
    upstream = nil,
    dirty = false,
    unpushed = false,
    has_conflicts = false,
    ahead = 0,
    behind = 0,
    repo = nil,
    target = nil,
  }

  local ws, ws_err = workspace.resolve(ws_id)
  if not ws then
    table.insert(result.blockers, ws_id ~= nil and ws_err or "no_workspace")
    return result
  end

  local cwd = util.normalize_path(ws.root)
  result.project_id = util.non_empty(ws.project_id) and util.normalize_path(ws.project_id) or nil
  result.ws_id = ws.id
  result.root = cwd

  local state = M.read_worktree_state(cwd)
  if state.not_git then
    table.insert(result.blockers, "not_git_repo")
    result.target = M.extract_target_snapshot(result)
    return result
  end

  if state.head_sha then
    result.head_ref = state.head_sha
    result.head_sha = state.head_sha
  else
    table.insert(result.blockers, "no_head_commit")
  end

  if state.branch then
    result.branch = state.branch
    result.target_ref = pr_target.full_branch_ref(result.branch)
  else
    table.insert(result.blockers, "detached_head")
  end

  if state.dirty then
    result.dirty = true
    table.insert(result.blockers, "dirty_tree")
  end

  if state.upstream then
    result.upstream = state.upstream
    local unpushed_count = state.unpushed_count or 0
    if unpushed_count > 0 then
      result.unpushed = true
      table.insert(result.warnings, "unpushed_commits")
    end
  else
    result.upstream = nil
    result.unpushed = true
    if result.branch ~= nil then
      table.insert(result.warnings, "no_upstream")
    end
  end

  local remote_info = pr_gh.resolve_remote_info(cwd, result.branch, result.upstream, opts.remote)
  result.remote = remote_info.remote
  result.push_url = remote_info.push_url

  local auth = pr_gh.check_auth(cwd)
  if not auth.ok then
    table.insert(result.blockers, auth.not_found and "gh_unavailable" or "gh_auth")
  else
    local repo_res = pr_gh.repo_view(cwd)
    if not repo_res.ok then
      table.insert(result.blockers, repo_res.not_found and "gh_unavailable" or "gh_repo")
    else
      result.repo = repo_res.repo
      result.target_repo = result.repo and result.repo.nameWithOwner or nil
    end
  end

  local base_ref, base_sha = M.resolve_base_ref(cwd, ws, opts, result.repo)
  result.base_ref = base_ref
  result.base_sha = base_sha
  result.base_branch = pr_gh.normalize_base_branch(
    result.base_ref or (result.repo and result.repo.default_branch),
    result.remote,
    cwd
  )
  if not base_sha then
    table.insert(result.blockers, "missing_base_ref")
  elseif result.head_ref then
    local counts_res = M.run_git_raw(
      cwd,
      { "rev-list", "--left-right", "--count", base_sha .. "..." .. result.head_ref }
    )
    if counts_res.ok then
      local behind_s, ahead_s = counts_res.stdout:match("(%d+)%s+(%d+)")
      result.behind = tonumber(behind_s) or 0
      result.ahead = tonumber(ahead_s) or 0
    end

    if result.ahead == 0 then
      table.insert(result.blockers, "no_commits_ahead")
    else
      if M.check_merge_conflicts(cwd, base_sha, result.head_ref).has_conflicts then
        result.has_conflicts = true
        table.insert(result.blockers, "base_conflict")
      elseif result.behind > 0 then
        table.insert(result.warnings, "base_behind")
      end
    end
  end

  result.ok = #result.blockers == 0
  result.target = M.extract_target_snapshot(result)
  return result
end

local DEFAULT_BRANCH_NAMES = {
  main = true,
  master = true,
}

---@param a string|nil
---@param b string|nil
---@return boolean
local function ci_eq(a, b)
  if a == nil and b == nil then
    return true
  end
  if type(a) ~= "string" or type(b) ~= "string" then
    return false
  end
  return a:lower() == b:lower()
end

---@param list string[]
---@param value string|nil
local function add_unique(list, value)
  if not util.non_empty(value) then
    return
  end
  for _, existing in ipairs(list) do
    if existing == value then
      return
    end
  end
  table.insert(list, value)
end

---@param result table
---@param key string
---@param label string
---@param status "pass"|"block"|"unknown"|"info"
---@param detail string
---@param code? string
local function add_checklist_item(result, key, label, status, detail, code)
  table.insert(result.checklist, {
    key = key,
    label = label,
    status = status,
    code = code,
    detail = detail,
  })
  if status == "block" then
    add_unique(result.blockers, code or key)
  elseif status == "unknown" then
    add_unique(result.unknowns, code or key)
  end
end

---@param ws table
---@param opts? table
---@return table|nil, string|nil
local function resolve_delivery_local_target(ws, opts)
  opts = type(opts) == "table" and opts or {}
  local cwd = util.normalize_path(ws.root)
  local state = M.read_worktree_state(cwd)
  if state.not_git then
    return nil, "not_git_repo"
  end

  local head_sha = state.head_sha
  local branch = state.branch
  local dirty = nil
  if state.ok then
    dirty = state.dirty == true
  end
  local upstream = state.upstream
  local unpushed_count = head_sha and state.unpushed_count or nil

  local remote_info = pr_gh.resolve_remote_info(cwd, branch, upstream, opts.remote)
  local remote = remote_info.remote
  local push_url = remote_info.push_url
  local remote_url = remote_info.remote_url

  local cached = pr_status.get_cached_status(ws.id)
  local cached_pr = (
    cached
    and cached.status == "ready"
    and cached.pr
    and (not branch or not cached.pr.head_ref or cached.pr.head_ref == branch)
  )
      and cached.pr
    or nil

  local target_repo = util.non_empty(opts.repo)
    or pr_gh.parse_repo_slug(remote_url)
    or pr_gh.parse_repo_slug(push_url)
    or (cached_pr and util.non_empty(cached_pr.base_repo))
    or (cached and cached.target and util.non_empty(cached.target.repo))
    or nil

  local pr_ref = util.non_empty(opts.pr_ref)
    or (tonumber(opts.pr_number) and tostring(tonumber(opts.pr_number)))
    or (cached_pr and cached_pr.number and tostring(cached_pr.number))
    or branch

  local origin_head = M.run_git_raw(
    cwd,
    { "symbolic-ref", "--quiet", "--short", "refs/remotes/" .. remote .. "/HEAD" }
  )
  local remote_default_branch = nil
  if origin_head.ok then
    remote_default_branch = pr_gh.normalize_base_branch(vim.trim(origin_head.stdout), remote, cwd)
  end

  return {
    project_id = util.non_empty(ws.project_id) and util.normalize_path(ws.project_id) or nil,
    ws_id = ws.id,
    worktree_name = ws.name,
    root = cwd,
    head_sha = head_sha,
    branch = branch,
    target_ref = pr_target.full_branch_ref(branch),
    dirty = dirty,
    upstream = upstream,
    unpushed_count = unpushed_count,
    remote = remote,
    push_url = push_url,
    remote_url = util.non_empty(remote_url and vim.trim(remote_url) or nil),
    target_repo = target_repo,
    pr_ref = pr_ref,
    remote_default_branch = remote_default_branch,
  },
    nil
end

---@param operation string
---@return table
local function new_delivery_result(operation)
  return {
    operation = operation,
    ok = false,
    blockers = {},
    unknowns = {},
    checklist = {},
    project_id = nil,
    ws_id = nil,
    worktree_name = nil,
    root = nil,
    remote = nil,
    push_url = nil,
    target_repo = nil,
    source_repo = nil,
    branch = nil,
    target_ref = nil,
    base_branch = nil,
    head_sha = nil,
    remote_head_sha = nil,
    remote_ref_sha = nil,
    dirty = nil,
    pr = nil,
    checks = nil,
    diff_stats = nil,
    local_comments = nil,
    remote_threads = nil,
    referencing_prs = nil,
    referencing_worktrees = nil,
  }
end

---@param result table
---@param loc table
local function populate_local_fields(result, loc)
  result.project_id = loc.project_id
  result.ws_id = loc.ws_id
  result.worktree_name = loc.worktree_name
  result.root = loc.root
  result.remote = loc.remote
  result.push_url = loc.push_url
  result.target_repo = loc.target_repo
  result.branch = loc.branch
  result.target_ref = loc.target_ref
  result.head_sha = loc.head_sha
  result.dirty = loc.dirty
end

---@param operation string
---@param ws_id? string
---@param opts? table
---@return table result, table|nil ctx
local function load_delivery_context(operation, ws_id, opts)
  opts = type(opts) == "table" and opts or {}
  local result = new_delivery_result(operation)

  local ws, ws_err = workspace.resolve(ws_id)
  if not ws then
    add_checklist_item(
      result,
      "workspace",
      "Workspace",
      "block",
      tostring(ws_id ~= nil and ws_err or "no active workspace"),
      ws_id ~= nil and ws_err or "no_workspace"
    )
    return result, nil
  end

  local loc, loc_err = resolve_delivery_local_target(ws, opts)
  if not loc then
    result.ws_id = ws.id
    result.root = util.normalize_path(ws.root)
    add_checklist_item(result, "git", "Git repository", "block", tostring(loc_err), loc_err)
    return result, nil
  end
  populate_local_fields(result, loc)

  local is_delete = operation == "delete_remote_branch"
  local explicit_branch = is_delete and util.non_empty(opts.branch and vim.trim(opts.branch) or nil)
    or nil
  if explicit_branch then
    result.branch = explicit_branch
    result.target_ref = pr_target.full_branch_ref(explicit_branch)
  end

  local pr_lookup_ref = loc.pr_ref or explicit_branch
  if not pr_lookup_ref then
    local detail = is_delete and "detached HEAD without branch or PR target"
      or "detached HEAD without PR target"
    add_checklist_item(result, "pr", "Pull Request", "block", detail, "detached_head")
    return result, nil
  end

  local view_res = pr_gh.pr_view_detailed(loc.root, pr_lookup_ref, {
    repo = loc.target_repo,
    timeout_ms = opts.timeout_ms,
  })
  if not view_res.ok or not view_res.pr then
    if is_delete then
      local fallback_branch = explicit_branch or loc.branch
      if
        fallback_branch
        and (
          DEFAULT_BRANCH_NAMES[fallback_branch] == true
          or (loc.remote_default_branch ~= nil and fallback_branch == loc.remote_default_branch)
        )
      then
        add_checklist_item(
          result,
          "default_branch",
          "Default branch guard",
          "block",
          string.format("refusing to delete default branch %s", fallback_branch),
          "default_branch"
        )
      end
    end
    local status = view_res.error_kind == "no_pr" and "block" or "unknown"
    local code = view_res.error_kind == "no_pr" and "no_pr" or "pr_load_failed"
    add_checklist_item(
      result,
      "pr",
      "Pull Request",
      status,
      tostring(view_res.error or "failed to load PR"),
      code
    )
    return result, nil
  end

  local pr = view_res.pr
  local resolved_repo = pr.base_repo or loc.target_repo
  result.pr = pr
  result.base_branch = pr.base_ref
  result.remote_head_sha = pr.head_sha
  result.target_repo = resolved_repo

  return result,
    {
      ws = ws,
      loc = loc,
      pr = pr,
      resolved_repo = resolved_repo,
      explicit_branch = explicit_branch,
      opts = opts,
    }
end

---@param result table
---@param loc table
---@param pr table
---@param resolved_repo string|nil
local function check_repo_alignment(result, loc, pr, resolved_repo)
  if not resolved_repo then
    add_checklist_item(
      result,
      "repo",
      "Repository",
      "unknown",
      "unable to resolve repository",
      "repo_unknown"
    )
  elseif loc.target_repo and pr.base_repo and not ci_eq(loc.target_repo, pr.base_repo) then
    add_checklist_item(
      result,
      "repo",
      "Repository",
      "block",
      string.format("expected %s, got %s", loc.target_repo, pr.base_repo),
      "pr_repo_mismatch"
    )
  else
    add_checklist_item(result, "repo", "Repository", "pass", resolved_repo)
  end
end

---@param result table
---@param pr table
---@param mode "mark_ready"|"merge"|"reopen"|"delete_remote_branch"
local function check_pr_state(result, pr, mode)
  if mode == "delete_remote_branch" then
    if pr.state == "OPEN" then
      add_checklist_item(
        result,
        "pr_state",
        "PR state",
        "block",
        string.format(
          "PR #%s is OPEN; refusing to delete active PR source branch",
          tostring(pr.number or "?")
        ),
        "open_pr_branch"
      )
    elseif pr.state == "MERGED" or pr.state == "CLOSED" then
      add_checklist_item(
        result,
        "pr_state",
        "PR state",
        "pass",
        string.format("#%s (%s)", tostring(pr.number or "?"), pr.state)
      )
    else
      add_checklist_item(
        result,
        "pr_state",
        "PR state",
        "unknown",
        "PR state is unknown",
        "pr_state_unknown"
      )
    end
    return
  end

  if not pr.number then
    add_checklist_item(
      result,
      "pr",
      "Pull Request",
      "unknown",
      "missing PR number",
      "pr_number_unknown"
    )
    return
  end

  if mode == "reopen" then
    if pr.state == "CLOSED" then
      add_checklist_item(
        result,
        "pr",
        "Pull Request",
        "pass",
        string.format("#%d (CLOSED)", pr.number)
      )
    elseif pr.state == "MERGED" then
      add_checklist_item(
        result,
        "pr",
        "Pull Request",
        "block",
        string.format("#%d is MERGED and cannot be reopened", pr.number),
        "pr_merged_not_reopenable"
      )
    elseif pr.state == "OPEN" then
      add_checklist_item(
        result,
        "pr",
        "Pull Request",
        "block",
        string.format("#%d is already OPEN", pr.number),
        "pr_already_open"
      )
    else
      add_checklist_item(
        result,
        "pr",
        "Pull Request",
        "unknown",
        "PR state is unknown",
        "pr_state_unknown"
      )
    end
    return
  end

  if pr.state == "OPEN" then
    local detail = mode == "merge"
        and string.format("#%d %s (OPEN)", pr.number, tostring(pr.title or ""))
      or string.format("#%d (OPEN)", pr.number)
    add_checklist_item(result, "pr", "Pull Request", "pass", detail)
  elseif pr.state == "MERGED" then
    add_checklist_item(
      result,
      "pr",
      "Pull Request",
      "block",
      string.format("#%d is already MERGED", pr.number),
      "pr_already_merged"
    )
  elseif pr.state == "CLOSED" then
    add_checklist_item(
      result,
      "pr",
      "Pull Request",
      "block",
      string.format("#%d is CLOSED", pr.number),
      "pr_closed"
    )
  else
    add_checklist_item(
      result,
      "pr",
      "Pull Request",
      "unknown",
      "PR state is unknown",
      "pr_state_unknown"
    )
  end
end

---@param result table
---@param loc table
---@param pr table
---@param opts table
local function check_head_sync(result, loc, pr, opts)
  local remote_head = pr_gh.query_remote_head(loc.root, {
    remote = loc.remote,
    push_url = loc.push_url,
    branch = pr.head_ref or loc.branch,
    target_ref = pr_target.full_branch_ref(pr.head_ref or loc.branch),
    remote_head_runner = opts.remote_head_runner,
    timeout_ms = opts.timeout_ms,
  })
  if not loc.head_sha then
    add_checklist_item(
      result,
      "head_sync",
      "Head commit sync",
      "block",
      "missing local HEAD commit",
      "no_head_commit"
    )
  elseif not pr.head_sha then
    add_checklist_item(
      result,
      "head_sync",
      "Head commit sync",
      "unknown",
      "PR head commit SHA is unknown",
      "remote_head_unknown"
    )
  elseif not ci_eq(loc.head_sha, pr.head_sha) then
    if loc.unpushed_count ~= nil and loc.unpushed_count > 0 then
      add_checklist_item(
        result,
        "head_sync",
        "Head commit sync",
        "block",
        string.format(
          "%d unpushed local commit(s) ahead of %s (local HEAD %s != PR head %s)",
          loc.unpushed_count,
          tostring(loc.upstream),
          pr_target.short_sha(loc.head_sha),
          pr_target.short_sha(pr.head_sha)
        ),
        "unpushed_commits"
      )
    else
      add_checklist_item(
        result,
        "head_sync",
        "Head commit sync",
        "block",
        string.format(
          "local HEAD %s != PR head %s",
          pr_target.short_sha(loc.head_sha),
          pr_target.short_sha(pr.head_sha)
        ),
        "head_sha_mismatch"
      )
    end
  elseif not remote_head.ok then
    add_checklist_item(
      result,
      "head_sync",
      "Head commit sync",
      "unknown",
      "remote head check failed: " .. tostring(remote_head.error),
      "remote_head_check_failed"
    )
  elseif not remote_head.skipped then
    result.remote_ref_sha = remote_head.sha
    if not remote_head.verified then
      add_checklist_item(
        result,
        "head_sync",
        "Head commit sync",
        "block",
        "remote branch not found (unpushed commits)",
        "unpushed_commits"
      )
    elseif not ci_eq(remote_head.sha, loc.head_sha) or not ci_eq(remote_head.sha, pr.head_sha) then
      add_checklist_item(
        result,
        "head_sync",
        "Head commit sync",
        "block",
        string.format(
          "remote ref %s != PR/local head %s",
          pr_target.short_sha(remote_head.sha),
          pr_target.short_sha(pr.head_sha)
        ),
        "remote_head_mismatch"
      )
    else
      add_checklist_item(
        result,
        "head_sync",
        "Head commit sync",
        "pass",
        string.format("local, remote ref, and PR match @ %s", pr_target.short_sha(pr.head_sha))
      )
    end
  else
    add_checklist_item(
      result,
      "head_sync",
      "Head commit sync",
      "pass",
      string.format("local HEAD matches PR head @ %s", pr_target.short_sha(pr.head_sha))
    )
  end
end

---@param result table
---@param pr table
---@return boolean clean_merge_state
local function check_mergeability(result, pr)
  local mergeable = util.non_empty(pr.mergeable) and pr.mergeable:upper() or nil
  local merge_state = util.non_empty(pr.merge_state_status) and pr.merge_state_status:upper() or nil
  local clean_merge_state = merge_state == "CLEAN" or merge_state == "HAS_HOOKS"
  if mergeable == "CONFLICTING" or merge_state == "DIRTY" then
    add_checklist_item(
      result,
      "mergeability",
      "Mergeability",
      "block",
      string.format(
        "conflicts detected (mergeable=%s, state=%s)",
        tostring(mergeable),
        tostring(merge_state)
      ),
      "merge_conflicts"
    )
  elseif merge_state == "DRAFT" then
    add_checklist_item(
      result,
      "mergeability",
      "Mergeability",
      "block",
      "merge state is DRAFT",
      "pr_is_draft"
    )
  elseif merge_state == "BLOCKED" then
    add_checklist_item(
      result,
      "mergeability",
      "Mergeability",
      "block",
      "merge state is BLOCKED by repository rules/requirements",
      "merge_blocked"
    )
  elseif merge_state == "BEHIND" then
    add_checklist_item(
      result,
      "mergeability",
      "Mergeability",
      "block",
      "branch is BEHIND base branch",
      "base_behind"
    )
  elseif merge_state == "UNSTABLE" then
    add_checklist_item(
      result,
      "mergeability",
      "Mergeability",
      "block",
      "merge state is UNSTABLE (checks failing or pending)",
      "checks_unstable"
    )
  elseif mergeable == "MERGEABLE" and clean_merge_state then
    add_checklist_item(
      result,
      "mergeability",
      "Mergeability",
      "pass",
      string.format("%s (%s)", mergeable, merge_state)
    )
  else
    add_checklist_item(
      result,
      "mergeability",
      "Mergeability",
      "unknown",
      string.format(
        "mergeability unknown (mergeable=%s, state=%s)",
        tostring(mergeable or "unknown"),
        tostring(merge_state or "unknown")
      ),
      "mergeability_unknown"
    )
  end
  return clean_merge_state
end

---@param result table
---@param pr table
---@param clean_merge_state boolean
local function check_review_decision(result, pr, clean_merge_state)
  local review_dec = util.non_empty(pr.review_decision) and pr.review_decision:upper() or nil
  if review_dec == "APPROVED" then
    add_checklist_item(result, "review", "Review decision", "pass", "APPROVED")
  elseif review_dec == "CHANGES_REQUESTED" then
    add_checklist_item(
      result,
      "review",
      "Review decision",
      "block",
      "CHANGES_REQUESTED",
      "review_changes_requested"
    )
  elseif review_dec == "REVIEW_REQUIRED" then
    add_checklist_item(
      result,
      "review",
      "Review decision",
      "block",
      "REVIEW_REQUIRED",
      "review_required"
    )
  elseif review_dec == nil and clean_merge_state then
    add_checklist_item(result, "review", "Review decision", "pass", "no required review (CLEAN)")
  else
    add_checklist_item(
      result,
      "review",
      "Review decision",
      "unknown",
      string.format("review decision unknown (%s)", tostring(review_dec or "missing")),
      "review_decision_unknown"
    )
  end
end

---@param result table
---@param loc table
---@param pr table
---@param resolved_repo string|nil
---@param clean_merge_state boolean
---@param opts table
local function check_ci_checks(result, loc, pr, resolved_repo, clean_merge_state, opts)
  local checks = pr.status_check_rollup
  if checks == nil and pr.number then
    local checks_res = pr_gh.pr_checks(loc.root, pr.number, {
      repo = resolved_repo,
      timeout_ms = opts.timeout_ms,
    })
    if checks_res.ok then
      checks = checks_res.checks
    end
  end
  result.checks = checks
  if not checks or checks.state == "unknown" then
    add_checklist_item(
      result,
      "checks",
      "Checks",
      "unknown",
      "checks status unknown",
      "checks_unknown"
    )
  elseif checks.state == "passed" then
    add_checklist_item(
      result,
      "checks",
      "Checks",
      "pass",
      string.format("passed (%d/%d)", checks.passed or 0, checks.total or 0)
    )
  elseif checks.state == "failed" then
    add_checklist_item(
      result,
      "checks",
      "Checks",
      "block",
      string.format("failed (%d failed, %d cancelled)", checks.failed or 0, checks.cancelled or 0),
      "checks_failed"
    )
  elseif checks.state == "pending" then
    add_checklist_item(
      result,
      "checks",
      "Checks",
      "block",
      string.format("pending (%d running/queued)", checks.pending or 0),
      "checks_pending"
    )
  elseif checks.state == "none" and clean_merge_state then
    add_checklist_item(result, "checks", "Checks", "pass", "no checks reported (CLEAN)")
  else
    add_checklist_item(
      result,
      "checks",
      "Checks",
      "unknown",
      string.format("checks state %s (merge state not CLEAN)", tostring(checks.state)),
      "checks_unknown"
    )
  end
end

---@param result table
---@param ws_id string
local function check_local_comments(result, ws_id)
  local idx_state, idx_err = comments.index_state(ws_id)
  if idx_state == "corrupt" then
    result.local_comments = { unresolved = nil, error = idx_err }
    add_checklist_item(
      result,
      "local_comments",
      "Local comments",
      "unknown",
      "local comments store unreadable: " .. tostring(idx_err),
      "local_comments_unknown"
    )
    return
  end

  local unresolved_local = 0
  for _, c in ipairs(comments.list(ws_id, { include_dismissed = false })) do
    if c.persisted ~= "dismissed" and c.confirmation ~= "resolved" then
      unresolved_local = unresolved_local + 1
    end
  end
  result.local_comments = { unresolved = unresolved_local }
  if unresolved_local > 0 then
    add_checklist_item(
      result,
      "local_comments",
      "Local comments",
      "block",
      string.format("%d unresolved local comment(s)", unresolved_local),
      "unresolved_local_comments"
    )
  else
    add_checklist_item(result, "local_comments", "Local comments", "pass", "0 unresolved")
  end
end

---@param result table
---@param ws_id string
---@param pr table
---@param resolved_repo string|nil
---@param opts table
local function check_remote_threads(result, ws_id, pr, resolved_repo, opts)
  if not pr.number or not resolved_repo then
    add_checklist_item(
      result,
      "remote_threads",
      "Remote review threads",
      "unknown",
      "missing PR number or repository",
      "remote_review_threads_unknown"
    )
    return
  end

  local threads_res, threads_err = pr_comments.fetch_review_comments(ws_id, {
    pr_number = pr.number,
    repo = resolved_repo,
    pr_url = pr.url,
    allow_rest_fallback = false,
    timeout_ms = opts.timeout_ms,
  })
  if not threads_res or type(threads_res.summary) ~= "table" then
    result.remote_threads = {
      unresolved = nil,
      unknown = nil,
      error = threads_err,
    }
    add_checklist_item(
      result,
      "remote_threads",
      "Remote review threads",
      "unknown",
      "unable to verify remote review threads: " .. tostring(threads_err or "unknown error"),
      "remote_review_threads_unknown"
    )
    return
  end

  local sm = threads_res.summary
  local unresolved_remote = sm.unresolved_threads or 0
  local unknown_remote = sm.unknown_threads or 0
  result.remote_threads = {
    unresolved = unresolved_remote,
    resolved = sm.resolved_threads or 0,
    unknown = unknown_remote,
    partial = threads_res.partial == true,
  }
  if threads_res.partial == true or unknown_remote > 0 then
    add_checklist_item(
      result,
      "remote_threads",
      "Remote review threads",
      "unknown",
      string.format(
        "incomplete thread state (%d unresolved, %d unknown, partial=%s)",
        unresolved_remote,
        unknown_remote,
        tostring(threads_res.partial == true)
      ),
      "remote_review_threads_unknown"
    )
  elseif unresolved_remote > 0 then
    add_checklist_item(
      result,
      "remote_threads",
      "Remote review threads",
      "block",
      string.format("%d unresolved remote review thread(s)", unresolved_remote),
      "unresolved_remote_threads"
    )
  else
    add_checklist_item(result, "remote_threads", "Remote review threads", "pass", "0 unresolved")
  end
end

---@param result table
---@param loc table
---@param source_repo string|nil
---@param target_branch string
---@param opts table
---@return string|nil api_branch_sha
local function check_branch_protection(result, loc, source_repo, target_branch, opts)
  if not source_repo then
    return nil
  end
  local b_res = pr_gh.branch_info(loc.root, source_repo, target_branch, {
    timeout_ms = opts.timeout_ms,
  })
  if not b_res.ok then
    add_checklist_item(
      result,
      "protection",
      "Branch protection",
      "unknown",
      "unable to verify branch protection: " .. tostring(b_res.error),
      "branch_protection_unknown"
    )
    return nil
  elseif not b_res.exists then
    add_checklist_item(
      result,
      "protection",
      "Branch protection",
      "block",
      "remote branch already absent on " .. source_repo,
      "remote_branch_not_found"
    )
    return nil
  elseif b_res.protected == true then
    add_checklist_item(
      result,
      "protection",
      "Branch protection",
      "block",
      "branch is protected on " .. source_repo,
      "protected_branch"
    )
    return nil
  elseif b_res.protected == nil then
    add_checklist_item(
      result,
      "protection",
      "Branch protection",
      "unknown",
      "branch protection status is unknown",
      "branch_protection_unknown"
    )
    return nil
  end

  add_checklist_item(result, "protection", "Branch protection", "pass", "not protected")
  return b_res.sha
end

---@param result table
---@param loc table
---@param pr table
---@param target_branch string
---@param api_branch_sha string|nil
---@param opts table
local function check_remote_branch_sha(result, loc, pr, target_branch, api_branch_sha, opts)
  local remote_head = pr_gh.query_remote_head(loc.root, {
    remote = loc.remote,
    push_url = loc.push_url,
    branch = target_branch,
    target_ref = result.target_ref,
    remote_head_runner = opts.remote_head_runner,
    timeout_ms = opts.timeout_ms,
  })
  if not remote_head.ok then
    add_checklist_item(
      result,
      "remote_sha",
      "Remote branch SHA",
      "unknown",
      "remote head check failed: " .. tostring(remote_head.error),
      "remote_head_check_failed"
    )
    return
  end
  if not remote_head.skipped and not remote_head.verified then
    add_checklist_item(
      result,
      "remote_sha",
      "Remote branch SHA",
      "block",
      "remote ref " .. result.target_ref .. " not found",
      "remote_branch_not_found"
    )
    return
  end

  local ls_remote_sha = (not remote_head.skipped) and remote_head.sha or nil
  local resolved_remote_sha = ls_remote_sha or api_branch_sha
  result.remote_ref_sha = resolved_remote_sha

  if ls_remote_sha and api_branch_sha and not ci_eq(ls_remote_sha, api_branch_sha) then
    add_checklist_item(
      result,
      "remote_sha",
      "Remote branch SHA",
      "block",
      string.format(
        "remote ref drifted (ls-remote %s != API %s)",
        pr_target.short_sha(ls_remote_sha),
        pr_target.short_sha(api_branch_sha)
      ),
      "remote_head_drifted"
    )
  elseif not resolved_remote_sha then
    add_checklist_item(
      result,
      "remote_sha",
      "Remote branch SHA",
      "unknown",
      "unable to verify current remote branch SHA",
      "remote_sha_unknown"
    )
  elseif not pr.head_sha then
    add_checklist_item(
      result,
      "remote_sha",
      "Remote branch SHA",
      "unknown",
      "PR head commit SHA is unknown",
      "pr_head_sha_unknown"
    )
  elseif not ci_eq(resolved_remote_sha, pr.head_sha) then
    add_checklist_item(
      result,
      "remote_sha",
      "Remote branch SHA",
      "block",
      string.format(
        "remote branch has new commits (%s != PR head %s)",
        pr_target.short_sha(resolved_remote_sha),
        pr_target.short_sha(pr.head_sha)
      ),
      "remote_branch_has_new_commits"
    )
  else
    add_checklist_item(
      result,
      "remote_sha",
      "Remote branch SHA",
      "pass",
      string.format("%s matches PR head", pr_target.short_sha(resolved_remote_sha))
    )
  end
end

---@param result table
---@param loc table
---@param pr table
---@param base_repo string|nil
---@param source_repo string|nil
---@param target_branch string
---@param opts table
local function check_open_pr_refs(result, loc, pr, base_repo, source_repo, target_branch, opts)
  local is_fork = source_repo ~= nil and base_repo ~= nil and not ci_eq(source_repo, base_repo)
  local head_query = target_branch
  if is_fork then
    local head_owner = source_repo:match("^([^/]+)/")
    if head_owner then
      head_query = head_owner .. ":" .. target_branch
    end
  end

  local open_refs = {}
  local seen_refs = {}
  local same_open = false
  local function add_ref(num)
    local key = tostring(num or "?")
    if not seen_refs[key] then
      seen_refs[key] = true
      table.insert(open_refs, num or "?")
    end
  end

  local head_res = pr_gh.pr_list(loc.root, {
    repo = base_repo,
    head = head_query,
    state = "open",
    timeout_ms = opts.timeout_ms,
  })
  if not head_res.ok then
    add_checklist_item(
      result,
      "open_prs",
      "Open PR references",
      "unknown",
      "unable to verify open PR references: " .. tostring(head_res.error),
      "open_pr_check_failed"
    )
    return
  end
  for _, item in ipairs(head_res.prs or {}) do
    local state = item.state or "OPEN"
    if state == "OPEN" and (not item.head_ref or item.head_ref == target_branch) then
      if pr.number and item.number == pr.number then
        same_open = true
      else
        add_ref(item.number)
      end
    end
  end

  local base_res = pr_gh.pr_list(loc.root, {
    repo = source_repo or base_repo,
    base = target_branch,
    state = "open",
    timeout_ms = opts.timeout_ms,
  })
  if not base_res.ok then
    add_checklist_item(
      result,
      "open_prs",
      "Open PR references",
      "unknown",
      "unable to verify open PR base references: " .. tostring(base_res.error),
      "open_pr_check_failed"
    )
    return
  end
  for _, item in ipairs(base_res.prs or {}) do
    local state = item.state or "OPEN"
    if state == "OPEN" and item.base_ref == target_branch then
      add_ref(item.number)
    end
  end

  if is_fork then
    local fork_res = pr_gh.pr_list(loc.root, {
      repo = source_repo,
      head = target_branch,
      state = "open",
      timeout_ms = opts.timeout_ms,
    })
    if not fork_res.ok then
      add_checklist_item(
        result,
        "open_prs",
        "Open PR references",
        "unknown",
        "unable to verify open fork PR references: " .. tostring(fork_res.error),
        "open_pr_check_failed"
      )
      return
    end
    for _, item in ipairs(fork_res.prs or {}) do
      local state = item.state or "OPEN"
      if state == "OPEN" and (not item.head_ref or item.head_ref == target_branch) then
        add_ref(item.number)
      end
    end
  end

  result.referencing_prs = open_refs
  if same_open then
    add_checklist_item(
      result,
      "open_prs",
      "Open PR references",
      "block",
      string.format("PR #%s is still OPEN", tostring(pr.number)),
      "open_pr_branch"
    )
  elseif #open_refs > 0 then
    local labels = {}
    for _, num in ipairs(open_refs) do
      table.insert(labels, "#" .. tostring(num))
    end
    add_checklist_item(
      result,
      "open_prs",
      "Open PR references",
      "block",
      "branch is referenced by open PR(s): " .. table.concat(labels, ", "),
      "referenced_by_open_pr"
    )
  else
    add_checklist_item(result, "open_prs", "Open PR references", "pass", "none")
  end
end

---@param ws_id? string
---@param opts? table
---@return table
function M.inspect_mark_ready(ws_id, opts)
  local result, ctx = load_delivery_context("mark_ready", ws_id, opts)
  if not ctx then
    return result
  end
  local loc, pr = ctx.loc, ctx.pr

  check_repo_alignment(result, loc, pr, ctx.resolved_repo)
  check_pr_state(result, pr, "mark_ready")

  if pr.draft == true then
    add_checklist_item(result, "draft", "Draft status", "pass", "Draft PR (ready to publish)")
  elseif pr.draft == false then
    add_checklist_item(
      result,
      "draft",
      "Draft status",
      "block",
      "PR is already marked ready for review",
      "pr_not_draft"
    )
  else
    add_checklist_item(
      result,
      "draft",
      "Draft status",
      "unknown",
      "Draft status is unknown",
      "pr_draft_unknown"
    )
  end

  if loc.branch and pr.head_ref and loc.branch ~= pr.head_ref then
    add_checklist_item(
      result,
      "branch",
      "Source branch",
      "block",
      string.format("local branch %s != PR head %s", loc.branch, pr.head_ref),
      "pr_branch_mismatch"
    )
  elseif pr.head_ref then
    add_checklist_item(
      result,
      "branch",
      "Source branch",
      "pass",
      string.format("%s -> %s", pr.head_ref, tostring(pr.base_ref or "?"))
    )
  else
    add_checklist_item(
      result,
      "branch",
      "Source branch",
      "unknown",
      "PR head branch is unknown",
      "source_branch_unknown"
    )
  end

  if not loc.head_sha then
    add_checklist_item(
      result,
      "head_sha",
      "Head commit",
      "block",
      "missing local HEAD commit",
      "no_head_commit"
    )
  elseif not pr.head_sha then
    add_checklist_item(
      result,
      "head_sha",
      "Head commit",
      "unknown",
      "PR head commit SHA is unknown",
      "remote_head_unknown"
    )
  elseif not ci_eq(loc.head_sha, pr.head_sha) then
    add_checklist_item(
      result,
      "head_sha",
      "Head commit",
      "block",
      string.format(
        "local HEAD %s != PR head %s",
        pr_target.short_sha(loc.head_sha),
        pr_target.short_sha(pr.head_sha)
      ),
      "head_sha_mismatch"
    )
  else
    add_checklist_item(
      result,
      "head_sha",
      "Head commit",
      "pass",
      string.format("local and PR head match @ %s", pr_target.short_sha(pr.head_sha))
    )
  end

  result.ok = #result.blockers == 0 and #result.unknowns == 0
  return result
end

---@param ws_id? string
---@param opts? table
---@return table
function M.inspect_merge(ws_id, opts)
  local result, ctx = load_delivery_context("merge", ws_id, opts)
  if not ctx then
    return result
  end
  local ws, loc, pr, resolved_repo = ctx.ws, ctx.loc, ctx.pr, ctx.resolved_repo

  check_repo_alignment(result, loc, pr, resolved_repo)
  check_pr_state(result, pr, "merge")

  if not pr.base_ref or not pr.head_ref then
    add_checklist_item(
      result,
      "refs",
      "Base / Head refs",
      "unknown",
      string.format("%s -> %s", tostring(pr.head_ref or "?"), tostring(pr.base_ref or "?")),
      "refs_unknown"
    )
  elseif loc.branch and loc.branch ~= pr.head_ref then
    add_checklist_item(
      result,
      "refs",
      "Base / Head refs",
      "block",
      string.format("local branch %s != PR head %s", loc.branch, pr.head_ref),
      "pr_branch_mismatch"
    )
  else
    add_checklist_item(
      result,
      "refs",
      "Base / Head refs",
      "pass",
      string.format("%s -> %s", pr.head_ref, pr.base_ref)
    )
  end

  if loc.dirty == nil then
    add_checklist_item(
      result,
      "working_tree",
      "Working tree",
      "unknown",
      "unable to inspect git working tree",
      "working_tree_unknown"
    )
  elseif loc.dirty == true then
    add_checklist_item(
      result,
      "working_tree",
      "Working tree",
      "block",
      "uncommitted changes present",
      "dirty_tree"
    )
  else
    add_checklist_item(result, "working_tree", "Working tree", "pass", "clean")
  end

  check_head_sync(result, loc, pr, ctx.opts)

  if pr.draft == false then
    add_checklist_item(result, "draft", "Draft status", "pass", "ready for review (non-draft)")
  elseif pr.draft == true then
    add_checklist_item(
      result,
      "draft",
      "Draft status",
      "block",
      "PR is still a Draft (mark ready first)",
      "pr_is_draft"
    )
  else
    add_checklist_item(
      result,
      "draft",
      "Draft status",
      "unknown",
      "Draft status is unknown",
      "pr_draft_unknown"
    )
  end

  local clean_merge_state = check_mergeability(result, pr)
  check_review_decision(result, pr, clean_merge_state)
  check_ci_checks(result, loc, pr, resolved_repo, clean_merge_state, ctx.opts)

  result.diff_stats = {
    changed_files = pr.changed_files,
    additions = pr.additions,
    deletions = pr.deletions,
  }
  if pr.changed_files ~= nil and pr.additions ~= nil and pr.deletions ~= nil then
    add_checklist_item(
      result,
      "diff_stats",
      "Diff stats",
      "info",
      string.format("%d files (+%d / -%d)", pr.changed_files, pr.additions, pr.deletions)
    )
  else
    add_checklist_item(result, "diff_stats", "Diff stats", "info", "unknown")
  end

  check_local_comments(result, ws.id)
  check_remote_threads(result, ws.id, pr, resolved_repo, ctx.opts)

  result.ok = #result.blockers == 0 and #result.unknowns == 0
  return result
end

---@param ws_id? string
---@param opts? table
---@return table
function M.inspect_reopen(ws_id, opts)
  local result, ctx = load_delivery_context("reopen", ws_id, opts)
  if not ctx then
    return result
  end
  local loc, pr = ctx.loc, ctx.pr

  check_repo_alignment(result, loc, pr, ctx.resolved_repo)
  check_pr_state(result, pr, "reopen")

  if not pr.head_ref or not pr.base_ref then
    add_checklist_item(
      result,
      "branch",
      "Source / Base branch",
      "unknown",
      string.format("%s -> %s", tostring(pr.head_ref or "?"), tostring(pr.base_ref or "?")),
      "source_branch_unknown"
    )
  elseif loc.branch and loc.branch ~= pr.head_ref then
    add_checklist_item(
      result,
      "branch",
      "Source / Base branch",
      "block",
      string.format("local branch %s != PR head %s", loc.branch, pr.head_ref),
      "pr_branch_mismatch"
    )
  else
    local remote_head = pr_gh.query_remote_head(loc.root, {
      remote = loc.remote,
      push_url = loc.push_url,
      branch = pr.head_ref,
      target_ref = pr_target.full_branch_ref(pr.head_ref),
      remote_head_runner = ctx.opts.remote_head_runner,
      timeout_ms = ctx.opts.timeout_ms,
    })
    if not remote_head.ok then
      add_checklist_item(
        result,
        "branch",
        "Source / Base branch",
        "unknown",
        "remote branch check failed: " .. tostring(remote_head.error),
        "source_branch_check_failed"
      )
    elseif not remote_head.skipped and not remote_head.verified then
      add_checklist_item(
        result,
        "branch",
        "Source / Base branch",
        "block",
        string.format("source branch %s no longer exists on remote", pr.head_ref),
        "source_branch_missing"
      )
    else
      if not remote_head.skipped then
        result.remote_ref_sha = remote_head.sha
      end
      add_checklist_item(
        result,
        "branch",
        "Source / Base branch",
        "pass",
        string.format("%s -> %s", pr.head_ref, pr.base_ref)
      )
    end
  end

  result.ok = #result.blockers == 0 and #result.unknowns == 0
  return result
end

---@param cwd string
---@param target_ref string
---@param current_ws_id string
---@param project_id string|nil
---@return { ok: boolean, worktrees: string[], error: string|nil }
local function find_other_worktrees_referencing_branch(cwd, target_ref, current_ws_id, project_id)
  local res = M.run_git_raw(cwd, { "worktree", "list", "--porcelain" })
  if not res.ok then
    return {
      ok = false,
      worktrees = {},
      error = util.non_empty(vim.trim(res.stderr)) or "git worktree list failed",
    }
  end

  local refs = {}
  local seen = {}
  local function add_wt(path)
    local norm = util.normalize_path(path)
    local key = norm and (util.is_windows() and norm:lower() or norm) or nil
    if norm and key and not util.path_eq(norm, cwd) and not seen[key] then
      seen[key] = true
      table.insert(refs, norm)
    end
  end

  local cur_path = nil
  local cur_branch = nil
  local function flush_stanza()
    if cur_path and cur_branch == target_ref then
      add_wt(cur_path)
    end
    cur_path = nil
    cur_branch = nil
  end

  for line in (res.stdout:gsub("\r\n", "\n") .. "\n"):gmatch("([^\n]*)\n") do
    if vim.trim(line) == "" then
      flush_stanza()
    elseif vim.startswith(line, "worktree ") then
      flush_stanza()
      cur_path = vim.trim(line:sub(10))
    elseif vim.startswith(line, "branch ") then
      cur_branch = vim.trim(line:sub(8))
    end
  end
  flush_stanza()

  local short_branch = target_ref:gsub("^refs/heads/", "")
  for _, other in ipairs(workspace.list()) do
    if
      other.id ~= current_ws_id
      and not other.archived
      and util.non_empty(other.root)
      and not util.path_eq(util.normalize_path(other.root), cwd)
      and (not project_id or not other.project_id or util.path_eq(
        util.normalize_path(other.project_id),
        project_id
      ))
      and other.branch == short_branch
    then
      add_wt(other.root)
    end
  end

  table.sort(refs)
  return { ok = true, worktrees = refs, error = nil }
end

---@param ws_id? string
---@param opts? table
---@return table
function M.inspect_delete_remote_branch(ws_id, opts)
  local result, ctx = load_delivery_context("delete_remote_branch", ws_id, opts)
  if not ctx then
    return result
  end
  local ws, loc, pr, base_repo = ctx.ws, ctx.loc, ctx.pr, ctx.resolved_repo
  local target_branch = ctx.explicit_branch or pr.head_ref or loc.branch
  result.branch = target_branch
  result.target_ref = pr_target.full_branch_ref(target_branch)

  local source_repo = util.non_empty(ctx.opts.source_repo) or pr.head_repo
  if not source_repo and pr.is_cross_repository == false then
    source_repo = base_repo
  end
  result.source_repo = source_repo

  local push_repo = pr_gh.parse_repo_slug(loc.push_url) or pr_gh.parse_repo_slug(loc.remote_url)
  if not source_repo then
    add_checklist_item(
      result,
      "source_repo",
      "Source repo",
      "unknown",
      "unable to determine actual source repository",
      "source_repo_unknown"
    )
  elseif push_repo and not ci_eq(push_repo, source_repo) then
    add_checklist_item(
      result,
      "source_repo",
      "Source repo",
      "block",
      string.format(
        "remote %s points to %s, expected source repo %s",
        tostring(loc.remote),
        push_repo,
        source_repo
      ),
      "source_repo_remote_mismatch"
    )
  else
    add_checklist_item(
      result,
      "source_repo",
      "Source repo",
      "pass",
      string.format("%s via %s", source_repo, tostring(loc.remote))
    )
  end

  if not target_branch or not result.target_ref then
    add_checklist_item(
      result,
      "ref",
      "Remote ref",
      "unknown",
      "unable to resolve branch ref",
      "source_branch_unknown"
    )
    return result
  elseif pr.head_ref and target_branch ~= pr.head_ref then
    add_checklist_item(
      result,
      "ref",
      "Remote ref",
      "block",
      string.format("target branch %s != PR head %s", target_branch, pr.head_ref),
      "pr_branch_mismatch"
    )
  else
    add_checklist_item(result, "ref", "Remote ref", "pass", result.target_ref)
  end

  check_pr_state(result, pr, "delete_remote_branch")

  local repo_res = pr_gh.repo_view(loc.root, {
    repo = source_repo,
    timeout_ms = ctx.opts.timeout_ms,
  })
  local repo_default_branch = repo_res.ok and repo_res.repo and repo_res.repo.default_branch or nil
  local is_default_branch = DEFAULT_BRANCH_NAMES[target_branch] == true
    or (repo_default_branch ~= nil and target_branch == repo_default_branch)
    or (loc.remote_default_branch ~= nil and target_branch == loc.remote_default_branch)
    or (pr.base_ref ~= nil and target_branch == pr.base_ref)

  if is_default_branch then
    add_checklist_item(
      result,
      "default_branch",
      "Default branch guard",
      "block",
      string.format("refusing to delete default/base branch %s", target_branch),
      "default_branch"
    )
  elseif not repo_res.ok or not repo_default_branch then
    add_checklist_item(
      result,
      "default_branch",
      "Default branch guard",
      "unknown",
      "unable to verify repository default branch",
      "repo_default_branch_unknown"
    )
  else
    add_checklist_item(
      result,
      "default_branch",
      "Default branch guard",
      "pass",
      string.format("not default branch (%s)", repo_default_branch)
    )
  end

  local api_branch_sha = check_branch_protection(result, loc, source_repo, target_branch, ctx.opts)
  check_remote_branch_sha(result, loc, pr, target_branch, api_branch_sha, ctx.opts)
  check_open_pr_refs(result, loc, pr, base_repo, source_repo, target_branch, ctx.opts)

  local wt_check =
    find_other_worktrees_referencing_branch(loc.root, result.target_ref, ws.id, loc.project_id)
  if not wt_check.ok then
    add_checklist_item(
      result,
      "worktrees",
      "Worktree references",
      "unknown",
      "unable to verify worktrees: " .. tostring(wt_check.error),
      "worktree_check_failed"
    )
  elseif #wt_check.worktrees > 0 then
    result.referencing_worktrees = wt_check.worktrees
    add_checklist_item(
      result,
      "worktrees",
      "Worktree references",
      "block",
      "branch is checked out in other worktree(s): " .. table.concat(wt_check.worktrees, ", "),
      "referenced_by_worktree"
    )
  else
    result.referencing_worktrees = {}
    add_checklist_item(result, "worktrees", "Worktree references", "pass", "no other worktrees")
  end

  result.ok = #result.blockers == 0 and #result.unknowns == 0
  return result
end

return M
