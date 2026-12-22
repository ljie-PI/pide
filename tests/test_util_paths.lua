local util = require("pide.util")
local workspace = require("pide.workspace")
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

local function no_realpath()
  return nil
end

local function map_realpath(mapping)
  return function(path)
    return mapping[path]
  end
end

test("is_abs_path_for follows POSIX absolute path rules", function()
  assert(util.is_abs_path_for("/repo/a.lua", false) == true)
  assert(util.is_abs_path_for("repo/a.lua", false) == false)
  -- A drive string is a legal relative filename on POSIX and must stay relative.
  assert(util.is_abs_path_for([[C:\repo\a.lua]], false) == false)
end)

test("is_abs_path_for recognizes Windows drives and UNC paths", function()
  assert(util.is_abs_path_for([[C:\repo\a.lua]], true) == true)
  assert(util.is_abs_path_for([[c:/repo\a.lua]], true) == true)
  assert(util.is_abs_path_for([[C:repo\a.lua]], true) == false)
  assert(util.is_abs_path_for([[src\foo.lua]], true) == false)
  assert(util.is_abs_path_for([[\\server\share]], true) == true)
  assert(util.is_abs_path_for("//server/share", true) == true)
end)

test("path_eq_for uses case-sensitive POSIX and case-insensitive Windows comparison", function()
  assert(util.path_eq_for("/Repo/A.lua", "/repo/a.lua", false) == false)
  assert(util.path_eq_for("/repo/a.lua", "/repo/a.lua", false) == true)
  assert(util.path_eq_for("C:/Repo/A.lua", "c:/repo/a.lua", true) == true)
  assert(util.path_eq_for("C:/Repo/A.lua", "D:/Repo/A.lua", true) == false)
end)

test(
  "normalize_path_for canonicalizes Windows drives and UNC paths without host realpath",
  function()
    assert(util.normalize_path_for([[C:\repo\a.lua]], true, no_realpath) == "C:/repo/a.lua")
    assert(util.normalize_path_for("c:/repo/a.lua", true, no_realpath) == "C:/repo/a.lua")
    assert(util.normalize_path_for([[c:\repo/a.lua]], true, no_realpath) == "C:/repo/a.lua")
    assert(util.normalize_path_for([[C:\repo\\a.lua]], true, no_realpath) == "C:/repo/a.lua")
    assert(util.normalize_path_for([[C:\repo\]], true, no_realpath) == "C:/repo")
    assert(util.normalize_path_for([[C:\]], true, no_realpath) == "C:/")
    assert(
      util.normalize_path_for([[\\server\share\a.lua]], true, no_realpath) == "//server/share/a.lua"
    )
    assert(
      util.normalize_path_for([[\\server\\share\a.lua]], true, no_realpath)
        == "//server/share/a.lua"
    )
  end
)

test("normalize_path_for resolves symlink realpath hits on POSIX and Windows", function()
  local posix_real = map_realpath({
    ["/repo/link/a.lua"] = "/real/target/a.lua",
  })
  assert(util.normalize_path_for("/repo/link/a.lua", false, posix_real) == "/real/target/a.lua")
  assert(util.normalize_path_for("/repo/missing.lua", false, posix_real) == "/repo/missing.lua")

  local win_real = map_realpath({
    ["C:/repo/link/a.lua"] = [[d:\Real\\Target\a.lua]],
    ["C:/repo/dirlink"] = [[c:\Target\Dir\]],
    ["//server/share/link.lua"] = [[\\real-srv\share\file.lua]],
  })
  assert(util.normalize_path_for([[c:\repo\link\a.lua]], true, win_real) == "D:/Real/Target/a.lua")
  assert(util.normalize_path_for([[C:\repo\dirlink\]], true, win_real) == "C:/Target/Dir")
  assert(
    util.normalize_path_for([[\\server\share\link.lua]], true, win_real)
      == "//real-srv/share/file.lua"
  )
end)

-- The POSIX fallback resolves a missing leaf through `fnamemodify(":p")`, whose
-- separator form is host-dependent, so this case only runs on POSIX hosts.
if not util.is_windows() then
  test(
    "normalize_path_for uses host fs_realpath on POSIX and skips it when simulating Windows",
    function()
      helpers.with_workspace(
        { prefix = "util-paths", create_repo = false, setup = false },
        function(ctx)
          local dir = ctx.run_dir
          local real_dir = dir .. "/target"
          local link_dir = dir .. "/link"
          vim.fn.mkdir(real_dir, "p")
          assert(vim.uv.fs_symlink(real_dir, link_dir))

          assert(util.normalize_path_for(dir, false) == dir)
          assert(util.normalize_path_for(dir .. "/", false) == dir)
          assert(util.normalize_path_for(dir .. "/missing.lua", false) == dir .. "/missing.lua")
          assert(util.normalize_path_for(link_dir, false) == real_dir)
          assert(util.normalize_path_for(link_dir, true) == link_dir)
        end
      )
    end
  )
