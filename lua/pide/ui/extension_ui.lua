--- Sequential Pi RPC Extension UI consumer for blocking dialogs and non-blocking updates.
local config = require("pide.config")
local floats = require("pide.ui.floats")
local list = require("pide.ui.list")
local send_keys = require("pide.ui.send_keys")
local subagents = require("pide.subagents")
local tab_session = require("pide.ui.tab_session")
local thread = require("pide.thread")
local transport = require("pide.transport_pi")
local util = require("pide.util")

local M = {}

local uv = vim.uv

local WIDGET_NS = vim.api.nvim_create_namespace("pide_extension_widgets")
local PLACEHOLDER_NS = vim.api.nvim_create_namespace("pide_extension_input_placeholder")
local MAX_STATUS_WIDTH = 48

local hooks = {}
local enabled = false
local augroup = nil
local listener_disposables = util.new_disposables()

local active_dialog = nil
local active_conflict_dialog = nil
local active_conflict_thread_id = nil
local statuses_by_target = {}
local widgets_by_target = {}
local titles_by_target = {}
local notified_keys = {}
local received_at_by_key = {}
local keys_by_target = {}
local pending_editor_texts = {}
local last_applied_editor_text = {}
local suppress_auto_open = false
local lifecycle_gen = 0

local function monotonic_ms()
  return uv.hrtime() / 1e6
end

local function close_timer(timer)
  if not timer then
    return nil
  end
  pcall(timer.stop, timer)
  if not timer:is_closing() then
    pcall(timer.close, timer)
  end
  return nil
end

local function target_key(kind, id)
  return tostring(kind) .. ":" .. tostring(id)
end

local function is_normal_mode()
  return vim.api.nvim_get_mode().mode == "n"
end

local function is_insert_like_mode()
  local mode = vim.api.nvim_get_mode().mode
  return vim.startswith(mode, "i") or vim.startswith(mode, "R")
end

local function refresh_chrome()
  if type(hooks.refresh_winbars) == "function" then
    pcall(hooks.refresh_winbars)
  end
  pcall(vim.cmd, "redrawtabline")
end

local function target_label(kind, id)
  if kind == "thread" then
    local th = thread.get(id)
    return (th and util.non_empty(th.title)) or tostring(id)
  end
  local run = subagents.get(id)
  if run and util.non_empty(run.role) then
    return string.format("Subagent %s (%s)", tostring(id), run.role)
  end
  return "Subagent " .. tostring(id)
end

local function fetch_pending_request(kind, id)
  if kind == "thread" then
    return thread.pending_ui_request(id)
  end
  if kind == "run" then
    return subagents.pending_ui_request(id)
  end
  return nil
end

local function send_target_response(kind, id, reply, req_key)
  if kind == "thread" then
    return thread.respond_ui(id, reply, req_key)
  end
  if kind == "run" then
    return subagents.respond_ui(id, reply, req_key)
  end
  return false, "unknown ui request target"
end

local function is_terminal_response_error(err)
  if type(err) ~= "string" then
    return false
  end
  local lower = err:lower()
  return lower:find("expired", 1, true) ~= nil
    or lower:find("already resolved", 1, true) ~= nil
    or lower:find("no pending", 1, true) ~= nil
    or lower:find("unknown or stale", 1, true) ~= nil
    or lower:find("not running", 1, true) ~= nil
    or lower:find("not alive", 1, true) ~= nil
    or lower:find("not active", 1, true) ~= nil
end

local function is_operating_thread(thread_id)
  if type(thread_id) ~= "string" or thread_id == "" then
    return false
  end
  local tab = vim.api.nvim_get_current_tabpage()
  if type(hooks.is_thread_visible) ~= "function" or not hooks.is_thread_visible(thread_id, tab) then
    return false
  end
  local tw = type(hooks.current_thread_windows) == "function" and hooks.current_thread_windows()
    or nil
  if not tw or tw.thread_id ~= thread_id then
    return false
  end
  local cur_win = vim.api.nvim_get_current_win()
  if util.is_floating_win(cur_win) then
    return false
  end
  return cur_win == tw.twin or cur_win == tw.cwin
end

local function can_auto_open_thread(thread_id)
  if suppress_auto_open then
    return false
  end
  if active_dialog and active_dialog.is_open() then
    return false
  end
  if active_conflict_dialog and active_conflict_dialog.is_open() then
    return false
  end
  if not is_normal_mode() then
    return false
  end
  return is_operating_thread(thread_id)
end

local function track_target_key(kind, id, key)
  if type(key) ~= "string" or key == "" then
    return
  end
  local tkey = target_key(kind, id)
  keys_by_target[tkey] = keys_by_target[tkey] or {}
  keys_by_target[tkey][key] = true
end

local function notify_pending_once(kind, id, req, req_key)
  local key = util.non_empty(req_key)
    or (type(req) == "table" and util.non_empty(req.request_key))
    or (target_key(kind, id) .. ":" .. tostring(type(req) == "table" and req.id or "pending"))
  if notified_keys[key] then
    return
  end
  notified_keys[key] = true
  track_target_key(kind, id, key)
  local title = type(req) == "table"
      and (util.non_empty(req.title) or util.non_empty(req.message) or util.non_empty(req.method))
    or "input requested"
  util.notify(
    string.format("Needs input (%s): %s — run :PideRespondUi", target_label(kind, id), title),
    vim.log.levels.INFO
  )
end

