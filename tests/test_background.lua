local background = require("pide.background")
local config = require("pide.config")
local helpers = require("tests.helpers")
local pide = require("pide")
local process = require("pide.process")
local thread = require("pide.thread")
local util = require("pide.util")
local workspace = require("pide.workspace")

local uv = vim.uv
local suite = helpers.new_suite("background")

local function write_py_script(dir, name, body)
  local path = dir .. "/" .. name
  assert(
    vim.fn.writefile(vim.split(body, "\n", { plain = true }), path) == 0,
    "failed to write python script: " .. path
  )
  return path
end

local function write_emit_script(dir)
  return write_py_script(
    dir,
    "emit.py",
    [[
import sys
sys.stdout.write("out-line-1\n")
sys.stderr.write("err-line-2\n")
sys.stdout.write("out-line-3\n")
sys.stdout.flush()
sys.stderr.flush()
]]
  )
end

local function write_background_index(repo, tasks)
  local bg_json_path = repo .. "/.pide/background.json"
  vim.fn.mkdir(repo .. "/.pide", "p")
  assert(
    vim.fn.writefile({ vim.json.encode({ version = 1, tasks = tasks }) }, bg_json_path) == 0,
    "failed to write background.json"
  )
  return bg_json_path
end

local function kill_pid_fallback(pid)
  if not process.is_positive_int(pid) or not process.is_pid_alive(pid) then
    return
  end
  if util.is_windows() then
    pcall(function()
      vim.system({ "taskkill", "/T", "/F", "/PID", tostring(pid) }, { text = true }):wait(2000)
    end)
  else
    pcall(uv.kill, -pid, "sigkill")
    pcall(uv.kill, pid, "sigkill")
  end
  vim.wait(2000, function()
    return not process.is_pid_alive(pid)
  end, 15)
end

local function start_task_in_child_nvim(repo, script_path, reason, meta_path)
  helpers.run_child_nvim(string.format(
    [[
    local pide = require("pide")
    local background = require("pide.background")
    local workspace = require("pide.workspace")
    local util = require("pide.util")
    pide.setup({})
    local ws = assert(workspace.open_default(%q, { silent = true }))
    local task = assert(background.start({
      ws_id = ws.id,
      command = { %q, "-u", %q },
      reason = %q,
    }))
    vim.fn.writefile({
      vim.json.encode({
        task_id = task.task_id,
        pid = task.pid,
        log_path = task.log_path,
      }),
    }, %q)
    local notice = assert(background.format_leave_notice())
    assert(notice:find(task.task_id, 1, true))
    assert(notice:find("command=" .. table.concat(task.command, " "), 1, true))
    assert(notice:find("status=running", 1, true))
    assert(notice:find("workspace=" .. ws.id, 1, true))
    assert(notice:find("log=" .. task.log_path, 1, true))
    if util.is_windows() then
      assert(notice:find("Job Object", 1, true))
      assert(notice:find("exited", 1, true))
    else
      assert(notice:find("detached_running", 1, true))
    end
    ]],
    repo,
    helpers.PYTHON,
    script_path,
    reason,
    meta_path
  ))
  return vim.json.decode(helpers.read_file(meta_path))
end

local function launch_host_exit_task(ctx)
  local tick_script = write_py_script(
    ctx.run_dir,
    "detached_ticks.py",
    [[
import sys, time
for i in range(400):
    sys.stdout.write(f"detached-tick-{i}\n")
    sys.stdout.flush()
    time.sleep(0.04)
]]
  )
  local meta_path = ctx.run_dir .. "/detached-meta.json"
  local child_pid = nil
  local verified_dead = false
  ctx.on_cleanup("kill host-exit background process", function()
    if verified_dead then
      return
    end
    if child_pid == nil and uv.fs_stat(meta_path) ~= nil then
      local ok, decoded = pcall(function()
        return vim.json.decode(helpers.read_file(meta_path))
      end)
      if ok and type(decoded) == "table" then
        child_pid = decoded.pid
      end
    end
    kill_pid_fallback(child_pid)
  end)

  local meta = start_task_in_child_nvim(ctx.repo, tick_script, "verify host exit policy", meta_path)
  child_pid = meta.pid
  return meta, function()
    verified_dead = true
    child_pid = nil
  end
end

local function spawn_sigkill_host_child(ctx, tick_script, ready_path)
  local child_script = ctx.run_dir .. "/host_child.lua"
  local child_code = string.format(
    [[
local pide = require("pide")
local background = require("pide.background")
local workspace = require("pide.workspace")
pide.setup({})
local ws = assert(workspace.open_default(%q, { silent = true }))
local task = assert(background.start({
  ws_id = ws.id,
  command = { %q, "-u", %q },
  reason = "survive abrupt host SIGKILL",
}))
local tmp = %q .. ".tmp"
vim.fn.writefile({
  vim.json.encode({
    task_id = task.task_id,
    pid = task.pid,
    log_path = task.log_path,
  }),
}, tmp)
assert(vim.uv.fs_rename(tmp, %q))
vim.wait(30000, function()
  return false
end, 50)
]],
    ctx.repo,
    helpers.PYTHON,
    tick_script,
    ready_path,
    ready_path
  )
  assert(
    vim.fn.writefile(vim.split(child_code, "\n", { plain = true }), child_script) == 0,
    "failed to write child host script"
  )
  return vim.system({
    vim.v.progpath,
    "--headless",
    "-u",
    helpers.REPO_ROOT .. "/tests/minimal_init.lua",
    "-l",
    child_script,
  }, { cwd = helpers.REPO_ROOT, text = true })
end

