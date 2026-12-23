--- Integration tests for subagent dispatch, worktrees, fanout, limits, settlement, and autonomy.
local subagents = require("pide.subagents")
local thread = require("pide.thread")
local transport_pi = require("pide.transport_pi")
local util = require("pide.util")
local workspace = require("pide.workspace")

local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local suite = helpers.new_suite("subagents dispatch")
local test = suite.test
local assert_eq = helpers.assert_eq
local assert_contains = helpers.assert_contains

local CUR_WS = { mode = "current" }

local function wait_status(run_id, expected, timeout_ms)
  helpers.wait_for(
    function()
      return subagents.status(run_id) == expected
    end,
    timeout_ms or 5000,
    string.format(
      "run %s expected status %s, got %s",
      tostring(run_id),
      tostring(expected),
      tostring(subagents.status(run_id))
    )
  )
end

local function with_dispatch_ws(opts, fn)
  local ws_opts = type(opts) == "string" and { prefix = opts } or vim.deepcopy(opts)
  if ws_opts.skip_git_cache_refresh == nil then
    ws_opts.skip_git_cache_refresh = true
  end
  helpers.with_workspace(ws_opts, fn)
end

local function capture_clients(ctx)
  local clients = {}
  local orig_spawn = transport_pi.spawn
  transport_pi.spawn = function(opts)
    local client, err = orig_spawn(opts)
    if client then
      table.insert(clients, client)
    end
    return client, err
  end
  ctx.on_cleanup("restore transport_pi.spawn", function()
    transport_pi.spawn = orig_spawn
  end)
  return clients
end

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
  return vim.tbl_contains(argv or {}, flag)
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

