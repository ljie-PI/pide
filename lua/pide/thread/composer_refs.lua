--- Structured Composer context refs, UTF-8-safe budgets, and unified frozen snapshots.
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local uv = vim.uv

M.PER_REF_BUDGET_BYTES = 4096
M.TOTAL_BUDGET_BYTES = 12288

local EXPANDABLE_KINDS = {
  file = true,
  buffer = true,
  diagnostics = true,
  git_diff = true,
}

local VALID_KINDS = {
  file = true,
  buffer = true,
  diagnostics = true,
  git_diff = true,
  comment = true,
  selection = true,
  legacy = true,
}

local VALID_DIFF_SCOPES = {
  working_tree = true,
  staged = true,
  unstaged = true,
  file = true,
}

local SEVERITY_LABELS = {
  [vim.diagnostic.severity.ERROR] = "ERROR",
  [vim.diagnostic.severity.WARN] = "WARN",
  [vim.diagnostic.severity.INFO] = "INFO",
  [vim.diagnostic.severity.HINT] = "HINT",
}

local CONTEXT_OPEN = '<pide-context version="1">'
local CONTEXT_CLOSE = "</pide-context>"
local SUMMARY_PREFIX = "pide-context-summary: "

local function utf8_char_len(lead_byte)
  if lead_byte < 0x80 then
    return 1
  end
  if lead_byte >= 0xC0 and lead_byte <= 0xDF then
    return 2
  end
  if lead_byte >= 0xE0 and lead_byte <= 0xEF then
    return 3
  end
  if lead_byte >= 0xF0 and lead_byte <= 0xF7 then
    return 4
  end
  return 1
end

local function is_utf8_cont(b)
  return b ~= nil and b >= 0x80 and b <= 0xBF
end

--- Truncate a UTF-8 string to at most `max_bytes` bytes without splitting a codepoint.
---@param str string|nil
---@param max_bytes integer
---@return string truncated, boolean was_truncated
function M.truncate_utf8_bytes(str, max_bytes)
  local s = type(str) == "string" and str or ""
  if #s <= max_bytes then
    return s, false
  end
  if max_bytes <= 0 then
    return "", #s > 0
  end
  local cut = max_bytes
  local start = cut
  while start > 1 and is_utf8_cont(s:byte(start)) and (cut - start) < 3 do
    start = start - 1
  end
  local lead = s:byte(start)
  local expected = utf8_char_len(lead)
  if start + expected - 1 > cut then
    cut = start - 1
  end
  return s:sub(1, cut), true
end

local function escape_context_text(text)
  return (tostring(text or ""):gsub("</pide%-context>", "<\\/pide-context>"))
end

local EXCLUDED_SEGMENTS = {
  [".git"] = true,
  [".pide"] = true,
}

---@param n any
---@return string
function M.format_bytes(n)
  local val = math.max(0, tonumber(n) or 0)
  if val >= 1024 then
    return string.format("%.1f KiB", val / 1024)
  end
  return string.format("%d B", val)
end

---@param rel_path any
---@return boolean
function M.is_excluded_workspace_path(rel_path)
  if type(rel_path) ~= "string" then
    return false
  end
  local is_win = util.is_windows()
  for seg in rel_path:gsub("\\", "/"):gmatch("[^/]+") do
    local key = is_win and seg:lower() or seg
    if EXCLUDED_SEGMENTS[key] then
      return true
    end
  end
  return false
end

local function sha256_or_nil(text)
  if type(text) ~= "string" then
    return nil
  end
  return vim.fn.sha256(text)
end

---@param ref any
---@return boolean
function M.is_expandable(ref)
  return type(ref) == "table" and EXPANDABLE_KINDS[ref.kind] == true
end

---@param ref any
---@return string
function M.ref_key(ref)
  if type(ref) == "string" then
    return "str:" .. ref
  end
  if type(ref) ~= "table" then
    return "other:" .. tostring(ref)
  end
  if util.non_empty(ref.source_id) then
    return ref.source_id
  end
  local kind = util.non_empty(ref.kind) or "legacy"
  local ident = util.non_empty(ref.path)
    or (ref.bufnr ~= nil and ("buf:" .. tostring(ref.bufnr)))
    or util.non_empty(ref.scope)
    or util.non_empty(ref.label)
    or ""
  return kind .. ":" .. ident
end

