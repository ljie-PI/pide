local pide = require("pide")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local git = helpers.git
local wait_for = helpers.wait_for

local suite = helpers.new_suite("review runs")

local function with_workspace(prefix, rules_or_fn, maybe_fn)
  local rules = type(rules_or_fn) == "table" and rules_or_fn or nil
  local fn = type(rules_or_fn) == "function" and rules_or_fn or maybe_fn
  local orig_cwd = vim.fn.getcwd()
  helpers.with_workspace({
    prefix = prefix,
    reply_rules = rules,
    skip_git_cache_refresh = true,
  }, function(ctx)
    ctx.on_cleanup("clear columns override", function()
      require("pide.review").set_columns_override(nil)
    end)
    local function restart()
      helpers.reset_all_modules()
      helpers.cleanup_nvim(orig_cwd)
      vim.g.mapleader = " "
      pide.setup({ agent = { command = ctx.cmd } })
    end
    fn(ctx.ws, ctx.repo, {
      run_dir = ctx.run_dir,
      restart = restart,
      on_cleanup = ctx.on_cleanup,
    })
  end)
end

local function make_findings_fence(findings, observations)
  local payload = { version = 1, findings = findings }
  if observations ~= nil then
    payload.observations = observations
  end
  return table.concat({
    "```pide-review-findings",
    vim.json.encode(payload),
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

local function head_refs_scope(repo)
  local sha = git(repo, "rev-parse", "HEAD")
  return { kind = "refs", base_ref = sha, head_ref = sha }
end

local function commit_app(repo, line2, msg)
  vim.fn.writefile({ "local a = 1", line2, "local c = 3", "return a + b + c" }, repo .. "/app.lua")
  git(repo, "add", "app.lua")
  git(repo, "commit", "-m", msg)
  return git(repo, "rev-parse", "HEAD")
end

local function has_omitted(list, path, reason)
  for _, item in ipairs(list or {}) do
    if item.path == path and item.reason == reason then
      return true
    end
  end
  return false
end

local function capture_next_spawn(ctx)
  local transport_pi = require("pide.transport_pi")
  local orig_spawn = transport_pi.spawn
  local box = { client = nil }
  ctx.on_cleanup("restore transport_pi.spawn", function()
    transport_pi.spawn = orig_spawn
  end)
  transport_pi.spawn = function(...)
    local client, err = orig_spawn(...)
    if client then
      box.client = client
    end
    return client, err
  end
  return box
end

suite.test("ReviewRun and Finding persist to reviews.json and restore across restart", function()
  with_workspace("rev-run-persist", function(ws1, repo, ctx)
    local review = require("pide.review")
    local sha_a = git(repo, "rev-parse", "HEAD")
    local sha_b = commit_app(repo, "local b = 20", "commit B")

    local run = assert(review.create_review_run({
      ws_id = ws1.id,
      thread_id = "th-1",
      run_id = "run-9",
      requirement = { kind = "issue", ref = "SPEC-1", path = "spec.md", revision = "r1" },
      scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
      axes = { standards = true, spec = true },
    }))
    helpers.assert_eq(run.review_run_id, "revrun-1")
    helpers.assert_eq(run.baseline, { kind = "commit", ref = sha_b, recorded_at = run.created_at })

    local updated = assert(review.update_review_run(run.review_run_id, { status = "completed" }))
    helpers.assert_eq(updated.status, "completed")

    local f1 = assert(review.add_finding(run.review_run_id, {
      comment_id = "C-1",
      file = "app.lua",
      side = "modified",
      range = { start_line = 2, end_line = 2 },
      severity = "must_fix",
      evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 20" },
      summary = "Missing input guard",
    }))
    helpers.assert_eq(
      { f1.finding_id, f1.base_ref, f1.target_ref, f1.revision },
      { "finding-1", sha_a, sha_b, sha_b }
    )

    local disk = vim.json.decode(helpers.read_file(repo .. "/.pide/reviews.json"))
    helpers.assert_eq(disk.version, 1)
    helpers.assert_eq(disk.findings[f1.finding_id].summary, "Missing input guard")

    ctx.restart()
    local review2 = require("pide.review")
    local ws2 = assert(
      require("pide.workspace").open_default(repo, { silent = true, skip_git_cache_refresh = true })
    )
    local restored = assert(review2.get_review_run(run.review_run_id, ws2.id))
    helpers.assert_eq({ restored.status, restored.requirement.ref }, { "completed", "SPEC-1" })
    local rf = review2.list_findings(run.review_run_id, ws2.id)
    helpers.assert_eq(#rf, 1)
    helpers.assert_eq({ rf[1].finding_id, rf[1].comment_id }, { f1.finding_id, "C-1" })

    local run2 = assert(review2.create_review_run({
      ws_id = ws2.id,
      thread_id = "th-2",
      requirement = { kind = "dispatch", ref = "user prompt" },
      scope = { kind = "commit", commit = sha_b },
    }))
    helpers.assert_eq(run2.review_run_id, "revrun-2")
  end)
end)

suite.test("ReviewRun and Finding mutations reject read-only workspaces and bad inputs", function()
  with_workspace("rev-run-guards", function(ws, repo, ctx)
    local review = require("pide.review")
    local run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = "th-1",
      axes = { standards = true, spec = false },
      frozen_scope = head_frozen_scope(repo),
    }))

    local _, sev_err = review.add_finding(run.review_run_id, {
      file = "app.lua",
      range = { start_line = 1, end_line = 1 },
      severity = "blocker",
      evidence = { kind = "file_line", ref = "app.lua:1" },
      summary = "Invalid severity",
    })
    helpers.assert_contains(sev_err, "must_fix")

    local _, spec_err = review.update_review_run(
      run.review_run_id,
      { axes = { standards = true, spec = true } },
      ws.id
    )
    helpers.assert_contains(spec_err, "Spec-axis review requires")

    ctx.on_cleanup("restore ws.read_only", function()
      ws.read_only = false
    end)
    ws.read_only = true

    local _, ro_create = review.create_review_run({
      ws_id = ws.id,
      thread_id = "th-2",
      axes = { standards = true, spec = false },
    })
    helpers.assert_eq(ro_create, "workspace is read-only")

    local _, ro_upd = review.update_review_run(run.review_run_id, { status = "cancelled" }, ws.id)
    helpers.assert_eq(ro_upd, "workspace is read-only")

    local _, ro_find = review.add_finding(run.review_run_id, {
      file = "app.lua",
      range = { start_line = 1, end_line = 1 },
      severity = "should_fix",
      evidence = { kind = "spec_clause", ref = "SPEC-1" },
      summary = "Blocked",
    }, ws.id)
    helpers.assert_eq(ro_find, "workspace is read-only")
  end)
end)

suite.test("ReviewRun records commit baseline for refs and snapshot for uncommitted", function()
  with_workspace("rev-baselines", function(ws, repo)
    local review = require("pide.review")
    local workspace = require("pide.workspace")

    local sha_1 = git(repo, "rev-parse", "HEAD")
    local sha_2 = commit_app(repo, "local b = 22", "commit 2")

    local ref_run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = "th-1",
      requirement = { kind = "task_spec", ref = "SPEC-1" },
      scope = { kind = "refs", base_ref = sha_1, head_ref = sha_2 },
    }))
    helpers.assert_eq({ ref_run.scope.head_ref, ref_run.baseline.kind, ref_run.baseline.ref }, {
      sha_2,
      "commit",
      sha_2,
    })

    vim.fn.writefile(
      { "local a = 1", "local b = 99 -- wip", "local c = 3", "return a + b + c" },
      repo .. "/app.lua"
    )
    local wip_run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = "th-1",
      axes = { standards = true, spec = false },
      scope = { kind = "uncommitted" },
    }))
    local snap_1 = assert(wip_run.scope.head_snapshot)
    helpers.assert_match(snap_1, "^[0-9a-f]+$")
    helpers.assert_eq(wip_run.baseline.kind, "snapshot")
    helpers.assert_eq(workspace.resolve_base_ref(repo, snap_1), snap_1)

    local finding = assert(review.add_finding(wip_run.review_run_id, {
      file = "app.lua",
      range = { start_line = 2, end_line = 2 },
      severity = "should_fix",
      evidence = { kind = "file_line", ref = "app.lua:2" },
      summary = "WIP baseline finding",
    }))
    helpers.assert_eq(finding.head_ref, snap_1)

    vim.fn.writefile({ "local extra = true" }, repo .. "/untracked.lua")
    local refreshed =
      assert(review.update_review_run(wip_run.review_run_id, { refresh_baseline = true }))
    assert(refreshed.baseline.ref ~= snap_1)
    helpers.assert_eq(refreshed.scope.head_snapshot, refreshed.baseline.ref)
  end)
