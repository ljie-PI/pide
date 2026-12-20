--- PR preflight checks: git state, dirty tree, upstream/push, base sync/conflicts, and `gh`.
local pr_gh = require("pide.pr.gh")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

---@class PidePrPreflightOpts
---@field base_ref? string

---@class PidePrPreflightResult
---@field ok boolean
---@field blockers string[]
---@field warnings string[]
---@field base_ref string|nil
---@field head_ref string|nil
---@field branch string|nil
---@field upstream string|nil
---@field dirty boolean
---@field unpushed boolean
---@field has_conflicts boolean
---@field ahead integer
---@field behind integer
---@field repo { nameWithOwner?: string, default_branch?: string, url?: string }|nil

---@param cwd string
---@param args string[]
---@return { ok: boolean, code: integer, stdout: string, stderr: string }
local function run_git_raw(cwd, args)
  local cmd = { "git", "-C", cwd }
  for _, arg in ipairs(args) do
    table.insert(cmd, arg)
  end
  local res = vim.system(cmd, { text = true }):wait()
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
local function resolve_commit_sha(cwd, ref)
  if type(ref) ~= "string" or vim.trim(ref) == "" then
    return nil
  end
  local res = run_git_raw(cwd, { "rev-parse", "--verify", vim.trim(ref) .. "^{commit}" })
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
    local sha = resolve_commit_sha(cwd, explicit)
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
    run_git_raw(cwd, { "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD" })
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
      local sha = resolve_commit_sha(cwd, candidate)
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
---@return boolean
local function has_merge_conflicts(cwd, base_sha, head_sha)
  local res =
    run_git_raw(cwd, { "merge-tree", "--write-tree", "--no-messages", base_sha, head_sha })
  if res.code == 0 then
    return false
  end
  if res.code == 1 then
    return true
  end
  -- Git < 2.38 does not support `--write-tree`; fall back to 3-way merge-tree output scanning.
  if res.code == 129 then
    local mb = run_git_raw(cwd, { "merge-base", base_sha, head_sha })
    local mb_sha = mb.ok and util.non_empty(vim.trim(mb.stdout)) or nil
    if not mb_sha then
      return true
    end
    local legacy = run_git_raw(cwd, { "merge-tree", mb_sha, base_sha, head_sha })
    if not legacy.ok then
      return true
    end
    return legacy.stdout:find("changed in both", 1, true) ~= nil
      or legacy.stdout:find("<<<<<<<", 1, true) ~= nil
  end
  return true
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
    base_ref = nil,
    head_ref = nil,
    branch = nil,
    upstream = nil,
    dirty = false,
    unpushed = false,
    has_conflicts = false,
    ahead = 0,
    behind = 0,
    repo = nil,
  }

  local ws, ws_err = workspace.resolve(ws_id)
  if not ws then
    table.insert(result.blockers, ws_id ~= nil and ws_err or "no_workspace")
    return result
  end

  local cwd = ws.root
  local inside = run_git_raw(cwd, { "rev-parse", "--is-inside-work-tree" })
  if not inside.ok or vim.trim(inside.stdout) ~= "true" then
    table.insert(result.blockers, "not_git_repo")
    return result
  end

  local head_sha = resolve_commit_sha(cwd, "HEAD")
  if head_sha then
    result.head_ref = head_sha
  else
    table.insert(result.blockers, "no_head_commit")
  end

  local branch_res = run_git_raw(cwd, { "symbolic-ref", "--quiet", "--short", "HEAD" })
  if branch_res.ok and util.non_empty(vim.trim(branch_res.stdout)) then
    result.branch = vim.trim(branch_res.stdout)
  else
    table.insert(result.blockers, "detached_head")
  end

  local status_res = run_git_raw(cwd, { "status", "--porcelain" })
  if status_res.ok and vim.trim(status_res.stdout) ~= "" then
    result.dirty = true
    table.insert(result.blockers, "dirty_tree")
  end

  local upstream_res =
    run_git_raw(cwd, { "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}" })
  if upstream_res.ok and util.non_empty(vim.trim(upstream_res.stdout)) then
    result.upstream = vim.trim(upstream_res.stdout)
    local ahead_up = run_git_raw(cwd, { "rev-list", "--count", result.upstream .. "..HEAD" })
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

  local auth = pr_gh.check_auth(cwd)
  if not auth.ok then
    table.insert(result.blockers, auth.not_found and "gh_unavailable" or "gh_auth")
  else
    local repo_res = pr_gh.repo_view(cwd)
    if not repo_res.ok then
      table.insert(result.blockers, repo_res.not_found and "gh_unavailable" or "gh_repo")
    else
      result.repo = repo_res.repo
    end
  end

  local base_ref, base_sha = M.resolve_base_ref(cwd, ws, opts, result.repo)
  result.base_ref = base_ref
  if not base_sha then
    table.insert(result.blockers, "missing_base_ref")
  elseif result.head_ref then
    local counts_res = run_git_raw(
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
      if has_merge_conflicts(cwd, base_sha, result.head_ref) then
        result.has_conflicts = true
        table.insert(result.blockers, "base_conflict")
      elseif result.behind > 0 then
        table.insert(result.warnings, "base_behind")
      end
    end
  end

  result.ok = #result.blockers == 0
  return result
end

return M
