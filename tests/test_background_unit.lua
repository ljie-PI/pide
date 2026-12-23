local background = require("pide.background")
local config = require("pide.config")
local helpers = require("tests.helpers")
local logs = require("pide.background.logs")
local process = require("pide.process")
local store = require("pide.background.store")
local supervisor = require("pide.background.supervisor")
local util = require("pide.util")

local uv = vim.uv
local suite = helpers.new_suite("background unit")

local function with_temp_file(content, fn)
  local path = vim.fn.tempname()
  if content ~= nil then
    local f = assert(io.open(path, "wb"))
    f:write(content)
    f:close()
  end
  local ok, err = pcall(fn, path)
  helpers.finalize(ok, err, {
    {
      label = "remove temp file",
      fn = function()
        pcall(uv.fs_unlink, path)
      end,
    },
  })
end

local function make_mock_ws(opts)
  opts = opts or {}
  local writes = {}
  local reads = 0
  local mock_store = {
    read_only = opts.store_read_only == true,
    closed = opts.store_closed == true,
    writes = writes,
    get_read_count = function()
      return reads
    end,
    read_json = function(_, _filename, _default)
      reads = reads + 1
      return opts.read_data, opts.read_err, opts.read_status or "missing"
    end,
    write_json = function(_, filename, value)
      table.insert(writes, { filename = filename, value = vim.deepcopy(value) })
      if opts.write_ok == false then
        return false, opts.write_err or "write failed"
      end
      return true, nil
    end,
    file_status = function(_, _filename)
      return opts.file_status or "missing", opts.file_status_err
    end,
    on_before_close = function()
      return function() end
    end,
    flush = function() end,
  }
  return {
    id = opts.id or "ws-unit",
    name = opts.name or "unit",
    root = opts.root or (util.is_windows() and "C:/pide-unit-ws" or "/pide-unit-ws"),
    read_only = opts.read_only == true,
    store = mock_store,
  }
end

local function with_store_reset(fn)
  store.reset()
  local ok, err = pcall(fn)
  helpers.finalize(ok, err, {
    {
      label = "reset background store",
      fn = store.reset,
    },
  })
end

local function with_supervisor_reset(fn)
  supervisor.reset()
  local ok, err = pcall(fn)
  helpers.finalize(ok, err, {
    {
      label = "reset background supervisor",
      fn = supervisor.reset,
    },
  })
end

suite.test("logs path helpers normalize relative and absolute paths and guard read-only", function()
  local root = util.is_windows() and "C:/pide-unit-ws" or "/pide-unit-ws"
  local outside = util.is_windows() and "D:/pide-other/custom.log" or "/pide-other/custom.log"

  helpers.assert_eq(logs.rel_path("bg-42"), ".pide/background/bg-42.log")
  helpers.assert_eq(
    logs.abs_path(root, ".pide/background/bg-42.log"),
    root .. "/.pide/background/bg-42.log"
  )
  helpers.assert_eq(logs.abs_path(root, outside), outside)
  helpers.assert_eq(logs.abs_path(root, nil), nil)
  helpers.assert_eq(logs.abs_path(root, "   "), nil)

  local rel, abs, err =
    logs.ensure_log_file({ id = "ws-ro", root = root, read_only = true }, "bg-1")
  helpers.assert_eq(rel, nil)
  helpers.assert_eq(abs, nil)
  helpers.assert_eq(err, "read_only")
end)

suite.test("logs.enforce_cap truncates oversized files in-place while preserving tail", function()
  helpers.assert_eq({ logs.enforce_cap(nil, 16) }, { false, 0 })

  with_temp_file("short\n", function(path)
    helpers.assert_eq({ logs.enforce_cap(path, 32) }, { false, 6 })
    helpers.assert_eq(helpers.read_file(path), "short\n")
  end)

  with_temp_file("0123456789abcdefTAIL", function(path)
    local trunc, size, err = logs.enforce_cap(path, 8)
    local st = assert(uv.fs_stat(path))
    helpers.assert_eq(trunc, true)
    helpers.assert_eq(size, 8)
    helpers.assert_eq(err, nil)
    helpers.assert_eq(st.size, 8)
    helpers.assert_eq(helpers.read_file(path), "cdefTAIL")
  end)
end)

