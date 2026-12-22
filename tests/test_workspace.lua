local util = require("pide.util")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local uv = vim.uv

local function mkdir_p(path)
  vim.fn.mkdir(path, "p")
end

local function make_extra_repo(prefix, track)
  local dir = track(helpers.make_external_temp_dir(prefix or "repo"))
  return helpers.make_git_repo(dir, {
    files = { ["README.md"] = { "hello world" } },
  })
end

local function write_lock_file(path, payload)
  mkdir_p(vim.fn.fnamemodify(path, ":h"))
  local content = type(payload) == "string" and payload or vim.json.encode(payload)
  vim.fn.writefile({ content }, path)
end

local function with_repo(prefix, fn)
  helpers.with_workspace({
    prefix = prefix,
    external_temp = true,
    setup = false,
    open_default = false,
    files = { ["README.md"] = { "hello world" } },
  }, function(ctx)
    fn(ctx.repo, ctx.track_path, ctx)
  end)
end

local function with_temp_dir(prefix, fn)
  local dir = helpers.make_external_temp_dir(prefix)
  local ok, err = pcall(fn, dir)
  helpers.finalize(ok, err, {
    {
      label = "remove temp dir " .. dir,
      fn = function()
        helpers.rm_rf(dir)
      end,
    },
  })
end

local function start_tracked_child(ctx, label, script)
  local child = helpers.start_child_nvim(script)
  ctx.on_cleanup(label, function()
    pcall(child.proc.kill, child.proc, "sigkill")
    pcall(child.proc.wait, child.proc, 5000)
    helpers.rm_rf(child.script_dir)
  end)
  return child
end

local tests = {}

local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test(
  "storage initializes .pide, writes JSON atomically, handles .tmp/corrupt JSON, and hides .pide",
  function()
    with_repo("storage-basic", function(repo)
      local storage = require("pide.workspace.storage")
      local pide_dir = repo .. "/.pide"
      mkdir_p(pide_dir .. "/artifacts")
      vim.fn.writefile({ '{"partial":' }, pide_dir .. "/threads.json.tmp.99999999-100001-1")
      vim.fn.writefile({ "half" }, pide_dir .. "/comments.json.tmp")
      vim.fn.writefile({ "nested" }, pide_dir .. "/artifacts/workspace.json.tmp.99999999-100002-2")

      local store, open_err = storage.open(repo)
      assert(store, "expected store, got error: " .. tostring(open_err))
      assert(not store.read_only)

      for _, sub in ipairs({ "artifacts", "plans", "sessions" }) do
        assert(vim.fn.isdirectory(pide_dir .. "/" .. sub) == 1, "missing subdir: " .. sub)
      end
      assert(vim.fn.filereadable(pide_dir .. "/threads.json.tmp.99999999-100001-1") == 0)
      assert(vim.fn.filereadable(pide_dir .. "/comments.json.tmp") == 1)
      assert(
        vim.fn.filereadable(pide_dir .. "/artifacts/workspace.json.tmp.99999999-100002-2") == 0
      )

      assert(store:write_json("threads.json", { threads = { { id = "t1" } } }))
      assert(store:write_json("comments.json", { comments = {} }))

      local loaded = assert(store:read_json("threads.json"))
      assert(loaded.threads[1].id == "t1")
      assert(store:read_json("missing.json", { empty = true }).empty == true)
      assert(helpers.git(repo, "status", "--short") == "")

      assert(storage.ensure_git_exclude(repo))
      local exclude_path =
        util.resolve_path(repo, helpers.git(repo, "rev-parse", "--git-path", "info/exclude"))
      local count = 0
      for _, line in ipairs(vim.fn.readfile(exclude_path)) do
        if vim.trim(line) == ".pide/" then
          count = count + 1
        end
      end
      assert(count == 1, "info/exclude should contain .pide/ once, got " .. count)

      local flushed_before_close = false
      store:on_before_close(function(s)
        flushed_before_close = true
        assert(s:write_json("final.json", { ok = true }))
      end)
      assert(store:write_json_debounced("stream.json", { seq = 1 }, 500))
      assert(store:write_json_debounced("stream.json", { seq = 2 }, 500))
      store:close()

      assert(flushed_before_close)
      local closed_ok, closed_err = store:write_json("threads.json", { after_close = true })
      assert(closed_ok == false and closed_err == "closed")

      vim.fn.writefile({ '{"threads": "trun' }, pide_dir .. "/threads.json.tmp.99999999-100003-3")
      vim.fn.writefile({ "{bad-json" }, pide_dir .. "/broken.json")

      local reopened = assert(storage.open(repo, { silent = true }))
      assert(vim.fn.filereadable(pide_dir .. "/threads.json.tmp.99999999-100003-3") == 0)
      assert(reopened:read_json("threads.json").threads[1].id == "t1")
      assert(reopened:read_json("stream.json").seq == 2)
      assert(reopened:read_json("final.json").ok == true)
      local bad, bad_err = reopened:read_json("broken.json")
      assert(bad == nil and type(bad_err) == "string")
      reopened:close()
    end)
  end
)

