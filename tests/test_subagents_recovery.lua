--- Integration tests for subagent persistence, restore, rollback, VimLeavePre, and crash recovery.
local pide = require("pide")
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

local suite = helpers.new_suite("subagents recovery")
local test = suite.test
local assert_eq = helpers.assert_eq
local assert_contains = helpers.assert_contains

local CUR_WS = { mode = "current" }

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

local function with_recovery_ws(opts, fn)
  local ws_opts = type(opts) == "string" and { prefix = opts } or vim.deepcopy(opts)
  if ws_opts.skip_git_cache_refresh == nil then
    ws_opts.skip_git_cache_refresh = true
  end
  helpers.with_workspace(ws_opts, fn)
end

local function read_json_file(path)
  assert(vim.fn.filereadable(path) == 1, "expected json file: " .. path)
  return vim.json.decode(helpers.read_file(path))
end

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

local function write_session_jsonl(path, session_id, user_text, assistant_text)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  vim.fn.writefile({
    vim.json.encode({ type = "session", id = session_id, timestamp = "2026-01-01T00:00:00Z" }),
    vim.json.encode({
      type = "message",
      id = session_id .. "-u1",
      parentId = vim.NIL,
      message = { role = "user", content = { { type = "text", text = user_text } } },
    }),
    vim.json.encode({
      type = "message",
      id = session_id .. "-a1",
      parentId = session_id .. "-u1",
      message = { role = "assistant", content = { { type = "text", text = assistant_text } } },
    }),
  }, path)
end

local function create_managed_exec_ws(ctx, source_ws, name)
  local wt_dir = ctx.track_path(ctx.run_dir .. "/wt-" .. name)
  local exec_ws, wt_err = workspace.create_managed({
    source_root = source_ws.root,
    name = name,
    branch = "pide/" .. name,
    path = wt_dir,
    silent = true,
  })
  assert(exec_ws ~= nil, "create_managed failed: " .. tostring(wt_err))
  local source_root, exec_root = source_ws.root, exec_ws.root
  ctx.on_cleanup("remove managed worktree " .. name, function()
    pcall(util.run_git, source_root, { "worktree", "remove", "--force", exec_root })
  end)
  return exec_ws
end

local function install_zero_spawn_spy(ctx)
  local count = 0
  local orig_spawn = transport_pi.spawn
  transport_pi.spawn = function(...)
    count = count + 1
    return orig_spawn(...)
  end
  ctx.on_cleanup("restore transport_pi.spawn", function()
    transport_pi.spawn = orig_spawn
  end)
  return function()
    return count
  end
end

local function write_offline_fixture(ws, runs_map, threads_list)
  vim.fn.writefile(
    { vim.json.encode({ version = 1, runs = runs_map }) },
    ws.root .. "/.pide/runs.json"
  )
  vim.fn.writefile(
    { vim.json.encode({ threads = threads_list }) },
    ws.root .. "/.pide/threads.json"
  )
  thread.reset()
  subagents.reset()
  assert_eq(select(2, subagents.restore_workspace(ws)), nil)
  return assert(thread.restore_workspace(ws))
end

local function build_crash_host_script(repo, ready_path, lingering_session)
  return string.format(
    [[
local pide = require("pide")
local process = require("pide.process")
local subagents = require("pide.subagents")
local workspace = require("pide.workspace")

local repo, ready_path, lingering_session = %q, %q, %q
local python, mock_pi, helper_py = %q, %q, %q

pide.setup({ agent = { command = { python, "-u", mock_pi } } })
local ws = assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
local rpc_run = assert(subagents.spawn(
  { goal = "HOLD:crash-host-rpc", dedupe_key = "crash-rpc-1", workspace = { mode = "current" } },
  { source_workspace_id = ws.id, execution_workspace_id = ws.id, parent_thread_id = "th-crash" }
))
local res = vim.system({ python, "-c", helper_py }, { text = true }):wait(5000)
assert(res and res.code == 0, tostring(res and res.stderr))
local lingering_pid = assert(tonumber(vim.trim(res.stdout or "")))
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
  parent_thread_id = "th-crash",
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
  parent_thread_id = "th-crash",
  status = "running",
  dedupe_key = "crash-lingering-1",
  updated_at = now,
}
assert(ws.store:write_json("runs-index.json", idx_data))

local tmp = ready_path .. ".tmp"
vim.fn.writefile({
  vim.json.encode({
    child_pid = vim.fn.getpid(),
    rpc_run_id = rpc_run.run_id,
    rpc_pid = rpc_run.pid,
    lingering_run_id = "run-lingering-1",
    lingering_pid = lingering_pid,
    lingering_session = lingering_session,
  }),
}, tmp)
assert(vim.uv.fs_rename(tmp, ready_path))
vim.wait(30000, function() return false end, 50)
]],
    repo,
    ready_path,
    lingering_session,
    helpers.PYTHON,
    helpers.MOCK_PI,
    DETACHED_HELPER_PY
  )
end

-- Dual-file persistence and index reconciliation