end)

suite.test("uncommitted snapshot commit diffs post-snapshot fixes without mutating git", function()
  with_workspace("rev-snap-diff", function(_, repo)
    local review = require("pide.review")
    local workspace = require("pide.workspace")

    vim.fn.writefile({ "local staged = 1" }, repo .. "/staged.lua")
    git(repo, "add", "staged.lua")
    git(repo, "commit", "-m", "add staged.lua")

    vim.fn.writefile({ "local staged = 2 -- pre-snap staged" }, repo .. "/staged.lua")
    git(repo, "add", "staged.lua")
    vim.fn.writefile(
      { "local a = 1", "local pre_snap = true", "local c = 3", "return a + c" },
      repo .. "/app.lua"
    )

    local head_before = git(repo, "rev-parse", "HEAD")
    local status_before = git(repo, "status", "--porcelain=v1", "-uall")
    local index_before = assert(workspace.read_file(repo .. "/.git/index"))

    local snap_sha = assert(review.compute_head_snapshot(repo))
    helpers.assert_eq(git(repo, "rev-parse", "HEAD"), head_before)
    helpers.assert_eq(git(repo, "status", "--porcelain=v1", "-uall"), status_before)
    helpers.assert_eq(assert(workspace.read_file(repo .. "/.git/index")), index_before)
    helpers.assert_contains(git(repo, "show", snap_sha .. ":app.lua"), "local pre_snap = true")
    helpers.assert_eq(git(repo, "diff", snap_sha), "")

    vim.fn.writefile({
      "local a = 1",
      "local pre_snap = true",
      "local post_fix = 42",
      "local c = 3",
      "return a + c",
    }, repo .. "/app.lua")
    local post_diff = git(repo, "diff", snap_sha)
    helpers.assert_contains(post_diff, "+local post_fix = 42")
    helpers.assert_eq(post_diff:find("staged.lua", 1, true), nil)

    vim.fn.writefile({ "local note = 'before'" }, repo .. "/notes.lua")
    local idx_untracked = assert(workspace.read_file(repo .. "/.git/index"))
    local snap2 = assert(review.compute_head_snapshot(repo))
    helpers.assert_eq(git(repo, "show", snap2 .. ":notes.lua"), "local note = 'before'")
    helpers.assert_eq(assert(workspace.read_file(repo .. "/.git/index")), idx_untracked)
  end)
end)

suite.test("corrupt reviews.json fails closed and preserves file across restore", function()
  with_workspace("rev-corrupt-index", function(ws, repo)
    local review = require("pide.review")
    local reviews_path = repo .. "/.pide/reviews.json"
    local payloads = {
      "{broken-json",
      "[]",
      vim.json.encode({ version = 1, review_runs = { "bad-array" } }),
      vim.json.encode({ version = 1, review_runs = { r1 = "not-an-object" } }),
      vim.json.encode({
        version = 1,
        review_runs = {
          ["revrun-1"] = { review_run_id = "dup" },
          ["revrun-2"] = { review_run_id = "dup" },
        },
      }),
      vim.json.encode({
        version = 1,
        review_runs = vim.empty_dict(),
        findings = { f1 = "not-an-object" },
      }),
    }
    vim.fn.mkdir(repo .. "/.pide", "p")
    local blocked_all = true
    for _, bad in ipairs(payloads) do
      review.reset()
      vim.fn.writefile({ bad }, reviews_path)
      local raw = helpers.read_file(reviews_path)
      local restored, rerr = review.restore_workspace(ws)
      local created, cerr = review.create_review_run({
        ws_id = ws.id,
        thread_id = "th-1",
        scope = { kind = "uncommitted", base_ref = "HEAD" },
        axes = { standards = true, spec = false },
      })
      if
        restored ~= nil
        or type(rerr) ~= "string"
        or created ~= nil
        or type(cerr) ~= "string"
        or helpers.read_file(reviews_path) ~= raw
      then
        blocked_all = false
      end
    end
    helpers.assert_eq(blocked_all, true)
    helpers.assert_eq(#review.list_review_runs(ws.id), 0)
  end)
end)

suite.test("unknown future reviews.json version fails closed and preserves file", function()
  with_workspace("rev-future-version", function(ws, repo)
    local review = require("pide.review")
    local reviews_path = repo .. "/.pide/reviews.json"
    local future_payload = vim.json.encode({
      version = 99,
      review_runs = { ["revrun-future"] = { review_run_id = "revrun-future", status = "running" } },
      findings = vim.empty_dict(),
    })
    vim.fn.mkdir(repo .. "/.pide", "p")
    vim.fn.writefile({ future_payload }, reviews_path)

    review.reset()
    local _, rerr = review.restore_workspace(ws)
    helpers.assert_contains(rerr, "unsupported reviews.json version")

    local created, cerr = review.create_review_run({
      ws_id = ws.id,
      thread_id = "th-1",
      axes = { standards = true, spec = false },
    })
    helpers.assert_eq(created, nil)
    assert(cerr ~= nil)
    helpers.assert_eq(helpers.read_file(reviews_path), future_payload .. "\n")
  end)
end)

local function make_legacy_run(id, extra)
  return vim.tbl_extend("force", {
    review_run_id = id,
    ws_id = "ws-old-1",
    thread_id = "th-1",
    scope = { kind = "uncommitted", base_ref = "HEAD" },
    axes = { standards = true, spec = false },
    status = "completed",
    created_at = 100,
    updated_at = 100,
  }, extra)
end

suite.test(
  "review run persists source_origin, validates rework origin, and records dispatch origin",
  function()
    with_workspace("rev-origin-restore", function(ws, repo, ctx)
      local review = require("pide.review")
      local util = require("pide.util")
      local workspace = require("pide.workspace")

      local ws_origin = assert(workspace.origin_of(ws))
      local run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = "th-1",
        frozen_scope = head_frozen_scope(repo),
        axes = { standards = true, spec = false },
      }))
      helpers.assert_eq(workspace.same_origin(run.source_origin, ws_origin), true)

      local finding = assert(review.add_finding(run.review_run_id, {
        file = "app.lua",
        side = "modified",
        range = { start_line = 1, end_line = 1 },
        severity = "must_fix",
        summary = "Check dispatch origin",
        evidence = { kind = "file_line", ref = "app.lua:1" },
      }, ws.id))
      local c_opts = assert(
        review.build_finding_subagent_opts(
          ws.id,
          run.review_run_id,
          finding.finding_id,
          { silent = true }
        )
      )
      c_opts.on_spawn({
        run = { run_id = "run-exec-1", role = "worker" },
        thread = { id = "th-exec-1", ws_id = ws.id },
        task_package = { role = "worker" },
      })

      local saved = assert(vim.json.decode(helpers.read_file(repo .. "/.pide/reviews.json")))
      saved.review_runs["revrun-follow-ok"] = make_legacy_run("revrun-follow-ok", {
        source_origin = ws_origin,
        rework_route = "follow_up",
        rework_thread_id = "th-1",
      })
      saved.review_runs["revrun-follow-moved"] = make_legacy_run("revrun-follow-moved", {
        source_origin = {
          project_id = ws_origin.project_id,
          root = util.normalize_path(ctx.run_dir .. "/moved-elsewhere"),
        },
        rework_route = "follow_up",
        rework_thread_id = "th-1",
      })
      saved.review_runs["revrun-subagent-legacy"] = make_legacy_run("revrun-subagent-legacy", {
        source_origin = ws_origin,
        rework_route = "subagent",
        rework_run_id = "run-old-1",
      })
      assert(ws.store:write_json("reviews.json", saved))

      review.reset()
      assert(review.restore_workspace(ws))

      local r_ok = assert(review.get_review_run("revrun-follow-ok", ws.id))
      helpers.assert_eq(workspace.same_origin(r_ok.rework_target_origin, ws), true)
      local r_moved = assert(review.get_review_run("revrun-follow-moved", ws.id))
      helpers.assert_eq({ r_moved.source_origin_unverified, r_moved.rework_target_unverified }, {
        true,
        true,
      })
      local r_sub = assert(review.get_review_run("revrun-subagent-legacy", ws.id))
      helpers.assert_eq(r_sub.rework_target_unverified, true)
      local disps = review.get_finding_dispatches(ws.id, run.review_run_id, finding.finding_id)
      helpers.assert_eq(workspace.same_origin(disps[1].execution_origin, ws), true)
    end)
  end
)

