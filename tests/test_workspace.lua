local buffer_guard = require("pide.workspace.buffer_guard")
local util = require("pide.util")
local workspace = require("pide.workspace")

local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local suite = helpers.new_suite("workspace")

local function mkdir_p(path)
  vim.fn.mkdir(path, "p")
end

local function make_extra_repo(prefix, track)
  local dir = track(helpers.make_external_temp_dir(prefix or "repo"))
  return helpers.make_git_repo(dir)
end

local function with_repo(prefix, fn, opts)
  opts = opts or {}
  helpers.with_workspace({
    prefix = prefix,
    external_temp = true,
    setup = false,
    open_default = false,
  }, function(ctx)
    if opts.real_git_cache ~= true then
      ctx.on_cleanup("clear git status runner", function()
        workspace.set_git_status_runner(nil)
      end)
      workspace.set_git_status_runner(function() end)
    end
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

local function count_spawns(trace_path)
  local spawns = 0
  for _, rec in ipairs(helpers.read_jsonl(trace_path)) do
    if rec.kind == "spawn" then
      spawns = spawns + 1
    end
  end
  return spawns
end

local function build_seed_process_script(cmd_json, norm_repo)
  return string.format(
    [[
    local pide = require("pide")
    local workspace = require("pide.workspace")
    local thread = require("pide.thread")
    local comments = require("pide.comments")

    pide.setup({ agent = { command = vim.json.decode(%q) } })
    local ws = assert(workspace.open_default(%q, { silent = true, skip_git_cache_refresh = true }))
    local t1 = assert(thread.create({ ws_id = ws.id, title = "Alpha" }))
    assert(thread.send(t1.id, "seed alpha turn"))
    assert(vim.wait(3000, function()
      return t1.status == "idle"
    end))
    assert(thread.update_draft(t1.id, "unsent alpha draft"))
    assert(thread.create({ ws_id = ws.id, title = "Beta" }))
    local c1 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      side = "modified",
      start_line = 1,
      end_line = 1,
      text = "first comment",
    }))
    assert(c1.id == "C-1")
    pide.reset_all()
    ]],
    cmd_json,
    norm_repo
  )
end

