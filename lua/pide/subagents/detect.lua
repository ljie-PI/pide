--- Three-layer detection of the external `pi-subagents` Pi extension and
--- external-delegation tool classification.
---
--- D10 tool-naming avoidance constraint:
--- If pide ever exposes agent-facing dispatch tools to Pi, tool names MUST avoid
--- colliding with `pi-subagents` tools (`subagent*`, `contact_supervisor`,
--- `structured_output`, `bg_wait`), because duplicate tool names cause Pi to
--- refuse startup.
local config = require("pide.config")
local process = require("pide.process")
local util = require("pide.util")

local M = {}

local uv = vim.uv

local DEFAULT_PI_LIST_TIMEOUT_MS = 2000

M.RESERVED_EXTERNAL_TOOL_PATTERNS = {
  "subagent*",
  "contact_supervisor",
  "structured_output",
  "bg_wait",
}

local KNOWN_EXTENSION_COMMANDS = {
  subagents = true,
  ["subagents-doctor"] = true,
  ["subagents-stop"] = true,
  ["subagents-fleet"] = true,
}

local RUNTIME_TOOLS_ADDED = {
  subagent = true,
  subagent_supervisor = true,
  bg_wait = true,
}

local EXTERNAL_DELEGATION_TOOLS = {
  subagent = true,
  subagent_supervisor = true,
}

---@class PidePiSubagentsDetection
---@field enabled boolean
---@field sources string[]
---@field details string[]

local function matches_pi_subagents(str)
  return type(str) == "string" and str:lower():find("pi-subagents", 1, true) ~= nil
end

---@param tool_name any
---@return boolean
function M.is_external_delegation_tool(tool_name)
  return type(tool_name) == "string" and EXTERNAL_DELEGATION_TOOLS[tool_name] == true
end

local function new_accumulator()
  local sources = {}
  local seen_sources = {}
  local details = {}
  local seen_details = {}

  local function add_source(source)
    if type(source) == "string" and source ~= "" and not seen_sources[source] then
      seen_sources[source] = true
      table.insert(sources, source)
    end
  end

  local function add_detail(detail)
    if type(detail) == "string" and detail ~= "" and not seen_details[detail] then
      seen_details[detail] = true
      table.insert(details, detail)
    end
  end

  return {
    add = function(source, detail)
      add_source(source)
      add_detail(detail)
    end,
    merge = function(res)
      if type(res) ~= "table" then
        return
      end
      for _, s in ipairs(res.sources or {}) do
        add_source(s)
      end
      for _, d in ipairs(res.details or {}) do
        add_detail(d)
      end
    end,
    build = function()
      return {
        enabled = #sources > 0,
        sources = sources,
        details = details,
      }
    end,
  }
end

local function default_read_file(path)
  if type(path) ~= "string" or path == "" then
    return nil
  end
  local f = io.open(path, "r")
  if not f then
    return nil
  end
  local content = f:read("*a")
  f:close()
  return content
end

local function strip_trailing_sep(path)
  local normalized = path:gsub("\\", "/")
  if #normalized > 1 and vim.endswith(normalized, "/") and not normalized:match("^%a:/$") then
    return normalized:sub(1, -2)
  end
  return normalized
end

local function default_user_settings_path(opts)
  if util.non_empty(opts.home) then
    return strip_trailing_sep(opts.home) .. "/.pi/agent/settings.json"
  end
  local agent_dir = util.non_empty(opts.agent_dir) or util.non_empty(vim.env.PI_CODING_AGENT_DIR)
  if agent_dir then
    return strip_trailing_sep(agent_dir) .. "/settings.json"
  end
  local home = util.non_empty(vim.env.HOME)
    or util.non_empty(vim.env.USERPROFILE)
    or uv.os_homedir()
  if util.non_empty(home) then
    return strip_trailing_sep(home) .. "/.pi/agent/settings.json"
  end
  return nil
end

local function resolve_settings_paths(opts)
  if type(opts.settings_paths) == "table" then
    return opts.settings_paths
  end
  local paths = {}
  local user_path = default_user_settings_path(opts)
  if user_path then
    table.insert(paths, user_path)
  end
  local ws_root = util.non_empty(opts.ws_root) or util.non_empty(opts.cwd)
  if ws_root then
    table.insert(paths, strip_trailing_sep(ws_root) .. "/.pi/settings.json")
  end
  return paths
