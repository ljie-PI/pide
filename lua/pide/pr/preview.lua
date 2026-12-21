--- Interactive PR preview/edit float (Create & Update), workspace image picker, and authorization.
local config = require("pide.config")
local pr_body = require("pide.pr.body")
local pr_target = require("pide.pr.target")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local uv = vim.uv

local MAX_SCAN_IMAGES = 200
local MAX_SCAN_DEPTH = 6

local IGNORED_DIRS = {
  [".git"] = true,
  [".pide"] = true,
  node_modules = true,
}

local IMAGE_EXTENSIONS = {
  png = true,
  jpg = true,
  jpeg = true,
  gif = true,
  webp = true,
}

local sessions_by_kind = {}
local sessions_by_buf = {}
local last_active_kind = nil

---@param path string|nil
---@return boolean
local function is_supported_image(path)
  if type(path) ~= "string" then
    return false
  end
  local ext = path:match("%.([^./\\]+)$")
  return ext ~= nil and IMAGE_EXTENSIONS[ext:lower()] == true
end

---@param root string|nil
---@return string[]
function M.discover_images(root)
  if type(root) ~= "string" or root == "" then
    return {}
  end
  local results = {}
  local function walk(dir, rel_prefix, depth)
    if depth > MAX_SCAN_DEPTH or #results >= MAX_SCAN_IMAGES then
      return
    end
    local handle = uv.fs_scandir(dir)
    if not handle then
      return
    end
    local entries = {}
    while true do
      local name, ftype = uv.fs_scandir_next(handle)
      if not name then
        break
      end
      table.insert(entries, { name = name, ftype = ftype })
    end
    table.sort(entries, function(a, b)
      return a.name < b.name
    end)
    for _, entry in ipairs(entries) do
      if #results >= MAX_SCAN_IMAGES then
        return
      end
      local full = dir .. "/" .. entry.name
      local rel = rel_prefix == "" and entry.name or (rel_prefix .. "/" .. entry.name)
      local ftype = entry.ftype
      if not ftype then
        local st = uv.fs_stat(full)
        ftype = st and st.type or nil
      end
      if ftype == "directory" then
        if not IGNORED_DIRS[entry.name] then
          walk(full, rel, depth + 1)
        end
      elseif ftype == "file" and is_supported_image(entry.name) then
        table.insert(results, rel)
      end
    end
  end
  walk(root, "", 0)
  return results
end

---@param title string
---@param body string
---@return string[]
local function build_editor_lines(title, body)
  local lines = { "Title: " .. (title or ""), "" }
  local body_text = type(body) == "string" and body or ""
  if body_text ~= "" then
    for _, line in ipairs(vim.split(body_text, "\n", { plain = true })) do
      table.insert(lines, line)
    end
  end
  return lines
end

---@param lines string[]
---@param fallback_title string
---@return string title, string body
local function parse_editor_lines(lines, fallback_title)
  if type(lines) ~= "table" or #lines == 0 then
    return fallback_title or "", ""
  end

  local first = lines[1] or ""
  local explicit = first:match("^[Tt][Ii][Tt][Ll][Ee]:%s*(.*)$")
  local start_idx = 2
  local title
  if explicit ~= nil then
    title = vim.trim(explicit)
  elseif first:match("^#%s+") then
    title = vim.trim(first:gsub("^#%s+", ""))
  else
    title = fallback_title or ""
    start_idx = 1
  end

  while start_idx <= #lines and vim.trim(lines[start_idx]) == "" do
    start_idx = start_idx + 1
  end

  local body_lines = {}
  for i = start_idx, #lines do
    table.insert(body_lines, lines[i])
  end
  return title, vim.trim(table.concat(body_lines, "\n"))
end

---@param list string[]
---@param value string
---@return integer|nil
local function index_of(list, value)
  for i, item in ipairs(list) do
    if item == value then
      return i
    end
  end
  return nil
end

---@param raw table|nil
---@return table|nil
local function copy_remote_snapshot(raw)
  if type(raw) ~= "table" then
    return nil
  end
  return {
    pr_number = tonumber(raw.pr_number or raw.number),
    pr_url = util.non_empty(raw.pr_url or raw.url),
    target_repo = util.non_empty(raw.target_repo or raw.repo or raw.base_repo),
    title = type(raw.title) == "string" and vim.trim(raw.title) or "",
    body = pr_target.normalize_body(raw.body) or "",
    head_sha = util.non_empty(raw.head_sha),
    base_ref = util.non_empty(raw.base_ref),
    state = util.non_empty(raw.state),
    updated_at = util.non_empty(raw.updated_at),
  }
