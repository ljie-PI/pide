--- Diffable Git snapshot commits for uncommitted review baselines via temporary GIT_INDEX_FILE.
local util = require("pide.util")

local M = {}

local uv = vim.uv

local SNAPSHOT_COMMIT_MESSAGE = "pide uncommitted review snapshot"

---@param root string
---@return string|nil, string|nil
function M.compute_head_snapshot(root)
  if type(root) ~= "string" or root == "" then
    return nil, "invalid workspace root"
  end

  local git_dir, git_dir_err = util.run_git(root, { "rev-parse", "--git-dir" })
  if not git_dir then
    return nil, git_dir_err or "not a git repository"
  end

  local head_out = util.run_git(root, { "rev-parse", "--verify", "HEAD^{commit}" })
  local head_sha = head_out and util.non_empty(vim.trim(head_out)) or nil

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
    return snap_sha, nil
  end

  local ok, snap_sha, snap_err = pcall(capture)
  cleanup()
  if not ok then
    return nil, tostring(snap_sha)
  end
  return snap_sha, snap_err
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
