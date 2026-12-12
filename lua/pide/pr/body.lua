--- PR title/body composition from repo PR template, git ref-to-ref evidence, and `run_ephemeral`.
local pr_preflight = require("pide.pr.preflight")
local review = require("pide.review")
local thread = require("pide.thread")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local DEFAULT_TIMEOUT_MS = 15000

M.TEMPLATE_CANDIDATES = {
  ".github/pull_request_template.md",
  ".github/PULL_REQUEST_TEMPLATE.md",
  "docs/pull_request_template.md",
  "PULL_REQUEST_TEMPLATE.md",
}

---@class PidePrComposeOpts
---@field base_ref? string
---@field head_ref? string
---@field media? string[]
---@field extra_evidence? string|string[]
---@field ephemeral_runner? fun(opts: table): table
---@field thread_id? string
---@field provider? string
---@field model? string
---@field thinking? string
---@field command? string|string[]
---@field timeout_ms? integer

---@class PidePrComposeResult
---@field title string
---@field body string
---@field evidence string[]
---@field source "pi"|"fallback"
---@field fallback boolean
---@field fallback_reason string|nil
---@field template_path string|nil
---@field base_ref string
---@field head_ref string
---@field changed_files table[]
---@field media string[]

---@param root string
---@return { path: string, content: string }|nil
local function discover_pr_template(root)
  for _, rel in ipairs(M.TEMPLATE_CANDIDATES) do
    local full = root .. "/" .. rel
    if vim.fn.filereadable(full) == 1 then
      local content = workspace.read_file(full)
      if type(content) == "string" and vim.trim(content) ~= "" then
        return { path = rel, content = content }
      end
    end
  end
  return nil
end

---@param root string
---@param raw_media? string[]
---@return string[]
local function normalize_media(root, raw_media)
  if type(raw_media) ~= "table" then
    return {}
  end
  local out = {}
  local seen = {}
  for _, item in ipairs(raw_media) do
    if type(item) == "string" and vim.trim(item) ~= "" then
      local rel = workspace.relative_path(root, vim.trim(item))
      if rel and not seen[rel] then
        seen[rel] = true
        table.insert(out, rel)
      end
    end
  end
  return out
end

---@param raw? string|string[]
---@return string[]
local function normalize_extra_evidence(raw)
  local out = {}
  if type(raw) == "string" then
    local trimmed = vim.trim(raw)
    if trimmed ~= "" then
      table.insert(out, trimmed)
    end
  elseif type(raw) == "table" then
    for _, item in ipairs(raw) do
      if type(item) == "string" and vim.trim(item) ~= "" then
        table.insert(out, vim.trim(item))
      end
    end
  end
  return out
end

---@param ws_id string
---@param preferred_thread_id? string
---@return string[]
local function collect_plan_testing_evidence(ws_id, preferred_thread_id)
  local out = {}
  local list = {}
  if util.non_empty(preferred_thread_id) then
    local th = thread.get(preferred_thread_id)
    if th and th.ws_id == ws_id then
      table.insert(list, th)
    end
  end
  if #list == 0 then
    list = thread.list(ws_id)
  end

  for _, th in ipairs(list) do
    local plan = th.plan
    if type(plan) == "table" then
      for _, bucket in ipairs({ plan.items or {}, plan.loose or {} }) do
        for _, item in ipairs(bucket) do
          if type(item) == "table" and type(item.steps) == "table" then
            for _, step in ipairs(item.steps) do
              local ver = type(step) == "table" and step.verification or nil
              if type(ver) == "table" and util.non_empty(ver.command) then
                local status = ver.ok == true and "passed"
                  or (ver.ok == false and "failed" or "recorded")
                local line = string.format("`%s` (%s)", ver.command, status)
                if util.non_empty(ver.result) then
                  line = line .. ": " .. ver.result
                end
                table.insert(out, line)
              end
            end
          end
        end
      end
    end
  end
  return out
end

---@param root string
---@param base_sha string
---@param head_sha string
---@return { sha: string, subject: string }[]
local function collect_commits(root, base_sha, head_sha)
  local commits = {}
  local raw =
    util.run_git(root, { "log", "--reverse", "--format=%h\t%s", base_sha .. ".." .. head_sha })
  if type(raw) ~= "string" or vim.trim(raw) == "" then
    return commits
  end
  for line in raw:gmatch("[^\r\n]+") do
    local sha, subject = line:match("^([^\t]+)\t(.*)$")
    if sha and subject then
      table.insert(commits, { sha = vim.trim(sha), subject = vim.trim(subject) })
    end
  end
  return commits
