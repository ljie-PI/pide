--- Dockable PR status panel (`pide://pr/<tab>`) over `pide.ui.panel` and `pide.ui.list`.
local comments = require("pide.comments")
local pr_comments = require("pide.pr.comments")
local pr_delivery = require("pide.pr.delivery")
local pr_investigate = require("pide.pr.investigate")
local pr_status = require("pide.pr.status")
local pr_sync_base = require("pide.pr.sync_base")
local pr_target = require("pide.pr.target")
local pr_update = require("pide.pr.update")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local PANEL_KIND = "pr_status"
local PANEL_WIDTH = 56

local MERGE_STATE_DESCRIPTIONS = {
  CLEAN = "CLEAN (mergeable)",
  BLOCKED = "BLOCKED (required checks or reviews unmet)",
  BEHIND = "BEHIND (base branch has new commits)",
  DIRTY = "DIRTY (merge conflicts with base)",
  UNSTABLE = "UNSTABLE (checks failing or pending)",
  HAS_HOOKS = "HAS_HOOKS (pre-receive hooks configured)",
  DRAFT = "DRAFT (marked as draft PR)",
  UNKNOWN = "UNKNOWN",
}

local CHECK_BADGES = {
  pass = "PASS",
  fail = "FAIL",
  pending = "PEND",
  skipping = "SKIP",
  cancel = "CANC",
}

local panels = {}
local custom_actions = {}
local panel_augroup = nil
local listeners_bound = false
local listener_disposables = util.new_disposables()

---@param tab integer
---@param pinned_ws_id? string
---@return string|nil
local function resolve_ws_id(tab, pinned_ws_id)
  if util.non_empty(pinned_ws_id) and workspace.get(pinned_ws_id) then
    return pinned_ws_id
  end
  local cur_tab = vim.api.nvim_get_current_tabpage()
  if tab and tab ~= cur_tab then
    for _, ws in ipairs(workspace.list()) do
      if ws.tabpage == tab then
        return ws.id
      end
    end
  end
  local active = ui.active_ws_id()
  if active and workspace.get(active) then
    return active
  end
  local ws = workspace.current()
  return ws and ws.id or nil
end

---@param ws_id string|nil
---@param status table|nil
---@return integer
local function count_local_pr_comments(ws_id, status)
  if not ws_id then
    return 0
  end
  local pr_num = status and status.pr and status.pr.number or nil
  local repo = status and status.pr and status.pr.base_repo or nil
  local count = 0
  for _, c in ipairs(comments.list(ws_id, { include_dismissed = false })) do
    if c.origin == "pr_review" and type(c.remote) == "table" then
      local same_num = (pr_num == nil) or (c.remote.pr_number == pr_num)
      local same_repo = (not util.non_empty(repo))
        or (util.non_empty(c.remote.repo) and c.remote.repo:lower() == repo:lower())
      if same_num and same_repo then
        count = count + 1
      end
    end
  end
  return count
end

---@param st table
---@return table|nil
local function focused_row_item(st)
  if not st or not st.win or not vim.api.nvim_win_is_valid(st.win) then
    return nil
  end
  local row = vim.api.nvim_win_get_cursor(st.win)[1]
  return st.rows and st.rows[row] or nil
end

---@param actions table[]
---@param ctx table
local function append_custom_actions(actions, ctx)
  for _, spec in ipairs(custom_actions) do
    local available = true
    local reason = nil
    if type(spec.available) == "function" then
      local ok_call, avail, why = pcall(spec.available, ctx)
      if ok_call then
        available = avail == true
        reason = util.non_empty(why)
      else
        available = false
        reason = tostring(avail)
      end
    elseif spec.available == false then
      available = false
      reason = util.non_empty(spec.reason)
    end
    table.insert(actions, {
      id = spec.id,
      key = spec.key,
      label = spec.label,
      available = available,
      reason = reason,
      handler = function(st)
        if not available then
          util.notify(
            string.format("%s unavailable: %s", spec.label, tostring(reason or "unavailable")),
            vim.log.levels.INFO
          )
          return
        end
        spec.handler(ctx, st)
      end,
    })
  end
