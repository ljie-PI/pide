local pide = require("pide")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local git = helpers.git
local wait_for = helpers.wait_for

local suite = helpers.new_suite("review fix loop")

local function with_workspace(prefix, rules_or_fn, maybe_fn)
  local rules = type(rules_or_fn) == "table" and rules_or_fn or nil
  local fn = type(rules_or_fn) == "function" and rules_or_fn or maybe_fn
  local orig_cwd = vim.fn.getcwd()
  helpers.with_workspace({
    prefix = prefix,
    reply_rules = rules,
    skip_git_cache_refresh = true,
  }, function(ctx)
    local function restart()
      helpers.reset_all_modules()
      helpers.cleanup_nvim(orig_cwd)
      vim.g.mapleader = " "
      pide.setup({ agent = { command = ctx.cmd } })
    end
    fn(ctx.ws, ctx.repo, {
      run_dir = ctx.run_dir,
      cmd = ctx.cmd,
      restart = restart,
      on_cleanup = ctx.on_cleanup,
    })
  end)
end

local function make_findings_fence(findings)
  return table.concat({
    "```pide-review-findings",
    vim.json.encode({ version = 1, findings = findings, observations = {} }),
    "```",
  }, "\n")
end

local function head_frozen_scope(repo)
  local sha = git(repo, "rev-parse", "HEAD")
  return {
    kind = "refs",
    base_sha = sha,
    head_sha = sha,
    target_sha = sha,
    source = "git_refs",
    includes_unsaved_buffers = false,
    omitted_files = {},
  }
end

local function land_one_finding(ws_id, repo, thread_id, summary, line)
  local review = require("pide.review")
  local lnum = line or 2
  local line_text = lnum == 1 and "local a = 1" or "local b = 2"
  local rev_run = assert(review.create_review_run({
    ws_id = ws_id,
    thread_id = thread_id,
    axes = { standards = true, spec = false },
    frozen_scope = head_frozen_scope(repo),
  }))
  local landed = assert(review.land_findings(rev_run.review_run_id, {
    {
      axis = "standards",
      severity = "must_fix",
      file = "app.lua",
      range = { start_line = lnum, end_line = lnum },
      summary = summary,
      evidence = { kind = "file_line", ref = "app.lua:" .. tostring(lnum), text = line_text },
    },
  }, { ws_id = ws_id }))
  return rev_run, assert(landed.findings[1]), assert(landed.comments[1])
end

