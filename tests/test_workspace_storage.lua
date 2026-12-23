local lock = require("pide.workspace.lock")
local storage = require("pide.workspace.storage")
local util = require("pide.util")

local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local uv = vim.uv
local suite = helpers.new_suite("workspace_storage")

local function mkdir_p(path)
  vim.fn.mkdir(path, "p")
end

local function write_bytes(path, content)
  mkdir_p(vim.fn.fnamemodify(path, ":h"))
  local f = assert(io.open(path, "wb"))
  f:write(content)
  f:close()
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

local function count_exclude_entries(exclude_path)
  local count = 0
  for _, line in ipairs(vim.fn.readfile(exclude_path)) do
    if vim.trim(line) == ".pide/" then
      count = count + 1
    end
  end
  return count
end

local function build_stale_race_child_a(repo, lock_path, a_paused, b_reclaimed, a_done)
  return string.format(
    [[
    local fs = require("pide.workspace.fs")
    local storage = require("pide.workspace.storage")
    local uv = vim.uv
    local s = storage.open(%q, {
      silent = true,
      on_before_reclaim = function()
        assert(fs.write_file_atomic(%q, "ready\n", true))
        local ok = vim.wait(10000, function()
          return uv.fs_stat(%q) ~= nil
        end, 10)
        assert(ok, "timed out waiting for child B to reclaim lock")
      end,
    })

    local b_info = assert(vim.json.decode((assert(fs.read_file(%q)))))
    assert(s.read_only == true, "child A must degrade to read-only after child B reclaims")
    assert(s.lock_owner ~= nil, "child A must report lock_owner")
    assert(s.lock_owner.pid == b_info.pid, "child A must report child B pid")
    assert(s.lock_owner.nonce == b_info.nonce, "child A must report child B nonce")

    local wrote, werr = s:write_json("threads.json", {
      threads = { { id = "from-a" } },
      writer = "A",
    })
    assert(wrote == false, "read-only loser write must fail")
    assert(werr == "read_only", "read-only loser write must return read_only")

    local on_disk = assert(vim.json.decode((assert(fs.read_file(%q)))))
    assert(on_disk.pid == b_info.pid)
    assert(on_disk.nonce == b_info.nonce)
    s:close()

    local after_close = assert(vim.json.decode((assert(fs.read_file(%q)))))
    assert(after_close.pid == b_info.pid)
    assert(after_close.nonce == b_info.nonce)
    assert(fs.write_file_atomic(%q, "done\n", true))
    ]],
    repo,
    a_paused,
    b_reclaimed,
    b_reclaimed,
    lock_path,
    lock_path,
    a_done
  )
end

local function build_stale_race_child_b(repo, lock_path, reclaim_path, b_reclaimed, a_done)
  return string.format(
    [[
    local fs = require("pide.workspace.fs")
    local storage = require("pide.workspace.storage")
    local uv = vim.uv
    local s = storage.open(%q, { silent = true })
    assert(s.read_only == false, "child B must acquire writable lock")
    assert(uv.fs_stat(%q) == nil, "lock.reclaim must be released after reclaim")
    assert(s:write_json("threads.json", {
      threads = { { id = "from-b-1" } },
      writer = "B1",
    }))

    local b_lock = assert(vim.json.decode((assert(fs.read_file(%q)))))
    assert(b_lock.pid == vim.fn.getpid())
    assert(fs.write_file_atomic(%q, vim.json.encode(b_lock), true))

    local ok = vim.wait(10000, function()
      return uv.fs_stat(%q) ~= nil
    end, 10)
    assert(ok, "timed out waiting for child A to finish read-only verification")

    local still_lock = assert(vim.json.decode((assert(fs.read_file(%q)))))
    assert(still_lock.pid == b_lock.pid)
    assert(still_lock.nonce == b_lock.nonce)
    assert(s:read_json("threads.json").writer == "B1")
    assert(s:write_json("threads.json", {
      threads = { { id = "from-b-2" } },
      writer = "B2",
    }))
    s:close()
    assert(uv.fs_stat(%q) == nil)
    assert(uv.fs_stat(%q) == nil)
    ]],
    repo,
    reclaim_path,
    lock_path,
    b_reclaimed,
    a_done,
    lock_path,
    lock_path,
    reclaim_path
  )
