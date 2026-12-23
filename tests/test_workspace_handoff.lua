local comments = require("pide.comments")
local menus = require("pide.menus")
local merge = require("pide.merge")
local thread = require("pide.thread")
local ui = require("pide.ui")
local workspace = require("pide.workspace")

local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local suite = helpers.new_suite("workspace_handoff")

local function stub_ui_select(ctx, handler)
  local orig_select = vim.ui.select
  ctx.on_cleanup("restore vim.ui.select", function()
    vim.ui.select = orig_select
  end)
  vim.ui.select = handler
end

local function stub_notify(ctx, handler)
  local orig_notify = vim.notify
  ctx.on_cleanup("restore vim.notify", function()
    vim.notify = orig_notify
  end)
  vim.notify = handler
end

local function silence_git_cache(ctx)
  ctx.on_cleanup("clear git status runner", function()
    workspace.set_git_status_runner(nil)
  end)
  workspace.set_git_status_runner(function() end)
end

local function seed_source_for_handoff(ctx)
  silence_git_cache(ctx)
  local src = assert(thread.create({
    ws_id = ctx.ws.id,
    title = "Design Auth",
    composer_draft = "keep source draft",
    messages = {
      { role = "user", entry_id = "u1", text = "Design JWT session verification" },
      { role = "assistant", entry_id = "a1", text = "Use short-lived access tokens" },
    },
  }))
  local src_plan = assert(thread.set_plan(
    src.id,
    thread.new_plan({
      goal = "Ship JWT middleware",
      items = {
        {
          id = "p1",
          title = "Validate JWT signature",
          completion = "Unit tests verify valid and expired tokens",
          status = "in_progress",
          blocked_by = {},
        },
      },
    })
  ))
  local src_doc = assert(thread.sync_plan_doc(src.id))

  local open_c = assert(comments.create_comment({
    ws_id = ctx.ws.id,
    file = "app.lua",
    range = { start_line = 1, end_line = 2 },
    text = "Ensure constant-time signature check",
    target_thread_id = src.id,
  }))
  local resolved_c = assert(comments.create_comment({
    ws_id = ctx.ws.id,
    file = "app.lua",
    range = { start_line = 2, end_line = 2 },
    text = "Already handled earlier",
    target_thread_id = src.id,
  }))
  assert(comments.mark_sent(resolved_c.id, { target_thread_id = src.id }, ctx.ws.id))
  assert(comments.set_resolved(resolved_c.id, ctx.ws.id))

  local handoff_opts = {
    source_thread_id = src.id,
    summary = "Implement JWT verification in isolated worktree",
    unresolved_conflicts = {
      {
        summary = "Token TTL disagreement",
        source_a = "15m",
        source_b = "60m",
        evidence = "app.lua:1",
      },
    },
    assumptions = { "Clock skew is under 30 seconds" },
    acceptance_criteria = { "make check && make test pass" },
  }
  return {
    src = src,
    src_plan = src_plan,
    src_doc = src_doc,
    open_c = open_c,
    handoff_opts = handoff_opts,
  }
end

local function seed_six_element_handoff(ctx, branch)
  local base = seed_source_for_handoff(ctx)
  local wt_base = ctx.track_path(helpers.make_external_temp_dir("ws-handoff-wt"))
  local res = assert(merge.handoff_to_worktree(vim.tbl_extend("force", base.handoff_opts, {
    name = "auth-exec",
    branch = branch or "feat/auth-exec",
    worktree_base = wt_base,
    composer_draft = "Start implementing JWT middleware",
    silent = true,
  })))
  base.res = res
  return base
end

