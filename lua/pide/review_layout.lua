--- Uncommitted Diff (`HEAD` vs worktree) loader and wide (`>= 78`) / narrow (`< 78`) layout.
local comment_anchors = require("pide.comment_anchors")
local comment_store = require("pide.comment_store")
local nav = require("pide.nav")
local util = require("pide.util")

local M = {}

M.NARROW_THRESHOLD = 78

local columns_override = nil

---@param cols integer|nil
function M.set_columns_override(cols)
  columns_override = cols
end

local function is_valid_win_in_tab(win, tab)
  return win ~= nil and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) == tab
end

---@param tabpage? integer
---@return integer
function M.effective_code_width(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local dock_cols = 0
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if
      vim.api.nvim_win_get_config(win).relative == ""
      and vim.w[win].pide_panel == true
      and vim.wo[win].winfixwidth == true
    then
      dock_cols = dock_cols + vim.api.nvim_win_get_width(win)
    end
  end
  local total_cols = columns_override or vim.o.columns
  return math.max(0, total_cols - dock_cols)
end

---@param tabpage? integer
---@return boolean
function M.is_narrow(tabpage)
  return M.effective_code_width(tabpage) < M.NARROW_THRESHOLD
end

---@param current_diffopt string|nil
---@return string
function M.ensure_diffopt(current_diffopt)
  local parts = {}
  local has_indent = false
  local has_inline = false

  for item in tostring(current_diffopt or ""):gmatch("[^,]+") do
    if item == "indent-heuristic" then
      has_indent = true
      table.insert(parts, item)
    elseif vim.startswith(item, "inline:") then
      if not has_inline then
        table.insert(parts, "inline:char")
        has_inline = true
      end
    elseif item ~= "" then
      table.insert(parts, item)
    end
  end

  if not has_indent then
    table.insert(parts, "indent-heuristic")
  end
  if not has_inline then
    table.insert(parts, "inline:char")
  end
  return table.concat(parts, ",")
end

local function parse_name_status_z(raw)
  local entries = {}
  if type(raw) ~= "string" or raw == "" then
    return entries
  end
  local tokens = vim.split(raw, "\0", { plain = true })
  local i = 1
  while i + 1 <= #tokens do
    local code = tokens[i]
    local path = tokens[i + 1]
    if code ~= "" and path ~= "" then
      table.insert(entries, { status = code:sub(1, 1), path = path })
    end
    i = i + 2
  end
  return entries
end

local function parse_nul_paths(raw)
  local paths = {}
  if type(raw) ~= "string" or raw == "" then
    return paths
  end
  for _, p in ipairs(vim.split(raw, "\0", { plain = true })) do
    if p ~= "" then
      table.insert(paths, p)
    end
  end
  return paths
end

local function find_loaded_file_buf(abs_path)
  local target = util.normalize_path(abs_path)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) then
      if vim.bo[buf].buftype == "" and vim.b[buf].pide_diff_side ~= "base" then
        local name = vim.api.nvim_buf_get_name(buf)
        if name ~= "" and util.normalize_path(name) == target then
          return buf
        end
      end
    end
  end
  return nil
end

---@class PideReviewFileEntry
---@field path string
---@field status string

