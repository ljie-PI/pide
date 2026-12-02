--- Markdown transcript and runtime-evidence formatter for Thread buffers.
local M = {}

local function split_lines(text)
  if not text or text == "" then
    return {}
  end
  return vim.split(text, "\n", { plain = true })
end

local function append_lines(dst, src)
  for _, line in ipairs(src) do
    table.insert(dst, line)
  end
end

local function format_tool_args(args)
  if type(args) ~= "table" then
    return ""
  end
  local ok, encoded = pcall(vim.json.encode, args)
  if not ok or encoded == "{}" or encoded == "[]" then
    return ""
  end
  return " " .. encoded
end

---@param text string|nil
---@param thinking string|nil
---@param tool_calls? table[]
---@return string[]
function M.format_assistant_block(text, thinking, tool_calls)
  local out = { "### Agent" }
  if thinking and thinking ~= "" then
    table.insert(out, "> Thinking:")
    for _, line in ipairs(split_lines(thinking)) do
      table.insert(out, "> " .. line)
    end
    table.insert(out, "")
  end
  for _, tc in ipairs(tool_calls or {}) do
    table.insert(
      out,
      string.format("- tool `%s`%s", tostring(tc.name or "tool"), format_tool_args(tc.arguments))
    )
  end
  append_lines(out, split_lines(text or ""))
  return out
end

---@param msg table
---@return string[]
function M.format_message(msg)
  local out = {}
  local role = msg.role
  if role == "user" then
    table.insert(out, "### You")
    append_lines(out, split_lines(msg.text or ""))
  elseif role == "assistant" then
    append_lines(out, M.format_assistant_block(msg.text, msg.thinking, msg.tool_calls))
  elseif role == "toolResult" then
    local suffix = msg.is_error and " (error)" or ""
    table.insert(out, string.format("#### Tool `%s`%s", tostring(msg.tool_name or "tool"), suffix))
    table.insert(out, "```text")
    append_lines(out, split_lines(msg.text or ""))
    table.insert(out, "```")
  elseif role == "bashExecution" then
    local exit_note = msg.exit_code ~= nil and string.format(" (exit %s)", tostring(msg.exit_code))
      or ""
    table.insert(
      out,
      string.format("#### Command `$ %s`%s", tostring(msg.command or ""), exit_note)
    )
    table.insert(out, "```text")
    append_lines(out, split_lines(msg.output or msg.text or ""))
    table.insert(out, "```")
  else
    append_lines(out, split_lines(msg.text or ""))
  end
  table.insert(out, "")
  return out
end

---@param th table
---@return string[]
function M.render_thread_lines(th)
  local lines = {}
  if type(th.plan) == "table" and #th.plan > 0 then
    table.insert(lines, "## Plan")
    for _, item in ipairs(th.plan) do
      local mark = item.done and "x" or " "
      table.insert(lines, string.format("- [%s] %s", mark, tostring(item.title or item.text or "")))
    end
    table.insert(lines, "")
  end
  for _, msg in ipairs(th.messages or {}) do
    append_lines(lines, M.format_message(msg))
  end
  if #lines == 0 then
    table.insert(lines, string.format("# %s", th.title or th.id))
    table.insert(lines, "")
  end
  return lines
end

---@param tool_name string|nil
---@param args any
---@return string[]
function M.format_live_tool(tool_name, args)
  local name = tostring(tool_name or "tool")
  return { string.format("- running `%s`%s", name, format_tool_args(args)) }
end

return M