test("dual-file persistence writes runs.json in exec worktree and index in source", function()
  with_recovery_ws({ prefix = "subagent-dual-write", external_temp = true }, function(ctx)
    local source_ws = ctx.ws
    local exec_ws = create_managed_exec_ws(ctx, source_ws, "exec-dual")

    local run = assert(subagents.spawn({
      goal = "dual-file persistence check",
      dedupe_key = "dedupe-dual-1",
    }, {
      source_workspace_id = source_ws.id,
      execution_workspace_id = exec_ws.id,
      parent_thread_id = "th-parent-dual",
    }))
    wait_status(run.run_id, "completed")
    subagents.flush()

    assert_eq(vim.fn.filereadable(source_ws.root .. "/.pide/runs.json"), 0)
    assert_eq(vim.fn.filereadable(exec_ws.root .. "/.pide/runs-index.json"), 0)

    local full_rec = read_json_file(exec_ws.root .. "/.pide/runs.json").runs[run.run_id]
    assert_eq(full_rec.status, "completed")
    assert_eq(full_rec.source_workspace_root, util.normalize_path(source_ws.root))
    assert_eq(full_rec.execution_workspace_root, util.normalize_path(exec_ws.root))
    assert(type(full_rec.start_token) == "string")
    assert(full_rec.start_token ~= "")

    local idx_entry = read_json_file(source_ws.root .. "/.pide/runs-index.json").runs[run.run_id]
    assert_eq(idx_entry.execution_workspace_id, exec_ws.id)
    assert_eq(idx_entry.parent_thread_id, "th-parent-dual")
    assert_eq(idx_entry.dedupe_key, "dedupe-dual-1")
    assert_eq(idx_entry.summary, full_rec.result.summary)
  end)
end)

