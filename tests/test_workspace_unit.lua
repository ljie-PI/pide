local fs = require("pide.workspace.fs")
local index_guard = require("pide.workspace.index_guard")
local lifecycle = require("pide.workspace.lifecycle")
local settled = require("pide.workspace.settled")
local source = require("pide.workspace.source")

local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local uv = vim.uv
local suite = helpers.new_suite("workspace_unit")

local function with_temp_dir(prefix, fn)
  local dir = helpers.make_external_temp_dir(prefix)
  local ok, err = pcall(fn, dir)
  helpers.finalize(ok, err, {
    {
      label = "remove temp dir",
      fn = function()
        helpers.rm_rf(dir)
      end,
    },
  })
end

local function make_fake_store(opts)
  opts = opts or {}
  local before_close = {}
  local store = {
    read_only = opts.read_only == true,
    closed = opts.closed == true,
    files = opts.files or {},
    statuses = opts.statuses or {},
    flushed = {},
    cancelled = {},
    write_err = opts.write_err,
    read_err = opts.read_err,
  }
  function store:file_status(rel)
    local st = self.statuses[rel]
    if type(st) == "table" then
      return st.status, st.err
    end
    if self.files[rel] ~= nil then
      return "exists", nil
    end
    return "missing", nil
  end
  function store:read_json(rel, default)
    if self.read_err then
      return nil, self.read_err, "read_error"
    end
    local val = self.files[rel]
    if val == nil then
      return default, nil, "missing"
    end
    return vim.deepcopy(val), nil, "ok"
  end
  function store:write_json(rel, val)
    if self.write_err then
      return false, self.write_err
    end
    self.files[rel] = vim.deepcopy(val)
    return true, nil
  end
  function store.on_before_close(_, fn)
    local entry = { fn = fn, active = true }
    table.insert(before_close, entry)
    return function()
      entry.active = false
    end
  end
  function store:fire_before_close()
    for _, entry in ipairs(before_close) do
      if entry.active then
        entry.fn(self)
      end
    end
  end
  function store:flush(rel)
    table.insert(self.flushed, rel)
    return true, nil
  end
  function store:cancel_pending(rel)
    table.insert(self.cancelled, rel)
  end
  return store
end

local function make_managed_ws(store, overrides)
  local ws = {
    id = "ws-managed-1",
    project_id = "/repo/.git",
    kind = "managed",
    name = "Task",
    root = "/worktrees/task",
    branch = "feat/task",
    archived = false,
    settled = false,
    read_only = false,
    store = store or make_fake_store(),
  }
  for k, v in pairs(overrides or {}) do
    ws[k] = v
  end
  return ws
end

