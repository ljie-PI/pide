local buffers = require("pide.ui.buffers")
local citations = require("pide.ui.citations")
local composer_context = require("pide.ui.composer_context")
local composer_refs = require("pide.thread.composer_refs")
local send_keys = require("pide.ui.send_keys")
local tab_session = require("pide.ui.tab_session")
local thread = require("pide.thread")
local transcript_format = require("pide.thread.transcript_format")
local util = require("pide.util")
local views = require("pide.ui.views")
local workspace = require("pide.workspace")

local uv = vim.uv
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local suite = helpers.new_suite("thread_view_unit")

local function with_stubbed_workspace(fake_ws, fn)
  local orig_get = workspace.get
  local ok, err = pcall(function()
    workspace.get = function(ws_id)
      if ws_id == fake_ws.id then
        return fake_ws
      end
      return orig_get(ws_id)
    end
    fn()
  end)
  helpers.finalize(ok, err, {
    {
      label = "restore workspace.get",
      fn = function()
        workspace.get = orig_get
      end,
    },
  })
end

local function with_stubbed_thread_ui(stub_threads, fn)
  local orig_cwd = vim.fn.getcwd()
  local orig = {
    get = thread.get,
    list = thread.list,
    on_event = thread.on_event,
    update_draft = thread.update_draft,
    set_viewed = thread.set_viewed,
    pi_subagents_status = thread.pi_subagents_status,
    user_queue_count = thread.user_queue_count,
  }
  local ok, err = pcall(function()
    thread.get = function(id)
      return stub_threads[id]
    end
    thread.list = function(ws_id)
      local out = {}
      for _, th in pairs(stub_threads) do
        if not ws_id or th.ws_id == ws_id then
          table.insert(out, th)
        end
      end
      table.sort(out, function(a, b)
        return a.id < b.id
      end)
      return out
    end
    thread.on_event = function()
      return function() end
    end
    thread.update_draft = function(id, text)
      if stub_threads[id] then
        stub_threads[id].composer_draft = text
      end
    end
    thread.set_viewed = function() end
    thread.pi_subagents_status = function(id)
      local th = stub_threads[id]
      return { enabled = th and th._pi_subagents == true or false, sources = {} }
    end
    thread.user_queue_count = function(id)
      local th = stub_threads[id]
      return th and th._q_count or 0
    end
    fn()
  end)
  helpers.finalize(ok, err, {
    {
      label = "reset views and buffers",
      fn = function()
        views.reset()
        buffers.reset()
      end,
    },
    {
      label = "restore thread stubs",
      fn = function()
        for k, v in pairs(orig) do
          thread[k] = v
        end
      end,
    },
    {
      label = "cleanup nvim",
      fn = function()
        helpers.cleanup_nvim(orig_cwd)
      end,
    },
  })
end

local function eval_winbar(win)
  return vim.api.nvim_eval_statusline(
    vim.wo[win].winbar,
    { winid = win, use_winbar = true, highlights = true }
  )
end

local function hl_slice(eval, group)
  for i, hl in ipairs(eval.highlights or {}) do
    if hl.group == group then
      local next_hl = eval.highlights[i + 1]
      local finish = next_hl and next_hl.start or #eval.str
      return eval.str:sub(hl.start + 1, finish)
    end
  end
  return nil
end

suite.test("transcript_format renders tool evidence details, errors, and bash exit code", function()
  local joined = table.concat(
    transcript_format.render_thread_lines({
      messages = {
        {
          role = "toolResult",
          tool_name = "edit",
          is_error = true,
          text = "patch failed",
          details = {
            files = { { status = "M", path = "app.lua" } },
            file_status = "dirty",
            diff_summary = "1 file changed, 2 insertions(+)",
            diff = "+local x = 1",
          },
        },
        {
          role = "bashExecution",
          command = "lua test.lua",
          exit_code = 1,
          output = "assertion failed",
        },
      },
    }),
    "\n"
  )
  helpers.assert_contains(joined, "#### Tool `edit` (error)")
  helpers.assert_contains(joined, "- `M app.lua`")
  helpers.assert_contains(joined, "File status: dirty")
  helpers.assert_contains(joined, "1 file changed, 2 insertions(+)")
  helpers.assert_contains(joined, "```diff\n+local x = 1\n```")
  helpers.assert_contains(joined, "#### Command `$ lua test.lua` (exit 1)")
  helpers.assert_contains(joined, "assertion failed")
end)

