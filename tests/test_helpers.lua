local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local uv = vim.uv
local suite = helpers.new_suite("helpers")

local function with_temp_dir(prefix, fn)
  local dir = helpers.make_external_temp_dir(prefix)
  local ok, err = pcall(fn, dir)
  helpers.finalize(ok, err, {
    {
      label = "remove temp dir",
      fn = function()
        helpers.rm_rf(dir)
      end,
    },
  })
end

suite.test("assert_eq passes for equal primitives and nested tables", function()
  local num = helpers.assert_eq(42, 42)
  helpers.assert_eq(num, 42)
  helpers.assert_eq("hello", "hello")
  helpers.assert_eq(false, false)
  helpers.assert_eq(nil, nil)
  helpers.assert_eq({ a = 1, b = { 2, 3 } }, { a = 1, b = { 2, 3 } })
end)

suite.test("assert_eq reports expected and actual values on mismatch", function()
  local ok_num, err_num = pcall(helpers.assert_eq, 1, 2, "count")
  helpers.assert_eq(ok_num, false)
  helpers.assert_contains(err_num, "count")
  helpers.assert_contains(err_num, "expected 2")
  helpers.assert_contains(err_num, "got 1")

  local ok_type, err_type = pcall(helpers.assert_eq, "1", 1)
  helpers.assert_eq(ok_type, false)
  helpers.assert_contains(err_type, 'got "1"')

  local ok_tbl, err_tbl = pcall(helpers.assert_eq, { a = { 1 } }, { a = { 2 } })
  helpers.assert_eq(ok_tbl, false)
  helpers.assert_contains(err_tbl, "expected { a = { 2 } }")
  helpers.assert_contains(err_tbl, "got { a = { 1 } }")
end)

suite.test("assert_contains matches substrings and table elements and reports failures", function()
  helpers.assert_contains("rate 100% done", "100%")
  helpers.assert_contains({ "alpha", "beta" }, "beta")
  helpers.assert_contains({ { id = 1 }, { id = 2 } }, { id = 2 })

  local ok_str, err_str = pcall(helpers.assert_contains, "hello world", "missing", "greeting")
  helpers.assert_eq(ok_str, false)
  helpers.assert_contains(err_str, "greeting")
  helpers.assert_contains(err_str, '"hello world"')
  helpers.assert_contains(err_str, '"missing"')

  local ok_tbl, err_tbl = pcall(helpers.assert_contains, { "alpha" }, "gamma")
  helpers.assert_eq(ok_tbl, false)
  helpers.assert_contains(err_tbl, '"gamma"')

  local ok_nil, err_nil = pcall(helpers.assert_contains, nil, "x")
  helpers.assert_eq(ok_nil, false)
  helpers.assert_contains(err_nil, "got nil")
end)

suite.test("assert_match matches Lua patterns and reports failures", function()
  local matched = helpers.assert_match("commit deadbeef", "^commit %x+$")
  helpers.assert_eq(matched, "commit deadbeef")

  local ok_miss, err_miss = pcall(helpers.assert_match, "commit zzz", "^commit %x+$", "sha line")
  helpers.assert_eq(ok_miss, false)
  helpers.assert_contains(err_miss, "sha line")
  helpers.assert_contains(err_miss, '"commit zzz"')
  helpers.assert_contains(err_miss, '"^commit %x+$"')

  local ok_bad, err_bad = pcall(helpers.assert_match, 123, "%d+")
  helpers.assert_eq(ok_bad, false)
  helpers.assert_contains(err_bad, "got 123")
end)

suite.test("new_suite runs registered tests in order and exits 0 on pass", function()
  local res = helpers.run_child_nvim(string.format(
    [[
    local helpers = dofile(%q)
    local order = {}
    local s = helpers.new_suite("sample")
    s.test("first", function()
      table.insert(order, "first")
    end)
    s.test("second", function()
      table.insert(order, "second")
      helpers.assert_eq(order, { "first", "second" })
    end)
    s.run()
    ]],
    tests_dir .. "/helpers.lua"
  ))
  local output = (res.stdout or "") .. (res.stderr or "")
  helpers.assert_eq(res.code, 0)
  helpers.assert_contains(output, "PASS: first")
  helpers.assert_contains(output, "PASS: second")
  helpers.assert_contains(output, "sample tests passed (2/2)")
end)

suite.test("new_suite prints failure to stderr and exits non-zero on error", function()
  local child = helpers.start_child_nvim(string.format(
    [[
    local helpers = dofile(%q)
    local s = helpers.new_suite("failing")
    s.test("broken", function()
      helpers.assert_eq("actual-val", "expected-val")
    end)
    s.test("skipped", function()
      print("SHOULD_NOT_RUN")
    end)
    s.run()
    ]],
    tests_dir .. "/helpers.lua"
  ))
  local res
  local ok, err = pcall(function()
    res = child.proc:wait(15000)
  end)
  helpers.finalize(ok, err, {
    {
      label = "remove child nvim script",
      fn = function()
        helpers.rm_rf(child.script_dir)
      end,
    },
  })
  local output = (res.stdout or "") .. (res.stderr or "")
  helpers.assert_eq(res.code, 1)
  helpers.assert_contains(res.stderr, "FAIL: broken")
  helpers.assert_contains(res.stderr, 'expected "expected-val", got "actual-val"')
  assert(not output:find("SHOULD_NOT_RUN", 1, true), "subsequent test must not run")
end)

