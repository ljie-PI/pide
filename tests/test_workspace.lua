local util = require("pide.util")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local uv = vim.uv

local function mkdir_p(path)
  vim.fn.mkdir(path, "p")
end

-- Keep temp roots outside REPO_ROOT so git discovery and sibling worktrees never nest in the repo.
local function make_temp_dir(prefix)
  local base = vim.fn.tempname()
  local dir = string.format("%s-%s", base, prefix or "pide")
  mkdir_p(dir)
  return uv.fs_realpath(dir) or dir
end

local function rm_rf(path)
  if path and path ~= "" and uv.fs_lstat(path) then
    assert(vim.fn.delete(path, "rf") == 0, "failed to remove temp path: " .. path)
  end
end

local function finalize(ok, err, cleanup_steps)
  local cleanup_errs = {}
  for _, step in ipairs(cleanup_steps) do
    local c_ok, c_err = pcall(step)
    if not c_ok then
      table.insert(cleanup_errs, tostring(c_err))
    end
  end
  if #cleanup_errs > 0 then
    local msg = "cleanup failed:\n  " .. table.concat(cleanup_errs, "\n  ")
    error(ok and msg or (tostring(err) .. "\n" .. msg), 0)
  end
  if not ok then
    error(err, 0)
  end
end

local function make_git_repo(prefix)
  local dir = make_temp_dir(prefix or "repo")
  local ok, repo_or_err = pcall(helpers.make_git_repo, dir, {
    files = { ["README.md"] = { "hello world" } },
  })
  if not ok then
    finalize(false, repo_or_err, {
      function()
        rm_rf(dir)
      end,
    })
  end
  return repo_or_err
end

local function write_lock_file(path, payload)
  mkdir_p(vim.fn.fnamemodify(path, ":h"))
  local content = type(payload) == "string" and payload or vim.json.encode(payload)
  vim.fn.writefile({ content }, path)
end

local function run_child_nvim(lua_code)
  local wrapped = string.format(
    [[
    local ok, err = pcall(function()
      %s
    end)
    if not ok then
      io.stderr:write(tostring(err) .. "\n")
      vim.cmd("cquit 1")
    end
    vim.cmd("qall!")
    ]],
    lua_code
  )
  local res = vim
    .system({
      "nvim",
      "--headless",
      "-u",
      helpers.REPO_ROOT .. "/tests/minimal_init.lua",
      "-c",
      "lua " .. wrapped,
    }, { cwd = helpers.REPO_ROOT, text = true })
    :wait()
  assert(
    res.code == 0,
    string.format("child nvim failed (%d): %s %s", res.code, res.stdout or "", res.stderr or "")
  )
end

local function with_repo(prefix, fn)
  local orig_cwd = vim.fn.getcwd()
  local orig_notify = vim.notify
  local repo = nil
  local extras = {}
  local function track(path)
    table.insert(extras, path)
    return path
  end

  local ok, err = pcall(function()
    repo = make_git_repo(prefix)
    fn(repo, track)
  end)

  local cleanup_steps = {
    function()
      vim.notify = orig_notify
    end,
    helpers.reset_all_modules,
    function()
      helpers.cleanup_nvim(orig_cwd)
    end,
  }
  for i = #extras, 1, -1 do
    local p = extras[i]
    table.insert(cleanup_steps, function()
      rm_rf(p)
    end)
  end
  table.insert(cleanup_steps, function()
    rm_rf(repo)
  end)
  finalize(ok, err, cleanup_steps)
end

local tests = {}

