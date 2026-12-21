--- Failed CI check log inspection and explicit Thread Follow-up / Subagent dispatch.
local pr_gh = require("pide.pr.gh")
local pr_status = require("pide.pr.status")
local thread = require("pide.thread")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

---@param sha string|nil
---@return string
local function short_sha(sha)
  if type(sha) ~= "string" or sha == "" then
    return "unknown"
  end
  return sha:sub(1, 7)
end

---@param status table|nil
---@return table[]
function M.collect_failed_checks(status)
  local failed = {}
  local items = type(status) == "table"
      and type(status.checks) == "table"
      and type(status.checks.items) == "table"
      and status.checks.items
    or {}
  for _, item in ipairs(items) do
    if type(item) == "table" and (item.bucket == "fail" or item.bucket == "cancel") then
      table.insert(failed, item)
    end
  end
  return failed
end

---@param check table
---@param head_sha string|nil
---@param pr_url string|nil
---@param failed_steps string[]
---@return string[]
local function build_verification_advice(check, head_sha, pr_url, failed_steps)
  local step_hint = #failed_steps > 0 and (" (" .. table.concat(failed_steps, ", ") .. ")") or ""
  local advice = {
    string.format(
      "Reproduce `%s`%s locally at commit %s before applying a fix.",
      tostring(check.name or "check"),
      step_hint,
      short_sha(head_sha)
    ),
    "Run the corresponding local test/lint command to confirm the failure is resolved.",
  }
  if util.non_empty(pr_url) then
    table.insert(
      advice,
      "After pushing the fix, refresh PR status (`:PidePrStatus` or `:PidePrWatch`) "
        .. "to confirm CI passes: "
        .. pr_url
    )
  else
    table.insert(
      advice,
      "After pushing the fix, refresh PR status (`:PidePrStatus` or `:PidePrWatch`) "
        .. "to confirm CI passes."
    )
  end
  return advice
end

---@param report table
---@return string
local function format_investigation_prompt(report)
  local out = {
    string.format("Investigate failed CI check: %s", tostring(report.check.name or "check")),
  }
  if util.non_empty(report.repo) and report.pr_number then
    table.insert(out, string.format("PR: %s#%d", report.repo, report.pr_number))
  end
  if util.non_empty(report.pr_url) then
    table.insert(out, "PR URL: " .. report.pr_url)
  end
  table.insert(out, "Commit SHA: " .. tostring(report.head_sha or "unknown"))
  if util.non_empty(report.check.workflow) then
    table.insert(out, "Workflow: " .. report.check.workflow)
  end
  if util.non_empty(report.log_source) then
    table.insert(out, "Log Source: " .. report.log_source)
  end
  if #report.failed_steps > 0 then
    table.insert(out, "Failed Step(s): " .. table.concat(report.failed_steps, ", "))
  end

  table.insert(out, "")
  if report.log_available and util.non_empty(report.log_excerpt) then
    local trunc_note = report.log_truncated and " (bounded tail excerpt)" or ""
    table.insert(out, "Failed Log Excerpt" .. trunc_note .. ":")
    table.insert(out, "```")
    table.insert(out, report.log_excerpt)
    table.insert(out, "```")
  else
    table.insert(
      out,
      "Failed Log Unavailable: " .. tostring(report.log_reason or "no readable log available")
    )
  end

  table.insert(out, "")
  table.insert(out, "Verification Advice:")
  for _, line in ipairs(report.verification_advice or {}) do
    table.insert(out, "- " .. line)
  end
  return table.concat(out, "\n")
end

