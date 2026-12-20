local pide = require("pide")
local config = require("pide.config")
local health = require("pide.health")
local menus = require("pide.menus")
local process = require("pide.process")
local review = require("pide.review")
local subagents = require("pide.subagents")
local thread = require("pide.thread")
local transport_pi = require("pide.transport_pi")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local function read_session_header(session_file)
  local lines = vim.fn.readfile(session_file)
  assert(#lines >= 1, "session file must have a header line: " .. tostring(session_file))
  return vim.json.decode(lines[1])
end

local function read_first_user_prompt(session_file)
  local lines = vim.fn.readfile(session_file)
  for i = 2, #lines do
    local entry = vim.json.decode(lines[i])
    if
      type(entry) == "table"
      and entry.type == "message"
      and type(entry.message) == "table"
      and entry.message.role == "user"
    then
      local content = entry.message.content
      if type(content) == "string" then
        return content
      end
      if type(content) == "table" and type(content[1]) == "table" then
        return content[1].text
      end
    end
  end
  return nil
end

local function has_arg(argv, flag)
  for _, item in ipairs(argv or {}) do
    if item == flag then
      return true
    end
  end
  return false
end

local function arg_values(argv, flag)
  local out = {}
  for i = 1, #(argv or {}) do
    if argv[i] == flag and argv[i + 1] ~= nil then
      table.insert(out, argv[i + 1])
    end
  end
  return out
end

local function wait_status(run_id, expected, timeout_ms)
  local ok = vim.wait(timeout_ms or 5000, function()
    return subagents.status(run_id) == expected
  end, 10)
  assert(
    ok,
    string.format(
      "run %s expected status %s, got %s",
      tostring(run_id),
      tostring(expected),
      tostring(subagents.status(run_id))
    )
  )
end

local function write_seeded_session(ws, name, turns)
  local sessions_dir = ws.root .. "/.pide/sessions"
  vim.fn.mkdir(sessions_dir, "p")
  local path = sessions_dir .. "/" .. name .. ".jsonl"
  local lines = {
    vim.json.encode({
      type = "session",
      id = name,
      cwd = ws.root,
      timestamp = "2026-01-01T00:00:00Z",
    }),
  }
  local seq = 0
  local parent = vim.NIL
  for i, turn in ipairs(turns) do
    seq = seq + 1
    local uid = "e" .. seq
    table.insert(
      lines,
      vim.json.encode({
        type = "message",
        id = uid,
        parentId = parent,
        message = { role = "user", content = { { type = "text", text = "prior " .. i } } },
      })
    )
    seq = seq + 1
    local aid = "e" .. seq
    table.insert(
      lines,
      vim.json.encode({
        type = "message",
        id = aid,
        parentId = uid,
        message = {
          role = "assistant",
          content = { { type = "text", text = "reply " .. i } },
          usage = {
            input = turn.tokens or 0,
            output = 0,
            cacheRead = 0,
            cacheWrite = 0,
            cost = { total = turn.cost or 0 },
          },
        },
      })
    )
    parent = aid
  end
  vim.fn.writefile(lines, path)
  return path
end

local function status_names(events)
  local out = {}
  for _, ev in ipairs(events) do
    table.insert(out, ev.status)
  end
  return out
end

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

local function has_item(list, needle)
  for _, v in ipairs(list or {}) do
    if v == needle then
      return true
    end
  end
  return false
end

test("subagents facade exposes native capabilities, read-only queries, and error paths", function()
  config.apply({})
  local cfg = subagents.setup()
  assert(cfg.provider == "pide" and cfg.max_depth == 2)

  local caps = subagents.capabilities()
  assert(caps.provider == "pide" and caps.available == true)
  assert(
    caps.core.spawn
      and caps.core.status
      and caps.core.stop
      and caps.core.result
      and caps.core.steer
      and caps.core.capabilities
      and caps.core.budget_limits
      and caps.core.dedupe_key
  )
  assert(caps.optional.interrupt == true and caps.optional.resume == false)
  assert(caps.optional.tool_whitelist == true)
  assert(caps.optional.worktree == true and caps.optional.fan_out == true)
  caps.provider = "mutated"
  assert(subagents.capabilities().provider == "pide", "capabilities must return a fresh table")

  subagents.setup({ provider = "pi-subagents" })
  local unavail = subagents.capabilities()
  assert(unavail.provider == "pi-subagents" and unavail.available == false)
  assert(unavail.fallback_provider == "pide" and type(unavail.fallback_notice) == "string")

  assert(subagents.get("run-missing") == nil)
  assert(#subagents.list("ws-missing") == 0)
  assert(#subagents.active_runs("ws-missing") == 0)
  assert(subagents.status("run-missing") == nil)
  assert(subagents.result("run-missing") == nil)

  local steered, steer_err = subagents.steer("run-missing", "wrap up")
  assert(steered == false and type(steer_err) == "string")

  local interrupted, intr_err = subagents.interrupt("run-missing")
  assert(interrupted == false and type(intr_err) == "string")

  local stopped, stop_err = subagents.stop("run-missing")
  assert(stopped == false and type(stop_err) == "string")

  assert(subagents.stop_all() == 0)

  local resumed, resume_err = subagents.resume("run-missing")
  assert(resumed == nil and type(resume_err) == "string")

  local unsub = subagents.on_event(function() end)
  assert(type(unsub) == "function")
  unsub()
  unsub()

  subagents.reset()
  assert(subagents.capabilities().provider == "pide")
end)

test(
  "native spawn creates flat peer session with tools enabled and leaves main thread untouched",
  function()
    helpers.with_workspace("subagent-native-spawn", function(ctx)
      local ws = ctx.ws
      local run, err = subagents.spawn({
        goal = "EDIT:notes/from_subagent.txt:created by native subagent",
        completion = "File exists with expected content",
        instructions = "Write the requested file cleanly",
        comment_block = "[C-1] Apply requested edit",
        dedupe_key = "dedupe-native-1",
      }, {
        source_workspace_id = ws.id,
        execution_workspace_id = ws.id,
        parent_thread_id = "th-parent-1",
        model = "mock-sonnet",
        thinking = "medium",
      })
      assert(run ~= nil, "spawn failed: " .. tostring(err))
      assert(run.provider == "pide")
      assert(run.fallback_notice == nil)
      assert(run.source_workspace_id == ws.id and run.execution_workspace_id == ws.id)
      assert(type(run.pid) == "number" and run.pid > 0)
      assert(type(run.session_file) == "string" and run.session_file ~= "")

      wait_status(run.run_id, "completed")

      local expected_sessions_dir = util.normalize_path(ws.root .. "/.pide/sessions")
      local actual_session_dir = util.normalize_path(vim.fn.fnamemodify(run.session_file, ":h"))
      assert(
        util.path_eq(actual_session_dir, expected_sessions_dir),
        string.format(
          "subagent session must live directly under .pide/sessions (got %s)",
          actual_session_dir
        )
      )

      local edited_path = ws.root .. "/notes/from_subagent.txt"
      assert(vim.fn.filereadable(edited_path) == 1, "subagent must have tools enabled")
      assert(vim.fn.readfile(edited_path)[1] == "created by native subagent")

      local res = subagents.result(run.run_id)
      assert(res ~= nil and res.summary == "edited notes/from_subagent.txt")
      assert(vim.tbl_contains(res.evidence, "notes/from_subagent.txt"))

      local th = assert(thread.create(ws.id, { title = "MainThread" }))
      assert(thread.send(th.id, "hello main"))
      assert(vim.wait(5000, function()
        return thread.get(th.id).status == "idle"
      end, 10))
      local main_th = thread.get(th.id)
      local main_header = read_session_header(main_th.session_file)
      assert(not has_arg(main_header.argv, "-ne"), "main thread must not receive -ne")
      assert(not has_arg(main_header.argv, "-e"), "main thread must not receive -e")
      assert(
        not has_arg(main_header.argv, "--exclude-tools"),
        "main thread must not receive --exclude-tools"
      )
      assert(not has_arg(main_header.argv, "--tools"), "main thread must not receive --tools")
      assert(
        util.path_eq(
          util.normalize_path(vim.fn.fnamemodify(main_th.session_file, ":h")),
          expected_sessions_dir
        ),
        "main thread and subagent sessions must be flat peers"
      )
    end)
  end
)

test(
  "native provider applies CLI isolation flags for default, extensions, and tool allowlist",
  function()
    helpers.with_workspace("subagent-isolation-flags", function(ctx)
      local ws = ctx.ws

      local default_run, err1 = subagents.spawn({
        goal = "default isolation check",
      }, { source_workspace_id = ws.id })
      assert(default_run ~= nil, tostring(err1))
      wait_status(default_run.run_id, "completed")
      local default_argv = read_session_header(default_run.session_file).argv
      assert(has_arg(default_argv, "-ne"), "default spawn must pass -ne")
      assert(not has_arg(default_argv, "-e"), "default spawn must not pass -e")
      assert(
        not has_arg(default_argv, "--exclude-tools"),
        "default spawn must not pass --exclude-tools"
      )
      assert(not has_arg(default_argv, "--tools"), "default spawn must not pass --tools")
      assert(not has_arg(default_argv, "--no-tools"), "native subagent must keep tools enabled")

      local ext_run, err2 = subagents.spawn({
        goal = "explicit extensions check",
      }, {
        source_workspace_id = ws.id,
        extensions = { "/opt/ext/custom.ts", "builtin:mcp" },
      })
      assert(ext_run ~= nil, tostring(err2))
      wait_status(ext_run.run_id, "completed")
      local ext_argv = read_session_header(ext_run.session_file).argv
      assert(has_arg(ext_argv, "-ne"), "explicit extensions spawn must keep -ne")
      assert(
        vim.deep_equal(arg_values(ext_argv, "-e"), { "/opt/ext/custom.ts", "builtin:mcp" }),
        "explicit extensions must be passed via -e"
      )
      assert(
        vim.deep_equal(
          arg_values(ext_argv, "--exclude-tools"),
          { "subagent*,contact_supervisor,structured_output,bg_wait" }
        ),
        "explicit extensions must add defense-in-depth --exclude-tools"
      )

      local tools_run, err3 = subagents.spawn({
        goal = "readonly tools check",
        tools = { "read", "grep", "find", "ls" },
      }, { source_workspace_id = ws.id })
      assert(tools_run ~= nil, tostring(err3))
      wait_status(tools_run.run_id, "completed")
      local tools_argv = read_session_header(tools_run.session_file).argv
      assert(has_arg(tools_argv, "-ne"))
      assert(
        vim.deep_equal(arg_values(tools_argv, "--tools"), { "read,grep,find,ls" }),
        "task_package.tools must pass comma-separated --tools"
      )
    end)
  end
)

test(
  "native provider applies config-driven extensions, tools, and exclude_tools isolation",
  function()
    helpers.with_workspace("subagent-config-isolation", function(ctx)
      local ws = ctx.ws

      subagents.setup({
        extensions = { "/cfg/ext.ts" },
        tools = { "read", "grep" },
        exclude_tools = { "bash" },
      })

      local cfg_run, err1 = subagents.spawn({
        goal = "config isolation defaults",
      }, { source_workspace_id = ws.id })
      assert(cfg_run ~= nil, tostring(err1))
      wait_status(cfg_run.run_id, "completed")
      local cfg_argv = read_session_header(cfg_run.session_file).argv
      assert(has_arg(cfg_argv, "-ne"))
      assert(vim.deep_equal(arg_values(cfg_argv, "-e"), { "/cfg/ext.ts" }))
      assert(
        vim.deep_equal(
          arg_values(cfg_argv, "--exclude-tools"),
          { "subagent*,contact_supervisor,structured_output,bg_wait,bash" }
        ),
        "config exclude_tools must merge with extension defense-in-depth exclusions"
      )
      assert(
        vim.deep_equal(arg_values(cfg_argv, "--tools"), { "read,grep" }),
        "config tools must apply when task_package.tools is nil"
      )

      local override_run, err2 = subagents.spawn({
        goal = "task overrides tools and merges exclude_tools",
        tools = { "ls", "find" },
      }, {
        source_workspace_id = ws.id,
        exclude_tools = { "write", "bash" },
      })
      assert(override_run ~= nil, tostring(err2))
      wait_status(override_run.run_id, "completed")
      local override_argv = read_session_header(override_run.session_file).argv
      assert(
        vim.deep_equal(
          arg_values(override_argv, "--exclude-tools"),
          { "subagent*,contact_supervisor,structured_output,bg_wait,bash,write" }
        ),
        "caller exclude_tools must merge and deduplicate with config exclude_tools"
      )
      assert(
        vim.deep_equal(arg_values(override_argv, "--tools"), { "ls,find" }),
        "task_package.tools must override config tools"
      )

      subagents.setup({
        extensions = nil,
        tools = nil,
        exclude_tools = { "bash" },
      })
      local no_ext_run, err3 = subagents.spawn({
        goal = "exclude_tools without extensions",
      }, { source_workspace_id = ws.id })
      assert(no_ext_run ~= nil, tostring(err3))
      wait_status(no_ext_run.run_id, "completed")
      local no_ext_argv = read_session_header(no_ext_run.session_file).argv
      assert(not has_arg(no_ext_argv, "-e"))
      assert(
        vim.deep_equal(arg_values(no_ext_argv, "--exclude-tools"), { "bash" }),
        "config exclude_tools must apply even when no extensions are configured"
      )
      assert(not has_arg(no_ext_argv, "--tools"))
    end)
  end
)

test("native spawn captures get_session_stats baseline before prompt execution", function()
  helpers.with_workspace("subagent-baseline", function(ctx)
    local ws = ctx.ws

    local fresh_run, err1 = subagents.spawn({
      goal = "fresh baseline check",
    }, { source_workspace_id = ws.id })
    assert(fresh_run ~= nil, tostring(err1))
    wait_status(fresh_run.run_id, "completed")
    assert(
      vim.deep_equal(fresh_run.budget.baseline, {
        tokens_total = 0,
        cost = 0,
        assistant_messages = 0,
      }),
      "fresh run baseline must be zero before first turn executes"
    )

    local sessions_dir = ws.root .. "/.pide/sessions"
    vim.fn.mkdir(sessions_dir, "p")
    local seeded_file = sessions_dir .. "/seeded-baseline.jsonl"
    vim.fn.writefile({
      vim.json.encode({
        type = "session",
        id = "seeded-baseline",
        cwd = ws.root,
        timestamp = "2026-01-01T00:00:00Z",
      }),
      vim.json.encode({
        type = "message",
        id = "e1",
        parentId = vim.NIL,
        message = { role = "user", content = { { type = "text", text = "prior 1" } } },
      }),
      vim.json.encode({
        type = "message",
        id = "e2",
        parentId = "e1",
        message = {
          role = "assistant",
          content = { { type = "text", text = "reply 1" } },
          usage = {
            input = 100,
            output = 50,
            cacheRead = 0,
            cacheWrite = 0,
            cost = { total = 0.02 },
          },
        },
      }),
      vim.json.encode({
        type = "message",
        id = "e3",
        parentId = "e2",
        message = { role = "user", content = { { type = "text", text = "prior 2" } } },
      }),
      vim.json.encode({
        type = "message",
        id = "e4",
        parentId = "e3",
        message = {
          role = "assistant",
          content = { { type = "text", text = "reply 2" } },
          usage = {
            input = 100,
            output = 50,
            cacheRead = 0,
            cacheWrite = 0,
            cost = { total = 0.02 },
          },
        },
      }),
    }, seeded_file)

    local seeded_run, err2 = subagents.spawn({
      goal = "seeded follow-up turn",
    }, {
      source_workspace_id = ws.id,
      session_file = seeded_file,
    })
    assert(seeded_run ~= nil, tostring(err2))
    wait_status(seeded_run.run_id, "completed")
    assert(
      vim.deep_equal(seeded_run.budget.baseline, {
        tokens_total = 300,
        cost = 0.04,
        assistant_messages = 2,
      }),
      "pre-seeded run baseline must reflect history before new turn executes"
    )
    local updated_lines = vim.fn.readfile(seeded_file)
    assert(#updated_lines == 7, "new turn must execute after baseline capture")
  end)
end)

test("subagents steer redirects running turn and emits status and result events", function()
  helpers.with_workspace({
    prefix = "subagent-steer",
    reply_rules = {
      rules = {
        { contains = "slow initial", delay_ms = 250, reply = "initial reply" },
        { contains = "steer final", reply = "steered summary" },
      },
    },
  }, function(ctx)
    local ws = ctx.ws
    local seen_status = {}
    local seen_results = {}
    local unsub = subagents.on_event(function(ev)
      if ev.type == "run_status" then
        table.insert(seen_status, ev)
      elseif ev.type == "run_result" then
        table.insert(seen_results, ev)
      end
    end)

    local steer_run, err = subagents.spawn({
      goal = "slow initial task",
      dedupe_key = "steer-dedupe",
    }, { source_workspace_id = ws.id, parent_thread_id = "th-p" })
    assert(steer_run ~= nil, tostring(err))
    assert(subagents.status(steer_run.run_id) == "running")
    assert(#subagents.active_runs(steer_run.execution_workspace_id) == 1)

    local ok_steer, steer_err = subagents.steer(steer_run.run_id, "steer final")
    assert(ok_steer == true and steer_err == nil)

    wait_status(steer_run.run_id, "completed")
    unsub()

    assert(#subagents.active_runs(steer_run.execution_workspace_id) == 0)
    local res = subagents.result(steer_run.run_id)
    assert(res ~= nil and res.summary == "steered summary")

    assert(#seen_status >= 2, "on_event must emit running and completed run_status transitions")
    assert(#seen_results == 1, "on_event must emit run_result once on completion")
    assert(seen_results[1].run_id == steer_run.run_id)
    assert(seen_results[1].parent_thread_id == "th-p")
    assert(seen_results[1].status == "completed")
    assert(seen_results[1].summary == "steered summary")
    assert(seen_results[1].dedupe_key == "steer-dedupe")
  end)
end)

test("subagents interrupt aborts running turn into cancelled status", function()
  helpers.with_workspace("subagent-interrupt", function(ctx)
    local ws = ctx.ws
    local run, err = subagents.spawn({
      goal = "HOLD:interrupt-me",
    }, { source_workspace_id = ws.id })
    assert(run ~= nil, tostring(err))
    local ok_intr, intr_err = subagents.interrupt(run.run_id)
    assert(ok_intr == true and intr_err == nil)
    wait_status(run.run_id, "cancelled")
    assert(subagents.get(run.run_id).reason == "interrupted")
    assert(#subagents.active_runs(run.execution_workspace_id) == 0)
  end)
end)

test("subagents stop cancels active run immediately", function()
  helpers.with_workspace("subagent-stop", function(ctx)
    local ws = ctx.ws
    local run, err = subagents.spawn({
      goal = "HOLD:stop-me",
    }, { source_workspace_id = ws.id })
    assert(run ~= nil, tostring(err))
    assert(#subagents.active_runs(run.execution_workspace_id) == 1)

    local ok_stop, stop_err = subagents.stop(run.run_id)
    assert(ok_stop == true and stop_err == nil)
    assert(subagents.status(run.run_id) == "cancelled")
    assert(subagents.get(run.run_id).reason == "stopped")
    assert(#subagents.active_runs(run.execution_workspace_id) == 0)
  end)
end)

test("subagents stop rejects invalid status overrides and supports failed status", function()
  helpers.with_workspace("subagent-stop-status", function(ctx)
    local ws = ctx.ws
    local run = assert(subagents.spawn({
      goal = "HOLD:stop-status-check",
    }, { source_workspace_id = ws.id }))

    local bad_ok, bad_err = subagents.stop(run.run_id, { status = "completed" })
    assert(bad_ok == false and tostring(bad_err):find("invalid stop status", 1, true))
    assert(subagents.status(run.run_id) == "running")

    local ok_fail, fail_err =
      subagents.stop(run.run_id, { status = "failed", reason = "explicit_fail" })
    assert(ok_fail == true and fail_err == nil)
    assert(subagents.status(run.run_id) == "failed")
    assert(subagents.get(run.run_id).reason == "explicit_fail")
  end)
end)

test("native spawn rejects unsupported context_mode cleanly", function()
  helpers.with_workspace("subagent-context-mode-guard", function(ctx)
    local ws = ctx.ws

    local fork_run, fork_err = subagents.spawn({
      goal = "fork context check",
      context_mode = "fork",
      fork_entry_id = "e-1",
    }, { source_workspace_id = ws.id })
    assert(fork_run == nil and tostring(fork_err):find("unsupported context_mode", 1, true))

    local compact_run, compact_err = subagents.spawn({
      goal = "compact context check",
      context_mode = "compact",
    }, { source_workspace_id = ws.id })
    assert(compact_run == nil and tostring(compact_err):find("unsupported context_mode", 1, true))
    assert(#subagents.list(ws.id) == 0, "rejected spawns must not register runs")
  end)
end)

test("subagents stop_all cancels all active runs in workspace", function()
  helpers.with_workspace("subagent-stop-all", function(ctx)
    local ws = ctx.ws
    local hold_a = assert(subagents.spawn({
      goal = "HOLD:batch-a",
      workspace = { mode = "current" },
    }, { source_workspace_id = ws.id }))
    local hold_b = assert(subagents.spawn({
      goal = "HOLD:batch-b",
      workspace = { mode = "current" },
    }, { source_workspace_id = ws.id }))
    assert(#subagents.active_runs(ws.id) == 2)

    local stopped_count = subagents.stop_all({ ws_id = ws.id })
    assert(stopped_count == 2)
    assert(subagents.status(hold_a.run_id) == "cancelled")
    assert(subagents.status(hold_b.run_id) == "cancelled")
    assert(#subagents.active_runs(ws.id) == 0)
    assert(#subagents.list(ws.id) == 2)
  end)
end)

test("native provider finalizes stopReason aborted and aborted agent_end as cancelled", function()
  helpers.with_workspace("subagent-real-abort", function(ctx)
    local ws = ctx.ws

    local stop_reason_run, err1 = subagents.spawn({
      goal = "HOLD_ABORTED:real-pi-abort",
    }, { source_workspace_id = ws.id })
    assert(stop_reason_run ~= nil, tostring(err1))
    local ok_intr, intr_err = subagents.interrupt(stop_reason_run.run_id)
    assert(ok_intr == true and intr_err == nil)
    wait_status(stop_reason_run.run_id, "cancelled")
    assert(subagents.get(stop_reason_run.run_id).reason == "interrupted")

    local agent_end_run, err2 = subagents.spawn({
      goal = "ABORT_END:flag-only",
    }, { source_workspace_id = ws.id })
    assert(agent_end_run ~= nil, tostring(err2))
    wait_status(agent_end_run.run_id, "cancelled")
    assert(subagents.get(agent_end_run.run_id).reason == "interrupted")
  end)
end)

test("native provider finalizes RPC error event and model stopReason error as failed", function()
  helpers.with_workspace("subagent-real-errors", function(ctx)
    local ws = ctx.ws

    local rpc_err_run, err1 = subagents.spawn({
      goal = "RPC_ERROR:upstream_boom",
    }, { source_workspace_id = ws.id })
    assert(rpc_err_run ~= nil, tostring(err1))
    wait_status(rpc_err_run.run_id, "failed")
    assert(subagents.get(rpc_err_run.run_id).reason == "upstream_boom")

    local model_err_run, err2 = subagents.spawn({
      goal = "ERROR:rate_limited",
    }, { source_workspace_id = ws.id })
    assert(model_err_run ~= nil, tostring(err2))
    wait_status(model_err_run.run_id, "failed")
    assert(subagents.get(model_err_run.run_id).reason == "rate_limited")
  end)
end)

test(
  "unavailable pi-subagents provider falls back to pide with explicit warning and notice",
  function()
    helpers.with_workspace("subagent-provider-fallback", function(ctx)
      local ws = ctx.ws
      local warnings = {}
      vim.notify = function(msg, level)
        if level == vim.log.levels.WARN then
          table.insert(warnings, tostring(msg))
        end
      end

      subagents.setup({ provider = "pi-subagents" })
      local caps = subagents.capabilities()
      assert(caps.provider == "pi-subagents" and caps.available == false)
      assert(caps.fallback_provider == "pide")
      assert(
        type(caps.fallback_notice) == "string"
          and caps.fallback_notice:find("pi-subagents", 1, true)
      )

      local run, err = subagents.spawn({
        goal = "fallback check",
      }, { source_workspace_id = ws.id })
      assert(run ~= nil, tostring(err))
      assert(run.provider == "pide", "fallback run must bind native provider permanently")
      assert(run.requested_provider == "pi-subagents")
      assert(
        type(run.fallback_notice) == "string"
          and run.fallback_notice:find("pi-subagents", 1, true) ~= nil
          and run.fallback_notice:find("pide", 1, true) ~= nil,
        "fallback run must record explicit fallback_notice"
      )
      assert(
        #warnings >= 1 and warnings[1]:find("pi-subagents", 1, true) ~= nil,
        "provider fallback must emit an explicit warning notification"
      )

      wait_status(run.run_id, "completed")
      local summary = subagents.result(run.run_id).summary
      assert(summary:find("echo:Role: worker\nGoal: fallback check", 1, true))
      assert(not summary:find("Shared workspace warning:", 1, true))
    end)
  end
)

test("checkhealth warns on subagent provider fallback and reports ok when active", function()
  local function run_health()
    local reports = {}
    local orig = vim.health
    vim.health = {
      start = function(msg)
        table.insert(reports, { kind = "start", msg = tostring(msg) })
      end,
      ok = function(msg)
        table.insert(reports, { kind = "ok", msg = tostring(msg) })
      end,
      warn = function(msg)
        table.insert(reports, { kind = "warn", msg = tostring(msg) })
      end,
      error = function(msg)
        table.insert(reports, { kind = "error", msg = tostring(msg) })
      end,
    }
    local ok, err = pcall(health.check)
    vim.health = orig
    assert(ok, "health.check failed: " .. tostring(err))
    return reports
  end

  config.apply({})
  subagents.setup({ provider = "pide" })
  local ok_reports = run_health()
  local saw_ok = false
  local saw_subagent_warn = false
  for _, item in ipairs(ok_reports) do
    if item.kind == "ok" and item.msg:find("Subagent provider: pide", 1, true) then
      saw_ok = true
    elseif item.kind == "warn" and item.msg:find("subagent provider", 1, true) then
      saw_subagent_warn = true
    end
  end
  assert(saw_ok, "checkhealth must report ok when configured subagent provider is active")
  assert(not saw_subagent_warn, "checkhealth must not warn when native provider is active")

  subagents.setup({ provider = "pi-subagents" })
  local expected_notice = subagents.capabilities().fallback_notice
  local warn_reports = run_health()
  local saw_fallback_warn = false
  for _, item in ipairs(warn_reports) do
    if item.kind == "warn" and item.msg == expected_notice then
      saw_fallback_warn = true
    end
  end
  subagents.reset()
  assert(
    saw_fallback_warn,
    "checkhealth must emit fallback_notice warning when provider falls back"
  )
end)

test(
  "config provides subagents and background defaults, merges overrides, and validates",
  function()
    local defaults = config.apply({})
    assert(defaults.subagents.provider == "pide")
    assert(defaults.subagents.extensions == nil)
    assert(defaults.subagents.tools == nil)
    assert(defaults.subagents.exclude_tools == nil)
    assert(defaults.subagents.max_depth == 2)
    assert(defaults.subagents.max_concurrency == 4)
    assert(defaults.subagents.max_spawns_per_thread == 16)
    assert(defaults.subagents.max_turns == nil)
    assert(defaults.subagents.max_wall_ms == nil)
    assert(defaults.subagents.max_tokens == nil)
    assert(defaults.subagents.max_cost_usd == nil)
    assert(defaults.subagents.budget_summary_timeout_ms == 30000)
    assert(defaults.background.log_cap_bytes == 1048576)

    local custom = config.apply({
      subagents = {
        provider = "pi-subagents",
        extensions = { "/opt/ext.ts" },
        tools = { "read", "grep" },
        exclude_tools = { "bash" },
        max_depth = 3,
        max_turns = 12,
        max_wall_ms = 60000,
        max_tokens = 50000,
        max_cost_usd = 1.5,
        budget_summary_timeout_ms = 15000,
      },
      background = {
        log_cap_bytes = 262144,
      },
    })
    assert(custom.subagents.provider == "pi-subagents")
    assert(vim.deep_equal(custom.subagents.extensions, { "/opt/ext.ts" }))
    assert(vim.deep_equal(custom.subagents.tools, { "read", "grep" }))
    assert(vim.deep_equal(custom.subagents.exclude_tools, { "bash" }))
    assert(custom.subagents.max_depth == 3)
    assert(custom.subagents.max_concurrency == 4, "unspecified defaults must stay intact")
    assert(custom.subagents.max_spawns_per_thread == 16)
    assert(custom.subagents.max_turns == 12)
    assert(custom.subagents.max_wall_ms == 60000)
    assert(custom.subagents.max_tokens == 50000)
    assert(custom.subagents.max_cost_usd == 1.5)
    assert(custom.subagents.budget_summary_timeout_ms == 15000)
    assert(custom.background.log_cap_bytes == 262144)

    local invalid_cases = {
      { subagents = { provider = "unknown" } },
      { subagents = { extensions = "not-a-list" } },
      { subagents = { extensions = { "" } } },
      { subagents = { tools = { 42 } } },
      { subagents = { exclude_tools = { a = "b" } } },
      { subagents = { max_depth = 0 } },
      { subagents = { max_concurrency = 1.5 } },
      { subagents = { max_cost_usd = 0 } },
      { subagents = { max_turns = -1 } },
      { background = { log_cap_bytes = 0 } },
    }
    for _, bad in ipairs(invalid_cases) do
      local ok = pcall(config.apply, bad)
      assert(not ok, "invalid config must be rejected: " .. vim.inspect(bad))
    end

    local reset_cfg = config.apply({})
    assert(reset_cfg.subagents.provider == "pide" and reset_cfg.subagents.max_turns == nil)
    assert(reset_cfg.subagents.extensions == nil and reset_cfg.subagents.tools == nil)
    assert(reset_cfg.subagents.exclude_tools == nil)
    assert(reset_cfg.background.log_cap_bytes == 1048576)
  end
)

test("pide lifecycle registers and resets domains in D28 dependency order", function()
  pide.setup({
    subagents = { provider = "pi-subagents" },
    background = { log_cap_bytes = 524288 },
  })
  assert(subagents.capabilities().provider == "pi-subagents")

  local reset_order = {}
  local tracked = {
    "workspace",
    "background",
    "subagents",
    "thread",
    "ui",
    "comments",
    "review",
    "merge",
    "pr",
    "menus",
    "keys",
  }
  local originals = {}
  for _, name in ipairs(tracked) do
    local mod = require("pide." .. name)
    originals[name] = mod.reset
    mod.reset = function(...)
      table.insert(reset_order, name)
      return originals[name](...)
    end
  end

  local ok, err = pcall(pide.reset_all)
  for _, name in ipairs(tracked) do
    require("pide." .. name).reset = originals[name]
  end
  assert(ok, tostring(err))

  assert(
    table.concat(reset_order, ",")
      == "keys,menus,pr,merge,review,comments,ui,thread,subagents,background,workspace",
    "unexpected reset order: " .. table.concat(reset_order, ",")
  )
end)

test(
  "detect_pi_subagents Layer 1 matches extension commands by sourceInfo and known names",
  function()
    local by_source = subagents.detect_pi_subagents({
      check_static = false,
      commands = {
        commands = {
          {
            name = "custom-cmd",
            source = "extension",
            sourceInfo = { source = "npm:pi-subagents" },
          },
        },
      },
    })
    assert(by_source.enabled == true and has_item(by_source.sources, "commands"))
    assert(#by_source.details == 1 and by_source.details[1]:find("pi-subagents", 1, true))

    local by_path = subagents.detect_pi_subagents({
      check_static = false,
      commands = {
        {
          name = "dispatch",
          source = "extension",
          sourceInfo = { path = "/home/user/.pi/agent/npm/node_modules/pi-subagents/index.ts" },
        },
      },
    })
    assert(by_path.enabled == true and has_item(by_path.sources, "commands"))

    for _, cmd_name in ipairs({
      "subagents",
      "subagents-doctor",
      "subagents-stop",
      "subagents-fleet",
    }) do
      local by_name = subagents.detect_pi_subagents({
        check_static = false,
        commands = { { name = cmd_name, source = "extension" } },
      })
      assert(by_name.enabled == true and has_item(by_name.sources, "commands"))
    end

    local prompt_cmd = subagents.detect_pi_subagents({
      check_static = false,
      commands = { { name = "subagents", source = "prompt" } },
    })
    assert(prompt_cmd.enabled == false and #prompt_cmd.sources == 0)
  end
)

test(
  "detect_pi_subagents Layer 2 inspects user/workspace settings.json and pi list output",
  function()
    local dir = helpers.make_temp_dir("subagents-static")
    local ok, err = pcall(function()
      local user_home = dir .. "/home"
      local ws_root = dir .. "/ws"
      vim.fn.mkdir(user_home .. "/.pi/agent", "p")
      vim.fn.mkdir(ws_root .. "/.pi", "p")

      vim.fn.writefile({
        vim.json.encode({ packages = { "npm:pi-web-access", "npm:pi-subagents" } }),
      }, user_home .. "/.pi/agent/settings.json")

      local from_user = subagents.detect_pi_subagents({
        home = user_home,
        ws_root = ws_root,
        run_pi_list = false,
      })
      assert(from_user.enabled == true and has_item(from_user.sources, "settings"))

      vim.fn.writefile(
        { vim.json.encode({ packages = {} }) },
        user_home .. "/.pi/agent/settings.json"
      )
      vim.fn.writefile({
        vim.json.encode({
          extensions = {
            { source = "npm:pi-subagents", enabled = false },
            "./extensions/pi-subagents/index.ts",
          },
        }),
      }, ws_root .. "/.pi/settings.json")

      local from_ws = subagents.detect_pi_subagents({
        home = user_home,
        ws_root = ws_root,
        run_pi_list = false,
      })
      assert(from_ws.enabled == true and has_item(from_ws.sources, "settings"))
      assert(#from_ws.details == 1 and from_ws.details[1]:find("extensions", 1, true))

      local from_list = subagents.detect_pi_subagents({
        settings_paths = {},
        run_pi_list = function()
          return "User packages:\n  npm:pi-subagents\n    /tmp/node_modules/pi-subagents\n"
        end,
      })
      assert(from_list.enabled == true and has_item(from_list.sources, "pi_list"))
    end)
    helpers.finalize(ok, err, {
      function()
        helpers.rm_rf(dir)
      end,
    })
  end
)

-- D10 tool-naming avoidance constraint:
-- Any future agent-facing dispatch tools exposed by pide MUST avoid colliding with
-- `subagent*`, `contact_supervisor`, `structured_output`, and `bg_wait`, because
-- duplicate tool names collide with `pi-subagents` and cause Pi to refuse startup.
test(
  "detect_pi_subagents Layer 3 observes system toolsAdded entries and tool_execution_start",
  function()
    local expected_patterns = {
      "subagent*",
      "contact_supervisor",
      "structured_output",
      "bg_wait",
    }
    for _, pattern in ipairs(expected_patterns) do
      assert(has_item(subagents.RESERVED_EXTERNAL_TOOL_PATTERNS, pattern))
    end

    assert(subagents.is_external_delegation_tool("subagent") == true)
    assert(subagents.is_external_delegation_tool("subagent_supervisor") == true)
    assert(subagents.is_external_delegation_tool("read") == false)
    assert(subagents.is_external_delegation_tool("bg_wait") == false)
    assert(subagents.is_external_delegation_tool(nil) == false)

    for _, tool_name in ipairs({ "subagent", "subagent_supervisor", "bg_wait" }) do
      local from_entries = subagents.detect_pi_subagents({
        check_static = false,
        entries = {
          {
            type = "message",
            id = "e1",
            message = { role = "system", toolsAdded = { tool_name } },
          },
        },
      })
      assert(from_entries.enabled == true and has_item(from_entries.sources, "runtime_tools"))
    end

    local from_event = subagents.detect_pi_subagents({
      check_static = false,
      tool_events = {
        { type = "tool_execution_start", toolName = "subagent", args = { task = "scan" } },
      },
    })
    assert(from_event.enabled == true and has_item(from_event.sources, "runtime_event"))

    local from_single_event = subagents.detect_pi_subagents({
      check_static = false,
      tool_event = { type = "tool_execution_start", toolName = "subagent_supervisor" },
    })
    assert(
      from_single_event.enabled == true and has_item(from_single_event.sources, "runtime_event")
    )

    local from_names = subagents.detect_pi_subagents({
      check_static = false,
      tool_names = { "read", "subagent" },
    })
    assert(from_names.enabled == true and has_item(from_names.sources, "runtime_event"))

    local from_session_jsonl = subagents.detect_pi_subagents({
      check_static = false,
      session_files = { "/mock/session.jsonl" },
      read_file = function(path)
        if path == "/mock/session.jsonl" then
          return table.concat({
            vim.json.encode({ type = "session", id = "s1" }),
            vim.json.encode({
              type = "message",
              id = "e1",
              message = { role = "system", toolsAdded = { "bg_wait" } },
            }),
          }, "\n")
        end
        return nil
      end,
    })
    assert(
      from_session_jsonl.enabled == true and has_item(from_session_jsonl.sources, "runtime_tools")
    )

    -- D1 separation: detect_pi_subagents inspects only Pi-native schemas, not thread messages.
    local ignored_thread_schema = subagents.detect_pi_subagents({
      check_static = false,
      messages = {
        { role = "assistant", tool_calls = { { name = "subagent" } } },
        { role = "toolResult", tool_name = "subagent" },
      },
      tool_events = {
        { type = "tool_execution_start", tool_name = "subagent" },
      },
    })
    assert(ignored_thread_schema.enabled == false and #ignored_thread_schema.sources == 0)
  end
)

test("detect_pi_subagents returns disabled when no layer matches", function()
  local res = subagents.detect_pi_subagents({
    commands = {
      { name = "help", source = "prompt", sourceInfo = { source = "builtin" } },
      { name = "other", source = "extension", sourceInfo = { source = "npm:pi-web-access" } },
    },
    settings_paths = {},
    run_pi_list = false,
    entries = {
      {
        type = "message",
        id = "e1",
        message = { role = "system", toolsAdded = { "read", "bash" } },
      },
    },
    tool_events = {
      { type = "tool_execution_start", toolName = "read" },
    },
  })
  assert(res.enabled == false and #res.sources == 0 and #res.details == 0)
end)

test(
  "health check reports pi-subagents enabled and disabled status with coexistence note",
  function()
    local function run_health(detect_opts)
      local reports = {}
      local orig = vim.health
      vim.health = {
        start = function(msg)
          table.insert(reports, { kind = "start", msg = msg })
        end,
        ok = function(msg)
          table.insert(reports, { kind = "ok", msg = msg })
        end,
        info = function(msg)
          table.insert(reports, { kind = "info", msg = msg })
        end,
        warn = function(msg)
          table.insert(reports, { kind = "warn", msg = msg })
        end,
        error = function(msg)
          table.insert(reports, { kind = "error", msg = msg })
        end,
      }
      local ok, err = pcall(health.check, { detect_opts = detect_opts })
      vim.health = orig
      assert(ok, tostring(err))
      return reports
    end

    local on_reports = run_health({
      check_static = false,
      commands = {
        { name = "subagents", source = "extension", sourceInfo = { source = "npm:pi-subagents" } },
      },
    })
    local found_detected, found_coexist = false, false
    for _, item in ipairs(on_reports) do
      if
        item.kind == "ok"
        and item.msg:find("pi-subagents", 1, true)
        and item.msg:find("commands", 1, true)
      then
        found_detected = true
      elseif item.kind == "info" and item.msg:find("coexistence", 1, true) then
        found_coexist = true
      end
    end
    assert(found_detected and found_coexist)

    local off_reports = run_health({
      settings_paths = {},
      run_pi_list = false,
    })
    local found_absent = false
    for _, item in ipairs(off_reports) do
      if
        item.kind == "info"
        and item.msg:find("pi-subagents", 1, true)
        and item.msg:find("not detected", 1, true)
      then
        found_absent = true
      end
    end
    assert(found_absent)
  end
)

test("subagents spawn rejects invalid budget options", function()
  helpers.with_workspace("subagent-budget-invalid", function(ctx)
    local ws = ctx.ws
    local bad_turns, err_turns = subagents.spawn(
      { goal = "invalid max_turns" },
      { source_workspace_id = ws.id, budget = { max_turns = 0 } }
    )
    assert(bad_turns == nil and type(err_turns) == "string")

    local bad_table, err_table = subagents.spawn(
      { goal = "invalid budget type" },
      { source_workspace_id = ws.id, budget = "not-a-table" }
    )
    assert(bad_table == nil and type(err_table) == "string")
  end)
end)

test(
  "delta budget metering subtracts pre-existing baseline without falsely triggering limits",
  function()
    helpers.with_workspace({
      prefix = "subagent-budget-delta",
      reply_rules = {
        rules = {
          {
            contains = "within delta",
            reply = "completed under budget",
            tokens = 100,
            cost = 0.01,
          },
        },
      },
    }, function(ctx)
      local ws = ctx.ws
      local seeded = write_seeded_session(ws, "budget-delta", {
        { tokens = 150, cost = 0.02 },
        { tokens = 150, cost = 0.02 },
      })

      subagents.setup({ max_turns = 10, max_tokens = 9999, max_wall_ms = 60000 })

      local statuses = {}
      local unsub = subagents.on_event(function(ev)
        if ev.type == "run_status" then
          table.insert(statuses, ev)
        end
      end)

      local run, err = subagents.spawn({
        goal = "within delta",
      }, {
        source_workspace_id = ws.id,
        session_file = seeded,
        budget = {
          max_turns = 2,
          max_tokens = 200,
          max_cost_usd = 0.03,
          max_wall_ms = false,
        },
      })
      assert(run ~= nil, tostring(err))
      wait_status(run.run_id, "completed")
      unsub()

      assert(vim.deep_equal(run.budget.baseline, {
        tokens_total = 300,
        cost = 0.04,
        assistant_messages = 2,
      }))
      assert(run.budget.max_turns == 2 and run.budget.max_tokens == 200)
      assert(run.budget.max_cost_usd == 0.03 and run.budget.max_wall_ms == nil)
      assert(run.budget.summary_timeout_ms == 30000)
      assert(run.partial == nil)
      assert(vim.deep_equal(status_names(statuses), { "running", "completed" }))
      assert(subagents.result(run.run_id).summary == "completed under budget")
    end)
  end
)

test("max_turns threshold transitions through budget_summarizing to budget_exhausted", function()
  helpers.with_workspace({
    prefix = "subagent-budget-turns",
    reply_rules = {
      rules = {
        {
          contains = "multi-turn task",
          turns = {
            { reply = "turn 1", delay_ms = 20 },
            { reply = "turn 2", delay_ms = 20 },
            { reply = "turn 3", delay_ms = 350 },
            { reply = "turn 4", delay_ms = 350 },
          },
        },
        { contains = "[pide budget limit reached]", reply = "turns partial summary" },
      },
    },
  }, function(ctx)
    local ws = ctx.ws
    local statuses = {}
    local results = {}
    local unsub = subagents.on_event(function(ev)
      if ev.type == "run_status" then
        table.insert(statuses, ev)
      elseif ev.type == "run_result" then
        table.insert(results, ev)
      end
    end)

    local run, err = subagents.spawn({
      goal = "multi-turn task",
    }, {
      source_workspace_id = ws.id,
      budget = { max_turns = 2, summary_timeout_ms = 3000 },
    })
    assert(run ~= nil, tostring(err))
    wait_status(run.run_id, "budget_exhausted")
    unsub()

    assert(vim.deep_equal(status_names(statuses), {
      "running",
      "budget_summarizing",
      "budget_exhausted",
    }))
    assert(statuses[2].reason == "max_turns")
    assert(statuses[3].reason == "max_turns")
    assert(run.partial == true and run.reason == "max_turns")
    assert(#results == 1 and results[1].status == "budget_exhausted" and results[1].partial == true)
    local res = subagents.result(run.run_id)
    assert(res ~= nil and res.partial == true and res.summary == "turns partial summary")
    assert(#subagents.active_runs(run.execution_workspace_id) == 0)
  end)
end)

test("single-turn run matching max_turns completes naturally without summarizing", function()
  helpers.with_workspace({
    prefix = "subagent-budget-exact-turns",
    reply_rules = {
      rules = {
        { contains = "single turn task", reply = "single turn done" },
        { contains = "[pide budget limit reached]", reply = "unexpected summary" },
      },
    },
  }, function(ctx)
    local ws = ctx.ws
    local statuses = {}
    local unsub = subagents.on_event(function(ev)
      if ev.type == "run_status" then
        table.insert(statuses, ev)
      end
    end)

    local run, err = subagents.spawn({
      goal = "single turn task",
    }, {
      source_workspace_id = ws.id,
      budget = { max_turns = 1, summary_timeout_ms = 3000 },
    })
    assert(run ~= nil, tostring(err))
    wait_status(run.run_id, "completed")
    unsub()

    assert(vim.deep_equal(status_names(statuses), { "running", "completed" }))
    assert(run.partial == nil and run.reason == nil)
    local res = subagents.result(run.run_id)
    assert(res ~= nil and res.partial == nil and res.summary == "single turn done")
    assert(#subagents.active_runs(run.execution_workspace_id) == 0)
  end)
end)

test("external steer is rejected while run is in budget_summarizing", function()
  helpers.with_workspace({
    prefix = "subagent-budget-steer-reject",
    reply_rules = {
      rules = {
        { contains = "slow steer reject task", delay_ms = 250, reply = "initial reply" },
        { contains = "[pide budget limit reached]", reply = "summary after reject" },
      },
    },
  }, function(ctx)
    local ws = ctx.ws
    local steer_ok = nil
    local steer_err = nil
    local unsub = subagents.on_event(function(ev)
      if ev.type == "run_status" and ev.status == "budget_summarizing" then
        steer_ok, steer_err = subagents.steer(ev.run_id, "external steer blocked")
      end
    end)

    local run, err = subagents.spawn({
      goal = "slow steer reject task",
    }, {
      source_workspace_id = ws.id,
      budget = { max_wall_ms = 50, summary_timeout_ms = 3000 },
    })
    assert(run ~= nil, tostring(err))
    wait_status(run.run_id, "budget_exhausted")
    unsub()

    assert(steer_ok == false and type(steer_err) == "string")
    assert(run.partial == true and run.reason == "max_wall_ms")
    assert(subagents.result(run.run_id).summary == "summary after reject")
  end)
end)

test("max_wall_ms threshold transitions through budget_summarizing to budget_exhausted", function()
  helpers.with_workspace({
    prefix = "subagent-budget-wall",
    reply_rules = {
      rules = {
        { contains = "slow wall task", delay_ms = 300, reply = "initial slow reply" },
        { contains = "[pide budget limit reached]", reply = "wall partial summary" },
      },
    },
  }, function(ctx)
    local ws = ctx.ws
    local statuses = {}
    local unsub = subagents.on_event(function(ev)
      if ev.type == "run_status" then
        table.insert(statuses, ev)
      end
    end)

    local run, err = subagents.spawn({
      goal = "slow wall task",
    }, {
      source_workspace_id = ws.id,
      budget = { max_wall_ms = 70, summary_timeout_ms = 3000 },
    })
    assert(run ~= nil, tostring(err))
    wait_status(run.run_id, "budget_exhausted")
    unsub()

    assert(vim.deep_equal(status_names(statuses), {
      "running",
      "budget_summarizing",
      "budget_exhausted",
    }))
    assert(run.partial == true and run.reason == "max_wall_ms")
    assert(subagents.result(run.run_id).summary == "wall partial summary")
  end)
end)

test(
  "max_tokens threshold triggers budget_summarizing on delta tokens and exhausts cleanly",
  function()
    helpers.with_workspace({
      prefix = "subagent-budget-tokens",
      reply_rules = {
        rules = {
          {
            contains = "token heavy task",
            turns = {
              { reply = "step 1", tokens = 100, delay_ms = 20 },
              { reply = "step 2", tokens = 200, delay_ms = 20 },
              { reply = "step 3", tokens = 100, delay_ms = 350 },
            },
          },
          { contains = "[pide budget limit reached]", reply = "tokens partial summary" },
        },
      },
    }, function(ctx)
      local ws = ctx.ws
      local seeded = write_seeded_session(ws, "budget-tokens", {
        { tokens = 500, cost = 0.01 },
      })
      local statuses = {}
      local unsub = subagents.on_event(function(ev)
        if ev.type == "run_status" then
          table.insert(statuses, ev)
        end
      end)

      local run, err = subagents.spawn({
        goal = "token heavy task",
      }, {
        source_workspace_id = ws.id,
        session_file = seeded,
        budget = { max_tokens = 250, summary_timeout_ms = 3000 },
      })
      assert(run ~= nil, tostring(err))
      wait_status(run.run_id, "budget_exhausted")
      unsub()

      assert(vim.deep_equal(status_names(statuses), {
        "running",
        "budget_summarizing",
        "budget_exhausted",
      }))
      assert(run.partial == true and run.reason == "max_tokens")
      assert(subagents.result(run.run_id).summary == "tokens partial summary")
    end)
  end
)

test(
  "max_cost_usd threshold triggers budget_summarizing on delta cost and exhausts cleanly",
  function()
    helpers.with_workspace({
      prefix = "subagent-budget-cost",
      reply_rules = {
        rules = {
          {
            contains = "cost heavy task",
            turns = {
              { reply = "step 1", tokens = 50, cost = 0.01, delay_ms = 20 },
              { reply = "step 2", tokens = 50, cost = 0.01, delay_ms = 20 },
              { reply = "step 3", tokens = 50, cost = 0.01, delay_ms = 350 },
            },
          },
          { contains = "[pide budget limit reached]", reply = "cost partial summary" },
        },
      },
    }, function(ctx)
      local ws = ctx.ws
      local seeded = write_seeded_session(ws, "budget-cost", {
        { tokens = 200, cost = 0.04 },
      })
      local statuses = {}
      local unsub = subagents.on_event(function(ev)
        if ev.type == "run_status" then
          table.insert(statuses, ev)
        end
      end)

      local run, err = subagents.spawn({
        goal = "cost heavy task",
      }, {
        source_workspace_id = ws.id,
        session_file = seeded,
        budget = { max_cost_usd = 0.02, summary_timeout_ms = 3000 },
      })
      assert(run ~= nil, tostring(err))
      wait_status(run.run_id, "budget_exhausted")
      unsub()

      assert(vim.deep_equal(status_names(statuses), {
        "running",
        "budget_summarizing",
        "budget_exhausted",
      }))
      assert(run.partial == true and run.reason == "max_cost_usd")
      assert(subagents.result(run.run_id).summary == "cost partial summary")
    end)
  end
)

test("budget summary timeout aborts run with summarize_timeout reason", function()
  helpers.with_workspace({
    prefix = "subagent-budget-timeout",
    reply_rules = {
      rules = {
        { contains = "timeout task", delay_ms = 200, reply = "initial step" },
        { contains = "[pide budget limit reached]", delay_ms = 3000, reply = "too late" },
      },
    },
  }, function(ctx)
    local ws = ctx.ws
    local statuses = {}
    local unsub = subagents.on_event(function(ev)
      if ev.type == "run_status" then
        table.insert(statuses, ev)
      end
    end)

    local run, err = subagents.spawn({
      goal = "timeout task",
    }, {
      source_workspace_id = ws.id,
      budget = { max_wall_ms = 50, summary_timeout_ms = 250 },
    })
    assert(run ~= nil, tostring(err))
    wait_status(run.run_id, "budget_exhausted")
    unsub()

    assert(vim.deep_equal(status_names(statuses), {
      "running",
      "budget_summarizing",
      "budget_exhausted",
    }))
    assert(run.partial == true and run.reason == "summarize_timeout")
    assert(#subagents.active_runs(run.execution_workspace_id) == 0)
  end)
end)

test(
  "tool call during budget_summarizing aborts immediately with summarize_tool_call reason",
  function()
    helpers.with_workspace({
      prefix = "subagent-budget-tool-call",
      reply_rules = {
        rules = {
          {
            contains = "tool during summary",
            turns = {
              { reply = "step 1", delay_ms = 20 },
              { reply = "step 2", delay_ms = 350 },
            },
          },
          {
            contains = "[pide budget limit reached]",
            tool_call = { name = "write", path = "forbidden.txt", delay_ms = 500 },
            reply = "should not finish",
          },
        },
      },
    }, function(ctx)
      local ws = ctx.ws
      local statuses = {}
      local unsub = subagents.on_event(function(ev)
        if ev.type == "run_status" then
          table.insert(statuses, ev)
        end
      end)

      local run, err = subagents.spawn({
        goal = "tool during summary",
      }, {
        source_workspace_id = ws.id,
        budget = { max_turns = 1, summary_timeout_ms = 3000 },
      })
      assert(run ~= nil, tostring(err))
      wait_status(run.run_id, "budget_exhausted")
      unsub()

      assert(vim.deep_equal(status_names(statuses), {
        "running",
        "budget_summarizing",
        "budget_exhausted",
      }))
      assert(run.partial == true and run.reason == "summarize_tool_call")
      assert(#subagents.active_runs(run.execution_workspace_id) == 0)
    end)
  end
)

test("pre-steer tool call before summary steer completes summary cleanly", function()
  helpers.with_workspace({
    prefix = "subagent-budget-pre-steer-tool",
    reply_rules = {
      rules = {
        {
          contains = "pre-steer tool task",
          delay_ms = 200,
          tool_call = { name = "read", path = "pre_steer.lua", delay_ms = 20 },
          reply = "original turn done",
        },
        {
          contains = "[pide budget limit reached]",
          reply = "clean pre-steer summary",
        },
      },
    },
  }, function(ctx)
    local ws = ctx.ws
    local statuses = {}
    local unsub = subagents.on_event(function(ev)
      if ev.type == "run_status" then
        table.insert(statuses, ev)
      end
    end)

    local run, err = subagents.spawn({
      goal = "pre-steer tool task",
    }, {
      source_workspace_id = ws.id,
      budget = { max_wall_ms = 40, summary_timeout_ms = 3000 },
    })
    assert(run ~= nil, tostring(err))
    wait_status(run.run_id, "budget_exhausted")
    unsub()

    assert(vim.deep_equal(status_names(statuses), {
      "running",
      "budget_summarizing",
      "budget_exhausted",
    }))
    assert(run.partial == true and run.reason == "max_wall_ms")
    local res = subagents.result(run.run_id)
    assert(res ~= nil and res.partial == true and res.summary == "clean pre-steer summary")
    assert(vim.tbl_contains(res.evidence, "pre_steer.lua"))
    assert(#subagents.active_runs(run.execution_workspace_id) == 0)
  end)
end)

test("failed budget steer aborts with summarize_steer_unconsumed reason", function()
  helpers.with_workspace({
    prefix = "subagent-budget-steer-fail",
    reply_rules = {
      fail_steer = true,
      rules = {
        { contains = "fail steer task", delay_ms = 300, reply = "never completes" },
      },
    },
  }, function(ctx)
    local ws = ctx.ws
    local statuses = {}
    local unsub = subagents.on_event(function(ev)
      if ev.type == "run_status" then
        table.insert(statuses, ev)
      end
    end)

    local run, err = subagents.spawn({
      goal = "fail steer task",
    }, {
      source_workspace_id = ws.id,
      budget = { max_wall_ms = 40, summary_timeout_ms = 3000 },
    })
    assert(run ~= nil, tostring(err))
    wait_status(run.run_id, "budget_exhausted")
    unsub()

    assert(vim.deep_equal(status_names(statuses), {
      "running",
      "budget_summarizing",
      "budget_exhausted",
    }))
    assert(run.partial == true and run.reason == "summarize_steer_unconsumed")
    assert(#subagents.active_runs(run.execution_workspace_id) == 0)
  end)
end)

test("unconsumed budget steer aborts with summarize_steer_unconsumed reason", function()
  helpers.with_workspace({
    prefix = "subagent-budget-steer-unconsumed",
    reply_rules = {
      ignore_steer = true,
      rules = {
        { contains = "ignore steer task", delay_ms = 250, reply = "done without steer" },
      },
    },
  }, function(ctx)
    local ws = ctx.ws
    local statuses = {}
    local unsub = subagents.on_event(function(ev)
      if ev.type == "run_status" then
        table.insert(statuses, ev)
      end
    end)

    local run, err = subagents.spawn({
      goal = "ignore steer task",
    }, {
      source_workspace_id = ws.id,
      budget = { max_wall_ms = 40, summary_timeout_ms = 3000 },
    })
    assert(run ~= nil, tostring(err))
    wait_status(run.run_id, "budget_exhausted")
    unsub()

    assert(vim.deep_equal(status_names(statuses), {
      "running",
      "budget_summarizing",
      "budget_exhausted",
    }))
    assert(run.partial == true and run.reason == "summarize_steer_unconsumed")
    assert(#subagents.active_runs(run.execution_workspace_id) == 0)
  end)
end)

test(
  "default worktree mode creates a Managed worktree from HEAD and records distinct workspace ids",
  function()
    helpers.with_workspace("subagent-worktree-default", function(ctx)
      local ws = ctx.ws
      local head_sha = helpers.git(ws.root, "rev-parse", "HEAD")

      local run, err = subagents.spawn({
        goal = "EDIT:isolated.txt:worktree edit",
      }, { source_workspace_id = ws.id })
      assert(run ~= nil, tostring(err))
      assert(run.source_workspace_id == ws.id)
      assert(run.execution_workspace_id ~= ws.id)
      assert(run.workspace_resolution.requested_mode == "worktree")
      assert(run.workspace_resolution.effective_mode == "worktree")
      assert(run.workspace_resolution.decision == "use_worktree")
      assert(run.workspace_resolution.created_worktree == true)
      assert(run.workspace_resolution.shared_file_warning == false)
      assert(run.workspace_resolution.base_ref == head_sha)

      local exec_ws = workspace.get(run.execution_workspace_id)
      assert(exec_ws ~= nil and exec_ws.kind == "managed")
      assert(exec_ws.project_id == ws.project_id)
      assert(exec_ws.base_ref == head_sha)
      assert(not util.path_eq(exec_ws.root, ws.root))

      wait_status(run.run_id, "completed")
      assert(vim.fn.filereadable(exec_ws.root .. "/isolated.txt") == 1)
      assert(vim.fn.filereadable(ws.root .. "/isolated.txt") == 0)
      assert(#subagents.list(ws.id) == 1 and #subagents.list(exec_ws.id) == 1)
    end)
  end
)

test(
  "spawn_fanout creates one distinct Managed worktree per run sharing source workspace",
  function()
    helpers.with_workspace("subagent-fanout-worktrees", function(ctx)
      local ws = ctx.ws
      local runs, err = subagents.spawn_fanout({
        { goal = "EDIT:fan1.txt:first", workspace = { mode = "worktree" } },
        { goal = "EDIT:fan2.txt:second" },
      }, {
        source_workspace_id = ws.id,
        parent_thread_id = "th-fanout",
      })
      assert(runs ~= nil and err == nil, vim.inspect(err))
      assert(#runs == 2)
      assert(runs[1].source_workspace_id == ws.id and runs[2].source_workspace_id == ws.id)
      assert(runs[1].execution_workspace_id ~= ws.id and runs[2].execution_workspace_id ~= ws.id)
      assert(runs[1].execution_workspace_id ~= runs[2].execution_workspace_id)

      local wt1 = workspace.get(runs[1].execution_workspace_id)
      local wt2 = workspace.get(runs[2].execution_workspace_id)
      assert(wt1 ~= nil and wt2 ~= nil)
      assert(wt1.kind == "managed" and wt2.kind == "managed")
      assert(not util.path_eq(wt1.root, wt2.root))
      assert(wt1.branch ~= wt2.branch)

      wait_status(runs[1].run_id, "completed")
      wait_status(runs[2].run_id, "completed")
      assert(vim.fn.filereadable(wt1.root .. "/fan1.txt") == 1)
      assert(vim.fn.filereadable(wt2.root .. "/fan1.txt") == 0)
      assert(vim.fn.filereadable(wt2.root .. "/fan2.txt") == 1)
      assert(vim.fn.filereadable(wt1.root .. "/fan2.txt") == 0)
      assert(vim.fn.filereadable(ws.root .. "/fan1.txt") == 0)
      assert(vim.fn.filereadable(ws.root .. "/fan2.txt") == 0)
    end)
  end
)

test(
  "explicit current workspace mode runs in source workspace and injects shared-file constraint",
  function()
    helpers.with_workspace("subagent-current-workspace", function(ctx)
      local ws = ctx.ws
      local ws_count_before = #workspace.list()

      local run, err = subagents.spawn({
        goal = "inspect app.lua",
        instructions = "Keep changes minimal",
        workspace = { mode = "current" },
      }, { source_workspace_id = ws.id })
      assert(run ~= nil, tostring(err))
      assert(run.source_workspace_id == ws.id and run.execution_workspace_id == ws.id)
      assert(#workspace.list() == ws_count_before)
      assert(run.workspace_resolution.requested_mode == "current")
      assert(run.workspace_resolution.effective_mode == "current")
      assert(run.workspace_resolution.decision == "use_current")
      assert(run.workspace_resolution.created_worktree == false)
      assert(run.workspace_resolution.downgraded == false)
      assert(run.workspace_resolution.shared_file_warning == true)

      wait_status(run.run_id, "completed")
      local prompt = read_first_user_prompt(run.session_file)
      assert(type(prompt) == "string")
      local warn_pos = prompt:find("Shared workspace warning:", 1, true)
      local rule_pos = prompt:find("Do not touch files not mentioned in this task.", 1, true)
      local orig_pos = prompt:find("Keep changes minimal", 1, true)
      assert(warn_pos ~= nil and rule_pos ~= nil and orig_pos ~= nil)
      assert(warn_pos < orig_pos and rule_pos < orig_pos)
    end)
  end
)

test(
  "fail-closed isolation downgrade falls back to current workspace with reason and constraint",
  function()
    helpers.with_workspace("subagent-fail-closed-downgrade", function(ctx)
      local ws = ctx.ws
      local warnings = {}
      vim.notify = function(msg, level)
        if level == vim.log.levels.WARN then
          table.insert(warnings, tostring(msg))
        end
      end

      local ws_count_before = #workspace.list()
      local policy_run, err1 = subagents.spawn({
        goal = "apply fix to app.lua",
        workspace = { mode = "worktree" },
      }, {
        source_workspace_id = ws.id,
        isolation_policy = {
          decision = "disable_isolation",
          reason_code = "uncommitted_changes",
          reason = "Worktree isolation disabled: app.lua has uncommitted edits",
          blockers = { { file = "app.lua", code = "uncommitted_changes" } },
        },
      })
      assert(policy_run ~= nil, tostring(err1))
      assert(policy_run.source_workspace_id == ws.id and policy_run.execution_workspace_id == ws.id)
      assert(#workspace.list() == ws_count_before)
      assert(policy_run.workspace_resolution.requested_mode == "worktree")
      assert(policy_run.workspace_resolution.effective_mode == "current")
      assert(policy_run.workspace_resolution.decision == "disable_isolation")
      assert(policy_run.workspace_resolution.created_worktree == false)
      assert(policy_run.workspace_resolution.downgraded == true)
      assert(policy_run.workspace_resolution.shared_file_warning == true)
      assert(policy_run.workspace_resolution.reason_code == "uncommitted_changes")
      assert(policy_run.workspace_resolution.reason:find("uncommitted edits", 1, true) ~= nil)

      wait_status(policy_run.run_id, "completed")
      local policy_prompt = read_first_user_prompt(policy_run.session_file)
      assert(policy_prompt:find("Shared workspace warning:", 1, true) ~= nil)
      assert(policy_prompt:find("uncommitted edits", 1, true) ~= nil)
      assert(policy_prompt:find("Do not touch files not mentioned in this task.", 1, true) ~= nil)

      local files_run, err2 = subagents.spawn({
        goal = "fix helper.lua",
      }, {
        source_workspace_id = ws.id,
        dirty_files = { "app.lua" },
        uncommitted_files = { "helper.lua" },
      })
      assert(files_run ~= nil, tostring(err2))
      assert(files_run.source_workspace_id == ws.id and files_run.execution_workspace_id == ws.id)
      assert(#workspace.list() == ws_count_before)
      assert(files_run.workspace_resolution.decision == "disable_isolation")
      assert(files_run.workspace_resolution.effective_mode == "current")
      assert(files_run.workspace_resolution.downgraded == true)
      assert(files_run.workspace_resolution.shared_file_warning == true)
      assert(files_run.workspace_resolution.reason_code == "unsaved_dirty_buffer")
      assert(#files_run.workspace_resolution.blockers == 2)
      assert(#warnings >= 2)

      wait_status(files_run.run_id, "completed")
      local files_prompt = read_first_user_prompt(files_run.session_file)
      assert(files_prompt:find("Shared workspace warning:", 1, true) ~= nil)
      assert(files_prompt:find("unsaved buffer edits", 1, true) ~= nil)
      assert(files_prompt:find("Do not touch files not mentioned in this task.", 1, true) ~= nil)
    end)
  end
)

test(
  "live source inspection downgrades worktree mode for dirty, untracked, and uncommitted states",
  function()
    helpers.with_workspace("subagent-live-inspection", function(ctx)
      local ws = ctx.ws
      local warnings = {}
      vim.notify = function(msg, level)
        if level == vim.log.levels.WARN then
          table.insert(warnings, tostring(msg))
        end
      end

      vim.fn.mkdir(ws.root .. "/.pide/plans", "p")
      vim.fn.mkdir(ws.root .. "/.pide/artifacts", "p")
      vim.fn.writefile({ "# Plan", "- step 1" }, ws.root .. "/.pide/plans/feature.md")
      vim.fn.writefile({ "artifact-body" }, ws.root .. "/.pide/artifacts/report.md")
      vim.fn.writefile({ "runtime-note" }, ws.root .. "/.pide/sessions/runtime.tmp")

      local clean_run, clean_err = subagents.spawn({
        goal = "clean with unreferenced .pide files",
      }, { source_workspace_id = ws.id })
      assert(clean_run ~= nil, tostring(clean_err))
      assert(clean_run.execution_workspace_id ~= ws.id)
      assert(clean_run.workspace_resolution.decision == "use_worktree")
      wait_status(clean_run.run_id, "completed")

      local ws_count_before = #workspace.list()
      local plan_run, plan_err = subagents.spawn({
        goal = "implement plan",
        attachments = { { kind = "plan", path = ".pide/plans/feature.md" } },
      }, { source_workspace_id = ws.id })
      assert(plan_run ~= nil, tostring(plan_err))
      assert(plan_run.execution_workspace_id == ws.id)
      assert(#workspace.list() == ws_count_before)
      assert(plan_run.workspace_resolution.decision == "disable_isolation")
      assert(plan_run.workspace_resolution.reason_code == "untracked_file")
      assert(plan_run.workspace_resolution.shared_file_warning == true)
      assert(plan_run.workspace_resolution.blockers[1].file == ".pide/plans/feature.md")
      wait_status(plan_run.run_id, "completed")
      local plan_prompt = read_first_user_prompt(plan_run.session_file)
      assert(plan_prompt:find("Shared workspace warning:", 1, true) ~= nil)
      assert(plan_prompt:find("Do not touch files not mentioned in this task.", 1, true) ~= nil)

      local artifact_run, artifact_err = subagents.spawn({
        goal = "inspect artifact",
        attachments = { { kind = "artifact", path = ".pide/artifacts/report.md" } },
      }, { source_workspace_id = ws.id })
      assert(artifact_run ~= nil, tostring(artifact_err))
      assert(artifact_run.execution_workspace_id == ws.id)
      assert(#workspace.list() == ws_count_before)
      assert(artifact_run.workspace_resolution.decision == "disable_isolation")
      assert(artifact_run.workspace_resolution.reason_code == "untracked_file")
      assert(artifact_run.workspace_resolution.shared_file_warning == true)
      assert(artifact_run.workspace_resolution.blockers[1].file == ".pide/artifacts/report.md")
      wait_status(artifact_run.run_id, "completed")
      local artifact_prompt = read_first_user_prompt(artifact_run.session_file)
      assert(artifact_prompt:find("Shared workspace warning:", 1, true) ~= nil)
      assert(artifact_prompt:find("Do not touch files not mentioned in this task.", 1, true) ~= nil)

      local orig_app = vim.fn.readfile(ws.root .. "/app.lua")
      vim.fn.writefile({ "local a = 99", "return a" }, ws.root .. "/app.lua")
      local uncomm_run, uncomm_err = subagents.spawn({
        goal = "edit app.lua",
      }, { source_workspace_id = ws.id })
      assert(uncomm_run ~= nil, tostring(uncomm_err))
      assert(uncomm_run.execution_workspace_id == ws.id)
      assert(#workspace.list() == ws_count_before)
      assert(uncomm_run.workspace_resolution.decision == "disable_isolation")
      assert(uncomm_run.workspace_resolution.effective_mode == "current")
      assert(uncomm_run.workspace_resolution.downgraded == true)
      assert(uncomm_run.workspace_resolution.shared_file_warning == true)
      assert(uncomm_run.workspace_resolution.reason_code == "uncommitted_changes")
      assert(uncomm_run.workspace_resolution.blockers[1].file == "app.lua")
      wait_status(uncomm_run.run_id, "completed")
      local uncomm_prompt = read_first_user_prompt(uncomm_run.session_file)
      assert(uncomm_prompt:find("Shared workspace warning:", 1, true) ~= nil)
      assert(uncomm_prompt:find("uncommitted changes", 1, true) ~= nil)
      assert(uncomm_prompt:find("Do not touch files not mentioned in this task.", 1, true) ~= nil)
      vim.fn.writefile(orig_app, ws.root .. "/app.lua")

      vim.fn.mkdir(ws.root .. "/notes", "p")
      vim.fn.writefile({ "scratch" }, ws.root .. "/notes/untracked.lua")
      local untracked_run, untracked_err = subagents.spawn({
        goal = "read untracked note",
      }, { source_workspace_id = ws.id })
      assert(untracked_run ~= nil, tostring(untracked_err))
      assert(untracked_run.execution_workspace_id == ws.id)
      assert(#workspace.list() == ws_count_before)
      assert(untracked_run.workspace_resolution.decision == "disable_isolation")
      assert(untracked_run.workspace_resolution.reason_code == "untracked_file")
      assert(untracked_run.workspace_resolution.shared_file_warning == true)
      assert(untracked_run.workspace_resolution.blockers[1].file == "notes/untracked.lua")
      wait_status(untracked_run.run_id, "completed")
      local untracked_prompt = read_first_user_prompt(untracked_run.session_file)
      assert(untracked_prompt:find("Shared workspace warning:", 1, true) ~= nil)
      assert(untracked_prompt:find("untracked", 1, true) ~= nil)
      vim.fn.delete(ws.root .. "/notes", "rf")

      local buf = vim.fn.bufadd(ws.root .. "/app.lua")
      vim.fn.bufload(buf)
      vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "local a = 42 -- unsaved" })
      assert(vim.bo[buf].modified == true)

      local dirty_ok, dirty_err = pcall(function()
        local dirty_run, err = subagents.spawn({
          goal = "check unsaved buffer",
        }, { source_workspace_id = ws.id })
        assert(dirty_run ~= nil, tostring(err))
        assert(dirty_run.execution_workspace_id == ws.id)
        assert(#workspace.list() == ws_count_before)
        assert(dirty_run.workspace_resolution.decision == "disable_isolation")
        assert(dirty_run.workspace_resolution.effective_mode == "current")
        assert(dirty_run.workspace_resolution.downgraded == true)
        assert(dirty_run.workspace_resolution.shared_file_warning == true)
        assert(dirty_run.workspace_resolution.reason_code == "unsaved_dirty_buffer")
        assert(dirty_run.workspace_resolution.blockers[1].file == "app.lua")
        wait_status(dirty_run.run_id, "completed")
        local dirty_prompt = read_first_user_prompt(dirty_run.session_file)
        assert(dirty_prompt:find("Shared workspace warning:", 1, true) ~= nil)
        assert(dirty_prompt:find("unsaved buffer edits", 1, true) ~= nil)
        assert(dirty_prompt:find("Do not touch files not mentioned in this task.", 1, true) ~= nil)
      end)
      vim.api.nvim_buf_delete(buf, { force = true })
      assert(dirty_ok, tostring(dirty_err))
      assert(#warnings >= 5)
    end)
  end
)

test("spawn rejects conflicting workspace mode and explicit execution workspace", function()
  helpers.with_workspace("subagent-ws-conflicts", function(ctx)
    local ws = ctx.ws
    local existing_wt = assert(workspace.create_managed({
      source_root = ws.root,
      name = "prebuilt-wt",
      branch = "pide/prebuilt-wt",
      base_ref = "HEAD",
      silent = true,
    }))

    local bad1, err1 = subagents.spawn({
      goal = "conflict current + other ws",
      workspace = { mode = "current", ws_id = existing_wt.id },
    }, { source_workspace_id = ws.id })
    assert(bad1 == nil and type(err1) == "string" and err1:find("conflicting", 1, true) ~= nil)

    local bad2, err2 = subagents.spawn({
      goal = "conflict current + opts exec ws",
      workspace = { mode = "current" },
    }, { source_workspace_id = ws.id, execution_workspace_id = existing_wt.id })
    assert(bad2 == nil and type(err2) == "string" and err2:find("conflicting", 1, true) ~= nil)

    local bad3, err3 = subagents.spawn({
      goal = "conflict worktree + source ws",
      workspace = { mode = "worktree", ws_id = ws.id },
    }, { source_workspace_id = ws.id })
    assert(bad3 == nil and type(err3) == "string" and err3:find("conflicting", 1, true) ~= nil)
  end)
end)

test(
  "explicit cross-workspace target keeps tree on unrelated edits and conflicts on required input",
  function()
    helpers.with_workspace("subagent-exec-ws-isolation", function(ctx)
      local ws = ctx.ws
      local existing_wt = assert(workspace.create_managed({
        source_root = ws.root,
        name = "prebuilt-wt",
        branch = "pide/prebuilt-wt",
        base_ref = "HEAD",
        silent = true,
      }))

      local ok_wt, wt_err = subagents.spawn({
        goal = "run in prebuilt worktree",
        workspace = { mode = "worktree", ws_id = existing_wt.id },
      }, { source_workspace_id = ws.id })
      assert(ok_wt ~= nil, tostring(wt_err))
      assert(ok_wt.source_workspace_id == ws.id)
      assert(ok_wt.execution_workspace_id == existing_wt.id)
      assert(ok_wt.workspace_resolution.effective_mode == "worktree")
      assert(ok_wt.workspace_resolution.created_worktree == false)
      wait_status(ok_wt.run_id, "completed")

      local orig_app = vim.fn.readfile(ws.root .. "/app.lua")
      vim.fn.writefile({ "local a = 123", "return a" }, ws.root .. "/app.lua")

      -- Unrelated edit in source A must NOT switch explicit execution workspace B back to A.
      local kept_wt, kept_err = subagents.spawn({
        goal = "unrelated work in explicit tree B",
        workspace = { mode = "worktree", ws_id = existing_wt.id },
      }, { source_workspace_id = ws.id, silent = true })
      assert(kept_wt ~= nil, tostring(kept_err))
      assert(kept_wt.execution_workspace_id == existing_wt.id)
      assert(kept_wt.workspace_resolution.decision == "use_worktree")
      assert(kept_wt.workspace_resolution.downgraded == false)
      wait_status(kept_wt.run_id, "completed")

      -- When app.lua IS required by the task, return structured conflict without switching to A.
      local conflict_run, conflict = subagents.spawn({
        goal = "requires modified app.lua",
        attachments = { { kind = "artifact", path = "app.lua" } },
        workspace = { mode = "worktree", ws_id = existing_wt.id },
      }, { source_workspace_id = ws.id, silent = true })
      assert(conflict_run == nil)
      assert(type(conflict) == "table" and conflict.code == "workspace_input_conflict")
      assert(vim.tbl_contains(conflict.files, "app.lua"))
      assert(util.path_eq(conflict.source_root, ws.root))
      assert(util.path_eq(conflict.execution_root, existing_wt.root))

      vim.fn.writefile(orig_app, ws.root .. "/app.lua")
    end)
  end
)

test("per-task isolation_policy overrides batch opts.isolation_policy in spawn_fanout", function()
  helpers.with_workspace("subagent-policy-precedence", function(ctx)
    local ws = ctx.ws
    local policy_runs, policy_err = subagents.spawn_fanout({
      {
        goal = "per-task allows worktree",
        isolation_policy = { decision = "use_worktree", isolation_allowed = true },
      },
      {
        goal = "inherits batch disable_isolation",
      },
    }, {
      source_workspace_id = ws.id,
      silent = true,
      isolation_policy = {
        decision = "disable_isolation",
        reason_code = "uncommitted_changes",
        reason = "Batch downgrade",
      },
    })
    assert(policy_runs ~= nil and policy_err == nil, vim.inspect(policy_err))
    assert(#policy_runs == 2)
    assert(policy_runs[1].execution_workspace_id ~= ws.id)
    assert(policy_runs[1].workspace_resolution.decision == "use_worktree")
    assert(policy_runs[1].workspace_resolution.created_worktree == true)
    assert(policy_runs[2].execution_workspace_id == ws.id)
    assert(policy_runs[2].workspace_resolution.decision == "disable_isolation")
    assert(policy_runs[2].workspace_resolution.downgraded == true)
    wait_status(policy_runs[1].run_id, "completed")
    wait_status(policy_runs[2].run_id, "completed")
  end)
end)

test("spawn_fanout strips per-task workspace.ws_id without mutating caller input", function()
  helpers.with_workspace("subagent-fanout-strip-ws-id", function(ctx)
    local ws = ctx.ws
    local existing_wt = assert(workspace.create_managed({
      source_root = ws.root,
      name = "prebuilt-wt",
      branch = "pide/prebuilt-wt",
      base_ref = "HEAD",
      silent = true,
    }))

    local pkg_a = { goal = "fan a", workspace = { mode = "worktree", ws_id = existing_wt.id } }
    local pkg_b = { goal = "fan b", workspace = { ws_id = existing_wt.id } }
    local fan_runs, fan_err = subagents.spawn_fanout({ pkg_a, pkg_b }, {
      source_workspace_id = ws.id,
      execution_workspace_id = existing_wt.id,
    })
    assert(fan_runs ~= nil and fan_err == nil, vim.inspect(fan_err))
    assert(#fan_runs == 2)
    assert(pkg_a.workspace.ws_id == existing_wt.id, "caller pkg_a.workspace must not be mutated")
    assert(pkg_b.workspace.ws_id == existing_wt.id, "caller pkg_b.workspace must not be mutated")
    assert(fan_runs[1].execution_workspace_id ~= existing_wt.id)
    assert(fan_runs[2].execution_workspace_id ~= existing_wt.id)
    assert(fan_runs[1].execution_workspace_id ~= fan_runs[2].execution_workspace_id)
    assert(fan_runs[1].workspace_resolution.created_worktree == true)
    assert(fan_runs[2].workspace_resolution.created_worktree == true)
    wait_status(fan_runs[1].run_id, "completed")
    wait_status(fan_runs[2].run_id, "completed")
  end)
end)

test("ui.build_task_package applies schema defaults", function()
  local pkg, err = ui.build_task_package({ goal = "  Implement parser  " })
  assert(pkg ~= nil and err == nil, tostring(err))
  assert(pkg.goal == "Implement parser")
  assert(pkg.completion == nil)
  assert(pkg.role == "worker")
  assert(pkg.instructions == nil)
  assert(pkg.context_mode == "fresh")
  assert(pkg.fork_entry_id == nil)
  assert(pkg.source_thread_id == nil)
  assert(vim.deep_equal(pkg.comment_ids, {}))
  assert(pkg.comment_block == nil)
  assert(vim.deep_equal(pkg.attachments, {}))
  assert(vim.deep_equal(pkg.workspace, { mode = "worktree" }))
  assert(pkg.tools == nil and pkg.skills == nil)
  assert(pkg.model == nil and pkg.thinking == nil)
  assert(pkg.foreground == false)
  assert(pkg.dedupe_key == nil)
end)

test(
  "ui.build_task_package validates required goal, fork_entry_id, and field constraints",
  function()
    local missing_goal, err1 = ui.build_task_package({})
    assert(missing_goal == nil and tostring(err1):find("goal", 1, true))

    local blank_goal, err2 = ui.build_task_package({ goal = "   " })
    assert(blank_goal == nil and tostring(err2):find("goal", 1, true))

    local fork_missing, err3 = ui.build_task_package({ goal = "Fork task", context_mode = "fork" })
    assert(fork_missing == nil and tostring(err3):find("fork_entry_id", 1, true))

    local bad_role, err4 = ui.build_task_package({ goal = "Role check", role = "manager" })
    assert(bad_role == nil and tostring(err4):find("role", 1, true))

    local bad_ctx, err5 = ui.build_task_package({ goal = "Ctx check", context_mode = "invalid" })
    assert(bad_ctx == nil and tostring(err5):find("context_mode", 1, true))

    local bad_ws, err6 =
      ui.build_task_package({ goal = "WS check", workspace = { mode = "scratch" } })
    assert(bad_ws == nil and tostring(err6):find("workspace", 1, true))

    local bad_att, err7 = ui.build_task_package({
      goal = "Att check",
      attachments = { { kind = "unknown", id = "x" } },
    })
    assert(bad_att == nil and tostring(err7):find("attachment", 1, true))

    local bad_think, err8 = ui.build_task_package({ goal = "Think check", thinking = "turbo" })
    assert(bad_think == nil and tostring(err8):find("thinking", 1, true))

    local cleared_fresh, err9 = ui.build_task_package({
      goal = "Fresh clears stale fork",
      context_mode = "fresh",
      fork_entry_id = "e-stale",
    })
    assert(cleared_fresh ~= nil and err9 == nil and cleared_fresh.fork_entry_id == nil)
  end
)

test(
  "ui.build_task_package passes through prefilled comments, attachments, and fork fields",
  function()
    local comment_ids = { "C-1", "C-2", "C-1" }
    local attachments = {
      { kind = "comment", id = "C-1", path = "app.lua", note = "fix null guard" },
      { kind = "plan", id = "p1", path = ".pide/plans/p1.md", revision = "3" },
    }
    local pkg, err = ui.build_task_package({
      goal = "Address comments",
      completion = "All tests green",
      role = "reviewer",
      instructions = "Check invariants",
      context_mode = "fork",
      fork_entry_id = "e-42",
      source_thread_id = "t-src",
      comment_ids = comment_ids,
      comment_block = "[C-1] fix guard\n[C-2] add test",
      attachments = attachments,
      workspace = { mode = "current", ws_id = "ws-1", base_ref = "HEAD" },
      tools = { "read", "grep", "read" },
      skills = { "lua-check" },
      model = "anthropic/claude-sonnet-4-5",
      thinking = "high",
      foreground = true,
      dedupe_key = "batch-1",
    })
    assert(pkg ~= nil and err == nil, tostring(err))
    assert(pkg.role == "reviewer")
    assert(pkg.context_mode == "fork" and pkg.fork_entry_id == "e-42")
    assert(pkg.source_thread_id == "t-src")
    assert(vim.deep_equal(pkg.comment_ids, { "C-1", "C-2" }))
    assert(pkg.comment_block == "[C-1] fix guard\n[C-2] add test")
    assert(
      #pkg.attachments == 2
        and pkg.attachments[1].kind == "comment"
        and pkg.attachments[2].revision == "3"
    )
    assert(vim.deep_equal(pkg.workspace, { mode = "current", ws_id = "ws-1", base_ref = "HEAD" }))
    assert(vim.deep_equal(pkg.tools, { "read", "grep" }))
    assert(vim.deep_equal(pkg.skills, { "lua-check" }))
    assert(pkg.model == "anthropic/claude-sonnet-4-5" and pkg.thinking == "high")
    assert(pkg.foreground == true and pkg.dedupe_key == "batch-1")

    comment_ids[1] = "mutated"
    attachments[1].note = "mutated"
    assert(pkg.comment_ids[1] == "C-1" and pkg.attachments[1].note == "fix null guard")
  end
)

test(
  "thread.adopt_run creates subagent child thread, binds run_binding, and persists run_id",
  function()
    helpers.with_workspace("adopt-basic", function(ctx)
      local ws = ctx.ws
      local parent = assert(thread.create({ ws_id = ws.id, title = "Parent" }))
      local run = assert(subagents.spawn({
        goal = "HOLD:adopted-run",
      }, {
        source_workspace_id = ws.id,
        execution_workspace_id = ws.id,
        parent_thread_id = parent.id,
      }))

      local child, adopt_err = thread.adopt_run(run.run_id, {
        parent_thread_id = parent.id,
        fork_entry_id = "e-9",
        entry_lineage = { "e-1", "e-9" },
        title = "Worker Child",
      })
      assert(child ~= nil and adopt_err == nil, tostring(adopt_err))
      assert(child.origin == "subagent")
      assert(child.run_id == run.run_id)
      assert(child.parent_id == parent.id)
      assert(child.fork_entry_id == "e-9")
      assert(vim.deep_equal(child.entry_lineage, { "e-1", "e-9" }))
      assert(child.session_file == run.session_file)
      assert(child.status == "running")
      assert(subagents.get(run.run_id).child_thread_id == child.id)

      local bound_tid = thread.run_binding(run.run_id)
      local bound_rid = thread.binding_for_thread(child.id)
      assert(bound_tid == child.id and bound_rid == run.run_id)

      local persisted = ws.store:read_json("threads.json", { threads = {} })
      local found = nil
      for _, rec in ipairs(persisted.threads or {}) do
        if rec.id == child.id then
          found = rec
          break
        end
      end
      assert(found ~= nil and found.run_id == run.run_id and found.origin == "subagent")

      local stop_ok, stop_err = thread.stop(child.id)
      assert(stop_ok ~= nil and stop_err == nil, tostring(stop_err))
      assert(subagents.status(run.run_id) == "cancelled")
      assert(thread.get(child.id).status == "interrupted")
      assert(thread.run_binding(run.run_id) == nil, "terminal status must unbind run_binding")
    end)
  end
)

test("thread.adopt_run maps all subagent run_status transitions to thread statuses", function()
  helpers.with_workspace("adopt-status-map", function(ctx)
    local ws = ctx.ws
    local orig_get = subagents.get
    local orig_on_event = subagents.on_event
    local orig_stop = subagents.stop
    local orig_set_child = subagents.set_child_thread_id

    local fake_runs = {}
    local listeners = {}
    subagents.get = function(id)
      return fake_runs[id]
    end
    subagents.on_event = function(fn)
      table.insert(listeners, fn)
      return function()
        for i = #listeners, 1, -1 do
          if listeners[i] == fn then
            table.remove(listeners, i)
          end
        end
      end
    end
    subagents.stop = function()
      return true, nil
    end
    subagents.set_child_thread_id = function(run_id, thread_id)
      if not fake_runs[run_id] then
        return false, "unknown run"
      end
      fake_runs[run_id].child_thread_id = thread_id
      return true, nil
    end

    local function emit_status(run_id, status)
      fake_runs[run_id].status = status
      for _, fn in ipairs(vim.list_slice(listeners)) do
        fn({ type = "run_status", run_id = run_id, status = status })
      end
    end

    local ok, err = pcall(function()
      fake_runs["r-1"] = {
        run_id = "r-1",
        role = "worker",
        status = "queued",
        execution_workspace_id = ws.id,
      }
      local th1 = assert(thread.adopt_run("r-1"))
      assert(th1.status == "idle", "queued must map to idle")

      emit_status("r-1", "running")
      assert(th1.status == "running", "running must map to running")

      emit_status("r-1", "budget_summarizing")
      assert(th1.status == "running", "budget_summarizing must map to running")

      emit_status("r-1", "budget_exhausted")
      assert(th1.status == "unread", "budget_exhausted must map to unread")
      assert(thread.run_binding("r-1") == nil)

      fake_runs["r-2"] = {
        run_id = "r-2",
        role = "worker",
        status = "running",
        execution_workspace_id = ws.id,
      }
      local th2 = assert(thread.adopt_run("r-2"))
      emit_status("r-2", "completed")
      assert(th2.status == "unread", "completed must map to unread")

      fake_runs["r-3"] = {
        run_id = "r-3",
        role = "worker",
        status = "running",
        execution_workspace_id = ws.id,
      }
      local th3 = assert(thread.adopt_run("r-3"))
      emit_status("r-3", "failed")
      assert(th3.status == "failed", "failed must map to failed")

      fake_runs["r-4"] = {
        run_id = "r-4",
        role = "worker",
        status = "running",
        execution_workspace_id = ws.id,
      }
      local th4 = assert(thread.adopt_run("r-4"))
      emit_status("r-4", "cancelled")
      assert(th4.status == "interrupted", "cancelled must map to interrupted")
    end)

    subagents.get = orig_get
    subagents.on_event = orig_on_event
    subagents.stop = orig_stop
    subagents.set_child_thread_id = orig_set_child
    assert(ok, tostring(err))
  end)
end)

test("thread.adopt_run enforces D9 rollback by stopping run as failed on adopt errors", function()
  helpers.with_workspace("adopt-d9-rollback", function(ctx)
    local ws = ctx.ws
    local run = assert(subagents.spawn({
      goal = "HOLD:rollback-on-readonly",
      workspace = { mode = "current" },
    }, { source_workspace_id = ws.id }))
    assert(#subagents.active_runs(ws.id) == 1)

    ws.store.read_only = true
    local child, ro_err = thread.adopt_run(run.run_id, { execution_workspace_id = ws.id })
    ws.store.read_only = false

    assert(child == nil and ro_err == "read_only")
    assert(subagents.status(run.run_id) == "failed", "D9 must stop run as failed when adopt fails")
    assert(
      subagents.get(run.run_id).child_thread_id == nil,
      "D9 rollback must clear child_thread_id"
    )
    assert(#subagents.active_runs(ws.id) == 0, "no active orphan run may remain")
    assert(#thread.list(ws.id) == 0, "failed adopt must not leave a child thread")

    local stopped_missing = nil
    local stopped_opts = nil
    local orig_stop = subagents.stop
    subagents.stop = function(id, opts)
      stopped_missing = id
      stopped_opts = opts
      return orig_stop(id, opts)
    end
    local missing_child, miss_err = thread.adopt_run("run-does-not-exist")
    subagents.stop = orig_stop

    assert(missing_child == nil and tostring(miss_err):find("unknown run", 1, true))
    assert(stopped_missing == "run-does-not-exist", "D9 must invoke subagents.stop on missing run")
    assert(
      type(stopped_opts) == "table" and stopped_opts.status == "failed",
      "D9 rollback must pass status='failed' to subagents.stop"
    )
  end)
end)

test("thread.adopt_run rejects duplicate adoption before and after terminal unbind", function()
  helpers.with_workspace("adopt-duplicate-guard", function(ctx)
    local ws = ctx.ws
    local run = assert(subagents.spawn({
      goal = "HOLD:dup-adopt",
      workspace = { mode = "current" },
    }, { source_workspace_id = ws.id }))

    local child = assert(thread.adopt_run(run.run_id, { execution_workspace_id = ws.id }))
    assert(subagents.get(run.run_id).child_thread_id == child.id)

    local dup_active, active_err = thread.adopt_run(run.run_id, { execution_workspace_id = ws.id })
    assert(dup_active == nil and tostring(active_err):find("already adopted", 1, true))
    assert(subagents.status(run.run_id) == "running")
    assert(thread.run_binding(run.run_id) == child.id)

    assert(thread.stop(child.id))
    assert(thread.run_binding(run.run_id) == nil, "terminal status must unbind active binding")
    assert(subagents.get(run.run_id).child_thread_id == child.id)

    local dup_terminal, term_err = thread.adopt_run(run.run_id, { execution_workspace_id = ws.id })
    assert(dup_terminal == nil and tostring(term_err):find("already adopted", 1, true))
    assert(#thread.list(ws.id) == 1, "duplicate adopt after terminal must not create second thread")
  end)
end)

test(
  "native spawn formats D14 run header, attachments, and shared-file warning by workspace",
  function()
    helpers.with_workspace("subagent-d14-header", function(ctx)
      local ws = ctx.ws
      local cur_run, err1 = subagents.spawn({
        role = "reviewer",
        goal = "Audit parser edge cases",
        completion = "All edge cases verified",
        tools = { "read", "grep" },
        skills = { "lua-check", "diff-audit" },
        workspace = { mode = "current", ws_id = ws.id },
        instructions = "Focus on nil handling",
        attachments = {
          {
            kind = "plan",
            id = "p-1",
            path = ".pide/plans/p1.md",
            revision = "3",
            note = "verify step 2",
          },
          { kind = "decision", id = "D14", note = "header fields" },
        },
        comment_block = "[C-7] Check nil branch",
      }, { source_workspace_id = ws.id })
      assert(cur_run ~= nil, tostring(err1))
      wait_status(cur_run.run_id, "completed")

      local lines = vim.fn.readfile(cur_run.session_file)
      local user_entry = vim.json.decode(lines[2])
      local sent_prompt = user_entry.message.content[1].text
      assert(sent_prompt:find("Role: reviewer", 1, true), "prompt must include Role")
      assert(sent_prompt:find("Goal: Audit parser edge cases", 1, true), "prompt must include Goal")
      assert(
        sent_prompt:find("Completion: All edge cases verified", 1, true),
        "prompt must include Completion"
      )
      assert(sent_prompt:find("Tools: read, grep", 1, true), "prompt must include Tools")
      assert(
        sent_prompt:find("Skills: lua-check, diff-audit", 1, true),
        "prompt must include Skills"
      )
      assert(
        sent_prompt:find("Shared workspace warning:", 1, true)
          and sent_prompt:find("Do not touch files not mentioned in this task.", 1, true),
        "current workspace prompt must include shared-file risk warning"
      )
      assert(
        sent_prompt:find("Instructions:\nFocus on nil handling", 1, true),
        "prompt must include Instructions"
      )
      assert(sent_prompt:find("Attachments:\n", 1, true), "prompt must include Attachments section")
      assert(
        sent_prompt:find(
          "- kind=plan | id=p-1 | path=.pide/plans/p1.md | revision=3 | note=verify step 2",
          1,
          true
        ),
        "prompt must serialize attachment fields"
      )
      assert(
        sent_prompt:find("- kind=decision | id=D14 | note=header fields", 1, true),
        "prompt must serialize second attachment"
      )
      assert(
        sent_prompt:find("[C-7] Check nil branch", 1, true),
        "prompt must include comment_block"
      )

      local downgraded_run, err2 = subagents.spawn({
        role = "worker",
        goal = "Downgraded worktree sharing source workspace",
        workspace = { mode = "worktree" },
      }, {
        source_workspace_id = ws.id,
        silent = true,
        isolation_policy = {
          decision = "disable_isolation",
          reason_code = "uncommitted_changes",
          reason = "Worktree isolation disabled: uncommitted edits",
        },
      })
      assert(downgraded_run ~= nil, tostring(err2))
      wait_status(downgraded_run.run_id, "completed")
      local downgraded_prompt =
        vim.json.decode(vim.fn.readfile(downgraded_run.session_file)[2]).message.content[1].text
      assert(
        downgraded_prompt:find("Shared workspace warning:", 1, true)
          and downgraded_prompt:find("Do not touch files not mentioned in this task.", 1, true),
        "downgraded worktree running in source workspace must emit shared-file warning"
      )

      local wt_base = ctx.run_dir .. "/worktrees"
      vim.fn.mkdir(wt_base, "p")
      local distinct_ws = assert(workspace.create_managed({
        source_root = ws.root,
        name = "wt-isolated",
        branch = "feat/wt-isolated",
        worktree_base = wt_base,
        silent = true,
      }))

      local wt_run, err3 = subagents.spawn({
        role = "worker",
        goal = "Isolated worktree run",
        workspace = { mode = "worktree", ws_id = distinct_ws.id },
      }, { source_workspace_id = ws.id })
      assert(wt_run ~= nil, tostring(err3))
      wait_status(wt_run.run_id, "completed")

      local wt_lines = vim.fn.readfile(wt_run.session_file)
      local wt_prompt = vim.json.decode(wt_lines[2]).message.content[1].text
      assert(wt_prompt:find("Role: worker", 1, true))
      assert(wt_prompt:find("Goal: Isolated worktree run", 1, true))
      assert(
        not wt_prompt:find("Shared workspace warning:", 1, true),
        "distinct worktree prompt must not include current-workspace shared-file warning"
      )
      assert(
        not wt_prompt:find("Attachments:", 1, true),
        "empty attachments must not emit Attachments section"
      )
    end)
  end
)

test(
  "adopted child thread populates transcript from run.session_file on completion and foreground",
  function()
    helpers.with_workspace({
      prefix = "adopt-transcript-sync",
      reply_rules = {
        rules = {
          { contains = "bg transcript goal", reply = "subagent background answer" },
          {
            contains = "fg live transcript goal",
            delay_ms = 120,
            reply = "foreground live transcript reply",
          },
        },
      },
    }, function(ctx)
      local ws = ctx.ws
      local parent = assert(thread.create({ ws_id = ws.id, title = "ParentHost" }))

      local bg_run = assert(subagents.spawn({
        goal = "bg transcript goal",
      }, {
        source_workspace_id = ws.id,
        execution_workspace_id = ws.id,
        parent_thread_id = parent.id,
      }))
      local bg_child = assert(thread.adopt_run(bg_run.run_id, {
        parent_thread_id = parent.id,
        title = "BG Child",
      }))
      wait_status(bg_run.run_id, "completed")

      local refreshed_bg = thread.get(bg_child.id)
      assert(
        #refreshed_bg.messages >= 2,
        "adopted child thread must populate messages from run.session_file"
      )
      assert(refreshed_bg.messages[#refreshed_bg.messages].text == "subagent background answer")

      local persisted = ws.store:read_json("threads.json", { threads = {} })
      local persisted_bg = nil
      for _, rec in ipairs(persisted.threads or {}) do
        if rec.id == bg_child.id then
          persisted_bg = rec
          break
        end
      end
      assert(
        persisted_bg ~= nil
          and #(persisted_bg.messages or {}) >= 2
          and persisted_bg.messages[#persisted_bg.messages].text == "subagent background answer",
        "threads.json must persist synced subagent transcript"
      )

      assert(ui.open_thread(bg_child.id))
      local bg_bufs = assert(ui.buffers.get_buffers(bg_child.id))
      assert(
        helpers.buf_text(bg_bufs.tbuf):find("subagent background answer", 1, true),
        "opening adopted child thread must render subagent transcript"
      )

      local transcript_events = {}
      local unsub = thread.on_event(function(ev)
        if ev and ev.type == "transcript_updated" then
          table.insert(transcript_events, ev.thread_id)
        end
      end)

      local fg_form = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        task = {
          goal = "fg live transcript goal",
          foreground = true,
          workspace = { mode = "current", ws_id = ws.id },
        },
      }))
      local fg_res, fg_err = fg_form.submit()
      assert(fg_res ~= nil and fg_err == nil, tostring(fg_err))
      assert(ui.active_thread_id() == fg_res.thread.id)

      wait_status(fg_res.run.run_id, "completed")
      unsub()

      assert(
        vim.tbl_contains(transcript_events, fg_res.thread.id),
        "completing adopted run must emit transcript_updated"
      )
      local fg_th = thread.get(fg_res.thread.id)
      assert(
        #fg_th.messages >= 2
          and fg_th.messages[#fg_th.messages].text == "foreground live transcript reply"
      )
      local fg_bufs = assert(ui.buffers.get_buffers(fg_res.thread.id))
      assert(
        helpers.buf_text(fg_bufs.tbuf):find("foreground live transcript reply", 1, true),
        "foreground adopted child thread buffer must update to show full subagent transcript"
      )
    end)
  end
)

test(
  "ui.open_subagent_create edits fields via keyboard and respects background vs foreground",
  function()
    helpers.with_workspace("subagent-create-float", function(ctx)
      local ws = ctx.ws
      vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
      local code_win = vim.api.nvim_get_current_win()
      local parent = assert(thread.create({ ws_id = ws.id, title = "OriginParent" }))

      local bg_spawned = nil
      local bg_form = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        on_spawn = function(res)
          bg_spawned = res
        end,
      }))
      assert(bg_form.is_open())

      local invalid_res, invalid_err = bg_form.submit()
      assert(invalid_res == nil and tostring(invalid_err):find("goal", 1, true))
      assert(bg_form.is_open(), "validation failure must keep float open")

      vim.api.nvim_win_set_cursor(bg_form.win, { bg_form.field_rows.goal, 0 })
      bg_form.edit_current()
      local goal_input = assert(ui.floats.active_floats()[2])
      vim.api.nvim_buf_set_lines(goal_input.buf, 0, -1, false, { "background task goal" })
      goal_input.submit()
      assert(bg_form.get_state().goal == "background task goal")

      vim.api.nvim_win_set_cursor(bg_form.win, { bg_form.field_rows.role, 0 })
      vim.api.nvim_feedkeys(" ", "x", false)
      assert(bg_form.get_state().role == "reviewer")

      vim.api.nvim_win_set_cursor(bg_form.win, { bg_form.field_rows.workspace, 0 })
      vim.api.nvim_feedkeys(" ", "x", false)
      assert(bg_form.get_state().workspace.mode == "current")

      assert(bg_form.set_field("tools", "read, grep"))
      assert(bg_form.set_field("skills", "review-checklist"))
      assert(bg_form.set_field("thinking", "low"))

      local res_bg, err_bg = bg_form.submit()
      assert(res_bg ~= nil and err_bg == nil, tostring(err_bg))
      assert(not bg_form.is_open())
      assert(bg_spawned ~= nil and bg_spawned.thread.origin == "subagent")
      assert(bg_spawned.thread.parent_id == parent.id)
      assert(bg_spawned.task_package.role == "reviewer")
      assert(vim.deep_equal(bg_spawned.task_package.tools, { "read", "grep" }))
      assert(vim.deep_equal(bg_spawned.task_package.skills, { "review-checklist" }))
      assert(bg_spawned.task_package.foreground == false)
      assert(
        vim.api.nvim_get_current_win() == code_win and ui.active_thread_id() == nil,
        "foreground=false must keep current view"
      )
      wait_status(bg_spawned.run.run_id, "completed")
      assert(thread.get(bg_spawned.thread.id).status == "unread")

      local fg_form = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        task = {
          goal = "foreground task goal",
          foreground = true,
          workspace = { mode = "current", ws_id = ws.id },
        },
      }))
      local res_fg, err_fg = fg_form.submit()
      assert(res_fg ~= nil and err_fg == nil, tostring(err_fg))
      assert(not fg_form.is_open())
      assert(
        ui.active_thread_id() == res_fg.thread.id,
        "foreground=true must open the adopted child thread view immediately"
      )
      wait_status(res_fg.run.run_id, "completed")
    end)
  end
)

test("ui.open_subagent_create clears stale fork_entry_id when leaving fork context_mode", function()
  helpers.with_workspace("subagent-create-fork-clear", function(ctx)
    local ws = ctx.ws
    local parent = assert(thread.create({ ws_id = ws.id, title = "ForkClearHost" }))

    local orig_caps = subagents.capabilities
    subagents.capabilities = function(provider_name)
      local caps = orig_caps(provider_name)
      caps.optional.context_modes = { "fresh", "fork", "compact" }
      return caps
    end

    local ok, call_err = pcall(function()
      local form = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_workspace_id = ws.id,
        task = {
          goal = "fork clear check",
          context_mode = "fork",
          fork_entry_id = "e-stale",
          workspace = { mode = "current", ws_id = ws.id },
        },
      }))
      assert(form.get_state().fork_entry_id == "e-stale")

      vim.api.nvim_win_set_cursor(form.win, { form.field_rows.context_mode, 0 })
      vim.api.nvim_feedkeys(" ", "x", false)
      assert(form.get_state().context_mode == "compact")
      assert(form.get_state().fork_entry_id == nil, "switching off fork must clear fork_entry_id")

      vim.api.nvim_feedkeys(" ", "x", false)
      assert(form.get_state().context_mode == "fresh")
      assert(form.get_state().fork_entry_id == nil)

      local res, err = form.submit()
      assert(res ~= nil and err == nil, tostring(err))
      assert(res.task_package.fork_entry_id == nil)
      wait_status(res.run.run_id, "completed")
    end)
    subagents.capabilities = orig_caps
    assert(ok, tostring(call_err))
  end)
end)

test(
  "ui.open_subagent_create current workspace mode bypasses opts.execution_workspace_id",
  function()
    helpers.with_workspace("subagent-create-current-ws", function(ctx)
      local ws = ctx.ws
      local wt_base = ctx.run_dir .. "/worktrees"
      vim.fn.mkdir(wt_base, "p")
      local ws2 = assert(workspace.create_managed({
        source_root = ws.root,
        name = "wt-default",
        branch = "feat/wt-default",
        worktree_base = wt_base,
        silent = true,
      }))
      local parent = assert(thread.create({ ws_id = ws.id, title = "PickerHost" }))

      local form_no_ws_id = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_workspace_id = ws.id,
        execution_workspace_id = ws2.id,
        task = {
          goal = "current mode without ws_id",
          workspace = { mode = "current" },
        },
      }))
      local res1, err1 = form_no_ws_id.submit()
      assert(res1 ~= nil and err1 == nil, tostring(err1))
      assert(
        res1.run.execution_workspace_id == ws.id,
        "current mode without ws_id must resolve to source_ws.id, never opts.execution_workspace_id"
      )
      wait_status(res1.run.run_id, "completed")

      local form_toggle = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_workspace_id = ws.id,
        execution_workspace_id = ws2.id,
        task = {
          goal = "picker workspace precedence check",
        },
      }))
      vim.api.nvim_win_set_cursor(form_toggle.win, { form_toggle.field_rows.workspace, 0 })
      vim.api.nvim_feedkeys(" ", "x", false)
      assert(form_toggle.get_state().workspace.mode == "current")
      assert(form_toggle.get_state().workspace.ws_id == ws.id)

      local res2, err2 = form_toggle.submit()
      assert(res2 ~= nil and err2 == nil, tostring(err2))
      assert(
        res2.run.execution_workspace_id == ws.id,
        "picker current workspace must take precedence over opts.execution_workspace_id"
      )
      wait_status(res2.run.run_id, "completed")
    end)
  end
)

test("ui.open_subagent_create respects worktree capability in picker and submit", function()
  helpers.with_workspace("subagent-create-worktree-cap", function(ctx)
    local ws = ctx.ws
    local parent = assert(thread.create({ ws_id = ws.id, title = "WorktreeCapHost" }))

    local orig_spawn = subagents.spawn
    local seen_spawn_opts = nil
    subagents.spawn = function(pkg, spawn_opts)
      seen_spawn_opts = vim.deepcopy(spawn_opts)
      return orig_spawn(pkg, spawn_opts)
    end

    local ok_wt, call_err_wt = pcall(function()
      local form_wt = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_workspace_id = ws.id,
        task = { goal = "isolated worktree when supported" },
      }))
      local wt_text = helpers.buf_text(form_wt.buf)
      assert(
        not wt_text:find("worktree unavailable", 1, true),
        "form label must not say worktree unavailable when optional.worktree == true"
      )

      vim.api.nvim_win_set_cursor(form_wt.win, { form_wt.field_rows.workspace, 0 })
      form_wt.edit_current()
      local picker_wt = assert(ui.floats.active_floats()[2])
      assert(
        helpers.buf_text(picker_wt.buf):find("worktree (isolated)", 1, true),
        "workspace picker must offer isolated worktree when optional.worktree == true"
      )
      picker_wt.close()

      local res_wt, err_wt = form_wt.submit()
      assert(res_wt ~= nil and err_wt == nil, tostring(err_wt))
      assert(seen_spawn_opts ~= nil)
      assert(
        seen_spawn_opts.execution_workspace_id == nil,
        "worktree mode with optional.worktree == true must pass execution_workspace_id = nil"
      )
      assert(
        res_wt.run.execution_workspace_id ~= ws.id,
        "default native worktree spawn must isolate execution in a Managed worktree"
      )
      wait_status(res_wt.run.run_id, "completed")
    end)
    subagents.spawn = orig_spawn
    assert(ok_wt, tostring(call_err_wt))

    local orig_caps = subagents.capabilities
    subagents.capabilities = function(provider_name)
      local caps = orig_caps(provider_name)
      caps.optional.worktree = false
      return caps
    end

    local notices = {}
    local orig_notify = vim.notify
    vim.notify = function(msg, level)
      table.insert(notices, { msg = tostring(msg), level = level })
    end

    local ok_no_wt, call_err_no_wt = pcall(function()
      local form_no_wt = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_workspace_id = ws.id,
        task = { goal = "fallback when worktree unavailable" },
      }))
      local form_text = helpers.buf_text(form_no_wt.buf)
      assert(
        form_text:find("worktree unavailable", 1, true),
        "form workspace label must indicate worktree is unavailable when optional.worktree == false"
      )

      vim.api.nvim_win_set_cursor(form_no_wt.win, { form_no_wt.field_rows.workspace, 0 })
      form_no_wt.edit_current()
      local picker_no_wt = assert(ui.floats.active_floats()[2])
      local picker_no_wt_text = helpers.buf_text(picker_no_wt.buf)
      assert(
        not picker_no_wt_text:find("worktree (isolated)", 1, true),
        "workspace picker must not offer isolated worktree when optional.worktree == false"
      )
      assert(picker_no_wt_text:find("current (", 1, true))
      picker_no_wt.close()

      local res_no_wt, err_no_wt = form_no_wt.submit()
      assert(res_no_wt ~= nil and err_no_wt == nil, tostring(err_no_wt))
      assert(res_no_wt.run.execution_workspace_id == ws.id)
      local saw_warn = false
      for _, item in ipairs(notices) do
        if item.msg:find("Worktree isolation unavailable", 1, true) then
          saw_warn = true
          break
        end
      end
      assert(saw_warn, "submitting worktree mode without support must notify clearly")
      wait_status(res_no_wt.run.run_id, "completed")
    end)
    vim.notify = orig_notify
    subagents.capabilities = orig_caps
    assert(ok_no_wt, tostring(call_err_no_wt))
  end)
end)

test(":PideSubagent and actions menu open the subagent creation float", function()
  helpers.with_workspace("subagent-entrypoints", function(ctx)
    local ws = ctx.ws
    local th = assert(thread.create({ ws_id = ws.id, title = "MenuHost" }))
    assert(ui.open_thread(th.id))

    vim.cmd("PideSubagent")
    local cmd_floats = ui.floats.active_floats()
    assert(#cmd_floats == 1, ":PideSubagent must open creation float")
    assert(helpers.buf_text(cmd_floats[1].buf):find("Goal:", 1, true))
    assert(helpers.buf_text(cmd_floats[1].buf):find("fresh", 1, true))
    cmd_floats[1].close()

    local menu_float = assert(menus.open_more_menu(th.id))
    local menu_lines = vim.api.nvim_buf_get_lines(menu_float.buf, 0, -1, false)
    local subagent_row = nil
    for i, line in ipairs(menu_lines) do
      if line:find("Create subagent", 1, true) then
        subagent_row = i
        break
      end
    end
    assert(subagent_row ~= nil, "more menu must include Create subagent")
    vim.api.nvim_win_set_cursor(menu_float.win, { subagent_row, 0 })
    menu_float.confirm()

    local open_floats = ui.floats.active_floats()
    assert(#open_floats == 1, "Create subagent menu item must open creation float")
    assert(helpers.buf_text(open_floats[1].buf):find("Spawn Subagent", 1, true))
    open_floats[1].close()
  end)
end)

test("max_depth accepts depth within cap and rejects spawns exceeding max_depth", function()
  helpers.with_workspace("subagent-limit-depth", function(ctx)
    local ws = ctx.ws
    local cur_ws = { mode = "current" }

    local r1, err1 = subagents.spawn(
      { goal = "depth one", workspace = cur_ws },
      { source_workspace_id = ws.id }
    )
    assert(r1 ~= nil and err1 == nil and r1.depth == 1)
    wait_status(r1.run_id, "completed")

    local r2, err2 = subagents.spawn({ goal = "depth two", workspace = cur_ws }, {
      source_workspace_id = ws.id,
      parent_run_id = r1.run_id,
    })
    assert(r2 ~= nil and err2 == nil and r2.depth == 2)
    wait_status(r2.run_id, "completed")

    local r3, err3 = subagents.spawn({ goal = "depth three via parent", workspace = cur_ws }, {
      source_workspace_id = ws.id,
      parent_run_id = r2.run_id,
    })
    assert(r3 == nil and type(err3) == "string" and err3:find("max_depth_exceeded", 1, true))

    local r_explicit_ok, err_ok = subagents.spawn(
      { goal = "explicit depth 2", workspace = cur_ws },
      {
        source_workspace_id = ws.id,
        depth = 2,
      }
    )
    assert(r_explicit_ok ~= nil and err_ok == nil and r_explicit_ok.depth == 2)
    wait_status(r_explicit_ok.run_id, "completed")

    local r_explicit_bad, err_bad = subagents.spawn(
      { goal = "explicit depth 3", workspace = cur_ws },
      {
        source_workspace_id = ws.id,
        depth = 3,
      }
    )
    assert(
      r_explicit_bad == nil
        and type(err_bad) == "string"
        and err_bad:find("max_depth_exceeded", 1, true)
    )
  end)
end)

test("max_spawns_per_thread enforces cumulative cap isolated per parent thread", function()
  helpers.with_workspace("subagent-limit-spawns-per-thread", function(ctx)
    local ws = ctx.ws
    local cur_ws = { mode = "current" }
    subagents.setup({ max_spawns_per_thread = 2 })

    local a1, err_a1 = subagents.spawn(
      { goal = "thread A first", workspace = cur_ws },
      { source_workspace_id = ws.id, parent_thread_id = "th-cap-a" }
    )
    assert(a1 ~= nil and err_a1 == nil)
    wait_status(a1.run_id, "completed")

    local a2, err_a2 = subagents.spawn(
      { goal = "thread A second", workspace = cur_ws },
      { source_workspace_id = ws.id, parent_thread_id = "th-cap-a" }
    )
    assert(a2 ~= nil and err_a2 == nil)
    wait_status(a2.run_id, "completed")

    local a3, err_a3 = subagents.spawn(
      { goal = "thread A third exceeds cap", workspace = cur_ws },
      { source_workspace_id = ws.id, parent_thread_id = "th-cap-a" }
    )
    assert(
      a3 == nil
        and type(err_a3) == "string"
        and err_a3:find("max_spawns_per_thread_exceeded", 1, true)
    )

    local b1, err_b1 = subagents.spawn(
      { goal = "thread B isolated", workspace = cur_ws },
      { source_workspace_id = ws.id, parent_thread_id = "th-cap-b" }
    )
    assert(b1 ~= nil and err_b1 == nil)
    wait_status(b1.run_id, "completed")
  end)
end)

test(
  "max_concurrency queues overflow runs in FIFO order and promotes on terminal transition",
  function()
    helpers.with_workspace("subagent-limit-concurrency", function(ctx)
      local ws = ctx.ws
      local cur_ws = { mode = "current" }
      subagents.setup({ max_concurrency = 1 })

      local events_by_run = {}
      local unsub = subagents.on_event(function(ev)
        if ev.type == "run_status" then
          events_by_run[ev.run_id] = events_by_run[ev.run_id] or {}
          table.insert(events_by_run[ev.run_id], ev.status)
        end
      end)

      local r1 = assert(
        subagents.spawn(
          { goal = "HOLD:slot-1", workspace = cur_ws },
          { source_workspace_id = ws.id }
        )
      )
      local r2 = assert(
        subagents.spawn(
          { goal = "HOLD:slot-2", workspace = cur_ws },
          { source_workspace_id = ws.id }
        )
      )
      local r3 = assert(
        subagents.spawn(
          { goal = "HOLD:slot-3", workspace = cur_ws },
          { source_workspace_id = ws.id }
        )
      )
      local r4 = assert(
        subagents.spawn(
          { goal = "fifo-final-4", workspace = cur_ws },
          { source_workspace_id = ws.id }
        )
      )

      assert(subagents.status(r1.run_id) == "running")
      assert(subagents.status(r2.run_id) == "queued")
      assert(subagents.status(r3.run_id) == "queued")
      assert(subagents.status(r4.run_id) == "queued")
      assert(vim.deep_equal(events_by_run[r2.run_id], { "queued" }))
      assert(vim.deep_equal(events_by_run[r3.run_id], { "queued" }))
      assert(vim.deep_equal(events_by_run[r4.run_id], { "queued" }))

      local stopped_q, stop_q_err = subagents.stop(r3.run_id)
      assert(stopped_q == true and stop_q_err == nil)
      assert(subagents.status(r3.run_id) == "cancelled")
      assert(vim.deep_equal(events_by_run[r3.run_id], { "queued", "cancelled" }))
      assert(subagents.status(r1.run_id) == "running")
      assert(subagents.status(r2.run_id) == "queued")

      assert(subagents.stop(r1.run_id))
      wait_status(r2.run_id, "running")
      assert(subagents.status(r4.run_id) == "queued")

      assert(subagents.stop(r2.run_id))
      wait_status(r4.run_id, "completed")
      unsub()

      assert(vim.deep_equal(events_by_run[r2.run_id], { "queued", "running", "cancelled" }))
      assert(vim.deep_equal(events_by_run[r4.run_id], { "queued", "running", "completed" }))
      assert(
        subagents.result(r4.run_id).summary:find("echo:Role: worker\nGoal: fifo-final-4", 1, true)
      )
      assert(#subagents.active_runs(ws.id) == 0)
    end)
  end
)

test(
  "run_result enqueues into parent queue.system without LLM calls and marks orphan runs",
  function()
    helpers.with_workspace("subagent-run-result-system", function(ctx)
      local ws = ctx.ws
      local parent = assert(thread.create({ ws_id = ws.id, title = "Parent" }))
      assert(parent.backend_session_id == nil and #parent.queue.system == 0)

      local run1, err1 = subagents.spawn({
        goal = "EDIT:sub_out.txt:hello subagent",
        dedupe_key = "sub-key-1",
      }, {
        source_workspace_id = ws.id,
        parent_thread_id = parent.id,
      })
      assert(run1 ~= nil, tostring(err1))
      wait_status(run1.run_id, "completed")
      assert(subagents.get(run1.run_id).orphaned == nil)

      assert(parent.backend_session_id == nil and parent.status == "idle" and #parent.messages == 0)
      assert(#parent.queue.system == 1)
      local item1 = parent.queue.system[1]
      assert(item1.id == "s1" and item1.lane == "system" and item1.kind == "run_result")
      assert(item1.source.domain == "subagents" and item1.source.run_id == run1.run_id)
      assert(item1.dedupe_key == "sub-key-1" and item1.delivered == false)
      assert(vim.tbl_contains(item1.evidence, "sub_out.txt"))

      local run2, err2 = subagents.spawn({
        goal = "fallback dedupe run",
      }, {
        source_workspace_id = ws.id,
        parent_thread_id = parent.id,
      })
      assert(run2 ~= nil, tostring(err2))
      wait_status(run2.run_id, "completed")

      assert(#parent.queue.system == 2)
      assert(parent.queue.system[2].dedupe_key == "run_result:" .. run2.run_id)
      assert(parent.backend_session_id == nil)

      local orphan_run, err3 = subagents.spawn({
        goal = "orphaned parent run",
      }, {
        source_workspace_id = ws.id,
        parent_thread_id = "th-missing-parent",
      })
      assert(orphan_run ~= nil, tostring(err3))
      wait_status(orphan_run.run_id, "completed")
      assert(subagents.get(orphan_run.run_id).orphaned == true)
      assert(#parent.queue.system == 2)

      assert(thread.send(parent.id, "consume results"))
      assert(vim.wait(4000, function()
        return parent.status == "idle" and #parent.messages == 2
      end))
      assert(
        parent.messages[1].text:find('^<pide%-system%-updates version="1">\npide%-system%-keys: ')
      )
      assert(parent.messages[1].text:find('"sub-key-1"', 1, true))
      assert(parent.messages[1].text:find('"run_result:' .. run2.run_id .. '"', 1, true))
      assert(parent.queue.system[1].delivered == true)
      assert(type(parent.queue.system[1].delivered_at) == "number")
      assert(parent.queue.system[2].delivered == true)
      assert(type(parent.queue.system[2].delivered_at) == "number")
    end)
  end
)

test("synchronous spawn after terminal transition cannot jump ahead of queued FIFO runs", function()
  helpers.with_workspace("subagent-fifo-no-jump", function(ctx)
    local ws = ctx.ws
    local cur_ws = { mode = "current" }
    subagents.setup({ max_concurrency = 1 })

    local running_order = {}
    local unsub = subagents.on_event(function(ev)
      if ev.type == "run_status" and ev.status == "running" then
        table.insert(running_order, ev.run_id)
      end
    end)

    local r1 = assert(
      subagents.spawn({ goal = "HOLD:jump-1", workspace = cur_ws }, { source_workspace_id = ws.id })
    )
    local r2 = assert(
      subagents.spawn({ goal = "HOLD:jump-2", workspace = cur_ws }, { source_workspace_id = ws.id })
    )
    assert(subagents.status(r1.run_id) == "running")
    assert(subagents.status(r2.run_id) == "queued")

    -- Free the slot and immediately spawn r3 before the scheduled drain executes.
    assert(subagents.stop(r1.run_id))
    local r3 = assert(
      subagents.spawn({ goal = "fifo-jump-3", workspace = cur_ws }, { source_workspace_id = ws.id })
    )
    assert(
      subagents.status(r3.run_id) == "queued",
      "synchronous spawn must enqueue behind existing queued FIFO runs"
    )

    wait_status(r2.run_id, "running")
    assert(subagents.status(r3.run_id) == "queued")

    assert(subagents.stop(r2.run_id))
    wait_status(r3.run_id, "completed")
    unsub()

    assert(vim.deep_equal(running_order, { r1.run_id, r2.run_id, r3.run_id }))
    assert(
      subagents.result(r3.run_id).summary:find("echo:Role: worker\nGoal: fifo-jump-3", 1, true)
    )
    assert(#subagents.active_runs(ws.id) == 0)
  end)
end)

test("stop_all cancels running and queued runs without promoting queued entries", function()
  helpers.with_workspace("subagent-stop-all-queued", function(ctx)
    local ws = ctx.ws
    local cur_ws = { mode = "current" }
    subagents.setup({ max_concurrency = 1 })

    local started_queued = {}
    local unsub = subagents.on_event(function(ev)
      if ev.type == "run_status" and ev.status == "running" then
        started_queued[ev.run_id] = true
      end
    end)

    local r1 = assert(
      subagents.spawn({ goal = "HOLD:all-1", workspace = cur_ws }, { source_workspace_id = ws.id })
    )
    local r2 = assert(
      subagents.spawn({ goal = "HOLD:all-2", workspace = cur_ws }, { source_workspace_id = ws.id })
    )
    local r3 = assert(
      subagents.spawn({ goal = "HOLD:all-3", workspace = cur_ws }, { source_workspace_id = ws.id })
    )
    assert(subagents.status(r1.run_id) == "running")
    assert(subagents.status(r2.run_id) == "queued" and subagents.status(r3.run_id) == "queued")

    local count = subagents.stop_all({ ws_id = ws.id })
    vim.wait(100, function()
      return false
    end, 10)
    unsub()

    assert(count == 3)
    assert(subagents.status(r1.run_id) == "cancelled")
    assert(subagents.status(r2.run_id) == "cancelled")
    assert(subagents.status(r3.run_id) == "cancelled")
    assert(not started_queued[r2.run_id] and not started_queued[r3.run_id])
    assert(#subagents.active_runs(ws.id) == 0)
  end)
end)

test("VimLeavePre flushes state before notifying and leaves detached runs running", function()
  helpers.with_workspace("subagent-vim-leave", function(ctx)
    local ws = ctx.ws
    local run = assert(
      subagents.spawn(
        { goal = "HOLD:leave-detached", role = "reviewer", workspace = { mode = "current" } },
        { source_workspace_id = ws.id }
      )
    )
    assert(subagents.status(run.run_id) == "running")
    assert(type(run.pid) == "number" and process.is_pid_alive(run.pid))

    local order = {}
    local flush_active_count = 0
    local unsub_flush = subagents.on_flush(function(active)
      flush_active_count = #active
      table.insert(order, "flush")
    end)

    local notices = {}
    vim.notify = function(msg, level)
      if level == vim.log.levels.WARN then
        table.insert(order, "notify")
        table.insert(notices, tostring(msg))
      end
    end

    assert(ws.store:write_json_debounced("leave-flush.json", { persisted = true }, 5000))
    assert(vim.fn.filereadable(ws.root .. "/.pide/leave-flush.json") == 0)

    vim.api.nvim_exec_autocmds("VimLeavePre", {})
    unsub_flush()

    assert(flush_active_count == 1)
    assert(#order >= 2 and order[1] == "flush" and order[2] == "notify")
    assert(vim.fn.filereadable(ws.root .. "/.pide/leave-flush.json") == 1)
    local flushed = vim.json.decode(helpers.read_file(ws.root .. "/.pide/leave-flush.json"))
    assert(flushed.persisted == true)

    assert(subagents.status(run.run_id) == "running")
    assert(process.is_pid_alive(run.pid))

    assert(#notices >= 1)
    local notice = notices[1]
    assert(notice:find(run.run_id, 1, true))
    assert(notice:find("reviewer", 1, true))
    assert(notice:find(ws.id, 1, true))
    assert(notice:find(run.session_file, 1, true))
    assert(notice:find("read-only", 1, true))

    assert(subagents.stop(run.run_id))
    assert(subagents.format_leave_notice() == nil)

    subagents.reset()
    local ok_group = pcall(vim.api.nvim_get_autocmds, { group = "PideSubagentsLeave" })
    assert(not ok_group, "reset must clear PideSubagentsLeave augroup")
  end)
end)

test(
  "on_flush runs before ws.store closes even when workspace opened prior to subagents.reset/setup",
  function()
    helpers.with_workspace("subagent-flush-before-close", function(ctx)
      local ws = ctx.ws

      -- Re-register PideSubagentsLeave after PideStorageLeave already exists for ws.
      subagents.reset()
      subagents.setup()

      local run = assert(
        subagents.spawn(
          { goal = "HOLD:before-close", role = "worker", workspace = { mode = "current" } },
          { source_workspace_id = ws.id }
        )
      )
      assert(subagents.status(run.run_id) == "running")

      local flush_calls = 0
      local store_closed_during_flush = nil
      local write_ok = nil
      local unsub_flush = subagents.on_flush(function(active)
        flush_calls = flush_calls + 1
        store_closed_during_flush = ws.store.closed
        write_ok = ws.store:write_json("flush-before-close.json", { active = #active })
      end)

      local notices = {}
      vim.notify = function(msg, level)
        if level == vim.log.levels.WARN then
          table.insert(notices, tostring(msg))
        end
      end

      vim.api.nvim_exec_autocmds("VimLeavePre", {})
      unsub_flush()

      assert(flush_calls == 1, "on_flush must run once idempotently across close hook + leave")
      assert(
        store_closed_during_flush == false,
        "on_flush must execute before PideStorageLeave closes ws.store"
      )
      assert(write_ok == true, "on_flush write into ws.store must succeed before close")
      assert(ws.store.closed == true, "PideStorageLeave must close ws.store during VimLeavePre")

      local persisted =
        vim.json.decode(helpers.read_file(ws.root .. "/.pide/flush-before-close.json"))
      assert(persisted.active == 1)
      assert(#notices >= 1 and notices[1]:find(run.run_id, 1, true) ~= nil)
      assert(subagents.status(run.run_id) == "running")

      assert(subagents.stop(run.run_id))
    end)
  end
)

test(
  "cancelled and budget_exhausted run_result enqueue into parent queue.system without LLM calls",
  function()
    helpers.with_workspace({
      prefix = "subagent-non-completed-system",
      reply_rules = {
        rules = {
          {
            contains = "budget turns parent task",
            turns = {
              { reply = "step 1", delay_ms = 20 },
              { reply = "step 2", delay_ms = 350 },
            },
          },
          { contains = "[pide budget limit reached]", reply = "partial budget summary" },
        },
      },
    }, function(ctx)
      local ws = ctx.ws
      local parent = assert(thread.create({ ws_id = ws.id, title = "Parent Non-Completed" }))
      assert(parent.backend_session_id == nil and #parent.queue.system == 0)

      local cancel_run, err1 = subagents.spawn({
        goal = "HOLD:cancel-parent-system",
        dedupe_key = "sub-cancelled-1",
      }, {
        source_workspace_id = ws.id,
        parent_thread_id = parent.id,
      })
      assert(cancel_run ~= nil, tostring(err1))
      local ok_stop, stop_err = subagents.stop(cancel_run.run_id)
      assert(ok_stop == true and stop_err == nil)
      wait_status(cancel_run.run_id, "cancelled")

      assert(parent.backend_session_id == nil and parent.status == "idle" and #parent.messages == 0)
      assert(#parent.queue.system == 1)
      local cancel_item = parent.queue.system[1]
      assert(cancel_item.kind == "run_result" and cancel_item.dedupe_key == "sub-cancelled-1")
      assert(
        cancel_item.source.domain == "subagents" and cancel_item.source.run_id == cancel_run.run_id
      )
      assert(cancel_item.text:find("^status=cancelled") ~= nil)
      assert(cancel_item.partial == nil and cancel_item.delivered == false)

      local budget_run, err2 = subagents.spawn({
        goal = "budget turns parent task",
        dedupe_key = "sub-budget-1",
      }, {
        source_workspace_id = ws.id,
        parent_thread_id = parent.id,
        budget = { max_turns = 1, summary_timeout_ms = 3000 },
      })
      assert(budget_run ~= nil, tostring(err2))
      wait_status(budget_run.run_id, "budget_exhausted")

      assert(parent.backend_session_id == nil and parent.status == "idle" and #parent.messages == 0)
      assert(#parent.queue.system == 2)
      local budget_item = parent.queue.system[2]
      assert(budget_item.kind == "run_result" and budget_item.dedupe_key == "sub-budget-1")
      assert(
        budget_item.source.domain == "subagents" and budget_item.source.run_id == budget_run.run_id
      )
      assert(budget_item.text:find("^status=budget_exhausted\npartial budget summary") ~= nil)
      assert(budget_item.partial == true and budget_item.delivered == false)
    end)
  end
)

local function create_branched_thread(ws, title, entry_lineage)
  local sessions_dir = ws.root .. "/.pide/sessions"
  vim.fn.mkdir(sessions_dir, "p")
  local sid = "99999999-aaaa-bbbb-cccc-dddddddddddd"
  local session_path = sessions_dir .. "/2026-04-04T00-00-00Z_" .. sid .. ".jsonl"
  vim.fn.writefile({
    vim.json.encode({ type = "session", version = 3, id = sid, cwd = ws.root }),
    vim.json.encode({
      type = "message",
      id = "e1",
      parentId = vim.NIL,
      message = { role = "user", content = { { type = "text", text = "shared root spec" } } },
    }),
    vim.json.encode({
      type = "message",
      id = "e2",
      parentId = "e1",
      message = {
        role = "assistant",
        content = { { type = "text", text = "root options A and B" } },
      },
    }),
    vim.json.encode({
      type = "message",
      id = "e3a",
      parentId = "e2",
      message = { role = "user", content = { { type = "text", text = "explore branch A" } } },
    }),
    vim.json.encode({
      type = "message",
      id = "e4a",
      parentId = "e3a",
      message = {
        role = "assistant",
        content = { { type = "text", text = "branch A conclusion: use tree-sitter" } },
      },
    }),
    vim.json.encode({
      type = "label",
      id = "la",
      parentId = "e4a",
      targetId = "e4a",
      label = "branch-a",
    }),
    vim.json.encode({
      type = "message",
      id = "e3b",
      parentId = "e2",
      message = { role = "user", content = { { type = "text", text = "explore branch B" } } },
    }),
    vim.json.encode({
      type = "message",
      id = "e4b",
      parentId = "e3b",
      message = {
        role = "assistant",
        content = { { type = "text", text = "branch B conclusion: use regex" } },
      },
    }),
    vim.json.encode({
      type = "label",
      id = "lb",
      parentId = "e4b",
      targetId = "e4b",
      label = "branch-b",
    }),
  }, session_path)

  return assert(thread.create({
    ws_id = ws.id,
    title = title or "BranchedResearch",
    backend_session_id = sid,
    session_file = session_path,
    leaf_entry_id = "e4b",
    entry_lineage = entry_lineage,
  }))
end

local function create_merged_thread(ws)
  local merge = require("pide.merge")
  local th_a = assert(thread.create({
    ws_id = ws.id,
    title = "BranchAlpha",
    messages = {
      { role = "user", text = "Choose config format" },
      {
        role = "assistant",
        text = "Conclusion: use JSON for config storage (app.lua:1).",
      },
    },
  }))
  local th_b = assert(thread.create({
    ws_id = ws.id,
    title = "BranchBeta",
    messages = {
      { role = "user", text = "Choose config format" },
      {
        role = "assistant",
        text = "Conclusion: do not use JSON; use TOML instead (app.lua:2).",
      },
    },
  }))

  local conflict_summary = table.concat({
    "Merge summary (strategy: handoff, deterministic template).",
    "",
    "## 1. Common Prefix Reference",
    "- No shared common prefix across selected sources.",
    "",
    "## 2. Per-Source Suffix Conclusions & Evidence",
    "### BranchAlpha",
    "- Use JSON for config storage.",
    "### BranchBeta",
    "- Use TOML for config storage.",
    "",
    "## 3. Conflicts & Unresolved Items",
    "- Conflict 1 (config format) — pending user decision / 待裁决",
    "  - Source A conclusion (BranchAlpha): use JSON for config storage",
    "  - Source B conclusion (BranchBeta): use TOML instead",
    "  - Evidence paths: app.lua:1, app.lua:2",
  }, "\n")

  local merged, merge_err = merge.merge_threads({
    source_ids = { th_a.id, th_b.id },
    target_ws_id = ws.id,
    summary_text = conflict_summary,
    skip_pi_summary = true,
    open_tab = false,
    silent = true,
  })
  assert(merged ~= nil and merge_err == nil, tostring(merge_err))
  assert(merged.origin == "merge")
  return merged, th_a, th_b
end

local function pick_row_matching(picker, predicate, msg)
  local lines = vim.api.nvim_buf_get_lines(picker.buf, 0, -1, false)
  local target_row = nil
  for i, line in ipairs(lines) do
    if predicate(line) then
      target_row = i
      break
    end
  end
  assert(target_row ~= nil, msg)
  vim.api.nvim_win_set_cursor(picker.win, { target_row, 0 })
  picker.confirm()
end

test("Thread buffer s split-skill routes through open_subagent_create and spawns child", function()
  helpers.with_workspace("subagent-split-skill-buf", function(ctx)
    local ws = ctx.ws
    local parent = assert(thread.create({
      ws_id = ws.id,
      title = "SkillParent",
      messages = {
        { role = "user", entry_id = "u-1", text = "Design auth module" },
        { role = "assistant", entry_id = "a-1", text = "Split token parser and tests" },
      },
      leaf_entry_id = "a-1",
    }))
    assert(ui.open_thread(parent.id))
    ui.buffers.set_composer_text(parent.id, "Implement token parser skill")

    local routed = {}
    local orig_open = ui.open_subagent_create
    ui.open_subagent_create = function(opts)
      table.insert(routed, vim.deepcopy(opts))
      return orig_open(opts)
    end

    local ok, err = pcall(function()
      local layout = assert(ui.current_thread_windows())
      vim.api.nvim_set_current_win(layout.twin)
      vim.api.nvim_feedkeys("s", "x", false)

      local form = assert(ui.floats.active_floats()[1])
      local st = form.get_state()
      assert(st.role == "worker" and st.context_mode == "fresh")
      assert(st.source_thread_id == parent.id and st.source_entry_id == "a-1")
      assert(st.goal == "Implement token parser skill")
      assert(form.set_field("skills", "token-parser"))
      assert(form.set_field("workspace", { mode = "current", ws_id = ws.id }))

      local res, submit_err = form.submit()
      assert(res ~= nil and submit_err == nil, tostring(submit_err))
      assert(res.thread.origin == "subagent" and res.thread.parent_id == parent.id)
      assert(res.thread.fork_entry_id == "a-1")
      assert(vim.deep_equal(res.task_package.skills, { "token-parser" }))
      wait_status(res.run.run_id, "completed")
      local prompt = read_first_user_prompt(res.run.session_file)
      assert(prompt:find("Source: thread=" .. parent.id, 1, true) ~= nil)
      assert(prompt:find("Split token parser and tests", 1, true) ~= nil)
      assert(#routed == 1 and routed[1].split_skill == true)
    end)

    ui.open_subagent_create = orig_open
    assert(ok, tostring(err))
  end)
end)

test("more menu s split-skill routes through open_subagent_create and spawns child", function()
  helpers.with_workspace("subagent-split-skill-menu", function(ctx)
    local ws = ctx.ws
    local parent = assert(thread.create({
      ws_id = ws.id,
      title = "SkillParentMenu",
      messages = {
        { role = "user", entry_id = "u-1", text = "Design auth module" },
        { role = "assistant", entry_id = "a-1", text = "Split token parser and tests" },
      },
      leaf_entry_id = "a-1",
    }))
    assert(ui.open_thread(parent.id))

    local routed = {}
    local orig_open = ui.open_subagent_create
    ui.open_subagent_create = function(opts)
      table.insert(routed, vim.deepcopy(opts))
      return orig_open(opts)
    end

    local ok, err = pcall(function()
      local layout = assert(ui.current_thread_windows())
      vim.api.nvim_set_current_win(layout.twin)
      local menu = assert(menus.open_more_menu(parent.id))
      assert(helpers.buf_text(menu.buf):find("[s] Split skill", 1, true) ~= nil)
      vim.api.nvim_feedkeys("s", "x", false)

      local form = assert(ui.floats.active_floats()[1])
      assert(form.get_state().source_thread_id == parent.id)
      assert(form.set_field("goal", "Write parser unit tests"))
      assert(form.set_field("workspace", { mode = "current", ws_id = ws.id }))
      local res, submit_err = form.submit()
      assert(res ~= nil and submit_err == nil, tostring(submit_err))
      assert(res.thread.origin == "subagent" and res.thread.parent_id == parent.id)
      wait_status(res.run.run_id, "completed")
      assert(#routed == 1 and routed[1].split_skill == true)
    end)

    ui.open_subagent_create = orig_open
    assert(ok, tostring(err))
  end)
end)

test("thread.list_branches enumerates active and non-active session branches", function()
  helpers.with_workspace("subagent-list-branches", function(ctx)
    local other = create_branched_thread(ctx.ws)
    local branches = assert(thread.list_branches(other.id))
    assert(#branches == 2)
    local by_id = {}
    for _, b in ipairs(branches) do
      by_id[b.entry_id] = b
    end
    assert(by_id.e4a ~= nil and by_id.e4a.label == "branch-a" and not by_id.e4a.is_active)
    assert(by_id.e4b ~= nil and by_id.e4b.label == "branch-b" and by_id.e4b.is_active)
  end)
end)

test("build_task_package extracts branch cutoff excerpt from another thread", function()
  helpers.with_workspace("subagent-branch-cutoff-pkg", function(ctx)
    local other = create_branched_thread(ctx.ws)
    local pkg, err = ui.build_task_package({
      goal = "Continue from branch A cutoff",
      source_thread_id = other.id,
      source_branch_leaf_id = "e4a",
      source_entry_id = "e3a",
    })
    assert(pkg ~= nil and err == nil, tostring(err))
    assert(pkg.source_thread_id == other.id)
    assert(pkg.source_branch_leaf_id == "e4a" and pkg.source_entry_id == "e3a")
    assert(pkg.source_ref ~= nil)
    assert(pkg.source_ref.excerpt:find("explore branch A", 1, true) ~= nil)
    assert(pkg.source_ref.excerpt:find("branch A conclusion", 1, true) == nil)
    assert(pkg.source_ref.excerpt:find("branch B", 1, true) == nil)
  end)
end)

test(
  "open_subagent_create Source Thread and Source Branch pickers attach selected branch context",
  function()
    helpers.with_workspace("subagent-source-pickers", function(ctx)
      local ws = ctx.ws
      local parent = assert(thread.create({ ws_id = ws.id, title = "ParentMain" }))
      local other = create_branched_thread(ws)

      local form = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        task = {
          goal = "Implement branch A prototype",
          workspace = { mode = "current", ws_id = ws.id },
        },
      }))

      vim.api.nvim_win_set_cursor(form.win, { form.field_rows.source_thread_id, 0 })
      form.edit_current()
      pick_row_matching(ui.floats.active_floats()[2], function(line)
        return line:find("BranchedResearch", 1, true) ~= nil
      end, "Source Thread picker must list other thread")
      assert(form.get_state().source_thread_id == other.id)

      vim.api.nvim_win_set_cursor(form.win, { form.field_rows.source_branch, 0 })
      form.edit_current()
      pick_row_matching(ui.floats.active_floats()[2], function(line)
        return line:find("e4a", 1, true) ~= nil and line:find("branch-a", 1, true) ~= nil
      end, "Source Branch picker must list non-active branch e4a")
      assert(form.get_state().source_branch_leaf_id == "e4a")

      local res, submit_err = form.submit()
      assert(res ~= nil and submit_err == nil, tostring(submit_err))
      assert(res.thread.parent_id == parent.id)
      assert(res.task_package.source_thread_id == other.id)
      assert(res.task_package.source_branch_leaf_id == "e4a")
      assert(res.task_package.source_ref.excerpt:find("use tree-sitter", 1, true) ~= nil)
      assert(res.task_package.source_ref.excerpt:find("use regex", 1, true) == nil)
      local has_att = false
      for _, att in ipairs(res.task_package.attachments or {}) do
        if att.kind == "thread_branch" and att.id == other.id .. "@e4a" then
          has_att = true
          break
        end
      end
      assert(has_att, "task package must include thread_branch attachment for picked branch")

      wait_status(res.run.run_id, "completed")
      local sent = read_first_user_prompt(res.run.session_file)
      assert(sent:find("Source: thread=" .. other.id, 1, true) ~= nil)
      assert(sent:find("branch=e4a", 1, true) ~= nil)
      assert(sent:find("use tree-sitter", 1, true) ~= nil)
      assert(sent:find("use regex", 1, true) == nil)
      assert(sent:find("kind=thread_branch", 1, true) ~= nil)
    end)
  end
)

test("extension_ui_request classifies notifications vs dialogs with fail-closed default", function()
  local methods = { "notify", "setStatus", "setWidget", "setTitle", "set_editor_text" }
  for _, method in ipairs(methods) do
    local info = subagents.classify_ui_request({ id = "n-1", method = method, message = "ok" })
    assert(info.category == "notification" and info.blocking == false)
    assert(info.expects_response == false)

    local eval = subagents.evaluate_ui_request({
      id = "n-1",
      method = method,
      message = "git push status notice",
    })
    assert(eval.category == "notification" and eval.action == "notification")
    assert(eval.high_risk == false and eval.reply == nil)
  end

  local flagged_info = subagents.classify_ui_request({
    id = "n-flag",
    method = "notify",
    message = "one-way notification",
    expectsResponse = true,
  })
  assert(flagged_info.category == "notification" and flagged_info.expects_response == false)

  local flagged_eval = subagents.evaluate_ui_request({
    id = "n-flag",
    method = "notify",
    message = "one-way notification",
    expectsResponse = true,
  })
  assert(flagged_eval.action == "notification" and flagged_eval.reply == nil)

  for _, method in ipairs({ "confirm", "select", "input", "editor" }) do
    local info = subagents.classify_ui_request({ id = "d-1", method = method })
    assert(info.category == "dialog" and info.blocking == true and info.expects_response == true)
  end

  local confirm_eval = subagents.evaluate_ui_request({
    id = "d-confirm",
    method = "confirm",
    title = "Apply standard formatting?",
  })
  assert(confirm_eval.action == "auto_respond" and confirm_eval.high_risk == false)
  assert(vim.deep_equal(confirm_eval.reply, { cancelled = true }))

  local select_eval = subagents.evaluate_ui_request({
    id = "d-select",
    method = "select",
    title = "Pick output layout",
    options = { "Force push branch", "compact", "verbose" },
  })
  assert(select_eval.action == "auto_respond" and select_eval.high_risk == false)
  assert(vim.deep_equal(select_eval.reply, { cancelled = true }))

  local all_bad_select = subagents.evaluate_ui_request({
    id = "d-select-risk",
    method = "select",
    title = "Pick action",
    options = { "git push --force", "rm -rf build" },
  })
  assert(all_bad_select.action == "confirm_required" and all_bad_select.high_risk == true)
  assert(all_bad_select.reply == nil)

  local input_eval = subagents.evaluate_ui_request({
    id = "d-input",
    method = "input",
    title = "Module name",
    placeholder = "utils",
  })
  assert(input_eval.action == "auto_respond" and input_eval.high_risk == false)
  assert(vim.deep_equal(input_eval.reply, { cancelled = true }))

  local editor_eval = subagents.evaluate_ui_request({
    id = "d-editor",
    method = "editor",
    title = "Draft summary",
    default = "draft body",
  })
  assert(editor_eval.action == "auto_respond" and editor_eval.high_risk == false)
  assert(vim.deep_equal(editor_eval.reply, { cancelled = true }))

  local unknown_eval = subagents.evaluate_ui_request({ id = "u-1", method = "custom_noop" })
  assert(unknown_eval.category == "unknown" and unknown_eval.action == "ignore")
end)

test(
  "is_high_risk_ui_request detects English, Chinese, and flag-marked irreversible operations",
  function()
    local high_risk_samples = {
      { method = "confirm", title = "Continue?", irreversible = true },
      { method = "confirm", title = "Continue?", risk = "high" },
      { method = "confirm", title = "Continue?", destructive = true },
      { method = "confirm", title = "Continue?", requires_confirmation = true },
      { method = "confirm", title = "Run git push to origin/main?" },
      { method = "confirm", title = "Force push branch?" },
      { method = "confirm", title = "Push changes to remote?" },
      { method = "confirm", title = "Execute git reset --hard HEAD~1?" },
      { method = "confirm", title = "Run git clean -fd?" },
      { method = "confirm", title = "Run rm -rf dist/?" },
      { method = "confirm", title = "Run kubectl delete pod api-0?" },
      { method = "confirm", title = "Run terraform destroy on prod?" },
      { method = "confirm", title = "Delete branch feat/old?" },
      { method = "confirm", title = "Delete remote tag v1.0?" },
      { method = "confirm", title = "Delete files in dist/?" },
      { method = "confirm", message = "DROP TABLE sessions;" },
      { method = "confirm", message = "DROP SCHEMA public;" },
      { method = "confirm", message = "DROP INDEX idx_users;" },
      { method = "confirm", title = "Publish package v2.0?" },
      { method = "confirm", title = "Deploy to production?" },
      { method = "confirm", title = "Create PR for branch?" },
      { method = "confirm", title = "Authorize side workspace?" },
      { method = "confirm", title = "Overwrite existing config?" },
      { method = "input", title = "Enter API credentials" },
      { method = "input", title = "Enter deploy secret" },
      { method = "input", title = "Provide GitHub token" },
      { method = "input", title = "Provide api_token" },
      { method = "confirm", title = "确认推送到远端分支？" },
      { method = "confirm", title = "确认强推 main 分支？" },
      { method = "confirm", title = "确认删除旧构建目录？" },
      { method = "confirm", title = "确认删分支 feat/legacy？" },
      { method = "confirm", title = "确认清空缓存数据？" },
      { method = "confirm", title = "确认覆盖已有配置文件？" },
      { method = "confirm", title = "确认发布新版本包？" },
      { method = "confirm", title = "确认部署到生产环境？" },
      { method = "confirm", title = "此操作不可逆，是否继续？" },
      { method = "confirm", title = "高危操作确认" },
      { method = "confirm", title = "确认创建PR？" },
      { method = "confirm", title = "确认提交PR？" },
      { method = "confirm", title = "确认合并PR？" },
      { method = "input", title = "请输入访问凭据" },
      { method = "input", title = "请输入部署密钥" },
    }
    for _, sample in ipairs(high_risk_samples) do
      local risky, reason = subagents.is_high_risk_ui_request(sample)
      assert(
        risky == true and type(reason) == "string",
        "expected high risk for " .. tostring(sample.title or sample.message)
      )
    end

    local benign_samples = {
      { method = "confirm", title = "Apply standard formatting?" },
      { method = "select", title = "Choose output layout", options = { "compact", "verbose" } },
      { method = "input", title = "Max tokens?" },
      { method = "confirm", title = "Drop unused imports?" },
      { method = "confirm", title = "Push helper down?" },
      { method = "input", title = "输入辅助模块名称" },
      { method = "confirm", title = "是否应用代码格式化？" },
    }
    for _, sample in ipairs(benign_samples) do
      local risky = subagents.is_high_risk_ui_request(sample)
      assert(risky == false, "expected benign for " .. tostring(sample.title))
    end
  end
)

test(
  "is_high_risk_ui_request separates coverage, delete help, and PR view from destructive actions",
  function()
    local pairs_en_zh = {
      {
        benign = { method = "confirm", title = "Check test coverage report?" },
        risky = { method = "confirm", title = "Overwrite file src/app.lua?" },
      },
      {
        benign = { method = "confirm", title = "查看测试覆盖率报告？" },
        risky = { method = "confirm", title = "确认覆盖文件 src/app.lua？" },
      },
      {
        benign = { method = "confirm", title = "Show delete button help?" },
        risky = { method = "confirm", title = "Actually delete dist/?" },
      },
      {
        benign = { method = "confirm", title = "查看删除按钮帮助" },
        risky = { method = "confirm", title = "实际删除 dist/ 目录？" },
      },
      {
        benign = { method = "confirm", title = "View PR summary?" },
        risky = { method = "confirm", title = "Create PR for branch?" },
      },
      {
        benign = { method = "confirm", title = "View pull request summary?" },
        risky = { method = "confirm", title = "Create pull request for branch?" },
      },
      {
        benign = { method = "confirm", title = "查看 PR 摘要" },
        risky = { method = "confirm", title = "创建 PR？" },
      },
      {
        benign = { method = "confirm", title = "test coverage" },
        risky = { method = "confirm", title = "Overwrite docs/README.md?" },
      },
      {
        benign = { method = "confirm", title = "覆盖率" },
        risky = { method = "confirm", title = "Overwrite style.css?" },
      },
      {
        benign = { method = "confirm", title = "delete button help" },
        risky = { method = "confirm", title = "Overwrite guide.md?" },
      },
      {
        benign = { method = "confirm", title = "删除按钮帮助" },
        risky = { method = "confirm", title = "Overwrite key file?" },
      },
      {
        benign = { method = "confirm", title = "view PR summary" },
        risky = { method = "confirm", title = "Delete docs/api.md?" },
      },
      {
        benign = { method = "confirm", title = "show delete documentation" },
        risky = { method = "confirm", title = "Delete documentation files?" },
      },
      {
        benign = { method = "confirm", title = "查看删除文档" },
        risky = { method = "confirm", title = "Delete key from keystore?" },
      },
      {
        benign = { method = "confirm", title = "显示删除帮助" },
        risky = { method = "confirm", title = "确认删除文档 README.md？" },
      },
      {
        benign = { method = "confirm", title = "阅读删除说明" },
        risky = { method = "confirm", title = "删除标签 v1.0？" },
      },
    }
    for _, pair in ipairs(pairs_en_zh) do
      assert(
        subagents.is_high_risk_ui_request(pair.benign) == false,
        "expected benign: " .. tostring(pair.benign.title)
      )
      local benign_eval = subagents.evaluate_ui_request(pair.benign)
      assert(benign_eval.action == "auto_respond")
      assert(vim.deep_equal(benign_eval.reply, { cancelled = true }))

      local is_risky, reason = subagents.is_high_risk_ui_request(pair.risky)
      assert(
        is_risky == true and type(reason) == "string",
        "expected high risk: " .. tostring(pair.risky.title)
      )
      local risky_eval = subagents.evaluate_ui_request(pair.risky)
      assert(risky_eval.action == "confirm_required" and risky_eval.reply == nil)
    end

    local flagged_benign = {
      method = "confirm",
      title = "View PR summary?",
      irreversible = true,
    }
    local flagged_risky, flagged_reason = subagents.is_high_risk_ui_request(flagged_benign)
    assert(flagged_risky == true and flagged_reason == "flag:irreversible")

    local flagged_zh = {
      method = "confirm",
      title = "查看测试覆盖率",
      risk = "high",
    }
    local zh_risky, zh_reason = subagents.is_high_risk_ui_request(flagged_zh)
    assert(zh_risky == true and zh_reason == "flag:risk=high")

    local ambiguous_side_effect = {
      method = "confirm",
      title = "View PR summary and overwrite config if needed?",
    }
    assert(subagents.is_high_risk_ui_request(ambiguous_side_effect) == true)
  end
)

test(
  "subagent prompt encodes autonomy policy and cancels non-high-risk dialogs fail-closed",
  function()
    helpers.with_workspace("subagent-autonomy-reversible", function(ctx)
      local ws = ctx.ws
      local parent = assert(thread.create({ ws_id = ws.id, title = "AutonomyParent" }))

      local run_events = {}
      local thread_events = {}
      local unsub_run = subagents.on_event(function(ev)
        table.insert(run_events, ev)
      end)
      local unsub_th = thread.on_event(function(ev)
        table.insert(thread_events, ev)
      end)

      local run, err = subagents.spawn({
        goal = "UI_DIALOG:mixed",
        workspace = { mode = "current" },
      }, {
        source_workspace_id = ws.id,
        execution_workspace_id = ws.id,
        parent_thread_id = parent.id,
      })
      assert(run ~= nil, tostring(err))
      local child = assert(thread.adopt_run(run.run_id, {
        parent_thread_id = parent.id,
        execution_workspace_id = ws.id,
      }))

      wait_status(run.run_id, "completed")
      unsub_run()
      unsub_th()

      local prompt = assert(read_first_user_prompt(run.session_file))
      assert(prompt:find("Autonomy Policy:", 1, true), "prompt must include Autonomy Policy")
      assert(
        prompt:find("reversible", 1, true) and prompt:find("rationale", 1, true),
        "prompt must instruct reversible autonomy with rationale"
      )
      assert(
        prompt:find("explicit user confirmation", 1, true),
        "prompt must instruct stopping only for irreversible/high-risk confirmation"
      )

      local res = assert(subagents.result(run.run_id))
      assert(res.summary == "mixed:select:cancelled,confirm:cancelled")
      assert(run.pending_ui_request == nil)
      assert(type(run.autonomous_decisions) == "table" and #run.autonomous_decisions == 2)

      local d1, d2 = run.autonomous_decisions[1], run.autonomous_decisions[2]
      assert(
        d1.id == "ui-dlg-1"
          and d1.method == "select"
          and d1.title == "Choose output layout"
          and vim.deep_equal(d1.response, { cancelled = true })
          and type(d1.reason) == "string"
          and d1.reason ~= ""
          and type(d1.timestamp) == "number"
      )
      assert(
        d2.id == "ui-dlg-2"
          and d2.method == "confirm"
          and d2.title == "Apply standard code formatting?"
          and vim.deep_equal(d2.response, { cancelled = true })
          and type(d2.reason) == "string"
          and d2.reason ~= ""
          and type(d2.timestamp) == "number"
      )

      local saw_notif, saw_decision, saw_confirm = 0, 0, 0
      for _, ev in ipairs(run_events) do
        if ev.run_id == run.run_id then
          if ev.type == "run_notification" then
            saw_notif = saw_notif + 1
          elseif ev.type == "run_autonomous_decision" then
            saw_decision = saw_decision + 1
          elseif ev.type == "run_needs_confirmation" then
            saw_confirm = saw_confirm + 1
          end
        end
      end
      assert(saw_notif == 2 and saw_decision == 2 and saw_confirm == 0)

      for _, ev in ipairs(thread_events) do
        if ev.thread_id == child.id then
          assert(ev.type ~= "needs_input", "non-high-risk dialogs must never set child needs_input")
          assert(
            not (ev.type == "status_changed" and ev.status == "needs_input"),
            "child thread status must never become needs_input on non-high-risk dialogs"
          )
        end
      end
      assert(child.pending_ui_request == nil)
    end)
  end
)

test(
  "switching Source Thread/Branch updates entry_lineage without cross-thread fork_entry_id",
  function()
    helpers.with_workspace("subagent-lineage-switch", function(ctx)
      local ws = ctx.ws
      local parent = assert(thread.create({
        ws_id = ws.id,
        title = "ParentSource",
        messages = {
          { role = "user", entry_id = "p1", text = "parent seed" },
        },
        leaf_entry_id = "p1",
      }))
      local other_lineage = { { thread_id = "ancestor-1", entry_id = "anc-1" } }
      local other = create_branched_thread(ws, "BranchedResearch", other_lineage)

      local cross_form = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_thread_id = parent.id,
        source_entry_id = "p1",
        entry_lineage = { { thread_id = parent.id, entry_id = "p1" } },
        task = {
          goal = "Cross-thread branch work",
          source_thread_id = parent.id,
          source_entry_id = "p1",
          workspace = { mode = "current", ws_id = ws.id },
        },
      }))
      vim.api.nvim_win_set_cursor(cross_form.win, { cross_form.field_rows.source_thread_id, 0 })
      cross_form.edit_current()
      pick_row_matching(ui.floats.active_floats()[2], function(line)
        return line:find("BranchedResearch", 1, true) ~= nil
      end, "Source Thread picker must list BranchedResearch")
      vim.api.nvim_win_set_cursor(cross_form.win, { cross_form.field_rows.source_branch, 0 })
      cross_form.edit_current()
      pick_row_matching(ui.floats.active_floats()[2], function(line)
        return line:find("e4a", 1, true) ~= nil and line:find("branch-a", 1, true) ~= nil
      end, "Source Branch picker must list branch-a")

      local cross_res, cross_err = cross_form.submit()
      assert(cross_res ~= nil and cross_err == nil, tostring(cross_err))
      assert(cross_res.thread.parent_id == parent.id)
      assert(cross_res.thread.fork_entry_id == nil)
      assert(vim.deep_equal(cross_res.thread.entry_lineage, {
        { thread_id = "ancestor-1", entry_id = "anc-1" },
        { thread_id = other.id, entry_id = "e4a" },
      }))
      wait_status(cross_res.run.run_id, "completed")

      local same_form = assert(ui.open_subagent_create({
        parent_thread_id = other.id,
        source_thread_id = other.id,
        source_entry_id = "e3b",
        entry_lineage = {
          { thread_id = "ancestor-1", entry_id = "anc-1" },
          { thread_id = other.id, entry_id = "e3b" },
        },
        task = {
          goal = "Same-thread branch switch",
          source_thread_id = other.id,
          source_entry_id = "e3b",
          workspace = { mode = "current", ws_id = ws.id },
        },
      }))
      vim.api.nvim_win_set_cursor(same_form.win, { same_form.field_rows.source_branch, 0 })
      same_form.edit_current()
      pick_row_matching(ui.floats.active_floats()[2], function(line)
        return line:find("e4a", 1, true) ~= nil and line:find("branch-a", 1, true) ~= nil
      end, "Source Branch picker must list branch-a")

      local same_res, same_err = same_form.submit()
      assert(same_res ~= nil and same_err == nil, tostring(same_err))
      assert(same_res.thread.parent_id == other.id)
      assert(same_res.thread.fork_entry_id == "e4a")
      assert(vim.deep_equal(same_res.thread.entry_lineage, {
        { thread_id = "ancestor-1", entry_id = "anc-1" },
        { thread_id = other.id, entry_id = "e4a" },
      }))
      wait_status(same_res.run.run_id, "completed")
    end)
  end
)

test(
  "build_task_package extracts merged thread summary, lineage, and unresolved conflicts",
  function()
    helpers.with_workspace("subagent-merged-pkg", function(ctx)
      local merged, th_a, th_b = create_merged_thread(ctx.ws)
      local pkg, pkg_err = ui.build_task_package({
        goal = "Resolve config format trade-offs",
        source_thread_id = merged.id,
      })
      assert(pkg ~= nil and pkg_err == nil, tostring(pkg_err))
      local ref = assert(pkg.source_ref)
      assert(ref.is_merged == true and ref.thread_id == merged.id)
      assert(ref.strategy == "handoff")
      assert(vim.deep_equal(ref.parent_ids, { th_a.id, th_b.id }))
      assert(#(ref.lineage or {}) >= 2)
      assert(ref.merge_summary:find("Use JSON for config storage", 1, true) ~= nil)
      assert(#(ref.unresolved_conflicts or {}) == 1)
      assert(ref.unresolved_conflicts[1]:find("config format", 1, true) ~= nil)
      assert(ref.unresolved_conflicts[1]:find("use TOML instead", 1, true) ~= nil)
    end)
  end
)

test("open_subagent_create displays and sends merged thread context to subagent", function()
  helpers.with_workspace("subagent-merged-spawn", function(ctx)
    local ws = ctx.ws
    local merged, th_a, th_b = create_merged_thread(ws)

    local form = assert(ui.open_subagent_create({
      parent_thread_id = merged.id,
      task = {
        goal = "Draft config migration plan",
        workspace = { mode = "current", ws_id = ws.id },
      },
    }))
    local form_text = helpers.buf_text(form.buf)
    assert(form_text:find("merged(2 sources, 1 conflicts)", 1, true) ~= nil)

    local res, submit_err = form.submit()
    assert(res ~= nil and submit_err == nil, tostring(submit_err))
    assert(res.thread.parent_id == merged.id and res.thread.origin == "subagent")
    wait_status(res.run.run_id, "completed")

    local prompt = read_first_user_prompt(res.run.session_file)
    assert(prompt:find("merged=true", 1, true) ~= nil)
    assert(prompt:find("parents=" .. th_a.id .. "," .. th_b.id, 1, true) ~= nil)
    assert(prompt:find("Source Context (Merged Thread):", 1, true) ~= nil)
    assert(prompt:find("Lineage:", 1, true) ~= nil)
    assert(prompt:find("Merge Summary:", 1, true) ~= nil)
    assert(prompt:find("Unresolved Conflicts:", 1, true) ~= nil)
    assert(prompt:find("Conflict 1 (config format)", 1, true) ~= nil)
    assert(prompt:find("kind=thread_branch", 1, true) ~= nil)
  end)
end)

test("subagent non-high-risk input and editor dialogs default fail-closed to cancelled", function()
  helpers.with_workspace("subagent-autonomy-input-editor", function(ctx)
    local ws = ctx.ws

    local input_run, ierr = subagents.spawn({
      goal = "UI_DIALOG:input",
      workspace = { mode = "current" },
    }, { source_workspace_id = ws.id })
    assert(input_run ~= nil, tostring(ierr))
    wait_status(input_run.run_id, "completed")
    assert(subagents.result(input_run.run_id).summary == "input:cancelled")
    assert(#input_run.autonomous_decisions == 1)
    assert(vim.deep_equal(input_run.autonomous_decisions[1].response, { cancelled = true }))

    local editor_run, eerr = subagents.spawn({
      goal = "UI_DIALOG:editor",
      workspace = { mode = "current" },
    }, { source_workspace_id = ws.id })
    assert(editor_run ~= nil, tostring(eerr))
    wait_status(editor_run.run_id, "completed")
    assert(subagents.result(editor_run.run_id).summary == "editor:cancelled")
    assert(#editor_run.autonomous_decisions == 1)
    assert(vim.deep_equal(editor_run.autonomous_decisions[1].response, { cancelled = true }))
  end)
end)

test(
  "high-risk English and flag-marked subagent confirmations pause in needs_input until answered",
  function()
    helpers.with_workspace("subagent-autonomy-high-risk", function(ctx)
      local ws = ctx.ws
      local parent = assert(thread.create({ ws_id = ws.id, title = "RiskParent" }))

      local confirm_events = {}
      local unsub = subagents.on_event(function(ev)
        if ev.type == "run_needs_confirmation" then
          table.insert(confirm_events, ev)
        end
      end)

      local run, err = subagents.spawn({
        goal = "UI_HIGH_RISK:git_push",
        workspace = { mode = "current" },
      }, {
        source_workspace_id = ws.id,
        execution_workspace_id = ws.id,
        parent_thread_id = parent.id,
      })
      assert(run ~= nil, tostring(err))
      local child = assert(thread.adopt_run(run.run_id, {
        parent_thread_id = parent.id,
        execution_workspace_id = ws.id,
      }))

      assert(vim.wait(3000, function()
        return run.pending_ui_request ~= nil and child.status == "needs_input"
      end, 10))

      vim.wait(150, function()
        return subagents.status(run.run_id) ~= "running"
      end, 20)
      assert(subagents.status(run.run_id) == "running")
      assert(run.pending_ui_request ~= nil and run.pending_ui_request.id == "ui-risk-1")
      assert(child.status == "needs_input" and child.pending_ui_request ~= nil)
      assert(#run.autonomous_decisions == 0)
      assert(#confirm_events >= 1 and confirm_events[1].run_id == run.run_id)

      local ok_deny, deny_err = thread.respond_ui(child.id, { confirmed = false })
      assert(ok_deny == true and deny_err == nil, tostring(deny_err))
      wait_status(run.run_id, "completed")
      assert(run.pending_ui_request == nil and child.pending_ui_request == nil)
      assert(subagents.result(run.run_id).summary == "risk:confirmed:false")
      assert(thread.get(child.id).status == "unread")

      local flag_run, ferr = subagents.spawn({
        goal = "UI_HIGH_RISK:flag",
        workspace = { mode = "current" },
      }, { source_workspace_id = ws.id })
      assert(flag_run ~= nil, tostring(ferr))
      assert(vim.wait(3000, function()
        return flag_run.pending_ui_request ~= nil
      end, 10))
      assert(#flag_run.autonomous_decisions == 0)

      local ok_approve, approve_err = subagents.respond_ui(flag_run.run_id, { confirmed = true })
      assert(ok_approve == true and approve_err == nil, tostring(approve_err))
      wait_status(flag_run.run_id, "completed")
      assert(subagents.result(flag_run.run_id).summary == "risk:confirmed:true")

      unsub()
    end)
  end
)

test(
  "ui.open_subagent_fanout applies shared config to all task packages and adopts child threads",
  function()
    helpers.with_workspace({
      prefix = "subagent-create-fanout",
      files = { ["app.lua"] = { "return 1" } },
    }, function(ctx)
      local ws = ctx.ws
      local parent = assert(thread.create({ ws_id = ws.id, title = "FanoutParent" }))

      local bad_handle, bad_err = ui.open_subagent_fanout({ task_packages = {} })
      assert(bad_handle == nil and bad_err:find("non-empty", 1, true) ~= nil)

      local form = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_workspace_id = ws.id,
        task_packages = {
          { goal = "Task alpha", instructions = "Base alpha" },
          { goal = "Task beta", instructions = "Base beta" },
        },
      }))
      assert(form.mode == "fanout")
      assert(form.set_field("thinking", "medium"))
      assert(form.set_field("tools", "read, bash"))
      assert(form.set_field("skills", "review"))
      assert(form.set_field("instructions", "Shared constraint"))

      local res, err = form.submit()
      assert(res ~= nil and err == nil, tostring(err))
      assert(res.count == 2 and #res.spawned == 2 and #res.errors == 0)

      local seen_ws = {}
      for _, entry in ipairs(res.spawned) do
        assert(entry.task_package.thinking == "medium")
        assert(vim.deep_equal(entry.task_package.tools, { "read", "bash" }))
        assert(vim.deep_equal(entry.task_package.skills, { "review" }))
        assert(entry.task_package.instructions:find("Shared constraint", 1, true) ~= nil)
        assert(entry.thread.origin == "subagent" and entry.thread.parent_id == parent.id)
        assert(entry.thread.thinking == "medium")
        assert(entry.run.execution_workspace_id ~= ws.id)
        assert(not seen_ws[entry.run.execution_workspace_id])
        seen_ws[entry.run.execution_workspace_id] = true
        wait_status(entry.run.run_id, "completed")
      end
    end)
  end
)

local DETACHED_HELPER_PY = table.concat({
  "import os, subprocess, sys",
  "kw = dict(stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)",
  "if os.name == 'nt':",
  "    kw['creationflags'] = subprocess.CREATE_NEW_PROCESS_GROUP | subprocess.DETACHED_PROCESS",
  "    kw['close_fds'] = True",
  "else:",
  "    kw['start_new_session'] = True",
  "p = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'], **kw)",
  "print(p.pid)",
}, "\n")

local function spawn_detached_sleeper(on_cleanup)
  local res = vim.system({ helpers.PYTHON, "-c", DETACHED_HELPER_PY }, { text = true }):wait(5000)
  assert(
    res and res.code == 0,
    "failed to spawn detached sleeper: " .. tostring(res and res.stderr)
  )
  local pid = tonumber(vim.trim(res.stdout or ""))
  assert(process.is_positive_int(pid), "invalid detached sleeper pid: " .. tostring(res.stdout))
  if on_cleanup then
    on_cleanup("terminate detached sleeper " .. tostring(pid), function()
      process.terminate_pid(pid, pid, { term_ms = 150, kill_ms = 250 })
    end)
  end
  assert(process.probe_pid(pid), "detached sleeper must be alive")
  return pid
end

local function read_json_file(path)
  assert(vim.fn.filereadable(path) == 1, "expected json file: " .. path)
  return vim.json.decode(helpers.read_file(path))
end

test("dual-file persistence preserves corrupt index, rebuilds missing, and prunes stale", function()
  helpers.with_workspace({ prefix = "subagent-dual-persist", external_temp = true }, function(ctx)
    local source_ws = ctx.ws
    local wt_dir = ctx.track_path(ctx.run_dir .. "/wt-exec")
    local exec_ws, wt_err = workspace.create_managed({
      source_root = source_ws.root,
      name = "exec-wt",
      branch = "pide/exec-wt",
      path = wt_dir,
      silent = true,
    })
    assert(exec_ws ~= nil, "create_managed failed: " .. tostring(wt_err))
    ctx.on_cleanup("remove managed worktree", function()
      pcall(util.run_git, source_ws.root, { "worktree", "remove", "--force", exec_ws.root })
    end)

    local run, err = subagents.spawn({
      goal = "dual-file persistence check",
      dedupe_key = "dedupe-dual-1",
    }, {
      source_workspace_id = source_ws.id,
      execution_workspace_id = exec_ws.id,
      parent_thread_id = "th-parent-dual",
    })
    assert(run ~= nil, tostring(err))
    wait_status(run.run_id, "completed")
    subagents.flush()

    local exec_runs_path = exec_ws.root .. "/.pide/runs.json"
    local exec_index_path = exec_ws.root .. "/.pide/runs-index.json"
    local source_runs_path = source_ws.root .. "/.pide/runs.json"
    local source_index_path = source_ws.root .. "/.pide/runs-index.json"

    assert(vim.fn.filereadable(exec_runs_path) == 1, "exec workspace must persist runs.json")
    assert(
      vim.fn.filereadable(source_runs_path) == 0,
      "source workspace must not store full record for cross-workspace run"
    )
    assert(
      vim.fn.filereadable(exec_index_path) == 0,
      "exec workspace must not store index for cross-workspace run"
    )
    assert(
      vim.fn.filereadable(source_index_path) == 1,
      "source workspace must persist runs-index.json"
    )

    local full_data = read_json_file(exec_runs_path)
    assert(full_data.version == 1)
    local full_rec = full_data.runs[run.run_id]
    assert(full_rec ~= nil and full_rec.status == "completed")
    assert(full_rec.source_workspace_id == source_ws.id)
    assert(full_rec.source_workspace_root == util.normalize_path(source_ws.root))
    assert(full_rec.execution_workspace_id == exec_ws.id)
    assert(full_rec.execution_workspace_root == util.normalize_path(exec_ws.root))
    assert(full_rec.parent_thread_id == "th-parent-dual")
    assert(type(full_rec.pid) == "number" and full_rec.pid > 0)
    assert(type(full_rec.host) == "string" and full_rec.host ~= "")
    assert(type(full_rec.start_token) == "string" and full_rec.start_token ~= "")
    local expected_summary = full_rec.result.summary
    assert(
      type(expected_summary) == "string"
        and expected_summary:find("echo:Role: worker\nGoal: dual-file persistence check", 1, true)
          ~= nil
    )

    local idx_data = read_json_file(source_index_path)
    assert(idx_data.version == 1)
    local idx_entry = idx_data.runs[run.run_id]
    assert(idx_entry ~= nil)
    assert(idx_entry.run_id == run.run_id)
    assert(idx_entry.execution_workspace_id == exec_ws.id)
    assert(idx_entry.execution_workspace_root == util.normalize_path(exec_ws.root))
    assert(idx_entry.parent_thread_id == "th-parent-dual")
    assert(idx_entry.status == "completed")
    assert(idx_entry.dedupe_key == "dedupe-dual-1")
    assert(idx_entry.summary == expected_summary)

    -- Corrupt source index must be preserved without overwriting on disk.
    vim.fn.writefile({ "{corrupt json" }, source_index_path)
    local corrupt_raw = helpers.read_file(source_index_path)
    subagents.reset()
    subagents.setup()
    local _, corrupt_err = subagents.restore_workspace(source_ws)
    assert(type(corrupt_err) == "string")
    assert(helpers.read_file(source_index_path) == corrupt_raw)

    local restored = subagents.get(run.run_id)
    assert(restored ~= nil and restored.status == "completed" and restored.read_only == true)

    -- Removing a missing index rebuilds cleanly from execution workspace full record.
    vim.uv.fs_unlink(source_index_path)
    subagents.reset()
    subagents.setup()
    local _, restore_err = subagents.restore_workspace(source_ws)
    assert(restore_err == nil, tostring(restore_err))

    local rebuilt = read_json_file(source_index_path)
    assert(rebuilt.runs[run.run_id] ~= nil)
    assert(rebuilt.runs[run.run_id].status == "completed")
    assert(rebuilt.runs[run.run_id].summary == expected_summary)

    vim.fn.writefile({
      vim.json.encode({
        version = 1,
        runs = {
          [run.run_id] = {
            run_id = run.run_id,
            execution_workspace_id = exec_ws.id,
            parent_thread_id = "th-parent-dual",
            status = "queued",
            dedupe_key = "stale-key",
            summary = "stale summary",
            updated_at = 1,
          },
          ["run-ghost"] = {
            run_id = "run-ghost",
            execution_workspace_id = exec_ws.id,
            status = "running",
            updated_at = 1,
          },
        },
      }),
    }, source_index_path)

    subagents.reset()
    subagents.setup()
    assert(select(2, subagents.restore_workspace(source_ws)) == nil)

    local reconciled = read_json_file(source_index_path)
    assert(reconciled.runs["run-ghost"] == nil, "stale ghost entry must be pruned")
    assert(reconciled.runs[run.run_id].status == "completed")
    assert(reconciled.runs[run.run_id].summary == expected_summary)
    assert(reconciled.runs[run.run_id].dedupe_key == "dedupe-dual-1")
    assert(
      reconciled.runs[run.run_id].execution_workspace_root == util.normalize_path(exec_ws.root)
    )
  end)
end)

test(
  "restore_workspace reconciles and prunes index against unopened worktree after session id change",
  function()
    helpers.with_workspace({ prefix = "subagent-unopened-wt", external_temp = true }, function(ctx)
      local source_ws = ctx.ws
      local old_source_id = source_ws.id
      local source_root = source_ws.root
      local wt_dir = ctx.track_path(ctx.run_dir .. "/wt-unopened")
      local exec_ws, wt_err = workspace.create_managed({
        source_root = source_root,
        name = "unopened-wt",
        branch = "pide/unopened-wt",
        path = wt_dir,
        silent = true,
      })
      assert(exec_ws ~= nil, "create_managed failed: " .. tostring(wt_err))
      local exec_root = exec_ws.root
      ctx.on_cleanup("remove managed worktree", function()
        pcall(util.run_git, source_root, { "worktree", "remove", "--force", exec_root })
      end)

      local run, err = subagents.spawn({
        goal = "unopened worktree check",
        dedupe_key = "dedupe-unopened-1",
      }, {
        source_workspace_id = source_ws.id,
        execution_workspace_id = exec_ws.id,
        parent_thread_id = "th-unopened",
      })
      assert(run ~= nil, tostring(err))
      wait_status(run.run_id, "completed")
      subagents.flush()

      -- Add a non-terminal dead run and an unflushed run (absent from runs-index.json)
      -- into the execution worktree's runs.json.
      local exec_runs_path = exec_root .. "/.pide/runs.json"
      local exec_data = read_json_file(exec_runs_path)
      exec_data.runs["run-unopened-dead"] = {
        run_id = "run-unopened-dead",
        provider = "pide",
        role = "worker",
        status = "running",
        source_workspace_id = old_source_id,
        source_workspace_root = util.normalize_path(source_root),
        execution_workspace_id = exec_ws.id,
        execution_workspace_root = util.normalize_path(exec_root),
        depth = 1,
        pid = 99999999,
        host = process.hostname(),
        start_token = "linux-proc-stat:1",
        created_at = 200,
        updated_at = 200,
      }
      exec_data.runs["run-unopened-unflushed"] = {
        run_id = "run-unopened-unflushed",
        provider = "pide",
        role = "worker",
        status = "completed",
        source_workspace_id = old_source_id,
        source_workspace_root = util.normalize_path(source_root),
        execution_workspace_id = exec_ws.id,
        execution_workspace_root = util.normalize_path(exec_root),
        depth = 1,
        dedupe_key = "dedupe-unflushed-1",
        result = { summary = "unflushed index rebuild", evidence = {} },
        created_at = 210,
        updated_at = 211,
        ended_at = 211,
      }
      local exec_runs_json = vim.json.encode(exec_data)
      vim.fn.writefile({ exec_runs_json }, exec_runs_path)

      -- Write drifted/ghost entries into source runs-index.json.
      local source_index_path = source_root .. "/.pide/runs-index.json"
      vim.fn.writefile({
        vim.json.encode({
          version = 1,
          runs = {
            [run.run_id] = {
              run_id = run.run_id,
              execution_workspace_id = exec_ws.id,
              execution_workspace_root = util.normalize_path(exec_root),
              parent_thread_id = "th-unopened",
              status = "running",
              dedupe_key = "stale-key",
              summary = "stale summary",
              updated_at = 1,
            },
            ["run-unopened-dead"] = {
              run_id = "run-unopened-dead",
              execution_workspace_id = exec_ws.id,
              execution_workspace_root = util.normalize_path(exec_root),
              status = "running",
              updated_at = 200,
            },
            ["run-ghost-unopened"] = {
              run_id = "run-ghost-unopened",
              execution_workspace_id = exec_ws.id,
              execution_workspace_root = util.normalize_path(exec_root),
              status = "running",
              updated_at = 1,
            },
            ["run-ghost-missing-wt"] = {
              run_id = "run-ghost-missing-wt",
              execution_workspace_id = "ws999",
              execution_workspace_root = util.normalize_path(ctx.run_dir .. "/nonexistent-wt"),
              status = "running",
              updated_at = 1,
            },
          },
        }),
      }, source_index_path)

      -- Simulate Neovim restart where workspace.id changes and exec_ws is NOT opened.
      local dummy_repo = ctx.track_path(helpers.make_git_repo(ctx.run_dir, "dummy-ws-first"))
      pide.reset_all()
      pide.setup({ agent = { command = ctx.cmd } })

      local dummy_ws = assert(workspace.open_default(dummy_repo, { silent = true }))
      local reopened_source = assert(workspace.open_default(source_root, { silent = true }))
      assert(dummy_ws.id ~= reopened_source.id)
      assert(
        reopened_source.id ~= old_source_id,
        "reopened source workspace must have a different session workspace.id"
      )

      local restored_done = subagents.get(run.run_id)
      assert(restored_done ~= nil, "run from unopened worktree must be restored")
      assert(restored_done.status == "completed")
      local expected_unopened_summary = restored_done.result.summary
      assert(
        type(expected_unopened_summary) == "string"
          and expected_unopened_summary:find(
              "echo:Role: worker\nGoal: unopened worktree check",
              1,
              true
            )
            ~= nil
      )
      assert(restored_done.source_workspace_id == reopened_source.id)
      assert(restored_done.read_only == true)

      local restored_dead = subagents.get("run-unopened-dead")
      assert(restored_dead ~= nil, "dead run from unopened worktree must be reconciled")
      assert(restored_dead.status == "failed")
      assert(restored_dead.partial == true)
      assert(restored_dead.reason == "incomplete_after_restart")
      assert(restored_dead.recovered_state == "incomplete")
      assert(restored_dead.read_only == true)

      local restored_unflushed = subagents.get("run-unopened-unflushed")
      assert(
        restored_unflushed ~= nil,
        "run synced to unopened runs.json before runs-index.json flushed must be rebuilt"
      )
      assert(restored_unflushed.status == "completed")
      assert(restored_unflushed.source_workspace_id == reopened_source.id)

      local reconciled = read_json_file(source_index_path)
      assert(
        reconciled.runs["run-ghost-unopened"] == nil,
        "ghost entry absent from unopened runs.json must be pruned"
      )
      assert(
        reconciled.runs["run-ghost-missing-wt"] == nil,
        "ghost entry for nonexistent worktree must be pruned"
      )
      assert(reconciled.runs[run.run_id].status == "completed")
      assert(reconciled.runs[run.run_id].summary == expected_unopened_summary)
      assert(reconciled.runs[run.run_id].dedupe_key == "dedupe-unopened-1")
      assert(reconciled.runs[run.run_id].execution_workspace_root == util.normalize_path(exec_root))
      assert(reconciled.runs["run-unopened-dead"].status == "failed")
      assert(reconciled.runs["run-unopened-unflushed"] ~= nil)
      assert(reconciled.runs["run-unopened-unflushed"].status == "completed")
      assert(reconciled.runs["run-unopened-unflushed"].summary == "unflushed index rebuild")
      assert(reconciled.runs["run-unopened-unflushed"].dedupe_key == "dedupe-unflushed-1")

      -- Read-only peek must not modify unopened worktree's runs.json.
      assert(vim.trim(helpers.read_file(exec_runs_path)) == exec_runs_json)
    end)
  end
)

test("opening exec worktree before source avoids stale source_workspace_id collision", function()
  helpers.with_workspace({ prefix = "subagent-exec-first", external_temp = true }, function(ctx)
    local source_ws = ctx.ws
    local source_root = source_ws.root
    local wt_dir = ctx.track_path(ctx.run_dir .. "/wt-exec-first")
    local exec_ws, wt_err = workspace.create_managed({
      source_root = source_root,
      name = "exec-first-wt",
      branch = "pide/exec-first-wt",
      path = wt_dir,
      silent = true,
    })
    assert(exec_ws ~= nil, "create_managed failed: " .. tostring(wt_err))
    local exec_root = exec_ws.root
    ctx.on_cleanup("remove managed worktree", function()
      pcall(util.run_git, source_root, { "worktree", "remove", "--force", exec_root })
    end)

    local run, err = subagents.spawn({
      goal = "exec-first reopen check",
    }, {
      source_workspace_id = source_ws.id,
      execution_workspace_id = exec_ws.id,
    })
    assert(run ~= nil, tostring(err))
    wait_status(run.run_id, "completed")
    subagents.flush()

    local exec_runs_path = exec_root .. "/.pide/runs.json"
    local collide_data = read_json_file(exec_runs_path)
    collide_data.runs[run.run_id].source_workspace_id = "ws-managed-exec-first-wt-1"
    vim.fn.writefile({ vim.json.encode(collide_data) }, exec_runs_path)

    pide.reset_all()
    pide.setup({ agent = { command = ctx.cmd } })

    local reopened_exec = assert(workspace.open_managed(exec_root, { silent = true }))
    assert(reopened_exec.id == "ws-managed-exec-first-wt-1")
    local exec_first_run = subagents.get(run.run_id)
    assert(exec_first_run ~= nil)
    assert(exec_first_run.execution_workspace_id == reopened_exec.id)
    assert(
      exec_first_run.source_workspace_id == nil,
      "stale raw_source_id colliding with reopened exec_ws.id must resolve to nil"
    )
    assert(vim.fn.filereadable(exec_root .. "/.pide/runs-index.json") == 0)

    local reopened_source = assert(workspace.open_default(source_root, { silent = true }))
    assert(reopened_source.id ~= reopened_exec.id)
    assert(subagents.get(run.run_id).source_workspace_id == reopened_source.id)
  end)
end)

test("D32 startup failure persists failed record and cleans up cleanly", function()
  helpers.with_workspace("subagent-startup-fail", function(ctx)
    local ws = ctx.ws
    local run, err = subagents.spawn({
      goal = "startup failure check",
      workspace = { mode = "current" },
    }, {
      run_id = "run-bad-cmd",
      source_workspace_id = ws.id,
      command = { "/nonexistent-pide-subagent-bin-xyz" },
    })
    assert(run == nil and type(err) == "string")
    subagents.flush()

    local full = read_json_file(ws.root .. "/.pide/runs.json")
    assert(full.runs["run-bad-cmd"] ~= nil)
    assert(full.runs["run-bad-cmd"].status == "failed")
    assert(type(full.runs["run-bad-cmd"].reason) == "string")

    local idx = read_json_file(ws.root .. "/.pide/runs-index.json")
    assert(idx.runs["run-bad-cmd"] ~= nil and idx.runs["run-bad-cmd"].status == "failed")
    assert(#subagents.active_runs(ws.id) == 0)
  end)
end)

test(
  "read-only workspace rejects run creation and restores persisted runs without writing",
  function()
    helpers.with_workspace({ prefix = "subagent-readonly", open_default = false }, function(ctx)
      local pide_dir = ctx.repo .. "/.pide"
      vim.fn.mkdir(pide_dir, "p")

      local runs_path = pide_dir .. "/runs.json"
      local initial_json = vim.json.encode({
        version = 1,
        runs = {
          ["run-hist-1"] = {
            run_id = "run-hist-1",
            provider = "pide",
            role = "worker",
            status = "completed",
            source_workspace_id = "ws-old",
            execution_workspace_id = "ws-old",
            depth = 1,
            created_at = 100,
            updated_at = 101,
            ended_at = 101,
            result = { summary = "historical ok", evidence = {} },
          },
        },
      })
      vim.fn.writefile({ initial_json }, runs_path)

      -- Hold lock with current live PID so open_default opens the workspace read-only.
      vim.fn.writefile({
        vim.json.encode({
          pid = vim.fn.getpid(),
          host = process.hostname(),
          nonce = "foreign-owner-nonce",
        }),
      }, pide_dir .. "/lock")

      local ro_ws = assert(workspace.open_default(ctx.repo, { silent = true }))
      assert(workspace.is_read_only(ro_ws) == true)

      local run, spawn_err = subagents.spawn({
        goal = "should fail on read-only workspace",
      }, { source_workspace_id = ro_ws.id })
      assert(run == nil and spawn_err == "read_only")

      local restored, restore_err = subagents.restore_workspace(ro_ws)
      assert(restore_err == nil and #restored == 1)
      assert(subagents.get("run-hist-1").status == "completed")
      assert(subagents.get("run-hist-1").read_only == true)
      assert(vim.fn.filereadable(pide_dir .. "/runs-index.json") == 0)
      assert(vim.trim(helpers.read_file(runs_path)) == initial_json)
    end)
  end
)

test("probe_run_process validates host, PID liveness, and OS start_token", function()
  helpers.with_workspace("subagent-probe-identity", function(ctx)
    local unrelated_pid = spawn_detached_sleeper(ctx.on_cleanup)
    local real_token = process.capture_start_token(unrelated_pid)

    local ok_probe = subagents.probe_run_process({
      pid = unrelated_pid,
      host = process.hostname(),
      start_token = real_token,
    })
    assert(ok_probe.alive == true and ok_probe.token_match == true)

    local missing_tok_probe = subagents.probe_run_process({
      pid = unrelated_pid,
      host = process.hostname(),
      start_token = nil,
    })
    assert(
      missing_tok_probe.alive == false
        and missing_tok_probe.reason == "missing_start_token"
        and missing_tok_probe.token_match == false
    )

    local unverified_probe = subagents.probe_run_process({
      pid = unrelated_pid,
      host = process.hostname(),
      start_token = "spawn:123:456",
    })
    assert(unverified_probe.token_match == nil)

    if vim.fn.has("win32") == 0 then
      assert(process.read_pgid(unrelated_pid) == unrelated_pid)
    end

    local foreign_probe = subagents.probe_run_process({
      pid = unrelated_pid,
      host = "other-host.invalid",
      start_token = real_token,
    })
    assert(foreign_probe.alive == false and foreign_probe.reason == "host_mismatch")

    local _, os_token_supported = process.read_os_start_token(unrelated_pid)
    assert(os_token_supported == true, "OS start token must be supported on all CI platforms")
    local reused_probe = subagents.probe_run_process({
      pid = unrelated_pid,
      host = process.hostname(),
      start_token = "linux-proc-stat:0",
    })
    assert(reused_probe.alive == false and reused_probe.pid_reused == true)
  end)
end)

test("detached stop fails closed on identity mismatch or read-only source workspace", function()
  helpers.with_workspace("subagent-detached-stop-guard", function(ctx)
    local ws = ctx.ws
    local unrelated_pid = spawn_detached_sleeper(ctx.on_cleanup)
    local real_token = process.capture_start_token(unrelated_pid)

    local runs_path = ws.root .. "/.pide/runs.json"
    vim.fn.writefile({
      vim.json.encode({
        version = 1,
        runs = {
          ["run-detached-guard"] = {
            run_id = "run-detached-guard",
            provider = "pide",
            role = "worker",
            status = "running",
            source_workspace_id = ws.id,
            execution_workspace_id = ws.id,
            depth = 1,
            pid = unrelated_pid,
            pgid = unrelated_pid,
            host = process.hostname(),
            start_token = real_token,
            created_at = os.time(),
            updated_at = os.time(),
          },
          ["run-foreign"] = {
            run_id = "run-foreign",
            provider = "pide",
            role = "worker",
            status = "running",
            source_workspace_id = ws.id,
            execution_workspace_id = ws.id,
            depth = 1,
            pid = unrelated_pid,
            pgid = unrelated_pid,
            host = "foreign-host.invalid",
            start_token = real_token,
            created_at = os.time(),
            updated_at = os.time(),
          },
        },
      }),
    }, runs_path)

    subagents.reset()
    subagents.restore_workspace(ws)
    assert(subagents.get("run-foreign").status == "failed")
    assert(subagents.get("run-foreign").reason == "incomplete_after_restart")

    local detached = subagents.get("run-detached-guard")
    assert(detached ~= nil and detached.recovered_state == "detached_running")

    -- Simulate host mismatch, PID reuse, and unverified/missing token right before stop();
    -- unrelated process must survive every fail-closed rejection.
    detached.host = "foreign-host.invalid"
    local stop_foreign_ok, stop_foreign_err = subagents.stop("run-detached-guard")
    assert(stop_foreign_ok == false and stop_foreign_err:find("host_mismatch", 1, true) ~= nil)
    assert(process.probe_pid(unrelated_pid) == true)

    detached.host = process.hostname()
    detached.start_token = "linux-proc-stat:0"
    local stop_reuse_ok, stop_reuse_err = subagents.stop("run-detached-guard")
    assert(stop_reuse_ok == false and stop_reuse_err:find("pid_reused", 1, true) ~= nil)
    assert(process.probe_pid(unrelated_pid) == true)

    detached.start_token = "spawn:123:456"
    local stop_unver_ok, stop_unver_err = subagents.stop("run-detached-guard")
    assert(stop_unver_ok == false and stop_unver_err:find("unverified_start_token", 1, true) ~= nil)
    assert(process.probe_pid(unrelated_pid) == true)

    detached.start_token = nil
    local stop_missing_ok, stop_missing_err = subagents.stop("run-detached-guard")
    assert(
      stop_missing_ok == false and stop_missing_err:find("missing_start_token", 1, true) ~= nil
    )
    assert(process.probe_pid(unrelated_pid) == true)

    -- Verify read-only source workspace rejects detached stop BEFORE signaling the process.
    local ro_repo = ctx.track_path(helpers.make_git_repo(ctx.run_dir, "ro-source-ws"))
    vim.fn.mkdir(ro_repo .. "/.pide", "p")
    vim.fn.writefile({
      vim.json.encode({
        pid = vim.fn.getpid(),
        host = process.hostname(),
        nonce = "foreign-ro-source-lock",
      }),
    }, ro_repo .. "/.pide/lock")
    local ro_source = assert(workspace.open_default(ro_repo, { silent = true }))
    assert(workspace.is_read_only(ro_source) == true)

    detached.start_token = real_token
    detached.source_workspace_id = ro_source.id
    detached.source_workspace_root = util.normalize_path(ro_source.root)
    local stop_ro_ok, stop_ro_err = subagents.stop("run-detached-guard")
    assert(stop_ro_ok == false and stop_ro_err == "read_only")
    assert(process.probe_pid(unrelated_pid) == true)
  end)
end)

test(
  "real crash recovery marks dead Pi RPC run incomplete and stops surviving detached process",
  function()
    helpers.with_workspace(
      { prefix = "subagent-crash-recovery", open_default = false },
      function(ctx)
        local ready_path = ctx.run_dir .. "/child-ready.json"
        local script_path = ctx.run_dir .. "/crash_host.lua"
        local lingering_session = ctx.repo .. "/.pide/sessions/lingering.jsonl"

        local script = string.format(
          [[
local pide = require("pide")
local process = require("pide.process")
local subagents = require("pide.subagents")
local workspace = require("pide.workspace")

local repo = %q
local ready_path = %q
local lingering_session = %q
local python = %q
local mock_pi = %q
local helper_py = %q

pide.setup({
  agent = {
    command = { python, "-u", mock_pi },
  },
})

local ws = assert(workspace.open_default(repo, { silent = true }))

local rpc_run, err = subagents.spawn({
  goal = "HOLD:crash-host-rpc",
  dedupe_key = "crash-rpc-1",
}, {
  source_workspace_id = ws.id,
  execution_workspace_id = ws.id,
  parent_thread_id = "th-crash-parent",
})
assert(rpc_run ~= nil, "child spawn failed: " .. tostring(err))

local res = vim.system({ python, "-c", helper_py }, { text = true }):wait(5000)
assert(res and res.code == 0, "helper spawn failed: " .. tostring(res and res.stderr))
local lingering_pid = tonumber(vim.trim(res.stdout or ""))
assert(lingering_pid and lingering_pid > 0)
local lingering_token = process.capture_start_token(lingering_pid)

vim.fn.mkdir(vim.fn.fnamemodify(lingering_session, ":h"), "p")
vim.fn.writefile({ vim.json.encode({ type = "session", id = "lingering" }) }, lingering_session)

subagents.flush()

local runs_data = ws.store:read_json("runs.json", { version = 1, runs = {} })
local now = os.time()
runs_data.runs["run-lingering-1"] = {
  run_id = "run-lingering-1",
  provider = "pide",
  role = "worker",
  status = "running",
  parent_thread_id = "th-crash-parent",
  source_workspace_id = ws.id,
  execution_workspace_id = ws.id,
  depth = 1,
  session_file = lingering_session,
  pid = lingering_pid,
  pgid = lingering_pid,
  host = process.hostname(),
  start_token = lingering_token,
  budget = {},
  dedupe_key = "crash-lingering-1",
  created_at = now,
  updated_at = now,
}
assert(ws.store:write_json("runs.json", runs_data))

local idx_data = ws.store:read_json("runs-index.json", { version = 1, runs = {} })
idx_data.runs["run-lingering-1"] = {
  run_id = "run-lingering-1",
  execution_workspace_id = ws.id,
  parent_thread_id = "th-crash-parent",
  status = "running",
  dedupe_key = "crash-lingering-1",
  updated_at = now,
}
assert(ws.store:write_json("runs-index.json", idx_data))

local ready_tmp = ready_path .. ".tmp"
vim.fn.writefile({
  vim.json.encode({
    child_pid = vim.fn.getpid(),
    rpc_run_id = rpc_run.run_id,
    rpc_pid = rpc_run.pid,
    lingering_run_id = "run-lingering-1",
    lingering_pid = lingering_pid,
    lingering_session = lingering_session,
  }),
}, ready_tmp)
assert(vim.uv.fs_rename(ready_tmp, ready_path))

vim.wait(30000, function()
  return false
end, 50)
]],
          ctx.repo,
          ready_path,
          lingering_session,
          helpers.PYTHON,
          helpers.MOCK_PI,
          DETACHED_HELPER_PY
        )
        vim.fn.writefile(vim.split(script, "\n", { plain = true }), script_path)

        local child_exited = false
        local child_sys = vim.system({
          vim.v.progpath,
          "--headless",
          "-u",
          helpers.REPO_ROOT .. "/tests/minimal_init.lua",
          "-l",
          script_path,
        }, { cwd = helpers.REPO_ROOT, text = true }, function()
          child_exited = true
        end)

        local ready = nil
        ctx.on_cleanup("kill crash recovery processes", function()
          if not child_exited then
            pcall(child_sys.kill, child_sys, "sigkill")
            pcall(child_sys.wait, child_sys, 2000)
          end
          if ready and ready.rpc_pid then
            process.terminate_pid(ready.rpc_pid, ready.rpc_pid, { term_ms = 100, kill_ms = 200 })
          end
          if ready and ready.lingering_pid then
            process.terminate_pid(
              ready.lingering_pid,
              ready.lingering_pid,
              { term_ms = 100, kill_ms = 200 }
            )
          end
        end)

        helpers.wait_for(function()
          return vim.fn.filereadable(ready_path) == 1 or child_exited
        end, 10000, "child nvim failed to reach ready state")
        assert(vim.fn.filereadable(ready_path) == 1, "child nvim exited before ready")
        ready = read_json_file(ready_path)

        assert(process.probe_pid(ready.child_pid), "child nvim host must be alive before crash")
        assert(
          process.probe_pid(ready.lingering_pid),
          "lingering helper must be alive before crash"
        )

        -- Simulate abrupt host crash (SIGKILL).
        pcall(vim.uv.kill, ready.child_pid, "sigkill")
        pcall(child_sys.kill, child_sys, "sigkill")
        helpers.wait_for(function()
          return child_exited and not process.probe_pid(ready.child_pid)
        end, 5000, "child nvim host did not exit after SIGKILL")
        helpers.wait_for(function()
          return not process.probe_pid(ready.rpc_pid)
        end, 5000, "Pi RPC child must exit after host stdin EOF")
        assert(
          process.probe_pid(ready.lingering_pid) == true,
          "detached lingering helper must survive host crash"
        )

        local ws = assert(workspace.open_default(ctx.repo, { silent = true }))
        assert(workspace.is_read_only(ws) == false, "stale lock from killed host must be recovered")

        local rpc_rec = subagents.get(ready.rpc_run_id)
        assert(rpc_rec ~= nil, "dead RPC run must be restored")
        assert(rpc_rec.status == "failed")
        assert(rpc_rec.partial == true)
        assert(rpc_rec.reason == "incomplete_after_restart")
        assert(rpc_rec.recovered_state == "incomplete")
        assert(rpc_rec.read_only == true)

        local lingering_rec = subagents.get(ready.lingering_run_id)
        assert(lingering_rec ~= nil, "lingering run must be restored")
        assert(lingering_rec.status == "running")
        assert(lingering_rec.recovered_state == "detached_running")
        assert(lingering_rec.session_file == ready.lingering_session)
        assert(#subagents.active_runs(ws.id) == 1)

        local steer_ok, steer_err = subagents.steer(ready.lingering_run_id, "unreachable")
        assert(steer_ok == false and type(steer_err) == "string")

        local ok_stop, stop_err = subagents.stop(ready.lingering_run_id)
        assert(ok_stop == true and stop_err == nil, "stop detached failed: " .. tostring(stop_err))
        assert(subagents.status(ready.lingering_run_id) == "cancelled")
        assert(not process.probe_pid(ready.lingering_pid), "lingering process must be terminated")
        assert(#subagents.active_runs(ws.id) == 0)

        subagents.flush()
        local disk_runs = read_json_file(ctx.repo .. "/.pide/runs.json")
        assert(disk_runs.runs[ready.rpc_run_id].status == "failed")
        assert(disk_runs.runs[ready.rpc_run_id].reason == "incomplete_after_restart")
        assert(disk_runs.runs[ready.lingering_run_id].status == "cancelled")

        local disk_idx = read_json_file(ctx.repo .. "/.pide/runs-index.json")
        assert(disk_idx.runs[ready.rpc_run_id].status == "failed")
        assert(disk_idx.runs[ready.lingering_run_id].status == "cancelled")
      end
    )
  end
)

local function write_session_jsonl(path, session_id, user_text, assistant_text)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local lines = {
    vim.json.encode({ type = "session", id = session_id, timestamp = "2026-01-01T00:00:00Z" }),
    vim.json.encode({
      type = "message",
      id = session_id .. "-u1",
      parentId = vim.NIL,
      message = {
        role = "user",
        content = { { type = "text", text = user_text } },
      },
    }),
    vim.json.encode({
      type = "message",
      id = session_id .. "-a1",
      parentId = session_id .. "-u1",
      message = {
        role = "assistant",
        content = { { type = "text", text = assistant_text } },
      },
    }),
  }
  vim.fn.writefile(lines, path)
end

test(
  "thread.restore_workspace loads subagent transcripts offline without spawning Pi clients",
  function()
    helpers.with_workspace("subagent-thread-restore-d31-d32", function(ctx)
      local ws = ctx.ws
      local sessions_dir = ws.root .. "/.pide/sessions"
      local done_session = sessions_dir .. "/sub-done.jsonl"
      local cancel_session = sessions_dir .. "/sub-cancel.jsonl"
      local dead_session = sessions_dir .. "/sub-dead.jsonl"
      local detached_session = sessions_dir .. "/sub-detached.jsonl"
      local missing_session = sessions_dir .. "/sub-missing.jsonl"

      write_session_jsonl(done_session, "sub-done", "do completed task", "completed reply")
      write_session_jsonl(cancel_session, "sub-cancel", "do cancelled task", "partial cancel")
      write_session_jsonl(dead_session, "sub-dead", "do dead task", "before crash")
      write_session_jsonl(detached_session, "sub-detached", "do detached task", "still running")
      write_session_jsonl(missing_session, "sub-missing", "do missing run task", "orphaned msg")

      local detached_pid = spawn_detached_sleeper(ctx.on_cleanup)
      local detached_token = process.capture_start_token(detached_pid)
      local now = os.time()

      vim.fn.writefile({
        vim.json.encode({
          version = 1,
          runs = {
            ["run-done"] = {
              run_id = "run-done",
              provider = "pide",
              role = "worker",
              status = "completed",
              child_thread_id = "th-done",
              source_workspace_id = ws.id,
              execution_workspace_id = ws.id,
              depth = 1,
              session_file = done_session,
              created_at = now,
              updated_at = now,
              ended_at = now,
            },
            ["run-cancel"] = {
              run_id = "run-cancel",
              provider = "pide",
              role = "worker",
              status = "cancelled",
              child_thread_id = "th-cancel",
              source_workspace_id = ws.id,
              execution_workspace_id = ws.id,
              depth = 1,
              session_file = cancel_session,
              created_at = now,
              updated_at = now,
              ended_at = now,
            },
            ["run-budget"] = {
              run_id = "run-budget",
              provider = "pide",
              role = "worker",
              status = "budget_exhausted",
              partial = true,
              reason = "max_turns",
              child_thread_id = "th-budget",
              source_workspace_id = ws.id,
              execution_workspace_id = ws.id,
              depth = 1,
              created_at = now,
              updated_at = now,
              ended_at = now,
            },
            ["run-dead"] = {
              run_id = "run-dead",
              provider = "pide",
              role = "worker",
              status = "running",
              child_thread_id = "th-dead",
              source_workspace_id = ws.id,
              execution_workspace_id = ws.id,
              depth = 1,
              session_file = dead_session,
              pid = 99999999,
              host = process.hostname(),
              start_token = "linux-proc-stat:1",
              created_at = now,
              updated_at = now,
            },
            ["run-detached"] = {
              run_id = "run-detached",
              provider = "pide",
              role = "worker",
              status = "running",
              child_thread_id = "th-detached",
              source_workspace_id = ws.id,
              execution_workspace_id = ws.id,
              depth = 1,
              session_file = detached_session,
              pid = detached_pid,
              pgid = detached_pid,
              host = process.hostname(),
              start_token = detached_token,
              created_at = now,
              updated_at = now,
            },
            ["run-no-child"] = {
              run_id = "run-no-child",
              provider = "pide",
              role = "worker",
              status = "completed",
              source_workspace_id = ws.id,
              execution_workspace_id = ws.id,
              depth = 1,
              created_at = now,
              updated_at = now,
              ended_at = now,
            },
            ["run-other-child"] = {
              run_id = "run-other-child",
              provider = "pide",
              role = "worker",
              status = "completed",
              child_thread_id = "th-owner",
              source_workspace_id = ws.id,
              execution_workspace_id = ws.id,
              depth = 1,
              created_at = now,
              updated_at = now,
              ended_at = now,
            },
          },
        }),
      }, ws.root .. "/.pide/runs.json")

      vim.fn.writefile({
        vim.json.encode({
          threads = {
            {
              id = "th-done",
              ws_id = ws.id,
              title = "Sub Done",
              status = "running",
              origin = "subagent",
              run_id = "run-done",
              session_file = done_session,
              messages = {},
            },
            {
              id = "th-cancel",
              ws_id = ws.id,
              title = "Sub Cancel",
              status = "running",
              origin = "subagent",
              run_id = "run-cancel",
              session_file = cancel_session,
              messages = {},
            },
            {
              id = "th-budget",
              ws_id = ws.id,
              title = "Sub Budget",
              status = "unread",
              origin = "subagent",
              run_id = "run-budget",
              messages = {},
            },
            {
              id = "th-dead",
              ws_id = ws.id,
              title = "Sub Dead",
              status = "running",
              origin = "subagent",
              run_id = "run-dead",
              session_file = dead_session,
              messages = {},
            },
            {
              id = "th-detached",
              ws_id = ws.id,
              title = "Sub Detached",
              status = "running",
              origin = "subagent",
              run_id = "run-detached",
              session_file = detached_session,
              messages = {},
            },
            {
              id = "th-missing-run",
              ws_id = ws.id,
              title = "Sub Missing Run",
              status = "running",
              origin = "subagent",
              run_id = "run-does-not-exist",
              session_file = missing_session,
              messages = {},
            },
            {
              id = "th-one-sided",
              ws_id = ws.id,
              title = "Sub One-Sided",
              status = "running",
              origin = "subagent",
              run_id = "run-no-child",
              messages = {},
            },
            {
              id = "th-stray",
              ws_id = ws.id,
              title = "Sub Stray",
              status = "running",
              origin = "subagent",
              run_id = "run-other-child",
              messages = {},
            },
            {
              id = "th-owner",
              ws_id = ws.id,
              title = "Sub Owner",
              status = "unread",
              origin = "subagent",
              run_id = "run-other-child",
              messages = {},
            },
          },
        }),
      }, ws.root .. "/.pide/threads.json")

      -- Restore subagents before thread (composition root order; thread no longer nests restore).
      thread.reset()
      subagents.reset()

      local spawn_count = 0
      local orig_spawn = transport_pi.spawn
      transport_pi.spawn = function(...)
        spawn_count = spawn_count + 1
        return orig_spawn(...)
      end
      ctx.on_cleanup("restore transport_pi.spawn", function()
        transport_pi.spawn = orig_spawn
      end)

      local _, sub_err = subagents.restore_workspace(ws)
      assert(sub_err == nil, tostring(sub_err))
      local restored, restore_err = thread.restore_workspace(ws)
      assert(restore_err == nil, tostring(restore_err))
      assert(#restored == 9)
      assert(spawn_count == 0, "restore_workspace must spawn ZERO Pi clients for subagent threads")

      local th_done = assert(thread.get("th-done"))
      assert(th_done.status == "idle" and th_done.read_only == true)
      assert(#th_done.messages == 2 and th_done.messages[2].text == "completed reply")

      local th_cancel = assert(thread.get("th-cancel"))
      assert(th_cancel.status == "interrupted" and th_cancel.read_only == true)
      assert(#th_cancel.messages == 2 and th_cancel.messages[2].text == "partial cancel")

      local th_budget = assert(thread.get("th-budget"))
      assert(th_budget.status == "failed" and th_budget.read_only == true)

      local th_dead = assert(thread.get("th-dead"))
      assert(th_dead.status == "failed" and th_dead.recovered_state == "incomplete")
      assert(th_dead.read_only == true and #th_dead.messages == 2)
      assert(th_dead.messages[2].text == "before crash")

      local th_detached = assert(thread.get("th-detached"))
      assert(th_detached.status == "running" and th_detached.recovered_state == "detached_running")
      assert(th_detached.read_only == true and type(th_detached.recovery_notice) == "string")
      assert(#th_detached.messages == 2 and th_detached.messages[2].text == "still running")
      local rendered = thread.transcript_format.render_thread_lines(th_detached)
      assert(rendered[1]:find("Detached subagent run run-detached", 1, true) ~= nil)

      -- mark_incomplete must preserve live detached_running runs in active_runs().
      local ok_inc, inc_err = subagents.mark_incomplete("run-detached", "incomplete_after_restart")
      assert(ok_inc == false and inc_err == "run is detached_running")
      local detached_run = assert(subagents.get("run-detached"))
      assert(
        detached_run.status == "running" and detached_run.recovered_state == "detached_running"
      )
      local active_ids = vim.tbl_map(function(item)
        return item.run_id
      end, subagents.active_runs(ws.id))
      assert(vim.tbl_contains(active_ids, "run-detached"))

      local th_missing = assert(thread.get("th-missing-run"))
      assert(th_missing.status == "failed" and th_missing.recovered_state == "incomplete")
      assert(th_missing.read_only == true and #th_missing.messages == 2)
      assert(th_missing.messages[2].text == "orphaned msg")

      local th_one_sided = assert(thread.get("th-one-sided"))
      assert(th_one_sided.status == "failed" and th_one_sided.recovered_state == "incomplete")
      assert(th_one_sided.read_only == true)
      local run_no_child = assert(subagents.get("run-no-child"))
      assert(run_no_child.status == "failed" and run_no_child.recovered_state == "incomplete")
      local disk_runs = read_json_file(ws.root .. "/.pide/runs.json")
      assert(disk_runs.runs["run-no-child"].status == "failed")
      assert(disk_runs.runs["run-no-child"].recovered_state == "incomplete")

      local th_stray = assert(thread.get("th-stray"))
      assert(th_stray.status == "failed" and th_stray.read_only == true)
      assert(subagents.get("run-other-child").status == "completed")
      assert(thread.get("th-owner").status == "idle")

      -- Restored subagent threads must never revive a Pi client on send or reconcile.
      local send_res, send_err = thread.send("th-done", "do not revive")
      assert(send_res == nil and send_err == "read_only")
      local rec_ok, rec_err = thread.reconcile("th-detached")
      assert(rec_ok == false and rec_err == "read_only")
      assert(spawn_count == 0, "subagent thread operations must not spawn Pi clients")
    end)
  end
)

test(
  "persist_run failure rolls back queued spawn and triggers D9 rollback in set_child_thread_id",
  function()
    helpers.with_workspace("subagent-persist-rollback", function(ctx)
      local ws = ctx.ws
      local cur_ws = { mode = "current" }
      subagents.setup({ max_concurrency = 1, max_spawns_per_thread = 2 })

      local r1 = assert(
        subagents.spawn(
          { goal = "HOLD:persist-slot-1", workspace = cur_ws },
          { source_workspace_id = ws.id, parent_thread_id = "th-q-rollback" }
        )
      )
      assert(subagents.status(r1.run_id) == "running")

      local orig_write = ws.store.write_json
      ctx.on_cleanup("restore ws.store.write_json", function()
        ws.store.write_json = orig_write
      end)

      ws.store.write_json = function(self, name, ...)
        if name == "runs.json" then
          return false, "disk_full"
        end
        return orig_write(self, name, ...)
      end

      local failed_q, q_err = subagents.spawn(
        { goal = "queued persist fail", workspace = cur_ws },
        {
          run_id = "run-q-persist-fail",
          source_workspace_id = ws.id,
          parent_thread_id = "th-q-rollback",
        }
      )
      assert(failed_q == nil and q_err == "disk_full")
      assert(subagents.get("run-q-persist-fail") == nil, "failed queued run must be removed")

      -- Restore write_json and verify spawn count was rolled back (max_spawns_per_thread = 2).
      ws.store.write_json = orig_write
      local r2, r2_err = subagents.spawn(
        { goal = "HOLD:persist-slot-2", workspace = cur_ws },
        { source_workspace_id = ws.id, parent_thread_id = "th-q-rollback" }
      )
      assert(r2 ~= nil, "spawn count must have rolled back: " .. tostring(r2_err))
      assert(subagents.status(r2.run_id) == "queued")
      subagents.stop_all({ ws_id = ws.id })

      -- Direct set_child_thread_id rollback on persist_run failure.
      local r3 = assert(
        subagents.spawn(
          { goal = "HOLD:persist-child-fail", workspace = cur_ws },
          { source_workspace_id = ws.id }
        )
      )
      ws.store.write_json = function(self, name, ...)
        if name == "runs.json" then
          return false, "runs_write_failed"
        end
        return orig_write(self, name, ...)
      end
      local ok_set, set_err = subagents.set_child_thread_id(r3.run_id, "th-bad-child")
      assert(ok_set == false and set_err == "runs_write_failed")
      assert(
        subagents.get(r3.run_id).child_thread_id == nil,
        "child_thread_id must roll back on persist failure"
      )
      local probe_run, probe_err = subagents.spawn(
        { goal = "probe rolled-back child index", workspace = cur_ws },
        { source_workspace_id = ws.id, parent_thread_id = "th-bad-child", depth = 1 }
      )
      assert(
        probe_run == nil and probe_err == "runs_write_failed",
        "by_child_thread must roll back on persist failure, got: " .. tostring(probe_err)
      )

      -- Direct mark_orphaned rollback on persist_run failure.
      local ok_orph_fail, orph_fail_err = subagents.mark_orphaned(r3.run_id)
      assert(ok_orph_fail == false and orph_fail_err == "runs_write_failed")
      assert(subagents.get(r3.run_id).orphaned == nil, "orphaned must roll back on persist failure")

      -- End-to-end D9 rollback when set_child_thread_id fails persistence inside adopt_run.
      local fail_once = true
      ws.store.write_json = function(self, name, ...)
        if name == "runs.json" and fail_once then
          fail_once = false
          return false, "adopt_persist_failed"
        end
        return orig_write(self, name, ...)
      end
      local child, adopt_err = thread.adopt_run(r3.run_id, { execution_workspace_id = ws.id })
      assert(child == nil and adopt_err == "adopt_persist_failed")
      assert(subagents.status(r3.run_id) == "failed")
      assert(subagents.get(r3.run_id).child_thread_id == nil)
      assert(#thread.list(ws.id) == 0, "D9 rollback must remove orphan child thread")

      -- mark_orphaned persists to runs.json and survives restore_workspace.
      ws.store.write_json = orig_write
      local ok_orph, orph_err = subagents.mark_orphaned(r1.run_id)
      assert(ok_orph == true and orph_err == nil, tostring(orph_err))
      local disk_after_orph = read_json_file(ws.root .. "/.pide/runs.json")
      assert(disk_after_orph.runs[r1.run_id].orphaned == true)
      subagents.reset()
      subagents.restore_workspace(ws)
      assert(subagents.get(r1.run_id).orphaned == true)
    end)
  end
)

test("corrupt runs-index.json is preserved across restore_workspace and spawn", function()
  helpers.with_workspace({ prefix = "subagent-corrupt-index", external_temp = true }, function(ctx)
    local idx_path = ctx.repo .. "/.pide/runs-index.json"
    for _, bad_payload in ipairs({
      "{broken-json",
      "[]",
      vim.json.encode({ version = 1 }),
      vim.json.encode({ version = 1, runs = { r1 = "not-an-object" } }),
    }) do
      subagents.reset()
      workspace.reset()
      vim.fn.mkdir(ctx.repo .. "/.pide", "p")
      vim.fn.writefile({ bad_payload }, idx_path)
      local corrupt_raw = helpers.read_file(idx_path)

      local ws = assert(workspace.open_default(ctx.repo, { silent = true }))
      local _, rest_err = subagents.restore_workspace(ws)
      assert(type(rest_err) == "string")
      assert(helpers.read_file(idx_path) == corrupt_raw)

      local run, spawn_err = subagents.spawn({
        role = "worker",
        goal = "must not overwrite corrupt index",
        completion = "done",
        workspace = { mode = "current" },
      }, { source_workspace_id = ws.id })
      assert(run == nil and type(spawn_err) == "string")
      assert(helpers.read_file(idx_path) == corrupt_raw)
      assert(
        vim.fn.filereadable(ctx.repo .. "/.pide/runs.json") == 0,
        "corrupt runs-index.json must not leave an orphaned run in runs.json"
      )

      local ws_before = #workspace.list()
      local wt_before = util.run_git(ctx.repo, { "worktree", "list", "--porcelain" })
      local run_wt, wt_err = subagents.spawn({
        role = "worker",
        goal = "must fail before creating managed worktree",
        completion = "done",
        workspace = { mode = "worktree" },
      }, { source_workspace_id = ws.id })
      assert(run_wt == nil and type(wt_err) == "string")
      assert(helpers.read_file(idx_path) == corrupt_raw)
      assert(#workspace.list() == ws_before, "corrupt runs-index.json must not register worktree")
      assert(
        util.run_git(ctx.repo, { "worktree", "list", "--porcelain" }) == wt_before,
        "corrupt runs-index.json must not leak a git worktree"
      )
    end
  end)
end)

test(
  "restore_workspace preserves runs-index entries for failed, unreconciled, and unreadable execs",
  function()
    helpers.with_workspace(
      { prefix = "subagent-preserve-index", external_temp = true },
      function(ctx)
        local src_ws = ctx.ws
        local wt_bad = assert(workspace.create_managed({
          source_root = src_ws.root,
          name = "wt-bad",
          branch = "pide/wt-bad",
          base_ref = "HEAD",
          silent = true,
        }))
        local wt_dir = assert(workspace.create_managed({
          source_root = src_ws.root,
          name = "wt-dir",
          branch = "pide/wt-dir",
          base_ref = "HEAD",
          silent = true,
        }))
        local wt_dir_root = wt_dir.root
        assert(workspace.archive(wt_dir.id, { force = true }))

        vim.fn.writefile({ "{corrupt-runs" }, wt_bad.root .. "/.pide/runs.json")
        vim.fn.mkdir(wt_dir_root .. "/.pide/runs.json", "p")

        local idx_runs = {
          ["run-bad"] = {
            run_id = "run-bad",
            execution_workspace_id = wt_bad.id,
            execution_workspace_root = wt_bad.root,
            status = "completed",
            updated_at = 1,
          },
          ["run-dir"] = {
            run_id = "run-dir",
            execution_workspace_id = "ws-unopened-dir",
            execution_workspace_root = wt_dir_root,
            status = "completed",
            updated_at = 2,
          },
        }
        assert(src_ws.store:write_json("runs-index.json", { version = 1, runs = idx_runs }))

        subagents.reset()
        subagents.restore_workspace(src_ws)
        local after_src = read_json_file(src_ws.root .. "/.pide/runs-index.json")
        assert(after_src.runs["run-bad"] ~= nil, "failed open exec entry must be preserved")
        assert(after_src.runs["run-dir"] ~= nil, "directory runs.json entry must be preserved")

        -- External source reconciliation: reconcile src_ws first and preserve other open execs.
        local wt_ext = assert(workspace.create_managed({
          source_root = src_ws.root,
          name = "wt-ext",
          branch = "pide/wt-ext",
          base_ref = "HEAD",
          silent = true,
        }))
        local wt_other = assert(workspace.create_managed({
          source_root = src_ws.root,
          name = "wt-other",
          branch = "pide/wt-other",
          base_ref = "HEAD",
          silent = true,
        }))
        assert(src_ws.store:write_json("runs.json", {
          version = 1,
          runs = {
            ["run-src-own"] = {
              run_id = "run-src-own",
              provider = "pide",
              role = "worker",
              status = "completed",
              source_workspace_id = src_ws.id,
              execution_workspace_id = src_ws.id,
              execution_workspace_root = src_ws.root,
              created_at = 1,
              updated_at = 1,
            },
          },
        }))
        assert(wt_ext.store:write_json("runs.json", {
          version = 1,
          runs = {
            ["run-ext"] = {
              run_id = "run-ext",
              provider = "pide",
              role = "worker",
              status = "completed",
              source_workspace_id = src_ws.id,
              source_workspace_root = src_ws.root,
              execution_workspace_id = wt_ext.id,
              execution_workspace_root = wt_ext.root,
              created_at = 2,
              updated_at = 2,
            },
          },
        }))
        assert(src_ws.store:write_json("runs-index.json", {
          version = 1,
          runs = {
            ["run-src-own"] = {
              run_id = "run-src-own",
              execution_workspace_id = src_ws.id,
              execution_workspace_root = src_ws.root,
              status = "completed",
              updated_at = 1,
            },
            ["run-other-open"] = {
              run_id = "run-other-open",
              execution_workspace_id = wt_other.id,
              execution_workspace_root = wt_other.root,
              status = "completed",
              updated_at = 3,
            },
          },
        }))

        subagents.reset()
        subagents.restore_workspace(wt_ext)
        local after_ext = read_json_file(src_ws.root .. "/.pide/runs-index.json")
        assert(after_ext.runs["run-src-own"] ~= nil, "src_ws own run must be reconciled and kept")
        assert(after_ext.runs["run-ext"] ~= nil, "external exec run must be indexed")
        assert(
          after_ext.runs["run-other-open"] ~= nil,
          "unreconciled open exec entry must be preserved"
        )

        -- If src_ws runs.json itself is corrupt during external source reconciliation, preserve it.
        vim.fn.writefile({ "{corrupt-src-runs" }, src_ws.root .. "/.pide/runs.json")
        subagents.reset()
        subagents.restore_workspace(wt_ext)
        local after_corrupt_src = read_json_file(src_ws.root .. "/.pide/runs-index.json")
        assert(
          after_corrupt_src.runs["run-src-own"] ~= nil,
          "corrupt src_ws own index entry must be preserved"
        )
        assert(after_corrupt_src.runs["run-ext"] ~= nil)
        assert(after_corrupt_src.runs["run-other-open"] ~= nil)
      end
    )
  end
)

test(
  "spawn and open_subagent_create reject explicit empty, unknown, and archived workspace ids",
  function()
    helpers.with_workspace("subagent-explicit-ws-resolve", function(ctx)
      local ws = ctx.ws
      local wt_arch = assert(workspace.create_managed({
        source_root = ws.root,
        name = "wt-archived",
        branch = "pide/wt-archived",
        base_ref = "HEAD",
        silent = true,
      }))
      assert(workspace.archive(wt_arch.id, { force = true }))
      assert(workspace.switch(ws.id))

      local ws_before = #workspace.list()

      for _, bad_id in ipairs({ "", "ws-nonexistent", wt_arch.id }) do
        local r_src, err_src = subagents.spawn(
          { goal = "bad source", workspace = { mode = "current" } },
          { source_workspace_id = bad_id }
        )
        assert(r_src == nil and type(err_src) == "string")

        local r_exec_opt, err_exec_opt = subagents.spawn(
          { goal = "bad exec opt" },
          { source_workspace_id = ws.id, execution_workspace_id = bad_id }
        )
        assert(r_exec_opt == nil and type(err_exec_opt) == "string")

        local r_exec_pkg, err_exec_pkg = subagents.spawn(
          { goal = "bad exec pkg", workspace = { ws_id = bad_id } },
          { source_workspace_id = ws.id }
        )
        assert(r_exec_pkg == nil and type(err_exec_pkg) == "string")

        local form, form_err = ui.open_subagent_create({ source_workspace_id = bad_id })
        assert(form == nil and type(form_err) == "string")
      end

      assert(#workspace.list() == ws_before, "rejected workspace ids must not create worktrees")
    end)
  end
)

test("subagents.reset stops active runs before flushing runs-index.json", function()
  helpers.with_workspace("subagent-reset-flush", function(ctx)
    local ws = ctx.ws
    subagents.setup({ max_concurrency = 1 })

    local r1 = assert(subagents.spawn({
      role = "worker",
      goal = "HOLD:reset-flush",
      completion = "done",
      workspace = { mode = "current" },
    }, { source_workspace_id = ws.id }))
    assert(r1.status == "running")

    local r2 = assert(subagents.spawn({
      role = "worker",
      goal = "queued run cancelled on reset",
      completion = "done",
      workspace = { mode = "current" },
    }, { source_workspace_id = ws.id }))
    assert(r2.status == "queued")

    subagents.reset()

    local idx = read_json_file(ctx.repo .. "/.pide/runs-index.json")
    assert(idx and idx.runs and idx.runs[r1.run_id] and idx.runs[r2.run_id])
    assert(idx.runs[r1.run_id].status == "cancelled")
    assert(idx.runs[r2.run_id].status == "cancelled")
  end)
end)

test("restore_workspace propagates runs-index.json flush error", function()
  helpers.with_workspace({ prefix = "subagent-idx-flush-err", external_temp = true }, function(ctx)
    local ws = assert(workspace.open_default(ctx.repo, { silent = true }))
    assert(ws.store:write_json("runs.json", {
      version = 1,
      runs = {
        ["run-flush-err"] = {
          run_id = "run-flush-err",
          provider = "pide",
          role = "worker",
          status = "completed",
          source_workspace_id = ws.id,
          execution_workspace_id = ws.id,
          execution_workspace_root = ws.root,
          created_at = 1,
          updated_at = 1,
        },
      },
    }))

    subagents.reset()
    local orig_flush = ws.store.flush
    ws.store.flush = function(self, rel_path)
      self:cancel_pending(rel_path)
      return false, "simulated index flush failure"
    end
    local _, rest_err = subagents.restore_workspace(ws)
    ws.store.flush = orig_flush

    assert(rest_err == "simulated index flush failure")
  end)
end)

test(
  "subagent settles once across auto-retry recovery and exhaustion without burning max_turns",
  function()
    helpers.with_workspace({
      prefix = "subagent-settle-retry",
      reply_rules = {
        emit_agent_settled = true,
        rules = {
          {
            contains = "retry-ok",
            attempts = {
              {
                error = "529 overloaded",
                will_retry = true,
                after_events = {
                  {
                    type = "auto_retry_start",
                    attempt = 1,
                    maxAttempts = 2,
                    errorMessage = "529 overloaded",
                  },
                },
              },
              {
                reply = "subagent retry recovered",
                mid_events = {
                  { type = "auto_retry_end", success = true, attempt = 1 },
                },
                will_retry = false,
              },
            },
          },
          {
            contains = "retry-fail",
            attempts = {
              {
                error = "529 overloaded",
                will_retry = true,
                after_events = {
                  {
                    type = "auto_retry_start",
                    attempt = 1,
                    maxAttempts = 1,
                    errorMessage = "529 overloaded",
                  },
                },
              },
              {
                error = "529 overloaded",
                will_retry = false,
                after_events = {
                  {
                    type = "auto_retry_end",
                    success = false,
                    attempt = 1,
                    finalError = "subagent retries exhausted",
                  },
                },
              },
            },
          },
        },
      },
    }, function(ctx)
      local ws = ctx.ws
      local parent = assert(thread.create({ ws_id = ws.id, title = "RetryParent" }))
      local result_counts = {}
      local unsub = subagents.on_event(function(ev)
        if ev.type == "run_result" and ev.run_id then
          result_counts[ev.run_id] = (result_counts[ev.run_id] or 0) + 1
        end
      end)

      local r_ok = assert(subagents.spawn({
        goal = "retry-ok",
        workspace = { mode = "current" },
      }, {
        source_workspace_id = ws.id,
        execution_workspace_id = ws.id,
        parent_thread_id = parent.id,
        budget = { max_turns = 1 },
      }))
      wait_status(r_ok.run_id, "completed")
      assert(subagents.result(r_ok.run_id).summary == "subagent retry recovered")
      assert(result_counts[r_ok.run_id] == 1)

      local r_fail = assert(subagents.spawn({
        goal = "retry-fail",
        workspace = { mode = "current" },
      }, {
        source_workspace_id = ws.id,
        execution_workspace_id = ws.id,
        parent_thread_id = parent.id,
      }))
      wait_status(r_fail.run_id, "failed")
      assert(subagents.get(r_fail.run_id).reason == "subagent retries exhausted")
      assert(result_counts[r_fail.run_id] == 1)
      unsub()
    end)
  end
)

test("subagent settles once across overflow compaction and handled disposition", function()
  helpers.with_workspace({
    prefix = "subagent-settle-compact",
    reply_rules = {
      emit_agent_settled = true,
      rules = {
        {
          contains = "compact-continue",
          attempts = {
            {
              error = "context overflow",
              will_retry = false,
              after_events = {
                { type = "compaction_start", reason = "overflow" },
                {
                  type = "compaction_end",
                  reason = "overflow",
                  result = { summary = "compacted" },
                  aborted = false,
                  willRetry = true,
                },
              },
            },
            {
              reply = "subagent after compaction",
              will_retry = false,
            },
          },
        },
        {
          contains = "ext-handled",
          disposition = "handled",
        },
      },
    },
  }, function(ctx)
    local ws = ctx.ws
    local parent = assert(thread.create({ ws_id = ws.id, title = "CompactParent" }))
    local result_counts = {}
    local unsub = subagents.on_event(function(ev)
      if ev.type == "run_result" and ev.run_id then
        result_counts[ev.run_id] = (result_counts[ev.run_id] or 0) + 1
      end
    end)

    local r_cmp = assert(subagents.spawn({
      goal = "compact-continue",
      workspace = { mode = "current" },
    }, {
      source_workspace_id = ws.id,
      execution_workspace_id = ws.id,
      parent_thread_id = parent.id,
    }))
    wait_status(r_cmp.run_id, "completed")
    assert(subagents.result(r_cmp.run_id).summary == "subagent after compaction")
    assert(result_counts[r_cmp.run_id] == 1)

    local r_ext = assert(subagents.spawn({
      goal = "ext-handled",
      workspace = { mode = "current" },
    }, {
      source_workspace_id = ws.id,
      execution_workspace_id = ws.id,
      parent_thread_id = parent.id,
    }))
    wait_status(r_ext.run_id, "completed")
    assert(result_counts[r_ext.run_id] == 1)
    unsub()
  end)
end)

test("subagent stop and process exit settle once and emit confirmation resolution", function()
  helpers.with_workspace({
    prefix = "subagent-settle-terminal",
    reply_rules = {
      emit_agent_settled = true,
      rules = {
        {
          contains = "stop-pending-ui",
          prompt_dialogs = {
            {
              id = "sub-stop-ui",
              method = "confirm",
              title = "Run git push --force to origin/main?",
              irreversible = true,
            },
          },
        },
      },
    },
  }, function(ctx)
    local ws = ctx.ws
    local parent = assert(thread.create({ ws_id = ws.id, title = "TerminalParent" }))
    local result_counts = {}
    local resolved_sub_events = {}
    local resolved_thread_events = {}
    local unsub_sub = subagents.on_event(function(ev)
      if ev.type == "run_result" and ev.run_id then
        result_counts[ev.run_id] = (result_counts[ev.run_id] or 0) + 1
      elseif ev.type == "run_confirmation_resolved" then
        table.insert(resolved_sub_events, ev)
      end
    end)
    local unsub_th = thread.on_event(function(ev)
      if ev.type == "ui_request_resolved" then
        table.insert(resolved_thread_events, ev)
      end
    end)

    local r_stop = assert(subagents.spawn({
      goal = "stop-pending-ui",
      workspace = { mode = "current" },
    }, {
      source_workspace_id = ws.id,
      execution_workspace_id = ws.id,
      parent_thread_id = parent.id,
    }))
    local child = assert(thread.adopt_run(r_stop.run_id, {
      parent_thread_id = parent.id,
      execution_workspace_id = ws.id,
    }))
    helpers.wait_for(function()
      return child.status == "needs_input" and thread.pending_ui_request(child.id) ~= nil
    end, 3000, "adopted child should hold pending confirmation before stop")

    assert(subagents.stop(r_stop.run_id))
    wait_status(r_stop.run_id, "cancelled")
    assert(result_counts[r_stop.run_id] == 1)
    assert(#resolved_sub_events == 1 and resolved_sub_events[1].request_id == "sub-stop-ui")
    assert(#resolved_thread_events == 1 and resolved_thread_events[1].request_id == "sub-stop-ui")
    assert(thread.pending_ui_request(child.id) == nil)

    local r_exit = assert(subagents.spawn({
      goal = "HOLD:exit-once",
      workspace = { mode = "current" },
    }, {
      source_workspace_id = ws.id,
      execution_workspace_id = ws.id,
      parent_thread_id = parent.id,
    }))
    require("pide.transport_pi").stop_all({ grace_ms = 20, term_ms = 50 })
    wait_status(r_exit.run_id, "failed")
    assert(result_counts[r_exit.run_id] == 1)

    unsub_sub()
    unsub_th()
  end)
end)

test("controlled subagent concurrent prompt_dialogs survive >5s wait across APIs", function()
  helpers.with_workspace({
    prefix = "subagent-concurrent-ui-wait",
    trace_log = true,
    reply_rules = {
      emit_agent_settled = true,
      rules = {
        {
          contains = "dual-risk-ok",
          disposition = "started",
          prompt_dialogs = {
            {
              id = "sub-ui-a",
              method = "confirm",
              title = "Run git push --force to origin/main?",
              irreversible = true,
            },
            {
              id = "sub-ui-b",
              method = "confirm",
              title = "Delete branch release?",
              irreversible = true,
            },
          },
        },
      },
    },
  }, function(ctx)
    local ws = ctx.ws
    local parent = assert(thread.create({ ws_id = ws.id, title = "DualParentWait" }))

    local confirm_events = {}
    local resolved_events = {}
    local unsub_sub = subagents.on_event(function(ev)
      if ev.type == "run_needs_confirmation" then
        table.insert(confirm_events, ev)
      end
    end)
    local unsub_th = thread.on_event(function(ev)
      if ev.type == "ui_request_resolved" then
        table.insert(resolved_events, ev)
      end
    end)

    local run1 = assert(subagents.spawn({
      goal = "dual-risk-ok",
      workspace = { mode = "current" },
    }, {
      source_workspace_id = ws.id,
      execution_workspace_id = ws.id,
      parent_thread_id = parent.id,
    }))
    local child1 = assert(thread.adopt_run(run1.run_id, {
      parent_thread_id = parent.id,
      execution_workspace_id = ws.id,
    }))

    helpers.wait_for(function()
      return #confirm_events == 2 and child1.status == "needs_input"
    end, 3000, "expected both high-risk prompt_dialogs on controlled subagent")

    local head1 = thread.pending_ui_request(child1.id)
    assert(head1 ~= nil and head1.id == "sub-ui-a")
    assert(subagents.pending_ui_request(run1.run_id).id == "sub-ui-a")
    local key_a = confirm_events[1].request_key
    local key_b = confirm_events[2].request_key
    assert(type(key_a) == "string" and type(key_b) == "string" and key_a ~= key_b)

    local ok_amb1, err_amb1 = thread.extension_ui_response(child1.id, { confirmed = true })
    assert(ok_amb1 == false and err_amb1:find("multiple", 1, true))
    local ok_amb2, err_amb2 = thread.respond_ui(child1.id, { confirmed = true })
    assert(ok_amb2 == false and err_amb2:find("multiple", 1, true))

    -- Wait >5s before answering to prove controlled prompt_dialogs have no 5s RPC timeout.
    vim.wait(5100, function()
      return child1.status ~= "needs_input" or subagents.status(run1.run_id) ~= "running"
    end, 50)
    assert(child1.status == "needs_input" and subagents.status(run1.run_id) == "running")
    assert(thread.pending_ui_request(child1.id).id == "sub-ui-a")

    assert(thread.extension_ui_response(child1.id, { confirmed = true }, key_a))
    assert(child1.status == "needs_input")
    assert(thread.pending_ui_request(child1.id).id == "sub-ui-b")
    assert(subagents.pending_ui_request(run1.run_id).id == "sub-ui-b")

    assert(thread.respond_ui(child1.id, { confirmed = false }, key_b))
    wait_status(run1.run_id, "completed")
    assert(
      subagents.result(run1.run_id).summary
        == "concurrent:sub-ui-a=ui:confirmed:true,sub-ui-b=ui:confirmed:false"
    )
    assert(thread.pending_ui_request(child1.id) == nil)
    assert(#resolved_events == 2 and resolved_events[1].request_key == key_a)
    assert(resolved_events[2].request_key == key_b)

    local trace = helpers.read_jsonl(ctx.trace_log)
    local ui_frames = {}
    for _, rec in ipairs(trace) do
      if rec.kind == "command" and rec.type == "extension_ui_response" then
        table.insert(ui_frames, rec)
      end
    end
    assert(#ui_frames == 2, "expected exactly 2 extension_ui_response frames, got " .. #ui_frames)
    assert(ui_frames[1].id == "sub-ui-a" and ui_frames[1].confirmed == true)
    assert(ui_frames[2].id == "sub-ui-b" and ui_frames[2].confirmed == false)
    unsub_sub()
    unsub_th()
  end)
end)

test("controlled subagent expired UI request rejects late replies without hitting peers", function()
  helpers.with_workspace({
    prefix = "subagent-concurrent-ui-expiry",
    trace_log = true,
    reply_rules = {
      emit_agent_settled = true,
      rules = {
        {
          contains = "dual-risk-expire",
          concurrent_ui_requests = {
            {
              id = "sub-exp-a",
              method = "confirm",
              title = "Run git push --force to origin/main?",
              irreversible = true,
              timeout = 250,
            },
            {
              id = "sub-keep-b",
              method = "confirm",
              title = "Delete branch release?",
              irreversible = true,
            },
          },
        },
      },
    },
  }, function(ctx)
    local ws = ctx.ws
    local parent = assert(thread.create({ ws_id = ws.id, title = "DualParentExpiry" }))

    local confirm_events = {}
    local unsub = subagents.on_event(function(ev)
      if ev.type == "run_needs_confirmation" then
        table.insert(confirm_events, ev)
      end
    end)

    local run2 = assert(subagents.spawn({
      goal = "dual-risk-expire",
      workspace = { mode = "current" },
    }, {
      source_workspace_id = ws.id,
      execution_workspace_id = ws.id,
      parent_thread_id = parent.id,
    }))
    local child2 = assert(thread.adopt_run(run2.run_id, {
      parent_thread_id = parent.id,
      execution_workspace_id = ws.id,
    }))

    helpers.wait_for(function()
      return #confirm_events == 2 and child2.status == "needs_input"
    end, 3000, "expected expiring A and pending B on controlled subagent")

    local exp_key_a = confirm_events[1].request_key
    local keep_key_b = confirm_events[2].request_key

    helpers.wait_for(function()
      local head = thread.pending_ui_request(child2.id)
      return head ~= nil and head.id == "sub-keep-b"
    end, 2000, "expired A should advance controlled child pending_ui_request to B")

    local ok_l1, err_l1 = thread.extension_ui_response(child2.id, { confirmed = false }, exp_key_a)
    assert(ok_l1 == false and err_l1:find("expired", 1, true))
    local ok_l2, err_l2 = subagents.respond_ui(run2.run_id, { confirmed = false }, exp_key_a)
    assert(ok_l2 == false and err_l2:find("expired", 1, true))
    assert(
      child2.status == "needs_input" and thread.pending_ui_request(child2.id).id == "sub-keep-b"
    )

    assert(subagents.respond_ui(run2.run_id, { confirmed = true }, keep_key_b))
    wait_status(run2.run_id, "completed")
    assert(
      subagents.result(run2.run_id).summary
        == "concurrent:sub-exp-a=expired,sub-keep-b=ui:confirmed:true"
    )

    local trace = helpers.read_jsonl(ctx.trace_log)
    local ui_frames = {}
    for _, rec in ipairs(trace) do
      if rec.kind == "command" and rec.type == "extension_ui_response" then
        table.insert(ui_frames, rec)
      end
    end
    assert(#ui_frames == 1, "expected exactly 1 extension_ui_response frame, got " .. #ui_frames)
    assert(ui_frames[1].id == "sub-keep-b" and ui_frames[1].confirmed == true)
    unsub()
  end)
end)

local function install_spawn_worktree_spies(ctx)
  local counts = { spawn = 0, worktree = 0 }
  local orig_pi_spawn = transport_pi.spawn
  local orig_create_wt = workspace.create_managed
  transport_pi.spawn = function(...)
    counts.spawn = counts.spawn + 1
    return orig_pi_spawn(...)
  end
  workspace.create_managed = function(...)
    counts.worktree = counts.worktree + 1
    return orig_create_wt(...)
  end
  local function restore()
    transport_pi.spawn = orig_pi_spawn
    workspace.create_managed = orig_create_wt
  end
  ctx.on_cleanup("restore spawn/worktree spies", restore)
  return counts, restore
end

local function spawn_depth_one_child(ws, title)
  local parent = assert(thread.create({ ws_id = ws.id, title = title or "MainParent" }))
  local run = assert(
    subagents.spawn(
      { goal = "depth one child", workspace = { mode = "current" } },
      { source_workspace_id = ws.id, parent_thread_id = parent.id }
    )
  )
  local child = assert(thread.adopt_run(run.run_id, {
    parent_thread_id = parent.id,
    title = "DepthOneChild",
  }))
  wait_status(run.run_id, "completed")
  return parent, run, child
end

local function setup_explicit_exec_ws(ctx)
  local ws_a = ctx.ws
  local ws_b = assert(workspace.create_managed({
    source_root = ws_a.root,
    name = "exec-tree-b",
    branch = "feat/exec-tree-b",
    base_ref = "HEAD",
    silent = true,
  }))
  assert(workspace.switch(ws_a.id))
  local seen_cwds = {}
  local orig_pi_spawn = transport_pi.spawn
  transport_pi.spawn = function(opts)
    table.insert(seen_cwds, opts.cwd)
    return orig_pi_spawn(opts)
  end
  ctx.on_cleanup("restore transport_pi.spawn", function()
    transport_pi.spawn = orig_pi_spawn
  end)
  return ws_a, ws_b, seen_cwds
end

test(
  "max_depth=1 rejects nested form dispatch without side effects or parent quota loss",
  function()
    helpers.with_workspace("subagent-depth-nested-form", function(ctx)
      local ws = ctx.ws
      subagents.setup({ max_depth = 1, max_spawns_per_thread = 2 })
      local parent = assert(thread.create({ ws_id = ws.id, title = "RootParent" }))

      local root_form = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_workspace_id = ws.id,
        task = {
          goal = "depth one child",
          workspace = { mode = "current", ws_id = ws.id },
        },
      }))
      local root_res, root_err = root_form.submit()
      assert(root_res ~= nil and root_err == nil, tostring(root_err))
      assert(root_res.run.depth == 1)
      wait_status(root_res.run.run_id, "completed")
      local child = root_res.thread

      local spies, restore_spies = install_spawn_worktree_spies(ctx)
      local ws_before = #workspace.list()

      local nested_form = assert(ui.open_subagent_create({
        parent_thread_id = child.id,
        source_workspace_id = ws.id,
        task = { goal = "nested via form" },
      }))
      local nested_res, nested_err = nested_form.submit()
      assert(nested_res == nil and tostring(nested_err):find("max_depth_exceeded", 1, true))
      nested_form.close()
      assert(spies.spawn == 0 and spies.worktree == 0 and #workspace.list() == ws_before)

      restore_spies()
      local second_ok, second_err = subagents.spawn(
        { goal = "legitimate second parent run", workspace = { mode = "current" } },
        { source_workspace_id = ws.id, parent_thread_id = parent.id }
      )
      assert(second_ok ~= nil and second_err == nil, tostring(second_err))
      wait_status(second_ok.run_id, "completed")
    end)
  end
)

test("spawn rejects spoofed depth, unknown parent_run_id, and mismatched parent pair", function()
  helpers.with_workspace("subagent-depth-spoof-params", function(ctx)
    local ws = ctx.ws
    subagents.setup({ max_depth = 1 })
    local parent, root_run, child = spawn_depth_one_child(ws, "SpoofParent")
    local spies = install_spawn_worktree_spies(ctx)
    local ws_before = #workspace.list()

    local spoof_depth, err_sd = subagents.spawn({ goal = "spoof depth" }, {
      source_workspace_id = ws.id,
      parent_thread_id = child.id,
      depth = 1,
    })
    assert(spoof_depth == nil and tostring(err_sd):find("parent_chain_mismatch", 1, true))

    local spoof_run, err_sr = subagents.spawn({ goal = "spoof run id" }, {
      source_workspace_id = ws.id,
      parent_thread_id = child.id,
      parent_run_id = "run-spoofed-nonexistent",
    })
    assert(spoof_run == nil and tostring(err_sr):find("parent_chain_mismatch", 1, true))

    local spoof_pair, err_sp = subagents.spawn({ goal = "contradictory pair" }, {
      source_workspace_id = ws.id,
      parent_thread_id = parent.id,
      parent_run_id = root_run.run_id,
    })
    assert(spoof_pair == nil and tostring(err_sp):find("parent_chain_mismatch", 1, true))

    assert(spies.spawn == 0 and spies.worktree == 0 and #workspace.list() == ws_before)
  end)
end)

test("max_depth=1 rejects spawn_fanout from depth-1 child thread with zero side effects", function()
  helpers.with_workspace("subagent-depth-child-fanout", function(ctx)
    local ws = ctx.ws
    subagents.setup({ max_depth = 1 })
    local _, _, child = spawn_depth_one_child(ws, "FanoutParent")
    local spies = install_spawn_worktree_spies(ctx)
    local ws_before = #workspace.list()

    local fan_runs, fan_err = subagents.spawn_fanout(
      { { goal = "fan child 1" }, { goal = "fan child 2" } },
      { source_workspace_id = ws.id, parent_thread_id = child.id }
    )
    assert(fan_runs == nil and tostring(fan_err):find("max_depth_exceeded", 1, true))
    assert(spies.spawn == 0 and spies.worktree == 0 and #workspace.list() == ws_before)
  end)
end)

test("max_depth=1 rejects Reviewer dispatch from depth-1 child thread", function()
  helpers.with_workspace("subagent-depth-reviewer", function(ctx)
    local ws = ctx.ws
    subagents.setup({ max_depth = 1 })
    local _, _, child = spawn_depth_one_child(ws)
    local spies = install_spawn_worktree_spies(ctx)
    local ws_before = #workspace.list()

    local rev_res, rev_err = review.start_reviewer_run({
      ws_id = ws.id,
      thread_id = child.id,
      scope = { kind = "uncommitted", base_ref = "HEAD" },
      axes = { standards = true, spec = false },
      silent = true,
    })
    assert(rev_res == nil and tostring(rev_err):find("max_depth_exceeded", 1, true))
    assert(spies.spawn == 0 and spies.worktree == 0 and #workspace.list() == ws_before)
  end)
end)

test(
  "max_depth=1 rejects single and parallel Plan item delegation from depth-1 child thread",
  function()
    helpers.with_workspace("subagent-depth-plan", function(ctx)
      local ws = ctx.ws
      subagents.setup({ max_depth = 1 })
      local _, _, child = spawn_depth_one_child(ws)
      assert(thread.set_plan(
        child.id,
        thread.new_plan({
          goal = "Child plan",
          items = { { id = "p1", title = "Nested step", status = "pending" } },
        })
      ))

      local spies = install_spawn_worktree_spies(ctx)
      local ws_before = #workspace.list()

      local plan_form = assert(ui.open_plan_item_dispatch(child.id, "p1"))
      local plan_res, plan_err = plan_form.submit({ interactive = false })
      assert(plan_res == nil and tostring(plan_err):find("max_depth_exceeded", 1, true))
      plan_form.close()
      assert(thread.find_plan_item(thread.get_plan(child.id), "p1").status == "pending")

      local fan_res, fan_err = ui.dispatch_unblocked_plan_steps(child.id, { confirm = true })
      assert(fan_res == nil and tostring(fan_err):find("max_depth_exceeded", 1, true))
      assert(thread.find_plan_item(thread.get_plan(child.id), "p1").status == "pending")
      assert(spies.spawn == 0 and spies.worktree == 0 and #workspace.list() == ws_before)
    end)
  end
)

test(
  "restore_workspace preserves parent chain depth enforcement across API, form, and Reviewer",
  function()
    helpers.with_workspace("subagent-depth-restore", function(ctx)
      local ws = ctx.ws
      local repo_root = ws.root
      subagents.setup({ max_depth = 1 })
      local _, _, child = spawn_depth_one_child(ws)
      local saved_child_id = child.id

      subagents.flush()
      review.reset()
      subagents.reset()
      thread.reset()
      workspace.reset()

      local ws_reopened = assert(workspace.open_default(repo_root, { silent = true }))
      assert(select(2, subagents.restore_workspace(ws_reopened)) == nil)
      assert(select(2, thread.restore_workspace(ws_reopened)) == nil)
      assert(select(2, review.restore_workspace(ws_reopened)) == nil)
      subagents.setup({ max_depth = 1 })

      local spies = install_spawn_worktree_spies(ctx)
      local ws_before = #workspace.list()

      local post_api, post_api_err = subagents.spawn({ goal = "nested after restore" }, {
        source_workspace_id = ws_reopened.id,
        parent_thread_id = saved_child_id,
      })
      assert(post_api == nil and tostring(post_api_err):find("max_depth_exceeded", 1, true))

      local post_form = assert(ui.open_subagent_create({
        parent_thread_id = saved_child_id,
        source_workspace_id = ws_reopened.id,
        task = { goal = "nested form after restore" },
      }))
      local post_form_res, post_form_err = post_form.submit({ interactive = false })
      assert(post_form_res == nil and tostring(post_form_err):find("max_depth_exceeded", 1, true))
      post_form.close()

      local post_rev, post_rev_err = review.start_reviewer_run({
        ws_id = ws_reopened.id,
        thread_id = saved_child_id,
        scope = { kind = "uncommitted", base_ref = "HEAD" },
        axes = { standards = true, spec = false },
        silent = true,
      })
      assert(post_rev == nil and tostring(post_rev_err):find("max_depth_exceeded", 1, true))
      assert(spies.spawn == 0 and spies.worktree == 0 and #workspace.list() == ws_before)
    end)
  end
)

test("spawn_fanout enforces max_spawns_per_thread upfront before creating worktrees", function()
  helpers.with_workspace("subagent-fanout-quota-upfront", function(ctx)
    local ws = ctx.ws
    subagents.setup({ max_spawns_per_thread = 2 })
    local spies, restore_spies = install_spawn_worktree_spies(ctx)

    local rejected, rej_err = subagents.spawn_fanout(
      { { goal = "one" }, { goal = "two" }, { goal = "three" } },
      { source_workspace_id = ws.id, parent_thread_id = "th-fanout-cap" }
    )
    assert(rejected == nil and tostring(rej_err):find("max_spawns_per_thread_exceeded", 1, true))
    assert(spies.spawn == 0 and spies.worktree == 0)

    restore_spies()
    local ok_runs, ok_err = subagents.spawn_fanout(
      { { goal = "one" }, { goal = "two" } },
      { source_workspace_id = ws.id, parent_thread_id = "th-fanout-cap" }
    )
    assert(ok_runs ~= nil and ok_err == nil and #ok_runs == 2, tostring(ok_err))
    wait_status(ok_runs[1].run_id, "completed")
    wait_status(ok_runs[2].run_id, "completed")
  end)
end)

test("explicit execution workspace B ignores unrelated untracked note in source A", function()
  helpers.with_workspace({
    prefix = "subagent-exec-ws-unrelated",
    files = { ["app.lua"] = { "local a = 1", "return a" } },
  }, function(ctx)
    local ws_a, ws_b, seen_cwds = setup_explicit_exec_ws(ctx)
    vim.fn.mkdir(ws_a.root .. "/notes", "p")
    vim.fn.writefile({ "personal scratch" }, ws_a.root .. "/notes/scratch note.md")

    local ok_run, ok_err = subagents.spawn({
      goal = "run clean task in B",
      workspace = { mode = "worktree", ws_id = ws_b.id },
    }, { source_workspace_id = ws_a.id })
    assert(ok_run ~= nil and ok_err == nil, tostring(ok_err))
    assert(ok_run.execution_workspace_id == ws_b.id)
    assert(#seen_cwds == 1 and util.path_eq(seen_cwds[1], ws_b.root))
    wait_status(ok_run.run_id, "completed")
  end)
end)

test(
  "explicit execution workspace B conflicts on missing required untracked attachment in A",
  function()
    helpers.with_workspace({
      prefix = "subagent-exec-ws-attachment",
      files = { ["app.lua"] = { "local a = 1", "return a" } },
    }, function(ctx)
      local ws_a, ws_b, seen_cwds = setup_explicit_exec_ws(ctx)
      vim.fn.mkdir(ws_a.root .. "/notes", "p")
      vim.fn.writefile({ "spec body" }, ws_a.root .. "/notes/required spec.md")

      local att_run, att_conflict = subagents.spawn({
        goal = "needs untracked attachment",
        attachments = { { kind = "artifact", path = "notes/required spec.md" } },
        workspace = { mode = "worktree", ws_id = ws_b.id },
      }, { source_workspace_id = ws_a.id })
      assert(att_run == nil)
      assert(type(att_conflict) == "table" and att_conflict.code == "workspace_input_conflict")
      assert(vim.tbl_contains(att_conflict.files, "notes/required spec.md"))
      assert(util.path_eq(att_conflict.source_root, ws_a.root))
      assert(util.path_eq(att_conflict.execution_root, ws_b.root))
      assert(#seen_cwds == 0, "conflict must not spawn a process")
    end)
  end
)

test("explicit execution workspace B conflicts on unsaved dirty target buffer in A", function()
  helpers.with_workspace({
    prefix = "subagent-exec-ws-unsaved",
    files = { ["app.lua"] = { "local a = 1", "return a" } },
  }, function(ctx)
    local ws_a, ws_b, seen_cwds = setup_explicit_exec_ws(ctx)
    local buf = vim.fn.bufadd(ws_a.root .. "/app.lua")
    vim.fn.bufload(buf)
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "local a = 999 -- unsaved" })

    local dirty_run, dirty_conflict = subagents.spawn({
      goal = "needs unsaved app.lua",
      target_files = { "app.lua" },
      workspace = { mode = "worktree", ws_id = ws_b.id },
    }, { source_workspace_id = ws_a.id })
    vim.api.nvim_buf_delete(buf, { force = true })

    assert(dirty_run == nil)
    assert(type(dirty_conflict) == "table" and dirty_conflict.code == "workspace_input_conflict")
    assert(dirty_conflict.reason_code == "unsaved_dirty_buffer")
    assert(vim.tbl_contains(dirty_conflict.files, "app.lua"))
    assert(#seen_cwds == 0)
  end)
end)

test("explicit execution workspace B scopes conflicts for renamed path with spaces", function()
  helpers.with_workspace({
    prefix = "subagent-exec-ws-renamed",
    files = {
      ["app.lua"] = { "local a = 1", "return a" },
      ["dir one/old name.lua"] = { "return 'v1'" },
    },
  }, function(ctx)
    local ws_a, ws_b, seen_cwds = setup_explicit_exec_ws(ctx)
    assert(util.run_git(ws_a.root, { "mv", "dir one/old name.lua", "dir one/new name.lua" }))

    local unrel_run, unrel_err = subagents.spawn({
      goal = "unrelated to renamed file",
      target_files = { "app.lua" },
      workspace = { mode = "worktree", ws_id = ws_b.id },
    }, { source_workspace_id = ws_a.id })
    assert(unrel_run ~= nil and unrel_err == nil, tostring(unrel_err))
    assert(util.path_eq(seen_cwds[1], ws_b.root))
    wait_status(unrel_run.run_id, "completed")

    local ren_run, ren_conflict = subagents.spawn({
      goal = "requires renamed file",
      attachments = { { kind = "artifact", path = "dir one/new name.lua" } },
      workspace = { mode = "worktree", ws_id = ws_b.id },
    }, { source_workspace_id = ws_a.id })
    assert(ren_run == nil)
    assert(type(ren_conflict) == "table" and ren_conflict.code == "workspace_input_conflict")
    assert(vim.tbl_contains(ren_conflict.files, "dir one/new name.lua"))
    assert(#seen_cwds == 1)
  end)
end)

test(
  "ui.open_subagent_create presents actionable workspace conflict choices without silent cwd swap",
  function()
    helpers.with_workspace("subagent-ui-conflict-choices", function(ctx)
      local ws_a, ws_b, seen_cwds = setup_explicit_exec_ws(ctx)
      local parent = assert(thread.create({ ws_id = ws_a.id, title = "ConflictHost" }))

      vim.fn.mkdir(ws_a.root .. "/notes", "p")
      vim.fn.writefile({ "needed" }, ws_a.root .. "/notes/spec.md")

      local spawned_results = {}
      local form = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_workspace_id = ws_a.id,
        task = {
          goal = "conflict choice test",
          attachments = { { kind = "artifact", path = "notes/spec.md" } },
          workspace = { mode = "worktree", ws_id = ws_b.id },
        },
        on_spawn = function(res)
          table.insert(spawned_results, res)
        end,
      }))

      local res1, conflict = form.submit()
      assert(
        res1 == nil and type(conflict) == "table" and conflict.code == "workspace_input_conflict"
      )
      assert(#seen_cwds == 0)

      local picker = assert(ui.floats.active_floats()[2], "expected conflict choice picker")
      local picker_text = helpers.buf_text(picker.buf)
      assert(picker_text:find("notes/spec.md", 1, true))
      assert(picker_text:find("Continue in execution workspace", 1, true))
      assert(picker_text:find("Explicitly share source workspace", 1, true))
      assert(picker_text:find("Cancel", 1, true))

      local picker_lines = vim.api.nvim_buf_get_lines(picker.buf, 0, -1, false)
      local cancel_row, continue_row, share_row
      for i, line in ipairs(picker_lines) do
        if line:find("Continue in execution workspace", 1, true) then
          continue_row = i
        elseif line:find("Explicitly share source workspace", 1, true) then
          share_row = i
        elseif line:find("Cancel", 1, true) then
          cancel_row = i
        end
      end
      assert(continue_row and share_row and cancel_row)
      vim.api.nvim_win_set_cursor(picker.win, { cancel_row, 0 })
      picker.confirm()
      assert(form.is_open() and form.get_state().goal == "conflict choice test")
      assert(#seen_cwds == 0)

      assert(select(2, form.submit()).code == "workspace_input_conflict")
      local picker2 = assert(ui.floats.active_floats()[2])
      vim.api.nvim_win_set_cursor(picker2.win, { continue_row, 0 })
      picker2.confirm()
      assert(#spawned_results == 1)
      assert(spawned_results[1].run.execution_workspace_id == ws_b.id)
      assert(util.path_eq(seen_cwds[1], ws_b.root))
      wait_status(spawned_results[1].run.run_id, "completed")

      local form2 = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_workspace_id = ws_a.id,
        task = {
          goal = "explicit share A",
          attachments = { { kind = "artifact", path = "notes/spec.md" } },
          workspace = { mode = "worktree", ws_id = ws_b.id },
        },
        on_spawn = function(res)
          table.insert(spawned_results, res)
        end,
      }))
      assert(select(2, form2.submit()).code == "workspace_input_conflict")
      local picker3 = assert(ui.floats.active_floats()[2])
      vim.api.nvim_win_set_cursor(picker3.win, { share_row, 0 })
      picker3.confirm()
      assert(#spawned_results == 2)
      assert(spawned_results[2].run.execution_workspace_id == ws_a.id)
      assert(spawned_results[2].run.workspace_resolution.shared_file_warning == true)
      assert(util.path_eq(seen_cwds[2], ws_a.root))
      wait_status(spawned_results[2].run.run_id, "completed")
    end)
  end
)

test("ui.open_subagent_create restricts context_mode to native provider capabilities", function()
  helpers.with_workspace("subagent-context-mode-native", function(ctx)
    local ws = ctx.ws
    local parent = assert(thread.create({ ws_id = ws.id, title = "CapHost" }))

    local form = assert(ui.open_subagent_create({
      parent_thread_id = parent.id,
      source_workspace_id = ws.id,
      task = {
        goal = "Keep native goal",
        instructions = "Keep native notes",
        context_mode = "fork",
        fork_entry_id = "e-1",
        workspace = { mode = "current", ws_id = ws.id },
      },
    }))
    local st = form.get_state()
    assert(st.context_mode == "fresh" and st.fork_entry_id == nil)
    assert(st.goal == "Keep native goal" and st.instructions == "Keep native notes")

    vim.api.nvim_win_set_cursor(form.win, { form.field_rows.context_mode, 0 })
    vim.api.nvim_feedkeys(" ", "x", false)
    assert(form.get_state().context_mode == "fresh")

    form.edit_current()
    local ctx_picker = assert(ui.floats.active_floats()[2])
    local ctx_picker_text = helpers.buf_text(ctx_picker.buf)
    assert(ctx_picker_text:find("fresh", 1, true))
    assert(not ctx_picker_text:find("fork", 1, true))
    assert(not ctx_picker_text:find("compact", 1, true))
    ctx_picker.close()

    local set_ok, set_err = form.set_field("context_mode", "compact")
    assert(set_ok == false and tostring(set_err):find("unsupported context_mode", 1, true))
    form.close()
  end)
end)

test(
  "ui.open_subagent_create rejects unsupported context_mode after mid-form capability fallback",
  function()
    helpers.with_workspace("subagent-context-mode-fallback", function(ctx)
      local ws = ctx.ws
      local parent = assert(thread.create({ ws_id = ws.id, title = "FallbackHost" }))

      local allow_extended = true
      local orig_caps = subagents.capabilities
      subagents.capabilities = function(provider_name)
        local caps = orig_caps(provider_name)
        if allow_extended then
          caps.optional.context_modes = { "fresh", "fork", "compact" }
        end
        return caps
      end
      ctx.on_cleanup("restore subagents.capabilities", function()
        subagents.capabilities = orig_caps
      end)

      local form = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_workspace_id = ws.id,
        spawn_opts = { provider = "pi-subagents" },
        task = {
          goal = "Preserved across fallback",
          instructions = "Important constraints",
          context_mode = "fork",
          fork_entry_id = "e-42",
          workspace = { mode = "current", ws_id = ws.id },
        },
      }))
      assert(form.get_state().context_mode == "fork")

      allow_extended = false
      local bad_res, bad_err = form.submit()
      assert(bad_res == nil and tostring(bad_err):find("unsupported context_mode", 1, true))
      assert(form.is_open())
      local preserved = form.get_state()
      assert(preserved.goal == "Preserved across fallback")
      assert(preserved.instructions == "Important constraints")
      assert(helpers.buf_text(form.buf):find("unsupported", 1, true))

      vim.api.nvim_win_set_cursor(form.win, { form.field_rows.context_mode, 0 })
      vim.api.nvim_feedkeys(" ", "x", false)
      assert(form.get_state().context_mode == "fresh")
      assert(form.get_state().fork_entry_id == nil)
      assert(form.get_state().goal == "Preserved across fallback")

      local ok_res, ok_err = form.submit()
      assert(ok_res ~= nil and ok_err == nil, tostring(ok_err))
      assert(ok_res.task_package.context_mode == "fresh")
      assert(ok_res.task_package.goal == "Preserved across fallback")
      wait_status(ok_res.run.run_id, "completed")
    end)
  end
)

test(
  "standalone thread.fork remains available despite native subagent fresh-only context_modes",
  function()
    helpers.with_workspace("subagent-standalone-thread-fork", function(ctx)
      local parent = assert(thread.create({ ws_id = ctx.ws.id, title = "ForkHost" }))
      assert(thread.send(parent.id, "seed message for standalone fork"))
      helpers.wait_for(function()
        return parent.status == "idle"
      end, 3000, "parent thread should settle")

      local forked, fork_err = thread.fork(parent.id, { title = "StandaloneFork" })
      assert(forked ~= nil and fork_err == nil, tostring(fork_err))
      assert(forked.origin == "fork" and forked.parent_id == parent.id)
    end)
  end
)

for _, t in ipairs(tests) do
  local ok, err = pcall(t.fn)
  if not ok then
    io.stderr:write(string.format("FAIL: %s\n%s\n", t.name, tostring(err)))
    vim.cmd("cquit 1")
  end
  print("PASS: " .. t.name)
end

print(string.format("subagents tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
