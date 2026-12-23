local ui = require("pide.ui")
local workspace = require("pide.workspace")

local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local suite = helpers.new_suite("workspace_git_cache")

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

local function install_mock_runner(ctx)
  local pending = {}
  local cancel_count = 0
  local function runner(cwd, args, on_done)
    table.insert(pending, { cwd = cwd, args = args, resolve = on_done })
    return function()
      cancel_count = cancel_count + 1
    end
  end
  if ctx and ctx.on_cleanup then
    ctx.on_cleanup("clear git status runner", function()
      workspace.set_git_status_runner(nil)
    end)
  end
  workspace.set_git_status_runner(runner)
  return {
    pending = pending,
    runner = runner,
    cancels = function()
      return cancel_count
    end,
    clear_pending = function()
      for i = #pending, 1, -1 do
        pending[i] = nil
      end
    end,
  }
end

local function with_spawn_counter(fn)
  local orig_system = vim.system
  local orig_uv_spawn = vim.uv.spawn
  local count = 0
  local ok, err = pcall(function()
    vim.system = function(...)
      count = count + 1
      return orig_system(...)
    end
    vim.uv.spawn = function(...)
      count = count + 1
      return orig_uv_spawn(...)
    end
    fn(function()
      return count
    end)
  end)
  helpers.finalize(ok, err, {
    {
      label = "restore vim.system",
      fn = function()
        vim.system = orig_system
      end,
    },
    {
      label = "restore vim.uv.spawn",
      fn = function()
        vim.uv.spawn = orig_uv_spawn
      end,
    },
  })
end

suite.test("ui.format_workspace_status formats unknown, stale, and clean states", function()
  local ws = { id = "ws-managed-1", name = "API Work", kind = "managed", branch = "feat/api" }

  local cold_seg = ui.format_workspace_status(ws, {
    branch = "feat/api",
    base_ref = "main",
    status = "unknown",
  })
  helpers.assert_contains(cold_seg, "?")

  local stale_seg = ui.format_workspace_status(ws, {
    branch = "feat/api",
    base_ref = "main",
    ahead = 1,
    behind = 0,
    dirty = true,
    stale = true,
    status = "stale",
  })
  helpers.assert_contains(stale_seg, "↑1")
  helpers.assert_contains(stale_seg, "*")
  helpers.assert_contains(stale_seg, "[stale]")

  local clean_seg = ui.format_workspace_status(ws, {
    branch = "feat/api",
    base_ref = "main",
    ahead = 0,
    behind = 0,
    dirty = false,
    status = "ready",
  })
  assert(not clean_seg:find("↑", 1, true))
  assert(not clean_seg:find("↓", 1, true))
  assert(not clean_seg:find("*", 1, true))
  assert(not clean_seg:find("?", 1, true))
  assert(not clean_seg:find("[stale]", 1, true))
end)

suite.test("tabline renders live cached ahead/behind and dirty workspace indicators", function()
  with_repo("ws-tabline-status", function(repo, track)
    local wt_base = track(helpers.make_external_temp_dir("ws-tab-wt"))
    assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
    local managed = assert(workspace.create_managed({
      source_root = repo,
      name = "API Work",
      branch = "feat/api",
      base_ref = "main",
      worktree_base = wt_base,
      silent = true,
      skip_git_cache_refresh = true,
    }))
    assert(workspace.switch(managed.id))

    vim.fn.writefile({ "one" }, managed.root .. "/one.txt")
    helpers.git(managed.root, "add", "one.txt")
    helpers.git(managed.root, "commit", "-m", "one")
    vim.fn.writefile({ "base" }, repo .. "/base.txt")
    helpers.git(repo, "add", "base.txt")
    helpers.git(repo, "commit", "-m", "base")
    vim.fn.writefile({ "dirty" }, managed.root .. "/dirty.txt")

    assert(workspace.refresh_status_async(managed.id, { force = true }))
    helpers.wait_for(function()
      local st = workspace.get_cached_status(managed.id)
      return st ~= nil
        and st.status == "ready"
        and st.ahead == 1
        and st.behind == 1
        and st.dirty == true
    end, 3000)

    local line = ui._render_tabline()
    helpers.assert_contains(line, "API Work")
    helpers.assert_contains(line, "feat/api")
    helpers.assert_contains(line, "(main)")
    helpers.assert_contains(line, "↑1/↓1")
    helpers.assert_contains(line, "*")
    assert(not line:find("?", 1, true))
    assert(not line:find("[stale]", 1, true))
  end)
end)