end

local function build_reclaim_holder_script(repo, a_holding, b_done)
  return string.format(
    [[
    local fs = require("pide.workspace.fs")
    local storage = require("pide.workspace.storage")
    local uv = vim.uv
    local s = storage.open(%q, {
      silent = true,
      on_reclaim_acquired = function()
        assert(fs.write_file_atomic(%q, tostring(vim.fn.getpid()), true))
        local ok = vim.wait(10000, function()
          return uv.fs_stat(%q) ~= nil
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
end

local function build_reclaim_contender_script(repo, reclaim_path, expected_pid, b_done)
  return string.format(
    [[
    local fs = require("pide.workspace.fs")
    local storage = require("pide.workspace.storage")
    local uv = vim.uv
    local s = storage.open(%q, { silent = true })
    assert(s.read_only == true, "child B must fail closed while lock.reclaim is held")
    assert(s.lock_owner ~= nil)
    assert(s.lock_owner.pid == %d)
    assert(type(s.lock_reason) == "string")
    assert(s.lock_reason:find("lock.reclaim", 1, true) ~= nil)
    assert(s.lock_reason:find(tostring(%d), 1, true) ~= nil)
    assert(uv.fs_stat(%q) ~= nil, "contender must never race-delete lock.reclaim")
    s:close()
    assert(fs.write_file_atomic(%q, "done\n", true))
    ]],
    repo,
    expected_pid,
    expected_pid,
    reclaim_path,
    b_done
  )
end

suite.test(
  "storage.open creates .pide subdirs, writes JSON atomically, and hides .pide from git",
  function()
    with_repo("storage-init", function(repo)
      local pide_dir = repo .. "/.pide"
      local store = assert(storage.open(repo, { silent = true }))
      helpers.assert_eq(store.read_only, false)
      helpers.assert_eq(vim.fn.isdirectory(pide_dir .. "/artifacts"), 1)
      helpers.assert_eq(vim.fn.isdirectory(pide_dir .. "/plans"), 1)
      helpers.assert_eq(vim.fn.isdirectory(pide_dir .. "/sessions"), 1)

      helpers.assert_eq(store:write_json("threads.json", { threads = { { id = "t1" } } }), true)
      helpers.assert_eq(store:write_json("comments.json", { comments = {} }), true)
      local loaded = assert(store:read_json("threads.json"))
      helpers.assert_eq(loaded.threads[1].id, "t1")
      helpers.assert_eq(store:read_json("missing.json", { empty = true }).empty, true)
      helpers.assert_eq(helpers.git(repo, "status", "--short"), "")

      helpers.assert_eq(storage.ensure_git_exclude(repo), true)
      local exclude_path =
        util.resolve_path(repo, helpers.git(repo, "rev-parse", "--git-path", "info/exclude"))
      helpers.assert_eq(count_exclude_entries(exclude_path), 1)
      store:close()
    end)
  end
)

suite.test(
  "store:close runs on_before_close hooks, flushes debounced writes, and rejects later writes",
  function()
    with_repo("storage-close-flush", function(repo)
      local store = assert(storage.open(repo, { silent = true }))
      local flushed_before_close = false
      store:on_before_close(function(s)
        flushed_before_close = true
        assert(s:write_json("final.json", { ok = true }))
      end)
      assert(store:write_json_debounced("stream.json", { seq = 1 }, 500))
      assert(store:write_json_debounced("stream.json", { seq = 2 }, 500))
      store:close()

      helpers.assert_eq(flushed_before_close, true)
      local closed_ok, closed_err = store:write_json("threads.json", { after_close = true })
      helpers.assert_eq(closed_ok, false)
      helpers.assert_eq(closed_err, "closed")

      local reopened = assert(storage.open(repo, { silent = true }))
      helpers.assert_eq(assert(reopened:read_json("stream.json")).seq, 2)
      helpers.assert_eq(assert(reopened:read_json("final.json")).ok, true)
      reopened:close()
    end)
  end
)

suite.test(
  "storage.read_json distinguishes missing, unreadable directory, unreadable perms, and corrupt",
  function()
    with_repo("storage-read-status", function(repo, _, ctx)
      local store = assert(storage.open(repo, { silent = true }))

      local def, def_err, def_status = store:read_json("absent.json", { fallback = true })
      helpers.assert_eq(def.fallback, true)
      helpers.assert_eq(def_err, nil)
      helpers.assert_eq(def_status, "missing")
      helpers.assert_eq(store:file_status("absent.json"), "missing")

      mkdir_p(repo .. "/.pide/dir-as-file.json")
      local dir_val, _, dir_status = store:read_json("dir-as-file.json", { fallback = true })
      helpers.assert_eq(dir_val, nil)
      helpers.assert_eq(dir_status, "read_error")
      helpers.assert_eq(store:file_status("dir-as-file.json"), "error")

      vim.fn.writefile({ "{not-json" }, repo .. "/.pide/bad.json")
      local bad_val, _, bad_status = store:read_json("bad.json", { fallback = true })
      helpers.assert_eq(bad_val, nil)
      helpers.assert_eq(bad_status, "corrupt")
      helpers.assert_eq(store:file_status("bad.json"), "exists")

      if not util.is_windows() and uv.getuid and uv.getuid() ~= 0 then
        local perm_path = repo .. "/.pide/no-read.json"
        vim.fn.writefile({ '{"ok":true}' }, perm_path)
        ctx.on_cleanup("restore chmod on no-read.json", function()
          pcall(uv.fs_chmod, perm_path, tonumber("600", 8))
        end)
        uv.fs_chmod(perm_path, 0)
        local perm_val, _, perm_status = store:read_json("no-read.json", { fallback = true })
        helpers.assert_eq(perm_val, nil)
        helpers.assert_eq(perm_status, "read_error")
      end

      store:close()
    end)
  end
)

suite.test(
  "stale debounced write after cancel and reopen does not overwrite reopened state",
  function()
    with_repo("storage-stale-debounce", function(repo)
      local store1 = assert(storage.open(repo, { silent = true }))
      assert(store1:write_json_debounced("debounce.json", { state = "stale" }, 40))
      store1:cancel_pending("debounce.json")
      store1:close()

      local store2 = assert(storage.open(repo, { silent = true }))
      assert(store2:write_json("debounce.json", { state = "reopened" }))
      vim.wait(120)

      local disk = assert(store2:read_json("debounce.json", nil))
      helpers.assert_eq(disk.state, "reopened")
      store2:close()
    end)
  end
)

suite.test(
  "storage.ensure_git_exclude writes info/exclude via common_dir with zero git spawns",
  function()
    with_repo("storage-common-dir", function(repo, track, ctx)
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

      helpers.assert_eq(ok_wt, true, tostring(err_wt))
      helpers.assert_eq(ok_main, true, tostring(err_main))
      helpers.assert_eq(tracker.count(), 0)
      helpers.assert_eq(count_exclude_entries(exclude_path), 1)

      helpers.rm_rf(exclude_path)
      local ok_fallback, err_fallback = storage.ensure_git_exclude(wt_dir)
      helpers.assert_eq(ok_fallback, true, tostring(err_fallback))
      helpers.assert_contains(helpers.read_file(exclude_path), ".pide/")
    end)
  end
)

suite.test(
  "index_guard clears wired_stores on real store close so closed stores can be collected",
  function()
    with_repo("index-guard-gc", function(repo)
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
      helpers.assert_eq(weak_probe.store, nil)
      guard.reset()
    end)
  end
)

suite.test(
  "single-writer lock degrades second live nvim to read-only without mutating disk",
  function()
    with_repo("lock-live", function(repo)
      local store = assert(storage.open(repo, { silent = true }))
      helpers.assert_eq(store.read_only, false)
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
        assert(#warnings >= 1)
        assert(warnings[1].level == vim.log.levels.WARN)
        local wrote, werr = s:write_json("threads.json", { v = 999 })
        assert(wrote == false)
        assert(werr == "read_only")
        assert(s:read_json("threads.json").v == 1)
        s:close()
        vim.cmd.qall()
        ]],
        repo
      ))

      local exclude_after = uv.fs_stat(exclude_path).mtime
      helpers.assert_eq(exclude_after.sec, exclude_before.sec)
      helpers.assert_eq(exclude_after.nsec, exclude_before.nsec)
      helpers.assert_eq(store:read_json("threads.json").v, 1)
      helpers.assert_eq(vim.fn.filereadable(repo .. "/.pide/lock"), 1)
      store:close()
      helpers.assert_eq(vim.fn.filereadable(repo .. "/.pide/lock"), 0)
    end)
  end
)

suite.test("VimLeavePre releases workspace lock cleanly on normal Neovim exit", function()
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
    helpers.assert_eq(vim.fn.filereadable(repo .. "/.pide/lock"), 0)
  end)
end)

suite.test("storage.open reclaims a stale dead-owner lockfile", function()
  with_repo("lock-stale", function(repo)
    local host = uv.os_gethostname() or "unknown"
    local lock_path = repo .. "/.pide/lock"
    write_lock_file(lock_path, { pid = 99999999, host = host, nonce = "dead-1" })

    local store = storage.open(repo, { silent = true })
    helpers.assert_eq(store.read_only, false)
    local raw = assert(vim.json.decode(helpers.read_file(lock_path)))
    helpers.assert_eq(raw.pid, vim.fn.getpid())
    helpers.assert_eq(raw.host, host)
    assert(type(raw.nonce) == "string")
    assert(raw.nonce ~= "")
    store:close()
    helpers.assert_eq(vim.fn.filereadable(lock_path), 0)
  end)
end)

suite.test("storage.open degrades to read-only on foreign-host or corrupt lockfiles", function()
  with_repo("lock-degrade", function(repo)
    local host = uv.os_gethostname() or "unknown"
    local lock_path = repo .. "/.pide/lock"
    for _, payload in ipairs({
      { pid = 12345, host = host .. "-other", nonce = "foreign-1" },
      "{not-valid-json",
    }) do
      write_lock_file(lock_path, payload)
      local ro = storage.open(repo, { silent = true })
      helpers.assert_eq(ro.read_only, true)
      helpers.assert_eq(vim.fn.filereadable(lock_path), 1)
      ro:close()
    end
  end)
end)

suite.test("lock.acquire refuses alive and foreign-host lockfiles without removing them", function()
  with_temp_dir("lock-refuse-live", function(dir)
    local pide_dir = dir .. "/.pide"
    local lock_path = pide_dir .. "/lock"
    local host = uv.os_gethostname() or "unknown"

    write_lock_file(lock_path, { pid = vim.fn.getpid(), host = host, nonce = "alive-1" })
    local alive = lock.acquire(pide_dir)
    helpers.assert_eq(alive.handle, nil)
    helpers.assert_eq(
      alive.reason,
      string.format("workspace locked by active pid %d", vim.fn.getpid())
    )
    helpers.assert_eq(alive.owner.pid, vim.fn.getpid())
    helpers.assert_eq(vim.fn.filereadable(lock_path), 1)

    write_lock_file(lock_path, { pid = vim.fn.getpid(), host = host .. "-other", nonce = "f-1" })
    local foreign = lock.acquire(pide_dir)
    helpers.assert_eq(foreign.handle, nil)
    helpers.assert_eq(
      foreign.reason,
      string.format("workspace locked by host %s", host .. "-other")
    )
    helpers.assert_eq(vim.fn.filereadable(lock_path), 1)
  end)
end)

suite.test("lock.acquire refuses out-of-range PID and unreadable directory lockfiles", function()
  with_temp_dir("lock-refuse-bad", function(dir)
    local pide_dir = dir .. "/.pide"
    local lock_path = pide_dir .. "/lock"
    local host = uv.os_gethostname() or "unknown"

    write_lock_file(lock_path, { pid = 202604160000, host = host, nonce = "oob-1" })
    local out_of_range = lock.acquire(pide_dir)
    helpers.assert_eq(out_of_range.handle, nil)
    helpers.assert_contains(out_of_range.reason, "cannot be verified as dead")
    helpers.assert_eq(vim.fn.filereadable(lock_path), 1)

    assert(uv.fs_unlink(lock_path))
    mkdir_p(lock_path)
    local unreadable = lock.acquire(pide_dir)
    helpers.assert_eq(unreadable.handle, nil)
    helpers.assert_contains(unreadable.reason, "cannot be read")
    helpers.assert_eq(vim.fn.isdirectory(lock_path), 1)
  end)
end)

suite.test(
  "lock.acquire defers to a fresh corrupt lockfile and reclaims an aged corrupt lockfile",
  function()
    with_temp_dir("lock-corrupt", function(dir)
      local pide_dir = dir .. "/.pide"
      local lock_path = pide_dir .. "/lock"

      write_lock_file(lock_path, "{half-written")
      local fresh = lock.acquire(pide_dir)
      helpers.assert_eq(fresh.handle, nil)
      helpers.assert_eq(fresh.reason, "lock contention")
      helpers.assert_eq(vim.fn.filereadable(lock_path), 1)

      local aged = os.time() - 60
      assert(uv.fs_utime(lock_path, aged, aged))
      local reclaimed = lock.acquire(pide_dir)
      assert(reclaimed.handle ~= nil)
      local raw = assert(vim.json.decode(helpers.read_file(lock_path)))
      helpers.assert_eq(raw.pid, vim.fn.getpid())
      reclaimed.handle:release()
      helpers.assert_eq(vim.fn.filereadable(lock_path), 0)
    end)
  end
)

suite.test("lock release only unlinks the lockfile owned by the handle nonce", function()
  with_temp_dir("lock-release", function(dir)
    local pide_dir = dir .. "/.pide"
    local lock_path = pide_dir .. "/lock"

    local acquired = assert(lock.acquire(pide_dir).handle)
    write_lock_file(lock_path, {
      pid = 99999999,
      host = uv.os_gethostname() or "unknown",
      nonce = "not-ours",
    })
    acquired:release()
    helpers.assert_eq(vim.fn.filereadable(lock_path), 1)

    local reclaimed = assert(lock.acquire(pide_dir).handle)
    reclaimed:release()
    helpers.assert_eq(vim.fn.filereadable(lock_path), 0)
  end)
end)

suite.test(
  "stale-lock reclamation race across two child processes allows only one writer",
  function()
    with_repo("lock-stale-race", function(repo, track, ctx)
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
        build_stale_race_child_a(repo, lock_path, a_paused, b_reclaimed, a_done)
      )
      helpers.wait_for(function()
        return uv.fs_stat(a_paused) ~= nil
      end, 10000, "child A must pause before stale-lock reclamation")

      local child_b = start_tracked_child(
        ctx,
        "cleanup child_b",
        build_stale_race_child_b(repo, lock_path, reclaim_path, b_reclaimed, a_done)
      )
      helpers.wait_child_nvim(child_a, 15000)
      helpers.wait_child_nvim(child_b, 15000)

      helpers.assert_eq(uv.fs_stat(lock_path), nil)
      helpers.assert_eq(uv.fs_stat(reclaim_path), nil)
      local reopened = assert(storage.open(repo, { silent = true }))
      helpers.assert_eq(reopened.read_only, false)
      local final_data = assert(reopened:read_json("threads.json"))
      helpers.assert_eq(final_data.writer, "B2")
      helpers.assert_eq(final_data.threads[1].id, "from-b-2")
      reopened:close()
    end)
  end
)

suite.test("lock reclamation fails closed when another process holds lock.reclaim", function()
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
      build_reclaim_holder_script(repo, a_holding, b_done)
    )
    helpers.wait_for(function()
      return uv.fs_stat(a_holding) ~= nil
    end, 10000, "child A must acquire lock.reclaim")
    local a_pid = tonumber(vim.trim(helpers.read_file(a_holding)))

    local child_b = start_tracked_child(
      ctx,
      "cleanup contention child_b",
      build_reclaim_contender_script(repo, reclaim_path, a_pid, b_done)
    )
    helpers.wait_child_nvim(child_b, 15000)
    helpers.wait_child_nvim(child_a, 15000)
    helpers.assert_eq(uv.fs_stat(reclaim_path), nil)
    helpers.assert_eq(uv.fs_stat(lock_path), nil)
  end)