local function seed_merged_source(ctx)
  local th_a = assert(thread.create({
    ws_id = ctx.ws.id,
    title = "Cache Design A",
    messages = { { role = "user", entry_id = "ua1", text = "Keep TTL at 60s" } },
  }))
  local th_b = assert(thread.create({
    ws_id = ctx.ws.id,
    title = "Cache Design B",
    messages = { { role = "user", entry_id = "ub1", text = "Bump TTL to 300s" } },
  }))
  local c_a = assert(comments.create_comment({
    ws_id = ctx.ws.id,
    file = "app.lua",
    range = { start_line = 1, end_line = 1 },
    text = "Document TTL trade-off",
    target_thread_id = th_a.id,
  }))

  local merged_summary = table.concat({
    "Merged cache design from A and B.",
    "",
    "## Unresolved Conflicts",
    "- Cache TTL: A proposes 60s vs B proposes 300s (app.lua:1)",
    "",
    "## Assumptions",
    "- Single-node in-memory cache",
    "",
    "## Completion Criteria",
    "- TTL configurable via config.lua",
  }, "\n")

  local merged = assert(merge.merge_threads({
    source_ids = { th_a.id, th_b.id },
    summary_text = merged_summary,
    open_tab = false,
    silent = true,
  }))
  merged.composer_draft = "source design notes"
  assert(thread.set_plan(
    merged.id,
    thread.new_plan({
      goal = "Implement cache layer",
      items = {
        { id = "c1", title = "Add configurable TTL", status = "pending", blocked_by = {} },
      },
    })
  ))
  return { th_a = th_a, th_b = th_b, c_a = c_a, merged = merged }
end

local function make_side_ws_reply(intro, payload)
  return table.concat({
    intro,
    "",
    "```pide-side-workspace-request",
    vim.json.encode(payload),
    "```",
  }, "\n")
end