end

local function inspect_commands(acc, raw_commands)
  if type(raw_commands) ~= "table" then
    return
  end
  local list = type(raw_commands.commands) == "table" and raw_commands.commands or raw_commands
  for _, cmd in ipairs(list) do
    if type(cmd) == "table" and cmd.source == "extension" then
      local info = type(cmd.sourceInfo) == "table" and cmd.sourceInfo or nil
      local src = info and util.non_empty(info.source) or nil
      local path = info and util.non_empty(info.path) or nil
      local name = util.non_empty(cmd.name)
      local matched_info = (src and matches_pi_subagents(src))
        or (path and matches_pi_subagents(path))
      local matched_name = name ~= nil and KNOWN_EXTENSION_COMMANDS[name] == true
      if matched_info or matched_name then
        acc.add(
          "commands",
          string.format(
            "get_commands: extension command %s (%s)",
            name or "<unnamed>",
            src or path or "known command"
          )
        )
      end
    end
  end
end

local function extract_setting_match(item)
  if type(item) == "string" then
    return matches_pi_subagents(item) and item or nil
  end
  if type(item) ~= "table" or item.enabled == false then
    return nil
  end
  for _, field in ipairs({ "source", "path", "name", "package" }) do
    if matches_pi_subagents(item[field]) then
      return item[field]
    end
  end
  return nil
end

local function run_default_pi_list(opts)
  local raw_cmd = opts.command or (config.get().agent and config.get().agent.command) or { "pi" }
  local cmd = config.normalize_command(raw_cmd)
  local list_cmd = vim.list_slice(cmd, 1)
  table.insert(list_cmd, "list")

  local plan, err = process.resolve_command(list_cmd)
  if not plan then
    return nil, err
  end

  local chunks = {}
  local handle, spawn_err = process.spawn(plan, {
    cwd = opts.ws_root or opts.cwd,
    stdin = false,
    text = true,
    stdout = function(read_err, data)
      if not read_err and type(data) == "string" then
        table.insert(chunks, data)
      end
    end,
    stderr = function() end,
  })
  if not handle then
    return nil, spawn_err
  end

  local timeout_ms = tonumber(opts.pi_list_timeout_ms) or DEFAULT_PI_LIST_TIMEOUT_MS
  local finished = vim.wait(timeout_ms, function()
    return handle.exited
  end, 15)
  if not finished then
    process.stop(handle, { grace_ms = 50, term_ms = 100, wait_ms = 100 })
    return nil, "pi list timed out"
  end
  if handle.exit_code ~= 0 then
    return nil, string.format("pi list exited with code %s", tostring(handle.exit_code))
  end
  return table.concat(chunks, ""), nil
end

local function inspect_static_config(acc, opts, read_file)
  if opts.check_static == false then
    return
  end

  for _, path in ipairs(resolve_settings_paths(opts)) do
    local raw = read_file(path)
    if type(raw) == "string" and raw ~= "" then
      local ok, decoded = pcall(vim.json.decode, raw)
      if ok and type(decoded) == "table" then
        for _, key in ipairs({ "packages", "extensions" }) do
          local arr = decoded[key]
          if type(arr) == "table" then
            for _, item in ipairs(arr) do
              local matched = extract_setting_match(item)
              if matched then
                acc.add("settings", string.format("%s (%s): %s", path, key, matched))
              end
            end
          end
        end
      end
    end
  end

  local list_output = nil
  if type(opts.pi_list_output) == "string" then
    list_output = opts.pi_list_output
  elseif type(opts.run_pi_list) == "function" then
    local raw_cmd = opts.command or (config.get().agent and config.get().agent.command) or { "pi" }
    local list_cmd = vim.list_slice(config.normalize_command(raw_cmd), 1)
    table.insert(list_cmd, "list")
    local ok, out = pcall(opts.run_pi_list, list_cmd)
    if ok and type(out) == "string" then
      list_output = out
    end
  elseif opts.run_pi_list == true then
    list_output = run_default_pi_list(opts)
  end

  if type(list_output) == "string" and list_output ~= "" then
    for _, line in ipairs(util.split_lines(list_output)) do
      local trimmed = vim.trim(line)
      if matches_pi_subagents(trimmed) then
        acc.add("pi_list", "pi list: " .. trimmed)
      end
    end
  end