end)

suite.test(
  "lock reclamation fails closed and preserves an orphaned dead-PID lock.reclaim",
  function()
    with_temp_dir("lock-reclaim-orphan", function(dir)
      local host = uv.os_gethostname() or "unknown"
      local pide_dir = dir .. "/.pide"
      local lock_path = pide_dir .. "/lock"
      local reclaim_path = pide_dir .. "/lock.reclaim"

      write_lock_file(lock_path, { pid = 99999999, host = host, nonce = "stale-orphan-lock" })
      write_lock_file(reclaim_path, { pid = 99999998, host = host, nonce = "orphan-reclaim" })

      local orphan_res = lock.acquire(pide_dir)
      helpers.assert_eq(orphan_res.handle, nil)
      helpers.assert_eq(orphan_res.owner.pid, 99999998)
      helpers.assert_contains(orphan_res.reason, "lock.reclaim")
      assert(uv.fs_stat(reclaim_path) ~= nil)
      assert(uv.fs_stat(lock_path) ~= nil)
    end)
  end
)

suite.test(
  "lock reclamation preserves a fresh in-flight corrupt lock appearing mid-reclaim",
  function()
    with_temp_dir("lock-reclaim-inflight", function(dir)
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
      helpers.assert_eq(inflight.handle, nil)
      helpers.assert_contains(helpers.read_file(lock_path), "{in-flight-write")
      helpers.assert_eq(uv.fs_stat(reclaim_path), nil)
    end)
  end
)

