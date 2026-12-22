--- Integration tests for subagent thread adoption, queue delivery, and creation UI.
local menus = require("pide.menus")
local merge = require("pide.merge")
local review = require("pide.review")
local subagents = require("pide.subagents")
local thread = require("pide.thread")
local transport_pi = require("pide.transport_pi")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local suite = helpers.new_suite("subagents ui")
local test = suite.test
local assert_eq = helpers.assert_eq
local assert_contains = helpers.assert_contains

local CUR_WS = { mode = "current" }

local function wait_status(run_id, expected, timeout_ms)
  helpers.wait_for(
    function()
      return subagents.status(run_id) == expected
    end,
    timeout_ms or 5000,
    string.format(
      "run %s expected status %s, got %s",
      tostring(run_id),
      tostring(expected),
      tostring(subagents.status(run_id))
    )
  )
end

local function with_ui_ws(opts, fn)
  local ws_opts = type(opts) == "string" and { prefix = opts } or vim.deepcopy(opts)
  if ws_opts.skip_git_cache_refresh == nil then
    ws_opts.skip_git_cache_refresh = true
  end
  helpers.with_workspace(ws_opts, fn)
end

local function capture_clients(ctx)
  local clients = {}
  local orig_spawn = transport_pi.spawn
  transport_pi.spawn = function(opts)
    local client, err = orig_spawn(opts)
    if client then
      table.insert(clients, client)
    end
    return client, err
  end
  ctx.on_cleanup("restore transport_pi.spawn", function()
    transport_pi.spawn = orig_spawn
  end)
  return clients
end

local function read_first_user_prompt(session_file)
  local lines = vim.fn.readfile(session_file)
  for i = 2, #lines do
    local entry = vim.json.decode(lines[i])
    if
      type(entry) == "table"
      and entry.type == "message"
      and type(entry.message) == "table"
      and entry.message.role == "user"
    then
      local content = entry.message.content
      if type(content) == "string" then
        return content
      end
      if type(content) == "table" and type(content[1]) == "table" then
        return content[1].text
      end
    end
  end
  return nil
end

local function pick_row_matching(picker, predicate, msg)
  local lines = vim.api.nvim_buf_get_lines(picker.buf, 0, -1, false)
  local target_row = nil
  for i, line in ipairs(lines) do
    if predicate(line) then
      target_row = i
      break
    end
  end
  assert(target_row ~= nil, msg)
  vim.api.nvim_win_set_cursor(picker.win, { target_row, 0 })
  picker.confirm()
end

local function create_branched_thread(ws, title, entry_lineage)
  local sessions_dir = ws.root .. "/.pide/sessions"
  vim.fn.mkdir(sessions_dir, "p")
  local sid = "99999999-aaaa-bbbb-cccc-dddddddddddd"
  local session_path = sessions_dir .. "/2026-04-04T00-00-00Z_" .. sid .. ".jsonl"
  vim.fn.writefile({
    vim.json.encode({ type = "session", version = 3, id = sid, cwd = ws.root }),
    vim.json.encode({
      type = "message",
      id = "e1",
      parentId = vim.NIL,
      message = { role = "user", content = { { type = "text", text = "shared root spec" } } },
    }),
    vim.json.encode({
      type = "message",
      id = "e2",
      parentId = "e1",
      message = {
        role = "assistant",
        content = { { type = "text", text = "root options A and B" } },
      },
    }),
    vim.json.encode({
      type = "message",
      id = "e3a",
      parentId = "e2",
      message = { role = "user", content = { { type = "text", text = "explore branch A" } } },
    }),
    vim.json.encode({
      type = "message",
      id = "e4a",
      parentId = "e3a",
      message = {
        role = "assistant",
        content = { { type = "text", text = "branch A conclusion: use tree-sitter" } },
      },
    }),
    vim.json.encode({
      type = "label",
      id = "la",
      parentId = "e4a",
      targetId = "e4a",
      label = "branch-a",
    }),
    vim.json.encode({
      type = "message",
      id = "e3b",
      parentId = "e2",
      message = { role = "user", content = { { type = "text", text = "explore branch B" } } },
    }),
    vim.json.encode({
      type = "message",
      id = "e4b",
      parentId = "e3b",
      message = {
        role = "assistant",
        content = { { type = "text", text = "branch B conclusion: use regex" } },
      },
    }),
    vim.json.encode({
      type = "label",
      id = "lb",
      parentId = "e4b",
      targetId = "e4b",
      label = "branch-b",
    }),
  }, session_path)

  return assert(thread.create({
    ws_id = ws.id,
    title = title or "BranchedResearch",
    backend_session_id = sid,
    session_file = session_path,
    leaf_entry_id = "e4b",
    entry_lineage = entry_lineage,
  }))
end

local function create_merged_thread(ws)
  local th_a = assert(thread.create({
    ws_id = ws.id,
    title = "BranchAlpha",
    messages = {
      { role = "user", text = "Choose config format" },
      { role = "assistant", text = "Conclusion: use JSON for config storage (app.lua:1)." },
    },
  }))
  local th_b = assert(thread.create({
    ws_id = ws.id,
    title = "BranchBeta",
    messages = {
      { role = "user", text = "Choose config format" },
      { role = "assistant", text = "Conclusion: do not use JSON; use TOML instead (app.lua:2)." },
    },
  }))
  local summary = table.concat({
    "## 1. Common Prefix Reference",
    "- No shared common prefix.",
    "## 2. Per-Source Suffix Conclusions & Evidence",
    "### BranchAlpha",
    "- Use JSON for config storage.",
    "### BranchBeta",
    "- Use TOML for config storage.",
    "## 3. Conflicts & Unresolved Items",
    "- Conflict 1 (config format) — pending user decision",
    "  - Source A conclusion (BranchAlpha): use JSON for config storage",
    "  - Source B conclusion (BranchBeta): use TOML instead",
  }, "\n")
  local merged = assert(merge.merge_threads({
    source_ids = { th_a.id, th_b.id },
    target_ws_id = ws.id,
    summary_text = summary,
    skip_pi_summary = true,
    open_tab = false,
    silent = true,
  }))
  return merged, th_a, th_b
