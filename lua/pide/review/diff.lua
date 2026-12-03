--- Git uncommitted diff discovery, Base/Modified buffer lifecycle, and narrow diff extmarks.
local comment_anchors = require("pide.comment_anchors")
local util = require("pide.util")
local workspace = require("pide.workspace")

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

  local head_sha = workspace.resolve_base_ref(ws.root, opts.base_ref)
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
      local rel = workspace.relative_path(ws.root, vim.api.nvim_buf_get_name(buf))
      if rel and not by_path[rel] then
        by_path[rel] = { path = rel, status = "M" }
      end
    end
  end

  if type(opts.file) == "string" and opts.file ~= "" then
    local req_rel = workspace.relative_path(ws.root, opts.file)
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
---@return { lines: string[], exists: boolean }
function M.load_base_lines(ws, rel_path, base_ref)
  local valid_ref = type(base_ref) == "string" and base_ref ~= "" and base_ref ~= "HEAD"
  local out = valid_ref and util.run_git(ws.root, { "show", base_ref .. ":" .. rel_path }) or nil
  if out ~= nil then
    return { lines = workspace.lines_from_text(out), exists = true }
  end
  return { lines = { "" }, exists = false }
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

---@class PideReviewBufOpts
---@field tab integer
---@field ws table
---@field path string
---@field base_ref string
---@field base_data? { lines: string[], exists: boolean }
---@field bind_readonly_keys? fun(buf: integer)

---@param opts PideReviewBufOpts
---@return { buf: integer, is_scratch: boolean, base_data: { lines: string[], exists: boolean } }
function M.open_base_buf(opts)
  local data = opts.base_data or M.load_base_lines(opts.ws, opts.path, opts.base_ref)
  local name = string.format("pide://diff/base/%d/%s", opts.tab, opts.path)
  local buf = create_scratch_diff_buf(name, data.lines, {
    ws_id = opts.ws.id,
    file = opts.path,
    side = "base",
    base_ref = opts.base_ref,
  }, opts.bind_readonly_keys)
  return { buf = buf, is_scratch = true, base_data = data }
end

---@param opts PideReviewBufOpts
---@return { buf: integer, is_scratch: boolean }
function M.open_modified_buf(opts)
  local abs_path = opts.ws.root .. "/" .. opts.path
  local buf = workspace.find_loaded_file_buf(abs_path)

  if not buf then
    local stat = vim.uv.fs_stat(abs_path)
    if stat and stat.type == "file" then
      buf = vim.fn.bufadd(abs_path)
      -- Tag before bufload so BufEnter fired during load keeps the active Review diff tab.
      vim.b[buf].pide_diff_side = "modified"
      vim.b[buf].pide_diff_source = "diff"
      vim.b[buf].pide_diff_base_ref = opts.base_ref
      vim.fn.bufload(buf)
    else
      local name = string.format("pide://diff/deleted/%d/%s", opts.tab, opts.path)
      local deleted_buf = create_scratch_diff_buf(name, { "" }, {
        ws_id = opts.ws.id,
        file = opts.path,
        side = "modified",
        base_ref = opts.base_ref,
      }, opts.bind_readonly_keys)
      return { buf = deleted_buf, is_scratch = true }
    end
  end

  -- Tag the live workspace buffer without reloading or disturbing [+] unsaved edits.
  vim.b[buf].pide_diff_side = "modified"
  vim.b[buf].pide_diff_source = "diff"
  vim.b[buf].pide_diff_base_ref = opts.base_ref
  comment_anchors.refresh_buffer(buf)
  return { buf = buf, is_scratch = false }
end

---@param bufs integer[]
function M.clear_narrow_diff_markers(bufs)
  for _, buf in ipairs(bufs or {}) do
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_clear_namespace, buf, DIFF_NS, 0, -1)
    end
  end
end

---@param bufs integer[]
function M.untag_modified_bufs(bufs)
  for _, buf in ipairs(bufs or {}) do
    if vim.api.nvim_buf_is_valid(buf) then
      vim.b[buf].pide_diff_side = nil
      vim.b[buf].pide_diff_source = nil
      vim.b[buf].pide_diff_base_ref = nil
      pcall(vim.api.nvim_buf_clear_namespace, buf, DIFF_NS, 0, -1)
      comment_anchors.refresh_buffer(buf)
    end
  end