suite.test(
  "lifecycle.parse_porcelain_changes parses normal, dual, untracked, and ignores !! lines",
  function()
    local raw = table.concat({
      "M  staged.lua",
      " M unstaged.lua",
      "MM both.lua",
      "?? untracked.md",
      "!! ignored.tmp",
      "x",
    }, "\n")
    local changes, staged, unstaged, untracked = lifecycle.parse_porcelain_changes(raw)

    helpers.assert_eq(#changes, 4)
    helpers.assert_eq(staged, 2)
    helpers.assert_eq(unstaged, 2)
    helpers.assert_eq(untracked, 1)
    helpers.assert_eq(changes[1].path, "staged.lua")
    helpers.assert_eq(changes[1].staged, true)
    helpers.assert_eq(changes[1].unstaged, false)
    helpers.assert_eq(changes[3].staged, true)
    helpers.assert_eq(changes[3].unstaged, true)
    helpers.assert_eq(changes[4].untracked, true)
  end
)

suite.test(
  "lifecycle.parse_porcelain_changes parses renames, copies, quoted paths, and Windows sep",
  function()
    local raw = table.concat({
      'R  "dir\\\\old \\"a\\".lua" -> "dir\\\\new \\"b\\".lua"',
      "C  src/from.lua -> src/to.lua",
      "?? notes\\win path.md",
      ' M "tab\\tname\\nline.lua"',
    }, "\r\n")
    local changes, staged, unstaged, untracked = lifecycle.parse_porcelain_changes(raw)

    helpers.assert_eq(#changes, 4)
    helpers.assert_eq(staged, 2)
    helpers.assert_eq(unstaged, 1)
    helpers.assert_eq(untracked, 1)
    helpers.assert_eq(changes[1].orig_path, 'dir/old "a".lua')
    helpers.assert_eq(changes[1].path, 'dir/new "b".lua')
    helpers.assert_eq(changes[2].orig_path, "src/from.lua")
    helpers.assert_eq(changes[2].path, "src/to.lua")
    helpers.assert_eq(changes[3].path, "notes/win path.md")
    helpers.assert_eq(changes[4].path, "tab\tname\nline.lua")
  end
)

suite.test(
  "lifecycle.symbolic_base_name keeps symbolic refs and rejects HEAD, blanks, and 40-hex SHAs",
  function()
    helpers.assert_eq(lifecycle.symbolic_base_name("main"), "main")
    helpers.assert_eq(lifecycle.symbolic_base_name("  origin/main  "), "origin/main")
    helpers.assert_eq(lifecycle.symbolic_base_name("HEAD"), nil)
    helpers.assert_eq(lifecycle.symbolic_base_name("  HEAD  "), nil)
    helpers.assert_eq(lifecycle.symbolic_base_name(""), nil)
    helpers.assert_eq(lifecycle.symbolic_base_name("   "), nil)
    helpers.assert_eq(lifecycle.symbolic_base_name(nil), nil)
    helpers.assert_eq(lifecycle.symbolic_base_name(string.rep("a", 40)), nil)
    helpers.assert_eq(lifecycle.symbolic_base_name(string.rep("A", 40)), nil)
    helpers.assert_eq(lifecycle.symbolic_base_name("abc1234"), "abc1234")
  end
)

suite.test(
  "lifecycle.validate_meta_version accepts v1 objects and rejects non-objects or unknown versions",
  function()
    local ok_unver, err_unver = lifecycle.validate_meta_version({ kind = "managed" })
    helpers.assert_eq(ok_unver, true)
    helpers.assert_eq(err_unver, nil)

    local ok_v1, err_v1 = lifecycle.validate_meta_version({ version = 1, kind = "default" })
    helpers.assert_eq(ok_v1, true)
    helpers.assert_eq(err_v1, nil)

    local ok_list, err_list = lifecycle.validate_meta_version({ "a", "b" })
    helpers.assert_eq(ok_list, false)
    helpers.assert_contains(err_list, "expected JSON object")

    local ok_scalar, err_scalar = lifecycle.validate_meta_version("bad")
    helpers.assert_eq(ok_scalar, false)
    helpers.assert_contains(err_scalar, "expected JSON object")

    local ok_v2, err_v2 = lifecycle.validate_meta_version({ version = 2, kind = "managed" })
    helpers.assert_eq(ok_v2, false)
    helpers.assert_contains(err_v2, "unsupported metadata version")
  end
)

suite.test(
  "lifecycle.is_read_only checks nil, ws.read_only, missing store, read-only store, and closed",
  function()
    helpers.assert_eq(lifecycle.is_read_only(nil), true)
    helpers.assert_eq(lifecycle.is_read_only({}), true)
    helpers.assert_eq(lifecycle.is_read_only({ read_only = true, store = {} }), true)
    helpers.assert_eq(lifecycle.is_read_only({ store = { read_only = true } }), true)
    helpers.assert_eq(lifecycle.is_read_only({ store = { closed = true } }), true)
    helpers.assert_eq(
      lifecycle.is_read_only({ read_only = false, store = { read_only = false, closed = false } }),
      false
    )
  end
)

suite.test(
  "lifecycle.format_active_tasks_summary formats empty, active counts, and query failures",
  function()
    helpers.assert_eq(lifecycle.format_active_tasks_summary({}), "no active tasks")
    helpers.assert_eq(
      lifecycle.format_active_tasks_summary({
        threads = { {}, {} },
        subagents = { {} },
        background = { {} },
      }),
      "2 thread(s), 1 subagent(s), 1 background command(s)"
    )
    helpers.assert_eq(
      lifecycle.format_active_tasks_summary({
        query_failed = true,
        query_errors = { "corrupt threads.json" },
      }),
      "active task status unavailable (corrupt threads.json)"
    )
    helpers.assert_eq(
      lifecycle.format_active_tasks_summary({
        threads = { {} },
        query_failed = true,
        query_errors = { "bg offline" },
      }),
      "1 thread(s); status unavailable (bg offline)"
    )
  end
)

suite.test(
  "settled.extract_meta returns unsettled defaults for non-managed kinds and legacy metadata",
  function()
    local def_meta = settled.extract_meta({
      settled = true,
      settled_at = 100,
      settled_reason = "manual",
      settled_pr_key = "k1",
    }, "default")
    helpers.assert_eq(def_meta, {
      settled = false,
      settled_at = nil,
      settled_reason = nil,
      settled_pr_key = nil,
    })

    local ext_meta = settled.extract_meta({ settled = true, settled_reason = "manual" }, "external")
    helpers.assert_eq(ext_meta.settled, false)

    local legacy =
      settled.extract_meta({ kind = "managed", settled_pr_key = "repo|1|MERGED" }, "managed")
    helpers.assert_eq(legacy.settled, false)
    helpers.assert_eq(legacy.settled_at, nil)
    helpers.assert_eq(legacy.settled_reason, nil)
    helpers.assert_eq(legacy.settled_pr_key, "repo|1|MERGED")
  end
)

suite.test(
  "settled.extract_meta preserves valid settled fields and sanitizes invalid reason or timestamp",
  function()
    local valid = settled.extract_meta({
      settled = true,
      settled_at = 1700000000,
      settled_reason = "pr_merged",
      settled_pr_key = "org/repo|7|MERGED|abcdef1|",
    }, "managed")
    helpers.assert_eq(valid, {
      settled = true,
      settled_at = 1700000000,
      settled_reason = "pr_merged",
      settled_pr_key = "org/repo|7|MERGED|abcdef1|",
    })

    local bad = settled.extract_meta({
      settled = true,
      settled_at = "not-a-number",
      settled_reason = "unknown_reason",
      settled_pr_key = "",
    }, "managed")
    helpers.assert_eq(bad.settled, true)
    helpers.assert_eq(bad.settled_at, nil)
    helpers.assert_eq(bad.settled_reason, nil)
    helpers.assert_eq(bad.settled_pr_key, nil)
  end
)

suite.test(
  "settled.build_pr_key canonicalizes terminal PR keys and rejects open or malformed PRs",
  function()
    local merged_key = settled.build_pr_key({
      number = 42,
      state = "MERGED",
      head_sha = "ABCDEF1234",
      merged_at = "2026-04-01T12:00:00Z",
    }, "Org/Repo")
    helpers.assert_eq(merged_key, "org/repo|42|MERGED|abcdef1234|2026-04-01T12:00:00Z")

    local closed_key = settled.build_pr_key({
      number = 9,
      state = "CLOSED",
      base_repo = "Org/Repo",
      head_sha = "1234567",
      closed_at = "2026-04-02T00:00:00Z",
    }, nil)
    helpers.assert_eq(closed_key, "org/repo|9|CLOSED|1234567|2026-04-02T00:00:00Z")

    helpers.assert_eq(
      settled.build_pr_key({ number = 1, state = "OPEN", head_sha = "abcdef1" }, "a/b"),
      nil
    )
    helpers.assert_eq(
      settled.build_pr_key({ number = 0, state = "MERGED", head_sha = "abcdef1" }, "a/b"),
      nil
    )
    helpers.assert_eq(
      settled.build_pr_key({ number = 1, state = "MERGED", head_sha = "short" }, "a/b"),
      nil
    )
    helpers.assert_eq(
      settled.build_pr_key({ number = 1, state = "MERGED", head_sha = "abcdef1" }, nil),
      nil
    )
  end
)

suite.test(
  "settled.park parks managed workspaces idempotently and rejects disallowed kinds or states",
  function()
    local events = {}
    local function emit(ev)
      table.insert(events, ev)
    end

    local ws = make_managed_ws()
    local parked, park_err = settled.park(ws, emit)
    helpers.assert_eq(parked, ws)
    helpers.assert_eq(park_err, nil)
    helpers.assert_eq(ws.settled, true)
    helpers.assert_eq(ws.settled_reason, "manual")
    helpers.assert_eq(#events, 1)
    helpers.assert_eq(events[1].type, "workspace_settled")

    helpers.assert_eq(settled.park(ws, emit), ws)
    helpers.assert_eq(#events, 1)

    local _, def_err = settled.park(make_managed_ws(nil, { kind = "default" }), emit)
    helpers.assert_contains(def_err, "default")
    local _, ext_err = settled.park(make_managed_ws(nil, { kind = "external" }), emit)
    helpers.assert_contains(ext_err, "external")
    local _, arch_err = settled.park(make_managed_ws(nil, { archived = true }), emit)
    helpers.assert_contains(arch_err, "archived")
    local _, ro_err = settled.park(make_managed_ws(make_fake_store({ read_only = true })), emit)
    helpers.assert_eq(ro_err, "read_only")
  end
)

suite.test("settled.park rolls back state without emitting when metadata write fails", function()
  local events = {}
  local store = make_fake_store({ write_err = "disk full" })
  local ws = make_managed_ws(store)

  local res, err = settled.park(ws, function(ev)
    table.insert(events, ev)
  end)

  helpers.assert_eq(res, nil)
  helpers.assert_eq(err, "disk full")
  helpers.assert_eq(ws.settled, false)
  helpers.assert_eq(ws.settled_at, nil)
  helpers.assert_eq(ws.settled_reason, nil)
  helpers.assert_eq(#events, 0)
end)

suite.test(
  "settled.reactivate clears settled state, captures terminal pr_key, and rolls back on error",
  function()
    local events = {}
    local function emit(ev)
      table.insert(events, ev)
    end
    local store = make_fake_store()
    local ws = make_managed_ws(store, {
      settled = true,
      settled_at = 1234,
      settled_reason = "manual",
    })
    local providers = {
      pr_state = function()
        return {
          status = "ready",
          stale = false,
          target = { ws_id = ws.id, root = ws.root, project_id = ws.project_id, repo = "org/repo" },
          pr = { number = 5, state = "MERGED", head_sha = "abcdef12", merged_at = "2026-04-01Z" },
        }
      end,
    }

    local ok_ws, err = settled.reactivate(ws, providers, emit, { source = "switch" })
    helpers.assert_eq(ok_ws, ws)
    helpers.assert_eq(err, nil)
    helpers.assert_eq(ws.settled, false)
    helpers.assert_eq(ws.settled_reason, nil)
    helpers.assert_eq(ws.settled_pr_key, "org/repo|5|MERGED|abcdef12|2026-04-01Z")
    helpers.assert_eq(events[1].type, "workspace_reactivated")
    helpers.assert_eq(events[1].source, "switch")

    local fail_ws = make_managed_ws(make_fake_store({ write_err = "io fail" }), {
      settled = true,
      settled_at = 55,
      settled_reason = "pr_merged",
    })
    local bad_res, bad_err = settled.reactivate(fail_ws, nil, emit)
    helpers.assert_eq(bad_res, nil)
    helpers.assert_eq(bad_err, "io fail")
    helpers.assert_eq(fail_ws.settled, true)
    helpers.assert_eq(fail_ws.settled_reason, "pr_merged")
  end
)

suite.test(
  "settled.touch_activity reactivates settled workspaces and skips unsettled or read-only",
  function()
    local events = {}
    local function emit(ev)
      table.insert(events, ev)
    end

    local unsettled = make_managed_ws()
    local touched_un, err_un = settled.touch_activity(unsettled, "file_save", nil, emit)
    helpers.assert_eq(touched_un, false)
    helpers.assert_eq(err_un, nil)

    local ro_ws = make_managed_ws(make_fake_store({ read_only = true }), { settled = true })
    local touched_ro, err_ro = settled.touch_activity(ro_ws, "file_save", nil, emit)
    helpers.assert_eq(touched_ro, false)
    helpers.assert_eq(err_ro, "read_only")

    local parked = make_managed_ws(nil, { settled = true, settled_reason = "manual" })
    local touched_ok, err_ok = settled.touch_activity(parked, "file_save", nil, emit)
    helpers.assert_eq(touched_ok, true)
    helpers.assert_eq(err_ok, nil)
    helpers.assert_eq(parked.settled, false)
    helpers.assert_eq(#events, 1)
    helpers.assert_eq(events[1].source, "file_save")
  end
)

suite.test("source.lines_from_text normalizes CRLF, CR, trailing LF, and empty input", function()
  helpers.assert_eq(source.lines_from_text(nil), { "" })
  helpers.assert_eq(source.lines_from_text(""), { "" })
  helpers.assert_eq(source.lines_from_text("\n"), { "" })
  helpers.assert_eq(source.lines_from_text("a\r\nb\r\n"), { "a", "b" })
  helpers.assert_eq(source.lines_from_text("a\rb\rc"), { "a", "b", "c" })
  helpers.assert_eq(source.lines_from_text("a\nb\n\n"), { "a", "b", "" })
end)

suite.test("source.build_basis returns empty string for empty lines and appends LF", function()
  helpers.assert_eq(source.build_basis({}), "")
  helpers.assert_eq(source.build_basis({ "" }), "")
  helpers.assert_eq(source.build_basis({ "one" }), "one\n")
  helpers.assert_eq(source.build_basis({ "a", "b" }), "a\nb\n")
  helpers.assert_eq(source.build_basis({ "", "b" }), "\nb\n")
end)

suite.test(
  "index_guard transitions unloaded to empty on missing file and blocks unloaded existing file",
  function()
    local guard = index_guard.new("threads.json")

    local miss_store = make_fake_store()
    local miss_ws = { id = "ws-miss", name = "Miss", store = miss_store }
    helpers.assert_eq(guard.index_state(miss_ws), "unloaded")
    local ok_miss, err_miss = guard.check_writable(miss_ws)
    helpers.assert_eq(ok_miss, true)
    helpers.assert_eq(err_miss, nil)
    helpers.assert_eq(guard.index_state(miss_ws), "empty")

    local exist_store = make_fake_store({ files = { ["threads.json"] = {} } })
    local exist_ws = { id = "ws-exist", name = "Exist", store = exist_store }
    local ok_ex, err_ex = guard.check_writable(exist_ws)
    helpers.assert_eq(ok_ex, false)
    helpers.assert_contains(err_ex, "refusing to overwrite unloaded threads.json")
    helpers.assert_eq(guard.index_state(exist_ws), "unloaded")
  end
)

suite.test(
  "index_guard marks corrupt on stat error or mark_corrupt and blocks subsequent writes",
  function()
    local guard = index_guard.new("comments.json")

    local err_store = make_fake_store({
      statuses = { ["comments.json"] = { status = "error", err = "broken symlink" } },
    })
    local err_ws = { id = "ws-err", store = err_store }
    local ok_stat, stat_err = guard.check_writable(err_ws)
    helpers.assert_eq(ok_stat, false)
    helpers.assert_eq(stat_err, "broken symlink")
    local state_stat, err_state = guard.index_state(err_ws)
    helpers.assert_eq(state_stat, "corrupt")
    helpers.assert_eq(err_state, "broken symlink")

    local loaded_store = make_fake_store()
    local loaded_ws = { id = "ws-loaded", store = loaded_store }
    guard.mark_loaded(loaded_store, true)
    helpers.assert_eq(guard.index_state(loaded_ws), "loaded")
    guard.mark_corrupt(loaded_store, "bad json")
    local ok_after, after_err = guard.check_writable(loaded_ws)
    helpers.assert_eq(ok_after, false)
    helpers.assert_eq(after_err, "bad json")
  end
)

suite.test(
  "index_guard wire_close_hook fires once for loaded stores and skips corrupt or reset stores",
  function()
    local guard = index_guard.new("threads.json")
    local closed_ids = {}

    local ok_store = make_fake_store()
    local ok_ws = { id = "ws-ok", store = ok_store }
    guard.mark_loaded(ok_store, true)
    guard.wire_close_hook(ok_ws, function(id)
      table.insert(closed_ids, id)
    end)
    guard.wire_close_hook(ok_ws, function(id)
      table.insert(closed_ids, "dup:" .. id)
    end)
    ok_store:fire_before_close()
    ok_store:fire_before_close()
    helpers.assert_eq(closed_ids, { "ws-ok" })

    local bad_store = make_fake_store()
    local bad_ws = { id = "ws-bad", store = bad_store }
    guard.mark_corrupt(bad_store, "corrupt")
    guard.wire_close_hook(bad_ws, function(id)
      table.insert(closed_ids, id)
    end)
    bad_store:fire_before_close()
    helpers.assert_eq(closed_ids, { "ws-ok" })
  end
)

suite.test(
  "index_guard flush_all flushes only writable non-corrupt stores and reset cancels pending",
  function()
    local guard = index_guard.new("plans.json")
    local rw_store = make_fake_store()
    local corrupt_store = make_fake_store()
    local ro_store = make_fake_store({ read_only = true })

    guard.mark_loaded(rw_store, true)
    guard.mark_corrupt(corrupt_store, "bad")
    guard.mark_loaded(ro_store, true)

    local hook_fired = false
    guard.wire_close_hook({ id = "ws-rw", store = rw_store }, function()
      hook_fired = true
    end)
    guard.wire_close_hook({ id = "ws-corrupt", store = corrupt_store }, function() end)
    guard.wire_close_hook({ id = "ws-ro", store = ro_store }, function() end)

    guard.flush_all()
    helpers.assert_eq(rw_store.flushed, { "plans.json" })
    helpers.assert_eq(corrupt_store.flushed, {})
    helpers.assert_eq(ro_store.flushed, {})

    guard.reset({ cancel_pending = true })
    helpers.assert_eq(rw_store.cancelled, { "plans.json" })
    helpers.assert_eq(guard.index_state({ id = "ws-rw", store = rw_store }), "unloaded")
    rw_store:fire_before_close()
    helpers.assert_eq(hook_fired, false)
  end
)

suite.test(
  "fs.parse_atomic_tmp_name parses valid atomic temp names and rejects malformed or huge PIDs",
  function()
    local target, pid = fs.parse_atomic_tmp_name("threads.json.tmp.12345-987654321-7")
    helpers.assert_eq(target, "threads.json")
    helpers.assert_eq(pid, 12345)

    local nested_target, nested_pid = fs.parse_atomic_tmp_name("cache.tmp.md.tmp.42-0-1")
    helpers.assert_eq(nested_target, "cache.tmp.md")
    helpers.assert_eq(nested_pid, 42)

    helpers.assert_eq(fs.parse_atomic_tmp_name(nil), nil)
    helpers.assert_eq(fs.parse_atomic_tmp_name("comments.json.tmp"), nil)
    helpers.assert_eq(fs.parse_atomic_tmp_name("threads.json.tmp.0-100-1"), nil)
    helpers.assert_eq(fs.parse_atomic_tmp_name("threads.json.tmp.100-100-0"), nil)
    helpers.assert_eq(fs.parse_atomic_tmp_name("threads.json.tmp.202604160000-999999-9"), nil)
    helpers.assert_eq(
      fs.parse_atomic_tmp_name("threads.json.tmp." .. string.rep("9", 400) .. "-999999-9"),
      nil
    )
  end
)

suite.test("fs.write_file_atomic retries rename on EPERM and EBUSY until success", function()
  with_temp_dir("fs-rename-retry", function(dir)
    local target = dir .. "/data.json"
    for _, retryable in ipairs({ "EPERM", "EBUSY" }) do
      local calls = 0
      local ok, err = fs.write_file_atomic(target, "retry-" .. retryable, false, {
        rename = function(from, to)
          calls = calls + 1
          if calls < 3 then
            return nil, retryable .. ": mock busy handle", retryable
          end
          return uv.fs_rename(from, to)
        end,
      })
      helpers.assert_eq(ok, true, tostring(err))
      helpers.assert_eq(calls, 3)
      helpers.assert_eq(helpers.read_file(target), "retry-" .. retryable)
    end
  end)
end)

suite.test(
  "fs.write_file_atomic stops after three retries, keeps target intact, and removes temp file",
  function()
    with_temp_dir("fs-rename-exhaust", function(dir)
      local target = dir .. "/data.json"
      vim.fn.writefile({ "original" }, target)

      local calls = 0
      local ok, err = fs.write_file_atomic(target, "never-lands", false, {
        rename = function()
          calls = calls + 1
          return nil, "EPERM: mock stuck handle", "EPERM"
        end,
      })

      helpers.assert_eq(ok, false)
      helpers.assert_contains(err, "EPERM")
      helpers.assert_eq(calls, 4)
      helpers.assert_eq(vim.trim(helpers.read_file(target)), "original")
      helpers.assert_eq(#vim.fn.glob(dir .. "/*", true, true), 1)
    end)
  end
)

suite.test(
  "fs.write_file_atomic does not retry non-retryable rename errors and removes temp file",
  function()
    with_temp_dir("fs-rename-once", function(dir)
      local calls = 0
      local ok, err = fs.write_file_atomic(dir .. "/data.json", "x", false, {
        rename = function()
          calls = calls + 1
          return nil, "ENOENT: mock missing source", "ENOENT"
        end,
      })

      helpers.assert_eq(ok, false)
      helpers.assert_contains(err, "ENOENT")
      helpers.assert_eq(calls, 1)
      helpers.assert_eq(#vim.fn.glob(dir .. "/*", true, true), 0)
    end)
  end
)

suite.run()