end

local function install_spawn_worktree_spies(ctx)
  local counts = { spawn = 0, worktree = 0 }
  local orig_pi_spawn = transport_pi.spawn
  local orig_create_wt = workspace.create_managed
  transport_pi.spawn = function(...)
    counts.spawn = counts.spawn + 1
    return orig_pi_spawn(...)
  end
  workspace.create_managed = function(...)
    counts.worktree = counts.worktree + 1
    return orig_create_wt(...)
  end
  local function restore()
    transport_pi.spawn = orig_pi_spawn
    workspace.create_managed = orig_create_wt
  end
  ctx.on_cleanup("restore spies", restore)
  return counts, restore
end

-- Thread adoption and system queue delivery

test(
  "thread.adopt_run creates subagent child thread, binds run_binding, and unbinds on stop",
  function()
    with_ui_ws("adopt-basic", function(ctx)
      local ws = ctx.ws
      local parent = assert(thread.create({ ws_id = ws.id, title = "Parent" }))
      local run = assert(subagents.spawn({ goal = "HOLD:adopted-run", workspace = CUR_WS }, {
        source_workspace_id = ws.id,
        execution_workspace_id = ws.id,
        parent_thread_id = parent.id,
      }))

      local child = assert(thread.adopt_run(run.run_id, {
        parent_thread_id = parent.id,
        fork_entry_id = "e-9",
        entry_lineage = { "e-1", "e-9" },
        title = "Worker Child",
      }))
      assert_eq(child.origin, "subagent")
      assert_eq(child.run_id, run.run_id)
      assert_eq(child.parent_id, parent.id)
      assert_eq(child.fork_entry_id, "e-9")
      assert_eq(child.entry_lineage, { "e-1", "e-9" })
      assert_eq(subagents.get(run.run_id).child_thread_id, child.id)
      assert_eq(thread.run_binding(run.run_id), child.id)
      assert_eq(thread.binding_for_thread(child.id), run.run_id)

      assert(thread.stop(child.id))
      assert_eq(subagents.status(run.run_id), "cancelled")
      assert_eq(thread.get(child.id).status, "interrupted")
      assert_eq(thread.run_binding(run.run_id), nil)
    end)
  end
)

test("thread.adopt_run maps all subagent run_status transitions to thread statuses", function()
  with_ui_ws("adopt-status-map", function(ctx)
    local ws = ctx.ws
    local fake_runs, listeners = {}, {}
    local orig = {
      get = subagents.get,
      on_event = subagents.on_event,
      stop = subagents.stop,
      set_child = subagents.set_child_thread_id,
    }
    ctx.on_cleanup("restore subagents stubs", function()
      subagents.get = orig.get
      subagents.on_event = orig.on_event
      subagents.stop = orig.stop
      subagents.set_child_thread_id = orig.set_child
    end)

    subagents.get = function(id)
      return fake_runs[id]
    end
    subagents.on_event = function(fn)
      table.insert(listeners, fn)
      return function() end
    end
    subagents.stop = function()
      return true, nil
    end
    subagents.set_child_thread_id = function(id, tid)
      fake_runs[id].child_thread_id = tid
      return true, nil
    end

    local function emit(id, status)
      fake_runs[id].status = status
      for _, fn in ipairs(listeners) do
        fn({ type = "run_status", run_id = id, status = status })
      end
    end

    fake_runs["r-1"] =
      { run_id = "r-1", role = "worker", status = "queued", execution_workspace_id = ws.id }
    local th1 = assert(thread.adopt_run("r-1"))
    assert_eq(th1.status, "idle")
    emit("r-1", "running")
    assert_eq(th1.status, "running")
    emit("r-1", "budget_summarizing")
    assert_eq(th1.status, "running")
    emit("r-1", "budget_exhausted")
    assert_eq(th1.status, "unread")
    assert_eq(thread.run_binding("r-1"), nil)

    for _, case in ipairs({
      { id = "r-2", to = "completed", expected = "unread" },
      { id = "r-3", to = "failed", expected = "failed" },
      { id = "r-4", to = "cancelled", expected = "interrupted" },
    }) do
      fake_runs[case.id] = {
        run_id = case.id,
        role = "worker",
        status = "running",
        execution_workspace_id = ws.id,
      }
      local th = assert(thread.adopt_run(case.id))
      emit(case.id, case.to)
      assert_eq(th.status, case.expected)
    end
  end)
end)

