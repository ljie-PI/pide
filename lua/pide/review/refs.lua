--- Git review scope resolution, ref-to-ref diff discovery, frozen materialization, and blob bufs.
local comments = require("pide.comments")
local review_snapshot = require("pide.review.snapshot")
local run_store = require("pide.review.run_store")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local EMPTY_TREE_SHA = workspace.EMPTY_TREE_SHA
M.EMPTY_TREE_SHA = EMPTY_TREE_SHA

local DEFAULT_MAX_FILES = 40
local DEFAULT_MAX_BYTES = 120000
local DEFAULT_MAX_LINES_PER_FILE = 400
local DEFAULT_DIFF_CONTEXT_LINES = 3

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

local is_pide_path = run_store.is_pide_path

local function normalize_rel(path)
  if type(path) ~= "string" then
    return nil
  end
  local norm = (path:gsub("\\", "/"))
  return norm ~= "" and norm or nil
end

---@param root string
---@param ref string|nil
---@return boolean
function M.is_readable_ref(root, ref)
  if
    type(root) ~= "string"
    or root == ""
    or type(ref) ~= "string"
    or ref == ""
    or ref == "HEAD"
  then
    return false
  end
  if ref == EMPTY_TREE_SHA then
    local out = util.run_git(root, { "cat-file", "-e", EMPTY_TREE_SHA .. "^{tree}" })
    return out ~= nil
  end
  local out = util.run_git(root, { "cat-file", "-e", ref .. "^{commit}" })
  return out ~= nil
end

---@param raw string|nil
---@return { status: string, path: string, old_path?: string, score?: integer }[]
function M.parse_name_status_renames_z(raw)
  local entries = {}
  if type(raw) ~= "string" or raw == "" then
    return entries
  end
  local tokens = vim.split(raw, "\0", { plain = true })
  local i = 1
  while i <= #tokens do
    local code = tokens[i]
    if code == nil or code == "" then
      i = i + 1
    else
      local status = code:sub(1, 1)
      if status == "R" or status == "C" then
        local old_path = normalize_rel(tokens[i + 1])
        local new_path = normalize_rel(tokens[i + 2])
        if old_path and new_path and not (is_pide_path(old_path) and is_pide_path(new_path)) then
          table.insert(entries, {
            status = status,
            path = new_path,
            old_path = old_path,
            score = tonumber(code:sub(2)),
          })
        end
        i = i + 3
      else
        local path = normalize_rel(tokens[i + 1])
        if path and not is_pide_path(path) then
          table.insert(entries, { status = status, path = path })
        end
        i = i + 2
      end
    end
  end
  table.sort(entries, function(a, b)
    if a.path ~= b.path then
      return a.path < b.path
    end
    return tostring(a.old_path or "") < tostring(b.old_path or "")
  end)
  return entries
end

---@param root string
---@param base_sha string
---@param target_sha string
---@return table<string, boolean>
function M.detect_binary_paths(root, base_sha, target_sha)
  local binaries = {}
  local out = util.run_git(root, { "diff", "--numstat", "-M", "-z", base_sha, target_sha })
  if type(out) ~= "string" or out == "" then
    return binaries
  end
  local tokens = vim.split(out, "\0", { plain = true })
  local i = 1
  while i <= #tokens do
    local tok = tokens[i]
    if tok == nil or tok == "" then
      i = i + 1
    else
      local added, deleted, rest = tok:match("^([^\t]+)\t([^\t]+)\t(.*)$")
      if added and deleted then
        local is_bin = added == "-" and deleted == "-"
        if rest == "" then
          local old_path = normalize_rel(tokens[i + 1])
          local new_path = normalize_rel(tokens[i + 2])
          if is_bin then
            if new_path and not is_pide_path(new_path) then
              binaries[new_path] = true
            end
            if old_path and not is_pide_path(old_path) then
              binaries[old_path] = true
            end
          end
          i = i + 3
        else
          local path = normalize_rel(rest)
          if is_bin and path and not is_pide_path(path) then
            binaries[path] = true
          end
          i = i + 1
        end
      else
        i = i + 1
      end
    end
  end
  return binaries
end

