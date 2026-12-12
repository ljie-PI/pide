--- Git review scope resolution, ref-to-ref diff discovery, and read-only git blob buffers.
local comments = require("pide.comments")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local EMPTY_TREE_SHA = workspace.EMPTY_TREE_SHA
M.EMPTY_TREE_SHA = EMPTY_TREE_SHA

local VALID_KINDS = {
  uncommitted = true,
  branch = true,
  commit = true,
  merge_base = true,
  refs = true,
}

---@class PideReviewScopeSpec
---@field kind? "uncommitted"|"branch"|"commit"|"merge_base"|"refs"
---@field base_ref? string
---@field head_ref? string
---@field commit? string
---@field branch? string

---@class PideResolvedReviewScope
---@field kind "uncommitted"|"branch"|"commit"|"merge_base"|"refs"
---@field base_ref string
---@field head_ref string|nil
---@field label string
---@field pinned_base? boolean
---@field resolved? boolean

---@class PideReviewBlobContext
---@field workspace_id string|nil
---@field file string
---@field side "base"|"modified"
---@field base_ref string|nil
---@field target_ref string|nil
---@field head_ref string|nil

---@class PideOpenBlobOpts
---@field tab? integer
---@field ws_id? string
---@field base_ref? string|nil
---@field target_ref? string|nil
---@field head_ref? string|nil
---@field name? string
---@field blob_data? { lines: string[], exists: boolean }
---@field bind_readonly_keys? fun(buf: integer)

local function short_sha(ref)
  return tostring(ref or ""):sub(1, 7)
end

local function resolve_commit_sha(root, ref)
  if type(ref) ~= "string" or vim.trim(ref) == "" then
    return nil, "empty git ref"
  end
  local out, err = util.run_git(root, { "rev-parse", "--verify", vim.trim(ref) .. "^{commit}" })
  if not out then
    return nil, err or ("failed to resolve commit ref: " .. tostring(ref))
  end
  local sha = vim.trim(out)
  if sha == "" or sha == "HEAD" then
    return nil, "failed to resolve commit ref: " .. tostring(ref)
  end
  return sha, nil
end

local function resolve_base_object_sha(root, ref)
  if type(ref) ~= "string" or vim.trim(ref) == "" then
    return nil, "empty base_ref"
  end
  local trimmed = vim.trim(ref)
  if trimmed == EMPTY_TREE_SHA then
    local out = util.run_git(root, { "rev-parse", "--verify", EMPTY_TREE_SHA .. "^{tree}" })
    if out and vim.trim(out) == EMPTY_TREE_SHA then
      return EMPTY_TREE_SHA, nil
    end
  end
  return resolve_commit_sha(root, trimmed)
end

local function is_root_commit(root, commit_sha)
  local out = util.run_git(root, { "rev-list", "--parents", "-n", "1", commit_sha })
  if not out then
    return false
  end
  local trimmed = vim.trim(out)
  return trimmed == commit_sha
end

---@param root string
---@return string|nil, string|nil
function M.resolve_default_branch(root)
  for _, candidate in ipairs({ "main", "master" }) do
    local sha = resolve_commit_sha(root, candidate)
    if sha then
      return candidate, sha
    end
  end
  return nil, nil
end

---@param raw string|nil
---@return PideReviewFileEntry[]
function M.parse_name_status_z(raw)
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

---@param spec any
---@return boolean
function M.is_resolved_scope(spec)
  if type(spec) ~= "table" or not VALID_KINDS[spec.kind] then
    return false
  end
  if type(spec.base_ref) ~= "string" or spec.base_ref == "" or spec.base_ref == "HEAD" then
    return false
  end
  if spec.kind == "uncommitted" then
    if spec.head_ref ~= nil then
      return false
    end
  elseif type(spec.head_ref) ~= "string" or spec.head_ref == "" or spec.head_ref == "HEAD" then
    return false
  end
  return spec.resolved == true or (type(spec.label) == "string" and spec.label ~= "")
end

---@param cur_scope PideResolvedReviewScope|nil
---@param cur_base_ref string|nil
---@param cur_head_ref string|nil
---@param next_scope PideResolvedReviewScope|nil
---@return boolean
function M.scopes_differ(cur_scope, cur_base_ref, cur_head_ref, next_scope)
  if next_scope == nil then
    return false
  end
  if next_scope.head_ref ~= cur_head_ref or next_scope.base_ref ~= cur_base_ref then
    return true
  end
  if cur_scope ~= nil then
    if next_scope.kind ~= cur_scope.kind then
      return true
    end
    if next_scope.pinned_base ~= cur_scope.pinned_base then
      return true
    end
  end
  return false
end

---@param scope PideResolvedReviewScope|nil
---@param head_ref string|nil
---@return boolean
function M.should_follow_head(scope, head_ref)
  return head_ref == nil and not (scope and scope.pinned_base == true)
end

