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

test("lockfile reclaims stale dead and reused-PID locks", function()
  with_repo("lock-stale", function(repo)
    local storage = require("pide.workspace.storage")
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
    assert(not store.read_only, "stale lock and reclaim slot should be recovered")
    assert(vim.fn.filereadable(repo .. "/.pide/lock.reclaim.dead-1.1") == 0)
    store:close()

    write_lock_file(repo .. "/.pide/lock", {
      pid = vim.fn.getpid(),
      pgid = vim.fn.getpid(),
      start_time = "Mon Jan  1 00:00:00 1999",
      host = host,
      nonce = "reused-1",
    })
    local reused = storage.open(repo, { silent = true })
    assert(not reused.read_only)
    reused:close()
  end)
end)

test("lockfile degrades to read-only on foreign or invalid locks", function()
  with_repo("lock-degrade", function(repo)
    local storage = require("pide.workspace.storage")
    local host = uv.os_gethostname() or "unknown"
    for _, payload in ipairs({
      {
        pid = 12345,
        pgid = 12345,
        start_time = "Thu Dec  3 00:00:00 2026",
        host = host .. "-other",
        nonce = "foreign-1",
      },
      {
        pid = 0,
        pgid = 1,
        start_time = "Thu Dec  3 00:00:00 2026",
        host = host,
        nonce = "zero-pid",
      },
      "{not-valid-json",
    }) do
      write_lock_file(repo .. "/.pide/lock", payload)
      local ro = storage.open(repo, { silent = true })
      assert(ro.read_only == true)
      ro:close()
    end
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

      local repeat_res = buffer_guard.refresh_external_changes(repo, { silent = true })
      assert(#repeat_res.conflicts == 0)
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
