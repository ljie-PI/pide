--- PR preflight checks: git state, dirty tree, upstream/push, base sync/conflicts, and `gh`.
local pr_gh = require("pide.pr.gh")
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

  local candidates = {}
  if repo and util.non_empty(repo.default_branch) then
    table.insert(candidates, "origin/" .. repo.default_branch)
    table.insert(candidates, repo.default_branch)
  end

  local origin_head =
    M.run_git_raw(cwd, { "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD" })
  if origin_head.ok then
    local ref = util.non_empty(vim.trim(origin_head.stdout))
    if ref then
      table.insert(candidates, ref)
    end
  end

  for _, name in ipairs({ "origin/main", "origin/master", "main", "master" }) do
    table.insert(candidates, name)
  end
  if ws and util.non_empty(ws.base_ref) then
    table.insert(candidates, ws.base_ref)
  end

  local seen = {}
  for _, candidate in ipairs(candidates) do
    if not seen[candidate] then
      seen[candidate] = true
      local sha = M.resolve_commit_sha(cwd, candidate)
      if sha then
        return candidate, sha
      end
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

  local inside = M.run_git_raw(cwd, { "rev-parse", "--is-inside-work-tree" })
  if not inside.ok or vim.trim(inside.stdout) ~= "true" then
    table.insert(result.blockers, "not_git_repo")
    result.target = M.extract_target_snapshot(result)
    return result
  end

  local head_sha = M.resolve_commit_sha(cwd, "HEAD")
  if head_sha then
    result.head_ref = head_sha
    result.head_sha = head_sha
  else
    table.insert(result.blockers, "no_head_commit")
  end

  local branch_res = M.run_git_raw(cwd, { "symbolic-ref", "--quiet", "--short", "HEAD" })
  if branch_res.ok and util.non_empty(vim.trim(branch_res.stdout)) then
    result.branch = vim.trim(branch_res.stdout)
    result.target_ref = pr_target.full_branch_ref(result.branch)
  else
    table.insert(result.blockers, "detached_head")
  end

  local status_res = M.run_git_raw(cwd, { "status", "--porcelain" })
  if status_res.ok and vim.trim(status_res.stdout) ~= "" then
    result.dirty = true
    table.insert(result.blockers, "dirty_tree")
  end

  local upstream_res =
    M.run_git_raw(cwd, { "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}" })
  if upstream_res.ok and util.non_empty(vim.trim(upstream_res.stdout)) then
    result.upstream = vim.trim(upstream_res.stdout)
    local ahead_up = M.run_git_raw(cwd, { "rev-list", "--count", result.upstream .. "..HEAD" })
    local unpushed_count = ahead_up.ok and tonumber(vim.trim(ahead_up.stdout)) or 0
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

  result.remote = pr_gh.resolve_remote(cwd, result.branch, result.upstream, opts.remote)
  result.push_url = pr_gh.resolve_push_url(cwd, result.remote)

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

return M