local function normalize_select_options(raw_options)
  local out = {}
  if type(raw_options) ~= "table" then
    return out
  end
  for _, opt in ipairs(raw_options) do
    if type(opt) == "string" then
      table.insert(out, {
        label = opt,
        value = opt,
      })
    elseif type(opt) == "table" then
      local value = util.non_empty(opt.value)
        or util.non_empty(opt.id)
        or util.non_empty(opt.name)
        or util.non_empty(opt.label)
        or util.non_empty(opt.text)
      if value == nil and opt.value ~= nil then
        value = tostring(opt.value)
      end
      local label = util.non_empty(opt.label)
        or util.non_empty(opt.name)
        or util.non_empty(opt.text)
        or value
      if value ~= nil and label ~= nil then
        local desc = util.non_empty(opt.description)
        local display = desc and (label .. " — " .. desc) or label
        table.insert(out, {
          label = display,
          value = tostring(value),
          raw_label = label,
          description = desc,
        })
      end
    end
  end
  return out
end

local function format_timeout_suffix(method, req)
  if method == "editor" then
    return ""
  end
  local ms = type(req.timeout) == "number" and req.timeout or nil
  if not ms or ms <= 0 then
    return ""
  end
  if ms >= 1000 then
    return string.format(" · timeout %.1fs", ms / 1000)
  end
  return string.format(" · timeout %dms", math.floor(ms))
end

local function append_message_headers(items, req)
  local msg = util.non_empty(req.message)
  if not msg then
    return
  end
  for _, line in ipairs(util.split_lines(msg)) do
    if line ~= "" then
      table.insert(items, { header = true, label = line })
    end
  end
end

local open_dialog_for_target

local function schedule_next_for_target(kind, id, opts)
  opts = opts or {}
  local gen = lifecycle_gen
  vim.schedule(function()
    if gen ~= lifecycle_gen or not enabled then
      return
    end
    if active_dialog and active_dialog.is_open() then
      return
    end
    local next_req = fetch_pending_request(kind, id)
    if not next_req then
      refresh_chrome()
      return
    end
    local next_key = util.non_empty(next_req.request_key)
    local allow_open = false
    if kind == "thread" then
      allow_open = can_auto_open_thread(id)
        or (opts.was_explicit == true and opts.user_in_dialog == true and is_normal_mode())
    elseif kind == "run" then
      allow_open = opts.was_explicit == true and opts.user_in_dialog == true and is_normal_mode()
    end
    if allow_open then
      open_dialog_for_target(kind, id, next_req, { explicit = opts.was_explicit == true })
    else
      notify_pending_once(kind, id, next_req, next_key)
      refresh_chrome()
    end
  end)
end

local function close_session_handle(session, restore_focus)
  local cur_win = vim.api.nvim_get_current_win()
  local cur_tab = vim.api.nvim_get_current_tabpage()
  local user_in_dialog = (session.win ~= nil and cur_win == session.win)
    and cur_tab == session.origin_tab
  local should_restore = restore_focus ~= false
    and user_in_dialog
    and session.origin_win ~= nil
    and util.is_valid_win_in_tab(session.origin_win, session.origin_tab)

  if session.is_insert and user_in_dialog then
    floats.leave_insert()
  end

  if session.handle and session.handle.is_open() then
    local prev_suppress = suppress_auto_open
    suppress_auto_open = true
    pcall(session.handle.close, { restore_focus = should_restore })
    suppress_auto_open = prev_suppress
  elseif should_restore then
    local prev_suppress = suppress_auto_open
    suppress_auto_open = true
    pcall(vim.api.nvim_set_current_win, session.origin_win)
    suppress_auto_open = prev_suppress
  end

  return user_in_dialog
end

local function start_session_timeout(session, req, req_key)
  -- Honor Pi millisecond timeout on select/confirm/input only; never invent a timeout on editor.
  if req.method == "editor" or type(req.timeout) ~= "number" or req.timeout <= 0 then
    return
  end
  local elapsed = received_at_by_key[req_key] and (monotonic_ms() - received_at_by_key[req_key])
    or 0
  local remaining_ms = math.max(1, math.ceil(req.timeout - elapsed))
  local timer = uv.new_timer()
  session.timer = timer
  timer:start(
    remaining_ms,
    0,
    vim.schedule_wrap(function()
      if session.timer ~= timer then
        return
      end
      session.timer = close_timer(timer)
      if not session.settled then
        session.settle("timeout", nil)
      end
    end)
  )
end

local function build_session_shell(kind, id, req, req_key, origin_win, origin_tab, opts)
  local session = {
    target_kind = kind,
    target_id = id,
    thread_id = kind == "thread" and id or nil,
    run_id = kind == "run" and id or nil,
    request_id = req.id,
    request_key = req_key,
    method = req.method,
    request = vim.deepcopy(req),
    origin_win = origin_win,
    origin_tab = origin_tab,
    opened_explicitly = opts.explicit == true,
    is_insert = false,
    settled = false,
    timer = nil,
    handle = nil,
    win = nil,
    buf = nil,
  }

  function session.is_open()
    return not session.settled and session.handle ~= nil and session.handle.is_open()
  end

  function session.settle(settle_kind, reply, settle_opts)
    if session.settled then
      return false, "already settled"
    end
    session.settled = true
    settle_opts = settle_opts or {}

    session.timer = close_timer(session.timer)
    if active_dialog == session then
      active_dialog = nil
    end

    local user_in_dialog = close_session_handle(session, settle_opts.restore_focus)

    if settle_kind ~= "dismiss" then
      notified_keys[req_key] = nil
      received_at_by_key[req_key] = nil
    end

    local ok, err = true, nil
    if settle_kind == "reply" or settle_kind == "cancel" or settle_kind == "window_close" then
      ok, err = send_target_response(kind, id, reply, req_key)
      if not ok and err and settle_kind == "reply" then
        util.notify("Extension UI response ignored: " .. tostring(err), vim.log.levels.WARN)
      end
    elseif settle_kind == "timeout" then
      fetch_pending_request(kind, id)
    end

    if settle_kind ~= "reset" then
      refresh_chrome()
    end

    if settle_kind ~= "reset" and settle_kind ~= "dismiss" and settle_kind ~= "deleted" then
      schedule_next_for_target(kind, id, {
        was_explicit = session.opened_explicitly,
        user_in_dialog = user_in_dialog,
      })
    end
    return ok, err
  end

  function session._settle_remote()
    return session.settle("remote_resolved", nil)
  end

  function session._dismiss_for_switch()
    return session.settle("dismiss", nil, { restore_focus = false })
  end

  function session.cancel()
    return session.settle("cancel", { cancelled = true })
  end

  function session.close(close_opts)
    close_opts = close_opts or {}
    if close_opts.cancel == true then
      return session.settle("cancel", { cancelled = true }, close_opts)
    end
    return session.settle("dismiss", nil, close_opts)
  end

  start_session_timeout(session, req, req_key)
  return session
