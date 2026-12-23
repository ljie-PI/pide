local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local uv = vim.uv

local SAMPLE_PNG = "\137PNG\r\n\26\n\0\0\0\rIHDR"
local SAMPLE_JPG = "\255\216\255\224\0\16JFIF"
local SAMPLE_GIF = "GIF89a\1\0\1\0"
local SAMPLE_WEBP = "RIFF\24\0\0\0WEBPVP8 "

local suite = helpers.new_suite("thread manage")
local test = suite.test

local function write_binary(path, bytes)
  local fd = assert(uv.fs_open(path, "w", 420))
  assert(uv.fs_write(fd, bytes, 0))
  uv.fs_close(fd)
end

local function with_manage_ws(opts, fn)
  local ws_opts = type(opts) == "string" and { prefix = opts } or vim.deepcopy(opts or {})
  ws_opts.skip_git_cache_refresh = true
  helpers.with_workspace(ws_opts, fn)
end

local function send_ok(thread, tid, payload, opts)
  return assert(thread.send(tid, payload, opts))
end

local function release_ok(th, gate)
  return assert(helpers.release_gate(th, gate))
end

local function is_valid_utf8(s)
  local i, len = 1, #s
  while i <= len do
    local b1 = s:byte(i)
    if b1 < 0x80 then
      i = i + 1
    elseif b1 >= 0xC2 and b1 <= 0xDF then
      local b2 = s:byte(i + 1)
      if not b2 or b2 < 0x80 or b2 > 0xBF then
        return false
      end
      i = i + 2
    elseif b1 >= 0xE0 and b1 <= 0xEF then
      local b2, b3 = s:byte(i + 1), s:byte(i + 2)
      if not b2 or not b3 or b2 < 0x80 or b2 > 0xBF or b3 < 0x80 or b3 > 0xBF then
        return false
      end
      i = i + 3
    elseif b1 >= 0xF0 and b1 <= 0xF4 then
      local b2, b3, b4 = s:byte(i + 1), s:byte(i + 2), s:byte(i + 3)
      if
        not b2
        or not b3
        or not b4
        or b2 < 0x80
        or b2 > 0xBF
        or b3 < 0x80
        or b3 > 0xBF
        or b4 < 0x80
        or b4 > 0xBF
      then
        return false
      end
      i = i + 4
    else
      return false
    end
  end
  return true
end

-- Rename

test(
  "thread.rename rejects empty titles, read-only workspaces, and rolls back write failure",
  function()
    with_manage_ws("th-rename-guards", function(ctx)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "Initial Title" }))

      local events = {}
      thread.on_event(function(ev)
        if ev.type == "thread_renamed" then
          table.insert(events, ev)
        end
      end)

      local empty_ok, empty_err = thread.rename(th.id, "   \n  ")
      assert(empty_ok == nil)
      helpers.assert_contains(tostring(empty_err), "empty")

      ctx.on_cleanup("restore read_only", function()
        ctx.ws.store.read_only = false
      end)
      ctx.ws.store.read_only = true
      local ro_ok, ro_err = thread.rename(th.id, "Blocked Title")
      ctx.ws.store.read_only = false
      assert(ro_ok == nil)
      helpers.assert_eq(ro_err, "read_only")

      local orig_write = ctx.ws.store.write_json
      ctx.on_cleanup("restore write_json", function()
        ctx.ws.store.write_json = orig_write
      end)
      ctx.ws.store.write_json = function()
        return false, "disk full"
      end
      local fail_ok, fail_err = thread.rename(th.id, "Rollback Title")
      ctx.ws.store.write_json = orig_write
      assert(fail_ok == nil)
      helpers.assert_contains(tostring(fail_err), "disk full")
      helpers.assert_eq({ th.title, #events }, { "Initial Title", 0 })
    end)
  end
)

test(
  "thread.rename trims title, emits event, preserves session, and persists across restart",
  function()
    with_manage_ws("th-rename-persist", function(ctx)
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "Initial Title" }))
      send_ok(thread, th.id, "hello rename")
      helpers.wait_for(function()
        return th.status == "idle" and #th.messages >= 2
      end, 3000, "seed turn should settle")
      local orig_id, orig_session = th.id, assert(th.session_file)

      local events = {}
      thread.on_event(function(ev)
        if ev.type == "thread_renamed" then
          table.insert(events, ev)
        end
      end)

      local renamed = assert(thread.rename(th.id, "  Renamed Auth  "))
      helpers.assert_eq({ renamed.title, renamed.id, renamed.session_file }, {
        "Renamed Auth",
        orig_id,
        orig_session,
      })
      helpers.assert_eq({ #events, events[1].old_title, events[1].title }, {
        1,
        "Initial Title",
        "Renamed Auth",
      })

      helpers.reset_all_modules()
      local ws2 = assert(workspace.open_default(ctx.repo, {
        silent = true,
        skip_git_cache_refresh = true,
      }))
      local _ = assert(thread.restore_workspace(ws2))
      local restored = assert(thread.get(orig_id))
      helpers.assert_eq({ restored.title, restored.session_file }, { "Renamed Auth", orig_session })
    end)
  end
)

-- Delete

test(
  "idle thread.delete enforces read-only and write-failure guards without emitting events",
  function()
    with_manage_ws("th-delete-idle-guards", function(ctx)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "IdleGuard" }))
      local deleted_events = {}
      thread.on_event(function(ev)
        if ev.type == "thread_deleted" then
          table.insert(deleted_events, ev)
        end
      end)

      ctx.on_cleanup("restore read_only", function()
        ctx.ws.store.read_only = false
      end)
      ctx.ws.store.read_only = true
      local ro_del, ro_err = thread.delete(th.id)
      ctx.ws.store.read_only = false
      assert(ro_del == nil)
      helpers.assert_eq(ro_err, "read_only")

      local orig_write = ctx.ws.store.write_json
      ctx.on_cleanup("restore write_json", function()
        ctx.ws.store.write_json = orig_write
      end)
      ctx.ws.store.write_json = function()
        return false, "io error"
      end
      local wf_del, wf_err = thread.delete(th.id)
      ctx.ws.store.write_json = orig_write
      assert(wf_del == nil)
      helpers.assert_contains(tostring(wf_err), "io error")
      assert(thread.get(th.id) ~= nil)
      helpers.assert_eq(#deleted_events, 0)
    end)
  end
)