---@param ws table
---@param opts? { file?: string, base_ref?: string }
---@return { base_ref: string, files: PideReviewFileEntry[] }|nil, string|nil
function M.discover_changes(ws, opts)
  opts = opts or {}
  if not ws or type(ws.root) ~= "string" then
    return nil, "no active workspace"
  end

  local head_sha = comment_store.resolve_base_ref(ws.root, opts.base_ref)
  if not head_sha then
    return nil, "failed to resolve HEAD commit"
  end

  local by_path = {}
  local diff_out = util.run_git(ws.root, { "diff", "--name-status", "--no-renames", "-z", "HEAD" })
  for _, item in ipairs(parse_name_status_z(diff_out)) do
    by_path[item.path] = { path = item.path, status = item.status }
  end

  local untracked_out =
    util.run_git(ws.root, { "ls-files", "--others", "--exclude-standard", "-z" })
  for _, path in ipairs(parse_nul_paths(untracked_out)) do
    if not by_path[path] then
      by_path[path] = { path = path, status = "?" }
    end
  end

  -- Include unsaved [+] workspace buffers so live in-memory edits are reviewable without saving.
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if
      vim.api.nvim_buf_is_valid(buf)
      and vim.api.nvim_buf_is_loaded(buf)
      and vim.bo[buf].buftype == ""
      and vim.bo[buf].modified
      and vim.b[buf].pide_diff_side ~= "base"
    then
      local rel = comment_store.relative_path(ws.root, vim.api.nvim_buf_get_name(buf))
      if rel and not by_path[rel] then
        by_path[rel] = { path = rel, status = "M" }
      end
    end
  end

  if type(opts.file) == "string" and opts.file ~= "" then
    local req_rel = comment_store.relative_path(ws.root, opts.file)
    if req_rel and not by_path[req_rel] then
      by_path[req_rel] = { path = req_rel, status = "C" }
    end
  end

  local files = {}
  for _, entry in pairs(by_path) do
    table.insert(files, entry)
  end
  table.sort(files, function(a, b)
    return a.path < b.path
  end)

  if #files == 0 then
    return nil, "no uncommitted changes"
  end

  return {
    base_ref = head_sha,
    files = files,
  }, nil
end

---@param ws table
---@param rel_path string
---@param base_ref string
---@param cache? table
---@return { lines: string[], exists: boolean }
function M.load_base_lines(ws, rel_path, base_ref, cache)
  local key = tostring(base_ref or "") .. "\0" .. rel_path
  if cache and cache[key] then
    return cache[key]
  end

  local out = base_ref and util.run_git(ws.root, { "show", base_ref .. ":" .. rel_path }) or nil
  local entry = out ~= nil and { lines = comment_store.lines_from_text(out), exists = true }
    or { lines = { "" }, exists = false }
  if cache then
    cache[key] = entry
  end
  return entry
end

local function create_scratch_diff_buf(name, lines, meta, bind_readonly_keys)
  local existing = vim.fn.bufnr("^" .. vim.fn.escape(name, "\\.*[]^$~") .. "$")
  local buf
  if existing ~= -1 and vim.api.nvim_buf_is_valid(existing) then
    -- Reuse in-place so deleting an existing buffer never closes a winfixbuf window showing it.
    buf = existing
    vim.bo[buf].modifiable = true
  else
    buf = vim.api.nvim_create_buf(false, true)
    pcall(vim.api.nvim_buf_set_name, buf, name)
  end
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].buflisted = false

  local ok_ft, ft = pcall(vim.filetype.match, { filename = meta.file })
  if ok_ft and type(ft) == "string" and ft ~= "" then
    vim.bo[buf].filetype = ft
  end

  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false

  vim.b[buf].pide_ws_id = meta.ws_id
  vim.b[buf].pide_diff_file = meta.file
  vim.b[buf].pide_diff_side = meta.side
  vim.b[buf].pide_diff_base_ref = meta.base_ref
  vim.b[buf].pide_diff_source = "diff"

  if type(bind_readonly_keys) == "function" then
    bind_readonly_keys(buf)
  end
  comment_anchors.refresh_buffer(buf)
  return buf
end

---@param st table
---@param ws table
---@param entry PideReviewFileEntry
---@param base_ref string
---@param bind_readonly_keys? fun(buf: integer)
---@return integer
function M.create_base_buf(st, ws, entry, base_ref, bind_readonly_keys)
  local data = M.load_base_lines(ws, entry.path, base_ref, st.base_cache)
  local name = string.format("pide://diff/base/%d/%s", st.tab, entry.path)
  local buf = create_scratch_diff_buf(name, data.lines, {
    ws_id = ws.id,
    file = entry.path,
    side = "base",
    base_ref = base_ref,
  }, bind_readonly_keys)
  st.scratch_bufs[buf] = true
  return buf
end