---@param ref any
---@param opts? { persist?: boolean }
---@return string|table|nil
function M.clone(ref, opts)
  opts = opts or {}
  if type(ref) == "string" then
    return ref ~= "" and ref or nil
  end
  if type(ref) ~= "table" then
    return nil
  end
  local copy = {
    kind = ref.kind,
    ws_id = util.non_empty(ref.ws_id),
    source_id = util.non_empty(ref.source_id),
    path = util.non_empty(ref.path),
    label = util.non_empty(ref.label),
    scope = util.non_empty(ref.scope),
    modified = ref.modified == true or nil,
    selected_hash = util.non_empty(ref.selected_hash),
    selected_changedtick = type(ref.selected_changedtick) == "number" and ref.selected_changedtick
      or nil,
    added_at = type(ref.added_at) == "number" and ref.added_at or nil,
  }
  if not opts.persist then
    if type(ref.bufnr) == "number" then
      copy.bufnr = ref.bufnr
    end
    if type(ref.content) == "string" then
      copy.content = ref.content
    end
    if type(ref.diagnostics) == "table" then
      copy.diagnostics = vim.deepcopy(ref.diagnostics)
    end
    if ref.live == true then
      copy.live = true
    end
  end
  return copy
end

---@param list any
---@param opts? { persist?: boolean }
---@return (string|table)[]
function M.clone_list(list, opts)
  local out = {}
  if type(list) ~= "table" then
    return out
  end
  for _, item in ipairs(list) do
    local cloned = M.clone(item, opts)
    if cloned ~= nil then
      table.insert(out, cloned)
    end
  end
  return out
end

---@param diags table[]|nil
---@return string
function M.format_diagnostics(diags)
  if type(diags) ~= "table" or #diags == 0 then
    return ""
  end
  local normalized = {}
  for _, d in ipairs(diags) do
    if type(d) == "table" then
      local sev = type(d.severity) == "string" and d.severity:upper()
        or SEVERITY_LABELS[d.severity]
        or "INFO"
      local lnum = tonumber(d.lnum) or 1
      local col = tonumber(d.col) or 1
      local path = util.non_empty(d.path) or "[No Name]"
      local msg = tostring(d.message or ""):gsub("\r\n", "\n"):gsub("\n+", " ")
      local src = util.non_empty(d.source)
      local code = d.code ~= nil and tostring(d.code) or nil
      table.insert(normalized, {
        path = path,
        lnum = lnum,
        col = col,
        severity = sev,
        sev_rank = type(d.severity) == "number" and d.severity or 9,
        source = src,
        code = code,
        message = msg,
      })
    end
  end
  table.sort(normalized, function(a, b)
    if a.path ~= b.path then
      return a.path < b.path
    end
    if a.lnum ~= b.lnum then
      return a.lnum < b.lnum
    end
    if a.col ~= b.col then
      return a.col < b.col
    end
    if a.sev_rank ~= b.sev_rank then
      return a.sev_rank < b.sev_rank
    end
    return a.message < b.message
  end)
  local lines = {}
  for _, item in ipairs(normalized) do
    local suffix = ""
    if item.source and item.code then
      suffix = string.format(" (%s:%s)", item.source, item.code)
    elseif item.source then
      suffix = string.format(" (%s)", item.source)
    elseif item.code then
      suffix = string.format(" (%s)", item.code)
    end
    table.insert(
      lines,
      string.format(
        "%s:%d:%d [%s] %s%s",
        item.path,
        item.lnum,
        item.col,
        item.severity,
        item.message,
        suffix
      )
    )
  end
  return table.concat(lines, "\n")
end

local function read_git_diff(ws_root, scope, rel_path)
  local args
  if scope == "staged" then
    args = { "diff", "--cached" }
    if rel_path then
      table.insert(args, "--")
      table.insert(args, rel_path)
    end
    return util.run_git(ws_root, args)
  end
  if scope == "unstaged" then
    args = { "diff" }
    if rel_path then
      table.insert(args, "--")
      table.insert(args, rel_path)
    end
    return util.run_git(ws_root, args)
  end
  local has_head = util.run_git(ws_root, { "rev-parse", "--verify", "HEAD" }) ~= nil
  if scope == "file" then
    if not rel_path then
      return nil, "git_diff file scope requires path"
    end
    args = has_head and { "diff", "HEAD", "--", rel_path } or { "diff", "--", rel_path }
    return util.run_git(ws_root, args)
  end
  -- working_tree default: diff against HEAD when available, else unstaged + staged fallback.
  if has_head then
    return util.run_git(ws_root, { "diff", "HEAD" })
  end
  local unstaged, err1 = util.run_git(ws_root, { "diff" })
  local staged, err2 = util.run_git(ws_root, { "diff", "--cached" })
  if not unstaged and not staged then
    return nil, err1 or err2 or "git diff failed"
  end
  local parts = {}
  if staged and staged ~= "" then
    table.insert(parts, staged)
  end
  if unstaged and unstaged ~= "" then
    table.insert(parts, unstaged)
  end
  return table.concat(parts, "\n"), nil
end

