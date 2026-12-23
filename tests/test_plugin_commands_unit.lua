local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local menus = require("pide.menus")
local pr = require("pide.pr")
local review = require("pide.review")
local ui = require("pide.ui")

local suite = helpers.new_suite("plugin commands unit")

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
      label = "restore stubs",
      fn = function()
        for i = #saved, 1, -1 do
          local s = saved[i]
          s.tbl[s.key] = s.orig
        end
        vim.notify = orig_notify
      end,
    },
  })
end

suite.test("PideSend delegates args and bang and notifies on failure", function()
  local calls = {}
  with_stubs({
    {
      ui,
      {
        send_command = function(opts)
          table.insert(calls, opts)
          if opts.bang then
            return nil, "no active thread"
          end
          return true, nil
        end,
      },
    },
  }, function(notices)
    vim.cmd("PideSend --steer fix bug")
    vim.cmd("PideSend! retry now")
    helpers.assert_eq(calls, {
      { args = "--steer fix bug", bang = false },
      { args = "retry now", bang = true },
    })
    helpers.assert_eq(#notices, 1)
    helpers.assert_contains(notices[1].msg, "PideSend failed: no active thread")
    helpers.assert_eq(notices[1].level, vim.log.levels.WARN)
  end)
end)

suite.test("PideRespondUi parses optional target and notifies info on error", function()
  local calls = {}
  with_stubs({
    {
      ui,
      {
        open_pending_ui_request = function(opts)
          table.insert(calls, opts == nil and "__nil__" or opts)
          if opts and opts.target == "missing" then
            return nil, "unknown target"
          end
          return {}, nil
        end,
      },
    },
  }, function(notices)
    vim.cmd("PideRespondUi")
    vim.cmd("PideRespondUi run-42")
    vim.cmd("PideRespondUi missing")
    helpers.assert_eq(calls, { "__nil__", { target = "run-42" }, { target = "missing" } })
    helpers.assert_eq(#notices, 1)
    helpers.assert_contains(notices[1].msg, "PideRespondUi: unknown target")
    helpers.assert_eq(notices[1].level, vim.log.levels.INFO)
  end)
end)

suite.test("PideAttachImage opens picker when empty and handles attach ok or error", function()
  local picker_calls = 0
  local attach_calls = {}
  with_stubs({
    {
      ui,
      {
        open_image_picker = function()
          picker_calls = picker_calls + 1
        end,
        attach_image = function(path)
          table.insert(attach_calls, path)
          if path == "bad.txt" then
            return nil, "unsupported format"
          end
          return { name = "shot.png" }, nil
        end,
      },
    },
  }, function(notices)
    vim.cmd("PideAttachImage")
    vim.cmd("PideAttachImage assets/shot.png")
    vim.cmd("PideAttachImage bad.txt")
    helpers.assert_eq(picker_calls, 1)
    helpers.assert_eq(attach_calls, { "assets/shot.png", "bad.txt" })
    helpers.assert_contains(notices[1].msg, "Attached image: shot.png")
    helpers.assert_eq(notices[1].level, vim.log.levels.INFO)
    helpers.assert_contains(notices[2].msg, "PideAttachImage failed: unsupported format")
    helpers.assert_eq(notices[2].level, vim.log.levels.WARN)
  end)
end)

suite.test(
  "PideThread, PideThreadSearch, PideThreadRename, and PideThreadDelete delegate",
  function()
    local calls = {}
    with_stubs({
      {
        menus,
        {
          open_thread_interactive = function()
            table.insert(calls, { "thread" })
          end,
        },
      },
      {
        ui,
        {
          open_thread_search = function(args)
            table.insert(calls, { "search", args })
          end,
          rename_thread = function(opts)
            table.insert(calls, { "rename", opts })
          end,
          delete_thread = function()
            table.insert(calls, { "delete" })
          end,
        },
      },
    }, function()
      vim.cmd("PideThread")
      vim.cmd("PideThreadSearch running")
      vim.cmd("PideThreadRename NewTitle")
      vim.cmd("PideThreadDelete")
      helpers.assert_eq(calls, {
        { "thread" },
        { "search", "running" },
        { "rename", { title = "NewTitle" } },
        { "delete" },
      })
    end)
  end
)

suite.test("PideTabNext, PideTabPrev, and PideTab validate index and notify errors", function()
  local calls = {}
  with_stubs({
    {
      ui,
      {
        cycle_tab = function(delta)
          table.insert(calls, { "cycle", delta })
          return nil, delta > 0 and "no next tab" or "no prev tab"
        end,
        activate_tab = function(idx)
          table.insert(calls, { "activate", idx })
          if idx == 9 then
            return nil, "out of range"
          end
          return true, nil
        end,
      },
    },
  }, function(notices)
    vim.cmd("PideTabNext")
    vim.cmd("PideTabPrev")
    vim.cmd("PideTab abc")
    vim.cmd("PideTab 2")
    vim.cmd("PideTab 9")
    helpers.assert_eq(
      calls,
      { { "cycle", 1 }, { "cycle", -1 }, { "activate", 2 }, { "activate", 9 } }
    )
    helpers.assert_contains(notices[1].msg, "PideTabNext: no next tab")
    helpers.assert_contains(notices[2].msg, "PideTabPrev: no prev tab")
    helpers.assert_contains(notices[3].msg, "numeric tab index required")
    helpers.assert_contains(notices[4].msg, "PideTab: out of range")
  end)
end)

suite.test(
  "PideReview, PideReviewScope, PideReviewClose, and PideReviewToggleSide delegate",
  function()
    local calls = {}
    with_stubs({
      {
        review,
        {
          parse_review_args = function(raw)
            if raw == "bad" then
              return nil, "unknown scope"
            end
            return { scope = raw ~= "" and raw or "working" }, nil
          end,
          open = function(opts)
            table.insert(calls, { "open", opts })
          end,
          open_scope_picker = function()
            table.insert(calls, { "scope" })
          end,
          close = function()
            table.insert(calls, { "close" })
          end,
          toggle_side = function()
            table.insert(calls, { "toggle_side" })
          end,
        },
      },
    }, function(notices)
      vim.cmd("PideReview staged")
      vim.cmd("PideReview bad")
      vim.cmd("PideReviewScope")
      vim.cmd("PideReviewClose")
      vim.cmd("PideReviewToggleSide")
      helpers.assert_eq(calls, {
        { "open", { scope = "staged" } },
        { "scope" },
        { "close" },
        { "toggle_side" },
      })
      helpers.assert_eq(#notices, 1)
      helpers.assert_contains(notices[1].msg, "PideReview: unknown scope")
    end)
  end
)

suite.test("PideReviewRun handles empty, valid scope, and invalid scope args", function()
  local calls = {}
  with_stubs({
    {
      review,
      {
        parse_review_args = function(raw)
          if raw == "staged" then
            return { scope = "staged" }, nil
          end
          if raw == "file-only" then
            return { file = "app.lua" }, nil
          end
          return nil, "bad syntax"
        end,
        open_reviewer_launcher = function(opts)
          table.insert(calls, opts == nil and "__nil__" or opts)
        end,
      },
    },
  }, function(notices)
    vim.cmd("PideReviewRun")
    vim.cmd("PideReviewRun staged")
    vim.cmd("PideReviewRun file-only")
    vim.cmd("PideReviewRun broken")
    helpers.assert_eq(calls, { "__nil__", { scope = "staged" } })
    helpers.assert_eq(#notices, 2)
    helpers.assert_contains(notices[1].msg, "invalid scope: file-only")
    helpers.assert_contains(notices[2].msg, "PideReviewRun: bad syntax")
  end)
end)

suite.test("PideReviewRework and PideReviewRereview forward optional run_id", function()
  local rework_calls = {}
  local rereview_calls = {}
  with_stubs({
    {
      review,
      {
        open_rework_picker = function(opts)
          table.insert(rework_calls, opts == nil and "__nil__" or opts)
        end,
        open_rereview_picker = function(opts)
          table.insert(rereview_calls, opts == nil and "__nil__" or opts)
        end,
      },
    },
  }, function()
    vim.cmd("PideReviewRework")
    vim.cmd("PideReviewRework rev-12")
    vim.cmd("PideReviewRereview")
    vim.cmd("PideReviewRereview rev-34")
    helpers.assert_eq(rework_calls, { "__nil__", { review_run_id = "rev-12" } })
    helpers.assert_eq(rereview_calls, { "__nil__", { review_run_id = "rev-34" } })
  end)
end)

suite.test("PidePlan, PidePlanReview, PideSubagent, and PideBackground delegate", function()
  local calls = {}
  with_stubs({
    {
      ui,
      {
        open_plan_view = function()
          table.insert(calls, { "plan" })
        end,
        open_plan_review = function(opts)
          table.insert(calls, { "plan_review", opts == nil and "__nil__" or opts })
        end,
        open_subagent_create = function()
          table.insert(calls, { "subagent" })
        end,
        open_background_shelf = function()
          table.insert(calls, { "background" })
        end,
      },
    },
  }, function()
    vim.cmd("PidePlan")
    vim.cmd("PidePlanReview")
    vim.cmd("PidePlanReview th-9")
    vim.cmd("PideSubagent")
    vim.cmd("PideBackground")
    helpers.assert_eq(calls, {
      { "plan" },
      { "plan_review", "__nil__" },
      { "plan_review", { thread_id = "th-9" } },
      { "subagent" },
      { "background" },
    })
  end)
end)

suite.test("PideWorkspace* and PideWorktreeHandoff forward args and bang to menus", function()
  local calls = {}
  local function rec(name)
    return function(arg)
      table.insert(calls, { name, arg })
    end
  end
  with_stubs({
    {
      menus,
      {
        workspace_attach = rec("attach"),
        workspace_rename = rec("rename"),
        workspace_park = rec("park"),
        workspace_reactivate = rec("reactivate"),
        workspace_archive = rec("archive"),
        workspace_restore = rec("restore"),
        worktree_handoff = rec("handoff"),
      },
    },
  }, function()
    vim.cmd("PideWorkspaceAttach wt/demo")
    vim.cmd("PideWorkspaceRename MyWs")
    vim.cmd("PideWorkspacePark ws-1")
    vim.cmd("PideWorkspaceReactivate")
    vim.cmd("PideWorkspaceReactivate ws-2")
    vim.cmd("PideWorkspaceArchive")
    vim.cmd("PideWorkspaceArchive!")
    vim.cmd("PideWorkspaceRestore old-ws")
    vim.cmd("PideWorktreeHandoff")
    vim.cmd("PideWorktreeHandoff feat/handoff")
    helpers.assert_eq(calls, {
      { "attach", "wt/demo" },
      { "rename", "MyWs" },
      { "park", "ws-1" },
      { "reactivate", "" },
      { "reactivate", "ws-2" },
      { "archive", { force = false } },
      { "archive", { force = true } },
      { "restore", "old-ws" },
      { "handoff", "" },
      { "handoff", "feat/handoff" },
    })
  end)
end)

suite.test("PidePrCreate, PidePrStatus, and PidePrComments delegate to pide.pr", function()
  local calls = {}
  with_stubs({
    {
      pr,
      {
        create = function(opts)
          table.insert(calls, { "create", opts == nil and "__nil__" or opts })
        end,
        open_status_panel = function()
          table.insert(calls, { "status" })
        end,
        import_review_comments = function()
          table.insert(calls, { "comments" })
        end,
      },
    },
  }, function()
    vim.cmd("PidePrCreate")
    vim.cmd("PidePrCreate origin/main")
    vim.cmd("PidePrStatus")
    vim.cmd("PidePrComments")
    helpers.assert_eq(calls, {
      { "create", "__nil__" },
      { "create", { base_ref = "origin/main" } },
      { "status" },
      { "comments" },
    })
  end)
end)

suite.test("PidePrSyncBase parses empty, mode-only, mode+base, and bare base_ref", function()
  local calls = {}
  with_stubs({
    {
      pr,
      {
        sync_base = function(opts)
          table.insert(calls, opts)
        end,
      },
    },
  }, function()
    vim.cmd("PidePrSyncBase")
    vim.cmd("PidePrSyncBase merge")
    vim.cmd("PidePrSyncBase rebase")
    vim.cmd("PidePrSyncBase rebase origin/release")
    vim.cmd("PidePrSyncBase origin/main")
    helpers.assert_eq(calls, {
      {},
      { mode = "merge" },
      { mode = "rebase" },
      { mode = "rebase", base_ref = "origin/release" },
      { base_ref = "origin/main" },
    })
  end)
end)

suite.test("PidePrUpdate parses empty, numeric PR number, and string PR ref", function()
  local calls = {}
  with_stubs({
    {
      pr,
      {
        update = function(opts)
          table.insert(calls, opts == nil and "__nil__" or opts)
        end,
      },
    },
  }, function()
    vim.cmd("PidePrUpdate")
    vim.cmd("PidePrUpdate 123")
    vim.cmd("PidePrUpdate https://github.com/org/repo/pull/123")
    helpers.assert_eq(calls, {
      "__nil__",
      { pr_number = 123 },
      { pr_ref = "https://github.com/org/repo/pull/123" },
    })
  end)
end)

suite.test("PidePrMerge parses method, PR number, and PR ref combinations", function()
  local calls = {}
  with_stubs({
    {
      pr,
      {
        merge = function(opts)
          table.insert(calls, opts)
        end,
      },
    },
  }, function()
    vim.cmd("PidePrMerge")
    vim.cmd("PidePrMerge squash")
    vim.cmd("PidePrMerge merge 77")
    vim.cmd("PidePrMerge rebase feat/pr-branch")
    vim.cmd("PidePrMerge 88")
    vim.cmd("PidePrMerge https://github.com/org/repo/pull/99")
    helpers.assert_eq(calls, {
      {},
      { method = "squash" },
      { method = "merge", pr_number = 77 },
      { method = "rebase", pr_ref = "feat/pr-branch" },
      { pr_number = 88 },
      { pr_ref = "https://github.com/org/repo/pull/99" },
    })
  end)
end)

suite.test("PidePrWatch and PidePrWatchStop delegate and notify outcomes", function()
  local watch_ok = true
  local stop_res = true
  with_stubs({
    {
      pr,
      {
        start_watch = function()
          if watch_ok then
            return true, nil
          end
          return false, "no open PR"
        end,
        stop_watch = function()
          return stop_res
        end,
      },
    },
  }, function(notices)
    vim.cmd("PidePrWatch")
    watch_ok = false
    vim.cmd("PidePrWatch")
    vim.cmd("PidePrWatchStop")
    stop_res = false
    vim.cmd("PidePrWatchStop")
    helpers.assert_contains(notices[1].msg, "PR Watch started")
    helpers.assert_eq(notices[1].level, vim.log.levels.INFO)
    helpers.assert_contains(notices[2].msg, "PidePrWatch failed: no open PR")
    helpers.assert_eq(notices[2].level, vim.log.levels.WARN)
    helpers.assert_contains(notices[3].msg, "PR Watch stopped")
    helpers.assert_contains(notices[4].msg, "No active PR Watch")
  end)
end)

suite.run()