end

local function open_picker_dialog(session, picker_items, title, footer, on_item_select)
  local lines = {}
  local selectable = {}
  local max_len = 40
  for idx, item in ipairs(picker_items) do
    local text = item.header and ("── " .. tostring(item.label) .. " ──")
      or ("  " .. tostring(item.label))
    table.insert(lines, text)
    max_len = math.max(max_len, vim.fn.strdisplaywidth(text) + 4)
    if not item.header then
      table.insert(selectable, idx)
    end
  end
  if #lines == 0 then
    lines = { "  (no options)" }
  end

  local handle = floats.open({
    relative = "editor",
    lines = lines,
    width = math.min(math.max(40, max_len), math.max(40, vim.o.columns - 8)),
    height = math.min(18, math.max(1, #lines)),
    title = title,
    footer = footer,
    focus = true,
    modifiable = false,
    on_close = function()
      if not session.settled then
        session.settle("window_close", { cancelled = true }, { restore_focus = false })
      end
    end,
  })

  session.handle = handle
  session.win = handle.win
  session.buf = handle.buf

  if selectable[1] then
    pcall(vim.api.nvim_win_set_cursor, handle.win, { selectable[1], 0 })
  end

  local function move(delta)
    if #selectable == 0 or not session.is_open() then
      return
    end
    list.move_cursor(handle.win, selectable, delta)
  end

  local function confirm()
    if not session.is_open() then
      return false
    end
    local row = vim.api.nvim_win_get_cursor(handle.win)[1]
    local item = picker_items[row]
    if not item or item.header then
      return false
    end
    return on_item_select(item)
  end

  local map_opts = { buffer = handle.buf, silent = true, nowait = true }
  vim.keymap.set("n", "j", function()
    move(1)
  end, map_opts)
  vim.keymap.set("n", "k", function()
    move(-1)
  end, map_opts)
  vim.keymap.set("n", "<Down>", function()
    move(1)
  end, map_opts)
  vim.keymap.set("n", "<Up>", function()
    move(-1)
  end, map_opts)
  vim.keymap.set("n", "<CR>", confirm, map_opts)
  vim.keymap.set("n", "<Esc>", session.cancel, map_opts)
  vim.keymap.set("n", "q", session.cancel, map_opts)

  for _, item in ipairs(picker_items) do
    if not item.header and type(item.key) == "string" and item.key ~= "" then
      vim.keymap.set("n", item.key, function()
        if session.is_open() then
          on_item_select(item)
        end
      end, map_opts)
    end
  end

  session.move = move
  session.confirm = confirm
  session.items = picker_items
  return session
end

local function open_confirm_dialog(session, req)
  local high_risk, risk_reason = subagents.is_high_risk_ui_request(req)
  local items = {}
  append_message_headers(items, req)
  if high_risk then
    local detail = util.non_empty(risk_reason) or "high-risk action"
    table.insert(items, {
      header = true,
      label = string.format("Risk: %s (defaults to No)", detail),
    })
    table.insert(items, { confirmed = false, key = "n", label = "[n] No (default)" })
    table.insert(items, { confirmed = true, key = "y", label = "[y] Yes (confirm)" })
  else
    table.insert(items, { confirmed = true, key = "y", label = "[y] Yes" })
    table.insert(items, { confirmed = false, key = "n", label = "[n] No" })
  end

  local title_text = util.non_empty(req.title) or "Confirm"
  local title = string.format(
    "Confirm (%s) · %s",
    target_label(session.target_kind, session.target_id),
    title_text
  )
  local footer = "Enter confirm · y/n choose · Esc cancel"
    .. format_timeout_suffix("confirm", req)

  session.high_risk = high_risk
  session.default_confirmed = not high_risk
  function session.choose(confirmed)
    return session.settle("reply", { confirmed = confirmed == true })
  end

  return open_picker_dialog(session, items, title, footer, function(item)
    return session.settle("reply", { confirmed = item.confirmed == true })
  end)
end

local function open_select_dialog(session, req)
  local high_risk, risk_reason = subagents.is_high_risk_ui_request(req)
  local items = {}
  append_message_headers(items, req)
  if high_risk then
    table.insert(items, {
      header = true,
      label = string.format("Risk: %s", util.non_empty(risk_reason) or "high-risk selection"),
    })
  end
  local options = normalize_select_options(req.options)
  for _, opt in ipairs(options) do
    table.insert(items, {
      label = opt.label,
      value = opt.value,
      raw_label = opt.raw_label,
      description = opt.description,
    })
  end

  local title_text = util.non_empty(req.title) or "Select"
  local title = string.format(
    "Select (%s) · %s",
    target_label(session.target_kind, session.target_id),
    title_text
  )
  local footer = "j/k move · Enter select · Esc cancel" .. format_timeout_suffix("select", req)

  session.options = options
  function session.select_index(idx)
    local opt = options[idx]
    if not opt then
      return false, "invalid option index"
    end
    return session.settle("reply", { value = opt.value })
  end

  return open_picker_dialog(session, items, title, footer, function(item)
    return session.settle("reply", { value = item.value })
  end)
end

local function render_input_placeholder(buf, placeholder)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, PLACEHOLDER_NS, 0, -1)
  if not placeholder or placeholder == "" then
    return
  end
  local line = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ""
  if line == "" then
    vim.api.nvim_buf_set_extmark(buf, PLACEHOLDER_NS, 0, 0, {
      virt_text = { { placeholder, "Comment" } },
      virt_text_pos = "overlay",
      hl_mode = "combine",
    })
  end
end

local function open_input_dialog(session, req)
  local placeholder = util.non_empty(req.placeholder) or ""
  local initial = type(req.value) == "string" and req.value or ""
  local first_line = (initial:gsub("\r?\n.*", ""))
  local title_text = util.non_empty(req.title) or "Input"
  local title = string.format(
    "Input (%s) · %s",
    target_label(session.target_kind, session.target_id),
    title_text
  )
  local footer = "Enter submit · Esc cancel" .. format_timeout_suffix("input", req)

  local handle = floats.open({
    relative = "editor",
    lines = { first_line },
    width = math.min(68, math.max(40, vim.o.columns - 12)),
    height = 1,
    title = title,
    footer = footer,
    focus = true,
    modifiable = true,
    on_close = function()
      if not session.settled then
        session.settle("window_close", { cancelled = true }, { restore_focus = false })
      end
    end,
  })

  session.handle = handle
  session.win = handle.win
  session.buf = handle.buf
  session.is_insert = true
  session.placeholder = placeholder

  render_input_placeholder(handle.buf, placeholder)
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    buffer = handle.buf,
    callback = function()
      if session.is_open() then
        render_input_placeholder(handle.buf, placeholder)
      end
    end,
  })

  local function submit()
    if not session.is_open() then
      return false, "closed"
    end
    local lines = vim.api.nvim_buf_get_lines(handle.buf, 0, -1, false)
    local text = table.concat(lines, " ")
    if (req.required == true or req.allow_empty == false) and vim.trim(text) == "" then
      util.notify("Input value cannot be empty", vim.log.levels.WARN)
      return false, "empty_input"
    end
    return session.settle("reply", { value = text })
  end

  local map_opts = { buffer = handle.buf, silent = true, nowait = true }
  vim.keymap.set({ "n", "i" }, "<CR>", submit, map_opts)
  vim.keymap.set({ "n", "i" }, "<Esc>", session.cancel, map_opts)

  if vim.api.nvim_get_current_win() == handle.win then
    vim.cmd("startinsert!")
  end

  session.submit = submit
  return session