test("thread.adopt_run rolls back by stopping run as failed on adopt errors", function()
  with_ui_ws("adopt-rollback", function(ctx)
    local ws = ctx.ws
    local run = assert(
      subagents.spawn({ goal = "HOLD:rb-ro", workspace = CUR_WS }, { source_workspace_id = ws.id })
    )
    local orig_read_only = ws.store.read_only
    ctx.on_cleanup("restore ws.store.read_only", function()
      ws.store.read_only = orig_read_only
    end)
    ws.store.read_only = true
    local child, ro_err = thread.adopt_run(run.run_id, { execution_workspace_id = ws.id })
    ws.store.read_only = orig_read_only

    assert_eq(child, nil)
    assert_eq(ro_err, "read_only")
    assert_eq(subagents.status(run.run_id), "failed")
    assert_eq(subagents.get(run.run_id).child_thread_id, nil)
    assert_eq(#thread.list(ws.id), 0)

    local stopped_id, stopped_status = nil, nil
    local orig_stop = subagents.stop
    ctx.on_cleanup("restore subagents.stop", function()
      subagents.stop = orig_stop
    end)
    subagents.stop = function(id, opts)
      stopped_id = id
      stopped_status = opts and opts.status
      return orig_stop(id, opts)
    end
    local miss, miss_err = thread.adopt_run("run-does-not-exist")
    subagents.stop = orig_stop

    assert_eq(miss, nil)
    assert_contains(miss_err, "unknown run")
    assert_eq(stopped_id, "run-does-not-exist")
    assert_eq(stopped_status, "failed")
  end)
end)

test("thread.adopt_run rejects duplicate adoption before and after terminal unbind", function()
  with_ui_ws("adopt-duplicate-guard", function(ctx)
    local ws = ctx.ws
    local run = assert(
      subagents.spawn({ goal = "HOLD:dup", workspace = CUR_WS }, { source_workspace_id = ws.id })
    )
    local child = assert(thread.adopt_run(run.run_id, { execution_workspace_id = ws.id }))
    local dup1, err1 = thread.adopt_run(run.run_id, { execution_workspace_id = ws.id })
    assert_eq(dup1, nil)
    assert_contains(err1, "already adopted")

    assert(thread.stop(child.id))
    assert_eq(thread.run_binding(run.run_id), nil)
    local dup2, err2 = thread.adopt_run(run.run_id, { execution_workspace_id = ws.id })
    assert_eq(dup2, nil)
    assert_contains(err2, "already adopted")
    assert_eq(#thread.list(ws.id), 1)
  end)
end)

test(
  "adopted child thread syncs transcript from session_file on background and foreground completion",
  function()
    with_ui_ws({
      prefix = "adopt-transcript-sync",
      reply_rules = {
        rules = {
          { contains = "bg transcript goal", reply = "subagent background answer" },
          {
            contains = "fg live transcript goal",
            gate = "fg-live",
            reply = "foreground live reply",
          },
        },
      },
    }, function(ctx)
      local ws = ctx.ws
      local clients = capture_clients(ctx)
      local parent = assert(thread.create({ ws_id = ws.id, title = "ParentHost" }))

      local bg_run = assert(
        subagents.spawn(
          { goal = "bg transcript goal", workspace = CUR_WS },
          { source_workspace_id = ws.id, parent_thread_id = parent.id }
        )
      )
      local bg_child = assert(thread.adopt_run(bg_run.run_id, { parent_thread_id = parent.id }))
      wait_status(bg_run.run_id, "completed")
      assert(ui.open_thread(bg_child.id))
      assert_contains(
        helpers.buf_text(assert(ui.buffers.get_buffers(bg_child.id)).tbuf),
        "subagent background answer"
      )

      local transcript_events = {}
      ctx.on_cleanup(
        "unsub",
        thread.on_event(function(ev)
          if ev and ev.type == "transcript_updated" then
            table.insert(transcript_events, ev.thread_id)
          end
        end)
      )

      local fg_form = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        task = {
          goal = "fg live transcript goal",
          foreground = true,
          workspace = { mode = "current", ws_id = ws.id },
        },
      }))
      local fg_res = assert(fg_form.submit())
      assert_eq(ui.active_thread_id(), fg_res.thread.id)
      assert(helpers.release_gate(clients[#clients], "fg-live"))
      wait_status(fg_res.run.run_id, "completed")

      assert_contains(transcript_events, fg_res.thread.id)
      assert_contains(
        helpers.buf_text(assert(ui.buffers.get_buffers(fg_res.thread.id)).tbuf),
        "foreground live reply"
      )
    end)
  end
)

test(
  "completed run_result enqueues into parent queue.system without LLM calls and marks orphans",
  function()
    with_ui_ws("subagent-run-result-system", function(ctx)
      local ws = ctx.ws
      local parent = assert(thread.create({ ws_id = ws.id, title = "Parent" }))

      local r1 = assert(subagents.spawn({
        goal = "EDIT:sub_out.txt:hello subagent",
        dedupe_key = "sub-key-1",
        workspace = CUR_WS,
      }, { source_workspace_id = ws.id, parent_thread_id = parent.id }))
      wait_status(r1.run_id, "completed")
      assert_eq(parent.backend_session_id, nil)
      assert_eq(#parent.queue.system, 1)
      assert_eq(parent.queue.system[1].dedupe_key, "sub-key-1")
      assert_contains(parent.queue.system[1].evidence, "sub_out.txt")

      local r2 = assert(
        subagents.spawn(
          { goal = "fallback dedupe", workspace = CUR_WS },
          { source_workspace_id = ws.id, parent_thread_id = parent.id }
        )
      )
      wait_status(r2.run_id, "completed")
      assert_eq(parent.queue.system[2].dedupe_key, "run_result:" .. r2.run_id)

      local orphan = assert(
        subagents.spawn(
          { goal = "orphaned parent", workspace = CUR_WS },
          { source_workspace_id = ws.id, parent_thread_id = "th-missing-parent" }
        )
      )
      wait_status(orphan.run_id, "completed")
      assert_eq(subagents.get(orphan.run_id).orphaned, true)

      assert(thread.send(parent.id, "consume results"))
      helpers.wait_for(function()
        return parent.status == "idle" and #parent.messages == 2
      end)
      assert_contains(parent.messages[1].text, '"sub-key-1"')
      assert_eq(parent.queue.system[1].delivered, true)
      assert_eq(parent.queue.system[2].delivered, true)
    end)
  end
)

test(
  "cancelled and budget_exhausted run_result enqueue into parent queue.system without LLM calls",
  function()
    with_ui_ws({
      prefix = "subagent-non-completed-system",
      reply_rules = {
        rules = {
          {
            contains = "budget turns parent task",
            turns = { { reply = "step 1" }, { reply = "step 2", gate = "parent-budget" } },
          },
          { contains = "[pide budget limit reached]", reply = "partial budget summary" },
        },
      },
    }, function(ctx)
      local ws = ctx.ws
      local clients = capture_clients(ctx)
      local parent = assert(thread.create({ ws_id = ws.id, title = "ParentNonCompleted" }))

      local cancel_run = assert(
        subagents.spawn(
          { goal = "HOLD:cancel-sys", dedupe_key = "sub-cancelled-1", workspace = CUR_WS },
          { source_workspace_id = ws.id, parent_thread_id = parent.id }
        )
      )
      assert(subagents.stop(cancel_run.run_id))
      wait_status(cancel_run.run_id, "cancelled")

      assert_eq(parent.backend_session_id, nil)
      assert_eq(#parent.queue.system, 1)
      assert_contains(parent.queue.system[1].text, "status=cancelled")

      local budget_run = assert(
        subagents.spawn(
          { goal = "budget turns parent task", dedupe_key = "sub-budget-1", workspace = CUR_WS },
          {
            source_workspace_id = ws.id,
            parent_thread_id = parent.id,
            budget = { max_turns = 1, summary_timeout_ms = 3000 },
          }
        )
      )
      wait_status(budget_run.run_id, "budget_summarizing")
      assert(helpers.release_gate(clients[#clients], "parent-budget"))
      wait_status(budget_run.run_id, "budget_exhausted")

      assert_eq(parent.backend_session_id, nil)
      assert_eq(#parent.queue.system, 2)
      assert_contains(
        parent.queue.system[2].text,
        "status=budget_exhausted\npartial budget summary"
      )
      assert_eq(parent.queue.system[2].partial, true)
    end)
  end
)

-- Creation float, capabilities, pickers, conflict choices, and fanout UI

test(
  "ui.open_subagent_create edits fields via keyboard and respects background vs foreground",
  function()
    with_ui_ws("subagent-create-float", function(ctx)
      local ws = ctx.ws
      vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
      local code_win = vim.api.nvim_get_current_win()
      local parent = assert(thread.create({ ws_id = ws.id, title = "OriginParent" }))

      local bg_form = assert(ui.open_subagent_create({ parent_thread_id = parent.id }))
      assert_contains(select(2, bg_form.submit()), "goal")
      assert_eq(bg_form.is_open(), true)

      vim.api.nvim_win_set_cursor(bg_form.win, { bg_form.field_rows.goal, 0 })
      bg_form.edit_current()
      local goal_input = assert(ui.floats.active_floats()[2])
      vim.api.nvim_buf_set_lines(goal_input.buf, 0, -1, false, { "background task goal" })
      goal_input.submit()

      vim.api.nvim_win_set_cursor(bg_form.win, { bg_form.field_rows.role, 0 })
      vim.api.nvim_feedkeys(" ", "x", false)
      vim.api.nvim_win_set_cursor(bg_form.win, { bg_form.field_rows.workspace, 0 })
      vim.api.nvim_feedkeys(" ", "x", false)
      assert(bg_form.set_field("tools", "read, grep"))
      assert(bg_form.set_field("skills", "review-checklist"))

      local res_bg = assert(bg_form.submit())
      assert_eq(res_bg.task_package.role, "reviewer")
      assert_eq(res_bg.task_package.tools, { "read", "grep" })
      assert_eq(vim.api.nvim_get_current_win(), code_win)
      assert_eq(ui.active_thread_id(), nil)
      wait_status(res_bg.run.run_id, "completed")
      assert_eq(thread.get(res_bg.thread.id).status, "unread")

      local fg_form = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        task = {
          goal = "foreground task goal",
          foreground = true,
          workspace = { mode = "current", ws_id = ws.id },
        },
      }))
      local res_fg = assert(fg_form.submit())
      assert_eq(ui.active_thread_id(), res_fg.thread.id)
      wait_status(res_fg.run.run_id, "completed")
    end)
  end
)

test("ui.open_subagent_create clears stale fork_entry_id when leaving fork context_mode", function()
  with_ui_ws("subagent-create-fork-clear", function(ctx)
    local ws = ctx.ws
    local parent = assert(thread.create({ ws_id = ws.id, title = "ForkClearHost" }))
    local orig_caps = subagents.capabilities
    subagents.capabilities = function(provider_name)
      local caps = orig_caps(provider_name)
      caps.optional.context_modes = { "fresh", "fork", "compact" }
      return caps
    end
    ctx.on_cleanup("restore capabilities", function()
      subagents.capabilities = orig_caps
    end)

    local form = assert(ui.open_subagent_create({
      parent_thread_id = parent.id,
      source_workspace_id = ws.id,
      task = {
        goal = "fork clear check",
        context_mode = "fork",
        fork_entry_id = "e-stale",
        workspace = { mode = "current", ws_id = ws.id },
      },
    }))
    assert_eq(form.get_state().fork_entry_id, "e-stale")

    vim.api.nvim_win_set_cursor(form.win, { form.field_rows.context_mode, 0 })
    vim.api.nvim_feedkeys(" ", "x", false)
    assert_eq(form.get_state().context_mode, "compact")
    assert_eq(form.get_state().fork_entry_id, nil)
    vim.api.nvim_feedkeys(" ", "x", false)
    assert_eq(form.get_state().context_mode, "fresh")

    local res = assert(form.submit())
    assert_eq(res.task_package.fork_entry_id, nil)
    wait_status(res.run.run_id, "completed")
  end)
end)

test(
  "ui.open_subagent_create current workspace mode bypasses opts.execution_workspace_id",
  function()
    with_ui_ws("subagent-create-current-ws", function(ctx)
      local ws = ctx.ws
      local ws2 = assert(workspace.create_managed({
        source_root = ws.root,
        name = "wt-default",
        branch = "feat/wt-default",
        worktree_base = ctx.run_dir .. "/worktrees",
        silent = true,
      }))
      local parent = assert(thread.create({ ws_id = ws.id, title = "PickerHost" }))

      local form1 = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_workspace_id = ws.id,
        execution_workspace_id = ws2.id,
        task = { goal = "current without ws_id", workspace = { mode = "current" } },
      }))
      local res1 = assert(form1.submit())
      assert_eq(res1.run.execution_workspace_id, ws.id)
      wait_status(res1.run.run_id, "completed")

      local form2 = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_workspace_id = ws.id,
        execution_workspace_id = ws2.id,
        task = { goal = "picker toggle precedence" },
      }))
      vim.api.nvim_win_set_cursor(form2.win, { form2.field_rows.workspace, 0 })
      vim.api.nvim_feedkeys(" ", "x", false)
      assert_eq(form2.get_state().workspace.mode, "current")
      local res2 = assert(form2.submit())
      assert_eq(res2.run.execution_workspace_id, ws.id)
      wait_status(res2.run.run_id, "completed")
    end)
  end
)

