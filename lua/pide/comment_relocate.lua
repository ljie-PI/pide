--- Two-stage conservative comment relocation engine (ADR-0003).
local buffer_guard = require("pide.buffer_guard")
local comment_dispatch = require("pide.comment_dispatch")
local comment_store = require("pide.comment_store")
local comments = require("pide.comments")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local DEBOUNCE_MS = 150

local augroup_id = nil
local comment_unsub = nil
local refresh_unsub = nil
local timers_by_buf = {}

local function same_range(a, b)
  return a ~= nil and b ~= nil and a.start_line == b.start_line and a.end_line == b.end_line
end

local function normalize_lines(lines)
  local out = {}
  for i, line in ipairs(lines) do
    out[i] = tostring(line):gsub("\r$", "")
  end
  return #out > 0 and out or { "" }
end

local function slice_lines(lines, start_line, end_line)
  if start_line < 1 or end_line < start_line or end_line > #lines then
    return nil
  end
  local excerpt = {}
  for row = start_line, end_line do
    table.insert(excerpt, lines[row] or "")
  end
  return table.concat(excerpt, "\n")
end

local function find_quote_matches(current_lines, quote)
  local quote_lines = vim.split(quote or "", "\n", { plain = true })
  local qlen = #quote_lines
  local total = #current_lines
  if qlen == 0 or total < qlen then
    return {}
  end

  local hits = {}
  for i = 1, total - qlen + 1 do
    local matched = true
    for k = 1, qlen do
      if current_lines[i + k - 1] ~= quote_lines[k] then
        matched = false
        break
      end
    end
    if matched then
      table.insert(hits, {
        start_line = i,
        end_line = i + qlen - 1,
      })
    end
  end
  return hits
end

-- Map `[start_line, end_line]` from `basis` to `current_text` via Neovim 0.12 `vim.text.diff`.
-- Never use deprecated `vim.diff`, `linematch`, or negative `on_hunk` returns (ADR-0003).
local function map_range_via_hunks(basis, current_text, range)
  local hunks = vim.text.diff(basis, current_text, { result_type = "indices" })
  if type(hunks) ~= "table" then
    return nil
  end

  local s = range.start_line
  local e = range.end_line
  local delta = 0

  for _, hunk in ipairs(hunks) do
    local start_a, count_a, _, count_b = hunk[1], hunk[2], hunk[3], hunk[4]
    if count_a == 0 then
      -- Pure insertion: `start_a` is the 1-based line before the insertion (`0` = before line 1).
      if start_a < s then
        delta = delta + count_b
      elseif start_a < e then
        return nil
      else
        break
      end
    else
      local hunk_end = start_a + count_a - 1
      if hunk_end < s then
        delta = delta + (count_b - count_a)
      elseif start_a > e then
        break
      else
        return nil
      end
    end
  end

  local next_start = s + delta
  local next_end = e + delta
  if next_start < 1 or next_end < next_start then
    return nil
  end
  return { start_line = next_start, end_line = next_end }
end

local function make_result(c, next_range, next_anchor, next_basis)
  local changed = (not same_range(c.range, next_range))
    or (c.anchor ~= next_anchor)
    or (c.basis ~= next_basis)
  return {
    range = comment_store.copy_range(next_range),
    anchor = next_anchor,
    basis = next_basis,
    changed = changed,
  }
end

local function snapshot_fields(c)
  local snap = type(c.snapshot) == "table" and c.snapshot or {}
  local quote = type(snap.quote) == "string" and snap.quote or (c.quote or "")
  local hash = (type(snap.hash) == "string" and snap.hash ~= "") and snap.hash
    or ((type(c.hash) == "string" and c.hash ~= "") and c.hash or vim.fn.sha256(quote))
  local range = type(snap.range) == "table" and snap.range or (c.orig_range or c.range)
  return quote, hash, range
end

local function anchor_for_matched_range(matched_range, snap_range)
  return same_range(matched_range, snap_range) and "anchored" or "moved"
end