local function seed_recovered_waiter(ctx, task_id, cap, thread_id)
  local gate_file = ctx.run_dir .. "/" .. task_id .. "-release.flag"
  local waiter_script = write_py_script(
    ctx.run_dir,
    task_id .. "_waiter.py",
    [[
import os, sys, time
gate = sys.argv[1]
for i in range(20):
    sys.stdout.write(f"pre-{i:02d}-" + ("a" * 40) + "\n")
sys.stdout.flush()
deadline = time.time() + 15
while not os.path.exists(gate) and time.time() < deadline:
    time.sleep(0.02)
sys.stdout.write("natural-exit-tail\n")
sys.stdout.flush()
]]
  )
  local rel_log = ".pide/background/" .. task_id .. ".log"
  local abs_log = ctx.repo .. "/" .. rel_log
  local handle = assert(process.spawn_redirected({
    argv = { helpers.PYTHON, "-u", waiter_script, gate_file },
    verbatim = false,
    display = waiter_script,
  }, {
    log_path = abs_log,
    cwd = ctx.repo,
    detached = not util.is_windows(),
  }))
  ctx.on_cleanup("kill simulated detached task", function()
    kill_pid_fallback(handle.pid)
  end)

  helpers.wait_for(function()
    local st = uv.fs_stat(abs_log)
    return st ~= nil and st.size > cap
  end, 3000, "simulated detached process should produce oversized initial log")

  local bg_json_path = write_background_index(ctx.repo, {
    [task_id] = {
      task_id = task_id,
      ws_id = ctx.ws.id,
      workspace_root = ctx.repo,
      thread_id = thread_id,
      parent_thread_id = thread_id,
      command = { helpers.PYTHON, "-u", waiter_script, gate_file },
      cwd = ctx.repo,
      reason = "recovered natural exit",
      status = "running",
      pid = handle.pid,
      pgid = handle.pgid,
      host = handle.host,
      start_token = handle.start_token,
      log_path = rel_log,
      log_cap_bytes = cap,
      log_truncated = false,
      started_at = os.time(),
    },
  })
  return {
    gate_file = gate_file,
    rel_log = rel_log,
    abs_log = abs_log,
    bg_json_path = bg_json_path,
  }
end

local function make_identity_task(ws_id, repo, id, fields)
  return vim.tbl_extend("force", {
    task_id = id,
    ws_id = ws_id,
    workspace_root = repo,
    command = { "echo", id },
    cwd = repo,
    reason = id .. " task",
    status = "running",
    log_path = ".pide/background/" .. id .. ".log",
    log_cap_bytes = 1048576,
    started_at = 1,
  }, fields)
end

