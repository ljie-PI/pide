--- Bottom two-page Shelf dock (`pide://queue/<tab>` <-> `pide://background/<tab>`).
local background = require("pide.background")
local buffers = require("pide.ui.buffers")
local floats = require("pide.ui.floats")
local list = require("pide.ui.list")
local panel = require("pide.ui.panel")
local tab_session = require("pide.ui.tab_session")
local tabline = require("pide.ui.tabline")
local thread = require("pide.thread")
local util = require("pide.util")
local views = require("pide.ui.views")
local workspace = require("pide.workspace")

local M = {}

local SHELF_HEIGHT = 6
local LOG_TAIL_LINES = 200

local VALID_PAGES = {
  queue = true,
  background = true,
}

local shelf_augroup = nil
local listeners_bound = false
local listener_disposables = util.new_disposables()
local pending_open_page = nil

---@param page string|nil
---@return "queue"|"background"|nil
local function normalize_page(page)
  if type(page) == "string" and VALID_PAGES[page] then
    return page
  end
  return nil
end

---@param page any
---@param allow_nil? boolean
---@return "queue"|"background"|nil, string|nil
local function validate_page(page, allow_nil)
  if page == nil and allow_nil then
    return nil, nil
  end
  local normalized = normalize_page(page)
  if not normalized then
    return nil, "invalid shelf page: " .. tostring(page)
  end
  return normalized, nil
end

---@param page "queue"|"background"
---@return string
local function format_winbar(page)
  local queue_label = page == "queue" and "[Queue]" or "Queue"
  local bg_label = page == "background" and "[Background]" or "Background"
  local queue_seg = util.click_seg("pide.ui", "_click_shelf_page", 1, queue_label)
  local bg_seg = util.click_seg("pide.ui", "_click_shelf_page", 2, bg_label)
  return string.format(" %s · %s  (<Tab> switch) ", queue_seg, bg_seg)
end

---@param cmd any
---@return string
local function format_command(cmd)
  if type(cmd) == "table" then
    return table.concat(cmd, " ")
  end
  return tostring(cmd or "")
end

local function format_queue_item_line(label, item)
  local preview = (item.text or ""):gsub("\n", " ")
  local att_n = #(item.attachments or {})
  local att_tag = att_n > 0 and string.format("[%d img] ", att_n) or ""
  local ref_n = #(item.refs or {})
  local ref_tag = ref_n > 0 and string.format("[%d ref] ", ref_n) or ""
  local status_tag = ""
  if item.historical == true and not vim.startswith(label, "history/") then
    status_tag = "[history] "
  elseif item.phase == "unknown" then
    local reason = util.non_empty(item.unknown_reason) or "unconfirmed"
    status_tag = string.format("[unknown: %s] ", reason)
  end
  return string.format(" [%s] %s%s%s%s", label, status_tag, ref_tag, att_tag, preview)
end

local function render_queue(st)
  local th = tabline.resolve_active_thread()
  st.thread_id = th and th.id or nil
  local header = th and ("Queue · " .. th.title) or "Queue · (no active thread)"
  local lines = {
    header .. "  (r withdraw · d remove · D clear · m reroute · y copy · <Tab> bg · q close)",
  }
  if th then
    local modes = thread.queue_modes(th.id)
    table.insert(
      lines,
      string.format("Modes: steer=%s · follow-up=%s", modes.steering, modes.follow_up)
    )
  end
  table.insert(lines, string.rep("─", 64))
  local rows = {}

  if th then
    for _, item in ipairs(th.queue.steering or {}) do
      if item.historical ~= true then
        local row_nr = #lines + 1
        table.insert(lines, format_queue_item_line("steer", item))
        rows[row_nr] = { lane = "steering", id = item.id, text = item.text }
      end
    end
    for _, item in ipairs(th.queue.follow_up or {}) do
      if item.historical ~= true then
        local row_nr = #lines + 1
        table.insert(lines, format_queue_item_line("follow-up", item))
        rows[row_nr] = { lane = "follow_up", id = item.id, text = item.text }
      end
    end
    local hist = thread.historical_queue(th.id)
    if #hist > 0 then
      table.insert(lines, "── Historical (read-only · y copy) ──")
      for idx, item in ipairs(hist) do
        local row_nr = #lines + 1
        local tag = item.lane == "steering" and "history/steer" or "history/follow-up"
        table.insert(lines, format_queue_item_line(tag, item))
        rows[row_nr] = {
          lane = item.lane or "follow_up",
          id = item.id,
          index = idx,
          historical = true,
          text = item.text,
        }
      end
    end
  end

  if next(rows) == nil then
    table.insert(lines, "  (queue empty)")
  end
  if list.render_readonly(st.buf, st.win, lines, rows) then
    st.rows = rows
  end
