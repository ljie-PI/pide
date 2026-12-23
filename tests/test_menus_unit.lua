local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local menus = require("pide.menus")
local merge = require("pide.merge")
local pr = require("pide.pr")
local review = require("pide.review")
local thread = require("pide.thread")
local ui = require("pide.ui")
local workspace = require("pide.workspace")

local suite = helpers.new_suite("menus unit")

local DEFAULT_MENU_IDS = {
  "new_thread",
  "fork",
  "merge",
  "thread_search",
  "thread_rename",
  "thread_delete",
  "steer",
  "interrupt",
  "compact",
  "thread_tree",
  "model",
  "attach_image",
  "context_file",
  "context_buffer",
  "context_diagnostics",
  "context_git_diff",
  "context_manage",
  "plan",
  "tab_prev",
  "tab_next",
  "tab_first",
  "create_subagent",
  "split_skill",
  "review_scope",
  "review_run",
  "review_rework",
  "review_rereview",
  "workspace_attach",
  "workspace_rename",
  "workspace_archive",
  "workspace_restore",
  "workspace_handoff",
  "create_pr",
  "pr_status",
  "pr_comments",
  "pr_investigate_ci",
  "pr_sync_base",
  "pr_update",
  "pr_merge",
}

local function const(a, b)
  return function()
    return a, b
  end
end

local function rec(calls, tag)
  return function(arg)
    table.insert(calls, { tag, arg })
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
      label = "restore stubs and reset menus",
      fn = function()
        for i = #saved, 1, -1 do
          local s = saved[i]
          s.tbl[s.key] = s.orig
        end
        vim.notify = orig_notify
        menus.reset()
      end,
    },
  })
end

local function list_ids(ctx)
  local out = {}
  for _, item in ipairs(menus.list_items(ctx)) do
    table.insert(out, item.id)
  end
  return out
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

