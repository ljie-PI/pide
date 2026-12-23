local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local suite = helpers.new_suite("merge_wizard")

local function with_ws(prefix, fn)
  helpers.with_workspace({
    prefix = "merge-wiz-" .. (prefix or "case"),
    skip_git_cache_refresh = true,
  }, function(ctx)
    fn(ctx)
  end)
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

local function entry_ids_of(entries)
  local ids = {}
  for _, e in ipairs(entries or {}) do
    table.insert(ids, e.id)
  end
  return ids
end

local function create_cross_ws_pair(ctx)
  local thread = require("pide.thread")
  local workspace = require("pide.workspace")

  local ws_man = assert(workspace.create_managed({
    source_root = ctx.repo,
    name = "ws-exp",
    base_ref = "HEAD",
    silent = true,
  }))
  assert(workspace.switch(ctx.ws.id, { skip_git_cache_refresh = true }))
  local t1 = assert(thread.create({
    ws_id = ctx.ws.id,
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
  return ws_man, t1, t2
end

local function create_step2_lineage_threads(ws)
  local thread = require("pide.thread")
  local dir = ws.root .. "/.pide/sessions/"
  local p_a = write_session_jsonl(
    dir .. "p_a.jsonl",
    { type = "session", version = 3, id = "p-a" },
    {
      msg_entry("p1", nil, "user", "shared root"),
      msg_entry("p2", "p1", "assistant", "shared plan"),
      msg_entry("p3", "p2", "user", "evaluate caching"),
      msg_entry("pa1", "p3", "assistant", "Use Redis cache in cache.lua:10"),
    }
  )
  local p_b = write_session_jsonl(
    dir .. "p_b.jsonl",
    { type = "session", version = 3, id = "p-b" },
    {
      msg_entry("p1", nil, "user", "shared root"),
      msg_entry("p2", "p1", "assistant", "shared plan"),
      msg_entry("p3", "p2", "user", "evaluate caching"),
      msg_entry("pb1", "p3", "assistant", "Avoid Redis; use LRU cache in cache.lua:10"),
    }
  )
  local s_a = write_session_jsonl(
    dir .. "s_a.jsonl",
    { type = "session", version = 3, id = "s-a" },
    {
      msg_entry("s1", nil, "user", "sec root"),
      msg_entry("s2", "s1", "assistant", "sec shared"),
      msg_entry("sa1", "s2", "assistant", "Secondary conclusion A"),
    }
  )
  local s_b = write_session_jsonl(
    dir .. "s_b.jsonl",
    { type = "session", version = 3, id = "s-b" },
    {
      msg_entry("s1", nil, "user", "sec root"),
      msg_entry("s2", "s1", "assistant", "sec shared"),
      msg_entry("sb1", "s2", "assistant", "Secondary conclusion B"),
    }
  )
  local u_only = write_session_jsonl(
    dir .. "u_only.jsonl",
    { type = "session", version = 3, id = "u-only" },
    {
      msg_entry("u1", nil, "assistant", "Unrelated telemetry note"),
    }
  )
  return {
    assert(thread.create({ ws_id = ws.id, title = "PrimA", session_file = p_a })).id,
    assert(thread.create({ ws_id = ws.id, title = "PrimB", session_file = p_b })).id,
    assert(thread.create({ ws_id = ws.id, title = "SecA", session_file = s_a })).id,
    assert(thread.create({ ws_id = ws.id, title = "SecB", session_file = s_b })).id,
    assert(thread.create({ ws_id = ws.id, title = "SoloU", session_file = u_only })).id,
  }
end

suite.test(
  "leader-am opens Step 1 with winfixbuf, gates sources and target, and applies Step 2 pickers",
  function()
    with_ws("leader-am-step2", function(ctx)
      local keys = require("pide.keys")
      local merge = require("pide.merge")

      local ws_man = create_cross_ws_pair(ctx)
      keys.arm_leader_seq()
      vim.api.nvim_feedkeys("m", "x", false)

      local wiz = assert(merge.current_wizard())
      helpers.assert_eq(wiz.step, 1)
      helpers.assert_eq(vim.wo[wiz.frame.win].winfixbuf, true)

      -- 0 sources and 1 source must stay on Step 1.
      vim.api.nvim_feedkeys("\r", "x", false)
      helpers.assert_eq(wiz.step, 1)
      vim.api.nvim_feedkeys(" \r", "x", false)
      helpers.assert_eq(wiz.step, 1)

      -- Selecting 2nd source advances to Step 2; missing target stays on Step 2.
      vim.api.nvim_feedkeys("j \r", "x", false)
      helpers.assert_eq(wiz.step, 2)
      vim.api.nvim_feedkeys("\r", "x", false)
      helpers.assert_eq(wiz.step, 2)

      vim.api.nvim_feedkeys("Mj\r", "x", false)
      helpers.assert_eq(wiz.model, "claude-opus-4-5")
      vim.api.nvim_feedkeys("Tjjjjj\r", "x", false)
      helpers.assert_eq(wiz.thinking, "xhigh")
      vim.api.nvim_feedkeys("wj\r", "x", false)
      helpers.assert_eq(wiz.target_mode, "existing")
      helpers.assert_eq(wiz.target_ws_id, ws_man.id)

      vim.api.nvim_feedkeys("q", "x", false)
    end)
  end
)

suite.test(
  "wizard Step 3 edits Pi summary via float and q cancels restoring exact buffer and cursor",
  function()
    with_ws("step3-edit-cancel", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local _, t1, t2 = create_cross_ws_pair(ctx)
      vim.cmd("edit " .. vim.fn.fnameescape(ctx.ws.root .. "/app.lua"))
      local code_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_win_set_cursor(0, { 3, 2 })

      local wiz = assert(merge.open_wizard({ preselect_ids = { t1.id, t2.id }, silent = true }))
      vim.api.nvim_feedkeys("\rwj\r\r", "x", false)
      helpers.assert_eq(wiz.step, 3)
      helpers.assert_eq(wiz.summary_result.source, "pi")
      helpers.assert_contains(wiz.summary_text, "Synthesized by Pi")

      vim.api.nvim_feedkeys("e", "x", false)
      vim.api.nvim_feedkeys("GoCUSTOM_WIZARD_EDIT\rSECOND_LINE\27", "x", false)
      vim.cmd("PideSend")
      helpers.assert_eq(wiz.editor, nil)
      helpers.assert_contains(wiz.summary_text, "CUSTOM_WIZARD_EDIT")

      vim.api.nvim_feedkeys("q", "x", false)
      helpers.assert_eq(merge.current_wizard(), nil)
      helpers.assert_eq(ui.view_stack_depth(), 0)
      helpers.assert_eq(vim.api.nvim_get_current_buf(), code_buf)
      helpers.assert_eq(vim.api.nvim_win_get_cursor(0), { 3, 2 })
      helpers.assert_eq(#thread.list(), 2)
    end)
  end
)

suite.test(
  "more menu opens Merge wizard and creates a new Managed Workspace target end-to-end",
  function()
    with_ws("more-menu-managed", function(ctx)
      local menus = require("pide.menus")
      local merge = require("pide.merge")
      local ui = require("pide.ui")
      local workspace = require("pide.workspace")

      create_cross_ws_pair(ctx)
      menus.open_more_menu()
      vim.api.nvim_feedkeys("jj\r", "x", false)

      local wiz = assert(merge.current_wizard())
      local origin_tab = vim.api.nvim_get_current_tabpage()
      vim.api.nvim_feedkeys(" j \r", "x", false)
      vim.api.nvim_feedkeys("wjj\r", "x", false)
      vim.api.nvim_buf_set_lines(wiz.picker.buf, 0, -1, false, { "wizard-managed" })
      wiz.picker.submit()
      vim.api.nvim_buf_set_lines(wiz.picker.buf, 0, -1, false, { "" })
      wiz.picker.submit()
      helpers.assert_eq(wiz.target_mode, "managed")
      helpers.assert_eq(wiz.managed_spec.base_ref, "HEAD")

      vim.api.nvim_feedkeys("\r\r", "x", false)
      local created = assert(wiz.created_thread)
      helpers.assert_eq(created.origin, "merge")
      helpers.assert_eq(created.status, "idle")
      helpers.assert_eq(ui.view_stack_depth(origin_tab), 0)
      helpers.assert_eq(workspace.current().id, created.ws_id)
      helpers.assert_eq(workspace.current().kind, "managed")
      helpers.assert_eq(ui.active_thread_id(), created.id)
    end)
  end
)

suite.test(
  "same-Workspace wizard skips target selection, supports b/<C-x><CR>, and stacks on Tree",
  function()
    with_ws("same-ws", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")
      local ui = require("pide.ui")

      local _ = assert(thread.create({ ws_id = ctx.ws.id, title = "SameA" }))
      _ = assert(thread.create({ ws_id = ctx.ws.id, title = "SameB" }))

      local tree = assert(ui.open_thread_tree())
      helpers.assert_eq(ui.view_stack_depth(), 1)
      vim.api.nvim_feedkeys("m", "x", false)
      local wiz = assert(merge.current_wizard())
      helpers.assert_eq(ui.view_stack_depth(), 2)

      vim.api.nvim_feedkeys(" j \r", "x", false)
      helpers.assert_eq({ wiz.step, wiz.target_mode, wiz.target_ws_id }, { 2, "auto", ctx.ws.id })
      helpers.assert_contains(helpers.buf_text(wiz.frame.buf), "auto — same workspace")

      vim.api.nvim_feedkeys("w", "x", false)
      helpers.assert_eq(wiz.picker, nil)
      vim.api.nvim_feedkeys("\r", "x", false)
      helpers.assert_eq(wiz.step, 3)

      vim.api.nvim_feedkeys("e", "x", false)
      local save_keys =
        vim.api.nvim_replace_termcodes("GoSAVED_FALLBACK<C-x><CR>", true, false, true)
      vim.api.nvim_feedkeys(save_keys, "x", false)
      helpers.assert_eq(wiz.editor, nil)
      helpers.assert_contains(wiz.summary_text, "SAVED_FALLBACK")

      vim.api.nvim_feedkeys("bbq", "x", false)
      helpers.assert_eq(merge.current_wizard(), nil)
      helpers.assert_eq(ui.top_view(), tree.frame)
    end)
  end
)

suite.test(
  "wizard thinking picker uses dynamic levels for first source and falls back on model override",
  function()
    with_ws("dynamic-thinking", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local s1 = assert(thread.create({ ws_id = ctx.ws.id, title = "LiveSource" }))
      local _ = assert(thread.create({ ws_id = ctx.ws.id, title = "OtherSource" }))

      _ = assert(thread.send(s1.id, "hello"))
      helpers.wait_for(function()
        return s1.status == "idle"
      end, 3000)
      _ = assert(thread.set_model(s1.id, "anthropic", "claude-sonnet-4-5"))

      local wiz = assert(merge.open_wizard({ silent = true }))
      vim.api.nvim_feedkeys(" j \r", "x", false)
      helpers.assert_eq({ wiz.step, wiz.model }, { 2, "claude-sonnet-4-5" })

      vim.api.nvim_feedkeys("T", "x", false)
      local picker_dyn = assert(wiz.picker)
      local dynamic_text = helpers.buf_text(picker_dyn.buf)
      helpers.assert_contains(dynamic_text, "thinking: high")
      helpers.assert_eq(dynamic_text:find("thinking: xhigh", 1, true), nil)
      helpers.assert_eq(dynamic_text:find("thinking: max", 1, true), nil)
      picker_dyn.close()

      vim.api.nvim_feedkeys("Mj\r", "x", false)
      helpers.assert_eq(wiz.model, "claude-opus-4-5")
      vim.api.nvim_feedkeys("T", "x", false)
      local picker_fb = assert(wiz.picker)
      local fallback_text = helpers.buf_text(picker_fb.buf)
      helpers.assert_contains(fallback_text, "thinking: xhigh")
      helpers.assert_contains(fallback_text, "thinking: max")
      picker_fb.close()
      vim.api.nvim_feedkeys("q", "x", false)
    end)
  end
)

suite.test(
  "wizard Step 1 expands same-thread branches, sets cutoff_entry_id, and adds cutoff sources",
  function()
    with_ws("step1-branches-cutoff", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local session_file = write_session_jsonl(ctx.ws.root .. "/.pide/sessions/branches.jsonl", {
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
        ws_id = ctx.ws.id,
        title = "MultiBranch",
        session_file = session_file,
        leaf_entry_id = "b1b",
      }))

      local wiz = assert(merge.open_wizard({ silent = true, skip_pi_summary = true }))
      vim.api.nvim_feedkeys("o", "x", false)
      local expanded = helpers.buf_text(wiz.frame.buf)
      helpers.assert_contains(expanded, "Branch b1b")
      helpers.assert_contains(expanded, "Branch b2a")

      vim.api.nvim_feedkeys("j cjjj\r", "x", false)
      helpers.assert_contains(helpers.buf_text(wiz.frame.buf), "cutoff:b1a")
      vim.api.nvim_feedkeys("j Cj\r", "x", false)
      helpers.assert_contains(helpers.buf_text(wiz.frame.buf), "Cutoff @e2")

      vim.api.nvim_feedkeys("\r", "x", false)
      helpers.assert_eq(wiz.step, 2)
      helpers.assert_eq(#wiz.validation.source_refs, 3)
      helpers.assert_eq(wiz.lineage_analysis.primary_lineage.common_ancestor_id, "e2")

      local pairs_found = {}
      for _, ref in ipairs(wiz.validation.source_refs) do
        table.insert(pairs_found, { ref.branch_leaf_entry_id, ref.cutoff_entry_id })
      end
      helpers.assert_contains(pairs_found, { "b1b", "b1a" })
      helpers.assert_contains(pairs_found, { "b2a", nil })
      helpers.assert_contains(pairs_found, { "b2a", "e2" })
      vim.api.nvim_feedkeys("q", "x", false)
    end)
  end
)

suite.test(
  "wizard Step 1 discovers and toggles comment, plan, artifact, and decision attachments",
  function()
    with_ws("step1-attachments", function(ctx)
      local comments = require("pide.comments")
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local t1 = assert(thread.create({ ws_id = ctx.ws.id, title = "AttSource" }))
      local _ = assert(thread.set_plan(t1.id, {
        goal = "Ship auth refactor",
        items = { { id = "p1", title = "Audit tokens", status = "pending", blocked_by = {} } },
        loose = {},
      }))
      _ = assert(thread.create({ ws_id = ctx.ws.id, title = "OtherSource" }))

      vim.fn.mkdir(ctx.ws.root .. "/.pide/plans", "p")
      vim.fn.writefile({ "# Auth Plan Doc" }, ctx.ws.root .. "/.pide/plans/auth.md")
      vim.fn.mkdir(ctx.ws.root .. "/.pide/artifacts", "p")
      vim.fn.writefile({ "trace output" }, ctx.ws.root .. "/.pide/artifacts/trace.log")

      local c_active = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "app.lua",
        start_line = 1,
        end_line = 1,
        text = "Check error path",
        target_thread_id = t1.id,
      }))
      local c_resolved = assert(comments.create_comment({
        ws_id = ctx.ws.id,
        file = "app.lua",
        start_line = 2,
        end_line = 2,
        text = "Already done",
      }))
      _ = assert(comments.mark_sent(c_resolved.id, { target_thread_id = t1.id }, ctx.ws.id))
      _ = assert(comments.set_resolved(c_resolved.id, ctx.ws.id))

      local wiz = assert(merge.open_wizard({ silent = true, skip_pi_summary = true }))
      vim.api.nvim_feedkeys("o", "x", false)
      local text = helpers.buf_text(wiz.frame.buf)
      helpers.assert_contains(text, "[plan] thread-plan")
      helpers.assert_contains(text, "[plan] .pide/plans/auth.md")
      helpers.assert_contains(text, "[artifact] .pide/artifacts/trace.log")
      helpers.assert_contains(text, "[comment] app.lua")
      helpers.assert_eq(text:find(c_resolved.id, 1, true), nil)

      vim.api.nvim_feedkeys(" j j j j ", "x", false)
      vim.api.nvim_feedkeys("ajjjj\r", "x", false)
      vim.api.nvim_buf_set_lines(wiz.picker.buf, 0, -1, false, { "Keep offline JSONL truncation" })
      wiz.picker.submit()
      vim.api.nvim_feedkeys("hj \r", "x", false)
      helpers.assert_eq(wiz.step, 2)

      local kinds = {}
      local saw_active = false
      for _, att in ipairs(wiz.validation.source_refs[1].attachments) do
        kinds[att.kind] = (kinds[att.kind] or 0) + 1
        if att.id == c_active.id then
          saw_active = true
        end
      end
      helpers.assert_eq(kinds, { plan = 2, artifact = 1, comment = 1, decision = 1 })
      helpers.assert_eq(saw_active, true)
      local s2 = helpers.buf_text(wiz.frame.buf)
      helpers.assert_contains(s2, ".pide/plans/auth.md")
      helpers.assert_contains(s2, "Keep offline JSONL truncation")
      vim.api.nvim_feedkeys("q", "x", false)
    end)
  end
)

suite.test(
  "wizard Step 1 keeps attachments independent per MergeSourceRef on same-thread branches",
  function()
    with_ws("per-ref-attachments", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local sf = write_session_jsonl(ctx.ws.root .. "/.pide/sessions/per_ref_att.jsonl", {
        type = "session",
        version = 3,
        id = "per-ref-att",
      }, {
        msg_entry("r1", nil, "user", "shared root"),
        msg_entry("b1", "r1", "assistant", "branch one"),
        msg_entry("b2", "r1", "assistant", "branch two"),
      })
      local th = assert(thread.create({
        ws_id = ctx.ws.id,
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

      vim.api.nvim_feedkeys("oj", "x", false)
      vim.api.nvim_feedkeys("ajjj\r", "x", false)
      vim.api.nvim_buf_set_lines(wiz.picker.buf, 0, -1, false, { "notes/b1_only.md" })
      wiz.picker.submit()
      vim.api.nvim_feedkeys("\r", "x", false)
      helpers.assert_eq(wiz.step, 2)

      local by_leaf = {}
      for _, ref in ipairs(wiz.validation.source_refs) do
        by_leaf[ref.branch_leaf_entry_id] = ref.attachments
      end
      helpers.assert_eq(#by_leaf.b1, 2)
      helpers.assert_eq(#by_leaf.b2, 1)
      helpers.assert_eq(by_leaf.b1[1].note, "Decision A for b1")
      helpers.assert_eq(by_leaf.b1[2].path, "notes/b1_only.md")
      helpers.assert_eq(by_leaf.b2[1].note, "Decision B for b2")
      vim.api.nvim_feedkeys("q", "x", false)
    end)
  end
)

suite.test(
  "wizard Step 1 inline attachment toggle attaches to selected non-default branch b2",
  function()
    with_ws("non-default-branch-att", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local sf = write_session_jsonl(ctx.ws.root .. "/.pide/sessions/non_default_att.jsonl", {
        type = "session",
        version = 3,
        id = "non-default-att",
      }, {
        msg_entry("r1", nil, "user", "shared root"),
        msg_entry("b1", "r1", "assistant", "default branch one"),
        msg_entry("b2", "r1", "assistant", "non-default branch two"),
      })
      assert(thread.create({
        ws_id = ctx.ws.id,
        title = "BranchedSource",
        session_file = sf,
        leaf_entry_id = "b1",
      }))
      assert(thread.create({ ws_id = ctx.ws.id, title = "PeerSource" }))
      vim.fn.mkdir(ctx.ws.root .. "/.pide/artifacts", "p")
      vim.fn.writefile({ "branch b2 trace" }, ctx.ws.root .. "/.pide/artifacts/b2-trace.log")

      local wiz = assert(merge.open_wizard({ silent = true, skip_pi_summary = true }))
      vim.api.nvim_feedkeys("ojj j ", "x", false)
      local s1 = helpers.buf_text(wiz.frame.buf)
      helpers.assert_contains(s1, "[x] [artifact] .pide/artifacts/b2-trace.log")
      helpers.assert_contains(s1, "[x] Branch b2 (depth 2, 1 att)")
      helpers.assert_contains(s1, "[ ] Branch b1 (depth 2)")

      vim.api.nvim_feedkeys("j \r", "x", false)
      helpers.assert_eq(wiz.step, 2)
      local b2_ref = nil
      for _, ref in ipairs(wiz.validation.source_refs) do
        if ref.branch_leaf_entry_id == "b2" then
          b2_ref = ref
        end
      end
      assert(b2_ref ~= nil, "expected b2 source_ref")
      helpers.assert_eq(#b2_ref.attachments, 1)
      helpers.assert_eq(b2_ref.attachments[1].path, ".pide/artifacts/b2-trace.log")
      vim.api.nvim_feedkeys("q", "x", false)
    end)
  end
)

suite.test(
  "wizard Step 1 updates custom cutoff, migrates attachments, and normalizes artifact paths",
  function()
    with_ws("custom-cutoff-update", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local sf = write_session_jsonl(ctx.ws.root .. "/.pide/sessions/custom_cut.jsonl", {
        type = "session",
        version = 3,
        id = "custom-cut",
      }, {
        msg_entry("e1", nil, "user", "root prompt"),
        msg_entry("e2", "e1", "assistant", "mid reply"),
        msg_entry("b1a", "e2", "user", "later prompt"),
        msg_entry("b1b", "b1a", "assistant", "leaf reply"),
      })
      local _ = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "CutoffTarget",
        session_file = sf,
        leaf_entry_id = "b1b",
      }))

      local wiz = assert(merge.open_wizard({ silent = true, skip_pi_summary = true }))
      vim.api.nvim_feedkeys("oj Cj\r", "x", false)
      vim.api.nvim_feedkeys("aj\r", "x", false)
      vim.api.nvim_buf_set_lines(wiz.picker.buf, 0, -1, false, { ctx.ws.root .. "/notes/cut.log" })
      wiz.picker.submit()
      local with_att = helpers.buf_text(wiz.frame.buf)
      helpers.assert_contains(with_att, "Cutoff @e2 (branch b1b, 1 att)")
      helpers.assert_contains(with_att, "[artifact] notes/cut.log")
      helpers.assert_eq(with_att:find(ctx.ws.root .. "/notes/cut.log", 1, true), nil)

      vim.api.nvim_feedkeys("c", "x", false)
      local cut_picker = assert(wiz.picker)
      local picker_text = helpers.buf_text(cut_picker.buf)
      helpers.assert_contains(picker_text, "mid reply *")
      helpers.assert_eq(picker_text:find("(remove cutoff source) *", 1, true), nil)
      vim.api.nvim_feedkeys("jjj\r", "x", false)
      helpers.assert_contains(helpers.buf_text(wiz.frame.buf), "Cutoff @b1a (branch b1b, 1 att)")

      vim.api.nvim_feedkeys("\r", "x", false)
      helpers.assert_eq(wiz.step, 2)
      local full_ref, cut_ref
      for _, ref in ipairs(wiz.validation.source_refs) do
        if ref.cutoff_entry_id == nil then
          full_ref = ref
        elseif ref.cutoff_entry_id == "b1a" then
          cut_ref = ref
        end
      end
      local full_ok = assert(full_ref)
      local cut_ok = assert(cut_ref)
      helpers.assert_eq(#full_ok.attachments, 0)
      helpers.assert_eq(cut_ok.attachments[1].path, "notes/cut.log")
      vim.api.nvim_feedkeys("q", "x", false)
    end)
  end
)

suite.test(
  "wizard Step 1 clears custom cutoff row without mutating sibling branch selection",
  function()
    with_ws("custom-cutoff-clear", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local sf = write_session_jsonl(ctx.ws.root .. "/.pide/sessions/clear_cut.jsonl", {
        type = "session",
        version = 3,
        id = "clear-cut",
      }, {
        msg_entry("e1", nil, "user", "root prompt"),
        msg_entry("e2", "e1", "assistant", "mid reply"),
        msg_entry("b1b", "e2", "assistant", "leaf reply"),
      })
      local th = assert(thread.create({
        ws_id = ctx.ws.id,
        title = "ClearCutoffTarget",
        session_file = sf,
        leaf_entry_id = "b1b",
      }))

      local wiz = assert(merge.open_wizard({ silent = true, skip_pi_summary = true }))
      vim.api.nvim_feedkeys("oj Cj\r", "x", false)
      local cur_row = vim.api.nvim_win_get_cursor(wiz.frame.win)[1]
      local cut_key = wiz.row_meta[cur_row].ref.key
      vim.api.nvim_feedkeys("c\r", "x", false)

      local cleared = helpers.buf_text(wiz.frame.buf)
      helpers.assert_eq(cleared:find("Cutoff @e2", 1, true), nil)
      helpers.assert_contains(cleared, "[x] Branch b1b (depth 3)")
      helpers.assert_eq(wiz.selected_refs[cut_key], nil)
      helpers.assert_eq(wiz.selected_attachments[cut_key], nil)
      helpers.assert_eq(#wiz.custom_cutoffs[th.id], 0)
      vim.api.nvim_feedkeys("q", "x", false)
    end)
  end
)

suite.test(
  "wizard Step 2 displays primary/secondary/handoff groups and toggles Comparison First",
  function()
    with_ws("step2-compare", function(ctx)
      local merge = require("pide.merge")

      local ids = create_step2_lineage_threads(ctx.ws)
      local wiz = assert(merge.open_wizard({
        preselect_ids = ids,
        silent = true,
        skip_pi_summary = true,
      }))
      vim.api.nvim_feedkeys("\r", "x", false)
      helpers.assert_eq(wiz.step, 2)

      local s2 = helpers.buf_text(wiz.frame.buf)
      helpers.assert_contains(s2, "primary lineage · common_prefix")
      helpers.assert_contains(
        s2,
        "p1..p3 (3 entries) — inherited/referenced once (primary lineage)"
      )
      helpers.assert_contains(s2, "secondary lineage · structured reference")
      helpers.assert_contains(s2, "handoff · unrelated")
      helpers.assert_contains(s2, "Use Redis cache in cache.lua:10")
      helpers.assert_contains(s2, "Avoid Redis; use LRU cache in cache.lua:10")
      helpers.assert_contains(s2, "Conflicting Claims (pending user decision / 待裁决):")
      helpers.assert_contains(s2, "      Evidence paths: cache.lua:10")

      vim.api.nvim_feedkeys("v", "x", false)
      helpers.assert_contains(
        helpers.buf_text(wiz.frame.buf),
        "Comparison First: [hidden — press v to show]"
      )
      vim.api.nvim_feedkeys("v", "x", false)
      helpers.assert_contains(helpers.buf_text(wiz.frame.buf), "Conflicting Claims")
      vim.api.nvim_feedkeys("q", "x", false)
    end)
  end
)

suite.test(
  "wizard Step 3 builds three-part summary without duplicating prefix or resolving conflicts",
  function()
    with_ws("step3-three-part", function(ctx)
      local merge = require("pide.merge")
      local thread = require("pide.thread")

      local fa = write_session_jsonl(ctx.ws.root .. "/.pide/sessions/conflict_a.jsonl", {
        type = "session",
        version = 3,
        id = "cf-a",
      }, {
        msg_entry("e1", nil, "user", "SHARED_PREFIX_SECRET_PROMPT"),
        msg_entry("e2", "e1", "assistant", "SHARED_PREFIX_SECRET_REPLY"),
        msg_entry("a1", "e2", "assistant", "Use Redis cache in cache.lua:14"),
      })
      local fb = write_session_jsonl(ctx.ws.root .. "/.pide/sessions/conflict_b.jsonl", {
        type = "session",
        version = 3,
        id = "cf-b",
      }, {
        msg_entry("e1", nil, "user", "SHARED_PREFIX_SECRET_PROMPT"),
        msg_entry("e2", "e1", "assistant", "SHARED_PREFIX_SECRET_REPLY"),
        msg_entry("b1", "e2", "assistant", "Avoid Redis; use in-memory LRU in cache.lua:14"),
      })
      local ta = assert(thread.create({ ws_id = ctx.ws.id, title = "CacheA", session_file = fa }))
      local tb = assert(thread.create({ ws_id = ctx.ws.id, title = "CacheB", session_file = fb }))

      local wiz = assert(merge.open_wizard({
        preselect_ids = { ta.id, tb.id },
        silent = true,
        skip_pi_summary = true,
      }))
      vim.api.nvim_feedkeys("\r\r", "x", false)
      helpers.assert_eq(wiz.step, 3)

      local s3_buf = helpers.buf_text(wiz.frame.buf)
      helpers.assert_contains(s3_buf, "Strategy: common_prefix")
      helpers.assert_eq(s3_buf:find("Strategy: handoff", 1, true), nil)

      local summary = wiz.summary_text
      helpers.assert_contains(summary, "## 1. Common Prefix Reference")
      helpers.assert_contains(summary, "e1..e2 (2 entries)")
      helpers.assert_contains(summary, "## 2. Per-Source Suffix Conclusions & Evidence")
      helpers.assert_eq(summary:find("SHARED_PREFIX_SECRET_PROMPT", 1, true), nil)
      helpers.assert_eq(summary:find("SHARED_PREFIX_SECRET_REPLY", 1, true), nil)
      helpers.assert_contains(summary, "## 3. Conflicts & Unresolved Items")
      helpers.assert_contains(summary, "pending user decision / 待裁决")
      helpers.assert_contains(summary, "Source A conclusion (CacheA")
      helpers.assert_contains(summary, "Source B conclusion (CacheB")
      vim.api.nvim_feedkeys("q", "x", false)
    end)
  end
)

suite.test("wizard Step 3 supports M/T/e/b config, summary editing, and back navigation", function()
  with_ws("step3-keys", function(ctx)
    local merge = require("pide.merge")
    local thread = require("pide.thread")

    local ta = assert(thread.create({ ws_id = ctx.ws.id, title = "KeySourceA" }))
    local tb = assert(thread.create({ ws_id = ctx.ws.id, title = "KeySourceB" }))

    local wiz = assert(merge.open_wizard({
      preselect_ids = { ta.id, tb.id },
      silent = true,
      skip_pi_summary = true,
    }))
    vim.api.nvim_feedkeys("\r\r", "x", false)
    helpers.assert_eq(wiz.step, 3)

    vim.api.nvim_feedkeys("Mj\r", "x", false)
    helpers.assert_eq(wiz.model, "claude-opus-4-5")
    vim.api.nvim_feedkeys("Tjjjjj\r", "x", false)
    helpers.assert_eq(wiz.thinking, "xhigh")
    vim.api.nvim_feedkeys("e", "x", false)
    vim.api.nvim_feedkeys("GoUSER_DECISION_NOTE\27", "x", false)
    vim.cmd("PideSend")
    helpers.assert_contains(wiz.summary_text, "USER_DECISION_NOTE")
    vim.api.nvim_feedkeys("b", "x", false)
    helpers.assert_eq(wiz.step, 2)
    vim.api.nvim_feedkeys("q", "x", false)
  end)
end)

suite.test("wizard Step 3 lands common-prefix merge via physical fork", function()
  with_ws("step3-physical-fork", function(ctx)
    local merge = require("pide.merge")
    local thread = require("pide.thread")

    local p_a = write_session_jsonl(ctx.ws.root .. "/.pide/sessions/wiz_pa.jsonl", {
      type = "session",
      version = 3,
      id = "wiz-pa",
      cwd = ctx.ws.root,
    }, {
      msg_entry("p1", nil, "user", "shared root prompt"),
      msg_entry("p2", "p1", "assistant", "shared baseline"),
      msg_entry("p3", "p2", "user", "compare caching"),
      msg_entry("pa1", "p3", "assistant", "Use Redis"),
    })
    local p_b = write_session_jsonl(ctx.ws.root .. "/.pide/sessions/wiz_pb.jsonl", {
      type = "session",
      version = 3,
      id = "wiz-pb",
      cwd = ctx.ws.root,
      parentSession = p_a,
    }, {
      msg_entry("p1", nil, "user", "shared root prompt"),
      msg_entry("p2", "p1", "assistant", "shared baseline"),
      msg_entry("p3", "p2", "user", "compare caching"),
      msg_entry("pb1", "p3", "assistant", "Use LRU"),
    })
    local tpa = assert(thread.create({ ws_id = ctx.ws.id, title = "WizA", session_file = p_a }))
    local tpb = assert(thread.create({ ws_id = ctx.ws.id, title = "WizB", session_file = p_b }))

    local wiz = assert(merge.open_wizard({
      preselect_ids = { tpa.id, tpb.id },
      silent = true,
      skip_pi_summary = true,
    }))
    vim.api.nvim_feedkeys("\r\r\r", "x", false)
    local wiz_child = assert(wiz.created_thread)
    helpers.assert_eq(wiz_child.strategy, "common_prefix_fork")
    helpers.assert_eq(wiz_child.merge_record.landing_mode, "physical_fork")
    local wiz_parsed = assert(merge.parse_session_lineage(wiz_child.session_file))
    helpers.assert_eq(entry_ids_of(wiz_parsed.non_label_entries), { "p1", "p2", "p3" })
  end)
end)

suite.run()
