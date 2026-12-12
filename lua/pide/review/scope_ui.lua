--- `:PideReview` scope argument parsing and `:PideReviewScope` floating picker UI.
local review_refs = require("pide.review.refs")
local ui = require("pide.ui")
local util = require("pide.util")

local M = {}

local SCOPE_PREFIXES = {
  uncommitted = true,
  branch = true,
  commit = true,
  merge_base = true,
  ["merge-base"] = true,
  refs = true,
}

local function split_range_pair(val)
  local base_part, head_part = val:match("^(.-)%.%.(.*)$")
  if base_part == nil then
    return nil, nil
  end
  return vim.trim(base_part), vim.trim(head_part)
end

---@param kind string
---@param raw_value string
---@return PideReviewScopeSpec|nil, string|nil
function M.parse_scope_token(kind, raw_value)
  local value = vim.trim(raw_value or "")
  if kind == "uncommitted" then
    if value == "" then
      return { kind = "uncommitted" }, nil
    end
    return { kind = "uncommitted", base_ref = value }, nil
  end
  if kind == "branch" then
    if value == "" then
      return { kind = "branch" }, nil
    end
    local base_part, head_part = split_range_pair(value)
    if base_part ~= nil then
      if base_part == "" then
        return nil, "branch scope requires a non-empty base branch"
      end
      return {
        kind = "branch",
        branch = base_part,
        head_ref = head_part ~= "" and head_part or nil,
      },
        nil
    end
    return { kind = "branch", branch = value }, nil
  end
  if kind == "commit" then
    if value == "" then
      return { kind = "commit" }, nil
    end
    return { kind = "commit", commit = value }, nil
  end
  if kind == "merge_base" or kind == "merge-base" then
    if value == "" then
      return nil, "merge_base scope requires <base> or <base>..<head>"
    end
    local base_part, head_part = split_range_pair(value)
    if base_part ~= nil then
      if base_part == "" then
        return nil, "merge_base scope requires a non-empty base ref"
      end
      return {
        kind = "merge_base",
        base_ref = base_part,
        head_ref = head_part ~= "" and head_part or nil,
      },
        nil
    end
    return { kind = "merge_base", base_ref = value }, nil
  end
  if kind == "refs" then
    local base_part, head_part = split_range_pair(value)
    if not base_part or base_part == "" or not head_part or head_part == "" then
      return nil, "refs scope requires <base>..<head>"
    end
    return { kind = "refs", base_ref = base_part, head_ref = head_part }, nil
  end
  return nil, "unknown review scope kind: " .. tostring(kind)
end

---@param raw_args? string
---@return PideReviewOpenOpts|nil, string|nil
function M.parse_review_args(raw_args)
  local trimmed = vim.trim(raw_args or "")
  if trimmed == "" then
    return {}, nil
  end

  local first, rest = trimmed:match("^(%S+)%s*(.*)$")
  local key, eq_val = first:match("^([%w_%-]+)=(.*)$")
  if key and SCOPE_PREFIXES[key] then
    if eq_val == "" then
      return nil, string.format("%s= requires a value", key)
    end
    local scope, err = M.parse_scope_token(key, eq_val)
    if not scope then
      return nil, err
    end
    local file = util.non_empty(vim.trim(rest or ""))
    return { scope = scope, file = file }, nil
  end

  if SCOPE_PREFIXES[first] then
    local scope, err = M.parse_scope_token(first, "")
    if not scope then
      return nil, err
    end
    local file = util.non_empty(vim.trim(rest or ""))
    return { scope = scope, file = file }, nil
  end

  return { file = trimmed }, nil
end

---@class PideReviewScopePickerOpts
---@field ws_id? string
---@field silent? boolean
---@field on_select? fun(scope: PideReviewScopeSpec)

---@param ws table
---@param opts? PideReviewScopePickerOpts
---@param open_review fun(open_opts: PideReviewOpenOpts)
---@return table|nil, string|nil
function M.open_scope_picker(ws, opts, open_review)
  opts = opts or {}

  local default_branch = review_refs.resolve_default_branch(ws.root)
  local items = {
    {
      id = "uncommitted",
      key = "u",
      label = "[u] Uncommitted changes (HEAD..worktree)",
      scope = { kind = "uncommitted" },
    },
    {
      id = "commit_head",
      key = "c",
      label = "[c] Latest commit (HEAD)",
      scope = { kind = "commit", commit = "HEAD" },
    },
  }
  if default_branch then
    table.insert(items, {
      id = "branch_default",
      key = "b",
      label = string.format("[b] Branch vs %s (merge-base..HEAD)", default_branch),
      scope = { kind = "branch", branch = default_branch },
    })
  end
  table.insert(items, {
    id = "branch_custom",
    key = default_branch and "B" or "b",
    label = string.format("[%s] Branch... (enter base branch)", default_branch and "B" or "b"),
    prompt_kind = "branch",
    prompt_title = "Branch base ref (e.g. main or main..HEAD)",
  })
  table.insert(items, {
    id = "commit_custom",
    key = "C",
    label = "[C] Commit... (enter commit ref)",
    prompt_kind = "commit",
    prompt_title = "Commit ref (e.g. HEAD~1 or SHA)",
  })
  table.insert(items, {
    id = "merge_base",
    key = "m",
    label = "[m] Merge-base... (<base>..<head>)",
    prompt_kind = "merge_base",
    prompt_title = "Merge-base refs (<base> or <base>..<head>)",
  })
  table.insert(items, {
    id = "refs",
    key = "r",
    label = "[r] Ref range... (<base>..<head>)",
    prompt_kind = "refs",
    prompt_title = "Ref range (<base>..<head>)",
  })

  local function apply_scope(scope)
    if type(opts.on_select) == "function" then
      opts.on_select(scope)
      return
    end
    open_review({ ws_id = ws.id, scope = scope, silent = opts.silent })
  end

  return ui.floats.open_picker({
    title = "Review Scope",
    footer = "j/k move · key/Enter select · Esc close",
    items = items,
    on_select = function(item)
      if item.scope then
        apply_scope(item.scope)
        return
      end
      if item.prompt_kind then
        ui.floats.open_input({
          relative = "editor",
          title = item.prompt_title,
          footer = "Enter open review · Esc cancel",
          on_submit = function(text)
            local scope, err = M.parse_scope_token(item.prompt_kind, text)
            if not scope then
              if not opts.silent then
                util.notify("PideReviewScope: " .. tostring(err), vim.log.levels.WARN)
              end
              return
            end
            apply_scope(scope)
          end,
        })
      end
    end,
  }),
    nil
end

return M