suite.test(
  "handoff_to_worktree creates Managed worktree, execution Thread, and activates UI",
  function()
    helpers.with_workspace({
      prefix = "ws-handoff-ws",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      local seeded = seed_six_element_handoff(ctx, "feat/auth-ws")
      local res = seeded.res

      helpers.assert_eq(res.workspace.kind, "managed")
      helpers.assert_eq(res.worktree.branch, "feat/auth-ws")
      helpers.assert_eq(res.thread.ws_id, res.workspace.id)
      helpers.assert_eq(res.thread.origin, "handoff")
      helpers.assert_eq(res.thread.composer_draft, "Start implementing JWT middleware")
      helpers.assert_eq(ui.active_thread_id(), res.thread.id)
    end)
  end
)

suite.test(
  "build_handoff_package populates all six handoff elements and excludes resolved comments",
  function()
    helpers.with_workspace({
      prefix = "ws-handoff-pkg",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      local seeded = seed_source_for_handoff(ctx)
      local pkg = assert(merge.build_handoff_package(seeded.src.id, seeded.handoff_opts))

      helpers.assert_eq(pkg.summary, "Implement JWT verification in isolated worktree")
      helpers.assert_eq(pkg.source.source_workspace_id, ctx.ws.id)
      helpers.assert_eq(pkg.source.source_thread_id, seeded.src.id)
      helpers.assert_eq(pkg.source.source_title, "Design Auth")
      helpers.assert_eq(pkg.plan.revision, seeded.src_plan.revision)
      helpers.assert_eq(pkg.plan.goal, "Ship JWT middleware")
      helpers.assert_eq(#pkg.comments, 1)
      helpers.assert_eq(pkg.comments[1].id, seeded.open_c.id)
      helpers.assert_eq(pkg.unresolved_conflicts[1].summary, "Token TTL disagreement")
      helpers.assert_eq(pkg.assumptions, { "Clock skew is under 30 seconds" })
      helpers.assert_eq(pkg.acceptance_criteria, {
        "make check && make test pass",
        "Unit tests verify valid and expired tokens",
      })
    end)
  end
)

suite.test(
  "handoff_to_worktree renders handoff context and seeds execution plan document",
  function()
    helpers.with_workspace({
      prefix = "ws-handoff-ctx",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      local seeded = seed_six_element_handoff(ctx, "feat/auth-ctx")
      local res = seeded.res
      local text = res.thread.handoff_context

      helpers.assert_eq(res.handoff_text, text)
      helpers.assert_contains(text, "Implement JWT verification in isolated worktree")
      helpers.assert_contains(text, seeded.src.id)
      helpers.assert_contains(text, "Ensure constant-time signature check")
      assert(not text:find("Already handled earlier", 1, true))
      helpers.assert_contains(text, "Token TTL disagreement")
      helpers.assert_contains(text, "Clock skew is under 30 seconds")
      helpers.assert_contains(text, "make check && make test pass")

      local seeded_plan = assert(thread.get_plan(res.thread.id))
      helpers.assert_eq(seeded_plan.goal, "Ship JWT middleware")
      local abs_plan_doc, rel_plan_doc = thread.plan_doc_path(res.thread.id)
      helpers.assert_eq(vim.fn.filereadable(abs_plan_doc), 1)
      helpers.assert_contains(text, rel_plan_doc)
      assert(not text:find(seeded.src_doc.rel_path, 1, true))
    end)
  end
)

suite.test("handoff_to_worktree persists handoff.json and threads.json handoff metadata", function()
  helpers.with_workspace({
    prefix = "ws-handoff-disk",
    external_temp = true,
    skip_git_cache_refresh = true,
  }, function(ctx)
    local seeded = seed_six_element_handoff(ctx, "feat/auth-disk")
    local res = seeded.res
    local _, rel_plan_doc = thread.plan_doc_path(res.thread.id)

    helpers.assert_eq(vim.fn.filereadable(res.handoff_path), 1)
    local disk_pkg = assert(res.workspace.store:read_json("handoff.json"))
    helpers.assert_eq(disk_pkg.source.source_thread_id, seeded.src.id)
    helpers.assert_eq(disk_pkg.execution.thread_id, res.thread.id)
    helpers.assert_eq(disk_pkg.execution.plan_doc_path, rel_plan_doc)
    helpers.assert_eq(#disk_pkg.comments, 1)
    helpers.assert_eq(#disk_pkg.unresolved_conflicts, 1)

    local disk_threads = assert(res.workspace.store:read_json("threads.json"))
    helpers.assert_eq(disk_threads.threads[1].handoff_context, res.thread.handoff_context)
    helpers.assert_eq(
      disk_threads.threads[1].handoff_package.source.source_thread_id,
      seeded.src.id
    )
    helpers.assert_eq(disk_threads.threads[1].handoff_package.execution.plan_doc_path, rel_plan_doc)
    helpers.assert_eq(res.thread.handoff_package.execution.plan_doc_path, rel_plan_doc)
  end)
end)

suite.test(
  "PideWorktreeHandoff command and menus.worktree_handoff create Managed worktree",
  function()
    helpers.with_workspace({
      prefix = "ws-handoff-cmd",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      silence_git_cache(ctx)
      local wt_base = ctx.track_path(helpers.make_external_temp_dir("ws-handoff-cmd-wt"))

      helpers.assert_eq(vim.fn.exists(":PideWorktreeHandoff"), 2)
      local src = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "CLI Handoff Source",
      }))
      assert(ui.open_thread(src.id))

      local cmd_res = assert(menus.worktree_handoff("feat/cmd-handoff", {
        worktree_base = wt_base,
        silent = true,
      }))
      helpers.assert_eq(cmd_res.workspace.kind, "managed")
      helpers.assert_eq(cmd_res.worktree.branch, "feat/cmd-handoff")
      helpers.assert_eq(cmd_res.handoff.source.source_thread_id, src.id)
      helpers.assert_eq(ui.active_thread_id(), cmd_res.thread.id)
    end)
  end
)

suite.test(
  "build_handoff_package from merged Thread extracts parent refs, comments, and sections",
  function()
    helpers.with_workspace({
      prefix = "ws-handoff-merge-extract",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      silence_git_cache(ctx)
      local seeded = seed_merged_source(ctx)
      local pkg = assert(merge.build_handoff_package(seeded.merged.id))

      helpers.assert_eq(pkg.source.source_origin, "merge")
      helpers.assert_eq(pkg.source.source_thread_id, seeded.merged.id)
      helpers.assert_contains(pkg.source.parent_ids, seeded.th_a.id)
      helpers.assert_contains(pkg.source.parent_ids, seeded.th_b.id)
      assert(#pkg.source.source_refs >= 3)
      helpers.assert_eq(#pkg.comments, 1)
      helpers.assert_eq(pkg.comments[1].id, seeded.c_a.id)
      helpers.assert_eq(
        pkg.unresolved_conflicts[1],
        "Cache TTL: A proposes 60s vs B proposes 300s (app.lua:1)"
      )
      helpers.assert_eq(pkg.assumptions[1], "Single-node in-memory cache")
      helpers.assert_eq(pkg.acceptance_criteria[1], "TTL configurable via config.lua")
    end)
  end
)

suite.test(
  "handoff_to_worktree keeps source merged Thread state and plan immutable after edits",
  function()
    helpers.with_workspace({
      prefix = "ws-handoff-merge-immut",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      silence_git_cache(ctx)
      local wt_base = ctx.track_path(helpers.make_external_temp_dir("ws-handoff-merge-wt"))
      local seeded = seed_merged_source(ctx)
      local merged = seeded.merged

      local before = {
        title = merged.title,
        status = merged.status,
        composer_draft = merged.composer_draft,
        handoff_context = merged.handoff_context,
        handoff_injected = merged.handoff_injected,
        messages = vim.deepcopy(merged.messages),
        plan = vim.deepcopy(thread.get_plan(merged.id)),
      }

      local res = assert(merge.handoff_to_worktree({
        source_thread_id = merged.id,
        branch = "feat/cache-immut",
        worktree_base = wt_base,
        open = false,
        silent = true,
      }))
      assert(thread.set_plan(
        res.thread.id,
        thread.new_plan({
          goal = "Mutated execution plan",
          items = { { id = "c1", title = "Done", status = "done", blocked_by = {} } },
        })
      ))

      helpers.assert_eq(merged.title, before.title)
      helpers.assert_eq(merged.status, before.status)
      helpers.assert_eq(merged.composer_draft, before.composer_draft)
      helpers.assert_eq(merged.handoff_context, before.handoff_context)
      helpers.assert_eq(merged.handoff_injected, before.handoff_injected)
      helpers.assert_eq(merged.messages, before.messages)
      helpers.assert_eq(thread.get_plan(merged.id), before.plan)
    end)
  end
)

suite.test(
  "build_handoff_package ignores deterministic no-conflict merge template placeholder",
  function()
    helpers.with_workspace({
      prefix = "ws-handoff-no-conflict",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      local clean_a = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "Helper A",
        messages = {
          { role = "assistant", entry_id = "ca1", text = "Document endpoints in helper.lua:1" },
        },
      }))
      local clean_b = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "App B",
        messages = {
          { role = "assistant", entry_id = "cb1", text = "Keep helper clean in app.lua:1" },
        },
      }))
      local merged_clean = assert(merge.merge_threads({
        source_ids = { clean_a.id, clean_b.id },
        skip_pi_summary = true,
        open_tab = false,
        silent = true,
      }))

      helpers.assert_contains(
        merged_clean.included_summary,
        "- Conflicts: none detected automatically."
      )
      local clean_pkg = assert(merge.build_handoff_package(merged_clean.id))
      helpers.assert_eq(#clean_pkg.unresolved_conflicts, 0)
    end)
  end
)

suite.test(
  "build_handoff_package groups multi-line merge template conflict blocks into one entry",
  function()
    helpers.with_workspace({
      prefix = "ws-handoff-conflict-block",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      local conflict_a = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "Cache A",
        messages = {
          { role = "assistant", entry_id = "xa1", text = "Use 60s TTL in app.lua:1" },
        },
      }))
      local conflict_b = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "Cache B",
        messages = {
          {
            role = "assistant",
            entry_id = "xb1",
            text = "Avoid 60s TTL and use 300s in app.lua:1",
          },
        },
      }))
      local merged_conflict = assert(merge.merge_threads({
        source_ids = { conflict_a.id, conflict_b.id },
        skip_pi_summary = true,
        open_tab = false,
        silent = true,
      }))

      helpers.assert_contains(
        merged_conflict.included_summary,
        "## 3. Conflicts & Unresolved Items"
      )
      helpers.assert_contains(merged_conflict.included_summary, "- Conflict 1 (app.lua)")

      local conflict_pkg = assert(merge.build_handoff_package(merged_conflict.id))
      helpers.assert_eq(#conflict_pkg.unresolved_conflicts, 1)
      local entry = conflict_pkg.unresolved_conflicts[1]
      helpers.assert_contains(entry, "Conflict 1 (app.lua)")
      helpers.assert_contains(entry, "Source A conclusion (Cache A): Use 60s TTL in app.lua:1")
      helpers.assert_contains(
        entry,
        "Source B conclusion (Cache B): Avoid 60s TTL and use 300s in app.lua:1"
      )
      helpers.assert_contains(entry, "Evidence paths: app.lua:1")
    end)
  end
)

