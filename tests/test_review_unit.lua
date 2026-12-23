local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local comments = require("pide.comments")
local review_diff = require("pide.review.diff")
local review_evidence = require("pide.review.evidence")
local review_fix_loop = require("pide.review.fix_loop")
local review_refs = require("pide.review.refs")
local review_requirement = require("pide.review.requirement")
local review_reviewer = require("pide.review.reviewer")
local review_run = require("pide.review.run")
local review_scope_ui = require("pide.review.scope_ui")
local review_session = require("pide.review.session")
local review_subagent = require("pide.review.subagent")
local run_store = require("pide.review.run_store")
local thread = require("pide.thread")
local ui = require("pide.ui")
local workspace = require("pide.workspace")

local suite = helpers.new_suite("review unit")

---@param patches { [1]: table, [2]: string, [3]: any }[]
---@param fn fun()
local function with_stubs(patches, fn)
  local steps = {}
  local ok, err = pcall(function()
    for _, patch in ipairs(patches) do
      local tbl, key, val = patch[1], patch[2], patch[3]
      local orig = tbl[key]
      table.insert(steps, 1, {
        label = "restore " .. key,
        fn = function()
          tbl[key] = orig
        end,
      })
      tbl[key] = val
    end
    fn()
  end)
  helpers.finalize(ok, err, steps)
end

local SHA_A = string.rep("a", 40)
local SHA_B = string.rep("b", 40)

suite.test("refs.parse_name_status_z parses NUL-delimited status and path pairs", function()
  helpers.assert_eq(review_refs.parse_name_status_z(nil), {})
  helpers.assert_eq(review_refs.parse_name_status_z(""), {})
  local raw = table.concat({ "M", "app.lua", "A", "dir/new.lua", "D", "old.lua", "" }, "\0")
  helpers.assert_eq(review_refs.parse_name_status_z(raw), {
    { status = "M", path = "app.lua" },
    { status = "A", path = "dir/new.lua" },
    { status = "D", path = "old.lua" },
  })
end)

suite.test("refs.parse_name_status_renames_z parses renames, filters .pide, and sorts", function()
  local raw = table.concat({
    "R100",
    "old_mod.lua",
    "new_mod.lua",
    "M",
    ".pide/reviews.json",
    "C85",
    "src\\a.lua",
    "src\\b.lua",
    "A",
    "alpha.lua",
    "",
  }, "\0")
  helpers.assert_eq(review_refs.parse_name_status_renames_z(raw), {
    { status = "A", path = "alpha.lua" },
    { status = "R", path = "new_mod.lua", old_path = "old_mod.lua", score = 100 },
    { status = "C", path = "src/b.lua", old_path = "src/a.lua", score = 85 },
  })
end)

suite.test("refs.is_resolved_scope validates scope kinds and resolved endpoints", function()
  helpers.assert_eq(review_refs.is_resolved_scope(nil), false)
  helpers.assert_eq(
    review_refs.is_resolved_scope({ kind = "uncommitted", base_ref = "HEAD", resolved = true }),
    false
  )
  helpers.assert_eq(
    review_refs.is_resolved_scope({
      kind = "uncommitted",
      base_ref = SHA_A,
      head_ref = nil,
      label = "uncommitted",
    }),
    true
  )
  helpers.assert_eq(
    review_refs.is_resolved_scope({
      kind = "uncommitted",
      base_ref = SHA_A,
      head_ref = SHA_B,
      resolved = true,
    }),
    false
  )
  helpers.assert_eq(
    review_refs.is_resolved_scope({
      kind = "refs",
      base_ref = SHA_A,
      head_ref = SHA_B,
      resolved = true,
    }),
    true
  )
  helpers.assert_eq(
    review_refs.is_resolved_scope({ kind = "refs", base_ref = SHA_A, resolved = true }),
    false
  )
end)

suite.test("refs.scopes_differ and should_follow_head detect scope and pin changes", function()
  local cur = { kind = "uncommitted", base_ref = SHA_A, head_ref = nil, pinned_base = false }
  helpers.assert_eq(review_refs.scopes_differ(cur, SHA_A, nil, nil), false)
  helpers.assert_eq(
    review_refs.scopes_differ(cur, SHA_A, nil, {
      kind = "uncommitted",
      base_ref = SHA_A,
      head_ref = nil,
      pinned_base = false,
    }),
    false
  )
  helpers.assert_eq(
    review_refs.scopes_differ(cur, SHA_A, nil, {
      kind = "uncommitted",
      base_ref = SHA_A,
      head_ref = nil,
      pinned_base = true,
    }),
    true
  )
  helpers.assert_eq(
    review_refs.scopes_differ(cur, SHA_A, nil, {
      kind = "refs",
      base_ref = SHA_A,
      head_ref = SHA_B,
    }),
    true
  )
  helpers.assert_eq(review_refs.should_follow_head(cur, nil), true)
  helpers.assert_eq(review_refs.should_follow_head({ pinned_base = true }, nil), false)
  helpers.assert_eq(review_refs.should_follow_head(cur, SHA_B), false)
end)

