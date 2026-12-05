local source = debug.getinfo(1, "S").source:gsub("^@", "")
local repo_root = vim.fn.fnamemodify(source, ":p:h:h")

local function collect_files()
  local files = { "tests/smoke.lua" }
  local found = vim.fn.glob(repo_root .. "/tests/test_*.lua", true, true)
  table.sort(found)
  for _, abs in ipairs(found) do
    table.insert(files, "tests/" .. vim.fn.fnamemodify(abs, ":t"))
  end
  return files
end

local function forward(file)
  return function(_, data)
    if data then
      file:write(data)
      file:flush()
    end
  end
end

local function run_file(rel)
  -- Children must run from the repo root: minimal_init.lua prepends getcwd()
  -- to the runtimepath. `false` would discard output, so chunks are forwarded
  -- to the parent's stdio to stream like the old Makefile loop.
  local res = vim
    .system({
      vim.v.progpath,
      "--headless",
      "-u",
      "tests/minimal_init.lua",
      "-l",
      rel,
    }, {
      cwd = repo_root,
      stdout = forward(io.stdout),
      stderr = forward(io.stderr),
    })
    :wait()
  return res.code == 0
end

local files = collect_files()
local failed = {}
for _, rel in ipairs(files) do
  if run_file(rel) then
    print("PASS " .. rel)
  else
    print("FAIL " .. rel)
    table.insert(failed, rel)
  end
end

print(string.format("%d/%d passed", #files - #failed, #files))
if #failed > 0 then
  vim.cmd("cquit 1")
end
vim.cmd("qall!")
