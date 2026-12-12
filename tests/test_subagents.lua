local pide = require("pide")
local config = require("pide.config")
local health = require("pide.health")
local subagents = require("pide.subagents")
local thread = require("pide.thread")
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
      assert(subagents.result(run.run_id).summary == "echo:fallback check")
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
  "explicit cross-workspace target reuses prebuilt worktree when clean and downgrades when dirty",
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
      local downgraded_wt, dg_err = subagents.spawn({
        goal = "cross ws must still check source isolation",
        workspace = { mode = "worktree", ws_id = existing_wt.id },
      }, { source_workspace_id = ws.id, silent = true })
      assert(downgraded_wt ~= nil, tostring(dg_err))
      assert(downgraded_wt.execution_workspace_id == ws.id)
      assert(downgraded_wt.workspace_resolution.decision == "disable_isolation")
      assert(downgraded_wt.workspace_resolution.effective_mode == "current")
      assert(downgraded_wt.workspace_resolution.downgraded == true)
      assert(downgraded_wt.workspace_resolution.reason_code == "uncommitted_changes")
      wait_status(downgraded_wt.run_id, "completed")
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
