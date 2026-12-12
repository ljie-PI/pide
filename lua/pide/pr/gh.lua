--- Thin `gh` CLI wrapper over `pide.process` with an injectable runner for tests.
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

function M.reset()
  custom_runner = nil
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

return M