end

local function resolve_active_ws()
  local ws = workspace.current()
  if ws then
    return ws
  end
  local ws_id = tabline.active_ws_id()
  return ws_id and workspace.get(ws_id) or nil
end

local function format_background_thread_target(task)
  local tid = type(task) == "table"
      and (util.non_empty(task.thread_id) or util.non_empty(task.parent_thread_id))
    or nil
  if not tid then
    return nil
  end
  local th = thread.get(tid)
  if th then
    return string.format("%s (%s)", th.title or tid, tid)
  end
  return string.format("%s (removed)", tid)
end

local function format_background_task_line(task)
  local parts = {
    string.format("[%s]", tostring(task.status or "unknown")),
    tostring(task.task_id or ""),
  }
  if task.exit_code ~= nil then
    table.insert(parts, string.format("exit=%d", task.exit_code))
  elseif task.signal ~= nil then
    table.insert(parts, string.format("sig=%d", task.signal))
  end
  local target = format_background_thread_target(task)
  if target then
    table.insert(parts, "thread=" .. target)
  end
  local reason = tostring(task.reason or ""):gsub("%s+", " ")
  if reason ~= "" then
    table.insert(parts, reason)
  end
  local cmd = format_command(task.command):gsub("%s+", " ")
  if cmd ~= "" then
    table.insert(parts, "cmd=" .. cmd)
  end
  if util.non_empty(task.log_path) then
    table.insert(parts, "log=" .. task.log_path)
  end
  return " " .. table.concat(parts, " · ")
end

local function render_background(st)
  local ws = resolve_active_ws()
  st.ws_id = ws and ws.id or nil
  local ws_label = ws and ws.name or "(no active workspace)"
  local header =
    string.format("Background · %s  (<CR> log · X stop · <Tab> queue · q close)", ws_label)
  local lines = { header, string.rep("─", 64) }
  local rows = {}

  local tasks = ws and background.list(ws.id) or {}
  for _, task in ipairs(tasks) do
    local row_nr = #lines + 1
    table.insert(lines, format_background_task_line(task))
    rows[row_nr] = task.task_id
  end

  if next(rows) == nil then
    table.insert(lines, "  (no background tasks)")
  end
  if list.render_readonly(st.buf, st.win, lines, rows) then
    st.rows = rows
  end
end

local function render_shelf(st)
  if not st then
    return
  end
  local page = normalize_page(st.page) or "queue"
  st.page = page
  if st.win and vim.api.nvim_win_is_valid(st.win) then
    vim.wo[st.win].winbar = format_winbar(page)
  end
  if page == "background" then
    render_background(st)
  else
    render_queue(st)
  end
end

