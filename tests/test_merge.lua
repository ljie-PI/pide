local pide = require("pide")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local uv = vim.uv
local suite = helpers.new_suite("merge")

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
    fn(ctx)
  end)
end

local function with_ws(prefix, fn)
  helpers.with_workspace({
    prefix = "merge-" .. (prefix or "case"),
    skip_git_cache_refresh = true,
  }, function(ctx)
    fn(ctx)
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

local function write_session_jsonl(path, header, entries)
  local lines = { vim.json.encode(header) }
  for _, entry in ipairs(entries) do
    table.insert(lines, vim.json.encode(entry))
  end
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  assert(vim.fn.writefile(lines, path) == 0, "failed to write session jsonl: " .. path)
  return path
end

local function msg_entry(id, parent_id, role, text)
  return {
    type = "message",
    id = id,
    parentId = parent_id == nil and vim.NIL or parent_id,
    timestamp = "2026-04-16T00:00:00Z",
    message = { role = role, content = { { type = "text", text = text } } },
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

suite.test("merge_threads hard-blocks <2 sources, cross-Project, and read_only targets", function()
  with_env("validate", function(ctx)
    local merge = require("pide.merge")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local repo_a = helpers.make_git_repo(ctx.run_dir, "repo-a")
    local repo_b = helpers.make_git_repo(ctx.run_dir, "repo-b")
    local ws_a =
      assert(workspace.open_default(repo_a, { silent = true, skip_git_cache_refresh = true }))
    local ws_b =
      assert(workspace.open_default(repo_b, { silent = true, skip_git_cache_refresh = true }))
    local ta1 = assert(thread.create({ ws_id = ws_a.id, title = "A1" }))
    local ta2 = assert(thread.create({ ws_id = ws_a.id, title = "A2" }))
    local tb1 = assert(thread.create({ ws_id = ws_b.id, title = "B1" }))

    local _, err_dup = merge.validate_sources({ ta1.id, ta1.id })
    helpers.assert_eq(err_dup, merge.MIN_SOURCES_ERR)

    local mx, merrx = merge.merge_threads({ source_ids = { ta1.id, tb1.id }, open_tab = false })
    helpers.assert_eq(mx, nil)
    helpers.assert_eq(merrx, merge.CROSS_PROJECT_ERR)

    local mxt, merrxt = merge.merge_threads({
      source_ids = { ta1.id, ta2.id },
      target_ws_id = ws_b.id,
      open_tab = false,
    })
    helpers.assert_eq(mxt, nil)
    helpers.assert_eq(merrxt, merge.CROSS_PROJECT_ERR)

    ctx.on_cleanup("restore ws_a read_only", function()
      ws_a.store.read_only = false
    end)
    ws_a.store.read_only = true
    local mro, merr_ro = merge.merge_threads({ source_ids = { ta1.id, ta2.id }, open_tab = false })
    ws_a.store.read_only = false
    helpers.assert_eq(mro, nil)
    helpers.assert_eq(merr_ro, merge.READ_ONLY_ERR)

    helpers.assert_eq(#thread.list(ws_a.id), 2)
    helpers.assert_eq(#thread.list(ws_b.id), 1)
  end)
end)

suite.test(
  "merge target validators reject cross-project, unknown, read_only, and archived targets",
  function()
    with_env("target-parity", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local repo_a = helpers.make_git_repo(ctx.run_dir, "repo-a")
      local repo_b = helpers.make_git_repo(ctx.run_dir, "repo-b")
      local ws_a =
        assert(workspace.open_default(repo_a, { silent = true, skip_git_cache_refresh = true }))
      local ws_b =
        assert(workspace.open_default(repo_b, { silent = true, skip_git_cache_refresh = true }))
      local wt = assert(workspace.create_managed({
        source_root = repo_a,
        branch = "feat/merge-archived-target",
        name = "ArchivedTarget",
        worktree_base = ctx.run_dir .. "/worktrees",
        silent = true,
      }))
      local _ = assert(workspace.archive(wt.id))

      local ta1 = assert(thread.create({ ws_id = ws_a.id, title = "TA1" }))
      local ta2 = assert(thread.create({ ws_id = ws_a.id, title = "TA2" }))
      local ids = { ta1.id, ta2.id }

      local _, err_src = merge.validate_sources(ids, { target_ws_id = ws_b.id })
      local _, err_ref = merge.validate_source_refs(ids, { target_ws_id = ws_b.id })
      local _, err_tgt = merge.validate_target(ids, { target_ws_id = ws_b.id })
      local _, err_plan = merge.plan_target(ids, { target_ws_id = ws_b.id })
      local _, err_res = merge.resolve_target_workspace(ids, { target_ws_id = ws_b.id })
      helpers.assert_eq({ err_src, err_ref, err_tgt, err_plan, err_res }, {
        merge.CROSS_PROJECT_ERR,
        merge.CROSS_PROJECT_ERR,
        merge.CROSS_PROJECT_ERR,
        merge.CROSS_PROJECT_ERR,
        merge.CROSS_PROJECT_ERR,
      })

      local _, u_err_src = merge.validate_sources(ids, { target_ws_id = "missing-ws" })
      local _, u_err_ref = merge.validate_source_refs(ids, { target_ws_id = "missing-ws" })
      helpers.assert_eq(u_err_src, u_err_ref)

      ctx.on_cleanup("restore ws_a read_only", function()
        ws_a.store.read_only = false
      end)
      ws_a.store.read_only = true
      local _, ro_err_src = merge.validate_sources(ids, { target_ws_id = ws_a.id })
      local _, ro_err_ref = merge.validate_source_refs(ids, { target_ws_id = ws_a.id })
      ws_a.store.read_only = false
      helpers.assert_eq({ ro_err_src, ro_err_ref }, { merge.READ_ONLY_ERR, merge.READ_ONLY_ERR })

      local ok_arch, err_arch = merge.validate_target(ids, { target_ws_id = wt.id })
      helpers.assert_eq(ok_arch, false)
      helpers.assert_contains(err_arch, "archived")
    end)
  end
)

suite.test(
  "same-Workspace Merge auto-reuses workspace, synthesizes via Pi, and opens idle Thread tab",
  function()
    with_ws("same-ws", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local s1 = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "ExploreAuth",
        provider = "mock-provider",
        model = "mock-sonnet",
        thinking = "low",
      }))
      local _ = assert(thread.send(s1.id, "BASH:make test"))
      wait_idle(s1, 3)

      local s2 = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "ExploreCache",
        provider = "mock-provider",
        model = "mock-sonnet",
        thinking = "low",
      }))
      _ = assert(thread.send(s2.id, "TOOL:inspect"))
      wait_idle(s2, 4)

      local sessions_before = list_dir_sorted(ctx.ws.root .. "/.pide/sessions")
      local merged, err, info = merge.merge_threads({
        source_ids = { s1.id, s2.id },
        provider = "anthropic",
        model = "claude-opus-4-5",
        thinking = "xhigh",
      })
      local m = assert(merged, "merge failed: " .. tostring(err))
      local merge_info = assert(info)
      local summary = assert(merge_info.summary)
      helpers.assert_eq({ summary.source, summary.fallback }, { "pi", false })
      helpers.assert_contains(summary.text, "anthropic/claude-opus-4-5")
      helpers.assert_contains(summary.text, "thinking=xhigh")
      helpers.assert_contains(summary.text, "Synthesized by Pi")
      helpers.assert_eq(list_dir_sorted(ctx.ws.root .. "/.pide/sessions"), sessions_before)

      helpers.assert_eq({
        m.ws_id,
        m.target_workspace_id,
        m.origin,
        m.strategy,
        m.status,
        m.parent_id,
        m.session_file,
        m.handoff_injected,
        #m.messages,
        #m.source_refs,
      }, { ctx.ws.id, ctx.ws.id, "merge", "handoff", "idle", nil, nil, false, 0, 2 })
      helpers.assert_eq(m.parent_ids, { s1.id, s2.id })
      helpers.assert_eq(
        { m.provider, m.model, m.thinking },
        { "anthropic", "claude-opus-4-5", "xhigh" }
      )
      helpers.assert_eq(ui.active_thread_id(), m.id)

      local bufs = assert(ui.buffers.get_buffers(m.id))
      local tlines = helpers.buf_text(bufs.tbuf)
      helpers.assert_contains(tlines, "## Handoff Context")
      helpers.assert_contains(tlines, "Synthesized by Pi")
    end)
  end
)

