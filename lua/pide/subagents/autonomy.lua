--- Non-interactive subagent autonomy policy and Pi RPC `extension_ui_request` classifier/responder.
local util = require("pide.util")

local M = {}

M.NOTIFICATION_METHODS = {
  notify = true,
  setStatus = true,
  setWidget = true,
  setTitle = true,
  set_editor_text = true,
}

M.DIALOG_METHODS = {
  confirm = true,
  select = true,
  input = true,
  editor = true,
}

local HIGH_RISK_LEVELS = {
  high = true,
  critical = true,
  irreversible = true,
  destructive = true,
}

local HIGH_RISK_PATTERNS = {
  { label = "git push", pattern = "git%s+push%f[%A]" },
  { label = "force push", pattern = "force[%s%-]+push%f[%A]" },
  { label = "push --force", pattern = "%f[%a]push%s+%-%-force%f[%A]" },
  { label = "push -f", pattern = "%f[%a]push%s+%-f%f[%W]" },
  { label = "push remote", pattern = "%f[%a]push%s+.*remote" },
  { label = "push to", pattern = "%f[%a]push%s+to%s+" },
  { label = "reset --hard", pattern = "reset%s+%-%-hard%f[%A]" },
  { label = "git clean", pattern = "git%s+clean%f[%A]" },
  { label = "rm", pattern = "%f[%a]rm%s+" },
  { label = "kubectl delete", pattern = "kubectl%s+delete%f[%A]" },
  { label = "terraform destroy", pattern = "terraform%s+destroy%f[%A]" },
  { label = "delete branch", pattern = "%f[%a]delete%s+branch%f[%A]" },
  { label = "delete", pattern = "%f[%a]delete%f[%A]" },
  { label = "drop table", pattern = "%f[%a]drop%s+table%f[%A]" },
  { label = "drop database", pattern = "%f[%a]drop%s+database%f[%A]" },
  { label = "drop schema", pattern = "%f[%a]drop%s+schema%f[%A]" },
  { label = "drop index", pattern = "%f[%a]drop%s+index%f[%A]" },
  { label = "destroy", pattern = "%f[%a]destroy%f[%A]" },
  { label = "purge", pattern = "%f[%a]purge%f[%A]" },
  { label = "truncate", pattern = "%f[%a]truncate%f[%A]" },
  { label = "publish", pattern = "%f[%a]publish%f[%A]" },
  { label = "deploy", pattern = "%f[%a]deploy%f[%A]" },
  { label = "create pr", pattern = "create%s+pr%f[%A]" },
  { label = "open pr", pattern = "open%s+pr%f[%A]" },
  { label = "merge pr", pattern = "merge%s+pr%f[%A]" },
  { label = "pull request", pattern = "pull%s+request%f[%A]" },
  { label = "side workspace", pattern = "side%s+workspace%f[%A]" },
  { label = "overwrite", pattern = "%f[%a]overwrit" },
  { label = "irreversible", pattern = "%f[%a]irreversible%f[%A]" },
  { label = "destructive", pattern = "%f[%a]destructive%f[%A]" },
  { label = "credentials", pattern = "%f[%a]credentials?%f[%A]" },
  { label = "secret token", pattern = "%f[%a]secret[%s_%-]+tokens?%f[%A]" },
  { label = "secret", pattern = "%f[%a]secrets?%f[%A]" },
  { label = "api token", pattern = "%f[%a]api[%s_%-]+tokens?%f[%A]" },
  { label = "auth token", pattern = "%f[%a]auth[%s_%-]+tokens?%f[%A]" },
  { label = "access token", pattern = "%f[%a]access[%s_%-]+tokens?%f[%A]" },
  { label = "bearer token", pattern = "%f[%a]bearer[%s_%-]+tokens?%f[%A]" },
  { label = "github token", pattern = "%f[%a]github[%s_%-]+tokens?%f[%A]" },
  { label = "password", pattern = "%f[%a]passwords?%f[%A]" },
  { label = "api key", pattern = "api[%s_%-]+keys?%f[%A]" },
  { label = "强推", pattern = "强推", plain = true },
  { label = "推送", pattern = "推送", plain = true },
  { label = "删分支", pattern = "删分支", plain = true },
  { label = "删除", pattern = "删除", plain = true },
  { label = "清空", pattern = "清空", plain = true },
  { label = "覆盖", pattern = "覆盖", plain = true },
  { label = "发布", pattern = "发布", plain = true },
  { label = "部署", pattern = "部署", plain = true },
  { label = "不可逆", pattern = "不可逆", plain = true },
  { label = "高危", pattern = "高危", plain = true },
  { label = "破坏性", pattern = "破坏性", plain = true },
  { label = "凭据", pattern = "凭据", plain = true },
  { label = "密钥", pattern = "密钥", plain = true },
  { label = "令牌", pattern = "令牌", plain = true },
  { label = "密码", pattern = "密码", plain = true },
  { label = "创建 PR", pattern = "创建%s*pr%f[%A]" },
  { label = "提交 PR", pattern = "提交%s*pr%f[%A]" },
  { label = "合并 PR", pattern = "合并%s*pr%f[%A]" },
  { label = "强行重置", pattern = "强行重置", plain = true },
  { label = "硬重置", pattern = "硬重置", plain = true },
}