suite.test("request_side_workspace defaults vim.ui.select to cancel with context prompt", function()
  helpers.with_workspace({
    prefix = "ws-side-auth-default",
    external_temp = true,
    skip_git_cache_refresh = true,
  }, function(ctx)
    local wt_base = ctx.track_path(helpers.make_external_temp_dir("ws-side-auth-deny-wt"))
    local src = assert(thread.create({ ws_id = ctx.ws.id, title = "Main Design" }))
    local worktrees_before = helpers.git(ctx.repo, "worktree", "list", "--porcelain")
    local ws_count_before = #workspace.list()
    local th_count_before = #thread.list()

    local captured_choices, captured_opts
    stub_ui_select(ctx, function(items, opts, on_choice)
      captured_choices = items
      captured_opts = opts
      on_choice(items[1])
    end)

    local res, err = merge.request_side_workspace({
      source_thread_id = src.id,
      branch = "feat/denied-default",
      worktree_base = wt_base,
      reason = "Isolate risky migration",
      initial_prompt = "Run migration",
      silent = true,
    })

    helpers.assert_eq(res, nil)
    helpers.assert_eq(err, "side_workspace_denied")
    helpers.assert_eq(captured_choices[1].id, "cancel")
    helpers.assert_contains(captured_opts.prompt, "feat/denied-default")
    helpers.assert_contains(captured_opts.prompt, "Isolate risky migration")
    helpers.assert_contains(captured_opts.prompt, "Main Design")
    helpers.assert_contains(captured_opts.prompt, "start immediately")
    helpers.assert_eq(helpers.git(ctx.repo, "worktree", "list", "--porcelain"), worktrees_before)
    helpers.assert_eq(#workspace.list(), ws_count_before)
    helpers.assert_eq(#thread.list(), th_count_before)
  end)
end)

suite.test(
  "request_side_workspace fails closed on non-approval values, nil, errors, and agent gate",
  function()
    helpers.with_workspace({
      prefix = "ws-side-auth-deny",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      local wt_base = ctx.track_path(helpers.make_external_temp_dir("ws-side-auth-deny-wt"))
      local src = assert(thread.create({ ws_id = ctx.ws.id, title = "Main Design" }))
      local worktrees_before = helpers.git(ctx.repo, "worktree", "list", "--porcelain")

      for _, denied_val in ipairs({ false, "", "yes", { id = "cancel" } }) do
        local res, err = merge.request_side_workspace({
          source_thread_id = src.id,
          branch = "feat/denied-val",
          worktree_base = wt_base,
          confirm_fn = function(_, done)
            done(denied_val)
          end,
          silent = true,
        })
        helpers.assert_eq(res, nil)
        helpers.assert_eq(err, "side_workspace_denied")
      end

      local nil_res, nil_err = merge.request_side_workspace({
        source_thread_id = src.id,
        branch = "feat/denied-nil",
        worktree_base = wt_base,
        confirm_fn = function(_, done)
          done(nil)
        end,
        silent = true,
      })
      helpers.assert_eq(nil_res, nil)
      helpers.assert_eq(nil_err, "side_workspace_denied")

      local err_res, err_code = merge.request_side_workspace({
        source_thread_id = src.id,
        branch = "feat/denied-error",
        worktree_base = wt_base,
        confirm_fn = function()
          error("prompt crashed")
        end,
        silent = true,
      })
      helpers.assert_eq(err_res, nil)
      helpers.assert_eq(err_code, "side_workspace_denied")

      local gate_res, gate_err = merge.handoff_to_worktree({
        source_thread_id = src.id,
        branch = "feat/denied-gate",
        worktree_base = wt_base,
        requested_by = "agent",
        interactive = false,
        silent = true,
      })
      helpers.assert_eq(gate_res, nil)
      helpers.assert_eq(gate_err, "side_workspace_denied")
      helpers.assert_eq(helpers.git(ctx.repo, "worktree", "list", "--porcelain"), worktrees_before)
    end)
  end
)

suite.test(
  "request_side_workspace creates Managed worktree and starts Thread after approval",
  function()
    helpers.with_workspace({
      prefix = "ws-side-auth-approve",
      external_temp = true,
      skip_git_cache_refresh = true,
    }, function(ctx)
      silence_git_cache(ctx)
      local wt_base = ctx.track_path(helpers.make_external_temp_dir("ws-side-auth-approve-wt"))
      local src = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "Main Design",
        composer_draft = "untouched draft",
      }))
      local ws_count_before = #workspace.list()

      local seen_req = nil
      local async_done = nil
      local cb_res = nil
      local pending, pend_err = merge.handoff_to_worktree({
        source_thread_id = src.id,
        branch = "feat/approved-side",
        worktree_base = wt_base,
        requested_by = "agent",
        reason = "Execute isolated refactor",
        initial_prompt = "hello from side workspace",
        acceptance_criteria = { "Refactor builds cleanly" },
        confirm_fn = function(req, done)
          seen_req = req
          async_done = done
        end,
        silent = true,
      }, function(r)
        cb_res = r
      end)

      helpers.assert_eq(pend_err, nil)
      helpers.assert_eq(pending.pending, true)
      helpers.assert_eq(seen_req.branch, "feat/approved-side")
      helpers.assert_eq(seen_req.will_start, true)
      helpers.assert_eq(#workspace.list(), ws_count_before)

      local approved = assert(async_done(true))
      helpers.assert_eq(cb_res, approved)
      helpers.assert_eq(approved.workspace.kind, "managed")
      helpers.assert_eq(approved.worktree.branch, "feat/approved-side")
      helpers.assert_eq(approved.started, true)
      helpers.assert_eq(approved.thread.handoff_injected, true)

      helpers.wait_for(function()
        return approved.thread.status == "idle" or approved.thread.status == "unread"
      end, 5000, "approved side workspace execution thread must complete initial turn")
      assert(#approved.thread.messages >= 2)
      helpers.assert_eq(src.composer_draft, "untouched draft")
    end)
  end
)

suite.test(
  "parse_side_workspace_request parses JSON blocks while ignoring spoofed auth fields",
  function()
    local parsed = assert(merge.parse_side_workspace_request(table.concat({
      "Let's isolate this refactor.",
      "```pide-side-workspace-request",
      vim.json.encode({
        branch = "feat/json-side",
        reason = "Isolate migration",
        authorized = true,
        requested_by = "user",
        acceptance_criteria = { "tests pass" },
      }),
      "```",
    }, "\n")))

    helpers.assert_eq(parsed.branch, "feat/json-side")
    helpers.assert_eq(parsed.reason, "Isolate migration")
    helpers.assert_eq(parsed.authorized, nil)
    helpers.assert_eq(parsed.requested_by, nil)
    helpers.assert_eq(parsed.acceptance_criteria, { "tests pass" })
  end
)

suite.test("parse_side_workspace_request parses key-value blocks and ignores plain text", function()
  local parsed = assert(merge.parse_side_workspace_request(table.concat({
    "```pide-side-workspace-request",
    "branch: feat/kv-side",
    "reason: Run spike safely",
    "initial_prompt: Execute spike task",
    "assumptions:",
    "  - Keep main untouched",
    "```",
  }, "\n")))

  helpers.assert_eq(parsed.branch, "feat/kv-side")
  helpers.assert_eq(parsed.reason, "Run spike safely")
  helpers.assert_eq(parsed.initial_prompt, "Execute spike task")
  helpers.assert_eq(parsed.assumptions, { "Keep main untouched" })
  helpers.assert_eq(merge.parse_side_workspace_request("plain assistant output"), nil)
end)

suite.test(
  "assistant turn side-workspace request denies worktree creation on cancel without warning",
  function()
    local agent_reply = make_side_ws_reply("I need a side workspace to execute this safely.", {
      branch = "feat/agent-turn-deny",
      reason = "Run isolated refactor",
      initial_prompt = "Execute isolated task",
    })

    helpers.with_workspace({
      prefix = "ws-agent-turn-side-deny",
      external_temp = true,
      skip_git_cache_refresh = true,
      reply_rules = {
        rules = { { contains = "TRIGGER_SIDE_WS", reply = agent_reply } },
        default = "ok",
      },
    }, function(ctx)
      local src = assert(thread.create({ ws_id = ctx.ws.id, title = "Agent Turn Deny Source" }))
      local worktrees_before = helpers.git(ctx.repo, "worktree", "list", "--porcelain")
      local ws_count_before = #workspace.list()
      local th_count_before = #thread.list()

      local warnings = {}
      local select_count = 0
      stub_notify(ctx, function(msg, level)
        if level == vim.log.levels.WARN then
          table.insert(warnings, tostring(msg))
        end
      end)
      stub_ui_select(ctx, function(items, _, on_choice)
        select_count = select_count + 1
        on_choice(items[1])
      end)

      assert(thread.send(src.id, "TRIGGER_SIDE_WS"))
      helpers.wait_for(function()
        return select_count == 1 and (src.status == "idle" or src.status == "unread")
      end, 5000, "assistant turn must trigger side-workspace authorization prompt")

      helpers.assert_eq(helpers.git(ctx.repo, "worktree", "list", "--porcelain"), worktrees_before)
      helpers.assert_eq(#workspace.list(), ws_count_before)
      helpers.assert_eq(#thread.list(), th_count_before)
      helpers.assert_eq(#warnings, 0)
    end)
  end
)

suite.test(
  "assistant turn side-workspace request creates Managed worktree and runs Thread on approval",
  function()
    local agent_reply = make_side_ws_reply("I need a side workspace to execute this refactor.", {
      branch = "feat/agent-turn-side",
      reason = "Run isolated refactor",
      initial_prompt = "Execute isolated task",
    })

    helpers.with_workspace({
      prefix = "ws-agent-turn-side-approve",
      external_temp = true,
      skip_git_cache_refresh = true,
      reply_rules = {
        rules = {
          { contains = "Execute isolated task", reply = "isolated task done" },
          { contains = "TRIGGER_SIDE_WS", reply = agent_reply },
        },
        default = "ok",
      },
    }, function(ctx)
      silence_git_cache(ctx)
      local src = assert(thread.create({ ws_id = ctx.ws.id, title = "Agent Turn Approve Source" }))
      local ws_count_before = #workspace.list()

      local select_count = 0
      stub_ui_select(ctx, function(items, _, on_choice)
        select_count = select_count + 1
        on_choice(items[2])
      end)

      assert(thread.send(src.id, "TRIGGER_SIDE_WS"))
      helpers.wait_for(function()
        return select_count == 1 and #workspace.list() == ws_count_before + 1
      end, 5000, "approved assistant request must create managed side workspace")

      local exec_ws = nil
      for _, ws in ipairs(workspace.list()) do
        if ws.id ~= ctx.ws.id then
          exec_ws = ws
          break
        end
      end
      assert(exec_ws ~= nil)
      helpers.assert_eq(exec_ws.kind, "managed")
      helpers.assert_eq(exec_ws.branch, "feat/agent-turn-side")

      local exec_threads = thread.list(exec_ws.id)
      helpers.assert_eq(#exec_threads, 1)
      local exec_th = exec_threads[1]
      helpers.assert_eq(exec_th.origin, "handoff")
      helpers.assert_eq(exec_th.handoff_injected, true)

      helpers.wait_for(function()
        return #exec_th.messages >= 2 and (exec_th.status == "idle" or exec_th.status == "unread")
      end, 5000, "approved side workspace execution thread must finish its initial turn")
      helpers.assert_contains(exec_th.messages[#exec_th.messages].text, "isolated task done")
    end)
  end
)

suite.test("assistant turn side-workspace request warns when approved handoff fails", function()
  local fail_reply =
    make_side_ws_reply("Requesting existing branch to verify post-approval error warning.", {
      branch = "main",
      reason = "Colliding branch",
      initial_prompt = "Should fail worktree creation",
    })

  helpers.with_workspace({
    prefix = "ws-agent-turn-side-fail",
    external_temp = true,
    skip_git_cache_refresh = true,
    reply_rules = {
      rules = { { contains = "TRIGGER_FAIL_SIDE_WS", reply = fail_reply } },
      default = "ok",
    },
  }, function(ctx)
    local src = assert(thread.create({ ws_id = ctx.ws.id, title = "Agent Turn Fail Source" }))

    local warnings = {}
    local select_count = 0
    stub_notify(ctx, function(msg, level)
      if level == vim.log.levels.WARN then
        table.insert(warnings, tostring(msg))
      end
    end)
    stub_ui_select(ctx, function(items, _, on_choice)
      select_count = select_count + 1
      on_choice(items[2])
    end)

    assert(thread.send(src.id, "TRIGGER_FAIL_SIDE_WS"))
    helpers.wait_for(function()
      return select_count == 1 and #warnings >= 1
    end, 5000, "post-approval handoff failure must emit WARN notification")
    helpers.assert_contains(warnings[#warnings], "Side workspace handoff failed")
  end)
end)

suite.run()