end

local function inspect_entry(acc, entry)
  if type(entry) ~= "table" then
    return
  end
  local msg = (entry.type == "message" and type(entry.message) == "table") and entry.message
    or entry
  if type(msg) ~= "table" then
    return
  end

  if msg.role == "system" then
    local tools_added = type(msg.toolsAdded) == "table" and msg.toolsAdded
      or (type(entry.toolsAdded) == "table" and entry.toolsAdded or nil)
    if tools_added then
      for _, item in ipairs(tools_added) do
        local name = type(item) == "string" and item
          or (type(item) == "table" and util.non_empty(item.name) or nil)
        if name and RUNTIME_TOOLS_ADDED[name] then
          acc.add("runtime_tools", "system toolsAdded: " .. name)
        end
      end
    end
  elseif msg.role == "assistant" and type(msg.content) == "table" then
    for _, block in ipairs(msg.content) do
      if type(block) == "table" and block.type == "toolCall" then
        if M.is_external_delegation_tool(block.name) then
          acc.add("runtime_event", "toolCall: " .. block.name)
        end
      end
    end
  elseif msg.role == "toolResult" and M.is_external_delegation_tool(msg.toolName) then
    acc.add("runtime_event", "toolResult: " .. msg.toolName)
  end
end

local function inspect_session_file(acc, path, read_file)
  if not util.non_empty(path) then
    return
  end
  local raw = read_file(path)
  if type(raw) ~= "string" or raw == "" then
    return
  end
  for _, line in ipairs(util.split_lines(raw)) do
    local trimmed = vim.trim(line)
    if trimmed ~= "" then
      local ok, decoded = pcall(vim.json.decode, trimmed)
      if ok and type(decoded) == "table" then
        inspect_entry(acc, decoded)
      end
    end
  end
end

local function inspect_tool_event(acc, ev)
  if type(ev) == "table" and (ev.type == nil or ev.type == "tool_execution_start") then
    if M.is_external_delegation_tool(ev.toolName) then
      acc.add("runtime_event", "tool_execution_start: " .. ev.toolName)
    end
  end
end

local function inspect_runtime(acc, opts, read_file)
  if type(opts.entries) == "table" then
    local list = type(opts.entries.entries) == "table" and opts.entries.entries or opts.entries
    for _, entry in ipairs(list) do
      inspect_entry(acc, entry)
    end
  end

  local seen_files = {}
  if util.non_empty(opts.session_file) then
    seen_files[opts.session_file] = true
    inspect_session_file(acc, opts.session_file, read_file)
  end
  if type(opts.session_files) == "table" then
    for _, path in ipairs(opts.session_files) do
      if util.non_empty(path) and not seen_files[path] then
        seen_files[path] = true
        inspect_session_file(acc, path, read_file)
      end
    end
  end

  inspect_tool_event(acc, opts.tool_event)
  if type(opts.tool_events) == "table" then
    for _, ev in ipairs(opts.tool_events) do
      inspect_tool_event(acc, ev)
    end
  end

  if type(opts.tool_names) == "table" then
    for _, name in ipairs(opts.tool_names) do
      if M.is_external_delegation_tool(name) then
        acc.add("runtime_event", "tool: " .. name)
      end
    end
  end
end

---@param opts? table
---@return PidePiSubagentsDetection
function M.detect(opts)
  opts = type(opts) == "table" and opts or {}
  local acc = new_accumulator()
  local read_file = type(opts.read_file) == "function" and opts.read_file or default_read_file

  acc.merge(opts.previous)
  if type(opts.results) == "table" then
    for _, res in ipairs(opts.results) do
      acc.merge(res)
    end
  end

  if type(opts.commands) == "table" then
    inspect_commands(acc, opts.commands)
  elseif
    type(opts.client) == "table"
    and type(opts.client.is_alive) == "function"
    and opts.client:is_alive()
    and type(opts.client.call_sync) == "function"
  then
    local cmd_data = opts.client:call_sync("get_commands", opts.timeout_ms or 1500)
    if type(cmd_data) == "table" then
      inspect_commands(acc, cmd_data)
    end
  end

  inspect_static_config(acc, opts, read_file)
  inspect_runtime(acc, opts, read_file)

  return acc.build()
end

return M
