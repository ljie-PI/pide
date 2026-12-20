--- Public PR orchestration facade (rank 50 closed domain; L4 entry points call only this module).
local pr_body = require("pide.pr.body")
local pr_gh = require("pide.pr.gh")
local pr_preflight = require("pide.pr.preflight")
local pr_preview = require("pide.pr.preview")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local UNAUTHORIZED = "pr_submit_unauthorized"
local settings = nil

---@param opts? table
---@return table
function M.setup(opts)
  settings = type(opts) == "table" and vim.deepcopy(opts) or {}
  return vim.deepcopy(settings)
end

function M.reset()
  settings = nil
  pr_preview.reset()
  pr_gh.reset()
end

---@param fn (fun(args: string[], opts: PideGhRunOpts): table)|nil
function M.set_gh_runner(fn)
  pr_gh.set_runner(fn)
end

---@param fn (fun(args: string[], opts: PideGitPushOpts): table)|nil
function M.set_push_runner(fn)
  pr_gh.set_push_runner(fn)
end

---@return table|nil
function M.current_preview()
  return pr_preview.current()
end

---@return boolean
function M.save_active_editor()
  return pr_preview.save_active_editor()
end

---@param ws_id? string
---@param opts? PidePrPreflightOpts
---@return PidePrPreflightResult
function M.preflight(ws_id, opts)
  return pr_preflight.run(ws_id, opts)
end

---@param ws_id? string
---@param opts? PidePrComposeOpts
---@return PidePrComposeResult|nil, string|nil
function M.compose(ws_id, opts)
  return pr_body.compose(ws_id, opts)
end

---@class PidePrSubmitOpts
---@field title? string
---@field body? string
---@field draft? boolean
---@field authorized? boolean
---@field base_ref? string
---@field base_branch? string
---@field branch? string
---@field remote? string
---@field preflight? PidePrPreflightResult
---@field push_runner? fun(args: string[], opts: PideGitPushOpts): table

---@class PidePrSubmitResult
---@field url? string
---@field draft? boolean
---@field pushed? boolean
---@field compare_url? string
---@field blockers? string[]
---@field error? string

---@param root string
---@param remote string
---@param base string|nil
---@param branch string|nil
---@param repo? PideGhRepoInfo
---@return string|nil
local function compare_url_for(root, remote, base, branch, repo)
  return pr_gh.build_compare_url(root, {
    remote = remote,
    base = base,
    branch = branch,
    repo = repo,
  })
end

---@param ws_id? string
---@param opts? PidePrSubmitOpts
---@return PidePrSubmitResult, string|nil
function M.submit(ws_id, opts)
  if type(opts) ~= "table" or opts.authorized ~= true then
    return { error = UNAUTHORIZED }, UNAUTHORIZED
  end

  local ws, ws_err = workspace.resolve(ws_id)
  if not ws then
    local err = ws_id ~= nil and ws_err or "no_workspace"
    return { error = err }, err
  end

  local title = util.non_empty(opts.title and vim.trim(opts.title) or nil)
  if not title then
    return { error = "missing_title" }, "missing_title"
  end
  local body = type(opts.body) == "string" and vim.trim(opts.body) or ""
  local draft = opts.draft == true

  local pf = type(opts.preflight) == "table" and opts.preflight
    or pr_preflight.run(ws.id, { base_ref = opts.base_ref })

  local branch = util.non_empty(opts.branch) or pf.branch
  local remote = pr_gh.resolve_remote(ws.root, branch, pf.upstream, opts.remote)
  local base_branch = pr_gh.normalize_base_branch(
    util.non_empty(opts.base_branch)
      or util.non_empty(opts.base_ref)
      or pf.base_ref
      or (pf.repo and pf.repo.default_branch),
    remote,
    ws.root
  )

  if not pf.ok then
    local reason = table.concat(pf.blockers or { "preflight_failed" }, ", ")
    return {
      error = reason,
      blockers = pf.blockers,
      compare_url = compare_url_for(ws.root, remote, base_branch, branch, pf.repo),
      draft = draft,
      pushed = false,
    },
      reason
  end

  if not branch then
    return { error = "missing_branch", draft = draft, pushed = false }, "missing_branch"
  end
  if not base_branch then
    return { error = "missing_base_ref", draft = draft, pushed = false }, "missing_base_ref"
  end

  local pushed = false
  local needs_push = pf.unpushed == true or pf.upstream == nil
  if needs_push then
    local push_res = pr_gh.git_push(ws.root, remote, branch, opts.push_runner)
    if not push_res.ok then
      return {
        error = push_res.error,
        compare_url = compare_url_for(ws.root, remote, base_branch, branch, pf.repo),
        draft = draft,
        pushed = false,
      },
        push_res.error
    end
    pushed = true
  end

  local create_res = pr_gh.pr_create(ws.root, {
    base = base_branch,
    head = branch,
    title = title,
    body = body,
    draft = draft,
  })
  if create_res.ok then
    return {
      url = create_res.url,
      draft = draft,
      pushed = pushed,
    }, nil
  end

  return {
    compare_url = compare_url_for(ws.root, remote, base_branch, branch, pf.repo),
    error = create_res.error,
    draft = draft,
    pushed = pushed,
  },
    create_res.error