end

---@param ws_id string|nil
---@param status table|nil
---@return table[]
local function build_actions(ws_id, status)
  local has_ws = ws_id ~= nil and workspace.get(ws_id) ~= nil
  local branch = status and status.target and status.target.branch or nil
  local detached = branch == "HEAD" and not (status and status.target and status.target.pr_number)
  local has_pr = status ~= nil and status.status == "ready" and type(status.pr) == "table"
  local watching = has_ws and pr_status.is_watching(ws_id) or false
  local failed_checks = pr_investigate.collect_failed_checks(status)

  local refresh_ok = has_ws and not detached
  local refresh_reason = not has_ws and "no active workspace"
    or (detached and "detached HEAD" or nil)

  local comments_ok = has_pr and status.pr.number ~= nil
  local comments_reason = not has_ws and "no active workspace"
    or (not has_pr and "no PR loaded (press r to refresh)" or nil)

  local investigate_ok = has_ws and #failed_checks > 0
  local investigate_reason = not has_ws and "no active workspace"
    or (not has_pr and "no PR loaded (press r to refresh)" or "no failed checks")

  local sync_ok = has_ws and not detached
  local sync_reason = not has_ws and "no active workspace" or (detached and "detached HEAD" or nil)

  local update_ok = has_pr and status.pr.number ~= nil
  local update_reason = not has_ws and "no active workspace"
    or (not has_pr and "no PR loaded (press r to refresh)" or nil)

  local pr_state = has_pr and status.pr.state or nil
  local is_draft = has_pr and status.pr.is_draft == true

  local mark_ready_ok = has_pr and pr_state == "OPEN" and is_draft
  local mark_ready_reason = not has_ws and "no active workspace"
    or (not has_pr and "no PR loaded (press r to refresh)")
    or (pr_state ~= "OPEN" and ("PR is " .. tostring(pr_state or "not open")))
    or (not is_draft and "PR is not a draft" or nil)

  local merge_ok = has_pr and pr_state == "OPEN" and not is_draft
  local merge_reason = not has_ws and "no active workspace"
    or (not has_pr and "no PR loaded (press r to refresh)")
    or (pr_state ~= "OPEN" and ("PR is " .. tostring(pr_state or "not open")))
    or (is_draft and "PR is a draft (mark ready first)" or nil)

  local reopen_ok = has_pr and pr_state == "CLOSED"
  local reopen_reason = not has_ws and "no active workspace"
    or (not has_pr and "no PR loaded (press r to refresh)")
    or (pr_state == "MERGED" and "merged PR cannot be reopened")
    or (pr_state == "OPEN" and "PR is already open")
    or (pr_state ~= "CLOSED" and "PR is not closed" or nil)

  local delete_branch_ok = has_pr and (pr_state == "MERGED" or pr_state == "CLOSED")
  local delete_branch_reason = not has_ws and "no active workspace"
    or (not has_pr and "no PR loaded (press r to refresh)")
    or (pr_state == "OPEN" and "refused while PR is open")
    or (pr_state ~= "MERGED" and pr_state ~= "CLOSED" and "PR state is not merged or closed" or nil)

  local actions = {
    {
      id = "refresh",
      key = "r",
      label = "Refresh PR status",
      available = refresh_ok,
      reason = refresh_reason,
      handler = function()
        if not refresh_ok then
          util.notify("Refresh unavailable: " .. tostring(refresh_reason), vim.log.levels.INFO)
          return
        end
        local res = pr_status.refresh_status(ws_id, { force = true, detailed_checks = true })
        if not res.started and res.error then
          util.notify("PR refresh failed: " .. tostring(res.error), vim.log.levels.WARN)
        end
      end,
    },
    {
      id = "watch",
      key = "w",
      label = watching and "Stop Watch" or "Start Watch",
      available = refresh_ok,
      reason = refresh_reason,
      handler = function()
        if not refresh_ok then
          util.notify("Watch unavailable: " .. tostring(refresh_reason), vim.log.levels.INFO)
          return
        end
        if pr_status.is_watching(ws_id) then
          pr_status.stop_watch(ws_id)
        else
          local ok, err = pr_status.start_watch(ws_id)
          if not ok then
            util.notify("PR Watch failed: " .. tostring(err), vim.log.levels.WARN)
          end
        end
      end,
    },
    {
      id = "comments",
      key = "c",
      label = "Review comments (preview & import)",
      available = comments_ok,
      reason = comments_reason,
      handler = function()
        if not comments_ok then
          util.notify(
            "Review comments unavailable: " .. tostring(comments_reason),
            vim.log.levels.INFO
          )
          return
        end
        pr_comments.import_review_comments(ws_id)
      end,
    },
    {
      id = "investigate_ci",
      key = "i",
      label = "Investigate failed CI check",
      available = investigate_ok,
      reason = investigate_reason,
      handler = function(st)
        if not investigate_ok then
          util.notify(
            "CI investigate unavailable: " .. tostring(investigate_reason),
            vim.log.levels.INFO
          )
          return
        end
        local focused = focused_row_item(st)
        local target_check = nil
        if
          focused
          and focused.kind == "check"
          and focused.check
          and (focused.check.bucket == "fail" or focused.check.bucket == "cancel")
        then
          target_check = focused.check
        end
        pr_investigate.investigate_ci(ws_id, { check = target_check, status = status })
      end,
    },
    {
      id = "sync_base",
      key = "s",
      label = "Sync base (merge / rebase)",
      available = sync_ok,
      reason = sync_reason,
      handler = function()
        if not sync_ok then
          util.notify("Sync base unavailable: " .. tostring(sync_reason), vim.log.levels.INFO)
          return
        end
        pr_sync_base.sync_base(ws_id)
      end,
    },
    {
      id = "update_pr",
      key = "e",
      label = "Edit PR (title & body)",
      available = update_ok,
      reason = update_reason,
      handler = function()
        if not update_ok then
          util.notify("Edit PR unavailable: " .. tostring(update_reason), vim.log.levels.INFO)
          return
        end
        pr_update.update(ws_id, {
          pr_number = status.pr.number,
          repo = status.pr.base_repo,
        })
      end,
    },
    {
      id = "mark_ready",
      key = "R",
      label = "Mark PR ready for review",
      available = mark_ready_ok,
      reason = mark_ready_reason,
      handler = function()
        if not mark_ready_ok then
          util.notify(
            "Mark ready unavailable: " .. tostring(mark_ready_reason),
            vim.log.levels.INFO
          )
          return
        end
        pr_delivery.mark_ready(ws_id, {
          pr_number = status.pr.number,
          repo = status.pr.base_repo,
        })
      end,
    },
    {
      id = "merge_pr",
      key = "M",
      label = "Merge PR (checklist & method)",
      available = merge_ok,
      reason = merge_reason,
      handler = function()
        if not merge_ok then
          util.notify("Merge PR unavailable: " .. tostring(merge_reason), vim.log.levels.INFO)
          return
        end
        pr_delivery.merge(ws_id, {
          pr_number = status.pr.number,
          repo = status.pr.base_repo,
        })
      end,
    },
    {
      id = "reopen_pr",
      key = "o",
      label = "Reopen closed PR",
      available = reopen_ok,
      reason = reopen_reason,
      handler = function()
        if not reopen_ok then
          util.notify("Reopen PR unavailable: " .. tostring(reopen_reason), vim.log.levels.INFO)
          return
        end
        pr_delivery.reopen(ws_id, {
          pr_number = status.pr.number,
          repo = status.pr.base_repo,
        })
      end,
    },
    {
      id = "delete_remote_branch",
      key = "B",
      label = "Delete remote branch",
      available = delete_branch_ok,
      reason = delete_branch_reason,
      handler = function()
        if not delete_branch_ok then
          util.notify(
            "Delete remote branch unavailable: " .. tostring(delete_branch_reason),
            vim.log.levels.INFO
          )
          return
        end
        pr_delivery.delete_remote_branch(ws_id, {
          pr_number = status.pr.number,
          repo = status.pr.base_repo,
        })
      end,
    },
    {
      id = "close",
      key = "q",
      label = "Close panel",
      available = true,
      reason = nil,
      handler = function(st)
        ui.panel.close(PANEL_KIND, { tab = st.tab, restore_focus = true })
      end,
    },
  }

  append_custom_actions(actions, {
    ws_id = ws_id,
    status = status,
    has_pr = has_pr,
    watching = watching,
    failed_checks = failed_checks,
  })
  return actions
