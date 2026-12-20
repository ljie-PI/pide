--- Pure Git/worktree snapshot and fail-closed temp-index commit plumbing for step commits.
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local uv = vim.uv

M.MISSING_FILE_HASH = "<missing>"
M.EMPTY_FILE_HASH = vim.fn.sha256("")

---@param rel string
---@return string
function M.path_key(rel)
  local normalized = tostring(rel):gsub("\\", "/")
  return util.is_windows() and normalized:lower() or normalized
end

---@param rel string
---@return boolean
function M.is_pide_rel_path(rel)
  local key = M.path_key(rel)
  return key == ".pide" or vim.startswith(key, ".pide/")
end

---@param tbl table
---@param use_values? boolean
---@return string[]
function M.sorted_items(tbl, use_values)
  local out = {}
  for k, v in pairs(tbl) do
    table.insert(out, use_values and v or k)
  end
  table.sort(out)
  return out
end

---@param reason string
---@param message string
---@param extra? table
---@return table
function M.commit_fail(reason, message, extra)
  return vim.tbl_extend("force", extra or {}, {
    committed = false,
    reason = reason,
    message = message,
  })
end

local function run_git_raw(cwd, args, opts)
  opts = opts or {}
  local cmd = vim.list_extend({ "git", "-C", cwd }, args)
  local res = vim
    .system(cmd, {
      text = false,
      stdin = opts.stdin,
      env = opts.env,
    })
    :wait()
  if res.code ~= 0 then
    return nil, vim.trim(res.stderr or res.stdout or "git command failed")
  end
  return res.stdout or "", nil
end

local function read_head_sha(root)
  local out = util.run_git(root, { "rev-parse", "--verify", "HEAD^{commit}" })
  return util.non_empty(type(out) == "string" and vim.trim(out) or nil)
end

local function read_head_ref(root)
  local out = util.run_git(root, { "symbolic-ref", "-q", "HEAD" })
  return util.non_empty(type(out) == "string" and vim.trim(out) or nil)
end

---@param root string
---@return boolean
function M.is_file_mode_tracked(root)
  local out = util.run_git(root, { "config", "--bool", "--get", "core.fileMode" })
  if type(out) == "string" then
    local val = vim.trim(out)
    if val == "false" then
      return false
    end
    if val == "true" then
      return true
    end
  end
  return not util.is_windows()
end

---@param root string
---@param raw_path any
---@return string|nil
function M.normalize_workspace_rel_path(root, raw_path)
  local trimmed = type(raw_path) == "string" and vim.trim(raw_path) or ""
  if trimmed == "" or trimmed:find("%z") then
    return nil
  end
  local rel = workspace.relative_path(root, (trimmed:gsub("\\", "/")))
  rel = rel and rel ~= "" and rel:gsub("\\", "/") or nil
  return rel and not M.is_pide_rel_path(rel) and rel or nil
end

local function read_head_entries(root, head_sha)
  local entries = {}
  if not head_sha then
    return entries, nil
  end
  local out, err = run_git_raw(root, { "ls-tree", "-r", "-z", head_sha })
  if not out then
    return nil, "git ls-tree failed: " .. tostring(err)
  end
  for _, token in ipairs(vim.split(out, "\0", { plain = true })) do
    if token ~= "" then
      local meta, path = token:match("^([^\t]+)\t(.+)$")
      if meta and path then
        local mode, obj_type, oid = meta:match("^(%S+)%s+(%S+)%s+(%S+)$")
        local rel = path:gsub("\\", "/")
        if mode and oid and not M.is_pide_rel_path(rel) then
          entries[M.path_key(rel)] = {
            path = rel,
            mode = mode,
            type = obj_type,
            oid = oid,
          }
        end
      end
    end
  end
  return entries, nil
end

