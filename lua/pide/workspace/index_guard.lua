--- Per-workspace JSON index load-state guard and store-close wiring.
local M = {}

local function new_weak_map()
  return setmetatable({}, { __mode = "k" })
end

local function new_state(filename)
  return {
    filename = filename,
    reset_gen = 0,
    wired_stores = new_weak_map(),
    store_states = new_weak_map(),
  }
end

local function index_state(state, ws)
  if type(ws) ~= "table" or not ws.store then
    return "unloaded", nil
  end
  local entry = state.store_states[ws.store]
  if not entry then
    return "unloaded", nil
  end
  return entry.state, entry.err
end

local function check_writable(state, ws)
  if type(ws) ~= "table" or not ws.store then
    return false, "invalid workspace"
  end
  local entry = state.store_states[ws.store]
  if entry then
    if entry.state == "corrupt" then
      return false, entry.err or ("corrupt " .. state.filename)
    end
    return true, nil
  end
  local status, err = ws.store:file_status(state.filename)
  if status == "missing" then
    state.store_states[ws.store] = { state = "empty", err = nil }
    return true, nil
  end
  if status == "error" then
    state.store_states[ws.store] = { state = "corrupt", err = err }
    return false, err
  end
  return false,
    string.format(
      "refusing to overwrite unloaded %s in workspace %s; restore workspace first",
      state.filename,
      tostring(ws.name or ws.id)
    )
end

local function mark_loaded(state, store, has_items)
  state.store_states[store] = {
    state = has_items and "loaded" or "empty",
    err = nil,
  }
end

local function mark_corrupt(state, store, err)
  state.store_states[store] = {
    state = "corrupt",
    err = err,
  }
end

local function wire_close_hook(state, ws, on_close)
  if
    type(ws) ~= "table"
    or not ws.store
    or ws.store.read_only
    or ws.store.closed
    or state.wired_stores[ws.store]
  then
    return
  end
  local store_ref = ws.store
  local ws_id = ws.id
  local gen = state.reset_gen
  local unsub = store_ref:on_before_close(function()
    if not state.wired_stores[store_ref] then
      return
    end
    state.wired_stores[store_ref] = nil
    if gen ~= state.reset_gen then
      return
    end
    local entry = state.store_states[store_ref]
    if not entry or entry.state == "corrupt" then
      return
    end
    pcall(on_close, ws_id)
  end)
  state.wired_stores[store_ref] = unsub
end

local function flush_all(state)
  for store_ref in pairs(state.wired_stores) do
    local entry = state.store_states[store_ref]
    if entry and entry.state ~= "corrupt" and not store_ref.closed and not store_ref.read_only then
      pcall(store_ref.flush, store_ref, state.filename)
    end
  end
end

local function reset(state, opts)
  state.reset_gen = state.reset_gen + 1
  local cancel = type(opts) == "table" and opts.cancel_pending == true
  for store_ref, unsub in pairs(state.wired_stores) do
    if cancel then
      pcall(store_ref.cancel_pending, store_ref, state.filename)
    end
    if type(unsub) == "function" then
      pcall(unsub)
    end
  end
  state.wired_stores = new_weak_map()
  state.store_states = new_weak_map()
end

---@class PideIndexGuard
---@field index_state fun(ws: table|nil): "unloaded"|"empty"|"loaded"|"corrupt", string|nil
---@field check_writable fun(ws: table|nil): boolean, string|nil
---@field mark_loaded fun(store: table, has_items: boolean)
---@field mark_corrupt fun(store: table, err: string|nil)
---@field wire_close_hook fun(ws: table|nil, on_close: fun(ws_id: string))
---@field flush_all fun()
---@field reset fun(opts?: { cancel_pending?: boolean })

---@param filename string
---@return PideIndexGuard
function M.new(filename)
  local state = new_state(filename)
  return {
    index_state = function(ws)
      return index_state(state, ws)
    end,
    check_writable = function(ws)
      return check_writable(state, ws)
    end,
    mark_loaded = function(store, has_items)
      mark_loaded(state, store, has_items)
    end,
    mark_corrupt = function(store, err)
      mark_corrupt(state, store, err)
    end,
    wire_close_hook = function(ws, on_close)
      wire_close_hook(state, ws, on_close)
    end,
    flush_all = function()
      flush_all(state)
    end,
    reset = function(opts)
      reset(state, opts)
    end,
  }
end

return M
