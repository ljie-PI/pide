--- Workspace lifecycle, Tabpage `:tcd` isolation, buffer guard, and source-query facade.
local buffer_guard = require("pide.workspace.buffer_guard")
local git_cache = require("pide.workspace.git_cache")
local index_guard = require("pide.workspace.index_guard")
local lifecycle = require("pide.workspace.lifecycle")
local settled = require("pide.workspace.settled")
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
M.new_index_guard = index_guard.new
M.format_active_tasks_summary = lifecycle.format_active_tasks_summary
M.parse_git_porcelain = lifecycle.parse_porcelain_changes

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
local restore_provider = nil
local thread_status_provider = nil
local active_tasks_provider = nil
local pr_state_provider = nil
local tab_augroup_id = nil
local last_tab_ws_id = nil
local in_switch = false
local refresh_hook_attached = false
local hook_disposables = util.new_disposables()
local event_emitter = util.new_emitter()
local open_emitter = util.new_emitter()

local function settled_providers()
  return {
    active_tasks = active_tasks_provider,
    pr_state = pr_state_provider,
  }
end

git_cache.configure({
  get_workspace = function(ws_id)
    return workspaces[ws_id]
  end,
  emit = function(ev)
    event_emitter.emit(ev)
    if
      type(ev) == "table"
      and ev.type == "workspace_status_changed"
      and ev.ws_id
      and type(ev.status) == "table"
      and ev.status.dirty == false
    then
      local ws = workspaces[ev.ws_id]
      if ws and ws.kind == "managed" and not ws.archived and not ws.settled then
        M.evaluate_settled(ev.ws_id)
      end
    end
  end,
})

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
    if not ws.archived and ws.tabpage == tabpage then
      return ws
    end
  end
  return nil
end

local function mark_active(active_id)
  for id, ws in pairs(workspaces) do
    ws.active = (not ws.archived) and (id == active_id)
  end
end

local function parse_git_repo_dirs(base_dir, lines)
  local root = util.normalize_path(lines[1])
  -- Git reports relative --git-common-dir and --git-dir paths relative to the invoked cwd.
  local project_id = util.resolve_path(base_dir, lines[2])
  local git_dir = util.resolve_path(base_dir, lines[3]) or project_id
  return {
    root = root,
    common_dir = project_id,
    project_id = project_id,
    is_linked_worktree = git_dir ~= project_id,
  }
end

local function read_git_repo_info(path)
  local base_dir = util.normalize_path(path)
  local out, err =
    util.run_git(base_dir, { "rev-parse", "--show-toplevel", "--git-common-dir", "--git-dir" })
  if not out then
    return nil, err
  end
  local lines = util.split_lines(vim.trim(out))
  if #lines < 3 then
    return nil, "unexpected git rev-parse output"
  end
  return parse_git_repo_dirs(base_dir, lines), nil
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
  local base_dir = util.normalize_path(path)
  local out = util.run_git(base_dir, {
    "rev-parse",
    "--show-toplevel",
    "--git-common-dir",
    "--git-dir",
    "HEAD",
    "--abbrev-ref",
    "HEAD",
  })
  if out then
    local lines = util.split_lines(vim.trim(out))
    if #lines >= 5 then
      local dirs = parse_git_repo_dirs(base_dir, lines)
      return {
        root = dirs.root,
        common_dir = dirs.common_dir,
        project_id = dirs.project_id,
        is_linked_worktree = dirs.is_linked_worktree,
        head_sha = util.non_empty(vim.trim(lines[4])),
        branch = util.non_empty(vim.trim(lines[5])) or "HEAD",
      },
        nil
    end
  end

  -- Fall back for unborn-HEAD empty repositories where `HEAD` cannot be resolved yet.
  local dirs, err = read_git_repo_info(base_dir)
  if not dirs then
    return nil, err
  end

  return {
    root = dirs.root,
    common_dir = dirs.common_dir,
    project_id = dirs.project_id,
    is_linked_worktree = dirs.is_linked_worktree,
    branch = "HEAD",
    head_sha = nil,
  },
    nil
end

local function build_workspace_record(spec)
  local root = util.normalize_path(spec.root)
  local name = spec.name or vim.fn.fnamemodify(root, ":t")
  local settled_meta = settled.extract_meta(spec, spec.kind)
  return {
    id = next_workspace_id(spec.kind, name),
    project_id = spec.project_id,
    kind = spec.kind,
    name = name,
    root = root,
    branch = spec.branch,
    base_ref = spec.base_ref,
    base_name = spec.base_name,
    initial_prompt = spec.initial_prompt,
    archived = spec.archived == true,
    archived_at = spec.archived_at,
    settled = settled_meta.settled,
    settled_at = settled_meta.settled_at,
    settled_reason = settled_meta.settled_reason,
    settled_pr_key = settled_meta.settled_pr_key,
    tabpage = nil,
    active = false,
    read_only = spec.store.read_only,
    store = spec.store,
  }