---@class PideFrozenBlobInspection
---@field exists boolean
---@field missing_object boolean
---@field binary boolean
---@field lines string[]
---@field oid string|nil
---@field size integer

---@param root string
---@param ref string|nil
---@param rel_path string
---@return PideFrozenBlobInspection
function M.inspect_blob(root, ref, rel_path)
  local norm_path = normalize_rel(rel_path)
  if type(root) ~= "string" or root == "" or not norm_path then
    return { exists = false, missing_object = false, binary = false, lines = {}, size = 0 }
  end
  if not M.is_readable_ref(root, ref) then
    return { exists = false, missing_object = true, binary = false, lines = {}, size = 0 }
  end
  if ref == EMPTY_TREE_SHA then
    return { exists = false, missing_object = false, binary = false, lines = {}, size = 0 }
  end

  local ls_out = util.run_git(root, { "ls-tree", "--full-tree", "-z", ref, "--", norm_path })
  if ls_out == nil then
    return { exists = false, missing_object = true, binary = false, lines = {}, size = 0 }
  end
  if ls_out == "" then
    return { exists = false, missing_object = false, binary = false, lines = {}, size = 0 }
  end

  local first = vim.split(ls_out, "\0", { plain = true })[1] or ""
  local _, obj_type, oid = first:match("^(%d+)%s+(%S+)%s+([0-9a-f]+)\t")
  if obj_type ~= "blob" or not oid then
    return { exists = false, missing_object = false, binary = false, lines = {}, size = 0 }
  end

  local raw = util.run_git(root, { "cat-file", "blob", oid }, { text = false })
  if raw == nil then
    return {
      exists = false,
      missing_object = true,
      binary = false,
      lines = {},
      oid = oid,
      size = 0,
    }
  end
  if raw:find("%z") ~= nil then
    return {
      exists = true,
      missing_object = false,
      binary = true,
      lines = {},
      oid = oid,
      size = #raw,
    }
  end
  return {
    exists = true,
    missing_object = false,
    binary = false,
    lines = workspace.lines_from_text(raw),
    oid = oid,
    size = #raw,
  }
end

local function append_omitted(omitted, seen, item)
  local key = string.format("%s\0%s", tostring(item.path or ""), tostring(item.reason or ""))
  if seen[key] then
    return
  end
  seen[key] = true
  table.insert(omitted, {
    path = item.path,
    old_path = item.old_path,
    status = item.status,
    reason = item.reason,
    detail = item.detail,
  })
end

---@class PideFrozenOmittedFile
---@field path string
---@field old_path? string
---@field status? string
---@field reason string
---@field detail? string

---@class PideFrozenReviewScope
---@field kind "uncommitted"|"branch"|"commit"|"merge_base"|"refs"
---@field label string
---@field base_sha string
---@field head_sha string|nil
---@field snapshot_sha string|nil
---@field target_sha string
---@field source "git_refs"|"worktree_snapshot"|"snapshot"
---@field files { path: string, old_path?: string, status: string, binary?: boolean }[]
---@field omitted_files PideFrozenOmittedFile[]
---@field includes_unsaved_buffers boolean
---@field unsaved_buffer_files string[]