suite.test("route_rework queues follow_up on busy target thread without steering", function()
  with_workspace("rev-rework-fu", {
    rules = {
      { contains = "active-hold", gate = "rework-fu-hold", reply = "busy-done" },
      { contains = "Rework requested for ReviewRun", reply = "Applied rework fix." },
    },
  }, function(ws, repo)
    local review = require("pide.review")
    local thread = require("pide.thread")

    local impl_th = assert(thread.create({ ws_id = ws.id, title = "ImplThread" }))
    local rev_run, finding = land_one_finding(ws.id, repo, impl_th.id, "Missing bounds guard on b")

    local _, steer_err = review.route_rework(ws.id, rev_run.review_run_id, { steer = true })
    helpers.assert_eq(steer_err, review.STEER_FORBIDDEN_ERROR)

    assert(thread.send(impl_th.id, "active-hold"))
    wait_for(function()
      return impl_th.status == "running"
    end, 3000)

    local fu_res = assert(review.route_rework(ws.id, rev_run.review_run_id, {
      thread_id = impl_th.id,
    }))
    helpers.assert_eq({ fu_res.route, fu_res.thread_id }, { "follow_up", impl_th.id })
    helpers.assert_eq({ fu_res.send_result.queued, fu_res.send_result.lane }, { true, "follow_up" })
    helpers.assert_eq({ #impl_th.queue.steering, #impl_th.queue.follow_up }, { 0, 1 })
    helpers.assert_contains(fu_res.prompt, "Missing bounds guard on b")
    helpers.assert_contains(fu_res.prompt, "app.lua:2")
    helpers.assert_eq(fu_res.review_run.rework_finding_ids, { finding.finding_id })

    assert(helpers.release_gate(impl_th, "rework-fu-hold"))
    wait_for(function()
      local cur = review.get_review_run(rev_run.review_run_id, ws.id)
      return cur and cur.rework_status == "consumed"
    end, 5000)
  end)
end)

suite.test("route_rework spawns subagent, records dispatch, and persists across restart", function()
  with_workspace("rev-rework-sub", {
    rules = {
      { contains = "Fix review finding", reply = "Subagent applied fix." },
    },
  }, function(ws, repo, ctx)
    local review = require("pide.review")
    local subagents = require("pide.subagents")
    local thread = require("pide.thread")

    local impl_th = assert(thread.create({ ws_id = ws.id, title = "ImplThread" }))
    local rev_run, finding = land_one_finding(ws.id, repo, impl_th.id, "Missing bounds guard on b")

    local sub_res = assert(review.route_rework(ws.id, rev_run.review_run_id, {
      mode = "subagent",
      workspace = { mode = "current", ws_id = ws.id },
      silent = true,
    }))
    helpers.assert_eq(sub_res.route, "subagent")
    assert(sub_res.thread_id ~= impl_th.id)
    helpers.assert_eq(
      { sub_res.child_thread.origin, sub_res.child_thread.run_id },
      { "subagent", sub_res.run_id }
    )
    helpers.assert_eq(
      { sub_res.review_run.rework_route, sub_res.review_run.rework_run_id },
      { "subagent", sub_res.run_id }
    )

    local disps = review.get_finding_dispatches(ws.id, rev_run.review_run_id, finding.finding_id)
    helpers.assert_eq({ #disps, disps[1].run_id }, { 1, sub_res.run_id })
    local back = assert(review.find_by_run_id(ws.id, sub_res.run_id))
    helpers.assert_eq({ back.kind, back.finding_id }, { "finding_dispatch", finding.finding_id })

    wait_for(function()
      local st = subagents.status(sub_res.run_id)
      return st == "completed" or st == "failed" or st == "cancelled"
    end, 5000)

    ctx.restart()
    local ws2 = assert(
      require("pide.workspace").open_default(repo, { silent = true, skip_git_cache_refresh = true })
    )
    local restored = assert(review.get_review_run(rev_run.review_run_id, ws2.id))
    helpers.assert_eq(
      { restored.rework_route, restored.rework_run_id, restored.rework_thread_id },
      { "subagent", sub_res.run_id, sub_res.thread_id }
    )
    helpers.assert_eq(restored.rework_finding_ids, { finding.finding_id })
  end)
end)

local function make_finding_input(line, summary, text, severity)
  return {
    axis = "standards",
    severity = severity or "must_fix",
    file = "app.lua",
    side = "modified",
    range = { start_line = line, end_line = line },
    summary = summary,
    evidence = { kind = "file_line", ref = "app.lua:" .. tostring(line), text = text },
  }
end

suite.test(
  "rework selection rejects resolved, cross-run, stale revision, and invalid findings until reopen",
  function()
    with_workspace("rev-rework-validate", {
      rules = { { contains = "Rework requested for ReviewRun", reply = "Rework applied." } },
    }, function(ws, repo)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "ValidateReworkThread" }))
      local frozen = head_frozen_scope(repo)
      local rev_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
        frozen_scope = frozen,
      }))
      local other_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
        frozen_scope = frozen,
      }))
      local landed = assert(review.land_findings(rev_run.review_run_id, {
        make_finding_input(1, "Finding one", "local a = 1", "must_fix"),
        make_finding_input(2, "Finding two", "local b = 2", "should_fix"),
      }, { ws_id = ws.id }))
      local f1, f2 = landed.findings[1], landed.findings[2]
      local c1, c2 = landed.comments[1], landed.comments[2]
      local other_f = assert(
        review.add_finding(
          other_run.review_run_id,
          make_finding_input(1, "Other", "local a = 1", "nit"),
          ws.id
        )
      )
      local bad_ev_f = assert(
        review.add_finding(
          rev_run.review_run_id,
          make_finding_input(99, "Out of bounds", "missing"),
          ws.id
        )
      )

      assert(comments.set_resolved(c1.id, ws.id))
      local partial =
        assert(review.route_rework(ws.id, rev_run.review_run_id, { thread_id = th.id }))
      helpers.assert_eq(partial.finding_ids, { f2.finding_id })
      wait_for(function()
        return th.status == "idle"
      end, 5000)

      assert(comments.set_resolved(c2.id, ws.id))
      local _, no_open = review.route_rework(ws.id, rev_run.review_run_id, { thread_id = th.id })
      helpers.assert_contains(no_open, "no open findings")
      local _, res_err = review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { f1.finding_id },
      })
      helpers.assert_contains(res_err, "resolved")
      local _, cross_err = review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { other_f.finding_id },
      })
      helpers.assert_contains(cross_err, "does not belong to review run")
      local _, badev_err = review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { bad_ev_f.finding_id },
      })
      helpers.assert_contains(badev_err, "evidence invalid")

      assert(comments.reopen(c1.id, ws.id))
      local _, rev_err = review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { f1.finding_id },
        revision = "deadbeef",
      })
      helpers.assert_contains(rev_err, "revision mismatch")
      local _, empty_err = review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = {},
      })
      helpers.assert_contains(empty_err, "non-empty list")

      local ok_res = assert(review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { f1.finding_id },
      }))
      helpers.assert_eq(ok_res.finding_ids, { f1.finding_id })
      wait_for(function()
        return th.status == "idle"
      end, 5000)
    end)
  end
)

