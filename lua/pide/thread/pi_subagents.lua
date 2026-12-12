--- Thread-side pi-subagents observation, client probing, and offline workspace inspection.
local subagents = require("pide.subagents")
local util = require("pide.util")

local M = {}

local by_thread = {}

---@param tool_name any
---@return boolean
function M.is_external_delegation_tool(tool_name)
  return subagents.is_external_delegation_tool(tool_name)
end

---@param thread_id string
---@param detect_opts? table
---@param on_event? fun(ev: table)
---@return PidePiSubagentsDetection
function M.observe(thread_id, detect_opts, on_event)
  local prev = by_thread[thread_id]
  local prev_enabled = prev ~= nil and prev.enabled == true
  local prev_sources = prev and #prev.sources or 0
  local opts = vim.tbl_extend("force", detect_opts or {}, { previous = prev })
  local merged = subagents.detect_pi_subagents(opts)
  by_thread[thread_id] = merged
  if
    merged.enabled
    and (not prev_enabled or #merged.sources > prev_sources)
    and type(on_event) == "function"
  then
    on_event({
      type = "pi_subagents_detected",
      thread_id = thread_id,
      detection = vim.deepcopy(merged),
    })
  end
  return merged
end

---@param th table
---@param ws_root string|nil
---@param client table
---@param is_current fun(): boolean
---@param on_event? fun(ev: table)
function M.probe_client(th, ws_root, client, is_current, on_event)
  vim.schedule(function()
    if not is_current() then
      return
    end
    M.observe(th.id, {
      ws_root = ws_root,
      session_file = th.session_file,
      run_pi_list = false,
    }, on_event)
    if type(client.get_commands) == "function" then
      client:get_commands(function(ok_cmd, cmd_data)
        if ok_cmd and type(cmd_data) == "table" and is_current() then
          M.observe(th.id, { commands = cmd_data, check_static = false }, on_event)
        end
      end)
    end
  end)
end

---@param thread_id string
---@param entries table[]|nil
---@param on_event? fun(ev: table)
function M.observe_entries(thread_id, entries, on_event)
  if type(entries) ~= "table" then
    return
  end
  M.observe(thread_id, { entries = entries, check_static = false }, on_event)
end

---@param thread_id string
---@param ev table
---@param on_event? fun(ev: table)
---@return boolean is_external_delegation
function M.observe_tool_event(thread_id, ev, on_event)
  local is_ext = subagents.is_external_delegation_tool(ev.toolName)
  if is_ext and ev.type == "tool_execution_start" then
    M.observe(thread_id, { tool_event = ev, check_static = false }, on_event)
  end
  return is_ext
end

---@param messages table[]|nil
---@param out string[]
---@param seen table<string, boolean>
local function collect_message_tool_names(messages, out, seen)
  for _, msg in ipairs(messages or {}) do
    if type(msg) == "table" then
      if msg.role == "assistant" and type(msg.tool_calls) == "table" then
        for _, tc in ipairs(msg.tool_calls) do
          if type(tc) == "table" and util.non_empty(tc.name) and not seen[tc.name] then
            seen[tc.name] = true
            table.insert(out, tc.name)
          end
        end
      elseif
        msg.role == "toolResult"
        and util.non_empty(msg.tool_name)
        and not seen[msg.tool_name]
      then
        seen[msg.tool_name] = true
        table.insert(out, msg.tool_name)
      end
    end
  end
end

---@param ws_root string|nil
---@param ws_threads table[]
---@param opts? table
---@return PidePiSubagentsDetection
function M.workspace_status(ws_root, ws_threads, opts)
  local detect_opts = type(opts) == "table" and vim.deepcopy(opts) or {}
  if detect_opts.ws_root == nil and ws_root ~= nil then
    detect_opts.ws_root = ws_root
  end
  if detect_opts.run_pi_list == nil then
    detect_opts.run_pi_list = false
  end

  local runtime_results = {}
  if type(detect_opts.results) == "table" then
    for _, res in ipairs(detect_opts.results) do
      table.insert(runtime_results, res)
    end
  end

  local tool_names = {}
  local seen_tools = {}
  local session_files = {}
  local seen_files = {}

  for _, th in ipairs(ws_threads or {}) do
    local cached = by_thread[th.id]
    if cached and cached.enabled then
      table.insert(runtime_results, cached)
    end
    collect_message_tool_names(th.messages, tool_names, seen_tools)
    if util.non_empty(th.session_file) and not seen_files[th.session_file] then
      seen_files[th.session_file] = true
      table.insert(session_files, th.session_file)
    end
  end

  detect_opts.results = runtime_results
  if #tool_names > 0 and detect_opts.tool_names == nil then
    detect_opts.tool_names = tool_names
  end
  if
    #session_files > 0
    and detect_opts.session_file == nil
    and detect_opts.session_files == nil
  then
    detect_opts.session_files = session_files
  end
  return subagents.detect_pi_subagents(detect_opts)
end

function M.reset()
  by_thread = {}
end

return M
