local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local review_fix_loop = require("pide.review.fix_loop")
local review_refs = require("pide.review.refs")
local review_requirement = require("pide.review.requirement")
local review_reviewer = require("pide.review.reviewer")
local review_run = require("pide.review.run")
local review_scope_ui = require("pide.review.scope_ui")
local run_store = require("pide.review.run_store")
local run_ui = require("pide.review.run_ui")
local thread = require("pide.thread")
local ui = require("pide.ui")
local workspace = require("pide.workspace")

local suite = helpers.new_suite("review run_ui unit")

local SHA_A = string.rep("a", 40)
local SHA_B = string.rep("b", 40)

local function feed(keys)
  local tc = vim.api.nvim_replace_termcodes(keys, true, false, true)
  vim.api.nvim_feedkeys(tc, "tx", false)
end

local function close_active_floats()
  run_ui.reset()
  for _, fl in ipairs(vim.list_slice(ui.floats.active_floats())) do
    if fl and type(fl.close) == "function" then
      pcall(fl.close, { restore_focus = false })
    end
  end
end

local function has_notice(notices, needle)
  for _, n in ipairs(notices) do
    if tostring(n.msg):find(needle, 1, true) ~= nil then
      return true
    end
  end
  return false
end

---@param overrides? table
---@param fn fun(env: table)
local function with_run_ui_env(overrides, fn)
  overrides = overrides or {}
  local notices = {}
  local ws = overrides.ws
    or {
      id = "ws-1",
      name = "demo",
      root = "/fake/repo",
      branch = "main",
      project_id = "proj-1",
      read_only = false,
    }
  local ws_list = overrides.ws_list
    or {
      ws,
      {
        id = "ws-wt",
        name = "demo-wt",
        root = "/fake/wt",
        branch = "feat/wt",
        project_id = "proj-1",
      },
    }
  local ws_map = {}
  for _, item in ipairs(ws_list) do
    ws_map[item.id] = item
  end
  local threads = overrides.threads
    or {
      { id = "th-1", ws_id = ws.id, title = "HostThread", status = "idle", model = "m1" },
      { id = "th-2", ws_id = ws.id, title = "TargetThread", status = "running" },
    }
  local thread_map = {}
  for _, th in ipairs(threads) do
    thread_map[th.id] = th
  end

  local active_tid = "th-1"
  if overrides.active_thread_id == false then
    active_tid = nil
  elseif overrides.active_thread_id ~= nil then
    active_tid = overrides.active_thread_id
  end

  local env = {
    ws = ws,
    ws_map = ws_map,
    threads = threads,
    thread_map = thread_map,
    notices = notices,
    active_thread_id = active_tid,
    resolve_scope = overrides.resolve_scope,
    resolve_frozen_scope = overrides.resolve_frozen_scope,
    resolve_requirement = overrides.resolve_requirement,
    validate_exec_ws = overrides.validate_exec_ws,
    start_reviewer_run = overrides.start_reviewer_run,
    create_thread = overrides.create_thread,
    open_scope_picker = overrides.open_scope_picker,
    runs = overrides.runs or {},
    findings_by_run = overrides.findings_by_run or {},
    dispatchable_fn = overrides.dispatchable_fn,
    route_rework = overrides.route_rework,
    compute_inc_scope = overrides.compute_inc_scope,
    start_rereview = overrides.start_rereview,
  }

  local patches = {
    {
      vim,
      "notify",
      function(msg, level)
        table.insert(notices, { msg = tostring(msg), level = level })
      end,
    },
    {
      run_store,
      "resolve_workspace",
      overrides.resolve_workspace or function(ws_id)
        if ws_id == nil then
          return env.ws, nil
        end
        local found = env.ws_map[ws_id]
        if not found then
          return nil, "unknown workspace: " .. tostring(ws_id)
        end
        return found, nil
      end,
    },
    {
      workspace,
      "is_read_only",
      function(w)
        return type(w) == "table" and w.read_only == true
      end,
    },
    {
      workspace,
      "get",
      function(id)
        return env.ws_map[id]
      end,
    },
    {
      workspace,
      "list",
      function()
        return ws_list
      end,
    },
    {
      thread,
      "get",
      function(id)
        return env.thread_map[id]
      end,
    },
    {
      thread,
      "list",
      function(ws_id)
        local out = {}
        for _, th in ipairs(env.threads) do
          if th.ws_id == ws_id then
            table.insert(out, th)
          end
        end
        return out
      end,
    },
    {
      thread,
      "create",
      function(opts)
        if env.create_thread then
          return env.create_thread(opts)
        end
        local id = "th-new-" .. tostring(#env.threads + 1)
        local created = { id = id, ws_id = opts.ws_id, title = "NewThread", status = "idle" }
        table.insert(env.threads, created)
        env.thread_map[id] = created
        return created, nil
      end,
    },
    {
      thread,
      "available_models",
      function()
        return overrides.models
          or {
            { provider = "mock", id = "sonnet" },
            { provider = "", id = "local-model" },
          }
      end,
    },
    {
      thread,
      "get_available_thinking_levels",
      function()
        return overrides.thinking_levels or { "low", "high" }
      end,
    },
    {
      ui,
      "active_thread_id",
      function()
        return env.active_thread_id
      end,
    },
    {
      review_refs,
      "resolve_scope",
      function(root, spec)
        if env.resolve_scope then
          return env.resolve_scope(root, spec)
        end
        local kind = type(spec) == "table" and spec.kind or "uncommitted"
        return {
          kind = kind,
          base_ref = (type(spec) == "table" and spec.base_ref) or SHA_A,
          head_ref = kind == "uncommitted" and nil
            or ((type(spec) == "table" and spec.head_ref) or SHA_B),
          label = kind == "refs" and (SHA_A:sub(1, 7) .. ".." .. SHA_B:sub(1, 7)) or kind,
          resolved = true,
        },
          nil
      end,
    },
    {
      review_refs,
      "resolve_frozen_scope",
      function(root, spec, opts)
        if env.resolve_frozen_scope then
          return env.resolve_frozen_scope(root, spec, opts)
        end
        return { kind = "uncommitted", base_sha = SHA_A, snapshot_sha = SHA_B }, nil
      end,
    },
    {
      review_requirement,
      "resolve_requirement_fallback",
      function(opts)
        if env.resolve_requirement then
          return env.resolve_requirement(opts)
        end
        if opts.axes and opts.axes.spec == false then
          return { axes = opts.axes, source = "disabled", degraded = false }, nil
        end
        if opts.requirement == false then
          return {
            axes = { standards = true, spec = false },
            source = "standards_only",
            degraded = true,
            notice = "No requirement source found; degraded to Standards only.",
          },
            nil
        end
        local text = opts.requirement_text or "Goal: Verify launcher"
        return {
          axes = opts.axes or { standards = true, spec = true },
          requirement = { kind = "plan", ref = "plan:th-1", revision = "rev-1" },
          requirement_text = text,
          source = opts.requirement_text and "input" or "plan",
          degraded = false,
          summary = "Verify launcher",
        },
          nil
      end,
    },
    {
      review_reviewer,
      "validate_execution_workspace",
      function(s_ws, frozen, opts)
        if env.validate_exec_ws then
          return env.validate_exec_ws(s_ws, frozen, opts)
        end
        return true, nil
      end,
    },
    {
      review_reviewer,
      "start_reviewer_run",
      function(opts)
        if env.start_reviewer_run then
          return env.start_reviewer_run(opts)
        end
        return {
          review_run = { review_run_id = "revrun-1", ws_id = opts.ws_id },
          coverage = { covered_files = 2, total_files = 2, partial_coverage = false },
          on_complete = opts.on_complete,
        },
          nil
      end,
    },
    {
      review_scope_ui,
      "open_scope_picker",
      function(target_ws, opts, open_cb)
        if env.open_scope_picker then
          return env.open_scope_picker(target_ws, opts, open_cb)
        end
        if opts and type(opts.on_select) == "function" then
          opts.on_select({ kind = "refs", base_ref = SHA_A, head_ref = SHA_B })
        end
      end,
    },
    {
      review_run,
      "list_review_runs",
      function()
        return env.runs
      end,
    },
    {
      review_run,
      "get_review_run",
      function(rid)
        for _, r in ipairs(env.runs) do
          if r.review_run_id == rid then
            return r
          end
        end
        return nil
      end,
    },
    {
      review_run,
      "list_findings",
      function(rid)
        return env.findings_by_run[rid] or {}
      end,
    },
    {
      review_fix_loop,
      "list_dispatchable_findings",
      function(ws_id, rid, opts)
        if env.dispatchable_fn then
          return env.dispatchable_fn(ws_id, rid, opts)
        end
        return env.findings_by_run[rid] or {}, SHA_B, nil
      end,
    },
    {
      review_fix_loop,
      "route_rework",
      function(ws_id, rid, opts)
        if env.route_rework then
          return env.route_rework(ws_id, rid, opts)
        end
        return {
          route = opts.mode == "subagent" and "subagent" or "follow_up",
          finding_ids = opts.finding_ids,
          thread_id = "th-1",
          run_id = "sub-1",
        },
          nil
      end,
    },
    {
      review_fix_loop,
      "compute_incremental_scope",
      function(ws_id, rid, opts)
        if env.compute_inc_scope then
          return env.compute_inc_scope(ws_id, rid, opts)
        end
        return {
          base_ref = SHA_A,
          head_ref = SHA_B,
          changed_files = { "app.lua" },
          has_uncommitted = true,
        },
          nil
      end,
    },
    {
      review_fix_loop,
      "start_incremental_rereview",
      function(ws_id, rid, opts)
        if env.start_rereview then
          return env.start_rereview(ws_id, rid, opts)
        end
        return {
          review_run = { review_run_id = "revrun-2", parent_review_run_id = rid },
          on_complete = opts.on_complete,
        },
          nil
      end,
    },
  }

  local steps = {
    { label = "close active floats", fn = close_active_floats },
  }
  local ok, err = pcall(function()
    for _, p in ipairs(patches) do
      local tbl, key, val = p[1], p[2], p[3]
      local orig = tbl[key]
      table.insert(steps, 1, {
        label = "restore " .. key,
        fn = function()
          tbl[key] = orig
        end,
      })
      tbl[key] = val
    end
    fn(env)
  end)
  helpers.finalize(ok, err, steps)
end

suite.test("open_reviewer_launcher rejects missing or read-only workspace", function()
  with_run_ui_env({}, function(env)
    local missing, miss_err = run_ui.open_reviewer_launcher({ ws_id = "ws-none" })
    helpers.assert_eq(missing, nil)
    helpers.assert_contains(miss_err, "unknown workspace")
    helpers.assert_eq(has_notice(env.notices, "Reviewer launcher"), true)

    env.ws.read_only = true
    local ro, ro_err = run_ui.open_reviewer_launcher({ ws_id = env.ws.id })
    helpers.assert_eq(ro, nil)
    helpers.assert_eq(ro_err, "workspace is read-only")
    helpers.assert_eq(has_notice(env.notices, "read-only"), true)
  end)
end)

suite.test("open_reviewer_launcher validates scope, thread, target, and axes", function()
  with_run_ui_env({
    threads = {
      { id = "th-1", ws_id = "ws-1", title = "T1" },
      { id = "th-foreign", ws_id = "ws-other", title = "Other" },
    },
  }, function(env)
    local _, bad_parse = run_ui.open_reviewer_launcher({ scope = "refs=" })
    helpers.assert_contains(bad_parse, "refs= requires a value")

    local _, file_only = run_ui.open_reviewer_launcher({ scope = "app.lua" })
    helpers.assert_contains(file_only, "invalid review scope")

    env.resolve_scope = function()
      return nil, "bad git ref"
    end
    local _, bad_scope = run_ui.open_reviewer_launcher({})
    helpers.assert_eq(bad_scope, "bad git ref")
    env.resolve_scope = nil

    local _, bad_th = run_ui.open_reviewer_launcher({ thread_id = "th-missing" })
    helpers.assert_contains(bad_th, "unknown thread")

    local _, foreign_th = run_ui.open_reviewer_launcher({ thread_id = "th-foreign" })
    helpers.assert_contains(foreign_th, "different workspace")

    local _, bad_target = run_ui.open_reviewer_launcher({ target_thread_id = "th-foreign" })
    helpers.assert_contains(bad_target, "target_thread_id must belong")

    local _, bad_axes =
      run_ui.open_reviewer_launcher({ axes = { standards = false, spec = false } })
    helpers.assert_contains(bad_axes, "at least one review axis")
  end)
end)

suite.test("open_reviewer_launcher opens no-thread prompt for Cancel, error, and Create", function()
  local cancelled = 0
  with_run_ui_env({ threads = {}, active_thread_id = false }, function(env)
    local p1 = assert(run_ui.open_reviewer_launcher({
      on_cancel = function()
        cancelled = cancelled + 1
      end,
    }))
    helpers.assert_eq(p1.mode, "no_thread_prompt")
    p1.confirm()
    helpers.assert_eq(cancelled, 1)

    env.create_thread = function()
      return nil, "disk full"
    end
    local p2 = assert(run_ui.open_reviewer_launcher({}))
    p2.move(1)
    p2.confirm()
    helpers.assert_eq(has_notice(env.notices, "Create Thread failed"), true)
    helpers.assert_eq(run_ui.current_launcher(), nil)

    env.create_thread = nil
    local p3 = assert(run_ui.open_reviewer_launcher({}))
    p3.move(1)
    p3.confirm()
    local launcher = assert(run_ui.current_launcher())
    helpers.assert_eq(launcher.mode, "reviewer_launcher")
    helpers.assert_eq(#env.threads, 1)
  end)
end)

suite.test("open_reviewer_launcher renders preview truncation, worktree, and notices", function()
  with_run_ui_env({}, function(env)
    local long_req = table.concat({ "L1", "L2", "L3", "L4", "L5", "L6", "L7", "L8" }, "\n")
    local h = assert(run_ui.open_reviewer_launcher({
      execution_workspace_id = "ws-wt",
      requirement_text = long_req,
      target_thread_id = "th-2",
    }, {
      current_diff = { ws_id = env.ws.id, scope = { kind = "commit", head_ref = SHA_B } },
    }))
    local text = helpers.buf_text(h.buf)
    helpers.assert_contains(text, "worktree: demo-wt (feat/wt)")
    helpers.assert_contains(text, "TargetThread (th-2)")
    helpers.assert_contains(text, "... (2 more line(s))")
    helpers.assert_contains(text, "[ Confirm & Launch Reviewer ]")

    h.set_field("requirement", false)
    local degraded_text = helpers.buf_text(h.buf)
    helpers.assert_contains(degraded_text, "Standards only (degraded; no requirement found)")
    helpers.assert_contains(degraded_text, "Notice: No requirement source found")
  end)
end)

suite.test("launcher keyboard navigation handles j/k/arrows and q/Esc cancel", function()
  local cancelled = 0
  with_run_ui_env({}, function()
    local h = assert(run_ui.open_reviewer_launcher({
      scope = "commit=HEAD",
      on_cancel = function()
        cancelled = cancelled + 1
      end,
    }))
    vim.api.nvim_set_current_win(h.win)
    local start_row = vim.api.nvim_win_get_cursor(h.win)[1]
    helpers.assert_eq(start_row, h.field_rows.__submit)
    feed("k")
    helpers.assert_eq(vim.api.nvim_win_get_cursor(h.win)[1], h.field_rows.thinking)
    feed("<Up>")
    helpers.assert_eq(vim.api.nvim_win_get_cursor(h.win)[1], h.field_rows.model)
    feed("j")
    helpers.assert_eq(vim.api.nvim_win_get_cursor(h.win)[1], h.field_rows.thinking)
    feed("<Down>")
    helpers.assert_eq(vim.api.nvim_win_get_cursor(h.win)[1], h.field_rows.__submit)
    feed("q")
    helpers.assert_eq(h.is_open(), false)
    helpers.assert_eq(cancelled, 1)

    local h2 = assert(run_ui.open_reviewer_launcher({
      on_cancel = function()
        cancelled = cancelled + 1
      end,
    }))
    vim.api.nvim_set_current_win(h2.win)
    feed("<Esc>")
    helpers.assert_eq(h2.is_open(), false)
    helpers.assert_eq(cancelled, 2)
  end)
end)

suite.test("launcher Space toggles execution workspace and cycles axes", function()
  with_run_ui_env({}, function()
    local h = assert(run_ui.open_reviewer_launcher({}))
    vim.api.nvim_set_current_win(h.win)
    vim.api.nvim_win_set_cursor(h.win, { h.field_rows.workspace, 0 })
    feed("<Space>")
    helpers.assert_eq(h.get_state().workspace.mode, "current")
    feed("<Space>")
    helpers.assert_eq(h.get_state().workspace.mode, "worktree")

    vim.api.nvim_win_set_cursor(h.win, { h.field_rows.axes, 0 })
    feed("<Space>")
    helpers.assert_eq(h.get_state().axes, { standards = true, spec = false })
    helpers.assert_contains(helpers.buf_text(h.buf), "(Spec disabled)")
    feed("<CR>")
    helpers.assert_eq(h.get_state().axes, { standards = false, spec = true })
    helpers.assert_contains(helpers.buf_text(h.buf), "Spec only")
    feed("e")
    helpers.assert_eq(h.get_state().axes, { standards = true, spec = true })
  end)
end)

suite.test("launcher field pickers update scope, workspace, and target thread", function()
  with_run_ui_env({}, function()
    local h = assert(run_ui.open_reviewer_launcher({}))
    vim.api.nvim_set_current_win(h.win)

    vim.api.nvim_win_set_cursor(h.win, { h.field_rows.scope, 0 })
    feed("<CR>")
    helpers.assert_eq(h.get_state().resolved_scope.kind, "refs")

    vim.api.nvim_win_set_cursor(h.win, { h.field_rows.workspace, 0 })
    feed("<CR>")
    local ws_picker = assert(ui.floats.active_floats()[2])
    ws_picker.move(2)
    ws_picker.confirm()
    helpers.assert_eq(h.get_state().workspace.ws_id, "ws-wt")

    vim.api.nvim_win_set_cursor(h.win, { h.field_rows.target_thread_id, 0 })
    feed("<CR>")
    local tgt_picker = assert(ui.floats.active_floats()[2])
    tgt_picker.move(2)
    tgt_picker.confirm()
    helpers.assert_eq(h.get_state().target_thread_id, "th-2")

    vim.api.nvim_win_set_cursor(h.win, { h.field_rows.target_thread_id, 0 })
    feed("<CR>")
    local tgt_picker2 = assert(ui.floats.active_floats()[2])
    tgt_picker2.confirm()
    helpers.assert_eq(h.get_state().target_thread_id, nil)
  end)
end)

suite.test("launcher host thread picker creates new thread and notifies on failure", function()
  with_run_ui_env({}, function(env)
    local h = assert(run_ui.open_reviewer_launcher({}))
    vim.api.nvim_set_current_win(h.win)

    env.create_thread = function()
      return nil, "cannot create"
    end
    vim.api.nvim_win_set_cursor(h.win, { h.field_rows.thread_id, 0 })
    feed("<CR>")
    local picker_err = assert(ui.floats.active_floats()[2])
    picker_err.move(2)
    picker_err.confirm()
    helpers.assert_eq(has_notice(env.notices, "Create Thread failed"), true)
    helpers.assert_eq(h.get_state().thread_id, "th-1")

    env.create_thread = nil
    vim.api.nvim_win_set_cursor(h.win, { h.field_rows.thread_id, 0 })
    feed("<CR>")
    local picker_ok = assert(ui.floats.active_floats()[2])
    picker_ok.move(2)
    picker_ok.confirm()
    helpers.assert_eq(h.get_state().thread_id, "th-new-3")
  end)
end)

suite.test("launcher requirement picker supports custom text, skip, and auto-detect", function()
  with_run_ui_env({}, function()
    local h = assert(run_ui.open_reviewer_launcher({}))
    vim.api.nvim_set_current_win(h.win)

    vim.api.nvim_win_set_cursor(h.win, { h.field_rows.requirement, 0 })
    feed("<CR>")
    local req_p1 = assert(ui.floats.active_floats()[2])
    req_p1.confirm()
    local req_in = assert(ui.floats.active_floats()[2])
    vim.api.nvim_buf_set_lines(req_in.buf, 0, -1, false, { "Custom spec text" })
    req_in.submit()
    helpers.assert_eq(h.get_state().requirement_text, "Custom spec text")

    vim.api.nvim_win_set_cursor(h.win, { h.field_rows.requirement, 0 })
    feed("<CR>")
    local req_p2 = assert(ui.floats.active_floats()[2])
    req_p2.move(2)
    req_p2.confirm()
    helpers.assert_eq(h.get_state().requirement, false)

    vim.api.nvim_win_set_cursor(h.win, { h.field_rows.requirement, 0 })
    feed("<CR>")
    local req_p3 = assert(ui.floats.active_floats()[2])
    req_p3.move(1)
    req_p3.confirm()
    helpers.assert_eq(h.get_state().requirement, nil)
  end)
end)

suite.test("launcher model and thinking pickers support presets, custom, and default", function()
  with_run_ui_env({}, function()
    local h = assert(run_ui.open_reviewer_launcher({}))
    vim.api.nvim_set_current_win(h.win)

    vim.api.nvim_win_set_cursor(h.win, { h.field_rows.model, 0 })
    feed("<CR>")
    local mp1 = assert(ui.floats.active_floats()[2])
    mp1.move(2)
    mp1.confirm()
    helpers.assert_eq(h.get_state().model, "mock/sonnet")

    vim.api.nvim_win_set_cursor(h.win, { h.field_rows.model, 0 })
    feed("<CR>")
    local mp2 = assert(ui.floats.active_floats()[2])
    mp2.move(1)
    mp2.confirm()
    local minput = assert(ui.floats.active_floats()[2])
    vim.api.nvim_buf_set_lines(minput.buf, 0, -1, false, { "custom/model" })
    minput.submit()
    helpers.assert_eq(h.get_state().model, "custom/model")

    vim.api.nvim_win_set_cursor(h.win, { h.field_rows.model, 0 })
    feed("<CR>")
    ui.floats.active_floats()[2].confirm()
    helpers.assert_eq(h.get_state().model, nil)

    vim.api.nvim_win_set_cursor(h.win, { h.field_rows.thinking, 0 })
    feed("<CR>")
    local tp = assert(ui.floats.active_floats()[2])
    tp.move(2)
    tp.confirm()
    helpers.assert_eq(h.get_state().thinking, "high")
  end)
end)

suite.test("launcher active_editor lifecycle, refresh, and save_active_editor", function()
  local launched = 0
  with_run_ui_env({
    start_reviewer_run = function(opts)
      launched = launched + 1
      return {
        review_run = { review_run_id = "revrun-" .. tostring(launched), ws_id = opts.ws_id },
        coverage = { covered_files = 1, total_files = 1, partial_coverage = false },
      },
        nil
    end,
  }, function()
    local orig_win = vim.api.nvim_get_current_win()
    helpers.assert_eq(run_ui.save_active_editor(), false)
    local h1 = assert(run_ui.open_reviewer_launcher({}))
    local h2 = assert(run_ui.open_reviewer_launcher({}))
    helpers.assert_eq(h1.is_open(), false)
    helpers.assert_eq(run_ui.current_launcher(), h2)

    h2.set_field("scope", { kind = "commit", head_ref = SHA_B })
    h2.set_field("workspace", { mode = "current", ws_id = "ws-1" })
    h2.refresh()
    helpers.assert_eq(h2.get_state().resolved_scope.kind, "commit")

    vim.api.nvim_set_current_win(orig_win)
    helpers.assert_eq(run_ui.save_active_editor(), false)
    vim.api.nvim_set_current_win(h2.win)
    helpers.assert_eq(run_ui.save_active_editor(), true)
    helpers.assert_eq(launched, 1)
    helpers.assert_eq(run_ui.current_launcher(), nil)
  end)
end)

suite.test("launcher submit blocks on read-only, missing, or unavailable threads", function()
  with_run_ui_env({ active_thread_id = false }, function(env)
    local h = assert(run_ui.open_reviewer_launcher({}))
    local r1, e1 = h.submit()
    helpers.assert_eq(r1, nil)
    helpers.assert_contains(e1, "host Thread is required")

    h.set_field("thread_id", "th-gone")
    local r2, e2 = h.submit()
    helpers.assert_eq(r2, nil)
    helpers.assert_contains(e2, "host Thread is unavailable")

    h.set_field("thread_id", "th-1")
    h.set_field("target_thread_id", "th-gone")
    local r3, e3 = h.submit()
    helpers.assert_eq(r3, nil)
    helpers.assert_contains(e3, "rework target Thread is unavailable")

    h.set_field("target_thread_id", nil)
    env.ws.read_only = true
    local r4, e4 = h.submit()
    helpers.assert_eq(r4, nil)
    helpers.assert_eq(e4, "workspace is read-only")
    helpers.assert_contains(helpers.buf_text(h.buf), "! workspace is read-only")
  end)
end)

suite.test(
  "launcher submit blocks on scope, requirement, frozen, worktree, launch errors",
  function()
    with_run_ui_env({}, function(env)
      local h = assert(run_ui.open_reviewer_launcher({}))

      env.resolve_scope = function()
        return nil, "scope vanished"
      end
      local _, e1 = h.submit()
      helpers.assert_eq(e1, "scope vanished")
      env.resolve_scope = nil

      env.resolve_requirement = function()
        return nil, "missing spec"
      end
      local _, e2 = h.submit()
      helpers.assert_eq(e2, "missing spec")
      env.resolve_requirement = nil

      env.resolve_frozen_scope = function()
        return nil, "snapshot failed"
      end
      local _, e3 = h.submit()
      helpers.assert_eq(e3, "snapshot failed")
      env.resolve_frozen_scope = nil

      env.validate_exec_ws = function()
        return false, "dirty worktree"
      end
      local _, e4 = h.submit()
      helpers.assert_eq(e4, "dirty worktree")
      env.validate_exec_ws = nil

      env.start_reviewer_run = function()
        return nil, "spawn error"
      end
      local _, e5 = h.submit()
      helpers.assert_eq(e5, "spawn error")
      helpers.assert_eq(h.is_open(), true)
    end)
  end
)

suite.test("launcher submit notifies launch coverage and wraps on_complete outcomes", function()
  local completed = {}
  local launched_cb = nil
  local captured_on_complete = nil
  with_run_ui_env({
    start_reviewer_run = function(opts)
      captured_on_complete = opts.on_complete
      return {
        review_run = { review_run_id = "revrun-9" },
        coverage = { covered_files = 1, total_files = 3, partial_coverage = true },
      },
        nil
    end,
  }, function(env)
    local h = assert(run_ui.open_reviewer_launcher({
      on_launch = function(res)
        launched_cb = res.review_run.review_run_id
      end,
      on_complete = function(outcome)
        table.insert(completed, outcome.status)
      end,
    }))
    vim.api.nvim_set_current_win(h.win)
    feed("<CR>")
    helpers.assert_eq(h.is_open(), false)
    helpers.assert_eq(launched_cb, "revrun-9")
    helpers.assert_eq(has_notice(env.notices, "partial 1/3"), true)

    captured_on_complete({
      review_run_id = "revrun-9",
      status = "completed",
      verdict = "findings_found",
      findings = { { finding_id = "f-1" } },
      coverage = { covered_files = 2, total_files = 2, partial_coverage = false },
    })
    captured_on_complete({
      review_run_id = "revrun-9",
      status = "failed",
      error = "timeout",
    })
    helpers.assert_eq(completed, { "completed", "failed" })
    helpers.assert_eq(has_notice(env.notices, "full 2/2 files"), true)
    helpers.assert_eq(has_notice(env.notices, "Reviewer failed (revrun-9): timeout"), true)
  end)
end)

suite.test("open_rework_picker enforces workspace, run lookup, and empty guards", function()
  with_run_ui_env({ runs = {} }, function(env)
    env.ws.read_only = true
    local _, ro_err = run_ui.open_rework_picker({})
    helpers.assert_eq(ro_err, "workspace is read-only")
    env.ws.read_only = false

    local _, unk_err = run_ui.open_rework_picker({ review_run_id = "revrun-missing" })
    helpers.assert_contains(unk_err, "unknown review run")

    local _, empty_err = run_ui.open_rework_picker({})
    helpers.assert_eq(empty_err, "no review runs")

    env.runs = { { review_run_id = "revrun-1", status = "completed" } }
    env.findings_by_run["revrun-1"] = {}
    local _, no_open_err = run_ui.open_rework_picker({})
    helpers.assert_eq(no_open_err, "no open findings")

    local _, direct_empty = run_ui.open_rework_picker({ review_run_id = "revrun-1" })
    helpers.assert_contains(direct_empty, "no dispatchable open findings")

    env.dispatchable_fn = function()
      return nil, nil, "store error"
    end
    local _, list_err = run_ui.open_rework_picker({ review_run_id = "revrun-1" })
    helpers.assert_eq(list_err, "store error")
  end)
end)

suite.test("open_rework_picker selects run and finding, routes rework, handles errors", function()
  local rework_res, rework_err = nil, nil
  local f1 = {
    finding_id = "f-1",
    severity = "must_fix",
    file = "app.lua",
    range = { start_line = 2, end_line = 4 },
    summary = "Guard nil",
    revision = SHA_B,
  }
  with_run_ui_env({
    runs = {
      { review_run_id = "revrun-1", status = "completed" },
      { review_run_id = "revrun-2", status = "completed" },
    },
    findings_by_run = { ["revrun-2"] = { f1 } },
  }, function(env)
    local rp = assert(run_ui.open_rework_picker({
      on_rework = function(res)
        rework_res = res
      end,
      on_error = function(err)
        rework_err = err
      end,
    }))
    helpers.assert_contains(helpers.buf_text(rp.buf), "revrun-2")
    rp.confirm()

    local fp = assert(ui.floats.active_floats()[1])
    helpers.assert_contains(helpers.buf_text(fp.buf), "app.lua:2-4")
    fp.confirm()
    helpers.assert_eq(rework_res.route, "follow_up")
    helpers.assert_eq(has_notice(env.notices, "Routed 1 finding(s)"), true)

    env.route_rework = function()
      return nil, "queue rejected"
    end
    local fp2 = assert(run_ui.open_rework_picker({
      review_run_id = "revrun-2",
      on_error = function(err)
        rework_err = err
      end,
    }))
    fp2.move(1)
    fp2.confirm()
    helpers.assert_eq(rework_err, "queue rejected")
    helpers.assert_eq(has_notice(env.notices, "Rework failed: queue rejected"), true)
  end)
end)

suite.test(
  "open_rereview_picker enforces workspace, run lookup, empty, and scope guards",
  function()
    with_run_ui_env({ runs = {} }, function(env)
      env.ws.read_only = true
      local _, ro_err = run_ui.open_rereview_picker({})
      helpers.assert_eq(ro_err, "workspace is read-only")
      env.ws.read_only = false

      local _, unk_err = run_ui.open_rereview_picker({ review_run_id = "revrun-none" })
      helpers.assert_contains(unk_err, "unknown review run")

      local _, no_runs = run_ui.open_rereview_picker({})
      helpers.assert_eq(no_runs, "no review runs")

      env.runs = { { review_run_id = "revrun-1", head_sha = SHA_B, status = "completed" } }
      env.compute_inc_scope = function()
        return nil, "no baseline"
      end
      local _, scope_err = run_ui.open_rereview_picker({ review_run_id = "revrun-1" })
      helpers.assert_eq(scope_err, "no baseline")
      helpers.assert_eq(has_notice(env.notices, "Incremental re-review failed"), true)
    end)
  end
)

suite.test("open_rereview_picker switches requirements via picker, custom, and keep", function()
  local prior = {
    review_run_id = "revrun-1",
    thread_id = "th-1",
    head_sha = SHA_A,
    status = "completed",
    axes = { standards = true, spec = true },
    requirement = { kind = "plan", ref = "plan:th-1", revision = "rev-1" },
    requirement_text = "Goal: v1",
  }
  with_run_ui_env({
    runs = { prior },
    resolve_requirement = function(opts)
      return {
        axes = { standards = true, spec = true },
        requirement = { kind = "plan", ref = "plan:th-1", revision = "rev-2" },
        requirement_text = opts.requirement_text or "Goal: refreshed",
      },
        nil
    end,
  }, function()
    local rp = assert(run_ui.open_rereview_picker({}))
    rp.confirm()
    local cf = assert(ui.floats.active_floats()[1])
    helpers.assert_eq(cf.mode, "rereview_confirm")
    helpers.assert_contains(helpers.buf_text(cf.buf), "[reused]")

    vim.api.nvim_set_current_win(cf.win)
    vim.api.nvim_win_set_cursor(cf.win, { cf.field_rows.requirement, 0 })
    feed("e")
    ui.floats.active_floats()[2].move(1)
    ui.floats.active_floats()[2].confirm()
    helpers.assert_contains(helpers.buf_text(cf.buf), "[switched]")

    vim.api.nvim_win_set_cursor(cf.win, { cf.field_rows.requirement, 0 })
    feed("<CR>")
    ui.floats.active_floats()[2].move(2)
    ui.floats.active_floats()[2].confirm()
    local inp = assert(ui.floats.active_floats()[2])
    vim.api.nvim_buf_set_lines(inp.buf, 0, -1, false, { "Goal: custom" })
    inp.submit()
    helpers.assert_eq(cf.get_state().requirement_text, "Goal: custom")

    vim.api.nvim_win_set_cursor(cf.win, { cf.field_rows.requirement, 0 })
    feed("<CR>")
    ui.floats.active_floats()[2].confirm()
    helpers.assert_eq(cf.get_state().requirement.revision, "rev-1")
  end)
end)

suite.test("open_rereview_picker submits incremental re-review and handles errors", function()
  local got_started, got_err = nil, nil
  local prior = {
    review_run_id = "revrun-1",
    thread_id = "th-1",
    head_sha = SHA_A,
    status = "completed",
    axes = { standards = true, spec = false },
  }
  with_run_ui_env({ runs = { prior } }, function(env)
    env.start_rereview = function()
      return nil, "rereview failed"
    end
    local cf = assert(run_ui.open_rereview_picker({
      review_run_id = "revrun-1",
      on_rereview = function(res)
        got_started = res
      end,
      on_error = function(err)
        got_err = err
      end,
    }))
    helpers.assert_contains(helpers.buf_text(cf.buf), "(Standards only)")

    local bad_res, bad_err = cf.submit()
    helpers.assert_eq(bad_res, nil)
    helpers.assert_eq(bad_err, "rereview failed")
    helpers.assert_eq(got_err, "rereview failed")
    helpers.assert_contains(helpers.buf_text(cf.buf), "! rereview failed")

    env.start_rereview = nil
    cf.set_requirement(nil, "Inline requirement text", { standards = true, spec = true })
    helpers.assert_contains(helpers.buf_text(cf.buf), "Inline requirement text")
    vim.api.nvim_set_current_win(cf.win)
    vim.api.nvim_win_set_cursor(cf.win, { cf.field_rows.__submit, 0 })
    feed("<CR>")
    helpers.assert_eq(cf.is_open(), false)
    helpers.assert_eq(got_started.review_run.review_run_id, "revrun-2")
    helpers.assert_eq(has_notice(env.notices, "Started incremental re-review"), true)
  end)
end)

suite.run()
