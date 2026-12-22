local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

local function buf_text(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

local function flag_value(args, flag)
  for i = 1, #(args or {}) - 1 do
    if args[i] == flag then
      return args[i + 1]
    end
  end
  return nil
end

local function attach_bare_origin(repo, run_dir)
  local bare = run_dir .. "/origin.git"
  assert(vim.fn.mkdir(bare, "p") == 1, "failed to create bare remote")
  helpers.git(bare, "init", "--bare")
  helpers.git(repo, "remote", "add", "origin", bare)
  helpers.git(repo, "push", "-u", "origin", "main")
  return bare
end

local function advance_bare_main(run_dir, bare, filename, lines, message)
  local pusher = run_dir .. "/pusher"
  if vim.fn.isdirectory(pusher) == 0 then
    helpers.git(run_dir, "clone", "-b", "main", bare, pusher)
    helpers.git(pusher, "config", "user.email", "remote@pide.local")
    helpers.git(pusher, "config", "user.name", "Remote Pusher")
  else
    helpers.git(pusher, "pull", "--ff-only", "origin", "main")
  end
  vim.fn.writefile(lines, pusher .. "/" .. filename)
  helpers.git(pusher, "add", filename)
  helpers.git(pusher, "commit", "-m", message)
  helpers.git(pusher, "push", "origin", "main")
  return helpers.git(pusher, "rev-parse", "HEAD")
end

local function commit_file(repo, filename, lines, message)
  local full = repo .. "/" .. filename
  vim.fn.mkdir(vim.fn.fnamemodify(full, ":h"), "p")
  vim.fn.writefile(lines, full)
  helpers.git(repo, "add", filename)
  helpers.git(repo, "commit", "-m", message)
  return helpers.git(repo, "rev-parse", "HEAD")
end

local function feed_normal(keys)
  local term = vim.api.nvim_replace_termcodes(keys, true, false, true)
  vim.api.nvim_feedkeys(term, "xt", false)
end

local function make_remote_pr_json(overrides)
  local payload = {
    number = 42,
    url = "https://github.com/pide-test/demo/pull/42",
    state = "OPEN",
    isDraft = false,
    title = "Remote PR Title",
    body = "## Summary\n- original remote body",
    headRefName = "feat/edit-pr",
    headRefOid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    baseRefName = "main",
    baseRefOid = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
    updatedAt = "2026-04-01T10:00:00Z",
    baseRepository = { nameWithOwner = "pide-test/demo" },
  }
  for k, v in pairs(overrides or {}) do
    payload[k] = v
  end
  return vim.json.encode(payload)
end

test("L4 commands, menus, and PR panel s/e keymaps wire sync_base and update", function()
  helpers.with_workspace({ prefix = "pr-lc-wiring" }, function(ctx)
    local menus = require("pide.menus")
    local pr = require("pide.pr")
    local ui = require("pide.ui")

    local cmds = vim.api.nvim_get_commands({})
    assert(cmds.PidePrSyncBase ~= nil, ":PidePrSyncBase must be registered")
    assert(cmds.PidePrUpdate ~= nil, ":PidePrUpdate must be registered")

    local by_id = {}
    for _, item in ipairs(menus.list_items({})) do
      by_id[item.id] = item
    end
    assert(by_id.pr_sync_base ~= nil, "pr_sync_base menu item must be registered")
    assert(by_id.pr_update ~= nil, "pr_update menu item must be registered")

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    helpers.git(ctx.repo, "checkout", "-b", "feat/edit-pr")
    local head_sha = commit_file(ctx.repo, "feature.lua", { "return 1" }, "feat: panel keys")

    pr.set_async_gh_runner(function(args, _, cb)
      if args[1] == "pr" and args[2] == "view" then
        cb({
          ok = true,
          code = 0,
          stdout = make_remote_pr_json({ headRefOid = head_sha }),
          stderr = "",
        })
        return
      end
      cb({ ok = false, code = 1, stderr = "unexpected async call" })
    end)

    pr.refresh_status(ctx.ws.id, { force = true })
    local panel = assert(pr.open_status_panel(ctx.ws.id))
    local panel_text = buf_text(panel.buf)
    assert(panel_text:find("[s] Sync base (merge / rebase) — available", 1, true), panel_text)
    assert(panel_text:find("[e] Edit PR (title & body) — available", 1, true), panel_text)

    vim.api.nvim_set_current_win(panel.win)
    feed_normal("s")
    assert(#ui.floats.active_floats() > 0, "s must open Sync Base confirmation picker")
    feed_normal("<Esc>")

    vim.api.nvim_set_current_win(panel.win)
    feed_normal("e")
    local edit_preview = pr.current_preview("update")
    assert(edit_preview ~= nil and edit_preview.operation == "update", "e must open PR edit float")
    edit_preview.cancel()
  end)
end)

test("unauthorized and cancelled sync_base and update execute zero writes", function()
  helpers.with_workspace({ prefix = "pr-lc-auth" }, function(ctx)
    local pr = require("pide.pr")
    attach_bare_origin(ctx.repo, ctx.run_dir)
    helpers.git(ctx.repo, "checkout", "-b", "feat/edit-pr")
    local head_sha = commit_file(ctx.repo, "feature.lua", { "return 1" }, "feat: auth")

    local fetch_calls = 0
    local sync_calls = 0
    local push_calls = 0
    local gh_write_calls = 0

    pr.set_fetch_runner(function()
      fetch_calls = fetch_calls + 1
      return { ok = true, code = 0, stdout = "", stderr = "" }
    end)
    pr.set_sync_runner(function()
      sync_calls = sync_calls + 1
      return { ok = true, code = 0, stdout = "", stderr = "" }
    end)
    pr.set_push_runner(function()
      push_calls = push_calls + 1
      return { ok = true, code = 0, stdout = "", stderr = "" }
    end)
    pr.set_gh_runner(function(args)
      if args[1] == "pr" and args[2] == "view" then
        return {
          ok = true,
          code = 0,
          stdout = make_remote_pr_json({ headRefOid = head_sha }),
          stderr = "",
        }
      end
      if args[1] == "pr" and (args[2] == "edit" or args[2] == "create") then
        gh_write_calls = gh_write_calls + 1
        return { ok = true, code = 0, stdout = "https://github.com/pide-test/demo/pull/42" }
      end
      return { ok = false, code = 1, stderr = "unexpected gh call" }
    end)

    local r_sync_unauth, e_sync_unauth = pr.execute_sync_base(ctx.ws.id, { mode = "merge" })
    assert(r_sync_unauth.outcome == "unauthorized" and e_sync_unauth == "pr_submit_unauthorized")

    local r_upd_unauth, e_upd_unauth = pr.execute_update(ctx.ws.id, {
      title = "T",
      body = "B",
      authorized = false,
    })
    assert(r_upd_unauth.outcome == "unauthorized" and e_upd_unauth == "pr_submit_unauthorized")

    -- Default selection in Sync Base confirmation picker is Cancel (zero writes).
    local sync_prompt = assert(pr.sync_base(ctx.ws.id, { silent = true }))
    local prompt_text = buf_text(sync_prompt.picker.buf)
    assert(prompt_text:find("Worktree:", 1, true), prompt_text)
    assert(prompt_text:find("Branch: feat/edit-pr", 1, true), prompt_text)
    assert(prompt_text:find("Base: origin/main", 1, true), prompt_text)
    assert(prompt_text:find("Mode:", 1, true), prompt_text)
    sync_prompt.picker.confirm()

    assert(fetch_calls == 0, "expected 0 fetches, got " .. tostring(fetch_calls))
    assert(sync_calls == 0, "expected 0 sync runs, got " .. tostring(sync_calls))
    assert(push_calls == 0, "expected 0 pushes, got " .. tostring(push_calls))
    assert(gh_write_calls == 0, "expected 0 gh writes, got " .. tostring(gh_write_calls))
  end)
end)

test("confirmation snapshots are isolated across operations and sync modes", function()
  helpers.with_workspace({ prefix = "pr-lc-isolation" }, function(ctx)
    local pr = require("pide.pr")
    attach_bare_origin(ctx.repo, ctx.run_dir)
    helpers.git(ctx.repo, "checkout", "-b", "feat/edit-pr")
    local head_sha = commit_file(ctx.repo, "feature.lua", { "return 1" }, "feat: isolation")

    local fetch_calls = 0
    local sync_calls = 0
    local push_calls = 0
    local gh_write_calls = 0

    pr.set_fetch_runner(function()
      fetch_calls = fetch_calls + 1
      return { ok = true, code = 0, stdout = "", stderr = "" }
    end)
    pr.set_sync_runner(function()
      sync_calls = sync_calls + 1
      return { ok = true, code = 0, stdout = "", stderr = "" }
    end)
    pr.set_push_runner(function()
      push_calls = push_calls + 1
      return { ok = true, code = 0, stdout = "", stderr = "" }
    end)
    pr.set_gh_runner(function(args)
      if args[1] == "auth" and args[2] == "status" then
        return { ok = true, code = 0, stdout = "ok", stderr = "" }
      end
      if args[1] == "repo" and args[2] == "view" then
        return {
          ok = true,
          code = 0,
          stdout = vim.json.encode({
            nameWithOwner = "pide-test/demo",
            defaultBranchRef = { name = "main" },
            url = "https://github.com/pide-test/demo",
          }),
          stderr = "",
        }
      end
      if args[1] == "pr" and args[2] == "view" then
        return {
          ok = true,
          code = 0,
          stdout = make_remote_pr_json({ headRefOid = head_sha }),
          stderr = "",
        }
      end
      if args[1] == "pr" and (args[2] == "edit" or args[2] == "create") then
        gh_write_calls = gh_write_calls + 1
        return { ok = true, code = 0, stdout = "https://github.com/pide-test/demo/pull/42" }
      end
      return { ok = false, code = 1, stderr = "unexpected gh call" }
    end)

    local pf = pr.preflight(ctx.ws.id)
    local create_confirm = pr.build_confirmation(pf, { title = "T", body = "B", draft = false })
    local sync_info = pr.inspect_sync_base(ctx.ws.id)
    local merge_confirm = pr.build_sync_base_confirmation(sync_info, "merge")
    local loaded = assert(pr.load_remote_pr(ctx.ws.id, { repo = "pide-test/demo" }))
    local update_confirm =
      pr.build_update_confirmation(loaded, { title = "Updated", body = "Updated body" })

    local r1 = pr.execute_sync_base(ctx.ws.id, {
      authorized = true,
      mode = "merge",
      confirmation = create_confirm,
    })
    assert(r1.outcome == "confirmation_mismatch" and r1.diff.operation ~= nil)

    local r2 = pr.execute_sync_base(ctx.ws.id, {
      authorized = true,
      mode = "rebase",
      confirmation = merge_confirm,
    })
    assert(r2.outcome == "confirmation_mismatch" and r2.diff.sync_mode ~= nil)

    local r3 = pr.execute_update(ctx.ws.id, {
      authorized = true,
      title = "Updated",
      body = "Updated body",
      confirmation = create_confirm,
    })
    assert(r3.outcome == "confirmation_mismatch" and r3.diff.operation ~= nil)

    local r4 = pr.submit(ctx.ws.id, {
      authorized = true,
      title = "Updated",
      body = "Updated body",
      confirmation = update_confirm,
    })
    assert(r4.outcome == "confirmation_mismatch" and r4.diff.operation ~= nil)

    assert(fetch_calls == 0, "expected 0 fetches, got " .. tostring(fetch_calls))
    assert(sync_calls == 0, "expected 0 sync runs, got " .. tostring(sync_calls))
    assert(push_calls == 0, "expected 0 pushes, got " .. tostring(push_calls))
    assert(gh_write_calls == 0, "expected 0 gh writes, got " .. tostring(gh_write_calls))
  end)
end)

test("sync_base blocks on dirty working tree with zero writes", function()
  helpers.with_workspace({ prefix = "pr-lc-dirty" }, function(ctx)
    local pr = require("pide.pr")
    local bare = attach_bare_origin(ctx.repo, ctx.run_dir)
    helpers.git(ctx.repo, "checkout", "-b", "feat/dirty")
    local head_before = commit_file(ctx.repo, "dirty.lua", { "return 1" }, "feat: initial")
    advance_bare_main(ctx.run_dir, bare, "upstream.lua", { "return 2" }, "main: advance")

    vim.fn.writefile({ "return 'uncommitted'" }, ctx.repo .. "/dirty.lua")

    local fetch_calls = 0
    local sync_calls = 0
    local push_calls = 0
    pr.set_fetch_runner(function()
      fetch_calls = fetch_calls + 1
      return { ok = true, code = 0, stdout = "", stderr = "" }
    end)
    pr.set_sync_runner(function()
      sync_calls = sync_calls + 1
      return { ok = true, code = 0, stdout = "", stderr = "" }
    end)
    pr.set_push_runner(function()
      push_calls = push_calls + 1
      return { ok = true, code = 0, stdout = "", stderr = "" }
    end)

    local info = pr.inspect_sync_base(ctx.ws.id)
    assert(info.ok == false and info.dirty == true)
    assert(vim.tbl_contains(info.blockers, "dirty_tree"))

    local confirm = pr.build_sync_base_confirmation(info, "merge")
    local res, err = pr.execute_sync_base(ctx.ws.id, {
      authorized = true,
      mode = "merge",
      confirmation = confirm,
    })
    assert(err ~= nil and res.outcome == "blocked" and res.dirty == true)
    assert(res.fetched == false and res.executed == false and res.pushed == false)
    assert(fetch_calls == 0 and sync_calls == 0 and push_calls == 0)
    assert(helpers.git(ctx.repo, "rev-parse", "HEAD") == head_before)
    assert(table.concat(vim.fn.readfile(ctx.repo .. "/dirty.lua"), "\n") == "return 'uncommitted'")
  end)
end)

test("sync_base target switch invalidates confirmation with zero writes", function()
  helpers.with_workspace({ prefix = "pr-lc-target-switch" }, function(ctx)
    local pr = require("pide.pr")
    attach_bare_origin(ctx.repo, ctx.run_dir)
    helpers.git(ctx.repo, "checkout", "-b", "feat/branch-a")
    commit_file(ctx.repo, "a.lua", { "return 'a'" }, "feat: a")

    local fetch_calls = 0
    pr.set_fetch_runner(function()
      fetch_calls = fetch_calls + 1
      return { ok = true, code = 0, stdout = "", stderr = "" }
    end)

    local info = pr.inspect_sync_base(ctx.ws.id)
    local confirm_a = pr.build_sync_base_confirmation(info, "merge")

    helpers.git(ctx.repo, "checkout", "-b", "feat/branch-b")
    local res, err = pr.execute_sync_base(ctx.ws.id, {
      authorized = true,
      mode = "merge",
      confirmation = confirm_a,
    })
    assert(err ~= nil and res.outcome == "confirmation_mismatch" and res.executed == false)
    assert(res.diff and res.diff.branch and res.diff.branch.expected == "feat/branch-a")
    assert(res.diff.branch.actual == "feat/branch-b")
    assert(fetch_calls == 0, "target switch must fail before fetching or syncing")

    -- Once invalidated, the same snapshot cannot be replayed even after switching back.
    helpers.git(ctx.repo, "checkout", "feat/branch-a")
    local replay = pr.execute_sync_base(ctx.ws.id, {
      authorized = true,
      mode = "merge",
      confirmation = confirm_a,
    })
    assert(replay.outcome == "confirmation_invalidated" and fetch_calls == 0)
  end)
end)

test("sync_base invalidates confirmation on remote base drift and re-confirms cleanly", function()
  helpers.with_workspace({ prefix = "pr-lc-base-drift" }, function(ctx)
    local pr = require("pide.pr")
    local bare = attach_bare_origin(ctx.repo, ctx.run_dir)
    helpers.git(ctx.repo, "checkout", "-b", "feat/drift")
    local head_before = commit_file(ctx.repo, "branch.lua", { "return 'branch'" }, "feat: branch")

    local new_base_sha =
      advance_bare_main(ctx.run_dir, bare, "base_new.lua", { "return 'new'" }, "main: advance")

    local info_before = pr.inspect_sync_base(ctx.ws.id)
    local old_base_sha = info_before.base_sha
    assert(old_base_sha ~= new_base_sha)
    local old_confirm = pr.build_sync_base_confirmation(info_before, "merge")

    local drift_res, drift_err = pr.execute_sync_base(ctx.ws.id, {
      authorized = true,
      mode = "merge",
      confirmation = old_confirm,
    })
    assert(drift_err ~= nil and drift_res.outcome == "base_drifted")
    assert(drift_res.fetched == true and drift_res.executed == false and drift_res.pushed == false)
    assert(drift_res.requires_reconfirm == true)
    assert(
      drift_res.diff
        and drift_res.diff.base_sha
        and drift_res.diff.base_sha.expected == old_base_sha
        and drift_res.diff.base_sha.actual == new_base_sha
    )
    assert(
      helpers.git(ctx.repo, "rev-parse", "HEAD") == head_before,
      "HEAD must not change when base drifts"
    )

    local replay = pr.execute_sync_base(ctx.ws.id, {
      authorized = true,
      mode = "merge",
      confirmation = old_confirm,
    })
    assert(replay.outcome == "confirmation_invalidated")

    local fresh_confirm = assert(drift_res.next_confirmation)
    local ok_res, ok_err = pr.execute_sync_base(ctx.ws.id, {
      authorized = true,
      mode = "merge",
      confirmation = fresh_confirm,
      skip_fetch = true,
    })
    assert(not ok_err and ok_res.outcome == "synced" and ok_res.executed == true)
    assert(ok_res.pushed == false and ok_res.mode == "merge")
    assert(vim.fn.filereadable(ctx.repo .. "/base_new.lua") == 1)
    assert(
      helpers.git(bare, "ls-remote", "--heads", bare, "refs/heads/feat/drift") == "",
      "sync_base must never push branch to remote"
    )
  end)
end)

test("sync_base merge conflict stops cleanly and lists files without abort or push", function()
  helpers.with_workspace({ prefix = "pr-lc-conflict" }, function(ctx)
    local pr = require("pide.pr")
    local bare = attach_bare_origin(ctx.repo, ctx.run_dir)
    helpers.git(ctx.repo, "checkout", "-b", "feat/conflict")
    commit_file(ctx.repo, "app.lua", { "local a = 'branch'", "return a" }, "feat: branch edit")

    advance_bare_main(
      ctx.run_dir,
      bare,
      "app.lua",
      { "local a = 'base'", "return a" },
      "main: conflicting edit"
    )
    helpers.git(ctx.repo, "fetch", "origin", "main")

    local push_calls = 0
    pr.set_push_runner(function()
      push_calls = push_calls + 1
      return { ok = true, code = 0, stdout = "", stderr = "" }
    end)

    local info = pr.inspect_sync_base(ctx.ws.id)
    assert(info.behind == 1 and info.has_conflicts == true)
    local confirm = pr.build_sync_base_confirmation(info, "merge")

    local res, err = pr.execute_sync_base(ctx.ws.id, {
      authorized = true,
      mode = "merge",
      confirmation = confirm,
      skip_fetch = true,
    })
    assert(err ~= nil and res.outcome == "conflict")
    assert(res.aborted == false and res.pushed == false)
    assert(res.active_operation == "merge")
    assert(
      #res.conflicted_files == 1 and res.conflicted_files[1] == "app.lua",
      "must list conflicted files: " .. vim.inspect(res.conflicted_files)
    )
    assert(push_calls == 0, "conflict must never trigger push")

    local content = table.concat(vim.fn.readfile(ctx.repo .. "/app.lua"), "\n")
    assert(content:find("<<<<<<<", 1, true), "conflict markers must remain intact")
    assert(content:find("branch", 1, true) and content:find("base", 1, true))
    local merge_head = helpers.git(ctx.repo, "rev-parse", "--git-path", "MERGE_HEAD")
    local merge_head_full = require("pide.util").resolve_path(ctx.repo, merge_head)
    assert(
      merge_head_full and vim.fn.filereadable(merge_head_full) == 1,
      "MERGE_HEAD must not be silently aborted"
    )

    local next_info = pr.inspect_sync_base(ctx.ws.id)
    assert(next_info.ok == false and next_info.active_operation == "merge")
    assert(#next_info.conflicted_files == 1 and next_info.conflicted_files[1] == "app.lua")
  end)
end)

test(
  "sync_base rebase conflict stops cleanly without aborting and lists conflicted files",
  function()
    helpers.with_workspace({ prefix = "pr-lc-rebase-conflict" }, function(ctx)
      local pr = require("pide.pr")
      local bare = attach_bare_origin(ctx.repo, ctx.run_dir)
      helpers.git(ctx.repo, "checkout", "-b", "feat/rebase-conflict")
      commit_file(ctx.repo, "app.lua", { "local a = 'rebase-branch'", "return a" }, "feat: edit")

      advance_bare_main(
        ctx.run_dir,
        bare,
        "app.lua",
        { "local a = 'rebase-base'", "return a" },
        "main: conflicting edit"
      )
      helpers.git(ctx.repo, "fetch", "origin", "main")

      local info = pr.inspect_sync_base(ctx.ws.id)
      local confirm = pr.build_sync_base_confirmation(info, "rebase")
      local res, err = pr.execute_sync_base(ctx.ws.id, {
        authorized = true,
        mode = "rebase",
        confirmation = confirm,
        skip_fetch = true,
      })
      assert(err ~= nil and res.outcome == "conflict")
      assert(res.aborted == false and res.pushed == false)
      assert(res.active_operation == "rebase")
      assert(#res.conflicted_files == 1 and res.conflicted_files[1] == "app.lua")

      local next_info = pr.inspect_sync_base(ctx.ws.id)
      assert(next_info.ok == false and next_info.active_operation == "rebase")
    end)
  end
)

test("sync_base detects post-fetch drift from local main to newly fetched origin/main", function()
  helpers.with_workspace({ prefix = "pr-lc-local-to-origin" }, function(ctx)
    local pr = require("pide.pr")
    local ui = require("pide.ui")

    local bare = ctx.run_dir .. "/origin.git"
    assert(vim.fn.mkdir(bare, "p") == 1)
    helpers.git(bare, "init", "--bare")
    helpers.git(ctx.repo, "push", bare, "main:main")
    helpers.git(ctx.repo, "remote", "add", "origin", bare)

    helpers.git(ctx.repo, "checkout", "-b", "feat/no-tracking-ref")
    local head_before = commit_file(ctx.repo, "work.lua", { "return 1" }, "feat: work")
    local new_base_sha =
      advance_bare_main(ctx.run_dir, bare, "remote_only.lua", { "return 2" }, "main: remote commit")

    local pre_info = pr.inspect_sync_base(ctx.ws.id)
    assert(pre_info.base_ref == "main", "expected pre-fetch fallback to local main")
    assert(pre_info.base_sha ~= new_base_sha)

    local results = {}
    local opened = assert(pr.sync_base(ctx.ws.id, {
      mode = "merge",
      silent = true,
      on_complete = function(res)
        table.insert(results, res)
      end,
    }))
    opened.picker.move(1)
    opened.picker.confirm()

    assert(#results == 1 and results[1].outcome == "base_drifted")
    assert(results[1].fetched == true and results[1].executed == false)
    assert(results[1].diff and results[1].diff.base_ref)
    assert(results[1].diff.base_ref.expected == "main")
    assert(results[1].diff.base_ref.actual == "origin/main")
    assert(results[1].diff.base_sha and results[1].diff.base_sha.actual == new_base_sha)
    assert(helpers.git(ctx.repo, "rev-parse", "HEAD") == head_before)

    local reconfirm_picker = assert(ui.floats.active_floats()[#ui.floats.active_floats()])
    local reconfirm_text = buf_text(reconfirm_picker.buf)
    assert(reconfirm_text:find("origin/main", 1, true), reconfirm_text)
    reconfirm_picker.move(1)
    reconfirm_picker.confirm()

    assert(#results == 2 and results[2].outcome == "synced" and results[2].executed == true)
    assert(results[2].base_ref == "origin/main" and results[2].base_sha == new_base_sha)
    assert(vim.fn.filereadable(ctx.repo .. "/remote_only.lua") == 1)
  end)
end)

test("update separates Create/Update PideSend routing, runs pr_edit, and re-verifies", function()
  helpers.with_workspace({ prefix = "pr-lc-update-flow" }, function(ctx)
    local pr = require("pide.pr")
    local ui = require("pide.ui")

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    helpers.git(ctx.repo, "checkout", "-b", "feat/edit-pr")
    local head_sha = commit_file(ctx.repo, "edit.lua", { "return 1" }, "feat: edit")

    local remote_state = {
      title = "Remote PR Title",
      body = "## Summary\n- original remote body",
      headRefOid = head_sha,
    }
    local edit_calls = {}
    local view_calls = 0

    pr.set_gh_runner(function(args)
      if args[1] == "auth" and args[2] == "status" then
        return { ok = true, code = 0, stdout = "ok", stderr = "" }
      end
      if args[1] == "repo" and args[2] == "view" then
        return {
          ok = true,
          code = 0,
          stdout = vim.json.encode({
            nameWithOwner = "pide-test/demo",
            defaultBranchRef = { name = "main" },
            url = "https://github.com/pide-test/demo",
          }),
          stderr = "",
        }
      end
      if args[1] == "pr" and args[2] == "view" then
        view_calls = view_calls + 1
        return {
          ok = true,
          code = 0,
          stdout = make_remote_pr_json(remote_state),
          stderr = "",
        }
      end
      if args[1] == "pr" and args[2] == "edit" then
        table.insert(edit_calls, vim.list_slice(args))
        remote_state.title = flag_value(args, "--title")
        remote_state.body = flag_value(args, "--body")
        return {
          ok = true,
          code = 0,
          stdout = "https://github.com/pide-test/demo/pull/42\n",
          stderr = "",
        }
      end
      return { ok = false, code = 1, stderr = "unexpected gh call" }
    end)

    local created = assert(pr.create(ctx.ws.id, {
      base_ref = "main",
      silent = true,
      ephemeral_runner = function()
        return { ok = true, text = "TITLE: Create Draft Title\n\n## Summary\n- create draft" }
      end,
    }))
    local create_preview = created.preview
    create_preview.set_title("My Unsubmitted Create Draft")

    local update_res = nil
    local updated_session = assert(pr.update(ctx.ws.id, {
      silent = true,
      on_submit = function(res)
        update_res = res
      end,
    }))
    local update_preview = updated_session.preview
    assert(update_preview.operation == "update")
    assert(create_preview.operation == "create")
    assert(pr.current_preview("create") == create_preview)
    assert(pr.current_preview("update") == update_preview)
    assert(pr.current_preview() == update_preview)
    assert(update_preview.get_state().title == "Remote PR Title")
    assert(update_preview.get_state().body == "## Summary\n- original remote body")
    assert(create_preview.get_state().title == "My Unsubmitted Create Draft")

    update_preview.set_title("Final Updated Title")
    update_preview.set_body("## Summary\n- updated content")
    vim.api.nvim_set_current_win(update_preview.win)
    vim.cmd("PideSend")

    local auth_picker = assert(ui.floats.active_floats()[#ui.floats.active_floats()])
    local auth_text = buf_text(auth_picker.buf)
    assert(auth_text:find("Authorize & update PR #42", 1, true), auth_text)
    auth_picker.move(1)
    auth_picker.confirm()

    assert(#edit_calls == 1, "expected 1 pr edit call")
    assert(flag_value(edit_calls[1], "--title") == "Final Updated Title")
    assert(flag_value(edit_calls[1], "--body") == "## Summary\n- updated content")
    assert(update_res and update_res.outcome == "updated" and update_res.verified == true)
    assert(view_calls == 3, "expected load + pre-edit check + post-edit verify pr_view calls")
    assert(not update_preview.is_open(), "update preview should close on verified update")

    assert(create_preview.is_open(), "closing update preview must not close create preview")
    assert(create_preview.get_state().title == "My Unsubmitted Create Draft")
    assert(create_preview.get_state().invalidated == false)
    assert(pr.current_preview() == create_preview)

    vim.api.nvim_set_current_win(create_preview.win)
    vim.cmd("PideSend")
    local create_picker = assert(ui.floats.active_floats()[#ui.floats.active_floats()])
    assert(buf_text(create_picker.buf):find("create PR", 1, true))
    create_picker.confirm()
    create_preview.cancel()
  end)
end)

test("update preserves draft and prompts compare/re-confirm on remote PR drift", function()
  helpers.with_workspace({ prefix = "pr-lc-remote-drift" }, function(ctx)
    local pr = require("pide.pr")

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    helpers.git(ctx.repo, "checkout", "-b", "feat/edit-pr")
    local head_sha = commit_file(ctx.repo, "drift.lua", { "return 1" }, "feat: drift")

    local remote_state = {
      title = "Original Remote Title",
      body = "## Summary\n- original remote body",
      headRefOid = head_sha,
    }
    local edit_calls = 0

    pr.set_gh_runner(function(args)
      if args[1] == "pr" and args[2] == "view" then
        return {
          ok = true,
          code = 0,
          stdout = make_remote_pr_json(remote_state),
          stderr = "",
        }
      end
      if args[1] == "pr" and args[2] == "edit" then
        edit_calls = edit_calls + 1
        remote_state.title = flag_value(args, "--title")
        remote_state.body = flag_value(args, "--body")
        return {
          ok = true,
          code = 0,
          stdout = "https://github.com/pide-test/demo/pull/42\n",
          stderr = "",
        }
      end
      return { ok = false, code = 1, stderr = "unexpected gh call" }
    end)

    local last_res = nil
    local opened = assert(pr.update(ctx.ws.id, {
      silent = true,
      on_submit = function(res)
        last_res = res
      end,
    }))
    local preview = opened.preview
    preview.set_title("User Local Draft Title")
    preview.set_body("## Summary\n- user local draft body")

    remote_state.title = "Collaborator Changed Title"
    remote_state.body = "## Summary\n- collaborator changed body"
    remote_state.headRefOid = "cccccccccccccccccccccccccccccccccccccccc"

    local auth_picker = assert(preview.request_submit())
    auth_picker.move(1)
    auth_picker.confirm()

    assert(edit_calls == 0, "remote drift must block blind pr_edit overwrite")
    assert(last_res and last_res.outcome == "remote_drift")
    assert(last_res.preserved_draft and last_res.preserved_draft.title == "User Local Draft Title")
    assert(preview.is_open(), "preview must stay open preserving user draft")
    assert(preview.get_state().title == "User Local Draft Title")
    assert(preview.get_state().body == "## Summary\n- user local draft body")

    local drift_picker = assert(preview.get_drift_picker())
    local drift_text = buf_text(drift_picker.buf)
    assert(drift_text:find("User Local Draft Title", 1, true), drift_text)
    assert(drift_text:find("Collaborator Changed Title", 1, true), drift_text)
    drift_picker.move(1)
    drift_picker.confirm()

    assert(preview.get_state().title == "User Local Draft Title", "user draft must stay intact")
    assert(preview.get_state().body == "## Summary\n- user local draft body")
    assert(preview.get_state().invalidated == false)

    local reconfirm_picker = assert(preview.request_submit())
    reconfirm_picker.move(1)
    reconfirm_picker.confirm()
    assert(edit_calls == 1 and last_res.outcome == "updated" and last_res.verified == true)
    assert(not preview.is_open())
  end)
end)

test("remote-drift picker cancel allows editing and re-submit reopens drift picker", function()
  helpers.with_workspace({ prefix = "pr-lc-drift-cancel" }, function(ctx)
    local pr = require("pide.pr")

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    helpers.git(ctx.repo, "checkout", "-b", "feat/edit-pr")
    local head_sha = commit_file(ctx.repo, "drift.lua", { "return 1" }, "feat: drift")

    local remote_state = {
      title = "Original Remote Title",
      body = "## Summary\n- original remote body",
      headRefOid = head_sha,
    }
    local edit_calls = 0

    pr.set_gh_runner(function(args)
      if args[1] == "pr" and args[2] == "view" then
        return {
          ok = true,
          code = 0,
          stdout = make_remote_pr_json(remote_state),
          stderr = "",
        }
      end
      if args[1] == "pr" and args[2] == "edit" then
        edit_calls = edit_calls + 1
        remote_state.title = flag_value(args, "--title")
        remote_state.body = flag_value(args, "--body")
        return {
          ok = true,
          code = 0,
          stdout = "https://github.com/pide-test/demo/pull/42\n",
          stderr = "",
        }
      end
      return { ok = false, code = 1, stderr = "unexpected gh call" }
    end)

    local last_res = nil
    local opened = assert(pr.update(ctx.ws.id, {
      silent = true,
      on_submit = function(res)
        last_res = res
      end,
    }))
    local preview = opened.preview
    preview.set_title("Draft Before Drift")
    preview.set_body("## Summary\n- local draft")

    remote_state.title = "Collaborator Updated Title"
    remote_state.body = "## Summary\n- collaborator body"

    local auth_picker = assert(preview.request_submit())
    auth_picker.move(1)
    auth_picker.confirm()
    assert(edit_calls == 0 and last_res and last_res.outcome == "remote_drift")

    -- Choose Cancel on the drift picker so the user can inspect/edit their draft.
    local drift_picker = assert(preview.get_drift_picker())
    drift_picker.confirm()
    assert(preview.is_open() and preview.get_drift_picker() == nil)
    preview.set_title("Draft Refined After Cancel")

    -- Re-submitting must reopen the drift comparison picker instead of dead-ending.
    local reopened, reopen_err = preview.request_submit()
    assert(not reopen_err and reopened ~= nil and preview.get_drift_picker() == reopened)
    local reopened_text = buf_text(reopened.buf)
    assert(reopened_text:find("Draft Refined After Cancel", 1, true), reopened_text)
    assert(reopened_text:find("Collaborator Updated Title", 1, true), reopened_text)

    -- Adopt latest remote baseline and complete re-confirmed update.
    reopened.move(1)
    reopened.confirm()
    assert(preview.get_state().invalidated == false)

    local final_auth = assert(preview.request_submit())
    final_auth.move(1)
    final_auth.confirm()
    assert(edit_calls == 1 and last_res.outcome == "updated")
    assert(last_res.title == "Draft Refined After Cancel")
    assert(not preview.is_open())
  end)
end)

test(
  "update reports verification warning when post-edit read disagrees with submitted content",
  function()
    helpers.with_workspace({ prefix = "pr-lc-post-verify" }, function(ctx)
      local pr = require("pide.pr")
      helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
      helpers.git(ctx.repo, "checkout", "-b", "feat/edit-pr")
      local head_sha = commit_file(ctx.repo, "verify.lua", { "return 1" }, "feat: verify")

      local view_n = 0
      pr.set_gh_runner(function(args)
        if args[1] == "pr" and args[2] == "view" then
          view_n = view_n + 1
          if view_n <= 2 then
            return {
              ok = true,
              code = 0,
              stdout = make_remote_pr_json({ headRefOid = head_sha }),
              stderr = "",
            }
          end
          return {
            ok = true,
            code = 0,
            stdout = make_remote_pr_json({
              title = "Server Rewrote Title",
              body = "## Summary\n- original remote body",
              headRefOid = head_sha,
            }),
            stderr = "",
          }
        end
        if args[1] == "pr" and args[2] == "edit" then
          return { ok = true, code = 0, stdout = "https://github.com/pide-test/demo/pull/42\n" }
        end
        return { ok = false, code = 1, stderr = "unexpected gh call" }
      end)

      local loaded = assert(pr.load_remote_pr(ctx.ws.id, { repo = "pide-test/demo" }))
      local confirm = pr.build_update_confirmation(loaded, {
        title = "Intended Title",
        body = "## Summary\n- intended body",
      })
      local res, err = pr.execute_update(ctx.ws.id, {
        authorized = true,
        title = "Intended Title",
        body = "## Summary\n- intended body",
        confirmation = confirm,
      })
      assert(not err and res.outcome == "updated")
      assert(res.verified == false)
      assert(res.verification and res.verification.diff.title ~= nil)
      assert(type(res.warnings) == "table" and #res.warnings > 0)
    end)
  end
)

test("repo-relative images and hand-pasted URLs coexist with zero external uploads", function()
  helpers.with_workspace({ prefix = "pr-lc-media" }, function(ctx)
    local pr = require("pide.pr")

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    helpers.git(ctx.repo, "checkout", "-b", "feat/edit-pr")
    assert(vim.fn.mkdir(ctx.repo .. "/assets", "p") == 1)
    vim.fn.writefile({ "png-bytes" }, ctx.repo .. "/assets/local_ui.png")
    vim.fn.writefile({ "webp-bytes" }, ctx.repo .. "/assets/second_ui.webp")
    commit_file(ctx.repo, "assets/local_ui.png", { "png-bytes" }, "feat: add local image")
    local head_sha =
      commit_file(ctx.repo, "assets/second_ui.webp", { "webp-bytes" }, "feat: add second image")

    local gh_calls = 0
    local push_calls = 0
    local remote_body = table.concat({
      "## Summary",
      "- Inline diagram ![arch](https://cdn.example.com/arch.png)",
      "",
      "## UI Media",
      "Custom comparison notes:",
      "- ![hosted-shot](https://user-images.example.com/1234/hosted.png)",
      "- ![local_ui.png](assets/local_ui.png)",
    }, "\n")

    pr.set_push_runner(function()
      push_calls = push_calls + 1
      return { ok = true, code = 0, stdout = "", stderr = "" }
    end)
    pr.set_gh_runner(function(args)
      gh_calls = gh_calls + 1
      if args[1] == "auth" and args[2] == "status" then
        return { ok = true, code = 0, stdout = "ok", stderr = "" }
      end
      if args[1] == "repo" and args[2] == "view" then
        return {
          ok = true,
          code = 0,
          stdout = vim.json.encode({
            nameWithOwner = "pide-test/demo",
            defaultBranchRef = { name = "main" },
            url = "https://github.com/pide-test/demo",
          }),
          stderr = "",
        }
      end
      if args[1] == "pr" and args[2] == "view" then
        return {
          ok = true,
          code = 0,
          stdout = make_remote_pr_json({
            body = remote_body,
            headRefOid = head_sha,
          }),
          stderr = "",
        }
      end
      return { ok = false, code = 1, stderr = "unexpected gh call" }
    end)

    local composed = assert(pr.compose(ctx.ws.id, {
      base_ref = "main",
      media = {
        "assets/local_ui.png",
        "https://cdn.example.com/external.png",
        "/outside/escape.png",
      },
      ephemeral_runner = function()
        return {
          ok = true,
          text = table.concat({
            "TITLE: Media Test",
            "",
            "## Summary",
            "- with media",
            "",
            "## UI Media",
            "User intro note",
            "- ![hand](https://cdn.example.com/hand.png)",
          }, "\n"),
        }
      end,
    }))
    assert(composed.body:find("User intro note", 1, true), composed.body)
    assert(composed.body:find("https://cdn.example.com/hand.png", 1, true), composed.body)
    assert(composed.body:find("https://cdn.example.com/external.png", 1, true), composed.body)
    assert(composed.body:find("assets/local_ui.png", 1, true), composed.body)
    assert(not composed.body:find("escape.png", 1, true), composed.body)

    local opened = assert(pr.update(ctx.ws.id, { silent = true }))
    local preview = opened.preview
    local gh_after_open = gh_calls
    local st0 = preview.get_state()
    assert(st0.body:find("Custom comparison notes:", 1, true))
    assert(st0.body:find("https://cdn.example.com/arch.png", 1, true))
    assert(st0.body:find("https://user-images.example.com/1234/hosted.png", 1, true))
    assert(st0.body:find("assets/local_ui.png", 1, true))
    assert(#st0.media == 1 and st0.media[1] == "assets/local_ui.png")

    local picker = assert(preview.open_media_picker())
    local picker_text = buf_text(picker.buf)
    assert(picker_text:find("no upload", 1, true), picker_text)
    picker.move(1)
    picker.confirm()

    local st1 = preview.get_state()
    assert(st1.body:find("Custom comparison notes:", 1, true), st1.body)
    assert(st1.body:find("https://user-images.example.com/1234/hosted.png", 1, true), st1.body)
    assert(st1.body:find("assets/local_ui.png", 1, true), st1.body)
    assert(st1.body:find("assets/second_ui.webp", 1, true), st1.body)

    -- Consecutive manual edit plus untoggling local images retains hand-pasted links and notes.
    preview.set_body(st1.body .. "\n- ![extra](https://cdn.example.com/extra.png)")
    assert(preview.toggle_media("assets/local_ui.png"))
    assert(preview.toggle_media("assets/second_ui.webp"))
    local st2 = preview.get_state()
    assert(st2.body:find("Custom comparison notes:", 1, true), st2.body)
    assert(st2.body:find("https://user-images.example.com/1234/hosted.png", 1, true), st2.body)
    assert(st2.body:find("https://cdn.example.com/arch.png", 1, true), st2.body)
    assert(st2.body:find("https://cdn.example.com/extra.png", 1, true), st2.body)
    assert(not st2.body:find("assets/local_ui.png", 1, true), st2.body)
    assert(not st2.body:find("assets/second_ui.webp", 1, true), st2.body)

    assert(gh_calls == gh_after_open, "media picker must trigger 0 gh/upload calls")
    assert(push_calls == 0, "media picker must trigger 0 push calls")
    preview.cancel()
  end)
end)

test("manual UI Media deletion is not resurrected by media picker or toggle_media", function()
  helpers.with_workspace({ prefix = "pr-lc-media-resync" }, function(ctx)
    local pr = require("pide.pr")

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    helpers.git(ctx.repo, "checkout", "-b", "feat/edit-pr")
    assert(vim.fn.mkdir(ctx.repo .. "/assets", "p") == 1)
    commit_file(ctx.repo, "assets/local_ui.png", { "png-bytes" }, "feat: add first image")
    local head_sha =
      commit_file(ctx.repo, "assets/second_ui.webp", { "webp-bytes" }, "feat: add second image")

    local remote_body = table.concat({
      "## Summary",
      "- Media resync test",
      "",
      "## UI Media",
      "- ![hosted](https://cdn.example.com/hosted.png)",
      "- ![local_ui.png](assets/local_ui.png)",
    }, "\n")

    pr.set_gh_runner(function(args)
      if args[1] == "pr" and args[2] == "view" then
        return {
          ok = true,
          code = 0,
          stdout = make_remote_pr_json({ body = remote_body, headRefOid = head_sha }),
          stderr = "",
        }
      end
      return { ok = false, code = 1, stderr = "unexpected gh call" }
    end)

    local opened = assert(pr.update(ctx.ws.id, { silent = true }))
    local preview = opened.preview
    assert(#preview.get_state().media == 1)

    -- User manually deletes local_ui.png from the editor's ## UI Media section.
    preview.set_body(table.concat({
      "## Summary",
      "- Media resync test",
      "",
      "## UI Media",
      "- ![hosted](https://cdn.example.com/hosted.png)",
    }, "\n"))

    -- Opening the media picker (<C-x>m) must reflect the deletion and not resurrect local_ui.png.
    local picker = assert(preview.open_media_picker())
    local picker_text = buf_text(picker.buf)
    assert(picker_text:find("[ ] assets/local_ui.png", 1, true), picker_text)
    assert(picker_text:find("[ ] assets/second_ui.webp", 1, true), picker_text)
    picker.move(1)
    picker.confirm()

    local st1 = preview.get_state()
    assert(st1.body:find("assets/second_ui.webp", 1, true), st1.body)
    assert(st1.body:find("https://cdn.example.com/hosted.png", 1, true), st1.body)
    assert(not st1.body:find("assets/local_ui.png", 1, true), "deleted image must not resurrect")
    assert(#st1.media == 1 and st1.media[1] == "assets/second_ui.webp")

    -- Manual deletion followed by direct toggle_media also does not resurrect the deleted entry.
    preview.set_body(table.concat({
      "## Summary",
      "- Media resync test",
      "",
      "## UI Media",
      "- ![hosted](https://cdn.example.com/hosted.png)",
    }, "\n"))
    assert(preview.toggle_media("assets/local_ui.png"))
    local st2 = preview.get_state()
    assert(st2.body:find("assets/local_ui.png", 1, true), st2.body)
    assert(
      not st2.body:find("assets/second_ui.webp", 1, true),
      "manually deleted second image must not resurrect"
    )
    assert(#st2.media == 1 and st2.media[1] == "assets/local_ui.png")

    preview.cancel()
  end)
end)

local function verify_operation_markers(pr, ws_id, git_dir)
  local cases = {
    { name = "MERGE_HEAD", kind = "file", op = "merge" },
    { name = "CHERRY_PICK_HEAD", kind = "file", op = "cherry-pick" },
    { name = "REVERT_HEAD", kind = "file", op = "revert" },
    { name = "BISECT_LOG", kind = "file", op = "bisect" },
    { name = "rebase-merge", kind = "dir", op = "rebase" },
    { name = "rebase-apply", kind = "dir", op = "rebase" },
  }
  for _, item in ipairs(cases) do
    local marker_path = git_dir .. "/" .. item.name
    if item.kind == "dir" then
      assert(vim.fn.mkdir(marker_path, "p") == 1, "mkdir failed: " .. marker_path)
    else
      assert(vim.fn.writefile({ "deadbeef" }, marker_path) == 0, "write failed: " .. marker_path)
    end
    local info = pr.inspect_sync_base(ws_id, { base_ref = "main" })
    helpers.rm_rf(marker_path)
    assert(info.ok == false, item.name .. " must block sync_base")
    assert(
      info.active_operation == item.op,
      string.format("%s expected %s, got %s", item.name, item.op, tostring(info.active_operation))
    )
    assert(
      vim.tbl_contains(info.blockers, "active_git_operation:" .. item.op),
      "missing blocker for " .. item.name
    )
  end
end

test("sync_base detects all active git operation markers in main repo", function()
  helpers.with_workspace(
    { prefix = "pr-lc-main-markers", skip_git_cache_refresh = true },
    function(ctx)
      local pr = require("pide.pr")
      local util = require("pide.util")

      helpers.git(ctx.repo, "checkout", "-b", "feat/main-markers")
      commit_file(ctx.repo, "m.lua", { "return 1" }, "feat: marker")

      local git_dir =
        assert(util.resolve_path(ctx.repo, helpers.git(ctx.repo, "rev-parse", "--git-dir")))
      verify_operation_markers(pr, ctx.ws.id, git_dir)

      local clean = pr.inspect_sync_base(ctx.ws.id, { base_ref = "main" })
      assert(clean.ok == true)
      assert(clean.active_operation == nil)
    end
  )
end)

test("sync_base detects all active git operation markers in linked worktree", function()
  helpers.with_workspace({
    prefix = "pr-lc-wt-markers",
    external_temp = true,
    skip_git_cache_refresh = true,
  }, function(ctx)
    local pr = require("pide.pr")
    local util = require("pide.util")
    local workspace = require("pide.workspace")

    local wt_base = ctx.track_path(helpers.make_external_temp_dir("pr-lc-wt-dir"))
    local wt_ws = assert(workspace.create_managed({
      source_root = ctx.repo,
      name = "wt-markers",
      branch = "feat/wt-markers",
      base_ref = "main",
      worktree_base = wt_base,
      silent = true,
      skip_git_cache_refresh = true,
    }))
    commit_file(wt_ws.root, "wt.lua", { "return 1" }, "feat: wt marker")

    local main_git_dir =
      assert(util.resolve_path(ctx.repo, helpers.git(ctx.repo, "rev-parse", "--git-dir")))
    local wt_git_dir =
      assert(util.resolve_path(wt_ws.root, helpers.git(wt_ws.root, "rev-parse", "--git-dir")))
    assert(vim.fn.filereadable(wt_ws.root .. "/.git") == 1)
    assert(not util.path_eq(main_git_dir, wt_git_dir))

    verify_operation_markers(pr, wt_ws.id, wt_git_dir)

    -- Main repo marker must not leak into linked worktree inspection.
    local main_marker = main_git_dir .. "/MERGE_HEAD"
    assert(vim.fn.writefile({ "deadbeef" }, main_marker) == 0)
    local isolated = pr.inspect_sync_base(wt_ws.id, { base_ref = "main" })
    helpers.rm_rf(main_marker)
    assert(isolated.ok == true)
    assert(isolated.active_operation == nil)
  end)
end)

test("inspect_sync_base avoids per-marker git-path spawns", function()
  helpers.with_workspace(
    { prefix = "pr-lc-sync-spawns", skip_git_cache_refresh = true },
    function(ctx)
      local pr = require("pide.pr")
      attach_bare_origin(ctx.repo, ctx.run_dir)
      helpers.git(ctx.repo, "checkout", "-b", "feat/sync-spawns")
      commit_file(ctx.repo, "s.lua", { "return 1" }, "feat: spawns")
      helpers.git(ctx.repo, "push", "-u", "origin", "feat/sync-spawns")

      local tracker = helpers.track_git_spawns(ctx)
      local info = pr.inspect_sync_base(ctx.ws.id)
      tracker.stop()

      local git_path_spawns = 0
      for _, cmd in ipairs(tracker.cmds) do
        if vim.tbl_contains(cmd, "--git-path") then
          git_path_spawns = git_path_spawns + 1
        end
      end

      assert(info.ok == true)
      assert(info.active_operation == nil)
      assert(git_path_spawns == 0)
      assert(
        tracker.count() <= 7,
        "expected <= 7 git spawns in inspect_sync_base, got " .. tostring(tracker.count())
      )
    end
  )
end)

for _, t in ipairs(tests) do
  local ok, err = pcall(t.fn)
  if not ok then
    io.stderr:write(string.format("FAIL: %s\n%s\n", t.name, tostring(err)))
    vim.cmd("cquit 1")
  end
  print("PASS: " .. t.name)
end

print(string.format("pr lifecycle tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
