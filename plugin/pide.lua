if vim.g.loaded_pide == 1 then
  return
end
vim.g.loaded_pide = 1

require("pide.workspace").track_new_files()

vim.api.nvim_create_user_command("PideSend", function(command)
  local res, err = require("pide.ui").send_command({
    args = command.args,
    bang = command.bang,
  })
  if not res and err then
    require("pide.util").notify("PideSend failed: " .. tostring(err), vim.log.levels.WARN)
  end
end, {
  nargs = "*",
  bang = true,
  desc = "Send prompt to active Pide thread or submit active editor float",
})

vim.api.nvim_create_user_command("PideRespondUi", function(command)
  local arg = vim.trim(command.args or "")
  local opts = arg ~= "" and { target = arg } or nil
  local res, err = require("pide.ui").open_pending_ui_request(opts)
  if not res and err then
    require("pide.util").notify("PideRespondUi: " .. tostring(err), vim.log.levels.INFO)
  end
end, {
  nargs = "?",
  desc = "Open the earliest pending Extension UI request for the active Thread or subagent",
})

vim.api.nvim_create_user_command("PideAttachImage", function(command)
  local path = vim.trim(command.args or "")
  if path == "" then
    require("pide.ui").open_image_picker()
    return
  end
  local att, err = require("pide.ui").attach_image(path)
  if not att then
    require("pide.util").notify("PideAttachImage failed: " .. tostring(err), vim.log.levels.WARN)
    return
  end
  require("pide.util").notify("Attached image: " .. att.name, vim.log.levels.INFO)
end, {
  nargs = "?",
  complete = "file",
  desc = "Attach an image file or open the image picker for the active Pide Thread",
})

vim.api.nvim_create_user_command("PideThread", function()
  require("pide.menus").open_thread_interactive()
end, { desc = "Open or switch to active Pide Thread (guides Workspace binding if unbound)" })

vim.api.nvim_create_user_command("PideThreadSearch", function(command)
  require("pide.ui").open_thread_search(command.args)
end, {
  nargs = "?",
  desc = "Search and filter Threads in left Thread Nav",
})

vim.api.nvim_create_user_command("PideThreadRename", function(command)
  require("pide.ui").rename_thread({ title = command.args })
end, {
  nargs = "?",
  desc = "Rename the active or selected Pide Thread title",
})

vim.api.nvim_create_user_command("PideThreadDelete", function()
  require("pide.ui").delete_thread()
end, {
  desc = "Remove the active or selected idle Pide Thread from the Thread list",
})

vim.api.nvim_create_user_command("PideTabNext", function()
  local _, err = require("pide.ui").cycle_tab(1)
  if err then
    require("pide.util").notify("PideTabNext: " .. tostring(err), vim.log.levels.WARN)
  end
end, { desc = "Switch to next Pide workspace tab" })

vim.api.nvim_create_user_command("PideTabPrev", function()
  local _, err = require("pide.ui").cycle_tab(-1)
  if err then
    require("pide.util").notify("PideTabPrev: " .. tostring(err), vim.log.levels.WARN)
  end
end, { desc = "Switch to previous Pide workspace tab" })

vim.api.nvim_create_user_command("PideTab", function(command)
  local idx = tonumber(vim.trim(command.args))
  if not idx then
    require("pide.util").notify("PideTab: numeric tab index required", vim.log.levels.WARN)
    return
  end
  local _, err = require("pide.ui").activate_tab(idx)
  if err then
    require("pide.util").notify("PideTab: " .. tostring(err), vim.log.levels.WARN)
  end
end, { nargs = 1, desc = "Switch to Pide workspace tab by index" })

vim.api.nvim_create_user_command("PideReview", function(command)
  local review = require("pide.review")
  local opts, err = review.parse_review_args(command.args)
  if not opts then
    require("pide.util").notify("PideReview: " .. tostring(err), vim.log.levels.WARN)
    return
  end
  review.open(opts)
end, { nargs = "*", desc = "Open Git diff review for active workspace (optional scope or file)" })

