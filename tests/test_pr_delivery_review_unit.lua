local pr_comments = require("pide.pr.comments")
local pr_delivery = require("pide.pr.delivery")
local pr_gh = require("pide.pr.gh")
local pr_investigate = require("pide.pr.investigate")
local pr_preflight = require("pide.pr.preflight")
local pr_status = require("pide.pr.status")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")
local fx = dofile(tests_dir .. "/pr_fixtures.lua")

local suite = helpers.new_suite("pr.delivery, pr.comments & pr.investigate unit")

suite.test(
  "delivery confirmation builders populate operation-specific fields and validate method",
  function()
    local info = {
      ws_id = "ws-1",
      root = "/repo",
      remote = "origin",
      push_url = "https://github.com/pide-test/demo.git",
      target_repo = "pide-test/demo",
      source_repo = "pide-test/demo",
      branch = "feat/demo",
      target_ref = "refs/heads/feat/demo",
      base_branch = "main",
      head_sha = fx.SHA_A,
      remote_head_sha = fx.SHA_A,
      remote_ref_sha = fx.SHA_A,
      pr = {
        number = 42,
        url = "https://github.com/pide-test/demo/pull/42",
        base_ref = "main",
        state = "OPEN",
        draft = true,
      },
    }

    local mr = pr_delivery.build_mark_ready_confirmation(info, { confirmation_id = "c-mr" })
    helpers.assert_eq(mr.operation, "mark_ready")
    helpers.assert_eq(mr.remote_draft, true)
    helpers.assert_eq(mr.confirmation_id, "c-mr")

    local mg = pr_delivery.build_merge_confirmation(info, "squash")
    helpers.assert_eq(mg.operation, "merge")
    helpers.assert_eq(mg.merge_method, "squash")
    helpers.assert_eq(pcall(pr_delivery.build_merge_confirmation, info, "invalid"), false)

    helpers.assert_eq(pr_delivery.build_reopen_confirmation(info).operation, "reopen")
    local del = pr_delivery.build_delete_remote_branch_confirmation(info)
    helpers.assert_eq(del.operation, "delete_remote_branch")
    helpers.assert_eq(del.source_repo, "pide-test/demo")
    helpers.assert_eq(del.remote_ref_sha, fx.SHA_A)
  end
)