test(
  "ui.open_subagent_create offers isolated worktree when supported and falls back when unsupported",
  function()
    with_ui_ws("subagent-create-worktree-cap", function(ctx)
      local ws = ctx.ws
      local parent = assert(thread.create({ ws_id = ws.id, title = "WorktreeCapHost" }))

      local form_wt = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_workspace_id = ws.id,
        task = { goal = "isolated worktree" },
      }))
      vim.api.nvim_win_set_cursor(form_wt.win, { form_wt.field_rows.workspace, 0 })
      form_wt.edit_current()
      local picker_wt = assert(ui.floats.active_floats()[2])
      assert_contains(helpers.buf_text(picker_wt.buf), "worktree (isolated)")
      picker_wt.close()
      local res_wt = assert(form_wt.submit())
      assert(res_wt.run.execution_workspace_id ~= ws.id)
      wait_status(res_wt.run.run_id, "completed")

      local orig_caps = subagents.capabilities
      subagents.capabilities = function(provider_name)
        local caps = orig_caps(provider_name)
        caps.optional.worktree = false
        return caps
      end
      ctx.on_cleanup("restore caps", function()
        subagents.capabilities = orig_caps
      end)

      local notices = {}
      vim.notify = function(msg)
        table.insert(notices, tostring(msg))
      end
      local form_no = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_workspace_id = ws.id,
        task = { goal = "fallback no worktree" },
      }))
      assert_contains(helpers.buf_text(form_no.buf), "worktree unavailable")
      local res_no = assert(form_no.submit())
      assert_eq(res_no.run.execution_workspace_id, ws.id)
      assert_contains(table.concat(notices, "\n"), "Worktree isolation unavailable")
      wait_status(res_no.run.run_id, "completed")
    end)
  end
)