suite.test(
  "cross-Workspace Merge requires explicit target and lands in existing or new Managed Workspace",
  function()
    with_ws("cross-ws", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local ui = require("pide.ui")
      local workspace = require("pide.workspace")

      local ws_man = assert(workspace.create_managed({
        source_root = ctx.repo,
        name = "branch-b",
        base_ref = "HEAD",
        silent = true,
      }))
      local s1 = assert(thread.create({
        ws_id = ctx.ws.id,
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

      local bad, bad_err =
        merge.merge_threads({ source_ids = { s1.id, s2.id }, skip_pi_summary = true })
      helpers.assert_eq(bad, nil)
      helpers.assert_eq(bad_err, merge.TARGET_REQUIRED_ERR)

      local m_existing = assert(merge.merge_threads({
        source_ids = { s1.id, s2.id },
        target_ws_id = ws_man.id,
        skip_pi_summary = true,
      }))
      helpers.assert_eq(
        { m_existing.ws_id, m_existing.status, workspace.current().id, ui.active_thread_id() },
        { ws_man.id, "idle", ws_man.id, m_existing.id }
      )

      local m_new, err2, info2 = merge.merge_threads({
        source_ids = { s1.id, s2.id },
        create_managed = { name = "merged-delivery", base_ref = "HEAD", silent = true },
        skip_pi_summary = true,
      })
      local m2 = assert(m_new, tostring(err2))
      local merge_info2 = assert(info2)
      local created_ws = assert(merge_info2.target_workspace)
      helpers.assert_eq(created_ws.kind, "managed")
      helpers.assert_eq(created_ws.project_id, ctx.ws.project_id)
      helpers.assert_eq(vim.fn.isdirectory(created_ws.root), 1)
      helpers.assert_eq(
        { m2.ws_id, workspace.current().id, ui.active_thread_id() },
        { created_ws.id, created_ws.id, m2.id }
      )
      helpers.assert_contains(m2.included_summary, "DefaultIdea")
      helpers.assert_contains(m2.included_summary, "ManagedIdea")
      helpers.assert_contains(m2.included_summary, "Propose streaming RPC contract")
    end)
  end
)

suite.test("Pi summary failure falls back to deterministic template summary", function()
  with_ws("fallback", function(ctx)
    local comments = require("pide.comments")
    local merge = require("pide.merge")
    local thread = require("pide.thread")

    local msgs = {}
    for i = 1, 8 do
      table.insert(msgs, { role = "user", text = "Recent probe " .. i })
    end
    table.insert(msgs, { role = "bashExecution", command = "make test", output = "12 passed" })
    table.insert(msgs, { role = "assistant", text = "Approach A: recursive descent parser" })
    local s1 = assert(thread.create({ ws_id = ctx.ws.id, title = "SrcAlpha", messages = msgs }))
    local s2 = assert(thread.create({
      ws_id = ctx.ws.id,
      title = "SrcBeta",
      messages = {
        { role = "toolResult", tool_name = "read", is_error = true, text = "permission denied" },
        { role = "assistant", text = "Approach B: state machine parser" },
      },
    }))

    local c_draft = assert(comments.create_comment({
      ws_id = ctx.ws.id,
      file = "app.lua",
      start_line = 2,
      end_line = 2,
      text = "Keep line 2 backwards compatible",
    }))
    local c_dismissed = assert(comments.create_comment({
      ws_id = ctx.ws.id,
      file = "app.lua",
      start_line = 4,
      end_line = 4,
      text = "Dismissed note",
    }))
    local _ = assert(comments.dismiss(c_dismissed.id, ctx.ws.id))
    local c_resolved = assert(comments.create_comment({
      ws_id = ctx.ws.id,
      file = "app.lua",
      start_line = 3,
      end_line = 3,
      text = "Resolved note",
    }))
    _ = assert(comments.mark_sent(c_resolved.id, { target_thread_id = s1.id }, ctx.ws.id))
    _ = assert(comments.set_resolved(c_resolved.id, ctx.ws.id))

    local child, err, info = merge.merge_threads({
      source_ids = { s1.id, s2.id },
      summary_command = { helpers.PYTHON, "-c", "import sys; sys.exit(1)" },
      summary_timeout_ms = 2000,
      open_tab = false,
    })
    local m = assert(child, tostring(err))
    local merge_info = assert(info)
    local summary = assert(merge_info.summary)
    helpers.assert_eq({ summary.source, summary.fallback }, { "template", true })
    helpers.assert_contains(summary.text, "Approach A: recursive descent parser")
    helpers.assert_contains(summary.text, "Approach B: state machine parser")
    helpers.assert_contains(summary.text, "Recent probe 8")
    helpers.assert_eq(summary.text:find("Recent probe 1", 1, true), nil)
    helpers.assert_contains(summary.text, c_draft.id)
    helpers.assert_eq(summary.text:find(c_dismissed.id, 1, true), nil)
    helpers.assert_eq(summary.text:find(c_resolved.id, 1, true), nil)
    helpers.assert_eq(summary.text:find("make test", 1, true), nil)
    helpers.assert_eq(summary.text:find("permission denied", 1, true), nil)
    helpers.assert_eq(m.included_summary, summary.text)
  end)
end)

suite.test(
  "comment collection isolates unselected Threads while keeping selected and draft comments",
  function()
    with_ws("comment-filter", function(ctx)
      local comments = require("pide.comments")
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local s1 = assert(thread.create({ ws_id = ctx.ws.id, title = "SelectedOne" }))
      local s2 = assert(thread.create({ ws_id = ctx.ws.id, title = "SelectedTwo" }))
      local other = assert(thread.create({ ws_id = ctx.ws.id, title = "UnselectedOther" }))

      local c_sel = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "SELECTED_THREAD_COMMENT",
      }))
      local _ = assert(comments.mark_sent(c_sel.id, { target_thread_id = s1.id }, ctx.ws.id))
      local c_draft = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "UNSCOPED_DRAFT_COMMENT",
      }))
      local c_other = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "app.lua",
        start_line = 3,
        end_line = 3,
        text = "LEAKED_UNSELECTED_COMMENT",
      }))
      _ = assert(comments.mark_sent(c_other.id, { target_thread_id = other.id }, ctx.ws.id))
      local c_other_draft = assert(comments.create_comment({
        ws_id = ctx.ws.id,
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
      local ids = {}
      for _, item in ipairs(preview.bundle.unresolved_comments) do
        table.insert(ids, item.id)
      end
      helpers.assert_contains(ids, c_sel.id)
      helpers.assert_contains(ids, c_draft.id)
      helpers.assert_eq(vim.tbl_contains(ids, c_other.id), false)
      helpers.assert_eq(vim.tbl_contains(ids, c_other_draft.id), false)
      helpers.assert_contains(preview.summary.text, "SELECTED_THREAD_COMMENT")
      helpers.assert_contains(preview.summary.text, "UNSCOPED_DRAFT_COMMENT")
      helpers.assert_eq(preview.summary.text:find("LEAKED_UNSELECTED", 1, true), nil)
    end)
  end
)

suite.test("Handoff metadata persists to .pide/threads.json and survives full restart", function()
  with_ws("persist", function(ctx)
    local merge = require("pide.merge")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local s1 = assert(thread.create({
      ws_id = ctx.ws.id,
      title = "P1",
      messages = { { role = "assistant", text = "P1 conclusion" } },
    }))
    local s2 = assert(thread.create({
      ws_id = ctx.ws.id,
      title = "P2",
      messages = { { role = "assistant", text = "P2 conclusion" } },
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

    workspace.close_all_stores()
    helpers.reset_all_modules()
    pide.setup({ agent = { command = ctx.cmd } })

    local ws_reopened =
      assert(workspace.open_default(ctx.repo, { silent = true, skip_git_cache_refresh = true }))
    local restored = assert(thread.restore_workspace(ws_reopened))
    helpers.assert_eq(#restored, 3)

    local m = assert(thread.get(expected.id))
    helpers.assert_eq(
      { m.origin, m.strategy, m.status, m.parent_id, m.session_file, m.handoff_injected },
      { "merge", "handoff", "idle", nil, nil, false }
    )
    helpers.assert_eq({ m.provider, m.model, m.thinking }, { "openai", "gpt-5.2", "medium" })
    helpers.assert_eq(m.handoff_context, expected.handoff_context)
    helpers.assert_eq(m.included_summary, expected.included_summary)
    helpers.assert_eq(m.target_workspace_id, expected.target_workspace_id)
    helpers.assert_eq(m.parent_ids, expected.parent_ids)
    helpers.assert_eq(m.source_refs, expected.source_refs)

    local rendered = table.concat(thread.transcript_format.render_thread_lines(m), "\n")
    helpers.assert_contains(rendered, "## Handoff Context")
    helpers.assert_contains(rendered, "P1 conclusion")
  end)
end)

suite.test(
  "source immutability: Merge never mutates source Threads, sessions, git status, HEAD, or files",
  function()
    with_ws("immutable", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local ws_a = ctx.ws
      local ws_b = assert(workspace.create_managed({
        source_root = ctx.repo,
        name = "ws-source-b",
        base_ref = "HEAD",
        silent = true,
      }))
      vim.fn.writefile({ "local dirty_a = true" }, ws_a.root .. "/dirty_a.lua")
      vim.fn.writefile({ "local dirty_b = true" }, ws_b.root .. "/dirty_b.lua")

      local sa = assert(thread.create({ ws_id = ws_a.id, title = "SrcA", composer_draft = "dA" }))
      local _ = assert(thread.send(sa.id, "hello from A"))
      wait_idle(sa, 2)
      table.insert(sa.queue.follow_up, { id = "qa1", text = "keep queued A" })

      local sb = assert(thread.create({ ws_id = ws_b.id, title = "SrcB", composer_draft = "dB" }))
      _ = assert(thread.send(sb.id, "hello from B"))
      wait_idle(sb, 2)
      table.insert(sb.queue.steering, { id = "qb1", text = "keep steer B" })

      local function capture_snap()
        return {
          sa_msgs = vim.deepcopy(sa.messages),
          sb_msgs = vim.deepcopy(sb.messages),
          sa_draft = sa.composer_draft,
          sb_draft = sb.composer_draft,
          sa_queue = vim.deepcopy(sa.queue),
          sb_queue = vim.deepcopy(sb.queue),
          sa_disk = helpers.read_file(sa.session_file),
          sb_disk = helpers.read_file(sb.session_file),
          a_status = helpers.git(ws_a.root, "status", "--porcelain"),
          b_status = helpers.git(ws_b.root, "status", "--porcelain"),
          a_head = helpers.git(ws_a.root, "rev-parse", "HEAD"),
          b_head = helpers.git(ws_b.root, "rev-parse", "HEAD"),
          a_dirty = helpers.read_file(ws_a.root .. "/dirty_a.lua"),
          b_dirty = helpers.read_file(ws_b.root .. "/dirty_b.lua"),
        }
      end
      local before = capture_snap()

      local merged = assert(merge.merge_threads({
        source_ids = { sa.id, sb.id },
        create_managed = { name = "ws-merged-target", base_ref = "HEAD", silent = true },
        open_tab = false,
      }))
      assert(merged ~= nil)
      helpers.assert_eq(capture_snap(), before)
    end)
  end
)

suite.test("first prompt injects handoff context once and merged Threads can be forked", function()
  with_ws("inject-fork", function(ctx)
    local merge = require("pide.merge")
    local thread = require("pide.thread")

    local s1 = assert(thread.create({ ws_id = ctx.ws.id, title = "Branch1" }))
    local s2 = assert(thread.create({ ws_id = ctx.ws.id, title = "Branch2" }))
    local custom_summary = "## Shared Goal\n- UNIQUE_HANDOFF_MARKER_42\n"
    local merged = assert(merge.merge_threads({
      source_ids = { s1.id, s2.id },
      summary_text = custom_summary,
      open_tab = false,
    }))
    helpers.assert_eq({ merged.handoff_injected, merged.status }, { false, "idle" })

    local unmat_fork = assert(thread.fork(merged.id, { title = "MergedEarlyFork" }))
    helpers.assert_eq(unmat_fork.handoff_injected, false)
    helpers.assert_eq(unmat_fork.handoff_context, vim.trim(custom_summary))
    local _ = assert(thread.send(unmat_fork.id, "early fork step"))
    wait_idle(unmat_fork, 2)
    helpers.assert_eq({ unmat_fork.handoff_injected, merged.handoff_injected }, { true, false })

    _ = assert(thread.send(merged.id, "Implement step 1"))
    wait_idle(merged, 2)
    helpers.assert_eq(merged.handoff_injected, true)
    helpers.assert_contains(merged.messages[2].text, "UNIQUE_HANDOFF_MARKER_42")
    local after_render = table.concat(thread.transcript_format.render_thread_lines(merged), "\n")
    helpers.assert_eq(after_render:find("## Handoff Context", 1, true), nil)

    _ = assert(thread.send(merged.id, "Implement step 2"))
    wait_idle(merged, 4)
    helpers.assert_eq(merged.messages[4].text, "echo:Implement step 2")

    local merged_fork = assert(thread.fork(merged.id, { title = "PostMergeChildFork" }))
    helpers.assert_eq(
      { merged_fork.origin, merged_fork.parent_id, merged_fork.handoff_injected },
      { "fork", merged.id, true }
    )
    assert(merged_fork.session_file ~= merged.session_file, "fork must create distinct session")
  end)
end)

suite.test("model/provider pairing avoids mismatched config provider on explicit model", function()
  with_env("model-pairing", function(ctx)
    local merge = require("pide.merge")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    pide.setup({
      agent = {
        command = ctx.cmd,
        provider = "anthropic",
        model = "claude-sonnet-4-5",
      },
    })
    local repo = helpers.make_git_repo(ctx.run_dir, "repo")
    local ws =
      assert(workspace.open_default(repo, { silent = true, skip_git_cache_refresh = true }))
    local s1 = assert(
      thread.create({ ws_id = ws.id, title = "OpenAISrc", provider = "openai", model = "gpt-5.2" })
    )
    local s2 = assert(thread.create({ ws_id = ws.id, title = "DefaultSrc" }))

    local no_prov_th =
      assert(thread.create({ ws_id = ws.id, title = "ExplicitModelOnly", model = "gpt-5.2" }))
    helpers.assert_eq({ no_prov_th.model, no_prov_th.provider }, { "gpt-5.2", nil })

    local merged = assert(merge.merge_threads({
      source_ids = { s1.id, s2.id },
      model = "gpt-5.2",
      skip_pi_summary = true,
      open_tab = false,
    }))
    helpers.assert_eq({ merged.model, merged.provider }, { "gpt-5.2", nil })
  end)
end)

suite.test(
  "prepare_preview synthesizes three-part summary via Pi for same-thread branches with conflicts",
  function()
    with_ws("preview-pi-three-part", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local sf = write_session_jsonl(ctx.ws.root .. "/.pide/sessions/pi_branches.jsonl", {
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
        ws_id = ctx.ws.id,
        title = "StorageOptions",
        session_file = sf,
        leaf_entry_id = "x1",
      }))

      local preview = assert(merge.prepare_preview({
        source_refs = {
          { thread_id = th.id, branch_leaf_entry_id = "x1" },
          { thread_id = th.id, branch_leaf_entry_id = "y1" },
        },
        silent = true,
      }))
      helpers.assert_eq(preview.lineage_analysis.strategy, "common_prefix")
      helpers.assert_eq({ preview.summary.source, preview.summary.fallback }, { "pi", false })
      local text = preview.summary.text
      helpers.assert_contains(text, "## 1. Common Prefix Reference")
      helpers.assert_contains(text, "entries=r1..r2")
      helpers.assert_contains(text, "## 2. Per-Source Suffix Conclusions & Evidence")
      helpers.assert_contains(text, "## 3. Conflicts & Unresolved Items")
      helpers.assert_contains(text, "Use SQLite in store.lua:20")
      helpers.assert_contains(text, "Avoid SQLite; keep JSON files in store.lua:20")
      helpers.assert_contains(text, "pending user decision / 待裁决")
      helpers.assert_eq(text:find("SHARED_ROOT_DO_NOT_DUP", 1, true), nil)
    end)
  end
)

suite.test(
  "prepare_preview and merge_threads propagate lineage errors on invalid cutoff_entry_id",
  function()
    with_ws("invalid-cutoff-error", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local sf = write_session_jsonl(ctx.ws.root .. "/.pide/sessions/invalid_cutoff.jsonl", {
        type = "session",
        version = 3,
        id = "invalid-cutoff",
      }, {
        msg_entry("r1", nil, "user", "root prompt"),
        msg_entry("b1", "r1", "assistant", "branch 1"),
        msg_entry("b2", "r1", "assistant", "branch 2"),
      })
      local th = assert(thread.create({
        ws_id = ctx.ws.id,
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
      helpers.assert_eq(preview, nil)
      helpers.assert_contains(preview_err, "missing-cutoff")

      local merged, merge_err = merge.merge_threads({
        source_refs = bad_refs,
        silent = true,
        skip_pi_summary = true,
        open_tab = false,
      })
      helpers.assert_eq(merged, nil)
      helpers.assert_contains(merge_err, "missing-cutoff")

      local edited, edited_err = merge.merge_threads({
        source_refs = bad_refs,
        summary_text = "Manual edited summary",
        silent = true,
        open_tab = false,
      })
      helpers.assert_eq(edited, nil)
      helpers.assert_contains(edited_err, "missing-cutoff")
    end)
  end
)

suite.test(
  "analyze_lineage matches thread lineage on cross-dir sessions, backend_session_id, and labels",
  function()
    with_ws("facade-parity-lineage", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local ws_b = assert(workspace.create_managed({
        source_root = ctx.repo,
        name = "merge-sibling-wt",
        branch = "pide/merge-sibling-lineage",
        worktree_base = ctx.run_dir .. "/wt-base",
        silent = true,
      }))

      local ext_path = write_session_jsonl(ctx.run_dir .. "/ext-dir/shared_ext.jsonl", {
        type = "session",
        version = 3,
        id = "ext-shared-sid",
        cwd = ctx.run_dir,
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

      local th_ext =
        assert(thread.create({ ws_id = ctx.ws.id, title = "ExtSrc", session_file = ext_path }))
      local th_sib = assert(
        thread.create({ ws_id = ctx.ws.id, title = "SiblingSrc", backend_session_id = sibling_sid })
      )

      local th_ext_trace = assert(thread.trace_session_path(ext_path))
      local th_sib_trace = assert(thread.trace_session_path(sibling_path))
      helpers.assert_eq(merge.trace_session_path(ext_path), th_ext_trace)

      local analysis = assert(merge.analyze_lineage({ th_ext.id, th_sib.id }))
      helpers.assert_eq(analysis.sources[1].session_file, thread.resolve_session_file(th_ext.id))
      helpers.assert_eq(analysis.sources[2].session_file, thread.resolve_session_file(th_sib.id))
      helpers.assert_eq(analysis.validation.source_refs[2].session_file, sibling_path)
      helpers.assert_eq(analysis.sources[1].entry_ids, th_ext_trace.entry_ids)
      helpers.assert_eq(analysis.sources[1].labels, th_ext_trace.labels)
      helpers.assert_eq(analysis.sources[2].entry_ids, th_sib_trace.entry_ids)
      helpers.assert_eq(analysis.primary_lineage.common_ancestor_id, "r1")
      helpers.assert_eq(helpers.read_file(ext_path), ext_bytes)
      helpers.assert_eq(helpers.read_file(sibling_path), sibling_bytes)
    end)
  end
)

suite.test("analyze_lineage propagates thread lineage errors on broken parent and cycle", function()
  with_ws("facade-parity-errors", function(ctx)
    local merge = require("pide.merge")
    local thread = require("pide.thread")

    local missing_path = write_session_jsonl(ctx.ws.root .. "/.pide/sessions/missing.jsonl", {
      type = "session",
      version = 3,
      id = "sess-parity-missing",
      cwd = ctx.ws.root,
    }, {
      msg_entry("m1", "absent-root", "user", "orphan"),
      msg_entry("m2", "m1", "assistant", "leaf"),
    })
    local cycle_path = write_session_jsonl(ctx.ws.root .. "/.pide/sessions/cycle.jsonl", {
      type = "session",
      version = 3,
      id = "sess-parity-cycle",
      cwd = ctx.ws.root,
    }, {
      msg_entry("c1", "c2", "user", "cycle a"),
      msg_entry("c2", "c1", "assistant", "cycle b"),
    })

    local th_missing =
      assert(thread.create({ ws_id = ctx.ws.id, title = "Missing", session_file = missing_path }))
    local th_cycle =
      assert(thread.create({ ws_id = ctx.ws.id, title = "Cycle", session_file = cycle_path }))
    local th_other = assert(thread.create({ ws_id = ctx.ws.id, title = "Other" }))

    local _, th_m_err = thread.trace_session_path(missing_path, { cutoff_entry_id = "m2" })
    local am, am_err =
      merge.analyze_lineage({ { thread_id = th_missing.id, cutoff_entry_id = "m2" }, th_other.id })
    helpers.assert_eq(am, nil)
    helpers.assert_eq(am_err, th_m_err)

    local _, th_c_err = thread.trace_session_path(cycle_path, { cutoff_entry_id = "c2" })
    local ac, ac_err =
      merge.analyze_lineage({ { thread_id = th_cycle.id, cutoff_entry_id = "c2" }, th_other.id })
    helpers.assert_eq(ac, nil)
    helpers.assert_eq(ac_err, th_c_err)
  end)
end)

suite.test(
  "deleting a Thread preserves shared JSONL sessions, forked siblings, and Merge lineage",
  function()
    with_ws("delete-preserve", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local parent = assert(thread.create({ ws_id = ctx.ws.id, title = "SharedRoot" }))
      local _ = assert(thread.send(parent.id, "root turn"))
      wait_idle(parent, 2)
      local shared_session = assert(parent.session_file)

      local fork_a = assert(thread.fork(parent.id, { title = "BranchA" }))
      _ = assert(thread.send(fork_a.id, "branch a turn"))
      wait_idle(fork_a, 4)

      local fork_b = assert(thread.fork(parent.id, { title = "BranchB" }))
      _ = assert(thread.send(fork_b.id, "branch b turn"))
      wait_idle(fork_b, 4)
      local fork_b_session = assert(fork_b.session_file)

      local merged = assert(merge.merge_threads({
        source_ids = { fork_a.id, fork_b.id },
        title = "MergedBranches",
        open_tab = false,
      }))
      local merged_id = merged.id
      local sessions_before = list_dir_sorted(ctx.ws.root .. "/.pide/sessions")

      _ = assert(thread.delete(parent.id))
      _ = assert(thread.delete(fork_a.id))
      helpers.assert_eq({ thread.get(parent.id), thread.get(fork_a.id) }, { nil, nil })
      helpers.assert_eq(list_dir_sorted(ctx.ws.root .. "/.pide/sessions"), sessions_before)
      helpers.assert_contains(assert(thread.get(merged_id)).parent_ids, fork_a.id)

      helpers.reset_all_modules()
      local ws2 =
        assert(workspace.open_default(ctx.repo, { silent = true, skip_git_cache_refresh = true }))
      _ = assert(thread.restore_workspace(ws2))
      helpers.assert_eq({ thread.get(parent.id), thread.get(fork_a.id) }, { nil, nil })
      local restored_b = assert(thread.get(fork_b.id))
      local restored_m = assert(thread.get(merged_id))
      helpers.assert_eq(
        { restored_b.parent_id, restored_b.session_file },
        { parent.id, fork_b_session }
      )
      helpers.assert_eq(vim.fn.filereadable(shared_session), 1)
      helpers.assert_eq(vim.fn.filereadable(fork_b_session), 1)
      helpers.assert_contains(restored_m.parent_ids, fork_a.id)
    end)
  end
)

suite.test(
  "handoff_to_worktree stays pending before confirmation and fails on late prompt rejection",
  function()
    helpers.with_workspace({
      prefix = "merge-late-reject",
      external_temp = true,
      skip_git_cache_refresh = true,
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
      helpers.assert_eq({ res.started, res.start_pending }, { false, true })
      helpers.assert_eq(res.thread.handoff_injected, false)

      helpers.wait_for(function()
        return res.start_status == "rejected" and res.thread.status == "failed"
      end, 3000, "late prompt rejection must transition handoff thread to failed")
      helpers.assert_eq({ res.started, res.start_pending }, { false, false })
      helpers.assert_contains(res.start_error, "late handoff deny")
      helpers.assert_eq(res.thread.handoff_injected, false)
    end)
  end
)

suite.test("menus.worktree_handoff notifies late prompt rejection reason", function()
  helpers.with_workspace({
    prefix = "merge-menu-late-reject",
    external_temp = true,
    skip_git_cache_refresh = true,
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
    ctx.on_cleanup("restore vim.notify", function()
      vim.notify = orig_notify
    end)
    vim.notify = function(msg, level)
      if level == vim.log.levels.WARN then
        table.insert(warnings, tostring(msg))
      end
    end

    local m_res = assert(menus.worktree_handoff("feat/late-reject-2", {
      source_thread_id = src.id,
      worktree_base = wt_base,
      start = true,
      initial_prompt = "execute menu handoff",
      ack_timeout_ms = 50,
      open = false,
    }))
    helpers.assert_eq({ m_res.started, m_res.start_pending }, { false, true })
    helpers.wait_for(function()
      for _, w in ipairs(warnings) do
        if w:find("late menu handoff deny", 1, true) then
          return true
        end
      end
      return false
    end, 3000, "menus.worktree_handoff must notify late rejection reason")
    helpers.assert_eq({ m_res.started, m_res.thread.status }, { false, "failed" })
  end)
end)

suite.test(
  "menus Steer action reports late steer rejection reason and drops rejected item",
  function()
    helpers.with_workspace({
      prefix = "merge-menu-steer-reject",
      skip_git_cache_refresh = true,
      reply_rules = {
        rules = {
          { contains = "steer-target", gate = "steer-hold", reply = "steer-done" },
        },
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
      ctx.on_cleanup("restore vim.notify", function()
        vim.notify = orig_notify
      end)
      vim.notify = function(msg, level)
        if level == vim.log.levels.WARN then
          table.insert(warnings, tostring(msg))
        end
      end

      local live_th = assert(thread.create({ ws_id = ctx.ws.id, title = "MenuSteerReject" }))
      local _ = assert(ui.open_thread(live_th.id))
      _ = assert(thread.send(live_th.id, "steer-target"))
      helpers.wait_for(function()
        return live_th.status == "running"
      end, 2000, "steer target must be running")

      local items =
        menus.list_items({ thread_id = live_th.id, thread = live_th, ws_id = ctx.ws.id })
      local steer_idx = nil
      for i, item in ipairs(items) do
        if item.id == "steer" then
          steer_idx = i
          break
        end
      end
      assert(steer_idx ~= nil, "expected steer item in more menu")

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
      helpers.assert_eq(#live_th.queue.steering, 0)

      _ = assert(helpers.release_gate(live_th, "steer-hold"))
      helpers.wait_for(function()
        return live_th.status == "idle"
      end, 3000, "steer target must settle idle after gate release")
    end)
  end
)

suite.run()
