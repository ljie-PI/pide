--- Pure 0-git / 0-mock_pi unit tests for subagents internal submodules.
local pide = require("pide")
local autonomy = require("pide.subagents.autonomy")
local budget = require("pide.subagents.budget")
local config = require("pide.config")
local detect = require("pide.subagents.detect")
local health = require("pide.health")
local limits = require("pide.subagents.limits")
local process = require("pide.process")
local provider = require("pide.subagents.provider")
local registry = require("pide.subagents.registry")
local runs = require("pide.subagents.runs")
local subagents = require("pide.subagents")
local task_package = require("pide.subagents.task_package")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")
local workspace_select = require("pide.subagents.workspace_select")

local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local suite = helpers.new_suite("subagents unit")
local test = suite.test
local assert_eq = helpers.assert_eq
local assert_contains = helpers.assert_contains

local function with_stubs(patches, fn)
  local saved = {}
  for i, p in ipairs(patches) do
    saved[i] = { tbl = p[1], key = p[2], val = p[1][p[2]] }
    p[1][p[2]] = p[3]
  end
  local ok, err = pcall(fn)
  for i = #saved, 1, -1 do
    saved[i].tbl[saved[i].key] = saved[i].val
  end
  assert(ok, tostring(err))
end

local function make_fake_store(initial_files, opts)
  opts = opts or {}
  local files = {}
  for name, raw in pairs(initial_files or {}) do
    files[name] = type(raw) == "string" and raw or vim.json.encode(raw)
  end
  local pending = {}
  local store = {
    read_only = opts.read_only == true,
    closed = false,
    files = files,
  }
  function store:read_json(name, default)
    local raw = self.files[name]
    if raw == nil then
      return default, nil, "missing"
    end
    local ok, decoded = pcall(vim.json.decode, raw)
    if not ok then
      return default, "corrupt json in " .. name, "corrupt"
    end
    return decoded, nil, "ok"
  end
  function store:write_json(name, payload)
    if self.read_only then
      return false, "read_only"
    end
    if opts.write_err and opts.write_err[name] then
      return false, opts.write_err[name]
    end
    self.files[name] = vim.json.encode(payload)
    pending[name] = nil
    return true, nil
  end
  function store:write_json_debounced(name, payload)
    if self.read_only then
      return false, "read_only"
    end
    pending[name] = vim.json.encode(payload)
    return true, nil
  end
  function store:flush(name)
    if opts.flush_err then
      return false, opts.flush_err
    end
    if name then
      if pending[name] ~= nil then
        self.files[name] = pending[name]
        pending[name] = nil
      end
      return true, nil
    end
    for k, v in pairs(pending) do
      self.files[k] = v
      pending[k] = nil
    end
    return true, nil
  end
  function store.cancel_pending(_, name)
    if name then
      pending[name] = nil
    else
      pending = {}
    end
  end
  return store
end

local function make_fake_ws(id, root, store, extra)
  local ws = {
    id = id,
    name = id,
    root = root,
    project_id = "proj-1",
    base_ref = "abc123",
    store = store or make_fake_store(),
  }
  for k, v in pairs(extra or {}) do
    ws[k] = v
  end
  return ws
end

local function with_fake_workspaces(ws_list, fn)
  local by_id = {}
  for _, ws in ipairs(ws_list) do
    by_id[ws.id] = ws
  end
  with_stubs({
    {
      workspace,
      "list",
      function()
        return ws_list
      end,
    },
    {
      workspace,
      "get",
      function(id)
        return by_id[id]
      end,
    },
    {
      workspace,
      "resolve",
      function(id, opts)
        local target = id == nil and ws_list[1] or by_id[id]
        if not target then
          return nil, "unknown workspace: " .. tostring(id)
        end
        if opts and opts.writable and target.store and target.store.read_only then
          return nil, "read_only"
        end
        return target, nil
      end,
    },
    {
      workspace,
      "is_read_only",
      function(ws)
        return ws and ws.store and ws.store.read_only == true
      end,
    },
  }, fn)
end

local function run_health_capture(opts)
  local reports = {}
  local fake_health = {}
  for _, kind in ipairs({ "start", "ok", "info", "warn", "error" }) do
    fake_health[kind] = function(msg)
      table.insert(reports, { kind = kind, msg = tostring(msg) })
    end
  end
  with_stubs({ { vim, "health", fake_health } }, function()
    health.check(opts)
  end)
  return reports
end

local function make_dirty_scratch_buf(abs_path)
  local buf = vim.api.nvim_create_buf(false, false)
  vim.api.nvim_buf_set_name(buf, abs_path)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "unsaved edit" })
  vim.bo[buf].modified = true
  return buf
end

local function cleanup_buf(buf)
  if buf and vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_delete(buf, { force = true })
  end
end

-- workspace_select unit tests

test(
  "workspace_select explicit current mode enables shared-file warning without downgrade",
  function()
    local eval, err = workspace_select.evaluate_isolation({ goal = "x" }, {}, "current")
    assert_eq(err, nil)
    assert_eq(eval.requested_mode, "current")
    assert_eq(eval.effective_mode, "current")
    assert_eq(eval.decision, "use_current")
    assert_eq(eval.downgraded, false)
    assert_eq(eval.shared_file_warning, true)
    assert_eq(eval.reason_code, "explicit_current_workspace")
    assert_eq(eval.blockers, {})
  end
)

test("workspace_select rejects invalid requested mode and invalid isolation_policy", function()
  local bad_mode, mode_err = workspace_select.evaluate_isolation({}, {}, "scratch")
  assert_eq(bad_mode, nil)
  assert_contains(mode_err, "invalid workspace mode")

  local bad_pol, pol_err = workspace_select.evaluate_isolation(
    { isolation_policy = { decision = "bogus" } },
    {},
    "worktree"
  )
  assert_eq(bad_pol, nil)
  assert_contains(pol_err, "invalid isolation_policy decision")
end)