vim.api.nvim_create_user_command("PideReviewScope", function()
  require("pide.review").open_scope_picker()
end, { desc = "Open review scope picker for active workspace" })

vim.api.nvim_create_user_command("PideReviewRun", function(command)
  local review = require("pide.review")
  local raw = vim.trim(command.args or "")
  if raw == "" then
    review.open_reviewer_launcher()
    return
  end
  local parsed, err = review.parse_review_args(raw)
  if not parsed or not parsed.scope then
    require("pide.util").notify(
      "PideReviewRun: " .. tostring(err or ("invalid scope: " .. raw)),
      vim.log.levels.WARN
    )
    return
  end
  review.open_reviewer_launcher({ scope = parsed.scope })
end, { nargs = "*", desc = "Open Reviewer launcher confirmation UI (optional scope)" })

vim.api.nvim_create_user_command("PideReviewRework", function(command)
  local run_id = vim.trim(command.args or "")
  require("pide.review").open_rework_picker(run_id ~= "" and { review_run_id = run_id } or nil)
end, { nargs = "?", desc = "Pick historical ReviewRun and route open findings for rework" })

vim.api.nvim_create_user_command("PideReviewRereview", function(command)
  local run_id = vim.trim(command.args or "")
  require("pide.review").open_rereview_picker(run_id ~= "" and { review_run_id = run_id } or nil)
end, { nargs = "?", desc = "Pick historical ReviewRun and launch incremental re-review" })

vim.api.nvim_create_user_command("PideReviewClose", function()
  require("pide.review").close()
end, { desc = "Close active PideReview diff view" })

vim.api.nvim_create_user_command("PideReviewToggleSide", function()
  require("pide.review").toggle_side()
end, { desc = "Toggle Base/Modified side in PideReview" })

vim.api.nvim_create_user_command("PidePlan", function()
  require("pide.ui").open_plan_view()
end, { desc = "Open editable Plan view for active Pide Thread" })

vim.api.nvim_create_user_command("PidePlanReview", function(command)
  local thread_id = vim.trim(command.args or "")
  require("pide.ui").open_plan_review(thread_id ~= "" and { thread_id = thread_id } or nil)
end, { nargs = "?", desc = "Load Plan doc into main workspace for review" })

vim.api.nvim_create_user_command("PideSubagent", function()
  require("pide.ui").open_subagent_create()
end, { desc = "Open unified subagent task creation float" })

vim.api.nvim_create_user_command("PideWorkspaceAttach", function(command)
  require("pide.menus").workspace_attach(command.args)
end, {
  nargs = "?",
  complete = "dir",
  desc = "Attach an existing git worktree or repo as an External workspace",
})

vim.api.nvim_create_user_command("PideWorkspaceRename", function(command)
  require("pide.menus").workspace_rename(command.args)
end, {
  nargs = "?",
  desc = "Rename the active Pide workspace display name",
})

vim.api.nvim_create_user_command("PideWorkspacePark", function(command)
  require("pide.menus").workspace_park(command.args)
end, {
  nargs = "?",
  desc = "Park (settle) the active or specified Managed Pide workspace without archiving",
})

vim.api.nvim_create_user_command("PideWorkspaceReactivate", function(command)
  require("pide.menus").workspace_reactivate(command.args)
end, {
  nargs = "?",
  desc = "Reactivate a settled Pide workspace by id, name, or picker",
})

vim.api.nvim_create_user_command("PideWorkspaceArchive", function(command)
  require("pide.menus").workspace_archive({ force = command.bang })
end, {
  bang = true,
  desc = "Archive the active Pide workspace (with ! to force when tasks are active)",
})

vim.api.nvim_create_user_command("PideWorkspaceRestore", function(command)
  require("pide.menus").workspace_restore(command.args)
end, {
  nargs = "?",
  desc = "Restore an archived Pide workspace by id, name, or picker",
})

