local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local attachments = require("pide.ui.attachments")
local citations = require("pide.ui.citations")
local floats = require("pide.ui.floats")
local plan_dispatch = require("pide.ui.plan_dispatch")
local send_keys = require("pide.ui.send_keys")
local subagent_create = require("pide.ui.subagent_create")
local subagent_form = require("pide.ui.subagent_form")
local subagent_source = require("pide.ui.subagent_source")
local subagents = require("pide.subagents")
local tabline = require("pide.ui.tabline")
local thread = require("pide.thread")
local util = require("pide.util")
local views = require("pide.ui.views")
local workspace = require("pide.workspace")

local suite = helpers.new_suite("ui submodules unit")

local function const(a, b, c)
  return function()
    return a, b, c
  end
end

local function make_float_spy()
  local spy = { picker = nil, input = nil }
  spy.stubs = {
    open_picker = function(opts)
      spy.picker = opts
      return { picker = true }
    end,
    open_input = function(opts)
      spy.input = opts
      return { input = true }
    end,
  }
  return spy
end

---@param map_list { [1]: table, [2]: table<string, any> }[]
---@param fn fun(notices: { msg: string, level: integer }[])
local function with_stubs(map_list, fn)
  local orig_notify = vim.notify
  local saved = {}
  for _, pair in ipairs(map_list) do
    local tbl, overrides = pair[1], pair[2]
    for key in pairs(overrides) do
      table.insert(saved, { tbl = tbl, key = key, orig = tbl[key] })
    end
  end

  local notices = {}
  local ok, err = pcall(function()
    vim.notify = function(msg, level)
      table.insert(notices, { msg = tostring(msg), level = level })
    end
    for _, pair in ipairs(map_list) do
      local tbl, overrides = pair[1], pair[2]
      for key, val in pairs(overrides) do
        tbl[key] = val
      end
    end
    fn(notices)
  end)

  helpers.finalize(ok, err, {
    {
      label = "restore stubs and close floats",
      fn = function()
        floats.close_all({ restore_focus = false })
        for i = #saved, 1, -1 do
          local s = saved[i]
          s.tbl[s.key] = s.orig
        end
        vim.notify = orig_notify
      end,
    },
  })
end

local function pick_by(picker_opts, field, value)
  for _, item in ipairs(picker_opts.items or {}) do
    if item[field] == value then
      picker_opts.on_select(item)
      return item
    end
  end
  error(string.format("picker item %s=%s not found", field, tostring(value)))
end

local function edit_form_field(handle, key, toggle_only)
  local row = assert(handle.field_rows[key], "missing form row for " .. key)
  vim.api.nvim_win_set_cursor(handle.win, { row, 0 })
  if toggle_only then
    vim.api.nvim_feedkeys(" ", "x", false)
  else
    handle.edit_current()
  end
end

suite.test("send_keys resolve validates send_key and fallback combinations", function()
  local def, def_err = send_keys.resolve()
  helpers.assert_eq(def_err, nil)
  helpers.assert_eq(def, { send_key = "<C-CR>", fallback_key = "<C-x><CR>" })

  local custom = assert(send_keys.resolve({ send_key = "<M-CR>", composer_send_fallback = false }))
  helpers.assert_eq(custom, { send_key = "<M-CR>", fallback_key = nil })

  local bad1, err1 = send_keys.resolve({ send_key = "" })
  helpers.assert_eq(bad1, nil)
  helpers.assert_contains(err1, "invalid send_key")

  local bad2, err2 = send_keys.resolve({ composer_send_fallback = 123 })
  helpers.assert_eq(bad2, nil)
  helpers.assert_contains(err2, "invalid composer_send_fallback")

  local fb, fb_err = send_keys.resolve_or_default({ send_key = "" })
  helpers.assert_eq(fb.send_key, "<C-CR>")
  helpers.assert_contains(fb_err, "invalid send_key")
end)