suite.test("transcript_format renders inline and normalized images without raw base64", function()
  local raw_b64 = vim.base64.encode("SECRET_RAW_BASE64_PAYLOAD_1234567890")
  local joined = table.concat(
    transcript_format.render_thread_lines({
      messages = {
        {
          role = "user",
          content = {
            { type = "text", text = "check screenshot" },
            { type = "image", data = raw_b64, mimeType = "image/png", name = "bug.png" },
          },
        },
        {
          role = "user",
          text = "normalized entry",
          images = { { mime_type = "image/webp" } },
        },
        {
          role = "toolResult",
          tool_name = "read",
          content = { { type = "image", data = raw_b64, mimeType = "image/jpeg" } },
        },
      },
    }),
    "\n"
  )
  helpers.assert_contains(joined, "[image: image/png / bug.png]")
  helpers.assert_contains(joined, "[image: image/webp]")
  helpers.assert_contains(joined, "[image: image/jpeg]")
  assert(not joined:find(raw_b64, 1, true), "transcript must never render raw base64")
  helpers.assert_eq(
    transcript_format.summarize_tool_result({
      content = { { type = "image", data = raw_b64, mimeType = "image/gif" } },
    }),
    "[image: image/gif]"
  )
end)

suite.test("transcript_format marks external delegation tools in live and final lines", function()
  local live = transcript_format.format_live_tools({
    { name = "subagent", args = { task = "scan" }, running = true },
    { name = "read", args = { path = "app.lua" }, running = false, summary = "ok" },
  })
  helpers.assert_contains(live[1], "[external delegation]")
  assert(not live[2]:find("[external delegation]", 1, true))

  local asst = table.concat(
    transcript_format.format_message({
      role = "assistant",
      text = "delegated",
      tool_calls = { { name = "subagent", arguments = { task = "scan" } } },
    }),
    "\n"
  )
  local tool_res = table.concat(
    transcript_format.format_message({
      role = "toolResult",
      tool_name = "subagent",
      text = "done",
    }),
    "\n"
  )
  helpers.assert_contains(asst, "- tool `subagent` [external delegation]")
  helpers.assert_contains(tool_res, "#### Tool `subagent` [external delegation]")
end)

suite.test("transcript_format renders detailed plan metadata and handoff visibility", function()
  local lines, meta = transcript_format.format_plan_lines({
    revision = 3,
    goal = "Ship split",
    items = {
      {
        id = "p1",
        title = "Audit",
        status = "delegated",
        blocked_by = { "p0" },
        run_id = "r1",
        thread_id = "t1",
      },
    },
  }, { detailed = true, title = "Alpha" })
  local joined = table.concat(lines, "\n")
  helpers.assert_contains(joined, "## Plan · Alpha [rev=3]")
  helpers.assert_contains(joined, "[blocked_by: p0]")
  helpers.assert_contains(joined, "[run:r1 · thread:t1]")
  helpers.assert_eq(meta.rows_by_line[meta.row_by_id.p1].id, "p1")

  local rendered = table.concat(
    transcript_format.render_thread_lines({
      id = "t1",
      recovery_notice = "Recovered session",
      handoff_context = "prior summary",
      handoff_injected = false,
      messages = {},
    }),
    "\n"
  )
  helpers.assert_contains(rendered, "> Recovered session")
  helpers.assert_contains(rendered, "## Handoff Context")

  local injected = table.concat(
    transcript_format.render_thread_lines({
      id = "t1",
      title = "EmptyTitle",
      handoff_context = "hidden",
      handoff_injected = true,
      messages = {},
    }),
    "\n"
  )
  assert(not injected:find("## Handoff Context", 1, true))
  helpers.assert_contains(injected, "# EmptyTitle")
end)

