local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local comments = require("pide.comments")
local pide = require("pide")
local subagents = require("pide.subagents")
local thread = require("pide.thread")
local ui = require("pide.ui")

local suite = helpers.new_suite("extension_ui")

local function with_ext_ws(opts, fn)
  local merged = vim.tbl_extend("force", { skip_git_cache_refresh = true }, opts or {})
  return helpers.with_workspace(merged, fn)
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

local function wait_float(msg)
  helpers.wait_for(function()
    return #ui.floats.active_floats() == 1
  end, 3000, msg or "dialog should auto-open")
  return ui.floats.active_floats()[1]
end

local function wait_idle(th, msg)
  helpers.wait_for(function()
    return th.status == "idle"
  end, 3000, msg or "turn should settle")
end

suite.test(
  "confirm dialog shows title, message, risk note and defaults high-risk actions to No",
  function()
    with_ext_ws({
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
      local dlg = wait_float("high-risk confirm dialog should auto-open")
      local body = helpers.buf_text(dlg.buf)
      helpers.assert_contains(body, "Remote history will be overwritten.")
      helpers.assert_contains(body, "Risk:")
      helpers.assert_contains(body, "No (default)")

      feed_keys("<CR>")
      wait_idle(th, "turn should settle after confirm")
      helpers.assert_eq(vim.api.nvim_get_current_win(), origin_win)

      local frames = ui_response_frames(ctx.trace_log)
      helpers.assert_eq(#frames, 1)
      helpers.assert_eq(frames[1].id, "c-risk-1")
      helpers.assert_eq(frames[1].confirmed, false)
      helpers.assert_contains(th.messages[#th.messages].text, "confirmed:false")
    end)
  end
)

suite.test("confirm dialog accepts explicit Yes via y shortcut", function()
  with_ext_ws({
    prefix = "ext-ui-confirm-yes",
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
      },
    },
  }, function(ctx)
    local th = assert(ui.open_thread(nil, { create_new = true }))
    assert(thread.send(th.id, "ASK_YES"))
    wait_float("confirm dialog should auto-open")
    feed_keys("y")
    wait_idle(th, "turn should settle after Yes")

    local frames = ui_response_frames(ctx.trace_log)
    helpers.assert_eq(#frames, 1)
    helpers.assert_eq(frames[1].id, "c-yes-1")
    helpers.assert_eq(frames[1].confirmed, true)
  end)
end)

suite.test("confirm dialog cancels with cancelled=true on Esc", function()
  with_ext_ws({
    prefix = "ext-ui-confirm-esc",
    trace_log = true,
    reply_rules = {
      rules = {
        {
          contains = "ASK_ESC",
          concurrent_ui_requests = {
            { id = "c-esc-1", method = "confirm", title = "Proceed?" },
          },
        },
      },
    },
  }, function(ctx)
    local th = assert(ui.open_thread(nil, { create_new = true }))
    assert(thread.send(th.id, "ASK_ESC"))
    wait_float("confirm dialog should auto-open")
    feed_keys("<Esc>")
    wait_idle(th, "turn should settle after Esc")

    local frames = ui_response_frames(ctx.trace_log)
    helpers.assert_eq(#frames, 1)
    helpers.assert_eq(frames[1].id, "c-esc-1")
    helpers.assert_eq(frames[1].cancelled, true)
  end)
end)

suite.test("select dialog maps structured option labels to string return values", function()
  with_ext_ws({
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
    local dlg = wait_float("select dialog should auto-open")
    local body = helpers.buf_text(dlg.buf)
    helpers.assert_contains(body, "Allow once — Single command")
    helpers.assert_contains(body, "Always block")

    feed_keys("j<CR>")
    wait_idle(th, "turn should settle after select")

    local frames = ui_response_frames(ctx.trace_log)
    helpers.assert_eq(#frames, 1)
    helpers.assert_eq(frames[1].id, "sel-1")
    helpers.assert_eq(frames[1].value, "always_block")
    helpers.assert_contains(th.messages[#th.messages].text, "value:always_block")
  end)
end)

suite.test("input dialog honors placeholder overlay and submits single-line value", function()
  with_ext_ws({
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
    local dlg = wait_float("input dialog should auto-open")
    helpers.assert_eq(helpers.buf_text(dlg.buf), "", "placeholder must not pollute buffer text")
    local ns = assert(vim.api.nvim_get_namespaces().pide_extension_input_placeholder)
    local marks = vim.api.nvim_buf_get_extmarks(dlg.buf, ns, 0, -1, { details = true })
    helpers.assert_eq(#marks, 1)
    helpers.assert_eq(marks[1][4].virt_text[1][1], "feat/my-branch")

    vim.api.nvim_buf_set_lines(dlg.buf, 0, -1, false, { "feat/ext-ui" })
    vim.cmd("stopinsert")
    feed_keys("<CR>")
    wait_idle(th, "turn should settle after input submit")

    local frames = ui_response_frames(ctx.trace_log)
    helpers.assert_eq(#frames, 1)
    helpers.assert_eq(frames[1].id, "in-1")
    helpers.assert_eq(frames[1].value, "feat/ext-ui")
  end)
end)

suite.test(
  "editor dialog honors prefill, skips invented timeout, and submits via :PideSend",
  function()
    with_ext_ws({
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
      local dlg = wait_float("editor dialog should auto-open")
      helpers.assert_eq(helpers.buf_text(dlg.buf), "Line 1\nLine 2")

      local lhs_list = {}
      for _, m in ipairs(vim.api.nvim_buf_get_keymap(dlg.buf, "n")) do
        table.insert(lhs_list, m.lhs)
      end
      helpers.assert_contains(lhs_list, "<C-CR>")
      helpers.assert_contains(lhs_list, "<C-X><CR>")

      vim.wait(150, function()
        return false
      end, 25)
      helpers.assert_eq(dlg.is_open(), true, "editor must remain open without invented timeout")

      vim.api.nvim_buf_set_lines(dlg.buf, 0, -1, false, { "Line 1", "Line 2", "Line 3" })
      vim.cmd("PideSend")
      wait_idle(th, "turn should settle after editor :PideSend")

      local frames = ui_response_frames(ctx.trace_log)
      helpers.assert_eq(#frames, 1)
      helpers.assert_eq(frames[1].id, "ed-1")
      helpers.assert_eq(frames[1].value, "Line 1\nLine 2\nLine 3")
    end)
  end
)

suite.test(
  "send dispatch stops on extension editor validation error without Composer fallback",
  function()
    with_ext_ws({
      prefix = "ext-ui-send-validate",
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
      local ed_dlg = wait_float("editor dialog should auto-open")
      vim.api.nvim_buf_set_lines(ed_dlg.buf, 0, -1, false, { "   " })
      vim.cmd("PideSend")

      helpers.assert_eq(ed_dlg.is_open(), true)
      helpers.assert_eq(helpers.buf_text(ed_dlg.buf), "   ")
      helpers.assert_eq(ui.buffers.composer_text(th.id), "must not be sent to composer")
      helpers.assert_eq(#ui_response_frames(ctx.trace_log), 0)
      assert(#notes > 0, "validation failure should notify user")

      vim.api.nvim_buf_set_lines(ed_dlg.buf, 0, -1, false, { "valid content" })
      vim.cmd("PideSend")
      wait_idle(th, "valid editor submit should resolve request")
      local frames = ui_response_frames(ctx.trace_log)
      helpers.assert_eq(#frames, 1)
      helpers.assert_eq(frames[1].value, "valid content")
    end)
  end
)

suite.test("focused Comment editor takes send priority over open Extension editor", function()
  with_ext_ws({
    prefix = "ext-ui-comment-priority",
    trace_log = true,
    reply_rules = {
      rules = {
        {
          contains = "ASK_ED_PRIO",
          concurrent_ui_requests = {
            {
              id = "ed-prio-1",
              method = "editor",
              title = "Note",
              prefill = "ready",
            },
          },
        },
      },
    },
  }, function(ctx)
    local th = assert(ui.open_thread(nil, { create_new = true }))
    assert(thread.send(th.id, "ASK_ED_PRIO"))
    local ed_dlg = wait_float("editor dialog should auto-open")

    vim.cmd("vsplit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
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

    helpers.assert_eq(comment_session.is_open(), true)
    helpers.assert_eq(ed_dlg.is_open(), true)
    helpers.assert_eq(#ui_response_frames(ctx.trace_log), 0)
    comment_session.close({ restore_focus = false })
    assert(thread.stop(th.id))
  end)
end)

suite.test("two sequential requests on same thread open one at a time in order", function()
  with_ext_ws({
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
    wait_float("first dialog should open")
    helpers.assert_eq(#ui.floats.active_floats(), 1)
    helpers.assert_eq(assert(thread.pending_ui_request(th.id)).id, "seq-1")

    feed_keys("y")
    helpers.wait_for(function()
      local pending = thread.pending_ui_request(th.id)
      return pending ~= nil and pending.id == "seq-2" and #ui.floats.active_floats() == 1
    end, 3000, "second dialog should open after first resolves")

    local second_dlg = ui.floats.active_floats()[1]
    helpers.assert_contains(helpers.buf_text(second_dlg.buf), "fast")
    feed_keys("j<CR>")
    wait_idle(th, "turn should finish after second dialog")

    local frames = ui_response_frames(ctx.trace_log)
    helpers.assert_eq(#frames, 2)
    helpers.assert_eq(frames[1].id, "seq-1")
    helpers.assert_eq(frames[1].confirmed, true)
    helpers.assert_eq(frames[2].id, "seq-2")
    helpers.assert_eq(frames[2].value, "safe")
  end)
end)

suite.test(
  "first expiring request closes cleanly without response and second remains answerable",
  function()
    with_ext_ws({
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
      wait_float("first dialog should open")

      helpers.wait_for(function()
        local pending = thread.pending_ui_request(th.id)
        return pending ~= nil and pending.id == "keep-2" and #ui.floats.active_floats() == 1
      end, 3000, "second dialog should open after first expires")

      helpers.assert_eq(#ui_response_frames(ctx.trace_log), 0)
      feed_keys("y")
      wait_idle(th, "turn should finish after answering second dialog")

      local frames = ui_response_frames(ctx.trace_log)
      helpers.assert_eq(#frames, 1)
      helpers.assert_eq(frames[1].id, "keep-2")
      helpers.assert_eq(frames[1].confirmed, true)
      helpers.assert_contains(th.messages[#th.messages].text, "exp-1=expired")
      helpers.assert_contains(th.messages[#th.messages].text, "keep-2=ui:confirmed:true")
    end)
  end
)

suite.test("stale dialog handle cannot answer a subsequent request", function()
  with_ext_ws({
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
    wait_float("first dialog should open")
    local first_session = assert(ui.open_pending_ui_request({ thread_id = th.id }))
    helpers.assert_eq(first_session.request_id, "stale-1")

    helpers.wait_for(function()
      local pending = thread.pending_ui_request(th.id)
      return pending ~= nil and pending.id == "fresh-2" and #ui.floats.active_floats() == 1
    end, 3000, "second dialog should replace expired first")

    helpers.assert_eq(first_session.choose(true), false)
    helpers.assert_eq(assert(thread.pending_ui_request(th.id)).id, "fresh-2")
    helpers.assert_eq(#ui_response_frames(ctx.trace_log), 0)

    feed_keys("n")
    wait_idle(th, "fresh second dialog must still be answerable")

    local frames = ui_response_frames(ctx.trace_log)
    helpers.assert_eq(#frames, 1)
    helpers.assert_eq(frames[1].id, "fresh-2")
    helpers.assert_eq(frames[1].confirmed, false)
  end)
end)

suite.test("background thread does not steal focus and opens pending request on switch", function()
  with_ext_ws({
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

    helpers.assert_eq(#ui.floats.active_floats(), 0)
    helpers.assert_eq(vim.api.nvim_get_current_win(), win_a)
    helpers.assert_contains(ui.extension_status_segment(th_b), "Needs input")
    local needs_notes = 0
    for _, n in ipairs(notes) do
      if n.msg:find("Needs input", 1, true) then
        needs_notes = needs_notes + 1
      end
    end
    helpers.assert_eq(needs_notes, 1)

    assert(ui.open_thread(th_b.id))
    wait_float("switching into background thread should open pending dialog")

    assert(ui.open_thread(th_a.id))
    helpers.assert_eq(#ui.floats.active_floats(), 0)
    helpers.assert_eq(th_b.status, "needs_input")
    helpers.assert_eq(#ui_response_frames(ctx.trace_log), 0)

    assert(ui.open_thread(th_b.id))
    wait_float("switching back should re-open pending dialog")
    feed_keys("y")
    wait_idle(th_b, "background thread should finish after answering")
  end)
end)

suite.test(
  "insert mode blocks auto-open and :PideRespondUi opens pending dialog on demand",
  function()
    with_ext_ws({
      prefix = "ext-ui-insert-guard",
      trace_log = true,
      reply_rules = {
        rules = {
          {
            contains = "INSERT_ASK",
            concurrent_ui_requests = {
              { id = "ins-1", method = "confirm", title = "Confirm during insert?" },
            },
          },
        },
      },
    }, function()
      local th = assert(ui.open_thread(nil, { create_new = true }))
      local layout = assert(ui.current_thread_windows())
      vim.api.nvim_set_current_win(layout.cwin)

      run_in_insert_mode(function()
        assert(vim.startswith(vim.api.nvim_get_mode().mode, "i"), "must be in Insert mode")
        assert(thread.send(th.id, "INSERT_ASK"))
        helpers.wait_for(function()
          return th.status == "needs_input"
        end, 3000, "thread should enter needs_input during insert mode")
        helpers.assert_eq(#ui.floats.active_floats(), 0)
        assert(vim.startswith(vim.api.nvim_get_mode().mode, "i"), "must preserve Insert mode")
      end)

      vim.cmd("PideRespondUi")
      helpers.assert_eq(#ui.floats.active_floats(), 1)
      feed_keys("y")
      wait_idle(th, "turn should finish after :PideRespondUi response")
    end)
  end
)

suite.test("expired dialog does not steal focus after user switches to another split", function()
  with_ext_ws({
    prefix = "ext-ui-split-expire",
    reply_rules = {
      rules = {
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

    vim.cmd("topleft vsplit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
    local code_win = vim.api.nvim_get_current_win()
    vim.api.nvim_set_current_win(layout.twin)

    assert(thread.send(th.id, "SPLIT_EXPIRE"))
    wait_float("dialog should open while focused on thread")

    vim.api.nvim_set_current_win(code_win)
    helpers.wait_for(function()
      return #ui.floats.active_floats() == 0 and th.status == "idle"
    end, 3000, "dialog should expire and close")
    helpers.assert_eq(vim.api.nvim_get_current_win(), code_win)
  end)
end)

suite.test("thread stop closes active popup without sending duplicate responses", function()
  with_ext_ws({
    prefix = "ext-ui-stop",
    trace_log = true,
    reply_rules = {
      rules = {
        {
          contains = "STOP_ASK",
          concurrent_ui_requests = {
            { id = "stp-1", method = "confirm", title = "Will stop" },
          },
        },
      },
    },
  }, function(ctx)
    local th = assert(ui.open_thread(nil, { create_new = true }))
    assert(thread.send(th.id, "STOP_ASK"))
    wait_float("confirm dialog should open")

    assert(thread.stop(th.id))
    helpers.assert_eq(#ui.floats.active_floats(), 0)
    helpers.assert_eq(th.status, "idle")
    assert(#ui_response_frames(ctx.trace_log) <= 1, "stop must not send duplicate responses")
  end)
end)

suite.test("override send closes active popup and completes new turn without duplicates", function()
  with_ext_ws({
    prefix = "ext-ui-override",
    trace_log = true,
    reply_rules = {
      rules = {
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
    assert(thread.send(th.id, "OVR_ASK"))
    wait_float("confirm dialog should open")

    local layout = assert(ui.current_thread_windows())
    vim.api.nvim_set_current_win(layout.cwin)
    ui.buffers.set_composer_text(th.id, "override prompt")
    vim.cmd("PideSend")

    helpers.wait_for(function()
      return #ui.floats.active_floats() == 0 and th.status == "idle"
    end, 3000, "override send must close popup and complete new turn")
    assert(#ui_response_frames(ctx.trace_log) <= 1, "override must not send duplicate responses")
  end)
end)

suite.test(
  "adopted subagent child thread opens high-risk confirm on focus without stealing",
  function()
    with_ext_ws({ prefix = "ext-ui-subagent-adopted" }, function(ctx)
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
      helpers.assert_eq(#ui.floats.active_floats(), 0)

      assert(ui.open_thread(child.id))
      local dlg = wait_float("opening child thread should show high-risk confirm dialog")
      helpers.assert_contains(helpers.buf_text(dlg.buf), "No (default)")
      feed_keys("<CR>")

      helpers.wait_for(function()
        return subagents.status(adopted.run.run_id) == "completed"
      end, 3000, "adopted subagent should complete after dialog response")
    end)
  end
)

suite.test(
  "unbound subagent run never steals focus and responds via :PideRespondUi <run_id>",
  function()
    with_ext_ws({ prefix = "ext-ui-subagent-unbound" }, function(ctx)
      assert(ui.open_thread(nil, { create_new = true }))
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
      helpers.assert_eq(#ui.floats.active_floats(), 0)

      vim.cmd("PideRespondUi " .. unbound.run_id)
      helpers.assert_eq(#ui.floats.active_floats(), 1)
      feed_keys("y")

      helpers.wait_for(function()
        return subagents.status(unbound.run_id) == "completed"
      end, 3000, "unbound run should complete after response")
    end)
  end
)

suite.test(
  "non-blocking notify routes info, warning, and error levels with zero responses",
  function()
    with_ext_ws({
      prefix = "ext-ui-nb-notify",
      trace_log = true,
      reply_rules = {
        rules = {
          {
            contains = "RUN_NOTIFY",
            before_events = {
              {
                type = "extension_ui_request",
                id = "n1",
                method = "notify",
                message = "ext info msg",
                notifyType = "info",
              },
              {
                type = "extension_ui_request",
                id = "n2",
                method = "notify",
                message = "ext warn msg",
                notifyType = "warning",
              },
              {
                type = "extension_ui_request",
                id = "n3",
                method = "notify",
                message = "ext err msg",
                notifyType = "error",
              },
            },
            reply = "notify done",
          },
        },
      },
    }, function(ctx)
      local notes = capture_notifications()
      local th = assert(ui.open_thread(nil, { create_new = true }))
      assert(thread.send(th.id, "RUN_NOTIFY"))
      wait_idle(th)

      local levels = {}
      for _, n in ipairs(notes) do
        levels[n.msg] = n.level
      end
      helpers.assert_eq(levels["ext info msg"], vim.log.levels.INFO)
      helpers.assert_eq(levels["ext warn msg"], vim.log.levels.WARN)
      helpers.assert_eq(levels["ext err msg"], vim.log.levels.ERROR)
      helpers.assert_eq(#ui_response_frames(ctx.trace_log), 0)
    end)
  end
)

suite.test(
  "non-blocking setStatus updates winbar status segment and clears on empty update",
  function()
    with_ext_ws({
      prefix = "ext-ui-nb-status",
      trace_log = true,
      reply_rules = {
        rules = {
          {
            contains = "SET_STATUS",
            before_events = {
              {
                type = "extension_ui_request",
                id = "s1",
                method = "setStatus",
                statusKey = "lint",
                statusText = "lint: ok",
              },
            },
            reply = "status set",
          },
          {
            contains = "CLR_STATUS",
            before_events = {
              {
                type = "extension_ui_request",
                id = "s2",
                method = "setStatus",
                statusKey = "lint",
              },
            },
            reply = "status cleared",
          },
        },
      },
    }, function(ctx)
      local th = assert(ui.open_thread(nil, { create_new = true }))
      local layout = assert(ui.current_thread_windows())

      assert(thread.send(th.id, "SET_STATUS"))
      wait_idle(th)
      helpers.assert_contains(ui.extension_status_segment(th), "lint: ok")
      helpers.assert_contains(vim.wo[layout.twin].winbar, "lint: ok")

      assert(thread.send(th.id, "CLR_STATUS"))
      wait_idle(th)
      helpers.assert_eq(ui.extension_status_segment(th), "")
      helpers.assert_eq(#ui_response_frames(ctx.trace_log), 0)
    end)
  end
)

suite.test(
  "non-blocking setWidget renders above/below composer marks isolated from transcript and clears",
  function()
    with_ext_ws({
      prefix = "ext-ui-nb-widget",
      trace_log = true,
      reply_rules = {
        rules = {
          {
            contains = "SET_WIDGET",
            before_events = {
              {
                type = "extension_ui_request",
                id = "w1",
                method = "setWidget",
                widgetKey = "top-w",
                widgetLines = { "Above line app.lua:1" },
                widgetPlacement = "aboveEditor",
              },
              {
                type = "extension_ui_request",
                id = "w2",
                method = "setWidget",
                widgetKey = "bot-w",
                widgetLines = { "Below line helper.lua:2" },
                widgetPlacement = "belowEditor",
              },
            },
            reply = "widget set",
          },
          {
            contains = "CLR_WIDGET",
            before_events = {
              {
                type = "extension_ui_request",
                id = "w3",
                method = "setWidget",
                widgetKey = "top-w",
              },
              {
                type = "extension_ui_request",
                id = "w4",
                method = "setWidget",
                widgetKey = "bot-w",
              },
            },
            reply = "widget cleared",
          },
        },
      },
    }, function(ctx)
      local th = assert(ui.open_thread(nil, { create_new = true }))
      local bufs = assert(ui.buffers.get_buffers(th.id))

      assert(thread.send(th.id, "SET_WIDGET"))
      wait_idle(th)

      local saw_above, saw_below = false, false
      for _, mark in ipairs(get_widget_marks(bufs.cbuf)) do
        local det = mark[4]
        if det.virt_lines_above == true and det.virt_lines[1][1][1] == "Above line app.lua:1" then
          saw_above = true
        elseif
          det.virt_lines_above == false and det.virt_lines[1][1][1] == "Below line helper.lua:2"
        then
          saw_below = true
        end
      end
      helpers.assert_eq(saw_above, true)
      helpers.assert_eq(saw_below, true)
      local transcript_text = helpers.buf_text(bufs.tbuf)
      assert(not transcript_text:find("Above line", 1, true))
      assert(not transcript_text:find("Below line", 1, true))
      helpers.assert_eq(ui.buffers.composer_text(th.id), "")
      assert(not helpers.read_file(th.session_file):find("Above line", 1, true))
      helpers.assert_eq(ui.extract_citations(transcript_text, ctx.repo), nil)

      assert(thread.send(th.id, "CLR_WIDGET"))
      wait_idle(th)
      helpers.assert_eq(#get_widget_marks(bufs.cbuf), 0)
      helpers.assert_eq(#ui_response_frames(ctx.trace_log), 0)
    end)
  end
)

suite.test(
  "non-blocking setTitle updates winbar and tabline suffix without mutating th.title and clears",
  function()
    with_ext_ws({
      prefix = "ext-ui-nb-title",
      trace_log = true,
      reply_rules = {
        rules = {
          {
            contains = "SET_TITLE",
            before_events = {
              {
                type = "extension_ui_request",
                id = "t1",
                method = "setTitle",
                title = "reviewing",
              },
            },
            reply = "title set",
          },
          {
            contains = "CLR_TITLE",
            before_events = {
              { type = "extension_ui_request", id = "t2", method = "setTitle", title = "" },
            },
            reply = "title cleared",
          },
        },
      },
    }, function(ctx)
      local th = assert(ui.open_thread(nil, { create_new = true }))
      local layout = assert(ui.current_thread_windows())
      local original_title = th.title

      assert(thread.send(th.id, "SET_TITLE"))
      wait_idle(th)
      helpers.assert_contains(vim.wo[layout.twin].winbar, "reviewing")
      helpers.assert_contains(ui._render_tabline(), "reviewing")
      helpers.assert_eq(th.title, original_title)

      assert(thread.send(th.id, "CLR_TITLE"))
      wait_idle(th)
      assert(not vim.wo[layout.twin].winbar:find("reviewing", 1, true))
      helpers.assert_eq(#ui_response_frames(ctx.trace_log), 0)
    end)
  end
)

suite.test("set_editor_text syncs empty draft and opens conflict prompt on user draft", function()
  with_ext_ws({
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
      },
    },
  }, function(ctx)
    local th = assert(ui.open_thread(nil, { create_new = true }))

    assert(thread.send(th.id, "SET_CLEAN"))
    wait_idle(th)
    helpers.assert_eq(ui.buffers.composer_text(th.id), "suggested clean draft")

    ui.buffers.set_composer_text(th.id, "user custom draft")
    assert(thread.send(th.id, "SET_CONFLICT"))
    helpers.wait_for(function()
      return th.status == "idle" and #ui.floats.active_floats() == 1
    end, 3000, "conflicting set_editor_text should open compare/adopt prompt")
    helpers.assert_eq(ui.buffers.composer_text(th.id), "user custom draft")

    feed_keys("j<CR>")
    helpers.assert_eq(ui.buffers.composer_text(th.id), "extension replacement")
    helpers.assert_eq(#ui_response_frames(ctx.trace_log), 0)
  end)
end)

suite.test("set_editor_text preserves draft without stealing focus during Insert mode", function()
  with_ext_ws({
    prefix = "ext-ui-editor-insert",
    trace_log = true,
    reply_rules = {
      rules = {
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
    ui.buffers.set_composer_text(th.id, "keep typing")
    local layout = assert(ui.current_thread_windows())
    vim.api.nvim_set_current_win(layout.cwin)

    run_in_insert_mode(function()
      assert(vim.startswith(vim.api.nvim_get_mode().mode, "i"))
      assert(thread.send(th.id, "SET_INSERT"))
      wait_idle(th)
      helpers.assert_eq(#ui.floats.active_floats(), 0)
      helpers.assert_eq(ui.buffers.composer_text(th.id), "keep typing")
    end)
    helpers.assert_eq(#ui_response_frames(ctx.trace_log), 0)
  end)
end)

suite.test("reset cleans up active dialogs, timers, listeners, extmarks, and caches", function()
  with_ext_ws({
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
    wait_idle(th)
    assert(thread.send(th.id, "ASK_RESET"))
    wait_float("timed confirm dialog should open")
    helpers.assert_contains(ui.extension_status_segment(th), "busy")
    helpers.assert_eq(#get_widget_marks(bufs.cbuf), 1)

    pide.reset_all()

    helpers.assert_eq(#ui.floats.active_floats(), 0)
    helpers.assert_eq(ui.extension_status_segment(th.id), "")
    assert(not vim.api.nvim_buf_is_valid(bufs.cbuf) or #get_widget_marks(bufs.cbuf) == 0)
    local res, err = ui.open_pending_ui_request()
    helpers.assert_eq(res, nil)
    helpers.assert_eq(err, "no pending ui request")
  end)
end)

suite.test(
  "WinEnter from code split opens waiting dialog and view_stack push dismisses without cancel",
  function()
    with_ext_ws({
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

      vim.cmd("topleft vsplit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
      local code_win = vim.api.nvim_get_current_win()
      assert(code_win ~= layout.twin)
      assert(code_win ~= layout.cwin)

      assert(thread.send(th.id, "SPLIT_WAIT"))
      helpers.wait_for(function()
        return th.status == "needs_input"
      end, 3000, "thread should enter needs_input while focused on code split")
      helpers.assert_eq(#ui.floats.active_floats(), 0)

      vim.api.nvim_set_current_win(layout.twin)
      wait_float("WinEnter into Thread should auto-open waiting dialog")

      ui.push_view({ kind = "test_overlay", name = "TestView", lines = { "stacked" } })
      helpers.assert_eq(#ui.floats.active_floats(), 0)
      helpers.assert_eq(th.status, "needs_input")
      helpers.assert_eq(#ui_response_frames(ctx.trace_log), 0)

      ui.pop_view()
      wait_float("popping view back to Thread should re-open pending dialog")
      feed_keys("y")
      wait_idle(th)

      local frames = ui_response_frames(ctx.trace_log)
      helpers.assert_eq(#frames, 1)
      helpers.assert_eq(frames[1].id, "we-1")
      helpers.assert_eq(frames[1].confirmed, true)
    end)
  end
)

suite.test("thread_deleted cleans up conflict dialogs, statuses, widgets, and titles", function()
  with_ext_ws({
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
      },
    },
  }, function()
    local th1 = assert(ui.open_thread(nil, { create_new = true }))
    ui.buffers.set_composer_text(th1.id, "user draft")
    assert(thread.send(th1.id, "POPULATE_UI"))
    wait_idle(th1)

    helpers.assert_contains(ui.extension_status_segment(th1), "Linting")
    helpers.assert_contains(ui._render_tabline(), "CustomExtTitle")
    assert(#get_widget_marks(assert(ui.buffers.get_buffers(th1.id)).cbuf) > 0)
    helpers.assert_eq(#ui.floats.active_floats(), 1)

    assert(thread.delete(th1.id))
    helpers.assert_eq(#ui.floats.active_floats(), 0)
    helpers.assert_eq(ui.extension_status_segment(th1.id), "")
    assert(not ui._render_tabline():find("CustomExtTitle", 1, true))
    local pend_res, pend_err = ui.open_pending_ui_request({ thread_id = th1.id })
    helpers.assert_eq(pend_res, nil)
    helpers.assert_eq(pend_err, "no pending ui request")
  end)
end)

suite.test("thread_deleted cleans up timed confirm dialog after stop", function()
  with_ext_ws({
    prefix = "ext-ui-delete-timed",
    reply_rules = {
      rules = {
        {
          contains = "TIMED_DIALOG",
          concurrent_ui_requests = {
            { id = "tm-1", method = "confirm", title = "Timed Confirm", timeout = 5000 },
          },
        },
      },
    },
  }, function()
    local th = assert(ui.open_thread(nil, { create_new = true }))
    assert(thread.send(th.id, "TIMED_DIALOG"))
    wait_float("timed confirm dialog should open")

    assert(thread.stop(th.id))
    assert(thread.delete(th.id))
    helpers.assert_eq(#ui.floats.active_floats(), 0)
    helpers.assert_eq(ui.extension_status_segment(th.id), "")
  end)
end)

suite.run()
