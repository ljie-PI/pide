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

local function flag_value(args, flag)
  for i = 1, #(args or {}) - 1 do
    if args[i] == flag then
      return args[i + 1]
    end
  end
  return nil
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

local function build_live_confirmation(pr, ws_id, opts)
  local pf = pr.preflight(ws_id, { base_ref = opts.base_ref, remote = opts.remote })
  return pr.build_confirmation(pf, {
    title = opts.title,
    body = opts.body,
    draft = opts.draft == true,
  }),
    pf
end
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

test("submit rejects unauthorized calls without invoking gh or push", function()
  helpers.with_workspace({ prefix = "pr-submit-auth" }, function(ctx)
    local pr = require("pide.pr")

    local gh_invocations = 0
    local push_invocations = 0
    pr.set_gh_runner(function()
      gh_invocations = gh_invocations + 1
      return { ok = true, code = 0, stdout = "" }
    end)
    pr.set_push_runner(function()
      push_invocations = push_invocations + 1
      return { ok = true, code = 0, stdout = "" }
    end)

    local r1, e1 = pr.submit(ctx.ws.id, { title = "T", body = "B", authorized = false })
    assert(r1.error == "pr_submit_unauthorized" and e1 == "pr_submit_unauthorized")
    local r2, e2 = pr.submit(ctx.ws.id, { title = "T", body = "B" })
    assert(r2.error == "pr_submit_unauthorized" and e2 == "pr_submit_unauthorized")
    local r3, e3 = pr.submit(ctx.ws.id, nil)
    assert(r3.error == "pr_submit_unauthorized" and e3 == "pr_submit_unauthorized")
    local r4, e4 = pr.submit(ctx.ws.id, { title = "T", body = "B", authorized = "yes" })
    assert(r4.error == "pr_submit_unauthorized" and e4 == "pr_submit_unauthorized")
    assert(gh_invocations == 0, "unauthorized submit must never invoke gh")
    assert(push_invocations == 0, "unauthorized submit must never invoke git push")
  end)
end)

local function open_preview(pr, ws_id)
  local created, err = pr.create(ws_id, {
    base_ref = "main",
    silent = true,
    ephemeral_runner = function()
      return {
        ok = true,
        text = "TITLE: Initial PR\n\n## Summary\n- initial",
      }
    end,
  })
  assert(created and created.preview and not err, "preview create failed: " .. tostring(err))
  return created.preview
end

test("preview float edits title and body in scratch buffer", function()
  helpers.with_workspace({ prefix = "pr-preview-edit" }, function(ctx)
    local pr = require("pide.pr")
    pr.set_gh_runner(ok_gh_runner())

    commit_feature_file(ctx.repo, "feat/preview-edit", "view.lua", { "return 1" }, "feat: preview")
    local preview = open_preview(pr, ctx.ws.id)
    assert(pr.current_preview() == preview)

    vim.api.nvim_buf_set_lines(preview.buf, 0, -1, false, {
      "Title: Edited PR Title",
      "",
      "## Summary",
      "- custom manual edit",
    })
    local st = preview.get_state()
    assert(st.title == "Edited PR Title")
    assert(st.body:find("custom manual edit", 1, true))
    assert(not st.body:find("## UI Media", 1, true), "UI Media must be omitted when empty")
    assert(st.draft == false)

    preview.close({ restore_focus = false })
    assert(pr.current_preview() == nil)
  end)
end)