test("single-writer lock degrades second live nvim to read-only without mutating disk", function()
  with_repo("lock-live", function(repo)
    local storage = require("pide.workspace.storage")
    local store = assert(storage.open(repo, { silent = true }))
    assert(not store.read_only)
    assert(store:write_json("threads.json", { v = 1 }))

    local exclude_path =
      util.resolve_path(repo, helpers.git(repo, "rev-parse", "--git-path", "info/exclude"))
    local exclude_before = uv.fs_stat(exclude_path).mtime

    helpers.run_child_nvim(string.format(
      [[
      local storage = require("pide.workspace.storage")
      local warnings = {}
      vim.notify = function(msg, level)
        table.insert(warnings, { msg = msg, level = level })
      end
      local s = storage.open(%q)
      assert(s.read_only == true)
      assert(#warnings >= 1 and warnings[1].level == vim.log.levels.WARN)
      local wrote, werr = s:write_json("threads.json", { v = 999 })
      assert(wrote == false and werr == "read_only")
      assert(s:read_json("threads.json").v == 1)
      s:close()
      vim.cmd.qall()
      ]],
      repo
    ))

    local exclude_after = uv.fs_stat(exclude_path).mtime
    assert(exclude_before.sec == exclude_after.sec and exclude_before.nsec == exclude_after.nsec)
    assert(store:read_json("threads.json").v == 1)
    assert(vim.fn.filereadable(repo .. "/.pide/lock") == 1)
    store:close()
    assert(vim.fn.filereadable(repo .. "/.pide/lock") == 0)
  end)
end)

test("lockfile reclaims a stale dead-owner lock through storage.open", function()
  with_repo("lock-stale", function(repo)
    local storage = require("pide.workspace.storage")
    local host = uv.os_gethostname() or "unknown"
    local lock_path = repo .. "/.pide/lock"
    write_lock_file(lock_path, { pid = 99999999, host = host, nonce = "dead-1" })

    local store = storage.open(repo, { silent = true })
    assert(not store.read_only, "stale lock should be reclaimed by the live instance")
    local raw = assert(vim.json.decode(helpers.read_file(lock_path)))
    assert(raw.pid == vim.fn.getpid() and raw.host == host)
    assert(type(raw.nonce) == "string" and raw.nonce ~= "")
    store:close()
    assert(vim.fn.filereadable(lock_path) == 0)
  end)
end)

test("lockfile degrades to read-only on foreign or corrupt locks", function()
  with_repo("lock-degrade", function(repo)
    local storage = require("pide.workspace.storage")
    local host = uv.os_gethostname() or "unknown"
    local lock_path = repo .. "/.pide/lock"
    for _, payload in ipairs({
      { pid = 12345, host = host .. "-other", nonce = "foreign-1" },
      "{not-valid-json",
    }) do
      write_lock_file(lock_path, payload)
      local ro = storage.open(repo, { silent = true })
      assert(ro.read_only == true)
      assert(vim.fn.filereadable(lock_path) == 1, "degraded lock must be left in place")
      ro:close()
    end
  end)
end)

test("lock acquire refuses alive, foreign, out-of-range PID, and unreadable lockfiles", function()
  with_temp_dir("lock-refuse", function(dir)
    local lock = require("pide.workspace.lock")
    local pide_dir = dir .. "/.pide"
    local lock_path = pide_dir .. "/lock"
    local host = uv.os_gethostname() or "unknown"

    write_lock_file(lock_path, { pid = vim.fn.getpid(), host = host, nonce = "alive-1" })
    local alive = lock.acquire(pide_dir)
    assert(alive.handle == nil)
    assert(
      alive.reason == string.format("workspace locked by active pid %d", vim.fn.getpid()),
      alive.reason
    )
    assert(alive.owner.pid == vim.fn.getpid())
    assert(vim.fn.filereadable(lock_path) == 1, "an alive lock must never be removed or replaced")

    write_lock_file(lock_path, { pid = vim.fn.getpid(), host = host .. "-other", nonce = "f-1" })
    local foreign = lock.acquire(pide_dir)
    assert(foreign.handle == nil)
    assert(
      foreign.reason == string.format("workspace locked by host %s", host .. "-other"),
      foreign.reason
    )
    assert(vim.fn.filereadable(lock_path) == 1)

    write_lock_file(lock_path, { pid = 202604160000, host = host, nonce = "oob-1" })
    local out_of_range = lock.acquire(pide_dir)
    assert(out_of_range.handle == nil)
    assert(
      out_of_range.reason and out_of_range.reason:find("cannot be verified as dead", 1, true),
      out_of_range.reason
    )
    assert(vim.fn.filereadable(lock_path) == 1)

    assert(uv.fs_unlink(lock_path))
    mkdir_p(lock_path)
    local unreadable = lock.acquire(pide_dir)
    assert(unreadable.handle == nil)
    assert(
      unreadable.reason and unreadable.reason:find("cannot be read", 1, true),
      unreadable.reason
    )
    assert(vim.fn.isdirectory(lock_path) == 1)
  end)
end)

test("lock acquire defers to a fresh corrupt lockfile and reclaims an old one", function()
  with_temp_dir("lock-corrupt", function(dir)
    local lock = require("pide.workspace.lock")
    local pide_dir = dir .. "/.pide"
    local lock_path = pide_dir .. "/lock"

    write_lock_file(lock_path, "{half-written")
    local fresh = lock.acquire(pide_dir)
    assert(fresh.handle == nil, "a fresh corrupt lockfile must not be stolen")
    assert(fresh.reason == "lock contention", fresh.reason)
    assert(vim.fn.filereadable(lock_path) == 1)

    local aged = os.time() - 60
    assert(uv.fs_utime(lock_path, aged, aged))
    local reclaimed = lock.acquire(pide_dir)
    assert(reclaimed.handle, "an old corrupt lockfile must be reclaimed")
    local raw = assert(vim.json.decode(helpers.read_file(lock_path)))
    assert(raw.pid == vim.fn.getpid())
    reclaimed.handle:release()
    assert(vim.fn.filereadable(lock_path) == 0)
  end)
end)

test("lock release only unlinks the lockfile owned by the handle nonce", function()
  with_temp_dir("lock-release", function(dir)
    local lock = require("pide.workspace.lock")
    local pide_dir = dir .. "/.pide"
    local lock_path = pide_dir .. "/lock"

    local acquired = assert(lock.acquire(pide_dir).handle)
    -- Another instance replaced the lockfile; release must not delete its lock.
    write_lock_file(lock_path, {
      pid = 99999999,
      host = uv.os_gethostname() or "unknown",
      nonce = "not-ours",
    })
    acquired:release()
    assert(vim.fn.filereadable(lock_path) == 1, "release must not delete another owner's lock")

    -- The stale replacement is reclaimable, and its new owner's release unlinks it.
    local reclaimed = assert(lock.acquire(pide_dir).handle)
    reclaimed:release()
    assert(vim.fn.filereadable(lock_path) == 0)
  end)
end)

test("stale-lock reclamation race across two child processes allows only one writer", function()
  with_repo("lock-stale-race", function(repo, track, ctx)
    local storage = require("pide.workspace.storage")
    local sync_dir = track(helpers.make_external_temp_dir("lock-stale-race-sync"))
    local host = uv.os_gethostname() or "unknown"
    local lock_path = repo .. "/.pide/lock"
    local reclaim_path = repo .. "/.pide/lock.reclaim"

    mkdir_p(repo .. "/.pide")
    vim.fn.writefile(
      { vim.json.encode({ threads = { { id = "initial" } }, writer = "init" }) },
      repo .. "/.pide/threads.json"
    )
    write_lock_file(lock_path, { pid = 99999999, host = host, nonce = "stale-owner-1" })

    local a_paused = sync_dir .. "/a_paused"
    local b_reclaimed = sync_dir .. "/b_reclaimed"
    local a_done = sync_dir .. "/a_done"

    local child_a = start_tracked_child(
      ctx,
      "cleanup child_a",
      string.format(
        [[
        local fs = require("pide.workspace.fs")
        local storage = require("pide.workspace.storage")
        local uv = vim.uv
        local repo = %q
        local lock_path = %q
        local a_paused = %q
        local b_reclaimed = %q
        local a_done = %q

        local s = storage.open(repo, {
          silent = true,
          on_before_reclaim = function()
            assert(fs.write_file_atomic(a_paused, "ready\n", true))
            local ok = vim.wait(10000, function()
              return uv.fs_stat(b_reclaimed) ~= nil
            end, 10)
            assert(ok, "timed out waiting for child B to reclaim lock")
          end,
        })

        local b_info = assert(vim.json.decode((assert(fs.read_file(b_reclaimed)))))
        assert(s.read_only == true, "child A must degrade to read-only after child B reclaims")
        assert(s.lock_owner and s.lock_owner.pid == b_info.pid, "child A must report child B pid")
        assert(s.lock_owner.nonce == b_info.nonce, "child A must report child B nonce")

        local wrote, werr = s:write_json("threads.json", {
          threads = { { id = "from-a" } },
          writer = "A",
        })
        assert(wrote == false and werr == "read_only", "read-only loser write must be rejected")

        local on_disk = assert(vim.json.decode((assert(fs.read_file(lock_path)))))
        assert(on_disk.pid == b_info.pid and on_disk.nonce == b_info.nonce)
        s:close()

        local after_close = assert(vim.json.decode((assert(fs.read_file(lock_path)))))
        assert(after_close.pid == b_info.pid and after_close.nonce == b_info.nonce)
        assert(fs.write_file_atomic(a_done, "done\n", true))
        ]],
        repo,
        lock_path,
        a_paused,
        b_reclaimed,
        a_done
      )
    )

    helpers.wait_for(function()
      return uv.fs_stat(a_paused) ~= nil
    end, 10000, "child A must pause before stale-lock reclamation")

    local child_b = start_tracked_child(
      ctx,
      "cleanup child_b",
      string.format(
        [[
        local fs = require("pide.workspace.fs")
        local storage = require("pide.workspace.storage")
        local uv = vim.uv
        local repo = %q
        local lock_path = %q
        local reclaim_path = %q
        local b_reclaimed = %q
        local a_done = %q

        local s = storage.open(repo, { silent = true })
        assert(s.read_only == false, "child B must acquire writable lock")
        assert(uv.fs_stat(reclaim_path) == nil, "lock.reclaim must be released after reclaim")
        assert(s:write_json("threads.json", {
          threads = { { id = "from-b-1" } },
          writer = "B1",
        }))

        local b_lock = assert(vim.json.decode((assert(fs.read_file(lock_path)))))
        assert(b_lock.pid == vim.fn.getpid())
        assert(fs.write_file_atomic(b_reclaimed, vim.json.encode(b_lock), true))

        local ok = vim.wait(10000, function()
          return uv.fs_stat(a_done) ~= nil
        end, 10)
        assert(ok, "timed out waiting for child A to finish read-only verification")

        local still_lock = assert(vim.json.decode((assert(fs.read_file(lock_path)))))
        assert(still_lock.pid == b_lock.pid and still_lock.nonce == b_lock.nonce)
        assert(s:read_json("threads.json").writer == "B1")
        assert(s:write_json("threads.json", {
          threads = { { id = "from-b-2" } },
          writer = "B2",
        }))
        s:close()
        assert(uv.fs_stat(lock_path) == nil)
        assert(uv.fs_stat(reclaim_path) == nil)
        ]],
        repo,
        lock_path,
        reclaim_path,
        b_reclaimed,
        a_done
      )
    )

    helpers.wait_child_nvim(child_a, 15000)
    helpers.wait_child_nvim(child_b, 15000)

    assert(uv.fs_stat(lock_path) == nil, "lock must be released after sole writer exits")
    assert(uv.fs_stat(reclaim_path) == nil, "lock.reclaim must not remain after race")

    local reopened = assert(storage.open(repo, { silent = true }))
    assert(not reopened.read_only, "workspace must be writable again after winner exits")
    local final_data = assert(reopened:read_json("threads.json"))
    assert(final_data.writer == "B2" and final_data.threads[1].id == "from-b-2")
    reopened:close()
  end)
end)

test("lock reclamation fails closed when another process holds lock.reclaim", function()
  with_repo("lock-reclaim-contention", function(repo, track, ctx)
    local sync_dir = track(helpers.make_external_temp_dir("lock-reclaim-sync"))
    local host = uv.os_gethostname() or "unknown"
    local pide_dir = repo .. "/.pide"
    local lock_path = pide_dir .. "/lock"
    local reclaim_path = pide_dir .. "/lock.reclaim"

    write_lock_file(lock_path, { pid = 99999999, host = host, nonce = "stale-contend-1" })

    local a_holding = sync_dir .. "/a_holding"
    local b_done = sync_dir .. "/b_done"

    local child_a = start_tracked_child(
      ctx,
      "cleanup contention child_a",
      string.format(
        [[
        local fs = require("pide.workspace.fs")
        local storage = require("pide.workspace.storage")
        local uv = vim.uv
        local repo = %q
        local a_holding = %q
        local b_done = %q

        local s = storage.open(repo, {
          silent = true,
          on_reclaim_acquired = function()
            assert(fs.write_file_atomic(a_holding, tostring(vim.fn.getpid()), true))
            local ok = vim.wait(10000, function()
              return uv.fs_stat(b_done) ~= nil
            end, 10)
            assert(ok, "timed out waiting for child B contention check")
          end,
        })
        assert(s.read_only == false, "child A holding lock.reclaim must complete reclaim")
        assert(s:write_json("threads.json", { writer = "A-after-reclaim" }))
        s:close()
        ]],
        repo,
        a_holding,
        b_done
      )
    )

    helpers.wait_for(function()
      return uv.fs_stat(a_holding) ~= nil
    end, 10000, "child A must acquire lock.reclaim")
    local a_pid = tonumber(vim.trim(helpers.read_file(a_holding)))

    local child_b = start_tracked_child(
      ctx,
      "cleanup contention child_b",
      string.format(
        [[
        local fs = require("pide.workspace.fs")
        local storage = require("pide.workspace.storage")
        local uv = vim.uv
        local repo = %q
        local reclaim_path = %q
        local expected_pid = %d
        local b_done = %q

        local s = storage.open(repo, { silent = true })
        assert(s.read_only == true, "child B must fail closed while lock.reclaim is held")
        assert(s.lock_owner and s.lock_owner.pid == expected_pid)
        assert(
          type(s.lock_reason) == "string"
            and s.lock_reason:find("lock.reclaim", 1, true)
            and s.lock_reason:find(tostring(expected_pid), 1, true),
          "expected owner info and lock.reclaim instructions, got: "
            .. tostring(s.lock_reason)
        )
        assert(uv.fs_stat(reclaim_path) ~= nil, "contender must never race-delete lock.reclaim")
        s:close()
        assert(fs.write_file_atomic(b_done, "done\n", true))
        ]],
        repo,
        reclaim_path,
        a_pid,
        b_done
      )
    )

    helpers.wait_child_nvim(child_b, 15000)
    helpers.wait_child_nvim(child_a, 15000)
    assert(uv.fs_stat(reclaim_path) == nil)
    assert(uv.fs_stat(lock_path) == nil)
  end)
end)

test("lock reclamation fails closed and preserves an orphaned dead-PID lock.reclaim", function()
  with_temp_dir("lock-reclaim-orphan", function(dir)
    local lock = require("pide.workspace.lock")
    local host = uv.os_gethostname() or "unknown"
    local pide_dir = dir .. "/.pide"
    local lock_path = pide_dir .. "/lock"
    local reclaim_path = pide_dir .. "/lock.reclaim"

    write_lock_file(lock_path, { pid = 99999999, host = host, nonce = "stale-orphan-lock" })
    write_lock_file(reclaim_path, { pid = 99999998, host = host, nonce = "orphan-reclaim" })

    local orphan_res = lock.acquire(pide_dir)
    assert(orphan_res.handle == nil)
    assert(orphan_res.owner and orphan_res.owner.pid == 99999998)
    assert(orphan_res.reason and orphan_res.reason:find("lock.reclaim", 1, true))
    assert(uv.fs_stat(reclaim_path) ~= nil, "orphaned lock.reclaim must be left for inspection")
    assert(uv.fs_stat(lock_path) ~= nil)
  end)
end)

test("lock reclamation preserves a fresh in-flight corrupt lock appearing mid-reclaim", function()
  with_temp_dir("lock-reclaim-inflight", function(dir)
    local lock = require("pide.workspace.lock")
    local host = uv.os_gethostname() or "unknown"
    local pide_dir = dir .. "/.pide"
    local lock_path = pide_dir .. "/lock"
    local reclaim_path = pide_dir .. "/lock.reclaim"

    write_lock_file(lock_path, { pid = 99999999, host = host, nonce = "stale-before-swap" })

    local swapped = false
    local inflight = lock.acquire(pide_dir, {
      on_before_reclaim = function()
        if not swapped then
          swapped = true
          write_lock_file(lock_path, "{in-flight-write")
        end
      end,
    })
    assert(inflight.handle == nil, "fresh corrupt lock appearing mid-reclaim must not be stolen")
    assert(helpers.read_file(lock_path):find("{in-flight-write", 1, true))
    assert(uv.fs_stat(reclaim_path) == nil)
  end)
end)

test(
  "storage temp cleanup sweeps only confirmed dead-PID atomic temps and preserves real files",
  function()
    helpers.with_workspace({
      prefix = "storage-narrow-tmp",
      external_temp = true,
      files = { ["app.lua"] = { "return 1" } },
    }, function(ctx)
      local fs = require("pide.workspace.fs")
      local lock = require("pide.workspace.lock")
      local storage = require("pide.workspace.storage")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local dead_pid = 99999999
      local live_pid = vim.fn.getpid()
      local out_of_range_pid = 202604160000
      assert(lock.is_pid_confirmed_dead(dead_pid), "expected synthetic dead PID to probe dead")
      assert(not lock.is_pid_confirmed_dead(live_pid), "current PID must not probe dead")
      assert(
        not lock.is_pid_confirmed_dead(out_of_range_pid),
        "out-of-range PID must not probe dead"
      )
      assert(not lock.is_pid_confirmed_dead(math.huge), "infinite PID must not probe dead")
      assert(
        fs.parse_atomic_tmp_name(string.format("threads.json.tmp.%d-999999-9", out_of_range_pid))
          == nil
      )
      assert(
        fs.parse_atomic_tmp_name("threads.json.tmp." .. string.rep("9", 400) .. "-999999-9") == nil
      )

      local plan_th = assert(thread.create({
        ws_id = ctx.ws.id,
        id = "cache.tmp",
        title = "Cache Plan",
      }))
      assert(thread.set_plan(
        plan_th.id,
        thread.new_plan({
          goal = "Preserve real plan docs with .tmp in thread ID",
          items = {
            {
              id = "p1",
              title = "Keep cache.tmp.md intact",
              status = "pending",
              blocked_by = {},
            },
          },
        })
      ))
      local synced = assert(thread.sync_plan_doc(plan_th.id))
      local plan_path = synced.path
      assert(vim.endswith(plan_path, "/.pide/plans/cache.tmp.md"), plan_path)
      local plan_content_before = helpers.read_file(plan_path)
      assert(plan_content_before:find("Preserve real plan docs with .tmp in thread ID", 1, true))

      local repo = ctx.repo
      local pide_dir = repo .. "/.pide"
      workspace.reset()

      mkdir_p(pide_dir .. "/artifacts/nested")
      mkdir_p(pide_dir .. "/plans")
      mkdir_p(pide_dir .. "/sessions")

      local sweepable = {
        pide_dir .. string.format("/threads.json.tmp.%d-111111-1", dead_pid),
        pide_dir .. string.format("/artifacts/workspace.json.tmp.%d-222222-2", dead_pid),
        pide_dir .. string.format("/plans/cache.tmp.md.tmp.%d-333333-3", dead_pid),
        pide_dir
          .. string.format("/sessions/2026-04-16T00-00-00Z_dead.jsonl.tmp.%d-444444-4", dead_pid),
      }
      for _, path in ipairs(sweepable) do
        vim.fn.writefile({ "partial" }, path)
      end

      local nested_dead = pide_dir
        .. string.format("/artifacts/nested/threads.json.tmp.%d-666666-6", dead_pid)
      local out_of_range_tmp = pide_dir
        .. string.format("/threads.json.tmp.%d-999999-9", out_of_range_pid)
      local preserved = {
        [plan_path] = plan_content_before,
        [pide_dir .. "/load.tmp.report.md"] = "# Root Load Report\n",
        [pide_dir .. "/artifacts/load.tmp.report.md"] = "# Artifact Load Report\n",
        [pide_dir .. "/comments.json.tmp"] = "legacy-suffix\n",
        [pide_dir .. "/threads.json.tmp.99999999.1"] = "dot-token\n",
        [pide_dir .. string.format("/artifacts/report.md.tmp.%d-555555-5", dead_pid)] = "user-md\n",
        [nested_dead] = "nested-dir\n",
        [pide_dir .. string.format("/threads.json.tmp.%d-777777-7", live_pid)] = "live-pid-tmp\n",
        [out_of_range_tmp] = "oob-pid-tmp\n",
      }
      for path, content in pairs(preserved) do
        if path ~= plan_path then
          local f = assert(io.open(path, "wb"))
          f:write(content)
          f:close()
        end
      end

      local sym_target = pide_dir .. "/artifacts/symlink-target.txt"
      local sym_link = pide_dir .. string.format("/reviews.json.tmp.%d-888888-8", dead_pid)
      do
        local f = assert(io.open(sym_target, "wb"))
        f:write("symlink-target-intact\n")
        f:close()
      end
      local sym_created = uv.fs_symlink(sym_target, sym_link) == true

      local lock_path = pide_dir .. "/lock"
      write_lock_file(lock_path, {
        pid = live_pid,
        host = uv.os_gethostname() or "unknown",
        nonce = "external-holder",
      })
      local ro = assert(storage.open(repo, { silent = true }))
      assert(ro.read_only == true)
      for _, path in ipairs(sweepable) do
        assert(uv.fs_lstat(path) ~= nil, "read-only open must not delete " .. path)
      end
      for path, expected in pairs(preserved) do
        assert(helpers.read_file(path) == expected, "read-only open altered " .. path)
      end
      if sym_created then
        assert(uv.fs_lstat(sym_link) ~= nil and uv.fs_lstat(sym_link).type == "link")
        assert(helpers.read_file(sym_target) == "symlink-target-intact\n")
      end
      ro:close()
      assert(uv.fs_unlink(lock_path))

      for pass = 1, 2 do
        local rw = assert(storage.open(repo, { silent = true }))
        assert(rw.read_only == false)
        for _, path in ipairs(sweepable) do
          assert(uv.fs_lstat(path) == nil, "writable open pass " .. pass .. " left " .. path)
        end
        for path, expected in pairs(preserved) do
          assert(
            helpers.read_file(path) == expected,
            "writable open pass " .. pass .. " altered " .. path
          )
        end
        if sym_created then
          local lst = uv.fs_lstat(sym_link)
          assert(lst ~= nil and lst.type == "link", "writable open must never remove symlinks")
          assert(helpers.read_file(sym_target) == "symlink-target-intact\n")
        end
        rw:close()
      end
    end)
  end
)

test(
  "fs write_file_atomic retries rename on EPERM and EBUSY and gives up after three retries",
  function()
    with_temp_dir("fs-rename-retry", function(dir)
      local fs = require("pide.workspace.fs")
      local target = dir .. "/data.json"

      for _, retryable in ipairs({ "EPERM", "EBUSY" }) do
        local calls = 0
        local ok, err = fs.write_file_atomic(target, "retry-" .. retryable, false, {
          rename = function(from, to)
            calls = calls + 1
            if calls < 3 then
              return nil, retryable .. ": mock busy handle", retryable
            end
            return uv.fs_rename(from, to)
          end,
        })
        assert(ok, tostring(err))
        assert(calls == 3, retryable .. ": expected 3 rename calls, got " .. calls)
        assert(helpers.read_file(target) == "retry-" .. retryable)
      end

      local calls = 0
      local ok, err = fs.write_file_atomic(target, "never-lands", false, {
        rename = function()
          calls = calls + 1
          return nil, "EPERM: mock stuck handle", "EPERM"
        end,
      })
      assert(ok == false and err and err:find("EPERM", 1, true))
      assert(calls == 4, "expected 1 attempt + 3 retries, got " .. calls)
      assert(
        helpers.read_file(target) == "retry-EBUSY",
        "failed rename must not replace the target"
      )
      assert(#vim.fn.glob(dir .. "/*", true, true) == 1, "failed rename must clean up its tmp file")
    end)
  end
)

test("fs write_file_atomic does not retry rename errors other than EPERM and EBUSY", function()
  with_temp_dir("fs-rename-once", function(dir)
    local fs = require("pide.workspace.fs")
    local calls = 0
    local ok, err = fs.write_file_atomic(dir .. "/data.json", "x", false, {
      rename = function()
        calls = calls + 1
        return nil, "ENOENT: mock missing source", "ENOENT"
      end,
    })
    assert(ok == false and err and err:find("ENOENT", 1, true))
    assert(calls == 1, "non-retryable rename errors must not be retried, got " .. calls)
    assert(#vim.fn.glob(dir .. "/*", true, true) == 0)
  end)
end)

test(
  "workspace identifies same vs distinct projects, isolates worktree, and reports status",
  function()
    with_repo("ws-repo-a", function(repo_a, track)
      local workspace = require("pide.workspace")
      local repo_b = make_extra_repo("ws-repo-b", track)
      local wt_base = track(helpers.make_external_temp_dir("ws-worktrees"))

      local head_a = helpers.git(repo_a, "rev-parse", "HEAD")
      local def_ws = assert(workspace.open_default(repo_a, { silent = true }))
      assert(def_ws.kind == "default" and def_ws.branch == "main" and def_ws.base_ref == head_a)
      assert(def_ws.active == true and def_ws.tabpage == vim.api.nvim_get_current_tabpage())

      local managed = assert(workspace.create_managed({
        source_root = repo_a,
        name = "feat auth",
        branch = "feat/auth",
        base_ref = "main",
        worktree_base = wt_base,
        initial_prompt = "Implement JWT verification",
        silent = true,
      }))
      assert(managed.kind == "managed" and managed.branch == "feat/auth")
      assert(managed.base_ref == head_a and managed.initial_prompt == "Implement JWT verification")
      assert(managed.root ~= def_ws.root and managed.project_id == def_ws.project_id)
      assert(assert(workspace.project_id(repo_b)) ~= def_ws.project_id)

      vim.fn.writefile({ "modified in worktree" }, managed.root .. "/README.md")
      assert(vim.fn.readfile(def_ws.root .. "/README.md")[1] == "hello world")

      assert(
        managed.store:write_json(
          "threads.json",
          { threads = { { id = "t-disk", title = "Auth", status = "running" } } }
        )
      )
      assert(def_ws.store:write_json("comments.json", { comments = {} }))
      assert(helpers.git(def_ws.root, "status", "--short") == "")
      assert(helpers.git(managed.root, "status", "--short") == "M README.md")

      local persisted_st = assert(workspace.status(managed.id))
      assert(
        #persisted_st.active_threads == 1 and persisted_st.active_threads[1].id == "t-disk",
        "status should summarize persisted active threads when no live provider is registered"
      )

      workspace.set_thread_status_provider(function(ws_id)
        return ws_id == managed.id and { { id = "t-live", status = "running" } } or {}
      end)
      local st = assert(workspace.status(managed.id))
      assert(st.branch == "feat/auth" and st.base_ref == head_a and st.dirty == true)
      assert(#st.changes == 1 and st.changes[1].path == "README.md")
      assert(#st.active_threads == 1 and st.active_threads[1].id == "t-live")

      local linked_ws, linked_err = workspace.open_default(managed.root, { silent = true })
      assert(linked_ws == nil and type(linked_err) == "string")

      local main_as_managed, main_err = workspace.open_managed(repo_a, { silent = true })
      assert(main_as_managed == nil and type(main_err) == "string")

      local ext_wt = track(helpers.make_external_temp_dir("ws-ext-wt")) .. "/ext"
      helpers.git(repo_a, "worktree", "add", "-b", "feat/external", ext_wt, "HEAD")
      mkdir_p(ext_wt .. "/.pide")
      local ext_ws, ext_err = workspace.open_managed(ext_wt, { silent = true })
      assert(ext_ws == nil and type(ext_err) == "string", "must not adopt external worktree")
      assert(vim.fn.isdirectory(ext_wt .. "/.pide/sessions") == 0, "must not mutate external .pide")

      local from_managed = assert(workspace.create_managed({
        source_root = managed.root,
        name = "nested check",
        branch = "feat/from-managed",
        silent = true,
      }))
      track(vim.fn.fnamemodify(from_managed.root, ":h"))
      assert(
        not from_managed.root:find("%.pide%-worktrees/.*%.pide%-worktrees"),
        "default worktree path must not nest .pide-worktrees: " .. from_managed.root
      )

      helpers.run_child_nvim(string.format(
        [[
        local workspace = require("pide.workspace")
        local reopened = assert(workspace.open_managed(%q, { silent = true }))
        assert(reopened.kind == "managed" and reopened.read_only == true)
        vim.cmd("qall!")
        ]],
        managed.root
      ))

      helpers.git(managed.root, "add", "README.md")
      helpers.git(managed.root, "commit", "-m", "worktree commit")
      local wt_tip = helpers.git(managed.root, "rev-parse", "HEAD")
      assert(wt_tip ~= head_a)

      managed.store:close()
      workspace.reset()
      local reattached = assert(workspace.open_managed(managed.root, { silent = true }))
      assert(reattached.kind == "managed" and not reattached.read_only)
      assert(reattached.project_id == def_ws.project_id)
      assert(
        reattached.base_ref == head_a,
        "open_managed must retain original persisted base_ref SHA across commits"
      )
    end)
  end
)

test(
  "workspace switching binds distinct Tabpages, syncs native tab navigation, and keeps dirty edits",
  function()
    with_repo("ws-tabs", function(repo, track)
      local workspace = require("pide.workspace")
      local other_repo = make_extra_repo("ws-other", track)
      local wt_base = track(helpers.make_external_temp_dir("ws-tabs-wt"))

      vim.cmd("edit " .. vim.fn.fnameescape(other_repo .. "/README.md"))
      local foreign_tab = vim.api.nvim_get_current_tabpage()

      local def_ws = assert(workspace.open_default(repo, { silent = true }))
      local def_tab = vim.api.nvim_get_current_tabpage()
      assert(def_tab ~= foreign_tab)
      assert(def_ws.tabpage == def_tab)
      assert(util.normalize_path(vim.fn.getcwd(-1, 0)) == def_ws.root)

      vim.cmd("edit " .. vim.fn.fnameescape(def_ws.root .. "/README.md"))
      local def_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(def_buf, 0, -1, false, { "unsaved user edit" })

      local m_ws = assert(workspace.create_managed({
        source_root = repo,
        name = "tab-managed",
        branch = "feat/tab-managed",
        worktree_base = wt_base,
        silent = true,
      }))

      local tabs_before = #vim.api.nvim_list_tabpages()
      assert(workspace.switch(m_ws.id))
      local m_tab = vim.api.nvim_get_current_tabpage()
      assert(m_tab ~= def_tab and m_ws.tabpage == m_tab)
      assert(#vim.api.nvim_list_tabpages() == tabs_before + 1)
      assert(util.normalize_path(vim.fn.getcwd(-1, 0)) == m_ws.root)

      vim.cmd("tabprevious")
      assert(vim.api.nvim_get_current_tabpage() == def_tab)
      assert(def_ws.active == true and m_ws.active == false)
      assert(workspace.current().id == def_ws.id)

      vim.cmd("tabnext")
      vim.cmd("tabclose")
      assert(m_ws.tabpage == nil)
      assert(workspace.current().id == def_ws.id)

      local tabs_after_close = #vim.api.nvim_list_tabpages()
      assert(workspace.switch(def_ws.id))
      assert(#vim.api.nvim_list_tabpages() == tabs_after_close)
      assert(vim.bo[def_buf].modified == true)
      assert(vim.api.nvim_buf_get_lines(def_buf, 0, -1, false)[1] == "unsaved user edit")
    end)
  end
)

test(
  "buffer_guard refreshes clean buffers under noautoread and protects dirty [+] conflicts",
  function()
    with_repo("ws-dirty-guard", function(repo, _, ctx)
      local buffer_guard = require("pide.workspace.buffer_guard")
      local orig_autoread = vim.o.autoread
      ctx.on_cleanup("restore autoread", function()
        vim.o.autoread = orig_autoread
      end)
      vim.o.autoread = false

      buffer_guard.track_new_files()

      local clean_file = repo .. "/clean.lua"
      local dirty_file = repo .. "/dirty.lua"
      local untouched_dirty = repo .. "/untouched_dirty.lua"
      local new_file = repo .. "/created_externally.lua"
      vim.fn.writefile({ "return 'v1'" }, clean_file)
      vim.fn.writefile({ "AAAA" }, dirty_file)
      vim.fn.writefile({ "return 'same-disk'" }, untouched_dirty)

      vim.cmd("edit " .. vim.fn.fnameescape(clean_file))
      local clean_buf = vim.api.nvim_get_current_buf()
      vim.cmd("split " .. vim.fn.fnameescape(dirty_file))
      local dirty_buf = vim.api.nvim_get_current_buf()
      vim.cmd("split " .. vim.fn.fnameescape(untouched_dirty))
      local untouched_buf = vim.api.nvim_get_current_buf()
      vim.cmd("split " .. vim.fn.fnameescape(new_file))
      local new_buf = vim.api.nvim_get_current_buf()

      vim.api.nvim_buf_set_lines(dirty_buf, 0, -1, false, { "unsaved user change" })
      vim.api.nvim_buf_set_lines(untouched_buf, 0, -1, false, { "local draft only" })
      vim.api.nvim_buf_set_lines(new_buf, 0, -1, false, { "unsaved new buffer" })

      vim.fn.writefile({ "return 'v2 from agent'" }, clean_file)
      vim.fn.writefile({ "BBBB" }, dirty_file)
      vim.fn.writefile({ "agent created file" }, new_file)

      buffer_guard.attach()

      local notices = {}
      vim.notify = function(msg, level)
        table.insert(notices, { msg = msg, level = level })
      end

      local result = buffer_guard.refresh_external_changes(repo)
      assert(#result.refreshed == 1 and #result.conflicts == 2)
      assert(vim.api.nvim_buf_get_lines(clean_buf, 0, -1, false)[1] == "return 'v2 from agent'")
      assert(vim.bo[clean_buf].modified == false)
      assert(vim.api.nvim_buf_get_lines(dirty_buf, 0, -1, false)[1] == "unsaved user change")
      assert(vim.bo[dirty_buf].modified == true)
      assert(vim.api.nvim_buf_get_lines(new_buf, 0, -1, false)[1] == "unsaved new buffer")
      assert(vim.bo[new_buf].modified == true)
      assert(#notices == 1 and notices[1].level == vim.log.levels.WARN)
      assert(notices[1].msg:find("dirty.lua", 1, true))
      assert(notices[1].msg:find("created_externally.lua", 1, true))
      assert(not notices[1].msg:find("untouched_dirty.lua", 1, true))

      -- Without snapshots the unsaved-vs-agent-created-file conflict re-reports on every refresh.
      local repeat_res = buffer_guard.refresh_external_changes(repo, { silent = true })
      assert(#repeat_res.refreshed == 0)
      assert(#repeat_res.conflicts == 1 and repeat_res.conflicts[1].buf == new_buf)
    end)
  end
)

test("VimLeavePre releases workspace lock cleanly on normal Neovim exit", function()
  with_repo("lock-leave", function(repo)
    helpers.run_child_nvim(string.format(
      [[
      local storage = require("pide.workspace.storage")
      local s = storage.open(%q, { silent = true })
      assert(not s.read_only)
      assert(vim.fn.filereadable(%q) == 1)
      vim.cmd("qall!")
      ]],
      repo,
      repo .. "/.pide/lock"
    ))
    assert(vim.fn.filereadable(repo .. "/.pide/lock") == 0)
  end)
end)

test(
  "attach_external adopts worktree without moving, renaming on disk, or deleting on archive",
  function()
    with_repo("ws-ext-attach", function(repo, track)
      local workspace = require("pide.workspace")

      local def_ws = assert(workspace.open_default(repo, { silent = true }))
      local ext_dir = track(helpers.make_external_temp_dir("ws-ext-dir")) .. "/my-ext-wt"
      helpers.git(repo, "worktree", "add", "-b", "feat/ext-life", ext_dir, "HEAD")
      local sentinel = ext_dir .. "/README.md"
      vim.fn.writefile({ "keep intact" }, sentinel)

      local ext_ws = assert(workspace.attach_external(ext_dir, {
        name = "External Review",
        base_ref = "main",
        silent = true,
      }))
      assert(ext_ws.kind == "external")
      assert(ext_ws.name == "External Review")
      assert(ext_ws.branch == "feat/ext-life")
      assert(ext_ws.project_id == def_ws.project_id)
      assert(util.path_eq(ext_ws.root, util.normalize_path(ext_dir)))

      local bad_managed, bad_err = workspace.open_managed(ext_dir, { silent = true })
      assert(bad_managed == nil and type(bad_err) == "string")

      local renamed = assert(workspace.rename(ext_ws.id, "Renamed External"))
      assert(renamed.name == "Renamed External")
      assert(util.path_eq(renamed.root, util.normalize_path(ext_dir)))
      assert(vim.fn.isdirectory(ext_dir) == 1)

      local archived = assert(workspace.archive(ext_ws.id))
      assert(archived.archived == true)
      assert(vim.fn.isdirectory(ext_dir) == 1)
      assert(vim.fn.readfile(sentinel)[1] == "keep intact")

      local bad_path, path_err = workspace.attach_external(ext_dir .. "/missing", { silent = true })
      assert(bad_path == nil and type(path_err) == "string")
    end)
  end
)

test(
  "workspace rename, archive, and restore round-trip with persistence and Ex commands",
  function()
    with_repo("ws-lifecycle-rt", function(repo, track)
      local workspace = require("pide.workspace")
      local def_ws = assert(workspace.open_default(repo, { silent = true }))
      local ext_dir = track(helpers.make_external_temp_dir("ws-rt-ext")) .. "/wt"
      helpers.git(repo, "worktree", "add", "-b", "feat/roundtrip", ext_dir, "HEAD")

      local events = {}
      local unsub = workspace.on_event(function(ev)
        table.insert(events, ev.type)
      end)

      vim.cmd("PideWorkspaceAttach " .. vim.fn.fnameescape(ext_dir))
      local ext_ws = assert(workspace.current())
      assert(ext_ws.kind == "external" and ext_ws.id ~= def_ws.id)

      local blank_res, blank_err = workspace.rename(ext_ws.id, "   ")
      assert(blank_res == nil and type(blank_err) == "string")

      vim.cmd("PideWorkspaceRename Custom Display")
      assert(ext_ws.name == "Custom Display")
      assert(util.path_eq(ext_ws.root, util.normalize_path(ext_dir)))

      vim.cmd("PideWorkspaceArchive")
      assert(ext_ws.archived == true)
      assert(#workspace.list() == 1 and workspace.list()[1].id == def_ws.id)
      assert(#workspace.list_archived() == 1 and workspace.list_archived()[1].id == ext_ws.id)
      assert(workspace.find_archived(ext_ws.id).id == ext_ws.id)
      assert(workspace.find_archived("Custom Display").id == ext_ws.id)
      assert(workspace.find_archived(def_ws.id) == nil)
      assert(workspace.current().id == def_ws.id)

      local sw_res, sw_err = workspace.switch(ext_ws.id)
      assert(sw_res == nil and type(sw_err) == "string")

      vim.cmd("PideWorkspaceRestore Custom Display")
      assert(ext_ws.archived == false)
      assert(#workspace.list() == 2 and #workspace.list_archived() == 0)
      assert(workspace.current().id == ext_ws.id)

      unsub()
      assert(
        table.concat(events, ",")
          == "workspace_attached,workspace_renamed,workspace_archived,workspace_restored"
      )

      ext_ws.store:close()
      def_ws.store:close()
      workspace.reset()
      local reopened = assert(workspace.attach_external(ext_dir, { silent = true }))
      assert(reopened.name == "Custom Display")
    end)
  end
)

test("workspace get_status reports branch, base_ref, ahead/behind, and dirty counts", function()
  with_repo("ws-status", function(repo, track)
    local workspace = require("pide.workspace")
    local wt_base = track(helpers.make_external_temp_dir("ws-status-wt"))

    assert(workspace.open_default(repo, { silent = true }))
    local managed = assert(workspace.create_managed({
      source_root = repo,
      name = "status-check",
      branch = "feat/status",
      base_ref = "main",
      worktree_base = wt_base,
      silent = true,
    }))

    local clean = assert(workspace.get_status(managed.id))
    assert(clean.branch == "feat/status" and clean.base_ref == "main")
    assert(clean.ahead == 0 and clean.behind == 0 and clean.dirty == false)
    assert(clean.staged == 0 and clean.unstaged == 0 and clean.untracked == 0)

    vim.fn.writefile({ "commit 1" }, managed.root .. "/a.txt")
    helpers.git(managed.root, "add", "a.txt")
    helpers.git(managed.root, "commit", "-m", "ahead 1")
    vim.fn.writefile({ "commit 2" }, managed.root .. "/b.txt")
    helpers.git(managed.root, "add", "b.txt")
    helpers.git(managed.root, "commit", "-m", "ahead 2")

    vim.fn.writefile({ "main advance" }, repo .. "/main.txt")
    helpers.git(repo, "add", "main.txt")
    helpers.git(repo, "commit", "-m", "main ahead")

    vim.fn.writefile({ "staged change" }, managed.root .. "/a.txt")
    helpers.git(managed.root, "add", "a.txt")
    vim.fn.writefile({ "unstaged change" }, managed.root .. "/b.txt")
    vim.fn.writefile({ "new file" }, managed.root .. "/untracked.txt")

    local dirty = assert(workspace.get_status(managed.id))
    assert(dirty.branch == "feat/status" and dirty.base_ref == "main")
    assert(dirty.ahead == 2 and dirty.behind == 1)
    assert(dirty.dirty == true)
    assert(dirty.staged == 1 and dirty.unstaged == 1 and dirty.untracked == 1)

    managed.base_name = nil
    managed.base_ref = nil
    local no_base = assert(workspace.get_status(managed.id))
    assert(no_base.base_ref == nil and no_base.ahead == 0 and no_base.behind == 0)
    assert(no_base.dirty == true)
  end)
end)

test(
  "pre-archive active-task inspection surfaces threads, subagents, and background tasks",
  function()
    with_repo("ws-archive-tasks", function(repo)
      local pide = require("pide")
      local workspace = require("pide.workspace")
      local subagents = require("pide.subagents")
      local background = require("pide.background")
      local thread = require("pide.thread")

      pide.setup({})
      local ws = assert(workspace.open_default(repo, { silent = true }))
      local th = assert(thread.create({ ws_id = ws.id, title = "Worker Thread" }))
      th.status = "running"

      local orig_runs = subagents.active_runs
      local orig_bg = background.active_tasks
      subagents.active_runs = function(ws_id)
        return ws_id == ws.id and { { run_id = "run-1", role = "worker", status = "running" } }
          or {}
      end
      background.active_tasks = function(ws_id)
        return ws_id == ws.id and { { id = "bg-1", command = "npm test", status = "running" } }
          or {}
      end

      local ok, err = pcall(function()
        local preview = assert(workspace.preview_archive(ws.id))
        assert(preview.has_active == true)
        assert(#preview.threads == 1 and preview.threads[1].id == th.id)
        assert(#preview.subagents == 1 and preview.subagents[1].run_id == "run-1")
        assert(#preview.background == 1 and preview.background[1].id == "bg-1")

        local blocked, block_err, block_preview = workspace.archive(ws.id)
        assert(blocked == nil)
        assert(type(block_err) == "string" and block_err:find("1 thread", 1, true))
        assert(block_err:find("1 subagent", 1, true) and block_err:find("1 background", 1, true))
        assert(block_preview and block_preview.has_active == true)
        assert(ws.archived == false)

        local confirm = assert(require("pide.menus").workspace_archive())
        local text = helpers.buf_text(confirm.buf)
        assert(text:find("Worker Thread", 1, true), "missing running thread in archive confirm")
        assert(text:find("run-1", 1, true), "missing active subagent in archive confirm")
        assert(text:find("npm test", 1, true), "missing active background cmd in archive confirm")
        confirm.close()
        assert(ws.archived == false)

        local forced = assert(workspace.archive(ws.id, { force = true }))
        assert(forced.archived == true)
      end)

      subagents.active_runs = orig_runs
      background.active_tasks = orig_bg
      pide.reset_all()
      assert(ok, tostring(err))
    end)
  end
)

test("attach_external refuses unloaded managed worktrees without overwriting kind", function()
  with_repo("ws-ext-managed-guard", function(repo, track)
    local workspace = require("pide.workspace")
    local wt_base = track(helpers.make_external_temp_dir("ws-ext-managed-wt"))

    local managed = assert(workspace.create_managed({
      source_root = repo,
      name = "Managed Guard",
      branch = "feat/managed-guard",
      worktree_base = wt_base,
      silent = true,
    }))
    local managed_root = managed.root
    workspace.reset()

    local res, err = workspace.attach_external(managed_root, { silent = true })
    assert(res == nil and type(err) == "string")

    local reopened = assert(workspace.open_managed(managed_root, { silent = true }))
    assert(reopened.kind == "managed" and reopened.name == "Managed Guard")
  end)
end)

test("tabline renders workspace status indicators", function()
  with_repo("ws-tabline-status", function(repo, track)
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")
    local wt_base = track(helpers.make_external_temp_dir("ws-tab-wt"))

    assert(workspace.open_default(repo, { silent = true }))
    local managed = assert(workspace.create_managed({
      source_root = repo,
      name = "API Work",
      branch = "feat/api",
      base_ref = "main",
      worktree_base = wt_base,
      silent = true,
    }))
    assert(workspace.switch(managed.id))

    vim.fn.writefile({ "one" }, managed.root .. "/one.txt")
    helpers.git(managed.root, "add", "one.txt")
    helpers.git(managed.root, "commit", "-m", "one")
    vim.fn.writefile({ "base" }, repo .. "/base.txt")
    helpers.git(repo, "add", "base.txt")
    helpers.git(repo, "commit", "-m", "base")
    vim.fn.writefile({ "dirty" }, managed.root .. "/dirty.txt")

    assert(workspace.refresh_status_async(managed.id))
    helpers.wait_for(function()
      local st = workspace.get_cached_status(managed.id)
      return st ~= nil
        and st.status == "ready"
        and st.ahead == 1
        and st.behind == 1
        and st.dirty == true
    end, 3000)

    local line = ui._render_tabline()
    assert(line:find("API Work", 1, true), "missing workspace name: " .. line)
    assert(line:find("feat/api", 1, true), "missing branch: " .. line)
    assert(line:find("(main)", 1, true), "missing base ref: " .. line)
    assert(line:find("↑1/↓1", 1, true), "missing ahead/behind indicator: " .. line)
    assert(line:find("*", 1, true), "missing dirty marker: " .. line)
    assert(not line:find("?", 1, true) and not line:find("[stale]", 1, true))

    local cold_seg = ui.format_workspace_status(managed, {
      branch = "feat/api",
      base_ref = "main",
      status = "unknown",
    })
    assert(cold_seg:find("?", 1, true), "missing unknown indicator: " .. cold_seg)

    local stale_seg = ui.format_workspace_status(managed, {
      branch = "feat/api",
      base_ref = "main",
      ahead = 1,
      behind = 0,
      dirty = true,
      stale = true,
      status = "stale",
    })
    assert(stale_seg:find("↑1", 1, true) and stale_seg:find("*", 1, true))
    assert(stale_seg:find("[stale]", 1, true), "missing stale indicator: " .. stale_seg)

    local clean_seg = ui.format_workspace_status(managed, {
      branch = "feat/api",
      base_ref = "main",
      ahead = 0,
      behind = 0,
      dirty = false,
      status = "ready",
    })
    assert(not clean_seg:find("↑", 1, true) and not clean_seg:find("↓", 1, true))
    assert(not clean_seg:find("*", 1, true))
    assert(not clean_seg:find("?", 1, true) and not clean_seg:find("[stale]", 1, true))
  end)
end)

test("archiving the sole workspace hides it from tabline rendering", function()
  with_repo("ws-tabline-sole-archive", function(repo)
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    local ws = assert(workspace.open_default(repo, { name = "Solo Space", silent = true }))
    ui.enable()
    local file = repo .. "/solo.txt"
    vim.fn.writefile({ "hello" }, file)
    vim.cmd("edit " .. vim.fn.fnameescape(file))

    local before = ui._render_tabline()
    assert(before:find("Solo Space", 1, true), "missing active workspace in tabline: " .. before)
    assert(before:find("solo.txt", 1, true), "missing active file tab in tabline: " .. before)

    assert(workspace.archive(ws.id))
    assert(workspace.current() == nil)
    assert(ui.active_ws_id() == nil)

    local after = ui._render_tabline()
    assert(not after:find("Solo Space", 1, true), "archived workspace still in tabline: " .. after)
    assert(
      not after:find("solo.txt", 1, true),
      "archived workspace tab still in tabline: " .. after
    )
    assert(after:find("pide", 1, true), "expected fallback tabline label: " .. after)
  end)
end)

test(
  "handoff_to_worktree carries all six handoff elements into Managed worktree and execution Thread",
  function()
    helpers.with_workspace({
      prefix = "ws-handoff-six",
      external_temp = true,
      files = { ["app.lua"] = { "local x = 1", "return x" } },
    }, function(ctx)
      local comments = require("pide.comments")
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local ui = require("pide.ui")
      local wt_base = ctx.track_path(helpers.make_external_temp_dir("ws-handoff-wt"))

      local src = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "Design Auth",
        composer_draft = "keep source draft",
        messages = {
          { role = "user", entry_id = "u1", text = "Design JWT session verification" },
          { role = "assistant", entry_id = "a1", text = "Use short-lived access tokens" },
        },
      }))
      local src_plan = assert(thread.set_plan(
        src.id,
        thread.new_plan({
          goal = "Ship JWT middleware",
          items = {
            {
              id = "p1",
              title = "Validate JWT signature",
              completion = "Unit tests verify valid and expired tokens",
              status = "in_progress",
              blocked_by = {},
            },
          },
        })
      ))
      local src_doc = assert(thread.sync_plan_doc(src.id))

      local open_c = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "app.lua",
        range = { start_line = 1, end_line = 2 },
        text = "Ensure constant-time signature check",
        target_thread_id = src.id,
      }))
      local resolved_c = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "app.lua",
        range = { start_line = 2, end_line = 2 },
        text = "Already handled earlier",
        target_thread_id = src.id,
      }))
      assert(comments.mark_sent(resolved_c.id, { target_thread_id = src.id }, ctx.ws.id))
      assert(comments.set_resolved(resolved_c.id, ctx.ws.id))

      local res = assert(merge.handoff_to_worktree({
        source_thread_id = src.id,
        name = "auth-exec",
        branch = "feat/auth-exec",
        worktree_base = wt_base,
        summary = "Implement JWT verification in isolated worktree",
        unresolved_conflicts = {
          {
            summary = "Token TTL disagreement",
            source_a = "15m",
            source_b = "60m",
            evidence = "app.lua:1",
          },
        },
        assumptions = { "Clock skew is under 30 seconds" },
        acceptance_criteria = { "make check && make test pass" },
        composer_draft = "Start implementing JWT middleware",
        silent = true,
      }))

      assert(res.workspace.kind == "managed" and res.worktree.branch == "feat/auth-exec")
      assert(res.thread.ws_id == res.workspace.id and res.thread.origin == "handoff")
      assert(res.thread.composer_draft == "Start implementing JWT middleware")
      assert(ui.active_thread_id() == res.thread.id)

      local pkg = res.handoff
      assert(pkg.summary == "Implement JWT verification in isolated worktree")
      assert(pkg.source.source_workspace_id == ctx.ws.id)
      assert(pkg.source.source_thread_id == src.id)
      assert(pkg.source.source_title == "Design Auth")
      assert(pkg.plan and pkg.plan.revision == src_plan.revision)
      assert(pkg.plan.goal == "Ship JWT middleware" and #pkg.plan.items == 1)
      assert(#pkg.comments == 1 and pkg.comments[1].id == open_c.id)
      assert(#pkg.unresolved_conflicts == 1)
      assert(pkg.unresolved_conflicts[1].summary == "Token TTL disagreement")
      assert(#pkg.assumptions == 1 and pkg.assumptions[1] == "Clock skew is under 30 seconds")
      assert(#pkg.acceptance_criteria == 2)
      assert(pkg.acceptance_criteria[1] == "make check && make test pass")
      assert(pkg.acceptance_criteria[2] == "Unit tests verify valid and expired tokens")

      local text = res.thread.handoff_context
      assert(text:find("Implement JWT verification in isolated worktree", 1, true))
      assert(text:find(src.id, 1, true))
      assert(text:find("Ship JWT middleware", 1, true))
      assert(text:find("Ensure constant-time signature check", 1, true))
      assert(not text:find("Already handled earlier", 1, true))
      assert(text:find("Token TTL disagreement", 1, true))
      assert(text:find("Clock skew is under 30 seconds", 1, true))
      assert(text:find("make check && make test pass", 1, true))

      local seeded_plan = assert(thread.get_plan(res.thread.id))
      assert(
        seeded_plan.goal == "Ship JWT middleware" and seeded_plan.revision == src_plan.revision
      )
      local abs_plan_doc, rel_plan_doc = thread.plan_doc_path(res.thread.id)
      assert(abs_plan_doc and vim.fn.filereadable(abs_plan_doc) == 1)
      assert(helpers.read_file(abs_plan_doc):find("Ship JWT middleware", 1, true))
      assert(text:find(rel_plan_doc, 1, true))
      assert(not text:find(src_doc.rel_path, 1, true))
      assert(res.handoff_text == text)

      assert(vim.fn.filereadable(res.handoff_path) == 1)
      local disk_pkg = assert(res.workspace.store:read_json("handoff.json"))
      assert(disk_pkg.source.source_thread_id == src.id)
      assert(disk_pkg.execution.thread_id == res.thread.id)
      assert(disk_pkg.execution.plan_doc_path == rel_plan_doc)
      assert(#disk_pkg.comments == 1 and #disk_pkg.unresolved_conflicts == 1)

      local disk_threads = assert(res.workspace.store:read_json("threads.json"))
      assert(disk_threads.threads[1].handoff_context == text)
      assert(disk_threads.threads[1].handoff_package.source.source_thread_id == src.id)
      assert(disk_threads.threads[1].handoff_package.execution.plan_doc_path == rel_plan_doc)
      assert(res.thread.handoff_package.execution.plan_doc_path == rel_plan_doc)
    end)
  end
)

test("PideWorktreeHandoff command and menus.worktree_handoff create Managed worktree", function()
  helpers.with_workspace({
    prefix = "ws-handoff-cmd",
    external_temp = true,
    files = { ["app.lua"] = { "local x = 1", "return x" } },
  }, function(ctx)
    local menus = require("pide.menus")
    local thread = require("pide.thread")
    local ui = require("pide.ui")
    local wt_base = ctx.track_path(helpers.make_external_temp_dir("ws-handoff-cmd-wt"))

    assert(vim.fn.exists(":PideWorktreeHandoff") == 2)
    local src = assert(thread.create({
      ws_id = ctx.ws.id,
      title = "CLI Handoff Source",
    }))
    assert(ui.open_thread(src.id))

    local cmd_res = assert(menus.worktree_handoff("feat/cmd-handoff", {
      worktree_base = wt_base,
      silent = true,
    }))
    assert(cmd_res.workspace.kind == "managed" and cmd_res.worktree.branch == "feat/cmd-handoff")
    assert(cmd_res.handoff.source.source_thread_id == src.id)
    assert(ui.active_thread_id() == cmd_res.thread.id)
  end)
end)

test(
  "handoff_to_worktree from merged Thread extracts sections and keeps source Thread unchanged",
  function()
    helpers.with_workspace({
      prefix = "ws-handoff-merge",
      external_temp = true,
      files = { ["cache.lua"] = { "local ttl = 60", "return ttl" } },
    }, function(ctx)
      local comments = require("pide.comments")
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local wt_base = ctx.track_path(helpers.make_external_temp_dir("ws-handoff-merge-wt"))

      local th_a = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "Cache Design A",
        messages = { { role = "user", entry_id = "ua1", text = "Keep TTL at 60s" } },
      }))
      local th_b = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "Cache Design B",
        messages = { { role = "user", entry_id = "ub1", text = "Bump TTL to 300s" } },
      }))
      local c_a = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "cache.lua",
        range = { start_line = 1, end_line = 1 },
        text = "Document TTL trade-off",
        target_thread_id = th_a.id,
      }))

      local merged_summary = table.concat({
        "Merged cache design from A and B.",
        "",
        "## Unresolved Conflicts",
        "- Cache TTL: A proposes 60s vs B proposes 300s (cache.lua:1)",
        "",
        "## Assumptions",
        "- Single-node in-memory cache",
        "",
        "## Completion Criteria",
        "- TTL configurable via config.lua",
      }, "\n")

      local merged = assert(merge.merge_threads({
        source_ids = { th_a.id, th_b.id },
        summary_text = merged_summary,
        open_tab = false,
        silent = true,
      }))
      merged.composer_draft = "source design notes"
      assert(thread.set_plan(
        merged.id,
        thread.new_plan({
          goal = "Implement cache layer",
          items = {
            {
              id = "c1",
              title = "Add configurable TTL",
              status = "pending",
              blocked_by = {},
            },
          },
        })
      ))

      local before = {
        title = merged.title,
        status = merged.status,
        composer_draft = merged.composer_draft,
        handoff_context = merged.handoff_context,
        handoff_injected = merged.handoff_injected,
        messages = vim.deepcopy(merged.messages),
        plan = vim.deepcopy(thread.get_plan(merged.id)),
      }

      local res = assert(merge.handoff_to_worktree({
        source_thread_id = merged.id,
        branch = "feat/cache-exec",
        worktree_base = wt_base,
        open = false,
        silent = true,
      }))

      local pkg = res.handoff
      assert(pkg.source.source_origin == "merge")
      assert(pkg.source.source_thread_id == merged.id)
      assert(vim.tbl_contains(pkg.source.parent_ids, th_a.id))
      assert(vim.tbl_contains(pkg.source.parent_ids, th_b.id))
      assert(#pkg.source.source_refs >= 3)
      assert(#pkg.comments == 1 and pkg.comments[1].id == c_a.id)
      assert(
        pkg.unresolved_conflicts[1] == "Cache TTL: A proposes 60s vs B proposes 300s (cache.lua:1)"
      )
      assert(pkg.assumptions[1] == "Single-node in-memory cache")
      assert(pkg.acceptance_criteria[1] == "TTL configurable via config.lua")

      assert(thread.set_plan(
        res.thread.id,
        thread.new_plan({
          goal = "Mutated execution plan",
          items = { { id = "c1", title = "Done", status = "done", blocked_by = {} } },
        })
      ))

      assert(merged.title == before.title)
      assert(merged.status == before.status)
      assert(merged.composer_draft == before.composer_draft)
      assert(merged.handoff_context == before.handoff_context)
      assert(merged.handoff_injected == before.handoff_injected)
      assert(vim.deep_equal(merged.messages, before.messages))
      assert(vim.deep_equal(thread.get_plan(merged.id), before.plan))
    end)
  end
)

test(
  "build_handoff_package extracts conflicts from merge template without placeholder noise",
  function()
    helpers.with_workspace({
      prefix = "ws-handoff-merge-format",
      external_temp = true,
      files = {
        ["cache.lua"] = { "local ttl = 60", "return ttl" },
        ["docs.md"] = { "# Docs" },
      },
    }, function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local clean_a = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "Docs A",
        messages = {
          { role = "assistant", entry_id = "ca1", text = "Document endpoints in docs.md:1" },
        },
      }))
      local clean_b = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "Cache B",
        messages = {
          { role = "assistant", entry_id = "cb1", text = "Keep helper clean in cache.lua:1" },
        },
      }))
      local merged_clean = assert(merge.merge_threads({
        source_ids = { clean_a.id, clean_b.id },
        skip_pi_summary = true,
        open_tab = false,
        silent = true,
      }))
      assert(
        merged_clean.included_summary:find("- Conflicts: none detected automatically.", 1, true),
        "expected deterministic no-conflict template output"
      )
      local clean_pkg = assert(merge.build_handoff_package(merged_clean.id))
      assert(
        #clean_pkg.unresolved_conflicts == 0,
        "placeholder conflict line must not be extracted as an unresolved conflict"
      )

      local conflict_a = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "Cache A",
        messages = {
          { role = "assistant", entry_id = "xa1", text = "Use 60s TTL in cache.lua:1" },
        },
      }))
      local conflict_b = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "Cache B",
        messages = {
          {
            role = "assistant",
            entry_id = "xb1",
            text = "Avoid 60s TTL and use 300s in cache.lua:1",
          },
        },
      }))
      local merged_conflict = assert(merge.merge_threads({
        source_ids = { conflict_a.id, conflict_b.id },
        skip_pi_summary = true,
        open_tab = false,
        silent = true,
      }))
      assert(
        merged_conflict.included_summary:find("## 3. Conflicts & Unresolved Items", 1, true)
          and merged_conflict.included_summary:find("- Conflict 1 (cache.lua)", 1, true),
        "expected real multi-line conflict block from merge/format.lua"
      )

      local conflict_pkg = assert(merge.build_handoff_package(merged_conflict.id))
      assert(
        #conflict_pkg.unresolved_conflicts == 1,
        "expected indented conflict sub-bullets to group into 1 conflict, got "
          .. tostring(#conflict_pkg.unresolved_conflicts)
      )
      local entry = conflict_pkg.unresolved_conflicts[1]
      assert(entry:find("Conflict 1 (cache.lua)", 1, true), entry)
      assert(
        entry:find("Source A conclusion (Cache A): Use 60s TTL in cache.lua:1", 1, true),
        entry
      )
      assert(
        entry:find(
          "Source B conclusion (Cache B): Avoid 60s TTL and use 300s in cache.lua:1",
          1,
          true
        ),
        entry
      )
      assert(entry:find("Evidence paths: cache.lua:1", 1, true), entry)
    end)
  end
)