suite.test(
  "frozen A..B materialization reads A and B when HEAD is C with deletes and renames",
  function()
    with_workspace("rev-frozen-ab", function(ws, repo)
      local review = require("pide.review")
      local thread = require("pide.thread")

      vim.fn.writefile({ "local obsolete = true", "return obsolete" }, repo .. "/obsolete.lua")
      vim.fn.writefile({ "local old_name = 1", "return old_name" }, repo .. "/old_mod.lua")
      git(repo, "add", "obsolete.lua", "old_mod.lua")
      git(repo, "commit", "-m", "commit A")
      local sha_a = git(repo, "rev-parse", "HEAD")

      vim.fn.writefile(
        { "local a = 1", "local b = 42 -- bug_in_B", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      vim.fn.delete(repo .. "/obsolete.lua")
      vim.fn.delete(repo .. "/old_mod.lua")
      vim.fn.writefile(
        { "local old_name = 1", "local renamed_in_B = true", "return old_name" },
        repo .. "/new_mod.lua"
      )
      git(repo, "add", "-A")
      git(repo, "commit", "-m", "commit B")
      local sha_b = git(repo, "rev-parse", "HEAD")

      vim.fn.writefile(
        { "local a = 1", "local b = 2 -- fixed_in_C", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      vim.fn.writefile({ "local only_in_C = true" }, repo .. "/c_only.lua")
      git(repo, "add", "-A")
      git(repo, "commit", "-m", "commit C")

      local th = assert(thread.create({ ws_id = ws.id, title = "FrozenABThread" }))
      local rev_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
        scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
      }))
      helpers.assert_eq(
        { rev_run.frozen.base_sha, rev_run.frozen.head_sha, rev_run.frozen.source },
        {
          sha_a,
          sha_b,
          "git_refs",
        }
      )

      local mat = assert(review.materialize_frozen_review(repo, rev_run))
      helpers.assert_eq(mat.partial_coverage, false)

      local instr = review.build_reviewer_instructions(rev_run, { ws = ws, materialization = mat })
      helpers.assert_contains(instr, "local b = 42 -- bug_in_B")
      helpers.assert_eq(instr:find("fixed_in_C", 1, true), nil)
      helpers.assert_eq(instr:find("only_in_C", 1, true), nil)
      helpers.assert_contains(instr, "obsolete.lua (D)")
      helpers.assert_contains(instr, "old_mod.lua -> new_mod.lua (R)")
      helpers.assert_contains(instr, "renamed_in_B")
    end)
  end
)

suite.test("frozen uncommitted snapshot isolates post-snapshot WIP edits", function()
  with_workspace("rev-frozen-wip", function(ws, repo)
    local review = require("pide.review")
    local thread = require("pide.thread")

    vim.fn.writefile(
      { "local a = 1", "local wip = 'frozen_v1'", "local c = 3", "return a + c" },
      repo .. "/app.lua"
    )
    local th = assert(thread.create({ ws_id = ws.id, title = "FrozenWipThread" }))
    local rev_run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = th.id,
      axes = { standards = true, spec = false },
      scope = { kind = "uncommitted" },
    }))
    helpers.assert_eq(rev_run.frozen.source, "worktree_snapshot")
    helpers.assert_eq(rev_run.frozen.snapshot_sha, rev_run.snapshot_sha)

    vim.fn.writefile(
      { "local a = 1", "local wip = 'mutated_after_snap'", "local c = 3", "return a + c" },
      repo .. "/app.lua"
    )
    local instr = review.build_reviewer_instructions(rev_run, { ws = ws })
    helpers.assert_contains(instr, "frozen_v1")
    helpers.assert_eq(instr:find("mutated_after_snap", 1, true), nil)
  end)
end)

suite.test(
  "frozen uncommitted snapshot excludes unsaved buffers by default and includes on opt-in",
  function()
    with_workspace("rev-frozen-unsaved", function(_, repo)
      local review = require("pide.review")

      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/helper.lua"))
      local helper_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(helper_buf, 2, 3, false, { "  return x * 99 -- unsaved_edit" })

      local excl = assert(review.resolve_frozen_scope(repo, { kind = "uncommitted" }))
      helpers.assert_eq(excl.includes_unsaved_buffers, false)
      helpers.assert_eq(
        has_omitted(excl.omitted_files, "helper.lua", "unsaved_buffer_excluded"),
        true
      )

      local incl = assert(review.resolve_frozen_scope(repo, { kind = "uncommitted" }, {
        include_unsaved_buffers = true,
      }))
      helpers.assert_eq(incl.includes_unsaved_buffers, true)
      local mat = assert(review.materialize_frozen_review(repo, incl))
      helpers.assert_eq(mat.partial_coverage, false)
      helpers.assert_contains(mat.materialized_files[1].modified_lines[3], "unsaved_edit")
      helpers.assert_eq(vim.bo[helper_buf].modified, true)
    end)
  end
)