test("dual-file restore rebuilds missing runs-index.json and prunes stale ghost entries", function()
  with_recovery_ws({ prefix = "subagent-dual-rebuild", external_temp = true }, function(ctx)
    local source_ws = ctx.ws
    local exec_ws = create_managed_exec_ws(ctx, source_ws, "exec-rebuild")

    local run = assert(
      subagents.spawn(
        { goal = "rebuild index check", dedupe_key = "dedupe-rb-1" },
        { source_workspace_id = source_ws.id, execution_workspace_id = exec_ws.id }
      )
    )
    wait_status(run.run_id, "completed")
    subagents.flush()
    local expected_summary = subagents.result(run.run_id).summary
    local idx_path = source_ws.root .. "/.pide/runs-index.json"

    vim.uv.fs_unlink(idx_path)
    subagents.reset()
    subagents.setup()
    assert_eq(select(2, subagents.restore_workspace(source_ws)), nil)
    local rebuilt = read_json_file(idx_path)
    assert_eq(rebuilt.runs[run.run_id].status, "completed")
    assert_eq(rebuilt.runs[run.run_id].summary, expected_summary)

    vim.fn.writefile({
      vim.json.encode({
        version = 1,
        runs = {
          [run.run_id] = {
            run_id = run.run_id,
            execution_workspace_id = exec_ws.id,
            status = "queued",
            dedupe_key = "stale",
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
    }, idx_path)

    subagents.reset()
    subagents.setup()
    assert_eq(select(2, subagents.restore_workspace(source_ws)), nil)
    local reconciled = read_json_file(idx_path)
    assert_eq(reconciled.runs["run-ghost"], nil)
    assert_eq(reconciled.runs[run.run_id].status, "completed")
    assert_eq(reconciled.runs[run.run_id].dedupe_key, "dedupe-rb-1")
  end)
end)

test(
  "corrupt runs-index.json is preserved across restore and spawn without leaking worktrees",
  function()
    with_recovery_ws({ prefix = "subagent-corrupt-index", external_temp = true }, function(ctx)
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
        local raw = helpers.read_file(idx_path)

        local ws =
          assert(workspace.open_default(ctx.repo, { silent = true, skip_git_cache_refresh = true }))
        local _, rest_err = subagents.restore_workspace(ws)
        assert(type(rest_err) == "string")
        assert_eq(helpers.read_file(idx_path), raw)

        local wt_before = util.run_git(ctx.repo, { "worktree", "list", "--porcelain" })
        local run_wt, wt_err = subagents.spawn(
          { goal = "must fail before worktree", workspace = { mode = "worktree" } },
          { source_workspace_id = ws.id }
        )
        assert_eq(run_wt, nil)
        assert(type(wt_err) == "string")
        assert_eq(helpers.read_file(idx_path), raw)
        assert_eq(vim.fn.filereadable(ctx.repo .. "/.pide/runs.json"), 0)
        assert_eq(util.run_git(ctx.repo, { "worktree", "list", "--porcelain" }), wt_before)
      end
    end)
  end
)

local function seed_unopened_worktree_state(source_ws, exec_ws, run, missing_wt_root)
  local norm_src = util.normalize_path(source_ws.root)
  local norm_exec = util.normalize_path(exec_ws.root)
  local exec_runs_path = exec_ws.root .. "/.pide/runs.json"
  local exec_data = read_json_file(exec_runs_path)
  exec_data.runs["run-dead"] = {
    run_id = "run-dead",
    provider = "pide",
    role = "worker",
    status = "running",
    source_workspace_id = source_ws.id,
    source_workspace_root = norm_src,
    execution_workspace_id = exec_ws.id,
    execution_workspace_root = norm_exec,
    pid = 99999999,
    host = process.hostname(),
    start_token = "linux-proc-stat:1",
    created_at = 200,
    updated_at = 200,
  }
  exec_data.runs["run-unflushed"] = {
    run_id = "run-unflushed",
    provider = "pide",
    role = "worker",
    status = "completed",
    source_workspace_id = source_ws.id,
    source_workspace_root = norm_src,
    execution_workspace_id = exec_ws.id,
    execution_workspace_root = norm_exec,
    dedupe_key = "dk-unflushed",
    result = { summary = "unflushed rebuild", evidence = {} },
    created_at = 210,
    updated_at = 211,
    ended_at = 211,
  }
  local exec_json = vim.json.encode(exec_data)
  vim.fn.writefile({ exec_json }, exec_runs_path)

  local idx_path = source_ws.root .. "/.pide/runs-index.json"
  vim.fn.writefile({
    vim.json.encode({
      version = 1,
      runs = {
        [run.run_id] = {
          run_id = run.run_id,
          execution_workspace_id = exec_ws.id,
          execution_workspace_root = norm_exec,
          status = "running",
          updated_at = 1,
        },
        ["run-dead"] = {
          run_id = "run-dead",
          execution_workspace_id = exec_ws.id,
          execution_workspace_root = norm_exec,
          status = "running",
          updated_at = 200,
        },
        ["run-ghost"] = {
          run_id = "run-ghost",
          execution_workspace_id = exec_ws.id,
          execution_workspace_root = norm_exec,
          status = "running",
          updated_at = 1,
        },
        ["run-missing-wt"] = {
          run_id = "run-missing-wt",
          execution_workspace_id = "ws999",
          execution_workspace_root = util.normalize_path(missing_wt_root),
          status = "running",
          updated_at = 1,
        },
      },
    }),
  }, idx_path)
  return exec_runs_path, exec_json, idx_path
end

test(
  "unopened worktree restore recovers completed, dead, and unflushed runs and prunes ghosts",
  function()
    with_recovery_ws({ prefix = "subagent-unopened-wt", external_temp = true }, function(ctx)
      local source_ws = ctx.ws
      local old_source_id, source_root = source_ws.id, source_ws.root
      local exec_ws = create_managed_exec_ws(ctx, source_ws, "unopened-wt")

      local run = assert(
        subagents.spawn(
          { goal = "unopened check", dedupe_key = "dk-u1" },
          { source_workspace_id = source_ws.id, execution_workspace_id = exec_ws.id }
        )
      )
      wait_status(run.run_id, "completed")
      subagents.flush()

      local exec_runs_path, exec_json, idx_path =
        seed_unopened_worktree_state(source_ws, exec_ws, run, ctx.run_dir .. "/nonexistent-wt")

      local dummy_repo = ctx.track_path(helpers.make_git_repo(ctx.run_dir, "dummy-ws-first"))
      pide.reset_all()
      pide.setup({ agent = { command = ctx.cmd } })
      assert(workspace.open_default(dummy_repo, { silent = true, skip_git_cache_refresh = true }))
      local reopened = assert(
        workspace.open_default(source_root, { silent = true, skip_git_cache_refresh = true })
      )
      assert(reopened.id ~= old_source_id)

      assert_eq(subagents.get(run.run_id).source_workspace_id, reopened.id)
      assert_eq(subagents.get("run-dead").recovered_state, "incomplete")
      assert_eq(subagents.get("run-unflushed").status, "completed")
      local reconciled = read_json_file(idx_path)
      assert_eq(reconciled.runs["run-ghost"], nil)
      assert_eq(reconciled.runs["run-missing-wt"], nil)
      assert_eq(reconciled.runs[run.run_id].dedupe_key, "dk-u1")
      assert_eq(reconciled.runs["run-dead"].status, "failed")
      assert_eq(reconciled.runs["run-unflushed"].dedupe_key, "dk-unflushed")
      assert_eq(vim.trim(helpers.read_file(exec_runs_path)), exec_json)
    end)
  end
)

test("opening exec worktree before source avoids stale source_workspace_id collision", function()
  with_recovery_ws({ prefix = "subagent-exec-first", external_temp = true }, function(ctx)
    local source_ws = ctx.ws
    local source_root = source_ws.root
    local exec_ws = create_managed_exec_ws(ctx, source_ws, "exec-first-wt")
    local exec_root = exec_ws.root

    local run = assert(
      subagents.spawn(
        { goal = "exec-first reopen check" },
        { source_workspace_id = source_ws.id, execution_workspace_id = exec_ws.id }
      )
    )
    wait_status(run.run_id, "completed")
    subagents.flush()

    local exec_runs_path = exec_root .. "/.pide/runs.json"
    local data = read_json_file(exec_runs_path)
    data.runs[run.run_id].source_workspace_id = "ws-managed-exec-first-wt-1"
    vim.fn.writefile({ vim.json.encode(data) }, exec_runs_path)

    pide.reset_all()
    pide.setup({ agent = { command = ctx.cmd } })

    local reopened_exec = assert(workspace.open_managed(exec_root, { silent = true }))
    assert_eq(reopened_exec.id, "ws-managed-exec-first-wt-1")
    assert_eq(subagents.get(run.run_id).execution_workspace_id, reopened_exec.id)
    assert_eq(subagents.get(run.run_id).source_workspace_id, nil)
    assert_eq(vim.fn.filereadable(exec_root .. "/.pide/runs-index.json"), 0)

    local reopened_source =
      assert(workspace.open_default(source_root, { silent = true, skip_git_cache_refresh = true }))
    assert_eq(subagents.get(run.run_id).source_workspace_id, reopened_source.id)
  end)
end)

test(
  "restore_workspace preserves index entries for corrupt and unreadable exec workspaces",
  function()
    with_recovery_ws({ prefix = "subagent-preserve-corrupt", external_temp = true }, function(ctx)
      local src_ws = ctx.ws
      local wt_bad = create_managed_exec_ws(ctx, src_ws, "wt-bad")
      local wt_dir = create_managed_exec_ws(ctx, src_ws, "wt-dir")
      local wt_dir_root = wt_dir.root
      assert(workspace.archive(wt_dir.id, { force = true }))

      vim.fn.writefile({ "{corrupt-runs" }, wt_bad.root .. "/.pide/runs.json")
      vim.fn.mkdir(wt_dir_root .. "/.pide/runs.json", "p")
      assert(src_ws.store:write_json("runs-index.json", {
        version = 1,
        runs = {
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
        },
      }))

      subagents.reset()
      subagents.restore_workspace(src_ws)
      local after = read_json_file(src_ws.root .. "/.pide/runs-index.json")
      assert(after.runs["run-bad"] ~= nil)
      assert(after.runs["run-dir"] ~= nil)
    end)
  end
)

test(
  "external source reconciliation preserves own, corrupt-source, and unreconciled exec entries",
  function()
    with_recovery_ws({ prefix = "subagent-preserve-ext", external_temp = true }, function(ctx)
      local src_ws = ctx.ws
      local wt_ext = create_managed_exec_ws(ctx, src_ws, "wt-ext")
      local wt_other = create_managed_exec_ws(ctx, src_ws, "wt-other")

      assert(src_ws.store:write_json("runs.json", {
        version = 1,
        runs = {
          ["run-src-own"] = {
            run_id = "run-src-own",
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
      assert(after_ext.runs["run-src-own"] ~= nil)
      assert(after_ext.runs["run-ext"] ~= nil)
      assert(after_ext.runs["run-other-open"] ~= nil)

      vim.fn.writefile({ "{corrupt-src-runs" }, src_ws.root .. "/.pide/runs.json")
      subagents.reset()
      subagents.restore_workspace(wt_ext)
      local after_corrupt = read_json_file(src_ws.root .. "/.pide/runs-index.json")
      assert(after_corrupt.runs["run-src-own"] ~= nil)
      assert(after_corrupt.runs["run-ext"] ~= nil)
      assert(after_corrupt.runs["run-other-open"] ~= nil)
    end)
  end
)

-- Startup failure, read-only workspace, persistence rollback, and reset/leave hooks

test("startup failure persists failed record to runs.json and runs-index.json", function()
  with_recovery_ws("subagent-startup-fail", function(ctx)
    local ws = ctx.ws
    local run, err = subagents.spawn({ goal = "startup failure", workspace = CUR_WS }, {
      run_id = "run-bad-cmd",
      source_workspace_id = ws.id,
      command = { "/nonexistent-pide-subagent-bin-xyz" },
    })
    assert_eq(run, nil)
    assert(type(err) == "string")
    subagents.flush()

    local full = read_json_file(ws.root .. "/.pide/runs.json")
    assert_eq(full.runs["run-bad-cmd"].status, "failed")
    local idx = read_json_file(ws.root .. "/.pide/runs-index.json")
    assert_eq(idx.runs["run-bad-cmd"].status, "failed")
    assert_eq(#subagents.active_runs(ws.id), 0)
  end)
end)

test(
  "read-only workspace rejects run creation and restores historical runs without writing",
  function()
    with_recovery_ws({ prefix = "subagent-readonly", open_default = false }, function(ctx)
      local pide_dir = ctx.repo .. "/.pide"
      vim.fn.mkdir(pide_dir, "p")
      local runs_path = pide_dir .. "/runs.json"
      local initial_json = vim.json.encode({
        version = 1,
        runs = {
          ["run-hist-1"] = {
            run_id = "run-hist-1",
            status = "completed",
            source_workspace_id = "ws-old",
            execution_workspace_id = "ws-old",
            result = { summary = "historical ok", evidence = {} },
            created_at = 100,
            updated_at = 101,
            ended_at = 101,
          },
        },
      })
      vim.fn.writefile({ initial_json }, runs_path)
      vim.fn.writefile({
        vim.json.encode({
          pid = vim.fn.getpid(),
          host = process.hostname(),
          nonce = "foreign-owner-nonce",
        }),
      }, pide_dir .. "/lock")

      local ro_ws =
        assert(workspace.open_default(ctx.repo, { silent = true, skip_git_cache_refresh = true }))
      assert_eq(workspace.is_read_only(ro_ws), true)
      local run, spawn_err = subagents.spawn(
        { goal = "ro fail" },
        { source_workspace_id = ro_ws.id }
      )
      assert_eq(run, nil)
      assert_eq(spawn_err, "read_only")

      local restored, restore_err = subagents.restore_workspace(ro_ws)
      assert_eq(restore_err, nil)
      assert_eq(#restored, 1)
      assert_eq(subagents.get("run-hist-1").read_only, true)
      assert_eq(vim.fn.filereadable(pide_dir .. "/runs-index.json"), 0)
      assert_eq(vim.trim(helpers.read_file(runs_path)), initial_json)
    end)
  end
)

test("queued spawn persist failure removes run and rolls back per-thread quota", function()
  with_recovery_ws("subagent-persist-queue-rollback", function(ctx)
    local ws = ctx.ws
    subagents.setup({ max_concurrency = 1, max_spawns_per_thread = 2 })
    assert(
      subagents.spawn(
        { goal = "HOLD:slot-1", workspace = CUR_WS },
        { source_workspace_id = ws.id, parent_thread_id = "th-q-rb" }
      )
    )

    local orig_write = ws.store.write_json
    ctx.on_cleanup("restore write_json", function()
      ws.store.write_json = orig_write
    end)
    ws.store.write_json = function(self, name, ...)
      if name == "runs.json" then
        return false, "disk_full"
      end
      return orig_write(self, name, ...)
    end

    local failed_q, q_err = subagents.spawn({ goal = "queued fail", workspace = CUR_WS }, {
      run_id = "run-q-fail",
      source_workspace_id = ws.id,
      parent_thread_id = "th-q-rb",
    })
    assert_eq(failed_q, nil)
    assert_eq(q_err, "disk_full")
    assert_eq(subagents.get("run-q-fail"), nil)

    ws.store.write_json = orig_write
    local r2 = assert(
      subagents.spawn(
        { goal = "HOLD:slot-2", workspace = CUR_WS },
        { source_workspace_id = ws.id, parent_thread_id = "th-q-rb" }
      )
    )
    assert_eq(subagents.status(r2.run_id), "queued")
  end)
end)

test(
  "set_child_thread_id, mark_orphaned, and adopt_run roll back cleanly on persist failure",
  function()
    with_recovery_ws("subagent-persist-bind-rollback", function(ctx)
      local ws = ctx.ws
      local r = assert(
        subagents.spawn(
          { goal = "HOLD:bind-rb", workspace = CUR_WS },
          { source_workspace_id = ws.id }
        )
      )
      local orig_write = ws.store.write_json
      ctx.on_cleanup("restore write_json", function()
        ws.store.write_json = orig_write
      end)

      ws.store.write_json = function(self, name, ...)
        if name == "runs.json" then
          return false, "runs_write_failed"
        end
        return orig_write(self, name, ...)
      end
      local ok_set, set_err = subagents.set_child_thread_id(r.run_id, "th-bad-child")
      assert_eq(ok_set, false)
      assert_eq(set_err, "runs_write_failed")
      assert_eq(subagents.get(r.run_id).child_thread_id, nil)

      local ok_orph, orph_err = subagents.mark_orphaned(r.run_id)
      assert_eq(ok_orph, false)
      assert_eq(orph_err, "runs_write_failed")
      assert_eq(subagents.get(r.run_id).orphaned, nil)

      local fail_once = true
      ws.store.write_json = function(self, name, ...)
        if name == "runs.json" and fail_once then
          fail_once = false
          return false, "adopt_persist_failed"
        end
        return orig_write(self, name, ...)
      end
      local child, adopt_err = thread.adopt_run(r.run_id, { execution_workspace_id = ws.id })
      assert_eq(child, nil)
      assert_eq(adopt_err, "adopt_persist_failed")
      assert_eq(subagents.status(r.run_id), "failed")
      assert_eq(#thread.list(ws.id), 0)

      ws.store.write_json = orig_write
      assert_eq(subagents.mark_orphaned(r.run_id), true)
      subagents.reset()
      subagents.restore_workspace(ws)
      assert_eq(subagents.get(r.run_id).orphaned, true)
    end)
  end
)

test("subagents.reset stops active runs before flushing runs-index.json", function()
  with_recovery_ws("subagent-reset-flush", function(ctx)
    local ws = ctx.ws
    subagents.setup({ max_concurrency = 1 })
    local r1 = assert(
      subagents.spawn(
        { goal = "HOLD:reset-1", workspace = CUR_WS },
        { source_workspace_id = ws.id }
      )
    )
    local r2 = assert(
      subagents.spawn(
        { goal = "queued reset-2", workspace = CUR_WS },
        { source_workspace_id = ws.id }
      )
    )
    assert_eq(r1.status, "running")
    assert_eq(r2.status, "queued")

    subagents.reset()
    local idx = read_json_file(ctx.repo .. "/.pide/runs-index.json")
    assert_eq(idx.runs[r1.run_id].status, "cancelled")
    assert_eq(idx.runs[r2.run_id].status, "cancelled")
  end)
end)

test("VimLeavePre flushes state before notifying and leaves detached runs running", function()
  with_recovery_ws("subagent-vim-leave", function(ctx)
    local ws = ctx.ws
    local run = assert(
      subagents.spawn(
        { goal = "HOLD:leave-detached", role = "reviewer", workspace = CUR_WS },
        { source_workspace_id = ws.id }
      )
    )
    local order, notices, flush_active = {}, {}, 0
    ctx.on_cleanup(
      "unsub flush",
      subagents.on_flush(function(active)
        flush_active = #active
        table.insert(order, "flush")
      end)
    )
    vim.notify = function(msg, level)
      if level == vim.log.levels.WARN then
        table.insert(order, "notify")
        table.insert(notices, tostring(msg))
      end
    end

    assert(ws.store:write_json_debounced("leave-flush.json", { persisted = true }, 5000))
    vim.api.nvim_exec_autocmds("VimLeavePre", {})

    assert_eq(flush_active, 1)
    assert_eq(order[1], "flush")
    assert_eq(order[2], "notify")
    assert_eq(read_json_file(ws.root .. "/.pide/leave-flush.json").persisted, true)
    assert_eq(subagents.status(run.run_id), "running")
    assert_eq(process.is_pid_alive(run.pid), true)
    assert_contains(notices[1], run.run_id)
    assert(subagents.stop(run.run_id))
    subagents.reset()
    assert_eq(pcall(vim.api.nvim_get_autocmds, { group = "PideSubagentsLeave" }), false)
  end)
end)

test(
  "on_flush runs before ws.store closes even when workspace opened prior to reset/setup",
  function()
    with_recovery_ws("subagent-flush-before-close", function(ctx)
      local ws = ctx.ws
      subagents.reset()
      subagents.setup()
      local run = assert(
        subagents.spawn(
          { goal = "HOLD:before-close", workspace = CUR_WS },
          { source_workspace_id = ws.id }
        )
      )

      local flush_calls, store_closed_during, write_ok = 0, nil, nil
      ctx.on_cleanup(
        "unsub flush",
        subagents.on_flush(function(active)
          flush_calls = flush_calls + 1
          store_closed_during = ws.store.closed
          write_ok = ws.store:write_json("flush-before-close.json", { active = #active })
        end)
      )
      vim.notify = function() end

      vim.api.nvim_exec_autocmds("VimLeavePre", {})
      assert_eq(flush_calls, 1)
      assert_eq(store_closed_during, false)
      assert_eq(write_ok, true)
      assert_eq(ws.store.closed, true)
      assert_eq(read_json_file(ws.root .. "/.pide/flush-before-close.json").active, 1)
      assert(subagents.stop(run.run_id))
    end)
  end
)

-- Real OS process identity probing, detached stop guards, and crash recovery

test(
  "probe_run_process validates real OS detached sleeper PID, host, PGID, and start_token",
  function()
    with_recovery_ws("subagent-probe-identity", function(ctx)
      local pid = spawn_detached_sleeper(ctx.on_cleanup)
      local token = process.capture_start_token(pid)
      local _, os_token_supported = process.read_os_start_token(pid)
      assert_eq(os_token_supported, true)

      local ok_probe = subagents.probe_run_process({
        pid = pid,
        host = process.hostname(),
        start_token = token,
      })
      assert_eq(ok_probe.alive, true)
      assert_eq(ok_probe.token_match, true)

      if vim.fn.has("win32") == 0 then
        assert_eq(process.read_pgid(pid), pid)
      end

      local reused = subagents.probe_run_process({
        pid = pid,
        host = process.hostname(),
        start_token = "linux-proc-stat:0",
      })
      assert_eq(reused.alive, false)
      assert_eq(reused.pid_reused, true)
    end)
  end
)

test(
  "detached stop fails closed on identity mismatch or read-only source without killing sleeper",
  function()
    with_recovery_ws("subagent-detached-stop-guard", function(ctx)
      local ws = ctx.ws
      local pid = spawn_detached_sleeper(ctx.on_cleanup)
      local token = process.capture_start_token(pid)

      vim.fn.writefile({
        vim.json.encode({
          version = 1,
          runs = {
            ["run-det"] = {
              run_id = "run-det",
              status = "running",
              source_workspace_id = ws.id,
              execution_workspace_id = ws.id,
              pid = pid,
              pgid = pid,
              host = process.hostname(),
              start_token = token,
              created_at = os.time(),
              updated_at = os.time(),
            },
          },
        }),
      }, ws.root .. "/.pide/runs.json")

      subagents.reset()
      subagents.restore_workspace(ws)
      local detached = assert(subagents.get("run-det"))
      assert_eq(detached.recovered_state, "detached_running")

      detached.host = "foreign-host.invalid"
      assert_contains(select(2, subagents.stop("run-det")), "host_mismatch")
      detached.host = process.hostname()
      detached.start_token = "linux-proc-stat:0"
      assert_contains(select(2, subagents.stop("run-det")), "pid_reused")
      detached.start_token = "spawn:1:2"
      assert_contains(select(2, subagents.stop("run-det")), "unverified_start_token")
      detached.start_token = nil
      assert_contains(select(2, subagents.stop("run-det")), "missing_start_token")

      local ro_repo = ctx.track_path(helpers.make_git_repo(ctx.run_dir, "ro-source-ws"))
      vim.fn.mkdir(ro_repo .. "/.pide", "p")
      vim.fn.writefile({
        vim.json.encode({ pid = vim.fn.getpid(), host = process.hostname(), nonce = "ro-lock" }),
      }, ro_repo .. "/.pide/lock")
      local ro_src =
        assert(workspace.open_default(ro_repo, { silent = true, skip_git_cache_refresh = true }))
      detached.start_token = token
      detached.source_workspace_id = ro_src.id
      detached.source_workspace_root = util.normalize_path(ro_src.root)
      assert_eq(select(2, subagents.stop("run-det")), "read_only")
      assert_eq(process.probe_pid(pid), true)
    end)
  end
)

test(
  "real crash recovery marks dead Pi RPC run incomplete and stops surviving detached process",
  function()
    with_recovery_ws({ prefix = "subagent-crash-recovery", open_default = false }, function(ctx)
      local ready_path = ctx.run_dir .. "/child-ready.json"
      local script_path = ctx.run_dir .. "/crash_host.lua"
      local lingering_session = ctx.repo .. "/.pide/sessions/lingering.jsonl"
      vim.fn.writefile(
        vim.split(
          build_crash_host_script(ctx.repo, ready_path, lingering_session),
          "\n",
          { plain = true }
        ),
        script_path
      )

      local child_exited, ready = false, nil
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

      ctx.on_cleanup("kill crash recovery processes", function()
        if not child_exited then
          pcall(child_sys.kill, child_sys, "sigkill")
          pcall(child_sys.wait, child_sys, 2000)
        end
        if not ready and vim.fn.filereadable(ready_path) == 1 then
          local ok, parsed = pcall(read_json_file, ready_path)
          if ok and type(parsed) == "table" then
            ready = parsed
          end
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
      ready = read_json_file(ready_path)

      pcall(vim.uv.kill, ready.child_pid, "sigkill")
      pcall(child_sys.kill, child_sys, "sigkill")
      helpers.wait_for(function()
        return child_exited
          and not process.probe_pid(ready.child_pid)
          and not process.probe_pid(ready.rpc_pid)
      end, 5000, "crashed host and Pi RPC child must exit")
      assert_eq(process.probe_pid(ready.lingering_pid), true)

      local ws =
        assert(workspace.open_default(ctx.repo, { silent = true, skip_git_cache_refresh = true }))
      assert_eq(workspace.is_read_only(ws), false)
      local rpc_rec = assert(subagents.get(ready.rpc_run_id))
      assert_eq(rpc_rec.status, "failed")
      assert_eq(rpc_rec.recovered_state, "incomplete")

      local ling = assert(subagents.get(ready.lingering_run_id))
      assert_eq(ling.recovered_state, "detached_running")
      assert_eq(subagents.steer(ready.lingering_run_id, "unreachable"), false)
      assert_eq(subagents.stop(ready.lingering_run_id), true)
      assert_eq(subagents.status(ready.lingering_run_id), "cancelled")
      assert_eq(process.probe_pid(ready.lingering_pid), false)

      subagents.flush()
      assert_eq(
        read_json_file(ctx.repo .. "/.pide/runs.json").runs[ready.lingering_run_id].status,
        "cancelled"
      )
      assert_eq(
        read_json_file(ctx.repo .. "/.pide/runs-index.json").runs[ready.rpc_run_id].status,
        "failed"
      )
    end)
  end
)

-- Focused offline transcript recovery tests (split by run state)

test("offline restore loads completed and cancelled subagent transcripts read-only", function()
  with_recovery_ws("subagent-offline-terminal", function(ctx)
    local ws = ctx.ws
    local done_sf = ws.root .. "/.pide/sessions/sub-done.jsonl"
    local cancel_sf = ws.root .. "/.pide/sessions/sub-cancel.jsonl"
    write_session_jsonl(done_sf, "sub-done", "do completed", "completed reply")
    write_session_jsonl(cancel_sf, "sub-cancel", "do cancelled", "partial cancel")
    local get_spawns = install_zero_spawn_spy(ctx)

    write_offline_fixture(ws, {
      ["run-done"] = {
        run_id = "run-done",
        status = "completed",
        child_thread_id = "th-done",
        source_workspace_id = ws.id,
        execution_workspace_id = ws.id,
        session_file = done_sf,
      },
      ["run-cancel"] = {
        run_id = "run-cancel",
        status = "cancelled",
        child_thread_id = "th-cancel",
        source_workspace_id = ws.id,
        execution_workspace_id = ws.id,
        session_file = cancel_sf,
      },
    }, {
      {
        id = "th-done",
        ws_id = ws.id,
        title = "Done",
        status = "running",
        origin = "subagent",
        run_id = "run-done",
        session_file = done_sf,
        messages = {},
      },
      {
        id = "th-cancel",
        ws_id = ws.id,
        title = "Cancel",
        status = "running",
        origin = "subagent",
        run_id = "run-cancel",
        session_file = cancel_sf,
        messages = {},
      },
    })

    local th_done = assert(thread.get("th-done"))
    local th_cancel = assert(thread.get("th-cancel"))
    assert_eq(th_done.status, "idle")
    assert_eq(th_done.read_only, true)
    assert_eq(th_done.messages[2].text, "completed reply")
    assert_eq(th_cancel.status, "interrupted")
    assert_eq(th_cancel.messages[2].text, "partial cancel")
    assert_eq(select(2, thread.send("th-done", "do not revive")), "read_only")
    assert_eq(get_spawns(), 0)
  end)
end)

test(
  "offline restore marks budget_exhausted and dead running runs as failed read-only history",
  function()
    with_recovery_ws("subagent-offline-dead", function(ctx)
      local ws = ctx.ws
      local dead_sf = ws.root .. "/.pide/sessions/sub-dead.jsonl"
      write_session_jsonl(dead_sf, "sub-dead", "do dead", "before crash")
      local get_spawns = install_zero_spawn_spy(ctx)

      write_offline_fixture(ws, {
        ["run-budget"] = {
          run_id = "run-budget",
          status = "budget_exhausted",
          partial = true,
          reason = "max_turns",
          child_thread_id = "th-budget",
          source_workspace_id = ws.id,
          execution_workspace_id = ws.id,
        },
        ["run-dead"] = {
          run_id = "run-dead",
          status = "running",
          child_thread_id = "th-dead",
          source_workspace_id = ws.id,
          execution_workspace_id = ws.id,
          session_file = dead_sf,
          pid = 99999999,
          host = process.hostname(),
          start_token = "linux-proc-stat:1",
        },
      }, {
        {
          id = "th-budget",
          ws_id = ws.id,
          title = "Budget",
          status = "unread",
          origin = "subagent",
          run_id = "run-budget",
          messages = {},
        },
        {
          id = "th-dead",
          ws_id = ws.id,
          title = "Dead",
          status = "running",
          origin = "subagent",
          run_id = "run-dead",
          session_file = dead_sf,
          messages = {},
        },
      })

      assert_eq(thread.get("th-budget").status, "failed")
      assert_eq(thread.get("th-budget").read_only, true)
      local th_dead = assert(thread.get("th-dead"))
      assert_eq(th_dead.status, "failed")
      assert_eq(th_dead.recovered_state, "incomplete")
      assert_eq(th_dead.read_only, true)
      assert_eq(th_dead.messages[2].text, "before crash")
      assert_eq(get_spawns(), 0)
    end)
  end
)

test(
  "offline restore keeps detached_running active with notice and blocks mark_incomplete",
  function()
    with_recovery_ws("subagent-offline-detached", function(ctx)
      local ws = ctx.ws
      local det_sf = ws.root .. "/.pide/sessions/sub-detached.jsonl"
      write_session_jsonl(det_sf, "sub-detached", "do detached", "still running")
      local pid = spawn_detached_sleeper(ctx.on_cleanup)
      local get_spawns = install_zero_spawn_spy(ctx)

      write_offline_fixture(ws, {
        ["run-detached"] = {
          run_id = "run-detached",
          status = "running",
          child_thread_id = "th-detached",
          source_workspace_id = ws.id,
          execution_workspace_id = ws.id,
          session_file = det_sf,
          pid = pid,
          pgid = pid,
          host = process.hostname(),
          start_token = process.capture_start_token(pid),
        },
      }, {
        {
          id = "th-detached",
          ws_id = ws.id,
          title = "Detached",
          status = "running",
          origin = "subagent",
          run_id = "run-detached",
          session_file = det_sf,
          messages = {},
        },
      })

      local th_det = assert(thread.get("th-detached"))
      assert_eq(th_det.status, "running")
      assert_eq(th_det.recovered_state, "detached_running")
      assert_eq(th_det.messages[2].text, "still running")
      assert_contains(
        thread.transcript_format.render_thread_lines(th_det)[1],
        "Detached subagent run run-detached"
      )
      assert_eq(
        select(2, subagents.mark_incomplete("run-detached", "x")),
        "run is detached_running"
      )
      assert_eq(#subagents.active_runs(ws.id), 1)
      assert_eq(select(2, thread.reconcile("th-detached")), "read_only")
      assert_eq(get_spawns(), 0)
    end)
  end
)

test(
  "offline restore reconciles missing-run, one-sided, and stray-owner subagent bindings",
  function()
    with_recovery_ws("subagent-offline-orphans", function(ctx)
      local ws = ctx.ws
      local missing_sf = ws.root .. "/.pide/sessions/sub-missing.jsonl"
      write_session_jsonl(missing_sf, "sub-missing", "do missing", "orphaned msg")
      local get_spawns = install_zero_spawn_spy(ctx)

      write_offline_fixture(ws, {
        ["run-no-child"] = {
          run_id = "run-no-child",
          status = "completed",
          source_workspace_id = ws.id,
          execution_workspace_id = ws.id,
        },
        ["run-other-child"] = {
          run_id = "run-other-child",
          status = "completed",
          child_thread_id = "th-owner",
          source_workspace_id = ws.id,
          execution_workspace_id = ws.id,
        },
      }, {
        {
          id = "th-missing",
          ws_id = ws.id,
          title = "Missing",
          status = "running",
          origin = "subagent",
          run_id = "run-does-not-exist",
          session_file = missing_sf,
          messages = {},
        },
        {
          id = "th-one-sided",
          ws_id = ws.id,
          title = "OneSided",
          status = "running",
          origin = "subagent",
          run_id = "run-no-child",
          messages = {},
        },
        {
          id = "th-stray",
          ws_id = ws.id,
          title = "Stray",
          status = "running",
          origin = "subagent",
          run_id = "run-other-child",
          messages = {},
        },
        {
          id = "th-owner",
          ws_id = ws.id,
          title = "Owner",
          status = "unread",
          origin = "subagent",
          run_id = "run-other-child",
          messages = {},
        },
      })

      assert_eq(thread.get("th-missing").recovered_state, "incomplete")
      assert_eq(thread.get("th-missing").messages[2].text, "orphaned msg")
      assert_eq(thread.get("th-one-sided").recovered_state, "incomplete")
      assert_eq(subagents.get("run-no-child").recovered_state, "incomplete")
      assert_eq(read_json_file(ws.root .. "/.pide/runs.json").runs["run-no-child"].status, "failed")
      assert_eq(thread.get("th-stray").status, "failed")
      assert_eq(subagents.get("run-other-child").status, "completed")
      assert_eq(thread.get("th-owner").status, "idle")
      assert_eq(get_spawns(), 0)
    end)
  end
)

test(
  "restore_workspace preserves parent-chain max_depth enforcement across API, form, and Reviewer",
  function()
    with_recovery_ws("subagent-depth-restore", function(ctx)
      local ws = ctx.ws
      local repo_root = ws.root
      subagents.setup({ max_depth = 1 })
      local parent = assert(thread.create({ ws_id = ws.id, title = "Root" }))
      local run = assert(
        subagents.spawn(
          { goal = "depth one", workspace = CUR_WS },
          { source_workspace_id = ws.id, parent_thread_id = parent.id }
        )
      )
      local child = assert(thread.adopt_run(run.run_id, { parent_thread_id = parent.id }))
      wait_status(run.run_id, "completed")
      local saved_child_id = child.id

      subagents.flush()
      review.reset()
      subagents.reset()
      thread.reset()
      workspace.reset()

      local reopened =
        assert(workspace.open_default(repo_root, { silent = true, skip_git_cache_refresh = true }))
      assert_eq(select(2, subagents.restore_workspace(reopened)), nil)
      assert_eq(select(2, thread.restore_workspace(reopened)), nil)
      assert_eq(select(2, review.restore_workspace(reopened)), nil)
      subagents.setup({ max_depth = 1 })

      local get_spawns = install_zero_spawn_spy(ctx)
      assert_contains(
        select(
          2,
          subagents.spawn({ goal = "nested" }, {
            source_workspace_id = reopened.id,
            parent_thread_id = saved_child_id,
          })
        ),
        "max_depth_exceeded"
      )
      local form = assert(ui.open_subagent_create({
        parent_thread_id = saved_child_id,
        source_workspace_id = reopened.id,
        task = { goal = "nested form" },
      }))
      assert_contains(select(2, form.submit({ interactive = false })), "max_depth_exceeded")
      form.close()

      assert_contains(
        select(
          2,
          review.start_reviewer_run({
            ws_id = reopened.id,
            thread_id = saved_child_id,
            scope = { kind = "uncommitted", base_ref = "HEAD" },
            axes = { standards = true, spec = false },
            silent = true,
          })
        ),
        "max_depth_exceeded"
      )
      assert_eq(get_spawns(), 0)
    end)
  end
)

suite.run()