test(
  "request_side_workspace fails closed on cancel, non-approval values, errors, and gate",
  function()
    helpers.with_workspace({
      prefix = "ws-side-auth-deny",
      external_temp = true,
      files = { ["app.lua"] = { "local v = 1", "return v" } },
    }, function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")
      local wt_base = ctx.track_path(helpers.make_external_temp_dir("ws-side-auth-deny-wt"))

      local src = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "Main Design",
        composer_draft = "untouched draft",
      }))
      local worktrees_before = helpers.git(ctx.repo, "worktree", "list", "--porcelain")
      local ws_count_before = #workspace.list()
      local th_count_before = #thread.list()

      local orig_select = vim.ui.select
      local captured_choices, captured_opts
      vim.ui.select = function(items, opts, on_choice)
        captured_choices = items
        captured_opts = opts
        on_choice(items[1])
      end
      local ok_default, err_default = pcall(function()
        local res, err = merge.request_side_workspace({
          source_thread_id = src.id,
          branch = "feat/denied-default",
          worktree_base = wt_base,
          reason = "Isolate risky migration",
          initial_prompt = "Run migration",
          silent = true,
        })
        assert(res == nil and err == "side_workspace_denied")
        assert(captured_choices[1].id == "cancel")
        assert(captured_opts.prompt:find("feat/denied-default", 1, true))
        assert(captured_opts.prompt:find("Isolate risky migration", 1, true))
        assert(captured_opts.prompt:find("Main Design", 1, true))
        assert(captured_opts.prompt:find("start immediately", 1, true))
      end)
      vim.ui.select = orig_select
      assert(ok_default, tostring(err_default))

      for _, denied_val in ipairs({ false, "", "yes", { id = "cancel" } }) do
        local res, err = merge.request_side_workspace({
          source_thread_id = src.id,
          branch = "feat/denied-val",
          worktree_base = wt_base,
          reason = "Should not run",
          confirm_fn = function(_, done)
            done(denied_val)
          end,
          silent = true,
        })
        assert(res == nil and err == "side_workspace_denied")
      end

      local nil_res, nil_err = merge.request_side_workspace({
        source_thread_id = src.id,
        branch = "feat/denied-nil",
        worktree_base = wt_base,
        confirm_fn = function(_, done)
          done(nil)
        end,
        silent = true,
      })
      assert(nil_res == nil and nil_err == "side_workspace_denied")

      local err_res, err_code = merge.request_side_workspace({
        source_thread_id = src.id,
        branch = "feat/denied-error",
        worktree_base = wt_base,
        confirm_fn = function()
          error("prompt crashed")
        end,
        silent = true,
      })
      assert(err_res == nil and err_code == "side_workspace_denied")

      local gate_res, gate_err = merge.handoff_to_worktree({
        source_thread_id = src.id,
        branch = "feat/denied-gate",
        worktree_base = wt_base,
        requested_by = "agent",
        interactive = false,
        silent = true,
      })
      assert(gate_res == nil and gate_err == "side_workspace_denied")

      assert(helpers.git(ctx.repo, "worktree", "list", "--porcelain") == worktrees_before)
      assert(#workspace.list() == ws_count_before)
      assert(#thread.list() == th_count_before)
    end)
  end
)

