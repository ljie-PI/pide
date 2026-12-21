local pide = require("pide")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local uv = vim.uv
local MOCK_PI = helpers.MOCK_PI
local git = helpers.git
local make_git_repo = helpers.make_git_repo
local read_file = helpers.read_file

local function list_dir_sorted(dir)
  if vim.fn.isdirectory(dir) ~= 1 then
    return {}
  end
  local out = {}
  local handle = uv.fs_scandir(dir)
  if not handle then
    return out
  end
  while true do
    local name = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    table.insert(out, name)
  end
  table.sort(out)
  return out
end

local function with_env(prefix, fn)
  helpers.with_workspace({
    prefix = "merge-" .. (prefix or "case"),
    create_repo = false,
    open_default = false,
  }, function(ctx)
    fn(ctx.run_dir)
  end)
end

local function with_workspace(prefix, fn)
  helpers.with_workspace({
    prefix = "merge-" .. (prefix or "case"),
  }, function(ctx)
    fn(ctx.ws, ctx.repo, ctx.run_dir)
  end)
end

local function wait_idle(th, min_msgs)
  helpers.wait_for(
    function()
      return th.status == "idle" and #th.messages >= min_msgs
    end,
    4000,
    string.format(
      "timed out waiting for thread %s idle with >=%d msgs (status=%s, msgs=%d)",
      th.id,
      min_msgs,
      tostring(th.status),
      #th.messages
    )
  )
end

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test(
  "validate_sources and merge_threads hard-block <2 sources, cross-Project, and read_only targets",
  function()
    with_env("validate", function(run_dir)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local repo_a = make_git_repo(run_dir, "repo-a")
      local repo_b = make_git_repo(run_dir, "repo-b")
      local ws_a = assert(workspace.open_default(repo_a, { silent = true }))
      local ws_b = assert(workspace.open_default(repo_b, { silent = true }))
      assert(ws_a.project_id ~= ws_b.project_id)

      local ta1 = assert(thread.create({ ws_id = ws_a.id, title = "A1" }))
      local ta2 = assert(thread.create({ ws_id = ws_a.id, title = "A2" }))
      local tb1 = assert(thread.create({ ws_id = ws_b.id, title = "B1" }))

      -- 0 sources, 1 source, and duplicate of 1 source are hard-blocked.
      local v0, err0 = merge.validate_sources({})
      assert(v0 == nil and err0 == merge.MIN_SOURCES_ERR)
      local v1, err1 = merge.validate_sources({ ta1.id })
      assert(v1 == nil and err1 == merge.MIN_SOURCES_ERR)
      local vdup, err_dup = merge.validate_sources({ ta1.id, ta1.id })
      assert(vdup == nil and err_dup == merge.MIN_SOURCES_ERR)

      -- Unknown thread ID is rejected.
      local vunk, err_unk = merge.validate_sources({ ta1.id, "missing-thread" })
      assert(vunk == nil and tostring(err_unk):find("unknown thread", 1, true))

      -- Cross-project sources are hard-blocked.
      local vx, errx = merge.validate_sources({ ta1.id, tb1.id })
      assert(vx == nil and errx == merge.CROSS_PROJECT_ERR)
      local mx, merrx = merge.merge_threads({ source_ids = { ta1.id, tb1.id }, open_tab = false })
      assert(mx == nil and merrx == merge.CROSS_PROJECT_ERR)

      -- Cross-project target workspace is hard-blocked.
      local vxt, errxt = merge.validate_sources({ ta1.id, ta2.id }, { target_ws_id = ws_b.id })
      assert(vxt == nil and errxt == merge.CROSS_PROJECT_ERR)
      local mxt, merrxt = merge.merge_threads({
        source_ids = { ta1.id, ta2.id },
        target_ws_id = ws_b.id,
        open_tab = false,
      })
      assert(mxt == nil and merrxt == merge.CROSS_PROJECT_ERR)

      -- Read-only target workspace is hard-blocked before any mutation.
      ws_a.store.read_only = true
      local mro, merr_ro = merge.merge_threads({
        source_ids = { ta1.id, ta2.id },
        open_tab = false,
      })
      ws_a.store.read_only = false
      assert(mro == nil and merr_ro == merge.READ_ONLY_ERR)

      -- Verify zero threads were created by any rejected call.
      assert(#thread.list(ws_a.id) == 2)
      assert(#thread.list(ws_b.id) == 1)
    end)
  end
)

test("validate_target facade accepts ids, Thread tables, and validation tables", function()
  with_workspace("validate-target", function(ws, repo)
    local merge = require("pide.merge")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local ws_man = assert(workspace.create_managed({
      source_root = repo,
      name = "vt-man",
      base_ref = "HEAD",
      silent = true,
    }))
    local s1 = assert(thread.create({ ws_id = ws.id, title = "VT1" }))
    local s2 = assert(thread.create({ ws_id = ws.id, title = "VT2" }))
    local sm = assert(thread.create({ ws_id = ws_man.id, title = "VTM" }))

    -- Source ids, Thread tables, and validation tables normalize identically.
    assert(merge.validate_target({ s1.id, s2.id }) == true)
    assert(merge.validate_target({ s1, s2 }) == true)
    local validation = assert(merge.validate_sources({ s1.id, s2.id }))
    assert(merge.validate_target(validation) == true)

    -- Invalid source sets keep their hard-block errors.
    local ok_min, err_min = merge.validate_target({ s1.id })
    assert(ok_min == false and err_min == merge.MIN_SOURCES_ERR)
    local ok_bad, err_bad = merge.validate_target("not-a-table")
    assert(ok_bad == false and err_bad == merge.MIN_SOURCES_ERR)

    -- Cross-workspace Merge still requires an explicit target Workspace.
    local ok_cross, err_cross = merge.validate_target({ s1.id, sm.id })
    assert(ok_cross == false and err_cross == merge.TARGET_REQUIRED_ERR)
    local ok_target = merge.validate_target({ s1.id, sm.id }, { target_ws_id = ws_man.id })
    assert(ok_target == true)
  end)
end)

test(
  "same-Workspace Merge auto-reuses workspace, synthesizes via Pi, and opens idle Thread tab",
  function()
    with_workspace("same-ws", function(ws)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local s1 = assert(thread.create({
        ws_id = ws.id,
        title = "ExploreAuth",
        provider = "mock-provider",
        model = "mock-sonnet",
        thinking = "low",
      }))
      assert(thread.send(s1.id, "BASH:make test"))
      wait_idle(s1, 3)

      local s2 = assert(thread.create({
        ws_id = ws.id,
        title = "ExploreCache",
        provider = "mock-provider",
        model = "mock-sonnet",
        thinking = "low",
      }))
      assert(thread.send(s2.id, "TOOL:inspect"))
      wait_idle(s2, 4)

      local sessions_before = list_dir_sorted(ws.root .. "/.pide/sessions")

      -- Omit target_ws_id and create_managed: same-workspace Merge must auto-reuse ws.
      local merged, err, info = merge.merge_threads({
        source_ids = { s1.id, s2.id },
        provider = "anthropic",
        model = "claude-opus-4-5",
        thinking = "xhigh",
      })
      assert(merged ~= nil, "merge failed: " .. tostring(err))
      assert(info ~= nil and info.summary ~= nil)
      assert(info.summary.source == "pi" and info.summary.fallback == false)
      assert(info.summary.text:find("anthropic/claude-opus-4-5", 1, true))
      assert(info.summary.text:find("thinking=xhigh", 1, true))
      assert(info.summary.text:find("Synthesized by Pi", 1, true))

      -- Ephemeral synthesis (--no-session) must NOT pollute .pide/sessions/.
      local sessions_after = list_dir_sorted(ws.root .. "/.pide/sessions")
      assert(vim.deep_equal(sessions_before, sessions_after))

      -- Verify Thread state: idle, lazy session, no auto-run, full handoff metadata.
      assert(merged.ws_id == ws.id and merged.target_workspace_id == ws.id)
      assert(merged.origin == "merge" and merged.strategy == "handoff")
      assert(merged.parent_id == nil and merged.fork_entry_id == nil)
      assert(#merged.entry_lineage == 0)
      assert(vim.deep_equal(merged.parent_ids, { s1.id, s2.id }))
      assert(merged.provider == "anthropic" and merged.model == "claude-opus-4-5")
      assert(merged.thinking == "xhigh")
      assert(merged.status == "idle")
      assert(merged.backend_session_id == nil and merged.session_file == nil)
      assert(#merged.messages == 0)
      assert(merged.handoff_injected == false)
      assert(merged.handoff_context == info.summary.text)
      assert(#merged.source_refs == 2)

      -- Opened as active Thread tab showing `## Handoff Context`.
      assert(ui.active_thread_id() == merged.id)
      local bufs = assert(ui.buffers.get_buffers(merged.id))
      local tlines = table.concat(vim.api.nvim_buf_get_lines(bufs.tbuf, 0, -1, false), "\n")
      assert(tlines:find("## Handoff Context", 1, true))
      assert(tlines:find("Synthesized by Pi", 1, true))
    end)
  end
)

test(
  "cross-Workspace Merge requires target, supports existing Workspace and new Managed Workspace",
  function()
    with_workspace("cross-ws", function(ws_def, repo)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local ui = require("pide.ui")
      local workspace = require("pide.workspace")

      local ws_man = assert(workspace.create_managed({
        source_root = repo,
        name = "branch-b",
        base_ref = "HEAD",
        silent = true,
      }))
      assert(ws_def.project_id == ws_man.project_id)

      local s1 = assert(thread.create({
        ws_id = ws_def.id,
        title = "DefaultIdea",
        messages = {
          { role = "user", text = "Design API contract" },
          { role = "assistant", text = "Propose streaming RPC contract" },
        },
      }))
      local s2 = assert(thread.create({
        ws_id = ws_man.id,
        title = "ManagedIdea",
        messages = {
          { role = "user", text = "Design storage layout" },
          { role = "assistant", text = "Propose atomic tmp+rename store" },
        },
      }))

      -- Missing target on cross-workspace Merge must hard-block.
      local bad, bad_err = merge.merge_threads({
        source_ids = { s1.id, s2.id },
        skip_pi_summary = true,
      })
      assert(bad == nil and bad_err == merge.TARGET_REQUIRED_ERR)

      -- Option 1: existing target Workspace within the same Project.
      local m_existing, err1 = merge.merge_threads({
        source_ids = { s1.id, s2.id },
        target_ws_id = ws_man.id,
        skip_pi_summary = true,
      })
      assert(m_existing ~= nil, tostring(err1))
      assert(m_existing.ws_id == ws_man.id and m_existing.target_workspace_id == ws_man.id)
      assert(m_existing.status == "idle")
      assert(workspace.current().id == ws_man.id)
      assert(ui.active_thread_id() == m_existing.id)

      -- Option 2: create a brand-new Managed Workspace on the fly.
      local m_new, err2, info2 = merge.merge_threads({
        source_ids = { s1.id, s2.id },
        create_managed = {
          name = "merged-delivery",
          base_ref = "HEAD",
          silent = true,
        },
        skip_pi_summary = true,
      })
      assert(m_new ~= nil, tostring(err2))
      local created_ws = assert(info2 and info2.target_workspace)
      assert(created_ws.kind == "managed")
      assert(created_ws.id ~= ws_def.id and created_ws.id ~= ws_man.id)
      assert(created_ws.project_id == ws_def.project_id)
      assert(vim.fn.isdirectory(created_ws.root) == 1)
      assert(m_new.ws_id == created_ws.id and m_new.target_workspace_id == created_ws.id)
      assert(m_new.status == "idle")
      assert(workspace.current().id == created_ws.id)
      assert(ui.active_thread_id() == m_new.id)
      assert(m_new.included_summary:find("DefaultIdea", 1, true))
      assert(m_new.included_summary:find("ManagedIdea", 1, true))
      assert(m_new.included_summary:find("Propose streaming RPC contract", 1, true))
    end)
  end
)

test("Pi summary failure falls back to minimal deterministic summary", function()
  with_workspace("fallback", function(ws)
    local comments = require("pide.comments")
    local merge = require("pide.merge")
    local thread = require("pide.thread")

    local s1 = assert(thread.create({
      ws_id = ws.id,
      title = "SrcAlpha",
      messages = {
        { role = "user", text = "Fix parser edge case in app.lua:2" },
        {
          role = "bashExecution",
          command = "make test",
          output = "12 passed",
          exit_code = 0,
        },
        { role = "assistant", text = "Approach A: recursive descent parser" },
      },
    }))
    local s2 = assert(thread.create({
      ws_id = ws.id,
      title = "SrcBeta",
      messages = {
        { role = "user", text = "Fix parser edge case in app.lua:2" },
        {
          role = "toolResult",
          tool_name = "read",
          is_error = true,
          text = "permission denied",
        },
        { role = "assistant", text = "Approach B: state machine parser" },
      },
    }))

    local c_draft = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Keep line 2 backwards compatible",
    }))
    local c_dismissed = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 4,
      end_line = 4,
      text = "Dismissed note",
    }))
    assert(comments.dismiss(c_dismissed.id, ws.id))

    local child, err, info = merge.merge_threads({
      source_ids = { s1.id, s2.id },
      summary_command = { helpers.PYTHON, "-c", "import sys; sys.exit(1)" },
      summary_timeout_ms = 2000,
      open_tab = false,
    })
    assert(child ~= nil, tostring(err))
    local res_fail = info.summary
    assert(res_fail.source == "template" and res_fail.fallback == true)
    assert(type(res_fail.fallback_reason) == "string" and res_fail.fallback_reason ~= "")

    -- Minimal template: source titles, recent conversational messages, unresolved comments.
    assert(res_fail.text:find("SrcAlpha", 1, true))
    assert(res_fail.text:find("SrcBeta", 1, true))
    assert(res_fail.text:find("Approach A: recursive descent parser", 1, true))
    assert(res_fail.text:find("Approach B: state machine parser", 1, true))
    assert(res_fail.text:find(c_draft.id, 1, true))
    assert(not res_fail.text:find(c_dismissed.id, 1, true))

    -- Tool and bash execution details are no longer extracted into the fallback.
    assert(not res_fail.text:find("make test", 1, true))
    assert(not res_fail.text:find("permission denied", 1, true))
    assert(child.included_summary == res_fail.text)
    assert(#child.source_refs == 2)
  end)
end)

test("fallback keeps six recent messages per source and excludes resolved comments", function()
  with_workspace("fallback-edges", function(ws)
    local comments = require("pide.comments")
    local merge = require("pide.merge")
    local thread = require("pide.thread")

    local msgs = {}
    for i = 1, 8 do
      msgs[#msgs + 1] = { role = "user", text = "Recent probe " .. i }
    end
    local s1 = assert(thread.create({ ws_id = ws.id, title = "RecentSix", messages = msgs }))
    local s2 = assert(thread.create({
      ws_id = ws.id,
      title = "QuietSource",
      messages = { { role = "user", text = "quiet" } },
    }))

    local c_open = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 1,
      end_line = 1,
      text = "OPEN_UNRESOLVED_COMMENT",
    }))
    local c_resolved = assert(comments.create_comment({
      ws_id = ws.id,
      file = "app.lua",
      start_line = 3,
      end_line = 3,
      text = "RESOLVED_COMMENT",
    }))
    assert(comments.mark_sent(c_resolved.id, { target_thread_id = s1.id }, ws.id))
    assert(comments.set_resolved(c_resolved.id, ws.id))

    local child, err, info = merge.merge_threads({
      source_ids = { s1.id, s2.id },
      summary_command = { helpers.PYTHON, "-c", "import sys; sys.exit(1)" },
      summary_timeout_ms = 2000,
      open_tab = false,
    })
    assert(child ~= nil, tostring(err))
    local summary = assert(info.summary)
    assert(summary.source == "template" and summary.fallback == true)

    -- Only the six most recent conversational messages survive the fallback.
    assert(summary.text:find("Recent probe 8", 1, true))
    assert(summary.text:find("Recent probe 3", 1, true))
    assert(not summary.text:find("Recent probe 1", 1, true))
    assert(not summary.text:find("Recent probe 2", 1, true))
    -- Resolved comments are excluded even when targeted at a selected source.
    assert(summary.text:find(c_open.id, 1, true))
    assert(not summary.text:find(c_resolved.id, 1, true))
  end)
end)