test("idle thread.delete skips stop RPCs, removes persisted entry, and preserves JSONL", function()
  with_manage_ws({ prefix = "th-delete-idle-ok", trace_log = true }, function(ctx)
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "IdleThread" }))
    send_ok(thread, th.id, "idle turn")
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages >= 2
    end, 3000, "idle turn should settle")
    local idle_session = assert(th.session_file)
    th.historical_queue = {
      { id = "q1", lane = "follow_up", text = "old", historical = true, status = "incomplete" },
    }

    local deleted_events = {}
    thread.on_event(function(ev)
      if ev.type == "thread_deleted" then
        table.insert(deleted_events, ev)
      end
    end)

    local trace_before = #helpers.read_jsonl(ctx.trace_log)
    local meta = assert(thread.delete(th.id))
    helpers.assert_eq(meta.id, th.id)
    assert(thread.get(th.id) == nil)
    helpers.assert_eq({ #deleted_events, deleted_events[1].thread_id }, { 1, th.id })
    helpers.assert_eq(vim.fn.filereadable(idle_session), 1)

    local trace_after = helpers.read_jsonl(ctx.trace_log)
    local stop_rpcs = 0
    for i = trace_before + 1, #trace_after do
      local rec = trace_after[i]
      if rec.kind == "command" and (rec.type == "abort" or rec.type == "clear_queue") then
        stop_rpcs = stop_rpcs + 1
      end
    end
    helpers.assert_eq(stop_rpcs, 0)

    helpers.reset_all_modules()
    local ws2 = assert(workspace.open_default(ctx.repo, {
      silent = true,
      skip_git_cache_refresh = true,
    }))
    local _ = assert(thread.restore_workspace(ws2))
    helpers.assert_eq({ #thread.list(ws2.id), vim.fn.filereadable(idle_session) }, { 0, 1 })
  end)
end)

test("thread.delete blocks running and needs_input threads until cleanly stopped", function()
  with_manage_ws({
    prefix = "th-delete-active",
    reply_rules = {
      command_faults = {
        clear_queue = {
          { action = "reject", error = "queue busy" },
          { action = "accept" },
        },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")

    local t_run = assert(thread.create({ ws_id = ctx.ws.id, title = "RunningThread" }))
    send_ok(thread, t_run.id, "HOLD:del-guard")
    send_ok(thread, t_run.id, "queued prompt")

    local run_del, run_err = thread.delete(t_run.id)
    assert(run_del == nil)
    helpers.assert_contains(tostring(run_err), "stop")

    local s_fail = assert(thread.stop(t_run.id))
    helpers.assert_eq(s_fail.queue_clear_failed, true)
    assert(thread.delete(t_run.id) == nil)

    local s_ok = assert(thread.stop(t_run.id))
    assert(s_ok.queue_clear_failed ~= true)
    local _ = assert(thread.delete(t_run.id))
    assert(thread.get(t_run.id) == nil)

    local t_ui = assert(thread.create({ ws_id = ctx.ws.id, title = "NeedsInputThread" }))
    send_ok(thread, t_ui.id, "NEEDS_INPUT:confirm")
    helpers.wait_for(function()
      return t_ui.status == "needs_input"
    end, 3000, "thread should enter needs_input")
    assert(thread.delete(t_ui.id) == nil)

    local ui_s1 = assert(thread.stop(t_ui.id))
    helpers.assert_eq(ui_s1.queue_clear_failed, true)
    assert(thread.delete(t_ui.id) == nil)

    local ui_s2 = assert(thread.stop(t_ui.id))
    assert(ui_s2.queue_clear_failed ~= true)
    local _ = assert(thread.delete(t_ui.id))
  end)
end)

test("thread.delete blocks bound runs until unbound", function()
  with_manage_ws("th-delete-bound", function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "BoundThread" }))
    local _ = assert(thread.bind_run("run-del-1", th.id))

    local b_del, b_err = thread.delete(th.id)
    assert(b_del == nil)
    helpers.assert_contains(tostring(b_err), "stop")

    local _ = assert(thread.unbind_run("run-del-1"))
    local deleted = assert(thread.delete(th.id))
    helpers.assert_eq(deleted.id, th.id)
    assert(thread.get(th.id) == nil)
  end)
end)

-- Attachments

test("attachments validate MIME types and normalize metadata on disk", function()
  helpers.with_workspace({
    prefix = "th-att-mime",
    create_repo = false,
    setup = false,
  }, function(ctx)
    local att = require("pide.thread").attachments
    local png = ctx.run_dir .. "/shot.png"
    local jpg = ctx.run_dir .. "/photo.jpeg"
    local gif = ctx.run_dir .. "/anim.gif"
    local webp = ctx.run_dir .. "/icon.webp"
    local no_ext = ctx.run_dir .. "/magic_only"
    local txt = ctx.run_dir .. "/notes.txt"
    local empty = ctx.run_dir .. "/empty.png"

    write_binary(png, SAMPLE_PNG)
    write_binary(jpg, SAMPLE_JPG)
    write_binary(gif, SAMPLE_GIF)
    write_binary(webp, SAMPLE_WEBP)
    write_binary(no_ext, SAMPLE_PNG)
    write_binary(txt, "plain text")
    write_binary(empty, "")

    local m_png = assert(att.normalize(png))
    helpers.assert_eq({ m_png.mime_type, m_png.name, m_png.data }, { "image/png", "shot.png" })
    helpers.assert_eq({
      assert(att.normalize(jpg)).mime_type,
      assert(att.normalize(gif)).mime_type,
      assert(att.normalize(webp)).mime_type,
      assert(att.normalize(no_ext)).mime_type,
    }, { "image/jpeg", "image/gif", "image/webp", "image/png" })

    local _, txt_err = att.normalize(txt)
    local _, empty_err = att.normalize(empty)
    local _, miss_err = att.normalize(ctx.run_dir .. "/missing.png")
    local _, mime_err = att.normalize({ path = png, mime_type = "image/svg+xml" })
    helpers.assert_contains(txt_err, "unsupported")
    helpers.assert_contains(empty_err, "empty")
    helpers.assert_contains(miss_err, "not found")
    helpers.assert_contains(mime_err, "unsupported")
  end)
end)

test("attachments encode base64 image payloads from disk", function()
  helpers.with_workspace({
    prefix = "th-att-payload",
    create_repo = false,
    setup = false,
  }, function(ctx)
    local att = require("pide.thread").attachments
    local png = ctx.run_dir .. "/shot.png"
    local webp = ctx.run_dir .. "/icon.webp"
    write_binary(png, SAMPLE_PNG)
    write_binary(webp, SAMPLE_WEBP)

    local m_png = assert(att.normalize(png))
    local payload = assert(att.build_payload({ m_png, webp }))
    helpers.assert_eq(payload, {
      { type = "image", mimeType = "image/png", data = vim.base64.encode(SAMPLE_PNG) },
      { type = "image", mimeType = "image/webp", data = vim.base64.encode(SAMPLE_WEBP) },
    })
  end)
end)

test(
  "attachments expand leading tilde paths on normalize, attach_image, and detach_image",
  function()
    with_manage_ws("th-att-tilde", function(ctx)
      local thread = require("pide.thread")
      local util = require("pide.util")
      local fake_home = ctx.repo .. "/fake_home"
      vim.fn.mkdir(fake_home .. "/shots", "p")
      local img = fake_home .. "/shots/home.png"
      write_binary(img, SAMPLE_PNG)

      local orig_home = vim.env.HOME
      ctx.on_cleanup("restore HOME", function()
        vim.env.HOME = orig_home
      end)
      vim.env.HOME = fake_home

      local meta = assert(thread.attachments.normalize("~/shots/home.png", ctx.repo))
      helpers.assert_eq({ meta.name, meta.mime_type }, { "home.png", "image/png" })
      helpers.assert_eq(util.path_eq(meta.path, util.normalize_path(img)), true)

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "TildeAtt" }))
      local attached = assert(thread.attach_image(th.id, "~/shots/home.png"))
      helpers.assert_eq({ attached.path, #thread.draft_attachments(th.id) }, { meta.path, 1 })

      local detached = assert(thread.detach_image(th.id, "~/shots/home.png"))
      helpers.assert_eq({ detached.path, #thread.draft_attachments(th.id) }, { meta.path, 0 })
    end)
  end
)

test("thread sends image attachments on prompt, steer, and follow_up", function()
  with_manage_ws({
    prefix = "th-att-send",
    reply_rules = {
      rules = {
        { contains = "prompt-img", gate = "att-send", reply = "saw-prompt" },
        { contains = "steer-img", reply = "saw-steer" },
        { contains = "follow-img", reply = "saw-follow" },
      },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local png = ctx.repo .. "/p1.png"
    local jpg = ctx.repo .. "/p2.jpg"
    local gif = ctx.repo .. "/p3.gif"
    write_binary(png, SAMPLE_PNG)
    write_binary(jpg, SAMPLE_JPG)
    write_binary(gif, SAMPLE_GIF)

    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ImgSend" }))
    send_ok(thread, th.id, { text = "prompt-img", attachments = { "p1.png" } })
    local q_f = send_ok(thread, th.id, { text = "follow-img", attachments = { gif } })
    local q_s = send_ok(thread, th.id, { text = "steer-img", attachments = { jpg } }, {
      steer = true,
    })
    helpers.assert_eq({ q_f.lane, q_s.lane }, { "follow_up", "steering" })

    release_ok(th, "att-send")
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages == 6
    end, 4000, "all three turns with images should complete")

    helpers.assert_eq(th.messages[1].images[1].mime_type, "image/png")
    assert(th.messages[1].images[1].data == nil)
    helpers.assert_eq({ th.messages[3].text, th.messages[3].images[1].mime_type }, {
      "steer-img",
      "image/jpeg",
    })
    helpers.assert_eq({ th.messages[5].text, th.messages[5].images[1].mime_type }, {
      "follow-img",
      "image/gif",
    })

    local raw_session = helpers.read_file(th.session_file)
    helpers.assert_contains(raw_session, vim.base64.encode(SAMPLE_PNG))
    helpers.assert_contains(raw_session, vim.base64.encode(SAMPLE_JPG))
    helpers.assert_contains(raw_session, vim.base64.encode(SAMPLE_GIF))
  end)
end)

test("thread rejects image attachments when model.input excludes image", function()
  with_manage_ws("th-att-text-only", function(ctx)
    local thread = require("pide.thread")
    helpers.assert_eq(thread.attachments.validate_model(nil), true)
    helpers.assert_eq(thread.attachments.validate_model({ "text", "image" }), true)

    local png = ctx.repo .. "/p1.png"
    write_binary(png, SAMPLE_PNG)
    local txt_th = assert(thread.create({
      ws_id = ctx.ws.id,
      title = "TextOnly",
      provider = "mock-provider",
      model = "text-only-v1",
    }))
    local res, err = thread.send(txt_th.id, { text = "describe", attachments = { png } })
    assert(res == nil)
    helpers.assert_contains(tostring(err), "does not support image")
    helpers.assert_eq(txt_th.status, "idle")
  end)
end)

test("thread detach_image removes draft attachments by name, path, and index", function()
  with_manage_ws("th-att-detach", function(ctx)
    local thread = require("pide.thread")
    local img_a = ctx.repo .. "/a.png"
    local img_b = ctx.repo .. "/b.webp"
    local img_c = ctx.repo .. "/c.jpg"
    write_binary(img_a, SAMPLE_PNG)
    write_binary(img_b, SAMPLE_WEBP)
    write_binary(img_c, SAMPLE_JPG)

    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "DetachAtt" }))
    local _ = assert(thread.attach_image(th.id, "a.png"))
    local _ = assert(thread.attach_image(th.id, img_b))
    local _ = assert(thread.attach_image(th.id, img_c))
    helpers.assert_eq(#thread.draft_attachments(th.id), 3)

    helpers.assert_eq(assert(thread.detach_image(th.id, "b.webp")).name, "b.webp")
    helpers.assert_eq(assert(thread.detach_image(th.id, "a.png")).name, "a.png")
    helpers.assert_eq(assert(thread.detach_image(th.id, 1)).name, "c.jpg")
    helpers.assert_eq(#thread.draft_attachments(th.id), 0)
  end)
end)

test(
  "queue items carry lightweight attachments and withdraw/stop restores refs and attachments",
  function()
    with_manage_ws("th-att-queue", function(ctx)
      local thread = require("pide.thread")
      local img_a = ctx.repo .. "/a.png"
      local img_b = ctx.repo .. "/b.webp"
      local img_c = ctx.repo .. "/c.jpg"
      write_binary(img_a, SAMPLE_PNG)
      write_binary(img_b, SAMPLE_WEBP)
      write_binary(img_c, SAMPLE_JPG)

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "QueueAtt" }))
      table.insert(th.queue.system, { id = "sys-keep", text = "keep me" })
      send_ok(thread, th.id, "HOLD:queue-att")

      th.composer_draft = "existing"
      th.composer_refs = { "ref:1" }
      local _ = assert(thread.attach_image(th.id, img_a))

      local q1 = send_ok(thread, th.id, {
        text = "queued follow-up",
        refs = { "ref:1", "ref:2" },
        attachments = { img_a, img_b },
      })
      local q2 = send_ok(thread, th.id, {
        text = "queued steer",
        refs = { "ref:3" },
        attachments = { img_c },
      }, { steer = true })
      assert(q1.item.attachments[1].data == nil)
      helpers.assert_eq(
        { #q1.item.attachments, q2.item.attachments[1].mime_type },
        { 2, "image/jpeg" }
      )

      local w_res = assert(thread.withdraw_queue_item(th.id, "follow_up", q1.item.id))
      helpers.assert_eq({ w_res.count, #w_res.attachments, th.composer_draft }, {
        1,
        2,
        "existing\nqueued follow-up",
      })
      helpers.assert_eq({ th.draft_attachments[1].name, th.draft_attachments[2].name }, {
        "a.png",
        "b.webp",
      })

      local s_res = assert(thread.stop(th.id))
      helpers.assert_eq({ s_res.count, #th.composer_refs, #th.draft_attachments }, { 1, 3, 3 })
      helpers.assert_eq(
        { th.draft_attachments[3].name, th.queue.system[1].id },
        { "c.jpg", "sys-keep" }
      )
    end)
  end
)

test("resync_client warns and rolls back queued item when attachment disappears", function()
  with_manage_ws({
    prefix = "th-att-resync-fail",
    reply_rules = {
      rules = { { contains = "slow-first", gate = "att-resync", reply = "done-first" } },
    },
  }, function(ctx)
    local thread = require("pide.thread")
    local gone = ctx.repo .. "/gone.png"
    write_binary(gone, SAMPLE_PNG)

    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "ResyncFail" }))
    send_ok(thread, th.id, "slow-first")
    local q1 = send_ok(thread, th.id, "withdraw-me")
    send_ok(thread, th.id, { text = "needs-gone-img", attachments = { gone } })
    local _ = assert(os.remove(gone))

    local notices = {}
    vim.notify = function(msg, level)
      table.insert(notices, { msg = tostring(msg), level = level })
    end
    local _ = assert(thread.withdraw_queue_item(th.id, "follow_up", q1.item.id))

    helpers.assert_eq(#th.queue.follow_up, 0)
    helpers.assert_contains(th.composer_draft, "needs-gone-img")
    helpers.assert_contains(th.composer_draft, "withdraw-me")
    helpers.assert_eq({ #th.draft_attachments, th.draft_attachments[1].name }, { 1, "gone.png" })

    local warned = false
    for _, n in ipairs(notices) do
      if n.level == vim.log.levels.WARN and n.msg:find("attachment", 1, true) then
        warned = true
      end
    end
    helpers.assert_eq(warned, true)

    release_ok(th, "att-resync")
    helpers.wait_for(function()
      return th.status == "idle" and #th.messages >= 2
    end, 4000, "active turn should finish")
    helpers.assert_eq(#th.messages, 2)
  end)
end)

test(
  "draft and queued attachments persist in threads.json without base64 and round-trip",
  function()
    with_manage_ws("th-att-persist", function(ctx)
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local img_draft = ctx.repo .. "/draft.png"
      local img_queued = ctx.repo .. "/queued.webp"
      write_binary(img_draft, SAMPLE_PNG)
      write_binary(img_queued, SAMPLE_WEBP)

      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "PersistAtt" }))
      local _ = assert(thread.attach_image(th.id, img_draft))
      send_ok(thread, th.id, "HOLD:persist")
      send_ok(thread, th.id, {
        text = "waiting with image",
        refs = { "app.lua:1" },
        attachments = { img_queued },
      })

      ctx.ws.store:flush()
      local raw_json = helpers.read_file(ctx.repo .. "/.pide/threads.json")
      assert(raw_json:find(vim.base64.encode(SAMPLE_PNG), 1, true) == nil)
      assert(raw_json:find(vim.base64.encode(SAMPLE_WEBP), 1, true) == nil)

      local saved = assert(vim.json.decode(raw_json))
      helpers.assert_eq(saved.threads[1].draft_attachments[1].name, "draft.png")
      helpers.assert_eq(saved.threads[1].queue.follow_up[1].attachments[1].name, "queued.webp")

      ctx.ws.store:close()
      helpers.reset_all_modules()
      local ws2 = assert(workspace.open_default(ctx.repo, {
        silent = true,
        skip_git_cache_refresh = true,
      }))
      local rth = assert(assert(thread.restore_workspace(ws2))[1])
      helpers.assert_eq({ #rth.draft_attachments, rth.draft_attachments[1].mime_type }, {
        1,
        "image/png",
      })
      helpers.assert_eq({ #rth.queue.follow_up, #rth.historical_queue }, { 0, 1 })
      helpers.assert_eq(rth.historical_queue[1].attachments[1].mime_type, "image/webp")
    end)
  end
)

-- Composer refs

test("composer refs support file, unsaved buffer, diagnostics, and git diff with parity", function()
  with_manage_ws("th-ctx-four-kinds", function(ctx)
    local thread = require("pide.thread")
    vim.fn.writefile({ "local x = 1", "return x" }, ctx.repo .. "/lib.lua")
    vim.fn.writefile(
      { "local a = 1", "local b = 2", "local c = 3", "return a + b + c", "changed line" },
      ctx.repo .. "/app.lua"
    )

    vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/lib.lua"))
    local buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "local x = 999 -- unsaved", "return x" })

    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "CtxKinds" }))
    local _ =
      assert(thread.add_composer_ref(th.id, { kind = "file", ws_id = ctx.ws.id, path = "app.lua" }))
    local _ = assert(thread.add_composer_ref(th.id, {
      kind = "buffer",
      ws_id = ctx.ws.id,
      bufnr = buf,
      path = "lib.lua",
      modified = true,
      content = "local x = 999 -- unsaved\nreturn x",
    }))
    local _ = assert(thread.add_composer_ref(th.id, {
      kind = "diagnostics",
      ws_id = ctx.ws.id,
      diagnostics = {
        {
          path = "lib.lua",
          lnum = 1,
          col = 7,
          severity = vim.diagnostic.severity.ERROR,
          source = "lua_ls",
          message = "unused local x",
        },
      },
    }))
    local _ = assert(
      thread.add_composer_ref(
        th.id,
        { kind = "git_diff", ws_id = ctx.ws.id, scope = "working_tree" }
      )
    )

    local sent = send_ok(thread, th.id, "inspect all four", { consume_composer_refs = true })
    helpers.wait_for(function()
      return th.status == "idle"
    end, 3000, "send with composer refs should settle")
    helpers.assert_eq(#thread.composer_refs(th.id), 0)

    local snap = assert(sent.frozen_snapshot)
    helpers.assert_eq({ #snap.entries, snap.summary }, { 4, sent.context_summary })
    helpers.assert_contains(snap.context_block, snap.summary)
    helpers.assert_contains(snap.context_block, "changed line")
    helpers.assert_contains(snap.context_block, "local x = 999 -- unsaved")
    helpers.assert_contains(snap.summary, "lib.lua [+]")
    helpers.assert_contains(snap.context_block, "unused local x")
    helpers.assert_contains(snap.context_block, "+changed line")
    helpers.assert_contains(th.messages[1].text, snap.summary)
  end)
end)

test("composer refs detect stale or deleted file and buffer and surface changes", function()
  with_manage_ws("th-ctx-stale-changed", function(ctx)
    local thread = require("pide.thread")
    vim.fn.writefile({ "gone soon" }, ctx.repo .. "/temp.lua")
    vim.fn.writefile({ "before edit" }, ctx.repo .. "/edit.lua")
    vim.cmd("edit " .. vim.fn.fnameescape(ctx.repo .. "/temp.lua"))
    local temp_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(temp_buf, 0, -1, false, { "unsaved temp" })

    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "CtxStale" }))
    local _ = assert(
      thread.add_composer_ref(th.id, { kind = "file", ws_id = ctx.ws.id, path = "temp.lua" })
    )
    local _ = assert(
      thread.add_composer_ref(th.id, { kind = "file", ws_id = ctx.ws.id, path = "edit.lua" })
    )
    local _ = assert(thread.add_composer_ref(th.id, {
      kind = "buffer",
      ws_id = ctx.ws.id,
      bufnr = temp_buf,
      path = "temp.lua",
    }))

    local _ = assert(os.remove(ctx.repo .. "/temp.lua"))
    vim.fn.writefile({ "after edit on disk" }, ctx.repo .. "/edit.lua")
    vim.api.nvim_buf_delete(temp_buf, { force = true })

    local preview = assert(thread.preview_composer_context(th.id, { text = "check stale" }))
    helpers.assert_eq({ preview.stale_count, preview.changed_count }, { 2, 1 })
    helpers.assert_eq(preview.entries[1].stale, true)
    helpers.assert_contains(preview.entries[1].reason, "not found")
    helpers.assert_eq(preview.entries[2].changed, true)
    helpers.assert_contains(preview.entries[2].content, "after edit")
    helpers.assert_eq(preview.entries[3].stale, true)
    helpers.assert_contains(preview.entries[3].reason, "no longer exists")
    helpers.assert_contains(preview.summary, "stale:")
    helpers.assert_contains(preview.summary, "changed")
  end)