suite.test(
  "make_git_repo reuses seed with zero git spawns and preserves template config",
  function()
    with_temp_dir("helpers-seed-zero-git", function(dir)
      helpers.make_git_repo(dir, "warmup")
      assert(
        helpers.default_git_seed_dir() ~= nil,
        "seed dir must be cached after first default repo"
      )

      local spawns = 0
      local orig_system = vim.system
      vim.system = function(...)
        spawns = spawns + 1
        return orig_system(...)
      end

      local repo, left, right
      local ok, err = pcall(function()
        repo = helpers.make_git_repo(dir, "copied")
        left, right = helpers.make_twin_repos(dir, "twin")
      end)
      helpers.finalize(ok, err, {
        {
          label = "restore vim.system",
          fn = function()
            vim.system = orig_system
          end,
        },
      })

      helpers.assert_eq(spawns, 0, "default make_git_repo copies must not spawn git")
      helpers.assert_eq(helpers.git(repo, "rev-parse", "--abbrev-ref", "HEAD"), "main")
      helpers.assert_eq(helpers.git(repo, "status", "--porcelain"), "")
      helpers.assert_eq(helpers.git(repo, "config", "--local", "user.email"), "test@pide.local")
      helpers.assert_eq(helpers.git(repo, "config", "--local", "user.name"), "Pide Test")
      helpers.assert_eq(helpers.git(repo, "config", "--local", "core.autocrlf"), "false")
      helpers.assert_eq(helpers.git(repo, "config", "--local", "core.fsmonitor"), "false")
      helpers.assert_eq(helpers.git(repo, "config", "--local", "core.untrackedCache"), "false")
      helpers.assert_eq(vim.fn.filereadable(left .. "/app.lua"), 1)
      helpers.assert_eq(vim.fn.filereadable(right .. "/helper.lua"), 1)
    end)
  end
)

suite.test("make_git_repo copies are isolated for commits, branches, and worktrees", function()
  with_temp_dir("helpers-seed-isolation", function(dir)
    local repo_a = helpers.make_git_repo(dir, "repo-a")
    local repo_b = helpers.make_git_repo(dir, "repo-b")

    local base_head = helpers.git(repo_b, "rev-parse", "HEAD")
    helpers.git(repo_a, "checkout", "-b", "feature-a")
    vim.fn.writefile({ "new content" }, repo_a .. "/extra.lua")
    helpers.git(repo_a, "add", "extra.lua")
    helpers.git(repo_a, "commit", "-m", "feat a")
    local wt = helpers.make_linked_worktree(repo_a, dir .. "/wt-a", "wt-branch")

    assert(helpers.git(repo_a, "rev-parse", "HEAD") ~= base_head)
    helpers.assert_eq(helpers.git(repo_b, "rev-parse", "HEAD"), base_head)
    helpers.assert_eq(helpers.git(repo_b, "rev-parse", "--abbrev-ref", "HEAD"), "main")
    helpers.assert_eq(helpers.git(repo_b, "status", "--porcelain"), "")
    helpers.assert_eq(vim.fn.filereadable(repo_b .. "/extra.lua"), 0)
    helpers.assert_eq(helpers.git(wt, "rev-parse", "--abbrev-ref", "HEAD"), "wt-branch")

    helpers.rm_rf(wt)
    helpers.rm_rf(repo_a)
    helpers.rm_rf(repo_b)
    helpers.assert_eq(uv.fs_stat(repo_a), nil)
    helpers.assert_eq(uv.fs_stat(repo_b), nil)
  end)
end)

suite.test("make_git_repo initializes custom opts.files without default seed files", function()
  with_temp_dir("helpers-custom-files", function(dir)
    local custom = helpers.make_git_repo(dir, "custom", {
      files = { ["custom.txt"] = { "only custom" } },
    })

    helpers.assert_eq(helpers.git(custom, "rev-parse", "--abbrev-ref", "HEAD"), "main")
    helpers.assert_eq(helpers.git(custom, "status", "--porcelain"), "")
    helpers.assert_eq(vim.fn.filereadable(custom .. "/custom.txt"), 1)
    helpers.assert_eq(vim.fn.filereadable(custom .. "/app.lua"), 0)
    helpers.assert_eq(vim.fn.readfile(custom .. "/custom.txt"), { "only custom" })
  end)
end)

suite.test("default git seed directory is removed on VimLeavePre", function()
  with_temp_dir("helpers-seed-cleanup", function(dir)
    local probe = dir .. "/seed-path.txt"
    helpers.run_child_nvim(string.format(
      [[
      local helpers = dofile(%q)
      helpers.make_git_repo(%q, "repo")
      local seed = helpers.default_git_seed_dir()
      assert(type(seed) == "string" and seed ~= "", "seed dir must be recorded")
      assert(vim.fn.isdirectory(seed .. "/.git") == 1, "seed .git must exist during process")
      vim.api.nvim_create_autocmd("VimLeave", {
        callback = function()
          local stat_after_pre = vim.uv.fs_stat(seed)
          local cached_after_pre = helpers.default_git_seed_dir()
          vim.fn.writefile({
            seed,
            tostring(stat_after_pre == nil),
            tostring(cached_after_pre == nil),
          }, %q)
          assert(stat_after_pre == nil, "seed dir must be removed before VimLeave")
          assert(cached_after_pre == nil, "default_git_seed_dir must clear before VimLeave")
        end,
      })
      ]],
      tests_dir .. "/helpers.lua",
      dir,
      probe
    ))
    local lines = vim.fn.readfile(probe)
    local seed_path = vim.trim(lines[1] or "")
    assert(seed_path ~= "", "child must record seed path")
    helpers.assert_eq(lines[2], "true", "seed dir must be removed before VimLeave")
    helpers.assert_eq(lines[3], "true", "default_git_seed_dir must clear before VimLeave")
    helpers.assert_eq(uv.fs_stat(seed_path), nil, "seed dir must not exist after exit")
  end)
end)

suite.run()