test("Handoff metadata persists to .pide/threads.json and survives full restart", function()
  with_workspace("persist", function(ws, repo)
    local merge = require("pide.merge")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local s1 = assert(thread.create({
      ws_id = ws.id,
      title = "P1",
      messages = {
        { role = "user", text = "Analyze P1" },
        { role = "assistant", text = "P1 conclusion" },
      },
    }))
    local s2 = assert(thread.create({
      ws_id = ws.id,
      title = "P2",
      messages = {
        { role = "user", text = "Analyze P2" },
        { role = "assistant", text = "P2 conclusion" },
      },
    }))

    local child = assert(merge.merge_threads({
      source_ids = { s1.id, s2.id },
      title = "MergedPersisted",
      provider = "openai",
      model = "gpt-5.2",
      thinking = "medium",
      skip_pi_summary = true,
      open_tab = false,
    }))

    local expected = {
      id = child.id,
      parent_ids = vim.deepcopy(child.parent_ids),
      source_refs = vim.deepcopy(child.source_refs),
      included_summary = child.included_summary,
      target_workspace_id = child.target_workspace_id,
      handoff_context = child.handoff_context,
    }

    -- Simulate complete Neovim restart.
    -- Flush storage before reset_all_modules() so on_before_close does not save cleared threads.
    require("pide.workspace").close_all_stores()
    helpers.reset_all_modules()
    pide.setup({
      agent = { command = { helpers.PYTHON, "-u", MOCK_PI } },
    })

    local ws_reopened = assert(workspace.open_default(repo, { silent = true }))
    local restored = assert(thread.restore_workspace(ws_reopened))
    assert(#restored == 3)

    local m = assert(thread.get(expected.id))
    assert(m.origin == "merge")
    assert(m.strategy == "handoff")
    assert(m.parent_id == nil and m.fork_entry_id == nil)
    assert(#m.entry_lineage == 0)
    assert(m.status == "idle")
    assert(m.backend_session_id == nil and m.session_file == nil)
    assert(m.provider == "openai" and m.model == "gpt-5.2" and m.thinking == "medium")
    assert(m.handoff_injected == false)
    assert(m.handoff_context == expected.handoff_context)
    assert(m.included_summary == expected.included_summary)
    assert(m.target_workspace_id == expected.target_workspace_id)
    assert(vim.deep_equal(m.parent_ids, expected.parent_ids))
    assert(vim.deep_equal(m.source_refs, expected.source_refs))

    local rendered = table.concat(thread.transcript_format.render_thread_lines(m), "\n")
    assert(rendered:find("## Handoff Context", 1, true))
    assert(rendered:find("P1 conclusion", 1, true))
  end)
end)

test(
  "source immutability: Merge never mutates source Threads, sessions, git status, HEAD, or files",
  function()
    with_workspace("immutable", function(ws_a, repo)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local ws_b = assert(workspace.create_managed({
        source_root = repo,
        name = "ws-source-b",
        base_ref = "HEAD",
        silent = true,
      }))

      -- Create uncommitted changes in BOTH source workspaces to prove zero code moves/merges.
      vim.fn.writefile({ "local dirty_a = true" }, ws_a.root .. "/dirty_a.lua")
      vim.fn.writefile({ "local dirty_b = true" }, ws_b.root .. "/dirty_b.lua")

      local sa = assert(thread.create({
        ws_id = ws_a.id,
        title = "SrcA",
        composer_draft = "keep draft A",
      }))
      assert(thread.send(sa.id, "hello from A"))
      wait_idle(sa, 2)
      table.insert(sa.queue.follow_up, { id = "qa1", text = "keep queued A" })

      local sb = assert(thread.create({
        ws_id = ws_b.id,
        title = "SrcB",
        composer_draft = "keep draft B",
      }))
      assert(thread.send(sb.id, "hello from B"))
      wait_idle(sb, 2)
      table.insert(sb.queue.steering, { id = "qb1", text = "keep steer B" })

      local snap = {
        sa_msgs = vim.deepcopy(sa.messages),
        sb_msgs = vim.deepcopy(sb.messages),
        sa_disk = read_file(sa.session_file),
        sb_disk = read_file(sb.session_file),
        a_status = git(ws_a.root, "status", "--porcelain"),
        b_status = git(ws_b.root, "status", "--porcelain"),
        a_head = git(ws_a.root, "rev-parse", "HEAD"),
        b_head = git(ws_b.root, "rev-parse", "HEAD"),
        a_dirty = read_file(ws_a.root .. "/dirty_a.lua"),
        b_dirty = read_file(ws_b.root .. "/dirty_b.lua"),
      }

      local merged, err = merge.merge_threads({
        source_ids = { sa.id, sb.id },
        create_managed = { name = "ws-merged-target", base_ref = "HEAD", silent = true },
        open_tab = false,
      })
      assert(merged ~= nil, tostring(err))

      assert(vim.deep_equal(sa.messages, snap.sa_msgs))
      assert(vim.deep_equal(sb.messages, snap.sb_msgs))
      assert(read_file(sa.session_file) == snap.sa_disk)
      assert(read_file(sb.session_file) == snap.sb_disk)
      assert(git(ws_a.root, "status", "--porcelain") == snap.a_status)
      assert(git(ws_b.root, "status", "--porcelain") == snap.b_status)
      assert(git(ws_a.root, "rev-parse", "HEAD") == snap.a_head)
      assert(git(ws_b.root, "rev-parse", "HEAD") == snap.b_head)
      assert(read_file(ws_a.root .. "/dirty_a.lua") == snap.a_dirty)
      assert(read_file(ws_b.root .. "/dirty_b.lua") == snap.b_dirty)
    end)
  end
)

test("first prompt injects handoff context once and merged Threads can be forked", function()
  with_workspace("inject-fork", function(ws)
    local merge = require("pide.merge")
    local thread = require("pide.thread")

    local s1 = assert(thread.create({ ws_id = ws.id, title = "Branch1" }))
    local s2 = assert(thread.create({ ws_id = ws.id, title = "Branch2" }))
    assert(s1.handoff_injected == nil and s2.handoff_injected == nil)

    local custom_summary = "## Shared Goal\n- UNIQUE_HANDOFF_MARKER_42\n"
    local merged = assert(merge.merge_threads({
      source_ids = { s1.id, s2.id },
      summary_text = custom_summary,
      open_tab = false,
    }))
    assert(merged.handoff_injected == false and merged.status == "idle")

    local unmat_fork = assert(thread.fork(merged.id, { title = "MergedEarlyFork" }))
    assert(
      unmat_fork.handoff_injected == false
        and unmat_fork.handoff_context == vim.trim(custom_summary)
    )
    assert(thread.send(unmat_fork.id, "early fork step"))
    wait_idle(unmat_fork, 2)
    assert(unmat_fork.handoff_injected == true and merged.handoff_injected == false)

    assert(thread.send(merged.id, "Implement step 1"))
    wait_idle(merged, 2)
    assert(merged.handoff_injected == true)
    assert(merged.messages[2].text:find("UNIQUE_HANDOFF_MARKER_42", 1, true))
    local after_render = table.concat(thread.transcript_format.render_thread_lines(merged), "\n")
    assert(not after_render:find("## Handoff Context", 1, true))

    assert(thread.send(merged.id, "Implement step 2"))
    wait_idle(merged, 4)
    assert(merged.messages[4].text == "echo:Implement step 2")

    local merged_fork = assert(thread.fork(merged.id, { title = "PostMergeChildFork" }))
    assert(merged_fork.origin == "fork" and merged_fork.parent_id == merged.id)
    assert(merged_fork.handoff_injected == true and merged_fork.session_file ~= merged.session_file)
  end)
end)

test(
  "pide://merge 3-step keyboard wizard (<leader>am, e edit float, q restore, and create)",
  function()
    with_workspace("wizard", function(ws_def, repo)
      local keys = require("pide.keys")
      local menus = require("pide.menus")
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local ui = require("pide.ui")
      local workspace = require("pide.workspace")

      local ws_man = assert(workspace.create_managed({
        source_root = repo,
        name = "ws-exp",
        base_ref = "HEAD",
        silent = true,
      }))
      assert(workspace.switch(ws_def.id))

      -- Open a real file at line 3 to verify exact pre-entry restoration on q/pop_view.
      vim.cmd("edit " .. vim.fn.fnameescape(ws_def.root .. "/app.lua"))
      local code_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_win_set_cursor(0, { 3, 2 })

      local t1 = assert(thread.create({
        ws_id = ws_def.id,
        title = "IdeaOne",
        messages = {
          { role = "user", text = "Goal one" },
          { role = "assistant", text = "Result one" },
        },
      }))
      local t2 = assert(thread.create({
        ws_id = ws_man.id,
        title = "IdeaTwo",
        messages = {
          { role = "user", text = "Goal two" },
          { role = "assistant", text = "Result two" },
        },
      }))
      assert(t1 ~= nil and t2 ~= nil)

      keys.arm_leader_seq()
      vim.api.nvim_feedkeys("m", "x", false)

      local wiz = assert(merge.current_wizard())
      assert(wiz.step == 1 and vim.wo[wiz.frame.win].winfixbuf == true)
      vim.api.nvim_feedkeys("\r", "x", false)
      assert(wiz.step == 1)
      vim.api.nvim_feedkeys(" \r", "x", false)
      assert(wiz.step == 1)

      vim.api.nvim_feedkeys("j \r", "x", false)
      assert(wiz.step == 2)
      vim.api.nvim_feedkeys("\r", "x", false)
      assert(wiz.step == 2)

      vim.api.nvim_feedkeys("Mj\r", "x", false)
      assert(wiz.model == "claude-opus-4-5")
      vim.api.nvim_feedkeys("Tjjjjj\r", "x", false)
      assert(wiz.thinking == "xhigh")
      vim.api.nvim_feedkeys("wj\r", "x", false)
      assert(wiz.target_mode == "existing" and wiz.target_ws_id == ws_man.id)

      vim.api.nvim_feedkeys("\r", "x", false)
      assert(wiz.step == 3 and wiz.summary_result.source == "pi")
      assert(wiz.summary_text:find("Synthesized by Pi", 1, true))

      vim.api.nvim_feedkeys("e", "x", false)
      vim.api.nvim_feedkeys("GoCUSTOM_WIZARD_EDIT\rSECOND_LINE\27", "x", false)
      vim.cmd("PideSend")
      assert(wiz.editor == nil and wiz.summary_text:find("CUSTOM_WIZARD_EDIT", 1, true))

      vim.api.nvim_feedkeys("q", "x", false)
      assert(merge.current_wizard() == nil and ui.view_stack_depth() == 0)
      assert(vim.api.nvim_get_current_buf() == code_buf)
      local cur = vim.api.nvim_win_get_cursor(0)
      assert(cur[1] == 3 and cur[2] == 2 and #thread.list() == 2)

      menus.open_more_menu()
      vim.api.nvim_feedkeys("jj\r", "x", false)

      local wiz2 = assert(merge.current_wizard())
      local origin_tab = vim.api.nvim_get_current_tabpage()
      vim.api.nvim_feedkeys(" j \r", "x", false)
      vim.api.nvim_feedkeys("wjj\r", "x", false)
      vim.api.nvim_buf_set_lines(wiz2.picker.buf, 0, -1, false, { "wizard-managed" })
      wiz2.picker.submit()
      vim.api.nvim_buf_set_lines(wiz2.picker.buf, 0, -1, false, { "" })
      wiz2.picker.submit()
      assert(wiz2.target_mode == "managed" and wiz2.managed_spec.base_ref == "HEAD")

      vim.api.nvim_feedkeys("\r\r", "x", false)
      local created = assert(wiz2.created_thread)
      assert(created.origin == "merge" and created.status == "idle")
      assert(ui.view_stack_depth(origin_tab) == 0)
      assert(workspace.current().id == created.ws_id and workspace.current().kind == "managed")
      assert(ui.active_thread_id() == created.id)
    end)
  end
)

test(
  "same-Workspace wizard skips target selection, supports b/<C-x><CR>, and stacks on Tree",
  function()
    with_workspace("wizard-same", function(ws)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      assert(thread.create({ ws_id = ws.id, title = "SameA" }))
      assert(thread.create({ ws_id = ws.id, title = "SameB" }))

      -- Open Thread Tree first, then press `m` to push pide://merge on top of view_stack.
      local tree = assert(ui.open_thread_tree())
      assert(ui.view_stack_depth() == 1)
      vim.api.nvim_feedkeys("m", "x", false)
      local wiz = assert(merge.current_wizard())
      assert(ui.view_stack_depth() == 2)

      -- Select both same-workspace sources -> Step 2 auto-selects workspace without `w`.
      vim.api.nvim_feedkeys(" j \r", "x", false)
      assert(wiz.step == 2 and wiz.target_mode == "auto" and wiz.target_ws_id == ws.id)
      local s2_text = table.concat(vim.api.nvim_buf_get_lines(wiz.frame.buf, 0, -1, false), "\n")
      assert(s2_text:find("auto — same workspace", 1, true))

      vim.api.nvim_feedkeys("w", "x", false)
      assert(wiz.picker == nil)
      vim.api.nvim_feedkeys("\r", "x", false)
      assert(wiz.step == 3)

      vim.api.nvim_feedkeys("e", "x", false)
      local save_keys =
        vim.api.nvim_replace_termcodes("GoSAVED_FALLBACK<C-x><CR>", true, false, true)
      vim.api.nvim_feedkeys(save_keys, "x", false)
      assert(wiz.editor == nil and wiz.summary_text:find("SAVED_FALLBACK", 1, true))

      vim.api.nvim_feedkeys("b", "x", false)
      assert(wiz.step == 2)
      vim.api.nvim_feedkeys("b", "x", false)
      assert(wiz.step == 1)
      vim.api.nvim_feedkeys("q", "x", false)
      assert(merge.current_wizard() == nil)
      assert(ui.view_stack_depth() == 1 and ui.top_view() == tree.frame)
    end)
  end
)

test(
  "comment collection isolates unselected Threads and keeps selected-Thread and draft comments",
  function()
    with_workspace("comment-filter", function(ws)
      local comments = require("pide.comments")
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local s1 = assert(thread.create({ ws_id = ws.id, title = "SelectedOne" }))
      local s2 = assert(thread.create({ ws_id = ws.id, title = "SelectedTwo" }))
      local other = assert(thread.create({ ws_id = ws.id, title = "UnselectedOther" }))

      local c_sel = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "SELECTED_THREAD_COMMENT",
      }))
      assert(comments.mark_sent(c_sel.id, { target_thread_id = s1.id }, ws.id))

      local c_draft = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "UNSCOPED_DRAFT_COMMENT",
      }))

      local c_other = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 3,
        end_line = 3,
        text = "LEAKED_UNSELECTED_COMMENT",
      }))
      assert(comments.mark_sent(c_other.id, { target_thread_id = other.id }, ws.id))

      local c_other_draft = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 4,
        end_line = 4,
        text = "LEAKED_UNSELECTED_DRAFT",
        target_thread_id = other.id,
      }))

      local preview = assert(merge.prepare_preview({
        source_ids = { s1.id, s2.id },
        skip_pi_summary = true,
        silent = true,
      }))
      local bundle = preview.bundle
      local template = preview.summary.metadata

      local collected_ids = {}
      for _, item in ipairs(bundle.unresolved_comments) do
        collected_ids[item.id] = true
      end
      assert(collected_ids[c_sel.id] == true, "comment targeting selected Thread must be included")
      assert(collected_ids[c_draft.id] == true, "unscoped workspace draft comment must be included")
      assert(
        collected_ids[c_other.id] == nil,
        "comment sent to unselected Thread must NOT be leaked"
      )
      assert(
        collected_ids[c_other_draft.id] == nil,
        "draft targeted to unselected Thread must NOT be leaked"
      )

      assert(template.text:find("SELECTED_THREAD_COMMENT", 1, true))
      assert(template.text:find("UNSCOPED_DRAFT_COMMENT", 1, true))
      assert(not template.text:find("LEAKED_UNSELECTED_COMMENT", 1, true))
      assert(not template.text:find("LEAKED_UNSELECTED_DRAFT", 1, true))
    end)
  end
)

