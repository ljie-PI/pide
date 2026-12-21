--- Reusable PR target snapshot, drift comparison, and authorization verification helpers.
local util = require("pide.util")

local M = {}

M.UNAUTHORIZED = "pr_submit_unauthorized"

M.TARGET_FIELDS = {
  "project_id",
  "ws_id",
  "root",
  "remote",
  "push_url",
  "target_repo",
  "branch",
  "target_ref",
  "base_ref",
  "base_branch",
  "base_sha",
  "head_sha",
}

local CONTENT_FIELDS = {
  "title",
  "body",
  "draft",
}

M.ALL_FIELDS = vim.list_extend(vim.list_slice(M.TARGET_FIELDS), CONTENT_FIELDS)

M.CREATE_FIELDS = vim.list_extend({ "operation" }, vim.list_slice(M.ALL_FIELDS))

M.SYNC_BASE_FIELDS = {
  "operation",
  "project_id",
  "ws_id",
  "root",
  "remote",
  "push_url",
  "branch",
  "target_ref",
  "base_ref",
  "base_branch",
  "base_sha",
  "head_sha",
  "sync_mode",
}

M.UPDATE_FIELDS = {
  "operation",
  "project_id",
  "ws_id",
  "root",
  "remote",
  "push_url",
  "target_repo",
  "branch",
  "pr_number",
  "pr_url",
  "remote_title",
  "remote_body",
  "remote_head_sha",
  "title",
  "body",
}

M.MARK_READY_FIELDS = {
  "operation",
  "project_id",
  "ws_id",
  "root",
  "remote",
  "push_url",
  "target_repo",
  "branch",
  "pr_number",
  "pr_url",
  "head_sha",
  "remote_head_sha",
  "remote_state",
  "remote_draft",
}

M.MERGE_FIELDS = {
  "operation",
  "merge_method",
  "project_id",
  "ws_id",
  "root",
  "remote",
  "push_url",
  "target_repo",
  "branch",
  "base_branch",
  "pr_number",
  "pr_url",
  "head_sha",
  "remote_head_sha",
  "remote_base_ref",
  "remote_state",
  "remote_draft",
}

M.REOPEN_FIELDS = {
  "operation",
  "project_id",
  "ws_id",
  "root",
  "remote",
  "push_url",
  "target_repo",
  "branch",
  "pr_number",
  "pr_url",
  "head_sha",
  "remote_head_sha",
  "remote_base_ref",
  "remote_state",
}

M.DELETE_REMOTE_BRANCH_FIELDS = {
  "operation",
  "project_id",
  "ws_id",
  "root",
  "remote",
  "push_url",
  "target_repo",
  "source_repo",
  "branch",
  "target_ref",
  "pr_number",
  "pr_url",
  "remote_head_sha",
  "remote_ref_sha",
}

local invalidated_confirmations = {}

---@class PidePrConfirmation
---@field operation? string
---@field sync_mode? "merge"|"rebase"
---@field merge_method? "squash"|"merge"|"rebase"
---@field project_id string|nil
---@field ws_id string|nil
---@field root string|nil
---@field remote string|nil
---@field push_url string|nil
---@field target_repo string|nil
---@field source_repo string|nil
---@field branch string|nil
---@field target_ref string|nil
---@field base_ref string|nil
---@field base_branch string|nil
---@field base_sha string|nil
---@field head_sha string|nil
---@field pr_number integer|nil
---@field pr_url string|nil
---@field remote_title string|nil
---@field remote_body string|nil
---@field remote_head_sha string|nil
---@field remote_ref_sha string|nil
---@field remote_base_ref string|nil
---@field remote_state string|nil
---@field remote_draft boolean|nil
---@field remote_updated_at string|nil
---@field title string|nil
---@field body string|nil
---@field draft boolean|nil
---@field version integer|nil
---@field confirmation_id string|nil
---@field invalidated boolean
---@field invalidated_reason string|nil

---@class PidePrMismatch
---@field field string
---@field expected any
---@field actual any

---@class PidePrCompareResult
---@field ok boolean
---@field mismatches PidePrMismatch[]
---@field diff table<string, { expected: any, actual: any }>

---@param value any
---@return string|nil
local function clean_str(value)
  if type(value) ~= "string" then
    return nil
  end
  return util.non_empty(vim.trim(value))
end

---@param value any
---@return string|nil
local function normalize_optional_path(value)
  local s = clean_str(value)
  if not s then
    return nil
  end
  return util.normalize_path(s)
end

M.normalize_remote_url = util.normalize_remote_url
M.remote_url_eq = util.remote_url_eq

---@param branch string|nil
---@return string|nil
function M.full_branch_ref(branch)
  local clean = clean_str(branch)
  if not clean then
    return nil
  end
  if vim.startswith(clean, "refs/heads/") then
    return clean
  end
  return "refs/heads/" .. clean
end

---@param sha string|nil
---@return string
function M.short_sha(sha)
  if type(sha) ~= "string" or sha == "" then
    return "?"
  end
  return sha:sub(1, 7)
end

---@param value any
---@return string|nil
function M.normalize_body(value)
  if type(value) ~= "string" then
    return nil
  end
  return vim.trim((value:gsub("\r\n", "\n"):gsub("\r", "\n")))
end

---@param confirmation_id string|nil
---@param reason? string
function M.invalidate(confirmation_id, reason)
  local id = clean_str(confirmation_id)
  if not id then
    return
  end
  invalidated_confirmations[id] = clean_str(reason) or "invalidated"