end

local function commit_workspace_record(record, opts)
  workspaces[record.id] = record
  table.insert(workspace_order, record.id)
  if record.store and type(record.store.on_before_close) == "function" then
    hook_disposables.add(record.store:on_before_close(function()
      git_cache.clear(record.id)
    end))
  end
  if type(restore_provider) == "function" then
    local ok_call, res = pcall(restore_provider, record)
    if ok_call and type(res) == "table" then
      record.restore_result = res
    else
      local err_msg = ok_call and "invalid workspace restore provider response" or tostring(res)
      record.restore_result = {
        ok = false,
        domains = {},
        errors = { provider = err_msg },
      }
    end
    if not record.restore_result.ok and not (type(opts) == "table" and opts.silent) then
      local msgs = {}
      for domain, msg in pairs(record.restore_result.errors or {}) do
        table.insert(msgs, string.format("%s: %s", tostring(domain), tostring(msg)))
      end
      table.sort(msgs)
      if #msgs > 0 then
        util.notify(
          string.format(
            "failed to restore workspace %s (%s)",
            tostring(record.name or record.id),
            table.concat(msgs, "; ")
          ),
          vim.log.levels.WARN
        )
      end
    end
  end
  open_emitter.emit(record)
  return record
end

local function register_workspace(spec, opts)
  return commit_workspace_record(build_workspace_record(spec), opts)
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
    if not ws.archived and ws.tabpage == cur_tab then
      active_id = id
    end
  end
  mark_active(active_id)
end

local function hide_workspace_tab(ws)
  local tab = ws.tabpage
  ws.tabpage = nil
  if tab and vim.api.nvim_tabpage_is_valid(tab) and #vim.api.nvim_list_tabpages() > 1 then
    local ok_nr, tabnr = pcall(vim.api.nvim_tabpage_get_number, tab)
    if ok_nr and tabnr then
      pcall(vim.cmd, tostring(tabnr) .. "tabclose")
    end
  end
  sync_tabpage_state()
end

