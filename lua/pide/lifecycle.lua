--- Pure L0 lifecycle runner providing ordered enable, reverse reset, and error aggregation.
local M = {}

---@class PideLifecycleEntry
---@field name string
---@field enable? fun(cfg?: table)
---@field reset? fun()

---@class PideLifecycleRunner
---@field register fun(entry: PideLifecycleEntry)
---@field enable_all fun(cfg?: table): boolean, string[]
---@field reset_all fun(): boolean, string[]
---@field list fun(): string[]

---@return PideLifecycleRunner
function M.new()
  local entries = {}
  local index_by_name = {}
  local runner = {}

  ---@param entry PideLifecycleEntry
  function runner.register(entry)
    assert(type(entry) == "table" and type(entry.name) == "string" and entry.name ~= "")
    assert(entry.enable == nil or type(entry.enable) == "function", "enable must be a function")
    assert(entry.reset == nil or type(entry.reset) == "function", "reset must be a function")
    local existing_idx = index_by_name[entry.name]
    local spec = {
      name = entry.name,
      enable = entry.enable,
      reset = entry.reset,
    }
    if existing_idx then
      entries[existing_idx] = spec
    else
      table.insert(entries, spec)
      index_by_name[entry.name] = #entries
    end
  end

  ---@param cfg? table
  ---@return boolean, string[]
  function runner.enable_all(cfg)
    local errs = {}
    for _, entry in ipairs(entries) do
      if type(entry.enable) == "function" then
        local ok, err = pcall(entry.enable, cfg)
        if not ok then
          table.insert(errs, string.format("%s.enable: %s", entry.name, tostring(err)))
        end
      end
    end
    return #errs == 0, errs
  end

  ---@return boolean, string[]
  function runner.reset_all()
    local errs = {}
    for i = #entries, 1, -1 do
      local entry = entries[i]
      if type(entry.reset) == "function" then
        local ok, err = pcall(entry.reset)
        if not ok then
          table.insert(errs, string.format("%s.reset: %s", entry.name, tostring(err)))
        end
      end
    end
    return #errs == 0, errs
  end

  ---@return string[]
  function runner.list()
    local out = {}
    for _, entry in ipairs(entries) do
      table.insert(out, entry.name)
    end
    return out
  end

  return runner
end

local default_runner = M.new()

M.register = default_runner.register
M.enable_all = default_runner.enable_all
M.reset_all = default_runner.reset_all
M.list = default_runner.list

return M
