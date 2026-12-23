local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local suite = helpers.new_suite("onboarding")

local function pick_line_matching(picker, needle)
  local lines = vim.api.nvim_buf_get_lines(picker.buf, 0, -1, false)
  for i, line in ipairs(lines) do
    if line:find(needle, 1, true) then
      vim.api.nvim_win_set_cursor(picker.win, { i, 0 })
      picker.confirm()
      return
    end
  end
  error("picker line not found: " .. needle)
end

local function write_live_lock(ctx, repo, nonce)
  local process = require("pide.process")
  assert(vim.fn.mkdir(repo .. "/.pide", "p") == 1)
  local holder = vim.system({ helpers.PYTHON, "-c", "import time; time.sleep(30)" })
  ctx.on_cleanup("stop ro lock holder", function()
    pcall(holder.kill, holder, "sigkill")
    pcall(holder.wait, holder, 1000)
  end)
  assert(vim.fn.writefile({
    vim.json.encode({
      pid = holder.pid,
      host = process.hostname(),
      nonce = nonce,
    }),
  }, repo .. "/.pide/lock") == 0)
end

suite.test("direct ui.open_thread without active workspace returns error with no picker", function()
  helpers.with_workspace({
    prefix = "knf-open-thread-api",
    open_default = false,
  }, function(ctx)
    local ui = require("pide.ui")

    vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
    local code_win = vim.api.nvim_get_current_win()
    local code_buf = vim.api.nvim_get_current_buf()

    local th, err = ui.open_thread()
    helpers.assert_eq(th, nil)
    helpers.assert_eq(err, "no active workspace")
    helpers.assert_eq(#ui.floats.active_floats(), 0)
    helpers.assert_eq(vim.api.nvim_get_current_win(), code_win)
    helpers.assert_eq(vim.api.nvim_get_current_buf(), code_buf)
    helpers.assert_eq(vim.fn.isdirectory(ctx.repo .. "/.pide"), 0)
  end)
end)

suite.test(
  "first-time <leader>aa in main Git repo offers all choices and Cancel keeps state untouched",
  function()
    helpers.with_workspace({
      prefix = "knf-onboard-cancel",
      open_default = false,
    }, function(ctx)
      local keys = require("pide.keys")
      local ui = require("pide.ui")
      local workspace = require("pide.workspace")

      vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
      local code_win = vim.api.nvim_get_current_win()
      local code_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(code_buf, 0, 1, false, { "local a = 42" })
      vim.api.nvim_win_set_cursor(code_win, { 2, 0 })

      keys.arm_leader_seq()
      vim.api.nvim_feedkeys("a", "x", false)
      local picker = assert(ui.floats.active_floats()[1], "<leader>aa must open onboarding picker")
      local text = helpers.buf_text(picker.buf)
      helpers.assert_contains(text, "Default")
      helpers.assert_contains(text, "Managed")
      helpers.assert_contains(text, "External")
      helpers.assert_contains(text, "Cancel")

      picker.confirm()
      helpers.assert_eq(#ui.floats.active_floats(), 0)
      helpers.assert_eq(workspace.current(), nil)
      helpers.assert_eq(vim.api.nvim_get_current_win(), code_win)
      helpers.assert_eq(vim.api.nvim_get_current_buf(), code_buf)
      helpers.assert_eq(vim.bo[code_buf].modified, true)
      helpers.assert_eq(vim.api.nvim_win_get_cursor(code_win)[1], 2)
      helpers.assert_eq(vim.fn.isdirectory(ctx.repo .. "/.pide"), 0)
    end)
  end
)

suite.test(
  "onboarding in a linked Git worktree omits Default and offers External and Managed",
  function()
    helpers.with_workspace({
      prefix = "knf-onboard-linked-wt",
      open_default = false,
    }, function(ctx)
      local ui = require("pide.ui")

      local wt_dir = helpers.make_linked_worktree(ctx.repo, ctx.run_dir .. "/wt-ext", "feat/ext")
      vim.cmd("edit " .. vim.fn.fnameescape(wt_dir .. "/app.lua"))
      vim.cmd("PideThread")
      local wt_picker = assert(ui.floats.active_floats()[1])
      local wt_text = helpers.buf_text(wt_picker.buf)
      assert(not wt_text:find("Default —", 1, true), "linked worktree must not offer Default")
      helpers.assert_contains(wt_text, "External — attach this Git worktree")
      helpers.assert_contains(wt_text, "Managed — create an isolated new Git worktree")
      wt_picker.close({ restore_focus = true })
      helpers.assert_eq(vim.fn.isdirectory(wt_dir .. "/.pide"), 0)
    end)
  end
)

suite.test(
  "onboarding in a non-Git directory notifies guidance and omits Default and Managed",
  function()
    helpers.with_workspace({
      prefix = "knf-onboard-nongit",
      create_repo = false,
      open_default = false,
    }, function(ctx)
      local keys = require("pide.keys")
      local ui = require("pide.ui")

      local notices = {}
      vim.notify = function(msg, level)
        table.insert(notices, { msg = tostring(msg), level = level })
      end

      local non_git = helpers.make_external_temp_dir("knf-nongit")
      ctx.on_cleanup("remove non-git dir", function()
        helpers.rm_rf(non_git)
      end)
      vim.fn.writefile({ "notes" }, non_git .. "/notes.txt")
      vim.cmd("edit " .. vim.fn.fnameescape(non_git .. "/notes.txt"))

      keys.dispatch_key("a")
      local ng_picker = assert(ui.floats.active_floats()[1])
      local ng_text = helpers.buf_text(ng_picker.buf)
      assert(not ng_text:find("Default —", 1, true))
      assert(not ng_text:find("Managed —", 1, true))
      helpers.assert_contains(ng_text, "External —")
      helpers.assert_contains(ng_text, "Cancel")
      assert(#notices > 0)
      helpers.assert_contains(notices[#notices].msg, "not a Git repository")
      ng_picker.close({ restore_focus = true })
      helpers.assert_eq(vim.fn.isdirectory(non_git .. "/.pide"), 0)
    end)
  end
)

suite.test(
  "onboarding Default restores existing persisted Thread without creating a duplicate",
  function()
    helpers.with_workspace({
      prefix = "knf-onboard-default",
      open_default = false,
    }, function(ctx)
      local keys = require("pide.keys")
      local pide = require("pide")
      local thread = require("pide.thread")
      local ui = require("pide.ui")
      local workspace = require("pide.workspace")

      local seed_ws =
        assert(workspace.open_default(ctx.repo, { silent = true, skip_git_cache_refresh = true }))
      local saved = assert(thread.create({ ws_id = seed_ws.id, title = "PersistedThread" }))
      local saved_id = saved.id

      pide.reset_all()
      pide.setup({ agent = { command = { helpers.PYTHON, helpers.MOCK_PI } } })

      vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
      keys.dispatch_key("a")
      pick_line_matching(assert(ui.floats.active_floats()[1]), "Default —")
      local bound_def = assert(workspace.current())
      helpers.assert_eq(bound_def.kind, "default")
      helpers.assert_eq(ui.active_thread_id(), saved_id)
      helpers.assert_eq(#thread.list(bound_def.id), 1)
    end)
  end
)

suite.test("onboarding Managed creates a new worktree and initial Thread", function()
  helpers.with_workspace({
    prefix = "knf-onboard-managed",
    open_default = false,
  }, function(ctx)
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
    keys.dispatch_key("a")
    pick_line_matching(assert(ui.floats.active_floats()[1]), "Managed — create")
    local branch_input = assert(ui.floats.active_floats()[1])
    vim.api.nvim_buf_set_lines(branch_input.buf, 0, -1, false, { "feat/onboard-managed" })
    branch_input.submit()

    local bound_mgd = assert(workspace.current())
    helpers.assert_eq(bound_mgd.kind, "managed")
    helpers.assert_eq(bound_mgd.branch, "feat/onboard-managed")
    assert(ui.active_thread_id() ~= nil)
    helpers.assert_eq(#thread.list(bound_mgd.id), 1)
  end)
end)

suite.test(
  "onboarding External attaches a linked worktree and creates an initial Thread",
  function()
    helpers.with_workspace({
      prefix = "knf-onboard-external",
      open_default = false,
    }, function(ctx)
      local keys = require("pide.keys")
      local thread = require("pide.thread")
      local ui = require("pide.ui")
      local workspace = require("pide.workspace")

      local wt_dir = helpers.make_linked_worktree(ctx.repo, ctx.run_dir .. "/wt-attach", "feat/wt")
      vim.cmd("edit " .. vim.fn.fnameescape(wt_dir .. "/app.lua"))
      keys.dispatch_key("a")
      pick_line_matching(
        assert(ui.floats.active_floats()[1]),
        "External — attach this Git worktree"
      )

      local bound_ext = assert(workspace.current())
      helpers.assert_eq(bound_ext.kind, "external")
      assert(ui.active_thread_id() ~= nil)
      helpers.assert_eq(#thread.list(bound_ext.id), 1)
    end)
  end
)

suite.test("onboarding empty read-only workspace warns without creating a Thread", function()
  helpers.with_workspace({
    prefix = "knf-onboard-ro-empty",
    open_default = false,
  }, function(ctx)
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    write_live_lock(ctx, ctx.repo, "onboard-ro-holder")
    local notices = {}
    vim.notify = function(msg, level)
      table.insert(notices, { msg = tostring(msg), level = level })
    end

    vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
    keys.dispatch_key("a")
    pick_line_matching(assert(ui.floats.active_floats()[1]), "Default —")
    local ro_ws = assert(workspace.current())
    helpers.assert_eq(workspace.is_read_only(ro_ws), true)
    helpers.assert_eq(#thread.list(ro_ws.id), 0)
    helpers.assert_eq(ui.active_thread_id(), nil)
    local saw_ro_msg = false
    for _, n in ipairs(notices) do
      if n.level == vim.log.levels.WARN and n.msg:find("read-only", 1, true) then
        saw_ro_msg = true
      end
    end
    helpers.assert_eq(saw_ro_msg, true, "read-only empty workspace must show actionable warning")
  end)
end)

suite.test("onboarding read-only workspace with persisted Thread opens that Thread", function()
  helpers.with_workspace({
    prefix = "knf-onboard-ro-seeded",
    open_default = false,
  }, function(ctx)
    local keys = require("pide.keys")
    local pide = require("pide")
    local thread = require("pide.thread")
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    local seed_ws =
      assert(workspace.open_default(ctx.repo, { silent = true, skip_git_cache_refresh = true }))
    local seed_th = assert(thread.create({ ws_id = seed_ws.id, title = "ReadOnlySaved" }))
    local seed_th_id = seed_th.id

    pide.reset_all()
    write_live_lock(ctx, ctx.repo, "onboard-ro-seeded")
    pide.setup({ agent = { command = { helpers.PYTHON, helpers.MOCK_PI } } })

    vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
    keys.dispatch_key("a")
    pick_line_matching(assert(ui.floats.active_floats()[1]), "Default —")
    local ro_ws = assert(workspace.current())
    helpers.assert_eq(workspace.is_read_only(ro_ws), true)
    helpers.assert_eq(ui.active_thread_id(), seed_th_id)
    helpers.assert_eq(#thread.list(ro_ws.id), 1)
  end)
end)

suite.test("onboarding with corrupt threads.json warns without overwriting disk file", function()
  helpers.with_workspace({
    prefix = "knf-onboard-corrupt",
    open_default = false,
  }, function(ctx)
    local keys = require("pide.keys")
    local thread = require("pide.thread")
    local ui = require("pide.ui")
    local workspace = require("pide.workspace")

    assert(vim.fn.mkdir(ctx.repo .. "/.pide", "p") == 1)
    local bad_json = "{corrupt-json"
    assert(vim.fn.writefile({ bad_json }, ctx.repo .. "/.pide/threads.json") == 0)

    local notices = {}
    vim.notify = function(msg, level)
      table.insert(notices, { msg = tostring(msg), level = level })
    end

    vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/app.lua"))
    keys.dispatch_key("a")
    pick_line_matching(assert(ui.floats.active_floats()[1]), "Default —")
    local bad_ws = assert(workspace.current())
    helpers.assert_eq(#thread.list(bad_ws.id), 0)
    helpers.assert_eq(ui.active_thread_id(), nil)
    local saw_corrupt_msg = false
    for _, n in ipairs(notices) do
      if n.level == vim.log.levels.WARN and n.msg:find("threads.json", 1, true) then
        saw_corrupt_msg = true
      end
    end
    helpers.assert_eq(saw_corrupt_msg, true, "corrupt threads.json must show actionable warning")
    helpers.assert_eq(
      table.concat(vim.fn.readfile(ctx.repo .. "/.pide/threads.json"), "\n"),
      bad_json
    )
  end)
end)

suite.run()
