--- Project identity, Default/Managed workspaces, and native Tabpage `:tcd` isolation.
local buffer_guard = require("pide.buffer_guard")
local storage = require("pide.storage")
local util = require("pide.util")

local M = {}

local workspaces = {}
local workspace_order = {}
local ws_seq = 0
local thread_status_provider = nil

local function slugify(text)
  local slug = (text or "workspace")
    :lower()
    :gsub("[^a-z0-9]+", "-")
    :gsub("^%-+", "")
    :gsub("%-+$", "")
  if slug == "" then
    return "workspace"
  end
  return slug
end

local function next_workspace_id(kind, name)
  ws_seq = ws_seq + 1
  return string.format("ws-%s-%s-%d", kind, slugify(name), ws_seq)
end

local function find_by_root(root)
  local target = util.normalize_path(root)
  for _, ws in pairs(workspaces) do
    if ws.root == target then
      return ws
    end
  end
  return nil
end

local function find_by_tabpage(tabpage)
  for _, ws in pairs(workspaces) do
    if ws.tabpage == tabpage then
      return ws
    end
  end
  return nil
end

local function mark_active(active_id)
  for id, ws in pairs(workspaces) do
    ws.active = (id == active_id)
  end
end

local function read_git_identity(path)
  local top_out, top_err = util.run_git(path, { "rev-parse", "--show-toplevel" })
  if not top_out then
    return nil, top_err
  end
  local root = util.normalize_path(vim.trim(top_out))

  local common_out, common_err = util.run_git(root, { "rev-parse", "--git-common-dir" })
  if not common_out then
    return nil, common_err
  end
  local project_id = util.resolve_path(root, common_out)

  local branch_out = util.run_git(root, { "rev-parse", "--abbrev-ref", "HEAD" })
  local branch = branch_out and vim.trim(branch_out) or "HEAD"

  local sha_out = util.run_git(root, { "rev-parse", "HEAD" })
  local head_sha = sha_out and vim.trim(sha_out) or nil

  return {
    root = root,
    project_id = project_id,
    branch = branch,
    head_sha = head_sha,
  },
    nil
end

local function register_workspace(record)
  workspaces[record.id] = record
  table.insert(workspace_order, record.id)
  return record
end

local function can_reuse_current_tabpage(ws)
  local cur_tab = vim.api.nvim_get_current_tabpage()
  local owner = find_by_tabpage(cur_tab)
  if owner and owner.id ~= ws.id then
    return false
  end

  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(cur_tab)) do
    local buf = vim.api.nvim_win_get_buf(win)
    local name = vim.api.nvim_buf_get_name(buf)
    if name == "" then
      if vim.bo[buf].modified or vim.bo[buf].buftype ~= "" then
        return false
      end
    elseif not util.is_path_within(name, ws.root) then
      return false
    end
  end
  return true
end

--- Resolve canonical Git Project identifier (`git rev-parse --git-common-dir`).
---@param path string
---@return string|nil, string|nil
function M.project_id(path)
  local id_info, err = read_git_identity(path)
  if not id_info then
    return nil, err
  end
  return id_info.project_id, nil
end

--- Explicitly open and activate the Default workspace for a Git repository.
---@param root string
---@param opts? { name?: string, silent?: boolean }
---@return table|nil, string|nil
function M.open_default(root, opts)
  opts = opts or {}
  local id_info, err = read_git_identity(root)
  if not id_info then
    return nil, err
  end

  buffer_guard.attach()

  local existing = find_by_root(id_info.root)
  if existing then
    return M.switch(existing.id)
  end

  local store, store_err = storage.open(id_info.root, { silent = opts.silent })
  if not store then
    return nil, store_err
  end

  local name = opts.name or vim.fn.fnamemodify(id_info.root, ":t")
  local ws = register_workspace({
    id = next_workspace_id("default", name),
    project_id = id_info.project_id,
    kind = "default",
    name = name,
    root = id_info.root,
    branch = id_info.branch,
    base_ref = id_info.head_sha,
    tabpage = nil,
    active = false,
    read_only = store.read_only,
    store = store,
  })
  return M.switch(ws.id)
end

