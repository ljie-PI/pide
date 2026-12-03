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

local tmp_seq = 0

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
    real ~= M.REPO_ROOT and not vim.startswith(real, M.REPO_ROOT .. "/"),
    "external temp dir must be outside REPO_ROOT: " .. real
  )
  return real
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
  M.git(dir, "init", "-b", "main")
  M.git(dir, "config", "user.email", "test@pide.local")
  M.git(dir, "config", "user.name", "Pide Test")

  local files = opts.files
    or {
      ["app.lua"] = { "local a = 1", "local b = 2", "local c = 3", "return a + b + c" },
      ["helper.lua"] = {
        "local M = {}",
        "function M.double(x)",
        "  return x * 2",
        "end",
        "return M",
      },
    }
  local rel_paths = {}
  for rel, lines in pairs(files) do
    local full = dir .. "/" .. rel
    vim.fn.mkdir(vim.fn.fnamemodify(full, ":h"), "p")
    vim.fn.writefile(lines, full)
    table.insert(rel_paths, rel)
  end
  table.sort(rel_paths)
  M.git(dir, "add", unpack(rel_paths))
  M.git(dir, "commit", "-m", "init")
  return uv.fs_realpath(dir) or dir
end

---@param code string
---@param timeout_ms? integer
---@return vim.SystemCompleted
function M.run_child_nvim(code, timeout_ms)
  local script_dir = M.make_temp_dir("child-nvim")
  local script_path = script_dir .. "/script.lua"
  local res = nil

  local ok, err = pcall(function()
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
    assert(
      vim.fn.writefile(vim.split(wrapped, "\n", { plain = true }), script_path) == 0,
      "failed to write child nvim script: " .. script_path
    )
    res = vim
      .system({
        "nvim",
        "--headless",
        "-u",
        M.REPO_ROOT .. "/tests/minimal_init.lua",
        "-l",
        script_path,
      }, { cwd = M.REPO_ROOT, text = true })
      :wait(timeout_ms or 15000)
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
        M.rm_rf(script_dir)
      end,
    },
  })
  return res
end

---@param path string
---@return string
function M.read_file(path)
  local f = assert(io.open(path, "rb"))
  local data = f:read("*a")
  f:close()
  return data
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
  local actual_cwd = uv.fs_realpath(vim.fn.getcwd())
  local expected_cwd = uv.fs_realpath(orig_cwd) or orig_cwd
  assert(
    actual_cwd == expected_cwd,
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
---@field open_default? boolean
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

    local cmd = { "python3", "-u", M.MOCK_PI }
    if opts.reply_rules then
      local rules_path = run_dir .. "/.mock-reply-rules.json"
      vim.fn.writefile({ vim.json.encode(opts.reply_rules) }, rules_path)
      table.insert(cmd, "--reply-rules")
      table.insert(cmd, rules_path)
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
        ws = assert(require("pide.workspace").open_default(repo, { silent = true }))
      end
    end

    return fn({
      run_dir = run_dir,
      repo = repo,
      ws = ws,
      cmd = cmd,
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

---@class PideTestCommentOpts
---@field ws_id? string
---@field win? integer
---@field start_line? integer
---@field end_line? integer
---@field visual? boolean
---@field text string|string[]
---@field keep_open? boolean

---@param opts PideTestCommentOpts
---@return table
function M.create_comment_via_leader(opts)
  local comment_float = require("pide.comment_float")
  local comments = require("pide.comments")
  local keys = require("pide.keys")

  if opts.win then
    vim.api.nvim_set_current_win(opts.win)
    vim.api.nvim_win_set_cursor(opts.win, { opts.start_line or 1, 0 })
  end
  keys.arm_leader_seq({
    start_line = opts.start_line,
    end_line = opts.end_line or opts.start_line,
    visual = opts.visual == true,
  })
  assert(keys.dispatch_key("c"))
  local editor = assert(comment_float.current(), "expected comment editor float")
  local lines = type(opts.text) == "table" and opts.text
    or vim.split(opts.text, "\n", { plain = true })
  vim.api.nvim_buf_set_lines(editor.buf, 0, -1, false, lines)
  vim.cmd("PideSend")
  local view = assert(comment_float.current(), "expected saved comment view float")
  local created = assert(comments.get(view.comment_id, opts.ws_id))
  if opts.keep_open ~= true then
    comment_float.close({ restore_focus = true })
  end
  return created
end

return M
