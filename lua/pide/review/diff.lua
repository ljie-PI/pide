--- Git diff discovery, Base/Modified buffer lifecycle, and narrow diff extmarks.
local comments = require("pide.comments")
local review_refs = require("pide.review.refs")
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

---@class PideReviewDiscoverResult
---@field base_ref string
---@field head_ref string|nil
---@field scope PideResolvedReviewScope
---@field files PideReviewFileEntry[]

---@class PideReviewDiscoverOpts
---@field file? string
---@field base_ref? string
---@field head_ref? string
---@field scope? PideReviewScopeSpec|PideResolvedReviewScope

---@param ws table
---@param opts? PideReviewDiscoverOpts
---@return PideReviewDiscoverResult|nil, string|nil
function M.discover_changes(ws, opts)
  opts = opts or {}
  if not ws or type(ws.root) ~= "string" then
    return nil, "no active workspace"
  end

  local scope_spec = opts.scope
  if not scope_spec then
    if type(opts.head_ref) == "string" and opts.head_ref ~= "" then
      scope_spec = {
        kind = opts.base_ref and "refs" or "commit",
        base_ref = opts.base_ref,
        head_ref = opts.head_ref,
        commit = opts.head_ref,
      }
    else
      scope_spec = { kind = "uncommitted", base_ref = opts.base_ref }
    end
  end

  local scope, scope_err
  if review_refs.is_resolved_scope(scope_spec) then
    scope = vim.deepcopy(scope_spec)
  else
    scope, scope_err = review_refs.resolve_scope(ws.root, scope_spec)
  end
  if not scope then
    return nil, scope_err or "failed to resolve review scope"
  end

  if scope.head_ref ~= nil then
    local files, ref_err = review_refs.discover_ref_changes(
      ws.root,
      scope.base_ref,
      scope.head_ref,
      { file = opts.file }
    )
    if not files then
      return nil, ref_err
    end
    if #files == 0 then
      return nil, "no changes in review scope"
    end
    return {
      base_ref = scope.base_ref,
      head_ref = scope.head_ref,
      scope = scope,
      files = files,
    },
      nil
  end

  local head_sha = scope.base_ref
  local by_path = {}
  -- Always pass resolved commit SHA rather than literal "HEAD".
  local diff_out =
    util.run_git(ws.root, { "diff", "--name-status", "--no-renames", "-z", head_sha })
  for _, item in ipairs(review_refs.parse_name_status_z(diff_out)) do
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
    head_ref = nil,
    scope = scope,
    files = files,
  },
    nil
end

---@class PideReviewBufOpts
---@field tab integer
---@field ws table
---@field path string
---@field base_ref string
---@field head_ref? string|nil
---@field base_data? { lines: string[], exists: boolean }
---@field head_data? { lines: string[], exists: boolean }
---@field bind_readonly_keys? fun(buf: integer)

---@param opts PideReviewBufOpts
---@return { buf: integer, is_scratch: boolean, base_data: { lines: string[], exists: boolean } }
function M.open_base_buf(opts)
  local name = string.format("pide://diff/base/%d/%s", opts.tab, opts.path)
  local opened = review_refs.open_blob_buf(opts.ws.root, opts.base_ref, opts.path, "base", {
    tab = opts.tab,
    ws_id = opts.ws.id,
    base_ref = opts.base_ref,
    head_ref = opts.head_ref,
    name = name,
    blob_data = opts.base_data,
    bind_readonly_keys = opts.bind_readonly_keys,
  })
  return { buf = opened.buf, is_scratch = true, base_data = opened.blob_data }
end

---@param opts PideReviewBufOpts
---@return { buf: integer, is_scratch: boolean, head_data?: { lines: string[], exists: boolean } }
function M.open_modified_buf(opts)
  if type(opts.head_ref) == "string" and opts.head_ref ~= "" then
    local opened = review_refs.open_blob_buf(opts.ws.root, opts.head_ref, opts.path, "modified", {
      tab = opts.tab,
      ws_id = opts.ws.id,
      base_ref = opts.base_ref,
      target_ref = opts.head_ref,
      head_ref = opts.head_ref,
      blob_data = opts.head_data,
      bind_readonly_keys = opts.bind_readonly_keys,
    })
    return { buf = opened.buf, is_scratch = true, head_data = opened.blob_data }
  end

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
      local deleted = review_refs.open_blob_buf(opts.ws.root, nil, opts.path, "modified", {
        tab = opts.tab,
        ws_id = opts.ws.id,
        base_ref = opts.base_ref,
        name = name,
        blob_data = { lines = { "" }, exists = false },
        bind_readonly_keys = opts.bind_readonly_keys,
      })
      return { buf = deleted.buf, is_scratch = true }
    end
  end

  -- Tag the live workspace buffer without reloading or disturbing [+] unsaved edits.
  vim.b[buf].pide_diff_side = "modified"
  vim.b[buf].pide_diff_source = "diff"
  vim.b[buf].pide_diff_base_ref = opts.base_ref
  comments.refresh_anchors(buf)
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
      vim.b[buf].pide_diff_target_ref = nil
      vim.b[buf].pide_diff_head_ref = nil
      pcall(vim.api.nvim_buf_clear_namespace, buf, DIFF_NS, 0, -1)
      comments.refresh_anchors(buf)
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
---@field head_data? { lines: string[], exists: boolean }|nil

---@param opts PideNarrowMarkersOpts
---@return boolean marked
function M.render_narrow_diff_markers(opts)
  if not opts or not opts.buf or not vim.api.nvim_buf_is_valid(opts.buf) then
    return false
  end
  local base_lines = (opts.base_data and opts.base_data.exists) and opts.base_data.lines or {}
  local mod_lines
  if opts.head_data ~= nil then
    mod_lines = opts.head_data.exists and opts.head_data.lines or {}
  elseif opts.side == "modified" then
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
