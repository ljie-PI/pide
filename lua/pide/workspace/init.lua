--- Workspace lifecycle, Tabpage `:tcd` isolation, buffer guard, and source-query facade.
local buffer_guard = require("pide.workspace.buffer_guard")
local storage = require("pide.workspace.storage")
local util = require("pide.util")
local workspace_source = require("pide.workspace.source")

local M = {}

M.track_new_files = buffer_guard.track_new_files
M.attach_buffer_guard = buffer_guard.attach
M.open_file_safely = buffer_guard.open_file_safely
M.refresh_external_changes = buffer_guard.refresh_external_changes
M.on_buffer_refresh = buffer_guard.on_refresh
M.close_all_stores = storage.close_all

M.EMPTY_TREE_SHA = workspace_source.EMPTY_TREE_SHA
M.read_file = workspace_source.read_file
M.relative_path = workspace_source.relative_path
M.resolve_base_ref = workspace_source.resolve_base_ref
M.find_loaded_file_buf = workspace_source.find_loaded_file_buf
M.read_current_lines = workspace_source.read_current_lines
M.lines_from_text = workspace_source.lines_from_text
M.build_basis = workspace_source.build_basis
M.extract_citations = workspace_source.extract_citations

local workspaces = {}
local workspace_order = {}
local ws_seq = 0
local thread_status_provider = nil
local tab_augroup_id = nil

