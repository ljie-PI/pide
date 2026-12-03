--- Top-level configuration and L4 composition root for pide.nvim.
local config = require("pide.config")
local lifecycle = require("pide.lifecycle")

local M = {}

M.config = config.get()
M.normalize_command = config.normalize_command

local registered = false

-- Register domains bottom-up so enable runs bottom-up and reset_all runs top-down in exact reverse.
local function ensure_registered()
  if registered then
    return
  end
  registered = true

  lifecycle.register({
    name = "workspace",
    reset = function()
      require("pide.workspace").reset()
    end,
  })
  lifecycle.register({
    name = "thread",
    reset = function()
      require("pide.thread").reset()
    end,
  })
  lifecycle.register({
    name = "ui_internals",
    enable = function()
      require("pide.tabline").enable()
    end,
    reset = function()
      require("pide.thread_tree").reset()
      require("pide.view_stack").reset()
      require("pide.nav").reset()
      require("pide.floats").reset()
      require("pide.views").reset()
      require("pide.tabline").reset()
      require("pide.thread_actions").reset()
      require("pide.buffers").reset()
    end,
  })
  lifecycle.register({
    name = "ui_actions",
    enable = function()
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
    end,
    reset = function()
      require("pide.ui").reset()
    end,
  })
  lifecycle.register({
    name = "comments",
    enable = function()
      require("pide.comment_anchors").enable()
      require("pide.comment_dispatch").enable()
      require("pide.comment_relocate").enable()
      require("pide.comment_dock").enable()
    end,
    reset = function()
      require("pide.comment_float").reset()
      require("pide.comment_dock").reset()
      require("pide.comment_dispatch").reset()
      require("pide.comment_relocate").reset()
      require("pide.comment_anchors").reset()
      require("pide.comments").reset()
    end,
  })
  lifecycle.register({
    name = "review",
    enable = function()
      require("pide.review").enable()
    end,
    reset = function()
      require("pide.review").reset()
    end,
  })
  lifecycle.register({
    name = "merge",
    reset = function()
      require("pide.merge_wizard").reset()
    end,
  })
  lifecycle.register({
    name = "menus",
    reset = function()
      require("pide.menus").reset()
    end,
  })
  lifecycle.register({
    name = "keys",
    enable = function(cfg)
      require("pide.keys").setup(cfg.keys)
    end,
    reset = function()
      require("pide.keys").reset()
    end,
  })
end

---@param opts? table
---@return table
function M.setup(opts)
  local merged = config.apply(opts)
  M.config = merged
  ensure_registered()
  local ok, errs = lifecycle.enable_all(merged)
  if not ok then
    error("pide.setup failed:\n  " .. table.concat(errs, "\n  "))
  end
  return M.config
end

function M.reset_all()
  ensure_registered()
  local ok, errs = lifecycle.reset_all()
  if not ok then
    error("pide.reset_all failed:\n  " .. table.concat(errs, "\n  "))
  end
end

return M
