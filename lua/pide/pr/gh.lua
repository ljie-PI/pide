--- Thin `gh` CLI, git push, and compare URL helpers over `pide.process` with injectable runners.
local process = require("pide.process")
local util = require("pide.util")

local M = {}

local DEFAULT_TIMEOUT_MS = 15000

---@class PideGhRunOpts
---@field cwd? string
---@field env? table<string, string>
---@field timeout_ms? integer

---@class PideGhResult
---@field ok boolean
---@field code integer
---@field stdout string
---@field stderr string
---@field error string|nil
---@field not_found boolean
---@field timed_out boolean
---@field unknown_outcome boolean

---@type (fun(args: string[], opts: PideGhRunOpts): table)|nil
local custom_runner = nil

---@type (fun(args: string[], opts: PideGitPushOpts): table)|nil
local custom_push_runner = nil

---@type (fun(args: string[], opts: PideGitRemoteHeadOpts): table)|nil
local custom_remote_head_runner = nil

local UNKNOWN_TRANSPORT_PATTERNS = {
  "timed out",
  "timeout",
  "deadline exceeded",
  "unexpected eof",
  "connection reset",
  "broken pipe",
  "connection closed",
  "tls handshake",
  "502 bad gateway",
  "503 service unavailable",
  "504 gateway timeout",
  "transport error",
  "network error",
}

---@param res table|nil
---@return boolean
function M.is_unknown_transport_error(res)
  if type(res) ~= "table" or res.ok == true then
    return false
  end
  if res.timed_out == true or res.unknown_outcome == true then
    return true
  end
  local combined = string.lower(
    tostring(res.error or "")
      .. "\n"
      .. tostring(res.stderr or "")
      .. "\n"
      .. tostring(res.stdout or "")
  )
  for _, pat in ipairs(UNKNOWN_TRANSPORT_PATTERNS) do
    if combined:find(pat, 1, true) then
      return true
    end
  end
  return false
end

---@param raw any
---@return PideGhResult
local function normalize_result(raw)
  if type(raw) ~= "table" then
    return {
      ok = false,
      code = -1,
      stdout = "",
      stderr = "",
      error = tostring(raw or "gh runner returned invalid result"),
      not_found = false,
      timed_out = false,
      unknown_outcome = false,
    }
  end
  local code = tonumber(raw.code)
  local ok = raw.ok
  if ok == nil then
    ok = code == 0
  else
    ok = ok == true
  end
  if code == nil then
    code = ok and 0 or 1
  end
  local stdout = type(raw.stdout) == "string" and raw.stdout or ""
  local stderr = type(raw.stderr) == "string" and raw.stderr or ""
  local err = util.non_empty(raw.error)
  if not ok and not err then
    err = util.non_empty(vim.trim(stderr))
      or util.non_empty(vim.trim(stdout))
      or ("gh exited with code " .. tostring(code))
  end
  local not_found = raw.not_found == true or code == 127
  local timed_out = raw.timed_out == true
  local normalized = {
    ok = ok,
    code = code,
    stdout = stdout,
    stderr = stderr,
    error = err,
    not_found = not_found,
    timed_out = timed_out,
    unknown_outcome = raw.unknown_outcome == true or timed_out,
  }
  if not ok and not normalized.unknown_outcome then
    normalized.unknown_outcome = M.is_unknown_transport_error(normalized)
  end
  return normalized
end

---@param fn (fun(args: string[], opts: PideGhRunOpts): table)|nil
function M.set_runner(fn)
  assert(fn == nil or type(fn) == "function", "gh runner must be a function or nil")
  custom_runner = fn
end

---@class PideGitPushOpts
---@field cwd? string
---@field remote? string
---@field push_url? string
---@field target? string
---@field branch? string
---@field head_sha? string
---@field target_ref? string
---@field refspec? string
---@field push_runner? fun(args: string[], opts: PideGitPushOpts): table
---@field timeout_ms? integer

---@class PideGitRemoteHeadOpts
---@field cwd? string
---@field remote? string
---@field push_url? string
---@field target? string
---@field branch? string
---@field target_ref? string
---@field push_was_mocked? boolean
---@field remote_head_runner? fun(args: string[], opts: PideGitRemoteHeadOpts): table
---@field timeout_ms? integer