local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test(
  "storage creates .pide layout, writes JSON atomically, sweeps temp artifacts, and hides .pide",
  function()
    with_repo("storage-basic", function(repo)
      local storage = require("pide.storage")
      local pide_dir = repo .. "/.pide"
      mkdir_p(pide_dir .. "/artifacts")
      vim.fn.writefile({ '{"partial":' }, pide_dir .. "/threads.json.tmp.99999.1")
      vim.fn.writefile({ "half" }, pide_dir .. "/comments.json.tmp")
      write_lock_file(pide_dir .. "/lock.stage.old", {
        pid = 99999999,
        pgid = 99999999,
        start_time = "Mon Jan  1 00:00:00 2000",
        host = uv.os_gethostname() or "unknown",
        nonce = "stale-stage",
      })
      write_lock_file(pide_dir .. "/lock.reclaim.stage.old", {
        pid = 99999999,
        pgid = 99999999,
        start_time = "Mon Jan  1 00:00:00 2000",
        host = uv.os_gethostname() or "unknown",
        nonce = "stale-reclaim-stage",
      })
      vim.fn.writefile({ '{"pid":99999999' }, pide_dir .. "/lock.stage.99999999.tok1")
      vim.fn.writefile(
        { '{"pid":99999999' },
        pide_dir .. "/lock.reclaim.dead-1.1.stage.99999999.tok2"
      )
      vim.fn.writefile({ "nested" }, pide_dir .. "/artifacts/note.json.tmp.1")

      local store, open_err = storage.open(repo)
      assert(store, "expected store, got error: " .. tostring(open_err))
      assert(not store.read_only)

      for _, sub in ipairs({ "artifacts", "plans", "sessions" }) do
        assert(vim.fn.isdirectory(pide_dir .. "/" .. sub) == 1, "missing subdir: " .. sub)
      end
      assert(vim.fn.filereadable(pide_dir .. "/threads.json.tmp.99999.1") == 0)
      assert(vim.fn.filereadable(pide_dir .. "/comments.json.tmp") == 0)
      assert(vim.fn.filereadable(pide_dir .. "/lock.stage.old") == 0)
      assert(vim.fn.filereadable(pide_dir .. "/lock.reclaim.stage.old") == 0)
      assert(vim.fn.filereadable(pide_dir .. "/lock.stage.99999999.tok1") == 0)
      assert(vim.fn.filereadable(pide_dir .. "/lock.reclaim.dead-1.1.stage.99999999.tok2") == 0)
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

      local reopened = assert(storage.open(repo, { silent = true }))
      assert(reopened:read_json("stream.json").seq == 2)
      assert(reopened:read_json("final.json").ok == true)
      reopened:close()
    end)
  end
)