test("model/provider pairing avoids mismatched config provider on explicit model", function()
  with_env("model-pairing", function(run_dir)
    local merge = require("pide.merge")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    pide.setup({
      agent = {
        command = { helpers.PYTHON, "-u", MOCK_PI },
        provider = "anthropic",
        model = "claude-sonnet-4-5",
      },
    })

    local repo = make_git_repo(run_dir, "repo")
    local ws = assert(workspace.open_default(repo, { silent = true }))

    local s1 = assert(thread.create({
      ws_id = ws.id,
      title = "OpenAISrc",
      provider = "openai",
      model = "gpt-5.2",
    }))
    local s2 = assert(thread.create({ ws_id = ws.id, title = "DefaultSrc" }))

    -- Explicit model without provider must NOT inherit pide.config.agent.provider ("anthropic").
    local no_prov_th = assert(thread.create({
      ws_id = ws.id,
      title = "ExplicitModelOnly",
      model = "gpt-5.2",
    }))
    assert(no_prov_th.model == "gpt-5.2" and no_prov_th.provider == nil)

    local merged = assert(merge.merge_threads({
      source_ids = { s1.id, s2.id },
      model = "gpt-5.2",
      skip_pi_summary = true,
      open_tab = false,
    }))
    assert(merged.model == "gpt-5.2" and merged.provider == nil)
  end)
end)

test(
  "merge wizard thinking picker uses dynamic levels for first source and falls back on override",
  function()
    with_workspace("wizard-dynamic-thinking", function(ws)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local s1 = assert(thread.create({ ws_id = ws.id, title = "LiveSource" }))
      assert(thread.create({ ws_id = ws.id, title = "OtherSource" }))

      assert(thread.send(s1.id, "hello"))
      helpers.wait_for(function()
        return s1.status == "idle"
      end, 3000)
      assert(thread.set_model(s1.id, "anthropic", "claude-sonnet-4-5"))

      local wiz = assert(merge.open_wizard({ silent = true }))
      vim.api.nvim_feedkeys(" j \r", "x", false)
      assert(wiz.step == 2 and wiz.model == "claude-sonnet-4-5")

      vim.api.nvim_feedkeys("T", "x", false)
      local dynamic_text = helpers.buf_text(assert(wiz.picker).buf)
      assert(dynamic_text:find("thinking: high", 1, true))
      assert(not dynamic_text:find("thinking: xhigh", 1, true))
      assert(not dynamic_text:find("thinking: max", 1, true))
      wiz.picker.close()

      -- Override model to claude-opus-4-5 -> picker falls back to full THINKING_LEVELS.
      vim.api.nvim_feedkeys("Mj\r", "x", false)
      assert(wiz.model == "claude-opus-4-5")
      vim.api.nvim_feedkeys("T", "x", false)
      local fallback_text = helpers.buf_text(assert(wiz.picker).buf)
      assert(fallback_text:find("thinking: xhigh", 1, true))
      assert(fallback_text:find("thinking: max", 1, true))
      wiz.picker.close()

      vim.api.nvim_feedkeys("q", "x", false)
    end)
  end
)

local function write_session_jsonl(path, header, entries)
  local lines = { vim.json.encode(header) }
  for _, entry in ipairs(entries) do
    table.insert(lines, vim.json.encode(entry))
  end
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  assert(vim.fn.writefile(lines, path) == 0)
  return path
end

local function msg_entry(id, parent_id, role, text)
  return {
    type = "message",
    id = id,
    parentId = parent_id == nil and vim.NIL or parent_id,
    timestamp = "2026-04-16T00:00:00Z",
    message = {
      role = role,
      content = { { type = "text", text = text } },
    },
  }
end

local function label_entry(id, parent_id, target_id, label)
  return {
    type = "label",
    id = id,
    parentId = parent_id == nil and vim.NIL or parent_id,
    timestamp = "2026-04-16T00:00:00Z",
    targetId = target_id,
    label = label,
  }
end

local function entry_ids_of(entries)
  local ids = {}
  for _, e in ipairs(entries or {}) do
    table.insert(ids, e.id)
  end
  return ids
end