---@param ws table|nil
---@param target_bufnr? integer
---@return table[]
function M.collect_diagnostics(ws, target_bufnr)
  local items = {}
  local raw = target_bufnr ~= nil and vim.diagnostic.get(target_bufnr) or vim.diagnostic.get()
  for _, d in ipairs(raw or {}) do
    local b = d.bufnr
    if b and vim.api.nvim_buf_is_valid(b) and vim.bo[b].buftype == "" then
      local name = vim.api.nvim_buf_get_name(b)
      local rel = nil
      if name ~= "" and ws then
        rel = workspace.relative_path(ws.root, name)
      end
      if rel ~= nil or (target_bufnr ~= nil and name == "") then
        table.insert(items, {
          bufnr = b,
          path = rel or ("[No Name] #" .. tostring(b)),
          lnum = (d.lnum or 0) + 1,
          col = (d.col or 0) + 1,
          severity = d.severity,
          source = d.source,
          code = d.code,
          message = d.message,
        })
      end
    end
  end
  return items
end

local function validate_workspace_path(ws, raw_path)
  if type(raw_path) ~= "string" or vim.trim(raw_path) == "" then
    return nil, "path is required"
  end
  local rel = workspace.relative_path(ws.root, raw_path)
  if not rel then
    local other = util.is_abs_path(raw_path) and workspace.find_workspace_for_path(raw_path) or nil
    if other and other.id ~= ws.id then
      return nil, "ref belongs to a different workspace"
    end
    return nil, "path is outside thread workspace"
  end
  return rel, nil
end

local function normalize_file_ref(spec, ws, now)
  local rel, path_err = validate_workspace_path(ws, spec.path)
  if not rel then
    return nil, path_err
  end
  if M.is_excluded_workspace_path(rel) then
    return nil, "excluded workspace path: " .. rel
  end
  local abs = ws.root .. "/" .. rel
  local st = uv.fs_stat(abs)
  if not st or st.type ~= "file" then
    return nil, "file not found: " .. rel
  end
  local raw, read_err = workspace.read_file(abs)
  if raw == nil then
    return nil, read_err or ("failed to read file: " .. rel)
  end
  return {
    kind = "file",
    ws_id = ws.id,
    source_id = "file:" .. rel,
    path = rel,
    label = util.non_empty(spec.label) or rel,
    selected_hash = util.non_empty(spec.selected_hash) or sha256_or_nil(raw),
    added_at = now,
  },
    nil
end

local function normalize_buffer_ref(spec, ws, now)
  local bufnr = type(spec.bufnr) == "number" and spec.bufnr or nil
  local rel = nil
  local content = type(spec.content) == "string" and spec.content or nil
  local modified = spec.modified == true
  local changedtick = type(spec.selected_changedtick) == "number" and spec.selected_changedtick
    or (type(spec.changedtick) == "number" and spec.changedtick or nil)

  if bufnr ~= nil then
    if not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then
      return nil, "buffer is not valid or loaded: " .. tostring(bufnr)
    end
    if vim.bo[bufnr].buftype ~= "" then
      return nil, "buffer is not a normal buffer"
    end
    local bname = vim.api.nvim_buf_get_name(bufnr)
    if bname ~= "" then
      local r, p_err = validate_workspace_path(ws, bname)
      if not r then
        return nil, p_err
      end
      rel = r
    end
    if content == nil then
      content = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
    end
    if spec.modified == nil then
      modified = vim.bo[bufnr].modified == true
    end
    if changedtick == nil then
      changedtick = vim.api.nvim_buf_get_changedtick(bufnr)
    end
  elseif util.non_empty(spec.path) then
    local r, p_err = validate_workspace_path(ws, spec.path)
    if not r then
      return nil, p_err
    end
    rel = r
  end

  if bufnr == nil and rel == nil and content == nil then
    return nil, "buffer ref requires bufnr, path, or content"
  end

  local source_id = util.non_empty(spec.source_id)
    or (rel and ("buffer:" .. rel) or ("buffer:#" .. tostring(bufnr or "unnamed")))
  local label = util.non_empty(spec.label)
    or rel
    or (bufnr and ("[No Name] #" .. tostring(bufnr)) or "[Buffer]")
  return {
    kind = "buffer",
    ws_id = ws.id,
    source_id = source_id,
    path = rel,
    bufnr = bufnr,
    label = label,
    modified = modified or nil,
    content = content,
    selected_hash = util.non_empty(spec.selected_hash) or sha256_or_nil(content),
    selected_changedtick = changedtick,
    added_at = now,
  },
    nil
end