local TEXT_FIELDS = {
  "title",
  "message",
  "prompt",
  "description",
  "body",
  "detail",
  "text",
}

M.AUTONOMY_POLICY = table.concat({
  "Autonomy Policy:",
  "- Make reversible engineering and implementation choices autonomously without"
    .. " prompting the user, and state your rationale concisely in your response.",
  "- Do not pause on routine confirmations or formatting/implementation selections;"
    .. " non-interactive dialogs default to cancelled so choose the safest reversible"
    .. " option directly and explain why.",
  "- Only stop and wait for explicit user confirmation before irreversible or"
    .. " high-risk operations (such as git push, force push, reset --hard, git clean,"
    .. " rm, deleting branches, kubectl delete, terraform destroy, drop, publishing/deploying,"
    .. " creating PRs, side-workspace creation, overwriting state, or handling"
    .. " credentials/secrets/tokens).",
}, "\n")

local function match_high_risk_text(text)
  if type(text) ~= "string" or text == "" then
    return nil
  end
  local lower = text:lower()
  for _, spec in ipairs(HIGH_RISK_PATTERNS) do
    if lower:find(spec.pattern, 1, spec.plain == true) then
      return spec.label
    end
  end
  return nil
end

local function collect_request_text(req)
  local parts = {}
  for _, key in ipairs(TEXT_FIELDS) do
    local val = util.non_empty(req[key])
    if val then
      table.insert(parts, val)
    end
  end
  return table.concat(parts, " ")
end

local function option_has_value(opt)
  if type(opt) == "string" then
    return true
  end
  if type(opt) == "table" then
    return type(opt.value) == "string"
      or type(opt.label) == "string"
      or type(opt.text) == "string"
      or type(opt.name) == "string"
  end
  return false
end

local function option_search_text(opt)
  if type(opt) == "string" then
    return opt
  end
  if type(opt) == "table" then
    local parts = {}
    for _, key in ipairs({ "label", "value", "text", "name", "description" }) do
      if type(opt[key]) == "string" and opt[key] ~= "" then
        table.insert(parts, opt[key])
      end
    end
    return table.concat(parts, " ")
  end
  return ""
end

local function option_is_high_risk(opt)
  if type(opt) == "table" then
    if opt.destructive == true or opt.irreversible == true then
      return true
    end
    if type(opt.risk) == "string" and HIGH_RISK_LEVELS[opt.risk:lower()] then
      return true
    end
  end
  return match_high_risk_text(option_search_text(opt)) ~= nil
