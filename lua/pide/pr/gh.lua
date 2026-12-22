--- Thin `gh` CLI, git push, and compare URL helpers over `pide.process` with injectable runners.
local process = require("pide.process")
local util = require("pide.util")

local M = {}

local uv = vim.uv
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
---@field error_kind string|nil
---@field not_found boolean
---@field timed_out boolean
---@field unknown_outcome boolean

---@alias PideGhAsyncCallback fun(res: PideGhResult)
---@alias PideGhAsyncRunner fun(args: string[], opts: PideGhRunOpts, cb: PideGhAsyncCallback): any

---@type (fun(args: string[], opts: PideGhRunOpts): table)|nil
local custom_runner = nil

---@type PideGhAsyncRunner|nil
local custom_async_runner = nil

---@type (fun(args: string[], opts: PideGitPushOpts): table)|nil
local custom_push_runner = nil

---@type (fun(args: string[], opts: PideGitRemoteHeadOpts): table)|nil
local custom_remote_head_runner = nil

---@type (fun(args: string[], opts: PideGitFetchOpts): table)|nil
local custom_fetch_runner = nil

---@type (fun(args: string[], opts: PideGitDeleteBranchOpts): table)|nil
local custom_delete_branch_runner = nil

local active_cancels = {}
local cancel_seq = 0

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

local UNAVAILABLE_PATTERNS = {
  "executable not found",
  "not found in path",
  "command not found",
  "enoent",
}

local UNAUTHENTICATED_PATTERNS = {
  "not logged into",
  "gh auth login",
  "authentication failed",
  "bad credentials",
  "http 401",
  "401 unauthorized",
  "token expired",
  "requires authentication",
  "no oauth token",
  "to get started with github cli",
}

local NO_PR_PATTERNS = {
  "no pull requests found for branch",
  "no pull request found",
  "could not resolve to a pullrequest",
  "not a pull request",
}

local NO_CHECKS_PATTERNS = {
  "no checks reported",
  "no check runs",
}

local MERGE_QUEUE_PATTERNS = {
  "merge queue",
  "added to the merge queue",
  "queued to merge",
  "will be merged automatically",
  "auto-merge",
  "auto merge",
}

local BRANCH_NOT_FOUND_PATTERNS = {
  "branch not found",
  "http 404",
  "404 not found",
  '"status": "404"',
  '"status":"404"',
}

local PR_STATUS_VIEW_FIELDS = table.concat({
  "number",
  "url",
  "title",
  "body",
  "state",
  "isDraft",
  "reviewDecision",
  "mergeStateStatus",
  "headRefName",
  "headRefOid",
  "headRepository",
  "headRepositoryOwner",
  "baseRefName",
  "baseRefOid",
  "mergedAt",
  "closedAt",
  "updatedAt",
  "additions",
  "deletions",
  "changedFiles",
  "statusCheckRollup",
}, ",")

local PR_DELIVERY_VIEW_FIELDS = table.concat({
  "number",
  "url",
  "title",
  "body",
  "state",
  "isDraft",
  "reviewDecision",
  "mergeable",
  "mergeStateStatus",
  "headRefName",
  "headRefOid",
  "headRepository",
  "headRepositoryOwner",
  "isCrossRepository",
  "baseRefName",
  "baseRefOid",
  "mergedAt",
  "closedAt",
  "updatedAt",
  "additions",
  "deletions",
  "changedFiles",
  "statusCheckRollup",
  "autoMergeRequest",
}, ",")

local PR_CHECKS_FIELDS = table.concat({
  "name",
  "state",
  "bucket",
  "workflow",
  "link",
  "description",
  "event",
  "startedAt",
  "completedAt",
}, ",")

---@param res table|nil
---@param patterns string[]
---@return boolean
local function matches_error_patterns(res, patterns)
  if type(res) ~= "table" then
    return false
  end
  local combined = string.lower(
    tostring(res.error or "")
      .. "\n"
      .. tostring(res.stderr or "")
      .. "\n"
      .. tostring(res.stdout or "")
  )
  for _, pat in ipairs(patterns) do
    if combined:find(pat, 1, true) then
      return true
    end
  end
  return false
end

---@param res table|nil
---@return boolean
function M.is_unknown_transport_error(res)
  if type(res) ~= "table" or res.ok == true then
    return false
  end
  if res.timed_out == true or res.unknown_outcome == true then
    return true
  end
  return matches_error_patterns(res, UNKNOWN_TRANSPORT_PATTERNS)
end

---@param res table
---@return string|nil
local function classify_error_kind(res)
  if res.ok then
    return nil
  end
  if util.non_empty(res.error_kind) then
    return res.error_kind
  end
  if res.not_found or matches_error_patterns(res, UNAVAILABLE_PATTERNS) then
    return "unavailable"
  end
  if res.timed_out then
    return "timeout"
  end
  if matches_error_patterns(res, UNAUTHENTICATED_PATTERNS) then
    return "unauthenticated"
  end
  local combined = string.lower(tostring(res.error or "") .. "\n" .. tostring(res.stderr or ""))
  if
    combined:find("timed out", 1, true)
    or combined:find("timeout", 1, true)
    or combined:find("deadline exceeded", 1, true)
  then
    return "timeout"
  end
  return "command_failed"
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
      error_kind = "command_failed",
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
    error_kind = util.non_empty(raw.error_kind),
    not_found = not_found,
    timed_out = timed_out,
    unknown_outcome = raw.unknown_outcome == true or timed_out,
  }
  if not ok and not normalized.unknown_outcome then
    normalized.unknown_outcome = M.is_unknown_transport_error(normalized)
  end
  normalized.error_kind = classify_error_kind(normalized)
  if normalized.error_kind == "unavailable" then
    normalized.not_found = true
  elseif normalized.error_kind == "timeout" then
    normalized.timed_out = true
  end
  return normalized
end

---@param fn (fun(args: string[], opts: PideGhRunOpts): table)|nil
function M.set_runner(fn)
  assert(fn == nil or type(fn) == "function", "gh runner must be a function or nil")
  custom_runner = fn
end

---@param fn PideGhAsyncRunner|nil
function M.set_async_runner(fn)
  assert(fn == nil or type(fn) == "function", "async gh runner must be a function or nil")
  custom_async_runner = fn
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

---@class PideGitFetchOpts
---@field cwd? string
---@field remote? string
---@field base_branch? string
---@field fetch_runner? fun(args: string[], opts: PideGitFetchOpts): table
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

---@class PideGitDeleteBranchOpts
---@field cwd? string
---@field remote? string
---@field push_url? string
---@field target? string
---@field branch? string
---@field target_ref? string
---@field expected_sha string
---@field delete_branch_runner? fun(args: string[], opts: PideGitDeleteBranchOpts): table
---@field timeout_ms? integer