---@param root string
---@param spec? PideReviewScopeSpec|PideResolvedReviewScope|string
---@param opts? { snapshot_sha?: string, include_unsaved_buffers?: boolean }
---@return PideFrozenReviewScope|nil, string|nil
function M.resolve_frozen_scope(root, spec, opts)
  opts = opts or {}
  local resolved, scope_err = M.resolve_scope(root, spec)
  if not resolved then
    return nil, scope_err
  end

  local base_sha = resolved.base_ref
  local head_sha = nil
  local snapshot_sha = nil
  local target_sha
  local source
  local includes_unsaved_buffers = false
  local unsaved_buffer_files = {}

  if resolved.kind == "uncommitted" then
    source = "worktree_snapshot"
    local explicit_snap = (type(spec) == "table" and util.non_empty(spec.head_snapshot))
      or util.non_empty(opts.snapshot_sha)
    if explicit_snap then
      local verified_snap, snap_err = resolve_commit_sha(root, explicit_snap)
      if not verified_snap then
        return nil, "invalid head_snapshot commit ref: " .. tostring(explicit_snap or snap_err)
      end
      snapshot_sha = verified_snap
      target_sha = verified_snap
      includes_unsaved_buffers = opts.include_unsaved_buffers == true
      for _, entry in ipairs(review_snapshot.list_unsaved_buffers(root)) do
        table.insert(unsaved_buffer_files, entry.path)
      end
    else
      local captured, cap_err = review_snapshot.capture_snapshot(root, {
        include_unsaved_buffers = opts.include_unsaved_buffers == true,
      })
      if not captured then
        return nil, cap_err
      end
      snapshot_sha = captured.snapshot_sha
      target_sha = captured.snapshot_sha
      includes_unsaved_buffers = captured.includes_unsaved_buffers
      unsaved_buffer_files = captured.unsaved_buffer_files
    end
  else
    head_sha = resolved.head_ref
    local explicit_snap = util.non_empty(opts.snapshot_sha)
    if explicit_snap then
      local verified_snap, snap_err = resolve_commit_sha(root, explicit_snap)
      if not verified_snap then
        return nil, "invalid snapshot_sha commit ref: " .. tostring(explicit_snap or snap_err)
      end
      snapshot_sha = verified_snap
      target_sha = verified_snap
      source = "snapshot"
    else
      target_sha = head_sha
      source = "git_refs"
    end
  end

  local files = {}
  local omitted = {}
  local seen_omitted = {}

  local diff_out, diff_err =
    util.run_git(root, { "diff", "--name-status", "-M", "-z", base_sha, target_sha })
  if diff_out == nil then
    append_omitted(omitted, seen_omitted, {
      path = "<scope>",
      reason = "missing_object",
      detail = diff_err or "git diff failed for frozen scope",
    })
  else
    local binaries = M.detect_binary_paths(root, base_sha, target_sha)
    for _, item in ipairs(M.parse_name_status_renames_z(diff_out)) do
      local is_bin = binaries[item.path] == true
        or (item.old_path and binaries[item.old_path] == true)
      table.insert(files, {
        path = item.path,
        old_path = item.old_path,
        status = item.status,
        binary = is_bin or nil,
      })
      if is_bin then
        append_omitted(omitted, seen_omitted, {
          path = item.path,
          old_path = item.old_path,
          status = item.status,
          reason = "binary",
        })
      end
    end
  end

  if resolved.kind == "uncommitted" and not includes_unsaved_buffers then
    for _, rel_path in ipairs(unsaved_buffer_files) do
      append_omitted(omitted, seen_omitted, {
        path = rel_path,
        status = "M",
        reason = "unsaved_buffer_excluded",
        detail = "unsaved editor buffer changes were not included in disk snapshot",
      })
    end
  end

  return {
    kind = resolved.kind,
    label = resolved.label,
    base_sha = base_sha,
    head_sha = head_sha,
    snapshot_sha = snapshot_sha,
    target_sha = target_sha,
    source = source,
    files = files,
    omitted_files = omitted,
    includes_unsaved_buffers = includes_unsaved_buffers,
    unsaved_buffer_files = unsaved_buffer_files,
  },
    nil
end

---@param frozen_or_run any
---@return table|nil
function M.extract_frozen_endpoints(frozen_or_run)
  if type(frozen_or_run) ~= "table" then
    return nil
  end
  if type(frozen_or_run.frozen) == "table" and util.non_empty(frozen_or_run.frozen.base_sha) then
    return frozen_or_run.frozen
  end
  if util.non_empty(frozen_or_run.base_sha) and util.non_empty(frozen_or_run.target_sha) then
    return frozen_or_run
  end
  local scope = type(frozen_or_run.scope) == "table" and frozen_or_run.scope or frozen_or_run
  local base_sha = util.non_empty(scope.base_ref) or util.non_empty(frozen_or_run.base_ref)
  local head_sha = util.non_empty(scope.head_ref) or util.non_empty(frozen_or_run.head_sha)
  local snapshot_sha = util.non_empty(scope.head_snapshot)
    or util.non_empty(frozen_or_run.snapshot_sha)
  local target_sha = head_sha or snapshot_sha
  if not base_sha or not target_sha then
    return nil
  end
  return {
    kind = scope.kind or "uncommitted",
    base_sha = base_sha,
    head_sha = head_sha,
    snapshot_sha = snapshot_sha,
    target_sha = target_sha,
    source = snapshot_sha and (scope.kind == "uncommitted" and "worktree_snapshot" or "snapshot")
      or "git_refs",
    files = nil,
    omitted_files = {},
    includes_unsaved_buffers = false,
    unsaved_buffer_files = {},
  }