---@param root string
---@param env? table<string, string>
---@return table|nil, string[]|nil, string|nil
function M.read_index_entries(root, env)
  local entries = {}
  local conflicts = {}
  local out, err = run_git_raw(root, { "ls-files", "--stage", "-z" }, { env = env })
  if not out then
    return nil, nil, "git ls-files --stage failed: " .. tostring(err)
  end
  for _, token in ipairs(vim.split(out, "\0", { plain = true })) do
    if token ~= "" then
      local meta, path = token:match("^([^\t]+)\t(.+)$")
      if meta and path then
        local mode, oid, stage = meta:match("^(%S+)%s+(%S+)%s+(%S+)$")
        local rel = path:gsub("\\", "/")
        if mode and oid and not M.is_pide_rel_path(rel) then
          if stage ~= "0" then
            table.insert(conflicts, rel)
          else
            entries[M.path_key(rel)] = {
              path = rel,
              mode = mode,
              oid = oid,
              stage = stage,
            }
          end
        end
      end
    end
  end
  table.sort(conflicts)
  return entries, conflicts, nil
end

---@param a table|nil
---@param b table|nil
---@return boolean
function M.index_entries_equal(a, b)
  if a == nil or b == nil then
    return a == b
  end
  return a.mode == b.mode and a.oid == b.oid and a.stage == b.stage
end

local function resolve_git_mode(stat, file_mode_tracked, fallback_mode)
  if not stat then
    return nil
  end
  if stat.type == "link" then
    return "120000"
  end
  if stat.type == "file" then
    if file_mode_tracked then
      local owner_exec = stat.mode and (math.floor(stat.mode / 64) % 2 == 1)
      return owner_exec and "100755" or "100644"
    end
    if fallback_mode == "100755" or fallback_mode == "100644" then
      return fallback_mode
    end
    return "100644"
  end
  return nil
end

---@param root string
---@param rel_path string
---@param file_mode_tracked boolean
---@param head_entries? table
---@param index_entries? table
---@param opts? { include_bytes?: boolean }
---@return table
function M.capture_path_state(root, rel_path, file_mode_tracked, head_entries, index_entries, opts)
  opts = opts or {}
  local key = M.path_key(rel_path)
  local head_entry = head_entries and head_entries[key] or nil
  local index_entry = index_entries and index_entries[key] or nil
  local abs_path = util.normalize_path(root .. "/" .. rel_path)
  local stat = uv.fs_lstat(abs_path)
  if not stat then
    return {
      path = rel_path,
      exists = false,
      type = nil,
      link_target = nil,
      size = nil,
      git_mode = nil,
      sha256 = M.MISSING_FILE_HASH,
    }
  end

  local fallback_mode = (index_entry and index_entry.mode) or (head_entry and head_entry.mode)
  local git_mode = resolve_git_mode(stat, file_mode_tracked, fallback_mode)
  local link_target = nil
  local sha = nil
  local raw_bytes = nil

  if stat.type == "link" then
    link_target = uv.fs_readlink(abs_path) or ""
    raw_bytes = link_target
    sha = vim.fn.sha256("link:" .. link_target)
  elseif stat.type == "file" then
    local fh = io.open(abs_path, "rb")
    if fh then
      local bytes = fh:read("*a") or ""
      fh:close()
      sha = vim.fn.sha256(bytes)
      if opts.include_bytes then
        raw_bytes = bytes
      end
    end
  else
    sha = vim.fn.sha256(tostring(stat.type) .. ":" .. tostring(stat.size))
  end

  return {
    path = rel_path,
    exists = true,
    type = stat.type,
    link_target = link_target,
    size = stat.size,
    git_mode = git_mode,
    sha256 = sha,
    raw_bytes = opts.include_bytes and raw_bytes or nil,
  }
end

---@param a table|nil
---@param b table|nil
---@param file_mode_tracked boolean
---@return boolean
function M.path_states_equal(a, b, file_mode_tracked)
  if a == nil or b == nil then
    return a == b
  end
  if a.exists ~= b.exists then
    return false
  end
  if not a.exists then
    return true
  end
  if a.type ~= b.type or a.link_target ~= b.link_target or a.sha256 ~= b.sha256 then
    return false
  end
  if (file_mode_tracked or a.type == "link" or b.type == "link") and a.git_mode ~= b.git_mode then
    return false
  end
  return a.size == b.size
