local util = require("pide.util")

local FLOAT_OPTS = { relative = "editor", row = 0, col = 0, width = 8, height = 2 }

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test("emitter emit delivers payload to listeners in registration order", function()
  local em = util.new_emitter()
  local log = {}
  em.on(function(a, b)
    table.insert(log, { "first", a, b })
  end)
  em.on(function(a, b)
    table.insert(log, { "second", a, b })
  end)
  em.emit("x", 1)
  assert(#log == 2)
  assert(log[1][1] == "first" and log[1][2] == "x" and log[1][3] == 1)
  assert(log[2][1] == "second" and log[2][2] == "x" and log[2][3] == 1)
end)

test("emitter unsubscribe removes every match and is idempotent", function()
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
  assert(calls == 2 and other == 1)
  unsub()
  em.emit()
  assert(calls == 2 and other == 2, "unsubscribe must remove every duplicate match")
  unsub()
  unsub()
  em.emit()
  assert(calls == 2 and other == 3, "repeated unsubscribe must stay a no-op")
  unsub_other()
  em.emit()
  assert(calls == 2 and other == 3)
end)

test("emitter emit iterates a listener snapshot taken before dispatch", function()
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
  assert(#log == 2 and log[1] == "first" and log[2] == "second")
  em.emit()
  assert(#log == 4 and log[3] == "second" and log[4] == "late")
end)

test("emitter emit pcall-wraps each listener and returns listener errors", function()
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
  assert(type(errs) == "table" and #errs == 1 and errs[1]:find("listener exploded", 1, true))
  assert(#got == 1 and got[1] == "x")

  em.clear()
  em.on(function(v)
    table.insert(got, v)
  end)
  assert(em.emit("y") == nil, "emit must return nil when no listener fails")
  assert(#got == 2 and got[2] == "y")
end)

test("emitter clear drops all listeners and the registry stays usable", function()
  local em = util.new_emitter()
  local calls = 0
  em.on(function()
    calls = calls + 1
  end)
  em.clear()
  em.emit()
  assert(calls == 0)
  em.on(function()
    calls = calls + 1
  end)
  em.emit()
  assert(calls == 1)
end)

test("disposables dispose runs cleanups in reverse order and is idempotent", function()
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
  assert(#log == 3 and log[1] == "c" and log[2] == "b" and log[3] == "a")
  d.dispose()
  assert(#log == 3, "a second dispose must be a no-op")
end)

test("disposables add accepts a list of functions", function()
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
  assert(#log == 2 and log[1] == "y" and log[2] == "x")
end)

test("disposables dispose stays idempotent when a cleanup errors", function()
  local d = util.new_disposables()
  local ran = {}
  d.add(function()
    table.insert(ran, "first")
  end)
  d.add(function()
    error("cleanup failed")
  end)
  local ok, err = pcall(d.dispose)
  assert(not ok and tostring(err):find("cleanup failed", 1, true))
  assert(#ran == 0, "reverse order runs the erroring entry first, aborting the rest")
  assert(pcall(d.dispose), "dispose must stay idempotent after an error")
  assert(#ran == 0)
end)

test("is_valid_win_in_tab accepts only live windows in the given tab", function()
  local tab1 = vim.api.nvim_get_current_tabpage()
  local win1 = vim.api.nvim_get_current_win()
  assert(util.is_valid_win_in_tab(win1, tab1) == true)
  assert(util.is_valid_win_in_tab(nil, tab1) == false)

  vim.cmd("tabnew")
  local tab2 = vim.api.nvim_get_current_tabpage()
  local win2 = vim.api.nvim_get_current_win()
  assert(util.is_valid_win_in_tab(win2, tab2) == true)
  assert(util.is_valid_win_in_tab(win1, tab2) == false, "window of another tab must not match")

  vim.cmd("tabclose!")
  assert(util.is_valid_win_in_tab(win2, tab2) == false, "closed tab windows must be rejected")
end)

test("is_floating_win separates floating windows from regular splits", function()
  local buf = vim.api.nvim_create_buf(false, true)
  local float = vim.api.nvim_open_win(buf, false, FLOAT_OPTS)
  assert(util.is_floating_win(float) == true)
  assert(util.is_floating_win(vim.api.nvim_get_current_win()) == false)
  vim.api.nvim_win_close(float, true)
  vim.api.nvim_buf_delete(buf, { force = true })
end)

test("non_empty keeps the string-or-nil coercion used by call sites", function()
  assert(util.non_empty("x") == "x")
  assert(util.non_empty("  ") == "  ")
  assert(util.non_empty("") == nil)
  assert(util.non_empty(nil) == nil)
  assert(util.non_empty(0) == nil)
end)

test("clamp bounds a value into the inclusive range", function()
  assert(util.clamp(5, 1, 10) == 5)
  assert(util.clamp(0, 1, 10) == 1)
  assert(util.clamp(99, 1, 10) == 10)
end)

test("click_seg builds the winbar click segment", function()
  local seg = [[%3@v:lua.require'pide.ui'._click_x@Lbl%X]]
  assert(util.click_seg("pide.ui", "_click_x", 3, "Lbl") == seg)
end)

test("write_readonly_lines rewrites the whole buffer and restores the read-only state", function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].filetype = "markdown"
  util.write_readonly_lines(buf, { "one", "two" })
  assert(vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == "one")
  assert(vim.api.nvim_buf_line_count(buf) == 2)
  assert(vim.bo[buf].modifiable == false and vim.bo[buf].modified == false)
  assert(vim.bo[buf].buftype == "nofile" and vim.bo[buf].filetype == "markdown")

  util.write_readonly_lines(buf, { "three" })
  assert(vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == "three")
  assert(vim.api.nvim_buf_line_count(buf) == 1)
  assert(vim.bo[buf].modifiable == false and vim.bo[buf].modified == false)
  vim.api.nvim_buf_delete(buf, { force = true })
end)

test("safe_close_win closes live windows and stays silent on dead handles", function()
  local buf = vim.api.nvim_create_buf(false, true)
  local float = vim.api.nvim_open_win(buf, false, FLOAT_OPTS)
  util.safe_close_win(float)
  assert(not vim.api.nvim_win_is_valid(float))

  local last = vim.api.nvim_get_current_win()
  util.safe_close_win(last)
  assert(vim.api.nvim_win_is_valid(last), "E444 on the last window must be swallowed")

  util.safe_close_win(float)
  util.safe_close_win(nil)
  vim.api.nvim_buf_delete(buf, { force = true })
end)

test("safe_delete_buf force-deletes live buffers and stays silent on dead handles", function()
  local buf = vim.api.nvim_create_buf(false, true)
  util.safe_delete_buf(buf)
  assert(not vim.api.nvim_buf_is_valid(buf))

  util.safe_delete_buf(buf)
  util.safe_delete_buf(nil)
end)

for _, t in ipairs(tests) do
  local ok, err = pcall(t.fn)
  if not ok then
    io.stderr:write(string.format("FAIL: %s\n%s\n", t.name, tostring(err)))
    vim.cmd("cquit 1")
  end
  print("PASS: " .. t.name)
end

print(string.format("util primitive tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
