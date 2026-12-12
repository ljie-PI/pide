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
      vim.fn.writefile({ '{"partial":' }, pide_dir .. "/threads.json.tmp.99999.1")
      vim.fn.writefile({ "half" }, pide_dir .. "/comments.json.tmp")
      vim.fn.writefile({ "nested" }, pide_dir .. "/artifacts/note.json.tmp.1")

      local store, open_err = storage.open(repo)
      assert(store, "expected store, got error: " .. tostring(open_err))
      assert(not store.read_only)

      for _, sub in ipairs({ "artifacts", "plans", "sessions" }) do
        assert(vim.fn.isdirectory(pide_dir .. "/" .. sub) == 1, "missing subdir: " .. sub)
      end
      assert(vim.fn.filereadable(pide_dir .. "/threads.json.tmp.99999.1") == 0)
      assert(vim.fn.filereadable(pide_dir .. "/comments.json.tmp") == 0)
      assert(vim.fn.filereadable(pide_dir .. "/artifacts/note.json.tmp.1") == 0)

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

      vim.fn.writefile({ '{"threads": "trun' }, pide_dir .. "/threads.json.tmp.1234.9")
      vim.fn.writefile({ "{bad-json" }, pide_dir .. "/broken.json")

      local reopened = assert(storage.open(repo, { silent = true }))
      assert(vim.fn.filereadable(pide_dir .. "/threads.json.tmp.1234.9") == 0)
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

test("lock acquire refuses alive and foreign lockfiles without deleting them", function()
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

    local line = ui._render_tabline()
    assert(line:find("API Work", 1, true), "missing workspace name: " .. line)
    assert(line:find("feat/api", 1, true), "missing branch: " .. line)
    assert(line:find("(main)", 1, true), "missing base ref: " .. line)
    assert(line:find("↑1/↓1", 1, true), "missing ahead/behind indicator: " .. line)
    assert(line:find("*", 1, true), "missing dirty marker: " .. line)

    local clean_seg = ui.format_workspace_status(managed, {
      branch = "feat/api",
      base_ref = "main",
      ahead = 0,
      behind = 0,
      dirty = false,
    })
    assert(not clean_seg:find("↑", 1, true) and not clean_seg:find("↓", 1, true))
    assert(not clean_seg:find("*", 1, true))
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