end

---@param expected table
---@param actual table
---@param file_mode_tracked boolean
---@return string|nil
function M.describe_state_drift(expected, actual, file_mode_tracked)
  if expected.exists ~= actual.exists then
    return actual.exists and "file recreated after tool execution"
      or "file deleted after tool execution"
  end
  if not expected.exists then
    return nil
  end
  if expected.type ~= actual.type then
    return string.format(
      "file type changed after tool execution (%s -> %s)",
      tostring(expected.type),
      tostring(actual.type)
    )
  end
  if expected.type == "link" and expected.link_target ~= actual.link_target then
    return string.format(
      "symlink target changed after tool execution (%s -> %s)",
      tostring(expected.link_target),
      tostring(actual.link_target)
    )
  end
  if (file_mode_tracked or expected.type == "link") and expected.git_mode ~= actual.git_mode then
    return string.format(
      "file mode changed after tool execution (%s -> %s)",
      tostring(expected.git_mode),
      tostring(actual.git_mode)
    )
  end
  if expected.sha256 ~= actual.sha256 or expected.size ~= actual.size then
    return "attributed file modified after tool execution"
  end
  return nil
end

---@param root string
---@return table|nil, string|nil
function M.snapshot_git_state(root)
  local inside = util.run_git(root, { "rev-parse", "--is-inside-work-tree" })
  if type(inside) ~= "string" or vim.trim(inside) ~= "true" then
    return nil, "not_git_repo"
  end
  local head_sha = read_head_sha(root)
  local head_ref = read_head_ref(root)
  local file_mode_tracked = M.is_file_mode_tracked(root)

  local head_entries, head_err = read_head_entries(root, head_sha)
  if not head_entries then
    return nil, head_err
  end
  local index_entries, index_conflicts, idx_err = M.read_index_entries(root)
  if not index_entries then
    return nil, idx_err
  end

  local out, err = run_git_raw(root, { "status", "--porcelain=v1", "-z", "-uall" })
  if not out then
    return nil, "git status failed: " .. tostring(err)
  end

  local entries, staged_set = {}, {}
  local parts = vim.split(out, "\0", { plain = true })
  local i = 1
  while i <= #parts do
    local token = parts[i]
    if token ~= "" and #token >= 4 then
      local x, y = token:sub(1, 1), token:sub(2, 2)
      local path = token:sub(4):gsub("\\", "/")
      local orig_path = nil
      if x == "R" or x == "C" or y == "R" or y == "C" then
        i = i + 1
        orig_path = parts[i] and parts[i] ~= "" and parts[i]:gsub("\\", "/") or nil
      end
      if path ~= "" and not M.is_pide_rel_path(path) then
        local key = M.path_key(path)
        entries[key] = {
          path = path,
          x = x,
          y = y,
          orig_path = orig_path,
          state = M.capture_path_state(root, path, file_mode_tracked, head_entries, index_entries),
        }
        if x ~= " " and x ~= "?" and x ~= "!" then
          staged_set[key] = path
        end
      end
    end
    i = i + 1
  end

  return {
    head_sha = head_sha,
    head_ref = head_ref,
    file_mode_tracked = file_mode_tracked,
    head_entries = head_entries,
    index_entries = index_entries,
    index_conflicts = index_conflicts,
    entries = entries,
    staged_paths = M.sorted_items(staged_set, true),
  },
    nil
end

local function verify_commit_in_git(root, sha, expected_parent)
  if not util.non_empty(sha) then
    return false
  end
  local verified = util.run_git(root, { "rev-parse", "--verify", sha .. "^{commit}" })
  if type(verified) ~= "string" or vim.trim(verified) ~= sha then
    return false
  end
  if expected_parent ~= nil then
    local parent = util.run_git(root, { "rev-parse", "--verify", sha .. "^1" })
    if type(parent) ~= "string" or vim.trim(parent) ~= expected_parent then
      return false
    end
  end
  return true
