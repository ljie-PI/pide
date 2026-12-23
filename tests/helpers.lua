--- Shared headless test fixtures, teardown, and UI helpers for pide.nvim suites.
local pide = require("pide")
local util = require("pide.util")

local M = {}

local uv = vim.uv
local source = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = vim.fn.fnamemodify(source, ":p:h")

M.REPO_ROOT = uv.fs_realpath(vim.fn.fnamemodify(tests_dir, ":h"))
  or vim.fn.fnamemodify(tests_dir, ":h")
M.MOCK_PI = M.REPO_ROOT .. "/tests/mock_pi.py"
M.PYTHON = vim.fn.executable("python3") == 1 and "python3" or "python"

local tmp_seq = 0
local DIR_MODE = tonumber("755", 8)
local DEFAULT_REPO_FILES = {
  ["app.lua"] = { "local a = 1", "local b = 2", "local c = 3", "return a + b + c" },
  ["helper.lua"] = {
    "local M = {}",
    "function M.double(x)",
    "  return x * 2",
    "end",
    "return M",
  },
}
local seed_repo_dir = nil
local seed_cleanup_registered = false

---@param value any
---@return string
local function format_value(value)
  return vim.inspect(value, { newline = " ", indent = "" })
end

---@param msg? string
---@return string
local function format_prefix(msg)
  return msg ~= nil and (tostring(msg) .. ": ") or ""
end

--- Assert that `actual` deeply equals `expected`.
---@param actual any
---@param expected any
---@param msg? string
---@return any
function M.assert_eq(actual, expected, msg)
  if not vim.deep_equal(actual, expected) then
    error(
      string.format(
        "%sexpected %s, got %s",
        format_prefix(msg),
        format_value(expected),
        format_value(actual)
      ),
      2
    )
  end
  return actual
end

--- Assert that string `haystack` contains literal substring `needle`, or table `haystack` contains
--- an element deeply equal to `needle`.
---@param haystack string|table
---@param needle any
---@param msg? string
---@return string|table
function M.assert_contains(haystack, needle, msg)
  local prefix = format_prefix(msg)
  if type(haystack) ~= "string" and type(haystack) ~= "table" then
    error(
      string.format(
        "%sexpected string or table containing %s, got %s",
        prefix,
        format_value(needle),
        format_value(haystack)
      ),
      2
    )
  end
  if type(haystack) == "string" then
    if type(needle) ~= "string" then
      error(
        string.format(
          "%sexpected string needle, got %s (haystack: %s)",
          prefix,
          format_value(needle),
          format_value(haystack)
        ),
        2
      )
    end
    if haystack:find(needle, 1, true) ~= nil then
      return haystack
    end
  else
    for _, v in pairs(haystack) do
      if vim.deep_equal(v, needle) then
        return haystack
      end
    end
  end
  error(
    string.format(
      "%sexpected %s to contain %s",
      prefix,
      format_value(haystack),
      format_value(needle)
    ),
    2
  )
end

--- Assert that string `text` matches Lua `pattern`.
---@param text string
---@param pattern string
---@param msg? string
---@return string
function M.assert_match(text, pattern, msg)
  local prefix = format_prefix(msg)
  if type(text) ~= "string" then
    error(
      string.format(
        "%sexpected string matching %s, got %s",
        prefix,
        format_value(pattern),
        format_value(text)
      ),
      2
    )
  end
  if type(pattern) ~= "string" then
    error(
      string.format(
        "%sexpected string pattern, got %s (text: %s)",
        prefix,
        format_value(pattern),
        format_value(text)
      ),
      2
    )
  end
  if text:find(pattern) == nil then
    error(
      string.format(
        "%sexpected %s to match pattern %s",
        prefix,
        format_value(text),
        format_value(pattern)
      ),
      2
    )
  end
  return text
end

---@class PideTestSuite
---@field test fun(name: string, fn: fun())
---@field run fun()