---@param fn (fun(args: string[], opts: PideGitFetchOpts): table)|nil
function M.set_fetch_runner(fn)
  assert(fn == nil or type(fn) == "function", "git fetch runner must be a function or nil")
  custom_fetch_runner = fn
end

---@param fn (fun(args: string[], opts: PideGitDeleteBranchOpts): table)|nil
function M.set_delete_branch_runner(fn)
  assert(fn == nil or type(fn) == "function", "git delete branch runner must be a function or nil")
  custom_delete_branch_runner = fn
end

---@return boolean
function M.has_custom_push_runner()
  return custom_push_runner ~= nil
end

---@param timer any
local function close_timer(timer)
  if timer and not timer:is_closing() then
    pcall(timer.stop, timer)
    pcall(timer.close, timer)
  end
end

function M.cancel_all_async()
  local pending = active_cancels
  active_cancels = {}
  for _, cancel_fn in pairs(pending) do
    pcall(cancel_fn)
  end
end

function M.reset()
  M.cancel_all_async()
  custom_runner = nil
  custom_async_runner = nil
  custom_push_runner = nil
  custom_remote_head_runner = nil
  custom_fetch_runner = nil
  custom_delete_branch_runner = nil
end

---@param args string[]
---@param opts? PideGhRunOpts
---@param on_done PideGhAsyncCallback
---@return fun() cancel
function M.run_async(args, opts, on_done)
  assert(type(args) == "table", "gh args must be a list of strings")
  assert(type(on_done) == "function", "on_done callback is required")
  opts = opts or {}
  local run_opts = {
    cwd = util.non_empty(opts.cwd) or vim.fn.getcwd(),
    env = opts.env,
    timeout_ms = tonumber(opts.timeout_ms) or DEFAULT_TIMEOUT_MS,
  }

  cancel_seq = cancel_seq + 1
  local token = cancel_seq
  local done = false
  local inner_cancel = nil

  local function finish(raw)
    if done then
      return
    end
    done = true
    active_cancels[token] = nil
    inner_cancel = nil
    on_done(normalize_result(raw))
  end

  local function cancel()
    if done then
      return
    end
    done = true
    active_cancels[token] = nil
    local fn = inner_cancel
    inner_cancel = nil
    if type(fn) == "function" then
      pcall(fn)
    end
  end

  active_cancels[token] = cancel

  if custom_async_runner then
    local ok_call, res_cancel = pcall(custom_async_runner, vim.list_slice(args), run_opts, finish)
    if not ok_call then
      finish({ ok = false, code = -1, error = tostring(res_cancel) })
      return cancel
    end
    if done then
      if type(res_cancel) == "function" then
        pcall(res_cancel)
      end
      return cancel
    end
    if type(res_cancel) == "function" then
      inner_cancel = res_cancel
    end
    return cancel
  end

  if custom_runner then
    local ok_call, res = pcall(custom_runner, vim.list_slice(args), run_opts)
    finish(ok_call and res or { ok = false, code = -1, error = tostring(res) })
    return cancel
  end

  local cmd = { "gh" }
  for _, arg in ipairs(args) do
    table.insert(cmd, tostring(arg))
  end
  local plan, resolve_err = process.resolve_command(cmd)
  if not plan then
    vim.schedule(function()
      finish({
        ok = false,
        code = 127,
        stdout = "",
        stderr = "",
        error = resolve_err or "gh executable not found",
        error_kind = "unavailable",
        not_found = true,
      })
    end)
    return cancel
  end

  local stdout_chunks = {}
  local stderr_chunks = {}
  local proc_exited = false
  local timeout_timer = nil
  local handle = nil

  local function stop_proc()
    close_timer(timeout_timer)
    timeout_timer = nil
    if handle and not proc_exited then
      proc_exited = true
      pcall(process.stop, handle, { grace_ms = 0, term_ms = 100, wait_ms = 500 })
    end
  end

  inner_cancel = stop_proc

  local spawned, spawn_err = process.spawn(plan, {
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
      if proc_exited then
        return
      end
      proc_exited = true
      close_timer(timeout_timer)
      timeout_timer = nil
      local code = (res and tonumber(res.code)) or -1
      finish({
        ok = code == 0,
        code = code,
        stdout = table.concat(stdout_chunks),
        stderr = table.concat(stderr_chunks),
      })
    end,
  })
  if not spawned then
    inner_cancel = nil
    vim.schedule(function()
      finish({
        ok = false,
        code = -1,
        stdout = "",
        stderr = "",
        error = spawn_err or "failed to spawn gh",
      })
    end)
    return cancel
  end
  handle = spawned

  if run_opts.timeout_ms and run_opts.timeout_ms > 0 then
    timeout_timer = uv.new_timer()
    if timeout_timer then
      timeout_timer:start(
        run_opts.timeout_ms,
        0,
        vim.schedule_wrap(function()
          if done or proc_exited then
            close_timer(timeout_timer)
            timeout_timer = nil
            return
          end
          stop_proc()
          finish({
            ok = false,
            code = -1,
            stdout = table.concat(stdout_chunks),
            stderr = table.concat(stderr_chunks),
            error = "gh command timed out",
            error_kind = "timeout",
            timed_out = true,
            unknown_outcome = true,
          })
        end)
      )
    end
  end

  return cancel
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

  if custom_async_runner then
    local done = false
    local result = nil
    local cancel_fn = M.run_async(args, run_opts, function(res)
      result = res
      done = true
    end)
    if not done then
      local finished = vim.wait(run_opts.timeout_ms, function()
        return done
      end, 5)
      if not finished then
        if type(cancel_fn) == "function" then
          pcall(cancel_fn)
        end
        return normalize_result({
          ok = false,
          code = -1,
          error = "gh command timed out",
          error_kind = "timeout",
          timed_out = true,
          unknown_outcome = true,
        })
      end
    end
    return result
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
---@param opts? { repo?: string, timeout_ms?: integer }
---@return PideGhRepoViewResult
function M.repo_view(cwd, opts)
  opts = type(opts) == "table" and opts or {}
  local args = { "repo", "view" }
  if util.non_empty(opts.repo) then
    table.insert(args, tostring(opts.repo))
  end
  table.insert(args, "--json")
  table.insert(args, "nameWithOwner,defaultBranchRef,url")
  local res = M.run(args, { cwd = cwd, timeout_ms = opts.timeout_ms })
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

---@class PideGhPrEditOpts
---@field repo? string
---@field title? string
---@field body? string
---@field timeout_ms? integer