suite.test(
  "setup uses config defaults and start rejects missing reason, empty command, and unknown ws_id",
  function()
    helpers.with_workspace("bg-args", function(ctx)
      local cfg = background.setup()
      helpers.assert_eq(cfg.log_cap_bytes, config.get().background.log_cap_bytes)

      local missing_task, missing_reason_err = background.start({
        ws_id = ctx.ws.id,
        command = { helpers.PYTHON, "-c", "print('x')" },
      })
      helpers.assert_eq(missing_task, nil)
      helpers.assert_eq(missing_reason_err, "reason is required")

      local bad_cmd_task, bad_cmd_err = background.start({
        ws_id = ctx.ws.id,
        command = {},
        reason = "invalid",
      })
      helpers.assert_eq(bad_cmd_task, nil)
      helpers.assert_eq(type(bad_cmd_err), "string")

      local bad_ws, bad_ws_err = background.start({
        ws_id = "ws-nonexistent",
        command = { helpers.PYTHON, "-c", "print('never-run')" },
        reason = "must reject unknown ws_id",
      })
      helpers.assert_eq(bad_ws, nil)
      helpers.assert_contains(bad_ws_err, "not found")
      helpers.assert_eq(#background.list(ctx.ws.id), 0)
    end)
  end
)

suite.test(
  "start captures stdout and stderr and exposes metadata via get, list, and output",
  function()
    helpers.with_workspace("bg-capture", function(ctx)
      local emit_script = write_emit_script(ctx.run_dir)
      local task = assert(background.start({
        ws_id = ctx.ws.id,
        command = { helpers.PYTHON, "-u", emit_script },
        reason = "capture stdout and stderr",
      }))
      helpers.wait_for(function()
        local cur = background.get(task.task_id)
        return cur ~= nil and cur.status == "completed"
      end, 5000, "emit task should complete")

      local got = assert(background.get(task.task_id))
      helpers.assert_eq(got.reason, "capture stdout and stderr")
      helpers.assert_eq(got.status, "completed")
      helpers.assert_eq(got.exit_code, 0)
      helpers.assert_eq(got.log_path, ".pide/background/" .. task.task_id .. ".log")

      local listed = background.list(ctx.ws.id)
      helpers.assert_eq(#listed, 1)
      helpers.assert_eq(listed[1].task_id, task.task_id)

      local out = assert(background.output(task.task_id))
      helpers.assert_eq(out.status, "completed")
      helpers.assert_eq(out.exit_code, 0)
      helpers.assert_contains(out.text, "out-line-1")
      helpers.assert_contains(out.text, "err-line-2")
      helpers.assert_contains(out.text, "out-line-3")
    end)
  end
)

suite.test("output supports tail_lines and offset/max_bytes slicing on completed task", function()
  helpers.with_workspace("bg-slice", function(ctx)
    local emit_script = write_emit_script(ctx.run_dir)
    local task = assert(background.start({
      ws_id = ctx.ws.id,
      command = { helpers.PYTHON, "-u", emit_script },
      reason = "slice log output",
    }))
    helpers.wait_for(function()
      local cur = background.get(task.task_id)
      return cur ~= nil and cur.status == "completed"
    end, 5000, "slice task should complete")

    local tail_out = assert(background.output(task.task_id, { tail_lines = 2 }))
    assert(not tail_out.text:find("out-line-1", 1, true))
    helpers.assert_contains(tail_out.text, "err-line-2")
    helpers.assert_contains(tail_out.text, "out-line-3")

    local slice_out = assert(background.output(task.task_id, { offset = 0, max_bytes = 10 }))
    helpers.assert_eq(#slice_out.text, 10)
    helpers.assert_eq(slice_out.next_offset, 10)
    helpers.assert_eq(slice_out.truncated, true)
  end)
end)

suite.test("start executes shell string command and captures output", function()
  helpers.with_workspace("bg-shell-str", function(ctx)
    local str_task = assert(background.start({
      ws_id = ctx.ws.id,
      command = "echo shell-string-ok",
      reason = "verify string command",
    }))
    helpers.wait_for(function()
      local cur = background.get(str_task.task_id)
      return cur ~= nil and cur.status == "completed"
    end, 5000, "string command should complete")

    local str_out = assert(background.output(str_task.task_id))
    helpers.assert_eq(str_out.status, "completed")
    helpers.assert_eq(str_out.exit_code, 0)
    helpers.assert_contains(str_out.text, "shell-string-ok")
  end)
end)

suite.test(
  "stop isolates only the target task and duplicate stop returns task_not_running",
  function()
    helpers.with_workspace("bg-stop-iso", function(ctx)
      local sleeper_script = write_py_script(
        ctx.run_dir,
        "sleeper.py",
        [[
import sys, time
label = sys.argv[1]
for i in range(600):
    sys.stdout.write(f"{label}-{i}\n")
    sys.stdout.flush()
    time.sleep(0.05)
]]
      )
      local task_a = assert(background.start({
        ws_id = ctx.ws.id,
        command = { helpers.PYTHON, "-u", sleeper_script, "alpha" },
        reason = "sibling alpha",
      }))
      ctx.on_cleanup("kill task_a", function()
        kill_pid_fallback(task_a.pid)
      end)

      local task_b = assert(background.start({
        ws_id = ctx.ws.id,
        command = { helpers.PYTHON, "-u", sleeper_script, "beta" },
        reason = "sibling beta",
      }))
      ctx.on_cleanup("kill task_b", function()
        kill_pid_fallback(task_b.pid)
      end)

      helpers.assert_eq(#background.active_tasks(ctx.ws.id), 2)

      local stopped_a, stop_a_err = background.stop(task_a.task_id)
      helpers.assert_eq(stopped_a, true, "stop task_a failed: " .. tostring(stop_a_err))
      helpers.assert_eq(background.get(task_a.task_id).status, "stopped")
      assert(not process.is_pid_alive(task_a.pid), "task_a process must be terminated")

      local still_b = assert(background.get(task_b.task_id))
      helpers.assert_eq(still_b.status, "running", "stopping task_a must not affect task_b")
      assert(process.is_pid_alive(task_b.pid), "task_b OS process must remain alive")
      helpers.assert_eq(#background.active_tasks(ctx.ws.id), 1)

      local stopped_b, stop_b_err = background.stop(task_b.task_id)
      helpers.assert_eq(stopped_b, true, "stop task_b failed: " .. tostring(stop_b_err))
      helpers.assert_eq(background.get(task_b.task_id).status, "stopped")
      helpers.assert_eq(#background.active_tasks(ctx.ws.id), 0)

      local repeat_stop, repeat_err = background.stop(task_b.task_id)
      helpers.assert_eq(repeat_stop, false)
      helpers.assert_eq(repeat_err, "task_not_running")
    end)
  end
)

suite.test("bounded log cap enforces on-disk size and retains tail output", function()
  helpers.with_workspace("bg-log-cap", function(ctx)
    local flood_script = write_py_script(
      ctx.run_dir,
      "flood.py",
      [[
import sys, time
for i in range(150):
    line = f"row-{i:04d}-" + ("x" * 70) + "\n"
    if i % 2 == 0:
        sys.stdout.write(line)
        sys.stdout.flush()
    else:
        sys.stderr.write(line)
        sys.stderr.flush()
    if i % 25 == 0:
        time.sleep(0.015)
sys.stdout.write("final-marker\n")
sys.stdout.flush()
]]
    )

    local cap = 512
    local cap_task = assert(background.start({
      ws_id = ctx.ws.id,
      command = { helpers.PYTHON, "-u", flood_script },
      reason = "verify bounded log cap",
      log_cap_bytes = cap,
    }))

    helpers.wait_for(function()
      local cur = background.get(cap_task.task_id)
      return cur ~= nil and cur.status == "completed"
    end, 5000, "flood task should complete")

    local abs_log = ctx.repo .. "/" .. cap_task.log_path
    local st = assert(uv.fs_stat(abs_log), "log file must exist on disk")
    assert(
      st.size <= cap,
      string.format("on-disk log size (%d) must be <= log_cap_bytes (%d)", st.size, cap)
    )

    local cap_out = assert(background.output(cap_task.task_id))
    helpers.assert_eq(cap_out.truncated, true, "truncated flag must be true when log exceeded cap")
    assert(#cap_out.text <= cap)
    helpers.assert_contains(cap_out.text, "final-marker")
  end)
end)

if util.is_windows() then
  suite.test("host Neovim exit terminates Windows Job Object task and reconciles exited", function()
    helpers.with_workspace({ prefix = "bg-host-exit-win", open_default = false }, function(ctx)
      local meta, mark_dead = launch_host_exit_task(ctx)

      helpers.wait_for(function()
        return not process.is_pid_alive(meta.pid)
      end, 5000, "Windows non-detached background process must terminate with host Job Object")
      mark_dead()

      pide.setup({})
      local restored_ws = assert(workspace.open_default(ctx.repo, { silent = true }))
      local reconciled = assert(background.get(meta.task_id))
      helpers.assert_eq(reconciled.status, "exited")
      helpers.assert_eq(reconciled.recovered, true)
      helpers.assert_eq(#background.active_tasks(restored_ws.id), 0)

      local persisted = vim.json.decode(helpers.read_file(ctx.repo .. "/.pide/background.json"))
      helpers.assert_eq(persisted.tasks[meta.task_id].status, "exited")

      local out = assert(background.output(meta.task_id))
      helpers.assert_eq(out.status, "exited")
      helpers.assert_eq(out.reason, "verify host exit policy")
      helpers.assert_eq(out.log_path, meta.log_path)
    end)
  end)
else
  suite.test("host Neovim exit keeps POSIX detached task alive for restore and stop", function()
    helpers.with_workspace({ prefix = "bg-host-exit-posix", open_default = false }, function(ctx)
      local meta, mark_dead = launch_host_exit_task(ctx)
      local detached_log = ctx.repo .. "/" .. meta.log_path

      assert(
        process.is_pid_alive(meta.pid),
        "POSIX detached background process must survive child Neovim exit"
      )
      local st_before = uv.fs_stat(detached_log)
      local size_before = st_before and st_before.size or 0
      helpers.wait_for(function()
        local st_now = uv.fs_stat(detached_log)
        return st_now ~= nil and st_now.size > size_before
      end, 3000, "detached process must keep writing to its log file after host exit")

      pide.setup({})
      local restored_ws = assert(workspace.open_default(ctx.repo, { silent = true }))
      local recovered = assert(background.get(meta.task_id))
      helpers.assert_eq(recovered.status, "detached_running")
      helpers.assert_eq(recovered.recovered, true)
      helpers.assert_eq(recovered.reason, "verify host exit policy")
      helpers.assert_eq(#background.active_tasks(restored_ws.id), 1)

      local live_out = assert(background.output(meta.task_id))
      helpers.assert_eq(live_out.status, "detached_running")
      helpers.assert_contains(live_out.text, "detached-tick-")

      local stopped, stop_err = background.stop(meta.task_id)
      helpers.assert_eq(stopped, true, "must stop recovered task: " .. tostring(stop_err))
      helpers.assert_eq(background.get(meta.task_id).status, "stopped")
      assert(not process.is_pid_alive(meta.pid), "detached OS process must be stopped")
      mark_dead()
    end)
  end)

  suite.test(
    "abrupt SIGKILL of host Neovim preserves detached POSIX background task for restore and stop",
    function()
      helpers.with_workspace(
        { prefix = "bg-sigkill-host", open_default = false, setup = false },
        function(ctx)
          local tick_script = write_py_script(
            ctx.run_dir,
            "sigkill_ticks.py",
            [[
import sys, time
for i in range(600):
    sys.stdout.write(f"sigkill-tick-{i}\n")
    sys.stdout.flush()
    time.sleep(0.04)
]]
          )
          local ready_path = ctx.run_dir .. "/child-ready.json"
          local child_nvim = nil
          local child_nvim_pid = nil
          local bg_pid = nil
          ctx.on_cleanup("kill child nvim and background task", function()
            if child_nvim then
              pcall(uv.kill, child_nvim.pid, 9)
              pcall(child_nvim.wait, child_nvim, 2000)
            elseif child_nvim_pid then
              kill_pid_fallback(child_nvim_pid)
            end
            kill_pid_fallback(bg_pid)
          end)

          child_nvim = spawn_sigkill_host_child(ctx, tick_script, ready_path)
          child_nvim_pid = child_nvim.pid
          helpers.wait_for(function()
            return uv.fs_stat(ready_path) ~= nil
          end, 10000, "child nvim should start background task and write ready metadata")

          local meta = vim.json.decode(helpers.read_file(ready_path))
          bg_pid = meta.pid
          local detached_log = ctx.repo .. "/" .. meta.log_path

          -- Abruptly kill the host Neovim via SIGKILL (no VimLeavePre, no lock cleanup).
          local _ = assert(uv.kill(child_nvim_pid, 9))
          local child_res = child_nvim:wait(5000)
          child_nvim = nil
          assert(not process.is_pid_alive(child_nvim_pid), "child nvim must be dead after SIGKILL")
          assert(child_res.signal == 9 or child_res.code ~= 0)
          assert(process.is_pid_alive(bg_pid), "detached task must survive abrupt host SIGKILL")

          local st_before = uv.fs_stat(detached_log)
          local size_before = st_before and st_before.size or 0
          helpers.wait_for(function()
            local st_now = uv.fs_stat(detached_log)
            return st_now ~= nil and st_now.size > size_before
          end, 3000, "detached task must continue writing logs after host SIGKILL")

          local ws = assert(workspace.open_default(ctx.repo, { silent = true }))
          helpers.assert_eq(workspace.is_read_only(ws), false)

          local restored, restore_err = background.restore_workspace(ws)
          helpers.assert_eq(restore_err, nil)
          helpers.assert_eq(#restored, 1)

          local recovered = assert(background.get(meta.task_id))
          helpers.assert_eq({ recovered.status, recovered.recovered }, { "detached_running", true })

          local out = assert(background.output(meta.task_id))
          helpers.assert_contains(out.text, "sigkill-tick-")

          local stopped, stop_err = background.stop(meta.task_id)
          helpers.assert_eq(stopped, true, "must stop recovered task: " .. tostring(stop_err))
          helpers.assert_eq(background.get(meta.task_id).status, "stopped")
          assert(not process.is_pid_alive(bg_pid), "background OS process must be stopped")
          bg_pid = nil
        end
      )
    end
  )
end

suite.test("recovered detached_running watcher enforces log cap while active", function()
  helpers.with_workspace("bg-recovered-cap", function(ctx)
    local task_id = "bg-recovered-cap"
    local cap = 256
    local seeded = seed_recovered_waiter(ctx, task_id, cap, nil)

    background.reset()
    assert(background.restore_workspace(ctx.ws))
    local recovered = assert(background.get(task_id))
    helpers.assert_eq(recovered.status, "detached_running")
    helpers.assert_eq(recovered.recovered, true)

    helpers.wait_for(function()
      local st = uv.fs_stat(seeded.abs_log)
      local cur = background.get(task_id)
      return st ~= nil and st.size <= cap and cur ~= nil and cur.log_truncated == true
    end, 3000, "recovered detached_running watcher must enforce log_cap_bytes while active")

    local st = assert(uv.fs_stat(seeded.abs_log))
    assert(st.size <= cap)
    helpers.assert_eq(background.get(task_id).status, "detached_running")
    helpers.assert_eq(background.get(task_id).log_truncated, true)
  end)
end)

suite.test(
  "recovered detached_running natural exit persists exited status and delivers background_result",
  function()
    helpers.with_workspace("bg-recovered-exit", function(ctx)
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "RecoveredParent" }))
      local task_id = "bg-recovered-natural"
      local seeded = seed_recovered_waiter(ctx, task_id, 256, th.id)

      background.reset()
      thread.enable()

      local received = {}
      local unsub = background.on_event(function(ev)
        if ev.type == "background_result" and ev.task_id == task_id then
          table.insert(received, ev)
        end
      end)
      ctx.on_cleanup("unsubscribe background events", unsub)

      local _ = assert(background.restore_workspace(ctx.ws))
      local _ = assert(vim.fn.writefile({ "go" }, seeded.gate_file) == 0)

      helpers.wait_for(
        function()
          local cur = background.get(task_id)
          return cur ~= nil and cur.status == "exited" and #received == 1 and #th.queue.system == 1
        end,
        5000,
        "recovered detached_running task must finalize to exited and emit background_result"
      )

      local final_task = assert(background.get(task_id))
      helpers.assert_eq({ final_task.status, final_task.recovered }, { "exited", true })
      assert(final_task.ended_at ~= nil)

      local ev = received[1]
      helpers.assert_eq({ ev.status, ev.log_path }, { "exited", seeded.rel_log })
      helpers.assert_contains(ev.summary, "natural-exit-tail")

      local q_item = th.queue.system[1]
      helpers.assert_eq(q_item.kind, "background_result")
      helpers.assert_eq(q_item.source, { domain = "background", task_id = task_id })
      helpers.assert_contains(q_item.text, "status=exited")
      helpers.assert_eq(q_item.evidence, { seeded.rel_log })

      local persisted = vim.json.decode(helpers.read_file(seeded.bg_json_path))
      helpers.assert_eq(
        { persisted.tasks[task_id].status, persisted.tasks[task_id].recovered },
        { "exited", true }
      )
    end)
  end
)

suite.test(
  "persistence restores completed and failed tasks with exit codes across restart",
  function()
    helpers.with_workspace("bg-persist-terminal", function(ctx)
      local ok_task = assert(background.start({
        ws_id = ctx.ws.id,
        command = { helpers.PYTHON, "-c", "print('done-ok')" },
        reason = "persist completed task",
      }))
      local fail_task = assert(background.start({
        ws_id = ctx.ws.id,
        command = { helpers.PYTHON, "-c", "import sys; print('boom'); sys.exit(3)" },
        reason = "persist failed task",
      }))

      helpers.wait_for(function()
        local a = background.get(ok_task.task_id)
        local b = background.get(fail_task.task_id)
        return a ~= nil and b ~= nil and a.status == "completed" and b.status == "failed"
      end, 5000, "initial tasks should reach terminal state")

      local persisted = vim.json.decode(helpers.read_file(ctx.repo .. "/.pide/background.json"))
      helpers.assert_eq(persisted.version, 1)
      helpers.assert_eq(persisted.tasks[ok_task.task_id].exit_code, 0)
      helpers.assert_eq(persisted.tasks[fail_task.task_id].exit_code, 3)

      pide.reset_all()
      pide.setup({})
      local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))

      local r_ok = assert(background.get(ok_task.task_id))
      helpers.assert_eq(r_ok.status, "completed")
      helpers.assert_eq(r_ok.exit_code, 0)
      helpers.assert_eq(r_ok.reason, "persist completed task")
      helpers.assert_eq(r_ok.log_path, ok_task.log_path)

      local r_fail = assert(background.get(fail_task.task_id))
      helpers.assert_eq(r_fail.status, "failed")
      helpers.assert_eq(r_fail.exit_code, 3)
      helpers.assert_eq(r_fail.reason, "persist failed task")
      helpers.assert_eq(r_fail.log_path, fail_task.log_path)
      helpers.assert_eq(#background.list(ws2.id), 2)
    end)
  end
)

suite.test("restart recovery reconciles dead offline task to exited on disk", function()
  helpers.with_workspace("bg-recover-dead", function(ctx)
    local bg_json_path = write_background_index(ctx.repo, {
      ["bg-dead"] = make_identity_task(ctx.ws.id, ctx.repo, "bg-dead", {
        reason = "died offline",
        pid = 99999999,
        pgid = 99999999,
        host = process.hostname(),
        start_token = "proc:1",
      }),
    })

    pide.reset_all()
    pide.setup({})
    assert(workspace.open_default(ctx.repo, { silent = true }))

    local r_dead = assert(background.get("bg-dead"))
    helpers.assert_eq(r_dead.status, "exited")
    helpers.assert_eq(r_dead.recovered, true)

    local reconciled = vim.json.decode(helpers.read_file(bg_json_path))
    helpers.assert_eq(reconciled.tasks["bg-dead"].status, "exited")
  end)
end)

suite.test(
  "restart recovery reconciles PID-reused task to exited without signaling live process",
  function()
    helpers.with_workspace("bg-recover-reused", function(ctx)
      local my_pid = vim.fn.getpid()
      local bg_json_path = write_background_index(ctx.repo, {
        ["bg-reused"] = make_identity_task(ctx.ws.id, ctx.repo, "bg-reused", {
          reason = "pid reused",
          pid = my_pid,
          pgid = my_pid,
          host = process.hostname(),
          start_token = "proc:0-impossible-token",
        }),
      })

      pide.reset_all()
      pide.setup({})
      assert(workspace.open_default(ctx.repo, { silent = true }))

      local r_reused = assert(background.get("bg-reused"))
      helpers.assert_eq(r_reused.status, "exited")
      helpers.assert_eq(r_reused.recovered, true)
      assert(process.is_pid_alive(my_pid), "PID-reuse reconciliation must never signal our process")

      local reconciled = vim.json.decode(helpers.read_file(bg_json_path))
      helpers.assert_eq(reconciled.tasks["bg-reused"].status, "exited")
    end)
  end
)

suite.test("process identity probe fails closed on missing or mismatched start_token", function()
  local my_pid = vim.fn.getpid()
  local live = assert(process.read_proc_identity(my_pid))
  local host = process.hostname()

  local a_no_tok, r_no_tok = process.is_process_identity_alive({
    pid = my_pid,
    pgid = live.pgid,
    host = host,
  })
  helpers.assert_eq(a_no_tok, nil)
  helpers.assert_eq(r_no_tok, "missing_start_token")

  local a_reused, r_reused = process.is_process_identity_alive({
    pid = my_pid,
    pgid = live.pgid,
    host = host,
    start_token = "proc:0-impossible",
  })
  helpers.assert_eq(a_reused, false)
  helpers.assert_eq(r_reused, "pid_reuse_mismatch")
end)

if not util.is_windows() then
  suite.test(
    "POSIX identity probe fails closed on pgid mismatch and non-detached spawn omits pgid",
    function()
      helpers.with_workspace("bg-posix-pgid", function(ctx)
        local my_pid = vim.fn.getpid()
        local live = assert(process.read_proc_identity(my_pid))
        local host = process.hostname()

        local a_missing, r_missing = process.is_process_identity_alive({
          pid = my_pid,
          host = host,
          start_token = live.start_token,
        })
        helpers.assert_eq(a_missing, nil)
        helpers.assert_eq(r_missing, "missing_pgid")

        local a_mismatch, r_mismatch = process.is_process_identity_alive({
          pid = my_pid,
          pgid = live.pgid + 1,
          host = host,
          start_token = live.start_token,
        })
        helpers.assert_eq(a_mismatch, false)
        helpers.assert_eq(r_mismatch, "pgid_mismatch")

        local non_detached = assert(process.spawn_redirected({
          argv = { helpers.PYTHON, "-c", "print('non-detached')" },
          verbatim = false,
          display = "non-detached",
        }, {
          log_path = ctx.run_dir .. "/non-detached.log",
          cwd = ctx.repo,
          detached = false,
        }))
        helpers.assert_eq(
          non_detached.pgid,
          nil,
          "non-detached spawn_redirected must never inherit parent pgid"
        )
        helpers.wait_for(function()
          return non_detached.exited
        end, 3000, "non-detached process should exit")
      end)
    end
  )
end

suite.test("stop fails closed on foreign or missing host without signaling live process", function()
  helpers.with_workspace("bg-fail-host", function(ctx)
    local my_pid = vim.fn.getpid()
    local live = assert(process.read_proc_identity(my_pid))

    write_background_index(ctx.repo, {
      ["bg-foreign"] = make_identity_task(ctx.ws.id, ctx.repo, "bg-foreign", {
        pid = my_pid,
        pgid = live.pgid,
        host = "other-host.invalid",
        start_token = live.start_token,
      }),
      ["bg-missing-host"] = make_identity_task(ctx.ws.id, ctx.repo, "bg-missing-host", {
        pid = my_pid,
        pgid = live.pgid,
        start_token = live.start_token,
        started_at = 2,
      }),
    })

    pide.reset_all()
    pide.setup({})
    assert(workspace.open_default(ctx.repo, { silent = true }))

    local foreign = assert(background.get("bg-foreign"))
    helpers.assert_eq(foreign.status, "detached_running")
    helpers.assert_eq(foreign.recovered, true)
    local ok_f, err_f = background.stop("bg-foreign")
    helpers.assert_eq(ok_f, false)
    helpers.assert_eq(err_f, "host_mismatch")

    local missing = assert(background.get("bg-missing-host"))
    helpers.assert_eq(missing.status, "detached_running")
    helpers.assert_eq(missing.recovered, true)
    local ok_m, err_m = background.stop("bg-missing-host")
    helpers.assert_eq(ok_m, false)
    helpers.assert_eq(err_m, "missing_host")

    assert(process.is_pid_alive(my_pid), "fail-closed stop must never signal our process")
  end)
end)

suite.test(
  "stop fails closed on missing start_token or POSIX pgid without signaling live process",
  function()
    helpers.with_workspace("bg-fail-token", function(ctx)
      local my_pid = vim.fn.getpid()
      local live = assert(process.read_proc_identity(my_pid))
      local host = process.hostname()

      local tasks = {
        ["bg-missing-token"] = make_identity_task(ctx.ws.id, ctx.repo, "bg-missing-token", {
          pid = my_pid,
          pgid = live.pgid,
          host = host,
        }),
      }
      if not util.is_windows() then
        tasks["bg-missing-pgid"] = make_identity_task(ctx.ws.id, ctx.repo, "bg-missing-pgid", {
          pid = my_pid,
          host = host,
          start_token = live.start_token,
          started_at = 2,
        })
      end
      write_background_index(ctx.repo, tasks)

      pide.reset_all()
      pide.setup({})
      assert(workspace.open_default(ctx.repo, { silent = true }))

      local missing_tok = assert(background.get("bg-missing-token"))
      helpers.assert_eq(missing_tok.status, "detached_running")
      helpers.assert_eq(missing_tok.recovered, true)
      local ok_tok, err_tok = background.stop("bg-missing-token")
      helpers.assert_eq(ok_tok, false)
      helpers.assert_eq(err_tok, "missing_start_token")

      if not util.is_windows() then
        local missing_pgid = assert(background.get("bg-missing-pgid"))
        helpers.assert_eq(missing_pgid.status, "detached_running")
        helpers.assert_eq(missing_pgid.recovered, true)
        local ok_pgid, err_pgid = background.stop("bg-missing-pgid")
        helpers.assert_eq(ok_pgid, false)
        helpers.assert_eq(err_pgid, "missing_pgid")
      end

      assert(process.is_pid_alive(my_pid), "fail-closed stop must never signal our process")
    end)
  end
)

suite.test(
  "read-only locked workspace rejects mutations and leaves background files untouched",
  function()
    helpers.with_workspace("bg-readonly", function(ctx)
      local ok_task = assert(background.start({
        ws_id = ctx.ws.id,
        command = { helpers.PYTHON, "-c", "print('done-ok')" },
        reason = "read-only check",
        log_cap_bytes = 64,
      }))
      helpers.wait_for(function()
        local cur = background.get(ok_task.task_id)
        return cur ~= nil and cur.status == "completed"
      end, 5000, "initial task should complete")

      local bg_json_path = ctx.repo .. "/.pide/background.json"
      local abs_log = ctx.repo .. "/" .. ok_task.log_path
      local persisted = vim.json.decode(helpers.read_file(bg_json_path))
      persisted.tasks["bg-ro-detached"] =
        make_identity_task(ctx.ws.id, ctx.repo, "bg-ro-detached", {
          pid = vim.fn.getpid(),
          pgid = vim.fn.getpid(),
          host = "other-host.invalid",
          start_token = "proc:1",
          log_cap_bytes = 64,
        })
      assert(vim.fn.writefile({ vim.json.encode(persisted) }, bg_json_path) == 0)

      local oversized_log = string.rep("z", 160) .. "\ndone-ok\n"
      local f = assert(io.open(abs_log, "wb"))
      f:write(oversized_log)
      f:close()

      pide.reset_all()
      local holder = vim.system({ helpers.PYTHON, "-c", "import time; time.sleep(30)" })
      local lock_path = ctx.repo .. "/.pide/lock"
      ctx.on_cleanup("stop lock holder", function()
        pcall(holder.kill, holder, "sigkill")
        pcall(holder.wait, holder, 1000)
        pcall(uv.fs_unlink, lock_path)
      end)
      assert(vim.fn.writefile({
        vim.json.encode({
          pid = holder.pid,
          host = process.hostname(),
          nonce = "external-holder-nonce",
        }),
      }, lock_path) == 0)
      local disk_before = helpers.read_file(bg_json_path)

      pide.setup({})
      local ro_ws = assert(workspace.open_default(ctx.repo, { silent = true }))
      helpers.assert_eq(workspace.is_read_only(ro_ws), true)

      local ro_task, ro_err = background.start({
        ws_id = ro_ws.id,
        command = { helpers.PYTHON, "-c", "print('should-not-run')" },
        reason = "must reject read-only",
      })
      helpers.assert_eq(ro_task, nil)
      helpers.assert_eq(ro_err, "read_only")

      local ro_stop, ro_stop_err = background.stop("bg-ro-detached")
      helpers.assert_eq(ro_stop, false)
      helpers.assert_eq(ro_stop_err, "read_only")

      local ro_out = assert(background.output(ok_task.task_id))
      helpers.assert_contains(ro_out.text, "done-ok")
      helpers.assert_eq(ro_out.status, "completed")
      helpers.assert_eq(helpers.read_file(bg_json_path), disk_before)
      helpers.assert_eq(helpers.read_file(abs_log), oversized_log)
    end)
  end
)

suite.test(
  "closed workspace rejects stop and does not truncate background log on output",
  function()
    helpers.with_workspace("bg-closed-ws", function(ctx)
      local ok_task = assert(background.start({
        ws_id = ctx.ws.id,
        command = { helpers.PYTHON, "-c", "print('done-ok')" },
        reason = "closed check",
        log_cap_bytes = 64,
      }))
      helpers.wait_for(function()
        local cur = background.get(ok_task.task_id)
        return cur ~= nil and cur.status == "completed"
      end, 5000, "initial task should complete")

      local abs_log = ctx.repo .. "/" .. ok_task.log_path
      local oversized_log = string.rep("z", 160) .. "\ndone-ok\n"
      local f = assert(io.open(abs_log, "wb"))
      f:write(oversized_log)
      f:close()

      local bg_json_path = ctx.repo .. "/.pide/background.json"
      local persisted = vim.json.decode(helpers.read_file(bg_json_path))
      persisted.tasks["bg-closed-detached"] =
        make_identity_task(ctx.ws.id, ctx.repo, "bg-closed-detached", {
          pid = vim.fn.getpid(),
          pgid = vim.fn.getpid(),
          host = "other-host.invalid",
          start_token = "proc:1",
          log_cap_bytes = 64,
        })
      assert(vim.fn.writefile({ vim.json.encode(persisted) }, bg_json_path) == 0)

      background.reset()
      assert(background.restore_workspace(ctx.ws))

      workspace.reset()
      local closed_stop, closed_stop_err = background.stop("bg-closed-detached")
      helpers.assert_eq(closed_stop, false)
      helpers.assert_eq(closed_stop_err, "read_only")

      local closed_out = assert(background.output(ok_task.task_id))
      helpers.assert_contains(closed_out.text, "done-ok")
      helpers.assert_eq(helpers.read_file(abs_log), oversized_log)
    end)
  end
)

suite.test(
  "completed task enqueues background_result to parent queue.system without starting LLM turn",
  function()
    helpers.with_workspace("bg-event-complete", function(ctx)
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "BgParent" }))
      local task = assert(background.start({
        ws_id = ctx.ws.id,
        parent_thread_id = th.id,
        command = { helpers.PYTHON, "-c", "print('all-checks-passed')" },
        reason = "verify build checks",
        dedupe_key = "bg-build-check-1",
      }))

      helpers.wait_for(function()
        local cur = background.get(task.task_id)
        return cur ~= nil and cur.status == "completed" and #th.queue.system == 1
      end, 5000, "background_result should enqueue into parent queue.system")

      local item = th.queue.system[1]
      helpers.assert_eq(item.kind, "background_result")
      helpers.assert_eq(item.source, { domain = "background", task_id = task.task_id })
      helpers.assert_eq(item.dedupe_key, "bg-build-check-1")
      helpers.assert_eq(item.delivered, false)
      helpers.assert_contains(item.text, "status=completed")
      helpers.assert_contains(item.text, "exit_code=0")
      helpers.assert_contains(item.text, "verify build checks")
      helpers.assert_contains(item.text, "all-checks-passed")
      helpers.assert_eq(item.evidence, { task.log_path })
      helpers.assert_eq(th.backend_session_id, nil)
      helpers.assert_eq(th.status, "idle")
      helpers.assert_eq(#th.messages, 0)
    end)
  end
)

suite.test(
  "stopped task enqueues stopped background_result to parent queue.system without LLM turn",
  function()
    helpers.with_workspace("bg-event-stop", function(ctx)
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "BgStopParent" }))
      local sleeper_task = assert(background.start({
        ws_id = ctx.ws.id,
        parent_thread_id = th.id,
        command = { helpers.PYTHON, "-c", "import time; print('watching'); time.sleep(30)" },
        reason = "watch dev server",
      }))
      ctx.on_cleanup("kill sleeper_task", function()
        kill_pid_fallback(sleeper_task.pid)
      end)

      local stopped = background.stop(sleeper_task.task_id)
      helpers.assert_eq(stopped, true)
      helpers.assert_eq(#th.queue.system, 1)

      local item = th.queue.system[1]
      helpers.assert_eq(item.kind, "background_result")
      helpers.assert_eq(item.source, { domain = "background", task_id = sleeper_task.task_id })
      helpers.assert_contains(item.text, "status=stopped")
      helpers.assert_contains(item.text, "watch dev server")
      helpers.assert_eq(item.evidence, { sleeper_task.log_path })
      helpers.assert_eq(th.backend_session_id, nil)
      helpers.assert_eq(th.status, "idle")
    end)
  end
)

suite.test("Background Shelf renders task metadata and live-refreshes on completion", function()
  helpers.with_workspace("bg-shelf-render", function(ctx)
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
    local origin_win = vim.api.nvim_get_current_win()
    local tab = vim.api.nvim_get_current_tabpage()

    local shelf = assert(ui.open_background_shelf())
    helpers.assert_eq(shelf.page, "background")
    helpers.assert_eq(vim.api.nvim_buf_get_name(shelf.buf), "pide://background/" .. tostring(tab))
    helpers.assert_contains(vim.wo[shelf.win].winbar, "[Background]")
    helpers.assert_contains(helpers.buf_text(shelf.buf), "(no background tasks)")

    local failing_script = write_py_script(
      ctx.run_dir,
      "fail_render.py",
      [[
import sys
sys.stdout.write("render-ok\n")
sys.stdout.flush()
sys.exit(3)
]]
    )
    local task = assert(background.start({
      ws_id = ctx.ws.id,
      command = { helpers.PYTHON, "-u", failing_script },
      reason = "check shelf failure output",
    }))

    helpers.wait_for(function()
      local text = helpers.buf_text(shelf.buf)
      return text:find("[failed]", 1, true) ~= nil and text:find("exit=3", 1, true) ~= nil
    end, 5000, "Background Shelf must live-refresh on task completion")

    local text = helpers.buf_text(shelf.buf)
    helpers.assert_contains(text, task.task_id)
    helpers.assert_contains(text, "check shelf failure output")
    helpers.assert_contains(text, task.log_path)

    vim.api.nvim_set_current_win(shelf.win)
    vim.api.nvim_feedkeys("q", "x", false)
    helpers.assert_eq(ui.current_queue_shelf(), nil)
    helpers.assert_eq(vim.api.nvim_get_current_win(), origin_win)
  end)
end)

suite.test("Background Shelf <CR> opens bounded log preview float", function()
  helpers.with_workspace("bg-shelf-preview", function(ctx)
    local ui = require("pide.ui")

    local failing_script = write_py_script(
      ctx.run_dir,
      "fail_preview.py",
      [[
import sys
sys.stdout.write("shelf-log-line-1\n")
sys.stderr.write("shelf-err-line-2\n")
sys.stdout.flush()
sys.stderr.flush()
sys.exit(3)
]]
    )
    local task = assert(background.start({
      ws_id = ctx.ws.id,
      command = { helpers.PYTHON, "-u", failing_script },
      reason = "preview bounded log output",
    }))

    helpers.wait_for(function()
      local cur = background.get(task.task_id)
      return cur ~= nil and cur.status == "failed"
    end, 5000, "preview task should fail")

    local shelf = assert(ui.open_background_shelf())
    vim.api.nvim_set_current_win(shelf.win)
    local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
    vim.api.nvim_feedkeys(cr, "x", false)

    local active_floats = ui.floats.active_floats()
    helpers.assert_eq(#active_floats, 1, "expected background log preview float on <CR>")
    local preview_text = helpers.buf_text(active_floats[1].buf)
    helpers.assert_contains(preview_text, task.task_id)
    helpers.assert_contains(preview_text, "Status:    failed")
    helpers.assert_contains(preview_text, "Exit code: 3")
    helpers.assert_contains(preview_text, "preview bounded log output")
    helpers.assert_contains(preview_text, task.log_path)
    helpers.assert_contains(preview_text, "shelf-log-line-1")
    helpers.assert_contains(preview_text, "shelf-err-line-2")

    vim.api.nvim_feedkeys("q", "x", false)
    helpers.assert_eq(#ui.floats.active_floats(), 0)
    helpers.assert_eq(vim.api.nvim_get_current_win(), shelf.win)
  end)
end)

suite.test("Background Shelf X stops a running task and notifies when not running", function()
  helpers.with_workspace("bg-shelf-stop", function(ctx)
    local ui = require("pide.ui")

    local notices = {}
    vim.notify = function(msg)
      table.insert(notices, tostring(msg))
    end

    local shelf = assert(ui.open_background_shelf())
    local sleeper_script = write_py_script(
      ctx.run_dir,
      "shelf_sleep.py",
      [[
import sys, time
sys.stdout.write("sleeper-ready\n")
sys.stdout.flush()
time.sleep(30)
]]
    )
    local task = assert(background.start({
      ws_id = ctx.ws.id,
      command = { helpers.PYTHON, "-u", sleeper_script },
      reason = "long running watcher",
    }))
    ctx.on_cleanup("kill shelf sleeper", function()
      kill_pid_fallback(task.pid)
    end)

    helpers.wait_for(function()
      local text = helpers.buf_text(shelf.buf)
      return text:find(task.task_id, 1, true) ~= nil and text:find("[running]", 1, true) ~= nil
    end, 5000, "Background Shelf must live-refresh when new task starts")

    vim.api.nvim_set_current_win(shelf.win)
    vim.api.nvim_feedkeys("X", "x", false)
    helpers.assert_eq(background.get(task.task_id).status, "stopped")
    assert(not process.is_pid_alive(task.pid))
    helpers.assert_contains(helpers.buf_text(shelf.buf), "[stopped]")

    vim.api.nvim_feedkeys("X", "x", false)
    helpers.assert_contains(notices[#notices], "not running")
  end)
end)

suite.test("corrupt background.json blocks writes before spawning and is preserved", function()
  helpers.with_workspace("bg-corrupt-index", function(ctx)
    pide.reset_all()
    vim.fn.mkdir(ctx.repo .. "/.pide", "p")
    vim.fn.writefile({ "{corrupt-bg" }, ctx.repo .. "/.pide/background.json")
    local corrupt_raw = helpers.read_file(ctx.repo .. "/.pide/background.json")

    pide.setup({})
    local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
    local _, rest_err = background.restore_workspace(ws2)
    helpers.assert_eq(type(rest_err), "string")

    local blocked, block_err = background.start({
      ws_id = ws2.id,
      task_id = "bg-blocked-before-spawn",
      command = { helpers.PYTHON, "-c", "print('blocked')" },
      reason = "corrupt index guard",
    })
    helpers.assert_eq(blocked, nil)
    helpers.assert_eq(type(block_err), "string")
    helpers.assert_eq(
      vim.fn.filereadable(ctx.repo .. "/.pide/background/bg-blocked-before-spawn.log"),
      0
    )
    helpers.assert_eq(helpers.read_file(ctx.repo .. "/.pide/background.json"), corrupt_raw)

    pide.reset_all()
    helpers.assert_eq(helpers.read_file(ctx.repo .. "/.pide/background.json"), corrupt_raw)
  end)
end)

suite.run()
