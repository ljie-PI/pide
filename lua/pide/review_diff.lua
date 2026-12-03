--- Git uncommitted diff discovery, Base/Modified buffer lifecycle, and narrow diff extmarks.
local comment_anchors = require("pide.comment_anchors")
local comment_store = require("pide.comment_store")
local util = require("pide.util")

local M = {}

local DIFF_NS = vim.api.nvim_create_namespace("pide_review_diff")
M.DIFF_NS = DIFF_NS

---@class PideReviewFileEntry
---@field path string
---@field status string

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
  -- Always pass resolved commit SHA rather than literal "HEAD" (ADR-0003).
  local diff_out =
    util.run_git(ws.root, { "diff", "--name-status", "--no-renames", "-z", head_sha })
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

  local valid_ref = type(base_ref) == "string" and base_ref ~= "" and base_ref ~= "HEAD"
  local out = valid_ref and util.run_git(ws.root, { "show", base_ref .. ":" .. rel_path }) or nil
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

---@param st PideReviewState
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

---@param st PideReviewState
---@param ws table
---@param entry PideReviewFileEntry
---@param base_ref string
---@param bind_readonly_keys? fun(buf: integer)
---@return integer buf, boolean is_scratch
function M.acquire_modified_buf(st, ws, entry, base_ref, bind_readonly_keys)
  local abs_path = ws.root .. "/" .. entry.path
  local buf = comment_store.find_loaded_file_buf(abs_path)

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

---@param st PideReviewState
function M.clear_narrow_diff_markers(st)
  for buf in pairs(st.diff_marked_bufs or {}) do
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_clear_namespace, buf, DIFF_NS, 0, -1)
    end
  end
  st.diff_marked_bufs = {}
end

---@param st PideReviewState
function M.untag_modified_bufs(st)
  for buf in pairs(st.tagged_mod_bufs or {}) do
    if vim.api.nvim_buf_is_valid(buf) then
      vim.b[buf].pide_diff_side = nil
      vim.b[buf].pide_diff_source = nil
      vim.b[buf].pide_diff_base_ref = nil
      pcall(vim.api.nvim_buf_clear_namespace, buf, DIFF_NS, 0, -1)
      comment_anchors.refresh_buffer(buf)
    end
  end
  st.tagged_mod_bufs = {}
end

local function mark_diff_line(buf, row, line_count, sign_text, hl_group)
  local clamped = math.max(1, math.min(row, line_count))
  vim.api.nvim_buf_set_extmark(buf, DIFF_NS, clamped - 1, 0, {
    sign_text = sign_text,
    sign_hl_group = hl_group,
    line_hl_group = hl_group,
    priority = 20,
  })
end

local function read_narrow_side_lines(st, ws, entry, base_ref, target_buf)
  local base_data = M.load_base_lines(ws, entry.path, base_ref, st.base_cache)
  local base_lines = base_data.exists and base_data.lines or {}
  local mod_lines
  if st.narrow_side == "modified" then
    if st.scratch_bufs and st.scratch_bufs[target_buf] then
      mod_lines = {}
    else
      mod_lines = vim.api.nvim_buf_get_lines(target_buf, 0, -1, false)
    end
  else
    mod_lines = comment_store.read_current_lines(ws, entry.path) or {}
  end
  return base_lines, mod_lines
end

---@param st PideReviewState
---@param ws table
function M.render_narrow_diff_markers(st, ws)
  M.clear_narrow_diff_markers(st)
  if st.layout ~= "narrow" then
    return
  end
  local entry = st.files[st.file_idx]
  if not entry then
    return
  end
  local target_buf = st.narrow_side == "base" and st.base_buf or st.mod_buf
  if not target_buf or not vim.api.nvim_buf_is_valid(target_buf) then
    return
  end

  local base_ref = st.file_base_refs[entry.path] or st.base_ref
  local base_lines, mod_lines = read_narrow_side_lines(st, ws, entry, base_ref, target_buf)
  local base_text = comment_store.build_basis(base_lines)
  local mod_text = comment_store.build_basis(mod_lines)
  if base_text == mod_text then
    return
  end

  local hunks = vim.text.diff(base_text, mod_text, { result_type = "indices" })
  if type(hunks) ~= "table" or #hunks == 0 then
    return
  end

  st.diff_marked_bufs = st.diff_marked_bufs or {}
  st.diff_marked_bufs[target_buf] = true
  local line_count = math.max(1, vim.api.nvim_buf_line_count(target_buf))

  for _, hunk in ipairs(hunks) do
    local start_a, count_a, start_b, count_b = hunk[1], hunk[2], hunk[3], hunk[4]
    if st.narrow_side == "modified" then
      if count_a == 0 and count_b > 0 then
        for row = start_b, start_b + count_b - 1 do
          mark_diff_line(target_buf, row, line_count, "+", "DiffAdd")
        end
      elseif count_a > 0 and count_b == 0 then
        mark_diff_line(target_buf, start_b == 0 and 1 or start_b, line_count, "-", "DiffDelete")
      elseif count_a > 0 and count_b > 0 then
        for row = start_b, start_b + count_b - 1 do
          mark_diff_line(target_buf, row, line_count, "~", "DiffChange")
        end
      end
    else
      if count_a > 0 and count_b == 0 then
        for row = start_a, start_a + count_a - 1 do
          mark_diff_line(target_buf, row, line_count, "-", "DiffDelete")
        end
      elseif count_a == 0 and count_b > 0 then
        mark_diff_line(target_buf, start_a == 0 and 1 or start_a, line_count, "+", "DiffAdd")
      elseif count_a > 0 and count_b > 0 then
        for row = start_a, start_a + count_a - 1 do
          mark_diff_line(target_buf, row, line_count, "~", "DiffChange")
        end
      end
    end
  end
end

---@param buf integer
---@return table[]
function M.get_narrow_diff_extmarks(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return {}
  end
  return vim.api.nvim_buf_get_extmarks(buf, DIFF_NS, 0, -1, { details = true })
end

return M