end

---@param confirmation_id string|nil
---@return string|nil
function M.invalidated_reason(confirmation_id)
  local id = clean_str(confirmation_id)
  if not id then
    return nil
  end
  return invalidated_confirmations[id]
end

---@param confirmation table|nil
---@return string|nil
function M.check_invalidated(confirmation)
  if type(confirmation) ~= "table" then
    return nil
  end
  local reason = M.invalidated_reason(confirmation.confirmation_id)
  if reason then
    return reason
  end
  if confirmation.invalidated == true then
    return clean_str(confirmation.invalidated_reason) or "invalidated"
  end
  return nil
end

function M.reset()
  invalidated_confirmations = {}
end

---@param fields? table
---@return PidePrConfirmation
function M.build_snapshot(fields)
  fields = type(fields) == "table" and fields or {}
  local branch = clean_str(fields.branch)
  local target_ref = clean_str(fields.target_ref) or M.full_branch_ref(branch)
  local title = nil
  if type(fields.title) == "string" then
    title = vim.trim(fields.title)
  end
  local body = M.normalize_body(fields.body)
  local remote_title = nil
  if type(fields.remote_title) == "string" then
    remote_title = vim.trim(fields.remote_title)
  end
  local remote_body = M.normalize_body(fields.remote_body)
  local draft = nil
  if fields.draft ~= nil then
    draft = fields.draft == true
  end
  local remote_draft = nil
  if fields.remote_draft ~= nil then
    remote_draft = fields.remote_draft == true
  end

  return {
    operation = clean_str(fields.operation),
    sync_mode = clean_str(fields.sync_mode),
    merge_method = clean_str(fields.merge_method),
    project_id = normalize_optional_path(fields.project_id),
    ws_id = clean_str(fields.ws_id),
    root = normalize_optional_path(fields.root),
    remote = clean_str(fields.remote),
    push_url = M.normalize_remote_url(fields.push_url),
    target_repo = clean_str(fields.target_repo),
    source_repo = clean_str(fields.source_repo),
    branch = branch,
    target_ref = target_ref,
    base_ref = clean_str(fields.base_ref),
    base_branch = clean_str(fields.base_branch),
    base_sha = clean_str(fields.base_sha),
    head_sha = clean_str(fields.head_sha),
    pr_number = tonumber(fields.pr_number),
    pr_url = clean_str(fields.pr_url),
    remote_title = remote_title,
    remote_body = remote_body,
    remote_head_sha = clean_str(fields.remote_head_sha),
    remote_ref_sha = clean_str(fields.remote_ref_sha),
    remote_base_ref = clean_str(fields.remote_base_ref),
    remote_state = clean_str(fields.remote_state),
    remote_draft = remote_draft,
    remote_updated_at = clean_str(fields.remote_updated_at),
    title = title,
    body = body,
    draft = draft,
    version = tonumber(fields.version),
    confirmation_id = clean_str(fields.confirmation_id),
    invalidated = fields.invalidated == true,
    invalidated_reason = clean_str(fields.invalidated_reason),
  }
end

---@param field string
---@param a any
---@param b any
---@return boolean
local function values_equal(field, a, b)
  if a == nil and b == nil then
    return true
  end
  if a == nil or b == nil then
    return false
  end
  if field == "root" or field == "project_id" then
    if type(a) ~= "string" or type(b) ~= "string" then
      return false
    end
    return util.path_eq(util.normalize_path(a), util.normalize_path(b))
  end
  if field == "push_url" then
    return M.remote_url_eq(a, b)
  end
  if
    field == "head_sha"
    or field == "base_sha"
    or field == "remote_head_sha"
    or field == "remote_ref_sha"
    or field == "target_repo"
    or field == "source_repo"
  then
    if type(a) ~= "string" or type(b) ~= "string" then
      return false
    end
    return a:lower() == b:lower()
  end
  return a == b
end

---@param expected table|nil
---@param actual table|nil
---@param opts? { fields?: string[], include_content?: boolean, only_present?: boolean }
---@return PidePrCompareResult
function M.compare(expected, actual, opts)
  opts = opts or {}
  if type(expected) ~= "table" or type(actual) ~= "table" then
    local mismatch = {
      field = "confirmation",
      expected = type(expected),
      actual = type(actual),
    }
    return {
      ok = false,
      mismatches = { mismatch },
      diff = { confirmation = { expected = type(expected), actual = type(actual) } },
    }
  end

  local exp = M.build_snapshot(expected)
  local act = M.build_snapshot(actual)
  local fields = opts.fields
  if type(fields) ~= "table" then
    fields = opts.include_content == false and M.TARGET_FIELDS or M.ALL_FIELDS
  end

  local mismatches = {}
  local diff = {}
  for _, field in ipairs(fields) do
    if not opts.only_present or expected[field] ~= nil then
      local ev = exp[field]
      local av = act[field]
      if not values_equal(field, ev, av) then
        table.insert(mismatches, {
          field = field,
          expected = ev,
          actual = av,
        })
        diff[field] = { expected = ev, actual = av }
      end
    end
  end

  return {
    ok = #mismatches == 0,
    mismatches = mismatches,
    diff = diff,
  }
end

---@param mismatches PidePrMismatch[]
---@return string
function M.format_mismatches(mismatches)
  local names = {}
  for _, item in ipairs(mismatches or {}) do
    table.insert(names, tostring(item.field))
  end
  return table.concat(names, ", ")
end

return M
