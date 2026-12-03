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

---@param cwd string
---@param ... string
---@return string
function M.git(cwd, ...)
  local out, err = util.run_git(cwd, { ... })
  assert(out ~= nil, "git failed: " .. tostring(err))
  return vim.trim(out)
end

---@param prefix? string
---@return string
function M.make_temp_dir(prefix)
  tmp_seq = tmp_seq + 1
  local dir =
    string.format("%s/.pide-test-%s-%d-%d", M.REPO_ROOT, prefix or "tmp", vim.fn.getpid(), tmp_seq)
  vim.fn.mkdir(dir, "p")
  return uv.fs_realpath(dir) or dir
end

---@param parent_or_dir string
---@param name_or_opts? string|{ files?: table<string, string[]> }
---@return string
function M.make_git_repo(parent_or_dir, name_or_opts)
  local dir = parent_or_dir
  local opts = {}
  if type(name_or_opts) == "string" then
    dir = parent_or_dir .. "/" .. name_or_opts
  elseif type(name_or_opts) == "table" then
    opts = name_or_opts
  end
  vim.fn.mkdir(dir, "p")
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
  require("pide.keys").reset()
  require("pide.menus").reset()
  require("pide.ui").reset()
  require("pide.comment_float").reset()
  require("pide.comment_dock").reset()
  require("pide.comment_dispatch").reset()
  require("pide.comment_relocate").reset()
  require("pide.comment_anchors").reset()
  require("pide.comments").reset()
  require("pide.review").reset()
  require("pide.thread_tree").reset()
  require("pide.merge_wizard").reset()
  require("pide.view_stack").reset()
  require("pide.nav").reset()
  require("pide.floats").reset()
  require("pide.views").reset()
  require("pide.tabline").reset()
  require("pide.thread_actions").reset()
  require("pide.buffers").reset()
  require("pide.thread").reset()
  require("pide.agent").stop_all({ grace_ms = 50, term_ms = 100 })
  require("pide.workspace").reset()
  require("pide.storage").close_all()
  require("pide.buffer_guard").reset()
end

---@param orig_cwd string
function M.cleanup_nvim(orig_cwd)
  vim.cmd("silent! tabonly!")
  vim.cmd("silent! only!")
  vim.cmd("silent! enew!")
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b) ~= "" then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
  vim.cmd("silent! cd " .. vim.fn.fnameescape(orig_cwd))
end

---@param opts string|table|fun(ctx: table)
---@param fn? fun(ctx: table)
function M.with_workspace(opts, fn)
  if type(opts) == "string" then
    opts = { prefix = opts }
  elseif type(opts) == "function" then
    fn = opts
    opts = {}
  end
  opts = opts or {}

  local orig_cwd = vim.fn.getcwd()
  local orig_cols = vim.o.columns
  local orig_diffopt = vim.o.diffopt
  local run_dir = nil

  local ok, err = pcall(function()
    run_dir = M.make_temp_dir(opts.prefix or "ws")
    local cmd = { "python3", "-u", M.MOCK_PI }
    if opts.reply_rules then
      local rules_path = run_dir .. "/.mock-reply-rules.json"
      vim.fn.writefile({ vim.json.encode(opts.reply_rules) }, rules_path)
      table.insert(cmd, "--reply-rules")
      table.insert(cmd, rules_path)
    end

    vim.g.mapleader = " "
    pide.setup({ agent = { command = cmd } })

    local repo = M.make_git_repo(run_dir, opts.repo_name or "repo")
    local ws = nil
    if opts.open_default ~= false then
      ws = assert(require("pide.workspace").open_default(repo, { silent = true }))
    end
    return fn({
      run_dir = run_dir,
      repo = repo,
      ws = ws,
      cmd = cmd,
    })
  end)

  pcall(M.reset_all_modules)
  vim.o.columns = orig_cols
  vim.o.diffopt = orig_diffopt
  pcall(M.cleanup_nvim, orig_cwd)
  if run_dir then
    vim.fn.delete(run_dir, "rf")
  end
  if not ok then
    error(err, 0)
  end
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
