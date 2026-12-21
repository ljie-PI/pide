--- Workspace git status, metadata persistence, active-task inspection, and archive lifecycle.
local util = require("pide.util")

local M = {}

M.WORKSPACE_META_PATH = "artifacts/workspace.json"

---@param ref string|nil
---@return string|nil
function M.symbolic_base_name(ref)
  if type(ref) ~= "string" then
    return nil
  end
  local trimmed = vim.trim(ref)
  if trimmed == "" or trimmed == "HEAD" then
    return nil
  end
  if #trimmed == 40 and trimmed:match("^[0-9a-fA-F]+$") then
    return nil
  end
  return trimmed
end

---@param ws table|nil
---@return boolean
function M.is_read_only(ws)
  return type(ws) ~= "table"
    or ws.read_only == true
    or not ws.store
    or ws.store.read_only == true
    or ws.store.closed == true
end

local META_KEYS = {
  "kind",
  "name",
  "branch",
  "base_ref",
  "base_name",
  "initial_prompt",
  "archived",
  "archived_at",
  "settled",
  "settled_at",
  "settled_reason",
  "settled_pr_key",
}

---@param meta any
---@return boolean, string|nil
function M.validate_meta_version(meta)
  if not util.is_json_object(meta) then
    return false,
      string.format("corrupt metadata in %s: expected JSON object", M.WORKSPACE_META_PATH)
  end
  if meta.version ~= nil and meta.version ~= 1 then
    return false,
      string.format(
        "unsupported metadata version in %s: %s",
        M.WORKSPACE_META_PATH,
        tostring(meta.version)
      )
  end
  return true, nil
end

---@param ws table
---@param fields? string[]
---@return boolean, string|nil
function M.persist_meta(ws, fields)
  if M.is_read_only(ws) then
    return false, "read_only"
  end
  local existing, read_err, status = ws.store:read_json(M.WORKSPACE_META_PATH, nil)
  if read_err then
    return false, read_err
  end
  local all = {
    kind = ws.kind,
    name = ws.name,
    branch = ws.branch,
    base_ref = ws.base_ref,
    base_name = ws.base_name,
    initial_prompt = ws.initial_prompt,
    archived = ws.archived == true,
    archived_at = ws.archived_at,
    settled = ws.settled == true,
    settled_at = ws.settled_at,
    settled_reason = ws.settled_reason,
    settled_pr_key = ws.settled_pr_key,
  }
  if status == "missing" then
    return ws.store:write_json(M.WORKSPACE_META_PATH, all)
  end
  local valid, val_err = M.validate_meta_version(existing)
  if not valid then
    return false, val_err
  end
  local keys = type(fields) == "table" and fields or META_KEYS
  for _, key in ipairs(keys) do
    existing[key] = all[key]
  end
  return ws.store:write_json(M.WORKSPACE_META_PATH, existing)
end

local function resolve_valid_ref(root, ref)
  if type(ref) ~= "string" or vim.trim(ref) == "" then
    return nil
  end
  local out = util.run_git(root, { "rev-parse", "--verify", ref .. "^{commit}" })
  if not out then
    return nil
  end
  return ref
end

local function resolve_upstream(root)
  local out =
    util.run_git(root, { "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}" })
  if not out then
    return nil
  end
  local trimmed = vim.trim(out)
  return trimmed ~= "" and trimmed or nil
end

local function unquote_porcelain_path(raw)
  local s = raw
  if #s >= 2 and s:sub(1, 1) == '"' and s:sub(-1) == '"' then
    s = s:sub(2, -2)
    s = s:gsub('\\([\\"tnr])', function(c)
      if c == "t" then
        return "\t"
      end
      if c == "n" then
        return "\n"
      end
      if c == "r" then
        return "\r"
      end
      return c
    end)
  end
  s = s:gsub("\\", "/")
  return util.non_empty(s)
end

