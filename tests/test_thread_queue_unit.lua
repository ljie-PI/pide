local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local delivery_status = require("pide.thread.delivery_status")
local queue = require("pide.thread.queue")
local queue_reconcile = require("pide.thread.queue_reconcile")
local system_delivery = require("pide.thread.system_delivery")

local suite = helpers.new_suite("thread queue unit")
local test = suite.test

local function make_thread(overrides)
  local th = {
    id = "t-unit",
    ws_id = "ws-unit",
    queue = { steering = {}, follow_up = {}, system = {} },
    historical_queue = {},
    composer_draft = "",
    composer_refs = {},
    draft_attachments = {},
  }
  return vim.tbl_extend("force", th, overrides or {})
end

local function make_item(id, text, extra)
  return vim.tbl_extend("force", {
    id = id,
    text = text,
    wire_text = text,
  }, extra or {})
end

local function make_sys_item(id, key, extra)
  return vim.tbl_extend("force", {
    id = id,
    lane = "system",
    kind = "notice",
    text = "sys-" .. id,
    source = { domain = "thread", thread_id = "t-unit" },
    evidence = {},
    dedupe_key = key,
    delivered = false,
  }, extra or {})
end

-- queue_reconcile: was_dropped_before_clear

test("was_dropped_before_clear returns true when pre_op_snapshot omits wire text", function()
  local pre_fu = { steering = {}, followUp = { "other" } }
  local pre_st = { steering = { "other" }, followUp = { "target" } }

  helpers.assert_eq(
    queue_reconcile.was_dropped_before_clear(nil, "follow_up", "target", pre_fu),
    true
  )
  helpers.assert_eq(
    queue_reconcile.was_dropped_before_clear(nil, "steering", "target", pre_st),
    true
  )
  helpers.assert_eq(
    queue_reconcile.was_dropped_before_clear(nil, "follow_up", "target", { followUp = {} }),
    true
  )
end)