local function relocate_via_hunks(c, current_lines, current_text, snap_quote, snap_hash, snap_range)
  if type(c.basis) ~= "string" or c.basis == "" or current_text == c.basis then
    return nil
  end
  local mapped = map_range_via_hunks(c.basis, current_text, c.range)
  if mapped == nil then
    return nil
  end
  local slice = slice_lines(current_lines, mapped.start_line, mapped.end_line)
  if slice == nil or vim.fn.sha256(slice) ~= snap_hash then
    return nil
  end
  local anchor = anchor_for_matched_range(mapped, snap_range)
  if same_range(mapped, c.range) then
    return make_result(c, mapped, anchor, current_text)
  end
  -- ADR-0003 guard: moved + non-unique quote -> outdated (xdiff aligns duplicate blocks).
  local hits = find_quote_matches(current_lines, snap_quote)
  if #hits == 1 then
    return make_result(c, mapped, anchor, current_text)
  end
  return make_result(c, c.range, "outdated", c.basis)
end

local function relocate_via_unique_quote(c, current_lines, current_text, snap_quote, snap_range)
  -- Guard against surviving-duplicate hijack: if `snap_quote` already appeared >= 2 times in
  -- `c.basis`, rewriting the commented occurrence must NOT re-anchor onto an unrelated twin.
  if type(c.basis) == "string" and c.basis ~= "" then
    local basis_lines = comment_store.lines_from_text(c.basis)
    if #find_quote_matches(basis_lines, snap_quote) >= 2 then
      return make_result(c, c.range, "outdated", c.basis)
    end
  end

  local hits = find_quote_matches(current_lines, snap_quote)
  if #hits == 1 then
    return make_result(c, hits[1], anchor_for_matched_range(hits[1], snap_range), current_text)
  end
  return make_result(c, c.range, "outdated", c.basis)
end

---@class PideRelocationResult
---@field range PideCommentRange
---@field anchor "anchored"|"moved"|"outdated"
---@field basis string
---@field changed boolean

---@param c PideComment
---@param current_lines_or_nil string[]|nil
---@param opts? { base_unreadable?: boolean }
---@return PideRelocationResult
function M.relocate_comment(c, current_lines_or_nil, opts)
  opts = opts or {}
  if c.persisted == "dismissed" then
    return make_result(c, c.range, c.anchor, c.basis)
  end

  -- `side == "base"` comments anchor to fixed commit SHA `base_ref` and never drift with worktree.
  if c.side == "base" then
    local missing_ref = type(c.base_ref) ~= "string" or c.base_ref == "" or c.base_ref == "HEAD"
    if missing_ref or opts.base_unreadable == true then
      return make_result(c, c.range, "outdated", c.basis)
    end
    return make_result(c, c.range, "anchored", c.basis)
  end

  if current_lines_or_nil == nil then
    return make_result(c, c.range, "outdated", c.basis)
  end

  local current_lines = normalize_lines(current_lines_or_nil)
  local current_text = comment_store.build_basis(current_lines)
  local snap_quote, snap_hash, snap_range = snapshot_fields(c)

  -- Fast path: unchanged file stays `anchored` even on duplicated lines (ADR-0003).
  if current_text == c.basis then
    local slice = slice_lines(current_lines, c.range.start_line, c.range.end_line)
    if slice ~= nil and vim.fn.sha256(slice) == snap_hash then
      return make_result(c, c.range, anchor_for_matched_range(c.range, snap_range), current_text)
    end
  end

  local stage1 =
    relocate_via_hunks(c, current_lines, current_text, snap_quote, snap_hash, snap_range)
  if stage1 ~= nil then
    return stage1
  end

  return relocate_via_unique_quote(c, current_lines, current_text, snap_quote, snap_range)
end

local function is_base_ref_readable(ws, base_ref, cache)
  if type(base_ref) ~= "string" or base_ref == "" or base_ref == "HEAD" then
    return false
  end
  if cache and cache[base_ref] ~= nil then
    return cache[base_ref]
  end
  local ok = comment_store.resolve_base_ref(ws.root, base_ref) ~= nil
  if cache then
    cache[base_ref] = ok
  end
  return ok
end