suite.test("start_reviewer_run refuses reused worktree with mismatched HEAD", function()
  with_workspace("rev-exec-mismatch", function(ws, repo, ctx)
    local review = require("pide.review")
    local subagents = require("pide.subagents")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local sha_a = git(repo, "rev-parse", "HEAD")
    local sha_b = commit_app(repo, "local b = 20 -- B", "commit B")
    local sha_c = commit_app(repo, "local b = 30 -- C", "commit C")

    local wt_base = ctx.run_dir .. "/exec-wt-base"
    vim.fn.mkdir(wt_base, "p")
    local wt_c = assert(workspace.create_managed({
      source_root = repo,
      name = "wt-at-c",
      branch = "review/wt-at-c",
      base_ref = sha_c,
      worktree_base = wt_base,
      silent = true,
    }))

    local th = assert(thread.create({ ws_id = ws.id, title = "ExecMismatchThread" }))
    local res, err = review.start_reviewer_run({
      ws_id = ws.id,
      thread_id = th.id,
      axes = { standards = true, spec = false },
      scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
      execution_workspace_id = wt_c.id,
      silent = true,
    })
    helpers.assert_eq(res, nil)
    helpers.assert_contains(err, "HEAD mismatch")
    helpers.assert_eq(#review.list_review_runs(ws.id), 0)
    helpers.assert_eq(#subagents.list(ws.id), 0)
  end)
end)

suite.test(
  "start_reviewer_run rejects reused worktree at base_sha for uncommitted snapshot",
  function()
    with_workspace("rev-exec-snap-base", function(ws, repo, ctx)
      local review = require("pide.review")
      local subagents = require("pide.subagents")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local base_sha = git(repo, "rev-parse", "HEAD")
      vim.fn.writefile(
        { "local a = 1", "local wip = 'uncommitted_edit'", "local c = 3", "return a + c" },
        repo .. "/app.lua"
      )
      local wt_base = ctx.run_dir .. "/exec-wt-snap"
      vim.fn.mkdir(wt_base, "p")
      local wt_at_base = assert(workspace.create_managed({
        source_root = repo,
        name = "wt-at-base",
        branch = "review/wt-at-base",
        base_ref = base_sha,
        worktree_base = wt_base,
        silent = true,
      }))

      local th = assert(thread.create({ ws_id = ws.id, title = "ExecSnapBaseThread" }))
      local res, err = review.start_reviewer_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
        scope = { kind = "uncommitted" },
        execution_workspace_id = wt_at_base.id,
        silent = true,
      })
      helpers.assert_eq(res, nil)
      helpers.assert_contains(err, "HEAD mismatch")
      helpers.assert_eq(#review.list_review_runs(ws.id), 0)
      helpers.assert_eq(#subagents.list(ws.id), 0)
    end)
  end
)

suite.test("start_reviewer_run refuses dirty reused execution worktree", function()
  with_workspace("rev-exec-dirty", function(ws, repo, ctx)
    local review = require("pide.review")
    local subagents = require("pide.subagents")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local sha_a = git(repo, "rev-parse", "HEAD")
    local sha_b = commit_app(repo, "local b = 20 -- B", "commit B")

    local wt_base = ctx.run_dir .. "/exec-wt-dirty"
    vim.fn.mkdir(wt_base, "p")
    local wt_b = assert(workspace.create_managed({
      source_root = repo,
      name = "wt-at-b",
      branch = "review/wt-at-b",
      base_ref = sha_b,
      worktree_base = wt_base,
      silent = true,
    }))
    vim.fn.writefile({ "-- dirty edit" }, wt_b.root .. "/dirty.lua")

    local th = assert(thread.create({ ws_id = ws.id, title = "ExecDirtyThread" }))
    local res, err = review.start_reviewer_run({
      ws_id = ws.id,
      thread_id = th.id,
      axes = { standards = true, spec = false },
      scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
      execution_workspace_id = wt_b.id,
      silent = true,
    })
    helpers.assert_eq(res, nil)
    helpers.assert_contains(err, "dirty")
    helpers.assert_eq(#review.list_review_runs(ws.id), 0)
    helpers.assert_eq(#subagents.list(ws.id), 0)
  end)
end)

suite.test(
  "start_reviewer_run dispatches on clean reused execution worktree at matching HEAD",
  function()
    with_workspace("rev-exec-clean", {
      rules = {
        { contains = "Frozen Review Materialization", reply = make_findings_fence({}) },
      },
    }, function(ws, repo, ctx)
      local review = require("pide.review")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local sha_a = git(repo, "rev-parse", "HEAD")
      local sha_b = commit_app(repo, "local b = 20 -- B", "commit B")

      local wt_base = ctx.run_dir .. "/exec-wt-clean"
      vim.fn.mkdir(wt_base, "p")
      local wt_b = assert(workspace.create_managed({
        source_root = repo,
        name = "wt-at-b",
        branch = "review/wt-at-b",
        base_ref = sha_b,
        worktree_base = wt_base,
        silent = true,
      }))

      local th = assert(thread.create({ ws_id = ws.id, title = "ExecCleanThread" }))
      local ok_res = assert(review.start_reviewer_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
        scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
        execution_workspace_id = wt_b.id,
        silent = true,
      }))
      helpers.assert_eq(ok_res.run.execution_workspace_id, wt_b.id)
      local rev_id = ok_res.review_run.review_run_id
      wait_for(function()
        return review.get_reviewer_result(rev_id) ~= nil
      end, 5000)
      local finished = assert(review.get_reviewer_result(rev_id))
      helpers.assert_eq({ finished.status, finished.full_pass }, { "completed", true })
    end)
  end
)

suite.test(
  "partial coverage from binary or budget-truncated files never claims full pass",
  function()
    with_workspace("rev-partial-cov", {
      rules = { { contains = "Coverage: PARTIAL", reply = make_findings_fence({}) } },
    }, function(ws, repo)
      local review = require("pide.review")
      local thread = require("pide.thread")

      local sha_a = git(repo, "rev-parse", "HEAD")
      local bin_f = assert(io.open(repo .. "/logo.bin", "wb"))
      bin_f:write("\137PNG\r\n\26\n\0\0\0\rIHDR\0\1\2\3")
      bin_f:close()
      vim.fn.writefile({ "local x = 1", "return x" }, repo .. "/alpha.lua")
      vim.fn.writefile({ "local p = 1", "return p" }, repo .. "/beta.lua")
      git(repo, "add", "logo.bin", "alpha.lua", "beta.lua")
      git(repo, "commit", "-m", "add binary and text files")
      local sha_b = git(repo, "rev-parse", "HEAD")

      local th = assert(thread.create({ ws_id = ws.id, title = "PartialCovThread" }))
      local started = assert(review.start_reviewer_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
        scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
        materialization_opts = { max_files = 1 },
        silent = true,
      }))
      helpers.assert_eq({ started.coverage.partial_coverage, started.coverage.status }, {
        true,
        "partial",
      })
      helpers.assert_eq(has_omitted(started.coverage.omitted_files, "logo.bin", "binary"), true)
      helpers.assert_eq(
        has_omitted(started.coverage.omitted_files, "beta.lua", "budget_truncated"),
        true
      )
      helpers.assert_contains(started.task_package.instructions, "Coverage: PARTIAL")

      local rev_id = started.review_run.review_run_id
      wait_for(function()
        return review.get_reviewer_result(rev_id) ~= nil
      end, 5000)

      local res = assert(review.get_reviewer_result(rev_id))
      helpers.assert_eq(
        { res.status, #res.findings, res.partial_coverage, res.full_pass, res.verdict },
        {
          "completed",
          0,
          true,
          false,
          "incomplete",
        }
      )
      local saved = assert(review.get_review_run(rev_id, ws.id))
      helpers.assert_eq({ saved.partial_coverage, saved.full_pass, saved.verdict }, {
        true,
        false,
        "incomplete",
      })
    end)
  end
)

suite.test("materialize_frozen_review marks missing Git object as partial coverage", function()
  with_workspace("rev-missing-obj", function(_, repo)
    local review = require("pide.review")
    local sha_a = git(repo, "rev-parse", "HEAD")

    local missing_mat = assert(review.materialize_frozen_review(repo, {
      kind = "refs",
      base_sha = sha_a,
      head_sha = string.rep("f", 40),
      target_sha = string.rep("f", 40),
      source = "git_refs",
    }))
    helpers.assert_eq(
      { missing_mat.partial_coverage, missing_mat.coverage.full_coverage },
      { true, false }
    )
    helpers.assert_eq(missing_mat.omitted_files[1].reason, "missing_object")
  end)
end)

suite.test(
  "pre-landing evidence rejects wrong side, out-of-bounds, deleted file, and stale snapshot",
  function()
    with_workspace("rev-ev-file-rejects", function(ws, repo)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")

      vim.fn.writefile({ "local deleted_line = 1" }, repo .. "/gone.lua")
      git(repo, "add", "gone.lua")
      git(repo, "commit", "-m", "commit A")
      local sha_a = git(repo, "rev-parse", "HEAD")

      vim.fn.writefile(
        { "local a = 1", "local b = 42 -- modified_B", "local c = 3", "return a + b + c" },
        repo .. "/app.lua"
      )
      vim.fn.delete(repo .. "/gone.lua")
      git(repo, "add", "-A")
      git(repo, "commit", "-m", "commit B")
      local sha_b = git(repo, "rev-parse", "HEAD")

      local th = assert(thread.create({ ws_id = ws.id, title = "RejectFileThread" }))
      local rev_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
        scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
      }))

      local landed = assert(review.land_findings(rev_run.review_run_id, {
        {
          axis = "standards",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 999, end_line = 999 },
          summary = "Out of bounds line",
          evidence = { kind = "file_line", ref = "app.lua:999" },
        },
        {
          axis = "standards",
          severity = "must_fix",
          file = "gone.lua",
          side = "modified",
          range = { start_line = 1, end_line = 1 },
          summary = "Deleted file on modified side",
          evidence = { kind = "file_line", ref = "gone.lua:1", text = "local deleted_line = 1" },
        },
        {
          axis = "standards",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          summary = "Quote belongs to base side",
          evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
        },
        {
          axis = "standards",
          severity = "must_fix",
          file = "ghost.lua",
          side = "modified",
          range = { start_line = 1, end_line = 1 },
          summary = "Nonexistent file",
          evidence = { kind = "file_line", ref = "ghost.lua:1", text = "local ghost = true" },
        },
        {
          axis = "standards",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          revision = sha_a,
          summary = "Stale snapshot revision",
          evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 42 -- modified_B" },
        },
      }, { ws_id = ws.id }))

      helpers.assert_eq({ #landed.findings, #landed.comments, #comments.list(ws.id) }, { 0, 0, 0 })
      helpers.assert_eq({ #landed.rejected_findings, #landed.unverified_observations }, { 5, 5 })
      local reasons = {}
      for _, rej in ipairs(landed.rejected_findings) do
        reasons[rej.reason] = (reasons[rej.reason] or 0) + 1
      end
      helpers.assert_eq(reasons, {
        line_out_of_bounds = 1,
        wrong_side = 2,
        file_not_in_snapshot = 1,
        stale_snapshot = 1,
      })

      local _, rework_err = review.route_rework(ws.id, rev_run.review_run_id)
      helpers.assert_contains(rework_err, "no open findings")
    end)
  end
)

suite.test(
  "pre-landing evidence rejects fabricated command_output and accepts background output",
  function()
    with_workspace("rev-ev-cmd", function(ws, repo)
      local background = require("pide.background")
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "CmdEvidenceThread" }))
      local rev_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
        frozen_scope = head_frozen_scope(repo),
      }))
      local task = assert(background.start({
        ws_id = ws.id,
        command = { helpers.PYTHON, "-c", "print('OBSERVED_FAIL app.lua:2')" },
        reason = "verify observable command output",
      }))
      wait_for(function()
        local cur = background.get(task.task_id)
        return cur and cur.status ~= "running"
      end, 5000)

      local landed = assert(review.land_findings(rev_run.review_run_id, {
        {
          axis = "standards",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          summary = "Fabricated command never ran",
          evidence = { kind = "command_output", ref = "make nonexistent", text = "FAIL: fake" },
        },
        {
          axis = "standards",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          summary = "Fabricated output text",
          evidence = { kind = "command_output", ref = task.task_id, text = "FABRICATED_LINE_999" },
        },
        {
          axis = "standards",
          severity = "should_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          summary = "Real observed background failure",
          evidence = {
            kind = "command_output",
            ref = task.task_id,
            text = "OBSERVED_FAIL app.lua:2",
          },
        },
      }, { ws_id = ws.id }))

      helpers.assert_eq({ #landed.findings, #landed.comments, #comments.list(ws.id) }, { 1, 1, 1 })
      helpers.assert_eq(landed.findings[1].summary, "Real observed background failure")
      helpers.assert_eq(
        { landed.rejected_findings[1].reason, landed.rejected_findings[2].reason },
        { "unverified_command_output", "fabricated_command_output" }
      )
    end)
  end
)