end

---@param operation "create"|"update"
---@param snap table
---@return string title, table[] items
local function build_submit_picker_items(operation, snap)
  local items = {}
  if operation == "update" then
    if snap.target_repo then
      table.insert(items, { header = true, label = "Repo: " .. snap.target_repo })
    end
    table.insert(items, {
      header = true,
      label = string.format(
        "PR: #%s %s",
        tostring(snap.pr_number or "?"),
        tostring(snap.pr_url or "")
      ),
    })
    table.insert(items, {
      header = true,
      label = string.format(
        "Branch: %s -> %s (remote head %s)",
        snap.branch,
        (snap.remote_snapshot and snap.remote_snapshot.base_ref) or snap.base_branch,
        pr_target.short_sha(snap.remote_snapshot and snap.remote_snapshot.head_sha or snap.head_sha)
      ),
    })
    table.insert(items, { header = true, label = "Title: " .. snap.title })
    local body_changed = not snap.remote_snapshot or snap.remote_snapshot.body ~= snap.body
    table.insert(items, {
      header = true,
      label = body_changed and string.format("Body: modified (%d chars)", #snap.body)
        or "Body: unchanged",
    })
    table.insert(items, { action = "cancel", label = "Cancel (do not update PR)" })
    table.insert(items, {
      action = "authorize",
      label = string.format("Authorize & update PR #%s", tostring(snap.pr_number or "?")),
    })
    return "Authorize PR Update", items
  end

  local push_target = snap.push_url or snap.remote
  local target_ref = snap.target_ref or ("refs/heads/" .. snap.branch)
  local refspec = string.format("%s:%s", pr_target.short_sha(snap.head_sha), target_ref)
  local mode_label = snap.draft and "--draft (Draft PR)" or "--ready (Ready for review)"
  local push_label = snap.unpushed and string.format("Push: git push %s %s", push_target, refspec)
    or string.format("Remote: %s (%s, already pushed)", push_target, refspec)

  if snap.target_repo then
    table.insert(items, { header = true, label = "Repo: " .. snap.target_repo })
  end
  table.insert(items, { header = true, label = push_label })
  table.insert(items, {
    header = true,
    label = string.format(
      "Base: %s (%s) <- Head: %s (%s)",
      snap.base_branch,
      pr_target.short_sha(snap.base_sha),
      snap.branch,
      pr_target.short_sha(snap.head_sha)
    ),
  })
  table.insert(items, { header = true, label = "Mode: " .. mode_label })
  table.insert(items, { header = true, label = "Title: " .. snap.title })
  table.insert(items, { action = "cancel", label = "Cancel (do not push or create PR)" })
  table.insert(items, {
    action = "authorize",
    label = snap.unpushed and "Authorize push & create PR" or "Authorize & create PR",
  })
  return "Authorize PR Submit", items
end

---@param pr_number integer|nil
---@param orig table|nil
---@param latest table
---@param draft_title string
---@param draft_body string
---@param drifted_fields? string[]
---@return table[]
local function build_remote_drift_picker_items(
  pr_number,
  orig,
  latest,
  draft_title,
  draft_body,
  drifted_fields
)
  local fields_label = type(drifted_fields) == "table"
      and #drifted_fields > 0
      and table.concat(drifted_fields, ", ")
    or "remote PR"

  local items = {
    {
      header = true,
      label = string.format(
        "Remote PR #%s changed while editing (%s)",
        tostring(pr_number or "?"),
        fields_label
      ),
    },
    { header = true, label = "Your draft title:   " .. tostring(draft_title or "") },
    { header = true, label = "Latest remote title:" .. " " .. tostring(latest.title or "") },
  }
  if orig and orig.title ~= latest.title then
    table.insert(items, { header = true, label = "Original title:     " .. tostring(orig.title) })
  end
  if orig and orig.body ~= latest.body then
    table.insert(items, {
      header = true,
      label = string.format(
        "Remote body changed (%d -> %d chars; your draft: %d chars)",
        #orig.body,
        #latest.body,
        #(draft_body or "")
      ),
    })
  end
  if orig and orig.head_sha ~= latest.head_sha then
    table.insert(items, {
      header = true,
      label = string.format(
        "Remote head SHA changed: %s -> %s",
        pr_target.short_sha(orig.head_sha),
        pr_target.short_sha(latest.head_sha)
      ),
    })
  end

  table.insert(items, {
    action = "cancel",
    label = "Cancel (keep my draft open to inspect/edit)",
  })
  table.insert(items, {
    action = "adopt",
    label = "Keep my draft & adopt latest remote baseline (re-confirm next)",
  })
  table.insert(items, {
    action = "reload",
    label = "Reload latest remote PR into editor (discard local edits)",
  })
  return items
end

---@class PidePrPreviewSubmitPayload
---@field operation "create"|"update"
---@field title string
---@field body string
---@field draft boolean
---@field media string[]
---@field authorized boolean
---@field confirmation PidePrConfirmation
---@field pr_number? integer
---@field pr_url? string
---@field remote_snapshot? table

---@class PidePrPreviewOpts
---@field operation? "create"|"update"
---@field target PidePrConfirmation
---@field title string
---@field body string
---@field media? string[]
---@field draft? boolean
---@field unpushed? boolean
---@field pr_number? integer
---@field pr_url? string
---@field remote_snapshot? table
---@field on_submit fun(payload: PidePrPreviewSubmitPayload): table|nil, string|nil
---@field on_cancel? fun()
---@field silent? boolean

---@param opts PidePrPreviewOpts
---@return table session
function M.open(opts)
  assert(type(opts) == "table", "preview.open opts must be a table")
  local operation = opts.operation == "update" and "update" or "create"
  local target = pr_target.build_snapshot(opts.target)

  local existing_same_kind = sessions_by_kind[operation]
  if existing_same_kind and existing_same_kind.is_open() then
    existing_same_kind.close({ restore_focus = false })
  end

  local remote_snap = operation == "update" and copy_remote_snapshot(opts.remote_snapshot) or nil
  local pr_number = tonumber(opts.pr_number)
    or (remote_snap and remote_snap.pr_number)
    or target.pr_number
  local pr_url = util.non_empty(opts.pr_url)
    or (remote_snap and remote_snap.pr_url)
    or target.pr_url

  local state = {
    operation = operation,
    target = target,
    ws_id = target.ws_id,
    ws_root = target.root,
    pr_number = pr_number,
    pr_url = pr_url,
    remote_snapshot = remote_snap,
    initial_title = opts.title or "",
    draft = operation == "create" and opts.draft == true or false,
    media = {},
    unpushed = operation == "create" and opts.unpushed == true or false,
    confirmation_version = 1,
    confirmation = nil,
    invalidated = false,
    invalidated_reason = nil,
    pending_remote_drift = nil,
    submitted_ok = false,
    last_title = nil,
    last_body = nil,
    last_draft = nil,
    last_drift_picker = nil,
  }

  local initial_body, normalized_media =
    pr_body.sync_media_section(opts.body or "", state.ws_root, opts.media)
  state.media = normalized_media

  local function build_confirmation_snapshot(title, body, draft, version)
    local fields = vim.deepcopy(state.target)
    fields.operation = state.operation
    fields.title = title
    fields.body = body
    fields.version = version
    fields.confirmation_id = util.unique_token()
    fields.invalidated = state.invalidated
    fields.invalidated_reason = state.invalidated_reason
    if state.operation == "create" then
      fields.draft = draft
    else
      fields.draft = nil
      fields.pr_number = state.pr_number
      fields.pr_url = state.pr_url
      if state.remote_snapshot then
        fields.target_repo = fields.target_repo or state.remote_snapshot.target_repo
        fields.remote_title = state.remote_snapshot.title
        fields.remote_body = state.remote_snapshot.body
        fields.remote_head_sha = state.remote_snapshot.head_sha
        fields.remote_base_ref = state.remote_snapshot.base_ref
        fields.remote_state = state.remote_snapshot.state
        fields.remote_updated_at = state.remote_snapshot.updated_at
      end
    end
    return pr_target.build_snapshot(fields)
  end

  state.last_title = vim.trim(state.initial_title)
  state.last_body = pr_target.normalize_body(initial_body) or ""
  state.last_draft = state.draft
  state.confirmation =
    build_confirmation_snapshot(state.last_title, state.last_body, state.last_draft, 1)

  local resolved_keys = ui.send_keys.resolve_or_default(config.get().keys)
  local send_hint = ui.send_keys.format_hint(resolved_keys)

  local function format_title()
    local parts
    if state.operation == "update" then
      local num_tag = state.pr_number and ("#" .. tostring(state.pr_number)) or ""
      parts = {
        string.format("PR Edit %s", num_tag ~= "" and num_tag or "[UPDATE]"),
        string.format(
          "%s (%s -> %s)",
          state.target.target_repo or state.target.remote or "origin",
          state.target.branch or "HEAD",
          (state.remote_snapshot and state.remote_snapshot.base_ref)
            or state.target.base_branch
            or "main"
        ),
      }
    else
      local mode = state.draft and "DRAFT" or "READY"
      parts = {
        string.format("PR Preview [%s]", mode),
        string.format(
          "%s -> %s (%s)",
          state.target.branch or "HEAD",
          state.target.base_branch or "main",
          state.target.remote or "origin"
        ),
      }
      if state.unpushed then
        table.insert(parts, "push needed")
      end
    end
    if #state.media > 0 then
      table.insert(parts, string.format("%d media", #state.media))
    end
    if state.invalidated then
      table.insert(parts, "stale: re-preview required")
    end
    return table.concat(parts, " · ")
  end

  local function format_footer()
    if state.operation == "update" then
      return string.format("%s authorize & update · <C-x>m media · Esc close", send_hint)
    end
    return string.format(
      "%s authorize & submit · <C-x>d draft/ready · <C-x>m media · Esc close",
      send_hint
    )
  end

  local child_picker = nil
  local session
  local handle
  local augroup_id = nil
  local unsub_ws = nil

  local function close_child_picker()
    if child_picker and child_picker.is_open() then
      child_picker.close({ restore_focus = false })
    end
    child_picker = nil
  end

  local function cleanup_watchers()
    if augroup_id then
      pcall(vim.api.nvim_del_augroup_by_id, augroup_id)
      augroup_id = nil
    end
    if unsub_ws then
      pcall(unsub_ws)
      unsub_ws = nil
    end
  end

  local function mark_snapshot_invalidated(snap, reason)
    if type(snap) ~= "table" then
      return
    end
    local r = util.non_empty(reason) or "invalidated"
    snap.invalidated = true
    snap.invalidated_reason = r
    if util.non_empty(snap.confirmation_id) then
      pr_target.invalidate(snap.confirmation_id, r)
    end
  end

  handle = ui.floats.open({
    relative = "editor",
    lines = build_editor_lines(state.initial_title, initial_body),
    width = math.min(96, math.max(60, vim.o.columns - 10)),
    height = math.min(28, math.max(12, vim.o.lines - 8)),
    title = format_title(),
    footer = format_footer(),
    filetype = "markdown",
    focus = true,
    modifiable = true,
    on_close = function()
      ui.floats.leave_insert()
      close_child_picker()
      cleanup_watchers()
      if not state.submitted_ok then
        mark_snapshot_invalidated(state.confirmation, state.invalidated_reason or "cancelled")
      end
      if sessions_by_kind[operation] == session then
        sessions_by_kind[operation] = nil
      end
      if handle and sessions_by_buf[handle.buf] == session then
        sessions_by_buf[handle.buf] = nil
      end
      if last_active_kind == operation then
        local other = operation == "create" and "update" or "create"
        last_active_kind = (sessions_by_kind[other] and sessions_by_kind[other].is_open()) and other
          or nil
      end
    end,
  })
  vim.wo[handle.win].wrap = true
  vim.wo[handle.win].linebreak = true

  local function refresh_chrome()
    if not handle.is_open() then
      return
    end
    pcall(vim.api.nvim_win_set_config, handle.win, {
      title = " " .. format_title() .. " ",
      title_pos = "left",
      footer = " " .. format_footer() .. " ",
      footer_pos = "left",
    })
  end

  local function invalidate_session(reason)
    local r = util.non_empty(reason) or "invalidated"
    mark_snapshot_invalidated(state.confirmation, r)
    if r ~= "remote_drift" then
      state.pending_remote_drift = nil
    end
    if
      not state.invalidated
      or (state.invalidated_reason == "remote_drift" and r ~= "remote_drift")
    then
      state.invalidated = true
      state.invalidated_reason = r
      refresh_chrome()
    end
  end

  local function read_editor()
    if not vim.api.nvim_buf_is_valid(handle.buf) then
      return state.last_title or state.initial_title, state.last_body or initial_body
    end
    local lines = vim.api.nvim_buf_get_lines(handle.buf, 0, -1, false)
    return parse_editor_lines(lines, state.initial_title)
  end

  local function sync_confirmation(change_reason)
    local title, body = read_editor()
    local clean_title = vim.trim(title or "")
    local clean_body = pr_target.normalize_body(body) or ""
    if
      clean_title ~= state.last_title
      or clean_body ~= state.last_body
      or state.draft ~= state.last_draft
    then
      mark_snapshot_invalidated(state.confirmation, change_reason or "version_changed")
      state.confirmation_version = state.confirmation_version + 1
      state.last_title = clean_title
      state.last_body = clean_body
      state.last_draft = state.draft
      state.confirmation = build_confirmation_snapshot(
        clean_title,
        clean_body,
        state.draft,
        state.confirmation_version
      )
    end
    return clean_title, clean_body
  end

  local function check_workspace_active()
    local ws_obj = workspace.get(state.ws_id)
    if not ws_obj or ws_obj.archived then
      invalidate_session("workspace_archived")
      return false
    end
    local cur = workspace.current()
    if cur and cur.id ~= state.ws_id then
      invalidate_session("workspace_switched")
      return false
    end
    if
      ws_obj.tabpage
      and vim.api.nvim_tabpage_is_valid(ws_obj.tabpage)
      and ws_obj.tabpage ~= vim.api.nvim_get_current_tabpage()
    then
      invalidate_session("workspace_switched")
      return false
    end
    local cur_cwd = util.normalize_path(vim.fn.getcwd())
    if not util.is_path_within(cur_cwd, state.ws_root) then
      invalidate_session("workspace_switched")
      return false
    end
    return true
  end

  augroup_id =
    vim.api.nvim_create_augroup("PidePrPreview_" .. tostring(handle.buf), { clear = true })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = augroup_id,
    buffer = handle.buf,
    callback = function()
      sync_confirmation("edited")
    end,
  })
  vim.api.nvim_create_autocmd({ "TabEnter", "DirChanged" }, {
    group = augroup_id,
    callback = function()
      if handle.is_open() then
        check_workspace_active()
      end
    end,
  })
  unsub_ws = workspace.on_event(function(ev)
    if type(ev) == "table" and ev.type == "workspace_archived" and ev.ws_id == state.ws_id then
      invalidate_session("workspace_archived")
    end
  end)

  local function write_editor(title, body)
    if not vim.api.nvim_buf_is_valid(handle.buf) then
      return
    end
    local cursor = handle.is_open() and vim.api.nvim_win_get_cursor(handle.win) or { 1, 0 }
    local lines = build_editor_lines(title, body)
    vim.api.nvim_buf_set_lines(handle.buf, 0, -1, false, lines)
    if handle.is_open() then
      local row = util.clamp(cursor[1], 1, #lines)
      pcall(vim.api.nvim_win_set_cursor, handle.win, { row, cursor[2] })
    end
    sync_confirmation("edited")
  end

  local function adopt_remote_baseline(latest_remote)
    if state.operation ~= "update" or type(latest_remote) ~= "table" then
      return false
    end
    mark_snapshot_invalidated(state.confirmation, "remote_baseline_updated")
    state.pending_remote_drift = nil
    state.remote_snapshot = copy_remote_snapshot(latest_remote)
    state.pr_number = state.remote_snapshot.pr_number or state.pr_number
    state.pr_url = state.remote_snapshot.pr_url or state.pr_url
    if state.remote_snapshot.target_repo then
      state.target.target_repo = state.remote_snapshot.target_repo
    end
    state.invalidated = false
    state.invalidated_reason = nil
    local title, body = read_editor()
    state.last_title = vim.trim(title or "")
    state.last_body = pr_target.normalize_body(body) or ""
    state.confirmation_version = state.confirmation_version + 1
    state.confirmation = build_confirmation_snapshot(
      state.last_title,
      state.last_body,
      state.draft,
      state.confirmation_version
    )
    refresh_chrome()
    return true
  end

  local function reload_remote_pr(latest_remote)
    if state.operation ~= "update" or type(latest_remote) ~= "table" then
      return false
    end
    state.pending_remote_drift = nil
    local snap = copy_remote_snapshot(latest_remote)
    state.initial_title = snap.title
    local synced_body, normalized = pr_body.sync_media_section(snap.body, state.ws_root, nil)
    state.media = normalized
    write_editor(snap.title, synced_body)
    return adopt_remote_baseline(snap)
  end

  local function get_confirmation()
    sync_confirmation("edited")
    return vim.deepcopy(state.confirmation)
  end

  local function get_state()
    local title, body = sync_confirmation("edited")
    local t = state.target
    return {
      operation = state.operation,
      ws_id = t.ws_id,
      project_id = t.project_id,
      root = t.root,
      pr_number = state.pr_number,
      pr_url = state.pr_url,
      remote_snapshot = copy_remote_snapshot(state.remote_snapshot),
      title = title,
      body = body,
      draft = state.draft,
      media = vim.list_slice(state.media),
      remote = t.remote or "origin",
      push_url = t.push_url,
      target_repo = t.target_repo,
      branch = t.branch or "HEAD",
      target_ref = t.target_ref,
      base_ref = t.base_ref,
      base_branch = t.base_branch or "main",
      base_sha = t.base_sha,
      head_sha = t.head_sha,
      unpushed = state.unpushed,
      confirmation_version = state.confirmation_version,
      confirmation = vim.deepcopy(state.confirmation),
      invalidated = state.invalidated,
      invalidated_reason = state.invalidated_reason,
    }
  end

  local function set_title(new_title)
    local _, body = read_editor()
    state.initial_title = tostring(new_title or "")
    write_editor(state.initial_title, body)
  end

  local function set_body(new_body)
    local title = read_editor()
    write_editor(title, tostring(new_body or ""))
  end

  local function set_draft(flag)
    if state.operation ~= "create" then
      return false
    end
    state.draft = flag == true
    sync_confirmation("draft_toggled")
    refresh_chrome()
    return state.draft
  end

  local function toggle_draft()
    if state.operation ~= "create" then
      return false
    end
    return set_draft(not state.draft)
  end

  local function discover_images()
    return M.discover_images(state.ws_root)
  end

  local function sync_media_from_editor()
    local title, body = read_editor()
    local _, current_media = pr_body.sync_media_section(body, state.ws_root, nil)
    state.media = current_media
    return title, body
  end

  local function toggle_media(raw_path)
    local title, body = sync_media_from_editor()
    if type(raw_path) ~= "string" or vim.trim(raw_path) == "" then
      return nil, "invalid media path"
    end
    local rel = workspace.relative_path(state.ws_root, vim.trim(raw_path))
    if not rel then
      return nil, "media path must stay inside workspace"
    end
    if not is_supported_image(rel) then
      return nil, "unsupported image format"
    end

    local removed = nil
    local idx = index_of(state.media, rel)
    if idx then
      table.remove(state.media, idx)
      removed = { rel }
    else
      table.insert(state.media, rel)
    end

    local updated_body, normalized =
      pr_body.sync_media_section(body, state.ws_root, state.media, { removed = removed })
    state.media = normalized
    write_editor(title, updated_body)
    refresh_chrome()
    return vim.list_slice(state.media), nil
  end

  local function open_media_picker()
    if not handle.is_open() then
      return nil, "preview closed"
    end
    ui.floats.leave_insert()
    close_child_picker()
    sync_media_from_editor()
    refresh_chrome()

    local found = discover_images()
    local items = {}
    if #found == 0 then
      table.insert(items, { header = true, label = "No image files found in workspace" })
    else
      table.insert(items, {
        header = true,
        label = "Workspace Images (local repo-relative paths; no upload)",
      })
      for _, rel in ipairs(found) do
        local selected = index_of(state.media, rel) ~= nil
        table.insert(items, {
          kind = "toggle",
          path = rel,
          selected = selected,
          label = string.format("[%s] %s", selected and "x" or " ", rel),
        })
      end
    end
    if #state.media > 0 then
      table.insert(items, { kind = "clear", label = "Clear selected local workspace media" })
    end

    child_picker = ui.floats.open_picker({
      title = "PR UI Media (repo-relative)",
      footer = "j/k move · Enter toggle · Esc back to preview",
      items = items,
      width = math.min(80, math.max(52, vim.o.columns - 12)),
      on_select = function(item)
        child_picker = nil
        if item.kind == "toggle" then
          toggle_media(item.path)
        elseif item.kind == "clear" then
          local prev = vim.list_slice(state.media)
          state.media = {}
          local title, body = read_editor()
          local updated_body, normalized = pr_body.sync_media_section(
            body,
            state.ws_root,
            {},
            { removed = prev }
          )
          state.media = normalized
          write_editor(title, updated_body)
          refresh_chrome()
        end
      end,
      on_cancel = function()
        child_picker = nil
      end,
    })
    return child_picker, nil
  end

  local function open_remote_drift_picker(res)
    if not handle.is_open() or type(res) ~= "table" or type(res.latest_remote) ~= "table" then
      return nil
    end
    close_child_picker()
    local latest = copy_remote_snapshot(res.latest_remote)
    local draft_title, draft_body = read_editor()
    local items = build_remote_drift_picker_items(
      state.pr_number,
      state.remote_snapshot,
      latest,
      draft_title,
      draft_body,
      res.drifted_fields
    )

    child_picker = ui.floats.open_picker({
      title = "Remote PR Changed · Compare & Re-confirm",
      footer = "j/k move · Enter choose · Esc keep draft",
      items = items,
      width = math.min(92, math.max(60, vim.o.columns - 10)),
      on_select = function(item)
        child_picker = nil
        state.last_drift_picker = nil
        if item.action == "adopt" then
          adopt_remote_baseline(latest)
        elseif item.action == "reload" then
          reload_remote_pr(latest)
        end
      end,
      on_cancel = function()
        child_picker = nil
        state.last_drift_picker = nil
      end,
    })
    state.last_drift_picker = child_picker
    return child_picker
  end

  local function request_submit()
    if not handle.is_open() then
      return nil, "preview closed"
    end
    ui.floats.leave_insert()
    close_child_picker()

    if not check_workspace_active() then
      local reason = state.invalidated_reason or "confirmation_invalidated"
      if not opts.silent then
        util.notify(
          "PR preview confirmation invalidated (" .. reason .. "); re-preview required",
          vim.log.levels.WARN
        )
      end
      return nil, reason
    end

    if
      state.operation == "update"
      and state.invalidated_reason == "remote_drift"
      and state.pending_remote_drift
    then
      return open_remote_drift_picker(state.pending_remote_drift), nil
    end

    if state.invalidated then
      local reason = state.invalidated_reason or "confirmation_invalidated"
      if not opts.silent then
        util.notify(
          "PR preview confirmation invalidated (" .. reason .. "); re-preview required",
          vim.log.levels.WARN
        )
      end
      return nil, reason
    end

    local snap = get_state()
    if vim.trim(snap.title) == "" then
      if not opts.silent then
        util.notify("PR title cannot be empty", vim.log.levels.WARN)
      end
      return nil, "missing_title"
    end

    local confirm_snap = vim.deepcopy(snap.confirmation)
    local picker_title, items = build_submit_picker_items(state.operation, snap)

    local function rotate_confirmation()
      if not state.invalidated then
        state.confirmation_version = state.confirmation_version + 1
        state.confirmation = build_confirmation_snapshot(
          state.last_title,
          state.last_body,
          state.last_draft,
          state.confirmation_version
        )
      end
    end

    local function cancel_auth_picker()
      child_picker = nil
      mark_snapshot_invalidated(confirm_snap, "cancelled")
      rotate_confirmation()
    end

    child_picker = ui.floats.open_picker({
      title = picker_title,
      footer = "j/k move · Enter confirm · Esc cancel",
      items = items,
      width = math.min(88, math.max(58, vim.o.columns - 10)),
      on_select = function(item)
        child_picker = nil
        if item.action ~= "authorize" then
          cancel_auth_picker()
          return
        end
        local final_snap = get_state()
        if type(opts.on_submit) == "function" then
          local res, submit_err = opts.on_submit({
            operation = state.operation,
            title = final_snap.title,
            body = final_snap.body,
            draft = final_snap.draft,
            media = final_snap.media,
            authorized = true,
            confirmation = confirm_snap,
            pr_number = final_snap.pr_number,
            pr_url = final_snap.pr_url,
            remote_snapshot = final_snap.remote_snapshot,
          })
          local success_outcome = state.operation == "update" and "updated" or "created"
          if not submit_err and type(res) == "table" and res.outcome == success_outcome then
            state.submitted_ok = true
            handle.close({ restore_focus = true })
          elseif
            state.operation == "update"
            and type(res) == "table"
            and res.outcome == "remote_drift"
          then
            mark_snapshot_invalidated(confirm_snap, "remote_drift")
            state.pending_remote_drift = res
            invalidate_session("remote_drift")
            open_remote_drift_picker(res)
          else
            local requires_repreview = type(res) == "table"
              and (res.requires_repreview == true or res.requires_reconfirm == true)
            local inv_reason = requires_repreview and (res.outcome or "drift") or "submit_failed"
            mark_snapshot_invalidated(confirm_snap, inv_reason)
            if requires_repreview then
              invalidate_session(inv_reason)
            else
              rotate_confirmation()
            end
          end
        end
      end,
      on_cancel = cancel_auth_picker,
    })
    return child_picker, nil
  end

  local function cancel()
    ui.floats.leave_insert()
    close_child_picker()
    invalidate_session("cancelled")
    handle.close({ restore_focus = true })
    if type(opts.on_cancel) == "function" then
      pcall(opts.on_cancel)
    end
  end

  local _, key_err = ui.send_keys.bind_composer(handle.buf, config.get().keys, function()
    request_submit()
  end)
  if key_err then
    util.notify(key_err .. " (using safe defaults)", vim.log.levels.WARN)
  end

  local map_opts = { buffer = handle.buf, silent = true, nowait = true }
  if state.operation == "create" then
    vim.keymap.set({ "n", "i" }, "<C-x>d", function()
      toggle_draft()
    end, map_opts)
  end
  vim.keymap.set({ "n", "i" }, "<C-x>m", function()
    open_media_picker()
  end, map_opts)
  vim.keymap.set("n", "<Esc>", cancel, map_opts)

  session = {
    operation = state.operation,
    win = handle.win,
    buf = handle.buf,
    is_open = handle.is_open,
    close = handle.close,
    cancel = cancel,
    invalidate = invalidate_session,
    get_state = get_state,
    get_confirmation = get_confirmation,
    set_title = set_title,
    set_body = set_body,
    set_draft = set_draft,
    toggle_draft = toggle_draft,
    discover_images = discover_images,
    toggle_media = toggle_media,
    open_media_picker = open_media_picker,
    adopt_remote_baseline = adopt_remote_baseline,
    reload_remote_pr = reload_remote_pr,
    get_drift_picker = function()
      return state.last_drift_picker
    end,
    request_submit = request_submit,
  }
  sessions_by_kind[operation] = session
  sessions_by_buf[handle.buf] = session
  last_active_kind = operation
  return session
end

---@param kind? "create"|"update"
---@return table|nil
function M.current(kind)
  if kind == "create" or kind == "update" then
    local sess = sessions_by_kind[kind]
    if sess and sess.is_open() then
      return sess
    end
    sessions_by_kind[kind] = nil
    return nil
  end

  local cur_buf = vim.api.nvim_get_current_buf()
  local by_buf = sessions_by_buf[cur_buf]
  if by_buf and by_buf.is_open() then
    return by_buf
  end
  if last_active_kind then
    local sess = sessions_by_kind[last_active_kind]
    if sess and sess.is_open() then
      return sess
    end
    sessions_by_kind[last_active_kind] = nil
  end
  for _, op in ipairs({ "update", "create" }) do
    local sess = sessions_by_kind[op]
    if sess and sess.is_open() then
      return sess
    end
    sessions_by_kind[op] = nil
  end
  return nil
end

---@return boolean
function M.save_active_editor()
  local cur_buf = vim.api.nvim_get_current_buf()
  local session = sessions_by_buf[cur_buf]
  if not session or not session.is_open() then
    sessions_by_buf[cur_buf] = nil
    return false
  end
  session.request_submit()
  return true
end

function M.reset()
  for _, op in ipairs({ "update", "create" }) do
    local sess = sessions_by_kind[op]
    if sess then
      sess.close({ restore_focus = false })
    end
  end
  sessions_by_kind = {}
  sessions_by_buf = {}
  last_active_kind = nil
end

return M