---@param fn (fun(args: string[], opts: PideGitPushOpts): table)|nil
function M.set_push_runner(fn)
  assert(fn == nil or type(fn) == "function", "git push runner must be a function or nil")
  custom_push_runner = fn
end

---@param fn (fun(args: string[], opts: PideGitRemoteHeadOpts): table)|nil
function M.set_remote_head_runner(fn)
  assert(fn == nil or type(fn) == "function", "remote head runner must be a function or nil")
  custom_remote_head_runner = fn
end

---@return boolean
function M.has_custom_push_runner()
  return custom_push_runner ~= nil
end

function M.reset()
  custom_runner = nil
  custom_push_runner = nil
  custom_remote_head_runner = nil
end

---@param args string[]
---@param opts? PideGhRunOpts
---@return PideGhResult
function M.run(args, opts)
  assert(type(args) == "table", "gh args must be a list of strings")
  opts = opts or {}
  local run_opts = {
    cwd = util.non_empty(opts.cwd) or vim.fn.getcwd(),
    env = opts.env,
    timeout_ms = tonumber(opts.timeout_ms) or DEFAULT_TIMEOUT_MS,
  }

  if custom_runner then
    local ok_call, res = pcall(custom_runner, vim.list_slice(args), run_opts)
    if not ok_call then
      return normalize_result({ ok = false, code = -1, error = tostring(res) })
    end
    return normalize_result(res)
  end

  local cmd = { "gh" }
  for _, arg in ipairs(args) do
    table.insert(cmd, tostring(arg))
  end
  local plan, resolve_err = process.resolve_command(cmd)
  if not plan then
    return {
      ok = false,
      code = 127,
      stdout = "",
      stderr = "",
      error = resolve_err or "gh executable not found",
      not_found = true,
      timed_out = false,
      unknown_outcome = false,
    }
  end

  local stdout_chunks = {}
  local stderr_chunks = {}
  local done = false
  local exit_code = -1

  local handle, spawn_err = process.spawn(plan, {
    cwd = run_opts.cwd,
    env = run_opts.env,
    stdin = false,
    text = true,
    stdout = function(_, data)
      if type(data) == "string" and data ~= "" then
        table.insert(stdout_chunks, data)
      end
    end,
    stderr = function(_, data)
      if type(data) == "string" and data ~= "" then
        table.insert(stderr_chunks, data)
      end
    end,
    on_exit = function(res)
      exit_code = (res and tonumber(res.code)) or -1
      done = true
    end,
  })
  if not handle then
    return {
      ok = false,
      code = -1,
      stdout = "",
      stderr = "",
      error = spawn_err or "failed to spawn gh",
      not_found = false,
      timed_out = false,
      unknown_outcome = false,
    }
  end

  local finished = vim.wait(run_opts.timeout_ms, function()
    return done
  end, 10)
  if not finished then
    process.stop(handle, { grace_ms = 50, term_ms = 100, wait_ms = 100 })
    return {
      ok = false,
      code = -1,
      stdout = table.concat(stdout_chunks),
      stderr = table.concat(stderr_chunks),
      error = "gh command timed out",
      not_found = false,
      timed_out = true,
      unknown_outcome = true,
    }
  end

  local stdout = table.concat(stdout_chunks)
  local stderr = table.concat(stderr_chunks)
  return normalize_result({
    ok = exit_code == 0,
    code = exit_code,
    stdout = stdout,
    stderr = stderr,
  })
end

---@param cwd string
---@return PideGhResult
function M.check_auth(cwd)
  return M.run({ "auth", "status" }, { cwd = cwd })
end

---@class PideGhRepoInfo
---@field nameWithOwner? string
---@field default_branch? string
---@field url? string

---@class PideGhRepoViewResult
---@field ok boolean
---@field repo PideGhRepoInfo|nil
---@field error string|nil
---@field not_found boolean

