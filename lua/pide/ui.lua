--- Minimal public UI facade exposing typed action configuration and statusline callbacks.
local ui_actions = require("pide.ui_actions")

local M = {}

M.configure_actions = ui_actions.configure

-- Statusline `%@` click handlers receive `(minwid, clicks, button, mods)`; discard them.
function M._click_more_menu()
  return ui_actions.invoke("open_more_menu")
end

function M._click_model_picker()
  return ui_actions.invoke("open_model_picker")
end

function M._click_comments()
  return ui_actions.invoke("toggle_comments")
end

function M.reset()
  ui_actions.reset()
end

return M