test(":PideSubagent and actions menu open the subagent creation float", function()
  with_ui_ws("subagent-entrypoints", function(ctx)
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "MenuHost" }))
    assert(ui.open_thread(th.id))

    vim.cmd("PideSubagent")
    local cmd_floats = ui.floats.active_floats()
    assert_eq(#cmd_floats, 1)
    assert_contains(helpers.buf_text(cmd_floats[1].buf), "Goal:")
    cmd_floats[1].close()

    local menu = assert(menus.open_more_menu(th.id))
    pick_row_matching(menu, function(line)
      return line:find("Create subagent", 1, true) ~= nil
    end, "more menu must include Create subagent")
    local open_floats = ui.floats.active_floats()
    assert_eq(#open_floats, 1)
    assert_contains(helpers.buf_text(open_floats[1].buf), "Spawn Subagent")
    open_floats[1].close()
  end)
end)

test(
  "ui.open_subagent_create restricts context_mode and rejects mid-form capability fallback",
  function()
    with_ui_ws("subagent-context-mode-ui", function(ctx)
      local ws = ctx.ws
      local parent = assert(thread.create({ ws_id = ws.id, title = "CapHost" }))

      local native_form = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_workspace_id = ws.id,
        task = {
          goal = "Keep native goal",
          context_mode = "fork",
          fork_entry_id = "e-1",
          workspace = { mode = "current", ws_id = ws.id },
        },
      }))
      assert_eq(native_form.get_state().context_mode, "fresh")
      assert_eq(native_form.get_state().fork_entry_id, nil)
      assert_contains(
        select(2, native_form.set_field("context_mode", "compact")),
        "unsupported context_mode"
      )
      native_form.close()

      local allow_extended = true
      local orig_caps = subagents.capabilities
      subagents.capabilities = function(provider_name)
        local caps = orig_caps(provider_name)
        if allow_extended then
          caps.optional.context_modes = { "fresh", "fork", "compact" }
        end
        return caps
      end
      ctx.on_cleanup("restore caps", function()
        subagents.capabilities = orig_caps
      end)

      local fb_form = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_workspace_id = ws.id,
        task = {
          goal = "Preserved across fallback",
          context_mode = "fork",
          fork_entry_id = "e-42",
          workspace = { mode = "current", ws_id = ws.id },
        },
      }))
      allow_extended = false
      assert_contains(select(2, fb_form.submit()), "unsupported context_mode")
      assert_eq(fb_form.is_open(), true)
      assert_eq(fb_form.get_state().goal, "Preserved across fallback")

      vim.api.nvim_win_set_cursor(fb_form.win, { fb_form.field_rows.context_mode, 0 })
      vim.api.nvim_feedkeys(" ", "x", false)
      local ok_res = assert(fb_form.submit())
      assert_eq(ok_res.task_package.context_mode, "fresh")
      wait_status(ok_res.run.run_id, "completed")
    end)
  end
)