end

---@param commits { sha: string, subject: string }[]
---@param branch string|nil
---@param changed_files table[]
---@return string
local function derive_fallback_title(commits, branch, changed_files)
  if #commits == 1 and commits[1].subject ~= "" then
    return commits[1].subject
  end
  if #commits > 1 and commits[#commits].subject ~= "" then
    return commits[#commits].subject
  end
  if util.non_empty(branch) and branch ~= "HEAD" then
    return "PR: " .. branch
  end
  if #changed_files > 0 then
    return "Update " .. tostring(changed_files[1].path)
  end
  return "Pull request draft"
end

---@param media string[]
---@return string
local function format_media_section(media)
  local lines = { "## UI Media" }
  for _, rel in ipairs(media) do
    local name = vim.fn.fnamemodify(rel, ":t")
    table.insert(lines, string.format("- ![%s](%s)", name, rel))
  end
  return table.concat(lines, "\n")
end

---@param body string
---@return string
local function strip_media_section(body)
  local lines = vim.split(body or "", "\n", { plain = true })
  local kept = {}
  local skipping = false
  for _, line in ipairs(lines) do
    if skipping then
      if line:match("^##%s+") then
        skipping = false
        table.insert(kept, line)
      end
    elseif line:lower():match("^##%s+ui%s+media%s*$") then
      skipping = true
      while #kept > 0 and vim.trim(kept[#kept]) == "" do
        table.remove(kept)
      end
    else
      table.insert(kept, line)
    end
  end
  return vim.trim(table.concat(kept, "\n"))
end

---@param body string
---@param root string
---@param raw_media? string[]
---@return string updated_body, string[] normalized_media
function M.sync_media_section(body, root, raw_media)
  local media = normalize_media(root, raw_media)
  local base_body = strip_media_section(body)
  if #media == 0 then
    return base_body, media
  end
  if base_body == "" then
    return format_media_section(media), media
  end
  return base_body .. "\n\n" .. format_media_section(media), media
end

---@param ctx table
---@return string title, string body
local function build_fallback_pr(ctx)
  local title = derive_fallback_title(ctx.commits, ctx.branch, ctx.changed_files)
  local sections = {}

  local summary = { "## Summary" }
  if #ctx.commits > 0 then
    for _, c in ipairs(ctx.commits) do
      table.insert(summary, string.format("- %s (`%s`)", c.subject, c.sha))
    end
  else
    table.insert(
      summary,
      string.format("- Changes between `%s` and `%s`.", ctx.base_label, ctx.head_label)
    )
  end
  table.insert(sections, table.concat(summary, "\n"))

  local changes = { "## Changes" }
  if #ctx.changed_files > 0 then
    for _, entry in ipairs(ctx.changed_files) do
      table.insert(changes, string.format("- `%s` `%s`", entry.status, entry.path))
    end
  else
    table.insert(changes, "- No changed files detected.")
  end
  if ctx.diff_stat ~= "" then
    table.insert(changes, "")
    table.insert(changes, "```text")
    table.insert(changes, ctx.diff_stat)
    table.insert(changes, "```")
  end
  table.insert(sections, table.concat(changes, "\n"))

  local testing = { "## Testing" }
  if #ctx.testing_evidence > 0 then
    for _, item in ipairs(ctx.testing_evidence) do
      table.insert(testing, "- " .. item)
    end
  else
    table.insert(testing, "- Not recorded — run verification commands before merge.")
  end
  table.insert(sections, table.concat(testing, "\n"))

  local danger = { "## Merge Danger" }
  table.insert(
    danger,
    string.format(
      "- Touches %d file(s) across %d commit(s) (`%s..%s`).",
      #ctx.changed_files,
      #ctx.commits,
      ctx.base_label,
      ctx.head_label
    )
  )
  table.insert(sections, table.concat(danger, "\n"))

  if #ctx.media > 0 then
    table.insert(sections, format_media_section(ctx.media))
  end

  return title, table.concat(sections, "\n\n")
end

---@param ctx table
---@return string
local function build_synthesis_prompt(ctx)
  local parts = {
    "Synthesize a concise, factual GitHub Pull Request title and markdown body"
      .. " grounded ONLY in the real repository evidence below.",
    "Format your reply strictly as:",
    "TITLE: <concise single-line PR title>",
    "",
    "<markdown PR body>",
    "",
    "Requirements:",
    "- Do not invent files, commits, or test results not present in the evidence.",
    "- Include sections: ## Summary, ## Changes, ## Testing, ## Merge Danger.",
  }

  if #ctx.media > 0 then
    table.insert(
      parts,
      "- Include a ## UI Media section referencing these repo-relative paths verbatim."
    )
  else
    table.insert(
      parts,
      "- Do NOT include any UI Media section because no media files were attached."
    )
  end

  if ctx.template then
    table.insert(parts, "")
    table.insert(parts, "Repository PR template (" .. ctx.template.path .. "):")
    table.insert(parts, "```markdown")
    table.insert(parts, vim.trim(ctx.template.content))
    table.insert(parts, "```")
    table.insert(
      parts,
      "Follow the repository template structure while fulfilling the requirements above."
    )
  end

  table.insert(parts, "")
  table.insert(parts, string.format("Git range: %s..%s", ctx.base_label, ctx.head_label))

  table.insert(parts, "")
  table.insert(parts, "Commits:")
  if #ctx.commits > 0 then
    for _, c in ipairs(ctx.commits) do
      table.insert(parts, string.format("- %s %s", c.sha, c.subject))
    end
  else
    table.insert(parts, "- (none)")
  end

  table.insert(parts, "")
  table.insert(parts, "Changed files:")
  if #ctx.changed_files > 0 then
    for _, f in ipairs(ctx.changed_files) do
      table.insert(parts, string.format("- %s %s", f.status, f.path))
    end
  else
    table.insert(parts, "- (none)")
  end

  if ctx.diff_stat ~= "" then
    table.insert(parts, "")
    table.insert(parts, "Diff stat:")
    table.insert(parts, "```text")
    table.insert(parts, ctx.diff_stat)
    table.insert(parts, "```")
  end

  if #ctx.testing_evidence > 0 then
    table.insert(parts, "")
    table.insert(parts, "Additional / testing evidence:")
    for _, item in ipairs(ctx.testing_evidence) do
      table.insert(parts, "- " .. item)
    end
  end

  if #ctx.media > 0 then
    table.insert(parts, "")
    table.insert(parts, "Attached repo-relative UI media:")
    for _, rel in ipairs(ctx.media) do
      table.insert(parts, "- " .. rel)
    end
  end

  return table.concat(parts, "\n")
end

---@param text string
---@param fallback_title string
---@return string title, string body
local function parse_ephemeral_output(text, fallback_title)
  local trimmed = vim.trim(text or "")
  if vim.startswith(trimmed, "{") then
    local ok_json, decoded = pcall(vim.json.decode, trimmed)
    if ok_json and type(decoded) == "table" and util.non_empty(decoded.body) then
      local title = util.non_empty(decoded.title and vim.trim(decoded.title) or nil)
        or fallback_title
      return title, vim.trim(decoded.body)
    end
  end

  local t_line, rest = trimmed:match("^[Tt][Ii][Tt][Ll][Ee]:%s*([^\r\n]+)\r?\n(.*)$")
  if t_line and vim.trim(t_line) ~= "" and vim.trim(rest) ~= "" then
    return vim.trim(t_line), vim.trim(rest)
  end

  local h_line, h_rest = trimmed:match("^#%s+([^\r\n]+)\r?\n(.*)$")
  if h_line and vim.trim(h_line) ~= "" and vim.trim(h_rest) ~= "" then
    return vim.trim(h_line), vim.trim(h_rest)
  end

  return fallback_title, trimmed
end

---@param body string
---@param media string[]
---@return string
local function ensure_media_included(body, media)
  if #media == 0 then
    return body
  end
  local missing = {}
  for _, rel in ipairs(media) do
    if not body:find(rel, 1, true) then
      table.insert(missing, rel)
    end
  end
  if #missing == 0 then
    return body
  end
  return vim.trim(body) .. "\n\n" .. format_media_section(missing)
end

---@param res any
---@return string
local function describe_ephemeral_error(res)
  if type(res) ~= "table" then
    return tostring(res or "ephemeral synthesis failed")
  end
  return util.non_empty(res.error) or util.non_empty(res.reason) or "ephemeral synthesis failed"
end

---@param ws_id? string
---@param opts? PidePrComposeOpts
---@return PidePrComposeResult|nil, string|nil
function M.compose(ws_id, opts)
  opts = opts or {}
  local ws = ws_id and workspace.get(ws_id) or workspace.current()
  if not ws then
    return nil, "no active workspace"
  end

  local base_input = util.non_empty(opts.base_ref)
  if not base_input then
    base_input = pr_preflight.resolve_base_ref(ws.root, ws, opts)
  end
  local head_input = util.non_empty(opts.head_ref) or "HEAD"
  if not base_input then
    return nil, "unable to resolve base_ref"
  end

  local scope, scope_err = review.resolve_scope(ws.root, {
    kind = "merge_base",
    base_ref = base_input,
    head_ref = head_input,
  })
  if not scope then
    scope, scope_err = review.resolve_scope(ws.root, {
      kind = "refs",
      base_ref = base_input,
      head_ref = head_input,
    })
  end
  if not scope then
    return nil, scope_err or "failed to resolve git scope"
  end

  local changed_files, diff_err =
    review.discover_ref_changes(ws.root, scope.base_ref, scope.head_ref)
  if not changed_files then
    return nil, diff_err or "failed to discover ref changes"
  end

  local stat_raw =
    util.run_git(ws.root, { "diff", "--stat", scope.base_ref .. ".." .. scope.head_ref })
  local diff_stat = type(stat_raw) == "string" and vim.trim(stat_raw) or ""
  local commits = collect_commits(ws.root, scope.base_ref, scope.head_ref)
  local template = discover_pr_template(ws.root)
  local media = normalize_media(ws.root, opts.media)

  local testing_evidence = normalize_extra_evidence(opts.extra_evidence)
  for _, line in ipairs(collect_plan_testing_evidence(ws.id, opts.thread_id)) do
    table.insert(testing_evidence, line)
  end

  local branch_raw = util.run_git(ws.root, { "symbolic-ref", "--quiet", "--short", "HEAD" })
  local branch = branch_raw and util.non_empty(vim.trim(branch_raw)) or ws.branch

  local ctx = {
    base_label = base_input,
    head_label = head_input,
    base_sha = scope.base_ref,
    head_sha = scope.head_ref,
    branch = branch,
    changed_files = changed_files,
    diff_stat = diff_stat,
    commits = commits,
    template = template,
    media = media,
    testing_evidence = testing_evidence,
  }

  local evidence = {
    string.format("range: %s..%s", scope.base_ref:sub(1, 7), scope.head_ref:sub(1, 7)),
  }
  if template then
    table.insert(evidence, "template: " .. template.path)
  end
  for _, c in ipairs(commits) do
    table.insert(evidence, string.format("commit: %s %s", c.sha, c.subject))
  end
  for _, f in ipairs(changed_files) do
    table.insert(evidence, string.format("file: %s %s", f.status, f.path))
  end
  for _, item in ipairs(testing_evidence) do
    table.insert(evidence, "testing: " .. item)
  end
  for _, rel in ipairs(media) do
    table.insert(evidence, "media: " .. rel)
  end

  local fallback_title, fallback_body = build_fallback_pr(ctx)
  local runner = type(opts.ephemeral_runner) == "function" and opts.ephemeral_runner
    or thread.run_ephemeral

  local ok_call, res = pcall(runner, {
    prompt = build_synthesis_prompt(ctx),
    cwd = ws.root,
    command = opts.command,
    provider = util.non_empty(opts.provider),
    model = util.non_empty(opts.model),
    thinking = util.non_empty(opts.thinking),
    timeout_ms = opts.timeout_ms or DEFAULT_TIMEOUT_MS,
  })

  if
    ok_call
    and type(res) == "table"
    and res.ok == true
    and util.non_empty(vim.trim(res.text or ""))
  then
    local title, body = parse_ephemeral_output(res.text, fallback_title)
    body = ensure_media_included(body, media)
    return {
      title = title,
      body = body,
      evidence = evidence,
      source = "pi",
      fallback = false,
      fallback_reason = nil,
      template_path = template and template.path or nil,
      base_ref = scope.base_ref,
      head_ref = scope.head_ref,
      changed_files = changed_files,
      media = media,
    },
      nil
  end

  local reason = ok_call and describe_ephemeral_error(res) or tostring(res)
  return {
    title = fallback_title,
    body = fallback_body,
    evidence = evidence,
    source = "fallback",
    fallback = true,
    fallback_reason = reason,
    template_path = template and template.path or nil,
    base_ref = scope.base_ref,
    head_ref = scope.head_ref,
    changed_files = changed_files,
    media = media,
  },
    nil
end

return M