suite.test(
  "lock.is_pid_confirmed_dead distinguishes dead, live, out-of-range, and infinite PIDs",
  function()
    helpers.assert_eq(lock.is_pid_confirmed_dead(99999999), true)
    helpers.assert_eq(lock.is_pid_confirmed_dead(vim.fn.getpid()), false)
    helpers.assert_eq(lock.is_pid_confirmed_dead(202604160000), false)
    helpers.assert_eq(lock.is_pid_confirmed_dead(math.huge), false)
  end
)

suite.test(
  "storage.open sweeps dead-PID atomic temps across .pide subdirs and preserves .tmp plan docs",
  function()
    helpers.with_workspace({
      prefix = "storage-sweep-dead",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")
      local dead_pid = 99999999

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
            { id = "p1", title = "Keep cache.tmp.md", status = "pending", blocked_by = {} },
          },
        })
      ))
      local synced = assert(thread.sync_plan_doc(plan_th.id))
      local plan_path = synced.path
      local plan_before = helpers.read_file(plan_path)
      helpers.assert_contains(plan_path, "/.pide/plans/cache.tmp.md")

      local pide_dir = ctx.repo .. "/.pide"
      workspace.reset()

      local sweepable = {
        pide_dir .. string.format("/threads.json.tmp.%d-111111-1", dead_pid),
        pide_dir .. string.format("/artifacts/workspace.json.tmp.%d-222222-2", dead_pid),
        pide_dir .. string.format("/plans/cache.tmp.md.tmp.%d-333333-3", dead_pid),
        pide_dir .. string.format("/sessions/dead.jsonl.tmp.%d-444444-4", dead_pid),
      }
      for _, path in ipairs(sweepable) do
        write_bytes(path, "partial\n")
      end

      for _ = 1, 2 do
        local rw = assert(storage.open(ctx.repo, { silent = true }))
        helpers.assert_eq(rw.read_only, false)
        for _, path in ipairs(sweepable) do
          helpers.assert_eq(uv.fs_lstat(path), nil, "left sweepable temp: " .. path)
        end
        helpers.assert_eq(helpers.read_file(plan_path), plan_before)
        rw:close()
      end
    end)
  end
)