suite.test(
  "verify_finding_evidence checks nil side default, invalid side, and float range",
  function()
    with_workspace("rev-ev-side-range", function(ws, repo)
      local review = require("pide.review")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "SideRangeThread" }))
      local rev_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
        frozen_scope = head_frozen_scope(repo),
      }))

      local nil_side = review.verify_finding_evidence(ws, rev_run, {
        file = "app.lua",
        side = nil,
        range = { start_line = 1, end_line = 1 },
        evidence = { kind = "file_line", ref = "app.lua:1" },
      })
      helpers.assert_eq({ nil_side.ok, nil_side.location.side }, { true, "modified" })

      local bad_side = review.verify_finding_evidence(ws, rev_run, {
        file = "app.lua",
        side = "head",
        range = { start_line = 1, end_line = 1 },
        evidence = { kind = "file_line", ref = "app.lua:1" },
      })
      helpers.assert_eq({ bad_side.ok, bad_side.reason }, { false, "invalid_side" })

      local float_start = review.verify_finding_evidence(ws, rev_run, {
        file = "app.lua",
        side = "modified",
        range = { start_line = 1.5, end_line = 2 },
        evidence = { kind = "file_line", ref = "app.lua:1" },
      })
      helpers.assert_eq({ float_start.ok, float_start.reason }, { false, "invalid_range" })

      local float_end = review.verify_finding_evidence(ws, rev_run, {
        file = "app.lua",
        side = "modified",
        range = { start_line = 1, end_line = 2.2 },
        evidence = { kind = "file_line", ref = "app.lua:1" },
      })
      helpers.assert_eq({ float_end.ok, float_end.reason }, { false, "invalid_range" })
    end)
  end
)

suite.test(
  "pre-landing evidence validates versioned spec_clause and rejects stale or unversioned",
  function()
    with_workspace("rev-ev-spec", function(ws, repo)
      local review = require("pide.review")
      local thread = require("pide.thread")

      vim.fn.writefile({
        "# Feature Spec",
        "- AC-1: Frozen review must read exact Git objects.",
        "- AC-2: Reject unverified findings before landing.",
      }, repo .. "/spec.md")
      git(repo, "add", "spec.md")
      git(repo, "commit", "-m", "add spec")

      local th = assert(thread.create({ ws_id = ws.id, title = "SpecEvidenceThread" }))
      local frozen = head_frozen_scope(repo)
      local rev_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        requirement = { kind = "issue", ref = "SPEC-1", path = "spec.md", revision = "v2" },
        frozen_scope = frozen,
      }))
      local landed = assert(review.land_findings(rev_run.review_run_id, {
        {
          axis = "spec",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          summary = "Valid versioned spec clause",
          evidence = {
            kind = "spec_clause",
            ref = "SPEC-1 AC-2@v2",
            text = "Reject unverified findings before landing.",
          },
        },
        {
          axis = "spec",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          summary = "Stale spec version",
          evidence = { kind = "spec_clause", ref = "SPEC-1 AC-2@v1" },
        },
        {
          axis = "spec",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          summary = "Missing clause",
          evidence = { kind = "spec_clause", ref = "SPEC-1 AC-99", text = "Invented" },
        },
      }, { ws_id = ws.id }))

      helpers.assert_eq({ #landed.findings, #landed.comments }, { 1, 1 })
      helpers.assert_eq(
        { landed.rejected_findings[1].reason, landed.rejected_findings[2].reason },
        { "stale_requirement_version", "spec_clause_mismatch" }
      )

      local unv_run = assert(review.create_review_run({
        ws_id = ws.id,
        thread_id = th.id,
        requirement = { kind = "issue", ref = "SPEC-1" },
        requirement_text = "- AC-1: Frozen review must read exact Git objects.",
        frozen_scope = frozen,
      }))
      local unv_landed = assert(review.land_findings(unv_run.review_run_id, {
        {
          axis = "spec",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 1, end_line = 1 },
          summary = "Unversioned clause",
          evidence = { kind = "spec_clause", ref = "SPEC-1 AC-1" },
        },
      }, { ws_id = ws.id }))
      helpers.assert_eq(#unv_landed.findings, 0)
      helpers.assert_eq(unv_landed.rejected_findings[1].reason, "unversioned_requirement")
    end)
  end
)