end

---@class PidePrCreateOpts
---@field ws_id? string
---@field base_ref? string
---@field remote? string
---@field draft? boolean
---@field media? string[]
---@field extra_evidence? string|string[]
---@field ephemeral_runner? fun(opts: table): table
---@field push_runner? fun(args: string[], opts: PideGitPushOpts): table
---@field on_submit? fun(res: PidePrSubmitResult, err: string|nil)
---@field on_cancel? fun()
---@field silent? boolean

---@param ws_id_or_opts? string|PidePrCreateOpts
---@param maybe_opts? PidePrCreateOpts
---@return table|nil, string|nil
function M.create(ws_id_or_opts, maybe_opts)
  local ws_id, opts
  if type(ws_id_or_opts) == "table" then
    opts = ws_id_or_opts
    ws_id = opts.ws_id
  else
    ws_id = ws_id_or_opts
    opts = maybe_opts or {}
  end

  local ws, ws_err = workspace.resolve(ws_id)
  if not ws then
    if not opts.silent then
      util.notify("PR create failed: " .. tostring(ws_err), vim.log.levels.WARN)
    end
    return nil, ws_err
  end

  local pf = M.preflight(ws.id, { base_ref = opts.base_ref })
  if not pf.ok then
    local reason = table.concat(pf.blockers, ", ")
    if not opts.silent then
      util.notify("PR preflight blocked: " .. reason, vim.log.levels.WARN)
    end
    return { preflight = pf }, reason
  end

  local draft, err = M.compose(ws.id, {
    base_ref = pf.base_ref,
    head_ref = pf.head_ref,
    media = opts.media,
    extra_evidence = opts.extra_evidence,
    ephemeral_runner = opts.ephemeral_runner,
  })
  if not draft then
    if not opts.silent then
      util.notify("PR compose failed: " .. tostring(err), vim.log.levels.WARN)
    end
    return { preflight = pf }, err
  end

  local remote = pr_gh.resolve_remote(ws.root, pf.branch, pf.upstream, opts.remote)
  local base_branch = pr_gh.normalize_base_branch(
    pf.base_ref or (pf.repo and pf.repo.default_branch),
    remote,
    ws.root
  ) or "main"

  local preview = pr_preview.open({
    ws_id = ws.id,
    ws_root = ws.root,
    title = draft.title,
    body = draft.body,
    media = draft.media,
    draft = opts.draft == true,
    remote = remote,
    branch = pf.branch or "HEAD",
    base_branch = base_branch,
    unpushed = pf.unpushed == true or pf.upstream == nil,
    on_cancel = opts.on_cancel,
    on_submit = function(payload)
      local res, submit_err = M.submit(ws.id, {
        title = payload.title,
        body = payload.body,
        draft = payload.draft,
        authorized = payload.authorized,
        preflight = pf,
        remote = remote,
        base_branch = base_branch,
        branch = pf.branch,
        push_runner = opts.push_runner,
      })
      if not opts.silent then
        if res.url then
          util.notify("PR created: " .. res.url, vim.log.levels.INFO)
        elseif res.compare_url then
          util.notify(
            "PR create failed (" .. tostring(res.error) .. ") · Compare URL: " .. res.compare_url,
            vim.log.levels.WARN
          )
        else
          util.notify("PR submit failed: " .. tostring(res.error), vim.log.levels.WARN)
        end
      end
      if type(opts.on_submit) == "function" then
        opts.on_submit(res, submit_err)
      end
      return res, submit_err
    end,
  })

  return { preflight = pf, draft = draft, preview = preview }, nil
end

return M