local function open_task_log_preview(task_id)
  local out, err = background.output(task_id, { tail_lines = LOG_TAIL_LINES })
  if not out then
    util.notify("Failed to read background log: " .. tostring(err), vim.log.levels.WARN)
    return nil
  end
  local task = background.get(task_id)

  local exit_str
  if out.exit_code ~= nil then
    exit_str = tostring(out.exit_code)
  elseif out.signal ~= nil then
    exit_str = "signal " .. tostring(out.signal)
  else
    exit_str = "-"
  end

  local lines = {
    "Task:      " .. tostring(out.task_id),
    "Status:    " .. tostring(out.status),
    "Exit code: " .. exit_str,
    "Reason:    " .. tostring(out.reason or ""),
  }
  local target = format_background_thread_target(task)
  if target then
    table.insert(lines, "Thread:    " .. target)
  end
  if task and task.command then
    table.insert(lines, "Command:   " .. format_command(task.command))
  end
  local log_line = "Log path:  " .. tostring(out.log_path or "")
  if out.truncated then
    log_line = log_line .. " (truncated)"
  end
  table.insert(lines, log_line)
  table.insert(lines, string.rep("─", 60))

  local body = out.text or ""
  if body == "" then
    table.insert(lines, "(no log output)")
  else
    local split_lines = vim.split(body, "\n", { plain = true })
    if #split_lines > 1 and split_lines[#split_lines] == "" then
      table.remove(split_lines)
    end
    for _, line in ipairs(split_lines) do
      table.insert(lines, line)
    end
  end

  local width = math.max(56, math.min(vim.o.columns - 8, 96))
  local height = math.max(10, math.min(vim.o.lines - 8, math.max(#lines, 14)))
  local handle = floats.open({
    relative = "editor",
    lines = lines,
    width = width,
    height = height,
    title = "Background Log · " .. tostring(out.task_id),
    footer = "j/k scroll · q / Esc close",
    focus = true,
    modifiable = false,
  })
  vim.wo[handle.win].wrap = true
  panel.bind_buf_keys(handle.buf, {
    {
      "q",
      function()
        handle.close({ restore_focus = true })
      end,
      desc = "Close background log preview",
    },
    {
      "<Esc>",
      function()
        handle.close({ restore_focus = true })
      end,
      desc = "Close background log preview",
    },
  })
  return handle
end

local apply_page

---@param tab integer
---@return table|nil, table|nil
local function selected_queue_item(tab)
  local cur = panel.current("shelf", tab)
  if not cur then
    return nil, nil
  end
  local row = vim.api.nvim_win_get_cursor(cur.win)[1]
  local target = cur.rows[row]
  if not target or not cur.thread_id then
    util.notify("No queued item selected", vim.log.levels.INFO)
    return cur, nil
  end
  return cur, target
end

---@param tab integer
---@return table|nil, string|nil
local function selected_task(tab)
  local cur = panel.current("shelf", tab)
  if not cur then
    return nil, nil
  end
  local row = vim.api.nvim_win_get_cursor(cur.win)[1]
  local task_id = cur.rows[row]
  if not task_id then
    util.notify("No background task selected", vim.log.levels.INFO)
    return cur, nil
  end
  return cur, task_id
end

local function lane_label(lane)
  return lane == "steering" and "steer" or "follow-up"
end

local function format_target_label(target)
  return string.format("%s (%s)", tostring(target.id or "?"), lane_label(target.lane))
end

local function count_live_user_lanes(th)
  local steering, follow_up = 0, 0
  if not th or type(th.queue) ~= "table" then
    return 0, 0
  end
  for _, item in ipairs(th.queue.steering or {}) do
    if item.historical ~= true then
      steering = steering + 1
    end
  end
  for _, item in ipairs(th.queue.follow_up or {}) do
    if item.historical ~= true then
      follow_up = follow_up + 1
    end
  end
  return steering, follow_up
end

local function notify_replay_outcome(success_msg, reconciliation)
  local failed_n = reconciliation and #(reconciliation.failed or {}) or 0
  local unknown_n = reconciliation and #(reconciliation.unknown or {}) or 0
  if failed_n > 0 or unknown_n > 0 then
    util.notify(
      string.format(
        "%s, but replay had %d failed and %d unknown item(s)",
        success_msg,
        failed_n,
        unknown_n
      ),
      vim.log.levels.WARN
    )
    return failed_n, unknown_n
  end
  util.notify(success_msg, vim.log.levels.INFO)
  return 0, 0
end

local function notify_queue_op_error(op_label, target_label, err)
  local msg = tostring(err)
  if msg:find("already consumed", 1, true) then
    util.notify(
      string.format("Queued prompt %s was already consumed", target_label),
      vim.log.levels.INFO
    )
    return
  end
  util.notify(
    string.format("%s failed for %s: %s", op_label, target_label, msg),
    vim.log.levels.WARN
  )
end

local function has_failed_replay(detail)
  return detail ~= nil
    and detail.reconciliation ~= nil
    and #(detail.reconciliation.failed or {}) > 0
end

local function refresh_after_queue_op(tab, thread_id, sync_composer)
  if sync_composer and thread_id then
    buffers.sync_composer_from_thread(thread_id)
  end
  local cur = panel.current("shelf", tab)
  if cur then
    render_shelf(cur)
  end
  views.refresh_winbars()
end

local function require_live_queue_target(tab)
  local cur, target = selected_queue_item(tab)
  if not cur or not target then
    return nil, nil
  end
  if target.historical then
    util.notify(
      string.format(
        "Historical queue item %s is read-only (y to copy)",
        tostring(target.id or target.index or "?")
      ),
      vim.log.levels.INFO
    )
    return nil, nil
  end
  return cur, target
end

local function open_clear_confirm(tab, thread_id, steer_n, follow_n)
  local total = steer_n + follow_n
  return floats.open_picker({
    title = string.format("Clear Queue · %d steer · %d follow-up", steer_n, follow_n),
    footer = "j/k move · Enter confirm (default: Cancel) · Esc close",
    items = {
      { label = "Cancel (keep queued items)", key = "n", action = "cancel" },
      {
        label = string.format(
          "Clear %d active user item(s) (%d steer, %d follow-up)",
          total,
          steer_n,
          follow_n
        ),
        key = "y",
        action = "confirm",
      },
    },
    on_select = function(choice)
      if not choice or choice.action ~= "confirm" then
        return
      end
      local res, err, detail = thread.clear_user_queue(thread_id)
      if not res then
        local rem = detail and detail.remaining_ids or nil
        local suffix = (type(rem) == "table" and #rem > 0)
            and (" (remaining: " .. table.concat(rem, ", ") .. ")")
          or ""
        util.notify("Clear queue failed: " .. tostring(err) .. suffix, vim.log.levels.WARN)
      elseif res.status == "partial" then
        local rem = res.remaining_ids or res.unknown_ids or {}
        util.notify(
          string.format(
            "Cleared %d queued item(s); remaining/unknown: %s",
            res.count,
            table.concat(rem, ", ")
          ),
          vim.log.levels.WARN
        )
      elseif res.status == "consumed" then
        util.notify("Queued items were already consumed", vim.log.levels.INFO)
      else
        util.notify(string.format("Cleared %d queued user item(s)", res.count), vim.log.levels.INFO)
      end
      refresh_after_queue_op(tab, thread_id, false)
    end,
  })
end

local function handle_withdraw_queue_item(tab)
  local cur, target = require_live_queue_target(tab)
  if not cur or not target then
    return
  end
  local label = format_target_label(target)
  local rolled, err, detail = thread.withdraw_queue_item(cur.thread_id, target.lane, target.id)
  if not rolled then
    notify_queue_op_error("Withdraw", label, err)
    refresh_after_queue_op(tab, cur.thread_id, has_failed_replay(detail))
    return
  end
  notify_replay_outcome("Withdrew " .. label .. " into Composer draft", rolled.reconciliation)
  refresh_after_queue_op(tab, cur.thread_id, true)
end

local function handle_remove_queue_item(tab)
  local cur, target = require_live_queue_target(tab)
  if not cur or not target then
    return
  end
  local label = format_target_label(target)
  local removed, err, detail = thread.remove_queue_item(cur.thread_id, target.lane, target.id)
  if not removed then
    notify_queue_op_error("Remove", label, err)
    refresh_after_queue_op(tab, cur.thread_id, has_failed_replay(detail))
    return
  end
  local failed_n = notify_replay_outcome("Removed queued item " .. label, removed.reconciliation)
  refresh_after_queue_op(tab, cur.thread_id, failed_n > 0)
end

local function handle_clear_user_queue(tab)
  local cur = panel.current("shelf", tab)
  if not cur or not cur.thread_id then
    util.notify("No active thread", vim.log.levels.INFO)
    return
  end
  local th = thread.get(cur.thread_id)
  local steer_n, follow_n = count_live_user_lanes(th)
  if steer_n + follow_n == 0 then
    util.notify("No active user queue items to clear", vim.log.levels.INFO)
    return
  end
  open_clear_confirm(tab, cur.thread_id, steer_n, follow_n)
end

local function handle_reroute_queue_item(tab)
  local cur, target = require_live_queue_target(tab)
  if not cur or not target then
    return
  end
  local label = format_target_label(target)
  local moved, err, detail = thread.reroute_queue_item(cur.thread_id, target.lane, target.id)
  if not moved then
    notify_queue_op_error("Reroute", label, err)
    refresh_after_queue_op(tab, cur.thread_id, has_failed_replay(detail))
    return
  end
  local dest = lane_label(moved.to_lane)
  local prefix = moved.status == "handled"
      and string.format("Rerouted %s -> %s (handled)", label, dest)
    or string.format("Rerouted %s -> %s", label, dest)
  local failed_n = notify_replay_outcome(prefix, moved.reconciliation)
  refresh_after_queue_op(tab, cur.thread_id, failed_n > 0)
end

local function bind_page_keys(tab, page, buf)
  local keys = {
    {
      "j",
      function()
        local cur = panel.current("shelf", tab)
        if cur then
          list.move_cursor(cur.win, list.sorted_keys(cur.rows), 1)
        end
      end,
    },
    {
      "k",
      function()
        local cur = panel.current("shelf", tab)
        if cur then
          list.move_cursor(cur.win, list.sorted_keys(cur.rows), -1)
        end
      end,
    },
    {
      "q",
      function()
        panel.close("shelf", { tab = tab, restore_focus = true })
      end,
    },
    {
      "<Esc>",
      function()
        panel.close("shelf", { tab = tab, restore_focus = true })
      end,
    },
    {
      "<Tab>",
      function()
        local cur = panel.current("shelf", tab)
        if cur then
          local next_page = cur.page == "queue" and "background" or "queue"
          apply_page(cur, next_page)
        end
      end,
      desc = "Switch Shelf page (Queue <-> Background)",
    },
    {
      "1",
      function()
        local cur = panel.current("shelf", tab)
        if cur then
          apply_page(cur, "queue")
        end
      end,
      desc = "Switch Shelf to Queue page",
    },
    {
      "2",
      function()
        local cur = panel.current("shelf", tab)
        if cur then
          apply_page(cur, "background")
        end
      end,
      desc = "Switch Shelf to Background page",
    },
  }

  if page == "queue" then
    table.insert(keys, {
      "r",
      function()
        handle_withdraw_queue_item(tab)
      end,
      desc = "Withdraw selected queued item into Composer draft",
    })
    table.insert(keys, {
      "d",
      function()
        handle_remove_queue_item(tab)
      end,
      desc = "Remove selected queued item without refilling Composer",
    })
    table.insert(keys, {
      "D",
      function()
        handle_clear_user_queue(tab)
      end,
      desc = "Clear active user queue items after confirmation",
    })
    table.insert(keys, {
      "m",
      function()
        handle_reroute_queue_item(tab)
      end,
      desc = "Move selected queued item to the other user lane",
    })
    table.insert(keys, {
      "y",
      function()
        local cur, target = selected_queue_item(tab)
        if not cur or not target then
          return
        end
        local text = target.text or ""
        if target.historical then
          local copied, err =
            thread.copy_historical_queue_item(cur.thread_id, target.id or target.index)
          if not copied then
            util.notify("Copy failed: " .. tostring(err), vim.log.levels.WARN)
            return
          end
          text = copied.text or ""
        end
        vim.fn.setreg('"', text)
        pcall(vim.fn.setreg, "+", text)
        util.notify("Copied queued prompt to register", vim.log.levels.INFO)
      end,
      desc = "Copy selected queued or historical prompt",
    })
  elseif page == "background" then
    table.insert(keys, {
      "<CR>",
      function()
        local _, task_id = selected_task(tab)
        if task_id then
          open_task_log_preview(task_id)
        end
      end,
      desc = "Inspect selected background task log",
    })
    table.insert(keys, {
      "X",
      function()
        local cur, task_id = selected_task(tab)
        if not cur or not task_id then
          return
        end
        local ok, err = background.stop(task_id)
        if not ok then
          if err == "task_not_running" then
            util.notify("Background task is not running: " .. task_id, vim.log.levels.INFO)
          elseif err == "read_only" then
            util.notify("Workspace is read-only; cannot stop background task", vim.log.levels.WARN)
          else
            util.notify("Stop background task failed: " .. tostring(err), vim.log.levels.WARN)
          end
          render_shelf(cur)
          return
        end
        util.notify("Stopped background task: " .. task_id, vim.log.levels.INFO)
        render_shelf(cur)
      end,
      desc = "Stop selected background task",
    })
  end

  panel.bind_buf_keys(buf, keys)
end

local function ensure_page_buf(st, page)
  st.bufs = st.bufs or {}
  local existing = st.bufs[page]
  if existing and vim.api.nvim_buf_is_valid(existing) then
    return existing
  end
  local buf = panel.create_scratch_buf({
    name = tab_session.make_uri(page, st.tab),
    reuse = true,
    bufhidden = "hide",
    modifiable = false,
  })
  st.bufs[page] = buf
  return buf
end

apply_page = function(st, page)
  if not st or not util.is_valid_win_in_tab(st.win, st.tab) then
    return nil, "shelf is not open"
  end
  local target_page, err = validate_page(page)
  if not target_page then
    return nil, err
  end

  local buf = ensure_page_buf(st, target_page)
  if vim.api.nvim_win_get_buf(st.win) ~= buf then
    local saved_height = vim.api.nvim_win_get_height(st.win)
    vim.wo[st.win].winfixbuf = false
    vim.api.nvim_win_set_buf(st.win, buf)
    vim.wo[st.win].winfixbuf = true
    vim.wo[st.win].winfixheight = true
    vim.wo[st.win].number = false
    vim.wo[st.win].relativenumber = false
    vim.wo[st.win].cursorline = true
    vim.wo[st.win].wrap = false
    pcall(vim.api.nvim_win_set_height, st.win, saved_height)
  end

  st.page = target_page
  st.buf = buf
  bind_page_keys(st.tab, target_page, buf)
  render_shelf(st)
  return st, nil
end

local function refresh_open_shelf()
  local cur_tab = vim.api.nvim_get_current_tabpage()
  local st = panel.tab_states("shelf")[cur_tab]
  if st and util.is_valid_win_in_tab(st.win, cur_tab) then
    render_shelf(st)
  end
end

local function delete_state_bufs(st)
  if type(st) ~= "table" then
    return
  end
  local seen = {}
  local function maybe_delete(buf)
    if
      buf
      and not seen[buf]
      and vim.api.nvim_buf_is_valid(buf)
      and #vim.fn.win_findbuf(buf) == 0
    then
      seen[buf] = true
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end
  maybe_delete(st.buf)
  if type(st.bufs) == "table" then
    for _, buf in pairs(st.bufs) do
      maybe_delete(buf)
    end
  end
end

local function prune_closed_tabs()
  tab_session.prune_invalid_tabs(panel.tab_states("shelf"), function(_, st)
    delete_state_bufs(st)
  end)
end

local function ensure_hooks()
  if not shelf_augroup then
    shelf_augroup = vim.api.nvim_create_augroup("PideShelfPanel", { clear = true })
    vim.api.nvim_create_autocmd("TabEnter", {
      group = shelf_augroup,
      callback = function()
        vim.schedule(refresh_open_shelf)
      end,
    })
  end
  if not listeners_bound then
    listener_disposables.add({
      tab_session.on_tab_closed(prune_closed_tabs),
      thread.on_event(function(ev)
        if
          ev
          and (
            ev.type == "status_changed"
            or ev.type == "queue_changed"
            or ev.type == "queue_modes_changed"
            or ev.type == "thread_created"
            or ev.type == "thread_renamed"
            or ev.type == "thread_deleted"
          )
        then
          vim.schedule(refresh_open_shelf)
        end
      end),
      background.on_event(function()
        vim.schedule(refresh_open_shelf)
      end),
      workspace.on_event(function()
        vim.schedule(refresh_open_shelf)
      end),
      tabline.on_after_switch(function()
        vim.schedule(refresh_open_shelf)
      end),
    })
    listeners_bound = true
  end
end

panel.register("shelf", {
  name = function(tab)
    return tab_session.make_uri(pending_open_page or "queue", tab)
  end,
  split_cmd = string.format("botright %dsplit", SHELF_HEIGHT),
  fix_dim = "winfixheight",
  bufhidden = "hide",
  winbar = format_winbar("queue"),
  create_state = function(args)
    local page = pending_open_page or "queue"
    local bufs = {}
    if args.prev and type(args.prev.bufs) == "table" then
      for k, b in pairs(args.prev.bufs) do
        if vim.api.nvim_buf_is_valid(b) then
          bufs[k] = b
        end
      end
    end
    bufs[page] = args.buf
    return {
      tab = args.tab,
      win = args.win,
      buf = args.buf,
      bufs = bufs,
      page = page,
      origin_win = args.origin_win,
      rows = {},
    }
  end,
  render = render_shelf,
  move = function(st, delta)
    list.move_cursor(st.win, list.sorted_keys(st.rows), delta)
  end,
  bind = function(st, tab)
    bind_page_keys(tab, st.page, st.buf)
  end,
})

---@param fn fun(ev: { kind: "shelf", open: boolean, tab: integer })
---@return fun() unsubscribe
function M.on_toggle(fn)
  return panel.on_toggle("shelf", fn)
end

---@param opts? { page?: "queue"|"background" }
---@return table|nil, string|nil
function M.open(opts)
  opts = opts or {}
  local page, err = validate_page(opts.page, true)
  if err then
    return nil, err
  end
  ensure_hooks()

  local tab = vim.api.nvim_get_current_tabpage()
  local existing = panel.current("shelf", tab)
  if existing then
    if page and existing.page ~= page then
      apply_page(existing, page)
    else
      render_shelf(existing)
    end
    vim.api.nvim_set_current_win(existing.win)
    return existing, nil
  end

  pending_open_page = page or "queue"
  local ok, res = pcall(panel.open, "shelf")
  pending_open_page = nil
  if not ok then
    error(res)
  end
  return res, nil
end

---@return table|nil
function M.open_background()
  return (M.open({ page = "background" }))
end

---@param tabpage? integer
---@return boolean
function M.close(tabpage)
  return panel.close("shelf", { tab = tabpage, restore_focus = true })
end

---@param opts? { page?: "queue"|"background" }
---@return table|nil, string|nil
function M.toggle(opts)
  opts = opts or {}
  local page, err = validate_page(opts.page, true)
  if err then
    return nil, err
  end
  ensure_hooks()

  local tab = vim.api.nvim_get_current_tabpage()
  local existing = panel.current("shelf", tab)
  if existing then
    if page and existing.page ~= page then
      apply_page(existing, page)
      vim.api.nvim_set_current_win(existing.win)
      return existing, nil
    end
    panel.close("shelf", { tab = tab, restore_focus = true })
    return nil, nil
  end
  return M.open(opts)
end

---@param page? "queue"|"background"
---@param tabpage? integer
---@return table|nil, string|nil
function M.switch_page(page, tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  local st = panel.current("shelf", tab)
  if not st then
    return nil, "shelf is not open"
  end
  local target = page
  if target == nil then
    target = st.page == "queue" and "background" or "queue"
  end
  return apply_page(st, target)
end

---@param tabpage? integer
---@return table|nil
function M.current(tabpage)
  return panel.current("shelf", tabpage)
end

---@param tabpage? integer
---@return "queue"|"background"|nil
function M.current_page(tabpage)
  local st = panel.current("shelf", tabpage)
  return st and st.page or nil
end

function M.reset()
  listener_disposables.dispose()
  listeners_bound = false
  if shelf_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, shelf_augroup)
    shelf_augroup = nil
  end
  local all_bufs = {}
  for _, st in pairs(panel.tab_states("shelf")) do
    if type(st.bufs) == "table" then
      for _, buf in pairs(st.bufs) do
        table.insert(all_bufs, buf)
      end
    end
  end
  panel.reset("shelf")
  for _, buf in ipairs(all_bufs) do
    util.safe_delete_buf(buf)
  end
end

return M