end)

test("composer refs enforce cross-workspace guard and exclude .git and .pide paths", function()
  with_manage_ws("th-ctx-cross-ws", function(ctx)
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local ws2 = assert(workspace.create_managed({
      source_root = ctx.repo,
      name = "other-ws",
      branch = "feat/other-ws",
      worktree_base = ctx.run_dir .. "/wt",
      silent = true,
    }))
    vim.fn.writefile({ "secret from ws2" }, ws2.root .. "/ws2.lua")

    local th1 = assert(thread.create({ ws_id = ctx.ws.id, title = "Ws1Thread" }))
    local _, err1 =
      thread.add_composer_ref(th1.id, { kind = "file", ws_id = ws2.id, path = "ws2.lua" })
    local _, err2 =
      thread.add_composer_ref(th1.id, { kind = "file", path = ws2.root .. "/ws2.lua" })
    helpers.assert_contains(err1, "different workspace")
    helpers.assert_contains(err2, "different workspace")

    for _, bad_path in ipairs({
      ".git/HEAD",
      ".pide/threads.json",
      "nested/.git/config",
      "nested/.pide/state.json",
    }) do
      local r, err =
        thread.add_composer_ref(th1.id, { kind = "file", ws_id = ctx.ws.id, path = bad_path })
      assert(r == nil)
      helpers.assert_contains(err, "excluded")
    end

    local th2 = assert(thread.create({ ws_id = ws2.id, title = "Ws2Thread" }))
    local r7, err7 =
      thread.add_composer_ref(th2.id, { kind = "file", ws_id = ws2.id, path = ".git" })
    assert(r7 == nil)
    helpers.assert_contains(err7, "excluded")

    local snap = assert(thread.preview_composer_context(th1.id, {
      text = "check",
      refs = { { kind = "file", ws_id = ws2.id, path = "ws2.lua", source_id = "file:ws2.lua" } },
    }))
    helpers.assert_eq({ snap.invalid_count, snap.total_bytes }, { 1, 0 })
    assert(snap.body_text:find("secret from ws2", 1, true) == nil)
  end)
end)