end

local function validate_editor_text(req, text)
  if type(text) ~= "string" then
    return false, "editor value must be a string"
  end
  if (req.required == true or req.allow_empty == false) and vim.trim(text) == "" then
    return false, "Extension editor content cannot be empty"
  end
  if type(req.minLength) == "number" and #text < req.minLength then
    return false, string.format("Extension editor requires at least %d characters", req.minLength)
  end
  return transport.validate_ui_reply({ value = text }, "editor")
end

local function open_editor_dialog(session, req)
  local prefill = type(req.prefill) == "string" and req.prefill
    or (type(req.default) == "string" and req.default or "")
  local initial_lines = prefill == "" and { "" } or util.split_lines(prefill)
  local resolved_keys = send_keys.resolve_or_default(config.get().keys)
  local title_text = util.non_empty(req.title) or "Editor"
  local title = string.format(
    "Editor (%s) · %s",
    target_label(session.target_kind, session.target_id),
    title_text
  )
  local footer = send_keys.format_hint(resolved_keys) .. " submit · Esc cancel"

  local handle = floats.open({
    relative = "editor",
    lines = initial_lines,
    width = math.min(84, math.max(56, vim.o.columns - 10)),
    height = math.min(18, math.max(8, #initial_lines + 4)),
    title = title,
    footer = footer,
    focus = true,
    modifiable = true,
    on_close = function()
      if not session.settled then
        session.settle("window_close", { cancelled = true }, { restore_focus = false })
      end
    end,
  })
  vim.wo[handle.win].wrap = true
  vim.wo[handle.win].linebreak = true

  session.handle = handle
  session.win = handle.win
  session.buf = handle.buf
  session.is_insert = true

  local function submit()
    if not session.is_open() then
      return false, "closed"
    end
    local lines = vim.api.nvim_buf_get_lines(handle.buf, 0, -1, false)
    local text = table.concat(lines, "\n")
    local valid, val_err = validate_editor_text(req, text)
    if not valid then
      util.notify(tostring(val_err), vim.log.levels.WARN)
      return false, val_err
    end

    local ok, err = send_target_response(
      session.target_kind,
      session.target_id,
      { value = text },
      session.request_key
    )
    if ok then
      if not session.settled then
        session.settle("remote_resolved", nil)
      end
      return true, nil
    end

    util.notify("Extension editor submit failed: " .. tostring(err), vim.log.levels.WARN)
    if is_terminal_response_error(err) and not session.settled then
      session.settle("remote_resolved", nil)
    end
    return false, err
  end

  local _, key_err = send_keys.bind_composer(handle.buf, config.get().keys, submit)
  if key_err then
    util.notify(key_err .. " (using safe defaults)", vim.log.levels.WARN)
  end
  vim.keymap.set(
    "n",
    "<Esc>",
    session.cancel,
    { buffer = handle.buf, silent = true, nowait = true }
  )

  session.submit = submit
  return session
end

open_dialog_for_target = function(kind, id, req, opts)
  opts = opts or {}
  if type(req) ~= "table" then
    return nil, "no pending ui request"
  end
  local req_key = util.non_empty(req.request_key)
  if not req_key then
    return nil, "missing ui request_key"
  end

  if active_dialog and active_dialog.is_open() then
    if active_dialog.request_key == req_key then
      if
        opts.explicit
        and active_dialog.win
        and util.is_valid_win_in_tab(active_dialog.win, vim.api.nvim_get_current_tabpage())
      then
        pcall(vim.api.nvim_set_current_win, active_dialog.win)
      end
      return active_dialog, nil
    end
    return nil, "another ui dialog is already open"
  end

  local origin_win = vim.api.nvim_get_current_win()
  local origin_tab = vim.api.nvim_get_current_tabpage()
  local session = build_session_shell(kind, id, req, req_key, origin_win, origin_tab, opts)
  active_dialog = session

  local method = req.method
  if method == "confirm" then
    open_confirm_dialog(session, req)
  elseif method == "select" then
    open_select_dialog(session, req)
  elseif method == "input" then
    open_input_dialog(session, req)
  elseif method == "editor" then
    open_editor_dialog(session, req)
  else
    session.settle("reset", nil, { restore_focus = false })
    return nil, "unsupported ui dialog method: " .. tostring(method)
  end

  refresh_chrome()
  return session, nil
end

local function close_conflict_dialog(restore_focus)
  local dlg = active_conflict_dialog
  active_conflict_dialog = nil
  active_conflict_thread_id = nil
  if dlg and dlg.is_open() then
    local prev_suppress = suppress_auto_open
    suppress_auto_open = true
    pcall(dlg.close, { restore_focus = restore_focus == true })
    suppress_auto_open = prev_suppress
  end
end

local function apply_thread_draft(thread_id, text)
  if type(hooks.set_composer_text) == "function" then
    hooks.set_composer_text(thread_id, text)
  else
    thread.update_draft(thread_id, text)
  end
  last_applied_editor_text[thread_id] = text
  pending_editor_texts[thread_id] = nil
end

local function preview_line(text)
  local first = util.split_lines(text or "")[1] or ""
  return util.truncate_display_width(first, 56)
end

---@param thread_id string
---@return table|nil, string|nil
local function open_editor_text_conflict(thread_id)
  local pending = pending_editor_texts[thread_id]
  if not pending then
    return nil, "no pending draft suggestion"
  end
  close_conflict_dialog(false)

  local current = type(hooks.composer_text) == "function" and hooks.composer_text(thread_id)
    or pending.current
    or ""
  local suggested = pending.text or ""
  local items = {
    { header = true, label = "Current draft: " .. preview_line(current) },
    { header = true, label = "Suggested text: " .. preview_line(suggested) },
    { action = "keep", label = "Keep current draft (default)" },
    { action = "adopt", label = "Adopt suggested text (replace draft)" },
    { action = "append", label = "Append suggested text below current draft" },
  }

  local handle
  handle = floats.open_picker({
    title = "Compare Draft · " .. target_label("thread", thread_id),
    footer = "j/k move · Enter apply · Esc keep current draft",
    items = items,
    on_select = function(item)
      if active_conflict_dialog == handle then
        active_conflict_dialog = nil
        active_conflict_thread_id = nil
      end
      if item.action == "adopt" then
        apply_thread_draft(thread_id, suggested)
      elseif item.action == "append" then
        local sep = (current ~= "" and not vim.endswith(current, "\n")) and "\n" or ""
        apply_thread_draft(thread_id, current .. sep .. suggested)
      else
        pending_editor_texts[thread_id] = nil
      end
    end,
    on_cancel = function()
      if active_conflict_dialog == handle then
        active_conflict_dialog = nil
        active_conflict_thread_id = nil
      end
      pending_editor_texts[thread_id] = nil
    end,
  })
  active_conflict_dialog = handle
  active_conflict_thread_id = thread_id
  return handle, nil
end

local function sync_widgets_to_buf(thread_id, cbuf)
  if not cbuf or not vim.api.nvim_buf_is_valid(cbuf) then
    return
  end
  vim.api.nvim_buf_clear_namespace(cbuf, WIDGET_NS, 0, -1)
  local state = widgets_by_target[target_key("thread", thread_id)]
  if not state or #state.order == 0 then
    return
  end

  local above = {}
  local below = {}
  for _, key in ipairs(state.order) do
    local entry = state.values[key]
    if entry and type(entry.lines) == "table" then
      local bucket = entry.placement == "belowEditor" and below or above
      for _, line in ipairs(entry.lines) do
        table.insert(bucket, { { tostring(line), "Comment" } })
      end
    end
  end

  if #above > 0 then
    vim.api.nvim_buf_set_extmark(cbuf, WIDGET_NS, 0, 0, {
      virt_lines = above,
      virt_lines_above = true,
    })
  end
  if #below > 0 then
    local last_row = math.max(0, vim.api.nvim_buf_line_count(cbuf) - 1)
    vim.api.nvim_buf_set_extmark(cbuf, WIDGET_NS, last_row, 0, {
      virt_lines = below,
      virt_lines_above = false,
    })
  end
end

local function handle_notify_method(req)
  local msg = util.non_empty(req.message) or util.non_empty(req.title)
  if not msg then
    return
  end
  local kind = type(req.notifyType) == "string" and req.notifyType:lower() or "info"
  local level = vim.log.levels.INFO
  if kind == "error" then
    level = vim.log.levels.ERROR
  elseif kind == "warning" or kind == "warn" then
    level = vim.log.levels.WARN
  end
  util.notify(msg, level)
end

local function set_ordered_entry(store, tkey, key, value)
  local state = store[tkey]
  if value == nil then
    if state and state.values[key] ~= nil then
      state.values[key] = nil
      for i = #state.order, 1, -1 do
        if state.order[i] == key then
          table.remove(state.order, i)
          break
        end
      end
      if #state.order == 0 then
        store[tkey] = nil
      end
    end
    return
  end
  if not state then
    state = { order = {}, values = {} }
    store[tkey] = state
  end
  if state.values[key] == nil then
    table.insert(state.order, key)
  end
  state.values[key] = value
end

local function handle_set_status_method(kind, id, req)
  if kind ~= "thread" then
    return
  end
  local key = util.non_empty(req.statusKey) or util.non_empty(req.key) or "default"
  local raw_text
  if req.statusKey ~= nil or req.statusText ~= nil then
    raw_text = req.statusText
  else
    raw_text = req.text or req.message
  end
  local text = type(raw_text) == "string" and vim.trim(raw_text) or ""
  set_ordered_entry(statuses_by_target, target_key(kind, id), key, text ~= "" and text or nil)
  refresh_chrome()
end

local function handle_set_widget_method(kind, id, req)
  if kind ~= "thread" then
    return
  end
  local key = util.non_empty(req.widgetKey) or util.non_empty(req.key) or "default"
  local placement = req.widgetPlacement == "belowEditor" and "belowEditor" or "aboveEditor"
  local lines = {}
  if type(req.widgetLines) == "table" then
    for _, line in ipairs(req.widgetLines) do
      if type(line) == "string" then
        table.insert(lines, line)
      end
    end
  end

  local entry = #lines > 0 and { key = key, placement = placement, lines = lines } or nil
  set_ordered_entry(widgets_by_target, target_key(kind, id), key, entry)

  if type(hooks.get_buffers) == "function" then
    local bufs = hooks.get_buffers(id)
    if bufs and bufs.cbuf then
      sync_widgets_to_buf(id, bufs.cbuf)
    end
  end
end

local function handle_set_title_method(kind, id, req)
  if kind ~= "thread" then
    return
  end
  local tkey = target_key(kind, id)
  local title = type(req.title) == "string" and vim.trim(req.title) or ""
  titles_by_target[tkey] = title ~= "" and title or nil
  refresh_chrome()
end

local function handle_set_editor_text_method(kind, id, req)
  if kind ~= "thread" then
    return
  end
  local th = thread.get(id)
  if not th then
    return
  end
  local incoming = type(req.text) == "string" and req.text or ""
  local current = type(hooks.composer_text) == "function" and hooks.composer_text(id)
    or (th.composer_draft or "")
  if incoming == current then
    pending_editor_texts[id] = nil
    last_applied_editor_text[id] = incoming
    return
  end

  local user_editing = is_insert_like_mode()
  local has_user_edits = vim.trim(current) ~= "" and current ~= last_applied_editor_text[id]
  if not user_editing and not has_user_edits then
    apply_thread_draft(id, incoming)
    return
  end

  pending_editor_texts[id] = {
    text = incoming,
    current = current,
  }
  if can_auto_open_thread(id) then
    open_editor_text_conflict(id)
  else
    util.notify(
      string.format(
        "Extension suggested draft text for %s"
          .. " (current draft preserved; run :PideRespondUi to compare/adopt)",
        target_label("thread", id)
      ),
      vim.log.levels.INFO
    )
  end
end

local function handle_non_blocking_request(kind, id, req)
  if type(req) ~= "table" then
    return
  end
  local method = req.method
  if method == "notify" then
    handle_notify_method(req)
  elseif method == "setStatus" then
    handle_set_status_method(kind, id, req)
  elseif method == "setWidget" then
    handle_set_widget_method(kind, id, req)
  elseif method == "setTitle" then
    handle_set_title_method(kind, id, req)
  elseif method == "set_editor_text" then
    handle_set_editor_text_method(kind, id, req)
  end
end

local function handle_needs_input_event(kind, id, ev)
  local req = type(ev.request) == "table" and ev.request or fetch_pending_request(kind, id)
  if type(req) ~= "table" then
    return
  end
  local req_key = util.non_empty(ev.request_key) or util.non_empty(req.request_key)
  if req_key and not received_at_by_key[req_key] then
    received_at_by_key[req_key] = monotonic_ms()
    track_target_key(kind, id, req_key)
  end
  refresh_chrome()

  if kind == "thread" and can_auto_open_thread(id) then
    local head = fetch_pending_request(kind, id)
    if head then
      open_dialog_for_target(kind, id, head, { explicit = false })
      return
    end
  end

  local same_dialog_open = active_dialog
    and active_dialog.is_open()
    and active_dialog.target_kind == kind
    and active_dialog.target_id == id
  if not same_dialog_open then
    notify_pending_once(kind, id, req, req_key)
  end
end

local function handle_resolved_event(kind, id, ev)
  local req_key = util.non_empty(ev.request_key)
  if req_key then
    notified_keys[req_key] = nil
    received_at_by_key[req_key] = nil
  end
  refresh_chrome()

  local dlg = active_dialog
  if dlg and not dlg.settled and dlg.target_kind == kind and dlg.target_id == id then
    local key_matches = req_key ~= nil and dlg.request_key == req_key
    local id_matches = req_key == nil and ev.request_id ~= nil and dlg.request_id == ev.request_id
    if key_matches or id_matches then
      dlg._settle_remote()
      return
    end
  end

  if (ev.remaining or 0) > 0 and kind == "thread" and can_auto_open_thread(id) then
    local head = fetch_pending_request(kind, id)
    if head then
      open_dialog_for_target(kind, id, head, { explicit = false })
    end
  end
end

local function maybe_auto_open_for_active_thread(thread_id)
  if not enabled or not thread_id then
    return
  end
  if not can_auto_open_thread(thread_id) then
    return
  end
  local head = fetch_pending_request("thread", thread_id)
  if head then
    open_dialog_for_target("thread", thread_id, head, { explicit = false })
  end
end

local function is_run_adopted(run_id)
  if thread.run_binding(run_id) ~= nil then
    return true
  end
  local run = subagents.get(run_id)
  return run ~= nil and util.non_empty(run.child_thread_id) ~= nil
end

---@param spec table
function M.configure(spec)
  hooks = type(spec) == "table" and spec or {}
end

---@param thread_id string
---@param cbuf integer
function M.sync_widgets(thread_id, cbuf)
  sync_widgets_to_buf(thread_id, cbuf)
end

---@param th_or_id table|string|nil
---@return string|nil
function M.title_suffix(th_or_id)
  local tid = type(th_or_id) == "table" and th_or_id.id
    or (type(th_or_id) == "string" and th_or_id or nil)
  if not tid then
    return nil
  end
  return titles_by_target[target_key("thread", tid)]
end

---@param th_or_id table|string|nil
---@return string
function M.status_segment(th_or_id)
  local th
  local tid
  if type(th_or_id) == "table" then
    th = th_or_id
    tid = th.id
  elseif type(th_or_id) == "string" then
    tid = th_or_id
    th = thread.get(tid)
  else
    th = type(hooks.resolve_active_thread) == "function" and hooks.resolve_active_thread() or nil
    tid = th and th.id or nil
  end
  if not tid then
    return ""
  end

  local parts = {}
  local needs = (th and th.status == "needs_input") or (thread.pending_ui_request(tid) ~= nil)
  if needs then
    table.insert(parts, util.click_seg("pide.ui", "_click_extension_ui", 0, "[Needs input]"))
  end

  local state = statuses_by_target[target_key("thread", tid)]
  if state and #state.order > 0 then
    local status_texts = {}
    for _, key in ipairs(state.order) do
      local val = state.values[key]
      if type(val) == "string" and val ~= "" then
        table.insert(status_texts, val)
      end
    end
    if #status_texts > 0 then
      local joined =
        util.truncate_display_width(table.concat(status_texts, " · "), MAX_STATUS_WIDTH)
      table.insert(parts, util.escape_statusline(joined))
    end
  end

  return table.concat(parts, " · ")
end

local function find_earliest_pending_target()
  local active = type(hooks.resolve_active_thread) == "function" and hooks.resolve_active_thread()
    or nil
  if active and thread.pending_ui_request(active.id) then
    return "thread", active.id, thread.pending_ui_request(active.id)
  end

  for _, th in ipairs(thread.list()) do
    local req = thread.pending_ui_request(th.id)
    if req then
      return "thread", th.id, req
    end
  end

  for _, run in ipairs(subagents.active_runs()) do
    if not is_run_adopted(run.run_id) then
      local req = subagents.pending_ui_request(run.run_id)
      if req then
        return "run", run.run_id, req
      end
    end
  end

  return nil, nil, nil
end

---@param opts? { thread_id?: string, run_id?: string, target?: string }
---@return table|nil, string|nil
function M.open_pending_ui_request(opts)
  opts = opts or {}

  local target_kind, target_id, req
  if util.non_empty(opts.target) then
    local arg = vim.trim(opts.target)
    if thread.get(arg) then
      target_kind, target_id = "thread", arg
    elseif subagents.get(arg) then
      local bound_tid = thread.run_binding(arg)
      if bound_tid then
        target_kind, target_id = "thread", bound_tid
      else
        target_kind, target_id = "run", arg
      end
    else
      return nil, "unknown target: " .. arg
    end
    req = fetch_pending_request(target_kind, target_id)
  elseif util.non_empty(opts.thread_id) then
    target_kind, target_id = "thread", opts.thread_id
    req = fetch_pending_request("thread", opts.thread_id)
  elseif util.non_empty(opts.run_id) then
    local bound_tid = thread.run_binding(opts.run_id)
    if bound_tid then
      target_kind, target_id = "thread", bound_tid
    else
      target_kind, target_id = "run", opts.run_id
    end
    req = fetch_pending_request(target_kind, target_id)
  else
    target_kind, target_id, req = find_earliest_pending_target()
  end

  if req then
    return open_dialog_for_target(target_kind, target_id, req, { explicit = true })
  end

  local active_th = type(hooks.resolve_active_thread) == "function"
      and hooks.resolve_active_thread()
    or nil
  local conflict_tid = target_kind == "thread" and target_id or (active_th and active_th.id) or nil
  if conflict_tid and pending_editor_texts[conflict_tid] then
    return open_editor_text_conflict(conflict_tid)
  end

  return nil, "no pending ui request"
end

---@return boolean
function M.save_active_editor()
  local dlg = active_dialog
  if not dlg or not dlg.is_open() then
    return false
  end
  local cur_win = vim.api.nvim_get_current_win()
  local cur_buf = vim.api.nvim_get_current_buf()
  if cur_win ~= dlg.win and cur_buf ~= dlg.buf then
    return false
  end
  if dlg.method == "editor" or dlg.method == "input" then
    if type(dlg.submit) == "function" then
      dlg.submit()
    end
    return true
  end
  return false
end

function M.dismiss_local_dialogs()
  if active_dialog and active_dialog.is_open() then
    active_dialog._dismiss_for_switch()
  end
  close_conflict_dialog(false)
end

local function cleanup_thread(thread_id)
  if type(thread_id) ~= "string" or thread_id == "" then
    return
  end
  local tkey = target_key("thread", thread_id)

  if
    active_dialog
    and active_dialog.target_kind == "thread"
    and active_dialog.target_id == thread_id
  then
    local dlg = active_dialog
    pcall(dlg.settle, "deleted", nil, { restore_focus = false })
  end

  if active_conflict_thread_id == thread_id then
    close_conflict_dialog(false)
  end

  if type(hooks.get_buffers) == "function" then
    local bufs = hooks.get_buffers(thread_id)
    if bufs and bufs.cbuf and vim.api.nvim_buf_is_valid(bufs.cbuf) then
      pcall(vim.api.nvim_buf_clear_namespace, bufs.cbuf, WIDGET_NS, 0, -1)
    end
  end

  statuses_by_target[tkey] = nil
  widgets_by_target[tkey] = nil
  titles_by_target[tkey] = nil
  pending_editor_texts[thread_id] = nil
  last_applied_editor_text[thread_id] = nil

  local tracked = keys_by_target[tkey]
  if tracked then
    for k in pairs(tracked) do
      notified_keys[k] = nil
      received_at_by_key[k] = nil
    end
    keys_by_target[tkey] = nil
  end

  refresh_chrome()
end

function M.enable()
  if enabled then
    return
  end
  enabled = true
  lifecycle_gen = lifecycle_gen + 1

  listener_disposables.add(thread.on_event(function(ev)
    if not enabled or type(ev) ~= "table" or not ev.thread_id then
      return
    end
    if ev.type == "needs_input" then
      handle_needs_input_event("thread", ev.thread_id, ev)
    elseif ev.type == "ui_request_resolved" then
      handle_resolved_event("thread", ev.thread_id, ev)
    elseif ev.type == "extension_ui_notification" then
      handle_non_blocking_request("thread", ev.thread_id, ev.request)
    elseif ev.type == "status_changed" or ev.type == "thread_renamed" then
      refresh_chrome()
    elseif ev.type == "thread_deleted" then
      cleanup_thread(ev.thread_id)
    end
  end))

  listener_disposables.add(subagents.on_event(function(ev)
    if not enabled or type(ev) ~= "table" or not ev.run_id then
      return
    end
    if is_run_adopted(ev.run_id) then
      return
    end
    if ev.type == "run_needs_confirmation" then
      handle_needs_input_event("run", ev.run_id, ev)
    elseif ev.type == "run_confirmation_resolved" then
      handle_resolved_event("run", ev.run_id, ev)
    elseif ev.type == "run_notification" then
      handle_non_blocking_request("run", ev.run_id, ev.request)
    end
  end))

  if type(hooks.on_before_tab_switch) == "function" then
    listener_disposables.add(hooks.on_before_tab_switch(M.dismiss_local_dialogs))
  end

  if type(hooks.on_after_tab_switch) == "function" then
    listener_disposables.add(hooks.on_after_tab_switch(function(next_tab)
      if type(next_tab) == "table" and next_tab.kind == "thread" and next_tab.thread_id then
        local tid = next_tab.thread_id
        local gen = lifecycle_gen
        vim.schedule(function()
          if gen == lifecycle_gen then
            maybe_auto_open_for_active_thread(tid)
          end
        end)
      end
    end))
  end

  listener_disposables.add(tab_session.on_tab_closed(function()
    if active_dialog and not active_dialog.is_open() and not active_dialog.settled then
      active_dialog.settle("dismiss", nil, { restore_focus = false })
    end
  end))

  augroup = vim.api.nvim_create_augroup("PideExtensionUi", { clear = true })
  vim.api.nvim_create_autocmd("TabEnter", {
    group = augroup,
    callback = function()
      local gen = lifecycle_gen
      vim.schedule(function()
        if gen ~= lifecycle_gen or not enabled then
          return
        end
        local tid = type(hooks.active_thread_id) == "function" and hooks.active_thread_id() or nil
        if tid then
          maybe_auto_open_for_active_thread(tid)
        end
      end)
    end,
  })
  vim.api.nvim_create_autocmd("WinEnter", {
    group = augroup,
    callback = function()
      if suppress_auto_open or not enabled then
        return
      end
      local tid = type(hooks.active_thread_id) == "function" and hooks.active_thread_id() or nil
      if not tid or not is_operating_thread(tid) then
        return
      end
      local gen = lifecycle_gen
      vim.schedule(function()
        if gen == lifecycle_gen and enabled and not suppress_auto_open then
          maybe_auto_open_for_active_thread(tid)
        end
      end)
    end,
  })
end

function M.reset()
  lifecycle_gen = lifecycle_gen + 1
  enabled = false
  listener_disposables.dispose()
  if augroup then
    pcall(vim.api.nvim_del_augroup_by_id, augroup)
    augroup = nil
  end
  if active_dialog then
    local dlg = active_dialog
    active_dialog = nil
    pcall(dlg.settle, "reset", nil, { restore_focus = false })
  end
  close_conflict_dialog(false)

  if type(hooks.get_buffers) == "function" then
    for tkey in pairs(widgets_by_target) do
      local tid = tkey:match("^thread:(.+)$")
      if tid then
        local bufs = hooks.get_buffers(tid)
        if bufs and bufs.cbuf and vim.api.nvim_buf_is_valid(bufs.cbuf) then
          pcall(vim.api.nvim_buf_clear_namespace, bufs.cbuf, WIDGET_NS, 0, -1)
        end
      end
    end
  end

  statuses_by_target = {}
  widgets_by_target = {}
  titles_by_target = {}
  notified_keys = {}
  received_at_by_key = {}
  keys_by_target = {}
  pending_editor_texts = {}
  last_applied_editor_text = {}
  active_conflict_thread_id = nil
  suppress_auto_open = false
end

return M