end

---@class PideNarrowMarker
---@field row integer
---@field sign string
---@field hl_group string

---@param base_lines string[]
---@param mod_lines string[]
---@param side "base"|"modified"
---@return PideNarrowMarker[]
function M.compute_narrow_markers(base_lines, mod_lines, side)
  local base_text = workspace.build_basis(base_lines)
  local mod_text = workspace.build_basis(mod_lines)
  if base_text == mod_text then
    return {}
  end

  local hunks = vim.text.diff(base_text, mod_text, { result_type = "indices" })
  if type(hunks) ~= "table" or #hunks == 0 then
    return {}
  end

  local markers = {}
  for _, hunk in ipairs(hunks) do
    local start_a, count_a, start_b, count_b = hunk[1], hunk[2], hunk[3], hunk[4]
    if side == "modified" then
      if count_a == 0 and count_b > 0 then
        for row = start_b, start_b + count_b - 1 do
          table.insert(markers, { row = row, sign = "+", hl_group = "DiffAdd" })
        end
      elseif count_a > 0 and count_b == 0 then
        table.insert(markers, {
          row = start_b == 0 and 1 or start_b,
          sign = "-",
          hl_group = "DiffDelete",
        })
      elseif count_a > 0 and count_b > 0 then
        for row = start_b, start_b + count_b - 1 do
          table.insert(markers, { row = row, sign = "~", hl_group = "DiffChange" })
        end
      end
    else
      if count_a > 0 and count_b == 0 then
        for row = start_a, start_a + count_a - 1 do
          table.insert(markers, { row = row, sign = "-", hl_group = "DiffDelete" })
        end
      elseif count_a == 0 and count_b > 0 then
        table.insert(markers, {
          row = start_a == 0 and 1 or start_a,
          sign = "+",
          hl_group = "DiffAdd",
        })
      elseif count_a > 0 and count_b > 0 then
        for row = start_a, start_a + count_a - 1 do
          table.insert(markers, { row = row, sign = "~", hl_group = "DiffChange" })
        end
      end
    end
  end
  return markers
end

---@param buf integer
---@param base_lines string[]
---@param mod_lines string[]
---@param side "base"|"modified"
---@return boolean marked
function M.apply_narrow_diff_markers(buf, base_lines, mod_lines, side)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  pcall(vim.api.nvim_buf_clear_namespace, buf, DIFF_NS, 0, -1)
  local markers = M.compute_narrow_markers(base_lines, mod_lines, side)
  if #markers == 0 then
    return false
  end

  local line_count = math.max(1, vim.api.nvim_buf_line_count(buf))
  for _, m in ipairs(markers) do
    local clamped = math.max(1, math.min(m.row, line_count))
    vim.api.nvim_buf_set_extmark(buf, DIFF_NS, clamped - 1, 0, {
      sign_text = m.sign,
      sign_hl_group = m.hl_group,
      line_hl_group = m.hl_group,
      priority = 20,
    })
  end
  return true
end

---@class PideNarrowMarkersOpts
---@field ws table
---@field path string
---@field side "base"|"modified"
---@field buf integer
---@field is_scratch? boolean
---@field base_data { lines: string[], exists: boolean }

---@param opts PideNarrowMarkersOpts
---@return boolean marked
function M.render_narrow_diff_markers(opts)
  if not opts or not opts.buf or not vim.api.nvim_buf_is_valid(opts.buf) then
    return false
  end
  local base_lines = (opts.base_data and opts.base_data.exists) and opts.base_data.lines or {}
  local mod_lines
  if opts.side == "modified" then
    mod_lines = opts.is_scratch and {} or vim.api.nvim_buf_get_lines(opts.buf, 0, -1, false)
  else
    mod_lines = workspace.read_current_lines(opts.ws, opts.path) or {}
  end
  return M.apply_narrow_diff_markers(opts.buf, base_lines, mod_lines, opts.side)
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