---@param cwd string
---@return PideGhRepoViewResult
function M.repo_view(cwd)
  local res = M.run(
    { "repo", "view", "--json", "nameWithOwner,defaultBranchRef,url" },
    { cwd = cwd }
  )
  if not res.ok then
    return {
      ok = false,
      repo = nil,
      error = res.error,
      not_found = res.not_found,
    }
  end
  local repo = nil
  local trimmed = vim.trim(res.stdout or "")
  if trimmed ~= "" then
    local ok_json, decoded = pcall(vim.json.decode, trimmed)
    if ok_json and type(decoded) == "table" then
      local default_branch = nil
      if type(decoded.defaultBranchRef) == "table" then
        default_branch = util.non_empty(decoded.defaultBranchRef.name)
      elseif type(decoded.default_branch) == "string" then
        default_branch = util.non_empty(decoded.default_branch)
      end
      repo = {
        nameWithOwner = util.non_empty(decoded.nameWithOwner),
        default_branch = default_branch,
        url = util.non_empty(decoded.url),
      }
    end
  end
  return {
    ok = true,
    repo = repo,
    error = nil,
    not_found = false,
  }
end

---@param text string|nil
---@return string|nil
local function extract_url(text)
  if type(text) ~= "string" then
    return nil
  end
  local last = nil
  for url in text:gmatch("https?://%S+") do
    last = url
  end
  return last
end

---@class PideGhPrCreateOpts
---@field repo? string
---@field base string
---@field head string
---@field title string
---@field body string
---@field draft? boolean
---@field timeout_ms? integer

---@class PideGhPrCreateResult
---@field ok boolean
---@field url string|nil
---@field code integer
---@field stdout string
---@field stderr string
---@field error string|nil
---@field not_found boolean
---@field timed_out boolean
---@field unknown_outcome boolean

---@param cwd string
---@param opts PideGhPrCreateOpts
---@return PideGhPrCreateResult
function M.pr_create(cwd, opts)
  assert(type(opts) == "table", "pr_create opts must be a table")
  local args = {
    "pr",
    "create",
  }
  if util.non_empty(opts.repo) then
    table.insert(args, "--repo")
    table.insert(args, tostring(opts.repo))
  end
  for _, item in ipairs({
    "--base",
    tostring(opts.base),
    "--head",
    tostring(opts.head),
    "--title",
    tostring(opts.title),
    "--body",
    tostring(opts.body or ""),
  }) do
    table.insert(args, item)
  end
  if opts.draft == true then
    table.insert(args, "--draft")
  end
  local res = M.run(args, { cwd = cwd, timeout_ms = opts.timeout_ms })
  local url = res.ok and extract_url(res.stdout) or nil
  if res.ok and not url then
    url = util.non_empty(vim.trim(res.stdout or ""))
  end
  return {
    ok = res.ok,
    url = url,
    code = res.code,
    stdout = res.stdout,
    stderr = res.stderr,
    error = res.error,
    not_found = res.not_found,
    timed_out = res.timed_out,
    unknown_outcome = res.unknown_outcome,
  }
end

---@param url string|nil
---@return { repo: string, number: integer, host: string }|nil
function M.parse_pr_url(url)
  local trimmed = util.non_empty(url and vim.trim(url) or nil)
  if not trimmed then
    return nil
  end
  local host, owner, name, num = trimmed:match("^https?://([^/%s]+)/([^/%s]+)/([^/%s]+)/pull/(%d+)")
  if not host or not owner or not name or not num then
    return nil
  end
  return {
    host = host,
    repo = owner .. "/" .. name,
    number = tonumber(num),
  }
end

---@param item table
---@return table
local function normalize_pr_record(item)
  local url = util.non_empty(item.url)
  local parsed = M.parse_pr_url(url)
  local repo = nil
  if type(item.baseRepository) == "table" then
    repo = util.non_empty(item.baseRepository.nameWithOwner)
  end
  if not repo and parsed then
    repo = parsed.repo
  end
  local draft = nil
  if item.isDraft ~= nil then
    draft = item.isDraft == true
  end
  return {
    number = tonumber(item.number) or (parsed and parsed.number) or nil,
    url = url,
    state = util.non_empty(item.state),
    head_ref = util.non_empty(item.headRefName),
    head_sha = util.non_empty(item.headRefOid),
    base_ref = util.non_empty(item.baseRefName),
    draft = draft,
    title = util.non_empty(item.title),
    repo = repo,
  }
end

