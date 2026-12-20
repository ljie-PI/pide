--- Interactive PR preview/edit float, workspace image media picker, and push authorization.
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

local active_session = nil
local invalidated_confirmations = {}

---@param confirmation_id string|nil
---@return string|nil
function M.confirmation_invalidated_reason(confirmation_id)
  if type(confirmation_id) ~= "string" or confirmation_id == "" then
    return nil
  end
  return invalidated_confirmations[confirmation_id]
end

---@param sha string|nil
---@return string
local function short_sha(sha)
  if type(sha) ~= "string" or sha == "" then
    return "?"
  end
  return sha:sub(1, 7)
end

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

---@class PidePrPreviewSubmitPayload
---@field title string
---@field body string
---@field draft boolean
---@field media string[]
---@field authorized boolean
---@field confirmation PidePrConfirmation

---@class PidePrPreviewOpts
---@field target PidePrConfirmation
---@field title string
---@field body string
---@field media? string[]
---@field draft? boolean
---@field unpushed boolean
---@field on_submit fun(payload: PidePrPreviewSubmitPayload): table|nil, string|nil
---@field on_cancel? fun()
---@field silent? boolean

---@param opts PidePrPreviewOpts
---@return table session
function M.open(opts)
  assert(type(opts) == "table", "preview.open opts must be a table")
  local target = pr_target.build_snapshot(opts.target)

  if active_session and active_session.is_open() then
    active_session.close({ restore_focus = false })
  end

  local state = {
    target = target,
    ws_id = target.ws_id,
    ws_root = target.root,
    initial_title = opts.title or "",
    draft = opts.draft == true,
    media = {},
    unpushed = opts.unpushed == true,
    confirmation_version = 1,
    confirmation = nil,
    invalidated = false,
    invalidated_reason = nil,
    submitted_ok = false,
    last_title = nil,
    last_body = nil,
    last_draft = nil,
  }

  local initial_body, normalized_media =
    pr_body.sync_media_section(opts.body or "", state.ws_root, opts.media)
  state.media = normalized_media

  local function build_confirmation_snapshot(title, body, draft, version)
    local fields = vim.deepcopy(state.target)
    fields.title = title
    fields.body = body
    fields.draft = draft
    fields.version = version
    fields.confirmation_id = util.unique_token()
    fields.invalidated = state.invalidated
    fields.invalidated_reason = state.invalidated_reason
    return pr_target.build_snapshot(fields)
  end

  state.last_title = vim.trim(state.initial_title)
  state.last_body = vim.trim(initial_body)
  state.last_draft = state.draft
  state.confirmation =
    build_confirmation_snapshot(state.last_title, state.last_body, state.last_draft, 1)

  local resolved_keys = ui.send_keys.resolve_or_default(config.get().keys)
  local send_hint = ui.send_keys.format_hint(resolved_keys)

  local function format_title()
    local mode = state.draft and "DRAFT" or "READY"
    local parts = {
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
    if #state.media > 0 then
      table.insert(parts, string.format("%d media", #state.media))
    end
    if state.invalidated then
      table.insert(parts, "stale: re-preview required")
    end
    return table.concat(parts, " · ")
  end

  local function format_footer()
    return string.format(
      "%s authorize & submit · <C-x>d draft/ready · <C-x>m media · Esc close",
      send_hint
    )
  end

  local child_picker = nil
  local session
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
      invalidated_confirmations[snap.confirmation_id] = r
    end
  end

  local handle = ui.floats.open({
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
      if active_session == session then
        active_session = nil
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
    if not state.invalidated then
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
    local clean_body = vim.trim(body or "")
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

  local function get_confirmation()
    sync_confirmation("edited")
    return vim.deepcopy(state.confirmation)
  end

  local function get_state()
    local title, body = sync_confirmation("edited")
    local t = state.target
    return {
      ws_id = t.ws_id,
      project_id = t.project_id,
      root = t.root,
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
    state.draft = flag == true
    sync_confirmation("draft_toggled")
    refresh_chrome()
    return state.draft
  end

  local function toggle_draft()
    return set_draft(not state.draft)
  end

  local function discover_images()
    return M.discover_images(state.ws_root)
  end

  local function toggle_media(raw_path)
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

    local idx = index_of(state.media, rel)
    if idx then
      table.remove(state.media, idx)
    else
      table.insert(state.media, rel)
    end

    local title, body = read_editor()
    local updated_body, normalized = pr_body.sync_media_section(body, state.ws_root, state.media)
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

    local found = discover_images()
    local items = {}
    if #found == 0 then
      table.insert(items, { header = true, label = "No image files found in workspace" })
    else
      table.insert(
        items,
        { header = true, label = "Workspace Images (Enter to toggle repo-relative media)" }
      )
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
      table.insert(items, { kind = "clear", label = "Clear all selected media" })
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
          state.media = {}
          local title, body = read_editor()
          local updated_body = pr_body.sync_media_section(body, state.ws_root, {})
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

  local function request_submit()
    if not handle.is_open() then
      return nil, "preview closed"
    end
    ui.floats.leave_insert()
    close_child_picker()

    if not check_workspace_active() or state.invalidated then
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
    local push_target = snap.push_url or snap.remote
    local target_ref = snap.target_ref or ("refs/heads/" .. snap.branch)
    local refspec = string.format("%s:%s", short_sha(snap.head_sha), target_ref)
    local mode_label = snap.draft and "--draft (Draft PR)" or "--ready (Ready for review)"
    local push_label = snap.unpushed and string.format("Push: git push %s %s", push_target, refspec)
      or string.format("Remote: %s (%s, already pushed)", push_target, refspec)

    local items = {}
    if snap.target_repo then
      table.insert(items, { header = true, label = "Repo: " .. snap.target_repo })
    end
    table.insert(items, { header = true, label = push_label })
    table.insert(items, {
      header = true,
      label = string.format(
        "Base: %s (%s) <- Head: %s (%s)",
        snap.base_branch,
        short_sha(snap.base_sha),
        snap.branch,
        short_sha(snap.head_sha)
      ),
    })
    table.insert(items, { header = true, label = "Mode: " .. mode_label })
    table.insert(items, { header = true, label = "Title: " .. snap.title })
    table.insert(items, { action = "cancel", label = "Cancel (do not push or create PR)" })
    table.insert(items, {
      action = "authorize",
      label = snap.unpushed and "Authorize push & create PR" or "Authorize & create PR",
    })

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
      title = "Authorize PR Submit",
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
            title = final_snap.title,
            body = final_snap.body,
            draft = final_snap.draft,
            media = final_snap.media,
            authorized = true,
            confirmation = confirm_snap,
          })
          if not submit_err and type(res) == "table" and res.outcome == "created" then
            state.submitted_ok = true
            handle.close({ restore_focus = true })
          else
            local requires_repreview = type(res) == "table" and res.requires_repreview == true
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
  vim.keymap.set({ "n", "i" }, "<C-x>d", function()
    toggle_draft()
  end, map_opts)
  vim.keymap.set({ "n", "i" }, "<C-x>m", function()
    open_media_picker()
  end, map_opts)
  vim.keymap.set("n", "<Esc>", cancel, map_opts)

  session = {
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
    request_submit = request_submit,
  }
  active_session = session
  return session
end

---@return table|nil
function M.current()
  if active_session and active_session.is_open() then
    return active_session
  end
  active_session = nil
  return nil
end

---@return boolean
function M.save_active_editor()
  local cur = M.current()
  if not cur then
    return false
  end
  if vim.api.nvim_get_current_buf() ~= cur.buf then
    return false
  end
  cur.request_submit()
  return true
end

function M.reset()
  if active_session then
    active_session.close({ restore_focus = false })
    active_session = nil
  end
  invalidated_confirmations = {}
end

return M