suite.test("menus registry exposes deterministic default ordering and restores on reset", function()
  with_stubs({}, function()
    menus.reset()
    helpers.assert_eq(list_ids(), DEFAULT_MENU_IDS)
    menus.register_item({
      id = "zeta_action",
      label = "Zeta",
      group = "z_custom",
      handler = const(),
    })
    menus.register_action({
      id = "alpha_action",
      label = "Alpha",
      group = "a_custom",
      handler = const(),
    })
    local ids = list_ids()
    helpers.assert_eq(ids[#ids - 1], "alpha_action")
    helpers.assert_eq(ids[#ids], "zeta_action")
    menus.reset()
    helpers.assert_eq(#menus.list_items(), #DEFAULT_MENU_IDS)
  end)
end)

suite.test("menus register_item updates existing id in place and validates spec fields", function()
  with_stubs({}, function()
    menus.reset()
    local spec = { id = "custom_item", key = "c", group = "thread", order = 25, handler = const() }
    menus.register_item(vim.tbl_extend("force", spec, { label = "Custom v1" }))
    menus.register_item(vim.tbl_extend("force", spec, { label = "Custom v2" }))
    local items = menus.list_items()
    helpers.assert_eq(items[3].id, "custom_item")
    helpers.assert_eq(items[3].label, "Custom v2")
    helpers.assert_eq(#items, #DEFAULT_MENU_IDS + 1)
    helpers.assert_eq(
      pcall(menus.register_item, { id = "", label = "x", handler = const() }),
      false
    )
    helpers.assert_eq(
      pcall(menus.register_item, { id = "x", label = "x", handler = "nope" }),
      false
    )
    menus.reset()
  end)
end)

suite.test("menus list_items filters via when predicates and swallows predicate errors", function()
  local managed_ws = { id = "ws-m", kind = "managed", archived = false, settled = false }
  with_stubs({
    { thread, { pending_ui_request = const({ id = "r1" }) } },
    {
      workspace,
      {
        get = const(managed_ws),
        is_read_only = const(false),
        list_settled = const({ { id = "ws-s" } }),
      },
    },
  }, function()
    menus.register_item({
      id = "broken_when",
      label = "Broken",
      when = function()
        error("boom")
      end,
      handler = const(),
    })
    local ids = list_ids({ thread_id = "t-ui", ws_id = "ws-m" })
    helpers.assert_contains(ids, "respond_ui")
    helpers.assert_contains(ids, "workspace_park")
    helpers.assert_contains(ids, "workspace_reactivate")
    assert(not vim.tbl_contains(ids, "broken_when"))
  end)
end)

suite.test("open_model_picker warns when no active thread exists", function()
  with_stubs({ { ui, { resolve_active_thread = const(nil) } } }, function(notices)
    local res, err = menus.open_model_picker()
    helpers.assert_eq(res, nil)
    helpers.assert_eq(err, "no active thread")
    helpers.assert_contains(notices[1].msg, "No active Thread")
  end)
end)

suite.test("open_model_picker applies model and thinking selection and warns on failure", function()
  local th = { id = "t1", title = "Demo", model = "m1", thinking = "low" }
  local calls, spy, refreshes = {}, make_float_spy(), 0
  with_stubs({
    {
      ui,
      {
        resolve_active_thread = const(th),
        refresh_winbars = function()
          refreshes = refreshes + 1
        end,
      },
    },
    { ui.floats, spy.stubs },
    {
      thread,
      {
        available_models = const({
          { provider = "anthropic", id = "m1" },
          { provider = "", id = "m2" },
        }),
        get_available_thinking_levels = const({ "low", "high" }),
        set_model = function(tid, p, m)
          table.insert(calls, { "model", tid, p, m })
          return m ~= "m2", m == "m2" and "model rejected" or nil
        end,
        set_thinking = function(tid, lvl)
          table.insert(calls, { "thinking", tid, lvl })
          return true, nil
        end,
      },
    },
  }, function(notices)
    assert(menus.open_model_picker("t1") ~= nil)
    local m1 = pick_by(spy.picker, "model", "m1")
    helpers.assert_contains(m1.label, "anthropic/m1 *")
    pick_by(spy.picker, "model", "m2")
    pick_by(spy.picker, "level", "high")
    helpers.assert_eq(calls, {
      { "model", "t1", "anthropic", "m1" },
      { "model", "t1", "", "m2" },
      { "thinking", "t1", "high" },
    })
    helpers.assert_eq(refreshes, 2)
    helpers.assert_contains(notices[1].msg, "Model update failed: model rejected")
  end)
end)

suite.test(
  "open_more_menu steer and interrupt handlers watch late rejections and warn on error",
  function()
    local th = { id = "t1", ws_id = "ws-1", title = "Work" }
    local spy, watched = make_float_spy(), nil
    with_stubs({
      {
        ui,
        { resolve_active_thread = const(th), sync_composer = const(), refresh_winbars = const() },
      },
      { ui.floats, spy.stubs },
      {
        thread,
        {
          send = const({ delivery_id = "d-1", accepted = false, queued = true }, nil),
          interrupt = const(nil, "not running"),
          watch_delivery = function(tid, did, opts)
            watched = { tid = tid, did = did, opts = opts }
          end,
        },
      },
    }, function(notices)
      menus.open_more_menu("t1")
      pick_by(spy.picker, "id", "steer")
      spy.input.on_submit("redirect")
      helpers.assert_eq(watched.did, "d-1")
      watched.opts.on_rejected({ error = "late reject" })
      helpers.assert_contains(notices[1].msg, "Steer failed: late reject")
      pick_by(spy.picker, "id", "interrupt")
      spy.input.on_submit("stop")
      helpers.assert_contains(notices[2].msg, "Interrupt failed: not running")
    end)
  end
)

suite.test("open_more_menu compact and new_thread handlers handle errors and success", function()
  local th = { id = "t1", ws_id = "ws-1", title = "Work" }
  local spy, syncs, compact_ok, new_err = make_float_spy(), 0, false, "read_only"
  with_stubs({
    {
      ui,
      {
        resolve_active_thread = const(th),
        sync_composer = function()
          syncs = syncs + 1
        end,
        refresh_winbars = const(),
        open_thread = function()
          return nil, new_err
        end,
      },
    },
    { ui.floats, spy.stubs },
    {
      thread,
      {
        compact = function()
          if compact_ok then
            return true, nil
          end
          return nil, "busy"
        end,
      },
    },
  }, function(notices)
    menus.open_more_menu("t1")
    pick_by(spy.picker, "id", "compact")
    helpers.assert_contains(notices[1].msg, "Compact failed: busy")
    compact_ok = true
    pick_by(spy.picker, "id", "compact")
    helpers.assert_eq(syncs, 1)
    pick_by(spy.picker, "id", "new_thread")
    helpers.assert_contains(notices[2].msg, "Workspace is read-only")
    new_err = "boom"
    pick_by(spy.picker, "id", "new_thread")
    helpers.assert_contains(notices[3].msg, "New Thread failed: boom")
  end)
end)

local VIEW_MENU_IDS = {
  "fork",
  "merge",
  "thread_search",
  "thread_rename",
  "thread_delete",
  "thread_tree",
  "attach_image",
  "context_file",
  "context_buffer",
  "context_diagnostics",
  "context_git_diff",
  "context_manage",
  "plan",
  "tab_prev",
  "tab_next",
  "tab_first",
}

suite.test("open_more_menu dispatches thread, view, context, and tab handlers", function()
  local th = { id = "t2", ws_id = "ws-2", title = "Ship" }
  local spy, calls = make_float_spy(), {}
  local ui_stubs = {
    resolve_active_thread = const(th),
    fork_and_open = rec(calls, "fork"),
    open_thread_search = rec(calls, "search"),
    rename_thread = rec(calls, "rename"),
    delete_thread = rec(calls, "delete"),
    open_thread_tree = rec(calls, "tree"),
    open_image_picker = rec(calls, "img"),
    open_composer_context_file = rec(calls, "ctx_file"),
    open_composer_context_buffer = rec(calls, "ctx_buf"),
    open_composer_context_diagnostics = rec(calls, "ctx_diag"),
    open_composer_context_git_diff = rec(calls, "ctx_diff"),
    open_composer_context_manage = rec(calls, "ctx_mgr"),
    open_plan_view = rec(calls, "plan"),
    cycle_tab = function(d)
      table.insert(calls, { "cycle", d })
      return nil, "edge"
    end,
    activate_tab = function(i)
      table.insert(calls, { "tab", i })
      return nil, "missing"
    end,
  }
  local merge_stubs = { open_wizard = rec(calls, "merge") }
  with_stubs(
    { { ui, ui_stubs }, { ui.floats, spy.stubs }, { merge, merge_stubs } },
    function(notices)
      menus.open_more_menu("t2")
      for _, id in ipairs(VIEW_MENU_IDS) do
        pick_by(spy.picker, "id", id)
      end
      helpers.assert_eq(#calls, #VIEW_MENU_IDS)
      helpers.assert_eq(#notices, 3)
    end
  )
end)

suite.test("open_more_menu dispatches subagent, review, and pr handlers", function()
  local th = { id = "t2", ws_id = "ws-2", title = "Ship" }
  local spy, calls = make_float_spy(), {}
  local rev_stubs = {
    open_scope_picker = rec(calls, "rev_scope"),
    open_reviewer_launcher = rec(calls, "rev_run"),
    open_rework_picker = rec(calls, "rev_rework"),
    open_rereview_picker = rec(calls, "rev_rereview"),
  }
  local pr_stubs = {
    create = rec(calls, "pr_create"),
    open_status_panel = rec(calls, "pr_status"),
    import_review_comments = rec(calls, "pr_comments"),
    investigate_ci = rec(calls, "pr_ci"),
    sync_base = rec(calls, "pr_sync"),
    update = rec(calls, "pr_update"),
    merge = rec(calls, "pr_merge"),
  }
  with_stubs({
    { ui, { resolve_active_thread = const(th), open_subagent_create = rec(calls, "subagent") } },
    { ui.floats, spy.stubs },
    { review, rev_stubs },
    { pr, pr_stubs },
  }, function()
    menus.open_more_menu("t2")
    local ids = {
      "create_subagent",
      "split_skill",
      "review_scope",
      "review_run",
      "review_rework",
      "review_rereview",
      "create_pr",
      "pr_status",
      "pr_comments",
      "pr_investigate_ci",
      "pr_sync_base",
      "pr_update",
      "pr_merge",
    }
    for _, id in ipairs(ids) do
      pick_by(spy.picker, "id", id)
    end
    helpers.assert_eq(#calls, #ids)
    helpers.assert_eq(calls[2], { "subagent", { parent_thread_id = "t2", split_skill = true } })
    helpers.assert_eq(calls[4], { "rev_run", { thread_id = "t2", ws_id = "ws-2" } })
    helpers.assert_eq(calls[13], { "pr_merge", "ws-2" })
  end)
end)

suite.test(
  "workspace_attach and workspace_rename handle direct args, input floats, and errors",
  function()
    local spy, ws = make_float_spy(), { id = "ws-1", name = "OldName" }
    with_stubs({
      {
        workspace,
        {
          attach_external = function(p)
            return p ~= "/bad" and { id = "ws-e", name = "Ext", branch = "feat" } or nil,
              p == "/bad" and "not a repo" or nil
          end,
          resolve = const(ws, nil),
          rename = function(_, n)
            return n ~= "bad" and { id = "ws-1", name = n } or nil,
              n == "bad" and "duplicate name" or nil
          end,
        },
      },
      { ui.floats, spy.stubs },
    }, function(notices)
      assert(menus.workspace_attach("/good") ~= nil)
      helpers.assert_contains(notices[#notices].msg, "Attached external workspace: Ext")
      local _, attach_err = menus.workspace_attach("/bad")
      helpers.assert_eq(attach_err, "not a repo")
      assert(menus.workspace_attach("") ~= nil)
      spy.input.on_submit("/good")

      assert(menus.workspace_rename("NewName") ~= nil)
      helpers.assert_contains(notices[#notices].msg, "Renamed workspace to: NewName")
      local _, ren_err = menus.workspace_rename("bad")
      helpers.assert_eq(ren_err, "duplicate name")
      assert(menus.workspace_rename("") ~= nil)
      helpers.assert_eq(spy.input.initial, "OldName")
      spy.input.on_submit("ViaInput")
      helpers.assert_contains(notices[#notices].msg, "Renamed workspace to: ViaInput")
    end)
  end
)

suite.test("workspace_archive confirms active tasks and supports force archive", function()
  local ws, spy, calls = { id = "ws-1", name = "Feat" }, make_float_spy(), {}
  local preview = {
    ws = ws,
    has_active = true,
    threads = { { title = "T1", status = "running" } },
    subagents = { { run_id = "r1", role = "worker", status = "running" } },
    background = { { command = { "make", "test" }, status = "running" } },
  }
  with_stubs({
    {
      workspace,
      {
        resolve = const(ws, nil),
        preview_archive = const(preview, nil),
        format_active_tasks_summary = const("1 thread, 1 subagent, 1 bg"),
        archive = function(id, o)
          table.insert(calls, { id, o.force })
          return ws, nil
        end,
      },
    },
    { ui.floats, spy.stubs },
  }, function(notices)
    assert(menus.workspace_archive() ~= nil)
    helpers.assert_eq(#calls, 0)
    helpers.assert_contains(notices[1].msg, "has active tasks")
    pick_by(spy.picker, "action", "force")
    helpers.assert_eq(calls, { { "ws-1", true } })
    helpers.assert_contains(notices[#notices].msg, "Archived workspace: Feat")
  end)
end)

suite.test(
  "workspace_park, reactivate, and restore resolve targets, pickers, and misses",
  function()
    local spy = make_float_spy()
    local settled = { { id = "ws-s", name = "SettledOne", kind = "managed", branch = "b1" } }
    local archived = { { id = "ws-a", name = "ArchivedOne", kind = "managed", branch = "b2" } }
    local ws_stubs = {
      get = const(nil),
      list = const({ { id = "ws-live", name = "LiveOne" } }),
      park = function(id)
        return { id = id, name = "LiveOne" }, nil
      end,
      list_settled = const(settled),
      find_settled = function(q)
        return (q == "ws-s" or q == "SettledOne") and settled[1] or nil
      end,
      reactivate = function(id)
        return { id = id, name = "SettledOne" }, nil
      end,
      list_archived = const(archived),
      find_archived = function(q)
        return (q == "ws-a" or q == "ArchivedOne") and archived[1] or nil
      end,
      restore_archived = function(id)
        return { id = id, name = "ArchivedOne" }, nil
      end,
    }
    with_stubs({ { workspace, ws_stubs }, { ui.floats, spy.stubs } }, function()
      helpers.assert_eq(assert(menus.workspace_park("LiveOne")).id, "ws-live")
      local _, miss_park = menus.workspace_park("NoSuch")
      helpers.assert_contains(miss_park, "workspace not found")
      assert(menus.workspace_reactivate("") ~= nil)
      spy.picker.on_select(spy.picker.items[1])
      local _, miss_react = menus.workspace_reactivate("NoSuch")
      helpers.assert_contains(miss_react, "settled workspace not found")
      assert(menus.workspace_restore("") ~= nil)
      spy.picker.on_select(spy.picker.items[1])
      local _, miss_rest = menus.workspace_restore("NoSuch")
      helpers.assert_contains(miss_rest, "archived workspace not found")
    end)
  end
)

suite.test(
  "worktree_handoff validates source thread, slugifies branch, and watches pending start",
  function()
    local th, spy, watched = { id = "th-7", title = "Fix Auth Flow!" }, make_float_spy(), nil
    local function fake_handoff(opts)
      return {
        workspace = { name = opts.branch },
        worktree = { branch = opts.branch },
        thread = { id = "th-child", title = "Child" },
        start_pending = true,
        send_result = { delivery_id = "del-9", queued = false },
      },
        nil
    end
    with_stubs({
      { ui, { resolve_active_thread = const(th) } },
      { ui.floats, spy.stubs },
      {
        thread,
        {
          get = function(id)
            return id == "th-7" and th or nil
          end,
          watch_delivery = function(tid, did)
            watched = { tid = tid, did = did }
          end,
        },
      },
      { merge, { handoff_to_worktree = fake_handoff } },
    }, function(notices)
      local _, bad_err = menus.worktree_handoff("feat/x", { source_thread_id = "missing" })
      helpers.assert_contains(bad_err, "source thread not found")
      assert(menus.worktree_handoff("") ~= nil)
      helpers.assert_eq(spy.input.initial, "pide/fix-auth-flow")
      spy.input.on_submit("pide/fix-auth-flow")
      helpers.assert_eq(watched, { tid = "th-child", did = "del-9" })
      helpers.assert_contains(notices[#notices].msg, "awaiting prompt confirmation")
    end)
  end
)

suite.test(
  "open_thread_interactive handles active workspace load_failed and read_only errors",
  function()
    local ws = { id = "ws-1", name = "Main" }
    local status, read_only = { state = "load_failed", error = "bad json" }, false
    with_stubs({
      {
        workspace,
        {
          current = const(ws),
          is_read_only = function()
            return read_only
          end,
        },
      },
      {
        thread,
        {
          workspace_status = function()
            return status
          end,
          list = const({}),
        },
      },
      { ui, { open_thread = const(nil, "read_only") } },
    }, function(notices)
      local res1, err1 = menus.open_thread_interactive()
      helpers.assert_eq(res1, nil)
      helpers.assert_eq(err1, "bad json")
      helpers.assert_contains(notices[1].msg, "Thread history failed to load")
      status, read_only = { state = "loaded" }, true
      local res2, err2 = menus.open_thread_interactive()
      helpers.assert_eq(res2, nil)
      helpers.assert_eq(err2, "read_only")
      helpers.assert_contains(notices[2].msg, "is read-only and has no existing Threads")
    end)
  end
)

local MANAGED_INSPECT = {
  is_git = true,
  is_linked_worktree = true,
  meta_kind = "managed",
  head_sha = "abc123",
  root = "wt/demo",
  path = "wt/demo",
  branch = "feat/demo",
}

suite.test(
  "open_thread_interactive dispatches unbound managed and external onboarding actions",
  function()
    local spy, calls, fake_ws = make_float_spy(), {}, { id = "ws-bound", name = "Bound" }
    local function ws_rec(tag)
      return function(arg)
        table.insert(calls, { tag, type(arg) == "table" and arg.branch or arg })
        return fake_ws, nil
      end
    end
    local ws_stubs = {
      current = const(nil),
      inspect_path = const(MANAGED_INSPECT),
      open_managed = ws_rec("open_managed"),
      create_managed = ws_rec("create_managed"),
      switch = ws_rec("switch"),
      attach_external = ws_rec("attach_external"),
      is_read_only = const(false),
    }
    with_stubs({
      { workspace, ws_stubs },
      {
        thread,
        { workspace_status = const({ state = "loaded" }), list = const({ { id = "t1" } }) },
      },
      { ui, { open_thread = const({ id = "t1" }, nil) } },
      { ui.floats, spy.stubs },
    }, function()
      assert(menus.open_thread_interactive({ path = "wt/demo" }) ~= nil)
      pick_by(spy.picker, "action", "open_managed")
      pick_by(spy.picker, "action", "create_managed")
      spy.input.on_submit("pide/new-branch")
      pick_by(spy.picker, "action", "external_path")
      spy.input.on_submit("wt/other")
      helpers.assert_eq(calls, {
        { "open_managed", "wt/demo" },
        { "create_managed", "pide/new-branch" },
        { "switch", "ws-bound" },
        { "attach_external", "wt/other" },
      })
    end)
  end
)

suite.run()
