--- Pure single-line winbar formatting for wide and narrow `:PideReview` Diff windows.
local util = require("pide.util")

local M = {}

local DEFAULT_HANDLERS = {
  module = "pide.review",
  toggle_side = "_toggle_side",
  next_file = "_next_file",
  prev_file = "_prev_file",
  close = "_close",
}

---@class PideReviewClickHandlers
---@field module? string
---@field toggle_side? string
---@field next_file? string
---@field prev_file? string
---@field close? string

---@class PideReviewWinbarOpts
---@field mode "wide"|"narrow"
---@field side "base"|"modified"
---@field file string
---@field status? string
---@field idx integer
---@field total integer
---@field base_ref string
---@field width? integer
---@field handlers? PideReviewClickHandlers

local function click_seg(mod, fn, text)
  return string.format("%%0@v:lua.require'%s'.%s@%s%%X", mod, fn, text)
end

---@param opts PideReviewWinbarOpts
---@return string
function M.format_winbar(opts)
  local h = opts.handlers or DEFAULT_HANDLERS
  local mod = h.module or DEFAULT_HANDLERS.module
  local short_sha = tostring(opts.base_ref or ""):sub(1, 7)
  local side_label = opts.side == "base" and string.format("Base (%s)", short_sha) or "Modified"
  local idx_tag = string.format("[%d/%d]", opts.idx, opts.total)
  local status_tag = (type(opts.status) == "string" and opts.status ~= "")
      and string.format("[%s] ", opts.status)
    or ""

  local nav_right = click_seg(mod, h.prev_file or DEFAULT_HANDLERS.prev_file, " < ")
    .. click_seg(mod, h.next_file or DEFAULT_HANDLERS.next_file, " > ")
    .. click_seg(mod, h.close or DEFAULT_HANDLERS.close, " × ")

  local reserved = (opts.mode == "narrow" and 48 or 46) + #status_tag
  local max_name = math.max(10, (opts.width or 80) - reserved)
  local display_file = util.escape_statusline(util.truncate_display_width(opts.file, max_name))

  if opts.mode == "narrow" then
    local toggle_seg =
      click_seg(mod, h.toggle_side or DEFAULT_HANDLERS.toggle_side, " Base ⇄ Modified ")
    return string.format(
      " %s %s%s · %s · %s%%=%s",
      idx_tag,
      util.escape_statusline(status_tag),
      display_file,
      util.escape_statusline(side_label),
      toggle_seg,
      nav_right
    )
  end

  local hint = opts.side == "base" and " · ]f/[f · q exit" or ""
  return string.format(
    " %s %s%s · %s%s%%=%s",
    idx_tag,
    util.escape_statusline(status_tag),
    display_file,
    util.escape_statusline(side_label),
    hint,
    nav_right
  )
end

return M
