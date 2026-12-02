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
  local cmd = { "git", "-C", cwd, ... }
  local res = vim.system(cmd, { text = true }):wait()
  assert(
    res.code == 0,
    string.format("git failed (%s): %s", table.concat(cmd, " "), res.stderr or "")
  )
  return vim.trim(res.stdout or "")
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

local tests = {}

local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test(
  "storage creates .pide layout, writes JSON atomically, sweeps .tmp, and hides .pide from git",
  function()
    local storage = require("pide.storage")
    local repo = make_git_repo("storage-basic")
    local ok, err = pcall(function()
      local pide_dir = repo .. "/.pide"
      mkdir_p(pide_dir)
      vim.fn.writefile({ '{"partial":' }, pide_dir .. "/threads.json.tmp.99999.1")

      local store, open_err = storage.open(repo)
      assert(store, "expected store, got error: " .. tostring(open_err))
      assert(not store.read_only, "first instance should hold write lock")

      for _, sub in ipairs({ "artifacts", "plans", "sessions" }) do
        assert(vim.fn.isdirectory(pide_dir .. "/" .. sub) == 1, "missing subdir: " .. sub)
      end
      assert(
        vim.fn.filereadable(pide_dir .. "/threads.json.tmp.99999.1") == 0,
        "leftover .tmp file should be swept on writable open"
      )

      local wrote, write_err = store:write_json("threads.json", { threads = { { id = "t1" } } })
      assert(wrote, "write_json failed: " .. tostring(write_err))
      local wrote_c, write_c_err = store:write_json("comments.json", { comments = {} })
      assert(wrote_c, "comments write_json failed: " .. tostring(write_c_err))

      local loaded, load_err = store:read_json("threads.json")
      assert(loaded, "read_json failed: " .. tostring(load_err))
      assert(loaded.threads[1].id == "t1", "round-trip JSON mismatch")

      local missing = store:read_json("missing.json", { empty = true })
      assert(missing.empty == true, "missing file should return default")

      local status = git(repo, "status", "--short")
      assert(status == "", "git status should stay clean, got: " .. status)

      -- Calling open/ensure_git_exclude again should not duplicate the .pide/ line
      assert(storage.ensure_git_exclude(repo))
      local exclude_rel = git(repo, "rev-parse", "--git-path", "info/exclude")
      local exclude_path = vim.startswith(exclude_rel, "/") and exclude_rel
        or (repo .. "/" .. exclude_rel)
      local exclude_lines = vim.fn.readfile(exclude_path)
      local count = 0
      for _, line in ipairs(exclude_lines) do
        if vim.trim(line) == ".pide/" then
          count = count + 1
        end
      end
      assert(count == 1, "info/exclude should contain .pide/ exactly once, got " .. count)

      store:close()
    end)
    rm_rf(repo)
    if not ok then
      error(err)
    end
  end
)

