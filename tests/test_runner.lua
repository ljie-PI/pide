local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local function write_lines(path, lines)
  assert(vim.fn.writefile(lines, path) == 0, "failed to write " .. path)
end

local function output_block(stdout, rel)
  local first = assert(stdout:find("--- " .. rel .. " ---", 1, true), "missing header for " .. rel)
  local next_header = stdout:find("\n--- ", first + 1, true)
  return stdout:sub(first, next_header and next_header - 1 or nil)
end

local root = helpers.make_external_temp_dir("runner")
local ok, err = pcall(function()
  assert(vim.fn.mkdir(root .. "/tests", "p") == 1)
  write_lines(root .. "/tests/minimal_init.lua", {})
  write_lines(
    root .. "/tests/run.lua",
    vim.split(helpers.read_file(tests_dir .. "/run.lua"), "\n", { plain = true })
  )
  write_lines(root .. "/tests/smoke.lua", { 'io.stdout:write("SMOKE")' })
  write_lines(root .. "/tests/test_a.lua", {
    'vim.fn.writefile({ "a" }, "a-started")',
    'io.stdout:write("A1\\n")',
    'assert(vim.wait(5000, function() return vim.fn.filereadable("b-started") == 1 end, 10))',
    'io.stdout:write("A2\\n")',
    'vim.fn.writefile({ "a" }, "a-finished")',
    'io.stderr:write("A-FAIL\\n")',
    'vim.cmd("cquit 1")',
  })
  write_lines(root .. "/tests/test_b.lua", {
    'vim.fn.writefile({ "b" }, "b-started")',
    'io.stdout:write("B1\\n")',
    'assert(vim.wait(5000, function() return vim.fn.filereadable("a-started") == 1 end, 10))',
    'io.stdout:write("B2\\n")',
    'vim.fn.writefile({ "b" }, "b-finished")',
  })
  write_lines(root .. "/tests/test_thread.lua", {
    'assert(vim.fn.filereadable("a-finished") == 1)',
    'assert(vim.fn.filereadable("b-finished") == 1)',
    'io.stdout:write("THREAD\n")',
    "vim.wait(50)",
    'vim.fn.writefile({ "done" }, "thread-finished")',
  })
  write_lines(root .. "/tests/test_z.lua", {
    'assert(vim.fn.filereadable("thread-finished") == 1)',
    'io.stdout:write("C1\\n")',
    "vim.wait(50)",
    'io.stdout:write("C2\\n")',
  })

  local res = vim
    .system({
      vim.v.progpath,
      "--headless",
      "-u",
      root .. "/tests/minimal_init.lua",
      "-l",
      "tests/run.lua",
    }, { cwd = root, text = true })
    :wait(15000)

  assert(res.code == 1, "runner must fail when any file fails: " .. tostring(res.stderr))
  assert(
    res.stdout:find("4/5 passed", 1, true),
    "runner must report the complete summary:\nSTDOUT:\n"
      .. tostring(res.stdout)
      .. "\nSTDERR:\n"
      .. tostring(res.stderr)
  )
  assert(res.stdout:find("PASS tests/smoke.lua", 1, true))
  assert(res.stdout:find("SMOKE\nPASS tests/smoke.lua", 1, true))
  assert(res.stdout:find("FAIL tests/test_a.lua (exit 1, signal 0)", 1, true))
  assert(res.stdout:find("PASS tests/test_b.lua", 1, true))
  assert(res.stdout:find("PASS tests/test_thread.lua", 1, true))
  assert(res.stdout:find("PASS tests/test_z.lua", 1, true))
  assert(res.stdout:find("A-FAIL", 1, true), "runner must preserve child stderr")

  local expected = {
    ["tests/smoke.lua"] = { "SMOKE" },
    ["tests/test_a.lua"] = { "A1", "A2", "A-FAIL" },
    ["tests/test_b.lua"] = { "B1", "B2" },
    ["tests/test_thread.lua"] = { "THREAD" },
    ["tests/test_z.lua"] = { "C1", "C2" },
  }
  local all_markers = { "SMOKE", "A1", "A2", "A-FAIL", "B1", "B2", "THREAD", "C1", "C2" }
  for rel, markers in pairs(expected) do
    local block = output_block(res.stdout, rel)
    for _, marker in ipairs(all_markers) do
      assert((block:find(marker, 1, true) ~= nil) == vim.tbl_contains(markers, marker))
    end
  end
end)
helpers.rm_rf(root)
assert(ok, err)

print("PASS: test runner limits concurrency, isolates output, and aggregates failures")