test(
  "ui.open_subagent_create presents actionable workspace conflict choices without silent cwd swap",
  function()
    with_ui_ws("subagent-ui-conflict-choices", function(ctx)
      local ws_a = ctx.ws
      local ws_b = assert(workspace.create_managed({
        source_root = ws_a.root,
        name = "exec-tree-b",
        branch = "feat/exec-tree-b",
        base_ref = "HEAD",
        silent = true,
      }))
      assert(workspace.switch(ws_a.id))
      local parent = assert(thread.create({ ws_id = ws_a.id, title = "ConflictHost" }))
      vim.fn.mkdir(ws_a.root .. "/notes", "p")
      vim.fn.writefile({ "needed" }, ws_a.root .. "/notes/spec.md")

      local seen_cwds = {}
      local orig_spawn = transport_pi.spawn
      transport_pi.spawn = function(opts)
        table.insert(seen_cwds, opts.cwd)
        return orig_spawn(opts)
      end
      ctx.on_cleanup("restore spawn", function()
        transport_pi.spawn = orig_spawn
      end)

      local spawned = {}
      local form = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_workspace_id = ws_a.id,
        task = {
          goal = "conflict choice test",
          attachments = { { kind = "artifact", path = "notes/spec.md" } },
          workspace = { mode = "worktree", ws_id = ws_b.id },
        },
        on_spawn = function(res)
          table.insert(spawned, res)
        end,
      }))

      assert_eq(select(2, form.submit()).code, "workspace_input_conflict")
      pick_row_matching(ui.floats.active_floats()[2], function(l)
        return l:find("Cancel", 1, true) ~= nil
      end, "expected Cancel choice")
      assert_eq(form.is_open(), true)
      assert_eq(#seen_cwds, 0)

      assert_eq(select(2, form.submit()).code, "workspace_input_conflict")
      pick_row_matching(ui.floats.active_floats()[2], function(l)
        return l:find("Continue in execution workspace", 1, true) ~= nil
      end, "expected Continue choice")
      assert_eq(spawned[1].run.execution_workspace_id, ws_b.id)
      assert(util.path_eq(seen_cwds[1], ws_b.root))
      wait_status(spawned[1].run.run_id, "completed")

      local form2 = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_workspace_id = ws_a.id,
        task = {
          goal = "explicit share A",
          attachments = { { kind = "artifact", path = "notes/spec.md" } },
          workspace = { mode = "worktree", ws_id = ws_b.id },
        },
        on_spawn = function(res)
          table.insert(spawned, res)
        end,
      }))
      assert_eq(select(2, form2.submit()).code, "workspace_input_conflict")
      pick_row_matching(ui.floats.active_floats()[2], function(l)
        return l:find("Explicitly share source workspace", 1, true) ~= nil
      end, "expected Share source choice")
      assert_eq(spawned[2].run.execution_workspace_id, ws_a.id)
      assert_eq(spawned[2].run.workspace_resolution.shared_file_warning, true)
      wait_status(spawned[2].run.run_id, "completed")
    end)
  end
)