---@param ws table
---@param status table|nil
---@param check table
---@param opts? table
---@return table
local function inspect_check(ws, status, check, opts)
  opts = opts or {}
  local pr = type(status) == "table" and status.pr or nil
  local target = type(status) == "table" and status.target or nil

  local repo = util.non_empty(opts.repo)
    or (pr and util.non_empty(pr.base_repo))
    or (target and util.non_empty(target.repo))
    or nil
  local pr_number = tonumber(opts.pr_number)
    or (pr and pr.number)
    or (target and target.pr_number)
    or nil
  local pr_url = util.non_empty(opts.pr_url) or (pr and util.non_empty(pr.url)) or nil
  local head_sha = util.non_empty(opts.head_sha)
    or (pr and util.non_empty(pr.head_sha))
    or (target and util.non_empty(target.head_sha))
    or nil
  if not head_sha then
    local out = util.run_git(ws.root, { "rev-parse", "HEAD" })
    head_sha = util.non_empty(out and vim.trim(out) or nil)
  end

  local check_url = util.non_empty(check.url) or util.non_empty(check.link)
  local parsed_run = pr_gh.parse_actions_run_url(check_url)

  local is_actions = parsed_run ~= nil
  local run_id = parsed_run and parsed_run.run_id or nil
  local job_id = parsed_run and parsed_run.job_id or nil
  local log_available
  local log_excerpt = ""
  local log_truncated = false
  local log_reason = nil
  local failed_steps = {}

  if parsed_run then
    local log_res = pr_gh.run_view_failed_log(ws.root, parsed_run.run_id, {
      repo = parsed_run.repo or repo,
      hostname = parsed_run.host,
      job_id = parsed_run.job_id,
      max_lines = opts.max_lines,
      max_bytes = opts.max_bytes,
      timeout_ms = opts.timeout_ms,
    })
    if log_res.ok then
      log_available = true
      log_excerpt = log_res.excerpt or ""
      log_truncated = log_res.truncated == true
      failed_steps = log_res.failed_steps or {}
    else
      log_available = false
      log_reason = log_res.error or "Failed workflow run log is unreadable"
    end
  else
    log_available = false
    if check_url then
      log_reason =
        "Check is not a GitHub Actions workflow run; inspect logs directly at the check source URL."
    else
      log_reason = "Check is not a GitHub Actions workflow run and has no source URL."
    end
  end

  local report = {
    ws_id = ws.id,
    repo = repo or (parsed_run and parsed_run.repo) or nil,
    pr_number = pr_number,
    pr_url = pr_url,
    head_sha = head_sha,
    check = {
      name = check.name or "check",
      workflow = check.workflow,
      bucket = check.bucket or "fail",
      state = check.state,
      url = check_url,
      description = check.description,
    },
    is_actions = is_actions,
    run_id = run_id,
    job_id = job_id,
    failed_steps = failed_steps,
    log_available = log_available,
    log_excerpt = log_excerpt,
    log_truncated = log_truncated,
    log_source = check_url,
    log_reason = log_reason,
    verification_advice = build_verification_advice(check, head_sha, pr_url, failed_steps),
  }
  report.prompt = format_investigation_prompt(report)
  return report
end

---@param ws table
---@param target_thread_id? string
---@return table|nil, string|nil
local function resolve_target_thread(ws, target_thread_id)
  if util.non_empty(target_thread_id) then
    local th = thread.get(target_thread_id)
    if not th then
      return nil, "unknown thread: " .. tostring(target_thread_id)
    end
    if th.ws_id ~= ws.id then
      return nil, "target thread belongs to a different workspace"
    end
    return th, nil
  end
  local active_id = ui.active_thread_id()
  local active = active_id and thread.get(active_id) or nil
  if active and active.ws_id == ws.id then
    return active, nil
  end
  local list = thread.list(ws.id)
  if list[1] then
    return list[1], nil
  end
  return thread.create({ ws_id = ws.id })
end

---@param ws table
---@param report table
---@param opts table
---@return table|nil, string|nil
local function dispatch_to_thread(ws, report, opts)
  local target_th, th_err = resolve_target_thread(ws, opts.target_thread_id)
  if not target_th then
    if not opts.silent then
      util.notify("CI investigation follow-up failed: " .. tostring(th_err), vim.log.levels.WARN)
    end
    return nil, th_err
  end

  local send_res, send_err = thread.send(target_th.id, {
    text = report.prompt,
  })
  if not send_res then
    if not opts.silent then
      util.notify("CI investigation send failed: " .. tostring(send_err), vim.log.levels.WARN)
    end
    return nil, send_err
  end

  local result = {
    ok = true,
    dispatched = true,
    cancelled = false,
    target = "follow_up",
    thread = target_th,
    send_result = send_res,
    report = report,
  }
  if not opts.silent then
    util.notify(
      string.format("Dispatched CI investigation for %s to %s", report.check.name, target_th.title),
      vim.log.levels.INFO
    )
  end
  if type(opts.on_dispatch) == "function" then
    opts.on_dispatch(result)
  end
  return result, nil
end