---@class PideGhPrListOpts
---@field repo? string
---@field head? string
---@field base? string
---@field state? string
---@field timeout_ms? integer

---@param cwd string
---@param opts? PideGhPrListOpts
---@return { ok: boolean, prs: table[], error: string|nil, not_found: boolean }
function M.pr_list(cwd, opts)
  opts = opts or {}
  local args = { "pr", "list" }
  if util.non_empty(opts.repo) then
    table.insert(args, "--repo")
    table.insert(args, tostring(opts.repo))
  end
  if util.non_empty(opts.head) then
    table.insert(args, "--head")
    table.insert(args, tostring(opts.head))
  end
  if util.non_empty(opts.base) then
    table.insert(args, "--base")
    table.insert(args, tostring(opts.base))
  end
  table.insert(args, "--state")
  table.insert(args, util.non_empty(opts.state) or "all")
  table.insert(args, "--json")
  table.insert(args, "number,url,state,headRefName,headRefOid,baseRefName,isDraft,title")

  local res = M.run(args, { cwd = cwd, timeout_ms = opts.timeout_ms })
  if not res.ok then
    return { ok = false, prs = {}, error = res.error, not_found = res.not_found }
  end
  local trimmed = vim.trim(res.stdout or "")
  if trimmed == "" then
    return { ok = true, prs = {}, error = nil, not_found = false }
  end
  local ok_json, decoded = pcall(vim.json.decode, trimmed)
  if not ok_json or type(decoded) ~= "table" then
    return {
      ok = false,
      prs = {},
      error = "failed to decode gh pr list JSON",
      not_found = false,
    }
  end
  local prs = {}
  for _, item in ipairs(decoded) do
    if type(item) == "table" then
      table.insert(prs, normalize_pr_record(item))
    end
  end
  return { ok = true, prs = prs, error = nil, not_found = false }
end

---@param cwd string
---@param ref_or_url string
---@param opts? { repo?: string, timeout_ms?: integer }
---@return { ok: boolean, pr: table|nil, error: string|nil, not_found: boolean }
function M.pr_view(cwd, ref_or_url, opts)
  opts = opts or {}
  local args = { "pr", "view", tostring(ref_or_url) }
  if util.non_empty(opts.repo) and not tostring(ref_or_url):match("^https?://") then
    table.insert(args, "--repo")
    table.insert(args, tostring(opts.repo))
  end
  table.insert(args, "--json")
  table.insert(
    args,
    "number,url,state,headRefName,headRefOid,baseRefName,isDraft,title,baseRepository"
  )

  local res = M.run(args, { cwd = cwd, timeout_ms = opts.timeout_ms })
  if not res.ok then
    return { ok = false, pr = nil, error = res.error, not_found = res.not_found }
  end
  local trimmed = vim.trim(res.stdout or "")
  if trimmed == "" then
    return { ok = false, pr = nil, error = "empty gh pr view output", not_found = false }
  end
  local ok_json, decoded = pcall(vim.json.decode, trimmed)
  if not ok_json or type(decoded) ~= "table" then
    return {
      ok = false,
      pr = nil,
      error = "failed to decode gh pr view JSON",
      not_found = false,
    }
  end
  return { ok = true, pr = normalize_pr_record(decoded), error = nil, not_found = false }
end

---@param cwd string
---@param remote string|nil
---@return string|nil
function M.resolve_push_url(cwd, remote)
  local name = util.non_empty(remote and vim.trim(remote) or nil)
  if not name then
    return nil
  end
  local out = util.run_git(cwd, { "remote", "get-url", "--push", name })
  if type(out) ~= "string" then
    return nil
  end
  return util.non_empty(vim.trim(out))
end

---@param stdout string|nil
---@param target_ref string
---@return string|nil
local function parse_ls_remote_sha(stdout, target_ref)
  if type(stdout) ~= "string" then
    return nil
  end
  for line in stdout:gmatch("[^\r\n]+") do
    local sha, ref = line:match("^([0-9a-fA-F]+)%s+(%S+)$")
    if sha and ref == target_ref then
      return sha:lower()
    end
  end
  return nil
end