suite.test("composer_refs.truncate_utf8_bytes preserves multibyte codepoint boundaries", function()
  local s, cut = composer_refs.truncate_utf8_bytes("abc", 3)
  helpers.assert_eq(s, "abc")
  helpers.assert_eq(cut, false)

  local s2, cut2 = composer_refs.truncate_utf8_bytes("aé", 2)
  helpers.assert_eq(s2, "a")
  helpers.assert_eq(cut2, true)

  local s3, cut3 = composer_refs.truncate_utf8_bytes("中文字", 5)
  helpers.assert_eq(s3, "中")
  helpers.assert_eq(cut3, true)

  local s4, cut4 = composer_refs.truncate_utf8_bytes("🚀x", 3)
  helpers.assert_eq(s4, "")
  helpers.assert_eq(cut4, true)

  local s5, cut5 = composer_refs.truncate_utf8_bytes("🚀x", 4)
  helpers.assert_eq(s5, "🚀")
  helpers.assert_eq(cut5, true)

  local s0, cut0 = composer_refs.truncate_utf8_bytes("hi", 0)
  helpers.assert_eq(s0, "")
  helpers.assert_eq(cut0, true)
end)

suite.test("composer_refs formats bytes, excludes .git/.pide, and clones/dedups refs", function()
  helpers.assert_eq(composer_refs.format_bytes(512), "512 B")
  helpers.assert_eq(composer_refs.format_bytes(4096), "4.0 KiB")
  helpers.assert_eq(composer_refs.is_excluded_workspace_path(".git/HEAD"), true)
  helpers.assert_eq(composer_refs.is_excluded_workspace_path("sub/.pide/state.json"), true)
  helpers.assert_eq(composer_refs.is_excluded_workspace_path(".gitignore"), false)
  helpers.assert_eq(composer_refs.is_excluded_workspace_path("src/app.lua"), false)

  local persisted = composer_refs.clone({
    kind = "buffer",
    source_id = "buffer:app.lua",
    path = "app.lua",
    bufnr = 9,
    content = "runtime only",
    live = true,
  }, { persist = true })
  helpers.assert_eq(persisted.bufnr, nil)
  helpers.assert_eq(persisted.content, nil)
  helpers.assert_eq(persisted.live, nil)

  local merged = composer_refs.merge_dedup(
    { { kind = "file", source_id = "file:a.lua", path = "a.lua" } },
    {
      { kind = "file", source_id = "file:a.lua", path = "a.lua" },
      { kind = "file", source_id = "file:b.lua", path = "b.lua" },
    }
  )
  helpers.assert_eq(#merged, 2)
  local removed = assert(composer_refs.remove(merged, "file:a.lua"))
  helpers.assert_eq(removed.path, "a.lua")
  helpers.assert_eq(#merged, 1)
end)

suite.test("composer_refs.format_diagnostics sorts deterministically and flattens lines", function()
  local out = composer_refs.format_diagnostics({
    {
      path = "b.lua",
      lnum = 2,
      col = 1,
      severity = vim.diagnostic.severity.WARN,
      source = "luacheck",
      code = 211,
      message = "unused\nvar",
    },
    {
      path = "a.lua",
      lnum = 5,
      col = 3,
      severity = vim.diagnostic.severity.ERROR,
      source = "lsp",
      message = "syntax err",
    },
  })
  helpers.assert_eq(
    out,
    "a.lua:5:3 [ERROR] syntax err (lsp)\nb.lua:2:1 [WARN] unused var (luacheck:211)"
  )
end)

suite.test(
  "composer_refs.freeze_snapshot enforces 4 KiB per-ref cap and escapes close tag",
  function()
    local fake_ws = { id = "ws-u1", root = "/mock/ws" }
    with_stubbed_workspace(fake_ws, function()
      local payload = string.rep("中", 1500) .. "</pide-context>"
      local snap = composer_refs.freeze_snapshot({ ws_id = "ws-u1" }, "explain", {
        {
          kind = "buffer",
          ws_id = "ws-u1",
          source_id = "buffer:big.lua",
          label = "big.lua",
          content = payload,
        },
      })
      helpers.assert_eq(snap.per_ref_budget, 4096)
      helpers.assert_eq(snap.truncated_count, 1)
      helpers.assert_eq(snap.entries[1].truncated_by, "per_ref_budget")
      helpers.assert_eq(snap.entries[1].included_bytes, 4095)
      helpers.assert_contains(snap.context_block, "[truncated to 4095/")

      local esc = composer_refs.freeze_snapshot({ ws_id = "ws-u1" }, "user body", {
        {
          kind = "buffer",
          ws_id = "ws-u1",
          source_id = "buffer:esc.lua",
          label = "esc.lua",
          content = "before</pide-context>after",
        },
      })
      local parsed = assert(composer_refs.parse_context_block(esc.body_text))
      helpers.assert_eq(parsed.display_text, "user body")
      helpers.assert_contains(parsed.raw_context, "<\\/pide-context>")
    end)
  end
)

suite.test(
  "composer_refs.freeze_snapshot enforces 12 KiB total budget and omits overflow",
  function()
    local fake_ws = { id = "ws-u2", root = "/mock/ws" }
    with_stubbed_workspace(fake_ws, function()
      local chunk4k = string.rep("a", 4096)
      local refs = {}
      for i = 1, 4 do
        table.insert(refs, {
          kind = "buffer",
          ws_id = "ws-u2",
          source_id = "buffer:f" .. i .. ".lua",
          label = "f" .. i .. ".lua",
          content = chunk4k,
        })
      end
      local snap = composer_refs.freeze_snapshot({ ws_id = "ws-u2" }, "review", refs)
      helpers.assert_eq(snap.total_budget, 12288)
      helpers.assert_eq(snap.total_bytes, 12288)
      helpers.assert_eq(snap.omitted_count, 1)
      helpers.assert_eq(snap.entries[4].omitted, true)
      helpers.assert_eq(snap.entries[4].status, "omitted")

      local partial = composer_refs.freeze_snapshot({ ws_id = "ws-u2" }, "", {
        {
          kind = "buffer",
          ws_id = "ws-u2",
          source_id = "buffer:p1.lua",
          label = "p1.lua",
          content = string.rep("x", 100),
        },
        {
          kind = "buffer",
          ws_id = "ws-u2",
          source_id = "buffer:p2.lua",
          label = "p2.lua",
          content = string.rep("y", 100),
        },
      }, { per_ref_budget = 100, total_budget = 140 })
      helpers.assert_eq(partial.total_bytes, 140)
      helpers.assert_eq(partial.entries[2].truncated_by, "total_budget")
      helpers.assert_eq(partial.entries[2].included_bytes, 40)
    end)
  end
)

suite.test("composer_refs.freeze_snapshot tracks changed, stale, and invalid ref status", function()
  local fake_ws = { id = "ws-u3", root = "/mock/ws" }
  with_stubbed_workspace(fake_ws, function()
    local snap = composer_refs.freeze_snapshot({ ws_id = "ws-u3" }, "check", {
      {
        kind = "buffer",
        ws_id = "ws-u3",
        source_id = "buffer:chg.lua",
        label = "chg.lua",
        content = "new text",
        selected_hash = "old-hash",
      },
      {
        kind = "diagnostics",
        ws_id = "ws-u3",
        source_id = "diagnostics:workspace",
        label = "workspace diagnostics",
        content = "",
      },
      {
        kind = "buffer",
        ws_id = "ws-other",
        source_id = "buffer:foreign.lua",
        label = "foreign.lua",
        content = "secret",
      },
    })
    helpers.assert_eq(snap.changed_count, 1)
    helpers.assert_eq(snap.stale_count, 1)
    helpers.assert_eq(snap.invalid_count, 1)
    helpers.assert_eq(snap.entries[1].status, "changed")
    helpers.assert_eq(snap.entries[2].status, "stale")
    helpers.assert_eq(snap.entries[3].status, "invalid")
    helpers.assert_contains(snap.summary, "changed")
    helpers.assert_contains(snap.summary, "stale:")
    helpers.assert_contains(snap.summary, "invalid:")
  end)
end)

suite.test("send_keys resolves defaults, overrides, hints, and :PideSend args", function()
  local defaults = assert(send_keys.resolve({}))
  helpers.assert_eq(defaults.send_key, "<C-CR>")
  helpers.assert_eq(defaults.fallback_key, "<C-x><CR>")
  helpers.assert_eq(send_keys.format_hint(defaults), "<C-CR> / <C-x><CR> / :PideSend")

  local custom = assert(send_keys.resolve({
    send_key = "<D-CR>",
    composer_send_fallback = false,
  }))
  helpers.assert_eq(custom.send_key, "<D-CR>")
  helpers.assert_eq(custom.fallback_key, nil)
  helpers.assert_eq(send_keys.format_hint(custom), "<D-CR> / :PideSend")

  local bad, err = send_keys.resolve({ send_key = "" })
  helpers.assert_eq(bad, nil)
  helpers.assert_contains(err, "invalid")

  local p1 = send_keys.parse_command_args("--steer focus on tests", false)
  helpers.assert_eq(p1, { mode = "steer", text = "focus on tests" })
  local p2 = send_keys.parse_command_args("urgent fix", true)
  helpers.assert_eq(p2, { mode = "interrupt", text = "urgent fix" })
  local p3 = send_keys.parse_command_args("--steerable prompt", false)
  helpers.assert_eq(p3, { mode = "default", text = "--steerable prompt" })
end)

suite.test("send_keys.bind_composer binds send and fallback maps on scratch buffer", function()
  local buf = vim.api.nvim_create_buf(false, true)
  local ok, err = pcall(function()
    local eff = send_keys.bind_composer(buf, { send_key = "<M-CR>" }, function() end)
    helpers.assert_eq(eff.send_key, "<M-CR>")
    helpers.assert_eq(eff.fallback_key, "<C-x><CR>")
    local maps_n = vim.api.nvim_buf_get_keymap(buf, "n")
    local maps_i = vim.api.nvim_buf_get_keymap(buf, "i")
    helpers.assert_eq(#maps_n, 2)
    helpers.assert_eq(#maps_i, 2)
  end)
  helpers.finalize(ok, err, {
    {
      label = "delete scratch buffer",
      fn = function()
        if vim.api.nvim_buf_is_valid(buf) then
          vim.api.nvim_buf_delete(buf, { force = true })
        end
      end,
    },
  })
end)

suite.test(
  "citations.extract selects citation under cursor column or falls back to first",
  function()
    local line = "see src/a.lua:12:4 and lib/b.lua:7"
    local p1, l1, c1 = citations.extract(line, 5, nil)
    helpers.assert_eq(p1, "src/a.lua")
    helpers.assert_eq(l1, 12)
    helpers.assert_eq(c1, 4)

    local p2, l2, c2 = citations.extract(line, 25, nil)
    helpers.assert_eq(p2, "lib/b.lua")
    helpers.assert_eq(l2, 7)
    helpers.assert_eq(c2, nil)

    local pf, lf = citations.extract(line, 0, nil)
    helpers.assert_eq(pf, "src/a.lua")
    helpers.assert_eq(lf, 12)

    local pn, ln = citations.extract("", 0, nil)
    helpers.assert_eq(pn, nil)
    helpers.assert_eq(ln, nil)
  end
)

suite.test("tab_session builds, parses pide:// URIs, and prunes invalid tabs", function()
  helpers.assert_eq(tab_session.thread_uri("t1"), "pide://thread/t1")
  helpers.assert_eq(tab_session.composer_uri("t1"), "pide://composer/t1")
  helpers.assert_eq(tab_session.make_uri("plan"), "pide://plan")
  helpers.assert_eq(tab_session.parse_uri("pide://thread/t1"), { kind = "thread", id = "t1" })
  helpers.assert_eq(tab_session.parse_uri("pide://plan"), { kind = "plan", id = nil })
  helpers.assert_eq(tab_session.parse_uri("file:///tmp/a.lua"), nil)

  local cur_tab = vim.api.nvim_get_current_tabpage()
  local map = { [cur_tab] = "live", [999999] = "stale" }
  local pruned = {}
  tab_session.prune_invalid_tabs(map, function(tab, val)
    pruned[tab] = val
  end)
  helpers.assert_eq(map[cur_tab], "live")
  helpers.assert_eq(map[999999], nil)
  helpers.assert_eq(pruned[999999], "stale")
end)

local function with_temp_dirs(suffixes, fn)
  local base = vim.fn.tempname()
  local mode = tonumber("755", 8)
  local dirs = {}
  local real_dirs = {}
  local ok, err = pcall(function()
    for _, suffix in ipairs(suffixes) do
      local d = base .. "-" .. suffix
      assert(uv.fs_mkdir(d, mode))
      table.insert(dirs, d)
      table.insert(real_dirs, util.normalize_path(uv.fs_realpath(d) or d))
    end
    fn(unpack(real_dirs))
  end)
  helpers.finalize(ok, err, {
    {
      label = "remove temp dirs",
      fn = function()
        for _, d in ipairs(dirs) do
          helpers.rm_rf(d)
        end
      end,
    },
  })
end

suite.test("composer_context.collect_normal_buffers filters scratch and outside buffers", function()
  with_temp_dirs({ "ws", "out" }, function(ws_root, out_root)
    local bufs = {}
    local ok, err = pcall(function()
      local b_in = vim.api.nvim_create_buf(true, false)
      table.insert(bufs, b_in)
      vim.api.nvim_buf_set_name(b_in, ws_root .. "/app.lua")
      vim.api.nvim_buf_set_lines(b_in, 0, -1, false, { "local dirty = true" })

      local b_out = vim.api.nvim_create_buf(true, false)
      table.insert(bufs, b_out)
      vim.api.nvim_buf_set_name(b_out, out_root .. "/foreign.lua")

      local b_scratch = vim.api.nvim_create_buf(true, true)
      table.insert(bufs, b_scratch)

      local found = composer_context.collect_normal_buffers({ id = "ws-buf", root = ws_root })
      local app_entry = nil
      for _, item in ipairs(found) do
        assert(item.bufnr ~= b_scratch)
        assert(item.bufnr ~= b_out)
        if item.bufnr == b_in then
          app_entry = item
        end
      end
      assert(app_entry ~= nil, "in-workspace buffer must be included")
      helpers.assert_eq(app_entry.path, "app.lua")
      helpers.assert_eq(app_entry.modified, true)
    end)
    helpers.finalize(ok, err, {
      {
        label = "delete temp buffers",
        fn = function()
          for _, b in ipairs(bufs) do
            if vim.api.nvim_buf_is_valid(b) then
              vim.api.nvim_buf_delete(b, { force = true })
            end
          end
        end,
      },
    })
  end)
end)

suite.test("composer_context.scan_workspace_files excludes .git and .pide entries", function()
  with_temp_dirs({ "scan" }, function(root)
    local mode = tonumber("755", 8)
    assert(uv.fs_mkdir(root .. "/.pide", mode))
    assert(uv.fs_mkdir(root .. "/src", mode))
    vim.fn.writefile({ "gitdir: /elsewhere" }, root .. "/.git")
    vim.fn.writefile({ "internal" }, root .. "/.pide/state.json")
    vim.fn.writefile({ "return 1" }, root .. "/app.lua")
    vim.fn.writefile({ "return 2" }, root .. "/src/util.lua")

    local files = composer_context.scan_workspace_files(root)
    local rels = {}
    for _, f in ipairs(files) do
      table.insert(rels, f.rel)
    end
    helpers.assert_eq(rels, { "app.lua", "src/util.lua" })
  end)
end)

suite.test("buffers windows >500-line transcripts, prepends history, and degrades >2k", function()
  local big = {}
  for i = 1, 2100 do
    table.insert(big, "line " .. i)
  end
  local th = {
    id = "th-buf",
    ws_id = "ws-buf",
    title = "Long",
    composer_draft = "init draft",
    messages = { { role = "assistant", text = table.concat(big, "\n") } },
  }
  with_stubbed_thread_ui({ ["th-buf"] = th }, function()
    local degraded_events = {}
    buffers.on_ts_degraded(function(tid, flag)
      table.insert(degraded_events, { tid = tid, flag = flag })
    end)

    local entry = assert(buffers.ensure("th-buf"))
    helpers.assert_eq(vim.bo[entry.tbuf].modifiable, false)
    helpers.assert_eq(buffers.composer_text("th-buf"), "init draft")
    helpers.assert_eq(vim.api.nvim_buf_line_count(entry.tbuf), 500)
    helpers.assert_eq(buffers.get_stats("th-buf").ts_degraded, false)

    local added = 0
    while vim.api.nvim_buf_line_count(entry.tbuf) <= 2000 do
      local n = buffers.prepend_history("th-buf", 500)
      if n == 0 then
        break
      end
      added = added + n
    end
    assert(added >= 1501)
    helpers.assert_eq(buffers.get_stats("th-buf").ts_degraded, true)
    helpers.assert_eq(degraded_events[#degraded_events], { tid = "th-buf", flag = true })

    local renders = buffers.get_stats("th-buf").full_renders
    buffers.append_stream_delta("th-buf", "text_delta", "tail chunk")
    buffers.flush_stream("th-buf")
    helpers.assert_eq(buffers.get_stats("th-buf").full_renders, renders)
    helpers.assert_eq(buffers.get_stats("th-buf").tail_updates, 1)
    helpers.assert_contains(helpers.buf_text(entry.tbuf), "tail chunk")
  end)
end)

suite.test("views formats composer usage segment and highlights >=85% with PideWarn", function()
  local th = {
    id = "th-usage",
    ws_id = "ws-v",
    title = "Usage",
    model = "mock-sonnet",
    thinking = "high",
    messages = {},
    usage = nil,
  }
  with_stubbed_thread_ui({ ["th-usage"] = th }, function()
    local layout = assert(views.show_thread("th-usage"))
    assert(not eval_winbar(layout.cwin).str:find("ctx ", 1, true))

    th.usage = { context_percent = 84.6, cost = 0.12 }
    views.refresh_winbars()
    local eval84 = eval_winbar(layout.cwin)
    helpers.assert_contains(eval84.str, "ctx 84% · $0.12")
    helpers.assert_eq(hl_slice(eval84, "PideWarn"), nil)

    th.usage = { context_percent = 85, cost = 0.37 }
    views.refresh_winbars()
    local eval85 = eval_winbar(layout.cwin)
    helpers.assert_contains(eval85.str, "ctx 85% · $0.37")
    helpers.assert_eq(hl_slice(eval85, "PideWarn"), "ctx 85%")

    th.usage = { context_percent = nil, cost = 0.37 }
    views.refresh_winbars()
    helpers.assert_contains(eval_winbar(layout.cwin).str, "ctx -- · $0.37")
  end)
end)

suite.test("views renders thread and composer badges in winbars", function()
  local th = {
    id = "th-badge",
    ws_id = "ws-v",
    title = "Badges",
    model = "mock-sonnet",
    thinking = "low",
    messages = {},
    draft_attachments = { { name = "a.png" } },
    composer_refs = { "app.lua:1", "app.lua:2" },
    queue = {
      system = { { kind = "plan_conflict", delivered = false } },
    },
    _pi_subagents = true,
    _q_count = 3,
  }
  with_stubbed_thread_ui({ ["th-badge"] = th }, function()
    local layout = assert(views.show_thread("th-badge"))
    local tbar = eval_winbar(layout.twin).str
    local cbar = eval_winbar(layout.cwin).str
    helpers.assert_contains(tbar, "[pi-subagents]")
    helpers.assert_contains(tbar, "[Plan conflict]")
    helpers.assert_contains(cbar, "refs(2)")
    helpers.assert_contains(cbar, "Img:1")
    helpers.assert_contains(cbar, "Q:3")
  end)
end)

suite.run()