local function ensure_tab_autocmds()
  if tab_augroup_id then
    return
  end
  tab_augroup_id = vim.api.nvim_create_augroup("PideWorkspaceTabs", { clear = true })
  vim.api.nvim_create_autocmd("TabEnter", {
    group = tab_augroup_id,
    callback = function()
      sync_tabpage_state()
      if in_switch then
        return
      end
      local cur = find_by_tabpage(vim.api.nvim_get_current_tabpage())
      local next_id = cur and cur.id or nil
      if next_id ~= last_tab_ws_id then
        last_tab_ws_id = next_id
        if next_id then
          M.refresh_status_async(next_id)
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd("TabClosed", {
    group = tab_augroup_id,
    callback = function()
      sync_tabpage_state()
      local cur = find_by_tabpage(vim.api.nvim_get_current_tabpage())
      last_tab_ws_id = cur and cur.id or nil
    end,
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = tab_augroup_id,
    callback = function(ev)
      if not vim.api.nvim_buf_is_valid(ev.buf) or vim.bo[ev.buf].buftype ~= "" then
        return
      end
      local name = vim.api.nvim_buf_get_name(ev.buf)
      if name == "" then
        return
      end
      local ws = M.find_workspace_for_path(name)
      if ws then
        M.touch_activity(ws.id, "file_save")
        M.refresh_status_async(ws.id)
      end
    end,
  })
  vim.api.nvim_create_autocmd("FocusGained", {
    group = tab_augroup_id,
    callback = function()
      local ws = M.current()
      if ws then
        M.refresh_status_async(ws.id)
      end
    end,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = tab_augroup_id,
    callback = function()
      if tab_augroup_id then
        local grp = tab_augroup_id
        tab_augroup_id = nil
        pcall(vim.api.nvim_del_augroup_by_id, grp)
      end
    end,
  })
end

local function classify_thread_entries(entries, total_override)
  local running, needs_input, unread, active = {}, {}, {}, {}
  local total = 0
  for _, th in ipairs(entries or {}) do
    if type(th) == "table" then
      total = total + 1
      local entry = { id = th.id, title = th.title, status = th.status }
      if th.status == "running" then
        table.insert(running, entry)
        table.insert(active, entry)
      elseif th.status == "needs_input" then
        table.insert(needs_input, entry)
        table.insert(active, entry)
      elseif th.status == "unread" then
        table.insert(unread, entry)
        table.insert(active, entry)
      end
    end
  end
  local final_total = type(total_override) == "number" and total_override or total
  return {
    total = final_total,
    running = running,
    needs_input = needs_input,
    unread = unread,
    active = active,
  }
end

local function empty_thread_summary(state, source, err)
  return {
    state = state,
    source = source,
    error = err,
    total = 0,
    running = {},
    needs_input = {},
    unread = {},
    active = {},
  }
end

local function read_persisted_thread_summary(ws)
  if not ws or not ws.store then
    return empty_thread_summary("load_failed", "persisted", "invalid workspace store")
  end
  local data, read_err, status = ws.store:read_json("threads.json", nil)
  if read_err then
    return empty_thread_summary("load_failed", "persisted", read_err)
  end
  if status == "missing" then
    return empty_thread_summary("empty", "persisted", nil)
  end
  if
    not util.is_json_object(data)
    or type(data.threads) ~= "table"
    or not vim.islist(data.threads)
  then
    return empty_thread_summary("load_failed", "persisted", "corrupt threads.json")
  end
  if data.version ~= nil and data.version ~= 1 then
    return empty_thread_summary(
      "load_failed",
      "persisted",
      "unsupported threads.json version: " .. tostring(data.version)
    )
  end
  for i, item in ipairs(data.threads) do
    if not util.is_json_object(item) or type(item.id) ~= "string" or vim.trim(item.id) == "" then
      return empty_thread_summary(
        "load_failed",
        "persisted",
        string.format("corrupt threads.json: invalid threads[%d]", i)
      )
    end
  end
  local buckets = classify_thread_entries(data.threads, #data.threads)
  return {
    state = #data.threads == 0 and "empty" or "loaded",
    source = "persisted",
    error = nil,
    total = buckets.total,
    running = buckets.running,
    needs_input = buckets.needs_input,
    unread = buckets.unread,
    active = buckets.active,
  }
end

local function resolve_thread_status(ws)
  if not thread_status_provider then
    return read_persisted_thread_summary(ws)
  end
  local ok, res = pcall(thread_status_provider, ws.id)
  if not ok or type(res) ~= "table" then
    return empty_thread_summary(
      "load_failed",
      "provider",
      ok and "invalid thread status provider response" or tostring(res)
    )
  end
  if type(res.state) == "string" then
    local running = type(res.running) == "table" and res.running or {}
    local needs_input = type(res.needs_input) == "table" and res.needs_input or {}
    local unread = type(res.unread) == "table" and res.unread or {}
    local active = type(res.active) == "table" and res.active or nil
    if not active then
      active = {}
      for _, list in ipairs({ running, needs_input, unread }) do
        for _, item in ipairs(list) do
          table.insert(active, item)
        end
      end
    end
    return {
      state = res.state,
      source = res.source or "provider",
      error = res.error,
      total = type(res.total) == "number" and res.total or #active,
      running = running,
      needs_input = needs_input,
      unread = unread,
      active = active,
    }
  end
  if vim.islist(res) then
    local buckets = classify_thread_entries(res, #res)
    return {
      state = #res > 0 and "loaded" or "empty",
      source = "provider",
      error = nil,
      total = buckets.total,
      running = buckets.running,
      needs_input = buckets.needs_input,
      unread = buckets.unread,
      active = res,
    }
  end
  return empty_thread_summary("load_failed", "provider", "invalid thread status provider response")
end

local function activate_hooks()
  buffer_guard.attach()
  ensure_tab_autocmds()
  if not refresh_hook_attached then
    refresh_hook_attached = true
    hook_disposables.add(buffer_guard.on_refresh(function(target)
      if type(target) == "string" then
        local ws = find_by_root(target) or M.find_workspace_for_path(target)
        if ws and not ws.archived then
          M.refresh_status_async(ws.id)
        end
        return
      end
      if type(target) == "table" then
        local seen = {}
        for _, p in ipairs(target) do
          local ws = type(p) == "string" and M.find_workspace_for_path(p) or nil
          if ws and not ws.archived and not seen[ws.id] then
            seen[ws.id] = true
            M.refresh_status_async(ws.id)
          end
        end
      end
    end))
  end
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

local WORKSPACE_META_PATH = lifecycle.WORKSPACE_META_PATH

local function read_workspace_meta(root)
  local raw_meta, meta_err, status = storage.peek_json(root, WORKSPACE_META_PATH, nil)
  if meta_err then
    return nil, meta_err, status
  end
  if status == "missing" then
    return nil, nil, "missing"
  end
  local valid, val_err = lifecycle.validate_meta_version(raw_meta)
  if not valid then
    return nil, val_err, "corrupt"
  end
  return raw_meta, nil, "ok"
end

local switch_workspace

---@class PideWorkspacePathInfo
---@field path string
---@field is_git boolean
---@field root? string
---@field branch? string
---@field head_sha? string
---@field is_linked_worktree? boolean
---@field meta_kind? string
---@field meta_error? string
---@field error? string

--- Read-only inspection of a filesystem path without creating `.pide/` or locks.
---@param path? string
---@return PideWorkspacePathInfo
function M.inspect_path(path)
  local target = util.normalize_path(util.non_empty(path) or vim.fn.getcwd())
  if vim.fn.isdirectory(target) ~= 1 then
    return {
      path = target,
      is_git = false,
      error = "path is not a directory: " .. target,
    }
  end

  local id_info, err = read_git_identity(target)
  if not id_info then
    return {
      path = target,
      is_git = false,
      error = err or "not a git repository",
    }
  end

  local raw_meta, meta_err = read_workspace_meta(id_info.root)
  return {
    path = target,
    is_git = true,
    root = id_info.root,
    branch = id_info.branch,
    head_sha = id_info.head_sha,
    is_linked_worktree = id_info.is_linked_worktree == true,
    meta_kind = type(raw_meta) == "table" and type(raw_meta.kind) == "string" and raw_meta.kind
      or nil,
    meta_error = meta_err,
  }
end

local function reopen_existing_workspace(existing, opts)
  if existing.archived then
    return M.restore_archived(existing.id, {
      switch = opts.switch,
      skip_git_cache_refresh = opts.skip_git_cache_refresh,
    })
  end
  if opts.switch ~= false then
    return switch_workspace(existing.id, {
      touch = true,
      skip_git_cache_refresh = opts.skip_git_cache_refresh,
    })
  end
  return existing, nil
end

local function finalize_workspace_open(ws, opts, touch)
  if opts.switch ~= false then
    return switch_workspace(ws.id, {
      touch = touch,
      skip_git_cache_refresh = opts.skip_git_cache_refresh,
    })
  end
  if opts.skip_git_cache_refresh ~= true then
    M.refresh_status_async(ws.id)
  end
  return ws, nil
end

local function open_existing_workspace(root, expected_kind, opts)
  opts = opts or {}
  local id_info, err = read_git_identity(root)
  if not id_info then
    return nil, err
  end
  if expected_kind == "default" and id_info.is_linked_worktree then
    return nil, "linked git worktree cannot be opened as default workspace"
  end

  local raw_meta, meta_err = read_workspace_meta(id_info.root)
  local meta = {}
  if expected_kind == "managed" then
    if not id_info.is_linked_worktree then
      return nil, "main repository root cannot be opened as managed workspace"
    end
    if meta_err then
      return nil, meta_err
    end
    if type(raw_meta) ~= "table" or raw_meta.kind ~= "managed" then
      return nil, "worktree is not owned as a pide managed workspace"
    end
    meta = raw_meta
  else
    if meta_err and not opts.silent then
      util.notify(
        string.format(
          "failed to read workspace metadata (%s): %s",
          id_info.root,
          tostring(meta_err)
        ),
        vim.log.levels.WARN
      )
    elseif type(raw_meta) == "table" then
      meta = raw_meta
    end
  end

  local base_candidate = opts.base_ref or meta.base_ref
  local base_name = lifecycle.symbolic_base_name(opts.base_ref) or meta.base_name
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
    return reopen_existing_workspace(existing, opts)
  end

  local store = storage.open(id_info.root, {
    silent = opts.silent,
    common_dir = id_info.common_dir,
  })
  local ws = register_workspace({
    kind = expected_kind,
    project_id = id_info.project_id,
    root = id_info.root,
    name = opts.name or meta.name,
    branch = id_info.branch,
    base_ref = resolved_base,
    base_name = base_name,
    initial_prompt = meta.initial_prompt,
    archived = false,
    settled = meta.settled,
    settled_at = meta.settled_at,
    settled_reason = meta.settled_reason,
    settled_pr_key = meta.settled_pr_key,
    store = store,
  }, opts)
  if meta.archived and not M.is_read_only(ws) then
    local ok_meta, write_err = lifecycle.persist_meta(ws, { "archived", "archived_at" })
    if not ok_meta and not opts.silent then
      util.notify(
        string.format("failed to persist workspace metadata: %s", tostring(write_err)),
        vim.log.levels.WARN
      )
    end
  end
  return finalize_workspace_open(ws, opts, false)
end

---@class PideWorkspaceOpenOpts
---@field name? string
---@field base_ref? string
---@field silent? boolean
---@field switch? boolean
---@field skip_git_cache_refresh? boolean

---@param root string
---@param opts? PideWorkspaceOpenOpts
---@return table|nil, string|nil
function M.open_default(root, opts)
  return open_existing_workspace(root, "default", opts)
end

---@param root string
---@param opts? PideWorkspaceOpenOpts
---@return table|nil, string|nil
function M.open_managed(root, opts)
  return open_existing_workspace(root, "managed", opts)
end

---@param path string
---@param opts? PideWorkspaceOpenOpts
---@return table|nil, string|nil
function M.attach_external(path, opts)
  opts = opts or {}
  if type(path) ~= "string" or vim.trim(path) == "" then
    return nil, "workspace path is required"
  end
  local target = util.normalize_path(vim.trim(path))
  if vim.fn.isdirectory(target) ~= 1 then
    return nil, "workspace path is not a directory: " .. tostring(path)
  end

  local id_info, err = read_git_identity(target)
  if not id_info then
    return nil, err
  end

  local raw_meta, meta_err = read_workspace_meta(id_info.root)
  if meta_err then
    return nil, meta_err
  end
  if type(raw_meta) == "table" and raw_meta.kind == "managed" then
    return nil, "managed workspace cannot be attached as external"
  end
  local meta = type(raw_meta) == "table" and raw_meta or {}

  local base_candidate = opts.base_ref or meta.base_ref
  local base_name = lifecycle.symbolic_base_name(opts.base_ref) or meta.base_name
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
    return reopen_existing_workspace(existing, opts)
  end

  local store = storage.open(id_info.root, {
    silent = opts.silent,
    common_dir = id_info.common_dir,
  })
  local custom_name = type(opts.name) == "string" and vim.trim(opts.name) or nil
  if custom_name == "" then
    custom_name = nil
  end
  local record = build_workspace_record({
    kind = "external",
    project_id = id_info.project_id,
    root = id_info.root,
    name = custom_name or meta.name,
    branch = id_info.branch,
    base_ref = resolved_base,
    base_name = base_name,
    initial_prompt = meta.initial_prompt,
    archived = false,
    store = store,
  })
  if not M.is_read_only(record) then
    local ok_meta, write_err = lifecycle.persist_meta(record)
    if not ok_meta then
      store:close()
      return nil, write_err
    end
  end
  local ws = commit_workspace_record(record, opts)
  event_emitter.emit({ type = "workspace_attached", ws_id = ws.id, kind = "external" })

  return finalize_workspace_open(ws, opts, true)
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
  local base_name = lifecycle.symbolic_base_name(opts.base_ref)
  local store = storage.open(real_root, {
    silent = opts.silent,
    common_dir = source_info.common_dir,
  })
  local wrote_meta, meta_err = store:write_json(WORKSPACE_META_PATH, {
    kind = "managed",
    name = display_name,
    branch = branch,
    base_ref = resolved_base,
    base_name = base_name,
    initial_prompt = opts.initial_prompt,
    archived = false,
    settled = false,
  })
  if not wrote_meta and not opts.silent then
    util.notify(
      string.format("failed to persist workspace metadata: %s", tostring(meta_err)),
      vim.log.levels.WARN
    )
  end

  local ws = register_workspace({
    kind = "managed",
    project_id = source_info.project_id,
    root = real_root,
    name = display_name,
    branch = branch,
    base_ref = resolved_base,
    base_name = base_name,
    initial_prompt = opts.initial_prompt,
    archived = false,
    store = store,
  }, opts)
  if opts.skip_git_cache_refresh ~= true then
    M.refresh_status_async(ws.id)
  end
  return ws, nil
end

--- Git-only working tree and branch status (no Thread history or activity summary).
---@param ws_id string
---@return table|nil, string|nil
function M.get_status(ws_id)
  local ws, err = M.resolve(ws_id, { allow_archived = true })
  if not ws then
    return nil, err
  end
  return lifecycle.get_status(ws)
end

--- Read-only Git working tree file changes parsed from `--porcelain=v1 -uall`.
---@param ws_id? string
---@return PideGitChangeEntry[]|nil, string|nil
function M.list_git_changes(ws_id)
  local ws, err = M.resolve(ws_id, { allow_archived = true })
  if not ws then
    return nil, err
  end
  return lifecycle.list_git_changes(ws)
end

--- Pure cache-only display read. Never runs Git or authorizes commit/push/merge.
---@param ws_id? string
---@return PideWorkspaceGitStatus|nil, string|nil
function M.get_cached_status(ws_id)
  local ws, err = M.resolve(ws_id, { allow_archived = true })
  if not ws then
    return nil, err
  end
  return git_cache.get_cached(ws), nil
end

---@param ws_id? string
---@param opts? { force?: boolean }
---@return boolean, string|nil
function M.refresh_status_async(ws_id, opts)
  local ws, err = M.resolve(ws_id)
  if not ws then
    return false, err
  end
  return git_cache.refresh_async(ws, opts)
end

---@param fn PideGitAsyncRunner|nil
function M.set_git_status_runner(fn)
  git_cache.set_runner(fn)
end

--- Combined Workspace Git status plus Thread activity/history snapshot.
--- Uses the injected Thread status provider when registered; otherwise falls back to
--- a read-only persisted `.pide/threads.json` snapshot.
---@param ws_id string
---@return table|nil, string|nil
function M.status(ws_id)
  local ws, err = M.resolve(ws_id, { allow_archived = true })
  if not ws then
    return nil, err
  end

  local git_st, git_err = lifecycle.compute_git_status(ws)
  if not git_st then
    return nil, git_err
  end

  local summary = resolve_thread_status(ws)

  return {
    id = ws.id,
    project_id = ws.project_id,
    kind = ws.kind,
    branch = git_st.branch,
    base_ref = ws.base_ref,
    ahead = git_st.ahead,
    behind = git_st.behind,
    staged = git_st.staged,
    unstaged = git_st.unstaged,
    untracked = git_st.untracked,
    changes = git_st.changes,
    dirty = git_st.dirty,
    active_threads = summary.active,
    thread_status = {
      state = summary.state,
      source = summary.source,
      error = summary.error,
      total = summary.total,
      running = summary.running,
      needs_input = summary.needs_input,
      unread = summary.unread,
    },
  },
    nil
end

---@param ws_id string
---@param new_name string
---@return table|nil, string|nil
function M.rename(ws_id, new_name)
  local ws, err = M.resolve(ws_id, { writable = true, allow_archived = true })
  if not ws then
    return nil, err
  end
  return lifecycle.rename(ws, new_name, event_emitter.emit)
end

---@param ws_id string
---@return table|nil, string|nil
function M.preview_archive(ws_id)
  local ws, err = M.resolve(ws_id, { allow_archived = true })
  if not ws then
    return nil, err
  end
  return lifecycle.preview_archive(ws, {
    active_tasks = active_tasks_provider,
    thread_status = thread_status_provider,
    persisted_threads = read_persisted_thread_summary,
  }),
    nil
end

---@param ws_id string
---@param opts? { force?: boolean }
---@return table|nil, string|nil, table|nil
function M.archive(ws_id, opts)
  local ws, err = M.resolve(ws_id, { writable = true, allow_archived = true })
  if not ws then
    return nil, err, nil
  end
  local preview = M.preview_archive(ws_id)
  local archived, arch_err, arch_preview =
    lifecycle.archive(ws, opts, preview, hide_workspace_tab, event_emitter.emit)
  if archived then
    git_cache.clear(ws.id)
    local cur = find_by_tabpage(vim.api.nvim_get_current_tabpage())
    last_tab_ws_id = cur and cur.id or nil
  end
  return archived, arch_err, arch_preview
end

---@param ws_id string
---@param opts? { switch?: boolean, skip_git_cache_refresh?: boolean }
---@return table|nil, string|nil
function M.restore_archived(ws_id, opts)
  opts = opts or {}
  local ws, err = M.resolve(ws_id, { writable = true, allow_archived = true })
  if not ws then
    return nil, err
  end
  local restored, restore_err = lifecycle.restore_archived(ws, event_emitter.emit)
  if not restored then
    return nil, restore_err
  end
  return finalize_workspace_open(restored, opts, true)
end

---@param ws_id string
---@param opts? { touch?: boolean, skip_git_cache_refresh?: boolean }
---@return table|nil, string|nil
switch_workspace = function(ws_id, opts)
  opts = type(opts) == "table" and opts or {}
  local ws = workspaces[ws_id]
  if not ws then
    return nil, "unknown workspace: " .. tostring(ws_id)
  end
  if ws.archived then
    return nil, "workspace is archived: " .. tostring(ws_id)
  end

  ensure_tab_autocmds()

  in_switch = true
  local ok_tab, tab_err = pcall(function()
    if ws.tabpage and vim.api.nvim_tabpage_is_valid(ws.tabpage) then
      vim.api.nvim_set_current_tabpage(ws.tabpage)
    else
      if not can_reuse_current_tabpage(ws) then
        vim.cmd("tabnew")
      end
      ws.tabpage = vim.api.nvim_get_current_tabpage()
    end
  end)
  in_switch = false
  if not ok_tab then
    return nil, tostring(tab_err)
  end

  vim.cmd("tcd " .. vim.fn.fnameescape(ws.root))
  mark_active(ws.id)
  last_tab_ws_id = ws.id
  if opts.touch ~= false then
    M.touch_activity(ws.id, "switch")
  end
  if opts.skip_git_cache_refresh ~= true then
    M.refresh_status_async(ws.id)
  end
  return ws, nil
end

---@param ws_id string
---@return table|nil, string|nil
function M.switch(ws_id)
  return switch_workspace(ws_id, { touch = true })
end

---@param ws_id? string
---@return table|nil, string|nil
function M.park(ws_id)
  local ws, err = M.resolve(ws_id, { writable = true })
  if not ws then
    return nil, err
  end
  return settled.park(ws, event_emitter.emit)
end

---@param ws_id? string
---@param opts? { source?: string, switch?: boolean }
---@return table|nil, string|nil
function M.reactivate(ws_id, opts)
  opts = type(opts) == "table" and opts or {}
  local ws, err = M.resolve(ws_id, { writable = true })
  if not ws then
    return nil, err
  end
  local reactivated, react_err =
    settled.reactivate(ws, settled_providers(), event_emitter.emit, opts)
  if not reactivated then
    return nil, react_err
  end
  if opts.switch == true then
    return switch_workspace(reactivated.id, { touch = false })
  end
  return reactivated, nil
end

---@param ws_id? string
---@param source? string
---@return boolean, string|nil
function M.touch_activity(ws_id, source)
  local ws = ws_id ~= nil and workspaces[ws_id] or M.current()
  return settled.touch_activity(ws, source, settled_providers(), event_emitter.emit)
end

---@param ws_id? string
---@param opts? { pr_state?: table, ws?: table, max_age_ms?: integer }
---@return { settled: boolean, changed: boolean, reason: string, ws_id: string|nil, error?: string }
function M.evaluate_settled(ws_id, opts)
  local ws = ws_id ~= nil and workspaces[ws_id] or M.current()
  return settled.evaluate(ws, settled_providers(), event_emitter.emit, opts)
end

---@param fn fun(ws: table): table
function M.set_restore_provider(fn)
  restore_provider = fn
end

---@param fn fun(ws_id: string): table
function M.set_thread_status_provider(fn)
  thread_status_provider = fn
end

---@param fn fun(ws_id: string): table
function M.set_active_tasks_provider(fn)
  active_tasks_provider = fn
end

---@param fn (fun(ws_id: string): table|nil)|nil
function M.set_pr_state_provider(fn)
  pr_state_provider = fn
end

---@param fn fun(ev: table)
---@return fun() unsubscribe
function M.on_event(fn)
  return event_emitter.on(fn)
end

---@param fn fun(ws: table)
---@return fun() unsubscribe
function M.on_open(fn)
  return open_emitter.on(fn)
end

---@param ws_id string
---@return table|nil
function M.get(ws_id)
  return workspaces[ws_id]
end

--- Unified workspace resolution: falls back to current workspace ONLY when `ws_id == nil`.
---@param ws_id? string
---@param opts? { writable?: boolean, allow_archived?: boolean }
---@return table|nil, string|nil
function M.resolve(ws_id, opts)
  opts = opts or {}
  local ws
  if ws_id ~= nil then
    if type(ws_id) ~= "string" or vim.trim(ws_id) == "" then
      return nil, "workspace not found: " .. tostring(ws_id)
    end
    ws = workspaces[ws_id]
    if not ws then
      return nil, "workspace not found: " .. tostring(ws_id)
    end
  else
    ws = M.current()
    if not ws then
      return nil, "no active workspace"
    end
  end

  if type(ws) ~= "table" or type(ws.root) ~= "string" or vim.trim(ws.root) == "" then
    return nil, "invalid workspace: " .. tostring(ws_id or (type(ws) == "table" and ws.id or ""))
  end
  if ws.archived and opts.allow_archived ~= true then
    return nil, "workspace is archived: " .. tostring(ws.id)
  end
  if not ws.store or ws.store.closed == true then
    return nil, "workspace store is closed: " .. tostring(ws.id)
  end
  if opts.writable and M.is_read_only(ws) then
    return nil, "read_only"
  end
  return ws, nil
end

---@class PideWorkspaceOrigin
---@field project_id string
---@field root string

local function normalize_origin(raw)
  if type(raw) ~= "table" then
    return nil
  end
  local project_id = util.non_empty(raw.project_id)
  local root = util.non_empty(raw.root)
  if not project_id or not root then
    return nil
  end
  if not util.is_abs_path(project_id) or not util.is_abs_path(root) then
    return nil
  end
  return {
    project_id = util.normalize_path(project_id),
    root = util.normalize_path(root),
  }
end

---@param ws_or_id table|string|nil
---@return PideWorkspaceOrigin|nil
function M.origin_of(ws_or_id)
  if type(ws_or_id) == "string" then
    return normalize_origin(workspaces[ws_or_id])
  end
  return normalize_origin(ws_or_id)
end

---@param a table|string|nil
---@param b table|string|nil
---@return boolean
function M.same_origin(a, b)
  local oa = M.origin_of(a)
  local ob = M.origin_of(b)
  if not oa or not ob then
    return false
  end
  return util.path_eq(oa.project_id, ob.project_id) and util.path_eq(oa.root, ob.root)
end

---@param origin PideWorkspaceOrigin|table|nil
---@param opts? { writable?: boolean, allow_archived?: boolean }
---@return table|nil, string|nil
function M.resolve_origin(origin, opts)
  opts = opts or {}
  local target = normalize_origin(origin)
  if not target then
    return nil, "invalid workspace origin"
  end
  for _, id in ipairs(workspace_order) do
    local ws = workspaces[id]
    if ws and M.same_origin(ws, target) then
      if ws.archived and opts.allow_archived ~= true then
        return nil, "workspace is archived: " .. tostring(ws.id)
      end
      if not ws.store or ws.store.closed == true then
        return nil, "workspace store is closed: " .. tostring(ws.id)
      end
      if opts.writable and M.is_read_only(ws) then
        return nil, "read_only"
      end
      return ws, nil
    end
  end
  return nil, "workspace origin not open"
end

---@return table[]
function M.list()
  local out = {}
  for _, id in ipairs(workspace_order) do
    local ws = workspaces[id]
    if ws and not ws.archived then
      table.insert(out, ws)
    end
  end
  return out
end

---@return table[]
function M.list_settled()
  local out = {}
  for _, id in ipairs(workspace_order) do
    local ws = workspaces[id]
    if ws and not ws.archived and ws.settled == true then
      table.insert(out, ws)
    end
  end
  return out
end

---@param id_or_name string
---@return table|nil
function M.find_settled(id_or_name)
  if type(id_or_name) ~= "string" or id_or_name == "" then
    return nil
  end
  local by_id = workspaces[id_or_name]
  if by_id and not by_id.archived and by_id.settled == true then
    return by_id
  end
  for _, id in ipairs(workspace_order) do
    local ws = workspaces[id]
    if ws and not ws.archived and ws.settled == true and ws.name == id_or_name then
      return ws
    end
  end
  return nil
end

---@param ws_or_id table|string|nil
---@return boolean
function M.is_settled(ws_or_id)
  local ws = type(ws_or_id) == "string" and workspaces[ws_or_id] or ws_or_id
  return type(ws) == "table" and not ws.archived and ws.settled == true
end

---@return table[]
function M.list_archived()
  local out = {}
  for _, id in ipairs(workspace_order) do
    local ws = workspaces[id]
    if ws and ws.archived then
      table.insert(out, ws)
    end
  end
  return out
end

---@param id_or_name string
---@return table|nil
function M.find_archived(id_or_name)
  if type(id_or_name) ~= "string" or id_or_name == "" then
    return nil
  end
  local by_id = workspaces[id_or_name]
  if by_id and by_id.archived then
    return by_id
  end
  for _, id in ipairs(workspace_order) do
    local ws = workspaces[id]
    if ws and ws.archived and ws.name == id_or_name then
      return ws
    end
  end
  return nil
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
  return lifecycle.is_read_only(ws)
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

local function is_plan_doc_rel_path(rel)
  return type(rel) == "string" and rel:match("^%.pide/plans/.+%.md$") ~= nil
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
  local explicit_source = vim.b[target_buf].pide_source_type
  local valid_explicit = (
    explicit_source == "plan"
    or explicit_source == "diff"
    or explicit_source == "file"
  )
      and explicit_source
    or nil
  local source_type = vim.b[target_buf].pide_diff_source
    or valid_explicit
    or (vim.b[target_buf].pide_diff_side and "diff" or nil)
    or (is_plan_doc_rel_path(rel) and "plan" or "file")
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
  hook_disposables.dispose()
  refresh_hook_attached = false
  git_cache.reset()
  if tab_augroup_id then
    pcall(vim.api.nvim_del_augroup_by_id, tab_augroup_id)
    tab_augroup_id = nil
  end
  last_tab_ws_id = nil
  in_switch = false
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
  restore_provider = nil
  thread_status_provider = nil
  active_tasks_provider = nil
  pr_state_provider = nil
  event_emitter.clear()
  open_emitter.clear()
end

return M