end

---@param status table|nil
---@return string
local function format_mergeability(status)
  local pr = status and status.pr or nil
  if not pr then
    return "unknown"
  end
  if pr.state == "MERGED" then
    return "MERGED"
  end
  if pr.state == "CLOSED" then
    return "CLOSED"
  end
  local raw = util.non_empty(pr.merge_state_status)
  if not raw then
    return "unknown"
  end
  return MERGE_STATE_DESCRIPTIONS[raw:upper()] or raw
end

---@param lines string[]
---@param ws_id string|nil
---@param status table|nil
---@param pr table|nil
---@param target table|nil
local function append_pr_header_lines(lines, ws_id, status, pr, target)
  local repo = (pr and pr.base_repo) or (target and target.repo) or "unknown"
  table.insert(lines, "Repo: " .. tostring(repo))

  if not ws_id then
    table.insert(lines, "PR: (no active workspace)")
  elseif not status or status.status == "unknown" then
    table.insert(lines, "PR: unknown (press r to refresh)")
  elseif status.status == "no_pr" then
    table.insert(
      lines,
      string.format("PR: none for branch %s", tostring(target and target.branch or "HEAD"))
    )
  elseif pr then
    local num = pr.number and ("#" .. tostring(pr.number)) or "#?"
    local title = util.non_empty(pr.title) or "(untitled)"
    table.insert(lines, string.format("PR: %s %s", num, title))
    if util.non_empty(pr.url) then
      table.insert(lines, "URL: " .. pr.url)
    end
    table.insert(
      lines,
      string.format(
        "Branch: %s -> %s @ %s",
        tostring(pr.head_ref or (target and target.branch) or "?"),
        tostring(pr.base_ref or "?"),
        pr_target.short_sha(pr.head_sha or (target and target.head_sha))
      )
    )
  end

  local state_label = "unknown"
  if pr and util.non_empty(pr.state) then
    state_label = pr.state .. (pr.is_draft and " (Draft)" or "")
  elseif status and status.status == "no_pr" then
    state_label = "none"
  end
  local review_label = (pr and util.non_empty(pr.review_decision)) or "unknown"
  local watch_label = (status and status.watching) and "on" or "off"

  table.insert(lines, string.format("State: %s · Watch: %s", state_label, watch_label))
  table.insert(lines, "Review: " .. review_label)
  table.insert(lines, "Mergeability: " .. format_mergeability(status))

  if status and (status.stale or util.non_empty(status.error)) then
    local err_msg = util.non_empty(status.error) or "cached data may be outdated"
    table.insert(lines, "Notice [stale]: " .. err_msg)
  end
