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

local function write_lock(repo, payload)
  local pide_dir = repo .. "/.pide"
  mkdir_p(pide_dir)
  local content = type(payload) == "string" and payload or vim.json.encode(payload)
  vim.fn.writefile({ content }, pide_dir .. "/lock")
end

local tests = {}

local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test(
  "storage creates .pide layout, writes JSON atomically, sweeps temp artifacts, and hides .pide",
  function()
    local storage = require("pide.storage")
    local repo = make_git_repo("storage-basic")
    local ok, err = pcall(function()
      local pide_dir = repo .. "/.pide"
      mkdir_p(pide_dir .. "/artifacts")
      vim.fn.writefile({ '{"partial":' }, pide_dir .. "/threads.json.tmp.99999.1")
      vim.fn.writefile({ "half" }, pide_dir .. "/comments.json.tmp")
      vim.fn.writefile({ "stage" }, pide_dir .. "/lock.stage.old")
      vim.fn.writefile({ "nested" }, pide_dir .. "/artifacts/note.json.tmp.1")

      local store, open_err = storage.open(repo)
      assert(store, "expected store, got error: " .. tostring(open_err))
      assert(not store.read_only, "first instance should hold write lock")

      for _, sub in ipairs({ "artifacts", "plans", "sessions" }) do
        assert(vim.fn.isdirectory(pide_dir .. "/" .. sub) == 1, "missing subdir: " .. sub)
      end
      assert(vim.fn.filereadable(pide_dir .. "/threads.json.tmp.99999.1") == 0)
      assert(vim.fn.filereadable(pide_dir .. "/comments.json.tmp") == 0)
      assert(vim.fn.filereadable(pide_dir .. "/lock.stage.old") == 0)
      assert(vim.fn.filereadable(pide_dir .. "/artifacts/note.json.tmp.1") == 0)

      local wrote, write_err = store:write_json("threads.json", { threads = { { id = "t1" } } })
      assert(wrote, "write_json failed: " .. tostring(write_err))
      local wrote_c, write_c_err = store:write_json("comments.json", { comments = {} })
      assert(wrote_c, "comments write_json failed: " .. tostring(write_c_err))

      local loaded, load_err = store:read_json("threads.json")
      assert(loaded, "read_json failed: " .. tostring(load_err))
      assert(loaded.threads[1].id == "t1", "round-trip JSON mismatch")

      local missing = store:read_json("missing.json", { empty = true })
      assert(missing.empty == true, "missing file should return default")

      assert(git(repo, "status", "--short") == "", "git status should stay clean")

      assert(storage.ensure_git_exclude(repo))
      local exclude_rel = git(repo, "rev-parse", "--git-path", "info/exclude")
      local exclude_path = util.resolve_path(repo, exclude_rel)
      local count = 0
      for _, line in ipairs(vim.fn.readfile(exclude_path)) do
        if vim.trim(line) == ".pide/" then
          count = count + 1
        end
      end
      assert(count == 1, "info/exclude should contain .pide/ exactly once, got " .. count)

      store:close()
    end)
    storage.close_all()
    rm_rf(repo)
    if not ok then
      error(err)
    end
  end
)