test("composer refs truncate on UTF-8 boundaries and enforce 4 KiB and 12 KiB budgets", function()
  with_manage_ws("th-ctx-budget-utf8", function(ctx)
    local thread = require("pide.thread")
    local cc = thread.composer_context
    helpers.assert_eq({ cc.PER_REF_BUDGET_BYTES, cc.TOTAL_BUDGET_BYTES }, { 4096, 12288 })

    -- Two ASCII bytes + repeated 3-byte CJK chars lands mid-codepoint at byte 4096.
    vim.fn.writefile({ "ab" .. string.rep("中", 2000) }, ctx.repo .. "/cjk.txt")
    vim.fn.writefile({ "x" .. string.rep("🚀", 1500) }, ctx.repo .. "/emoji.txt")
    vim.fn.writefile({ string.rep("A", 5000) }, ctx.repo .. "/ascii.txt")
    vim.fn.writefile({ "must be omitted after 12 KiB" }, ctx.repo .. "/extra.txt")
    vim.fn.writefile({ "fifth omitted file" }, ctx.repo .. "/fifth.txt")

    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "CtxBudget" }))
    for _, fname in ipairs({ "cjk.txt", "emoji.txt", "ascii.txt", "extra.txt", "fifth.txt" }) do
      local _ =
        assert(thread.add_composer_ref(th.id, { kind = "file", ws_id = ctx.ws.id, path = fname }))
    end

    local snap = assert(thread.preview_composer_context(th.id, { text = "budget check" }))
    helpers.assert_eq({ #snap.entries, snap.total_bytes, snap.omitted_count }, { 5, 12288, 1 })
    helpers.assert_eq(is_valid_utf8(snap.entries[1].content), true)
    helpers.assert_eq(is_valid_utf8(snap.entries[2].content), true)
    assert(snap.entries[1].included_bytes <= 4096)
    assert(snap.entries[2].included_bytes <= 4096)
    helpers.assert_eq({ snap.entries[5].omitted, snap.entries[5].included_bytes }, { true, 0 })
    assert(snap.body_text:find("fifth omitted file", 1, true) == nil)
    helpers.assert_contains(snap.summary, "12288/12288 B")
    helpers.assert_contains(snap.summary, "omitted:")
  end)
end)