test("single-writer lock degrades second live nvim to read-only without mutating disk", function()
  with_repo("lock-live", function(repo)
    local storage = require("pide.storage")
    local store = assert(storage.open(repo, { silent = true }))
    assert(not store.read_only)
    assert(store:write_json("threads.json", { v = 1 }))

    local exclude_path =
      util.resolve_path(repo, helpers.git(repo, "rev-parse", "--git-path", "info/exclude"))
    local exclude_before = uv.fs_stat(exclude_path).mtime

    run_child_nvim(string.format(
      [[
      local storage = require("pide.storage")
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

test("lockfile reclaims dead PID lock and stale lock.reclaim left after SIGKILL", function()
  with_repo("lock-dead", function(repo)
    local storage = require("pide.storage")
    local host = uv.os_gethostname() or "unknown"
    local dead_payload = {
      pid = 99999999,
      pgid = 99999999,
      start_time = "Mon Jan  1 00:00:00 2000",
      host = host,
      nonce = "dead-1",
    }
    write_lock_file(repo .. "/.pide/lock", dead_payload)
    write_lock_file(
      repo .. "/.pide/lock.reclaim.dead-1.1",
      vim.tbl_extend("force", dead_payload, { nonce = "dead-reclaim" })
    )

    local store = storage.open(repo, { silent = true })
    assert(not store.read_only, "stale lock and stale reclaim slot should be recovered")
    assert(vim.fn.filereadable(repo .. "/.pide/lock.reclaim.dead-1.1") == 0)
    store:close()
  end)
end)

test("lockfile reclaims reused PID when start_time mismatches", function()
  with_repo("lock-reused", function(repo)
    local storage = require("pide.storage")
    write_lock_file(repo .. "/.pide/lock", {
      pid = vim.fn.getpid(),
      pgid = vim.fn.getpid(),
      start_time = "Mon Jan  1 00:00:00 1999",
      host = uv.os_gethostname() or "unknown",
      nonce = "reused-1",
    })
    local store = storage.open(repo, { silent = true })
    assert(not store.read_only)
    store:close()
  end)
end)

test("lockfile degrades to read-only on foreign host, invalid pid, or corrupt JSON", function()
  with_repo("lock-degrade", function(repo)
    local storage = require("pide.storage")
    local host = uv.os_gethostname() or "unknown"

    write_lock_file(repo .. "/.pide/lock", {
      pid = 12345,
      pgid = 12345,
      start_time = "Thu Dec  3 00:00:00 2026",
      host = host .. "-other",
      nonce = "foreign-1",
    })
    local s1 = storage.open(repo, { silent = true })
    assert(s1.read_only == true)
    assert(vim.fn.isdirectory(repo .. "/.pide/sessions") == 0)
    s1:close()

    write_lock_file(repo .. "/.pide/lock", {
      pid = 0,
      pgid = 1,
      start_time = "Thu Dec  3 00:00:00 2026",
      host = host,
      nonce = "zero-pid",
    })
    local s2 = storage.open(repo, { silent = true })
    assert(s2.read_only == true)
    s2:close()

    write_lock_file(repo .. "/.pide/lock", "{not-valid-json")
    local s3 = storage.open(repo, { silent = true })
    assert(s3.read_only == true)
    s3:close()
  end)
end)

test("lockfile reclaims zombie process lock", function()
  if vim.fn.executable("python3") ~= 1 then
    return
  end
  with_repo("lock-zombie", function(repo)
    local storage = require("pide.storage")
    local py = table.concat({
      "import os, sys, time",
      "pid = os.fork()",
      "if pid == 0:",
      "    os._exit(0)",
      "print(pid, flush=True)",
      "time.sleep(10)",
    }, "\n")
    local zombie_pid = nil
    local parent = vim.system({ "python3", "-c", py }, {
      text = true,
      stdout = function(_, data)
        if data and not zombie_pid then
          zombie_pid = tonumber(vim.trim(data))
        end
      end,
    })

    local ok, err = pcall(function()
      assert(
        vim.wait(2000, function()
          return zombie_pid ~= nil
        end),
        "timed out waiting for zombie pid"
      )
      local stat_line = ""
      assert(
        vim.wait(2000, function()
          local ps = vim
            .system({ "ps", "-o", "pgid=,stat=,lstart=", "-p", tostring(zombie_pid) }, {
              text = true,
              env = { LC_ALL = "C", TZ = "UTC" },
            })
            :wait()
          stat_line = vim.trim(ps.stdout or "")
          return stat_line:match("^%d+%s+Z") ~= nil
        end),
        "child did not enter zombie state: " .. stat_line
      )
      local pgid_str, _, start_str = stat_line:match("^(%d+)%s+(%S+)%s+(.+)$")
      write_lock_file(repo .. "/.pide/lock", {
        pid = zombie_pid,
        pgid = tonumber(pgid_str),
        start_time = vim.trim(start_str),
        host = uv.os_gethostname() or "unknown",
        nonce = "zombie-1",
      })
      local store = storage.open(repo, { silent = true })
      assert(not store.read_only, "zombie PID lock must be reclaimed as stale")
      store:close()
    end)

    finalize(ok, err, {
      function()
        parent:kill(9)
        parent:wait(1000)
      end,
    })
  end)
end)

test("filesystem detection identifies local FS and degrades network FS to read-only", function()
  with_repo("lock-nfs", function(repo)
    local mount = require("pide.mount")
    local storage = require("pide.storage")

    local real_fs = mount.detect_type(repo)
    assert(type(real_fs) == "string" and real_fs ~= "", "expected detected local fs type")
    assert(not mount.is_network_type(real_fs))

    local orig_detect = mount.detect_type
    local notices = {}
    vim.notify = function(msg, level)
      table.insert(notices, { msg = msg, level = level })
    end
    mount.detect_type = function()
      return "nfs4"
    end

    local ok, err = pcall(function()
      local store = storage.open(repo)
      assert(store.read_only == true)
      assert(vim.fn.isdirectory(repo .. "/.pide") == 0)
      assert(#notices >= 1 and notices[1].level == vim.log.levels.WARN)
      local wrote, werr = store:write_json("threads.json", { a = 1 })
      assert(wrote == false and werr == "read_only")
      store:close()

      mkdir_p(repo .. "/.pide/sessions")
      mount.detect_type = function(p)
        return vim.endswith(p, "/sessions") and "nfs4" or "ext4"
      end
      local sess_store = storage.open(repo, { silent = true })
      assert(sess_store.read_only == true)
      sess_store:close()
    end)
    mount.detect_type = orig_detect
    if not ok then
      error(err)
    end
  end)
end)

test("interrupted .tmp files leave previous JSON intact and corrupt JSON fails safely", function()
  with_repo("json-recovery", function(repo)
    local storage = require("pide.storage")
    local s1 = storage.open(repo, { silent = true })
    assert(s1:write_json("threads.json", { saved = "good" }, { sync = false }))
    s1:close()

    vim.fn.writefile({ '{"saved": "trun' }, repo .. "/.pide/threads.json.tmp.1234.9")

    local s2 = storage.open(repo, { silent = true })
    assert(vim.fn.filereadable(repo .. "/.pide/threads.json.tmp.1234.9") == 0)
    assert(s2:read_json("threads.json").saved == "good")

    vim.fn.writefile({ "{bad-json" }, repo .. "/.pide/broken.json")
    local bad, bad_err = s2:read_json("broken.json")
    assert(bad == nil and type(bad_err) == "string")
    s2:close()
  end)
end)

test(
  "workspace identifies same vs distinct projects, isolates worktree, and reports status",
  function()
    with_repo("ws-repo-a", function(repo_a, track)
      local workspace = require("pide.workspace")
      local repo_b = track(make_git_repo("ws-repo-b"))
      local wt_base = track(make_temp_dir("ws-worktrees"))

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

      local rel_target = "../" .. vim.fn.fnamemodify(wt_base, ":t") .. "/rel-wt"
      local rel_ws = assert(workspace.create_managed({
        source_root = repo_a,
        name = "rel-wt",
        branch = "feat/rel-wt",
        path = rel_target,
        silent = true,
      }))
      assert(util.normalize_path(rel_ws.root) == util.resolve_path(repo_a, rel_target))
      assert(assert(workspace.status(rel_ws.id)).branch == "feat/rel-wt")
      track(rel_ws.root)

      local linked_ws, linked_err = workspace.open_default(managed.root, { silent = true })
      assert(linked_ws == nil and type(linked_err) == "string")

      local main_as_managed, main_err = workspace.open_managed(repo_a, { silent = true })
      assert(main_as_managed == nil and type(main_err) == "string")

      local ext_wt = track(make_temp_dir("ws-ext-wt")) .. "/ext"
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
      assert(
        not from_managed.root:find("%.pide%-worktrees/.*%.pide%-worktrees"),
        "default worktree path must not nest .pide-worktrees: " .. from_managed.root
      )
      track(vim.fn.fnamemodify(from_managed.root, ":h"))

      run_child_nvim(string.format(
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

      local subdir = repo_a .. "/nested/sub"
      mkdir_p(subdir)
      assert(assert(workspace.project_id(subdir)) == def_ws.project_id)
      local from_sub = assert(workspace.open_default(subdir, { silent = true }))
      assert(from_sub.kind == "default" and from_sub.project_id == def_ws.project_id)

      local zh_one = assert(workspace.create_managed({
        source_root = repo_a,
        name = "鉴权修复",
        worktree_base = wt_base,
        silent = true,
      }))
      local zh_two = assert(workspace.create_managed({
        source_root = repo_a,
        name = "并发重构",
        worktree_base = wt_base,
        silent = true,
      }))
      assert(zh_one.branch ~= zh_two.branch)
      track(zh_one.root)
      track(zh_two.root)
    end)
  end
)

test(
  "workspace switching binds distinct Tabpages, syncs native tab navigation, and keeps dirty edits",
  function()
    with_repo("ws-tabs", function(repo, track)
      local workspace = require("pide.workspace")
      local other_repo = track(make_git_repo("ws-other"))
      local wt_base = track(make_temp_dir("ws-tabs-wt"))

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
  "buffer_guard refreshes clean buffers and protects dirty [+] same-size and new files",
  function()
    with_repo("ws-dirty-guard", function(repo)
      local buffer_guard = require("pide.buffer_guard")
      buffer_guard.attach()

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
      assert(#notices >= 1 and notices[1].level == vim.log.levels.WARN)
      assert(notices[1].msg:find("dirty.lua", 1, true))
      assert(notices[1].msg:find("created_externally.lua", 1, true))
    end)
  end
)

test(
  "buffer_guard refreshes clean buffers under noautoread and detects pre-opened dirty conflicts",
  function()
    with_repo("ws-dirty-unattached", function(repo)
      local buffer_guard = require("pide.buffer_guard")
      local orig_autoread = vim.o.autoread
      vim.o.autoread = false

      local ok_inner, err_inner = pcall(function()
        buffer_guard.track_new_files()

        local clean_file = repo .. "/clean_noautoread.lua"
        local dirty_file = repo .. "/preopened.lua"
        local untouched_file = repo .. "/untouched_preopened.lua"
        local new_file = repo .. "/preopened_new.lua"
        vim.fn.writefile({ "clean-v1" }, clean_file)
        vim.fn.writefile({ "initial" }, dirty_file)
        vim.fn.writefile({ "same" }, untouched_file)

        vim.cmd("edit " .. vim.fn.fnameescape(clean_file))
        local clean_buf = vim.api.nvim_get_current_buf()
        vim.cmd("split " .. vim.fn.fnameescape(dirty_file))
        local buf = vim.api.nvim_get_current_buf()
        vim.cmd("split " .. vim.fn.fnameescape(untouched_file))
        local untouched_buf = vim.api.nvim_get_current_buf()
        vim.cmd("split " .. vim.fn.fnameescape(new_file))
        local new_buf = vim.api.nvim_get_current_buf()

        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "unsaved before attach" })
        vim.api.nvim_buf_set_lines(untouched_buf, 0, -1, false, { "unsaved local only" })
        vim.api.nvim_buf_set_lines(new_buf, 0, -1, false, { "unsaved new before attach" })

        vim.fn.writefile({ "clean-v2" }, clean_file)
        vim.fn.writefile({ "external write" }, dirty_file)
        vim.fn.writefile({ "external create" }, new_file)

        buffer_guard.attach()

        local notices = {}
        vim.notify = function(msg, level)
          table.insert(notices, { msg = msg, level = level })
        end

        local root_res = buffer_guard.refresh_external_changes(repo)
        assert(#root_res.refreshed == 1 and root_res.refreshed[1].buf == clean_buf)
        assert(vim.api.nvim_buf_get_lines(clean_buf, 0, -1, false)[1] == "clean-v2")
        assert(#root_res.conflicts == 2, "expected 2 conflicts, got " .. #root_res.conflicts)
        assert(vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == "unsaved before attach")
        assert(vim.api.nvim_buf_get_lines(untouched_buf, 0, -1, false)[1] == "unsaved local only")
        assert(vim.api.nvim_buf_get_lines(new_buf, 0, -1, false)[1] == "unsaved new before attach")
        assert(#notices == 1 and notices[1].level == vim.log.levels.WARN)
        assert(notices[1].msg:find("preopened.lua", 1, true))
        assert(notices[1].msg:find("preopened_new.lua", 1, true))
        assert(not notices[1].msg:find("untouched_preopened.lua", 1, true))

        local repeat_res = buffer_guard.refresh_external_changes(repo, { silent = true })
        assert(#repeat_res.conflicts == 0)

        local untouched_explicit = buffer_guard.refresh_external_changes(
          { untouched_file },
          { silent = true }
        )
        assert(#untouched_explicit.conflicts == 0)
      end)
      vim.o.autoread = orig_autoread
      if not ok_inner then
        error(err_inner)
      end
    end)
  end
)

test("VimLeavePre releases workspace lock cleanly on normal Neovim exit", function()
  with_repo("lock-leave", function(repo)
    run_child_nvim(string.format(
      [[
      local storage = require("pide.storage")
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