suite.test("logs.read_output handles missing or empty files and validates options", function()
  with_temp_file(nil, function(missing_path)
    local res = assert(logs.read_output(missing_path, { offset = 4 }, 64))
    helpers.assert_eq(res, {
      text = "",
      offset = 4,
      next_offset = 4,
      size = 0,
      truncated = false,
    })
  end)

  with_temp_file("", function(empty_path)
    local res = assert(logs.read_output(empty_path, {}, 64))
    helpers.assert_eq(res.text, "")
    helpers.assert_eq(res.size, 0)
    helpers.assert_eq(res.truncated, false)

    local bad_off, off_err = logs.read_output(empty_path, { offset = -1 }, 64)
    helpers.assert_eq(bad_off, nil)
    helpers.assert_contains(off_err, "offset")

    local bad_max, max_err = logs.read_output(empty_path, { max_bytes = 1.5 }, 64)
    helpers.assert_eq(bad_max, nil)
    helpers.assert_contains(max_err, "max_bytes")

    local bad_tail, tail_err = logs.read_output(empty_path, { tail_lines = 0 }, 64)
    helpers.assert_eq(bad_tail, nil)
    helpers.assert_contains(tail_err, "tail_lines")
  end)
end)

suite.test("logs.read_output enforces offset and max_bytes byte-slice boundaries", function()
  with_temp_file("abcdefghijkl", function(path)
    local first = assert(logs.read_output(path, { offset = 0, max_bytes = 5 }, 8))
    helpers.assert_eq(first, {
      text = "abcde",
      offset = 0,
      next_offset = 5,
      size = 12,
      truncated = true,
    })

    local rest = assert(logs.read_output(path, { offset = 5, max_bytes = 10 }, 8))
    helpers.assert_eq(rest, {
      text = "fghijkl",
      offset = 5,
      next_offset = 12,
      size = 12,
      truncated = false,
    })

    local eof = assert(logs.read_output(path, { offset = 12, max_bytes = 5 }, 8))
    helpers.assert_eq(eof, {
      text = "",
      offset = 12,
      next_offset = 12,
      size = 12,
      truncated = false,
    })

    local zero = assert(logs.read_output(path, { offset = 2, max_bytes = 0 }, 8))
    helpers.assert_eq(zero, {
      text = "",
      offset = 2,
      next_offset = 2,
      size = 12,
      truncated = true,
    })
  end)
end)

suite.test("logs.read_output default tail read clamps to cap_bytes", function()
  with_temp_file("0123456789ABCDEF", function(path)
    local capped = assert(logs.read_output(path, {}, 6))
    helpers.assert_eq(capped, {
      text = "ABCDEF",
      offset = 10,
      next_offset = 16,
      size = 16,
      truncated = true,
    })

    local clamped = assert(logs.read_output(path, { max_bytes = 100 }, 6))
    helpers.assert_eq(clamped.text, "ABCDEF")
    helpers.assert_eq(clamped.truncated, true)

    local smaller = assert(logs.read_output(path, { max_bytes = 4 }, 6))
    helpers.assert_eq(smaller, {
      text = "CDEF",
      offset = 12,
      next_offset = 16,
      size = 16,
      truncated = true,
    })
  end)
end)

suite.test("logs.read_output tail_lines slices trailing LF and CRLF lines", function()
  with_temp_file("line1\nline2\nline3\nline4\n", function(path)
    local tail2 = assert(logs.read_output(path, { tail_lines = 2 }, 128))
    helpers.assert_eq(tail2.text, "line3\nline4\n")
    helpers.assert_eq(tail2.truncated, true)

    local all4 = assert(logs.read_output(path, { tail_lines = 4 }, 128))
    helpers.assert_eq(all4.text, "line1\nline2\nline3\nline4\n")
    helpers.assert_eq(all4.truncated, false)
  end)

  with_temp_file("c1\r\nc2\r\nc3\r\n", function(path)
    local crlf_tail = assert(logs.read_output(path, { tail_lines = 2 }, 128))
    assert(not crlf_tail.text:find("c1", 1, true))
    helpers.assert_contains(crlf_tail.text, "c2")
    helpers.assert_contains(crlf_tail.text, "c3")
    helpers.assert_eq(crlf_tail.truncated, true)
  end)

  with_temp_file("a\nb\nc", function(path)
    local no_nl = assert(logs.read_output(path, { tail_lines = 2 }, 128))
    helpers.assert_eq(no_nl.text, "b\nc")
    helpers.assert_eq(no_nl.truncated, true)
  end)
end)

suite.test("logs.summarize_tail returns nil for blank files and trims bounded tail", function()
  with_temp_file(nil, function(missing_path)
    helpers.assert_eq(logs.summarize_tail(missing_path, 64, 2), nil)
  end)

  with_temp_file("  \n\t\n", function(blank_path)
    helpers.assert_eq(logs.summarize_tail(blank_path, 64, 2), nil)
  end)

  with_temp_file("l1\nl2\nl3\nl4\n", function(path)
    helpers.assert_eq(logs.summarize_tail(path, 64, 2), "l3\nl4")
  end)
end)