---@class PideGhPrEditResult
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
---@param ref_or_url string|integer
---@param opts PideGhPrEditOpts
---@return PideGhPrEditResult
function M.pr_edit(cwd, ref_or_url, opts)
  assert(type(opts) == "table", "pr_edit opts must be a table")
  local target = tostring(ref_or_url or "")
  local args = { "pr", "edit", target }
  if util.non_empty(opts.repo) and not target:match("^https?://") then
    table.insert(args, "--repo")
    table.insert(args, tostring(opts.repo))
  end
  if opts.title ~= nil then
    table.insert(args, "--title")
    table.insert(args, tostring(opts.title))
  end
  if opts.body ~= nil then
    table.insert(args, "--body")
    table.insert(args, tostring(opts.body))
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

local VALID_CHECK_BUCKETS = {
  pass = true,
  fail = true,
  pending = true,
  skipping = true,
  cancel = true,
}

local CHECK_PENDING_STATUSES = {
  QUEUED = true,
  IN_PROGRESS = true,
  PENDING = true,
  WAITING = true,
  REQUESTED = true,
}

local CHECK_CONCLUSION_BUCKETS = {
  SUCCESS = "pass",
  NEUTRAL = "skipping",
  SKIPPED = "skipping",
  CANCELLED = "cancel",
  CANCELED = "cancel",
  FAILURE = "fail",
  TIMED_OUT = "fail",
  ACTION_REQUIRED = "fail",
  STARTUP_FAILURE = "fail",
  STALE = "fail",
  ERROR = "fail",
}

local CHECK_STATE_BUCKETS = {
  SUCCESS = "pass",
  PASS = "pass",
  PASSED = "pass",
  PENDING = "pending",
  EXPECTED = "pending",
  IN_PROGRESS = "pending",
  QUEUED = "pending",
  WAITING = "pending",
  SKIPPED = "skipping",
  SKIPPING = "skipping",
  NEUTRAL = "skipping",
  CANCEL = "cancel",
  CANCELLED = "cancel",
  CANCELED = "cancel",
  FAILURE = "fail",
  FAIL = "fail",
  FAILED = "fail",
  ERROR = "fail",
  TIMED_OUT = "fail",
  ACTION_REQUIRED = "fail",
  STARTUP_FAILURE = "fail",
}

---@param item table
---@return table|nil
function M.normalize_check_item(item)
  if type(item) ~= "table" then
    return nil
  end
  local name = util.non_empty(item.name) or util.non_empty(item.context) or "check"
  local workflow = util.non_empty(item.workflow) or util.non_empty(item.workflowName)
  local url = util.non_empty(item.link)
    or util.non_empty(item.detailsUrl)
    or util.non_empty(item.targetUrl)
  local description = util.non_empty(item.description)
  local started_at = util.non_empty(item.startedAt) or util.non_empty(item.started_at)
  local completed_at = util.non_empty(item.completedAt) or util.non_empty(item.completed_at)
  local raw_status = util.non_empty(item.status)
  local raw_conclusion = util.non_empty(item.conclusion)
  local raw_state = util.non_empty(item.state)
  local raw_bucket = util.non_empty(item.bucket)

  local bucket
  if raw_bucket then
    local lb = raw_bucket:lower()
    if VALID_CHECK_BUCKETS[lb] then
      bucket = lb
    end
  end

  if not bucket and (raw_status or raw_conclusion) then
    local st = raw_status and raw_status:upper() or nil
    local conc = raw_conclusion and raw_conclusion:upper() or nil
    if st and CHECK_PENDING_STATUSES[st] then
      bucket = "pending"
    else
      bucket = (conc and CHECK_CONCLUSION_BUCKETS[conc]) or "pending"
    end
  end

  if not bucket and raw_state then
    bucket = CHECK_STATE_BUCKETS[raw_state:upper()] or "pending"
  end

  bucket = bucket or "pending"

  return {
    name = name,
    workflow = workflow,
    bucket = bucket,
    state = raw_state or raw_conclusion or raw_status or bucket:upper(),
    conclusion = raw_conclusion,
    url = url,
    description = description,
    started_at = started_at,
    completed_at = completed_at,
  }
end

---@param raw_items table[]|nil
---@return table
function M.summarize_checks(raw_items)
  local items = {}
  local passed = 0
  local failed = 0
  local pending = 0
  local skipped = 0
  local cancelled = 0

  for _, raw in ipairs(raw_items or {}) do
    local norm = M.normalize_check_item(raw)
    if norm then
      table.insert(items, norm)
      if norm.bucket == "pass" then
        passed = passed + 1
      elseif norm.bucket == "fail" then
        failed = failed + 1
      elseif norm.bucket == "pending" then
        pending = pending + 1
      elseif norm.bucket == "skipping" then
        skipped = skipped + 1
      elseif norm.bucket == "cancel" then
        cancelled = cancelled + 1
      end
    end
  end

  local total = #items
  local state
  if total == 0 then
    state = "none"
  elseif failed > 0 or cancelled > 0 then
    state = "failed"
  elseif pending > 0 then
    state = "pending"
  else
    state = "passed"
  end

  return {
    state = state,
    total = total,
    passed = passed,
    failed = failed,
    pending = pending,
    skipped = skipped,
    cancelled = cancelled,
    items = items,
  }
end

