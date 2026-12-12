--- Plan doc Markdown generation, atomic `.pide/plans/<thread_id>.md` sync, and revision trail.
local thread_plan = require("pide.thread.plan")
local thread_store = require("pide.thread.store")
local transcript_format = require("pide.thread.transcript_format")
local workspace = require("pide.workspace")

local M = {}

---@class PidePlanDocHistoryEntry
---@field revision integer
---@field doc_hash string
---@field prev_doc_hash string|nil
---@field updated_at integer

---@class PidePlanDocSyncResult
---@field path string
---@field rel_path string
---@field revision integer
---@field doc_hash string
---@field updated boolean
---@field history PidePlanDocHistoryEntry[]

local function sanitize_id(thread_id)
  return tostring(thread_id or ""):gsub("[^%w%._%-]", "_")
end

---@param thread_id string
---@return string
function M.doc_filename(thread_id)
  return sanitize_id(thread_id) .. ".md"
end

---@param thread_id string
---@return string
function M.rel_path(thread_id)
  return ".pide/plans/" .. M.doc_filename(thread_id)
end

---@param thread_id string
---@return string
function M.store_rel_path(thread_id)
  return "plans/" .. M.doc_filename(thread_id)
end

---@param ws table
---@param thread_id string
---@return string
function M.abs_path(ws, thread_id)
  return ws.root .. "/" .. M.rel_path(thread_id)
end

local function append_item_lines(lines, items)
  if #items == 0 then
    table.insert(lines, "_No items yet._")
    return
  end
  for _, item in ipairs(items) do
    table.insert(lines, transcript_format.format_plan_item(item, { detailed = true }))
    for _, step in ipairs(item.steps or {}) do
      local summary = type(step.summary) == "string"
          and vim.trim(step.summary) ~= ""
          and step.summary
        or (type(step.brief) == "string" and vim.trim(step.brief) ~= "" and step.brief or nil)
      local detail = string.format(
        "  - step rev %d [%s]",
        step.revision or 1,
        tostring(step.status or "pending")
      )
      if summary then
        detail = detail .. ": " .. summary
      end
      table.insert(lines, detail)
    end
  end
end

local function collect_prior_history(history, current_revision)
  local out = {}
  for _, entry in ipairs(history or {}) do
    if
      type(entry) == "table"
      and type(entry.revision) == "number"
      and entry.revision < current_revision
      and type(entry.doc_hash) == "string"
      and entry.doc_hash ~= ""
    then
      table.insert(out, vim.deepcopy(entry))
    end
  end
  return out
end

---@param th table
---@param plan PidePlan
---@param prior_history? PidePlanDocHistoryEntry[]
---@return string
function M.render(th, plan, prior_history)
  local title = tostring(th.title or th.id or "Plan")
  local goal = type(plan.goal) == "string" and vim.trim(plan.goal) or ""
  local lines = {
    "# Plan: " .. title,
    "",
    "- Thread: `" .. tostring(th.id) .. "`",
    "- Revision: " .. tostring(plan.revision),
    "",
    "## Goal",
    "",
    goal ~= "" and goal or "_No goal set._",
    "",
    "## Items",
    "",
  }

  append_item_lines(lines, plan.items or {})

  if type(plan.loose) == "table" and #plan.loose > 0 then
    table.insert(lines, "")
    table.insert(lines, "## Loose Items")
    table.insert(lines, "")
    append_item_lines(lines, plan.loose)
  end

  if type(prior_history) == "table" and #prior_history > 0 then
    table.insert(lines, "")
    table.insert(lines, "## Revision History")
    table.insert(lines, "")
    for _, entry in ipairs(prior_history) do
      table.insert(lines, string.format("- rev %d: `%s`", entry.revision, entry.doc_hash))
    end
  end

  return table.concat(lines, "\n") .. "\n"
end

---@param th table
---@param on_persist fun(ws_id: string)
---@param on_event fun(ev: table)
---@param opts? { force?: boolean }
---@return PidePlanDocSyncResult|nil, string|nil
function M.sync(th, on_persist, on_event, opts)
  opts = opts or {}
  if type(th) ~= "table" then
    return nil, "invalid thread"
  end
  local plan = th.plan ~= nil and thread_plan.normalize(th.plan) or nil
  if not plan then
    return nil, "thread has no plan"
  end
  local ws = workspace.get(th.ws_id)
  if not ws then
    return nil, "unknown workspace: " .. tostring(th.ws_id)
  end
  if thread_store.is_workspace_read_only(th.ws_id) then
    return nil, "read_only"
  end

  local rel_path = M.rel_path(th.id)
  local abs_path = M.abs_path(ws, th.id)
  local synced_on_disk = th.plan_doc_revision == plan.revision
    and type(th.plan_doc_hash) == "string"
    and th.plan_doc_hash ~= ""
    and vim.fn.filereadable(abs_path) == 1

  if not opts.force and synced_on_disk then
    return {
      path = abs_path,
      rel_path = rel_path,
      revision = plan.revision,
      doc_hash = th.plan_doc_hash,
      updated = false,
      history = vim.deepcopy(th.plan_doc_history or {}),
    },
      nil
  end

  local prior_history = collect_prior_history(th.plan_doc_history, plan.revision)
  local content = M.render(th, plan, prior_history)
  local doc_hash = vim.fn.sha256(content)

  local ok_write, write_err = ws.store:write_text(M.store_rel_path(th.id), content, { sync = true })
  if not ok_write then
    return nil, write_err
  end

  local prev_hash = #prior_history > 0 and prior_history[#prior_history].doc_hash or nil
  local next_history = vim.deepcopy(prior_history)
  table.insert(next_history, {
    revision = plan.revision,
    doc_hash = doc_hash,
    prev_doc_hash = prev_hash,
    updated_at = os.time(),
  })

  th.plan_doc_revision = plan.revision
  th.plan_doc_hash = doc_hash
  th.plan_doc_history = next_history

  if type(on_persist) == "function" then
    on_persist(th.ws_id)
  end
  workspace.refresh_external_changes({ abs_path })
  if type(on_event) == "function" then
    on_event({
      type = "plan_doc_synced",
      thread_id = th.id,
      path = abs_path,
      rel_path = rel_path,
      revision = plan.revision,
      doc_hash = doc_hash,
    })
  end

  return {
    path = abs_path,
    rel_path = rel_path,
    revision = plan.revision,
    doc_hash = doc_hash,
    updated = true,
    history = vim.deepcopy(next_history),
  },
    nil
end

return M