suite.test(
  "delivery execute_* rejects unauthorized, missing, cross-op, and replayed confirmations",
  function()
    fx.with_unit_env({}, function(env)
      local mock = fx.make_gh_router()
      pr_gh.set_runner(mock.gh_runner)
      pr_gh.set_delete_branch_runner(mock.delete_runner)

      local unauth, err =
        pr_delivery.execute_merge(env.ws.id, { method = "squash", authorized = false })
      helpers.assert_eq(unauth.outcome, "unauthorized")
      helpers.assert_eq(err, "pr_submit_unauthorized")

      local miss = pr_delivery.execute_mark_ready(env.ws.id, { authorized = true })
      helpers.assert_eq(miss.outcome, "confirmation_missing")

      local pf = pr_preflight.inspect_merge(env.ws.id)
      local snap = pr_delivery.build_merge_confirmation(pf, "rebase")
      local cross = pr_delivery.execute_delete_remote_branch(env.ws.id, {
        authorized = true,
        confirmation = snap,
      })
      helpers.assert_eq(cross.outcome, "confirmation_mismatch")

      local replay = pr_delivery.execute_merge(env.ws.id, {
        authorized = true,
        method = "rebase",
        confirmation = snap,
      })
      helpers.assert_eq(replay.outcome, "confirmation_invalidated")
      helpers.assert_eq(#mock.calls.merge, 0)
      helpers.assert_eq(#mock.calls.delete_branch, 0)
    end)
  end
)

suite.test(
  "execute_mark_ready verifies draft->ready transition and handles unknown without retry",
  function()
    fx.with_unit_env({}, function(env)
      local is_draft = true
      local mock = fx.make_gh_router({
        on_view = function()
          return { ok = true, code = 0, stdout = fx.pr_json({ isDraft = is_draft }) }
        end,
        on_ready = function()
          is_draft = false
          return { ok = true, code = 0, stdout = "ok" }
        end,
      })
      pr_gh.set_runner(mock.gh_runner)

      local pf = pr_preflight.inspect_mark_ready(env.ws.id)
      local res = pr_delivery.execute_mark_ready(env.ws.id, {
        authorized = true,
        confirmation = pr_delivery.build_mark_ready_confirmation(pf),
      })
      helpers.assert_eq(res.outcome, "ready")
      helpers.assert_eq(res.verified, true)
      helpers.assert_eq(#mock.calls.ready, 1)
      helpers.assert_eq(pr_status.get_cached_status(env.ws.id).pr.is_draft, false)

      is_draft = true
      local mock_unk = fx.make_gh_router({
        on_view = function()
          return { ok = true, code = 0, stdout = fx.pr_json({ isDraft = is_draft }) }
        end,
        on_ready = function()
          return { ok = false, code = -1, timed_out = true, error = "timed out" }
        end,
      })
      pr_gh.set_runner(mock_unk.gh_runner)
      local pf2 = pr_preflight.inspect_mark_ready(env.ws.id)
      local unk = pr_delivery.execute_mark_ready(env.ws.id, {
        authorized = true,
        confirmation = pr_delivery.build_mark_ready_confirmation(pf2),
      })
      helpers.assert_eq(unk.outcome, "unknown")
      helpers.assert_eq(unk.retried_write, false)
      helpers.assert_eq(#mock_unk.calls.ready, 1)
    end)
  end
)

suite.test("execute_merge verifies exact flags, SHA drift rejection, and merged outcome", function()
  fx.with_unit_env({}, function(env)
    local live_sha = fx.SHA_A
    local is_merged = false
    local mock = fx.make_gh_router({
      on_view = function()
        return {
          ok = true,
          code = 0,
          stdout = fx.pr_json({ headRefOid = live_sha, state = is_merged and "MERGED" or "OPEN" }),
        }
      end,
      on_merge = function()
        is_merged = true
        return { ok = true, code = 0, stdout = "Merged #42" }
      end,
    })
    pr_gh.set_runner(mock.gh_runner)

    local pf = pr_preflight.inspect_merge(env.ws.id)
    local drift_snap = pr_delivery.build_merge_confirmation(pf, "squash")
    live_sha = fx.SHA_C
    local drift = pr_delivery.execute_merge(env.ws.id, {
      authorized = true,
      method = "squash",
      confirmation = drift_snap,
    })
    helpers.assert_eq(drift.outcome, "confirmation_mismatch")
    helpers.assert_eq(#mock.calls.merge, 0)

    live_sha = fx.SHA_A
    local ok_snap = pr_delivery.build_merge_confirmation(pf, "squash")
    local res = pr_delivery.execute_merge(env.ws.id, {
      authorized = true,
      method = "squash",
      confirmation = ok_snap,
    })
    local args = mock.calls.merge[1].args
    helpers.assert_eq(res.outcome, "merged")
    helpers.assert_eq(res.verified, true)
    helpers.assert_eq(fx.flag_value(args, "--match-head-commit"), fx.SHA_A)
    helpers.assert_eq(fx.has_flag(args, "--squash"), true)
    helpers.assert_eq(fx.has_flag(args, "--admin"), false)
    helpers.assert_eq(fx.has_flag(args, "--delete-branch"), false)
  end)
end)

suite.test(
  "execute_merge classifies accepted, queued, unknown without retry, and failed",
  function()
    fx.with_unit_env({}, function(env)
      local function run_case(cfg, method)
        local mock = fx.make_gh_router(cfg)
        pr_gh.set_runner(mock.gh_runner)
        local pf = pr_preflight.inspect_merge(env.ws.id)
        local res = pr_delivery.execute_merge(env.ws.id, {
          authorized = true,
          method = method,
          confirmation = pr_delivery.build_merge_confirmation(pf, method),
        })
        return res, mock
      end

      local acc, m1 = run_case({ pr = { state = "OPEN" } }, "merge")
      helpers.assert_eq(acc.outcome, "accepted")
      helpers.assert_eq(acc.merged, false)
      helpers.assert_eq(#m1.calls.merge, 1)

      local queued = run_case({
        pr = { state = "OPEN", autoMergeRequest = { enabledAt = "2026-04-01T11:00:00Z" } },
        on_merge = function()
          return { ok = true, code = 0, stdout = "Pull request #42 added to the merge queue" }
        end,
      }, "squash")
      helpers.assert_eq(queued.outcome, "queued")
      helpers.assert_eq(queued.queued, true)

      local unk, m3 = run_case({
        on_merge = function()
          return { ok = false, code = -1, timed_out = true, error = "gh timed out" }
        end,
      }, "rebase")
      helpers.assert_eq(unk.outcome, "unknown")
      helpers.assert_eq(unk.retried_write, false)
      helpers.assert_eq(#m3.calls.merge, 1)

      local fail = run_case({
        on_merge = function()
          return { ok = false, code = 1, stderr = "policy rejected" }
        end,
      }, "squash")
      helpers.assert_eq(fail.outcome, "merge_failed")
    end)
  end
)

suite.test("execute_reopen blocks MERGED PR and verifies CLOSED->OPEN transition", function()
  fx.with_unit_env({}, function(env)
    pr_gh.set_runner(fx.make_gh_router({ pr = { state = "MERGED" } }).gh_runner)
    local pf_m = pr_preflight.inspect_reopen(env.ws.id)
    local r_m = pr_delivery.execute_reopen(env.ws.id, {
      authorized = true,
      confirmation = pr_delivery.build_reopen_confirmation(pf_m),
    })
    helpers.assert_eq(r_m.outcome, "preflight_blocked")

    local cur_state = "CLOSED"
    local mock = fx.make_gh_router({
      on_view = function()
        return { ok = true, code = 0, stdout = fx.pr_json({ state = cur_state }) }
      end,
      on_reopen = function()
        cur_state = "OPEN"
        return { ok = true, code = 0, stdout = "Reopened #42" }
      end,
    })
    pr_gh.set_runner(mock.gh_runner)
    pr_gh.set_remote_head_runner(function()
      return { ok = true, code = 0, stdout = fx.SHA_A .. "\trefs/heads/feat/demo\n" }
    end)

    local pf_c = pr_preflight.inspect_reopen(env.ws.id)
    local r_ok = pr_delivery.execute_reopen(env.ws.id, {
      authorized = true,
      confirmation = pr_delivery.build_reopen_confirmation(pf_c),
    })
    helpers.assert_eq(r_ok.outcome, "reopened")
    helpers.assert_eq(r_ok.verified, true)
    helpers.assert_eq(#mock.calls.reopen, 1)
    helpers.assert_eq(pr_status.get_cached_status(env.ws.id).pr.state, "OPEN")
  end)
end)

suite.test("execute_delete_remote_branch deletes ref with force-with-lease and readback", function()
  fx.with_unit_env({}, function(env)
    local remote_exists = true
    local mock = fx.make_gh_router({
      pr = { state = "MERGED" },
      remote_branch_sha = fx.SHA_A,
      on_delete_branch = function()
        remote_exists = false
        return { ok = true, code = 0 }
      end,
    })
    pr_gh.set_runner(mock.gh_runner)
    pr_gh.set_delete_branch_runner(mock.delete_runner)
    pr_gh.set_remote_head_runner(function()
      local out = remote_exists and (fx.SHA_A .. "\trefs/heads/feat/demo\n") or ""
      return { ok = true, code = 0, stdout = out }
    end)

    local pf = pr_preflight.inspect_delete_remote_branch(env.ws.id)
    local res = pr_delivery.execute_delete_remote_branch(env.ws.id, {
      authorized = true,
      confirmation = pr_delivery.build_delete_remote_branch_confirmation(pf),
    })
    helpers.assert_eq(res.outcome, "deleted")
    helpers.assert_eq(res.verified, true)
    helpers.assert_eq(mock.calls.delete_branch[1].args, {
      "push",
      "--force-with-lease=refs/heads/feat/demo:" .. fx.SHA_A,
      "https://github.com/pide-test/demo.git",
      ":refs/heads/feat/demo",
    })
  end)
end)

suite.test("execute_delete_remote_branch reads back without retrying on unknown timeout", function()
  fx.with_unit_env({}, function(env)
    local mock = fx.make_gh_router({
      pr = { state = "MERGED" },
      remote_branch_sha = fx.SHA_A,
      on_delete_branch = function()
        return { ok = false, code = -1, timed_out = true, error = "git push timed out" }
      end,
    })
    pr_gh.set_runner(mock.gh_runner)
    pr_gh.set_delete_branch_runner(mock.delete_runner)
    pr_gh.set_remote_head_runner(function()
      return { ok = true, code = 0, stdout = fx.SHA_A .. "\trefs/heads/feat/demo\n" }
    end)

    local pf = pr_preflight.inspect_delete_remote_branch(env.ws.id)
    local unk = pr_delivery.execute_delete_remote_branch(env.ws.id, {
      authorized = true,
      confirmation = pr_delivery.build_delete_remote_branch_confirmation(pf),
    })
    helpers.assert_eq(unk.outcome, "unknown")
    helpers.assert_eq(unk.rechecked, true)
    helpers.assert_eq(unk.retried_write, false)
    helpers.assert_eq(#mock.calls.delete_branch, 1)
  end)
end)

local function setup_delete_mocks(cfg, get_remote_out)
  local mock = fx.make_gh_router(cfg)
  pr_gh.set_runner(mock.gh_runner)
  pr_gh.set_delete_branch_runner(mock.delete_runner)
  pr_gh.set_remote_head_runner(function()
    return { ok = true, code = 0, stdout = get_remote_out() }
  end)
  return mock
end

local function timeout_resp()
  return { ok = false, code = -1, timed_out = true, error = "timed out" }
end

local function timeout_transition_runner(before_pr, after_pr, hook)
  local transitioned = false
  return fx.make_gh_router({
    on_view = function()
      return { ok = true, code = 0, stdout = fx.pr_json(transitioned and after_pr or before_pr) }
    end,
    [hook] = function()
      transitioned = true
      return timeout_resp()
    end,
  }).gh_runner
end

suite.test(
  "execute_delete_remote_branch blocks remote_ref_sha drift and single-use replay",
  function()
    fx.with_unit_env({}, function(env)
      local live_sha, exists = fx.SHA_A, true
      local mock = setup_delete_mocks({
        pr = { state = "MERGED" },
        on_branch_info = function()
          return {
            ok = true,
            code = 0,
            stdout = fx.branch_info_json("feat/demo", live_sha, false),
          }
        end,
        on_delete_branch = function()
          exists = false
          return { ok = true, code = 0 }
        end,
      }, function()
        return exists and (live_sha .. "\trefs/heads/feat/demo\n") or ""
      end)

      local pf = pr_preflight.inspect_delete_remote_branch(env.ws.id)
      local drift_snap = pr_delivery.build_delete_remote_branch_confirmation(pf)
      live_sha = fx.SHA_C
      local drift = pr_delivery.execute_delete_remote_branch(
        env.ws.id,
        { authorized = true, confirmation = drift_snap }
      )
      helpers.assert_eq(drift.outcome, "confirmation_mismatch")
      helpers.assert_eq(#mock.calls.delete_branch, 0)

      live_sha = fx.SHA_A
      local snap = pr_delivery.build_delete_remote_branch_confirmation(pf)
      local r1 = pr_delivery.execute_delete_remote_branch(
        env.ws.id,
        { authorized = true, confirmation = snap }
      )
      local r2 = pr_delivery.execute_delete_remote_branch(
        env.ws.id,
        { authorized = true, confirmation = snap }
      )
      helpers.assert_eq(r1.outcome, "deleted")
      helpers.assert_eq(r2.outcome, "confirmation_invalidated")
      helpers.assert_eq(#mock.calls.delete_branch, 1)
    end)
  end
)

suite.test("delivery execute_* reports *_unverified when readback shows no state change", function()
  fx.with_unit_env({}, function(env)
    pr_gh.set_runner(fx.make_gh_router({ pr = { isDraft = true } }).gh_runner)
    local pf_mr = pr_preflight.inspect_mark_ready(env.ws.id)
    local r_mr = pr_delivery.execute_mark_ready(env.ws.id, {
      authorized = true,
      confirmation = pr_delivery.build_mark_ready_confirmation(pf_mr),
    })
    helpers.assert_eq(r_mr.outcome, "ready_unverified")
    helpers.assert_eq(r_mr.verified, false)

    pr_gh.set_runner(fx.make_gh_router({ pr = { state = "CLOSED" } }).gh_runner)
    pr_gh.set_remote_head_runner(function()
      return { ok = true, code = 0, stdout = fx.SHA_A .. "\trefs/heads/feat/demo\n" }
    end)
    local pf_re = pr_preflight.inspect_reopen(env.ws.id)
    local r_re = pr_delivery.execute_reopen(env.ws.id, {
      authorized = true,
      confirmation = pr_delivery.build_reopen_confirmation(pf_re),
    })
    helpers.assert_eq(r_re.outcome, "reopen_unverified")
    helpers.assert_eq(r_re.verified, false)

    setup_delete_mocks({ pr = { state = "MERGED" }, remote_branch_sha = fx.SHA_A }, function()
      return fx.SHA_A .. "\trefs/heads/feat/demo\n"
    end)
    local pf_del = pr_preflight.inspect_delete_remote_branch(env.ws.id)
    local r_del = pr_delivery.execute_delete_remote_branch(env.ws.id, {
      authorized = true,
      confirmation = pr_delivery.build_delete_remote_branch_confirmation(pf_del),
    })
    helpers.assert_eq(r_del.outcome, "delete_unverified")
    helpers.assert_eq(r_del.verified, false)
    helpers.assert_eq(r_del.deleted, false)
  end)
end)

suite.test(
  "delivery execute_* recovers from unknown timeout when readback confirms state",
  function()
    fx.with_unit_env({}, function(env)
      pr_gh.set_runner(
        timeout_transition_runner({ isDraft = true }, { isDraft = false }, "on_ready")
      )
      local r_mr = pr_delivery.execute_mark_ready(env.ws.id, {
        authorized = true,
        confirmation = pr_delivery.build_mark_ready_confirmation(
          pr_preflight.inspect_mark_ready(env.ws.id)
        ),
      })
      helpers.assert_eq(r_mr.outcome, "ready")
      helpers.assert_eq(r_mr.recovered_from_unknown, true)

      pr_gh.set_runner(
        timeout_transition_runner({ state = "OPEN" }, { state = "MERGED" }, "on_merge")
      )
      local r_mg = pr_delivery.execute_merge(env.ws.id, {
        authorized = true,
        method = "squash",
        confirmation = pr_delivery.build_merge_confirmation(
          pr_preflight.inspect_merge(env.ws.id),
          "squash"
        ),
      })
      helpers.assert_eq(r_mg.outcome, "merged")
      helpers.assert_eq(r_mg.recovered_from_unknown, true)

      pr_gh.set_runner(
        timeout_transition_runner({ state = "CLOSED" }, { state = "OPEN" }, "on_reopen")
      )
      pr_gh.set_remote_head_runner(function()
        return { ok = true, code = 0, stdout = fx.SHA_A .. "\trefs/heads/feat/demo\n" }
      end)
      local r_re = pr_delivery.execute_reopen(env.ws.id, {
        authorized = true,
        confirmation = pr_delivery.build_reopen_confirmation(
          pr_preflight.inspect_reopen(env.ws.id)
        ),
      })
      helpers.assert_eq(r_re.outcome, "reopened")
      helpers.assert_eq(r_re.recovered_from_unknown, true)
    end)
  end
)

suite.test("execute_delete_remote_branch recovers from unknown timeout on absent ref", function()
  fx.with_unit_env({}, function(env)
    local exists = true
    local mock = setup_delete_mocks({
      pr = { state = "MERGED" },
      remote_branch_sha = fx.SHA_A,
      on_delete_branch = function()
        exists = false
        return timeout_resp()
      end,
    }, function()
      return exists and (fx.SHA_A .. "\trefs/heads/feat/demo\n") or ""
    end)
    local pf = pr_preflight.inspect_delete_remote_branch(env.ws.id)
    local r_del = pr_delivery.execute_delete_remote_branch(env.ws.id, {
      authorized = true,
      confirmation = pr_delivery.build_delete_remote_branch_confirmation(pf),
    })
    helpers.assert_eq(r_del.outcome, "deleted")
    helpers.assert_eq(r_del.recovered_from_unknown, true)
    helpers.assert_eq(r_del.retried_write, false)
    helpers.assert_eq(#mock.calls.delete_branch, 1)
  end)
end)

local function make_paginated_threads_runner(on_call)
  return function(args)
    on_call()
    local vars = fx.parse_gh_vars(args)
    if vars.threadId == "PRRT_1" then
      local is_p1 = vars.commentsCursor == "C1"
      local node = is_p1
          and fx.review_comment_node("PRRC_2", { databaseId = 102, replyTo = { id = "PRRC_1" } })
        or fx.review_comment_node(
          "PRRC_3",
          { databaseId = 103, line = vim.NIL, replyTo = { id = "PRRC_1" } }
        )
      local p_opts = is_p1 and { has_next_page = true, end_cursor = "C2" } or nil
      return {
        ok = true,
        code = 0,
        stdout = fx.thread_replies_graphql_json("PRRT_1", { node }, p_opts),
      }
    end
    if not vars.threadsCursor then
      local th = fx.review_thread_node("PRRT_1", false, {
        comments_has_next = true,
        comments_cursor = "C1",
        comment_nodes = { fx.review_comment_node("PRRC_1", { databaseId = 101 }) },
      })
      return {
        ok = true,
        code = 0,
        stdout = fx.threads_graphql_json({ th }, { has_next_page = true, end_cursor = "T1" }),
      }
    end
    local th2 =
      fx.review_thread_node("PRRT_2", true, { diffSide = "LEFT", line = 3, originalLine = 3 })
    return { ok = true, code = 0, stdout = fx.threads_graphql_json({ th2 }) }
  end
end

suite.test(
  "fetch_review_comments paginates reviewThreads and per-thread replies via GraphQL",
  function()
    fx.with_unit_env({}, function(env)
      local calls = 0
      pr_gh.set_runner(make_paginated_threads_runner(function()
        calls = calls + 1
      end))

      local res, err = pr_comments.fetch_review_comments(env.ws.id, {
        repo = "pide-test/demo",
        pr_number = 42,
      })
      helpers.assert_eq(err, nil)
      helpers.assert_eq(calls, 4)
      helpers.assert_eq(res.source, "graphql")
      helpers.assert_eq(res.partial, false)
      helpers.assert_eq(#res.threads, 2)
      helpers.assert_eq(#res.threads[1].comments, 3)
      helpers.assert_eq(res.threads[1].comments[3].line, 2)
      helpers.assert_eq(res.threads[1].comments[3].outdated, false)
      helpers.assert_eq(res.threads[2].comments[1].side, "base")
      helpers.assert_eq(res.summary.total_comments, 4)
    end)
  end
)

suite.test(
  "fetch_review_comments keeps partial/nil isResolved unknown and supports REST fallback",
  function()
    fx.with_unit_env({}, function(env)
      pr_gh.set_runner(function()
        return {
          ok = true,
          code = 0,
          stdout = fx.threads_graphql_json({ fx.review_thread_node("PRRT_U", vim.NIL) }, {
            errors = { { type = "FORBIDDEN", message = "Resource not accessible" } },
          }),
        }
      end)
      local partial_res = assert(pr_comments.fetch_review_comments(env.ws.id, {
        repo = "pide-test/demo",
        pr_number = 42,
      }))
      helpers.assert_eq(partial_res.partial, true)
      helpers.assert_eq(partial_res.threads[1].is_resolved, nil)
      helpers.assert_eq(partial_res.threads[1].resolution_status, "unknown")
      helpers.assert_eq(partial_res.summary.unknown_threads, 1)

      pr_gh.set_runner(function(args)
        if args[1] == "api" and args[2] == "graphql" then
          return { ok = false, code = 1, stderr = "HTTP 403: GraphQL forbidden" }
        end
        return {
          ok = true,
          code = 0,
          stdout = vim.json.encode({
            fx.rest_comment(501),
            fx.rest_comment(502, { in_reply_to_id = 501 }),
          }),
        }
      end)
      local rest_res = assert(pr_comments.fetch_review_comments(env.ws.id, {
        repo = "pide-test/demo",
        pr_number = 42,
      }))
      helpers.assert_eq(rest_res.source, "rest_fallback")
      helpers.assert_eq(rest_res.partial, true)
      helpers.assert_eq(#rest_res.threads, 1)
      helpers.assert_eq(rest_res.comments[2].in_reply_to_id, "501")
    end)
  end
)

suite.test("investigate collect_failed_checks filters fail and cancel buckets only", function()
  local failed = pr_investigate.collect_failed_checks({
    checks = {
      items = {
        { name = "lint", bucket = "pass" },
        { name = "unit", bucket = "fail" },
        { name = "e2e", bucket = "cancel" },
        { name = "deploy", bucket = "pending" },
      },
    },
  })
  helpers.assert_eq(#failed, 2)
  helpers.assert_eq(failed[1].name, "unit")
  helpers.assert_eq(failed[2].name, "e2e")
  helpers.assert_eq(pr_investigate.collect_failed_checks(nil), {})
end)

suite.test("investigate_ci reports no_failed_checks and skips gh for external checks", function()
  fx.with_unit_env({}, function(env)
    local calls = 0
    pr_gh.set_runner(function()
      calls = calls + 1
      return { ok = true, code = 0, stdout = "" }
    end)
    local st = {
      status = "ready",
      pr = { number = 42, base_repo = "pide-test/demo", head_sha = fx.SHA_A },
    }

    local none, none_err = pr_investigate.investigate_ci(
      env.ws.id,
      { status = { checks = { items = {} } }, silent = true }
    )
    helpers.assert_eq(none.ok, false)
    helpers.assert_eq(none_err, "no_failed_checks")

    local ext = assert(pr_investigate.investigate_ci(env.ws.id, {
      status = st,
      check = {
        name = "circleci",
        bucket = "fail",
        url = "https://circleci.com/gh/pide-test/demo/1",
      },
      interactive = false,
      silent = true,
    }))
    helpers.assert_eq(calls, 0)
    helpers.assert_eq(ext.report.is_actions, false)
    helpers.assert_contains(ext.report.log_reason, "not a GitHub Actions")
  end)
end)

suite.test(
  "investigate_ci prefixes GHE host and preserves unreadable Actions log reason",
  function()
    fx.with_unit_env({}, function(env)
      local calls = {}
      pr_gh.set_runner(function(args)
        table.insert(calls, args)
        if args[3] == "9099" then
          return { ok = false, code = 1, stderr = "HTTP 403: logs expired" }
        end
        return { ok = true, code = 0, stdout = "build\tTest\tFAIL ghe\n" }
      end)
      local st = {
        status = "ready",
        pr = { number = 42, base_repo = "pide-test/demo", head_sha = fx.SHA_A },
      }

      local ghe = assert(pr_investigate.investigate_ci(env.ws.id, {
        status = st,
        check = {
          name = "ghe-ci",
          bucket = "fail",
          url = "https://ghe.corp.example/pide-test/demo/actions/runs/9055/job/555",
        },
        interactive = false,
        silent = true,
      }))
      helpers.assert_eq(ghe.report.log_available, true)
      helpers.assert_eq(fx.flag_value(calls[1], "--repo"), "ghe.corp.example/pide-test/demo")

      local unavail = assert(pr_investigate.investigate_ci(env.ws.id, {
        status = st,
        check = {
          name = "int",
          bucket = "fail",
          url = "https://github.com/pide-test/demo/actions/runs/9099",
        },
        interactive = false,
        silent = true,
      }))
      helpers.assert_eq(unavail.report.log_available, false)
      helpers.assert_contains(unavail.report.log_reason, "403")
    end)
  end
)

suite.run()