end

---@param lines string[]
---@param rows table<integer, table>
---@param checks table|nil
local function append_checks_section(lines, rows, checks)
  if not checks or checks.state == "unknown" then
    table.insert(lines, "Checks: unknown")
    return
  end
  table.insert(
    lines,
    string.format(
      "Checks (%s): %d total · %d pass · %d fail · %d pending · %d skip · %d cancel",
      tostring(checks.state),
      checks.total or 0,
      checks.passed or 0,
      checks.failed or 0,
      checks.pending or 0,
      checks.skipped or 0,
      checks.cancelled or 0
    )
  )
  if #(checks.items or {}) == 0 then
    table.insert(lines, "  (no checks reported)")
    return
  end
  for _, chk in ipairs(checks.items) do
    local badge = CHECK_BADGES[chk.bucket] or "????"
    local wf = util.non_empty(chk.workflow) and (" (" .. chk.workflow .. ")") or ""
    local url_suffix = util.non_empty(chk.url) and (" · " .. chk.url) or ""
    local row_nr = #lines + 1
    table.insert(lines, string.format("  [%s] %s%s%s", badge, tostring(chk.name), wf, url_suffix))
    rows[row_nr] = { kind = "check", check = chk }
  end
end

---@param lines string[]
---@param review_cache table|nil
---@param local_pr_count integer
local function append_review_section(lines, review_cache, local_pr_count)
  if review_cache and type(review_cache.summary) == "table" then
    local sm = review_cache.summary
    local partial_tag = review_cache.partial and " [partial]" or ""
    table.insert(
      lines,
      string.format(
        "Review Threads%s: %d unresolved · %d resolved · %d unknown (%d comments)",
        partial_tag,
        sm.unresolved_threads or 0,
        sm.resolved_threads or 0,
        sm.unknown_threads or 0,
        sm.total_comments or 0
      )
    )
  else
    table.insert(lines, "Review Threads: not fetched (press c to preview/import)")
  end
  table.insert(
    lines,
    string.format(
      "Local imported PR comments: %d (local-only; reply/resolve on GitHub)",
      local_pr_count
    )
  )