vim.api.nvim_create_user_command("PideWorktreeHandoff", function(command)
  require("pide.menus").worktree_handoff(command.args)
end, {
  nargs = "?",
  desc = "Create a Managed worktree with context handoff from the active Pide Thread",
})

vim.api.nvim_create_user_command("PidePrCreate", function(command)
  local base_ref = vim.trim(command.args or "")
  require("pide.pr").create(base_ref ~= "" and { base_ref = base_ref } or nil)
end, {
  nargs = "?",
  desc = "Preview, authorize, push, and create a PR for active Pide Workspace",
})

vim.api.nvim_create_user_command("PidePrStatus", function()
  require("pide.pr").open_status_panel()
end, {
  desc = "Open PR status and checks panel for active Pide Workspace",
})

vim.api.nvim_create_user_command("PidePrComments", function()
  require("pide.pr").import_review_comments()
end, {
  desc = "Preview and locally import GitHub PR review comments for active Pide Workspace",
})

vim.api.nvim_create_user_command("PidePrSyncBase", function(command)
  local arg = vim.trim(command.args or "")
  local opts = {}
  if arg == "merge" or arg == "rebase" then
    opts.mode = arg
  elseif arg ~= "" then
    local mode, base_ref = arg:match("^(%S+)%s+(.+)$")
    if (mode == "merge" or mode == "rebase") and base_ref then
      opts.mode = mode
      opts.base_ref = vim.trim(base_ref)
    else
      opts.base_ref = arg
    end
  end
  require("pide.pr").sync_base(opts)
end, {
  nargs = "*",
  desc = "Confirm and sync active Pide Workspace branch with latest base (merge or rebase)",
})

vim.api.nvim_create_user_command("PidePrUpdate", function(command)
  local arg = vim.trim(command.args or "")
  local opts = nil
  if arg ~= "" then
    local num = tonumber(arg)
    opts = num and { pr_number = num } or { pr_ref = arg }
  end
  require("pide.pr").update(opts)
end, {
  nargs = "?",
  desc = "Load, preview, confirm, and update an existing PR title and body",
})

vim.api.nvim_create_user_command("PidePrMerge", function(command)
  local arg = vim.trim(command.args or "")
  local opts = {}
  if arg == "squash" or arg == "merge" or arg == "rebase" then
    opts.method = arg
  elseif arg ~= "" then
    local method, rest = arg:match("^(%S+)%s+(.+)$")
    if (method == "squash" or method == "merge" or method == "rebase") and rest then
      opts.method = method
      local num = tonumber(vim.trim(rest))
      if num then
        opts.pr_number = num
      else
        opts.pr_ref = vim.trim(rest)
      end
    else
      local num = tonumber(arg)
      if num then
        opts.pr_number = num
      else
        opts.pr_ref = arg
      end
    end
  end
  require("pide.pr").merge(opts)
end, {
  nargs = "*",
  desc = "Inspect fresh PR merge checklist, confirm method, and merge PR",
})

vim.api.nvim_create_user_command("PidePrWatch", function()
  local ok, err = require("pide.pr").start_watch()
  if not ok then
    require("pide.util").notify("PidePrWatch failed: " .. tostring(err), vim.log.levels.WARN)
    return
  end
  require("pide.util").notify("PR Watch started for active workspace", vim.log.levels.INFO)
end, {
  desc = "Start explicit PR and CI status Watch for active Pide Workspace",
})

vim.api.nvim_create_user_command("PidePrWatchStop", function()
  local stopped = require("pide.pr").stop_watch()
  if stopped then
    require("pide.util").notify("PR Watch stopped for active workspace", vim.log.levels.INFO)
  else
    require("pide.util").notify("No active PR Watch for current workspace", vim.log.levels.INFO)
  end
end, {
  desc = "Stop active PR and CI status Watch for active Pide Workspace",
})

vim.api.nvim_create_user_command("PideBackground", function()
  require("pide.ui").open_background_shelf()
end, {
  desc = "Open the bottom Shelf on the Background tasks page",
})