---@param st table
---@param ws table
---@param entry PideReviewFileEntry
---@param base_ref string
---@param bind_readonly_keys? fun(buf: integer)
---@return integer buf, boolean is_scratch
function M.acquire_modified_buf(st, ws, entry, base_ref, bind_readonly_keys)
  local abs_path = ws.root .. "/" .. entry.path
  local existing = find_loaded_file_buf(abs_path)
  local buf = existing

  if not buf then
    local stat = vim.uv.fs_stat(abs_path)
    if stat and stat.type == "file" then
      buf = vim.fn.bufadd(abs_path)
      -- Tag before bufload so BufEnter fired during load keeps the active Review diff tab.
      st.tagged_mod_bufs[buf] = true
      vim.b[buf].pide_diff_side = "modified"
      vim.b[buf].pide_diff_source = "diff"
      vim.b[buf].pide_diff_base_ref = base_ref
      vim.fn.bufload(buf)
    else
      local name = string.format("pide://diff/deleted/%d/%s", st.tab, entry.path)
      local deleted_buf = create_scratch_diff_buf(name, { "" }, {
        ws_id = ws.id,
        file = entry.path,
        side = "modified",
        base_ref = base_ref,
      }, bind_readonly_keys)
      st.scratch_bufs[deleted_buf] = true
      return deleted_buf, true
    end
  end

  -- Tag the live workspace buffer without reloading or disturbing [+] unsaved edits.
  st.tagged_mod_bufs[buf] = true
  vim.b[buf].pide_diff_side = "modified"
  vim.b[buf].pide_diff_source = "diff"
  vim.b[buf].pide_diff_base_ref = base_ref
  comment_anchors.refresh_buffer(buf)
  return buf, false
end

---@param st table
function M.untag_modified_bufs(st)
  for buf in pairs(st.tagged_mod_bufs or {}) do
    if vim.api.nvim_buf_is_valid(buf) then
      vim.b[buf].pide_diff_side = nil
      vim.b[buf].pide_diff_source = nil
      vim.b[buf].pide_diff_base_ref = nil
      comment_anchors.refresh_buffer(buf)
    end
  end
  st.tagged_mod_bufs = {}
end

local function click_seg(fn, text)
  return string.format("%%0@v:lua.require'pide.review'.%s@%s%%X", fn, text)
end

---@class PideReviewWinbarOpts
---@field mode "wide"|"narrow"
---@field side "base"|"modified"
---@field file string
---@field idx integer
---@field total integer
---@field base_ref string
---@field width? integer

---@param opts PideReviewWinbarOpts
---@return string
function M.format_winbar(opts)
  local short_sha = tostring(opts.base_ref or ""):sub(1, 7)
  local side_label = opts.side == "base" and string.format("Base (%s)", short_sha) or "Modified"
  local idx_tag = string.format("[%d/%d]", opts.idx, opts.total)
  local nav_right = click_seg("_prev_file", " < ")
    .. click_seg("_next_file", " > ")
    .. click_seg("_close", " × ")

  local max_name = math.max(10, (opts.width or 80) - (opts.mode == "narrow" and 44 or 42))
  local display_file = util.escape_statusline(util.truncate_display_width(opts.file, max_name))

  if opts.mode == "narrow" then
    local toggle_seg = click_seg("_toggle_side", " Base ⇄ Modified ")
    return string.format(
      " %s %s · %s · %s%%=%s",
      idx_tag,
      display_file,
      util.escape_statusline(side_label),
      toggle_seg,
      nav_right
    )
  end

  local hint = opts.side == "base" and " · ]f/[f · q exit" or ""
  return string.format(
    " %s %s · %s%s%%=%s",
    idx_tag,
    display_file,
    util.escape_statusline(side_label),
    hint,
    nav_right
  )
end

local function set_win_buf_safely(win, buf)
  if vim.wo[win].winfixbuf then
    vim.wo[win].winfixbuf = false
  end
  vim.api.nvim_win_set_buf(win, buf)
end

local function disable_diff_in_win(win, tab)
  if is_valid_win_in_tab(win, tab) then
    vim.api.nvim_win_call(win, function()
      pcall(vim.cmd, "diffoff")
    end)
  end