suite.test("refs.resolve_scope returns resolved copy and rejects invalid inputs", function()
  local bad_root, root_err = review_refs.resolve_scope("", { kind = "uncommitted" })
  helpers.assert_eq(bad_root, nil)
  helpers.assert_contains(root_err, "invalid workspace root")

  local resolved = { kind = "refs", base_ref = SHA_A, head_ref = SHA_B, label = "a..b" }
  local copy = assert(review_refs.resolve_scope("/fake/repo", resolved))
  helpers.assert_eq(copy.resolved, true)
  helpers.assert_eq(copy.label, "a..b")
  assert(copy ~= resolved, "resolve_scope must return a deep copy")

  local bad_kind, kind_err = review_refs.resolve_scope("/fake/repo", { kind = "unknown" })
  helpers.assert_eq(bad_kind, nil)
  helpers.assert_contains(kind_err, "invalid review scope kind")

  local bad_refs, refs_err = review_refs.resolve_scope("/fake/repo", {
    kind = "refs",
    base_ref = SHA_A,
  })
  helpers.assert_eq(bad_refs, nil)
  helpers.assert_contains(refs_err, "both base_ref and head_ref")
end)

local function stub_fn(tbl, key, val)
  return { tbl, key, val }
end

local function make_sample_reviewer_fence()
  return table.concat({
    "```json pide-review-findings",
    vim.json.encode({
      version = 1,
      findings = {
        {
          axis = "standards",
          severity = "P0",
          path = "app.lua",
          line_start = 2,
          line_end = 2,
          message = "Verified file_line finding",
          evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 2" },
        },
        {
          axis = "spec",
          severity = "P1",
          file = "helper.lua",
          range = { start_line = 2, end_line = 4 },
          summary = "Verified command_output finding",
          evidence = { kind = "command_output", ref = "make test", text = "FAIL helper.lua:3" },
        },
        {
          axis = "standards",
          severity = "P2",
          file = "app.lua",
          range = { start_line = 1, end_line = 1 },
          summary = "Dropped: missing evidence",
        },
        {
          axis = "spec",
          severity = "must_fix",
          file = "app.lua",
          range = { start_line = 1, end_line = 1 },
          summary = "Dropped: placeholder",
          evidence = { kind = "spec_clause", ref = "TBD" },
        },
        {
          axis = "standards",
          severity = "should_fix",
          file = "app.lua",
          range = { start_line = 1, end_line = 1 },
          summary = "Dropped: file_line without line",
          evidence = { kind = "file_line", ref = "app.lua" },
        },
        {
          axis = "standards",
          severity = "nit",
          file = "app.lua",
          range = { start_line = 1, end_line = 1 },
          summary = "Dropped: vague prose",
          evidence = "looks suspicious",
        },
      },
      observations = { "Follow-up idea with no proof" },
    }),
    "```",
  }, "\n")
end