end

---@param lines string[]
---@param rows table<integer, table>
---@param actions table[]
local function append_actions_section(lines, rows, actions)
  table.insert(lines, "Actions:")
  for _, act in ipairs(actions) do
    local key_tag = act.key and ("[" .. act.key .. "] ") or "    "
    local avail_tag = act.available and "available"
      or ("unavailable (" .. tostring(act.reason or "unavailable") .. ")")
    local row_nr = #lines + 1
    table.insert(lines, string.format("  %s%s — %s", key_tag, act.label, avail_tag))
    rows[row_nr] = { kind = "action", action = act }
  end
end

---@param st table
local function render_panel(st)
  if not st or not st.buf or not vim.api.nvim_buf_is_valid(st.buf) then
    return
  end

  local ws_id = resolve_ws_id(st.tab, st.pinned_ws_id)
  st.ws_id = ws_id
  local status = ws_id and pr_status.get_cached_status(ws_id) or nil
  local pr = status and status.pr or nil
  local target = status and status.target or nil
  local checks = status and status.checks or nil
  local review_cache = ws_id and pr_comments.get_cached_review_comments(ws_id) or nil
  local local_pr_count = count_local_pr_comments(ws_id, status)
  local actions = build_actions(ws_id, status)

  local width = (st.win and vim.api.nvim_win_is_valid(st.win))
      and vim.api.nvim_win_get_width(st.win)
    or PANEL_WIDTH
  local sep = string.rep("─", math.max(20, width - 2))

  local lines = {}
  local rows = {}
  append_pr_header_lines(lines, ws_id, status, pr, target)
  table.insert(lines, sep)
  append_checks_section(lines, rows, checks)
  table.insert(lines, sep)
  append_review_section(lines, review_cache, local_pr_count)
  table.insert(lines, sep)
  append_actions_section(lines, rows, actions)

  st.actions = actions
  st.rows = rows
  ui.list.render_readonly(st.buf, st.win, lines, rows)
end

local function refresh_open_panels()
  for tab, st in pairs(panels) do
    if vim.api.nvim_tabpage_is_valid(tab) and util.is_valid_win_in_tab(st.win, tab) then
      render_panel(st)
    end
  end
end

---@param st table
---@param action_id string
local function invoke_action_by_id(st, action_id)
  render_panel(st)
  for _, act in ipairs(st.actions or {}) do
    if act.id == action_id then
      act.handler(st)
      return
    end
  end
end