end

---@param ws_root string
---@param th table|nil
---@param step_id string
---@param step_revision integer
---@param baseline table|nil
---@param commit_message string
---@return table|nil
function M.inspect_existing_commit(ws_root, th, step_id, step_revision, baseline, commit_message)
  if baseline and type(baseline.committed_entry) == "table" then
    local prev = baseline.committed_entry
    if
      read_head_sha(ws_root) == prev.sha
      and verify_commit_in_git(ws_root, prev.sha, baseline.head_sha)
    then
      return vim.deepcopy(prev)
    end
  end

  if type(th) == "table" then
    for _, sc in ipairs(th.step_commits or {}) do
      if
        type(sc) == "table"
        and sc.step_id == step_id
        and sc.step_revision == step_revision
        and verify_commit_in_git(ws_root, sc.sha, nil)
      then
        return vim.deepcopy(sc)
      end
    end
  end

  -- Fallback when commit landed on HEAD before persistence failed and baseline lacks
  -- committed_entry.
  if baseline and baseline.head_sha then
    local cur_head = read_head_sha(ws_root)
    if cur_head and cur_head ~= baseline.head_sha then
      if verify_commit_in_git(ws_root, cur_head, baseline.head_sha) then
        local msg_out = util.run_git(ws_root, { "show", "-s", "--format=%B", cur_head })
        local cur_msg = type(msg_out) == "string" and vim.trim(msg_out) or ""
        local st_out = run_git_raw(ws_root, { "status", "--porcelain=v1", "-z", "-uall" })
        if cur_msg == vim.trim(commit_message) and st_out == "" then
          local files_out = run_git_raw(
            ws_root,
            { "diff-tree", "--no-commit-id", "--name-only", "-r", "-z", cur_head }
          )
          local files = {}
          local all_attributed = true
          for _, f in ipairs(vim.split(files_out or "", "\0", { plain = true })) do
            if f ~= "" then
              local rel = f:gsub("\\", "/")
              if
                not (baseline.attributed_writes and baseline.attributed_writes[M.path_key(rel)])
              then
                all_attributed = false
                break
              end
              table.insert(files, rel)
            end
          end
          if all_attributed and #files > 0 then
            table.sort(files)
            local subject = util.split_lines(commit_message)[1] or commit_message
            return {
              step_id = step_id,
              step_revision = step_revision,
              sha = cur_head,
              short_sha = cur_head:sub(1, 7),
              message = commit_message,
              subject = subject,
              files = files,
              committed_at = os.time(),
            }
          end
        end
      end
    end
  end

  return nil
end

local function hash_verified_blob(root, bytes)
  local out, err = run_git_raw(root, { "hash-object", "-w", "--stdin" }, { stdin = bytes })
  if not out then
    return nil, err
  end
  return vim.trim(out), nil
end