end

test("is_normalized_path_within_for checks POSIX path containment", function()
  assert(util.is_normalized_path_within_for("/repo/a.lua", "/repo", false) == true)
  assert(util.is_normalized_path_within_for("/repo", "/repo", false) == true)
  assert(util.is_normalized_path_within_for("/repo-other/a.lua", "/repo", false) == false)
  assert(util.is_normalized_path_within_for("/a.lua", "/", false) == true)
end)

test("is_normalized_path_within_for checks Windows drive and UNC containment", function()
  assert(util.is_normalized_path_within_for("C:/Repo/a.lua", "c:/repo", true) == true)
  assert(util.is_normalized_path_within_for("C:/repoOther/a.lua", "C:/repo", true) == false)
  assert(util.is_normalized_path_within_for("C:/repo/a.lua", "C:/", true) == true)
  assert(util.is_normalized_path_within_for("D:/a.lua", "C:/", true) == false)
  assert(util.is_normalized_path_within_for("//server/share/a.lua", "//server/share", true) == true)
end)

test("resolve_path_for resolves POSIX relative, absolute, and symlinked paths", function()
  local real = map_realpath({
    ["/base/link/a.lua"] = "/real/a.lua",
  })
  local outside = "/pide-missing-sentinel/a.lua"
  assert(util.resolve_path_for("/base", nil, false, real) == nil)
  assert(util.resolve_path_for("/base", "  ", false, real) == nil)
  assert(util.resolve_path_for("/base", outside, false, real) == outside)
  assert(util.resolve_path_for("/base", "sub/a.lua", false, real) == "/base/sub/a.lua")
  assert(util.resolve_path_for("/base", "link/a.lua", false, real) == "/real/a.lua")
end)

test(
  "resolve_path_for resolves Windows drives, relative paths, and UNC without host realpath",
  function()
    local real = map_realpath({
      ["C:/repo/link/a.lua"] = [[d:\Target\a.lua]],
    })
    assert(util.resolve_path_for([[C:\repo]], [[C:\other\a.lua]], true, real) == "C:/other/a.lua")
    assert(util.resolve_path_for([[C:\repo]], [[src\a.lua]], true, real) == "C:/repo/src/a.lua")
    assert(util.resolve_path_for("C:/repo", "//srv/sh/a.lua", true, real) == "//srv/sh/a.lua")
    assert(util.resolve_path_for([[C:\repo]], [[\\srv\sh\a.lua]], true, real) == "//srv/sh/a.lua")
    assert(util.resolve_path_for([[C:\repo]], [[link\a.lua]], true, real) == "D:/Target/a.lua")
  end
)

test("strip_root slices POSIX, drive, and UNC roots", function()
  assert(util.strip_root("C:/repo/a.lua", "C:/repo") == "a.lua")
  assert(util.strip_root("C:/a.lua", "C:/") == "a.lua")
  assert(util.strip_root("//server/share/a.lua", "//server/share") == "a.lua")
  assert(util.strip_root("/a.lua", "/") == "a.lua")
  assert(util.strip_root("/repo/sub/a.lua", "/repo") == "sub/a.lua")
end)

test("extract_citations parses Windows drive, relative, and UNC citations", function()
  local m = workspace.extract_citations([[see C:\repo\a.lua:10:4 then src\foo.lua:12]], nil)
  assert(#m == 2)
  assert(m[1].path == [[C:\repo\a.lua]])
  assert(m[1].lnum == 10)
  assert(m[1].col == 4)
  assert(m[1].label == [[C:\repo\a.lua:10:4]])
  assert(m[2].path == [[src\foo.lua]])
  assert(m[2].lnum == 12)
  assert(m[2].col == nil)

  local unc = workspace.extract_citations([[open \\server\share\a.lua:3]], nil)
  assert(#unc == 1)
  assert(unc[1].path == [[\\server\share\a.lua]])
  assert(unc[1].lnum == 3)
end)

test("extract_citations enforces extensionless file stat and URI/time guards", function()
  assert(#workspace.extract_citations("check other.lua:2", nil) == 1)

  helpers.with_workspace({ prefix = "util-cite", create_repo = false, setup = false }, function(ctx)
    vim.fn.writefile({ "all:", "\techo ok" }, ctx.run_dir .. "/Makefile")
    local hits = workspace.extract_citations("run Makefile:3", ctx.run_dir)
    assert(#hits == 1)
    assert(hits[1].path == "Makefile")
    assert(hits[1].lnum == 3)

    -- URI and bare time refs stay uncited; extensionless bare names must exist on disk.
    assert(#workspace.extract_citations("visit http://x:80 now", ctx.run_dir) == 0)
    assert(#workspace.extract_citations("meet at 12:30", ctx.run_dir) == 0)
    assert(#workspace.extract_citations("see foo:12", ctx.run_dir) == 0)
  end)
end)

test("relative_path resolves workspace paths and rejects outside or empty inputs", function()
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
