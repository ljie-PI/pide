local pide = require("pide")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

local function with_pr_workspace(prefix, fn)
  local orig_cwd = vim.fn.getcwd()
  helpers.with_workspace({ prefix = prefix }, function(ctx)
    helpers.git(ctx.repo, "remote", "add", "origin", "https://github.com/pide-test/demo.git")
    ctx.base_sha = helpers.git(ctx.repo, "rev-parse", "HEAD")
    helpers.git(ctx.repo, "checkout", "-b", "feat/pr-panel")
    vim.fn.writefile(
      { "local a = 1", "local b = 2", "local c = 3", "return a + b + c + 1" },
      ctx.repo .. "/app.lua"
    )
    helpers.git(ctx.repo, "add", "app.lua")
    helpers.git(ctx.repo, "commit", "-m", "feat: branch commit")
    ctx.head_sha = helpers.git(ctx.repo, "rev-parse", "HEAD")

    ctx.restart = function()
      helpers.reset_all_modules()
      helpers.cleanup_nvim(orig_cwd)
      vim.g.mapleader = " "
      pide.setup({ agent = { command = ctx.cmd } })
    end

    fn(ctx)
  end)
end

local function parse_gh_vars(args)
  local vars = {}
  local i = 1
  while i <= #args do
    if (args[i] == "-f" or args[i] == "-F") and args[i + 1] then
      local k, v = args[i + 1]:match("^([^=]+)=(.*)$")
      if k then
        vars[k] = v
      end
      i = i + 2
    elseif args[i] == "--hostname" and args[i + 1] then
      vars._hostname = args[i + 1]
      i = i + 2
    else
      i = i + 1
    end
  end
  return vars
end

local function make_status_payload(head_sha, overrides)
  local base = {
    number = 42,
    url = "https://github.com/pide-test/demo/pull/42",
    title = "Fix review workflow",
    body = "Body",
    state = "OPEN",
    isDraft = false,
    reviewDecision = "CHANGES_REQUESTED",
    mergeStateStatus = "UNSTABLE",
    headRefName = "feat/pr-panel",
    headRefOid = head_sha,
    baseRefName = "main",
    baseRefOid = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
    statusCheckRollup = {
      {
        name = "lint",
        workflowName = "CI",
        status = "COMPLETED",
        conclusion = "SUCCESS",
        detailsUrl = "https://github.com/pide-test/demo/actions/runs/9001/job/101",
      },
      {
        name = "unit-tests",
        workflowName = "CI",
        status = "COMPLETED",
        conclusion = "FAILURE",
        detailsUrl = "https://github.com/pide-test/demo/actions/runs/9002/job/202",
      },
      {
        name = "deploy-preview",
        workflowName = "CI",
        status = "IN_PROGRESS",
        conclusion = vim.NIL,
        detailsUrl = "https://github.com/pide-test/demo/actions/runs/9003/job/303",
      },
    },
  }
  for k, v in pairs(overrides or {}) do
    base[k] = v
  end
  return vim.json.encode(base)
end

