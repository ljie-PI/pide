--- Markdown transcript and runtime-evidence formatter for Thread buffers.
local composer_refs = require("pide.thread.composer_refs")
local subagents = require("pide.subagents")
local thread_plan = require("pide.thread.plan")
local transcript = require("pide.thread.transcript")
local util = require("pide.util")

local M = {}

M.split_lines = util.split_lines

local EXTERNAL_DELEGATION_BADGE = " [external delegation]"

local function external_delegation_badge(flag, tool_name)
  if flag == true or subagents.is_external_delegation_tool(tool_name) then
    return EXTERNAL_DELEGATION_BADGE
  end
  return ""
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

local function format_image_summary(img)
  if type(img) ~= "table" then
    return "[image]"
  end
  local mime = util.non_empty(img.mime_type) or util.non_empty(img.mimeType)
  local name = util.non_empty(img.name)
  if mime and name then
    return string.format("[image: %s / %s]", mime, name)
  end
  if mime then
    return string.format("[image: %s]", mime)
  end
  if name then
    return string.format("[image: %s]", name)
  end
  return "[image]"
end

local function append_image_summaries(out, images)
  for _, img in ipairs(images or {}) do
    table.insert(out, format_image_summary(img))
  end
end

local function resolve_message_parts(msg)
  local text = msg.text
  local thinking = msg.thinking
  local tool_calls = msg.tool_calls
  local images = msg.images or msg.attachments
  if type(msg.content) == "table" and (text == nil or images == nil) then
    local parsed_text, parsed_thinking, parsed_tools, parsed_images =
      transcript.parse_content(msg.content)
    if text == nil then
      text = parsed_text
    end
    if thinking == nil then
      thinking = parsed_thinking
    end
    if tool_calls == nil and #parsed_tools > 0 then
      tool_calls = parsed_tools
    end
    if images == nil and #parsed_images > 0 then
      images = parsed_images
    end
  end
  return text or "", thinking, tool_calls, images
end

---@param text string|nil
---@param thinking string|nil
---@param tool_calls? table[]
---@param images? table[]
---@return string[]
function M.format_assistant_block(text, thinking, tool_calls, images)
  local out = { "### Agent" }
  if thinking and thinking ~= "" then
    table.insert(out, "> Thinking:")
    for _, line in ipairs(M.split_lines(thinking)) do
      table.insert(out, "> " .. line)
    end
    table.insert(out, "")
  end
  for _, tc in ipairs(tool_calls or {}) do
    local badge = external_delegation_badge(tc.external_delegation, tc.name)
    table.insert(
      out,
      string.format(
        "- tool `%s`%s%s",
        tostring(tc.name or "tool"),
        badge,
        format_tool_args(tc.arguments)
      )
    )
  end
  append_lines(out, M.split_lines(text or ""))
  append_image_summaries(out, images)
  return out
end

---@param msg table
---@return string[]
function M.format_message(msg)
  local out = {}
  local role = msg.role
  local text, thinking, tool_calls, images = resolve_message_parts(msg)
  if role == "user" then
    table.insert(out, "### You")
    local parsed_ctx = composer_refs.parse_context_block(text)
    if parsed_ctx then
      table.insert(out, "> " .. parsed_ctx.summary .. " (<CR> expand)")
      if parsed_ctx.display_text ~= "" then
        append_lines(out, M.split_lines(parsed_ctx.display_text))
      end
    else
      append_lines(out, M.split_lines(text))
    end
    append_image_summaries(out, images)
  elseif role == "assistant" then
    append_lines(out, M.format_assistant_block(text, thinking, tool_calls, images))
  elseif role == "toolResult" then
    local badge = external_delegation_badge(msg.external_delegation, msg.tool_name)
    local suffix = msg.is_error and " (error)" or ""
    table.insert(
      out,
      string.format("#### Tool `%s`%s%s", tostring(msg.tool_name or "tool"), badge, suffix)
    )
    append_evidence_details(out, msg.details or msg)
    if text ~= "" then
      table.insert(out, "```text")
      append_lines(out, M.split_lines(text))
      table.insert(out, "```")
    end
    append_image_summaries(out, images)
  elseif role == "bashExecution" then
    local exit_note = msg.exit_code ~= nil and string.format(" (exit %s)", tostring(msg.exit_code))
      or ""
    table.insert(
      out,
      string.format("#### Command `$ %s`%s", tostring(msg.command or ""), exit_note)
    )
    append_evidence_details(out, msg.details or msg)
    table.insert(out, "```text")
    append_lines(out, M.split_lines(msg.output or text))
    table.insert(out, "```")
  else
    append_lines(out, M.split_lines(text))
    append_image_summaries(out, images)
  end
  table.insert(out, "")
  return out
end