local function normalize_diagnostics_ref(spec, ws, now)
  local bufnr = type(spec.bufnr) == "number" and spec.bufnr or nil
  local scope = util.non_empty(spec.scope) or (bufnr and "buffer" or "workspace")
  local rel = nil
  if bufnr ~= nil then
    if not vim.api.nvim_buf_is_valid(bufnr) then
      return nil, "diagnostics buffer is not valid: " .. tostring(bufnr)
    end
    local bname = vim.api.nvim_buf_get_name(bufnr)
    if bname ~= "" then
      local r, p_err = validate_workspace_path(ws, bname)
      if not r then
        return nil, p_err
      end
      rel = r
    end
  elseif util.non_empty(spec.path) then
    local r, p_err = validate_workspace_path(ws, spec.path)
    if not r then
      return nil, p_err
    end
    rel = r
  end
  local diags = type(spec.diagnostics) == "table" and vim.deepcopy(spec.diagnostics) or nil
  local formatted = type(spec.content) == "string" and spec.content
    or (diags and M.format_diagnostics(diags) or nil)
  if formatted == nil then
    diags = M.collect_diagnostics(ws, bufnr)
    formatted = M.format_diagnostics(diags)
  end
  local source_id = util.non_empty(spec.source_id)
    or (
      rel and ("diagnostics:" .. rel)
      or (bufnr and ("diagnostics:#" .. tostring(bufnr)) or "diagnostics:workspace")
    )
  local label = util.non_empty(spec.label)
    or (
      rel and ("diagnostics:" .. rel)
      or (bufnr and ("diagnostics:#" .. tostring(bufnr)) or "workspace diagnostics")
    )
  return {
    kind = "diagnostics",
    ws_id = ws.id,
    source_id = source_id,
    scope = scope,
    path = rel,
    bufnr = bufnr,
    label = label,
    diagnostics = diags,
    content = formatted,
    live = spec.live == true or nil,
    selected_hash = util.non_empty(spec.selected_hash) or sha256_or_nil(formatted),
    added_at = now,
  },
    nil
end

local function normalize_git_diff_ref(spec, ws, now)
  local scope = util.non_empty(spec.scope)
    or (util.non_empty(spec.path) and "file" or "working_tree")
  if not VALID_DIFF_SCOPES[scope] then
    return nil, "invalid git_diff scope: " .. tostring(scope)
  end
  local rel = nil
  if scope == "file" or util.non_empty(spec.path) then
    local r, p_err = validate_workspace_path(ws, spec.path)
    if not r then
      return nil, p_err
    end
    rel = r
  end
  local diff_text = type(spec.content) == "string" and spec.content or nil
  if diff_text == nil then
    local out, git_err = read_git_diff(ws.root, scope, rel)
    if not out then
      return nil, git_err or "git diff failed"
    end
    diff_text = out
  end
  local source_id = util.non_empty(spec.source_id)
    or (rel and ("git_diff:" .. scope .. ":" .. rel) or ("git_diff:" .. scope))
  local label = util.non_empty(spec.label)
    or (rel and ("git diff " .. rel) or ("git diff (" .. scope .. ")"))
  return {
    kind = "git_diff",
    ws_id = ws.id,
    source_id = source_id,
    scope = scope,
    path = rel,
    label = label,
    selected_hash = util.non_empty(spec.selected_hash) or sha256_or_nil(diff_text),
    added_at = now,
  },
    nil
end

local function normalize_passthrough_ref(spec, ws, kind, now)
  local source_id = util.non_empty(spec.source_id)
    or (
      kind
      .. ":"
      .. (util.non_empty(spec.path) or util.non_empty(spec.label) or util.unique_token())
    )
  return {
    kind = kind,
    ws_id = ws.id,
    source_id = source_id,
    path = util.non_empty(spec.path),
    label = util.non_empty(spec.label) or util.non_empty(spec.path) or source_id,
    added_at = now,
  },
    nil
end

---@param spec string|table
---@param ws table
---@return string|table|nil, string|nil
function M.normalize(spec, ws)
  if type(spec) == "string" then
    local trimmed = vim.trim(spec)
    if trimmed == "" then
      return nil, "ref cannot be empty"
    end
    return trimmed, nil
  end
  if type(spec) ~= "table" then
    return nil, "invalid ref specification"
  end
  if not ws or type(ws.root) ~= "string" then
    return nil, "invalid workspace"
  end

  local kind = util.non_empty(spec.kind)
  if not kind or not VALID_KINDS[kind] then
    return nil, "invalid ref kind: " .. tostring(spec.kind)
  end

  if util.non_empty(spec.ws_id) and spec.ws_id ~= ws.id then
    return nil, "ref belongs to a different workspace"
  end

  local now = type(spec.added_at) == "number" and spec.added_at or os.time()
  if kind == "file" then
    return normalize_file_ref(spec, ws, now)
  end
  if kind == "buffer" then
    return normalize_buffer_ref(spec, ws, now)
  end
  if kind == "diagnostics" then
    return normalize_diagnostics_ref(spec, ws, now)
  end
  if kind == "git_diff" then
    return normalize_git_diff_ref(spec, ws, now)
  end
  return normalize_passthrough_ref(spec, ws, kind, now)