---@param root string
---@param spec? PideReviewScopeSpec|PideResolvedReviewScope|string
---@return PideResolvedReviewScope|nil, string|nil
function M.resolve_scope(root, spec)
  if type(root) ~= "string" or root == "" then
    return nil, "invalid workspace root"
  end
  if M.is_resolved_scope(spec) then
    local copy = vim.deepcopy(spec)
    copy.resolved = true
    return copy, nil
  end
  if spec == nil then
    spec = { kind = "uncommitted" }
  elseif type(spec) == "string" then
    spec = { kind = spec }
  elseif type(spec) ~= "table" then
    return nil, "invalid review scope"
  end

  local kind = spec.kind or "uncommitted"
  if not VALID_KINDS[kind] then
    return nil, "invalid review scope kind: " .. tostring(kind)
  end

  if kind == "uncommitted" then
    local requested_base = util.non_empty(spec.base_ref)
    local base_sha, base_err = resolve_commit_sha(root, requested_base or "HEAD")
    if not base_sha then
      return nil, base_err or "failed to resolve HEAD commit"
    end
    local pinned_base = requested_base ~= nil
    local label = pinned_base and string.format("uncommitted (%s..worktree)", short_sha(base_sha))
      or "uncommitted"
    return {
      kind = "uncommitted",
      base_ref = base_sha,
      head_ref = nil,
      label = label,
      pinned_base = pinned_base,
      resolved = true,
    },
      nil
  end

  if kind == "branch" then
    local head_sha, head_err = resolve_commit_sha(root, util.non_empty(spec.head_ref) or "HEAD")
    if not head_sha then
      return nil, head_err
    end

    local branch_ref = util.non_empty(spec.branch) or util.non_empty(spec.base_ref)
    local target_sha, target_err
    if branch_ref then
      target_sha, target_err = resolve_commit_sha(root, branch_ref)
      if not target_sha then
        return nil, target_err
      end
    else
      branch_ref, target_sha = M.resolve_default_branch(root)
      if not target_sha then
        return nil, "branch scope requires branch or base_ref"
      end
    end

    local mb_out = util.run_git(root, { "merge-base", target_sha, head_sha })
    local base_sha = util.non_empty(mb_out and vim.trim(mb_out) or nil) or target_sha
    return {
      kind = "branch",
      base_ref = base_sha,
      head_ref = head_sha,
      label = string.format(
        "branch %s (%s..%s)",
        branch_ref,
        short_sha(base_sha),
        short_sha(head_sha)
      ),
      resolved = true,
    },
      nil
  end

  if kind == "commit" then
    local commit_ref = spec.commit ~= nil and spec.commit or spec.head_ref
    if commit_ref == nil then
      commit_ref = "HEAD"
    end
    local head_sha, head_err = resolve_commit_sha(root, commit_ref)
    if not head_sha then
      return nil, head_err
    end

    local parent_sha = resolve_commit_sha(root, head_sha .. "^1")
    if not parent_sha then
      if is_root_commit(root, head_sha) then
        parent_sha = EMPTY_TREE_SHA
      else
        return nil, "failed to resolve parent commit for " .. head_sha
      end
    end

    return {
      kind = "commit",
      base_ref = parent_sha,
      head_ref = head_sha,
      label = string.format("commit %s", short_sha(head_sha)),
      resolved = true,
    },
      nil
  end

  if kind == "merge_base" then
    local base_input = util.non_empty(spec.base_ref) or util.non_empty(spec.branch)
    if not base_input then
      return nil, "merge_base scope requires base_ref"
    end
    local base_target_sha, base_err = resolve_commit_sha(root, base_input)
    if not base_target_sha then
      return nil, base_err
    end
    local head_sha, head_err = resolve_commit_sha(root, util.non_empty(spec.head_ref) or "HEAD")
    if not head_sha then
      return nil, head_err
    end
    local mb_out, mb_err = util.run_git(root, { "merge-base", base_target_sha, head_sha })
    local mb_sha = util.non_empty(mb_out and vim.trim(mb_out) or nil)
    if not mb_sha then
      return nil, mb_err or "failed to resolve merge-base"
    end
    return {
      kind = "merge_base",
      base_ref = mb_sha,
      head_ref = head_sha,
      label = string.format("merge-base %s..%s", short_sha(mb_sha), short_sha(head_sha)),
      resolved = true,
    },
      nil
  end

  local base_input = util.non_empty(spec.base_ref)
  local head_input = util.non_empty(spec.head_ref)
  if not base_input or not head_input then
    return nil, "refs scope requires both base_ref and head_ref"
  end
  local base_sha, base_err = resolve_base_object_sha(root, base_input)
  if not base_sha then
    return nil, base_err
  end
  local head_sha, head_err = resolve_commit_sha(root, head_input)
  if not head_sha then
    return nil, head_err
  end
  return {
    kind = "refs",
    base_ref = base_sha,
    head_ref = head_sha,
    label = string.format("%s..%s", short_sha(base_sha), short_sha(head_sha)),
    resolved = true,
  },
    nil
end