--- Push a pinned commit SHA to a full remote branch ref without force.
---@param cwd string
---@param opts PideGitPushOpts
---@return PideGhResult
function M.git_push(cwd, opts)
  assert(type(opts) == "table", "git_push opts must be a table")
  local head_sha = util.non_empty(opts.head_sha and vim.trim(opts.head_sha) or nil)
  local branch = util.non_empty(opts.branch and vim.trim(opts.branch) or nil)
  local target_ref = util.non_empty(opts.target_ref and vim.trim(opts.target_ref) or nil)
    or (branch and ("refs/heads/" .. branch) or nil)
  local remote = util.non_empty(opts.remote and vim.trim(opts.remote) or nil)
  local push_url = util.non_empty(opts.push_url and vim.trim(opts.push_url) or nil)
  local target = push_url or remote

  if not target then
    return normalize_result({ ok = false, code = -1, error = "missing_push_target" })
  end
  if not head_sha or head_sha:find("[%s:+]") then
    return normalize_result({ ok = false, code = -1, error = "invalid_push_head_sha" })
  end
  if
    not target_ref
    or not vim.startswith(target_ref, "refs/heads/")
    or target_ref:find("[%s:+]")
  then
    return normalize_result({ ok = false, code = -1, error = "invalid_push_target_ref" })
  end

  local refspec = string.format("%s:%s", head_sha, target_ref)
  local args = { "push", target, refspec }
  local run_opts = {
    cwd = util.non_empty(cwd) or vim.fn.getcwd(),
    remote = remote,
    push_url = push_url,
    target = target,
    branch = branch,
    head_sha = head_sha,
    target_ref = target_ref,
    refspec = refspec,
    timeout_ms = tonumber(opts.timeout_ms) or DEFAULT_TIMEOUT_MS,
  }

  local runner = type(opts.push_runner) == "function" and opts.push_runner or custom_push_runner
  if runner then
    local ok_call, res = pcall(runner, vim.list_slice(args), run_opts)
    if not ok_call then
      return normalize_result({ ok = false, code = -1, error = tostring(res) })
    end
    return normalize_result(res)
  end

  local cmd = { "git", "-C", run_opts.cwd }
  for _, arg in ipairs(args) do
    table.insert(cmd, arg)
  end
  local res = vim.system(cmd, { text = true }):wait(run_opts.timeout_ms)
  return normalize_result({
    ok = res.code == 0,
    code = res.code or -1,
    stdout = res.stdout or "",
    stderr = res.stderr or "",
  })
end

---@class PideGitRemoteHeadResult
---@field ok boolean
---@field sha string|nil
---@field verified boolean
---@field skipped boolean
---@field reason? string
---@field error string|nil