test("single-writer lock degrades second live nvim to read-only without mutating disk", function()
  local storage = require("pide.storage")
  local repo = make_git_repo("lock-live")
  local ok, err = pcall(function()
    local store = storage.open(repo, { silent = true })
    assert(store and not store.read_only, "first instance must acquire lock")
    assert(store:write_json("threads.json", { v = 1 }))

    local exclude_path =
      util.resolve_path(repo, git(repo, "rev-parse", "--git-path", "info/exclude"))
    local exclude_before = uv.fs_stat(exclude_path).mtime

    local script = string.format(
      [[
        local storage = require("pide.storage")
        local warnings = {}
        vim.notify = function(msg, level)
          table.insert(warnings, { msg = msg, level = level })
        end
        local s = storage.open(%q)
        assert(s.read_only == true, "second instance must degrade to read-only")
        assert(#warnings >= 1 and warnings[1].level == vim.log.levels.WARN, "expected warning")
        local wrote, werr = s:write_json("threads.json", { v = 999 })
        assert(wrote == false and werr == "read_only", "read-only store must reject writes")
        local data = s:read_json("threads.json")
        assert(data and data.v == 1, "read-only store must still read intact data")
        s:close()
        vim.cmd.qall()
        ]],
      repo
    )
    local res = vim
      .system({
        "nvim",
        "--headless",
        "-u",
        "tests/minimal_init.lua",
        "-c",
        "lua " .. script,
      }, { text = true })
      :wait()
    assert(
      res.code == 0,
      string.format("second nvim failed (%d): %s %s", res.code, res.stdout or "", res.stderr or "")
    )

    local exclude_after = uv.fs_stat(exclude_path).mtime
    assert(
      exclude_before.sec == exclude_after.sec and exclude_before.nsec == exclude_after.nsec,
      "read-only second instance must not rewrite info/exclude"
    )
    local still = store:read_json("threads.json")
    assert(still and still.v == 1, "first instance data was damaged")
    assert(vim.fn.filereadable(repo .. "/.pide/lock") == 1)
    store:close()
    assert(vim.fn.filereadable(repo .. "/.pide/lock") == 0)
  end)
  storage.close_all()
  rm_rf(repo)
  if not ok then
    error(err)
  end
end)

test("lockfile reclaims dead PID lock", function()
  local storage = require("pide.storage")
  local repo = make_git_repo("lock-dead")
  local ok, err = pcall(function()
    write_lock(repo, {
      pid = 99999999,
      pgid = 99999999,
      start_time = "Mon Jan  1 00:00:00 2000",
      host = uv.os_gethostname() or "unknown",
      nonce = "dead-1",
    })
    local store = storage.open(repo, { silent = true })
    assert(not store.read_only, "dead PID lock should be reclaimed")
    store:close()
  end)
  storage.close_all()
  rm_rf(repo)
  if not ok then
    error(err)
  end
end)

test("lockfile reclaims reused PID when start_time mismatches", function()
  local storage = require("pide.storage")
  local repo = make_git_repo("lock-reused")
  local ok, err = pcall(function()
    write_lock(repo, {
      pid = vim.fn.getpid(),
      pgid = vim.fn.getpid(),
      start_time = "Mon Jan  1 00:00:00 1999",
      host = uv.os_gethostname() or "unknown",
      nonce = "reused-1",
    })
    local store = storage.open(repo, { silent = true })
    assert(not store.read_only, "reused PID lock should be reclaimed")
    store:close()
  end)
  storage.close_all()
  rm_rf(repo)
  if not ok then
    error(err)
  end
end)

test("lockfile degrades to read-only on foreign host, invalid pid, or corrupt JSON", function()
  local storage = require("pide.storage")
  local repo = make_git_repo("lock-degrade")
  local ok, err = pcall(function()
    local host = uv.os_gethostname() or "unknown"

    write_lock(repo, {
      pid = 12345,
      pgid = 12345,
      start_time = "Thu Dec  3 00:00:00 2026",
      host = host .. "-other",
      nonce = "foreign-1",
    })
    local s1 = storage.open(repo, { silent = true })
    assert(s1.read_only == true, "foreign host lock must degrade to read-only")
    assert(vim.fn.isdirectory(repo .. "/.pide/sessions") == 0, "read-only open must not mkdir")
    s1:close()

    write_lock(repo, {
      pid = 0,
      pgid = 1,
      start_time = "Thu Dec  3 00:00:00 2026",
      host = host,
      nonce = "zero-pid",
    })
    local s2 = storage.open(repo, { silent = true })
    assert(s2.read_only == true, "non-positive pid lock must be treated as corrupt read-only")
    s2:close()

    write_lock(repo, "{not-valid-json")
    local s3 = storage.open(repo, { silent = true })
    assert(s3.read_only == true, "corrupt lock must degrade to read-only")
    s3:close()
  end)
  storage.close_all()
  rm_rf(repo)
  if not ok then
    error(err)
  end
end)

test("network filesystem degrades immediately to read-only without writing to disk", function()
  local storage = require("pide.storage")
  local repo = make_git_repo("lock-nfs")
  local orig_detect = storage.detect_fs_type
  local orig_notify = vim.notify
  local ok, err = pcall(function()
    local notices = {}
    vim.notify = function(msg, level)
      table.insert(notices, { msg = msg, level = level })
    end
    storage.detect_fs_type = function()
      return "nfs4"
    end

    local store = storage.open(repo)
    assert(store.read_only == true, "network FS must degrade to read-only")
    assert(vim.fn.isdirectory(repo .. "/.pide") == 0, "network FS must not create .pide/")
    assert(#notices >= 1 and notices[1].level == vim.log.levels.WARN)
    local wrote, werr = store:write_json("threads.json", { a = 1 })
    assert(wrote == false and werr == "read_only")
    store:close()
  end)
  storage.detect_fs_type = orig_detect
  vim.notify = orig_notify
  storage.close_all()
  rm_rf(repo)
  if not ok then
    error(err)
  end
end)

test("interrupted .tmp files leave previous JSON intact and corrupt JSON fails safely", function()
  local storage = require("pide.storage")
  local repo = make_git_repo("json-recovery")
  local ok, err = pcall(function()
    local s1 = storage.open(repo, { silent = true })
    assert(s1:write_json("threads.json", { saved = "good" }, { sync = false }))
    s1:close()

    vim.fn.writefile({ '{"saved": "trun' }, repo .. "/.pide/threads.json.tmp.1234.9")

    local s2 = storage.open(repo, { silent = true })
    assert(vim.fn.filereadable(repo .. "/.pide/threads.json.tmp.1234.9") == 0)
    local loaded = s2:read_json("threads.json")
    assert(loaded and loaded.saved == "good", "intact JSON should recover cleanly")

    vim.fn.writefile({ "{bad-json" }, repo .. "/.pide/broken.json")
    local bad, bad_err = s2:read_json("broken.json")
    assert(bad == nil and type(bad_err) == "string", "corrupt JSON should return nil + error")
    s2:close()
  end)
  storage.close_all()
  rm_rf(repo)
  if not ok then
    error(err)
  end
end)

test(
  "workspace identifies same vs distinct projects and creates isolated managed worktree",
  function()
    local workspace = require("pide.workspace")
    local storage = require("pide.storage")
    local repo_a = make_git_repo("ws-repo-a")
    local repo_b = make_git_repo("ws-repo-b")
    local wt_base = make_temp_dir("ws-worktrees")
    local orig_cwd = vim.fn.getcwd()
    local ok, err = pcall(function()
      reset_editor(orig_cwd)
      workspace.reset()

      local head_a = git(repo_a, "rev-parse", "HEAD")
      local def_ws, def_err = workspace.open_default(repo_a, { silent = true })
      assert(def_ws, "open_default failed: " .. tostring(def_err))
      assert(def_ws.kind == "default")
      assert(def_ws.branch == "main")
      assert(def_ws.base_ref == head_a)
      assert(def_ws.active == true and def_ws.tabpage == vim.api.nvim_get_current_tabpage())

      local managed, m_err = workspace.create_managed({
        source_root = repo_a,
        name = "feat auth",
        branch = "feat/auth",
        base_ref = "main",
        worktree_base = wt_base,
        initial_prompt = "Implement JWT verification",
        silent = true,
      })
      assert(managed, "create_managed failed: " .. tostring(m_err))
      assert(managed.kind == "managed")
      assert(managed.branch == "feat/auth")
      assert(managed.base_ref == head_a)
      assert(managed.initial_prompt == "Implement JWT verification")
      assert(managed.root ~= def_ws.root)
      assert(managed.project_id == def_ws.project_id)

      local proj_b, pb_err = workspace.project_id(repo_b)
      assert(proj_b, "project_id(repo_b) failed: " .. tostring(pb_err))
      assert(proj_b ~= def_ws.project_id)

      vim.fn.writefile({ "modified in worktree" }, managed.root .. "/README.md")
      assert(vim.fn.readfile(def_ws.root .. "/README.md")[1] == "hello world")

      assert(managed.store:write_json("threads.json", { threads = {} }))
      assert(def_ws.store:write_json("comments.json", { comments = {} }))
      assert(git(def_ws.root, "status", "--short") == "")
      assert(git(managed.root, "status", "--short") == "M README.md")

      workspace.set_thread_status_provider(function(ws_id)
        if ws_id == managed.id then
          return { { id = "t1", status = "running" } }
        end
        return {}
      end)
      local st, st_err = workspace.status(managed.id)
      assert(st, "status failed: " .. tostring(st_err))
      assert(st.branch == "feat/auth")
      assert(st.base_ref == head_a)
      assert(st.dirty == true)
      assert(#st.changes == 1 and st.changes[1].path == "README.md")
      assert(#st.active_threads == 1 and st.active_threads[1].id == "t1")
    end)
    reset_editor(orig_cwd)
    workspace.reset()
    storage.close_all()
    rm_rf(wt_base)
    rm_rf(repo_a)
    rm_rf(repo_b)
    if not ok then
      error(err)
    end
  end
)

test(
  "workspace switching binds distinct Tabpages with :tcd without hijacking foreign tabs",
  function()
    local workspace = require("pide.workspace")
    local storage = require("pide.storage")
    local repo = make_git_repo("ws-tabs")
    local other_repo = make_git_repo("ws-other")
    local wt_base = make_temp_dir("ws-tabs-wt")
    local orig_cwd = vim.fn.getcwd()
    local ok, err = pcall(function()
      reset_editor(orig_cwd)
      workspace.reset()

      vim.cmd("edit " .. vim.fn.fnameescape(other_repo .. "/README.md"))
      local foreign_tab = vim.api.nvim_get_current_tabpage()

      local def_ws = assert(workspace.open_default(repo, { silent = true }))
      local def_tab = vim.api.nvim_get_current_tabpage()
      assert(def_tab ~= foreign_tab, "must not hijack tabpage editing a file from another repo")
      assert(def_ws.tabpage == def_tab)
      assert(util.normalize_path(vim.fn.getcwd(-1, 0)) == def_ws.root)

      vim.cmd("edit " .. vim.fn.fnameescape(def_ws.root .. "/README.md"))
      local def_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(def_buf, 0, -1, false, { "unsaved user edit" })
      assert(vim.bo[def_buf].modified == true)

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
      assert(workspace.current().id == m_ws.id)

      local tabs_after = #vim.api.nvim_list_tabpages()
      assert(workspace.switch(def_ws.id))
      assert(vim.api.nvim_get_current_tabpage() == def_tab)
      assert(#vim.api.nvim_list_tabpages() == tabs_after)
      assert(util.normalize_path(vim.fn.getcwd(-1, 0)) == def_ws.root)
      assert(vim.bo[def_buf].modified == true)
      assert(vim.api.nvim_buf_get_lines(def_buf, 0, -1, false)[1] == "unsaved user edit")
    end)
    reset_editor(orig_cwd)
    workspace.reset()
    storage.close_all()
    rm_rf(wt_base)
    rm_rf(repo)
    rm_rf(other_repo)
    if not ok then
      error(err)
    end
  end
)

test(
  "buffer_guard refreshes clean buffers and protects dirty [+] same-size and new files",
  function()
    local buffer_guard = require("pide.buffer_guard")
    local repo = make_git_repo("ws-dirty-guard")
    local orig_notify = vim.notify
    local ok, err = pcall(function()
      reset_editor()
      buffer_guard.reset()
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
      assert(#result.refreshed == 1, "expected 1 refreshed clean buffer, got " .. #result.refreshed)
      assert(#result.conflicts == 2, "expected 2 dirty conflicts, got " .. #result.conflicts)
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
    vim.notify = orig_notify
    reset_editor()
    buffer_guard.reset()
    rm_rf(repo)
    if not ok then
      error(err)
    end
  end
)

test("VimLeavePre releases workspace lock cleanly on normal Neovim exit", function()
  local repo = make_git_repo("lock-leave")
  local ok, err = pcall(function()
    local script = string.format(
      [[
      local storage = require("pide.storage")
      local s = storage.open(%q, { silent = true })
      assert(not s.read_only)
      assert(vim.fn.filereadable(%q) == 1)
      vim.cmd("qall!")
      ]],
      repo,
      repo .. "/.pide/lock"
    )
    local res = vim
      .system({
        "nvim",
        "--headless",
        "-u",
        "tests/minimal_init.lua",
        "-c",
        "lua " .. script,
      }, { text = true })
      :wait()
    assert(res.code == 0, "child nvim failed: " .. (res.stderr or ""))
    assert(vim.fn.filereadable(repo .. "/.pide/lock") == 0)
  end)
  rm_rf(repo)
  if not ok then
    error(err)
  end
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
