--- Top-level configuration and entrypoint for pide.nvim.
local config = require("pide.config")

local M = {}

M.config = config.get()
M.normalize_command = config.normalize_command

---@param opts? table
---@return table
function M.setup(opts)
  local merged = config.apply(opts)
  M.config = merged
  require("pide.ui").configure_actions({
    open_more_menu = function(thread_id)
      return require("pide.menus").open_more_menu(thread_id)
    end,
    open_model_picker = function(thread_id)
      return require("pide.menus").open_model_picker(thread_id)
    end,
    open_merge = function()
      return require("pide.keys").dispatch_key("m")
    end,
    toggle_comments = function()
      return require("pide.comment_dock").toggle()
    end,
    format_comments_badge = function(th)
      return require("pide.comment_dock").winbar_segment(th)
    end,
  })
  require("pide.tabline").enable()
  require("pide.keys").setup(merged.keys)
  require("pide.comment_anchors").enable()
  require("pide.comment_dispatch").enable()
  require("pide.comment_relocate").enable()
  require("pide.comment_dock").enable()
  require("pide.review").enable()
  require("pide.views").set_comments_winbar_provider(function(th)
    return require("pide.comment_dock").winbar_segment(th)
  end)
  return M.config
end

return M
