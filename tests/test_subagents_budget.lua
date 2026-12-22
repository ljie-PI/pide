--- Deterministic gate-driven budget supervision integration tests for subagents.
local subagents = require("pide.subagents")
local transport_pi = require("pide.transport_pi")

local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local suite = helpers.new_suite("subagents budget")
local test = suite.test
local assert_eq = helpers.assert_eq

local CUR_WS = { mode = "current" }

local function wait_status(run_id, expected, timeout_ms)
  helpers.wait_for(
    function()
      return subagents.status(run_id) == expected
    end,
    timeout_ms or 5000,
    string.format(
      "run %s expected status %s, got %s",
      tostring(run_id),
      tostring(expected),
      tostring(subagents.status(run_id))
    )
  )
end

local function capture_clients(ctx)
  local clients = {}
  local orig_spawn = transport_pi.spawn
  transport_pi.spawn = function(opts)
    local client, err = orig_spawn(opts)
    if client then
      table.insert(clients, client)
    end
    return client, err
  end
  ctx.on_cleanup("restore transport_pi.spawn", function()
    transport_pi.spawn = orig_spawn
  end)
  return clients
end

local function record_status_events(ctx)
  local statuses = {}
  local results = {}
  local unsub = subagents.on_event(function(ev)
    if ev.type == "run_status" then
      table.insert(statuses, ev)
    elseif ev.type == "run_result" then
      table.insert(results, ev)
    end
  end)
  ctx.on_cleanup("unsubscribe subagents events", unsub)
  return statuses, results
end

local function status_names(events)
  local out = {}
  for _, ev in ipairs(events) do
    table.insert(out, ev.status)
  end
  return out
end

local function write_seeded_session(ws, name, turns)
  local sessions_dir = ws.root .. "/.pide/sessions"
  vim.fn.mkdir(sessions_dir, "p")
  local path = sessions_dir .. "/" .. name .. ".jsonl"
  local lines = {
    vim.json.encode({
      type = "session",
      id = name,
      cwd = ws.root,
      timestamp = "2026-01-01T00:00:00Z",
    }),
  }
  local seq = 0
  local parent = vim.NIL
  for i, turn in ipairs(turns) do
    seq = seq + 1
    local uid = "e" .. seq
    table.insert(
      lines,
      vim.json.encode({
        type = "message",
        id = uid,
        parentId = parent,
        message = { role = "user", content = { { type = "text", text = "prior " .. i } } },
      })
    )
    seq = seq + 1
    local aid = "e" .. seq
    table.insert(
      lines,
      vim.json.encode({
        type = "message",
        id = aid,
        parentId = uid,
        message = {
          role = "assistant",
          content = { { type = "text", text = "reply " .. i } },
          usage = {
            input = turn.tokens or 0,
            output = 0,
            cacheRead = 0,
            cacheWrite = 0,
            cost = { total = turn.cost or 0 },
          },
        },
      })
    )
    parent = aid
  end
  vim.fn.writefile(lines, path)
  return path
end

local function with_budget_ws(prefix, reply_rules, fn)
  helpers.with_workspace({
    prefix = prefix,
    skip_git_cache_refresh = true,
    reply_rules = reply_rules,
  }, fn)
end

