--- Composer context collectors, pickers, inspection/removal UI, and live editor snapshots.
local floats = require("pide.ui.floats")
local panel = require("pide.ui.panel")
local thread = require("pide.thread")
local util = require("pide.util")
local views = require("pide.ui.views")
local workspace = require("pide.workspace")

local M = {}

local uv = vim.uv

local MAX_SCAN_FILES = 500
local MAX_SCAN_DEPTH = 8

local format_bytes = thread.composer_context.format_bytes

local function selected_key_set(thread_id)
  local set = {}
  for _, ref in ipairs(thread.composer_refs(thread_id)) do
    set[thread.composer_context.ref_key(ref)] = true
  end
  return set
end

local function open_readonly_preview(title, lines, extra_keys)
  local width = math.max(56, math.min(vim.o.columns - 8, 96))
  local height = math.max(8, math.min(vim.o.lines - 8, math.max(#lines, 12)))
  local handle = floats.open({
    relative = "editor",
    lines = #lines > 0 and lines or { "(empty)" },
    width = width,
    height = height,
    title = title,
    footer = extra_keys and "j/k scroll · d remove · q / Esc close"
      or "j/k scroll · q / Esc close",
    focus = true,
    modifiable = false,
  })
  vim.wo[handle.win].wrap = true
  local keys = {
    {
      "q",
      function()
        handle.close({ restore_focus = true })
      end,
      desc = "Close context preview",
    },
    {
      "<Esc>",
      function()
        handle.close({ restore_focus = true })
      end,
      desc = "Close context preview",
    },
  }
  for _, k in ipairs(extra_keys or {}) do
    table.insert(keys, {
      k[1],
      function()
        k[2](handle)
      end,
      desc = k.desc,
    })
  end
  panel.bind_buf_keys(handle.buf, keys)
  return handle
end

---@param root string|nil
---@return { rel: string, path: string, modified: boolean }[]
function M.scan_workspace_files(root)
  if type(root) ~= "string" or root == "" then
    return {}
  end
  local results = {}
  local function walk(dir, rel_prefix, depth)
    if depth > MAX_SCAN_DEPTH or #results >= MAX_SCAN_FILES then
      return
    end
    local handle = uv.fs_scandir(dir)
    if not handle then
      return
    end
    local entries = {}
    while true do
      local name, ftype = uv.fs_scandir_next(handle)
      if not name then
        break
      end
      table.insert(entries, { name = name, ftype = ftype })
    end
    table.sort(entries, function(a, b)
      return a.name < b.name
    end)
    for _, entry in ipairs(entries) do
      if #results >= MAX_SCAN_FILES then
        return
      end
      if not thread.composer_context.is_excluded_workspace_path(entry.name) then
        local full = dir .. "/" .. entry.name
        local rel = rel_prefix == "" and entry.name or (rel_prefix .. "/" .. entry.name)
        local ftype = entry.ftype
        if not ftype then
          local st = uv.fs_stat(full)
          ftype = st and st.type or nil
        end
        if ftype == "directory" then
          walk(full, rel, depth + 1)
        elseif ftype == "file" then
          local abs = util.normalize_path(full)
          local loaded_buf = workspace.find_loaded_file_buf(abs)
          table.insert(results, {
            rel = rel,
            path = abs,
            modified = loaded_buf ~= nil and vim.bo[loaded_buf].modified == true,
          })
        end
      end
    end
  end
  walk(root, "", 0)
  return results
end

local function inspect_normal_buffer(bufnr, ws)
  if
    type(bufnr) ~= "number"
    or not vim.api.nvim_buf_is_valid(bufnr)
    or not vim.api.nvim_buf_is_loaded(bufnr)
  then
    return nil, "buffer no longer exists", false
  end
  if vim.bo[bufnr].buftype ~= "" then
    return nil, "buffer is not a normal buffer", false
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  local rel = nil
  if name ~= "" then
    if ws then
      rel = workspace.relative_path(ws.root, name)
      if not rel then
        local other = workspace.find_workspace_for_path(name)
        if other and other.id ~= ws.id then
          return nil, "ref belongs to a different workspace", true
        end
        return nil, "path is outside thread workspace", true
      end
    else
      rel = name
    end
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local content = table.concat(lines, "\n")
  local modified = vim.bo[bufnr].modified == true
  local changedtick = vim.api.nvim_buf_get_changedtick(bufnr)
  return {
    bufnr = bufnr,
    path = rel,
    label = rel or ("[No Name] #" .. tostring(bufnr)),
    modified = modified,
    changedtick = changedtick,
    content = content,
  },
    nil,
    false
end

---@param ws table
---@return table[]
function M.collect_normal_buffers(ws)
  local out = {}
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if
      vim.api.nvim_buf_is_valid(bufnr)
      and vim.api.nvim_buf_is_loaded(bufnr)
      and vim.bo[bufnr].buftype == ""
      and vim.bo[bufnr].buflisted ~= false
    then
      local info = inspect_normal_buffer(bufnr, ws)
      if info then
        table.insert(out, info)
      end
    end
  end
  table.sort(out, function(a, b)
    if a.label ~= b.label then
      return a.label < b.label
    end
    return a.bufnr < b.bufnr
  end)
  return out
end

---@param ws table
---@param target_bufnr? integer
---@return table[]
function M.collect_diagnostics(ws, target_bufnr)
  return thread.composer_context.collect_diagnostics(ws, target_bufnr)
end

--- Collect fresh editor-owned snapshots (buffers & diagnostics) for a Thread's draft refs.
---@param thread_id string
---@return table<string, table>
function M.collect_live_updates(thread_id)
  local th = thread_id and thread.get(thread_id) or nil
  local ws = th and workspace.get(th.ws_id) or nil
  if not th or not ws then
    return {}
  end
  local snapshots = {}
  for _, ref in ipairs(thread.composer_refs(thread_id)) do
    if type(ref) == "table" and type(ref.source_id) == "string" then
      if ref.kind == "buffer" then
        if type(ref.bufnr) == "number" then
          local info, err, is_invalid = inspect_normal_buffer(ref.bufnr, ws)
          if info then
            snapshots[ref.source_id] = {
              valid = true,
              path = info.path,
              content = info.content,
              modified = info.modified,
              changedtick = info.changedtick,
            }
          else
            snapshots[ref.source_id] = {
              valid = false,
              invalid = is_invalid or nil,
              reason = err or "buffer no longer exists",
            }
          end
        end
      elseif ref.kind == "diagnostics" then
        if type(ref.bufnr) == "number" and not vim.api.nvim_buf_is_valid(ref.bufnr) then
          snapshots[ref.source_id] = {
            valid = false,
            reason = "buffer no longer exists",
          }
        else
          local diags = M.collect_diagnostics(ws, ref.bufnr)
          if #diags > 0 or ref.live == true or type(ref.diagnostics) ~= "table" then
            snapshots[ref.source_id] = {
              valid = true,
              diagnostics = diags,
            }
          end
        end
      end
    end
  end
  return snapshots
end

local function require_thread_and_ws(thread_id)
  local th = thread_id and thread.get(thread_id) or nil
  if not th then
    util.notify("No active Thread for composer context", vim.log.levels.WARN)
    return nil, nil, "no active thread"
  end
  local ws = workspace.get(th.ws_id)
  if not ws then
    util.notify("Unknown workspace for Thread", vim.log.levels.WARN)
    return nil, nil, "unknown workspace"
  end
  return th, ws, nil
end

---@param thread_id string
---@param rel_path string
---@return table|nil, string|nil
function M.add_file(thread_id, rel_path)
  local th, _, err = require_thread_and_ws(thread_id)
  if not th then
    return nil, err
  end
  local ref, add_err = thread.add_composer_ref(th.id, {
    kind = "file",
    ws_id = th.ws_id,
    path = rel_path,
  })
  if not ref then
    return nil, add_err
  end
  views.refresh_winbars()
  return ref, nil
end

---@param thread_id string
---@param bufnr integer
---@return table|nil, string|nil
function M.add_buffer(thread_id, bufnr)
  local th, ws, err = require_thread_and_ws(thread_id)
  if not th then
    return nil, err
  end
  local info, buf_err = inspect_normal_buffer(bufnr, ws)
  if not info then
    return nil, buf_err
  end
  local ref, add_err = thread.add_composer_ref(th.id, {
    kind = "buffer",
    ws_id = th.ws_id,
    bufnr = info.bufnr,
    path = info.path,
    label = info.label,
    modified = info.modified,
    changedtick = info.changedtick,
    content = info.content,
  })
  if not ref then
    return nil, add_err
  end
  views.refresh_winbars()
  return ref, nil
end

---@param thread_id string
---@param opts? { bufnr?: integer }
---@return table|nil, string|nil
function M.add_diagnostics(thread_id, opts)
  opts = opts or {}
  local th, ws, err = require_thread_and_ws(thread_id)
  if not th then
    return nil, err
  end
  local target_buf = type(opts.bufnr) == "number" and opts.bufnr or nil
  local path = nil
  if target_buf ~= nil then
    local info, buf_err = inspect_normal_buffer(target_buf, ws)
    if not info then
      return nil, buf_err
    end
    path = info.path
  end
  local diags = M.collect_diagnostics(ws, target_buf)
  local ref, add_err = thread.add_composer_ref(th.id, {
    kind = "diagnostics",
    ws_id = th.ws_id,
    scope = target_buf and "buffer" or "workspace",
    bufnr = target_buf,
    path = path,
    diagnostics = diags,
    live = true,
  })
  if not ref then
    return nil, add_err
  end
  views.refresh_winbars()
  return ref, nil
end

---@param thread_id string
---@param opts? { scope?: "working_tree"|"staged"|"unstaged"|"file", path?: string }
---@return table|nil, string|nil
function M.add_git_diff(thread_id, opts)
  opts = opts or {}
  local th, _, err = require_thread_and_ws(thread_id)
  if not th then
    return nil, err
  end
  local ref, add_err = thread.add_composer_ref(th.id, {
    kind = "git_diff",
    ws_id = th.ws_id,
    scope = opts.scope or (opts.path and "file" or "working_tree"),
    path = opts.path,
  })
  if not ref then
    return nil, add_err
  end
  views.refresh_winbars()
  return ref, nil
end

---@param thread_id string
---@return table|nil, string|nil
function M.open_file_picker(thread_id)
  local th, ws, err = require_thread_and_ws(thread_id)
  if not th then
    return nil, err
  end
  local files = M.scan_workspace_files(ws.root)
  local selected = selected_key_set(th.id)
  local items = {}
  if #files == 0 then
    table.insert(items, { header = true, label = "No files found in workspace" })
  else
    table.insert(items, { header = true, label = "Workspace Files (excluding .git and .pide)" })
    for _, f in ipairs(files) do
      local mod_tag = f.modified and " [+]" or ""
      local sel_tag = selected["file:" .. f.rel] and " [added]" or ""
      table.insert(items, {
        kind = "file",
        rel = f.rel,
        label = string.format("[file] %s%s%s", f.rel, mod_tag, sel_tag),
      })
    end
  end
  return floats.open_picker({
    title = "Add Workspace File · " .. th.title,
    footer = "j/k move · Enter add · Esc close",
    items = items,
    on_select = function(item)
      if item.kind == "file" then
        local ref, add_err = M.add_file(th.id, item.rel)
        if not ref then
          util.notify("Add file ref failed: " .. tostring(add_err), vim.log.levels.WARN)
          return
        end
        util.notify("Added file ref: " .. item.rel, vim.log.levels.INFO)
      end
    end,
  }),
    nil
end

---@param thread_id string
---@return table|nil, string|nil
function M.open_buffer_picker(thread_id)
  local th, ws, err = require_thread_and_ws(thread_id)
  if not th then
    return nil, err
  end
  local bufs = M.collect_normal_buffers(ws)
  local selected = selected_key_set(th.id)
  local items = {}
  if #bufs == 0 then
    table.insert(items, { header = true, label = "No normal buffers in active workspace" })
  else
    table.insert(items, { header = true, label = "Normal Buffers (current workspace)" })
    for _, b in ipairs(bufs) do
      local mod_tag = b.modified and " [+]" or ""
      local key = b.path and ("buffer:" .. b.path) or ("buffer:#" .. tostring(b.bufnr))
      local sel_tag = selected[key] and " [added]" or ""
      table.insert(items, {
        kind = "buffer",
        bufnr = b.bufnr,
        label = string.format("[buffer] %s%s%s", b.label, mod_tag, sel_tag),
      })
    end
  end
  return floats.open_picker({
    title = "Add Normal Buffer · " .. th.title,
    footer = "j/k move · Enter add · Esc close",
    items = items,
    on_select = function(item)
      if item.kind == "buffer" then
        local ref, add_err = M.add_buffer(th.id, item.bufnr)
        if not ref then
          util.notify("Add buffer ref failed: " .. tostring(add_err), vim.log.levels.WARN)
          return
        end
        util.notify("Added buffer ref: " .. tostring(ref.label), vim.log.levels.INFO)
      end
    end,
  }),
    nil
end

---@param thread_id string
---@return table|nil, string|nil
function M.open_diagnostics_picker(thread_id)
  local th, ws, err = require_thread_and_ws(thread_id)
  if not th then
    return nil, err
  end
  local all_diags = M.collect_diagnostics(ws, nil)
  local selected = selected_key_set(th.id)
  local items = {}
  if #all_diags == 0 then
    table.insert(items, { header = true, label = "No diagnostics in active workspace" })
  else
    table.insert(items, { header = true, label = "Diagnostics (current workspace)" })
    local all_tag = selected["diagnostics:workspace"] and " [added]" or ""
    table.insert(items, {
      kind = "diagnostics",
      bufnr = nil,
      label = string.format(
        "[diagnostics] workspace (%d item%s)%s",
        #all_diags,
        #all_diags == 1 and "" or "s",
        all_tag
      ),
    })

    local by_buf = {}
    local buf_order = {}
    for _, d in ipairs(all_diags) do
      if not by_buf[d.bufnr] then
        by_buf[d.bufnr] = { bufnr = d.bufnr, path = d.path, count = 0 }
        table.insert(buf_order, d.bufnr)
      end
      by_buf[d.bufnr].count = by_buf[d.bufnr].count + 1
    end
    table.sort(buf_order, function(a, b)
      return by_buf[a].path < by_buf[b].path
    end)
    for _, b in ipairs(buf_order) do
      local info = by_buf[b]
      local mod_tag = (vim.api.nvim_buf_is_valid(b) and vim.bo[b].modified) and " [+]" or ""
      local key = "diagnostics:" .. info.path
      local sel_tag = selected[key] and " [added]" or ""
      table.insert(items, {
        kind = "diagnostics",
        bufnr = b,
        label = string.format("[diagnostics] %s%s (%d)%s", info.path, mod_tag, info.count, sel_tag),
      })
    end
  end
  return floats.open_picker({
    title = "Add Diagnostics · " .. th.title,
    footer = "j/k move · Enter add · Esc close",
    items = items,
    on_select = function(item)
      if item.kind == "diagnostics" then
        local ref, add_err = M.add_diagnostics(th.id, { bufnr = item.bufnr })
        if not ref then
          util.notify("Add diagnostics ref failed: " .. tostring(add_err), vim.log.levels.WARN)
          return
        end
        util.notify("Added diagnostics ref: " .. tostring(ref.label), vim.log.levels.INFO)
      end
    end,
  }),
    nil
end

---@param thread_id string
---@return table|nil, string|nil
function M.open_git_diff_picker(thread_id)
  local th, ws, err = require_thread_and_ws(thread_id)
  if not th then
    return nil, err
  end
  local selected = selected_key_set(th.id)
  local changes = workspace.list_git_changes(ws.id) or {}
  local items = {
    { header = true, label = "Git Diff Scope" },
    {
      kind = "git_diff",
      scope = "working_tree",
      label = "[git_diff] Working tree (HEAD)"
        .. (selected["git_diff:working_tree"] and " [added]" or ""),
    },
    {
      kind = "git_diff",
      scope = "staged",
      label = "[git_diff] Staged (--cached)" .. (selected["git_diff:staged"] and " [added]" or ""),
    },
    {
      kind = "git_diff",
      scope = "unstaged",
      label = "[git_diff] Unstaged" .. (selected["git_diff:unstaged"] and " [added]" or ""),
    },
  }

  local file_changes = {}
  for _, ch in ipairs(changes) do
    if type(ch) == "table" and ch.untracked ~= true and util.non_empty(ch.path) then
      table.insert(file_changes, ch)
    end
  end
  if #file_changes > 0 then
    table.insert(items, { header = true, label = "Changed Files" })
    for _, ch in ipairs(file_changes) do
      local key = "git_diff:file:" .. ch.path
      local sel_tag = selected[key] and " [added]" or ""
      local status = vim.trim(ch.code or "M")
      if status == "" then
        status = "M"
      end
      table.insert(items, {
        kind = "git_diff",
        scope = "file",
        path = ch.path,
        label = string.format("[git_diff] %s (%s)%s", ch.path, status, sel_tag),
      })
    end
  end

  return floats.open_picker({
    title = "Add Git Diff · " .. th.title,
    footer = "j/k move · Enter add · Esc close",
    items = items,
    on_select = function(item)
      if item.kind == "git_diff" then
        local ref, add_err = M.add_git_diff(th.id, { scope = item.scope, path = item.path })
        if not ref then
          util.notify("Add git diff ref failed: " .. tostring(add_err), vim.log.levels.WARN)
          return
        end
        util.notify("Added git diff ref: " .. tostring(ref.label), vim.log.levels.INFO)
      end
    end,
  }),
    nil
end

local function format_manage_ref_label(ref, entry)
  if type(ref) == "string" then
    return string.format("[ref] %s", ref)
  end
  local kind = tostring(ref.kind or "ref")
  local name = tostring(ref.label or ref.path or ref.source_id or kind)
  local mod = (entry and entry.modified) or (ref.kind == "buffer" and ref.modified)
  local mod_tag = mod and " [+]" or ""
  if not entry then
    return string.format("[%s] %s%s", kind, name, mod_tag)
  end
  local flags = {}
  if entry.stale then
    table.insert(flags, "stale: " .. tostring(entry.reason or "unavailable"))
  elseif entry.invalid then
    table.insert(flags, "invalid: " .. tostring(entry.reason or "invalid"))
  elseif entry.omitted then
    table.insert(flags, "omitted: budget exhausted")
  else
    if entry.truncated then
      table.insert(
        flags,
        string.format(
          "%s/%s, truncated",
          format_bytes(entry.included_bytes),
          format_bytes(entry.original_bytes)
        )
      )
    else
      table.insert(flags, format_bytes(entry.included_bytes))
    end
    if entry.changed then
      table.insert(flags, "changed")
    end
  end
  return string.format("[%s] %s%s (%s)", kind, name, mod_tag, table.concat(flags, ", "))
end

local function open_ref_inspect_float(thread_id, ref, entry)
  local key = thread.composer_context.ref_key(ref)
  local label = type(ref) == "string" and ref
    or tostring(ref.label or ref.path or ref.source_id or ref.kind)
  local lines = {
    "Source:  " .. (type(ref) == "table" and tostring(ref.kind or "ref") or "legacy"),
    "Target:  " .. label,
  }
  if type(ref) == "table" and util.non_empty(ref.path) then
    table.insert(lines, "Path:    " .. ref.path)
  end
  if entry then
    local status = entry.status or "ok"
    if entry.changed and status ~= "changed" then
      status = status .. " (changed since selected)"
    end
    if entry.modified then
      status = status .. " [+] unsaved"
    end
    table.insert(lines, "Status:  " .. status)
    if entry.reason then
      table.insert(lines, "Reason:  " .. tostring(entry.reason))
    end
    table.insert(
      lines,
      string.format(
        "Size:    %d / %d B (per-ref cap %s)",
        entry.included_bytes or 0,
        entry.original_bytes or 0,
        format_bytes(thread.composer_context.PER_REF_BUDGET_BYTES)
      )
    )
    table.insert(lines, string.rep("─", 56))
    if entry.content and entry.content ~= "" then
      for _, l in ipairs(util.split_lines(entry.content)) do
        table.insert(lines, l)
      end
      if entry.truncated then
        table.insert(lines, "")
        table.insert(
          lines,
          string.format("[truncated to %d/%d B]", entry.included_bytes, entry.original_bytes)
        )
      end
    else
      table.insert(lines, "(no content)")
    end
  end
  return open_readonly_preview("Context Ref · " .. label, lines, {
    {
      "d",
      function(h)
        h.close({ restore_focus = true })
        local removed, rem_err = thread.remove_composer_ref(thread_id, key)
        if not removed then
          util.notify("Remove ref failed: " .. tostring(rem_err), vim.log.levels.WARN)
          return
        end
        views.refresh_winbars()
        util.notify("Removed ref: " .. label, vim.log.levels.INFO)
      end,
      desc = "Remove this composer ref",
    },
  })
end

---@param thread_id string
---@return table|nil, string|nil
function M.open_manage_picker(thread_id)
  local th, _, err = require_thread_and_ws(thread_id)
  if not th then
    return nil, err
  end
  local refs = thread.composer_refs(th.id)
  local updates = M.collect_live_updates(th.id)
  local preview = thread.preview_composer_context(th.id, { context_snapshots = updates })
  local entry_by_key = {}
  for _, e in ipairs(preview and preview.entries or {}) do
    entry_by_key[e.source_id] = e
  end

  local items = {}
  if #refs == 0 then
    table.insert(items, { header = true, label = "Selected Context · 0 refs" })
  else
    table.insert(items, {
      header = true,
      label = string.format(
        "Selected Context · %d ref%s · %s / %s",
        #refs,
        #refs == 1 and "" or "s",
        format_bytes(preview and preview.total_bytes or 0),
        format_bytes(preview and preview.total_budget or thread.composer_context.TOTAL_BUDGET_BYTES)
      ),
    })
    for idx, ref in ipairs(refs) do
      local key = thread.composer_context.ref_key(ref)
      local entry = entry_by_key[key]
      table.insert(items, {
        kind = "ref",
        index = idx,
        ref = ref,
        ref_key = key,
        entry = entry,
        label = format_manage_ref_label(ref, entry),
      })
    end
    table.insert(items, { kind = "clear", label = "Clear all selected refs" })
  end

  table.insert(items, { header = true, label = "Add Context" })
  table.insert(items, { kind = "add_file", label = "+ Add Workspace File" })
  table.insert(items, { kind = "add_buffer", label = "+ Add Normal Buffer" })
  table.insert(items, { kind = "add_diagnostics", label = "+ Add Diagnostics" })
  table.insert(items, { kind = "add_git_diff", label = "+ Add Git Diff" })

  local handle = floats.open_picker({
    title = "Composer Context · " .. th.title,
    footer = "j/k move · Enter inspect/add · d remove · Esc close",
    items = items,
    on_select = function(item)
      if item.kind == "ref" then
        open_ref_inspect_float(th.id, item.ref, item.entry)
      elseif item.kind == "clear" then
        local _, clr_err = thread.clear_composer_refs(th.id)
        if clr_err then
          util.notify("Clear refs failed: " .. tostring(clr_err), vim.log.levels.WARN)
          return
        end
        views.refresh_winbars()
        util.notify("Cleared all composer refs", vim.log.levels.INFO)
      elseif item.kind == "add_file" then
        M.open_file_picker(th.id)
      elseif item.kind == "add_buffer" then
        M.open_buffer_picker(th.id)
      elseif item.kind == "add_diagnostics" then
        M.open_diagnostics_picker(th.id)
      elseif item.kind == "add_git_diff" then
        M.open_git_diff_picker(th.id)
      end
    end,
  })

  vim.keymap.set("n", "d", function()
    if not handle.is_open() then
      return
    end
    local row = vim.api.nvim_win_get_cursor(handle.win)[1]
    local item = items[row]
    if not item or item.kind ~= "ref" then
      return
    end
    local removed, rem_err = thread.remove_composer_ref(th.id, item.ref_key)
    if not removed then
      util.notify("Remove ref failed: " .. tostring(rem_err), vim.log.levels.WARN)
      return
    end
    views.refresh_winbars()
    handle.close({ restore_focus = true })
    if #thread.composer_refs(th.id) > 0 then
      M.open_manage_picker(th.id)
    end
  end, { buffer = handle.buf, silent = true, nowait = true, desc = "Remove selected composer ref" })

  return handle, nil
end

local function extract_context_summary(line)
  if type(line) ~= "string" then
    return nil
  end
  return line:match("^>%s*(%[context:.-%])%s*%(<CR> expand%)%s*$")
    or line:match("^>%s*(%[context:.-%])%s*$")
end

--- Open an expandable read-only preview for a compact transcript context summary line.
---@param thread_id string
---@param summary_line string
---@param opts? { buf?: integer, row?: integer, occurrence?: integer }
---@return table|nil
function M.open_message_context_preview(thread_id, summary_line, opts)
  local th = thread_id and thread.get(thread_id) or nil
  local target_summary = extract_context_summary(summary_line)
  if not th or not target_summary then
    return nil
  end

  local occurrence = nil
  if type(opts) == "table" then
    if type(opts.occurrence) == "number" and opts.occurrence >= 1 then
      occurrence = opts.occurrence
    elseif
      type(opts.buf) == "number"
      and vim.api.nvim_buf_is_valid(opts.buf)
      and type(opts.row) == "number"
      and opts.row >= 1
    then
      local buf_lines = vim.api.nvim_buf_get_lines(opts.buf, 0, opts.row, false)
      local has_user_header = opts.row >= 2 and buf_lines[opts.row - 1] == "### You"
      local count = 0
      for i = 1, #buf_lines do
        if extract_context_summary(buf_lines[i]) == target_summary then
          if not has_user_header or (i >= 2 and buf_lines[i - 1] == "### You") then
            count = count + 1
          end
        end
      end
      if count >= 1 then
        occurrence = count
      end
    end
  end

  local matches = {}
  for _, msg in ipairs(th.messages or {}) do
    if type(msg) == "table" and msg.role == "user" then
      local parsed = thread.composer_context.parse_context_block(msg.text)
      if parsed and parsed.summary == target_summary then
        table.insert(matches, parsed)
      end
    end
  end
  local matched = occurrence and matches[occurrence] or matches[#matches]
  if not matched then
    return nil
  end

  local lines = { matched.summary, string.rep("─", 56) }
  for _, l in ipairs(util.split_lines(matched.raw_context)) do
    table.insert(lines, l)
  end
  return open_readonly_preview("Frozen Context Snapshot", lines, nil)
end

return M
