local comments = require("pide.comments")
local helpers = require("tests.helpers")
local pide = require("pide")
local subagents = require("pide.subagents")
local thread = require("pide.thread")
local ui = require("pide.ui")

local passed = 0
local failed = 0

local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("PASS: " .. name)
  else
    failed = failed + 1
    print("FAIL: " .. name .. "\n  " .. tostring(err))
  end
end

local function ui_response_frames(trace_log)
  local frames = {}
  for _, rec in ipairs(helpers.read_jsonl(trace_log)) do
    if rec.kind == "command" and rec.type == "extension_ui_response" then
      table.insert(frames, rec)
    end
  end
  return frames
end

local function feed_keys(keys)
  local termcodes = vim.api.nvim_replace_termcodes(keys, true, false, true)
  vim.api.nvim_feedkeys(termcodes, "mtx", false)
end

local function run_in_insert_mode(fn)
  local captured_ok, captured_err = true, nil
  _G.__pide_test_insert_cb = function()
    captured_ok, captured_err = pcall(fn)
  end
  local seq = vim.api.nvim_replace_termcodes(
    "i<Cmd>lua _G.__pide_test_insert_cb()<CR><Esc>",
    true,
    false,
    true
  )
  vim.api.nvim_feedkeys(seq, "ntx", false)
  _G.__pide_test_insert_cb = nil
  if not captured_ok then
    error(captured_err, 0)
  end
end

local function get_widget_marks(cbuf)
  local ns = vim.api.nvim_get_namespaces().pide_extension_widgets
  if not ns then
    return {}
  end
  return vim.api.nvim_buf_get_extmarks(cbuf, ns, 0, -1, { details = true })
end

local function capture_notifications()
  local records = {}
  vim.notify = function(msg, level)
    table.insert(records, { msg = tostring(msg), level = level })
  end
  return records
end

