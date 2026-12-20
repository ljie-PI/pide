--- Plan completion PR report aggregation and Markdown formatting.
local thread_plan = require("pide.thread.plan")
local util = require("pide.util")

local M = {}

local function sorted_keys(tbl)
  local keys = {}
  for k in pairs(tbl) do
    table.insert(keys, k)
  end
  table.sort(keys)
  return keys
end

local function collect_plan_items(plan)
  local all = {}
  for _, list in ipairs({ plan.items or {}, plan.loose or {} }) do
    for _, item in ipairs(list) do
      table.insert(all, item)
    end
  end
  return all
end

---@param plan_raw any
---@return boolean
function M.is_plan_complete(plan_raw)
  local plan = plan_raw ~= nil and thread_plan.normalize(plan_raw) or nil
  if not plan then
    return false
  end
  local items = collect_plan_items(plan)
  if #items == 0 then
    return false
  end
  for _, item in ipairs(items) do
    if item.status ~= "done" and item.status ~= "dropped" then
      return false
    end
  end
  return true
end

local function collect_commits_for_report(th, items)
  local commits = {}
  local by_sha = {}
  local by_step = {}

  local function add_commit(step_id, step_revision, sha, subject, files)
    if not util.non_empty(sha) then
      return
    end
    local existing = by_sha[sha]
    if existing then
      if files and #files > 0 then
        existing.files = util.append_unique(existing.files, files)
      end
      if not util.non_empty(existing.subject) and util.non_empty(subject) then
        existing.subject = subject
      end
      if existing.step_revision == nil and type(step_revision) == "number" then
        existing.step_revision = step_revision
      end
      return
    end
    local rec = {
      step_id = step_id,
      step_revision = type(step_revision) == "number" and step_revision or nil,
      sha = sha,
      short_sha = sha:sub(1, 7),
      subject = util.non_empty(subject),
      files = util.append_unique({}, files),
    }
    by_sha[sha] = rec
    table.insert(commits, rec)
    if util.non_empty(step_id) then
      by_step[step_id] = by_step[step_id] or {}
      table.insert(by_step[step_id], rec)
    end
  end

  for _, sc in ipairs(th.step_commits or {}) do
    if type(sc) == "table" then
      add_commit(sc.step_id, sc.step_revision, sc.sha, sc.subject or sc.message, sc.files)
    end
  end

  for _, item in ipairs(items) do
    for _, step in ipairs(item.steps or {}) do
      local step_commits = type(step.refs) == "table" and step.refs.commits or nil
      local step_files = type(step.refs) == "table" and step.refs.files or nil
      for _, sha in ipairs(step_commits or {}) do
        add_commit(item.id, step.revision, sha, step.commit_subject, step_files)
      end
    end
  end

  return commits, by_step
end

local function format_summary(plan, counts, commits, completed)
  local lines = {}
  local goal = util.non_empty(vim.trim(plan.goal or "")) or "(no goal set)"
  table.insert(lines, "- Goal: " .. goal)
  table.insert(
    lines,
    string.format(
      "- Completion: %d/%d done (%d dropped, %d remaining) — %s",
      counts.done,
      counts.total,
      counts.dropped,
      counts.incomplete,
      completed and "complete" or "in progress"
    )
  )
  if #commits > 0 then
    local sha_list = {}
    for _, c in ipairs(commits) do
      table.insert(sha_list, string.format("`%s` (%s)", c.short_sha, tostring(c.step_id or "step")))
    end
    table.insert(lines, "- Step commits: " .. table.concat(sha_list, ", "))
  else
    table.insert(lines, "- Step commits: none recorded")
  end
  return table.concat(lines, "\n")
end

local function format_changes(changed_files, step_deltas)
  local lines = {}
  if #changed_files > 0 then
    table.insert(lines, "### Changed Files")
    for _, file in ipairs(changed_files) do
      table.insert(lines, "- `" .. file .. "`")
    end
  else
    table.insert(lines, "- No file changes recorded.")
  end
  if #step_deltas > 0 then
    table.insert(lines, "")
    table.insert(lines, "### Step Deltas")
    for _, delta in ipairs(step_deltas) do
      local shas = {}
      for _, c in ipairs(delta.commits) do
        table.insert(shas, "`" .. c.short_sha .. "`")
      end
      local header = string.format("- **%s** (%s): %s", delta.step_id, delta.status, delta.title)
      if #shas > 0 then
        header = header .. " — commits: " .. table.concat(shas, ", ")
      end
      if #delta.files > 0 then
        header = header .. " — files: " .. table.concat(delta.files, ", ")
      end
      table.insert(lines, header)
      if util.non_empty(delta.summary) then
        table.insert(lines, "  - " .. vim.trim(delta.summary))
      end
    end
  end
  return table.concat(lines, "\n")
end

local function format_tests(test_records, step_deltas)
  local lines = {}
  if #test_records > 0 then
    for _, rec in ipairs(test_records) do
      table.insert(lines, "- " .. rec.formatted)
    end
  else
    for _, delta in ipairs(step_deltas) do
      if util.non_empty(delta.completion) then
        table.insert(
          lines,
          string.format("- [%s] Completion criteria: %s", delta.step_id, vim.trim(delta.completion))
        )
      end
    end
    if #lines == 0 then
      table.insert(lines, "- No verification runs recorded.")
    end
  end
  return table.concat(lines, "\n")