local function find_closing_quote(s, start_idx)
  local i = start_idx + 1
  local len = #s
  while i <= len do
    local ch = s:sub(i, i)
    if ch == "\\" then
      i = i + 2
    elseif ch == '"' then
      return i
    else
      i = i + 1
    end
  end
  return nil
end

local function split_porcelain_rename(raw)
  if raw:sub(1, 1) == '"' then
    local close_idx = find_closing_quote(raw, 1)
    if close_idx and raw:sub(close_idx + 1, close_idx + 4) == " -> " then
      return raw:sub(1, close_idx), raw:sub(close_idx + 5)
    end
  end
  local sep_s, sep_e = raw:find(" -> ", 1, true)
  if sep_s then
    return raw:sub(1, sep_s - 1), raw:sub(sep_e + 1)
  end
  return nil, raw
end

---@class PideGitChangeEntry
---@field code string
---@field x string
---@field y string
---@field path string
---@field orig_path string|nil
---@field untracked boolean
---@field staged boolean
---@field unstaged boolean

---@param porcelain_out string
---@return PideGitChangeEntry[], integer, integer, integer
function M.parse_porcelain_changes(porcelain_out)
  local changes = {}
  local staged = 0
  local unstaged = 0
  local untracked = 0

  for line in (porcelain_out or ""):gmatch("[^\r\n]+") do
    if #line >= 4 then
      local code = line:sub(1, 2)
      local x = code:sub(1, 1)
      local y = code:sub(2, 2)
      if not (x == "!" and y == "!") then
        local raw = line:sub(4)
        local orig_path = nil
        local path
        if x == "R" or x == "C" or y == "R" or y == "C" then
          local old_raw, new_raw = split_porcelain_rename(raw)
          orig_path = old_raw and unquote_porcelain_path(old_raw) or nil
          path = unquote_porcelain_path(new_raw)
        else
          path = unquote_porcelain_path(raw)
        end
        if path then
          local is_untracked = x == "?" and y == "?"
          local is_staged = not is_untracked and x ~= " "
          local is_unstaged = not is_untracked and y ~= " "
          if is_untracked then
            untracked = untracked + 1
          else
            if is_staged then
              staged = staged + 1
            end
            if is_unstaged then
              unstaged = unstaged + 1
            end
          end
          table.insert(changes, {
            code = code,
            x = x,
            y = y,
            path = path,
            orig_path = orig_path,
            untracked = is_untracked,
            staged = is_staged,
            unstaged = is_unstaged,
          })
        end
      end
    end
  end

  return changes, staged, unstaged, untracked
end

---@param ws table
---@return PideGitChangeEntry[]|nil, string|nil
function M.list_git_changes(ws)
  local porcelain_out, porcelain_err =
    util.run_git(ws.root, { "-c", "core.quotepath=false", "status", "--porcelain=v1", "-uall" })
  if not porcelain_out then
    return nil, "git status failed: " .. tostring(porcelain_err or "unknown error")
  end
  local changes = M.parse_porcelain_changes(porcelain_out)
  return changes, nil
end

---@param ws table
---@return table|nil, string|nil
function M.compute_git_status(ws)
  local branch_out, branch_err = util.run_git(ws.root, { "rev-parse", "--abbrev-ref", "HEAD" })
  local branch
  if branch_out then
    branch = vim.trim(branch_out)
  else
    local sym_out = util.run_git(ws.root, { "symbolic-ref", "--short", "HEAD" })
    if not sym_out then
      return nil, branch_err
    end
    branch = vim.trim(sym_out)
  end
  ws.branch = branch

  local porcelain_out, porcelain_err =
    util.run_git(ws.root, { "-c", "core.quotepath=false", "status", "--porcelain" })
  if not porcelain_out then
    return nil, porcelain_err
  end
  local changes, staged, unstaged, untracked = M.parse_porcelain_changes(porcelain_out)

  local compare_ref = resolve_valid_ref(ws.root, ws.base_name)
  if not compare_ref then
    local upstream = resolve_upstream(ws.root)
    if upstream then
      compare_ref = resolve_valid_ref(ws.root, upstream)
    end
  end
  if not compare_ref then
    compare_ref = resolve_valid_ref(ws.root, ws.base_ref)
  end

  local ahead, behind = 0, 0
  if compare_ref then
    local count_out =
      util.run_git(ws.root, { "rev-list", "--left-right", "--count", compare_ref .. "...HEAD" })
    if count_out then
      local b_str, a_str = count_out:match("(%d+)%s+(%d+)")
      behind = tonumber(b_str) or 0
      ahead = tonumber(a_str) or 0
    end
  end

  return {
    branch = branch,
    base_ref = compare_ref,
    ahead = ahead,
    behind = behind,
    dirty = (staged + unstaged + untracked) > 0,
    staged = staged,
    unstaged = unstaged,
    untracked = untracked,
    changes = changes,
  },
    nil