suite.test("reviewer.parse_output parses fenced findings, aliases, and drops unverified", function()
  local parsed = assert(review_reviewer.parse_output(make_sample_reviewer_fence(), {
    axes = { standards = true, spec = true },
  }))
  helpers.assert_eq(#parsed.findings, 2)
  helpers.assert_eq(parsed.findings[1].severity, "must_fix")
  helpers.assert_eq(parsed.findings[2].severity, "should_fix")
  helpers.assert_eq(parsed.unverified_count, 5)
  helpers.assert_eq(#parsed.dropped_observations, 5)
end)

suite.test("reviewer.parse_output rejects missing, duplicate, unclosed, and bad JSON", function()
  local _, miss_err = review_reviewer.parse_output("No block here.")
  helpers.assert_contains(miss_err, "missing pide-review-findings")

  local dup =
    '```pide-review-findings\n{"findings":[]}\n```\n```pide-review-findings\n{"findings":[]}\n```'
  local _, dup_err = review_reviewer.parse_output(dup)
  helpers.assert_contains(dup_err, "multiple pide-review-findings")

  local _, unclosed_err = review_reviewer.parse_output('```pide-review-findings\n{"findings":[]}')
  helpers.assert_contains(unclosed_err, "unclosed pide-review-findings")

  local _, json_err = review_reviewer.parse_output("```pide-review-findings\n{not-json}\n```")
  helpers.assert_contains(json_err, "invalid pide-review-findings JSON")

  local _, ver_err =
    review_reviewer.parse_output('```pide-review-findings\n{"version":9,"findings":[]}\n```')
  helpers.assert_contains(ver_err, "unsupported pide-review-findings version")

  local _, arr_err = review_reviewer.parse_output("```pide-review-findings\n[]\n```")
  helpers.assert_contains(arr_err, "must be a JSON object")
end)

suite.test("reviewer.format_finding_comment_text formats full finding body", function()
  local text = review_reviewer.format_finding_comment_text({
    severity = "must_fix",
    axis = "spec",
    title = "Constant violates spec",
    summary = "Extract configured retry limit",
    requirement_ref = "SPEC-1",
    evidence = { kind = "file_line", ref = "app.lua:2", text = "local b = 42\nreturn b" },
    suggestion = "Read limit from config",
  })
  helpers.assert_contains(text, "[must_fix · spec] Constant violates spec")
  helpers.assert_contains(text, "Extract configured retry limit")
  helpers.assert_contains(text, "Reference: SPEC-1")
  helpers.assert_contains(text, "Evidence (file_line): app.lua:2")
  helpers.assert_contains(text, "  > local b = 42")
  helpers.assert_contains(text, "Suggestion: Read limit from config")
end)

suite.test("reviewer.build_task_package defaults to worktree and honors overrides", function()
  local rev_run = {
    review_run_id = "revrun-1",
    ws_id = "ws-1",
    thread_id = "th-1",
    axes = { standards = true, spec = true },
    requirement = { kind = "issue", ref = "SPEC-1" },
    scope = { kind = "uncommitted", base_ref = SHA_A },
  }
  local default_pkg = assert(review_reviewer.build_task_package(rev_run))
  helpers.assert_eq(default_pkg.workspace, { mode = "worktree" })
  helpers.assert_eq(default_pkg.role, "reviewer")

  local explicit = assert(review_reviewer.build_task_package(rev_run, {
    workspace = { mode = "current", ws_id = "ws-1" },
  }))
  helpers.assert_eq(explicit.workspace, { mode = "current", ws_id = "ws-1" })

  local same_exec = assert(review_reviewer.build_task_package(rev_run, {
    execution_workspace_id = "ws-1",
  }))
  helpers.assert_eq(same_exec.workspace, { mode = "current", ws_id = "ws-1" })

  local other_exec = assert(review_reviewer.build_task_package(rev_run, {
    execution_workspace_id = "ws-other",
  }))
  helpers.assert_eq(other_exec.workspace, { mode = "worktree", ws_id = "ws-other" })
end)

suite.test("requirement.truncate_utf8 collapses whitespace and truncates multibyte text", function()
  helpers.assert_eq(review_requirement.truncate_utf8("  a\n\tb   c  ", 20), "a b c")
  helpers.assert_eq(review_requirement.truncate_utf8("", 10), "")
  helpers.assert_eq(review_requirement.truncate_utf8("abcdef", 3), "...")
  helpers.assert_eq(review_requirement.truncate_utf8("abcdef", 2), "..")

  local long_utf8 = string.rep("需求验收标准", 15)
  local out = review_requirement.truncate_utf8(long_utf8, 12)
  helpers.assert_eq(vim.fn.strchars(out) <= 12, true)
  helpers.assert_eq(vim.endswith(out, "..."), true)
  helpers.assert_eq(vim.fn.stridx(out, "需求验收标准"), 0)
end)

suite.test("requirement.clean_candidate_text strips protocol envelopes and noise", function()
  helpers.assert_eq(review_requirement.clean_candidate_text("/compact"), nil)
  helpers.assert_eq(
    review_requirement.clean_candidate_text(
      '<pide-system-updates version="1">\n[run_result | x]\n</pide-system-updates>'
    ),
    nil
  )
  helpers.assert_eq(
    review_requirement.clean_candidate_text('```pide-plan-patch\n{"ops":[]}\n```'),
    nil
  )
  helpers.assert_eq(
    review_requirement.clean_candidate_text("Tool instructions:\nOnly call read."),
    nil
  )
  helpers.assert_eq(
    review_requirement.clean_candidate_text("Rework requested for ReviewRun revrun-1.\nFix it."),
    nil
  )
  helpers.assert_eq(
    review_requirement.clean_candidate_text("Plan patch rejected (invalid_patch): bad op"),
    nil
  )

  local wrapped = table.concat({
    '<pide-system-updates version="1">',
    "[notice | thread:t1 | id=s2]",
    "</pide-system-updates>",
    "",
    "[Plan rev=2]",
    "Goal: temp",
    "Plan patch protocol: to update this plan...",
    "",
    "Implement dark mode toggle in settings",
  }, "\n")
  helpers.assert_eq(
    review_requirement.clean_candidate_text(wrapped),
    "Implement dark mode toggle in settings"
  )
end)

suite.test("requirement.format_plan_requirement formats goal, items, and loose tasks", function()
  local empty_txt, empty_sum = review_requirement.format_plan_requirement({ items = {} })
  helpers.assert_eq(empty_txt, nil)
  helpers.assert_eq(empty_sum, nil)

  local text, summary = review_requirement.format_plan_requirement({
    goal = "Ship feature",
    items = {
      { id = "p1", title = "Implement feature", completion = "tests pass", status = "pending" },
    },
    loose = {
      { id = "l1", title = "Polish docs", completion = "README updated", status = "done" },
    },
  })
  helpers.assert_eq(summary, "Ship feature")
  helpers.assert_contains(text, "Goal: Ship feature")
  helpers.assert_contains(text, "- (pending) [p1] Implement feature | completion: tests pass")
  helpers.assert_contains(text, "- (done) [l1] Polish docs | completion: README updated")
end)

suite.test("requirement.diff_requirements reports unchanged and changed specs", function()
  local req1 = { kind = "plan", ref = "plan:th-1", revision = "rev-1" }
  local same = review_requirement.diff_requirements(req1, "Goal: A", vim.deepcopy(req1), "Goal: A")
  helpers.assert_eq(same.changed, false)
  helpers.assert_contains(same.summary, "unchanged")

  local req2 = { kind = "plan", ref = "plan:th-1", revision = "rev-2" }
  local diff = review_requirement.diff_requirements(req1, "Goal: A", req2, "Goal: B")
  helpers.assert_eq(diff.changed, true)
  helpers.assert_contains(diff.summary, "rev-1")
  helpers.assert_contains(diff.summary, "rev-2")
  helpers.assert_contains(table.concat(diff.lines, "\n"), "Goal: B")
end)

suite.test(
  "requirement.resolve_requirement_fallback handles axes, explicit, input, skip",
  function()
    local _, both_err = review_requirement.resolve_requirement_fallback({
      axes = { standards = false, spec = false },
    })
    helpers.assert_contains(both_err, "at least one review axis")

    local spec_off = assert(review_requirement.resolve_requirement_fallback({
      axes = { standards = true, spec = false },
    }))
    helpers.assert_eq(spec_off.source, "disabled")
    helpers.assert_eq(spec_off.degraded, false)

    local _, bad_err = review_requirement.resolve_requirement_fallback({
      requirement = { kind = "invalid_kind", ref = "x" },
    })
    helpers.assert_contains(bad_err, "invalid kind")

    local explicit = assert(review_requirement.resolve_requirement_fallback({
      requirement = { kind = "issue", ref = "SPEC-1", revision = "v1" },
      requirement_text = "Explicit spec body",
    }))
    helpers.assert_eq(explicit.source, "explicit")
    helpers.assert_eq(explicit.requirement_text, "Explicit spec body")

    local input_only = assert(review_requirement.resolve_requirement_fallback({
      requirement_text = "Verify custom dispatch requirement",
    }))
    helpers.assert_eq(input_only.source, "input")
    helpers.assert_eq(input_only.requirement.kind, "dispatch")

    local skipped = assert(review_requirement.resolve_requirement_fallback({
      ws = { id = "ws-1", root = "/fake" },
      requirement = false,
    }))
    helpers.assert_eq(skipped.source, "standards_only")
    helpers.assert_eq(skipped.degraded, true)

    local _, spec_only_err = review_requirement.resolve_requirement_fallback({
      ws = { id = "ws-1", root = "/fake" },
      axes = { standards = false, spec = true },
      requirement = false,
    })
    helpers.assert_contains(spec_only_err, "Spec-axis review requires")
  end
)

local function with_req_stubs(spec, fn)
  local threads = spec.threads or {}
  local plans = spec.plans or {}
  local docs = spec.docs or {}
  with_stubs({
    stub_fn(thread, "get", function(id)
      return threads[id]
    end),
    stub_fn(thread, "get_plan", function(id)
      return plans[id]
    end),
    stub_fn(thread, "plan_doc_path", function(id)
      local d = docs[id]
      if d then
        return d.abs, d.rel
      end
      return nil, nil
    end),
    stub_fn(vim.fn, "filereadable", function(path)
      for _, d in pairs(docs) do
        if d.abs == path then
          return 1
        end
      end
      return 0
    end),
    stub_fn(workspace, "read_file", function(path)
      for _, d in pairs(docs) do
        if d.abs == path then
          return d.content
        end
      end
      return nil
    end),
    stub_fn(ui, "active_thread_id", function()
      return nil
    end),
  }, fn)
end

suite.test("requirement.resolve_requirement_fallback discovers plan and plan_doc", function()
  local ws = { id = "ws-1", root = "/fake/repo" }
  with_req_stubs({
    threads = {
      ["th-plan"] = { id = "th-plan", ws_id = "ws-1" },
      ["th-doc"] = { id = "th-doc", ws_id = "ws-1" },
    },
    plans = {
      ["th-plan"] = {
        revision = 3,
        goal = string.rep("需求验收标准", 15),
        items = { { id = "p1", title = "Implement feature", status = "pending" } },
      },
    },
    docs = {
      ["th-doc"] = {
        abs = "/fake/repo/.pide/plans/th-doc.md",
        rel = ".pide/plans/th-doc.md",
        content = "# Review Spec\n- Deliver clean diff review",
      },
    },
  }, function()
    local from_plan =
      assert(review_requirement.resolve_requirement_fallback({ ws = ws, thread_id = "th-plan" }))
    helpers.assert_eq(from_plan.source, "plan")
    helpers.assert_eq(from_plan.requirement.revision, "rev-3")
    helpers.assert_contains(from_plan.requirement_text, "Implement feature")
    helpers.assert_eq(vim.endswith(from_plan.summary, "..."), true)

    local from_doc =
      assert(review_requirement.resolve_requirement_fallback({ ws = ws, thread_id = "th-doc" }))
    helpers.assert_eq(from_doc.source, "plan_doc")
    helpers.assert_eq(from_doc.requirement.path, ".pide/plans/th-doc.md")
    helpers.assert_contains(from_doc.requirement_text, "Deliver clean diff review")
  end)
end)

suite.test(
  "requirement.resolve_requirement_fallback follows fallback chain and isolates ws",
  function()
    local ws = { id = "ws-1", root = "/fake/ws1" }
    with_req_stubs({
      threads = {
        ["th-foreign"] = { id = "th-foreign", ws_id = "ws-2" },
        ["th-handoff"] = { id = "th-handoff", ws_id = "ws-1", handoff_context = "Migrate storage" },
        ["th-prompt"] = {
          id = "th-prompt",
          ws_id = "ws-1",
          included_summary = "Lower priority summary",
          messages = {
            { role = "user", entry_id = "e-noise", text = "/model gpt-5" },
            { role = "user", entry_id = "e-real", text = "Add pagination to search endpoint" },
          },
        },
      },
      plans = { ["th-foreign"] = { revision = 1, goal = "Foreign secret" } },
    }, function()
      local iso = assert(
        review_requirement.resolve_requirement_fallback({ ws = ws, thread_id = "th-foreign" })
      )
      helpers.assert_eq(iso.source, "standards_only")
      helpers.assert_eq(iso.degraded, true)

      local ho = assert(
        review_requirement.resolve_requirement_fallback({ ws = ws, thread_id = "th-handoff" })
      )
      helpers.assert_eq(ho.source, "thread_handoff")
      helpers.assert_eq(ho.requirement_text, "Migrate storage")

      local pr = assert(
        review_requirement.resolve_requirement_fallback({ ws = ws, thread_id = "th-prompt" })
      )
      helpers.assert_eq(pr.source, "thread_prompt")
      helpers.assert_eq(pr.requirement.revision, "e-real")

      ws.initial_prompt = "Build workspace feature"
      local fw = assert(
        review_requirement.resolve_requirement_fallback({ ws = ws, thread_id = "th-prompt" })
      )
      helpers.assert_eq(fw.source, "workspace_prompt")
      helpers.assert_eq(fw.requirement_text, "Build workspace feature")
    end)
  end
)

suite.test(
  "fix_loop.decide_rework_route forbids steer and selects route by thread state",
  function()
    local rev_run = { review_run_id = "revrun-1", ws_id = "ws-1", thread_id = "th-ok" }
    local threads = {
      ["th-ok"] = { id = "th-ok", ws_id = "ws-1", status = "idle" },
      ["th-needs"] = { id = "th-needs", ws_id = "ws-1", status = "needs_input" },
      ["th-bound"] = { id = "th-bound", ws_id = "ws-1", status = "running" },
      ["th-other"] = { id = "th-other", ws_id = "ws-2", status = "idle" },
    }
    with_stubs({
      stub_fn(thread, "get", function(id)
        return threads[id]
      end),
      stub_fn(thread, "binding_for_thread", function(id)
        return id == "th-bound" and { run_id = "sub-1" } or nil
      end),
    }, function()
      local _, steer_err = review_fix_loop.decide_rework_route("ws-1", rev_run, { steer = true })
      helpers.assert_eq(steer_err, review_fix_loop.STEER_FORBIDDEN_ERROR)
      local _, mode_err = review_fix_loop.decide_rework_route("ws-1", rev_run, { mode = "steer" })
      helpers.assert_eq(mode_err, review_fix_loop.STEER_FORBIDDEN_ERROR)

      local ok_fu = assert(review_fix_loop.decide_rework_route("ws-1", rev_run, {}))
      helpers.assert_eq(ok_fu.route, "follow_up")
      helpers.assert_eq(ok_fu.thread_id, "th-ok")

      local needs =
        assert(review_fix_loop.decide_rework_route("ws-1", rev_run, { thread_id = "th-needs" }))
      helpers.assert_eq(needs.route, "subagent")
      helpers.assert_eq(needs.reason, "target_thread_needs_input")

      local _, fu_err = review_fix_loop.decide_rework_route("ws-1", rev_run, {
        mode = "follow_up",
        thread_id = "th-needs",
      })
      helpers.assert_contains(fu_err, "target_thread_needs_input")

      local bound =
        assert(review_fix_loop.decide_rework_route("ws-1", rev_run, { thread_id = "th-bound" }))
      helpers.assert_eq(bound.reason, "target_thread_bound_to_active_run")
      local other =
        assert(review_fix_loop.decide_rework_route("ws-1", rev_run, { thread_id = "th-other" }))
      helpers.assert_eq(other.reason, "target_thread_different_workspace")
      local dis =
        assert(review_fix_loop.decide_rework_route("ws-1", rev_run, { thread_id = false }))
      helpers.assert_eq(dis.route, "subagent")
    end)
  end
)

local function with_dispatchable_stubs(findings, c_map, fn)
  local ws = { id = "ws-1", root = "/fake/repo" }
  local rev_run = { review_run_id = "revrun-1", ws_id = "ws-1", head_sha = SHA_B }
  with_stubs({
    stub_fn(run_store, "find_run_location", function(rid)
      return rid == "revrun-1" and rev_run or nil, nil, "ws-1"
    end),
    stub_fn(workspace, "get", function()
      return ws
    end),
    stub_fn(review_run, "list_findings", function()
      return findings
    end),
    stub_fn(comments, "get", function(cid)
      return c_map[cid]
    end),
    stub_fn(review_evidence, "verify_finding", function(_, _, f)
      return f.finding_id == "f-badev" and { ok = false, reason = "bad" } or { ok = true }
    end),
  }, fn)
end

suite.test("fix_loop.list_dispatchable_findings filters closed, resolved, and invalid", function()
  local findings = {
    { finding_id = "f-ok", review_run_id = "revrun-1", revision = SHA_B, comment_id = "C-1" },
    { finding_id = "f-closed", review_run_id = "revrun-1", revision = SHA_B, status = "resolved" },
    { finding_id = "f-resolved", review_run_id = "revrun-1", revision = SHA_B, comment_id = "C-2" },
    { finding_id = "f-stale", review_run_id = "revrun-1", revision = SHA_A },
    { finding_id = "f-badev", review_run_id = "revrun-1", revision = SHA_B },
  }
  local c_map = {
    ["C-1"] = { id = "C-1", review_run_id = "revrun-1", revision = SHA_B, persisted = "sent" },
    ["C-2"] = {
      id = "C-2",
      review_run_id = "revrun-1",
      revision = SHA_B,
      confirmation = "resolved",
    },
  }
  with_dispatchable_stubs(findings, c_map, function()
    local open, rev = assert(review_fix_loop.list_dispatchable_findings("ws-1", "revrun-1"))
    helpers.assert_eq(rev, SHA_B)
    helpers.assert_eq(#open, 1)
    helpers.assert_eq(open[1].finding_id, "f-ok")

    local missing, _, miss_err = review_fix_loop.list_dispatchable_findings("ws-1", "revrun-none")
    helpers.assert_eq(missing, nil)
    helpers.assert_contains(miss_err, "unknown review run")
  end)
end)

suite.test("scope_ui.parse_scope_token parses all scope kinds and rejects bad tokens", function()
  helpers.assert_eq(review_scope_ui.parse_scope_token("uncommitted", ""), { kind = "uncommitted" })
  helpers.assert_eq(
    review_scope_ui.parse_scope_token("uncommitted", "abc"),
    { kind = "uncommitted", base_ref = "abc" }
  )
  helpers.assert_eq(
    review_scope_ui.parse_scope_token("branch", "main..feat"),
    { kind = "branch", branch = "main", head_ref = "feat" }
  )
  helpers.assert_eq(
    review_scope_ui.parse_scope_token("commit", "HEAD~1"),
    { kind = "commit", commit = "HEAD~1" }
  )
  helpers.assert_eq(
    review_scope_ui.parse_scope_token("merge-base", "main..dev"),
    { kind = "merge_base", base_ref = "main", head_ref = "dev" }
  )
  helpers.assert_eq(
    review_scope_ui.parse_scope_token("refs", "a..b"),
    { kind = "refs", base_ref = "a", head_ref = "b" }
  )

  local _, mb_err = review_scope_ui.parse_scope_token("merge_base", "")
  helpers.assert_contains(mb_err, "merge_base scope requires")
  local _, ref_err = review_scope_ui.parse_scope_token("refs", "only-base")
  helpers.assert_contains(ref_err, "refs scope requires")
  local _, kind_err = review_scope_ui.parse_scope_token("weird", "x")
  helpers.assert_contains(kind_err, "unknown review scope kind")
end)

suite.test("scope_ui.parse_review_args parses prefixes, key=value pairs, and files", function()
  helpers.assert_eq(review_scope_ui.parse_review_args(""), {})
  helpers.assert_eq(review_scope_ui.parse_review_args("app.lua"), { file = "app.lua" })
  helpers.assert_eq(
    review_scope_ui.parse_review_args("commit=HEAD app.lua"),
    { scope = { kind = "commit", commit = "HEAD" }, file = "app.lua" }
  )
  helpers.assert_eq(
    review_scope_ui.parse_review_args("branch app.lua"),
    { scope = { kind = "branch" }, file = "app.lua" }
  )
  local _, empty_val_err = review_scope_ui.parse_review_args("refs=")
  helpers.assert_contains(empty_val_err, "refs= requires a value")
end)

suite.test("session.plan_layout enforces 78-col threshold and closes nav in wide mode", function()
  helpers.assert_eq(review_session.NARROW_THRESHOLD, 78)

  local wide = review_session.plan_layout({ columns = 78 })
  helpers.assert_eq(wide, { mode = "wide", available_width = 78, close_nav = false })

  local narrow = review_session.plan_layout({ columns = 77 })
  helpers.assert_eq(narrow, { mode = "narrow", available_width = 77, close_nav = false })

  local dock_narrow =
    review_session.plan_layout({ columns = 100, dock_open = true, dock_width = 30 })
  helpers.assert_eq(dock_narrow, { mode = "narrow", available_width = 69, close_nav = false })

  local nav_closes = review_session.plan_layout({
    columns = 120,
    nav_open = true,
    nav_width = 25,
    dock_open = true,
    dock_width = 30,
    total_columns = 4,
  })
  helpers.assert_eq(nav_closes.close_nav, true)
  helpers.assert_eq(nav_closes.available_width, 89)
  helpers.assert_eq(nav_closes.mode, "wide")
end)

suite.test("session.format_winbar formats wide and narrow winbars with refs and status", function()
  local wide = review_session.format_winbar({
    mode = "wide",
    side = "base",
    file = "lua/pide/review/session.lua",
    status = "M",
    idx = 1,
    total = 3,
    base_ref = SHA_A,
    width = 100,
  })
  helpers.assert_contains(wide, "[1/3] [M]")
  helpers.assert_contains(wide, "Base (aaaaaaa)")
  helpers.assert_contains(wide, "]f/[f · q exit")

  local narrow = review_session.format_winbar({
    mode = "narrow",
    side = "modified",
    file = "app.lua",
    idx = 2,
    total = 2,
    base_ref = SHA_A,
    head_ref = SHA_B,
    width = 70,
  })
  helpers.assert_contains(narrow, "[2/2]")
  helpers.assert_contains(narrow, "Modified (bbbbbbb)")
  helpers.assert_contains(narrow, "Base ⇄ Modified")
end)

suite.test("run_store validates axes, requirement, baseline, and range schemas", function()
  helpers.assert_eq(run_store.validate_axes(nil), { standards = true, spec = true })
  local _, axes_err = run_store.validate_axes({ standards = false, spec = false })
  helpers.assert_contains(axes_err, "at least one review axis")

  local _, req_miss = run_store.validate_requirement(nil, true)
  helpers.assert_contains(req_miss, "Spec-axis review requires")
  local _, req_kind = run_store.validate_requirement({ kind = "notes", ref = "x" }, true)
  helpers.assert_contains(req_kind, "invalid kind")
  local req_ok = assert(run_store.validate_requirement({ kind = "issue", ref = " #1 " }, true))
  helpers.assert_eq(req_ok, { kind = "issue", ref = "#1" })

  local _, base_err = run_store.validate_baseline({ kind = "tag", ref = "v1" })
  helpers.assert_contains(base_err, "invalid baseline kind")
  local base_ok = assert(run_store.validate_baseline({ kind = "commit", ref = SHA_A }, 100))
  helpers.assert_eq(base_ok, { kind = "commit", ref = SHA_A, recorded_at = 100 })

  local _, rng_err = run_store.validate_range({ start_line = 5, end_line = 2 })
  helpers.assert_contains(rng_err, "1 <= start_line <= end_line")
  helpers.assert_eq(run_store.validate_range({ start_line = 2, end_line = 4 }), {
    start_line = 2,
    end_line = 4,
  })
end)

suite.test("run_store validates evidence, dispatch, string list, and blast_radius", function()
  local _, ev_err = run_store.validate_evidence({ kind = "guess", ref = "x" })
  helpers.assert_contains(ev_err, "invalid evidence kind")
  helpers.assert_eq(run_store.validate_evidence({ kind = "file_line", ref = "app.lua:2" }), {
    kind = "file_line",
    ref = "app.lua:2",
  })

  local _, disp_err = run_store.validate_dispatch({ thread_id = "th-1" })
  helpers.assert_contains(disp_err, "dispatch.run_id is required")
  local disp = assert(run_store.validate_dispatch({ run_id = "run-1", role = "worker" }, 50))
  helpers.assert_eq(disp.run_id, "run-1")
  helpers.assert_eq(disp.created_at, 50)

  helpers.assert_eq(run_store.validate_string_list({ "a", "b", "a" }), { "a", "b" })

  local br = assert(run_store.validate_blast_radius({
    changed_files = { "src\\a.lua" },
    grep_hits = { { term = "foo", path = "src\\b.lua", line = 3, text = "foo()" } },
    finding_evidence = { { finding_id = "f-1", path = "src\\a.lua", line_start = 2 } },
  }))
  helpers.assert_eq(br.changed_files, { "src/a.lua" })
  helpers.assert_eq(br.grep_hits[1].path, "src/b.lua")
  helpers.assert_eq(br.finding_evidence[1].line_end, 2)
end)

suite.test("run_store helpers handle JSON null, trim, sequence ids, and .pide paths", function()
  helpers.assert_eq(run_store.nil_if_json_null(vim.NIL), nil)
  helpers.assert_eq(run_store.trim_non_empty("  ok  "), "ok")
  helpers.assert_eq(run_store.trim_non_empty("   "), nil)
  helpers.assert_eq(run_store.parse_seq("revrun-42", "revrun"), 42)
  helpers.assert_eq(run_store.parse_seq("other-1", "revrun"), nil)
  helpers.assert_eq(run_store.is_pide_path(".pide"), true)
  helpers.assert_eq(run_store.is_pide_path(".pide/reviews.json"), true)
  helpers.assert_eq(run_store.is_pide_path("lua/app.lua"), false)
end)

suite.test("subagent.format_dispatch_badge formats single and multi-dispatch badges", function()
  helpers.assert_eq(review_subagent.format_dispatch_badge(nil), nil)
  helpers.assert_eq(review_subagent.format_dispatch_badge({}), nil)
  helpers.assert_eq(
    review_subagent.format_dispatch_badge({ dispatched_run_id = "run-1" }),
    "run:run-1"
  )
  helpers.assert_eq(
    review_subagent.format_dispatch_badge({
      dispatched_runs = {
        { run_id = "run-1", thread_id = "th-1" },
        { run_id = "run-2", thread_id = "th-2" },
      },
    }),
    "th:th-2 · run:run-2 (+1)"
  )
end)

local function with_subagent_fixture(fn)
  local ws = { id = "ws-1", name = "demo", root = "/fake/repo", read_only = false }
  local run = {
    review_run_id = "revrun-1",
    ws_id = "ws-1",
    thread_id = "th-parent",
    scope = { kind = "refs", base_ref = SHA_A, head_ref = SHA_B },
    requirement = { kind = "issue", ref = "SPEC-1", path = "spec.md", revision = "r2" },
  }
  local finding = {
    finding_id = "finding-1",
    review_run_id = "revrun-1",
    comment_id = "C-12",
    file = "app.lua",
    side = "modified",
    range = { start_line = 2, end_line = 3 },
    severity = "must_fix",
    evidence = { kind = "file_line", ref = "app.lua:2-3", text = "local b = 42" },
    summary = "Validate bounds",
    base_ref = SHA_A,
    target_ref = SHA_B,
    head_ref = SHA_B,
  }
  local store = { findings = { ["finding-1"] = finding } }
  with_stubs({
    stub_fn(run_store, "find_run_location", function()
      return run, store, "ws-1"
    end),
    stub_fn(workspace, "get", function()
      return ws
    end),
    stub_fn(workspace, "is_read_only", function(w)
      return w.read_only == true
    end),
  }, function()
    fn(ws)
  end)
end

suite.test("subagent.build_finding_subagent_opts builds package and guards read-only", function()
  with_subagent_fixture(function(ws)
    local opts =
      assert(review_subagent.build_finding_subagent_opts("ws-1", "revrun-1", "finding-1"))
    helpers.assert_eq(opts.parent_thread_id, "th-parent")
    helpers.assert_eq(opts.files, { "app.lua" })
    helpers.assert_eq(opts.source.comment_id, "C-12")
    helpers.assert_contains(opts.task.goal, "[must_fix] app.lua:2-3: Validate bounds")
    helpers.assert_contains(opts.task.instructions, "Review Run: revrun-1")
    helpers.assert_eq(opts.task.comment_ids, { "C-12" })
    helpers.assert_eq(#opts.task.attachments, 3)

    ws.read_only = true
    local ro_res, ro_err =
      review_subagent.dispatch_finding_subagent("ws-1", "revrun-1", "finding-1", {
        silent = true,
      })
    helpers.assert_eq(ro_res, nil)
    helpers.assert_eq(ro_err, "workspace is read-only")
  end)
end)

suite.test("diff.ensure_diffopt appends indent-heuristic and normalizes inline", function()
  helpers.assert_eq(
    review_diff.ensure_diffopt("internal,filler"),
    "internal,filler,indent-heuristic,inline:char"
  )
  helpers.assert_eq(
    review_diff.ensure_diffopt("internal,indent-heuristic,inline:simple,inline:word"),
    "internal,indent-heuristic,inline:char"
  )
end)

suite.run()