test(
  "queued context snapshot stays frozen across source mutation, reroute, and system-fold",
  function()
    with_manage_ws("th-ctx-freeze-reroute", function(ctx)
      local thread = require("pide.thread")
      vim.fn.writefile({ "ORIGINAL_FROZEN_LINE_V1" }, ctx.repo .. "/app.lua")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "FreezeReroute" }))
      local _ = assert(
        thread.add_composer_ref(th.id, { kind = "file", ws_id = ctx.ws.id, path = "app.lua" })
      )

      send_ok(thread, th.id, "HOLD:freeze-reroute")
      local q_res = send_ok(thread, th.id, "review app", { consume_composer_refs = true })
      helpers.assert_eq({ q_res.lane, #thread.composer_refs(th.id) }, { "follow_up", 0 })
      helpers.assert_contains(q_res.item.wire_text, "ORIGINAL_FROZEN_LINE_V1")

      vim.fn.writefile({ "MUTATED_AFTER_QUEUE_V2" }, ctx.repo .. "/app.lua")
      local rerouted = assert(thread.reroute_queue_item(th.id, "follow_up", q_res.item.id))
      helpers.assert_eq(rerouted.to_lane, "steering")
      helpers.assert_contains(rerouted.item.wire_text, "ORIGINAL_FROZEN_LINE_V1")
      assert(rerouted.item.wire_text:find("MUTATED_AFTER_QUEUE_V2", 1, true) == nil)

      local _ = assert(thread.enqueue_system(th.id, {
        kind = "notice",
        text = "independent system notice",
        source = { domain = "thread", thread_id = th.id },
        evidence = {},
        dedupe_key = "ctx-sys-1",
      }))
      local replayed = assert(th.queue.steering[1])
      helpers.assert_contains(replayed.wire_text, '<pide-system-updates version="1">')
      helpers.assert_contains(replayed.wire_text, "ORIGINAL_FROZEN_LINE_V1")
      assert(replayed.wire_text:find("MUTATED_AFTER_QUEUE_V2", 1, true) == nil)
      local _ = assert(thread.abort(th.id))
    end)
  end
)

