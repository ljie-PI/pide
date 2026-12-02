if vim.g.loaded_pide == 1 then
  return
end
vim.g.loaded_pide = 1

require("pide.buffer_guard").track_new_files()