suite.test(
  "rework follow-up withdraw rolls back active rework and rejection records history",
  function()
    with_workspace("rev-rework-wd-rej", {
      rules = {
        { contains = "active-hold", gate = "wd-rej-hold", reply = "busy-done" },
        { contains = "Rework requested for ReviewRun", reply = "Rework finished." },
      },
      command_faults = {
        follow_up = {
          { action = "ok" },
          { action = "reject", error = "queue full" },
        },
      },
    }, function(ws, repo)
      local review = require("pide.review")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "ReworkWdRejThread" }))
      local rev_run, f1 = land_one_finding(ws.id, repo, th.id, "Withdraw and reject finding")

      assert(thread.send(th.id, "active-hold"))
      wait_for(function()
        return th.status == "running"
      end, 3000)

      local rw1 = assert(review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { f1.finding_id },
      }))
      helpers.assert_eq(
        { rw1.review_run.rework_status, rw1.review_run.rework_delivery_id },
        { "queued", rw1.delivery_id }
      )
      assert(thread.withdraw_queue_item(th.id, "follow_up", rw1.send_result.item.id))

      local after_wd = assert(review.get_review_run(rev_run.review_run_id, ws.id))
      helpers.assert_eq(
        { after_wd.rework_route, after_wd.rework_status, after_wd.rework_delivery_id },
        { nil, nil, nil }
      )
      local hist1 = review.get_rework_dispatches(ws.id, rev_run.review_run_id)
      helpers.assert_eq({ #hist1, hist1[1].status }, { 1, "withdrawn" })

      local rej_res, rej_err = review.route_rework(ws.id, rev_run.review_run_id, {
        thread_id = th.id,
        finding_ids = { f1.finding_id },
      })
      helpers.assert_eq(rej_res, nil)
      helpers.assert_contains(tostring(rej_err), "queue full")
      local hist2 = review.get_rework_dispatches(ws.id, rev_run.review_run_id)
      helpers.assert_eq({ #hist2, hist2[2].status }, { 2, "rejected" })

      assert(helpers.release_gate(th, "wd-rej-hold"))
    end)
  end
)

suite.test("rework follow-up redispatch isolates stale withdraw and settles consumed", function()
  with_workspace("rev-rework-redisp", {
    rules = {
      { contains = "active-hold", gate = "redisp-hold", reply = "busy-done" },
      { contains = "Rework requested for ReviewRun", reply = "Rework finished." },
    },
  }, function(ws, repo)
    local review = require("pide.review")
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "ReworkRedispThread" }))
    local rev_run, f1 = land_one_finding(ws.id, repo, th.id, "Redispatch finding")

    assert(thread.send(th.id, "active-hold"))
    wait_for(function()
      return th.status == "running"
    end, 3000)

    local rw1 = assert(review.route_rework(ws.id, rev_run.review_run_id, {
      thread_id = th.id,
      finding_ids = { f1.finding_id },
      instructions = "attempt one",
    }))
    local rw2 = assert(review.route_rework(ws.id, rev_run.review_run_id, {
      thread_id = th.id,
      finding_ids = { f1.finding_id },
      instructions = "attempt two",
    }))
    helpers.assert_eq(
      { rw2.review_run.rework_delivery_id, rw2.review_run.rework_status },
      { rw2.delivery_id, "queued" }
    )

    assert(thread.withdraw_queue_item(th.id, "follow_up", rw1.send_result.item.id))
    local after_wd = assert(review.get_review_run(rev_run.review_run_id, ws.id))
    helpers.assert_eq(
      { after_wd.rework_delivery_id, after_wd.rework_status },
      { rw2.delivery_id, "queued" }
    )

    assert(helpers.release_gate(th, "redisp-hold"))
    wait_for(function()
      local cur = review.get_review_run(rev_run.review_run_id, ws.id)
      return cur and cur.rework_status == "consumed"
    end, 5000)

    local hist = review.get_rework_dispatches(ws.id, rev_run.review_run_id)
    helpers.assert_eq({ #hist, hist[1].status, hist[2].status }, { 2, "withdrawn", "consumed" })
  end)
end)

suite.test("rework follow-up replay timeout marks unknown without rollback and settles", function()
  with_workspace("rev-rework-unknown", {
    rules = {
      { contains = "active-hold", gate = "unknown-hold", reply = "busy-done" },
      { contains = "Rework requested for ReviewRun", reply = "Rework finished." },
    },
    command_faults = {
      follow_up = {
        { action = "ok" },
        { action = "ok" },
        { action = "drop_response" },
      },
    },
  }, function(ws, repo)
    local review = require("pide.review")
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "ReworkUnknownThread" }))
    local rev_run, f1 = land_one_finding(ws.id, repo, th.id, "Unknown outcome finding")

    assert(thread.send(th.id, "active-hold"))
    wait_for(function()
      return th.status == "running"
    end, 3000)

    local other = assert(thread.send(th.id, { text = "other-follow-up" }))
    local rw = assert(review.route_rework(ws.id, rev_run.review_run_id, {
      thread_id = th.id,
      finding_ids = { f1.finding_id },
    }))
    helpers.assert_eq(rw.review_run.rework_status, "queued")

    assert(
      thread.withdraw_queue_item(th.id, "follow_up", other.item.id, { replay_timeout_ms = 80 })
    )
    local after_unk = assert(review.get_review_run(rev_run.review_run_id, ws.id))
    helpers.assert_eq(
      { after_unk.rework_route, after_unk.rework_delivery_id, after_unk.rework_status },
      { "follow_up", rw.delivery_id, "unknown" }
    )
    assert(type(after_unk.rework_reason) == "string")

    assert(helpers.release_gate(th, "unknown-hold"))
    wait_for(function()
      local cur = review.get_review_run(rev_run.review_run_id, ws.id)
      return cur and cur.rework_status == "consumed"
    end, 5000)
    local hist = review.get_rework_dispatches(ws.id, rev_run.review_run_id)
    helpers.assert_eq({ #hist, hist[1].status }, { 1, "consumed" })
  end)
end)