end

---@param ws table
---@return table|nil, string|nil
function M.get_status(ws)
  local st, err = M.compute_git_status(ws)
  if not st then
    return nil, err
  end
  return {
    branch = st.branch,
    base_ref = st.base_ref,
    ahead = st.ahead,
    behind = st.behind,
    dirty = st.dirty,
    staged = st.staged,
    unstaged = st.unstaged,
    untracked = st.untracked,
  },
    nil
end

local function filter_running_threads(items)
  local out = {}
  if type(items) ~= "table" then
    return out
  end
  for _, th in ipairs(items) do
    if type(th) == "table" and (th.status == "running" or th.status == "needs_input") then
      table.insert(out, th)
    end
  end
  return out
end

---@param ws table
---@param providers table
---@return table
function M.preview_archive(ws, providers)
  local threads = {}
  local subagents = {}
  local background = {}
  local query_failed = false
  local query_errors = {}

  if type(providers.active_tasks) == "function" then
    local ok, res = pcall(providers.active_tasks, ws.id)
    if not ok or type(res) ~= "table" then
      query_failed = true
      table.insert(query_errors, ok and "invalid active tasks provider response" or tostring(res))
    else
      threads = type(res.threads) == "table" and res.threads or {}
      subagents = type(res.subagents) == "table" and res.subagents or {}
      background = type(res.background) == "table" and res.background or {}
      if
        res.query_failed == true
        or res.thread_state == "load_failed"
        or res.thread_state == "unloaded"
      then
        query_failed = true
        if type(res.query_errors) == "table" and #res.query_errors > 0 then
          for _, msg in ipairs(res.query_errors) do
            table.insert(query_errors, tostring(msg))
          end
        else
          table.insert(query_errors, "thread status: " .. tostring(res.thread_state or "failed"))
        end
      end
    end
  elseif type(providers.thread_status) == "function" then
    local ok, res = pcall(providers.thread_status, ws.id)
    if not ok or type(res) ~= "table" then
      query_failed = true
      table.insert(query_errors, ok and "invalid thread status provider response" or tostring(res))
    elseif type(res.state) == "string" then
      if res.state == "load_failed" or res.state == "unloaded" then
        query_failed = true
        table.insert(query_errors, tostring(res.error or ("thread status: " .. res.state)))
      else
        threads = filter_running_threads(res.active)
      end
    else
      threads = filter_running_threads(res)
    end
  else
    local persisted = providers.persisted_threads(ws)
    if type(persisted) == "table" and persisted.state == "load_failed" then
      query_failed = true
      table.insert(query_errors, tostring(persisted.error or "failed to read threads.json"))
    elseif type(persisted) == "table" and type(persisted.active) == "table" then
      threads = filter_running_threads(persisted.active)
    else
      threads = filter_running_threads(persisted)
    end
  end

  local has_active = (#threads > 0) or (#subagents > 0) or (#background > 0)
  return {
    ws = ws,
    threads = threads,
    subagents = subagents,
    background = background,
    has_active = has_active,
    query_failed = query_failed,
    query_errors = query_errors,
  }
end

---@param preview table
---@return string
function M.format_active_tasks_summary(preview)
  local parts = {}
  if #(preview.threads or {}) > 0 then
    table.insert(parts, string.format("%d thread(s)", #preview.threads))
  end
  if #(preview.subagents or {}) > 0 then
    table.insert(parts, string.format("%d subagent(s)", #preview.subagents))
  end
  if #(preview.background or {}) > 0 then
    table.insert(parts, string.format("%d background command(s)", #preview.background))
  end
  if preview.query_failed then
    local detail = type(preview.query_errors) == "table"
        and #preview.query_errors > 0
        and table.concat(preview.query_errors, "; ")
      or "load failed"
    if #parts > 0 then
      return table.concat(parts, ", ") .. "; status unavailable (" .. detail .. ")"
    end
    return "active task status unavailable (" .. detail .. ")"
  end
  if #parts == 0 then
    return "no active tasks"
  end
  return table.concat(parts, ", ")
end

---@param ws table
---@param new_name string
---@param emit fun(ev: table)
---@return table|nil, string|nil
function M.rename(ws, new_name, emit)
  local trimmed = type(new_name) == "string" and vim.trim(new_name) or ""
  if trimmed == "" then
    return nil, "workspace name must be non-empty"
  end
  if M.is_read_only(ws) then
    return nil, "read_only"
  end

  local old_name = ws.name
  ws.name = trimmed
  local ok, write_err = M.persist_meta(ws, { "name" })
  if not ok then
    ws.name = old_name
    return nil, write_err
  end

  emit({
    type = "workspace_renamed",
    ws_id = ws.id,
    old_name = old_name,
    name = trimmed,
  })
  return ws, nil
end

---@param ws table
---@param opts? { force?: boolean }
---@param preview table
---@param hide_tab fun(ws: table)
---@param emit fun(ev: table)
---@return table|nil, string|nil, table
function M.archive(ws, opts, preview, hide_tab, emit)
  opts = opts or {}
  if M.is_read_only(ws) then
    return nil, "read_only", preview
  end
  if ws.archived then
    return ws, nil, preview
  end
  if (preview.has_active or preview.query_failed) and opts.force ~= true then
    local msg
    if preview.has_active then
      msg = string.format(
        "workspace %q has active tasks (%s); pass force = true to archive anyway",
        ws.name,
        M.format_active_tasks_summary(preview)
      )
    else
      msg = string.format(
        "workspace %q %s; pass force = true to archive anyway",
        ws.name,
        M.format_active_tasks_summary(preview)
      )
    end
    return nil, msg, preview
  end

  local prev_archived = ws.archived
  local prev_archived_at = ws.archived_at
  local prev_active = ws.active
  ws.archived = true
  ws.archived_at = os.time()
  ws.active = false

  local ok, write_err = M.persist_meta(ws, { "archived", "archived_at" })
  if not ok then
    ws.archived = prev_archived
    ws.archived_at = prev_archived_at
    ws.active = prev_active
    return nil, write_err, preview
  end

  hide_tab(ws)
  emit({
    type = "workspace_archived",
    ws_id = ws.id,
  })
  return ws, nil, preview
end

---@param ws table
---@param emit fun(ev: table)
---@return table|nil, string|nil
function M.restore_archived(ws, emit)
  if not ws.archived then
    return nil, "workspace is not archived: " .. tostring(ws.id)
  end
  if M.is_read_only(ws) then
    return nil, "read_only"
  end

  local prev_archived = ws.archived
  local prev_archived_at = ws.archived_at
  ws.archived = false
  ws.archived_at = nil
  local ok, write_err = M.persist_meta(ws, { "archived", "archived_at" })
  if not ok then
    ws.archived = prev_archived
    ws.archived_at = prev_archived_at
    return nil, write_err
  end

  emit({
    type = "workspace_restored",
    ws_id = ws.id,
  })
  return ws, nil
end

return M