---@param st table
local function activate_focused_row(st)
  local item = focused_row_item(st)
  if not item then
    return
  end
  if item.kind == "action" and item.action then
    item.action.handler(st)
  elseif item.kind == "check" and item.check then
    if item.check.bucket == "fail" or item.check.bucket == "cancel" then
      pr_investigate.investigate_ci(st.ws_id, { check = item.check })
    else
      util.notify(
        string.format(
          "Check %s is %s (investigation applies to failed checks)",
          tostring(item.check.name),
          tostring(item.check.bucket)
        ),
        vim.log.levels.INFO
      )
    end
  end
end

local function bind_panel_keys(st)
  local keys = {
    {
      "r",
      function()
        invoke_action_by_id(st, "refresh")
      end,
      desc = "Refresh PR status",
    },
    {
      "w",
      function()
        invoke_action_by_id(st, "watch")
      end,
      desc = "Toggle PR Watch",
    },
    {
      "c",
      function()
        invoke_action_by_id(st, "comments")
      end,
      desc = "Preview and import PR review comments",
    },
    {
      "i",
      function()
        invoke_action_by_id(st, "investigate_ci")
      end,
      desc = "Investigate failed CI check",
    },
    {
      "s",
      function()
        invoke_action_by_id(st, "sync_base")
      end,
      desc = "Confirm and sync branch with base (merge or rebase)",
    },
    {
      "e",
      function()
        invoke_action_by_id(st, "update_pr")
      end,
      desc = "Edit existing PR title and body",
    },
    {
      "R",
      function()
        invoke_action_by_id(st, "mark_ready")
      end,
      desc = "Mark open draft PR ready for review",
    },
    {
      "M",
      function()
        invoke_action_by_id(st, "merge_pr")
      end,
      desc = "Inspect merge checklist and merge PR",
    },
    {
      "o",
      function()
        invoke_action_by_id(st, "reopen_pr")
      end,
      desc = "Reopen closed PR",
    },
    {
      "B",
      function()
        invoke_action_by_id(st, "delete_remote_branch")
      end,
      desc = "Delete verified remote branch",
    },
    {
      "<CR>",
      function()
        activate_focused_row(st)
      end,
      desc = "Run focused PR action or investigate failed check",
    },
  }
  for _, spec in ipairs(custom_actions) do
    if util.non_empty(spec.key) then
      table.insert(keys, {
        spec.key,
        function()
          invoke_action_by_id(st, spec.id)
        end,
        desc = spec.label,
      })
    end
  end
  ui.bind_buf_keys(st.buf, keys)
end

---@param st table
---@param spec PidePrPanelActionSpec
---@param prev_key? string
local function sync_custom_action_key(st, spec, prev_key)
  if not st or not st.buf or not vim.api.nvim_buf_is_valid(st.buf) then
    return
  end
  if util.non_empty(prev_key) and prev_key ~= spec.key then
    pcall(vim.keymap.del, "n", prev_key, { buffer = st.buf })
  end
  if util.non_empty(spec.key) then
    ui.bind_buf_keys(st.buf, {
      {
        spec.key,
        function()
          invoke_action_by_id(st, spec.id)
        end,
        desc = spec.label,
      },
    })
  end
end

local function ensure_hooks()
  if not panel_augroup then
    panel_augroup = vim.api.nvim_create_augroup("PidePrPanel", { clear = true })
    vim.api.nvim_create_autocmd("TabClosed", {
      group = panel_augroup,
      callback = function()
        for tab in pairs(panels) do
          if not vim.api.nvim_tabpage_is_valid(tab) then
            panels[tab] = nil
          end
        end
      end,
    })
    vim.api.nvim_create_autocmd("TabEnter", {
      group = panel_augroup,
      callback = function()
        vim.schedule(refresh_open_panels)
      end,
    })
  end
  if not listeners_bound then
    listener_disposables.dispose()
    listener_disposables.add({
      pr_status.on_event(function()
        vim.schedule(refresh_open_panels)
      end),
      pr_comments.on_change(function()
        vim.schedule(refresh_open_panels)
      end),
      comments.on_change(function()
        vim.schedule(refresh_open_panels)
      end),
    })
    listeners_bound = true
  end