suite.test(
  "restarting review run reconciles superseded and active in-flight follow-up dispatches",
  function()
    with_workspace("rev-rework-restart-all", {
      rules = {
        { contains = "active-hold", gate = "restart-all-hold", reply = "busy-done" },
        { contains = "Rework requested for ReviewRun", reply = "Rework finished." },
      },
    }, function(ws, repo, ctx)
      local review = require("pide.review")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "ReworkRestartAllThread" }))
      local run_a, fa = land_one_finding(ws.id, repo, th.id, "Run A finding", 2)
      local run_b, fb = land_one_finding(ws.id, repo, th.id, "Run B finding", 1)

      assert(thread.send(th.id, "active-hold"))
      wait_for(function()
        return th.status == "running"
      end, 3000)

      assert(review.route_rework(ws.id, run_a.review_run_id, {
        thread_id = th.id,
        finding_ids = { fa.finding_id },
        instructions = "superseded follow-up",
      }))
      assert(review.route_rework(ws.id, run_a.review_run_id, {
        thread_id = th.id,
        finding_ids = { fa.finding_id },
        instructions = "active follow-up",
      }))
      assert(review.route_rework(ws.id, run_b.review_run_id, {
        thread_id = th.id,
        finding_ids = { fb.finding_id },
        instructions = "superseded by subagent",
      }))
      assert(review.route_rework(ws.id, run_b.review_run_id, {
        mode = "subagent",
        finding_ids = { fb.finding_id },
        workspace = { mode = "current", ws_id = ws.id },
        silent = true,
      }))

      pide.reset_all()
      pide.setup({ agent = { command = ctx.cmd } })
      local ws2 = assert(
        require("pide.workspace").open_default(
          repo,
          { silent = true, skip_git_cache_refresh = true }
        )
      )

      local ra = assert(review.get_review_run(run_a.review_run_id, ws2.id))
      helpers.assert_eq(
        { ra.rework_status, ra.rework_reason },
        { "unknown", "interrupted_after_restart" }
      )
      local ha = review.get_rework_dispatches(ws2.id, run_a.review_run_id)
      helpers.assert_eq({ #ha, ha[1].status, ha[2].status }, { 2, "unknown", "unknown" })

      local rb = assert(review.get_review_run(run_b.review_run_id, ws2.id))
      helpers.assert_eq({ rb.rework_route, rb.rework_status }, { "subagent", "dispatched" })
      local hb = review.get_rework_dispatches(ws2.id, run_b.review_run_id)
      helpers.assert_eq({ #hb, hb[1].status, hb[2].status }, { 2, "unknown", "dispatched" })
    end)
  end
)

suite.test(
  "compute_incremental_scope handles committed and uncommitted fixes without mutating git",
  function()
    with_workspace("rev-inc-scope", function(ws, repo)
      local review = require("pide.review")

      local sha_a = git(repo, "rev-parse", "HEAD")
      vim.fn.writefile({ "local a = 1", "local b = 10", "return a + b" }, repo .. "/app.lua")
      git(repo, "add", "app.lua")
      git(repo, "commit", "-m", "commit B")
      local sha_b = git(repo, "rev-parse", "HEAD")

      local committed = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = "th-1",
        axes = { standards = true, spec = false },
        scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
      }))

      vim.fn.writefile({ "local fixed = true", "return fixed" }, repo .. "/fix_only.lua")
      git(repo, "add", "fix_only.lua")
      git(repo, "commit", "-m", "commit C fix")
      local sha_c = git(repo, "rev-parse", "HEAD")

      local inc_c = assert(review.compute_incremental_scope(ws.id, committed.review_run_id))
      helpers.assert_eq(
        { inc_c.base_ref, inc_c.head_ref, inc_c.has_uncommitted, inc_c.changed_files },
        { sha_b, sha_c, false, { "fix_only.lua" } }
      )

      vim.fn.writefile({ "local a = 1", "local b = 99 -- wip", "return a + b" }, repo .. "/app.lua")
      vim.fn.writefile({ "local staged = 1" }, repo .. "/staged_file.lua")
      git(repo, "add", "staged_file.lua")
      local wip_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = "th-1",
        axes = { standards = true, spec = false },
        scope = { kind = "uncommitted" },
      }))
      local snap_1 = assert(wip_run.snapshot_sha)

      local idx_before = helpers.read_file(repo .. "/.git/index")
      local head_before = git(repo, "rev-parse", "HEAD")

      vim.fn.writefile(
        { "local function ok() return true end", "return ok" },
        repo .. "/helper.lua"
      )
      vim.fn.writefile({ "-- untracked" }, repo .. "/untracked_fix.lua")

      local inc_w = assert(review.compute_incremental_scope(ws.id, wip_run.review_run_id))
      helpers.assert_eq({ inc_w.base_ref, inc_w.has_uncommitted }, { snap_1, true })
      assert(inc_w.snapshot_sha ~= snap_1)
      helpers.assert_eq(inc_w.changed_files, { "helper.lua", "untracked_fix.lua" })
      helpers.assert_eq(helpers.read_file(repo .. "/.git/index"), idx_before)
      helpers.assert_eq(git(repo, "rev-parse", "HEAD"), head_before)

      local _, miss_err = review.compute_incremental_scope(ws.id, "revrun-999")
      helpers.assert_contains(miss_err, "unknown prior review run")
    end)
  end
)