suite.test("store.serialize_task and normalize_task round-trip fields and defaults", function()
  local ws = make_mock_ws({ id = "ws-rt" })
  local serialized = store.serialize_task({
    task_id = "bg-1",
    ws_id = ws.id,
    workspace_root = ws.root,
    parent_thread_id = "th-parent",
    thread_id = "th-ignored",
    command = { "echo", 123, "ok" },
    cwd = ws.root,
    reason = "unit check",
    status = "completed",
    pid = 4242,
    pgid = 4242,
    host = "dev-box",
    start_token = "tok:1",
    exit_code = 0,
    log_path = ".pide/background/bg-1.log",
    log_cap_bytes = 512,
    log_truncated = true,
    started_at = 100,
    ended_at = 105,
    dedupe_key = "dk-1",
    recovered = false,
  })
  helpers.assert_eq(serialized.command, { "echo", "ok" })
  helpers.assert_eq(serialized.thread_id, "th-parent")
  helpers.assert_eq(serialized.parent_thread_id, "th-parent")

  local restored = assert(store.normalize_task(ws, serialized))
  helpers.assert_eq(restored, serialized)

  local defaulted = assert(store.normalize_task(ws, {}, "bg-fallback"))
  helpers.assert_eq(defaulted.task_id, "bg-fallback")
  helpers.assert_eq(defaulted.cwd, ws.root)
  helpers.assert_eq(defaulted.log_path, ".pide/background/bg-fallback.log")
  helpers.assert_eq(defaulted.status, "exited")
  helpers.assert_eq(store.normalize_task(ws, nil, "bg-x"), nil)
  helpers.assert_eq(store.normalize_task(ws, {}), nil)
end)

suite.test("store.normalize_task sanitizes invalid identity and metadata field types", function()
  local ws = make_mock_ws()
  local normalized = assert(store.normalize_task(ws, {
    task_id = "bg-ident",
    thread_id = "th-only",
    pid = "1234",
    pgid = false,
    host = "",
    start_token = 99,
    exit_code = "0",
    signal = "9",
    log_cap_bytes = "512",
    started_at = "bad",
    ended_at = "bad",
    dedupe_key = "",
  }))

  helpers.assert_eq(normalized.parent_thread_id, "th-only")
  helpers.assert_eq(normalized.thread_id, "th-only")
  helpers.assert_eq(normalized.pid, nil)
  helpers.assert_eq(normalized.pgid, nil)
  helpers.assert_eq(normalized.host, nil)
  helpers.assert_eq(normalized.start_token, nil)
  helpers.assert_eq(normalized.exit_code, nil)
  helpers.assert_eq(normalized.signal, nil)
  helpers.assert_eq(normalized.log_cap_bytes, nil)
  helpers.assert_eq(normalized.started_at, 0)
  helpers.assert_eq(normalized.ended_at, nil)
  helpers.assert_eq(normalized.dedupe_key, nil)
end)

suite.test("store.load_workspace validates schema version and sorts loaded tasks", function()
  with_store_reset(function()
    local missing_ws = make_mock_ws({ read_status = "missing" })
    local empty, empty_err = store.load_workspace(missing_ws)
    helpers.assert_eq(empty, {})
    helpers.assert_eq(empty_err, nil)
    helpers.assert_eq(store.index_state(missing_ws), "empty")

    local valid_ws = make_mock_ws({
      read_status = "ok",
      read_data = {
        version = 1,
        tasks = {
          ["bg-b"] = { task_id = "bg-b", started_at = 20, status = "completed" },
          ["bg-a2"] = { task_id = "bg-a2", started_at = 10, status = "completed" },
          ["bg-a1"] = { task_id = "bg-a1", started_at = 10, status = "failed" },
        },
      },
    })
    local loaded, load_err = store.load_workspace(valid_ws)
    helpers.assert_eq(load_err, nil)
    helpers.assert_eq(store.index_state(valid_ws), "loaded")
    helpers.assert_eq(
      vim.tbl_map(function(t)
        return t.task_id
      end, loaded),
      { "bg-a1", "bg-a2", "bg-b" }
    )

    local bad_ver_ws = make_mock_ws({
      read_status = "ok",
      read_data = { version = 2, tasks = vim.empty_dict() },
    })
    local bad_res, bad_err = store.load_workspace(bad_ver_ws)
    helpers.assert_eq(bad_res, nil)
    helpers.assert_contains(bad_err, "unsupported background.json version: 2")
    helpers.assert_eq(store.index_state(bad_ver_ws), "corrupt")
  end)
end)

