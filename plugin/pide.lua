if vim.g.loaded_pide == 1 then
  return
end
vim.g.loaded_pide = 1

require("pide.buffer_guard").track_new_files()

vim.api.nvim_create_user_command("PideSend", function(command)
  if require("pide.comment_float").save_active() then
    return
  end
  if require("pide.merge_wizard").save_active_editor() then
    return
  end
  local res, err = require("pide.thread_actions").send_command({
    args = command.args,
    bang = command.bang,
  })
  if not res and err then
    require("pide.util").notify("PideSend failed: " .. tostring(err), vim.log.levels.WARN)
  end
end, {
  nargs = "*",
  bang = true,
  desc = "Send prompt to active Pide thread or save active comment/merge editor",
})

vim.api.nvim_create_user_command("PideTabNext", function()
  require("pide.tabline").cycle_tab(1)
end, { desc = "Switch to next Pide workspace tab" })

vim.api.nvim_create_user_command("PideTabPrev", function()
  require("pide.tabline").cycle_tab(-1)
end, { desc = "Switch to previous Pide workspace tab" })

vim.api.nvim_create_user_command("PideTab", function(command)
  local idx = tonumber(vim.trim(command.args))
  if idx then
    require("pide.tabline").activate_tab(idx)
  end
end, { nargs = 1, desc = "Switch to Pide workspace tab by index" })

vim.api.nvim_create_user_command("PideReview", function(command)
  local file = vim.trim(command.args or "")
  require("pide.review").open(file ~= "" and { file = file } or nil)
end, { nargs = "?", desc = "Open uncommitted Diff review for active workspace" })

vim.api.nvim_create_user_command("PideReviewClose", function()
  require("pide.review").close()
end, { desc = "Close active PideReview diff view" })

vim.api.nvim_create_user_command("PideReviewToggleSide", function()
  require("pide.review").toggle_side()
end, { desc = "Toggle Base/Modified side in PideReview" })