--- Re-check remote branch head SHA against the verified push target.
---@param cwd string
---@param opts PideGitRemoteHeadOpts
---@return PideGitRemoteHeadResult
function M.query_remote_head(cwd, opts)
  assert(type(opts) == "table", "query_remote_head opts must be a table")
  local branch = util.non_empty(opts.branch and vim.trim(opts.branch) or nil)
  local target_ref = util.non_empty(opts.target_ref and vim.trim(opts.target_ref) or nil)
    or (branch and ("refs/heads/" .. branch) or nil)
  local remote = util.non_empty(opts.remote and vim.trim(opts.remote) or nil)
  local push_url = util.non_empty(opts.push_url and vim.trim(opts.push_url) or nil)
  local target = util.non_empty(opts.target and vim.trim(opts.target) or nil) or push_url or remote

  if not target or not target_ref then
    return {
      ok = false,
      sha = nil,
      verified = false,
      skipped = false,
      error = "missing_remote_head_target",
    }
  end

  local args = { "ls-remote", "--heads", target, target_ref }
  local run_opts = {
    cwd = util.non_empty(cwd) or vim.fn.getcwd(),
    remote = remote,
    push_url = push_url,
    target = target,
    branch = branch,
    target_ref = target_ref,
    timeout_ms = tonumber(opts.timeout_ms) or DEFAULT_TIMEOUT_MS,
  }

  local runner = type(opts.remote_head_runner) == "function" and opts.remote_head_runner
    or custom_remote_head_runner
  if runner then
    local ok_call, raw = pcall(runner, vim.list_slice(args), run_opts)
    if not ok_call then
      return {
        ok = false,
        sha = nil,
        verified = false,
        skipped = false,
        error = tostring(raw),
      }
    end
    local norm = normalize_result(raw)
    if not norm.ok then
      return {
        ok = false,
        sha = nil,
        verified = false,
        skipped = false,
        error = norm.error,
      }
    end
    local explicit_sha = type(raw) == "table" and util.non_empty(raw.sha) or nil
    local sha = explicit_sha and vim.trim(explicit_sha):lower()
      or parse_ls_remote_sha(norm.stdout, target_ref)
    return {
      ok = true,
      sha = sha,
      verified = sha ~= nil,
      skipped = false,
      error = nil,
    }
  end

  local is_local_dir = vim.fn.isdirectory(target) == 1
  local in_mock_mode = custom_runner ~= nil
    or custom_push_runner ~= nil
    or opts.push_was_mocked == true
  -- Never issue real network ls-remote calls while test doubles are active.
  if in_mock_mode and (not is_local_dir or opts.push_was_mocked == true) then
    return {
      ok = true,
      sha = nil,
      verified = false,
      skipped = true,
      reason = "mock_mode_without_remote_head_runner",
      error = nil,
    }
  end

  local cmd = { "git", "-C", run_opts.cwd }
  for _, arg in ipairs(args) do
    table.insert(cmd, arg)
  end
  local res = vim.system(cmd, { text = true }):wait(run_opts.timeout_ms)
  local norm = normalize_result({
    ok = res.code == 0,
    code = res.code or -1,
    stdout = res.stdout or "",
    stderr = res.stderr or "",
  })
  if not norm.ok then
    return {
      ok = false,
      sha = nil,
      verified = false,
      skipped = false,
      error = norm.error,
    }
  end
  local sha = parse_ls_remote_sha(norm.stdout, target_ref)
  return {
    ok = true,
    sha = sha,
    verified = sha ~= nil,
    skipped = false,
    error = nil,
  }
end

---@param cwd string
---@param branch string|nil
---@param upstream string|nil
---@param explicit_remote? string
---@return string
function M.resolve_remote(cwd, branch, upstream, explicit_remote)
  if util.non_empty(explicit_remote) then
    return vim.trim(explicit_remote)
  end
  if util.non_empty(branch) then
    local cfg = util.run_git(cwd, { "config", "--get", "branch." .. branch .. ".remote" })
    if util.non_empty(cfg and vim.trim(cfg) or nil) then
      return vim.trim(cfg)
    end
  end
  if util.non_empty(upstream) then
    local from_up = upstream:match("^([^/]+)/")
    if util.non_empty(from_up) then
      return from_up
    end
  end
  local remotes_raw = util.run_git(cwd, { "remote" })
  if type(remotes_raw) == "string" and vim.trim(remotes_raw) ~= "" then
    local first = nil
    for line in remotes_raw:gmatch("[^\r\n]+") do
      local name = vim.trim(line)
      if name == "origin" then
        return "origin"
      end
      if not first and name ~= "" then
        first = name
      end
    end
    if first then
      return first
    end
  end
  return "origin"
end