local function to_id_set(comment_ids)
  if type(comment_ids) ~= "table" then
    return nil
  end
  local set = {}
  local has_any = false
  for k, v in pairs(comment_ids) do
    if type(k) == "number" and type(v) == "string" then
      set[v] = true
      has_any = true
    elseif type(k) == "string" and v == true then
      set[k] = true
      has_any = true
    end
  end
  return has_any and set or nil
end

local function collect_file_patches(ws, rel, id_set, base_cache, patches, results_by_id)
  local list = comments.list(ws.id, { file = rel, include_dismissed = false })
  if #list == 0 then
    return false
  end

  local targets = {}
  local need_worktree_lines = false
  for _, c in ipairs(list) do
    if not id_set or id_set[c.id] then
      table.insert(targets, c)
      if c.side ~= "base" then
        need_worktree_lines = true
      end
    end
  end
  if #targets == 0 then
    return false
  end

  local current_lines = need_worktree_lines and comment_store.read_current_lines(ws, rel) or nil
  for _, c in ipairs(targets) do
    local res
    if c.side == "base" then
      local readable = is_base_ref_readable(ws, c.base_ref, base_cache)
      res = M.relocate_comment(c, nil, { base_unreadable = not readable })
    else
      res = M.relocate_comment(c, current_lines)
    end
    if res.changed then
      results_by_id[c.id] = res
      table.insert(patches, {
        id = c.id,
        range = res.range,
        anchor = res.anchor,
        basis = res.basis,
      })
    end
  end
  return true
end

local function commit_relocation_batch(ws_id, patches, results_by_id, sync)
  if #patches == 0 and not sync then
    return {}
  end
  local saved_list = comments.batch_update_relocations(ws_id, patches, { sync = sync })
  if not saved_list then
    return {}
  end
  local updated = {}
  for _, saved in ipairs(saved_list) do
    table.insert(updated, {
      id = saved.id,
      comment = saved,
      result = results_by_id[saved.id],
    })
  end
  return updated
end

---@class PideRelocateFileOpts
---@field comment_ids? string[]|table<string, boolean>
---@field base_cache? table<string, boolean>
---@field sync? boolean

---@param ws_id string
---@param rel_file string
---@param opts? PideRelocateFileOpts
---@return table[]
function M.relocate_file(ws_id, rel_file, opts)
  opts = opts or {}
  local ws = workspace.get(ws_id)
  if not ws then
    return {}
  end

  local rel = comment_store.relative_path(ws.root, rel_file) or rel_file
  local patches = {}
  local results_by_id = {}
  local has_targets = collect_file_patches(
    ws,
    rel,
    to_id_set(opts.comment_ids),
    opts.base_cache or {},
    patches,
    results_by_id
  )
  if not has_targets then
    return {}
  end
  return commit_relocation_batch(ws.id, patches, results_by_id, opts.sync == true)
end

---@param ws_id string
---@param comment_ids? string[]|table
---@param opts? { sync?: boolean }
---@return table[]
function M.relocate_workspace(ws_id, comment_ids, opts)
  if
    opts == nil
    and type(comment_ids) == "table"
    and comment_ids.sync ~= nil
    and comment_ids[1] == nil
  then
    opts = comment_ids
    comment_ids = nil
  end
  opts = opts or {}
  local ws = workspace.get(ws_id)
  if not ws then
    return {}
  end

  local id_set = to_id_set(comment_ids)
  local list = comments.list(ws.id, { include_dismissed = false })
  local files = {}
  local seen_files = {}
  for _, c in ipairs(list) do
    if (not id_set or id_set[c.id]) and c.file ~= "" and not seen_files[c.file] then
      seen_files[c.file] = true
      table.insert(files, c.file)
    end
  end
  if #files == 0 then
    return {}
  end

  local base_cache = {}
  local all_patches = {}
  local results_by_id = {}
  for _, rel in ipairs(files) do
    collect_file_patches(ws, rel, id_set, base_cache, all_patches, results_by_id)
  end
  return commit_relocation_batch(ws.id, all_patches, results_by_id, opts.sync == true)
end