local function buf_text(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

local function find_picker_row(buf, needle)
  for idx, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if line:find(needle, 1, true) then
      return idx
    end
  end
  return nil
end

local function feed_normal(keys)
  local term = vim.api.nvim_replace_termcodes(keys, true, false, true)
  vim.api.nvim_feedkeys(term, "xt", false)
end

test("L4 entry points wire PidePrStatus, PidePrComments, and PR menu entries", function()
  pide.setup()
  local cmds = vim.api.nvim_get_commands({})
  assert(cmds.PidePrStatus ~= nil, ":PidePrStatus must be registered")
  assert(cmds.PidePrComments ~= nil, ":PidePrComments must be registered")

  local menus = require("pide.menus")
  local by_id = {}
  for _, item in ipairs(menus.list_items({})) do
    by_id[item.id] = item
  end
  assert(by_id.pr_status ~= nil, "pr_status menu item must be registered")
  assert(by_id.pr_comments ~= nil, "pr_comments menu item must be registered")
  assert(by_id.pr_investigate_ci ~= nil, "pr_investigate_ci menu item must be registered")
  pide.reset_all()
end)

test(
  "PR status panel renders metadata, checks, thread summary, availability, and keymaps",
  function()
    with_pr_workspace("pr-panel-render", function(ctx)
      local pr = require("pide.pr")
      local refresh_calls = 0

      pr.set_async_gh_runner(function(args, _, cb)
        if args[1] == "pr" and args[2] == "view" then
          refresh_calls = refresh_calls + 1
          cb({ ok = true, code = 0, stdout = make_status_payload(ctx.head_sha), stderr = "" })
          return
        end
        if args[1] == "pr" and args[2] == "checks" then
          cb({
            ok = true,
            code = 0,
            stdout = vim.json.encode({
              {
                name = "lint",
                workflow = "CI",
                bucket = "pass",
                state = "SUCCESS",
                link = "https://github.com/pide-test/demo/actions/runs/9001/job/101",
              },
              {
                name = "unit-tests",
                workflow = "CI",
                bucket = "fail",
                state = "FAILURE",
                link = "https://github.com/pide-test/demo/actions/runs/9002/job/202",
              },
              {
                name = "deploy-preview",
                workflow = "CI",
                bucket = "pending",
                state = "IN_PROGRESS",
                link = "https://github.com/pide-test/demo/actions/runs/9003/job/303",
              },
            }),
            stderr = "",
          })
          return
        end
        cb({ ok = false, code = 1, stderr = "unexpected async call" })
      end)

      pr.refresh_status(ctx.ws.id, { force = true })
      assert(refresh_calls == 1)

      local panel = assert(pr.open_status_panel(ctx.ws.id))
      assert(pr.current_status_panel() ~= nil)
      local text = buf_text(panel.buf)
      assert(text:find("Repo: pide-test/demo", 1, true), text)
      assert(text:find("PR: #42 Fix review workflow", 1, true), text)
      assert(text:find("https://github.com/pide-test/demo/pull/42", 1, true), text)
      assert(text:find("State: OPEN", 1, true), text)
      assert(text:find("Review: CHANGES_REQUESTED", 1, true), text)
      assert(text:find("Mergeability: UNSTABLE", 1, true), text)
      assert(text:find("[PASS] lint", 1, true), text)
      assert(text:find("[FAIL] unit-tests", 1, true), text)
      assert(text:find("[c] Review comments (preview & import) — available", 1, true), text)
      assert(text:find("[i] Investigate failed CI check — available", 1, true), text)

      -- Extensible action hook plugs cleanly into panel rendering and binds key on open panel.
      local custom_invoked = 0
      pr.register_panel_action({
        id = "custom_noop",
        key = "x",
        label = "Custom check",
        available = function()
          return false, "waiting for review"
        end,
        handler = function() end,
      })
      assert(
        buf_text(panel.buf):find("[x] Custom check — unavailable (waiting for review)", 1, true)
      )
      pr.register_panel_action({
        id = "custom_run",
        key = "y",
        label = "Custom runnable",
        available = true,
        handler = function()
          custom_invoked = custom_invoked + 1
        end,
      })

      -- Local keymaps: `y` runs custom action, `r` refreshes, `w` toggles Watch, `q` closes.
      vim.api.nvim_set_current_win(panel.win)
      feed_normal("y")
      assert(custom_invoked == 1, "expected y to invoke action registered while panel is open")
      feed_normal("r")
      assert(refresh_calls == 2, "expected r to refresh PR status")

      feed_normal("w")
      assert(pr.is_watching(ctx.ws.id) == true, "expected w to start Watch")
      feed_normal("w")
      assert(pr.is_watching(ctx.ws.id) == false, "expected second w to stop Watch")

      feed_normal("q")
      assert(pr.current_status_panel() == nil, "expected q to close PR status panel")
    end)
  end
)

test("fetch_review_comments paginates reviewThreads and per-thread replies separately", function()
  with_pr_workspace("pr-gql-pages", function(ctx)
    local pr = require("pide.pr")
    local calls = {}

    pr.set_gh_runner(function(args)
      local vars = parse_gh_vars(args)
      table.insert(calls, vars)
      assert(args[1] == "api" and args[2] == "graphql", "must prefer gh api graphql")

      if vars.threadId == "PRRT_1" then
        if vars.commentsCursor == "C_CUR_1" then
          return {
            ok = true,
            code = 0,
            stdout = vim.json.encode({
              data = {
                node = {
                  id = "PRRT_1",
                  isResolved = false,
                  isOutdated = false,
                  comments = {
                    pageInfo = { hasNextPage = true, endCursor = "C_CUR_2" },
                    nodes = {
                      {
                        id = "PRRC_2",
                        databaseId = 102,
                        body = "Second reply in thread 1",
                        url = "https://github.com/pide-test/demo/pull/42#discussion_r102",
                        path = "app.lua",
                        line = 2,
                        originalLine = 2,
                        diffHunk = "@@ -1,3 +1,3 @@\n local a = 1\n local b = 2",
                        outdated = false,
                        commit = { oid = ctx.head_sha },
                        originalCommit = { oid = ctx.head_sha },
                        author = { login = "bob" },
                        replyTo = { id = "PRRC_1", databaseId = 101 },
                      },
                    },
                  },
                },
              },
            }),
          }
        elseif vars.commentsCursor == "C_CUR_2" then
          return {
            ok = true,
            code = 0,
            stdout = vim.json.encode({
              data = {
                node = {
                  id = "PRRT_1",
                  isResolved = false,
                  isOutdated = false,
                  comments = {
                    pageInfo = { hasNextPage = false, endCursor = vim.NIL },
                    nodes = {
                      {
                        id = "PRRC_3",
                        databaseId = 103,
                        body = "Third reply in thread 1",
                        url = "https://github.com/pide-test/demo/pull/42#discussion_r103",
                        path = "app.lua",
                        line = vim.NIL,
                        originalLine = 2,
                        outdated = false,
                        commit = { oid = ctx.head_sha },
                        originalCommit = { oid = ctx.head_sha },
                        author = { login = "alice" },
                        replyTo = { id = "PRRC_1", databaseId = 101 },
                      },
                    },
                  },
                },
              },
            }),
          }
        end
      end

      if not vars.threadsCursor then
        return {
          ok = true,
          code = 0,
          stdout = vim.json.encode({
            data = {
              repository = {
                pullRequest = {
                  number = 42,
                  url = "https://github.com/pide-test/demo/pull/42",
                  reviewThreads = {
                    pageInfo = { hasNextPage = true, endCursor = "T_CUR_1" },
                    nodes = {
                      {
                        id = "PRRT_1",
                        isResolved = false,
                        isOutdated = false,
                        path = "app.lua",
                        line = 2,
                        originalLine = 2,
                        diffSide = "RIGHT",
                        comments = {
                          pageInfo = { hasNextPage = true, endCursor = "C_CUR_1" },
                          nodes = {
                            {
                              id = "PRRC_1",
                              databaseId = 101,
                              body = "Rename b for clarity",
                              url = "https://github.com/pide-test/demo/pull/42#discussion_r101",
                              path = "app.lua",
                              line = 2,
                              originalLine = 2,
                              diffHunk = "@@ -1,3 +1,3 @@\n local a = 1\n local b = 2",
                              outdated = false,
                              commit = { oid = ctx.head_sha },
                              originalCommit = { oid = ctx.head_sha },
                              author = { login = "alice" },
                              replyTo = vim.NIL,
                            },
                          },
                        },
                      },
                    },
                  },
                },
              },
            },
          }),
        }
      end

      assert(vars.threadsCursor == "T_CUR_1")
      return {
        ok = true,
        code = 0,
        stdout = vim.json.encode({
          data = {
            repository = {
              pullRequest = {
                number = 42,
                url = "https://github.com/pide-test/demo/pull/42",
                reviewThreads = {
                  pageInfo = { hasNextPage = false, endCursor = vim.NIL },
                  nodes = {
                    {
                      id = "PRRT_2",
                      isResolved = true,
                      isOutdated = false,
                      path = "app.lua",
                      line = 3,
                      originalLine = 3,
                      diffSide = "LEFT",
                      comments = {
                        pageInfo = { hasNextPage = false, endCursor = vim.NIL },
                        nodes = {
                          {
                            id = "PRRC_4",
                            databaseId = 104,
                            body = "Already resolved note",
                            url = "https://github.com/pide-test/demo/pull/42#discussion_r104",
                            path = "app.lua",
                            line = 3,
                            originalLine = 3,
                            outdated = false,
                            commit = { oid = ctx.head_sha },
                            originalCommit = { oid = ctx.head_sha },
                            author = { login = "carol" },
                            replyTo = vim.NIL,
                          },
                        },
                      },
                    },
                  },
                },
              },
            },
          },
        }),
      }
    end)

    local res, err = pr.fetch_review_comments(ctx.ws.id, {
      repo = "pide-test/demo",
      pr_number = 42,
    })
    assert(res ~= nil, tostring(err))
    assert(res.source == "graphql" and res.partial == false)
    assert(#calls == 4, "expected 2 thread pages + 2 reply pages, got " .. tostring(#calls))
    assert(#res.threads == 2)
    assert(res.threads[1].id == "PRRT_1" and res.threads[1].is_resolved == false)
    assert(#res.threads[1].comments == 3)
    assert(res.threads[1].comments[2].in_reply_to_id == "PRRC_1")
    assert(res.threads[1].comments[3].comment_id == "PRRC_3")
    assert(
      res.threads[1].comments[3].line == 2 and res.threads[1].comments[3].outdated == false,
      "non-outdated reply with nil node.line must fall back to thread line"
    )
    assert(res.threads[2].id == "PRRT_2" and res.threads[2].is_resolved == true)
    assert(res.threads[2].comments[1].side == "base")
    assert(res.summary.unresolved_threads == 1 and res.summary.resolved_threads == 1)
    assert(res.summary.unknown_threads == 0 and res.summary.total_comments == 4)
  end)
end)

test("partial permissions and missing isResolved keep thread resolution unknown", function()
  with_pr_workspace("pr-gql-partial", function(ctx)
    local pr = require("pide.pr")

    pr.set_gh_runner(function()
      return {
        ok = true,
        code = 0,
        stdout = vim.json.encode({
          data = {
            repository = {
              pullRequest = {
                number = 42,
                url = "https://github.com/pide-test/demo/pull/42",
                reviewThreads = {
                  pageInfo = { hasNextPage = false, endCursor = vim.NIL },
                  nodes = {
                    {
                      id = "PRRT_UNK",
                      isResolved = vim.NIL,
                      isOutdated = false,
                      path = "app.lua",
                      line = 1,
                      originalLine = 1,
                      diffSide = "RIGHT",
                      comments = {
                        pageInfo = { hasNextPage = false, endCursor = vim.NIL },
                        nodes = {
                          {
                            id = "PRRC_U1",
                            body = "Looks good now, thanks!",
                            url = "https://github.com/pide-test/demo/pull/42#discussion_r901",
                            path = "app.lua",
                            line = 1,
                            originalLine = 1,
                            author = { login = "reviewer1" },
                          },
                        },
                      },
                    },
                  },
                },
              },
            },
          },
          errors = {
            { type = "FORBIDDEN", message = "Resource not accessible by integration" },
          },
        }),
      }
    end)

    local res, err = pr.fetch_review_comments(ctx.ws.id, {
      repo = "pide-test/demo",
      pr_number = 42,
    })
    assert(res ~= nil, tostring(err))
    assert(res.partial == true)
    assert(#res.threads == 1)
    assert(res.threads[1].is_resolved == nil, "must never guess resolution when missing")
    assert(res.threads[1].resolution_status == "unknown")
    assert(res.comments[1].thread_resolved == nil)
    assert(res.comments[1].thread_resolution_status == "unknown")
    assert(res.summary.unknown_threads == 1)
    assert(res.summary.resolved_threads == 0 and res.summary.unresolved_threads == 0)
  end)
end)

test(
  "composite dedupe isolates same PR across repos/hosts and preserves local state on restart",
  function()
    with_pr_workspace("pr-dedupe-restart", function(ctx)
      local comments = require("pide.comments")
      local pr = require("pide.pr")
      local workspace = require("pide.workspace")

      local item_a = {
        host = "github.com",
        repo = "org/alpha",
        pr_number = 7,
        pr_url = "https://github.com/org/alpha/pull/7",
        thread_id = "T_A",
        thread_resolved = false,
        comment_id = "PRRC_SAME",
        author = "alice",
        body = "Alpha review note",
        url = "https://github.com/org/alpha/pull/7#discussion_r1",
        path = "app.lua",
        line = 2,
        original_line = 2,
        side = "RIGHT",
      }
      local item_b = vim.tbl_extend("force", {}, item_a, {
        repo = "org/beta",
        pr_url = "https://github.com/org/beta/pull/7",
        thread_id = "T_B",
        body = "Beta review note",
        url = "https://github.com/org/beta/pull/7#discussion_r1",
      })
      local item_ghe = vim.tbl_extend("force", {}, item_a, {
        host = "ghe.corp.example",
        pr_url = "https://ghe.corp.example/org/alpha/pull/7",
        thread_id = "T_GHE",
        body = "Enterprise review note",
        url = "https://ghe.corp.example/org/alpha/pull/7#discussion_r1",
      })

      local res1 = assert(pr.import_review_comments(ctx.ws.id, {
        fetched = { target = { repo = "org/alpha", pr_number = 7 }, comments = {} },
        items = { item_a, item_b, item_ghe },
        interactive = false,
      }))
      assert(#res1.imported == 3 and #res1.deduplicated == 0)

      local c_a = res1.imported[1]
      assert(comments.set_follow_up(c_a.id, "Local follow-up draft"))
      assert(comments.set_resolved(res1.imported[2].id))

      -- Repeated import with altered remote body must dedupe and preserve local state.
      local mutated_a = vim.tbl_extend("force", {}, item_a, {
        body = "Edited remote text",
        author = "mallory",
      })
      local res2 = assert(pr.import_review_comments(ctx.ws.id, {
        fetched = { target = { repo = "org/alpha", pr_number = 7 }, comments = {} },
        items = { mutated_a, item_b },
        interactive = false,
      }))
      assert(#res2.imported == 0 and #res2.deduplicated == 2)
      assert(c_a.draft_follow_up == "Local follow-up draft")
      assert(c_a.remote.author == "alice" and c_a.remote.body == "Alpha review note")
      assert(res1.imported[2].confirmation == "resolved")

      -- Restart Neovim and re-import: must still dedupe without overwriting draft.
      ctx.restart()
      local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
      local restored = comments.restore_workspace(ws2)
      assert(#restored == 3)

      local pr2 = require("pide.pr")
      local res3 = assert(pr2.import_review_comments(ws2.id, {
        fetched = { target = { repo = "org/alpha", pr_number = 7 }, comments = {} },
        items = { item_a, item_b, item_ghe },
        interactive = false,
      }))
      assert(#res3.imported == 0 and #res3.deduplicated == 3)
      local found_a = assert(require("pide.comments").find_by_remote(ws2.id, item_a))
      assert(found_a.draft_follow_up == "Local follow-up draft")
      assert(found_a.remote.author == "alice" and found_a.remote.body == "Alpha review note")
      local found_b = assert(require("pide.comments").find_by_remote(ws2.id, item_b))
      assert(found_b.confirmation == "resolved")
    end)
  end
)

test("outdated and unlocatable review lines retain original text and stay outdated", function()
  with_pr_workspace("pr-outdated", function(ctx)
    local comments = require("pide.comments")
    local pr = require("pide.pr")

    local outdated_item = {
      host = "github.com",
      repo = "pide-test/demo",
      pr_number = 42,
      thread_id = "PRRT_OLD",
      thread_resolved = false,
      comment_id = "PRRC_OLD",
      author = "alice",
      body = "This old line had a bug",
      url = "https://github.com/pide-test/demo/pull/42#discussion_r500",
      path = "app.lua",
      line = nil,
      original_line = 99,
      diff_hunk = "@@ -95,5 +95,5 @@\n local stale = old_call()",
      outdated = true,
      side = "RIGHT",
    }
    local missing_file_item = {
      host = "github.com",
      repo = "pide-test/demo",
      pr_number = 42,
      thread_id = "PRRT_MISS",
      thread_resolved = nil,
      comment_id = "PRRC_MISS",
      author = "bob",
      body = "Deleted file comment",
      url = "https://github.com/pide-test/demo/pull/42#discussion_r501",
      path = "removed.lua",
      line = 12,
      original_line = 12,
      diff_hunk = "@@ -10,3 +10,3 @@\n return old_val",
      outdated = false,
      side = "RIGHT",
    }

    local res = assert(pr.import_review_comments(ctx.ws.id, {
      fetched = { target = { repo = "pide-test/demo", pr_number = 42 }, comments = {} },
      items = { outdated_item, missing_file_item },
      interactive = false,
    }))
    assert(#res.imported == 2)

    local c1, c2 = res.imported[1], res.imported[2]
    assert(c1.anchor == "outdated" and c1.remote.body == "This old line had a bug")
    assert(c1.snapshot.quote:find("old_call", 1, true), "must preserve diff hunk snippet")
    assert(c2.anchor == "outdated" and c2.remote.body == "Deleted file comment")

    comments.relocate_workspace(ctx.ws.id, { c1.id, c2.id }, { sync = true })
    assert(comments.get(c1.id, ctx.ws.id).anchor == "outdated")
    assert(comments.get(c2.id, ctx.ws.id).anchor == "outdated")
  end)
end)

test("interactive import picker supports cancel, single-item, and import-all", function()
  with_pr_workspace("pr-import-picker", function(ctx)
    local comments = require("pide.comments")
    local pr = require("pide.pr")

    local fetched = {
      ok = true,
      source = "graphql",
      partial = false,
      target = { host = "github.com", repo = "pide-test/demo", pr_number = 42 },
      threads = {},
      summary = {
        total_threads = 1,
        unresolved_threads = 1,
        resolved_threads = 0,
        unknown_threads = 0,
        total_comments = 2,
      },
      comments = {
        {
          host = "github.com",
          repo = "pide-test/demo",
          pr_number = 42,
          thread_id = "T1",
          thread_resolved = false,
          thread_resolution_status = "unresolved",
          comment_id = "R1",
          author = "alice",
          body = "First note",
          url = "https://github.com/pide-test/demo/pull/42#discussion_r1",
          path = "app.lua",
          line = 1,
          original_line = 1,
          side = "RIGHT",
          outdated = false,
        },
        {
          host = "github.com",
          repo = "pide-test/demo",
          pr_number = 42,
          thread_id = "T1",
          thread_resolved = false,
          thread_resolution_status = "unresolved",
          comment_id = "R2",
          in_reply_to_id = "R1",
          is_reply = true,
          author = "bob",
          body = "Second reply",
          url = "https://github.com/pide-test/demo/pull/42#discussion_r2",
          path = "app.lua",
          line = 1,
          original_line = 1,
          side = "RIGHT",
          outdated = false,
        },
      },
    }

    -- Cancel imports nothing.
    local cancelled = false
    local p1 = assert(pr.import_review_comments(ctx.ws.id, {
      fetched = fetched,
      silent = true,
      on_cancel = function()
        cancelled = true
      end,
    }))
    assert(p1.picker and p1.picker.is_open())
    feed_normal("<Esc>")
    assert(cancelled == true and #comments.list(ctx.ws.id) == 0)

    -- Single-item selection imports only that comment with thread linkage intact.
    local single_res = nil
    local p2 = assert(pr.import_review_comments(ctx.ws.id, {
      fetched = fetched,
      silent = true,
      on_import = function(r)
        single_res = r
      end,
    }))
    local row_r2 = assert(find_picker_row(p2.picker.buf, "Second reply"))
    vim.api.nvim_win_set_cursor(p2.picker.win, { row_r2, 0 })
    feed_normal("<CR>")
    assert(single_res and #single_res.imported == 1)
    assert(single_res.imported[1].remote.comment_id == "R2")
    assert(single_res.imported[1].remote.in_reply_to_id == "R1")
    assert(single_res.imported[1].remote.thread_id == "T1")

    -- Import all imports remaining comment and deduplicates already-imported one.
    local all_res = nil
    local p3 = assert(pr.import_review_comments(ctx.ws.id, {
      fetched = fetched,
      silent = true,
      on_import = function(r)
        all_res = r
      end,
    }))
    local row_all = assert(find_picker_row(p3.picker.buf, "Import all"))
    vim.api.nvim_win_set_cursor(p3.picker.win, { row_all, 0 })
    feed_normal("<CR>")
    assert(all_res and #all_res.imported == 1 and #all_res.deduplicated == 1)
    assert(#comments.list(ctx.ws.id) == 2)
  end)
end)

test(
  "imported PR comment requires local follow-up before dispatch and performs zero remote writes",
  function()
    with_pr_workspace("pr-followup-gating", function(ctx)
      local comments = require("pide.comments")
      local pr = require("pide.pr")
      local thread = require("pide.thread")

      local remote_calls = 0
      pr.set_gh_runner(function()
        remote_calls = remote_calls + 1
        return { ok = false, code = 1, error = "remote writes forbidden" }
      end)
      pr.set_async_gh_runner(function(_, _, cb)
        remote_calls = remote_calls + 1
        cb({ ok = false, code = 1, error = "remote writes forbidden" })
      end)
      pr.set_push_runner(function()
        remote_calls = remote_calls + 1
        return { ok = false, code = 1, error = "remote push forbidden" }
      end)

      local c = assert(comments.import_pr_review_comment(ctx.ws.id, {
        host = "github.com",
        repo = "pide-test/demo",
        pr_number = 42,
        pr_url = "https://github.com/pide-test/demo/pull/42",
        thread_id = "PRRT_1",
        thread_resolved = false,
        comment_id = "PRRC_1",
        author = "alice",
        body = "Handle nil input safely",
        url = "https://github.com/pide-test/demo/pull/42#discussion_r101",
        path = "app.lua",
        line = 2,
        original_line = 2,
        side = "RIGHT",
      }))

      assert(c.origin == "pr_review" and c.persisted == "sent" and c.confirmation == "pending")
      assert(c.selected == false and comments.is_sendable(c) == false)

      local _, sel_err = comments.toggle_selected(c.id, ctx.ws.id)
      assert(sel_err ~= nil, "must block selecting imported comment without follow-up")
      local _, edit_err = comments.edit_draft(c.id, "overwrite attempt", ctx.ws.id)
      assert(edit_err ~= nil, "must keep remote body immutable")
      local _, send_err = comments.send_comments({
        ws_id = ctx.ws.id,
        comment_ids = { c.id },
        notify = false,
      })
      assert(send_err == "no sendable comments")
      local _, sub_err = comments.dispatch_subagent(ctx.ws.id, { c.id }, { notify = false })
      assert(sub_err == "no sendable comments")

      -- Adding local follow-up unlocks selection and Thread dispatch.
      assert(comments.set_follow_up(c.id, "Add nil guard and unit test", ctx.ws.id))
      assert(c.selected == true and comments.is_sendable(c) == true)

      local prompt = comments.protocol.format_batch_prompt({ c }, nil)
      assert(prompt:find("PR Review Source: pide-test/demo#42 by @alice", 1, true), prompt)
      assert(prompt:find("Handle nil input safely", 1, true), prompt)
      assert(prompt:find("https://github.com/pide-test/demo/pull/42#discussion_r101", 1, true))
      assert(prompt:find("Follow-up: Add nil guard and unit test", 1, true), prompt)

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "PR Fix Thread" }))
      local sent, err = comments.send_comments({
        ws_id = ctx.ws.id,
        comment_ids = { c.id },
        target_thread_id = th.id,
        notify = false,
      })
      assert(sent ~= nil, tostring(err))
      helpers.wait_for(function()
        local cur = comments.get(c.id, ctx.ws.id)
        return cur and #cur.messages >= 2 and not comments.inflight_status(cur)
      end, 10000, "waiting for Thread reply on PR comment")

      -- Second local follow-up dispatched to Subagent.
      assert(comments.set_follow_up(c.id, "Verify edge cases in subagent", ctx.ws.id))
      local sub_res, sub_dispatch_err = comments.dispatch_subagent(ctx.ws.id, { c.id }, {
        mode = "combined",
        workspace = { mode = "current" },
        parent_thread_id = th.id,
        notify = false,
        spawn_opts = { command = ctx.cmd, silent = true },
      })
      assert(sub_res ~= nil, tostring(sub_dispatch_err))
      helpers.wait_for(function()
        local cur = comments.get(c.id, ctx.ws.id)
        return cur and #cur.messages >= 4 and not comments.inflight_status(cur)
      end, 10000, "waiting for Subagent reply on PR comment")

      -- Local resolve and reopen stay strictly local with zero remote calls.
      assert(comments.set_resolved(c.id, ctx.ws.id))
      assert(comments.get(c.id, ctx.ws.id).confirmation == "resolved")
      assert(comments.reopen(c.id, ctx.ws.id))
      assert(comments.get(c.id, ctx.ws.id).confirmation == "pending")
      assert(remote_calls == 0, "expected 0 remote writes, got " .. tostring(remote_calls))
    end)
  end
)

test(
  "investigate_ci extracts bounded failed Actions log and cancels without dispatching",
  function()
    with_pr_workspace("pr-ci-cancel", function(ctx)
      local pr = require("pide.pr")
      local subagents = require("pide.subagents")
      local thread = require("pide.thread")

      local log_calls = {}
      local big_lines = {}
      for i = 1, 200 do
        table.insert(
          big_lines,
          string.format("test-job\tRun tests\t2026-01-01T00:00:%02dZ line %d", i % 60, i)
        )
      end
      table.insert(big_lines, "test-job\tRun tests\tAssertion failed in app_spec.lua:12")

      pr.set_gh_runner(function(args)
        table.insert(log_calls, vim.list_slice(args))
        if args[1] == "run" and args[2] == "view" then
          return {
            ok = true,
            code = 0,
            stdout = table.concat(big_lines, "\n"),
            stderr = "",
          }
        end
        return { ok = false, code = 1, stderr = "unexpected" }
      end)

      local existing_th = assert(thread.create({ ws_id = ctx.ws.id, title = "Untouched Thread" }))
      local status = {
        status = "ready",
        pr = {
          number = 42,
          base_repo = "pide-test/demo",
          url = "https://github.com/pide-test/demo/pull/42",
          head_sha = ctx.head_sha,
        },
        checks = {
          state = "failed",
          failed = 1,
          items = {
            {
              name = "unit-tests",
              workflow = "CI",
              bucket = "fail",
              state = "FAILURE",
              url = "https://github.com/pide-test/demo/actions/runs/9002/job/202",
            },
          },
        },
      }

      local cancelled = false
      local res, err = pr.investigate_ci(ctx.ws.id, {
        status = status,
        max_lines = 20,
        silent = true,
        on_cancel = function()
          cancelled = true
        end,
      })
      assert(res ~= nil, tostring(err))
      assert(res.picker and res.picker.is_open())
      assert(#log_calls == 1 and log_calls[1][3] == "9002" and log_calls[1][6] == "--log-failed")
      assert(res.report.log_available == true and res.report.log_truncated == true)
      assert(res.report.failed_steps[1] == "test-job / Run tests")
      assert(res.report.head_sha == ctx.head_sha)
      assert(res.report.log_excerpt:find("Assertion failed in app_spec.lua:12", 1, true))

      -- Cancel via Esc dispatches nothing to Thread or Subagent.
      feed_normal("<Esc>")
      assert(cancelled == true)
      assert(#existing_th.messages == 0, "cancel must not attach logs to existing Thread")
      assert(#subagents.list(ctx.ws.id) == 0, "cancel must not spawn subagent")
    end)
  end
)

test("investigate_ci attaches log only to chosen Follow-up Thread or chosen Subagent", function()
  with_pr_workspace("pr-ci-dispatch", function(ctx)
    local pr = require("pide.pr")
    local subagents = require("pide.subagents")
    local thread = require("pide.thread")

    pr.set_gh_runner(function(args)
      if args[1] == "run" and args[2] == "view" then
        return {
          ok = true,
          code = 0,
          stdout = "build\tCompile\tERROR: missing symbol foo",
          stderr = "",
        }
      end
      return { ok = false, code = 1, stderr = "unexpected" }
    end)

    local th_target = assert(thread.create({ ws_id = ctx.ws.id, title = "Target CI Thread" }))
    local th_other = assert(thread.create({ ws_id = ctx.ws.id, title = "Other Thread" }))
    local status = {
      status = "ready",
      pr = {
        number = 42,
        base_repo = "pide-test/demo",
        url = "https://github.com/pide-test/demo/pull/42",
        head_sha = ctx.head_sha,
      },
      checks = {
        state = "failed",
        failed = 1,
        items = {
          {
            name = "build",
            workflow = "CI",
            bucket = "fail",
            state = "FAILURE",
            url = "https://github.com/pide-test/demo/actions/runs/9010",
          },
        },
      },
    }

    -- Follow-up dispatches only to chosen target Thread.
    local fu_res, fu_err = pr.investigate_ci(ctx.ws.id, {
      status = status,
      dispatch = "follow_up",
      target_thread_id = th_target.id,
      silent = true,
    })
    assert(fu_res ~= nil and fu_res.dispatched == true, tostring(fu_err))
    assert(fu_res.thread.id == th_target.id)
    helpers.wait_for(function()
      return #th_target.messages >= 1
    end, 10000, "waiting for target thread message")
    assert(th_target.messages[1].text:find("ERROR: missing symbol foo", 1, true))
    assert(#th_other.messages == 0, "unrelated Thread must not receive CI logs")
    assert(#subagents.list(ctx.ws.id) == 0, "Follow-up must not spawn subagent")

    -- Subagent dispatches only to newly spawned subagent with logs attached.
    local sub_res, sub_err = pr.investigate_ci(ctx.ws.id, {
      status = status,
      dispatch = "subagent",
      auto_submit = true,
      workspace = { mode = "current" },
      parent_thread_id = th_target.id,
      spawn_opts = { command = ctx.cmd, silent = true },
      silent = true,
    })
    assert(sub_res ~= nil and sub_res.dispatched == true, tostring(sub_err))
    assert(sub_res.spawn and sub_res.spawn.run ~= nil)
    assert(sub_res.spawn.task_package.instructions:find("ERROR: missing symbol foo", 1, true))
    helpers.wait_for(function()
      local run = subagents.get(sub_res.spawn.run.run_id)
      return run and run.status ~= "running" and run.status ~= "queued"
    end, 10000, "waiting for CI subagent run to finish")
    assert(#th_other.messages == 0, "unrelated Thread must remain untouched after subagent spawn")
  end)
end)

test(
  "investigate_ci preserves source link and reason for non-Actions and unreadable logs",
  function()
    with_pr_workspace("pr-ci-fallback", function(ctx)
      local pr = require("pide.pr")
      local gh_calls = 0

      pr.set_gh_runner(function(args)
        gh_calls = gh_calls + 1
        if args[1] == "run" and args[2] == "view" then
          return { ok = false, code = 1, stderr = "HTTP 403: logs expired or forbidden" }
        end
        return { ok = false, code = 1, stderr = "unexpected" }
      end)

      -- Non-Actions external check never invokes `gh run view`.
      local ext_res, ext_err = pr.investigate_ci(ctx.ws.id, {
        status = {
          status = "ready",
          pr = {
            number = 42,
            base_repo = "pide-test/demo",
            url = "https://github.com/pide-test/demo/pull/42",
            head_sha = ctx.head_sha,
          },
        },
        check = {
          name = "circleci/build",
          bucket = "fail",
          state = "FAILURE",
          url = "https://circleci.com/gh/pide-test/demo/1234",
        },
        interactive = false,
        silent = true,
      })
      assert(ext_res ~= nil and ext_res.dispatched == false, tostring(ext_err))
      assert(gh_calls == 0, "non-Actions check must not call gh run view")
      assert(ext_res.report.is_actions == false and ext_res.report.log_available == false)
      assert(ext_res.report.log_source == "https://circleci.com/gh/pide-test/demo/1234")
      assert(ext_res.report.log_reason:find("not a GitHub Actions", 1, true))

      -- Unreadable Actions log preserves source URL and clear error reason.
      local unavail_res, unavail_err = pr.investigate_ci(ctx.ws.id, {
        status = {
          status = "ready",
          pr = {
            number = 42,
            base_repo = "pide-test/demo",
            url = "https://github.com/pide-test/demo/pull/42",
            head_sha = ctx.head_sha,
          },
        },
        check = {
          name = "integration",
          workflow = "CI",
          bucket = "fail",
          state = "FAILURE",
          url = "https://github.com/pide-test/demo/actions/runs/9099",
        },
        interactive = false,
        silent = true,
      })
      assert(unavail_res ~= nil and unavail_res.dispatched == false, tostring(unavail_err))
      assert(gh_calls == 1)
      assert(unavail_res.report.is_actions == true and unavail_res.report.log_available == false)
      assert(unavail_res.report.log_source == "https://github.com/pide-test/demo/actions/runs/9099")
      assert(unavail_res.report.log_reason:find("403", 1, true))
    end)
  end
)

test("PR panel c and i keymaps trigger comments import and CI investigation", function()
  with_pr_workspace("pr-panel-ci-keys", function(ctx)
    local pr = require("pide.pr")
    local ui = require("pide.ui")

    pr.set_async_gh_runner(function(args, _, cb)
      if args[1] == "pr" and args[2] == "view" then
        cb({ ok = true, code = 0, stdout = make_status_payload(ctx.head_sha), stderr = "" })
        return
      end
      if args[1] == "api" and args[2] == "graphql" then
        cb({
          ok = true,
          code = 0,
          stdout = vim.json.encode({
            data = {
              repository = {
                pullRequest = {
                  number = 42,
                  url = "https://github.com/pide-test/demo/pull/42",
                  reviewThreads = {
                    pageInfo = { hasNextPage = false, endCursor = vim.NIL },
                    nodes = {
                      {
                        id = "PRRT_KEY",
                        isResolved = false,
                        path = "app.lua",
                        line = 1,
                        originalLine = 1,
                        diffSide = "RIGHT",
                        comments = {
                          pageInfo = { hasNextPage = false, endCursor = vim.NIL },
                          nodes = {
                            {
                              id = "PRRC_KEY",
                              body = "Panel keymap comment",
                              url = "https://github.com/pide-test/demo/pull/42#discussion_r77",
                              path = "app.lua",
                              line = 1,
                              originalLine = 1,
                              author = { login = "alice" },
                            },
                          },
                        },
                      },
                    },
                  },
                },
              },
            },
          }),
          stderr = "",
        })
        return
      end
      if args[1] == "run" and args[2] == "view" then
        cb({
          ok = true,
          code = 0,
          stdout = "unit-tests\tRun suite\tFAIL test_a",
          stderr = "",
        })
        return
      end
      cb({ ok = false, code = 1, stderr = "unexpected call" })
    end)

    pr.refresh_status(ctx.ws.id, { force = true })
    ui._click_pr_status()
    local panel = assert(pr.current_status_panel())
    assert(
      buf_text(panel.buf):find("Review Threads: not fetched", 1, true),
      "expected initial unfetched review threads summary"
    )
    vim.api.nvim_set_current_win(panel.win)

    -- `c` opens preview picker; cancelling with Esc (0 imported) still refreshes panel.
    feed_normal("c")
    assert(#ui.floats.active_floats() > 0, "c must open review comments preview picker")
    feed_normal("<Esc>")
    helpers.wait_for(function()
      return buf_text(panel.buf):find(
        "Review Threads: 1 unresolved · 0 resolved · 0 unknown (1 comments)",
        1,
        true
      ) ~= nil
    end, 2000, "expected panel to refresh Review Threads summary after fetch")

    -- `i` opens CI investigation picker; cancel with Esc.
    vim.api.nvim_set_current_win(panel.win)
    feed_normal("i")
    assert(#ui.floats.active_floats() > 0, "i must open CI investigation picker")
    feed_normal("<Esc>")
  end)
end)

test("LEFT-side PR comment resolves base_ref from baseRefOid/status or marks outdated", function()
  with_pr_workspace("pr-left-base-ref", function(ctx)
    local comments = require("pide.comments")
    local pr = require("pide.pr")

    -- 1) GraphQL baseRefOid resolves LEFT comment against base commit content (not HEAD).
    pr.set_gh_runner(function(args)
      assert(args[1] == "api" and args[2] == "graphql")
      return {
        ok = true,
        code = 0,
        stdout = vim.json.encode({
          data = {
            repository = {
              pullRequest = {
                number = 42,
                url = "https://github.com/pide-test/demo/pull/42",
                baseRefOid = ctx.base_sha,
                reviewThreads = {
                  pageInfo = { hasNextPage = false, endCursor = vim.NIL },
                  nodes = {
                    {
                      id = "PRRT_LEFT_1",
                      isResolved = false,
                      isOutdated = false,
                      path = "app.lua",
                      line = 4,
                      originalLine = 4,
                      diffSide = "LEFT",
                      comments = {
                        pageInfo = { hasNextPage = false, endCursor = vim.NIL },
                        nodes = {
                          {
                            id = "PRRC_LEFT_1",
                            body = "Why remove the original return?",
                            url = "https://github.com/pide-test/demo/pull/42#discussion_r801",
                            path = "app.lua",
                            line = 4,
                            originalLine = 4,
                            diffHunk = "@@ -1,4 +1,4 @@\n"
                              .. "-return a + b + c\n+return a + b + c + 1",
                            outdated = false,
                            commit = { oid = ctx.head_sha },
                            originalCommit = { oid = ctx.head_sha },
                            author = { login = "alice" },
                          },
                        },
                      },
                    },
                  },
                },
              },
            },
          },
        }),
      }
    end)

    local res1 = assert(pr.import_review_comments(ctx.ws.id, {
      repo = "pide-test/demo",
      pr_number = 42,
      interactive = false,
    }))
    assert(#res1.imported == 1)
    local c_base = res1.imported[1]
    assert(c_base.side == "base" and c_base.base_ref == ctx.base_sha)
    assert(c_base.anchor == "anchored")
    assert(c_base.quote == "return a + b + c", "must quote base_sha, not HEAD: " .. c_base.quote)

    -- 2) Fallback to cached pr_status.pr.base_sha when GraphQL omits baseRefOid.
    pr.set_async_gh_runner(function(args, _, cb)
      if args[1] == "pr" and args[2] == "view" then
        cb({
          ok = true,
          code = 0,
          stdout = make_status_payload(ctx.head_sha, { baseRefOid = ctx.base_sha }),
          stderr = "",
        })
        return
      end
      cb({ ok = false, code = 1, stderr = "unexpected" })
    end)
    pr.refresh_status(ctx.ws.id, { force = true })

    local res2 = assert(pr.import_review_comments(ctx.ws.id, {
      fetched = { target = { repo = "pide-test/demo", pr_number = 42 }, comments = {} },
      items = {
        {
          host = "github.com",
          repo = "pide-test/demo",
          pr_number = 42,
          thread_id = "PRRT_LEFT_2",
          thread_resolved = false,
          comment_id = "PRRC_LEFT_2",
          author = "bob",
          body = "Fallback base_sha check",
          url = "https://github.com/pide-test/demo/pull/42#discussion_r802",
          path = "app.lua",
          line = 4,
          original_line = 4,
          side = "LEFT",
          original_commit_id = ctx.head_sha,
        },
      },
      interactive = false,
    }))
    assert(#res2.imported == 1)
    local c_fallback = res2.imported[1]
    assert(c_fallback.side == "base" and c_fallback.base_ref == ctx.base_sha)
    assert(c_fallback.anchor == "anchored" and c_fallback.quote == "return a + b + c")

    -- 3) Missing/unresolvable base_ref never falls back to original_commit_id or HEAD.
    local c_unres = assert(comments.import_pr_review_comment(ctx.ws.id, {
      host = "github.com",
      repo = "pide-test/demo",
      pr_number = 42,
      thread_id = "PRRT_LEFT_3",
      thread_resolved = false,
      comment_id = "PRRC_LEFT_3",
      author = "carol",
      body = "Unresolvable base side",
      url = "https://github.com/pide-test/demo/pull/42#discussion_r803",
      path = "app.lua",
      line = 4,
      original_line = 4,
      side = "LEFT",
      commit_id = ctx.head_sha,
      original_commit_id = ctx.head_sha,
      diff_hunk = "@@ -3,2 +3,2 @@\n local c = 3\n-return old_base_expr()",
    }))
    assert(c_unres.side == "base" and c_unres.base_ref == nil)
    assert(c_unres.anchor == "outdated")
    assert(
      c_unres.quote:find("old_base_expr()", 1, true),
      "must keep diff_hunk excerpt when base_ref is unresolvable: " .. tostring(c_unres.quote)
    )
    assert(not c_unres.quote:find("a + b + c + 1", 1, true), "must never quote HEAD")
  end)
end)

test("review comments cache evicts on workspace events and guards non-ready PR status", function()
  with_pr_workspace("pr-comments-cache", function(ctx)
    local pr = require("pide.pr")
    local workspace = require("pide.workspace")

    local status_mode = "ready"
    pr.set_async_gh_runner(function(args, _, cb)
      if args[1] == "pr" and args[2] == "view" then
        if status_mode == "ready" then
          cb({ ok = true, code = 0, stdout = make_status_payload(ctx.head_sha), stderr = "" })
        else
          cb({ ok = false, code = 1, stderr = "no pull requests found for branch" })
        end
        return
      end
      cb({ ok = false, code = 1, stderr = "unexpected" })
    end)
    pr.set_gh_runner(function(args)
      assert(args[1] == "api" and args[2] == "graphql")
      return {
        ok = true,
        code = 0,
        stdout = vim.json.encode({
          data = {
            repository = {
              pullRequest = {
                number = 42,
                url = "https://github.com/pide-test/demo/pull/42",
                reviewThreads = {
                  pageInfo = { hasNextPage = false, endCursor = vim.NIL },
                  nodes = {},
                },
              },
            },
          },
        }),
      }
    end)

    pr.refresh_status(ctx.ws.id, { force = true })
    assert(pr.fetch_review_comments(ctx.ws.id, { repo = "pide-test/demo", pr_number = 42 }))
    assert(pr.get_cached_review_comments(ctx.ws.id) ~= nil)

    -- Stale status guard: non-ready status returns nil from cache lookup.
    status_mode = "no_pr"
    pr.refresh_status(ctx.ws.id, { force = true })
    assert(pr.get_cached_review_comments(ctx.ws.id) == nil, "must return nil when status ~= ready")

    -- Restore ready status, then switch branch and refresh workspace status to evict cache.
    status_mode = "ready"
    pr.refresh_status(ctx.ws.id, { force = true })
    assert(pr.get_cached_review_comments(ctx.ws.id) ~= nil)

    helpers.git(ctx.repo, "checkout", "-b", "feat/other-branch")
    workspace.refresh_status_async(ctx.ws.id)
    helpers.wait_for(function()
      return pr.get_cached_review_comments(ctx.ws.id) == nil
    end, 3000, "branch switch must evict cached review comments")

    -- Archive also evicts cache.
    helpers.git(ctx.repo, "checkout", "feat/pr-panel")
    workspace.refresh_status_async(ctx.ws.id)
    helpers.wait_for(function()
      local w = workspace.get(ctx.ws.id)
      return w and w.branch == "feat/pr-panel"
    end, 3000, "waiting for branch status sync")
    pr.refresh_status(ctx.ws.id, { force = true })
    assert(pr.fetch_review_comments(ctx.ws.id, { repo = "pide-test/demo", pr_number = 42 }))
    assert(pr.get_cached_review_comments(ctx.ws.id) ~= nil)
    assert(workspace.archive(ctx.ws.id, { force = true }))
    assert(pr.get_cached_review_comments(ctx.ws.id) == nil, "archive must evict cached comments")
  end)
end)

test("investigate_ci prefixes non-github.com host on gh run view --repo", function()
  with_pr_workspace("pr-ci-ghe-host", function(ctx)
    local pr = require("pide.pr")
    local captured_args = nil

    pr.set_gh_runner(function(args)
      captured_args = vim.list_slice(args)
      return { ok = true, code = 0, stdout = "build\tTest\tFAIL ghe", stderr = "" }
    end)

    local res, err = pr.investigate_ci(ctx.ws.id, {
      status = {
        status = "ready",
        pr = {
          number = 42,
          base_repo = "pide-test/demo",
          url = "https://ghe.corp.example/pide-test/demo/pull/42",
          head_sha = ctx.head_sha,
        },
      },
      check = {
        name = "ghe-ci",
        bucket = "fail",
        state = "FAILURE",
        url = "https://ghe.corp.example/pide-test/demo/actions/runs/9055/job/555",
      },
      interactive = false,
      silent = true,
    })
    assert(res ~= nil and res.report.log_available == true, tostring(err))
    assert(captured_args ~= nil)
    assert(captured_args[1] == "run" and captured_args[2] == "view" and captured_args[3] == "9055")
    assert(captured_args[4] == "--repo" and captured_args[5] == "ghe.corp.example/pide-test/demo")
    assert(captured_args[6] == "--log-failed")
  end)
end)

test("REST fallback preserves reply linkage and marks thread resolution unknown", function()
  with_pr_workspace("pr-rest-fallback", function(ctx)
    local pr = require("pide.pr")

    pr.set_gh_runner(function(args)
      if args[1] == "api" and args[2] == "graphql" then
        return { ok = false, code = 1, stderr = "HTTP 403: GraphQL forbidden" }
      end
      if args[1] == "api" and args[2]:find("pulls/42/comments", 1, true) then
        return {
          ok = true,
          code = 0,
          stdout = vim.json.encode({
            {
              id = 501,
              node_id = "PRRC_REST_1",
              body = "Top level REST comment",
              path = "app.lua",
              line = 2,
              original_line = 2,
              side = "RIGHT",
              user = { login = "alice" },
              html_url = "https://github.com/pide-test/demo/pull/42#discussion_r501",
            },
            {
              id = 502,
              node_id = "PRRC_REST_2",
              in_reply_to_id = 501,
              body = "Reply saying done",
              path = "app.lua",
              line = 2,
              original_line = 2,
              side = "RIGHT",
              user = { login = "bob" },
              html_url = "https://github.com/pide-test/demo/pull/42#discussion_r502",
            },
          }),
        }
      end
      return { ok = false, code = 1, stderr = "unexpected" }
    end)

    local res, err = pr.fetch_review_comments(ctx.ws.id, {
      repo = "pide-test/demo",
      pr_number = 42,
    })
    assert(res ~= nil, tostring(err))
    assert(res.source == "rest_fallback" and res.partial == true)
    assert(#res.threads == 1 and #res.comments == 2)
    assert(res.threads[1].is_resolved == nil and res.threads[1].resolution_status == "unknown")
    assert(res.comments[2].in_reply_to_id == "501")
    assert(res.summary.unknown_threads == 1 and res.summary.resolved_threads == 0)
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

print(string.format("pr review & ci tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
