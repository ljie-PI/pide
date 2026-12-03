local pide = require("pide")
local util = require("pide.util")

local uv = vim.uv
local TEST_REPO_ROOT = vim.fn.getcwd()
local MOCK_PI = TEST_REPO_ROOT .. "/tests/mock_pi.py"

local function make_run_dir(prefix)
  local dir = string.format(
    "%s/.pide-test-merge-%s-%s",
    TEST_REPO_ROOT,
    prefix or "case",
    util.unique_token()
  )
  vim.fn.mkdir(dir, "p")
  return uv.fs_realpath(dir) or dir
end

local function git(cwd, ...)
  local out, err = util.run_git(cwd, { ... })
  assert(out ~= nil, "git failed: " .. tostring(err))
  return vim.trim(out)
end

local function make_git_repo(parent_dir, name)
  local dir = parent_dir .. "/" .. (name or "repo")
  vim.fn.mkdir(dir, "p")
  git(dir, "init", "-b", "main")
  git(dir, "config", "user.email", "test@pide.local")
  git(dir, "config", "user.name", "Pide Test")
  vim.fn.writefile(
    { "local a = 1", "local b = 2", "local c = 3", "local d = 4", "return a + b + c + d" },
    dir .. "/app.lua"
  )
  git(dir, "add", "app.lua")
  git(dir, "commit", "-m", "init")
  return uv.fs_realpath(dir) or dir
end

local function read_file(path)
  local f = assert(io.open(path, "rb"))
  local data = f:read("*a")
  f:close()
  return data
end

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

local function reset_all()
  require("pide.merge_wizard").reset()
  require("pide.thread_tree").reset()
  require("pide.view_stack").reset()
  require("pide.keys").reset()
  require("pide.menus").reset()
  require("pide.nav").reset()
  require("pide.floats").reset()
  require("pide.views").reset()
  require("pide.tabline").reset()
  require("pide.thread_actions").reset()
  require("pide.buffers").reset()
  require("pide.comments").reset()
  require("pide.comment_anchors").reset()
  require("pide.comment_float").reset()
  require("pide.storage").close_all()
  require("pide.thread").reset()
  require("pide.agent").stop_all({ grace_ms = 50, term_ms = 100 })
  require("pide.workspace").reset()
  require("pide.buffer_guard").reset()
end

local function cleanup_nvim(orig_cwd)
  vim.cmd("silent! tabonly!")
  vim.cmd("silent! only!")
  vim.cmd("silent! enew!")
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b) ~= "" then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
  vim.cmd("silent! cd " .. vim.fn.fnameescape(orig_cwd))
end

local function with_env(prefix, fn)
  local orig_cwd = vim.fn.getcwd()
  local run_dir = make_run_dir(prefix)

  vim.g.mapleader = " "
  pide.setup({
    agent = { command = { "python3", "-u", MOCK_PI } },
  })
  local ok, err = pcall(fn, run_dir)

  reset_all()
  cleanup_nvim(orig_cwd)
  vim.fn.delete(run_dir, "rf")
  if not ok then
    error(err)
  end
end

local function wait_idle(th, min_msgs)
  assert(
    vim.wait(4000, function()
      return th.status == "idle" and #th.messages >= min_msgs
    end, 15),
    string.format(
      "timed out waiting for thread %s idle with >=%d msgs (status=%s, msgs=%d)",
      th.id,
      min_msgs,
      tostring(th.status),
      #th.messages
    )
  )
end

local function assert_all_sections(text)
  local merge_summary = require("pide.merge_summary")
  local last_pos = 0
  for _, heading in ipairs(merge_summary.SECTIONS) do
    local s = text:find(heading, 1, true)
    assert(s ~= nil, "missing required section heading: " .. heading)
    assert(s > last_pos, "section heading out of order: " .. heading)
    last_pos = s
  end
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

test(
  "same-Workspace Merge auto-reuses workspace, synthesizes via Pi, and opens idle Thread tab",
  function()
    with_env("same-ws", function(run_dir)
      local buffers = require("pide.buffers")
      local comments = require("pide.comments")
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local views = require("pide.views")
      local workspace = require("pide.workspace")

      local repo = make_git_repo(run_dir, "repo")
      local ws = assert(workspace.open_default(repo, { silent = true }))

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

      -- Add one unresolved comment and one resolved comment in the workspace.
      local c_open = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 2,
        end_line = 3,
        text = "Check overflow guard here",
      }))
      local c_done = assert(comments.create_comment({
        ws_id = ws.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "Already fixed",
      }))
      assert(comments.mark_sent(c_done.id, { target_thread_id = s1.id }, ws.id))
      assert(comments.set_resolved(c_done.id, ws.id))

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
      assert_all_sections(info.summary.text)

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
      assert(#merged.evidence_links >= 2)
      assert(
        table.concat(merged.evidence_links, "\n"):find(c_open.id, 1, true),
        "unresolved comment link should be collected"
      )
      assert(
        not table.concat(merged.evidence_links, "\n"):find(c_done.id, 1, true),
        "resolved comment should be excluded"
      )

      -- Opened as active Thread tab showing `## Handoff Context`.
      assert(views.active_thread_id() == merged.id)
      local bufs = assert(buffers.get_buffers(merged.id))
      local tlines = table.concat(vim.api.nvim_buf_get_lines(bufs.tbuf, 0, -1, false), "\n")
      assert(tlines:find("## Handoff Context", 1, true))
      assert(tlines:find("## Shared Goal", 1, true))
    end)
  end
)

