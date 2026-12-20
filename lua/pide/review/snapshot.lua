--- Diffable Git snapshot commits for uncommitted review baselines via temporary GIT_INDEX_FILE.
local run_store = require("pide.review.run_store")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local uv = vim.uv

local SNAPSHOT_COMMIT_MESSAGE = "pide uncommitted review snapshot"
local is_pide_path = run_store.is_pide_path

---@param root string
---@return { path: string, buf: integer, lines: string[] }[]
function M.list_unsaved_buffers(root)
  if type(root) ~= "string" or root == "" then
    return {}
  end
  local by_path = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if
      vim.api.nvim_buf_is_valid(buf)
      and vim.api.nvim_buf_is_loaded(buf)
      and vim.bo[buf].buftype == ""
      and vim.bo[buf].modified
      and vim.b[buf].pide_diff_side ~= "base"
    then
      local rel = workspace.relative_path(root, vim.api.nvim_buf_get_name(buf))
      if rel and rel ~= "" and not is_pide_path(rel) then
        local norm = (rel:gsub("\\", "/"))
        local raw_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        local lines = {}
        for i, line in ipairs(raw_lines) do
          lines[i] = line:gsub("\r$", "")
        end
        by_path[norm] = { path = norm, buf = buf, lines = lines }
      end
    end
  end

  local out = {}
  for _, entry in pairs(by_path) do
    table.insert(out, entry)
  end
  table.sort(out, function(a, b)
    return a.path < b.path
  end)
  return out
end

local function buffer_content_for_git(buf, lines)
  if #lines == 0 or (#lines == 1 and lines[1] == "") then
    return ""
  end
  local text = table.concat(lines, "\n")
  local eol = true
  if buf and vim.api.nvim_buf_is_valid(buf) then
    eol = vim.bo[buf].endofline ~= false
  end
  return eol and (text .. "\n") or text
end

local function resolve_index_file_mode(root, rel_path, index_env)
  local ls_out = util.run_git(root, { "ls-files", "-s", "--", rel_path }, { env = index_env })
  if type(ls_out) == "string" and ls_out ~= "" then
    local mode = ls_out:match("^(%d+)%s+")
    if mode == "100644" or mode == "100755" or mode == "120000" then
      return mode
    end
  end
  return "100644"
end

---@class PideSnapshotCaptureResult
---@field snapshot_sha string
---@field base_sha string|nil
---@field includes_unsaved_buffers boolean
---@field unsaved_buffer_files string[]