suite.test(
  "compute_blast_radius collects changed_files, grep_hits, and finding_evidence",
  function()
    with_workspace("rev-blast-radius", function(ws, repo)
      local review = require("pide.review")

      vim.fn.writefile({
        "local M = {}",
        "function M.compute_invoice_total(items)",
        "  return #items",
        "end",
        "return M",
      }, repo .. "/billing.lua")
      vim.fn.writefile({
        'local billing = require("billing")',
        "return billing.compute_invoice_total({ 1, 2 })",
      }, repo .. "/caller.lua")
      git(repo, "add", "billing.lua", "caller.lua")
      git(repo, "commit", "-m", "add billing and caller")
      local sha_base = git(repo, "rev-parse", "HEAD")

      vim.fn.writefile({
        "local M = {}",
        "function M.compute_invoice_total(items)",
        "  return items and #items or 0",
        "end",
        "return M",
      }, repo .. "/billing.lua")
      git(repo, "add", "billing.lua")
      git(repo, "commit", "-m", "guard nil items")
      local sha_head = git(repo, "rev-parse", "HEAD")

      local prior_findings = {
        {
          finding_id = "finding-1",
          file = "billing.lua",
          range = { start_line = 2, end_line = 4 },
          summary = "Handle nil input in `compute_invoice_total`",
          evidence = { kind = "file_line", ref = "billing.lua:3", text = "return #items" },
        },
      }

      local br = assert(review.compute_blast_radius(ws.id, sha_base, sha_head, prior_findings))
      helpers.assert_eq(br.changed_files, { "billing.lua" })
      helpers.assert_eq(#br.finding_evidence, 1)
      helpers.assert_eq(
        { br.finding_evidence[1].finding_id, br.finding_evidence[1].path },
        { "finding-1", "billing.lua" }
      )

      local found_caller = false
      for _, hit in ipairs(br.grep_hits) do
        if hit.path == "caller.lua" and hit.term == "compute_invoice_total" and hit.line == 2 then
          found_caller = true
        end
      end
      helpers.assert_eq(found_caller, true)

      local bounded = assert(
        review.compute_blast_radius(ws.id, sha_base, sha_head, prior_findings, { max_hits = 1 })
      )
      assert(#bounded.grep_hits <= 1)
    end)
  end
)

suite.test(
  "launcher prompts on empty ws and prioritizes explicit scope over current diff",
  function()
    with_workspace("rev-launcher-entry", function(ws, repo, ctx)
      local review = require("pide.review")
      local subagents = require("pide.subagents")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local repo2 = helpers.make_git_repo(ctx.run_dir, "foreign-ws")
      local ws2 =
        assert(workspace.open_default(repo2, { silent = true, skip_git_cache_refresh = true }))
      assert(thread.create({ ws_id = ws2.id, title = "ForeignThread" }))
      assert(workspace.switch(ws.id))

      local prompt = assert(review.open_reviewer_launcher({ ws_id = ws.id, silent = true }))
      helpers.assert_eq(prompt.mode, "no_thread_prompt")
      helpers.assert_eq(helpers.buf_text(prompt.buf):find("ForeignThread", 1, true), nil)
      prompt.confirm()
      helpers.assert_eq({ #thread.list(ws.id), #subagents.list(ws.id) }, { 0, 0 })

      local prompt2 = assert(review.open_reviewer_launcher({ ws_id = ws.id, silent = true }))
      prompt2.move(1)
      prompt2.confirm()
      local launcher = assert(review.current_launcher())
      helpers.assert_eq(launcher.get_state().resolved_scope.kind, "uncommitted")
      launcher.cancel()

      local sha1 = git(repo, "rev-parse", "HEAD")
      vim.fn.writefile(
        { "local a = 1", "local b = 99", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      git(repo, "add", "app.lua")
      git(repo, "commit", "-m", "commit for diff scope")
      local sha2 = git(repo, "rev-parse", "HEAD")

      assert(
        review.open({ ws_id = ws.id, scope = { kind = "commit", commit = sha2 }, silent = true })
      )
      local from_diff = assert(review.open_reviewer_launcher({ ws_id = ws.id, silent = true }))
      local diff_scope = from_diff.get_state().resolved_scope
      helpers.assert_eq({ diff_scope.kind, diff_scope.head_ref }, { "commit", sha2 })
      from_diff.cancel()

      local from_exp = assert(review.open_reviewer_launcher({
        ws_id = ws.id,
        scope = { kind = "refs", base_ref = sha1, head_ref = sha2 },
        silent = true,
      }))
      helpers.assert_eq(from_exp.get_state().resolved_scope.kind, "refs")
      from_exp.cancel()
      review.close()
      helpers.assert_eq(#subagents.list(ws.id), 0)
    end)
  end
)

suite.test(
  "multi-thread ws without active thread blocks direct start and selects explicitly",
  function()
    with_workspace("rev-no-active-multi", {
      rules = { { contains = "Review changes", reply = make_findings_fence({}) } },
    }, function(ws)
      local review = require("pide.review")
      local subagents = require("pide.subagents")
      local thread = require("pide.thread")

      local th1 = assert(thread.create({ ws_id = ws.id, title = "FirstThread" }))
      assert(thread.set_plan(th1.id, thread.new_plan({ goal = "First thread plan", items = {} })))
      local th2 = assert(thread.create({ ws_id = ws.id, title = "SecondThread" }))
      assert(thread.set_plan(th2.id, thread.new_plan({ goal = "Second thread plan", items = {} })))

      local _, direct_err = review.start_reviewer_run({
        ws_id = ws.id,
        workspace = { mode = "current", ws_id = ws.id },
        silent = true,
      })
      helpers.assert_eq(direct_err, "thread_id is required")

      local launcher = assert(review.open_reviewer_launcher({
        ws_id = ws.id,
        workspace = { mode = "current", ws_id = ws.id },
        silent = true,
      }))
      helpers.assert_eq(launcher.get_state().thread_id, nil)
      helpers.assert_eq(vim.api.nvim_win_get_cursor(launcher.win)[1], launcher.field_rows.thread_id)
      local _, blk_err = launcher.submit()
      helpers.assert_contains(blk_err, "host Thread is required")
      helpers.assert_eq(#subagents.list(ws.id), 0)

      launcher.set_field("thread_id", th2.id)
      helpers.assert_eq(launcher.get_state().resolution.requirement.ref, "plan:" .. th2.id)
      local started = assert(launcher.submit())
      helpers.assert_eq(started.review_run.thread_id, th2.id)

      wait_for(function()
        local cur = review.get_review_run(started.review_run.review_run_id, ws.id)
        return cur and cur.status == "completed"
      end, 5000)
    end)
  end
)

suite.test("launcher re-verifies thread change, submits via PideSend, and notifies Dock", function()
  local payload = make_findings_fence({
    {
      axis = "standards",
      severity = "should_fix",
      file = "app.lua",
      side = "modified",
      range = { start_line = 2, end_line = 2 },
      summary = "Use named constant",
      evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
    },
  })

  with_workspace("rev-launcher-reverify", {
    rules = { { contains = "Review changes", reply = payload } },
  }, function(ws, _, ctx)
    local review = require("pide.review")
    local subagents = require("pide.subagents")
    local thread = require("pide.thread")

    local th_plan = assert(thread.create({ ws_id = ws.id, title = "PlannedThread" }))
    assert(thread.set_plan(th_plan.id, thread.new_plan({ goal = "Verify launcher", items = {} })))
    local th_empty = assert(thread.create({ ws_id = ws.id, title = "EmptyThread" }))

    local notices = {}
    local orig_notify = vim.notify
    ctx.on_cleanup("restore vim.notify", function()
      vim.notify = orig_notify
    end)
    vim.notify = function(msg, level)
      table.insert(notices, { msg = tostring(msg), level = level })
    end

    local launcher = assert(review.open_reviewer_launcher({
      ws_id = ws.id,
      thread_id = th_plan.id,
      axes = { standards = false, spec = true },
      workspace = { mode = "current", ws_id = ws.id },
    }))
    launcher.set_field("thread_id", th_empty.id)
    local blocked, blk_err = launcher.submit()
    helpers.assert_eq(blocked, nil)
    assert(blk_err ~= nil)
    helpers.assert_eq(#subagents.list(ws.id), 0)

    notices = {}
    launcher.set_field("axes", { standards = true, spec = true })
    helpers.assert_eq(launcher.get_state().resolution.source, "standards_only")
    helpers.assert_eq(#notices, 0)

    vim.api.nvim_set_current_win(launcher.win)
    vim.cmd("PideSend")
    helpers.assert_eq(review.current_launcher(), nil)

    wait_for(function()
      local runs = review.list_review_runs(ws.id)
      return #runs == 1 and runs[1].status == "completed"
    end, 5000)

    local saw_degrade, saw_completion = false, false
    for _, n in ipairs(notices) do
      if n.msg:find("Standards only", 1, true) then
        saw_degrade = true
      end
      if n.msg:find("coverage", 1, true) and n.msg:find("<leader>aR", 1, true) then
        saw_completion = true
      end
    end
    helpers.assert_eq({ saw_degrade, saw_completion }, { true, true })
  end)
end)

suite.test("open_rework_picker lists open findings and preserves history on failure", function()
  with_workspace("rev-rework-picker", {
    rules = { { contains = "Rework requested for ReviewRun", reply = "Fixed open finding." } },
  }, function(ws, repo)
    local comments = require("pide.comments")
    local review = require("pide.review")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(thread.create({ ws_id = ws.id, title = "ReworkPickerThread" }))
    local rev_run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = th.id,
      axes = { standards = true, spec = false },
      frozen_scope = head_frozen_scope(repo),
    }))
    local landed = assert(review.land_findings(rev_run.review_run_id, {
      {
        axis = "standards",
        severity = "must_fix",
        file = "app.lua",
        side = "modified",
        range = { start_line = 2, end_line = 2 },
        summary = "Open finding to rework",
        evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
      },
      {
        axis = "standards",
        severity = "nit",
        file = "app.lua",
        side = "modified",
        range = { start_line = 3, end_line = 3 },
        summary = "Resolved finding hidden",
        evidence = { kind = "file_line", ref = "app.lua:3", text = "local c = 3" },
      },
    }, { ws_id = ws.id }))
    assert(comments.set_resolved(landed.comments[2].id, ws.id))

    local run_picker = assert(review.open_rework_picker({ ws_id = ws.id, silent = true }))
    helpers.assert_contains(helpers.buf_text(run_picker.buf), "1 open finding(s)")
    run_picker.confirm()

    local finding_picker = assert(ui.floats.active_floats()[1])
    local f_text = helpers.buf_text(finding_picker.buf)
    helpers.assert_contains(f_text, "Open finding to rework")
    helpers.assert_eq(f_text:find("Resolved finding hidden", 1, true), nil)
    finding_picker.confirm()

    wait_for(function()
      local cur = review.get_review_run(rev_run.review_run_id, ws.id)
      return cur and cur.rework_route == "follow_up"
    end, 5000)

    local _, bad_err = review.route_rework(ws.id, rev_run.review_run_id, { mode = "steer" })
    helpers.assert_eq(bad_err, review.STEER_FORBIDDEN_ERROR)
    helpers.assert_eq(#review.get_rework_dispatches(ws.id, rev_run.review_run_id), 1)
  end)
end)

suite.test("open_rereview_picker reuses verified requirement and shows switch diff", function()
  with_workspace("rev-rereview-picker", {
    rules = { { contains = "Incremental Re-Review Context", reply = make_findings_fence({}) } },
  }, function(ws, repo)
    local review = require("pide.review")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local th = assert(thread.create({ ws_id = ws.id, title = "RereviewPickerThread" }))
    local p1 = assert(
      thread.set_plan(th.id, thread.new_plan({ goal = "Original v1 requirement", items = {} }))
    )
    local prior = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = th.id,
      requirement = { kind = "plan", ref = "plan:" .. th.id, revision = "rev-1" },
      requirement_text = "Goal: Original v1 requirement",
      axes = { standards = true, spec = true },
      frozen_scope = head_frozen_scope(repo),
      status = "completed",
    }))
    p1.goal = "Updated v2 requirement"
    assert(thread.set_plan(th.id, p1, { expected_revision = 1 }))

    vim.fn.writefile(
      { "local a = 1", "local b = 42 -- fix", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )

    local run_picker = assert(review.open_rereview_picker({
      ws_id = ws.id,
      workspace = { mode = "current", ws_id = ws.id },
      silent = true,
    }))
    run_picker.confirm()

    local confirm = assert(ui.floats.active_floats()[1])
    helpers.assert_contains(helpers.buf_text(confirm.buf), "[reused]")

    confirm.set_requirement(
      { kind = "plan", ref = "plan:" .. th.id, revision = "rev-2" },
      "Goal: Updated v2 requirement"
    )
    helpers.assert_contains(helpers.buf_text(confirm.buf), "[switched]")
    helpers.assert_contains(helpers.buf_text(confirm.buf), "Requirement Change")

    confirm.set_requirement(prior.requirement, prior.requirement_text)
    local started = assert(confirm.submit())
    helpers.assert_eq(
      { started.parent_review_run_id, started.review_run.requirement.revision },
      { prior.review_run_id, "rev-1" }
    )

    wait_for(function()
      local cur = review.get_review_run(started.review_run.review_run_id, ws.id)
      return cur and cur.status == "completed"
    end, 5000)

    local bad_re = review.start_incremental_rereview(ws.id, prior.review_run_id, {
      axes = { standards = false, spec = false },
      silent = true,
    })
    helpers.assert_eq({ bad_re, #review.list_review_runs(ws.id) }, { nil, 2 })
  end)
end)

local E2E_INITIAL_OUTPUT = make_findings_fence({
  {
    axis = "spec",
    severity = "must_fix",
    file = "app.lua",
    side = "modified",
    range = { start_line = 2, end_line = 2 },
    title = "Zero limit violates spec",
    summary = "validate_retry_limit must not allow zero",
    evidence = { kind = "file_line", ref = "app.lua:2", text = "local validate_retry_limit = 0" },
  },
})

suite.test(
  "fix loop end-to-end: review, finding, rework, uncommitted fix, and incremental re-review",
  function()
    with_workspace("rev-e2e-fix-loop", {
      rules = {
        { contains = "Incremental Re-Review Context", reply = make_findings_fence({}) },
        { contains = "Rework requested for ReviewRun", reply = "Fixed validate_retry_limit." },
        { contains = "Axis 2: Spec", reply = E2E_INITIAL_OUTPUT },
      },
    }, function(ws, repo, ctx)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")

      local impl_th = assert(thread.create({ ws_id = ws.id, title = "ImplLoopThread" }))
      vim.fn.writefile(
        { "local a = 1", "local validate_retry_limit = 0", "return a + validate_retry_limit" },
        repo .. "/app.lua"
      )

      local initial = assert(review.start_reviewer_run({
        ws_id = ws.id,
        thread_id = impl_th.id,
        requirement = { kind = "issue", ref = "SPEC-1" },
        scope = { kind = "uncommitted" },
        silent = true,
      }))
      local initial_id = initial.review_run.review_run_id
      local initial_snap = assert(initial.review_run.snapshot_sha)
      wait_for(function()
        return review.get_reviewer_result(initial_id) ~= nil
      end, 5000)

      local init_res = assert(review.get_reviewer_result(initial_id))
      helpers.assert_eq(
        { init_res.status, #init_res.findings, #init_res.comments },
        { "completed", 1, 1 }
      )

      local dock = assert(comments.open_dock())
      helpers.assert_contains(helpers.buf_text(dock.buf), "[Pending] Mod:L2 app.lua")
      comments.close_dock()

      local rework = assert(review.route_rework(ws.id, initial_id, { thread_id = impl_th.id }))
      helpers.assert_eq({ rework.route, rework.thread_id }, { "follow_up", impl_th.id })
      wait_for(function()
        return impl_th.status ~= "running"
      end, 5000)

      vim.fn.writefile(
        { "local a = 1", "local validate_retry_limit = 3", "return a + validate_retry_limit" },
        repo .. "/app.lua"
      )
      vim.fn.writefile(
        { "-- uses validate_retry_limit", "return 'validate_retry_limit'" },
        repo .. "/consumer.lua"
      )

      local rereview = assert(review.start_incremental_rereview(ws.id, initial_id, {
        silent = true,
      }))
      local rr = rereview.review_run
      helpers.assert_eq(
        { rr.parent_review_run_id, rr.incremental, rr.base_ref },
        { initial_id, true, initial_snap }
      )
      helpers.assert_eq(rr.blast_radius.changed_files, { "app.lua", "consumer.lua" })
      helpers.assert_contains(rereview.task_package.instructions, "Incremental Re-Review Context")

      wait_for(function()
        return review.get_reviewer_result(rr.review_run_id) ~= nil
      end, 5000)
      local rr_res = assert(review.get_reviewer_result(rr.review_run_id))
      helpers.assert_eq({ rr_res.status, #rr_res.findings }, { "completed", 0 })

      ctx.restart()
      local ws2 = assert(
        require("pide.workspace").open_default(
          repo,
          { silent = true, skip_git_cache_refresh = true }
        )
      )
      local restored_rr = assert(review.get_review_run(rr.review_run_id, ws2.id))
      helpers.assert_eq(
        { restored_rr.parent_review_run_id, restored_rr.incremental, restored_rr.status },
        { initial_id, true, "completed" }
      )
      helpers.assert_eq(restored_rr.blast_radius.changed_files, { "app.lua", "consumer.lua" })
    end)
  end
)

suite.run()
