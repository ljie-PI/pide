--- Project identity, Default/Managed workspaces, Tabpage isolation, and dirty-buffer guard.
local storage = require("pide.storage")

local M = {}

local uv = vim.uv

local workspaces = {}
local workspace_order = {}
local ws_seq = 0
local thread_status_provider = nil
local disk_stats = {}
local stat_augroup = nil

local function read_disk_stat(path)
  local st = uv.fs_stat(path)
  if not st or st.type ~= "file" then
    return nil
  end
  return {
    sec = st.mtime and st.mtime.sec or 0,
    nsec = st.mtime and st.mtime.nsec or 0,
    size = st.size or 0,
  }
end

local function stat_changed(prev, curr)
  if not prev and not curr then
    return false
  end
  if not prev or not curr then
    return true
  end
  return prev.sec ~= curr.sec or prev.nsec ~= curr.nsec or prev.size ~= curr.size
end

local function snapshot_buf_stat(buf)
  if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then
    return
  end
  if vim.bo[buf].buftype ~= "" then
    return
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" then
    return
  end
  disk_stats[buf] = read_disk_stat(name)
end

local function ensure_stat_tracking()
  if stat_augroup then
    return
  end
  stat_augroup = vim.api.nvim_create_augroup("PideWorkspaceDiskStat", { clear = true })
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    snapshot_buf_stat(buf)
  end
  vim.api.nvim_create_autocmd({ "BufReadPost", "BufWritePost" }, {
    group = stat_augroup,
    callback = function(ev)
      snapshot_buf_stat(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = stat_augroup,
    callback = function(ev)
      disk_stats[ev.buf] = nil
    end,
  })
end

ensure_stat_tracking()

local function run_git(cwd, args)
  local cmd = { "git", "-C", cwd }
  for _, arg in ipairs(args) do
    table.insert(cmd, arg)
  end
  local res = vim.system(cmd, { text = true }):wait()
  if res.code ~= 0 then
    return nil, vim.trim(res.stderr or res.stdout or "git command failed")
  end
  return res.stdout or "", nil
end

local function normalize_path(path)
  local expanded = vim.fn.fnamemodify(path, ":p")
  if #expanded > 1 and vim.endswith(expanded, "/") then
    expanded = expanded:sub(1, -2)
  end
  return uv.fs_realpath(expanded) or expanded
end

local function resolve_git_path(cwd, raw_path)
  local trimmed = vim.trim(raw_path or "")
  if trimmed == "" then
    return nil
  end
  local joined = vim.startswith(trimmed, "/") and trimmed or (cwd .. "/" .. trimmed)
  return normalize_path(joined)
end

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
  local target = normalize_path(root)
  for _, ws in pairs(workspaces) do
    if ws.root == target then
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
  local top_out, top_err = run_git(path, { "rev-parse", "--show-toplevel" })
  if not top_out then
    return nil, top_err
  end
  local root = normalize_path(vim.trim(top_out))

  local common_out, common_err = run_git(root, { "rev-parse", "--git-common-dir" })
  if not common_out then
    return nil, common_err
  end
  local project_id = resolve_git_path(root, common_out)

  local branch_out = run_git(root, { "rev-parse", "--abbrev-ref", "HEAD" })
  local branch = branch_out and vim.trim(branch_out) or "HEAD"

  local sha_out = run_git(root, { "rev-parse", "HEAD" })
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

--- Explicitly open/register the Default workspace for a Git repository.
---@param root string
---@param opts? { name?: string, silent?: boolean }
---@return table|nil, string|nil
function M.open_default(root, opts)
  opts = opts or {}
  local id_info, err = read_git_identity(root)
  if not id_info then
    return nil, err
  end

  local existing = find_by_root(id_info.root)
  if existing then
    mark_active(existing.id)
    return existing, nil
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
    active = true,
    read_only = store.read_only,
    store = store,
  })
  mark_active(ws.id)
  return ws, nil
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

  local base_input = opts.base_ref or "HEAD"
  local sha_out, sha_err =
    run_git(source_info.root, { "rev-parse", "--verify", base_input .. "^{commit}" })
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
    target_path = string.format("%s/%s-%s", normalize_path(base_dir), repo_name, slugify(branch))
  end

  local _, wt_err =
    run_git(source_info.root, { "worktree", "add", "-b", branch, target_path, resolved_base })
  if wt_err then
    return nil, wt_err
  end

  local real_root = normalize_path(target_path)
  local store, store_err = storage.open(real_root, { silent = opts.silent })
  if not store then
    return nil, store_err
  end

  local ws = register_workspace({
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
  })
  return ws, nil