suite.test("single reviewer run covers Standards and Spec axes and lands findings", function()
  local payload = make_findings_fence({
    {
      axis = "standards",
      severity = "should_fix",
      file = "app.lua",
      side = "modified",
      range = { start_line = 2, end_line = 2 },
      title = "Avoid magic constant",
      summary = "Extract named constant for b",
      evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
    },
    {
      axis = "spec",
      severity = "must_fix",
      file = "helper.lua",
      side = "modified",
      range = { start_line = 3, end_line = 3 },
      summary = "Missing nil guard required by SPEC-1",
      evidence = { kind = "spec_clause", ref = "SPEC-1 AC #2", text = "must guard nil" },
      requirement_ref = "SPEC-1",
    },
    {
      axis = "standards",
      severity = "nit",
      file = "app.lua",
      range = { start_line = 1, end_line = 1 },
      summary = "Unverified hunch without evidence",
    },
  }, { "Might benefit from profiling later" })

  with_workspace("rev-single-run", {
    rules = { { contains = "Axis 2: Spec", reply = payload } },
  }, function(ws)
    local comments = require("pide.comments")
    local review = require("pide.review")
    local subagents = require("pide.subagents")
    local thread = require("pide.thread")

    local parent_th = assert(thread.create({ ws_id = ws.id, title = "FeatureThread" }))
    local started = assert(review.start_reviewer_run({
      ws_id = ws.id,
      thread_id = parent_th.id,
      requirement = { kind = "issue", ref = "SPEC-1", path = "spec.md", revision = "v1" },
      requirement_text = "Verify single-run review.\n- AC #2: must guard nil in helper.lua",
      silent = true,
    }))
    helpers.assert_eq(started.run.role, "reviewer")
    helpers.assert_eq(started.run.workspace_resolution.effective_mode, "worktree")
    helpers.assert_eq(#subagents.list(ws.id), 1)
    helpers.assert_contains(started.task_package.instructions, "## Axis 1: Standards")
    helpers.assert_contains(started.task_package.instructions, "## Axis 2: Spec")

    local rev_id = started.review_run.review_run_id
    wait_for(function()
      return review.get_reviewer_result(rev_id) ~= nil
    end, 5000)

    local res = assert(review.get_reviewer_result(rev_id))
    helpers.assert_eq({ res.status, #res.findings, #res.comments, res.unverified_count }, {
      "completed",
      2,
      2,
      2,
    })
    local saved = review.list_findings(rev_id, ws.id)
    helpers.assert_eq({ saved[1].axis, saved[1].comment_id }, { "standards", "C-1" })
    helpers.assert_eq({ saved[2].axis, saved[2].comment_id }, { "spec", "C-2" })
    helpers.assert_eq(#comments.list(ws.id), 2)
  end)
end)

suite.test("reviewer run downgrades default worktree to current on dirty working tree", function()
  with_workspace("rev-dirty-downgrade", {
    rules = { { contains = "Axis 2: Spec", reply = make_findings_fence({}) } },
  }, function(ws, repo)
    local review = require("pide.review")
    local thread = require("pide.thread")

    local parent_th = assert(thread.create({ ws_id = ws.id, title = "DirtyDowngradeThread" }))
    vim.fn.writefile({ "local dirty = true" }, repo .. "/app.lua")
    local started = assert(review.start_reviewer_run({
      ws_id = ws.id,
      thread_id = parent_th.id,
      requirement = { kind = "dispatch", ref = "dirty-check" },
      silent = true,
    }))
    helpers.assert_eq(started.run.execution_workspace_id, ws.id)
    helpers.assert_eq(started.run.workspace_resolution.effective_mode, "current")
    helpers.assert_eq(started.run.workspace_resolution.downgraded, true)

    local rev_id = started.review_run.review_run_id
    wait_for(function()
      return review.get_reviewer_result(rev_id) ~= nil
    end, 5000)
    helpers.assert_eq(review.get_reviewer_result(rev_id).status, "completed")
  end)
end)

suite.test(
  "reviewer run rejects Spec-only start without requirement and fails malformed output",
  function()
    with_workspace("rev-malformed-and-spec", {
      rules = {
        { contains = "MALFORMED_REVIEW_OUTPUT", reply = "No structured block here." },
      },
    }, function(ws, repo)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local subagents = require("pide.subagents")
      local thread = require("pide.thread")

      local parent_th = assert(thread.create({ ws_id = ws.id, title = "MalformedThread" }))
      local blocked, block_err = review.start_reviewer_run({
        ws_id = ws.id,
        thread_id = parent_th.id,
        axes = { standards = false, spec = true },
        silent = true,
      })
      helpers.assert_eq(blocked, nil)
      helpers.assert_contains(block_err, "Spec-axis review requires")
      helpers.assert_eq(#subagents.list(ws.id), 0)

      local bad = assert(review.start_reviewer_run({
        ws_id = ws.id,
        thread_id = parent_th.id,
        requirement = { kind = "dispatch", ref = "MALFORMED_REVIEW_OUTPUT" },
        scope = head_refs_scope(repo),
        workspace = { mode = "current", ws_id = ws.id },
        silent = true,
      }))
      local bad_id = bad.review_run.review_run_id
      wait_for(function()
        return review.get_reviewer_result(bad_id) ~= nil
      end, 5000)

      local res = assert(review.get_reviewer_result(bad_id))
      helpers.assert_eq(res.status, "failed")
      helpers.assert_contains(res.error, "missing pide-review-findings")
      helpers.assert_eq(#review.list_findings(bad_id, ws.id), 0)
      helpers.assert_eq(#comments.list(ws.id), 0)
    end)
  end
)

suite.test(
  "landed reviewer finding comments preserve invariants, reject read-only, and survive restart",
  function()
    with_workspace("rev-finding-comment", function(ws1, repo, ctx)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")

      local sha_a = git(repo, "rev-parse", "HEAD")
      local sha_b = commit_app(repo, "local b = 42 -- reviewed", "commit B")

      local th = assert(thread.create({ ws_id = ws1.id, title = "OriginThread" }))
      local rev_run = assert(review.create_review_run({
        ws_id = ws1.id,
        thread_id = th.id,
        run_id = "run-rev-1",
        requirement = { kind = "issue", ref = "SPEC-1" },
        scope = { kind = "refs", base_ref = sha_a, head_ref = sha_b },
      }))

      ctx.on_cleanup("restore ws1.read_only", function()
        ws1.read_only = false
      end)
      ws1.read_only = true
      local _, ro_err = review.land_findings(rev_run.review_run_id, {
        {
          axis = "spec",
          severity = "must_fix",
          file = "app.lua",
          range = { start_line = 2, end_line = 2 },
          summary = "Blocked",
          evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 42 -- reviewed" },
        },
      }, { ws_id = ws1.id })
      ws1.read_only = false
      helpers.assert_eq(ro_err, "workspace is read-only")

      local landed = assert(review.land_findings(rev_run.review_run_id, {
        {
          axis = "spec",
          severity = "must_fix",
          file = "app.lua",
          side = "modified",
          range = { start_line = 2, end_line = 2 },
          summary = "Constant 42 violates spec",
          evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 42 -- reviewed" },
          suggestion = "Use configured limit",
        },
      }, { ws_id = ws1.id }))

      local c = assert(landed.comments[1])
      helpers.assert_eq(
        { c.persisted, c.confirmation, c.origin, c.selected, comments.is_sendable(c) },
        { "sent", "pending", "reviewer", false, false }
      )
      helpers.assert_eq({ #c.messages, c.messages[1].role, c.target_ref }, { 1, "agent", sha_b })

      local tamper, tamper_err = comments.edit_draft(c.id, "overwrite", ws1.id)
      helpers.assert_eq(tamper, nil)
      assert(tamper_err ~= nil)

      local _, bad_err = comments.create_comment({
        ws_id = ws1.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "Invalid",
        persisted = "reviewer_finding",
      })
      helpers.assert_contains(bad_err, "invalid persisted status")

      ctx.restart()
      local ws2 = assert(
        require("pide.workspace").open_default(
          repo,
          { silent = true, skip_git_cache_refresh = true }
        )
      )
      local restored = assert(comments.restore_workspace(ws2))
      helpers.assert_eq(#restored, 1)
      local rc = assert(comments.get(c.id, ws2.id))
      helpers.assert_eq({ rc.persisted, rc.origin, comments.is_sendable(rc) }, {
        "sent",
        "reviewer",
        false,
      })
    end)
  end
)

suite.test("reviewer finding supports follow-up, queue withdraw, and resend", function()
  with_workspace("rev-finding-followup", {
    rules = {
      {
        contains = "Constant 42 violates spec",
        reply = "[C-1] Fixed constant 42 per reviewer finding.",
      },
    },
  }, function(ws, repo)
    local comments = require("pide.comments")
    local review = require("pide.review")
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "FixThread" }))
    local rev_run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = th.id,
      requirement = { kind = "issue", ref = "SPEC-1" },
      frozen_scope = head_frozen_scope(repo),
    }))
    local landed = assert(review.land_findings(rev_run.review_run_id, {
      {
        axis = "spec",
        severity = "must_fix",
        file = "app.lua",
        side = "modified",
        range = { start_line = 2, end_line = 2 },
        summary = "Constant 42 violates spec",
        evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
      },
    }, { ws_id = ws.id }))
    local c = assert(landed.comments[1])
    local orig_text = c.messages[1].text

    local dock = assert(comments.open_dock())
    local dock_text = helpers.buf_text(dock.buf)
    helpers.assert_contains(dock_text, "Agent:")
    helpers.assert_eq(dock_text:find("User:", 1, true), nil)

    assert(comments.set_follow_up(c.id, "Please fix this and add a guard", ws.id))
    helpers.assert_eq({ c.selected, comments.is_sendable(c) }, { true, true })

    assert(thread.send(th.id, "HOLD:busy"))
    wait_for(function()
      return th.status == "running"
    end, 3000)

    local sent = assert(comments.send_comments({
      ws_id = ws.id,
      comment_ids = { c.id },
      target_thread_id = th.id,
    }))
    helpers.assert_eq({ sent.queued, sent.lane, comments.runtime_status(ws.id, c.id) }, {
      true,
      "follow_up",
      "queued",
    })

    assert(thread.withdraw_queue_item(th.id, "follow_up", 1))
    helpers.assert_eq({ #c.messages, c.messages[1].text, c.draft_follow_up }, {
      1,
      orig_text,
      "Please fix this and add a guard",
    })

    assert(thread.stop(th.id))
    local resend = assert(comments.send_comments({
      ws_id = ws.id,
      comment_ids = { c.id },
      target_thread_id = th.id,
    }))
    helpers.assert_eq(resend.queued, false)
    wait_for(function()
      return #c.messages == 3 and c.confirmation == "pending"
    end, 5000)
    helpers.assert_eq(c.messages[3].text, "Fixed constant 42 per reviewer finding.")
  end)
end)

suite.test(
  "start_reviewer_run degrades to standards_only and notifies only after launch",
  function()
    with_workspace("rev-degrade-timing", {
      rules = { { contains = "Review changes", reply = make_findings_fence({}) } },
    }, function(ws, repo, ctx)
      local review = require("pide.review")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "DegradeTimingThread" }))
      local notices = {}
      local orig_notify = vim.notify
      ctx.on_cleanup("restore vim.notify", function()
        vim.notify = orig_notify
      end)
      vim.notify = function(msg, level)
        table.insert(notices, { msg = tostring(msg), level = level })
      end

      local prefill =
        assert(review.resolve_requirement_fallback({ ws_id = ws.id, thread_id = th.id }))
      helpers.assert_eq(
        { prefill.source, prefill.degraded, #notices },
        { "standards_only", true, 0 }
      )

      local failed = review.start_reviewer_run({
        ws_id = ws.id,
        thread_id = th.id,
        scope = { kind = "commit", commit = "nonexistent-ref-xyz" },
      })
      helpers.assert_eq({ failed, #notices }, { nil, 0 })

      local started = assert(review.start_reviewer_run({
        ws_id = ws.id,
        thread_id = th.id,
        scope = head_refs_scope(repo),
        workspace = { mode = "current", ws_id = ws.id },
      }))
      helpers.assert_eq(
        { started.requirement_resolution.source, started.review_run.axes.spec },
        { "standards_only", false }
      )
      local saw_notice = false
      for _, n in ipairs(notices) do
        if n.msg:find("Standards only", 1, true) then
          saw_notice = true
        end
      end
      helpers.assert_eq(saw_notice, true)

      wait_for(function()
        local cur = review.get_review_run(started.review_run.review_run_id, ws.id)
        return cur and cur.status == "completed"
      end, 5000)
    end)
  end
)

suite.test(
  "restarting running ReviewRun with lost executor marks failed without auto-rerun",
  function()
    local review_output = make_findings_fence({
      {
        axis = "standards",
        severity = "must_fix",
        file = "app.lua",
        side = "modified",
        range = { start_line = 2, end_line = 2 },
        summary = "Guard b before return",
        evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
      },
    })

    with_workspace("rev-restart-lost", {
      rules = {
        { contains = "first-slow-pass", gate = "lost-pass", reply = review_output },
        { contains = "Review changes", reply = review_output },
      },
    }, function(ws, repo, ctx)
      local review = require("pide.review")
      local subagents = require("pide.subagents")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "RestartLostThread" }))
      local started = assert(review.start_reviewer_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
        scope = head_refs_scope(repo),
        extra_sections = "first-slow-pass",
        workspace = { mode = "current", ws_id = ws.id },
        silent = true,
      }))
      local first_id = started.review_run.review_run_id
      local first_sub_id = started.run.run_id
      helpers.assert_eq(started.review_run.status, "running")

      ctx.restart()
      local runs_path = repo .. "/.pide/runs.json"
      local runs_disk = vim.json.decode(helpers.read_file(runs_path))
      runs_disk.runs[first_sub_id].status = "running"
      runs_disk.runs[first_sub_id].pid = 99999999
      runs_disk.runs[first_sub_id].ended_at = nil
      runs_disk.runs[first_sub_id].reason = nil
      vim.fn.writefile({ vim.json.encode(runs_disk) }, runs_path)

      local ws2 = assert(
        require("pide.workspace").open_default(
          repo,
          { silent = true, skip_git_cache_refresh = true }
        )
      )
      local restored = assert(review.get_review_run(first_id, ws2.id))
      helpers.assert_eq(
        { restored.status, restored.interrupted, restored.failure_reason },
        { "failed", true, "interrupted_after_restart" }
      )
      helpers.assert_eq(
        { #review.list_review_runs(ws2.id), #subagents.active_runs(ws2.id) },
        { 1, 0 }
      )

      local restarted = assert(review.restart_review_run(first_id, {
        ws_id = ws2.id,
        workspace = { mode = "current", ws_id = ws2.id },
        silent = true,
      }))
      helpers.assert_eq(restarted.review_run.parent_review_run_id, first_id)
      wait_for(function()
        local cur = review.get_review_run(restarted.review_run.review_run_id, ws2.id)
        return cur and cur.status == "completed"
      end, 5000)
      helpers.assert_eq(#review.list_review_runs(ws2.id), 2)
    end)
  end
)