end

---@param list (string|table)[]
---@param spec string|table
---@param ws table
---@return string|table|nil ref, boolean changed, string|nil err
function M.add(list, spec, ws)
  local norm, err = M.normalize(spec, ws)
  if not norm then
    return nil, false, err
  end
  local key = M.ref_key(norm)
  for i, existing in ipairs(list) do
    if M.ref_key(existing) == key then
      if type(norm) == "table" then
        list[i] = norm
        return M.clone(norm), true, nil
      end
      return existing, false, nil
    end
  end
  table.insert(list, norm)
  return M.clone(norm), true, nil
end

---@param list (string|table)[]|nil
---@param index_or_key integer|string
---@return string|table|nil removed, string|nil err
function M.remove(list, index_or_key)
  if type(list) ~= "table" then
    return nil, "ref not found"
  end
  local idx = nil
  if type(index_or_key) == "number" then
    idx = index_or_key
  elseif type(index_or_key) == "string" and index_or_key ~= "" then
    for i, item in ipairs(list) do
      if
        M.ref_key(item) == index_or_key
        or item == index_or_key
        or (
          type(item) == "table"
          and (
            item.source_id == index_or_key
            or item.path == index_or_key
            or item.label == index_or_key
          )
        )
      then
        idx = i
        break
      end
    end
  end
  if not idx or not list[idx] then
    return nil, "ref not found"
  end
  return table.remove(list, idx), nil
end

---@param existing (string|table)[]|nil
---@param additions (string|table)[]|nil
---@return (string|table)[]
function M.merge_dedup(existing, additions)
  local seen = {}
  local out = {}
  for _, list in ipairs({ existing or {}, additions or {} }) do
    for _, ref in ipairs(list) do
      local cloned = M.clone(ref)
      if cloned ~= nil then
        local key = M.ref_key(cloned)
        if not seen[key] then
          seen[key] = true
          table.insert(out, cloned)
        end
      end
    end
  end
  return out
end

local function mark_entry_status(entry, status, reason)
  entry.status = status
  if status == "invalid" then
    entry.invalid = true
    entry.stale = false
  elseif status == "stale" then
    entry.stale = true
    entry.invalid = false
  elseif status == "changed" then
    entry.changed = true
  end
  if reason ~= nil then
    entry.reason = reason
  end
  return entry
end

local function mark_omitted(entry, total_budget)
  entry.omitted = true
  entry.status = "omitted"
  entry.reason = string.format("total context budget (%s) exhausted", M.format_bytes(total_budget))
  entry.content = ""
  entry.included_bytes = 0
  return entry
end

local function resolve_file_entry(base, ref, ws)
  local rel, p_err = validate_workspace_path(ws, ref.path)
  if not rel then
    return mark_entry_status(base, "invalid", p_err)
  end
  base.path = rel
  if M.is_excluded_workspace_path(rel) then
    return mark_entry_status(base, "invalid", "excluded workspace path")
  end
  local abs = ws.root .. "/" .. rel
  local st = uv.fs_stat(abs)
  if not st or st.type ~= "file" then
    return mark_entry_status(base, "stale", "file not found")
  end
  local raw, read_err = workspace.read_file(abs)
  if raw == nil then
    return mark_entry_status(base, "stale", read_err or "file unreadable")
  end
  local cur_hash = sha256_or_nil(raw)
  if util.non_empty(ref.selected_hash) and cur_hash ~= ref.selected_hash then
    mark_entry_status(base, "changed")
  end
  base.content = raw
  base.original_bytes = #raw
  return base
end