test("workspace_select honors isolation_policy allow, downgrade, and explicit current", function()
  local allow = assert(workspace_select.evaluate_isolation({
    isolation_policy = { decision = "use_worktree" },
  }, {}, "worktree"))
  assert_eq(allow.decision, "use_worktree")
  assert_eq(allow.shared_file_warning, false)

  local down = assert(workspace_select.evaluate_isolation({
    isolation_policy = {
      decision = "disable_isolation",
      reason_code = "uncommitted_changes",
      reason = "app.lua dirty",
      blockers = { { file = "app.lua", code = "uncommitted_changes" } },
    },
  }, {}, "worktree"))
  assert_eq(down.effective_mode, "current")
  assert_eq(down.downgraded, true)
  assert_eq(down.reason_code, "uncommitted_changes")
  assert_eq(down.reason, "app.lua dirty")
  assert_eq(#down.blockers, 1)

  local cur = assert(workspace_select.evaluate_isolation({}, {
    isolation_policy = { decision = "use_current" },
  }, "worktree"))
  assert_eq(cur.decision, "use_current")
  assert_eq(cur.downgraded, false)
  assert_eq(cur.shared_file_warning, true)
end)

test(
  "workspace_select explicit blocker lists prioritize dirty over untracked and uncommitted",
  function()
    local eval = assert(workspace_select.evaluate_isolation({}, {
      dirty_files = { { file = "app.lua", comment_id = "C-1" } },
      untracked_files = { "notes/new.lua" },
      uncommitted_files = { "helper.lua" },
    }, "worktree"))
    assert_eq(eval.decision, "disable_isolation")
    assert_eq(eval.effective_mode, "current")
    assert_eq(eval.downgraded, true)
    assert_eq(eval.reason_code, "unsaved_dirty_buffer")
    assert_eq(#eval.blockers, 3)
    assert_eq(eval.blockers[1].comment_id, "C-1")
    assert_eq(eval.blockers[2].code, "untracked_file")
    assert_eq(eval.blockers[3].code, "uncommitted_changes")
  end
)

test("workspace_select source inspection allows clean repo and unreferenced .pide files", function()
  local src = make_fake_ws("ws-1", "/fake/repo")
  with_stubs({
    {
      workspace,
      "list_git_changes",
      function()
        return {
          { path = ".pide/plans/feature.md", untracked = true },
          { path = ".pide/artifacts/report.md", untracked = true },
          { path = ".pide/sessions/runtime.tmp", untracked = true },
        },
          nil
      end,
    },
  }, function()
    local eval =
      assert(workspace_select.evaluate_isolation({ goal = "clean" }, {}, "worktree", src))
    assert_eq(eval.decision, "use_worktree")
    assert_eq(eval.effective_mode, "worktree")
    assert_eq(eval.downgraded, false)
    assert_eq(eval.shared_file_warning, false)
    assert_eq(eval.blockers, {})
  end)
end)

test(
  "workspace_select source inspection downgrades attached .pide plan and artifact files",
  function()
    local src = make_fake_ws("ws-1", "/fake/repo")
    with_stubs({
      {
        workspace,
        "list_git_changes",
        function()
          return {}, nil
        end,
      },
      {
        util,
        "run_git",
        function()
          return nil, "not in HEAD"
        end,
      },
    }, function()
      local plan_eval = assert(workspace_select.evaluate_isolation({
        attachments = { { kind = "plan", path = ".pide/plans/feature.md" } },
      }, {}, "worktree", src))
      assert_eq(plan_eval.decision, "disable_isolation")
      assert_eq(plan_eval.reason_code, "untracked_file")
      assert_eq(plan_eval.blockers[1].file, ".pide/plans/feature.md")

      local art_eval = assert(workspace_select.evaluate_isolation({
        attachments = { { kind = "artifact", path = ".pide/artifacts/report.md" } },
      }, {}, "worktree", src))
      assert_eq(art_eval.decision, "disable_isolation")
      assert_eq(art_eval.reason_code, "untracked_file")
      assert_eq(art_eval.blockers[1].file, ".pide/artifacts/report.md")
    end)
  end
)

test(
  "workspace_select source inspection downgrades modified tracked and untracked files",
  function()
    local src = make_fake_ws("ws-1", "/fake/repo")
    with_stubs({
      {
        workspace,
        "list_git_changes",
        function()
          return { { path = "app.lua", untracked = false } }, nil
        end,
      },
    }, function()
      local mod_eval = assert(workspace_select.evaluate_isolation({}, {}, "worktree", src))
      assert_eq(mod_eval.decision, "disable_isolation")
      assert_eq(mod_eval.reason_code, "uncommitted_changes")
      assert_eq(mod_eval.blockers[1].file, "app.lua")
    end)

    with_stubs({
      {
        workspace,
        "list_git_changes",
        function()
          return { { path = "notes/untracked.lua", untracked = true } }, nil
        end,
      },
    }, function()
      local unt_eval = assert(workspace_select.evaluate_isolation({}, {}, "worktree", src))
      assert_eq(unt_eval.decision, "disable_isolation")
      assert_eq(unt_eval.reason_code, "untracked_file")
      assert_eq(unt_eval.blockers[1].file, "notes/untracked.lua")
    end)
  end
)

test(
  "workspace_select source inspection downgrades unsaved dirty buffer and ignores base diff",
  function()
    local root = util.normalize_path(vim.fn.getcwd()) .. "/fake-dirty-src"
    local src = make_fake_ws("ws-1", root)
    local dirty_buf = make_dirty_scratch_buf(root .. "/app.lua")
    local base_buf = make_dirty_scratch_buf(root .. "/base.lua")
    vim.b[base_buf].pide_diff_side = "base"

    local ok, err = pcall(function()
      with_stubs({
        {
          workspace,
          "list_git_changes",
          function()
            return {}, nil
          end,
        },
      }, function()
        local eval = assert(workspace_select.evaluate_isolation({}, {}, "worktree", src))
        assert_eq(eval.decision, "disable_isolation")
        assert_eq(eval.reason_code, "unsaved_dirty_buffer")
        assert_eq(#eval.blockers, 1)
        assert_eq(eval.blockers[1].file, "app.lua")
      end)
    end)
    cleanup_buf(dirty_buf)
    cleanup_buf(base_buf)
    assert(ok, tostring(err))
  end
)

test("workspace_select shared-file notice and instruction constraints format cleanly", function()
  assert_eq(workspace_select.build_shared_file_notice({ shared_file_warning = false }), nil)

  local notice = workspace_select.build_shared_file_notice({
    shared_file_warning = true,
    downgraded = true,
    reason = "dirty edits",
  })
  assert_contains(notice, "Shared workspace warning:")
  assert_contains(notice, "Isolation downgrade reason: dirty edits")
  assert_contains(notice, workspace_select.SHARED_FILE_CONSTRAINT)

  local merged = workspace_select.apply_instruction_constraints("Keep minimal", {
    shared_file_warning = true,
    downgraded = false,
  })
  assert_contains(merged, "Shared workspace warning:")
  assert_contains(merged, "Keep minimal")
  assert(merged:find("Shared workspace warning:", 1, true) < merged:find("Keep minimal", 1, true))
  assert_eq(
    workspace_select.apply_instruction_constraints("Keep minimal", { shared_file_warning = false }),
    "Keep minimal"
  )
end)

test("workspace_select resolve rejects conflicting modes, cross-project, and read-only", function()
  local src = make_fake_ws("ws-a", "/fake/a")
  local exec_same_proj = make_fake_ws("ws-b", "/fake/b")
  local exec_other_proj = make_fake_ws("ws-c", "/fake/c", nil, { project_id = "proj-2" })
  local ro_src = make_fake_ws("ws-ro", "/fake/ro", make_fake_store({}, { read_only = true }))

  with_fake_workspaces({ src, exec_same_proj, exec_other_proj, ro_src }, function()
    local _, _, err1 = workspace_select.resolve(
      { workspace = { mode = "current", ws_id = exec_same_proj.id } },
      { source_workspace_id = src.id }
    )
    assert_contains(err1, "conflicting")

    local _, _, err2 = workspace_select.resolve(
      { workspace = { mode = "worktree", ws_id = src.id } },
      { source_workspace_id = src.id }
    )
    assert_contains(err2, "conflicting")

    local _, _, err3 = workspace_select.resolve(
      { workspace = { mode = "worktree", ws_id = exec_other_proj.id } },
      { source_workspace_id = src.id }
    )
    assert_eq(err3, "cross_project_workspace")

    local _, _, err4 = workspace_select.resolve(
      { workspace = { mode = "current" } },
      { source_workspace_id = ro_src.id }
    )
    assert_eq(err4, "read_only")
  end)
end)

test("workspace_select resolve scopes explicit exec conflicts to required task inputs", function()
  local src = make_fake_ws("ws-a", "/fake/a")
  local exec_ws = make_fake_ws("ws-b", "/fake/b")
  local files = { ["/fake/a/app.lua"] = "edited", ["/fake/b/app.lua"] = "original" }
  local function list_changes()
    return { { path = "app.lua", untracked = false } }, nil
  end
  local function read_f(p)
    return files[p]
  end

  with_fake_workspaces({ src, exec_ws }, function()
    with_stubs(
      { { workspace, "list_git_changes", list_changes }, { workspace, "read_file", read_f } },
      function()
        local kept, kept_eval = workspace_select.resolve(
          { workspace = { mode = "worktree", ws_id = exec_ws.id } },
          { source_workspace_id = src.id }
        )
        assert_eq(kept.id, exec_ws.id)
        assert_eq(kept_eval.decision, "use_worktree")

        local bad, _, conflict = workspace_select.resolve(
          { target_files = { "app.lua" }, workspace = { mode = "worktree", ws_id = exec_ws.id } },
          { source_workspace_id = src.id }
        )
        assert_eq(bad, nil)
        assert_eq(conflict.code, "workspace_input_conflict")
        assert_eq(conflict.files, { "app.lua" })

        local forced = assert(
          workspace_select.resolve(
            { target_files = { "app.lua" }, workspace = { mode = "worktree", ws_id = exec_ws.id } },
            {
              source_workspace_id = src.id,
              workspace_conflict_resolution = "continue_in_execution",
            }
          )
        )
        assert_eq(forced.id, exec_ws.id)
      end
    )
  end)
end)

-- task_package unit tests

test("task_package.build applies schema defaults and trims goal", function()
  local pkg, err = task_package.build({ goal = "  Implement parser  " })
  assert_eq(err, nil)
  assert_eq(pkg.goal, "Implement parser")
  assert_eq(pkg.role, "worker")
  assert_eq(pkg.context_mode, "fresh")
  assert_eq(pkg.fork_entry_id, nil)
  assert_eq(pkg.comment_ids, {})
  assert_eq(pkg.attachments, {})
  assert_eq(pkg.workspace, { mode = "worktree" })
  assert_eq(pkg.foreground, false)
  assert_eq(pkg.tools, nil)
  assert_eq(pkg.skills, nil)
end)

test("task_package.build validates required goal and field constraints", function()
  local _, e1 = task_package.build({})
  assert_contains(e1, "goal")
  local _, e2 = task_package.build({ goal = "   " })
  assert_contains(e2, "goal")
  local _, e3 = task_package.build({ goal = "x", context_mode = "fork" })
  assert_contains(e3, "fork_entry_id")
  local _, e4 = task_package.build({ goal = "x", role = "manager" })
  assert_contains(e4, "role")
  local _, e5 = task_package.build({ goal = "x", context_mode = "invalid" })
  assert_contains(e5, "context_mode")
  local _, e6 = task_package.build({ goal = "x", workspace = { mode = "scratch" } })
  assert_contains(e6, "workspace")
  local _, e7 = task_package.build({ goal = "x", attachments = { { kind = "bad" } } })
  assert_contains(e7, "attachment")
  local _, e8 = task_package.build({ goal = "x", thinking = "turbo" })
  assert_contains(e8, "thinking")
end)

test(
  "task_package.build deduplicates lists, clears stale fork_entry_id, and clones inputs",
  function()
    local comment_ids = { "C-1", "C-2", "C-1" }
    local attachments = {
      { kind = "comment", id = "C-1", path = "app.lua", note = "fix guard" },
      { kind = "plan", id = "p1", path = ".pide/plans/p1.md", revision = "3" },
    }
    local pkg = assert(task_package.build({
      goal = "Address comments",
      role = "reviewer",
      context_mode = "fresh",
      fork_entry_id = "e-stale",
      comment_ids = comment_ids,
      attachments = attachments,
      tools = { "read", "grep", "read" },
      files = { "app.lua", "app.lua" },
      thinking = "high",
      foreground = true,
    }))
    comment_ids[1] = "mutated"
    attachments[1].note = "mutated"

    assert_eq(pkg.fork_entry_id, nil)
    assert_eq(pkg.comment_ids, { "C-1", "C-2" })
    assert_eq(pkg.attachments[1].note, "fix guard")
    assert_eq(pkg.tools, { "read", "grep" })
    assert_eq(pkg.target_files, { "app.lua" })
    assert_eq(pkg.foreground, true)
  end
)

test("task_package validates workspace specs, capabilities, and prompt content", function()
  assert_eq(task_package.normalize_workspace_spec("current"), { mode = "current" })
  local _, ws_err = task_package.normalize_workspace_spec("bad")
  assert_contains(ws_err, "invalid workspace mode")

  assert_eq(task_package.supported_context_modes_from_caps(nil), { "fresh" })
  local ok_m, m_err = task_package.validate_context_mode("fork", {
    optional = { context_modes = { "fresh" } },
  })
  assert_eq(ok_m, false)
  assert_contains(m_err, "unsupported context_mode")

  local _, cap_err = task_package.build(
    { goal = "g", context_mode = "compact" },
    { capabilities = { optional = { context_modes = { "fresh" } } } }
  )
  assert_contains(cap_err, "unsupported context_mode")

  assert_eq(task_package.has_prompt_content({}), false)
  assert_eq(task_package.has_prompt_content({ comment_block = "[C-1] fix" }), true)
end)

test("ui.build_task_package exposes task_package defaults and validation", function()
  local pkg, err = ui.build_task_package({ goal = "  Check UI wrapper  " })
  assert_eq(err, nil)
  assert_eq(pkg.goal, "Check UI wrapper")
  assert_eq(pkg.role, "worker")
  assert_eq(pkg.workspace, { mode = "worktree" })

  local bad, bad_err = ui.build_task_package({ goal = "  " })
  assert_eq(bad, nil)
  assert_contains(bad_err, "goal")
end)

-- autonomy unit tests

test("autonomy classifies notifications, dialogs, and unknown methods", function()
  for _, method in ipairs({ "notify", "setStatus", "setWidget", "setTitle", "set_editor_text" }) do
    local info = autonomy.classify_request({
      id = "n-1",
      method = method,
      expectsResponse = true,
    })
    assert_eq(info.category, "notification")
    assert_eq(info.blocking, false)
    assert_eq(info.expects_response, false)
  end
  for _, method in ipairs({ "confirm", "select", "input", "editor" }) do
    local info = autonomy.classify_request({ id = "d-1", method = method })
    assert_eq(info.category, "dialog")
    assert_eq(info.blocking, true)
    assert_eq(info.expects_response, true)
  end
  local unk = autonomy.classify_request("custom_noop")
  assert_eq(unk.category, "unknown")
  assert_eq(unk.expects_response, false)
end)

test("autonomy evaluates notifications, fail-closed dialogs, and all-high-risk select", function()
  local notif = autonomy.evaluate_request({ method = "notify", message = "git push status" })
  assert_eq(notif.action, "notification")
  assert_eq(notif.reply, nil)

  local confirm = autonomy.evaluate_request({ method = "confirm", title = "Apply formatting?" })
  assert_eq(confirm.action, "auto_respond")
  assert_eq(confirm.reply, { cancelled = true })

  local mixed_select = autonomy.evaluate_request({
    method = "select",
    title = "Pick layout",
    options = { "Force push branch", "compact", "verbose" },
  })
  assert_eq(mixed_select.action, "auto_respond")
  assert_eq(mixed_select.reply, { cancelled = true })

  local risky_select = autonomy.evaluate_request({
    method = "select",
    title = "Pick action",
    options = { "git push --force", "rm -rf build" },
  })
  assert_eq(risky_select.action, "confirm_required")
  assert_eq(risky_select.high_risk, true)
  assert_eq(risky_select.reply, nil)

  local unk = autonomy.evaluate_request({ method = "custom_noop" })
  assert_eq(unk.action, "ignore")
end)

test("autonomy.is_high_risk detects structured flags and English destructive keywords", function()
  local risky_cases = {
    { method = "confirm", title = "Continue?", irreversible = true },
    { method = "confirm", title = "Continue?", risk = "high" },
    { method = "confirm", title = "Continue?", destructive = true },
    { method = "confirm", title = "Continue?", requires_confirmation = true },
    { method = "confirm", title = "Run git push to origin/main?" },
    { method = "confirm", title = "Execute git reset --hard HEAD~1?" },
    { method = "confirm", title = "Run rm -rf dist/?" },
    { method = "confirm", title = "Run kubectl delete pod api-0?" },
    { method = "confirm", title = "Run terraform destroy on prod?" },
    { method = "confirm", message = "DROP TABLE sessions;" },
    { method = "confirm", title = "Publish package v2.0?" },
    { method = "confirm", title = "Create PR for branch?" },
    { method = "input", title = "Enter API credentials" },
    { method = "input", title = "Provide GitHub token" },
  }
  for _, req in ipairs(risky_cases) do
    local risky, reason = autonomy.is_high_risk(req)
    assert(risky == true, "expected high risk: " .. tostring(req.title or req.message))
    assert(type(reason) == "string", "expected reason string")
  end
  assert_eq(autonomy.is_high_risk({ method = "confirm", title = "Drop unused imports?" }), false)
  assert_eq(autonomy.is_high_risk({ method = "input", title = "Max tokens?" }), false)
end)

test(
  "autonomy.is_high_risk detects Chinese destructive keywords and spares benign prompts",
  function()
    local zh_risky = {
      "确认推送到远端分支？",
      "确认强推 main 分支？",
      "确认删除旧构建目录？",
      "确认删分支 feat/legacy？",
      "确认清空缓存数据？",
      "确认覆盖已有配置文件？",
      "确认发布新版本包？",
      "确认部署到生产环境？",
      "此操作不可逆，是否继续？",
      "确认创建PR？",
      "请输入访问凭据",
      "请输入部署密钥",
    }
    for _, title in ipairs(zh_risky) do
      local risky = autonomy.is_high_risk({ method = "confirm", title = title })
      assert(risky == true, "expected high risk: " .. title)
    end
    assert_eq(
      autonomy.is_high_risk({ method = "input", title = "输入辅助模块名称" }),
      false
    )
    assert_eq(
      autonomy.is_high_risk({ method = "confirm", title = "是否应用代码格式化？" }),
      false
    )
  end
)

test(
  "autonomy.is_high_risk separates benign coverage, delete help, and PR view from risky ops",
  function()
    local pairs_list = {
      { benign = "Check test coverage report?", risky = "Overwrite file src/app.lua?" },
      { benign = "查看测试覆盖率报告？", risky = "确认覆盖文件 src/app.lua？" },
      { benign = "Show delete button help?", risky = "Actually delete dist/?" },
      { benign = "查看删除按钮帮助", risky = "实际删除 dist/ 目录？" },
      { benign = "View PR summary?", risky = "Create PR for branch?" },
      { benign = "View pull request summary?", risky = "Create pull request for branch?" },
      { benign = "查看 PR 摘要", risky = "创建 PR？" },
      { benign = "show delete documentation", risky = "Delete documentation files?" },
      { benign = "查看删除文档", risky = "确认删除文档 README.md？" },
    }
    for _, p in ipairs(pairs_list) do
      assert_eq(autonomy.is_high_risk({ method = "confirm", title = p.benign }), false, p.benign)
      assert_eq(autonomy.is_high_risk({ method = "confirm", title = p.risky }), true, p.risky)
    end
    assert_eq(
      autonomy.is_high_risk({
        method = "confirm",
        title = "View PR summary?",
        irreversible = true,
      }),
      true
    )
    assert_eq(
      autonomy.is_high_risk({
        method = "confirm",
        title = "View PR summary and overwrite config if needed?",
      }),
      true
    )
  end
)

test("autonomy builds policy section and decision records", function()
  local policy = autonomy.build_policy_section()
  assert_contains(policy, "Autonomy Policy:")
  assert_contains(policy, "reversible")

  local eval = autonomy.evaluate_request({ id = "u1", method = "confirm", title = "Format?" })
  local rec =
    autonomy.build_decision_record({ id = "u1", method = "confirm", title = "Format?" }, eval)
  assert_eq(rec.id, "u1")
  assert_eq(rec.method, "confirm")
  assert_eq(rec.title, "Format?")
  assert_eq(rec.response, { cancelled = true })
  assert(type(rec.timestamp) == "number")
end)

-- budget unit tests

test("budget state machine validates transitions and updates terminal fields", function()
  assert_eq(budget.is_active_status("running"), true)
  assert_eq(budget.is_terminal_status("budget_exhausted"), true)
  assert_eq(budget.can_transition("queued", "running"), true)
  assert_eq(budget.can_transition("completed", "running"), false)

  local run = { status = "running" }
  assert_eq(budget.transition(run, "budget_summarizing", { reason = "max_turns" }), true)
  assert_eq(run.status, "budget_summarizing")
  assert_eq(run.ended_at, nil)

  assert_eq(budget.transition(run, "budget_exhausted", { reason = "max_turns" }), true)
  assert_eq(run.partial, true)
  assert(type(run.ended_at) == "number")

  local ok_bad, bad_err = budget.transition(run, "running")
  assert_eq(ok_bad, false)
  assert_contains(bad_err, "invalid run transition")
end)

test(
  "budget.resolve applies override precedence, false disabling, and rejects invalid values",
  function()
    local resolved, err = budget.resolve({
      budget = { max_turns = 2, max_wall_ms = false, max_cost_usd = 0.25 },
    }, {
      max_turns = 10,
      max_wall_ms = 5000,
      max_tokens = 1000,
      budget_summary_timeout_ms = 12000,
    })
    assert_eq(err, nil)
    assert_eq(resolved.max_turns, 2)
    assert_eq(resolved.max_wall_ms, nil)
    assert_eq(resolved.max_tokens, 1000)
    assert_eq(resolved.max_cost_usd, 0.25)
    assert_eq(resolved.summary_timeout_ms, 12000)

    local _, e1 = budget.resolve({ budget = "bad" }, {})
    assert_contains(e1, "must be a table")
    local _, e2 = budget.resolve({ budget = { max_turns = 0 } }, {})
    assert_contains(e2, "max_turns")
    local _, e3 = budget.resolve({ budget = { max_cost_usd = 0 } }, {})
    assert_contains(e3, "max_cost_usd")
  end
)

test("budget baseline, delta computation, and check_limits enforce thresholds cleanly", function()
  local base = budget.capture_baseline({
    tokens = { total = 300 },
    cost = 0.04,
    assistantMessages = 2,
  })
  assert_eq(base, { tokens_total = 300, cost = 0.04, assistant_messages = 2 })

  local delta = budget.compute_delta(
    { baseline = base },
    { tokens = { total = 450 }, cost = 0.06, assistantMessages = 3 },
    1,
    50
  )
  assert_eq(delta.turns, 1)
  assert_eq(delta.tokens, 150)
  assert_eq(delta.wall_ms, 50)
  assert(math.abs(delta.cost - 0.02) < 1e-9)

  assert_eq(budget.check_limits({ max_turns = 1 }, delta, { allow_exact_max_turns = true }), nil)
  assert_eq(budget.check_limits({ max_turns = 1 }, delta), "max_turns")
  assert_eq(budget.check_limits({ max_tokens = 150 }, delta), "max_tokens")
  assert_eq(budget.check_limits({ max_cost_usd = 0.02 }, delta), "max_cost_usd")
  assert_eq(budget.check_limits({ max_wall_ms = 50 }, delta), "max_wall_ms")
end)

test(
  "budget monitor completes naturally when exact max_turns matches deferred agent_end",
  function()
    budget.reset()
    local run = { run_id = "r-exact", status = "running", budget = { max_turns = 1 } }
    local stats_cb = nil
    local summarizing_called = false
    local deferred_called = false

    local mon = budget.new_monitor(run, {
      get_session_stats = function(cb)
        stats_cb = cb
      end,
      steer = function() end,
      on_enter_summarizing = function()
        summarizing_called = true
      end,
      on_exhausted = function() end,
      on_deferred_agent_end = function()
        deferred_called = true
      end,
    })
    mon:start()
    mon:on_turn_end()
    assert_eq(mon:on_agent_end(), true)
    assert(type(stats_cb) == "function")
    stats_cb(true, { assistantMessages = 1, tokens = { total = 10 }, cost = 0 })

    assert_eq(summarizing_called, false)
    assert_eq(deferred_called, true)
    mon:dispose()
  end
)

test(
  "budget monitor handles steer consumption, pre-steer tools, and summary tool aborts",
  function()
    budget.reset()
    local run = { run_id = "r-tool", status = "running", budget = { max_turns = 1 } }
    local exhausted = nil
    local mon = budget.new_monitor(run, {
      get_session_stats = function(cb)
        cb(true, { assistantMessages = 1 })
      end,
      steer = function(_, cb)
        cb(true)
      end,
      on_enter_summarizing = function(limit)
        budget.transition(run, "budget_summarizing", { reason = limit })
      end,
      on_exhausted = function(reason, abort_needed)
        exhausted = { reason = reason, abort_needed = abort_needed }
      end,
      on_deferred_agent_end = function() end,
    })
    mon:start()
    mon:on_turn_end()
    assert_eq(run.status, "budget_summarizing")
    assert_eq(mon:on_tool_execution_start(), false)

    mon:on_message({ role = "user", content = budget.SUMMARY_PROMPT })
    assert_eq(mon:on_tool_execution_start(), true)
    assert_eq(exhausted, { reason = "summarize_tool_call", abort_needed = true })
  end
)

test("budget monitor exhausts cleanly on consumed steer and aborts on unconsumed steer", function()
  budget.reset()
  local function make_case(consume_steer, steer_ok)
    local run =
      { run_id = "r-" .. tostring(consume_steer), status = "running", budget = { max_turns = 1 } }
    local out = nil
    local mon = budget.new_monitor(run, {
      get_session_stats = function(cb)
        cb(true, { assistantMessages = 1 })
      end,
      steer = function(_, cb)
        cb(steer_ok)
      end,
      on_enter_summarizing = function(limit)
        budget.transition(run, "budget_summarizing", { reason = limit })
      end,
      on_exhausted = function(reason, abort_needed)
        out = { reason = reason, abort_needed = abort_needed }
      end,
      on_deferred_agent_end = function() end,
    })
    mon:start()
    mon:on_turn_end()
    if consume_steer then
      mon:on_message({ role = "user", content = budget.SUMMARY_MARKER .. " wrap up" })
    end
    mon:on_agent_end()
    return out
  end

  assert_eq(make_case(true, true), { reason = "max_turns", abort_needed = false })
  assert_eq(make_case(false, true), { reason = "summarize_steer_unconsumed", abort_needed = true })
  assert_eq(make_case(false, false), { reason = "summarize_steer_unconsumed", abort_needed = true })
end)

-- registry & limits unit tests

test("registry indexes runs by workspace and child_thread_id and emits lifecycle events", function()
  registry.reset()
  local seen = {}
  local unsub = registry.on_event(function(ev)
    table.insert(seen, ev.type)
  end)

  local run = {
    run_id = "r-reg-1",
    status = "running",
    source_workspace_id = "ws-src",
    execution_workspace_id = "ws-exec",
    parent_thread_id = "th-p",
    result = { summary = "ok", evidence = { "app.lua" } },
  }
  registry.put(run)
  assert_eq(#registry.list("ws-src"), 1)
  assert_eq(#registry.list("ws-exec"), 1)
  assert_eq(#registry.active_runs("ws-src"), 0)
  assert_eq(#registry.active_runs("ws-exec"), 1)

  assert_eq(registry.set_child_thread_id("r-reg-1", "th-c1"), true)
  assert_eq(registry.find_by_child_thread_id("th-c1").run_id, "r-reg-1")
  assert_eq(registry.mark_orphaned("r-reg-1"), true)
  assert_eq(run.orphaned, true)

  assert_eq(registry.finalize_terminal(run, "completed"), true)
  assert_eq(seen, { "run_status", "run_result" })
  assert_eq(registry.remove("r-reg-1"), true)
  assert_eq(registry.find_by_child_thread_id("th-c1"), nil)
  unsub()
  registry.reset()
end)

test(
  "limits resolves parent chain depth and rejects spoofed or mismatched parent params",
  function()
    registry.reset()
    limits.reset()
    registry.put({
      run_id = "r-parent",
      status = "completed",
      depth = 1,
      child_thread_id = "th-child-1",
    })

    local ok_chain = assert(limits.resolve_parent_chain({ parent_thread_id = "th-child-1" }))
    assert_eq(ok_chain.depth, 2)
    assert_eq(ok_chain.parent_run_id, "r-parent")

    local _, e1 = limits.resolve_parent_chain({ parent_thread_id = "th-child-1", depth = 1 })
    assert_contains(e1, "parent_chain_mismatch")

    local _, e2 = limits.resolve_parent_chain({ parent_run_id = "run-missing" })
    assert_contains(e2, "parent_chain_mismatch")

    local _, e3 = limits.resolve_parent_chain({
      parent_thread_id = "th-other",
      parent_run_id = "r-parent",
    })
    assert_contains(e3, "parent_chain_mismatch")

    local _, e4 = limits.check_spawn({ parent_thread_id = "th-child-1" }, { max_depth = 1 })
    assert_contains(e4, "max_depth_exceeded")

    registry.reset()
    limits.reset()
  end
)

test("limits tracks per-thread spawn quota with rollback and drains FIFO queue", function()
  registry.reset()
  limits.reset()
  local cfg = { max_depth = 2, max_spawns_per_thread = 2, max_concurrency = 1 }

  limits.record_spawn("th-a", "r-1")
  limits.record_spawn("th-a", "r-2")
  local _, cap_err = limits.check_spawn({ parent_thread_id = "th-a" }, cfg)
  assert_contains(cap_err, "max_spawns_per_thread_exceeded")

  limits.rollback_spawn("th-a", "r-2")
  assert(limits.check_spawn({ parent_thread_id = "th-a" }, cfg) ~= nil)
  assert(limits.check_spawn({ parent_thread_id = "th-b" }, cfg, { count = 2 }) ~= nil)

  local started = {}
  local q1 = { run_id = "q-1", status = "queued" }
  local q2 = { run_id = "q-2", status = "queued" }
  limits.set_settings_getter(function()
    return cfg
  end)
  limits.enqueue(q1, function()
    table.insert(started, "q-1")
    q1.status = "completed"
  end)
  limits.enqueue(q2, function()
    table.insert(started, "q-2")
    q2.status = "completed"
  end)
  assert_eq(limits.is_queued("q-1"), true)
  limits.drain()
  assert_eq(started, { "q-1", "q-2" })
  assert_eq(limits.has_queued(), false)

  registry.reset()
  limits.reset()
end)

-- provider & facade unit tests

test("provider validates contracts and returns fresh capability copies", function()
  provider.reset()
  local ok_bad, missing = provider.validate({})
  assert_eq(ok_bad, false)
  assert_contains(missing, "method:spawn")

  local caps = provider.capabilities("pide")
  assert_eq(caps.available, true)
  assert_eq(caps.optional.worktree, true)
  assert_eq(caps.optional.resume, false)
  caps.provider = "mutated"
  assert_eq(provider.capabilities("pide").provider, "pide")
end)

test("provider reports unavailable fallback notice and falls back to pide on select", function()
  provider.reset()
  local unavail = provider.capabilities("pi-subagents")
  assert_eq(unavail.available, false)
  assert_eq(unavail.fallback_provider, "pide")

  local eff = provider.effective_capabilities("pi-subagents")
  assert_eq(eff.provider, "pide")
  assert_eq(eff.fallback, true)

  local warns = {}
  with_stubs({
    {
      vim,
      "notify",
      function(msg, level)
        if level == vim.log.levels.WARN then
          table.insert(warns, tostring(msg))
        end
      end,
    },
  }, function()
    local sel = assert(provider.select({ provider = "pi-subagents" }))
    assert_eq(sel.name, "pide")
    assert_eq(sel.fallback, true)
    assert(#warns >= 1)
  end)
end)

test("subagents facade handles missing-run queries and error paths cleanly", function()
  subagents.reset()
  config.apply({})
  local cfg = subagents.setup()
  assert_eq(cfg.provider, "pide")
  assert_eq(subagents.get("run-missing"), nil)
  assert_eq(#subagents.list("ws-missing"), 0)
  assert_eq(#subagents.active_runs("ws-missing"), 0)
  assert_eq(subagents.status("run-missing"), nil)
  assert_eq(subagents.result("run-missing"), nil)
  assert_eq(subagents.stop_all(), 0)
  assert_eq(subagents.steer("run-missing", "x"), false)
  assert_eq(subagents.interrupt("run-missing"), false)
  assert_eq(subagents.stop("run-missing"), false)
  assert_eq(subagents.resume("run-missing"), nil)
  subagents.reset()
end)

-- detect unit tests

test("detect Layer 1 matches extension commands by sourceInfo and known names", function()
  local by_src = detect.detect({
    check_static = false,
    commands = {
      commands = {
        { name = "custom", source = "extension", sourceInfo = { source = "npm:pi-subagents" } },
      },
    },
  })
  assert_eq(by_src.enabled, true)
  assert_contains(by_src.sources, "commands")

  local by_path = detect.detect({
    check_static = false,
    commands = {
      {
        name = "dispatch",
        source = "extension",
        sourceInfo = { path = "/x/node_modules/pi-subagents/index.ts" },
      },
    },
  })
  assert_eq(by_path.enabled, true)

  for _, name in ipairs({ "subagents", "subagents-doctor", "subagents-stop", "subagents-fleet" }) do
    local res = detect.detect({
      check_static = false,
      commands = { { name = name, source = "extension" } },
    })
    assert_eq(res.enabled, true, name)
  end

  local prompt = detect.detect({
    check_static = false,
    commands = { { name = "subagents", source = "prompt" } },
  })
  assert_eq(prompt.enabled, false)
end)

test("detect Layer 2 inspects settings.json via read_file stub and pi list output", function()
  local fake_files = {
    ["/u/.pi/agent/settings.json"] = vim.json.encode({
      packages = { "npm:pi-web-access", "npm:pi-subagents" },
    }),
    ["/w/.pi/settings.json"] = vim.json.encode({
      extensions = {
        { source = "npm:pi-subagents", enabled = false },
        "./extensions/pi-subagents/index.ts",
      },
    }),
  }
  local reader = function(p)
    return fake_files[p]
  end

  local from_user = detect.detect({
    settings_paths = { "/u/.pi/agent/settings.json" },
    read_file = reader,
    run_pi_list = false,
  })
  assert_eq(from_user.enabled, true)
  assert_contains(from_user.sources, "settings")

  local from_ws = detect.detect({
    settings_paths = { "/w/.pi/settings.json" },
    read_file = reader,
    run_pi_list = false,
  })
  assert_eq(from_ws.enabled, true)
  assert_eq(#from_ws.details, 1)
  assert_contains(from_ws.details[1], "extensions")

  local from_list = detect.detect({
    settings_paths = {},
    run_pi_list = function()
      return "User packages:\n  npm:pi-subagents\n"
    end,
  })
  assert_eq(from_list.enabled, true)
  assert_contains(from_list.sources, "pi_list")
end)

test("detect Layer 3 observes Pi-native toolsAdded, tool events, and session JSONL", function()
  assert_contains(detect.RESERVED_EXTERNAL_TOOL_PATTERNS, "subagent*")
  assert_eq(detect.is_external_delegation_tool("subagent"), true)
  assert_eq(detect.is_external_delegation_tool("subagent_supervisor"), true)
  assert_eq(detect.is_external_delegation_tool("bg_wait"), false)
  assert_eq(detect.is_external_delegation_tool(nil), false)

  local from_entries = detect.detect({
    check_static = false,
    entries = {
      { type = "message", id = "e1", message = { role = "system", toolsAdded = { "bg_wait" } } },
    },
  })
  assert_contains(from_entries.sources, "runtime_tools")

  local from_event = detect.detect({
    check_static = false,
    tool_event = { type = "tool_execution_start", toolName = "subagent_supervisor" },
  })
  assert_contains(from_event.sources, "runtime_event")

  local from_jsonl = detect.detect({
    check_static = false,
    session_files = { "/mock/s.jsonl" },
    read_file = function()
      return vim.json.encode({
        type = "message",
        message = { role = "system", toolsAdded = { "subagent" } },
      })
    end,
  })
  assert_contains(from_jsonl.sources, "runtime_tools")

  local ignored = detect.detect({
    check_static = false,
    messages = { { role = "assistant", tool_calls = { { name = "subagent" } } } },
    tool_events = { { type = "tool_execution_start", tool_name = "subagent" } },
  })
  assert_eq(ignored.enabled, false)
end)

test("detect returns disabled when no layer matches", function()
  local res = detect.detect({
    commands = {
      { name = "help", source = "prompt", sourceInfo = { source = "builtin" } },
      { name = "other", source = "extension", sourceInfo = { source = "npm:pi-web-access" } },
    },
    settings_paths = {},
    run_pi_list = false,
    entries = { { type = "message", message = { role = "system", toolsAdded = { "read" } } } },
    tool_events = { { type = "tool_execution_start", toolName = "read" } },
  })
  assert_eq(res.enabled, false)
  assert_eq(res.sources, {})
  assert_eq(res.details, {})
end)

-- runs unit tests

test("runs.serialize_run and runs.build_index_entry normalize fields and strip nulls", function()
  local run = {
    run_id = "run-1",
    role = "reviewer",
    status = "completed",
    partial = vim.NIL,
    source_workspace_id = "ws-src",
    source_workspace_root = "/fake/src/",
    execution_workspace_id = "ws-exec",
    execution_workspace_root = "/fake/exec/",
    parent_thread_id = "th-1",
    dedupe_key = "dk-1",
    budget = { max_turns = 3, max_wall_ms = vim.NIL },
    result = { summary = "all good", evidence = { "app.lua", "" } },
    created_at = 10,
    updated_at = 20,
  }
  local ser = runs.serialize_run(run)
  assert_eq(ser.provider, "pide")
  assert_eq(ser.partial, nil)
  assert_eq(ser.budget.max_turns, 3)
  assert_eq(ser.budget.max_wall_ms, nil)
  assert_eq(ser.result, { summary = "all good", evidence = { "app.lua" } })

  local idx = runs.build_index_entry(run, "/fake/exec")
  assert_eq(idx.run_id, "run-1")
  assert_eq(idx.status, "completed")
  assert_eq(idx.summary, "all good")
  assert_eq(idx.dedupe_key, "dk-1")
  assert_eq(idx.execution_workspace_root, "/fake/exec")
end)

local function with_probe_stubs(fn)
  with_stubs({
    {
      process,
      "hostname",
      function()
        return "host-a"
      end,
    },
    {
      process,
      "probe_pid",
      function(pid)
        return pid == 100
      end,
    },
    {
      process,
      "read_os_start_token",
      function()
        return "os-tok-1", true
      end,
    },
  }, fn)
end

test("runs.probe_run_process validates pid, host, and start_token branches purely", function()
  assert_eq(runs.probe_run_process({}).reason, "no_pid")
  with_probe_stubs(function()
    assert_eq(runs.probe_run_process({ pid = 100, host = "host-b" }).reason, "host_mismatch")
    assert_eq(runs.probe_run_process({ pid = 999, host = "host-a" }).reason, "not_alive")
    assert_eq(runs.probe_run_process({ pid = 100, host = "host-a" }).reason, "missing_start_token")

    local ok_p = runs.probe_run_process({ pid = 100, host = "host-a", start_token = "os-tok-1" })
    assert_eq(ok_p.alive, true)
    assert_eq(ok_p.token_match, true)

    local reused =
      runs.probe_run_process({ pid = 100, host = "host-a", start_token = "os-tok-old" })
    assert_eq(reused.alive, false)
    assert_eq(reused.pid_reused, true)

    local sp = runs.probe_run_process({ pid = 100, host = "host-a", start_token = "spawn:1:2" })
    assert_eq(sp.alive, true)
    assert_eq(sp.token_match, nil)
  end)
end)

local function make_single_completed_exec_store()
  return make_fake_store({
    ["runs.json"] = {
      version = 1,
      runs = {
        ["r-1"] = {
          run_id = "r-1",
          status = "completed",
          source_workspace_id = "ws-src",
          source_workspace_root = "/fake/src",
          execution_workspace_id = "ws-exec",
          execution_workspace_root = "/fake/exec",
          result = { summary = "done", evidence = {} },
          created_at = 1,
          updated_at = 2,
        },
      },
    },
  })
end

test("runs preserves corrupt runs-index.json and rebuilds/prunes stale index entries", function()
  registry.reset()
  runs.reset()
  local src_store = make_fake_store({ ["runs-index.json"] = "{corrupt" })
  local src_ws = make_fake_ws("ws-src", "/fake/src", src_store)
  local exec_ws = make_fake_ws("ws-exec", "/fake/exec", make_single_completed_exec_store())

  with_fake_workspaces({ src_ws, exec_ws }, function()
    local _, cerr = runs.restore_workspace(src_ws)
    assert(type(cerr) == "string")
    assert_eq(src_store.files["runs-index.json"], "{corrupt")

    local ghost = { run_id = "r-ghost", execution_workspace_id = "ws-exec", status = "running" }
    src_store.files["runs-index.json"] =
      vim.json.encode({ version = 1, runs = { ["r-ghost"] = ghost } })
    registry.reset()
    runs.reset()
    assert_eq(select(2, runs.restore_workspace(src_ws)), nil)
    local rebuilt = vim.json.decode(src_store.files["runs-index.json"])
    assert_eq(rebuilt.runs["r-ghost"], nil)
    assert_eq(rebuilt.runs["r-1"].status, "completed")
    assert_eq(rebuilt.runs["r-1"].summary, "done")
  end)
  registry.reset()
  runs.reset()
end)

test("runs.restore_workspace propagates runs-index.json flush error", function()
  registry.reset()
  runs.reset()
  local store = make_fake_store({
    ["runs.json"] = {
      version = 1,
      runs = {
        ["r-f"] = {
          run_id = "r-f",
          status = "completed",
          source_workspace_id = "ws-1",
          execution_workspace_id = "ws-1",
          execution_workspace_root = "/fake/ws1",
          created_at = 1,
          updated_at = 1,
        },
      },
    },
  }, { flush_err = "simulated index flush failure" })
  local ws = make_fake_ws("ws-1", "/fake/ws1", store)

  with_fake_workspaces({ ws }, function()
    local _, err = runs.restore_workspace(ws)
    assert_eq(err, "simulated index flush failure")
    assert_eq(runs.load_error(ws), "simulated index flush failure")
  end)
  registry.reset()
  runs.reset()
end)

test(
  "runs.mark_incomplete rejects live and detached runs and rolls back on write failure",
  function()
    registry.reset()
    runs.reset()
    local store = make_fake_store({}, { write_err = { ["runs.json"] = "disk_full" } })
    local ws = make_fake_ws("ws-1", "/fake/ws1", store)
    local run = {
      run_id = "r-inc",
      status = "running",
      source_workspace_id = "ws-1",
      execution_workspace_id = "ws-1",
      execution_workspace_root = "/fake/ws1",
    }
    registry.put(run)

    with_fake_workspaces({ ws }, function()
      local ok_live, err_live = runs.mark_incomplete("r-inc", "x", {
        is_live_run = function()
          return true
        end,
      })
      assert_eq(ok_live, false)
      assert_eq(err_live, "run is live")

      run.recovered_state = "detached_running"
      local ok_det, err_det = runs.mark_incomplete("r-inc", "x")
      assert_eq(ok_det, false)
      assert_eq(err_det, "run is detached_running")

      run.recovered_state = nil
      local ok_fail, err_fail = runs.mark_incomplete("r-inc", "crashed")
      assert_eq(ok_fail, false)
      assert_eq(err_fail, "disk_full")
      assert_eq(run.status, "running")
    end)
    registry.reset()
    runs.reset()
  end
)

test("subagents.format_leave_notice formats active runs and returns nil when idle", function()
  assert_eq(subagents.format_leave_notice({}), nil)
  local notice = subagents.format_leave_notice({
    {
      run_id = "run-42",
      role = "reviewer",
      status = "running",
      execution_workspace_id = "ws-1",
      session_file = "/tmp/s.jsonl",
    },
  })
  assert_contains(notice, "run-42")
  assert_contains(notice, "reviewer")
  assert_contains(notice, "ws-1")
  assert_contains(notice, "/tmp/s.jsonl")
  assert_contains(notice, "read-only")
end)

-- config, health, and lifecycle unit tests

test("config applies subagents and background defaults and merges overrides", function()
  local defaults = config.apply({})
  assert_eq(defaults.subagents.provider, "pide")
  assert_eq(defaults.subagents.max_depth, 2)
  assert_eq(defaults.subagents.max_concurrency, 4)
  assert_eq(defaults.subagents.max_spawns_per_thread, 16)
  assert_eq(defaults.subagents.budget_summary_timeout_ms, 30000)
  assert_eq(defaults.background.log_cap_bytes, 1048576)

  local custom = config.apply({
    subagents = {
      provider = "pi-subagents",
      extensions = { "/opt/ext.ts" },
      tools = { "read", "grep" },
      exclude_tools = { "bash" },
      max_depth = 3,
      max_turns = 12,
      max_cost_usd = 1.5,
    },
    background = { log_cap_bytes = 262144 },
  })
  assert_eq(custom.subagents.provider, "pi-subagents")
  assert_eq(custom.subagents.tools, { "read", "grep" })
  assert_eq(custom.subagents.max_concurrency, 4)
  assert_eq(custom.background.log_cap_bytes, 262144)
  config.apply({})
end)

test("config rejects invalid subagents and background values", function()
  local invalid = {
    { subagents = { provider = "unknown" } },
    { subagents = { extensions = "not-a-list" } },
    { subagents = { extensions = { "" } } },
    { subagents = { tools = { 42 } } },
    { subagents = { exclude_tools = { a = "b" } } },
    { subagents = { max_depth = 0 } },
    { subagents = { max_concurrency = 1.5 } },
    { subagents = { max_cost_usd = 0 } },
    { subagents = { max_turns = -1 } },
    { background = { log_cap_bytes = 0 } },
  }
  for _, bad in ipairs(invalid) do
    assert_eq(pcall(config.apply, bad), false, vim.inspect(bad))
  end
  config.apply({})
end)

test("checkhealth reports active provider ok, fallback warning, and pi-subagents status", function()
  config.apply({})
  subagents.setup({ provider = "pide" })
  local ok_rep = run_health_capture({
    detect_opts = {
      check_static = false,
      commands = {
        { name = "subagents", source = "extension", sourceInfo = { source = "npm:pi-subagents" } },
      },
    },
  })
  local saw_ok, saw_detected, saw_coexist = false, false, false
  for _, item in ipairs(ok_rep) do
    if item.kind == "ok" and item.msg:find("Subagent provider: pide", 1, true) then
      saw_ok = true
    elseif item.kind == "ok" and item.msg:find("pi-subagents", 1, true) then
      saw_detected = true
    elseif item.kind == "info" and item.msg:find("coexistence", 1, true) then
      saw_coexist = true
    end
  end
  assert_eq(saw_ok, true)
  assert_eq(saw_detected, true)
  assert_eq(saw_coexist, true)

  subagents.setup({ provider = "pi-subagents" })
  local expected_notice = subagents.capabilities().fallback_notice
  local warn_rep = run_health_capture({
    detect_opts = { settings_paths = {}, run_pi_list = false },
  })
  local saw_warn, saw_absent = false, false
  for _, item in ipairs(warn_rep) do
    if item.kind == "warn" and item.msg == expected_notice then
      saw_warn = true
    elseif item.kind == "info" and item.msg:find("not detected", 1, true) then
      saw_absent = true
    end
  end
  subagents.reset()
  assert_eq(saw_warn, true)
  assert_eq(saw_absent, true)
end)

test("pide lifecycle resets domains in reverse dependency order", function()
  pide.setup({
    subagents = { provider = "pi-subagents" },
    background = { log_cap_bytes = 524288 },
  })
  assert_eq(subagents.capabilities().provider, "pi-subagents")

  local reset_order = {}
  local tracked = {
    "workspace",
    "background",
    "subagents",
    "thread",
    "ui",
    "comments",
    "review",
    "merge",
    "pr",
    "menus",
    "keys",
  }
  local patches = {}
  for _, name in ipairs(tracked) do
    local mod = require("pide." .. name)
    local orig = mod.reset
    table.insert(patches, {
      mod,
      "reset",
      function(...)
        table.insert(reset_order, name)
        return orig(...)
      end,
    })
  end

  with_stubs(patches, function()
    pide.reset_all()
  end)

  assert_eq(
    table.concat(reset_order, ","),
    "keys,menus,pr,merge,review,comments,ui,thread,subagents,background,workspace"
  )
end)

suite.run()