local function cancel_timer(buf)
  local timer = timers_by_buf[buf]
  if not timer then
    return
  end
  timers_by_buf[buf] = nil
  pcall(timer.stop, timer)
  if not timer:is_closing() then
    pcall(timer.close, timer)
  end
end

local function relocate_buf_now(buf, sync)
  cancel_timer(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then
    return
  end
  local ctx = comment_store.resolve_buffer_context(buf)
  if not ctx or ctx.side == "base" then
    return
  end
  M.relocate_file(ctx.ws.id, ctx.file, { sync = sync == true })
end

local function schedule_buf_relocate(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  if vim.bo[buf].buftype ~= "" or vim.b[buf].pide_diff_side == "base" then
    return
  end
  cancel_timer(buf)
  local timer = vim.uv.new_timer()
  if not timer then
    relocate_buf_now(buf, false)
    return
  end
  timers_by_buf[buf] = timer
  timer:start(
    DEBOUNCE_MS,
    0,
    vim.schedule_wrap(function()
      if timers_by_buf[buf] == timer then
        cancel_timer(buf)
        relocate_buf_now(buf, false)
      end
    end)
  )
end

local function handle_external_refresh(target)
  if type(target) == "string" then
    local real_target = util.normalize_path(target)
    for _, ws in ipairs(workspace.list()) do
      if
        util.is_normalized_path_within(ws.root, real_target)
        or util.is_normalized_path_within(real_target, ws.root)
      then
        M.relocate_workspace(ws.id, nil, { sync = true })
      end
    end
    return
  end

  if type(target) == "table" then
    local files_by_ws = {}
    local seen = {}
    for _, path in ipairs(target) do
      if type(path) == "string" then
        local ws = comment_store.find_workspace_for_path(path)
        local rel = ws and comment_store.relative_path(ws.root, path) or nil
        if ws and rel then
          local key = ws.id .. "\0" .. rel
          if not seen[key] then
            seen[key] = true
            files_by_ws[ws.id] = files_by_ws[ws.id] or {}
            table.insert(files_by_ws[ws.id], rel)
          end
        end
      end
    end
    for ws_id, rel_files in pairs(files_by_ws) do
      local ws = workspace.get(ws_id)
      if ws then
        local base_cache = {}
        local patches = {}
        local results_by_id = {}
        local has_targets = false
        for _, rel in ipairs(rel_files) do
          if collect_file_patches(ws, rel, nil, base_cache, patches, results_by_id) then
            has_targets = true
          end
        end
        if has_targets then
          commit_relocation_batch(ws.id, patches, results_by_id, true)
        end
      end
    end
  end
end

function M.enable()
  M.reset()

  -- Pre-send relocation ensures Agent always receives fresh line ranges and `anchor` state.
  comment_dispatch.set_relocate_hook(function(ws_id, comment_ids)
    M.relocate_workspace(ws_id, comment_ids, { sync = true })
  end)

  comment_unsub = comments.on_change(function(ev)
    if ev and ev.type == "restored" and ev.ws_id and (ev.count or 0) > 0 then
      M.relocate_workspace(ev.ws_id, nil, { sync = true })
    end
  end)

  refresh_unsub = buffer_guard.on_refresh(function(target)
    handle_external_refresh(target)
  end)

  augroup_id = vim.api.nvim_create_augroup("PideCommentRelocate", { clear = true })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = augroup_id,
    callback = function(ev)
      schedule_buf_relocate(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd({ "BufWritePost", "FileChangedShellPost", "BufReadPost" }, {
    group = augroup_id,
    callback = function(ev)
      relocate_buf_now(ev.buf, true)
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = augroup_id,
    callback = function(ev)
      cancel_timer(ev.buf)
    end,
  })
end

function M.reset()
  for buf in pairs(timers_by_buf) do
    cancel_timer(buf)
  end
  timers_by_buf = {}

  if augroup_id then
    pcall(vim.api.nvim_del_augroup_by_id, augroup_id)
    augroup_id = nil
  end
  if comment_unsub then
    comment_unsub()
    comment_unsub = nil
  end
  if refresh_unsub then
    refresh_unsub()
    refresh_unsub = nil
  end
  comment_dispatch.set_relocate_hook(nil)
end

return M