suite.test(
  "send_keys format_hint and bind_composer handle distinct, duplicate, and disabled fallback",
  function()
    helpers.assert_eq(
      send_keys.format_hint({ send_key = "<C-CR>", fallback_key = "<C-x><CR>" }),
      "<C-CR> / <C-x><CR> / :PideSend"
    )
    helpers.assert_eq(
      send_keys.format_hint({ send_key = "<C-CR>", fallback_key = "<C-CR>" }),
      "<C-CR> / :PideSend"
    )
    helpers.assert_eq(
      send_keys.format_hint({ send_key = "<M-CR>", fallback_key = nil }),
      "<M-CR> / :PideSend"
    )

    local buf = vim.api.nvim_create_buf(false, true)
    local ok, err = pcall(function()
      local eff = send_keys.bind_composer(
        buf,
        { send_key = "<F9>", composer_send_fallback = "<F10>" },
        const()
      )
      helpers.assert_eq(eff.send_key, "<F9>")
      local maps = vim.api.nvim_buf_get_keymap(buf, "n")
      helpers.assert_eq(#maps, 2)
    end)
    helpers.finalize(ok, err, {
      function()
        if vim.api.nvim_buf_is_valid(buf) then
          vim.api.nvim_buf_delete(buf, { force = true })
        end
      end,
    })
  end
)

suite.test(
  "send_keys parse_command_args distinguishes default, bang, steer, and interrupt flags",
  function()
    helpers.assert_eq(
      send_keys.parse_command_args("  hello  ", false),
      { mode = "default", text = "hello" }
    )
    helpers.assert_eq(
      send_keys.parse_command_args("hello", true),
      { mode = "interrupt", text = "hello" }
    )
    helpers.assert_eq(
      send_keys.parse_command_args("--steer  focus", false),
      { mode = "steer", text = "focus" }
    )
    helpers.assert_eq(send_keys.parse_command_args("--steer", false), { mode = "steer", text = "" })
    helpers.assert_eq(
      send_keys.parse_command_args("--interrupt stop", false),
      { mode = "interrupt", text = "stop" }
    )
    helpers.assert_eq(
      send_keys.parse_command_args("--steered text", false),
      { mode = "default", text = "--steered text" }
    )
  end
)

suite.test("citations extract selects match under cursor or falls back to first match", function()
  local line = "see app.lua:12:4 and helper.lua:30"
  local p1, l1, c1 = citations.extract(line, 0)
  helpers.assert_eq(p1, "app.lua")
  helpers.assert_eq(l1, 12)
  helpers.assert_eq(c1, 4)

  local col_second = assert(line:find("helper.lua", 1, true))
  local p2, l2, c2 = citations.extract(line, col_second)
  helpers.assert_eq(p2, "helper.lua")
  helpers.assert_eq(l2, 30)
  helpers.assert_eq(c2, nil)

  local p_nil = citations.extract("")
  helpers.assert_eq(p_nil, nil)
  helpers.assert_eq(#citations.extract_all(line), 2)
end)

suite.test(
  "citations jump_under_cursor validates missing citation, unreadable file, and jumps with col",
  function()
    local orig_buf = vim.api.nvim_get_current_buf()
    local buf, target_buf, dir = nil, nil, nil
    local before_called, opened_args = 0, nil

    local ok, err = pcall(function()
      buf = vim.api.nvim_create_buf(false, true)
      dir = helpers.make_external_temp_dir("cite-jump")
      local target_file = dir .. "/sample.lua"
      vim.fn.writefile({ "local x = 1", "local y = 222222" }, target_file)

      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "plain text" })
      local ok1, err1 = citations.jump_under_cursor({ base_dir = dir })
      helpers.assert_eq(ok1, false)
      helpers.assert_contains(err1, "no file:line citation")

      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "see missing.lua:3" })
      local ok2, err2 = citations.jump_under_cursor({
        base_dir = dir,
        before_jump = function()
          before_called = before_called + 1
        end,
      })
      helpers.assert_eq(ok2, false)
      helpers.assert_eq(before_called, 1)
      helpers.assert_contains(err2, "cited file not found")

      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "see sample.lua:2:5" })
      target_buf = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_lines(target_buf, 0, -1, false, { "local x = 1", "local y = 222222" })
      with_stubs({
        {
          workspace,
          {
            open_file_safely = function(full, lnum)
              opened_args = { full = full, lnum = lnum }
              vim.api.nvim_set_current_buf(target_buf)
              return { win = vim.api.nvim_get_current_win(), buf = target_buf }, nil
            end,
          },
        },
      }, function()
        local ok3, err3 = citations.jump_under_cursor({ base_dir = dir })
        helpers.assert_eq(ok3, true)
        helpers.assert_eq(err3, nil)
        helpers.assert_eq(opened_args.lnum, 2)
        helpers.assert_eq(vim.api.nvim_win_get_cursor(0), { 2, 4 })
      end)
    end)

    helpers.finalize(ok, err, {
      function()
        if vim.api.nvim_buf_is_valid(orig_buf) then
          pcall(vim.api.nvim_set_current_buf, orig_buf)
        end
        if target_buf and vim.api.nvim_buf_is_valid(target_buf) then
          pcall(vim.api.nvim_buf_delete, target_buf, { force = true })
        end
        if buf and vim.api.nvim_buf_is_valid(buf) then
          pcall(vim.api.nvim_buf_delete, buf, { force = true })
        end
        if dir then
          helpers.rm_rf(dir)
        end
      end,
    })
  end
)