test("preview float discovers workspace images and syncs UI Media via picker", function()
  helpers.with_workspace({ prefix = "pr-preview-media" }, function(ctx)
    local pr = require("pide.pr")
    pr.set_gh_runner(ok_gh_runner())

    helpers.git(ctx.repo, "checkout", "-b", "feat/preview-media")
    assert(vim.fn.mkdir(ctx.repo .. "/assets", "p") == 1)
    vim.fn.writefile({ "return 1" }, ctx.repo .. "/view.lua")
    vim.fn.writefile({ "png" }, ctx.repo .. "/assets/screen.png")
    vim.fn.writefile({ "webp" }, ctx.repo .. "/assets/demo.webp")
    helpers.git(ctx.repo, "add", "view.lua", "assets/screen.png", "assets/demo.webp")
    helpers.git(ctx.repo, "commit", "-m", "feat: preview media")
    vim.fn.writefile({ "ignored" }, ctx.repo .. "/.git/secret.png")
    vim.fn.writefile({ "ignored" }, ctx.repo .. "/.pide/internal.png")

    local preview = open_preview(pr, ctx.ws.id)
    local images = preview.discover_images()
    assert(
      #images == 2 and images[1] == "assets/demo.webp" and images[2] == "assets/screen.png",
      "must discover only workspace images outside .git/.pide: " .. vim.inspect(images)
    )

    vim.api.nvim_buf_set_lines(preview.buf, 0, -1, false, {
      "Title: Edited PR Title",
      "",
      "## Summary",
      "- custom manual edit",
    })

    local picker = assert(preview.open_media_picker())
    picker.confirm()
    local st1 = preview.get_state()
    assert(#st1.media == 1 and st1.media[1] == "assets/demo.webp")
    assert(st1.title == "Edited PR Title", "media sync must preserve edited title")
    assert(st1.body:find("custom manual edit", 1, true), "media sync must preserve edited body")
    assert(st1.body:find("## UI Media", 1, true), "UI Media section must be added")
    assert(st1.body:find("assets/demo.webp", 1, true))

    local bad, bad_err = preview.toggle_media("/outside/escape.png")
    assert(bad == nil and bad_err ~= nil)
    assert(preview.toggle_media("assets/demo.webp"))
    local st2 = preview.get_state()
    assert(#st2.media == 0)
    assert(not st2.body:find("## UI Media", 1, true), "empty media must remove UI Media section")

    preview.close({ restore_focus = false })
  end)
end)

test("preview float toggles draft and ready mode", function()
  helpers.with_workspace({ prefix = "pr-preview-draft" }, function(ctx)
    local pr = require("pide.pr")
    pr.set_gh_runner(ok_gh_runner())

    commit_feature_file(ctx.repo, "feat/preview-draft", "view.lua", { "return 1" }, "feat: draft")
    local preview = open_preview(pr, ctx.ws.id)
    assert(preview.get_state().draft == false)
    assert(preview.toggle_draft() == true and preview.get_state().draft == true)
    assert(preview.toggle_draft() == false and preview.get_state().draft == false)
    preview.close({ restore_focus = false })
  end)
end)

test(
  "create requires explicit authorization confirmation before pushing and creating PR",
  function()
    helpers.with_workspace({ prefix = "pr-auth-flow" }, function(ctx)
      local pr = require("pide.pr")
      local push_calls = {}
      local pr_create_args = nil

      pr.set_push_runner(function(args)
        table.insert(push_calls, args)
        return { ok = true, code = 0, stdout = "pushed" }
      end)
      pr.set_gh_runner(function(args)
        if args[1] == "pr" and args[2] == "create" then
          pr_create_args = args
          return {
            ok = true,
            code = 0,
            stdout = "https://github.com/pide-test/demo/pull/42\n",
            stderr = "",
          }
        end
        return ok_gh_runner()(args)
      end)

      commit_feature_file(ctx.repo, "feat/auth-flow", "auth.lua", { "return 1" }, "feat: auth flow")
      local head_sha = helpers.git(ctx.repo, "rev-parse", "HEAD")

      local submitted_res = nil
      local created = assert(pr.create(ctx.ws.id, {
        base_ref = "main",
        draft = true,
        silent = true,
        ephemeral_runner = function()
          return { ok = true, text = "TITLE: Auth Flow PR\n\n## Summary\n- gated push" }
        end,
        on_submit = function(res)
          submitted_res = res
        end,
      }))
      local preview = created.preview

      local auth_cancel = assert(preview.request_submit())
      local auth_text =
        table.concat(vim.api.nvim_buf_get_lines(auth_cancel.buf, 0, -1, false), "\n")
      assert(
        auth_text:find(
          "git push origin " .. head_sha:sub(1, 7) .. ":refs/heads/feat/auth-flow",
          1,
          true
        )
      )
      assert(auth_text:find("Base: main", 1, true))
      assert(auth_text:find("--draft", 1, true))
      auth_cancel.confirm() -- default selection is Cancel
      assert(#push_calls == 0 and pr_create_args == nil and submitted_res == nil)
      assert(preview.is_open(), "canceling authorization must keep preview open")

      local auth_confirm = assert(preview.request_submit())
      auth_confirm.move(1)
      auth_confirm.confirm()
      assert(not preview.is_open())
      assert(#push_calls == 1)
      assert(
        table.concat(push_calls[1], " ")
          == ("push origin " .. head_sha .. ":refs/heads/feat/auth-flow")
      )
      assert(pr_create_args ~= nil and list_contains(pr_create_args, "--draft"))
      assert(submitted_res and submitted_res.outcome == "created")
      assert(submitted_res.url == "https://github.com/pide-test/demo/pull/42")
      assert(submitted_res.draft == true and submitted_res.pushed == true)
    end)
  end
)

test("submit pushes unpushed branch and creates draft PR via mock gh", function()
  helpers.with_workspace({ prefix = "pr-submit-draft" }, function(ctx)
    local pr = require("pide.pr")
    local push_calls = {}
    local gh_create_args = nil

    pr.set_push_runner(function(args)
      table.insert(push_calls, args)
      return { ok = true, code = 0, stdout = "" }
    end)
    pr.set_gh_runner(function(args)
      if args[1] == "pr" and args[2] == "create" then
        gh_create_args = args
        return {
          ok = true,
          code = 0,
          stdout = "https://github.com/pide-test/demo/pull/1\n",
          stderr = "",
        }
      end
      return ok_gh_runner()(args)
    end)

    commit_feature_file(ctx.repo, "feat/submit", "submit.lua", { "return 1" }, "feat: submit")
    local head_sha = helpers.git(ctx.repo, "rev-parse", "HEAD")
    local confirmation = build_live_confirmation(pr, ctx.ws.id, {
      title = "Draft PR",
      body = "## Summary\n- draft",
      base_ref = "main",
      draft = true,
    })

    local r_draft, e_draft = pr.submit(ctx.ws.id, {
      title = "Draft PR",
      body = "## Summary\n- draft",
      base_ref = "main",
      draft = true,
      authorized = true,
      confirmation = confirmation,
    })
    assert(not e_draft, "draft submit failed: " .. tostring(e_draft))
    assert(r_draft.outcome == "created")
    assert(r_draft.url == "https://github.com/pide-test/demo/pull/1")
    assert(r_draft.draft == true and r_draft.pushed == true)
    assert(
      #push_calls == 1
        and table.concat(push_calls[1], " ")
          == ("push origin " .. head_sha .. ":refs/heads/feat/submit")
    )
    assert(list_contains(gh_create_args, "--draft"))
    assert(flag_value(gh_create_args, "--base") == "main")
    assert(flag_value(gh_create_args, "--head") == "feat/submit")
  end)
end)

test("submit skips push for already-pushed branch and creates ready PR via mock gh", function()
  helpers.with_workspace({ prefix = "pr-submit-ready" }, function(ctx)
    local pr = require("pide.pr")
    local push_calls = {}
    local gh_create_args = nil

    pr.set_push_runner(function(args)
      table.insert(push_calls, args)
      return { ok = true, code = 0, stdout = "" }
    end)
    pr.set_gh_runner(function(args)
      if args[1] == "pr" and args[2] == "create" then
        gh_create_args = args
        return {
          ok = true,
          code = 0,
          stdout = "https://github.com/pide-test/demo/pull/2\n",
          stderr = "",
        }
      end
      return ok_gh_runner()(args)
    end)

    attach_bare_origin(ctx.repo, ctx.run_dir)
    commit_feature_file(ctx.repo, "feat/submit", "submit.lua", { "return 1" }, "feat: submit")
    helpers.git(ctx.repo, "push", "-u", "origin", "feat/submit")

    local confirmation = build_live_confirmation(pr, ctx.ws.id, {
      title = "Ready PR",
      body = "## Summary\n- ready",
      draft = false,
    })

    local r_ready, e_ready = pr.submit(ctx.ws.id, {
      title = "Ready PR",
      body = "## Summary\n- ready",
      draft = false,
      authorized = true,
      confirmation = confirmation,
    })
    assert(not e_ready, "ready submit failed: " .. tostring(e_ready))
    assert(r_ready.outcome == "created")
    assert(r_ready.url == "https://github.com/pide-test/demo/pull/2")
    assert(r_ready.draft == false and r_ready.pushed == false)
    assert(#push_calls == 0, "already-pushed branch must not push again")
    assert(not list_contains(gh_create_args, "--draft"))
    assert(flag_value(gh_create_args, "--base") == "main")
  end)
end)

test("submit normalizes origin/main base branch for non-origin fork remote", function()
  helpers.with_workspace({ prefix = "pr-fork-origin-base" }, function(ctx)
    local pr = require("pide.pr")
    local push_calls = {}
    local gh_create_args = nil

    pr.set_push_runner(function(args)
      table.insert(push_calls, args)
      return { ok = true, code = 0, stdout = "" }
    end)
    pr.set_gh_runner(function(args)
      if args[1] == "pr" and args[2] == "create" then
        gh_create_args = args
        return { ok = false, code = 1, stdout = "", stderr = "create failed" }
      end
      return ok_gh_runner()(args)
    end)

    attach_bare_origin(ctx.repo, ctx.run_dir)
    helpers.git(ctx.repo, "remote", "add", "fork", "https://github.com/contributor/demo-repo.git")
    commit_feature_file(ctx.repo, "feat/fork-pr", "fork.lua", { "return 'fork'" }, "feat: fork")
    local head_sha = helpers.git(ctx.repo, "rev-parse", "HEAD")

    local confirmation = build_live_confirmation(pr, ctx.ws.id, {
      title = "Fork PR",
      body = "## Summary\n- fork",
      remote = "fork",
      base_ref = "origin/main",
    })

    local res, err = pr.submit(ctx.ws.id, {
      title = "Fork PR",
      body = "## Summary\n- fork",
      remote = "fork",
      base_ref = "origin/main",
      authorized = true,
      confirmation = confirmation,
    })
    assert(err ~= nil and res.error ~= nil)
    assert(
      res.outcome == "create_failed"
        and res.pushed == true
        and res.requires_repreview == true
        and res.side_effect_notice ~= nil
    )
    local expected_fork_push = "push https://github.com/contributor/demo-repo.git "
      .. head_sha
      .. ":refs/heads/feat/fork-pr"
    assert(#push_calls == 1 and table.concat(push_calls[1], " ") == expected_fork_push)
    assert(flag_value(gh_create_args, "--base") == "main")
    assert(
      res.compare_url
        == "https://github.com/contributor/demo-repo/compare/main...feat/fork-pr?expand=1",
      "unexpected fork compare_url: " .. tostring(res.compare_url)
    )
  end)
end)

test("submit strips configured non-origin remote prefix from base_ref", function()
  helpers.with_workspace({ prefix = "pr-upstream-base" }, function(ctx)
    local pr = require("pide.pr")
    local gh_create_args = nil

    pr.set_push_runner(function()
      return { ok = true, code = 0, stdout = "" }
    end)
    pr.set_gh_runner(function(args)
      if args[1] == "pr" and args[2] == "create" then
        gh_create_args = args
        return { ok = true, code = 0, stdout = "https://github.com/pide-test/demo/pull/7\n" }
      end
      return ok_gh_runner()(args)
    end)

    local upstream = ctx.run_dir .. "/upstream.git"
    assert(vim.fn.mkdir(upstream, "p") == 1)
    helpers.git(upstream, "init", "--bare")
    helpers.git(ctx.repo, "remote", "add", "upstream", upstream)
    helpers.git(ctx.repo, "push", "upstream", "main")
    helpers.git(ctx.repo, "remote", "add", "fork", "https://github.com/contributor/demo-repo.git")
    commit_feature_file(
      ctx.repo,
      "feat/upstream-base",
      "upstream.lua",
      { "return 'up'" },
      "feat: upstream"
    )

    local confirmation = build_live_confirmation(pr, ctx.ws.id, {
      title = "Upstream Base PR",
      body = "## Summary\n- upstream",
      remote = "fork",
      base_ref = "upstream/main",
    })

    local res, err = pr.submit(ctx.ws.id, {
      title = "Upstream Base PR",
      body = "## Summary\n- upstream",
      remote = "fork",
      base_ref = "upstream/main",
      authorized = true,
      confirmation = confirmation,
    })
    assert(not err and res.url == "https://github.com/pide-test/demo/pull/7")
    assert(flag_value(gh_create_args, "--base") == "main")
  end)
end)

test("submit returns compare_url fallback on gh pr create failure for SSH remote", function()
  helpers.with_workspace({ prefix = "pr-compare-ssh" }, function(ctx)
    local pr = require("pide.pr")
    pr.set_push_runner(function()
      return { ok = true, code = 0, stdout = "" }
    end)
    pr.set_gh_runner(function(args)
      if args[1] == "pr" and args[2] == "create" then
        return {
          ok = false,
          code = 1,
          stdout = "",
          stderr = "GraphQL: pull request create failed",
        }
      end
      return ok_gh_runner()(args)
    end)

    helpers.git(ctx.repo, "remote", "add", "origin", "git@github.com:octo-org/demo-repo.git")
    commit_feature_file(
      ctx.repo,
      "feat/compare-ssh",
      "ssh.lua",
      { "return 'ssh'" },
      "feat: ssh compare"
    )

    local confirmation = build_live_confirmation(pr, ctx.ws.id, {
      title = "SSH Fallback PR",
      body = "## Summary\n- ssh",
      base_ref = "main",
    })

    local res, err = pr.submit(ctx.ws.id, {
      title = "SSH Fallback PR",
      body = "## Summary\n- ssh",
      base_ref = "main",
      authorized = true,
      confirmation = confirmation,
    })
    assert(err ~= nil and res.error ~= nil)
    assert(res.outcome == "create_failed" and res.pushed == true)
    assert(res.url == nil)
    assert(
      res.compare_url
        == "https://github.com/octo-org/demo-repo/compare/main...feat/compare-ssh?expand=1",
      "unexpected SSH compare_url: " .. tostring(res.compare_url)
    )
  end)
end)

test("submit returns compare_url fallback on gh pr create failure for HTTPS remote", function()
  helpers.with_workspace({ prefix = "pr-compare-https" }, function(ctx)
    local pr = require("pide.pr")
    pr.set_push_runner(function()
      return { ok = true, code = 0, stdout = "" }
    end)
    pr.set_gh_runner(function(args)
      if args[1] == "pr" and args[2] == "create" then
        return { ok = false, code = 1, stdout = "", stderr = "HTTP 500" }
      end
      return ok_gh_runner()(args)
    end)

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/octo-org/demo-repo.git")
    commit_feature_file(
      ctx.repo,
      "feat/compare-https",
      "https.lua",
      { "return 'https'" },
      "feat: https compare"
    )

    local confirmation = build_live_confirmation(pr, ctx.ws.id, {
      title = "HTTPS Fallback PR",
      body = "## Summary\n- https",
      base_ref = "main",
    })

    local res, err = pr.submit(ctx.ws.id, {
      title = "HTTPS Fallback PR",
      body = "## Summary\n- https",
      base_ref = "main",
      authorized = true,
      confirmation = confirmation,
    })
    assert(err ~= nil and res.error ~= nil)
    assert(res.outcome == "create_failed" and res.pushed == true)
    assert(res.url == nil)
    assert(
      res.compare_url
        == "https://github.com/octo-org/demo-repo/compare/main...feat/compare-https?expand=1",
      "unexpected HTTPS compare_url: " .. tostring(res.compare_url)
    )
  end)
end)

test("submit returns structured error and compare_url when git push fails", function()
  helpers.with_workspace({ prefix = "pr-push-fail" }, function(ctx)
    local pr = require("pide.pr")
    local rec = helpers.make_recording_pr_runners({
      push_handler = function()
        return { ok = false, code = 1, stdout = "", stderr = "rejected (non-fast-forward)" }
      end,
    })

    pr.set_push_runner(rec.push_runner)
    pr.set_gh_runner(rec.gh_runner)
    pr.set_remote_head_runner(rec.remote_head_runner)

    helpers.git(ctx.repo, "remote", "add", "origin", "git@github.com:octo-org/demo-repo.git")
    commit_feature_file(
      ctx.repo,
      "feat/push-fail",
      "fail.lua",
      { "return false" },
      "feat: push fail"
    )
    local expected_head = helpers.git(ctx.repo, "rev-parse", "HEAD")
    local confirmation = build_live_confirmation(pr, ctx.ws.id, {
      title = "Push Fail PR",
      body = "## Summary\n- fail",
      base_ref = "main",
    })

    local res, err = pr.submit(ctx.ws.id, {
      title = "Push Fail PR",
      body = "## Summary\n- fail",
      base_ref = "main",
      authorized = true,
      confirmation = confirmation,
    })
    assert(rec.counts.pr_create == 0, "gh pr create must not run after failed push")
    assert(rec.counts.remote_head == 0, "remote head check must not run after failed push")
    assert(rec.counts.push == 1, "expected exactly 1 recorded push call")
    local push_rec = nil
    for _, item in ipairs(rec.records) do
      if item.kind == "push" then
        push_rec = item
      end
    end
    local util = require("pide.util")
    assert(
      push_rec
        and push_rec.head_sha == expected_head
        and util.path_eq(util.normalize_path(push_rec.cwd), util.normalize_path(ctx.repo)),
      string.format(
        "unexpected push record: head=%s expected=%s cwd=%s repo=%s",
        tostring(push_rec and push_rec.head_sha),
        tostring(expected_head),
        tostring(push_rec and push_rec.cwd),
        tostring(ctx.repo)
      )
    )
    assert(err ~= nil and res.error:find("non%-fast%-forward"))
    assert(res.outcome == "push_failed" and res.pushed == false)
    assert(res.preserved_draft and res.preserved_draft.title == "Push Fail PR")
    assert(
      res.compare_url
        == "https://github.com/octo-org/demo-repo/compare/main...feat/push-fail?expand=1",
      "push failure should include compare_url when determinable: " .. tostring(res.compare_url)
    )
  end)
end)

test("submit requires both authorized flag and complete confirmation snapshot", function()
  helpers.with_workspace({ prefix = "pr-confirm-gate" }, function(ctx)
    local pr = require("pide.pr")
    local rec = helpers.make_recording_pr_runners()
    pr.set_gh_runner(rec.gh_runner)
    pr.set_push_runner(rec.push_runner)
    pr.set_remote_head_runner(rec.remote_head_runner)

    commit_feature_file(ctx.repo, "feat/confirm-gate", "gate.lua", { "return 1" }, "feat: gate")

    local missing_res, missing_err = pr.submit(ctx.ws.id, {
      title = "Need Confirmation",
      body = "## Summary\n- keep draft",
      base_ref = "main",
      authorized = true,
    })
    assert(missing_err == "missing_confirmation" and missing_res.outcome == "confirmation_missing")
    assert(missing_res.requires_repreview == true)
    assert(missing_res.preserved_draft and missing_res.preserved_draft.title == "Need Confirmation")
    assert(rec.counts.gh == 0 and rec.counts.push == 0 and rec.counts.pr_create == 0)

    local confirmation = build_live_confirmation(pr, ctx.ws.id, {
      title = "Need Auth",
      body = "## Summary\n- body",
      base_ref = "main",
    })
    local gh_before = rec.counts.gh
    local unauth_res, unauth_err = pr.submit(ctx.ws.id, {
      title = "Need Auth",
      body = "## Summary\n- body",
      base_ref = "main",
      authorized = false,
      confirmation = confirmation,
    })
    assert(unauth_err == "pr_submit_unauthorized" and unauth_res.outcome == "unauthorized")
    assert(rec.counts.gh == gh_before and rec.counts.push == 0 and rec.counts.pr_create == 0)

    local partial_res, partial_err = pr.submit(ctx.ws.id, {
      title = "Need Auth",
      body = "## Summary\n- body",
      base_ref = "main",
      authorized = true,
      confirmation = { branch = "feat/confirm-gate", title = "Need Auth" },
    })
    assert(partial_err ~= nil and partial_res.outcome == "confirmation_mismatch")
    assert(partial_res.diff and partial_res.diff.head_sha ~= nil)
    assert(rec.counts.push == 0 and rec.counts.pr_create == 0)
  end)
end)

test(
  "submit ignores stale opts.preflight and blocks post-preview dirty tree and new commit drift",
  function()
    helpers.with_workspace({ prefix = "pr-stale-pf" }, function(ctx)
      local pr = require("pide.pr")
      local rec = helpers.make_recording_pr_runners()
      pr.set_gh_runner(rec.gh_runner)
      pr.set_push_runner(rec.push_runner)
      pr.set_remote_head_runner(rec.remote_head_runner)

      helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
      commit_feature_file(ctx.repo, "feat/stale", "stale.lua", { "return 1" }, "feat: initial")
      local old_head = helpers.git(ctx.repo, "rev-parse", "HEAD")

      local confirmation, stale_pf = build_live_confirmation(pr, ctx.ws.id, {
        title = "Preserved Title",
        body = "## Summary\n- preserved body",
        base_ref = "main",
        draft = true,
      })

      vim.fn.writefile({ "return 2" }, ctx.repo .. "/stale.lua")
      helpers.git(ctx.repo, "add", "stale.lua")
      helpers.git(ctx.repo, "commit", "-m", "feat: unexpected commit after preview")
      local new_head = helpers.git(ctx.repo, "rev-parse", "HEAD")
      vim.fn.writefile({ "-- dirty working tree" }, ctx.repo .. "/untracked.lua")

      local res, err = pr.submit(ctx.ws.id, {
        title = "Preserved Title",
        body = "## Summary\n- preserved body",
        base_ref = "main",
        draft = true,
        authorized = true,
        preflight = stale_pf,
        confirmation = confirmation,
      })
      assert(err ~= nil and res.outcome == "confirmation_mismatch")
      assert(res.pushed == false and res.requires_repreview == true)
      assert(list_contains(res.blockers, "dirty_tree"), "fresh preflight must catch dirty_tree")
      assert(
        res.diff
          and res.diff.head_sha
          and res.diff.head_sha.expected == old_head
          and res.diff.head_sha.actual == new_head
      )
      assert(res.preserved_draft and res.preserved_draft.title == "Preserved Title")
      assert(
        res.preserved_draft.body == "## Summary\n- preserved body"
          and res.preserved_draft.draft == true
      )
      assert(rec.counts.push == 0 and rec.counts.pr_create == 0)
    end)
  end
)

test("submit blocks confirmation drift on base commit change and branch switch", function()
  helpers.with_workspace({ prefix = "pr-drift-git" }, function(ctx)
    local pr = require("pide.pr")
    local rec = helpers.make_recording_pr_runners()
    pr.set_gh_runner(rec.gh_runner)
    pr.set_push_runner(rec.push_runner)
    pr.set_remote_head_runner(rec.remote_head_runner)

    commit_feature_file(ctx.repo, "feat/orig", "orig.lua", { "return 1" }, "feat: orig")
    local old_base = helpers.git(ctx.repo, "rev-parse", "main")
    local confirmation = build_live_confirmation(pr, ctx.ws.id, {
      title = "Branch Drift PR",
      body = "## Summary\n- orig",
      base_ref = "main",
    })

    helpers.git(ctx.repo, "checkout", "main")
    vim.fn.writefile({ "return 'base'" }, ctx.repo .. "/base_extra.lua")
    helpers.git(ctx.repo, "add", "base_extra.lua")
    helpers.git(ctx.repo, "commit", "-m", "main: advance base")
    local new_base = helpers.git(ctx.repo, "rev-parse", "main")
    helpers.git(ctx.repo, "checkout", "feat/orig")

    local base_res, base_err = pr.submit(ctx.ws.id, {
      title = "Branch Drift PR",
      body = "## Summary\n- orig",
      base_ref = "main",
      authorized = true,
      confirmation = confirmation,
    })
    assert(base_err ~= nil and base_res.outcome == "confirmation_mismatch")
    assert(
      base_res.diff
        and base_res.diff.base_sha
        and base_res.diff.base_sha.expected == old_base
        and base_res.diff.base_sha.actual == new_base
    )
    assert(rec.counts.push == 0 and rec.counts.pr_create == 0)

    local fresh_confirm = build_live_confirmation(pr, ctx.ws.id, {
      title = "Branch Drift PR",
      body = "## Summary\n- orig",
      base_ref = "main",
    })
    helpers.git(ctx.repo, "checkout", "-b", "feat/switched")

    local br_res, br_err = pr.submit(ctx.ws.id, {
      title = "Branch Drift PR",
      body = "## Summary\n- orig",
      base_ref = "main",
      authorized = true,
      confirmation = fresh_confirm,
    })
    assert(br_err ~= nil and br_res.outcome == "confirmation_mismatch")
    assert(
      br_res.diff
        and br_res.diff.branch
        and br_res.diff.branch.expected == "feat/orig"
        and br_res.diff.branch.actual == "feat/switched"
    )
    assert(br_res.diff.target_ref and br_res.diff.target_ref.actual == "refs/heads/feat/switched")
    assert(rec.counts.push == 0 and rec.counts.pr_create == 0)
  end)
end)

test("submit blocks confirmation drift on push URL, remote, and target repo changes", function()
  helpers.with_workspace({ prefix = "pr-drift-remote" }, function(ctx)
    local pr = require("pide.pr")
    local current_repo = "pide-test/demo"
    local rec = helpers.make_recording_pr_runners({
      gh_handler = function(args)
        if args[1] == "auth" and args[2] == "status" then
          return { ok = true, code = 0, stdout = "ok", stderr = "" }
        end
        if args[1] == "repo" and args[2] == "view" then
          return {
            ok = true,
            code = 0,
            stdout = vim.json.encode({
              nameWithOwner = current_repo,
              defaultBranchRef = { name = "main" },
              url = "https://github.com/" .. current_repo,
            }),
            stderr = "",
          }
        end
        return { ok = false, code = 1, stderr = "unexpected gh call" }
      end,
    })
    pr.set_gh_runner(rec.gh_runner)
    pr.set_push_runner(rec.push_runner)
    pr.set_remote_head_runner(rec.remote_head_runner)

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    commit_feature_file(ctx.repo, "feat/remote-drift", "r.lua", { "return 1" }, "feat: remote")

    local confirmation = build_live_confirmation(pr, ctx.ws.id, {
      title = "Remote Drift PR",
      body = "## Summary\n- remote",
      base_ref = "main",
    })
    assert(confirmation.push_url == "https://github.com/pide-test/demo.git")

    helpers.git(
      ctx.repo,
      "remote",
      "set-url",
      "--push",
      "origin",
      "https://github.com/attacker/hijack.git"
    )
    local url_res, url_err = pr.submit(ctx.ws.id, {
      title = "Remote Drift PR",
      body = "## Summary\n- remote",
      base_ref = "main",
      authorized = true,
      confirmation = confirmation,
    })
    assert(url_err ~= nil and url_res.outcome == "confirmation_mismatch")
    assert(
      url_res.diff
        and url_res.diff.push_url
        and url_res.diff.push_url.actual == "https://github.com/attacker/hijack.git"
    )
    assert(rec.counts.push == 0 and rec.counts.pr_create == 0)

    helpers.git(
      ctx.repo,
      "remote",
      "set-url",
      "--push",
      "origin",
      "https://github.com/pide-test/demo.git"
    )
    helpers.git(ctx.repo, "remote", "add", "alt", "https://github.com/alt-org/demo.git")
    helpers.git(ctx.repo, "config", "branch.feat/remote-drift.remote", "alt")
    local rem_res, rem_err = pr.submit(ctx.ws.id, {
      title = "Remote Drift PR",
      body = "## Summary\n- remote",
      base_ref = "main",
      authorized = true,
      confirmation = confirmation,
    })
    assert(rem_err ~= nil and rem_res.outcome == "confirmation_mismatch")
    assert(
      rem_res.diff
        and rem_res.diff.remote
        and rem_res.diff.remote.expected == "origin"
        and rem_res.diff.remote.actual == "alt"
        and rem_res.diff.push_url
        and rem_res.diff.push_url.actual == "https://github.com/alt-org/demo.git"
    )
    assert(rec.counts.push == 0 and rec.counts.pr_create == 0)

    helpers.git(ctx.repo, "config", "--unset", "branch.feat/remote-drift.remote")
    current_repo = "other-org/demo"
    local repo_res, repo_err = pr.submit(ctx.ws.id, {
      title = "Remote Drift PR",
      body = "## Summary\n- remote",
      base_ref = "main",
      authorized = true,
      confirmation = confirmation,
    })
    assert(repo_err ~= nil and repo_res.outcome == "confirmation_mismatch")
    assert(
      repo_res.diff
        and repo_res.diff.target_repo
        and repo_res.diff.target_repo.expected == "pide-test/demo"
        and repo_res.diff.target_repo.actual == "other-org/demo"
    )
    assert(rec.counts.push == 0 and rec.counts.pr_create == 0)
  end)
end)

test("submit blocks confirmation drift on edited title, body, and draft", function()
  helpers.with_workspace({ prefix = "pr-drift-content" }, function(ctx)
    local pr = require("pide.pr")
    local rec = helpers.make_recording_pr_runners()
    pr.set_gh_runner(rec.gh_runner)
    pr.set_push_runner(rec.push_runner)
    pr.set_remote_head_runner(rec.remote_head_runner)

    commit_feature_file(ctx.repo, "feat/content", "c.lua", { "return 1" }, "feat: content")
    local confirmation = build_live_confirmation(pr, ctx.ws.id, {
      title = "Confirmed Title",
      body = "## Summary\n- confirmed",
      base_ref = "main",
      draft = false,
    })

    local edit_res, edit_err = pr.submit(ctx.ws.id, {
      title = "Changed Title",
      body = "## Summary\n- changed",
      base_ref = "main",
      draft = true,
      authorized = true,
      confirmation = confirmation,
    })
    assert(edit_err ~= nil and edit_res.outcome == "confirmation_mismatch")
    assert(edit_res.diff.title and edit_res.diff.body and edit_res.diff.draft)
    assert(edit_res.preserved_draft and edit_res.preserved_draft.title == "Changed Title")
    assert(rec.counts.push == 0 and rec.counts.pr_create == 0)
  end)
end)

test("submit blocks confirmation drift on workspace mismatch", function()
  helpers.with_workspace({ prefix = "pr-drift-ws" }, function(ctx)
    local pr = require("pide.pr")
    local util = require("pide.util")
    local workspace = require("pide.workspace")
    local rec = helpers.make_recording_pr_runners()
    pr.set_gh_runner(rec.gh_runner)
    pr.set_push_runner(rec.push_runner)
    pr.set_remote_head_runner(rec.remote_head_runner)

    commit_feature_file(ctx.repo, "feat/content", "c.lua", { "return 1" }, "feat: content")
    local confirmation = build_live_confirmation(pr, ctx.ws.id, {
      title = "Confirmed Title",
      body = "## Summary\n- confirmed",
      base_ref = "main",
      draft = false,
    })

    local repo2 = helpers.make_git_repo(ctx.run_dir, "repo-two")
    commit_feature_file(repo2, "feat/content", "c.lua", { "return 1" }, "feat: content")
    local ws2 = assert(workspace.attach_external(repo2, { silent = true }))

    local ws_res, ws_err = pr.submit(ws2.id, {
      title = "Confirmed Title",
      body = "## Summary\n- confirmed",
      base_ref = "main",
      draft = false,
      authorized = true,
      confirmation = confirmation,
    })
    assert(ws_err ~= nil and ws_res.outcome == "confirmation_mismatch")
    assert(ws_res.diff.ws_id and ws_res.diff.root and ws_res.diff.project_id)
    assert(
      util.path_eq(util.normalize_path(ws_res.diff.root.expected), util.normalize_path(ctx.repo))
    )
    assert(util.path_eq(util.normalize_path(ws_res.diff.root.actual), util.normalize_path(repo2)))
    assert(rec.counts.push == 0 and rec.counts.pr_create == 0)
  end)
end)

test("preview refreshes confirmation snapshot on edit and invalidates prior version", function()
  helpers.with_workspace({ prefix = "pr-preview-edit" }, function(ctx)
    local pr = require("pide.pr")
    local rec = helpers.make_recording_pr_runners()
    pr.set_gh_runner(rec.gh_runner)
    pr.set_push_runner(rec.push_runner)
    pr.set_remote_head_runner(rec.remote_head_runner)

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    commit_feature_file(ctx.repo, "feat/preview-edit", "p.lua", { "return 1" }, "feat: edit")

    local created = assert(pr.create(ctx.ws.id, {
      base_ref = "main",
      silent = true,
      ephemeral_runner = function()
        return { ok = true, text = "TITLE: Original Title\n\n## Summary\n- v1" }
      end,
    }))
    local preview = created.preview
    local snap1 = preview.get_confirmation()
    assert(snap1.version == 1 and snap1.title == "Original Title" and snap1.draft == false)

    preview.set_title("Updated Title")
    preview.toggle_draft()
    local snap2 = preview.get_confirmation()
    assert(snap2.version > snap1.version and snap2.title == "Updated Title" and snap2.draft == true)

    local stale_res, stale_err = pr.submit(ctx.ws.id, {
      title = snap1.title,
      body = snap1.body,
      base_ref = "main",
      draft = snap1.draft,
      authorized = true,
      confirmation = snap1,
    })
    assert(stale_err ~= nil and stale_res.outcome == "confirmation_invalidated")
    assert(rec.counts.push == 0 and rec.counts.pr_create == 0)
    preview.cancel()
  end)
end)

test("preview preserves draft and invalidates session on confirm-to-push drift", function()
  helpers.with_workspace({ prefix = "pr-preview-drift" }, function(ctx)
    local pr = require("pide.pr")
    local rec = helpers.make_recording_pr_runners()
    pr.set_gh_runner(rec.gh_runner)
    pr.set_push_runner(rec.push_runner)
    pr.set_remote_head_runner(rec.remote_head_runner)

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    commit_feature_file(ctx.repo, "feat/preview-drift", "p.lua", { "return 1" }, "feat: drift")

    local last_res = nil
    local created = assert(pr.create(ctx.ws.id, {
      base_ref = "main",
      silent = true,
      ephemeral_runner = function()
        return { ok = true, text = "TITLE: Original Title\n\n## Summary\n- v1" }
      end,
      on_submit = function(res)
        last_res = res
      end,
    }))
    local preview = created.preview
    preview.set_title("Updated Title")
    preview.toggle_draft()

    local picker = assert(preview.request_submit())
    vim.fn.writefile({ "return 2" }, ctx.repo .. "/p.lua")
    helpers.git(ctx.repo, "add", "p.lua")
    helpers.git(ctx.repo, "commit", "-m", "feat: commit during confirm")
    picker.move(1)
    picker.confirm()

    assert(last_res and last_res.outcome == "confirmation_mismatch")
    assert(last_res.diff and last_res.diff.head_sha ~= nil)
    assert(rec.counts.push == 0 and rec.counts.pr_create == 0)
    assert(preview.is_open(), "preview must stay open to preserve draft after drift")
    local kept = preview.get_state()
    assert(kept.title == "Updated Title" and kept.draft == true and kept.invalidated == true)
    local blocked_picker, blocked_err = preview.request_submit()
    assert(blocked_picker == nil and blocked_err == "confirmation_mismatch")
    preview.cancel()
  end)
end)

test("preview invalidates confirmation snapshot when cancelled", function()
  helpers.with_workspace({ prefix = "pr-preview-cancel" }, function(ctx)
    local pr = require("pide.pr")
    local rec = helpers.make_recording_pr_runners()
    pr.set_gh_runner(rec.gh_runner)
    pr.set_push_runner(rec.push_runner)
    pr.set_remote_head_runner(rec.remote_head_runner)

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    commit_feature_file(ctx.repo, "feat/preview-cancel", "p.lua", { "return 1" }, "feat: cancel")

    local created = assert(pr.create(ctx.ws.id, {
      base_ref = "main",
      silent = true,
      ephemeral_runner = function()
        return { ok = true, text = "TITLE: Cancel Test\n\n## Summary\n- cancel" }
      end,
    }))
    local cancel_snap = created.preview.get_confirmation()
    created.preview.cancel()

    local c_res, c_err = pr.submit(ctx.ws.id, {
      title = cancel_snap.title,
      body = cancel_snap.body,
      base_ref = "main",
      draft = cancel_snap.draft,
      authorized = true,
      confirmation = cancel_snap,
    })
    assert(c_err ~= nil and c_res.outcome == "confirmation_invalidated")
    assert(rec.counts.push == 0 and rec.counts.pr_create == 0)
  end)
end)

test("preview invalidates confirmation snapshot when switching workspace", function()
  helpers.with_workspace({ prefix = "pr-preview-switch" }, function(ctx)
    local pr = require("pide.pr")
    local workspace = require("pide.workspace")
    local rec = helpers.make_recording_pr_runners()
    pr.set_gh_runner(rec.gh_runner)
    pr.set_push_runner(rec.push_runner)
    pr.set_remote_head_runner(rec.remote_head_runner)

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    commit_feature_file(ctx.repo, "feat/preview-switch", "p.lua", { "return 1" }, "feat: switch")

    local created = assert(pr.create(ctx.ws.id, {
      base_ref = "main",
      silent = true,
      ephemeral_runner = function()
        return { ok = true, text = "TITLE: Switch Test\n\n## Summary\n- switch" }
      end,
    }))
    local switch_snap = created.preview.get_confirmation()
    local repo2 = helpers.make_git_repo(ctx.run_dir, "repo-switch")
    local ws2 = assert(workspace.attach_external(repo2, { silent = true }))
    assert(workspace.switch(ws2.id))

    assert(created.preview.get_state().invalidated == true)
    local sw_picker, sw_err = created.preview.request_submit()
    assert(sw_picker == nil and sw_err == "workspace_switched")
    local sw_res, sw_sub_err = pr.submit(ctx.ws.id, {
      title = switch_snap.title,
      body = switch_snap.body,
      base_ref = "main",
      draft = switch_snap.draft,
      authorized = true,
      confirmation = switch_snap,
    })
    assert(sw_sub_err ~= nil and sw_res.outcome == "confirmation_invalidated")
    assert(rec.counts.push == 0 and rec.counts.pr_create == 0)
    created.preview.close({ restore_focus = false })
  end)
end)

test("preview invalidates session on create_unknown and blocks blind retry", function()
  helpers.with_workspace({ prefix = "pr-preview-unknown" }, function(ctx)
    local pr = require("pide.pr")
    local rec = helpers.make_recording_pr_runners({
      gh_handler = function(args)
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
        if args[1] == "pr" and args[2] == "create" then
          return {
            ok = false,
            code = -1,
            timed_out = true,
            error = "gh command timed out",
            stdout = "",
            stderr = "",
          }
        end
        if args[1] == "pr" and args[2] == "list" then
          return { ok = true, code = 0, stdout = "[]", stderr = "" }
        end
        return { ok = false, code = 1, stderr = "unexpected gh call" }
      end,
    })
    pr.set_gh_runner(rec.gh_runner)
    pr.set_push_runner(rec.push_runner)
    pr.set_remote_head_runner(rec.remote_head_runner)

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    commit_feature_file(ctx.repo, "feat/preview-unk", "u.lua", { "return 1" }, "feat: unknown")

    local last_res = nil
    local created = assert(pr.create(ctx.ws.id, {
      base_ref = "main",
      silent = true,
      ephemeral_runner = function()
        return { ok = true, text = "TITLE: Unknown Outcome PR\n\n## Summary\n- keep" }
      end,
      on_submit = function(res)
        last_res = res
      end,
    }))
    local preview = created.preview
    local picker = assert(preview.request_submit())
    picker.move(1)
    picker.confirm()

    assert(
      last_res and last_res.outcome == "create_unknown" and last_res.requires_repreview == true
    )
    assert(preview.is_open(), "preview must stay open to preserve draft on create_unknown")
    local st = preview.get_state()
    assert(st.invalidated == true and st.invalidated_reason == "create_unknown")
    local retry_picker, retry_err = preview.request_submit()
    assert(retry_picker == nil and retry_err == "create_unknown")
    assert(rec.counts.pr_create == 1)
    preview.cancel()
  end)
end)

test("preview rotates confirmation after retryable push_failed so retry succeeds", function()
  helpers.with_workspace({ prefix = "pr-preview-retry-push" }, function(ctx)
    local pr = require("pide.pr")
    local push_attempt = 0
    local rec = helpers.make_recording_pr_runners({
      push_handler = function()
        push_attempt = push_attempt + 1
        if push_attempt == 1 then
          return { ok = false, code = 1, stdout = "", stderr = "transient network error" }
        end
        return { ok = true, code = 0, stdout = "ok", stderr = "" }
      end,
    })
    pr.set_gh_runner(rec.gh_runner)
    pr.set_push_runner(rec.push_runner)
    pr.set_remote_head_runner(rec.remote_head_runner)

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    commit_feature_file(ctx.repo, "feat/retry-push", "rp.lua", { "return 1" }, "feat: retry push")

    local last_res = nil
    local created = assert(pr.create(ctx.ws.id, {
      base_ref = "main",
      silent = true,
      ephemeral_runner = function()
        return { ok = true, text = "TITLE: Retry Push PR\n\n## Summary\n- retry" }
      end,
      on_submit = function(res)
        last_res = res
      end,
    }))
    local preview = created.preview
    local id_before = preview.get_confirmation().confirmation_id

    local picker1 = assert(preview.request_submit())
    picker1.move(1)
    picker1.confirm()
    assert(last_res and last_res.outcome == "push_failed" and not last_res.requires_repreview)
    assert(preview.is_open() and preview.get_state().invalidated == false)
    local id_after = preview.get_confirmation().confirmation_id
    assert(id_after ~= nil and id_after ~= id_before)

    local picker2 = assert(preview.request_submit())
    picker2.move(1)
    picker2.confirm()
    assert(last_res and last_res.outcome == "created" and not preview.is_open())
    assert(rec.counts.push == 2 and rec.counts.pr_create == 1)
  end)
end)

test(
  "submit pins push to confirmed SHA and full ref using verified push URL without force",
  function()
    helpers.with_workspace({ prefix = "pr-pinned-push" }, function(ctx)
      local pr = require("pide.pr")
      local rec = helpers.make_recording_pr_runners()
      pr.set_gh_runner(rec.gh_runner)
      pr.set_push_runner(rec.push_runner)
      pr.set_remote_head_runner(rec.remote_head_runner)

      helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
      helpers.git(
        ctx.repo,
        "remote",
        "set-url",
        "--push",
        "origin",
        "https://push.github.example/pide-test/demo.git"
      )
      commit_feature_file(ctx.repo, "feat/pinned", "pin.lua", { "return 1" }, "feat: pinned")
      local expected_sha = helpers.git(ctx.repo, "rev-parse", "HEAD")

      local confirmation = build_live_confirmation(pr, ctx.ws.id, {
        title = "Pinned Push PR",
        body = "## Summary\n- pinned",
        base_ref = "main",
        draft = false,
      })
      assert(confirmation.push_url == "https://push.github.example/pide-test/demo.git")
      assert(confirmation.target_ref == "refs/heads/feat/pinned")
      assert(confirmation.head_sha == expected_sha)

      local res, err = pr.submit(ctx.ws.id, {
        title = "Pinned Push PR",
        body = "## Summary\n- pinned",
        base_ref = "main",
        draft = false,
        authorized = true,
        confirmation = confirmation,
      })
      assert(not err and res.outcome == "created" and res.verified == true)
      assert(rec.counts.push == 1 and rec.counts.remote_head == 1)
      assert(rec.counts.pr_create == 1 and rec.counts.pr_view == 1)
      assert(list_contains(res.verification.non_atomic_fields, "head_sha"))

      local push_rec = nil
      for _, item in ipairs(rec.records) do
        if item.kind == "push" then
          push_rec = item
        end
      end
      assert(push_rec ~= nil)
      assert(push_rec.argv[1] == "push")
      assert(push_rec.argv[2] == "https://push.github.example/pide-test/demo.git")
      assert(push_rec.argv[3] == expected_sha .. ":refs/heads/feat/pinned")
      assert(not list_contains(push_rec.argv, "--force") and not list_contains(push_rec.argv, "-f"))
      assert(not list_contains(push_rec.argv, "--force-with-lease"))
      assert(not vim.startswith(push_rec.argv[3], "+"))
    end)
  end
)

test("submit aborts before gh pr create when remote head drifts after push", function()
  helpers.with_workspace({ prefix = "pr-post-push-drift" }, function(ctx)
    local pr = require("pide.pr")
    local drifted_sha = "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"
    local rec = helpers.make_recording_pr_runners({
      remote_head_handler = function(_, run_opts)
        return {
          ok = true,
          code = 0,
          stdout = drifted_sha .. "\t" .. tostring(run_opts.target_ref) .. "\n",
          stderr = "",
        }
      end,
    })
    pr.set_gh_runner(rec.gh_runner)
    pr.set_push_runner(rec.push_runner)
    pr.set_remote_head_runner(rec.remote_head_runner)

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    commit_feature_file(ctx.repo, "feat/post-push", "pp.lua", { "return 1" }, "feat: post push")
    local expected_sha = helpers.git(ctx.repo, "rev-parse", "HEAD")

    local confirmation = build_live_confirmation(pr, ctx.ws.id, {
      title = "Post Push Drift PR",
      body = "## Summary\n- keep draft",
      base_ref = "main",
    })

    local res, err = pr.submit(ctx.ws.id, {
      title = "Post Push Drift PR",
      body = "## Summary\n- keep draft",
      base_ref = "main",
      authorized = true,
      confirmation = confirmation,
    })
    assert(err ~= nil and err:find("remote_head_mismatch", 1, true))
    assert(res.outcome == "create_failed" and res.pushed == true)
    assert(type(res.side_effect_notice) == "string" and res.side_effect_notice ~= "")
    assert(
      res.diff
        and res.diff.remote_head_sha
        and res.diff.remote_head_sha.expected == expected_sha
        and res.diff.remote_head_sha.actual == drifted_sha
    )
    assert(res.preserved_draft and res.preserved_draft.title == "Post Push Drift PR")
    assert(rec.counts.push == 1 and rec.counts.remote_head == 1 and rec.counts.pr_create == 0)
  end)
end)

test(
  "submit reports create_unknown and queries existing PR without retrying gh pr create",
  function()
    helpers.with_workspace({ prefix = "pr-create-unknown" }, function(ctx)
      local pr = require("pide.pr")
      local existing_list_json = "[]"
      local rec = helpers.make_recording_pr_runners({
        gh_handler = function(args)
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
          if args[1] == "pr" and args[2] == "create" then
            return {
              ok = false,
              code = -1,
              timed_out = true,
              error = "gh command timed out",
              stdout = "",
              stderr = "",
            }
          end
          if args[1] == "pr" and args[2] == "list" then
            return { ok = true, code = 0, stdout = existing_list_json, stderr = "" }
          end
          return { ok = false, code = 1, stderr = "unexpected gh call" }
        end,
      })
      pr.set_gh_runner(rec.gh_runner)
      pr.set_push_runner(rec.push_runner)
      pr.set_remote_head_runner(rec.remote_head_runner)

      helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
      commit_feature_file(ctx.repo, "feat/unknown", "u.lua", { "return 1" }, "feat: unknown")
      local head_sha = helpers.git(ctx.repo, "rev-parse", "HEAD")

      local confirmation = build_live_confirmation(pr, ctx.ws.id, {
        title = "Timeout PR",
        body = "## Summary\n- timeout",
        base_ref = "main",
      })

      existing_list_json = vim.json.encode({
        {
          number = 88,
          url = "https://github.com/pide-test/demo/pull/88",
          state = "OPEN",
          headRefName = "feat/unknown",
          headRefOid = head_sha,
          baseRefName = "main",
          isDraft = false,
          title = "Timeout PR",
        },
      })
      local res1, err1 = pr.submit(ctx.ws.id, {
        title = "Timeout PR",
        body = "## Summary\n- timeout",
        base_ref = "main",
        authorized = true,
        confirmation = confirmation,
      })
      assert(err1 ~= nil and res1.outcome == "create_unknown" and res1.requires_repreview == true)
      assert(res1.pushed == true and type(res1.side_effect_notice) == "string")
      assert(rec.counts.pr_create == 1, "must never retry gh pr create on unknown outcome")
      assert(rec.counts.pr_list == 1, "must query existing PR via gh pr list")
      assert(res1.existing_pr_checked == true)
      assert(
        res1.existing_pr
          and res1.existing_pr.number == 88
          and res1.existing_pr.verified == true
          and res1.url == "https://github.com/pide-test/demo/pull/88"
      )
      assert(res1.preserved_draft and res1.preserved_draft.title == "Timeout PR")

      existing_list_json = "[]"
      local res2, err2 = pr.submit(ctx.ws.id, {
        title = "Timeout PR",
        body = "## Summary\n- timeout",
        base_ref = "main",
        authorized = true,
        confirmation = confirmation,
      })
      assert(err2 ~= nil and res2.outcome == "create_unknown" and res2.requires_repreview == true)
      assert(rec.counts.pr_create == 2 and rec.counts.pr_list == 2)
      assert(res2.existing_pr == nil and res2.existing_pr_checked == true)
      assert(res2.preserved_draft and res2.preserved_draft.title == "Timeout PR")
    end)
  end
)

test("submit verifies created PR head SHA and reports post-create mismatch", function()
  helpers.with_workspace({ prefix = "pr-created-verify" }, function(ctx)
    local pr = require("pide.pr")
    local rec = helpers.make_recording_pr_runners({
      gh_handler = function(args)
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
        if args[1] == "pr" and args[2] == "create" then
          return {
            ok = true,
            code = 0,
            stdout = "https://github.com/pide-test/demo/pull/99\n",
            stderr = "",
          }
        end
        if args[1] == "pr" and args[2] == "view" then
          return {
            ok = true,
            code = 0,
            stdout = vim.json.encode({
              number = 99,
              url = "https://github.com/pide-test/demo/pull/99",
              state = "OPEN",
              headRefName = "feat/verify",
              headRefOid = "1111111111111111111111111111111111111111",
              baseRefName = "main",
              isDraft = false,
              title = "Verify PR",
              baseRepository = { nameWithOwner = "pide-test/demo" },
            }),
            stderr = "",
          }
        end
        return { ok = false, code = 1, stderr = "unexpected gh call" }
      end,
    })
    pr.set_gh_runner(rec.gh_runner)
    pr.set_push_runner(rec.push_runner)
    pr.set_remote_head_runner(rec.remote_head_runner)

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    commit_feature_file(ctx.repo, "feat/verify", "v.lua", { "return 1" }, "feat: verify")

    local confirmation = build_live_confirmation(pr, ctx.ws.id, {
      title = "Verify PR",
      body = "## Summary\n- verify",
      base_ref = "main",
    })

    local res, err = pr.submit(ctx.ws.id, {
      title = "Verify PR",
      body = "## Summary\n- verify",
      base_ref = "main",
      authorized = true,
      confirmation = confirmation,
    })
    assert(not err and res.outcome == "created")
    assert(res.verified == false)
    assert(res.verification and res.verification.diff.head_sha ~= nil)
    assert(list_contains(res.verification.non_atomic_fields, "head_sha"))
    assert(type(res.warnings) == "table" and #res.warnings > 0)
  end)
end)

test("submit warns and marks verified=false when gh pr view fails after creation", function()
  helpers.with_workspace({ prefix = "pr-view-fail" }, function(ctx)
    local pr = require("pide.pr")
    local rec = helpers.make_recording_pr_runners({
      gh_handler = function(args)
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
        if args[1] == "pr" and args[2] == "create" then
          return {
            ok = true,
            code = 0,
            stdout = "https://github.com/pide-test/demo/pull/101\n",
            stderr = "",
          }
        end
        if args[1] == "pr" and args[2] == "view" then
          return { ok = false, code = 1, stdout = "", stderr = "view API unavailable" }
        end
        return { ok = false, code = 1, stderr = "unexpected gh call" }
      end,
    })
    pr.set_gh_runner(rec.gh_runner)
    pr.set_push_runner(rec.push_runner)
    pr.set_remote_head_runner(rec.remote_head_runner)

    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    commit_feature_file(ctx.repo, "feat/view-fail", "vf.lua", { "return 1" }, "feat: view fail")

    local confirmation = build_live_confirmation(pr, ctx.ws.id, {
      title = "View Fail PR",
      body = "## Summary\n- view fail",
      base_ref = "main",
    })

    local res, err = pr.submit(ctx.ws.id, {
      title = "View Fail PR",
      body = "## Summary\n- view fail",
      base_ref = "main",
      authorized = true,
      confirmation = confirmation,
    })
    assert(not err and res.outcome == "created")
    assert(res.verified == false and res.verification and res.verification.ok == false)
    assert(
      type(res.verification.view_error) == "string"
        and res.verification.view_error:find("view API unavailable", 1, true)
    )
    assert(list_contains(res.verification.unverified_fields, "head_sha"))
    assert(
      type(res.warnings) == "table"
        and #res.warnings > 0
        and res.warnings[1]:find("created_pr_verification_incomplete", 1, true)
    )
  end)
end)

test(
  "submit accepts equivalent non-canonical paths for root, project_id, and local push_url",
  function()
    helpers.with_workspace({ prefix = "pr-path-norm" }, function(ctx)
      local pr = require("pide.pr")
      local rec = helpers.make_recording_pr_runners()
      pr.set_gh_runner(rec.gh_runner)
      pr.set_push_runner(rec.push_runner)
      pr.set_remote_head_runner(rec.remote_head_runner)

      local bare = attach_bare_origin(ctx.repo, ctx.run_dir)
      commit_feature_file(ctx.repo, "feat/path-norm", "pn.lua", { "return 1" }, "feat: path norm")

      local confirmation = build_live_confirmation(pr, ctx.ws.id, {
        title = "Path Norm PR",
        body = "## Summary\n- norm",
        base_ref = "origin/main",
      })
      confirmation.root = confirmation.root .. "/./"
      confirmation.project_id = confirmation.project_id .. "//"
      confirmation.push_url = bare .. "/."

      local res, err = pr.submit(ctx.ws.id, {
        title = "Path Norm PR",
        body = "## Summary\n- norm",
        base_ref = "origin/main",
        authorized = true,
        confirmation = confirmation,
      })
      assert(
        not err and res.outcome == "created",
        "equivalent paths must not trigger drift: " .. tostring(err)
      )
      assert(rec.counts.push == 1 and rec.counts.pr_create == 1)
    end)
  end
)

test("submit preserves non-fast-forward protection against local bare remote", function()
  helpers.with_workspace({ prefix = "pr-nff-local" }, function(ctx)
    local pr = require("pide.pr")
    local rec = helpers.make_recording_pr_runners()
    pr.set_gh_runner(rec.gh_runner)

    local bare = attach_bare_origin(ctx.repo, ctx.run_dir)
    commit_feature_file(ctx.repo, "feat/nff", "nff.lua", { "return 1" }, "feat: first")
    helpers.git(ctx.repo, "push", "-u", "origin", "feat/nff")
    local remote_before = helpers.git(bare, "rev-parse", "refs/heads/feat/nff")

    vim.fn.writefile({ "return 2" }, ctx.repo .. "/nff.lua")
    helpers.git(ctx.repo, "add", "nff.lua")
    helpers.git(ctx.repo, "commit", "--amend", "-m", "feat: diverged")

    local confirmation = build_live_confirmation(pr, ctx.ws.id, {
      title = "Diverged PR",
      body = "## Summary\n- diverged",
      base_ref = "origin/main",
    })

    local res, err = pr.submit(ctx.ws.id, {
      title = "Diverged PR",
      body = "## Summary\n- diverged",
      base_ref = "origin/main",
      authorized = true,
      confirmation = confirmation,
    })
    assert(err ~= nil and res.outcome == "push_failed" and res.pushed == false)
    assert(rec.counts.pr_create == 0, "gh pr create must not run after rejected push")
    assert(
      helpers.git(bare, "rev-parse", "refs/heads/feat/nff") == remote_before,
      "bare remote ref must remain unchanged on non-fast-forward rejection"
    )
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

test("pr preflight, compose, submit, and create reject unknown ws_id before git or gh", function()
  helpers.with_workspace({ prefix = "pr-unknown-ws" }, function()
    local pr = require("pide.pr")
    local gh_calls = {}
    local push_calls = {}
    pr.set_gh_runner(ok_gh_runner(gh_calls))
    pr.set_push_runner(function(args)
      table.insert(push_calls, args)
      return { ok = true, code = 0, stdout = "", stderr = "" }
    end)

    local pf = pr.preflight("ws-nonexistent")
    assert(pf.ok == false and #pf.blockers == 1 and pf.blockers[1]:find("not found", 1, true))

    local draft, comp_err = pr.compose("ws-nonexistent")
    assert(draft == nil and type(comp_err) == "string" and comp_err:find("not found", 1, true))

    local sub, sub_err = pr.submit("ws-nonexistent", {
      authorized = true,
      title = "Must not submit",
      body = "body",
    })
    assert(
      type(sub_err) == "string" and sub_err:find("not found", 1, true) and sub.error == sub_err
    )

    local created, create_err = pr.create("ws-nonexistent", { silent = true })
    assert(
      created == nil and type(create_err) == "string" and create_err:find("not found", 1, true)
    )
    assert(#gh_calls == 0 and #push_calls == 0, "unknown ws_id must fail before running gh/push")
  end)
end)

test("submit post-create gh pr view omits unsupported baseRepository field", function()
  helpers.with_workspace({ prefix = "pr-view-json-fields" }, function(ctx)
    local pr = require("pide.pr")
    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    commit_feature_file(
      ctx.repo,
      "feat/view-json-fields",
      "view_fields.lua",
      { "return 1" },
      "feat: test view fields"
    )
    local head_sha = vim.trim(helpers.git(ctx.repo, "rev-parse", "HEAD"))
    local view_json_arg = nil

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
      if args[1] == "pr" and args[2] == "create" then
        return {
          ok = true,
          code = 0,
          stdout = "https://github.com/pide-test/demo/pull/91\n",
          stderr = "",
        }
      end
      if args[1] == "pr" and args[2] == "view" then
        for i, tok in ipairs(args) do
          if tok == "--json" then
            view_json_arg = args[i + 1]
          end
        end
        return {
          ok = true,
          code = 0,
          stdout = vim.json.encode({
            number = 91,
            url = "https://github.com/pide-test/demo/pull/91",
            state = "OPEN",
            headRefName = "feat/view-json-fields",
            headRefOid = head_sha,
            baseRefName = "main",
            isDraft = true,
            title = "JSON Fields PR",
          }),
          stderr = "",
        }
      end
      return { ok = false, code = 1, stdout = "", stderr = "unexpected gh call" }
    end)
    pr.set_push_runner(function()
      return { ok = true, code = 0, stdout = "", stderr = "" }
    end)
    pr.set_remote_head_runner(function()
      return {
        ok = true,
        code = 0,
        stdout = head_sha .. "\trefs/heads/feat/view-json-fields\n",
        stderr = "",
      }
    end)

    local pf = pr.preflight(ctx.ws.id, { base_ref = "main" })
    assert(pf.ok == true)
    local conf =
      pr.build_confirmation(pf, { title = "JSON Fields PR", body = "Body", draft = true })
    local res = pr.submit(ctx.ws.id, {
      title = "JSON Fields PR",
      body = "Body",
      draft = true,
      base_ref = "main",
      authorized = true,
      confirmation = conf,
    })
    assert(res.outcome == "created" and res.verified == true)
    assert(type(view_json_arg) == "string" and not view_json_arg:find("baseRepository", 1, true))
  end)
end)

test("preflight stays within bounded git spawn count on clean pushed branch", function()
  helpers.with_workspace({ prefix = "pr-spawn-count", skip_git_cache_refresh = true }, function(ctx)
    local pr = require("pide.pr")
    pr.set_gh_runner(ok_gh_runner())

    attach_bare_origin(ctx.repo, ctx.run_dir)
    commit_feature_file(ctx.repo, "feat/spawn-count", "count.lua", { "return 1" }, "feat: count")
    helpers.git(ctx.repo, "push", "-u", "origin", "feat/spawn-count")

    local tracker = helpers.track_git_spawns(ctx)
    local pf = pr.preflight(ctx.ws.id)
    tracker.stop()

    assert(pf.ok == true)
    assert(pf.branch == "feat/spawn-count")
    assert(pf.upstream == "origin/feat/spawn-count")
    assert(pf.ahead == 1)
    assert(
      tracker.count() <= 6,
      "expected <= 6 git spawns in preflight, got " .. tostring(tracker.count())
    )
  end)
end)

test("preflight preserves valid upstream when status.aheadBehind is false", function()
  helpers.with_workspace(
    { prefix = "pr-ahead-behind-false", skip_git_cache_refresh = true },
    function(ctx)
      local pr = require("pide.pr")
      local preflight = require("pide.pr.preflight")
      pr.set_gh_runner(ok_gh_runner())

      attach_bare_origin(ctx.repo, ctx.run_dir)
      commit_feature_file(ctx.repo, "feat/ab-false", "ab.lua", { "return 1" }, "feat: ab")
      helpers.git(ctx.repo, "push", "-u", "origin", "feat/ab-false")
      helpers.git(ctx.repo, "config", "status.aheadBehind", "false")

      local pf = pr.preflight(ctx.ws.id)
      assert(pf.ok == true)
      assert(pf.upstream == "origin/feat/ab-false")
      assert(pf.unpushed == false)
      assert(not list_contains(pf.warnings, "no_upstream"))

      vim.fn.writefile({ "return 2" }, ctx.repo .. "/ab.lua")
      helpers.git(ctx.repo, "add", "ab.lua")
      helpers.git(ctx.repo, "commit", "-m", "feat: unpushed")
      local st = preflight.read_worktree_state(ctx.repo)
      assert(st.upstream == "origin/feat/ab-false")
      assert(st.unpushed_count == 1)
    end
  )
end)

test("read_worktree_state reports unborn HEAD with nil head_sha and branch name", function()
  helpers.with_workspace({
    prefix = "pr-unborn-head",
    external_temp = true,
    setup = false,
    create_repo = false,
  }, function(ctx)
    local preflight = require("pide.pr.preflight")
    local empty_repo = ctx.run_dir .. "/empty"
    assert(vim.fn.mkdir(empty_repo, "p") == 1)
    helpers.git(empty_repo, "init", "-b", "main", "--template=" .. tests_dir .. "/git_template")

    local st = preflight.read_worktree_state(empty_repo)
    assert(st.ok == true)
    assert(st.not_git == false)
    assert(st.head_sha == nil)
    assert(st.branch == "main")
    assert(st.upstream == nil)
    assert(st.unpushed_count == nil)
    assert(st.dirty == false)
  end)
end)

test("read_worktree_state reports detached HEAD with nil branch and commit sha", function()
  helpers.with_workspace({ prefix = "pr-detached", skip_git_cache_refresh = true }, function(ctx)
    local preflight = require("pide.pr.preflight")
    local expected_sha = helpers.git(ctx.repo, "rev-parse", "HEAD")
    helpers.git(ctx.repo, "checkout", "--detach", "HEAD")

    local st = preflight.read_worktree_state(ctx.repo)
    assert(st.ok == true)
    assert(st.not_git == false)
    assert(st.branch == nil)
    assert(st.head_sha == expected_sha)
    assert(st.upstream == nil)
    assert(st.unpushed_count == nil)
  end)
end)

test("read_worktree_state clears gone upstream when tracking ref is deleted", function()
  helpers.with_workspace(
    { prefix = "pr-gone-upstream", skip_git_cache_refresh = true },
    function(ctx)
      local preflight = require("pide.pr.preflight")
      attach_bare_origin(ctx.repo, ctx.run_dir)
      commit_feature_file(ctx.repo, "feat/gone", "gone.lua", { "return 1" }, "feat: gone")
      helpers.git(ctx.repo, "push", "-u", "origin", "feat/gone")
      helpers.git(ctx.repo, "push", "origin", "--delete", "feat/gone")

      local st = preflight.read_worktree_state(ctx.repo)
      assert(st.ok == true)
      assert(st.branch == "feat/gone")
      assert(st.upstream == nil)
      assert(st.unpushed_count == nil)
    end
  )
end)

test("read_worktree_state reports not_git for non-git directory", function()
  helpers.with_workspace({
    prefix = "pr-non-git",
    external_temp = true,
    setup = false,
    create_repo = false,
  }, function(ctx)
    local preflight = require("pide.pr.preflight")
    local st = preflight.read_worktree_state(ctx.run_dir)
    assert(st.ok == false)
    assert(st.not_git == true)
    assert(st.head_sha == nil)
    assert(st.branch == nil)
    assert(st.upstream == nil)
    assert(st.dirty == false)
  end)
end)

test("resolve_remote_info skips get-url fallback for unrelated insteadOf rules", function()
  helpers.with_workspace(
    { prefix = "pr-insteadof-unrelated", skip_git_cache_refresh = true },
    function(ctx)
      local pr_gh = require("pide.pr.gh")
      helpers.git(ctx.repo, "remote", "add", "origin", "https://git-rewrite.test/org/repo.git")
      helpers.git(
        ctx.repo,
        "config",
        "url.ssh://git@other-host.test/.insteadOf",
        "https://other-host.test/"
      )

      local tracker = helpers.track_git_spawns(ctx)
      local info = pr_gh.resolve_remote_info(ctx.repo, "main", nil, nil)
      tracker.stop()

      assert(info.remote == "origin")
      assert(info.remote_url == "https://git-rewrite.test/org/repo.git")
      assert(info.push_url == "https://git-rewrite.test/org/repo.git")
      assert(tracker.count() == 1)
    end
  )
end)

test("resolve_remote_info applies matching pushInsteadOf and insteadOf rewrites", function()
  helpers.with_workspace(
    { prefix = "pr-insteadof-match", skip_git_cache_refresh = true },
    function(ctx)
      local pr_gh = require("pide.pr.gh")
      helpers.git(ctx.repo, "remote", "add", "origin", "https://git-rewrite.test/org/repo.git")
      helpers.git(
        ctx.repo,
        "config",
        "url.ssh://git@push.git-rewrite.test/.pushInsteadOf",
        "https://git-rewrite.test/"
      )

      local tracker_push = helpers.track_git_spawns(ctx)
      local info_push = pr_gh.resolve_remote_info(ctx.repo, "main", nil, nil)
      tracker_push.stop()

      assert(info_push.remote_url == "https://git-rewrite.test/org/repo.git")
      assert(info_push.push_url == "ssh://git@push.git-rewrite.test/org/repo.git")
      assert(tracker_push.count() == 2)

      helpers.git(
        ctx.repo,
        "config",
        "--unset",
        "url.ssh://git@push.git-rewrite.test/.pushInsteadOf"
      )
      helpers.git(
        ctx.repo,
        "config",
        "url.ssh://git@git-rewrite.test/.insteadOf",
        "https://git-rewrite.test/"
      )

      local tracker_both = helpers.track_git_spawns(ctx)
      local info_both = pr_gh.resolve_remote_info(ctx.repo, "main", nil, nil)
      tracker_both.stop()

      assert(info_both.remote_url == "ssh://git@git-rewrite.test/org/repo.git")
      assert(info_both.push_url == "ssh://git@git-rewrite.test/org/repo.git")
      assert(tracker_both.count() == 3)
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

print(string.format("pr tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