--- Create a test suite runner with unified PASS/FAIL output and exit handling.
---@param label string
---@return PideTestSuite
function M.new_suite(label)
  assert(type(label) == "string" and label ~= "", "new_suite requires a non-empty label")
  local tests = {}

  ---@param name string
  ---@param fn fun()
  local function test(name, fn)
    assert(type(name) == "string" and name ~= "", "test requires a non-empty name")
    assert(type(fn) == "function", "test requires a callback function")
    table.insert(tests, { name = name, fn = fn })
  end

  local function run()
    for _, t in ipairs(tests) do
      local ok, err = pcall(t.fn)
      if not ok then
        io.stderr:write(string.format("FAIL: %s\n%s\n", t.name, tostring(err)))
        vim.cmd("cquit 1")
        return
      end
      print("PASS: " .. t.name)
    end
    print(string.format("%s tests passed (%d/%d)", label, #tests, #tests))
    vim.cmd("qall!")
  end

  return {
    test = test,
    run = run,
  }
end

---@param path string
---@return boolean
local function path_exists(path)
  return vim.fn.filereadable(path) == 1 or vim.fn.isdirectory(path) == 1 or uv.fs_lstat(path) ~= nil
end

---@param cwd string
---@param ... string
---@return string
function M.git(cwd, ...)
  local out, err = util.run_git(cwd, { ... })
  assert(out ~= nil, "git failed: " .. tostring(err))
  return vim.trim(out)
end

---@param cmd any
---@return boolean
function M.is_git_cmd(cmd)
  local exe = type(cmd) == "table" and type(cmd[1]) == "string" and cmd[1]:lower() or ""
  return exe == "git"
    or exe == "git.exe"
    or exe:match("[/\\]git$") ~= nil
    or exe:match("[/\\]git%.exe$") ~= nil
end

---@class PideTestGitSpawnTracker
---@field cmds string[][]
---@field lines string[]
---@field count fun(): integer
---@field stop fun()

--- Intercept `vim.system` to record spawned git commands until `stop()` or `ctx` cleanup.
---@param ctx? { on_cleanup?: fun(label: string, fn: fun()) }
---@return PideTestGitSpawnTracker
function M.track_git_spawns(ctx)
  local orig_system = vim.system
  local active = true
  local cmds = {}
  local lines = {}

  local function stop()
    if active then
      active = false
      vim.system = orig_system
    end
  end

  if type(ctx) == "table" and type(ctx.on_cleanup) == "function" then
    ctx.on_cleanup("restore vim.system", stop)
  end

  vim.system = function(cmd, opts, on_exit)
    if M.is_git_cmd(cmd) then
      table.insert(cmds, cmd)
      table.insert(lines, table.concat(cmd, " "))
    end
    return orig_system(cmd, opts, on_exit)
  end

  return {
    cmds = cmds,
    lines = lines,
    count = function()
      return #cmds
    end,
    stop = stop,
  }
end

---@param path? string
function M.rm_rf(path)
  if not path or path == "" or not path_exists(path) then
    return
  end
  assert(vim.fn.delete(path, "rf") == 0, "failed to remove temp path: " .. path)
  assert(not path_exists(path), "temp path still exists after delete: " .. path)
end

---@class PideTestCleanupStep
---@field label? string
---@field fn? fun()
---@field [1]? string|fun()
---@field [2]? fun()

---@param ok boolean
---@param err any
---@param steps? (PideTestCleanupStep|fun())[]
function M.finalize(ok, err, steps)
  local cleanup_errs = {}
  for idx, step in ipairs(steps or {}) do
    local label
    local step_fn
    if type(step) == "function" then
      label = string.format("step#%d", idx)
      step_fn = step
    elseif type(step) == "table" then
      label = step.label or (type(step[1]) == "string" and step[1]) or string.format("step#%d", idx)
      step_fn = step.fn
        or (type(step[2]) == "function" and step[2])
        or (type(step[1]) == "function" and step[1])
    end
    if type(step_fn) ~= "function" then
      table.insert(cleanup_errs, string.format("[%s] invalid cleanup step", tostring(label or idx)))
    else
      local c_ok, c_err = pcall(step_fn)
      if not c_ok then
        table.insert(cleanup_errs, string.format("[%s] %s", label, tostring(c_err)))
      end
    end
  end
  if #cleanup_errs > 0 then
    local cleanup_msg = "cleanup failed:\n  " .. table.concat(cleanup_errs, "\n  ")
    if not ok then
      error(tostring(err) .. "\n" .. cleanup_msg, 0)
    end
    error(cleanup_msg, 0)
  end
  if not ok then
    error(err, 0)
  end
end

---@param prefix? string
---@return string
function M.make_temp_dir(prefix)
  tmp_seq = tmp_seq + 1
  local dir =
    string.format("%s/.pide-test-%s-%d-%d", M.REPO_ROOT, prefix or "tmp", vim.fn.getpid(), tmp_seq)
  assert(vim.fn.mkdir(dir, "p") == 1, "failed to create temp dir: " .. dir)
  return uv.fs_realpath(dir) or dir
end

-- Keep temp roots outside REPO_ROOT so git discovery and sibling worktrees never nest in pide.
---@param prefix? string
---@return string
function M.make_external_temp_dir(prefix)
  tmp_seq = tmp_seq + 1
  local dir = string.format("%s-%s-%d", vim.fn.tempname(), prefix or "pide", tmp_seq)
  assert(vim.fn.mkdir(dir, "p") == 1, "failed to create external temp dir: " .. dir)
  local real = uv.fs_realpath(dir) or dir
  assert(
    not util.is_path_within(real, M.REPO_ROOT),
    "external temp dir must be outside REPO_ROOT: " .. real
  )
  return real
end

---@param dir string
---@param files table<string, string[]>
local function init_git_repo(dir, files)
  M.git(dir, "init", "-b", "main", "--template=" .. tests_dir .. "/git_template")
  local rel_paths = {}
  for rel, lines in pairs(files) do
    local full = dir .. "/" .. rel
    vim.fn.mkdir(vim.fn.fnamemodify(full, ":h"), "p")
    vim.fn.writefile(lines, full)
    table.insert(rel_paths, rel)
  end
  table.sort(rel_paths)
  M.git(dir, "add", unpack(rel_paths))
  M.git(dir, "-c", "gc.auto=0", "-c", "maintenance.auto=false", "commit", "-m", "init")
end

---@param src string
---@param dst string
local function copy_dir_recursive(src, dst)
  local req, scan_err = uv.fs_scandir(src)
  assert(req ~= nil, string.format("fs_scandir failed for %s: %s", src, tostring(scan_err)))
  while true do
    local name, typ = uv.fs_scandir_next(req)
    if not name then
      break
    end
    local src_path = src .. "/" .. name
    local dst_path = dst .. "/" .. name
    if not typ then
      local st, st_err = uv.fs_lstat(src_path)
      assert(st ~= nil, string.format("fs_lstat failed for %s: %s", src_path, tostring(st_err)))
      typ = st.type
    end
    if typ == "directory" then
      local ok_mk, mk_err = uv.fs_mkdir(dst_path, DIR_MODE)
      if not ok_mk then
        local dst_st = uv.fs_stat(dst_path)
        assert(
          dst_st and dst_st.type == "directory",
          string.format("fs_mkdir failed for %s: %s", dst_path, tostring(mk_err))
        )
      end
      copy_dir_recursive(src_path, dst_path)
    elseif typ == "file" then
      local ok_cp, cp_err = uv.fs_copyfile(src_path, dst_path)
      assert(
        ok_cp,
        string.format("fs_copyfile failed %s -> %s: %s", src_path, dst_path, tostring(cp_err))
      )
    else
      error(string.format("unsupported entry type %s at %s", tostring(typ), src_path), 0)
    end
  end
end

local function cleanup_seed_repo()
  local dir = seed_repo_dir
  seed_repo_dir = nil
  if dir then
    pcall(M.rm_rf, dir)
  end
end

---@return string
local function ensure_default_seed_repo()
  if seed_repo_dir then
    local st = uv.fs_stat(seed_repo_dir .. "/.git")
    if st and st.type == "directory" then
      return seed_repo_dir
    end
    cleanup_seed_repo()
  end
  local dir = M.make_external_temp_dir("git-seed")
  local ok, err = pcall(init_git_repo, dir, DEFAULT_REPO_FILES)
  if not ok then
    pcall(M.rm_rf, dir)
    error(err, 0)
  end
  seed_repo_dir = dir
  if not seed_cleanup_registered then
    seed_cleanup_registered = true
    vim.api.nvim_create_autocmd("VimLeavePre", {
      callback = cleanup_seed_repo,
    })
  end
  return seed_repo_dir
end

--- Return the per-process read-only default git seed repository path, if initialized.
---@return string|nil
function M.default_git_seed_dir()
  return seed_repo_dir
end

---@class PideTestGitRepoOpts
---@field files? table<string, string[]>

---@param parent_or_dir string
---@param name_or_opts? string|PideTestGitRepoOpts
---@param maybe_opts? PideTestGitRepoOpts
---@return string
function M.make_git_repo(parent_or_dir, name_or_opts, maybe_opts)
  local dir = parent_or_dir
  local opts = {}
  if type(name_or_opts) == "string" then
    dir = parent_or_dir .. "/" .. name_or_opts
    opts = maybe_opts or {}
  elseif type(name_or_opts) == "table" then
    opts = name_or_opts
  end
  assert(vim.fn.mkdir(dir, "p") == 1, "failed to create repo dir: " .. dir)
  if opts.files ~= nil then
    init_git_repo(dir, opts.files)
  else
    copy_dir_recursive(ensure_default_seed_repo(), dir)
  end
  return uv.fs_realpath(dir) or dir
end

--- Create two independent git repositories that share the same leaf directory name.
---@param parent_dir string
---@param name? string
---@param opts? PideTestGitRepoOpts
---@return string repo_a
---@return string repo_b
function M.make_twin_repos(parent_dir, name, opts)
  local leaf = name or "repo"
  local left = M.make_git_repo(parent_dir .. "/left", leaf, opts)
  local right = M.make_git_repo(parent_dir .. "/right", leaf, opts)
  return left, right
end

--- Create a linked git worktree attached to `repo`.
---@param repo string
---@param wt_dir string
---@param branch string
---@return string
function M.make_linked_worktree(repo, wt_dir, branch)
  assert(
    vim.fn.mkdir(vim.fn.fnamemodify(wt_dir, ":h"), "p") == 1,
    "failed to create parent dir for worktree: " .. wt_dir
  )
  M.git(repo, "worktree", "add", "-b", branch, wt_dir)
  return uv.fs_realpath(wt_dir) or wt_dir
end

---@class PideTestChildHandle
---@field proc vim.SystemObj
---@field script_dir string

--- Start a headless child Neovim running `code` without blocking.
---@param code string
---@return PideTestChildHandle
function M.start_child_nvim(code)
  local script_dir = M.make_temp_dir("child-nvim")
  local script_path = script_dir .. "/script.lua"
  local wrapped = string.format(
    [[
local ok_run, run_err = pcall(function()
%s
end)
if not ok_run then
  io.stderr:write(tostring(run_err) .. "\n")
  vim.cmd("cquit 1")
end
vim.cmd("qall!")
]],
    code
  )
  local ok_write = vim.fn.writefile(vim.split(wrapped, "\n", { plain = true }), script_path) == 0
  if not ok_write then
    M.rm_rf(script_dir)
    error("failed to write child nvim script: " .. script_path, 0)
  end
  local proc = vim.system({
    "nvim",
    "--headless",
    "-u",
    M.REPO_ROOT .. "/tests/minimal_init.lua",
    "-l",
    script_path,
  }, { cwd = M.REPO_ROOT, text = true })
  return { proc = proc, script_dir = script_dir }
end

--- Wait for a started child Neovim handle and clean up its temporary script directory.
---@param handle PideTestChildHandle
---@param timeout_ms? integer
---@return vim.SystemCompleted
function M.wait_child_nvim(handle, timeout_ms)
  local res = nil
  local ok, err = pcall(function()
    res = handle.proc:wait(timeout_ms or 15000)
    assert(
      res.code == 0,
      string.format(
        "child nvim failed (%s): %s %s",
        tostring(res.code),
        res.stdout or "",
        res.stderr or ""
      )
    )
  end)
  M.finalize(ok, err, {
    {
      label = "remove child nvim script",
      fn = function()
        M.rm_rf(handle.script_dir)
      end,
    },
  })
  return res
end

---@param code string
---@param timeout_ms? integer
---@return vim.SystemCompleted
function M.run_child_nvim(code, timeout_ms)
  return M.wait_child_nvim(M.start_child_nvim(code), timeout_ms)
end

---@param path string
---@return string
function M.read_file(path)
  local f = assert(io.open(path, "rb"))
  local data = f:read("*a")
  f:close()
  return data
end

--- Parse a JSONL file (e.g. mock_pi --trace-log) into a list of decoded tables.
---@param path string
---@return table[]
function M.read_jsonl(path)
  if vim.fn.filereadable(path) ~= 1 then
    return {}
  end
  local entries = {}
  for _, line in ipairs(vim.fn.readfile(path)) do
    local trimmed = vim.trim(line)
    if trimmed ~= "" then
      table.insert(entries, vim.json.decode(trimmed))
    end
  end
  return entries
end

--- Capture .pide JSON files, git HEAD, working-tree status, and index entries for a repo.
---@param repo string
---@return table
function M.snapshot_repo_state(repo)
  local pide_dir = repo .. "/.pide"
  local pide_json = {}
  if vim.fn.isdirectory(pide_dir) == 1 then
    local found = vim.fn.globpath(pide_dir, "**/*.json", false, true)
    table.sort(found)
    local norm_prefix = util.normalize_path(pide_dir) .. "/"
    for _, full in ipairs(found) do
      local norm_full = util.normalize_path(full)
      local rel = vim.startswith(norm_full, norm_prefix) and norm_full:sub(#norm_prefix + 1)
        or vim.fn.fnamemodify(full, ":t")
      local raw = M.read_file(full)
      local ok_dec, decoded = pcall(vim.json.decode, raw)
      local entry = { raw = raw }
      if ok_dec then
        entry.decoded = decoded
      else
        entry.decode_err = tostring(decoded)
      end
      pide_json[rel] = entry
    end
  end
  local status_out, status_err = util.run_git(repo, { "status", "--porcelain" })
  assert(status_out ~= nil, "git status failed: " .. tostring(status_err))
  return {
    head = M.git(repo, "rev-parse", "HEAD"),
    status = (status_out:gsub("[\r\n]+$", "")),
    index = M.git(repo, "ls-files", "--stage"),
    pide_json = pide_json,
  }
end

---@class PideTestRecordingPrOpts
---@field gh_handler? fun(args: string[], run_opts: table): table
---@field push_handler? fun(args: string[], run_opts: table): table
---@field remote_head_handler? fun(args: string[], run_opts: table): table

--- Create recording `gh`, `git push`, and remote head runners capturing cwd, argv, SHA, and counts.
---@param opts? PideTestRecordingPrOpts
---@return table
function M.make_recording_pr_runners(opts)
  opts = opts or {}
  local records = {}
  local counts = { gh = 0, push = 0, pr_create = 0, pr_list = 0, pr_view = 0, remote_head = 0 }
  local seq = 0
  local last_pushed_sha = nil
  local last_created = nil

  local function resolve_commit(cwd, ref)
    if type(cwd) ~= "string" or cwd == "" then
      return nil
    end
    local target = (type(ref) == "string" and ref ~= "") and ref or "HEAD"
    local out = util.run_git(cwd, { "rev-parse", "--verify", target .. "^{commit}" })
    if not out and target ~= "HEAD" then
      out = util.run_git(cwd, { "rev-parse", "HEAD" })
    end
    return out and vim.trim(out) or nil
  end

  local function extract_flag_value(args, flag)
    for i = 1, #(args or {}) - 1 do
      if args[i] == flag then
        return args[i + 1]
      end
    end
    return nil
  end

  local function extract_push_src_ref(args, run_opts)
    local refspec = nil
    local positional = {}
    for i = 2, #(args or {}) do
      local arg = args[i]
      if type(arg) == "string" and not vim.startswith(arg, "-") then
        table.insert(positional, arg)
      end
    end
    if #positional >= 2 then
      refspec = positional[2]
    elseif type(run_opts.branch) == "string" and run_opts.branch ~= "" then
      refspec = run_opts.branch
    end
    if type(refspec) == "string" and refspec ~= "" then
      local colon = refspec:find(":", 1, true)
      local src = colon and refspec:sub(1, colon - 1) or refspec
      src = src:gsub("^%+", "")
      if src ~= "" then
        return src
      end
    end
    return "HEAD"
  end

  local function gh_runner(args, run_opts)
    run_opts = run_opts or {}
    seq = seq + 1
    counts.gh = counts.gh + 1
    local head_ref = nil
    if args[1] == "pr" and args[2] == "create" then
      counts.pr_create = counts.pr_create + 1
      head_ref = extract_flag_value(args, "--head")
    elseif args[1] == "pr" and args[2] == "list" then
      counts.pr_list = counts.pr_list + 1
    elseif args[1] == "pr" and args[2] == "view" then
      counts.pr_view = counts.pr_view + 1
    end
    local resolved_head = resolve_commit(run_opts.cwd, head_ref)
    table.insert(records, {
      seq = seq,
      kind = "gh",
      cwd = run_opts.cwd,
      argv = vim.list_slice(args),
      head_sha = resolved_head,
    })
    if opts.gh_handler then
      return opts.gh_handler(args, run_opts)
    end
    if args[1] == "auth" and args[2] == "status" then
      return { ok = true, code = 0, stdout = "Logged in to github.com", stderr = "" }
    end
    if args[1] == "repo" and args[2] == "view" then
      return {
        ok = true,
        code = 0,
        stdout = vim.json.encode({
          nameWithOwner = "pide-test/demo",
          defaultBranchRef = { name = "main" },
          url = "https://github.com/pide-test/demo",
        }),
        stderr = "",
      }
    end
    if args[1] == "pr" and args[2] == "create" then
      local repo = extract_flag_value(args, "--repo") or "pide-test/demo"
      last_created = {
        number = 1,
        url = "https://github.com/" .. repo .. "/pull/1",
        repo = repo,
        headRefName = extract_flag_value(args, "--head"),
        headRefOid = last_pushed_sha or resolved_head,
        baseRefName = extract_flag_value(args, "--base"),
        isDraft = vim.tbl_contains(args, "--draft"),
        title = extract_flag_value(args, "--title"),
      }
      return {
        ok = true,
        code = 0,
        stdout = last_created.url .. "\n",
        stderr = "",
      }
    end
    if args[1] == "pr" and args[2] == "view" then
      local rec_pr = last_created
        or {
          number = 1,
          url = tostring(args[3] or "https://github.com/pide-test/demo/pull/1"),
          repo = "pide-test/demo",
          headRefName = "HEAD",
          headRefOid = last_pushed_sha or resolved_head,
          baseRefName = "main",
          isDraft = false,
          title = "PR",
        }
      return {
        ok = true,
        code = 0,
        stdout = vim.json.encode({
          number = rec_pr.number,
          url = rec_pr.url,
          state = "OPEN",
          headRefName = rec_pr.headRefName,
          headRefOid = rec_pr.headRefOid,
          baseRefName = rec_pr.baseRefName,
          isDraft = rec_pr.isDraft,
          title = rec_pr.title,
          baseRepository = { nameWithOwner = rec_pr.repo },
        }),
        stderr = "",
      }
    end
    if args[1] == "pr" and args[2] == "list" then
      return { ok = true, code = 0, stdout = "[]", stderr = "" }
    end
    return { ok = false, code = 1, stdout = "", stderr = "unexpected gh call" }
  end

  local function push_runner(args, run_opts)
    run_opts = run_opts or {}
    seq = seq + 1
    counts.push = counts.push + 1
    local resolved = resolve_commit(run_opts.cwd, extract_push_src_ref(args, run_opts))
    table.insert(records, {
      seq = seq,
      kind = "push",
      cwd = run_opts.cwd,
      argv = vim.list_slice(args),
      head_sha = resolved,
      remote = run_opts.remote,
      push_url = run_opts.push_url,
      target = run_opts.target,
      branch = run_opts.branch,
      target_ref = run_opts.target_ref,
      refspec = run_opts.refspec,
    })
    local res
    if opts.push_handler then
      res = opts.push_handler(args, run_opts)
    else
      res = { ok = true, code = 0, stdout = "", stderr = "" }
    end
    if type(res) == "table" and (res.ok == true or (res.ok == nil and tonumber(res.code) == 0)) then
      last_pushed_sha = resolved
    end
    return res
  end

  local function remote_head_runner(args, run_opts)
    run_opts = run_opts or {}
    seq = seq + 1
    counts.remote_head = counts.remote_head + 1
    local sha = last_pushed_sha or resolve_commit(run_opts.cwd, "HEAD")
    table.insert(records, {
      seq = seq,
      kind = "remote_head",
      cwd = run_opts.cwd,
      argv = vim.list_slice(args),
      target = run_opts.target,
      target_ref = run_opts.target_ref,
      head_sha = sha,
    })
    if opts.remote_head_handler then
      return opts.remote_head_handler(args, run_opts)
    end
    local ref = run_opts.target_ref or (args and args[4]) or "refs/heads/main"
    return {
      ok = true,
      code = 0,
      stdout = sha and string.format("%s\t%s\n", sha, ref) or "",
      stderr = "",
    }
  end

  return {
    gh_runner = gh_runner,
    push_runner = push_runner,
    remote_head_runner = remote_head_runner,
    records = records,
    counts = counts,
  }
end

---@param buf integer
---@return string
function M.buf_text(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

---@param pred fun(): boolean
---@param timeout_ms? integer
---@param msg? string
function M.wait_for(pred, timeout_ms, msg)
  local ok = vim.wait(timeout_ms or 5000, pred, 15)
  assert(ok, msg or "timed out waiting for condition")
end

---@param target table|string
---@return table|nil
local function resolve_gate_client(target)
  if type(target) == "table" then
    if type(target.notify) == "function" then
      return target
    end
    if type(target.client) == "table" and type(target.client.notify) == "function" then
      return target.client
    end
    if type(target.id) == "string" then
      local rt = require("pide.thread.runtime").get(target.id)
      return rt and rt.client or nil
    end
  elseif type(target) == "string" then
    local rt = require("pide.thread.runtime").get(target)
    return rt and rt.client or nil
  end
  return nil
end

--- Send a one-way mock_pi control notification to release a paused gate token.
---@param target table|string transport_pi client, runtime/thread table, or thread id
---@param gate string
---@return boolean, string|nil
function M.release_gate(target, gate)
  local client = resolve_gate_client(target)
  if type(client) ~= "table" or type(client.notify) ~= "function" then
    return false, "release_gate requires a live transport client"
  end
  if type(gate) ~= "string" or gate == "" then
    return false, "release_gate requires a non-empty gate token"
  end
  return client:notify({
    type = "notify",
    event = "mock_release_gate",
    gate = gate,
  })
end

function M.reset_all_modules()
  pide.reset_all()
end

---@param orig_cwd string
function M.cleanup_nvim(orig_cwd)
  pcall(vim.cmd, "stopinsert")
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(w) then
      local cfg_ok, cfg = pcall(vim.api.nvim_win_get_config, w)
      if cfg_ok and cfg and cfg.relative and cfg.relative ~= "" then
        pcall(vim.api.nvim_win_close, w, true)
      end
    end
  end
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(w) then
      pcall(vim.api.nvim_set_option_value, "winfixbuf", false, { win = w })
      pcall(vim.api.nvim_set_option_value, "diff", false, { win = w })
    end
  end
  vim.cmd("silent! tabonly!")
  vim.cmd("silent! only!")
  vim.cmd("silent! enew!")
  local cur_buf = vim.api.nvim_get_current_buf()
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if b ~= cur_buf and vim.api.nvim_buf_is_valid(b) then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
  vim.cmd("silent! cd " .. vim.fn.fnameescape(orig_cwd))
  local actual_cwd = util.normalize_path(vim.fn.getcwd())
  local expected_cwd = util.normalize_path(orig_cwd)
  assert(
    util.path_eq(actual_cwd, expected_cwd),
    string.format(
      "failed to restore cwd: expected %s, got %s",
      tostring(expected_cwd),
      tostring(actual_cwd)
    )
  )
end

---@class PideTestWorkspaceOpts
---@field prefix? string
---@field repo_name? string
---@field reply_rules? table
---@field trace_log? boolean|string
---@field open_default? boolean
---@field skip_git_cache_refresh? boolean Skip async git_cache refresh (default true)
---@field external_temp? boolean
---@field create_repo? boolean
---@field files? table<string, string[]>
---@field setup? boolean
---@field setup_opts? table
---@field mapleader? string

---@class PideTestWorkspaceCtx
---@field run_dir string
---@field repo string|nil
---@field ws table|nil
---@field cmd string[]
---@field trace_log string|nil
---@field on_cleanup fun(label: string|fun(), cleanup_fn?: fun())
---@field track_path fun(path: string): string

---@param opts string|PideTestWorkspaceOpts|fun(ctx: PideTestWorkspaceCtx)
---@param fn? fun(ctx: PideTestWorkspaceCtx)
---@return any
function M.with_workspace(opts, fn)
  if type(opts) == "string" then
    opts = { prefix = opts }
  elseif type(opts) == "function" then
    fn = opts
    opts = {}
  end
  opts = opts or {}
  assert(type(fn) == "function", "with_workspace requires a callback function")

  local orig_cwd = vim.fn.getcwd()
  local orig_cols = vim.o.columns
  local orig_diffopt = vim.o.diffopt
  local orig_showtabline = vim.o.showtabline
  local orig_tabline = vim.o.tabline
  local orig_mapleader = vim.g.mapleader
  local orig_notify = vim.notify

  local run_dir = nil
  local extra_cleanups = {}
  local tracked_paths = {}

  local function on_cleanup(label, cleanup_fn)
    if type(label) == "function" and cleanup_fn == nil then
      cleanup_fn = label
      label = string.format("cleanup#%d", #extra_cleanups + 1)
    end
    assert(type(cleanup_fn) == "function", "on_cleanup requires a function")
    table.insert(extra_cleanups, { label = label, fn = cleanup_fn })
  end

  local function track_path(p)
    if p and p ~= "" then
      table.insert(tracked_paths, p)
    end
    return p
  end

  local ok, res_or_err = pcall(function()
    local make_dir = opts.external_temp and M.make_external_temp_dir or M.make_temp_dir
    run_dir = make_dir(opts.prefix or "ws")

    local cmd = { M.PYTHON, "-u", M.MOCK_PI }
    if opts.reply_rules then
      local rules_path = run_dir .. "/.mock-reply-rules.json"
      vim.fn.writefile({ vim.json.encode(opts.reply_rules) }, rules_path)
      table.insert(cmd, "--reply-rules")
      table.insert(cmd, rules_path)
    end
    local trace_log = nil
    if opts.trace_log then
      trace_log = type(opts.trace_log) == "string" and opts.trace_log
        or (run_dir .. "/.mock-pi-trace.jsonl")
      table.insert(cmd, "--trace-log")
      table.insert(cmd, trace_log)
    end

    if opts.setup ~= false then
      vim.g.mapleader = opts.mapleader ~= nil and opts.mapleader or " "
      local setup_cfg = vim.tbl_deep_extend("force", {
        agent = { command = cmd },
      }, opts.setup_opts or {})
      pide.setup(setup_cfg)
    elseif opts.mapleader ~= nil then
      vim.g.mapleader = opts.mapleader
    end

    local repo = nil
    local ws = nil
    if opts.create_repo ~= false then
      local repo_opts = opts.files and { files = opts.files } or nil
      repo = M.make_git_repo(run_dir, opts.repo_name or "repo", repo_opts)
      if opts.open_default ~= false then
        local workspace = require("pide.workspace")
        local skip_cache = opts.skip_git_cache_refresh ~= false
        if skip_cache then
          workspace.set_git_status_runner(function(_, _, cb)
            cb({ ok = false, code = 1, stdout = "", stderr = "skipped in test" })
            return nil
          end)
        end
        ws = assert(workspace.open_default(repo, {
          silent = true,
          skip_git_cache_refresh = skip_cache,
        }))
      end
    end

    return fn({
      run_dir = run_dir,
      repo = repo,
      ws = ws,
      cmd = cmd,
      trace_log = trace_log,
      on_cleanup = on_cleanup,
      track_path = track_path,
    })
  end)

  local steps = {}
  for i = #extra_cleanups, 1, -1 do
    table.insert(steps, extra_cleanups[i])
  end
  table.insert(steps, {
    label = "restore vim.notify",
    fn = function()
      vim.notify = orig_notify
    end,
  })
  table.insert(steps, {
    label = "reset_all_modules",
    fn = M.reset_all_modules,
  })
  table.insert(steps, {
    label = "restore vim options",
    fn = function()
      vim.o.columns = orig_cols
      vim.o.diffopt = orig_diffopt
      vim.o.showtabline = orig_showtabline
      vim.o.tabline = orig_tabline
      vim.g.mapleader = orig_mapleader
    end,
  })
  table.insert(steps, {
    label = "cleanup_nvim",
    fn = function()
      M.cleanup_nvim(orig_cwd)
    end,
  })
  for i = #tracked_paths, 1, -1 do
    local p = tracked_paths[i]
    table.insert(steps, {
      label = "remove tracked path " .. p,
      fn = function()
        M.rm_rf(p)
      end,
    })
  end
  if run_dir then
    table.insert(steps, {
      label = "remove run_dir",
      fn = function()
        M.rm_rf(run_dir)
      end,
    })
  end

  M.finalize(ok, res_or_err, steps)
  return res_or_err
end

return M