end

local function jump_win_line(win, buf, line)
  if not line or not vim.api.nvim_win_is_valid(win) or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local max_line = math.max(1, vim.api.nvim_buf_line_count(buf))
  local target = math.max(1, math.min(math.floor(line), max_line))
  pcall(vim.api.nvim_win_set_cursor, win, { target, 0 })
end

---@class PideReviewApplyOpts
---@field focus_side? "base"|"modified"
---@field line? integer
---@field bind_readonly_keys? fun(buf: integer)
---@field preserve_panel_focus? boolean

---@param st table
---@param ws table
---@param opts? PideReviewApplyOpts
---@return { win: integer, buf: integer }|nil
function M.apply_layout(st, ws, opts)
  opts = opts or {}
  local tab = st.tab
  local entry = st.files[st.file_idx]
  if not entry then
    return nil
  end

  local prev_win = vim.api.nvim_get_current_win()
  local keep_panel_focus = opts.preserve_panel_focus == true
    and is_valid_win_in_tab(prev_win, tab)
    and vim.w[prev_win].pide_panel == true

  -- Enforce strict max-3-column budget (`Base | Modified | Comment Dock`) by closing Left Nav.
  if nav.current_nav() then
    nav.close_nav(tab)
  end

  local base_ref = st.file_base_refs[entry.path] or st.base_ref
  local narrow = M.is_narrow(tab)
  local primary_win = st.primary_win
  if not is_valid_win_in_tab(primary_win, tab) then
    return nil
  end

  st.in_sync = true
  local ok, result = pcall(function()
    if narrow then
      disable_diff_in_win(st.base_win, tab)
      disable_diff_in_win(st.mod_win, tab)

      if
        st.base_win
        and st.base_win ~= primary_win
        and is_valid_win_in_tab(st.base_win, tab)
        and #vim.api.nvim_tabpage_list_wins(tab) > 1
      then
        pcall(vim.api.nvim_win_close, st.base_win, true)
      end

      st.layout = "narrow"
      local side = opts.focus_side or st.narrow_side or "modified"
      st.narrow_side = side

      local target_buf, is_scratch
      if side == "base" then
        target_buf = M.create_base_buf(st, ws, entry, base_ref, opts.bind_readonly_keys)
        is_scratch = true
        st.base_buf = target_buf
        st.mod_buf = nil
        st.base_win = primary_win
        st.mod_win = nil
      else
        target_buf, is_scratch =
          M.acquire_modified_buf(st, ws, entry, base_ref, opts.bind_readonly_keys)
        st.mod_buf = target_buf
        st.base_buf = nil
        st.mod_win = primary_win
        st.base_win = nil
      end

      set_win_buf_safely(primary_win, target_buf)
      vim.wo[primary_win].winfixbuf = is_scratch
      vim.wo[primary_win].number = true
      vim.wo[primary_win].winbar = M.format_winbar({
        mode = "narrow",
        side = side,
        file = entry.path,
        idx = st.file_idx,
        total = #st.files,
        base_ref = base_ref,
        width = vim.api.nvim_win_get_width(primary_win),
      })
      comment_anchors.refresh_buffer(target_buf)

      if opts.line then
        jump_win_line(primary_win, target_buf, opts.line)
      end
      if not keep_panel_focus then
        vim.api.nvim_set_current_win(primary_win)
      elseif is_valid_win_in_tab(prev_win, tab) then
        vim.api.nvim_set_current_win(prev_win)
      end
      return { win = primary_win, buf = target_buf }
    end

    -- Wide (`effective_code_width >= 78`): side-by-side `Base | Modified` + optional Comment Dock.
    st.layout = "wide"
    disable_diff_in_win(st.base_win, tab)
    disable_diff_in_win(st.mod_win, tab)
    vim.o.diffopt = M.ensure_diffopt(vim.o.diffopt)

    local mod_buf, mod_is_scratch =
      M.acquire_modified_buf(st, ws, entry, base_ref, opts.bind_readonly_keys)
    local base_buf = M.create_base_buf(st, ws, entry, base_ref, opts.bind_readonly_keys)
    st.mod_buf = mod_buf
    st.base_buf = base_buf
    st.mod_win = primary_win

    set_win_buf_safely(primary_win, mod_buf)
    vim.wo[primary_win].winfixbuf = mod_is_scratch
    vim.wo[primary_win].number = true

    if
      not st.base_win
      or st.base_win == primary_win
      or not is_valid_win_in_tab(st.base_win, tab)
    then
      vim.api.nvim_set_current_win(primary_win)
      vim.cmd("leftabove vsplit")
      st.base_win = vim.api.nvim_get_current_win()
    end

    set_win_buf_safely(st.base_win, base_buf)
    vim.wo[st.base_win].winfixbuf = true
    vim.wo[st.base_win].winfixwidth = false
    vim.wo[st.base_win].winfixheight = false
    vim.wo[st.base_win].number = true

    vim.api.nvim_win_call(st.base_win, function()
      vim.cmd("diffthis")
    end)
    vim.api.nvim_win_call(st.mod_win, function()
      vim.cmd("diffthis")
    end)
    pcall(vim.cmd, "diffupdate")

    vim.wo[st.base_win].winbar = M.format_winbar({
      mode = "wide",
      side = "base",
      file = entry.path,
      idx = st.file_idx,
      total = #st.files,
      base_ref = base_ref,
      width = vim.api.nvim_win_get_width(st.base_win),
    })
    vim.wo[st.mod_win].winbar = M.format_winbar({
      mode = "wide",
      side = "modified",
      file = entry.path,
      idx = st.file_idx,
      total = #st.files,
      base_ref = base_ref,
      width = vim.api.nvim_win_get_width(st.mod_win),
    })

    comment_anchors.refresh_buffer(base_buf)
    comment_anchors.refresh_buffer(mod_buf)

    local target_side = opts.focus_side or st.narrow_side or "modified"
    st.narrow_side = target_side
    local target_win = target_side == "base" and st.base_win or st.mod_win
    local target_buf = target_side == "base" and base_buf or mod_buf
    if opts.line then
      jump_win_line(target_win, target_buf, opts.line)
    end
    if not keep_panel_focus then
      vim.api.nvim_set_current_win(target_win)
    elseif is_valid_win_in_tab(prev_win, tab) then
      vim.api.nvim_set_current_win(prev_win)
    end
    return { win = target_win, buf = target_buf }
  end)
  st.in_sync = false

  if not ok then
    error(result)
  end
  return result
