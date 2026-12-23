local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local util = require("pide.util")

local FLOAT_OPTS = { relative = "editor", row = 0, col = 0, width = 8, height = 2 }
local suite = helpers.new_suite("util primitive")

suite.test("emitter emit delivers payload to listeners in registration order", function()
  local em = util.new_emitter()
  local log = {}
  em.on(function(a, b)
    table.insert(log, { "first", a, b })
  end)
  em.on(function(a, b)
    table.insert(log, { "second", a, b })
  end)
  em.emit("x", 1)
  helpers.assert_eq(log, { { "first", "x", 1 }, { "second", "x", 1 } })
end)

suite.test("emitter unsubscribe removes every match and is idempotent", function()
  local em = util.new_emitter()
  local calls, other = 0, 0
  local fn = function()
    calls = calls + 1
  end
  local unsub = em.on(fn)
  em.on(fn)
  local unsub_other = em.on(function()
    other = other + 1
  end)
  em.emit()
  helpers.assert_eq({ calls, other }, { 2, 1 })
  unsub()
  em.emit()
  helpers.assert_eq({ calls, other }, { 2, 2 }, "unsubscribe must remove every duplicate match")
  unsub()
  unsub()
  em.emit()
  helpers.assert_eq({ calls, other }, { 2, 3 }, "repeated unsubscribe must stay a no-op")
  unsub_other()
  em.emit()
  helpers.assert_eq({ calls, other }, { 2, 3 })
end)

suite.test("emitter emit iterates a listener snapshot taken before dispatch", function()
  local em = util.new_emitter()
  local log = {}
  local unsub_first
  unsub_first = em.on(function()
    table.insert(log, "first")
    unsub_first()
    em.on(function()
      table.insert(log, "late")
    end)
  end)
  em.on(function()
    table.insert(log, "second")
  end)
  em.emit()
  helpers.assert_eq(log, { "first", "second" })
  em.emit()
  helpers.assert_eq(log, { "first", "second", "second", "late" })
end)