local function slugify(text)
  local slug = (text or ""):lower():gsub("[^a-z0-9]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  if slug == "" then
    return nil
  end
  return slug
end

local function next_workspace_id(kind, name)
  ws_seq = ws_seq + 1
  return string.format("ws-%s-%s-%d", kind, slugify(name) or "task", ws_seq)
end

local function find_by_root(root)
  local target = util.normalize_path(root)
  for _, ws in pairs(workspaces) do
    if util.path_eq(ws.root, target) then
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

local function read_git_repo_info(path)
  local base_dir = util.normalize_path(path)
  local out, err =
    util.run_git(base_dir, { "rev-parse", "--show-toplevel", "--git-common-dir", "--git-dir" })
  if not out then
    return nil, err
  end
  local lines = vim.split(vim.trim(out), "\n", { plain = true })
  if #lines < 3 then
    return nil, "unexpected git rev-parse output"
  end
  local root = util.normalize_path(lines[1])
  -- Git reports relative --git-common-dir and --git-dir paths relative to the invoked cwd.
  local project_id = util.resolve_path(base_dir, lines[2])
  local git_dir = util.resolve_path(base_dir, lines[3]) or project_id
  return {
    root = root,
    common_dir = project_id,
    project_id = project_id,
    is_linked_worktree = git_dir ~= project_id,
  },
    nil
end

---@param root string
---@param ref string
---@return string|nil, string|nil
function M.resolve_commit_sha(root, ref)
  local sha_out, sha_err = util.run_git(root, { "rev-parse", "--verify", ref .. "^{commit}" })
  if not sha_out then
    return nil, string.format("invalid base_ref %q: %s", ref, tostring(sha_err))
  end
  return vim.trim(sha_out), nil
end

local function read_git_identity(path)
  local dirs, err = read_git_repo_info(path)
  if not dirs then
    return nil, err
  end

  local head_out = util.run_git(dirs.root, { "rev-parse", "HEAD", "--abbrev-ref", "HEAD" })
  local head_sha, branch = nil, "HEAD"
  if head_out then
    local head_lines = vim.split(vim.trim(head_out), "\n", { plain = true })
    head_sha = head_lines[1]
    branch = head_lines[2] or "HEAD"
  end

  return {
    root = dirs.root,
    common_dir = dirs.common_dir,
    project_id = dirs.project_id,
    is_linked_worktree = dirs.is_linked_worktree,
    branch = branch,
    head_sha = head_sha,
  },
    nil
end

local function register_workspace(spec)
  local name = spec.name or vim.fn.fnamemodify(spec.root, ":t")
  local record = {
    id = next_workspace_id(spec.kind, name),
    project_id = spec.project_id,
    kind = spec.kind,
    name = name,
    root = spec.root,
    branch = spec.branch,
    base_ref = spec.base_ref,
    initial_prompt = spec.initial_prompt,
    tabpage = nil,
    active = false,
    read_only = spec.store.read_only,
    store = spec.store,
  }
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

local function sync_tabpage_state()
  local cur_tab = vim.api.nvim_get_current_tabpage()
  local active_id = nil
  for id, ws in pairs(workspaces) do
    if ws.tabpage and not vim.api.nvim_tabpage_is_valid(ws.tabpage) then
      ws.tabpage = nil
    end
    if ws.tabpage == cur_tab then
      active_id = id
    end
  end
  mark_active(active_id)
end

local function ensure_tab_autocmds()
  if tab_augroup_id then
    return
  end
  tab_augroup_id = vim.api.nvim_create_augroup("PideWorkspaceTabs", { clear = true })
  vim.api.nvim_create_autocmd({ "TabEnter", "TabClosed" }, {
    group = tab_augroup_id,
    callback = sync_tabpage_state,
  })
end

local function read_persisted_active_threads(ws)
  if not ws.store then
    return {}
  end
  local data = ws.store:read_json("threads.json", nil)
  if type(data) ~= "table" or type(data.threads) ~= "table" then
    return {}
  end
  local out = {}
  for _, th in ipairs(data.threads) do
    if
      type(th) == "table"
      and (th.status == "running" or th.status == "needs_input" or th.status == "unread")
    then
      table.insert(out, { id = th.id, title = th.title, status = th.status })
    end
  end
  return out
end

local function activate_hooks()
  buffer_guard.attach()
  ensure_tab_autocmds()
end

---@param path string
---@return string|nil, string|nil
function M.project_id(path)
  local dirs, err = read_git_repo_info(path)
  if not dirs then
    return nil, err
  end
  return dirs.project_id, nil
end

local WORKSPACE_META_PATH = "artifacts/workspace.json"

local function open_existing_workspace(root, expected_kind, opts)
  opts = opts or {}
  local id_info, err = read_git_identity(root)
  if not id_info then
    return nil, err
  end
  if expected_kind == "default" and id_info.is_linked_worktree then
    return nil, "linked git worktree cannot be opened as default workspace"
  end

  local meta = {}
  if expected_kind == "managed" then
    if not id_info.is_linked_worktree then
      return nil, "main repository root cannot be opened as managed workspace"
    end
    local raw_meta = storage.peek_json(id_info.root, WORKSPACE_META_PATH, nil)
    if type(raw_meta) ~= "table" or raw_meta.kind ~= "managed" then
      return nil, "worktree is not owned as a pide managed workspace"
    end
    meta = raw_meta
  end

  local base_candidate = opts.base_ref or meta.base_ref
  local resolved_base = id_info.head_sha
  if base_candidate then
    local sha, sha_err = M.resolve_commit_sha(id_info.root, base_candidate)
    if not sha then
      return nil, sha_err
    end
    resolved_base = sha
  end

  activate_hooks()

  local existing = find_by_root(id_info.root)
  if existing then
    return M.switch(existing.id)
  end

  local store = storage.open(id_info.root, { silent = opts.silent })
  local ws = register_workspace({
    kind = expected_kind,
    project_id = id_info.project_id,
    root = id_info.root,
    name = opts.name or meta.name,
    branch = id_info.branch,
    base_ref = resolved_base,
    initial_prompt = meta.initial_prompt,
    store = store,
  })
  return M.switch(ws.id)
end

---@param root string
---@param opts? { name?: string, silent?: boolean }
---@return table|nil, string|nil
function M.open_default(root, opts)
  return open_existing_workspace(root, "default", opts)
end

---@param root string
---@param opts? { name?: string, base_ref?: string, silent?: boolean }
---@return table|nil, string|nil
function M.open_managed(root, opts)
  return open_existing_workspace(root, "managed", opts)
end

---@param opts table
---@return table|nil, string|nil
function M.create_managed(opts)
  opts = opts or {}
  local source_root = opts.source_root or vim.fn.getcwd()
  local source_info, err = read_git_identity(source_root)
  if not source_info then
    return nil, err
  end

  local resolved_base, sha_err = M.resolve_commit_sha(source_info.root, opts.base_ref or "HEAD")
  if not resolved_base then
    return nil, sha_err
  end

  local display_name = opts.name or opts.branch or ("task-" .. tostring(ws_seq + 1))
  -- Hash fallback guarantees non-ASCII display names stay unique across Neovim restarts.
  local fallback_slug = "task-" .. vim.fn.sha256(display_name):sub(1, 8)
  local branch = opts.branch or ("pide/" .. (slugify(display_name) or fallback_slug))

  local target_path
  if opts.path then
    target_path = util.resolve_path(source_info.root, opts.path)
  else
    -- Anchor default worktree placement to the main repository root so invoking create_managed
    -- from an existing Managed worktree does not nest `.pide-worktrees/`.
    local main_repo_root = vim.fn.fnamemodify(source_info.common_dir, ":h")
    local repo_name = vim.fn.fnamemodify(main_repo_root, ":t")
    local base_dir = opts.worktree_base
      or (vim.fn.fnamemodify(main_repo_root, ":h") .. "/.pide-worktrees")
    target_path = string.format(
      "%s/%s-%s",
      util.normalize_path(base_dir),
      repo_name,
      slugify(branch) or fallback_slug
    )
    vim.fn.mkdir(vim.fn.fnamemodify(target_path, ":h"), "p")
  end

  local _, wt_err =
    util.run_git(source_info.root, { "worktree", "add", "-b", branch, target_path, resolved_base })
  if wt_err then
    return nil, wt_err
  end

  activate_hooks()

  local real_root = util.normalize_path(target_path)
  local store = storage.open(real_root, { silent = opts.silent })
  local wrote_meta, meta_err = store:write_json(WORKSPACE_META_PATH, {
    kind = "managed",
    name = display_name,
    branch = branch,
    base_ref = resolved_base,
    initial_prompt = opts.initial_prompt,
  })
  if not wrote_meta and not opts.silent then
    util.notify(
      string.format("failed to persist workspace metadata: %s", tostring(meta_err)),
      vim.log.levels.WARN
    )
  end

  return register_workspace({
    kind = "managed",
    project_id = source_info.project_id,
    root = real_root,
    name = display_name,
    branch = branch,
    base_ref = resolved_base,
    initial_prompt = opts.initial_prompt,
    store = store,
  }),
    nil
end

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

  local active_threads
  if thread_status_provider then
    local ok, res = pcall(thread_status_provider, ws.id)
    active_threads = (ok and type(res) == "table") and res or {}
  else
    active_threads = read_persisted_active_threads(ws)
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

---@param ws_id string
---@return table|nil, string|nil
function M.switch(ws_id)
  local ws = workspaces[ws_id]
  if not ws then
    return nil, "unknown workspace: " .. tostring(ws_id)
  end

  ensure_tab_autocmds()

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

---@param fn fun(ws_id: string): table[]
function M.set_thread_status_provider(fn)
  thread_status_provider = fn
end

---@param ws_id string
---@return table|nil
function M.get(ws_id)
  return workspaces[ws_id]
end

---@return table[]
function M.list()
  local out = {}
  for _, id in ipairs(workspace_order) do
    if workspaces[id] then
      table.insert(out, workspaces[id])
    end
  end
  return out
end

---@return table|nil
function M.current()
  sync_tabpage_state()
  local cur_tab = vim.api.nvim_get_current_tabpage()
  return find_by_tabpage(cur_tab)
end

---@param ws_or_id table|string|nil
---@return boolean
function M.is_read_only(ws_or_id)
  local ws = type(ws_or_id) == "string" and workspaces[ws_or_id] or ws_or_id
  return type(ws) ~= "table"
    or ws.read_only == true
    or not ws.store
    or ws.store.read_only == true
    or ws.store.closed == true
end

---@param abs_path string|nil
---@return table|nil
function M.find_workspace_for_path(abs_path)
  if type(abs_path) ~= "string" or abs_path == "" then
    return nil
  end
  local best = nil
  local best_len = -1
  for _, ws in ipairs(M.list()) do
    if util.is_path_within(abs_path, ws.root) and #ws.root > best_len then
      best = ws
      best_len = #ws.root
    end
  end
  return best
end

---@class PideBufferContext
---@field ws table
---@field file string
---@field side "modified"|"base"
---@field source_type "file"|"diff"|"plan"
---@field base_ref string|nil

---@param buf? integer
---@return PideBufferContext|nil, string|nil
function M.resolve_buffer_context(buf)
  local target_buf = (buf == nil or buf == 0) and vim.api.nvim_get_current_buf() or buf
  if type(target_buf) ~= "number" or not vim.api.nvim_buf_is_valid(target_buf) then
    return nil, "invalid buffer"
  end

  local explicit_ws = vim.b[target_buf].pide_ws_id and workspaces[vim.b[target_buf].pide_ws_id]
    or nil
  local diff_file = vim.b[target_buf].pide_diff_file
  if type(diff_file) == "string" and diff_file ~= "" then
    local ws = explicit_ws
      or (util.is_abs_path(diff_file) and M.find_workspace_for_path(diff_file))
      or M.current()
    if not ws then
      return nil, "no active workspace"
    end
    local rel = workspace_source.relative_path(ws.root, diff_file)
    if not rel then
      return nil, "buffer is not a workspace file"
    end
    local side = vim.b[target_buf].pide_diff_side or "modified"
    return {
      ws = ws,
      file = rel,
      side = side,
      source_type = vim.b[target_buf].pide_diff_source or "diff",
      base_ref = vim.b[target_buf].pide_diff_base_ref,
      target_ref = vim.b[target_buf].pide_diff_target_ref,
      head_ref = vim.b[target_buf].pide_diff_head_ref,
    },
      nil
  end

  if vim.bo[target_buf].buftype ~= "" then
    return nil, "buffer is not a workspace file"
  end

  local name = vim.api.nvim_buf_get_name(target_buf)
  if name == "" then
    return nil, "buffer is not a workspace file"
  end

  local ws = M.find_workspace_for_path(name)
  if not ws and explicit_ws and workspace_source.relative_path(explicit_ws.root, name) then
    ws = explicit_ws
  end
  if not ws then
    if #M.list() == 0 then
      return nil, "no active workspace"
    end
    return nil, "buffer is not a workspace file"
  end

  local rel = workspace_source.relative_path(ws.root, name)
  if not rel then
    return nil, "buffer is not a workspace file"
  end

  local side = vim.b[target_buf].pide_diff_side or "modified"
  local source_type = vim.b[target_buf].pide_diff_source
    or (vim.b[target_buf].pide_diff_side and "diff" or "file")
  return {
    ws = ws,
    file = rel,
    side = side,
    source_type = source_type,
    base_ref = vim.b[target_buf].pide_diff_base_ref,
    target_ref = vim.b[target_buf].pide_diff_target_ref,
    head_ref = vim.b[target_buf].pide_diff_head_ref,
  },
    nil
end

function M.reset()
  if tab_augroup_id then
    pcall(vim.api.nvim_del_augroup_by_id, tab_augroup_id)
    tab_augroup_id = nil
  end
  for _, ws in pairs(workspaces) do
    if ws.store then
      ws.store:close()
    end
  end
  storage.close_all()
  buffer_guard.reset()
  workspaces = {}
  workspace_order = {}
  ws_seq = 0
  thread_status_provider = nil
end

return M