local function verify_candidate_tree(root, head_sha, tree_oid, verified_by_key)
  local actual_changes = {}
  if head_sha then
    local out, err =
      run_git_raw(root, { "diff-tree", "-r", "--no-renames", "--raw", "-z", head_sha, tree_oid })
    if not out then
      return false, "git diff-tree failed: " .. tostring(err)
    end
    local parts = vim.split(out, "\0", { plain = true })
    local i = 1
    while i <= #parts do
      local header = parts[i]
      if header ~= "" then
        local path = parts[i + 1]
        if not path or path == "" then
          return false, "malformed diff-tree output"
        end
        local _, new_mode, _, new_oid, status =
          header:match("^:(%S+)%s+(%S+)%s+(%S+)%s+(%S+)%s+(%S+)$")
        local rel = path:gsub("\\", "/")
        actual_changes[M.path_key(rel)] = {
          path = rel,
          mode = new_mode,
          oid = new_oid,
          status = status,
        }
        i = i + 2
      else
        i = i + 1
      end
    end
  else
    local out, err = run_git_raw(root, { "ls-tree", "-r", "-z", tree_oid })
    if not out then
      return false, "git ls-tree failed: " .. tostring(err)
    end
    for _, token in ipairs(vim.split(out, "\0", { plain = true })) do
      if token ~= "" then
        local meta, path = token:match("^([^\t]+)\t(.+)$")
        if meta and path then
          local mode, _, oid = meta:match("^(%S+)%s+(%S+)%s+(%S+)$")
          local rel = path:gsub("\\", "/")
          actual_changes[M.path_key(rel)] = {
            path = rel,
            mode = mode,
            oid = oid,
            status = "A",
          }
        end
      end
    end
  end

  for key, change in pairs(actual_changes) do
    local expected = verified_by_key[key]
    if not expected then
      return false, "unattributed path in candidate tree: " .. tostring(change.path)
    end
    if expected.exists then
      if
        change.status == "D"
        or change.mode ~= expected.git_mode
        or change.oid ~= expected.blob_oid
      then
        return false, "candidate tree object mismatch for path: " .. tostring(change.path)
      end
    elseif change.status ~= "D" then
      return false, "expected deletion in candidate tree for path: " .. tostring(change.path)
    end
  end

  for key, expected in pairs(verified_by_key) do
    if not actual_changes[key] then
      return false, "missing attributed path in candidate tree: " .. tostring(expected.path)
    end
  end

  return true, nil
end

local function apply_verified_to_index(root, verified_list, env)
  local removed = {}
  local info_chunks = {}
  local present_paths = {}

  for _, item in ipairs(verified_list) do
    if item.exists then
      table.insert(
        info_chunks,
        string.format("%s %s\t%s\0", item.git_mode, item.blob_oid, item.path)
      )
      table.insert(present_paths, item.path)
    else
      table.insert(removed, item.path)
    end
  end

  if #removed > 0 then
    local args = { "update-index", "--force-remove", "--" }
    vim.list_extend(args, removed)
    local _, rm_err = run_git_raw(root, args, { env = env })
    if rm_err then
      return false, rm_err
    end
  end

  if #info_chunks > 0 then
    local _, add_err = run_git_raw(
      root,
      { "update-index", "-z", "--index-info" },
      { env = env, stdin = table.concat(info_chunks) }
    )
    if add_err then
      return false, add_err
    end
  end

  if env == nil and #present_paths > 0 then
    local refresh_args = { "update-index", "-q", "--refresh", "--" }
    vim.list_extend(refresh_args, present_paths)
    run_git_raw(root, refresh_args)
  end

  return true, nil
end