suite.test("attachments attach refreshes winbars on success and propagates failure", function()
  local refreshes = 0
  with_stubs({
    {
      thread,
      {
        attach_image = function(_, path)
          if path == "bad.txt" then
            return nil, "invalid mime"
          end
          return { name = "ok.png", path = path }, nil
        end,
      },
    },
    {
      views,
      {
        refresh_winbars = function()
          refreshes = refreshes + 1
        end,
      },
    },
  }, function()
    local att, err = attachments.attach("t1", "ok.png")
    helpers.assert_eq(err, nil)
    helpers.assert_eq(att.name, "ok.png")
    helpers.assert_eq(refreshes, 1)

    local bad, bad_err = attachments.attach("t1", "bad.txt")
    helpers.assert_eq(bad, nil)
    helpers.assert_eq(bad_err, "invalid mime")
    helpers.assert_eq(refreshes, 1)
  end)
end)

suite.test("attachments open_picker warns on missing thread", function()
  with_stubs({ { thread, { get = const(nil) } } }, function(notices)
    local res, err = attachments.open_picker("missing")
    helpers.assert_eq(res, nil)
    helpers.assert_eq(err, "no active thread")
    helpers.assert_contains(notices[1].msg, "No active Thread")
  end)
end)

suite.test(
  "attachments open_picker scans workspace images and handles attach, detach, clear, and input",
  function()
    local dir = util.normalize_path(helpers.make_external_temp_dir("att-scan"))
    local spy, refreshes = make_float_spy(), 0
    local attached_path = dir .. "/already.png"
    local new_path = dir .. "/sub/shot.png"

    local ok, err = pcall(function()
      vim.fn.mkdir(dir .. "/sub", "p")
      vim.fn.mkdir(dir .. "/.git", "p")
      vim.fn.writefile({ "x" }, attached_path)
      vim.fn.writefile({ "x" }, new_path)
      vim.fn.writefile({ "x" }, dir .. "/.git/ignored.png")
      vim.fn.writefile({ "x" }, dir .. "/readme.md")

      local detach_ok, clear_ok = true, true
      with_stubs({
        {
          thread,
          {
            get = const({ id = "t1", ws_id = "ws-1", title = "Imgs" }),
            draft_attachments = const({
              { name = "already.png", path = attached_path, mime_type = "image/png" },
            }),
            attach_image = function(_, p)
              return p ~= "fail.png" and { name = "added.png", path = p } or nil,
                p == "fail.png" and "too large" or nil
            end,
            detach_image = function()
              if detach_ok then
                return { name = "already.png" }, nil
              end
              return nil, "detach err"
            end,
            clear_draft_attachments = function()
              if clear_ok then
                return true, nil
              end
              return nil, "clear err"
            end,
          },
        },
        { workspace, { get = const({ id = "ws-1", root = dir }) } },
        {
          views,
          {
            refresh_winbars = function()
              refreshes = refreshes + 1
            end,
          },
        },
        { floats, spy.stubs },
      }, function(notices)
        assert(attachments.open_picker("t1") ~= nil)
        local attach_item = pick_by(spy.picker, "kind", "attach")
        helpers.assert_eq(attach_item.label, "sub/shot.png")
        pick_by(spy.picker, "kind", "input")
        spy.input.on_submit("fail.png")
        pick_by(spy.picker, "kind", "detach")
        detach_ok = false
        pick_by(spy.picker, "kind", "detach")
        pick_by(spy.picker, "kind", "clear")
        clear_ok = false
        pick_by(spy.picker, "kind", "clear")

        helpers.assert_eq(refreshes, 3)
        helpers.assert_contains(notices[2].msg, "Attach image failed: too large")
        helpers.assert_contains(notices[4].msg, "Detach image failed: detach err")
        helpers.assert_contains(notices[6].msg, "Clear attachments failed: clear err")
      end)
    end)

    helpers.finalize(ok, err, {
      function()
        helpers.rm_rf(dir)
      end,
    })
  end
)

suite.test(
  "subagent_source compact_text and is_merged_thread normalize text and detect merged threads",
  function()
    helpers.assert_eq(subagent_source.compact_text("  a \n  b  ", 20), "a b")
    helpers.assert_eq(subagent_source.compact_text("abcdefghij", 7), "abcd...")
    helpers.assert_eq(subagent_source.compact_text("   "), "")
    helpers.assert_eq(subagent_source.is_merged_thread(nil), false)
    helpers.assert_eq(subagent_source.is_merged_thread({ origin = "new" }), false)
    helpers.assert_eq(subagent_source.is_merged_thread({ origin = "merge" }), true)
    helpers.assert_eq(subagent_source.is_merged_thread({ parent_ids = { "a", "b" } }), true)
    helpers.assert_eq(subagent_source.is_merged_thread({ merge_record = {} }), true)
  end
)

