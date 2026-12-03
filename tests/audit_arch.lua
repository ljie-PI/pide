--- Standalone CLI entrypoint printing the full repository architecture audit baseline.
local source = debug.getinfo(1, "S").source:gsub("^@", "")
local repo_root = vim.fn.fnamemodify(source, ":p:h:h")
local arch_guard = dofile(repo_root .. "/tests/arch_guard.lua")

arch_guard.run_self_tests()
arch_guard.print_audit(repo_root)
vim.cmd("qall!")