---@param root string
---@param opts? { include_unsaved_buffers?: boolean }
---@return PideSnapshotCaptureResult|nil, string|nil
function M.capture_snapshot(root, opts)
  opts = opts or {}
  if type(root) ~= "string" or root == "" then
    return nil, "invalid workspace root"
  end

  local git_dir, git_dir_err = util.run_git(root, { "rev-parse", "--git-dir" })
  if not git_dir then
    return nil, git_dir_err or "not a git repository"
  end

  local head_out = util.run_git(root, { "rev-parse", "--verify", "HEAD^{commit}" })
  local head_sha = head_out and util.non_empty(vim.trim(head_out)) or nil

  local unsaved_entries = M.list_unsaved_buffers(root)
  local unsaved_paths = {}
  for _, entry in ipairs(unsaved_entries) do
    table.insert(unsaved_paths, entry.path)
  end
  local include_unsaved = opts.include_unsaved_buffers == true

  local raw_tmp = util.non_empty(uv.os_tmpdir()) or vim.fn.fnamemodify(vim.fn.tempname(), ":h")
  local tmp_index = util.strip_trailing_slash(raw_tmp) .. "/pide-snap-index-" .. util.unique_token()

  local function cleanup()
    pcall(uv.fs_unlink, tmp_index)
    pcall(uv.fs_unlink, tmp_index .. ".lock")
  end

  -- All index mutations target `tmp_index` via GIT_INDEX_FILE so `.git/index`, HEAD,
  -- and working tree stay completely untouched.
  local function capture()
    local index_env = { GIT_INDEX_FILE = tmp_index }
    if head_sha then
      local _, rt_err = util.run_git(root, { "read-tree", head_sha }, { env = index_env })
      if rt_err then
        return nil, rt_err
      end
    end

    local _, add_err = util.run_git(root, { "add", "-A" }, { env = index_env })
    if add_err then
      return nil, add_err
    end

    if include_unsaved and #unsaved_entries > 0 then
      for _, entry in ipairs(unsaved_entries) do
        local raw_text = buffer_content_for_git(entry.buf, entry.lines)
        local blob_out, hash_err = util.run_git(
          root,
          { "hash-object", "-w", "--stdin" },
          { env = index_env, stdin = raw_text, text = false }
        )
        if not blob_out then
          return nil, hash_err or ("git hash-object failed for " .. entry.path)
        end
        local blob_sha = vim.trim(blob_out)
        local mode = resolve_index_file_mode(root, entry.path, index_env)
        local _, upd_err = util.run_git(root, {
          "update-index",
          "--add",
          "--cacheinfo",
          string.format("%s,%s,%s", mode, blob_sha, entry.path),
        }, { env = index_env })
        if upd_err then
          return nil, upd_err
        end
      end
    end

    local tree_out, tree_err = util.run_git(root, { "write-tree" }, { env = index_env })
    if not tree_out then
      return nil, tree_err or "git write-tree failed"
    end
    local tree_sha = vim.trim(tree_out)
    if not tree_sha:match("^[0-9a-f]+$") or #tree_sha < 40 then
      return nil, "invalid tree sha from git write-tree: " .. tree_sha
    end

    local commit_args = { "commit-tree", tree_sha }
    if head_sha then
      table.insert(commit_args, "-p")
      table.insert(commit_args, head_sha)
    end
    table.insert(commit_args, "-m")
    table.insert(commit_args, SNAPSHOT_COMMIT_MESSAGE)

    local commit_env = {
      GIT_INDEX_FILE = tmp_index,
      GIT_AUTHOR_NAME = util.non_empty(vim.env.GIT_AUTHOR_NAME) or "pide",
      GIT_AUTHOR_EMAIL = util.non_empty(vim.env.GIT_AUTHOR_EMAIL) or "pide@localhost",
      GIT_COMMITTER_NAME = util.non_empty(vim.env.GIT_COMMITTER_NAME) or "pide",
      GIT_COMMITTER_EMAIL = util.non_empty(vim.env.GIT_COMMITTER_EMAIL) or "pide@localhost",
    }
    local commit_out, commit_err = util.run_git(root, commit_args, { env = commit_env })
    if not commit_out then
      return nil, commit_err or "git commit-tree failed"
    end
    local snap_sha = vim.trim(commit_out)
    if not snap_sha:match("^[0-9a-f]+$") or #snap_sha < 40 then
      return nil, "invalid snapshot commit sha: " .. snap_sha
    end
    return {
      snapshot_sha = snap_sha,
      base_sha = head_sha,
      includes_unsaved_buffers = include_unsaved,
      unsaved_buffer_files = unsaved_paths,
    },
      nil
  end

  local ok, result, snap_err = pcall(capture)
  cleanup()
  if not ok then
    return nil, tostring(result)
  end
  return result, snap_err
end

---@param root string
---@param opts? { include_unsaved_buffers?: boolean }
---@return string|nil, string|nil
function M.compute_head_snapshot(root, opts)
  local res, err = M.capture_snapshot(root, opts)
  if not res then
    return nil, err
  end
  return res.snapshot_sha, nil
end

M.capture_uncommitted = M.compute_head_snapshot

---@param root string
---@return boolean, string|nil
function M.has_uncommitted_changes(root)
  if type(root) ~= "string" or root == "" then
    return false, "invalid workspace root"
  end

  local out, err = util.run_git(root, { "status", "--porcelain=v1", "-z", "-uall" })
  if out == nil then
    return false, err or "git status failed"
  end
  if out == "" then
    return false, nil
  end

  local tokens = vim.split(out, "\0", { plain = true })
  local i = 1
  while i <= #tokens do
    local entry = tokens[i]
    if entry ~= "" then
      local status = entry:sub(1, 2)
      local path = entry:sub(4):gsub("\\", "/")
      if path ~= ".pide" and not vim.startswith(path, ".pide/") then
        return true, nil
      end
      local x, y = status:sub(1, 1), status:sub(2, 2)
      if x == "R" or x == "C" or y == "R" or y == "C" then
        i = i + 1
      end
    end
    i = i + 1
  end

  return false, nil
end

return M