end

---@param th table
---@param opts? { require_complete?: boolean, extra_tests?: string[] }
---@return table|nil, string|nil
function M.build(th, opts)
  opts = opts or {}
  if type(th) ~= "table" then
    return nil, "invalid thread"
  end
  local plan = th.plan ~= nil and thread_plan.normalize(th.plan) or nil
  if not plan then
    return nil, "thread has no plan"
  end

  local items = collect_plan_items(plan)
  local done_count = 0
  local dropped_count = 0
  local incomplete_ids = {}
  for _, item in ipairs(items) do
    if item.status == "done" then
      done_count = done_count + 1
    elseif item.status == "dropped" then
      dropped_count = dropped_count + 1
    else
      table.insert(incomplete_ids, item.id)
    end
  end

  local completed = #items > 0 and #incomplete_ids == 0
  if opts.require_complete == true and not completed then
    return nil, string.format("plan has incomplete items: %s", table.concat(incomplete_ids, ", "))
  end

  local commits, commits_by_step = collect_commits_for_report(th, items)

  local all_files_set = {}
  for _, c in ipairs(commits) do
    for _, file in ipairs(c.files or {}) do
      all_files_set[file] = true
    end
  end

  local step_deltas = {}
  local test_records = {}
  local step_revisions = {}

  for _, item in ipairs(items) do
    local item_files = {}
    local all_item_commits = commits_by_step[item.id] or {}
    local latest = item.steps and item.steps[#item.steps] or nil
    local latest_rev = latest and latest.revision or nil
    if latest_rev ~= nil then
      step_revisions[item.id] = latest_rev
    end
    local current_commits = {}
    local historical_commits = {}
    for _, c in ipairs(all_item_commits) do
      if
        latest_rev == nil
        or c.step_revision == latest_rev
        or (c.step_revision == nil and #(item.steps or {}) <= 1)
      then
        table.insert(current_commits, c)
      else
        table.insert(historical_commits, c)
      end
      item_files = util.append_unique(item_files, c.files)
    end
    for _, step in ipairs(item.steps or {}) do
      if type(step.refs) == "table" then
        item_files = util.append_unique(item_files, step.refs.files)
        item_files = util.append_unique(item_files, step.refs.changes)
      end
      local ver = step.verification
      if
        type(ver) == "table"
        and (util.non_empty(ver.command) or util.non_empty(ver.result) or ver.ok ~= nil)
      then
        local status = ver.ok == true and "passed" or (ver.ok == false and "failed" or "recorded")
        local cmd = util.non_empty(ver.command) or "verification"
        local formatted = string.format("[%s] `%s` (%s)", item.id, cmd, status)
        if util.non_empty(ver.result) then
          formatted = formatted .. ": " .. vim.trim(ver.result)
        end
        table.insert(test_records, {
          step_id = item.id,
          title = item.title,
          revision = step.revision,
          command = ver.command,
          result = ver.result,
          ok = ver.ok,
          formatted = formatted,
        })
      end
    end
    for _, f in ipairs(item_files) do
      all_files_set[f] = true
    end
    table.insert(step_deltas, {
      step_id = item.id,
      step_revision = latest_rev,
      title = item.title,
      status = item.status,
      review_status = (latest and type(latest.review) == "table") and latest.review.status or nil,
      attribution = latest and type(latest.attribution) == "table" and vim.deepcopy(
        latest.attribution
      ) or nil,
      summary = latest and latest.summary or nil,
      completion = (latest and latest.completion) or item.completion,
      commits = vim.deepcopy(current_commits),
      historical_commits = vim.deepcopy(historical_commits),
      files = item_files,
    })
  end

  for _, note in ipairs(opts.extra_tests or {}) do
    if util.non_empty(note) then
      table.insert(test_records, {
        formatted = vim.trim(note),
      })
    end
  end

  local changed_files = sorted_keys(all_files_set)
  local counts = {
    total = #items,
    done = done_count,
    dropped = dropped_count,
    incomplete = #incomplete_ids,
  }
  local summary_md = format_summary(plan, counts, commits, completed)
  local changes_md = format_changes(changed_files, step_deltas)
  local tests_md = format_tests(test_records, step_deltas)
  local markdown = table.concat({
    "## Summary",
    "",
    summary_md,
    "",
    "## Changes",
    "",
    changes_md,
    "",
    "## Testing",
    "",
    tests_md,
  }, "\n")

  return {
    thread_id = th.id,
    plan_revision = plan.revision,
    step_revisions = step_revisions,
    goal = plan.goal,
    completed = completed,
    counts = counts,
    incomplete_item_ids = incomplete_ids,
    commits = commits,
    changed_files = changed_files,
    step_deltas = step_deltas,
    test_records = test_records,
    summary = summary_md,
    changes = changes_md,
    tests = tests_md,
    markdown = markdown,
  },
    nil
end

return M
