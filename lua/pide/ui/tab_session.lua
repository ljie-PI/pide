--- Thin TabClosed autocmd coordinator and single pide:// URI builder/parser.
local util = require("pide.util")

local M = {}

local URI_PREFIX = "pide://"

local tab_closed_augroup = nil
local tab_closed_emitter = util.new_emitter()

local function dispatch_tab_closed(ev)
  tab_closed_emitter.emit(tonumber(ev and ev.match))
end

local function ensure_augroup()
  if tab_closed_augroup then
    return
  end
  tab_closed_augroup = vim.api.nvim_create_augroup("PideTabSession", { clear = true })
  vim.api.nvim_create_autocmd("TabClosed", {
    group = tab_closed_augroup,
    callback = dispatch_tab_closed,
  })
end

---@param fn fun(closed_tabnr: integer|nil)
---@return fun() unsubscribe
function M.on_tab_closed(fn)
  assert(type(fn) == "function", "tab_session.on_tab_closed requires a function")
  ensure_augroup()
  -- Deferred unsubscribe: a listener unsubscribed mid-dispatch must be skipped for the
  -- rest of that round; the emitter snapshot would otherwise still call it.
  local entry = { fn = fn, active = true }
  local function wrapped(...)
    if entry.active then
      entry.fn(...)
    end
  end
  local remove = tab_closed_emitter.on(wrapped)
  return function()
    if not entry.active then
      return
    end
    entry.active = false
    remove()
  end
end

-- Neovim TabClosed reports 1-based tabpagenr in ev.match rather than a tabpage handle,
-- so tab-keyed maps prune closed entries by checking handle validity.
---@param tbl table<integer, any>
---@param on_prune? fun(tab: integer, value: any)
function M.prune_invalid_tabs(tbl, on_prune)
  local pruned = nil
  for tab, value in pairs(tbl) do
    if not vim.api.nvim_tabpage_is_valid(tab) then
      tbl[tab] = nil
      if type(on_prune) == "function" then
        pruned = pruned or {}
        table.insert(pruned, { tab = tab, value = value })
      end
    end
  end
  if pruned then
    for _, item in ipairs(pruned) do
      pcall(on_prune, item.tab, item.value)
    end
  end
end

---@param kind string
---@param id? string|integer
---@return string
function M.make_uri(kind, id)
  if id == nil or id == "" then
    return URI_PREFIX .. kind
  end
  return URI_PREFIX .. kind .. "/" .. tostring(id)
end

---@param thread_id string
---@return string
function M.thread_uri(thread_id)
  return M.make_uri("thread", thread_id)
end

---@param thread_id string
---@return string
function M.composer_uri(thread_id)
  return M.make_uri("composer", thread_id)
end

---@param name string|nil
---@return { kind: string, id: string|nil }|nil
function M.parse_uri(name)
  if type(name) ~= "string" then
    return nil
  end
  local rest = name:match("^pide://(.+)$")
  if not rest then
    return nil
  end
  local kind, id = rest:match("^([^/]+)/(.+)$")
  if kind then
    return { kind = kind, id = id }
  end
  if rest:find("/", 1, true) then
    return nil
  end
  return { kind = rest, id = nil }
end

function M.reset()
  if tab_closed_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, tab_closed_augroup)
    tab_closed_augroup = nil
  end
  tab_closed_emitter.clear()
end

return M
