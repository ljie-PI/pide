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

---@class PidePrConfirmation
---@field project_id string|nil
---@field ws_id string|nil
---@field root string|nil
---@field remote string|nil
---@field push_url string|nil
---@field target_repo string|nil
---@field branch string|nil
---@field target_ref string|nil
---@field base_ref string|nil
---@field base_branch string|nil
---@field base_sha string|nil
---@field head_sha string|nil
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

---@param s string
---@return boolean
local function is_remote_url(s)
  return s:match("^[%a][%w+.-]*://") ~= nil or s:match("^[^@%s]+@[^:/%s]+:") ~= nil
end

---@param value any
---@return string|nil
function M.normalize_remote_url(value)
  local s = clean_str(value)
  if not s then
    return nil
  end
  if not is_remote_url(s) and util.is_abs_path(s) then
    return util.normalize_path(s)
  end
  return s
end

---@param a any
---@param b any
---@return boolean
function M.remote_url_eq(a, b)
  if a == nil and b == nil then
    return true
  end
  if type(a) ~= "string" or type(b) ~= "string" then
    return false
  end
  if
    not is_remote_url(a)
    and not is_remote_url(b)
    and util.is_abs_path(a)
    and util.is_abs_path(b)
  then
    return util.path_eq(util.normalize_path(a), util.normalize_path(b))
  end
  return a == b
end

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
  local body = nil
  if type(fields.body) == "string" then
    body = vim.trim(fields.body)
  end
  local draft = nil
  if fields.draft ~= nil then
    draft = fields.draft == true
  end

  return {
    project_id = normalize_optional_path(fields.project_id),
    ws_id = clean_str(fields.ws_id),
    root = normalize_optional_path(fields.root),
    remote = clean_str(fields.remote),
    push_url = M.normalize_remote_url(fields.push_url),
    target_repo = clean_str(fields.target_repo),
    branch = branch,
    target_ref = target_ref,
    base_ref = clean_str(fields.base_ref),
    base_branch = clean_str(fields.base_branch),
    base_sha = clean_str(fields.base_sha),
    head_sha = clean_str(fields.head_sha),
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
  if field == "head_sha" or field == "base_sha" then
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
