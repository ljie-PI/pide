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
local durations = {}
local suite_start = vim.uv.hrtime()
for _, rel in ipairs(files) do
  local start = vim.uv.hrtime()
  local ok = run_file(rel)
  local secs = (vim.uv.hrtime() - start) / 1e9
  table.insert(durations, { rel = rel, secs = secs })
  if ok then
    print(string.format("PASS %s (%.1fs)", rel, secs))
  else
    print(string.format("FAIL %s (%.1fs)", rel, secs))
    table.insert(failed, rel)
  end
end

table.sort(durations, function(a, b)
  return a.secs > b.secs
end)
print("Slowest suites:")
for _, d in ipairs(durations) do
  print(string.format("  %7.1fs  %s", d.secs, d.rel))
end
print(string.format("total %.1fs", (vim.uv.hrtime() - suite_start) / 1e9))

print(string.format("%d/%d passed", #files - #failed, #files))
if #failed > 0 then
  vim.cmd("cquit 1")
end
vim.cmd("qall!")