end

--- Query branch, base_ref, porcelain working-tree changes, and active thread summaries.
---@param ws_id string
---@return table|nil, string|nil
function M.status(ws_id)
  local ws = workspaces[ws_id]
  if not ws then
    return nil, "unknown workspace: " .. tostring(ws_id)
  end

  local branch_out, branch_err = run_git(ws.root, { "rev-parse", "--abbrev-ref", "HEAD" })
  if not branch_out then
    return nil, branch_err
  end
  local branch = vim.trim(branch_out)
  ws.branch = branch

  local porcelain_out, porcelain_err = run_git(ws.root, { "status", "--porcelain" })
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

local function find_by_tabpage(tabpage)
  for _, ws in pairs(workspaces) do
    if ws.tabpage == tabpage then
      return ws
    end
  end
  return nil
end

local function is_path_within(path, root)
  local real_path = normalize_path(path)
  return real_path == root or vim.startswith(real_path, root .. "/")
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
    if vim.bo[buf].modified and (name == "" or not is_path_within(name, ws.root)) then
      return false
    end
  end
  return true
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

local function lines_equal(a, b)
  if #a ~= #b then
    return false
  end
  for i = 1, #a do
    if a[i] ~= b[i] then
      return false
    end
  end
  return true
end

local function match_target_buffer(buf_path, target)
  if type(target) == "string" then
    return is_path_within(buf_path, normalize_path(target))
  end
  if type(target) == "table" then
    local real_buf = normalize_path(buf_path)
    for _, p in ipairs(target) do
      if normalize_path(p) == real_buf then
        return true
      end
    end
  end
  return false
end

--- Refresh clean buffers changed externally and protect dirty `[+]` buffers from silent overwrite.
---@param target string|string[] Workspace root path or explicit list of changed file paths
---@param opts? { silent?: boolean }
---@return { refreshed: table[], conflicts: table[] }
function M.refresh_external_changes(target, opts)
  opts = opts or {}
  local refreshed = {}
  local conflicts = {}
  local explicit_paths = type(target) == "table"

  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) then
      local name = vim.api.nvim_buf_get_name(buf)
      if vim.bo[buf].buftype == "" and name ~= "" and match_target_buffer(name, target) then
        local real_path = normalize_path(name)
        local curr_stat = read_disk_stat(real_path)
        local prev_stat = disk_stats[buf]

        if vim.bo[buf].modified then
          local changed = (prev_stat ~= nil and stat_changed(prev_stat, curr_stat))
            or (prev_stat == nil and explicit_paths)
          if changed then
            table.insert(conflicts, { buf = buf, path = real_path })
          end
        elseif curr_stat then
          local before_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
          local before_tick = vim.api.nvim_buf_get_changedtick(buf)
          -- Only call checktime on unmodified buffers to avoid blocking W12 prompts.
          vim.cmd("silent! checktime " .. buf)
          local after_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
          local after_tick = vim.api.nvim_buf_get_changedtick(buf)

          -- Fallback if autoread is off or edits landed inside the same mtime tick.
          if after_tick == before_tick then
            local ok_disk, disk_lines = pcall(vim.fn.readfile, real_path)
            if ok_disk and not lines_equal(before_lines, disk_lines) then
              vim.api.nvim_buf_call(buf, function()
                vim.cmd("silent! edit!")
              end)
              after_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
            end
          end

          disk_stats[buf] = curr_stat
          if not lines_equal(before_lines, after_lines) then
            table.insert(refreshed, { buf = buf, path = real_path })
          end
        end
      end
    end
  end

  if #conflicts > 0 and not opts.silent then
    local names = {}
    for _, item in ipairs(conflicts) do
      table.insert(names, vim.fn.fnamemodify(item.path, ":t"))
    end
    vim.notify(
      string.format(
        "External change with unsaved [+] edits (%s); kept buffer intact. Diff/save or :e!.",
        table.concat(names, ", ")
      ),
      vim.log.levels.WARN,
      { title = "pide.nvim" }
    )
  end

  return {
    refreshed = refreshed,
    conflicts = conflicts,
  }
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
end

return M