end

local function estimate_entry_bytes(base_lines, mod_lines, diff_text)
  local total = #(diff_text or "")
  for _, line in ipairs(base_lines or {}) do
    total = total + #line + 1
  end
  for _, line in ipairs(mod_lines or {}) do
    total = total + #line + 1
  end
  return total
end

local function discover_frozen_files(
  root,
  frozen,
  base_sha,
  target_sha,
  binaries,
  omitted,
  seen_omitted
)
  if type(frozen.files) == "table" then
    return frozen.files
  end
  local diff_out, diff_err =
    util.run_git(root, { "diff", "--name-status", "-M", "-z", base_sha, target_sha })
  if diff_out == nil then
    append_omitted(omitted, seen_omitted, {
      path = "<scope>",
      reason = "missing_object",
      detail = diff_err or "git diff failed",
    })
    return {}
  end
  local file_entries = {}
  for _, item in ipairs(M.parse_name_status_renames_z(diff_out)) do
    local is_bin = binaries[item.path] == true
      or (item.old_path and binaries[item.old_path] == true)
    table.insert(file_entries, {
      path = item.path,
      old_path = item.old_path,
      status = item.status,
      binary = is_bin or nil,
    })
  end
  return file_entries
end

local function materialize_file(root, entry, ctx)
  local mod_path = entry.path
  local base_path = entry.old_path or entry.path
  local status = entry.status or "M"
  local is_bin = entry.binary == true
    or ctx.binaries[mod_path] == true
    or ctx.binaries[base_path] == true

  local function omit(reason, detail)
    return nil,
      {
        path = mod_path,
        old_path = entry.old_path,
        status = status,
        reason = reason,
        detail = detail,
      },
      0
  end

  if is_bin then
    return omit("binary")
  end
  if ctx.materialized_count >= ctx.max_files then
    return omit("budget_truncated", "exceeded max_files budget")
  end

  local base_blob
  if status == "A" or ctx.base_sha == EMPTY_TREE_SHA then
    base_blob = { exists = false, missing_object = false, binary = false, lines = {}, size = 0 }
  else
    base_blob = M.inspect_blob(root, ctx.base_sha, base_path)
  end

  local mod_blob
  if status == "D" then
    mod_blob = { exists = false, missing_object = false, binary = false, lines = {}, size = 0 }
  else
    mod_blob = M.inspect_blob(root, ctx.target_sha, mod_path)
  end

  if base_blob.missing_object or mod_blob.missing_object then
    return omit("missing_object")
  end
  if base_blob.binary or mod_blob.binary then
    return omit("binary")
  end
  if #base_blob.lines > ctx.max_lines_per_file or #mod_blob.lines > ctx.max_lines_per_file then
    return omit("budget_truncated", "exceeded max_lines_per_file budget")
  end

  local diff_args = {
    "diff",
    "-M",
    "--no-color",
    "-U" .. tostring(ctx.ctx_lines),
    ctx.base_sha,
    ctx.target_sha,
    "--",
    base_path,
  }
  if mod_path ~= base_path then
    table.insert(diff_args, mod_path)
  end
  local diff_text, diff_err = util.run_git(root, diff_args)
  if diff_text == nil then
    return omit("missing_object", diff_err)
  end

  local entry_bytes = estimate_entry_bytes(base_blob.lines, mod_blob.lines, diff_text)
  if ctx.used_bytes + entry_bytes > ctx.max_bytes then
    return omit("budget_truncated", "exceeded max_bytes budget")
  end

  return {
    path = mod_path,
    old_path = entry.old_path,
    status = status,
    base_path = base_path,
    base_exists = base_blob.exists,
    base_lines = base_blob.lines,
    modified_exists = mod_blob.exists,
    modified_lines = mod_blob.lines,
    diff = diff_text,
    covered = true,
  },
    nil,
    entry_bytes