suite.test("restarting running ReviewRun with partial findings preserves results", function()
  with_workspace("rev-restart-partial", function(ws, repo, ctx)
    local review = require("pide.review")
    local subagents = require("pide.subagents")
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "PartialRestartThread" }))
    local rev_run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = th.id,
      run_id = "run-missing-partial",
      axes = { standards = true, spec = false },
      frozen_scope = head_frozen_scope(repo),
      status = "running",
    }))
    local partial_finding = assert(review.add_finding(rev_run.review_run_id, {
      file = "app.lua",
      side = "modified",
      range = { start_line = 2, end_line = 2 },
      axis = "standards",
      severity = "should_fix",
      summary = "Partial finding landed before disconnect",
      evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
    }, ws.id))
    assert(review.update_review_run(rev_run.review_run_id, {
      unverified_observations = { { reason = "unverified_observation", detail = "kept" } },
    }, ws.id))

    ctx.restart()
    local ws2 = assert(
      require("pide.workspace").open_default(repo, { silent = true, skip_git_cache_refresh = true })
    )
    local restored = assert(review.get_review_run(rev_run.review_run_id, ws2.id))
    helpers.assert_eq(
      { restored.status, restored.interrupted, restored.failure_reason },
      { "failed", true, "executor_lost_after_restart" }
    )
    helpers.assert_eq(#restored.unverified_observations, 1)
    local findings = review.list_findings(rev_run.review_run_id, ws2.id)
    helpers.assert_eq({ #findings, findings[1].finding_id }, { 1, partial_finding.finding_id })
    helpers.assert_eq(
      { #review.list_review_runs(ws2.id), #subagents.active_runs(ws2.id) },
      { 1, 0 }
    )
  end)
end)

suite.test(
  "restarting after executor completion finalizes idempotently without duplicate comments",
  function()
    local review_output = make_findings_fence({
      {
        axis = "standards",
        severity = "must_fix",
        file = "app.lua",
        side = "modified",
        range = { start_line = 2, end_line = 2 },
        summary = "Idempotent landing check",
        evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
      },
    })

    with_workspace("rev-restart-complete", {
      rules = { { contains = "Review changes", reply = review_output } },
    }, function(ws, repo, ctx)
      local comments = require("pide.comments")
      local review = require("pide.review")
      local thread = require("pide.thread")

      local th = assert(thread.create({ ws_id = ws.id, title = "CompleteRestartThread" }))
      local started = assert(review.start_reviewer_run({
        ws_id = ws.id,
        thread_id = th.id,
        axes = { standards = true, spec = false },
        scope = head_refs_scope(repo),
        workspace = { mode = "current", ws_id = ws.id },
        silent = true,
      }))
      local rev_id = started.review_run.review_run_id
      wait_for(function()
        local cur = review.get_review_run(rev_id, ws.id)
        return cur and cur.status == "completed"
      end, 5000)

      local again = assert(review.land_findings(rev_id, review_output, { ws_id = ws.id }))
      helpers.assert_eq(again.already_finalized, true)
      helpers.assert_eq({ #review.list_findings(rev_id, ws.id), #comments.list(ws.id) }, { 1, 1 })

      local reviews_path = repo .. "/.pide/reviews.json"
      local disk = vim.json.decode(helpers.read_file(reviews_path))
      disk.review_runs[rev_id].status = "running"
      disk.review_runs[rev_id].finalized_revision = nil
      disk.review_runs[rev_id].verdict = nil
      disk.findings = vim.empty_dict()
      vim.fn.writefile({ vim.json.encode(disk) }, reviews_path)

      ctx.restart()
      local ws2 = assert(
        require("pide.workspace").open_default(
          repo,
          { silent = true, skip_git_cache_refresh = true }
        )
      )
      local restored = assert(review.get_review_run(rev_id, ws2.id))
      helpers.assert_eq(restored.status, "completed")
      assert(restored.finalized_revision ~= nil)
      helpers.assert_eq({ #review.list_findings(rev_id, ws2.id), #comments.list(ws2.id) }, { 1, 1 })

      ctx.restart()
      local ws3 = assert(
        require("pide.workspace").open_default(
          repo,
          { silent = true, skip_git_cache_refresh = true }
        )
      )
      helpers.assert_eq({ #review.list_findings(rev_id, ws3.id), #comments.list(ws3.id) }, { 1, 1 })
    end)
  end
)

suite.test("restoring workspace with live executor re-binds and settles on gate release", function()
  local review_output = make_findings_fence({
    {
      axis = "standards",
      severity = "must_fix",
      file = "app.lua",
      side = "modified",
      range = { start_line = 2, end_line = 2 },
      summary = "Live rebind finding",
      evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
    },
  })

  with_workspace("rev-live-rebind", {
    rules = { { contains = "Review changes", gate = "rebind-gate", reply = review_output } },
  }, function(ws, repo, ctx)
    local comments = require("pide.comments")
    local review = require("pide.review")
    local subagents = require("pide.subagents")
    local thread = require("pide.thread")

    local spawn_box = capture_next_spawn(ctx)
    local th = assert(thread.create({ ws_id = ws.id, title = "LiveRebindThread" }))
    local started = assert(review.start_reviewer_run({
      ws_id = ws.id,
      thread_id = th.id,
      axes = { standards = true, spec = false },
      scope = head_refs_scope(repo),
      workspace = { mode = "current", ws_id = ws.id },
      silent = true,
    }))
    local rev_id = started.review_run.review_run_id
    helpers.assert_eq(subagents.is_live_run(started.run.run_id), true)

    review.reset()
    assert(review.restore_workspace(ws))
    helpers.assert_eq(review.get_review_run(rev_id, ws.id).status, "running")

    assert(helpers.release_gate(spawn_box.client, "rebind-gate"))
    wait_for(function()
      local cur = review.get_review_run(rev_id, ws.id)
      return cur and cur.status == "completed"
    end, 5000)
    helpers.assert_eq({ #review.list_findings(rev_id, ws.id), #comments.list(ws.id) }, { 1, 1 })
  end)
end)

suite.test("read-only workspace restore adjusts running ReviewRun without writing disk", function()
  with_workspace("rev-restart-readonly", function(ws, repo, ctx)
    local review = require("pide.review")
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ws.id, title = "ReadOnlyRestartThread" }))
    local rev_run = assert(review.create_review_run({
      ws_id = ws.id,
      thread_id = th.id,
      run_id = "run-ro-lost",
      axes = { standards = true, spec = false },
      frozen_scope = head_frozen_scope(repo),
      status = "running",
    }))
    local reviews_path = repo .. "/.pide/reviews.json"
    local before_bytes = helpers.read_file(reviews_path)

    ctx.restart()
    vim.fn.writefile({
      vim.json.encode({
        pid = vim.fn.getpid(),
        host = vim.fn.hostname(),
        nonce = "ro-restart-lock",
      }),
    }, repo .. "/.pide/lock")
    local ws2 = assert(
      require("pide.workspace").open_default(repo, { silent = true, skip_git_cache_refresh = true })
    )
    helpers.assert_eq(require("pide.workspace").is_read_only(ws2), true)

    local restored = assert(review.get_review_run(rev_run.review_run_id, ws2.id))
    helpers.assert_eq(
      { restored.status, restored.interrupted, restored.recovered_state },
      { "failed", true, "readonly_adjusted" }
    )
    helpers.assert_eq(helpers.read_file(reviews_path), before_bytes)

    local rr, rr_err = review.restart_review_run(rev_run.review_run_id, { ws_id = ws2.id })
    helpers.assert_eq({ rr, rr_err }, { nil, "workspace is read-only" })
  end)
end)

suite.run()