---@param root string
---@param baseline table
---@param delta_paths string[]
---@param commit_message string
---@param pre_commit_recheck fun(verified_list: table[]): table|nil
---@return string|nil, table|nil
function M.build_and_commit_via_temp_index(
  root,
  baseline,
  delta_paths,
  commit_message,
  pre_commit_recheck
)
  local cur_index = M.read_index_entries(root)
  local verified_list = {}
  local verified_by_key = {}

  for _, path in ipairs(delta_paths) do
    local key = M.path_key(path)
    local expected = baseline.attributed_states and baseline.attributed_states[key] or nil
    local live = M.capture_path_state(
      root,
      path,
      baseline.file_mode_tracked,
      baseline.head_entries,
      cur_index,
      { include_bytes = true }
    )
    if not expected then
      return nil,
        M.commit_fail(
          "unknown_write_set",
          "Auto-commit refused: [unknown_write_set] missing attributed tool snapshot: " .. path,
          { unknown_paths = { path }, delta_paths = delta_paths }
        )
    end
    local drift = M.describe_state_drift(expected, live, baseline.file_mode_tracked)
    if drift then
      return nil,
        M.commit_fail(
          "external_modification_after_tool",
          string.format(
            "Auto-commit refused: [external_modification_after_tool] %s: %s",
            drift,
            path
          ),
          {
            blockers = {
              {
                reason = "external_modification_after_tool",
                detail = drift .. ": " .. path,
                path = path,
              },
            },
            delta_paths = delta_paths,
          }
        )
    end

    local blob_oid = nil
    if live.exists then
      if live.type ~= "file" or not live.git_mode then
        return nil,
          M.commit_fail(
            "external_change",
            "Auto-commit refused: [external_change] unsupported file type for commit: " .. path,
            {
              blockers = {
                {
                  reason = "external_change",
                  detail = "unsupported file type: " .. path,
                  path = path,
                },
              },
              delta_paths = delta_paths,
            }
          )
      end
      local oid, hash_err = hash_verified_blob(root, live.raw_bytes or "")
      if not oid then
        return nil,
          M.commit_fail(
            "git_stage_failed",
            "Failed to hash verified step object: " .. tostring(hash_err)
          )
      end
      blob_oid = oid
    end

    local verified = {
      path = path,
      exists = live.exists,
      git_mode = live.git_mode,
      blob_oid = blob_oid,
      state = live,
    }
    table.insert(verified_list, verified)
    verified_by_key[key] = verified
  end

  local temp_index = vim.fn.tempname() .. ".pide-index"
  pcall(uv.fs_unlink, temp_index)
  local temp_env = { GIT_INDEX_FILE = temp_index }

  local ok_run, sha_or_nil, fail_res = pcall(function()
    if baseline.head_sha then
      local _, rt_err = run_git_raw(root, { "read-tree", baseline.head_sha }, { env = temp_env })
      if rt_err then
        return nil,
          M.commit_fail("git_stage_failed", "Failed to seed temp git index: " .. tostring(rt_err))
      end
    end

    local ok_apply, apply_err = apply_verified_to_index(root, verified_list, temp_env)
    if not ok_apply then
      return nil,
        M.commit_fail(
          "git_stage_failed",
          "Failed to stage verified step objects into temp index: " .. tostring(apply_err)
        )
    end

    local tree_out, tree_err = run_git_raw(root, { "write-tree" }, { env = temp_env })
    if not tree_out then
      return nil,
        M.commit_fail("git_stage_failed", "Failed to write candidate tree: " .. tostring(tree_err))
    end
    local tree_oid = vim.trim(tree_out)

    local tree_ok, tree_verify_err =
      verify_candidate_tree(root, baseline.head_sha, tree_oid, verified_by_key)
    if not tree_ok then
      return nil,
        M.commit_fail("external_change", "Auto-commit refused: " .. tostring(tree_verify_err), {
          blockers = { { reason = "external_change", detail = tostring(tree_verify_err) } },
          delta_paths = delta_paths,
        })
    end

    local recheck_fail = pre_commit_recheck(verified_list)
    if recheck_fail then
      return nil, recheck_fail
    end

    local commit_args = { "commit-tree", tree_oid }
    if baseline.head_sha then
      table.insert(commit_args, "-p")
      table.insert(commit_args, baseline.head_sha)
    end
    table.insert(commit_args, "-m")
    table.insert(commit_args, commit_message)

    local commit_out, commit_err = run_git_raw(root, commit_args, { env = temp_env })
    if not commit_out then
      return nil,
        M.commit_fail("git_commit_failed", "Git commit-tree failed: " .. tostring(commit_err))
    end
    local new_sha = vim.trim(commit_out)

    -- Atomic CAS update on HEAD: fails safely if HEAD advanced concurrently.
    local _, ref_err = run_git_raw(root, { "update-ref", "HEAD", new_sha, baseline.head_sha or "" })
    if ref_err then
      return nil,
        M.commit_fail(
          "external_change",
          "Auto-commit refused: HEAD changed concurrently during commit: " .. tostring(ref_err)
        )
    end

    -- Sync ONLY the committed delta paths in the real index so git status stays clean.
    apply_verified_to_index(root, verified_list, nil)
    return new_sha, nil
  end)

  pcall(uv.fs_unlink, temp_index)
  if not ok_run then
    return nil, M.commit_fail("git_commit_failed", "Step commit error: " .. tostring(sha_or_nil))
  end
  return sha_or_nil, fail_res
end

return M