suite.test("archiving the sole workspace hides it from tabline rendering", function()
  with_repo("ws-tabline-sole-archive", function(repo)
    local ws = assert(workspace.open_default(repo, {
      name = "Solo Space",
      silent = true,
      skip_git_cache_refresh = true,
    }))
    ui.enable()
    local file = repo .. "/solo.txt"
    vim.fn.writefile({ "hello" }, file)
    vim.cmd("edit " .. vim.fn.fnameescape(file))

    local before = ui._render_tabline()
    helpers.assert_contains(before, "Solo Space")
    helpers.assert_contains(before, "solo.txt")

    assert(workspace.archive(ws.id))
    helpers.assert_eq(workspace.current(), nil)
    helpers.assert_eq(ui.active_ws_id(), nil)

    local after = ui._render_tabline()
    assert(not after:find("Solo Space", 1, true))
    assert(not after:find("solo.txt", 1, true))
    helpers.assert_contains(after, "pide")
  end)
end)

suite.test("tabline renders 10x cold and 10x warm without spawning any processes", function()
  with_repo("ws-tabline-zero-spawn", function(repo, _, ctx)
    local mock = install_mock_runner(ctx)
    local ws = assert(workspace.open_default(repo, { silent = true }))
    helpers.assert_eq(#mock.pending, 1)
    helpers.assert_eq(assert(workspace.get_cached_status(ws.id)).status, "unknown")

    with_spawn_counter(function(get_count)
      for _ = 1, 10 do
        helpers.assert_contains(ui._render_tabline(), "?")
      end
      helpers.assert_eq(get_count(), 0)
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
        assert(not line:find("?", 1, true))
        assert(not line:find("[stale]", 1, true))
      end
      helpers.assert_eq(get_count(), 0)
    end)
  end)
end)

suite.test("async git cache handles slow out-of-order callbacks and no-upstream repos", function()
  with_repo("ws-git-cache-ooo", function(repo, _, ctx)
    local mock = install_mock_runner(ctx)
    local ws = assert(workspace.open_default(repo, { silent = true }))
    ws.base_name = nil
    ws.base_ref = nil
    helpers.assert_eq(#mock.pending, 1)
    local slow_req = mock.pending[1]

    assert(workspace.refresh_status_async(ws.id, { force = true }))
    helpers.assert_eq(#mock.pending, 2)
    mock.pending[2].resolve({
      ok = true,
      code = 0,
      stdout = "# branch.oid 1111111\n# branch.head main\n",
      stderr = "",
    })

    local ready = assert(workspace.get_cached_status(ws.id))
    helpers.assert_eq(ready.status, "ready")
    helpers.assert_eq(ready.stale, false)
    helpers.assert_eq(ready.branch, "main")
    helpers.assert_eq(ready.base_ref, nil)
    helpers.assert_eq(ready.dirty, false)
    helpers.assert_eq(type(ready.sampled_at), "number")

    slow_req.resolve({
      ok = true,
      code = 0,
      stdout = "# branch.oid 0000000\n# branch.head main\n? stale.txt\n",
      stderr = "",
    })
    local after_late = assert(workspace.get_cached_status(ws.id))
    helpers.assert_eq(after_late.dirty, false)
    helpers.assert_eq(after_late.untracked, 0)
  end)
end)

suite.test("async git cache coalesces burst triggers into one trailing refresh", function()
  with_repo("ws-git-cache-coalesce", function(repo, _, ctx)
    local mock = install_mock_runner(ctx)
    local ws = assert(workspace.open_default(repo, { silent = true }))
    ws.base_name = nil
    ws.base_ref = nil
    mock.clear_pending()

    assert(workspace.refresh_status_async(ws.id, { force = true }))
    for _ = 1, 5 do
      assert(workspace.refresh_status_async(ws.id))
    end
    helpers.assert_eq(#mock.pending, 1)

    mock.pending[1].resolve({
      ok = true,
      code = 0,
      stdout = "# branch.oid 1111111\n# branch.head main\n",
      stderr = "",
    })
    helpers.assert_eq(#mock.pending, 2)

    mock.pending[2].resolve({
      ok = true,
      code = 0,
      stdout = table.concat({
        "# branch.oid 2222222",
        "# branch.head main",
        "1 .M N... 100644 100644 100644 a b file.lua",
      }, "\n") .. "\n",
      stderr = "",
    })
    helpers.assert_eq(#mock.pending, 2)

    local st = assert(workspace.get_cached_status(ws.id))
    helpers.assert_eq(st.status, "ready")
    helpers.assert_eq(st.dirty, true)
    helpers.assert_eq(st.unstaged, 1)
  end)
end)

suite.test("async git cache rejects stale callback after branch switch", function()
  with_repo("ws-git-cache-branch", function(repo, _, ctx)
    local mock = install_mock_runner(ctx)
    local ws = assert(workspace.open_default(repo, { silent = true }))
    ws.base_name = nil
    ws.base_ref = nil
    helpers.assert_eq(ws.branch, "main")
    helpers.assert_eq(#mock.pending, 1)

    ws.branch = "feat/switched"
    mock.pending[1].resolve({
      ok = true,
      code = 0,
      stdout = "# branch.oid 1111111\n# branch.head main\n? old-branch.txt\n",
      stderr = "",
    })

    local ignored = assert(workspace.get_cached_status(ws.id))
    helpers.assert_eq(ws.branch, "feat/switched")
    helpers.assert_eq(ignored.status, "unknown")
    helpers.assert_eq(ignored.dirty, false)

    assert(workspace.refresh_status_async(ws.id))
    helpers.assert_eq(#mock.pending, 2)
    mock.pending[2].resolve({
      ok = true,
      code = 0,
      stdout = "# branch.oid 2222222\n# branch.head feat/switched\n",
      stderr = "",
    })

    local fresh = assert(workspace.get_cached_status(ws.id))
    helpers.assert_eq(fresh.status, "ready")
    helpers.assert_eq(fresh.branch, "feat/switched")
    helpers.assert_eq(fresh.dirty, false)
  end)
end)

suite.test(
  "async git cache suppresses duplicate workspace_status_changed events on unchanged status",
  function()
    with_repo("ws-git-cache-dedup", function(repo, _, ctx)
      local mock = install_mock_runner(ctx)
      local status_events = 0
      workspace.on_event(function(ev)
        if ev and ev.type == "workspace_status_changed" then
          status_events = status_events + 1
        end
      end)

      local ws = assert(workspace.open_default(repo, { silent = true }))
      ws.base_name = nil
      ws.base_ref = nil
      local payload = table.concat({
        "# branch.oid 1111111",
        "# branch.head feat/dedup",
        "# branch.upstream origin/feat/dedup",
        "# branch.ab +2 -1",
        "? new.txt",
      }, "\n") .. "\n"

      mock.pending[1].resolve({ ok = true, code = 0, stdout = payload, stderr = "" })
      local ready = assert(workspace.get_cached_status(ws.id))
      helpers.assert_eq(ready.status, "ready")
      helpers.assert_eq(ready.ahead, 2)
      helpers.assert_eq(ready.behind, 1)
      helpers.assert_eq(ready.untracked, 1)
      helpers.assert_eq(status_events, 1)

      assert(workspace.refresh_status_async(ws.id))
      mock.pending[2].resolve({ ok = true, code = 0, stdout = payload, stderr = "" })
      helpers.assert_eq(status_events, 1)
    end)
  end
)

suite.test(
  "async git cache retains previous values, marks stale on error, and renders [stale]",
  function()
    with_repo("ws-git-cache-error", function(repo, _, ctx)
      local mock = install_mock_runner(ctx)
      local status_events = 0
      workspace.on_event(function(ev)
        if ev and ev.type == "workspace_status_changed" then
          status_events = status_events + 1
        end
      end)

      local ws = assert(workspace.open_default(repo, { silent = true }))
      ws.base_name = nil
      ws.base_ref = nil
      mock.pending[1].resolve({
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
      local sampled_at = assert(workspace.get_cached_status(ws.id)).sampled_at

      local _ = assert(workspace.refresh_status_async(ws.id))
      mock.pending[2].resolve({
        ok = false,
        code = 128,
        stdout = "",
        stderr = "fatal: Unable to create index.lock",
      })

      local stale = assert(workspace.get_cached_status(ws.id))
      helpers.assert_eq(stale.status, "stale")
      helpers.assert_eq(stale.stale, true)
      helpers.assert_contains(stale.error, "index.lock")
      helpers.assert_eq(stale.branch, "feat/err")
      helpers.assert_eq(stale.base_ref, "origin/feat/err")
      helpers.assert_eq({ stale.ahead, stale.behind }, { 2, 1 })
      helpers.assert_eq(stale.sampled_at, sampled_at)
      helpers.assert_eq(status_events, 2)

      local line = ui._render_tabline()
      helpers.assert_contains(line, "↑2/↓1")
      helpers.assert_contains(line, "*")
      helpers.assert_contains(line, "[stale]")
    end)
  end
)

suite.test(
  "async git cache cancels in-flight refresh on archive and ignores late callback",
  function()
    with_repo("ws-git-cache-archive", function(repo, _, ctx)
      local mock = install_mock_runner(ctx)
      local ws = assert(workspace.open_default(repo, { silent = true }))
      local status_events = 0
      workspace.on_event(function(ev)
        if ev and ev.type == "workspace_status_changed" then
          status_events = status_events + 1
        end
      end)

      helpers.assert_eq(#mock.pending, 1)
      assert(workspace.archive(ws.id, { force = true }))
      helpers.assert_eq(mock.cancels(), 1)

      mock.pending[1].resolve({
        ok = true,
        code = 0,
        stdout = "# branch.oid 1111111\n# branch.head main\n? late.txt\n",
        stderr = "",
      })
      helpers.assert_eq(status_events, 0)
      local after_arch = assert(workspace.get_cached_status(ws.id))
      helpers.assert_eq(after_arch.status, "unknown")
      helpers.assert_eq(after_arch.dirty, false)
    end)
  end
)

suite.test(
  "async git cache cancels in-flight refresh on reset and store:close and ignores stale session",
  function()
    with_repo("ws-git-cache-reset", function(repo, _, ctx)
      local mock = install_mock_runner(ctx)
      local ws = assert(workspace.open_default(repo, { silent = true }))
      local old_id = ws.id
      helpers.assert_eq(#mock.pending, 1)

      workspace.reset()
      helpers.assert_eq(mock.cancels(), 1)

      workspace.set_git_status_runner(mock.runner)
      local reopened = assert(workspace.open_default(repo, { silent = true }))
      helpers.assert_eq(reopened.id, old_id)

      mock.pending[1].resolve({
        ok = true,
        code = 0,
        stdout = "# branch.oid 1111111\n# branch.head main\n? from-old-session.txt\n",
        stderr = "",
      })
      local fresh = assert(workspace.get_cached_status(reopened.id))
      helpers.assert_eq(fresh.status, "unknown")
      helpers.assert_eq(fresh.dirty, false)

      helpers.assert_eq(#mock.pending, 2)
      reopened.store:close()
      helpers.assert_eq(mock.cancels(), 2)
    end)
  end
)

suite.test(
  "async git cache blocks late pre-archive callback after archive and restore_archived",
  function()
    with_repo("ws-git-cache-restore-gen", function(repo, _, ctx)
      local mock = install_mock_runner(ctx)
      local ws = assert(workspace.open_default(repo, { silent = true }))
      ws.base_name = nil
      ws.base_ref = nil
      local pre_archive_req = mock.pending[1]

      local status_events = 0
      workspace.on_event(function(ev)
        if ev and ev.type == "workspace_status_changed" then
          status_events = status_events + 1
        end
      end)

      assert(workspace.archive(ws.id, { force = true }))
      assert(workspace.restore_archived(ws.id))
      helpers.assert_eq(#mock.pending, 2)

      mock.pending[2].resolve({
        ok = true,
        code = 0,
        stdout = "# branch.oid 2222222\n# branch.head main\n",
        stderr = "",
      })
      local restored_snap = assert(workspace.get_cached_status(ws.id))
      helpers.assert_eq(restored_snap.status, "ready")
      helpers.assert_eq(restored_snap.dirty, false)
      helpers.assert_eq(status_events, 1)

      pre_archive_req.resolve({
        ok = true,
        code = 0,
        stdout = "# branch.oid 1111111\n# branch.head main\n? pre-archive-stale.txt\n",
        stderr = "",
      })
      local after_late = assert(workspace.get_cached_status(ws.id))
      helpers.assert_eq(after_late.status, "ready")
      helpers.assert_eq(after_late.dirty, false)
      helpers.assert_eq(after_late.untracked, 0)
      helpers.assert_eq(status_events, 1)
    end)
  end
)

suite.test(
  "workspace triggers async refresh on BufWritePost, FocusGained, and external refresh",
  function()
    with_repo("ws-git-cache-triggers", function(repo, _, ctx)
      local mock = install_mock_runner(ctx)
      local ws = assert(workspace.open_default(repo, { silent = true }))
      ws.base_name = nil
      ws.base_ref = nil
      mock.clear_pending()

      local clean_out = "# branch.oid 1111111\n# branch.head main\n"
      local dirty_out = "# branch.oid 1111111\n# branch.head main\n? trigger.txt\n"

      assert(workspace.refresh_status_async(ws.id, { force = true }))
      helpers.assert_eq(#mock.pending, 1)
      mock.pending[1].resolve({ ok = true, code = 0, stdout = clean_out, stderr = "" })

      local file = repo .. "/trigger.txt"
      vim.cmd("edit " .. vim.fn.fnameescape(file))
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { "written" })
      vim.cmd("silent write")
      helpers.assert_eq(#mock.pending, 2)
      mock.pending[2].resolve({ ok = true, code = 0, stdout = dirty_out, stderr = "" })

      vim.api.nvim_exec_autocmds("FocusGained", {})
      helpers.assert_eq(#mock.pending, 3)
      mock.pending[3].resolve({ ok = true, code = 0, stdout = dirty_out, stderr = "" })

      workspace.refresh_external_changes(ws.root, { silent = true })
      helpers.assert_eq(#mock.pending, 4)
      mock.pending[4].resolve({ ok = true, code = 0, stdout = dirty_out, stderr = "" })
    end)
  end
)

suite.run()
