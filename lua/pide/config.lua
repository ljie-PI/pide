--- L0 default configuration and shared configuration store (written by L4 pide.setup).
local M = {}

local VALID_SUBAGENT_PROVIDERS = {
  pide = true,
  ["pi-subagents"] = true,
}

local defaults = {
  agent = {
    command = { "pi" },
    provider = nil,
    model = nil,
    thinking = nil,
    models = nil,
  },
  keys = {
    prefix = "<leader>a",
    send_key = "<C-CR>",
    composer_send_fallback = "<C-x><CR>",
  },
  subagents = {
    provider = "pide",
    extensions = nil,
    tools = nil,
    exclude_tools = nil,
    max_depth = 2,
    max_concurrency = 4,
    max_spawns_per_thread = 16,
    max_turns = nil,
    max_wall_ms = nil,
    max_tokens = nil,
    max_cost_usd = nil,
    budget_summary_timeout_ms = 30000,
  },
  background = {
    log_cap_bytes = 1048576,
  },
  plans = {
    auto_commit = true,
  },
  pr = {
    watch_interval_ms = 30000,
  },
}

local current = vim.deepcopy(defaults)

local function is_positive_int(v)
  return type(v) == "number" and v >= 1 and v == math.floor(v) and v ~= math.huge
end

local function is_positive_number(v)
  return type(v) == "number" and v > 0 and v == v and v ~= math.huge
end

local function validate_section(name, section)
  if type(section) ~= "table" then
    error(string.format("pide.config: %s must be a table", name))
  end
end

local function validate_positive_int(path, value, optional)
  if optional and value == nil then
    return
  end
  if not is_positive_int(value) then
    error(
      string.format("pide.config: %s must be a positive integer, got %s", path, tostring(value))
    )
  end
end

local function validate_string_list(path, value)
  if value == nil then
    return
  end
  if type(value) ~= "table" or not vim.islist(value) then
    error(string.format("pide.config: %s must be a list of strings, got %s", path, tostring(value)))
  end
  for i, item in ipairs(value) do
    if type(item) ~= "string" or vim.trim(item) == "" then
      error(
        string.format(
          "pide.config: %s[%d] must be a non-empty string, got %s",
          path,
          i,
          tostring(item)
        )
      )
    end
  end
end

local function validate_subagents(cfg)
  validate_section("subagents", cfg)
  if not VALID_SUBAGENT_PROVIDERS[cfg.provider] then
    error(
      string.format(
        "pide.config: subagents.provider must be 'pide' or 'pi-subagents', got %s",
        tostring(cfg.provider)
      )
    )
  end
  validate_string_list("subagents.extensions", cfg.extensions)
  validate_string_list("subagents.tools", cfg.tools)
  validate_string_list("subagents.exclude_tools", cfg.exclude_tools)
  validate_positive_int("subagents.max_depth", cfg.max_depth, false)
  validate_positive_int("subagents.max_concurrency", cfg.max_concurrency, false)
  validate_positive_int("subagents.max_spawns_per_thread", cfg.max_spawns_per_thread, false)
  validate_positive_int("subagents.budget_summary_timeout_ms", cfg.budget_summary_timeout_ms, false)
  validate_positive_int("subagents.max_turns", cfg.max_turns, true)
  validate_positive_int("subagents.max_wall_ms", cfg.max_wall_ms, true)
  validate_positive_int("subagents.max_tokens", cfg.max_tokens, true)
  if cfg.max_cost_usd ~= nil and not is_positive_number(cfg.max_cost_usd) then
    error(
      string.format(
        "pide.config: subagents.max_cost_usd must be a positive number, got %s",
        tostring(cfg.max_cost_usd)
      )
    )
  end
end

local function validate_background(cfg)
  validate_section("background", cfg)
  validate_positive_int("background.log_cap_bytes", cfg.log_cap_bytes, false)
end

local function validate_plans(cfg)
  validate_section("plans", cfg)
  if type(cfg.auto_commit) ~= "boolean" then
    error(
      string.format(
        "pide.config: plans.auto_commit must be a boolean, got %s",
        tostring(cfg.auto_commit)
      )
    )
  end
end

local function validate_pr(cfg)
  validate_section("pr", cfg)
  local v = cfg.watch_interval_ms
  if type(v) ~= "number" or v < 5000 or v ~= math.floor(v) or v == math.huge then
    error(
      string.format(
        "pide.config: pr.watch_interval_ms must be an integer >= 5000, got %s",
        tostring(v)
      )
    )
  end
end

---@param command string|string[]|nil
---@return string[]
function M.normalize_command(command)
  if type(command) == "string" then
    return { command }
  end
  if type(command) == "table" then
    return vim.deepcopy(command)
  end
  return {}
end

---@return table
function M.get()
  return current
end

---@param opts? table
---@return table
function M.apply(opts)
  local merged = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts or {})
  merged.agent.command = M.normalize_command(merged.agent.command)
  validate_subagents(merged.subagents)
  validate_background(merged.background)
  validate_plans(merged.plans)
  validate_pr(merged.pr)
  -- Update in place so existing references such as `pide.config` stay in sync.
  for k in pairs(current) do
    current[k] = nil
  end
  for k, v in pairs(merged) do
    current[k] = v
  end
  return current
end

return M