---@param ws table
---@param report table
---@param opts table
---@return table|nil, string|nil
local function dispatch_to_subagent(ws, report, opts)
  local active_id = ui.active_thread_id()
  local active = active_id and thread.get(active_id) or nil
  local parent_thread_id = util.non_empty(opts.parent_thread_id)
    or (active and active.ws_id == ws.id and active.id)
    or nil

  local goal = string.format(
    "Investigate failed CI check `%s` at %s",
    tostring(report.check.name),
    short_sha(report.head_sha)
  )
  local completion = "Identify the root cause, propose or apply a verified fix, "
    .. "and report reproduction and verification steps."

  local form, form_err = ui.open_subagent_create({
    task = {
      goal = goal,
      completion = completion,
      role = "worker",
      instructions = report.prompt,
      context_mode = "fresh",
      workspace = opts.workspace or { mode = "worktree" },
    },
    parent_thread_id = parent_thread_id,
    source_workspace_id = ws.id,
    spawn_opts = opts.spawn_opts,
    silent_notify = opts.silent == true,
    on_spawn = function(spawn_res)
      local result = {
        ok = true,
        dispatched = true,
        cancelled = false,
        target = "subagent",
        spawn = spawn_res,
        report = report,
      }
      if type(opts.on_dispatch) == "function" then
        opts.on_dispatch(result)
      end
    end,
    on_cancel = function()
      if type(opts.on_cancel) == "function" then
        opts.on_cancel(report)
      end
    end,
  })
  if not form then
    if not opts.silent then
      util.notify("CI investigation subagent failed: " .. tostring(form_err), vim.log.levels.WARN)
    end
    return nil, form_err
  end

  if opts.auto_submit == true then
    local spawn_res, submit_err = form.submit({ interactive = false })
    if not spawn_res then
      if form.is_open() then
        form.close({ restore_focus = true })
      end
      return nil, submit_err
    end
    return {
      ok = true,
      dispatched = true,
      cancelled = false,
      target = "subagent",
      spawn = spawn_res,
      report = report,
    },
      nil
  end

  return {
    ok = true,
    dispatched = false,
    cancelled = false,
    target = "subagent",
    form = form,
    report = report,
  },
    nil
end