suite.test(
  "storage.open preserves non-matching, live-PID, out-of-range PID, nested, and symlink temps",
  function()
    with_repo("storage-sweep-preserve", function(repo)
      local dead_pid = 99999999
      local live_pid = vim.fn.getpid()
      local oob_pid = 202604160000
      local pide_dir = repo .. "/.pide"

      local nested_dead = pide_dir
        .. string.format("/artifacts/nested/threads.json.tmp.%d-666666-6", dead_pid)
      local preserved = {
        [pide_dir .. "/load.tmp.report.md"] = "# Root Load Report\n",
        [pide_dir .. "/artifacts/load.tmp.report.md"] = "# Artifact Load Report\n",
        [pide_dir .. "/comments.json.tmp"] = "legacy-suffix\n",
        [pide_dir .. "/threads.json.tmp.99999999.1"] = "dot-token\n",
        [pide_dir .. string.format("/artifacts/report.md.tmp.%d-555555-5", dead_pid)] = "user-md\n",
        [nested_dead] = "nested\n",
        [pide_dir .. string.format("/threads.json.tmp.%d-777777-7", live_pid)] = "live-pid-tmp\n",
        [pide_dir .. string.format("/threads.json.tmp.%d-999999-9", oob_pid)] = "oob-pid-tmp\n",
      }
      for path, content in pairs(preserved) do
        write_bytes(path, content)
      end

      local sym_target = pide_dir .. "/artifacts/symlink-target.txt"
      local sym_link = pide_dir .. string.format("/reviews.json.tmp.%d-888888-8", dead_pid)
      write_bytes(sym_target, "symlink-target-intact\n")
      local sym_created = uv.fs_symlink(sym_target, sym_link) == true

      local rw = assert(storage.open(repo, { silent = true }))
      helpers.assert_eq(rw.read_only, false)
      for path, expected in pairs(preserved) do
        helpers.assert_eq(helpers.read_file(path), expected, "altered " .. path)
      end
      if sym_created then
        local lst = uv.fs_lstat(sym_link)
        assert(lst ~= nil)
        helpers.assert_eq(lst.type, "link")
        helpers.assert_eq(helpers.read_file(sym_target), "symlink-target-intact\n")
      end
      rw:close()
    end)
  end
)

suite.test("read-only storage.open never deletes sweepable dead-PID atomic temp files", function()
  with_repo("storage-sweep-ro", function(repo)
    local dead_pid = 99999999
    local pide_dir = repo .. "/.pide"
    local lock_path = pide_dir .. "/lock"
    local dead_tmp = pide_dir .. string.format("/threads.json.tmp.%d-111111-1", dead_pid)
    write_bytes(dead_tmp, "partial\n")
    write_lock_file(lock_path, {
      pid = vim.fn.getpid(),
      host = uv.os_gethostname() or "unknown",
      nonce = "external-holder",
    })

    local ro = assert(storage.open(repo, { silent = true }))
    helpers.assert_eq(ro.read_only, true)
    assert(uv.fs_lstat(dead_tmp) ~= nil)
    helpers.assert_eq(helpers.read_file(dead_tmp), "partial\n")
    ro:close()
  end)
end)

suite.run()
