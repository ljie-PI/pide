--- Interactive PR preview/edit float, workspace image media picker, and push authorization.
local config = require("pide.config")
local pr_body = require("pide.pr.body")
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

---@class PidePrPreviewOpts
---@field ws_id string
---@field ws_root string
---@field title string
---@field body string
---@field media? string[]
---@field draft? boolean
---@field remote string
---@field branch string
---@field base_branch string
---@field unpushed boolean
---@field on_submit fun(payload: PidePrPreviewSubmitPayload): table|nil, string|nil
---@field on_cancel? fun()

---@param opts PidePrPreviewOpts
---@return table session
function M.open(opts)
  assert(type(opts) == "table", "preview.open opts must be a table")

  if active_session and active_session.is_open() then
    active_session.close({ restore_focus = false })
  end

  local state = {
    ws_id = opts.ws_id,
    ws_root = opts.ws_root,
    initial_title = opts.title or "",
    draft = opts.draft == true,
    media = {},
    remote = opts.remote or "origin",
    branch = opts.branch or "HEAD",
    base_branch = opts.base_branch or "main",
    unpushed = opts.unpushed == true,
  }

  local initial_body, normalized_media =
    pr_body.sync_media_section(opts.body or "", state.ws_root, opts.media)
  state.media = normalized_media

  local resolved_keys = ui.send_keys.resolve_or_default(config.get().keys)
  local send_hint = ui.send_keys.format_hint(resolved_keys)

  local function format_title()
    local mode = state.draft and "DRAFT" or "READY"
    local parts = {
      string.format("PR Preview [%s]", mode),
      string.format("%s -> %s (%s)", state.branch, state.base_branch, state.remote),
    }
    if state.unpushed then
      table.insert(parts, "push needed")
    end
    if #state.media > 0 then
      table.insert(parts, string.format("%d media", #state.media))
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

  local function close_child_picker()
    if child_picker and child_picker.is_open() then
      child_picker.close({ restore_focus = false })
    end
    child_picker = nil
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

  local function read_editor()
    if not vim.api.nvim_buf_is_valid(handle.buf) then
      return state.initial_title, initial_body
    end
    local lines = vim.api.nvim_buf_get_lines(handle.buf, 0, -1, false)
    return parse_editor_lines(lines, state.initial_title)
  end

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
  end

  local function get_state()
    local title, body = read_editor()
    return {
      ws_id = state.ws_id,
      title = title,
      body = body,
      draft = state.draft,
      media = vim.list_slice(state.media),
      remote = state.remote,
      branch = state.branch,
      base_branch = state.base_branch,
      unpushed = state.unpushed,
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

    local snap = get_state()
    if vim.trim(snap.title) == "" then
      util.notify("PR title cannot be empty", vim.log.levels.WARN)
      return nil, "missing_title"
    end

    local mode_label = snap.draft and "--draft (Draft PR)" or "--ready (Ready for review)"
    local push_label = snap.unpushed
        and string.format("Push: git push -u %s %s", snap.remote, snap.branch)
      or string.format("Remote: %s/%s (already pushed)", snap.remote, snap.branch)

    local items = {
      { header = true, label = push_label },
      {
        header = true,
        label = string.format("Base: %s <- Head: %s", snap.base_branch, snap.branch),
      },
      { header = true, label = "Mode: " .. mode_label },
      { header = true, label = "Title: " .. snap.title },
      { action = "cancel", label = "Cancel (do not push or create PR)" },
      {
        action = "authorize",
        label = snap.unpushed and "Authorize push & create PR" or "Authorize & create PR",
      },
    }

    child_picker = ui.floats.open_picker({
      title = "Authorize PR Submit",
      footer = "j/k move · Enter confirm · Esc cancel",
      items = items,
      width = math.min(80, math.max(56, vim.o.columns - 10)),
      on_select = function(item)
        child_picker = nil
        if item.action ~= "authorize" then
          return
        end
        local final_snap = get_state()
        handle.close({ restore_focus = true })
        if type(opts.on_submit) == "function" then
          opts.on_submit({
            title = final_snap.title,
            body = final_snap.body,
            draft = final_snap.draft,
            media = final_snap.media,
            authorized = true,
          })
        end
      end,
      on_cancel = function()
        child_picker = nil
      end,
    })
    return child_picker, nil
  end

  local function cancel()
    ui.floats.leave_insert()
    close_child_picker()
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
    get_state = get_state,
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
end

return M
