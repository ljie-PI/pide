local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

local function list_contains(list, target)
  for _, item in ipairs(list or {}) do
    if item == target then
      return true
    end
  end
  return false
end

local function ok_gh_runner(calls)
  return function(args)
    if calls then
      table.insert(calls, table.concat(args, " "))
    end
    if args[1] == "auth" and args[2] == "status" then
      return { ok = true, code = 0, stdout = "Logged in to github.com", stderr = "" }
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
    return { ok = false, code = 1, stdout = "", stderr = "unexpected gh call" }
  end
end

local function attach_bare_origin(repo, run_dir)
  local bare = run_dir .. "/origin.git"
  assert(vim.fn.mkdir(bare, "p") == 1, "failed to create bare remote")
  helpers.git(bare, "init", "--bare")
  helpers.git(repo, "remote", "add", "origin", bare)
  helpers.git(repo, "push", "-u", "origin", "main")
  return bare
end

test("preflight passes on clean pushed branch ahead of base", function()
  helpers.with_workspace({ prefix = "pr-clean" }, function(ctx)
    local pr = require("pide.pr")
    local gh_calls = {}
    pr.set_gh_runner(ok_gh_runner(gh_calls))

    attach_bare_origin(ctx.repo, ctx.run_dir)
    helpers.git(ctx.repo, "checkout", "-b", "feat/clean")
    vim.fn.writefile({ "local a = 10", "return a" }, ctx.repo .. "/app.lua")
    helpers.git(ctx.repo, "add", "app.lua")
    helpers.git(ctx.repo, "commit", "-m", "feat: update app value")
    helpers.git(ctx.repo, "push", "-u", "origin", "feat/clean")

    local pf = pr.preflight(ctx.ws.id)
    assert(pf.ok == true, "expected clean pushed branch to pass: " .. vim.inspect(pf))
    assert(#pf.blockers == 0)
    assert(#pf.warnings == 0)
    assert(pf.branch == "feat/clean")
    assert(pf.upstream == "origin/feat/clean")
    assert(pf.base_ref == "origin/main")
    assert(pf.head_ref == helpers.git(ctx.repo, "rev-parse", "HEAD"))
    assert(pf.dirty == false)
    assert(pf.unpushed == false)
    assert(pf.has_conflicts == false)
    assert(pf.ahead == 1 and pf.behind == 0)
    assert(pf.repo and pf.repo.nameWithOwner == "pide-test/demo")
    assert(#gh_calls == 2)
  end)
end)

test("preflight detects dirty tree and zero commits ahead", function()
  helpers.with_workspace({ prefix = "pr-dirty" }, function(ctx)
    local pr = require("pide.pr")
    pr.set_gh_runner(ok_gh_runner())

    helpers.git(ctx.repo, "checkout", "-b", "feat/empty-dirty")
    vim.fn.writefile({ "-- uncommitted change" }, ctx.repo .. "/app.lua")

    local pf = pr.preflight(ctx.ws.id, { base_ref = "main" })
    assert(pf.ok == false)
    assert(pf.dirty == true)
    assert(pf.ahead == 0)
    assert(list_contains(pf.blockers, "dirty_tree"), "must block dirty_tree")
    assert(list_contains(pf.blockers, "no_commits_ahead"), "must block no_commits_ahead")
  end)
end)

test("preflight detects unpushed branch without upstream and unpushed local commits", function()
  helpers.with_workspace({ prefix = "pr-unpushed" }, function(ctx)
    local pr = require("pide.pr")
    pr.set_gh_runner(ok_gh_runner())

    helpers.git(ctx.repo, "checkout", "-b", "feat/local-only")
    vim.fn.writefile({ "local x = 1", "return x" }, ctx.repo .. "/extra.lua")
    helpers.git(ctx.repo, "add", "extra.lua")
    helpers.git(ctx.repo, "commit", "-m", "feat: add extra module")

    local pf_no_up = pr.preflight(ctx.ws.id, { base_ref = "main" })
    assert(
      pf_no_up.ok == true,
      "no upstream is a warning, not a blocker: " .. vim.inspect(pf_no_up)
    )
    assert(pf_no_up.upstream == nil)
    assert(pf_no_up.unpushed == true)
    assert(list_contains(pf_no_up.warnings, "no_upstream"))

    attach_bare_origin(ctx.repo, ctx.run_dir)
    helpers.git(ctx.repo, "push", "-u", "origin", "feat/local-only")
    vim.fn.writefile({ "local x = 2", "return x" }, ctx.repo .. "/extra.lua")
    helpers.git(ctx.repo, "add", "extra.lua")
    helpers.git(ctx.repo, "commit", "-m", "feat: second local commit")

    local pf_ahead_up = pr.preflight(ctx.ws.id, { base_ref = "origin/main" })
    assert(pf_ahead_up.ok == true)
    assert(pf_ahead_up.upstream == "origin/feat/local-only")
    assert(pf_ahead_up.unpushed == true)
    assert(list_contains(pf_ahead_up.warnings, "unpushed_commits"))
  end)
end)

test("preflight detects base merge conflict", function()
  helpers.with_workspace({ prefix = "pr-conflict" }, function(ctx)
    local pr = require("pide.pr")
    pr.set_gh_runner(ok_gh_runner())

    helpers.git(ctx.repo, "checkout", "-b", "feat/conflict")
    vim.fn.writefile({ "local a = 100", "return a" }, ctx.repo .. "/app.lua")
    helpers.git(ctx.repo, "add", "app.lua")
    helpers.git(ctx.repo, "commit", "-m", "feat: conflicting app edit")

    helpers.git(ctx.repo, "checkout", "main")
    vim.fn.writefile({ "local a = 999", "return a" }, ctx.repo .. "/app.lua")
    helpers.git(ctx.repo, "add", "app.lua")
    helpers.git(ctx.repo, "commit", "-m", "main: divergent app edit")

    helpers.git(ctx.repo, "checkout", "feat/conflict")
    local pf = pr.preflight(ctx.ws.id, { base_ref = "main" })
    assert(pf.ok == false)
    assert(pf.has_conflicts == true)
    assert(pf.ahead == 1 and pf.behind == 1)
    assert(list_contains(pf.blockers, "base_conflict"), "must report base_conflict blocker")
    assert(
      not list_contains(pf.warnings, "base_behind"),
      "must not warn base_behind when base_conflict is present"
    )
  end)
end)

test("preflight warns base_behind when base advances without conflicts", function()
  helpers.with_workspace({ prefix = "pr-behind-clean" }, function(ctx)
    local pr = require("pide.pr")
    pr.set_gh_runner(ok_gh_runner())

    helpers.git(ctx.repo, "checkout", "-b", "feat/clean-behind")
    vim.fn.writefile({ "return 'branch'" }, ctx.repo .. "/branch_only.lua")
    helpers.git(ctx.repo, "add", "branch_only.lua")
    helpers.git(ctx.repo, "commit", "-m", "feat: add branch_only")

    helpers.git(ctx.repo, "checkout", "main")
    vim.fn.writefile({ "return 'base'" }, ctx.repo .. "/base_only.lua")
    helpers.git(ctx.repo, "add", "base_only.lua")
    helpers.git(ctx.repo, "commit", "-m", "main: add base_only")

    helpers.git(ctx.repo, "checkout", "feat/clean-behind")
    local pf = pr.preflight(ctx.ws.id, { base_ref = "main" })
    assert(pf.ok == true, "clean behind branch should pass preflight: " .. vim.inspect(pf))
    assert(pf.has_conflicts == false)
    assert(pf.ahead == 1 and pf.behind == 1)
    assert(list_contains(pf.warnings, "base_behind"), "must warn base_behind")
    assert(not list_contains(pf.blockers, "base_conflict"))
  end)
end)

local function commit_feature_file(repo, branch, filename, content, message)
  helpers.git(repo, "checkout", "-b", branch)
  vim.fn.writefile(content, repo .. "/" .. filename)
  helpers.git(repo, "add", filename)
  helpers.git(repo, "commit", "-m", message)
end

test("preflight blocks on gh auth failure", function()
  helpers.with_workspace({ prefix = "pr-gh-auth" }, function(ctx)
    local pr = require("pide.pr")
    commit_feature_file(ctx.repo, "feat/gh-auth", "feature.lua", { "return 42" }, "feat: add")

    pr.set_gh_runner(function(args)
      if args[1] == "auth" then
        return { ok = false, code = 1, stderr = "You are not logged into any GitHub hosts." }
      end
      return { ok = true, code = 0, stdout = "" }
    end)

    local pf = pr.preflight(ctx.ws.id, { base_ref = "main" })
    assert(pf.ok == false and list_contains(pf.blockers, "gh_auth"))
  end)
end)

test("preflight blocks when gh CLI is unavailable", function()
  helpers.with_workspace({ prefix = "pr-gh-missing" }, function(ctx)
    local pr = require("pide.pr")
    commit_feature_file(ctx.repo, "feat/gh-missing", "feature.lua", { "return 42" }, "feat: add")

    pr.set_gh_runner(function()
      return { ok = false, code = 127, not_found = true, error = "gh executable not found" }
    end)

    local pf = pr.preflight(ctx.ws.id, { base_ref = "main" })
    assert(pf.ok == false and list_contains(pf.blockers, "gh_unavailable"))
  end)
end)

test("preflight blocks on gh repo view failure", function()
  helpers.with_workspace({ prefix = "pr-gh-repo" }, function(ctx)
    local pr = require("pide.pr")
    commit_feature_file(ctx.repo, "feat/gh-repo", "feature.lua", { "return 42" }, "feat: add")

    pr.set_gh_runner(function(args)
      if args[1] == "auth" then
        return { ok = true, code = 0, stdout = "ok" }
      end
      return { ok = false, code = 1, stderr = "no git remotes found" }
    end)

    local pf = pr.preflight(ctx.ws.id, { base_ref = "main" })
    assert(pf.ok == false and list_contains(pf.blockers, "gh_repo"))
  end)
end)

test(
  "compose discovers repo PR template in order, gathers diff evidence, and uses ephemeral runner",
  function()
    helpers.with_workspace({ prefix = "pr-compose" }, function(ctx)
      local pr = require("pide.pr")

      helpers.git(ctx.repo, "checkout", "-b", "feat/template")
      assert(vim.fn.mkdir(ctx.repo .. "/docs", "p") == 1)
      vim.fn.writefile(
        { "## Docs Template", "- [ ] Verified" },
        ctx.repo .. "/docs/pull_request_template.md"
      )
      vim.fn.writefile({ "local x = 7", "return x" }, ctx.repo .. "/module.lua")
      helpers.git(ctx.repo, "add", "docs/pull_request_template.md", "module.lua")
      helpers.git(ctx.repo, "commit", "-m", "feat: add module and docs PR template")

      local captured_prompt = nil
      local draft1, err1 = pr.compose(ctx.ws.id, {
        base_ref = "main",
        head_ref = "HEAD",
        extra_evidence = { "make test passed (20/20)" },
        ephemeral_runner = function(opts)
          captured_prompt = opts.prompt
          return {
            ok = true,
            text = table.concat({
              "TITLE: Add module with template support",
              "",
              "## Summary",
              "- Added `module.lua`.",
              "",
              "## Changes",
              "- `module.lua`",
              "",
              "## Testing",
              "- make test passed (20/20)",
              "",
              "## Merge Danger",
              "- Low risk.",
            }, "\n"),
          }
        end,
      })
      assert(draft1 and not err1, "compose failed: " .. tostring(err1))
      assert(draft1.source == "pi" and draft1.fallback == false)
      assert(draft1.template_path == "docs/pull_request_template.md")
      assert(draft1.title == "Add module with template support")
      assert(captured_prompt:find("## Docs Template", 1, true), "prompt must include PR template")
      assert(captured_prompt:find("module.lua", 1, true), "prompt must include ref diff file")
      assert(
        captured_prompt:find("make test passed (20/20)", 1, true),
        "prompt must include extra evidence"
      )
      assert(not draft1.body:find("UI Media", 1, true), "UI Media must be omitted without media")

      -- `.github/pull_request_template.md` takes precedence over `docs/pull_request_template.md`.
      assert(vim.fn.mkdir(ctx.repo .. "/.github", "p") == 1)
      vim.fn.writefile(
        { "## GitHub Template", "Primary template" },
        ctx.repo .. "/.github/pull_request_template.md"
      )
      local draft2 = assert(pr.compose(ctx.ws.id, {
        base_ref = "main",
        head_ref = "HEAD",
        ephemeral_runner = function(opts)
          captured_prompt = opts.prompt
          return { ok = true, text = "TITLE: Primary template PR\n\n## Summary\n- ok" }
        end,
      }))
      assert(draft2.template_path == ".github/pull_request_template.md")
      assert(captured_prompt:find("## GitHub Template", 1, true))
    end)
  end
)

test("compose uses merge_base scope so unrelated base commits do not pollute evidence", function()
  helpers.with_workspace({ prefix = "pr-merge-base" }, function(ctx)
    local pr = require("pide.pr")

    helpers.git(ctx.repo, "checkout", "-b", "feat/merge-base")
    vim.fn.writefile({ "return 'branch'" }, ctx.repo .. "/branch_change.lua")
    helpers.git(ctx.repo, "add", "branch_change.lua")
    helpers.git(ctx.repo, "commit", "-m", "feat: add branch change")

    helpers.git(ctx.repo, "checkout", "main")
    vim.fn.writefile({ "return 'base'" }, ctx.repo .. "/unrelated_base.lua")
    helpers.git(ctx.repo, "add", "unrelated_base.lua")
    helpers.git(ctx.repo, "commit", "-m", "main: unrelated base advance")

    helpers.git(ctx.repo, "checkout", "feat/merge-base")
    local captured_prompt = nil
    local draft = assert(pr.compose(ctx.ws.id, {
      base_ref = "main",
      head_ref = "HEAD",
      ephemeral_runner = function(opts)
        captured_prompt = opts.prompt
        return { ok = false, error = "use fallback" }
      end,
    }))

    assert(#draft.changed_files == 1, "must only include branch changed files")
    assert(draft.changed_files[1].path == "branch_change.lua")

    local evidence_text = table.concat(draft.evidence, "\n")
    assert(evidence_text:find("branch_change.lua", 1, true), "evidence must include branch file")
    assert(
      not evidence_text:find("unrelated_base.lua", 1, true),
      "evidence must exclude unrelated base commit file"
    )
    assert(
      not captured_prompt:find("unrelated_base.lua", 1, true),
      "prompt must exclude unrelated base commit file"
    )
    assert(
      not draft.body:find("unrelated_base.lua", 1, true),
      "body must exclude unrelated base commit file"
    )
  end)
end)

test("compose falls back deterministically on ephemeral error", function()
  helpers.with_workspace({ prefix = "pr-fallback" }, function(ctx)
    local pr = require("pide.pr")

    commit_feature_file(
      ctx.repo,
      "feat/fallback",
      "ui_feature.lua",
      { "return true" },
      "feat: add UI feature"
    )

    local draft = assert(pr.compose(ctx.ws.id, {
      base_ref = "main",
      head_ref = "HEAD",
      extra_evidence = "make check passed",
      ephemeral_runner = function()
        return { ok = false, reason = "timeout", error = "ephemeral timed out" }
      end,
    }))
    assert(draft.source == "fallback" and draft.fallback == true)
    assert(draft.fallback_reason == "ephemeral timed out")
    assert(draft.title == "feat: add UI feature")
    assert(draft.body:find("## Summary", 1, true))
    assert(draft.body:find("## Changes", 1, true))
    assert(draft.body:find("ui_feature.lua", 1, true))
    assert(draft.body:find("## Testing", 1, true))
    assert(draft.body:find("make check passed", 1, true))
    assert(draft.body:find("## Merge Danger", 1, true))
  end)
end)

test("compose gates UI Media section on non-empty repo-relative media", function()
  helpers.with_workspace({ prefix = "pr-media" }, function(ctx)
    local pr = require("pide.pr")

    helpers.git(ctx.repo, "checkout", "-b", "feat/media")
    assert(vim.fn.mkdir(ctx.repo .. "/assets", "p") == 1)
    vim.fn.writefile({ "fake-png" }, ctx.repo .. "/assets/preview.png")
    vim.fn.writefile({ "return true" }, ctx.repo .. "/ui_feature.lua")
    helpers.git(ctx.repo, "add", "assets/preview.png", "ui_feature.lua")
    helpers.git(ctx.repo, "commit", "-m", "feat: add UI media")

    local runner = function()
      return { ok = true, text = "TITLE: Media PR\n\n## Summary\n- updated UI" }
    end

    local no_media = assert(pr.compose(ctx.ws.id, {
      base_ref = "main",
      head_ref = "HEAD",
      ephemeral_runner = runner,
    }))
    assert(#no_media.media == 0)
    assert(not no_media.body:find("## UI Media", 1, true), "empty media must omit UI Media")

    local with_media = assert(pr.compose(ctx.ws.id, {
      base_ref = "main",
      head_ref = "HEAD",
      media = { ctx.repo .. "/assets/preview.png", "/outside/escape.png" },
      ephemeral_runner = runner,
    }))
    assert(#with_media.media == 1 and with_media.media[1] == "assets/preview.png")
    assert(with_media.body:find("## UI Media", 1, true), "non-empty media must include UI Media")
    assert(with_media.body:find("assets/preview.png", 1, true))
    assert(not with_media.body:find("escape.png", 1, true))
  end)
end)

test("submit rejects unauthorized calls without invoking gh", function()
  helpers.with_workspace({ prefix = "pr-submit-auth" }, function(ctx)
    local pr = require("pide.pr")

    local gh_invocations = 0
    pr.set_gh_runner(function()
      gh_invocations = gh_invocations + 1
      return { ok = true, code = 0, stdout = "" }
    end)

    local r1, e1 = pr.submit(ctx.ws.id, { title = "T", body = "B", authorized = false })
    assert(r1.error == "pr_submit_unauthorized" and e1 == "pr_submit_unauthorized")
    local r2, e2 = pr.submit(ctx.ws.id, { title = "T", body = "B" })
    assert(r2.error == "pr_submit_unauthorized" and e2 == "pr_submit_unauthorized")
    local r3, e3 = pr.submit(ctx.ws.id, nil)
    assert(r3.error == "pr_submit_unauthorized" and e3 == "pr_submit_unauthorized")
    assert(gh_invocations == 0, "unauthorized submit must never invoke gh or push")

    local r4, e4 = pr.submit(ctx.ws.id, { title = "T", body = "B", authorized = true })
    assert(r4.error == "pr_submit_not_implemented" and e4 == "pr_submit_not_implemented")
    assert(gh_invocations == 0)
  end)
end)

test("L4 entry points wire PidePrCreate command and Create PR menu item", function()
  local menus = require("pide.menus")

  local cmds = vim.api.nvim_get_commands({})
  assert(cmds.PidePrCreate ~= nil, ":PidePrCreate command must be registered")

  local found_menu = false
  for _, item in ipairs(menus.list_items()) do
    if item.id == "create_pr" and item.label == "Create PR" and item.group == "pr" then
      found_menu = true
    end
  end
  assert(found_menu, '"Create PR" menu item must be registered in menus')
end)

for _, t in ipairs(tests) do
  local ok, err = pcall(t.fn)
  if not ok then
    io.stderr:write(string.format("FAIL: %s\n%s\n", t.name, tostring(err)))
    vim.cmd("cquit 1")
  end
  print("PASS: " .. t.name)
end

print(string.format("pr tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