suite.test("store.load_workspace rejects malformed payloads and duplicate task IDs", function()
  with_store_reset(function()
    local bad_root = make_mock_ws({ read_status = "ok", read_data = { "not-an-object" } })
    local r1, e1 = store.load_workspace(bad_root)
    helpers.assert_eq(r1, nil)
    helpers.assert_contains(e1, "root must be a JSON object")

    local bad_tasks =
      make_mock_ws({ read_status = "ok", read_data = { version = 1, tasks = { "arr" } } })
    local r2, e2 = store.load_workspace(bad_tasks)
    helpers.assert_eq(r2, nil)
    helpers.assert_contains(e2, "tasks must be a JSON object")

    local bad_entry = make_mock_ws({
      read_status = "ok",
      read_data = { version = 1, tasks = { ["bg-1"] = "invalid" } },
    })
    local r3, e3 = store.load_workspace(bad_entry)
    helpers.assert_eq(r3, nil)
    helpers.assert_contains(e3, "must be a JSON object")

    local dup_ws = make_mock_ws({
      read_status = "ok",
      read_data = {
        version = 1,
        tasks = {
          first = { task_id = "dup-id" },
          second = { task_id = "dup-id" },
        },
      },
    })
    local r4, e4 = store.load_workspace(dup_ws)
    helpers.assert_eq(r4, nil)
    helpers.assert_contains(e4, "duplicate task_id")
  end)
end)