test(
  "ui.open_subagent_fanout applies shared config to all task packages and adopts child threads",
  function()
    with_ui_ws(
      { prefix = "subagent-create-fanout", files = { ["app.lua"] = { "return 1" } } },
      function(ctx)
        local ws = ctx.ws
        local parent = assert(thread.create({ ws_id = ws.id, title = "FanoutParent" }))
        local bad, bad_err = ui.open_subagent_fanout({ task_packages = {} })
        assert_eq(bad, nil)
        assert_contains(bad_err, "non-empty")

        local form = assert(ui.open_subagent_create({
          parent_thread_id = parent.id,
          source_workspace_id = ws.id,
          task_packages = {
            { goal = "Task alpha", instructions = "Base alpha" },
            { goal = "Task beta", instructions = "Base beta" },
          },
        }))
        assert_eq(form.mode, "fanout")
        assert(form.set_field("thinking", "medium"))
        assert(form.set_field("tools", "read, bash"))
        assert(form.set_field("instructions", "Shared constraint"))

        local res = assert(form.submit())
        assert_eq(res.count, 2)
        assert_eq(#res.errors, 0)
        assert(
          res.spawned[1].run.execution_workspace_id ~= res.spawned[2].run.execution_workspace_id
        )
        assert_eq(res.spawned[1].task_package.tools, { "read", "bash" })
        assert_contains(res.spawned[2].task_package.instructions, "Shared constraint")
        wait_status(res.spawned[1].run.run_id, "completed")
        wait_status(res.spawned[2].run.run_id, "completed")
      end
    )
  end
)

-- Split-skill, branches, merged thread context, and cross-domain depth guards

test("Thread buffer s and more menu s split-skill route through open_subagent_create", function()
  with_ui_ws("subagent-split-skill", function(ctx)
    local ws = ctx.ws
    local parent = assert(thread.create({
      ws_id = ws.id,
      title = "SkillParent",
      messages = {
        { role = "user", entry_id = "u-1", text = "Design auth module" },
        { role = "assistant", entry_id = "a-1", text = "Split token parser and tests" },
      },
      leaf_entry_id = "a-1",
    }))
    assert(ui.open_thread(parent.id))
    ui.buffers.set_composer_text(parent.id, "Implement token parser skill")

    local routed = {}
    local orig_open = ui.open_subagent_create
    ui.open_subagent_create = function(opts)
      table.insert(routed, vim.deepcopy(opts))
      return orig_open(opts)
    end
    ctx.on_cleanup("restore open_subagent_create", function()
      ui.open_subagent_create = orig_open
    end)

    local layout = assert(ui.current_thread_windows())
    vim.api.nvim_set_current_win(layout.twin)
    vim.api.nvim_feedkeys("s", "x", false)
    local form1 = assert(ui.floats.active_floats()[1])
    assert_eq(form1.get_state().goal, "Implement token parser skill")
    assert(form1.set_field("workspace", { mode = "current", ws_id = ws.id }))
    local res1 = assert(form1.submit())
    wait_status(res1.run.run_id, "completed")
    assert_contains(read_first_user_prompt(res1.run.session_file), "Split token parser and tests")

    local menu = assert(menus.open_more_menu(parent.id))
    assert_contains(helpers.buf_text(menu.buf), "[s] Split skill")
    vim.api.nvim_feedkeys("s", "x", false)
    local form2 = assert(ui.floats.active_floats()[1])
    assert(form2.set_field("goal", "Write parser unit tests"))
    assert(form2.set_field("workspace", { mode = "current", ws_id = ws.id }))
    local res2 = assert(form2.submit())
    wait_status(res2.run.run_id, "completed")
    assert_eq(#routed, 2)
    assert_eq(routed[1].split_skill, true)
    assert_eq(routed[2].split_skill, true)
  end)
end)

test("thread.list_branches and build_task_package extract branch cutoff excerpts", function()
  with_ui_ws("subagent-branches-pkg", function(ctx)
    local other = create_branched_thread(ctx.ws)
    local branches = assert(thread.list_branches(other.id))
    assert_eq(#branches, 2)

    local pkg = assert(ui.build_task_package({
      goal = "Continue from branch A cutoff",
      source_thread_id = other.id,
      source_branch_leaf_id = "e4a",
      source_entry_id = "e3a",
    }))
    assert_contains(pkg.source_ref.excerpt, "explore branch A")
    assert_eq(pkg.source_ref.excerpt:find("branch A conclusion", 1, true), nil)
    assert_eq(pkg.source_ref.excerpt:find("branch B", 1, true), nil)
  end)
end)

test(
  "open_subagent_create Source Thread and Branch pickers attach branch context and lineage",
  function()
    with_ui_ws("subagent-source-pickers", function(ctx)
      local ws = ctx.ws
      local parent = assert(thread.create({
        ws_id = ws.id,
        title = "ParentMain",
        messages = { { role = "user", entry_id = "p1", text = "parent seed" } },
        leaf_entry_id = "p1",
      }))
      local other = create_branched_thread(ws, "BranchedResearch", {
        { thread_id = "ancestor-1", entry_id = "anc-1" },
      })

      local form = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_thread_id = parent.id,
        source_entry_id = "p1",
        entry_lineage = { { thread_id = parent.id, entry_id = "p1" } },
        task = {
          goal = "Implement branch A prototype",
          workspace = { mode = "current", ws_id = ws.id },
        },
      }))
      vim.api.nvim_win_set_cursor(form.win, { form.field_rows.source_thread_id, 0 })
      form.edit_current()
      pick_row_matching(ui.floats.active_floats()[2], function(l)
        return l:find("BranchedResearch", 1, true) ~= nil
      end, "expected BranchedResearch")
      vim.api.nvim_win_set_cursor(form.win, { form.field_rows.source_branch, 0 })
      form.edit_current()
      pick_row_matching(ui.floats.active_floats()[2], function(l)
        return l:find("e4a", 1, true) ~= nil and l:find("branch-a", 1, true) ~= nil
      end, "expected branch-a")

      local res = assert(form.submit())
      assert_eq(res.thread.fork_entry_id, nil)
      assert_eq(res.thread.entry_lineage, {
        { thread_id = "ancestor-1", entry_id = "anc-1" },
        { thread_id = other.id, entry_id = "e4a" },
      })
      wait_status(res.run.run_id, "completed")
      local sent = assert(read_first_user_prompt(res.run.session_file))
      assert_contains(sent, "branch=e4a")
      assert_contains(sent, "use tree-sitter")
      assert_eq(sent:find("use regex", 1, true), nil)
      assert_contains(sent, "kind=thread_branch")
    end)
  end
)

