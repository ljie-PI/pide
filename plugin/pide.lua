if vim.g.loaded_pide == 1 then
  return
end
vim.g.loaded_pide = 1

require("pide.buffer_guard").track_new_files()
require("pide.tabline").enable()

vim.api.nvim_create_user_command("PideThread", function(command)
  local arg = vim.trim(command.args or "")
  local th, err = require("pide.tabline").open_thread(arg ~= "" and arg or nil, {
    create_new = command.bang == true,
  })
  if not th and err then
    require("pide.util").notify("PideThread failed: " .. tostring(err), vim.log.levels.WARN)
  end
end, { nargs = "?", bang = true, desc = "Open or create active Pide thread tab" })

vim.api.nvim_create_user_command("PideSend", function(command)
  local res, err = require("pide.thread_actions").send_command({
    args = command.args,
    bang = command.bang,
  })
  if not res and err then
    require("pide.util").notify("PideSend failed: " .. tostring(err), vim.log.levels.WARN)
  end
end, { nargs = "*", bang = true, desc = "Send prompt to active Pide thread" })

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