test("single-writer lock degrades a second live nvim instance to read-only with warning", function()
  local storage = require("pide.storage")
  local repo = make_git_repo("lock-live")
  local ok, err = pcall(function()
    local store = storage.open(repo, { silent = true })
    assert(store and not store.read_only, "first instance must acquire lock")
    assert(store:write_json("threads.json", { v = 1 }))

    -- Spawn a second real headless Neovim process attempting to open the same workspace.
    local script = string.format(
      [[
      local storage = require("pide.storage")
      local warnings = {}
      vim.notify = function(msg, level)
        table.insert(warnings, { msg = msg, level = level })
      end
      local s = storage.open(%q)
      assert(s.read_only == true, "second instance must degrade to read-only")
      assert(#warnings >= 1 and warnings[1].level == vim.log.levels.WARN, "expected warning notify")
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

    -- First instance's lock and data must remain intact.
    local still = store:read_json("threads.json")
    assert(still and still.v == 1, "first instance data was damaged")
    assert(vim.fn.filereadable(repo .. "/.pide/lock") == 1, "lockfile should still exist")
    store:close()
    assert(vim.fn.filereadable(repo .. "/.pide/lock") == 0, "close should remove own lockfile")
  end)
  storage._close_all()
  rm_rf(repo)
  if not ok then
    error(err)
  end
end)

test("lockfile reclaims dead/reused PID locks and degrades on foreign or corrupt locks", function()
  local storage = require("pide.storage")
  local repo = make_git_repo("lock-cases")
  local ok, err = pcall(function()
    local pide_dir = repo .. "/.pide"
    mkdir_p(pide_dir)
    local lock_path = pide_dir .. "/lock"
    local host = uv.os_gethostname() or "unknown"

    -- Dead PID lock is reclaimed
    vim.fn.writefile({
      vim.json.encode({
        pid = 99999999,
        pgid = 99999999,
        start_time = "Mon Jan  1 00:00:00 2000",
        host = host,
        nonce = "dead-1",
      }),
    }, lock_path)
    local s1 = storage.open(repo, { silent = true })
    assert(not s1.read_only, "dead PID lock should be reclaimed")
    s1:close()

    -- Reused PID (our live pid, but mismatched start_time) is reclaimed
    vim.fn.writefile({
      vim.json.encode({
        pid = vim.fn.getpid(),
        pgid = vim.fn.getpid(),
        start_time = "Mon Jan  1 00:00:00 1999",
        host = host,
        nonce = "reused-1",
      }),
    }, lock_path)
    local s2 = storage.open(repo, { silent = true })
    assert(not s2.read_only, "reused PID lock should be reclaimed")
    s2:close()

    -- Foreign host lock degrades to read-only
    vim.fn.writefile({
      vim.json.encode({
        pid = 12345,
        pgid = 12345,
        start_time = "Thu Dec  3 00:00:00 2026",
        host = host .. "-other",
        nonce = "foreign-1",
      }),
    }, lock_path)
    local s3 = storage.open(repo, { silent = true })
    assert(s3.read_only == true, "foreign host lock must degrade to read-only")
    s3:close()

    -- Corrupt lock degrades to read-only
    vim.fn.writefile({ "{not-valid-json" }, lock_path)
    local s4 = storage.open(repo, { silent = true })
    assert(s4.read_only == true, "corrupt lock must degrade to read-only")
    s4:close()
  end)
  storage._close_all()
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

    -- Simulate crash mid-write leaving truncated .tmp alongside intact threads.json
    vim.fn.writefile({ '{"saved": "trun' }, repo .. "/.pide/threads.json.tmp.1234.9")

    local s2 = storage.open(repo, { silent = true })
    assert(vim.fn.filereadable(repo .. "/.pide/threads.json.tmp.1234.9") == 0, ".tmp swept")
    local loaded = s2:read_json("threads.json")
    assert(loaded and loaded.saved == "good", "intact JSON should recover cleanly")

    vim.fn.writefile({ "{bad-json" }, repo .. "/.pide/broken.json")
    local bad, bad_err = s2:read_json("broken.json")
    assert(bad == nil and type(bad_err) == "string", "corrupt JSON should return nil + error")
    s2:close()
  end)
  storage._close_all()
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
    local ok, err = pcall(function()
      workspace.reset()

      local head_a = git(repo_a, "rev-parse", "HEAD")
      local def_ws, def_err = workspace.open_default(repo_a, { silent = true })
      assert(def_ws, "open_default failed: " .. tostring(def_err))
      assert(def_ws.kind == "default", "expected default workspace kind")
      assert(def_ws.branch == "main", "expected branch main, got " .. tostring(def_ws.branch))
      assert(def_ws.base_ref == head_a, "base_ref should resolve to commit SHA")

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
      assert(managed.kind == "managed", "expected managed workspace kind")
      assert(managed.branch == "feat/auth", "expected branch feat/auth")
      assert(managed.base_ref == head_a, "managed base_ref should resolve to commit SHA")
      assert(managed.initial_prompt == "Implement JWT verification")
      assert(managed.root ~= def_ws.root, "managed worktree must have distinct root")
      assert(
        managed.project_id == def_ws.project_id,
        "worktrees of same repo must share project_id"
      )

      local proj_b, pb_err = workspace.project_id(repo_b)
      assert(proj_b, "project_id(repo_b) failed: " .. tostring(pb_err))
      assert(proj_b ~= def_ws.project_id, "distinct repos must have distinct project_ids")

      -- Writing inside managed worktree must not affect default repo
      vim.fn.writefile({ "modified in worktree" }, managed.root .. "/README.md")
      assert(vim.fn.readfile(def_ws.root .. "/README.md")[1] == "hello world")

      -- Writing .pide files must keep git status clean in both repos (except our README.md edit)
      assert(managed.store:write_json("threads.json", { threads = {} }))
      assert(def_ws.store:write_json("comments.json", { comments = {} }))
      assert(git(def_ws.root, "status", "--short") == "", "default repo status should be clean")
      local wt_status = git(managed.root, "status", "--short")
      assert(wt_status == "M README.md", "expected only README.md change, got: " .. wt_status)

      -- Status query reflects branch, base_ref, porcelain changes, and thread summary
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
    workspace.reset()
    storage._close_all()
    rm_rf(wt_base)
    rm_rf(repo_a)
    rm_rf(repo_b)
    if not ok then
      error(err)
    end
  end
)

test(
  "workspace switching binds distinct native Tabpages with :tcd and preserves dirty buffers",
  function()
    local workspace = require("pide.workspace")
    local storage = require("pide.storage")
    local repo = make_git_repo("ws-tabs")
    local wt_base = make_temp_dir("ws-tabs-wt")
    local orig_cwd = vim.fn.getcwd()
    local ok, err = pcall(function()
      workspace.reset()
      vim.cmd("silent! tabonly!")
      vim.cmd("enew!")

      local def_ws = assert(workspace.open_default(repo, { silent = true }))
      local m_ws = assert(workspace.create_managed({
        source_root = repo,
        name = "tab-managed",
        branch = "feat/tab-managed",
        worktree_base = wt_base,
        silent = true,
      }))

      assert(workspace.switch(def_ws.id))
      local def_tab = vim.api.nvim_get_current_tabpage()
      assert(def_ws.tabpage == def_tab, "default workspace should bind to tabpage")
      assert(
        (uv.fs_realpath(vim.fn.getcwd(-1, 0)) or vim.fn.getcwd(-1, 0)) == def_ws.root,
        "default tabpage cwd must match default root"
      )

      -- Open a file in default workspace and leave it dirty [+]
      vim.cmd("edit " .. vim.fn.fnameescape(def_ws.root .. "/README.md"))
      local def_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(def_buf, 0, -1, false, { "unsaved user edit" })
      assert(vim.bo[def_buf].modified == true)

      -- Switch to managed workspace: must allocate a distinct tabpage with its own :tcd
      local tabs_before = #vim.api.nvim_list_tabpages()
      assert(workspace.switch(m_ws.id))
      local m_tab = vim.api.nvim_get_current_tabpage()
      assert(m_tab ~= def_tab, "managed workspace must get a distinct tabpage")
      assert(m_ws.tabpage == m_tab)
      assert(#vim.api.nvim_list_tabpages() == tabs_before + 1)
      assert(
        (uv.fs_realpath(vim.fn.getcwd(-1, 0)) or vim.fn.getcwd(-1, 0)) == m_ws.root,
        "managed tabpage cwd must match managed root"
      )
      assert(workspace.current().id == m_ws.id)

      -- Switching back reuses default tabpage (no extra tabpage) and preserves dirty buffer intact
      local tabs_after_create = #vim.api.nvim_list_tabpages()
      assert(workspace.switch(def_ws.id))
      assert(vim.api.nvim_get_current_tabpage() == def_tab, "must reuse existing tabpage")
      assert(#vim.api.nvim_list_tabpages() == tabs_after_create, "must not duplicate tabpages")
      assert(
        (uv.fs_realpath(vim.fn.getcwd(-1, 0)) or vim.fn.getcwd(-1, 0)) == def_ws.root,
        "cwd must switch back to default root"
      )
      assert(vim.bo[def_buf].modified == true, "dirty buffer must remain modified")
      assert(
        vim.api.nvim_buf_get_lines(def_buf, 0, -1, false)[1] == "unsaved user edit",
        "dirty buffer content must remain untouched"
      )
    end)
    vim.cmd("silent! tabonly!")
    vim.cmd("silent! enew!")
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b) ~= "" then
        pcall(vim.api.nvim_buf_delete, b, { force = true })
      end
    end
    vim.cmd("silent! cd " .. vim.fn.fnameescape(orig_cwd))
    workspace.reset()
    storage._close_all()
    rm_rf(wt_base)
    rm_rf(repo)
    if not ok then
      error(err)
    end
  end
)

test(
  "external file writes refresh clean buffers and protect dirty [+] buffers with warning",
  function()
    local workspace = require("pide.workspace")
    local storage = require("pide.storage")
    local repo = make_git_repo("ws-dirty-guard")
    local orig_notify = vim.notify
    local ok, err = pcall(function()
      workspace.reset()
      local clean_file = repo .. "/clean.lua"
      local dirty_file = repo .. "/dirty.lua"
      local untouched_dirty = repo .. "/untouched_dirty.lua"
      vim.fn.writefile({ "return 'v1'" }, clean_file)
      vim.fn.writefile({ "return 'base'" }, dirty_file)
      vim.fn.writefile({ "return 'same-disk'" }, untouched_dirty)

      vim.cmd("edit " .. vim.fn.fnameescape(clean_file))
      local clean_buf = vim.api.nvim_get_current_buf()
      vim.cmd("split " .. vim.fn.fnameescape(dirty_file))
      local dirty_buf = vim.api.nvim_get_current_buf()
      vim.cmd("split " .. vim.fn.fnameescape(untouched_dirty))
      local untouched_buf = vim.api.nvim_get_current_buf()

      -- User makes unsaved edits in dirty_buf and untouched_buf
      vim.api.nvim_buf_set_lines(dirty_buf, 0, -1, false, { "return 'unsaved user change'" })
      vim.api.nvim_buf_set_lines(untouched_buf, 0, -1, false, { "return 'local draft only'" })
      assert(vim.bo[dirty_buf].modified == true)
      assert(vim.bo[untouched_buf].modified == true)
      assert(vim.bo[clean_buf].modified == false)

      -- External Agent writes clean_file and dirty_file on disk (untouched_dirty stays unchanged)
      vim.fn.writefile({ "return 'v2 from agent'" }, clean_file)
      vim.fn.writefile({ "return 'disk write from agent'" }, dirty_file)

      local notices = {}
      vim.notify = function(msg, level)
        table.insert(notices, { msg = msg, level = level })
      end

      local result = workspace.refresh_external_changes(repo)
      assert(#result.refreshed == 1, "expected 1 refreshed clean buffer, got " .. #result.refreshed)
      assert(#result.conflicts == 1, "expected 1 dirty conflict, got " .. #result.conflicts)
      assert(result.conflicts[1].buf == dirty_buf, "conflict should point to dirty_buf only")
      assert(
        vim.api.nvim_buf_get_lines(clean_buf, 0, -1, false)[1] == "return 'v2 from agent'",
        "clean buffer should reload latest disk content"
      )
      assert(vim.bo[clean_buf].modified == false)
      assert(
        vim.api.nvim_buf_get_lines(dirty_buf, 0, -1, false)[1] == "return 'unsaved user change'",
        "dirty buffer content must never be overwritten"
      )
      assert(vim.bo[dirty_buf].modified == true, "dirty buffer must stay modified")
      assert(
        #notices >= 1 and notices[1].level == vim.log.levels.WARN,
        "dirty buffer conflict must emit a clear warning notification"
      )
      assert(notices[1].msg:find("dirty.lua", 1, true), "warning must name conflicted file")
    end)
    vim.notify = orig_notify
    vim.cmd("silent! only!")
    vim.cmd("silent! enew!")
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b) ~= "" then
        pcall(vim.api.nvim_buf_delete, b, { force = true })
      end
    end
    workspace.reset()
    storage._close_all()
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
    assert(
      vim.fn.filereadable(repo .. "/.pide/lock") == 0,
      "lockfile should be removed by VimLeavePre"
    )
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