---@param item table|string
---@param opts? { detailed?: boolean }
---@return string
function M.format_plan_item(item, opts)
  opts = opts or {}
  if type(item) == "string" then
    return string.format("- [ ] %s", item)
  end
  if type(item) ~= "table" then
    return "- [ ]"
  end
  local mark = thread_plan.PLAN_STATUS_MARKS[item.status] or " "
  local title = tostring(item.title or item.text or "")
  if not opts.detailed then
    return string.format("- [%s] %s", mark, title)
  end
  local parts = { string.format("- [%s]", mark) }
  if type(item.id) == "string" and item.id ~= "" then
    table.insert(parts, "[" .. item.id .. "]")
  end
  table.insert(parts, title)
  if type(item.completion) == "string" and vim.trim(item.completion) ~= "" then
    table.insert(parts, "(done: " .. vim.trim(item.completion) .. ")")
  end
  if type(item.blocked_by) == "table" and #item.blocked_by > 0 then
    table.insert(parts, "[blocked_by: " .. table.concat(item.blocked_by, ", ") .. "]")
  end
  if item.status == "delegated" or item.run_id or item.thread_id then
    local del_parts = {}
    if type(item.run_id) == "string" and item.run_id ~= "" then
      table.insert(del_parts, "run:" .. item.run_id)
    end
    if type(item.thread_id) == "string" and item.thread_id ~= "" then
      table.insert(del_parts, "thread:" .. item.thread_id)
    end
    if #del_parts > 0 then
      table.insert(parts, "[" .. table.concat(del_parts, " · ") .. "]")
    end
  end
  return table.concat(parts, " ")
end

local function append_plan_items(lines, items, opts, meta, bucket)
  for idx, item in ipairs(items) do
    local row = #lines + 1
    table.insert(lines, M.format_plan_item(item, opts))
    if meta and type(item) == "table" and type(item.id) == "string" and item.id ~= "" then
      meta.rows_by_line[row] = {
        id = item.id,
        bucket = bucket,
        index = idx,
        item = item,
      }
      meta.row_by_id[item.id] = row
    end
  end
end

---@class PideFormattedPlanMeta
---@field rows_by_line table<integer, table>
---@field row_by_id table<string, integer>
---@field plan PidePlan|nil

---@param raw_plan any
---@param opts? { detailed?: boolean, title?: string, empty_hint?: string }
---@return string[], PideFormattedPlanMeta
function M.format_plan_lines(raw_plan, opts)
  opts = opts or {}
  local plan = thread_plan.normalize(raw_plan)
  local meta = {
    rows_by_line = {},
    row_by_id = {},
    plan = plan,
  }
  local lines = {}

  if not opts.detailed then
    if not plan then
      return lines, meta
    end
    local goal = type(plan.goal) == "string" and vim.trim(plan.goal) or ""
    local items = type(plan.items) == "table" and plan.items or {}
    local loose = type(plan.loose) == "table" and plan.loose or {}
    if goal == "" and #items == 0 and #loose == 0 then
      return lines, meta
    end
    table.insert(lines, "## Plan")
    if goal ~= "" then
      table.insert(lines, "Goal: " .. goal)
    end
    append_plan_items(lines, items, opts, meta, "items")
    if #loose > 0 then
      table.insert(lines, "### Loose")
      append_plan_items(lines, loose, opts, meta, "loose")
    end
    table.insert(lines, "")
    return lines, meta
  end

  local title_suffix = type(opts.title) == "string" and opts.title ~= "" and (" · " .. opts.title)
    or ""
  local rev_tag = plan and string.format(" [rev=%d]", plan.revision) or " [no plan]"
  table.insert(lines, "## Plan" .. title_suffix .. rev_tag)

  if not plan then
    table.insert(lines, "Goal: (none)")
    table.insert(lines, "")
    table.insert(lines, opts.empty_hint or "  (no plan yet)")
    return lines, meta
  end

  local goal = type(plan.goal) == "string" and vim.trim(plan.goal) or ""
  table.insert(lines, "Goal: " .. (goal ~= "" and goal or "(none)"))
  table.insert(lines, "")
  table.insert(lines, "### Items")
  local items = type(plan.items) == "table" and plan.items or {}
  if #items == 0 then
    table.insert(lines, "  (no items)")
  else
    append_plan_items(lines, items, opts, meta, "items")
  end

  local loose = type(plan.loose) == "table" and plan.loose or {}
  if #loose > 0 then
    table.insert(lines, "")
    table.insert(lines, "### Loose")
    append_plan_items(lines, loose, opts, meta, "loose")
  end

  return lines, meta
end

---@param th table
---@return string[]
function M.render_thread_lines(th)
  local lines = {}
  if type(th.recovery_notice) == "string" and vim.trim(th.recovery_notice) ~= "" then
    table.insert(lines, "> " .. vim.trim(th.recovery_notice))
    table.insert(lines, "")
  end
  local plan_lines = M.format_plan_lines(th.plan)
  append_lines(lines, plan_lines)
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
  local images = nil
  if type(result) == "string" then
    text = result
  elseif type(result) == "table" then
    if type(result.content) == "table" or type(result.content) == "string" then
      local parsed_text, _, _, parsed_images = transcript.parse_content(result.content)
      text = parsed_text
      images = parsed_images
    elseif type(result.text) == "string" then
      text = result.text
    elseif type(result.path) == "string" then
      text = result.path
    end
  end
  if (not text or text == "") and type(images) == "table" and #images > 0 then
    return format_image_summary(images[1])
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
    local badge = external_delegation_badge(item.external_delegation, name)
    if item.running then
      table.insert(
        out,
        string.format("- running `%s`%s%s", name, badge, format_tool_args(item.args))
      )
    else
      local state = item.is_error and "error" or "done"
      local suffix = item.summary and item.summary ~= "" and (" — " .. item.summary) or ""
      table.insert(out, string.format("- %s `%s`%s%s", state, name, badge, suffix))
    end
  end
  return out
end

return M