---@param root string
---@param base_ref string
---@param head_ref string
---@param opts? { file?: string }
---@return PideReviewFileEntry[]|nil, string|nil
function M.discover_ref_changes(root, base_ref, head_ref, opts)
  opts = opts or {}
  if type(root) ~= "string" or root == "" then
    return nil, "invalid workspace root"
  end
  if
    type(base_ref) ~= "string"
    or base_ref == ""
    or type(head_ref) ~= "string"
    or head_ref == ""
  then
    return nil, "base_ref and head_ref are required"
  end

  local diff_out, diff_err =
    util.run_git(root, { "diff", "--name-status", "--no-renames", "-z", base_ref, head_ref })
  if diff_out == nil then
    return nil, diff_err or "git diff failed"
  end

  local by_path = {}
  for _, item in ipairs(M.parse_name_status_z(diff_out)) do
    by_path[item.path] = { path = item.path, status = item.status }
  end

  if type(opts.file) == "string" and opts.file ~= "" then
    local req_rel = workspace.relative_path(root, opts.file) or opts.file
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
  return files, nil
end

---@param root string
---@param ref string|nil
---@param rel_path string
---@return { lines: string[], exists: boolean }
function M.load_blob_lines(root, ref, rel_path)
  local valid_ref = type(ref) == "string" and ref ~= "" and ref ~= "HEAD"
  local valid_path = type(rel_path) == "string" and rel_path ~= ""
  local out = (valid_ref and valid_path) and util.run_git(root, { "show", ref .. ":" .. rel_path })
    or nil
  if out ~= nil then
    return { lines = workspace.lines_from_text(out), exists = true }
  end
  return { lines = { "" }, exists = false }
end

---@param cache table<string, { lines: string[], exists: boolean }>
---@param root string
---@param ref string|nil
---@param rel_path string
---@param allow_empty_ref? boolean
---@return { lines: string[], exists: boolean }|nil
function M.get_cached_blob_lines(cache, root, ref, rel_path, allow_empty_ref)
  if not allow_empty_ref and (type(ref) ~= "string" or ref == "") then
    return nil
  end
  local key = tostring(ref or "") .. "\0" .. rel_path
  local cached = cache[key]
  if cached then
    return cached
  end
  local loaded = M.load_blob_lines(root, ref, rel_path)
  cache[key] = loaded
  return loaded
end

---@class PideReviewBlobBufResult
---@field buf integer
---@field is_scratch boolean
---@field blob_data { lines: string[], exists: boolean }
---@field context PideReviewBlobContext

---@param root string
---@param ref string|nil
---@param rel_path string
---@param side "base"|"modified"
---@param opts? PideOpenBlobOpts
---@return PideReviewBlobBufResult
function M.open_blob_buf(root, ref, rel_path, side, opts)
  opts = opts or {}
  local norm_side = side == "base" and "base" or "modified"
  local ws = (opts.ws_id and workspace.get(opts.ws_id)) or workspace.find_workspace_for_path(root)
  local ws_id = opts.ws_id or (ws and ws.id) or nil
  local data = opts.blob_data or M.load_blob_lines(root, ref, rel_path)

  local base_ref = opts.base_ref or (norm_side == "base" and ref or nil)
  local head_ref = opts.head_ref or (norm_side == "modified" and ref or nil)
  local target_ref = opts.target_ref
  if target_ref == nil and norm_side == "modified" then
    target_ref = ref
  end

  local tab = opts.tab or vim.api.nvim_get_current_tabpage()
  local name = opts.name
    or string.format("pide://diff/%s/%d/%s/%s", norm_side, tab, short_sha(ref), rel_path)

  local existing = vim.fn.bufnr("^" .. vim.fn.escape(name, "\\.*[]^$~") .. "$")
  local reused = existing ~= -1 and vim.api.nvim_buf_is_valid(existing)
  local buf = ui.create_scratch_buf({ name = name, reuse = true, bufhidden = "wipe" })
  if reused then
    vim.bo[buf].modifiable = true
    vim.bo[buf].readonly = false
  end

  local ok_ft, ft = pcall(vim.filetype.match, { filename = rel_path })
  if ok_ft and type(ft) == "string" and ft ~= "" then
    vim.bo[buf].filetype = ft
  end

  util.write_readonly_lines(buf, data.lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].readonly = true
  vim.bo[buf].bufhidden = "wipe"

  local ctx = {
    workspace_id = ws_id,
    file = rel_path,
    side = norm_side,
    base_ref = base_ref,
    target_ref = target_ref,
    head_ref = head_ref,
  }
  vim.b[buf].pide_ws_id = ws_id
  vim.b[buf].pide_diff_file = rel_path
  vim.b[buf].pide_diff_side = norm_side
  vim.b[buf].pide_diff_base_ref = base_ref
  vim.b[buf].pide_diff_target_ref = target_ref
  vim.b[buf].pide_diff_head_ref = head_ref
  vim.b[buf].pide_diff_source = "diff"

  if type(opts.bind_readonly_keys) == "function" then
    opts.bind_readonly_keys(buf)
  end
  comments.refresh_anchors(buf)
  return { buf = buf, is_scratch = true, blob_data = data, context = ctx }
end

return M