local function build_reopen_process_script(cmd_json, norm_repo, do_append)
  local append_block = do_append
      and [[
    assert(thread.create({ ws_id = ws.id, title = "Gamma" }))
    local c2 = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      side = "modified",
      start_line = 1,
      end_line = 1,
      text = "second comment",
    }))
    assert(c2.id == "C-2")
      ]]
    or ""
  return string.format(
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
    local ws = assert(workspace.open_default(%q, { silent = true, skip_git_cache_refresh = true }))
    assert(util.path_eq(ws.root, util.normalize_path(%q)))
    assert(ws.restore_result ~= nil)
    assert(ws.restore_result.ok == true)
    assert(read_bytes(threads_path) == before_threads, "threads.json rewritten")
    assert(read_bytes(comments_path) == before_comments, "comments.json rewritten")

    local list = thread.list(ws.id)
    assert(#list == 2, "expected 2 auto-restored threads, got " .. #list)
    local by_title = {}
    for _, th in ipairs(list) do
      by_title[th.title] = th
    end
    assert(by_title.Alpha ~= nil)
    assert(by_title.Beta ~= nil)
    assert(#by_title.Alpha.messages == 2)
    assert(by_title.Alpha.composer_draft == "unsent alpha draft")

    local clist = comments.list(ws.id)
    assert(#clist == 1)
    assert(clist[1].id == "C-1")
    assert(clist[1].messages[1].text == "first comment")
    %s
    pide.reset_all()
    ]],
    norm_repo,
    norm_repo,
    cmd_json,
    norm_repo,
    norm_repo,
    append_block
  )
end

local function build_third_process_script(cmd_json, norm_repo)
  return string.format(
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
    local ws = assert(workspace.open_default(%q, { silent = true, skip_git_cache_refresh = true }))
    assert(util.path_eq(ws.root, util.normalize_path(%q)))
    assert(read_bytes(threads_path) == before_threads)
    assert(read_bytes(comments_path) == before_comments)

    local list = thread.list(ws.id)
    assert(#list == 3, "expected 3 threads in process 3, got " .. #list)
    local by_title = {}
    for _, th in ipairs(list) do
      by_title[th.title] = th
    end
    assert(by_title.Alpha ~= nil)
    assert(by_title.Beta ~= nil)
    assert(by_title.Gamma ~= nil)
    assert(by_title.Alpha.composer_draft == "unsent alpha draft")

    local clist = comments.list(ws.id)
    assert(#clist == 2)
    local c_by_id = {}
    for _, c in ipairs(clist) do
      c_by_id[c.id] = c
    end
    assert(c_by_id["C-1"] ~= nil)
    assert(c_by_id["C-1"].messages[1].text == "first comment")
    assert(c_by_id["C-2"] ~= nil)
    assert(c_by_id["C-2"].messages[1].text == "second comment")
    pide.reset_all()
    ]],
    norm_repo,
    norm_repo,
    cmd_json,
    norm_repo,
    norm_repo
  )
end

suite.test(
  "create_managed shares project_id, isolates worktree, and avoids nested .pide-worktrees",
  function()
    with_repo("ws-repo-a", function(repo_a, track)
      local repo_b = make_extra_repo("ws-repo-b", track)
      local wt_base = track(helpers.make_external_temp_dir("ws-worktrees"))

      local head_a = helpers.git(repo_a, "rev-parse", "HEAD")
      local def_ws =
        assert(workspace.open_default(repo_a, { silent = true, skip_git_cache_refresh = true }))
      helpers.assert_eq(def_ws.kind, "default")
      helpers.assert_eq(def_ws.base_ref, head_a)
      helpers.assert_eq(def_ws.active, true)

      local managed = assert(workspace.create_managed({
        source_root = repo_a,
        name = "feat auth",
        branch = "feat/auth",
        base_ref = "main",
        worktree_base = wt_base,
        initial_prompt = "Implement JWT verification",
        silent = true,
        skip_git_cache_refresh = true,
      }))
      helpers.assert_eq(managed.kind, "managed")
      helpers.assert_eq(managed.branch, "feat/auth")
      helpers.assert_eq(managed.base_ref, head_a)
      helpers.assert_eq(managed.initial_prompt, "Implement JWT verification")
      helpers.assert_eq(managed.project_id, def_ws.project_id)
      assert(managed.root ~= def_ws.root)
      local proj_b = assert(workspace.project_id(repo_b))
      assert(proj_b ~= def_ws.project_id)

      vim.fn.writefile({ "modified in worktree" }, managed.root .. "/app.lua")
      helpers.assert_eq(vim.fn.readfile(def_ws.root .. "/app.lua")[1], "local a = 1")

      local from_managed = assert(workspace.create_managed({
        source_root = managed.root,
        name = "nested check",
        branch = "feat/from-managed",
        silent = true,
        skip_git_cache_refresh = true,
      }))
      track(vim.fn.fnamemodify(from_managed.root, ":h"))
      assert(not from_managed.root:find("%.pide%-worktrees/.*%.pide%-worktrees"))
    end)
  end
)

suite.test(
  "workspace.status falls back to persisted threads.json and prefers live thread provider",
  function()
    with_repo("ws-status-provider", function(repo_a, track)
      local wt_base = track(helpers.make_external_temp_dir("ws-status-wt"))
      local head_a = helpers.git(repo_a, "rev-parse", "HEAD")
      local def_ws =
        assert(workspace.open_default(repo_a, { silent = true, skip_git_cache_refresh = true }))
      local managed = assert(workspace.create_managed({
        source_root = repo_a,
        name = "feat auth",
        branch = "feat/auth",
        base_ref = "main",
        worktree_base = wt_base,
        silent = true,
        skip_git_cache_refresh = true,
      }))

      vim.fn.writefile({ "modified in worktree" }, managed.root .. "/app.lua")
      assert(
        managed.store:write_json(
          "threads.json",
          { threads = { { id = "t-disk", title = "Auth", status = "running" } } }
        )
      )
      assert(def_ws.store:write_json("comments.json", { comments = {} }))
      helpers.assert_eq(helpers.git(def_ws.root, "status", "--short"), "")
      helpers.assert_eq(helpers.git(managed.root, "status", "--short"), "M app.lua")

      local persisted_st = assert(workspace.status(managed.id))
      helpers.assert_eq(#persisted_st.active_threads, 1)
      helpers.assert_eq(persisted_st.active_threads[1].id, "t-disk")

      workspace.set_thread_status_provider(function(ws_id)
        return ws_id == managed.id and { { id = "t-live", status = "running" } } or {}
      end)
      local st = assert(workspace.status(managed.id))
      helpers.assert_eq(st.branch, "feat/auth")
      helpers.assert_eq(st.base_ref, head_a)
      helpers.assert_eq(st.dirty, true)
      helpers.assert_eq(st.changes[1].path, "app.lua")
      helpers.assert_eq(#st.active_threads, 1)
      helpers.assert_eq(st.active_threads[1].id, "t-live")
    end)
  end
)

suite.test(
  "open_default rejects linked worktrees and open_managed rejects main repo and external worktrees",
  function()
    with_repo("ws-kind-guards", function(repo_a, track)
      local wt_base = track(helpers.make_external_temp_dir("ws-kind-wt"))
      local managed = assert(workspace.create_managed({
        source_root = repo_a,
        name = "guard-wt",
        branch = "feat/guard-wt",
        worktree_base = wt_base,
        silent = true,
        skip_git_cache_refresh = true,
      }))

      local linked_ws, linked_err =
        workspace.open_default(managed.root, { silent = true, skip_git_cache_refresh = true })
      helpers.assert_eq(linked_ws, nil)
      helpers.assert_eq(type(linked_err), "string")

      local main_ws, main_err =
        workspace.open_managed(repo_a, { silent = true, skip_git_cache_refresh = true })
      helpers.assert_eq(main_ws, nil)
      helpers.assert_eq(type(main_err), "string")

      local ext_wt = track(helpers.make_external_temp_dir("ws-ext-wt")) .. "/ext"
      helpers.git(repo_a, "worktree", "add", "-b", "feat/external", ext_wt, "HEAD")
      mkdir_p(ext_wt .. "/.pide")
      local ext_ws, ext_err =
        workspace.open_managed(ext_wt, { silent = true, skip_git_cache_refresh = true })
      helpers.assert_eq(ext_ws, nil)
      helpers.assert_eq(type(ext_err), "string")
      helpers.assert_eq(vim.fn.isdirectory(ext_wt .. "/.pide/sessions"), 0)
    end)
  end
)

suite.test(
  "open_managed degrades to read-only when locked and retains persisted base_ref across commits",
  function()
    with_repo("ws-managed-reopen", function(repo_a, track)
      local wt_base = track(helpers.make_external_temp_dir("ws-reopen-wt"))
      local head_a = helpers.git(repo_a, "rev-parse", "HEAD")
      local def_ws =
        assert(workspace.open_default(repo_a, { silent = true, skip_git_cache_refresh = true }))
      local managed = assert(workspace.create_managed({
        source_root = repo_a,
        name = "reopen-wt",
        branch = "feat/reopen",
        base_ref = "main",
        worktree_base = wt_base,
        silent = true,
        skip_git_cache_refresh = true,
      }))

      helpers.run_child_nvim(string.format(
        [[
        local workspace = require("pide.workspace")
        local reopened = assert(workspace.open_managed(%q, {
          silent = true,
          skip_git_cache_refresh = true,
        }))
        assert(reopened.kind == "managed")
        assert(reopened.read_only == true)
        vim.cmd("qall!")
        ]],
        managed.root
      ))

      vim.fn.writefile({ "worktree edit" }, managed.root .. "/app.lua")
      helpers.git(managed.root, "add", "app.lua")
      helpers.git(managed.root, "commit", "-m", "worktree commit")
      assert(helpers.git(managed.root, "rev-parse", "HEAD") ~= head_a)

      managed.store:close()
      workspace.reset()
      local reattached = assert(
        workspace.open_managed(managed.root, { silent = true, skip_git_cache_refresh = true })
      )
      helpers.assert_eq(reattached.kind, "managed")
      helpers.assert_eq(reattached.read_only, false)
      helpers.assert_eq(reattached.project_id, def_ws.project_id)
      helpers.assert_eq(reattached.base_ref, head_a)
    end)
  end
)

suite.test("open_default and switch isolate workspace tabpages with per-tab :tcd", function()
  with_repo("ws-tabs-iso", function(repo, track)
    local other_repo = make_extra_repo("ws-other", track)
    local wt_base = track(helpers.make_external_temp_dir("ws-tabs-wt"))

    vim.cmd("edit " .. vim.fn.fnameescape(other_repo .. "/app.lua"))
    local foreign_tab = vim.api.nvim_get_current_tabpage()

    local def_ws =
      assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
    local def_tab = vim.api.nvim_get_current_tabpage()
    assert(def_tab ~= foreign_tab)
    helpers.assert_eq(def_ws.tabpage, def_tab)
    assert(util.path_eq(util.normalize_path(vim.fn.getcwd(-1, 0)), def_ws.root))

    local m_ws = assert(workspace.create_managed({
      source_root = repo,
      name = "tab-managed",
      branch = "feat/tab-managed",
      worktree_base = wt_base,
      silent = true,
      skip_git_cache_refresh = true,
    }))
    local tabs_before = #vim.api.nvim_list_tabpages()
    assert(workspace.switch(m_ws.id))
    local m_tab = vim.api.nvim_get_current_tabpage()
    assert(m_tab ~= def_tab)
    helpers.assert_eq(m_ws.tabpage, m_tab)
    helpers.assert_eq(#vim.api.nvim_list_tabpages(), tabs_before + 1)
    assert(util.path_eq(util.normalize_path(vim.fn.getcwd(-1, 0)), m_ws.root))
  end)
end)

suite.test(
  "native tab navigation and tabclose sync active workspace while preserving dirty edits",
  function()
    with_repo("ws-tabs-nav", function(repo, track)
      local wt_base = track(helpers.make_external_temp_dir("ws-tabs-nav-wt"))
      local def_ws =
        assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
      local def_tab = vim.api.nvim_get_current_tabpage()

      vim.cmd("edit " .. vim.fn.fnameescape(def_ws.root .. "/app.lua"))
      local def_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(def_buf, 0, -1, false, { "unsaved user edit" })

      local m_ws = assert(workspace.create_managed({
        source_root = repo,
        name = "tab-nav",
        branch = "feat/tab-nav",
        worktree_base = wt_base,
        silent = true,
        skip_git_cache_refresh = true,
      }))
      assert(workspace.switch(m_ws.id))

      vim.cmd("tabprevious")
      helpers.assert_eq(vim.api.nvim_get_current_tabpage(), def_tab)
      helpers.assert_eq(def_ws.active, true)
      helpers.assert_eq(m_ws.active, false)
      helpers.assert_eq(workspace.current().id, def_ws.id)

      vim.cmd("tabnext")
      vim.cmd("tabclose")
      helpers.assert_eq(m_ws.tabpage, nil)
      helpers.assert_eq(workspace.current().id, def_ws.id)

      local tabs_after_close = #vim.api.nvim_list_tabpages()
      assert(workspace.switch(def_ws.id))
      helpers.assert_eq(#vim.api.nvim_list_tabpages(), tabs_after_close)
      helpers.assert_eq(vim.bo[def_buf].modified, true)
      helpers.assert_eq(vim.api.nvim_buf_get_lines(def_buf, 0, -1, false)[1], "unsaved user edit")
    end)
  end
)

suite.test(
  "buffer_guard reloads clean buffers under noautoread without touching untouched dirty drafts",
  function()
    with_repo("ws-bg-clean", function(repo, _, ctx)
      local orig_autoread = vim.o.autoread
      ctx.on_cleanup("restore autoread", function()
        vim.o.autoread = orig_autoread
      end)
      vim.o.autoread = false

      local clean_file = repo .. "/clean.lua"
      local untouched_dirty = repo .. "/untouched_dirty.lua"
      vim.fn.writefile({ "return 'v1'" }, clean_file)
      vim.fn.writefile({ "return 'same-disk'" }, untouched_dirty)

      vim.cmd("edit " .. vim.fn.fnameescape(clean_file))
      local clean_buf = vim.api.nvim_get_current_buf()
      vim.cmd("split " .. vim.fn.fnameescape(untouched_dirty))
      local untouched_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(untouched_buf, 0, -1, false, { "local draft only" })

      vim.fn.writefile({ "return 'v2 from agent'" }, clean_file)
      buffer_guard.attach()

      local result = buffer_guard.refresh_external_changes(repo, { silent = true })
      helpers.assert_eq(#result.refreshed, 1)
      helpers.assert_eq(#result.conflicts, 0)
      helpers.assert_eq(
        vim.api.nvim_buf_get_lines(clean_buf, 0, -1, false)[1],
        "return 'v2 from agent'"
      )
      helpers.assert_eq(vim.bo[clean_buf].modified, false)
      helpers.assert_eq(
        vim.api.nvim_buf_get_lines(untouched_buf, 0, -1, false)[1],
        "local draft only"
      )
      helpers.assert_eq(vim.bo[untouched_buf].modified, true)
    end)
  end
)

suite.test(
  "buffer_guard preserves dirty [+] edits on external modification or creation and warns",
  function()
    with_repo("ws-bg-dirty", function(repo, _, ctx)
      local orig_autoread = vim.o.autoread
      ctx.on_cleanup("restore autoread", function()
        vim.o.autoread = orig_autoread
      end)
      vim.o.autoread = false

      buffer_guard.track_new_files()
      local dirty_file = repo .. "/dirty.lua"
      local new_file = repo .. "/created_externally.lua"
      vim.fn.writefile({ "AAAA" }, dirty_file)

      vim.cmd("edit " .. vim.fn.fnameescape(dirty_file))
      local dirty_buf = vim.api.nvim_get_current_buf()
      vim.cmd("split " .. vim.fn.fnameescape(new_file))
      local new_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(dirty_buf, 0, -1, false, { "unsaved user change" })
      vim.api.nvim_buf_set_lines(new_buf, 0, -1, false, { "unsaved new buffer" })

      vim.fn.writefile({ "BBBB-external-change" }, dirty_file)
      local st = assert(vim.uv.fs_stat(dirty_file))
      assert(vim.uv.fs_utime(dirty_file, st.mtime.sec + 2, st.mtime.sec + 2))
      vim.fn.writefile({ "agent created file" }, new_file)

      local notices = {}
      vim.notify = function(msg, level)
        table.insert(notices, { msg = msg, level = level })
      end

      local result = buffer_guard.refresh_external_changes(repo)
      helpers.assert_eq(#result.conflicts, 2)
      helpers.assert_eq(
        vim.api.nvim_buf_get_lines(dirty_buf, 0, -1, false)[1],
        "unsaved user change"
      )
      helpers.assert_eq(vim.api.nvim_buf_get_lines(new_buf, 0, -1, false)[1], "unsaved new buffer")
      helpers.assert_eq(#notices, 1)
      helpers.assert_eq(notices[1].level, vim.log.levels.WARN)
      helpers.assert_contains(notices[1].msg, "dirty.lua")
      helpers.assert_contains(notices[1].msg, "created_externally.lua")

      local repeat_res = buffer_guard.refresh_external_changes(repo, { silent = true })
      helpers.assert_eq(#repeat_res.refreshed, 0)
      helpers.assert_eq(#repeat_res.conflicts, 1)
      helpers.assert_eq(repeat_res.conflicts[1].buf, new_buf)
    end)
  end
)

suite.test(
  "attach_external adopts worktree without moving, renaming on disk, or deleting on archive",
  function()
    with_repo("ws-ext-attach", function(repo, track)
      local def_ws =
        assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
      local ext_dir = track(helpers.make_external_temp_dir("ws-ext-dir")) .. "/my-ext-wt"
      helpers.git(repo, "worktree", "add", "-b", "feat/ext-life", ext_dir, "HEAD")
      local sentinel = ext_dir .. "/app.lua"
      vim.fn.writefile({ "keep intact" }, sentinel)

      local ext_ws = assert(workspace.attach_external(ext_dir, {
        name = "External Review",
        base_ref = "main",
        silent = true,
        skip_git_cache_refresh = true,
      }))
      helpers.assert_eq(ext_ws.kind, "external")
      helpers.assert_eq(ext_ws.name, "External Review")
      helpers.assert_eq(ext_ws.branch, "feat/ext-life")
      helpers.assert_eq(ext_ws.project_id, def_ws.project_id)
      assert(util.path_eq(ext_ws.root, util.normalize_path(ext_dir)))

      local bad_managed, bad_err =
        workspace.open_managed(ext_dir, { silent = true, skip_git_cache_refresh = true })
      helpers.assert_eq(bad_managed, nil)
      helpers.assert_eq(type(bad_err), "string")

      local renamed = assert(workspace.rename(ext_ws.id, "Renamed External"))
      helpers.assert_eq(renamed.name, "Renamed External")
      assert(util.path_eq(renamed.root, util.normalize_path(ext_dir)))

      local archived = assert(workspace.archive(ext_ws.id))
      helpers.assert_eq(archived.archived, true)
      helpers.assert_eq(vim.fn.readfile(sentinel)[1], "keep intact")

      local bad_path = workspace.attach_external(ext_dir .. "/missing", { silent = true })
      helpers.assert_eq(bad_path, nil)
    end)
  end
)

suite.test(
  "Ex commands attach, rename, archive, and restore external workspaces with lifecycle events",
  function()
    with_repo("ws-ex-roundtrip", function(repo, track)
      local def_ws =
        assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
      local ext_dir = track(helpers.make_external_temp_dir("ws-rt-ext")) .. "/wt"
      helpers.git(repo, "worktree", "add", "-b", "feat/roundtrip", ext_dir, "HEAD")

      local events = {}
      local unsub = workspace.on_event(function(ev)
        if ev.type ~= "workspace_status_changed" then
          table.insert(events, ev.type)
        end
      end)

      vim.cmd("PideWorkspaceAttach " .. vim.fn.fnameescape(ext_dir))
      local ext_ws = assert(workspace.current())
      helpers.assert_eq(ext_ws.kind, "external")

      vim.cmd("PideWorkspaceRename Custom Display")
      helpers.assert_eq(ext_ws.name, "Custom Display")

      vim.cmd("PideWorkspaceArchive")
      helpers.assert_eq(ext_ws.archived, true)
      helpers.assert_eq(#workspace.list(), 1)
      helpers.assert_eq(#workspace.list_archived(), 1)
      helpers.assert_eq(workspace.current().id, def_ws.id)

      vim.cmd("PideWorkspaceRestore Custom Display")
      helpers.assert_eq(ext_ws.archived, false)
      helpers.assert_eq(#workspace.list(), 2)
      helpers.assert_eq(workspace.current().id, ext_ws.id)

      unsub()
      helpers.assert_eq(events, {
        "workspace_attached",
        "workspace_renamed",
        "workspace_archived",
        "workspace_restored",
      })
    end)
  end
)

suite.test(
  "workspace rename rejects blanks, persists custom name across reopen, and archive blocks switch",
  function()
    with_repo("ws-lifecycle-persist", function(repo, track)
      local def_ws =
        assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
      local ext_dir = track(helpers.make_external_temp_dir("ws-persist-ext")) .. "/wt"
      helpers.git(repo, "worktree", "add", "-b", "feat/persist", ext_dir, "HEAD")

      local ext_ws =
        assert(workspace.attach_external(ext_dir, { silent = true, skip_git_cache_refresh = true }))
      local blank_res, blank_err = workspace.rename(ext_ws.id, "   ")
      helpers.assert_eq(blank_res, nil)
      helpers.assert_eq(type(blank_err), "string")

      assert(workspace.rename(ext_ws.id, "Custom Display"))
      assert(workspace.archive(ext_ws.id))
      helpers.assert_eq(workspace.find_archived(ext_ws.id).id, ext_ws.id)
      helpers.assert_eq(workspace.find_archived("Custom Display").id, ext_ws.id)
      helpers.assert_eq(workspace.find_archived(def_ws.id), nil)

      local sw_res, sw_err = workspace.switch(ext_ws.id)
      helpers.assert_eq(sw_res, nil)
      helpers.assert_eq(type(sw_err), "string")

      ext_ws.store:close()
      def_ws.store:close()
      workspace.reset()
      local reopened =
        assert(workspace.attach_external(ext_dir, { silent = true, skip_git_cache_refresh = true }))
      helpers.assert_eq(reopened.name, "Custom Display")
    end)
  end
)

suite.test(
  "workspace.get_status reports clean, ahead/behind, dirty counts, and missing base_ref",
  function()
    with_repo("ws-status", function(repo, track)
      local wt_base = track(helpers.make_external_temp_dir("ws-status-wt"))
      assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
      local managed = assert(workspace.create_managed({
        source_root = repo,
        name = "status-check",
        branch = "feat/status",
        base_ref = "main",
        worktree_base = wt_base,
        silent = true,
        skip_git_cache_refresh = true,
      }))

      local clean = assert(workspace.get_status(managed.id))
      helpers.assert_eq(clean.branch, "feat/status")
      helpers.assert_eq(clean.base_ref, "main")
      helpers.assert_eq(clean.dirty, false)
      helpers.assert_eq({ clean.ahead, clean.behind }, { 0, 0 })
      helpers.assert_eq({ clean.staged, clean.unstaged, clean.untracked }, { 0, 0, 0 })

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
      helpers.assert_eq({ dirty.ahead, dirty.behind }, { 2, 1 })
      helpers.assert_eq(dirty.dirty, true)
      helpers.assert_eq({ dirty.staged, dirty.unstaged, dirty.untracked }, { 1, 1, 1 })

      managed.base_name = nil
      managed.base_ref = nil
      local no_base = assert(workspace.get_status(managed.id))
      helpers.assert_eq(no_base.base_ref, nil)
      helpers.assert_eq({ no_base.ahead, no_base.behind }, { 0, 0 })
      helpers.assert_eq(no_base.dirty, true)
    end)
  end
)

suite.test(
  "preview_archive and archive block on active threads, subagents, and background until forced",
  function()
    helpers.with_workspace({
      prefix = "ws-archive-tasks",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      local subagents = require("pide.subagents")
      local background = require("pide.background")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "Worker Thread" }))
      th.status = "running"

      local orig_runs = subagents.active_runs
      local orig_bg = background.active_tasks
      ctx.on_cleanup("restore active task providers", function()
        subagents.active_runs = orig_runs
        background.active_tasks = orig_bg
      end)
      subagents.active_runs = function(ws_id)
        return ws_id == ctx.ws.id and { { run_id = "run-1", role = "worker", status = "running" } }
          or {}
      end
      background.active_tasks = function(ws_id)
        return ws_id == ctx.ws.id and { { id = "bg-1", command = "npm test", status = "running" } }
          or {}
      end

      local preview = assert(workspace.preview_archive(ctx.ws.id))
      helpers.assert_eq(preview.has_active, true)
      helpers.assert_eq(preview.threads[1].id, th.id)
      helpers.assert_eq(preview.subagents[1].run_id, "run-1")
      helpers.assert_eq(preview.background[1].id, "bg-1")

      local blocked, block_err, block_preview = workspace.archive(ctx.ws.id)
      helpers.assert_eq(blocked, nil)
      helpers.assert_contains(block_err, "1 thread")
      helpers.assert_contains(block_err, "1 subagent")
      helpers.assert_contains(block_err, "1 background")
      helpers.assert_eq(block_preview.has_active, true)
      helpers.assert_eq(ctx.ws.archived, false)

      local forced = assert(workspace.archive(ctx.ws.id, { force = true }))
      helpers.assert_eq(forced.archived, true)
    end)
  end
)

suite.test(
  "menus.workspace_archive confirm dialog lists active threads, subagents, and background tasks",
  function()
    helpers.with_workspace({
      prefix = "ws-archive-menu",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      local menus = require("pide.menus")
      local subagents = require("pide.subagents")
      local background = require("pide.background")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "Worker Thread" }))
      th.status = "running"

      local orig_runs = subagents.active_runs
      local orig_bg = background.active_tasks
      ctx.on_cleanup("restore active task providers", function()
        subagents.active_runs = orig_runs
        background.active_tasks = orig_bg
      end)
      subagents.active_runs = function(ws_id)
        return ws_id == ctx.ws.id and { { run_id = "run-1", role = "worker", status = "running" } }
          or {}
      end
      background.active_tasks = function(ws_id)
        return ws_id == ctx.ws.id and { { id = "bg-1", command = "npm test", status = "running" } }
          or {}
      end

      local confirm = assert(menus.workspace_archive())
      ctx.on_cleanup("close archive confirm", function()
        pcall(confirm.close)
      end)
      local text = helpers.buf_text(confirm.buf)
      helpers.assert_contains(text, "Worker Thread")
      helpers.assert_contains(text, "run-1")
      helpers.assert_contains(text, "npm test")
      confirm.close()
      helpers.assert_eq(ctx.ws.archived, false)
    end)
  end
)

suite.test("attach_external refuses unloaded managed worktrees without overwriting kind", function()
  with_repo("ws-ext-managed-guard", function(repo, track)
    local wt_base = track(helpers.make_external_temp_dir("ws-ext-managed-wt"))
    local managed = assert(workspace.create_managed({
      source_root = repo,
      name = "Managed Guard",
      branch = "feat/managed-guard",
      worktree_base = wt_base,
      silent = true,
      skip_git_cache_refresh = true,
    }))
    local managed_root = managed.root
    workspace.reset()

    local res, err =
      workspace.attach_external(managed_root, { silent = true, skip_git_cache_refresh = true })
    helpers.assert_eq(res, nil)
    helpers.assert_eq(type(err), "string")

    local reopened =
      assert(workspace.open_managed(managed_root, { silent = true, skip_git_cache_refresh = true }))
    helpers.assert_eq(reopened.kind, "managed")
    helpers.assert_eq(reopened.name, "Managed Guard")
  end)
end)

suite.test("test helpers provision twin repos and run concurrent child nvim processes", function()
  helpers.with_workspace({
    prefix = "ws-helpers-twins",
    external_temp = true,
    setup = false,
    create_repo = false,
  }, function(ctx)
    local dir = ctx.run_dir
    local repo_a, repo_b = helpers.make_twin_repos(dir, "same-name")
    assert(repo_a ~= repo_b)
    helpers.assert_eq(vim.fn.fnamemodify(repo_a, ":t"), "same-name")
    helpers.assert_eq(vim.fn.fnamemodify(repo_b, ":t"), "same-name")
    helpers.assert_eq(
      helpers.git(repo_a, "config", "--local", "--get", "user.email"),
      "test@pide.local"
    )
    helpers.assert_eq(helpers.git(repo_a, "config", "--local", "--get", "core.autocrlf"), "false")

    local script_tpl = [[
local ws = assert(require("pide.workspace").open_default(%q, {
  silent = true,
  skip_git_cache_refresh = true,
}))
vim.fn.writefile({ vim.json.encode({ project_id = ws.project_id, root = ws.root }) }, %q)
require("pide").reset_all()
]]
    local out_a = dir .. "/child-a.json"
    local out_b = dir .. "/child-b.json"
    local h1 = start_tracked_child(ctx, "cleanup h1", string.format(script_tpl, repo_a, out_a))
    local h2 = start_tracked_child(ctx, "cleanup h2", string.format(script_tpl, repo_b, out_b))
    helpers.wait_child_nvim(h1, 15000)
    helpers.wait_child_nvim(h2, 15000)

    local info_a = vim.json.decode(helpers.read_file(out_a))
    local info_b = vim.json.decode(helpers.read_file(out_b))
    assert(info_a.root ~= info_b.root)
    assert(info_a.project_id ~= info_b.project_id)
  end)
end)

suite.test("test helpers create linked worktrees on requested branch", function()
  with_temp_dir("ws-helpers-wt", function(dir)
    local repo = helpers.make_git_repo(dir, "main-repo")
    local wt = helpers.make_linked_worktree(repo, dir .. "/wt-feat", "feat/linked")
    helpers.assert_eq(vim.fn.isdirectory(wt), 1)
    helpers.assert_eq(helpers.git(wt, "rev-parse", "--abbrev-ref", "HEAD"), "feat/linked")
  end)
end)

suite.test("test helpers snapshot git state and valid or corrupt .pide JSON files", function()
  with_temp_dir("ws-helpers-snap", function(dir)
    local repo = helpers.make_git_repo(dir, "snap-repo")
    mkdir_p(repo .. "/.pide/artifacts")
    vim.fn.writefile({ '{"ok":true}' }, repo .. "/.pide/threads.json")
    vim.fn.writefile({ "{broken" }, repo .. "/.pide/artifacts/workspace.json")
    vim.fn.writefile({ "-- unstaged" }, repo .. "/app.lua")

    local snap = helpers.snapshot_repo_state(repo)
    helpers.assert_eq(#snap.head, 40)
    assert(vim.startswith(snap.status, " M app.lua"))
    helpers.assert_contains(snap.status, ".pide/")
    helpers.assert_contains(snap.index, "app.lua")
    helpers.assert_eq(snap.pide_json["threads.json"].decoded.ok, true)
    helpers.assert_eq(snap.pide_json["threads.json"].decode_err, nil)
    helpers.assert_eq(snap.pide_json["artifacts/workspace.json"].decoded, nil)
    helpers.assert_eq(type(snap.pide_json["artifacts/workspace.json"].decode_err), "string")
  end)
end)

suite.test(
  "workspace.resolve rejects explicit unknown, empty, read-only, archived, and closed targets",
  function()
    with_repo("ws-resolve", function(repo)
      local ws =
        assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))

      local cur, cur_err = workspace.resolve(nil, { writable = true })
      helpers.assert_eq(cur, ws)
      helpers.assert_eq(cur_err, nil)

      local miss, miss_err = workspace.resolve("ws-nonexistent")
      helpers.assert_eq(miss, nil)
      helpers.assert_contains(miss_err, "not found")

      local empty_res = workspace.resolve("")
      helpers.assert_eq(empty_res, nil)

      ws.store.read_only = true
      local ro_res, ro_err = workspace.resolve(ws.id, { writable = true })
      helpers.assert_eq(ro_res, nil)
      helpers.assert_eq(ro_err, "read_only")
      helpers.assert_eq(workspace.resolve(ws.id), ws)
      ws.store.read_only = false

      local _ = assert(workspace.archive(ws.id))
      local _, arch_err = workspace.resolve(ws.id)
      helpers.assert_contains(arch_err, "archived")
      helpers.assert_eq(workspace.resolve(ws.id, { allow_archived = true }), ws)

      ws.store:close()
      local closed_res, closed_err = workspace.resolve(ws.id, { allow_archived = true })
      helpers.assert_eq(closed_res, nil)
      helpers.assert_contains(closed_err, "closed")
    end)
  end
)

suite.test("workspace.rename preserves extra metadata fields in workspace.json", function()
  with_repo("ws-meta-extra", function(repo)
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

    local ws =
      assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
    helpers.assert_eq(ws.name, "InitialName")
    assert(workspace.rename(ws.id, "RenamedOk"))

    local after_rename = vim.json.decode(helpers.read_file(meta_path))
    helpers.assert_eq(after_rename.name, "RenamedOk")
    helpers.assert_eq(after_rename.initial_prompt, "keep prompt")
    helpers.assert_eq(after_rename.custom_extra.keep, true)
  end)
end)

suite.test(
  "corrupt or non-object workspace.json blocks rename, archive, and restore with rollback",
  function()
    with_repo("ws-meta-corrupt", function(repo)
      local meta_path = repo .. "/.pide/artifacts/workspace.json"
      local ws = assert(workspace.open_default(repo, {
        name = "RenamedOk",
        silent = true,
        skip_git_cache_refresh = true,
      }))

      local events = {}
      local unsub = workspace.on_event(function(ev)
        table.insert(events, ev.type)
      end)

      for _, bad_raw in ipairs({ "{corrupt-json", "[]", '"scalar"' }) do
        vim.fn.writefile({ bad_raw }, meta_path)
        local expected_raw = helpers.read_file(meta_path)

        local r_ws = workspace.rename(ws.id, "ShouldFail")
        helpers.assert_eq(r_ws, nil)
        helpers.assert_eq(ws.name, "RenamedOk")
        helpers.assert_eq(helpers.read_file(meta_path), expected_raw)

        local a_ws = workspace.archive(ws.id)
        helpers.assert_eq(a_ws, nil)
        helpers.assert_eq(ws.archived, false)
        helpers.assert_eq(ws.active, true)
      end

      vim.fn.writefile({ vim.json.encode({ name = "RenamedOk" }) }, meta_path)
      assert(workspace.archive(ws.id))
      local saved_archived_at = ws.archived_at
      events = {}

      vim.fn.writefile({ "[1, 2, 3]" }, meta_path)
      local corrupt_before_restore = helpers.read_file(meta_path)
      local res_ws = workspace.restore_archived(ws.id)
      unsub()

      helpers.assert_eq(res_ws, nil)
      helpers.assert_eq(ws.archived, true)
      helpers.assert_eq(ws.archived_at, saved_archived_at)
      helpers.assert_eq(helpers.read_file(meta_path), corrupt_before_restore)
      helpers.assert_eq(#events, 0)
    end)
  end
)

suite.test(
  "attach_external rejects corrupt workspace.json without registering or emitting",
  function()
    with_repo("ws-ext-corrupt", function(repo)
      local meta_path = repo .. "/.pide/artifacts/workspace.json"
      mkdir_p(repo .. "/.pide/artifacts")
      vim.fn.writefile({ "{corrupt-meta" }, meta_path)
      local raw = helpers.read_file(meta_path)

      local events = {}
      local unsub = workspace.on_event(function(ev)
        table.insert(events, ev.type)
      end)

      local ext, err =
        workspace.attach_external(repo, { silent = true, skip_git_cache_refresh = true })
      unsub()
      helpers.assert_eq(ext, nil)
      helpers.assert_eq(type(err), "string")
      helpers.assert_eq(#workspace.list(), 0)
      helpers.assert_eq(#events, 0)
      helpers.assert_eq(helpers.read_file(meta_path), raw)
    end)
  end
)

suite.test("menus deferred rename callback stays pinned to opening workspace", function()
  with_repo("menus-deferred-rename-pin", function(repo, track)
    local menus = require("pide.menus")
    local repo2 = make_extra_repo("menus-deferred-rename-pin-2", track)

    local ws1 =
      assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
    local ws2 =
      assert(workspace.open_default(repo2, { silent = true, skip_git_cache_refresh = true }))
    assert(workspace.switch(ws1.id))

    local input_handle = assert(menus.workspace_rename())
    assert(workspace.switch(ws2.id))
    vim.api.nvim_buf_set_lines(input_handle.buf, 0, -1, false, { "RenamedWS1" })
    vim.api.nvim_set_current_win(input_handle.win)
    vim.api.nvim_feedkeys("\r", "x", false)

    helpers.assert_eq(ws1.name, "RenamedWS1")
    assert(ws2.name ~= "RenamedWS1")
  end)
end)

suite.test(
  "menus deferred archive confirmation callback stays pinned to opening workspace",
  function()
    with_repo("menus-deferred-archive-pin", function(repo, track)
      local menus = require("pide.menus")
      local repo2 = make_extra_repo("menus-deferred-archive-pin-2", track)

      local ws1 =
        assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
      local ws2 =
        assert(workspace.open_default(repo2, { silent = true, skip_git_cache_refresh = true }))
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

      helpers.assert_eq(ws1.archived, true)
      helpers.assert_eq(ws2.archived, false)
    end)
  end
)

suite.test("origin_of and same_origin normalize paths and reject relative specs", function()
  with_repo("ws-origin-norm", function(_, track)
    local run_dir = track(helpers.make_external_temp_dir("ws-origin-twin"))
    local repo_a, repo_b = helpers.make_twin_repos(run_dir, "repo")

    local ws_a =
      assert(workspace.open_default(repo_a, { silent = true, skip_git_cache_refresh = true }))
    local ws_b =
      assert(workspace.open_default(repo_b, { silent = true, skip_git_cache_refresh = true }))
    local origin_a = assert(workspace.origin_of(ws_a))
    local origin_b = assert(workspace.origin_of(ws_b.id))

    assert(util.path_eq(origin_a.root, util.normalize_path(repo_a)))
    assert(util.path_eq(origin_b.root, util.normalize_path(repo_b)))
    helpers.assert_eq(workspace.same_origin(ws_a, origin_a), true)
    helpers.assert_eq(
      workspace.same_origin(ws_a.id, { project_id = origin_a.project_id, root = repo_a .. "/" }),
      true
    )
    helpers.assert_eq(workspace.same_origin(origin_a, origin_b), false)
    helpers.assert_eq(workspace.origin_of({ project_id = "relative/.git", root = repo_a }), nil)
    helpers.assert_eq(workspace.origin_of({ project_id = origin_a.project_id }), nil)
  end)
end)

suite.test(
  "resolve_origin distinguishes twin repos across renames, reused ws.id, and archive state",
  function()
    with_repo("ws-origin-resolve", function(_, track)
      local run_dir = track(helpers.make_external_temp_dir("ws-origin-res"))
      local repo_a, repo_b = helpers.make_twin_repos(run_dir, "repo")

      local ws_a =
        assert(workspace.open_default(repo_a, { silent = true, skip_git_cache_refresh = true }))
      local ws_b =
        assert(workspace.open_default(repo_b, { silent = true, skip_git_cache_refresh = true }))
      local origin_a = assert(workspace.origin_of(ws_a))
      local origin_b = assert(workspace.origin_of(ws_b))

      assert(workspace.rename(ws_a.id, ws_b.name))
      helpers.assert_eq(workspace.resolve_origin(origin_a), ws_a)
      helpers.assert_eq(workspace.resolve_origin(origin_b), ws_b)
      helpers.assert_eq(
        workspace.resolve_origin({ project_id = origin_a.project_id, root = origin_b.root }),
        nil
      )

      local old_a_id = ws_a.id
      workspace.reset()
      local ws_b2 =
        assert(workspace.open_default(repo_b, { silent = true, skip_git_cache_refresh = true }))
      helpers.assert_eq(ws_b2.id, old_a_id)
      helpers.assert_eq(workspace.resolve_origin(origin_b), ws_b2)
      helpers.assert_eq(workspace.resolve_origin(origin_a), nil)

      assert(workspace.archive(ws_b2.id, { force = true }))
      helpers.assert_eq(workspace.resolve_origin(origin_b), nil)
      helpers.assert_eq(workspace.resolve_origin(origin_b, { allow_archived = true }), ws_b2)
    end)
  end
)

suite.test(
  "reopening workspace in a new process auto-restores threads, drafts, and comments with zero Pi",
  function()
    with_repo("ws-reopen-cold", function(repo, _, ctx)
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

      helpers.run_child_nvim(build_seed_process_script(p1_cmd, norm_repo))
      helpers.assert_eq(count_spawns(p1_trace), 1)

      helpers.run_child_nvim(build_reopen_process_script(reopen_cmd, norm_repo, false))
      helpers.assert_eq(#helpers.read_jsonl(reopen_trace), 0)
    end)
  end
)

suite.test(
  "mutations in a reopened process persist cleanly to a third process with zero Pi spawns",
  function()
    with_repo("ws-reopen-three", function(repo, _, ctx)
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

      helpers.run_child_nvim(build_seed_process_script(p1_cmd, norm_repo))
      helpers.run_child_nvim(build_reopen_process_script(reopen_cmd, norm_repo, true))
      helpers.assert_eq(#helpers.read_jsonl(reopen_trace), 0)

      helpers.run_child_nvim(build_third_process_script(reopen_cmd, norm_repo))
      helpers.assert_eq(#helpers.read_jsonl(reopen_trace), 0)
    end)
  end
)

suite.test(
  "workspace status isolates thread history counts across workspaces after setup",
  function()
    with_repo("ws-status-iso-a", function(repo_a, track, ctx)
      local pide = require("pide")
      local thread = require("pide.thread")
      local repo_b = make_extra_repo("ws-status-iso-b", track)

      pide.setup({ agent = { command = ctx.cmd } })
      local seed_b =
        assert(workspace.open_default(repo_b, { silent = true, skip_git_cache_refresh = true }))
      local _ = assert(thread.create({ ws_id = seed_b.id, title = "B-Idle" }))
      local b_unread = assert(thread.create({ ws_id = seed_b.id, title = "B-Unread" }))
      local _ = assert(thread.set_viewed(b_unread.id, false))
      local _ = assert(thread.send(b_unread.id, "mark unread in B"))
      helpers.wait_for(function()
        return b_unread.status == "unread"
      end, 3000)
      pide.reset_all()

      pide.setup({ agent = { command = ctx.cmd } })
      local ws_a =
        assert(workspace.open_default(repo_a, { silent = true, skip_git_cache_refresh = true }))
      local ws_b =
        assert(workspace.open_default(repo_b, { silent = true, skip_git_cache_refresh = true }))

      local st_a = assert(workspace.status(ws_a.id))
      local st_b = assert(workspace.status(ws_b.id))
      helpers.assert_eq(st_a.thread_status.state, "empty")
      helpers.assert_eq(st_a.thread_status.total, 0)
      helpers.assert_eq(st_b.thread_status.state, "loaded")
      helpers.assert_eq(st_b.thread_status.total, 2)
      helpers.assert_eq(#st_b.thread_status.unread, 1)

      local _ = assert(thread.create({ ws_id = ws_a.id, title = "A-First" }))
      local st_a2 = assert(workspace.status(ws_a.id))
      local st_b2 = assert(workspace.status(ws_b.id))
      helpers.assert_eq(st_a2.thread_status.state, "loaded")
      helpers.assert_eq(st_a2.thread_status.total, 1)
      helpers.assert_eq(st_b2.thread_status.total, 2)
      helpers.assert_eq(#st_b2.active_threads, 1)
    end)
  end
)

suite.test(
  "corrupt threads.json reports load_failed status and blocks archive behind confirm picker",
  function()
    with_repo("ws-status-corrupt", function(repo_corrupt, _, ctx)
      local menus = require("pide.menus")
      local pide = require("pide")
      mkdir_p(repo_corrupt .. "/.pide")
      vim.fn.writefile({ "{corrupt-threads-json" }, repo_corrupt .. "/.pide/threads.json")

      pide.setup({ agent = { command = ctx.cmd } })
      local ws_corrupt = assert(
        workspace.open_default(repo_corrupt, { silent = true, skip_git_cache_refresh = true })
      )
      helpers.assert_eq(ws_corrupt.restore_result.ok, false)
      helpers.assert_eq(type(ws_corrupt.restore_result.errors.thread), "string")

      local st_c = assert(workspace.status(ws_corrupt.id))
      helpers.assert_eq(st_c.thread_status.state, "load_failed")
      helpers.assert_eq(type(st_c.thread_status.error), "string")

      local prev_c = assert(workspace.preview_archive(ws_corrupt.id))
      helpers.assert_eq(prev_c.query_failed, true)
      local sum_c = workspace.format_active_tasks_summary(prev_c)
      assert(sum_c ~= "no active tasks")
      helpers.assert_contains(sum_c, "unavailable")

      local arch_c, arch_c_err = workspace.archive(ws_corrupt.id)
      helpers.assert_eq(arch_c, nil)
      helpers.assert_eq(type(arch_c_err), "string")

      local confirm_picker = assert(menus.workspace_archive({ ws_id = ws_corrupt.id }))
      helpers.assert_eq(type(confirm_picker.close), "function")
      confirm_picker.close()
    end)
  end
)

suite.test(
  "invalid persisted threads.json and unloaded provider report unavailable and block archive",
  function()
    with_repo("ws-status-unloaded", function(repo_unloaded, _, ctx)
      local pide = require("pide")
      local thread = require("pide.thread")

      pide.setup({ agent = { command = ctx.cmd } })
      local seed_u = assert(
        workspace.open_default(repo_unloaded, { silent = true, skip_git_cache_refresh = true })
      )
      assert(thread.create({ ws_id = seed_u.id, title = "PersistedThread" }))
      pide.reset_all()

      local ws_u = assert(
        workspace.open_default(repo_unloaded, { silent = true, skip_git_cache_refresh = true })
      )
      vim.fn.writefile(
        { vim.json.encode({ version = 2, threads = {} }) },
        repo_unloaded .. "/.pide/threads.json"
      )
      helpers.assert_eq(assert(workspace.status(ws_u.id)).thread_status.state, "load_failed")

      vim.fn.writefile(
        { vim.json.encode({ version = 1, threads = { { id = "" } } }) },
        repo_unloaded .. "/.pide/threads.json"
      )
      helpers.assert_eq(assert(workspace.status(ws_u.id)).thread_status.state, "load_failed")

      workspace.set_thread_status_provider(thread.workspace_status)
      local st_u = assert(workspace.status(ws_u.id))
      helpers.assert_eq(st_u.thread_status.state, "unloaded")

      local prev_u = assert(workspace.preview_archive(ws_u.id))
      helpers.assert_eq(prev_u.query_failed, true)
      local sum_u = workspace.format_active_tasks_summary(prev_u)
      helpers.assert_contains(sum_u, "unavailable")

      local arch_u, arch_u_err = workspace.archive(ws_u.id)
      helpers.assert_eq(arch_u, nil)
      helpers.assert_eq(type(arch_u_err), "string")
    end)
  end
)

suite.test(
  "repeated open_default and restore_workspace load each domain once without duplicates",
  function()
    with_repo("ws-single-load", function(repo, _, ctx)
      local pide = require("pide")
      local thread = require("pide.thread")
      local comments = require("pide.comments")
      local review = require("pide.review")
      local background = require("pide.background")
      local subagents = require("pide.subagents")

      pide.setup({ agent = { command = ctx.cmd } })
      local ws =
        assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
      local th = assert(thread.create({ ws_id = ws.id, title = "Idempotent" }))
      local _ = assert(thread.send(th.id, "HOLD:seed-single-load"))
      local _ = assert(thread.send(th.id, "hist-steer-once", { steer = true }))
      local _ = assert(thread.send(th.id, "hist-follow-once"))
      local _ = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        side = "modified",
        start_line = 1,
        end_line = 1,
        text = "comment-once",
      }))
      local _ = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        requirement = { kind = "issue", ref = "#42" },
      }))
      pide.reset_all()

      local reopen_trace = util.normalize_path(ctx.run_dir .. "/single-load-trace.jsonl")
      local reopen_cmd = { helpers.PYTHON, "-u", helpers.MOCK_PI, "--trace-log", reopen_trace }
      pide.setup({ agent = { command = reopen_cmd } })

      local ws1 =
        assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
      local extra_reads = 0
      local orig_read_json = ws1.store.read_json
      ctx.on_cleanup("restore store.read_json", function()
        ws1.store.read_json = nil
      end)
      ws1.store.read_json = function(self, ...)
        extra_reads = extra_reads + 1
        return orig_read_json(self, ...)
      end

      local ws2 =
        assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
      helpers.assert_eq(ws2.id, ws1.id)
      helpers.assert_eq(pide.restore_workspace(ws1).ok, true)
      local _ = assert(thread.restore_workspace(ws1))
      local _ = assert(comments.restore_workspace(ws1))
      local _ = assert(review.restore_workspace(ws1))
      local _ = assert(background.restore_workspace(ws1))
      local _ = assert(subagents.restore_workspace(ws1))

      ws1.store.read_json = nil
      helpers.assert_eq(extra_reads, 0)
      local restored_threads = thread.list(ws1.id)
      helpers.assert_eq(#restored_threads, 1)
      helpers.assert_eq(#thread.historical_queue(restored_threads[1].id), 2)
      helpers.assert_eq(#comments.list(ws1.id), 1)
      helpers.assert_eq(#review.list_review_runs(ws1.id), 1)
      helpers.assert_eq(#helpers.read_jsonl(reopen_trace), 0)
    end)
  end
)

suite.test(
  "explicit restore_workspace without setup loads offline and allows new thread send",
  function()
    with_repo("ws-no-setup-restore", function(repo, _, ctx)
      local config = require("pide.config")
      local pide = require("pide")
      local thread = require("pide.thread")

      pide.setup({ agent = { command = ctx.cmd } })
      local ws =
        assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
      local th = assert(thread.create({ ws_id = ws.id, title = "PriorThread" }))
      assert(thread.send(th.id, "prior turn"))
      helpers.wait_for(function()
        return th.status == "idle"
      end, 3000)
      pide.reset_all()

      local reopen_trace = util.normalize_path(ctx.run_dir .. "/no-setup-trace.jsonl")
      local reopen_cmd = { helpers.PYTHON, "-u", helpers.MOCK_PI, "--trace-log", reopen_trace }
      config.apply({ agent = { command = reopen_cmd } })

      local ws2 =
        assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
      helpers.assert_eq(thread.index_state(ws2.id), "unloaded")

      local restored = assert(thread.restore_workspace(ws2))
      helpers.assert_eq(#restored, 1)
      helpers.assert_eq(#restored[1].messages, 2)
      helpers.assert_eq(#helpers.read_jsonl(reopen_trace), 0)

      local t_new = assert(thread.create({ ws_id = ws2.id, title = "FreshThread" }))
      assert(thread.send(t_new.id, "fresh offline-restored send"))
      helpers.wait_for(function()
        return t_new.status == "idle"
      end, 3000)
      helpers.assert_eq(#t_new.messages, 2)
      helpers.assert_eq(t_new.messages[2].text, "echo:fresh offline-restored send")
      helpers.assert_eq(count_spawns(reopen_trace), 1)
    end)
  end
)

suite.test(
  "workspace.list_git_changes parses renames with spaces, untracked files, and modifications",
  function()
    helpers.with_workspace({
      prefix = "ws-git-changes",
      skip_git_cache_refresh = true,
      files = {
        ["app.lua"] = { "return 1" },
        ["dir one/old name.lua"] = { "return 'old'" },
      },
    }, function(ctx)
      local ws = ctx.ws
      assert(util.run_git(ws.root, { "mv", "dir one/old name.lua", "dir one/new name.lua" }))
      mkdir_p(ws.root .. "/notes")
      vim.fn.writefile({ "scratch" }, ws.root .. "/notes/my note.md")
      vim.fn.writefile({ "return 2" }, ws.root .. "/app.lua")

      local changes, err = workspace.list_git_changes(ws.id)
      helpers.assert_eq(err, nil)
      local by_path = {}
      for _, entry in ipairs(changes) do
        by_path[entry.path] = entry
      end

      local renamed = by_path["dir one/new name.lua"]
      helpers.assert_eq(renamed.orig_path, "dir one/old name.lua")
      helpers.assert_eq(renamed.staged, true)
      helpers.assert_eq(renamed.untracked, false)

      local untracked = by_path["notes/my note.md"]
      helpers.assert_eq(untracked.untracked, true)

      local modified = by_path["app.lua"]
      helpers.assert_eq(modified.unstaged, true)
      helpers.assert_eq(modified.untracked, false)
    end)
  end
)

suite.test("workspace.open_default handles unborn-HEAD empty repo without error", function()
  helpers.with_workspace({
    prefix = "ws-unborn-head",
    external_temp = true,
    setup = false,
    create_repo = false,
  }, function(ctx)
    local empty_repo = ctx.run_dir .. "/empty"
    mkdir_p(empty_repo)
    helpers.git(empty_repo, "init", "-b", "main", "--template=" .. tests_dir .. "/git_template")

    local ws, open_err =
      workspace.open_default(empty_repo, { silent = true, skip_git_cache_refresh = true })
    helpers.assert_eq(open_err, nil)
    helpers.assert_eq(ws.kind, "default")
    helpers.assert_eq(ws.branch, "HEAD")
    helpers.assert_eq(ws.base_ref, nil)
    assert(ws.project_id ~= nil)

    local exclude_path = ws.project_id .. "/info/exclude"
    helpers.assert_contains(helpers.read_file(exclude_path), ".pide/")
  end)
end)

suite.test("workspace.open_default minimizes git spawns and refreshes git status cache", function()
  with_repo("ws-open-spawns", function(repo, _, ctx)
    local tracker = helpers.track_git_spawns(ctx)
    local ws = assert(workspace.open_default(repo, { silent = true }))
    tracker.stop()

    local had_status = false
    for _, line in ipairs(tracker.lines) do
      if line:find("status --porcelain=v2", 1, true) then
        had_status = true
      end
    end

    helpers.assert_eq(ws.branch, "main")
    helpers.assert_eq(tracker.count(), 2)
    helpers.assert_eq(had_status, true)
  end, { real_git_cache = true })
end)

suite.test("workspace.open_default with skip_git_cache_refresh avoids status spawn", function()
  with_repo("ws-open-spawns-quiet", function(repo, _, ctx)
    local tracker = helpers.track_git_spawns(ctx)
    local ws =
      assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
    tracker.stop()

    helpers.assert_eq(ws.branch, "main")
    helpers.assert_eq(tracker.count(), 1)
    helpers.assert_eq(assert(workspace.get_cached_status(ws.id)).status, "unknown")
  end, { real_git_cache = true })
end)

suite.run()