test(
  "confirm dialog shows title, message, risk note and defaults high-risk actions to No",
  function()
    helpers.with_workspace({
      prefix = "ext-ui-confirm-risk",
      trace_log = true,
      reply_rules = {
        rules = {
          {
            contains = "ASK_RISK",
            concurrent_ui_requests = {
              {
                id = "c-risk-1",
                method = "confirm",
                title = "Force push main?",
                message = "Remote history will be overwritten.",
                irreversible = true,
              },
            },
          },
        },
      },
    }, function(ctx)
      local th = assert(ui.open_thread(nil, { create_new = true }))
      local origin_win = vim.api.nvim_get_current_win()

      assert(thread.send(th.id, "ASK_RISK"))
      helpers.wait_for(function()
        return #ui.floats.active_floats() == 1
      end, 3000, "high-risk confirm dialog should auto-open")

      local dlg = ui.floats.active_floats()[1]
      local body = helpers.buf_text(dlg.buf)
      assert(body:find("Remote history will be overwritten.", 1, true), "must show message")
      assert(body:find("Risk:", 1, true), "must show risk note")
      assert(body:find("No (default)", 1, true), "high-risk confirm must default to No")

      feed_keys("<CR>")

      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000, "turn should settle after confirm")
      assert(vim.api.nvim_get_current_win() == origin_win, "focus must restore to origin window")

      local frames = ui_response_frames(ctx.trace_log)
      assert(#frames == 1, "expected 1 response frame, got " .. #frames)
      assert(frames[1].id == "c-risk-1" and frames[1].confirmed == false)
      assert(th.messages[#th.messages].text:find("confirmed:false", 1, true))
    end)
  end
)

test("confirm dialog accepts explicit Yes and Esc cancellation", function()
  helpers.with_workspace({
    prefix = "ext-ui-confirm-yes-cancel",
    trace_log = true,
    reply_rules = {
      rules = {
        {
          contains = "ASK_YES",
          concurrent_ui_requests = {
            {
              id = "c-yes-1",
              method = "confirm",
              title = "Apply formatting?",
              message = "Format modified files.",
            },
          },
        },
        {
          contains = "ASK_ESC",
          concurrent_ui_requests = {
            {
              id = "c-esc-1",
              method = "confirm",
              title = "Proceed?",
            },
          },
        },
      },
    },
  }, function(ctx)
    local th = assert(ui.open_thread(nil, { create_new = true }))

    assert(thread.send(th.id, "ASK_YES"))
    helpers.wait_for(function()
      return #ui.floats.active_floats() == 1
    end, 3000, "confirm dialog should auto-open")
    feed_keys("y")
    helpers.wait_for(function()
      return th.status == "idle"
    end, 3000, "turn should settle after Yes")

    assert(thread.send(th.id, "ASK_ESC"))
    helpers.wait_for(function()
      return #ui.floats.active_floats() == 1
    end, 3000, "second confirm dialog should auto-open")
    feed_keys("<Esc>")
    helpers.wait_for(function()
      return th.status == "idle"
    end, 3000, "turn should settle after Esc")

    local frames = ui_response_frames(ctx.trace_log)
    assert(#frames == 2, "expected 2 response frames, got " .. #frames)
    assert(frames[1].id == "c-yes-1" and frames[1].confirmed == true)
    assert(frames[2].id == "c-esc-1" and frames[2].cancelled == true)
  end)
end)

test("select dialog maps structured option labels to string return values", function()
  helpers.with_workspace({
    prefix = "ext-ui-select",
    trace_log = true,
    reply_rules = {
      rules = {
        {
          contains = "ASK_SELECT",
          concurrent_ui_requests = {
            {
              id = "sel-1",
              method = "select",
              title = "Choose strategy",
              options = {
                { label = "Allow once", value = "allow_once", description = "Single command" },
                { label = "Always block", value = "always_block" },
              },
            },
          },
        },
      },
    },
  }, function(ctx)
    local th = assert(ui.open_thread(nil, { create_new = true }))

    assert(thread.send(th.id, "ASK_SELECT"))
    helpers.wait_for(function()
      return #ui.floats.active_floats() == 1
    end, 3000, "select dialog should auto-open")

    local dlg = ui.floats.active_floats()[1]
    local body = helpers.buf_text(dlg.buf)
    assert(body:find("Allow once — Single command", 1, true), "must show label and description")
    assert(body:find("Always block", 1, true), "must show second option label")

    feed_keys("j<CR>")
    helpers.wait_for(function()
      return th.status == "idle"
    end, 3000, "turn should settle after select")

    local frames = ui_response_frames(ctx.trace_log)
    assert(#frames == 1 and frames[1].id == "sel-1" and frames[1].value == "always_block")
    assert(th.messages[#th.messages].text:find("value:always_block", 1, true))
  end)
end)

test("input dialog honors placeholder overlay and submits single-line value", function()
  helpers.with_workspace({
    prefix = "ext-ui-input",
    trace_log = true,
    reply_rules = {
      rules = {
        {
          contains = "ASK_INPUT",
          concurrent_ui_requests = {
            {
              id = "in-1",
              method = "input",
              title = "Branch name",
              placeholder = "feat/my-branch",
            },
          },
        },
      },
    },
  }, function(ctx)
    local th = assert(ui.open_thread(nil, { create_new = true }))

    assert(thread.send(th.id, "ASK_INPUT"))
    helpers.wait_for(function()
      return #ui.floats.active_floats() == 1
    end, 3000, "input dialog should auto-open")

    local dlg = ui.floats.active_floats()[1]
    assert(helpers.buf_text(dlg.buf) == "", "placeholder must not pollute buffer text")
    local ns = assert(vim.api.nvim_get_namespaces().pide_extension_input_placeholder)
    local marks = vim.api.nvim_buf_get_extmarks(dlg.buf, ns, 0, -1, { details = true })
    assert(
      #marks == 1 and marks[1][4].virt_text[1][1] == "feat/my-branch",
      "placeholder overlay must render while empty"
    )

    vim.api.nvim_buf_set_lines(dlg.buf, 0, -1, false, { "feat/ext-ui" })
    vim.cmd("stopinsert")
    feed_keys("<CR>")

    helpers.wait_for(function()
      return th.status == "idle"
    end, 3000, "turn should settle after input submit")

    local frames = ui_response_frames(ctx.trace_log)
    assert(#frames == 1 and frames[1].id == "in-1" and frames[1].value == "feat/ext-ui")
  end)
end)

test("editor dialog honors prefill, skips invented timeout, and submits via :PideSend", function()
  helpers.with_workspace({
    prefix = "ext-ui-editor",
    trace_log = true,
    reply_rules = {
      rules = {
        {
          contains = "ASK_EDITOR",
          concurrent_ui_requests = {
            {
              id = "ed-1",
              method = "editor",
              title = "Edit release notes",
              prefill = "Line 1\nLine 2",
            },
          },
        },
      },
    },
  }, function(ctx)
    local th = assert(ui.open_thread(nil, { create_new = true }))

    assert(thread.send(th.id, "ASK_EDITOR"))
    helpers.wait_for(function()
      return #ui.floats.active_floats() == 1
    end, 3000, "editor dialog should auto-open")

    local dlg = ui.floats.active_floats()[1]
    assert(helpers.buf_text(dlg.buf) == "Line 1\nLine 2", "editor must load prefill lines")

    local maps = vim.api.nvim_buf_get_keymap(dlg.buf, "n")
    local has_ctrl_cr = false
    local has_fallback = false
    for _, m in ipairs(maps) do
      if m.lhs == "<C-CR>" then
        has_ctrl_cr = true
      elseif m.lhs == "<C-X><CR>" then
        has_fallback = true
      end
    end
    assert(has_ctrl_cr and has_fallback, "editor must bind <C-CR> and <C-x><CR>")

    vim.wait(150, function()
      return false
    end, 25)
    assert(dlg.is_open(), "editor must remain open without an invented timeout")

    vim.api.nvim_buf_set_lines(dlg.buf, 0, -1, false, { "Line 1", "Line 2", "Line 3" })
    vim.cmd("PideSend")

    helpers.wait_for(function()
      return th.status == "idle"
    end, 3000, "turn should settle after editor :PideSend")

    local frames = ui_response_frames(ctx.trace_log)
    assert(#frames == 1 and frames[1].id == "ed-1" and frames[1].value == "Line 1\nLine 2\nLine 3")
  end)
end)

test(
  "send dispatch enforces editor priority and stops on validation error without Composer fallback",
  function()
    helpers.with_workspace({
      prefix = "ext-ui-send-priority",
      trace_log = true,
      reply_rules = {
        rules = {
          {
            contains = "ASK_REQ_EDITOR",
            concurrent_ui_requests = {
              {
                id = "ed-req-1",
                method = "editor",
                title = "Required note",
                prefill = "   ",
                required = true,
              },
            },
          },
        },
      },
    }, function(ctx)
      local notes = capture_notifications()
      local th = assert(ui.open_thread(nil, { create_new = true }))
      ui.buffers.set_composer_text(th.id, "must not be sent to composer")

      assert(thread.send(th.id, "ASK_REQ_EDITOR"))
      helpers.wait_for(function()
        return #ui.floats.active_floats() == 1
      end, 3000, "editor dialog should auto-open")

      local ed_dlg = ui.floats.active_floats()[1]
      vim.api.nvim_buf_set_lines(ed_dlg.buf, 0, -1, false, { "   " })
      vim.cmd("PideSend")

      assert(ed_dlg.is_open(), "failed validation must keep extension editor open")
      assert(
        helpers.buf_text(ed_dlg.buf) == "   ",
        "failed validation must preserve editor content"
      )
      assert(
        ui.buffers.composer_text(th.id) == "must not be sent to composer",
        "must not fall through to Composer"
      )
      assert(#ui_response_frames(ctx.trace_log) == 0, "invalid submit must not send RPC response")
      assert(#notes > 0, "validation failure should notify user")

      -- Comment editor takes priority over Extension editor when focused.
      local file_path = ctx.repo .. "/app.lua"
      vim.cmd("vsplit " .. vim.fn.fnameescape(file_path))
      local code_win = vim.api.nvim_get_current_win()
      local comment_session = assert(comments.open_at_cursor({
        origin_win = code_win,
        buf = vim.api.nvim_get_current_buf(),
        start_line = 1,
        end_line = 1,
      }))
      vim.cmd("stopinsert")
      vim.api.nvim_buf_set_lines(comment_session.buf, 0, -1, false, { "   " })
      vim.cmd("PideSend")
      assert(
        comment_session.is_open(),
        "empty Comment editor must fail validation and stop dispatch"
      )
      assert(ed_dlg.is_open(), "Comment editor dispatch must not touch Extension editor")
      assert(#ui_response_frames(ctx.trace_log) == 0)

      comment_session.close({ restore_focus = false })
      vim.api.nvim_set_current_win(ed_dlg.win)
      vim.api.nvim_buf_set_lines(ed_dlg.buf, 0, -1, false, { "valid content" })
      vim.cmd("PideSend")
      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000, "valid editor submit should resolve request")
      local frames = ui_response_frames(ctx.trace_log)
      assert(#frames == 1 and frames[1].value == "valid content")
    end)
  end
)

test("two sequential requests on same thread open one at a time in order", function()
  helpers.with_workspace({
    prefix = "ext-ui-sequential",
    trace_log = true,
    reply_rules = {
      rules = {
        {
          contains = "ASK_TWO",
          concurrent_ui_requests = {
            { id = "seq-1", method = "confirm", title = "First step?" },
            {
              id = "seq-2",
              method = "select",
              title = "Second step",
              options = { "fast", "safe" },
            },
          },
        },
      },
    },
  }, function(ctx)
    local th = assert(ui.open_thread(nil, { create_new = true }))

    assert(thread.send(th.id, "ASK_TWO"))
    helpers.wait_for(function()
      return #ui.floats.active_floats() == 1
    end, 3000, "first dialog should open")

    assert(#ui.floats.active_floats() == 1, "must open only one dialog at a time")
    assert(assert(thread.pending_ui_request(th.id)).id == "seq-1")

    feed_keys("y")
    helpers.wait_for(function()
      local pending = thread.pending_ui_request(th.id)
      return pending ~= nil and pending.id == "seq-2" and #ui.floats.active_floats() == 1
    end, 3000, "second dialog should open after first resolves")

    local second_dlg = ui.floats.active_floats()[1]
    assert(helpers.buf_text(second_dlg.buf):find("fast", 1, true))
    feed_keys("j<CR>")

    helpers.wait_for(function()
      return th.status == "idle"
    end, 3000, "turn should finish after second dialog")

    local frames = ui_response_frames(ctx.trace_log)
    assert(#frames == 2, "expected 2 response frames, got " .. #frames)
    assert(frames[1].id == "seq-1" and frames[1].confirmed == true)
    assert(frames[2].id == "seq-2" and frames[2].value == "safe")
  end)
end)

test(
  "first expiring request closes cleanly without response and second remains answerable",
  function()
    helpers.with_workspace({
      prefix = "ext-ui-expire-first",
      trace_log = true,
      reply_rules = {
        rules = {
          {
            contains = "ASK_EXPIRE",
            concurrent_ui_requests = {
              { id = "exp-1", method = "confirm", title = "Short confirm", timeout = 120 },
              { id = "keep-2", method = "confirm", title = "Persistent confirm" },
            },
          },
        },
      },
    }, function(ctx)
      local th = assert(ui.open_thread(nil, { create_new = true }))

      assert(thread.send(th.id, "ASK_EXPIRE"))
      helpers.wait_for(function()
        return #ui.floats.active_floats() == 1
      end, 3000, "first dialog should open")

      helpers.wait_for(function()
        local pending = thread.pending_ui_request(th.id)
        return pending ~= nil and pending.id == "keep-2" and #ui.floats.active_floats() == 1
      end, 3000, "second dialog should open after first expires")

      assert(#ui_response_frames(ctx.trace_log) == 0, "expired request must emit zero responses")
      feed_keys("y")

      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000, "turn should finish after answering second dialog")

      local frames = ui_response_frames(ctx.trace_log)
      assert(#frames == 1 and frames[1].id == "keep-2" and frames[1].confirmed == true)
      assert(th.messages[#th.messages].text:find("exp-1=expired", 1, true))
      assert(th.messages[#th.messages].text:find("keep-2=ui:confirmed:true", 1, true))
    end)
  end
)

test("stale dialog handle cannot answer a subsequent request", function()
  helpers.with_workspace({
    prefix = "ext-ui-stale-handle",
    trace_log = true,
    reply_rules = {
      rules = {
        {
          contains = "ASK_STALE",
          concurrent_ui_requests = {
            { id = "stale-1", method = "confirm", title = "Expiring first", timeout = 120 },
            { id = "fresh-2", method = "confirm", title = "Fresh second" },
          },
        },
      },
    },
  }, function(ctx)
    local th = assert(ui.open_thread(nil, { create_new = true }))

    assert(thread.send(th.id, "ASK_STALE"))
    helpers.wait_for(function()
      return #ui.floats.active_floats() == 1
    end, 3000, "first dialog should open")
    local first_session = assert(ui.open_pending_ui_request({ thread_id = th.id }))
    assert(first_session.request_id == "stale-1")

    helpers.wait_for(function()
      local pending = thread.pending_ui_request(th.id)
      return pending ~= nil and pending.id == "fresh-2" and #ui.floats.active_floats() == 1
    end, 3000, "second dialog should replace expired first")

    local late_ok = first_session.choose(true)
    assert(late_ok == false, "stale dialog handle must refuse late reply")
    assert(
      assert(thread.pending_ui_request(th.id)).id == "fresh-2",
      "stale handle must not consume subsequent request"
    )
    assert(#ui_response_frames(ctx.trace_log) == 0)

    feed_keys("n")
    helpers.wait_for(function()
      return th.status == "idle"
    end, 3000, "fresh second dialog must still be answerable")

    local frames = ui_response_frames(ctx.trace_log)
    assert(#frames == 1 and frames[1].id == "fresh-2" and frames[1].confirmed == false)
  end)
end)

test("background thread does not steal focus and opens pending request on switch", function()
  helpers.with_workspace({
    prefix = "ext-ui-bg-switch",
    trace_log = true,
    reply_rules = {
      rules = {
        {
          contains = "BG_ASK",
          concurrent_ui_requests = {
            { id = "bg-1", method = "confirm", title = "Background confirm?" },
          },
        },
      },
    },
  }, function(ctx)
    local notes = capture_notifications()
    local th_a = assert(ui.open_thread(nil, { create_new = true }))
    local th_b = assert(thread.create({ ws_id = ctx.ws.id, title = "BgThread" }))
    local win_a = vim.api.nvim_get_current_win()

    assert(thread.send(th_b.id, "BG_ASK"))
    helpers.wait_for(function()
      return th_b.status == "needs_input"
    end, 3000, "background thread should enter needs_input")

    assert(#ui.floats.active_floats() == 0, "background request must not steal focus")
    assert(vim.api.nvim_get_current_win() == win_a, "focus must remain on active thread A")
    assert(
      ui.extension_status_segment(th_b):find("Needs input", 1, true),
      "status segment must expose Needs input indicator"
    )
    local needs_notes = 0
    for _, n in ipairs(notes) do
      if n.msg:find("Needs input", 1, true) then
        needs_notes = needs_notes + 1
      end
    end
    assert(needs_notes == 1, "expected single non-intrusive notification, got " .. needs_notes)

    assert(ui.open_thread(th_b.id))
    helpers.wait_for(function()
      return #ui.floats.active_floats() == 1
    end, 3000, "switching into background thread should open pending dialog")

    -- Switching away before answering dismisses local popup without cancelling remote request.
    assert(ui.open_thread(th_a.id))
    assert(#ui.floats.active_floats() == 0, "switching tabs must dismiss local popup")
    assert(th_b.status == "needs_input", "tab switch must not cancel remote request")
    assert(#ui_response_frames(ctx.trace_log) == 0)

    assert(ui.open_thread(th_b.id))
    helpers.wait_for(function()
      return #ui.floats.active_floats() == 1
    end, 3000, "switching back should re-open pending dialog")

    feed_keys("y")
    helpers.wait_for(function()
      return th_b.status == "idle"
    end, 3000, "background thread should finish after answering")
  end)
end)

test("insert mode and non-thread splits block auto-open and preserve focus", function()
  helpers.with_workspace({
    prefix = "ext-ui-insert-split",
    trace_log = true,
    reply_rules = {
      rules = {
        {
          contains = "INSERT_ASK",
          concurrent_ui_requests = {
            { id = "ins-1", method = "confirm", title = "Confirm during insert?" },
          },
        },
        {
          contains = "SPLIT_EXPIRE",
          concurrent_ui_requests = {
            { id = "spl-1", method = "confirm", title = "Expiring while away", timeout = 120 },
          },
        },
      },
    },
  }, function(ctx)
    local th = assert(ui.open_thread(nil, { create_new = true }))
    local layout = assert(ui.current_thread_windows())
    vim.api.nvim_set_current_win(layout.cwin)

    run_in_insert_mode(function()
      assert(vim.startswith(vim.api.nvim_get_mode().mode, "i"), "must be in Insert mode")
      assert(thread.send(th.id, "INSERT_ASK"))
      helpers.wait_for(function()
        return th.status == "needs_input"
      end, 3000, "thread should enter needs_input during insert mode")

      assert(#ui.floats.active_floats() == 0, "must not auto-open popup during Insert mode")
      assert(vim.startswith(vim.api.nvim_get_mode().mode, "i"), "must preserve Insert mode")
    end)

    vim.cmd("PideRespondUi")
    assert(#ui.floats.active_floats() == 1, ":PideRespondUi must open pending dialog on demand")
    feed_keys("y")
    helpers.wait_for(function()
      return th.status == "idle"
    end, 3000, "turn should finish after :PideRespondUi response")

    -- Verify focus is not stolen if user switches to another split before popup expires.
    local file_path = ctx.repo .. "/app.lua"
    vim.cmd("topleft vsplit " .. vim.fn.fnameescape(file_path))
    local code_win = vim.api.nvim_get_current_win()
    vim.api.nvim_set_current_win(layout.twin)

    assert(thread.send(th.id, "SPLIT_EXPIRE"))
    helpers.wait_for(function()
      return #ui.floats.active_floats() == 1
    end, 3000, "dialog should open while focused on thread")

    vim.api.nvim_set_current_win(code_win)
    helpers.wait_for(function()
      return #ui.floats.active_floats() == 0 and th.status == "idle"
    end, 3000, "dialog should expire and close")
    assert(
      vim.api.nvim_get_current_win() == code_win,
      "expired dialog must not steal focus after user switched away"
    )
  end)
end)

test("thread stop and override send close active popup without duplicate responses", function()
  helpers.with_workspace({
    prefix = "ext-ui-stop-override",
    trace_log = true,
    reply_rules = {
      rules = {
        {
          contains = "STOP_ASK",
          concurrent_ui_requests = {
            { id = "stp-1", method = "confirm", title = "Will stop" },
          },
        },
        {
          contains = "OVR_ASK",
          concurrent_ui_requests = {
            { id = "ovr-1", method = "confirm", title = "Will override" },
          },
        },
      },
    },
  }, function(ctx)
    local th = assert(ui.open_thread(nil, { create_new = true }))

    assert(thread.send(th.id, "STOP_ASK"))
    helpers.wait_for(function()
      return #ui.floats.active_floats() == 1
    end, 3000, "confirm dialog should open")
    assert(thread.stop(th.id))
    assert(#ui.floats.active_floats() == 0, "stop must close active popup")
    assert(th.status == "idle")

    assert(thread.send(th.id, "OVR_ASK"))
    helpers.wait_for(function()
      return #ui.floats.active_floats() == 1
    end, 3000, "second confirm dialog should open")

    local layout = assert(ui.current_thread_windows())
    vim.api.nvim_set_current_win(layout.cwin)
    ui.buffers.set_composer_text(th.id, "override prompt")
    vim.cmd("PideSend")

    helpers.wait_for(function()
      return #ui.floats.active_floats() == 0 and th.status == "idle"
    end, 3000, "override send must close popup and complete new turn")

    local frames = ui_response_frames(ctx.trace_log)
    local counts = {}
    for _, f in ipairs(frames) do
      counts[f.id] = (counts[f.id] or 0) + 1
    end
    assert((counts["stp-1"] or 0) <= 1, "stop must not send duplicate responses")
    assert((counts["ovr-1"] or 0) <= 1, "override must not send duplicate responses")
  end)
end)

test("controlled subagents support adopted child thread dialogs and unbound run entry", function()
  helpers.with_workspace({
    prefix = "ext-ui-subagents",
    trace_log = true,
  }, function(ctx)
    local parent = assert(ui.open_thread(nil, { create_new = true }))

    local adopted = assert(thread.spawn_subagent({
      goal = "UI_HIGH_RISK:git_push",
      workspace = { mode = "current" },
    }, {
      parent_thread_id = parent.id,
      source_workspace_id = ctx.ws.id,
      execution_workspace_id = ctx.ws.id,
    }))
    local child = adopted.thread

    helpers.wait_for(function()
      return child.status == "needs_input"
    end, 3000, "adopted subagent should pause for high-risk confirmation")
    assert(#ui.floats.active_floats() == 0, "background child thread must not steal focus")

    assert(ui.open_thread(child.id))
    helpers.wait_for(function()
      return #ui.floats.active_floats() == 1
    end, 3000, "opening child thread should show high-risk confirm dialog")
    local dlg = ui.floats.active_floats()[1]
    assert(helpers.buf_text(dlg.buf):find("No (default)", 1, true), "must default high-risk to No")
    feed_keys("<CR>")

    helpers.wait_for(function()
      return subagents.status(adopted.run.run_id) == "completed"
    end, 3000, "adopted subagent should complete after dialog response")

    -- Unbound run (not adopted into any Thread) is still answerable via :PideRespondUi.
    assert(ui.open_thread(parent.id))
    local unbound = assert(subagents.spawn({
      goal = "UI_HIGH_RISK:flag",
      workspace = { mode = "current" },
    }, {
      source_workspace_id = ctx.ws.id,
      execution_workspace_id = ctx.ws.id,
    }))
    helpers.wait_for(function()
      return subagents.pending_ui_request(unbound.run_id) ~= nil
    end, 3000, "unbound run should pause on high-risk confirmation")
    assert(#ui.floats.active_floats() == 0, "unbound run must never auto-steal focus")

    vim.cmd("PideRespondUi " .. unbound.run_id)
    assert(#ui.floats.active_floats() == 1, ":PideRespondUi <run_id> must open unbound run dialog")
    feed_keys("y")

    helpers.wait_for(function()
      return subagents.status(unbound.run_id) == "completed"
    end, 3000, "unbound run should complete after response")
  end)
end)

test(
  "non-blocking notify, setStatus, setWidget, and setTitle update UI with zero responses",
  function()
    helpers.with_workspace({
      prefix = "ext-ui-nonblocking",
      trace_log = true,
      reply_rules = {
        rules = {
          {
            contains = "RUN_NONBLOCK",
            before_events = {
              {
                type = "extension_ui_request",
                id = "nb-1",
                method = "notify",
                message = "ext info msg",
                notifyType = "info",
              },
              {
                type = "extension_ui_request",
                id = "nb-2",
                method = "notify",
                message = "ext warn msg",
                notifyType = "warning",
              },
              {
                type = "extension_ui_request",
                id = "nb-3",
                method = "notify",
                message = "ext err msg",
                notifyType = "error",
              },
              {
                type = "extension_ui_request",
                id = "nb-4",
                method = "setStatus",
                statusKey = "lint",
                statusText = "lint: ok",
              },
              {
                type = "extension_ui_request",
                id = "nb-5",
                method = "setWidget",
                widgetKey = "top-w",
                widgetLines = { "Above line app.lua:1" },
                widgetPlacement = "aboveEditor",
              },
              {
                type = "extension_ui_request",
                id = "nb-6",
                method = "setWidget",
                widgetKey = "bot-w",
                widgetLines = { "Below line helper.lua:2" },
                widgetPlacement = "belowEditor",
              },
              {
                type = "extension_ui_request",
                id = "nb-7",
                method = "setTitle",
                title = "reviewing",
              },
            },
            reply = "nonblocking done",
          },
          {
            contains = "CLEAR_NONBLOCK",
            before_events = {
              {
                type = "extension_ui_request",
                id = "nb-8",
                method = "setStatus",
                statusKey = "lint",
              },
              {
                type = "extension_ui_request",
                id = "nb-9",
                method = "setWidget",
                widgetKey = "top-w",
              },
              {
                type = "extension_ui_request",
                id = "nb-10",
                method = "setWidget",
                widgetKey = "bot-w",
              },
              {
                type = "extension_ui_request",
                id = "nb-11",
                method = "setTitle",
                title = "",
              },
            },
            reply = "cleared done",
          },
        },
      },
    }, function(ctx)
      local notes = capture_notifications()
      local th = assert(ui.open_thread(nil, { create_new = true }))
      local original_title = th.title

      assert(thread.send(th.id, "RUN_NONBLOCK"))
      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000, "non-blocking turn should complete")

      local levels = {}
      for _, n in ipairs(notes) do
        levels[n.msg] = n.level
      end
      assert(levels["ext info msg"] == vim.log.levels.INFO)
      assert(levels["ext warn msg"] == vim.log.levels.WARN)
      assert(levels["ext err msg"] == vim.log.levels.ERROR)

      assert(ui.extension_status_segment(th):find("lint: ok", 1, true), "setStatus must appear")
      local layout = assert(ui.current_thread_windows())
      assert(vim.wo[layout.twin].winbar:find("lint: ok", 1, true), "winbar must show status")
      assert(vim.wo[layout.twin].winbar:find("reviewing", 1, true), "winbar must show title suffix")
      assert(th.title == original_title, "setTitle must never overwrite persisted th.title")
      assert(ui._render_tabline():find("reviewing", 1, true), "tabline must show title suffix")

      local bufs = assert(ui.buffers.get_buffers(th.id))
      local marks = get_widget_marks(bufs.cbuf)
      local saw_above, saw_below = false, false
      for _, mark in ipairs(marks) do
        local det = mark[4]
        if det.virt_lines_above == true and det.virt_lines[1][1][1] == "Above line app.lua:1" then
          saw_above = true
        elseif
          det.virt_lines_above == false and det.virt_lines[1][1][1] == "Below line helper.lua:2"
        then
          saw_below = true
        end
      end
      assert(saw_above and saw_below, "setWidget must distinguish aboveEditor vs belowEditor")

      local transcript_text = helpers.buf_text(bufs.tbuf)
      assert(not transcript_text:find("Above line", 1, true), "widget must never enter transcript")
      assert(not transcript_text:find("Below line", 1, true), "widget must never enter transcript")
      assert(
        ui.buffers.composer_text(th.id) == "",
        "widget virt_lines must never pollute composer text"
      )
      local jsonl = helpers.read_file(th.session_file)
      assert(not jsonl:find("Above line", 1, true), "widget must never enter JSONL")
      assert(
        ui.extract_citations(transcript_text, ctx.repo) == nil,
        "widget text must never enter transcript citation maps"
      )

      assert(thread.send(th.id, "CLEAR_NONBLOCK"))
      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000, "clear turn should complete")

      assert(ui.extension_status_segment(th) == "", "empty setStatus must clear status key")
      assert(#get_widget_marks(bufs.cbuf) == 0, "empty setWidget must clear widget marks")
      assert(not vim.wo[layout.twin].winbar:find("reviewing", 1, true), "empty setTitle must clear")
      assert(#ui_response_frames(ctx.trace_log) == 0, "non-blocking methods must emit 0 responses")
    end)
  end
)

test("set_editor_text syncs empty draft and protects conflicting edits and insert mode", function()
  helpers.with_workspace({
    prefix = "ext-ui-editor-text",
    trace_log = true,
    reply_rules = {
      rules = {
        {
          contains = "SET_CLEAN",
          before_events = {
            {
              type = "extension_ui_request",
              id = "et-1",
              method = "set_editor_text",
              text = "suggested clean draft",
            },
          },
          reply = "clean ok",
        },
        {
          contains = "SET_CONFLICT",
          before_events = {
            {
              type = "extension_ui_request",
              id = "et-2",
              method = "set_editor_text",
              text = "extension replacement",
            },
          },
          reply = "conflict ok",
        },
        {
          contains = "SET_INSERT",
          before_events = {
            {
              type = "extension_ui_request",
              id = "et-3",
              method = "set_editor_text",
              text = "during insert",
            },
          },
          reply = "insert ok",
        },
      },
    },
  }, function(ctx)
    local th = assert(ui.open_thread(nil, { create_new = true }))

    assert(thread.send(th.id, "SET_CLEAN"))
    helpers.wait_for(function()
      return th.status == "idle"
    end, 3000, "clean turn should complete")
    assert(ui.buffers.composer_text(th.id) == "suggested clean draft")

    ui.buffers.set_composer_text(th.id, "user custom draft")
    assert(thread.send(th.id, "SET_CONFLICT"))
    helpers.wait_for(function()
      return th.status == "idle" and #ui.floats.active_floats() == 1
    end, 3000, "conflicting set_editor_text should open compare/adopt prompt")
    assert(
      ui.buffers.composer_text(th.id) == "user custom draft",
      "must not clobber existing user draft"
    )
    -- Select second option (Adopt suggested text).
    feed_keys("j<CR>")
    assert(ui.buffers.composer_text(th.id) == "extension replacement")

    -- In Insert mode, must not clobber draft or open popup.
    local layout = assert(ui.current_thread_windows())
    vim.api.nvim_set_current_win(layout.cwin)
    run_in_insert_mode(function()
      assert(vim.startswith(vim.api.nvim_get_mode().mode, "i"))
      assert(thread.send(th.id, "SET_INSERT"))
      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000, "insert turn should complete")
      assert(#ui.floats.active_floats() == 0, "must not steal focus during Insert mode")
      assert(
        ui.buffers.composer_text(th.id) == "extension replacement",
        "must not clobber draft during Insert mode"
      )
    end)
    assert(#ui_response_frames(ctx.trace_log) == 0, "set_editor_text must emit 0 responses")
  end)
end)

test("reset cleans up active dialogs, timers, listeners, extmarks, and caches", function()
  helpers.with_workspace({
    prefix = "ext-ui-reset",
    reply_rules = {
      rules = {
        {
          contains = "SEED_STATE",
          before_events = {
            {
              type = "extension_ui_request",
              id = "rs-1",
              method = "setStatus",
              statusKey = "ext",
              statusText = "busy",
            },
            {
              type = "extension_ui_request",
              id = "rs-2",
              method = "setWidget",
              widgetKey = "w",
              widgetLines = { "widget line" },
            },
            {
              type = "extension_ui_request",
              id = "rs-3",
              method = "setTitle",
              title = "ext-title",
            },
          },
          reply = "seeded",
        },
        {
          contains = "ASK_RESET",
          concurrent_ui_requests = {
            { id = "rs-dlg", method = "confirm", title = "Timed confirm", timeout = 5000 },
          },
        },
      },
    },
  }, function()
    local th = assert(ui.open_thread(nil, { create_new = true }))
    local bufs = assert(ui.buffers.get_buffers(th.id))

    assert(thread.send(th.id, "SEED_STATE"))
    helpers.wait_for(function()
      return th.status == "idle"
    end, 3000, "seed turn should complete")

    assert(thread.send(th.id, "ASK_RESET"))
    helpers.wait_for(function()
      return #ui.floats.active_floats() == 1
    end, 3000, "timed confirm dialog should open")
    assert(ui.extension_status_segment(th):find("busy", 1, true))
    assert(#get_widget_marks(bufs.cbuf) == 1)

    pide.reset_all()

    assert(#ui.floats.active_floats() == 0, "reset must close all active dialogs")
    assert(ui.extension_status_segment(th.id) == "", "reset must clear cached status")
    assert(
      not vim.api.nvim_buf_is_valid(bufs.cbuf) or #get_widget_marks(bufs.cbuf) == 0,
      "reset must clear widget extmarks"
    )
    local res, err = ui.open_pending_ui_request()
    assert(res == nil and err == "no pending ui request")
  end)
end)

test(
  "WinEnter from code split opens waiting dialog and view_stack push dismisses without cancel",
  function()
    helpers.with_workspace({
      prefix = "ext-ui-winenter-viewstack",
      trace_log = true,
      reply_rules = {
        rules = {
          {
            contains = "SPLIT_WAIT",
            concurrent_ui_requests = {
              { id = "we-1", method = "confirm", title = "Waiting while in code split?" },
            },
          },
        },
      },
    }, function(ctx)
      local th = assert(ui.open_thread(nil, { create_new = true }))
      local layout = assert(ui.current_thread_windows())

      local file_path = ctx.repo .. "/app.lua"
      vim.cmd("topleft vsplit " .. vim.fn.fnameescape(file_path))
      local code_win = vim.api.nvim_get_current_win()
      assert(code_win ~= layout.twin and code_win ~= layout.cwin)

      assert(thread.send(th.id, "SPLIT_WAIT"))
      helpers.wait_for(function()
        return th.status == "needs_input"
      end, 3000, "thread should enter needs_input while focused on code split")
      assert(#ui.floats.active_floats() == 0, "must not auto-open while in code split")

      -- Moving from the code split into the Thread within the same tab opens the waiting dialog.
      vim.api.nvim_set_current_win(layout.twin)
      helpers.wait_for(function()
        return #ui.floats.active_floats() == 1
      end, 3000, "WinEnter into Thread should auto-open waiting dialog")

      -- Pushing a view_stack view must dismiss the dialog locally without cancelling remotely.
      ui.push_view({ kind = "test_overlay", name = "TestView", lines = { "stacked" } })
      assert(#ui.floats.active_floats() == 0, "push_view must close Extension UI float")
      assert(th.status == "needs_input", "push_view must not cancel remote UI request")
      assert(#ui_response_frames(ctx.trace_log) == 0, "push_view must emit 0 RPC responses")

      -- Popping the view back to the Thread restores the waiting dialog and lets the user answer.
      ui.pop_view()
      helpers.wait_for(function()
        return #ui.floats.active_floats() == 1
      end, 3000, "popping view back to Thread should re-open pending dialog")

      feed_keys("y")
      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000, "turn should settle after answering re-opened dialog")

      local frames = ui_response_frames(ctx.trace_log)
      assert(#frames == 1 and frames[1].id == "we-1" and frames[1].confirmed == true)
    end)
  end
)

test(
  "thread_deleted cleans up extension_ui dialogs, timers, statuses, widgets, and titles",
  function()
    helpers.with_workspace({
      prefix = "ext-ui-delete-cleanup",
      reply_rules = {
        rules = {
          {
            contains = "POPULATE_UI",
            before_events = {
              {
                type = "extension_ui_request",
                id = "st-1",
                method = "setStatus",
                statusKey = "lint",
                statusText = "Linting",
              },
              {
                type = "extension_ui_request",
                id = "wg-1",
                method = "setWidget",
                widgetKey = "hint",
                widgetLines = { "Widget Line" },
                widgetPlacement = "aboveEditor",
              },
              {
                type = "extension_ui_request",
                id = "ti-1",
                method = "setTitle",
                title = "CustomExtTitle",
              },
              {
                type = "extension_ui_request",
                id = "ed-1",
                method = "set_editor_text",
                text = "suggested draft",
              },
            },
          },
          {
            contains = "TIMED_DIALOG",
            concurrent_ui_requests = {
              {
                id = "tm-1",
                method = "confirm",
                title = "Timed Confirm",
                message = "Waiting with timer",
                timeout = 5000,
              },
            },
          },
        },
      },
    }, function(ctx)
      local th1 = assert(ui.open_thread(nil, { create_new = true }))
      local th2 = assert(thread.create({ ws_id = ctx.ws.id, title = "Sibling" }))

      -- Non-empty user draft makes set_editor_text open a conflict dialog and store pending text.
      ui.buffers.set_composer_text(th1.id, "user draft")
      assert(thread.send(th1.id, "POPULATE_UI"))
      helpers.wait_for(function()
        return th1.status == "idle"
      end, 3000, "non-blocking UI updates turn should settle")

      assert(ui.extension_status_segment(th1):find("Linting", 1, true))
      assert(ui._render_tabline():find("CustomExtTitle", 1, true))
      assert(#get_widget_marks(assert(ui.buffers.get_buffers(th1.id)).cbuf) > 0)
      assert(#ui.floats.active_floats() == 1, "draft conflict dialog should be open")

      assert(thread.delete(th1.id))
      assert(#ui.floats.active_floats() == 0, "conflict dialog for deleted thread must close")
      assert(ui.extension_status_segment(th1.id) == "", "statuses for deleted thread must clear")
      assert(not ui._render_tabline():find("CustomExtTitle", 1, true), "title suffix must clear")
      local pend_res, pend_err = ui.open_pending_ui_request({ thread_id = th1.id })
      assert(pend_res == nil and pend_err == "no pending ui request")

      -- Open a timed dialog on th2, stop it cleanly, then delete th2.
      assert(ui.open_thread(th2.id))
      assert(thread.send(th2.id, "TIMED_DIALOG"))
      helpers.wait_for(function()
        return #ui.floats.active_floats() == 1
      end, 3000, "timed confirm dialog should open")
      assert(thread.stop(th2.id))
      assert(thread.delete(th2.id))
      assert(#ui.floats.active_floats() == 0, "timed dialog must be closed after delete")
      assert(ui.extension_status_segment(th2.id) == "")
    end)
  end
)

print(string.format("extension_ui tests passed (%d/%d)", passed, passed + failed))
if failed > 0 then
  vim.cmd("cquit 1")
end
vim.cmd("qall!")