end

---@param st table
function M.teardown(st)
  local tab = st.tab
  st.in_sync = true
  pcall(function()
    disable_diff_in_win(st.base_win, tab)
    disable_diff_in_win(st.mod_win, tab)

    if
      st.base_win
      and st.base_win ~= st.primary_win
      and is_valid_win_in_tab(st.base_win, tab)
      and #vim.api.nvim_tabpage_list_wins(tab) > 1
    then
      pcall(vim.api.nvim_win_close, st.base_win, true)
    end
    if is_valid_win_in_tab(st.primary_win, tab) then
      vim.wo[st.primary_win].winfixbuf = false
      -- Swap primary_win off any review scratch buffer before deleting scratch_bufs so
      -- nvim_buf_delete never closes primary_win while a side dock is open.
      local cur_buf = vim.api.nvim_win_get_buf(st.primary_win)
      if
        st.scratch_bufs
        and st.scratch_bufs[cur_buf]
        and st.frame
        and st.frame.buf
        and vim.api.nvim_buf_is_valid(st.frame.buf)
      then
        pcall(vim.api.nvim_win_set_buf, st.primary_win, st.frame.buf)
      end
    end

    M.untag_modified_bufs(st)

    for buf in pairs(st.scratch_bufs or {}) do
      if vim.api.nvim_buf_is_valid(buf) then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
    st.scratch_bufs = {}
    st.base_win = nil
    st.mod_win = nil
    st.base_buf = nil
    st.mod_buf = nil
  end)
  st.in_sync = false
end

return M