suite.test("store.save_workspace protects corrupt or unloaded background.json", function()
  with_store_reset(function()
    local corrupt_ws = make_mock_ws({ read_err = "json decode error" })
    local _, load_err = store.load_workspace(corrupt_ws)
    helpers.assert_eq(load_err, "json decode error")

    local ok_corrupt, corrupt_err = store.save_workspace(corrupt_ws, {})
    helpers.assert_eq(ok_corrupt, false)
    helpers.assert_eq(corrupt_err, "json decode error")
    helpers.assert_eq(#corrupt_ws.store.writes, 0)

    local unloaded_ws = make_mock_ws({ file_status = "ok" })
    local ok_unloaded, unloaded_err = store.save_workspace(unloaded_ws, {})
    helpers.assert_eq(ok_unloaded, false)
    helpers.assert_contains(unloaded_err, "refusing to overwrite unloaded background.json")
    helpers.assert_eq(#unloaded_ws.store.writes, 0)

    local fresh_ws = make_mock_ws({ file_status = "missing" })
    local ok_fresh, fresh_err = store.save_workspace(fresh_ws, {})
    helpers.assert_eq(ok_fresh, true)
    helpers.assert_eq(fresh_err, nil)
    helpers.assert_eq(#fresh_ws.store.writes, 1)
    helpers.assert_eq(fresh_ws.store.writes[1].value.version, store.SCHEMA_VERSION)
  end)
end)

suite.test("store rejects writes for nil, read-only, and closed workspaces", function()
  with_store_reset(function()
    local ok_nil, err_nil = store.check_writable(nil)
    helpers.assert_eq(ok_nil, false)
    helpers.assert_eq(err_nil, "read_only")

    local ro_ws = make_mock_ws({ read_only = true })
    local ok_ro, err_ro = store.save_workspace(ro_ws, {})
    helpers.assert_eq(ok_ro, false)
    helpers.assert_eq(err_ro, "read_only")
    helpers.assert_eq(#ro_ws.store.writes, 0)

    local ro_store_ws = make_mock_ws({ store_read_only = true })
    local ok_sro, err_sro = store.save_workspace(ro_store_ws, {})
    helpers.assert_eq(ok_sro, false)
    helpers.assert_eq(err_sro, "read_only")
    helpers.assert_eq(#ro_store_ws.store.writes, 0)

    local closed_ws = make_mock_ws({ store_closed = true })
    local ok_closed, err_closed = store.save_workspace(closed_ws, {})
    helpers.assert_eq(ok_closed, false)
    helpers.assert_eq(err_closed, "read_only")
    helpers.assert_eq(#closed_ws.store.writes, 0)
  end)
end)

suite.test("supervisor.format_leave_notice formats active tasks for host platform", function()
  helpers.assert_eq(supervisor.format_leave_notice({}), nil)

  local notice = assert(supervisor.format_leave_notice({
    {
      task_id = "bg-1",
      command = { "python3", "serve.py" },
      status = "running",
      ws_id = "ws-a",
      reason = "dev server",
      log_path = ".pide/background/bg-1.log",
    },
    {
      task_id = "bg-2",
      command = {},
      status = "detached_running",
      ws_id = "ws-b",
      reason = "watcher",
      log_path = ".pide/background/bg-2.log",
    },
  }))

  helpers.assert_match(notice, "2 active background command%(s%)")
  helpers.assert_contains(notice, "bg-1")
  helpers.assert_contains(notice, "command=python3 serve.py")
  helpers.assert_contains(notice, "command=(none)")
  helpers.assert_contains(notice, "workspace=ws-a")
  helpers.assert_contains(notice, "log=.pide/background/bg-1.log")
  if util.is_windows() then
    helpers.assert_contains(notice, "Job Object")
    helpers.assert_contains(notice, "exited")
  else
    helpers.assert_contains(notice, "detached on POSIX")
    helpers.assert_contains(notice, "detached_running")
  end
end)

suite.test("supervisor.setup merges defaults and returns isolated copy", function()
  with_supervisor_reset(function()
    local expected_default = config.get().background.log_cap_bytes
    local defaults = supervisor.setup()
    helpers.assert_eq(defaults.log_cap_bytes, expected_default)

    local overridden = supervisor.setup({ log_cap_bytes = 2048 })
    helpers.assert_eq(overridden.log_cap_bytes, 2048)

    overridden.log_cap_bytes = 1
    helpers.assert_eq(config.get().background.log_cap_bytes, expected_default)
    helpers.assert_eq(background.setup().log_cap_bytes, expected_default)
  end)
end)

suite.test("supervisor pure guards reject invalid inputs without workspace spawns", function()
  with_supervisor_reset(function()
    local bad_start, start_err = supervisor.start(nil)
    helpers.assert_eq(bad_start, nil)
    helpers.assert_eq(start_err, "opts must be a table")

    helpers.assert_eq(supervisor.get(nil), nil)
    helpers.assert_eq(supervisor.get("missing"), nil)

    local out, out_err = supervisor.output("missing")
    helpers.assert_eq(out, nil)
    helpers.assert_contains(out_err, "unknown task")

    local stopped, stop_err = supervisor.stop("missing")
    helpers.assert_eq(stopped, false)
    helpers.assert_contains(stop_err, "unknown task")

    local restored, rest_err = supervisor.restore_workspace(nil)
    helpers.assert_eq(restored, {})
    helpers.assert_eq(rest_err, "invalid workspace")
    helpers.assert_eq(supervisor.stop_all(), 0)
  end)
end)

suite.test("supervisor.restore_workspace caches terminal tasks and corrupt errors", function()
  with_supervisor_reset(function()
    local ws = make_mock_ws({
      read_status = "ok",
      read_data = {
        version = 1,
        tasks = {
          ["bg-done"] = {
            task_id = "bg-done",
            status = "completed",
            exit_code = 0,
            reason = "cached terminal",
            started_at = 5,
          },
        },
      },
    })
    local first, err1 = supervisor.restore_workspace(ws)
    helpers.assert_eq(err1, nil)
    helpers.assert_eq(#first, 1)
    helpers.assert_eq(first[1].task_id, "bg-done")

    local second, err2 = supervisor.restore_workspace(ws)
    helpers.assert_eq(err2, nil)
    helpers.assert_eq(#second, 1)
    helpers.assert_eq(ws.store.get_read_count(), 1)

    local corrupt_ws = make_mock_ws({ id = "ws-bad", read_err = "corrupt disk" })
    local _, c_err1 = supervisor.restore_workspace(corrupt_ws)
    local _, c_err2 = supervisor.restore_workspace(corrupt_ws)
    helpers.assert_eq(c_err1, "corrupt disk")
    helpers.assert_eq(c_err2, "corrupt disk")
    helpers.assert_eq(corrupt_ws.store.get_read_count(), 1)
  end)
end)

suite.test("process.is_process_identity_alive rejects invalid pid and host early", function()
  local a_nil, r_nil = process.is_process_identity_alive(nil)
  helpers.assert_eq(a_nil, false)
  helpers.assert_eq(r_nil, "invalid_pid")

  local a_zero, r_zero = process.is_process_identity_alive({ pid = 0 })
  helpers.assert_eq(a_zero, false)
  helpers.assert_eq(r_zero, "invalid_pid")

  local a_no_host, r_no_host = process.is_process_identity_alive({ pid = 123 })
  helpers.assert_eq(a_no_host, nil)
  helpers.assert_eq(r_no_host, "missing_host")

  local a_bad_host, r_bad_host = process.is_process_identity_alive({
    pid = 123,
    host = "other-host.invalid",
  })
  helpers.assert_eq(a_bad_host, nil)
  helpers.assert_eq(r_bad_host, "host_mismatch")
end)

suite.run()