--- Create an isolated Managed workspace via `git worktree add -b`.
---@param opts table
---@return table|nil, string|nil
function M.create_managed(opts)
  opts = opts or {}
  local source_root = opts.source_root or vim.fn.getcwd()
  local source_info, err = read_git_identity(source_root)
  if not source_info then
    return nil, err
  end

  buffer_guard.attach()

  local base_input = opts.base_ref or "HEAD"
  local sha_out, sha_err =
    util.run_git(source_info.root, { "rev-parse", "--verify", base_input .. "^{commit}" })
  if not sha_out then
    return nil, string.format("invalid base_ref %q: %s", base_input, tostring(sha_err))
  end
  local resolved_base = vim.trim(sha_out)

  local display_name = opts.name or opts.branch or ("task-" .. tostring(ws_seq + 1))
  local branch = opts.branch or ("pide/" .. slugify(display_name))

  local target_path = opts.path
  if not target_path then
    local repo_name = vim.fn.fnamemodify(source_info.root, ":t")
    local base_dir = opts.worktree_base
      or (vim.fn.fnamemodify(source_info.root, ":h") .. "/.pide-worktrees")
    vim.fn.mkdir(base_dir, "p")
    target_path =
      string.format("%s/%s-%s", util.normalize_path(base_dir), repo_name, slugify(branch))
  end

  local _, wt_err =
    util.run_git(source_info.root, { "worktree", "add", "-b", branch, target_path, resolved_base })
  if wt_err then
    return nil, wt_err
  end

  local real_root = util.normalize_path(target_path)
  local store, store_err = storage.open(real_root, { silent = opts.silent })
  if not store then
    return nil, store_err
  end

  return register_workspace({
    id = next_workspace_id("managed", display_name),
    project_id = source_info.project_id,
    kind = "managed",
    name = display_name,
    root = real_root,
    branch = branch,
    base_ref = resolved_base,
    initial_prompt = opts.initial_prompt,
    tabpage = nil,
    active = false,
    read_only = store.read_only,
    store = store,
  }),
    nil
end

--- Query branch, base_ref, porcelain working-tree changes, and active thread summaries.
---@param ws_id string
---@return table|nil, string|nil
function M.status(ws_id)
  local ws = workspaces[ws_id]
  if not ws then
    return nil, "unknown workspace: " .. tostring(ws_id)
  end

  local branch_out, branch_err = util.run_git(ws.root, { "rev-parse", "--abbrev-ref", "HEAD" })
  if not branch_out then
    return nil, branch_err
  end
  local branch = vim.trim(branch_out)
  ws.branch = branch

  local porcelain_out, porcelain_err = util.run_git(ws.root, { "status", "--porcelain" })
  if not porcelain_out then
    return nil, porcelain_err
  end

  local changes = {}
  for line in porcelain_out:gmatch("[^\r\n]+") do
    if #line >= 4 then
      table.insert(changes, {
        code = line:sub(1, 2),
        path = line:sub(4),
      })
    end
  end

  local active_threads = {}
  if thread_status_provider then
    local ok, res = pcall(thread_status_provider, ws.id)
    if ok and type(res) == "table" then
      active_threads = res
    end
  end

  return {
    id = ws.id,
    project_id = ws.project_id,
    kind = ws.kind,
    branch = branch,
    base_ref = ws.base_ref,
    changes = changes,
    dirty = #changes > 0,
    active_threads = active_threads,
  },
    nil
end

--- Activate a workspace by binding or reusing its dedicated native Tabpage (`:tcd <root>`).
---@param ws_id string
---@return table|nil, string|nil
function M.switch(ws_id)
  local ws = workspaces[ws_id]
  if not ws then
    return nil, "unknown workspace: " .. tostring(ws_id)
  end

  if ws.tabpage and vim.api.nvim_tabpage_is_valid(ws.tabpage) then
    vim.api.nvim_set_current_tabpage(ws.tabpage)
  else
    if not can_reuse_current_tabpage(ws) then
      vim.cmd("tabnew")
    end
    ws.tabpage = vim.api.nvim_get_current_tabpage()
  end

  vim.cmd("tcd " .. vim.fn.fnameescape(ws.root))
  mark_active(ws.id)
  return ws, nil
end

function M.set_thread_status_provider(fn)
  thread_status_provider = fn
end

function M.get(ws_id)
  return workspaces[ws_id]
end

function M.list()
  local out = {}
  for _, id in ipairs(workspace_order) do
    if workspaces[id] then
      table.insert(out, workspaces[id])
    end
  end
  return out
end

function M.current()
  local cur_tab = vim.api.nvim_get_current_tabpage()
  local tab_ws = find_by_tabpage(cur_tab)
  if tab_ws then
    mark_active(tab_ws.id)
    return tab_ws
  end
  for _, id in ipairs(workspace_order) do
    local ws = workspaces[id]
    if ws and ws.active then
      return ws
    end
  end
  return nil
end

function M.reset()
  for _, ws in pairs(workspaces) do
    if ws.store then
      ws.store:close()
    end
  end
  workspaces = {}
  workspace_order = {}
  ws_seq = 0
  thread_status_provider = nil
  buffer_guard.reset()
end

return M
