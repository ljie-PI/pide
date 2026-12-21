--- Thread/Composer buffer-local keymaps and `:PideSend` dispatch.
local buffers = require("pide.ui.buffers")
local citations = require("pide.ui.citations")
local composer_context = require("pide.ui.composer_context")
local config = require("pide.config")
local send_keys = require("pide.ui.send_keys")
local thread = require("pide.thread")
local ui_actions = require("pide.ui.actions")
local ui_attachments = require("pide.ui.attachments")
local util = require("pide.util")
local views = require("pide.ui.views")
local workspace = require("pide.workspace")

local M = {}

local attached_tbufs = {}
local attached_cbufs = {}
local nav_by_thread = {}
local open_plan_fn = nil
local open_subagent_fn = nil
local save_extension_editor_fn = nil

---@param fn fun(opts?: { thread_id?: string })
function M.set_open_plan(fn)
  open_plan_fn = fn
end

---@param fn fun(opts?: table): table|nil, string|nil
function M.set_open_subagent(fn)
  open_subagent_fn = fn
end

---@param fn fun(): boolean
function M.set_save_extension_editor(fn)
  save_extension_editor_fn = fn
end

---@param thread_id? string
---@param opts? table
---@return table|nil, string|nil
function M.open_split_skill(thread_id, opts)
  if type(open_subagent_fn) ~= "function" then
    return nil, "subagent creation unavailable"
  end
  local tid = util.non_empty(thread_id) or views.active_thread_id()
  local merged = vim.tbl_extend("force", {}, opts or {}, {
    parent_thread_id = tid,
    split_skill = true,
  })
  return open_subagent_fn(merged)
end