---@param base_ref string|nil
---@param remote string|nil
---@param cwd? string
---@return string|nil
function M.normalize_base_branch(base_ref, remote, cwd)
  local trimmed = util.non_empty(base_ref and vim.trim(base_ref) or nil)
  if not trimmed then
    return nil
  end
  if trimmed:match("^refs/remotes/[^/]+/") then
    return util.non_empty((trimmed:gsub("^refs/remotes/[^/]+/", "")))
  end
  if trimmed:match("^refs/heads/") then
    return util.non_empty((trimmed:gsub("^refs/heads/", "")))
  end
  if not trimmed:find("/", 1, true) then
    return trimmed
  end

  local function strip_remote_prefix(name)
    local clean = util.non_empty(name and vim.trim(name) or nil)
    if not clean then
      return nil
    end
    local prefix = clean .. "/"
    if vim.startswith(trimmed, prefix) then
      return trimmed:sub(#prefix + 1)
    end
    return nil
  end

  local stripped = strip_remote_prefix(remote) or strip_remote_prefix("origin")
  if stripped ~= nil then
    return util.non_empty(stripped)
  end

  if util.non_empty(cwd) then
    local remotes_raw = util.run_git(cwd, { "remote" })
    if type(remotes_raw) == "string" and vim.trim(remotes_raw) ~= "" then
      for line in remotes_raw:gmatch("[^\r\n]+") do
        stripped = strip_remote_prefix(line)
        if stripped ~= nil then
          return util.non_empty(stripped)
        end
      end
    end
  end

  return trimmed
end

---@param path string
---@return string|nil
local function clean_repo_path(path)
  local cleaned = vim.trim(path or "")
  cleaned = cleaned:gsub("^/+", "")
  cleaned = cleaned:gsub("/+$", "")
  cleaned = cleaned:gsub("%.git$", "")
  cleaned = cleaned:gsub("/+$", "")
  if cleaned == "" or not cleaned:find("/", 1, true) or cleaned:find("%s") then
    return nil
  end
  return cleaned
end

---@param remote_url string|nil
---@return string|nil
function M.parse_repo_web_url(remote_url)
  local trimmed = util.non_empty(remote_url and vim.trim(remote_url) or nil)
  if not trimmed then
    return nil
  end

  local scheme, http_rest = trimmed:match("^(https?)://(.+)$")
  if scheme and http_rest then
    local authority, path = http_rest:match("^([^/%s]+)/(.+)$")
    if authority and path then
      local host = authority:gsub("^[^@]+@", "")
      local cleaned = clean_repo_path(path)
      return (host ~= "" and cleaned) and string.format("%s://%s/%s", scheme, host, cleaned) or nil
    end
    return nil
  end

  local ssh_rest = trimmed:match("^ssh://(.+)$")
  if ssh_rest then
    local authority, path = ssh_rest:match("^([^/%s]+)/(.+)$")
    if authority and path then
      local host = authority:gsub("^[^@]+@", ""):gsub(":%d+$", "")
      local cleaned = clean_repo_path(path)
      return (host ~= "" and cleaned) and string.format("https://%s/%s", host, cleaned) or nil
    end
    return nil
  end

  local scp_host, scp_path = trimmed:match("^[^@%s]+@([^:/%s]+):(.+)$")
  if scp_host and scp_path then
    local cleaned = clean_repo_path(scp_path)
    return cleaned and string.format("https://%s/%s", scp_host, cleaned) or nil
  end

  local git_host, git_path = trimmed:match("^git://([^/%s]+)/(.+)$")
  if git_host and git_path then
    local cleaned = clean_repo_path(git_path)
    return cleaned and string.format("https://%s/%s", git_host, cleaned) or nil
  end

  return nil
end

---@param ref string
---@return string
local function encode_compare_ref(ref)
  return (
    ref:gsub("([^%w%-%._~/])", function(c)
      return string.format("%%%02X", string.byte(c))
    end)
  )
end

---@param cwd string
---@param opts { remote?: string, base?: string, branch?: string, repo?: PideGhRepoInfo }
---@return string|nil
function M.build_compare_url(cwd, opts)
  opts = opts or {}
  local base = util.non_empty(opts.base and vim.trim(opts.base) or nil)
  local branch = util.non_empty(opts.branch and vim.trim(opts.branch) or nil)
  if not base or not branch then
    return nil
  end

  local remote = util.non_empty(opts.remote) or "origin"
  local remote_url = util.run_git(cwd, { "remote", "get-url", remote })
  local web_url = M.parse_repo_web_url(remote_url)

  if not web_url and remote ~= "origin" then
    local origin_url = util.run_git(cwd, { "remote", "get-url", "origin" })
    web_url = M.parse_repo_web_url(origin_url)
  end

  if not web_url and type(opts.repo) == "table" then
    web_url = M.parse_repo_web_url(opts.repo.url)
    if not web_url and util.non_empty(opts.repo.nameWithOwner) then
      local cleaned = clean_repo_path(opts.repo.nameWithOwner)
      if cleaned then
        web_url = "https://github.com/" .. cleaned
      end
    end
  end

  if not web_url then
    return nil
  end
  return string.format(
    "%s/compare/%s...%s?expand=1",
    web_url,
    encode_compare_ref(base),
    encode_compare_ref(branch)
  )
end

return M