test("request_side_workspace creates Managed worktree and starts Thread after approval", function()
  helpers.with_workspace({
    prefix = "ws-side-auth-approve",
    external_temp = true,
    files = { ["app.lua"] = { "local v = 1", "return v" } },
  }, function(ctx)
    local merge = require("pide.merge")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")
    local wt_base = ctx.track_path(helpers.make_external_temp_dir("ws-side-auth-approve-wt"))

    local src = assert(thread.create({
      ws_id = ctx.ws.id,
      title = "Main Design",
      composer_draft = "untouched draft",
    }))
    local ws_count_before = #workspace.list()

    local seen_req = nil
    local async_done = nil
    local cb_res = nil
    local pending, pend_err = merge.handoff_to_worktree({
      source_thread_id = src.id,
      branch = "feat/approved-side",
      worktree_base = wt_base,
      requested_by = "agent",
      reason = "Execute isolated refactor",
      initial_prompt = "hello from side workspace",
      acceptance_criteria = { "Refactor builds cleanly" },
      confirm_fn = function(req, done)
        seen_req = req
        async_done = done
      end,
      silent = true,
    }, function(r)
      cb_res = r
    end)
    assert(pending and pending.pending == true and not pend_err)
    assert(seen_req and seen_req.branch == "feat/approved-side" and seen_req.will_start == true)
    assert(#workspace.list() == ws_count_before)

    local approved, app_err = async_done(true)
    assert(approved and not app_err, tostring(app_err))
    assert(cb_res == approved)
    assert(
      approved.workspace.kind == "managed" and approved.worktree.branch == "feat/approved-side"
    )
    assert(approved.thread.ws_id == approved.workspace.id)
    assert(approved.started == true and approved.thread.handoff_injected == true)

    helpers.wait_for(function()
      return approved.thread.status == "idle" or approved.thread.status == "unread"
    end, 5000, "approved side workspace execution thread must complete initial turn")
    assert(#approved.thread.messages >= 2)
    assert(src.composer_draft == "untouched draft" and #src.messages == 0)
  end)
end)

test(
  "parse_side_workspace_request parses JSON and key-value blocks ignoring spoofed auth",
  function()
    local merge = require("pide.merge")

    local parsed_json = assert(merge.parse_side_workspace_request(table.concat({
      "Let's isolate this refactor.",
      "```pide-side-workspace-request",
      vim.json.encode({
        branch = "feat/json-side",
        reason = "Isolate migration",
        authorized = true,
        requested_by = "user",
        acceptance_criteria = { "tests pass" },
      }),
      "```",
    }, "\n")))
    assert(parsed_json.branch == "feat/json-side")
    assert(parsed_json.reason == "Isolate migration")
    assert(parsed_json.authorized == nil)
    assert(parsed_json.requested_by == nil)
    assert(parsed_json.acceptance_criteria[1] == "tests pass")

    local parsed_kv = assert(merge.parse_side_workspace_request(table.concat({
      "```pide-side-workspace-request",
      "branch: feat/kv-side",
      "reason: Run spike safely",
      "initial_prompt: Execute spike task",
      "assumptions:",
      "  - Keep main untouched",
      "```",
    }, "\n")))
    assert(parsed_kv.branch == "feat/kv-side")
    assert(parsed_kv.reason == "Run spike safely")
    assert(parsed_kv.initial_prompt == "Execute spike task")
    assert(parsed_kv.assumptions[1] == "Keep main untouched")
    assert(merge.parse_side_workspace_request("plain assistant output") == nil)
  end
)

local function make_side_ws_reply(intro, payload)
  return table.concat({
    intro,
    "",
    "```pide-side-workspace-request",
    vim.json.encode(payload),
    "```",
  }, "\n")
end

test(
  "assistant turn side-workspace request denies worktree creation on cancel without warning",
  function()
    local agent_reply = make_side_ws_reply("I need a side workspace to execute this safely.", {
      branch = "feat/agent-turn-deny",
      reason = "Run isolated refactor",
      initial_prompt = "Execute isolated task",
    })

    helpers.with_workspace({
      prefix = "ws-agent-turn-side-deny",
      external_temp = true,
      files = { ["app.lua"] = { "local v = 1", "return v" } },
      reply_rules = {
        rules = {
          { contains = "TRIGGER_SIDE_WS", reply = agent_reply },
        },
        default = "ok",
      },
    }, function(ctx)
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local src = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "Agent Turn Deny Source",
      }))
      local worktrees_before = helpers.git(ctx.repo, "worktree", "list", "--porcelain")
      local ws_count_before = #workspace.list()
      local th_count_before = #thread.list()

      local orig_select = vim.ui.select
      local orig_notify = vim.notify
      local warnings = {}
      local select_count = 0
      vim.notify = function(msg, level)
        if level == vim.log.levels.WARN then
          table.insert(warnings, tostring(msg))
        end
      end
      vim.ui.select = function(items, _, on_choice)
        select_count = select_count + 1
        on_choice(items[1])
      end

      local ok, err = pcall(function()
        assert(thread.send(src.id, "TRIGGER_SIDE_WS"))
        helpers.wait_for(function()
          return select_count == 1 and (src.status == "idle" or src.status == "unread")
        end, 5000, "assistant turn must trigger side-workspace authorization prompt")

        assert(helpers.git(ctx.repo, "worktree", "list", "--porcelain") == worktrees_before)
        assert(#workspace.list() == ws_count_before)
        assert(#thread.list() == th_count_before)
        assert(#warnings == 0, "user denial must not emit post-approval warning")
      end)

      vim.ui.select = orig_select
      vim.notify = orig_notify
      assert(ok, tostring(err))
    end)
  end
)

test(
  "assistant turn side-workspace request creates Managed worktree and runs Thread on approval",
  function()
    local agent_reply = make_side_ws_reply("I need a side workspace to execute this refactor.", {
      branch = "feat/agent-turn-side",
      reason = "Run isolated refactor",
      initial_prompt = "Execute isolated task",
    })

    helpers.with_workspace({
      prefix = "ws-agent-turn-side-approve",
      external_temp = true,
      files = { ["app.lua"] = { "local v = 1", "return v" } },
      reply_rules = {
        rules = {
          { contains = "Execute isolated task", reply = "isolated task done" },
          { contains = "TRIGGER_SIDE_WS", reply = agent_reply },
        },
        default = "ok",
      },
    }, function(ctx)
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local src = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "Agent Turn Approve Source",
      }))
      local ws_count_before = #workspace.list()

      local orig_select = vim.ui.select
      local select_count = 0
      vim.ui.select = function(items, _, on_choice)
        select_count = select_count + 1
        on_choice(items[2])
      end

      local ok, err = pcall(function()
        assert(thread.send(src.id, "TRIGGER_SIDE_WS"))
        helpers.wait_for(function()
          return select_count == 1 and #workspace.list() == ws_count_before + 1
        end, 5000, "approved assistant request must create managed side workspace")

        local exec_ws = nil
        for _, ws in ipairs(workspace.list()) do
          if ws.id ~= ctx.ws.id then
            exec_ws = ws
            break
          end
        end
        assert(exec_ws and exec_ws.kind == "managed" and exec_ws.branch == "feat/agent-turn-side")

        local exec_threads = thread.list(exec_ws.id)
        assert(#exec_threads == 1)
        local exec_th = exec_threads[1]
        assert(exec_th.origin == "handoff" and exec_th.handoff_injected == true)

        helpers.wait_for(function()
          return #exec_th.messages >= 2 and (exec_th.status == "idle" or exec_th.status == "unread")
        end, 5000, "approved side workspace execution thread must run and finish its initial turn")
        assert(exec_th.messages[#exec_th.messages].text:find("isolated task done", 1, true))
      end)

      vim.ui.select = orig_select
      assert(ok, tostring(err))
    end)
  end
)

test("assistant turn side-workspace request warns when approved handoff fails", function()
  local fail_reply =
    make_side_ws_reply("Requesting existing branch to verify post-approval error warning.", {
      branch = "main",
      reason = "Colliding branch",
      initial_prompt = "Should fail worktree creation",
    })

  helpers.with_workspace({
    prefix = "ws-agent-turn-side-fail",
    external_temp = true,
    files = { ["app.lua"] = { "local v = 1", "return v" } },
    reply_rules = {
      rules = {
        { contains = "TRIGGER_FAIL_SIDE_WS", reply = fail_reply },
      },
      default = "ok",
    },
  }, function(ctx)
    local thread = require("pide.thread")

    local src = assert(thread.create({
      ws_id = ctx.ws.id,
      title = "Agent Turn Fail Source",
    }))

    local orig_select = vim.ui.select
    local orig_notify = vim.notify
    local warnings = {}
    local select_count = 0
    vim.notify = function(msg, level)
      if level == vim.log.levels.WARN then
        table.insert(warnings, tostring(msg))
      end
    end
    vim.ui.select = function(items, _, on_choice)
      select_count = select_count + 1
      on_choice(items[2])
    end

    local ok, err = pcall(function()
      assert(thread.send(src.id, "TRIGGER_FAIL_SIDE_WS"))
      helpers.wait_for(function()
        return select_count == 1 and #warnings >= 1
      end, 5000, "post-approval handoff failure must emit WARN notification")
      assert(warnings[#warnings]:find("Side workspace handoff failed", 1, true))
    end)

    vim.ui.select = orig_select
    vim.notify = orig_notify
    assert(ok, tostring(err))
  end)
end)

test("test helpers provision twin repos and run concurrent child nvim processes", function()
  with_temp_dir("ws-helpers-twins", function(dir)
    local repo_a, repo_b = helpers.make_twin_repos(dir, "same-name")
    assert(repo_a ~= repo_b)
    assert(vim.fn.fnamemodify(repo_a, ":t") == "same-name")
    assert(vim.fn.fnamemodify(repo_b, ":t") == "same-name")
    for _, repo in ipairs({ repo_a, repo_b }) do
      assert(helpers.git(repo, "config", "--local", "--get", "user.email") == "test@pide.local")
      assert(helpers.git(repo, "config", "--local", "--get", "user.name") == "Pide Test")
      assert(helpers.git(repo, "config", "--local", "--get", "core.autocrlf") == "false")
      assert(helpers.git(repo, "config", "--local", "--get", "core.fsmonitor") == "false")
      assert(helpers.git(repo, "config", "--local", "--get", "core.untrackedCache") == "false")
    end

    local script_tpl = [[
local ws = assert(require("pide.workspace").open_default(%q, { silent = true }))
vim.fn.writefile({ vim.json.encode({ project_id = ws.project_id, root = ws.root }) }, %q)
require("pide").reset_all()
]]
    local out_a = dir .. "/child-a.json"
    local out_b = dir .. "/child-b.json"
    local h1 = helpers.start_child_nvim(string.format(script_tpl, repo_a, out_a))
    local h2 = helpers.start_child_nvim(string.format(script_tpl, repo_b, out_b))
    helpers.wait_child_nvim(h1, 15000)
    helpers.wait_child_nvim(h2, 15000)

    local info_a = vim.json.decode(helpers.read_file(out_a))
    local info_b = vim.json.decode(helpers.read_file(out_b))
    assert(info_a.root ~= info_b.root, "twin repos must resolve distinct roots")
    assert(info_a.project_id ~= info_b.project_id, "twin repos must have distinct project IDs")
  end)
end)

test("test helpers create linked worktrees on requested branch", function()
  with_temp_dir("ws-helpers-wt", function(dir)
    local repo = helpers.make_git_repo(dir, "main-repo")
    local wt = helpers.make_linked_worktree(repo, dir .. "/wt-feat", "feat/linked")
    assert(vim.fn.isdirectory(wt) == 1)
    assert(helpers.git(wt, "rev-parse", "--abbrev-ref", "HEAD") == "feat/linked")
  end)
end)

test("test helpers snapshot git state and valid or corrupt .pide JSON files", function()
  with_temp_dir("ws-helpers-snap", function(dir)
    local repo = helpers.make_git_repo(dir, "snap-repo")
    assert(vim.fn.mkdir(repo .. "/.pide/artifacts", "p") == 1)
    vim.fn.writefile({ '{"ok":true}' }, repo .. "/.pide/threads.json")
    vim.fn.writefile({ "{broken" }, repo .. "/.pide/artifacts/workspace.json")
    vim.fn.writefile({ "-- unstaged" }, repo .. "/app.lua")

    local snap = helpers.snapshot_repo_state(repo)
    assert(type(snap.head) == "string" and #snap.head == 40)
    assert(vim.startswith(snap.status, " M app.lua"), "porcelain leading space must be preserved")
    assert(snap.status:find("%.pide/", 1) ~= nil)
    assert(snap.index:find("app.lua", 1, true) ~= nil)
    assert(snap.pide_json["threads.json"].decoded.ok == true)
    assert(snap.pide_json["threads.json"].decode_err == nil)
    assert(snap.pide_json["artifacts/workspace.json"].decoded == nil)
    assert(type(snap.pide_json["artifacts/workspace.json"].decode_err) == "string")
  end)
end)

test(
  "workspace.resolve rejects explicit unknown, closed, archived, and read-only targets",
  function()
    with_repo("ws-resolve", function(repo)
      local workspace = require("pide.workspace")
      local ws = assert(workspace.open_default(repo, { silent = true }))

      local cur, cur_err = workspace.resolve(nil, { writable = true })
      assert(cur == ws and cur_err == nil)

      local miss, miss_err = workspace.resolve("ws-nonexistent")
      assert(miss == nil and type(miss_err) == "string" and miss_err:find("not found", 1, true))

      local empty_res, empty_err = workspace.resolve("")
      assert(empty_res == nil and type(empty_err) == "string")

      ws.store.read_only = true
      local ro_res, ro_err = workspace.resolve(ws.id, { writable = true })
      assert(ro_res == nil and ro_err == "read_only")
      assert(workspace.resolve(ws.id) == ws)
      ws.store.read_only = false

      assert(workspace.archive(ws.id))
      local arch_res, arch_err = workspace.resolve(ws.id)
      assert(arch_res == nil and type(arch_err) == "string" and arch_err:find("archived", 1, true))
      assert(workspace.resolve(ws.id, { allow_archived = true }) == ws)

      ws.store:close()
      local closed_res, closed_err = workspace.resolve(ws.id, { allow_archived = true })
      assert(
        closed_res == nil and type(closed_err) == "string" and closed_err:find("closed", 1, true)
      )
    end)
  end
)

test(
  "storage.read_json distinguishes missing from unreadable directory and corrupt json",
  function()
    with_repo("storage-missing-vs-unreadable", function(repo)
      local storage = require("pide.workspace.storage")
      local store = assert(storage.open(repo, { silent = true }))

      local def, def_err, def_status = store:read_json("absent.json", { fallback = true })
      assert(def.fallback == true and def_err == nil and def_status == "missing")
      assert(store:file_status("absent.json") == "missing")

      -- Directory at target path has filereadable() == 0, yet must report read_error, not missing.
      mkdir_p(repo .. "/.pide/dir-as-file.json")
      local dir_val, dir_err, dir_status = store:read_json("dir-as-file.json", { fallback = true })
      assert(dir_val == nil and type(dir_err) == "string" and dir_status == "read_error")
      assert(store:file_status("dir-as-file.json") == "error")

      vim.fn.writefile({ "{not-json" }, repo .. "/.pide/bad.json")
      local bad_val, bad_err, bad_status = store:read_json("bad.json", { fallback = true })
      assert(bad_val == nil and type(bad_err) == "string" and bad_status == "corrupt")
      assert(store:file_status("bad.json") == "exists")

      -- On POSIX non-root, chmod 000 also has filereadable() == 0 and must surface read_error.
      if not util.is_windows() and uv.getuid and uv.getuid() ~= 0 then
        local perm_path = repo .. "/.pide/no-read.json"
        vim.fn.writefile({ '{"ok":true}' }, perm_path)
        uv.fs_chmod(perm_path, 0)
        local perm_val, perm_err, perm_status = store:read_json("no-read.json", { fallback = true })
        uv.fs_chmod(perm_path, tonumber("600", 8))
        assert(perm_val == nil and type(perm_err) == "string" and perm_status == "read_error")
      end

      store:close()
    end)
  end
)

test("corrupt or non-object workspace.json blocks mutations and preserves extra fields", function()
  with_repo("ws-meta-guard", function(repo)
    local workspace = require("pide.workspace")
    local meta_path = repo .. "/.pide/artifacts/workspace.json"
    mkdir_p(repo .. "/.pide/artifacts")

    vim.fn.writefile({
      vim.json.encode({
        kind = "default",
        name = "InitialName",
        initial_prompt = "keep prompt",
        custom_extra = { keep = true },
      }),
    }, meta_path)

    local ws = assert(workspace.open_default(repo, { silent = true }))
    assert(ws.name == "InitialName")
    assert(workspace.rename(ws.id, "RenamedOk"))
    local after_rename = vim.json.decode(helpers.read_file(meta_path))
    assert(after_rename.name == "RenamedOk")
    assert(after_rename.initial_prompt == "keep prompt")
    assert(after_rename.custom_extra.keep == true)

    local events = {}
    local unsub = workspace.on_event(function(ev)
      table.insert(events, ev.type)
    end)

    for _, bad_raw in ipairs({ "{corrupt-json", "[]", '"scalar"' }) do
      vim.fn.writefile({ bad_raw }, meta_path)
      local expected_raw = helpers.read_file(meta_path)

      local r_ws, r_err = workspace.rename(ws.id, "ShouldFail")
      assert(r_ws == nil and type(r_err) == "string")
      assert(ws.name == "RenamedOk", "rename failure must roll back ws.name")
      assert(helpers.read_file(meta_path) == expected_raw)

      local a_ws, a_err = workspace.archive(ws.id)
      assert(a_ws == nil and type(a_err) == "string")
      assert(ws.archived == false and ws.archived_at == nil and ws.active == true)
      assert(helpers.read_file(meta_path) == expected_raw)
    end

    vim.fn.writefile({ vim.json.encode({ name = "RenamedOk" }) }, meta_path)
    assert(workspace.archive(ws.id))
    local saved_archived_at = ws.archived_at
    assert(saved_archived_at ~= nil)
    events = {}

    vim.fn.writefile({ "[1, 2, 3]" }, meta_path)
    local corrupt_before_restore = helpers.read_file(meta_path)
    local res_ws, res_err = workspace.restore_archived(ws.id)
    assert(res_ws == nil and type(res_err) == "string")
    assert(ws.archived == true and ws.archived_at == saved_archived_at)
    assert(helpers.read_file(meta_path) == corrupt_before_restore)
    assert(#events == 0, "failed metadata mutations must not emit success events")
    unsub()
  end)
end)

test("attach_external rejects corrupt workspace.json without registering or emitting", function()
  with_repo("ws-ext-corrupt", function(repo)
    local workspace = require("pide.workspace")
    local meta_path = repo .. "/.pide/artifacts/workspace.json"
    mkdir_p(repo .. "/.pide/artifacts")
    vim.fn.writefile({ "{corrupt-meta" }, meta_path)
    local raw = helpers.read_file(meta_path)

    local events = {}
    local unsub = workspace.on_event(function(ev)
      table.insert(events, ev.type)
    end)

    local ext, err = workspace.attach_external(repo, { silent = true })
    unsub()
    assert(ext == nil and type(err) == "string")
    assert(#workspace.list() == 0)
    assert(#events == 0)
    assert(helpers.read_file(meta_path) == raw)
  end)
end)

test(
  "stale debounced write after store close and reopen does not overwrite reopened state",
  function()
    with_repo("storage-stale-debounce", function(repo)
      local storage = require("pide.workspace.storage")
      local store1 = assert(storage.open(repo, { silent = true }))

      assert(store1:write_json_debounced("debounce.json", { state = "stale" }, 40))
      store1:cancel_pending("debounce.json")
      store1:close()

      local store2 = assert(storage.open(repo, { silent = true }))
      assert(store2:write_json("debounce.json", { state = "reopened" }))
      vim.wait(120)

      local disk = assert(store2:read_json("debounce.json", nil))
      assert(disk.state == "reopened")
      store2:close()
    end)
  end
)

test("menus deferred rename callback stays pinned to opening workspace", function()
  with_repo("menus-deferred-rename-pin", function(repo, track)
    local menus = require("pide.menus")
    local workspace = require("pide.workspace")
    local repo2 = make_extra_repo("menus-deferred-rename-pin-2", track)

    local ws1 = assert(workspace.open_default(repo, { silent = true }))
    local ws2 = assert(workspace.open_default(repo2, { silent = true }))
    assert(workspace.switch(ws1.id))

    local input_handle = assert(menus.workspace_rename())
    assert(workspace.switch(ws2.id))
    vim.api.nvim_buf_set_lines(input_handle.buf, 0, -1, false, { "RenamedWS1" })
    vim.api.nvim_set_current_win(input_handle.win)
    vim.api.nvim_feedkeys("\r", "x", false)

    assert(ws1.name == "RenamedWS1", "deferred rename must target original ws1")
    assert(ws2.name ~= "RenamedWS1", "deferred rename must not mutate switched-to ws2")
  end)
end)

test("menus deferred archive confirmation callback stays pinned to opening workspace", function()
  with_repo("menus-deferred-archive-pin", function(repo, track)
    local menus = require("pide.menus")
    local workspace = require("pide.workspace")
    local repo2 = make_extra_repo("menus-deferred-archive-pin-2", track)

    local ws1 = assert(workspace.open_default(repo, { silent = true }))
    local ws2 = assert(workspace.open_default(repo2, { silent = true }))
    workspace.set_active_tasks_provider(function(ws_id)
      if ws_id == ws1.id then
        return { threads = { { id = "t-active", title = "Busy", status = "running" } } }
      end
      return { threads = {} }
    end)

    assert(workspace.switch(ws1.id))
    local picker = assert(menus.workspace_archive())
    assert(workspace.switch(ws2.id))
    vim.api.nvim_set_current_win(picker.win)
    vim.api.nvim_feedkeys("j\r", "x", false)

    assert(ws1.archived == true, "deferred force-archive must target original ws1")
    assert(ws2.archived == false, "deferred force-archive must not archive switched-to ws2")
  end)
end)

test("index_guard clears wired_stores on store close so closed stores can be collected", function()
  with_repo("index-guard-gc", function(repo)
    local storage = require("pide.workspace.storage")
    local workspace = require("pide.workspace")
    local guard = workspace.new_index_guard("gc-test.json")

    local weak_probe = setmetatable({}, { __mode = "v" })
    do
      local store = assert(storage.open(repo, { silent = true }))
      weak_probe.store = store
      guard.mark_loaded(store, true)
      guard.wire_close_hook({ id = "ws-gc", store = store }, function() end)
      store:close()
    end

    collectgarbage("collect")
    collectgarbage("collect")
    assert(weak_probe.store == nil, "closed store must not be retained by index_guard")
    guard.reset()
  end)
end)

test("workspace origin facade matches only normalized project_id and root", function()
  with_repo("ws-origin-facade", function(_, track)
    local workspace = require("pide.workspace")

    local run_dir = helpers.make_external_temp_dir("ws-origin-twin")
    track(run_dir)
    local repo_a, repo_b = helpers.make_twin_repos(run_dir, "repo")

    local ws_a = assert(workspace.open_default(repo_a, { silent = true }))
    local ws_b = assert(workspace.open_default(repo_b, { silent = true }))
    local origin_a = assert(workspace.origin_of(ws_a))
    local origin_b = assert(workspace.origin_of(ws_b.id))
    assert(util.path_eq(origin_a.root, util.normalize_path(repo_a)))
    assert(util.path_eq(origin_b.root, util.normalize_path(repo_b)))
    assert(workspace.same_origin(ws_a, origin_a))
    assert(
      workspace.same_origin(ws_a.id, { project_id = origin_a.project_id, root = repo_a .. "/" })
    )
    assert(not workspace.same_origin(origin_a, origin_b))
    assert(workspace.origin_of({ project_id = "relative/.git", root = repo_a }) == nil)
    assert(workspace.origin_of({ project_id = origin_a.project_id }) == nil)

    assert(workspace.rename(ws_a.id, ws_b.name))
    assert(workspace.resolve_origin(origin_a) == ws_a)
    assert(workspace.resolve_origin(origin_b) == ws_b)
    assert(
      workspace.resolve_origin({ project_id = origin_a.project_id, root = origin_b.root }) == nil
    )

    local old_a_id = ws_a.id
    workspace.reset()
    local ws_b2 = assert(workspace.open_default(repo_b, { silent = true }))
    assert(ws_b2.id == old_a_id, "reverse reopen must reuse old workspace id")
    assert(workspace.resolve_origin(origin_b) == ws_b2)
    assert(workspace.resolve_origin(origin_a) == nil, "unopened origin must not match reused ws.id")

    assert(workspace.archive(ws_b2.id, { force = true }))
    assert(workspace.resolve_origin(origin_b) == nil)
    assert(workspace.resolve_origin(origin_b, { allow_archived = true }) == ws_b2)
  end)
end)

test(
  "sequential processes auto-restore threads, drafts, and comments with zero Pi spawns",
  function()
    with_repo("ws-reopen-seq", function(repo, _, ctx)
      local norm_repo = util.normalize_path(repo)
      local p1_trace = util.normalize_path(ctx.run_dir .. "/p1-trace.jsonl")
      local reopen_trace = util.normalize_path(ctx.run_dir .. "/reopen-trace.jsonl")
      local p1_cmd = vim.json.encode({
        helpers.PYTHON,
        "-u",
        helpers.MOCK_PI,
        "--trace-log",
        p1_trace,
      })
      local reopen_cmd = vim.json.encode({
        helpers.PYTHON,
        "-u",
        helpers.MOCK_PI,
        "--trace-log",
        reopen_trace,
      })

      helpers.run_child_nvim(string.format(
        [[
        local pide = require("pide")
        local workspace = require("pide.workspace")
        local thread = require("pide.thread")
        local comments = require("pide.comments")

        pide.setup({ agent = { command = vim.json.decode(%q) } })
        local ws = assert(workspace.open_default(%q, { silent = true }))
        local t1 = assert(thread.create({ ws_id = ws.id, title = "Alpha" }))
        assert(thread.send(t1.id, "seed alpha turn"))
        assert(vim.wait(3000, function()
          return t1.status == "idle"
        end))
        assert(thread.update_draft(t1.id, "unsent alpha draft"))
        assert(thread.create({ ws_id = ws.id, title = "Beta" }))
        local c1 = assert(comments.create_comment({
          ws_id = ws.id,
          file = "README.md",
          side = "modified",
          start_line = 1,
          end_line = 1,
          text = "first comment",
        }))
        assert(c1.id == "C-1")
        pide.reset_all()
        ]],
        p1_cmd,
        norm_repo
      ))

      local p1_entries = helpers.read_jsonl(p1_trace)
      local p1_spawns = 0
      for _, rec in ipairs(p1_entries) do
        if rec.kind == "spawn" then
          p1_spawns = p1_spawns + 1
        end
      end
      assert(p1_spawns == 1, "expected 1 Pi spawn in process 1, got " .. p1_spawns)

      helpers.run_child_nvim(string.format(
        [[
        local pide = require("pide")
        local util = require("pide.util")
        local workspace = require("pide.workspace")
        local thread = require("pide.thread")
        local comments = require("pide.comments")

        local function read_bytes(path)
          local fd = assert(vim.uv.fs_open(path, "r", 420))
          local stat = assert(vim.uv.fs_fstat(fd))
          local data = assert(vim.uv.fs_read(fd, stat.size, 0))
          vim.uv.fs_close(fd)
          return data
        end
        local threads_path = %q .. "/.pide/threads.json"
        local comments_path = %q .. "/.pide/comments.json"
        local before_threads = read_bytes(threads_path)
        local before_comments = read_bytes(comments_path)

        pide.setup({ agent = { command = vim.json.decode(%q) } })
        local ws = assert(workspace.open_default(%q, { silent = true }))
        assert(util.path_eq(ws.root, util.normalize_path(%q)))
        assert(ws.restore_result and ws.restore_result.ok == true)
        assert(
          read_bytes(threads_path) == before_threads,
          "open_default must not rewrite threads.json"
        )
        assert(
          read_bytes(comments_path) == before_comments,
          "open_default must not rewrite comments.json"
        )

        local list = thread.list(ws.id)
        assert(#list == 2, "expected 2 auto-restored threads, got " .. #list)
        local by_title = {}
        for _, th in ipairs(list) do
          by_title[th.title] = th
        end
        assert(by_title.Alpha and by_title.Beta)
        assert(#by_title.Alpha.messages == 2)
        assert(by_title.Alpha.composer_draft == "unsent alpha draft")

        local clist = comments.list(ws.id)
        assert(
          #clist == 1
            and clist[1].id == "C-1"
            and clist[1].messages[1].text == "first comment"
        )

        assert(thread.create({ ws_id = ws.id, title = "Gamma" }))
        local c2 = assert(comments.create_comment({
          ws_id = ws.id,
          file = "README.md",
          side = "modified",
          start_line = 1,
          end_line = 1,
          text = "second comment",
        }))
        assert(c2.id == "C-2")
        pide.reset_all()
        ]],
        norm_repo,
        norm_repo,
        reopen_cmd,
        norm_repo,
        norm_repo
      ))

      assert(#helpers.read_jsonl(reopen_trace) == 0, "process 2 must not spawn Pi")

      helpers.run_child_nvim(string.format(
        [[
        local pide = require("pide")
        local util = require("pide.util")
        local workspace = require("pide.workspace")
        local thread = require("pide.thread")
        local comments = require("pide.comments")

        local function read_bytes(path)
          local fd = assert(vim.uv.fs_open(path, "r", 420))
          local stat = assert(vim.uv.fs_fstat(fd))
          local data = assert(vim.uv.fs_read(fd, stat.size, 0))
          vim.uv.fs_close(fd)
          return data
        end
        local threads_path = %q .. "/.pide/threads.json"
        local comments_path = %q .. "/.pide/comments.json"
        local before_threads = read_bytes(threads_path)
        local before_comments = read_bytes(comments_path)

        pide.setup({ agent = { command = vim.json.decode(%q) } })
        local ws = assert(workspace.open_default(%q, { silent = true }))
        assert(util.path_eq(ws.root, util.normalize_path(%q)))
        assert(
          read_bytes(threads_path) == before_threads,
          "open_default must not rewrite threads.json"
        )
        assert(
          read_bytes(comments_path) == before_comments,
          "open_default must not rewrite comments.json"
        )

        local list = thread.list(ws.id)
        assert(#list == 3, "expected 3 threads in process 3, got " .. #list)
        local by_title = {}
        for _, th in ipairs(list) do
          by_title[th.title] = th
        end
        assert(by_title.Alpha and by_title.Beta and by_title.Gamma)
        assert(by_title.Alpha.composer_draft == "unsent alpha draft")

        local clist = comments.list(ws.id)
        assert(#clist == 2)
        local c_by_id = {}
        for _, c in ipairs(clist) do
          c_by_id[c.id] = c
        end
        assert(c_by_id["C-1"] and c_by_id["C-1"].messages[1].text == "first comment")
        assert(c_by_id["C-2"] and c_by_id["C-2"].messages[1].text == "second comment")
        pide.reset_all()
        ]],
        norm_repo,
        norm_repo,
        reopen_cmd,
        norm_repo,
        norm_repo
      ))

      assert(#helpers.read_jsonl(reopen_trace) == 0, "process 3 must not spawn Pi")
    end)
  end
)

test("workspace status isolates thread history counts across workspaces after setup", function()
  with_repo("ws-status-iso-a", function(repo_a, track, ctx)
    local pide = require("pide")
    local workspace = require("pide.workspace")
    local thread = require("pide.thread")
    local repo_b = make_extra_repo("ws-status-iso-b", track)

    pide.setup({ agent = { command = ctx.cmd } })
    local seed_b = assert(workspace.open_default(repo_b, { silent = true }))
    assert(thread.create({ ws_id = seed_b.id, title = "B-Idle" }))
    local b_unread = assert(thread.create({ ws_id = seed_b.id, title = "B-Unread" }))
    assert(thread.set_viewed(b_unread.id, false))
    assert(thread.send(b_unread.id, "mark unread in B"))
    assert(vim.wait(3000, function()
      return b_unread.status == "unread"
    end))
    pide.reset_all()

    pide.setup({ agent = { command = ctx.cmd } })
    local ws_a = assert(workspace.open_default(repo_a, { silent = true }))
    local ws_b = assert(workspace.open_default(repo_b, { silent = true }))

    local st_a = assert(workspace.status(ws_a.id))
    local st_b = assert(workspace.status(ws_b.id))
    assert(st_a.thread_status.state == "empty" and st_a.thread_status.total == 0)
    assert(#st_a.active_threads == 0)
    assert(st_b.thread_status.state == "loaded" and st_b.thread_status.total == 2)
    assert(#st_b.thread_status.unread == 1 and #st_b.active_threads == 1)

    assert(thread.create({ ws_id = ws_a.id, title = "A-First" }))

    local st_a2 = assert(workspace.status(ws_a.id))
    local st_b2 = assert(workspace.status(ws_b.id))
    assert(st_a2.thread_status.state == "loaded" and st_a2.thread_status.total == 1)
    assert(st_b2.thread_status.state == "loaded" and st_b2.thread_status.total == 2)
    assert(#st_b2.thread_status.unread == 1 and #st_b2.active_threads == 1)
  end)
end)

test("corrupt or unloaded workspace status never reports empty or no active tasks", function()
  with_repo("ws-status-corrupt", function(repo_corrupt, track, ctx)
    local pide = require("pide")
    local workspace = require("pide.workspace")
    local thread = require("pide.thread")
    local repo_unloaded = make_extra_repo("ws-status-unloaded", track)

    mkdir_p(repo_corrupt .. "/.pide")
    vim.fn.writefile({ "{corrupt-threads-json" }, repo_corrupt .. "/.pide/threads.json")

    pide.setup({ agent = { command = ctx.cmd } })
    local ws_corrupt = assert(workspace.open_default(repo_corrupt, { silent = true }))
    assert(ws_corrupt.restore_result and ws_corrupt.restore_result.ok == false)
    assert(type(ws_corrupt.restore_result.errors.thread) == "string")

    local st_c = assert(workspace.status(ws_corrupt.id))
    assert(st_c.thread_status.state == "load_failed")
    assert(type(st_c.thread_status.error) == "string")

    local prev_c = assert(workspace.preview_archive(ws_corrupt.id))
    assert(prev_c.query_failed == true and #prev_c.query_errors >= 1)
    local sum_c = workspace.format_active_tasks_summary(prev_c)
    assert(sum_c ~= "no active tasks" and sum_c:find("unavailable", 1, true) ~= nil)
    local arch_c, arch_c_err = workspace.archive(ws_corrupt.id)
    assert(arch_c == nil and type(arch_c_err) == "string")

    local menus = require("pide.menus")
    local confirm_picker = assert(menus.workspace_archive({ ws_id = ws_corrupt.id }))
    assert(type(confirm_picker.close) == "function", "query_failed must open confirmation picker")
    confirm_picker.close()

    local seed_u = assert(workspace.open_default(repo_unloaded, { silent = true }))
    assert(thread.create({ ws_id = seed_u.id, title = "PersistedThread" }))
    pide.reset_all()

    -- Verify persisted fallback validation when no live thread_status_provider is registered.
    local ws_u = assert(workspace.open_default(repo_unloaded, { silent = true }))
    vim.fn.writefile(
      { vim.json.encode({ version = 2, threads = {} }) },
      repo_unloaded .. "/.pide/threads.json"
    )
    assert(assert(workspace.status(ws_u.id)).thread_status.state == "load_failed")
    vim.fn.writefile(
      { vim.json.encode({ version = 1, threads = { { id = "" } } }) },
      repo_unloaded .. "/.pide/threads.json"
    )
    assert(assert(workspace.status(ws_u.id)).thread_status.state == "load_failed")

    -- Open without pide.setup() so threads remain unloaded while status provider is queried.
    workspace.set_thread_status_provider(thread.workspace_status)
    local st_u = assert(workspace.status(ws_u.id))
    assert(st_u.thread_status.state == "unloaded")

    local prev_u = assert(workspace.preview_archive(ws_u.id))
    assert(prev_u.query_failed == true and #prev_u.query_errors >= 1)
    local sum_u = workspace.format_active_tasks_summary(prev_u)
    assert(sum_u ~= "no active tasks" and sum_u:find("unavailable", 1, true) ~= nil)
    local arch_u, arch_u_err = workspace.archive(ws_u.id)
    assert(arch_u == nil and type(arch_u_err) == "string")
  end)
end)

test(
  "repeated open_default and restore_workspace load each domain once without duplicates",
  function()
    with_repo("ws-single-load", function(repo, _, ctx)
      local pide = require("pide")
      local workspace = require("pide.workspace")
      local thread = require("pide.thread")
      local comments = require("pide.comments")
      local review = require("pide.review")
      local background = require("pide.background")
      local subagents = require("pide.subagents")

      pide.setup({ agent = { command = ctx.cmd } })
      local ws = assert(workspace.open_default(repo, { silent = true }))
      local th = assert(thread.create({ ws_id = ws.id, title = "Idempotent" }))
      assert(thread.send(th.id, "HOLD:seed-single-load"))
      assert(thread.send(th.id, "hist-steer-once", { steer = true }))
      assert(thread.send(th.id, "hist-follow-once"))
      assert(comments.create_comment({
        ws_id = ws.id,
        file = "README.md",
        side = "modified",
        start_line = 1,
        end_line = 1,
        text = "comment-once",
      }))
      assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        requirement = { kind = "issue", ref = "#237" },
      }))
      pide.reset_all()

      local reopen_trace = util.normalize_path(ctx.run_dir .. "/single-load-trace.jsonl")
      local reopen_cmd = { helpers.PYTHON, "-u", helpers.MOCK_PI, "--trace-log", reopen_trace }
      pide.setup({ agent = { command = reopen_cmd } })

      local ws1 = assert(workspace.open_default(repo, { silent = true }))
      local extra_reads = 0
      local orig_read_json = ws1.store.read_json
      ws1.store.read_json = function(self, ...)
        extra_reads = extra_reads + 1
        return orig_read_json(self, ...)
      end

      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      assert(ws1.id == ws2.id)

      assert(pide.restore_workspace(ws1).ok == true)
      assert(thread.restore_workspace(ws1))
      assert(comments.restore_workspace(ws1))
      assert(review.restore_workspace(ws1))
      assert(background.restore_workspace(ws1))
      assert(subagents.restore_workspace(ws1))

      ws1.store.read_json = nil
      assert(extra_reads == 0, "expected 0 additional store reads, got " .. extra_reads)

      local restored_threads = thread.list(ws1.id)
      assert(#restored_threads == 1)
      assert(#thread.historical_queue(restored_threads[1].id) == 2)
      assert(#comments.list(ws1.id) == 1)
      assert(#review.list_review_runs(ws1.id) == 1)
      assert(#helpers.read_jsonl(reopen_trace) == 0)
    end)
  end
)

test("explicit restore_workspace without setup loads offline and allows new thread send", function()
  with_repo("ws-no-setup-restore", function(repo, _, ctx)
    local config = require("pide.config")
    local pide = require("pide")
    local workspace = require("pide.workspace")
    local thread = require("pide.thread")

    pide.setup({ agent = { command = ctx.cmd } })
    local ws = assert(workspace.open_default(repo, { silent = true }))
    local th = assert(thread.create({ ws_id = ws.id, title = "PriorThread" }))
    assert(thread.send(th.id, "prior turn"))
    assert(vim.wait(3000, function()
      return th.status == "idle"
    end))
    pide.reset_all()

    local reopen_trace = util.normalize_path(ctx.run_dir .. "/no-setup-trace.jsonl")
    local reopen_cmd = { helpers.PYTHON, "-u", helpers.MOCK_PI, "--trace-log", reopen_trace }
    config.apply({ agent = { command = reopen_cmd } })

    local ws2 = assert(workspace.open_default(repo, { silent = true }))
    assert(thread.index_state(ws2.id) == "unloaded")

    local restored = assert(thread.restore_workspace(ws2))
    assert(#restored == 1 and #restored[1].messages == 2)
    assert(#helpers.read_jsonl(reopen_trace) == 0, "offline restore must spawn 0 Pi processes")

    local t_new = assert(thread.create({ ws_id = ws2.id, title = "FreshThread" }))
    assert(thread.send(t_new.id, "fresh offline-restored send"))
    assert(vim.wait(3000, function()
      return t_new.status == "idle"
    end))
    assert(#t_new.messages == 2 and t_new.messages[2].text == "echo:fresh offline-restored send")

    local spawns = 0
    for _, rec in ipairs(helpers.read_jsonl(reopen_trace)) do
      if rec.kind == "spawn" then
        spawns = spawns + 1
      end
    end
    assert(spawns == 1, "expected 1 Pi spawn only for new thread send, got " .. spawns)
  end)
end)

local function with_spawn_counter(fn)
  local orig_system = vim.system
  local orig_uv_spawn = vim.uv.spawn
  local count = 0
  vim.system = function(...)
    count = count + 1
    return orig_system(...)
  end
  vim.uv.spawn = function(...)
    count = count + 1
    return orig_uv_spawn(...)
  end
  local ok, err = pcall(fn, function()
    return count
  end)
  vim.system = orig_system
  vim.uv.spawn = orig_uv_spawn
  assert(ok, tostring(err))
end

test("tabline renders 10x cold and 10x warm without spawning any processes", function()
  with_repo("ws-tabline-zero-spawn", function(repo)
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    local pending = {}
    workspace.set_git_status_runner(function(cwd, args, on_done)
      table.insert(pending, { cwd = cwd, args = args, resolve = on_done })
    end)

    local ws = assert(workspace.open_default(repo, { silent = true }))
    assert(#pending == 1)
    assert(assert(workspace.get_cached_status(ws.id)).status == "unknown")

    with_spawn_counter(function(get_count)
      for _ = 1, 10 do
        local line = ui._render_tabline()
        assert(line:find("?", 1, true), "cold render should display unknown marker: " .. line)
      end
      assert(get_count() == 0, "cold tabline render spawned processes: " .. tostring(get_count()))
    end)

    workspace.set_git_status_runner(nil)
    assert(workspace.refresh_status_async(ws.id, { force = true }))
    helpers.wait_for(function()
      local st = workspace.get_cached_status(ws.id)
      return st ~= nil and st.status == "ready"
    end, 3000)

    with_spawn_counter(function(get_count)
      for _ = 1, 10 do
        local line = ui._render_tabline()
        assert(not line:find("?", 1, true), "warm render should not display ?: " .. line)
        assert(not line:find("[stale]", 1, true), "warm render should not display stale: " .. line)
      end
      assert(get_count() == 0, "warm tabline render spawned processes: " .. tostring(get_count()))
    end)
  end)
end)

test("async git cache handles slow out-of-order callbacks and no-upstream repos", function()
  with_repo("ws-git-cache-ooo", function(repo)
    local workspace = require("pide.workspace")
    local pending = {}
    workspace.set_git_status_runner(function(cwd, args, on_done)
      table.insert(pending, { cwd = cwd, args = args, resolve = on_done })
    end)

    local ws = assert(workspace.open_default(repo, { silent = true }))
    ws.base_name = nil
    ws.base_ref = nil
    assert(#pending == 1)
    local slow_req = pending[1]

    assert(workspace.refresh_status_async(ws.id, { force = true }))
    assert(#pending == 2)
    local fast_req = pending[2]

    fast_req.resolve({
      ok = true,
      code = 0,
      stdout = "# branch.oid 1111111\n# branch.head main\n",
      stderr = "",
    })

    local ready = assert(workspace.get_cached_status(ws.id))
    assert(ready.status == "ready" and ready.stale == false and ready.error == nil)
    assert(ready.branch == "main" and ready.base_ref == nil)
    assert(ready.ahead == 0 and ready.behind == 0 and ready.dirty == false)
    assert(type(ready.sampled_at) == "number")

    slow_req.resolve({
      ok = true,
      code = 0,
      stdout = "# branch.oid 0000000\n# branch.head main\n? stale.txt\n",
      stderr = "",
    })

    local after_late = assert(workspace.get_cached_status(ws.id))
    assert(after_late.dirty == false and after_late.untracked == 0)
  end)
end)

test("async git cache coalesces burst triggers into one trailing refresh", function()
  with_repo("ws-git-cache-coalesce", function(repo)
    local workspace = require("pide.workspace")
    local pending = {}
    workspace.set_git_status_runner(function(cwd, args, on_done)
      table.insert(pending, { cwd = cwd, args = args, resolve = on_done })
    end)

    local ws = assert(workspace.open_default(repo, { silent = true }))
    ws.base_name = nil
    ws.base_ref = nil
    pending = {}
    assert(workspace.refresh_status_async(ws.id, { force = true }))
    assert(#pending == 1)

    for _ = 1, 5 do
      assert(workspace.refresh_status_async(ws.id))
    end
    assert(#pending == 1, "burst triggers must coalesce while in flight")

    pending[1].resolve({
      ok = true,
      code = 0,
      stdout = "# branch.oid 1111111\n# branch.head main\n",
      stderr = "",
    })
    assert(#pending == 2, "expected exactly one trailing refresh")

    pending[2].resolve({
      ok = true,
      code = 0,
      stdout = table.concat({
        "# branch.oid 2222222",
        "# branch.head main",
        "1 .M N... 100644 100644 100644 a b file.lua",
      }, "\n") .. "\n",
      stderr = "",
    })
    assert(#pending == 2, "no extra refresh should start after trailing completes")

    local st = assert(workspace.get_cached_status(ws.id))
    assert(st.status == "ready" and st.dirty == true and st.unstaged == 1)
  end)
end)

test("async git cache rejects stale callback after branch switch", function()
  with_repo("ws-git-cache-branch", function(repo)
    local workspace = require("pide.workspace")
    local pending = {}
    workspace.set_git_status_runner(function(cwd, args, on_done)
      table.insert(pending, { cwd = cwd, args = args, resolve = on_done })
    end)

    local ws = assert(workspace.open_default(repo, { silent = true }))
    ws.base_name = nil
    ws.base_ref = nil
    assert(ws.branch == "main" and #pending == 1)

    ws.branch = "feat/switched"

    pending[1].resolve({
      ok = true,
      code = 0,
      stdout = "# branch.oid 1111111\n# branch.head main\n? old-branch.txt\n",
      stderr = "",
    })

    local ignored = assert(workspace.get_cached_status(ws.id))
    assert(ws.branch == "feat/switched")
    assert(ignored.status == "unknown" and ignored.dirty == false)

    assert(workspace.refresh_status_async(ws.id))
    assert(#pending == 2)
    pending[2].resolve({
      ok = true,
      code = 0,
      stdout = "# branch.oid 2222222\n# branch.head feat/switched\n",
      stderr = "",
    })

    local fresh = assert(workspace.get_cached_status(ws.id))
    assert(fresh.status == "ready" and fresh.branch == "feat/switched" and fresh.dirty == false)
  end)
end)

test("async git cache retains previous values and marks stale on refresh error", function()
  with_repo("ws-git-cache-error", function(repo)
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")
    local pending = {}
    workspace.set_git_status_runner(function(cwd, args, on_done)
      table.insert(pending, { cwd = cwd, args = args, resolve = on_done })
    end)

    local status_events = 0
    workspace.on_event(function(ev)
      if ev and ev.type == "workspace_status_changed" then
        status_events = status_events + 1
      end
    end)

    local ws = assert(workspace.open_default(repo, { silent = true }))
    ws.base_name = nil
    ws.base_ref = nil
    assert(#pending == 1)

    pending[1].resolve({
      ok = true,
      code = 0,
      stdout = table.concat({
        "# branch.oid 1111111",
        "# branch.head feat/err",
        "# branch.upstream origin/feat/err",
        "# branch.ab +2 -1",
        "? new.txt",
      }, "\n") .. "\n",
      stderr = "",
    })

    local ready = assert(workspace.get_cached_status(ws.id))
    assert(ready.status == "ready" and ready.ahead == 2 and ready.behind == 1)
    assert(ready.dirty == true and ready.untracked == 1 and status_events == 1)
    local sampled_at = ready.sampled_at

    assert(workspace.refresh_status_async(ws.id))
    pending[2].resolve({
      ok = true,
      code = 0,
      stdout = table.concat({
        "# branch.oid 1111111",
        "# branch.head feat/err",
        "# branch.upstream origin/feat/err",
        "# branch.ab +2 -1",
        "? new.txt",
      }, "\n") .. "\n",
      stderr = "",
    })
    assert(status_events == 1, "unchanged status must not emit redundant change event")

    assert(workspace.refresh_status_async(ws.id))
    pending[3].resolve({
      ok = false,
      code = 128,
      stdout = "",
      stderr = "fatal: Unable to create index.lock",
    })

    local stale = assert(workspace.get_cached_status(ws.id))
    assert(stale.status == "stale" and stale.stale == true)
    assert(type(stale.error) == "string" and stale.error:find("index.lock", 1, true))
    assert(stale.branch == "feat/err" and stale.base_ref == "origin/feat/err")
    assert(stale.ahead == 2 and stale.behind == 1 and stale.dirty == true and stale.untracked == 1)
    assert(stale.sampled_at == sampled_at)
    assert(status_events == 2)

    local line = ui._render_tabline()
    assert(line:find("↑2/↓1", 1, true) and line:find("*", 1, true))
    assert(line:find("[stale]", 1, true), "stale tabline missing [stale]: " .. line)
  end)
end)

test(
  "async git cache cancels in-flight jobs and ignores post-archive and post-reset callbacks",
  function()
    with_repo("ws-git-cache-cleanup", function(repo)
      local workspace = require("pide.workspace")
      local pending = {}
      local cancel_count = 0
      local function mock_runner(cwd, args, on_done)
        table.insert(pending, { cwd = cwd, args = args, resolve = on_done })
        return function()
          cancel_count = cancel_count + 1
        end
      end

      workspace.set_git_status_runner(mock_runner)
      local ws = assert(workspace.open_default(repo, { silent = true }))
      local status_events = 0
      workspace.on_event(function(ev)
        if ev and ev.type == "workspace_status_changed" then
          status_events = status_events + 1
        end
      end)

      assert(#pending == 1)
      assert(workspace.archive(ws.id, { force = true }))
      assert(cancel_count == 1, "archive must cancel in-flight git refresh")

      pending[1].resolve({
        ok = true,
        code = 0,
        stdout = "# branch.oid 1111111\n# branch.head main\n? late.txt\n",
        stderr = "",
      })
      assert(status_events == 0)
      local after_arch = assert(workspace.get_cached_status(ws.id))
      assert(after_arch.status == "unknown" and after_arch.dirty == false)

      assert(workspace.restore_archived(ws.id))
      assert(#pending == 2)
      local old_id = ws.id

      workspace.reset()
      assert(cancel_count == 2, "reset must cancel in-flight git refresh")

      workspace.set_git_status_runner(mock_runner)
      local reopened = assert(workspace.open_default(repo, { silent = true }))
      assert(reopened.id == old_id, "reopened workspace should reuse ws.id")

      pending[2].resolve({
        ok = true,
        code = 0,
        stdout = "# branch.oid 1111111\n# branch.head main\n? from-old-session.txt\n",
        stderr = "",
      })
      local fresh = assert(workspace.get_cached_status(reopened.id))
      assert(fresh.status == "unknown" and fresh.dirty == false)

      assert(#pending == 3)
      reopened.store:close()
      assert(cancel_count == 3, "store:close() must cancel in-flight git refresh")
    end)
  end
)

test(
  "async git cache blocks late pre-archive callback after archive and restore_archived",
  function()
    with_repo("ws-git-cache-restore-gen", function(repo)
      local workspace = require("pide.workspace")
      local pending = {}
      workspace.set_git_status_runner(function(cwd, args, on_done)
        table.insert(pending, { cwd = cwd, args = args, resolve = on_done })
      end)

      local ws = assert(workspace.open_default(repo, { silent = true }))
      ws.base_name = nil
      ws.base_ref = nil
      assert(#pending == 1)
      local pre_archive_req = pending[1]

      local status_events = 0
      workspace.on_event(function(ev)
        if ev and ev.type == "workspace_status_changed" then
          status_events = status_events + 1
        end
      end)

      assert(workspace.archive(ws.id, { force = true }))
      assert(workspace.restore_archived(ws.id))
      assert(#pending == 2)
      local restored_req = pending[2]

      restored_req.resolve({
        ok = true,
        code = 0,
        stdout = "# branch.oid 2222222\n# branch.head main\n",
        stderr = "",
      })
      local restored_snap = assert(workspace.get_cached_status(ws.id))
      assert(restored_snap.status == "ready" and restored_snap.dirty == false)
      assert(status_events == 1)

      pre_archive_req.resolve({
        ok = true,
        code = 0,
        stdout = "# branch.oid 1111111\n# branch.head main\n? pre-archive-stale.txt\n",
        stderr = "",
      })
      local after_late = assert(workspace.get_cached_status(ws.id))
      assert(
        after_late.status == "ready" and after_late.dirty == false and after_late.untracked == 0
      )
      assert(status_events == 1)
    end)
  end
)

test(
  "workspace triggers async refresh on BufWritePost, FocusGained, and external refresh",
  function()
    with_repo("ws-git-cache-triggers", function(repo)
      local workspace = require("pide.workspace")
      local pending = {}
      workspace.set_git_status_runner(function(cwd, args, on_done)
        table.insert(pending, { cwd = cwd, args = args, resolve = on_done })
      end)

      local ws = assert(workspace.open_default(repo, { silent = true }))
      ws.base_name = nil
      ws.base_ref = nil
      pending = {}
      assert(workspace.refresh_status_async(ws.id, { force = true }))
      assert(#pending == 1)
      pending[1].resolve({
        ok = true,
        code = 0,
        stdout = "# branch.oid 1111111\n# branch.head main\n",
        stderr = "",
      })

      local file = repo .. "/trigger.txt"
      vim.cmd("edit " .. vim.fn.fnameescape(file))
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { "written" })
      vim.cmd("silent write")
      assert(#pending == 2, "BufWritePost must trigger async status refresh")
      pending[2].resolve({
        ok = true,
        code = 0,
        stdout = "# branch.oid 1111111\n# branch.head main\n? trigger.txt\n",
        stderr = "",
      })

      vim.api.nvim_exec_autocmds("FocusGained", {})
      assert(#pending == 3, "FocusGained must trigger async status refresh")
      pending[3].resolve({
        ok = true,
        code = 0,
        stdout = "# branch.oid 1111111\n# branch.head main\n? trigger.txt\n",
        stderr = "",
      })

      workspace.refresh_external_changes(ws.root, { silent = true })
      assert(#pending == 4, "refresh_external_changes must trigger async status refresh")
      pending[4].resolve({
        ok = true,
        code = 0,
        stdout = "# branch.oid 1111111\n# branch.head main\n? trigger.txt\n",
        stderr = "",
      })
    end)
  end
)

test(
  "workspace.list_git_changes parses renames with spaces, quoted paths, and Windows separators",
  function()
    helpers.with_workspace({
      prefix = "ws-git-changes",
      files = {
        ["app.lua"] = { "return 1" },
        ["dir one/old name.lua"] = { "return 'old'" },
      },
    }, function(ctx)
      local workspace = require("pide.workspace")
      local ws = ctx.ws
      assert(util.run_git(ws.root, { "mv", "dir one/old name.lua", "dir one/new name.lua" }))
      vim.fn.mkdir(ws.root .. "/notes", "p")
      vim.fn.writefile({ "scratch" }, ws.root .. "/notes/my note.md")
      vim.fn.writefile({ "return 2" }, ws.root .. "/app.lua")

      local changes, err = workspace.list_git_changes(ws.id)
      assert(changes ~= nil and err == nil, tostring(err))

      local by_path = {}
      for _, entry in ipairs(changes) do
        by_path[entry.path] = entry
      end

      local renamed = by_path["dir one/new name.lua"]
      assert(renamed ~= nil, "expected renamed path with spaces")
      assert(renamed.orig_path == "dir one/old name.lua")
      assert(renamed.staged == true and renamed.untracked == false)

      local untracked = by_path["notes/my note.md"]
      assert(untracked ~= nil and untracked.untracked == true)

      local modified = by_path["app.lua"]
      assert(modified ~= nil and modified.unstaged == true and modified.untracked == false)

      local parsed = workspace.parse_git_porcelain(table.concat({
        'R  "dir\\\\old \\"a\\".lua" -> "dir\\\\new \\"b\\".lua"',
        "?? notes\\win path.md",
        "!! ignored.tmp",
      }, "\n"))
      assert(#parsed == 2)
      assert(parsed[1].orig_path == 'dir/old "a".lua')
      assert(parsed[1].path == 'dir/new "b".lua')
      assert(parsed[2].path == "notes/win path.md" and parsed[2].untracked == true)
    end)
  end
)

local function make_verified_pr_state(ws, overrides)
  local head_sha = helpers.git(ws.root, "rev-parse", "HEAD")
  local branch = helpers.git(ws.root, "rev-parse", "--abbrev-ref", "HEAD")
  local state = {
    ws_id = ws.id,
    status = "ready",
    target = {
      ws_id = ws.id,
      root = ws.root,
      project_id = ws.project_id,
      remote = "origin",
      remote_url = "https://github.com/pide-test/demo.git",
      repo = "pide-test/demo",
      branch = branch,
      pr_number = 42,
      head_sha = head_sha,
      local_head_sha = head_sha,
    },
    pr = {
      number = 42,
      state = "MERGED",
      head_ref = branch,
      head_sha = head_sha,
      base_repo = "pide-test/demo",
      repo = "pide-test/demo",
      merged_at = "2026-04-01T12:00:00Z",
      closed_at = "2026-04-01T12:00:00Z",
    },
    sampled_at = os.time(),
    sampled_at_ms = uv.now(),
    stale = false,
    error = nil,
  }
  if type(overrides) == "table" then
    for k, v in pairs(overrides) do
      if k == "pr" and type(v) == "table" then
        for pk, pv in pairs(v) do
          state.pr[pk] = pv == "__NIL__" and nil or pv
        end
      elseif k == "target" and type(v) == "table" then
        for tk, tv in pairs(v) do
          state.target[tk] = tv == "__NIL__" and nil or tv
        end
      else
        state[k] = v == "__NIL__" and nil or v
      end
    end
  end
  return state
end

test("settled: default and external workspaces forbid manual park and auto-settle", function()
  helpers.with_workspace({
    prefix = "ws-settled-kinds",
    external_temp = true,
  }, function(ctx)
    local workspace = require("pide.workspace")
    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")

    local ext_path = ctx.track_path(helpers.make_external_temp_dir("ws-settled-ext") .. "/wt")
    helpers.git(ctx.repo, "worktree", "add", "-b", "feat/ext-kind", ext_path, "HEAD")
    local ext_ws = assert(workspace.attach_external(ext_path, { name = "ExtKind", switch = false }))

    local events = {}
    workspace.on_event(function(ev)
      if ev.type == "workspace_settled" or ev.type == "workspace_reactivated" then
        table.insert(events, ev)
      end
    end)

    local d_park, d_err = workspace.park(ctx.ws.id)
    assert(d_park == nil and type(d_err) == "string" and d_err:find("default", 1, true))
    assert(ctx.ws.settled == false)

    local e_park, e_err = workspace.park(ext_ws.id)
    assert(e_park == nil and type(e_err) == "string" and e_err:find("external", 1, true))
    assert(ext_ws.settled == false)

    local d_eval = workspace.evaluate_settled(ctx.ws.id, {
      pr_state = make_verified_pr_state(ctx.ws),
    })
    assert(d_eval.settled == false and d_eval.changed == false)
    assert(d_eval.reason == "unsupported_kind")

    local e_eval = workspace.evaluate_settled(ext_ws.id, {
      pr_state = make_verified_pr_state(ext_ws),
    })
    assert(e_eval.settled == false and e_eval.changed == false)
    assert(e_eval.reason == "unsupported_kind")
    assert(#events == 0)
  end)
end)

test("settled: managed manual park, reactivate, idempotency, and history preservation", function()
  helpers.with_workspace({
    prefix = "ws-settled-manual",
    external_temp = true,
  }, function(ctx)
    local comments = require("pide.comments")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local wt_base = ctx.track_path(helpers.make_external_temp_dir("ws-settled-wt"))
    local managed = assert(workspace.create_managed({
      source_root = ctx.repo,
      branch = "feat/manual-park",
      name = "Park Target",
      worktree_base = wt_base,
      silent = true,
    }))
    assert(workspace.switch(managed.id))

    local th = assert(thread.create({ ws_id = managed.id, title = "Keep History" }))
    local c = assert(comments.create_comment({
      ws_id = managed.id,
      file = "README.md",
      start_line = 1,
      end_line = 1,
      text = "keep this comment",
    }))
    local managed_tab = managed.tabpage

    local events = {}
    workspace.on_event(function(ev)
      if ev.type == "workspace_settled" or ev.type == "workspace_reactivated" then
        table.insert(events, ev)
      end
    end)

    vim.cmd("PideWorkspacePark")
    assert(managed.settled == true and managed.settled_reason == "manual")
    assert(type(managed.settled_at) == "number")
    assert(managed.archived == false)
    assert(vim.fn.isdirectory(managed.root) == 1)
    assert(managed.store.closed == false)
    assert(managed.tabpage == managed_tab)
    assert(#events == 1 and events[1].type == "workspace_settled" and events[1].reason == "manual")

    -- Idempotent second park emits no duplicate event.
    assert(workspace.park(managed.id) == managed)
    assert(#events == 1)

    assert(workspace.reactivate(managed.id) == managed)
    assert(managed.settled == false and managed.settled_reason == nil and managed.settled_at == nil)
    assert(#events == 2 and events[2].type == "workspace_reactivated")

    -- Idempotent second reactivate and touch_activity on unsettled emit no duplicate event.
    assert(workspace.reactivate(managed.id) == managed)
    assert(workspace.touch_activity(managed.id, "manual") == false)
    assert(#events == 2)

    -- Thread and comment history remain intact.
    assert(thread.get(th.id) ~= nil)
    assert(comments.get(c.id) ~= nil)
    local disk_meta = assert(managed.store:read_json("artifacts/workspace.json"))
    assert(disk_meta.settled == false and disk_meta.settled_reason == nil)
  end)
end)

test("settled: tabline badge, menu visibility, and reactivate picker keep focus", function()
  helpers.with_workspace({
    prefix = "ws-settled-ui",
    external_temp = true,
  }, function(ctx)
    local menus = require("pide.menus")
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    local wt_base = ctx.track_path(helpers.make_external_temp_dir("ws-settled-wt"))
    local managed = assert(workspace.create_managed({
      source_root = ctx.repo,
      branch = "feat/ui-park",
      name = "UI Park Target",
      worktree_base = wt_base,
      silent = true,
    }))
    assert(workspace.switch(managed.id))
    ui.enable()

    local items_before = menus.list_items({ ws_id = managed.id })
    local has_park_before, has_react_before = false, false
    for _, it in ipairs(items_before) do
      if it.id == "workspace_park" then
        has_park_before = true
      elseif it.id == "workspace_reactivate" then
        has_react_before = true
      end
    end
    assert(has_park_before and not has_react_before)

    assert(workspace.park(managed.id))

    local tabline_settled = ui._render_tabline()
    assert(
      tabline_settled:find("[settled]", 1, true),
      "tabline missing [settled]: " .. tabline_settled
    )

    -- Switch back to Default; tabline reports 1 settled without stealing focus on reactivate.
    assert(workspace.switch(ctx.ws.id))
    local tab_before = vim.api.nvim_get_current_tabpage()
    local win_before = vim.api.nvim_get_current_win()
    local default_tabline = ui._render_tabline()
    assert(
      default_tabline:find("1 settled", 1, true),
      "tabline missing settled count: " .. default_tabline
    )

    local items_after_park = menus.list_items({ ws_id = ctx.ws.id })
    local has_react_after = false
    for _, it in ipairs(items_after_park) do
      if it.id == "workspace_reactivate" then
        has_react_after = true
      end
    end
    assert(has_react_after)

    -- Open reactivate picker and select entry via <CR>; focus stays on Default workspace.
    local picker = assert(menus.workspace_reactivate())
    assert(picker and picker.win and vim.api.nvim_win_is_valid(picker.win))
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "xt", false)
    assert(managed.settled == false and managed.settled_reason == nil and managed.settled_at == nil)
    assert(vim.api.nvim_get_current_tabpage() == tab_before)
    assert(vim.api.nvim_get_current_win() == win_before)
    assert(workspace.current().id == ctx.ws.id)
  end)
end)

test(
  "settled: legacy metadata defaults to unsettled and settled state restores across reopen",
  function()
    helpers.with_workspace({
      prefix = "ws-settled-persist",
      external_temp = true,
    }, function(ctx)
      local pide = require("pide")
      local workspace = require("pide.workspace")

      local wt_base = ctx.track_path(helpers.make_external_temp_dir("ws-settled-wt"))
      local managed = assert(workspace.create_managed({
        source_root = ctx.repo,
        branch = "feat/legacy-meta",
        name = "Legacy Managed",
        worktree_base = wt_base,
        silent = true,
      }))
      local managed_root = managed.root
      local meta_path = managed_root .. "/.pide/artifacts/workspace.json"

      -- Write legacy metadata omitting settled fields and carrying an extra custom field.
      vim.fn.writefile({
        vim.json.encode({
          kind = "managed",
          name = "Legacy Managed",
          branch = "feat/legacy-meta",
          archived = false,
          custom_tag = "preserve-me",
        }),
      }, meta_path)
      local raw_before = table.concat(vim.fn.readfile(meta_path), "\n")

      pide.reset_all()
      pide.setup()
      local reopened = assert(workspace.open_managed(managed_root, { silent = true }))
      assert(reopened.settled == false)
      assert(reopened.settled_at == nil and reopened.settled_reason == nil)
      assert(table.concat(vim.fn.readfile(meta_path), "\n") == raw_before)

      -- Park, verify extra field preserved, restart, and confirm settled state restores.
      assert(workspace.park(reopened.id))
      local after_park = assert(reopened.store:read_json("artifacts/workspace.json"))
      assert(after_park.settled == true and after_park.settled_reason == "manual")
      assert(after_park.custom_tag == "preserve-me")

      pide.reset_all()
      pide.setup()
      local restored = assert(workspace.open_managed(managed_root, { silent = true }))
      assert(restored.settled == true and restored.settled_reason == "manual")
      assert(type(restored.settled_at) == "number")
    end)
  end
)

test(
  "settled: read-only workspace and corrupt or unknown-version metadata refuse mutations",
  function()
    helpers.with_workspace({
      prefix = "ws-settled-guard",
      external_temp = true,
    }, function(ctx)
      local workspace = require("pide.workspace")
      helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")

      local wt_base = ctx.track_path(helpers.make_external_temp_dir("ws-settled-wt"))
      local managed = assert(workspace.create_managed({
        source_root = ctx.repo,
        branch = "feat/guard-meta",
        name = "Guard Meta",
        worktree_base = wt_base,
        silent = true,
      }))
      local meta_path = managed.root .. "/.pide/artifacts/workspace.json"
      local events = {}
      workspace.on_event(function(ev)
        if ev.type == "workspace_settled" or ev.type == "workspace_reactivated" then
          table.insert(events, ev)
        end
      end)

      -- Read-only workspace refuses park and auto-settle.
      managed.read_only = true
      managed.store.read_only = true
      local ro_park, ro_err = workspace.park(managed.id)
      assert(ro_park == nil and ro_err == "read_only")
      local ro_eval = workspace.evaluate_settled(managed.id, {
        pr_state = make_verified_pr_state(managed),
      })
      assert(
        ro_eval.settled == false and ro_eval.changed == false and ro_eval.reason == "read_only"
      )
      assert(#events == 0)

      -- Restore writable and corrupt workspace.json with invalid JSON.
      managed.read_only = false
      managed.store.read_only = false
      vim.fn.writefile({ "{corrupt-json" }, meta_path)
      local c_park, c_err = workspace.park(managed.id)
      assert(c_park == nil and type(c_err) == "string")
      assert(managed.settled == false)
      assert(table.concat(vim.fn.readfile(meta_path), "\n") == "{corrupt-json")
      local c_eval = workspace.evaluate_settled(managed.id, {
        pr_state = make_verified_pr_state(managed),
      })
      assert(c_eval.settled == false and c_eval.reason == "persist_failed")
      assert(table.concat(vim.fn.readfile(meta_path), "\n") == "{corrupt-json")
      assert(#events == 0)

      -- Unknown metadata version is also preserved untouched.
      local unknown_ver = vim.json.encode({ version = 99, kind = "managed", name = "Future" })
      vim.fn.writefile({ unknown_ver }, meta_path)
      local v_park, v_err = workspace.park(managed.id)
      assert(v_park == nil and type(v_err) == "string" and v_err:find("version", 1, true))
      assert(managed.settled == false)
      assert(table.concat(vim.fn.readfile(meta_path), "\n") == unknown_ver)
      assert(#events == 0)
    end)
  end
)

test(
  "settled: BufWritePost, switch, thread, background, and subagent reactivate settled workspace",
  function()
    helpers.with_workspace({
      prefix = "ws-settled-activity",
      external_temp = true,
    }, function(ctx)
      local background = require("pide.background")
      local subagents = require("pide.subagents")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local wt_base = ctx.track_path(helpers.make_external_temp_dir("ws-settled-wt"))
      local managed = assert(workspace.create_managed({
        source_root = ctx.repo,
        branch = "feat/activity-touch",
        name = "Activity Touch",
        worktree_base = wt_base,
        silent = true,
      }))

      -- 1. Explicit workspace.switch reactivates settled workspace.
      assert(workspace.park(managed.id))
      assert(managed.settled == true)
      assert(workspace.switch(managed.id))
      assert(managed.settled == false)

      -- 2. File save (BufWritePost) reactivates settled workspace.
      local file = managed.root .. "/README.md"
      vim.cmd("edit " .. vim.fn.fnameescape(file))
      assert(workspace.park(managed.id))
      assert(managed.settled == true)
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { "saved line" })
      vim.cmd("silent write")
      assert(managed.settled == false)

      -- 3. New thread message reactivates settled workspace.
      local th = assert(thread.create({ ws_id = managed.id, title = "Touch Thread" }))
      assert(workspace.park(managed.id))
      assert(managed.settled == true)
      assert(thread.send(th.id, "wake up workspace"))
      assert(managed.settled == false)
      helpers.wait_for(function()
        return thread.get(th.id).status ~= "running"
      end, 5000, "thread settle")

      -- 4. Background task start reactivates settled workspace.
      assert(workspace.park(managed.id))
      assert(managed.settled == true)
      local bg = assert(background.start({
        ws_id = managed.id,
        command = { helpers.PYTHON, "-c", "print('hi')" },
        reason = "activity touch test",
      }))
      assert(managed.settled == false)
      helpers.wait_for(function()
        local cur = background.get(bg.task_id)
        return cur and cur.status ~= "running"
      end, 5000, "background task finish")

      -- 5. Subagent start reactivates settled workspace.
      assert(workspace.park(managed.id))
      assert(managed.settled == true)
      local run = assert(subagents.spawn({
        goal = "inspect README",
      }, {
        source_workspace_id = managed.id,
        parent_thread_id = th.id,
      }))
      assert(managed.settled == false)
      helpers.wait_for(function()
        local cur = subagents.get(run.run_id)
        return cur and cur.status ~= "running" and cur.status ~= "queued"
      end, 5000, "subagent finish")
    end)
  end
)

test("settled: workspace.reset() cleans up BufWritePost autocmd group", function()
  helpers.with_workspace({
    prefix = "ws-settled-reset-autocmd",
    external_temp = true,
  }, function()
    local workspace = require("pide.workspace")
    assert(vim.fn.exists("#PideWorkspaceTabs") == 1)
    workspace.reset()
    assert(vim.fn.exists("#PideWorkspaceTabs") == 0)
  end)
end)

test(
  "settled: busy, dirty, unsaved buffer, active delivery, and unknown status block auto-settle",
  function()
    helpers.with_workspace({
      prefix = "ws-settled-blockers",
      external_temp = true,
    }, function(ctx)
      local workspace = require("pide.workspace")
      helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")

      local wt_base = ctx.track_path(helpers.make_external_temp_dir("ws-settled-wt"))
      local managed = assert(workspace.create_managed({
        source_root = ctx.repo,
        branch = "feat/blockers",
        name = "Blockers",
        worktree_base = wt_base,
        silent = true,
      }))
      assert(workspace.switch(managed.id))

      local pr_state = make_verified_pr_state(managed)
      local tasks_resp = {
        threads = {},
        deliveries = {},
        subagents = {},
        background = {},
        thread_state = "loaded",
        query_failed = false,
        query_errors = {},
      }
      workspace.set_active_tasks_provider(function()
        return tasks_resp
      end)

      -- Running thread blocks.
      tasks_resp.threads = { { id = "t1", status = "running" } }
      assert(workspace.evaluate_settled(managed.id, { pr_state = pr_state }).reason == "busy")

      -- Needs-input thread blocks.
      tasks_resp.threads = { { id = "t1", status = "needs_input" } }
      assert(workspace.evaluate_settled(managed.id, { pr_state = pr_state }).reason == "busy")
      tasks_resp.threads = {}

      -- Active delivery blocks.
      tasks_resp.deliveries = { { thread_id = "t1", kind = "in_flight" } }
      assert(workspace.evaluate_settled(managed.id, { pr_state = pr_state }).reason == "busy")
      tasks_resp.deliveries = {}

      -- Active subagent blocks.
      tasks_resp.subagents = { { run_id = "r1", status = "running" } }
      assert(workspace.evaluate_settled(managed.id, { pr_state = pr_state }).reason == "busy")
      tasks_resp.subagents = {}

      -- Active background job blocks.
      tasks_resp.background = { { id = "bg1", status = "running" } }
      assert(workspace.evaluate_settled(managed.id, { pr_state = pr_state }).reason == "busy")
      tasks_resp.background = {}

      -- Unknown / failed task query blocks.
      tasks_resp.query_failed = true
      assert(
        workspace.evaluate_settled(managed.id, { pr_state = pr_state }).reason == "status_unknown"
      )
      tasks_resp.query_failed = false

      -- Dirty working tree (untracked file) blocks.
      local dirty_file = managed.root .. "/untracked.tmp"
      vim.fn.writefile({ "dirty" }, dirty_file)
      assert(
        workspace.evaluate_settled(managed.id, { pr_state = pr_state }).reason == "dirty_worktree"
      )
      vim.fn.delete(dirty_file)

      -- Unsaved modified buffer blocks.
      vim.cmd("edit " .. vim.fn.fnameescape(managed.root .. "/README.md"))
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { "unsaved edit" })
      assert(vim.bo.modified == true)
      assert(
        workspace.evaluate_settled(managed.id, { pr_state = pr_state }).reason == "unsaved_buffers"
      )
      vim.cmd("edit!")
      assert(managed.settled == false)

      -- Once clean and idle, settles cleanly.
      local ok_res = workspace.evaluate_settled(managed.id, { pr_state = pr_state })
      assert(ok_res.settled == true and ok_res.changed == true and ok_res.reason == "pr_merged")
    end)
  end
)

test(
  "settled: no PR, non-terminal PR, stale cache, and identity mismatch never auto-settle",
  function()
    helpers.with_workspace({
      prefix = "ws-settled-pr-guards",
      external_temp = true,
    }, function(ctx)
      local workspace = require("pide.workspace")
      helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")

      local wt_base = ctx.track_path(helpers.make_external_temp_dir("ws-settled-wt"))
      local managed = assert(workspace.create_managed({
        source_root = ctx.repo,
        branch = "feat/pr-guards",
        name = "PR Guards",
        worktree_base = wt_base,
        silent = true,
      }))

      -- No PR never auto-settles regardless of timestamp age.
      local no_pr = make_verified_pr_state(managed, {
        status = "no_pr",
        pr = "__NIL__",
        sampled_at = 1,
      })
      assert(workspace.evaluate_settled(managed.id, { pr_state = no_pr }).reason == "pr_not_ready")

      -- Unknown status never auto-settles.
      local unknown = make_verified_pr_state(managed, { status = "unknown", pr = "__NIL__" })
      assert(
        workspace.evaluate_settled(managed.id, { pr_state = unknown }).reason == "pr_not_ready"
      )

      -- Open / merge-requested PR never auto-settles.
      local open_pr = make_verified_pr_state(managed, { pr = { state = "OPEN" } })
      assert(
        workspace.evaluate_settled(managed.id, { pr_state = open_pr }).reason == "pr_not_terminal"
      )
      local req_pr = make_verified_pr_state(managed, { pr = { state = "MERGE_REQUESTED" } })
      assert(
        workspace.evaluate_settled(managed.id, { pr_state = req_pr }).reason == "pr_not_terminal"
      )

      -- Stale cache never auto-settles.
      local stale_pr = make_verified_pr_state(managed, { stale = true })
      assert(workspace.evaluate_settled(managed.id, { pr_state = stale_pr }).reason == "pr_stale")

      -- Wrong workspace id / repo / branch never auto-settle.
      local wrong_ws = make_verified_pr_state(managed, { target = { ws_id = "ws-other" } })
      assert(
        workspace.evaluate_settled(managed.id, { pr_state = wrong_ws }).reason
          == "workspace_instance_mismatch"
      )
      local wrong_repo = make_verified_pr_state(managed, {
        pr = { base_repo = "other/repo", repo = "other/repo" },
        target = { repo = "other/repo" },
      })
      assert(
        workspace.evaluate_settled(managed.id, { pr_state = wrong_repo }).reason == "repo_mismatch"
      )

      local wrong_branch = make_verified_pr_state(managed, {
        pr = { head_ref = "feat/other" },
        target = { branch = "feat/other" },
      })
      assert(
        workspace.evaluate_settled(managed.id, { pr_state = wrong_branch }).reason
          == "branch_mismatch"
      )
      assert(managed.settled == false)
    end)
  end
)

test(
  "storage.ensure_git_exclude writes info/exclude via common_dir for main repo and linked worktree",
  function()
    with_repo("storage-common-dir", function(repo, track, ctx)
      local storage = require("pide.workspace.storage")

      local wt_dir = helpers.make_linked_worktree(
        repo,
        track(helpers.make_external_temp_dir("storage-wt-exclude")) .. "/wt",
        "feat/wt-exclude"
      )
      local common_dir =
        assert(util.resolve_path(repo, helpers.git(repo, "rev-parse", "--git-common-dir")))
      local exclude_path = common_dir .. "/info/exclude"
      helpers.rm_rf(exclude_path)

      local tracker = helpers.track_git_spawns(ctx)
      local ok_wt, err_wt = storage.ensure_git_exclude(wt_dir, common_dir)
      local ok_main, err_main = storage.ensure_git_exclude(repo, common_dir)
      tracker.stop()

      assert(ok_wt == true, tostring(err_wt))
      assert(ok_main == true, tostring(err_main))
      assert(tracker.count() == 0)

      local count = 0
      for _, line in ipairs(vim.fn.readfile(exclude_path)) do
        if vim.trim(line) == ".pide/" then
          count = count + 1
        end
      end
      assert(count == 1)

      -- Standalone fallback without common_dir continues to work.
      helpers.rm_rf(exclude_path)
      local ok_fallback, err_fallback = storage.ensure_git_exclude(wt_dir)
      assert(ok_fallback == true, tostring(err_fallback))
      assert(helpers.read_file(exclude_path):find(".pide/", 1, true) ~= nil)
    end)
  end
)

test("workspace.open_default handles unborn-HEAD empty repo without error", function()
  helpers.with_workspace({
    prefix = "ws-unborn-head",
    external_temp = true,
    setup = false,
    create_repo = false,
  }, function(ctx)
    local workspace = require("pide.workspace")
    local empty_repo = ctx.run_dir .. "/empty"
    mkdir_p(empty_repo)
    helpers.git(empty_repo, "init", "-b", "main", "--template=" .. tests_dir .. "/git_template")

    local ws, open_err =
      workspace.open_default(empty_repo, { silent = true, skip_git_cache_refresh = true })
    assert(ws ~= nil, tostring(open_err))
    assert(ws.kind == "default")
    assert(ws.branch == "HEAD")
    assert(ws.base_ref == nil)
    assert(ws.project_id ~= nil)

    local exclude_path = ws.project_id .. "/info/exclude"
    assert(helpers.read_file(exclude_path):find(".pide/", 1, true) ~= nil)
  end)
end)

test("workspace.open_default minimizes git spawns and refreshes git status cache", function()
  with_repo("ws-open-spawns", function(repo, _, ctx)
    local workspace = require("pide.workspace")
    local tracker = helpers.track_git_spawns(ctx)

    local ws = assert(workspace.open_default(repo, { silent = true }))
    tracker.stop()

    local had_status = false
    for _, line in ipairs(tracker.lines) do
      if line:find("status --porcelain=v2", 1, true) then
        had_status = true
      end
    end

    assert(ws.branch == "main")
    assert(tracker.count() == 2)
    assert(had_status == true)
  end)
end)

test("workspace.open_default with skip_git_cache_refresh avoids status spawn", function()
  with_repo("ws-open-spawns-quiet", function(repo, _, ctx)
    local workspace = require("pide.workspace")
    local tracker = helpers.track_git_spawns(ctx)

    local ws =
      assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
    tracker.stop()

    assert(ws.branch == "main")
    assert(tracker.count() == 1)
    assert(assert(workspace.get_cached_status(ws.id)).status == "unknown")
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

print(string.format("workspace tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