test("parse_session_lineage lists branch leaves, skips labels, and traces cutoff paths", function()
  with_workspace("lineage-parse", function(ws)
    local merge = require("pide.merge")

    local parent_path = ws.root .. "/.pide/sessions/parent.jsonl"
    local uuid_leaf = "550e8400-e29b-41d4-a716-446655440000"
    local session_path = write_session_jsonl(ws.root .. "/.pide/sessions/multi_branch.jsonl", {
      type = "session",
      version = 3,
      id = "sess-multi",
      timestamp = "2026-04-16T00:00:00Z",
      cwd = ws.root,
      parentSession = parent_path,
    }, {
      msg_entry("a1b2c3d4", nil, "user", "root prompt"),
      label_entry("11111111", "a1b2c3d4", "a1b2c3d4", "root-checkpoint"),
      msg_entry("e5f60718", "11111111", "assistant", "shared reply"),
      msg_entry(uuid_leaf, "e5f60718", "user", "branch A"),
      msg_entry("b2c3d4e5", "e5f60718", "user", "branch B step 1"),
      msg_entry("c3d4e5f6", "b2c3d4e5", "assistant", "branch B step 2"),
      label_entry("22222222", "c3d4e5f6", "c3d4e5f6", "branch-b-tip"),
    })

    local parsed, err = merge.parse_session_lineage(session_path)
    assert(parsed ~= nil, tostring(err))
    assert(parsed.version == 3 and parsed.session_id == "sess-multi")
    assert(parsed.parent_session == parent_path)
    assert(parsed.latest_leaf_id == "c3d4e5f6")

    local leaves = assert(merge.list_session_branches(parsed))
    assert(#leaves == 2)
    assert(leaves[1].entry_id == uuid_leaf and leaves[1].depth == 3)
    assert(
      leaves[2].entry_id == "c3d4e5f6"
        and leaves[2].depth == 4
        and leaves[2].label == "branch-b-tip"
    )

    local default_path = assert(merge.trace_session_path(parsed))
    assert(
      vim.deep_equal(default_path.entry_ids, { "a1b2c3d4", "e5f60718", "b2c3d4e5", "c3d4e5f6" })
    )
    assert(default_path.entries[1].parentId == nil)
    assert(default_path.entries[2].parentId == "a1b2c3d4")
    assert(default_path.labels["a1b2c3d4"] == "root-checkpoint")

    local trailing_lbl_path =
      assert(merge.trace_session_path(parsed, { branch_leaf_entry_id = "22222222" }))
    assert(trailing_lbl_path.effective_entry_id == "c3d4e5f6")

    local cut_path = assert(merge.trace_session_path(parsed, {
      branch_leaf_entry_id = "c3d4e5f6",
      cutoff_entry_id = "e5f60718",
    }))
    assert(vim.deep_equal(cut_path.entry_ids, { "a1b2c3d4", "e5f60718" }))
    assert(cut_path.truncated == true and cut_path.effective_entry_id == "e5f60718")

    local bad_cut, bad_cut_err = merge.trace_session_path(parsed, {
      branch_leaf_entry_id = "c3d4e5f6",
      cutoff_entry_id = uuid_leaf,
    })
    assert(bad_cut == nil and tostring(bad_cut_err):find("not on branch", 1, true))

    local lbl_cut, lbl_cut_err = merge.trace_session_path(parsed, { cutoff_entry_id = "11111111" })
    assert(lbl_cut == nil and tostring(lbl_cut_err):find("label", 1, true))
  end)
end)

test(
  "analyze_lineage computes LCP and suffixes for forked sessions and same-thread branches",
  function()
    with_workspace("lineage-lcp", function(ws)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local parent_file = write_session_jsonl(ws.root .. "/.pide/sessions/parent_hex.jsonl", {
        type = "session",
        version = 3,
        id = "sess-parent-hex",
        timestamp = "2026-04-16T00:00:00Z",
        cwd = ws.root,
      }, {
        msg_entry("a1b2c3d4", nil, "user", "shared turn 1"),
        label_entry("10101010", "a1b2c3d4", "a1b2c3d4", "root-tag"),
        msg_entry("e5f60718", "10101010", "assistant", "shared reply 1"),
        msg_entry("1a2b3c4d", "e5f60718", "user", "parent divergence"),
        msg_entry("2b3c4d5e", "1a2b3c4d", "assistant", "parent divergence reply"),
      })
      local parent = assert(thread.create({
        ws_id = ws.id,
        title = "ParentThread",
        session_file = parent_file,
        leaf_entry_id = "2b3c4d5e",
      }))

      local forked =
        assert(thread.fork(parent.id, { title = "ForkedChild", entry_id = "e5f60718" }))
      assert(thread.send(forked.id, "fork divergence"))
      wait_idle(forked, 4)

      local fork_analysis, fork_err = merge.analyze_lineage({ parent.id, forked.id })
      assert(fork_analysis ~= nil, tostring(fork_err))
      assert(fork_analysis.strategy == "common_prefix")
      assert(fork_analysis.primary_lineage ~= nil and #fork_analysis.secondary_groups == 0)
      local pl = fork_analysis.primary_lineage
      assert(pl.common_ancestor_id == "e5f60718")
      assert(vim.deep_equal(entry_ids_of(pl.common_prefix), { "a1b2c3d4", "e5f60718" }))
      local parent_key = fork_analysis.validation.source_keys[1]
      local forked_key = fork_analysis.validation.source_keys[2]
      assert(vim.deep_equal(entry_ids_of(pl.suffixes[parent_key]), { "1a2b3c4d", "2b3c4d5e" }))
      assert(#pl.suffixes[forked_key] == 2)
      assert(pl.suffixes[forked_key][1].parentId == "e5f60718")
      assert(fork_analysis.sources[2].parent_session == parent_file)

      local branched_file = write_session_jsonl(ws.root .. "/.pide/sessions/same_thread.jsonl", {
        type = "session",
        version = 3,
        id = "sess-same",
        timestamp = "2026-04-16T00:00:00Z",
        cwd = ws.root,
      }, {
        msg_entry("e001", nil, "user", "shared 1"),
        msg_entry("e002", "e001", "assistant", "shared 2"),
        msg_entry("b101", "e002", "user", "branch 1a"),
        msg_entry("b102", "b101", "assistant", "branch 1b"),
        msg_entry("b201", "e002", "user", "branch 2a"),
      })
      local th_same = assert(thread.create({
        ws_id = ws.id,
        title = "BranchedThread",
        session_file = branched_file,
        leaf_entry_id = "b102",
      }))

      local same_analysis, same_err = merge.analyze_lineage({
        { thread_id = th_same.id, branch_leaf_entry_id = "b102" },
        { thread_id = th_same.id, branch_leaf_entry_id = "b201" },
        { thread_id = th_same.id, branch_leaf_entry_id = "b102", cutoff_entry_id = "e002" },
      })
      assert(same_analysis ~= nil, tostring(same_err))
      assert(#same_analysis.validation.source_refs == 3)
      assert(same_analysis.primary_lineage ~= nil)
      local g = same_analysis.primary_lineage
      assert(g.common_ancestor_id == "e002")
      assert(vim.deep_equal(entry_ids_of(g.common_prefix), { "e001", "e002" }))
      local k_b1 = same_analysis.validation.source_keys[1]
      local k_b2 = same_analysis.validation.source_keys[2]
      local k_cut = same_analysis.validation.source_keys[3]
      assert(vim.deep_equal(entry_ids_of(g.suffixes[k_b1]), { "b101", "b102" }))
      assert(vim.deep_equal(entry_ids_of(g.suffixes[k_b2]), { "b201" }))
      assert(vim.deep_equal(entry_ids_of(g.suffixes[k_cut]), {}))
    end)
  end
)

test("normalize_source_refs deduplicates refs and validates PideContextAttachment kinds", function()
  local merge = require("pide.merge")

  local normalized, norm_err = merge.normalize_source_refs({
    "th-1",
    { id = "th-1", leaf_entry_id = "leaf-a" },
    {
      thread_id = "th-1",
      branch_leaf_entry_id = "leaf-alt",
      attachments = {
        { kind = "comment", id = "C-1", note = "open question" },
        { kind = "plan", id = "step-2", path = ".pide/plans/p1.md", revision = "3" },
        { kind = "artifact", path = "out/trace.log" },
        { kind = "decision", note = "keep offline truncation" },
      },
    },
    { thread_id = "th-1", cutoff_entry_id = "cut-1" },
    { thread_id = "th-1", cutoff_entry_id = "cut-1" },
  })
  assert(normalized ~= nil, tostring(norm_err))
  assert(#normalized == 4)
  assert(#normalized[3].attachments == 4)
  assert(normalized[3].attachments[2].revision == "3")

  local bad_att, bad_att_err = merge.normalize_source_refs({
    { thread_id = "th-1", attachments = { { kind = "screenshot", path = "a.png" } } },
  })
  assert(bad_att == nil and tostring(bad_att_err):find("invalid attachment kind", 1, true))
end)

test(
  "validate_source_refs enforces minimum source count while allowing distinct same-thread refs",
  function()
    with_workspace("source-refs-count", function(ws)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local ta = assert(thread.create({
        ws_id = ws.id,
        title = "TA",
        leaf_entry_id = "leaf-a",
      }))

      local dup_val, dup_err = merge.validate_source_refs({
        ta.id,
        ta,
        { thread_id = ta.id, branch_leaf_entry_id = "leaf-a" },
      })
      assert(dup_val == nil and dup_err == merge.MIN_SOURCES_ERR)

      local same_th_val, same_th_err = merge.validate_source_refs({
        ta.id,
        { thread_id = ta.id, branch_leaf_entry_id = "leaf-alt" },
        { thread_id = ta.id, cutoff_entry_id = "cut-1" },
      })
      assert(same_th_val ~= nil, tostring(same_th_err))
      assert(#same_th_val.source_refs == 3 and #same_th_val.source_ids == 1)
      assert(same_th_val.project_id == ws.project_id)
    end)
  end
)

test("validate_source_refs rejects cross-project sources and targets", function()
  with_env("source-refs-project", function(run_dir)
    local merge = require("pide.merge")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local repo_a = make_git_repo(run_dir, "repo-a")
    local repo_b = make_git_repo(run_dir, "repo-b")
    local ws_a = assert(workspace.open_default(repo_a, { silent = true }))
    local ws_b = assert(workspace.open_default(repo_b, { silent = true }))

    local ta = assert(thread.create({ ws_id = ws_a.id, title = "TA", leaf_entry_id = "leaf-a" }))
    local tb = assert(thread.create({ ws_id = ws_b.id, title = "TB" }))

    local xproj, xproj_err = merge.validate_source_refs({ ta.id, tb.id })
    assert(xproj == nil and xproj_err == merge.CROSS_PROJECT_ERR)

    local xtarget, xtarget_err = merge.validate_source_refs({
      ta.id,
      { thread_id = ta.id, cutoff_entry_id = "cut-1" },
    }, { target_ws_id = ws_b.id })
    assert(xtarget == nil and xtarget_err == merge.CROSS_PROJECT_ERR)
  end)
end)

test(
  "analyze_lineage deduplicates resolved same-thread alias refs and enforces minimum sources",
  function()
    with_workspace("lineage-alias-dedup", function(ws)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local session_file = write_session_jsonl(ws.root .. "/.pide/sessions/alias.jsonl", {
        type = "session",
        version = 3,
        id = "sess-alias",
      }, {
        msg_entry("e1", nil, "user", "root"),
        msg_entry("e2", "e1", "assistant", "latest leaf"),
      })

      local th = assert(thread.create({
        ws_id = ws.id,
        title = "AliasThread",
        session_file = session_file,
      }))

      local by_leaf, by_leaf_err = merge.analyze_lineage({
        th.id,
        { thread_id = th.id, branch_leaf_entry_id = "e2" },
      })
      assert(by_leaf == nil and by_leaf_err == merge.MIN_SOURCES_ERR)

      local by_cutoff, by_cutoff_err = merge.analyze_lineage({
        th.id,
        { thread_id = th.id, cutoff_entry_id = "e2" },
      })
      assert(by_cutoff == nil and by_cutoff_err == merge.MIN_SOURCES_ERR)

      local mixed, mixed_err = merge.analyze_lineage({
        th.id,
        { thread_id = th.id, branch_leaf_entry_id = "e2" },
        { thread_id = th.id, cutoff_entry_id = "e1" },
      })
      assert(mixed ~= nil, tostring(mixed_err))
      assert(#mixed.sources == 2 and #mixed.validation.source_refs == 2)
      assert(mixed.primary_lineage ~= nil and mixed.primary_lineage.common_ancestor_id == "e1")
    end)
  end
)

test("analyze_lineage populates ref.session_file when resolved via backend_session_id", function()
  with_workspace("lineage-backend-session-id", function(ws)
    local merge = require("pide.merge")
    local thread = require("pide.thread")

    local sid = "backend-sid-42"
    local session_path = write_session_jsonl(
      ws.root .. "/.pide/sessions/20260416_" .. sid .. ".jsonl",
      {
        type = "session",
        version = 3,
        id = sid,
      },
      {
        msg_entry("r1", nil, "user", "root"),
        msg_entry("r2", "r1", "assistant", "reply"),
      }
    )

    local th_a = assert(thread.create({
      ws_id = ws.id,
      title = "ByBackendId",
      backend_session_id = sid,
    }))
    local th_b = assert(thread.create({ ws_id = ws.id, title = "Other" }))

    local res, err = merge.analyze_lineage({ th_a.id, th_b.id })
    assert(res ~= nil, tostring(err))
    assert(res.sources[1].session_file == session_path)
    assert(res.sources[1].ref.session_file == session_path)
    assert(res.validation.source_refs[1].session_file == session_path)
  end)
end)

test(
  "analyze_lineage isolates disjoint groups and picks longest common prefix as primary",
  function()
    with_workspace("lineage-groups-primary", function(ws)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local g1_a = write_session_jsonl(ws.root .. "/.pide/sessions/g1_a.jsonl", {
        type = "session",
        version = 3,
        id = "g1-a",
      }, {
        msg_entry("r1", nil, "user", "g1 root"),
        msg_entry("r1_a", "r1", "assistant", "g1 shared"),
        msg_entry("r1_x1", "r1_a", "user", "g1 branch 1"),
      })
      local g1_b = write_session_jsonl(ws.root .. "/.pide/sessions/g1_b.jsonl", {
        type = "session",
        version = 3,
        id = "g1-b",
        parentSession = g1_a,
      }, {
        msg_entry("r1", nil, "user", "g1 root"),
        msg_entry("r1_a", "r1", "assistant", "g1 shared"),
        msg_entry("r1_x2", "r1_a", "user", "g1 branch 2"),
      })
      local g2_a = write_session_jsonl(ws.root .. "/.pide/sessions/g2_a.jsonl", {
        type = "session",
        version = 3,
        id = "g2-a",
      }, {
        msg_entry("r2", nil, "user", "g2 root"),
        msg_entry("r2_a", "r2", "assistant", "g2 shared 1"),
        msg_entry("r2_b", "r2_a", "user", "g2 shared 2"),
        msg_entry("r2_c", "r2_b", "assistant", "g2 shared 3"),
        msg_entry("r2_y1", "r2_c", "user", "g2 branch 1"),
      })
      local g2_b = write_session_jsonl(ws.root .. "/.pide/sessions/g2_b.jsonl", {
        type = "session",
        version = 3,
        id = "g2-b",
        parentSession = g2_a,
      }, {
        msg_entry("r2", nil, "user", "g2 root"),
        msg_entry("r2_a", "r2", "assistant", "g2 shared 1"),
        msg_entry("r2_b", "r2_a", "user", "g2 shared 2"),
        msg_entry("r2_c", "r2_b", "assistant", "g2 shared 3"),
        msg_entry("r2_y2", "r2_c", "user", "g2 branch 2"),
      })
      local solo_file = write_session_jsonl(ws.root .. "/.pide/sessions/solo.jsonl", {
        type = "session",
        version = 3,
        id = "solo",
      }, {
        msg_entry("r3", nil, "user", "unrelated"),
      })

      local t_g1a = assert(thread.create({ ws_id = ws.id, title = "G1A", session_file = g1_a }))
      local t_g1b = assert(thread.create({ ws_id = ws.id, title = "G1B", session_file = g1_b }))
      local t_g2a = assert(thread.create({ ws_id = ws.id, title = "G2A", session_file = g2_a }))
      local t_g2b = assert(thread.create({ ws_id = ws.id, title = "G2B", session_file = g2_b }))
      local t_solo =
        assert(thread.create({ ws_id = ws.id, title = "Solo", session_file = solo_file }))
      local t_unmat = assert(thread.create({ ws_id = ws.id, title = "Unmaterialized" }))

      local res = assert(merge.analyze_lineage({
        t_g1a.id,
        t_g1b.id,
        t_g2a.id,
        t_g2b.id,
        t_solo.id,
        t_unmat.id,
      }))
      assert(res.strategy == "common_prefix")
      assert(#res.groups == 4)
      assert(res.primary_lineage ~= nil)
      assert(res.primary_lineage.strategy == "common_prefix")
      assert(res.primary_lineage.role == "primary")
      assert(res.primary_lineage.common_ancestor_id == "r2_c")
      assert(res.primary_lineage.common_prefix_length == 4)
      assert(#res.secondary_groups == 3)
      assert(res.secondary_groups[1].strategy == "common_prefix")
      assert(res.secondary_groups[1].common_ancestor_id == "r1_a")
      assert(res.secondary_groups[2].strategy == "handoff")
      assert(res.secondary_groups[3].strategy == "handoff")
    end)
  end
)

test(
  "group_lineage_sources breaks primary_lineage ties by source count then input order",
  function()
    local merge = require("pide.merge")

    local tie_size = merge.group_lineage_sources({
      {
        key = "a1",
        path = { msg_entry("p", nil, "user", "1"), msg_entry("pa", "p", "user", "a") },
      },
      {
        key = "a2",
        path = { msg_entry("p", nil, "user", "1"), msg_entry("pb", "p", "user", "b") },
      },
      {
        key = "b1",
        path = { msg_entry("q", nil, "user", "1"), msg_entry("qa", "q", "user", "a") },
      },
      {
        key = "b2",
        path = { msg_entry("q", nil, "user", "1"), msg_entry("qb", "q", "user", "b") },
      },
      {
        key = "b3",
        path = { msg_entry("q", nil, "user", "1"), msg_entry("qc", "q", "user", "c") },
      },
    })
    assert(tie_size.primary_lineage.root_entry_id == "q")

    local tie_order = merge.group_lineage_sources({
      {
        key = "a1",
        path = { msg_entry("p", nil, "user", "1"), msg_entry("pa", "p", "user", "a") },
      },
      {
        key = "a2",
        path = { msg_entry("p", nil, "user", "1"), msg_entry("pb", "p", "user", "b") },
      },
      {
        key = "b1",
        path = { msg_entry("q", nil, "user", "1"), msg_entry("qa", "q", "user", "a") },
      },
      {
        key = "b2",
        path = { msg_entry("q", nil, "user", "1"), msg_entry("qb", "q", "user", "b") },
      },
    })
    assert(tie_order.primary_lineage.root_entry_id == "p")
  end
)

test("analyze_lineage falls back to handoff when no lineage group shares a prefix", function()
  with_workspace("lineage-groups-handoff", function(ws)
    local merge = require("pide.merge")
    local thread = require("pide.thread")

    local solo_file = write_session_jsonl(ws.root .. "/.pide/sessions/solo.jsonl", {
      type = "session",
      version = 3,
      id = "solo",
    }, {
      msg_entry("r3", nil, "user", "unrelated"),
    })

    local t_solo =
      assert(thread.create({ ws_id = ws.id, title = "Solo", session_file = solo_file }))
    local t_unmat = assert(thread.create({ ws_id = ws.id, title = "Unmaterialized" }))

    local handoff_only = assert(merge.analyze_lineage({ t_solo.id, t_unmat.id }))
    assert(handoff_only.strategy == "handoff")
    assert(handoff_only.primary_lineage == nil)
    assert(#handoff_only.secondary_groups == 2)
  end)
end)

test(
  "wizard Step 1 expands same-thread branches, sets cutoff_entry_id, and adds cutoff sources",
  function()
    with_workspace("wizard-step1-branches-cutoff", function(ws)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local session_file = write_session_jsonl(ws.root .. "/.pide/sessions/branches.jsonl", {
        type = "session",
        version = 3,
        id = "sess-branches",
      }, {
        msg_entry("e1", nil, "user", "shared prompt"),
        msg_entry("e2", "e1", "assistant", "shared reply"),
        msg_entry("b1a", "e2", "user", "branch one step"),
        msg_entry("b1b", "b1a", "assistant", "branch one conclusion"),
        msg_entry("b2a", "e2", "assistant", "branch two conclusion"),
      })

      assert(thread.create({
        ws_id = ws.id,
        title = "MultiBranch",
        session_file = session_file,
        leaf_entry_id = "b1b",
      }))

      local wiz = assert(merge.open_wizard({ silent = true, skip_pi_summary = true }))
      vim.api.nvim_feedkeys("o", "x", false)
      local expanded_text = helpers.buf_text(wiz.frame.buf)
      assert(expanded_text:find("Branch b1b", 1, true))
      assert(expanded_text:find("Branch b2a", 1, true))

      vim.api.nvim_feedkeys("j ", "x", false)
      vim.api.nvim_feedkeys("cjjj\r", "x", false)
      assert(helpers.buf_text(wiz.frame.buf):find("cutoff:b1a", 1, true))

      vim.api.nvim_feedkeys("j ", "x", false)
      vim.api.nvim_feedkeys("Cj\r", "x", false)
      assert(helpers.buf_text(wiz.frame.buf):find("Cutoff @e2", 1, true))

      vim.api.nvim_feedkeys("\r", "x", false)
      assert(wiz.step == 2)
      assert(#wiz.validation.source_refs == 3)
      assert(wiz.lineage_analysis.strategy == "common_prefix")
      assert(wiz.lineage_analysis.primary_lineage.common_ancestor_id == "e2")

      local has_b1_cut = false
      local has_b2_full = false
      local has_e2_cut = false
      for _, ref in ipairs(wiz.validation.source_refs) do
        if ref.branch_leaf_entry_id == "b1b" and ref.cutoff_entry_id == "b1a" then
          has_b1_cut = true
        elseif ref.branch_leaf_entry_id == "b2a" and ref.cutoff_entry_id == nil then
          has_b2_full = true
        elseif ref.branch_leaf_entry_id == "b2a" and ref.cutoff_entry_id == "e2" then
          has_e2_cut = true
        end
      end
      assert(has_b1_cut and has_b2_full and has_e2_cut)

      vim.api.nvim_feedkeys("q", "x", false)
    end)
  end
)

test(
  "wizard Step 1 discovers and toggles comment, plan, artifact, and decision attachments",
  function()
    with_workspace("wizard-step1-attachments", function(ws)
      local comments = require("pide.comments")
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local t1 = assert(thread.create({ ws_id = ws.id, title = "AttSource" }))
      assert(thread.set_plan(t1.id, {
        goal = "Ship auth refactor",
        items = { { id = "p1", title = "Audit tokens", status = "pending", blocked_by = {} } },
        loose = {},
      }))
      assert(thread.create({ ws_id = ws.id, title = "OtherSource" }))

      vim.fn.mkdir(ws.root .. "/.pide/plans", "p")
      vim.fn.writefile({ "# Auth Plan Doc" }, ws.root .. "/.pide/plans/auth.md")
      vim.fn.mkdir(ws.root .. "/.pide/artifacts", "p")
      vim.fn.writefile({ "trace output" }, ws.root .. "/.pide/artifacts/trace.log")

      local c_active = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "Check error path",
        target_thread_id = t1.id,
      }))
      local c_resolved = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "Already done",
      }))
      assert(comments.mark_sent(c_resolved.id, { target_thread_id = t1.id }, ws.id))
      assert(comments.set_resolved(c_resolved.id, ws.id))

      local wiz = assert(merge.open_wizard({ silent = true, skip_pi_summary = true }))
      vim.api.nvim_feedkeys("o", "x", false)
      local text = helpers.buf_text(wiz.frame.buf)
      assert(text:find("[plan] thread-plan", 1, true))
      assert(text:find("[plan] .pide/plans/auth.md", 1, true))
      assert(text:find("[artifact] .pide/artifacts/trace.log", 1, true))
      assert(text:find("[comment] app.lua", 1, true))
      assert(not text:find(c_resolved.id, 1, true))

      -- Toggle thread 1, then toggle all 4 discovered attachments inline.
      vim.api.nvim_feedkeys(" j j j j ", "x", false)

      -- Add custom decision attachment via `a` picker.
      vim.api.nvim_feedkeys("ajjjj\r", "x", false)
      vim.api.nvim_buf_set_lines(wiz.picker.buf, 0, -1, false, { "Keep offline JSONL truncation" })
      wiz.picker.submit()

      -- Collapse thread 1, select thread 2, advance to Step 2.
      vim.api.nvim_feedkeys("hj \r", "x", false)
      assert(wiz.step == 2)

      local atts = wiz.validation.source_refs[1].attachments
      local kinds = {}
      local has_plan_doc = false
      local has_comment = false
      local has_decision = false
      for _, att in ipairs(atts) do
        kinds[att.kind] = (kinds[att.kind] or 0) + 1
        if att.path == ".pide/plans/auth.md" then
          has_plan_doc = true
        end
        if att.id == c_active.id then
          has_comment = true
        end
        if att.kind == "decision" and att.note == "Keep offline JSONL truncation" then
          has_decision = true
        end
      end
      assert(kinds.plan == 2 and kinds.artifact == 1 and kinds.comment == 1 and kinds.decision == 1)
      assert(has_plan_doc and has_comment and has_decision)

      local step2_text = helpers.buf_text(wiz.frame.buf)
      assert(step2_text:find(".pide/plans/auth.md", 1, true))
      assert(step2_text:find("Keep offline JSONL truncation", 1, true))

      vim.api.nvim_feedkeys("q", "x", false)
    end)
  end
)

test(
  "wizard Step 2 displays primary/secondary/handoff lineage groups and toggleable Comparison First",
  function()
    with_workspace("wizard-step2-lineage-compare", function(ws)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local p_a = write_session_jsonl(ws.root .. "/.pide/sessions/p_a.jsonl", {
        type = "session",
        version = 3,
        id = "p-a",
      }, {
        msg_entry("p1", nil, "user", "shared root"),
        msg_entry("p2", "p1", "assistant", "shared plan"),
        msg_entry("p3", "p2", "user", "evaluate caching"),
        msg_entry("pa1", "p3", "assistant", "Use Redis cache in cache.lua:10"),
      })
      local p_b = write_session_jsonl(ws.root .. "/.pide/sessions/p_b.jsonl", {
        type = "session",
        version = 3,
        id = "p-b",
      }, {
        msg_entry("p1", nil, "user", "shared root"),
        msg_entry("p2", "p1", "assistant", "shared plan"),
        msg_entry("p3", "p2", "user", "evaluate caching"),
        msg_entry("pb1", "p3", "assistant", "Avoid Redis; use LRU cache in cache.lua:10"),
      })
      local s_a = write_session_jsonl(ws.root .. "/.pide/sessions/s_a.jsonl", {
        type = "session",
        version = 3,
        id = "s-a",
      }, {
        msg_entry("s1", nil, "user", "sec root"),
        msg_entry("s2", "s1", "assistant", "sec shared"),
        msg_entry("sa1", "s2", "assistant", "Secondary conclusion A"),
      })
      local s_b = write_session_jsonl(ws.root .. "/.pide/sessions/s_b.jsonl", {
        type = "session",
        version = 3,
        id = "s-b",
      }, {
        msg_entry("s1", nil, "user", "sec root"),
        msg_entry("s2", "s1", "assistant", "sec shared"),
        msg_entry("sb1", "s2", "assistant", "Secondary conclusion B"),
      })
      local u_only = write_session_jsonl(ws.root .. "/.pide/sessions/u_only.jsonl", {
        type = "session",
        version = 3,
        id = "u-only",
      }, {
        msg_entry("u1", nil, "assistant", "Unrelated telemetry note"),
      })

      local tpa = assert(thread.create({ ws_id = ws.id, title = "PrimA", session_file = p_a }))
      local tpb = assert(thread.create({ ws_id = ws.id, title = "PrimB", session_file = p_b }))
      local tsa = assert(thread.create({ ws_id = ws.id, title = "SecA", session_file = s_a }))
      local tsb = assert(thread.create({ ws_id = ws.id, title = "SecB", session_file = s_b }))
      local tu = assert(thread.create({ ws_id = ws.id, title = "SoloU", session_file = u_only }))

      local wiz = assert(merge.open_wizard({
        preselect_ids = { tpa.id, tpb.id, tsa.id, tsb.id, tu.id },
        silent = true,
        skip_pi_summary = true,
      }))
      vim.api.nvim_feedkeys("\r", "x", false)
      assert(wiz.step == 2)

      local s2 = helpers.buf_text(wiz.frame.buf)
      assert(s2:find("Source Relationships / Lineage Groups:", 1, true))
      assert(s2:find("primary lineage · common_prefix", 1, true))
      assert(s2:find("p1..p3 (3 entries) — inherited/referenced once (primary lineage)", 1, true))
      assert(s2:find("secondary lineage · structured reference", 1, true))
      assert(s2:find("s1..s2 (2 entries) — structured reference", 1, true))
      assert(s2:find("handoff · unrelated", 1, true))
      assert(s2:find("Strategy: handoff", 1, true))
      assert(s2:find("Comparison First", 1, true))
      assert(s2:find("Use Redis cache in cache.lua:10", 1, true))
      assert(s2:find("Avoid Redis; use LRU cache in cache.lua:10", 1, true))
      assert(s2:find("Evidence paths:    cache.lua:10", 1, true))
      assert(s2:find("Conflicting Claims (pending user decision / 待裁决):", 1, true))
      assert(s2:find("Source A (PrimA", 1, true))
      assert(s2:find("Source B (PrimB", 1, true))
      assert(s2:find("      Evidence paths: cache.lua:10", 1, true))

      vim.api.nvim_feedkeys("v", "x", false)
      local hidden = helpers.buf_text(wiz.frame.buf)
      assert(hidden:find("Comparison First: [hidden — press v to show]", 1, true))
      vim.api.nvim_feedkeys("v", "x", false)
      assert(helpers.buf_text(wiz.frame.buf):find("Conflicting Claims", 1, true))

      vim.api.nvim_feedkeys("q", "x", false)
    end)
  end
)

test(
  "wizard Step 3 builds three-part summary without duplicating prefix or auto-resolving conflicts",
  function()
    with_workspace("wizard-step3-three-part", function(ws)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local fa = write_session_jsonl(ws.root .. "/.pide/sessions/conflict_a.jsonl", {
        type = "session",
        version = 3,
        id = "cf-a",
      }, {
        msg_entry("e1", nil, "user", "SHARED_PREFIX_SECRET_PROMPT"),
        msg_entry("e2", "e1", "assistant", "SHARED_PREFIX_SECRET_REPLY"),
        msg_entry("a1", "e2", "assistant", "Use Redis cache in cache.lua:14"),
      })
      local fb = write_session_jsonl(ws.root .. "/.pide/sessions/conflict_b.jsonl", {
        type = "session",
        version = 3,
        id = "cf-b",
      }, {
        msg_entry("e1", nil, "user", "SHARED_PREFIX_SECRET_PROMPT"),
        msg_entry("e2", "e1", "assistant", "SHARED_PREFIX_SECRET_REPLY"),
        msg_entry("b1", "e2", "assistant", "Avoid Redis; use in-memory LRU in cache.lua:14"),
      })

      local ta = assert(thread.create({ ws_id = ws.id, title = "CacheA", session_file = fa }))
      local tb = assert(thread.create({ ws_id = ws.id, title = "CacheB", session_file = fb }))

      local wiz = assert(merge.open_wizard({
        preselect_ids = { ta.id, tb.id },
        silent = true,
        skip_pi_summary = true,
      }))
      vim.api.nvim_feedkeys("\r\r", "x", false)
      assert(wiz.step == 3)

      local s3_buf = helpers.buf_text(wiz.frame.buf)
      assert(s3_buf:find("Strategy: common_prefix", 1, true))
      assert(not s3_buf:find("Strategy: handoff", 1, true))

      local summary = wiz.summary_text
      assert(summary:find("## 1. Common Prefix Reference", 1, true))
      assert(summary:find("e1..e2 (2 entries)", 1, true))
      assert(summary:find("inherited/referenced once", 1, true))
      assert(summary:find("## 2. Per-Source Suffix Conclusions & Evidence", 1, true))
      assert(not summary:find("SHARED_PREFIX_SECRET_PROMPT", 1, true))
      assert(not summary:find("SHARED_PREFIX_SECRET_REPLY", 1, true))
      assert(summary:find("Use Redis cache in cache.lua:14", 1, true))
      assert(summary:find("Avoid Redis; use in-memory LRU in cache.lua:14", 1, true))
      assert(summary:find("- Evidence paths: cache.lua:14", 1, true))
      assert(summary:find("## 3. Conflicts & Unresolved Items", 1, true))
      assert(summary:find("pending user decision / 待裁决", 1, true))
      assert(summary:find("Source A conclusion (CacheA", 1, true))
      assert(summary:find("Source B conclusion (CacheB", 1, true))
      assert(summary:find("  - Evidence paths: cache.lua:14", 1, true))

      vim.api.nvim_feedkeys("q", "x", false)
    end)
  end
)

test("wizard Step 3 supports M/T/e/b config, summary editing, and back navigation", function()
  with_workspace("wizard-step3-keys", function(ws)
    local merge = require("pide.merge")
    local thread = require("pide.thread")

    local ta = assert(thread.create({ ws_id = ws.id, title = "KeySourceA" }))
    local tb = assert(thread.create({ ws_id = ws.id, title = "KeySourceB" }))

    local wiz = assert(merge.open_wizard({
      preselect_ids = { ta.id, tb.id },
      silent = true,
      skip_pi_summary = true,
    }))
    vim.api.nvim_feedkeys("\r\r", "x", false)
    assert(wiz.step == 3)

    vim.api.nvim_feedkeys("Mj\r", "x", false)
    assert(wiz.model == "claude-opus-4-5")
    vim.api.nvim_feedkeys("Tjjjjj\r", "x", false)
    assert(wiz.thinking == "xhigh")
    vim.api.nvim_feedkeys("e", "x", false)
    vim.api.nvim_feedkeys("GoUSER_DECISION_NOTE\27", "x", false)
    vim.cmd("PideSend")
    assert(wiz.summary_text:find("USER_DECISION_NOTE", 1, true))
    vim.api.nvim_feedkeys("b", "x", false)
    assert(wiz.step == 2)
    vim.api.nvim_feedkeys("q", "x", false)
  end)
end)

test(
  "prepare_preview synthesizes three-part summary via Pi for same-thread branches with conflicts",
  function()
    with_workspace("preview-pi-three-part", function(ws)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local sf = write_session_jsonl(ws.root .. "/.pide/sessions/pi_branches.jsonl", {
        type = "session",
        version = 3,
        id = "pi-branches",
      }, {
        msg_entry("r1", nil, "user", "SHARED_ROOT_DO_NOT_DUP"),
        msg_entry("r2", "r1", "assistant", "shared baseline"),
        msg_entry("x1", "r2", "assistant", "Use SQLite in store.lua:20"),
        msg_entry("y1", "r2", "assistant", "Avoid SQLite; keep JSON files in store.lua:20"),
      })

      local th = assert(thread.create({
        ws_id = ws.id,
        title = "StorageOptions",
        session_file = sf,
        leaf_entry_id = "x1",
      }))

      local preview, err = merge.prepare_preview({
        source_refs = {
          { thread_id = th.id, branch_leaf_entry_id = "x1" },
          { thread_id = th.id, branch_leaf_entry_id = "y1" },
        },
        silent = true,
      })
      assert(preview ~= nil, tostring(err))
      assert(preview.lineage_analysis.strategy == "common_prefix")
      assert(preview.summary.source == "pi" and preview.summary.fallback == false)
      local text = preview.summary.text
      assert(text:find("## 1. Common Prefix Reference", 1, true))
      assert(text:find("entries=r1..r2", 1, true))
      assert(text:find("## 2. Per-Source Suffix Conclusions & Evidence", 1, true))
      assert(text:find("## 3. Conflicts & Unresolved Items", 1, true))
      assert(text:find("Use SQLite in store.lua:20", 1, true))
      assert(text:find("Avoid SQLite; keep JSON files in store.lua:20", 1, true))
      assert(text:find("Evidence paths:", 1, true))
      assert(text:find("pending user decision / 待裁决", 1, true))
      assert(not text:find("SHARED_ROOT_DO_NOT_DUP", 1, true))
    end)
  end
)

test(
  "build_comparison keeps branch conflict when same-thread branches share a decision attachment",
  function()
    with_workspace("shared-decision-branch-conflict", function(ws)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local sf = write_session_jsonl(ws.root .. "/.pide/sessions/shared_decision.jsonl", {
        type = "session",
        version = 3,
        id = "shared-decision",
      }, {
        msg_entry("r1", nil, "user", "Compare caching strategies"),
        msg_entry("r2", "r1", "assistant", "Shared baseline"),
        msg_entry("b1", "r2", "assistant", "Use Redis cache in cache.lua:18"),
        msg_entry("b2", "r2", "assistant", "Avoid Redis; use LRU cache in cache.lua:18"),
      })

      local th = assert(thread.create({
        ws_id = ws.id,
        title = "CacheBranches",
        session_file = sf,
        leaf_entry_id = "b1",
      }))

      local shared_decision = { kind = "decision", note = "Keep offline JSONL truncation" }
      local analysis, err = merge.analyze_lineage({
        {
          thread_id = th.id,
          branch_leaf_entry_id = "b1",
          attachments = { shared_decision },
        },
        {
          thread_id = th.id,
          branch_leaf_entry_id = "b2",
          attachments = { shared_decision },
        },
      })
      assert(analysis ~= nil, tostring(err))

      local comparison = merge.build_comparison(analysis)
      assert(#comparison.conflicts == 1)
      local cf = comparison.conflicts[1]
      assert(cf.status == "pending_decision")
      assert(cf.status_label == "pending user decision / 待裁决")
      assert(cf.source_a.conclusion == "Use Redis cache in cache.lua:18")
      assert(cf.source_b.conclusion == "Avoid Redis; use LRU cache in cache.lua:18")
      assert(vim.tbl_contains(cf.evidence_paths, "cache.lua:18"))
    end)
  end
)

test(
  "prepare_preview and merge_threads propagate lineage errors on invalid cutoff_entry_id",
  function()
    with_workspace("invalid-cutoff-error", function(ws)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local sf = write_session_jsonl(ws.root .. "/.pide/sessions/invalid_cutoff.jsonl", {
        type = "session",
        version = 3,
        id = "invalid-cutoff",
      }, {
        msg_entry("r1", nil, "user", "root prompt"),
        msg_entry("b1", "r1", "assistant", "branch 1"),
        msg_entry("b2", "r1", "assistant", "branch 2"),
      })

      local th = assert(thread.create({
        ws_id = ws.id,
        title = "CutoffCheck",
        session_file = sf,
        leaf_entry_id = "b1",
      }))

      local bad_refs = {
        { thread_id = th.id, branch_leaf_entry_id = "b1", cutoff_entry_id = "missing-cutoff" },
        { thread_id = th.id, branch_leaf_entry_id = "b2" },
      }

      local preview, preview_err = merge.prepare_preview({
        source_refs = bad_refs,
        silent = true,
        skip_pi_summary = true,
      })
      assert(preview == nil)
      assert(type(preview_err) == "string" and preview_err:find("missing-cutoff", 1, true))

      local merged, merge_err = merge.merge_threads({
        source_refs = bad_refs,
        silent = true,
        skip_pi_summary = true,
        open_tab = false,
      })
      assert(merged == nil)
      assert(type(merge_err) == "string" and merge_err:find("missing-cutoff", 1, true))

      local edited_merged, edited_err = merge.merge_threads({
        source_refs = bad_refs,
        summary_text = "Manual edited summary",
        silent = true,
        open_tab = false,
      })
      assert(edited_merged == nil)
      assert(type(edited_err) == "string" and edited_err:find("missing-cutoff", 1, true))
    end)
  end
)

test(
  "wizard Step 1 keeps attachments independent per MergeSourceRef on same-thread branches",
  function()
    with_workspace("per-ref-attachments", function(ws)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local sf = write_session_jsonl(ws.root .. "/.pide/sessions/per_ref_att.jsonl", {
        type = "session",
        version = 3,
        id = "per-ref-att",
      }, {
        msg_entry("r1", nil, "user", "shared root"),
        msg_entry("b1", "r1", "assistant", "branch one"),
        msg_entry("b2", "r1", "assistant", "branch two"),
      })

      local th = assert(thread.create({
        ws_id = ws.id,
        title = "BranchAtt",
        session_file = sf,
        leaf_entry_id = "b1",
      }))

      local wiz = assert(merge.open_wizard({
        preselect_refs = {
          {
            thread_id = th.id,
            branch_leaf_entry_id = "b1",
            attachments = { { kind = "decision", note = "Decision A for b1" } },
          },
          {
            thread_id = th.id,
            branch_leaf_entry_id = "b2",
            attachments = { { kind = "decision", note = "Decision B for b2" } },
          },
        },
        silent = true,
        skip_pi_summary = true,
      }))

      -- Expand thread, focus Branch b1, add an artifact attachment to b1 only via `a`.
      vim.api.nvim_feedkeys("oj", "x", false)
      vim.api.nvim_feedkeys("ajjj\r", "x", false)
      vim.api.nvim_buf_set_lines(wiz.picker.buf, 0, -1, false, { "notes/b1_only.md" })
      wiz.picker.submit()

      vim.api.nvim_feedkeys("\r", "x", false)
      assert(wiz.step == 2)
      assert(#wiz.validation.source_refs == 2)

      local by_leaf = {}
      for _, ref in ipairs(wiz.validation.source_refs) do
        by_leaf[ref.branch_leaf_entry_id] = ref.attachments
      end
      assert(#by_leaf.b1 == 2)
      assert(#by_leaf.b2 == 1)

      local b1_notes, b1_paths = {}, {}
      for _, att in ipairs(by_leaf.b1) do
        if att.note then
          b1_notes[att.note] = true
        end
        if att.path then
          b1_paths[att.path] = true
        end
      end
      assert(b1_notes["Decision A for b1"])
      assert(b1_paths["notes/b1_only.md"])
      assert(not b1_notes["Decision B for b2"])

      assert(by_leaf.b2[1].kind == "decision")
      assert(by_leaf.b2[1].note == "Decision B for b2")

      vim.api.nvim_feedkeys("q", "x", false)
    end)
  end
)

test("wizard Step 1 inline attachment toggle attaches to selected non-default branch b2", function()
  with_workspace("non-default-branch-inline-att", function(ws)
    local merge = require("pide.merge")
    local thread = require("pide.thread")

    local sf = write_session_jsonl(ws.root .. "/.pide/sessions/non_default_att.jsonl", {
      type = "session",
      version = 3,
      id = "non-default-att",
    }, {
      msg_entry("r1", nil, "user", "shared root"),
      msg_entry("b1", "r1", "assistant", "default branch one"),
      msg_entry("b2", "r1", "assistant", "non-default branch two"),
    })

    assert(thread.create({
      ws_id = ws.id,
      title = "BranchedSource",
      session_file = sf,
      leaf_entry_id = "b1",
    }))
    assert(thread.create({ ws_id = ws.id, title = "PeerSource" }))

    vim.fn.mkdir(ws.root .. "/.pide/artifacts", "p")
    vim.fn.writefile({ "branch b2 trace" }, ws.root .. "/.pide/artifacts/b2-trace.log")

    local wiz = assert(merge.open_wizard({ silent = true, skip_pi_summary = true }))

    -- Expand BranchedSource, select non-default Branch b2, then toggle inline attachment.
    vim.api.nvim_feedkeys("ojj j ", "x", false)
    local step1_text = helpers.buf_text(wiz.frame.buf)
    assert(step1_text:find("[x] [artifact] .pide/artifacts/b2-trace.log", 1, true))
    assert(step1_text:find("[x] Branch b2 (depth 2, 1 att)", 1, true))
    assert(step1_text:find("[ ] Branch b1 (depth 2)", 1, true))

    -- Select PeerSource and advance to Step 2.
    vim.api.nvim_feedkeys("j \r", "x", false)
    assert(wiz.step == 2)

    local b2_ref = nil
    for _, ref in ipairs(wiz.validation.source_refs) do
      if ref.branch_leaf_entry_id == "b2" then
        b2_ref = ref
      end
    end
    assert(b2_ref ~= nil)
    assert(#b2_ref.attachments == 1)
    assert(b2_ref.attachments[1].kind == "artifact")
    assert(b2_ref.attachments[1].path == ".pide/artifacts/b2-trace.log")

    local step2_text = helpers.buf_text(wiz.frame.buf)
    assert(step2_text:find(".pide/artifacts/b2-trace.log", 1, true))

    vim.api.nvim_feedkeys("q", "x", false)
  end)
end)

test(
  "wizard Step 1 c on custom cutoff row updates/clears cutoff and normalizes artifact paths",
  function()
    with_workspace("custom-cutoff-edit-clear", function(ws)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local sf = write_session_jsonl(ws.root .. "/.pide/sessions/custom_cut.jsonl", {
        type = "session",
        version = 3,
        id = "custom-cut",
      }, {
        msg_entry("e1", nil, "user", "root prompt"),
        msg_entry("e2", "e1", "assistant", "mid reply"),
        msg_entry("b1a", "e2", "user", "later prompt"),
        msg_entry("b1b", "b1a", "assistant", "leaf reply"),
      })

      local th = assert(thread.create({
        ws_id = ws.id,
        title = "CutoffTarget",
        session_file = sf,
        leaf_entry_id = "b1b",
      }))

      local wiz = assert(merge.open_wizard({ silent = true, skip_pi_summary = true }))

      -- Expand thread, select Branch b1b, and add custom Cutoff @e2 via C.
      vim.api.nvim_feedkeys("oj Cj\r", "x", false)
      assert(helpers.buf_text(wiz.frame.buf):find("Cutoff @e2", 1, true))

      -- Add custom artifact with an absolute workspace path; verify normalization to relative path.
      vim.api.nvim_feedkeys("aj\r", "x", false)
      vim.api.nvim_buf_set_lines(wiz.picker.buf, 0, -1, false, { ws.root .. "/notes/cut.log" })
      wiz.picker.submit()
      local with_att = helpers.buf_text(wiz.frame.buf)
      assert(with_att:find("Cutoff @e2 (branch b1b, 1 att)", 1, true))
      assert(with_att:find("[artifact] notes/cut.log", 1, true))
      assert(not with_att:find(ws.root .. "/notes/cut.log", 1, true))

      -- Press c on Cutoff @e2: picker highlights e2 as current, selecting b1a updates the cutoff.
      vim.api.nvim_feedkeys("c", "x", false)
      local picker_text = helpers.buf_text(assert(wiz.picker).buf)
      assert(picker_text:find("mid reply *", 1, true))
      assert(not picker_text:find("(remove cutoff source) *", 1, true))
      vim.api.nvim_feedkeys("jjj\r", "x", false)

      local updated = helpers.buf_text(wiz.frame.buf)
      assert(updated:find("Cutoff @b1a (branch b1b, 1 att)", 1, true))
      assert(not updated:find("Cutoff @e2", 1, true))
      assert(updated:find("[x] Branch b1b (depth 4)", 1, true))

      -- Advance to Step 2 and confirm migrated ref + normalized attachment without mutating branch.
      vim.api.nvim_feedkeys("\r", "x", false)
      assert(wiz.step == 2 and #wiz.validation.source_refs == 2)
      local full_ref, cut_ref
      for _, ref in ipairs(wiz.validation.source_refs) do
        if ref.cutoff_entry_id == nil then
          full_ref = ref
        elseif ref.cutoff_entry_id == "b1a" then
          cut_ref = ref
        end
      end
      assert(full_ref ~= nil and #full_ref.attachments == 0)
      assert(cut_ref ~= nil and #cut_ref.attachments == 1)
      assert(cut_ref.attachments[1].path == "notes/cut.log")

      -- Return to Step 1, focus Cutoff @b1a, and clear it via c -> (remove cutoff source).
      vim.api.nvim_feedkeys("bjj", "x", false)
      local cur_row = vim.api.nvim_win_get_cursor(wiz.frame.win)[1]
      local cut_key = wiz.row_meta[cur_row].ref.key
      vim.api.nvim_feedkeys("c\r", "x", false)

      local cleared = helpers.buf_text(wiz.frame.buf)
      assert(not cleared:find("Cutoff @b1a", 1, true))
      assert(cleared:find("[x] Branch b1b (depth 4)", 1, true))
      assert(wiz.selected_refs[cut_key] == nil)
      assert(wiz.selected_attachments[cut_key] == nil)
      assert(#wiz.custom_cutoffs[th.id] == 0)

      vim.api.nvim_feedkeys("q", "x", false)
    end)
  end
)

test(
  "common-prefix merge physically forks primary lineage once without forking secondary groups",
  function()
    with_workspace("common-prefix-physical-fork", function(ws_src, repo)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local ws_target = assert(workspace.create_managed({
        source_root = repo,
        name = "cp-target",
        base_ref = "HEAD",
        silent = true,
      }))
      assert(ws_target.project_id == ws_src.project_id and ws_target.id ~= ws_src.id)

      local p_a = write_session_jsonl(ws_src.root .. "/.pide/sessions/cp_pa.jsonl", {
        type = "session",
        version = 3,
        id = "cp-pa",
        cwd = ws_src.root,
      }, {
        msg_entry("p1", nil, "user", "shared root prompt"),
        msg_entry("p2", "p1", "assistant", "shared architecture baseline"),
        msg_entry("p3", "p2", "user", "compare caching options"),
        msg_entry("pa1", "p3", "assistant", "Use Redis cache in cache.lua:10"),
      })
      local p_b = write_session_jsonl(ws_src.root .. "/.pide/sessions/cp_pb.jsonl", {
        type = "session",
        version = 3,
        id = "cp-pb",
        cwd = ws_src.root,
        parentSession = p_a,
      }, {
        msg_entry("p1", nil, "user", "shared root prompt"),
        msg_entry("p2", "p1", "assistant", "shared architecture baseline"),
        msg_entry("p3", "p2", "user", "compare caching options"),
        msg_entry("pb1", "p3", "assistant", "Avoid Redis; use LRU cache in cache.lua:10"),
      })
      local s_a = write_session_jsonl(ws_src.root .. "/.pide/sessions/cp_sa.jsonl", {
        type = "session",
        version = 3,
        id = "cp-sa",
        cwd = ws_src.root,
      }, {
        msg_entry("s1", nil, "user", "secondary root"),
        msg_entry("s2", "s1", "assistant", "secondary shared"),
        msg_entry("sa1", "s2", "assistant", "Secondary branch A"),
      })
      local s_b = write_session_jsonl(ws_src.root .. "/.pide/sessions/cp_sb.jsonl", {
        type = "session",
        version = 3,
        id = "cp-sb",
        cwd = ws_src.root,
        parentSession = s_a,
      }, {
        msg_entry("s1", nil, "user", "secondary root"),
        msg_entry("s2", "s1", "assistant", "secondary shared"),
        msg_entry("sb1", "s2", "assistant", "Secondary branch B"),
      })
      local u_only = write_session_jsonl(ws_src.root .. "/.pide/sessions/cp_solo.jsonl", {
        type = "session",
        version = 3,
        id = "cp-solo",
        cwd = ws_src.root,
      }, {
        msg_entry("u1", nil, "assistant", "Unrelated handoff telemetry note"),
      })

      local tpa = assert(thread.create({ ws_id = ws_src.id, title = "PrimA", session_file = p_a }))
      local tpb = assert(thread.create({ ws_id = ws_src.id, title = "PrimB", session_file = p_b }))
      local tsa = assert(thread.create({ ws_id = ws_src.id, title = "SecA", session_file = s_a }))
      local tsb = assert(thread.create({ ws_id = ws_src.id, title = "SecB", session_file = s_b }))
      local tu =
        assert(thread.create({ ws_id = ws_src.id, title = "SoloU", session_file = u_only }))

      local src_sessions_before = list_dir_sorted(ws_src.root .. "/.pide/sessions")
      local tgt_sessions_before = list_dir_sorted(ws_target.root .. "/.pide/sessions")

      local child, err, info = merge.merge_threads({
        source_ids = { tpa.id, tpb.id, tsa.id, tsb.id, tu.id },
        target_ws_id = ws_target.id,
        provider = "anthropic",
        model = "claude-opus-4-5",
        thinking = "high",
        skip_pi_summary = true,
        open_tab = false,
      })
      assert(child ~= nil, tostring(err))
      assert(info ~= nil and info.merge_record ~= nil)

      assert(vim.deep_equal(src_sessions_before, list_dir_sorted(ws_src.root .. "/.pide/sessions")))
      local tgt_sessions_after = list_dir_sorted(ws_target.root .. "/.pide/sessions")
      assert(#tgt_sessions_after == #tgt_sessions_before + 1)

      local parsed = assert(merge.parse_session_lineage(child.session_file))
      assert(parsed.cwd == ws_target.root)
      assert(parsed.parent_session == p_a)
      assert(vim.deep_equal(entry_ids_of(parsed.non_label_entries), { "p1", "p2", "p3" }))
      assert(parsed.by_id["pa1"] == nil and parsed.by_id["pb1"] == nil)
      assert(parsed.by_id["s1"] == nil and parsed.by_id["s2"] == nil)
      assert(parsed.by_id["sa1"] == nil and parsed.by_id["sb1"] == nil)
      assert(parsed.by_id["u1"] == nil)

      assert(child.ws_id == ws_target.id and child.target_workspace_id == ws_target.id)
      assert(child.origin == "merge" and child.strategy == "common_prefix_fork")
      assert(child.status == "idle" and child.handoff_injected == false)
      assert(child.parent_id == tpa.id and child.fork_entry_id == "p3")
      assert(vim.deep_equal(child.parent_ids, { tpa.id, tpb.id, tsa.id, tsb.id, tu.id }))
      assert(
        #child.entry_lineage == 1
          and child.entry_lineage[1].thread_id == tpa.id
          and child.entry_lineage[1].entry_id == "p3"
      )
      local rec = child.merge_record
      assert(rec.strategy == "common_prefix_fork" and rec.landing_mode == "physical_fork")
      assert(rec.primary_group_id == "lineage-1")
      assert(rec.physical_fork_from.thread_id == tpa.id and rec.physical_fork_from.entry_id == "p3")
      assert(vim.deep_equal(rec.physical_fork_from.prefix_range.entry_ids, { "p1", "p2", "p3" }))
      assert(rec.group_strategies["lineage-1"] == "common_prefix_fork")
      assert(rec.group_strategies["lineage-2"] == "structured_reference")
      assert(rec.group_strategies["lineage-3"] == "handoff")
      assert(#rec.groups == 3)
      assert(
        rec.groups[1].id == "lineage-1"
          and rec.groups[1].strategy == "common_prefix_fork"
          and vim.deep_equal(rec.groups[1].included.common_prefix.entry_ids, { "p1", "p2", "p3" })
          and rec.groups[1].included.referenced_prefix == nil
          and #rec.groups[1].excluded.deduplicated_prefixes == 1
      )
      assert(
        rec.groups[2].id == "lineage-2"
          and rec.groups[2].strategy == "structured_reference"
          and rec.groups[2].included.common_prefix == nil
          and vim.deep_equal(rec.groups[2].included.referenced_prefix.entry_ids, { "s1", "s2" })
          and #rec.groups[2].excluded.deduplicated_prefixes == 1
      )
      assert(
        rec.groups[3].id == "lineage-3"
          and rec.groups[3].strategy == "handoff"
          and rec.groups[3].common_prefix == nil
          and #rec.groups[3].included.suffix_ranges == 1
      )
    end)
  end
)

test("wizard Step 3 lands common-prefix merge via physical fork", function()
  with_workspace("common-prefix-wizard", function(ws)
    local merge = require("pide.merge")
    local thread = require("pide.thread")

    local p_a = write_session_jsonl(ws.root .. "/.pide/sessions/wiz_pa.jsonl", {
      type = "session",
      version = 3,
      id = "wiz-pa",
      cwd = ws.root,
    }, {
      msg_entry("p1", nil, "user", "shared root prompt"),
      msg_entry("p2", "p1", "assistant", "shared baseline"),
      msg_entry("p3", "p2", "user", "compare caching"),
      msg_entry("pa1", "p3", "assistant", "Use Redis"),
    })
    local p_b = write_session_jsonl(ws.root .. "/.pide/sessions/wiz_pb.jsonl", {
      type = "session",
      version = 3,
      id = "wiz-pb",
      cwd = ws.root,
      parentSession = p_a,
    }, {
      msg_entry("p1", nil, "user", "shared root prompt"),
      msg_entry("p2", "p1", "assistant", "shared baseline"),
      msg_entry("p3", "p2", "user", "compare caching"),
      msg_entry("pb1", "p3", "assistant", "Use LRU"),
    })

    local tpa = assert(thread.create({ ws_id = ws.id, title = "WizA", session_file = p_a }))
    local tpb = assert(thread.create({ ws_id = ws.id, title = "WizB", session_file = p_b }))

    local wiz = assert(merge.open_wizard({
      preselect_ids = { tpa.id, tpb.id },
      silent = true,
      skip_pi_summary = true,
    }))
    vim.api.nvim_feedkeys("\r\r\r", "x", false)
    local wiz_child = assert(wiz.created_thread)
    assert(wiz_child.strategy == "common_prefix_fork")
    assert(wiz_child.merge_record.landing_mode == "physical_fork")
    local wiz_parsed = assert(merge.parse_session_lineage(wiz_child.session_file))
    assert(vim.deep_equal(entry_ids_of(wiz_parsed.non_label_entries), { "p1", "p2", "p3" }))
  end)
end)

test("physically forked common-prefix merge injects handoff context on first turn", function()
  with_workspace("common-prefix-first-turn", function(ws)
    local merge = require("pide.merge")
    local thread = require("pide.thread")

    local p_a = write_session_jsonl(ws.root .. "/.pide/sessions/ft_pa.jsonl", {
      type = "session",
      version = 3,
      id = "ft-pa",
      cwd = ws.root,
    }, {
      msg_entry("p1", nil, "user", "shared prompt"),
      msg_entry("p2", "p1", "assistant", "shared baseline"),
      msg_entry("pa1", "p2", "assistant", "Option A"),
    })
    local p_b = write_session_jsonl(ws.root .. "/.pide/sessions/ft_pb.jsonl", {
      type = "session",
      version = 3,
      id = "ft-pb",
      cwd = ws.root,
      parentSession = p_a,
    }, {
      msg_entry("p1", nil, "user", "shared prompt"),
      msg_entry("p2", "p1", "assistant", "shared baseline"),
      msg_entry("pb1", "p2", "assistant", "Option B"),
    })

    local tpa = assert(thread.create({ ws_id = ws.id, title = "TurnA", session_file = p_a }))
    local tpb = assert(thread.create({ ws_id = ws.id, title = "TurnB", session_file = p_b }))

    local child, err = merge.merge_threads({
      source_ids = { tpa.id, tpb.id },
      skip_pi_summary = true,
      open_tab = false,
    })
    assert(child ~= nil, tostring(err))
    assert(child.strategy == "common_prefix_fork" and child.handoff_injected == false)

    assert(thread.send(child.id, "Proceed with chosen cache"))
    wait_idle(child, 4)
    assert(child.handoff_injected == true)
  end)
end)

test(
  "common-prefix merge falls back to fresh_handoff when physical fork fails on anchors",
  function()
    with_workspace("common-prefix-fallback-handoff", function(ws)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local p_a = write_session_jsonl(ws.root .. "/.pide/sessions/fb_pa.jsonl", {
        type = "session",
        version = 3,
        id = "fb-pa",
        cwd = ws.root,
      }, {
        msg_entry("p1", nil, "user", "shared prompt"),
        msg_entry("p2", "p1", "assistant", "shared baseline"),
        msg_entry("pa1", "p2", "assistant", "Option A"),
      })
      local p_b = write_session_jsonl(ws.root .. "/.pide/sessions/fb_pb.jsonl", {
        type = "session",
        version = 3,
        id = "fb-pb",
        cwd = ws.root,
        parentSession = p_a,
      }, {
        msg_entry("p1", nil, "user", "shared prompt"),
        msg_entry("p2", "p1", "assistant", "shared baseline"),
        msg_entry("pb1", "p2", "assistant", "Option B"),
      })

      local tpa = assert(thread.create({ ws_id = ws.id, title = "FallbackA", session_file = p_a }))
      local tpb = assert(thread.create({ ws_id = ws.id, title = "FallbackB", session_file = p_b }))
      local analysis = assert(merge.analyze_lineage({ tpa.id, tpb.id }))

      -- Break both anchor sessions after lineage analysis so thread.fork fails on every anchor.
      write_session_jsonl(p_a, { type = "session", version = 3, id = "fb-pa", cwd = ws.root }, {})
      write_session_jsonl(p_b, { type = "session", version = 3, id = "fb-pb", cwd = ws.root }, {
        msg_entry("p2", "missing-parent", "assistant", "broken chain"),
      })

      local sessions_before = list_dir_sorted(ws.root .. "/.pide/sessions")
      local child, err, info = merge.merge_threads({
        source_ids = { tpa.id, tpb.id },
        lineage_analysis = analysis,
        skip_pi_summary = true,
        open_tab = false,
      })
      assert(child ~= nil, tostring(err))
      assert(info ~= nil and info.merge_record ~= nil)
      assert(vim.deep_equal(list_dir_sorted(ws.root .. "/.pide/sessions"), sessions_before))

      assert(child.strategy == "handoff" and child.session_file == nil)
      assert(child.parent_id == nil and child.fork_entry_id == nil)
      assert(vim.deep_equal(child.parent_ids, { tpa.id, tpb.id }))

      local rec = child.merge_record
      assert(rec.strategy == "handoff" and rec.landing_mode == "fresh_handoff")
      assert(rec.physical_fork_from == nil)
      assert(rec.fallback_reason == "broken parentId chain: missing entry missing-parent")
      assert(rec.group_strategies["lineage-1"] == "structured_reference")
      assert(rec.included.common_prefix == nil)
      assert(
        #rec.included.referenced_prefixes == 1
          and vim.deep_equal(rec.included.referenced_prefixes[1].entry_ids, { "p1", "p2" })
      )
      assert(
        rec.groups[1].strategy == "structured_reference"
          and rec.groups[1].included.common_prefix == nil
          and vim.deep_equal(rec.groups[1].included.referenced_prefix.entry_ids, { "p1", "p2" })
      )
    end)
  end
)

test(
  "merge_record persists complete audit fields across threads.json restart for fork and handoff",
  function()
    with_workspace("merge-record-persist", function(ws, repo)
      local comments = require("pide.comments")
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local sf = write_session_jsonl(ws.root .. "/.pide/sessions/audit_branches.jsonl", {
        type = "session",
        version = 3,
        id = "audit-branches",
        cwd = ws.root,
      }, {
        msg_entry("e1", nil, "user", "shared audit prompt"),
        msg_entry("e2", "e1", "assistant", "shared audit baseline"),
        msg_entry("b1a", "e2", "assistant", "Use Redis cache in cache.lua:14"),
        msg_entry("b1b", "b1a", "assistant", "Post-cutoff speculative note"),
        msg_entry("b2a", "e2", "assistant", "Avoid Redis; use LRU cache in cache.lua:14"),
        msg_entry("b3a", "e2", "assistant", "Unselected third branch"),
      })

      local th = assert(thread.create({
        ws_id = ws.id,
        title = "AuditSource",
        session_file = sf,
        leaf_entry_id = "b1b",
      }))
      local u1 = assert(thread.create({ ws_id = ws.id, title = "PlainA" }))
      local u2 = assert(thread.create({ ws_id = ws.id, title = "PlainB" }))

      local c_open = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 1,
        end_line = 2,
        text = "Keep retry backoff bounded",
        target_thread_id = th.id,
      }))
      local c_closed = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 4,
        end_line = 4,
        text = "Already fixed",
      }))
      assert(comments.mark_sent(c_closed.id, { target_thread_id = th.id }, ws.id))
      assert(comments.set_resolved(c_closed.id, ws.id))

      local forked_merge, err1 = merge.merge_threads({
        source_refs = {
          {
            thread_id = th.id,
            branch_leaf_entry_id = "b1b",
            cutoff_entry_id = "b1a",
            attachments = {
              { kind = "plan", id = "p1", path = ".pide/plans/cache.md", revision = "2" },
              { kind = "artifact", path = "notes/bench.log" },
            },
          },
          {
            thread_id = th.id,
            branch_leaf_entry_id = "b2a",
            attachments = {
              { kind = "decision", note = "Keep offline JSONL truncation" },
            },
          },
        },
        title = "AuditForkMerged",
        provider = "anthropic",
        model = "claude-opus-4-5",
        thinking = "high",
        assumptions = { "Verify TTL defaults before rollout" },
        skip_pi_summary = true,
        open_tab = false,
      })
      assert(forked_merge ~= nil, tostring(err1))

      local handoff_merge, err2 = merge.merge_threads({
        source_ids = { u1.id, u2.id },
        title = "AuditHandoffMerged",
        skip_pi_summary = true,
        open_tab = false,
      })
      assert(handoff_merge ~= nil, tostring(err2))

      local forked_id = forked_merge.id
      local handoff_id = handoff_merge.id

      workspace.close_all_stores()
      helpers.reset_all_modules()
      pide.setup({
        agent = { command = { helpers.PYTHON, "-u", MOCK_PI } },
      })

      local ws_reopened = assert(workspace.open_default(repo, { silent = true }))
      assert(thread.restore_workspace(ws_reopened))

      local m = assert(thread.get(forked_id))
      assert(m.parent_id == th.id and m.fork_entry_id == "e2")
      assert(vim.deep_equal(m.parent_ids, { th.id }))
      assert(#m.entry_lineage == 1 and m.entry_lineage[1].entry_id == "e2")

      local r = assert(m.merge_record)
      assert(r.strategy == "common_prefix_fork" and r.landing_mode == "physical_fork")
      assert(r.primary_group_id == "lineage-1")
      assert(r.physical_fork_from.thread_id == th.id and r.physical_fork_from.entry_id == "e2")
      assert(vim.deep_equal(r.physical_fork_from.prefix_range.entry_ids, { "e1", "e2" }))
      assert(r.group_strategies["lineage-1"] == "common_prefix_fork")

      assert(#r.sources == 2)
      assert(
        r.sources[1].thread_id == th.id
          and r.sources[1].workspace_id == ws.id
          and r.sources[1].session_file == sf
          and r.sources[1].branch_leaf_id == "b1b"
          and r.sources[1].cutoff_entry_id == "b1a"
          and r.sources[1].group_id == "lineage-1"
          and r.sources[1].group_role == "primary"
          and r.sources[1].strategy == "common_prefix_fork"
      )
      assert(r.sources[2].branch_leaf_id == "b2a" and r.sources[2].cutoff_entry_id == nil)

      assert(vim.deep_equal(r.included.common_prefix.entry_ids, { "e1", "e2" }))
      assert(#r.included.suffix_ranges == 2)
      assert(vim.deep_equal(r.included.suffix_ranges[1].entry_ids, { "b1a" }))
      assert(vim.deep_equal(r.included.suffix_ranges[2].entry_ids, { "b2a" }))
      assert(#r.included.attachments == 3)
      for _, att in ipairs(r.included.attachments) do
        assert(att.group_id == "lineage-1")
      end
      assert(vim.tbl_contains(r.included.unresolved_comment_ids, c_open.id))

      assert(#r.excluded.deduplicated_prefixes == 1)
      assert(r.excluded.deduplicated_prefixes[1].duplicate_copies_skipped == 1)
      assert(#r.excluded.truncated_entries == 1)
      assert(r.excluded.truncated_entries[1].group_id == "lineage-1")
      assert(vim.deep_equal(r.excluded.truncated_entries[1].entry_ids, { "b1b" }))
      local saw_unselected_b3, saw_closed_comment = false, false
      for _, ex in ipairs(r.excluded.excluded_items) do
        assert(ex.group_id == "lineage-1")
        if ex.kind == "unselected_branch" and ex.branch_leaf_id == "b3a" then
          saw_unselected_b3 = true
        elseif ex.kind == "closed_comment" and ex.id == c_closed.id then
          saw_closed_comment = true
        end
      end
      assert(saw_unselected_b3 and saw_closed_comment)

      assert(#r.groups == 1 and r.groups[1].id == "lineage-1")
      assert(#r.groups[1].included.attachments == 3)
      assert(vim.tbl_contains(r.groups[1].included.unresolved_comment_ids, c_open.id))
      assert(#r.groups[1].excluded.truncated_entries == 1)
      assert(#r.groups[1].excluded.excluded_items == 2)

      assert(
        #r.unresolved_conflicts == 1 and r.unresolved_conflicts[1].status == "pending_decision"
      )
      assert(vim.tbl_contains(r.assumptions, "Verify TTL defaults before rollout"))
      assert(vim.tbl_contains(r.evidence_paths, "cache.lua:14"))
      assert(vim.tbl_contains(r.evidence_paths, ".pide/plans/cache.md"))
      assert(vim.tbl_contains(r.evidence_paths, "notes/bench.log"))
      for _, p in ipairs(r.evidence_paths) do
        assert(not p:find(ws.root, 1, true), "evidence_paths must be workspace-relative: " .. p)
      end

      assert(r.target_workspace_id == ws.id)
      assert(r.backend == "pi" and r.provider == "anthropic")
      assert(r.model == "claude-opus-4-5" and r.thinking == "high")

      local mh = assert(thread.get(handoff_id))
      assert(mh.strategy == "handoff" and mh.merge_record ~= nil)
      assert(mh.merge_record.strategy == "handoff")
      assert(mh.merge_record.landing_mode == "fresh_handoff")
      assert(mh.merge_record.primary_group_id == nil and mh.merge_record.physical_fork_from == nil)
      assert(mh.merge_record.target_workspace_id == ws.id and mh.merge_record.backend == "pi")
    end)
  end
)

test(
  "common-prefix physical fork preserves source JSONL files, Thread state, and git working trees",
  function()
    with_workspace("common-prefix-immutable", function(ws_a, repo)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local ws_b = assert(workspace.create_managed({
        source_root = repo,
        name = "cp-imm-b",
        base_ref = "HEAD",
        silent = true,
      }))

      vim.fn.writefile({ "local dirty_a = 1" }, ws_a.root .. "/dirty_a.lua")
      vim.fn.writefile({ "local dirty_b = 2" }, ws_b.root .. "/dirty_b.lua")

      local fa = write_session_jsonl(ws_a.root .. "/.pide/sessions/imm_a.jsonl", {
        type = "session",
        version = 3,
        id = "imm-a",
        cwd = ws_a.root,
      }, {
        msg_entry("e1", nil, "user", "shared root"),
        msg_entry("e2", "e1", "assistant", "shared reply"),
        msg_entry("a1", "e2", "assistant", "branch A"),
      })
      local fb = write_session_jsonl(ws_b.root .. "/.pide/sessions/imm_b.jsonl", {
        type = "session",
        version = 3,
        id = "imm-b",
        cwd = ws_b.root,
        parentSession = fa,
      }, {
        msg_entry("e1", nil, "user", "shared root"),
        msg_entry("e2", "e1", "assistant", "shared reply"),
        msg_entry("b1", "e2", "assistant", "branch B"),
      })

      local sa = assert(thread.create({
        ws_id = ws_a.id,
        title = "ImmA",
        session_file = fa,
        leaf_entry_id = "a1",
        composer_draft = "draft A",
        messages = { { role = "user", text = "shared root", entry_id = "e1" } },
      }))
      assert(thread.set_plan(sa.id, {
        goal = "Keep source plan",
        items = { { id = "p1", title = "Step A", status = "pending", blocked_by = {} } },
        loose = {},
      }))
      local sb = assert(thread.create({
        ws_id = ws_b.id,
        title = "ImmB",
        session_file = fb,
        leaf_entry_id = "b1",
        composer_draft = "draft B",
        messages = { { role = "user", text = "shared root", entry_id = "e1" } },
      }))

      local snap = {
        fa_disk = read_file(fa),
        fb_disk = read_file(fb),
        sa_msgs = vim.deepcopy(sa.messages),
        sb_msgs = vim.deepcopy(sb.messages),
        sa_draft = sa.composer_draft,
        sb_draft = sb.composer_draft,
        sa_plan = vim.deepcopy(sa.plan),
        a_sessions = list_dir_sorted(ws_a.root .. "/.pide/sessions"),
        b_sessions = list_dir_sorted(ws_b.root .. "/.pide/sessions"),
        a_status = git(ws_a.root, "status", "--porcelain"),
        b_status = git(ws_b.root, "status", "--porcelain"),
        a_head = git(ws_a.root, "rev-parse", "HEAD"),
        b_head = git(ws_b.root, "rev-parse", "HEAD"),
        a_dirty = read_file(ws_a.root .. "/dirty_a.lua"),
        b_dirty = read_file(ws_b.root .. "/dirty_b.lua"),
      }

      local merged, err = merge.merge_threads({
        source_ids = { sa.id, sb.id },
        create_managed = { name = "cp-imm-target", base_ref = "HEAD", silent = true },
        skip_pi_summary = true,
        open_tab = false,
      })
      assert(merged ~= nil, tostring(err))
      assert(merged.strategy == "common_prefix_fork" and merged.plan == nil)
      assert(merged.composer_draft == "")

      assert(read_file(fa) == snap.fa_disk)
      assert(read_file(fb) == snap.fb_disk)
      assert(vim.deep_equal(sa.messages, snap.sa_msgs))
      assert(vim.deep_equal(sb.messages, snap.sb_msgs))
      assert(sa.composer_draft == snap.sa_draft and sb.composer_draft == snap.sb_draft)
      assert(vim.deep_equal(sa.plan, snap.sa_plan))
      assert(vim.deep_equal(list_dir_sorted(ws_a.root .. "/.pide/sessions"), snap.a_sessions))
      assert(vim.deep_equal(list_dir_sorted(ws_b.root .. "/.pide/sessions"), snap.b_sessions))
      assert(git(ws_a.root, "status", "--porcelain") == snap.a_status)
      assert(git(ws_b.root, "status", "--porcelain") == snap.b_status)
      assert(git(ws_a.root, "rev-parse", "HEAD") == snap.a_head)
      assert(git(ws_b.root, "rev-parse", "HEAD") == snap.b_head)
      assert(read_file(ws_a.root .. "/dirty_a.lua") == snap.a_dirty)
      assert(read_file(ws_b.root .. "/dirty_b.lua") == snap.b_dirty)
    end)
  end
)

test(
  "common-prefix merge rejects cross-project sources and targets with zero side effects",
  function()
    with_env("common-prefix-cross-project", function(run_dir)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local repo_a = make_git_repo(run_dir, "repo-a")
      local repo_b = make_git_repo(run_dir, "repo-b")
      local ws_a = assert(workspace.open_default(repo_a, { silent = true }))
      local ws_b = assert(workspace.open_default(repo_b, { silent = true }))
      assert(ws_a.project_id ~= ws_b.project_id)

      local fa1 = write_session_jsonl(ws_a.root .. "/.pide/sessions/xp_a1.jsonl", {
        type = "session",
        version = 3,
        id = "xp-a1",
        cwd = ws_a.root,
      }, {
        msg_entry("e1", nil, "user", "shared"),
        msg_entry("e2", "e1", "assistant", "reply"),
        msg_entry("a1", "e2", "assistant", "branch A1"),
      })
      local fa2 = write_session_jsonl(ws_a.root .. "/.pide/sessions/xp_a2.jsonl", {
        type = "session",
        version = 3,
        id = "xp-a2",
        cwd = ws_a.root,
      }, {
        msg_entry("e1", nil, "user", "shared"),
        msg_entry("e2", "e1", "assistant", "reply"),
        msg_entry("a2", "e2", "assistant", "branch A2"),
      })
      local fb1 = write_session_jsonl(ws_b.root .. "/.pide/sessions/xp_b1.jsonl", {
        type = "session",
        version = 3,
        id = "xp-b1",
        cwd = ws_b.root,
      }, {
        msg_entry("e1", nil, "user", "shared"),
        msg_entry("e2", "e1", "assistant", "reply"),
        msg_entry("b1", "e2", "assistant", "branch B1"),
      })

      local ta1 = assert(thread.create({ ws_id = ws_a.id, title = "A1", session_file = fa1 }))
      local ta2 = assert(thread.create({ ws_id = ws_a.id, title = "A2", session_file = fa2 }))
      local tb1 = assert(thread.create({ ws_id = ws_b.id, title = "B1", session_file = fb1 }))

      local a_sessions_before = list_dir_sorted(ws_a.root .. "/.pide/sessions")
      local b_sessions_before = list_dir_sorted(ws_b.root .. "/.pide/sessions")

      local m1, err1 = merge.merge_threads({
        source_refs = { { thread_id = ta1.id }, { thread_id = tb1.id } },
        skip_pi_summary = true,
        open_tab = false,
      })
      assert(m1 == nil and err1 == merge.CROSS_PROJECT_ERR)

      local m2, err2 = merge.merge_threads({
        source_refs = { { thread_id = ta1.id }, { thread_id = ta2.id } },
        target_ws_id = ws_b.id,
        skip_pi_summary = true,
        open_tab = false,
      })
      assert(m2 == nil and err2 == merge.CROSS_PROJECT_ERR)

      local m3, err3 = merge.merge_threads({
        source_refs = { { thread_id = ta1.id }, { thread_id = ta2.id } },
        create_managed = { source_root = repo_b, name = "bad-cross-wt", silent = true },
        skip_pi_summary = true,
        open_tab = false,
      })
      assert(m3 == nil and err3 == merge.CROSS_PROJECT_ERR)

      assert(#thread.list(ws_a.id) == 2 and #thread.list(ws_b.id) == 1)
      assert(vim.deep_equal(list_dir_sorted(ws_a.root .. "/.pide/sessions"), a_sessions_before))
      assert(vim.deep_equal(list_dir_sorted(ws_b.root .. "/.pide/sessions"), b_sessions_before))
    end)
  end
)

test(
  "handoff_to_worktree stays pending before confirmation and fails on late prompt rejection",
  function()
    helpers.with_workspace({
      prefix = "merge-late-reject",
      external_temp = true,
      reply_rules = {
        command_faults = {
          prompt = {
            { action = "reject", delay_ms = 250, error = "late handoff deny" },
          },
        },
      },
    }, function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local wt_base = ctx.track_path(helpers.make_external_temp_dir("merge-late-reject-wt"))

      local src = assert(thread.create({ ws_id = ctx.ws.id, title = "LateRejectSrc" }))
      local res = assert(merge.handoff_to_worktree({
        source_thread_id = src.id,
        branch = "feat/late-reject-1",
        worktree_base = wt_base,
        start = true,
        initial_prompt = "execute handoff",
        ack_timeout_ms = 50,
        open = false,
        silent = true,
      }))
      assert(res.started == false and res.start_pending == true)
      assert(res.thread.handoff_injected ~= true)

      helpers.wait_for(function()
        return res.start_status == "rejected" and res.thread.status == "failed"
      end, 3000, "late prompt rejection must transition handoff thread to failed")
      assert(res.started == false and res.start_pending == false)
      assert(res.start_error:find("late handoff deny", 1, true))
      assert(res.thread.handoff_injected ~= true)
    end)
  end
)

test("menus.worktree_handoff notifies late prompt rejection reason", function()
  helpers.with_workspace({
    prefix = "merge-menu-late-reject",
    external_temp = true,
    reply_rules = {
      command_faults = {
        prompt = {
          { action = "reject", delay_ms = 250, error = "late menu handoff deny" },
        },
      },
    },
  }, function(ctx)
    local menus = require("pide.menus")
    local thread = require("pide.thread")
    local wt_base = ctx.track_path(helpers.make_external_temp_dir("merge-menu-late-reject-wt"))

    local src = assert(thread.create({ ws_id = ctx.ws.id, title = "MenuLateRejectSrc" }))
    local warnings = {}
    local orig_notify = vim.notify
    vim.notify = function(msg, level)
      if level == vim.log.levels.WARN then
        table.insert(warnings, tostring(msg))
      end
    end
    ctx.on_cleanup("restore vim.notify", function()
      vim.notify = orig_notify
    end)

    local m_res = assert(menus.worktree_handoff("feat/late-reject-2", {
      source_thread_id = src.id,
      worktree_base = wt_base,
      start = true,
      initial_prompt = "execute menu handoff",
      ack_timeout_ms = 50,
      open = false,
    }))
    assert(m_res.started == false and m_res.start_pending == true)
    helpers.wait_for(function()
      for _, w in ipairs(warnings) do
        if w:find("late menu handoff deny", 1, true) then
          return true
        end
      end
      return false
    end, 3000, "menus.worktree_handoff must notify late rejection reason")
    assert(m_res.started == false and m_res.thread.status == "failed")
  end)
end)

test("menus Steer action reports late steer rejection reason and drops rejected item", function()
  helpers.with_workspace({
    prefix = "merge-menu-steer-reject",
    reply_rules = {
      command_faults = {
        steer = {
          { action = "reject", delay_ms = 250, error = "late steer deny" },
        },
      },
    },
  }, function(ctx)
    local menus = require("pide.menus")
    local thread = require("pide.thread")
    local ui = require("pide.ui")

    local warnings = {}
    local orig_notify = vim.notify
    vim.notify = function(msg, level)
      if level == vim.log.levels.WARN then
        table.insert(warnings, tostring(msg))
      end
    end
    ctx.on_cleanup("restore vim.notify", function()
      vim.notify = orig_notify
    end)

    local live_th = assert(thread.create({ ws_id = ctx.ws.id, title = "MenuSteerReject" }))
    assert(ui.open_thread(live_th.id))
    assert(thread.send(live_th.id, "HOLD:steer-target"))
    helpers.wait_for(function()
      return live_th.status == "running"
    end, 2000, "steer target must be running")

    local items = menus.list_items({ thread_id = live_th.id, thread = live_th, ws_id = ctx.ws.id })
    local steer_idx = nil
    for i, item in ipairs(items) do
      if item.id == "steer" then
        steer_idx = i
        break
      end
    end
    assert(steer_idx ~= nil)

    local picker = assert(menus.open_more_menu(live_th.id))
    if steer_idx > 1 then
      picker.move(steer_idx - 1)
    end
    picker.confirm()

    local input_float = assert(ui.floats.active_floats()[1], "expected active steer input float")
    vim.api.nvim_buf_set_lines(input_float.buf, 0, -1, false, { "late steer instruction" })
    input_float.submit()

    helpers.wait_for(function()
      for _, w in ipairs(warnings) do
        if w:find("late steer deny", 1, true) then
          return true
        end
      end
      return false
    end, 3000, "menus Steer action must notify late rejection reason")
    assert(#live_th.queue.steering == 0)
    assert(thread.stop(live_th.id))
  end)
end)

test(
  "merge analyze_lineage matches thread lineage on cross-dir sessions and label chains",
  function()
    with_workspace("facade-parity-lineage", function(ws_a, repo_a, run_dir)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local ws_b = assert(workspace.create_managed({
        source_root = repo_a,
        name = "merge-sibling-wt",
        branch = "pide/merge-sibling-lineage",
        worktree_base = run_dir .. "/wt-base",
        silent = true,
      }))

      local ext_path = write_session_jsonl(run_dir .. "/ext-dir/shared_ext.jsonl", {
        type = "session",
        version = 3,
        id = "ext-shared-sid",
        cwd = run_dir,
      }, {
        msg_entry("r1", nil, "user", "shared root"),
        label_entry("l1", "r1", "r1", "initial"),
        msg_entry("r2", "l1", "assistant", "ext branch"),
        label_entry("l2", "r2", "r1", "updated"),
      })
      local ext_bytes = helpers.read_file(ext_path)

      local sibling_sid = "sibling-hdr-sid-99"
      local sibling_path = write_session_jsonl(ws_b.root .. "/.pide/sessions/nonmatching.jsonl", {
        type = "session",
        version = 3,
        id = sibling_sid,
        cwd = ws_b.root,
      }, {
        msg_entry("r1", nil, "user", "shared root"),
        msg_entry("r3", "r1", "assistant", "sibling branch"),
      })
      local sibling_bytes = helpers.read_file(sibling_path)

      local th_ext = assert(thread.create({
        ws_id = ws_a.id,
        title = "ExtSrc",
        session_file = ext_path,
      }))
      local th_sib = assert(thread.create({
        ws_id = ws_a.id,
        title = "SiblingSrc",
        backend_session_id = sibling_sid,
      }))

      local th_ext_trace = assert(thread.trace_session_path(ext_path))
      local th_sib_trace = assert(thread.trace_session_path(sibling_path))
      assert(vim.deep_equal(merge.trace_session_path(ext_path), th_ext_trace))

      local analysis = assert(merge.analyze_lineage({ th_ext.id, th_sib.id }))
      assert(analysis.sources[1].session_file == thread.resolve_session_file(th_ext.id))
      assert(analysis.sources[2].session_file == thread.resolve_session_file(th_sib.id))
      assert(vim.deep_equal(analysis.sources[1].entry_ids, th_ext_trace.entry_ids))
      assert(vim.deep_equal(analysis.sources[1].labels, th_ext_trace.labels))
      assert(vim.deep_equal(analysis.sources[2].entry_ids, th_sib_trace.entry_ids))
      assert(
        analysis.primary_lineage ~= nil and analysis.primary_lineage.common_ancestor_id == "r1"
      )
      assert(helpers.read_file(ext_path) == ext_bytes)
      assert(helpers.read_file(sibling_path) == sibling_bytes)
    end)
  end
)

test("merge analyze_lineage propagates thread lineage errors on broken parent and cycle", function()
  with_workspace("facade-parity-errors", function(ws)
    local merge = require("pide.merge")
    local thread = require("pide.thread")

    local missing_path = write_session_jsonl(ws.root .. "/.pide/sessions/missing.jsonl", {
      type = "session",
      version = 3,
      id = "sess-parity-missing",
      cwd = ws.root,
    }, {
      msg_entry("m1", "absent-root", "user", "orphan"),
      msg_entry("m2", "m1", "assistant", "leaf"),
    })
    local cycle_path = write_session_jsonl(ws.root .. "/.pide/sessions/cycle.jsonl", {
      type = "session",
      version = 3,
      id = "sess-parity-cycle",
      cwd = ws.root,
    }, {
      msg_entry("c1", "c2", "user", "cycle a"),
      msg_entry("c2", "c1", "assistant", "cycle b"),
    })

    local th_missing = assert(thread.create({
      ws_id = ws.id,
      title = "ParityMissing",
      session_file = missing_path,
    }))
    local th_cycle = assert(thread.create({
      ws_id = ws.id,
      title = "ParityCycle",
      session_file = cycle_path,
    }))
    local th_other = assert(thread.create({ ws_id = ws.id, title = "ParityOther" }))

    local _, th_m_err = thread.trace_session_path(missing_path, { cutoff_entry_id = "m2" })
    local am, am_err = merge.analyze_lineage({
      { thread_id = th_missing.id, cutoff_entry_id = "m2" },
      th_other.id,
    })
    assert(am == nil and am_err == th_m_err)

    local _, th_c_err = thread.trace_session_path(cycle_path, { cutoff_entry_id = "c2" })
    local ac, ac_err = merge.analyze_lineage({
      { thread_id = th_cycle.id, cutoff_entry_id = "c2" },
      th_other.id,
    })
    assert(ac == nil and ac_err == th_c_err)
  end)
end)

test(
  "merge target validators reject cross-project, unknown, and read_only targets consistently",
  function()
    with_env("merge-target-validation-parity", function(run_dir)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local repo_a = make_git_repo(run_dir, "repo-a")
      local repo_b = make_git_repo(run_dir, "repo-b")
      local ws_a = assert(workspace.open_default(repo_a, { silent = true }))
      local ws_b = assert(workspace.open_default(repo_b, { silent = true }))

      local ta1 = assert(thread.create({ ws_id = ws_a.id, title = "TA1" }))
      local ta2 = assert(thread.create({ ws_id = ws_a.id, title = "TA2" }))
      local ids = { ta1.id, ta2.id }

      local v_src, err_src = merge.validate_sources(ids, { target_ws_id = ws_b.id })
      local v_ref, err_ref = merge.validate_source_refs(ids, { target_ws_id = ws_b.id })
      local ok_tgt, err_tgt = merge.validate_target(ids, { target_ws_id = ws_b.id })
      local plan, err_plan = merge.plan_target(ids, { target_ws_id = ws_b.id })
      local res_ws, err_res = merge.resolve_target_workspace(ids, { target_ws_id = ws_b.id })

      assert(v_src == nil and err_src == merge.CROSS_PROJECT_ERR)
      assert(v_ref == nil and err_ref == merge.CROSS_PROJECT_ERR)
      assert(ok_tgt == false and err_tgt == merge.CROSS_PROJECT_ERR)
      assert(plan == nil and err_plan == merge.CROSS_PROJECT_ERR)
      assert(res_ws == nil and err_res == merge.CROSS_PROJECT_ERR)

      local u_src, u_err_src = merge.validate_sources(ids, { target_ws_id = "missing-ws" })
      local u_ref, u_err_ref = merge.validate_source_refs(ids, { target_ws_id = "missing-ws" })
      assert(u_src == nil and u_ref == nil and u_err_src == u_err_ref)

      ws_a.store.read_only = true
      local ro_src, ro_err_src = merge.validate_sources(ids, { target_ws_id = ws_a.id })
      local ro_ref, ro_err_ref = merge.validate_source_refs(ids, { target_ws_id = ws_a.id })
      ws_a.store.read_only = false
      assert(ro_src == nil and ro_err_src == merge.READ_ONLY_ERR)
      assert(ro_ref == nil and ro_err_ref == merge.READ_ONLY_ERR)
    end)
  end
)

test(
  "deleting a Thread preserves shared JSONL sessions, forked siblings, and Merge lineage",
  function()
    helpers.with_workspace({ prefix = "merge-delete-preserve" }, function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local parent = assert(thread.create({ ws_id = ctx.ws.id, title = "SharedRoot" }))
      assert(thread.send(parent.id, "root turn"))
      wait_idle(parent, 2)
      local shared_session = assert(parent.session_file)
      assert(vim.fn.filereadable(shared_session) == 1)

      local fork_a = assert(thread.fork(parent.id, { title = "BranchA" }))
      assert(thread.send(fork_a.id, "branch a turn"))
      wait_idle(fork_a, 4)

      local fork_b = assert(thread.fork(parent.id, { title = "BranchB" }))
      assert(thread.send(fork_b.id, "branch b turn"))
      wait_idle(fork_b, 4)
      local fork_b_session = assert(fork_b.session_file)

      local merged = assert(merge.merge_threads({
        source_ids = { fork_a.id, fork_b.id },
        title = "MergedBranches",
        open_tab = false,
      }))
      local merged_id = merged.id
      local sessions_before = list_dir_sorted(ctx.ws.root .. "/.pide/sessions")

      -- Delete parent and fork_a; JSONL files, fork_b, and merged lineage must survive.
      assert(thread.delete(parent.id))
      assert(thread.delete(fork_a.id))
      assert(thread.get(parent.id) == nil and thread.get(fork_a.id) == nil)
      assert(vim.fn.filereadable(shared_session) == 1, "shared ancestor JSONL must be preserved")
      assert(
        vim.deep_equal(list_dir_sorted(ctx.ws.root .. "/.pide/sessions"), sessions_before),
        "no session JSONL file may be deleted"
      )
      assert(thread.get(fork_b.id) ~= nil and thread.get(merged_id) ~= nil)
      assert(
        vim.tbl_contains(thread.get(merged_id).parent_ids or {}, fork_a.id),
        "merged Thread must preserve original parent_ids lineage"
      )

      -- Restart and verify surviving Threads and shared lineage remain intact.
      helpers.reset_all_modules()
      local ws2 = assert(workspace.open_default(ctx.repo, { silent = true }))
      assert(thread.restore_workspace(ws2))
      assert(thread.get(parent.id) == nil and thread.get(fork_a.id) == nil)
      local restored_b = assert(thread.get(fork_b.id))
      local restored_m = assert(thread.get(merged_id))
      assert(restored_b.parent_id == parent.id)
      assert(restored_b.session_file == fork_b_session)
      assert(vim.fn.filereadable(shared_session) == 1)
      assert(vim.fn.filereadable(fork_b_session) == 1)
      assert(vim.tbl_contains(restored_m.parent_ids or {}, fork_a.id))
    end)
  end
)

test("merge.validate_target rejects archived target workspaces via workspace.resolve", function()
  helpers.with_workspace({ prefix = "merge-archived-target" }, function(ctx)
    local merge = require("pide.merge")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local th1 = assert(thread.create({ ws_id = ctx.ws.id, title = "Src1" }))
    local th2 = assert(thread.create({ ws_id = ctx.ws.id, title = "Src2" }))
    local wt = assert(workspace.create_managed({
      source_root = ctx.repo,
      branch = "feat/merge-archived-target",
      name = "ArchivedTarget",
      worktree_base = ctx.run_dir .. "/worktrees",
    }))
    assert(workspace.archive(wt.id))

    local ok, err = merge.validate_target({ th1.id, th2.id }, { target_ws_id = wt.id })
    assert(ok == false and tostring(err):find("archived", 1, true), tostring(err))
  end)
end)

for _, item in ipairs(tests) do
  local ok, err = pcall(item.fn)
  if not ok then
    io.stderr:write("FAIL: " .. item.name .. "\n" .. tostring(err) .. "\n")
    os.exit(1)
  end
  print("PASS: " .. item.name)
end

print(string.format("merge tests passed (%d/%d)", #tests, #tests))
