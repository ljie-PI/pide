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

---@type (fun(args: string[], opts: PideGhRunOpts): table)|nil
local custom_runner = nil

---@type (fun(args: string[], opts: PideGitPushOpts): table)|nil
local custom_push_runner = nil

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
  return {
    ok = ok,
    code = code,
    stdout = stdout,
    stderr = stderr,
    error = err,
    not_found = not_found,
  }
end

---@param fn (fun(args: string[], opts: PideGhRunOpts): table)|nil
function M.set_runner(fn)
  assert(fn == nil or type(fn) == "function", "gh runner must be a function or nil")
  custom_runner = fn
end

---@class PideGitPushOpts
---@field cwd? string
---@field remote? string
---@field branch? string
---@field timeout_ms? integer

---@param fn (fun(args: string[], opts: PideGitPushOpts): table)|nil
function M.set_push_runner(fn)
  assert(fn == nil or type(fn) == "function", "git push runner must be a function or nil")
  custom_push_runner = fn
end

function M.reset()
  custom_runner = nil
  custom_push_runner = nil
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

---@param cwd string
---@param opts PideGhPrCreateOpts
---@return PideGhPrCreateResult
function M.pr_create(cwd, opts)
  assert(type(opts) == "table", "pr_create opts must be a table")
  local args = {
    "pr",
    "create",
    "--base",
    tostring(opts.base),
    "--head",
    tostring(opts.head),
    "--title",
    tostring(opts.title),
    "--body",
    tostring(opts.body or ""),
  }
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
  }
end

---@param cwd string
---@param remote string
---@param branch string
---@param override_runner? fun(args: string[], opts: PideGitPushOpts): table
---@return PideGhResult
function M.git_push(cwd, remote, branch, override_runner)
  local args = { "push", "-u", remote, branch }
  local run_opts = {
    cwd = util.non_empty(cwd) or vim.fn.getcwd(),
    remote = remote,
    branch = branch,
    timeout_ms = DEFAULT_TIMEOUT_MS,
  }

  local runner = type(override_runner) == "function" and override_runner or custom_push_runner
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