---@param ws table
---@param report table
---@param opts table
---@return table
local function open_dispatch_picker(ws, report, opts)
  local items = {
    {
      header = true,
      label = string.format(
        "Check: %s (%s) · Commit: %s",
        tostring(report.check.name),
        tostring(report.check.state or report.check.bucket),
        short_sha(report.head_sha)
      ),
    },
  }
  if #report.failed_steps > 0 then
    table.insert(items, {
      header = true,
      label = "Failed step(s): " .. table.concat(report.failed_steps, ", "),
    })
  end
  if util.non_empty(report.log_source) then
    table.insert(items, { header = true, label = "Source: " .. report.log_source })
  end
  if report.log_available then
    local excerpt_lines = vim.split(report.log_excerpt or "", "\n", { plain = true })
    local preview_count = math.min(4, #excerpt_lines)
    local start_idx = math.max(1, #excerpt_lines - preview_count + 1)
    for i = start_idx, #excerpt_lines do
      table.insert(items, {
        header = true,
        label = "  | " .. util.truncate_display_width(excerpt_lines[i], 84),
      })
    end
  else
    table.insert(items, {
      header = true,
      label = "Log unavailable: " .. tostring(report.log_reason or "unknown reason"),
    })
  end
  if report.verification_advice and report.verification_advice[1] then
    table.insert(items, {
      header = true,
      label = "Verify: " .. util.truncate_display_width(report.verification_advice[1], 84),
    })
  end

  table.insert(items, {
    action = "cancel",
    label = "Cancel (do not dispatch)",
  })

  local ws_threads = thread.list(ws.id)
  if #ws_threads == 0 then
    table.insert(items, {
      action = "follow_up",
      thread_id = nil,
      label = "Follow-up in new Workspace Thread (attach log excerpt)",
    })
  else
    for _, th in ipairs(ws_threads) do
      table.insert(items, {
        action = "follow_up",
        thread_id = th.id,
        label = string.format(
          "Follow-up in Thread: %s (%s)",
          th.title,
          tostring(th.status or "idle")
        ),
      })
    end
  end

  table.insert(items, {
    action = "subagent",
    label = "Spawn new Subagent (attach log excerpt)",
  })

  local picker = ui.floats.open_picker({
    title = "CI Investigation · " .. tostring(report.check.name),
    footer = "j/k move · Enter choose target · Esc cancel (no dispatch)",
    width = math.min(96, math.max(64, vim.o.columns - 8)),
    items = items,
    on_select = function(choice)
      if choice.action == "cancel" then
        if type(opts.on_cancel) == "function" then
          opts.on_cancel(report)
        end
        return
      end
      if choice.action == "follow_up" then
        local fu_opts = vim.tbl_extend("force", {}, opts, {
          target_thread_id = choice.thread_id or opts.target_thread_id,
        })
        dispatch_to_thread(ws, report, fu_opts)
      elseif choice.action == "subagent" then
        dispatch_to_subagent(ws, report, opts)
      end
    end,
    on_cancel = function()
      if type(opts.on_cancel) == "function" then
        opts.on_cancel(report)
      end
    end,
  })

  return {
    ok = true,
    dispatched = false,
    cancelled = false,
    picker = picker,
    report = report,
  }
end

---@param ws_id? string
---@param opts? table
---@return table|nil, string|nil
function M.investigate_ci(ws_id, opts)
  opts = type(opts) == "table" and opts or {}
  local ws, ws_err = workspace.resolve(ws_id)
  if not ws then
    if not opts.silent then
      util.notify("CI investigation failed: " .. tostring(ws_err), vim.log.levels.WARN)
    end
    return nil, ws_err or "no active workspace"
  end

  local status = type(opts.status) == "table" and opts.status or pr_status.get_cached_status(ws.id)
  local target_check = nil

  if type(opts.check) == "table" then
    target_check = opts.check
  elseif type(opts.check) == "string" and vim.trim(opts.check) ~= "" then
    local wanted = vim.trim(opts.check)
    for _, item in ipairs(M.collect_failed_checks(status)) do
      if item.name == wanted then
        target_check = item
        break
      end
    end
  end

  local failed = M.collect_failed_checks(status)
  if not target_check then
    if #failed == 0 then
      if not opts.silent then
        util.notify("No failed PR checks to investigate", vim.log.levels.INFO)
      end
      return { ok = false, dispatched = false, error = "no_failed_checks" }, "no_failed_checks"
    end
    if #failed == 1 or opts.dispatch ~= nil or opts.interactive == false then
      target_check = failed[1]
    else
      local check_items = {
        { header = true, label = "Select failed CI check to investigate" },
        { action = "cancel", label = "Cancel (do not investigate)" },
      }
      for _, chk in ipairs(failed) do
        local wf = chk.workflow and (" [" .. chk.workflow .. "]") or ""
        table.insert(check_items, {
          action = "inspect",
          check = chk,
          label = string.format("%s%s (%s)", tostring(chk.name), wf, tostring(chk.state or "FAIL")),
        })
      end
      local picker = ui.floats.open_picker({
        title = "Investigate Failed CI Check",
        footer = "j/k move · Enter inspect · Esc cancel",
        items = check_items,
        on_select = function(choice)
          if choice.action == "inspect" and choice.check then
            M.investigate_ci(ws.id, vim.tbl_extend("force", {}, opts, { check = choice.check }))
          elseif type(opts.on_cancel) == "function" then
            opts.on_cancel(nil)
          end
        end,
        on_cancel = function()
          if type(opts.on_cancel) == "function" then
            opts.on_cancel(nil)
          end
        end,
      })
      return { ok = true, dispatched = false, cancelled = false, check_picker = picker }, nil
    end
  end

  local report = inspect_check(ws, status, target_check, opts)

  if opts.dispatch == "cancel" then
    if type(opts.on_cancel) == "function" then
      opts.on_cancel(report)
    end
    return {
      ok = true,
      dispatched = false,
      cancelled = true,
      report = report,
    },
      nil
  end

  if opts.dispatch == "follow_up" then
    return dispatch_to_thread(ws, report, opts)
  end

  if opts.dispatch == "subagent" then
    return dispatch_to_subagent(ws, report, opts)
  end

  if opts.interactive == false then
    return {
      ok = true,
      dispatched = false,
      cancelled = false,
      report = report,
    },
      nil
  end

  return open_dispatch_picker(ws, report, opts), nil
end

function M.reset() end

return M
