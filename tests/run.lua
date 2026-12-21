local source = debug.getinfo(1, "S").source:gsub("^@", "")
local repo_root = vim.fn.fnamemodify(source, ":p:h:h")
local concurrency = 2
-- Integration suites with observed cross-suite resource contention run without a competing suite.
local exclusive_files = {
  ["tests/test_plans.lua"] = true,
  ["tests/test_pr_status.lua"] = true,
  ["tests/test_subagents.lua"] = true,
  ["tests/test_thread.lua"] = true,
}

local function collect_files()
  local files = { "tests/smoke.lua" }
  local found = vim.fn.glob(repo_root .. "/tests/test_*.lua", true, true)
  table.sort(found)
  for _, abs in ipairs(found) do
    table.insert(files, "tests/" .. vim.fn.fnamemodify(abs, ":t"))
  end
  return files
end

local function run_file(rel, on_done)
  local chunks = {}
  local function capture()
    return function(_, data)
      if data then
        table.insert(chunks, data)
      end
    end
  end

  -- Children must run from the repo root: minimal_init.lua prepends getcwd()
  -- to the runtimepath. Merge and buffer both streams so suites never interleave.
  local ok, err = pcall(vim.system, {
    vim.v.progpath,
    "--headless",
    "-u",
    "tests/minimal_init.lua",
    "-l",
    rel,
  }, {
    cwd = repo_root,
    stdout = capture(),
    stderr = capture(),
  }, function(res)
    vim.schedule(function()
      on_done(res, chunks)
    end)
  end)
  if not ok then
    table.insert(chunks, tostring(err) .. "\n")
    vim.schedule(function()
      on_done({ code = -1, signal = 0 }, chunks)
    end)
  end
end

local function flush_output(chunks)
  for _, data in ipairs(chunks) do
    io.stdout:write(data)
  end
  io.stdout:flush()
  if #chunks > 0 and not chunks[#chunks]:match("[\r\n]$") then
    io.stdout:write("\n")
    io.stdout:flush()
  end
end

local files = collect_files()
local failed = {}
local next_index = 1
local active = 0
local exclusive_active = false
local completed = 0
local start_available

start_available = function()
  while active < concurrency and next_index <= #files do
    local rel = files[next_index]
    if exclusive_active or (active > 0 and exclusive_files[rel]) then
      return
    end
    next_index = next_index + 1
    active = active + 1
    exclusive_active = exclusive_files[rel] == true
    run_file(rel, function(res, chunks)
      active = active - 1
      exclusive_active = false
      completed = completed + 1
      io.stdout:write("\n--- " .. rel .. " ---\n")
      io.stdout:flush()
      flush_output(chunks)
      if res.code == 0 then
        io.stdout:write("PASS " .. rel .. "\n")
      else
        io.stdout:write(string.format("FAIL %s (exit %d, signal %d)\n", rel, res.code, res.signal))
        table.insert(failed, rel)
      end
      io.stdout:flush()
      start_available()
    end)
  end
end

start_available()
vim.wait(math.huge, function()
  return completed == #files
end, 20)

io.stdout:write(string.format("%d/%d passed\n", #files - #failed, #files))
io.stdout:flush()
if #failed > 0 then
  vim.cmd("cquit 1")
end
vim.cmd("qall!")
