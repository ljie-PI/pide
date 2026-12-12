local util = require("pide.util")
local workspace = require("pide.workspace")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test("path primitives keep POSIX behavior with is_win=false", function()
  assert(util.is_abs_path_for("/repo/a.lua", false) == true)
  assert(util.is_abs_path_for("repo/a.lua", false) == false)
  -- A drive string is a legal relative filename on POSIX and must stay relative.
  assert(util.is_abs_path_for([[C:\repo\a.lua]], false) == false)
  assert(util.path_eq_for("/Repo/A.lua", "/repo/a.lua", false) == false)

  assert(util.is_normalized_path_within_for("/repo/a.lua", "/repo") == true)
  assert(util.is_normalized_path_within_for("/repo-other/a.lua", "/repo") == false)
  assert(util.is_normalized_path_within_for("/a.lua", "/") == true)

  assert(util.resolve_path_for("/base", nil) == nil)
  assert(util.resolve_path_for("/base", "  ") == nil)
  local outside = "/pide-missing-sentinel/a.lua"
  assert(util.resolve_path_for("/base", outside) == outside)
  assert(util.resolve_path_for("/base", "sub/a.lua") == "/base/sub/a.lua")
end)

-- The POSIX fallback resolves a missing leaf through `fnamemodify(":p")`, whose
-- separator form is host-dependent, so this case only runs on POSIX hosts.
if not util.is_windows() then
  test("path primitives keep realpath-or-expand normalization on POSIX", function()
    helpers.with_workspace(
      { prefix = "util-paths", create_repo = false, setup = false },
      function(ctx)
        local dir = ctx.run_dir
        assert(util.normalize_path_for(dir, false) == dir)
        assert(util.normalize_path_for(dir .. "/", false) == dir)
        assert(util.normalize_path_for(dir .. "/missing.lua", false) == dir .. "/missing.lua")
      end
    )
  end)
end

test("path primitives normalize Windows drives, UNC, and case with is_win=true", function()
  assert(util.normalize_path_for([[C:\repo\a.lua]], true) == "C:/repo/a.lua")
  assert(util.normalize_path_for("c:/repo/a.lua", true) == "C:/repo/a.lua")
  assert(util.normalize_path_for([[c:\repo/a.lua]], true) == "C:/repo/a.lua")
  assert(util.normalize_path_for([[C:\repo\\a.lua]], true) == "C:/repo/a.lua")
  assert(util.normalize_path_for([[C:\repo\]], true) == "C:/repo")
  assert(util.normalize_path_for([[C:\]], true) == "C:/")
  assert(util.normalize_path_for([[\\server\share\a.lua]], true) == "//server/share/a.lua")
  assert(util.normalize_path_for([[\\server\\share\a.lua]], true) == "//server/share/a.lua")

  assert(util.is_abs_path_for([[C:\repo\a.lua]], true) == true)
  assert(util.is_abs_path_for([[c:/repo\a.lua]], true) == true)
  assert(util.is_abs_path_for([[C:repo\a.lua]], true) == false)
  assert(util.is_abs_path_for([[src\foo.lua]], true) == false)
  assert(util.is_abs_path_for([[\\server\share]], true) == true)

  assert(util.path_eq_for("C:/Repo/A.lua", "c:/repo/a.lua", true) == true)

  assert(util.is_normalized_path_within_for("C:/Repo/a.lua", "c:/repo", true) == true)
  assert(util.is_normalized_path_within_for("C:/repoOther/a.lua", "C:/repo", true) == false)
  assert(util.is_normalized_path_within_for("C:/repo/a.lua", "C:/", true) == true)
  assert(util.is_normalized_path_within_for("D:/a.lua", "C:/", true) == false)
  assert(util.is_normalized_path_within_for("//server/share/a.lua", "//server/share", true) == true)

  assert(util.resolve_path_for([[C:\repo]], [[C:\other\a.lua]], true) == "C:/other/a.lua")
  assert(util.resolve_path_for([[C:\repo]], [[src\a.lua]], true) == "C:/repo/src/a.lua")
  assert(util.resolve_path_for("C:/repo", "//srv/sh/a.lua", true) == "//srv/sh/a.lua")

  assert(util.strip_root("C:/repo/a.lua", "C:/repo") == "a.lua")
  assert(util.strip_root("C:/a.lua", "C:/") == "a.lua")
  assert(util.strip_root("//server/share/a.lua", "//server/share") == "a.lua")
  assert(util.strip_root("/a.lua", "/") == "a.lua")
end)

test("extract_citations matches Windows-style paths and keeps URI/time/stat guards", function()
  local m = workspace.extract_citations([[see C:\repo\a.lua:10:4 then src\foo.lua:12]], nil)
  assert(#m == 2)
  assert(m[1].path == [[C:\repo\a.lua]] and m[1].lnum == 10 and m[1].col == 4)
  assert(m[1].label == [[C:\repo\a.lua:10:4]])
  assert(m[2].path == [[src\foo.lua]] and m[2].lnum == 12 and m[2].col == nil)

  local unc = workspace.extract_citations([[open \\server\share\a.lua:3]], nil)
  assert(#unc == 1 and unc[1].path == [[\\server\share\a.lua]] and unc[1].lnum == 3)

  assert(#workspace.extract_citations("check other.lua:2", nil) == 1)

  helpers.with_workspace({ prefix = "util-cite", create_repo = false, setup = false }, function(ctx)
    vim.fn.writefile({ "all:", "\techo ok" }, ctx.run_dir .. "/Makefile")
    local hits = workspace.extract_citations("run Makefile:3", ctx.run_dir)
    assert(#hits == 1 and hits[1].path == "Makefile" and hits[1].lnum == 3)

    -- URI and bare time refs stay uncited; extensionless bare names must exist on disk.
    assert(#workspace.extract_citations("visit http://x:80 now", ctx.run_dir) == 0)
    assert(#workspace.extract_citations("meet at 12:30", ctx.run_dir) == 0)
    assert(#workspace.extract_citations("see foo:12", ctx.run_dir) == 0)
  end)
end)

test("relative_path keeps POSIX resolution and rejection behavior", function()
  helpers.with_workspace({ prefix = "util-rel", create_repo = false, setup = false }, function(ctx)
    local dir = ctx.run_dir
    assert(workspace.relative_path(dir, dir .. "/sub/a.lua") == "sub/a.lua")
    assert(workspace.relative_path(dir, dir .. "/new.lua") == "new.lua")
    assert(workspace.relative_path(dir, "rel.lua") == "rel.lua")
    assert(workspace.relative_path(dir, "./dot.lua") == "dot.lua")
    assert(workspace.relative_path(dir, dir) == nil)
    assert(workspace.relative_path(dir, nil) == nil)
    assert(workspace.relative_path(dir, "/pide-elsewhere-sentinel/x.lua") == nil)
  end)
end)

for _, t in ipairs(tests) do
  local ok, err = pcall(t.fn)
  if not ok then
    io.stderr:write(string.format("FAIL: %s\n%s\n", t.name, tostring(err)))
    vim.cmd("cquit 1")
  end
  print("PASS: " .. t.name)
end

print(string.format("util path tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