local function resolve_buffer_entry(base, ref, ws, snap)
  if type(snap) == "table" then
    if snap.valid == false then
      return mark_entry_status(
        base,
        snap.invalid and "invalid" or "stale",
        snap.reason or "buffer unavailable"
      )
    end
    if util.non_empty(snap.path) then
      local rel, p_err = validate_workspace_path(ws, snap.path)
      if not rel then
        return mark_entry_status(base, "invalid", p_err)
      end
      base.path = rel
    end
    local raw = type(snap.content) == "string" and snap.content or ""
    base.modified = snap.modified == true
    local cur_hash = sha256_or_nil(raw)
    if
      (util.non_empty(ref.selected_hash) and cur_hash ~= ref.selected_hash)
      or (
        type(ref.selected_changedtick) == "number"
        and type(snap.changedtick) == "number"
        and snap.changedtick ~= ref.selected_changedtick
      )
    then
      mark_entry_status(base, "changed")
    end
    base.content = raw
    base.original_bytes = #raw
    return base
  end

  if type(ref.bufnr) == "number" then
    if not vim.api.nvim_buf_is_valid(ref.bufnr) or not vim.api.nvim_buf_is_loaded(ref.bufnr) then
      return mark_entry_status(base, "stale", "buffer no longer exists")
    end
    if vim.bo[ref.bufnr].buftype ~= "" then
      return mark_entry_status(base, "stale", "buffer is no longer a normal buffer")
    end
    local bname = vim.api.nvim_buf_get_name(ref.bufnr)
    if bname ~= "" then
      local rel, p_err = validate_workspace_path(ws, bname)
      if not rel then
        return mark_entry_status(base, "invalid", p_err)
      end
      base.path = rel
    end
    local raw = table.concat(vim.api.nvim_buf_get_lines(ref.bufnr, 0, -1, false), "\n")
    base.modified = vim.bo[ref.bufnr].modified == true
    local cur_tick = vim.api.nvim_buf_get_changedtick(ref.bufnr)
    local cur_hash = sha256_or_nil(raw)
    if
      (util.non_empty(ref.selected_hash) and cur_hash ~= ref.selected_hash)
      or (type(ref.selected_changedtick) == "number" and cur_tick ~= ref.selected_changedtick)
    then
      mark_entry_status(base, "changed")
    end
    base.content = raw
    base.original_bytes = #raw
    return base
  end

  if type(ref.content) == "string" then
    if util.non_empty(ref.path) then
      local rel, p_err = validate_workspace_path(ws, ref.path)
      if not rel then
        return mark_entry_status(base, "invalid", p_err)
      end
      base.path = rel
    end
    local cur_hash = sha256_or_nil(ref.content)
    if util.non_empty(ref.selected_hash) and cur_hash ~= ref.selected_hash then
      mark_entry_status(base, "changed")
    end
    base.content = ref.content
    base.original_bytes = #ref.content
    return base
  end

  return mark_entry_status(base, "stale", "buffer snapshot unavailable")
end

local function resolve_diagnostics_entry(base, ref, ws, snap)
  local raw
  if type(snap) == "table" then
    if snap.valid == false then
      return mark_entry_status(
        base,
        snap.invalid and "invalid" or "stale",
        snap.reason or "diagnostics unavailable"
      )
    end
    if type(snap.content) == "string" then
      raw = snap.content
    elseif type(snap.diagnostics) == "table" then
      raw = M.format_diagnostics(snap.diagnostics)
    else
      raw = ""
    end
  else
    if type(ref.bufnr) == "number" and not vim.api.nvim_buf_is_valid(ref.bufnr) then
      return mark_entry_status(base, "stale", "buffer no longer exists")
    end
    if ref.live == true then
      raw = M.format_diagnostics(M.collect_diagnostics(ws, ref.bufnr))
    elseif type(ref.diagnostics) == "table" then
      raw = M.format_diagnostics(ref.diagnostics)
    elseif type(ref.content) == "string" then
      raw = ref.content
    else
      raw = M.format_diagnostics(M.collect_diagnostics(ws, ref.bufnr))
    end
  end
  local cur_hash = sha256_or_nil(raw)
  if util.non_empty(ref.selected_hash) and cur_hash ~= ref.selected_hash then
    mark_entry_status(base, "changed")
  end
  if raw == "" then
    return mark_entry_status(
      base,
      "stale",
      base.changed and "diagnostics cleared since selected" or "no diagnostics"
    )
  end
  base.content = raw
  base.original_bytes = #raw
  return base
end

local function resolve_git_diff_entry(base, ref, ws)
  local scope = util.non_empty(ref.scope) or (util.non_empty(ref.path) and "file" or "working_tree")
  local rel = nil
  if scope == "file" or util.non_empty(ref.path) then
    local r, p_err = validate_workspace_path(ws, ref.path)
    if not r then
      return mark_entry_status(base, "invalid", p_err)
    end
    rel = r
    base.path = rel
  end
  local out, git_err = read_git_diff(ws.root, scope, rel)
  if not out then
    return mark_entry_status(base, "stale", git_err or "git diff failed")
  end
  local cur_hash = sha256_or_nil(out)
  if util.non_empty(ref.selected_hash) and cur_hash ~= ref.selected_hash then
    mark_entry_status(base, "changed")
  end
  if vim.trim(out) == "" then
    return mark_entry_status(
      base,
      "stale",
      base.changed and "git diff cleared since selected" or "no git diff"
    )
  end
  base.content = out
  base.original_bytes = #out
  return base