local function cycle_workspace_thread(thread_id, delta)
  local th = thread.get(thread_id)
  local nav = nav_by_thread[thread_id]
  if not th or not nav then
    return
  end
  local list = thread.list(th.ws_id)
  if #list <= 1 then
    return
  end
  local idx = 1
  for i, item in ipairs(list) do
    if item.id == thread_id then
      idx = i
      break
    end
  end
  local next_idx = ((idx - 1 + delta) % #list) + 1
  nav.open_thread(list[next_idx].id)
end

---@class PideThreadNavigator
---@field open_thread fun(id?: string, opts?: table)
---@field fork_and_open? fun(id?: string, opts?: table)
---@field before_jump? fun()

---@param thread_id string
---@param nav PideThreadNavigator
function M.attach(thread_id, nav)
  local bufs = buffers.get_buffers(thread_id)
  if not bufs then
    return
  end
  nav_by_thread[thread_id] = nav

  local tbuf = bufs.tbuf
  local cbuf = bufs.cbuf

  if not attached_tbufs[tbuf] then
    attached_tbufs[tbuf] = true
    vim.api.nvim_create_autocmd("BufWipeout", {
      buffer = tbuf,
      once = true,
      callback = function()
        attached_tbufs[tbuf] = nil
        nav_by_thread[thread_id] = nil
      end,
    })

    local t_opts = { buffer = tbuf, silent = true, nowait = true }
    -- Never bind `q` on Thread buffers; users return to code by switching tabs.
    vim.keymap.set("n", "i", function()
      if views.focus_composer() then
        vim.cmd("startinsert")
      end
    end, vim.tbl_extend("force", t_opts, { desc = "Focus Pide composer" }))

    vim.keymap.set("n", "<Tab>", function()
      cycle_workspace_thread(thread_id, 1)
    end, vim.tbl_extend("force", t_opts, { desc = "Next Pide Thread" }))

    vim.keymap.set("n", "<S-Tab>", function()
      cycle_workspace_thread(thread_id, -1)
    end, vim.tbl_extend("force", t_opts, { desc = "Previous Pide Thread" }))

    vim.keymap.set("n", "f", function()
      local current_nav = nav_by_thread[thread_id]
      if current_nav and current_nav.fork_and_open then
        current_nav.fork_and_open(thread_id)
      end
    end, vim.tbl_extend("force", t_opts, { desc = "Fork Pide Thread from current node" }))

    vim.keymap.set("n", "r", function()
      local withdrawn, err = thread.withdraw_head_queue_item(thread_id)
      if withdrawn then
        buffers.sync_composer_from_thread(thread_id)
        views.refresh_winbars()
        util.notify("Withdrew queued prompt into composer", vim.log.levels.INFO)
      elseif err == "read_only" then
        util.notify("Workspace is read-only", vim.log.levels.WARN)
      elseif err == "queue empty" then
        util.notify("No queued prompt to withdraw", vim.log.levels.INFO)
      elseif tostring(err):find("already consumed", 1, true) then
        views.refresh_winbars()
        util.notify("Queued prompt was already consumed", vim.log.levels.INFO)
      else
        util.notify("Withdraw failed: " .. tostring(err), vim.log.levels.WARN)
      end
    end, vim.tbl_extend("force", t_opts, { desc = "Withdraw head queued prompt" }))

    local function jump_citation()
      local th = thread.get(thread_id)
      local ws = th and workspace.get(th.ws_id) or workspace.current()
      local current_nav = nav_by_thread[thread_id]
      local ok, err = citations.jump_under_cursor({
        base_dir = ws and ws.root or nil,
        before_jump = current_nav and current_nav.before_jump or nil,
      })
      if not ok then
        util.notify(tostring(err), vim.log.levels.INFO)
      end
    end
    vim.keymap.set("n", "<CR>", function()
      local line = vim.api.nvim_get_current_line()
      local row = vim.api.nvim_win_get_cursor(0)[1]
      if
        composer_context.open_message_context_preview(thread_id, line, {
          buf = tbuf,
          row = row,
        })
      then
        return
      end
      jump_citation()
    end, vim.tbl_extend(
      "force",
      t_opts,
      { desc = "Expand context summary or jump to citation" }
    ))
    vim.keymap.set(
      "n",
      "gf",
      jump_citation,
      vim.tbl_extend("force", t_opts, { desc = "Jump to file:line citation" })
    )
    -- `.` has no edit to repeat in a read-only transcript, providing a conflict-free `⋯` key.
    vim.keymap.set("n", ".", function()
      ui_actions.invoke("open_more_menu", thread_id)
    end, vim.tbl_extend("force", t_opts, { desc = "Open Pide Thread actions menu (⋯)" }))

    vim.keymap.set("n", "a", function()
      ui_attachments.open_picker(thread_id)
    end, vim.tbl_extend("force", t_opts, { desc = "Attach or manage Pide prompt images" }))

    vim.keymap.set("n", "P", function()
      if type(open_plan_fn) == "function" then
        open_plan_fn({ thread_id = thread_id })
      end
    end, vim.tbl_extend("force", t_opts, { desc = "Open Pide Plan view" }))

    vim.keymap.set("n", "X", function()
      thread.stop_bound_run(thread_id)
      views.refresh_winbars()
    end, vim.tbl_extend("force", t_opts, { desc = "Stop bound Pide subagent run" }))

    vim.keymap.set("n", "s", function()
      M.open_split_skill(thread_id)
    end, vim.tbl_extend("force", t_opts, { desc = "Split skill into subagent Thread" }))
  end

  if not attached_cbufs[cbuf] then
    attached_cbufs[cbuf] = true
    vim.api.nvim_create_autocmd("BufWipeout", {
      buffer = cbuf,
      once = true,
      callback = function()
        attached_cbufs[cbuf] = nil
      end,
    })

    local effective, key_err = send_keys.bind_composer(cbuf, config.get().keys, function()
      M.send_command({ thread_id = thread_id, args = "", bang = false })
    end)
    if key_err then
      util.notify(key_err .. " (using safe defaults)", vim.log.levels.WARN)
    end

    -- Bind Composer context shortcuts in Normal mode only so Insert-mode `<C-x>` completion
    -- (`<C-x><C-f>`, `<C-x><C-o>`, etc.) and `<C-x><CR>` submit stay untouched.
    local c_opts = { buffer = cbuf, silent = true, nowait = true }
    local ctx_maps = {
      {
        "<C-x>f",
        function()
          composer_context.open_file_picker(thread_id)
        end,
        "Pide add Workspace File context ref",
      },
      {
        "<C-x>b",
        function()
          composer_context.open_buffer_picker(thread_id)
        end,
        "Pide add Normal Buffer context ref",
      },
      {
        "<C-x>d",
        function()
          composer_context.open_diagnostics_picker(thread_id)
        end,
        "Pide add Diagnostics context ref",
      },
      {
        "<C-x>g",
        function()
          composer_context.open_git_diff_picker(thread_id)
        end,
        "Pide add Git Diff context ref",
      },
      {
        "<C-x>r",
        function()
          composer_context.open_manage_picker(thread_id)
        end,
        "Pide manage Composer context refs",
      },
    }
    for _, spec in ipairs(ctx_maps) do
      local lhs = spec[1]
      if lhs ~= effective.send_key and lhs ~= effective.fallback_key then
        vim.keymap.set("n", lhs, spec[2], vim.tbl_extend("force", c_opts, { desc = spec[3] }))
      end
    end
  end
end

---@param cmd_opts? { args?: string, bang?: boolean, thread_id?: string }
---@return table|nil, string|nil
function M.send_command(cmd_opts)
  cmd_opts = cmd_opts or {}
  for _, action_name in ipairs({
    "save_active_comment_editor",
    "save_active_merge_editor",
    "save_active_pr_editor",
    "save_active_review_editor",
  }) do
    local check_fn = ui_actions.get(action_name)
    if type(check_fn) == "function" and check_fn() then
      return { handled_by_editor = true }, nil
    end
  end
  if type(save_extension_editor_fn) == "function" and save_extension_editor_fn() then
    return { handled_by_editor = true }, nil
  end
  local tid = cmd_opts.thread_id or views.active_thread_id()
  if not tid then
    return nil, "no active Pide Thread"
  end
  local th = thread.get(tid)
  if not th then
    return nil, "unknown Pide Thread"
  end

  local parsed = send_keys.parse_command_args(cmd_opts.args, cmd_opts.bang == true)
  local from_composer = parsed.text == ""
  local text = from_composer and vim.trim(buffers.composer_text(tid)) or parsed.text
  local prev_attachments = from_composer and thread.draft_attachments(tid) or {}
  local has_composer_refs = from_composer and #thread.composer_refs(tid) > 0
  if text == "" and #prev_attachments == 0 then
    return nil, "composer is empty"
  end

  local context_snapshots = has_composer_refs and composer_context.collect_live_updates(tid) or nil

  -- Clear draft before sending composer text so interrupt rollbacks stay intact;
  -- composer_refs are cleared by thread.send only after confirmed acceptance.
  local prev_draft = th.composer_draft or ""
  if from_composer then
    thread.update_draft(tid, "")
    if #prev_attachments > 0 then
      thread.clear_draft_attachments(tid)
    end
  end

  local input
  if #prev_attachments > 0 or has_composer_refs then
    input = {
      text = text,
      attachments = #prev_attachments > 0 and prev_attachments or nil,
      context_snapshots = context_snapshots,
    }
  else
    input = text
  end

  local send_opts = has_composer_refs and { consume_composer_refs = true } or {}
  local res, err
  if parsed.mode == "interrupt" then
    res, err = thread.interrupt(tid, input, send_opts)
  elseif parsed.mode == "steer" then
    res, err = thread.send(tid, input, vim.tbl_extend("force", send_opts, { steer = true }))
  else
    res, err = thread.send(tid, input, send_opts)
  end

  if not res then
    if from_composer then
      if (th.composer_draft or "") == "" then
        thread.update_draft(tid, prev_draft)
      end
      for _, att in ipairs(prev_attachments) do
        thread.attach_image(tid, att)
      end
    end
    buffers.sync_composer_from_thread(tid)
    views.refresh_winbars()
    return nil, err
  end

  local delivery_id = res.delivery_id or (type(res.sent) == "table" and res.sent.delivery_id)
  local accepted = res.accepted == true or (type(res.sent) == "table" and res.sent.accepted == true)
  local is_queued = res.queued == true or (type(res.sent) == "table" and res.sent.queued == true)
  if delivery_id and not accepted then
    thread.watch_delivery(tid, delivery_id, {
      queued = is_queued,
      on_accepted = function()
        views.refresh_winbars()
      end,
      on_rejected = function(ev)
        local cur_th = thread.get(tid)
        if from_composer and cur_th and (cur_th.composer_draft or "") == "" then
          thread.update_draft(tid, prev_draft)
          for _, att in ipairs(prev_attachments) do
            thread.attach_image(tid, att)
          end
        end
        util.notify("Send failed: " .. tostring(ev.error), vim.log.levels.WARN)
        buffers.sync_composer_from_thread(tid)
        views.refresh_winbars()
      end,
    })
  end

  buffers.sync_composer_from_thread(tid)
  views.refresh_winbars()
  return res, nil
end

function M.reset()
  attached_tbufs = {}
  attached_cbufs = {}
  nav_by_thread = {}
end

return M
