local workspace = require("pide.workspace")

local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local uv = vim.uv
local suite = helpers.new_suite("workspace_settled")

local function silence_git_cache(ctx)
  ctx.on_cleanup("clear git status runner", function()
    workspace.set_git_status_runner(nil)
  end)
  workspace.set_git_status_runner(function() end)
end

local function create_test_managed(ctx, opts)
  opts = opts or {}
  silence_git_cache(ctx)
  local wt_base = ctx.track_path(helpers.make_external_temp_dir("ws-settled-wt"))
  return assert(workspace.create_managed({
    source_root = ctx.repo,
    branch = opts.branch or "feat/settled",
    name = opts.name or "Settled Target",
    worktree_base = wt_base,
    silent = true,
    skip_git_cache_refresh = true,
  }))
end

local function make_verified_pr_state(ws, overrides)
  local head_sha = ws.base_ref or helpers.git(ws.root, "rev-parse", "HEAD")
  local branch = ws.branch or helpers.git(ws.root, "rev-parse", "--abbrev-ref", "HEAD")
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

local function has_menu_item(items, id)
  for _, it in ipairs(items) do
    if it.id == id then
      return true
    end
  end
  return false
end

suite.test("settled: default and external workspaces forbid manual park and auto-settle", function()
  helpers.with_workspace({
    prefix = "ws-settled-kinds",
    external_temp = true,
    skip_git_cache_refresh = true,
  }, function(ctx)
    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")

    local ext_path = ctx.track_path(helpers.make_external_temp_dir("ws-settled-ext")) .. "/wt"
    helpers.git(ctx.repo, "worktree", "add", "-b", "feat/ext-kind", ext_path, "HEAD")
    local ext_ws = assert(workspace.attach_external(ext_path, {
      name = "ExtKind",
      switch = false,
      skip_git_cache_refresh = true,
    }))

    local events = {}
    workspace.on_event(function(ev)
      if ev.type == "workspace_settled" or ev.type == "workspace_reactivated" then
        table.insert(events, ev)
      end
    end)

    local d_park, d_err = workspace.park(ctx.ws.id)
    helpers.assert_eq(d_park, nil)
    helpers.assert_contains(d_err, "default")
    helpers.assert_eq(ctx.ws.settled, false)

    local e_park, e_err = workspace.park(ext_ws.id)
    helpers.assert_eq(e_park, nil)
    helpers.assert_contains(e_err, "external")
    helpers.assert_eq(ext_ws.settled, false)

    local d_eval = workspace.evaluate_settled(ctx.ws.id, {
      pr_state = make_verified_pr_state(ctx.ws),
    })
    helpers.assert_eq(d_eval.settled, false)
    helpers.assert_eq(d_eval.reason, "unsupported_kind")

    local e_eval = workspace.evaluate_settled(ext_ws.id, {
      pr_state = make_verified_pr_state(ext_ws),
    })
    helpers.assert_eq(e_eval.settled, false)
    helpers.assert_eq(e_eval.reason, "unsupported_kind")
    helpers.assert_eq(#events, 0)
  end)
end)

suite.test(
  "settled: PideWorkspacePark parks managed workspace idempotently without closing tab or store",
  function()
    helpers.with_workspace({
      prefix = "ws-settled-park",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      local managed =
        create_test_managed(ctx, { branch = "feat/manual-park", name = "Park Target" })
      local _ = assert(workspace.switch(managed.id))
      local managed_tab = managed.tabpage

      local events = {}
      workspace.on_event(function(ev)
        if ev.type == "workspace_settled" or ev.type == "workspace_reactivated" then
          table.insert(events, ev)
        end
      end)

      vim.cmd("PideWorkspacePark")
      helpers.assert_eq(managed.settled, true)
      helpers.assert_eq(managed.settled_reason, "manual")
      helpers.assert_eq(type(managed.settled_at), "number")
      helpers.assert_eq(managed.archived, false)
      helpers.assert_eq(vim.fn.isdirectory(managed.root), 1)
      helpers.assert_eq(managed.store.closed, false)
      helpers.assert_eq(managed.tabpage, managed_tab)
      helpers.assert_eq(#events, 1)
      helpers.assert_eq(events[1].type, "workspace_settled")
      helpers.assert_eq(events[1].reason, "manual")

      helpers.assert_eq(workspace.park(managed.id), managed)
      helpers.assert_eq(#events, 1)
    end)
  end
)

suite.test(
  "settled: reactivate clears settled state idempotently while preserving threads and comments",
  function()
    helpers.with_workspace({
      prefix = "ws-settled-reactivate",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      local comments = require("pide.comments")
      local thread = require("pide.thread")
      local managed = create_test_managed(ctx, { branch = "feat/reactivate", name = "Reactivate" })

      local th = assert(thread.create({ ws_id = managed.id, title = "Keep History" }))
      local c = assert(comments.create_comment({
        ws_id = managed.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "keep this comment",
      }))
      local _ = assert(workspace.park(managed.id))

      local events = {}
      workspace.on_event(function(ev)
        if ev.type == "workspace_reactivated" then
          table.insert(events, ev)
        end
      end)

      helpers.assert_eq(workspace.reactivate(managed.id), managed)
      helpers.assert_eq(managed.settled, false)
      helpers.assert_eq(managed.settled_reason, nil)
      helpers.assert_eq(managed.settled_at, nil)
      helpers.assert_eq(#events, 1)

      helpers.assert_eq(workspace.reactivate(managed.id), managed)
      helpers.assert_eq(workspace.touch_activity(managed.id, "manual"), false)
      helpers.assert_eq(#events, 1)

      assert(thread.get(th.id) ~= nil)
      assert(comments.get(c.id) ~= nil)
      local disk_meta = assert(managed.store:read_json("artifacts/workspace.json"))
      helpers.assert_eq(disk_meta.settled, false)
      helpers.assert_eq(disk_meta.settled_reason, nil)
    end)
  end
)

suite.test(
  "settled: tabline shows [settled] badge and count while menus toggle park and reactivate",
  function()
    helpers.with_workspace({
      prefix = "ws-settled-ui-badge",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      local menus = require("pide.menus")
      local ui = require("pide.ui")

      local managed = create_test_managed(ctx, { branch = "feat/ui-badge", name = "UI Badge" })
      assert(workspace.switch(managed.id))
      ui.enable()

      local items_before = menus.list_items({ ws_id = managed.id })
      helpers.assert_eq(has_menu_item(items_before, "workspace_park"), true)
      helpers.assert_eq(has_menu_item(items_before, "workspace_reactivate"), false)

      assert(workspace.park(managed.id))
      helpers.assert_contains(ui._render_tabline(), "[settled]")

      assert(workspace.switch(ctx.ws.id))
      helpers.assert_contains(ui._render_tabline(), "1 settled")
      local items_after = menus.list_items({ ws_id = ctx.ws.id })
      helpers.assert_eq(has_menu_item(items_after, "workspace_reactivate"), true)
    end)
  end
)

suite.test(
  "settled: menus.workspace_reactivate picker reactivates without stealing workspace focus",
  function()
    helpers.with_workspace({
      prefix = "ws-settled-ui-picker",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      local menus = require("pide.menus")
      local managed = create_test_managed(ctx, { branch = "feat/ui-picker", name = "UI Picker" })
      assert(workspace.park(managed.id))
      assert(workspace.switch(ctx.ws.id))

      local tab_before = vim.api.nvim_get_current_tabpage()
      local win_before = vim.api.nvim_get_current_win()

      local picker = assert(menus.workspace_reactivate())
      assert(vim.api.nvim_win_is_valid(picker.win))
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "xt", false)

      helpers.assert_eq(managed.settled, false)
      helpers.assert_eq(managed.settled_reason, nil)
      helpers.assert_eq(managed.settled_at, nil)
      helpers.assert_eq(vim.api.nvim_get_current_tabpage(), tab_before)
      helpers.assert_eq(vim.api.nvim_get_current_win(), win_before)
      helpers.assert_eq(workspace.current().id, ctx.ws.id)
    end)
  end
)

suite.test("settled: legacy workspace.json defaults to unsettled without rewriting disk", function()
  helpers.with_workspace({
    prefix = "ws-settled-legacy",
    external_temp = true,
    skip_git_cache_refresh = true,
  }, function(ctx)
    local pide = require("pide")
    local managed = create_test_managed(ctx, { branch = "feat/legacy-meta", name = "Legacy" })
    local managed_root = managed.root
    local meta_path = managed_root .. "/.pide/artifacts/workspace.json"

    vim.fn.writefile({
      vim.json.encode({
        kind = "managed",
        name = "Legacy",
        branch = "feat/legacy-meta",
        archived = false,
        custom_tag = "preserve-me",
      }),
    }, meta_path)
    local raw_before = table.concat(vim.fn.readfile(meta_path), "\n")

    pide.reset_all()
    pide.setup()
    local reopened =
      assert(workspace.open_managed(managed_root, { silent = true, skip_git_cache_refresh = true }))
    helpers.assert_eq(reopened.settled, false)
    helpers.assert_eq(reopened.settled_at, nil)
    helpers.assert_eq(reopened.settled_reason, nil)
    helpers.assert_eq(table.concat(vim.fn.readfile(meta_path), "\n"), raw_before)
  end)
end)

suite.test(
  "settled: parked state preserves custom metadata fields and restores across reopen",
  function()
    helpers.with_workspace({
      prefix = "ws-settled-restore",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      local pide = require("pide")
      local managed = create_test_managed(ctx, { branch = "feat/restore-meta", name = "Restore" })
      local managed_root = managed.root
      local meta_path = managed_root .. "/.pide/artifacts/workspace.json"

      vim.fn.writefile({
        vim.json.encode({
          kind = "managed",
          name = "Restore",
          branch = "feat/restore-meta",
          archived = false,
          custom_tag = "preserve-me",
        }),
      }, meta_path)

      assert(workspace.park(managed.id))
      local after_park = assert(managed.store:read_json("artifacts/workspace.json"))
      helpers.assert_eq(after_park.settled, true)
      helpers.assert_eq(after_park.settled_reason, "manual")
      helpers.assert_eq(after_park.custom_tag, "preserve-me")

      pide.reset_all()
      pide.setup()
      local restored = assert(
        workspace.open_managed(managed_root, { silent = true, skip_git_cache_refresh = true })
      )
      helpers.assert_eq(restored.settled, true)
      helpers.assert_eq(restored.settled_reason, "manual")
      helpers.assert_eq(type(restored.settled_at), "number")
    end)
  end
)

suite.test(
  "settled: read-only workspace refuses park and auto-settle without emitting events",
  function()
    helpers.with_workspace({
      prefix = "ws-settled-ro",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
      local managed = create_test_managed(ctx, { branch = "feat/guard-ro", name = "Guard RO" })

      local events = {}
      workspace.on_event(function(ev)
        if ev.type == "workspace_settled" or ev.type == "workspace_reactivated" then
          table.insert(events, ev)
        end
      end)

      managed.read_only = true
      managed.store.read_only = true
      local ro_park, ro_err = workspace.park(managed.id)
      helpers.assert_eq(ro_park, nil)
      helpers.assert_eq(ro_err, "read_only")

      local ro_eval = workspace.evaluate_settled(managed.id, {
        pr_state = make_verified_pr_state(managed),
      })
      helpers.assert_eq(ro_eval.settled, false)
      helpers.assert_eq(ro_eval.changed, false)
      helpers.assert_eq(ro_eval.reason, "read_only")
      helpers.assert_eq(#events, 0)
    end)
  end
)

suite.test(
  "settled: corrupt or unknown-version workspace.json refuses park and auto-settle untouched",
  function()
    helpers.with_workspace({
      prefix = "ws-settled-corrupt",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
      local managed = create_test_managed(ctx, { branch = "feat/guard-meta", name = "Guard Meta" })
      local meta_path = managed.root .. "/.pide/artifacts/workspace.json"
      local events = {}
      workspace.on_event(function(ev)
        if ev.type == "workspace_settled" or ev.type == "workspace_reactivated" then
          table.insert(events, ev)
        end
      end)

      vim.fn.writefile({ "{corrupt-json" }, meta_path)
      local c_park, c_err = workspace.park(managed.id)
      helpers.assert_eq(c_park, nil)
      helpers.assert_eq(type(c_err), "string")
      helpers.assert_eq(table.concat(vim.fn.readfile(meta_path), "\n"), "{corrupt-json")

      local c_eval = workspace.evaluate_settled(managed.id, {
        pr_state = make_verified_pr_state(managed),
      })
      helpers.assert_eq(c_eval.settled, false)
      helpers.assert_eq(c_eval.reason, "persist_failed")
      helpers.assert_eq(table.concat(vim.fn.readfile(meta_path), "\n"), "{corrupt-json")

      local unknown_ver = vim.json.encode({ version = 99, kind = "managed", name = "Future" })
      vim.fn.writefile({ unknown_ver }, meta_path)
      local v_park, v_err = workspace.park(managed.id)
      helpers.assert_eq(v_park, nil)
      helpers.assert_contains(v_err, "version")
      helpers.assert_eq(table.concat(vim.fn.readfile(meta_path), "\n"), unknown_ver)
      helpers.assert_eq(#events, 0)
    end)
  end
)

suite.test("settled: workspace.switch and BufWritePost reactivate a parked workspace", function()
  helpers.with_workspace({
    prefix = "ws-settled-switch-save",
    external_temp = true,
    skip_git_cache_refresh = true,
  }, function(ctx)
    local managed = create_test_managed(ctx, { branch = "feat/switch-save", name = "Switch Save" })

    assert(workspace.park(managed.id))
    helpers.assert_eq(managed.settled, true)
    assert(workspace.switch(managed.id))
    helpers.assert_eq(managed.settled, false)

    local file = managed.root .. "/app.lua"
    vim.cmd("edit " .. vim.fn.fnameescape(file))
    assert(workspace.park(managed.id))
    helpers.assert_eq(managed.settled, true)
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "return 99" })
    vim.cmd("silent write")
    helpers.assert_eq(managed.settled, false)
  end)
end)

suite.test(
  "settled: thread.send, background.start, and subagents.spawn reactivate a parked workspace",
  function()
    helpers.with_workspace({
      prefix = "ws-settled-tasks",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      local background = require("pide.background")
      local subagents = require("pide.subagents")
      local thread = require("pide.thread")
      local managed = create_test_managed(ctx, { branch = "feat/task-touch", name = "Task Touch" })

      local th = assert(thread.create({ ws_id = managed.id, title = "Touch Thread" }))
      assert(workspace.park(managed.id))
      assert(thread.send(th.id, "wake up workspace"))
      helpers.assert_eq(managed.settled, false)
      helpers.wait_for(function()
        return thread.get(th.id).status ~= "running"
      end, 5000, "thread settle")

      assert(workspace.park(managed.id))
      local bg = assert(background.start({
        ws_id = managed.id,
        command = { helpers.PYTHON, "-c", "print('hi')" },
        reason = "activity touch test",
      }))
      helpers.assert_eq(managed.settled, false)
      helpers.wait_for(function()
        local cur = background.get(bg.task_id)
        return cur and cur.status ~= "running"
      end, 5000, "background task finish")

      assert(workspace.park(managed.id))
      local run = assert(subagents.spawn({
        goal = "inspect app.lua",
      }, {
        source_workspace_id = managed.id,
        parent_thread_id = th.id,
      }))
      helpers.assert_eq(managed.settled, false)
      helpers.wait_for(function()
        local cur = subagents.get(run.run_id)
        return cur and cur.status ~= "running" and cur.status ~= "queued"
      end, 5000, "subagent finish")
    end)
  end
)

suite.test("settled: workspace.reset() cleans up PideWorkspaceTabs autocmd group", function()
  helpers.with_workspace({
    prefix = "ws-settled-reset-autocmd",
    external_temp = true,
    skip_git_cache_refresh = true,
  }, function()
    helpers.assert_eq(vim.fn.exists("#PideWorkspaceTabs"), 1)
    workspace.reset()
    helpers.assert_eq(vim.fn.exists("#PideWorkspaceTabs"), 0)
  end)
end)

suite.test("settled: active tasks and failed task queries block auto-settle", function()
  helpers.with_workspace({
    prefix = "ws-settled-busy",
    external_temp = true,
    skip_git_cache_refresh = true,
  }, function(ctx)
    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    local managed = create_test_managed(ctx, { branch = "feat/busy", name = "Busy" })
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

    tasks_resp.threads = { { id = "t1", status = "running" } }
    helpers.assert_eq(
      workspace.evaluate_settled(managed.id, { pr_state = pr_state }).reason,
      "busy"
    )

    tasks_resp.threads = { { id = "t1", status = "needs_input" } }
    helpers.assert_eq(
      workspace.evaluate_settled(managed.id, { pr_state = pr_state }).reason,
      "busy"
    )
    tasks_resp.threads = {}

    tasks_resp.deliveries = { { thread_id = "t1", kind = "in_flight" } }
    helpers.assert_eq(
      workspace.evaluate_settled(managed.id, { pr_state = pr_state }).reason,
      "busy"
    )
    tasks_resp.deliveries = {}

    tasks_resp.subagents = { { run_id = "r1", status = "running" } }
    helpers.assert_eq(
      workspace.evaluate_settled(managed.id, { pr_state = pr_state }).reason,
      "busy"
    )
    tasks_resp.subagents = {}

    tasks_resp.background = { { id = "bg1", status = "running" } }
    helpers.assert_eq(
      workspace.evaluate_settled(managed.id, { pr_state = pr_state }).reason,
      "busy"
    )
    tasks_resp.background = {}

    tasks_resp.query_failed = true
    helpers.assert_eq(
      workspace.evaluate_settled(managed.id, { pr_state = pr_state }).reason,
      "status_unknown"
    )
  end)
end)

suite.test(
  "settled: dirty worktree and unsaved buffers block auto-settle until clean and idle",
  function()
    helpers.with_workspace({
      prefix = "ws-settled-dirty",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
      local managed = create_test_managed(ctx, { branch = "feat/dirty", name = "Dirty" })
      assert(workspace.switch(managed.id))
      local pr_state = make_verified_pr_state(managed)

      local dirty_file = managed.root .. "/untracked.tmp"
      vim.fn.writefile({ "dirty" }, dirty_file)
      helpers.assert_eq(
        workspace.evaluate_settled(managed.id, { pr_state = pr_state }).reason,
        "dirty_worktree"
      )
      vim.fn.delete(dirty_file)

      vim.cmd("edit " .. vim.fn.fnameescape(managed.root .. "/app.lua"))
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { "unsaved edit" })
      helpers.assert_eq(vim.bo.modified, true)
      helpers.assert_eq(
        workspace.evaluate_settled(managed.id, { pr_state = pr_state }).reason,
        "unsaved_buffers"
      )
      vim.cmd("edit!")
      helpers.assert_eq(managed.settled, false)

      local ok_res = workspace.evaluate_settled(managed.id, { pr_state = pr_state })
      helpers.assert_eq(ok_res.settled, true)
      helpers.assert_eq(ok_res.changed, true)
      helpers.assert_eq(ok_res.reason, "pr_merged")
    end)
  end
)

suite.test("settled: missing, non-terminal, and stale PR snapshots never auto-settle", function()
  helpers.with_workspace({
    prefix = "ws-settled-pr-state",
    external_temp = true,
    skip_git_cache_refresh = true,
  }, function(ctx)
    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    local managed = create_test_managed(ctx, { branch = "feat/pr-state", name = "PR State" })

    local no_pr = make_verified_pr_state(managed, {
      status = "no_pr",
      pr = "__NIL__",
      sampled_at = 1,
    })
    helpers.assert_eq(
      workspace.evaluate_settled(managed.id, { pr_state = no_pr }).reason,
      "pr_not_ready"
    )

    local unknown = make_verified_pr_state(managed, { status = "unknown", pr = "__NIL__" })
    helpers.assert_eq(
      workspace.evaluate_settled(managed.id, { pr_state = unknown }).reason,
      "pr_not_ready"
    )

    local open_pr = make_verified_pr_state(managed, { pr = { state = "OPEN" } })
    helpers.assert_eq(
      workspace.evaluate_settled(managed.id, { pr_state = open_pr }).reason,
      "pr_not_terminal"
    )

    local req_pr = make_verified_pr_state(managed, { pr = { state = "MERGE_REQUESTED" } })
    helpers.assert_eq(
      workspace.evaluate_settled(managed.id, { pr_state = req_pr }).reason,
      "pr_not_terminal"
    )

    local stale_pr = make_verified_pr_state(managed, { stale = true })
    helpers.assert_eq(
      workspace.evaluate_settled(managed.id, { pr_state = stale_pr }).reason,
      "pr_stale"
    )
    helpers.assert_eq(managed.settled, false)
  end)
end)

suite.test("settled: workspace, repo, and branch identity mismatches never auto-settle", function()
  helpers.with_workspace({
    prefix = "ws-settled-pr-id",
    external_temp = true,
    skip_git_cache_refresh = true,
  }, function(ctx)
    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    local managed = create_test_managed(ctx, { branch = "feat/pr-id", name = "PR ID" })

    local wrong_ws = make_verified_pr_state(managed, { target = { ws_id = "ws-other" } })
    helpers.assert_eq(
      workspace.evaluate_settled(managed.id, { pr_state = wrong_ws }).reason,
      "workspace_instance_mismatch"
    )

    local wrong_repo = make_verified_pr_state(managed, {
      pr = { base_repo = "other/repo", repo = "other/repo" },
      target = { repo = "other/repo" },
    })
    helpers.assert_eq(
      workspace.evaluate_settled(managed.id, { pr_state = wrong_repo }).reason,
      "repo_mismatch"
    )

    local wrong_branch = make_verified_pr_state(managed, {
      pr = { head_ref = "feat/other" },
      target = { branch = "feat/other" },
    })
    helpers.assert_eq(
      workspace.evaluate_settled(managed.id, { pr_state = wrong_branch }).reason,
      "branch_mismatch"
    )
    helpers.assert_eq(managed.settled, false)
  end)
end)

suite.run()