end

local function resolve_expandable_entry(ref, ws, context_snapshots)
  local key = M.ref_key(ref)
  local base = {
    kind = ref.kind,
    ws_id = ref.ws_id or (ws and ws.id or nil),
    source_id = ref.source_id or key,
    path = ref.path,
    label = ref.label or ref.path or ref.source_id or ref.kind,
    scope = ref.scope,
    modified = ref.modified == true,
    status = "ok",
    changed = false,
    truncated = false,
    omitted = false,
    stale = false,
    invalid = false,
    reason = nil,
    original_bytes = 0,
    included_bytes = 0,
    content = "",
  }

  if not ws or type(ws.root) ~= "string" then
    return mark_entry_status(base, "invalid", "workspace unavailable")
  end

  if util.non_empty(ref.ws_id) and ref.ws_id ~= ws.id then
    return mark_entry_status(base, "invalid", "cross-workspace reference")
  end

  local snap = type(context_snapshots) == "table" and context_snapshots[base.source_id] or nil
  if ref.kind == "file" then
    return resolve_file_entry(base, ref, ws)
  end
  if ref.kind == "buffer" then
    return resolve_buffer_entry(base, ref, ws, snap)
  end
  if ref.kind == "diagnostics" then
    return resolve_diagnostics_entry(base, ref, ws, snap)
  end
  if ref.kind == "git_diff" then
    return resolve_git_diff_entry(base, ref, ws)
  end
  return base
end

local function format_entry_flags(entry)
  local parts = {}
  if entry.stale then
    table.insert(parts, "stale: " .. tostring(entry.reason or "unavailable"))
  elseif entry.invalid then
    table.insert(parts, "invalid: " .. tostring(entry.reason or "invalid"))
  elseif entry.omitted then
    table.insert(
      parts,
      string.format(
        "omitted: %s (%s)",
        tostring(entry.reason or "budget exhausted"),
        M.format_bytes(entry.original_bytes)
      )
    )
  else
    if entry.truncated then
      table.insert(parts, string.format("%d/%d B", entry.included_bytes, entry.original_bytes))
      table.insert(parts, "truncated")
    else
      table.insert(parts, string.format("%d B", entry.included_bytes))
    end
    if entry.changed then
      table.insert(parts, "changed")
    end
  end
  return table.concat(parts, ", ")
end

local function entry_display_name(entry)
  local name = entry.label or entry.path or entry.source_id or entry.kind
  if entry.kind == "buffer" and entry.modified then
    return name .. " [+]"
  end
  return name
end

---@param entries table[]
---@param total_bytes integer
---@param total_budget integer
---@return string
function M.format_summary(entries, total_bytes, total_budget)
  local items = {}
  for _, entry in ipairs(entries or {}) do
    table.insert(
      items,
      string.format("%s:%s (%s)", entry.kind, entry_display_name(entry), format_entry_flags(entry))
    )
  end
  return string.format(
    "[context: %d ref%s, %d/%d B · %s]",
    #entries,
    #entries == 1 and "" or "s",
    total_bytes,
    total_budget,
    table.concat(items, ", ")
  )
end

---@class PideFrozenContextSnapshot
---@field version integer
---@field user_text string
---@field context_block string|nil
---@field body_text string
---@field summary string|nil
---@field entries table[]
---@field refs (string|table)[]
---@field total_bytes integer
---@field per_ref_budget integer
---@field total_budget integer
---@field truncated_count integer
---@field stale_count integer
---@field invalid_count integer
---@field omitted_count integer
---@field changed_count integer
---@field frozen_at integer