test("was_dropped_before_clear returns false when pre_op has text and updates lack drop", function()
  local pre = { steering = { "st-1" }, followUp = { "fu-1" } }

  helpers.assert_eq(queue_reconcile.was_dropped_before_clear(nil, "follow_up", "fu-1", pre), false)
  helpers.assert_eq(queue_reconcile.was_dropped_before_clear({}, "follow_up", "fu-1", pre), false)
  -- A single final clear snapshot is excluded (#op_updates - 1 == 0).
  helpers.assert_eq(
    queue_reconcile.was_dropped_before_clear({ { followUp = {} } }, "follow_up", "fu-1", pre),
    false
  )
  helpers.assert_eq(
    queue_reconcile.was_dropped_before_clear(
      { { steering = { "st-1" } }, { steering = {} } },
      "steering",
      "st-1",
      pre
    ),
    false
  )
end)

test("was_dropped_before_clear detects drop in intermediate op_updates snapshots", function()
  local pre = { steering = { "s1" }, followUp = { "a", "b" } }
  local updates_fu = {
    { followUp = { "a", "b" } },
    { followUp = { "b" } },
    { followUp = {} },
  }
  local updates_st = {
    { steering = {} },
    { steering = {} },
  }

  helpers.assert_eq(
    queue_reconcile.was_dropped_before_clear(updates_fu, "follow_up", "a", pre),
    true
  )
  helpers.assert_eq(
    queue_reconcile.was_dropped_before_clear(updates_fu, "follow_up", "b", pre),
    false
  )
  helpers.assert_eq(
    queue_reconcile.was_dropped_before_clear(updates_st, "steering", "s1", pre),
    true
  )
end)

test("was_dropped_before_clear ignores malformed snapshots and non-table lane lists", function()
  local malformed = {
    "not-a-table",
    { followUp = "not-a-list" },
    { steering = { "x" } },
    { followUp = {} },
  }

  helpers.assert_eq(
    queue_reconcile.was_dropped_before_clear(malformed, "follow_up", "target", nil),
    false
  )
  helpers.assert_eq(
    queue_reconcile.was_dropped_before_clear(malformed, "follow_up", "target", "bad-snap"),
    false
  )
  helpers.assert_eq(
    queue_reconcile.was_dropped_before_clear(malformed, "follow_up", "target", { followUp = 123 }),
    false
  )
end)

-- queue_reconcile: check_preflight_ambiguity

test("check_preflight_ambiguity allows distinct texts and non-targeted duplicates", function()
  local distinct = {
    steering = { make_item("q1", "s1") },
    follow_up = { make_item("q2", "f1"), make_item("q3", "f2") },
  }
  local dup_same_id = {
    steering = { make_item("q4", "s1") },
    follow_up = { make_item("q1", "dup"), make_item("q2", "dup"), make_item("q3", "uniq") },
  }

  local ok1, err1 = queue_reconcile.check_preflight_ambiguity(distinct, "follow_up", "q2")
  local ok2, err2 = queue_reconcile.check_preflight_ambiguity(dup_same_id, nil, nil)
  local ok3, err3 = queue_reconcile.check_preflight_ambiguity(dup_same_id, "follow_up", "q3")
  local ok4, err4 = queue_reconcile.check_preflight_ambiguity(dup_same_id, "steering", "q1")

  helpers.assert_eq(ok1, true)
  assert(err1 == nil)
  helpers.assert_eq(ok2, true)
  assert(err2 == nil)
  helpers.assert_eq(ok3, true)
  assert(err3 == nil)
  helpers.assert_eq(ok4, true)
  assert(err4 == nil)
end)

test("check_preflight_ambiguity rejects targeted duplicate wire text in same lane", function()
  local lanes = {
    steering = {},
    follow_up = {
      { id = "q1", text = "same" },
      { id = "q2", text = "same" },
    },
  }
  local ok, err = queue_reconcile.check_preflight_ambiguity(lanes, "follow_up", "q2")

  helpers.assert_eq(ok, false)
  helpers.assert_contains(err, "follow_up")
  helpers.assert_contains(err, "multiple items share identical wire text")
end)

test(
  "check_preflight_ambiguity rejects identical text with distinct identity in any lane",
  function()
    local lanes = {
      steering = {
        make_item("q1", "same", { attachments = { { path = "/a.png", name = "a.png" } } }),
        make_item("q2", "same", { attachments = { { path = "/b.png", name = "b.png" } } }),
      },
      follow_up = { make_item("q3", "unique") },
    }
    local ok_nil, err_nil = queue_reconcile.check_preflight_ambiguity(lanes, nil, nil)
    local ok_other, err_other = queue_reconcile.check_preflight_ambiguity(lanes, "follow_up", "q3")

    helpers.assert_eq(ok_nil, false)
    helpers.assert_contains(err_nil, "steering")
    helpers.assert_contains(err_nil, "distinct attachments/dispatches")
    helpers.assert_eq(ok_other, false)
    helpers.assert_contains(err_other, "distinct attachments/dispatches")
  end
)

-- queue_reconcile: reconcile_lane & reconcile_both_lanes

test(
  "reconcile_lane separates consumed items and marks candidates unknown without evidence",
  function()
    local q1 = make_item("q1", "alpha")
    local q2 = make_item("q2", "beta")
    local res = queue_reconcile.reconcile_lane({ q1, q2 }, { q1 = q1 }, nil)

    helpers.assert_eq(res.by_id.q1.status, "consumed")
    helpers.assert_eq(#res.consumed, 1)
    helpers.assert_eq(res.by_id.q2.status, "unknown")
    helpers.assert_contains(res.by_id.q2.reason, "missing removed item lists")
    helpers.assert_eq(#res.unknown, 1)
    helpers.assert_eq(#res.confirmed_removed, 0)
  end
)

test(
  "reconcile_lane confirms ordered matches and classifies not_removed vs wire mismatch",
  function()
    local q1 = make_item("q1", "alpha")
    local q2 = make_item("q2", "beta")
    local q3 = make_item("q3", "gamma")

    local res_clean = queue_reconcile.reconcile_lane({ q1, q2, q3 }, {}, { "alpha", "gamma" })
    helpers.assert_eq(res_clean.by_id.q1.status, "confirmed_removed")
    helpers.assert_eq(res_clean.by_id.q1.removed_index, 1)
    helpers.assert_eq(res_clean.by_id.q2.status, "not_removed")
    helpers.assert_eq(res_clean.by_id.q3.status, "confirmed_removed")
    helpers.assert_eq(res_clean.by_id.q3.removed_index, 2)
    helpers.assert_eq(#res_clean.not_removed, 1)

    local res_mismatch = queue_reconcile.reconcile_lane({ q1, q2 }, {}, { "rewritten-a", "beta" })
    helpers.assert_eq(res_mismatch.by_id.q1.status, "unknown")
    helpers.assert_contains(res_mismatch.by_id.q1.reason, "wire text mismatch")
    helpers.assert_eq(res_mismatch.by_id.q2.status, "confirmed_removed")
    helpers.assert_eq(res_mismatch.unmatched_remote_texts, { "rewritten-a" })
  end
)

test("reconcile_lane confirms full removal of duplicate wire texts in order", function()
  local a1 = make_item("q1", "dup")
  local a2 = make_item("q2", "dup")

  local res = queue_reconcile.reconcile_lane({ a1, a2 }, {}, { "dup", "dup" })
  helpers.assert_eq(res.by_id.q1.status, "confirmed_removed")
  helpers.assert_eq(res.by_id.q1.removed_index, 1)
  helpers.assert_eq(res.by_id.q2.status, "confirmed_removed")
  helpers.assert_eq(res.by_id.q2.removed_index, 2)
end)

test(
  "reconcile_lane marks excess remote duplicates and partial duplicate removals unknown",
  function()
    local a1 = make_item("q1", "dup")
    local a2 = make_item("q2", "dup")
    local d1 = make_item("q3", "same", { comment_ids = { "C-1" } })
    local d2 = make_item("q4", "same", { comment_ids = { "C-2" } })

    local excess = queue_reconcile.reconcile_lane({ a1 }, {}, { "dup", "dup" })
    helpers.assert_eq(excess.by_id.q1.status, "unknown")
    helpers.assert_contains(excess.by_id.q1.reason, "more remote removed items")

    local partial_same = queue_reconcile.reconcile_lane({ a1, a2 }, {}, { "dup" })
    helpers.assert_eq(partial_same.by_id.q1.status, "unknown")
    helpers.assert_eq(partial_same.by_id.q2.status, "unknown")
    helpers.assert_contains(partial_same.by_id.q1.reason, "partial removal of duplicate wire text")

    local partial_distinct = queue_reconcile.reconcile_lane({ d1, d2 }, {}, { "same" })
    helpers.assert_eq(partial_distinct.by_id.q3.status, "unknown")
    helpers.assert_eq(partial_distinct.by_id.q4.status, "unknown")
    helpers.assert_contains(partial_distinct.by_id.q3.reason, "distinct attachments/dispatches")
  end
)

test("reconcile_lane marks matched items unknown when remote removed order is reversed", function()
  local q1 = make_item("q1", "first")
  local q2 = make_item("q2", "second")
  local res = queue_reconcile.reconcile_lane({ q1, q2 }, {}, { "second", "first" })

  helpers.assert_eq(#res.confirmed_removed, 0)
  helpers.assert_eq(#res.unknown, 2)
  helpers.assert_eq(res.by_id.q1.status, "unknown")
  helpers.assert_eq(res.by_id.q2.status, "unknown")
  helpers.assert_contains(res.by_id.q1.reason, "order does not match")
end)

test("reconcile_both_lanes reconciles both lanes with and without evidence", function()
  local snap = {
    steering = { make_item("q1", "s-text") },
    follow_up = { make_item("q2", "f-text"), make_item("q3", "f-consumed") },
  }
  local consumed = { q3 = snap.follow_up[2] }

  local with_ev = queue_reconcile.reconcile_both_lanes(snap, consumed, {
    ok = true,
    has_evidence = true,
    removed = { steering = { "s-text" }, follow_up = { "f-text" } },
  })
  helpers.assert_eq(with_ev.steering.by_id.q1.status, "confirmed_removed")
  helpers.assert_eq(with_ev.follow_up.by_id.q2.status, "confirmed_removed")
  helpers.assert_eq(with_ev.follow_up.by_id.q3.status, "consumed")

  local no_ev = queue_reconcile.reconcile_both_lanes(snap, consumed, {
    ok = true,
    has_evidence = false,
  })
  helpers.assert_eq(no_ev.steering.by_id.q1.status, "unknown")
  helpers.assert_eq(no_ev.follow_up.by_id.q2.status, "unknown")
  helpers.assert_eq(no_ev.follow_up.by_id.q3.status, "consumed")
end)

-- delivery_status

test("derive_initial_dispatch_status maps send responses to initial dispatch statuses", function()
  helpers.assert_eq(delivery_status.derive_initial_dispatch_status(nil), "submitted")
  helpers.assert_eq(delivery_status.derive_initial_dispatch_status({}), "submitted")
  helpers.assert_eq(
    delivery_status.derive_initial_dispatch_status({ status = "handled" }),
    "handled"
  )
  helpers.assert_eq(
    delivery_status.derive_initial_dispatch_status({ disposition = "handled" }),
    "handled"
  )
  helpers.assert_eq(
    delivery_status.derive_initial_dispatch_status({ status = "unknown" }),
    "unknown"
  )
  helpers.assert_eq(
    delivery_status.derive_initial_dispatch_status({ queued = true, accepted = true }),
    "queued"
  )
  helpers.assert_eq(delivery_status.derive_initial_dispatch_status({ accepted = true }), "accepted")
end)

test("transition_delivery_status handles acceptance, terminal, and unknown outcomes", function()
  local tr_q = delivery_status.transition_delivery_status("submitted", {
    outcome = "accepted",
    lane = "follow_up",
  })
  local tr_a = delivery_status.transition_delivery_status("submitted", {
    outcome = "replay_confirmed",
  })
  local tr_c = delivery_status.transition_delivery_status("queued", { outcome = "consumed" })
  local tr_u = delivery_status.transition_delivery_status("queued", { outcome = "unknown" })
  local tr_p = delivery_status.transition_delivery_status("queued", {
    outcome = "preempted",
    reason = "steer",
  })

  helpers.assert_eq(tr_q, { status = "queued", rollback = false })
  helpers.assert_eq(tr_a, { status = "accepted", rollback = false })
  helpers.assert_eq(tr_c, { status = "consumed", rollback = false })
  helpers.assert_eq(tr_u, {
    status = "unknown",
    reason = "delivery_outcome_unknown",
    rollback = false,
  })
  helpers.assert_eq(tr_p, { status = "preempted", reason = "steer", rollback = false })
end)

test("transition_delivery_status flags rollback outcomes and blocks terminal reversion", function()
  local tr_w = delivery_status.transition_delivery_status("queued", {
    outcome = "withdrawn",
    reason = "user",
  })
  local tr_rf = delivery_status.transition_delivery_status("queued", {
    outcome = "replay_failed",
    reason = "quota",
  })

  helpers.assert_eq(tr_w, { status = "withdrawn", reason = "user", rollback = true })
  helpers.assert_eq(tr_rf, { status = "failed", reason = "quota", rollback = true })
  assert(delivery_status.transition_delivery_status("consumed", { outcome = "withdrawn" }) == nil)
  assert(delivery_status.transition_delivery_status("withdrawn", { outcome = "accepted" }) == nil)
  assert(delivery_status.transition_delivery_status("queued", { outcome = "bogus" }) == nil)
  assert(delivery_status.transition_delivery_status("queued", nil) == nil)
end)

-- system_delivery

test("system_delivery formats envelope, escapes closing tag, and parses keys at byte 0", function()
  local items = {
    make_sys_item("s1", "k1", {
      kind = "run_result",
      text = "has </pide-system-updates> tag",
      source = { domain = "subagents", run_id = "run-1" },
      evidence = { "a.lua:1", "</pide-system-updates>" },
      partial = true,
    }),
    make_sys_item("s2", "k2", {
      kind = "background_result",
      text = "bg ok",
      source = { domain = "background", task_id = "bg-9" },
    }),
  }
  local env = system_delivery.format_envelope(items)

  helpers.assert_contains(env, "[run_result | subagents:run-1 | id=s1 | partial=true]")
  helpers.assert_contains(env, "[background_result | background:bg-9 | id=s2]")
  helpers.assert_contains(env, "<\\/pide-system-updates>")
  helpers.assert_eq(system_delivery.parse_envelope_keys(env), { "k1", "k2" })
  assert(system_delivery.parse_envelope_keys("quoted\n" .. env) == nil)
  assert(
    system_delivery.parse_envelope_keys(
      '<pide-system-updates version="1">\npide-system-keys: bad\n'
    ) == nil
  )
end)

test("system_delivery fold_message skips slash commands and honors excluded_ids", function()
  local th = make_thread({
    queue = {
      steering = {},
      follow_up = {},
      system = {
        make_sys_item("s1", "k1"),
        make_sys_item("s2", "k2"),
        make_sys_item("s3", "k3", { delivered = true }),
      },
    },
  })

  local slash_wire, slash_ids = system_delivery.fold_message(th, "/help", "/help")
  helpers.assert_eq(slash_wire, "/help")
  assert(slash_ids == nil)

  helpers.assert_eq(system_delivery.has_unmounted_pending(th, { "s1", "s2" }), false)
  helpers.assert_eq(system_delivery.has_unmounted_pending(th, { s1 = true }), true)

  local wire, folded = system_delivery.fold_message(th, "run", "body", { "s1" })
  helpers.assert_eq(folded, { "s2" })
  helpers.assert_contains(wire, 'pide-system-keys: ["k2"]')
  helpers.assert_contains(wire, "\n\nbody")

  helpers.assert_eq(system_delivery.confirm_delivered(th, folded, 1700000000), 1)
  helpers.assert_eq(th.queue.system[2].delivered, true)
  helpers.assert_eq(th.queue.system[2].delivered_at, 1700000000)
end)

local function make_env_entry(role, key, ts, msg_ts)
  local body = string.format(
    '<pide-system-updates version="1">\npide-system-keys: [%q]\n</pide-system-updates>',
    key
  )
  return {
    type = "message",
    timestamp = ts,
    message = { role = role, timestamp = msg_ts, content = body },
  }
end

test("system_delivery reconcile_delivered parses ISO8601 and unix ms timestamps", function()
  local th = make_thread({
    queue = {
      steering = {},
      follow_up = {},
      system = {
        make_sys_item("s1", "k-iso"),
        make_sys_item("s2", "k-tz"),
        make_sys_item("s3", "k-ms"),
        make_sys_item("s4", "k-keep"),
      },
    },
  })
  local entries = {
    make_env_entry("user", "k-iso", "2026-04-17T12:34:56.789Z", nil),
    make_env_entry("user", "k-tz", "2026-04-17T14:34:56+02:00", nil),
    make_env_entry("user", "k-ms", nil, 1767225600500),
    make_env_entry("assistant", "k-keep", nil, nil),
  }

  helpers.assert_eq(system_delivery.reconcile_delivered(th, entries), 3)
  helpers.assert_eq(th.queue.system[1].delivered_at, 1776429296)
  helpers.assert_eq(th.queue.system[2].delivered_at, 1776429296)
  helpers.assert_eq(th.queue.system[3].delivered_at, 1767225600)
  helpers.assert_eq(th.queue.system[4].delivered, false)
end)

-- queue

test(
  "queue normalize_input and enqueue advance monotonic IDs across historical and reset",
  function()
    local ok, err = pcall(function()
      queue.reset()
      local str_in = queue.normalize_input("hello")
      helpers.assert_eq(str_in.text, "hello")
      helpers.assert_eq(str_in.refs, {})

      local th = make_thread({
        last_queue_seq = 5,
        historical_queue = { { id = "q7", lane = "follow_up", text = "old", historical = true } },
      })
      local item = queue.enqueue(
        th,
        "follow_up",
        queue.normalize_input({
          text = "next",
          dedupe_key = "dk-1",
        }),
        { client_id = "c1" }
      )

      helpers.assert_eq(item.id, "q8")
      helpers.assert_eq(th.last_queue_seq, 8)
      helpers.assert_eq(queue.has_dedupe_key(th, "dk-1"), true)
      helpers.assert_eq(queue.has_active_user_items(th, "c1"), true)
      helpers.assert_eq(queue.has_active_user_items(th, "c2"), false)
    end)
    helpers.finalize(ok, err, { queue.reset })
  end
)

test("queue enqueue_system validates payload fields", function()
  local th = make_thread()
  local _, _, e_kind =
    queue.enqueue_system(th, { kind = "bad", dedupe_key = "k", source = { domain = "thread" } })
  local _, _, e_key =
    queue.enqueue_system(th, { kind = "notice", dedupe_key = "", source = { domain = "thread" } })
  local _, _, e_dom =
    queue.enqueue_system(th, { kind = "notice", dedupe_key = "k", source = { domain = "bad" } })
  local _, _, e_ev = queue.enqueue_system(
    th,
    { kind = "notice", dedupe_key = "k", source = { domain = "thread" }, evidence = { 42 } }
  )

  helpers.assert_contains(e_kind, "invalid system payload kind")
  helpers.assert_contains(e_key, "dedupe_key")
  helpers.assert_contains(e_dom, "source.domain")
  helpers.assert_contains(e_ev, "strings")
end)

test("queue enqueue_system deduplicates by dedupe_key and trims evidence", function()
  local ok, err = pcall(function()
    queue.reset()
    local th = make_thread()
    local first, added1 = queue.enqueue_system(th, {
      kind = "notice",
      text = "done",
      source = { domain = "thread", thread_id = "t1" },
      evidence = { " a.lua:1 ", "" },
      dedupe_key = "dk-sys",
    })
    local dup, added2 = queue.enqueue_system(th, {
      kind = "notice",
      text = "dup",
      source = { domain = "thread" },
      dedupe_key = "dk-sys",
    })

    helpers.assert_eq(added1, true)
    helpers.assert_eq(added2, false)
    helpers.assert_eq(dup, first)
    helpers.assert_eq(first.evidence, { "a.lua:1" })
  end)
  helpers.finalize(ok, err, { queue.reset })
end)

test("queue recompute_local_system_folds preserves unknown-phase and in-flight mounts", function()
  local ok, err = pcall(function()
    queue.reset()
    local th = make_thread({
      queue = {
        steering = {
          make_item("q1", "unk", { phase = "unknown", folded_system_ids = { "s1" } }),
        },
        follow_up = {
          make_item("q2", "live-1", { phase = "queued" }),
          make_item("q3", "live-2", { phase = "queued" }),
        },
        system = {
          make_sys_item("s1", "k1"),
          make_sys_item("s2", "k2"),
          make_sys_item("s3", "k3"),
        },
      },
    })

    queue.recompute_local_system_folds(th, { "s2" })
    helpers.assert_eq(th.queue.steering[1].folded_system_ids, { "s1" })
    helpers.assert_eq(th.queue.follow_up[1].folded_system_ids, { "s3" })
    assert(th.queue.follow_up[2].folded_system_ids == nil)

    queue.strip_system_folds(th)
    assert(th.queue.follow_up[1].folded_system_ids == nil)
    helpers.assert_eq(th.queue.follow_up[1].wire_text, "live-1")
  end)
  helpers.finalize(ok, err, { queue.reset })
end)

test(
  "queue find_item, move_item, and pop_matching enforce lane, client, and history guards",
  function()
    local th = make_thread({
      queue = {
        steering = { make_item("q1", "st", { client_id = "c1" }) },
        follow_up = {
          make_item("q2", "hist", { historical = true }),
          make_item("q3", "fu", { client_id = "c1" }),
        },
        system = {},
      },
      historical_queue = { make_item("q9", "old", { historical = true }) },
    })

    local _, _, bad_lane = queue.find_item(th, "system", 1)
    local _, _, hist_err = queue.find_item(th, "follow_up", "q9", { active_only = true })
    local _, _, cli_err = queue.find_item(th, "steering", "q1", { client_id = "c2" })
    helpers.assert_contains(bad_lane, "lane: system")
    helpers.assert_contains(hist_err, "historical")
    helpers.assert_contains(cli_err, "prior client")

    local moved = assert(queue.move_item(th, "steering", "follow_up", "q1", { client_id = "c1" }))
    helpers.assert_eq(moved.lane, "follow_up")
    helpers.assert_eq(#th.queue.steering, 0)

    local popped = queue.pop_matching(th, "fu", { client_id = "c1" })
    helpers.assert_eq(popped.id, "q3")
  end
)

test(
  "queue find_item rejects duplicate IDs across lanes and build_outbound_payload injects handoff",
  function()
    local th = make_thread({
      handoff_context = "handoff notes",
      handoff_injected = false,
      queue = {
        steering = { make_item("q5", "dup-st") },
        follow_up = { make_item("q5", "dup-fu") },
        system = { make_sys_item("s1", "k1") },
      },
    })

    local _, _, dup_err = queue.find_item(th, "follow_up", "q5")
    helpers.assert_contains(dup_err, "duplicate queue item id")

    local built = queue.build_outbound_payload(th, "hello", { include_handoff = true })
    helpers.assert_eq(built.handoff_text, "handoff notes")
    helpers.assert_eq(built.folded_system_ids, { "s1" })
    helpers.assert_contains(built.wire_text, "handoff notes\n\n---\n\nhello")
  end
)

test(
  "queue drain_user_queues, mark_items_historical, and copy_historical_item isolate history",
  function()
    local th = make_thread({
      queue = {
        steering = { make_item("q1", "s-c1", { client_id = "c1" }) },
        follow_up = {
          make_item("q2", "f-c2", {
            client_id = "c2",
            refs = { "app.lua:1" },
            dedupe_key = "dk",
            comment_dispatches = { { id = "C-1" } },
            rework = { review_run_id = "r1" },
          }),
        },
        system = { make_sys_item("s1", "k1") },
      },
    })

    local drained = queue.drain_user_queues(th, { client_id = "c1" })
    helpers.assert_eq(#drained, 1)
    helpers.assert_eq(drained[1].id, "q1")
    helpers.assert_eq(#th.queue.system, 1)

    local marked = queue.mark_items_historical(th, { client_id = "c2", phase = "terminated" })
    helpers.assert_eq(#marked, 1)
    helpers.assert_eq(marked[1].historical, true)
    helpers.assert_eq(marked[1].phase, "terminated")

    local copied = assert(queue.copy_historical_item(th, "q2"))
    helpers.assert_eq(copied.text, "f-c2")
    helpers.assert_eq(copied.refs, { "app.lua:1" })
    assert(copied.dedupe_key == nil)
    assert(copied.comment_dispatches == nil)
    assert(copied.rework == nil)
  end
)

test(
  "queue rollback_items controls draft refill, business rollback, and listener errors",
  function()
    local th = make_thread({ composer_draft = "keep" })
    local items = {
      make_item("q1", "rolled-text", {
        refs = { "ref:1" },
        comment_dispatches = { { id = "C-1", mode = "initial" } },
      }),
    }

    local r_no_draft = queue.rollback_items(th, items, {
      refill_draft = false,
      rollback_business = true,
      emit_rollback = function()
        error("rollback boom")
      end,
    })
    helpers.assert_eq(th.composer_draft, "keep")
    helpers.assert_eq(r_no_draft.refilled_draft, false)
    helpers.assert_eq(r_no_draft.rolled_back_business, true)
    helpers.assert_contains(r_no_draft.listener_error, "rollback boom")

    local called = false
    local r_draft_only = queue.rollback_items(th, items, {
      refill_draft = true,
      rollback_business = false,
      emit_rollback = function()
        called = true
      end,
    })
    helpers.assert_eq(th.composer_draft, "keep\nrolled-text")
    helpers.assert_eq(called, false)
    helpers.assert_eq(r_draft_only.rolled_back_business, false)
  end
)

suite.run()
