if vim.g.loaded_pide == 1 then
  return
end
vim.g.loaded_pide = 1

require("pide.buffer_guard").track_new_files()

vim.api.nvim_create_user_command("PideSend", function(command)
  require("pide.views").send_command(command.args, command.bang)
end, { nargs = "*", bang = true, desc = "Send prompt to active Pide thread" })