local function spawn_depth_one_child(ws, title)
  local parent = assert(thread.create({ ws_id = ws.id, title = title or "MainParent" }))
  local run = assert(
    subagents.spawn(
      { goal = "depth one child", workspace = CUR_WS },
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

local function count_ui_response_frames(trace_log)
  local frames = {}
  for _, rec in ipairs(helpers.read_jsonl(trace_log)) do
    if rec.kind == "command" and rec.type == "extension_ui_response" then
      table.insert(frames, rec)
    end
  end
  return frames
end

-- Native spawn, CLI isolation, and lifecycle controls

test(
  "native spawn creates flat peer session with tools enabled and leaves main thread clean",
  function()
    with_dispatch_ws("subagent-native-spawn", function(ctx)
      local ws = ctx.ws
      local run = assert(subagents.spawn({
        goal = "EDIT:notes/from_subagent.txt:created by native subagent",
        completion = "File exists",
        dedupe_key = "dedupe-native-1",
      }, {
        source_workspace_id = ws.id,
        execution_workspace_id = ws.id,
        parent_thread_id = "th-parent-1",
        model = "mock-sonnet",
        thinking = "medium",
      }))
      wait_status(run.run_id, "completed")

      local expected_dir = util.normalize_path(ws.root .. "/.pide/sessions")
      local actual_dir = util.normalize_path(vim.fn.fnamemodify(run.session_file, ":h"))
      assert(util.path_eq(actual_dir, expected_dir))
      assert_eq(
        vim.fn.readfile(ws.root .. "/notes/from_subagent.txt")[1],
        "created by native subagent"
      )
      local res = assert(subagents.result(run.run_id))
      assert_eq(res.summary, "edited notes/from_subagent.txt")
      assert_contains(res.evidence, "notes/from_subagent.txt")

      local th = assert(thread.create(ws.id, { title = "MainThread" }))
      assert(thread.send(th.id, "hello main"))
      helpers.wait_for(function()
        return thread.get(th.id).status == "idle"
      end)
      local main_argv = read_session_header(thread.get(th.id).session_file).argv
      assert_eq(has_arg(main_argv, "-ne"), false)
      assert_eq(has_arg(main_argv, "-e"), false)
      assert_eq(has_arg(main_argv, "--exclude-tools"), false)
      assert_eq(has_arg(main_argv, "--tools"), false)
    end)
  end
)

test("native provider applies CLI isolation flags for default, extensions, and tools", function()
  with_dispatch_ws("subagent-isolation-flags", function(ctx)
    local ws = ctx.ws
    local default_run = assert(
      subagents.spawn(
        { goal = "default isolation", workspace = CUR_WS },
        { source_workspace_id = ws.id }
      )
    )
    wait_status(default_run.run_id, "completed")
    local def_argv = read_session_header(default_run.session_file).argv
    assert_eq(has_arg(def_argv, "-ne"), true)
    assert_eq(has_arg(def_argv, "-e"), false)
    assert_eq(has_arg(def_argv, "--no-tools"), false)

    local ext_run = assert(subagents.spawn({
      goal = "explicit extensions and tools",
      tools = { "read", "grep" },
      workspace = CUR_WS,
    }, {
      source_workspace_id = ws.id,
      extensions = { "/opt/ext/custom.ts", "builtin:mcp" },
    }))
    wait_status(ext_run.run_id, "completed")
    local ext_argv = read_session_header(ext_run.session_file).argv
    assert_eq(has_arg(ext_argv, "-ne"), true)
    assert_eq(arg_values(ext_argv, "-e"), { "/opt/ext/custom.ts", "builtin:mcp" })
    assert_eq(
      arg_values(ext_argv, "--exclude-tools"),
      { "subagent*,contact_supervisor,structured_output,bg_wait" }
    )
    assert_eq(arg_values(ext_argv, "--tools"), { "read,grep" })
  end)
end)

test("native provider merges config-driven extensions, tools, and exclude_tools options", function()
  with_dispatch_ws("subagent-config-isolation", function(ctx)
    local ws = ctx.ws
    local seen_opts = {}
    local orig_spawn = transport_pi.spawn
    transport_pi.spawn = function(opts)
      table.insert(seen_opts, vim.deepcopy(opts))
      return nil, "spy_abort"
    end
    ctx.on_cleanup("restore transport_pi.spawn", function()
      transport_pi.spawn = orig_spawn
    end)

    subagents.setup({
      extensions = { "/cfg/ext.ts" },
      tools = { "read", "grep" },
      exclude_tools = { "bash" },
    })
    subagents.spawn({ goal = "cfg defaults", workspace = CUR_WS }, { source_workspace_id = ws.id })
    subagents.spawn(
      { goal = "task override", tools = { "ls", "find" }, workspace = CUR_WS },
      { source_workspace_id = ws.id, exclude_tools = { "write", "bash" } }
    )
    subagents.setup({ extensions = nil, tools = nil, exclude_tools = { "bash" } })
    subagents.spawn({ goal = "no ext", workspace = CUR_WS }, { source_workspace_id = ws.id })

    assert_eq(#seen_opts, 3)
    assert_eq(seen_opts[1].extensions, { "/cfg/ext.ts" })
    assert_eq(seen_opts[1].tools, { "read", "grep" })
    assert_eq(
      seen_opts[1].exclude_tools,
      { "subagent*", "contact_supervisor", "structured_output", "bg_wait", "bash" }
    )
    assert_eq(seen_opts[2].tools, { "ls", "find" })
    assert_eq(
      seen_opts[2].exclude_tools,
      { "subagent*", "contact_supervisor", "structured_output", "bg_wait", "bash", "write" }
    )
    assert_eq(seen_opts[3].extensions, nil)
    assert_eq(seen_opts[3].tools, nil)
    assert_eq(seen_opts[3].exclude_tools, { "bash" })
  end)
end)

test("subagents steer redirects gated running turn and emits status and result events", function()
  with_dispatch_ws({
    prefix = "subagent-steer",
    reply_rules = {
      rules = {
        { contains = "slow initial", gate = "steer-init", reply = "initial reply" },
        { contains = "steer final", reply = "steered summary" },
      },
    },
  }, function(ctx)
    local clients = capture_clients(ctx)
    local seen_status, seen_results = {}, {}
    local unsub = subagents.on_event(function(ev)
      if ev.type == "run_status" then
        table.insert(seen_status, ev)
      elseif ev.type == "run_result" then
        table.insert(seen_results, ev)
      end
    end)
    ctx.on_cleanup("unsub", unsub)

    local run = assert(
      subagents.spawn(
        { goal = "slow initial task", dedupe_key = "steer-dedupe", workspace = CUR_WS },
        { source_workspace_id = ctx.ws.id, parent_thread_id = "th-p" }
      )
    )
    assert_eq(subagents.status(run.run_id), "running")
    local ok_steer, steer_err = subagents.steer(run.run_id, "steer final")
    assert_eq(ok_steer, true)
    assert_eq(steer_err, nil)
    assert(helpers.release_gate(clients[1], "steer-init"))

    wait_status(run.run_id, "completed")
    assert_eq(#subagents.active_runs(ctx.ws.id), 0)
    assert_eq(subagents.result(run.run_id).summary, "steered summary")
    assert(#seen_status >= 2)
    assert_eq(#seen_results, 1)
    assert_eq(seen_results[1].parent_thread_id, "th-p")
    assert_eq(seen_results[1].dedupe_key, "steer-dedupe")
  end)
end)

test(
  "subagents interrupt, stop, stop status validation, and stop_all manage active runs",
  function()
    with_dispatch_ws("subagent-controls", function(ctx)
      local ws = ctx.ws
      local r_intr = assert(
        subagents.spawn({ goal = "HOLD:intr", workspace = CUR_WS }, { source_workspace_id = ws.id })
      )
      assert_eq(subagents.interrupt(r_intr.run_id), true)
      wait_status(r_intr.run_id, "cancelled")
      assert_eq(subagents.get(r_intr.run_id).reason, "interrupted")

      local r_stop = assert(
        subagents.spawn({ goal = "HOLD:stop", workspace = CUR_WS }, { source_workspace_id = ws.id })
      )
      local bad_ok, bad_err = subagents.stop(r_stop.run_id, { status = "completed" })
      assert_eq(bad_ok, false)
      assert_contains(bad_err, "invalid stop status")
      assert_eq(
        subagents.stop(r_stop.run_id, { status = "failed", reason = "explicit_fail" }),
        true
      )
      assert_eq(subagents.status(r_stop.run_id), "failed")
      assert_eq(subagents.get(r_stop.run_id).reason, "explicit_fail")

      local r_a = assert(
        subagents.spawn({ goal = "HOLD:a", workspace = CUR_WS }, { source_workspace_id = ws.id })
      )
      local r_b = assert(
        subagents.spawn({ goal = "HOLD:b", workspace = CUR_WS }, { source_workspace_id = ws.id })
      )
      assert_eq(subagents.stop_all({ ws_id = ws.id }), 2)
      assert_eq(subagents.status(r_a.run_id), "cancelled")
      assert_eq(subagents.status(r_b.run_id), "cancelled")
      assert_eq(#subagents.active_runs(ws.id), 0)
    end)
  end
)

test("native spawn rejects unsupported context_mode cleanly without registering runs", function()
  with_dispatch_ws("subagent-context-mode-guard", function(ctx)
    local fork_run, fork_err = subagents.spawn(
      { goal = "fork check", context_mode = "fork", fork_entry_id = "e-1", workspace = CUR_WS },
      { source_workspace_id = ctx.ws.id }
    )
    assert_eq(fork_run, nil)
    assert_contains(fork_err, "unsupported context_mode")

    local compact_run, compact_err = subagents.spawn(
      { goal = "compact check", context_mode = "compact", workspace = CUR_WS },
      { source_workspace_id = ctx.ws.id }
    )
    assert_eq(compact_run, nil)
    assert_contains(compact_err, "unsupported context_mode")
    assert_eq(#subagents.list(ctx.ws.id), 0)
  end)
end)

test(
  "native provider finalizes aborted turns as cancelled and RPC/model errors as failed",
  function()
    with_dispatch_ws("subagent-abort-error", function(ctx)
      local ws = ctx.ws
      local r_abort = assert(
        subagents.spawn(
          { goal = "HOLD_ABORTED:pi-abort", workspace = CUR_WS },
          { source_workspace_id = ws.id }
        )
      )
      assert(subagents.interrupt(r_abort.run_id))
      wait_status(r_abort.run_id, "cancelled")
      assert_eq(subagents.get(r_abort.run_id).reason, "interrupted")

      local r_flag = assert(
        subagents.spawn(
          { goal = "ABORT_END:flag-only", workspace = CUR_WS },
          { source_workspace_id = ws.id }
        )
      )
      wait_status(r_flag.run_id, "cancelled")

      local r_rpc = assert(
        subagents.spawn(
          { goal = "RPC_ERROR:upstream_boom", workspace = CUR_WS },
          { source_workspace_id = ws.id }
        )
      )
      wait_status(r_rpc.run_id, "failed")
      assert_eq(subagents.get(r_rpc.run_id).reason, "upstream_boom")

      local r_err = assert(
        subagents.spawn(
          { goal = "ERROR:rate_limited", workspace = CUR_WS },
          { source_workspace_id = ws.id }
        )
      )
      wait_status(r_err.run_id, "failed")
      assert_eq(subagents.get(r_err.run_id).reason, "rate_limited")
    end)
  end
)

test("unavailable pi-subagents provider falls back to pide with warning and notice", function()
  with_dispatch_ws("subagent-provider-fallback", function(ctx)
    local warnings = {}
    vim.notify = function(msg, level)
      if level == vim.log.levels.WARN then
        table.insert(warnings, tostring(msg))
      end
    end

    subagents.setup({ provider = "pi-subagents" })
    local run = assert(
      subagents.spawn(
        { goal = "fallback check", workspace = CUR_WS },
        { source_workspace_id = ctx.ws.id }
      )
    )
    assert_eq(run.provider, "pide")
    assert_eq(run.requested_provider, "pi-subagents")
    assert_contains(run.fallback_notice, "pi-subagents")
    assert_contains(run.fallback_notice, "pide")
    assert(#warnings >= 1)
    assert_contains(warnings[1], "pi-subagents")

    wait_status(run.run_id, "completed")
    assert_contains(subagents.result(run.run_id).summary, "echo:Role: worker\nGoal: fallback check")
  end)
end)

test(
  "native spawn formats run header, attachments, and shared-file warning in current mode",
  function()
    with_dispatch_ws("subagent-header-current", function(ctx)
      local ws = ctx.ws
      local run = assert(subagents.spawn({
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
            note = "step 2",
          },
          { kind = "decision", id = "hdr", note = "header fields" },
        },
        comment_block = "[C-7] Check nil branch",
      }, { source_workspace_id = ws.id }))
      wait_status(run.run_id, "completed")

      local prompt = assert(read_first_user_prompt(run.session_file))
      assert_contains(prompt, "Role: reviewer")
      assert_contains(prompt, "Goal: Audit parser edge cases")
      assert_contains(prompt, "Completion: All edge cases verified")
      assert_contains(prompt, "Tools: read, grep")
      assert_contains(prompt, "Skills: lua-check, diff-audit")
      assert_contains(prompt, "Shared workspace warning:")
      assert_contains(prompt, "Do not touch files not mentioned in this task.")
      assert_contains(prompt, "Instructions:\nFocus on nil handling")
      assert_contains(
        prompt,
        "- kind=plan | id=p-1 | path=.pide/plans/p1.md | revision=3 | note=step 2"
      )
      assert_contains(prompt, "[C-7] Check nil branch")
    end)
  end
)

-- Worktree isolation, explicit execution workspace, and fanout

test("default worktree mode creates a Managed worktree from HEAD and isolates edits", function()
  with_dispatch_ws("subagent-worktree-default", function(ctx)
    local ws = ctx.ws
    local head_sha = helpers.git(ws.root, "rev-parse", "HEAD")

    local run = assert(
      subagents.spawn({ goal = "EDIT:isolated.txt:worktree edit" }, { source_workspace_id = ws.id })
    )
    assert_eq(run.source_workspace_id, ws.id)
    assert(run.execution_workspace_id ~= ws.id)
    assert_eq(run.workspace_resolution.decision, "use_worktree")
    assert_eq(run.workspace_resolution.created_worktree, true)
    assert_eq(run.workspace_resolution.base_ref, head_sha)

    local exec_ws = assert(workspace.get(run.execution_workspace_id))
    assert_eq(exec_ws.kind, "managed")
    wait_status(run.run_id, "completed")

    assert_eq(vim.fn.filereadable(exec_ws.root .. "/isolated.txt"), 1)
    assert_eq(vim.fn.filereadable(ws.root .. "/isolated.txt"), 0)
    local prompt = assert(read_first_user_prompt(run.session_file))
    assert_eq(prompt:find("Shared workspace warning:", 1, true), nil)
    assert_eq(prompt:find("Attachments:", 1, true), nil)
  end)
end)

test(
  "live source inspection downgrades worktree mode when tracked file has uncommitted edits",
  function()
    with_dispatch_ws("subagent-live-downgrade", function(ctx)
      local ws = ctx.ws
      local warnings = {}
      vim.notify = function(msg, level)
        if level == vim.log.levels.WARN then
          table.insert(warnings, tostring(msg))
        end
      end

      vim.fn.writefile({ "local a = 99", "return a" }, ws.root .. "/app.lua")
      local ws_before = #workspace.list()

      local run =
        assert(subagents.spawn({ goal = "edit app.lua" }, { source_workspace_id = ws.id }))
      assert_eq(run.execution_workspace_id, ws.id)
      assert_eq(#workspace.list(), ws_before)
      assert_eq(run.workspace_resolution.decision, "disable_isolation")
      assert_eq(run.workspace_resolution.reason_code, "uncommitted_changes")
      assert_eq(run.workspace_resolution.blockers[1].file, "app.lua")
      assert(#warnings >= 1)

      wait_status(run.run_id, "completed")
      local prompt = assert(read_first_user_prompt(run.session_file))
      assert_contains(prompt, "Shared workspace warning:")
      assert_contains(prompt, "Do not touch files not mentioned in this task.")
    end)
  end
)

test("spawn_fanout creates distinct Managed worktrees and isolates per-run edits", function()
  with_dispatch_ws("subagent-fanout-worktrees", function(ctx)
    local ws = ctx.ws
    local spawned, err = subagents.spawn_fanout({
      { goal = "EDIT:fan1.txt:first", workspace = { mode = "worktree" } },
      { goal = "EDIT:fan2.txt:second" },
    }, { source_workspace_id = ws.id, parent_thread_id = "th-fanout" })
    assert_eq(err, nil)
    assert_eq(#spawned, 2)
    assert(spawned[1].execution_workspace_id ~= spawned[2].execution_workspace_id)

    local wt1 = assert(workspace.get(spawned[1].execution_workspace_id))
    local wt2 = assert(workspace.get(spawned[2].execution_workspace_id))
    assert(wt1.branch ~= wt2.branch)
    wait_status(spawned[1].run_id, "completed")
    wait_status(spawned[2].run_id, "completed")

    assert_eq(vim.fn.filereadable(wt1.root .. "/fan1.txt"), 1)
    assert_eq(vim.fn.filereadable(wt2.root .. "/fan1.txt"), 0)
    assert_eq(vim.fn.filereadable(wt2.root .. "/fan2.txt"), 1)
    assert_eq(vim.fn.filereadable(ws.root .. "/fan1.txt"), 0)
  end)
end)

test("per-task isolation_policy overrides batch isolation_policy in spawn_fanout", function()
  with_dispatch_ws("subagent-policy-precedence", function(ctx)
    local ws = ctx.ws
    local spawned, err = subagents.spawn_fanout({
      {
        goal = "per-task allows worktree",
        isolation_policy = { decision = "use_worktree", isolation_allowed = true },
      },
      { goal = "inherits batch disable_isolation" },
    }, {
      source_workspace_id = ws.id,
      silent = true,
      isolation_policy = {
        decision = "disable_isolation",
        reason_code = "uncommitted_changes",
        reason = "Batch downgrade",
      },
    })
    assert_eq(err, nil)
    assert_eq(#spawned, 2)
    assert(spawned[1].execution_workspace_id ~= ws.id)
    assert_eq(spawned[1].workspace_resolution.created_worktree, true)
    assert_eq(spawned[2].execution_workspace_id, ws.id)
    assert_eq(spawned[2].workspace_resolution.downgraded, true)
    wait_status(spawned[1].run_id, "completed")
    wait_status(spawned[2].run_id, "completed")
  end)
end)

test("spawn_fanout strips per-task workspace.ws_id without mutating caller input", function()
  with_dispatch_ws("subagent-fanout-strip-ws-id", function(ctx)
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

    local spawned, err = subagents.spawn_fanout(
      { pkg_a, pkg_b },
      { source_workspace_id = ws.id, execution_workspace_id = existing_wt.id }
    )
    assert_eq(err, nil)
    assert_eq(pkg_a.workspace.ws_id, existing_wt.id)
    assert_eq(pkg_b.workspace.ws_id, existing_wt.id)
    assert(spawned[1].execution_workspace_id ~= existing_wt.id)
    assert(spawned[2].execution_workspace_id ~= existing_wt.id)
    assert(spawned[1].execution_workspace_id ~= spawned[2].execution_workspace_id)
    wait_status(spawned[1].run_id, "completed")
    wait_status(spawned[2].run_id, "completed")
  end)
end)

test("explicit execution workspace B ignores unrelated untracked note in source A", function()
  with_dispatch_ws({
    prefix = "subagent-exec-ws-unrelated",
    files = { ["app.lua"] = { "local a = 1", "return a" } },
  }, function(ctx)
    local ws_a, ws_b, seen_cwds = setup_explicit_exec_ws(ctx)
    vim.fn.mkdir(ws_a.root .. "/notes", "p")
    vim.fn.writefile({ "personal scratch" }, ws_a.root .. "/notes/scratch note.md")

    local run = assert(subagents.spawn({
      goal = "run clean task in B",
      workspace = { mode = "worktree", ws_id = ws_b.id },
    }, { source_workspace_id = ws_a.id }))
    assert_eq(run.execution_workspace_id, ws_b.id)
    assert_eq(#seen_cwds, 1)
    assert(util.path_eq(seen_cwds[1], ws_b.root))
    wait_status(run.run_id, "completed")
  end)
end)

test(
  "explicit execution workspace B conflicts on missing untracked attachment and dirty buffer",
  function()
    with_dispatch_ws({
      prefix = "subagent-exec-ws-conflicts",
      files = { ["app.lua"] = { "local a = 1", "return a" } },
    }, function(ctx)
      local ws_a, ws_b, seen_cwds = setup_explicit_exec_ws(ctx)
      vim.fn.mkdir(ws_a.root .. "/notes", "p")
      vim.fn.writefile({ "spec body" }, ws_a.root .. "/notes/required spec.md")

      local r1, c1 = subagents.spawn({
        goal = "needs untracked attachment",
        attachments = { { kind = "artifact", path = "notes/required spec.md" } },
        workspace = { mode = "worktree", ws_id = ws_b.id },
      }, { source_workspace_id = ws_a.id })
      assert_eq(r1, nil)
      assert_eq(c1.code, "workspace_input_conflict")
      assert_contains(c1.files, "notes/required spec.md")

      local buf = vim.fn.bufadd(ws_a.root .. "/app.lua")
      vim.fn.bufload(buf)
      vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "local a = 999 -- unsaved" })
      local r2, c2 = subagents.spawn({
        goal = "needs unsaved app.lua",
        target_files = { "app.lua" },
        workspace = { mode = "worktree", ws_id = ws_b.id },
      }, { source_workspace_id = ws_a.id })
      vim.api.nvim_buf_delete(buf, { force = true })

      assert_eq(r2, nil)
      assert_eq(c2.reason_code, "unsaved_dirty_buffer")
      assert_contains(c2.files, "app.lua")
      assert_eq(#seen_cwds, 0)
    end)
  end
)

test("explicit execution workspace B scopes conflicts for renamed path with spaces", function()
  with_dispatch_ws({
    prefix = "subagent-exec-ws-renamed",
    files = {
      ["app.lua"] = { "local a = 1", "return a" },
      ["dir one/old name.lua"] = { "return 'v1'" },
    },
  }, function(ctx)
    local ws_a, ws_b, seen_cwds = setup_explicit_exec_ws(ctx)
    assert(util.run_git(ws_a.root, { "mv", "dir one/old name.lua", "dir one/new name.lua" }))

    local ok_run = assert(subagents.spawn({
      goal = "unrelated to renamed file",
      target_files = { "app.lua" },
      workspace = { mode = "worktree", ws_id = ws_b.id },
    }, { source_workspace_id = ws_a.id }))
    assert(util.path_eq(seen_cwds[1], ws_b.root))
    wait_status(ok_run.run_id, "completed")

    local bad_run, conflict = subagents.spawn({
      goal = "requires renamed file",
      attachments = { { kind = "artifact", path = "dir one/new name.lua" } },
      workspace = { mode = "worktree", ws_id = ws_b.id },
    }, { source_workspace_id = ws_a.id })
    assert_eq(bad_run, nil)
    assert_eq(conflict.code, "workspace_input_conflict")
    assert_contains(conflict.files, "dir one/new name.lua")
    assert_eq(#seen_cwds, 1)
  end)
end)

test("spawn rejects explicit empty, unknown, and archived workspace ids", function()
  with_dispatch_ws("subagent-explicit-ws-resolve", function(ctx)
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
      assert_eq(
        subagents.spawn({ goal = "bad", workspace = CUR_WS }, { source_workspace_id = bad_id }),
        nil
      )
      assert_eq(
        subagents.spawn(
          { goal = "bad" },
          { source_workspace_id = ws.id, execution_workspace_id = bad_id }
        ),
        nil
      )
      assert_eq(
        subagents.spawn(
          { goal = "bad", workspace = { ws_id = bad_id } },
          { source_workspace_id = ws.id }
        ),
        nil
      )
    end
    assert_eq(#workspace.list(), ws_before)
  end)
end)

-- Limits, quota, and FIFO concurrency

test("max_depth rejects depth overflow, spoofed depth, and nested spawn_fanout", function()
  with_dispatch_ws("subagent-limit-depth", function(ctx)
    local ws = ctx.ws
    subagents.setup({ max_depth = 1 })
    local parent, root_run, child = spawn_depth_one_child(ws, "DepthParent")
    local spies = install_spawn_worktree_spies(ctx)
    local ws_before = #workspace.list()

    local r1, e1 = subagents.spawn(
      { goal = "over depth", workspace = CUR_WS },
      { source_workspace_id = ws.id, parent_run_id = root_run.run_id }
    )
    assert_eq(r1, nil)
    assert_contains(e1, "max_depth_exceeded")

    local r2, e2 = subagents.spawn(
      { goal = "spoof depth" },
      { source_workspace_id = ws.id, parent_thread_id = child.id, depth = 1 }
    )
    assert_eq(r2, nil)
    assert_contains(e2, "parent_chain_mismatch")

    local r3, e3 = subagents.spawn(
      { goal = "mismatched pair" },
      { source_workspace_id = ws.id, parent_thread_id = parent.id, parent_run_id = root_run.run_id }
    )
    assert_eq(r3, nil)
    assert_contains(e3, "parent_chain_mismatch")

    local r4, e4 = subagents.spawn_fanout(
      { { goal = "fan 1" }, { goal = "fan 2" } },
      { source_workspace_id = ws.id, parent_thread_id = child.id }
    )
    assert_eq(r4, nil)
    assert_contains(e4, "max_depth_exceeded")
    assert_eq(spies.spawn, 0)
    assert_eq(spies.worktree, 0)
    assert_eq(#workspace.list(), ws_before)
  end)
end)

test(
  "spawn_fanout enforces max_spawns_per_thread upfront and isolates quotas per thread",
  function()
    with_dispatch_ws("subagent-limit-quota", function(ctx)
      local ws = ctx.ws
      subagents.setup({ max_spawns_per_thread = 2 })
      local spies, restore_spies = install_spawn_worktree_spies(ctx)

      local rejected, rej_err = subagents.spawn_fanout({
        { goal = "one", workspace = CUR_WS },
        { goal = "two", workspace = CUR_WS },
        { goal = "three", workspace = CUR_WS },
      }, { source_workspace_id = ws.id, parent_thread_id = "th-cap-a" })
      assert_eq(rejected, nil)
      assert_contains(rej_err, "max_spawns_per_thread_exceeded")
      assert_eq(spies.spawn, 0)
      assert_eq(spies.worktree, 0)

      restore_spies()
      local ok_runs, ok_err = subagents.spawn_fanout(
        { { goal = "one", workspace = CUR_WS }, { goal = "two", workspace = CUR_WS } },
        { source_workspace_id = ws.id, parent_thread_id = "th-cap-a" }
      )
      assert_eq(ok_err, nil)
      assert_eq(#ok_runs, 2)
      wait_status(ok_runs[1].run_id, "completed")
      wait_status(ok_runs[2].run_id, "completed")

      local b1 = assert(
        subagents.spawn(
          { goal = "thread B isolated", workspace = CUR_WS },
          { source_workspace_id = ws.id, parent_thread_id = "th-cap-b" }
        )
      )
      wait_status(b1.run_id, "completed")
      assert_eq(subagents.status(b1.run_id), "completed")
    end)
  end
)

test(
  "max_concurrency queues overflow runs in FIFO order and promotes on terminal transition",
  function()
    with_dispatch_ws("subagent-limit-concurrency", function(ctx)
      local ws = ctx.ws
      subagents.setup({ max_concurrency = 1 })
      local events_by_run = {}
      local unsub = subagents.on_event(function(ev)
        if ev.type == "run_status" then
          events_by_run[ev.run_id] = events_by_run[ev.run_id] or {}
          table.insert(events_by_run[ev.run_id], ev.status)
        end
      end)
      ctx.on_cleanup("unsub", unsub)

      local r1 = assert(
        subagents.spawn({ goal = "HOLD:s1", workspace = CUR_WS }, { source_workspace_id = ws.id })
      )
      local r2 = assert(
        subagents.spawn({ goal = "HOLD:s2", workspace = CUR_WS }, { source_workspace_id = ws.id })
      )
      local r3 = assert(
        subagents.spawn({ goal = "HOLD:s3", workspace = CUR_WS }, { source_workspace_id = ws.id })
      )
      local r4 = assert(
        subagents.spawn(
          { goal = "fifo-final-4", workspace = CUR_WS },
          { source_workspace_id = ws.id }
        )
      )

      assert_eq(subagents.status(r1.run_id), "running")
      assert_eq(subagents.status(r2.run_id), "queued")
      assert_eq(subagents.stop(r3.run_id), true)
      assert_eq(events_by_run[r3.run_id], { "queued", "cancelled" })

      assert(subagents.stop(r1.run_id))
      wait_status(r2.run_id, "running")
      assert_eq(subagents.status(r4.run_id), "queued")

      assert(subagents.stop(r2.run_id))
      wait_status(r4.run_id, "completed")
      assert_eq(events_by_run[r2.run_id], { "queued", "running", "cancelled" })
      assert_eq(events_by_run[r4.run_id], { "queued", "running", "completed" })
      assert_eq(#subagents.active_runs(ws.id), 0)
    end)
  end
)

test("synchronous spawn after terminal transition cannot jump ahead of queued FIFO runs", function()
  with_dispatch_ws("subagent-fifo-no-jump", function(ctx)
    local ws = ctx.ws
    subagents.setup({ max_concurrency = 1 })
    local running_order = {}
    local unsub = subagents.on_event(function(ev)
      if ev.type == "run_status" and ev.status == "running" then
        table.insert(running_order, ev.run_id)
      end
    end)
    ctx.on_cleanup("unsub", unsub)

    local r1 = assert(
      subagents.spawn({ goal = "HOLD:j1", workspace = CUR_WS }, { source_workspace_id = ws.id })
    )
    local r2 = assert(
      subagents.spawn({ goal = "HOLD:j2", workspace = CUR_WS }, { source_workspace_id = ws.id })
    )
    assert(subagents.stop(r1.run_id))
    local r3 = assert(
      subagents.spawn({ goal = "fifo-jump-3", workspace = CUR_WS }, { source_workspace_id = ws.id })
    )
    assert_eq(subagents.status(r3.run_id), "queued")

    wait_status(r2.run_id, "running")
    assert(subagents.stop(r2.run_id))
    wait_status(r3.run_id, "completed")

    assert_eq(running_order, { r1.run_id, r2.run_id, r3.run_id })
    assert_eq(#subagents.active_runs(ws.id), 0)
  end)
end)

test("stop_all cancels running and queued runs without promoting queued entries", function()
  with_dispatch_ws("subagent-stop-all-queued", function(ctx)
    local ws = ctx.ws
    subagents.setup({ max_concurrency = 1 })
    local started = {}
    local unsub = subagents.on_event(function(ev)
      if ev.type == "run_status" and ev.status == "running" then
        started[ev.run_id] = true
      end
    end)
    ctx.on_cleanup("unsub", unsub)

    local r1 = assert(
      subagents.spawn({ goal = "HOLD:a1", workspace = CUR_WS }, { source_workspace_id = ws.id })
    )
    local r2 = assert(
      subagents.spawn({ goal = "HOLD:a2", workspace = CUR_WS }, { source_workspace_id = ws.id })
    )
    local r3 = assert(
      subagents.spawn({ goal = "HOLD:a3", workspace = CUR_WS }, { source_workspace_id = ws.id })
    )

    assert_eq(subagents.stop_all({ ws_id = ws.id }), 3)
    vim.wait(50, function()
      return false
    end, 10)

    assert_eq(subagents.status(r1.run_id), "cancelled")
    assert_eq(subagents.status(r2.run_id), "cancelled")
    assert_eq(subagents.status(r3.run_id), "cancelled")
    assert_eq(started[r2.run_id], nil)
    assert_eq(started[r3.run_id], nil)
    assert_eq(#subagents.active_runs(ws.id), 0)
  end)
end)

-- Settlement and autonomy RPC integration

test(
  "subagent settles once across auto-retry recovery and exhaustion without burning max_turns",
  function()
    with_dispatch_ws({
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
                  { type = "auto_retry_start", attempt = 1, maxAttempts = 2, errorMessage = "529" },
                },
              },
              {
                reply = "subagent retry recovered",
                mid_events = { { type = "auto_retry_end", success = true, attempt = 1 } },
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
                  { type = "auto_retry_start", attempt = 1, maxAttempts = 1, errorMessage = "529" },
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
      local result_counts = {}
      local unsub = subagents.on_event(function(ev)
        if ev.type == "run_result" and ev.run_id then
          result_counts[ev.run_id] = (result_counts[ev.run_id] or 0) + 1
        end
      end)
      ctx.on_cleanup("unsub", unsub)

      local r_ok = assert(
        subagents.spawn(
          { goal = "retry-ok", workspace = CUR_WS },
          { source_workspace_id = ctx.ws.id, budget = { max_turns = 1 } }
        )
      )
      wait_status(r_ok.run_id, "completed")
      assert_eq(subagents.result(r_ok.run_id).summary, "subagent retry recovered")
      assert_eq(result_counts[r_ok.run_id], 1)

      local r_fail = assert(
        subagents.spawn(
          { goal = "retry-fail", workspace = CUR_WS },
          { source_workspace_id = ctx.ws.id }
        )
      )
      wait_status(r_fail.run_id, "failed")
      assert_eq(subagents.get(r_fail.run_id).reason, "subagent retries exhausted")
      assert_eq(result_counts[r_fail.run_id], 1)
    end)
  end
)

test("subagent settles once across overflow compaction and handled disposition", function()
  with_dispatch_ws({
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
            { reply = "subagent after compaction", will_retry = false },
          },
        },
        { contains = "ext-handled", disposition = "handled" },
      },
    },
  }, function(ctx)
    local result_counts = {}
    local unsub = subagents.on_event(function(ev)
      if ev.type == "run_result" and ev.run_id then
        result_counts[ev.run_id] = (result_counts[ev.run_id] or 0) + 1
      end
    end)
    ctx.on_cleanup("unsub", unsub)

    local r_cmp = assert(
      subagents.spawn(
        { goal = "compact-continue", workspace = CUR_WS },
        { source_workspace_id = ctx.ws.id }
      )
    )
    wait_status(r_cmp.run_id, "completed")
    assert_eq(subagents.result(r_cmp.run_id).summary, "subagent after compaction")
    assert_eq(result_counts[r_cmp.run_id], 1)

    local r_ext = assert(
      subagents.spawn(
        { goal = "ext-handled", workspace = CUR_WS },
        { source_workspace_id = ctx.ws.id }
      )
    )
    wait_status(r_ext.run_id, "completed")
    assert_eq(result_counts[r_ext.run_id], 1)
  end)
end)

test("subagent stop and process exit settle once and emit confirmation resolution", function()
  with_dispatch_ws({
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
    local result_counts, resolved_sub, resolved_th = {}, {}, {}
    ctx.on_cleanup(
      "unsub subagents",
      subagents.on_event(function(ev)
        if ev.type == "run_result" and ev.run_id then
          result_counts[ev.run_id] = (result_counts[ev.run_id] or 0) + 1
        elseif ev.type == "run_confirmation_resolved" then
          table.insert(resolved_sub, ev)
        end
      end)
    )
    ctx.on_cleanup(
      "unsub thread",
      thread.on_event(function(ev)
        if ev.type == "ui_request_resolved" then
          table.insert(resolved_th, ev)
        end
      end)
    )

    local r_stop = assert(
      subagents.spawn(
        { goal = "stop-pending-ui", workspace = CUR_WS },
        { source_workspace_id = ws.id, parent_thread_id = parent.id }
      )
    )
    local child = assert(thread.adopt_run(r_stop.run_id, { parent_thread_id = parent.id }))
    helpers.wait_for(function()
      return child.status == "needs_input" and thread.pending_ui_request(child.id) ~= nil
    end)

    assert(subagents.stop(r_stop.run_id))
    wait_status(r_stop.run_id, "cancelled")
    assert_eq(result_counts[r_stop.run_id], 1)
    assert_eq(resolved_sub[1].request_id, "sub-stop-ui")
    assert_eq(resolved_th[1].request_id, "sub-stop-ui")
    assert_eq(thread.pending_ui_request(child.id), nil)

    local r_exit = assert(
      subagents.spawn(
        { goal = "HOLD:exit-once", workspace = CUR_WS },
        { source_workspace_id = ws.id }
      )
    )
    transport_pi.stop_all({ grace_ms = 20, term_ms = 50 })
    wait_status(r_exit.run_id, "failed")
    assert_eq(result_counts[r_exit.run_id], 1)
  end)
end)

test(
  "subagent prompt encodes autonomy policy and cancels non-high-risk dialogs fail-closed",
  function()
    with_dispatch_ws("subagent-autonomy-reversible", function(ctx)
      local ws = ctx.ws
      local parent = assert(thread.create({ ws_id = ws.id, title = "AutonomyParent" }))
      local saw_notif, saw_decision, saw_needs_input = 0, 0, false
      ctx.on_cleanup(
        "unsub subagents",
        subagents.on_event(function(ev)
          if ev.type == "run_notification" then
            saw_notif = saw_notif + 1
          elseif ev.type == "run_autonomous_decision" then
            saw_decision = saw_decision + 1
          end
        end)
      )
      ctx.on_cleanup(
        "unsub thread",
        thread.on_event(function(ev)
          if
            ev.type == "needs_input" or (ev.type == "status_changed" and ev.status == "needs_input")
          then
            saw_needs_input = true
          end
        end)
      )

      local run = assert(
        subagents.spawn(
          { goal = "UI_DIALOG:mixed", workspace = CUR_WS },
          { source_workspace_id = ws.id, parent_thread_id = parent.id }
        )
      )
      local child = assert(thread.adopt_run(run.run_id, { parent_thread_id = parent.id }))
      wait_status(run.run_id, "completed")

      local prompt = assert(read_first_user_prompt(run.session_file))
      assert_contains(prompt, "Autonomy Policy:")
      assert_eq(subagents.result(run.run_id).summary, "mixed:select:cancelled,confirm:cancelled")
      assert_eq(#run.autonomous_decisions, 2)
      assert_eq(run.autonomous_decisions[1].response, { cancelled = true })
      assert_eq(saw_notif, 2)
      assert_eq(saw_decision, 2)
      assert_eq(saw_needs_input, false)
      assert_eq(child.pending_ui_request, nil)
    end)
  end
)

test("subagent non-high-risk input and editor dialogs default fail-closed to cancelled", function()
  with_dispatch_ws("subagent-autonomy-input-editor", function(ctx)
    local r_in = assert(
      subagents.spawn(
        { goal = "UI_DIALOG:input", workspace = CUR_WS },
        { source_workspace_id = ctx.ws.id }
      )
    )
    wait_status(r_in.run_id, "completed")
    assert_eq(subagents.result(r_in.run_id).summary, "input:cancelled")
    assert_eq(r_in.autonomous_decisions[1].response, { cancelled = true })

    local r_ed = assert(
      subagents.spawn(
        { goal = "UI_DIALOG:editor", workspace = CUR_WS },
        { source_workspace_id = ctx.ws.id }
      )
    )
    wait_status(r_ed.run_id, "completed")
    assert_eq(subagents.result(r_ed.run_id).summary, "editor:cancelled")
    assert_eq(r_ed.autonomous_decisions[1].response, { cancelled = true })
  end)
end)

test(
  "high-risk English and flag-marked confirmations pause in needs_input until answered",
  function()
    with_dispatch_ws("subagent-autonomy-high-risk", function(ctx)
      local ws = ctx.ws
      local parent = assert(thread.create({ ws_id = ws.id, title = "RiskParent" }))

      local run = assert(
        subagents.spawn(
          { goal = "UI_HIGH_RISK:git_push", workspace = CUR_WS },
          { source_workspace_id = ws.id, parent_thread_id = parent.id }
        )
      )
      local child = assert(thread.adopt_run(run.run_id, { parent_thread_id = parent.id }))
      helpers.wait_for(function()
        return run.pending_ui_request ~= nil and child.status == "needs_input"
      end)
      assert_eq(run.pending_ui_request.id, "ui-risk-1")
      assert_eq(#run.autonomous_decisions, 0)

      assert(thread.respond_ui(child.id, { confirmed = false }))
      wait_status(run.run_id, "completed")
      assert_eq(subagents.result(run.run_id).summary, "risk:confirmed:false")
      assert_eq(thread.get(child.id).status, "unread")

      local flag_run = assert(
        subagents.spawn(
          { goal = "UI_HIGH_RISK:flag", workspace = CUR_WS },
          { source_workspace_id = ws.id }
        )
      )
      helpers.wait_for(function()
        return flag_run.pending_ui_request ~= nil
      end)
      assert(subagents.respond_ui(flag_run.run_id, { confirmed = true }))
      wait_status(flag_run.run_id, "completed")
      assert_eq(subagents.result(flag_run.run_id).summary, "risk:confirmed:true")
    end)
  end
)

test("controlled subagent concurrent prompt_dialogs survive >5s wait across APIs", function()
  with_dispatch_ws({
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
              title = "git push --force?",
              irreversible = true,
            },
            { id = "sub-ui-b", method = "confirm", title = "Delete branch?", irreversible = true },
          },
        },
      },
    },
  }, function(ctx)
    local ws = ctx.ws
    local parent = assert(thread.create({ ws_id = ws.id, title = "DualParentWait" }))
    local confirm_events = {}
    ctx.on_cleanup(
      "unsub",
      subagents.on_event(function(ev)
        if ev.type == "run_needs_confirmation" then
          table.insert(confirm_events, ev)
        end
      end)
    )

    local run = assert(
      subagents.spawn(
        { goal = "dual-risk-ok", workspace = CUR_WS },
        { source_workspace_id = ws.id, parent_thread_id = parent.id }
      )
    )
    local child = assert(thread.adopt_run(run.run_id, { parent_thread_id = parent.id }))
    helpers.wait_for(function()
      return #confirm_events == 2 and child.status == "needs_input"
    end)

    local key_a, key_b = confirm_events[1].request_key, confirm_events[2].request_key
    local ok_amb, err_amb = thread.respond_ui(child.id, { confirmed = true })
    assert_eq(ok_amb, false)
    assert_contains(err_amb, "multiple")

    -- Wait >5s to prove controlled prompt_dialogs have no 5s RPC timeout.
    vim.wait(5100, function()
      return child.status ~= "needs_input" or subagents.status(run.run_id) ~= "running"
    end, 50)
    assert_eq(child.status, "needs_input")
    assert_eq(thread.pending_ui_request(child.id).id, "sub-ui-a")

    assert(thread.extension_ui_response(child.id, { confirmed = true }, key_a))
    assert_eq(thread.pending_ui_request(child.id).id, "sub-ui-b")
    assert(thread.respond_ui(child.id, { confirmed = false }, key_b))
    wait_status(run.run_id, "completed")
    assert_eq(
      subagents.result(run.run_id).summary,
      "concurrent:sub-ui-a=ui:confirmed:true,sub-ui-b=ui:confirmed:false"
    )
    local frames = count_ui_response_frames(ctx.trace_log)
    assert_eq(#frames, 2)
    assert_eq(frames[1].id, "sub-ui-a")
    assert_eq(frames[2].id, "sub-ui-b")
  end)
end)

test("controlled subagent expired UI request rejects late replies without hitting peers", function()
  with_dispatch_ws({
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
              title = "git push --force?",
              irreversible = true,
              timeout = 250,
            },
            {
              id = "sub-keep-b",
              method = "confirm",
              title = "Delete branch?",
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
    ctx.on_cleanup(
      "unsub",
      subagents.on_event(function(ev)
        if ev.type == "run_needs_confirmation" then
          table.insert(confirm_events, ev)
        end
      end)
    )

    local run = assert(
      subagents.spawn(
        { goal = "dual-risk-expire", workspace = CUR_WS },
        { source_workspace_id = ws.id, parent_thread_id = parent.id }
      )
    )
    local child = assert(thread.adopt_run(run.run_id, { parent_thread_id = parent.id }))
    helpers.wait_for(function()
      return #confirm_events == 2 and child.status == "needs_input"
    end)

    local exp_key_a, keep_key_b = confirm_events[1].request_key, confirm_events[2].request_key
    helpers.wait_for(function()
      local head = thread.pending_ui_request(child.id)
      return head ~= nil and head.id == "sub-keep-b"
    end)

    local ok_l1, err_l1 = thread.extension_ui_response(child.id, { confirmed = false }, exp_key_a)
    assert_eq(ok_l1, false)
    assert_contains(err_l1, "expired")
    local ok_l2, err_l2 = subagents.respond_ui(run.run_id, { confirmed = false }, exp_key_a)
    assert_eq(ok_l2, false)
    assert_contains(err_l2, "expired")

    assert(subagents.respond_ui(run.run_id, { confirmed = true }, keep_key_b))
    wait_status(run.run_id, "completed")
    assert_eq(
      subagents.result(run.run_id).summary,
      "concurrent:sub-exp-a=expired,sub-keep-b=ui:confirmed:true"
    )
    local frames = count_ui_response_frames(ctx.trace_log)
    assert_eq(#frames, 1)
    assert_eq(frames[1].id, "sub-keep-b")
  end)
end)

suite.run()