suite.test("emitter emit pcall-wraps each listener and returns listener errors", function()
  local em = util.new_emitter()
  local got = {}
  em.on(function()
    error("listener exploded")
  end)
  em.on(function(v)
    table.insert(got, v)
  end)
  local ok, errs = pcall(em.emit, "x")
  assert(ok, "emit must not propagate listener errors")
  helpers.assert_eq(#errs, 1)
  helpers.assert_contains(errs[1], "listener exploded")
  helpers.assert_eq(got, { "x" })

  em.clear()
  em.on(function(v)
    table.insert(got, v)
  end)
  helpers.assert_eq(em.emit("y"), nil, "emit must return nil when no listener fails")
  helpers.assert_eq(got, { "x", "y" })
end)

suite.test("emitter clear drops all listeners and the registry stays usable", function()
  local em = util.new_emitter()
  local calls = 0
  em.on(function()
    calls = calls + 1
  end)
  em.clear()
  em.emit()
  helpers.assert_eq(calls, 0)
  em.on(function()
    calls = calls + 1
  end)
  em.emit()
  helpers.assert_eq(calls, 1)
end)

suite.test("disposables dispose runs cleanups in reverse order and is idempotent", function()
  local d = util.new_disposables()
  local log = {}
  d.add(function()
    table.insert(log, "a")
  end)
  d.add(function()
    table.insert(log, "b")
  end)
  d.add(function()
    table.insert(log, "c")
  end)
  d.dispose()
  helpers.assert_eq(log, { "c", "b", "a" })
  d.dispose()
  helpers.assert_eq(#log, 3, "a second dispose must be a no-op")
end)

suite.test("disposables add accepts a list of functions", function()
  local d = util.new_disposables()
  local log = {}
  d.add({
    function()
      table.insert(log, "x")
    end,
    function()
      table.insert(log, "y")
    end,
  })
  d.dispose()
  helpers.assert_eq(log, { "y", "x" })
end)

suite.test("disposables dispose stays idempotent when a cleanup errors", function()
  local d = util.new_disposables()
  local ran = {}
  d.add(function()
    table.insert(ran, "first")
  end)
  d.add(function()
    error("cleanup failed")
  end)
  local ok, err = pcall(d.dispose)
  helpers.assert_eq(ok, false)
  helpers.assert_contains(tostring(err), "cleanup failed")
  helpers.assert_eq(#ran, 0, "reverse order runs the erroring entry first, aborting the rest")
  assert(pcall(d.dispose), "dispose must stay idempotent after an error")
  helpers.assert_eq(#ran, 0)
end)

suite.test("is_valid_win_in_tab accepts only live windows in the given tab", function()
  local tab1 = vim.api.nvim_get_current_tabpage()
  local win1 = vim.api.nvim_get_current_win()
  helpers.assert_eq(util.is_valid_win_in_tab(win1, tab1), true)
  helpers.assert_eq(util.is_valid_win_in_tab(nil, tab1), false)

  vim.cmd("tabnew")
  local tab2 = vim.api.nvim_get_current_tabpage()
  local win2 = vim.api.nvim_get_current_win()
  helpers.assert_eq(util.is_valid_win_in_tab(win2, tab2), true)
  helpers.assert_eq(
    util.is_valid_win_in_tab(win1, tab2),
    false,
    "window of another tab must not match"
  )

  vim.cmd("tabclose!")
  helpers.assert_eq(
    util.is_valid_win_in_tab(win2, tab2),
    false,
    "closed tab windows must be rejected"
  )
end)

suite.test("is_floating_win separates floating windows from regular splits", function()
  local buf = vim.api.nvim_create_buf(false, true)
  local float = nil
  local ok, err = pcall(function()
    float = vim.api.nvim_open_win(buf, false, FLOAT_OPTS)
    helpers.assert_eq(util.is_floating_win(float), true)
    helpers.assert_eq(util.is_floating_win(vim.api.nvim_get_current_win()), false)
  end)
  helpers.finalize(ok, err, {
    function()
      util.safe_close_win(float)
      util.safe_delete_buf(buf)
    end,
  })
end)

suite.test("non_empty keeps the string-or-nil coercion used by call sites", function()
  helpers.assert_eq(util.non_empty("x"), "x")
  helpers.assert_eq(util.non_empty("  "), "  ")
  helpers.assert_eq(util.non_empty(""), nil)
  helpers.assert_eq(util.non_empty(nil), nil)
  helpers.assert_eq(util.non_empty(0), nil)
end)

suite.test("clamp bounds a value into the inclusive range", function()
  helpers.assert_eq(util.clamp(5, 1, 10), 5)
  helpers.assert_eq(util.clamp(0, 1, 10), 1)
  helpers.assert_eq(util.clamp(99, 1, 10), 10)
end)

suite.test("click_seg builds the winbar click segment", function()
  local seg = [[%3@v:lua.require'pide.ui'._click_x@Lbl%X]]
  helpers.assert_eq(util.click_seg("pide.ui", "_click_x", 3, "Lbl"), seg)
end)

suite.test(
  "write_readonly_lines rewrites the whole buffer and restores the read-only state",
  function()
    local buf = vim.api.nvim_create_buf(false, true)
    local ok, err = pcall(function()
      vim.bo[buf].buftype = "nofile"
      vim.bo[buf].filetype = "markdown"
      util.write_readonly_lines(buf, { "one", "two" })
      helpers.assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "one", "two" })
      helpers.assert_eq(vim.bo[buf].modifiable, false)
      helpers.assert_eq(vim.bo[buf].modified, false)
      helpers.assert_eq(vim.bo[buf].buftype, "nofile")
      helpers.assert_eq(vim.bo[buf].filetype, "markdown")

      util.write_readonly_lines(buf, { "three" })
      helpers.assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "three" })
      helpers.assert_eq(vim.bo[buf].modifiable, false)
      helpers.assert_eq(vim.bo[buf].modified, false)
    end)
    helpers.finalize(ok, err, {
      function()
        util.safe_delete_buf(buf)
      end,
    })
  end
)

suite.test("safe_close_win closes live windows and stays silent on dead handles", function()
  local buf = vim.api.nvim_create_buf(false, true)
  local float = nil
  local ok, err = pcall(function()
    float = vim.api.nvim_open_win(buf, false, FLOAT_OPTS)
    util.safe_close_win(float)
    helpers.assert_eq(vim.api.nvim_win_is_valid(float), false)

    local last = vim.api.nvim_get_current_win()
    util.safe_close_win(last)
    assert(vim.api.nvim_win_is_valid(last), "E444 on the last window must be swallowed")

    util.safe_close_win(float)
    util.safe_close_win(nil)
  end)
  helpers.finalize(ok, err, {
    function()
      util.safe_close_win(float)
      util.safe_delete_buf(buf)
    end,
  })
end)

suite.test("safe_delete_buf force-deletes live buffers and stays silent on dead handles", function()
  local buf = vim.api.nvim_create_buf(false, true)
  util.safe_delete_buf(buf)
  helpers.assert_eq(vim.api.nvim_buf_is_valid(buf), false)

  util.safe_delete_buf(buf)
  util.safe_delete_buf(nil)
end)

suite.run()