end

---@class PideFrozenMaterializationOpts
---@field max_files? integer
---@field max_bytes? integer
---@field max_lines_per_file? integer
---@field diff_context_lines? integer

---@param root string
---@param frozen_or_run table
---@param opts? PideFrozenMaterializationOpts
---@return table|nil, string|nil
function M.materialize_frozen_review(root, frozen_or_run, opts)
  opts = opts or {}
  if type(root) ~= "string" or root == "" then
    return nil, "invalid workspace root"
  end

  local frozen = M.extract_frozen_endpoints(frozen_or_run)
  if not frozen then
    return nil, "missing frozen review endpoints"
  end

  local base_sha = frozen.base_sha
  local target_sha = frozen.target_sha
  local omitted = {}
  local seen_omitted = {}

  if type(frozen.omitted_files) == "table" then
    for _, item in ipairs(frozen.omitted_files) do
      if type(item) == "table" and item.path and item.reason then
        append_omitted(omitted, seen_omitted, item)
      end
    end
  end

  local function build_result(files, materialized_files, coverage)
    return {
      kind = frozen.kind,
      source = frozen.source,
      base_sha = base_sha,
      head_sha = frozen.head_sha,
      snapshot_sha = frozen.snapshot_sha,
      target_sha = target_sha,
      includes_unsaved_buffers = frozen.includes_unsaved_buffers == true,
      unsaved_buffer_files = vim.deepcopy(frozen.unsaved_buffer_files or {}),
      files = vim.deepcopy(files),
      materialized_files = materialized_files,
      omitted_files = omitted,
      coverage = coverage,
      partial_coverage = coverage.partial_coverage,
    }
  end

  local base_ok = M.is_readable_ref(root, base_sha)
  local target_ok = M.is_readable_ref(root, target_sha)
  if not base_ok or not target_ok then
    append_omitted(omitted, seen_omitted, {
      path = "<scope>",
      reason = "missing_object",
      detail = not base_ok and ("missing base object: " .. tostring(base_sha))
        or ("missing target object: " .. tostring(target_sha)),
    })
    local total = type(frozen.files) == "table" and #frozen.files or 0
    return build_result(frozen.files or {}, {}, run_store.build_coverage(total, 0, omitted, true)),
      nil
  end

  local binaries = M.detect_binary_paths(root, base_sha, target_sha)
  local file_entries =
    discover_frozen_files(root, frozen, base_sha, target_sha, binaries, omitted, seen_omitted)

  local ctx = {
    base_sha = base_sha,
    target_sha = target_sha,
    binaries = binaries,
    max_files = math.max(0, math.floor(tonumber(opts.max_files) or DEFAULT_MAX_FILES)),
    max_bytes = math.max(0, math.floor(tonumber(opts.max_bytes) or DEFAULT_MAX_BYTES)),
    max_lines_per_file = math.max(
      1,
      math.floor(tonumber(opts.max_lines_per_file) or DEFAULT_MAX_LINES_PER_FILE)
    ),
    ctx_lines = math.max(
      0,
      math.floor(tonumber(opts.diff_context_lines) or DEFAULT_DIFF_CONTEXT_LINES)
    ),
    materialized_count = 0,
    used_bytes = 0,
  }

  local materialized_files = {}
  for _, entry in ipairs(file_entries) do
    local mat_entry, omit_item, entry_bytes = materialize_file(root, entry, ctx)
    if mat_entry then
      ctx.used_bytes = ctx.used_bytes + entry_bytes
      ctx.materialized_count = ctx.materialized_count + 1
      table.insert(materialized_files, mat_entry)
    elseif omit_item then
      append_omitted(omitted, seen_omitted, omit_item)
    end
  end

  local coverage = run_store.build_coverage(#file_entries, #materialized_files, omitted)
  return build_result(file_entries, materialized_files, coverage), nil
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
