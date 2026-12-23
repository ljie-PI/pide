local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local ui = require("pide.ui")

local suite = helpers.new_suite("ui list")

suite.test("list sorted_keys returns numeric keys in ascending order", function()
  local keys = ui.list.sorted_keys({ [7] = "b", [2] = "a", [11] = "c" })
  helpers.assert_eq(keys, { 2, 7, 11 })
end)

suite.test("list move_cursor wraps around a sparse row map and jumps from gaps", function()
  vim.cmd("enew")
  local buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "a", "b", "c", "d", "e", "f", "g" })
  local win = vim.api.nvim_get_current_win()
  local rows = { 2, 5, 7 }

  vim.api.nvim_win_set_cursor(win, { 5, 0 })
  ui.list.move_cursor(win, rows, 1)
  helpers.assert_eq(vim.api.nvim_win_get_cursor(win)[1], 7)
  ui.list.move_cursor(win, rows, 1)
  helpers.assert_eq(vim.api.nvim_win_get_cursor(win)[1], 2)
  ui.list.move_cursor(win, rows, -1)
  helpers.assert_eq(vim.api.nvim_win_get_cursor(win)[1], 7)

  -- A cursor sitting on a non-row line jumps to the next/previous row.
  vim.api.nvim_win_set_cursor(win, { 4, 0 })
  ui.list.move_cursor(win, rows, 1)
  helpers.assert_eq(vim.api.nvim_win_get_cursor(win)[1], 5)
  vim.api.nvim_win_set_cursor(win, { 4, 0 })
  ui.list.move_cursor(win, rows, -1)
  helpers.assert_eq(vim.api.nvim_win_get_cursor(win)[1], 2)

  ui.list.move_cursor(win, {}, 1)
  helpers.assert_eq(vim.api.nvim_win_get_cursor(win)[1], 2)
end)

suite.test("list move_cursor_line clamps to the buffer range", function()
  vim.cmd("enew")
  local buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "a", "b", "c" })
  local win = vim.api.nvim_get_current_win()
  ui.list.move_cursor_line(win, buf, -5)
  helpers.assert_eq(vim.api.nvim_win_get_cursor(win)[1], 1)
  ui.list.move_cursor_line(win, buf, 10)
  helpers.assert_eq(vim.api.nvim_win_get_cursor(win)[1], 3)
end)

suite.test("list clamp_index bounds selection and defaults a nonpositive current to one", function()
  helpers.assert_eq(ui.list.clamp_index(5, 1, -1), 1)
  helpers.assert_eq(ui.list.clamp_index(5, 5, 1), 5)
  helpers.assert_eq(ui.list.clamp_index(5, 2, 1), 3)
  helpers.assert_eq(ui.list.clamp_index(5, 0, 1), 2)
  helpers.assert_eq(ui.list.clamp_index(0, 3, 1), 1)
end)

suite.test("list highlight_range marks the inclusive row range with the group", function()
  vim.cmd("enew")
  local buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "a", "b", "c", "d" })
  local ns = vim.api.nvim_create_namespace("test_list_highlight")
  ui.list.highlight_range(buf, ns, 2, 3, "Visual")
  local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {})
  helpers.assert_eq(#marks, 2)
  helpers.assert_eq(marks[1][2], 1)
  helpers.assert_eq(marks[2][2], 2)
end)

suite.test(
  "list render_readonly writes lines read-only and clamps cursor when current row is deleted",
  function()
    vim.cmd("enew")
    local buf = vim.api.nvim_get_current_buf()
    local win = vim.api.nvim_get_current_win()

    local ok = ui.list.render_readonly(buf, win, {
      "Header",
      "------",
      "item A",
      "item B",
      "item C",
    }, { [3] = "a", [4] = "b", [5] = "c" })
    helpers.assert_eq(ok, true)
    helpers.assert_eq(vim.bo[buf].modifiable, false)
    helpers.assert_eq(vim.api.nvim_win_get_cursor(win)[1], 3)

    vim.api.nvim_win_set_cursor(win, { 4, 0 })
    assert(ui.list.render_readonly(buf, win, {
      "Header",
      "------",
      "item A",
      "-- Historical --",
      "item C",
    }, { [3] = "a", [5] = "c" }))
    helpers.assert_eq(vim.api.nvim_win_get_cursor(win)[1], 5)

    assert(ui.list.render_readonly(buf, win, {
      "Header",
      "------",
      "item A",
      "(footer)",
    }, { [3] = "a" }))
    helpers.assert_eq(vim.api.nvim_win_get_cursor(win)[1], 3)

    assert(ui.list.render_readonly(buf, win, {
      "Header",
      "  (empty)",
    }, {}))
    helpers.assert_eq(vim.api.nvim_win_get_cursor(win)[1], 2)
    helpers.assert_eq(vim.bo[buf].modifiable, false)
  end
)

suite.run()