end

local function all_options_high_risk(options)
  if type(options) ~= "table" or #options == 0 then
    return false
  end
  local saw_valid = false
  for _, opt in ipairs(options) do
    if option_has_value(opt) then
      saw_valid = true
      if not option_is_high_risk(opt) then
        return false
      end
    end
  end
  return saw_valid
end

---@return string
function M.build_policy_section()
  return M.AUTONOMY_POLICY
end

---@param req table|string|nil
---@return table
function M.classify_request(req)
  local method
  if type(req) == "string" then
    method = req
  elseif type(req) == "table" then
    method = type(req.method) == "string" and req.method or nil
  end

  if method and M.NOTIFICATION_METHODS[method] then
    return {
      method = method,
      category = "notification",
      blocking = false,
      expects_response = false,
    }
  end
  if method and M.DIALOG_METHODS[method] then
    return {
      method = method,
      category = "dialog",
      blocking = true,
      expects_response = true,
    }
  end
  return {
    method = method,
    category = "unknown",
    blocking = false,
    expects_response = false,
  }
end

---@param req table|nil
---@return boolean, string|nil
function M.is_high_risk(req)
  if type(req) ~= "table" then
    return false, nil
  end
  if req.irreversible == true then
    return true, "flag:irreversible"
  end
  if req.destructive == true then
    return true, "flag:destructive"
  end
  if req.requires_confirmation == true or req.requiresConfirmation == true then
    return true, "flag:requires_confirmation"
  end
  if type(req.risk) == "string" then
    local level = req.risk:lower()
    if HIGH_RISK_LEVELS[level] then
      return true, "flag:risk=" .. level
    end
  end

  local matched = match_high_risk_text(collect_request_text(req))
  if matched then
    return true, "keyword:" .. matched
  end
  if req.method == "select" and all_options_high_risk(req.options) then
    return true, "options:all_high_risk"
  end
  return false, nil
end

---@param req table|nil
---@return table
function M.evaluate_request(req)
  local info = M.classify_request(req)
  if info.category == "notification" then
    return {
      method = info.method,
      category = "notification",
      action = "notification",
      blocking = false,
      high_risk = false,
      reply = nil,
      reason = string.format("read-only notification (%s) handled non-blockingly", info.method),
    }
  end

  if info.category ~= "dialog" then
    return {
      method = info.method,
      category = "unknown",
      action = "ignore",
      blocking = false,
      high_risk = false,
      reply = nil,
      reason = "unrecognized extension_ui_request method: " .. tostring(info.method),
    }
  end

  local high_risk, risk_reason = M.is_high_risk(req)
  if high_risk then
    return {
      method = info.method,
      category = "dialog",
      action = "confirm_required",
      blocking = true,
      high_risk = true,
      risk_reason = risk_reason,
      reply = nil,
      reason = string.format(
        "irreversible/high-risk operation requires explicit confirmation (%s)",
        tostring(risk_reason)
      ),
    }
  end

  -- B0-4: non-interactive subagents reply fail-closed `{ cancelled = true }` to all 4
  -- non-high-risk blocking dialog methods (confirm -> false, select/input/editor -> undefined).
  return {
    method = info.method,
    category = "dialog",
    action = "auto_respond",
    blocking = true,
    high_risk = false,
    reply = { cancelled = true },
    reason = string.format(
      "non-interactive subagent fail-closed default for %s: cancelled",
      info.method
    ),
  }
end

---@param req table
---@param evaluation table
---@return table
function M.build_decision_record(req, evaluation)
  return {
    id = req.id,
    method = req.method,
    title = util.non_empty(req.title)
      or util.non_empty(req.message)
      or util.non_empty(req.prompt)
      or tostring(req.method or ""),
    response = evaluation.reply and vim.deepcopy(evaluation.reply) or nil,
    reason = evaluation.reason,
    timestamp = os.time(),
  }
end

return M