test(
  "send rejection and empty input retain draft refs while withdraw restores and dedupes",
  function()
    with_manage_ws({
      prefix = "th-ctx-reject-withdraw",
      files = { ["app.lua"] = { "app v1" }, ["other.lua"] = { "other v1" } },
      reply_rules = {
        command_faults = {
          prompt = { { action = "reject", error = "backend rejected prompt" } },
        },
      },
    }, function(ctx)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "RejectWithdraw" }))
      local _ = assert(
        thread.add_composer_ref(th.id, { kind = "file", ws_id = ctx.ws.id, path = "app.lua" })
      )

      local empty_res, empty_err = thread.send(th.id, "   ", { consume_composer_refs = true })
      assert(empty_res == nil)
      helpers.assert_eq({ empty_err, #thread.composer_refs(th.id) }, { "empty prompt", 1 })

      local rej_res, rej_err = thread.send(th.id, "will reject", { consume_composer_refs = true })
      assert(rej_res == nil)
      helpers.assert_contains(tostring(rej_err), "backend rejected")
      helpers.assert_eq(#thread.composer_refs(th.id), 1)

      send_ok(thread, th.id, "HOLD:withdraw-dedup")
      local _ = assert(
        thread.add_composer_ref(th.id, { kind = "file", ws_id = ctx.ws.id, path = "other.lua" })
      )
      local q = send_ok(thread, th.id, "queued with two refs", { consume_composer_refs = true })
      local _ = assert(
        thread.add_composer_ref(th.id, { kind = "file", ws_id = ctx.ws.id, path = "app.lua" })
      )

      local _ = assert(thread.withdraw_queue_item(th.id, "follow_up", q.item.id))
      local restored = thread.composer_refs(th.id)
      helpers.assert_eq({ th.composer_draft, #restored, restored[1].path, restored[2].path }, {
        "queued with two refs",
        2,
        "app.lua",
        "other.lua",
      })

      vim.fn.writefile({ "app v2 after withdraw" }, ctx.repo .. "/app.lua")
      local _ = assert(thread.remove_composer_ref(th.id, "file:other.lua"))
      local q2 = send_ok(thread, th.id, th.composer_draft, { consume_composer_refs = true })
      helpers.assert_contains(q2.item.wire_text, "app v2 after withdraw")
      assert(q2.item.wire_text:find("other v1", 1, true) == nil)
      local _ = assert(thread.abort(th.id))
    end)
  end
)

test(
  "restarted historical queue items strip frozen snapshots and do not auto-enter send paths",
  function()
    with_manage_ws("th-ctx-hist-isolation", function(ctx)
      local pide = require("pide")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local th1 = assert(thread.create({ ws_id = ctx.ws.id, title = "HistCtx" }))
      local _ = assert(
        thread.add_composer_ref(th1.id, { kind = "file", ws_id = ctx.ws.id, path = "app.lua" })
      )
      send_ok(thread, th1.id, "HOLD:hist-ctx")
      local q = send_ok(thread, th1.id, "queued ctx item", { consume_composer_refs = true })
      assert(q.item.frozen_snapshot ~= nil)

      workspace.current().store:close()
      helpers.reset_all_modules()
      pide.setup({ agent = { command = ctx.cmd } })
      local ws2 = assert(workspace.open_default(ctx.repo, {
        silent = true,
        skip_git_cache_refresh = true,
      }))
      local th2 = assert(assert(thread.restore_workspace(ws2))[1])
      helpers.assert_eq(
        { #th2.queue.steering, #th2.queue.follow_up, #th2.historical_queue },
        { 0, 0, 1 }
      )
      assert(th2.historical_queue[1].frozen_snapshot == nil)
      assert(th2.historical_queue[1].wire_text == nil)
      helpers.assert_eq(th2.historical_queue[1].refs[1].path, "app.lua")

      local copied = assert(thread.copy_historical_queue_item(th2.id, th2.historical_queue[1].id))
      helpers.assert_eq({ copied.text, #copied.refs }, { "queued ctx item", 1 })
      assert(copied.frozen_snapshot == nil)
    end)
  end
)

-- Store, schema, fork, handoff, and persistence guards

test("restore silently ignores legacy merge-produced metadata fields", function()
  with_manage_ws("th-legacy-meta", function(ctx)
    local thread = require("pide.thread")
    local _ = assert(ctx.ws.store:write_json("threads.json", {
      threads = {
        {
          id = "t-legacy-meta",
          title = "Legacy metadata",
          status = "idle",
          messages = {},
          excluded_notes = { "note" },
          unresolved_conflicts = { "conflict" },
          assumptions = { "assumption" },
          evidence_links = { "link" },
        },
      },
    }))
    thread.reset()
    local restored = assert(thread.restore_workspace(ctx.ws))
    helpers.assert_eq({ #restored, restored[1].id, restored[1].title, restored[1].status }, {
      1,
      "t-legacy-meta",
      "Legacy metadata",
      "idle",
    })
  end)
end)

test("create drops dead merge-produced metadata fields from persisted threads.json", function()
  with_manage_ws("th-schema-drop", function(ctx)
    local thread = require("pide.thread")
    local _ = assert(thread.create({
      ws_id = ctx.ws.id,
      title = "Schema",
      excluded_notes = { "note" },
      unresolved_conflicts = { "conflict" },
      assumptions = { "assumption" },
      evidence_links = { "link" },
    }))
    local saved = assert(vim.json.decode(helpers.read_file(ctx.repo .. "/.pide/threads.json")))
    helpers.assert_eq(#saved.threads, 1)
    assert(saved.threads[1].excluded_notes == nil)
    assert(saved.threads[1].unresolved_conflicts == nil)
    assert(saved.threads[1].assumptions == nil)
    assert(saved.threads[1].evidence_links == nil)
  end)
end)

test(
  "restore isolates cross-workspace legacy IDs and resumes by backend_session_id alone",
  function()
    with_manage_ws("th-cross-ws", function(ctx)
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local th1 = assert(thread.create({ ws_id = ctx.ws.id, title = "WS1" }))
      send_ok(thread, th1.id, "from ws1")
      helpers.wait_for(function()
        return th1.status == "idle"
      end, 3000, "ws1 turn should settle")
      local sid = assert(th1.backend_session_id)

      local wt_base = ctx.run_dir .. "/worktrees"
      vim.fn.mkdir(wt_base, "p")
      local ws2 = assert(workspace.create_managed({
        source_root = ctx.ws.root,
        name = "ws2",
        branch = "feat/ws2-threads",
        worktree_base = wt_base,
        silent = true,
      }))

      local _ = assert(ctx.ws.store:write_json("threads.json", {
        threads = {
          {
            id = "t1",
            title = "Legacy WS1",
            status = "idle",
            backend_session_id = sid,
            messages = {},
          },
        },
      }))
      local _ = assert(ws2.store:write_json("threads.json", {
        threads = {
          {
            id = "t1",
            title = "Legacy WS2",
            status = "idle",
            messages = { { role = "user", text = "ws2 note" } },
          },
        },
      }))

      thread.reset()
      local r1 = assert(thread.restore_workspace(ctx.ws))
      local r2 = assert(thread.restore_workspace(ws2))
      assert(r1[1].id ~= r2[1].id)
      helpers.assert_eq({ r1[1].backend_session_id, #r1[1].messages, r1[1].messages[2].text }, {
        sid,
        2,
        "echo:from ws1",
      })
      helpers.assert_eq({ thread.get(r1[1].id).ws_id, thread.get(r2[1].id).ws_id }, {
        ctx.ws.id,
        ws2.id,
      })
    end)
  end
)

test(
  "thread.fork rejects cross-project targets and nil source project_id across workspaces",
  function()
    with_manage_ws("th-fork-cross-project", function(ctx)
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local repo_b = helpers.make_git_repo(ctx.run_dir, "repo-b")
      local ws_b = assert(workspace.open_default(repo_b, {
        silent = true,
        skip_git_cache_refresh = true,
      }))

      local session_dir = ctx.ws.root .. "/.pide/sessions"
      vim.fn.mkdir(session_dir, "p")
      local sf = session_dir .. "/xp_fork_a.jsonl"
      vim.fn.writefile({
        vim.json.encode({ type = "session", version = 3, id = "xp-fork-a", cwd = ctx.ws.root }),
        vim.json.encode({
          type = "message",
          id = "e1",
          parentId = vim.NIL,
          timestamp = "2026-01-01T00:00:00Z",
          message = { role = "user", content = { { type = "text", text = "root" } } },
        }),
        vim.json.encode({
          type = "message",
          id = "e2",
          parentId = "e1",
          timestamp = "2026-01-01T00:00:01Z",
          message = { role = "assistant", content = { { type = "text", text = "reply" } } },
        }),
      }, sf)

      local ta = assert(thread.create({ ws_id = ctx.ws.id, title = "SrcA", session_file = sf }))
      local b_sessions_before =
        vim.fn.globpath(ws_b.root .. "/.pide/sessions", "*.jsonl", false, true)

      local f_bad, f_err = thread.fork(ta.id, { target_ws_id = ws_b.id, from_entry_id = "e2" })
      assert(f_bad == nil)
      helpers.assert_eq(f_err, "Cross-project Fork is not supported")
      helpers.assert_eq(#thread.list(ws_b.id), 0)
      helpers.assert_eq(
        vim.fn.globpath(ws_b.root .. "/.pide/sessions", "*.jsonl", false, true),
        b_sessions_before
      )

      local saved_pid = ctx.ws.project_id
      ctx.on_cleanup("restore project_id", function()
        ctx.ws.project_id = saved_pid
      end)
      ctx.ws.project_id = nil
      ta.project_id = nil
      local f_nil, f_nil_err = thread.fork(ta.id, { target_ws_id = ws_b.id, from_entry_id = "e2" })
      assert(f_nil == nil)
      helpers.assert_eq(f_nil_err, "Cross-project Fork is not supported")

      local f_same = assert(thread.fork(ta.id, { target_ws_id = ctx.ws.id, from_entry_id = "e2" }))
      helpers.assert_eq({ f_same.ws_id, f_same.fork_entry_id }, { ctx.ws.id, "e2" })
    end)
  end
)

test(
  "thread.update_handoff updates handoff fields, persists, and enforces writable workspace",
  function()
    with_manage_ws("th-update-handoff", function(ctx)
      local thread = require("pide.thread")
      local th = assert(thread.create({ ws_id = ctx.ws.id, title = "HandoffTarget" }))
      local plan_path = ".pide/plans/" .. th.id .. ".md"
      local pkg = { version = 1, execution = { plan_doc_path = plan_path } }

      local updated, err = thread.update_handoff(th.id, {
        handoff_context = "Synced context",
        handoff_package = pkg,
      })
      assert(err == nil)
      helpers.assert_eq(updated, th)
      pkg.execution.plan_doc_path = "mutated-externally"
      helpers.assert_eq(
        { th.handoff_context, th.handoff_injected, th.handoff_package.execution.plan_doc_path },
        { "Synced context", false, plan_path }
      )

      local disk = assert(ctx.ws.store:read_json("threads.json"))
      helpers.assert_eq(disk.threads[1].handoff_package.execution.plan_doc_path, plan_path)

      local miss, miss_err = thread.update_handoff("missing-thread", { handoff_context = "nope" })
      assert(miss == nil)
      helpers.assert_contains(miss_err, "unknown thread")

      ctx.on_cleanup("restore read_only", function()
        ctx.ws.store.read_only = false
      end)
      ctx.ws.store.read_only = true
      local ro_res, ro_err = thread.update_handoff(th.id, { handoff_context = "blocked" })
      ctx.ws.store.read_only = false
      assert(ro_res == nil)
      helpers.assert_eq({ ro_err, th.handoff_context }, { "read_only", "Synced context" })
    end)
  end
)

test(
  "thread.create rejects explicit unknown ws_id without falling back to active workspace",
  function()
    with_manage_ws("th-unknown-ws", function(ctx)
      local thread = require("pide.thread")
      local bad, err = thread.create({ ws_id = "ws-does-not-exist", title = "WrongWS" })
      assert(bad == nil)
      helpers.assert_contains(tostring(err), "not found")
      helpers.assert_eq(#thread.list(ctx.ws.id), 0)
      helpers.assert_eq(vim.fn.filereadable(ctx.repo .. "/.pide/threads.json"), 0)
    end)
  end
)

test("unloaded threads.json blocks writes until restore_workspace succeeds", function()
  with_manage_ws("th-unloaded-guard", function(ctx)
    local pide = require("pide")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    helpers.assert_eq(thread.index_state(ctx.ws.id), "empty")
    local t1 = assert(thread.create({ ws_id = ctx.ws.id, title = "PersistedOne" }))
    helpers.assert_eq(thread.index_state(ctx.ws.id), "loaded")
    local saved_raw = helpers.read_file(ctx.repo .. "/.pide/threads.json")

    -- Without pide.setup(), workspace open leaves threads unloaded and write-protected.
    pide.reset_all()
    local ws2 = assert(workspace.open_default(ctx.repo, {
      silent = true,
      skip_git_cache_refresh = true,
    }))
    helpers.assert_eq(thread.index_state(ws2.id), "unloaded")
    local blocked, block_err = thread.create({ ws_id = ws2.id, title = "ClobberAttempt" })
    assert(blocked == nil)
    helpers.assert_contains(tostring(block_err), "unloaded")
    helpers.assert_eq(helpers.read_file(ctx.repo .. "/.pide/threads.json"), saved_raw)

    local restored = assert(thread.restore_workspace(ws2))
    helpers.assert_eq({ #restored, restored[1].id, thread.index_state(ws2.id) }, {
      1,
      t1.id,
      "loaded",
    })
    local t2 = assert(thread.create({ ws_id = ws2.id, title = "PersistedTwo" }))
    helpers.assert_eq({ #thread.list(ws2.id), t2.title }, { 2, "PersistedTwo" })
  end)
end)

test("corrupt threads.json blocks writes and preserves disk payload", function()
  with_manage_ws("th-corrupt-guard", function(ctx)
    local pide = require("pide")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    for _, bad_payload in ipairs({
      "{not-json",
      vim.json.encode({ version = 99, threads = {} }),
      vim.json.encode({ threads = { { id = "dup" }, { id = "dup" } } }),
    }) do
      pide.reset_all()
      pide.setup({ agent = { command = ctx.cmd } })
      vim.fn.mkdir(ctx.repo .. "/.pide", "p")
      vim.fn.writefile({ bad_payload }, ctx.repo .. "/.pide/threads.json")
      local corrupt_raw = helpers.read_file(ctx.repo .. "/.pide/threads.json")
      local ws_bad = assert(workspace.open_default(ctx.repo, {
        silent = true,
        skip_git_cache_refresh = true,
      }))
      local bad_res, bad_err = thread.restore_workspace(ws_bad)
      local state = thread.index_state(ws_bad.id)
      helpers.assert_eq({ #bad_res, type(bad_err), state }, { 0, "string", "corrupt" })
      local c_th, c_err = thread.create({ ws_id = ws_bad.id, title = "BlockedByCorrupt" })
      assert(c_th == nil)
      helpers.assert_eq(type(c_err), "string")
      helpers.assert_eq(helpers.read_file(ctx.repo .. "/.pide/threads.json"), corrupt_raw)
    end
  end)
end)

test("reset_all flushes pending debounced thread draft and preserves threads.json", function()
  with_manage_ws("th-reset-flush", function(ctx)
    local pide = require("pide")
    local thread = require("pide.thread")

    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "DraftSurvivor" }))
    local _ = assert(thread.update_draft(th.id, "pending draft before reset"))

    pide.reset_all()
    pide.reset_all()
    vim.wait(100)

    local after = assert(vim.json.decode(helpers.read_file(ctx.repo .. "/.pide/threads.json")))
    helpers.assert_eq(
      { #after.threads, after.threads[1].id, after.threads[1].composer_draft },
      { 1, th.id, "pending draft before reset" }
    )
  end)
end)

test("async debounced thread save failure notifies owning workspace and preserves disk", function()
  with_manage_ws("th-async-fail", function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "AsyncGuard" }))
    local disk_before = helpers.read_file(ctx.repo .. "/.pide/threads.json")

    local orig_write = ctx.ws.store.write_json
    ctx.on_cleanup("restore write_json", function()
      ctx.ws.store.write_json = orig_write
    end)
    ctx.ws.store.write_json = function()
      return false, "simulated async disk full"
    end

    local warnings, failed_events = {}, {}
    vim.notify = function(msg, level)
      table.insert(warnings, { msg = msg, level = level })
    end
    local unsub = thread.on_event(function(ev)
      if ev.type == "persist_failed" then
        table.insert(failed_events, ev)
      end
    end)
    ctx.on_cleanup("unsub persist_failed", unsub)

    local _ = assert(thread.update_draft(th.id, "unsaved in-memory draft"))
    helpers.wait_for(function()
      return #failed_events >= 1
    end, 1000, "persist_failed event should fire")
    ctx.ws.store.write_json = orig_write

    helpers.assert_eq(th.composer_draft, "unsaved in-memory draft")
    helpers.assert_eq(helpers.read_file(ctx.repo .. "/.pide/threads.json"), disk_before)
    helpers.assert_eq(failed_events[1].ws_id, ctx.ws.id)
    helpers.assert_contains(warnings[1].msg, ctx.ws.id)
  end)
end)

test("update_draft restores composer_draft when synchronous debounced save fails", function()
  with_manage_ws("th-draft-sync-fail", function(ctx)
    local thread = require("pide.thread")
    local th = assert(thread.create({ ws_id = ctx.ws.id, title = "DraftRollback" }))
    local _ = assert(thread.update_draft(th.id, "initial draft"))
    ctx.ws.store:flush()

    local orig_debounced = ctx.ws.store.write_json_debounced
    ctx.on_cleanup("restore write_json_debounced", function()
      ctx.ws.store.write_json_debounced = orig_debounced
    end)
    ctx.ws.store.write_json_debounced = function()
      return false, "simulated sync debounced error"
    end
    local ok, err = thread.update_draft(th.id, "rejected draft")
    ctx.ws.store.write_json_debounced = orig_debounced

    helpers.assert_eq({ ok, err, th.composer_draft }, {
      false,
      "simulated sync debounced error",
      "initial draft",
    })
  end)
end)

test("legacy threads.json normalizes nested refs without rewriting on open", function()
  with_manage_ws("th-legacy-refs", function(ctx)
    local pide = require("pide")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    local _ = assert(ctx.ws.store:write_json("threads.json", {
      threads = {
        {
          id = "t-legacy-same",
          ws_id = "ws-default-old-1",
          title = "Legacy Same",
          status = "idle",
          target_workspace_id = "ws-default-old-1",
          messages = {},
          queue = {
            steering = {},
            follow_up = {
              {
                id = "q1",
                lane = "follow_up",
                text = "legacy queued batch",
                comment_ids = { "C-1", "C-2" },
                comment_dispatches = {
                  { id = "C-1", ws_id = "ws-default-old-1", mode = "initial", prev_text = "same" },
                  { id = "C-2", ws_id = "ws-default-old-2", mode = "initial", prev_text = "cross" },
                },
              },
            },
            system = {},
          },
        },
        {
          id = "t-legacy-cross",
          ws_id = "ws-default-old-1",
          title = "Legacy Cross Target",
          status = "idle",
          target_workspace_id = "ws-default-old-2",
          messages = {},
        },
      },
    }))
    local raw_legacy = helpers.read_file(ctx.repo .. "/.pide/threads.json")

    ctx.ws.store:close()
    helpers.reset_all_modules()
    pide.setup({ agent = { command = ctx.cmd } })
    local ws2 = assert(workspace.open_default(ctx.repo, {
      silent = true,
      skip_git_cache_refresh = true,
    }))
    local restored = assert(thread.restore_workspace(ws2))
    helpers.assert_eq(#restored, 2)
    helpers.assert_eq(helpers.read_file(ctx.repo .. "/.pide/threads.json"), raw_legacy)

    local t_same = assert(thread.get("t-legacy-same"))
    local t_cross = assert(thread.get("t-legacy-cross"))
    helpers.assert_eq(t_same.target_workspace_id, ws2.id)
    helpers.assert_eq(workspace.same_origin(t_same.target_workspace_origin, ws2), true)
    assert(t_cross.target_workspace_id == nil)
    helpers.assert_eq(t_cross.target_workspace_unverified, true)

    local d_same = t_same.historical_queue[1].comment_dispatches[1]
    local d_cross = t_same.historical_queue[1].comment_dispatches[2]
    helpers.assert_eq(
      { workspace.same_origin(d_same.source_origin, ws2), d_same.ws_id },
      { true, ws2.id }
    )
    helpers.assert_eq(
      { d_cross.origin_unverified, d_cross.legacy_ws_id },
      { true, "ws-default-old-2" }
    )

    ws2.store:close()
    helpers.assert_eq(helpers.read_file(ctx.repo .. "/.pide/threads.json"), raw_legacy)
  end)
end)

test("unknown future threads.json version fails closed without overwriting", function()
  with_manage_ws("th-future-ver", function(ctx)
    local pide = require("pide")
    local thread = require("pide.thread")
    local workspace = require("pide.workspace")

    ctx.ws.store:close()
    helpers.reset_all_modules()
    pide.setup({ agent = { command = ctx.cmd } })

    vim.fn.writefile(
      { vim.json.encode({ version = 2, threads = {} }) },
      ctx.repo .. "/.pide/threads.json"
    )
    local saved_future = helpers.read_file(ctx.repo .. "/.pide/threads.json")
    local ws2 = assert(workspace.open_default(ctx.repo, {
      silent = true,
      skip_git_cache_refresh = true,
    }))
    local bad_res, bad_err = thread.restore_workspace(ws2)
    helpers.assert_eq({ #bad_res, type(bad_err) }, { 0, "string" })
    local created, c_err = thread.create({ ws_id = ws2.id, title = "Blocked" })
    assert(created == nil)
    helpers.assert_eq(type(c_err), "string")
    helpers.assert_eq(helpers.read_file(ctx.repo .. "/.pide/threads.json"), saved_future)
  end)
end)

test(
  "moved directory restore keeps thread origin unverified and refuses legacy rebinding",
  function()
    with_manage_ws("th-moved-dir", function(ctx)
      local pide = require("pide")
      local thread = require("pide.thread")
      local workspace = require("pide.workspace")

      local old_ws_id = ctx.ws.id
      local old_origin = assert(workspace.origin_of(ctx.ws))
      local opaque_closure = {
        execution_workspace_id = "ws-opaque-9",
        execution_file = "app.lua",
        execution_range = { start_line = 1, end_line = 1 },
        cross_workspace = true,
      }
      local _ = assert(ctx.ws.store:write_json("threads.json", {
        threads = {
          {
            id = "t-moved-1",
            ws_id = old_ws_id,
            project_id = old_origin.project_id,
            workspace_origin = old_origin,
            title = "Moved Thread",
            status = "idle",
            target_workspace_id = old_ws_id,
            messages = {},
            queue = {
              steering = {},
              follow_up = {
                {
                  id = "q1",
                  lane = "follow_up",
                  text = "moved queued batch",
                  comment_ids = { "C-1" },
                  comment_dispatches = {
                    {
                      id = "C-1",
                      ws_id = old_ws_id,
                      mode = "initial",
                      prev_text = "moved",
                      prev_review_closure = opaque_closure,
                    },
                  },
                },
              },
              system = {},
            },
          },
        },
      }))

      ctx.ws.store:close()
      helpers.reset_all_modules()
      vim.cmd("silent! cd " .. vim.fn.fnameescape(ctx.run_dir))
      vim.cmd("silent! tcd " .. vim.fn.fnameescape(ctx.run_dir))
      local moved_repo = ctx.run_dir .. "/repo-moved"
      local _ = assert(os.rename(ctx.repo, moved_repo))

      pide.setup({ agent = { command = ctx.cmd } })
      local ws2 = assert(workspace.open_default(moved_repo, {
        silent = true,
        skip_git_cache_refresh = true,
      }))
      local _ = assert(thread.restore_workspace(ws2))

      local th = assert(thread.get("t-moved-1"))
      helpers.assert_eq(th.workspace_origin_unverified, true)
      helpers.assert_eq(workspace.same_origin(th.workspace_origin, old_origin), true)
      helpers.assert_eq({ th.target_workspace_unverified, th.legacy_target_workspace_id }, {
        true,
        old_ws_id,
      })

      local d = assert(th.historical_queue[1].comment_dispatches[1])
      helpers.assert_eq({ d.origin_unverified, d.legacy_ws_id }, { true, old_ws_id })
      helpers.assert_eq(d.prev_review_closure, opaque_closure)
    end)
  end
)

suite.run()