suite.test(
  "subagent_source extract_unresolved_conflicts parses structured and markdown conflicts",
  function()
    local th = {
      conflicts = {
        "string conflict",
        {
          topic = "Auth token",
          source_a = { label = "Branch A", conclusion = "use JWT" },
          source_b = { label = "Branch B", conclusion = "use cookie" },
          evidence_paths = { "auth.lua" },
          status_label = "open",
        },
      },
    }
    local summary = table.concat({
      "## Conflicts",
      "- None detected",
      "- Cache TTL mismatch",
      "  - Source A says 60s",
      "### Unresolved workspace comments",
      "- Should not be parsed as conflict",
    }, "\n")
    local conflicts = subagent_source.extract_unresolved_conflicts(th, summary)
    helpers.assert_eq(#conflicts, 3)
    helpers.assert_eq(conflicts[1], "string conflict")
    helpers.assert_contains(conflicts[2], "Auth token")
    helpers.assert_contains(conflicts[2], "evidence=auth.lua")
    helpers.assert_eq(conflicts[3], "Cache TTL mismatch | Source A says 60s")
  end
)

suite.test(
  "subagent_source extract_source_ref and enrich_task_package handle normal and merged threads",
  function()
    local normal_th = { id = "t1", ws_id = "w1", title = "Normal", entry_lineage = { "e0" } }
    local merged_th = {
      id = "tm",
      ws_id = "w1",
      title = "Merged",
      origin = "merge",
      parent_ids = { "t1", "t2" },
      included_summary = "## Conflicts\n- Port clash",
    }
    with_stubs({
      {
        thread,
        {
          get = function(id)
            return id == "t1" and normal_th or (id == "tm" and merged_th or nil)
          end,
          get_history_entries = const({
            { role = "user", entry_id = "e1", label = "v1", text = "hi" },
          }),
          resolve_fork_entry_id = const("e1"),
        },
      },
    }, function()
      local pkg = { source_thread_id = "t1", attachments = {} }
      subagent_source.enrich_task_package(pkg)
      subagent_source.enrich_task_package(pkg)
      helpers.assert_eq(pkg.source_branch_leaf_id, "e1")
      helpers.assert_eq(#pkg.attachments, 1)
      helpers.assert_eq(pkg.attachments[1].id, "t1@e1")

      local mref = assert(subagent_source.extract_source_ref("tm"))
      helpers.assert_eq(mref.is_merged, true)
      helpers.assert_eq(mref.parent_ids, { "t1", "t2" })
      helpers.assert_eq(mref.unresolved_conflicts, { "Port clash" })
      local matt = assert(subagent_source.build_attachment(mref))
      helpers.assert_contains(matt.note, "merged thread Merged")
    end)
  end
)

suite.test(
  "subagent_source formats thread and branch labels and filters project threads",
  function()
    local th1 = { id = "t1", ws_id = "w1", title = "Parent" }
    local th2 = { id = "t2", ws_id = "w2", title = "Other", origin = "merge" }
    with_stubs({
      {
        thread,
        {
          get = function(id)
            return id == "t1" and th1 or (id == "t2" and th2 or nil)
          end,
          list = const({ th1, th2 }),
        },
      },
      {
        workspace,
        {
          get = function(id)
            return id == "w1" and { id = "w1", project_id = "p1" }
              or { id = "w2", project_id = "p2" }
          end,
        },
      },
    }, function()
      helpers.assert_eq(subagent_source.format_source_thread_value(nil, "t1"), "(none)")
      helpers.assert_contains(subagent_source.format_source_thread_value("t1", "t1"), "[parent]")
      helpers.assert_contains(
        subagent_source.format_source_thread_value("t2", "t1"),
        "other thread, merged"
      )
      helpers.assert_eq(
        subagent_source.format_source_branch_value("t1", "b1", "e2"),
        "branch:b1 · cutoff:e2"
      )
      helpers.assert_eq(
        subagent_source.format_source_branch_value("t2", nil, nil),
        "(merged context)"
      )
      helpers.assert_eq(subagent_source.format_source_branch_value("t1", nil, nil), "(active leaf)")
      helpers.assert_eq(#subagent_source.project_threads({ id = "w1", project_id = "p1" }), 1)
    end)
  end
)

suite.test(
  "subagent_form parses csv lists, cycles modes, and builds deduplicated lineage",
  function()
    helpers.assert_eq(subagent_form.parse_csv_list(" read, bash, read, "), { "read", "bash" })
    helpers.assert_eq(subagent_form.parse_csv_list(" , "), nil)
    helpers.assert_eq(subagent_form.next_in_cycle({ "fresh", "fork" }, "fresh"), "fork")
    helpers.assert_eq(subagent_form.next_in_cycle({ "fresh", "fork" }, "fork"), "fresh")
    helpers.assert_eq(
      subagent_form.is_workspace_conflict({ code = "workspace_input_conflict" }),
      true
    )
    helpers.assert_eq(subagent_form.is_workspace_conflict("other"), false)

    with_stubs({
      { thread, { get = const({ entry_lineage = { { thread_id = "t1", entry_id = "e1" } } }) } },
    }, function()
      local dedup = subagent_form.build_source_lineage("t1", "e1")
      helpers.assert_eq(#dedup, 1)
      local appended = subagent_form.build_source_lineage("t1", "e2")
      helpers.assert_eq(#appended, 2)
      helpers.assert_eq(appended[2], { thread_id = "t1", entry_id = "e2" })
    end)
  end
)

suite.test(
  "subagent_form resolves and formats execution workspaces for worktree and fallback",
  function()
    local src = { id = "ws-src", name = "Main" }
    local id1, n1 = subagent_form.resolve_execution_workspace(
      { workspace = { mode = "current" } },
      {},
      src,
      false
    )
    helpers.assert_eq(id1, "ws-src")
    helpers.assert_eq(n1, nil)

    local id2, n2 = subagent_form.resolve_execution_workspace(
      { workspace = { mode = "worktree" } },
      {},
      src,
      true
    )
    helpers.assert_eq(id2, nil)
    helpers.assert_eq(n2, nil)

    local id3, n3 = subagent_form.resolve_execution_workspace(
      { workspace = { mode = "worktree" } },
      {},
      src,
      false
    )
    helpers.assert_eq(id3, "ws-src")
    helpers.assert_contains(n3, "Worktree isolation unavailable")

    helpers.assert_contains(
      subagent_form.format_workspace_value({ mode = "worktree", base_ref = "main" }, {
        source_ws = src,
        worktree_ok = false,
        is_fanout = true,
      }),
      "worktree unavailable"
    )
    helpers.assert_eq(
      subagent_form.format_workspace_value({ mode = "worktree", base_ref = "main" }, {
        source_ws = src,
        worktree_ok = true,
        is_fanout = true,
      }),
      "worktree (isolated per task, base=main)"
    )
  end
)

suite.test(
  "subagent_form validates fanout entries and builds initial state and form lines",
  function()
    local bad1, err1 = subagent_form.normalize_fanout_entries({})
    helpers.assert_eq(bad1, nil)
    helpers.assert_contains(err1, "non-empty list")
    local bad2, err2 = subagent_form.normalize_fanout_entries({ { goal = "" } })
    helpers.assert_eq(bad2, nil)
    helpers.assert_contains(err2, "goal is required")

    local entries = assert(subagent_form.normalize_fanout_entries({
      { task = { goal = "Task A" }, title = "A", label = "Label A" },
    }))
    helpers.assert_eq(entries[1].label, "Label A")

    with_stubs({
      { thread, { resolve_fork_entry_id = const("e-fork"), get = const(nil) } },
    }, function()
      local st = subagent_form.build_initial_state(
        { split_skill = true, dispatch_mode = "fanout" },
        "t1",
        { id = "t1", composer_draft = "draft goal" },
        nil,
        { "fresh", "fork" }
      )
      helpers.assert_eq(st.goal, "draft goal")
      helpers.assert_eq(st.source_entry_id, "e-fork")
      local lines, _, key_to_row = subagent_form.build_form_lines(st, {
        source_ws = { id = "w1", name = "Main" },
        worktree_ok = true,
        supported_context_modes = { "fresh", "fork" },
        allow_fanout = true,
      })
      assert(key_to_row.dispatch_mode ~= nil)
      helpers.assert_contains(table.concat(lines, "\n"), "[ Spawn Subagent ]")
    end)
  end
)

suite.test("subagent_form merges fanout task input and builds conflict picker items", function()
  local merged = subagent_form.build_fanout_task_input(
    { goal = "G", model = "keep-m", instructions = "Base" },
    {
      role = "reviewer",
      context_mode = "fresh",
      workspace = { mode = "current" },
      instructions = "Extra",
    },
    { thinking = true },
    "t-parent"
  )
  helpers.assert_eq(merged.model, "keep-m")
  helpers.assert_eq(merged.role, "reviewer")
  helpers.assert_eq(merged.instructions, "Base\n\nExtra")
  helpers.assert_eq(merged.source_thread_id, "t-parent")

  with_stubs({ { workspace, { get = const({ name = "ExecWs" }) } } }, function()
    local items = subagent_form.build_conflict_picker_items({
      reason = "Dirty overlap",
      source_root = "/a",
      execution_root = "/b",
      execution_workspace_id = "w-exec",
      files = { "app.lua" },
    }, { name = "SrcWs" })
    helpers.assert_eq(items[#items - 2].kind, "continue_in_execution")
    helpers.assert_eq(items[#items - 1].kind, "share_source")
    helpers.assert_eq(items[#items].kind, "cancel")
  end)
end)

suite.test("subagent_create validates missing workspace and invalid fanout entries", function()
  with_stubs({
    { tabline, { resolve_active_thread = const(nil) } },
    { workspace, { current = const(nil), resolve = const(nil, "unknown ws") } },
  }, function(notices)
    local h1, e1 = subagent_create.open({})
    helpers.assert_eq(h1, nil)
    helpers.assert_eq(e1, "no active workspace")
    local h2, e2 = subagent_create.open({ source_workspace_id = "bad" })
    helpers.assert_eq(h2, nil)
    helpers.assert_eq(e2, "unknown ws")
    local h3, e3 = subagent_create.open({ task_packages = {} })
    helpers.assert_eq(h3, nil)
    helpers.assert_contains(e3, "non-empty list")
    helpers.assert_eq(#notices, 3)
  end)
end)

local function with_subagent_form_env(fn)
  local spy = make_float_spy()
  local ws = { id = "w1", name = "Main", project_id = "p1" }
  local ws2 = { id = "w2", name = "Other", project_id = "p1", branch = "feat/b" }
  local th = { id = "t1", ws_id = "w1", title = "Parent" }
  with_stubs({
    { tabline, { resolve_active_thread = const(th) } },
    { workspace, { get = const(ws), current = const(ws), list = const({ ws, ws2 }) } },
    {
      thread,
      {
        get = const(th),
        list = const({ th }),
        list_branches = const({ { entry_id = "b1", depth = 2, text = "branch msg" } }),
        get_history_entries = const({ { entry_id = "e1", role = "user", text = "msg" } }),
        available_models = const({ { provider = "anthropic", id = "claude-sonnet" } }),
        get_available_thinking_levels = const({ "low", "high" }),
        resolve_fork_entry_id = const("e1"),
      },
    },
    {
      subagents,
      {
        supported_context_modes = const({ "fresh", "fork" }),
        validate_context_mode = function(m)
          return m == "fresh" or m == "fork", "bad mode"
        end,
        effective_capabilities = const({ optional = { worktree = true } }),
      },
    },
    { floats, spy.stubs },
  }, function(notices)
    fn(spy, notices)
  end)
end

suite.test(
  "subagent_create form set_field and field editors update model, thinking, and toggles",
  function()
    local cancelled = 0
    with_subagent_form_env(function(spy)
      local h = assert(subagent_create.open({
        parent_thread_id = "t1",
        build_fanout = const({}),
        on_cancel = function()
          cancelled = cancelled + 1
        end,
      }))
      helpers.assert_eq(h.set_field("context_mode", "invalid"), false)
      assert(h.set_field("tools", "read, bash"))
      edit_form_field(h, "goal")
      spy.input.on_submit("Implement feature")
      edit_form_field(h, "model")
      pick_by(spy.picker, "kind", "model")
      edit_form_field(h, "thinking")
      pick_by(spy.picker, "kind", "thinking")
      edit_form_field(h, "foreground", true)
      edit_form_field(h, "role", true)
      edit_form_field(h, "workspace", true)
      local st = h.get_state()
      helpers.assert_eq(st.goal, "Implement feature")
      helpers.assert_eq(st.model, "anthropic/claude-sonnet")
      helpers.assert_eq(st.thinking, "low")
      helpers.assert_eq(st.foreground, true)
      helpers.assert_eq(st.role, "reviewer")
      helpers.assert_eq(st.workspace.mode, "current")
      h.cancel()
      helpers.assert_eq(cancelled, 1)
    end)
  end
)

suite.test(
  "subagent_create form pickers update context_mode, source branch, workspace, and custom model",
  function()
    with_subagent_form_env(function(spy)
      local h = assert(subagent_create.open({ parent_thread_id = "t1", build_fanout = const({}) }))
      edit_form_field(h, "dispatch_mode")
      edit_form_field(h, "context_mode")
      pick_by(spy.picker, "value", "fork")
      edit_form_field(h, "fork_entry_id")
      spy.input.on_submit("e-fork")
      edit_form_field(h, "source_thread_id")
      pick_by(spy.picker, "kind", "thread")
      edit_form_field(h, "source_branch")
      pick_by(spy.picker, "kind", "branch")
      edit_form_field(h, "source_branch")
      pick_by(spy.picker, "kind", "entry")
      edit_form_field(h, "workspace")
      pick_by(spy.picker, "ws_id", "w2")
      edit_form_field(h, "model")
      pick_by(spy.picker, "kind", "custom")
      spy.input.on_submit("openai/gpt-5")
      edit_form_field(h, "skills")
      spy.input.on_submit("review, debug")
      local st = h.get_state()
      helpers.assert_eq(st.dispatch_mode, "fanout")
      helpers.assert_eq(st.context_mode, "fork")
      helpers.assert_eq(st.fork_entry_id, "e-fork")
      helpers.assert_eq(st.source_branch_leaf_id, "b1")
      helpers.assert_eq(st.source_entry_id, "e1")
      helpers.assert_eq(st.workspace.ws_id, "w2")
      helpers.assert_eq(st.model, "openai/gpt-5")
      helpers.assert_eq(st.skills, { "review", "debug" })
      h.cancel()
    end)
  end
)

suite.test(
  "subagent_create submit resolves workspace conflict via conflict picker and spawns",
  function()
    local spy = make_float_spy()
    local ws = { id = "w1", name = "Main", project_id = "p1" }
    local attempts, spawned_res = 0, nil
    with_stubs({
      { tabline, { resolve_active_thread = const(nil), open_thread = const() } },
      { workspace, { get = const(ws), current = const(ws), list = const({ ws }) } },
      {
        thread,
        {
          get = const(nil),
          spawn_subagent = function(pkg, opts)
            attempts = attempts + 1
            if attempts == 1 then
              return nil,
                { code = "workspace_input_conflict", reason = "dirty files", files = { "a.lua" } }
            end
            local th_out = { id = "tc", title = pkg.goal }
            return { run = { run_id = "r1" }, thread = th_out, opts = opts }, nil
          end,
        },
      },
      {
        subagents,
        {
          supported_context_modes = const({ "fresh" }),
          effective_capabilities = const({ optional = { worktree = true } }),
        },
      },
      { floats, spy.stubs },
    }, function()
      local h = assert(subagent_create.open({
        task = { goal = "Fix bug", foreground = false },
        on_spawn = function(r)
          spawned_res = r
        end,
      }))
      local _, conflict = h.submit()
      helpers.assert_eq(conflict.code, "workspace_input_conflict")
      pick_by(spy.picker, "kind", "continue_in_execution")
      helpers.assert_eq(attempts, 2)
      helpers.assert_eq(spawned_res.run.run_id, "r1")
      helpers.assert_eq(h.is_open(), false)
    end)
  end
)

suite.test(
  "subagent_create fanout submit falls back when worktree unavailable and notifies partial errors",
  function()
    local ws = { id = "w1", name = "Main", project_id = "p1" }
    local captured_items = nil
    with_stubs({
      { tabline, { resolve_active_thread = const(nil) } },
      { workspace, { get = const(ws), current = const(ws), list = const({ ws }) } },
      {
        thread,
        {
          get = const(nil),
          spawn_subagent_fanout = function(items)
            captured_items = items
            return {
              spawned = { { run = { run_id = "r1" }, thread = { id = "t1" } } },
              errors = { { error = "second failed" } },
              count = 1,
            },
              nil
          end,
        },
      },
      {
        subagents,
        {
          supported_context_modes = const({ "fresh" }),
          effective_capabilities = const({ optional = { worktree = false } }),
        },
      },
    }, function(notices)
      local h = assert(subagent_create.open_fanout({
        task_packages = { { goal = "Step 1" }, { goal = "Step 2" } },
      }))
      local res, err = h.submit()
      helpers.assert_eq(err, nil)
      helpers.assert_eq(res.count, 1)
      helpers.assert_eq(captured_items[1].task_package.workspace.mode, "current")
      helpers.assert_contains(notices[1].msg, "Worktree isolation unavailable")
      helpers.assert_contains(notices[2].msg, "1 failed")
    end)
  end
)

local SAMPLE_PLAN = {
  revision = 3,
  goal = "Ship feature",
  items = {
    {
      id = "p1",
      title = "Build parser",
      status = "pending",
      blocked_by = { "p0" },
      steps = {
        {
          brief = "parse tokens",
          summary = "drafted",
          completion = "tests green",
          refs = { files = { "a.lua" }, specs = { "spec.md" } },
        },
      },
    },
  },
}

suite.test(
  "plan_dispatch build_create_opts validates errors and builds plan task metadata",
  function()
    local th = { id = "t1", ws_id = "w1" }
    with_stubs({
      { workspace, { get = const({ id = "w1", name = "Main" }) } },
      {
        thread,
        {
          get = function(id)
            return id == "t1" and th or nil
          end,
          get_plan = const(SAMPLE_PLAN),
          find_plan_item = function(_, id)
            return id == "p1" and SAMPLE_PLAN.items[1] or nil
          end,
        },
      },
    }, function()
      local bad, err = plan_dispatch.build_create_opts("missing", "p1")
      helpers.assert_eq(bad, nil)
      helpers.assert_contains(err, "unknown thread")

      local opts = assert(plan_dispatch.build_create_opts("t1", "p1", { workspace = "current" }))
      helpers.assert_eq(opts.task.dedupe_key, "plan_item:t1:p1:rev3")
      helpers.assert_eq(opts.task.completion, "tests green")
      helpers.assert_eq(opts.task.workspace, { mode = "current" })
      helpers.assert_contains(opts.task.instructions, "Referenced files: a.lua")
      helpers.assert_eq(opts.task.attachments[1].kind, "plan")
    end)
  end
)

suite.test(
  "plan_dispatch open_item blocks read-only and non-dispatchable statuses and delegates on spawn",
  function()
    local item = { id = "p1", title = "Work", status = "delegated" }
    local read_only, captured_opts, delegated_calls = true, nil, 0
    local function is_ro()
      return read_only
    end
    local function fake_delegate()
      delegated_calls = delegated_calls + 1
      return { id = "p1", status = "delegated" }, nil
    end
    local function fake_open(o)
      captured_opts = o
      return { open = true }, nil
    end
    with_stubs({
      { workspace, { get = const({ id = "w1" }), is_read_only = is_ro } },
      {
        thread,
        {
          get = const({ id = "t1", ws_id = "w1" }),
          get_plan = const({ revision = 1, items = { item } }),
          find_plan_item = const(item),
          delegate_plan_item = fake_delegate,
        },
      },
      { subagent_create, { open = fake_open } },
    }, function()
      local _, e1 = plan_dispatch.open_item("t1", "p1")
      helpers.assert_eq(e1, "read_only")
      read_only = false
      local _, e2 = plan_dispatch.open_item("t1", "p1")
      helpers.assert_eq(e2, "already_delegated")
      item.status = "done"
      local _, e3 = plan_dispatch.open_item("t1", "p1")
      helpers.assert_eq(e3, "item_not_dispatchable")
      item.status = "pending"
      assert(plan_dispatch.open_item("t1", "p1") ~= nil)
      local res = { run = { run_id = "r1" }, thread = { id = "tc" } }
      captured_opts.on_spawn(res)
      helpers.assert_eq(delegated_calls, 1)
      helpers.assert_eq(res.plan_item.status, "delegated")
    end)
  end
)

suite.test(
  "plan_dispatch dispatch_unblocked handles empty ready list and delegates batch on confirm",
  function()
    local item = { id = "p1", title = "Ready step", status = "pending" }
    local ready_list, synced = {}, 0
    local function fake_open_fanout(o)
      return {
        submit = function()
          local entry =
            { meta = { item_id = "p1" }, run = { run_id = "r1" }, thread = { id = "tc" } }
          return o.on_spawn({ spawned = { entry }, errors = {} }), nil
        end,
      },
        nil
    end
    with_stubs({
      { workspace, { get = const({ id = "w1" }), is_read_only = const(false) } },
      {
        thread,
        {
          get = const({ id = "t1", ws_id = "w1", plan_doc_revision = 1 }),
          get_plan = const({ revision = 2, items = { item } }),
          find_plan_item = const(item),
          ready_plan_items = function()
            return ready_list
          end,
          delegate_plan_item = const({ id = "p1", status = "delegated" }, nil),
          plan_doc_path = const(nil),
          sync_plan_doc = function()
            synced = synced + 1
          end,
        },
      },
      { subagent_create, { open_fanout = fake_open_fanout } },
    }, function(notices)
      local _, e1 = plan_dispatch.dispatch_unblocked({ thread_id = "t1" })
      helpers.assert_eq(e1, "no_ready_items")
      ready_list = { item }
      local res, err = plan_dispatch.dispatch_unblocked({ thread_id = "t1", confirm = true })
      helpers.assert_eq(err, nil)
      helpers.assert_eq(res.count, 1)
      helpers.assert_eq(synced, 1)
      helpers.assert_contains(notices[#notices].msg, "Dispatched 1 unblocked plan item")
    end)
  end
)

suite.run()
