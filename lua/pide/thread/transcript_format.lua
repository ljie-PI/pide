--- Markdown transcript and runtime-evidence formatter for Thread buffers.
local thread_plan = require("pide.thread.plan")
local transcript = require("pide.thread.transcript")
local util = require("pide.util")

local M = {}

M.split_lines = util.split_lines

local PLAN_STATUS_MARKS = {
  pending = " ",
  in_progress = "~",
  delegated = "@",
  done = "x",
  dropped = "-",
}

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
  if #encoded > 160 then
    encoded = encoded:sub(1, 157) .. "..."
  end
  return " " .. encoded
end

local function append_evidence_details(out, details)
  if type(details) ~= "table" then
    return
  end
  if type(details.files) == "table" and #details.files > 0 then
    table.insert(out, "Files:")
    for _, item in ipairs(details.files) do
      if type(item) == "table" then
        local status = item.status and (tostring(item.status) .. " ") or ""
        local path = tostring(item.path or item.file or "")
        if path ~= "" then
          table.insert(out, "- `" .. status .. path .. "`")
        end
      elseif type(item) == "string" and item ~= "" then
        table.insert(out, "- `" .. item .. "`")
      end
    end
  end
  if type(details.file_status) == "string" and details.file_status ~= "" then
    table.insert(out, "File status: " .. details.file_status)
  end
  if type(details.diff_summary) == "string" and details.diff_summary ~= "" then
    table.insert(out, "Diff summary:")
    append_lines(out, M.split_lines(details.diff_summary))
  end
  if type(details.diff) == "string" and details.diff ~= "" then
    table.insert(out, "```diff")
    append_lines(out, M.split_lines(details.diff))
    table.insert(out, "```")
  end
end

---@param text string|nil
---@param thinking string|nil
---@param tool_calls? table[]
---@return string[]
function M.format_assistant_block(text, thinking, tool_calls)
  local out = { "### Agent" }
  if thinking and thinking ~= "" then
    table.insert(out, "> Thinking:")
    for _, line in ipairs(M.split_lines(thinking)) do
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
  append_lines(out, M.split_lines(text or ""))
  return out
end

---@param msg table
---@return string[]
function M.format_message(msg)
  local out = {}
  local role = msg.role
  if role == "user" then
    table.insert(out, "### You")
    append_lines(out, M.split_lines(msg.text or ""))
  elseif role == "assistant" then
    append_lines(out, M.format_assistant_block(msg.text, msg.thinking, msg.tool_calls))
  elseif role == "toolResult" then
    local suffix = msg.is_error and " (error)" or ""
    table.insert(out, string.format("#### Tool `%s`%s", tostring(msg.tool_name or "tool"), suffix))
    append_evidence_details(out, msg.details or msg)
    if msg.text and msg.text ~= "" then
      table.insert(out, "```text")
      append_lines(out, M.split_lines(msg.text))
      table.insert(out, "```")
    end
  elseif role == "bashExecution" then
    local exit_note = msg.exit_code ~= nil and string.format(" (exit %s)", tostring(msg.exit_code))
      or ""
    table.insert(
      out,
      string.format("#### Command `$ %s`%s", tostring(msg.command or ""), exit_note)
    )
    append_evidence_details(out, msg.details or msg)
    table.insert(out, "```text")
    append_lines(out, M.split_lines(msg.output or msg.text or ""))
    table.insert(out, "```")
  else
    append_lines(out, M.split_lines(msg.text or ""))
  end
  table.insert(out, "")
  return out
end

local function append_plan_items(lines, items)
  for _, item in ipairs(items) do
    if type(item) == "table" then
      local mark = PLAN_STATUS_MARKS[item.status] or " "
      table.insert(lines, string.format("- [%s] %s", mark, tostring(item.title or item.text or "")))
    elseif type(item) == "string" then
      table.insert(lines, string.format("- [ ] %s", item))
    end
  end
end

local function append_plan_lines(lines, raw_plan)
  if type(raw_plan) ~= "table" then
    return
  end
  if thread_plan.is_structured(raw_plan) then
    local goal = type(raw_plan.goal) == "string" and vim.trim(raw_plan.goal) or ""
    local items = type(raw_plan.items) == "table" and raw_plan.items or {}
    local loose = type(raw_plan.loose) == "table" and raw_plan.loose or {}
    if goal == "" and #items == 0 and #loose == 0 then
      return
    end
    table.insert(lines, "## Plan")
    if goal ~= "" then
      table.insert(lines, "Goal: " .. goal)
    end
    append_plan_items(lines, items)
    if #loose > 0 then
      table.insert(lines, "### Loose")
      append_plan_items(lines, loose)
    end
    table.insert(lines, "")
    return
  end
  if #raw_plan > 0 then
    table.insert(lines, "## Plan")
    for _, item in ipairs(raw_plan) do
      if type(item) == "table" then
        local mark = item.done and "x" or " "
        table.insert(
          lines,
          string.format("- [%s] %s", mark, tostring(item.title or item.text or ""))
        )
      else
        table.insert(lines, string.format("- [ ] %s", tostring(item)))
      end
    end
    table.insert(lines, "")
  end
end

---@param th table
---@return string[]
function M.render_thread_lines(th)
  local lines = {}
  append_plan_lines(lines, th.plan)
  if
    type(th.handoff_context) == "string"
    and vim.trim(th.handoff_context) ~= ""
    and th.handoff_injected ~= true
  then
    table.insert(lines, "## Handoff Context")
    append_lines(lines, M.split_lines(th.handoff_context))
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

---@param result any
---@return string
function M.summarize_tool_result(result)
  local text = nil
  if type(result) == "string" then
    text = result
  elseif type(result) == "table" then
    if type(result.content) == "table" or type(result.content) == "string" then
      text = transcript.extract_text(result.content)
    elseif type(result.text) == "string" then
      text = result.text
    elseif type(result.path) == "string" then
      text = result.path
    end
  end
  if not text or text == "" then
    return ""
  end
  local first_line = text:match("^([^\n]+)") or ""
  if #first_line > 80 then
    first_line = first_line:sub(1, 77) .. "..."
  end
  return first_line
end

---@param tools table[]
---@return string[]
function M.format_live_tools(tools)
  local out = {}
  for _, item in ipairs(tools or {}) do
    local name = tostring(item.name or "tool")
    if item.running then
      table.insert(out, string.format("- running `%s`%s", name, format_tool_args(item.args)))
    else
      local state = item.is_error and "error" or "done"
      local suffix = item.summary and item.summary ~= "" and (" — " .. item.summary) or ""
      table.insert(out, string.format("- %s `%s`%s", state, name, suffix))
    end
  end
  return out
end

return M
