local util = require("pide.util")

local uv = vim.uv

local function mkdir_p(path)
  vim.fn.mkdir(path, "p")
end

local function make_temp_dir(prefix)
  local base = vim.fn.tempname()
  local dir = string.format("%s-%s", base, prefix or "pide")
  mkdir_p(dir)
  return uv.fs_realpath(dir) or dir
end

local function rm_rf(path)
  if path and path ~= "" then
    vim.fn.delete(path, "rf")
  end
end

local function git(cwd, ...)
  local out, err = util.run_git(cwd, { ... })
  assert(out ~= nil, "git failed: " .. tostring(err))
  return vim.trim(out)
end

local function make_git_repo(prefix)
  local dir = make_temp_dir(prefix or "repo")
  git(dir, "init", "-b", "main")
  git(dir, "config", "user.email", "test@pide.local")
  git(dir, "config", "user.name", "Pide Test")
  vim.fn.writefile({ "hello world" }, dir .. "/README.md")
  git(dir, "add", "README.md")
  git(dir, "commit", "-m", "init")
  return dir
end

local function reset_editor(orig_cwd)
  vim.cmd("silent! tabonly!")
  vim.cmd("silent! only!")
  vim.cmd("silent! enew!")
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b) ~= "" then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
  if orig_cwd then
    vim.cmd("silent! cd " .. vim.fn.fnameescape(orig_cwd))
  end
end

local function write_lock_file(path, payload)
  mkdir_p(vim.fn.fnamemodify(path, ":h"))
  local content = type(payload) == "string" and payload or vim.json.encode(payload)
  vim.fn.writefile({ content }, path)
end

local function run_child_nvim(lua_code)
  local res = vim
    .system({
      "nvim",
      "--headless",
      "-u",
      "tests/minimal_init.lua",
      "-c",
      "lua " .. lua_code,
    }, { text = true })
    :wait()
  assert(
    res.code == 0,
    string.format("child nvim failed (%d): %s %s", res.code, res.stdout or "", res.stderr or "")
  )
end

local function with_repo(prefix, fn)
  local storage = require("pide.storage")
  local workspace = require("pide.workspace")
  local buffer_guard = require("pide.buffer_guard")
  local orig_cwd = vim.fn.getcwd()
  local orig_notify = vim.notify
  local repo = make_git_repo(prefix)
  local extras = {}
  local function track(path)
    table.insert(extras, path)
    return path
  end

  local ok, err = pcall(fn, repo, track)
  vim.notify = orig_notify
  reset_editor(orig_cwd)
  workspace.reset()
  storage.close_all()
  buffer_guard.reset()
  for _, p in ipairs(extras) do
    rm_rf(p)
  end
  rm_rf(repo)
  if not ok then
    error(err)
  end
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
      vim.fn.writefile({ "stage" }, pide_dir .. "/lock.stage.old")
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
      assert(vim.fn.filereadable(pide_dir .. "/artifacts/note.json.tmp.1") == 0)

      assert(store:write_json("threads.json", { threads = { { id = "t1" } } }))
      assert(store:write_json("comments.json", { comments = {} }))

      local loaded = assert(store:read_json("threads.json"))
      assert(loaded.threads[1].id == "t1")
      assert(store:read_json("missing.json", { empty = true }).empty == true)
      assert(git(repo, "status", "--short") == "")

      assert(storage.ensure_git_exclude(repo))
      local exclude_path =
        util.resolve_path(repo, git(repo, "rev-parse", "--git-path", "info/exclude"))
      local count = 0
      for _, line in ipairs(vim.fn.readfile(exclude_path)) do
        if vim.trim(line) == ".pide/" then
          count = count + 1
        end
      end
      assert(count == 1, "info/exclude should contain .pide/ once, got " .. count)
      store:close()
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
      util.resolve_path(repo, git(repo, "rev-parse", "--git-path", "info/exclude"))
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
      repo .. "/.pide/lock.reclaim",
      vim.tbl_extend("force", dead_payload, { nonce = "dead-reclaim" })
    )

    local store = storage.open(repo, { silent = true })
    assert(not store.read_only, "stale lock and stale reclaim guard should be recovered")
    assert(vim.fn.filereadable(repo .. "/.pide/lock.reclaim") == 0)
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

test("filesystem detection identifies local FS and degrades network FS to read-only", function()
  with_repo("lock-nfs", function(repo)
    local lock = require("pide.lock")
    local storage = require("pide.storage")

    local real_fs = lock.detect_fs_type(repo)
    assert(type(real_fs) == "string" and real_fs ~= "", "expected detected local fs type")
    assert(not lock.is_network_fs_type(real_fs))

    local orig_detect = lock.detect_fs_type
    local notices = {}
    vim.notify = function(msg, level)
      table.insert(notices, { msg = msg, level = level })
    end
    lock.detect_fs_type = function()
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
    end)
    lock.detect_fs_type = orig_detect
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

      local head_a = git(repo_a, "rev-parse", "HEAD")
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
      assert(git(def_ws.root, "status", "--short") == "")
      assert(git(managed.root, "status", "--short") == "M README.md")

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

test("buffer_guard detects dirty [+] conflict on explicit paths even before attach()", function()
  with_repo("ws-dirty-unattached", function(repo)
    local buffer_guard = require("pide.buffer_guard")
    local dirty_file = repo .. "/preopened.lua"
    vim.fn.writefile({ "initial" }, dirty_file)
    vim.cmd("edit " .. vim.fn.fnameescape(dirty_file))
    local buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "unsaved before attach" })
    vim.fn.writefile({ "external write before attach" }, dirty_file)

    local notices = {}
    vim.notify = function(msg, level)
      table.insert(notices, { msg = msg, level = level })
    end

    local res = buffer_guard.refresh_external_changes({ dirty_file })
    assert(#res.conflicts == 1 and res.conflicts[1].buf == buf)
    assert(vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == "unsaved before attach")
    assert(#notices >= 1 and notices[1].level == vim.log.levels.WARN)
  end)
end)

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