test(
  "open_subagent_create displays and sends merged thread summary, lineage, and conflicts",
  function()
    with_ui_ws("subagent-merged-spawn", function(ctx)
      local ws = ctx.ws
      local merged, th_a, th_b = create_merged_thread(ws)

      local pkg = assert(ui.build_task_package({
        goal = "Resolve config trade-offs",
        source_thread_id = merged.id,
      }))
      assert_eq(pkg.source_ref.is_merged, true)
      assert_eq(pkg.source_ref.parent_ids, { th_a.id, th_b.id })
      assert_eq(#pkg.source_ref.unresolved_conflicts, 1)

      local form = assert(ui.open_subagent_create({
        parent_thread_id = merged.id,
        task = {
          goal = "Draft config migration plan",
          workspace = { mode = "current", ws_id = ws.id },
        },
      }))
      assert_contains(helpers.buf_text(form.buf), "merged(2 sources, 1 conflicts)")

      local res = assert(form.submit())
      wait_status(res.run.run_id, "completed")
      local prompt = assert(read_first_user_prompt(res.run.session_file))
      assert_contains(prompt, "merged=true")
      assert_contains(prompt, "Source Context (Merged Thread):")
      assert_contains(prompt, "Unresolved Conflicts:")
      assert_contains(prompt, "Conflict 1 (config format)")
    end)
  end
)

test(
  "max_depth=1 rejects nested form, Reviewer, and Plan delegation without side effects",
  function()
    with_ui_ws("subagent-depth-ui-guards", function(ctx)
      local ws = ctx.ws
      subagents.setup({ max_depth = 1, max_spawns_per_thread = 2 })
      local parent = assert(thread.create({ ws_id = ws.id, title = "RootParent" }))

      local root_form = assert(ui.open_subagent_create({
        parent_thread_id = parent.id,
        source_workspace_id = ws.id,
        task = { goal = "depth one child", workspace = { mode = "current", ws_id = ws.id } },
      }))
      local root_res = assert(root_form.submit())
      wait_status(root_res.run.run_id, "completed")
      local child = root_res.thread
      assert(thread.set_plan(
        child.id,
        thread.new_plan({
          goal = "Child plan",
          items = { { id = "p1", title = "Nested step", status = "pending" } },
        })
      ))

      local spies, restore_spies = install_spawn_worktree_spies(ctx)

      local nested = assert(ui.open_subagent_create({
        parent_thread_id = child.id,
        source_workspace_id = ws.id,
        task = { goal = "nested via form" },
      }))
      assert_contains(select(2, nested.submit()), "max_depth_exceeded")
      nested.close()

      local _, rev_err = review.start_reviewer_run({
        ws_id = ws.id,
        thread_id = child.id,
        scope = { kind = "uncommitted", base_ref = "HEAD" },
        axes = { standards = true, spec = false },
        silent = true,
      })
      assert_contains(rev_err, "max_depth_exceeded")

      local plan_form = assert(ui.open_plan_item_dispatch(child.id, "p1"))
      assert_contains(select(2, plan_form.submit({ interactive = false })), "max_depth_exceeded")
      plan_form.close()
      assert_contains(
        select(2, ui.dispatch_unblocked_plan_steps(child.id, { confirm = true })),
        "max_depth_exceeded"
      )
      assert_eq(spies.spawn, 0)
      assert_eq(spies.worktree, 0)

      restore_spies()
      local second = assert(
        subagents.spawn(
          { goal = "second parent run", workspace = CUR_WS },
          { source_workspace_id = ws.id, parent_thread_id = parent.id }
        )
      )
      wait_status(second.run_id, "completed")
    end)
  end
)

test(
  "standalone thread.fork remains available despite native subagent fresh-only context_modes",
  function()
    with_ui_ws("subagent-standalone-thread-fork", function(ctx)
      local parent = assert(thread.create({ ws_id = ctx.ws.id, title = "ForkHost" }))
      assert(thread.send(parent.id, "seed message for standalone fork"))
      helpers.wait_for(function()
        return parent.status == "idle"
      end)

      local forked, fork_err = thread.fork(parent.id, { title = "StandaloneFork" })
      assert_eq(fork_err, nil)
      assert_eq(forked.origin, "fork")
      assert_eq(forked.parent_id, parent.id)
    end)
  end
)

test("same-thread Source Branch switch updates fork_entry_id and entry_lineage", function()
  with_ui_ws("subagent-same-thread-branch", function(ctx)
    local ws = ctx.ws
    local other = create_branched_thread(ws, "BranchedSame", {
      { thread_id = "ancestor-1", entry_id = "anc-1" },
    })
    local form = assert(ui.open_subagent_create({
      parent_thread_id = other.id,
      source_thread_id = other.id,
      source_entry_id = "e3b",
      entry_lineage = {
        { thread_id = "ancestor-1", entry_id = "anc-1" },
        { thread_id = other.id, entry_id = "e3b" },
      },
      task = {
        goal = "Same-thread branch switch",
        source_thread_id = other.id,
        source_entry_id = "e3b",
        workspace = { mode = "current", ws_id = ws.id },
      },
    }))
    vim.api.nvim_win_set_cursor(form.win, { form.field_rows.source_branch, 0 })
    form.edit_current()
    pick_row_matching(ui.floats.active_floats()[2], function(l)
      return l:find("e4a", 1, true) ~= nil and l:find("branch-a", 1, true) ~= nil
    end, "expected branch-a")

    local res = assert(form.submit())
    assert_eq(res.thread.parent_id, other.id)
    assert_eq(res.thread.fork_entry_id, "e4a")
    assert_eq(res.thread.entry_lineage, {
      { thread_id = "ancestor-1", entry_id = "anc-1" },
      { thread_id = other.id, entry_id = "e4a" },
    })
    wait_status(res.run.run_id, "completed")
  end)
end)

test("ui.open_subagent_create rejects empty, unknown, and archived source_workspace_id", function()
  with_ui_ws("subagent-ui-bad-ws", function(ctx)
    local ws = ctx.ws
    local wt_arch = assert(workspace.create_managed({
      source_root = ws.root,
      name = "wt-ui-arch",
      branch = "pide/wt-ui-arch",
      base_ref = "HEAD",
      silent = true,
    }))
    assert(workspace.archive(wt_arch.id, { force = true }))
    assert(workspace.switch(ws.id))

    for _, bad_id in ipairs({ "", "ws-nonexistent", wt_arch.id }) do
      local form, err = ui.open_subagent_create({ source_workspace_id = bad_id })
      assert_eq(form, nil)
      assert(type(err) == "string")
    end
  end)
end)

suite.run()