test(
  "cross-Workspace Merge requires target, supports existing Workspace and new Managed Workspace",
  function()
    with_env("cross-ws", function(run_dir)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local views = require("pide.views")
      local workspace = require("pide.workspace")

      local repo = make_git_repo(run_dir, "repo")
      local ws_def = assert(workspace.open_default(repo, { silent = true }))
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
      assert(views.active_thread_id() == m_existing.id)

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
      assert(views.active_thread_id() == m_new.id)
      assert_all_sections(m_new.included_summary)
    end)
  end
)

test(
  "Pi summary failure and timeout automatically fall back to deterministic 7-section template",
  function()
    with_env("fallback", function(run_dir)
      local comments = require("pide.comments")
      local merge = require("pide.merge")
      local merge_summary = require("pide.merge_summary")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local repo = make_git_repo(run_dir, "repo")
      local ws = assert(workspace.open_default(repo, { silent = true }))

      local s1 = assert(thread.create({
        ws_id = ws.id,
        title = "SrcAlpha",
        composer_draft = "unsent alpha note",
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
      table.insert(s2.queue.follow_up, { id = "q-1", text = "pending follow-up" })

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

      local bundle = merge_summary.collect_bundle({ s1, s2 })

      -- Case A: Pi spawn/exit failure falls back cleanly.
      local res_fail = merge_summary.generate_summary(bundle, {
        command = { "false" },
        timeout_ms = 2000,
      })
      assert(res_fail.source == "template" and res_fail.fallback == true)
      assert(type(res_fail.fallback_reason) == "string" and res_fail.fallback_reason ~= "")
      assert_all_sections(res_fail.text)
      assert(res_fail.text:find(c_draft.id, 1, true))
      assert(not res_fail.text:find(c_dismissed.id, 1, true))
      assert(res_fail.text:find("make test", 1, true))
      assert(res_fail.text:find("Approach A", 1, true))
      assert(res_fail.text:find("Approach B", 1, true))

      -- Case B: Pi timeout kills hanging process cleanly and falls back promptly.
      local started = uv.now()
      local res_timeout = merge_summary.generate_summary(bundle, {
        command = { "python3", "-u", "-c", "import time; time.sleep(5)" },
        timeout_ms = 120,
      })
      local elapsed = uv.now() - started
      assert(elapsed < 2500, "timeout fallback took too long: " .. tostring(elapsed) .. "ms")
      assert(res_timeout.source == "template" and res_timeout.fallback == true)
      assert(res_timeout.fallback_reason:find("timeout", 1, true))
      assert_all_sections(res_timeout.text)

      -- Case C: merge_threads never blocks when Pi synthesis fails.
      local child, err, info = merge.merge_threads({
        source_ids = { s1.id, s2.id },
        summary_command = { "false" },
        open_tab = false,
      })
      assert(child ~= nil, tostring(err))
      assert(info.summary.fallback == true and info.summary.source == "template")
      assert_all_sections(child.included_summary)
      assert(#child.excluded_notes >= 2)
      assert(#child.unresolved_conflicts >= 2)
      assert(#child.assumptions >= 2)
    end)
  end
)

test("Handoff metadata persists to .pide/threads.json and survives full restart", function()
  with_env("persist", function(run_dir)
    local merge = require("pide.merge")
    local thread = require("pide.thread")
    local transcript_format = require("pide.transcript_format")
    local workspace = require("pide.workspace")

    local repo = make_git_repo(run_dir, "repo")
    local ws = assert(workspace.open_default(repo, { silent = true }))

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
      excluded_notes = vim.deepcopy(child.excluded_notes),
      unresolved_conflicts = vim.deepcopy(child.unresolved_conflicts),
      assumptions = vim.deepcopy(child.assumptions),
      evidence_links = vim.deepcopy(child.evidence_links),
      target_workspace_id = child.target_workspace_id,
      handoff_context = child.handoff_context,
    }

    -- Simulate complete Neovim restart.
    reset_all()
    pide.setup({
      agent = { command = { "python3", "-u", MOCK_PI } },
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
    assert(vim.deep_equal(m.excluded_notes, expected.excluded_notes))
    assert(vim.deep_equal(m.unresolved_conflicts, expected.unresolved_conflicts))
    assert(vim.deep_equal(m.assumptions, expected.assumptions))
    assert(vim.deep_equal(m.evidence_links, expected.evidence_links))

    local rendered = table.concat(transcript_format.render_thread_lines(m), "\n")
    assert(rendered:find("## Handoff Context", 1, true))
    assert(rendered:find("## Artifacts & Source Links", 1, true))
  end)
end)

test(
  "source immutability: Merge never mutates source Threads, sessions, git status, HEAD, or files",
  function()
    with_env("immutable", function(run_dir)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local repo = make_git_repo(run_dir, "repo")
      local ws_a = assert(workspace.open_default(repo, { silent = true }))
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
        sa_queue = vim.deepcopy(sa.queue),
        sb_queue = vim.deepcopy(sb.queue),
        sa_draft = sa.composer_draft,
        sb_draft = sb.composer_draft,
        sa_status = sa.status,
        sb_status = sb.status,
        sa_sfile = sa.session_file,
        sb_sfile = sb.session_file,
        sa_disk = read_file(sa.session_file),
        sb_disk = read_file(sb.session_file),
        sa_sessions = list_dir_sorted(ws_a.root .. "/.pide/sessions"),
        sb_sessions = list_dir_sorted(ws_b.root .. "/.pide/sessions"),
        a_status = git(ws_a.root, "status", "--porcelain"),
        b_status = git(ws_b.root, "status", "--porcelain"),
        a_head = git(ws_a.root, "rev-parse", "HEAD"),
        b_head = git(ws_b.root, "rev-parse", "HEAD"),
        a_app = read_file(ws_a.root .. "/app.lua"),
        b_app = read_file(ws_b.root .. "/app.lua"),
        a_dirty = read_file(ws_a.root .. "/dirty_a.lua"),
        b_dirty = read_file(ws_b.root .. "/dirty_b.lua"),
      }

      -- Run full Merge with Pi synthesis into a brand-new Managed Workspace.
      local merged, err = merge.merge_threads({
        source_ids = { sa.id, sb.id },
        create_managed = { name = "ws-merged-target", base_ref = "HEAD", silent = true },
        open_tab = false,
      })
      assert(merged ~= nil, tostring(err))

      -- Compare EVERY field and file byte-for-byte after Merge.
      assert(vim.deep_equal(sa.messages, snap.sa_msgs))
      assert(vim.deep_equal(sb.messages, snap.sb_msgs))
      assert(vim.deep_equal(sa.queue, snap.sa_queue))
      assert(vim.deep_equal(sb.queue, snap.sb_queue))
      assert(sa.composer_draft == snap.sa_draft and sb.composer_draft == snap.sb_draft)
      assert(sa.status == snap.sa_status and sb.status == snap.sb_status)
      assert(sa.session_file == snap.sa_sfile and sb.session_file == snap.sb_sfile)
      assert(read_file(sa.session_file) == snap.sa_disk)
      assert(read_file(sb.session_file) == snap.sb_disk)
      assert(vim.deep_equal(list_dir_sorted(ws_a.root .. "/.pide/sessions"), snap.sa_sessions))
      assert(vim.deep_equal(list_dir_sorted(ws_b.root .. "/.pide/sessions"), snap.sb_sessions))
      assert(git(ws_a.root, "status", "--porcelain") == snap.a_status)
      assert(git(ws_b.root, "status", "--porcelain") == snap.b_status)
      assert(git(ws_a.root, "rev-parse", "HEAD") == snap.a_head)
      assert(git(ws_b.root, "rev-parse", "HEAD") == snap.b_head)
      assert(read_file(ws_a.root .. "/app.lua") == snap.a_app)
      assert(read_file(ws_b.root .. "/app.lua") == snap.b_app)
      assert(read_file(ws_a.root .. "/dirty_a.lua") == snap.a_dirty)
      assert(read_file(ws_b.root .. "/dirty_b.lua") == snap.b_dirty)
    end)
  end
)

test(
  "first prompt injects handoff context once; Fork works on source and merged Threads afterward",
  function()
    with_env("inject-fork", function(run_dir)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local repo = make_git_repo(run_dir, "repo")
      local ws = assert(workspace.open_default(repo, { silent = true }))

      local s1 = assert(thread.create({ ws_id = ws.id, title = "Branch1" }))
      assert(thread.send(s1.id, "explore one"))
      wait_idle(s1, 2)

      local s2 = assert(thread.create({ ws_id = ws.id, title = "Branch2" }))
      assert(thread.send(s2.id, "explore two"))
      wait_idle(s2, 2)

      local custom_summary = "## Shared Goal\n- UNIQUE_HANDOFF_MARKER_42\n"
      local merged = assert(merge.merge_threads({
        source_ids = { s1.id, s2.id },
        summary_text = custom_summary,
        open_tab = false,
      }))
      assert(merged.handoff_injected == false and merged.status == "idle")

      -- Forking an unmaterialized merged Thread preserves handoff_context independently.
      local unmat_fork = assert(thread.fork(merged.id, { title = "MergedEarlyFork" }))
      assert(unmat_fork.origin == "fork" and unmat_fork.parent_id == merged.id)
      assert(unmat_fork.handoff_injected == false)
      assert(unmat_fork.handoff_context == vim.trim(custom_summary))
      assert(thread.send(unmat_fork.id, "early fork step"))
      wait_idle(unmat_fork, 2)
      assert(unmat_fork.handoff_injected == true)
      assert(unmat_fork.messages[2].text:find("UNIQUE_HANDOFF_MARKER_42", 1, true))
      assert(merged.handoff_injected == false, "fork send must not mutate merged parent")

      -- First prompt on merged Thread injects handoff_context into Pi.
      assert(thread.send(merged.id, "Implement step 1"))
      wait_idle(merged, 2)
      assert(merged.handoff_injected == true)
      assert(merged.session_file ~= nil and merged.backend_session_id ~= nil)
      local first_reply = merged.messages[2].text
      assert(first_reply:find("UNIQUE_HANDOFF_MARKER_42", 1, true))
      assert(first_reply:find("Implement step 1", 1, true))

      -- Second prompt must NOT re-inject handoff_context.
      assert(thread.send(merged.id, "Implement step 2"))
      wait_idle(merged, 4)
      local second_reply = merged.messages[4].text
      assert(second_reply == "echo:Implement step 2")
      assert(not second_reply:find("UNIQUE_HANDOFF_MARKER_42", 1, true))

      -- Forking BOTH an original source Thread and the materialized merged Thread works cleanly.
      local src_fork = assert(thread.fork(s1.id, { title = "PostMergeSrcFork" }))
      assert(src_fork.origin == "fork" and src_fork.parent_id == s1.id)
      assert(src_fork.session_file ~= s1.session_file)
      assert(thread.send(src_fork.id, "continue source branch"))
      wait_idle(src_fork, 4)

      local merged_fork = assert(thread.fork(merged.id, { title = "PostMergeChildFork" }))
      assert(merged_fork.origin == "fork" and merged_fork.parent_id == merged.id)
      assert(merged_fork.session_file ~= merged.session_file)
      assert(merged_fork.handoff_injected == true)
      assert(thread.send(merged_fork.id, "forked merged step"))
      wait_idle(merged_fork, 6)
      assert(merged_fork.messages[6].text == "echo:forked merged step")
    end)
  end
)

test(
  "pide://merge 3-step keyboard wizard (<leader>am, e edit float, q restore, and create)",
  function()
    with_env("wizard", function(run_dir)
      local keys = require("pide.keys")
      local menus = require("pide.menus")
      local merge_wizard = require("pide.merge_wizard")
      local thread = require("pide.thread")
      local view_stack = require("pide.view_stack")
      local views = require("pide.views")
      local workspace = require("pide.workspace")

      local repo = make_git_repo(run_dir, "repo")
      local ws_def = assert(workspace.open_default(repo, { silent = true }))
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

      -- Trigger <leader>am via leader guide!
      keys.arm_leader_seq()
      assert(keys.is_armed() == true)
      vim.api.nvim_feedkeys("m", "x", false)

      local wiz = assert(merge_wizard.current(), "wizard must open via <leader>am")
      assert(wiz.step == 1)
      assert(vim.api.nvim_buf_get_name(wiz.frame.buf):find("pide://merge", 1, true))
      assert(vim.wo[wiz.frame.win].winfixbuf == true)
      assert(vim.bo[wiz.frame.buf].modifiable == false)
      assert(vim.wo[wiz.frame.win].cursorline == true)

      local step1_text = table.concat(vim.api.nvim_buf_get_lines(wiz.frame.buf, 0, -1, false), "\n")
      assert(step1_text:find(merge_wizard.BANNER, 1, true))
      assert(step1_text:find("IdeaOne", 1, true) and step1_text:find("IdeaTwo", 1, true))

      -- Pressing <CR> with 0 or 1 selected stays blocked on Step 1.
      vim.api.nvim_feedkeys("\r", "x", false)
      assert(wiz.step == 1, "0 sources must stay on Step 1")
      vim.api.nvim_feedkeys(" ", "x", false)
      vim.api.nvim_feedkeys("\r", "x", false)
      assert(wiz.step == 1, "1 source must stay on Step 1")

      -- Select 2nd source across workspaces and advance to Step 2.
      vim.api.nvim_feedkeys("j ", "x", false)
      vim.api.nvim_feedkeys("\r", "x", false)
      assert(wiz.step == 2, "2 sources must advance to Step 2")

      local step2_text = table.concat(vim.api.nvim_buf_get_lines(wiz.frame.buf, 0, -1, false), "\n")
      assert(step2_text:find("Handoff", 1, true))
      assert(step2_text:find(merge_wizard.BANNER, 1, true))
      assert(step2_text:find("<select with w>", 1, true))

      -- Cross-workspace Step 2 without target blocks <CR>.
      vim.api.nvim_feedkeys("\r", "x", false)
      assert(wiz.step == 2, "cross-workspace merge must require target before Step 3")

      -- Pick Model via `M`, Thinking via `T`, and Target Workspace via `w`.
      vim.api.nvim_feedkeys("M", "x", false)
      assert(wiz.picker ~= nil and wiz.picker.is_open())
      vim.api.nvim_feedkeys("j\r", "x", false)
      assert(wiz.model == "claude-opus-4-5")

      vim.api.nvim_feedkeys("T", "x", false)
      assert(wiz.picker ~= nil and wiz.picker.is_open())
      vim.api.nvim_feedkeys("jjjjj\r", "x", false)
      assert(wiz.thinking == "xhigh")

      vim.api.nvim_feedkeys("w", "x", false)
      assert(wiz.picker ~= nil and wiz.picker.is_open())
      vim.api.nvim_feedkeys("j\r", "x", false)
      assert(wiz.target_mode == "existing" and wiz.target_ws_id == ws_man.id)

      -- Advance to Step 3 (Pi generates 7-section summary).
      vim.api.nvim_feedkeys("\r", "x", false)
      assert(wiz.step == 3, "Step 2 with valid target must advance to Step 3")
      assert(wiz.summary_result.source == "pi")
      assert_all_sections(wiz.summary_text)

      -- Edit summary via `e` multi-line float, test native insert <CR>, save via :PideSend.
      vim.api.nvim_feedkeys("e", "x", false)
      local editor = assert(wiz.editor)
      assert(editor.is_open() and vim.bo[editor.buf].modifiable == true)
      local editor_cfg = vim.api.nvim_win_get_config(editor.win)
      local footer_txt = type(editor_cfg.footer) == "table" and editor_cfg.footer[1][1]
        or tostring(editor_cfg.footer or "")
      assert(footer_txt:find(":PideSend", 1, true))

      local before_lines = vim.api.nvim_buf_line_count(editor.buf)
      -- Insert a newline with native <CR> in Insert mode and type a custom note.
      vim.api.nvim_feedkeys("GoCUSTOM_WIZARD_EDIT\rSECOND_LINE\27", "x", false)
      assert(vim.api.nvim_buf_line_count(editor.buf) >= before_lines + 2)
      vim.cmd("PideSend")
      assert(wiz.editor == nil)
      assert(wiz.summary_edited == true)
      assert(wiz.summary_text:find("CUSTOM_WIZARD_EDIT", 1, true))
      assert(wiz.summary_text:find("SECOND_LINE", 1, true))

      local step3_text = table.concat(vim.api.nvim_buf_get_lines(wiz.frame.buf, 0, -1, false), "\n")
      assert(step3_text:find("CUSTOM_WIZARD_EDIT", 1, true))
      assert(step3_text:find("Edited", 1, true))

      -- Cancel with `q`: restores exact pre-entry code file and cursor with zero mutations.
      vim.api.nvim_feedkeys("q", "x", false)
      assert(merge_wizard.current() == nil)
      assert(view_stack.depth() == 0)
      assert(vim.api.nvim_get_current_buf() == code_buf)
      local cur = vim.api.nvim_win_get_cursor(0)
      assert(cur[1] == 3 and cur[2] == 2)
      assert(#thread.list() == 2)

      -- Re-open via `⋯` menu ("merge"), create a brand-new Managed Workspace via `w`, confirm!
      local more_picker = assert(menus.open_more_menu())
      -- Items: 1 new_thread, 2 fork, 3 merge.
      vim.api.nvim_feedkeys("jj\r", "x", false)
      assert(not more_picker.is_open())

      local wiz2 = assert(merge_wizard.current(), "wizard must open from ⋯ menu")
      local origin_tab = vim.api.nvim_get_current_tabpage()
      vim.api.nvim_feedkeys(" j \r", "x", false)
      assert(wiz2.step == 2)

      -- Pick "Create new Managed Workspace..." (last item in target picker).
      vim.api.nvim_feedkeys("w", "x", false)
      assert(wiz2.picker ~= nil and wiz2.picker.is_open())
      vim.api.nvim_feedkeys("jj\r", "x", false)
      -- First input float: Workspace name.
      assert(wiz2.picker ~= nil and wiz2.picker.is_open())
      vim.api.nvim_buf_set_lines(wiz2.picker.buf, 0, -1, false, { "wizard-managed" })
      wiz2.picker.submit()
      -- Second input float: Base Ref (default HEAD).
      assert(wiz2.picker ~= nil and wiz2.picker.is_open())
      wiz2.picker.submit()
      assert(wiz2.target_mode == "managed")
      assert(wiz2.managed_spec and wiz2.managed_spec.name == "wizard-managed")

      -- Advance to Step 3 and confirm with <CR>.
      vim.api.nvim_feedkeys("\r", "x", false)
      assert(wiz2.step == 3)
      vim.api.nvim_feedkeys("\r", "x", false)

      local created = assert(wiz2.created_thread)
      assert(created.origin == "merge" and created.strategy == "handoff")
      assert(created.status == "idle")
      assert(view_stack.depth(origin_tab) == 0, "origin tabpage stack must be popped cleanly")
      assert(workspace.current().id == created.ws_id)
      assert(workspace.current().kind == "managed")
      assert(views.active_thread_id() == created.id)
    end)
  end
)

test(
  "same-Workspace wizard skips target selection, supports b/<Esc>/<C-x><CR>, and stacks on Tree",
  function()
    with_env("wizard-same", function(run_dir)
      local merge_wizard = require("pide.merge_wizard")
      local thread = require("pide.thread")
      local thread_tree = require("pide.thread_tree")
      local view_stack = require("pide.view_stack")
      local workspace = require("pide.workspace")

      local repo = make_git_repo(run_dir, "repo")
      local ws = assert(workspace.open_default(repo, { silent = true }))
      assert(thread.create({ ws_id = ws.id, title = "SameA" }))
      assert(thread.create({ ws_id = ws.id, title = "SameB" }))

      -- Open Thread Tree first, then press `m` to push pide://merge on top of view_stack.
      local tree = assert(thread_tree.open())
      assert(view_stack.depth() == 1)
      vim.api.nvim_feedkeys("m", "x", false)
      local wiz = assert(merge_wizard.current())
      assert(view_stack.depth() == 2)

      -- Select both same-workspace sources -> Step 2 auto-selects workspace without `w`.
      vim.api.nvim_feedkeys(" j \r", "x", false)
      assert(wiz.step == 2 and wiz.target_mode == "auto" and wiz.target_ws_id == ws.id)
      local s2_text = table.concat(vim.api.nvim_buf_get_lines(wiz.frame.buf, 0, -1, false), "\n")
      assert(s2_text:find("auto — same workspace", 1, true))

      -- Pressing `w` on same-workspace does not open picker; `<CR>` proceeds straight to Step 3.
      vim.api.nvim_feedkeys("w", "x", false)
      assert(wiz.picker == nil)
      vim.api.nvim_feedkeys("\r", "x", false)
      assert(wiz.step == 3)

      -- Pressing `e` then editing + `<Esc>` cancels without changing summary_text.
      local before_summary = wiz.summary_text
      vim.api.nvim_feedkeys("e", "x", false)
      assert(wiz.editor ~= nil and wiz.editor.is_open())
      vim.api.nvim_feedkeys("GoDISCARD_ME\27\27", "x", false)
      assert(wiz.editor == nil)
      assert(wiz.summary_text == before_summary and wiz.summary_edited == false)

      -- Pressing `e` then saving via ADR-0004 fallback `<C-x><CR>` persists revision.
      vim.api.nvim_feedkeys("e", "x", false)
      assert(wiz.editor ~= nil and wiz.editor.is_open())
      local save_keys =
        vim.api.nvim_replace_termcodes("GoSAVED_FALLBACK<C-x><CR>", true, false, true)
      vim.api.nvim_feedkeys(save_keys, "x", false)
      assert(wiz.editor == nil)
      assert(wiz.summary_edited == true and wiz.summary_text:find("SAVED_FALLBACK", 1, true))

      -- Back navigation: Step 3 -> Step 2 -> Step 1, then cancel pops back to Thread Tree.
      vim.api.nvim_feedkeys("b", "x", false)
      assert(wiz.step == 2)
      vim.api.nvim_feedkeys("b", "x", false)
      assert(wiz.step == 1)
      vim.api.nvim_feedkeys("q", "x", false)
      assert(merge_wizard.current() == nil)
      assert(view_stack.depth() == 1 and view_stack.top() == tree.frame)
    end)
  end
)

test(
  "comment collection isolates unselected Threads and keeps selected-Thread and draft comments",
  function()
    with_env("comment-filter", function(run_dir)
      local comments = require("pide.comments")
      local merge_collect = require("pide.merge_collect")
      local merge_format = require("pide.merge_format")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local repo = make_git_repo(run_dir, "repo")
      local ws = assert(workspace.open_default(repo, { silent = true }))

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

      local bundle = merge_collect.collect_bundle({ s1, s2 })
      local template = merge_format.build_template_summary(bundle)
      local links = table.concat(bundle.evidence_links, "\n")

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
      assert(links:find(c_sel.id, 1, true) and links:find(c_draft.id, 1, true))
      assert(not links:find(c_other.id, 1, true) and not links:find(c_other_draft.id, 1, true))
    end)
  end
)

test("incomplete Pi output and user cancellation fall back cleanly with notification", function()
  with_env("pi-validate", function(run_dir)
    local merge = require("pide.merge")
    local merge_format = require("pide.merge_format")
    local merge_summary = require("pide.merge_summary")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local repo = make_git_repo(run_dir, "repo")
    local ws = assert(workspace.open_default(repo, { silent = true }))
    local s1 = assert(thread.create({
      ws_id = ws.id,
      title = "ValOne",
      messages = {
        { role = "user", text = "Goal" },
        { role = "assistant", text = "Done one" },
      },
    }))
    local s2 = assert(thread.create({
      ws_id = ws.id,
      title = "ValTwo",
      messages = {
        { role = "user", text = "Goal" },
        { role = "assistant", text = "Done two" },
      },
    }))

    local partial_rules = run_dir .. "/partial_rules.json"
    vim.fn.writefile({
      vim.json.encode({
        default = "## Shared Goal\n- Missing the remaining 6 headings",
      }),
    }, partial_rules)

    local notices = {}
    local orig_notify = vim.notify
    vim.notify = function(msg, level)
      table.insert(notices, { msg = tostring(msg), level = level })
    end

    local ok, err = pcall(function()
      local child, merge_err, info = merge.merge_threads({
        source_ids = { s1.id, s2.id },
        summary_command = { "python3", "-u", MOCK_PI, "--reply-rules", partial_rules },
        open_tab = false,
      })
      assert(child ~= nil, tostring(merge_err))
      assert(info.summary.source == "template")
      assert(info.summary.fallback == true)
      assert(info.summary.fallback_reason == "incomplete Pi summary sections")
      assert_all_sections(info.summary.text)

      local saw_notice = false
      for _, n in ipairs(notices) do
        if n.msg:find("Handoff summary fell back to template:", 1, true) then
          saw_notice = true
          break
        end
      end
      assert(saw_notice, "merge_threads must notify when summary falls back to template")

      -- Chinese 7-section headings satisfy merge_format.has_required_sections.
      local zh_summary = table.concat({
        "## 共同目标",
        "- 合并目标",
        "## 各来源结论",
        "- 结论",
        "## 关键决策",
        "- 决策",
        "## 验证证据",
        "- 证据",
        "## 未决项",
        "- 无",
        "## 冲突与假设",
        "- 仅合并上下文",
        "## 产物与来源链接",
        "- pide://thread/t-1",
      }, "\n")
      assert(merge_format.has_required_sections(zh_summary) == true)
      assert(merge_format.has_required_sections("## Shared Goal\n- only one") == false)

      -- Simulated <C-c> interrupt during synthesis (`vim.wait` returns `false, -2`) reports
      -- cancelled rather than timeout.
      local slow_rules = run_dir .. "/slow_rules.json"
      vim.fn.writefile({
        vim.json.encode({
          rules = {
            { delay_ms = 2000, reply = "never reached" },
          },
        }),
      }, slow_rules)
      local bundle = merge_summary.collect_bundle({ s1, s2 })
      local orig_wait = vim.wait
      vim.wait = function(ms, cond, interval)
        if interval == 15 then
          return false, -2
        end
        return orig_wait(ms, cond, interval)
      end
      local ok_cancel, cancel_res = pcall(merge_summary.generate_summary, bundle, {
        command = { "python3", "-u", MOCK_PI, "--reply-rules", slow_rules },
        timeout_ms = 5000,
      })
      vim.wait = orig_wait
      assert(ok_cancel, tostring(cancel_res))
      assert(cancel_res.fallback == true and cancel_res.source == "template")
      assert(
        cancel_res.fallback_reason == "summary synthesis cancelled",
        "expected cancelled reason, got: " .. tostring(cancel_res.fallback_reason)
      )
    end)

    vim.notify = orig_notify
    if not ok then
      error(err)
    end
  end)
end)

test(
  "first prompt renders handoff once without duplicate header; non-merge handoff_injected is nil",
  function()
    with_env("no-dup-render", function(run_dir)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local transcript_format = require("pide.transcript_format")
      local workspace = require("pide.workspace")

      local repo = make_git_repo(run_dir, "repo")
      local ws = assert(workspace.open_default(repo, { silent = true }))

      local s1 = assert(thread.create({ ws_id = ws.id, title = "PlainA" }))
      local s2 = assert(thread.create({ ws_id = ws.id, title = "PlainB" }))
      assert(s1.handoff_injected == nil, "non-merge thread must keep handoff_injected == nil")
      assert(s2.handoff_injected == nil, "non-merge thread must keep handoff_injected == nil")

      local marker = "SINGLE_RENDER_HANDOFF_99"
      local merged = assert(merge.merge_threads({
        source_ids = { s1.id, s2.id },
        summary_text = "## Shared Goal\n- " .. marker,
        open_tab = false,
      }))
      assert(merged.handoff_injected == false)

      local before_render = table.concat(transcript_format.render_thread_lines(merged), "\n")
      assert(before_render:find("## Handoff Context", 1, true))
      assert(before_render:find(marker, 1, true))

      assert(thread.send(merged.id, "First user question"))
      wait_idle(merged, 2)
      assert(merged.handoff_injected == true)

      local after_render = table.concat(transcript_format.render_thread_lines(merged), "\n")
      assert(
        not after_render:find("## Handoff Context", 1, true),
        "must not render duplicate ## Handoff Context header after first prompt injection"
      )
      local agent_pos = assert(after_render:find("### Agent", 1, true))
      local user_part = after_render:sub(1, agent_pos - 1)
      local _, marker_count = user_part:gsub(marker, "")
      assert(
        marker_count == 1,
        "handoff marker should appear exactly once in user transcript, got: "
          .. tostring(marker_count)
      )
    end)
  end
)

test(
  "model/provider pairing avoids mismatched config provider and empty provider slash prefix",
  function()
    with_env("model-pairing", function(run_dir)
      local agent = require("pide.agent")
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      pide.setup({
        agent = {
          command = { "python3", "-u", MOCK_PI },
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

      -- Empty string provider must never produce `--model "/gpt-5.2"`.
      local client, err = agent.spawn({
        command = { "python3", "-u", MOCK_PI },
        cwd = ws.root,
        no_session = true,
        provider = "",
        model = "gpt-5.2",
      })
      assert(client ~= nil, tostring(err))
      local state, st_err = client:call_sync("get_state", 3000)
      client:stop({ grace_ms = 50, term_ms = 100 })
      assert(type(state) == "table", tostring(st_err))
      assert(state.model.id == "gpt-5.2")
      assert(
        state.model.provider == "mock-provider",
        "empty provider must not produce leading slash in --model (got provider="
          .. tostring(state.model.provider)
          .. ")"
      )
    end)
  end
)

test(
  "empty base_ref input in merge_wizard defaults to HEAD and keeps Managed Workspace target",
  function()
    with_env("empty-base-ref", function(run_dir)
      local merge_wizard = require("pide.merge_wizard")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local repo = make_git_repo(run_dir, "repo")
      local ws_def = assert(workspace.open_default(repo, { silent = true }))
      local ws_man = assert(workspace.create_managed({
        source_root = repo,
        name = "ws-other",
        base_ref = "HEAD",
        silent = true,
      }))
      assert(workspace.switch(ws_def.id))

      assert(thread.create({ ws_id = ws_def.id, title = "CrossA" }))
      assert(thread.create({ ws_id = ws_man.id, title = "CrossB" }))

      local wiz = assert(merge_wizard.open({ skip_pi_summary = true, silent = true }))
      vim.api.nvim_feedkeys(" j \r", "x", false)
      assert(wiz.step == 2)

      -- Open target picker -> select "Create new Managed Workspace...".
      vim.api.nvim_feedkeys("w", "x", false)
      assert(wiz.picker ~= nil and wiz.picker.is_open())
      vim.api.nvim_feedkeys("jj\r", "x", false)

      -- Enter workspace name.
      assert(wiz.picker ~= nil and wiz.picker.is_open())
      vim.api.nvim_buf_set_lines(wiz.picker.buf, 0, -1, false, { "empty-ref-ws" })
      wiz.picker.submit()

      -- Clear base_ref input to empty and submit: must default to HEAD, NOT drop managed target.
      assert(wiz.picker ~= nil and wiz.picker.is_open())
      vim.api.nvim_buf_set_lines(wiz.picker.buf, 0, -1, false, { "" })
      wiz.picker.submit()

      assert(wiz.target_mode == "managed", "empty base_ref must preserve managed workspace mode")
      assert(wiz.managed_spec ~= nil)
      assert(wiz.managed_spec.name == "empty-ref-ws")
      assert(wiz.managed_spec.base_ref == "HEAD")

      -- Advance to Step 3 and verify explicit winbar/footer key hints.
      vim.api.nvim_feedkeys("\r", "x", false)
      assert(wiz.step == 3)
      assert(
        wiz.frame.win_opts.winbar:find(
          "e edit · Enter confirm · b prev step · q cancel",
          1,
          true
        )
      )
      local step3_text = table.concat(vim.api.nvim_buf_get_lines(wiz.frame.buf, 0, -1, false), "\n")
      assert(step3_text:find("b/<BS> prev step", 1, true))
    end)
  end
)

for _, item in ipairs(tests) do
  local ok, err = pcall(item.fn)
  if not ok then
    io.stderr:write("FAIL: " .. item.name .. "\n" .. tostring(err) .. "\n")
    os.exit(1)
  end
  print("PASS: " .. item.name)
end

print(string.format("merge tests passed (%d/%d)", #tests, #tests))