---@param item table
---@return table
local function normalize_pr_record(item)
  local url = util.non_empty(item.url)
  local parsed = M.parse_pr_url(url)
  local base_repo = nil
  if type(item.baseRepository) == "table" then
    base_repo = util.non_empty(item.baseRepository.nameWithOwner)
  end
  if not base_repo and parsed then
    base_repo = parsed.repo
  end

  local head_repo = nil
  if type(item.headRepository) == "table" then
    head_repo = util.non_empty(item.headRepository.nameWithOwner)
    if not head_repo then
      local head_name = util.non_empty(item.headRepository.name)
      local head_owner = type(item.headRepositoryOwner) == "table"
          and util.non_empty(item.headRepositoryOwner.login)
        or nil
      if head_owner and head_name then
        head_repo = head_owner .. "/" .. head_name
      end
    end
  end
  if not head_repo and base_repo and item.isCrossRepository == false then
    head_repo = base_repo
  end

  local draft = nil
  if item.isDraft ~= nil and item.isDraft ~= vim.NIL then
    draft = item.isDraft == true
  end

  local state = util.non_empty(item.state)
  if state then
    state = state:upper()
  end

  local mergeable = util.non_empty(item.mergeable)
  if mergeable then
    mergeable = mergeable:upper()
  end

  local is_cross_repository = nil
  if item.isCrossRepository ~= nil and item.isCrossRepository ~= vim.NIL then
    is_cross_repository = item.isCrossRepository == true
  end

  local auto_merge_enabled = type(item.autoMergeRequest) == "table"
  local merge_queue_entry = nil
  if type(item.mergeQueueEntry) == "table" then
    merge_queue_entry = {
      state = util.non_empty(item.mergeQueueEntry.state),
      position = tonumber(item.mergeQueueEntry.position),
    }
  end

  local body = type(item.body) == "string" and item.body or nil
  local status_check_rollup = nil
  if type(item.statusCheckRollup) == "table" then
    status_check_rollup = M.summarize_checks(item.statusCheckRollup)
  end

  return {
    number = tonumber(item.number) or (parsed and parsed.number) or nil,
    url = url,
    title = util.non_empty(item.title),
    body = body,
    state = state,
    draft = draft,
    is_draft = draft == true,
    review_decision = util.non_empty(item.reviewDecision),
    mergeable = mergeable,
    merge_state_status = util.non_empty(item.mergeStateStatus),
    is_cross_repository = is_cross_repository,
    auto_merge_enabled = auto_merge_enabled,
    merge_queue_entry = merge_queue_entry,
    head_ref = util.non_empty(item.headRefName),
    head_sha = util.non_empty(item.headRefOid),
    head_repo = head_repo,
    base_ref = util.non_empty(item.baseRefName),
    base_sha = util.non_empty(item.baseRefOid),
    base_repo = base_repo,
    repo = base_repo,
    merged_at = util.non_empty(item.mergedAt),
    closed_at = util.non_empty(item.closedAt),
    updated_at = util.non_empty(item.updatedAt),
    additions = tonumber(item.additions),
    deletions = tonumber(item.deletions),
    changed_files = tonumber(item.changedFiles),
    status_check_rollup = status_check_rollup,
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
    table.concat({
      "number",
      "url",
      "state",
      "headRefName",
      "headRefOid",
      "baseRefName",
      "baseRefOid",
      "isDraft",
      "title",
      "body",
      "updatedAt",
    }, ",")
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

---@param res PideGhResult
---@return table
local function parse_pr_view_result(res)
  if not res.ok then
    local kind = matches_error_patterns(res, NO_PR_PATTERNS) and "no_pr" or res.error_kind
    return {
      ok = false,
      pr = nil,
      error = res.error,
      error_kind = kind,
      not_found = res.not_found,
      timed_out = res.timed_out,
      unknown_outcome = res.unknown_outcome,
    }
  end
  local trimmed = vim.trim(res.stdout or "")
  if trimmed == "" then
    return {
      ok = false,
      pr = nil,
      error = "empty gh pr view output",
      error_kind = "parse_error",
      not_found = false,
      timed_out = false,
      unknown_outcome = false,
    }
  end
  local ok_json, decoded = pcall(vim.json.decode, trimmed)
  if not ok_json or not util.is_json_object(decoded) then
    return {
      ok = false,
      pr = nil,
      error = "failed to decode gh pr view JSON",
      error_kind = "parse_error",
      not_found = false,
      timed_out = false,
      unknown_outcome = false,
    }
  end
  return {
    ok = true,
    pr = normalize_pr_record(decoded),
    error = nil,
    error_kind = nil,
    not_found = false,
    timed_out = false,
    unknown_outcome = false,
  }
end

---@param res PideGhResult
---@return PideGhPrChecksAsyncResult
local function parse_pr_checks_result(res)
  local trimmed = vim.trim(res.stdout or "")
  if not res.ok then
    if matches_error_patterns(res, NO_CHECKS_PATTERNS) then
      return {
        ok = true,
        checks = M.summarize_checks({}),
        error = nil,
        error_kind = nil,
        not_found = false,
      }
    end
    -- `gh pr checks` may exit 1 (failed checks) or 8 (pending checks) while still emitting JSON.
    if (res.code == 1 or res.code == 8) and trimmed ~= "" then
      local ok_json, decoded = pcall(vim.json.decode, trimmed)
      if ok_json and type(decoded) == "table" and vim.islist(decoded) then
        return {
          ok = true,
          checks = M.summarize_checks(decoded),
          error = nil,
          error_kind = nil,
          not_found = false,
        }
      end
    end
    return {
      ok = false,
      checks = nil,
      error = res.error,
      error_kind = res.error_kind,
      not_found = res.not_found,
    }
  end
  if trimmed == "" then
    return {
      ok = true,
      checks = M.summarize_checks({}),
      error = nil,
      error_kind = nil,
      not_found = false,
    }
  end
  local ok_json, decoded = pcall(vim.json.decode, trimmed)
  if not ok_json or type(decoded) ~= "table" or not vim.islist(decoded) then
    return {
      ok = false,
      checks = nil,
      error = "failed to decode gh pr checks JSON",
      error_kind = "parse_error",
      not_found = false,
    }
  end
  return {
    ok = true,
    checks = M.summarize_checks(decoded),
    error = nil,
    error_kind = nil,
    not_found = false,
  }
end

---@param cwd string
---@param ref_or_url string|integer
---@param opts? { repo?: string, timeout_ms?: integer }
---@return table
function M.pr_view_detailed(cwd, ref_or_url, opts)
  opts = opts or {}
  local target = tostring(ref_or_url or "")
  local args = { "pr", "view", target }
  if util.non_empty(opts.repo) and not target:match("^https?://") then
    table.insert(args, "--repo")
    table.insert(args, tostring(opts.repo))
  end
  table.insert(args, "--json")
  table.insert(args, PR_DELIVERY_VIEW_FIELDS)

  return parse_pr_view_result(M.run(args, { cwd = cwd, timeout_ms = opts.timeout_ms }))
end

---@param cwd string
---@param ref_or_url string|integer
---@param opts? { repo?: string, timeout_ms?: integer }
---@return PideGhPrChecksAsyncResult
function M.pr_checks(cwd, ref_or_url, opts)
  opts = opts or {}
  local target = tostring(ref_or_url or "")
  local args = { "pr", "checks", target }
  if util.non_empty(opts.repo) and not target:match("^https?://") then
    table.insert(args, "--repo")
    table.insert(args, tostring(opts.repo))
  end
  table.insert(args, "--json")
  table.insert(args, PR_CHECKS_FIELDS)

  return parse_pr_checks_result(M.run(args, { cwd = cwd, timeout_ms = opts.timeout_ms }))
end

---@param sha any
---@return string|nil
local function validate_commit_sha(sha)
  local s = util.non_empty(type(sha) == "string" and vim.trim(sha) or nil)
  if not s or #s < 7 or not s:match("^[0-9a-fA-F]+$") then
    return nil
  end
  return s:lower()
end

---@param cwd string
---@param ref_or_url string|integer
---@param opts? { repo?: string, timeout_ms?: integer }
---@return PideGhResult
function M.pr_ready(cwd, ref_or_url, opts)
  opts = opts or {}
  local target = tostring(ref_or_url or "")
  if vim.trim(target) == "" then
    return normalize_result({ ok = false, code = -1, error = "missing_pr_target" })
  end
  local args = { "pr", "ready", target }
  if util.non_empty(opts.repo) and not target:match("^https?://") then
    table.insert(args, "--repo")
    table.insert(args, tostring(opts.repo))
  end
  return M.run(args, { cwd = cwd, timeout_ms = opts.timeout_ms })
end

---@class PideGhPrMergeOpts
---@field repo? string
---@field method "squash"|"merge"|"rebase"
---@field match_head_commit string
---@field timeout_ms? integer

---@class PideGhPrMergeResult : PideGhResult
---@field merge_signal "queued"|"accepted"|"failed"|"unknown"
---@field method string|nil
---@field match_head_commit string|nil

local VALID_MERGE_METHODS = {
  squash = "--squash",
  merge = "--merge",
  rebase = "--rebase",
}

---@param cwd string
---@param ref_or_url string|integer
---@param opts PideGhPrMergeOpts
---@return PideGhPrMergeResult
function M.pr_merge(cwd, ref_or_url, opts)
  assert(type(opts) == "table", "pr_merge opts must be a table")
  local target = tostring(ref_or_url or "")
  if vim.trim(target) == "" then
    local err_res = normalize_result({ ok = false, code = -1, error = "missing_pr_target" })
    err_res.merge_signal = "failed"
    return err_res
  end
  local method_flag = VALID_MERGE_METHODS[opts.method]
  if not method_flag then
    local err_res = normalize_result({ ok = false, code = -1, error = "invalid_merge_method" })
    err_res.merge_signal = "failed"
    return err_res
  end
  local head_sha = validate_commit_sha(opts.match_head_commit)
  if not head_sha then
    local err_res = normalize_result({ ok = false, code = -1, error = "missing_match_head_commit" })
    err_res.merge_signal = "failed"
    return err_res
  end

  local args = { "pr", "merge", target }
  if util.non_empty(opts.repo) and not target:match("^https?://") then
    table.insert(args, "--repo")
    table.insert(args, tostring(opts.repo))
  end
  table.insert(args, method_flag)
  table.insert(args, "--match-head-commit")
  table.insert(args, head_sha)

  local res = M.run(args, { cwd = cwd, timeout_ms = opts.timeout_ms })
  res.method = opts.method
  res.match_head_commit = head_sha
  if res.ok then
    res.merge_signal = matches_error_patterns(res, MERGE_QUEUE_PATTERNS) and "queued" or "accepted"
  elseif res.unknown_outcome then
    res.merge_signal = "unknown"
  else
    res.merge_signal = "failed"
  end
  return res
end

---@param cwd string
---@param ref_or_url string|integer
---@param opts? { repo?: string, timeout_ms?: integer }
---@return PideGhResult
function M.pr_reopen(cwd, ref_or_url, opts)
  opts = opts or {}
  local target = tostring(ref_or_url or "")
  if vim.trim(target) == "" then
    return normalize_result({ ok = false, code = -1, error = "missing_pr_target" })
  end
  local args = { "pr", "reopen", target }
  if util.non_empty(opts.repo) and not target:match("^https?://") then
    table.insert(args, "--repo")
    table.insert(args, tostring(opts.repo))
  end
  return M.run(args, { cwd = cwd, timeout_ms = opts.timeout_ms })
end

---@param value string
---@return string
local function url_encode_component(value)
  return (
    value:gsub("([^%w%-%._~])", function(c)
      return string.format("%%%02X", string.byte(c))
    end)
  )
end

---@param cwd string
---@param repo string
---@param branch string
---@param opts? { hostname?: string, timeout_ms?: integer }
---@return table
function M.branch_info(cwd, repo, branch, opts)
  opts = opts or {}
  local clean_repo = util.non_empty(repo and vim.trim(repo) or nil)
  local clean_branch = util.non_empty(branch and vim.trim(branch) or nil)
  if not clean_repo or not clean_repo:match("^[^/%s]+/[^/%s]+$") or not clean_branch then
    return {
      ok = false,
      exists = false,
      protected = nil,
      sha = nil,
      name = clean_branch,
      error = "invalid_branch_info_target",
      error_kind = "invalid_input",
    }
  end
  local endpoint =
    string.format("repos/%s/branches/%s", clean_repo, url_encode_component(clean_branch))
  local res = M.rest_get(cwd, endpoint, {
    hostname = opts.hostname,
    timeout_ms = opts.timeout_ms,
  })
  if not res.ok then
    if matches_error_patterns({ error = res.error }, BRANCH_NOT_FOUND_PATTERNS) then
      return {
        ok = true,
        exists = false,
        protected = false,
        sha = nil,
        name = clean_branch,
        error = nil,
        error_kind = nil,
      }
    end
    return {
      ok = false,
      exists = false,
      protected = nil,
      sha = nil,
      name = clean_branch,
      error = res.error or "failed to inspect remote branch",
      error_kind = res.error_kind,
    }
  end
  local data = type(res.data) == "table" and res.data or {}
  local commit = type(data.commit) == "table" and data.commit or nil
  local sha = commit and validate_commit_sha(commit.sha) or nil
  local protected = nil
  if data.protected ~= nil and data.protected ~= vim.NIL then
    protected = data.protected == true
  end
  return {
    ok = true,
    exists = true,
    protected = protected,
    sha = sha,
    name = util.non_empty(data.name) or clean_branch,
    error = nil,
    error_kind = nil,
  }
end

---@class PideGhPrViewAsyncResult
---@field ok boolean
---@field pr table|nil
---@field error string|nil
---@field error_kind string|nil
---@field not_found boolean

---@param cwd string
---@param ref_or_url string|integer|nil
---@param opts? { repo?: string, timeout_ms?: integer }
---@param on_done fun(res: PideGhPrViewAsyncResult)
---@return fun() cancel
function M.pr_view_async(cwd, ref_or_url, opts, on_done)
  opts = opts or {}
  local args = { "pr", "view" }
  if ref_or_url ~= nil and tostring(ref_or_url) ~= "" then
    table.insert(args, tostring(ref_or_url))
  end
  if
    util.non_empty(opts.repo)
    and not (ref_or_url ~= nil and tostring(ref_or_url):match("^https?://"))
  then
    table.insert(args, "--repo")
    table.insert(args, tostring(opts.repo))
  end
  table.insert(args, "--json")
  table.insert(args, PR_STATUS_VIEW_FIELDS)

  return M.run_async(args, { cwd = cwd, timeout_ms = opts.timeout_ms }, function(res)
    on_done(parse_pr_view_result(res))
  end)
end

---@class PideGhPrChecksAsyncResult
---@field ok boolean
---@field checks table|nil
---@field error string|nil
---@field error_kind string|nil
---@field not_found boolean

---@param cwd string
---@param ref_or_url string|integer
---@param opts? { repo?: string, timeout_ms?: integer }
---@param on_done fun(res: PideGhPrChecksAsyncResult)
---@return fun() cancel
function M.pr_checks_async(cwd, ref_or_url, opts, on_done)
  opts = opts or {}
  local args = { "pr", "checks", tostring(ref_or_url) }
  if util.non_empty(opts.repo) and not tostring(ref_or_url):match("^https?://") then
    table.insert(args, "--repo")
    table.insert(args, tostring(opts.repo))
  end
  table.insert(args, "--json")
  table.insert(args, PR_CHECKS_FIELDS)

  return M.run_async(args, { cwd = cwd, timeout_ms = opts.timeout_ms }, function(res)
    on_done(parse_pr_checks_result(res))
  end)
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

--- Delete a remote branch ref only if the remote tip still matches the confirmed commit SHA.
---@param cwd string
---@param opts PideGitDeleteBranchOpts
---@return PideGhResult
function M.git_delete_remote_branch(cwd, opts)
  assert(type(opts) == "table", "git_delete_remote_branch opts must be a table")
  local branch = util.non_empty(opts.branch and vim.trim(opts.branch) or nil)
  local target_ref = util.non_empty(opts.target_ref and vim.trim(opts.target_ref) or nil)
    or (branch and ("refs/heads/" .. branch) or nil)
  local remote = util.non_empty(opts.remote and vim.trim(opts.remote) or nil)
  local push_url = util.non_empty(opts.push_url and vim.trim(opts.push_url) or nil)
  local target = util.non_empty(opts.target and vim.trim(opts.target) or nil) or push_url or remote
  local expected_sha = validate_commit_sha(opts.expected_sha)

  if not target then
    return normalize_result({ ok = false, code = -1, error = "missing_delete_target" })
  end
  if
    not target_ref
    or not vim.startswith(target_ref, "refs/heads/")
    or target_ref:find("[%s:+]")
  then
    return normalize_result({ ok = false, code = -1, error = "invalid_delete_target_ref" })
  end
  if not expected_sha then
    return normalize_result({ ok = false, code = -1, error = "missing_expected_remote_sha" })
  end

  local lease = string.format("--force-with-lease=%s:%s", target_ref, expected_sha)
  local refspec = ":" .. target_ref
  local args = { "push", lease, target, refspec }
  local run_opts = {
    cwd = util.non_empty(cwd) or vim.fn.getcwd(),
    remote = remote,
    push_url = push_url,
    target = target,
    branch = branch,
    target_ref = target_ref,
    expected_sha = expected_sha,
    refspec = refspec,
    timeout_ms = tonumber(opts.timeout_ms) or DEFAULT_TIMEOUT_MS,
  }

  local runner = type(opts.delete_branch_runner) == "function" and opts.delete_branch_runner
    or custom_delete_branch_runner
  if runner then
    local ok_call, res = pcall(runner, vim.list_slice(args), run_opts)
    if not ok_call then
      return normalize_result({ ok = false, code = -1, error = tostring(res) })
    end
    return normalize_result(res)
  end

  local is_local_dir = vim.fn.isdirectory(target) == 1
  local in_mock_mode = custom_runner ~= nil
    or custom_async_runner ~= nil
    or custom_push_runner ~= nil
  if in_mock_mode and not is_local_dir then
    return normalize_result({
      ok = false,
      code = -1,
      error = "mock_mode_without_delete_branch_runner",
    })
  end

  local cmd = { "git", "-C", run_opts.cwd }
  for _, arg in ipairs(args) do
    table.insert(cmd, arg)
  end
  local res = vim.system(cmd, { text = true }):wait(run_opts.timeout_ms)
  local timed_out = res.code == 124
  return normalize_result({
    ok = res.code == 0,
    code = res.code or -1,
    stdout = res.stdout or "",
    stderr = res.stderr or "",
    error = timed_out and "git delete remote branch timed out" or nil,
    timed_out = timed_out,
    unknown_outcome = timed_out,
  })
end

--- Fetch the latest base branch from a remote without mutating local branches or tags.
---@param cwd string
---@param opts? PideGitFetchOpts
---@return table
function M.git_fetch(cwd, opts)
  opts = type(opts) == "table" and opts or {}
  local remote = util.non_empty(opts.remote and vim.trim(opts.remote) or nil) or "origin"
  local base_branch = util.non_empty(opts.base_branch and vim.trim(opts.base_branch) or nil)
  local args = { "fetch", "--no-tags", remote }
  if base_branch then
    table.insert(args, base_branch)
  end
  local run_opts = {
    cwd = util.non_empty(cwd) or vim.fn.getcwd(),
    remote = remote,
    base_branch = base_branch,
    timeout_ms = tonumber(opts.timeout_ms) or DEFAULT_TIMEOUT_MS,
  }

  local runner = type(opts.fetch_runner) == "function" and opts.fetch_runner or custom_fetch_runner
  if runner then
    local ok_call, res = pcall(runner, vim.list_slice(args), run_opts)
    if not ok_call then
      return normalize_result({ ok = false, code = -1, error = tostring(res) })
    end
    local norm = normalize_result(res)
    norm.skipped = type(res) == "table" and res.skipped == true or false
    return norm
  end

  local remote_url = util.run_git(run_opts.cwd, { "remote", "get-url", remote })
  local clean_url = util.non_empty(remote_url and vim.trim(remote_url) or nil)
  if not clean_url then
    return {
      ok = true,
      code = 0,
      stdout = "",
      stderr = "",
      error = nil,
      skipped = true,
      reason = "no_remote_configured",
    }
  end

  local is_local_dir = vim.fn.isdirectory(clean_url) == 1
  local in_mock_mode = custom_runner ~= nil
    or custom_async_runner ~= nil
    or custom_push_runner ~= nil
  -- Never issue real network git fetch calls while test doubles are active.
  if in_mock_mode and not is_local_dir then
    return {
      ok = true,
      code = 0,
      stdout = "",
      stderr = "",
      error = nil,
      skipped = true,
      reason = "mock_mode_without_fetch_runner",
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
  norm.skipped = false
  return norm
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
    or custom_delete_branch_runner ~= nil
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

---@param url string|nil
---@param prefixes string[]
---@return boolean
local function matches_any_prefix(url, prefixes)
  if type(url) ~= "string" then
    return false
  end
  for _, prefix in ipairs(prefixes) do
    if vim.startswith(url, prefix) then
      return true
    end
  end
  return false
end

---@class PideGitRemoteInfo
---@field remote string
---@field push_url string|nil
---@field remote_url string|nil

---@param cwd string
---@param branch string|nil
---@param upstream string|nil
---@param explicit_remote? string
---@return PideGitRemoteInfo
function M.resolve_remote_info(cwd, branch, upstream, explicit_remote)
  local cfg_out = util.run_git(cwd, {
    "config",
    "--get-regexp",
    "^(branch\\..*\\.remote|remote\\..*\\.(url|pushurl)|url\\..*\\.(insteadof|pushinsteadof))$",
  })
  local branch_key = util.non_empty(branch) and ("branch." .. branch .. ".remote") or nil
  local branch_remote = nil
  local remote_urls = {}
  local remote_push_urls = {}
  local remote_seen = {}
  local first_remote = nil
  local instead_of_prefixes = {}
  local push_instead_of_prefixes = {}

  local function record_remote(name, map, val)
    if not remote_seen[name] then
      remote_seen[name] = true
      if not first_remote then
        first_remote = name
      end
    end
    if not map[name] then
      map[name] = val
    end
  end

  if type(cfg_out) == "string" and cfg_out ~= "" then
    for line in cfg_out:gmatch("[^\r\n]+") do
      local key, raw_val = line:match("^(%S+)%s+(.*)$")
      local val = raw_val and util.non_empty(vim.trim(raw_val)) or nil
      if key and val then
        if branch_key and key == branch_key then
          branch_remote = val
        elseif key:match("^url%..+%.pushinsteadof$") then
          table.insert(push_instead_of_prefixes, val)
        elseif key:match("^url%..+%.insteadof$") then
          table.insert(instead_of_prefixes, val)
        else
          local url_remote = key:match("^remote%.(.+)%.url$")
          local push_remote = not url_remote and key:match("^remote%.(.+)%.pushurl$") or nil
          if url_remote then
            record_remote(url_remote, remote_urls, val)
          elseif push_remote then
            record_remote(push_remote, remote_push_urls, val)
          end
        end
      end
    end
  end

  local remote = util.non_empty(explicit_remote and vim.trim(explicit_remote) or nil)
    or branch_remote
    or (util.non_empty(upstream) and upstream:match("^([^/]+)/") or nil)
    or (remote_seen["origin"] and "origin" or nil)
    or first_remote
    or "origin"

  local remote_url = remote_urls[remote]
  local push_url = remote_push_urls[remote] or remote_url
  if
    matches_any_prefix(push_url, instead_of_prefixes)
    or matches_any_prefix(push_url, push_instead_of_prefixes)
  then
    push_url = M.resolve_push_url(cwd, remote)
  end
  if matches_any_prefix(remote_url, instead_of_prefixes) then
    local raw_url = util.run_git(cwd, { "remote", "get-url", remote })
    remote_url = type(raw_url) == "string" and util.non_empty(vim.trim(raw_url)) or nil
  end

  return {
    remote = remote,
    push_url = push_url,
    remote_url = remote_url,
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

M.parse_repo_slug = util.parse_repo_slug

---@param remote_url string|nil
---@return string|nil
function M.parse_repo_host(remote_url)
  local web = M.parse_repo_web_url(remote_url)
  if not web then
    return nil
  end
  local host = web:match("^https?://([^/%s]+)/")
  return util.non_empty(host) and host:lower() or nil
end

---@param url string|nil
---@return { host: string, repo: string, run_id: string, job_id: string|nil }|nil
function M.parse_actions_run_url(url)
  local trimmed = util.non_empty(url and vim.trim(url) or nil)
  if not trimmed then
    return nil
  end
  local host, owner, name, run_id, rest =
    trimmed:match("^https?://([^/%s]+)/([^/%s]+)/([^/%s]+)/actions/runs/(%d+)(.*)$")
  if not host or not owner or not name or not run_id then
    return nil
  end
  local job_id = rest and rest:match("^/jobs?/(%d+)") or nil
  return {
    host = host:lower(),
    repo = owner .. "/" .. name,
    run_id = run_id,
    job_id = job_id,
  }
end

local DEFAULT_LOG_MAX_LINES = 120
local DEFAULT_LOG_MAX_BYTES = 12288

---@param text string
---@return string
local function strip_ansi(text)
  return (text:gsub("\27%[[0-9;?]*[ -/]*[@-~]", ""))
end

---@param raw_stdout string
---@param opts? { max_lines?: integer, max_bytes?: integer }
---@return { excerpt: string, failed_steps: string[], truncated: boolean, total_lines: integer }
local function bound_failed_log(raw_stdout, opts)
  opts = opts or {}
  local max_lines = math.max(1, math.floor(tonumber(opts.max_lines) or DEFAULT_LOG_MAX_LINES))
  local max_bytes = math.max(64, math.floor(tonumber(opts.max_bytes) or DEFAULT_LOG_MAX_BYTES))
  local normalized = strip_ansi(raw_stdout or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  local all_lines = vim.split(normalized, "\n", { plain = true })
  while #all_lines > 0 and all_lines[#all_lines] == "" do
    table.remove(all_lines)
  end

  local failed_steps = {}
  local seen_steps = {}
  for _, line in ipairs(all_lines) do
    local job, step = line:match("^([^\t]+)\t([^\t]+)\t")
    if step and vim.trim(step) ~= "" then
      local label = (job and vim.trim(job) ~= "") and (vim.trim(job) .. " / " .. vim.trim(step))
        or vim.trim(step)
      if not seen_steps[label] then
        seen_steps[label] = true
        table.insert(failed_steps, label)
      end
    end
  end

  local total_lines = #all_lines
  local truncated = false
  local kept = all_lines
  if total_lines > max_lines then
    truncated = true
    kept = {}
    for i = total_lines - max_lines + 1, total_lines do
      table.insert(kept, all_lines[i])
    end
  end

  local excerpt = table.concat(kept, "\n")
  if #excerpt > max_bytes then
    truncated = true
    local tail = excerpt:sub(#excerpt - max_bytes + 1)
    local nl = tail:find("\n", 1, true)
    if nl and nl < #tail then
      tail = tail:sub(nl + 1)
    end
    excerpt = tail
  end

  return {
    excerpt = excerpt,
    failed_steps = failed_steps,
    truncated = truncated,
    total_lines = total_lines,
  }
end

---@param opts { query: string, variables?: table<string, any>, hostname?: string }
---@return string[]
local function build_graphql_args(opts)
  local args = { "api", "graphql" }
  local host = util.non_empty(opts.hostname)
  if host and host:lower() ~= "github.com" then
    table.insert(args, "--hostname")
    table.insert(args, host:lower())
  end
  table.insert(args, "-f")
  table.insert(args, "query=" .. tostring(opts.query))

  if type(opts.variables) == "table" then
    local keys = {}
    for k, v in pairs(opts.variables) do
      if v ~= nil and v ~= vim.NIL then
        table.insert(keys, tostring(k))
      end
    end
    table.sort(keys)
    for _, k in ipairs(keys) do
      local v = opts.variables[k]
      if type(v) == "number" or type(v) == "boolean" then
        table.insert(args, "-F")
        table.insert(args, k .. "=" .. tostring(v))
      else
        table.insert(args, "-f")
        table.insert(args, k .. "=" .. tostring(v))
      end
    end
  end
  return args
end

---@param res PideGhResult
---@return table
local function parse_graphql_result(res)
  local trimmed = vim.trim(res.stdout or "")
  local decoded = nil
  if trimmed ~= "" then
    local ok_json, parsed = pcall(vim.json.decode, trimmed)
    if ok_json and type(parsed) == "table" then
      decoded = parsed
    end
  end

  local data = (decoded and type(decoded.data) == "table") and decoded.data or nil
  local gql_errors = {}
  if decoded and type(decoded.errors) == "table" and vim.islist(decoded.errors) then
    for _, item in ipairs(decoded.errors) do
      if type(item) == "table" then
        table.insert(gql_errors, {
          type = util.non_empty(item.type),
          message = util.non_empty(item.message) or tostring(item),
          path = type(item.path) == "table" and item.path or nil,
        })
      elseif type(item) == "string" and item ~= "" then
        table.insert(gql_errors, { message = item })
      end
    end
  end

  if data ~= nil then
    local partial = #gql_errors > 0 or not res.ok
    local first_err = gql_errors[1] and gql_errors[1].message or (not res.ok and res.error or nil)
    return {
      ok = true,
      data = data,
      errors = gql_errors,
      partial = partial,
      error = first_err,
      error_kind = res.error_kind,
      not_found = res.not_found,
    }
  end

  local err_msg = (gql_errors[1] and gql_errors[1].message)
    or res.error
    or "failed to decode gh api graphql JSON"
  local err_kind = res.error_kind
  if res.ok and not decoded then
    err_kind = "parse_error"
  end
  return {
    ok = false,
    data = nil,
    errors = gql_errors,
    partial = false,
    error = err_msg,
    error_kind = err_kind,
    not_found = res.not_found,
  }
end

---@class PideGhGraphqlOpts
---@field query string
---@field variables? table<string, any>
---@field hostname? string
---@field timeout_ms? integer

---@param cwd string
---@param opts PideGhGraphqlOpts
---@return table
function M.graphql(cwd, opts)
  assert(type(opts) == "table" and type(opts.query) == "string", "graphql query is required")
  local args = build_graphql_args(opts)
  return parse_graphql_result(M.run(args, { cwd = cwd, timeout_ms = opts.timeout_ms }))
end

---@param cwd string
---@param endpoint string
---@param opts? { hostname?: string, timeout_ms?: integer }
---@return { ok: boolean, data: any, error: string|nil, error_kind: string|nil, not_found: boolean }
function M.rest_get(cwd, endpoint, opts)
  opts = opts or {}
  local args = { "api", tostring(endpoint) }
  local host = util.non_empty(opts.hostname)
  if host and host:lower() ~= "github.com" then
    table.insert(args, "--hostname")
    table.insert(args, host:lower())
  end
  local res = M.run(args, { cwd = cwd, timeout_ms = opts.timeout_ms })
  if not res.ok then
    return {
      ok = false,
      data = nil,
      error = res.error,
      error_kind = res.error_kind,
      not_found = res.not_found,
    }
  end
  local trimmed = vim.trim(res.stdout or "")
  if trimmed == "" then
    return { ok = true, data = {}, error = nil, error_kind = nil, not_found = false }
  end
  local ok_json, decoded = pcall(vim.json.decode, trimmed)
  if not ok_json then
    return {
      ok = false,
      data = nil,
      error = "failed to decode gh api JSON",
      error_kind = "parse_error",
      not_found = false,
    }
  end
  return { ok = true, data = decoded, error = nil, error_kind = nil, not_found = false }
end

---@param run_id string|integer|nil
---@param opts? { repo?: string, hostname?: string, job_id?: string|integer }
---@return string[]
local function build_run_view_log_args(run_id, opts)
  opts = opts or {}
  local args = { "run", "view" }
  if run_id ~= nil and tostring(run_id) ~= "" then
    table.insert(args, tostring(run_id))
  elseif util.non_empty(opts.job_id and tostring(opts.job_id) or nil) then
    table.insert(args, "--job")
    table.insert(args, tostring(opts.job_id))
  end
  local repo = util.non_empty(opts.repo)
  if repo then
    local host = util.non_empty(opts.hostname)
    if host and host:lower() ~= "github.com" and not repo:match("^[^/%s]+/[^/%s]+/[^/%s]+$") then
      repo = host:lower() .. "/" .. repo
    end
    table.insert(args, "--repo")
    table.insert(args, repo)
  end
  table.insert(args, "--log-failed")
  return args
end

---@param run_id string|integer|nil
---@param opts table
---@param res PideGhResult
---@return table
local function parse_run_view_log_result(run_id, opts, res)
  local run_str = run_id ~= nil and tostring(run_id) or nil
  local job_str = opts.job_id ~= nil and tostring(opts.job_id) or nil
  if not res.ok then
    return {
      ok = false,
      run_id = run_str,
      job_id = job_str,
      excerpt = "",
      failed_steps = {},
      truncated = false,
      total_lines = 0,
      error = res.error or "failed to fetch workflow run logs",
      error_kind = res.error_kind or "logs_unavailable",
      not_found = res.not_found,
    }
  end
  local bounded = bound_failed_log(res.stdout, opts)
  if vim.trim(bounded.excerpt) == "" then
    return {
      ok = false,
      run_id = run_str,
      job_id = job_str,
      excerpt = "",
      failed_steps = bounded.failed_steps,
      truncated = false,
      total_lines = bounded.total_lines,
      error = "failed workflow run log is empty or unavailable",
      error_kind = "logs_unavailable",
      not_found = false,
    }
  end
  return {
    ok = true,
    run_id = run_str,
    job_id = job_str,
    excerpt = bounded.excerpt,
    failed_steps = bounded.failed_steps,
    truncated = bounded.truncated,
    total_lines = bounded.total_lines,
    error = nil,
    error_kind = nil,
    not_found = false,
  }
end

---@class PideGhRunLogOpts
---@field repo? string
---@field hostname? string
---@field job_id? string|integer
---@field max_lines? integer
---@field max_bytes? integer
---@field timeout_ms? integer

---@param cwd string
---@param run_id string|integer|nil
---@param opts? PideGhRunLogOpts
---@return table
function M.run_view_failed_log(cwd, run_id, opts)
  opts = opts or {}
  local args = build_run_view_log_args(run_id, opts)
  local res = M.run(args, { cwd = cwd, timeout_ms = opts.timeout_ms })
  return parse_run_view_log_result(run_id, opts, res)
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
