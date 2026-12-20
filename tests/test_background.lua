local background = require("pide.background")
local config = require("pide.config")
local helpers = require("tests.helpers")
local pide = require("pide")
local process = require("pide.process")
local thread = require("pide.thread")
local util = require("pide.util")
local workspace = require("pide.workspace")

local uv = vim.uv

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

local function write_py_script(dir, name, body)
  local path = dir .. "/" .. name
  assert(
    vim.fn.writefile(vim.split(body, "\n", { plain = true }), path) == 0,
    "failed to write python script: " .. path
  )
  return path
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

test("start, list, get, output expose metadata and stop targets only the specified task", function()
  helpers.with_workspace("bg-basic", function(ctx)
    local cfg = background.setup()
    assert(cfg.log_cap_bytes == config.get().background.log_cap_bytes)

    local _, missing_reason_err = background.start({
      ws_id = ctx.ws.id,
      command = { helpers.PYTHON, "-c", "print('x')" },
    })
    assert(missing_reason_err == "reason is required")

    local _, bad_cmd_err = background.start({
      ws_id = ctx.ws.id,
      command = {},
      reason = "invalid",
    })
    assert(type(bad_cmd_err) == "string")

    local emit_script = write_py_script(
      ctx.run_dir,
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

    local done_task = assert(background.start({
      ws_id = ctx.ws.id,
      command = { helpers.PYTHON, "-u", emit_script },
      reason = "capture stdout and stderr",
    }))
    assert(done_task.reason == "capture stdout and stderr")
    assert(done_task.log_path == ".pide/background/" .. done_task.task_id .. ".log")

    helpers.wait_for(function()
      local cur = background.get(done_task.task_id)
      return cur ~= nil and cur.status == "completed"
    end, 5000, "emit task should complete")

    local got = assert(background.get(done_task.task_id))
    assert(got.reason == "capture stdout and stderr")
    assert(got.status == "completed" and got.exit_code == 0)
    assert(got.log_path == done_task.log_path)

    local listed = background.list(ctx.ws.id)
    assert(#listed == 1 and listed[1].task_id == done_task.task_id)
    assert(listed[1].reason == "capture stdout and stderr")
    assert(listed[1].status == "completed" and listed[1].exit_code == 0)
    assert(listed[1].log_path == done_task.log_path)

    local out = assert(background.output(done_task.task_id))
    assert(out.reason == "capture stdout and stderr")
    assert(out.status == "completed" and out.exit_code == 0)
    assert(out.log_path == done_task.log_path)
    assert(out.text:find("out-line-1", 1, true))
    assert(out.text:find("err-line-2", 1, true))
    assert(out.text:find("out-line-3", 1, true))

    local tail_out = assert(background.output(done_task.task_id, { tail_lines = 2 }))
    assert(not tail_out.text:find("out-line-1", 1, true))
    assert(tail_out.text:find("err-line-2", 1, true))
    assert(tail_out.text:find("out-line-3", 1, true))

    local slice_out = assert(background.output(done_task.task_id, { offset = 0, max_bytes = 10 }))
    assert(#slice_out.text == 10 and slice_out.next_offset == 10 and slice_out.truncated == true)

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
    assert(str_out.text:find("shell-string-ok", 1, true))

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

    assert(#background.active_tasks(ctx.ws.id) == 2)

    local stopped_a, stop_a_err = background.stop(task_a.task_id)
    assert(stopped_a == true, "stop task_a failed: " .. tostring(stop_a_err))
    assert(background.get(task_a.task_id).status == "stopped")
    assert(not process.is_pid_alive(task_a.pid), "task_a process must be terminated")

    local still_b = assert(background.get(task_b.task_id))
    assert(still_b.status == "running", "stopping task_a must not affect task_b")
    assert(process.is_pid_alive(task_b.pid), "task_b OS process must remain alive")
    assert(#background.active_tasks(ctx.ws.id) == 1)

    local stopped_b, stop_b_err = background.stop(task_b.task_id)
    assert(stopped_b == true, "stop task_b failed: " .. tostring(stop_b_err))
    assert(background.get(task_b.task_id).status == "stopped")
    assert(#background.active_tasks(ctx.ws.id) == 0)

    local repeat_stop, repeat_err = background.stop(task_b.task_id)
    assert(repeat_stop == false and repeat_err == "task_not_running")
  end)
end)

test("bounded log cap enforces on-disk size and retains tail output", function()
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
    assert(cap_out.truncated == true, "truncated flag must be true when log exceeded cap")
    assert(#cap_out.text <= cap)
    assert(
      cap_out.text:find("final-marker", 1, true),
      "bounded tail must retain the most recent output"
    )
  end)
end)

test(
  "host Neovim exit follows platform policy (POSIX survival / Windows Job Object termination)",
  function()
    helpers.with_workspace({ prefix = "bg-host-exit", open_default = false }, function(ctx)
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
      ctx.on_cleanup("kill host-exit background process", function()
        kill_pid_fallback(child_pid)
      end)

      helpers.run_child_nvim(string.format(
        [[
        local pide = require("pide")
        local background = require("pide.background")
        local workspace = require("pide.workspace")
        pide.setup({})
        local ws = assert(workspace.open_default(%q, { silent = true }))
        local task = assert(background.start({
          ws_id = ws.id,
          command = { %q, "-u", %q },
          reason = "verify host exit policy",
        }))
        local util = require("pide.util")
        local notice = background.format_leave_notice()
        assert(type(notice) == "string" and notice:find(task.task_id, 1, true))
        assert(notice:find("command=" .. table.concat(task.command, " "), 1, true))
        assert(notice:find("status=running", 1, true))
        assert(notice:find("workspace=" .. ws.id, 1, true))
        assert(notice:find("log=" .. task.log_path, 1, true))
        if util.is_windows() then
          assert(notice:find("Job Object", 1, true) and notice:find("exited", 1, true))
        else
          assert(notice:find("detached_running", 1, true))
        end
        vim.fn.writefile({
          vim.json.encode({
            task_id = task.task_id,
            pid = task.pid,
            log_path = task.log_path,
          }),
        }, %q)
        ]],
        ctx.repo,
        helpers.PYTHON,
        tick_script,
        meta_path
      ))

      local meta = vim.json.decode(helpers.read_file(meta_path))
      child_pid = meta.pid
      local detached_log = ctx.repo .. "/" .. meta.log_path

      if util.is_windows() then
        helpers.wait_for(function()
          return not process.is_pid_alive(child_pid)
        end, 5000, "Windows non-detached background process must terminate with host Job Object")
        child_pid = nil

        pide.setup({})
        local restored_ws = assert(workspace.open_default(ctx.repo, { silent = true }))
        local reconciled = assert(background.get(meta.task_id))
        assert(
          reconciled.status == "exited" and reconciled.recovered == true,
          "Windows restart must reconcile terminated task to exited"
        )
        assert(#background.active_tasks(restored_ws.id) == 0)

        local persisted = vim.json.decode(helpers.read_file(ctx.repo .. "/.pide/background.json"))
        assert(persisted.tasks[meta.task_id].status == "exited")

        local out = assert(background.output(meta.task_id))
        assert(out.status == "exited" and out.reason == "verify host exit policy")
        assert(out.log_path == meta.log_path)
      else
        assert(
          process.is_pid_alive(child_pid),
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
        assert(
          recovered.status == "detached_running",
          "alive detached task must restore as detached_running"
        )
        assert(recovered.recovered == true)
        assert(recovered.reason == "verify host exit policy")
        assert(recovered.log_path == meta.log_path)
        assert(#background.active_tasks(restored_ws.id) == 1)

        local live_out = assert(background.output(meta.task_id))
        assert(live_out.status == "detached_running")
        assert(live_out.reason == "verify host exit policy")
        assert(live_out.log_path == meta.log_path)
        assert(live_out.text:find("detached-tick-", 1, true))

        local stopped, stop_err = background.stop(meta.task_id)
        assert(stopped == true, "must stop recovered detached_running task: " .. tostring(stop_err))
        assert(background.get(meta.task_id).status == "stopped")
        assert(not process.is_pid_alive(child_pid), "detached OS process must be stopped")
        child_pid = nil
      end
    end)
  end
)

if not util.is_windows() then
  test(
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

          child_nvim = vim.system({
            vim.v.progpath,
            "--headless",
            "-u",
            helpers.REPO_ROOT .. "/tests/minimal_init.lua",
            "-l",
            child_script,
          }, { cwd = helpers.REPO_ROOT, text = true })
          child_nvim_pid = child_nvim.pid
          assert(process.is_positive_int(child_nvim_pid), "child nvim must have a valid pid")

          helpers.wait_for(function()
            return uv.fs_stat(ready_path) ~= nil
          end, 10000, "child nvim should start background task and write ready metadata")

          local meta = vim.json.decode(helpers.read_file(ready_path))
          bg_pid = meta.pid
          local detached_log = ctx.repo .. "/" .. meta.log_path
          assert(process.is_pid_alive(bg_pid), "background task must be alive before host SIGKILL")

          -- Abruptly kill the host Neovim via SIGKILL (no VimLeavePre, no lock cleanup).
          assert(uv.kill(child_nvim_pid, 9))
          local child_res = child_nvim:wait(5000)
          child_nvim = nil
          assert(not process.is_pid_alive(child_nvim_pid), "child nvim must be dead after SIGKILL")
          assert(
            child_res.signal == 9 or child_res.code ~= 0,
            "child nvim must terminate via SIGKILL"
          )

          assert(
            process.is_pid_alive(bg_pid),
            "detached background task must survive abrupt host SIGKILL"
          )
          local st_before = uv.fs_stat(detached_log)
          local size_before = st_before and st_before.size or 0
          helpers.wait_for(function()
            local st_now = uv.fs_stat(detached_log)
            return st_now ~= nil and st_now.size > size_before
          end, 3000, "detached background task must continue writing logs after host SIGKILL")

          local ws = assert(workspace.open_default(ctx.repo, { silent = true }))
          assert(
            not workspace.is_read_only(ws),
            "workspace must reclaim stale lock after host SIGKILL"
          )
          local restored, restore_err = background.restore_workspace(ws)
          assert(
            restored ~= nil and restore_err == nil,
            "restore_workspace failed: " .. tostring(restore_err)
          )
          assert(#restored == 1 and restored[1].task_id == meta.task_id)

          local recovered = assert(background.get(meta.task_id))
          assert(
            recovered.status == "detached_running",
            "task surviving host SIGKILL must restore as detached_running"
          )
          assert(recovered.recovered == true)
          assert(recovered.reason == "survive abrupt host SIGKILL")
          assert(recovered.log_path == meta.log_path)

          local out = assert(background.output(meta.task_id))
          assert(out.status == "detached_running")
          assert(out.text:find("sigkill-tick-", 1, true))

          local stopped, stop_err = background.stop(meta.task_id)
          assert(stopped == true, "must stop recovered task cleanly: " .. tostring(stop_err))
          assert(background.get(meta.task_id).status == "stopped")
          assert(not process.is_pid_alive(bg_pid), "background OS process must be stopped")
          bg_pid = nil
        end
      )
    end
  )
end

test(
  "recovered detached_running task enforces log cap and emits background_result on natural exit",
  function()
    helpers.with_workspace("bg-recovered-exit", function(ctx)
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "RecoveredParent" }))
      local gate_file = ctx.run_dir .. "/release.flag"
      local waiter_script = write_py_script(
        ctx.run_dir,
        "recovered_waiter.py",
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

      local task_id = "bg-recovered-natural"
      local rel_log = ".pide/background/" .. task_id .. ".log"
      local abs_log = ctx.repo .. "/" .. rel_log
      local cap = 256

      local handle, spawn_err = process.spawn_redirected({
        argv = { helpers.PYTHON, "-u", waiter_script, gate_file },
        verbatim = false,
        display = waiter_script,
      }, {
        log_path = abs_log,
        cwd = ctx.repo,
        detached = not util.is_windows(),
      })
      assert(handle, "failed to spawn simulated detached task: " .. tostring(spawn_err))
      ctx.on_cleanup("kill simulated detached task", function()
        kill_pid_fallback(handle.pid)
      end)

      helpers.wait_for(function()
        local st = uv.fs_stat(abs_log)
        return st ~= nil and st.size > cap
      end, 3000, "simulated detached process should produce oversized initial log")

      local bg_json_path = ctx.repo .. "/.pide/background.json"
      assert(vim.fn.writefile({
        vim.json.encode({
          version = 1,
          tasks = {
            [task_id] = {
              task_id = task_id,
              ws_id = ctx.ws.id,
              workspace_root = ctx.repo,
              thread_id = th.id,
              parent_thread_id = th.id,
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
          },
        }),
      }, bg_json_path) == 0)

      background.reset()
      thread.enable()

      local received = {}
      local unsub = background.on_event(function(ev)
        if ev.type == "background_result" and ev.task_id == task_id then
          table.insert(received, ev)
        end
      end)
      ctx.on_cleanup("unsubscribe background events", unsub)

      assert(background.restore_workspace(ctx.ws))
      local recovered = assert(background.get(task_id))
      assert(recovered.status == "detached_running" and recovered.recovered == true)

      -- Ongoing watcher timer must enforce log_cap_bytes while still running.
      helpers.wait_for(function()
        local st = uv.fs_stat(abs_log)
        local cur = background.get(task_id)
        return st ~= nil and st.size <= cap and cur ~= nil and cur.log_truncated == true
      end, 3000, "recovered detached_running watcher must enforce log_cap_bytes while active")
      assert(background.get(task_id).status == "detached_running")

      -- Let the recovered process exit naturally and verify terminal transition + event delivery.
      assert(vim.fn.writefile({ "go" }, gate_file) == 0)

      helpers.wait_for(
        function()
          local cur = background.get(task_id)
          return cur ~= nil and cur.status == "exited" and #received == 1 and #th.queue.system == 1
        end,
        5000,
        "recovered detached_running task must finalize to exited and emit background_result"
      )

      local final_task = assert(background.get(task_id))
      assert(final_task.status == "exited" and final_task.recovered == true)
      assert(final_task.ended_at ~= nil)

      local ev = received[1]
      assert(ev.status == "exited" and ev.log_path == rel_log)
      assert(ev.summary:find("natural-exit-tail", 1, true))

      local q_item = th.queue.system[1]
      assert(q_item.kind == "background_result")
      assert(q_item.source.domain == "background" and q_item.source.task_id == task_id)
      assert(q_item.text:find("status=exited", 1, true))
      assert(vim.deep_equal(q_item.evidence, { rel_log }))

      local persisted = vim.json.decode(helpers.read_file(bg_json_path))
      assert(persisted.tasks[task_id].status == "exited")
      assert(persisted.tasks[task_id].recovered == true)
    end)
  end
)

test(
  "persistence and restart recovery reconcile completed, failed, dead, and PID-reused tasks",
  function()
    helpers.with_workspace("bg-recovery", function(ctx)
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
        return a and b and a.status == "completed" and b.status == "failed"
      end, 5000, "initial tasks should reach terminal state")

      local bg_json_path = ctx.repo .. "/.pide/background.json"
      local persisted = vim.json.decode(helpers.read_file(bg_json_path))
      assert(persisted.version == 1 and type(persisted.tasks) == "table")
      assert(persisted.tasks[ok_task.task_id].exit_code == 0)
      assert(persisted.tasks[fail_task.task_id].exit_code == 3)

      local my_pid = vim.fn.getpid()
      persisted.tasks["bg-dead"] = {
        task_id = "bg-dead",
        ws_id = ctx.ws.id,
        workspace_root = ctx.repo,
        command = { "echo", "dead" },
        cwd = ctx.repo,
        reason = "died offline",
        status = "running",
        pid = 99999999,
        pgid = 99999999,
        host = process.hostname(),
        start_token = "proc:1",
        log_path = ".pide/background/bg-dead.log",
        log_cap_bytes = 1048576,
        started_at = 1,
      }
      persisted.tasks["bg-reused"] = {
        task_id = "bg-reused",
        ws_id = ctx.ws.id,
        workspace_root = ctx.repo,
        command = { "echo", "reused" },
        cwd = ctx.repo,
        reason = "pid reused",
        status = "running",
        pid = my_pid,
        pgid = my_pid,
        host = process.hostname(),
        start_token = "proc:0-impossible-token",
        log_path = ".pide/background/bg-reused.log",
        log_cap_bytes = 1048576,
        started_at = 2,
      }
      assert(vim.fn.writefile({ vim.json.encode(persisted) }, bg_json_path) == 0)

      pide.reset_all()
      pide.setup({})
      local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))

      local r_ok = assert(background.get(ok_task.task_id))
      assert(r_ok.status == "completed" and r_ok.exit_code == 0)
      assert(r_ok.reason == "persist completed task" and r_ok.log_path == ok_task.log_path)

      local r_fail = assert(background.get(fail_task.task_id))
      assert(r_fail.status == "failed" and r_fail.exit_code == 3)
      assert(r_fail.reason == "persist failed task" and r_fail.log_path == fail_task.log_path)

      local r_dead = assert(background.get("bg-dead"))
      assert(r_dead.status == "exited" and r_dead.recovered == true)

      local r_reused = assert(background.get("bg-reused"))
      assert(r_reused.status == "exited" and r_reused.recovered == true)
      assert(process.is_pid_alive(my_pid), "PID-reuse reconciliation must never signal our process")

      local reconciled_disk = vim.json.decode(helpers.read_file(bg_json_path))
      assert(reconciled_disk.tasks["bg-dead"].status == "exited")
      assert(reconciled_disk.tasks["bg-reused"].status == "exited")
      assert(#background.list(ws2.id) == 4)
    end)
  end
)

test("fail-closed identity checks reject stop on host, start_token, and pgid failures", function()
  helpers.with_workspace("bg-fail-closed", function(ctx)
    local my_pid = vim.fn.getpid()
    local live = assert(process.read_proc_identity(my_pid))
    local host = process.hostname()

    local a_missing_host, r_missing_host = process.is_process_identity_alive({
      pid = my_pid,
      pgid = live.pgid,
      start_token = live.start_token,
    })
    assert(a_missing_host == nil and r_missing_host == "missing_host")

    local a_host_mismatch, r_host_mismatch = process.is_process_identity_alive({
      pid = my_pid,
      pgid = live.pgid,
      host = "other-host.invalid",
      start_token = live.start_token,
    })
    assert(a_host_mismatch == nil and r_host_mismatch == "host_mismatch")

    local a_missing_tok, r_missing_tok = process.is_process_identity_alive({
      pid = my_pid,
      pgid = live.pgid,
      host = host,
    })
    assert(a_missing_tok == nil and r_missing_tok == "missing_start_token")

    local a_reused, r_reused = process.is_process_identity_alive({
      pid = my_pid,
      pgid = live.pgid,
      host = host,
      start_token = "proc:0-impossible",
    })
    assert(a_reused == false and r_reused == "pid_reuse_mismatch")

    if not util.is_windows() then
      local a_missing_pgid, r_missing_pgid = process.is_process_identity_alive({
        pid = my_pid,
        host = host,
        start_token = live.start_token,
      })
      assert(a_missing_pgid == nil and r_missing_pgid == "missing_pgid")

      local a_pgid_mismatch, r_pgid_mismatch = process.is_process_identity_alive({
        pid = my_pid,
        pgid = live.pgid + 1,
        host = host,
        start_token = live.start_token,
      })
      assert(a_pgid_mismatch == false and r_pgid_mismatch == "pgid_mismatch")

      local non_detached = assert(process.spawn_redirected({
        argv = { helpers.PYTHON, "-c", "print('non-detached')" },
        verbatim = false,
        display = "non-detached",
      }, {
        log_path = ctx.run_dir .. "/non-detached.log",
        cwd = ctx.repo,
        detached = false,
      }))
      assert(
        non_detached.pgid == nil,
        "non-detached spawn_redirected must never inherit parent pgid"
      )
      helpers.wait_for(function()
        return non_detached.exited
      end, 3000, "non-detached process should exit")
    end

    local tasks = {
      ["bg-foreign"] = {
        task_id = "bg-foreign",
        ws_id = ctx.ws.id,
        workspace_root = ctx.repo,
        command = { "echo", "foreign" },
        cwd = ctx.repo,
        reason = "foreign host task",
        status = "running",
        pid = my_pid,
        pgid = live.pgid,
        host = "other-host.invalid",
        start_token = live.start_token,
        log_path = ".pide/background/bg-foreign.log",
        log_cap_bytes = 1048576,
        started_at = 1,
      },
      ["bg-missing-host"] = {
        task_id = "bg-missing-host",
        ws_id = ctx.ws.id,
        workspace_root = ctx.repo,
        command = { "echo", "missing-host" },
        cwd = ctx.repo,
        reason = "missing host task",
        status = "running",
        pid = my_pid,
        pgid = live.pgid,
        start_token = live.start_token,
        log_path = ".pide/background/bg-missing-host.log",
        log_cap_bytes = 1048576,
        started_at = 2,
      },
      ["bg-missing-token"] = {
        task_id = "bg-missing-token",
        ws_id = ctx.ws.id,
        workspace_root = ctx.repo,
        command = { "echo", "missing-token" },
        cwd = ctx.repo,
        reason = "missing token task",
        status = "running",
        pid = my_pid,
        pgid = live.pgid,
        host = host,
        log_path = ".pide/background/bg-missing-token.log",
        log_cap_bytes = 1048576,
        started_at = 3,
      },
    }
    if not util.is_windows() then
      tasks["bg-missing-pgid"] = {
        task_id = "bg-missing-pgid",
        ws_id = ctx.ws.id,
        workspace_root = ctx.repo,
        command = { "echo", "missing-pgid" },
        cwd = ctx.repo,
        reason = "missing pgid task",
        status = "running",
        pid = my_pid,
        host = host,
        start_token = live.start_token,
        log_path = ".pide/background/bg-missing-pgid.log",
        log_cap_bytes = 1048576,
        started_at = 4,
      }
    end

    local bg_json_path = ctx.repo .. "/.pide/background.json"
    assert(vim.fn.writefile({ vim.json.encode({ version = 1, tasks = tasks }) }, bg_json_path) == 0)

    pide.reset_all()
    pide.setup({})
    assert(workspace.open_default(ctx.repo, { silent = true }))

    local cases = {
      { id = "bg-foreign", err = "host_mismatch" },
      { id = "bg-missing-host", err = "missing_host" },
      { id = "bg-missing-token", err = "missing_start_token" },
    }
    if not util.is_windows() then
      table.insert(cases, { id = "bg-missing-pgid", err = "missing_pgid" })
    end

    for _, c in ipairs(cases) do
      local restored = assert(background.get(c.id))
      assert(restored.status == "detached_running" and restored.recovered == true)
      local stopped, stop_err = background.stop(c.id)
      assert(
        stopped == false and stop_err == c.err,
        string.format("expected %s for %s, got %s", c.err, c.id, tostring(stop_err))
      )
      assert(process.is_pid_alive(my_pid), "fail-closed stop must never signal our process")
    end
  end)
end)

test("read-only and closed workspaces reject mutations and never write .pide/background", function()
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
    persisted.tasks["bg-ro-detached"] = {
      task_id = "bg-ro-detached",
      ws_id = ctx.ws.id,
      workspace_root = ctx.repo,
      command = { "echo", "ro" },
      cwd = ctx.repo,
      reason = "ro detached",
      status = "running",
      pid = vim.fn.getpid(),
      pgid = vim.fn.getpid(),
      host = "other-host.invalid",
      start_token = "proc:1",
      log_path = ".pide/background/bg-ro-detached.log",
      log_cap_bytes = 64,
      started_at = 1,
    }
    assert(vim.fn.writefile({ vim.json.encode(persisted) }, bg_json_path) == 0)

    local oversized_log = string.rep("z", 160) .. "\ndone-ok\n"
    local f = assert(io.open(abs_log, "wb"))
    f:write(oversized_log)
    f:close()

    pide.reset_all()
    local holder = vim.system({ helpers.PYTHON, "-c", "import time; time.sleep(30)" })
    ctx.on_cleanup("stop lock holder", function()
      pcall(holder.kill, holder, "sigkill")
      pcall(holder.wait, holder, 1000)
    end)
    local lock_path = ctx.repo .. "/.pide/lock"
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
    assert(workspace.is_read_only(ro_ws) == true, "workspace must open read-only under live lock")

    local ro_task, ro_err = background.start({
      ws_id = ro_ws.id,
      command = { helpers.PYTHON, "-c", "print('should-not-run')" },
      reason = "must reject read-only",
    })
    assert(ro_task == nil and ro_err == "read_only")

    local ro_stop, ro_stop_err = background.stop("bg-ro-detached")
    assert(ro_stop == false and ro_stop_err == "read_only")

    local ro_out = assert(background.output(ok_task.task_id))
    assert(ro_out.text:find("done-ok", 1, true))
    assert(ro_out.status == "completed" and ro_out.exit_code == 0)
    assert(
      helpers.read_file(bg_json_path) == disk_before,
      "read-only workspace must not write .pide/background.json"
    )
    assert(
      helpers.read_file(abs_log) == oversized_log,
      "read-only workspace must not truncate .pide/background/<id>.log"
    )

    -- Unmounting/closing the workspace must fail closed just like read-only.
    workspace.reset()
    local closed_stop, closed_stop_err = background.stop("bg-ro-detached")
    assert(closed_stop == false and closed_stop_err == "read_only")
    local closed_out = assert(background.output(ok_task.task_id))
    assert(closed_out.text:find("done-ok", 1, true))
    assert(
      helpers.read_file(abs_log) == oversized_log,
      "closed/unmounted workspace must not truncate .pide/background/<id>.log"
    )

    pcall(holder.kill, holder, "sigkill")
    pcall(holder.wait, holder, 1000)
    pcall(uv.fs_unlink, lock_path)
  end)
end)

test("background_result event enqueues summary, exit_code, and log_path to queue.system", function()
  helpers.with_workspace("bg-event-delivery", function(ctx)
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "BgParent" }))
    assert(th.backend_session_id == nil and th.status == "idle" and #th.queue.system == 0)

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
    assert(item.kind == "background_result")
    assert(item.source.domain == "background" and item.source.task_id == task.task_id)
    assert(item.dedupe_key == "bg-build-check-1")
    assert(item.delivered == false)
    assert(item.text:find("status=completed", 1, true))
    assert(item.text:find("exit_code=0", 1, true))
    assert(item.text:find("verify build checks", 1, true))
    assert(item.text:find("all-checks-passed", 1, true))
    assert(vim.deep_equal(item.evidence, { task.log_path }))

    -- Result delivery must not trigger any LLM turn or spawn a Pi session.
    assert(th.backend_session_id == nil)
    assert(th.status == "idle")
    assert(#th.messages == 0)

    local sleeper_task = assert(background.start({
      ws_id = ctx.ws.id,
      parent_thread_id = th.id,
      command = { helpers.PYTHON, "-c", "import time; print('watching'); time.sleep(30)" },
      reason = "watch dev server",
    }))
    ctx.on_cleanup("kill sleeper_task", function()
      kill_pid_fallback(sleeper_task.pid)
    end)

    assert(background.stop(sleeper_task.task_id))
    assert(#th.queue.system == 2)
    local stopped_item = th.queue.system[2]
    assert(stopped_item.kind == "background_result")
    assert(stopped_item.source.task_id == sleeper_task.task_id)
    assert(stopped_item.text:find("status=stopped", 1, true))
    assert(stopped_item.text:find("watch dev server", 1, true))
    assert(vim.deep_equal(stopped_item.evidence, { sleeper_task.log_path }))
    assert(th.backend_session_id == nil and th.status == "idle")
  end)
end)

test("Background Shelf renders task metadata and live-refreshes on completion", function()
  helpers.with_workspace("bg-shelf-render", function(ctx)
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
    local origin_win = vim.api.nvim_get_current_win()
    local tab = vim.api.nvim_get_current_tabpage()

    local shelf = assert(ui.open_background_shelf())
    assert(shelf.page == "background")
    assert(vim.api.nvim_buf_get_name(shelf.buf) == "pide://background/" .. tostring(tab))
    assert(vim.wo[shelf.win].winbar:find("[Background]", 1, true))
    assert(helpers.buf_text(shelf.buf):find("(no background tasks)", 1, true))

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
    assert(text:find(task.task_id, 1, true))
    assert(text:find("check shelf failure output", 1, true))
    assert(text:find(task.log_path, 1, true))

    vim.api.nvim_set_current_win(shelf.win)
    vim.api.nvim_feedkeys("q", "x", false)
    assert(ui.current_queue_shelf() == nil)
    assert(vim.api.nvim_get_current_win() == origin_win)
  end)
end)

test("Background Shelf <CR> opens bounded log preview float", function()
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
    assert(#active_floats == 1, "expected background log preview float on <CR>")
    local preview_text = helpers.buf_text(active_floats[1].buf)
    assert(preview_text:find(task.task_id, 1, true))
    assert(preview_text:find("Status:    failed", 1, true))
    assert(preview_text:find("Exit code: 3", 1, true))
    assert(preview_text:find("preview bounded log output", 1, true))
    assert(preview_text:find(task.log_path, 1, true))
    assert(preview_text:find("shelf-log-line-1", 1, true))
    assert(preview_text:find("shelf-err-line-2", 1, true))

    vim.api.nvim_feedkeys("q", "x", false)
    assert(#ui.floats.active_floats() == 0)
    assert(vim.api.nvim_get_current_win() == shelf.win)
  end)
end)

test("Background Shelf X stops a running task and notifies when not running", function()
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
    assert(background.get(task.task_id).status == "stopped")
    assert(not process.is_pid_alive(task.pid))
    assert(helpers.buf_text(shelf.buf):find("[stopped]", 1, true))

    vim.api.nvim_feedkeys("X", "x", false)
    assert(notices[#notices]:find("not running", 1, true))
  end)
end)

test("background.start rejects unknown ws_id without spawning", function()
  helpers.with_workspace("bg-unknown-ws", function(ctx)
    local bad, bad_err = background.start({
      ws_id = "ws-nonexistent",
      command = { helpers.PYTHON, "-c", "print('never-run')" },
      reason = "must reject unknown ws_id",
    })
    assert(bad == nil and type(bad_err) == "string" and bad_err:find("not found", 1, true))
    assert(#background.list(ctx.ws.id) == 0)
  end)
end)

test("corrupt background.json blocks writes before spawning and is preserved", function()
  helpers.with_workspace("bg-corrupt-index", function(ctx)
    pide.reset_all()
    vim.fn.mkdir(ctx.repo .. "/.pide", "p")
    vim.fn.writefile({ "{corrupt-bg" }, ctx.repo .. "/.pide/background.json")
    local corrupt_raw = helpers.read_file(ctx.repo .. "/.pide/background.json")

    pide.setup({})
    local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
    local _, rest_err = background.restore_workspace(ws2)
    assert(type(rest_err) == "string")

    local blocked, block_err = background.start({
      ws_id = ws2.id,
      task_id = "bg-blocked-before-spawn",
      command = { helpers.PYTHON, "-c", "print('blocked')" },
      reason = "corrupt index guard",
    })
    assert(blocked == nil and type(block_err) == "string")
    assert(vim.fn.filereadable(ctx.repo .. "/.pide/background/bg-blocked-before-spawn.log") == 0)
    assert(helpers.read_file(ctx.repo .. "/.pide/background.json") == corrupt_raw)

    pide.reset_all()
    assert(helpers.read_file(ctx.repo .. "/.pide/background.json") == corrupt_raw)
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

print(string.format("background tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