test(
  "native spawn captures get_session_stats baseline for fresh and pre-seeded sessions",
  function()
    with_budget_ws("subagent-baseline", nil, function(ctx)
      local ws = ctx.ws
      local fresh_run = assert(
        subagents.spawn(
          { goal = "fresh baseline", workspace = CUR_WS },
          { source_workspace_id = ws.id }
        )
      )
      wait_status(fresh_run.run_id, "completed")
      assert_eq(fresh_run.budget.baseline, { tokens_total = 0, cost = 0, assistant_messages = 0 })

      local seeded = write_seeded_session(ws, "seeded-baseline", {
        { tokens = 150, cost = 0.02 },
        { tokens = 150, cost = 0.02 },
      })
      local seeded_run = assert(
        subagents.spawn(
          { goal = "seeded follow-up", workspace = CUR_WS },
          { source_workspace_id = ws.id, session_file = seeded }
        )
      )
      wait_status(seeded_run.run_id, "completed")
      assert_eq(
        seeded_run.budget.baseline,
        { tokens_total = 300, cost = 0.04, assistant_messages = 2 }
      )
      assert_eq(#vim.fn.readfile(seeded), 7)
    end)
  end
)

test("delta budget metering subtracts pre-existing baseline without triggering limits", function()
  with_budget_ws("subagent-budget-delta", {
    rules = {
      { contains = "within delta", reply = "completed under budget", tokens = 100, cost = 0.01 },
    },
  }, function(ctx)
    local ws = ctx.ws
    local seeded = write_seeded_session(ws, "budget-delta", {
      { tokens = 150, cost = 0.02 },
      { tokens = 150, cost = 0.02 },
    })
    subagents.setup({ max_turns = 10, max_tokens = 9999, max_wall_ms = 60000 })
    local statuses = record_status_events(ctx)

    local run = assert(subagents.spawn({ goal = "within delta", workspace = CUR_WS }, {
      source_workspace_id = ws.id,
      session_file = seeded,
      budget = { max_turns = 2, max_tokens = 200, max_cost_usd = 0.03, max_wall_ms = false },
    }))
    wait_status(run.run_id, "completed")

    assert_eq(run.budget.baseline, { tokens_total = 300, cost = 0.04, assistant_messages = 2 })
    assert_eq(run.budget.max_wall_ms, nil)
    assert_eq(run.partial, nil)
    assert_eq(status_names(statuses), { "running", "completed" })
    assert_eq(subagents.result(run.run_id).summary, "completed under budget")
  end)
end)

test("max_turns threshold transitions through budget_summarizing to budget_exhausted", function()
  with_budget_ws("subagent-budget-turns", {
    rules = {
      {
        contains = "multi-turn task",
        turns = {
          { reply = "turn 1" },
          { reply = "turn 2" },
          { reply = "turn 3", gate = "turn-3" },
          { reply = "turn 4" },
        },
      },
      { contains = "[pide budget limit reached]", reply = "turns partial summary" },
    },
  }, function(ctx)
    local clients = capture_clients(ctx)
    local statuses, results = record_status_events(ctx)
    local run = assert(subagents.spawn({ goal = "multi-turn task", workspace = CUR_WS }, {
      source_workspace_id = ctx.ws.id,
      budget = { max_turns = 2, summary_timeout_ms = 3000 },
    }))

    wait_status(run.run_id, "budget_summarizing")
    assert(helpers.release_gate(clients[1], "turn-3"))
    wait_status(run.run_id, "budget_exhausted")

    assert_eq(status_names(statuses), { "running", "budget_summarizing", "budget_exhausted" })
    assert_eq(statuses[2].reason, "max_turns")
    assert_eq(run.partial, true)
    assert_eq(run.reason, "max_turns")
    assert_eq(#results, 1)
    assert_eq(results[1].partial, true)
    assert_eq(subagents.result(run.run_id).summary, "turns partial summary")
    assert_eq(#subagents.active_runs(ctx.ws.id), 0)
  end)
end)

test("single-turn run matching max_turns completes naturally without summarizing", function()
  with_budget_ws("subagent-budget-exact-turns", {
    rules = {
      { contains = "single turn task", reply = "single turn done" },
      { contains = "[pide budget limit reached]", reply = "unexpected summary" },
    },
  }, function(ctx)
    local statuses = record_status_events(ctx)
    local run = assert(subagents.spawn({ goal = "single turn task", workspace = CUR_WS }, {
      source_workspace_id = ctx.ws.id,
      budget = { max_turns = 1, summary_timeout_ms = 3000 },
    }))
    wait_status(run.run_id, "completed")

    assert_eq(status_names(statuses), { "running", "completed" })
    assert_eq(run.partial, nil)
    assert_eq(run.reason, nil)
    local res = assert(subagents.result(run.run_id))
    assert_eq(res.partial, nil)
    assert_eq(res.summary, "single turn done")
    assert_eq(#subagents.active_runs(ctx.ws.id), 0)
  end)
end)

test("max_wall_ms transitions through budget_summarizing and rejects external steer", function()
  with_budget_ws("subagent-budget-wall", {
    rules = {
      { contains = "slow wall task", gate = "wall-hold", reply = "initial slow reply" },
      { contains = "[pide budget limit reached]", reply = "wall partial summary" },
    },
  }, function(ctx)
    local clients = capture_clients(ctx)
    local statuses = record_status_events(ctx)
    local run = assert(subagents.spawn({ goal = "slow wall task", workspace = CUR_WS }, {
      source_workspace_id = ctx.ws.id,
      budget = { max_wall_ms = 30, summary_timeout_ms = 3000 },
    }))

    wait_status(run.run_id, "budget_summarizing")
    local steer_ok, steer_err = subagents.steer(run.run_id, "external steer blocked")
    assert(helpers.release_gate(clients[1], "wall-hold"))
    wait_status(run.run_id, "budget_exhausted")

    assert_eq(steer_ok, false)
    assert(type(steer_err) == "string")
    assert_eq(status_names(statuses), { "running", "budget_summarizing", "budget_exhausted" })
    assert_eq(run.partial, true)
    assert_eq(run.reason, "max_wall_ms")
    assert_eq(subagents.result(run.run_id).summary, "wall partial summary")
  end)
end)

test("max_tokens threshold triggers budget_summarizing on delta tokens and exhausts", function()
  with_budget_ws("subagent-budget-tokens", {
    rules = {
      {
        contains = "token heavy task",
        turns = {
          { reply = "step 1", tokens = 100 },
          { reply = "step 2", tokens = 200 },
          { reply = "step 3", tokens = 100, gate = "tok-3" },
        },
      },
      { contains = "[pide budget limit reached]", reply = "tokens partial summary" },
    },
  }, function(ctx)
    local clients = capture_clients(ctx)
    local seeded = write_seeded_session(ctx.ws, "budget-tokens", { { tokens = 500, cost = 0.01 } })
    local statuses = record_status_events(ctx)
    local run = assert(subagents.spawn({ goal = "token heavy task", workspace = CUR_WS }, {
      source_workspace_id = ctx.ws.id,
      session_file = seeded,
      budget = { max_tokens = 250, summary_timeout_ms = 3000 },
    }))

    wait_status(run.run_id, "budget_summarizing")
    assert(helpers.release_gate(clients[1], "tok-3"))
    wait_status(run.run_id, "budget_exhausted")

    assert_eq(status_names(statuses), { "running", "budget_summarizing", "budget_exhausted" })
    assert_eq(run.partial, true)
    assert_eq(run.reason, "max_tokens")
    assert_eq(subagents.result(run.run_id).summary, "tokens partial summary")
  end)
end)

test("max_cost_usd threshold triggers budget_summarizing on delta cost and exhausts", function()
  with_budget_ws("subagent-budget-cost", {
    rules = {
      {
        contains = "cost heavy task",
        turns = {
          { reply = "step 1", tokens = 50, cost = 0.01 },
          { reply = "step 2", tokens = 50, cost = 0.01 },
          { reply = "step 3", tokens = 50, cost = 0.01, gate = "cost-3" },
        },
      },
      { contains = "[pide budget limit reached]", reply = "cost partial summary" },
    },
  }, function(ctx)
    local clients = capture_clients(ctx)
    local seeded = write_seeded_session(ctx.ws, "budget-cost", { { tokens = 200, cost = 0.04 } })
    local statuses = record_status_events(ctx)
    local run = assert(subagents.spawn({ goal = "cost heavy task", workspace = CUR_WS }, {
      source_workspace_id = ctx.ws.id,
      session_file = seeded,
      budget = { max_cost_usd = 0.02, summary_timeout_ms = 3000 },
    }))

    wait_status(run.run_id, "budget_summarizing")
    assert(helpers.release_gate(clients[1], "cost-3"))
    wait_status(run.run_id, "budget_exhausted")

    assert_eq(status_names(statuses), { "running", "budget_summarizing", "budget_exhausted" })
    assert_eq(run.partial, true)
    assert_eq(run.reason, "max_cost_usd")
    assert_eq(subagents.result(run.run_id).summary, "cost partial summary")
  end)
end)

test("budget summary timeout aborts run with summarize_timeout reason", function()
  with_budget_ws("subagent-budget-timeout", {
    rules = {
      { contains = "timeout task", gate = "timeout-init", reply = "initial step" },
      { contains = "[pide budget limit reached]", gate = "timeout-stuck", reply = "too late" },
    },
  }, function(ctx)
    local clients = capture_clients(ctx)
    local statuses = record_status_events(ctx)
    local run = assert(subagents.spawn({ goal = "timeout task", workspace = CUR_WS }, {
      source_workspace_id = ctx.ws.id,
      budget = { max_wall_ms = 30, summary_timeout_ms = 120 },
    }))

    wait_status(run.run_id, "budget_summarizing")
    assert(helpers.release_gate(clients[1], "timeout-init"))
    wait_status(run.run_id, "budget_exhausted")

    assert_eq(status_names(statuses), { "running", "budget_summarizing", "budget_exhausted" })
    assert_eq(run.partial, true)
    assert_eq(run.reason, "summarize_timeout")
    assert_eq(#subagents.active_runs(ctx.ws.id), 0)
  end)
end)

test("tool call during budget_summarizing aborts with summarize_tool_call reason", function()
  with_budget_ws("subagent-budget-tool-call", {
    rules = {
      {
        contains = "tool during summary",
        turns = {
          { reply = "step 1" },
          { reply = "step 2", gate = "tool-2" },
        },
      },
      {
        contains = "[pide budget limit reached]",
        tool_call = { name = "write", path = "forbidden.txt", gate = "summary-tool" },
        reply = "should not finish",
      },
    },
  }, function(ctx)
    local clients = capture_clients(ctx)
    local statuses = record_status_events(ctx)
    local run = assert(subagents.spawn({ goal = "tool during summary", workspace = CUR_WS }, {
      source_workspace_id = ctx.ws.id,
      budget = { max_turns = 1, summary_timeout_ms = 3000 },
    }))

    wait_status(run.run_id, "budget_summarizing")
    assert(helpers.release_gate(clients[1], "tool-2"))
    wait_status(run.run_id, "budget_exhausted")

    assert_eq(status_names(statuses), { "running", "budget_summarizing", "budget_exhausted" })
    assert_eq(run.partial, true)
    assert_eq(run.reason, "summarize_tool_call")
    assert_eq(#subagents.active_runs(ctx.ws.id), 0)
  end)
end)

test("failed budget steer aborts with summarize_steer_unconsumed reason", function()
  with_budget_ws("subagent-budget-steer-fail", {
    fail_steer = true,
    rules = {
      { contains = "fail steer task", gate = "fail-steer", reply = "never completes" },
    },
  }, function(ctx)
    local statuses = record_status_events(ctx)
    local run = assert(subagents.spawn({ goal = "fail steer task", workspace = CUR_WS }, {
      source_workspace_id = ctx.ws.id,
      budget = { max_wall_ms = 30, summary_timeout_ms = 3000 },
    }))
    wait_status(run.run_id, "budget_exhausted")

    assert_eq(status_names(statuses), { "running", "budget_summarizing", "budget_exhausted" })
    assert_eq(run.partial, true)
    assert_eq(run.reason, "summarize_steer_unconsumed")
    assert_eq(#subagents.active_runs(ctx.ws.id), 0)
  end)
end)

test("unconsumed budget steer aborts with summarize_steer_unconsumed reason", function()
  with_budget_ws("subagent-budget-steer-unconsumed", {
    ignore_steer = true,
    rules = {
      { contains = "ignore steer task", gate = "ignore-steer", reply = "done without steer" },
    },
  }, function(ctx)
    local clients = capture_clients(ctx)
    local statuses = record_status_events(ctx)
    local run = assert(subagents.spawn({ goal = "ignore steer task", workspace = CUR_WS }, {
      source_workspace_id = ctx.ws.id,
      budget = { max_wall_ms = 30, summary_timeout_ms = 3000 },
    }))

    wait_status(run.run_id, "budget_summarizing")
    assert(helpers.release_gate(clients[1], "ignore-steer"))
    wait_status(run.run_id, "budget_exhausted")

    assert_eq(status_names(statuses), { "running", "budget_summarizing", "budget_exhausted" })
    assert_eq(run.partial, true)
    assert_eq(run.reason, "summarize_steer_unconsumed")
    assert_eq(#subagents.active_runs(ctx.ws.id), 0)
  end)
end)

suite.run()