--- Build a single frozen context snapshot for send/queue/reroute/replay.
---@param th table
---@param user_text string
---@param refs (string|table)[]|nil
---@param opts? table
---@return PideFrozenContextSnapshot
function M.freeze_snapshot(th, user_text, refs, opts)
  opts = opts or {}
  local raw_user = type(user_text) == "string" and user_text or ""
  local ref_list = M.clone_list(refs)
  local per_ref_budget = tonumber(opts.per_ref_budget) or M.PER_REF_BUDGET_BYTES
  local total_budget = tonumber(opts.total_budget) or M.TOTAL_BUDGET_BYTES

  local ws = th and workspace.get(th.ws_id) or nil
  local entries = {}
  local remaining = total_budget
  local total_bytes = 0
  local truncated_count = 0
  local stale_count = 0
  local invalid_count = 0
  local omitted_count = 0
  local changed_count = 0

  for _, ref in ipairs(ref_list) do
    if M.is_expandable(ref) then
      local entry = resolve_expandable_entry(ref, ws, opts.context_snapshots)
      if entry.changed then
        changed_count = changed_count + 1
      end
      if entry.stale then
        stale_count = stale_count + 1
      elseif entry.invalid then
        invalid_count = invalid_count + 1
      else
        if remaining <= 0 and entry.original_bytes > 0 then
          mark_omitted(entry, total_budget)
          omitted_count = omitted_count + 1
        else
          local allowed = math.min(per_ref_budget, remaining)
          local sliced, was_truncated = M.truncate_utf8_bytes(entry.content, allowed)
          if #sliced == 0 and entry.original_bytes > 0 then
            mark_omitted(entry, total_budget)
            omitted_count = omitted_count + 1
          else
            entry.content = sliced
            entry.included_bytes = #sliced
            remaining = remaining - entry.included_bytes
            total_bytes = total_bytes + entry.included_bytes
            if was_truncated then
              entry.truncated = true
              entry.truncated_by = (allowed < per_ref_budget) and "total_budget" or "per_ref_budget"
              entry.status = "truncated"
              truncated_count = truncated_count + 1
            end
          end
        end
      end
      table.insert(entries, entry)
    end
  end

  if #entries == 0 then
    return {
      version = 1,
      user_text = raw_user,
      context_block = nil,
      body_text = raw_user,
      summary = nil,
      entries = {},
      refs = ref_list,
      total_bytes = 0,
      per_ref_budget = per_ref_budget,
      total_budget = total_budget,
      truncated_count = 0,
      stale_count = 0,
      invalid_count = 0,
      omitted_count = 0,
      changed_count = 0,
      frozen_at = os.time(),
    }
  end

  local summary = M.format_summary(entries, total_bytes, total_budget)
  local block_lines = {
    CONTEXT_OPEN,
    SUMMARY_PREFIX .. summary,
  }
  for _, entry in ipairs(entries) do
    local header = string.format(
      "--- %s: %s (%s) ---",
      entry.kind,
      entry_display_name(entry),
      format_entry_flags(entry)
    )
    table.insert(block_lines, header)
    if not entry.stale and not entry.invalid and not entry.omitted then
      if entry.content ~= "" then
        table.insert(block_lines, escape_context_text(entry.content))
      end
      if entry.truncated then
        local cause = entry.truncated_by == "total_budget"
            and string.format("total %s budget", M.format_bytes(total_budget))
          or string.format("per-ref %s budget", M.format_bytes(per_ref_budget))
        table.insert(
          block_lines,
          string.format(
            "[truncated to %d/%d B (%s)]",
            entry.included_bytes,
            entry.original_bytes,
            cause
          )
        )
      end
    end
  end
  table.insert(block_lines, CONTEXT_CLOSE)

  local context_block = table.concat(block_lines, "\n")
  local body_text = raw_user ~= "" and (context_block .. "\n\n" .. raw_user) or context_block

  return {
    version = 1,
    user_text = raw_user,
    context_block = context_block,
    body_text = body_text,
    summary = summary,
    entries = entries,
    refs = ref_list,
    total_bytes = total_bytes,
    per_ref_budget = per_ref_budget,
    total_budget = total_budget,
    truncated_count = truncated_count,
    stale_count = stale_count,
    invalid_count = invalid_count,
    omitted_count = omitted_count,
    changed_count = changed_count,
    frozen_at = os.time(),
  }
end

--- Parse a `<pide-context version="1">...</pide-context>` block out of a user message.
--- Returns compact summary, raw context details, and the remaining user display text.
---@param text string|nil
---@return { summary: string, raw_context: string, display_text: string }|nil
function M.parse_context_block(text)
  if type(text) ~= "string" or text == "" then
    return nil
  end
  local open_start, open_end = text:find(CONTEXT_OPEN .. "\n", 1, true)
  if not open_start then
    return nil
  end
  local close_start, close_end = text:find("\n" .. CONTEXT_CLOSE, open_end + 1, true)
  if not close_start then
    return nil
  end
  local inner = text:sub(open_end + 1, close_start - 1)
  local nl = inner:find("\n", 1, true)
  local first_line = nl and inner:sub(1, nl - 1) or inner
  local summary = "[context]"
  local raw_body = inner
  if vim.startswith(first_line, SUMMARY_PREFIX) then
    summary = first_line:sub(#SUMMARY_PREFIX + 1)
    raw_body = nl and inner:sub(nl + 1) or ""
  end

  local before = text:sub(1, open_start - 1):gsub("%s+$", "")
  local after = text:sub(close_end + 1):gsub("^%s+", "")
  local display_text
  if before ~= "" and after ~= "" then
    display_text = before .. "\n\n" .. after
  elseif before ~= "" then
    display_text = before
  else
    display_text = after
  end

  return {
    summary = summary,
    raw_context = raw_body,
    display_text = display_text,
  }
end

return M