end

---@class PidePrPanelActionSpec
---@field id string
---@field key? string
---@field label string
---@field available? boolean|fun(ctx: table): (boolean, string?)
---@field reason? string
---@field handler fun(ctx: table, st: table)

---@param spec PidePrPanelActionSpec
function M.register_action(spec)
  assert(type(spec) == "table", "PR panel action spec must be a table")
  assert(util.non_empty(spec.id), "PR panel action id is required")
  assert(util.non_empty(spec.label), "PR panel action label is required")
  assert(type(spec.handler) == "function", "PR panel action handler is required")
  local prev_key = nil
  local replaced = false
  for i, existing in ipairs(custom_actions) do
    if existing.id == spec.id then
      prev_key = existing.key
      custom_actions[i] = spec
      replaced = true
      break
    end
  end
  if not replaced then
    table.insert(custom_actions, spec)
  end
  for _, st in pairs(panels) do
    sync_custom_action_key(st, spec, prev_key)
  end
  refresh_open_panels()
end

---@param ws_id? string
---@param opts? { refresh?: boolean }
---@return table|nil, string|nil
function M.open(ws_id, opts)
  opts = type(opts) == "table" and opts or {}
  ensure_hooks()

  local tab = vim.api.nvim_get_current_tabpage()
  local st = ui.panel.open(PANEL_KIND)
  if not st then
    return nil, "failed to open PR status panel"
  end
  st.pinned_ws_id = util.non_empty(ws_id)
  panels[tab] = st
  render_panel(st)

  if opts.refresh == true then
    local target_ws = resolve_ws_id(tab, st.pinned_ws_id)
    if target_ws then
      pr_status.refresh_status(target_ws, { force = false, detailed_checks = true })
    end
  end

  return st, nil
end

---@param tabpage? integer
---@param opts? { restore_focus?: boolean }
---@return boolean
function M.close(tabpage, opts)
  opts = opts or {}
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  return ui.panel.close(PANEL_KIND, { tab = tab, restore_focus = opts.restore_focus })
end

---@param ws_id? string
---@param opts? { refresh?: boolean }
---@return table|nil
function M.toggle(ws_id, opts)
  local tab = vim.api.nvim_get_current_tabpage()
  if ui.panel.current(PANEL_KIND, tab) then
    M.close(tab)
    return nil
  end
  return M.open(ws_id, opts)
end

---@param tabpage? integer
---@return table|nil
function M.current(tabpage)
  return ui.panel.current(PANEL_KIND, tabpage)
end

function M.refresh()
  refresh_open_panels()
end

function M.reset()
  listener_disposables.dispose()
  listeners_bound = false
  if panel_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, panel_augroup)
    panel_augroup = nil
  end
  ui.panel.reset(PANEL_KIND)
  panels = {}
  custom_actions = {}
end

ui.panel.register(PANEL_KIND, {
  name = function(tab)
    return "pide://pr/" .. tostring(tab)
  end,
  split_cmd = string.format("botright %dvsplit", PANEL_WIDTH),
  fix_dim = "winfixwidth",
  winbar = " PR Status ",
  cursorline = true,
  signcolumn = "no",
  bufhidden = "hide",
  refresh_winbars = function(tab)
    ui.refresh_winbars(tab)
  end,
  render = render_panel,
  move = function(st, delta)
    ui.list.move_cursor(st.win, ui.list.sorted_keys(st.rows or {}), delta)
  end,
  create_state = function(args)
    return {
      tab = args.tab,
      win = args.win,
      buf = args.buf,
      origin_win = args.origin_win,
      rows = {},
      actions = {},
      ws_id = nil,
      pinned_ws_id = nil,
    }
  end,
  bind = function(st, _)
    bind_panel_keys(st)
  end,
})

return M
